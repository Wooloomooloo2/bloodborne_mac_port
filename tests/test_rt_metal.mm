// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport ray tracing (mtl_ray_tracing.h; history in docs/spikes/RT_METAL_SPIKE.md): the kernels on
// plain Metal, and the quality table. Compiles
// the MSL the renderer compiles at startup, gathers a hand-built frame (16-bit indices with a
// base-vertex bias and a restart marker, a non-indexed instanced draw) from clip positions,
// checks the soup against clip -> view on the CPU, builds the acceleration structure and runs
// the primary-ray view, the shadow view and the render-pass composite through a one-instance
// TLAS (as the BLAS cache does), and the cache's instance transform maths on the CPU.
//
//   clang++ -std=c++20 -fobjc-arc -Igpu/shim -Igpu/shadps4 tests/test_rt_metal.mm \
//       -framework Metal -framework Foundation -o out/rt-metal-test && out/rt-metal-test
//
// Built with BB_RT_RENDERER_TEST (CMake target rt-renderer-test, linked with libbbgpu) it also
// drives the renderer's Vulkan::RayTracing through a Metal::Device and Scheduler: nothing is
// captured or allocated before the first turn-on; after it the live on/off (rt_live) keeps the
// scene built while off, writes nothing into the mask while off,
// traces again without a rebuild when turned back on, and Disable blocks it for the session.

#import <Metal/Metal.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "video_core/renderer_metal/mtl_ray_tracing_shaders.h"
#include "video_core/renderer_metal/mtl_rt_cache_policy.h"
#ifdef BB_RT_RENDERER_TEST
#include "bbport_settings.h"
#include "shader_recompiler/runtime_info.h"
#include "video_core/renderer_metal/mtl_device.h"
#include "video_core/renderer_metal/mtl_ray_tracing.h"
#include "video_core/renderer_vulkan/vk_scheduler.h"
#endif

using namespace Vulkan::RtShaders;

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

/// The trace result's .r (visibility; RG16Float: .g is the share deferred to the game's mask).
float ResultAt(id<MTLTexture> t, u32 x, u32 y, u32 channel = 0) {
    __fp16 v[2] = {0, 0};
    const u32 channels = t.pixelFormat == MTLPixelFormatRG16Float ? 2 : 1;
    [t getBytes:v bytesPerRow:W * 2 * channels fromRegion:MTLRegionMake2D(x, y, 1, 1)
        mipmapLevel:0];
    return float(v[std::min(channel, channels - 1)]);
}

