// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport: ray-traced moon shadows in the native Metal renderer (mtl_ray_tracing.h; history in
// docs/spikes/RT_METAL_SPIKE.md).
//
// Credits. Ideas adapted from Joao vitor alves' Vulkan path tracer for the Windows port
// (GPL-2.0, github.com/Joaovitor404silva/bloodborne-pc-path-tracing):
//  - the gather maths: clip -> view as (x / xs, y / ys, w) from the positions object motion
//    stores (rt/rt_geometry.h GatherTriangle, host_shaders/rt_gather.comp);
//  - the BLAS cache design: draws keyed by object motion's identity, eviction of unused entries
//    (rt/rt_blas_cache.h);
//  - the light draws and the shadowed directional draw's screen-space mask (rt_lights.h). (Their
//    cbLight float4 [0] is not the moon here: the moon is in the scene constants, floats 80-82.)
// The Metal plumbing, world-space structures, refits, capture on demand, the time budget, the
// fade, the quality levels and the live on/off are our own.

#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "bbport_settings.h"
#include "shader_recompiler/runtime_info.h"
#include "video_core/renderer_metal/mtl_counters.h"
#include "video_core/renderer_metal/mtl_device.h"
#include "video_core/renderer_metal/mtl_device_impl.h"
#include "video_core/renderer_metal/mtl_encoder.h"
#include "video_core/renderer_metal/mtl_ray_tracing.h"
#include "video_core/renderer_metal/mtl_ray_tracing_shaders.h"
#include "video_core/renderer_metal/mtl_rt_cache_policy.h"
#include "video_core/renderer_vulkan/vk_scheduler.h"

namespace Vulkan {

using namespace RtShaders;

namespace {

std::atomic<bool> g_created{false};     ///< created this session (pipeline-side flags)
std::atomic<bool> g_unavailable{false}; ///< Disable ran: off for the rest of the session
std::atomic<bool> g_warm{false};        ///< the shadows were on once: the scene is captured
std::atomic<bool> g_raised{false};      ///< object motion's raised capacities (started on)
std::atomic<RayTracing*> g_instance{nullptr};
std::atomic<bool> g_capture_all{false};
std::atomic<float> g_cost_ms{0.0f};     ///< RayTracing::LastCostMs
std::atomic<bool> g_positions_only{false};
std::atomic<bool> g_per_draw{false};
std::atomic<u32> g_variant_events[3]{}; ///< RayTracing::VariantEvent counts since the last frame
/// Draw identities (WantsVariant) whose positions the ray tracer wants this frame, published at
/// each frame start; pipeline selection reads it on any thread.
std::mutex g_variants_mutex;
std::shared_ptr<const std::unordered_set<u64>> g_variants;

u64 VariantId(u64 vs, u64 index_base, u32 index_count, u32 instances) {
    u64 h = 0;
    const auto mix = [&](u64 v) { h ^= v + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2); };
    mix(vs); mix(index_base); mix(index_count); mix(instances);
    return h;
}

const char* Env(const char* name) {
    const char* value = std::getenv(name);
    return value && value[0] ? value : nullptr;
}
bool EnvOn(const char* name) {
    const char* value = Env(name);
    return value && value[0] == '1';
}
bool EnvOff(const char* name) {
    const char* value = Env(name);
    return value && value[0] == '0';
}
u32 EnvU32(const char* name, u32 fallback) {
    const char* value = Env(name);
    return value ? u32(std::strtoul(value, nullptr, 0)) : fallback;
}
float EnvFloat(const char* name, float fallback) {
    const char* value = Env(name);
    return value ? std::strtof(value, nullptr) : fallback;
}
std::array<float, 3> Normalize(std::array<float, 3> v) {
    const float len = std::sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (!(len > 0.0f)) {
        return {0.0f, 1.0f, 0.0f};
    }
    return {v[0] / len, v[1] / len, v[2] / len};
}
/// World direction -> view direction (the rotation rows of the 3x4 world -> view matrix).
std::array<float, 3> RotateToView(const std::array<float, 12>& view, const std::array<float, 3>& d) {
    return Normalize({view[0] * d[0] + view[1] * d[1] + view[2] * d[2],
                      view[4] * d[0] + view[5] * d[1] + view[6] * d[2],
                      view[8] * d[0] + view[9] * d[1] + view[10] * d[2]});
}
u64 Align(u64 value, u64 alignment) {
    return (value + alignment - 1) & ~(alignment - 1);
}

/// The game's shadowed directional light (DDirLightShadowed1) pixel shader.
constexpr u32 ShadowedLightPs = 0xd92266b9u;
/// The game's occlusion composite (GXRend_CompositeShadowMask, drawn with the light vertex
/// shader): mask.x = its SSAO texture's .x, mask.yz = G-buffer factors. The ambient light and
/// the directional sets take their occlusion from mask.x, the local lights from the SSAO texture
/// itself (FINDINGS 2026-12-28 "Where the game's lights take occlusion from").
constexpr u32 OcclusionCompositePs = 0xa291c498u;
/// The ambient light draw (reads the screen-space reflection and irradiance textures) and the
/// combine draw (lit diffuse + specular + emissive, then fog). FINDINGS 2026-12-28.
constexpr u32 AmbientPs = 0x3fe9e964u;
constexpr u32 CombinePs = 0x32e47788u;
/// The game's local-light shaders (points and spots, 1-8 lights a draw; 02cd8f9b: three lights,
/// not in the dumps, taken as points). They bind 208 bytes of camera constants and 144 bytes a
/// light, and multiply their sum by the occlusion (SSAO) texture's red channel.
constexpr bool IsLocalLightPs(u64 ps_hash) noexcept {
    switch (u32(ps_hash)) {
    case 0xf2531727u: case 0xd75fe2ffu: case 0xd22cbfd1u: case 0xc6edb19au: case 0xbae5454eu:
    case 0x896e7242u: case 0x7cc2c044u: case 0x370174f7u: case 0x3105494cu: case 0x186d69d5u:
    case 0x07d07cf3u: case 0x02cd8f9bu:
        return true;
    default:
        return false;
    }
}
/// The light toward which shadows are traced before the game's moon was seen (view space: above,
/// a little right and ahead).
constexpr std::array<float, 3> FallbackLight{0.25f, 0.9f, 0.35f};
/// The least |cos| between the scene constants' moon and the game's cascade light (review I2).
constexpr float MoonCascadeMin = 0.99f;
const char* const QualityNames[] = {"low", "medium", "high"};

bool IsDepthFormat(MTLPixelFormat f) {
    switch (f) {
    case MTLPixelFormatDepth16Unorm:
    case MTLPixelFormatDepth32Float:
    case MTLPixelFormatDepth32Float_Stencil8:
        return true;
    default:
        return false;
    }
}
/// A colour format with a blue channel (the mask's .z).
bool HasBlue(MTLPixelFormat f) {
    switch (f) {
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatBGRA8Unorm_sRGB:
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatBGR10A2Unorm:
    case MTLPixelFormatRG11B10Float:
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatRGBA32Float:
        return true;
    default:
        return false;
    }
}

/// Object motion's draw identity plus the occurrence of that identity in the frame.
struct DrawKey {
    Motion::Draw draw;
    u32 occurrence{};
    bool operator==(const DrawKey&) const = default;
};
struct DrawKeyHash;
/// The draw's identity without its occurrence: old occurrences of one draw share it.
u64 DrawGroup(const DrawKey& key);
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

u64 DrawGroup(const DrawKey& key) {
    return DrawKeyHash{}(DrawKey{key.draw, 0});
}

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
    static constexpr u32 Stages = 7;           ///< BLAS, TLAS, moon (or debug) trace, ambient
                                               ///< occlusion, local lights, reflections, bounce
                                               ///< light: start and end each
    static constexpr u32 SamplesPerFrame = Stages * 2;
    static constexpr u64 RetireFrames = DrawSlots + 2;

