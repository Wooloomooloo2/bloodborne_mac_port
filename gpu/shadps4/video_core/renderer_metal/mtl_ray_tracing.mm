// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport SPIKE: hardware ray tracing in the native Metal renderer (mtl_ray_tracing.h,
// docs/spikes/RT_METAL_SPIKE.md). Adapted from Joao vitor alves' Vulkan path tracer for the
// Windows port (GPL-2.0, github.com/Joaovitor404silva/bloodborne-pc-path-tracing): the gather
// maths (rt/rt_geometry.h GatherTriangle, host_shaders/rt_gather.comp) and the BLAS cache design
// (rt/rt_blas_cache.h: draws keyed by object motion's identity, BLAS kept in the view space of
// the frame that built it, TLAS instance transform view_now * inverse(view_built), eviction of
// unused entries). The Metal plumbing, refits and the budget here are our own.

#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unordered_map>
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
u64 Align(u64 value, u64 alignment) {
    return (value + alignment - 1) & ~(alignment - 1);
}

/// Object motion's draw identity plus the occurrence of that identity in the frame.
struct DrawKey {
    Motion::Draw draw;
    u32 occurrence{};
    bool operator==(const DrawKey&) const = default;
};
struct DrawKeyHash {
    size_t operator()(const DrawKey& key) const {
        u64 h = 0;
        const auto mix = [&](u64 v) { h ^= v + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2); };
        const auto& d = key.draw;
        mix(d.shader); mix(d.geometry); mix(d.indices); mix(d.topology);
        mix(d.index_count); mix(d.instances); mix(d.first_instance);
        mix(d.vertices.first); mix(d.vertices.count); mix(key.occurrence);
        return size_t(h);
    }
};

MTLPrimitiveAccelerationStructureDescriptor* BlasDescriptor(id<MTLBuffer> soup, u64 offset,
                                                            u32 tris, bool refittable) {
    MTLAccelerationStructureTriangleGeometryDescriptor* geometry =
        [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    geometry.vertexBuffer = soup;
    geometry.vertexBufferOffset = offset;
    geometry.vertexStride = 12;
    geometry.vertexFormat = MTLAttributeFormatFloat3;
    geometry.triangleCount = tris;
    geometry.opaque = YES;
    MTLPrimitiveAccelerationStructureDescriptor* desc =
        [MTLPrimitiveAccelerationStructureDescriptor descriptor];
    desc.geometryDescriptors = @[ geometry ];
    desc.usage = MTLAccelerationStructureUsagePreferFastBuild |
                 (refittable ? MTLAccelerationStructureUsageRefit : 0);
    return desc;
}

} // namespace

struct RayTracing::Impl {
    static constexpr u32 DrawSlots = 8;
    static constexpr u32 MaxDraws = 32768;     ///< gathered (built/refit) draws per frame
    static constexpr u32 MaxInstances = 8192;  ///< TLAS instances per frame
    static constexpr u32 TimingSlots = 40;
    static constexpr u32 SamplesPerFrame = 8;  ///< gather, BLAS, TLAS, trace: start and end
    static constexpr u64 RetireFrames = DrawSlots + 2;

    id<MTLDevice> dev;
    id<MTLLibrary> library;
    id<MTLComputePipelineState> sync_pso, gather_pso, trace_pso;
    struct Composite {
        id<MTLRenderPipelineState> over, multiply;
    };
    std::unordered_map<u64, Composite> composites; ///< by colour pixel format
    id<MTLBuffer> dummy, soup, scratch, records, instances, tlas_scratch;
    id<MTLAccelerationStructure> tlas;
    id<MTLFence> fence;
    id<MTLTexture> result;
    u32 result_width = 0, result_height = 0;
    RtDraw* records_mapped = nullptr;
    MTLAccelerationStructureInstanceDescriptor* instances_mapped = nullptr;

    // Settings.
    u32 capacity = 0, mode = 2, scale = 1;
    u32 build_budget = 0, refit_budget = 0, refresh = 0, evict_frames = 120;
    u64 scratch_bytes = 0, pool_cap = 0;
    float range = 50.0f, bias = 0.02f, max_dist = 500.0f, flip_y = 1.0f;
    std::array<float, 3> light{};
    bool light_world = false;

    // The cache.
    struct Entry {
        id<MTLAccelerationStructure> blas;
        std::array<float, 12> inv_view_built{}; ///< view to world of the frame that built it
        u64 palette = 0;
        u64 last_used = 0, built_frame = 0;
        u64 bytes = 0, refit_scratch = 0;
        u32 tris = 0;
        bool refittable = false;
    };
    std::unordered_map<DrawKey, Entry, DrawKeyHash> cache;
    u64 pool_bytes = 0;
    std::vector<std::pair<u64, id<MTLAccelerationStructure>>> retired;

