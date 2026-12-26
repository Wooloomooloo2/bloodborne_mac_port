// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport SPIKE: hardware ray tracing in the native Metal renderer (mtl_ray_tracing.h,
// docs/spikes/RT_METAL_SPIKE.md). The gather maths (binary search of the draw by first triangle,
// index -> position slot, clip -> view as (x / xs, y / ys, w), NaN for rejected triangles) is
// adapted from Joao vitor alves' Vulkan path tracer for the Windows port (GPL-2.0,
// github.com/Joaovitor404silva/bloodborne-pc-path-tracing: rt/rt_geometry.h GatherTriangle,
// host_shaders/rt_gather.comp).

#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unordered_set>
#include <vector>

#include "shader_recompiler/runtime_info.h"
#include "video_core/renderer_metal/mtl_counters.h"
#include "video_core/renderer_metal/mtl_device.h"
#include "video_core/renderer_metal/mtl_device_impl.h"
#include "video_core/renderer_metal/mtl_encoder.h"
#include "video_core/renderer_metal/mtl_ray_tracing.h"
#include "video_core/renderer_metal/mtl_ray_tracing_shaders.h"
#include "video_core/renderer_vulkan/vk_scheduler.h"

namespace Vulkan {

using namespace RtSpike;

namespace {

std::atomic<bool> g_active{false};
std::atomic<RayTracing*> g_instance{nullptr};

const char* Env(const char* name) {
    const char* value = std::getenv(name);
    return value && value[0] ? value : nullptr;
}
bool Requested() {
    const char* value = Env("BB_RT");
    return value && value[0] == '1';
}
u32 EnvU32(const char* name, u32 fallback) {
    const char* value = Env(name);
    return value ? u32(std::strtoul(value, nullptr, 0)) : fallback;
}
float EnvFloat(const char* name, float fallback) {
    const char* value = Env(name);
    return value ? std::strtof(value, nullptr) : fallback;
}
bool EnvVec3(const char* name, std::array<float, 3>& out) {
    const char* value = Env(name);
    float x, y, z;
    if (!value || std::sscanf(value, "%f,%f,%f", &x, &y, &z) != 3) {
        return false;
    }
    out = {x, y, z};
    return true;
}
std::array<float, 3> Normalize(std::array<float, 3> v) {
    const float len = std::sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (!(len > 0.0f)) {
        return {0.0f, 1.0f, 0.0f};
    }
    return {v[0] / len, v[1] / len, v[2] / len};
}



bool BlendableFormat(MTLPixelFormat format) {
    switch (format) {
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRGBA32Float:
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatRG11B10Float:
        return true;
    default:
        return false;
    }
}

} // namespace

struct RayTracing::Impl {
    static constexpr u32 DrawSlots = 8;
    static constexpr u32 MaxDraws = 32768;
    static constexpr u32 TimingSlots = 40;
    static constexpr u32 SamplesPerFrame = 6; // gather, build, trace: start and end

    id<MTLDevice> dev;
    id<MTLComputePipelineState> sync_pso, gather_pso, trace_pso, blend_pso;
    id<MTLBuffer> dummy, soup, scratch, records;
    id<MTLAccelerationStructure> accel;
    id<MTLFence> fence;
    id<MTLTexture> result;
    u32 result_width = 0, result_height = 0;
    RtDraw* records_mapped = nullptr;

    // Settings.
    u32 capacity = 0, mode = 2, scale = 1;
    float range = 50.0f, bias = 0.02f, max_dist = 500.0f, flip_y = 1.0f;
    std::array<float, 3> light{};
    bool light_world = false;

    // This frame.
    u64 frame = 0;
    u32 slot = 0, draws = 0, tris = 0;
    u32 skipped_topology = 0, skipped_nopos = 0, dropped = 0;
    bool traced = false;
    std::array<u64, DrawSlots> slot_ticks{};
    std::array<std::vector<void*>, DrawSlots> slot_handles;
    std::unordered_set<void*> handle_set;

    // Timing: per traced frame six timestamps; the completion handler marks the slot done.
    std::unique_ptr<Metal::TimestampBuffer> timestamps;
    struct TimingSlot {
        std::atomic<u64> done{0}; ///< frame + 1 once its command buffer completed
        u64 frame = 0;
        bool pending = false, traced = false, timed = false;
        u32 tris = 0, draws = 0, skipped = 0, dropped = 0, topology = 0, nopos = 0;
    };
    std::array<TimingSlot, TimingSlots> timing;
    u32 timing_next = 0;

