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
    /// Frames since it was last drawn in which it was in view (RtCachePolicy::CentreInView) and
    /// still not drawn: the game no longer draws it (destroyed, hidden). Time spent out of view
    /// does not count: a building behind the camera keeps its shadow however long one stands.
    u32 unseen_frames = 0;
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

/// The BLAS pool cap: min(1536 MiB, 4% of physical memory). 768 MiB churned on the traversal
/// route (2.0-2.5 evicted misses a frame); 1536 brought that to 0.4 (FINDINGS 2026-12-27).
inline constexpr u64 RtPoolCap(u64 physical_bytes) noexcept {
    return std::min<u64>(u64(1536) << 20, physical_bytes / 25);
}

/// One kept candidate as the cap ranks it (RtCachePolicy::ChooseKept).
struct RtKeepRank {
    float coverage = 0.0f; ///< ScreenCoverage of its ShadowSweep
    bool in_tlas = false;  ///< kept (in the TLAS) last frame
    float distance = 0.0f; ///< camera to its box
    u64 group = 0;         ///< its draw's identity without the occurrence (a stable tie-break)
    u64 id = 0;            ///< its full draw key hash, occurrence included (the last tie-break)
};

class RtCachePolicy {
public:
    /// World units; 0 = persistence off (BB_RT_KEEP_RADIUS=0). On by default (ruling W,
    /// 2026-12-27): without it a caster behind the camera (the tower over the owner's courtyard)
    /// left the TLAS when the camera turned and its shadow popped. With the coverage cap
    /// (DefaultKeepMax) the traversal route stays at the round 3 cost (FINDINGS rounds 4-5).
    static constexpr float DefaultKeepRadius = 200.0f;
    static constexpr float TunedKeepRadius = 200.0f;
    /// In view and not drawn for this many frames (30 s at 60 FPS): gone. Until 2026-12-28 this
    /// counted every frame since the entry was drawn, so the casters behind the camera all left
    /// 30 s after one stopped turning and their shadows with them (FINDINGS 2026-12-28).
    static constexpr u32 DefaultIdleFrames = 1800;
    /// Kept (undrawn) TLAS instances, those with the largest shadow coverage. 256: the route's
    /// cost stayed at the round 3 level, the owner's courtyard kept its shadows (round 5).
    static constexpr size_t DefaultKeepMax = 256;
    static constexpr float OverlapIoU = 0.5f;          ///< a duplicate of a drawn entry

    /// `idle_frames`: how long an undrawn static entry that is in view stays in the TLAS
    /// (RtCacheEntryInfo::unseen_frames); `evict_frames`: how
    /// long an entry that is not kept stays in the cache (BB_RT_EVICT_FRAMES).
    /// `keep_max`: at most this many undrawn entries in the TLAS (those with the largest shadow coverage: ChooseKept;
    /// BB_RT_KEEP_MAX).
    RtCachePolicy(u64 pool_cap_, float keep_radius_, u32 idle_frames_, u32 evict_frames_ = 120,
                  size_t keep_max_ = DefaultKeepMax)
        : pool_cap{pool_cap_}, keep_radius{keep_radius_}, idle_frames{idle_frames_},
          evict_frames{evict_frames_}, keep_max{keep_max_} {}
    [[nodiscard]] size_t KeepMax() const noexcept {
        return keep_max;
    }
    [[nodiscard]] u32 IdleFrames() const noexcept {
        return idle_frames;
    }

    /// Intersection over union of two world boxes; each is grown by 0.01 units per side first so
    /// flat boxes (a floor quad) have a volume.
    [[nodiscard]] static float BoxIoU(const RtShaders::RtBounds& a,
                                      const RtShaders::RtBounds& b) noexcept {
        if (!a.Valid() || !b.Valid()) {
            return 0.0f;
        }
        return BoxIoU(a.Min(), a.Max(), b.Min(), b.Max());
    }
    /// BoxIoU of decoded valid boxes (min, max).
    [[nodiscard]] static float BoxIoU(const std::array<float, 3>& alo,
                                      const std::array<float, 3>& ahi,
                                      const std::array<float, 3>& blo,
                                      const std::array<float, 3>& bhi) noexcept {
        constexpr float grow = 0.01f;
        float va = 1.0f, vb = 1.0f, vi = 1.0f;
        for (int c = 0; c < 3; ++c) {
            const float a0 = alo[c] - grow, a1 = ahi[c] + grow;
            const float b0 = blo[c] - grow, b1 = bhi[c] + grow;
            va *= a1 - a0;
            vb *= b1 - b0;
            vi *= std::max(0.0f, std::min(a1, b1) - std::max(a0, b0));
        }
        const float u = va + vb - vi;
        return u > 0.0f && std::isfinite(u) ? vi / u : 0.0f;
    }