    id<MTLDevice> dev;
    id<MTLLibrary> library;
    id<MTLComputePipelineState> gather_pso, trace_pso, accum_pso, lights_pso, lit_pso, bounce_pso;
    id<MTLComputePipelineState> bounce_accum_pso, bounce_filter_pso;
    struct Composite {
        id<MTLRenderPipelineState> over, mask_replace, mask_min, ao, ao_replace;
        bool ok = false; ///< every pipeline was created
    };
    std::unordered_map<u64, Composite> composites; ///< by colour pixel format
    id<MTLBuffer> soup, scratch, records, instances, tlas_scratch;
    id<MTLBuffer> bounds; ///< per gathered draw record: its world-space bounds (RtBounds)
    id<MTLAccelerationStructure> tlas;
    id<MTLFence> fence;
    struct Target {
        id<MTLTexture> texture;
        u32 width = 0, height = 0;
    };
    Target debug_result, shadow_result;
    // The moon trace over frames (rt_accumulate; BB_RT_ACCUMULATE=0: off, BB_RT_HISTORY: the
    // frames a pixel can hold): two targets, written in turn, and the camera of the last one.
    struct History {
        Target t[2];
        u32 next = 0;       ///< the target this frame writes
        u64 frame = ~0ull;  ///< the frame that wrote the other target
        u64 area = 0;       ///< the area-change count of that frame
        std::array<float, 12> view{};
        std::array<float, 4> proj{};
        std::array<float, 2> jitter{};
    };
    History moon_history, ao_history;
    bool accumulate = true;
    float max_history = 8.0f;
    /// This frame's target of `h` and rt_accumulate's parameters (the other target as the
    /// history when it is the last frame's, of this size and area; else reset, and `fallback`
    /// fills the slot). False: no target (allocation failed).
    bool BeginHistory(History& h, u32 tw, u32 th, u32 w, u32 h_px, u32 scale, float max_count,
                      const LightDraw& in, const char* label, Scheduler& scheduler,
                      id<MTLTexture> fallback, AccumParams& accum,
                      id<MTLTexture> __strong& history_in, id<MTLTexture> __strong& history_out) {
        Target& out = h.t[h.next];
        Target& prev = h.t[h.next ^ 1];
        const bool usable = prev.texture && prev.width == tw && prev.height == th &&
                            h.frame + 1 == frame && h.area == area_changes;
        history_out = EnsureTarget(out, tw, th, label, scheduler, MTLPixelFormatRGBA16Float);
        if (!history_out) {
            return false;
        }
        history_in = usable ? prev.texture : fallback;
        accum = AccumParams{
            .proj = in.proj,
            .prev_proj = h.proj,
            .size = {float(w), float(h_px)},
            .jitter = in.jitter,
            .prev_jitter = h.jitter,
            .trace_size = {tw, th},
            .scale = scale,
            .reset = usable ? 0u : 1u,
            .depth_tol = 0.05f,
            .max_count = max_count,
            .cur_to_prev = Multiply3x4(h.view, in.inv_view),
        };
        h.view = in.view;
        h.proj = in.proj;
        h.jitter = in.jitter;
        h.frame = frame;
        h.area = area_changes;
        h.next ^= 1;
        return true;
    }
    // Ambient occlusion (BB_RT_AO=0: off; BB_RT_AO_RADIUS, _RAYS, _POWER, _STRENGTH, _HISTORY):
    // traced at the game's occlusion composite draw into its SSAO texture's red channel.
    bool ao = true, ao_done = false, ao_logged = false, ao_warned = false;
    int env_ao = -1, env_lights = -1; ///< BB_RT_AO / BB_RT_LIGHTS = 0 or 1: over the quality's
    bool ao_replace = false; ///< BB_RT_AO_REPLACE=1: in place of the game's SSAO, not times it
    float ao_radius = 1.5f, ao_power = 1.0f, ao_strength = 0.8f, ao_max_history = 12.0f;
    float env_ao_strength = -1.0f; ///< BB_RT_AO_STRENGTH, below 0: the setting
    u32 ao_rays = 1;
    Target ao_result;
    /// The scene depth the light draws sample (the shadowed light draw's, kept from the frame
    /// before: the composite draw does not bind it) and the scene's size in it.
    id<MTLTexture> scene_depth = nil;
    u32 scene_w = 0, scene_h = 0;
    // Shadows of the game's local lights (BB_RT_LIGHTS=0: off; BB_RT_LIGHTS_INNER, _SIZE,
    // _STRENGTH, _HISTORY): rt_lights before the first local-light draw of a frame.
    bool lights_on = true, lights_done = false, lights_logged = false;
    bool lights_replace = false; ///< BB_RT_LIGHTS_REPLACE=1 (a debug view with BB_RT_DEBUG=6):
                                 ///< the visibility alone in the occlusion texture
    float lights_inner = 0.35f, lights_size = 0.06f, lights_strength = 1.0f;
    float lights_max_history = 8.0f;
    /// BB_RT_LIGHTS_REACH_MIN / _MAX (debug): lights with a reach outside cast no shadow.
    float lights_reach_min = 0.0f, lights_reach_max = 0.0f;
    /// BB_RT_LIGHTS_STATIC=1: static scenery blocks a local light too (the first version;
    /// unstable: lights inside the meshes that carry them). Default: actors only.
    bool lights_static = false;
    std::vector<LocalLight> lights, lights_next;
    Target lights_result;
    History lights_history;
    id<MTLTexture> last_ao = nil; ///< debug view 6: a copy of the occlusion texture as the lights read it
    Target ao_copy;
    // Reflections and bounce light. The lit scene of the last frame (rt_lit at the game's
    // combine draw: colour, view depth), its camera, and the mean colours of its moonlit and
    // shadowed surfaces (the top mip levels of sum_lit / sum_shadow).
    bool reflect_on = false, reflect_done = false, reflect_logged = false, reflect_warned = false;
    bool lit_warned = false;
    int env_reflect = -1; ///< BB_RT_REFLECT = 0, 1 or 2 (2: in place of the game's reflection)
    bool reflect_fill = true;
    // Bounce light (BB_RT_GI=0/1; BB_RT_GI_RANGE, _STRENGTH, _HISTORY, _SCALE, _CLAMP): added to
    // the diffuse light accumulation at the light draw after the ambient draw.
    bool gi_on = false, gi_done = false, gi_logged = false;
    int env_gi = -1;
    float gi_range = 12.0f, gi_strength = 1.0f, gi_max_history = 24.0f, gi_clamp = 4.0f;
    u32 gi_scale = 4;
    void* gi_target = nullptr; ///< the ambient draw's first colour target, this frame
    Target gi_result, gi_filtered, gi_history[2];
    u32 gi_next = 0;
    u64 gi_frame = ~0ull - 1, gi_area = 0;
    std::unordered_map<u64, id<MTLRenderPipelineState>> gi_pipelines;
    id<MTLRenderPipelineState> GiPipeline(MTLPixelFormat format) {
        auto it = gi_pipelines.find(u64(format));
        if (it != gi_pipelines.end()) {
            return it->second;
        }
        MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"rt_fs_vertex"];
        d.fragmentFunction = [library newFunctionWithName:@"rt_gi"];
        MTLRenderPipelineColorAttachmentDescriptor* a = d.colorAttachments[0];
        a.pixelFormat = format;
        a.blendingEnabled = YES; // dst + src, colour only
        a.rgbBlendOperation = MTLBlendOperationAdd;
        a.sourceRGBBlendFactor = MTLBlendFactorOne;
        a.destinationRGBBlendFactor = MTLBlendFactorOne;
        a.writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
        NSError* e = nil;
        id<MTLRenderPipelineState> state = [dev newRenderPipelineStateWithDescriptor:d error:&e];
        if (!state) {
            std::printf("Ray tracing: bounce light pipeline (format %lu): %s\n",
                        (unsigned long)format, e ? e.localizedDescription.UTF8String : "failed");
        }
        gi_pipelines.emplace(u64(format), state);
        return state;
    }
    std::string ab_name;
    u64 ab_frames = 0;
    bool ab_off = false;
    float reflect_range = 80.0f, reflect_strength = 1.0f, bounce_clamp = 1e4f;
    u32 reflect_scale = 4; ///< BB_RT_REFLECT_SCALE: scene pixels per reflection ray
    Target lit, sum_lit, sum_shadow, reflect_result;
    std::array<float, 12> lit_view{};
    std::array<float, 4> lit_proj{};
    std::array<float, 2> lit_jitter{};
    u64 lit_frame = ~0ull - 1, lit_area = 0, moon_traced_frame = ~0ull;
    void* normal_tex = nullptr; ///< the shadowed light draw's image 1 (world-space normals)
    std::unordered_map<u64, id<MTLRenderPipelineState>> reflect_pipelines;
    id<MTLTexture> EnsureMipTarget(Target& t, u32 w, u32 h, const char* label,
                                   Scheduler& scheduler) {
        if (t.texture && t.width == w && t.height == h) {
            return t.texture;
        }
        if (t.texture) {
            scheduler.Finish(); // the old texture may be in flight (unretained references)
        }
        MTLTextureDescriptor* d =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                               width:w
                                                              height:h
                                                           mipmapped:YES];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |
                  MTLTextureUsageRenderTarget;
        t.texture = [dev newTextureWithDescriptor:d];
        t.width = t.texture ? w : 0;
        t.height = t.texture ? h : 0;
        t.texture.label = @(label);
        return t.texture;
    }
    id<MTLRenderPipelineState> ReflectPipeline(MTLPixelFormat format) {
        auto it = reflect_pipelines.find(u64(format));
        if (it != reflect_pipelines.end()) {
            return it->second;
        }
        MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"rt_fs_vertex"];
        d.fragmentFunction = [library newFunctionWithName:@"rt_reflect"];
        d.colorAttachments[0].pixelFormat = format;
        if (reflect_fill) {
            // Where the game's own reflection found something (its alpha) it stays; the traced
            // one fills the rest.
            MTLRenderPipelineColorAttachmentDescriptor* a = d.colorAttachments[0];
            a.blendingEnabled = YES;
            a.sourceRGBBlendFactor = MTLBlendFactorOneMinusDestinationAlpha;
            a.destinationRGBBlendFactor = MTLBlendFactorDestinationAlpha;
            a.sourceAlphaBlendFactor = MTLBlendFactorOneMinusDestinationAlpha;
            a.destinationAlphaBlendFactor = MTLBlendFactorOne;
        }
        NSError* e = nil;
        id<MTLRenderPipelineState> state = [dev newRenderPipelineStateWithDescriptor:d error:&e];
        if (!state) {
            std::printf("Ray tracing: reflection pipeline (format %lu): %s\n",
                        (unsigned long)format, e ? e.localizedDescription.UTF8String : "failed");
        }
        reflect_pipelines.emplace(u64(format), state);
        return state;
    }
    /// BB_RT_DEBUG=9 with BB_RT_VIEW_TEX=<ps hash>:<index>[:rgb|r|g|b|a[:gain[:mip]]][,...]: one
    /// input texture of a light draw, copied at that draw (the first of the frame) and shown;
    /// bounce[:gain]: the bounce light as it is added.
    /// A list is cycled, 180 frames each; ticks at the top left count the entry.
    struct View {
        u32 ps, index, channel, level;
        float gain;
    };
    static constexpr u32 ViewBounce = 1; ///< in place of a pixel shader: our bounce light
    std::vector<View> views;
    u32 view_at = 0;
    u32 view_ps = 0, view_index = 0, view_channel = 0, view_level = 0;
    float view_gain = 1.0f;
    u64 view_frame = ~0ull;
    id<MTLTexture> last_view = nil;
    /// One copy target per size and format seen, kept: recorded commands hold bare pointers.
    std::vector<id<MTLTexture>> view_textures;
    std::array<float, 2> last_view_size{};
    std::array<float, 2> last_ao_size{};
    id<MTLTexture> last_mask = nil;      ///< debug view 4: a copy of the mask as the light pass read it
    Target mask_copy;
    std::array<float, 2> last_mask_size{}; ///< its scene region in mask pixels
    RtDraw* records_mapped = nullptr;
    RtBounds* bounds_mapped = nullptr;
    MTLAccelerationStructureInstanceDescriptor* instances_mapped = nullptr;

    // Settings.
    u32 capacity = 0, mode = 0, scale = 1, capture = 2, capture_every = 0;
    u32 build_budget = 0, refit_budget = 0, refresh = 0, evict_frames = 120;
    u32 other_every = 4;      ///< BB_RT_FOLIAGE_EVERY: refit cadence of non-character draws
    // Character classification (BB_RT_CLASSIFY): a single-instance skeleton draw is a character
    // only while its model position moves (trees sway in place: wind animates their bones).
    bool classify = true;
    float char_eps = 0.01f;   ///< BB_RT_CHAR_EPS: model translation change that counts as moving
    u32 char_hold = 90;       ///< BB_RT_CHAR_HOLD: frames a draw stays a character after moving
    std::unordered_set<u32> force_foliage, force_character; ///< BB_RT_FOLIAGE_VS / _CHARACTER_VS
    struct Track {
        std::array<float, 3> a{}, b{}; ///< model translation as read, and through inv_view
        u64 seen = 0, moved_frame = 0;
        float delta = 0.0f;            ///< last per-frame change in the chosen space
        bool walked = false;           ///< has moved from its place while tracked (an actor)
    };
    std::unordered_map<DrawKey, Track, DrawKeyHash> tracks;
    std::array<float, 12> cam_cur{}, cam_prev{};
    u64 cam_frame = ~0ull;
    bool cam_moved = false;
    u64 votes_raw = 0, votes_view = 0; ///< static-looking draws per space while the camera moved
    bool per_draw = false;            ///< BB_RT_PERDRAW (default on with positions-only)
    // Time budget (BB_RT_BUDGET_MS) across builds and refits: cost = k * (built tris * weight +
    // refit tris), k learned from the BLAS timestamps of earlier frames.
    double budget_ms = 1.0, build_weight = 6.5, k_ms = 1.4e-6, ns_per_tick = 1.0;
    // Per-frame CSV (BB_RT_CSV).
    struct FrameCounters {
        double built_tris = 0, refit_tris = 0, char_refit_tris = 0, builds = 0, refits = 0,
               misses = 0, deferred = 0, nopos = 0, staggered = 0, stale = 0, over_budget = 0,
               load_frame = 0, instances = 0, want = 0, switches = 0, budget_units = 0, units = 0,
               oversize = 0, miss_new = 0, miss_waiting = 0, miss_evicted = 0, miss_moved = 0,
               too_large = 0, missing_tris = 0, blend = 0, live = 0, kept_offscreen = 0,
               pool_mib = 0, area_change = 0, kept_overlap = 0, keep_us = 0, build_us = 0,
               skipped_late = 0, omitted = 0, omitted_tris = 0, watch_tris = 0, unbounded = 0,
               kept_tris = 0, kept_box_dup = 0, kept_box_dup_tris = 0, cam[3]{}, omitted_cover = 0, kept_churn = 0;
    } fc;
    struct Row {
        u64 frame = 0;
        double unix_ms = 0;
        FrameCounters c;
        u32 events[3]{};
        float gpu[Stages]{-1.0f, -1.0f, -1.0f, -1.0f, -1.0f, -1.0f, -1.0f};
        bool waiting = false;
    };
    std::deque<Row> rows;
    FILE* csv = nullptr;
    // CSV diagnostics, only with BB_RT_WATCH_BOX=x0,y0,z0,x1,y1,z1 (world; "0,0,0,0,0,0" for the
    // omitted columns alone; costs CPU time): TLAS triangles of entries whose box meets it
    // (watch_tris); omitted = static entries drawn lately within 200 units, whose moon-swept box
    // reaches the receivers in view, that duplicate no TLAS instance nor each other, and that are
    // not in the TLAS this frame (the shadows the TLAS lacks).
    RtShaders::RtBounds watch_box = RtShaders::RtBounds::Empty();
    bool watch_set = false; ///< BB_RT_WATCH_BOX given: the omitted / watch columns are computed
    std::shared_ptr<const std::unordered_set<u64>> prev_variants;
    void WriteRows(bool all) {
        while (!rows.empty() && (all || !rows.front().waiting || frame - rows.front().frame > 120)) {
            const Row& r = rows.front();
            if (csv) {
                const auto& c = r.c;
                std::fprintf(csv,
                             "%llu,%.1f,%.3f,%.3f,%.3f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,"
                             "%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%u,%u,%u,%.0f,%.0f,%.3f,%.0f,%.0f,"
                             "%.0f,%.0f,%.0f,%.0f,%.0f,%.3f,%.0f,%.0f,%.1f,%.0f,%.0f,%.1f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f,%.1f,%.1f,%.1f,%.4f,%.0f,%.3f,%.3f,%.3f,%.3f\n",
                             (unsigned long long)r.frame, r.unix_ms, r.gpu[0], r.gpu[1], r.gpu[2],
                             c.built_tris, c.refit_tris, c.char_refit_tris, c.builds, c.refits,
                             c.misses, c.deferred, c.nopos, c.staggered, c.stale, c.over_budget,
                             c.load_frame, c.instances, c.want, c.switches, r.events[0],
                             r.events[1], r.events[2], c.budget_units, c.units, k_ms * 1e6,
                             c.oversize, c.miss_new, c.miss_waiting, c.miss_evicted, c.miss_moved,
                             c.too_large, c.missing_tris, c.blend, c.live, c.kept_offscreen,
                             c.pool_mib, c.area_change, c.kept_overlap, c.keep_us, c.build_us,
                             c.skipped_late, c.omitted, c.omitted_tris, c.watch_tris, c.unbounded,
                             c.kept_tris, c.kept_box_dup, c.kept_box_dup_tris, c.cam[0], c.cam[1], c.cam[2], c.omitted_cover, c.kept_churn,
                             r.gpu[3], r.gpu[4], r.gpu[5], r.gpu[6]);
            }
            rows.pop_front();
        }
        if (csv && frame % 60 == 0) {
            std::fflush(csv);
        }
    }
    bool log_refits = false;  ///< BB_RT_LOG_REFITS: the largest refit draws every log line
    u64 scratch_bytes = 0, pool_cap = 0;
    float range = 50.0f, bias = 0.02f, max_dist = 150.0f, flip_y = 1.0f;
    u32 oversize_every = 8;  ///< BB_RT_OVERSIZE_EVERY: one build over the budget per N frames
    u64 last_oversize = 0;
    // While the cache fills (more than fill_misses misses last frame): fill_ms instead of
    // budget_ms; an oversized build may cost up to oversize_ms.
    double fill_ms = 4.0, oversize_ms = 6.0;
    u32 fill_misses = 8;
    double prev_misses = 0;
    // The traced shadow's weight in the mask: a ramp in once the scene is built (RtFade).
    RtFade fade;
    double blend = 0.0;
    float ray_far = 400.0f, ray_per_depth = 1.0f; ///< BB_RT_SHADOW_RAY_FAR / _PER_DEPTH
    // Miss reasons.
    std::unordered_map<DrawKey, u64, DrawKeyHash> seen;      ///< last frame each key was drawn
    std::unordered_set<DrawKey, DrawKeyHash> evicted_keys;
    std::unordered_map<u64, u32> cached_base;                ///< cache entries per draw (no place)
    static u64 BaseHash(const DrawKey& key) { return DrawKeyHash{}(DrawKey{key.draw, 0}); }
    // Moon shadow. Quality (QualityFor(rt_quality), read each frame) unless overridden by
    // BB_RT_SHADOW_SCALE / BB_RT_SHADOW_RAYS / BB_RT_BUDGET_MS (0 in env_*: not set).
    bool shadow_min = false, log_light = false;
    u32 log_every = 0; ///< BB_RT_LOG_EVERY: the shadowed draw's light and camera every N frames
    u32 rays = 2, scale_shadow = 2;
    u32 env_scale = 0, env_rays = 0;
    float env_budget = -1.0f;
    int quality = -1; ///< the level last applied (log on change)
    bool quality_ao = false, quality_lights = false; ///< the effects last logged with it
    s32 mask_override = -1;
    float cone = 0.0f, depth_tol = 0.02f, strength = 1.0f;
    std::unordered_set<u64> logged_light;
    std::array<float, 3> game_light{}; ///< world direction toward the moon (cbLight set)
    u64 game_light_frame = 0;
    bool mask_warned = false, mask_logged = false;

    // Totals (RayTracing::Counters) and the cost for the overlay (last 30 timed frames).
    u64 total_builds = 0, total_refits = 0, total_traces = 0;
    std::array<float, 30> cost{};
    u32 cost_count = 0, cost_next = 0;
    bool shadows_logged = false;
    /// The shadows were on once this session: buffers allocated (Allocate), the scene captured
    /// and built from then on, also while off. Before that nothing is captured or allocated.
    bool warm = false;
    u64 allocated_bytes = 0; ///< soup, scratch, records, instances, TLAS (Allocate)

    // The cache.
    struct Entry {
        id<MTLAccelerationStructure> blas;
        u64 palette = 0;
        u64 last_used = 0, built_frame = 0;
        u32 unseen = 0; ///< frames in view but not drawn since last drawn (RtCacheEntryInfo)
        u64 bytes = 0, refit_scratch = 0;
        u32 tris = 0;
        bool refittable = false;
        u64 tlas_frame = ~0ull;       ///< the last frame it was a TLAS instance (the cap, CSV)
        u64 kept_frame = ~0ull;       ///< the last frame it was kept while undrawn (CSV churn)
        u64 distinct_frame = ~0ull;   ///< the persistent scene's last duplicate test of it
        bool distinct = true;         ///< that test's verdict (DistinctKept)
        bool character = false;       ///< drawn last as a character: not kept while off screen
        bool alpha_tested = false;    ///< its pixel shader discards (instance mask RtMaskAlpha)
        bool actor = false;           ///< skinned and has moved from its place (RtMaskActor:
                                      ///< blocks local lights)
        bool has_bounds = false;      ///< box read back from a gather
        u64 bounds_frame = 0;         ///< the frame of the gather that gave the box
        RtBounds box = RtBounds::Empty(); ///< world-space bounds
    };
    std::unordered_map<DrawKey, Entry, DrawKeyHash> cache;
    // OnFrameStart's idle eviction (kept to reuse their capacity).
    std::vector<RtCacheEntryInfo> evict_infos;
    std::vector<std::unordered_map<DrawKey, Entry, DrawKeyHash>::iterator> evict_its;
    // The persistent scene (mtl_rt_cache_policy.h): undrawn static entries near the camera stay
    // in the TLAS; eviction by area, distance and age.
    RtCachePolicy policy{0, RtCachePolicy::DefaultKeepRadius, RtCachePolicy::DefaultIdleFrames};
    float policy_radius = RtCachePolicy::DefaultKeepRadius; ///< skip the frustum test beyond it
    // Build's scratch for the overlap test (vectors: cleared, their capacity kept across frames).
    std::vector<RtShaders::RtBounds> drawn_boxes;
    std::array<float, 3> cam_pos{}; ///< the camera in world space (the last Build's inv_view)
    // CanShadowView inputs of the last Build: frustum planes, direction toward the moon (zero:
    // no moon seen lately, nothing off screen is kept), sweep length.
    float planes[6][4]{};
    float shadow_light[3]{};
    float shadow_len = 400.0f;
    RtShaders::RtBounds receivers = RtShaders::RtBounds::Empty(); ///< union of the drawn boxes
    RtShaders::RtBounds prev_receivers = RtShaders::RtBounds::Empty(); ///< the last frame's
    std::array<float, 3> prev_cam{}; ///< cam_pos at the last receivers (a jump resets them)
    bool have_prev_cam = false;
    /// BB_RT_DISTINCT_EVERY: the kept candidates' duplicate test (DistinctKept, ~0.3-1 ms with
    /// ~700 candidates) runs every N frames; in between a candidate keeps its verdict, and one
    /// without a verdict of this period is kept (a duplicate costs trace time, never a shadow).
    u32 distinct_every = 4;
    u64 phys_bytes = 0;
    bool cap_from_env = false;
    u32 no_draw_frames = 0;         ///< consecutive frames without G-buffer draws
    u32 new_keys = 0;               ///< this frame's draws with keys never seen before
    u64 area_changes = 0, last_area_change = 0;
    u64 room_failed_frame = ~0ull;  ///< MakeRoom found nothing to evict this frame
    u32 last_instances = 0, last_kept = 0, last_overlap = 0, last_candidates = 0;
    float last_keep_us = 0.0f;
    /// Ruling P: no new work on a frame after a late one (BB_RT_SKIP_LATE, BB_RT_LATE_MS).
    RtLateSkip late_skip;
    std::chrono::steady_clock::time_point last_frame_start{};
    bool skip_late = false;  ///< this frame: no capture, builds, refits or refreshes
    u64 skipped_late = 0;
    RtCacheEntryInfo Info(const Entry& e) const {
        float distance = INFINITY;
        bool shadows_view = false;
        if (e.has_bounds) {
            // To the nearest point of the box (0 inside it).
            const auto lo = e.box.Min(), hi = e.box.Max();
            float d2 = 0.0f;
            for (int c = 0; c < 3; ++c) {
                const float d = std::max({lo[c] - cam_pos[c], 0.0f, cam_pos[c] - hi[c]});
                d2 += d * d;
            }
            distance = std::sqrt(d2);
            shadows_view = e.last_used < frame && distance <= policy_radius &&
                           RtCachePolicy::CanShadowView(e.box, shadow_light, shadow_len, planes,
                                                        &receivers);
        }
        return {e.bytes, e.last_used, distance, e.character, e.last_used == frame, shadows_view,
                e.unseen};
    }
    void AreaChange() {
        policy.OnAreaChange();
        fc.area_change = 1;
        ++area_changes;
        last_area_change = frame;
    }
    u64 pool_bytes = 0;
    std::vector<std::pair<u64, id<MTLAccelerationStructure>>> retired;

    // This frame's draws (decided at Build).
    struct FrameDraw {
        DrawKey key;
        RtDraw record; ///< tri_base filled when gathered
        u32 tris = 0;  ///< per draw (all instances)
        s32 base_vertex = 0;
        void* index_buffer = nullptr;
        bool skinned = false, has_positions = false;
        u64 palette = 0;
        u64 vs = 0; ///< vertex shader hash (refit log)
        u64 variant_id = 0;    ///< WantsVariant identity
        u32 bones = 0;
        float delta = -1.0f;   ///< model translation change (classified draws), -1: unknown
        bool character = false, changing = false;
        bool actor = false; ///< Classify's `walked`
        bool alpha_tested = false; ///< DrawInput::alpha_tested
    };
    /// An entry's TLAS instance mask: alpha-tested, or opaque (and an actor).
    static u32 InstanceMask(const Entry& e) {
        return e.alpha_tested ? RtMaskAlpha : RtMaskOpaque | (e.actor ? RtMaskActor : 0u);
    }
    /// Characters (a character-size skeleton, one instance) refit every frame; other changing
    /// draws (wind-animated foliage, small palettes, instanced skinning) every other_every frames,
    /// spread over the frames by their key.
    bool RefitDue(const DrawKey& key, bool character, u64 f) const {
        if (character || other_every <= 1) {
            return true;
        }
        return (f + (DrawKeyHash{}(key) >> 7)) % other_every == 0;
    }
    bool RefitDue(const DrawKey& key, bool character) const {
        return RefitDue(key, character, frame);
    }
    /// Character or foliage (see classify); updates the draw's track.
    /// `walked`: it has moved from its place while tracked: an actor (the hunter, an enemy),
    /// not a prop or a corpse on a skeleton that never left its spot. A standing actor stays
    /// one (unlike the character class, which falls back to the slower refit cadence).
    bool Classify(const DrawKey& key, u32 vs, const float* model, const float* inv_view,
                  float& delta, bool& walked) {
        delta = -1.0f;
        walked = false;
        if (force_foliage.contains(vs)) {
            return false;
        }
        if (!classify || force_character.contains(vs) || !model) {
            walked = true;
            return true;
        }
        const std::array<float, 3> a{model[3], model[7], model[11]};
        std::array<float, 3> b = a;
        if (inv_view) {
            const float* m = inv_view;
            for (int r = 0; r < 3; ++r) {
                b[r] = m[r * 4] * a[0] + m[r * 4 + 1] * a[1] + m[r * 4 + 2] * a[2] + m[r * 4 + 3];
            }
        }
        auto [it, fresh] = tracks.try_emplace(key);
        Track& t = it->second;
        if (fresh || t.seen + 1 != frame) {
            if (fresh) {
                t.moved_frame = frame; // a character until it has held still
            }
        } else {
            const auto dist = [](const std::array<float, 3>& x, const std::array<float, 3>& y) {
                const float dx = x[0] - y[0], dy = x[1] - y[1], dz = x[2] - y[2];
                return std::sqrt(dx * dx + dy * dy + dz * dz);
            };
            const float da = dist(a, t.a), db = dist(b, t.b);
            if (cam_moved && inv_view) {
                votes_raw += da < char_eps ? 1 : 0;
                votes_view += db < char_eps ? 1 : 0;
                if (votes_raw + votes_view > (1u << 20)) {
                    votes_raw >>= 1;
                    votes_view >>= 1;
                }
            }
            t.delta = votes_view > votes_raw ? db : da;
            if (t.delta > char_eps) {
                t.moved_frame = frame;
            }
            // Moved for certain: in the chosen space once the vote is settled, in both before.
            if (votes_raw + votes_view >= 256 ? t.delta > char_eps
                                              : da > char_eps && db > char_eps) {
                t.walked = true;
            }
            delta = t.delta;
        }
        walked = t.walked;
        t.a = a;
        t.b = b;
        t.seen = frame;
        return frame - t.moved_frame <= char_hold;
    }
    std::vector<std::pair<u32, const FrameDraw*>> refit_log;
    std::vector<FrameDraw> draws;
    std::unordered_map<DrawKey, u32, DrawKeyHash> occurrences;
    std::vector<void*> gbuffer_targets;
    std::array<float, 4> build_proj{};
    u64 frame = 0;
    u32 slot = 0;
    u32 skipped_topology = 0;
    bool built = false, light_done = false, need_capture = false, capture_frame = false;
    u64 light_ps = 0;               ///< the pixel shader of this frame's shadowed draw
    bool known_ps_seen = false;     ///< the game's DDirLightShadowed1 shader seen once
    bool moon_reject_logged = false, no_moon_logged = false, several_logged = false;
    u64 moon_reject_frame = 0;
    bool traced_debug = false;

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
        std::vector<DrawKey> bounds_keys; ///< the cache key of each gathered record
        u64 frame = 0;                    ///< the frame that gathered them
    };
    std::array<Slot, DrawSlots> slots;

    // Timing: per frame up to six timestamps; each sampled command buffer's completion counts.
    std::unique_ptr<Metal::TimestampBuffer> timestamps;
    struct TimingSlot {
        std::atomic<u32> done{0};
        u32 expected = 0;
        bool pending = false;
        bool stage[Stages]{};
        u64 frame = 0;
        double units = 0; ///< budget cost units of the frame's builds and refits
    };
    std::array<TimingSlot, TimingSlots> timing;
    u32 timing_next = 0;
    TimingSlot* frame_timing = nullptr; ///< this frame's, null: not timed
    u32 frame_timing_index = 0;

    // Per-frame statistics, accumulated since the last log line.
    struct Stats {
        double draws = 0, instances = 0, instance_tris = 0, skipped = 0, deferred = 0, hits = 0,
               misses = 0, stale = 0, nopos = 0, built_tris = 0, builds = 0, refit_tris = 0,
               refits = 0, refreshed = 0, evicted = 0, failed = 0, positions = 0, captures = 0,
               shadow_frames = 0, game_light = 0, refit_char_tris = 0, refit_other_tris = 0,
               staggered = 0, characters = 0, foliage = 0, variant_ids = 0, kept = 0,
               moon_rejected = 0, no_moon = 0, several = 0;
    } stats;
    u64 acc_frames = 0, acc_timed = 0;
    double acc_ticks[Stages]{};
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
        evicted_keys.insert(it->first);
        if (auto b = cached_base.find(BaseHash(it->first)); b != cached_base.end() && --b->second == 0) {
            cached_base.erase(b);
        }
        cache.erase(it);
        stats.evicted += 1;
    }
    /// Frees pool space for `bytes` by evicting entries not drawn this frame in the policy's
    /// order (old area, not kept, then kept; oldest first), with 1/16 of the cap as slack so the
    /// next builds fit too. False when that is not enough.
    bool MakeRoom(u64 bytes) {
        if (pool_bytes + bytes <= pool_cap) {
            return true;
        }
        if (room_failed_frame == frame) {
            return false; // nothing left to evict this frame
        }
        std::vector<RtCacheEntryInfo> infos;
        std::vector<std::unordered_map<DrawKey, Entry, DrawKeyHash>::iterator> its;
        infos.reserve(cache.size());
        its.reserve(cache.size());
        for (auto it = cache.begin(); it != cache.end(); ++it) {
            infos.push_back(Info(it->second));
            its.push_back(it);
        }
        for (const size_t i : policy.EvictionOrder(infos, bytes + pool_cap / 16)) {
            Evict(its[i]);
        }
        if (pool_bytes + bytes > pool_cap) {
            room_failed_frame = frame;
            return false;
        }
        return true;
    }
    /// A completed slot's bounds: the centre of each gathered entry (unless a later gather
    /// gave it already).
    void ReadBounds(Slot& slot) {
        for (size_t i = 0; i < slot.bounds_keys.size(); ++i) {
            const RtBounds& b = bounds_mapped[u64(&slot - slots.data()) * MaxDraws + i];
            const auto it = cache.find(slot.bounds_keys[i]);
            if (it == cache.end() || !b.Valid() || it->second.bounds_frame > slot.frame) {
                continue;
            }
            const auto lo = b.Min(), hi = b.Max();
            if (std::isfinite(lo[0]) && std::isfinite(lo[1]) && std::isfinite(lo[2]) &&
                std::isfinite(hi[0]) && std::isfinite(hi[1]) && std::isfinite(hi[2])) {
                it->second.box = b;
                it->second.has_bounds = true;
                it->second.bounds_frame = slot.frame;
            }
        }
        slot.bounds_keys.clear();
    }
    const Composite& CompositePipelines(MTLPixelFormat format);
    id<MTLTexture> EnsureTarget(Target& t, u32 w, u32 h, const char* label, Scheduler& scheduler,
                                MTLPixelFormat format = MTLPixelFormatRG16Float);
    /// The light toward which shadows are traced, in this frame's view space: the game's moon
    /// when a directional light draw gave it lately, else a fixed view-space direction.
    std::array<float, 3> ViewLight(const std::array<float, 12>& view) const {
        if (game_light_frame && game_light_frame + 2 >= frame) {
            return RotateToView(view, game_light);
        }
        return Normalize(FallbackLight);
    }
    /// This frame's quality: the table entry for rt_quality, then the debug overrides.
    void ApplyQuality() {
        const int level = std::clamp(BbSettings::Get().rt_quality.load(std::memory_order_relaxed),
                                     int(BbSettings::RtLow), int(BbSettings::RtHigh));
        const RtQuality q = QualityFor(level);
        scale_shadow = env_scale ? env_scale : q.scale;
        rays = env_rays ? env_rays : q.rays;
        budget_ms = env_budget >= 0.0f ? env_budget : q.budget_ms;
        // The player's switches (auto: the level's own choice), then the debug overrides.
        const auto& settings = BbSettings::Get();
        ao = env_ao >= 0 ? env_ao != 0
                         : BbSettings::ResolveRtEffect(
                               settings.rt_ao.load(std::memory_order_relaxed), level);
        lights_on = env_lights >= 0 ? env_lights != 0
                                    : BbSettings::ResolveRtEffect(
                                          settings.rt_lights.load(std::memory_order_relaxed),
                                          level);
        if (env_ao_strength < 0.0f) {
            ao_strength =
                std::clamp(settings.rt_ao_strength.load(std::memory_order_relaxed), 0.0f, 1.0f);
        }
        const bool want_ao = ao, want_lights = lights_on; // before the A/B below, for the log
        reflect_on = env_reflect > 0; // an experiment too
        gi_on = env_gi > 0; // an experiment: in no quality level (FINDINGS 2026-12-28)
        // BB_RT_AB=<ao|lights|reflect>:<frames>: that effect off and on in turns (a like for
        // like comparison within one run; a log line at each change).
        if (ab_frames) {
            const bool off = ((frame / ab_frames) & 1) != 0;
            if (off != ab_off) {
                ab_off = off;
                std::printf("Ray tracing: A/B %s %s at frame %llu\n", ab_name.c_str(),
                            off ? "off" : "on", (unsigned long long)frame);
                std::fflush(stdout);
            }
            if (off) {
                (ab_name == "ao" ? ao : ab_name == "lights" ? lights_on
                 : ab_name == "gi" ? gi_on : reflect_on) = false;
            }
        }
        if (level != quality || want_ao != quality_ao || want_lights != quality_lights) {
            quality = level;
            quality_ao = want_ao;
            quality_lights = want_lights;
            std::printf("Ray tracing: quality %s (traces at 1/%u resolution, %u moon ray(s), "
                        "ambient occlusion %s, local-light shadows %s, bounce light %s, build "
                        "budget %.2f ms%s)\n",
                        QualityNames[level], scale_shadow, rays, want_ao ? "on" : "off",
                        want_lights ? "on" : "off", gi_on ? "on" : "off", budget_ms,
                        env_scale || env_rays || env_budget >= 0.0f
                            ? "; BB_RT_SHADOW_SCALE/_RAYS/BB_RT_BUDGET_MS override the table"
                            : "");
        }
    }
    void AddCost(float ms) {
        cost[cost_next] = ms;
        cost_next = (cost_next + 1) % u32(cost.size());
        cost_count = std::min<u32>(cost_count + 1, u32(cost.size()));
        float sum = 0.0f;
        for (u32 i = 0; i < cost_count; ++i) {
            sum += cost[i];
        }
        g_cost_ms.store(sum / float(cost_count), std::memory_order_relaxed);
    }
};

const RayTracing::Impl::Composite& RayTracing::Impl::CompositePipelines(MTLPixelFormat format) {
    auto it = composites.find(u64(format));
    if (it != composites.end()) {
        return it->second;
    }
    // 0: the debug view's composite (over), 1: the mask (replace), 2: the mask (min), 3: the
    // ambient occlusion (red, multiplied with the game's), 4: the same, replacing it.
    Composite c{};
    c.ok = true;
    for (int m = 0; m < 5; ++m) {
        MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [library newFunctionWithName:@"rt_fs_vertex"];
        d.fragmentFunction = [library newFunctionWithName:m == 0   ? @"rt_composite"
                                                          : m == 3 ? @"rt_ao"
                                                          : m == 4 ? @"rt_ao_replace"
                                                                   : @"rt_mask"];
        MTLRenderPipelineColorAttachmentDescriptor* a = d.colorAttachments[0];
        a.pixelFormat = format;
        a.blendingEnabled = YES;
        a.rgbBlendOperation = MTLBlendOperationAdd;
        a.alphaBlendOperation = MTLBlendOperationAdd;
        a.sourceAlphaBlendFactor = MTLBlendFactorZero;
        a.destinationAlphaBlendFactor = MTLBlendFactorOne;
        if (m == 0) {
            // RGB only: the scene colour's alpha carries data for the post.
            a.writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
            // over: src * a + dst * (1 - a)
            a.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            a.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        } else {
            // The mask's blue channel (.z, cascade shadow) only; .x SSAO and .w stay.
            // (3, 4: the occlusion texture's red channel, .x; its .yzw hold a packed depth.)
            a.writeMask = m >= 3 ? MTLColorWriteMaskRed : MTLColorWriteMaskBlue;
            if (m == 3) { // dst * src
                a.sourceRGBBlendFactor = MTLBlendFactorZero;
                a.destinationRGBBlendFactor = MTLBlendFactorSourceColor;
            } else if (m == 1 || m == 4) { // replace by the fragment's alpha (strength x the share not deferred
                          // to the game's value by alpha-tested occluders): src * a + dst * (1 - a)
                a.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
                a.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            } else { // min(game cascade, traced)
                a.rgbBlendOperation = MTLBlendOperationMin;
                a.sourceRGBBlendFactor = MTLBlendFactorOne;
                a.destinationRGBBlendFactor = MTLBlendFactorOne;
            }
        }
        NSError* error = nil;
        id<MTLRenderPipelineState> state = [dev newRenderPipelineStateWithDescriptor:d error:&error];
        if (!state) {
            std::printf("Ray tracing: composite pipeline %d for format %lu: %s\n", m,
                        (unsigned long)format, error ? error.localizedDescription.UTF8String : "?");
            c.ok = false;
        }
        (m == 0 ? c.over : m == 1 ? c.mask_replace : m == 2 ? c.mask_min : m == 3 ? c.ao
                                                                              : c.ao_replace) =
            state;
    }
    return composites.emplace(u64(format), c).first->second;
}

id<MTLTexture> RayTracing::Impl::EnsureTarget(Target& t, u32 w, u32 h, const char* label,
                                              Scheduler& scheduler, MTLPixelFormat format) {
    if (t.texture && t.width == w && t.height == h) {
        return t.texture;
    }
    if (t.texture) {
        scheduler.Finish(); // the old texture may be in flight (unretained references)
    }
    MTLTextureDescriptor* d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                           width:w
                                                          height:h
                                                       mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    t.texture = [dev newTextureWithDescriptor:d];
    if (!t.texture) {
        t.width = t.height = 0;
        return nil;
    }
    t.texture.label = @(label);
    t.width = w;
    t.height = h;
    std::printf("Ray tracing: %s target %ux%u\n", label, w, h);
    return t.texture;
}

