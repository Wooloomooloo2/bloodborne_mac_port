// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport SPIKE (docs/spikes/RT_METAL_SPIKE.md): hardware ray tracing in the native Metal renderer,
// to measure whether ray-traced moon shadows fit a 60 FPS frame on M3+ GPUs. Throwaway code.
//
// BB_RT=1 only. The accepted G-buffer draws (triangle lists whose clip positions object motion
// stored, vk_object_motion.h) each get a BLAS, cached by object motion's draw identity and built
// in the view space of the frame that built it (gathered on the GPU from the positions). Each
// frame emits one TLAS instance per draw with transform view_now * inverse(view_built) (the
// game's camera, CameraMotion), refits skinned draws, builds new ones within a triangle budget.
// Only draws that need it store positions (a miss, a skinned or changed palette, a refresh):
// cached static draws keep the motion they get without ray tracing (camera motion).
//
// BB_RT_SHADOWS=1: at the game's directional light draw (DDirLightShadowed1, found by its
// constant buffers) the TLAS is built and the moon's visibility, traced toward the game's own
// light direction with a few rays over the moon's disc, replaces the cascade shadow (.z) of the
// screen-space shadow mask that draw samples. F10 (ToggleShadows) flips it live; the
// acceleration structures stay current while off. Debug views (BB_RT_DEBUG) run at the temporal
// upscaler (TemporalUpscaler::Run/RunScaled) as before.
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
namespace RtSpike {
struct TraceParams;
}

class RayTracing {
public:
    /// BB_RT=1 and the device can trace (set by the constructor; cleared by Disable). Read by the
    /// pipeline cache and the rasterizer; the object-motion menu setting is then not needed.
    static bool Active() noexcept;
    /// The instance while Active(), for the upscaler's hook; else null.
    static RayTracing* Instance() noexcept;

    RayTracing(Metal::Device& device, Scheduler& scheduler);
    ~RayTracing();

    [[nodiscard]] bool Enabled() const noexcept {
        return enabled;
    }
    /// Turns ray tracing off for the session, logging `Ray tracing: off (<reason>)`.
    void Disable(const char* reason);
    /// Object motion's position capacity per frame while ray tracing (BB_RT_POSITIONS).
    static u32 PositionsPerFrame(u32 normal);
    /// Object motion's draw parameters per frame while ray tracing.
    static u32 ParamsPerFrame(u32 normal);

    /// Frame boundary (the display pass, with ObjectMotion::OnFrameStart).
    void OnFrameStart();

    /// BB_RT_OFF bits: switch one piece of the ray tracer off while BB_RT=1 stays on (bisecting
    /// its overhead; docs/spikes/RT_METAL_SPIKE.md).
    enum OffBit : u32 {
        OffCaptureFrames = 1u << 0, ///< never a capture frame (no motion variants for all draws)
        OffPlainDraws = 1u << 1,    ///< draws without the motion variant are not tracked
        OffDraws = 1u << 2,         ///< the rasterizer hands no draw to the ray tracer
        OffLightHook = 1u << 3,     ///< no light-pass hook (no game moon, no moon shadow)
        OffStores = 1u << 4,        ///< the ray tracer asks for no position stores
    };
    [[nodiscard]] static bool Off(u32 bits) noexcept;
    /// Object motion only stores positions for the ray tracer: the menu's object motion is off
    /// (and not BB_RT_VECTORS=1). Pipelines then take a vertex-only motion variant (key value 2:
    /// no motion attachment, no fragment output, no history loads).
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
    /// thread. Off in steady state (BB_RT_CAPTURE=2, the default).
    static bool CaptureAll() noexcept;
    /// The live A/B of the ray-traced moon shadow (F10; the overlay can call these too).
    static void ToggleShadows() noexcept;
    static void SetShadows(bool on) noexcept;
    [[nodiscard]] static bool ShadowsOn() noexcept;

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
        const float* model{};       ///< 3x4 rows of the 416-byte model constants (skeletons) or null
        const float* inv_view{};    ///< the camera's view-to-world 3x4 rows or null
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
    /// camera. Reads the moon's direction from cbLight; on the shadowed directional draw with
    /// BB_RT_SHADOWS=1 builds the TLAS and writes the traced shadow into its mask.
    struct LightDraw {
        u64 ps_hash{};
        const std::pair<u32, const void*>* buffers{};
        u32 num_buffers{};
        void* const* textures{};
        u32 num_textures{};
        u32 width{}, height{};
        std::array<float, 4> proj{};
        std::array<float, 12> view{}, inv_view{};
        std::array<float, 2> jitter{};
    };
    void OnLightDraw(const LightDraw& draw);

    /// Builds this frame's acceleration structures (if the light draw has not) and runs a debug
    /// view (BB_RT_DEBUG 1 distance, 2 shadow) over `width` x `height` pixels of `depth`
    /// (id<MTLTexture>, depth in red), composited into `color` (a render target) with a render
    /// pass. `proj`: CameraMotion's x scale, y scale, z scale, z offset; `view` / `inv_view`: the
    /// game's world to view and view to world (3x4 rows); `jitter`: pixels (x right, y down).
    void Trace(void* color, void* depth, u32 width, u32 height, const std::array<float, 4>& proj,
               const std::array<float, 12>& view, const std::array<float, 12>& inv_view,
               const std::array<float, 2>& jitter);

private:
    /// This frame's cache decisions, BLAS builds/refits and TLAS (once a frame). True when the
    /// TLAS has instances.
    bool Build(const std::array<float, 12>& view, const std::array<float, 12>& inv_view);
    /// A trace dispatch into `result`, then (with `pipeline`) a fullscreen pass into `target`:
    /// the debug composite, or with `mask` the moon shadow into the mask's blue channel.
    void RecordTrace(const RtSpike::TraceParams& params, void* depth, void* result, void* target,
                     void* pipeline, bool mask);

    struct Impl;
    Metal::Device& device;
    Scheduler& scheduler;
    bool enabled = false;
    std::unique_ptr<Impl> impl;
};

} // namespace Vulkan
