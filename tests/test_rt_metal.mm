// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport RT spike (docs/spikes/RT_METAL_SPIKE.md): the ray tracing kernels on plain Metal. Compiles
// the MSL the renderer compiles at startup, gathers a hand-built frame (16-bit indices with a
// base-vertex bias and a restart marker, a non-indexed instanced draw) from clip positions,
// checks the soup against clip -> view on the CPU, builds the acceleration structure and runs
// the primary-ray view, the shadow view and the blend.
//
//   clang++ -std=c++20 -fobjc-arc -Igpu/shim -Igpu/shadps4 tests/test_rt_metal.mm \
//       -framework Metal -framework Foundation -o out/rt-metal-test && out/rt-metal-test

#import <Metal/Metal.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "video_core/renderer_metal/mtl_ray_tracing_shaders.h"

using namespace Vulkan::RtSpike;

static int failures = 0;
#define CHECK(cond, ...)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            std::printf("FAIL %s:%d: ", __FILE__, __LINE__);                                       \
            std::printf(__VA_ARGS__);                                                              \
            std::printf("\n");                                                                     \
            ++failures;                                                                            \
        }                                                                                          \
    } while (0)

namespace {

constexpr float xs = 1.5f, ys = 2.0f, zs = 1.0f, zo = -0.1f; // depth = zs + zo / z
constexpr u32 W = 64, H = 64;

std::array<float, 4> Clip(float x, float y, float z) {
    return {xs * x, ys * y, zs * z + zo, z};
}

id<MTLTexture> Texture(id<MTLDevice> dev, MTLPixelFormat format, MTLTextureUsage usage) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                width:W
                                                                               height:H
                                                                            mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = usage;
    return [dev newTextureWithDescriptor:d];
}

float ResultAt(id<MTLTexture> t, u32 x, u32 y) {
    __fp16 v = 0;
    [t getBytes:&v bytesPerRow:W * 2 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];
    return float(v);
}

} // namespace