bool RayTracing::Active() noexcept {
    return g_created.load(std::memory_order_relaxed) &&
           !g_unavailable.load(std::memory_order_relaxed);
}

bool RayTracing::Unavailable() noexcept {
    return g_unavailable.load(std::memory_order_relaxed);
}

RayTracing* RayTracing::Instance() noexcept {
    return Active() ? g_instance.load(std::memory_order_relaxed) : nullptr;
}

// The pipeline-side flags stay as created for the session (a failure stops the ray tracer's
// wants, never the pipelines' kind mid-session).
bool RayTracing::PositionsOnly() noexcept {
    return g_created.load(std::memory_order_relaxed) &&
           g_positions_only.load(std::memory_order_relaxed);
}

bool RayTracing::PerDrawVariants() noexcept {
    return g_created.load(std::memory_order_relaxed) &&
           g_per_draw.load(std::memory_order_relaxed);
}

bool RayTracing::WantsVariant(u64 vs, u64 index_base, u32 index_count, u32 instances) {
    if (g_unavailable.load(std::memory_order_relaxed)) {
        return false;
    }
    if (g_capture_all.load(std::memory_order_relaxed)) {
        return true;
    }
    std::shared_ptr<const std::unordered_set<u64>> set;
    {
        std::scoped_lock lock{g_variants_mutex};
        set = g_variants;
    }
    return set && set->contains(VariantId(vs, index_base, index_count, instances));
}

bool RayTracing::Capturing() noexcept {
    return Active() && g_warm.load(std::memory_order_relaxed);
}

bool RayTracing::CaptureAll() noexcept {
    return Active() && g_capture_all.load(std::memory_order_relaxed);
}

void RayTracing::ToggleShadows() noexcept {
    SetShadows(!ShadowsOn());
}

void RayTracing::SetShadows(bool on) noexcept {
    if (on && !Active()) {
        return; // not created, or off for the session
    }
    auto& live = BbSettings::Get().rt_live;
    live.store(on, std::memory_order_relaxed);
    // A Disable racing this call set Unavailable() before clearing rt_live: clear it again so
    // "on" never outlives "unavailable".
    if (on && Unavailable()) {
        live.store(false, std::memory_order_relaxed);
    }
}

bool RayTracing::ShadowsOn() noexcept {
    return BbSettings::Get().rt_live.load(std::memory_order_relaxed);
}

float RayTracing::LastCostMs() noexcept {
    return g_cost_ms.load(std::memory_order_relaxed);
}

RayTracing::Counters RayTracing::GetCounters() const noexcept {
    if (!impl) {
        return {};
    }
    return {.builds = impl->total_builds,
            .refits = impl->total_refits,
            .traces = impl->total_traces,
            .cached = u32(impl->cache.size()),
            .pool_bytes = impl->pool_bytes,
            .allocated_bytes = impl->allocated_bytes,
            .pool_cap = impl->pool_cap,
            .instances = impl->last_instances,
            .kept = impl->last_kept,
            .kept_overlap = impl->last_overlap,
            .keep_candidates = impl->last_candidates,
            .keep_us = impl->last_keep_us,
            .area_changes = impl->area_changes,
            .skipped_late = impl->skipped_late};
}

static bool DefaultCapacities() {
    const char* cap = Env("BB_RT_CAP");
    return cap && std::strcmp(cap, "default") == 0;
}

u32 RayTracing::PositionsPerFrame(u32 normal) {
    return Active() && g_raised.load() && !DefaultCapacities()
               ? std::max(normal, EnvU32("BB_RT_POSITIONS", 8u << 20))
               : normal;
}

u32 RayTracing::ParamsPerFrame(u32 normal) {
    return Active() && g_raised.load() && !DefaultCapacities() ? std::max(normal, 32768u)
                                                               : normal;
}

RayTracing::RayTracing(Metal::Device& device_, Scheduler& scheduler_)
    : device{device_}, scheduler{scheduler_} {
    auto& settings = BbSettings::Get();
    settings.rt_live = false;
    id<MTLDevice> dev = device.GetImpl().device;
    const bool hardware = [dev supportsRaytracing];
    const bool apple9 = [dev supportsFamily:MTLGPUFamilyApple9];
    BbSettings::RtSupport support = BbSettings::ClassifyRtChip(device.Name(), apple9);
    // BB_RT_FORCE=1 (debug): an older GPU with Metal ray tracing but no hardware for it.
    const bool forced = hardware && !apple9 && EnvOn("BB_RT_FORCE");
    if (forced) {
        support = BbSettings::RtSupport::Offered;
    }
    if (!hardware) {
        support = BbSettings::RtSupport::Unsupported;
    }
    settings.rt_support = int(support);
    if (support == BbSettings::RtSupport::Unsupported) {
        std::printf("Ray tracing: not available (%s: hardware ray tracing needs an M3 or newer; "
                    "BB_RT_FORCE=1 runs it anyway where Metal can trace)\n",
                    device.Name().c_str());
        return;
    }
    const int start_choice = settings.ray_tracing.load();
    const bool start = BbSettings::ResolveRtStart(start_choice, support);

    impl = std::make_unique<Impl>();
    Impl& s = *impl;
    s.dev = dev;
    const auto fail = [&](const char* reason) {
        Disable(reason);
        impl.reset();
    };

    s.capacity = std::clamp(EnvU32("BB_RT_TRIANGLES", 4u << 20), 1024u, 64u << 20);
    s.build_budget = EnvU32("BB_RT_BUILD_BUDGET", 250000);
    s.refit_budget = EnvU32("BB_RT_REFIT_BUDGET", 2u << 20);
    s.refresh = EnvU32("BB_RT_REFRESH", 0);
    s.evict_frames = std::max(EnvU32("BB_RT_EVICT_FRAMES", 120), 2u);
    s.scratch_bytes = u64(std::max(EnvU32("BB_RT_SCRATCH_MB", 256), 16u)) << 20;
    // The BLAS pool: min(1536 MiB, 4% of physical memory); BB_RT_BLAS_MB (debug) overrides.
    s.phys_bytes = u64([NSProcessInfo processInfo].physicalMemory);
    s.cap_from_env = Env("BB_RT_BLAS_MB") != nullptr;
    s.pool_cap = s.cap_from_env ? u64(std::max(EnvU32("BB_RT_BLAS_MB", 768), 64u)) << 20
                                : RtPoolCap(s.phys_bytes);
    s.policy_radius = std::max(EnvFloat("BB_RT_KEEP_RADIUS", RtCachePolicy::DefaultKeepRadius), 0.0f);
    s.distinct_every = std::max(EnvU32("BB_RT_DISTINCT_EVERY", 4), 1u);
    s.policy = RtCachePolicy(s.pool_cap, s.policy_radius,
                             EnvU32("BB_RT_KEEP_FRAMES", RtCachePolicy::DefaultIdleFrames),
                             s.evict_frames,
                             EnvU32("BB_RT_KEEP_MAX", u32(RtCachePolicy::DefaultKeepMax)));
    s.capture = std::min(EnvU32("BB_RT_CAPTURE", 2), 2u);
    s.other_every = std::max(EnvU32("BB_RT_FOLIAGE_EVERY", 4), 1u);
    s.classify = !EnvOff("BB_RT_CLASSIFY");
    // Quality overrides (debug): when set they replace the table's values.
    if (Env("BB_RT_BUDGET_MS")) {
        s.env_budget = std::max(0.0f, EnvFloat("BB_RT_BUDGET_MS", 1.0f));
    }
    if (Env("BB_RT_SHADOW_SCALE")) {
        s.env_scale = std::clamp(EnvU32("BB_RT_SHADOW_SCALE", 2), 1u, 4u);
    }
    if (Env("BB_RT_SHADOW_RAYS")) {
        s.env_rays = std::clamp(EnvU32("BB_RT_SHADOW_RAYS", 2), 1u, 16u);
    }
    // The effects' switches (0/1, over the quality level's), before the level is first applied.
    s.env_lights = Env("BB_RT_LIGHTS") ? (EnvOff("BB_RT_LIGHTS") ? 0 : 1) : -1;
    s.env_reflect = Env("BB_RT_REFLECT") ? (EnvOff("BB_RT_REFLECT") ? 0 : 1) : -1;
    s.env_gi = Env("BB_RT_GI") ? (EnvOff("BB_RT_GI") ? 0 : 1) : -1;
    s.env_ao = Env("BB_RT_AO") ? (EnvOff("BB_RT_AO") ? 0 : 1) : -1;
    s.ApplyQuality();
    s.build_weight = std::max(0.1f, EnvFloat("BB_RT_BUILD_WEIGHT", 6.5f));
    if (const char* w = Env("BB_RT_WATCH_BOX")) {
        s.watch_set = true;
        float v[6];
        if (std::sscanf(w, "%f,%f,%f,%f,%f,%f", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5]) == 6) {
            s.watch_box = RtShaders::RtBounds::FromBox({v[0], v[1], v[2]}, {v[3], v[4], v[5]});
        }
    }
    if (const char* path = Env("BB_RT_CSV")) {
        s.csv = std::fopen(path, "w");
        if (s.csv) {
            std::fprintf(s.csv,
                         "rt_frame,unix_ms,blas_ms,tlas_ms,trace_ms,built_tris,refit_tris,"
                         "char_refit_tris,builds,refits,misses,deferred,nopos,staggered,stale,"
                         "over_budget,load_frame,instances,want,switches,variant_compiles,"
                         "warm_compiles,fallbacks,budget_units,units,k_ns_per_unit,oversize,"
                         "miss_new,miss_waiting,miss_evicted,miss_moved,too_large,missing_tris,"
                         "blend,live,kept_offscreen,pool_mib,area_change,kept_overlap,keep_us,build_us,skipped_late,"
                         "omitted,omitted_tris,watch_tris,unbounded,kept_tris,kept_box_dup,kept_box_dup_tris,cam_x,cam_y,cam_z,omitted_cover,kept_churn,ao_ms,lights_ms,reflect_ms,gi_ms\n");
            std::printf("Ray tracing: per-frame CSV %s\n", path);
        } else {
            std::printf("Ray tracing: cannot write %s\n", path);
        }
    }
    s.char_eps = EnvFloat("BB_RT_CHAR_EPS", 0.01f);
    s.char_hold = EnvU32("BB_RT_CHAR_HOLD", 90);
    const auto parse_list = [](const char* name, std::unordered_set<u32>& out) {
        if (const char* value = Env(name)) {
            std::string list = value;
            size_t pos = 0;
            while (pos < list.size()) {
                const size_t end = std::min(list.find(',', pos), list.size());
                const std::string item = list.substr(pos, end - pos);
                if (!item.empty()) {
                    out.insert(u32(std::strtoul(item.c_str(), nullptr, 16)));
                }
                pos = end + 1;
            }
        }
    };
    parse_list("BB_RT_FOLIAGE_VS", s.force_foliage);
    parse_list("BB_RT_CHARACTER_VS", s.force_character);
    s.log_refits = EnvOn("BB_RT_LOG_REFITS");
    g_positions_only.store(!settings.object_motion && !EnvOn("BB_RT_VECTORS"));
    s.capture_every = EnvU32("BB_RT_CAPTURE_EVERY", 0);
    s.per_draw = s.capture == 2 && g_positions_only.load() && !EnvOff("BB_RT_PERDRAW");
    g_per_draw.store(s.per_draw);
    // BB_RT_DEBUG=1: the primary-ray distance view over the scene while the shadows are on;
    // instead of the scene (before the upscaler and the post, so colours are approximate):
    // 3: the moon trace's raw visibility (trace resolution, no filter; red: deferred to the game);
    // 4: the shadow mask's blue channel as the light pass read it (the game's cascade value
    // where nothing was traced: BB_RT_SHADOW_STRENGTH=0 shows the game's alone);
    // 5: the nearest opaque occluder toward the moon (red < 1, yellow < 10, green < 50, blue
    // farther; white lit, black facing away);
    // 7: the TLAS against the depth: primary ray hit vs the depth's distance (green within 2 %,
    // red nearer, yellow farther, blue miss, grey sky).
    s.mode = EnvU32("BB_RT_DEBUG", 0);
    if (s.mode != 1 && s.mode != 3 && s.mode != 4 && s.mode != 5 && s.mode != 6 &&
        s.mode != 7 && s.mode != 9) {
        s.mode = 0;
    }
    if (const char* v = Env("BB_RT_VIEW_TEX")) {
        std::string list = v;
        for (size_t at = 0; at < list.size();) {
            const size_t end = std::min(list.find(',', at), list.size());
            const std::string item = list.substr(at, end - at);
            at = end + 1;
            char channel[8] = "rgb";
            unsigned hash = 0, index = 0, level = 0;
            float gain = 1.0f;
            if (item.rfind("bounce", 0) == 0) { // bounce[:gain]: the bounce light as added
                std::sscanf(item.c_str(), "bounce:%f", &gain);
                s.views.push_back({Impl::ViewBounce, 0, 0, 0, gain});
                continue;
            }
            std::sscanf(item.c_str(), "%x:%u:%7[a-z]:%f:%u", &hash, &index, channel, &gain, &level);
            s.views.push_back({hash, index,
                               !std::strcmp(channel, "r")   ? 1u
                               : !std::strcmp(channel, "g") ? 2u
                               : !std::strcmp(channel, "b") ? 3u
                               : !std::strcmp(channel, "a") ? 4u
                                                            : 0u,
                               level, gain});
        }
    }
    s.scale = std::clamp(EnvU32("BB_RT_SCALE", 1), 1u, 4u);
    s.range = std::max(EnvFloat("BB_RT_RANGE", 50.0f), 1e-3f);
    s.bias = EnvFloat("BB_RT_BIAS", 0.02f);
    s.max_dist = std::max(EnvFloat("BB_RT_SHADOW_RAY", EnvFloat("BB_RT_SHADOW_MAX", 150.0f)), 1e-3f);
    s.oversize_every = EnvU32("BB_RT_OVERSIZE_EVERY", 8);
    s.fill_ms = std::max(0.0f, EnvFloat("BB_RT_FILL_MS", 4.0f));
    // Late-frame skip: over BB_RT_LATE_FACTOR (1.3) x the usual interval between frame starts,
    // or over a fixed BB_RT_LATE_MS; BB_RT_SKIP_LATE=0: off.
    s.late_skip.late_ms = EnvU32("BB_RT_SKIP_LATE", 1) ? std::max(0.0f, EnvFloat("BB_RT_LATE_MS", 0.0f))
                                                       : 0.0;
    s.late_skip.factor = EnvU32("BB_RT_SKIP_LATE", 1)
                             ? std::max(0.0f, EnvFloat("BB_RT_LATE_FACTOR", 1.3f))
                             : 0.0;
    s.oversize_ms = std::max(0.0f, EnvFloat("BB_RT_OVERSIZE_MS", 6.0f));
    s.fill_misses = EnvU32("BB_RT_FILL_MISSES", 8);
    s.ray_far = EnvFloat("BB_RT_SHADOW_RAY_FAR", 400.0f);
    s.ray_per_depth = EnvFloat("BB_RT_SHADOW_RAY_PER_DEPTH", 1.0f);
    s.flip_y = EnvOn("BB_RT_FLIP_Y") ? -1.0f : 1.0f;
    // The moon's disc: 1.5 degrees across by default (angular radius 0.75 degrees).
    s.cone = std::tan(std::clamp(EnvFloat("BB_RT_SHADOW_DISC", 1.5f), 0.0f, 20.0f) * 0.5f *
                      3.14159265f / 180.0f);
    s.depth_tol = std::max(EnvFloat("BB_RT_SHADOW_DEPTH_TOL", 0.02f), 0.0f);
    s.strength = std::clamp(EnvFloat("BB_RT_SHADOW_STRENGTH", 1.0f), 0.0f, 1.0f);
    // The darker of the game's own shadow and the traced one (BB_RT_SHADOW_MIN=0: the traced one
    // replaces the game's, the default until 2026-12-28; FINDINGS "the game's own static
    // shadow").
    s.shadow_min = !EnvOff("BB_RT_SHADOW_MIN");
    s.accumulate = !EnvOff("BB_RT_ACCUMULATE");
    s.max_history = std::clamp(EnvFloat("BB_RT_HISTORY", 8.0f), 1.0f, 64.0f);
    // Reflections (BB_RT_REFLECT=1: where the game's own found nothing, 2: in their place;
    // BB_RT_REFLECT_RANGE: ray length, _STRENGTH, _SCALE) and bounce light (BB_RT_GI=1): both
    // experiments, off without their switch.
    s.reflect_fill = EnvU32("BB_RT_REFLECT", 1) != 2;
    s.reflect_range = std::max(EnvFloat("BB_RT_REFLECT_RANGE", 80.0f), 0.1f);
    s.reflect_scale = std::clamp(EnvU32("BB_RT_REFLECT_SCALE", 4), 1u, 8u);
    s.gi_range = std::max(EnvFloat("BB_RT_GI_RANGE", 12.0f), 0.1f);
    s.gi_strength = std::max(EnvFloat("BB_RT_GI_STRENGTH", 1.0f), 0.0f);
    s.gi_max_history = std::max(EnvFloat("BB_RT_GI_HISTORY", 24.0f), 1.0f);
    s.gi_clamp = std::max(EnvFloat("BB_RT_GI_CLAMP", 4.0f), 0.1f);
    s.gi_scale = std::clamp(EnvU32("BB_RT_GI_SCALE", 4), 1u, 8u);
    if (const char* ab = Env("BB_RT_AB")) {
        const std::string v = ab;
        const size_t colon = v.find(':');
        s.ab_name = v.substr(0, colon);
        s.ab_frames = colon == std::string::npos ? 240 : std::strtoull(v.c_str() + colon + 1, nullptr, 10);
    }
    s.reflect_strength = std::clamp(EnvFloat("BB_RT_REFLECT_STRENGTH", 1.0f), 0.0f, 1.0f);
    s.lights_replace = EnvOn("BB_RT_LIGHTS_REPLACE");
    s.lights_inner = std::clamp(EnvFloat("BB_RT_LIGHTS_INNER", 0.35f), 0.0f, 10.0f);
    s.lights_size = std::clamp(EnvFloat("BB_RT_LIGHTS_SIZE", 0.06f), 0.0f, 2.0f);
    s.lights_strength = std::clamp(EnvFloat("BB_RT_LIGHTS_STRENGTH", 1.0f), 0.0f, 1.0f);
    s.lights_max_history = std::clamp(EnvFloat("BB_RT_LIGHTS_HISTORY", 8.0f), 1.0f, 64.0f);
    s.lights_reach_min = EnvFloat("BB_RT_LIGHTS_REACH_MIN", 0.0f);
    s.lights_reach_max = EnvFloat("BB_RT_LIGHTS_REACH_MAX", 0.0f);
    s.lights_static = EnvOn("BB_RT_LIGHTS_STATIC");
    s.ao_replace = EnvOn("BB_RT_AO_REPLACE");
    s.ao_radius = std::clamp(EnvFloat("BB_RT_AO_RADIUS", 1.5f), 0.05f, 50.0f);
    s.ao_rays = std::clamp(EnvU32("BB_RT_AO_RAYS", 1), 1u, 8u);
    s.ao_power = std::clamp(EnvFloat("BB_RT_AO_POWER", 1.0f), 0.1f, 8.0f);
    // BB_RT_AO_STRENGTH goes over the setting (ray_tracing_ao_strength, read each frame).
    s.env_ao_strength = Env("BB_RT_AO_STRENGTH")
                            ? std::clamp(EnvFloat("BB_RT_AO_STRENGTH", 0.8f), 0.0f, 1.0f)
                            : -1.0f;
    if (s.env_ao_strength >= 0.0f) {
        s.ao_strength = s.env_ao_strength;
    }
    s.ao_max_history = std::clamp(EnvFloat("BB_RT_AO_HISTORY", 12.0f), 1.0f, 64.0f);
    s.mask_override = Env("BB_RT_SHADOW_MASK") ? s32(EnvU32("BB_RT_SHADOW_MASK", 0)) : -1;
    s.log_light = EnvOn("BB_RT_LOG_LIGHT");
    s.log_every = EnvU32("BB_RT_LOG_EVERY", 0);

    @autoreleasepool {
        MTLCompileOptions* options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_1;
        options.mathMode = MTLMathModeSafe; // NaN/finite tests must not be folded
        NSError* error = nil;
        s.library = [s.dev newLibraryWithSource:@(kSource) options:options error:&error];
        if (!s.library) {
            std::printf("Ray tracing: kernels do not compile: %s\n",
                        error ? error.localizedDescription.UTF8String : "?");
            fail("kernels do not compile");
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
        s.gather_pso = pso("rt_gather");
        s.trace_pso = pso("rt_trace");
        s.accum_pso = pso("rt_accumulate");
        s.lights_pso = pso("rt_lights");
        s.lit_pso = pso("rt_lit");
        s.bounce_pso = pso("rt_bounce");
        s.bounce_accum_pso = pso("rt_bounce_accum");
        s.bounce_filter_pso = pso("rt_bounce_filter");
        if (!s.gather_pso || !s.trace_pso || !s.accum_pso || !s.lights_pso || !s.lit_pso ||
            !s.bounce_pso || !s.bounce_accum_pso || !s.bounce_filter_pso) {
            fail("pipeline creation failed");
            return;
        }

    }
    enabled = true;
    g_instance.store(this);
    g_created.store(true);
    g_raised.store(start); // object motion's raised capacities only when starting on
    settings.rt_live = start;
    s.shadows_logged = start;

    static constexpr const char* support_names[] = {"unsupported", "offered", "recommended"};
    std::printf("Ray tracing: %s (%s%s): shadows %s at start (ray_tracing=%s), quality %s; "
                "F10 or the overlay switch it live\n",
                device.Name().c_str(), support_names[int(support)],
                forced ? ", forced without Apple9 (BB_RT_FORCE=1)" : "", start ? "on" : "off",
                start_choice == BbSettings::RtOn    ? "on"
                : start_choice == BbSettings::RtOff ? "off"
                                                    : "auto",
                QualityNames[s.quality]);
    std::printf("Ray tracing: capture %s%s; BLAS cache: pool cap %llu MB (%s), undrawn static "
                "entries kept in the TLAS within %.0f units (BB_RT_KEEP_RADIUS; 0: persistent scene "
                "off) until in view yet undrawn for %u frames, when their shadow can "
                "reach a receiver in view and they duplicate no newer occurrence of their draw (the %zu "
                "with the largest shadow coverage; duplicate test every %u frames), others "
                "evicted after "
                "%u frames; soup %u tris (%.0f MB), scratch %llu MB, TLAS %u instances (allocated, "
                "and the scene captured, from the first time the shadows are on); debug view %u\n",
                s.capture == 0   ? "every draw every frame"
                : s.capture == 1 ? "on demand, motion variants always"
                                 : "on demand",
                s.capture_every ? " + periodic" : "", (unsigned long long)(s.pool_cap >> 20),
                s.cap_from_env ? "BB_RT_BLAS_MB"
                               : (std::string("min(1536 MB, 4% of ") +
                                  std::to_string(s.phys_bytes >> 30) + " GB)")
                                     .c_str(),
                double(EnvFloat("BB_RT_KEEP_RADIUS", RtCachePolicy::DefaultKeepRadius)),
                EnvU32("BB_RT_KEEP_FRAMES", RtCachePolicy::DefaultIdleFrames),
                s.policy.KeepMax(), s.distinct_every, s.evict_frames,
                s.capacity, s.capacity * 36.0 / 1048576.0,
                (unsigned long long)(s.scratch_bytes >> 20), Impl::MaxInstances, s.mode);
    std::printf("Ray tracing: moon shadow from the scene constants, checked against the game's cascade (%.2f degree disc, %s strength "
                "%.2f, filter depth step %.3f); shadow rays %.0f units near, x%.2f of the view "
                "depth up to %.0f far, bias %.3f\n",
                2.0 * std::atan(s.cone) * 180.0 / 3.14159265, s.shadow_min ? "min," : "replace,",
                s.strength, s.depth_tol, s.max_dist, s.ray_per_depth, s.ray_far, s.bias);
    std::printf("Ray tracing: object motion %s; pipelines %s; capacities %s; "
                "non-character refits every %u frames; characters %s\n",
                PositionsOnly() ? "stores positions only (no vectors: menu object motion off)"
                                : "with vectors",
                s.per_draw ? "per draw (the vertex-only variant only where positions are "
                             "wanted this frame; BB_RT_PERDRAW=0: old)"
                           : "old (every bone-palette draw, capture frames: all)",
                DefaultCapacities() ? "default (BB_RT_CAP=default)"
                                    : "raised (8M positions, 32768 draws)",
                s.other_every,
                s.classify ? "= single-instance skeletons whose model position moved (BB_RT_CLASSIFY=0: all)"
                           : "= all single-instance skeletons");
    if (s.late_skip.late_ms > 0.0) {
        std::printf("Ray tracing: no capture, builds or refits on a frame starting over %.1f ms after "
                    "the last (at most %u in a row; BB_RT_SKIP_LATE=0: off)\n",
                    s.late_skip.late_ms, s.late_skip.max_run);
    } else if (s.late_skip.factor > 0.0) {
        std::printf("Ray tracing: no capture, builds or refits on a frame starting over %.2f x the "
                    "usual interval after the last (at most %u in a row; BB_RT_LATE_MS: a fixed "
                    "time, BB_RT_SKIP_LATE=0: off)\n",
                    s.late_skip.factor, s.late_skip.max_run);
    } else {
        std::printf("Ray tracing: late-frame skip off (BB_RT_SKIP_LATE=0)\n");
    }
    std::printf("Ray tracing: build/refit time budget per frame from the quality (characters first; "
                "cost = k * (built tris * %.1f + refit tris), k learned from BLAS timestamps; one "
                "oversized build per %u frames); fill budget %.1f ms while more than %u misses, "
                "oversized builds up to %.1f ms; the traced shadow fades in once per area, when "
                "built; motion variants %s\n",
                s.build_weight, s.oversize_every, s.fill_ms, s.fill_misses, s.oversize_ms,
                std::getenv("BB_RT_WARM") && std::getenv("BB_RT_WARM")[0] == '0'
                    ? "compiled on first want (BB_RT_WARM=0)"
                    : "warmed in the background, used once ready");
}

