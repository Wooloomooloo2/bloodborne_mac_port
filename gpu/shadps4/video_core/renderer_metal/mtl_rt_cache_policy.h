// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport: the ray tracer's persistent scene (mtl_ray_tracing.h): which BLAS cache entries not
// drawn this frame stay in the TLAS, which leave the cache when idle, and in which order they go
// when the pool is full. Pure (no Metal) so tests/test_rt_metal.mm checks it without a GPU.
//
// The game only draws what the camera sees, but the moon's shadows also come from what is
// behind it: static entries drawn lately, near the camera and whose shadow can reach the view
// stay in the TLAS while off screen (the others near the camera stay cached for when the camera
// turns). Characters (skinned) do not: their pose off screen is stale. After an area change
// (lamp travel, a loading screen) nothing undrawn is kept and those entries go first.

#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <span>
#include <vector>
#include "common/types.h"
#include "video_core/renderer_metal/mtl_ray_tracing_shaders.h"

namespace Vulkan {

/// What the policy needs to know about a cache entry this frame.
struct RtCacheEntryInfo {
    u64 bytes;            ///< its BLAS's size in the pool
    u64 last_used_frame;  ///< the last frame it was drawn
    float distance;       ///< camera to the nearest point of its world bounds (+inf: not known)
    bool skinned;         ///< a character (its pose changes): never kept while not drawn
    bool drawn_this_frame;
    bool shadows_view;    ///< RtCachePolicy::CanShadowView this frame
};

/// Far plane of the frustum used by CanShadowView (view-space units; conservative: the game's own
/// far plane is not known here).
inline constexpr float RtFrustumFar = 4000.0f;

/// The 6 world-space frustum planes (a, b, c, d: inside where a x + b y + c z + d >= 0) of a camera
/// with world -> view `view` (3x4 rows; view z forward) and clip x = xs * vx, y = ys * vy, w = vz:
/// left, right, bottom, top, near (vz >= 0), far (vz <= RtFrustumFar).
inline void RtFrustumPlanes(const std::array<float, 12>& view, float xs, float ys,
                            float planes[6][4]) noexcept {
    const float vs[6][4] = {{xs, 0, 1, 0},  {-xs, 0, 1, 0}, {0, ys, 1, 0},
                            {0, -ys, 1, 0}, {0, 0, 1, 0},   {0, 0, -1, RtFrustumFar}};
    for (int i = 0; i < 6; ++i) {
        // plane_world = plane_view * [view; 0 0 0 1]
        for (int c = 0; c < 4; ++c) {
            planes[i][c] = vs[i][0] * view[c] + vs[i][1] * view[4 + c] + vs[i][2] * view[8 + c];
        }
        planes[i][3] += vs[i][3];
    }
}

/// The BLAS pool cap: min(768 MiB, 4% of physical memory).
inline constexpr u64 RtPoolCap(u64 physical_bytes) noexcept {
    return std::min<u64>(u64(768) << 20, physical_bytes / 25);
}

class RtCachePolicy {
public:
    static constexpr float DefaultKeepRadius = 200.0f; ///< world units
    static constexpr u32 DefaultIdleFrames = 1800;     ///< 30 s at 60 FPS

    /// `idle_frames`: how long an undrawn static entry stays in the TLAS; `evict_frames`: how
    /// long an entry that is not kept stays in the cache (BB_RT_EVICT_FRAMES).
    RtCachePolicy(u64 pool_cap_, float keep_radius_, u32 idle_frames_, u32 evict_frames_ = 120)
        : pool_cap{pool_cap_}, keep_radius{keep_radius_}, idle_frames{idle_frames_},
          evict_frames{evict_frames_} {}

    /// The frame the following calls are about (the ray tracer's frame counter).
    void BeginFrame(u64 frame_) noexcept {
        frame = frame_;
    }
    [[nodiscard]] u64 PoolCap() const noexcept {
        return pool_cap;
    }

    /// In the TLAS this frame: drawn, or a static entry drawn within idle_frames, within
    /// keep_radius of the camera, drawn since the last area change, and whose shadow can reach
    /// the view (shadows_view).
    [[nodiscard]] bool KeepInTlas(const RtCacheEntryInfo& e) const noexcept {
        return e.drawn_this_frame || (Retained(e) && e.shadows_view);
    }

    /// Leaves the cache now (no pool pressure needed): not drawn, not retained (KeepInTlas but
    /// for the shadow test), and unused for more than evict_frames.
    [[nodiscard]] bool Expired(const RtCacheEntryInfo& e) const noexcept {
        return !e.drawn_this_frame && !Retained(e) && Idle(e) > evict_frames;
    }

