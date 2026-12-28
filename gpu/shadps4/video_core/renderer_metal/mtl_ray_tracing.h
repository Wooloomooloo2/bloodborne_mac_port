// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport: ray-traced moon shadows in the native Metal renderer (0.8; measurements and history in
// docs/spikes/RT_METAL_SPIKE.md and docs/FINDINGS.md).
//
// Created on Apple9 GPUs (M3 and newer; BbSettings::ClassifyRtChip) whatever the on/off state:
// ray_tracing=auto|on|off (bbport.ini, BB_RT=1/0) only sets the start of BbSettings::rt_live,
// which F10 and the overlay flip live (SetShadows / ToggleShadows; not saved).
//
// The accepted G-buffer draws (triangle lists whose clip positions object motion stores,
// vk_object_motion.h) each get a BLAS in world space, cached by object motion's draw identity
// and gathered on the GPU from the positions; skinned draws are refit, new ones built within a
// per-frame GPU time budget (QualityFor). Only draws that need it store positions (a miss, a
// skinned or changed palette, a refresh). The TLAS holds this frame's draws plus the persistent
// scene: undrawn static entries near the camera, kept as built (RtCachePolicy,
// mtl_rt_cache_policy.h, which also orders eviction under the pool cap). Nothing is captured,
// allocated or built until the shadows are first turned on this session (Capturing); from then
// on the scene is built and kept current while they are off, so turning them on again is instant
// (the traced shadow fades in).
//
// While on, at the game's shadowed directional light draw (DDirLightShadowed1, found by its
// constant buffers) the TLAS is built and the moon's visibility, traced toward the game's own
// light direction with a few rays over the moon's disc, replaces the cascade shadow (.z) of the
// screen-space shadow mask that draw samples. While off nothing is traced and the mask stays the
// game's. Any failure (acceleration structure, pipeline, buffer) turns ray tracing off for the
// session (Disable).
//
// The approach (gather from object-motion positions, clip -> view as (x / xs, y / ys, w), the
// BLAS cache, the light buffers and the shadow mask) follows Joao vitor alves' Vulkan path tracer
// for the Windows port (GPL-2.0, github.com/Joaovitor404silva/bloodborne-pc-path-tracing,
// rt/rt_geometry.h, rt_gather.comp, rt_blas_cache.h, rt_lights.h); the Metal plumbing is ours.

#pragma once

#include <array>
#include <memory>
#include <utility>
#include "common/types.h"
#include "video_core/renderer_metal/mtl_object.h"
#include "video_core/renderer_vulkan/motion_history.h"

namespace Metal {
class Device;
}

namespace Vulkan {

class Scheduler;
namespace RtShaders {
struct TraceParams;
struct AccumParams;
struct RtLight;
struct BounceParams;
}

class RayTracing {
public:
    /// The ray tracer exists and has not failed: the Metal renderer on a GPU that is not
    /// RtSupport::Unsupported (BbSettings::rt_support), whether the shadows are on or off. Read
    /// by object motion (positions are then needed whatever the menu says), F10 and the overlay.
    [[nodiscard]] static bool Active() noexcept;
    /// Disable ran (or creation failed on a supported GPU): off for the rest of the session and
    /// turning it on is refused; F10 and the overlay show "unavailable".
    [[nodiscard]] static bool Unavailable() noexcept;
    /// Active() and the shadows were on once this session: the scene is captured and built
    /// (also while off). Before that nothing is captured, allocated or built, and the pipeline
    /// cache warms no motion variants.
    [[nodiscard]] static bool Capturing() noexcept;
    /// The instance while Active(), for the upscaler's hook; else null.
    static RayTracing* Instance() noexcept;

    /// Classifies the GPU (stores BbSettings::rt_support), sets rt_live from ray_tracing
    /// (ResolveRtStart) and, unless Unsupported, creates the kernels and buffers.
    RayTracing(Metal::Device& device, Scheduler& scheduler);
    ~RayTracing();