RayTracing::~RayTracing() {
    if (g_instance.load() == this) {
        g_created.store(false);
        g_instance.store(nullptr);
    }
    if (impl) {
        scheduler.Finish(); // completion handlers and recorded commands use impl
        if (impl->csv) {
            impl->WriteRows(true);
            std::fclose(impl->csv);
            impl->csv = nullptr;
        }
    }
}

void RayTracing::SetKeepRadius(float radius) {
    if (!impl) {
        return;
    }
    Impl& s = *impl;
    s.policy_radius = std::max(radius, 0.0f);
    s.policy = RtCachePolicy(s.pool_cap, s.policy_radius,
                             EnvU32("BB_RT_KEEP_FRAMES", RtCachePolicy::DefaultIdleFrames),
                             s.evict_frames,
                             EnvU32("BB_RT_KEEP_MAX", u32(RtCachePolicy::DefaultKeepMax)));
    s.policy.BeginFrame(s.frame);
}

void RayTracing::SetShadowMin(bool min) {
    if (impl) {
        impl->shadow_min = min;
    }
}

void RayTracing::SetLightsStatic(bool on) {
    if (impl) {
        impl->lights_static = on;
    }
}

bool RayTracing::ShadowMin() const noexcept {
    return impl && impl->shadow_min;
}

void RayTracing::SetLateSkip(double late_ms) {
    if (!impl) {
        return;
    }
    impl->late_skip.late_ms = std::max(late_ms, 0.0);
    impl->late_skip.factor = 0.0; // the fixed threshold, or off
    impl->late_skip.run = 0;
}

void RayTracing::NoteVariant(VariantEvent event) noexcept {
    g_variant_events[event].fetch_add(1, std::memory_order_relaxed);
}

void RayTracing::Disable(const char* reason) {
    // Unavailable first: a SetShadows(true) racing this sees it and takes its store back.
    const bool first = !g_unavailable.exchange(true);
    BbSettings::Get().rt_live.store(false, std::memory_order_relaxed);
    enabled = false;
    g_capture_all.store(false, std::memory_order_relaxed);
    {
        std::scoped_lock lock{g_variants_mutex};
        g_variants.reset();
    }
    g_cost_ms.store(0.0f, std::memory_order_relaxed);
    if (first) {
        std::printf("Ray tracing: off for this session (%s)\n", reason);
    }
    if (impl) {
        // Free the scene and the big buffers once nothing recorded can use them (the frame's
        // commands already recorded run first). Only the CSV and the timing slots stay.
        scheduler.Finish();
        Impl& s = *impl;
        s.cache.clear();
        s.retired.clear();
        s.pool_bytes = 0;
        for (auto& slot : s.slots) {
            slot.jobs.clear();
            slot.handles.clear();
            [slot.instanced removeAllObjects];
            slot.tick = 0;
        }
        s.soup = nil;
        s.scratch = nil;
        s.bounds = nil;
        s.bounds_mapped = nullptr;
        for (auto& slot : s.slots) {
            slot.bounds_keys.clear();
        }
        s.tlas = nil;
        s.tlas_scratch = nil;
        s.shadow_result = {};
        s.moon_history = {};
        s.ao_history = {};
        s.lights_history = {};
        s.lights_result = {};
        s.lights.clear();
        s.lights_next.clear();
        s.ao_result = {};
        s.ao_copy = {};
        s.last_ao = nil;
        s.scene_depth = nil;
        s.debug_result = {};
        s.allocated_bytes = 0;
    }
}

const char* RayTracing::Allocate() {
    Impl& s = *impl;
    @autoreleasepool {
        const MTLResourceOptions private_tracked =
            MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked;
        const MTLResourceOptions shared_wc = MTLResourceStorageModeShared |
                                             MTLResourceCPUCacheModeWriteCombined |
                                             MTLResourceHazardTrackingModeTracked;
        s.soup = [s.dev newBufferWithLength:u64(s.capacity) * 36 options:private_tracked];
        s.scratch = [s.dev newBufferWithLength:s.scratch_bytes options:private_tracked];
        s.records = [s.dev newBufferWithLength:u64(Impl::DrawSlots) * Impl::MaxDraws * sizeof(RtDraw)
                                       options:shared_wc];
        s.instances = [s.dev
            newBufferWithLength:u64(Impl::DrawSlots) * Impl::MaxInstances *
                                sizeof(MTLAccelerationStructureInstanceDescriptor)
                        options:shared_wc];
        // Read back on the CPU: shared, cached (not write-combined).
        s.bounds = [s.dev newBufferWithLength:u64(Impl::DrawSlots) * Impl::MaxDraws * sizeof(RtBounds)
                                      options:MTLResourceStorageModeShared |
                                              MTLResourceHazardTrackingModeTracked];
        s.fence = [s.dev newFence];
        if (!s.soup || !s.scratch || !s.records || !s.instances || !s.bounds || !s.fence) {
            return "buffer allocation failed";
        }
        s.bounds.label = @"RtBounds";
        s.bounds_mapped = static_cast<RtBounds*>(s.bounds.contents);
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
            return "TLAS allocation failed";
        }
        s.tlas.label = @"RtTLAS";

        if (!EnvOff("BB_RT_TIMING")) {
            s.timestamps = std::make_unique<Metal::TimestampBuffer>(
                device, std::max<u32>(512, Impl::TimingSlots * Impl::SamplesPerFrame));
            if (!s.timestamps->Valid() ||
                s.timestamps->Count() < Impl::TimingSlots * Impl::SamplesPerFrame) {
                std::printf("Ray tracing: GPU timestamps unavailable, no timings\n");
                s.timestamps.reset();
            }
        }
        Metal::TimestampBuffer::Correlate(device, s.corr_cpu, s.corr_gpu);
        s.last_log = std::chrono::steady_clock::now();
        s.allocated_bytes = u64(s.soup.length) + s.scratch.length + s.records.length +
                            s.instances.length + s.bounds.length + s.tlas.size +
                            s.tlas_scratch.length;
        std::printf("Ray tracing: first on: %.0f MB allocated (TLAS %.1f MB), capturing the scene; "
                    "timing %s\n",
                    s.allocated_bytes / 1048576.0, tsizes.accelerationStructureSize / 1048576.0,
                    s.timestamps ? "on" : "off");
    }
    return nullptr;
}

void RayTracing::OnFrameStart() {
    if (!enabled) {
        return;
    }
    Impl& s = *impl;
    if (!s.warm) {
        // Nothing is captured, allocated or built until the shadows are first turned on
        // (ray_tracing=off, or auto on a smaller chip, costs nothing until F10).
        if (!ShadowsOn()) {
            return;
        }
        if (const char* reason = Allocate()) {
            Disable(reason);
            return;
        }
        s.warm = true;
        g_warm.store(true);
        g_capture_all.store(s.capture < 2);
    }
    // A loading screen: no G-buffer draws for more than 30 frames is an area change.
    if (s.draws.empty()) {
        if (++s.no_draw_frames == 31) {
            s.AreaChange();
        }
    } else {
        s.no_draw_frames = 0;
    }
    s.fc.pool_mib = double(s.pool_bytes) / 1048576.0;
    // The finished frame's CSV row (GPU times filled when its timestamps resolve).
    {
        Impl::Row row{};
        row.frame = s.frame;
        row.unix_ms = std::chrono::duration<double, std::milli>(
                          std::chrono::system_clock::now().time_since_epoch()).count();
        row.c = s.fc;
        for (u32 k = 0; k < 3; ++k) {
            row.events[k] = g_variant_events[k].exchange(0, std::memory_order_relaxed);
        }
        row.waiting = s.frame_timing != nullptr;
        if (s.csv) {
            s.rows.push_back(row);
        }
        s.fc = {};
    }
    // Timings of completed frames.
    for (auto& t : s.timing) {
        if (!t.pending || t.done.load(std::memory_order_acquire) < t.expected) {
            continue;
        }
        t.pending = false;
        if (!s.timestamps || !t.expected) {
            continue;
        }
        const u32 index = u32(&t - s.timing.data());
        std::vector<u64> samples;
        s.timestamps->Resolve(index * Impl::SamplesPerFrame, Impl::SamplesPerFrame, samples);
        bool ok = samples.size() >= Impl::SamplesPerFrame;
        for (u32 k = 0; k < Impl::Stages && ok; ++k) {
            if (t.stage[k]) {
                ok = samples[k * 2] && samples[k * 2 + 1] && samples[k * 2 + 1] >= samples[k * 2];
            }
        }
        if (!ok) {
            continue;
        }
        float ms[Impl::Stages];
        for (u32 k = 0; k < Impl::Stages; ++k) {
            const double ticks = t.stage[k] ? double(samples[k * 2 + 1] - samples[k * 2]) : 0.0;
            s.acc_ticks[k] += ticks;
            ms[k] = float(ticks * s.ns_per_tick / 1e6);
        }
        ++s.acc_timed;
        s.AddCost(ms[0] + ms[1] + ms[2] + ms[3] + ms[4] + ms[5] + ms[6]);
        // Learn the cost per budget unit from frames with enough work to measure.
        if (t.stage[0] && t.units > 20000 && ms[0] > 0.0f) {
            const double sample = double(ms[0]) / t.units;
            s.k_ms = std::clamp(0.8 * s.k_ms + 0.2 * sample, 1e-8, 1e-4);
        }
        for (auto it = s.rows.rbegin(); it != s.rows.rend(); ++it) {
            if (it->frame == t.frame) {
                for (u32 k = 0; k < Impl::Stages; ++k) {
                    it->gpu[k] = t.stage[k] ? ms[k] : 0.0f;
                }
                it->waiting = false;
                break;
            }
        }
    }
    const bool shadows = ShadowsOn();
    if (shadows != s.shadows_logged) {
        s.shadows_logged = shadows;
        std::printf("Ray tracing: shadows %s\n", shadows ? "on" : "off");
    }
    s.ApplyQuality();
    const auto now = std::chrono::steady_clock::now();
    if (now - s.last_log >= std::chrono::seconds(5)) {
        s.last_log = now;
        u64 cpu = 0, gpu = 0;
        Metal::TimestampBuffer::Correlate(device, cpu, gpu);
        const double ns_per_tick =
            gpu > s.corr_gpu ? double(cpu - s.corr_cpu) / double(gpu - s.corr_gpu) : 1.0;
        s.corr_cpu = cpu;
        s.corr_gpu = gpu;
        s.ns_per_tick = ns_per_tick;
        if (s.acc_frames) {
            const double n = double(s.acc_frames);
            const double timed = std::max<double>(1.0, double(s.acc_timed));
            const double ms = ns_per_tick / 1e6;
            // Per timed frame (a stage that did not run counts as 0 ms).
            const double blas = s.acc_ticks[0] / timed * ms, tlas = s.acc_ticks[1] / timed * ms,
                         trace = s.acc_ticks[2] / timed * ms;
            const auto& st = s.stats;
            std::printf("Ray tracing: %.0f tris in %.0f TLAS instances (%.0f kept off screen; %.0f "
                        "draws, %.0f skipped, %.0f deferred, %.1f without positions); cache %zu "
                        "entries (%llu of %llu MB, %llu area changes), %.0f "
                        "hits, %.1f misses, %.1f stale, rebuilt %.0f tris (%.1f builds), refit "
                        "%.0f tris (%.1f; characters %.0f, other %.0f, %.1f staggered), %.1f "
                        "refreshed, %.1f evicted, %.1f failed; positions "
                        "stored for %.1f draws, %.0f%% capture frames; BLAS+TLAS %.2f ms (BLAS "
                        "%.2f, TLAS %.2f), trace %.2f ms; moon shadow %.0f%% of frames, game light "
                        "%.0f%% (moon rejected by the cascade check %.0f%%, shadowed draw without a "
                        "moon %.0f%%, several shadowed draws %.0f%%); %llu frames (%llu timed), %llu "
                        "without geometry\n",
                        st.instance_tris / n, st.instances / n, st.kept / n, st.draws / n,
                        st.skipped / n, st.deferred / n, st.nopos / n, s.cache.size(),
                        (unsigned long long)(s.pool_bytes >> 20),
                        (unsigned long long)(s.pool_cap >> 20),
                        (unsigned long long)s.area_changes, st.hits / n, st.misses / n,
                        st.stale / n, st.built_tris / n, st.builds / n, st.refit_tris / n,
                        st.refits / n, st.refit_char_tris / n, st.refit_other_tris / n,
                        st.staggered / n, st.refreshed / n, st.evicted / n, st.failed / n,
                        st.positions / n, 100.0 * st.captures / n, blas + tlas, blas, tlas, trace,
                        100.0 * st.shadow_frames / n, 100.0 * st.game_light / n,
                        100.0 * st.moon_rejected / n, 100.0 * st.no_moon / n,
                        100.0 * st.several / n,
                        (unsigned long long)s.acc_frames, (unsigned long long)s.acc_timed,
                        (unsigned long long)s.empty_frames);
            if (s.log_refits && !s.refit_log.empty()) {
                // The last built frame's largest refits (draw pointers are this frame's: the
                // log runs before the frame's draws are cleared).
                std::sort(s.refit_log.begin(), s.refit_log.end(),
                          [](const auto& a, const auto& b) { return a.first > b.first; });
                std::string line;
                for (size_t i = 0; i < std::min<size_t>(8, s.refit_log.size()); ++i) {
                    const auto* fd = s.refit_log[i].second;
                    char item[160];
                    std::snprintf(item, sizeof(item), " vs %08x %u tris x%u %s %u bones %s d=%.3g;",
                                  u32(fd->vs), fd->record.tris, fd->key.draw.instances,
                                  fd->skinned ? "skeleton" : "palette", fd->bones,
                                  fd->character ? "CHARACTER" : "foliage", double(fd->delta));
                    line += item;
                }
                std::printf("Ray tracing: largest refits of a frame (%zu):%s\n", s.refit_log.size(),
                            line.c_str());
                std::printf("Ray tracing: classification per frame: %.1f character, %.1f foliage "
                            "skeleton draws; model translation space %s (votes raw %llu, through "
                            "inv_view %llu); %.0f draws want positions (per-draw variants)\n",
                            st.characters / n, st.foliage / n,
                            s.votes_view > s.votes_raw ? "view (through inv_view)" : "as read",
                            (unsigned long long)s.votes_raw, (unsigned long long)s.votes_view,
                            st.variant_ids / n);
            }
        } else {
            std::printf("Ray tracing: no frame built in 5 s (%llu frames without geometry)\n",
                        (unsigned long long)s.empty_frames);
        }
        s.acc_frames = s.acc_timed = 0;
        for (u32 k = 0; k < Impl::Stages; ++k) {
            s.acc_ticks[k] = 0;
        }
        s.stats = {};
        s.empty_frames = 0;
    }

    ++s.frame;
    s.policy.BeginFrame(s.frame);
    // Ruling P: the recording thread is behind (this frame starts late after the last one): no
    // new work this frame; the cached scene traces meanwhile.
    {
        const auto now = std::chrono::steady_clock::now();
        const double interval_ms =
            s.last_frame_start == std::chrono::steady_clock::time_point{}
                ? 0.0
                : std::chrono::duration<double, std::milli>(now - s.last_frame_start).count();
        s.last_frame_start = now;
        s.skip_late = s.late_skip.Next(interval_ms);
        s.fc.skipped_late = s.skip_late ? 1.0 : 0.0;
        s.skipped_late += s.skip_late ? 1 : 0;
    }
    // Bounds of gathers the GPU has finished (the entries' centres for the keep distance).
    for (auto& other : s.slots) {
        if (!other.bounds_keys.empty() && other.tick && scheduler.IsFree(other.tick)) {
            s.ReadBounds(other);
        }
    }
    s.slot = u32(s.frame % Impl::DrawSlots);
    Impl::Slot& slot = s.slots[s.slot];
    if (slot.tick) {
        scheduler.Wait(slot.tick); // the GPU may still read this slot's records and jobs
        slot.tick = 0;
        s.ReadBounds(slot);
    }
    slot.bounds_keys.clear();
    slot.jobs.clear();
    slot.handles.clear();
    [slot.instanced removeAllObjects];
    slot.gather_draws = slot.gather_tris = slot.instance_count = 0;
    // Retired BLASes: free once no frame in flight can use them.
    std::erase_if(s.retired, [&](const auto& r) { return s.frame - r.first > Impl::RetireFrames; });
    // Eviction of entries unused for a while and not kept in the TLAS: those of other areas, and
    // while the pool is over its high-water mark the oldest of the rest (RtCachePolicy::
    // IdleEvictions; under the mark they stay cached for when the camera returns).
    {
        s.evict_infos.clear();
        s.evict_its.clear();
        for (auto it = s.cache.begin(); it != s.cache.end(); ++it) {
            s.evict_infos.push_back(s.Info(it->second));
            s.evict_its.push_back(it);
        }
        for (const size_t i : s.policy.IdleEvictions(s.evict_infos)) {
            s.Evict(s.evict_its[i]);
        }
    }
    // Capture frame: every G-buffer pipeline takes its motion variant (positions for draws
    // without a bone palette) after a frame that missed positions, and periodically if asked.
    const bool periodic = s.capture_every && s.frame % s.capture_every == 0;
    s.capture_frame =
        !s.skip_late && (s.per_draw ? periodic : (s.capture < 2 || s.need_capture || periodic));
    g_capture_all.store(s.capture_frame, std::memory_order_relaxed);
    if (!s.skip_late) {
        s.need_capture = false; // a skipped frame leaves the request for the next one
    }
    if (s.per_draw) {
        // Per draw: last frame's draws decide which take the vertex-only variant this frame
        // (misses and draws that went without positions, changing ones on their refit frame,
        // refresh due); a new draw is first seen without it and gets it the frame after.
        auto set = std::make_shared<std::unordered_set<u64>>();
        for (const auto& fd : s.draws) {
            if (s.skip_late) {
                break; // no capture this frame: an empty set
            }
            const auto it = s.cache.find(fd.key);
            bool want;
            if (it == s.cache.end()) {
                want = true;
            } else if (fd.changing) {
                want = s.RefitDue(fd.key, fd.character, s.frame);
            } else {
                want = s.refresh && s.frame - it->second.built_frame >= s.refresh;
            }
            if (want) {
                set->insert(fd.variant_id);
            }
        }
        s.stats.variant_ids += double(set->size());
        s.fc.want = double(set->size());
        for (const u64 id : *set) {
            s.fc.switches += s.prev_variants && s.prev_variants->contains(id) ? 0 : 1;
        }
        s.prev_variants = set;
        std::scoped_lock lock{g_variants_mutex};
        g_variants = std::move(set);
    }
    s.WriteRows(false);
    if (s.frame % 600 == 0) {
        std::erase_if(s.tracks, [&](const auto& t) { return s.frame - t.second.seen > 300; });
        std::erase_if(s.seen, [&](const auto& k) { return s.frame - k.second > 3600; });
        std::erase_if(s.evicted_keys, [&](const DrawKey& k) { return !s.seen.contains(k); });
    }
    s.draws.clear();
    s.occurrences.clear();
    s.gbuffer_targets.clear();
    s.skipped_topology = 0;
    s.new_keys = 0;
    s.built = s.light_done = s.traced_debug = s.ao_done = s.lights_done = false;
    s.reflect_done = s.gi_done = false;
    s.gi_target = nullptr;
    // The local lights the game drew last frame are this frame's (their draws come after the
    // point where their shadows are written).
    s.lights.swap(s.lights_next);
    s.lights_next.clear();
    s.frame_timing = nullptr;
}

bool RayTracing::AddDraw(const DrawInput& in) {
    if (!enabled || !impl->warm) {
        return false;
    }
    Impl& s = *impl;
    if (s.built) {
        return false; // after this frame's build (UI, post)
    }
    const u32 tris = in.index_count / 3;
    if (!in.triangle_list || !tris) {
        ++s.skipped_topology;
        return false;
    }
    void* index_buffer = nullptr;
    u64 address = 0;
    if (in.indexed) {
        id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)in.indices.buffer;
        if (!buffer) {
            ++s.skipped_topology;
            return false;
        }
        address = buffer.gpuAddress + in.indices.offset;
        index_buffer = in.indices.buffer;
    }
    const u32 instances = std::max(in.key.instances, 1u);
    if (u64(tris) * instances > s.capacity) {
        ++s.skipped_topology;
        return false;
    }
    // The order among draws of the same mesh in the frame (keys by place were tried and were
    // unstable: docs/spikes/RT_METAL_SPIKE.md, iteration 8).
    DrawKey key{in.key, 0};
    key.occurrence = s.occurrences[key]++ & 0x7fffffffu;
    if (in.inv_view && s.cam_frame != s.frame) {
        s.cam_frame = s.frame;
        s.cam_prev = s.cam_cur;
        std::memcpy(s.cam_cur.data(), in.inv_view, sizeof(s.cam_cur));
        float diff = 0.0f;
        for (size_t i = 0; i < 12; ++i) {
            diff = std::max(diff, std::fabs(s.cam_cur[i] - s.cam_prev[i]));
        }
        s.cam_moved = diff > 1e-4f;
    }
    float delta = -1.0f;
    bool walked = false;
    const bool character =
            in.skinned && in.key.instances <= 1 &&
            s.Classify(key, u32(in.key.shader), in.model, in.inv_view, delta, walked);
    if (in.skinned && in.key.instances <= 1) {
        (character ? s.stats.characters : s.stats.foliage) += 1;
    }
    s.draws.push_back(Impl::FrameDraw{
        .key = key,
        .record =
            RtDraw{
                .indices = address,
                .tri_base = 0,
                .tris = tris,
                .store = 0,
                .bias = 0,
                .vertices = 0,
                .instances = 0,
                .flags = (in.indexed ? 1u : 0u) | (in.indexed && in.index16 ? 2u : 0u) |
                         (in.restart ? 4u : 0u),
                .pad = 0,
            },
        .tris = tris * instances,
        .base_vertex = in.base_vertex,
        .index_buffer = index_buffer,
        .skinned = in.skinned,
        .has_positions = false,
        .palette = in.palette,
        .vs = in.key.shader,
        .variant_id = VariantId(in.key.shader, in.index_base, in.key.index_count,
                                in.key.instances),
        .bones = in.bones,
        .delta = delta,
        .character = character,
        .actor = walked,
        .changing = in.skinned,
        .alpha_tested = in.alpha_tested,
    });
    if (s.capture == 0) {
        return true;
    }
    const auto it = s.cache.find(key);
    const auto seen = s.seen.find(key);
    const bool seen_before = seen != s.seen.end() && seen->second < s.frame;
    if (seen != s.seen.end()) {
        seen->second = s.frame;
    } else {
        s.seen.emplace(key, s.frame);
        ++s.new_keys;
    }
    if (it == s.cache.end()) {
        if (s.evicted_keys.contains(key)) {
            s.fc.miss_evicted += 1;
        } else if (seen_before) {
            s.fc.miss_waiting += 1;
        } else if (s.cached_base.contains(Impl::BaseHash(key))) {
            s.fc.miss_moved += 1; // the same mesh cached under another order/place
        } else {
            s.fc.miss_new += 1;
        }
        return true; // a miss: build it
    }
    const auto& e = it->second;
    if (in.skinned || in.palette != e.palette) {
        s.draws.back().changing = true;
        return s.RefitDue(key, character);
    }
    return s.refresh && s.frame - e.built_frame >= s.refresh;
}