    // This frame's draws (decided at Trace).
    struct FrameDraw {
        DrawKey key;
        RtDraw record; ///< tri_base filled when gathered
        u32 tris = 0;  ///< per draw (all instances)
        void* index_buffer = nullptr;
        bool skinned = false;
        u64 palette = 0;
    };
    std::vector<FrameDraw> draws;
    std::unordered_map<DrawKey, u32, DrawKeyHash> occurrences;
    u64 frame = 0;
    u32 slot = 0;
    u32 skipped_topology = 0, skipped_nopos = 0;
    bool traced = false;

    // Per draw slot (the GPU reads it until its tick): gathered records, build jobs, instances.
    struct Job {
        id<MTLAccelerationStructure> target;
        MTLPrimitiveAccelerationStructureDescriptor* desc;
        u64 scratch_offset = 0;
        bool refit = false;
    };
    struct Slot {
        u64 tick = 0;
        std::vector<Job> jobs;
        std::vector<void*> handles;
        NSMutableArray<id<MTLAccelerationStructure>>* instanced;
        u32 gather_draws = 0, gather_tris = 0, instance_count = 0;
    };
    std::array<Slot, DrawSlots> slots;

    // Timing: per traced frame eight timestamps; the completion handler marks the slot done.
    std::unique_ptr<Metal::TimestampBuffer> timestamps;
    struct TimingSlot {
        std::atomic<u64> done{0}; ///< frame + 1 once its command buffer completed
        u64 frame = 0;
        bool pending = false, timed = false;
        bool stage[4]{}; ///< gather, BLAS, TLAS, trace encoded
    };
    std::array<TimingSlot, TimingSlots> timing;
    u32 timing_next = 0;

    // Per-frame statistics, accumulated since the last log line.
    struct Stats {
        double draws = 0, instances = 0, instance_tris = 0, skipped = 0, deferred = 0, hits = 0,
               misses = 0, stale = 0, built_tris = 0, builds = 0, refit_tris = 0, refits = 0,
               refreshed = 0, evicted = 0, failed = 0;
    } stats;
    u64 acc_frames = 0, acc_timed = 0;
    double acc_ticks[4]{}; ///< gather, BLAS, TLAS, trace
    u64 acc_stage_frames[4]{};
    u64 empty_frames = 0;
    std::chrono::steady_clock::time_point last_log{};
    u64 corr_cpu = 0, corr_gpu = 0;
    bool composite_warned = false, camera_checked = false;

    void Retire(id<MTLAccelerationStructure> blas) {
        if (blas) {
            retired.emplace_back(frame, blas);
        }
    }
    void Evict(std::unordered_map<DrawKey, Entry, DrawKeyHash>::iterator it) {
        pool_bytes -= it->second.bytes;
        Retire(it->second.blas);
        cache.erase(it);
        stats.evicted += 1;
    }
    /// Frees pool space for `bytes` by evicting the least recently used entries not used this
    /// frame. False when that is not enough.
    bool MakeRoom(u64 bytes) {
        while (pool_bytes + bytes > pool_cap) {
            auto oldest = cache.end();
            for (auto it = cache.begin(); it != cache.end(); ++it) {
                if (it->second.last_used < frame &&
                    (oldest == cache.end() || it->second.last_used < oldest->second.last_used)) {
                    oldest = it;
                }
            }
            if (oldest == cache.end()) {
                return false;
            }
            Evict(oldest);
        }
        return true;
    }
    id<MTLRenderPipelineState> CompositePipeline(MTLPixelFormat format, bool multiply);
};