    /// `candidate`'s centre lies in `drawn` (grown as BoxIoU grows it): necessary for IoU >= 0.5
    /// (the overlap then covers at least half of each box on every axis), so a cheap prefilter.
    [[nodiscard]] static bool ContainsCentre(const RtShaders::RtBounds& drawn,
                                             const RtShaders::RtBounds& candidate) noexcept {
        if (!drawn.Valid() || !candidate.Valid()) {
            return false;
        }
        const auto lo = drawn.Min(), hi = drawn.Max(), c = candidate.Centre();
        for (int k = 0; k < 3; ++k) {
            if (!(c[k] >= lo[k] - 0.01f && c[k] <= hi[k] + 0.01f)) {
                return false;
            }
        }
        return true;
    }

    /// The frame the following calls are about (the ray tracer's frame counter).
    void BeginFrame(u64 frame_) noexcept {
        frame = frame_;
    }
    [[nodiscard]] u64 PoolCap() const noexcept {
        return pool_cap;
    }

    /// Whether the centre of a world box is inside the view frustum (`planes`: RtFrustumPlanes).
    /// The centre, not any corner: an entry the game culled at the screen edge is not "in view
    /// and not drawn".
    [[nodiscard]] static bool CentreInView(const RtShaders::RtBounds& world_box,
                                           const float planes[6][4]) noexcept {
        const auto lo = world_box.Min(), hi = world_box.Max();
        const float c[3] = {(lo[0] + hi[0]) * 0.5f, (lo[1] + hi[1]) * 0.5f, (lo[2] + hi[2]) * 0.5f};
        for (int i = 0; i < 6; ++i) {
            const float* p = planes[i];
            if (p[0] * c[0] + p[1] * c[1] + p[2] * c[2] + p[3] < 0.0f) {
                return false;
            }
        }
        return true;
    }

    /// In the TLAS this frame: drawn, or a static entry that is not gone (in view yet undrawn
    /// for more than idle_frames), within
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

    /// The pool level idle eviction brings it back to: 3/4 of the cap (MakeRoom's pressure
    /// eviction on the build path then rarely runs).
    [[nodiscard]] u64 HighWater() const noexcept {
        return pool_cap - pool_cap / 4;
    }