    [[nodiscard]] bool Enabled() const noexcept {
        return enabled;
    }
    /// Turns ray tracing off for the session: rt_live = false, Unavailable(), no more work;
    /// logs `Ray tracing: off for this session (<reason>)` once.
    void Disable(const char* reason);
    /// The persistent scene's keep radius (BB_RT_KEEP_RADIUS at creation; 0: off). Debug/tests.
    void SetKeepRadius(float radius);
    /// How the traced moon shadow goes into the game's mask: the darker of both (the default;
    /// BB_RT_SHADOW_MIN=0 at creation: false) or in place of the game's. Debug/tests.
    void SetShadowMin(bool min);
    [[nodiscard]] bool ShadowMin() const noexcept;
    /// Static scenery blocks the game's local lights too (BB_RT_LIGHTS_STATIC; default: only
    /// skinned draws do). For tests and experiments.
    void SetLightsStatic(bool on);
    /// The late-frame skip with a fixed threshold in ms in place of the default (1.3 x the usual
    /// interval; BB_RT_LATE_MS), 0 = off: a frame starting more than this after the previous one
    /// does no capture, builds or refits (RtLateSkip, at most 2 in a row). Debug/tests.
    void SetLateSkip(double late_ms);
    /// Object motion's position capacity per frame while ray tracing (BB_RT_POSITIONS).
    static u32 PositionsPerFrame(u32 normal);
    /// Object motion's draw parameters per frame while ray tracing.
    static u32 ParamsPerFrame(u32 normal);

    /// Frame boundary (the display pass, with ObjectMotion::OnFrameStart).
    void OnFrameStart();

    /// Object motion only stores positions for the ray tracer: the menu's object motion is off
    /// (and not BB_RT_VECTORS=1). Pipelines then take a vertex-only motion variant (key value 2:
    /// no motion attachment, no fragment output, no history loads). Fixed for the session.
    [[nodiscard]] static bool PositionsOnly() noexcept;

    /// Per-draw pipeline variants (PositionsOnly and not BB_RT_PERDRAW=0): a G-buffer draw takes
    /// the vertex-only motion variant only when the ray tracer wants its positions this frame;
    /// every other draw keeps the exact baseline pipeline. Decided at pipeline selection (any
    /// thread) by WantsVariant from a snapshot published at each frame start.
    [[nodiscard]] static bool PerDrawVariants() noexcept;
    /// Whether the draw identified by (vertex shader, index base address, index count,
    /// instances) wants positions this frame: unknown draws (cache misses) do, cached static ones
    /// do not, changing ones on their refit frames do.
    [[nodiscard]] static bool WantsVariant(u64 vs, u64 index_base, u32 index_count,
                                           u32 instances);

    /// Pipeline-cache events for the per-frame CSV (BB_RT_CSV): a variant compiled because a
    /// draw wanted it, compiled ahead in the background (warm), or not ready (baseline used).
    enum VariantEvent : u32 { VariantCompile, VariantWarm, VariantFallback };
    static void NoteVariant(VariantEvent event) noexcept;

    /// Capture frame: every G-buffer pipeline uses its object-motion variant (so draws without a
    /// bone palette can store positions for a new BLAS). Read by the pipeline cache on any
    /// thread. Only without per-draw variants (menu object motion on), after a frame that missed
    /// positions.
    static bool CaptureAll() noexcept;
    /// The live on/off of the ray-traced moon shadow: BbSettings::rt_live (F10 and the overlay;
    /// never saved). Turning it on is refused while not Active().
    static void ToggleShadows() noexcept;
    static void SetShadows(bool on) noexcept;
    [[nodiscard]] static bool ShadowsOn() noexcept;
    /// GPU milliseconds of ray tracing per frame (BLAS + TLAS builds + trace), averaged over the
    /// last 30 timed frames, for the overlay; 0 before the first measurement or without GPU
    /// timestamps (BB_RT_TIMING=0).
    [[nodiscard]] static float LastCostMs() noexcept;