id<MTLRenderPipelineState> RayTracing::Impl::CompositePipeline(MTLPixelFormat format,
                                                               bool multiply) {
    auto it = composites.find(u64(format));
    if (it == composites.end()) {
        Composite c{};
        for (int m = 0; m < 2; ++m) {
            MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
            d.vertexFunction = [library newFunctionWithName:@"rt_fs_vertex"];
            d.fragmentFunction = [library newFunctionWithName:@"rt_composite"];
            d.colorAttachments[0].pixelFormat = format;
            d.colorAttachments[0].blendingEnabled = YES;
            // RGB only: the scene colour's alpha carries data for the post.
            d.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen |
                                              MTLColorWriteMaskBlue;
            d.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
            d.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
            if (m == 0) { // over: src * a + dst * (1 - a)
                d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                d.colorAttachments[0].destinationRGBBlendFactor =
                    MTLBlendFactorOneMinusSourceAlpha;
            } else { // multiply: dst * src
                d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorZero;
                d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorSourceColor;
            }
            d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
            d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
            NSError* error = nil;
            id<MTLRenderPipelineState> state = [dev newRenderPipelineStateWithDescriptor:d
                                                                                   error:&error];
            if (!state) {
                std::printf("Ray tracing: composite pipeline for format %lu: %s\n",
                            (unsigned long)format,
                            error ? error.localizedDescription.UTF8String : "?");
            }
            (m == 0 ? c.over : c.multiply) = state;
        }
        it = composites.emplace(u64(format), c).first;
    }
    return multiply ? it->second.multiply : it->second.over;
}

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
    s.build_budget = EnvU32("BB_RT_BUILD_BUDGET", 250000);
    s.refit_budget = EnvU32("BB_RT_REFIT_BUDGET", 2u << 20);
    s.refresh = EnvU32("BB_RT_REFRESH", 0);
    s.evict_frames = std::max(EnvU32("BB_RT_EVICT_FRAMES", 120), 2u);
    s.scratch_bytes = u64(std::max(EnvU32("BB_RT_SCRATCH_MB", 256), 16u)) << 20;
    s.pool_cap = u64(std::max(EnvU32("BB_RT_BLAS_MB", 1536), 64u)) << 20;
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
        s.library = [s.dev newLibraryWithSource:@(kSource) options:options error:&error];
        if (!s.library) {
            std::printf("Ray tracing: off (kernels do not compile: %s)\n",
                        error ? error.localizedDescription.UTF8String : "?");
            impl.reset();
            return;
        }
        const auto pso = [&](const char* name) -> id<MTLComputePipelineState> {
            id<MTLFunction> function = [s.library newFunctionWithName:@(name)];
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
        if (!s.sync_pso || !s.gather_pso || !s.trace_pso) {
            std::printf("Ray tracing: off (pipeline creation failed)\n");
            impl.reset();
            return;
        }

        const MTLResourceOptions private_tracked =
            MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked;
        const MTLResourceOptions shared_wc = MTLResourceStorageModeShared |
                                             MTLResourceCPUCacheModeWriteCombined |
                                             MTLResourceHazardTrackingModeTracked;
        s.dummy = [s.dev newBufferWithLength:16 options:private_tracked];
        s.soup = [s.dev newBufferWithLength:u64(s.capacity) * 36 options:private_tracked];
        s.scratch = [s.dev newBufferWithLength:s.scratch_bytes options:private_tracked];
        s.records = [s.dev newBufferWithLength:u64(Impl::DrawSlots) * Impl::MaxDraws * sizeof(RtDraw)
                                       options:shared_wc];
        s.instances = [s.dev
            newBufferWithLength:u64(Impl::DrawSlots) * Impl::MaxInstances *
                                sizeof(MTLAccelerationStructureInstanceDescriptor)
                        options:shared_wc];
        s.fence = [s.dev newFence];
        if (!s.dummy || !s.soup || !s.scratch || !s.records || !s.instances || !s.fence) {
            std::printf("Ray tracing: off (buffer creation failed)\n");
            impl.reset();
            return;
        }
        s.soup.label = @"RtSoup";
        s.scratch.label = @"RtBlasScratch";
        s.records.label = @"RtDraws";
        s.instances.label = @"RtInstances";
        s.records_mapped = static_cast<RtDraw*>(s.records.contents);
        s.instances_mapped =
            static_cast<MTLAccelerationStructureInstanceDescriptor*>(s.instances.contents);
        for (auto& slot : s.slots) {
            slot.instanced = [NSMutableArray array];
        }

        // The TLAS, sized once for MaxInstances, rebuilt every frame.
        MTLInstanceAccelerationStructureDescriptor* tdesc =
            [MTLInstanceAccelerationStructureDescriptor descriptor];
        tdesc.instanceCount = Impl::MaxInstances;
        tdesc.instancedAccelerationStructures = @[];
        tdesc.instanceDescriptorType = MTLAccelerationStructureInstanceDescriptorTypeDefault;
        tdesc.usage = MTLAccelerationStructureUsagePreferFastBuild;
        const MTLAccelerationStructureSizes tsizes =
            [s.dev accelerationStructureSizesWithDescriptor:tdesc];
        s.tlas = [s.dev newAccelerationStructureWithSize:tsizes.accelerationStructureSize];
        s.tlas_scratch = [s.dev newBufferWithLength:std::max<u64>(tsizes.buildScratchBufferSize, 16)
                                            options:private_tracked];
        if (!s.tlas || !s.tlas_scratch) {
            std::printf("Ray tracing: off (TLAS not created)\n");
            impl.reset();
            return;
        }
        s.tlas.label = @"RtTLAS";

        s.timestamps = std::make_unique<Metal::TimestampBuffer>(
            device, std::max<u32>(512, Impl::TimingSlots * Impl::SamplesPerFrame));
        if (!s.timestamps->Valid() ||
            s.timestamps->Count() < Impl::TimingSlots * Impl::SamplesPerFrame) {
            std::printf("Ray tracing: GPU timestamps unavailable, no timings\n");
            s.timestamps.reset();
        }
        Metal::TimestampBuffer::Correlate(device, s.corr_cpu, s.corr_gpu);
        s.last_log = std::chrono::steady_clock::now();

        std::printf("Ray tracing: on (%s%s; debug view %u, scale 1/%u; BLAS cache: pool %llu MB, "
                    "build budget %u tris/frame, refit budget %u, refresh %u frames, eviction "
                    "after %u frames; soup %u tris (%.0f MB), scratch %llu MB, TLAS %u instances "
                    "(%.1f MB); light %s %.3f,%.3f,%.3f, shadow ray %.0f, bias %.3f, range "
                    "%.1f%s)\n",
                    device.Name().c_str(), apple9 ? "" : ", forced without Apple9", s.mode, s.scale,
                    (unsigned long long)(s.pool_cap >> 20), s.build_budget, s.refit_budget,
                    s.refresh, s.evict_frames, s.capacity, s.capacity * 36.0 / 1048576.0,
                    (unsigned long long)(s.scratch_bytes >> 20), Impl::MaxInstances,
                    tsizes.accelerationStructureSize / 1048576.0,
                    s.light_world ? "world" : "view", s.light[0], s.light[1], s.light[2],
                    s.max_dist, s.bias, s.range, s.flip_y < 0 ? ", y flipped" : "");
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
        if (!s.timestamps || !t.timed) {
            continue;
        }
        const u32 index = u32(&t - s.timing.data());
        std::vector<u64> samples;
        s.timestamps->Resolve(index * Impl::SamplesPerFrame, Impl::SamplesPerFrame, samples);
        bool ok = true;
        for (int k = 0; k < 4; ++k) {
            if (t.stage[k]) {
                ok = ok && samples[k * 2] && samples[k * 2 + 1] &&
                     samples[k * 2 + 1] >= samples[k * 2];
            }
        }
        if (!ok) {
            continue;
        }
        for (int k = 0; k < 4; ++k) {
            if (t.stage[k]) {
                s.acc_ticks[k] += double(samples[k * 2 + 1] - samples[k * 2]);
            }
        }
        ++s.acc_timed;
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
            const double ms = ns_per_tick / 1e6;
            // Per timed frame (a stage that did not run counts as 0 ms).
            const double gather = s.acc_ticks[0] / timed * ms, blas = s.acc_ticks[1] / timed * ms,
                         tlas = s.acc_ticks[2] / timed * ms, trace = s.acc_ticks[3] / timed * ms;
            const auto& st = s.stats;
            std::printf("Ray tracing: %.0f tris in %.0f TLAS instances (%.0f draws, %.0f skipped, "
                        "%.0f deferred); cache %zu entries (%llu MB), %.0f hits, %.0f misses, %.1f "
                        "stale, rebuilt %.0f tris (%.1f builds), refit %.0f tris (%.1f), %.1f "
                        "refreshed, %.1f evicted, %.1f failed; BLAS+TLAS %.2f ms (gather %.2f, "
                        "BLAS %.2f, TLAS %.2f), trace %.2f ms; %llu frames (%llu timed), %llu "
                        "without geometry\n",
                        st.instance_tris / n, st.instances / n, st.draws / n, st.skipped / n,
                        st.deferred / n, s.cache.size(), (unsigned long long)(s.pool_bytes >> 20),
                        st.hits / n, st.misses / n, st.stale / n, st.built_tris / n, st.builds / n,
                        st.refit_tris / n, st.refits / n, st.refreshed / n, st.evicted / n,
                        st.failed / n, gather + blas + tlas, gather, blas, tlas, trace,
                        (unsigned long long)s.acc_frames, (unsigned long long)s.acc_timed,
                        (unsigned long long)s.empty_frames);
        } else {
            std::printf("Ray tracing: no frame traced in 5 s (%llu frames without geometry; the "
                        "trace runs at the temporal upscaler)\n",
                        (unsigned long long)s.empty_frames);
        }
        s.acc_frames = s.acc_timed = 0;
        for (int k = 0; k < 4; ++k) {
            s.acc_ticks[k] = 0;
        }
        s.stats = {};
        s.empty_frames = 0;
    }

    ++s.frame;
    s.slot = u32(s.frame % Impl::DrawSlots);
    Impl::Slot& slot = s.slots[s.slot];
    if (slot.tick) {
        scheduler.Wait(slot.tick); // the GPU may still read this slot's records and jobs
        slot.tick = 0;
    }
    slot.jobs.clear();
    slot.handles.clear();
    [slot.instanced removeAllObjects];
    slot.gather_draws = slot.gather_tris = slot.instance_count = 0;
    // Retired BLASes: free once no frame in flight can use them.
    std::erase_if(s.retired, [&](const auto& r) { return s.frame - r.first > Impl::RetireFrames; });
    // Eviction of entries unused for a while (area changes, loading screens).
    for (auto it = s.cache.begin(); it != s.cache.end();) {
        auto next = std::next(it);
        if (s.frame - it->second.last_used > s.evict_frames) {
            s.Evict(it);
        }
        it = next;
    }
    s.draws.clear();
    s.occurrences.clear();
    s.skipped_topology = s.skipped_nopos = 0;
    s.traced = false;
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
    if (!tris || u64(tris) * instances > s.capacity) {
        ++s.skipped_topology;
        return;
    }
    void* index_buffer = nullptr;
    u64 address = 0;
    if (in.indexed) {
        id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)in.indices.buffer;
        if (!buffer) {
            ++s.skipped_nopos;
            return;
        }
        address = buffer.gpuAddress + in.indices.offset;
        index_buffer = in.indices.buffer;
    }
    DrawKey key{in.key, 0};
    key.occurrence = s.occurrences[key]++;
    s.draws.push_back(Impl::FrameDraw{
        .key = key,
        .record =
            RtDraw{
                .indices = address,
                .tri_base = 0,
                .tris = tris,
                .store = store,
                .bias = s32(s64(in.base_vertex) - s64(first_vertex)),
                .vertices = vertices,
                .instances = instances,
                .flags = (in.indexed ? 1u : 0u) | (in.indexed && in.index16 ? 2u : 0u) |
                         (in.restart ? 4u : 0u),
                .pad = 0,
            },
        .tris = tris * instances,
        .index_buffer = index_buffer,
        .skinned = in.skinned,
        .palette = in.palette,
    });
}