void RayTracing::SetPositions(const u32* p) {
    if (!enabled || !impl->warm || impl->draws.empty() || impl->built) {
        return;
    }
    Impl::FrameDraw& fd = impl->draws.back();
    const u32 store = p[0], vertices = p[2], first_vertex = p[4], instances = p[6];
    if (!store || !vertices || !instances) {
        return;
    }
    fd.record.store = store;
    fd.record.vertices = vertices;
    fd.record.instances = instances;
    fd.record.bias = s32(s64(fd.base_vertex) - s64(first_vertex));
    fd.tris = fd.record.tris * instances;
    fd.has_positions = fd.tris <= impl->capacity;
}

void RayTracing::NoteGBufferTarget(void* texture) {
    if (!enabled || !impl->warm || !texture) {
        return;
    }
    auto& t = impl->gbuffer_targets;
    if (std::find(t.begin(), t.end(), texture) == t.end() && t.size() < 32) {
        t.push_back(texture);
    }
}

bool RayTracing::Build(const std::array<float, 12>& view, const std::array<float, 12>& inv_view) {
    Impl& s = *impl;
    if (s.built) {
        return s.slots[s.slot].instance_count > 0;
    }
    s.built = true;
    if (s.draws.empty()) {
        ++s.empty_frames;
        return false;
    }
    // CPU time of this function on the recording thread (CSV build_us).
    struct BuildTimer {
        double& out;
        std::chrono::steady_clock::time_point start = std::chrono::steady_clock::now();
        ~BuildTimer() {
            out = std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now() -
                                                            start).count();
        }
    } build_timer{s.fc.build_us};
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
    slot.frame = s.frame;
    auto& st = s.stats;
    const auto st0 = st;
    s.cam_pos = {inv_view[3], inv_view[7], inv_view[11]};
    RtFrustumPlanes(view, s.build_proj[0], s.build_proj[1], s.planes);
    {
        const bool moon = s.game_light_frame && s.game_light_frame + 2 >= s.frame;
        for (int c = 0; c < 3; ++c) {
            s.shadow_light[c] = moon ? s.game_light[c] : 0.0f;
        }
        s.shadow_len = std::max(s.ray_far, s.max_dist);
    }
    // An area change without a loading screen: most of this frame's draws never seen before
    // (not within 60 frames of the last one: a loading screen and its first frame are one).
    if (!s.cache.empty() && s.draws.size() >= 32 && s.new_keys * 10 > s.draws.size() * 6 &&
        (!s.area_changes || s.frame - s.last_area_change > 60)) {
        s.AreaChange();
    }
    bool alloc_failed = false; ///< a BLAS allocation failed: Disable after the loop
    // Priorities under the time budget: character refits, other refits, misses, then the rest.
    std::vector<u32> order(s.draws.size());
    std::vector<u8> prio(s.draws.size(), 3);
    u32 pre_misses = 0;
    for (size_t i = 0; i < s.draws.size(); ++i) {
        order[i] = u32(i);
        const auto& fd = s.draws[i];
        const auto it = s.cache.find(fd.key);
        if (it == s.cache.end()) {
            prio[i] = 2;
            ++pre_misses;
            continue;
        }
        // Drawn this frame: never evicted to make room for this frame's builds.
        it->second.last_used = s.frame;
        it->second.unseen = 0;
        it->second.character = fd.character;
        it->second.alpha_tested = fd.alpha_tested;
        it->second.actor = fd.actor;
        if (fd.skinned || fd.palette != it->second.palette) {
            prio[i] = fd.character ? 0 : 1;
        }
    }
    std::stable_sort(order.begin(), order.end(), [&](u32 a, u32 b) { return prio[a] < prio[b]; });
    // While the cache fills (misses outstanding last frame) a larger but bounded budget.
    const bool load_frame = s.prev_misses > s.fill_misses;
    s.prev_misses = pre_misses;
    const bool timed_budget = s.budget_ms > 0.0;
    const double budget_units =
        timed_budget ? std::max(s.budget_ms, load_frame ? s.fill_ms : 0.0) / s.k_ms : 0.0;
    double used_units = 0.0;
    const auto afford = [&](double units, bool can_oversize = false) {
        if (!timed_budget || used_units + units <= budget_units) {
            return true;
        }
        // A build that does not fit what is left would wait for ever behind the refits: one
        // such build every oversize_every frames, up to oversize_ms on its own.
        if (can_oversize && units * s.k_ms > s.oversize_ms) {
            s.fc.too_large += 1;
            return false;
        }
        if (can_oversize && s.oversize_every && s.frame - s.last_oversize >= s.oversize_every) {
            s.last_oversize = s.frame;
            s.fc.oversize += 1;
            return true;
        }
        s.fc.over_budget += 1;
        return false;
    };

    // ---- Cache decisions: which draws gather into the soup and build or refit their BLAS.
    u32 soup_cursor = 0, gather_draws = 0, built_tris = 0, refit_tris = 0;
    u64 scratch_cursor = 0;
    std::vector<Impl::Entry*> entry_of(s.draws.size(), nullptr);
    const auto gather = [&](Impl::FrameDraw& fd) -> u64 { // soup byte offset
        fd.record.tri_base = soup_cursor;
        s.bounds_mapped[u64(s.slot) * Impl::MaxDraws + gather_draws] = RtBounds::Empty();
        slot.bounds_keys.push_back(fd.key);
        s.records_mapped[u64(s.slot) * Impl::MaxDraws + gather_draws++] = fd.record;
        if (fd.index_buffer) {
            slot.handles.push_back(fd.index_buffer);
        }
        const u64 offset = u64(soup_cursor) * 36;
        soup_cursor += fd.tris;
        return offset;
    };
    const auto room = [&](const Impl::FrameDraw& fd) {
        return !s.skip_late && !alloc_failed && fd.has_positions && gather_draws < Impl::MaxDraws &&
               soup_cursor + u64(fd.tris) <= s.capacity;
    };
    // A full build into a new BLAS (replacing the entry's). False: no room, entry unchanged.
    const auto build = [&](Impl::FrameDraw& fd, Impl::Entry& e, bool refittable) {
        if (!room(fd) || !afford(fd.tris * s.build_weight, true)) {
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
            alloc_failed = true;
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
        e.palette = fd.palette;
        built_tris += fd.tris;
        used_units += fd.tris * s.build_weight;
        st.built_tris += fd.tris;
        st.builds += 1;
        ++s.total_builds;
        return true;
    };
    const auto refit = [&](Impl::FrameDraw& fd, Impl::Entry& e) {
        if (!room(fd) || !afford(fd.tris)) {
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
        e.palette = fd.palette;
        refit_tris += fd.tris;
        used_units += fd.tris;
        st.refit_tris += fd.tris;
        st.refits += 1;
        ++s.total_refits;
        (fd.character ? st.refit_char_tris : st.refit_other_tris) += fd.tris;
        if (s.log_refits) {
            s.refit_log.emplace_back(fd.tris, &fd);
        }
        return true;
    };
    const auto build_allowed = [&](const Impl::FrameDraw& fd) {
        return timed_budget || built_tris == 0 || built_tris + fd.tris <= s.build_budget;
    };
    std::vector<u32> refresh_candidates;
    s.refit_log.clear();
    for (const u32 i : order) {
        Impl::FrameDraw& fd = s.draws[i];
        st.positions += fd.has_positions ? 1 : 0;
        auto it = s.cache.find(fd.key);
        if (it != s.cache.end()) {
            Impl::Entry& e = it->second;
            e.last_used = s.frame;
            e.unseen = 0;
            entry_of[i] = &e;
            if (!fd.skinned && fd.palette == e.palette) {
                st.hits += 1;
                if (fd.has_positions) {
                    refresh_candidates.push_back(u32(i));
                } else if (s.refresh && s.frame - e.built_frame >= s.refresh) {
                    s.need_capture = true;
                }
                continue;
            }
            // Positions changed in world space (bones): refit, or a first refittable build.
            if (!s.RefitDue(fd.key, fd.character)) {
                st.staggered += 1; // the old BLAS until its refit frame
                continue;
            }
            bool done = false;
            if (!fd.has_positions) {
                st.nopos += 1;
                s.need_capture = true;
            } else if (e.refittable && e.tris == fd.tris) {
                done = (timed_budget || refit_tris == 0 || refit_tris + fd.tris <= s.refit_budget) &&
                       refit(fd, e);
            } else if (build_allowed(fd)) {
                done = build(fd, e, true);
            }
            if (!done) {
                st.stale += 1; // the old BLAS this frame
            }
            continue;
        }
        st.misses += 1;
        if (!fd.has_positions) {
            st.nopos += 1;
            s.need_capture = true;
            continue;
        }
        if (!build_allowed(fd)) {
            st.deferred += 1;
            s.need_capture = true;
            continue;
        }
        Impl::Entry fresh{};
        fresh.last_used = s.frame;
        fresh.character = fd.character;
        fresh.alpha_tested = fd.alpha_tested; // its first TLAS already uses the alpha mask
        fresh.actor = fd.actor;
        if (!build(fd, fresh, fd.skinned)) {
            st.deferred += 1;
            s.need_capture = true;
            continue;
        }
        entry_of[i] = &s.cache.emplace(fd.key, std::move(fresh)).first->second;
        s.evicted_keys.erase(fd.key);
        ++s.cached_base[Impl::BaseHash(fd.key)];
    }
    // Refresh: the oldest cached BLASes are rebuilt with the budget left (moving props that no
    // palette reports: doors, lifts). Off with BB_RT_REFRESH=0.
    if (s.refresh) {
        std::sort(refresh_candidates.begin(), refresh_candidates.end(), [&](u32 a, u32 b) {
            return entry_of[a]->built_frame < entry_of[b]->built_frame;
        });
        for (const u32 i : refresh_candidates) {
            Impl::Entry& e = *entry_of[i];
            if (s.frame - e.built_frame < s.refresh ||
                (!timed_budget && built_tris + s.draws[i].tris > s.build_budget)) {
                break;
            }
            if (build(s.draws[i], e, e.refittable)) {
                st.refreshed += 1;
            }
        }
    }

    if (alloc_failed) {
        // The entries built so far this frame are cached but nothing is recorded: the ray
        // tracer stops here for the session (their BLASes are released with the cache).
        Disable("acceleration structure allocation failed");
        return false;
    }

    // The traced shadow's weight in the mask (RtFade): 0 while the shadows are off or a new area
    // is not built yet, then a ramp to 1 that stays (turning them on fades in). Draws still
    // without a BLAS no longer lower it: that flashed the game's mask over the whole screen.
    const bool live = ShadowsOn();
    {
        double missing = 0.0, drawn = 0.0;
        for (size_t i = 0; i < s.draws.size(); ++i) {
            drawn += double(s.draws[i].tris);
            missing += entry_of[i] ? 0.0 : double(s.draws[i].tris);
        }
        s.blend = s.fade.Next(live, s.area_changes, drawn, missing);
        s.fc.missing_tris = missing;
        s.fc.blend = s.blend;
        s.fc.live = live ? 1 : 0;
    }

    // The receivers: the union of the drawn boxes (every visible pixel lies in one).
    // CanShadowView sweeps a kept candidate only as far as a shadow ray from them can reach.
    // While a drawn entry has no box yet (new this frame: 28% of the route's frames), the boxed
    // draws are unioned with the previous frame's receivers instead of dropping the bound for
    // the whole frame (that swapped the kept set). After an area change or a camera jump
    // (a cut, a teleport) the previous receivers belong to another place: Empty, the plain
    // sweep (RtCachePolicy::Receivers).
    RtShaders::RtBounds boxed = RtShaders::RtBounds::Empty();
    bool unboxed = false;
    for (size_t i = 0; i < s.draws.size(); ++i) {
        const Impl::Entry* e = entry_of[i];
        if (!e || !e->has_bounds || !e->box.Valid()) {
            unboxed = true;
            continue;
        }
        for (int c = 0; c < 3; ++c) {
            boxed.lo[c] = std::min(boxed.lo[c], e->box.lo[c]);
            boxed.hi[c] = std::max(boxed.hi[c], e->box.hi[c]);
        }
    }
    float jump2 = 0.0f;
    for (int c = 0; c < 3; ++c) {
        const float d = s.cam_pos[c] - s.prev_cam[c];
        jump2 += d * d;
    }
    const bool reset = s.frame == s.last_area_change ||
                       (s.have_prev_cam && jump2 > RtCachePolicy::ReceiversJump *
                                                       RtCachePolicy::ReceiversJump);
    if (unboxed) {
        ++s.fc.unbounded;
    }
    s.receivers = RtCachePolicy::Receivers(boxed, unboxed, s.prev_receivers, reset);
    s.prev_receivers = s.receivers;
    s.prev_cam = s.cam_pos;
    s.have_prev_cam = true;

    // ---- TLAS instances: one per draw with a BLAS.
    MTLAccelerationStructureInstanceDescriptor* inst =
        s.instances_mapped + u64(s.slot) * Impl::MaxInstances;
    u32 count = 0;
    double instance_tris = 0;
    // World-space BLASes: every instance has the identity transform. Only while the shadows
    // are on (nothing traces otherwise; turning on builds it in the same frame).
    static const auto identity = InstanceTransform(IdentityRows(), IdentityRows());
    for (size_t i = 0; live && i < s.draws.size() && count < Impl::MaxInstances; ++i) {
        Impl::Entry* e = entry_of[i];
        if (!e || !e->blas) {
            continue;
        }
        const auto& m = identity;
        MTLAccelerationStructureInstanceDescriptor d{};
        std::memcpy(&d.transformationMatrix, m.data(), sizeof(m));
        d.options = MTLAccelerationStructureInstanceOptionOpaque;
        d.mask = Impl::InstanceMask(*e);
        d.intersectionFunctionTableOffset = 0;
        d.accelerationStructureIndex = count;
        inst[count++] = d;
        [slot.instanced addObject:e->blas];
        instance_tris += e->tris;
        e->tlas_frame = s.frame;
    }
    // The persistent scene: entries not drawn this frame whose shadow can still reach what is in
    // view (statics drawn lately near the camera, since the last area change, whose box swept
    // away from the moon meets the receivers in the frustum: RtCachePolicy::KeepInTlas), so a
    // caster behind the camera keeps its shadow when the camera turns. World-space BLASes as last
    // built: the same identity transform, no refit. Candidates that are old occurrences of a
    // drawn or newer entry at the same place (RtCachePolicy::DistinctKept) are dropped, then the
    // keep_max with the largest shadow coverage (ScreenCoverage of ShadowSweep) are kept.
    // Skipped while the persistent scene is off (BB_RT_KEEP_RADIUS=0).
    u32 kept = 0, overlap = 0, candidates = 0;
    float keep_us = 0.0f;
    if (live && count < Impl::MaxInstances && s.policy.KeepMax() > 0 && s.policy_radius > 0.0f) {
        const auto keep_start = std::chrono::steady_clock::now();
        // Boxes: this frame's drawn ones first (fixed), then the candidates.
        s.drawn_boxes.clear();
        for (size_t i = 0; i < s.draws.size(); ++i) {
            const Impl::Entry* e = entry_of[i];
            if (e && e->has_bounds) {
                s.drawn_boxes.push_back(e->box);
            }
        }
        const size_t fixed = s.drawn_boxes.size();
        std::vector<u64> last(fixed, ~0ull);
        std::vector<u64> groups;
        groups.reserve(fixed);
        for (size_t i = 0; i < s.draws.size(); ++i) {
            const Impl::Entry* e = entry_of[i];
            if (e && e->has_bounds) {
                groups.push_back(DrawGroup(s.draws[i].key));
            }
        }
        std::vector<Impl::Entry*> keep;
        std::vector<RtKeepRank> keep_rank; ///< how the cap ranks each candidate (ChooseKept)
        const float r2 = s.policy_radius * s.policy_radius;
        for (auto& [key, e] : s.cache) {
            // Cheap tests first (most of the cache fails one), then the policy's own.
            if (e.last_used >= s.frame || !e.blas || !e.has_bounds || e.character ||
                e.unseen > s.policy.IdleFrames()) {
                continue;
            }
            const auto lo = e.box.Min(), hi = e.box.Max();
            float d2 = 0.0f;
            for (int c = 0; c < 3; ++c) {
                const float d = std::max({lo[c] - s.cam_pos[c], 0.0f, s.cam_pos[c] - hi[c]});
                d2 += d * d;
            }
            if (d2 > r2) {
                continue;
            }
            // In view and still not drawn: counts toward "gone" (out of view never does).
            if (RtCachePolicy::CentreInView(e.box, s.planes)) {
                ++e.unseen;
            }
            const RtCacheEntryInfo info = s.Info(e);
            if (!s.policy.KeepInTlas(info)) {
                continue;
            }
            ++candidates;
            keep.push_back(&e);
            // The cap ranks by the screen share of the region its shadow can fall on, then by
            // a stable order (ChooseKept).
            keep_rank.push_back({
                .coverage = RtCachePolicy::ScreenCoverage(
                    RtCachePolicy::ShadowSweep(e.box, s.shadow_light, s.shadow_len, &s.receivers),
                    view, s.build_proj[0], s.build_proj[1]),
                .in_tlas = e.tlas_frame + 1 == s.frame,
                .distance = info.distance,
                .group = DrawGroup(key),
                .id = DrawKeyHash{}(key),
            });
            s.drawn_boxes.push_back(e.box);
            last.push_back(e.last_used);
            groups.push_back(DrawGroup(key));
        }
        // Duplicates of a drawn entry or of a newer candidate go (DistinctKept), tested every
        // distinct_every frames (and right after an area change).
        const bool test_now = s.frame % s.distinct_every == 0 || s.frame == s.last_area_change;
        if (test_now) {
            std::vector<u8> verdict(keep.size(), 0);
            for (const size_t k : RtCachePolicy::DistinctKept(s.drawn_boxes, last, groups, fixed)) {
                verdict[k - fixed] = 1;
            }
            for (size_t k = 0; k < keep.size(); ++k) {
                keep[k]->distinct = verdict[k] != 0;
                keep[k]->distinct_frame = s.frame;
            }
        }
        {
            size_t out = 0;
            for (size_t k = 0; k < keep.size(); ++k) {
                Impl::Entry* e = keep[k];
                const bool fresh = e->distinct_frame != ~0ull &&
                                   s.frame - e->distinct_frame < s.distinct_every;
                if (fresh && !e->distinct) {
                    ++overlap;
                    continue;
                }
                keep[out] = e;
                keep_rank[out] = keep_rank[k];
                ++out;
            }
            keep.resize(out);
            keep_rank.resize(out);
        }
        // The keep_max casters whose shadows can cover the most of the view (ScreenCoverage of
        // ShadowSweep).
        const size_t room_left = Impl::MaxInstances - count;
        auto chosen =
            RtCachePolicy::ChooseKept(keep_rank, std::min(s.policy.KeepMax(), room_left));
        for (const size_t k : chosen) {
            Impl::Entry* e = keep[k];
            MTLAccelerationStructureInstanceDescriptor d{};
            std::memcpy(&d.transformationMatrix, identity.data(), sizeof(identity));
            d.options = MTLAccelerationStructureInstanceOptionOpaque;
            d.mask = Impl::InstanceMask(*e);
            d.intersectionFunctionTableOffset = 0;
            d.accelerationStructureIndex = count;
            inst[count++] = d;
            [slot.instanced addObject:e->blas];
            instance_tris += e->tris;
            // Churn (CSV): kept now but not kept last frame.
            s.fc.kept_churn += e->kept_frame + 1 != s.frame ? 1 : 0;
            e->kept_frame = s.frame;
            e->tlas_frame = s.frame;
            ++kept;
        }
        keep_us = std::max(0.001f, std::chrono::duration<float, std::micro>(
                                       std::chrono::steady_clock::now() - keep_start)
                                       .count());
    }
    if (s.csv && live && s.watch_set) {
        // Diagnostics only (BB_RT_CSV with BB_RT_WATCH_BOX): what the TLAS lacks this frame.
        double omitted = 0, omitted_tris = 0, watch_tris = 0;
        // Every TLAS instance's box (drawn and kept) first: a duplicate of one adds nothing.
        std::vector<RtShaders::RtBounds> om_boxes;
        std::vector<u64> om_last, om_groups;
        std::vector<u32> om_tris;
        std::vector<float> om_cover; ///< shadow coverage (ScreenCoverage of ShadowSweep)
        for (const auto& [key, e] : s.cache) {
            if (e.blas && e.has_bounds && e.tlas_frame == s.frame) {
                om_boxes.push_back(e.box);
                om_last.push_back(~0ull);
                om_groups.push_back(DrawGroup(key));
                om_tris.push_back(0);
                om_cover.push_back(0.0f);
            }
        }
        const size_t om_fixed = om_boxes.size();
        for (const auto& [key, e] : s.cache) {
            if (!e.blas || !e.has_bounds) {
                continue;
            }
            if (e.tlas_frame == s.frame) {
                if (s.watch_box.Valid() && RtCachePolicy::BoxIoU(e.box, s.watch_box) > 0.0f) {
                    watch_tris += e.tris;
                }
                continue;
            }
            if (e.character || e.unseen > s.policy.IdleFrames() ||
                (s.area_changes && e.last_used < s.last_area_change)) {
                continue;
            }
            const auto lo = e.box.Min(), hi = e.box.Max();
            float d2 = 0.0f;
            for (int c = 0; c < 3; ++c) {
                const float d = std::max({lo[c] - s.cam_pos[c], 0.0f, s.cam_pos[c] - hi[c]});
                d2 += d * d;
            }
            if (d2 > 200.0f * 200.0f ||
                !RtCachePolicy::CanShadowView(e.box, s.shadow_light, s.shadow_len, s.planes,
                                              &s.receivers)) {
                continue;
            }
            om_boxes.push_back(e.box);
            om_last.push_back(e.last_used);
            om_groups.push_back(DrawGroup(key));
            om_tris.push_back(e.tris);
            om_cover.push_back(RtCachePolicy::ScreenCoverage(
                RtCachePolicy::ShadowSweep(e.box, s.shadow_light, s.shadow_len, &s.receivers),
                view, s.build_proj[0], s.build_proj[1]));
        }
        for (const size_t k :
             RtCachePolicy::DistinctKept(om_boxes, om_last, om_groups, om_fixed)) {
            omitted += 1;
            omitted_tris += om_tris[k];
            s.fc.omitted_cover = std::max(s.fc.omitted_cover, double(om_cover[k]));
        }
        s.fc.omitted = omitted;
        s.fc.omitted_tris = omitted_tris;
        s.fc.watch_tris = watch_tris;
        // Kept triangles, and kept entries whose box duplicates (IoU >= 0.5) another TLAS
        // instance of any draw (other LODs or parts of one object: round 5 evidence), the camera.
        {
            std::vector<RtShaders::RtBounds> b;
            std::vector<u64> l, g;
            std::vector<u32> t;
            for (const auto& [key, e] : s.cache) {
                if (e.blas && e.has_bounds && e.tlas_frame == s.frame && e.last_used == s.frame) {
                    b.push_back(e.box); l.push_back(~0ull); g.push_back(0); t.push_back(0);
                }
            }
            const size_t fx = b.size();
            double kept_tris = 0;
            for (const auto& [key, e] : s.cache) {
                if (e.blas && e.has_bounds && e.tlas_frame == s.frame && e.last_used != s.frame) {
                    b.push_back(e.box); l.push_back(e.last_used); g.push_back(0); t.push_back(e.tris);
                    kept_tris += e.tris;
                }
            }
            std::vector<u8> distinct(b.size(), 0);
            for (const size_t k : RtCachePolicy::DistinctKept(b, l, g, fx)) {
                distinct[k] = 1;
            }
            double lod = 0, lod_tris = 0;
            for (size_t k = fx; k < b.size(); ++k) {
                if (!distinct[k]) {
                    lod += 1;
                    lod_tris += t[k];
                }
            }
            s.fc.kept_tris = kept_tris;
            s.fc.kept_box_dup = lod;
            s.fc.kept_box_dup_tris = lod_tris;
            s.fc.cam[0] = s.cam_pos[0], s.fc.cam[1] = s.cam_pos[1], s.fc.cam[2] = s.cam_pos[2];
        }
    }
    s.last_instances = count;
    s.last_kept = kept;
    s.fc.kept_offscreen = kept;
    s.fc.kept_overlap = overlap;
    s.fc.keep_us = keep_us;
    s.last_overlap = overlap;
    s.last_candidates = candidates;
    s.last_keep_us = keep_us;
    st.kept += kept;
    slot.gather_draws = gather_draws;
    slot.gather_tris = soup_cursor;
    slot.instance_count = count;
    slot.tick = scheduler.CurrentTick();
    st.draws += double(s.draws.size());
    st.skipped += s.skipped_topology;
    st.instances += count;
    st.instance_tris += instance_tris;
    st.captures += s.capture_frame ? 1 : 0;
    ++s.acc_frames;
    {
        auto& c = s.fc;
        c.built_tris = st.built_tris - st0.built_tris;
        c.refit_tris = st.refit_tris - st0.refit_tris;
        c.char_refit_tris = st.refit_char_tris - st0.refit_char_tris;
        c.builds = st.builds - st0.builds;
        c.refits = st.refits - st0.refits;
        c.misses = st.misses - st0.misses;
        c.deferred = st.deferred - st0.deferred;
        c.nopos = st.nopos - st0.nopos;
        c.staggered = st.staggered - st0.staggered;
        c.stale = st.stale - st0.stale;
        c.load_frame = load_frame ? 1 : 0;
        c.instances = count;
        c.budget_units = budget_units;
        c.units = used_units;
    }
    if (slot.jobs.empty() && !count) {
        ++s.empty_frames;
        return false;
    }

    // Timing slot of this frame.
    Impl::TimingSlot& t = s.timing[s.timing_next];
    if (s.timestamps && !t.pending) {
        t.done.store(0, std::memory_order_relaxed);
        t.expected = 1;
        t.pending = true;
        t.stage[0] = !slot.jobs.empty();
        t.stage[1] = count > 0;
        t.stage[2] = t.stage[3] = t.stage[4] = false;
        t.frame = s.frame;
        t.units = used_units;
        s.frame_timing = &t;
        s.frame_timing_index = s.timing_next;
        s.timing_next = (s.timing_next + 1) % Impl::TimingSlots;
    }

    struct Frame {
        Impl* s;
        Impl::Slot* slot;
        Impl::TimingSlot* timing;
        void* sample_buffer;
        u64 records_offset;
        u64 bounds_offset;
        u64 instances_offset;
        u32 sample_base;
        GatherParams gather;
    };
    const Frame f{
        .s = &s,
        .slot = &slot,
        .timing = s.frame_timing,
        .sample_buffer = s.frame_timing ? s.timestamps->Native() : nullptr,
        .records_offset = u64(s.slot) * Impl::MaxDraws * sizeof(RtDraw),
        .bounds_offset = u64(s.slot) * Impl::MaxDraws * sizeof(RtBounds),
        .instances_offset =
            u64(s.slot) * Impl::MaxInstances * sizeof(MTLAccelerationStructureInstanceDescriptor),
        .sample_base = s.frame_timing_index * Impl::SamplesPerFrame,
        .gather =
            GatherParams{
                .positions = Shader::MotionVectors::positions_address,
                .draws = gather_draws,
                .triangles = soup_cursor,
                .xs = s.build_proj[0],
                .ys = s.build_proj[1],
                .flip_y = s.flip_y,
                .pad = 0,
                .to_world = inv_view,
            },
    };
    scheduler.EndRendering();
    scheduler.Record([f](Metal::Encoder& e) {
        Impl& s = *f.s;
        Impl::Slot& slot = *f.slot;
        @autoreleasepool {
            id<MTLCounterSampleBuffer> samples =
                (__bridge id<MTLCounterSampleBuffer>)f.sample_buffer;
            if (f.gather.draws) {
                // Gather in the renderer's own compute encoder, ordered after the passes that
                // stored this frame's positions only (an OrderBarrier on object motion's class:
                // the encoder waits for the end of those passes, not for everything before it;
                // iteration 2's isolated write drained the GPU twice), reading guest index
                // buffers as any dispatch does. Our fence orders the BLAS encoder after it.
                e.OrderBarrier(Metal::HazardClass::MotionHistory);
                id<MTLComputeCommandEncoder> g = (__bridge id<MTLComputeCommandEncoder>)
                    e.ComputeEncoder(Metal::Access::Read, Metal::Access::Read);
                for (void* handle : slot.handles) {
                    [g useResource:(__bridge id<MTLBuffer>)handle usage:MTLResourceUsageRead];
                }
                [g setComputePipelineState:s.gather_pso];
                [g setBytes:&f.gather length:sizeof(f.gather) atIndex:0];
                [g setBuffer:s.records offset:f.records_offset atIndex:1];
                [g setBuffer:s.soup offset:0 atIndex:2];
                [g setBuffer:s.bounds offset:f.bounds_offset atIndex:3];
                [g dispatchThreads:MTLSizeMake(f.gather.triangles, 1, 1)
                    threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                [g updateFence:s.fence];
            }
            e.EndEncoding();
            id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();

            // BLAS builds and refits (each with its own scratch range).
            if (!slot.jobs.empty()) {
                MTLAccelerationStructurePassDescriptor* apd =
                    [MTLAccelerationStructurePassDescriptor accelerationStructurePassDescriptor];
                if (samples) {
                    apd.sampleBufferAttachments[0].sampleBuffer = samples;
                    apd.sampleBufferAttachments[0].startOfEncoderSampleIndex = f.sample_base + 0;
                    apd.sampleBufferAttachments[0].endOfEncoderSampleIndex = f.sample_base + 1;
                }
                id<MTLAccelerationStructureCommandEncoder> a =
                    [cb accelerationStructureCommandEncoderWithDescriptor:apd];
                a.label = @"RT BLAS";
                if (f.gather.draws) {
                    [a waitForFence:s.fence];
                }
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

            // The TLAS over this frame's instances.
            if (slot.instance_count) {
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
                    apd.sampleBufferAttachments[0].startOfEncoderSampleIndex = f.sample_base + 2;
                    apd.sampleBufferAttachments[0].endOfEncoderSampleIndex = f.sample_base + 3;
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
            if (f.timing) {
                Impl::TimingSlot* timing = f.timing;
                [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
                  timing->done.fetch_add(1, std::memory_order_release);
                }];
            }
        }
    });
    return count > 0;
}

void RayTracing::RecordTrace(const TraceParams& params, void* depth, void* result, void* target,
                             void* pipeline, bool mask, void* show, const TracePass& pass) {
    Impl& s = *impl;
    Impl::Slot& slot = s.slots[s.slot];
    ++s.total_traces;
    Impl::TimingSlot* timing = s.frame_timing;
    const u32 stage = std::min(pass.stage, Impl::Stages - 1);
    const bool timed = timing && !timing->stage[stage];
    if (timed) {
        timing->stage[stage] = true;
        ++timing->expected;
    }
    struct TraceCmd {
        Impl* s;
        Impl::Slot* slot;
        Impl::TimingSlot* timing;
        void* sample_buffer;
        u32 sample_base;
        void* depth;
        void* result;
        void* target;
        void* pipeline;
        bool mask;
        float strength;
        TraceParams params;
        void* show; ///< debug view 4: the mask texture (else the result again)
        void* mask_copy; ///< debug view 4, mask pass: copy the mask here after it
        bool accumulate;
        AccumParams accum;
        void* history_in;
        void* history_out;
        u32 stage;
        const char* label;
        std::shared_ptr<std::vector<RtLight>> lights; ///< rt_lights' (else rt_trace runs)
    };
    TraceCmd f{
        .s = &s,
        .slot = &slot,
        .timing = timed ? timing : nullptr,
        .sample_buffer = timed ? s.timestamps->Native() : nullptr,
        .sample_base = s.frame_timing_index * Impl::SamplesPerFrame,
        .depth = depth,
        .result = result,
        .target = target,
        .pipeline = pipeline,
        .mask = mask,
        .strength = pass.strength >= 0.0f
                        ? pass.strength
                        : float(s.strength * (mask && !s.shadow_min ? s.blend : 1.0)),
        .params = params,
        .show = show ? show : result,
        .mask_copy = pass.copy_to ? pass.copy_to
                     : mask && s.mode == 4 ? (__bridge void*)s.last_mask : nullptr,
        .accumulate = pass.accum != nullptr,
        .accum = pass.accum ? *pass.accum : AccumParams{},
        .history_in = pass.history_in,
        .history_out = pass.history_out,
        .stage = stage,
        .label = pass.label,
        .lights = pass.lights && pass.num_lights
                      ? std::make_shared<std::vector<RtLight>>(pass.lights,
                                                               pass.lights + pass.num_lights)
                      : nullptr,
    };
    // The mask pass replaces by strength x the share of rays not deferred (rt_mask's alpha).
    f.params.strength = f.strength;
    scheduler.EndRendering();
    scheduler.Record([f](Metal::Encoder& e) {
        Impl& s = *f.s;
        Impl::Slot& slot = *f.slot;
        @autoreleasepool {
            e.EndEncoding();
            id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();
            id<MTLCounterSampleBuffer> samples =
                (__bridge id<MTLCounterSampleBuffer>)f.sample_buffer;
            MTLComputePassDescriptor* tpd = [MTLComputePassDescriptor computePassDescriptor];
            tpd.dispatchType = MTLDispatchTypeSerial;
            if (samples) {
                tpd.sampleBufferAttachments[0].sampleBuffer = samples;
                tpd.sampleBufferAttachments[0].startOfEncoderSampleIndex =
                    f.sample_base + f.stage * 2;
                tpd.sampleBufferAttachments[0].endOfEncoderSampleIndex =
                    f.sample_base + f.stage * 2 + 1;
            }
            id<MTLComputeCommandEncoder> t = [cb computeCommandEncoderWithDescriptor:tpd];
            t.label = f.label ? @(f.label) : f.mask ? @"RT moon shadow" : @"RT debug trace";
            for (id<MTLAccelerationStructure> blas in slot.instanced) {
                [t useResource:blas usage:MTLResourceUsageRead];
            }
            [t setComputePipelineState:f.lights ? s.lights_pso : s.trace_pso];
            [t setBytes:&f.params length:sizeof(f.params) atIndex:0];
            [t setAccelerationStructure:s.tlas atBufferIndex:1];
            if (f.lights) {
                [t setBytes:f.lights->data() length:f.lights->size() * sizeof(RtLight) atIndex:2];
            }
            [t setTexture:(__bridge id<MTLTexture>)f.depth atIndex:0];
            [t setTexture:(__bridge id<MTLTexture>)f.result atIndex:1];
            [t dispatchThreads:MTLSizeMake(f.params.trace_size[0], f.params.trace_size[1], 1)
                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            if (f.accumulate) {
                // The same (serial) encoder: after the trace, and inside its timestamps.
                [t setComputePipelineState:s.accum_pso];
                [t setBytes:&f.accum length:sizeof(f.accum) atIndex:0];
                [t setTexture:(__bridge id<MTLTexture>)f.result atIndex:1];
                [t setTexture:(__bridge id<MTLTexture>)f.history_in atIndex:2];
                [t setTexture:(__bridge id<MTLTexture>)f.history_out atIndex:3];
                [t dispatchThreads:MTLSizeMake(f.params.trace_size[0], f.params.trace_size[1], 1)
                    threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            }
            [t endEncoding];
            if (f.pipeline) {
                MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = (__bridge id<MTLTexture>)f.target;
                rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
                r.label = f.mask ? @"RT moon shadow mask" : @"RT composite";
                [r setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)f.pipeline];
                const double w = f.mask ? f.params.mask_size[0] : f.params.size[0];
                const double h = f.mask ? f.params.mask_size[1] : f.params.size[1];
                [r setViewport:MTLViewport{0.0, 0.0, w, h, 0.0, 1.0}];
                [r setScissorRect:MTLScissorRect{0, 0, NSUInteger(w), NSUInteger(h)}];
                [r setBlendColorRed:f.strength green:f.strength blue:f.strength alpha:f.strength];
                [r setFragmentBytes:&f.params length:sizeof(f.params) atIndex:0];
                [r setFragmentTexture:(__bridge id<MTLTexture>)(f.accumulate ? f.history_out
                                                                             : f.result)
                              atIndex:0];
                [r setFragmentTexture:(__bridge id<MTLTexture>)f.depth atIndex:1];
                if (!f.mask) {
                    [r setFragmentTexture:(__bridge id<MTLTexture>)f.show atIndex:2];
                }
                [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [r endEncoding];
            }
            if (f.mask_copy) {
                id<MTLTexture> src = (__bridge id<MTLTexture>)f.target;
                id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                [b copyFromTexture:src toTexture:(__bridge id<MTLTexture>)f.mask_copy];
                [b endEncoding];
            }
            if (f.timing) {
                Impl::TimingSlot* timing = f.timing;
                [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
                  timing->done.fetch_add(1, std::memory_order_release);
                }];
            }
        }
    });
}

void RayTracing::OnLightDraw(const LightDraw& in) {
    if (!enabled || !impl->warm) {
        return;
    }
    Impl& s = *impl;
    // cbLight: LightSetParam sets of 288 bytes (225 live); cbSceneParam: the 864-byte scene
    // constants (IsSceneParams; also bound by the ambient light draw, and other 864-byte buffers
    // are point-light batches).
    const void* sets = nullptr;
    bool scene_params = false;
    const float* scene = nullptr; ///< cbSceneParam (IsSceneParams)
    for (u32 i = 0; i < in.num_buffers; ++i) {
        const u32 size = in.buffers[i].first;
        if (size == 864 && IsSceneParams(static_cast<const float*>(in.buffers[i].second))) {
            scene_params = true;
            scene = static_cast<const float*>(in.buffers[i].second);
            // BB_RT_LOG_LIGHT: once, the cascade block (floats 112-179) to find the game's
            // shadow range (each cascade's ortho scale: extent = 2 / |row 0|, |row 1|).
            static bool cascades_logged = false;
            if (s.log_light && !cascades_logged && in.buffers[i].second) {
                cascades_logged = true;
                const float* c = static_cast<const float*>(in.buffers[i].second);
                std::string line;
                for (u32 k = 0; k < 4; ++k) {
                    const float* m = c + 112 + k * 16;
                    const auto len = [](const float* r) {
                        return std::sqrt(r[0] * r[0] + r[1] * r[1] + r[2] * r[2]);
                    };
                    char item[96];
                    std::snprintf(item, sizeof(item), " [%u] extent %.1f x %.1f (rows) / %.1f x %.1f (cols);",
                                  k, 2.0f / std::max(len(m), 1e-9f), 2.0f / std::max(len(m + 4), 1e-9f),
                                  2.0f / std::max(std::sqrt(m[0] * m[0] + m[4] * m[4] + m[8] * m[8]), 1e-9f),
                                  2.0f / std::max(std::sqrt(m[1] * m[1] + m[5] * m[5] + m[9] * m[9]), 1e-9f));
                    line += item;
                }
                std::string raw;
                for (u32 k = 112; k < 180; ++k) {
                    char v[24];
                    std::snprintf(v, sizeof(v), "%s%g", k == 112 ? "" : ",", c[k]);
                    raw += v;
                }
                std::printf("Ray tracing: cascades:%s raw 112-179: %s\n", line.c_str(), raw.c_str());
            }
        } else if (size >= 288 && size % 288 == 0 && !sets) {
            sets = in.buffers[i].second;
        }
    }
    if (s.log_light && s.logged_light.insert(in.ps_hash).second) {
        std::string sizes;
        for (u32 i = 0; i < in.num_buffers; ++i) {
            sizes += " " + std::to_string(in.buffers[i].first);
        }
        std::string textures;
        for (u32 i = 0; i < in.num_textures; ++i) {
            id<MTLTexture> t = (__bridge id<MTLTexture>)in.textures[i];
            const bool gbuffer = std::find(s.gbuffer_targets.begin(), s.gbuffer_targets.end(),
                                           in.textures[i]) != s.gbuffer_targets.end();
            char line[96];
            std::snprintf(line, sizeof(line), " [%u] %ux%u fmt %lu usage %lu mips %u%s", i,
                          u32(t.width), u32(t.height), (unsigned long)t.pixelFormat,
                          (unsigned long)t.usage, u32(t.mipmapLevelCount),
                          gbuffer ? " gbuffer" : "");
            textures += line;
        }
        std::printf("Ray tracing: light draw ps %08x: buffers%s; textures%s%s\n", u32(in.ps_hash),
                    sizes.c_str(), textures.c_str(),
                    sets ? (scene_params ? " (directional, shadowed)" : " (directional)") : "");
        if (u32(in.ps_hash) == 0x3fe9e964u && in.num_buffers && in.buffers[0].first >= 208) {
            const float* c = static_cast<const float*>(in.buffers[0].second);
            std::printf("Ray tracing: ambient constants 32-42: %.3f %.3f %.3f | %.3f %.3f %.3f | "
                        "%.3f %.3f %.3f; inverse view rows: %.3f %.3f %.3f | %.3f %.3f %.3f | "
                        "%.3f %.3f %.3f\n",
                        c[32], c[33], c[34], c[36], c[37], c[38], c[40], c[41], c[42],
                        in.inv_view[0], in.inv_view[1], in.inv_view[2], in.inv_view[4],
                        in.inv_view[5], in.inv_view[6], in.inv_view[8], in.inv_view[9],
                        in.inv_view[10]);
        }
    }
    if (u32(in.ps_hash) == AmbientPs) {
        OnAmbientDraw(in);
        s.gi_target = in.num_targets ? in.targets[0] : nullptr;
    } else if (u32(in.ps_hash) == CombinePs) {
        OnCombineDraw(in);
    } else if (s.gi_on && !s.gi_done && s.gi_target && in.num_targets &&
               in.targets[0] == s.gi_target) {
        // The first light draw into the ambient draw's target after it: whatever that draw did
        // with the target (written or blended), light added now stays.
        s.gi_done = true;
        TraceBounceLight(in, s.gi_target);
    }
    if (s.mode == 9 && !s.views.empty()) {
        s.view_at = u32((s.frame / 180) % s.views.size());
        const Impl::View& view = s.views[s.view_at];
        s.view_ps = view.ps, s.view_index = view.index, s.view_channel = view.channel;
        s.view_level = view.level, s.view_gain = view.gain;
    }
    if (s.mode == 9 && u32(in.ps_hash) == s.view_ps && s.view_index < in.num_textures &&
        s.view_frame != s.frame) {
        s.view_frame = s.frame;
        id<MTLTexture> src = (__bridge id<MTLTexture>)in.textures[s.view_index];
        const u32 level = std::min<u32>(s.view_level, u32(src.mipmapLevelCount) - 1);
        const u32 vw = std::max<u32>(1, u32(src.width) >> level);
        const u32 vh = std::max<u32>(1, u32(src.height) >> level);
        s.last_view = nil;
        for (id<MTLTexture> t : s.view_textures) {
            if (t.width == vw && t.height == vh && t.pixelFormat == src.pixelFormat) {
                s.last_view = t;
            }
        }
        if (!s.last_view) {
            MTLTextureDescriptor* d =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
                                                                   width:vw
                                                                  height:vh
                                                               mipmapped:NO];
            d.storageMode = MTLStorageModePrivate;
            d.usage = MTLTextureUsageShaderRead;
            s.last_view = [s.dev newTextureWithDescriptor:d];
            s.view_textures.push_back(s.last_view);
        }
        // The scene's region of the texture (the targets can be larger than the viewport).
        const float fx = src.width > in.width ? float(in.width) / float(src.width) : 1.0f;
        const float fy = src.height > in.height ? float(in.height) / float(src.height) : 1.0f;
        s.last_view_size = {std::max(1.0f, vw * fx), std::max(1.0f, vh * fy)};
        void* from = (__bridge void*)src;
        void* to = (__bridge void*)s.last_view;
        scheduler.EndRendering();
        scheduler.Record([from, to, level, vw, vh](Metal::Encoder& e) {
            @autoreleasepool {
                e.EndEncoding();
                id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();
                id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                [b copyFromTexture:(__bridge id<MTLTexture>)from
                       sourceSlice:0
                       sourceLevel:level
                      sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(vw, vh, 1)
                         toTexture:(__bridge id<MTLTexture>)to
                  destinationSlice:0
                  destinationLevel:0
                 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [b endEncoding];
            }
        });
    }
    if (u32(in.ps_hash) == OcclusionCompositePs) {
        OnOcclusionDraw(in);
        return;
    }
    if (IsLocalLightPs(in.ps_hash)) {
        // Its light buffer: 144 bytes a light, beside the 208 bytes of camera constants.
        for (u32 i = 0; i < in.num_buffers; ++i) {
            const u32 size = in.buffers[i].first;
            if (size >= 144 && size % 144 == 0 && in.buffers[i].second) {
                OnLocalLightDraw(in, static_cast<const float*>(in.buffers[i].second), size);
                break;
            }
        }
        return;
    }
    // The moon: floats 80-82 of the scene constants, a world direction (MoonFromSceneParams).
    // Not cbLight: its 288-byte sets on the light draws are point lights (a view-space position
    // and radius), and the shadowed draw's own cbLight is zero.
    // Checked against the game's own shadow cascade in the same buffer (floats 112-127): a unit
    // vector in that slot that is not the light (another area's layout, a camera or fog
    // direction) is rejected, and the game's mask stays.
    std::array<float, 3> moon{};
    const bool moon_found = MoonFromSceneParams(scene, moon);
    const float agreement =
        moon_found ? MoonCascadeAgreement(scene, in.proj, in.inv_view, moon) : -1.0f;
    if (moon_found && agreement < MoonCascadeMin) {
        if (s.moon_reject_frame != s.frame) {
            s.moon_reject_frame = s.frame;
            s.stats.moon_rejected += 1;
        }
        if (!s.moon_reject_logged) {
            s.moon_reject_logged = true;
            std::printf("Ray tracing: moon rejected: floats 80-82 (%.3f %.3f %.3f) disagree with the "
                        "game's shadow cascade (|cos| %.3f < %.2f); the game's shadow mask stays "
                        "(logged once)\n",
                        moon[0], moon[1], moon[2], agreement, MoonCascadeMin);
        }
    } else if (moon_found) {
        s.game_light = moon;
        if (s.game_light_frame != s.frame) {
            s.game_light_frame = s.frame;
            s.stats.game_light += 1;
            if (s.log_light && (s.frame % 300) == 0) {
                const auto v = RotateToView(in.view, s.game_light);
                std::printf("Ray tracing: moon world %.3f %.3f %.3f view %.3f %.3f %.3f cascade "
                            "|cos| %.4f\n",
                            s.game_light[0], s.game_light[1], s.game_light[2], v[0], v[1], v[2],
                            agreement);
            }
        }
    }
    // The shadowed directional draw binds cbLight and the scene constants. The ambient light
    // draw before it (3fe9e964) binds the scene constants without cbLight, and its first colour
    // texture with a blue channel is a 1x1 target: taking it for the shadowed draw wrote the
    // traced shadow into that 1x1 texture and skipped the real mask for the frame.
    // Once the game's DDirLightShadowed1 shader has been seen, only it qualifies: draw order
    // alone would let a point-light or second directional draw binding both buffers come first.
    const bool known = u32(in.ps_hash) == ShadowedLightPs;
    s.known_ps_seen = s.known_ps_seen || known;
    const bool shadowed = known || (scene_params && sets && !s.known_ps_seen);
    if (!shadowed) {
        if (scene_params && sets) { // would qualify by its buffers: another candidate
            s.stats.several += 1;
            if (!s.several_logged) {
                s.several_logged = true;
                std::printf("Ray tracing: light draw ps %08x also binds cbLight and the scene "
                            "constants; the known shadowed shader (%08x) is used (logged once)\n",
                            u32(in.ps_hash), ShadowedLightPs);
            }
        }
        return;
    }
    if (s.light_done) {
        if (in.ps_hash != s.light_ps) {
            s.stats.several += 1;
            if (!s.several_logged) {
                s.several_logged = true;
                std::printf("Ray tracing: several light draws qualify as the shadowed one this frame "
                            "(ps %08x taken, %08x also); the first is used (logged once)\n",
                            u32(s.light_ps), u32(in.ps_hash));
            }
        }
        return;
    }
    s.light_done = true;
    s.light_ps = in.ps_hash;
    // No moon this frame (no scene constants, or rejected): leave the game's mask, never a
    // fixed direction.
    if (s.game_light_frame != s.frame) {
        s.stats.no_moon += 1;
        if (!s.no_moon_logged) {
            s.no_moon_logged = true;
            std::printf("Ray tracing: shadowed light draw (ps %08x) without a moon this frame%s: the "
                        "game's shadow mask stays (logged once)\n",
                        u32(in.ps_hash), moon_found ? " (rejected by the cascade check)"
                                         : scene ? " (no unit direction in floats 80-82)"
                                                 : " (no scene constants)");
        }
        return;
    }
    if (s.log_every && s.frame % s.log_every == 0) {
        const auto v = RotateToView(in.view, s.game_light);
        const auto& m = in.inv_view; // view -> world: column 2 = the camera's forward
        std::printf("Ray tracing: light f%llu world %.3f %.3f %.3f view %.3f %.3f %.3f cam %.1f %.1f "
                    "%.1f fwd %.3f %.3f %.3f instances %u jitter %.2f %.2f\n",
                    (unsigned long long)s.frame, s.game_light[0], s.game_light[1],
                    s.game_light[2], v[0], v[1], v[2], m[3], m[7], m[11], m[2], m[6], m[10],
                    s.last_instances, in.jitter[0], in.jitter[1]);
    }

    // The depth and the shadow mask among the draw's textures: the mask is the colour render
    // target with a blue channel that no G-buffer pass of this frame wrote.
    id<MTLTexture> depth = nil, mask = nil;
    u32 candidates = 0;
    for (u32 i = 0; i < in.num_textures; ++i) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)in.textures[i];
        if (!t || t.textureType != MTLTextureType2D) {
            continue;
        }
        if (IsDepthFormat(t.pixelFormat) || t.pixelFormat == MTLPixelFormatR32Float) {
            if (!depth || IsDepthFormat(t.pixelFormat)) {
                depth = t;
            }
            continue;
        }
        if (s.mask_override >= 0) {
            if (s32(i) == s.mask_override) {
                mask = t;
                candidates = 1;
            }
            continue;
        }
        const bool gbuffer = std::find(s.gbuffer_targets.begin(), s.gbuffer_targets.end(),
                                       in.textures[i]) != s.gbuffer_targets.end();
        // A screen-space mask: not a small lookup target (at least 1/4 of the scene each way).
        const bool screen = u64(t.width) * 4 >= in.width && u64(t.height) * 4 >= in.height &&
                            t.width >= 16 && t.height >= 16;
        if (!gbuffer && screen && HasBlue(t.pixelFormat) &&
            (t.usage & MTLTextureUsageRenderTarget)) {
            if (!mask) {
                mask = t;
            }
            ++candidates;
        }
    }
    if (!depth || !mask) {
        if (!s.mask_warned) {
            s.mask_warned = true;
            std::printf("Ray tracing: moon shadow: %s not found on the shadowed directional light "
                        "draw (ps %08x; BB_RT_LOG_LIGHT=1 lists its textures, BB_RT_SHADOW_MASK=n "
                        "picks one)\n",
                        depth ? "the shadow mask" : "the depth", u32(in.ps_hash));
        }
        return;
    }
    if (!s.mask_logged) {
        s.mask_logged = true;
        std::printf("Ray tracing: moon shadow: mask %ux%u format %lu (%u candidates), depth %ux%u "
                    "format %lu, scene %ux%u, light ps %08x\n",
                    u32(mask.width), u32(mask.height), (unsigned long)mask.pixelFormat, candidates,
                    u32(depth.width), u32(depth.height), (unsigned long)depth.pixelFormat,
                    in.width, in.height, u32(in.ps_hash));
    }
    const u32 w = in.width ? std::min<u32>(in.width, u32(depth.width)) : u32(depth.width);
    const u32 h = in.height ? std::min<u32>(in.height, u32(depth.height)) : u32(depth.height);
    if (!w || !h || in.proj[0] == 0.0f || in.proj[1] == 0.0f) {
        return;
    }
    s.build_proj = in.proj;
    // The scene is built every frame; while the shadows are off nothing is traced and the mask
    // stays the game's.
    if (!Build(in.view, in.inv_view) || !enabled || !ShadowsOn()) {
        return;
    }
    // The mask's region: the scene, at the mask's resolution relative to the depth.
    const float ratio = float(mask.width) / float(depth.width);
    const u32 mw = std::max(1u, std::min<u32>(u32(w * ratio + 0.5f), u32(mask.width)));
    const u32 mh = std::max(1u, std::min<u32>(u32(h * ratio + 0.5f), u32(mask.height)));
    const u32 tw = (w + s.scale_shadow - 1) / s.scale_shadow;
    const u32 th = (h + s.scale_shadow - 1) / s.scale_shadow;
    s.last_mask_size = {float(mw), float(mh)};
    if (s.mode == 4) {
        // The mask texture is reused later in the frame: keep a copy for the debug view.
        Impl::Target& t = s.mask_copy;
        if (!t.texture || t.width != mask.width || t.height != mask.height) {
            MTLTextureDescriptor* d =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:mask.pixelFormat
                                                                   width:mask.width
                                                                  height:mask.height
                                                               mipmapped:NO];
            d.storageMode = MTLStorageModePrivate;
            d.usage = MTLTextureUsageShaderRead;
            t.texture = [s.dev newTextureWithDescriptor:d];
            t.width = u32(mask.width), t.height = u32(mask.height);
        }
        s.last_mask = t.texture;
    }
    id<MTLTexture> result = s.EnsureTarget(s.shadow_result, tw, th, "RtMoonShadow", scheduler);
    if (!result) {
        Disable("shadow target allocation failed");
        return;
    }
    const auto& pipelines = s.CompositePipelines(mask.pixelFormat);
    if (!pipelines.ok) {
        Disable("mask pipeline creation failed");
        return;
    }
    id<MTLRenderPipelineState> pipeline = s.shadow_min ? pipelines.mask_min : pipelines.mask_replace;
    const auto light = s.ViewLight(in.view);
    const TraceParams params{
        .proj = in.proj,
        .light = {light[0], light[1], light[2], s.max_dist},
        .size = {float(w), float(h)},
        .jitter = in.jitter,
        .trace_size = {tw, th},
        .mode = 3,
        .scale = s.scale_shadow,
        .range = s.range,
        .bias = s.bias,
        .frame = u32(s.frame),
        .rays = s.rays,
        .cone = s.cone,
        .depth_tol = s.depth_tol,
        .mask_size = {float(mw), float(mh)},
        .to_world = in.inv_view,
        .ray_far = s.ray_far,
        .ray_per_depth = s.ray_per_depth,
    };
    s.stats.shadow_frames += 1;
    s.scene_depth = depth;
    s.scene_w = w, s.scene_h = h;
    if (!s.accumulate) {
        RecordTrace(params, (__bridge void*)depth, (__bridge void*)result, (__bridge void*)mask,
                    (__bridge void*)pipeline, true, nullptr, {});
        return;
    }
    AccumParams accum;
    id<MTLTexture> history_in = nil, history_out = nil;
    s.moon_traced_frame = s.frame;
    if (u32(in.ps_hash) == ShadowedLightPs && in.num_textures > 1) {
        s.normal_tex = in.textures[1];
    }
    if (!s.BeginHistory(s.moon_history, tw, th, w, h, s.scale_shadow, s.max_history, in,
                        "RtMoonHistory", scheduler, result, accum, history_in, history_out)) {
        Disable("shadow history allocation failed");
        return;
    }
    RecordTrace(params, (__bridge void*)depth, (__bridge void*)result, (__bridge void*)mask,
                (__bridge void*)pipeline, true, nullptr,
                {.accum = &accum,
                 .history_in = (__bridge void*)history_in,
                 .history_out = (__bridge void*)history_out});
}

void RayTracing::OnOcclusionDraw(const LightDraw& in) {
    Impl& s = *impl;
    if (s.ao_done || (!s.ao && s.mode != 6)) {
        return;
    }
    s.ao_done = true;
    // The occlusion texture: the draw's colour render target texture that is no G-buffer.
    id<MTLTexture> target = nil;
    for (u32 i = 0; i < in.num_textures && !target; ++i) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)in.textures[i];
        if (!t || t.textureType != MTLTextureType2D || IsDepthFormat(t.pixelFormat) ||
            t.pixelFormat == MTLPixelFormatR32Float || !HasBlue(t.pixelFormat) ||
            !(t.usage & MTLTextureUsageRenderTarget)) {
            continue;
        }
        if (std::find(s.gbuffer_targets.begin(), s.gbuffer_targets.end(), in.textures[i]) ==
            s.gbuffer_targets.end()) {
            target = t;
        }
    }
    id<MTLTexture> depth = s.scene_depth;
    const u32 w = s.scene_w, h = s.scene_h;
    if (!target || !depth || !w || !h || in.proj[0] == 0.0f || in.proj[1] == 0.0f) {
        if (!target && !s.ao_warned) {
            s.ao_warned = true;
            std::printf("Ray tracing: ambient occlusion: no occlusion texture on the composite "
                        "draw (ps %08x; BB_RT_LOG_LIGHT=1 lists its textures)\n",
                        u32(in.ps_hash));
        }
        return;
    }
    // The scene's region of the target (it is a fraction of the depth's size).
    const float ratio = float(target.width) / float(depth.width);
    const u32 mw = std::max(1u, std::min<u32>(u32(w * ratio + 0.5f), u32(target.width)));
    const u32 mh = std::max(1u, std::min<u32>(u32(h * ratio + 0.5f), u32(target.height)));
    void* copy_to = nullptr;
    if (s.mode == 6) {
        Impl::Target& t = s.ao_copy;
        if (!t.texture || t.width != target.width || t.height != target.height) {
            MTLTextureDescriptor* d =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat
                                                                   width:target.width
                                                                  height:target.height
                                                               mipmapped:NO];
            d.storageMode = MTLStorageModePrivate;
            d.usage = MTLTextureUsageShaderRead;
            t.texture = [s.dev newTextureWithDescriptor:d];
            t.width = u32(target.width), t.height = u32(target.height);
        }
        s.last_ao = t.texture;
        s.last_ao_size = {float(mw), float(mh)};
        copy_to = (__bridge void*)t.texture;
    }
    if (!s.built) {
        s.build_proj = in.proj;
    }
    const bool trace = s.ao && Build(in.view, in.inv_view) && enabled && ShadowsOn();
    if (!trace) {
        if (copy_to && enabled) { // the debug view shows the game's own occlusion
            void* src = (__bridge void*)target;
            scheduler.EndRendering();
            scheduler.Record([src, copy_to](Metal::Encoder& e) {
                @autoreleasepool {
                    e.EndEncoding();
                    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();
                    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                    [b copyFromTexture:(__bridge id<MTLTexture>)src
                             toTexture:(__bridge id<MTLTexture>)copy_to];
                    [b endEncoding];
                }
            });
        }
        return;
    }
    if (!s.ao_logged) {
        s.ao_logged = true;
        std::printf("Ray tracing: ambient occlusion: texture %ux%u format %lu, scene %ux%u, radius "
                    "%.2f, %u ray(s), %.0f frames, %s the game's SSAO\n",
                    u32(target.width), u32(target.height), (unsigned long)target.pixelFormat, w, h,
                    s.ao_radius, s.ao_rays, s.accumulate ? s.ao_max_history : 1.0f,
                    s.ao_replace ? "replaces" : "times");
    }
    const u32 tw = (w + s.scale_shadow - 1) / s.scale_shadow;
    const u32 th = (h + s.scale_shadow - 1) / s.scale_shadow;
    id<MTLTexture> result = s.EnsureTarget(s.ao_result, tw, th, "RtAmbientOcclusion", scheduler);
    const auto& pipelines = s.CompositePipelines(target.pixelFormat);
    id<MTLRenderPipelineState> ao_pipeline = s.ao_replace ? pipelines.ao_replace : pipelines.ao;
    if (!result || !ao_pipeline) {
        Disable("ambient occlusion target or pipeline creation failed");
        return;
    }
    const TraceParams params{
        .proj = in.proj,
        .light = {0.0f, 0.0f, 0.0f, s.ao_radius},
        .size = {float(w), float(h)},
        .jitter = in.jitter,
        .trace_size = {tw, th},
        .mode = 6,
        .scale = s.scale_shadow,
        .range = s.range,
        .bias = s.bias,
        .frame = u32(s.frame),
        .rays = s.ao_rays,
        .cone = s.ao_power,
        .depth_tol = s.depth_tol,
        .mask_size = {float(mw), float(mh)},
        .to_world = in.inv_view,
    };
    // The same ramp as the moon shadow: nothing while the area's geometry is being built.
    TracePass pass{.stage = 3,
                   .strength = float(s.ao_strength * s.blend),
                   .copy_to = copy_to,
                   .label = "RT ambient occlusion"};
    AccumParams accum;
    id<MTLTexture> history_in = nil, history_out = nil;
    if (s.accumulate) {
        if (!s.BeginHistory(s.ao_history, tw, th, w, h, s.scale_shadow, s.ao_max_history, in,
                            "RtAoHistory", scheduler, result, accum, history_in, history_out)) {
            Disable("ambient occlusion history allocation failed");
            return;
        }
        pass.accum = &accum;
        pass.history_in = (__bridge void*)history_in;
        pass.history_out = (__bridge void*)history_out;
    }
    RecordTrace(params, (__bridge void*)depth, (__bridge void*)result, (__bridge void*)target,
                (__bridge void*)ao_pipeline, true, nullptr, pass);
}