    // Accumulated since the last log line.
    u64 acc_frames = 0, acc_timed = 0, acc_traced = 0, acc_untimed = 0;
    double acc_gather = 0, acc_build = 0, acc_trace = 0; // GPU ticks
    double acc_tris = 0, acc_draws = 0, acc_skipped = 0, acc_dropped = 0, acc_topology = 0,
           acc_nopos = 0;
    u64 empty_frames = 0, skipped_frames = 0;
    std::chrono::steady_clock::time_point last_log{};
    u64 corr_cpu = 0, corr_gpu = 0;
    bool blend_warned = false;
};

bool RayTracing::Active() noexcept {
    return g_active.load(std::memory_order_relaxed);
}

RayTracing* RayTracing::Instance() noexcept {
    return g_active.load(std::memory_order_relaxed) ? g_instance.load(std::memory_order_relaxed)
                                                    : nullptr;
}

u32 RayTracing::PositionsPerFrame(u32 normal) {
    return Active() ? std::max(normal, EnvU32("BB_RT_POSITIONS", 8u << 20)) : normal;
}

u32 RayTracing::ParamsPerFrame(u32 normal) {
    return Active() ? std::max(normal, 32768u) : normal;
}

RayTracing::RayTracing(Metal::Device& device_, Scheduler& scheduler_)
    : device{device_}, scheduler{scheduler_} {
    if (!Requested()) {
        return;
    }
    impl = std::make_unique<Impl>();
    Impl& s = *impl;
    s.dev = device.GetImpl().device;
    if (![s.dev supportsRaytracing]) {
        std::printf("Ray tracing: off (%s has no Metal ray tracing)\n", device.Name().c_str());
        impl.reset();
        return;
    }
    const bool apple9 = [s.dev supportsFamily:MTLGPUFamilyApple9];
    const bool force = Env("BB_RT_FORCE") && Env("BB_RT_FORCE")[0] == '1';
    if (!apple9 && !force) {
        std::printf("Ray tracing: off (%s is not an Apple9 GPU: hardware ray tracing needs M3 or "
                    "newer; BB_RT_FORCE=1 runs it anyway)\n",
                    device.Name().c_str());
        impl.reset();
        return;
    }

    s.capacity = std::clamp(EnvU32("BB_RT_TRIANGLES", 4u << 20), 1024u, 64u << 20);
    s.mode = std::min(EnvU32("BB_RT_DEBUG", 2), 2u);
    s.scale = std::clamp(EnvU32("BB_RT_SCALE", 1), 1u, 4u);
    s.range = std::max(EnvFloat("BB_RT_RANGE", 50.0f), 1e-3f);
    s.bias = EnvFloat("BB_RT_BIAS", 0.02f);
    s.max_dist = std::max(EnvFloat("BB_RT_SHADOW_MAX", 500.0f), 1e-3f);
    s.flip_y = Env("BB_RT_FLIP_Y") && Env("BB_RT_FLIP_Y")[0] == '1' ? -1.0f : 1.0f;
    std::array<float, 3> dir{0.25f, 0.9f, 0.35f}; // view space: above, a little right and ahead
    if (EnvVec3("BB_RT_LIGHT_WORLD", dir)) {
        s.light_world = true;
    } else {
        EnvVec3("BB_RT_LIGHT_DIR", dir);
    }
    s.light = Normalize(dir);

    @autoreleasepool {
        MTLCompileOptions* options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_1;
        options.mathMode = MTLMathModeSafe; // NaN/finite tests must not be folded
        NSError* error = nil;
        id<MTLLibrary> library = [s.dev newLibraryWithSource:@(kSource) options:options
                                                       error:&error];
        if (!library) {
            std::printf("Ray tracing: off (kernels do not compile: %s)\n",
                        error ? error.localizedDescription.UTF8String : "?");
            impl.reset();
            return;
        }
        const auto pso = [&](const char* name) -> id<MTLComputePipelineState> {
            id<MTLFunction> function = [library newFunctionWithName:@(name)];
            NSError* e = nil;
            id<MTLComputePipelineState> state =
                function ? [s.dev newComputePipelineStateWithFunction:function error:&e] : nil;
            if (!state) {
                std::printf("Ray tracing: kernel %s: %s\n", name,
                            e ? e.localizedDescription.UTF8String : "missing");
            }
            return state;
        };
        s.sync_pso = pso("rt_sync");
        s.gather_pso = pso("rt_gather");
        s.trace_pso = pso("rt_trace");
        s.blend_pso = pso("rt_blend");
        if (!s.sync_pso || !s.gather_pso || !s.trace_pso || !s.blend_pso) {
            std::printf("Ray tracing: off (pipeline creation failed)\n");
            impl.reset();
            return;
        }

        const MTLResourceOptions private_tracked =
            MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked;
        s.dummy = [s.dev newBufferWithLength:16 options:private_tracked];
        s.soup = [s.dev newBufferWithLength:u64(s.capacity) * 36 options:private_tracked];
        s.records = [s.dev newBufferWithLength:u64(Impl::DrawSlots) * Impl::MaxDraws * sizeof(RtDraw)
                                       options:MTLResourceStorageModeShared |
                                               MTLResourceCPUCacheModeWriteCombined |
                                               MTLResourceHazardTrackingModeTracked];
        s.fence = [s.dev newFence];
        if (!s.dummy || !s.soup || !s.records || !s.fence) {
            std::printf("Ray tracing: off (buffer creation failed)\n");
            impl.reset();
            return;
        }
        s.soup.label = @"RtSoup";
        s.records.label = @"RtDraws";
        s.records_mapped = static_cast<RtDraw*>(s.records.contents);

        // Sized once for the capacity; each frame builds over its own triangle count.
        MTLAccelerationStructureTriangleGeometryDescriptor* geometry =
            [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
        geometry.vertexBuffer = s.soup;
        geometry.vertexStride = 12;
        geometry.vertexFormat = MTLAttributeFormatFloat3;
        geometry.triangleCount = s.capacity;
        geometry.opaque = YES;
        MTLPrimitiveAccelerationStructureDescriptor* desc =
            [MTLPrimitiveAccelerationStructureDescriptor descriptor];
        desc.geometryDescriptors = @[ geometry ];
        desc.usage = MTLAccelerationStructureUsagePreferFastBuild;
        const MTLAccelerationStructureSizes sizes =
            [s.dev accelerationStructureSizesWithDescriptor:desc];
        s.accel = [s.dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
        s.scratch = [s.dev newBufferWithLength:std::max<u64>(sizes.buildScratchBufferSize, 16)
                                       options:private_tracked];
        if (!s.accel || !s.scratch) {
            std::printf("Ray tracing: off (acceleration structure of %.0f MB not created)\n",
                        sizes.accelerationStructureSize / 1048576.0);
            impl.reset();
            return;
        }
        s.accel.label = @"RtFrameAS";
        s.scratch.label = @"RtScratch";

        s.timestamps = std::make_unique<Metal::TimestampBuffer>(
            device, std::max<u32>(256, Impl::TimingSlots * Impl::SamplesPerFrame));
        if (!s.timestamps->Valid() ||
            s.timestamps->Count() < Impl::TimingSlots * Impl::SamplesPerFrame) {
            std::printf("Ray tracing: GPU timestamps unavailable, no timings\n");
            s.timestamps.reset();
        }
        Metal::TimestampBuffer::Correlate(device, s.corr_cpu, s.corr_gpu);
        s.last_log = std::chrono::steady_clock::now();

        std::printf("Ray tracing: on (%s%s; debug view %u, scale 1/%u, %u triangles: soup %.0f MB, "
                    "acceleration structure %.0f MB, scratch %.0f MB; light %s %.3f,%.3f,%.3f, "
                    "shadow ray %.0f, bias %.3f, range %.1f%s)\n",
                    device.Name().c_str(), apple9 ? "" : ", forced without Apple9", s.mode, s.scale,
                    s.capacity, s.capacity * 36.0 / 1048576.0,
                    sizes.accelerationStructureSize / 1048576.0,
                    sizes.buildScratchBufferSize / 1048576.0, s.light_world ? "world" : "view",
                    s.light[0], s.light[1], s.light[2], s.max_dist, s.bias, s.range,
                    s.flip_y < 0 ? ", y flipped" : "");
    }
    enabled = true;
    g_instance.store(this);
    g_active.store(true);
}

RayTracing::~RayTracing() {
    if (g_instance.load() == this) {
        g_active.store(false);
        g_instance.store(nullptr);
    }
    if (impl) {
        scheduler.Finish(); // completion handlers and recorded commands use impl
    }
}

void RayTracing::Disable(const char* reason) {
    if (!enabled) {
        return;
    }
    std::printf("Ray tracing: off (%s)\n", reason);
    enabled = false;
    g_active.store(false);
}

void RayTracing::OnFrameStart() {
    if (!enabled) {
        return;
    }
    Impl& s = *impl;
    // Timings of completed frames.
    for (auto& t : s.timing) {
        if (!t.pending || t.done.load(std::memory_order_acquire) != t.frame + 1) {
            continue;
        }
        t.pending = false;
        const u32 index = u32(&t - s.timing.data());
        bool timed = false;
        if (s.timestamps && t.timed) {
            std::vector<u64> samples;
            s.timestamps->Resolve(index * Impl::SamplesPerFrame, Impl::SamplesPerFrame, samples);
            const bool have_build = samples[0] && samples[1] && samples[2] && samples[3] &&
                                    samples[1] >= samples[0] && samples[3] >= samples[2];
            const bool have_trace = !t.traced || (samples[4] && samples[5] && samples[5] >= samples[4]);
            if (have_build && have_trace) {
                s.acc_gather += double(samples[1] - samples[0]);
                s.acc_build += double(samples[3] - samples[2]);
                if (t.traced) {
                    s.acc_trace += double(samples[5] - samples[4]);
                    ++s.acc_traced;
                }
                ++s.acc_timed;
                timed = true;
            }
        }
        if (!timed) {
            ++s.acc_untimed;
        }
        ++s.acc_frames;
        s.acc_tris += t.tris;
        s.acc_draws += t.draws;
        s.acc_skipped += t.skipped;
        s.acc_dropped += t.dropped;
        s.acc_topology += t.topology;
        s.acc_nopos += t.nopos;
    }
    const auto now = std::chrono::steady_clock::now();
    if (now - s.last_log >= std::chrono::seconds(5)) {
        s.last_log = now;
        u64 cpu = 0, gpu = 0;
        Metal::TimestampBuffer::Correlate(device, cpu, gpu);
        const double ns_per_tick =
            gpu > s.corr_gpu ? double(cpu - s.corr_cpu) / double(gpu - s.corr_gpu) : 1.0;
        s.corr_cpu = cpu;
        s.corr_gpu = gpu;
        if (s.acc_frames) {
            const double n = double(s.acc_frames);
            const double timed = std::max<double>(1.0, double(s.acc_timed));
            const double traced = std::max<double>(1.0, double(s.acc_traced));
            const double ms = ns_per_tick / 1e6;
            std::printf("Ray tracing: %.0f tris in %.0f draws (%.0f skipped, %.0f dropped), "
                        "gather+build %.2f ms, trace %.2f ms; gather %.2f + build %.2f, %llu "
                        "frames (%llu timed), skipped: %.0f not triangle lists, %.0f without "
                        "positions; %llu frames without geometry\n",
                        s.acc_tris / n, s.acc_draws / n, s.acc_skipped / n, s.acc_dropped / n,
                        (s.acc_gather + s.acc_build) / timed * ms, s.acc_trace / traced * ms,
                        s.acc_gather / timed * ms, s.acc_build / timed * ms,
                        (unsigned long long)s.acc_frames, (unsigned long long)s.acc_timed,
                        s.acc_topology / n, s.acc_nopos / n, (unsigned long long)s.empty_frames);
        } else {
            std::printf("Ray tracing: no frame traced in 5 s (%llu frames without geometry; the "
                        "trace runs at the temporal upscaler)\n",
                        (unsigned long long)s.empty_frames);
        }
        s.acc_frames = s.acc_timed = s.acc_traced = s.acc_untimed = 0;
        s.acc_gather = s.acc_build = s.acc_trace = 0;
        s.acc_tris = s.acc_draws = s.acc_skipped = s.acc_dropped = s.acc_topology = s.acc_nopos = 0;
        s.empty_frames = 0;
    }

    ++s.frame;
    s.slot = u32(s.frame % Impl::DrawSlots);
    if (s.slot_ticks[s.slot]) {
        scheduler.Wait(s.slot_ticks[s.slot]); // the GPU may still read this slot's records
        s.slot_ticks[s.slot] = 0;
    }
    s.draws = s.tris = 0;
    s.skipped_topology = s.skipped_nopos = s.dropped = 0;
    s.traced = false;
    s.slot_handles[s.slot].clear();
    s.handle_set.clear();
}

void RayTracing::AddDraw(const DrawInput& in) {
    if (!enabled) {
        return;
    }
    Impl& s = *impl;
    if (s.traced) {
        return; // after this frame's trace (UI, post)
    }
    if (!in.triangle_list) {
        ++s.skipped_topology;
        return;
    }
    const u32* p = in.param;
    const u32 store = p[0], vertices = p[2], first_vertex = p[4], instances = p[6];
    if (!store || !vertices || !instances) {
        ++s.skipped_nopos;
        return;
    }
    const u32 tris = in.index_count / 3;
    if (!tris) {
        ++s.skipped_topology;
        return;
    }
    const u64 total = u64(tris) * instances;
    if (s.draws >= Impl::MaxDraws || s.tris + total > s.capacity) {
        s.dropped += u32(std::min<u64>(total, UINT32_MAX));
        return;
    }
    u64 address = 0;
    if (in.indexed) {
        id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)in.indices.buffer;
        if (!buffer) {
            ++s.skipped_nopos;
            return;
        }
        address = buffer.gpuAddress + in.indices.offset;
        if (s.handle_set.insert(in.indices.buffer).second) {
            s.slot_handles[s.slot].push_back(in.indices.buffer);
        }
    }
    RtDraw& r = s.records_mapped[u64(s.slot) * Impl::MaxDraws + s.draws];
    r = RtDraw{
        .indices = address,
        .tri_base = s.tris,
        .tris = tris,
        .store = store,
        .bias = s32(s64(in.base_vertex) - s64(first_vertex)),
        .vertices = vertices,
        .instances = instances,
        .flags = (in.indexed ? 1u : 0u) | (in.indexed && in.index16 ? 2u : 0u) |
                 (in.restart ? 4u : 0u),
        .pad = 0,
    };
    ++s.draws;
    s.tris += u32(total);
    s.slot_ticks[s.slot] = scheduler.CurrentTick();
}

void RayTracing::Trace(void* color_ptr, void* depth_ptr, u32 width, u32 height,
                       const std::array<float, 4>& proj, const std::array<float, 12>& view,
                       const std::array<float, 2>& jitter) {
    if (!enabled || impl->traced || !depth_ptr || !width || !height) {
        return;
    }
    Impl& s = *impl;
    s.traced = true;
    if (!s.tris || proj[0] == 0.0f || proj[1] == 0.0f) {
        ++s.empty_frames;
        return;
    }
    id<MTLTexture> depth = (__bridge id<MTLTexture>)depth_ptr;
    id<MTLTexture> color = (__bridge id<MTLTexture>)color_ptr;
    if (depth.width < width || depth.height < height) {
        ++s.empty_frames;
        return;
    }
    const bool blend = s.mode != 0 && color && color.textureType == MTLTextureType2D &&
                       color.width >= width && color.height >= height &&
                       (color.usage & MTLTextureUsageShaderWrite) &&
                       (color.usage & MTLTextureUsageShaderRead) &&
                       BlendableFormat(color.pixelFormat);
    if (s.mode != 0 && !blend && !s.blend_warned) {
        s.blend_warned = true;
        std::printf("Ray tracing: debug view not blended (scene colour %ux%u format %lu usage %lu: "
                    "not a writable 2D colour target); tracing still runs\n",
                    color ? u32(color.width) : 0, color ? u32(color.height) : 0,
                    color ? (unsigned long)color.pixelFormat : 0ul,
                    color ? (unsigned long)color.usage : 0ul);
    }
    const u32 tw = (width + s.scale - 1) / s.scale, th = (height + s.scale - 1) / s.scale;
    if (s.mode != 0 && (s.result_width != tw || s.result_height != th)) {
        scheduler.Finish(); // the old result texture may be in flight (unretained references)
        MTLTextureDescriptor* d =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                               width:tw
                                                              height:th
                                                           mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        s.result = [s.dev newTextureWithDescriptor:d];
        s.result.label = @"RtResult";
        s.result_width = tw;
        s.result_height = th;
        std::printf("Ray tracing: trace target %ux%u for a %ux%u scene\n", tw, th, width, height);
    }

    std::array<float, 3> light = s.light;
    if (s.light_world) {
        // World -> view rotation (rows of the 3x4 view matrix).
        light = Normalize({view[0] * s.light[0] + view[1] * s.light[1] + view[2] * s.light[2],
                           view[4] * s.light[0] + view[5] * s.light[1] + view[6] * s.light[2],
                           view[8] * s.light[0] + view[9] * s.light[1] + view[10] * s.light[2]});
    }
    const GatherParams gather{
        .positions = Shader::MotionVectors::positions_address,
        .draws = s.draws,
        .triangles = s.tris,
        .xs = proj[0],
        .ys = proj[1],
        .flip_y = s.flip_y,
        .pad = 0,
    };
    const TraceParams trace{
        .proj = proj,
        .light = {light[0], light[1], light[2], s.max_dist},
        .size = {float(width), float(height)},
        .jitter = jitter,
        .trace_size = {tw, th},
        .mode = s.mode,
        .scale = s.scale,
        .range = s.range,
        .bias = s.bias,
        .pad = {},
    };

    // Timing slot of this frame.
    Impl::TimingSlot& t = s.timing[s.timing_next];
    const u32 timing_index = s.timing_next;
    s.timing_next = (s.timing_next + 1) % Impl::TimingSlots;
    const bool timed = s.timestamps && !t.pending;
    t.frame = s.frame;
    t.done.store(0, std::memory_order_relaxed);
    t.pending = true;
    t.timed = timed;
    t.traced = s.mode != 0;
    t.tris = s.tris;
    t.draws = s.draws;
    t.topology = s.skipped_topology;
    t.nopos = s.skipped_nopos;
    t.skipped = s.skipped_topology + s.skipped_nopos;
    t.dropped = s.dropped;
    s.slot_ticks[s.slot] = scheduler.CurrentTick();

    struct Frame {
        Impl* s;
        const std::vector<void*>* handles;
        void* color;
        void* depth;
        void* result;
        void* sample_buffer;
        u64 records_offset;
        u64 frame;
        u32 sample_base;
        u32 timing_index;
        bool blend;
        GatherParams gather;
        TraceParams trace;
    };
    const Frame f{
        .s = &s,
        .handles = &s.slot_handles[s.slot],
        .color = color_ptr,
        .depth = depth_ptr,
        .result = (__bridge void*)s.result,
        .sample_buffer = timed ? s.timestamps->Native() : nullptr,
        .records_offset = u64(s.slot) * Impl::MaxDraws * sizeof(RtDraw),
        .frame = s.frame,
        .sample_base = timing_index * Impl::SamplesPerFrame,
        .timing_index = timing_index,
        .blend = blend,
        .gather = gather,
        .trace = trace,
    };
    scheduler.EndRendering();
    scheduler.Record([f](Metal::Encoder& e) {
        Impl& s = *f.s;
        @autoreleasepool {
            // 1. Order after everything recorded before: an isolated write in the renderer's own
            //    compute encoder waits for every earlier encoder touching untracked memory (the
            //    G-buffer passes that stored the positions, mtl_order.h), and signals our fence.
            id<MTLComputeCommandEncoder> sync =
                (__bridge id<MTLComputeCommandEncoder>)e.ComputeEncoder(Metal::Access::Write);
            [sync setComputePipelineState:s.sync_pso];
            [sync setBuffer:s.dummy offset:0 atIndex:0];
            [sync dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            [sync updateFence:s.fence];
            e.EndEncoding();
            id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();
            id<MTLCounterSampleBuffer> samples =
                (__bridge id<MTLCounterSampleBuffer>)f.sample_buffer;

            // 2. Gather: one thread per soup triangle.
            MTLComputePassDescriptor* gpd = [MTLComputePassDescriptor computePassDescriptor];
            gpd.dispatchType = MTLDispatchTypeSerial;
            if (samples) {
                gpd.sampleBufferAttachments[0].sampleBuffer = samples;
                gpd.sampleBufferAttachments[0].startOfEncoderSampleIndex = f.sample_base + 0;
                gpd.sampleBufferAttachments[0].endOfEncoderSampleIndex = f.sample_base + 1;
            }
            id<MTLComputeCommandEncoder> g = [cb computeCommandEncoderWithDescriptor:gpd];
            g.label = @"RT gather";
            [g waitForFence:s.fence];
            for (void* handle : *f.handles) {
                [g useResource:(__bridge id<MTLBuffer>)handle usage:MTLResourceUsageRead];
            }
            [g setComputePipelineState:s.gather_pso];
            [g setBytes:&f.gather length:sizeof(f.gather) atIndex:0];
            [g setBuffer:s.records offset:f.records_offset atIndex:1];
            [g setBuffer:s.soup offset:0 atIndex:2];
            [g dispatchThreads:MTLSizeMake(f.gather.triangles, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [g endEncoding];

            // 3. One primitive acceleration structure over this frame's triangles.
            MTLAccelerationStructureTriangleGeometryDescriptor* geometry =
                [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
            geometry.vertexBuffer = s.soup;
            geometry.vertexStride = 12;
            geometry.vertexFormat = MTLAttributeFormatFloat3;
            geometry.triangleCount = f.gather.triangles;
            geometry.opaque = YES;
            MTLPrimitiveAccelerationStructureDescriptor* desc =
                [MTLPrimitiveAccelerationStructureDescriptor descriptor];
            desc.geometryDescriptors = @[ geometry ];
            desc.usage = MTLAccelerationStructureUsagePreferFastBuild;
            MTLAccelerationStructurePassDescriptor* apd =
                [MTLAccelerationStructurePassDescriptor accelerationStructurePassDescriptor];
            if (samples) {
                apd.sampleBufferAttachments[0].sampleBuffer = samples;
                apd.sampleBufferAttachments[0].startOfEncoderSampleIndex = f.sample_base + 2;
                apd.sampleBufferAttachments[0].endOfEncoderSampleIndex = f.sample_base + 3;
            }
            id<MTLAccelerationStructureCommandEncoder> a =
                [cb accelerationStructureCommandEncoderWithDescriptor:apd];
            a.label = @"RT build";
            [a buildAccelerationStructure:s.accel
                               descriptor:desc
                            scratchBuffer:s.scratch
                      scratchBufferOffset:0];
            [a endEncoding];

            // 4. Trace (and blend over the scene colour).
            if (f.trace.mode != 0 && f.result) {
                MTLComputePassDescriptor* tpd = [MTLComputePassDescriptor computePassDescriptor];
                tpd.dispatchType = MTLDispatchTypeSerial;
                if (samples) {
                    tpd.sampleBufferAttachments[0].sampleBuffer = samples;
                    tpd.sampleBufferAttachments[0].startOfEncoderSampleIndex = f.sample_base + 4;
                    tpd.sampleBufferAttachments[0].endOfEncoderSampleIndex = f.sample_base + 5;
                }
                id<MTLComputeCommandEncoder> t = [cb computeCommandEncoderWithDescriptor:tpd];
                t.label = @"RT trace";
                [t setComputePipelineState:s.trace_pso];
                [t setBytes:&f.trace length:sizeof(f.trace) atIndex:0];
                [t setAccelerationStructure:s.accel atBufferIndex:1];
                [t setTexture:(__bridge id<MTLTexture>)f.depth atIndex:0];
                [t setTexture:(__bridge id<MTLTexture>)f.result atIndex:1];
                [t dispatchThreads:MTLSizeMake(f.trace.trace_size[0], f.trace.trace_size[1], 1)
                    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                if (f.blend) {
                    [t setComputePipelineState:s.blend_pso];
                    [t setTexture:(__bridge id<MTLTexture>)f.color atIndex:2];
                    [t dispatchThreads:MTLSizeMake(u32(f.trace.size[0]), u32(f.trace.size[1]), 1)
                        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                }
                [t endEncoding];
            }
            Impl::TimingSlot* slot = &s.timing[f.timing_index];
            const u64 done = f.frame + 1;
            [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
              slot->done.store(done, std::memory_order_release);
            }];
        }
    });
}

} // namespace Vulkan