// --bench: a synthetic frame for a first cost estimate (not the game's geometry): `tris` random
// small triangles over the view volume (z 2..200), a fast build, then the shadow view at
// 2560x1440 against a depth plane at z 40. GPU times from the command buffers, median of runs.
static void Bench(id<MTLDevice> dev, id<MTLCommandQueue> queue, id<MTLComputePipelineState> trace,
                  u32 tris) {
    id<MTLBuffer> soup = [dev newBufferWithLength:u64(tris) * 36 options:MTLResourceStorageModeShared];
    float* v = static_cast<float*>(soup.contents);
    u32 seed = 12345;
    const auto rnd = [&] {
        seed = seed * 1664525u + 1013904223u;
        return float(seed >> 8) / float(1u << 24);
    };
    for (u32 t = 0; t < tris; ++t) {
        const float z = 2.0f + rnd() * 198.0f;
        const float cx = (rnd() * 2 - 1) * z / xs, cy = (rnd() * 2 - 1) * z / ys;
        const float size = 0.02f * z + 0.05f;
        for (u32 k = 0; k < 3; ++k) {
            v[t * 9 + k * 3 + 0] = cx + (rnd() - 0.5f) * size;
            v[t * 9 + k * 3 + 1] = cy + (rnd() - 0.5f) * size;
            v[t * 9 + k * 3 + 2] = z + (rnd() - 0.5f) * size;
        }
    }
    MTLAccelerationStructureTriangleGeometryDescriptor* geometry =
        [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    geometry.vertexBuffer = soup;
    geometry.vertexStride = 12;
    geometry.vertexFormat = MTLAttributeFormatFloat3;
    geometry.triangleCount = tris;
    geometry.opaque = YES;
    MTLPrimitiveAccelerationStructureDescriptor* desc =
        [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    desc.geometryDescriptors = @[ geometry ];
    desc.usage = MTLAccelerationStructureUsagePreferFastBuild;
    const MTLAccelerationStructureSizes sizes = [dev accelerationStructureSizesWithDescriptor:desc];
    id<MTLAccelerationStructure> accel =
        [dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    id<MTLBuffer> scratch = [dev newBufferWithLength:sizes.buildScratchBufferSize
                                             options:MTLResourceStorageModePrivate];
    constexpr u32 BW = 2560, BH = 1440;
    MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                width:BW
                                                                               height:BH
                                                                            mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> depth = [dev newTextureWithDescriptor:d];
    std::vector<float> depth_data(BW * BH, zs + zo / 40.0f);
    [depth replaceRegion:MTLRegionMake2D(0, 0, BW, BH) mipmapLevel:0 withBytes:depth_data.data()
             bytesPerRow:BW * 4];
    d.pixelFormat = MTLPixelFormatR16Float;
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> result = [dev newTextureWithDescriptor:d];
    std::vector<double> build_ms, trace_ms;
    for (int run = 0; run < 7; ++run) {
        id<MTLCommandBuffer> b = [queue commandBuffer];
        id<MTLAccelerationStructureCommandEncoder> a = [b accelerationStructureCommandEncoder];
        [a buildAccelerationStructure:accel descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
        [a endEncoding];
        [b commit];
        id<MTLCommandBuffer> c = [queue commandBuffer];
        TraceParams tp{};
        tp.proj = {xs, ys, zs, zo};
        tp.light = {0.3f, 0.8f, -0.5f, 500.0f};
        const float len = std::sqrt(0.09f + 0.64f + 0.25f);
        tp.light[0] /= len, tp.light[1] /= len, tp.light[2] /= len;
        tp.size = {float(BW), float(BH)};
        tp.trace_size = {BW, BH};
        tp.mode = 2;
        tp.scale = 1;
        tp.range = 50.0f;
        tp.bias = 0.02f;
        id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
        [t setComputePipelineState:trace];
        [t setBytes:&tp length:sizeof(tp) atIndex:0];
        [t setAccelerationStructure:accel atBufferIndex:1];
        [t setTexture:depth atIndex:0];
        [t setTexture:result atIndex:1];
        [t dispatchThreads:MTLSizeMake(BW, BH, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [c commit];
        [c waitUntilCompleted];
        build_ms.push_back((b.GPUEndTime - b.GPUStartTime) * 1e3);
        trace_ms.push_back((c.GPUEndTime - c.GPUStartTime) * 1e3);
    }
    std::sort(build_ms.begin(), build_ms.end());
    std::sort(trace_ms.begin(), trace_ms.end());
    std::printf("rt-metal-test bench: %u random triangles: build %.2f ms (AS %.0f MB, scratch %.0f "
                "MB), shadow trace 2560x1440 %.2f ms (medians of 7)\n",
                tris, build_ms[3], sizes.accelerationStructureSize / 1048576.0,
                sizes.buildScratchBufferSize / 1048576.0, trace_ms[3]);
}

int main(int argc, char** argv) {
    const bool bench = argc > 1 && std::strcmp(argv[1], "--bench") == 0;
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev || !dev.supportsRaytracing) {
            std::printf("rt-metal-test: no Metal ray tracing on this device, skipped\n");
            return 0;
        }
        MTLCompileOptions* options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_1;
        options.mathMode = MTLMathModeSafe;
        NSError* error = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:@(kSource) options:options error:&error];
        if (!lib) {
            std::printf("FAIL: MSL does not compile: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        const auto pso = [&](const char* name) {
            id<MTLComputePipelineState> p =
                [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@(name)]
                                                   error:nil];
            CHECK(p != nil, "pipeline %s", name);
            return p;
        };
        id<MTLComputePipelineState> gather = pso("rt_gather"), trace = pso("rt_trace"),
                                    blend = pso("rt_blend"), sync = pso("rt_sync");
        if (!gather || !trace || !blend || !sync) {
            return 1;
        }

        // Positions as object motion stores them (element 0 reserved).
        // Draw 0: blocker quad at z = 5, x, y in [-1, 1]; indices 5..8, base vertex 10, first
        // vertex 15 (lowest index + base vertex): slot = index - 5. Three triangles, the last one
        // with a restart marker.
        // Draw 1: non-indexed, one triangle, two instances: at z = 20 (x 5..6, beside the quad's
        // silhouette) and z = 30.
        std::vector<std::array<float, 4>> positions(64, {0, 0, 0, 0});
        const u32 store0 = 1, store1 = 20;
        const std::array<std::array<float, 3>, 4> quad{
            {{-1, -1, 5}, {1, -1, 5}, {-1, 1, 5}, {1, 1, 5}}};
        for (u32 i = 0; i < 4; ++i) {
            positions[store0 + i] = Clip(quad[i][0], quad[i][1], quad[i][2]);
        }
        const std::array<std::array<float, 3>, 6> tri{
            {{5, -0.5f, 20}, {6, -0.5f, 20}, {5.5f, 0.5f, 20},
             {5, -0.5f, 30}, {6, -0.5f, 30}, {5.5f, 0.5f, 30}}};
        for (u32 i = 0; i < 6; ++i) {
            positions[store1 + i] = Clip(tri[i][0], tri[i][1], tri[i][2]);
        }
        const std::vector<u16> indices{5, 6, 7, 7, 6, 8, 5, 0xffff, 6};
        id<MTLBuffer> pos_buf = [dev newBufferWithBytes:positions.data()
                                                 length:positions.size() * 16
                                                options:MTLResourceStorageModeShared];
        id<MTLBuffer> idx_buf = [dev newBufferWithBytes:indices.data()
                                                 length:indices.size() * 2
                                                options:MTLResourceStorageModeShared];
        const std::array<RtDraw, 2> draws{{
            {idx_buf.gpuAddress, 0, 3, store0, 10 - 15, 4, 1, 1 | 2 | 4, 0},
            {0, 3, 1, store1, 0, 3, 2, 0, 0},
        }};
        const u32 triangles = 5;
        id<MTLBuffer> rec_buf = [dev newBufferWithBytes:draws.data()
                                                 length:sizeof(draws)
                                                options:MTLResourceStorageModeShared];
        id<MTLBuffer> soup = [dev newBufferWithLength:triangles * 36
                                              options:MTLResourceStorageModeShared];
        const GatherParams gp{pos_buf.gpuAddress, 2, triangles, xs, ys, 1.0f, 0};

        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> g = [cb computeCommandEncoder];
        [g useResource:pos_buf usage:MTLResourceUsageRead];
        [g useResource:idx_buf usage:MTLResourceUsageRead];
        [g setComputePipelineState:gather];
        [g setBytes:&gp length:sizeof(gp) atIndex:0];
        [g setBuffer:rec_buf offset:0 atIndex:1];
        [g setBuffer:soup offset:0 atIndex:2];
        [g dispatchThreads:MTLSizeMake(triangles, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [g endEncoding];
        [cb commit];
        [cb waitUntilCompleted];

        // Expected soup: view positions; triangle 2 (restart marker) all NaN.
        const float* out = static_cast<const float*>(soup.contents);
        const std::array<std::array<int, 3>, 5> expect{
            {{0, 1, 2}, {2, 1, 3}, {-1, -1, -1}, {100, 101, 102}, {103, 104, 105}}};
        for (u32 t = 0; t < triangles; ++t) {
            for (u32 k = 0; k < 3; ++k) {
                const int e = expect[t][k];
                for (u32 c = 0; c < 3; ++c) {
                    const float got = out[t * 9 + k * 3 + c];
                    if (e < 0) {
                        CHECK(std::isnan(got), "triangle %u vertex %u: %g, want NaN", t, k, got);
                    } else {
                        const float want = e >= 100 ? tri[e - 100][c] : quad[e][c];
                        CHECK(std::fabs(got - want) < 1e-5f, "triangle %u vertex %u.%u: %g, want %g",
                              t, k, c, got, want);
                    }
                }
            }
        }

        // Acceleration structure.
        MTLAccelerationStructureTriangleGeometryDescriptor* geometry =
            [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
        geometry.vertexBuffer = soup;
        geometry.vertexStride = 12;
        geometry.vertexFormat = MTLAttributeFormatFloat3;
        geometry.triangleCount = triangles;
        geometry.opaque = YES;
        MTLPrimitiveAccelerationStructureDescriptor* desc =
            [MTLPrimitiveAccelerationStructureDescriptor descriptor];
        desc.geometryDescriptors = @[ geometry ];
        desc.usage = MTLAccelerationStructureUsagePreferFastBuild;
        const MTLAccelerationStructureSizes sizes = [dev accelerationStructureSizesWithDescriptor:desc];
        id<MTLAccelerationStructure> accel =
            [dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
        id<MTLBuffer> scratch = [dev newBufferWithLength:std::max<u64>(sizes.buildScratchBufferSize, 16)
                                                 options:MTLResourceStorageModePrivate];

        // Depth: a plane at z = 10 facing the camera.
        id<MTLTexture> depth = Texture(dev, MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
        std::vector<float> depth_data(W * H, zs + zo / 10.0f);
        [depth replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:depth_data.data()
                 bytesPerRow:W * 4];
        id<MTLTexture> result = Texture(dev, MTLPixelFormatR16Float,
                                        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        id<MTLTexture> color = Texture(dev, MTLPixelFormatRGBA16Float,
                                       MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        std::vector<__fp16> white(W * H * 4, __fp16(1.0f));
        [color replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:white.data()
                 bytesPerRow:W * 8];

        const auto run = [&](u32 mode, bool do_blend) {
            TraceParams tp{};
            tp.proj = {xs, ys, zs, zo};
            tp.light = {0.0f, 0.0f, -1.0f, 500.0f}; // toward the camera
            tp.size = {float(W), float(H)};
            tp.jitter = {0.0f, 0.0f};
            tp.trace_size = {W, H};
            tp.mode = mode;
            tp.scale = 1;
            tp.range = 50.0f;
            tp.bias = 0.02f;
            id<MTLCommandBuffer> c = [queue commandBuffer];
            id<MTLAccelerationStructureCommandEncoder> a = [c accelerationStructureCommandEncoder];
            [a buildAccelerationStructure:accel descriptor:desc scratchBuffer:scratch
                      scratchBufferOffset:0];
            [a endEncoding];
            id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
            [t setComputePipelineState:trace];
            [t setBytes:&tp length:sizeof(tp) atIndex:0];
            [t setAccelerationStructure:accel atBufferIndex:1];
            [t setTexture:depth atIndex:0];
            [t setTexture:result atIndex:1];
            [t dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            if (do_blend) {
                [t setComputePipelineState:blend];
                [t setTexture:color atIndex:2];
                [t dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            [t endEncoding];
            [c commit];
            [c waitUntilCompleted];
            CHECK(c.status == MTLCommandBufferStatusCompleted, "mode %u: command buffer status %ld",
                  mode, (long)c.status);
        };

        // Mode 1: the centre ray hits the quad at distance 5, the corner misses, the pixel of
        // draw 1's first instance hits it at z = 20.
        run(1, false);
        const float centre = ResultAt(result, 32, 32);
        CHECK(std::fabs(centre - std::exp(-5.0f / 50.0f)) < 0.01f, "mode 1 centre %g", centre);
        CHECK(ResultAt(result, 0, 0) < 0.0f, "mode 1 corner %g, want a miss", ResultAt(result, 0, 0));
        // Pixel 45, row 31: the ray reaches z = 20 at x 5.63, y 0.16, inside draw 1's triangle.
        const float side = ResultAt(result, 45, 31);
        CHECK(side > 0.0f && std::fabs(side - std::exp(-20.78f / 50.0f)) < 0.01f, "mode 1 side %g",
              side);

        // Mode 2: the plane at z = 10 is shadowed by the quad in the centre, lit at the corner.
        run(2, true);
        CHECK(ResultAt(result, 32, 32) == 0.0f, "mode 2 centre %g, want shadowed",
              ResultAt(result, 32, 32));
        CHECK(ResultAt(result, 2, 2) == 1.0f, "mode 2 corner %g, want lit", ResultAt(result, 2, 2));
        __fp16 px[4];
        [color getBytes:px bytesPerRow:W * 8 fromRegion:MTLRegionMake2D(32, 32, 1, 1) mipmapLevel:0];
        CHECK(std::fabs(float(px[0]) - 0.35f) < 0.01f, "blend centre %g, want 0.35", float(px[0]));
        [color getBytes:px bytesPerRow:W * 8 fromRegion:MTLRegionMake2D(2, 2, 1, 1) mipmapLevel:0];
        CHECK(float(px[0]) == 1.0f, "blend corner %g, want 1", float(px[0]));
        // The renderer samples GPU timestamps at the start and end of its gather, build and trace
        // encoders (pass descriptors' sample buffer attachments): the build encoder's must work.
        if ([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
            id<MTLCounterSet> set = nil;
            for (id<MTLCounterSet> c in dev.counterSets) {
                if ([c.name isEqualToString:MTLCommonCounterSetTimestamp]) {
                    set = c;
                }
            }
            MTLCounterSampleBufferDescriptor* sd = [MTLCounterSampleBufferDescriptor new];
            sd.counterSet = set;
            sd.storageMode = MTLStorageModeShared;
            sd.sampleCount = 256;
            id<MTLCounterSampleBuffer> sb = set ? [dev newCounterSampleBufferWithDescriptor:sd
                                                                                      error:nil]
                                                : nil;
            CHECK(sb != nil, "timestamp sample buffer");
            if (sb) {
                id<MTLCommandBuffer> c = [queue commandBuffer];
                MTLAccelerationStructurePassDescriptor* apd =
                    [MTLAccelerationStructurePassDescriptor accelerationStructurePassDescriptor];
                apd.sampleBufferAttachments[0].sampleBuffer = sb;
                apd.sampleBufferAttachments[0].startOfEncoderSampleIndex = 2;
                apd.sampleBufferAttachments[0].endOfEncoderSampleIndex = 3;
                id<MTLAccelerationStructureCommandEncoder> a =
                    [c accelerationStructureCommandEncoderWithDescriptor:apd];
                [a buildAccelerationStructure:accel descriptor:desc scratchBuffer:scratch
                          scratchBufferOffset:0];
                [a endEncoding];
                MTLComputePassDescriptor* cpd = [MTLComputePassDescriptor computePassDescriptor];
                cpd.sampleBufferAttachments[0].sampleBuffer = sb;
                cpd.sampleBufferAttachments[0].startOfEncoderSampleIndex = 4;
                cpd.sampleBufferAttachments[0].endOfEncoderSampleIndex = 5;
                id<MTLComputeCommandEncoder> e = [c computeCommandEncoderWithDescriptor:cpd];
                [e setComputePipelineState:sync];
                [e setBuffer:soup offset:0 atIndex:0];
                [e dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                [e endEncoding];
                [c commit];
                [c waitUntilCompleted];
                NSData* data = [sb resolveCounterRange:NSMakeRange(2, 4)];
                const auto* ts = static_cast<const MTLCounterResultTimestamp*>(data.bytes);
                CHECK(data && ts[0].timestamp && ts[1].timestamp >= ts[0].timestamp &&
                          ts[3].timestamp >= ts[2].timestamp,
                      "build/compute timestamps");
            }
        }
        if (bench) {
            for (u32 n : {500000u, 1u << 20, 2u << 20, 4u << 20}) {
                Bench(dev, queue, trace, n);
            }
        }
    }
    if (failures) {
        std::printf("rt-metal-test: %d failures\n", failures);
        return 1;
    }
    std::printf("rt-metal-test: OK\n");
    return 0;
}