void RayTracing::OnLocalLightDraw(const LightDraw& in, const float* data, u32 bytes) {
    Impl& s = *impl;
    if (s.lights_next.size() < 1024) {
        ReadLocalLights(LocalLightKind(in.ps_hash), data, bytes, in.view, in.inv_view,
                        s.lights_next);
    }
    if (s.lights_done) {
        return;
    }
    s.lights_done = true;
    if (!s.lights_on || s.lights.empty() || !s.built || !enabled || !ShadowsOn() ||
        s.slots[s.slot].instance_count == 0) {
        return;
    }
    // The depth and the occlusion texture among the draw's textures.
    id<MTLTexture> depth = nil, target = nil;
    for (u32 i = 0; i < in.num_textures; ++i) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)in.textures[i];
        if (!t || t.textureType != MTLTextureType2D) {
            continue;
        }
        if (IsDepthFormat(t.pixelFormat) || t.pixelFormat == MTLPixelFormatR32Float) {
            if (!depth || IsDepthFormat(t.pixelFormat)) {
                depth = t;
            }
        } else if (!target && HasBlue(t.pixelFormat) && (t.usage & MTLTextureUsageRenderTarget) &&
                   std::find(s.gbuffer_targets.begin(), s.gbuffer_targets.end(),
                             in.textures[i]) == s.gbuffer_targets.end()) {
            target = t;
        }
    }
    if (!depth || !target || in.proj[0] == 0.0f || in.proj[1] == 0.0f) {
        return;
    }
    const u32 w = in.width ? std::min<u32>(in.width, u32(depth.width)) : u32(depth.width);
    const u32 h = in.height ? std::min<u32>(in.height, u32(depth.height)) : u32(depth.height);
    if (!w || !h) {
        return;
    }
    // The lights nearest the camera (by the distance to their reach), in this frame's view.
    const std::array<float, 3> cam{in.inv_view[3], in.inv_view[7], in.inv_view[11]};
    std::vector<std::pair<float, const LocalLight*>> order;
    order.reserve(s.lights.size());
    for (const LocalLight& l : s.lights) {
        const float dx = l.world[0] - cam[0], dy = l.world[1] - cam[1], dz = l.world[2] - cam[2];
        order.emplace_back(std::sqrt(dx * dx + dy * dy + dz * dz) - l.Radius(), &l);
    }
    std::sort(order.begin(), order.end(),
              [](const auto& a, const auto& b) { return a.first < b.first; });
    // A light drawn more than once (the same place and reach) counts once.
    std::array<RtLight, MaxRtLights> lights;
    std::array<const LocalLight*, MaxRtLights> chosen{};
    size_t count = 0, distinct = 0;
    for (const auto& [distance, l] : order) {
        bool seen = false;
        for (size_t k = 0; k < count && !seen; ++k) {
            const LocalLight& o = *chosen[k];
            seen = o.kind == l->kind && o.term == l->term &&
                   std::abs(o.world[0] - l->world[0]) + std::abs(o.world[1] - l->world[1]) +
                           std::abs(o.world[2] - l->world[2]) < 0.01f;
        }
        if (seen) {
            continue;
        }
        ++distinct;
        if (count < MaxRtLights) {
            chosen[count] = l;
            lights[count] = LightToView(*l, in.view, in.inv_view);
            const float reach = l->Radius();
            lights[count++].misc[3] =
                    reach < s.lights_reach_min || (s.lights_reach_max > 0.0f && reach > s.lights_reach_max)
                            ? 1.0f
                            : 0.0f;
        }
    }
    if (s.log_light && s.frame % 300 == 0) {
        for (size_t k = 0; k < count; ++k) {
            const LocalLight& l = *chosen[k];
            const float dx = l.world[0] - cam[0], dy = l.world[1] - cam[1], dz = l.world[2] - cam[2];
            std::printf("Ray tracing: local light %zu: kind %u world %.2f %.2f %.2f reach %.2f "
                        "luminance %.3f colour %.2f %.2f %.2f flag %g, %.2f from the camera\n",
                        k, l.kind, l.world[0], l.world[1], l.world[2], l.Radius(), l.luminance,
                        l.colour[0], l.colour[1], l.colour[2], l.flag,
                        std::sqrt(dx * dx + dy * dy + dz * dz));
        }
    }
    if (!s.lights_logged || (s.log_light && s.frame % 300 == 0)) {
        const LocalLight& l = *order[0].second;
        std::printf("Ray tracing: local lights: %zu drawn last frame, %zu distinct among the "
                    "nearest (%zu traced), nearest at world %.2f "
                    "%.2f %.2f reach %.2f kind %u; occlusion texture %ux%u%s\n",
                    s.lights.size(), distinct, count, l.world[0], l.world[1], l.world[2], l.Radius(),
                    l.kind, u32(target.width), u32(target.height),
                    s.lights_logged ? "" : " (logged once; BB_RT_LOG_LIGHT=1: every 300 frames)");
        s.lights_logged = true;
    }
    const float ratio = float(target.width) / float(depth.width);
    const u32 mw = std::max(1u, std::min<u32>(u32(w * ratio + 0.5f), u32(target.width)));
    const u32 mh = std::max(1u, std::min<u32>(u32(h * ratio + 0.5f), u32(target.height)));
    const u32 tw = (w + s.scale_shadow - 1) / s.scale_shadow;
    const u32 th = (h + s.scale_shadow - 1) / s.scale_shadow;
    id<MTLTexture> result = s.EnsureTarget(s.lights_result, tw, th, "RtLocalLights", scheduler);
    const auto& pipelines = s.CompositePipelines(target.pixelFormat);
    if (!result || !pipelines.ao) {
        Disable("local light target or pipeline creation failed");
        return;
    }
    const TraceParams params{
        .proj = in.proj,
        .light = {s.lights_static ? 0.0f : float(RtMaskActor), 0.0f, 0.0f, s.lights_inner},
        .size = {float(w), float(h)},
        .jitter = in.jitter,
        .trace_size = {tw, th},
        .mode = 8,
        .scale = s.scale_shadow,
        .range = s.lights_size,
        .bias = s.bias,
        .frame = u32(s.frame),
        .rays = u32(count),
        .cone = 1.0f, // rt_ao's power
        .depth_tol = s.depth_tol,
        .mask_size = {float(mw), float(mh)},
        .to_world = in.inv_view,
    };
    TracePass pass{.stage = 4,
                   .lights = lights.data(),
                   .num_lights = u32(count),
                   .strength = float(s.lights_strength * s.blend),
                   .copy_to = s.mode == 6 && s.last_ao && s.ao_copy.width == target.width &&
                                      s.ao_copy.height == target.height
                                  ? (__bridge void*)s.last_ao
                                  : nullptr,
                   .label = "RT local lights"};
    AccumParams accum;
    id<MTLTexture> history_in = nil, history_out = nil;
    if (s.accumulate) {
        if (!s.BeginHistory(s.lights_history, tw, th, w, h, s.scale_shadow,
                            s.lights_max_history, in, "RtLightsHistory", scheduler, result, accum,
                            history_in, history_out)) {
            Disable("local light history allocation failed");
            return;
        }
        pass.accum = &accum;
        pass.history_in = (__bridge void*)history_in;
        pass.history_out = (__bridge void*)history_out;
    }
    RecordTrace(params, (__bridge void*)depth, (__bridge void*)result, (__bridge void*)target,
                (__bridge void*)(s.lights_replace ? pipelines.ao_replace : pipelines.ao), true,
                nullptr, pass);
}