    /// Whether an entry with world bounds `world_box` can shadow anything in view: the box swept
    /// away from the moon (`light_dir`: world direction toward the moon, need not be unit; zero:
    /// no moon known, false) by `length`, i.e. the AABB of the box and the box moved by
    /// -light_dir * length, is not entirely outside any of the 6 `planes` (RtFrustumPlanes).
    /// Conservative: may keep a box whose shadow misses the view, never drops one that reaches it.
    [[nodiscard]] static bool CanShadowView(const RtShaders::RtBounds& world_box,
                                            const float light_dir[3], float length,
                                            const float planes[6][4]) noexcept {
        const float len2 = light_dir[0] * light_dir[0] + light_dir[1] * light_dir[1] +
                           light_dir[2] * light_dir[2];
        if (!world_box.Valid() || !(len2 > 0.0f) || !std::isfinite(len2)) {
            return false;
        }
        const float k = length / std::sqrt(len2);
        auto lo = world_box.Min(), hi = world_box.Max();
        for (int c = 0; c < 3; ++c) {
            const float sweep = -light_dir[c] * k;
            (sweep < 0.0f ? lo : hi)[c] += sweep;
        }
        for (int i = 0; i < 6; ++i) {
            const float* p = planes[i];
            // The box corner farthest along the plane's normal.
            const float d = p[0] * (p[0] >= 0.0f ? hi[0] : lo[0]) +
                            p[1] * (p[1] >= 0.0f ? hi[1] : lo[1]) +
                            p[2] * (p[2] >= 0.0f ? hi[2] : lo[2]) + p[3];
            if (d < 0.0f) {
                return false;
            }
        }
        return true;
    }

    /// Entries (indices into `entries`) to evict, in order, so that `bytes_needed` more fits
    /// under the pool cap: entries of a previous area first, then those not kept (outside the
    /// radius, characters, idle), then retained ones (near, whether or not their shadow reaches
    /// the view this frame); oldest first within each, then farthest.
    /// Never an entry drawn this frame. Empty when it already fits; every candidate when even
    /// that is not enough (the caller checks).
    [[nodiscard]] std::vector<size_t> EvictionOrder(std::span<const RtCacheEntryInfo> entries,
                                                    u64 bytes_needed) const {
        u64 total = 0;
        std::vector<size_t> order;
        order.reserve(entries.size());
        for (size_t i = 0; i < entries.size(); ++i) {
            total += entries[i].bytes;
            if (!entries[i].drawn_this_frame) {
                order.push_back(i);
            }
        }
        if (total + bytes_needed <= pool_cap) {
            return {};
        }
        const u64 excess = total + bytes_needed - pool_cap;
        const auto rank = [&](const RtCacheEntryInfo& e) {
            return OldArea(e) ? 0 : !Retained(e) ? 1 : 2;
        };
        std::sort(order.begin(), order.end(), [&](size_t a, size_t b) {
            const auto& x = entries[a];
            const auto& y = entries[b];
            const int rx = rank(x), ry = rank(y);
            if (rx != ry) {
                return rx < ry;
            }
            if (x.last_used_frame != y.last_used_frame) {
                return x.last_used_frame < y.last_used_frame;
            }
            const float dx = std::isnan(x.distance) ? INFINITY : x.distance;
            const float dy = std::isnan(y.distance) ? INFINITY : y.distance;
            if (dx != dy) {
                return dx > dy;
            }
            return a < b;
        });
        u64 freed = 0;
        size_t n = 0;
        while (n < order.size() && freed < excess) {
            freed += entries[order[n++]].bytes;
        }
        order.resize(n);
        return order;
    }

    /// A new area (most drawn keys new, or a loading screen): every entry not drawn since this
    /// frame belongs to the old one, is not kept and goes first.
    void OnAreaChange() noexcept {
        area_frame = frame;
        area_set = true;
    }

private:
    [[nodiscard]] u64 Idle(const RtCacheEntryInfo& e) const noexcept {
        return frame > e.last_used_frame ? frame - e.last_used_frame : 0;
    }
    /// Near, static, recent, of this area: kept in the TLAS when its shadow reaches the view,
    /// kept in the cache either way.
    [[nodiscard]] bool Retained(const RtCacheEntryInfo& e) const noexcept {
        return !OldArea(e) && !e.skinned && e.distance <= keep_radius && Idle(e) <= idle_frames;
    }
    [[nodiscard]] bool OldArea(const RtCacheEntryInfo& e) const noexcept {
        return area_set && !e.drawn_this_frame && e.last_used_frame < area_frame;
    }

    u64 pool_cap;
    float keep_radius;
    u32 idle_frames;
    u32 evict_frames;
    u64 frame = 0;
    u64 area_frame = 0;
    bool area_set = false;
};

} // namespace Vulkan
