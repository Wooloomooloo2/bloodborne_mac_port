// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport: the ray tracer's persistent scene (mtl_ray_tracing.h): which BLAS cache entries not
// drawn this frame stay in the TLAS, which leave the cache when idle, and in which order they go
// when the pool is full. Pure (no Metal) so tests/test_rt_metal.mm checks it without a GPU.
//
// The game only draws what the camera sees, but the moon's shadows also come from what is
// behind it: static entries drawn lately and near the camera stay in the TLAS while off screen.
// Characters (skinned) do not: their pose off screen is stale. After an area change (lamp
// travel, a loading screen) nothing undrawn is kept and those entries go first.

#pragma once

#include <algorithm>
#include <cmath>
#include <span>
#include <vector>
#include "common/types.h"

namespace Vulkan {

/// What the policy needs to know about a cache entry this frame.
struct RtCacheEntryInfo {
    u64 bytes;            ///< its BLAS's size in the pool
    u64 last_used_frame;  ///< the last frame it was drawn
    float distance;       ///< camera to its world-space bounds centre (+inf: not known yet)
    bool skinned;         ///< a character (its pose changes): never kept while not drawn
    bool drawn_this_frame;
};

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
    /// keep_radius of the camera and drawn since the last area change.
    [[nodiscard]] bool KeepInTlas(const RtCacheEntryInfo& e) const noexcept {
        if (e.drawn_this_frame) {
            return true;
        }
        if (OldArea(e) || e.skinned || !(e.distance <= keep_radius)) {
            return false;
        }
        return Idle(e) <= idle_frames;
    }

    /// Leaves the cache now (no pool pressure needed): not drawn, not kept, and unused for more
    /// than evict_frames.
    [[nodiscard]] bool Expired(const RtCacheEntryInfo& e) const noexcept {
        return !e.drawn_this_frame && !KeepInTlas(e) && Idle(e) > evict_frames;
    }

    /// Entries (indices into `entries`) to evict, in order, so that `bytes_needed` more fits
    /// under the pool cap: entries of a previous area first, then those not kept (outside the
    /// radius, characters, idle), then kept ones; oldest first within each, then farthest.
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
            return OldArea(e) ? 0 : !KeepInTlas(e) ? 1 : 2;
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