/// A TLAS of one instance of `blas` (MTLPackedFloat4x3 `packed`), as the renderer builds it.
struct Tlas {
    id<MTLAccelerationStructure> as;
    id<MTLBuffer> scratch, instances;
    MTLInstanceAccelerationStructureDescriptor* desc;
};
Tlas MakeTlas(id<MTLDevice> dev, id<MTLAccelerationStructure> blas,
              const std::array<float, 12>& packed, u32 mask = 0xff) {
    Tlas t{};
    MTLAccelerationStructureInstanceDescriptor d{};
    std::memcpy(&d.transformationMatrix, packed.data(), sizeof(packed));
    d.options = MTLAccelerationStructureInstanceOptionOpaque;
    d.mask = mask;
    d.accelerationStructureIndex = 0;
    t.instances = [dev newBufferWithBytes:&d length:sizeof(d) options:MTLResourceStorageModeShared];
    // Sized as the renderer does: for many instances, with no BLAS list yet.
    MTLInstanceAccelerationStructureDescriptor* sizing =
        [MTLInstanceAccelerationStructureDescriptor descriptor];
    sizing.instanceCount = 8192;
    sizing.instancedAccelerationStructures = @[];
    sizing.usage = MTLAccelerationStructureUsagePreferFastBuild;
    const MTLAccelerationStructureSizes sizes = [dev accelerationStructureSizesWithDescriptor:sizing];
    CHECK(sizes.accelerationStructureSize > 0, "TLAS sizes for 8192 instances");
    t.as = [dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    t.scratch = [dev newBufferWithLength:std::max<u64>(sizes.buildScratchBufferSize, 16)
                                 options:MTLResourceStorageModePrivate];
    t.desc = [MTLInstanceAccelerationStructureDescriptor descriptor];
    t.desc.instancedAccelerationStructures = @[ blas ];
    t.desc.instanceCount = 1;
    t.desc.instanceDescriptorBuffer = t.instances;
    t.desc.instanceDescriptorType = MTLAccelerationStructureInstanceDescriptorTypeDefault;
    t.desc.usage = MTLAccelerationStructureUsagePreferFastBuild;
    return t;
}

std::array<float, 12> Identity3x4() {
    return {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
}

/// Rotation about an axis (unit) by `angle`, then translation `t`: rows [R | t].
std::array<float, 12> Rigid(std::array<float, 3> a, float angle, std::array<float, 3> t) {
    const float c = std::cos(angle), s = std::sin(angle), k = 1 - c;
    return {c + a[0] * a[0] * k,        a[0] * a[1] * k - a[2] * s, a[0] * a[2] * k + a[1] * s, t[0],
            a[1] * a[0] * k + a[2] * s, c + a[1] * a[1] * k,        a[1] * a[2] * k - a[0] * s, t[1],
            a[2] * a[0] * k - a[1] * s, a[2] * a[1] * k + a[0] * s, c + a[2] * a[2] * k,        t[2]};
}
std::array<float, 12> InverseRigid(const std::array<float, 12>& m) {
    std::array<float, 12> r{};
    for (int i = 0; i < 3; ++i) {
        for (int j = 0; j < 3; ++j) {
            r[i * 4 + j] = m[j * 4 + i];
        }
    }
    for (int i = 0; i < 3; ++i) {
        r[i * 4 + 3] = -(r[i * 4 + 0] * m[3] + r[i * 4 + 1] * m[7] + r[i * 4 + 2] * m[11]);
    }
    return r;
}
std::array<float, 3> Apply(const std::array<float, 12>& m, std::array<float, 3> p) {
    return {m[0] * p[0] + m[1] * p[1] + m[2] * p[2] + m[3],
            m[4] * p[0] + m[5] * p[1] + m[6] * p[2] + m[7],
            m[8] * p[0] + m[9] * p[1] + m[10] * p[2] + m[11]};
}
/// The packed (column-major 4x3) instance transform applied to a point.
std::array<float, 3> ApplyPacked(const std::array<float, 12>& c, std::array<float, 3> p) {
    return {c[0] * p[0] + c[3] * p[1] + c[6] * p[2] + c[9],
            c[1] * p[0] + c[4] * p[1] + c[7] * p[2] + c[10],
            c[2] * p[0] + c[5] * p[1] + c[8] * p[2] + c[11]};
}

/// BLAS cache maths: a point stored in the view of the frame that built the BLAS, moved by
/// view_now * inverse(view_built), is the point seen with the current view.
void TestInstanceTransform() {
    const auto built = Rigid({0.0f, 1.0f, 0.0f}, 0.4f, {3.0f, -1.0f, 12.0f});
    const auto now = Rigid({0.6f, 0.8f, 0.0f}, -1.1f, {-7.0f, 2.5f, 4.0f});
    const auto m = InstanceTransform(now, InverseRigid(built));
    for (const auto world : {std::array<float, 3>{1, 2, 3}, {-40, 5, 100}, {0, 0, 0}}) {
        const auto got = ApplyPacked(m, Apply(built, world));
        const auto want = Apply(now, world);
        for (int k = 0; k < 3; ++k) {
            CHECK(std::fabs(got[k] - want[k]) < 1e-3f, "instance transform %d: %g, want %g", k,
                  got[k], want[k]);
        }
    }
}

/// Alpha-tested casters: the recompiler's discard flag, or the game's DB_SHADER_CONTROL with
/// KILL_ENABLE (bit 6). At the owner's spot the ground clutter (ps 1c3953c6) and a ground
/// layer (dbeccd9c) kill pixels with has_discard false (DB_SHADER_CONTROL 0x60); as opaque
/// cards they shadowed most of the ground.
void TestAlphaTestedCaster() {
    CHECK(!Vulkan::RtAlphaTested(false, 0x10u), "opaque (DB_SHADER_CONTROL 0x10, no discard)");
    CHECK(Vulkan::RtAlphaTested(false, 0x60u), "KILL_ENABLE set, no discard flag: alpha-tested");
    CHECK(Vulkan::RtAlphaTested(false, 0x40u), "KILL_ENABLE alone: alpha-tested");
    CHECK(Vulkan::RtAlphaTested(true, 0x10u), "discard flag: alpha-tested");
    CHECK(!Vulkan::RtAlphaTested(false, 0xffffffbfu), "every other DB_SHADER_CONTROL bit: opaque");
}

/// Writes cascade 0 (floats 112-127, row-major, input (ndc x, ndc y, depth, 1)) of an orthographic
/// light looking along -l_view (l_view: the view-space direction toward the light), as the game's
/// scene constants carry it: light rows (u, v, l) in view space, composed with the inverse of
/// the camera projection's (view -> ndc, depth) mapping.
void PutCascade(float* scene, std::array<float, 3> l, std::array<float, 4> proj) {
    const float ln = std::sqrt(l[0] * l[0] + l[1] * l[1] + l[2] * l[2]);
    l = {l[0] / ln, l[1] / ln, l[2] / ln};
    std::array<float, 3> up = std::fabs(l[1]) < 0.9f ? std::array<float, 3>{0, 1, 0}
                                                      : std::array<float, 3>{1, 0, 0};
    auto cross = [](std::array<float, 3> a, std::array<float, 3> b) {
        return std::array<float, 3>{a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2],
                                    a[0] * b[1] - a[1] * b[0]};
    };
    auto u = cross(up, l);
    const float un = std::sqrt(u[0] * u[0] + u[1] * u[1] + u[2] * u[2]);
    u = {u[0] / un, u[1] / un, u[2] / un};
    const auto v = cross(l, u);
    const float n[4][4] = {{u[0], u[1], u[2], 0.05f}, {v[0], v[1], v[2], -0.1f},
                           {l[0] * 0.01f, l[1] * 0.01f, l[2] * 0.01f, 0.5f}, {0, 0, 0, 1}};
    // (ndc x, ndc y, depth, 1) * z = H (x, y, z, 1); H^-1:
    const float xs_ = proj[0], ys_ = proj[1], zs_ = proj[2], zw = proj[3];
    const float hinv[4][4] = {{1 / xs_, 0, 0, 0}, {0, 1 / ys_, 0, 0}, {0, 0, 0, 1},
                              {0, 0, 1 / zw, -zs_ / zw}};
    for (int r = 0; r < 4; ++r) {
        for (int c = 0; c < 4; ++c) {
            float sum = 0.0f;
            for (int k = 0; k < 4; ++k) {
                sum += n[r][k] * hinv[k][c];
            }
            scene[112 + r * 4 + c] = sum;
        }
    }
}

/// The moon direction: floats 80-82 of the game's scene constants (cbSceneParam, 864 bytes: far
/// plane 3000, 1 / far, render size; the view at 8-19) hold the world direction toward the moon.
/// Logged in play at the owner's spot: constant while the camera turns and moves. The 288-byte
/// cbLight buffers the tracer read before are point lights (a view-space position and a radius in
/// float4 [0]; the shadowed directional draw's own cbLight is all zero), so the "moon" swung with
/// the camera and with whichever point light was drawn last.
void TestMoonFromScene() {
    std::vector<float> scene(216, 0.0f);
    scene[0] = 3000.0f, scene[1] = 1.0f / 3000.0f, scene[4] = 1708.0f, scene[5] = 960.0f;
    scene[80] = 0.6958f, scene[81] = 0.6157f, scene[82] = -0.3699f;
    std::array<float, 3> dir{};
    CHECK(MoonFromSceneParams(scene.data(), dir), "scene constants: a moon");
    const float n = std::sqrt(0.6958f * 0.6958f + 0.6157f * 0.6157f + 0.3699f * 0.3699f);
    CHECK(std::fabs(dir[0] - 0.6958f / n) < 1e-5f && std::fabs(dir[1] - 0.6157f / n) < 1e-5f &&
              std::fabs(dir[2] + 0.3699f / n) < 1e-5f,
          "moon %g %g %g", dir[0], dir[1], dir[2]);
    // A point-light batch of the same size (07d07cf3: position, radius, colour): not the scene.
    std::vector<float> batch(216, 0.0f);
    batch[1] = 0.33f, batch[2] = 4.2f, batch[3] = 0.08163f, batch[4] = 0.4671f;
    CHECK(!MoonFromSceneParams(batch.data(), dir), "point-light batch: no moon");
    // Scene constants without a unit direction there: no moon (never a position or garbage).
    scene[80] = -33.4f, scene[81] = 14.2f, scene[82] = 31.6f;
    CHECK(!MoonFromSceneParams(scene.data(), dir), "not a unit vector: no moon");
    scene[80] = scene[81] = scene[82] = 0.0f;
    CHECK(!MoonFromSceneParams(scene.data(), dir), "zero: no moon");
    CHECK(!MoonFromSceneParams(nullptr, dir), "no buffer: no moon");

    // The moon is checked against the game's own cascade (review I2): the light direction of
    // cascade 0 (its null direction in view space) rotated to world must agree (|cos| >= 0.99).
    // A unit vector that is not the light (a camera forward, a fog direction) is rejected.
    const std::array<float, 4> proj{1.428f, 2.539f, 1.0f, -0.05007f};
    const std::array<float, 3> moon{0.6958f / n, 0.6157f / n, -0.3699f / n};
    const std::array<float, 12> ident{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
    std::vector<float> sc(216, 0.0f);
    PutCascade(sc.data(), moon, proj); // camera = world
    float agree = MoonCascadeAgreement(sc.data(), proj, ident, moon);
    CHECK(agree > 0.999f, "cascade of the moon, camera = world: agreement %g", agree);
    agree = MoonCascadeAgreement(sc.data(), proj, ident, {0.0f, 0.0f, 1.0f});
    CHECK(agree < 0.99f, "camera forward in the moon slot: agreement %g, want < 0.99", agree);
    // A camera turned 90 degrees about y, 3 units up: view -> world rows; the cascade is built in
    // view space (the moon rotated into the camera's frame).
    const std::array<float, 12> inv{0, 0, 1, 5, 0, 1, 0, 3, -1, 0, 0, -2}; // view -> world
    const std::array<float, 3> moon_view{inv[0] * moon[0] + inv[4] * moon[1] + inv[8] * moon[2],
                                         inv[1] * moon[0] + inv[5] * moon[1] + inv[9] * moon[2],
                                         inv[2] * moon[0] + inv[6] * moon[1] + inv[10] * moon[2]};
    std::fill(sc.begin(), sc.end(), 0.0f);
    PutCascade(sc.data(), moon_view, proj);
    agree = MoonCascadeAgreement(sc.data(), proj, inv, moon);
    CHECK(agree > 0.999f, "turned camera: agreement %g", agree);
    agree = MoonCascadeAgreement(sc.data(), proj, ident, moon);
    CHECK(agree < 0.99f, "turned camera, rotation ignored: agreement %g, want < 0.99", agree);
    std::fill(sc.begin(), sc.end(), 0.0f);
    agree = MoonCascadeAgreement(sc.data(), proj, ident, moon);
    CHECK(agree < 0.99f, "no cascade (zeros): agreement %g, want < 0.99", agree);
    CHECK(MoonCascadeAgreement(nullptr, proj, ident, moon) < 0.99f, "no buffer");
}

/// Shadow length follows the caster (owner's report: "the shadows are all equal length, not
/// influenced by the object"). A ground plane (view y = -4) seen from above, two posts standing
/// on it at z = 10 (heights 1 and 3), the moon 45 degrees up behind the camera: each post's
/// shadow runs from its foot away from the camera for its own height. The moon mask's trace
/// (mode 3, 1.5-degree disc, 2 rays, the renderer's ray lengths) at 512x512.
void TestShadowLength(id<MTLDevice> dev, id<MTLCommandQueue> queue,
                      id<MTLComputePipelineState> trace) {
    constexpr u32 S = 512;
    constexpr float ground = -4.0f;
    // Posts: a 1-wide vertical quad facing the camera, x centre -2 (height 1) and +2 (height 3).
    std::vector<float> soup;
    const auto post = [&](float xc, float h) {
        const float x0 = xc - 0.5f, x1 = xc + 0.5f, y0 = ground, y1 = ground + h, z = 10.0f;
        const float v[6][3] = {{x0, y0, z}, {x1, y0, z}, {x0, y1, z},
                               {x0, y1, z}, {x1, y0, z}, {x1, y1, z}};
        for (const auto& p : v) {
            soup.insert(soup.end(), {p[0], p[1], p[2]});
        }
    };
    post(-2.0f, 1.0f);
    post(2.0f, 3.0f);
    const u32 tris = u32(soup.size() / 9);
    id<MTLBuffer> vb = [dev newBufferWithBytes:soup.data() length:soup.size() * 4
                                       options:MTLResourceStorageModeShared];
    MTLAccelerationStructureTriangleGeometryDescriptor* g =
        [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    g.vertexBuffer = vb;
    g.vertexStride = 12;
    g.vertexFormat = MTLAttributeFormatFloat3;
    g.triangleCount = tris;
    g.opaque = YES;
    MTLPrimitiveAccelerationStructureDescriptor* desc =
        [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    desc.geometryDescriptors = @[ g ];
    const MTLAccelerationStructureSizes sizes = [dev accelerationStructureSizesWithDescriptor:desc];
    id<MTLAccelerationStructure> blas =
        [dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    id<MTLBuffer> scratch = [dev newBufferWithLength:std::max<u64>(sizes.buildScratchBufferSize, 16)
                                             options:MTLResourceStorageModePrivate];
    Tlas tlas = MakeTlas(dev, blas, InstanceTransform(Identity3x4(), Identity3x4()));

    // Depth: the ground where a pixel's ray meets y = ground (rows below the horizon); the posts
    // themselves are not in the depth (only the ground receives).
    const auto tex = [&](MTLPixelFormat f, MTLTextureUsage u) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                                                                    width:S
                                                                                   height:S
                                                                                mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = u;
        return [dev newTextureWithDescriptor:d];
    };
    id<MTLTexture> depth = tex(MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
    id<MTLTexture> result =
        tex(MTLPixelFormatRG16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    std::vector<float> dd(S * S, 1.0f);
    for (u32 y = 0; y < S; ++y) {
        const float ndc_y = 1.0f - (float(y) + 0.5f) / float(S) * 2.0f;
        if (ndc_y < -1e-3f) {
            const float z = ys * ground / ndc_y; // ndc_y = ys * y_view / z
            for (u32 x = 0; x < S; ++x) {
                dd[y * S + x] = zs + zo / z;
            }
        }
    }
    [depth replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:dd.data()
             bytesPerRow:S * 4];

    TraceParams tp{};
    tp.proj = {xs, ys, zs, zo};
    const float k = 1.0f / std::sqrt(2.0f);
    tp.light = {0.0f, k, -k, 150.0f}; // toward the moon: up, behind the camera
    tp.size = {float(S), float(S)};
    tp.trace_size = {S, S};
    tp.mode = 3;
    tp.scale = 1;
    tp.bias = 0.02f;
    tp.frame = 1;
    tp.rays = 2;
    tp.cone = std::tan(0.75f * 3.14159265f / 180.0f);
    tp.depth_tol = 0.02f;
    tp.mask_size = {float(S), float(S)};
    tp.ray_far = 400.0f;
    tp.ray_per_depth = 1.0f;
    tp.strength = 1.0f;
    id<MTLCommandBuffer> c = [queue commandBuffer];
    id<MTLAccelerationStructureCommandEncoder> a = [c accelerationStructureCommandEncoder];
    [a buildAccelerationStructure:blas descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
    [a endEncoding];
    a = [c accelerationStructureCommandEncoder];
    [a buildAccelerationStructure:tlas.as descriptor:tlas.desc scratchBuffer:tlas.scratch
              scratchBufferOffset:0];
    [a endEncoding];
    id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
    [t useResource:blas usage:MTLResourceUsageRead];
    [t setComputePipelineState:trace];
    [t setBytes:&tp length:sizeof(tp) atIndex:0];
    [t setAccelerationStructure:tlas.as atBufferIndex:1];
    [t setTexture:depth atIndex:0];
    [t setTexture:result atIndex:1];
    [t dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [t endEncoding];
    [c commit];
    [c waitUntilCompleted];
    CHECK(c.status == MTLCommandBufferStatusCompleted, "shadow length: status %ld",
          (long)c.status);

    // The far end of each post's shadow on the ground (view z of the farthest shadowed ground
    // pixel within the post's width), and nothing shadowed beside the posts.
    std::vector<__fp16> px(S * S * 2);
    [result getBytes:px.data() bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S)
         mipmapLevel:0];
    float far_end[2] = {0.0f, 0.0f};
    u32 stray = 0;
    for (u32 y = 0; y < S; ++y) {
        const float ndc_y = 1.0f - (float(y) + 0.5f) / float(S) * 2.0f;
        if (ndc_y >= -1e-3f) {
            continue;
        }
        const float z = ys * ground / ndc_y;
        for (u32 x = 0; x < S; ++x) {
            const float ndc_x = (float(x) + 0.5f) / float(S) * 2.0f - 1.0f;
            const float vx = ndc_x * z / xs;
            if (float(px[(y * S + x) * 2]) >= 0.5f) {
                continue; // lit
            }
            if (std::fabs(vx + 2.0f) < 0.4f) {
                far_end[0] = std::max(far_end[0], z);
            } else if (std::fabs(vx - 2.0f) < 0.4f) {
                far_end[1] = std::max(far_end[1], z);
            } else if (std::fabs(vx + 2.0f) > 0.6f && std::fabs(vx - 2.0f) > 0.6f) {
                ++stray;
            }
        }
    }
    const float len_short = far_end[0] - 10.0f, len_tall = far_end[1] - 10.0f;
    CHECK(std::fabs(len_short - 1.0f) < 0.2f, "1-unit post: shadow %g units long, want 1",
          len_short);
    CHECK(std::fabs(len_tall - 3.0f) < 0.3f, "3-unit post: shadow %g units long, want 3",
          len_tall);
    CHECK(stray == 0, "%u shadowed ground pixels beside the posts", stray);
}

/// The quality table (bbport.ini ray_tracing_quality): shadow trace scale, rays, build budget.
/// rt_trace mode 6, ambient occlusion: a surface facing the camera at z = 10 and a sheet 0.3 in
/// front of its left half. Under the sheet a cosine-weighted ray at polar angle t meets it at
/// 0.3 / cos t and counts 1 - (distance / radius)^2 while that is inside the radius: with radius
/// 1 and gap g the occlusion is (1 - g^2) - g^2 ln(1 / g^2). The open half and a radius shorter than
/// the gap see nothing.
void TestAmbientOcclusion(id<MTLDevice> dev, id<MTLCommandQueue> queue,
                          id<MTLComputePipelineState> trace, id<MTLLibrary> lib) {
    constexpr u32 S = 64;
    const float z = 10.0f, gap = 0.3f;
    const float x0 = -30.0f, x1 = 0.0f, y0 = -30.0f, y1 = 30.0f, zq = z - gap;
    const float v[6][3] = {{x0, y0, zq}, {x1, y0, zq}, {x0, y1, zq},
                           {x0, y1, zq}, {x1, y0, zq}, {x1, y1, zq}};
    id<MTLBuffer> vb = [dev newBufferWithBytes:v length:sizeof(v)
                                       options:MTLResourceStorageModeShared];
    MTLAccelerationStructureTriangleGeometryDescriptor* g =
        [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    g.vertexBuffer = vb;
    g.vertexStride = 12;
    g.vertexFormat = MTLAttributeFormatFloat3;
    g.triangleCount = 2;
    g.opaque = YES;
    MTLPrimitiveAccelerationStructureDescriptor* desc =
        [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    desc.geometryDescriptors = @[ g ];
    const MTLAccelerationStructureSizes sizes = [dev accelerationStructureSizesWithDescriptor:desc];
    id<MTLAccelerationStructure> blas =
        [dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    id<MTLBuffer> scratch = [dev newBufferWithLength:std::max<u64>(sizes.buildScratchBufferSize, 16)
                                             options:MTLResourceStorageModePrivate];
    Tlas tlas = MakeTlas(dev, blas, InstanceTransform(Identity3x4(), Identity3x4()));
    const auto tex = [&](MTLPixelFormat f, MTLTextureUsage u) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                                                                    width:S
                                                                                   height:S
                                                                                mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = u;
        return [dev newTextureWithDescriptor:d];
    };
    id<MTLTexture> depth = tex(MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
    id<MTLTexture> result =
        tex(MTLPixelFormatRG16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    std::vector<float> dd(S * S, zs + zo / z);
    [depth replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:dd.data()
             bytesPerRow:S * 4];
    bool built = false;
    const auto run = [&](float radius, u32 rays, u32 frame) {
        TraceParams tp{};
        tp.proj = {xs, ys, zs, zo};
        tp.light = {0.0f, 0.0f, 0.0f, radius};
        tp.size = {float(S), float(S)};
        tp.trace_size = {S, S};
        tp.mode = 6;
        tp.scale = 1;
        tp.bias = 0.02f;
        tp.frame = frame;
        tp.rays = rays;
        tp.depth_tol = 0.02f;
        tp.mask_size = {float(S), float(S)};
        id<MTLCommandBuffer> c = [queue commandBuffer];
        if (!built) {
            built = true;
            id<MTLAccelerationStructureCommandEncoder> a = [c accelerationStructureCommandEncoder];
            [a buildAccelerationStructure:blas descriptor:desc scratchBuffer:scratch
                      scratchBufferOffset:0];
            [a endEncoding];
            a = [c accelerationStructureCommandEncoder];
            [a buildAccelerationStructure:tlas.as descriptor:tlas.desc scratchBuffer:tlas.scratch
                      scratchBufferOffset:0];
            [a endEncoding];
        }
        id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
        [t useResource:blas usage:MTLResourceUsageRead];
        [t setComputePipelineState:trace];
        [t setBytes:&tp length:sizeof(tp) atIndex:0];
        [t setAccelerationStructure:tlas.as atBufferIndex:1];
        [t setTexture:depth atIndex:0];
        [t setTexture:result atIndex:1];
        [t dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [c commit];
        [c waitUntilCompleted];
    };
    // The mean over a block of pixels (x from `xa`), rows 16-47.
    const auto mean = [&](u32 xa, u32 n) {
        std::vector<__fp16> px(S * S * 2);
        [result getBytes:px.data() bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(0, 0, S, S)
             mipmapLevel:0];
        double sum = 0.0;
        for (u32 y = 16; y < 48; ++y) {
            for (u32 x = xa; x < xa + n; ++x) {
                sum += double(px[(y * S + x) * 2]);
            }
        }
        return float(sum / double(32 * n));
    };
    run(1.0f, 8, 1);
    // (The rays start bias x (1 + z / 100) above the surface: the gap they see.)
    const float g2 = (gap - 0.02f * (1.0f + 0.01f * z)) * (gap - 0.02f * (1.0f + 0.01f * z));
    const float want = 1.0f - ((1.0f - g2) - g2 * std::log(1.0f / g2));
    CHECK(std::abs(mean(4, 12) - want) < 0.03f, "under the sheet, 8 rays: %g (want %g)",
          mean(4, 12), want);
    CHECK(mean(48, 12) > 0.999f, "open half: %g (want 1)", mean(48, 12));
    // One ray a pixel: the same on average, and another pattern on another frame.
    run(1.0f, 1, 1);
    const float one = mean(4, 12);
    const float first = ResultAt(result, 8, 20) + ResultAt(result, 9, 20) * 2.0f +
                        ResultAt(result, 10, 21) * 4.0f + ResultAt(result, 11, 22) * 8.0f;
    CHECK(std::abs(one - want) < 0.08f, "under the sheet, 1 ray: %g (want %g)", one, want);
    run(1.0f, 1, 2);
    const float second = ResultAt(result, 8, 20) + ResultAt(result, 9, 20) * 2.0f +
                         ResultAt(result, 10, 21) * 4.0f + ResultAt(result, 11, 22) * 8.0f;
    CHECK(first != second, "1 ray: frames 1 and 2 give the same pattern (%g)", first);
    // A radius shorter than the gap: nothing in reach.
    run(0.2f, 8, 1);
    CHECK(mean(4, 12) > 0.999f, "radius 0.2 under a sheet at 0.3: %g (want 1)", mean(4, 12));

    // rt_ao: the filtered result times the game's occlusion (red only: the texture's other
    // channels hold a packed depth), by `strength`; rt_ao_replace: in its place.
    run(1.0f, 8, 1);
    id<MTLTexture> target = tex(MTLPixelFormatRGBA8Unorm,
                                MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    const auto resolve = [&](NSString* fragment, bool multiply, float strength) {
        std::vector<u8> init(S * S * 4);
        for (u32 i = 0; i < S * S; ++i) {
            init[i * 4] = 200, init[i * 4 + 1] = 100, init[i * 4 + 2] = 50, init[i * 4 + 3] = 25;
        }
        [target replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:init.data()
                  bytesPerRow:S * 4];
        MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [lib newFunctionWithName:@"rt_fs_vertex"];
        d.fragmentFunction = [lib newFunctionWithName:fragment];
        MTLRenderPipelineColorAttachmentDescriptor* a = d.colorAttachments[0];
        a.pixelFormat = MTLPixelFormatRGBA8Unorm;
        a.blendingEnabled = YES;
        a.writeMask = MTLColorWriteMaskRed;
        a.sourceRGBBlendFactor = multiply ? MTLBlendFactorZero : MTLBlendFactorSourceAlpha;
        a.destinationRGBBlendFactor =
            multiply ? MTLBlendFactorSourceColor : MTLBlendFactorOneMinusSourceAlpha;
        a.sourceAlphaBlendFactor = MTLBlendFactorZero;
        a.destinationAlphaBlendFactor = MTLBlendFactorOne;
        NSError* error = nil;
        id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:d error:&error];
        CHECK(pso != nil, "%s pipeline: %s", fragment.UTF8String,
              error ? error.localizedDescription.UTF8String : "");
        if (!pso) {
            return;
        }
        TraceParams tp{};
        tp.proj = {xs, ys, zs, zo};
        tp.size = {float(S), float(S)};
        tp.trace_size = {S, S};
        tp.mode = 6;
        tp.scale = 1;
        tp.cone = 1.0f; // the power
        tp.depth_tol = 0.02f;
        tp.mask_size = {float(S), float(S)};
        tp.strength = strength;
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = target;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rp];
        [r setRenderPipelineState:pso];
        [r setFragmentBytes:&tp length:sizeof(tp) atIndex:0];
        [r setFragmentTexture:result atIndex:0];
        [r setFragmentTexture:depth atIndex:1];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        [c commit];
        [c waitUntilCompleted];
    };
    const auto pixel = [&](u32 x, u32 y) {
        std::array<u8, 4> px{};
        [target getBytes:px.data() bytesPerRow:S * 4 fromRegion:MTLRegionMake2D(x, y, 1, 1)
             mipmapLevel:0];
        return px;
    };
    resolve(@"rt_ao", true, 1.0f);
    auto under = pixel(10, 32), open = pixel(54, 32);
    CHECK(std::abs(float(under[0]) - 200.0f * want) < 12.0f && open[0] == 200,
          "rt_ao: red under the sheet %u (want %.0f), open %u (want 200)", under[0],
          200.0f * want, open[0]);
    CHECK(under[1] == 100 && under[2] == 50 && under[3] == 25,
          "rt_ao: green, blue, alpha written (%u %u %u, want 100 50 25)", under[1], under[2],
          under[3]);
    resolve(@"rt_ao", true, 0.5f);
    under = pixel(10, 32);
    CHECK(std::abs(float(under[0]) - 200.0f * (1.0f - 0.5f * (1.0f - want))) < 8.0f,
          "rt_ao at half strength: red %u (want %.0f)", under[0],
          200.0f * (1.0f - 0.5f * (1.0f - want)));
    resolve(@"rt_ao_replace", false, 1.0f);
    under = pixel(10, 32), open = pixel(54, 32);
    CHECK(std::abs(float(under[0]) - 255.0f * want) < 14.0f && open[0] == 255 && under[2] == 50,
          "rt_ao_replace: red under the sheet %u (want %.0f), open %u (255), blue %u (50)",
          under[0], 255.0f * want, open[0], under[2]);
}

/// Reflections and bounce light: rt_lit (the lit scene and its mean colours), rt_bounce (the
/// ray and the colour of what it hits), rt_bounce_accum, rt_bounce_filter, and the fragments
/// that write them (rt_reflect, rt_gi).
void TestBounce(id<MTLDevice> dev, id<MTLCommandQueue> queue, id<MTLLibrary> lib) {
    using Vulkan::RtShaders::BounceParams;
    const auto kernel = [&](NSString* name) {
        NSError* e = nil;
        id<MTLComputePipelineState> pso =
            [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&e];
        CHECK(pso != nil, "%s pipeline: %s", name.UTF8String,
              e ? e.localizedDescription.UTF8String : "");
        return pso;
    };
    id<MTLComputePipelineState> lit_pso = kernel(@"rt_lit"), bounce_pso = kernel(@"rt_bounce");
    id<MTLComputePipelineState> accum_pso = kernel(@"rt_bounce_accum");
    id<MTLComputePipelineState> filter_pso = kernel(@"rt_bounce_filter");
    if (!lit_pso || !bounce_pso || !accum_pso || !filter_pso) {
        return;
    }
    constexpr u32 S = 64;
    const auto tex = [&](MTLPixelFormat f, MTLTextureUsage u, u32 size = S) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                                                                    width:size
                                                                                   height:size
                                                                                mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = u;
        return [dev newTextureWithDescriptor:d];
    };
    const MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    const auto fill = [&](id<MTLTexture> t, float r, float g, float b, float a) {
        std::vector<__fp16> px(size_t(t.width) * t.height * 4);
        for (size_t i = 0; i < px.size(); i += 4) {
            px[i] = r, px[i + 1] = g, px[i + 2] = b, px[i + 3] = a;
        }
        [t replaceRegion:MTLRegionMake2D(0, 0, t.width, t.height) mipmapLevel:0
               withBytes:px.data() bytesPerRow:t.width * 8];
    };
    const auto at = [&](id<MTLTexture> t, u32 x, u32 y) {
        __fp16 v[4] = {0, 0, 0, 0};
        [t getBytes:v bytesPerRow:t.width * 8 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];
        return std::array<float, 4>{float(v[0]), float(v[1]), float(v[2]), float(v[3])};
    };
    const auto near4 = [](const std::array<float, 4>& v, float r, float g, float b, float a,
                          float tol = 0.01f) {
        return std::abs(v[0] - r) < tol && std::abs(v[1] - g) < tol && std::abs(v[2] - b) < tol &&
               std::abs(v[3] - a) < tol;
    };
    // The scene the depth shows: a surface facing the camera at z = 10, the sky in the top row.
    const float z = 10.0f;
    id<MTLTexture> depth = tex(MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
    std::vector<float> dd(S * S, zs + zo / z);
    for (u32 x = 0; x < S; ++x) {
        dd[x] = 1.0f;
    }
    [depth replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:dd.data()
             bytesPerRow:S * 4];
    BounceParams base{};
    base.proj = base.prev_proj = {xs, ys, zs, zo};
    base.size = {float(S), float(S)};
    base.trace_size = {S, S};
    base.scale = 1;
    base.moon_scale = 1;
    base.depth_tol = 0.05f;

    // rt_lit: two colour inputs summed, the view depth, the moon's visibility as the weight.
    id<MTLTexture> ca = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
    id<MTLTexture> cb2 = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
    id<MTLTexture> moon = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
    id<MTLTexture> lit = tex(MTLPixelFormatRGBA16Float, rw);
    id<MTLTexture> sum_lit = tex(MTLPixelFormatRGBA16Float, rw);
    id<MTLTexture> sum_shadow = tex(MTLPixelFormatRGBA16Float, rw);
    fill(ca, 1.0f, 2.0f, 3.0f, 9.0f);
    fill(cb2, 0.5f, 0.5f, 0.5f, 9.0f);
    fill(moon, 0.25f, 0.0f, 0.0f, 0.0f);
    {
        BounceParams p = base;
        p.mode = 2;
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
        [t setComputePipelineState:lit_pso];
        [t setBytes:&p length:sizeof(p) atIndex:0];
        [t setTexture:depth atIndex:0];
        [t setTexture:ca atIndex:1];
        [t setTexture:cb2 atIndex:2];
        [t setTexture:ca atIndex:3];
        [t setTexture:moon atIndex:4];
        [t setTexture:lit atIndex:5];
        [t setTexture:sum_lit atIndex:6];
        [t setTexture:sum_shadow atIndex:7];
        [t dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [c commit];
        [c waitUntilCompleted];
        CHECK(near4(at(lit, 20, 20), 1.5f, 2.5f, 3.5f, 10.0f, 0.02f),
              "rt_lit: %g %g %g depth %g (want 1.5 2.5 3.5 at 10)", at(lit, 20, 20)[0],
              at(lit, 20, 20)[1], at(lit, 20, 20)[2], at(lit, 20, 20)[3]);
        CHECK(near4(at(sum_lit, 20, 20), 0.375f, 0.625f, 0.875f, 0.25f) &&
                  near4(at(sum_shadow, 20, 20), 1.125f, 1.875f, 2.625f, 0.75f),
              "rt_lit: moonlit sum %g weight %g, shadowed sum %g weight %g",
              at(sum_lit, 20, 20)[0], at(sum_lit, 20, 20)[3], at(sum_shadow, 20, 20)[0],
              at(sum_shadow, 20, 20)[3]);
        CHECK(near4(at(lit, 20, 0), 0, 0, 0, 0) && near4(at(sum_shadow, 20, 0), 0, 0, 0, 0),
              "rt_lit: the sky is not empty (%g, depth %g)", at(lit, 20, 0)[0], at(lit, 20, 0)[3]);
        // Without a moon trace everything counts as shadowed.
        p.moon_scale = 0;
        c = [queue commandBuffer];
        t = [c computeCommandEncoder];
        [t setComputePipelineState:lit_pso];
        [t setBytes:&p length:sizeof(p) atIndex:0];
        [t setTexture:depth atIndex:0];
        [t setTexture:ca atIndex:1];
        [t setTexture:cb2 atIndex:2];
        [t setTexture:ca atIndex:3];
        [t setTexture:depth atIndex:4];
        [t setTexture:lit atIndex:5];
        [t setTexture:sum_lit atIndex:6];
        [t setTexture:sum_shadow atIndex:7];
        [t dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [c commit];
        [c waitUntilCompleted];
        CHECK(near4(at(sum_lit, 20, 20), 0, 0, 0, 0) &&
                  near4(at(sum_shadow, 20, 20), 1.5f, 2.5f, 3.5f, 1.0f, 0.02f),
              "rt_lit without a moon: moonlit weight %g, shadowed weight %g",
              at(sum_lit, 20, 20)[3], at(sum_shadow, 20, 20)[3]);
    }

    // rt_bounce. A sheet 4 in front of the surface (z = 6, x and y in -1..1): the mirror ray
    // of a pixel at (x, y) on the surface comes back through (1.4 x, 1.4 y) there, so pixels
    // 32 and 34 of row 32 (x = 0.10, 0.52) hit it and pixel 40 (x = 1.77) passes it.
    const float v[6][3] = {{-1.0f, -1.0f, 6.0f}, {1.0f, -1.0f, 6.0f}, {-1.0f, 1.0f, 6.0f},
                           {-1.0f, 1.0f, 6.0f},  {1.0f, -1.0f, 6.0f}, {1.0f, 1.0f, 6.0f}};
    id<MTLBuffer> vb = [dev newBufferWithBytes:v length:sizeof(v)
                                       options:MTLResourceStorageModeShared];
    MTLAccelerationStructureTriangleGeometryDescriptor* g =
        [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    g.vertexBuffer = vb;
    g.vertexStride = 12;
    g.vertexFormat = MTLAttributeFormatFloat3;
    g.triangleCount = 2;
    g.opaque = YES;
    MTLPrimitiveAccelerationStructureDescriptor* desc =
        [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    desc.geometryDescriptors = @[ g ];
    const MTLAccelerationStructureSizes sizes = [dev accelerationStructureSizesWithDescriptor:desc];
    id<MTLAccelerationStructure> blas =
        [dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    id<MTLBuffer> scratch = [dev newBufferWithLength:std::max<u64>(sizes.buildScratchBufferSize, 16)
                                             options:MTLResourceStorageModePrivate];
    Tlas tlas = MakeTlas(dev, blas, InstanceTransform(Identity3x4(), Identity3x4()));
    {
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLAccelerationStructureCommandEncoder> a = [c accelerationStructureCommandEncoder];
        [a buildAccelerationStructure:blas descriptor:desc scratchBuffer:scratch
                  scratchBufferOffset:0];
        [a endEncoding];
        a = [c accelerationStructureCommandEncoder];
        [a buildAccelerationStructure:tlas.as descriptor:tlas.desc scratchBuffer:tlas.scratch
                  scratchBufferOffset:0];
        [a endEncoding];
        [c commit];
        [c waitUntilCompleted];
    }
    id<MTLTexture> normals = tex(MTLPixelFormatRGBA8Unorm, MTLTextureUsageShaderRead);
    const auto set_normal = [&](u8 r, u8 gr, u8 b) {
        std::vector<u8> px(S * S * 4);
        for (u32 i = 0; i < S * S; ++i) {
            px[i * 4] = r, px[i * 4 + 1] = gr, px[i * 4 + 2] = b, px[i * 4 + 3] = 255;
        }
        [normals replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:px.data()
                   bytesPerRow:S * 4];
    };
    set_normal(128, 128, 0);
    // The means: moonlit (1.6, 0.8, 0.4), shadowed (0.2, 0.2, 0.4).
    id<MTLTexture> mean_lit = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead, 1);
    id<MTLTexture> mean_shadow = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead, 1);
    fill(mean_lit, 0.8f, 0.4f, 0.2f, 0.5f);
    fill(mean_shadow, 0.1f, 0.1f, 0.2f, 0.5f);
    id<MTLTexture> result = tex(MTLPixelFormatRGBA16Float, rw);
    const auto bounce = [&](const BounceParams& p) {
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
        [t setComputePipelineState:bounce_pso];
        [t setBytes:&p length:sizeof(p) atIndex:0];
        [t setAccelerationStructure:tlas.as atBufferIndex:1];
        [t setTexture:depth atIndex:0];
        [t setTexture:normals atIndex:1];
        [t setTexture:lit atIndex:2];
        [t setTexture:mean_lit atIndex:3];
        [t setTexture:mean_shadow atIndex:4];
        [t setTexture:result atIndex:5];
        [t dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [c commit];
        [c waitUntilCompleted];
    };
    BounceParams rp = base;
    rp.mode = 0;
    rp.has_lit = 1;
    rp.range = 50.0f;
    rp.bias = 0.02f;
    rp.moon = {0.0f, 1.0f, 0.0f, 50.0f};
    // The lit copy shows the surface at 10 where the hit (at 6) lands: not what was hit. The
    // moon is free above the sheet: the moonlit mean. A ray that passes: alpha 0.
    fill(lit, 0.5f, 0.25f, 0.125f, 10.0f);
    bounce(rp);
    CHECK(near4(at(result, 32, 32), 1.6f, 0.8f, 0.4f, 1.0f) &&
              near4(at(result, 34, 32), 1.6f, 0.8f, 0.4f, 1.0f),
          "reflection of an unseen moonlit hit: %g %g %g alpha %g (want 1.6 0.8 0.4, 1)",
          at(result, 32, 32)[0], at(result, 32, 32)[1], at(result, 32, 32)[2],
          at(result, 32, 32)[3]);
    CHECK(near4(at(result, 40, 32), 0.2f, 0.2f, 0.4f, 0.0f),
          "a reflection ray that hits nothing: alpha %g (want 0), colour %g (want 0.2)",
          at(result, 40, 32)[3], at(result, 40, 32)[0]);
    CHECK(near4(at(result, 20, 0), 0, 0, 0, 0), "the sky reflects (alpha %g)", at(result, 20, 0)[3]);
    // No moon known: the shadowed mean.
    rp.moon = {0.0f, 1.0f, 0.0f, 0.0f};
    bounce(rp);
    CHECK(near4(at(result, 32, 32), 0.2f, 0.2f, 0.4f, 1.0f),
          "reflection of an unseen hit without a moon: %g %g %g (want 0.2 0.2 0.4)",
          at(result, 32, 32)[0], at(result, 32, 32)[1], at(result, 32, 32)[2]);
    // The lit copy shows the hit's depth there: its colour.
    fill(lit, 0.5f, 0.25f, 0.125f, 6.0f);
    bounce(rp);
    CHECK(near4(at(result, 32, 32), 0.5f, 0.25f, 0.125f, 1.0f),
          "reflection of a hit seen in the last frame: %g %g %g (want 0.5 0.25 0.125)",
          at(result, 32, 32)[0], at(result, 32, 32)[1], at(result, 32, 32)[2]);
    // No lit copy: the mean again.
    rp.has_lit = 0;
    bounce(rp);
    CHECK(near4(at(result, 32, 32), 0.2f, 0.2f, 0.4f, 1.0f), "without a lit copy: %g (want 0.2)",
          at(result, 32, 32)[0]);
    rp.has_lit = 1;
    // The G-buffer normal: facing the camera it changes nothing; tilted (0.6, 0, -0.8) the
    // centre's mirror ray leaves sideways and passes the sheet.
    rp.has_normal = 1;
    bounce(rp);
    CHECK(at(result, 32, 32)[3] == 1.0f, "G-buffer normal facing the camera: alpha %g (want 1)",
          at(result, 32, 32)[3]);
    set_normal(204, 128, 26);
    bounce(rp);
    CHECK(at(result, 32, 32)[3] == 0.0f, "tilted G-buffer normal: alpha %g (want 0)",
          at(result, 32, 32)[3]);
    set_normal(128, 128, 0);
    rp.has_normal = 0;
    // A ray shorter than the way to the sheet.
    rp.range = 3.0f;
    bounce(rp);
    CHECK(at(result, 32, 32)[3] == 0.0f, "a reflection ray of 3 for a sheet at 4: alpha %g",
          at(result, 32, 32)[3]);
    rp.range = 50.0f;

    // Bounce light (mode 1): cosine-weighted rays. The sheet (2 x 2 at 4) takes
    // 2/pi x 2 x (x / sqrt(1 + x^2)) atan(x / sqrt(1 + x^2)), x = 1/4, = 0.0735 of them from the
    // centre; the colour is what the hit gives above the shadowed mean
    // (0.5 0.25 0.125 - 0.2 0.2 0.4).
    rp.mode = 1;
    rp.clamp_to = 4.0f;
    double hits = 0.0, missed_light = 0.0;
    std::array<float, 4> sample{};
    for (u32 frame = 0; frame < 64; ++frame) {
        rp.frame = frame;
        bounce(rp);
        for (u32 y = 30; y < 34; ++y) {
            for (u32 x = 30; x < 34; ++x) {
                const auto px = at(result, x, y);
                hits += px[3];
                if (px[3] == 1.0f) {
                    sample = px;
                } else {
                    missed_light += double(px[0] + px[1] + px[2]);
                }
            }
        }
    }
    CHECK(missed_light == 0.0, "bounce rays that hit nothing bring light (%g in all)",
          missed_light);
    const float share = float(hits / (64.0 * 16.0));
    CHECK(std::abs(share - 0.0735f) < 0.02f, "bounce rays that hit the sheet: %g (want 0.0735)",
          share);
    CHECK(near4(sample, 0.3f, 0.05f, 0.0f, 1.0f),
          "bounce light from a hit: %g %g %g (want 0.3 0.05 0)", sample[0], sample[1], sample[2]);
    // A hit far brighter than the scene is cut to 4 x the brighter mean's luminance
    // (moonlit: 0.994).
    fill(lit, 100.0f, 100.0f, 100.0f, 6.0f);
    sample = {};
    for (u32 frame = 0; frame < 64 && sample[3] != 1.0f; ++frame) {
        rp.frame = frame;
        bounce(rp);
        for (u32 x = 30; x < 34; ++x) {
            if (at(result, x, 32)[3] == 1.0f) {
                sample = at(result, x, 32);
            }
        }
    }
    CHECK(std::abs(0.299f * sample[0] + 0.587f * sample[1] + 0.114f * sample[2] - 3.976f) < 0.05f,
          "a very bright hit: %g %g %g (want luminance 3.98)", sample[0], sample[1], sample[2]);

    // rt_bounce_accum: the history where the surface was (the lit copy's depth agrees), by
    // 1 / count up to the most frames; reset when it does not agree or there is no history.
    id<MTLTexture> current = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
    id<MTLTexture> history = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
    id<MTLTexture> out = tex(MTLPixelFormatRGBA16Float, rw);
    fill(current, 0.0f, 0.0f, 0.0f, 1.0f);
    fill(history, 1.0f, 1.0f, 1.0f, 3.0f);
    const auto accumulate = [&](u32 usable, float most) {
        BounceParams p = base;
        p.mode = usable;
        p.target = {float(S), float(S), 1.0f, most};
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
        [t setComputePipelineState:accum_pso];
        [t setBytes:&p length:sizeof(p) atIndex:0];
        [t setTexture:depth atIndex:0];
        [t setTexture:current atIndex:1];
        [t setTexture:history atIndex:2];
        [t setTexture:lit atIndex:3];
        [t setTexture:out atIndex:4];
        [t dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [c commit];
        [c waitUntilCompleted];
    };
    fill(lit, 0.0f, 0.0f, 0.0f, 10.0f);
    accumulate(1, 24.0f);
    CHECK(near4(at(out, 20, 20), 0.75f, 0.75f, 0.75f, 4.0f),
          "accumulated: %g count %g (want 0.75, 4)", at(out, 20, 20)[0], at(out, 20, 20)[3]);
    accumulate(1, 2.0f);
    CHECK(near4(at(out, 20, 20), 0.5f, 0.5f, 0.5f, 2.0f),
          "accumulated, at most 2 frames: %g count %g (want 0.5, 2)", at(out, 20, 20)[0],
          at(out, 20, 20)[3]);
    accumulate(0, 24.0f);
    CHECK(near4(at(out, 20, 20), 0.0f, 0.0f, 0.0f, 1.0f), "no history: %g count %g (want 0, 1)",
          at(out, 20, 20)[0], at(out, 20, 20)[3]);
    fill(lit, 0.0f, 0.0f, 0.0f, 20.0f);
    accumulate(1, 24.0f);
    CHECK(near4(at(out, 20, 20), 0.0f, 0.0f, 0.0f, 1.0f),
          "another surface there in the last frame: %g count %g (want 0, 1)", at(out, 20, 20)[0],
          at(out, 20, 20)[3]);
    CHECK(near4(at(out, 20, 0), 0, 0, 0, 0), "the sky accumulates (%g)", at(out, 20, 0)[3]);

    // rt_bounce_filter: smooth over one surface, nothing across a depth edge (left half at 10,
    // right half at 20; the source 1 on the left, 0 on the right).
    std::vector<float> edge(S * S);
    std::vector<__fp16> src(S * S * 4, 0);
    for (u32 y = 0; y < S; ++y) {
        for (u32 x = 0; x < S; ++x) {
            edge[y * S + x] = zs + zo / (x < S / 2 ? 10.0f : 20.0f);
            src[(y * S + x) * 4] = x < S / 2 ? 1.0f : 0.0f;
        }
    }
    id<MTLTexture> edge_depth = tex(MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
    [edge_depth replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:edge.data()
                  bytesPerRow:S * 4];
    [current replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:src.data()
               bytesPerRow:S * 8];
    {
        BounceParams p = base;
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
        [t setComputePipelineState:filter_pso];
        [t setBytes:&p length:sizeof(p) atIndex:0];
        [t setTexture:edge_depth atIndex:0];
        [t setTexture:current atIndex:1];
        [t setTexture:out atIndex:2];
        [t dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [c commit];
        [c waitUntilCompleted];
        CHECK(std::abs(at(out, 31, 32)[0] - 1.0f) < 1e-3f && std::abs(at(out, 32, 32)[0]) < 1e-3f,
              "filter across a depth edge: %g | %g (want 1 | 0)", at(out, 31, 32)[0],
              at(out, 32, 32)[0]);
        CHECK(std::abs(at(out, 31, 32)[3] - 10.0f) < 0.02f &&
                  std::abs(at(out, 32, 32)[3] - 20.0f) < 0.05f,
              "filter: view depth %g | %g (want 10 | 20)", at(out, 31, 32)[3], at(out, 32, 32)[3]);
    }

    // rt_gi adds the filtered light (x strength) to the target's colour, on its surface only;
    // rt_reflect writes the trace's colour and alpha x strength.
    const auto draw = [&](NSString* fragment, bool add, id<MTLTexture> source, id<MTLTexture> d,
                          id<MTLTexture> target, const BounceParams& p) {
        MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"rt_fs_vertex"];
        pd.fragmentFunction = [lib newFunctionWithName:fragment];
        MTLRenderPipelineColorAttachmentDescriptor* a = pd.colorAttachments[0];
        a.pixelFormat = target.pixelFormat;
        if (add) {
            a.blendingEnabled = YES;
            a.sourceRGBBlendFactor = MTLBlendFactorOne;
            a.destinationRGBBlendFactor = MTLBlendFactorOne;
            a.writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
        }
        NSError* error = nil;
        id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&error];
        CHECK(pso != nil, "%s pipeline: %s", fragment.UTF8String,
              error ? error.localizedDescription.UTF8String : "");
        if (!pso) {
            return;
        }
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:pass];
        [r setRenderPipelineState:pso];
        [r setFragmentBytes:&p length:sizeof(p) atIndex:0];
        [r setFragmentTexture:source atIndex:0];
        [r setFragmentTexture:d atIndex:1];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        [c commit];
        [c waitUntilCompleted];
    };
    id<MTLTexture> target = tex(MTLPixelFormatRGBA16Float,
                                MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    {
        // (out: the filter's result over the depth edge, 1 at view depth 10 on the left.)
        fill(target, 1.0f, 1.0f, 1.0f, 7.0f);
        BounceParams p = base;
        p.target = {float(S), float(S), 0.5f, 0.0f};
        draw(@"rt_gi", true, out, edge_depth, target, p);
        CHECK(near4(at(target, 20, 32), 1.5f, 1.0f, 1.0f, 7.0f) &&
                  near4(at(target, 31, 32), 1.5f, 1.0f, 1.0f, 7.0f) &&
                  near4(at(target, 32, 32), 1.0f, 1.0f, 1.0f, 7.0f),
              "rt_gi: red %g, at the edge %g | %g (want 1.5, 1.5 | 1), alpha %g (want 7)",
              at(target, 20, 32)[0], at(target, 31, 32)[0], at(target, 32, 32)[0],
              at(target, 20, 32)[3]);
        // At a quarter of the resolution: the scene pixel takes the trace pixels of its surface.
        id<MTLTexture> small = tex(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead, S / 4);
        std::vector<__fp16> sp(size_t(S / 4) * (S / 4) * 4);
        for (u32 y = 0; y < S / 4; ++y) {
            for (u32 x = 0; x < S / 4; ++x) {
                __fp16* q = &sp[(y * (S / 4) + x) * 4];
                q[0] = x < S / 8 ? 1.0f : 0.0f, q[1] = q[2] = 0.0f;
                q[3] = x < S / 8 ? 10.0f : 20.0f;
            }
        }
        [small replaceRegion:MTLRegionMake2D(0, 0, S / 4, S / 4) mipmapLevel:0 withBytes:sp.data()
                 bytesPerRow:(S / 4) * 8];
        fill(target, 1.0f, 1.0f, 1.0f, 7.0f);
        p.scale = 4;
        p.trace_size = {S / 4, S / 4};
        p.target[2] = 1.0f;
        draw(@"rt_gi", true, small, edge_depth, target, p);
        CHECK(near4(at(target, 31, 32), 2.0f, 1.0f, 1.0f, 7.0f) &&
                  near4(at(target, 32, 32), 1.0f, 1.0f, 1.0f, 7.0f),
              "rt_gi from a quarter: at the edge %g | %g (want 2 | 1)", at(target, 31, 32)[0],
              at(target, 32, 32)[0]);
    }
    {
        fill(target, 9.0f, 9.0f, 9.0f, 9.0f);
        fill(current, 0.5f, 0.25f, 0.125f, 1.0f);
        BounceParams p = base;
        p.target = {float(S), float(S), 0.5f, 0.0f};
        draw(@"rt_reflect", false, current, depth, target, p);
        CHECK(near4(at(target, 20, 20), 0.5f, 0.25f, 0.125f, 0.5f),
              "rt_reflect: %g %g %g alpha %g (want 0.5 0.25 0.125, 0.5)", at(target, 20, 20)[0],
              at(target, 20, 20)[1], at(target, 20, 20)[2], at(target, 20, 20)[3]);
    }
}

/// The game's local lights: reading a light draw's buffer (ReadLocalLights, LightToView) and
/// rt_lights, the visibility of the lights weighted by what each gives a pixel.
void TestLocalLights(id<MTLDevice> dev, id<MTLCommandQueue> queue, id<MTLLibrary> lib) {
    using Vulkan::RtShaders::LightToView;
    using Vulkan::RtShaders::LocalLight;
    using Vulkan::RtShaders::LocalLightKind;
    using Vulkan::RtShaders::ReadLocalLights;
    using Vulkan::RtShaders::RtLight;
    const auto near = [](float a, float b) { return std::abs(a - b) < 1e-4f; };
    // The camera at world (5, 0, -2), looking down +z: view = world - camera.
    auto view = Identity3x4(), inv_view = Identity3x4();
    view[3] = -5.0f, view[11] = 2.0f;
    inv_view[3] = 5.0f, inv_view[11] = -2.0f;
    {
        // Three point lights in 432 bytes, read at 64 bytes each; the second has no colour.
        std::vector<float> b(108, 0.0f);
        const float l0[8] = {1.0f, 2.0f, 3.0f, 0.25f, 1.0f, 1.0f, 1.0f, 0.0f};
        const float l1[8] = {4.0f, 4.0f, 4.0f, 0.25f, 0.0f, 0.0f, 0.0f, 0.0f};
        const float l2[8] = {-1.0f, 0.0f, 6.0f, 0.01f, 2.0f, 0.0f, 0.0f, 0.0f};
        std::memcpy(&b[0], l0, sizeof(l0));
        std::memcpy(&b[16], l1, sizeof(l1));
        std::memcpy(&b[32], l2, sizeof(l2));
        std::vector<LocalLight> lights;
        ReadLocalLights(LocalLightKind(0x7cc2c044u), b.data(), 432, view, inv_view, lights);
        CHECK(lights.size() == 2, "three point lights, one black: %zu read (want 2)", lights.size());
        if (lights.size() == 2) {
            CHECK(near(lights[0].world[0], 6.0f) && near(lights[0].world[1], 2.0f) &&
                      near(lights[0].world[2], 1.0f) && near(lights[0].Radius(), 2.0f) &&
                      near(lights[0].luminance, 1.0f) && lights[0].kind == LocalLight::Point,
                  "light 0: world %g %g %g radius %g luminance %g", lights[0].world[0],
                  lights[0].world[1], lights[0].world[2], lights[0].Radius(),
                  lights[0].luminance);
            CHECK(near(lights[1].world[0], 4.0f) && near(lights[1].Radius(), 10.0f) &&
                      near(lights[1].luminance, 0.4252f),
                  "light 2: world x %g radius %g luminance %g", lights[1].world[0],
                  lights[1].Radius(), lights[1].luminance);
            // Back in the view of another frame (the camera 1 further along x).
            auto view2 = view, inv2 = inv_view;
            view2[3] = -6.0f, inv2[3] = 6.0f;
            const RtLight g = LightToView(lights[0], view2, inv2);
            CHECK(near(g.pos[0], 0.0f) && near(g.pos[1], 2.0f) && near(g.pos[2], 3.0f) &&
                      near(g.pos[3], 0.25f) && near(g.misc[0], 1.0f) && g.misc[1] == 0.0f,
                  "light 0 in the next view: %g %g %g term %g", g.pos[0], g.pos[1], g.pos[2],
                  g.pos[3]);
        }
        // Wrong sizes read nothing.
        lights.clear();
        ReadLocalLights(0, b.data(), 208, view, inv_view, lights);
        ReadLocalLights(0, nullptr, 144, view, inv_view, lights);
        CHECK(lights.empty(), "a 208-byte buffer or none: %zu lights", lights.size());
        CHECK(LocalLightKind(0xbae5454eu) == LocalLight::Spot &&
                  LocalLightKind(0x896e7242u) == LocalLight::Spot &&
                  LocalLightKind(0x370174f7u) == LocalLight::PointInverseSquare,
              "kinds by shader");
    }
    {
        // Two spots in 288 bytes, read at 128 bytes each: the radius, the flag (float 15), the
        // matrix (floats 16-31) taken to world and back.
        std::vector<float> b(72, 0.0f);
        for (int i = 0; i < 2; ++i) {
            float* f = &b[size_t(i) * 32];
            f[0] = float(i), f[1] = 1.0f, f[2] = 5.0f, f[3] = 8.0f, f[4] = f[5] = f[6] = 1.0f;
            f[15] = i ? 1.0f : 0.0f;
            for (int k = 0; k < 16; ++k) {
                f[16 + k] = float(k + 1) * (i ? 0.5f : 1.0f);
            }
        }
        std::vector<LocalLight> lights;
        ReadLocalLights(LocalLight::Spot, b.data(), 288, view, inv_view, lights);
        CHECK(lights.size() == 2 && lights[1].flag == 1.0f && near(lights[1].Radius(), 8.0f) &&
                  near(lights[1].world[0], 6.0f),
              "two spots: %zu read", lights.size());
        if (lights.size() == 2) {
            const RtLight g = LightToView(lights[0], view, inv_view);
            bool same = true;
            for (int k = 0; k < 16; ++k) {
                same = same && std::abs(g.m[k] - float(k + 1)) < 1e-3f;
            }
            CHECK(same && g.misc[1] == 2.0f, "spot matrix to world and back: m[3] %g m[15] %g",
                  g.m[3], g.m[15]);
        }
    }

    // rt_lights. A surface facing the camera at z = 10; light A 3 in front of its centre
    // (0, 0, 7), reach 10; a 1 x 1 sheet halfway (z = 8.5): its shadow covers x, y in -1..1 on
    // the surface.
    id<MTLComputePipelineState> pso =
        [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"rt_lights"] error:nil];
    CHECK(pso != nil, "rt_lights pipeline");
    if (!pso) {
        return;
    }
    constexpr u32 S = 64;
    const float z = 10.0f;
    const float v[6][3] = {{-0.5f, -0.5f, 8.5f}, {0.5f, -0.5f, 8.5f}, {-0.5f, 0.5f, 8.5f},
                           {-0.5f, 0.5f, 8.5f},  {0.5f, -0.5f, 8.5f}, {0.5f, 0.5f, 8.5f}};
    id<MTLBuffer> vb = [dev newBufferWithBytes:v length:sizeof(v)
                                       options:MTLResourceStorageModeShared];
    MTLAccelerationStructureTriangleGeometryDescriptor* g =
        [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    g.vertexBuffer = vb;
    g.vertexStride = 12;
    g.vertexFormat = MTLAttributeFormatFloat3;
    g.triangleCount = 2;
    g.opaque = YES;
    MTLPrimitiveAccelerationStructureDescriptor* desc =
        [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    desc.geometryDescriptors = @[ g ];
    const MTLAccelerationStructureSizes sizes = [dev accelerationStructureSizesWithDescriptor:desc];
    id<MTLAccelerationStructure> blas =
        [dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
    id<MTLBuffer> scratch = [dev newBufferWithLength:std::max<u64>(sizes.buildScratchBufferSize, 16)
                                             options:MTLResourceStorageModePrivate];
    Tlas tlas = MakeTlas(dev, blas, InstanceTransform(Identity3x4(), Identity3x4()));
    const auto tex = [&](MTLPixelFormat f, MTLTextureUsage u) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                                                                    width:S
                                                                                   height:S
                                                                                mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = u;
        return [dev newTextureWithDescriptor:d];
    };
    id<MTLTexture> depth = tex(MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
    id<MTLTexture> result =
        tex(MTLPixelFormatRG16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    std::vector<float> dd(S * S, zs + zo / z);
    [depth replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:dd.data()
             bytesPerRow:S * 4];
    bool built = false;
    const auto run = [&](const std::vector<RtLight>& lights, float inner, u32 frame) {
        TraceParams tp{};
        tp.proj = {xs, ys, zs, zo};
        tp.light = {0.0f, 0.0f, 0.0f, inner};
        tp.size = {float(S), float(S)};
        tp.trace_size = {S, S};
        tp.mode = 8;
        tp.scale = 1;
        tp.bias = 0.02f;
        tp.frame = frame;
        tp.rays = u32(lights.size());
        tp.range = 0.0f; // a point: a hard shadow
        const RtLight none{};
        id<MTLCommandBuffer> c = [queue commandBuffer];
        if (!built) {
            built = true;
            id<MTLAccelerationStructureCommandEncoder> a = [c accelerationStructureCommandEncoder];
            [a buildAccelerationStructure:blas descriptor:desc scratchBuffer:scratch
                      scratchBufferOffset:0];
            [a endEncoding];
            a = [c accelerationStructureCommandEncoder];
            [a buildAccelerationStructure:tlas.as descriptor:tlas.desc scratchBuffer:tlas.scratch
                      scratchBufferOffset:0];
            [a endEncoding];
        }
        id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
        [t useResource:blas usage:MTLResourceUsageRead];
        [t setComputePipelineState:pso];
        [t setBytes:&tp length:sizeof(tp) atIndex:0];
        [t setAccelerationStructure:tlas.as atBufferIndex:1];
        [t setBytes:lights.empty() ? &none : lights.data()
              length:std::max<size_t>(lights.size(), 1) * sizeof(RtLight)
             atIndex:2];
        [t setTexture:depth atIndex:0];
        [t setTexture:result atIndex:1];
        [t dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [c commit];
        [c waitUntilCompleted];
    };
    const RtLight a{.pos = {0.0f, 0.0f, 7.0f, 0.01f}, .misc = {1.0f, 0.0f, 0.0f, 0.0f}, .m = {}};
    run({a}, 0.35f, 1);
    CHECK(ResultAt(result, 32, 32) == 0.0f && ResultAt(result, 30, 34) == 0.0f,
          "one light: behind the sheet %g %g (want 0)", ResultAt(result, 32, 32),
          ResultAt(result, 30, 34));
    CHECK(ResultAt(result, 46, 32) == 1.0f && ResultAt(result, 32, 12) == 1.0f,
          "one light: beside the shadow %g %g (want 1)", ResultAt(result, 46, 32),
          ResultAt(result, 32, 12));
    // Occluders nearer the light than `inner` do not count (its own lamp).
    run({a}, 2.0f, 1);
    CHECK(ResultAt(result, 32, 32) == 1.0f, "inner 2 (the sheet is 1.5 from the light): %g",
          ResultAt(result, 32, 32));
    // No light, and a light out of reach: 1.
    run({}, 0.35f, 1);
    CHECK(ResultAt(result, 32, 32) == 1.0f, "no lights: %g (want 1)", ResultAt(result, 32, 32));
    const RtLight far{.pos = {0.0f, 0.0f, 7.0f, 1.0f}, .misc = {1.0f, 0.0f, 0.0f, 0.0f}, .m = {}};
    run({far}, 0.35f, 1);
    CHECK(ResultAt(result, 32, 32) == 1.0f, "a light with reach 1, 3 away: %g (want 1)",
          ResultAt(result, 32, 32));
    // A second light B at (4, 0, 7) sees the centre past the sheet. At the centre A gives
    // (1 - 3/10)^2 = 0.49, B (1 - 5/10)^2 x 3/5 = 0.15: the visibility is 0.15 / 0.64 over
    // frames.
    const RtLight b{.pos = {4.0f, 0.0f, 7.0f, 0.01f}, .misc = {1.0f, 0.0f, 0.0f, 0.0f}, .m = {}};
    double sum = 0.0;
    for (u32 f = 0; f < 64; ++f) {
        run({a, b}, 0.35f, f);
        sum += ResultAt(result, 31, 31) + ResultAt(result, 32, 31) + ResultAt(result, 31, 32) +
               ResultAt(result, 32, 32);
    }
    CHECK(std::abs(sum / 256.0 - 0.15 / 0.64) < 0.08,
          "two lights, one blocked: %g over 64 frames (want %g)", sum / 256.0, 0.15 / 0.64);
    // A spot at A's place shining along +z: flag 0, attenuation sat(1 - wc / R)^2 x c^2 with
    // c = sat(1 - (u^2 + v^2) / wc^2). u = x, v = y, wc = z - 7: at the surface wc = 3, and a
    // point 4 off the axis is outside the cone (weight 0: it reads 1), the centre is shadowed.
    RtLight spot{.pos = {0.0f, 0.0f, 7.0f, 10.0f}, .misc = {1.0f, 2.0f, 0.0f, 0.0f}, .m = {}};
    spot.m = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, -7, 0, 0, 1, -7};
    run({spot}, 0.35f, 1);
    CHECK(ResultAt(result, 32, 32) == 0.0f, "spot: the centre behind the sheet %g (want 0)",
          ResultAt(result, 32, 32));
    // Light the sheet's shadow would not reach anyway: with the spot turned away (zc < 0) the
    // centre reads 1.
    spot.m = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, -1, 7, 0, 0, -1, 7};
    run({spot}, 0.35f, 1);
    CHECK(ResultAt(result, 32, 32) == 1.0f, "spot facing away: %g (want 1)",
          ResultAt(result, 32, 32));
}

/// rt_accumulate: the trace over frames. History is reprojected with the cameras, rejected
/// where its depth is another surface's, clamped to what this frame's neighbourhood allows
/// (a uniform region answers at once: no trailing shadow), and blended by 1 / count.
void TestAccumulate(id<MTLDevice> dev, id<MTLCommandQueue> queue, id<MTLLibrary> lib) {
    using Vulkan::RtShaders::AccumParams;
    constexpr u32 S = 32;
    id<MTLComputePipelineState> pso =
        [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"rt_accumulate"]
                                           error:nil];
    CHECK(pso != nil, "rt_accumulate pipeline");
    if (!pso) {
        return;
    }
    const auto tex = [&](MTLPixelFormat f) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                                                                    width:S
                                                                                   height:S
                                                                                mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        return [dev newTextureWithDescriptor:d];
    };
    id<MTLTexture> depth = tex(MTLPixelFormatR32Float);
    id<MTLTexture> current = tex(MTLPixelFormatRG16Float);
    id<MTLTexture> history = tex(MTLPixelFormatRGBA16Float);
    id<MTLTexture> out = tex(MTLPixelFormatRGBA16Float);
    const float z = 10.0f;
    std::vector<float> dd(S * S, zs + zo / z);
    [depth replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:dd.data()
             bytesPerRow:S * 4];
    const auto set_current = [&](auto&& lit) {
        std::vector<__fp16> c(S * S * 2);
        for (u32 y = 0; y < S; ++y) {
            for (u32 x = 0; x < S; ++x) {
                c[(y * S + x) * 2] = __fp16(lit(x, y));
                c[(y * S + x) * 2 + 1] = 0;
            }
        }
        [current replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:c.data()
                   bytesPerRow:S * 4];
    };
    const auto set_history = [&](auto&& lit, float hz, float count) {
        std::vector<__fp16> c(S * S * 4);
        for (u32 y = 0; y < S; ++y) {
            for (u32 x = 0; x < S; ++x) {
                __fp16* q = &c[(y * S + x) * 4];
                q[0] = __fp16(lit(x, y)), q[1] = 0, q[2] = __fp16(hz), q[3] = __fp16(count);
            }
        }
        [history replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:c.data()
                   bytesPerRow:S * 8];
    };
    const auto at = [&](u32 x, u32 y, u32 channel) {
        __fp16 v[4];
        [out getBytes:v bytesPerRow:S * 8 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];
        return float(v[channel]);
    };
    const auto run = [&](bool reset, std::array<float, 12> cur_to_prev = Identity3x4()) {
        AccumParams ap{};
        ap.proj = ap.prev_proj = {xs, ys, zs, zo};
        ap.size = {float(S), float(S)};
        ap.trace_size = {S, S};
        ap.scale = 1;
        ap.reset = reset ? 1 : 0;
        ap.depth_tol = 0.05f;
        ap.max_count = 8.0f;
        ap.cur_to_prev = cur_to_prev;
        id<MTLCommandBuffer> c = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [c computeCommandEncoder];
        [e setComputePipelineState:pso];
        [e setBytes:&ap length:sizeof(ap) atIndex:0];
        [e setTexture:depth atIndex:0];
        [e setTexture:current atIndex:1];
        [e setTexture:history atIndex:2];
        [e setTexture:out atIndex:3];
        [e dispatchThreads:MTLSizeMake(S, S, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [e endEncoding];
        [c commit];
        [c waitUntilCompleted];
    };
    const auto near = [](float a, float b) { return std::abs(a - b) < 2e-3f; };
    const auto checker = [](u32 x, u32 y) { return float((x + y) & 1); };

    // A noisy region (this frame's neighbourhood holds 0 and 1): history 0.5 of 4 frames is
    // kept, the new sample weighs 1/5.
    set_current(checker);
    set_history([](u32, u32) { return 0.5f; }, z, 4.0f);
    run(false);
    CHECK(near(at(10, 10, 0), 0.4f) && near(at(11, 10, 0), 0.6f) && near(at(10, 10, 3), 5.0f) &&
              near(at(10, 10, 2), z),
          "noisy region: %g %g (want 0.4 0.6), count %g (5), depth %g (%g)", at(10, 10, 0),
          at(11, 10, 0), at(10, 10, 3), at(10, 10, 2), z);
    // The count stops at max_count.
    set_history([](u32, u32) { return 0.5f; }, z, 8.0f);
    run(false);
    CHECK(near(at(10, 10, 3), 8.0f) && near(at(10, 10, 0), 0.5f - 0.5f / 8.0f),
          "count capped: %g (8), value %g", at(10, 10, 3), at(10, 10, 0));
    // A uniform region (all lit now) answers at once: a shadow that moved away leaves no trail.
    set_current([](u32, u32) { return 1.0f; });
    set_history([](u32, u32) { return 0.0f; }, z, 8.0f);
    run(false);
    CHECK(near(at(10, 10, 0), 1.0f), "uniform now, shadowed history: %g (want 1)", at(10, 10, 0));
    // History of another surface (its depth differs by more than the tolerance): not used.
    set_current(checker);
    set_history([](u32, u32) { return 0.5f; }, 2.0f * z, 6.0f);
    run(false);
    CHECK(near(at(10, 10, 0), 0.0f) && near(at(11, 10, 0), 1.0f) && near(at(10, 10, 3), 1.0f),
          "depth mismatch: %g %g (want this frame's 0 1), count %g (1)", at(10, 10, 0),
          at(11, 10, 0), at(10, 10, 3));
    // Reset (first frame, a cut): this frame alone.
    set_history([](u32, u32) { return 0.5f; }, z, 6.0f);
    run(true);
    CHECK(near(at(10, 10, 0), 0.0f) && near(at(10, 10, 3), 1.0f), "reset: %g count %g",
          at(10, 10, 0), at(10, 10, 3));
    // Reprojection: the camera moved one pixel's width to the left since the last frame (the
    // point this pixel shows was one pixel further left in that frame): history is read there.
    // History: 0.25 in columns under 16, 0.75 from 16 on; the edge shows one column later.
    {
        const float dx = 2.0f / float(S) * z / xs; // one pixel at depth z, in view units
        auto m = Identity3x4();
        m[3] = -dx; // this view -> the previous view: x - dx
        set_current(checker);
        set_history([](u32 x, u32) { return x < 16 ? 0.25f : 0.75f; }, z, 4.0f);
        run(false, m);
        const auto want = [&](float h, u32 x, u32 y) { return h + (checker(x, y) - h) / 5.0f; };
        CHECK(near(at(16, 10, 0), want(0.25f, 16, 10)) && near(at(17, 10, 0), want(0.75f, 17, 10)) &&
                  near(at(15, 10, 0), want(0.25f, 15, 10)),
              "reprojected: column 15 %g (%g), 16 %g (%g), 17 %g (%g)", at(15, 10, 0),
              want(0.25f, 15, 10), at(16, 10, 0), want(0.25f, 16, 10), at(17, 10, 0),
              want(0.75f, 17, 10));
        // Column 0 looks at what was outside the previous frame: no history.
        CHECK(near(at(0, 10, 3), 1.0f) && near(at(0, 10, 0), checker(0, 10)),
              "off the previous frame: count %g (1), value %g", at(0, 10, 3), at(0, 10, 0));
    }
    // Sky keeps no history.
    {
        std::vector<float> sky(S * S, 1.0f);
        [depth replaceRegion:MTLRegionMake2D(0, 0, S, S) mipmapLevel:0 withBytes:sky.data()
                 bytesPerRow:S * 4];
        set_history([](u32, u32) { return 0.5f; }, z, 6.0f);
        run(false);
        CHECK(near(at(10, 10, 3), 0.0f), "sky: count %g (0)", at(10, 10, 3));
    }
}

void TestQuality() {
    const auto low = Vulkan::QualityFor(BbSettings::RtLow);
    CHECK(low.scale == 2 && low.rays == 1 && low.budget_ms == 0.75f && !low.ao && !low.lights,
          "low %u %u %g ao %d lights %d", low.scale, low.rays, double(low.budget_ms), low.ao,
          low.lights);
    const auto medium = Vulkan::QualityFor(BbSettings::RtMedium);
    CHECK(medium.scale == 2 && medium.rays == 1 && medium.budget_ms == 1.0f && medium.ao &&
              medium.lights,
          "medium %u %u %g ao %d lights %d", medium.scale, medium.rays, double(medium.budget_ms),
          medium.ao, medium.lights);
    const auto high = Vulkan::QualityFor(BbSettings::RtHigh);
    CHECK(high.scale == 1 && high.rays == 1 && high.budget_ms == 1.5f && high.ao && high.lights,
          "high %u %u %g ao %d lights %d", high.scale, high.rays, double(high.budget_ms), high.ao,
          high.lights);
    // Out of range (a hand-edited value never gets here, but the table must not read past it).
    // Low is the default.
    for (int level : {7, -3}) {
        const auto q = Vulkan::QualityFor(level);
        CHECK(q.scale == low.scale && q.rays == low.rays && q.budget_ms == low.budget_ms &&
                  !q.ao && !q.lights,
              "out-of-range quality %d is low", level);
    }
    CHECK(BbSettings::RtDefaultQuality == BbSettings::RtLow, "the default level is low");
}

/// The persistent scene (mtl_rt_cache_policy.h): which undrawn entries stay in the TLAS, which
/// expire, and the eviction order under pool pressure. No GPU.
void TestLateSkip() {
    // Ruling P: no new RT work (capture, builds, refits) on a frame that follows a late one.
    // A fixed threshold (BB_RT_LATE_MS).
    Vulkan::RtLateSkip skip{.factor = 0.0, .late_ms = 17.5, .max_run = 2};
    CHECK(!skip.Next(16.7), "on time: work");
    CHECK(!skip.Next(17.5), "at the threshold: work");
    CHECK(skip.Next(17.6), "late: skip");
    CHECK(skip.Next(33.3), "late again: skip (run 2)");
    CHECK(!skip.Next(33.3), "a third late frame in a row: work (at most 2 skipped in a row)");
    CHECK(skip.Next(25.0), "late after a worked frame: skip again");
    CHECK(!skip.Next(16.6), "on time: work, the run resets");
    CHECK(skip.Next(20.0) && skip.Next(20.0), "a new run of 2");
    Vulkan::RtLateSkip off{.factor = 0.0, .late_ms = 0.0, .max_run = 2};
    for (int i = 0; i < 40; ++i) {
        off.Next(16.7);
    }
    CHECK(!off.Next(100.0), "factor and late_ms 0 (BB_RT_SKIP_LATE=0): never skips");
    CHECK(Vulkan::RtLateSkip{}.late_ms == 0.0 && Vulkan::RtLateSkip{}.factor == 1.3 &&
              Vulkan::RtLateSkip{}.max_run == 2,
          "defaults: 1.3 x the usual interval, 2 in a row");
    // The default: late against the median of the last 31 intervals. A paced 60 FPS frame
    // starts up to 1.6 ms early or late (measured: 18.3 after 15.0 and so on): not late.
    Vulkan::RtLateSkip rel;
    CHECK(!rel.Next(0.0) && !rel.Next(40.0) && !rel.Next(16.7), "too few intervals yet: work");
    u32 skipped = 0;
    for (int i = 0; i < 200; ++i) {
        skipped += rel.Next(i % 2 ? 18.3 : 15.1) ? 1 : 0;
    }
    CHECK(skipped == 0 && std::abs(rel.Typical() - 18.3) < 3.3,
          "a jittering steady 60: %u frames skipped (want 0), usual interval %g", skipped,
          rel.Typical());
    CHECK(!rel.Next(21.0), "21 ms at 60 FPS: work");
    rel.Next(16.7);
    CHECK(rel.Next(33.3), "a missed flip: skip");
    CHECK(rel.Next(33.3) && !rel.Next(33.3), "at most 2 in a row");
    // A long slow stretch is the usual interval after a while: no skipping through it.
    skipped = 0;
    for (int i = 0; i < 100; ++i) {
        skipped += rel.Next(24.0) ? 1 : 0;
    }
    CHECK(skipped <= 12 && !rel.Next(24.0) && rel.Next(40.0),
          "a stretch at 24 ms: %u skipped while the median followed (want <= 12), then none",
          skipped);
    // At 120 FPS the same rule: 12 ms is late.
    Vulkan::RtLateSkip fast;
    for (int i = 0; i < 40; ++i) {
        fast.Next(i % 2 ? 9.1 : 7.6);
    }
    CHECK(!fast.Next(10.0) && fast.Next(12.5), "120 FPS: 10 ms works, 12.5 ms skips");
}

/// The traced shadow's weight in the mask (RtFade): a ramp in once the scene is built, then full
/// weight whatever is missing. A weight that followed the missing triangles flashed the game's
/// own (very different) mask over the whole screen each time a new object came into view.
void TestFade() {
    Vulkan::RtFade fade;
    CHECK(fade.Next(false, 0, 1e6, 0.0) == 0.0, "shadows off: 0");
    // Turned on while most of the frame's triangles have no BLAS: wait (the game's mask shows).
    CHECK(fade.Next(true, 0, 1e6, 9e5) == 0.0, "on, 90% missing: still 0");
    CHECK(fade.Next(true, 0, 1e6, 2e5) == 0.0, "on, 20% missing: still 0");
    // Built (at most 10% missing): ramp in by 1/15 a frame.
    double b = fade.Next(true, 0, 1e6, 1e5);
    CHECK(std::abs(b - 1.0 / 15.0) < 1e-9, "ready: first step %g", b);
    // Once started the ramp continues whatever is missing (new objects coming into view).
    b = fade.Next(true, 0, 1e6, 9e5);
    CHECK(std::abs(b - 2.0 / 15.0) < 1e-9, "ramping with geometry missing: %g", b);
    for (int i = 0; i < 20; ++i) {
        b = fade.Next(true, 0, 1e6, 0.0);
    }
    CHECK(b == 1.0, "ramp ends at 1: %g", b);
    // The owner's flashes: one new object (36k of 5M triangles, and even most of the frame)
    // must not move the weight.
    CHECK(fade.Next(true, 0, 5e6, 36664.0) == 1.0, "one missing object: stays 1");
    CHECK(fade.Next(true, 0, 5e6, 4e6) == 1.0, "a turn toward unseen geometry: stays 1");
    // A new area (loading screen, lamp travel): from 0 again, once it is built.
    CHECK(fade.Next(true, 1, 1e6, 1e6) == 0.0, "area change: 0");
    CHECK(fade.Next(true, 1, 1e6, 5e5) == 0.0, "new area half built: 0");
    CHECK(fade.Next(true, 1, 1e6, 5e4) > 0.0, "new area built: ramps");
    // Off and on again (F10): the ramp restarts.
    CHECK(fade.Next(false, 1, 1e6, 0.0) == 0.0, "off: 0");
    b = fade.Next(true, 1, 1e6, 0.0);
    CHECK(std::abs(b - 1.0 / 15.0) < 1e-9, "on again with the scene built: ramps at once (%g)", b);
    // A frame without triangles is not "built".
    Vulkan::RtFade empty;
    CHECK(empty.Next(true, 0, 0.0, 0.0) == 0.0, "no geometry: 0");
}

void TestCachePolicy() {
    using Vulkan::RtCacheEntryInfo;
    using Vulkan::RtCachePolicy;
    constexpr u64 MiB = 1ull << 20;
    // The cap: min(1536 MiB, 4% of physical memory) (768 MiB churned on the route, 2026-12-27).
    CHECK(Vulkan::RtPoolCap(64ull << 30) == 1536 * MiB, "64 GB: cap %llu MiB",
          (unsigned long long)(Vulkan::RtPoolCap(64ull << 30) / MiB));
    CHECK(Vulkan::RtPoolCap(48ull << 30) == 1536 * MiB, "48 GB: cap %llu MiB",
          (unsigned long long)(Vulkan::RtPoolCap(48ull << 30) / MiB));
    CHECK(Vulkan::RtPoolCap(16ull << 30) == (16ull << 30) / 25, "16 GB: cap 4%%");
    CHECK(Vulkan::RtPoolCap(8ull << 30) == (8ull << 30) / 25, "8 GB: cap 4%%");
    // Persistence is on by default (ruling W, rounds 4-5); BB_RT_KEEP_RADIUS=0 turns it off.
    CHECK(RtCachePolicy::DefaultKeepRadius == 200.0f && RtCachePolicy::TunedKeepRadius == 200.0f &&
              RtCachePolicy::DefaultIdleFrames == 1800,
          "defaults: radius %g (tuned %g), idle %u", double(RtCachePolicy::DefaultKeepRadius),
          double(RtCachePolicy::TunedKeepRadius), RtCachePolicy::DefaultIdleFrames);
    {
        // Radius 0 is off: not even an entry the camera stands inside (distance 0) is kept,
        // and undrawn entries expire after 120 frames as before.
        RtCachePolicy off(100 * MiB, 0.0f, 1800);
        off.BeginFrame(1000);
        const RtCacheEntryInfo inside{MiB, 990, 0.0f, false, false, true};
        const RtCacheEntryInfo old_inside{MiB, 870, 0.0f, false, false, true};
        CHECK(!off.KeepInTlas(inside), "radius 0: nothing undrawn kept");
        CHECK(off.Expired(old_inside), "radius 0: undrawn entries expire after 120 frames");
    }

    RtCachePolicy p(100 * MiB, 200.0f, 1800);
    p.BeginFrame(1000);
    const auto entry = [](u64 last, float dist, bool skinned = false, u64 bytes = MiB,
                          bool shadows_view = true) {
        return RtCacheEntryInfo{bytes, last, dist, skinned, last == 1000, shadows_view};
    };
    // Kept only when its shadow can reach the view; still cached (it may cast into the view
    // again after a turn).
    CHECK(!p.KeepInTlas(entry(400, 150.0f, false, MiB, false)) &&
              !p.Expired(entry(400, 150.0f, false, MiB, false)),
          "static at 150 whose shadow misses the view: not kept, not expired");
    // A static entry 150 units away, not drawn for 600 frames: kept. 250 away: not.
    CHECK(p.KeepInTlas(entry(400, 150.0f)), "static at 150, idle 600: kept");
    CHECK(!p.KeepInTlas(entry(400, 250.0f)), "static at 250: not kept");
    CHECK(!p.KeepInTlas(entry(400, INFINITY)), "bounds not known yet: not kept");
    CHECK(!p.KeepInTlas(entry(400, NAN)), "NaN distance: not kept");
    // Not drawn for however long while out of view: still kept (the buildings behind the
    // camera while one stands still; the owner's courtyard, FINDINGS 2026-12-28). In view yet
    // not drawn for more than idle_frames: gone, not kept and expired.
    {
        RtCachePolicy q(100 * MiB, 200.0f, 1800);
        q.BeginFrame(500000);
        const RtCacheEntryInfo behind{MiB, 1, 10.0f, false, false, true};
        const RtCacheEntryInfo gone{MiB, 500000 - 1801, 10.0f, false, false, true, 1801};
        const RtCacheEntryInfo held{MiB, 500000 - 1801, 10.0f, false, false, true, 1800};
        CHECK(q.KeepInTlas(behind) && !q.Expired(behind),
              "out of view for 500000 frames: kept, not expired");
        CHECK(!q.KeepInTlas(gone) && q.Expired(gone),
              "in view and undrawn past 1800 frames: not kept, expired");
        CHECK(q.KeepInTlas(held), "in view and undrawn for 1800 frames: still kept");
    }
    // In view: the box's centre inside the frustum (identity view, z forward, 90 degrees).
    {
        const std::array<float, 12> eye{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
        float planes[6][4];
        Vulkan::RtFrustumPlanes(eye, 1.0f, 1.0f, planes);
        const auto in_view = [&](std::array<float, 3> lo, std::array<float, 3> hi) {
            return RtCachePolicy::CentreInView(Vulkan::RtShaders::RtBounds::FromBox(lo, hi), planes);
        };
        CHECK(in_view({-1, -1, 9}, {1, 1, 11}), "ahead: in view");
        CHECK(in_view({3, -1, 9}, {5, 1, 11}), "ahead, off centre: in view");
        CHECK(!in_view({-1, -1, -11}, {1, 1, -9}), "behind the camera: not in view");
        CHECK(!in_view({19, -1, 9}, {21, 1, 11}), "beside the frustum: not in view");
        CHECK(!in_view({-1, 19, 9}, {1, 21, 11}), "above the frustum: not in view");
        CHECK(!in_view({-30, -1, -30}, {2, 1, 2}),
              "a corner in view, the centre behind: not in view");
        CHECK(!in_view({-1, -1, 4999}, {1, 1, 5001}), "past the far plane: not in view");
    }
    CHECK(!p.Expired(entry(400, 150.0f)), "a kept entry does not expire");
    // Characters off screen: never kept (stale poses); drawn ones always are.
    CHECK(!p.KeepInTlas(entry(999, 5.0f, true)), "skinned, not drawn this frame: not kept");
    CHECK(p.KeepInTlas(entry(1000, 5.0f, true)), "skinned, drawn this frame: kept");
    CHECK(p.KeepInTlas(entry(1000, 5000.0f)), "drawn this frame: kept whatever the distance");
    CHECK(!p.Expired(entry(950, 5000.0f)) && p.Expired(entry(870, 5000.0f)),
          "not kept: expires after 120 idle frames");

    // Eviction order: outside the radius first, then the oldest; never a drawn entry.
    const std::vector<RtCacheEntryInfo> pool{
        entry(900, 50.0f),         // 0: in radius, recent
        entry(990, 300.0f),        // 1: outside the radius, very recent
        entry(500, 20.0f),         // 2: in radius, oldest
        entry(1000, 900.0f),       // 3: drawn this frame
        entry(800, 400.0f),        // 4: outside, older than 1
        entry(995, 10.0f, true),   // 5: a character off screen (not kept)
    };
    auto order = p.EvictionOrder(pool, 1000 * MiB);
    const std::vector<size_t> want{4, 1, 5, 2, 0};
    CHECK(order == want, "eviction order %s",
          [&] {
              std::string s;
              for (size_t i : order) s += std::to_string(i) + " ";
              return s;
          }()
              .c_str());
    CHECK(std::find(order.begin(), order.end(), size_t(3)) == order.end(),
          "the drawn entry is never evicted");
    // Only as much as needed: 6 MiB used, cap 100, 96 more needs 2 MiB (the first two).
    order = p.EvictionOrder(pool, 96 * MiB);
    CHECK(order.size() == 2 && order[0] == 4 && order[1] == 1, "partial eviction: %zu entries",
          order.size());
    CHECK(p.EvictionOrder(pool, 10 * MiB).empty(), "fits: nothing evicted");

    // Area change: every undrawn entry goes first and none is kept.
    p.OnAreaChange();
    for (size_t i = 0; i < pool.size(); ++i) {
        if (!pool[i].drawn_this_frame) {
            CHECK(!p.KeepInTlas(pool[i]), "after an area change entry %zu is not kept", i);
        }
    }
    p.BeginFrame(1001);
    const RtCacheEntryInfo fresh{MiB, 1001, 30.0f, false, true, true};
    const RtCacheEntryInfo new_area_undrawn{MiB, 1000, 30.0f, false, false, true}; // drawn at the change
    std::vector<RtCacheEntryInfo> after{fresh, new_area_undrawn};
    for (auto e : pool) {
        e.drawn_this_frame = false;
        after.push_back(e);
    }
    CHECK(p.KeepInTlas(new_area_undrawn), "drawn on the area change frame: kept after");
    order = p.EvictionOrder(after, 1000 * MiB);
    CHECK(order.size() == after.size() - 1 && order.back() == 1,
          "after an area change the old area goes first, the new area's entry last (%zu, last %zu)",
          order.size(), order.empty() ? size_t(99) : order.back());
    for (size_t i = 2; i < after.size(); ++i) {
        CHECK(!p.KeepInTlas(after[i]), "old-area entry %zu not kept", i);
        CHECK(p.Expired(after[i]) == (1001 - after[i].last_used_frame > 120),
              "old-area entry %zu expires after 120 idle frames", i);
    }

    // Idle eviction (Task 7, eviction churn): an expired entry of this area stays cached while the
    // pool is at or under its high-water mark (3/4 of the cap): evicting it after 120 frames and
    // building it again when the camera comes back was 3.7 rebuilds a frame on the route
    // (miss_evicted). Over the mark the oldest expired entries go until it is under again;
    // old-area entries always go once expired. Never a drawn or retained entry.
    {
        CHECK(RtCachePolicy(100 * MiB, 0.0f, 1800).HighWater() == 75 * MiB, "high water 3/4");
        RtCachePolicy q(100 * MiB, 0.0f, 1800);
        q.BeginFrame(1000);
        const auto e = [](u64 last, u64 bytes) {
            return RtCacheEntryInfo{bytes, last, 50.0f, false, last == 1000, true};
        };
        // 70 MiB: under the mark, nothing goes although 0 and 1 are expired.
        std::vector<RtCacheEntryInfo> under{e(800, 10 * MiB), e(700, 10 * MiB),
                                            e(1000, 30 * MiB), e(950, 20 * MiB)};
        CHECK(q.IdleEvictions(under).empty(), "under the high-water mark: nothing evicted (%zu)",
              q.IdleEvictions(under).size());
        // 90 MiB: over by 15; the oldest expired (1: 700) then the next (0: 800) go; 3 is not
        // expired (idle 50), 2 is drawn.
        std::vector<RtCacheEntryInfo> over{e(800, 10 * MiB), e(700, 10 * MiB), e(1000, 30 * MiB),
                                           e(950, 20 * MiB), e(990, 20 * MiB)};
        auto ev = q.IdleEvictions(over);
        CHECK(ev.size() == 2 && ev[0] == 1 && ev[1] == 0,
              "over the mark: oldest expired first until under (%zu: %zu %zu)", ev.size(),
              ev.empty() ? size_t(99) : ev[0], ev.size() < 2 ? size_t(99) : ev[1]);
        // Over by 5 only: just the oldest.
        over[4].bytes = 10 * MiB;
        ev = q.IdleEvictions(over);
        CHECK(ev.size() == 1 && ev[0] == 1, "over by 5 MiB: one entry (%zu)", ev.size());
        // Not enough expired entries to get under: all of them, nothing else.
        std::vector<RtCacheEntryInfo> full{e(700, 5 * MiB), e(1000, 50 * MiB), e(990, 40 * MiB)};
        ev = q.IdleEvictions(full);
        CHECK(ev.size() == 1 && ev[0] == 0, "only expired entries go (%zu)", ev.size());
        // After an area change an expired old-area entry goes even under the mark; an old-area
        // entry idle for less than 120 frames stays.
        q.OnAreaChange();
        q.BeginFrame(1001);
        std::vector<RtCacheEntryInfo> moved{e(700, MiB), e(990, MiB), e(1001, MiB)};
        moved[2].drawn_this_frame = true;
        ev = q.IdleEvictions(moved);
        CHECK(ev.size() == 1 && ev[0] == 0, "old area: expired ones go under the mark (%zu)",
              ev.size());
        // A retained entry (persistence on, near, recent) never goes by idleness.
        RtCachePolicy r(100 * MiB, 200.0f, 1800);
        r.BeginFrame(1000);
        std::vector<RtCacheEntryInfo> kept{e(500, 90 * MiB)};
        CHECK(r.IdleEvictions(kept).empty(), "retained: not evicted by idleness");
    }

    // Can its shadow reach the view? Camera at the origin looking down +z (90 degrees: xs = ys =
    // 1); the box swept away from the moon by 400 units against the 6 frustum planes.
    {
        using Vulkan::RtShaders::RtBounds;
        float planes[6][4];
        const std::array<float, 12> view{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
        Vulkan::RtFrustumPlanes(view, 1.0f, 1.0f, planes);
        const RtBounds behind = RtBounds::FromBox({-1, -1, -20}, {1, 1, -10});
        const float moon_behind[3] = {0, 0, -1}, moon_ahead[3] = {0, 0, 1};
        CHECK(RtCachePolicy::CanShadowView(behind, moon_behind, 400.0f, planes),
              "box behind the camera, moon behind it: its shadow falls forward into the view");
        CHECK(!RtCachePolicy::CanShadowView(behind, moon_ahead, 400.0f, planes),
              "box behind the camera, moon ahead: its shadow falls behind the camera");
        const RtBounds side = RtBounds::FromBox({1000, -1, 50}, {1010, 1, 60});
        CHECK(!RtCachePolicy::CanShadowView(side, moon_behind, 400.0f, planes),
              "box far to the side: the swept volume misses the frustum");
        const RtBounds ahead = RtBounds::FromBox({-1, -1, 10}, {1, 1, 12});
        CHECK(RtCachePolicy::CanShadowView(ahead, moon_ahead, 400.0f, planes),
              "box in view: kept whatever the sweep");
        const float no_moon[3] = {0, 0, 0};
        CHECK(!RtCachePolicy::CanShadowView(behind, no_moon, 400.0f, planes),
              "no moon direction: not kept");
        // The planes are in world space: camera moved to z = 100 and turned around (looking
        // down -z). The box at z 110..120 is behind it; the moon at +z (toward the box's back)
        // casts its shadow toward -z, into the view.
        const std::array<float, 12> turned{-1, 0, 0, 0, 0, 1, 0, 0, 0, 0, -1, 100};
        Vulkan::RtFrustumPlanes(turned, 1.0f, 1.0f, planes);
        const RtBounds back = RtBounds::FromBox({-1, -1, 110}, {1, 1, 120});
        const float moon_plus_z[3] = {0, 0, 1}, moon_minus_z[3] = {0, 0, -1};
        CHECK(RtCachePolicy::CanShadowView(back, moon_plus_z, 400.0f, planes),
              "turned camera: shadow forward into the view");
        CHECK(!RtCachePolicy::CanShadowView(back, moon_minus_z, 400.0f, planes),
              "turned camera: shadow away from the view");
    }

    // The receivers (this frame's drawn boxes, their union) bound the sweep: a shadow ray from a
    // visible point toward the moon reaches a caster only within the receivers' extent, so the
    // box sweeps away from the moon only until it leaves the receivers' slab on every axis.
    {
        using Vulkan::RtShaders::RtBounds;
        float planes[6][4];
        const std::array<float, 12> view{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
        Vulkan::RtFrustumPlanes(view, 1.0f, 1.0f, planes);
        // Ground at y -2..0 from z 5 to 60 in view; moon high behind the camera (y up, -z).
        const RtBounds ground = RtBounds::FromBox({-30, -2, 5}, {30, 0, 60});
        const float moon[3] = {0, 0.8f, -0.6f}; // toward the moon: up and back
        // A 10-unit post 5 units behind the camera: shadow 10 / 0.8 * 0.6 = 7.5 units long,
        // reaching z = +2.5: short of the ground in view (z >= 5).
        const RtBounds post = RtBounds::FromBox({-0.5f, 0, -5}, {0.5f, 10, -4.5f});
        CHECK(RtCachePolicy::CanShadowView(post, moon, 400.0f, planes),
              "without receivers the long sweep reaches the view");
        CHECK(!RtCachePolicy::CanShadowView(post, moon, 400.0f, planes, &ground),
              "receivers: a short post behind the camera cannot shadow the visible ground");
        // A 40-unit tower at the same place: shadow 30 units long, onto the ground in view.
        const RtBounds tower = RtBounds::FromBox({-3, 0, -8}, {3, 40, -2});
        CHECK(RtCachePolicy::CanShadowView(tower, moon, 400.0f, planes, &ground),
              "receivers: a tower behind the camera shadows the visible ground");
        // The ray length still caps the sweep: 5 units reach z = +1, short of the ground.
        CHECK(!RtCachePolicy::CanShadowView(tower, moon, 5.0f, planes, &ground),
              "receivers: the ray length still caps the sweep");
        // A box below every receiver cannot shadow them (rays go up toward the moon).
        const RtBounds cellar = RtBounds::FromBox({-3, -50, 10}, {3, -40, 20});
        CHECK(!RtCachePolicy::CanShadowView(cellar, moon, 400.0f, planes, &ground),
              "receivers: a box under the ground shadows nothing visible");
        // Receivers off to the side: the sweep must meet them, not just the frustum.
        const RtBounds wall_far = RtBounds::FromBox({200, -2, 5}, {210, 0, 60});
        CHECK(!RtCachePolicy::CanShadowView(tower, moon, 400.0f, planes, &wall_far),
              "receivers elsewhere: no shadow on them");
        // In view already: kept.
        const RtBounds crate = RtBounds::FromBox({-1, 0, 10}, {1, 2, 12});
        CHECK(RtCachePolicy::CanShadowView(crate, moon, 400.0f, planes, &ground),
              "receivers: a box in view is kept");
        // Invalid receivers: as without.
        const RtBounds none = RtBounds::Empty();
        CHECK(RtCachePolicy::CanShadowView(post, moon, 400.0f, planes, &none),
              "no receivers known: the plain sweep");
    }

    // Shadow coverage: the screen share of a candidate's swept box (ShadowSweep, the box
    // CanShadowView tests), so a cap keeps the casters whose shadows cover the most of the view.
    {
        using Vulkan::RtShaders::RtBounds;
        const std::array<float, 12> view{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
        float planes[6][4];
        Vulkan::RtFrustumPlanes(view, 1.0f, 1.0f, planes);
        const RtBounds ground = RtBounds::FromBox({-30, -2, 5}, {30, 0, 60});
        const float moon[3] = {0, 0.8f, -0.6f};
        // The sweep: the tower's box grown toward +z by 52.5 * 0.6 = 31.5 and down by 42, then
        // clipped to the receivers (y -2..0, z 5..60).
        const RtBounds tower = RtBounds::FromBox({-3, 0, -8}, {3, 40, -2});
        const auto sw = RtCachePolicy::ShadowSweep(tower, moon, 400.0f, &ground);
        CHECK(sw.Valid() && std::fabs(sw.Max()[2] - 29.5f) < 0.05f &&
                  std::fabs(sw.Min()[1] + 2.0f) < 0.05f,
              "sweep of the tower: z max %g, y min %g (want 29.5, -2)", double(sw.Max()[2]),
              double(sw.Min()[1]));
        CHECK(!RtCachePolicy::ShadowSweep(RtBounds::FromBox({-3, -50, 10}, {3, -40, 20}), moon,
                                          400.0f, &ground)
                   .Valid(),
              "sweep below the receivers: none");
        // Coverage: a wall filling the view at z 10 covers it all; a crate far away little;
        // a box behind the camera none; the tower's shadow its slab of the ground; a box that
        // passes beside the camera (some corners behind it, some in front) all of it.
        const RtBounds wall = RtBounds::FromBox({-20, -20, 10}, {20, 20, 11});
        const RtBounds crate = RtBounds::FromBox({-0.5f, -0.5f, 50}, {0.5f, 0.5f, 51});
        const RtBounds behind = RtBounds::FromBox({-1, -1, -20}, {1, 1, -10});
        const float c_wall = RtCachePolicy::ScreenCoverage(wall, view, 1.0f, 1.0f);
        const float c_crate = RtCachePolicy::ScreenCoverage(crate, view, 1.0f, 1.0f);
        const float c_behind = RtCachePolicy::ScreenCoverage(behind, view, 1.0f, 1.0f);
        const float c_sweep = RtCachePolicy::ScreenCoverage(sw, view, 1.0f, 1.0f);
        CHECK(std::fabs(c_wall - 1.0f) < 1e-3f, "wall coverage %g", double(c_wall));
        CHECK(c_crate > 0.0f && c_crate < 0.001f, "crate coverage %g", double(c_crate));
        CHECK(c_behind == 0.0f, "behind coverage %g", double(c_behind));
        CHECK(std::fabs(c_sweep - 0.12f) < 1e-3f,
              "tower's shadow on the ground (x -3..3, y -2..0, z 5..29.5): coverage %g, want 0.12",
              double(c_sweep));
        const RtBounds across = RtBounds::FromBox({-3, -2, -8}, {3, 0, 29.5f});
        CHECK(RtCachePolicy::ScreenCoverage(across, view, 1.0f, 1.0f) == 1.0f,
              "a box from behind the camera into view: all of it");
        // Edge cases: no moon (zero vector): no sweep, no coverage; a moon along one axis with
        // the box outside the receivers' slab on another axis (the ray never changes it): none;
        // a flat box (a roof quad above the ground) still sweeps onto it.
        const float zero[3] = {0, 0, 0};
        CHECK(!RtCachePolicy::ShadowSweep(tower, zero, 400.0f, &ground).Valid() &&
                  !RtCachePolicy::ShadowSweep(tower, zero, 400.0f, nullptr).Valid() &&
                  RtCachePolicy::ScreenCoverage(
                      RtCachePolicy::ShadowSweep(tower, zero, 400.0f, &ground), view, 1.0f,
                      1.0f) == 0.0f,
              "zero moon: no sweep, no coverage");
        const float up[3] = {0, 1, 0}; // straight overhead: x and z never change
        const RtBounds beside = RtBounds::FromBox({40, 0, 10}, {42, 10, 12}); // x outside -30..30
        CHECK(!RtCachePolicy::ShadowSweep(beside, up, 400.0f, &ground).Valid(),
              "moon overhead, box outside the receivers in x: no sweep");
        const RtBounds above = RtBounds::FromBox({-1, 5, 10}, {1, 6, 12});
        const auto down = RtCachePolicy::ShadowSweep(above, up, 400.0f, &ground);
        CHECK(down.Valid() && std::fabs(down.Min()[1] + 2.0f) < 0.05f &&
                  std::fabs(down.Max()[1]) < 0.05f && std::fabs(down.Min()[0] + 1.0f) < 0.05f,
              "moon overhead: the box's footprint on the ground (y %g..%g)",
              double(down.Min()[1]), double(down.Max()[1]));
        const RtBounds flat_roof = RtBounds::FromBox({-2, 4, 20}, {2, 4, 24}); // zero height
        const auto roof = RtCachePolicy::ShadowSweep(flat_roof, moon, 400.0f, &ground);
        CHECK(roof.Valid() && roof.Max()[2] > 24.0f && std::fabs(roof.Min()[1] + 2.0f) < 0.05f,
              "flat box: swept onto the ground (z max %g)", double(roof.Max()[2]));
    }

    // Kept candidates that duplicate each other (old occurrences of one draw at the same place:
    // same draw identity, IoU >= 0.5): the most recently drawn stays, the others go. Boxes that
    // overlap but belong to different draws (parts of one building, another LOD) all stay: a
    // part dropped for its box would lose its shadow.
    {
        using Vulkan::RtShaders::RtBounds;
        const RtBounds a = RtBounds::FromBox({0, 0, 0}, {10, 10, 10});
        const RtBounds a_lod = RtBounds::FromBox({0.2f, 0, 0}, {10.2f, 10, 10});
        const RtBounds a_old = RtBounds::FromBox({0, 0.3f, 0}, {10, 10.3f, 10});
        const RtBounds b = RtBounds::FromBox({20, 0, 0}, {30, 10, 10});
        const RtBounds half = RtBounds::FromBox({5, 0, 0}, {15, 10, 10}); // IoU 1/3 with a
        const std::vector<RtBounds> boxes{a_old, a, b, a_lod, half};
        const std::vector<u64> last{100, 500, 300, 400, 200};
        // a_old and a are one draw (group 7); a_lod is another draw (group 8) at the same place.
        const std::vector<u64> group{7, 7, 9, 8, 7};
        auto kept = RtCachePolicy::DistinctKept(boxes, last, group);
        std::sort(kept.begin(), kept.end());
        CHECK((kept == std::vector<size_t>{1, 2, 3, 4}),
              "duplicates: a's old occurrence goes; b, the other draw, the half overlap stay "
              "(%zu kept)", kept.size());
        CHECK(RtCachePolicy::DistinctKept({}, {}, {}).empty(), "no candidates");
        // The first `fixed` boxes are already in the TLAS (drawn): never returned, and a
        // candidate that duplicates one of the same draw goes whatever its age.
        const std::vector<RtBounds> with_drawn{a, b, a_lod, half, a_old};
        const std::vector<u64> last2{~0ull, ~0ull, 400, 200, 900};
        const std::vector<u64> group2{7, 9, 8, 7, 7};
        auto kept2 = RtCachePolicy::DistinctKept(with_drawn, last2, group2, 2);
        std::sort(kept2.begin(), kept2.end());
        CHECK((kept2 == std::vector<size_t>{2, 3}),
              "drawn first: the other draw and the half overlap stay (%zu kept)", kept2.size());
        // Many boxes in one place and a big one: the same answer as the plain pairwise test.
        std::vector<RtBounds> many;
        std::vector<u64> ages, groups;
        for (int i = 0; i < 300; ++i) {
            const float x = float((i * 37) % 50), z = float((i * 11) % 40);
            const float sx = 1.0f + float(i % 7), sz = 1.0f + float(i % 5);
            many.push_back(RtBounds::FromBox({x, 0, z}, {x + sx, 3, z + sz}));
            ages.push_back(u64(i * 7919 % 1000));
            groups.push_back(u64(i % 3));
        }
        many.push_back(RtBounds::FromBox({-500, -10, -500}, {500, 10, 500}));
        ages.push_back(5);
        groups.push_back(1);
        auto fast = RtCachePolicy::DistinctKept(many, ages, groups, 10);
        std::vector<size_t> order;
        for (size_t i = 10; i < many.size(); ++i) {
            order.push_back(i);
        }
        std::stable_sort(order.begin(), order.end(),
                         [&](size_t x, size_t y) { return ages[x] > ages[y]; });
        std::vector<size_t> slow, accepted{0, 1, 2, 3, 4, 5, 6, 7, 8, 9};
        for (const size_t i : order) {
            bool dup = false;
            for (const size_t j : accepted) {
                dup = dup || (groups[j] == groups[i] &&
                              RtCachePolicy::BoxIoU(many[j], many[i]) >= RtCachePolicy::OverlapIoU);
            }
            if (!dup) {
                accepted.push_back(i);
                slow.push_back(i);
            }
        }
        std::sort(fast.begin(), fast.end());
        std::sort(slow.begin(), slow.end());
        CHECK(fast == slow, "grid and pairwise agree (%zu vs %zu)", fast.size(), slow.size());
    }

    // Kept entries that duplicate a drawn one (another LOD or an old occurrence at the same
    // place: world-box IoU >= 0.5) are dropped.
    {
        using Vulkan::RtShaders::RtBounds;
        const RtBounds a = RtBounds::FromBox({0, 0, 0}, {10, 10, 10});
        const RtBounds same = RtBounds::FromBox({0.5f, 0, 0}, {10.5f, 10, 10}); // IoU ~0.9
        const RtBounds half = RtBounds::FromBox({5, 0, 0}, {15, 10, 10});      // IoU 1/3
        const RtBounds apart = RtBounds::FromBox({20, 0, 0}, {30, 10, 10});
        const RtBounds flat = RtBounds::FromBox({0, 0, 0}, {10, 0, 10});       // a floor quad
        const RtBounds flat2 = RtBounds::FromBox({0, 0, 0}, {10, 0, 9.5f});
        CHECK(std::fabs(RtCachePolicy::BoxIoU(a, a) - 1.0f) < 1e-4f, "IoU self %g",
              double(RtCachePolicy::BoxIoU(a, a)));
        CHECK(std::fabs(RtCachePolicy::BoxIoU(a, half) - 1.0f / 3.0f) < 1e-3f, "IoU half %g",
              double(RtCachePolicy::BoxIoU(a, half)));
        CHECK(RtCachePolicy::BoxIoU(a, apart) == 0.0f, "IoU apart");
        CHECK(RtCachePolicy::BoxIoU(flat, flat2) > 0.9f, "flat boxes: IoU %g",
              double(RtCachePolicy::BoxIoU(flat, flat2)));
        // The prefilter: IoU >= 0.5 implies the candidate's centre lies in the drawn box.
        CHECK(RtCachePolicy::ContainsCentre(a, same) && !RtCachePolicy::ContainsCentre(a, apart),
              "centre containment");
        CHECK(RtCachePolicy::ContainsCentre(flat2, flat), "flat boxes: centre contained");
        for (float shift = 0.0f; shift < 10.0f; shift += 0.25f) {
            const RtBounds moved = RtBounds::FromBox({shift, shift * 0.3f, 0}, {10 + shift, 10, 10});
            if (RtCachePolicy::BoxIoU(a, moved) >= RtCachePolicy::OverlapIoU) {
                CHECK(RtCachePolicy::ContainsCentre(a, moved),
                      "IoU >= 0.5 without centre containment (shift %g)", double(shift));
            }
        }
    }
    // The cap: at most keep_max kept entries, in a total order (coverage descending, then in the
    // TLAS last frame, then the draw group, then nearer), so the choice does not depend on the
    // cache's iteration order when coverages tie (many sweeps pass the camera: coverage 1).
    {
        using Vulkan::RtKeepRank;
        RtCachePolicy q(100 * MiB, 200.0f, 1800, 120, 3);
        CHECK(q.KeepMax() == 3, "keep max %zu", q.KeepMax());
        CHECK(q.IdleFrames() == 1800, "idle frames %u", q.IdleFrames());
        CHECK(RtCachePolicy(MiB, 200.0f, 1800).KeepMax() == 256, "default keep max 256");
        // ids 10, 11 and 12 are occurrences of one draw (group 2, same distance): only the full
        // key (id) orders them.
        const std::vector<RtKeepRank> ranks{
            {.coverage = 0.1f, .in_tlas = false, .distance = 5.0f, .group = 1, .id = 1},
            {.coverage = 1.0f, .in_tlas = false, .distance = 9.0f, .group = 2, .id = 12},
            {.coverage = 1.0f, .in_tlas = true, .distance = 50.0f, .group = 3, .id = 3},
            {.coverage = 1.0f, .in_tlas = false, .distance = 9.0f, .group = 2, .id = 10},
            {.coverage = 1.0f, .in_tlas = false, .distance = 9.0f, .group = 2, .id = 11},
            {.coverage = 0.5f, .in_tlas = true, .distance = 1.0f, .group = 6, .id = 6},
        };
        const auto ids_of = [&](const std::vector<RtKeepRank>& r, size_t n) {
            std::vector<u64> g;
            for (const size_t i : RtCachePolicy::ChooseKept(r, n)) {
                g.push_back(r[i].id);
            }
            return g; // in ChooseKept's order
        };
        // Coverage 1 ties: in the TLAS last frame (3) first, then the group, then the distance,
        // then the full key (10 < 11 < 12).
        CHECK((ids_of(ranks, 3) == std::vector<u64>{3, 10, 11}),
              "ties broken by in-TLAS, group, distance, then the full key");
        bool same = true;
        int perms = 0;
        std::vector<RtKeepRank> shuffled = ranks;
        const auto by_id = [](const RtKeepRank& x, const RtKeepRank& y) { return x.id < y.id; };
        std::sort(shuffled.begin(), shuffled.end(), by_id);
        do {
            ++perms;
            for (size_t n = 1; n <= ranks.size(); ++n) {
                same = same && ids_of(shuffled, n) == ids_of(ranks, n);
            }
        } while (std::next_permutation(shuffled.begin(), shuffled.end(), by_id));
        CHECK(perms == 720, "all %d permutations", perms);
        CHECK(same, "the chosen list does not depend on the input order (every n, 720 orders)");
        CHECK(RtCachePolicy::ChooseKept(std::vector<RtKeepRank>(2), 5).size() == 2,
              "under the cap: all");
    }
    // The receivers: last frame's receivers stand in while a drawn entry has no box, but not
    // after a reset (area change, camera jump): a stale far box is a wrong bound.
    {
        using Vulkan::RtShaders::RtBounds;
        const RtBounds here = RtBounds::FromBox({0, 0, 0}, {10, 10, 10});
        const RtBounds far = RtBounds::FromBox({5000, 0, 5000}, {5010, 10, 5010});
        const auto eq = [](const RtBounds& a, const RtBounds& b) {
            return a.lo == b.lo && a.hi == b.hi;
        };
        CHECK(eq(RtCachePolicy::Receivers(here, false, far, false), here), "all boxed: boxed");
        CHECK(eq(RtCachePolicy::Receivers(here, false, far, true), here), "all boxed, reset: boxed");
        const RtBounds u = RtCachePolicy::Receivers(here, true, far, false);
        CHECK(eq(u, RtBounds::FromBox({0, 0, 0}, {5010, 10, 5010})), "unboxed: union with prev");
        CHECK(!RtCachePolicy::Receivers(here, true, far, true).Valid(),
              "unboxed after a reset: Empty (plain sweep), not the stale far box");
        CHECK(!RtCachePolicy::Receivers(here, true, RtBounds::Empty(), false).Valid(),
              "unboxed, no prev: Empty");
        // A caster near `here` whose shadow can only fall near `here`: with the stale far box as
        // the bound, the sweep would be cut against the wrong place.
        const RtBounds caster = RtBounds::FromBox({20, 0, 0}, {25, 30, 5});
        const float moon[3] = {1.0f, 1.0f, 0.0f};
        const auto stale = RtCachePolicy::ShadowSweep(caster, moon, 400.0f, &far);
        const RtBounds none = RtCachePolicy::Receivers(here, true, far, true);
        const auto plain = RtCachePolicy::ShadowSweep(caster, moon, 400.0f, &none);
        CHECK(!eq(stale, plain), "the stale bound changes the sweep (what the reset avoids)");
        CHECK(plain.Valid(), "the plain sweep after a reset is valid");
        CHECK(RtCachePolicy::ReceiversJump == 50.0f, "jump threshold 50 units");
    }
}

#ifdef BB_RT_RENDERER_TEST
/// The renderer's RayTracing on a Metal::Device: two draws (a blocker quad in front of a depth
/// plane, a small quad beside it), the shadowed directional light draw with its cbLight and
/// cbSceneParam buffers, the depth and the mask among its textures.
void TestRenderer() {
    using Vulkan::RayTracing;
    auto& settings = BbSettings::Get();
    settings.ray_tracing = BbSettings::RtOff; // start off: the scene must still be built
    // The persistent scene is on by default (radius 200); set explicitly so the cases hold.
    setenv("BB_RT_KEEP_RADIUS", "200", 1);
    setenv("BB_RT_DISTINCT_EVERY", "1", 1); // the duplicate test every frame (counters below)
    settings.rt_quality = BbSettings::RtMedium;
    setenv("BB_RT_GI", "1", 1); // bounce light (in no quality level), for its case below
    Metal::Device device;
    Vulkan::Scheduler scheduler(device, false);
    id<MTLDevice> dev = (__bridge id<MTLDevice>)device.NativeDevice();

    // Object motion's positions (clip space, element 0 reserved), as the vertex variants store
    // them: draw A (6 vertices) the blocker quad at z = 5, draw B a small quad at z = 8.
    std::vector<std::array<float, 4>> positions(64, {0, 0, 0, 0});
    const std::array<std::array<float, 3>, 6> quad_a{
        {{-1, -1, 5}, {1, -1, 5}, {-1, 1, 5}, {-1, 1, 5}, {1, -1, 5}, {1, 1, 5}}};
    const std::array<std::array<float, 3>, 6> quad_b{
        {{3, -1, 8}, {4, -1, 8}, {3, 0, 8}, {3, 0, 8}, {4, -1, 8}, {4, 0, 8}}};
    for (u32 i = 0; i < 6; ++i) {
        positions[1 + i] = Clip(quad_a[i][0], quad_a[i][1], quad_a[i][2]);
        positions[20 + i] = Clip(quad_b[i][0], quad_b[i][1], quad_b[i][2]);
    }
    id<MTLBuffer> pos_buf = [dev newBufferWithBytes:positions.data()
                                             length:positions.size() * 16
                                            options:MTLResourceStorageModeShared];
    device.MakeResident((__bridge void*)pos_buf);
    Shader::MotionVectors::positions_address = pos_buf.gpuAddress;

    RayTracing rt(device, scheduler);
    // The cases below read the traced value itself in the mask: the traced shadow replaces the
    // game's there. The default, the darker of the two, has its own case.
    CHECK(rt.ShadowMin(), "the traced shadow is combined with the game's by default");
    rt.SetShadowMin(false);
    rt.SetLateSkip(0.0); // the cases below time nothing; the late-frame skip has its own case
    const bool apple9 = [dev supportsFamily:MTLGPUFamilyApple9];
    CHECK(settings.rt_support.load() ==
              int(BbSettings::ClassifyRtChip(device.Name(), apple9)),
          "rt_support %d", settings.rt_support.load());
    if (!apple9) {
        CHECK(!RayTracing::Active(), "not Apple9: not active");
        std::printf("rt-renderer-test: not an Apple9 GPU, renderer cases skipped\n");
        return;
    }
    CHECK(RayTracing::Active() && rt.Enabled(), "Apple9: the ray tracer is created");
    CHECK(!RayTracing::ShadowsOn() && !settings.rt_live, "ray_tracing=off: starts off");

    const auto texture = [&](MTLPixelFormat format, MTLTextureUsage usage) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                                    width:W
                                                                                   height:H
                                                                                mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = usage;
        return [dev newTextureWithDescriptor:d];
    };
    // Depth: a plane at z = 10 facing the camera. Mask: RGBA8 render target, blue = 30.
    id<MTLTexture> depth = texture(MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
    std::vector<float> depth_data(W * H, zs + zo / 10.0f);
    [depth replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:depth_data.data()
             bytesPerRow:W * 4];
    id<MTLTexture> mask = texture(MTLPixelFormatRGBA8Unorm,
                                  MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    const auto reset_mask = [&] {
        std::vector<u8> init(W * H * 4);
        for (u32 i = 0; i < W * H; ++i) {
            init[i * 4 + 0] = 10, init[i * 4 + 1] = 20, init[i * 4 + 2] = 30, init[i * 4 + 3] = 40;
        }
        [mask replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:init.data()
                bytesPerRow:W * 4];
    };
    /// Mask pixels whose blue is not 30 any more.
    const auto mask_changed = [&] {
        std::vector<u8> px(W * H * 4);
        [mask getBytes:px.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H)
           mipmapLevel:0];
        u32 changed = 0;
        for (u32 i = 0; i < W * H; ++i) {
            changed += px[i * 4 + 2] != 30 ? 1 : 0;
        }
        return changed;
    };
    reset_mask();

    // cbSceneParam (864 bytes): the scene constants, floats 80-82 the world direction to the moon
    // (toward the camera: the blocker shades the plane's centre). cbLight (288 bytes): a point
    // light (view-space position and radius), which must not steer the shadows.
    std::vector<float> light_set(72, 0.0f), scene_params(216, 0.0f);
    light_set[0] = 30.0f, light_set[1] = -20.0f, light_set[2] = 9.0f, light_set[3] = 60.0f;
    scene_params[0] = 3000.0f, scene_params[1] = 1.0f / 3000.0f;
    scene_params[4] = float(W) * 2.0f, scene_params[5] = float(H) * 2.0f;
    scene_params[82] = -1.0f;
    PutCascade(scene_params.data(), {0.0f, 0.0f, -1.0f}, {xs, ys, zs, zo}); // the game's cascade
    const std::array<std::pair<u32, const void*>, 2> buffers{
        {{288, light_set.data()}, {864, scene_params.data()}}};
    void* textures[2] = {(__bridge void*)depth, (__bridge void*)mask};
    const std::array<float, 12> identity = Identity3x4();

    bool alpha_a = false;       // draw A's pixel shader discards (alpha-tested)
    u64 a_shader = 0xa11ce;     // draw A's shader (its key): a new value is a new cache entry
    bool a_skinned = false;     // draw A is drawn on a skeleton (a character)
    const auto draw = [&](u64 shader, u32 store, bool skinned = false) {
        RayTracing::DrawInput in{};
        in.alpha_tested = shader == a_shader && alpha_a;
        in.key = {.shader = shader, .geometry = 1, .index_count = 6, .instances = 1,
                  .vertices = {0, 6}};
        in.triangle_list = true;
        in.index_count = 6;
        in.skinned = skinned; // no model constants: classified as a character
        if (rt.AddDraw(in)) {
            const u32 param[8] = {store, 0, 6, 0, 0, 0, 1, 0};
            rt.SetPositions(param);
        }
    };
    /// One frame: the draws, then the shadowed directional light draw; the camera at z = cam_z
    /// (world units); `with_c`: a character (skinned) draw too; `draws` false: none (a loading
    /// screen).
    // The game's ambient light draw (3fe9e964) comes before the shadowed one: it binds the scene
    // constants too (no cbLight) and, first among its colour textures, a 1x1 RGBA16Float render
    // target.
    id<MTLTexture> tiny = [&] {
        MTLTextureDescriptor* d =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                               width:1
                                                              height:1
                                                           mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        return [dev newTextureWithDescriptor:d];
    }();
    const std::array<u16, 4> tiny_init{0x3c00, 0x3c00, 0x3c00, 0x3c00}; // 1.0 (half)
    [tiny replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:tiny_init.data()
            bytesPerRow:8];
    std::vector<float> ambient_cb(52, 0.0f);
    const std::array<std::pair<u32, const void*>, 2> ambient_buffers{
        {{208, ambient_cb.data()}, {864, scene_params.data()}}};
    void* ambient_textures[3] = {(__bridge void*)depth, (__bridge void*)tiny, (__bridge void*)mask};
    // The game's occlusion composite draw (a291c498) comes before both: it binds a G-buffer
    // target and the occlusion (SSAO) texture, half the scene's size.
    id<MTLTexture> occlusion = [&] {
        MTLTextureDescriptor* d =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:W / 2
                                                              height:H / 2
                                                           mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        return [dev newTextureWithDescriptor:d];
    }();
    const auto reset_occlusion = [&] {
        std::vector<u8> px((W / 2) * (H / 2) * 4);
        for (size_t i = 0; i < px.size(); i += 4) {
            px[i] = 200, px[i + 1] = 100, px[i + 2] = 50, px[i + 3] = 25;
        }
        [occlusion replaceRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0
                       withBytes:px.data() bytesPerRow:(W / 2) * 4];
    };
    // Pixels whose red fell, and whose other channels changed.
    const auto occlusion_changed = [&] {
        std::vector<u8> px((W / 2) * (H / 2) * 4);
        [occlusion getBytes:px.data() bytesPerRow:(W / 2) * 4
                 fromRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0];
        std::pair<u32, u32> n{0, 0};
        for (size_t i = 0; i < px.size(); i += 4) {
            n.first += px[i] < 200;
            n.second += px[i] > 200 || px[i + 1] != 100 || px[i + 2] != 50 || px[i + 3] != 25;
        }
        return n;
    };
    reset_occlusion();
    void* occlusion_textures[1] = {(__bridge void*)occlusion};
    bool with_occlusion = false;
    // One of the game's local-light draws (7cc2c044: one point light) comes after the shadowed
    // draw: 208 bytes of camera constants, 144 bytes of light (view space: 2 in front of the
    // camera, on its axis, reach 14.1), the depth and the occlusion texture.
    std::vector<float> local_cb(52, 0.0f);
    std::vector<float> local_light(36, 0.0f);
    local_light[2] = 2.0f, local_light[3] = 0.005f;
    local_light[4] = local_light[5] = local_light[6] = 1.0f;
    const std::array<std::pair<u32, const void*>, 2> local_buffers{
        {{208, local_cb.data()}, {144, local_light.data()}}};
    void* local_textures[2] = {(__bridge void*)depth, (__bridge void*)occlusion};
    bool with_local = false;
    // Bounce light: the ambient draw and the shadowed draw render into the diffuse light (here
    // RGBA16Float, 1 1 1 7); the combine draw (32e47788) at the frame's end binds the depth and
    // the lit colour, here a frame that shows B (x 3..4, y -1..0, z 8: columns 50-55, rows
    // 32-39) bright in front of the dark plane.
    id<MTLTexture> diffuse = texture(MTLPixelFormatRGBA16Float,
                                     MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    id<MTLTexture> lit_colour = texture(MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead);
    const auto reset_diffuse = [&] {
        std::vector<__fp16> px(W * H * 4);
        for (u32 i = 0; i < W * H; ++i) {
            px[i * 4] = px[i * 4 + 1] = px[i * 4 + 2] = 1.0f, px[i * 4 + 3] = 7.0f;
        }
        [diffuse replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:px.data()
                   bytesPerRow:W * 8];
    };
    /// The diffuse target's mean over a block of pixels.
    const auto diffuse_mean = [&](u32 x0, u32 x1, u32 y0, u32 y1) {
        std::vector<__fp16> px(W * H * 4);
        [diffuse getBytes:px.data() bytesPerRow:W * 8 fromRegion:MTLRegionMake2D(0, 0, W, H)
              mipmapLevel:0];
        std::array<double, 4> sum{};
        for (u32 y = y0; y < y1; ++y) {
            for (u32 x = x0; x < x1; ++x) {
                for (u32 k = 0; k < 4; ++k) {
                    sum[k] += double(px[(y * W + x) * 4 + k]);
                }
            }
        }
        const double n = double((x1 - x0) * (y1 - y0));
        return std::array<float, 4>{float(sum[0] / n), float(sum[1] / n), float(sum[2] / n),
                                    float(sum[3] / n)};
    };
    {
        std::vector<__fp16> px(W * H * 4);
        for (u32 y = 0; y < H; ++y) {
            for (u32 x = 0; x < W; ++x) {
                const bool dark = !(x >= 50 && x < 56 && y >= 32 && y < 40);
                __fp16* q = &px[(y * W + x) * 4];
                q[0] = dark ? 0.1f : 4.0f, q[1] = dark ? 0.1f : 2.0f, q[2] = dark ? 0.1f : 1.0f;
                q[3] = 1.0f;
            }
        }
        [lit_colour replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:px.data()
                      bytesPerRow:W * 8];
    }
    reset_diffuse();
    id<MTLTexture> lit_depth = texture(MTLPixelFormatR32Float, MTLTextureUsageShaderRead);
    {
        std::vector<float> d(W * H, zs + zo / 10.0f);
        for (u32 y = 32; y < 40; ++y) {
            for (u32 x = 50; x < 56; ++x) {
                d[y * W + x] = zs + zo / 8.0f;
            }
        }
        [lit_depth replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:d.data()
                     bytesPerRow:W * 4];
    }
    void* diffuse_targets[1] = {(__bridge void*)diffuse};
    void* combine_textures[2] = {(__bridge void*)lit_depth, (__bridge void*)lit_colour};
    bool with_bounce = false;
    const auto frame = [&](bool with_b, float cam_z = 0.0f, bool with_c = false,
                           bool draws = true, bool with_d = false, bool ambient = false) {
        std::array<float, 12> view = identity, inv_view = identity;
        view[11] = -cam_z;
        inv_view[11] = cam_z;
        rt.OnFrameStart();
        if (draws) {
            draw(a_shader, 1, a_skinned);
        }
        if (draws && with_b) {
            draw(0xb0b, 20);
        }
        if (draws && with_c) {
            draw(0xc0c, 20, true);
        }
        if (draws && with_d) {
            draw(a_shader, 1); // A drawn twice: its second occurrence, at A's place
        }
        if (with_occlusion) {
            rt.OnLightDraw({
                .ps_hash = 0xa291c498u,
                .textures = occlusion_textures,
                .num_textures = 1,
                .width = W,
                .height = H,
                .proj = {xs, ys, zs, zo},
                .view = view,
                .inv_view = inv_view,
                .jitter = {0.0f, 0.0f},
            });
        }
        if (ambient || with_bounce) {
            rt.OnLightDraw({
                .ps_hash = 0x3fe9e964u,
                .buffers = ambient_buffers.data(),
                .num_buffers = u32(ambient_buffers.size()),
                .textures = ambient_textures,
                .num_textures = 3,
                .targets = diffuse_targets,
                .num_targets = with_bounce ? 1u : 0u,
                .width = W,
                .height = H,
                .proj = {xs, ys, zs, zo},
                .view = view,
                .inv_view = inv_view,
                .jitter = {0.0f, 0.0f},
            });
        }
        rt.OnLightDraw({
            .ps_hash = 0xd92266b9u,
            .buffers = buffers.data(),
            .num_buffers = u32(buffers.size()),
            .textures = textures,
            .num_textures = 2,
            .targets = diffuse_targets,
            .num_targets = with_bounce ? 1u : 0u,
            .width = W,
            .height = H,
            .proj = {xs, ys, zs, zo},
            .view = view,
            .inv_view = inv_view,
            .jitter = {0.0f, 0.0f},
        });
        if (with_bounce) {
            rt.OnLightDraw({
                .ps_hash = 0x32e47788u,
                .textures = combine_textures,
                .num_textures = 2,
                .width = W,
                .height = H,
                .proj = {xs, ys, zs, zo},
                .view = view,
                .inv_view = inv_view,
                .jitter = {0.0f, 0.0f},
            });
        }
        if (with_local) {
            rt.OnLightDraw({
                .ps_hash = 0x7cc2c044u,
                .buffers = local_buffers.data(),
                .num_buffers = u32(local_buffers.size()),
                .textures = local_textures,
                .num_textures = 2,
                .width = W,
                .height = H,
                .proj = {xs, ys, zs, zo},
                .view = view,
                .inv_view = inv_view,
                .jitter = {0.0f, 0.0f},
            });
        }
        scheduler.Finish();
    };

    // Never on yet: nothing captured, allocated or built (ray_tracing=off costs nothing).
    frame(true);
    frame(true);
    auto c = rt.GetCounters();
    CHECK(c.builds == 0 && c.cached == 0 && c.traces == 0,
          "never on: builds %llu cached %u traces %llu, want 0 0 0", (unsigned long long)c.builds,
          c.cached, (unsigned long long)c.traces);
    CHECK(c.pool_bytes == 0 && c.allocated_bytes == 0, "never on: pool %llu, buffers %llu bytes",
          (unsigned long long)c.pool_bytes, (unsigned long long)c.allocated_bytes);
    CHECK(!RayTracing::Capturing(), "never on: not capturing");
    CHECK(mask_changed() == 0, "never on: %u mask pixels written", mask_changed());

    // First on: buffers allocated, the draw built and traced in the same frame.
    RayTracing::SetShadows(true);
    CHECK(RayTracing::ShadowsOn() && settings.rt_live, "SetShadows(true) sets rt_live");
    frame(false);
    c = rt.GetCounters();
    CHECK(RayTracing::Capturing() && c.allocated_bytes > 0 && c.pool_bytes > 0,
          "first on: capturing, buffers %llu, pool %llu", (unsigned long long)c.allocated_bytes,
          (unsigned long long)c.pool_bytes);
    CHECK(c.cached == 1 && c.builds == 1 && c.traces == 1,
          "first on: cached %u builds %llu traces %llu, want 1 1 1", c.cached,
          (unsigned long long)c.builds, (unsigned long long)c.traces);
    CHECK(mask_changed() > 0, "first on: the traced shadow reaches the mask");
    // ... in the right place (review M2): the blocker (x, y in -1..1 at z = 5) shades the plane's
    // centre under a moon behind the camera; a corner is lit.
    const auto blue_at = [&](u32 x, u32 y) {
        u8 px[4] = {};
        [mask getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(x, y, 1, 1) mipmapLevel:0];
        return px[2];
    };
    CHECK(blue_at(W / 2, H / 2) < 30 && blue_at(2, 2) > 30,
          "first on: centre blue %u (shadowed, < 30), corner %u (lit, > 30)", blue_at(W / 2, H / 2),
          blue_at(2, 2));

    // Off after that: still built (a new draw too), nothing traced, the mask untouched.
    RayTracing::ToggleShadows();
    CHECK(!RayTracing::ShadowsOn() && !settings.rt_live, "ToggleShadows turns it off");
    reset_mask();
    frame(true);
    c = rt.GetCounters();
    CHECK(c.cached == 2 && c.builds == 2, "off (new draw): cached %u builds %llu, want 2 2",
          c.cached, (unsigned long long)c.builds);
    CHECK(c.traces == 1, "off: %llu traces, want 1", (unsigned long long)c.traces);
    CHECK(mask_changed() == 0, "off: %u mask pixels written, want none", mask_changed());

    // On again: traced on the next frame from the cached scene (no rebuild).
    RayTracing::SetShadows(true);
    frame(true);
    c = rt.GetCounters();
    CHECK(c.traces == 2, "on again: %llu traces, want 2", (unsigned long long)c.traces);
    CHECK(c.cached == 2 && c.builds == 2, "on again: cached %u builds %llu, want 2 2 (no rebuild)",
          c.cached, (unsigned long long)c.builds);
    CHECK(mask_changed() > 0, "on again: the traced shadow reaches the mask");

    // With the ambient light draw first (as in play): the moon shadow still goes into the
    // shadowed draw's mask, and nothing into the ambient draw's 1x1 target.
    reset_mask();
    frame(true, 0.0f, false, true, false, true);
    CHECK(mask_changed() > 0, "ambient draw first: the traced shadow reaches the mask (%u px)",
          mask_changed());
    std::array<u16, 4> tiny_px{};
    [tiny getBytes:tiny_px.data() bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 1, 1)
       mipmapLevel:0];
    CHECK(tiny_px == tiny_init, "ambient draw first: its 1x1 target untouched (%04x %04x %04x)",
          tiny_px[0], tiny_px[1], tiny_px[2]);

    // With the occlusion composite draw first (as in play): ambient occlusion is traced into
    // the occlusion texture's red channel (times what the game wrote), from the second such
    // frame on (the depth is the one the shadowed draw of the frame before sampled). Nothing in
    // this scene is within its radius of the plane: no pixel darkens, no other channel changes,
    // and the pass runs (two traces a frame). Off: not traced.
    {
        with_occlusion = true;
        const u64 before = rt.GetCounters().traces;
        frame(true);
        frame(true);
        const u64 after = rt.GetCounters().traces;
        CHECK(after - before == 4, "occlusion draw: %llu traces in 2 frames, want 4",
              (unsigned long long)(after - before));
        const auto changed = occlusion_changed();
        CHECK(changed.first == 0 && changed.second == 0,
              "occlusion draw: %u pixels darkened, %u with other channels changed (want 0 0)",
              changed.first, changed.second);
        RayTracing::SetShadows(false);
        frame(true);
        CHECK(rt.GetCounters().traces == after, "occlusion draw, off: traced");
        RayTracing::SetShadows(true);
        // The player's switch (ray_tracing_ao) over the level: off at Medium leaves the moon's
        // trace alone, Low by itself too, on at Low traces the occlusion as well. A frame to
        // settle after each change, then two counted.
        const auto traces_in_two = [&] {
            frame(true);
            const u64 from = rt.GetCounters().traces;
            frame(true);
            frame(true);
            return rt.GetCounters().traces - from;
        };
        settings.rt_ao = BbSettings::RtOff;
        u64 n = traces_in_two();
        CHECK(n == 2, "medium, occlusion switched off: %llu traces in 2 frames, want 2",
              (unsigned long long)n);
        settings.rt_ao = BbSettings::RtAuto;
        settings.rt_quality = BbSettings::RtLow;
        n = traces_in_two();
        CHECK(n == 2, "low: %llu traces in 2 frames, want 2", (unsigned long long)n);
        settings.rt_ao = BbSettings::RtOn;
        n = traces_in_two();
        CHECK(n == 4, "low, occlusion switched on: %llu traces in 2 frames, want 4",
              (unsigned long long)n);
        settings.rt_ao = BbSettings::RtAuto;
        settings.rt_quality = BbSettings::RtMedium;
        n = traces_in_two();
        CHECK(n == 4, "medium again: %llu traces in 2 frames, want 4", (unsigned long long)n);
        with_occlusion = false;
        reset_mask();
    }
    // With a local-light draw: its light is used from the next frame on (the shadows are written
    // before the frame's first local-light draw). The blocker (x, y in -1..1 at z = 5) is
    // between the light at z = 2 and the plane's centre: the occlusion texture's red falls
    // there, stays at a corner (outside the shadow, -2.7..2.7 on the plane), other channels
    // stay.
    {
        with_local = true;
        rt.SetLightsStatic(true); // the blocker is static scenery: see the default below
        reset_occlusion();
        const u64 before = rt.GetCounters().traces;
        frame(true);
        const u64 first = rt.GetCounters().traces;
        frame(true);
        frame(true);
        const u64 after = rt.GetCounters().traces;
        CHECK(first - before == 1 && after - first == 4,
              "local light: %llu traces in its first frame (want 1: the moon), %llu in the next "
              "two (want 4)",
              (unsigned long long)(first - before), (unsigned long long)(after - first));
        std::vector<u8> px((W / 2) * (H / 2) * 4);
        [occlusion getBytes:px.data() bytesPerRow:(W / 2) * 4
                 fromRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0];
        const u8* centre = &px[((H / 4) * (W / 2) + W / 4) * 4];
        const u8* corner = &px[(2 * (W / 2) + 2) * 4];
        CHECK(centre[0] < 150 && corner[0] == 200,
              "local light: red behind the blocker %u (want < 150), at a corner %u (want 200)",
              centre[0], corner[0]);
        CHECK(occlusion_changed().second == 0, "local light: %u pixels with other channels changed",
              occlusion_changed().second);
        // The default: static scenery does not block a local light (the game's lamps sit inside
        // the meshes that carry them), an actor (here a skinned draw without model constants)
        // does. 60 frames: the shadow above
        // leaves the accumulated history.
        const auto centre_after = [&](u32 frames) {
            for (u32 i = 0; i < frames; ++i) {
                frame(true);
            }
            reset_occlusion();
            frame(true);
            frame(true);
            [occlusion getBytes:px.data() bytesPerRow:(W / 2) * 4
                     fromRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0];
            return std::pair<u32, u32>{px[((H / 4) * (W / 2) + W / 4) * 4],
                                       px[(2 * (W / 2) + 2) * 4]};
        };
        rt.SetLightsStatic(false);
        auto red = centre_after(60);
        CHECK(red.first >= 198 && red.second == 200,
              "local light, static blocker, default: red behind it %u (want 198-200), at a "
              "corner %u (want 200)",
              red.first, red.second);
        const u64 static_a = a_shader;
        a_shader = 0xa11cf, a_skinned = true;
        red = centre_after(12);
        CHECK(red.first < 150 && red.second == 200,
              "local light, skinned blocker: red behind it %u (want < 150), at a corner %u "
              "(want 200)",
              red.first, red.second);
        a_shader = static_a, a_skinned = false;
        centre_after(60);
        // The player's switch (ray_tracing_lights): off at Medium, only the moon is traced; on
        // at Low, the lamps' shadows too.
        const auto traces_in_two = [&] {
            frame(true);
            const u64 from = rt.GetCounters().traces;
            frame(true);
            frame(true);
            return rt.GetCounters().traces - from;
        };
        settings.rt_lights = BbSettings::RtOff;
        u64 n = traces_in_two();
        CHECK(n == 2, "medium, lamp shadows switched off: %llu traces in 2 frames, want 2",
              (unsigned long long)n);
        settings.rt_lights = BbSettings::RtOn;
        settings.rt_quality = BbSettings::RtLow;
        n = traces_in_two();
        CHECK(n == 4, "low, lamp shadows switched on: %llu traces in 2 frames, want 4",
              (unsigned long long)n);
        settings.rt_lights = BbSettings::RtAuto;
        n = traces_in_two();
        CHECK(n == 2, "low: %llu traces in 2 frames, want 2", (unsigned long long)n);
        settings.rt_quality = BbSettings::RtMedium;
        frame(true);
        with_local = false;
        reset_mask();
    }
    // Bounce light: from the second frame with a combine draw on (the lit scene is the frame
    // before's), one more trace a frame, added to the diffuse light before the shadowed draw.
    // Rays from the plane that hit the blocker's back (not in the lit scene, in its own shadow)
    // bring nothing; those that hit B bring its colour in the lit scene above the shadowed
    // mean, to the plane behind it (columns 46-51) and next to nothing far from it (a ray that
    // hits nothing brings none). Alpha is not written. Off: not traced.
    {
        with_bounce = true;
        const u64 before = rt.GetCounters().traces;
        frame(true);
        const u64 first = rt.GetCounters().traces;
        const auto untouched = diffuse_mean(0, W, 0, H);
        for (int i = 0; i < 12; ++i) {
            if (i == 11) {
                reset_diffuse();
            }
            frame(true);
        }
        const u64 after = rt.GetCounters().traces;
        CHECK(first - before == 1 && after - first == 24,
              "bounce light: %llu traces in its first frame (want 1: the moon), %llu in the next "
              "12 (want 24)",
              (unsigned long long)(first - before), (unsigned long long)(after - first));
        CHECK(untouched[0] == 1.0f && untouched[3] == 7.0f,
              "bounce light, no lit scene yet: the diffuse light changed (%g, alpha %g)",
              untouched[0], untouched[3]);
        const auto near_b = diffuse_mean(44, 54, 28, 44), far = diffuse_mean(2, 12, 20, 44);
        // (B is far brighter than the scene's means: its light is cut to 4 x the moonlit mean's
        // luminance, about a fifth of it. Measured: 1.029 1.014 1.006.)
        CHECK(near_b[0] > 1.01f && near_b[0] < 1.2f && near_b[1] > 1.005f &&
                  near_b[1] < near_b[0] && near_b[2] > 1.0f && near_b[2] < near_b[1],
              "bounce light around B: %g %g %g (want red 1.01-1.2, green and blue less each)",
              near_b[0], near_b[1], near_b[2]);
        CHECK(far[0] < 1.02f && far[0] >= 1.0f, "bounce light far from B: %g (want about 1)",
              far[0]);
        CHECK(near_b[3] == 7.0f && far[3] == 7.0f, "bounce light: alpha written (%g, want 7)",
              near_b[3]);
        RayTracing::SetShadows(false);
        reset_diffuse();
        frame(true);
        CHECK(rt.GetCounters().traces == after && diffuse_mean(0, W, 0, H)[0] == 1.0f,
              "bounce light, off: traced (diffuse %g)", diffuse_mean(0, W, 0, H)[0]);
        RayTracing::SetShadows(true);
        with_bounce = false;
        reset_mask();
    }

    // A frame with a hand-made light-draw list (review I1-I3).
    const auto light_frame = [&](std::initializer_list<RayTracing::LightDraw> lights) {
        rt.OnFrameStart();
        draw(a_shader, 1);
        for (const auto& l : lights) {
            rt.OnLightDraw(l);
        }
        scheduler.Finish();
    };
    const auto light = [&](u32 ps, const std::pair<u32, const void*>* bufs, u32 nbufs,
                           void** texs) {
        return RayTracing::LightDraw{.ps_hash = ps, .buffers = bufs, .num_buffers = nbufs,
                                     .textures = texs, .num_textures = 2, .width = W,
                                     .height = H, .proj = {xs, ys, zs, zo}, .view = identity,
                                     .inv_view = identity, .jitter = {0.0f, 0.0f}};
    };
    // I1: the shadowed draw recognised by its pixel shader alone, with no scene constants this
    // frame (no moon): the game's mask stays (no fallback direction).
    {
        const std::array<std::pair<u32, const void*>, 1> only_sets{{{288, light_set.data()}}};
        const u64 traces = rt.GetCounters().traces;
        reset_mask();
        light_frame({light(0xd92266b9u, only_sets.data(), 1, textures)});
        CHECK(mask_changed() == 0 && rt.GetCounters().traces == traces,
              "no moon this frame: %u mask pixels written, %llu traces, want none",
              mask_changed(), (unsigned long long)(rt.GetCounters().traces - traces));
    }
    // I2: scene constants whose floats 80-82 are a unit vector that is not the cascade's light
    // (say a fog direction): rejected, the game's mask stays. (The check is on the axis: the
    // cascade does not give the sign.)
    {
        std::vector<float> wrong = scene_params;
        wrong[80] = 0.6f, wrong[81] = 0.8f, wrong[82] = 0.0f;
        const std::array<std::pair<u32, const void*>, 2> bufs{
            {{288, light_set.data()}, {864, wrong.data()}}};
        const u64 traces = rt.GetCounters().traces;
        reset_mask();
        light_frame({light(0xd92266b9u, bufs.data(), 2, textures)});
        CHECK(mask_changed() == 0 && rt.GetCounters().traces == traces,
              "moon not the cascade's light: %u mask pixels written, %llu traces, want none",
              mask_changed(), (unsigned long long)(rt.GetCounters().traces - traces));
    }
    // I3: another light draw binding cbLight and the scene constants before the known shadowed
    // pixel shader (seen in earlier frames), with its own screen-sized blue target: the known one
    // gets the shadow, the other target is untouched.
    {
        id<MTLTexture> other = texture(MTLPixelFormatRGBA8Unorm,
                                       MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
        std::vector<u8> init(W * H * 4, 77);
        [other replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:init.data()
                 bytesPerRow:W * 4];
        void* other_textures[2] = {(__bridge void*)depth, (__bridge void*)other};
        reset_mask();
        light_frame({light(0x896e7242u, buffers.data(), 2, other_textures),
                     light(0xd92266b9u, buffers.data(), 2, textures)});
        std::vector<u8> px(W * H * 4);
        [other getBytes:px.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H)
            mipmapLevel:0];
        CHECK(px == init, "another qualifying light draw first: its target untouched");
        CHECK(mask_changed() > 0, "another qualifying light draw first: the known draw's mask "
                                  "gets the shadow (%u px)", mask_changed());
    }

    // Off again (F10): the mask stays the game's.
    // The default combine (set aside at the top for the cases above): the darker of the game's
    // value and the traced one. Replacing, lit pixels rise above the game's 30; with the
    // minimum none does, and the blocker's shadow still goes below it.
    {
        const auto below_above = [&] {
            std::vector<u8> px(W * H * 4);
            [mask getBytes:px.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H)
               mipmapLevel:0];
            std::pair<u32, u32> n{0, 0};
            for (u32 i = 0; i < W * H; ++i) {
                n.first += px[i * 4 + 2] < 30 ? 1 : 0;
                n.second += px[i * 4 + 2] > 30 ? 1 : 0;
            }
            return n;
        };
        reset_mask();
        frame(true);
        const auto replaced = below_above();
        rt.SetShadowMin(true);
        reset_mask();
        frame(true);
        const auto darker = below_above();
        CHECK(replaced.first > 0 && replaced.second > 0,
              "replace: %u pixels below the game's value, %u above (want both > 0)",
              replaced.first, replaced.second);
        CHECK(darker.first == replaced.first && darker.second == 0,
              "minimum: %u pixels below the game's value (want %u), %u above (want 0)",
              darker.first, replaced.first, darker.second);
        rt.SetShadowMin(false);
        reset_mask();
    }
    const u64 traced_on = rt.GetCounters().traces; // (each case above counts its own)
    RayTracing::ToggleShadows();
    reset_mask();
    frame(true);
    c = rt.GetCounters();
    CHECK(c.traces == traced_on && mask_changed() == 0,
          "off again: %llu traces in the frame, %u mask pixels",
          (unsigned long long)(c.traces - traced_on), mask_changed());

    // GPU cost for the overlay (build + trace, smoothed): measured once a timed frame resolved.
    for (int i = 0; i < 3; ++i) {
        frame(true);
    }
    CHECK(RayTracing::LastCostMs() > 0.0f, "cost %g ms, want a measurement",
          double(RayTracing::LastCostMs()));

    // Persistent scene: B, a character C and D (A's second occurrence, same place) drawn, then
    // off screen (only A drawn). B (static, near the camera) stays in the TLAS; C (a stale pose)
    // does not, nor D (an old occurrence of the drawn A).
    // A kept entry's shadow must reach a receiver (a drawn box, here A): the moon for these cases
    // sits so that B (x 3..4, y -1..0, z 8) shadows toward A (x, y -1..1, z 5).
    const std::vector<float> scene_saved = scene_params;
    {
        const float m[3] = {3.5f, -0.5f, 3.0f};
        const float len = std::sqrt(m[0] * m[0] + m[1] * m[1] + m[2] * m[2]);
        scene_params[80] = m[0] / len, scene_params[81] = m[1] / len, scene_params[82] = m[2] / len;
        PutCascade(scene_params.data(), {scene_params[80], scene_params[81], scene_params[82]},
                   {xs, ys, zs, zo});
    }
    RayTracing::SetShadows(true);
    for (int i = 0; i < 10; ++i) {
        frame(true, 0.0f, true, true, true); // builds C and D; every entry's bounds read back
    }
    c = rt.GetCounters();
    // (Cached: these four and the local-light case's skinned blocker, a character no longer
    // drawn: not kept.)
    CHECK(c.cached == 5 && c.instances == 4 && c.kept == 0,
          "all drawn: cached %u, instances %u, kept %u, want 5 4 0", c.cached, c.instances, c.kept);
    frame(false);
    c = rt.GetCounters();
    CHECK(c.instances == 2 && c.kept == 1 && c.kept_overlap == 1,
          "B off screen: instances %u, kept %u, overlap %u, want 2 1 1 (B kept; character C and "
          "duplicate D not)",
          c.instances, c.kept, c.kept_overlap);
    // The camera 500 units away: B is outside the keep radius (A stays: drawn).
    frame(false, -500.0f);
    c = rt.GetCounters();
    CHECK(c.instances == 1 && c.kept == 0, "far camera: instances %u, kept %u, want 1 0",
          c.instances, c.kept);
    frame(false);
    CHECK(rt.GetCounters().kept == 1, "back near: B kept again (%u)", rt.GetCounters().kept);
    // A loading screen (no G-buffer draws for more than 30 frames): an area change; after it
    // nothing undrawn is kept, and the old entries are still cached until they expire.
    const u64 changes = c.area_changes;
    for (int i = 0; i < 32; ++i) {
        frame(false, 0.0f, false, false);
    }
    frame(false);
    c = rt.GetCounters();
    CHECK(c.area_changes == changes + 1, "loading screen: %llu area changes, want %llu",
          (unsigned long long)c.area_changes, (unsigned long long)(changes + 1));
    CHECK(c.instances == 1 && c.kept == 0 && c.cached == 4,
          "after the area change: instances %u, kept %u, cached %u, want 1 0 4", c.instances,
          c.kept, c.cached);
    for (int i = 0; i < 125; ++i) {
        frame(false);
    }
    c = rt.GetCounters();
    CHECK(c.cached == 1, "old-area entries expire after 120 idle frames: cached %u, want 1",
          c.cached);
    CHECK(c.pool_cap > 0 && c.pool_cap <= (1536ull << 20), "pool cap %llu",
          (unsigned long long)c.pool_cap);
    // Radius 0 (BB_RT_KEEP_RADIUS=0): the persistent-scene block does no work at all.
    frame(true, 0.0f, true, true, true);
    frame(false);
    c = rt.GetCounters();
    CHECK(c.keep_candidates > 0 && c.kept == 1, "radius 200: %u candidates, %u kept",
          c.keep_candidates, c.kept);
    rt.SetKeepRadius(0.0f);
    frame(false);
    c = rt.GetCounters();
    CHECK(c.keep_candidates == 0 && c.keep_us == 0.0f && c.kept == 0 && c.kept_overlap == 0,
          "radius 0: %u candidates, %g us, kept %u, overlap %u, want none", c.keep_candidates,
          double(c.keep_us), c.kept, c.kept_overlap);
    // Eviction churn: with the pool far under its high-water mark, entries of this area that
    // were off screen for more than 120 frames stay cached (not rebuilt when the camera returns).
    frame(true, 0.0f, true, true, true);
    const u32 cached_all = rt.GetCounters().cached;
    for (int i = 0; i < 125; ++i) {
        frame(false);
    }
    c = rt.GetCounters();
    CHECK(cached_all == 4 && c.cached == cached_all,
          "idle 125 frames under the high-water mark: cached %u, want %u (4)", c.cached,
          cached_all);
    // B's shadow cannot reach a receiver (moon straight toward the camera: B's shadow falls
    // away from A, onto nothing drawn): not kept.
    scene_params = scene_saved;
    rt.SetKeepRadius(200.0f);
    for (int i = 0; i < 10; ++i) {
        frame(true, 0.0f, true, true, true); // every entry's bounds read back
    }
    frame(false);
    c = rt.GetCounters();
    CHECK(c.keep_candidates == 1 && c.kept == 0 && c.kept_overlap == 1,
          "B's shadow reaches no drawn box: %u candidates (D only), kept %u, overlap %u, "
          "want 1 0 1", c.keep_candidates, c.kept, c.kept_overlap);
    // A drawn entry without bounds yet (new this frame): the previous frame's receivers stand in
    // for its pixels, so the bound holds and B (whose shadow reaches no receiver) stays out:
    // the kept set does not swap on such frames.
    rt.OnFrameStart();
    {
        std::array<float, 12> view = identity, inv_view = identity;
        draw(a_shader, 1);
        draw(0xe0e, 1); // new: built this frame, its bounds read back later
        rt.OnLightDraw({
            .ps_hash = 0xd92266b9u,
            .buffers = buffers.data(),
            .num_buffers = u32(buffers.size()),
            .textures = textures,
            .num_textures = 2,
            .width = W,
            .height = H,
            .proj = {xs, ys, zs, zo},
            .view = view,
            .inv_view = inv_view,
            .jitter = {0.0f, 0.0f},
        });
        scheduler.Finish();
    }
    c = rt.GetCounters();
    CHECK(c.kept == 0, "a drawn entry without bounds: last frame's receivers, B not kept (%u)",
          c.kept);
    rt.SetKeepRadius(0.0f);

    // Alpha-tested draws (Task 7): A, the blocker, with a discarding pixel shader. Its shadow
    // then stays the game's (the mask keeps blue 30 behind it); opaque, the traced shadow
    // darkens those pixels.
    const auto shadowed = [&] {
        std::vector<u8> px(W * H * 4);
        [mask getBytes:px.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H)
           mipmapLevel:0];
        u32 n = 0;
        for (u32 i = 0; i < W * H; ++i) {
            n += px[i * 4 + 2] < 30 ? 1 : 0;
        }
        return n;
    };
    RayTracing::SetShadows(true);
    reset_mask();
    frame(false);
    const u32 opaque_dark = shadowed();
    alpha_a = true;
    // (The trace accumulates over frames: the opaque frames' shadow leaves the history's edge
    // pixels over some frames, as a caster's that vanished would.)
    for (int i = 0; i < 48; ++i) {
        frame(false);
    }
    reset_mask();
    frame(false);
    const u32 alpha_dark = shadowed(), alpha_written = mask_changed();
    alpha_a = false;
    CHECK(opaque_dark > 0 && alpha_dark == 0 && alpha_written > 0,
          "alpha-tested blocker: %u pixels darker than the game's (opaque: %u), %u written",
          alpha_dark, opaque_dark, alpha_written);
    // ... also in the frame its entry is first built (a new key, alpha-tested from its first draw).
    alpha_a = true;
    a_shader = 0xa11cf;
    const u64 builds_before = rt.GetCounters().builds;
    reset_mask();
    frame(false);
    const u32 fresh_dark = shadowed(), fresh_written = mask_changed();
    const u32 fresh_built = u32(rt.GetCounters().builds - builds_before);
    alpha_a = false;
    a_shader = 0xa11ce;
    CHECK(fresh_built > 0 && fresh_dark == 0 && fresh_written > 0,
          "new alpha-tested entry, first frame: %u pixels darker than the game's, %u written, "
          "%u built",
          fresh_dark, fresh_written, fresh_built);

    // Ruling P: frames after a late one skip new work (no builds, no refits), the cached scene
    // still traces. A threshold of 1 ns makes every frame late: skip, skip, then one worked.
    {
        rt.SetLateSkip(1e-6);
        a_shader = 0xa11d0; // a new key: a miss each frame until built
        const auto before = rt.GetCounters();
        frame(true);
        frame(true);
        const auto skipped = rt.GetCounters();
        frame(true);
        const auto worked = rt.GetCounters();
        a_shader = 0xa11ce;
        rt.SetLateSkip(0.0);
        CHECK(skipped.skipped_late - before.skipped_late == 2 &&
                  skipped.builds == before.builds && skipped.refits == before.refits,
              "late skip: %llu skipped, %llu builds, %llu refits (want 2, 0, 0)",
              (unsigned long long)(skipped.skipped_late - before.skipped_late),
              (unsigned long long)(skipped.builds - before.builds),
              (unsigned long long)(skipped.refits - before.refits));
        CHECK(skipped.traces - before.traces == 2, "late skip: the cached scene traced %llu of 2",
              (unsigned long long)(skipped.traces - before.traces));
        CHECK(worked.skipped_late == skipped.skipped_late && worked.builds > skipped.builds,
              "after 2 skipped frames one works: %llu built",
              (unsigned long long)(worked.builds - skipped.builds));
    }

    // A failure: off for the rest of the session, and turning it on is refused.
    RayTracing::SetShadows(true);
    const u64 traces_before = rt.GetCounters().traces;
    rt.Disable("test failure");
    CHECK(RayTracing::Unavailable() && !RayTracing::Active() && !rt.Enabled(),
          "Disable: unavailable");
    CHECK(!settings.rt_live && !RayTracing::ShadowsOn(), "Disable clears rt_live");
    CHECK(rt.GetCounters().cached == 0 && RayTracing::LastCostMs() == 0.0f,
          "Disable frees the scene (%u entries) and clears the cost", rt.GetCounters().cached);
    RayTracing::SetShadows(true);
    RayTracing::ToggleShadows();
    CHECK(!settings.rt_live, "unavailable: SetShadows/ToggleShadows refused");
    CHECK(!RayTracing::Capturing(), "unavailable: not capturing");
    {
        const auto row = BbSettings::RtRow(BbSettings::RtSupport(settings.rt_support.load()), true,
                                           RayTracing::Active(), RayTracing::Unavailable());
        CHECK(!row.usable && std::string(row.note) == "Unavailable this session (see log)",
              "overlay row after Disable: usable %d, note '%s'", int(row.usable), row.note);
    }
    frame(true);
    CHECK(rt.GetCounters().traces == traces_before, "unavailable: no trace");
    std::printf("rt-renderer-test: renderer cases done\n");
}
#endif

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
    d.pixelFormat = MTLPixelFormatRG16Float;
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> result = [dev newTextureWithDescriptor:d];
    std::vector<double> build_ms, trace_ms, soft_ms;
    Tlas tlas = MakeTlas(dev, accel, InstanceTransform(Identity3x4(), Identity3x4()));
    for (int run = 0; run < 7; ++run) {
        id<MTLCommandBuffer> b = [queue commandBuffer];
        id<MTLAccelerationStructureCommandEncoder> a = [b accelerationStructureCommandEncoder];
        [a buildAccelerationStructure:accel descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
        [a endEncoding];
        a = [b accelerationStructureCommandEncoder];
        [a buildAccelerationStructure:tlas.as descriptor:tlas.desc scratchBuffer:tlas.scratch
                  scratchBufferOffset:0];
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
        [t useResource:accel usage:MTLResourceUsageRead];
        [t setAccelerationStructure:tlas.as atBufferIndex:1];
        [t setTexture:depth atIndex:0];
        [t setTexture:result atIndex:1];
        [t dispatchThreads:MTLSizeMake(BW, BH, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [c commit];
        [c waitUntilCompleted];
        // The moon shadow: 2 rays over a 1.5 degree disc.
        id<MTLCommandBuffer> d = [queue commandBuffer];
        tp.mode = 3;
        tp.rays = 2;
        tp.cone = std::tan(0.75f * 3.14159265f / 180.0f);
        tp.frame = u32(run);
        t = [d computeCommandEncoder];
        [t setComputePipelineState:trace];
        [t setBytes:&tp length:sizeof(tp) atIndex:0];
        [t useResource:accel usage:MTLResourceUsageRead];
        [t setAccelerationStructure:tlas.as atBufferIndex:1];
        [t setTexture:depth atIndex:0];
        [t setTexture:result atIndex:1];
        [t dispatchThreads:MTLSizeMake(BW, BH, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [t endEncoding];
        [d commit];
        [d waitUntilCompleted];
        build_ms.push_back((b.GPUEndTime - b.GPUStartTime) * 1e3);
        trace_ms.push_back((c.GPUEndTime - c.GPUStartTime) * 1e3);
        soft_ms.push_back((d.GPUEndTime - d.GPUStartTime) * 1e3);
    }
    // Refit cost (skinned draws): a refittable BLAS over the same triangles.
    desc.usage = MTLAccelerationStructureUsagePreferFastBuild | MTLAccelerationStructureUsageRefit;
    const MTLAccelerationStructureSizes rs = [dev accelerationStructureSizesWithDescriptor:desc];
    id<MTLAccelerationStructure> refittable =
        [dev newAccelerationStructureWithSize:rs.accelerationStructureSize];
    id<MTLBuffer> rscratch = [dev newBufferWithLength:std::max(rs.buildScratchBufferSize,
                                                               rs.refitScratchBufferSize)
                                              options:MTLResourceStorageModePrivate];
    std::vector<double> refit_ms;
    for (int run = 0; run < 8; ++run) {
        id<MTLCommandBuffer> b = [queue commandBuffer];
        id<MTLAccelerationStructureCommandEncoder> a = [b accelerationStructureCommandEncoder];
        if (run == 0) {
            [a buildAccelerationStructure:refittable descriptor:desc scratchBuffer:rscratch
                      scratchBufferOffset:0];
        } else {
            [a refitAccelerationStructure:refittable descriptor:desc destination:nil
                            scratchBuffer:rscratch scratchBufferOffset:0];
        }
        [a endEncoding];
        [b commit];
        [b waitUntilCompleted];
        if (run > 0) {
            refit_ms.push_back((b.GPUEndTime - b.GPUStartTime) * 1e3);
        }
    }
    std::sort(refit_ms.begin(), refit_ms.end());
    std::sort(build_ms.begin(), build_ms.end());
    std::sort(trace_ms.begin(), trace_ms.end());
    std::sort(soft_ms.begin(), soft_ms.end());
    std::printf("rt-metal-test bench: %u random triangles: build %.2f ms (AS %.0f MB, scratch %.0f "
                "MB), refit %.2f ms; through a 1-instance TLAS at 2560x1440: hard shadow %.2f ms, "
                "moon shadow (2 rays, 1.5 deg) %.2f ms (medians)\n",
                tris, build_ms[3], sizes.accelerationStructureSize / 1048576.0,
                sizes.buildScratchBufferSize / 1048576.0, refit_ms[3], trace_ms[3], soft_ms[3]);
}

int main(int argc, char** argv) {
    const bool bench = argc > 1 && std::strcmp(argv[1], "--bench") == 0;
    TestQuality();
    TestMoonFromScene();
    TestAlphaTestedCaster();
    TestCachePolicy();
    TestLateSkip();
    TestFade();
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
                                    sync = pso("rt_sync");
        if (!gather || !trace || !sync) {
            return 1;
        }
        TestInstanceTransform();
        TestAccumulate(dev, [dev newCommandQueue], lib);
        TestAmbientOcclusion(dev, [dev newCommandQueue], trace, lib);
        TestLocalLights(dev, [dev newCommandQueue], lib);
        TestBounce(dev, [dev newCommandQueue], lib);
        TestShadowLength(dev, [dev newCommandQueue], trace);
        // The composite of view 2 (multiply), as the renderer's pipeline for an RGBA8 target.
        MTLRenderPipelineDescriptor* rpd = [MTLRenderPipelineDescriptor new];
        rpd.vertexFunction = [lib newFunctionWithName:@"rt_fs_vertex"];
        rpd.fragmentFunction = [lib newFunctionWithName:@"rt_composite"];
        rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        rpd.colorAttachments[0].blendingEnabled = YES;
        rpd.colorAttachments[0].writeMask =
            MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
        rpd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorZero;
        rpd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorSourceColor;
        rpd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
        rpd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
        id<MTLRenderPipelineState> composite = [dev newRenderPipelineStateWithDescriptor:rpd
                                                                                   error:&error];
        CHECK(composite != nil, "composite pipeline: %s",
              error ? error.localizedDescription.UTF8String : "");
        if (!composite) {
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
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        // Per-draw world-space bounds (6 ordered uints per draw: min xyz, max xyz).
        id<MTLBuffer> bounds = [dev newBufferWithLength:2 * sizeof(RtBounds)
                                                options:MTLResourceStorageModeShared];
        // The gather into the soup, moved by `to_world` (view -> the structures' space).
        const auto do_gather = [&](const std::array<float, 12>& to_world, u32 n_draws = 2,
                                   u32 n_tris = triangles) {
            for (u32 d = 0; d < 2; ++d) {
                static_cast<RtBounds*>(bounds.contents)[d] = RtBounds::Empty();
            }
            GatherParams gp{pos_buf.gpuAddress, n_draws, n_tris, xs, ys, 1.0f, 0};
            gp.to_world = to_world;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> g = [cb computeCommandEncoder];
            [g useResource:pos_buf usage:MTLResourceUsageRead];
            [g useResource:idx_buf usage:MTLResourceUsageRead];
            [g setComputePipelineState:gather];
            [g setBytes:&gp length:sizeof(gp) atIndex:0];
            [g setBuffer:rec_buf offset:0 atIndex:1];
            [g setBuffer:soup offset:0 atIndex:2];
            [g setBuffer:bounds offset:0 atIndex:3];
            [g dispatchThreads:MTLSizeMake(n_tris, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [g endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
        };
        // One draw only: every lane of the SIMD group gathers it (the reduced path).
        do_gather(Identity3x4(), 1, 3);
        {
            const auto* b = static_cast<const RtBounds*>(bounds.contents);
            const auto lo = b[0].Min(), hi = b[0].Max();
            CHECK(b[0].Valid() && lo[0] == -1.0f && hi[0] == 1.0f && lo[1] == -1.0f &&
                      hi[1] == 1.0f && lo[2] == 5.0f && hi[2] == 5.0f && !b[1].Valid(),
                  "one draw: bounds %g..%g %g..%g %g..%g, draw 1 untouched", lo[0], hi[0], lo[1],
                  hi[1], lo[2], hi[2]);
        }
        do_gather(Identity3x4());
        // The bounds of each draw's valid triangles (the restart triangle adds nothing).
        {
            const auto* b = static_cast<const RtBounds*>(bounds.contents);
            const std::array<std::array<float, 6>, 2> want{
                {{-1, -1, 5, 1, 1, 5}, {5, -0.5f, 20, 6, 0.5f, 30}}};
            for (u32 d = 0; d < 2; ++d) {
                CHECK(b[d].Valid(), "draw %u bounds valid", d);
                const auto lo = b[d].Min(), hi = b[d].Max();
                for (u32 c = 0; c < 3; ++c) {
                    CHECK(std::fabs(lo[c] - want[d][c]) < 1e-5f &&
                              std::fabs(hi[c] - want[d][3 + c]) < 1e-5f,
                          "draw %u bounds axis %u: %g..%g, want %g..%g", d, c, lo[c], hi[c],
                          want[d][c], want[d][3 + c]);
                }
            }
            const auto centre = b[1].Centre();
            CHECK(std::fabs(centre[0] - 5.5f) < 1e-5f && std::fabs(centre[2] - 25.0f) < 1e-5f,
                  "draw 1 centre %g %g %g", centre[0], centre[1], centre[2]);
            CHECK(!RtBounds::Empty().Valid(), "empty bounds are not valid");
        }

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
        id<MTLTexture> result = Texture(dev, MTLPixelFormatRG16Float,
                                        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        // The live scene colour: RGBA8, ShaderRead | RenderTarget (not shader-writable).
        id<MTLTexture> color = Texture(dev, MTLPixelFormatRGBA8Unorm,
                                       MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
        std::vector<u8> white(W * H * 4, 255);
        [color replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:white.data()
                 bytesPerRow:W * 4];

        // The moon shadow mask pass (RGBA8 mask, blue only, replace by the blend colour).
        MTLRenderPipelineDescriptor* mpd = [MTLRenderPipelineDescriptor new];
        mpd.vertexFunction = [lib newFunctionWithName:@"rt_fs_vertex"];
        mpd.fragmentFunction = [lib newFunctionWithName:@"rt_mask"];
        mpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        mpd.colorAttachments[0].blendingEnabled = YES;
        mpd.colorAttachments[0].writeMask = MTLColorWriteMaskBlue;
        // Replace by the fragment's alpha (strength x the traced share: an alpha-tested occluder
        // defers the pixel to the game's own cascade value).
        mpd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        mpd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        mpd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
        mpd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
        id<MTLRenderPipelineState> mask_pso = [dev newRenderPipelineStateWithDescriptor:mpd
                                                                                  error:&error];
        CHECK(mask_pso != nil, "mask pipeline: %s",
              error ? error.localizedDescription.UTF8String : "");
        if (!mask_pso) {
            return 1;
        }
        id<MTLTexture> mask = Texture(dev, MTLPixelFormatRGBA8Unorm,
                                      MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
        std::vector<u8> mask_init(W * H * 4);
        for (u32 i = 0; i < W * H; ++i) {
            mask_init[i * 4 + 0] = 10, mask_init[i * 4 + 1] = 20, mask_init[i * 4 + 2] = 30,
                         mask_init[i * 4 + 3] = 40;
        }
        [mask replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:mask_init.data()
                bytesPerRow:W * 4];

        const auto run = [&](u32 mode, bool do_blend,
                             std::array<float, 12> view_now = Identity3x4(), float cone = 0.0f,
                             u32 rays = 1, std::array<float, 12> to_world = Identity3x4(),
                             u32 inst_mask = 0xff) {
            Tlas tlas = MakeTlas(dev, accel, InstanceTransform(view_now, Identity3x4()), inst_mask);
            TraceParams tp{};
            tp.strength = 1.0f;
            tp.cone = cone;
            tp.rays = rays;
            tp.frame = 3;
            tp.depth_tol = 0.02f;
            tp.mask_size = {float(W), float(H)};
            tp.proj = {xs, ys, zs, zo};
            tp.light = {0.0f, 0.0f, -1.0f, 500.0f}; // toward the camera
            tp.size = {float(W), float(H)};
            tp.jitter = {0.0f, 0.0f};
            tp.trace_size = {W, H};
            tp.mode = mode;
            tp.scale = 1;
            tp.range = 50.0f;
            tp.bias = 0.02f;
            tp.to_world = to_world;
            id<MTLCommandBuffer> c = [queue commandBuffer];
            id<MTLAccelerationStructureCommandEncoder> a = [c accelerationStructureCommandEncoder];
            [a buildAccelerationStructure:accel descriptor:desc scratchBuffer:scratch
                      scratchBufferOffset:0];
            [a endEncoding];
            a = [c accelerationStructureCommandEncoder];
            [a buildAccelerationStructure:tlas.as descriptor:tlas.desc scratchBuffer:tlas.scratch
                      scratchBufferOffset:0];
            [a endEncoding];
            id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
            [t useResource:accel usage:MTLResourceUsageRead];
            [t setComputePipelineState:trace];
            [t setBytes:&tp length:sizeof(tp) atIndex:0];
            [t setAccelerationStructure:tlas.as atBufferIndex:1];
            [t setTexture:depth atIndex:0];
            [t setTexture:result atIndex:1];
            [t dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [t endEncoding];
            if (do_blend) {
                MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = color;
                rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                if (mode == 3) {
                    rp.colorAttachments[0].texture = mask;
                }
                id<MTLRenderCommandEncoder> r = [c renderCommandEncoderWithDescriptor:rp];
                [r setRenderPipelineState:mode == 3 ? mask_pso : composite];
                [r setViewport:MTLViewport{0, 0, double(W), double(H), 0, 1}];
                [r setBlendColorRed:1 green:1 blue:1 alpha:1];
                [r setFragmentBytes:&tp length:sizeof(tp) atIndex:0];
                [r setFragmentTexture:result atIndex:0];
                [r setFragmentTexture:depth atIndex:1];
                [r setFragmentTexture:result atIndex:2];
                [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [r endEncoding];
            }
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
        u8 px[4];
        [color getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(32, 32, 1, 1) mipmapLevel:0];
        CHECK(std::abs(int(px[0]) - 89) <= 1 && px[3] == 255, "composite centre %u alpha %u, want 89 255",
              px[0], px[3]);
        [color getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(2, 2, 1, 1) mipmapLevel:0];
        CHECK(px[0] == 255, "composite corner %u, want 255", px[0]);

        // World space (the renderer's default): the soup gathered through a camera-to-world
        // transform, identity instances, rays moved by the same transform: the same shadow.
        {
            const auto to_world = Rigid({0.6f, 0.8f, 0.0f}, 0.7f, {12.0f, -4.0f, 250.0f});
            do_gather(to_world);
            const float* ws = static_cast<const float*>(soup.contents);
            const auto moved = Apply(to_world, {quad[0][0], quad[0][1], quad[0][2]});
            CHECK(std::fabs(ws[0] - moved[0]) < 1e-3f && std::fabs(ws[1] - moved[1]) < 1e-3f &&
                      std::fabs(ws[2] - moved[2]) < 1e-3f,
                  "world gather %g %g %g, want %g %g %g", ws[0], ws[1], ws[2], moved[0], moved[1],
                  moved[2]);
            run(2, false, Identity3x4(), 0.0f, 1, to_world);
            CHECK(ResultAt(result, 32, 32) == 0.0f, "world mode 2 centre %g, want shadowed",
                  ResultAt(result, 32, 32));
            CHECK(ResultAt(result, 2, 2) == 1.0f, "world mode 2 corner %g, want lit",
                  ResultAt(result, 2, 2));
            run(1, false, Identity3x4(), 0.0f, 1, to_world);
            const float wc = ResultAt(result, 32, 32);
            CHECK(std::fabs(wc - std::exp(-5.0f / 50.0f)) < 0.01f, "world mode 1 centre %g", wc);
            do_gather(Identity3x4());
        }

        // Mode 3 (moon shadow): with no disc it is the hard shadow; with a wide disc and 8 rays
        // the shadow's edge gets a penumbra (values between 0 and 1), the centre stays dark and
        // the corner lit. The mask pass writes blue only.
        run(3, false, Identity3x4(), 0.0f, 4);
        CHECK(ResultAt(result, 32, 32) == 0.0f && ResultAt(result, 2, 2) == 1.0f,
              "mode 3 without disc: centre %g corner %g", ResultAt(result, 32, 32),
              ResultAt(result, 2, 2));
        run(3, true, Identity3x4(), std::tan(4.0f * 3.14159265f / 180.0f), 8);
        CHECK(ResultAt(result, 32, 32) == 0.0f, "mode 3 centre %g, want shadowed",
              ResultAt(result, 32, 32));
        CHECK(ResultAt(result, 2, 2) == 1.0f, "mode 3 corner %g, want lit", ResultAt(result, 2, 2));
        u32 partial = 0;
        for (u32 x = 0; x < W; ++x) {
            const float v = ResultAt(result, x, 32);
            partial += v > 0.0f && v < 1.0f ? 1 : 0;
        }
        CHECK(partial >= 2, "mode 3: %u penumbra pixels on the centre row, want some", partial);
        [mask getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(32, 32, 1, 1) mipmapLevel:0];
        CHECK(px[0] == 10 && px[1] == 20 && px[2] == 0 && px[3] == 40,
              "mask centre %u %u %u %u, want 10 20 0 40", px[0], px[1], px[2], px[3]);
        [mask getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(2, 2, 1, 1) mipmapLevel:0];
        CHECK(px[0] == 10 && px[2] == 255 && px[3] == 40, "mask corner %u %u %u %u, want 10 20 255 40",
              px[0], px[1], px[2], px[3]);

        // Alpha-tested foliage (Task 7): the quad as an alpha-tested draw's instance (RtMaskAlpha)
        // whose texture is transparent on its left half. The tracer does not test alpha: such an
        // occluder defers the pixel to the game's own cascade shadow, which the game rendered
        // with the alpha test (here: shadow only behind the right half). So the shadow comes only
        // from the right half; the same quad opaque (RtMaskOpaque) shadows both halves.
        {
            std::vector<u8> game(W * H * 4);
            for (u32 y = 0; y < H; ++y) {
                for (u32 x = 0; x < W; ++x) {
                    u8* q = &game[(y * W + x) * 4];
                    q[0] = 10, q[1] = 20, q[3] = 40;
                    // The game's shadow of the opaque right half: x in [0, 1] on the plane.
                    q[2] = (x >= 32 && x < 38 && y >= 28 && y < 36) ? 0 : 255;
                }
            }
            const auto reset_game = [&] {
                [mask replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0
                          withBytes:game.data() bytesPerRow:W * 4];
            };
            const auto blue = [&](u32 x, u32 y) {
                u8 b[4];
                [mask getBytes:b bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(x, y, 1, 1)
                   mipmapLevel:0];
                return int(b[2]);
            };
            reset_game();
            run(3, true, Identity3x4(), 0.0f, 4, Identity3x4(), Vulkan::RtShaders::RtMaskAlpha);
            CHECK(ResultAt(result, 29, 32) == 0.0f && ResultAt(result, 29, 32, 1) == 1.0f &&
                      ResultAt(result, 2, 2) == 1.0f && ResultAt(result, 2, 2, 1) == 0.0f,
                  "alpha-tested: behind the quad lit %g deferred %g, corner lit %g deferred %g",
                  ResultAt(result, 29, 32), ResultAt(result, 29, 32, 1), ResultAt(result, 2, 2),
                  ResultAt(result, 2, 2, 1));
            CHECK(blue(29, 32) == 255 && blue(34, 32) == 0 && blue(2, 2) == 255,
                  "alpha-tested quad: left half %d (want lit 255), right half %d (want 0), corner "
                  "%d",
                  blue(29, 32), blue(34, 32), blue(2, 2));
            reset_game();
            run(3, true, Identity3x4(), 0.0f, 4, Identity3x4(), Vulkan::RtShaders::RtMaskOpaque);
            CHECK(blue(29, 32) == 0 && blue(34, 32) == 0 && blue(2, 2) == 255,
                  "opaque quad: left %d right %d (want 0 0), corner %d", blue(29, 32),
                  blue(34, 32), blue(2, 2));
            [mask replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0
                      withBytes:mask_init.data() bytesPerRow:W * 4];
        }

        // A cached BLAS seen from a camera 5 units further back: the TLAS instance moves it.
        run(1, false, {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 5});
        const float moved = ResultAt(result, 32, 32);
        CHECK(std::fabs(moved - std::exp(-10.0f / 50.0f)) < 0.01f, "instance-moved centre %g, want %g",
              moved, std::exp(-10.0f / 50.0f));
        // Refit in place (skinned draws): a refittable BLAS, the soup's quad moved to z = 8.
        {
            desc.usage = MTLAccelerationStructureUsagePreferFastBuild |
                         MTLAccelerationStructureUsageRefit;
            const MTLAccelerationStructureSizes rs = [dev accelerationStructureSizesWithDescriptor:desc];
            id<MTLAccelerationStructure> refittable =
                [dev newAccelerationStructureWithSize:rs.accelerationStructureSize];
            id<MTLBuffer> rscratch =
                [dev newBufferWithLength:std::max<u64>(std::max<u64>(rs.buildScratchBufferSize,
                                                                     rs.refitScratchBufferSize), 16)
                                 options:MTLResourceStorageModePrivate];
            id<MTLCommandBuffer> c = [queue commandBuffer];
            id<MTLAccelerationStructureCommandEncoder> a = [c accelerationStructureCommandEncoder];
            [a buildAccelerationStructure:refittable descriptor:desc scratchBuffer:rscratch
                      scratchBufferOffset:0];
            [a endEncoding];
            [c commit];
            [c waitUntilCompleted];
            float* v = static_cast<float*>(soup.contents);
            for (u32 t = 0; t < 2; ++t) {
                for (u32 k = 0; k < 3; ++k) {
                    v[t * 9 + k * 3 + 2] = 8.0f;
                }
            }
            c = [queue commandBuffer];
            a = [c accelerationStructureCommandEncoder];
            [a refitAccelerationStructure:refittable descriptor:desc destination:nil
                            scratchBuffer:rscratch scratchBufferOffset:0];
            [a endEncoding];
            [c commit];
            [c waitUntilCompleted];
            CHECK(c.status == MTLCommandBufferStatusCompleted, "refit status %ld", (long)c.status);
            // The refit result, traced through a TLAS.
            Tlas tlas = MakeTlas(dev, refittable, InstanceTransform(Identity3x4(), Identity3x4()));
            TraceParams tp{};
            tp.proj = {xs, ys, zs, zo};
            tp.light = {0.0f, 0.0f, -1.0f, 500.0f};
            tp.size = {float(W), float(H)};
            tp.trace_size = {W, H};
            tp.mode = 1;
            tp.scale = 1;
            tp.range = 50.0f;
            c = [queue commandBuffer];
            a = [c accelerationStructureCommandEncoder];
            [a buildAccelerationStructure:tlas.as descriptor:tlas.desc scratchBuffer:tlas.scratch
                      scratchBufferOffset:0];
            [a endEncoding];
            id<MTLComputeCommandEncoder> t = [c computeCommandEncoder];
            [t useResource:refittable usage:MTLResourceUsageRead];
            [t setComputePipelineState:trace];
            [t setBytes:&tp length:sizeof(tp) atIndex:0];
            [t setAccelerationStructure:tlas.as atBufferIndex:1];
            [t setTexture:depth atIndex:0];
            [t setTexture:result atIndex:1];
            [t dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [t endEncoding];
            [c commit];
            [c waitUntilCompleted];
            const float refit_centre = ResultAt(result, 32, 32);
            CHECK(std::fabs(refit_centre - std::exp(-8.0f / 50.0f)) < 0.01f,
                  "refit centre %g, want %g", refit_centre, std::exp(-8.0f / 50.0f));
            desc.usage = MTLAccelerationStructureUsagePreferFastBuild;
        }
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
#ifdef BB_RT_RENDERER_TEST
        TestRenderer();
#endif
    }
    if (failures) {
        std::printf("rt-metal-test: %d failures\n", failures);
        return 1;
    }
    std::printf("rt-metal-test: OK\n");
    return 0;
}
