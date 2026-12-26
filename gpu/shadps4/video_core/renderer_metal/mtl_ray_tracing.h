// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport SPIKE (docs/spikes/RT_METAL_SPIKE.md): hardware ray tracing in the native Metal renderer,
// to measure whether ray-traced moon shadows fit a 60 FPS frame on M3+ GPUs. Throwaway code.
//
// BB_RT=1 only. Per frame the accepted G-buffer draws (triangle lists whose clip positions object
// motion stored, vk_object_motion.h) are gathered on the GPU into a view-space triangle soup, one
// MTLPrimitiveAccelerationStructure is built from it, and a debug / shadow kernel traces against
// it at scene resolution right before the temporal upscaler (TemporalUpscaler::Run/RunScaled).
//
// The approach (gather from object-motion positions, clip -> view as (x / xs, y / ys, w), one
// acceleration structure per frame, debug view whose edges sit on the rasterised ones) follows
// Joao vitor alves' Vulkan path tracer for the Windows port (GPL-2.0,
// github.com/Joaovitor404silva/bloodborne-pc-path-tracing, rt/rt_geometry.h, rt_gather.comp);
// the Metal plumbing here is our own.

#pragma once

#include <array>
#include <memory>
#include "common/types.h"
#include "video_core/renderer_metal/mtl_object.h"

namespace Metal {
class Device;
}

namespace Vulkan {

class Scheduler;

class RayTracing {
public:
    /// BB_RT=1 and the device can trace (set by the constructor; cleared by Disable). Read by the
    /// pipeline cache and the rasterizer: every motion-capable G-buffer draw then stores its
    /// positions (as BB_OBJECT_MOTION_ALL=1), and the object-motion menu setting is not needed.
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

    /// A G-buffer draw with an object-motion parameter (`param`: ObjectMotion's 8 u32: store,
    /// load, vertices, flags, first vertex, first instance, instances, 0).
    struct DrawInput {
        const u32* param{};
        bool triangle_list{};
        bool indexed{};
        bool index16{};
        bool restart{};
        u32 index_count{};
        s32 base_vertex{};
        Metal::BufferRef indices{}; ///< at the first index (indexed draws)
    };
    void AddDraw(const DrawInput& draw);

    /// Builds this frame's acceleration structure and runs the trace pass over `width` x `height`
    /// pixels of `depth` (id<MTLTexture>, depth in red), blending the result into `color`
    /// (id<MTLTexture>) when it is shader-writable. Once per frame; records in order on the
    /// scheduler. `proj`: CameraMotion's x scale, y scale, z scale, z offset; `view`: world to
    /// view (3x4 rows), for BB_RT_LIGHT_WORLD; `jitter`: pixels (x right, y down).
    void Trace(void* color, void* depth, u32 width, u32 height, const std::array<float, 4>& proj,
               const std::array<float, 12>& view, const std::array<float, 2>& jitter);

private:
    struct Impl;
    Metal::Device& device;
    Scheduler& scheduler;
    bool enabled = false;
    std::unique_ptr<Impl> impl;
};

} // namespace Vulkan