namespace {
/// A light draw's scene depth among its textures (a depth format, or R32Float).
id<MTLTexture> DepthOf(const RayTracing::LightDraw& in) {
    id<MTLTexture> depth = nil;
    for (u32 i = 0; i < in.num_textures; ++i) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)in.textures[i];
        if (!t || t.textureType != MTLTextureType2D) {
            continue;
        }
        if (IsDepthFormat(t.pixelFormat) || t.pixelFormat == MTLPixelFormatR32Float) {
            if (!depth || IsDepthFormat(t.pixelFormat)) {
                depth = t;
            }
        }
    }
    return depth;
}
} // namespace

void RayTracing::OnCombineDraw(const LightDraw& in) {
    Impl& s = *impl;
    if ((!s.reflect_on && !s.gi_on) || s.lit_frame == s.frame || !enabled || !ShadowsOn()) {
        return;
    }
    id<MTLTexture> depth = DepthOf(in);
    // The colour inputs: scene-sized float textures that are no G-buffer (lit diffuse,
    // specular, emissive).
    id<MTLTexture> colours[3] = {nil, nil, nil};
    u32 count = 0;
    for (u32 i = 0; depth && i < in.num_textures && count < 3; ++i) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)in.textures[i];
        if (!t || t.textureType != MTLTextureType2D || t.width != depth.width ||
            t.height != depth.height ||
            (t.pixelFormat != MTLPixelFormatRGBA16Float &&
             t.pixelFormat != MTLPixelFormatRG11B10Float) ||
            std::find(s.gbuffer_targets.begin(), s.gbuffer_targets.end(), in.textures[i]) !=
                s.gbuffer_targets.end()) {
            continue;
        }
        colours[count++] = t;
    }
    if (!depth || !count || in.proj[0] == 0.0f || in.proj[1] == 0.0f) {
        if (!s.lit_warned) {
            s.lit_warned = true;
            std::printf("Ray tracing: reflections: no lit scene on the combine draw (ps %08x: "
                        "depth %s, %u colour inputs; BB_RT_LOG_LIGHT=1 lists its textures)\n",
                        u32(in.ps_hash), depth ? "found" : "missing", count);
        }
        return;
    }
    const u32 w = in.width ? std::min<u32>(in.width, u32(depth.width)) : u32(depth.width);
    const u32 h = in.height ? std::min<u32>(in.height, u32(depth.height)) : u32(depth.height);
    const u32 scale = 2;
    const u32 tw = (w + scale - 1) / scale, th = (h + scale - 1) / scale;
    id<MTLTexture> lit =
        s.EnsureTarget(s.lit, tw, th, "RtLit", scheduler, MTLPixelFormatRGBA16Float);
    id<MTLTexture> sum_lit = s.EnsureMipTarget(s.sum_lit, tw, th, "RtSumLit", scheduler);
    id<MTLTexture> sum_shadow = s.EnsureMipTarget(s.sum_shadow, tw, th, "RtSumShadow", scheduler);
    if (!lit || !sum_lit || !sum_shadow) {
        Disable("lit scene target allocation failed");
        return;
    }
    // The moon's visibility as traced this frame (its history's newest texture).
    id<MTLTexture> moon = nil;
    if (s.moon_traced_frame == s.frame) {
        moon = s.moon_history.t[s.moon_history.next ^ 1].texture;
    }
    BounceParams params{
        .proj = in.proj,
        .prev_proj = in.proj,
        .size = {float(w), float(h)},
        .jitter = in.jitter,
        .trace_size = {tw, th},
        .scale = scale,
        .mode = count,
        .frame = u32(s.frame),
        .moon_scale = moon ? s.scale_shadow : 0u,
        .clamp_to = s.bounce_clamp,
    };
    s.lit_view = in.view;
    s.lit_proj = in.proj;
    s.lit_jitter = in.jitter;
    s.lit_frame = s.frame;
    s.lit_area = s.area_changes;
    struct Cmd {
        Impl* s;
        BounceParams params;
        void* depth;
        void* colours[3];
        void* moon;
        void* lit;
        void* sum_lit;
        void* sum_shadow;
    };
    const Cmd f{&s,
                params,
                (__bridge void*)depth,
                {(__bridge void*)colours[0], (__bridge void*)(colours[1] ? colours[1] : colours[0]),
                 (__bridge void*)(colours[2] ? colours[2] : colours[0])},
                (__bridge void*)(moon ? moon : lit),
                (__bridge void*)lit,
                (__bridge void*)sum_lit,
                (__bridge void*)sum_shadow};
    scheduler.EndRendering();
    scheduler.Record([f](Metal::Encoder& e) {
        @autoreleasepool {
            e.EndEncoding();
            id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();
            id<MTLComputeCommandEncoder> t = [cb computeCommandEncoder];
            t.label = @"RT lit scene";
            [t setComputePipelineState:f.s->lit_pso];
            [t setBytes:&f.params length:sizeof(f.params) atIndex:0];
            [t setTexture:(__bridge id<MTLTexture>)f.depth atIndex:0];
            for (u32 i = 0; i < 3; ++i) {
                [t setTexture:(__bridge id<MTLTexture>)f.colours[i] atIndex:1 + i];
            }
            // (Without a moon trace the kernel does not read this; the lit target stands in,
            // which it writes: declared read there, so the depth is bound instead.)
            [t setTexture:(__bridge id<MTLTexture>)(f.params.moon_scale ? f.moon : f.depth)
                  atIndex:4];
            [t setTexture:(__bridge id<MTLTexture>)f.lit atIndex:5];
            [t setTexture:(__bridge id<MTLTexture>)f.sum_lit atIndex:6];
            [t setTexture:(__bridge id<MTLTexture>)f.sum_shadow atIndex:7];
            [t dispatchThreads:MTLSizeMake(f.params.trace_size[0], f.params.trace_size[1], 1)
                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [t endEncoding];
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b generateMipmapsForTexture:(__bridge id<MTLTexture>)f.sum_lit];
            [b generateMipmapsForTexture:(__bridge id<MTLTexture>)f.sum_shadow];
            [b endEncoding];
        }
    });
}