    /// Entries (indices into `entries`, the whole cache) to evict at the frame start: every
    /// Expired entry of a previous area, and, while the pool is over HighWater, Expired entries
    /// of this area oldest first (then farthest) until it is not. Below the mark an expired entry
    /// of this area stays cached: evicting it after evict_frames and building it again when the
    /// camera returns was most of the route's misses (miss_evicted, 2026-12-27).
    [[nodiscard]] std::vector<size_t> IdleEvictions(std::span<const RtCacheEntryInfo> entries) const {
        u64 total = 0;
        std::vector<size_t> out, current;
        for (size_t i = 0; i < entries.size(); ++i) {
            total += entries[i].bytes;
        }
        for (size_t i = 0; i < entries.size(); ++i) {
            if (!Expired(entries[i])) {
                continue;
            }
            if (OldArea(entries[i])) {
                out.push_back(i);
                total -= entries[i].bytes;
            } else {
                current.push_back(i);
            }
        }
        if (total <= HighWater()) {
            return out;
        }
        std::sort(current.begin(), current.end(), [&](size_t a, size_t b) {
            const auto& x = entries[a];
            const auto& y = entries[b];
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
        for (const size_t i : current) {
            if (total <= HighWater()) {
                break;
            }
            out.push_back(i);
            total -= entries[i].bytes;
        }
        return out;
    }

    /// Whether an entry with world bounds `world_box` can shadow anything in view: the box swept
    /// away from the moon (`light_dir`: world direction toward the moon, need not be unit; zero:
    /// no moon known, false) by `length` (the shadow ray's length), i.e. the AABB of the box and
    /// the box moved by -light_dir * length, is not entirely outside any of the 6 `planes`
    /// (RtFrustumPlanes).
    /// `receivers` (optional; the union of the drawn boxes, RtCachePolicy::Receivers) bounds it
    /// further: a shadow
    /// ray starts at a visible point inside them and goes toward the moon, so it meets the box
    /// only after at most (box.hi - receivers.lo) / l on an axis where l > 0 (and
    /// (receivers.hi - box.lo) / -l where l < 0); the sweep stops there, and the swept box must
    /// meet the receivers. Conservative: may keep a box whose shadow misses the view, never drops
    /// one that reaches a receiver within the ray length.
    [[nodiscard]] static bool CanShadowView(const RtShaders::RtBounds& world_box,
                                            const float light_dir[3], float length,
                                            const float planes[6][4],
                                            const RtShaders::RtBounds* receivers = nullptr) noexcept {
        const RtShaders::RtBounds sw = ShadowSweep(world_box, light_dir, length, receivers);
        if (!sw.Valid()) {
            return false;
        }
        const auto lo = sw.Min(), hi = sw.Max();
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

    /// The region `world_box` can shadow (CanShadowView's sweep): the AABB of the box and the box
    /// moved by -light_dir * k, k = `length` cut short where a shadow ray from the receivers can
    /// no longer reach it, then clipped to the receivers. Empty when it reaches none (or no moon).
    [[nodiscard]] static RtShaders::RtBounds ShadowSweep(const RtShaders::RtBounds& world_box,
                                                         const float light_dir[3], float length,
                                                         const RtShaders::RtBounds* receivers) noexcept {
        const RtShaders::RtBounds none = RtShaders::RtBounds::Empty();
        const float len2 = light_dir[0] * light_dir[0] + light_dir[1] * light_dir[1] +
                           light_dir[2] * light_dir[2];
        if (!world_box.Valid() || !(len2 > 0.0f) || !std::isfinite(len2)) {
            return none;
        }
        const float inv = 1.0f / std::sqrt(len2);
        const float l[3] = {light_dir[0] * inv, light_dir[1] * inv, light_dir[2] * inv};
        auto lo = world_box.Min(), hi = world_box.Max();
        float k = length;
        const bool recv = receivers && receivers->Valid();
        std::array<float, 3> rlo{}, rhi{};
        if (recv) {
            rlo = receivers->Min();
            rhi = receivers->Max();
            for (int c = 0; c < 3; ++c) {
                if (l[c] > 1e-6f) {
                    k = std::min(k, (hi[c] - rlo[c]) / l[c]);
                } else if (l[c] < -1e-6f) {
                    k = std::min(k, (rhi[c] - lo[c]) / -l[c]);
                } else if (hi[c] < rlo[c] || lo[c] > rhi[c]) {
                    return none; // the ray never changes this coordinate
                }
            }
            if (!(k >= 0.0f)) {
                return none;
            }
        }
        for (int c = 0; c < 3; ++c) {
            const float sweep = -l[c] * k;
            (sweep < 0.0f ? lo : hi)[c] += sweep;
        }
        if (recv) {
            for (int c = 0; c < 3; ++c) {
                lo[c] = std::max(lo[c], rlo[c]);
                hi[c] = std::min(hi[c], rhi[c]);
                if (hi[c] < lo[c]) {
                    return none;
                }
            }
        }
        return RtShaders::RtBounds::FromBox(lo, hi);
    }

    /// The share of the screen (0..1) the world box covers: its corners' bounding rectangle in
    /// normalized device coordinates (view: world -> view 3x4 rows, view z forward; clip
    /// x = xs * vx, y = ys * vy, w = vz), clipped to the screen. 0 when it is wholly behind the
    /// camera, 1 when it reaches from behind the camera into view (it passes the camera).
    [[nodiscard]] static float ScreenCoverage(const RtShaders::RtBounds& box,
                                              const std::array<float, 12>& view, float xs,
                                              float ys) noexcept {
        if (!box.Valid()) {
            return 0.0f;
        }
        constexpr float near_z = 0.1f;
        const auto lo = box.Min(), hi = box.Max();
        float x0 = INFINITY, x1 = -INFINITY, y0 = INFINITY, y1 = -INFINITY;
        int behind = 0;
        for (int i = 0; i < 8; ++i) {
            const float p[3] = {(i & 1) ? hi[0] : lo[0], (i & 2) ? hi[1] : lo[1],
                                (i & 4) ? hi[2] : lo[2]};
            const float vx = view[0] * p[0] + view[1] * p[1] + view[2] * p[2] + view[3];
            const float vy = view[4] * p[0] + view[5] * p[1] + view[6] * p[2] + view[7];
            const float vz = view[8] * p[0] + view[9] * p[1] + view[10] * p[2] + view[11];
            if (vz <= near_z) {
                ++behind;
                continue;
            }
            x0 = std::min(x0, xs * vx / vz), x1 = std::max(x1, xs * vx / vz);
            y0 = std::min(y0, ys * vy / vz), y1 = std::max(y1, ys * vy / vz);
        }
        if (behind == 8) {
            return 0.0f;
        }
        if (behind > 0) {
            return 1.0f;
        }
        const float w = std::max(0.0f, std::min(x1, 1.0f) - std::max(x0, -1.0f));
        const float h = std::max(0.0f, std::min(y1, 1.0f) - std::max(y0, -1.0f));
        return w * h * 0.25f;
    }

    /// The receivers bound for CanShadowView / ShadowSweep. `boxed`: the union of this frame's
    /// drawn boxes; `unboxed`: some drawn entry has no box yet (then the visible pixels are not
    /// all inside `boxed`). With every draw boxed, `boxed`. Otherwise `boxed` unioned with `prev`
    /// (the last frame's receivers), unless `reset` (area change, camera cut or teleport: `prev`
    /// belongs to another place, a wrong bound) or there is no `prev`: Empty, the plain sweep.
    [[nodiscard]] static RtShaders::RtBounds Receivers(const RtShaders::RtBounds& boxed,
                                                       bool unboxed,
                                                       const RtShaders::RtBounds& prev,
                                                       bool reset) noexcept {
        if (!unboxed) {
            return boxed;
        }
        if (reset || !prev.Valid()) {
            return RtShaders::RtBounds::Empty();
        }
        RtShaders::RtBounds r = boxed;
        for (int c = 0; c < 3; ++c) {
            r.lo[c] = std::min(r.lo[c], prev.lo[c]);
            r.hi[c] = std::max(r.hi[c], prev.hi[c]);
        }
        return r;
    }
    /// A camera move larger than this in one frame (world units) is a cut or a teleport:
    /// the last frame's receivers are not used (Receivers' `reset`).
    static constexpr float ReceiversJump = 50.0f;

    /// The cap's order, a total one: coverage descending, then in the TLAS last frame (stays
    /// kept while it ties: no churn on a still camera), then the draw group, then nearer, then
    /// the full draw key (occurrences of one draw).
    /// Indices of the first `n` (all when there are not more), in that order. The cache's
    /// iteration order no longer matters when coverages tie (every sweep that passes the camera
    /// scores 1). The group (a hash) comes before the distance: nearest first among the ties kept
    /// the heaviest buildings and tripled the trace time on the route (fix round 1).
    [[nodiscard]] static std::vector<size_t> ChooseKept(std::span<const RtKeepRank> ranks,
                                                        size_t n) {
        std::vector<size_t> idx(ranks.size());
        for (size_t i = 0; i < idx.size(); ++i) {
            idx[i] = i;
        }
        const auto before = [&](size_t a, size_t b) {
            const RtKeepRank& x = ranks[a];
            const RtKeepRank& y = ranks[b];
            if (x.coverage != y.coverage) {
                return x.coverage > y.coverage;
            }
            if (x.in_tlas != y.in_tlas) {
                return x.in_tlas;
            }
            if (x.group != y.group) {
                return x.group < y.group;
            }
            if (x.distance != y.distance) {
                return x.distance < y.distance;
            }
            // Occurrences of one draw share the group and can share the distance: the full key.
            if (x.id != y.id) {
                return x.id < y.id;
            }
            return a < b;
        };
        if (idx.size() > n) {
            std::nth_element(idx.begin(), idx.begin() + n, idx.end(), before);
            idx.resize(n);
        }
        std::sort(idx.begin(), idx.end(), before);
        return idx;
    }

    /// Of kept candidates (their boxes, last drawn frames and draw identities: the draw without
    /// its occurrence number), those that duplicate no newer one: an old occurrence of the same
    /// draw at the same place (same group, IoU >= OverlapIoU). Indices, newest first. Such
    /// duplicates only cost trace time. Overlapping boxes of different draws (parts of one
    /// building, another LOD) are not duplicates: dropping a part for its box loses its shadow
    /// (round 4: the tower behind the courtyard). The first `fixed` boxes are already in the
    /// TLAS (this frame's draws): never returned, and every candidate that duplicates one goes. Same answer as testing each candidate against every accepted
    /// box, through a grid of box centres: IoU >= 0.5 puts each box's centre inside the other
    /// (ContainsCentre), so a candidate looks only at the centres in the cells its box covers.
    [[nodiscard]] static std::vector<size_t> DistinctKept(std::span<const RtShaders::RtBounds> boxes,
                                                          std::span<const u64> last_used,
                                                          std::span<const u64> groups,
                                                          size_t fixed = 0) {
        const size_t n = boxes.size();
        fixed = std::min(fixed, n);
        constexpr float cell = 16.0f;
        constexpr s64 max_cells = 64; ///< a candidate covering more is tested against all
        const auto cell_of = [&](float v) { return s32(std::floor(v / cell)); };
        const auto key = [](s32 x, s32 y, s32 z) {
            return (u64(u32(x) & 0x1fffff) << 42) | (u64(u32(y) & 0x1fffff) << 21) |
                   u64(u32(z) & 0x1fffff);
        };
        // Decoded once: min, max, centre.
        struct Box {
            std::array<float, 3> lo, hi, c;
            bool valid;
        };
        std::vector<Box> d(n);
        std::vector<std::pair<u64, u32>> centres; ///< (centre's cell, box), sorted
        centres.reserve(n);
        for (size_t i = 0; i < n; ++i) {
            d[i].valid = boxes[i].Valid();
            d[i].lo = boxes[i].Min();
            d[i].hi = boxes[i].Max();
            d[i].c = boxes[i].Centre();
            if (d[i].valid) {
                centres.emplace_back(key(cell_of(d[i].c[0]), cell_of(d[i].c[1]), cell_of(d[i].c[2])),
                                     u32(i));
            }
        }
        std::sort(centres.begin(), centres.end());
        std::vector<u8> accepted(n, 0);
        std::vector<u32> accepted_list;
        for (size_t i = 0; i < fixed; ++i) {
            accepted[i] = 1;
            accepted_list.push_back(u32(i));
        }
        std::vector<size_t> order;
        order.reserve(n - fixed);
        for (size_t i = fixed; i < n; ++i) {
            order.push_back(i);
        }
        std::stable_sort(order.begin(), order.end(),
                         [&](size_t a, size_t b) { return last_used[a] > last_used[b]; });
        std::vector<size_t> out;
        for (const size_t i : order) {
            const Box& b = d[i];
            // ContainsCentre, then BoxIoU (the same arithmetic as the RtBounds versions).
            const auto dup_of = [&](u32 j) {
                if (!accepted[j] || j == i || groups[j] != groups[i]) {
                    return false;
                }
                const Box& o = d[j];
                for (int k = 0; k < 3; ++k) {
                    if (!(b.c[k] >= o.lo[k] - 0.01f && b.c[k] <= o.hi[k] + 0.01f)) {
                        return false;
                    }
                }
                return BoxIoU(o.lo, o.hi, b.lo, b.hi) >= OverlapIoU;
            };
            bool dup = false;
            if (b.valid) {
                const s32 x0 = cell_of(b.lo[0] - 0.01f), x1 = cell_of(b.hi[0] + 0.01f);
                const s32 y0 = cell_of(b.lo[1] - 0.01f), y1 = cell_of(b.hi[1] + 0.01f);
                const s32 z0 = cell_of(b.lo[2] - 0.01f), z1 = cell_of(b.hi[2] + 0.01f);
                if (s64(x1 - x0 + 1) * (y1 - y0 + 1) * (z1 - z0 + 1) > max_cells) {
                    for (size_t m = 0; !dup && m < accepted_list.size(); ++m) {
                        dup = dup_of(accepted_list[m]);
                    }
                } else {
                    for (s32 x = x0; !dup && x <= x1; ++x) {
                        for (s32 y = y0; !dup && y <= y1; ++y) {
                            for (s32 z = z0; !dup && z <= z1; ++z) {
                                const u64 k = key(x, y, z);
                                for (auto it = std::lower_bound(centres.begin(), centres.end(),
                                                                std::pair<u64, u32>{k, 0});
                                     !dup && it != centres.end() && it->first == k; ++it) {
                                    dup = dup_of(it->second);
                                }
                            }
                        }
                    }
                }
            }
            if (!dup) {
                accepted[i] = 1;
                accepted_list.push_back(u32(i));
                out.push_back(i);
            }
        }
        return out;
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
    /// Near, static, of this area and not gone (in view yet undrawn for idle_frames): kept in
    /// the TLAS when its shadow reaches the view, kept in the cache either way.
    [[nodiscard]] bool Retained(const RtCacheEntryInfo& e) const noexcept {
        return keep_radius > 0.0f && !OldArea(e) && !e.skinned && e.distance <= keep_radius &&
               e.unseen_frames <= idle_frames;
    }
    [[nodiscard]] bool OldArea(const RtCacheEntryInfo& e) const noexcept {
        return area_set && !e.drawn_this_frame && e.last_used_frame < area_frame;
    }

    u64 pool_cap;
    float keep_radius;
    u32 idle_frames;
    u32 evict_frames;
    size_t keep_max;
    u64 frame = 0;
    u64 area_frame = 0;
    bool area_set = false;
};

/// The traced shadow's weight in the moon mask (0: the game's own cascade value, 1: traced).
/// A ramp in, never a ramp out: after the shadows are turned on, or an area change, the weight
/// stays 0 until the scene is built (at most `ready_share` of the frame's drawn triangles
/// without a BLAS), then rises by `step` a frame to 1 and stays there whatever is missing.
/// The game's mask and the traced one differ everywhere (the game's shadow map holds characters
/// and small props only), so a weight that followed the missing triangles flashed the whole
/// screen toward the game's mask each time one new object came into view (FINDINGS 2026-12-28).
/// An object without a BLAS yet only lacks the shadow it casts, for the frame or two its build
/// takes.
struct RtFade {
    double step = 1.0 / 15.0;
    double ready_share = 0.1;
    double blend = 0.0;
    bool ready = false;
    u64 area = 0; ///< the area-change count the ramp belongs to
    /// The weight for this frame. `live`: the shadows are on; `area_changes`: the ray tracer's
    /// count of area changes; `drawn_tris` / `missing_tris`: this frame's drawn triangles, and
    /// those of draws without a BLAS.
    double Next(bool live, u64 area_changes, double drawn_tris, double missing_tris) noexcept {
        if (!live || area_changes != area) {
            area = area_changes;
            blend = 0.0;
            ready = false;
        }
        if (!live) {
            return 0.0;
        }
        ready = ready || (drawn_tris > 0.0 && missing_tris <= ready_share * drawn_tris);
        if (ready) {
            blend = std::min(1.0, blend + step);
        }
        return blend;
    }
};

/// Ruling P (0.8): skip new ray-tracing work (capture, BLAS builds, refits) on a frame whose
/// predecessor was late: the recording thread is behind, and the cached scene plus the fade cover
/// a frame. The signal is the wall time between frame starts on the recording thread. At most
/// max_run frames in a row are skipped, so moving geometry still updates in long heavy stretches.
/// Late: over `factor` x the median of the last 31 intervals (the frame rate the game holds,
/// whatever the cap; a paced frame's start moves by 1.5 ms either way, which a fixed 17.5 ms
/// took for late on a quarter of the frames at a steady 60). late_ms > 0: that fixed threshold
/// in its place (BB_RT_LATE_MS; tests). Both 0: off (BB_RT_SKIP_LATE=0).
struct RtLateSkip {
    static constexpr u32 Window = 31, MinSamples = 8;
    double factor = 1.3;
    double late_ms = 0.0;
    u32 max_run = 2;
    u32 run = 0;
    std::array<double, Window> recent{};
    u32 count = 0, at = 0;
    /// The median of the intervals seen (0: too few yet).
    double Typical() const noexcept {
        if (count < MinSamples) {
            return 0.0;
        }
        std::array<double, Window> sorted = recent;
        const auto mid = sorted.begin() + count / 2;
        std::nth_element(sorted.begin(), mid, sorted.begin() + count);
        return *mid;
    }
    /// The decision for the frame that starts now; `prev_ms`: the previous frame's interval.
    bool Next(double prev_ms) noexcept {
        const double limit = late_ms > 0.0 ? late_ms : factor * Typical();
        if (prev_ms > 0.0) {
            recent[at] = prev_ms;
            at = (at + 1) % Window;
            count = std::min(count + 1, Window);
        }
        if (limit > 0.0 && prev_ms > limit && run < max_run) {
            ++run;
            return true;
        }
        run = 0;
        return false;
    }
};

} // namespace Vulkan