void RayTracing::Trace(void* color_ptr, void* depth_ptr, u32 width, u32 height,
                       const std::array<float, 4>& proj, const std::array<float, 12>& view,
                       const std::array<float, 12>& inv_view, const std::array<float, 2>& jitter) {
    if (!enabled || impl->traced || !depth_ptr || !width || !height) {
        return;
    }
    Impl& s = *impl;
    s.traced = true;
    id<MTLTexture> depth = (__bridge id<MTLTexture>)depth_ptr;
    id<MTLTexture> color = (__bridge id<MTLTexture>)color_ptr;
    if (s.draws.empty() || proj[0] == 0.0f || proj[1] == 0.0f || depth.width < width ||
        depth.height < height) {
        ++s.empty_frames;
        return;
    }
    if (!s.camera_checked) {
        // Is the game's inverse view the inverse of its view? (Instance transforms rely on it.)
        s.camera_checked = true;
        const auto m = Multiply3x4(view, inv_view);
        float err = 0.0f;
        for (int r = 0; r < 3; ++r) {
            for (int c = 0; c < 4; ++c) {
                err = std::max(err, std::fabs(m[r * 4 + c] - (r == c ? 1.0f : 0.0f)));
            }
        }
        std::printf("Ray tracing: camera check: |view * inv_view - I| max %.2e (translation of "
                    "the view %.1f %.1f %.1f)\n",
                    err, view[3], view[7], view[11]);
    }
    Impl::Slot& slot = s.slots[s.slot];
    auto& st = s.stats;

    // ---- Cache decisions: which draws gather into the soup and build or refit their BLAS.
    u32 soup_cursor = 0, gather_draws = 0, built_tris = 0, refit_tris = 0;
    u64 scratch_cursor = 0;
    std::vector<Impl::Entry*> entry_of(s.draws.size(), nullptr);
    const auto gather = [&](Impl::FrameDraw& fd) -> u64 { // soup byte offset
        fd.record.tri_base = soup_cursor;
        s.records_mapped[u64(s.slot) * Impl::MaxDraws + gather_draws++] = fd.record;
        if (fd.index_buffer) {
            slot.handles.push_back(fd.index_buffer);
        }
        const u64 offset = u64(soup_cursor) * 36;
        soup_cursor += fd.tris;
        return offset;
    };
    const auto room = [&](const Impl::FrameDraw& fd) {
        return gather_draws < Impl::MaxDraws && soup_cursor + u64(fd.tris) <= s.capacity;
    };
    // A full build into a new BLAS (replacing the entry's). False: no room, entry unchanged.
    const auto build = [&](Impl::FrameDraw& fd, Impl::Entry& e, bool refittable) {
        if (!room(fd)) {
            return false;
        }
        MTLPrimitiveAccelerationStructureDescriptor* desc =
            BlasDescriptor(s.soup, u64(soup_cursor) * 36, fd.tris, refittable);
        const MTLAccelerationStructureSizes sizes =
            [s.dev accelerationStructureSizesWithDescriptor:desc];
        const u64 scratch = Align(std::max<u64>(sizes.buildScratchBufferSize, 1), 256);
        if (scratch_cursor + scratch > s.scratch_bytes ||
            !s.MakeRoom(sizes.accelerationStructureSize)) {
            return false;
        }
        id<MTLAccelerationStructure> blas =
            [s.dev newAccelerationStructureWithSize:sizes.accelerationStructureSize];
        if (!blas) {
            st.failed += 1;
            return false;
        }
        gather(fd);
        slot.jobs.push_back({blas, desc, scratch_cursor, false});
        scratch_cursor += scratch;
        s.pool_bytes -= e.bytes;
        s.Retire(e.blas);
        e.blas = blas;
        e.bytes = sizes.accelerationStructureSize;
        s.pool_bytes += e.bytes;
        e.refit_scratch = sizes.refitScratchBufferSize;
        e.tris = fd.tris;
        e.refittable = refittable;
        e.built_frame = s.frame;
        e.inv_view_built = inv_view;
        e.palette = fd.palette;
        built_tris += fd.tris;
        st.built_tris += fd.tris;
        st.builds += 1;
        return true;
    };
    const auto refit = [&](Impl::FrameDraw& fd, Impl::Entry& e) {
        if (!room(fd)) {
            return false;
        }
        const u64 scratch = Align(std::max<u64>(e.refit_scratch, 1), 256);
        if (scratch_cursor + scratch > s.scratch_bytes) {
            return false;
        }
        MTLPrimitiveAccelerationStructureDescriptor* desc =
            BlasDescriptor(s.soup, gather(fd), fd.tris, true);
        slot.jobs.push_back({e.blas, desc, scratch_cursor, true});
        scratch_cursor += scratch;
        e.inv_view_built = inv_view;
        e.palette = fd.palette;
        refit_tris += fd.tris;
        st.refit_tris += fd.tris;
        st.refits += 1;
        return true;
    };
    const auto build_allowed = [&](const Impl::FrameDraw& fd) {
        return built_tris == 0 || built_tris + fd.tris <= s.build_budget;
    };
    std::vector<u32> refresh_candidates;
    for (size_t i = 0; i < s.draws.size(); ++i) {
        Impl::FrameDraw& fd = s.draws[i];
        auto it = s.cache.find(fd.key);
        if (it != s.cache.end()) {
            Impl::Entry& e = it->second;
            e.last_used = s.frame;
            entry_of[i] = &e;
            if (!fd.skinned && fd.palette == e.palette) {
                st.hits += 1;
                refresh_candidates.push_back(u32(i));
                continue;
            }
            // Positions changed in world space (bones): refit, or a first refittable build.
            bool done = false;
            if (e.refittable && e.tris == fd.tris) {
                done = (refit_tris == 0 || refit_tris + fd.tris <= s.refit_budget) && refit(fd, e);
            } else if (build_allowed(fd)) {
                done = build(fd, e, true);
            }
            if (!done) {
                st.stale += 1; // the old BLAS this frame
            }
            continue;
        }
        st.misses += 1;
        if (!build_allowed(fd)) {
            st.deferred += 1;
            continue;
        }
        Impl::Entry fresh{};
        fresh.last_used = s.frame;
        if (!build(fd, fresh, fd.skinned)) {
            st.deferred += 1;
            continue;
        }
        entry_of[i] = &s.cache.emplace(fd.key, std::move(fresh)).first->second;
    }
    // Refresh: the oldest cached BLASes are rebuilt with the budget left (moving props that no
    // palette reports: doors, lifts). Off with BB_RT_REFRESH=0.
    if (s.refresh) {
        std::sort(refresh_candidates.begin(), refresh_candidates.end(), [&](u32 a, u32 b) {
            return entry_of[a]->built_frame < entry_of[b]->built_frame;
        });
        for (const u32 i : refresh_candidates) {
            Impl::Entry& e = *entry_of[i];
            if (s.frame - e.built_frame < s.refresh || built_tris + s.draws[i].tris > s.build_budget) {
                break;
            }
            if (build(s.draws[i], e, e.refittable)) {
                st.refreshed += 1;
            }
        }
    }

    // ---- TLAS instances: one per draw with a BLAS.
    MTLAccelerationStructureInstanceDescriptor* inst =
        s.instances_mapped + u64(s.slot) * Impl::MaxInstances;
    u32 count = 0;
    double instance_tris = 0;
    for (size_t i = 0; i < s.draws.size() && count < Impl::MaxInstances; ++i) {
        Impl::Entry* e = entry_of[i];
        if (!e || !e->blas) {
            continue;
        }
        const auto m = InstanceTransform(view, e->inv_view_built);
        MTLAccelerationStructureInstanceDescriptor d{};
        std::memcpy(&d.transformationMatrix, m.data(), sizeof(m));
        d.options = MTLAccelerationStructureInstanceOptionOpaque;
        d.mask = 0xff;
        d.intersectionFunctionTableOffset = 0;
        d.accelerationStructureIndex = count;
        inst[count++] = d;
        [slot.instanced addObject:e->blas];
        instance_tris += e->tris;
    }
    slot.gather_draws = gather_draws;
    slot.gather_tris = soup_cursor;
    slot.instance_count = count;
    slot.tick = scheduler.CurrentTick();
    st.draws += double(s.draws.size());
    st.skipped += s.skipped_topology + s.skipped_nopos;
    st.instances += count;
    st.instance_tris += instance_tris;
    ++s.acc_frames;
    if (!count) {
        ++s.empty_frames;
        return;
    }

    // ---- Trace target and composite.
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
    id<MTLRenderPipelineState> composite = nil;
    if (s.mode != 0 && color && color.textureType == MTLTextureType2D && color.width >= width &&
        color.height >= height && (color.usage & MTLTextureUsageRenderTarget)) {
        composite = s.CompositePipeline(color.pixelFormat, s.mode == 2);
    }
    if (s.mode != 0 && !composite && !s.composite_warned) {
        s.composite_warned = true;
        std::printf("Ray tracing: debug view not composited (scene colour %ux%u format %lu usage "
                    "%lu: not a 2D render target); tracing still runs\n",
                    color ? u32(color.width) : 0, color ? u32(color.height) : 0,
                    color ? (unsigned long)color.pixelFormat : 0ul,
                    color ? (unsigned long)color.usage : 0ul);
    }

    std::array<float, 3> light = s.light;
    if (s.light_world) {
        // World -> view rotation (rows of the 3x4 view matrix).
        light = Normalize({view[0] * s.light[0] + view[1] * s.light[1] + view[2] * s.light[2],
                           view[4] * s.light[0] + view[5] * s.light[1] + view[6] * s.light[2],
                           view[8] * s.light[0] + view[9] * s.light[1] + view[10] * s.light[2]});
    }
    const GatherParams gather_params{
        .positions = Shader::MotionVectors::positions_address,
        .draws = gather_draws,
        .triangles = soup_cursor,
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
    t.stage[0] = gather_draws > 0;
    t.stage[1] = !slot.jobs.empty();
    t.stage[2] = true;
    t.stage[3] = s.mode != 0 && s.result != nil;

    struct Frame {
        Impl* s;
        Impl::Slot* slot;
        void* color;
        void* depth;
        void* result;
        void* composite;
        void* sample_buffer;
        u64 records_offset;
        u64 instances_offset;
        u64 frame;
        u32 sample_base;
        u32 timing_index;
        GatherParams gather;
        TraceParams trace;
    };
    const Frame f{
        .s = &s,
        .slot = &slot,
        .color = color_ptr,
        .depth = depth_ptr,
        .result = (__bridge void*)s.result,
        .composite = (__bridge void*)composite,
        .sample_buffer = timed ? s.timestamps->Native() : nullptr,
        .records_offset = u64(s.slot) * Impl::MaxDraws * sizeof(RtDraw),
        .instances_offset =
            u64(s.slot) * Impl::MaxInstances * sizeof(MTLAccelerationStructureInstanceDescriptor),
        .frame = s.frame,
        .sample_base = timing_index * Impl::SamplesPerFrame,
        .timing_index = timing_index,
        .gather = gather_params,
        .trace = trace,
    };
    scheduler.EndRendering();
    scheduler.Record([f](Metal::Encoder& e) {
        Impl& s = *f.s;
        Impl::Slot& slot = *f.slot;
        @autoreleasepool {
            id<MTLCounterSampleBuffer> samples =
                (__bridge id<MTLCounterSampleBuffer>)f.sample_buffer;
            const auto sample = [&](MTLComputePassSampleBufferAttachmentDescriptor* a, u32 k) {
                if (samples) {
                    a.sampleBuffer = samples;
                    a.startOfEncoderSampleIndex = f.sample_base + k * 2;
                    a.endOfEncoderSampleIndex = f.sample_base + k * 2 + 1;
                }
            };
            id<MTLCommandBuffer> cb = nil;
            if (f.gather.draws) {
                // 1. Order after everything recorded before: an isolated write in the
                //    renderer's own compute encoder waits for every earlier encoder touching
                //    untracked memory (the G-buffer passes that stored the positions,
                //    mtl_order.h), and signals our fence.
                id<MTLComputeCommandEncoder> sync =
                    (__bridge id<MTLComputeCommandEncoder>)e.ComputeEncoder(Metal::Access::Write);
                [sync setComputePipelineState:s.sync_pso];
                [sync setBuffer:s.dummy offset:0 atIndex:0];
                [sync dispatchThreads:MTLSizeMake(1, 1, 1)
                    threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                [sync updateFence:s.fence];
                e.EndEncoding();
                cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();

                // 2. Gather the draws to build or refit: one thread per soup triangle.
                MTLComputePassDescriptor* gpd = [MTLComputePassDescriptor computePassDescriptor];
                gpd.dispatchType = MTLDispatchTypeSerial;
                sample(gpd.sampleBufferAttachments[0], 0);
                id<MTLComputeCommandEncoder> g = [cb computeCommandEncoderWithDescriptor:gpd];
                g.label = @"RT gather";
                [g waitForFence:s.fence];
                for (void* handle : slot.handles) {
                    [g useResource:(__bridge id<MTLBuffer>)handle usage:MTLResourceUsageRead];
                }
                [g setComputePipelineState:s.gather_pso];
                [g setBytes:&f.gather length:sizeof(f.gather) atIndex:0];
                [g setBuffer:s.records offset:f.records_offset atIndex:1];
                [g setBuffer:s.soup offset:0 atIndex:2];
                [g dispatchThreads:MTLSizeMake(f.gather.triangles, 1, 1)
                    threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                [g endEncoding];
            } else {
                e.EndEncoding();
                cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();
            }

            // 3. BLAS builds and refits (each with its own scratch range).
            if (!slot.jobs.empty()) {
                MTLAccelerationStructurePassDescriptor* apd =
                    [MTLAccelerationStructurePassDescriptor accelerationStructurePassDescriptor];
                if (samples) {
                    apd.sampleBufferAttachments[0].sampleBuffer = samples;
                    apd.sampleBufferAttachments[0].startOfEncoderSampleIndex = f.sample_base + 2;
                    apd.sampleBufferAttachments[0].endOfEncoderSampleIndex = f.sample_base + 3;
                }
                id<MTLAccelerationStructureCommandEncoder> a =
                    [cb accelerationStructureCommandEncoderWithDescriptor:apd];
                a.label = @"RT BLAS";
                for (const auto& job : slot.jobs) {
                    if (job.refit) {
                        [a refitAccelerationStructure:job.target
                                           descriptor:job.desc
                                          destination:nil
                                        scratchBuffer:s.scratch
                                  scratchBufferOffset:job.scratch_offset];
                    } else {
                        [a buildAccelerationStructure:job.target
                                           descriptor:job.desc
                                        scratchBuffer:s.scratch
                                  scratchBufferOffset:job.scratch_offset];
                    }
                }
                [a endEncoding];
            }

            // 4. The TLAS over this frame's instances.
            {
                MTLInstanceAccelerationStructureDescriptor* tdesc =
                    [MTLInstanceAccelerationStructureDescriptor descriptor];
                tdesc.instancedAccelerationStructures = slot.instanced;
                tdesc.instanceCount = slot.instance_count;
                tdesc.instanceDescriptorBuffer = s.instances;
                tdesc.instanceDescriptorBufferOffset = f.instances_offset;
                tdesc.instanceDescriptorType =
                    MTLAccelerationStructureInstanceDescriptorTypeDefault;
                tdesc.usage = MTLAccelerationStructureUsagePreferFastBuild;
                MTLAccelerationStructurePassDescriptor* apd =
                    [MTLAccelerationStructurePassDescriptor accelerationStructurePassDescriptor];
                if (samples) {
                    apd.sampleBufferAttachments[0].sampleBuffer = samples;
                    apd.sampleBufferAttachments[0].startOfEncoderSampleIndex = f.sample_base + 4;
                    apd.sampleBufferAttachments[0].endOfEncoderSampleIndex = f.sample_base + 5;
                }
                id<MTLAccelerationStructureCommandEncoder> a =
                    [cb accelerationStructureCommandEncoderWithDescriptor:apd];
                a.label = @"RT TLAS";
                [a buildAccelerationStructure:s.tlas
                                   descriptor:tdesc
                                scratchBuffer:s.tlas_scratch
                          scratchBufferOffset:0];
                [a endEncoding];
            }

            // 5. Trace, then composite into the scene colour (render pass, blending).
            if (f.trace.mode != 0 && f.result) {
                MTLComputePassDescriptor* tpd = [MTLComputePassDescriptor computePassDescriptor];
                tpd.dispatchType = MTLDispatchTypeSerial;
                sample(tpd.sampleBufferAttachments[0], 3);
                id<MTLComputeCommandEncoder> t = [cb computeCommandEncoderWithDescriptor:tpd];
                t.label = @"RT trace";
                for (id<MTLAccelerationStructure> blas in slot.instanced) {
                    [t useResource:blas usage:MTLResourceUsageRead];
                }
                [t setComputePipelineState:s.trace_pso];
                [t setBytes:&f.trace length:sizeof(f.trace) atIndex:0];
                [t setAccelerationStructure:s.tlas atBufferIndex:1];
                [t setTexture:(__bridge id<MTLTexture>)f.depth atIndex:0];
                [t setTexture:(__bridge id<MTLTexture>)f.result atIndex:1];
                [t dispatchThreads:MTLSizeMake(f.trace.trace_size[0], f.trace.trace_size[1], 1)
                    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                [t endEncoding];
                if (f.composite) {
                    MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = (__bridge id<MTLTexture>)f.color;
                    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
                    r.label = @"RT composite";
                    [r setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)f.composite];
                    [r setViewport:MTLViewport{0.0, 0.0, double(f.trace.size[0]),
                                               double(f.trace.size[1]), 0.0, 1.0}];
                    [r setScissorRect:MTLScissorRect{0, 0, NSUInteger(f.trace.size[0]),
                                                     NSUInteger(f.trace.size[1])}];
                    [r setFragmentBytes:&f.trace length:sizeof(f.trace) atIndex:0];
                    [r setFragmentTexture:(__bridge id<MTLTexture>)f.result atIndex:0];
                    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [r endEncoding];
                }
            }
            Impl::TimingSlot* timing = &s.timing[f.timing_index];
            const u64 done = f.frame + 1;
            [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
              timing->done.store(done, std::memory_order_release);
            }];
        }
    });
}

} // namespace Vulkan