    /// Totals since creation, for tests and the log.
    struct Counters {
        u64 builds{};  ///< BLAS builds recorded
        u64 refits{};  ///< BLAS refits recorded
        u64 traces{};  ///< trace dispatches (moon shadow or debug view)
        u32 cached{};  ///< BLAS cache entries now
        u64 pool_bytes{};      ///< BLAS pool bytes now
        u64 allocated_bytes{}; ///< soup, scratch, records, instances and TLAS (0 until first on)
        u64 pool_cap{};        ///< BLAS pool cap (RtPoolCap, or BB_RT_BLAS_MB)
        u32 instances{};       ///< TLAS instances of the last built frame
        u32 kept{};            ///< of those, entries not drawn that frame (persistent scene)
        u32 kept_overlap{};    ///< kept candidates dropped as duplicates of drawn entries
        u32 keep_candidates{}; ///< undrawn entries the policy kept before the overlap and cap
        float keep_us{};       ///< CPU microseconds of the persistent-scene block (0: skipped)
        u64 area_changes{};    ///< area changes seen (RtCachePolicy::OnAreaChange)
        u64 skipped_late{};    ///< frames without new work after a late frame (RtLateSkip)
    };
    [[nodiscard]] Counters GetCounters() const noexcept;

    /// A G-buffer draw (its pipeline may lack the motion variant on frames without capture).
    struct DrawInput {
        Motion::Draw key{}; ///< object motion's draw identity (the BLAS cache key, + occurrence)
        bool skinned{};     ///< character-size bone palette: refit every frame
        u64 palette{};      ///< hash of a small bone palette (0: none): refit when it changes
        bool triangle_list{};
        bool indexed{};
        bool index16{};
        bool restart{};
        u32 index_count{};
        s32 base_vertex{};
        Metal::BufferRef indices{}; ///< at the first index (indexed draws)
        u64 index_base{};           ///< the index base register (WantsVariant's identity)
        u32 bones{};                ///< bones in its palette(s) (48 bytes each), for the refit log
        const float* model{};       ///< 3x4 rows of the 416-byte model constants or null
        const float* inv_view{};    ///< the camera's view-to-world 3x4 rows or null
        /// Its pixel shader can kill pixels (RtAlphaTested: the discard flag or the game's
        /// DB_SHADER_CONTROL.KILL_ENABLE; alpha-tested foliage, cards, ground clutter, dithered
        /// fades): in the TLAS
        /// under RtMaskAlpha; where only such geometry is in a shadow ray's way the pixel keeps
        /// the game's cascade shadow (made with the alpha test). The tracer tests no alpha.
        bool alpha_tested{};
    };
    /// Registers the draw; true when its positions are wanted this frame (a miss, an update or a
    /// refresh): the rasterizer then gives it an object-motion parameter and calls SetPositions.
    bool AddDraw(const DrawInput& draw);
    /// The last added draw's object-motion parameter (8 u32: store, load, vertices, flags, first
    /// vertex, first instance, instances, 0).
    void SetPositions(const u32* param);
    /// A colour target of a G-buffer pass this frame (to tell the shadow mask from them).
    void NoteGBufferTarget(void* texture);

    /// The game's light accumulation vertex shader (GXLightAcc.vpo).
    static bool IsLightVs(u64 pgm_hash) noexcept {
        return u32(pgm_hash) == 0x8747a367u;
    }
    /// A light accumulation draw, before its render pass: fragment constant buffers (size,
    /// guest data), the textures bound to it (id<MTLTexture>), the scene size it draws, the
    /// camera. Reads the moon's direction from cbLight; on the shadowed directional draw builds
    /// the frame's acceleration structures and, while ShadowsOn(), writes the traced shadow into
    /// its mask.
    struct LightDraw {
        u64 ps_hash{};
        const std::pair<u32, const void*>* buffers{};
        u32 num_buffers{};
        void* const* textures{};
        u32 num_textures{};
        /// The draw's colour render targets (id<MTLTexture>), in attachment order.
        void* const* targets{};
        u32 num_targets{};
        u32 width{}, height{};
        std::array<float, 4> proj{};
        std::array<float, 12> view{}, inv_view{};
        std::array<float, 2> jitter{};
    };
    void OnLightDraw(const LightDraw& draw);