void RayTracing::OnAmbientDraw(const LightDraw& in) {
    Impl& s = *impl;
    if (!s.reflect_on || s.reflect_done) {
        return;
    }
    s.reflect_done = true;
    if (!enabled || !ShadowsOn() || !s.lit.texture || s.lit_frame + 1 != s.frame ||
        s.lit_area != s.area_changes || in.proj[0] == 0.0f || in.proj[1] == 0.0f) {
        return;
    }
    // (The frame's first trace builds the scene: this one, where no occlusion draw came first.)
    if (!s.built) {
        s.build_proj = in.proj;
    }
    if (!Build(in.view, in.inv_view) || !enabled) {
        return;
    }
    id<MTLTexture> depth = DepthOf(in);
    // The screen-space reflection texture: a float render target with a mip chain (the shader
    // picks the level by gloss), smaller than the scene.
    id<MTLTexture> target = nil;
    for (u32 i = 0; depth && i < in.num_textures && !target; ++i) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)in.textures[i];
        if (t && t.textureType == MTLTextureType2D && t.pixelFormat == MTLPixelFormatRGBA16Float &&
            t.mipmapLevelCount > 1 && (t.usage & MTLTextureUsageRenderTarget) &&
            t.width < depth.width && t.width > 1 &&
            std::find(s.gbuffer_targets.begin(), s.gbuffer_targets.end(), in.textures[i]) ==
                s.gbuffer_targets.end()) {
            target = t;
        }
    }
    if (!depth || !target || in.proj[0] == 0.0f || in.proj[1] == 0.0f) {
        if (!s.reflect_warned) {
            s.reflect_warned = true;
            std::printf("Ray tracing: reflections: no reflection texture on the ambient draw (ps "
                        "%08x: depth %s; BB_RT_LOG_LIGHT=1 lists its textures)\n",
                        u32(in.ps_hash), depth ? "found" : "missing");
        }
        return;
    }
    const u32 w = in.width ? std::min<u32>(in.width, u32(depth.width)) : u32(depth.width);
    const u32 h = in.height ? std::min<u32>(in.height, u32(depth.height)) : u32(depth.height);
    const u32 lit_scale = 2;
    if (s.lit.width != (w + lit_scale - 1) / lit_scale ||
        s.lit.height != (h + lit_scale - 1) / lit_scale) {
        return; // the scene changed size: the next combine draw makes a new copy
    }
    // A quarter of the scene's resolution: the game reads the texture's first mip level only
    // for the glossiest surfaces, the coarser ones everywhere else.
    const u32 scale = s.reflect_scale;
    const u32 tw = (w + scale - 1) / scale, th = (h + scale - 1) / scale;
    id<MTLTexture> normals = nil;
    if (s.normal_tex && std::find(s.gbuffer_targets.begin(), s.gbuffer_targets.end(),
                                  s.normal_tex) != s.gbuffer_targets.end()) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)s.normal_tex;
        if (t.width == depth.width && t.height == depth.height) {
            normals = t;
        }
    }
    id<MTLTexture> result = s.EnsureTarget(s.reflect_result, tw, th, "RtReflections", scheduler,
                                           MTLPixelFormatRGBA16Float);
    id<MTLRenderPipelineState> pipeline = s.ReflectPipeline(target.pixelFormat);
    if (!result || !pipeline) {
        Disable("reflection target or pipeline creation failed");
        return;
    }
    // The scene's region of the reflection texture.
    const float ratio = float(target.width) / float(depth.width);
    const u32 mw = std::max(1u, std::min<u32>(u32(w * ratio + 0.5f), u32(target.width)));
    const u32 mh = std::max(1u, std::min<u32>(u32(h * ratio + 0.5f), u32(target.height)));
    const bool moon = s.game_light_frame && s.game_light_frame + 2 >= s.frame;
    const auto light = s.ViewLight(in.view);
    const BounceParams params{
        .proj = in.proj,
        .prev_proj = s.lit_proj,
        .moon = {light[0], light[1], light[2], moon ? std::max(s.max_dist, s.ray_far) : 0.0f},
        .target = {float(mw), float(mh), float(s.reflect_strength * s.blend), 0.0f},
        .size = {float(w), float(h)},
        .jitter = in.jitter,
        .prev_jitter = s.lit_jitter,
        .trace_size = {tw, th},
        .scale = scale,
        .mode = 0,
        .frame = u32(s.frame),
        .has_lit = 1,
        .has_normal = normals ? 1u : 0u,
        .moon_scale = lit_scale,
        .range = s.reflect_range,
        .bias = s.bias,
        .clamp_to = s.bounce_clamp,
        .to_world = in.inv_view,
        .cur_to_prev = Multiply3x4(s.lit_view, in.inv_view),
    };
    if (!s.reflect_logged) {
        s.reflect_logged = true;
        std::printf("Ray tracing: reflections: traced at %ux%u into the game's reflection texture "
                    "%ux%u (%u mip levels), normals %s, moon %s\n",
                    tw, th, u32(target.width), u32(target.height), u32(target.mipmapLevelCount),
                    normals ? "from the G-buffer" : "from the depth", moon ? "known" : "unknown");
    }
    RecordReflections(params, (__bridge void*)depth, (__bridge void*)(normals ? normals : depth),
                      (__bridge void*)result, (__bridge void*)target, (__bridge void*)pipeline);
}

void RayTracing::TraceBounceLight(const LightDraw& in, void* target_ptr) {
    Impl& s = *impl;
    if (!enabled || !ShadowsOn() || !s.lit.texture || s.lit_frame + 1 != s.frame ||
        s.lit_area != s.area_changes || in.proj[0] == 0.0f || in.proj[1] == 0.0f) {
        return;
    }
    // (The frame's first trace builds the scene: this one, where no occlusion draw came first.)
    if (!s.built) {
        s.build_proj = in.proj;
    }
    if (!Build(in.view, in.inv_view) || !enabled) {
        return;
    }
    id<MTLTexture> depth = DepthOf(in);
    id<MTLTexture> target = (__bridge id<MTLTexture>)target_ptr;
    if (!depth || !target || target.textureType != MTLTextureType2D ||
        target.width != depth.width || target.height != depth.height ||
        !(target.usage & MTLTextureUsageRenderTarget) || in.proj[0] == 0.0f ||
        in.proj[1] == 0.0f) {
        if (!s.gi_logged) {
            s.gi_logged = true;
            std::printf("Ray tracing: bounce light: no scene-sized colour target or no depth on "
                        "the light draw after the ambient draw (ps %08x)\n", u32(in.ps_hash));
        }
        return;
    }
    const u32 w = in.width ? std::min<u32>(in.width, u32(depth.width)) : u32(depth.width);
    const u32 h = in.height ? std::min<u32>(in.height, u32(depth.height)) : u32(depth.height);
    const u32 lit_scale = 2;
    if (s.lit.width != (w + lit_scale - 1) / lit_scale ||
        s.lit.height != (h + lit_scale - 1) / lit_scale) {
        return;
    }
    const u32 scale = s.gi_scale;
    const u32 tw = (w + scale - 1) / scale, th = (h + scale - 1) / scale;
    id<MTLTexture> normals = nil;
    if (s.normal_tex && std::find(s.gbuffer_targets.begin(), s.gbuffer_targets.end(),
                                  s.normal_tex) != s.gbuffer_targets.end()) {
        id<MTLTexture> t = (__bridge id<MTLTexture>)s.normal_tex;
        if (t.width == depth.width && t.height == depth.height) {
            normals = t;
        }
    }
    Impl::Target& out = s.gi_history[s.gi_next];
    Impl::Target& prev = s.gi_history[s.gi_next ^ 1];
    const bool usable = prev.texture && prev.width == tw && prev.height == th &&
                        s.gi_frame + 1 == s.frame && s.gi_area == s.area_changes;
    id<MTLTexture> result =
        s.EnsureTarget(s.gi_result, tw, th, "RtBounce", scheduler, MTLPixelFormatRGBA16Float);
    id<MTLTexture> filtered = s.EnsureTarget(s.gi_filtered, tw, th, "RtBounceFiltered", scheduler,
                                             MTLPixelFormatRGBA16Float);
    id<MTLTexture> history_out =
        s.EnsureTarget(out, tw, th, "RtBounceHistory", scheduler, MTLPixelFormatRGBA16Float);
    id<MTLRenderPipelineState> pipeline = s.GiPipeline(target.pixelFormat);
    if (!result || !filtered || !history_out || !pipeline) {
        Disable("bounce light target or pipeline creation failed");
        return;
    }
    id<MTLTexture> history_in = usable ? prev.texture : result;
    s.gi_frame = s.frame;
    s.gi_area = s.area_changes;
    s.gi_next ^= 1;
    const bool moon = s.game_light_frame && s.game_light_frame + 2 >= s.frame;
    const auto light = s.ViewLight(in.view);
    const BounceParams params{
        .proj = in.proj,
        .prev_proj = s.lit_proj,
        .moon = {light[0], light[1], light[2], moon ? std::max(s.max_dist, s.ray_far) : 0.0f},
        .target = {float(w), float(h), float(s.gi_strength * s.blend), s.gi_max_history},
        .size = {float(w), float(h)},
        .jitter = in.jitter,
        .prev_jitter = s.lit_jitter,
        .trace_size = {tw, th},
        .scale = scale,
        .mode = 1,
        .frame = u32(s.frame),
        .has_lit = 1,
        .has_normal = normals ? 1u : 0u,
        .moon_scale = lit_scale,
        .range = s.gi_range,
        .bias = s.bias,
        .clamp_to = s.gi_clamp,
        .to_world = in.inv_view,
        .cur_to_prev = Multiply3x4(s.lit_view, in.inv_view),
    };
    if (!s.gi_logged) {
        s.gi_logged = true;
        std::printf("Ray tracing: bounce light: traced at %ux%u (rays of %.1f), added to the "
                    "diffuse light %ux%u format %lu before ps %08x\n",
                    tw, th, s.gi_range, u32(target.width), u32(target.height),
                    (unsigned long)target.pixelFormat, u32(in.ps_hash));
    }
    if (s.mode == 9 && s.view_ps == Impl::ViewBounce) {
        s.last_view = filtered;
        s.last_view_size = {float(tw), float(th)};
    }
    Impl::Slot& slot = s.slots[s.slot];
    ++s.total_traces;
    Impl::TimingSlot* timing = s.frame_timing;
    const u32 stage = 6;
    const bool timed = timing && !timing->stage[stage];
    if (timed) {
        timing->stage[stage] = true;
        ++timing->expected;
    }
    struct Cmd {
        Impl* s;
        Impl::Slot* slot;
        Impl::TimingSlot* timing;
        void* sample_buffer;
        u32 sample_base;
        BounceParams params;
        bool usable;
        void* depth;
        void* normals;
        void* result;
        void* history_in;
        void* history_out;
        void* filtered;
        void* target;
        void* pipeline;
    };
    const Cmd f{&s,
                &slot,
                timed ? timing : nullptr,
                timed ? s.timestamps->Native() : nullptr,
                s.frame_timing_index * Impl::SamplesPerFrame + stage * 2,
                params,
                usable,
                (__bridge void*)depth,
                (__bridge void*)(normals ? normals : depth),
                (__bridge void*)result,
                (__bridge void*)history_in,
                (__bridge void*)history_out,
                (__bridge void*)filtered,
                target_ptr,
                (__bridge void*)pipeline};
    scheduler.EndRendering();
    scheduler.Record([f](Metal::Encoder& e) {
        Impl& s = *f.s;
        @autoreleasepool {
            e.EndEncoding();
            id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();
            id<MTLCounterSampleBuffer> samples =
                (__bridge id<MTLCounterSampleBuffer>)f.sample_buffer;
            MTLComputePassDescriptor* tpd = [MTLComputePassDescriptor computePassDescriptor];
            tpd.dispatchType = MTLDispatchTypeSerial;
            if (samples) {
                tpd.sampleBufferAttachments[0].sampleBuffer = samples;
                tpd.sampleBufferAttachments[0].startOfEncoderSampleIndex = f.sample_base;
                tpd.sampleBufferAttachments[0].endOfEncoderSampleIndex = f.sample_base + 1;
            }
            const MTLSize grid = MTLSizeMake(f.params.trace_size[0], f.params.trace_size[1], 1);
            const MTLSize group = MTLSizeMake(8, 8, 1);
            id<MTLComputeCommandEncoder> t = [cb computeCommandEncoderWithDescriptor:tpd];
            t.label = @"RT bounce light";
            for (id<MTLAccelerationStructure> blas in f.slot->instanced) {
                [t useResource:blas usage:MTLResourceUsageRead];
            }
            [t setComputePipelineState:s.bounce_pso];
            [t setBytes:&f.params length:sizeof(f.params) atIndex:0];
            [t setAccelerationStructure:s.tlas atBufferIndex:1];
            [t setTexture:(__bridge id<MTLTexture>)f.depth atIndex:0];
            [t setTexture:(__bridge id<MTLTexture>)f.normals atIndex:1];
            [t setTexture:s.lit.texture atIndex:2];
            [t setTexture:s.sum_lit.texture atIndex:3];
            [t setTexture:s.sum_shadow.texture atIndex:4];
            [t setTexture:(__bridge id<MTLTexture>)f.result atIndex:5];
            [t dispatchThreads:grid threadsPerThreadgroup:group];
            BounceParams accum = f.params;
            accum.mode = f.usable ? 1 : 0;
            [t setComputePipelineState:s.bounce_accum_pso];
            [t setBytes:&accum length:sizeof(accum) atIndex:0];
            [t setTexture:(__bridge id<MTLTexture>)f.result atIndex:1];
            [t setTexture:(__bridge id<MTLTexture>)f.history_in atIndex:2];
            [t setTexture:s.lit.texture atIndex:3];
            [t setTexture:(__bridge id<MTLTexture>)f.history_out atIndex:4];
            [t dispatchThreads:grid threadsPerThreadgroup:group];
            [t setComputePipelineState:s.bounce_filter_pso];
            [t setTexture:(__bridge id<MTLTexture>)f.history_out atIndex:1];
            [t setTexture:(__bridge id<MTLTexture>)f.filtered atIndex:2];
            [t dispatchThreads:grid threadsPerThreadgroup:group];
            [t endEncoding];
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = (__bridge id<MTLTexture>)f.target;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
            r.label = @"RT bounce light add";
            [r setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)f.pipeline];
            [r setViewport:MTLViewport{0.0, 0.0, f.params.size[0], f.params.size[1], 0.0, 1.0}];
            [r setScissorRect:MTLScissorRect{0, 0, NSUInteger(f.params.size[0]),
                                             NSUInteger(f.params.size[1])}];
            [r setFragmentBytes:&f.params length:sizeof(f.params) atIndex:0];
            [r setFragmentTexture:(__bridge id<MTLTexture>)f.filtered atIndex:0];
            [r setFragmentTexture:(__bridge id<MTLTexture>)f.depth atIndex:1];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [r endEncoding];
            if (f.timing) {
                Impl::TimingSlot* timing = f.timing;
                [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
                  timing->done.fetch_add(1, std::memory_order_release);
                }];
            }
        }
    });
}

void RayTracing::RecordReflections(const BounceParams& params, void* depth, void* normals,
                                   void* result, void* target, void* pipeline) {
    Impl& s = *impl;
    Impl::Slot& slot = s.slots[s.slot];
    ++s.total_traces;
    Impl::TimingSlot* timing = s.frame_timing;
    const u32 stage = 5;
    const bool timed = timing && !timing->stage[stage];
    if (timed) {
        timing->stage[stage] = true;
        ++timing->expected;
    }
    struct Cmd {
        Impl* s;
        Impl::Slot* slot;
        Impl::TimingSlot* timing;
        void* sample_buffer;
        u32 sample_base;
        BounceParams params;
        void* depth;
        void* normals;
        void* result;
        void* target;
        void* pipeline;
    };
    const Cmd f{&s,     &slot,  timed ? timing : nullptr,
                timed ? s.timestamps->Native() : nullptr,
                s.frame_timing_index * Impl::SamplesPerFrame + stage * 2,
                params, depth,  normals,
                result, target, pipeline};
    scheduler.EndRendering();
    scheduler.Record([f](Metal::Encoder& e) {
        Impl& s = *f.s;
        @autoreleasepool {
            e.EndEncoding();
            id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)e.CommandBuffer();
            id<MTLCounterSampleBuffer> samples =
                (__bridge id<MTLCounterSampleBuffer>)f.sample_buffer;
            MTLComputePassDescriptor* tpd = [MTLComputePassDescriptor computePassDescriptor];
            tpd.dispatchType = MTLDispatchTypeSerial;
            if (samples) {
                tpd.sampleBufferAttachments[0].sampleBuffer = samples;
                tpd.sampleBufferAttachments[0].startOfEncoderSampleIndex = f.sample_base;
                tpd.sampleBufferAttachments[0].endOfEncoderSampleIndex = f.sample_base + 1;
            }
            id<MTLComputeCommandEncoder> t = [cb computeCommandEncoderWithDescriptor:tpd];
            t.label = @"RT reflections";
            for (id<MTLAccelerationStructure> blas in f.slot->instanced) {
                [t useResource:blas usage:MTLResourceUsageRead];
            }
            [t setComputePipelineState:s.bounce_pso];
            [t setBytes:&f.params length:sizeof(f.params) atIndex:0];
            [t setAccelerationStructure:s.tlas atBufferIndex:1];
            [t setTexture:(__bridge id<MTLTexture>)f.depth atIndex:0];
            [t setTexture:(__bridge id<MTLTexture>)f.normals atIndex:1];
            [t setTexture:s.lit.texture atIndex:2];
            [t setTexture:s.sum_lit.texture atIndex:3];
            [t setTexture:s.sum_shadow.texture atIndex:4];
            [t setTexture:(__bridge id<MTLTexture>)f.result atIndex:5];
            [t dispatchThreads:MTLSizeMake(f.params.trace_size[0], f.params.trace_size[1], 1)
                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [t endEncoding];
            id<MTLTexture> target = (__bridge id<MTLTexture>)f.target;
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = target;
            rp.colorAttachments[0].level = 0;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
            r.label = @"RT reflections write";
            [r setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)f.pipeline];
            [r setViewport:MTLViewport{0.0, 0.0, f.params.target[0], f.params.target[1], 0.0, 1.0}];
            [r setScissorRect:MTLScissorRect{0, 0, NSUInteger(f.params.target[0]),
                                             NSUInteger(f.params.target[1])}];
            [r setFragmentBytes:&f.params length:sizeof(f.params) atIndex:0];
            [r setFragmentTexture:(__bridge id<MTLTexture>)f.result atIndex:0];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [r endEncoding];
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b generateMipmapsForTexture:target];
            [b endEncoding];
            if (f.timing) {
                Impl::TimingSlot* timing = f.timing;
                [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
                  timing->done.fetch_add(1, std::memory_order_release);
                }];
            }
        }
    });
}

void RayTracing::Trace(void* color_ptr, void* depth_ptr, u32 width, u32 height,
                       const std::array<float, 4>& proj, const std::array<float, 12>& view,
                       const std::array<float, 12>& inv_view, const std::array<float, 2>& jitter) {
    if (!enabled || !impl->warm || impl->traced_debug || !depth_ptr || !width || !height) {
        return;
    }
    Impl& s = *impl;
    s.traced_debug = true;
    id<MTLTexture> depth = (__bridge id<MTLTexture>)depth_ptr;
    id<MTLTexture> color = (__bridge id<MTLTexture>)color_ptr;
    if (proj[0] == 0.0f || proj[1] == 0.0f || depth.width < width || depth.height < height) {
        return;
    }
    if (!s.built) {
        s.build_proj = proj;
    }
    if (!Build(view, inv_view) || !enabled || s.mode == 0 || !ShadowsOn()) {
        return;
    }
    if (s.mode == 3 || s.mode == 5) {
        s.scale = s.scale_shadow; // the moon trace's resolution
    }
    const u32 tw = (width + s.scale - 1) / s.scale, th = (height + s.scale - 1) / s.scale;
    id<MTLTexture> result = s.EnsureTarget(s.debug_result, tw, th, "RtDebug", scheduler);
    if (!result) {
        Disable("debug target allocation failed");
        return;
    }
    id<MTLRenderPipelineState> composite = nil;
    if (color && color.textureType == MTLTextureType2D && color.width >= width &&
        color.height >= height && (color.usage & MTLTextureUsageRenderTarget)) {
        composite = s.CompositePipelines(color.pixelFormat).over;
        if (!composite) {
            Disable("debug composite pipeline creation failed");
            return;
        }
    }
    if (!composite && !s.composite_warned) {
        s.composite_warned = true;
        std::printf("Ray tracing: debug view not composited (scene colour %ux%u format %lu usage "
                    "%lu: not a 2D render target); tracing still runs\n",
                    color ? u32(color.width) : 0, color ? u32(color.height) : 0,
                    color ? (unsigned long)color.pixelFormat : 0ul,
                    color ? (unsigned long)color.usage : 0ul);
    }
    const auto light = s.ViewLight(view);
    const bool moon = s.mode != 1 && s.mode != 6; // 3, 4: the moon trace's parameters
    const TraceParams params{
        .proj = proj,
        .light = {light[0], light[1], light[2], s.mode == 6 ? s.ao_radius : s.max_dist},
        .size = {float(width), float(height)},
        .jitter = jitter,
        .trace_size = {tw, th},
        .mode = s.mode,
        .scale = s.scale,
        .range = s.range,
        .bias = s.bias,
        .frame = s.mode == 9 ? s.view_at : u32(s.frame),
        .rays = s.mode == 9 ? s.view_channel : moon ? s.rays : s.mode == 6 ? s.ao_rays : 1,
        .cone = s.mode == 9 ? s.view_gain : moon ? s.cone : 0.0f,
        .depth_tol = s.depth_tol,
        .mask_size = s.mode == 4 && s.last_mask ? s.last_mask_size
                     : s.mode == 9 && s.last_view ? s.last_view_size
                     : s.mode == 6 && s.last_ao   ? s.last_ao_size
                                                : std::array<float, 2>{float(width), float(height)},
        .to_world = inv_view,
        .ray_far = moon ? s.ray_far : 0.0f,
        .ray_per_depth = moon ? s.ray_per_depth : 0.0f,
    };
    RecordTrace(params, depth_ptr, (__bridge void*)result, color_ptr, (__bridge void*)composite,
                false, s.mode == 4   ? (__bridge void*)s.last_mask
                       : s.mode == 9 ? (__bridge void*)s.last_view
                       : s.mode == 6 ? (__bridge void*)s.last_ao
                                     : nullptr,
                {});
}

} // namespace Vulkan