    /// Builds this frame's acceleration structures (if the light draw has not) and, while
    /// ShadowsOn() with BB_RT_DEBUG=1, runs the primary-ray distance view over `width` x `height`
    /// pixels of `depth` (id<MTLTexture>, depth in red), composited into `color` (a render target) with a render
    /// pass. `proj`: CameraMotion's x scale, y scale, z scale, z offset; `view` / `inv_view`: the
    /// game's world to view and view to world (3x4 rows); `jitter`: pixels (x right, y down).
    void Trace(void* color, void* depth, u32 width, u32 height, const std::array<float, 4>& proj,
               const std::array<float, 12>& view, const std::array<float, 12>& inv_view,
               const std::array<float, 2>& jitter);

private:
    /// The buffers and the TLAS, at the first turn-on. Null, or the failure (for Disable).
    const char* Allocate();
    /// This frame's cache decisions, BLAS builds/refits and TLAS (once a frame). True when the
    /// TLAS has instances.
    bool Build(const std::array<float, 12>& view, const std::array<float, 12>& inv_view);
    /// A trace dispatch into `result`, then (with `pipeline`) a fullscreen pass into `target`:
    /// the debug composite, or with `mask` the moon shadow into the mask's blue channel.
    /// What a trace pass does beyond the defaults (the moon mask or a debug view).
    struct TracePass {
        /// With `accum` the result is accumulated over frames first (rt_accumulate:
        /// `history_in` -> `history_out`) and the mask pass reads `history_out`.
        const RtShaders::AccumParams* accum = nullptr;
        void* history_in = nullptr;
        void* history_out = nullptr;
        u32 stage = 2;           ///< timing stage (2 the moon or debug trace, 3 ambient occlusion,
                                 ///< 4 local lights)
        /// rt_lights instead of rt_trace: the lights (this frame's view space).
        const RtShaders::RtLight* lights = nullptr;
        u32 num_lights = 0;
        float strength = -1.0f;  ///< the target pass's weight; negative: the moon mask's
        void* copy_to = nullptr; ///< copy the target here after its pass (a debug view)
        const char* label = nullptr;
    };
    void RecordTrace(const RtShaders::TraceParams& params, void* depth, void* result, void* target,
                     void* pipeline, bool mask, void* show, const TracePass& pass);
    /// The game's occlusion composite draw (GXRend_CompositeShadowMask): ray-traced ambient
    /// occlusion into the red channel of the occlusion texture it and the local lights sample.
    void OnOcclusionDraw(const LightDraw& draw);
    /// One of the game's local-light draws: its lights are kept for the next frame; before the
    /// first of a frame the lights' visibility (rt_lights) is multiplied into the red channel of
    /// the occlusion texture the local-light shaders multiply their sum by.
    void OnLocalLightDraw(const LightDraw& draw, const float* lights, u32 bytes);
    /// The game's ambient light draw (3fe9e964): the traced reflections go into the screen-space
    /// reflection texture it blends into the specular.
    void OnAmbientDraw(const LightDraw& draw);
    /// The game's combine draw (32e47788): its colour inputs are the frame's lit scene, copied
    /// for the next frame's reflection and bounce rays.
    void OnCombineDraw(const LightDraw& draw);
    /// rt_bounce over the trace pixels into `result`, then rt_reflect into `target`'s first
    /// mip level and its other levels made from it.
    /// The bounce light (traced, accumulated, filtered) added to `target`, the diffuse light
    /// accumulation, before the light draw `draw` that follows the ambient draw.
    void TraceBounceLight(const LightDraw& draw, void* target);
    void RecordReflections(const RtShaders::BounceParams& params, void* depth, void* normals, void* result,
                           void* target, void* pipeline);

    struct Impl;
    Metal::Device& device;
    Scheduler& scheduler;
    bool enabled = false;
    std::unique_ptr<Impl> impl;
};

} // namespace Vulkan
