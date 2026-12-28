// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// bbport ray tracing: the kernels (MSL, compiled at startup), their records and the quality table
// (mtl_ray_tracing.h). A header of its own (no Metal) so tests/test_rt_metal.mm runs them on
// plain Metal.
// The gather follows Joao vitor alves' rt_gather.comp / rt_geometry.h GatherTriangle (GPL-2.0,
// github.com/Joaovitor404silva/bloodborne-pc-path-tracing).

#pragma once

#include <array>
#include <bit>
#include <cmath>
#include <vector>
#include "bbport_rt_support.h"
#include "common/types.h"

namespace Vulkan {

/// What a ray_tracing_quality level is: the traces at 1/scale resolution, rays per pixel over
/// the moon's disc (one is enough since the trace accumulates over frames), the per-frame GPU
/// time budget for BLAS builds and refits, and whether ambient occlusion and the local lights'
/// shadows are traced as well as the moon's.
struct RtQuality {
    u32 scale;
    u32 rays;
    float budget_ms;
    bool ao;
    bool lights;
};
/// bbport.ini ray_tracing_quality (BbSettings::RtLow/RtMedium/RtHigh); other values: medium.
/// Low: the moon's shadows alone. Medium: all three at half resolution. High: at full.
inline constexpr RtQuality QualityFor(int rt_quality) noexcept {
    switch (rt_quality) {
    case BbSettings::RtLow:
        return {2, 1, 0.75f, false, false};
    case BbSettings::RtHigh:
        return {1, 1, 1.5f, true, true};
    default:
        return {2, 1, 1.0f, true, true};
    }
}

/// A G-buffer draw whose pixel shader can cut holes goes into the TLAS as alpha-tested (it
/// defers to the game's cascade instead of casting a solid card): the recompiler's discard flag,
/// or DB_SHADER_CONTROL.KILL_ENABLE (bit 6), which the game sets for shaders that kill pixels in
/// ways the discard flag misses (ground clutter, ground layers).
inline constexpr bool RtAlphaTested(bool has_discard, u32 db_shader_control) noexcept {
    return has_discard || (db_shader_control & (1u << 6)) != 0;
}

} // namespace Vulkan

namespace Vulkan::RtShaders {

// GPU records (MSL structs of the same layout below).
struct RtDraw {
    u64 indices;   ///< GPU address of the first index (indexed draws)
    u32 tri_base;  ///< first soup triangle
    u32 tris;      ///< triangles per instance
    u32 store;     ///< ObjectMotion store base (position slot of vertex first_vertex, instance 0)
    s32 bias;      ///< slot = index + bias (index = vertex number for non-indexed draws)
    u32 vertices;  ///< slots per instance
    u32 instances;
    u32 flags;     ///< 1 indexed, 2 16-bit indices, 4 primitive restart
    u32 pad;
};
static_assert(sizeof(RtDraw) == 40);

struct GatherParams {
    u64 positions; ///< GPU address of ObjectMotion's positions (float4)
    u32 draws;
    u32 triangles;
    float xs, ys, flip_y;
    u32 pad;
    /// View -> the acceleration structures' space (3x4 rows): the building frame's inverse view
    /// (world-space BLASes), identity for view-space ones.
    std::array<float, 12> to_world{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
};
static_assert(sizeof(GatherParams) == 80);

/// A gathered draw's world-space bounds (rt_gather's buffer 3, one per draw record): floats as
/// order-preserving uints so the kernel can take atomic min / max.
struct RtBounds {
    std::array<u32, 3> lo, hi;
    static constexpr RtBounds Empty() noexcept {
        return {{~0u, ~0u, ~0u}, {0u, 0u, 0u}};
    }
    static u32 Encode(float f) noexcept {
        const u32 u = std::bit_cast<u32>(f);
        return (u & 0x80000000u) ? ~u : (u | 0x80000000u);
    }
    static RtBounds FromBox(const std::array<float, 3>& min, const std::array<float, 3>& max) noexcept {
        return {{Encode(min[0]), Encode(min[1]), Encode(min[2])},
                {Encode(max[0]), Encode(max[1]), Encode(max[2])}};
    }
    static float Decode(u32 k) noexcept {
        return std::bit_cast<float>((k & 0x80000000u) ? (k & 0x7fffffffu) : ~k);
    }
    /// At least one valid triangle was gathered.
    [[nodiscard]] bool Valid() const noexcept {
        return lo[0] <= hi[0] && lo[1] <= hi[1] && lo[2] <= hi[2];
    }
    [[nodiscard]] std::array<float, 3> Min() const noexcept {
        return {Decode(lo[0]), Decode(lo[1]), Decode(lo[2])};
    }
    [[nodiscard]] std::array<float, 3> Max() const noexcept {
        return {Decode(hi[0]), Decode(hi[1]), Decode(hi[2])};
    }
    [[nodiscard]] std::array<float, 3> Centre() const noexcept {
        const auto a = Min(), b = Max();
        return {(a[0] + b[0]) * 0.5f, (a[1] + b[1]) * 0.5f, (a[2] + b[2]) * 0.5f};
    }
};
static_assert(sizeof(RtBounds) == 24);

struct alignas(16) TraceParams {
    std::array<float, 4> proj;  ///< x scale, y scale, z scale, z offset
    std::array<float, 4> light; ///< view-space direction to the light, w = ray length
    std::array<float, 2> size;  ///< scene pixels
    std::array<float, 2> jitter;
    std::array<u32, 2> trace_size;
    u32 mode, scale;  ///< mode 1 distance, 2 hard shadow, 3 soft shadow (the moon mask),
                      ///< 6 ambient occlusion (light.w: its radius; rays per pixel);
                      ///< rt_lights (8): rays = the light count, range = a light's size,
                      ///< light.w = the distance from a light inside which nothing occludes;
                      ///< debug views (BB_RT_DEBUG) 4 mask, 5 occluder distance, 7 TLAS vs depth
    float range, bias;
    u32 frame, rays;  ///< soft shadow: noise frame, rays per pixel
    float cone;       ///< soft shadow: tan of the light disc's angular radius
    float depth_tol;  ///< mask filter: relative view-depth step that ends a surface
    std::array<float, 2> mask_size; ///< mask target pixels (the filter maps them to the scene)
    /// This frame's view -> the acceleration structures' space (3x4 rows; rays are made in view
    /// space and moved there): the inverse view for world-space BLASes, identity otherwise.
    std::array<float, 12> to_world{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
    /// Shadow-ray length by distance: light.w near, growing with view depth (ray_per_depth units
    /// per unit) up to ray_far; ray_far <= light.w: light.w everywhere.
    float ray_far = 0.0f, ray_per_depth = 0.0f;
    /// The moon mask pass: how much of the traced visibility replaces the game's cascade value
    /// (the fade-in while geometry is missing, BB_RT_SHADOW_STRENGTH).
    float strength = 1.0f;
    float pad2 = 0.0f;
};
static_assert(sizeof(TraceParams) == 160);

/// rt_accumulate: the trace result over frames (history: value, deferred share, view depth,
/// frame count).
struct alignas(16) AccumParams {
    std::array<float, 4> proj;      ///< this frame: x scale, y scale, z scale, z offset
    std::array<float, 4> prev_proj; ///< the history's frame
    std::array<float, 2> size;      ///< scene pixels
    std::array<float, 2> jitter, prev_jitter;
    std::array<u32, 2> trace_size;
    u32 scale;
    u32 reset;        ///< 1: no usable history (first frame, a cut, another size)
    float depth_tol;  ///< relative view-depth difference that rejects a history sample
    float max_count;  ///< frames of history a pixel can hold (the new sample weighs 1 / count)
    /// This frame's view -> the history frame's view (3x4 rows): prev_view * inv_view.
    std::array<float, 12> cur_to_prev{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
};
static_assert(sizeof(AccumParams) == 128);

/// rt_lights: one of the game's local lights in this frame's view space.
struct alignas(16) RtLight {
    std::array<float, 4> pos;  ///< xyz; w: 1 / radius^2 (points), the radius (spots)
    std::array<float, 4> misc; ///< luminance, kind (LocalLight), the spot's mode flag, 0
    std::array<float, 16> m;   ///< spots: this frame's view -> (u, v, zc, wc), rows
};
static_assert(sizeof(RtLight) == 96);
inline constexpr u32 MaxRtLights = 40; ///< 3840 bytes: inside setBytes' 4 KiB

/// One of the game's local lights as its light-accumulation draw gave it, moved to world space
/// (the draws give view space) so the next frame can use it. The layout is from the shaders
/// (FINDINGS 2026-12-28 "The game's local lights"): the light buffer holds 144 bytes a light,
/// but the shaders read light i at 64 bytes x i (points) or 128 x i (spots): floats 0-2 the
/// position, 3 1 / radius^2 (spots: the radius), 4-6 the diffuse colour; spots: 15 a mode flag,
/// 16-31 a 4x4 (rows) from (position, 1) to (u, v, zc, wc) of the cone.
struct LocalLight {
    enum Kind : u32 { Point = 0, PointInverseSquare = 1, Spot = 2 };
    std::array<float, 3> world{};
    float term = 0.0f; ///< 1 / radius^2 (points), the radius (spots)
    float luminance = 0.0f;
    u32 kind = Point;
    float flag = 0.0f;
    std::array<float, 16> m_world{}; ///< spots: world -> (u, v, zc, wc)

    /// The light's reach (0: none).
    [[nodiscard]] float Radius() const noexcept {
        return kind == Spot ? term : term > 0.0f ? 1.0f / std::sqrt(term) : 0.0f;
    }
};
/// The local-light shader's kind by its hash (the two spot shaders, the inverse-square point
/// shader; the other light-accumulation shaders that bind 208 + 144 x n bytes are points).
inline constexpr u32 LocalLightKind(u64 ps_hash) noexcept {
    const u32 h = u32(ps_hash);
    return h == 0xbae5454eu || h == 0x896e7242u ? u32(LocalLight::Spot)
           : h == 0x370174f7u                   ? u32(LocalLight::PointInverseSquare)
                                                : u32(LocalLight::Point);
}
/// rows (4x4) x a 3x4 transform (as 4x4 with the row 0 0 0 1).
inline std::array<float, 16> Multiply4x4By3x4(const float* m, const std::array<float, 12>& a) {
    std::array<float, 16> out{};
    for (int r = 0; r < 4; ++r) {
        for (int c = 0; c < 4; ++c) {
            float v = c == 3 ? m[r * 4 + 3] : 0.0f;
            for (int k = 0; k < 3; ++k) {
                v += m[r * 4 + k] * a[k * 4 + c];
            }
            out[r * 4 + c] = v;
        }
    }
    return out;
}
/// The lights of a local-light draw's buffer (`bytes` = 144 x n), appended to `out`. `view` /
/// `inv_view`: the frame's world -> view and view -> world (3x4 rows). Lights without a
/// finite position, a reach or a colour are left out.
inline void ReadLocalLights(u32 kind, const float* data, u32 bytes,
                            const std::array<float, 12>& view,
                            const std::array<float, 12>& inv_view, std::vector<LocalLight>& out) {
    if (!data || bytes < 144 || bytes % 144 != 0) {
        return;
    }
    const u32 count = bytes / 144, stride = kind == LocalLight::Spot ? 32 : 16;
    for (u32 i = 0; i < count; ++i) {
        const float* f = data + size_t(i) * stride;
        LocalLight l{};
        l.kind = kind;
        l.term = f[3];
        l.luminance = 0.2126f * f[4] + 0.7152f * f[5] + 0.0722f * f[6];
        if (!std::isfinite(f[0] + f[1] + f[2] + f[3] + l.luminance) || !(l.term > 0.0f) ||
            !(l.luminance > 0.0f)) {
            continue;
        }
        for (int r = 0; r < 3; ++r) {
            l.world[r] = inv_view[r * 4] * f[0] + inv_view[r * 4 + 1] * f[1] +
                         inv_view[r * 4 + 2] * f[2] + inv_view[r * 4 + 3];
        }
        if (kind == LocalLight::Spot) {
            l.flag = f[15];
            l.m_world = Multiply4x4By3x4(f + 16, view);
        }
        out.push_back(l);
    }
}
/// A light for rt_lights in the view space of a frame (`view`, `inv_view`: that frame's).
inline RtLight LightToView(const LocalLight& l, const std::array<float, 12>& view,
                           const std::array<float, 12>& inv_view) {
    RtLight g{};
    for (int r = 0; r < 3; ++r) {
        g.pos[r] = view[r * 4] * l.world[0] + view[r * 4 + 1] * l.world[1] +
                   view[r * 4 + 2] * l.world[2] + view[r * 4 + 3];
    }
    g.pos[3] = l.term;
    g.misc = {l.luminance, float(l.kind), l.flag, 0.0f};
    if (l.kind == LocalLight::Spot) {
        g.m = Multiply4x4By3x4(l.m_world.data(), inv_view);
    }
    return g;
}

/// TLAS instance masks: opaque draws, and draws whose pixel shader discards (alpha-tested
/// foliage, cards, dithered fades). Shadow rays stop at opaque geometry; where only alpha-tested
/// geometry is in the way the pixel keeps the game's own cascade shadow (the game renders its
/// shadow map with the alpha test; the tracer does not).
inline constexpr u32 RtMaskOpaque = 1u, RtMaskAlpha = 2u;

inline constexpr const char* kSource = R"MSL(
#include <metal_stdlib>
#define RT_MASK_OPAQUE 1u
#define RT_MASK_ALPHA 2u
#include <metal_raytracing>
using namespace metal;
using namespace metal::raytracing;

struct RtDraw {
    const device uchar* indices;
    uint tri_base, tris, store;
    int bias;
    uint vertices, instances, flags, pad;
};
struct GatherParams {
    const device float4* positions;
    uint draws, triangles;
    float xs, ys, flip_y;
    uint pad;
    float4 to_world[3];
};
static float3 ToWorld(constant float4* m, float3 v) {
    return float3(dot(m[0].xyz, v) + m[0].w, dot(m[1].xyz, v) + m[1].w, dot(m[2].xyz, v) + m[2].w);
}
static float3 DirToWorld(constant float4* m, float3 v) {
    return float3(dot(m[0].xyz, v), dot(m[1].xyz, v), dot(m[2].xyz, v));
}
struct TraceParams {
    float4 proj;
    float4 light;
    float2 size;
    float2 jitter;
    uint2 trace_size;
    uint mode, scale;
    float range, bias;
    uint frame, rays;
    float cone, depth_tol;
    float2 mask_size;
    float4 to_world[3];
    float ray_far, ray_per_depth;
    float strength, pad2;
};

// Kept for the tests (and as a no-op dispatch); the renderer runs the gather in its own encoder.
kernel void rt_sync(device uint* d [[buffer(0)]]) { d[0] = 1u; }

/// A float as a uint whose unsigned order is the float's order (RtBounds).
static uint OrderKey(float f) {
    const uint u = as_type<uint>(f);
    return (u & 0x80000000u) != 0u ? ~u : (u | 0x80000000u);
}

kernel void rt_gather(constant GatherParams& p [[buffer(0)]],
                      const device RtDraw* draws [[buffer(1)]],
                      device float* soup [[buffer(2)]],
                      device atomic_uint* bounds [[buffer(3)]],
                      uint tid [[thread_position_in_grid]]) {
    if (tid >= p.triangles) {
        return;
    }
    uint lo = 0u, hi = p.draws;
    while (hi - lo > 1u) {
        const uint mid = (lo + hi) / 2u;
        if (draws[mid].tri_base <= tid) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    float3 v[3] = {float3(0.0), float3(0.0), float3(0.0)};
    bool ok = p.draws > 0u;
    const RtDraw d = draws[lo];
    const uint local = tid - d.tri_base;
    ok = ok && tid >= d.tri_base && d.tris > 0u && local < d.tris * d.instances;
    if (ok) {
        const uint inst = local / d.tris;
        const uint prim = local - inst * d.tris;
        for (uint k = 0u; k < 3u && ok; ++k) {
            const uint i = prim * 3u + k;
            uint index = i;
            if ((d.flags & 1u) != 0u) {
                if ((d.flags & 2u) != 0u) {
                    index = uint(((const device ushort*)d.indices)[i]);
                    ok = !((d.flags & 4u) != 0u && index == 0xffffu);
                } else {
                    index = ((const device uint*)d.indices)[i];
                    ok = !((d.flags & 4u) != 0u && index == 0xffffffffu);
                }
            }
            const long slot = long(index) + long(d.bias);
            ok = ok && slot >= 0 && slot < long(d.vertices);
            if (ok) {
                const float4 c = p.positions[d.store + inst * d.vertices + uint(slot)];
                // Clip -> view without the perspective divide: x = xs * vx, y = ys * vy, w = vz.
                v[k] = ToWorld(p.to_world, float3(c.x / p.xs, p.flip_y * c.y / p.ys, c.w));
                ok = all(isfinite(v[k]));
            }
        }
    }
    // The draw's world-space bounds (RtBounds: min xyz, max xyz per draw record): one set of
    // atomics per SIMD group when all its lanes gather the same draw, else per lane.
    {
        const float3 lo3 = ok ? min(min(v[0], v[1]), v[2]) : float3(INFINITY);
        const float3 hi3 = ok ? max(max(v[0], v[1]), v[2]) : float3(-INFINITY);
        uint key[6] = {OrderKey(lo3.x), OrderKey(lo3.y), OrderKey(lo3.z),
                       OrderKey(hi3.x), OrderKey(hi3.y), OrderKey(hi3.z)};
        const uint first = simd_broadcast_first(lo);
        bool write = ok;
        if (simd_all(lo == first)) {
            const bool any = simd_any(ok);
            for (uint k = 0u; k < 3u; ++k) {
                key[k] = simd_min(key[k]);
                key[k + 3u] = simd_max(key[k + 3u]);
            }
            write = any && simd_is_first();
        }
        if (write) {
            device atomic_uint* b = bounds + ulong(lo) * 6ul;
            for (uint k = 0u; k < 3u; ++k) {
                atomic_fetch_min_explicit(b + k, key[k], memory_order_relaxed);
                atomic_fetch_max_explicit(b + k + 3u, key[k + 3u], memory_order_relaxed);
            }
        }
    }
    device float* out = soup + ulong(tid) * 9ul;
    const float nan_value = as_type<float>(0x7fc00000u); // inactive triangle
    for (uint k = 0u; k < 3u; ++k) {
        const float3 w = ok ? v[k] : float3(nan_value);
        out[k * 3u + 0u] = w.x;
        out[k * 3u + 1u] = w.y;
        out[k * 3u + 2u] = w.z;
    }
}

// The scene depth's view position (as camera_motion.comp: depth = zs + zo / z, NDC y up).
static float3 ViewAt(texture2d<float, access::read> depth, int2 px, constant TraceParams& p,
                     thread float& d) {
    px = clamp(px, int2(0), int2(p.size) - 1);
    d = depth.read(uint2(px)).r;
    const float2 uv = (float2(px) + 0.5) / p.size - p.jitter / p.size;
    const float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    const float z = p.proj.w / min(d - p.proj.z, -1e-8);
    return float3(ndc.x * z / p.proj.x, ndc.y * z / p.proj.y, z);
}

// The surface normal at a pixel from the depth (view space, facing the camera).
static float3 NormalAt(texture2d<float, access::read> depth, int2 px, constant TraceParams& p,
                       float3 pos) {
    float dl, dr, du, dd;
    const float3 l = ViewAt(depth, px - int2(1, 0), p, dl);
    const float3 rt = ViewAt(depth, px + int2(1, 0), p, dr);
    const float3 u = ViewAt(depth, px - int2(0, 1), p, du);
    const float3 dn = ViewAt(depth, px + int2(0, 1), p, dd);
    // The neighbour on the same surface: the smaller depth step.
    const float3 dx = abs(rt.z - pos.z) < abs(pos.z - l.z) ? rt - pos : pos - l;
    const float3 dy = abs(dn.z - pos.z) < abs(pos.z - u.z) ? dn - pos : pos - u;
    float3 n = normalize(cross(dx, dy));
    if (!all(isfinite(n))) {
        n = -normalize(pos);
    }
    if (dot(n, pos) > 0.0) {
        n = -n; // face the camera (at the origin)
    }
    return n;
}

struct AccumParams {
    float4 proj;
    float4 prev_proj;
    float2 size;
    float2 jitter;
    float2 prev_jitter;
    uint2 trace_size;
    uint scale, reset;
    float depth_tol, max_count;
    float4 cur_to_prev[3];
};

// The trace result (.r value, .g deferred share) accumulated over frames. The history (value,
// deferred, view depth, count) is read where this pixel's surface was in its frame (static
// world: cameras only), bilinear over the samples that are the same surface (depth within
// depth_tol); clamped to this frame's 3x3 range, so a region that is uniformly lit or shadowed
// now answers at once (no trailing shadow) and only noisy regions (penumbrae, 1-ray noise)
// average; then blended with this frame's sample by 1 / count.
kernel void rt_accumulate(constant AccumParams& p [[buffer(0)]],
                          texture2d<float, access::read> depth [[texture(0)]],
                          texture2d<float, access::read> current [[texture(1)]],
                          texture2d<float, access::read> history [[texture(2)]],
                          texture2d<float, access::write> result [[texture(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (any(gid >= p.trace_size)) {
        return;
    }
    const int2 last = int2(p.trace_size) - 1;
    const int2 px = min(int2(gid * p.scale), int2(p.size) - 1);
    const float d = depth.read(uint2(px)).r;
    const float2 cur = current.read(gid).rg;
    if (d >= 1.0) {
        result.write(float4(cur, 0.0, 0.0), gid); // sky
        return;
    }
    const float2 uv0 = (float2(px) + 0.5) / p.size - p.jitter / p.size;
    const float2 ndc0 = float2(uv0.x * 2.0 - 1.0, 1.0 - uv0.y * 2.0);
    const float z = p.proj.w / min(d - p.proj.z, -1e-8);
    const float3 pos = float3(ndc0.x * z / p.proj.x, ndc0.y * z / p.proj.y, z);
    float2 value = cur;
    float count = 1.0;
    const float3 q = ToWorld(p.cur_to_prev, pos); // in the history frame's view
    if (p.reset == 0u && q.z > 1e-3) {
        const float2 ndc = float2(q.x * p.prev_proj.x, q.y * p.prev_proj.y) / q.z;
        const float2 uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5) + p.prev_jitter / p.size;
        const float2 g = (uv * p.size - 0.5) / float(p.scale); // history texel coordinates
        const float2 base = floor(g);
        const float2 f = g - base;
        float2 sum = float2(0.0);
        float weight = 0.0, frames = 0.0;
        for (int j = 0; j < 2; ++j) {
            for (int i = 0; i < 2; ++i) {
                const int2 t = int2(base) + int2(i, j);
                if (any(t < int2(0)) || any(t > last)) {
                    continue;
                }
                const float4 h = history.read(uint2(t));
                if (h.w < 0.5 || abs(h.z - q.z) > p.depth_tol * q.z) {
                    continue;
                }
                const float w = (i == 0 ? 1.0 - f.x : f.x) * (j == 0 ? 1.0 - f.y : f.y);
                sum += w * h.xy;
                frames += w * h.w;
                weight += w;
            }
        }
        if (weight > 0.05) {
            float2 lo = cur, hi = cur;
            for (int j = -1; j <= 1; ++j) {
                for (int i = -1; i <= 1; ++i) {
                    const float2 c = current.read(uint2(clamp(int2(gid) + int2(i, j), int2(0), last))).rg;
                    lo = min(lo, c);
                    hi = max(hi, c);
                }
            }
            const float2 h = clamp(sum / weight, lo, hi);
            count = min(frames / weight + 1.0, max(p.max_count, 1.0));
            value = mix(h, cur, 1.0 / count);
        }
    }
    result.write(float4(value, pos.z, count), gid);
}

// One shadow ray: (1, 0) lit, (0, 0) opaque geometry in the way, (0, 1) only alpha-tested
// geometry in the way (the pixel defers to the game's cascade shadow for this ray).
static float2 ShadowRay(thread intersector<instancing>& isect, ray r,
                        instance_acceleration_structure accel) {
    if (isect.intersect(r, accel, RT_MASK_OPAQUE).type == intersection_type::triangle) {
        return float2(0.0, 0.0);
    }
    return isect.intersect(r, accel, RT_MASK_ALPHA).type == intersection_type::triangle
               ? float2(0.0, 1.0) : float2(1.0, 0.0);
}

kernel void rt_trace(constant TraceParams& p [[buffer(0)]],
                     instance_acceleration_structure accel [[buffer(1)]],
                     texture2d<float, access::read> depth [[texture(0)]],
                     texture2d<float, access::write> result [[texture(1)]],
                     uint2 gid [[thread_position_in_grid]]) {
    if (any(gid >= p.trace_size)) {
        return;
    }
    const int2 px = int2(gid * p.scale);
    intersector<instancing> isect;
    isect.assume_geometry_type(geometry_type::triangle);
    isect.force_opacity(forced_opacity::opaque);
    float value, defer = 0.0;
    if (p.mode == 1u) {
        // Primary ray: grey = exp(-distance / range), -1 = miss.
        const float2 uv = (float2(px) + 0.5) / p.size - p.jitter / p.size;
        const float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
        ray r(ToWorld(p.to_world, float3(0.0)),
              DirToWorld(p.to_world, normalize(float3(ndc.x / p.proj.x, ndc.y / p.proj.y, 1.0))),
              0.0, 1e7);
        auto hit = isect.intersect(r, accel, 0xffu);
        value = hit.type == intersection_type::triangle ? exp(-hit.distance / p.range) : -1.0;
    } else if (p.mode == 7u) {
        // Debug: the primary ray's hit against the depth (relative distance error; -1 miss,
        // -2 sky).
        float d;
        const float3 pos = ViewAt(depth, px, p, d);
        const float3 dir = normalize(pos);
        ray r(ToWorld(p.to_world, float3(0.0)), DirToWorld(p.to_world, dir), 0.0, 1e7);
        auto hit = isect.intersect(r, accel, 0xffu);
        value = d >= 1.0 ? -2.0
              : hit.type == intersection_type::triangle ? (hit.distance - length(pos)) / length(pos)
                                                        : -1.0;
    } else {
        // Shadow ray from the depth's surface toward the light: 1 lit, 0 shadowed.
        float d;
        const float3 pos = ViewAt(depth, px, p, d);
        if (d >= 1.0) {
            value = 1.0; // sky
        } else {
            const float3 n = NormalAt(depth, px, p, pos);
            const float3 L = p.light.xyz;
            if (p.mode == 6u) {
                // Ambient occlusion: rays over the hemisphere around the surface normal (cosine
                // weighted, rotated per pixel and frame). An occluder counts by how near it is:
                // 1 - (distance / radius)^2 (radius: light.w), which a ray of length
                // radius x sqrt(random) that stops at any hit gives on average, at the cost of
                // a short any-hit ray. Opaque geometry only (leaves and grass cards do not
                // darken the ground).
                const float3 origin =
                    ToWorld(p.to_world, pos + n * (p.bias * (1.0 + 0.01 * pos.z)));
                const float3 t = normalize(abs(n.y) < 0.99 ? cross(n, float3(0.0, 1.0, 0.0))
                                                           : cross(n, float3(1.0, 0.0, 0.0)));
                const float3 b = cross(n, t);
                const float2 q = float2(px) + float(p.frame % 64u) * float2(5.588238, 5.588238);
                const float noise = fract(52.9829189 * fract(dot(q, float2(0.06711056, 0.00583715))));
                const float ring = fract(52.9829189 * fract(dot(q.yx + 31.7, float2(0.06711056, 0.00583715))));
                const uint count = max(p.rays, 1u);
                const float radius = max(p.light.w, 1e-3);
                const float reach = fract(52.9829189 * fract(dot(q + float2(71.3, 13.9), float2(0.06711056, 0.00583715))));
                float occluded = 0.0;
                isect.accept_any_intersection(true);
                for (uint i = 0u; i < count; ++i) {
                    const float u = (float(i) + ring) / float(count); // sin^2 of the polar angle
                    const float angle = (noise + float(i) * 0.381966) * 6.2831853;
                    const float sr = sqrt(u);
                    const float3 dir = (cos(angle) * t + sin(angle) * b) * sr + n * sqrt(1.0 - u);
                    const float len = radius * sqrt(fract(reach + float(i) * 0.618034));
                    ray r(origin, DirToWorld(p.to_world, normalize(dir)), 0.0, len);
                    occluded += isect.intersect(r, accel, RT_MASK_OPAQUE).type ==
                                intersection_type::triangle ? 1.0 : 0.0;
                }
                value = 1.0 - occluded / float(count);
            } else if (dot(n, L) <= 0.0) {
                value = 0.0; // facing away from the light
            } else {
                // Per ray: opaque geometry in the way = shadowed; else alpha-tested geometry in
                // the way = deferred to the game's cascade shadow (.g, the deferred share); else
                // lit (.r, the lit share of all rays).
                const float3 origin =
                    ToWorld(p.to_world, pos + n * (p.bias * (1.0 + 0.01 * pos.z)));
                const float ray_len = p.ray_far > p.light.w
                    ? clamp(pos.z * p.ray_per_depth, p.light.w, p.ray_far) : p.light.w;
                isect.accept_any_intersection(p.mode != 5u);
                if (p.mode == 5u) {
                    // Debug: the distance to the nearest opaque occluder toward the light (-1 none).
                    ray r(origin, DirToWorld(p.to_world, L), 0.0, ray_len);
                    auto hit = isect.intersect(r, accel, RT_MASK_OPAQUE);
                    value = hit.type == intersection_type::triangle ? hit.distance : -1.0;
                } else if (p.mode == 3u && p.cone > 0.0) {
                    // Soft: rays spread over the light's disc (Vogel spiral, rotated per pixel
                    // and frame by interleaved gradient noise).
                    const float3 t = normalize(abs(L.y) < 0.99 ? cross(L, float3(0.0, 1.0, 0.0))
                                                               : cross(L, float3(1.0, 0.0, 0.0)));
                    const float3 b = cross(L, t);
                    const float2 q = float2(px) + float(p.frame % 64u) * float2(5.588238, 5.588238);
                    const float noise = fract(52.9829189 * fract(dot(q, float2(0.06711056, 0.00583715))));
                    // The ring within the disc as well (a second noise): with one ray a pixel
                    // the frames together (rt_accumulate) still cover the whole disc.
                    const float ring = fract(52.9829189 * fract(dot(q.yx + 31.7, float2(0.06711056, 0.00583715))));
                    const uint count = max(p.rays, 1u);
                    float lit = 0.0, deferred = 0.0;
                    for (uint i = 0u; i < count; ++i) {
                        const float radius = sqrt((float(i) + ring) / float(count)) * p.cone;
                        const float angle = (noise + float(i) * 0.381966) * 6.2831853;
                        const float3 dir = normalize(L + (cos(angle) * t + sin(angle) * b) * radius);
                        ray r(origin, DirToWorld(p.to_world, dir), 0.0, ray_len);
                        const float2 o = ShadowRay(isect, r, accel);
                        lit += o.x;
                        deferred += o.y;
                    }
                    value = lit / float(count);
                    defer = deferred / float(count);
                } else {
                    ray r(origin, DirToWorld(p.to_world, L), 0.0, ray_len);
                    const float2 o = ShadowRay(isect, r, accel);
                    value = o.x;
                    defer = o.y;
                }
            }
        }
    }
    result.write(float4(value, defer, 0.0, 0.0), gid);
}

// The game's local lights (lanterns, torches; RtLight, this frame's view space): how much of
// their light reaches a pixel. One shadow ray a pixel toward one light, chosen by its share of
// the pixel's unshadowed diffuse light (the game's attenuation for its kind x N.L x the colour's
// luminance): over frames (rt_accumulate) the result is the visibility of the lights weighted by
// what each gives, which the game's local-light shaders multiply their sum by (the occlusion
// texture's red channel). `rays`: the light count; `range`: the light's size (a soft shadow);
// light.w: occluders nearer than this to the light are ignored (its own lamp, the hand that
// holds it). Opaque geometry only.
struct RtLight {
    float4 pos;  // xyz; w: 1 / radius^2 (points), the radius (spots)
    float4 misc; // x: luminance, y: kind (0 point (1 - d/r)^2, 1 point inverse square, 2 spot),
                 // z: the spot's mode flag
    float4 m[4]; // spots: (pos, 1) -> u, v, zc, wc
};
static float LightWeight(constant RtLight& l, float3 pos, float3 n, thread float3& to_light) {
    to_light = l.pos.xyz - pos;
    const float d2 = max(dot(to_light, to_light), 1e-8);
    const float ndl = saturate(dot(n, to_light) * rsqrt(d2));
    if (ndl <= 0.0) {
        return 0.0;
    }
    const uint kind = uint(l.misc.y);
    float att;
    if (kind == 0u) {
        const float k = 1.0 - sqrt(saturate(d2 * l.pos.w));
        att = k * k;
    } else if (kind == 1u) {
        att = max(0.0, 1.0 / d2 - l.pos.w);
    } else {
        const float4 q = float4(pos, 1.0);
        const float u = dot(l.m[0], q), v = dot(l.m[1], q), zc = dot(l.m[2], q), wc = dot(l.m[3], q);
        if (zc <= 0.0) {
            return 0.0;
        }
        const float c = saturate(1.0 - (u * u + v * v) / max(wc * wc, 1e-12));
        const float radius = max(l.pos.w, 1e-6);
        if (l.misc.z > 0.0) {
            att = max(0.0, 1.0 / d2 - 1.0 / (radius * radius)) * c;
        } else {
            const float k = saturate(1.0 - wc / radius);
            att = k * k * c * c;
        }
    }
    return l.misc.x * att * ndl;
}
kernel void rt_lights(constant TraceParams& p [[buffer(0)]],
                      instance_acceleration_structure accel [[buffer(1)]],
                      constant RtLight* lights [[buffer(2)]],
                      texture2d<float, access::read> depth [[texture(0)]],
                      texture2d<float, access::write> result [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (any(gid >= p.trace_size)) {
        return;
    }
    const int2 px = int2(gid * p.scale);
    float d;
    const float3 pos = ViewAt(depth, px, p, d);
    float value = 1.0;
    if (d < 1.0 && p.rays > 0u) {
        const float3 n = NormalAt(depth, px, p, pos);
        float total = 0.0;
        float3 to_light = float3(0.0);
        for (uint i = 0u; i < p.rays; ++i) {
            total += LightWeight(lights[i], pos, n, to_light);
        }
        if (total > 1e-7) {
            const float2 q = float2(px) + float(p.frame % 64u) * float2(5.588238, 5.588238);
            const float2 k = float2(0.06711056, 0.00583715);
            const float n0 = fract(52.9829189 * fract(dot(q, k)));
            const float n1 = fract(52.9829189 * fract(dot(q.yx + 31.7, k)));
            const float n2 = fract(52.9829189 * fract(dot(q + float2(71.3, 13.9), k)));
            float pick = n0 * total;
            for (uint i = 0u; i < p.rays; ++i) {
                float3 t;
                const float w = LightWeight(lights[i], pos, n, t);
                if (w <= 0.0) {
                    continue;
                }
                to_light = t; // the last light with a weight, if rounding runs past the end
                pick -= w;
                if (pick <= 0.0) {
                    break;
                }
            }
            // A point in the light's ball (its size).
            const float cz = 1.0 - 2.0 * n1, sz = sqrt(max(0.0, 1.0 - cz * cz));
            const float angle = n2 * 6.2831853;
            const float3 target = to_light + p.range * pow(fract(n1 * 7.0 + n2), 1.0 / 3.0) *
                                                 float3(sz * cos(angle), sz * sin(angle), cz);
            const float dist = length(target);
            const float len = dist - p.light.w;
            if (len > 0.0) {
                intersector<instancing> isect;
                isect.assume_geometry_type(geometry_type::triangle);
                isect.force_opacity(forced_opacity::opaque);
                isect.accept_any_intersection(true);
                ray r(ToWorld(p.to_world, pos + n * (p.bias * (1.0 + 0.01 * pos.z))),
                      DirToWorld(p.to_world, target / dist), 0.0, len);
                value = isect.intersect(r, accel, RT_MASK_OPAQUE).type ==
                        intersection_type::triangle ? 0.0 : 1.0;
            }
        }
    }
    result.write(float4(value, 0.0, 0.0, 0.0), gid);
}

// Fullscreen composite into the scene colour (a render target: render pass with blending).
// View 1: (grey | dark blue, alpha 0.5) blended over; view 2: multiplied (0.35 shadowed).
struct FsOut {
    float4 pos [[position]];
};
vertex FsOut rt_fs_vertex(uint vid [[vertex_id]]) {
    const float2 uv = float2(float((vid << 1u) & 2u), float(vid & 2u));
    FsOut o;
    o.pos = float4(uv * 2.0 - 1.0, 0.0, 1.0);
    return o;
}
fragment float4 rt_composite(FsOut in [[stage_in]], constant TraceParams& p [[buffer(0)]],
                             texture2d<float, access::read> result [[texture(0)]],
                             texture2d<float, access::read> show [[texture(2)]]) {
    const uint2 px = uint2(in.pos.xy);
    const uint2 rp = min(px / p.scale, p.trace_size - 1u);
    const float v = result.read(rp).r;
    if (p.mode == 1u) {
        return float4(v < 0.0 ? float3(0.0, 0.0, 0.3) : float3(v), 0.5);
    }
    if (p.mode == 3u) { // debug: the raw moon visibility, opaque (red: deferred to the game)
        const float d = result.read(rp).g;
        return float4(v, v * (1.0 - d), v * (1.0 - d), 1.0);
    }
    if (p.mode == 7u) { // debug: TLAS vs depth (grey sky, blue miss, green within 2 %, red
                        // the hit nearer, yellow farther)
        if (v == -2.0) return float4(0.3, 0.3, 0.3, 1.0);
        if (v == -1.0) return float4(0.0, 0.0, 1.0, 1.0);
        if (abs(v) < 0.02) return float4(0.0, 1.0, 0.0, 1.0);
        return v < 0.0 ? float4(1.0, 0.0, 0.0, 1.0) : float4(1.0, 1.0, 0.0, 1.0);
    }
    if (p.mode == 5u) { // debug: occluder distance (red < 1, yellow < 10, green < 50, blue
                        // beyond; white lit, black facing away)
        if (v < 0.0) return float4(1.0, 1.0, 1.0, 1.0);
        if (v == 0.0) return float4(0.0, 0.0, 0.0, 1.0);
        return v < 1.0 ? float4(1, 0, 0, 1) : v < 10.0 ? float4(1, 1, 0, 1)
             : v < 50.0 ? float4(0, 1, 0, 1) : float4(0, 0, 1, 1);
    }
    if (p.mode == 4u || p.mode == 6u) { // debug: the mask's blue channel (4: what the light
                                        // pass reads), or the occlusion texture's red (6), opaque
        const uint2 q = min(uint2(in.pos.xy * p.mask_size / p.size),
                            uint2(show.get_width(), show.get_height()) - 1u);
        const float m = p.mode == 4u ? show.read(q).z : show.read(q).x;
        return float4(m, m, m, 1.0);
    }
    const float shade = mix(0.35, 1.0, v);
    return float4(shade, shade, shade, 1.0);
}

// The moon shadow mask: the traced visibility (mode 3) into the mask's blue channel (.z, the
// cascade shadow the game's DDirLightShadowed1 reads; the pipeline writes blue only), through a
// 3x3 filter that stays on the pixel's surface (relative view-depth step under depth_tol).
static float ViewZ(texture2d<float, access::read> depth, int2 px, constant TraceParams& p) {
    px = clamp(px, int2(0), int2(p.size) - 1);
    const float d = depth.read(uint2(px)).r;
    return d >= 1.0 ? 1e9 : p.proj.w / min(d - p.proj.z, -1e-8);
}
fragment float4 rt_mask(FsOut in [[stage_in]], constant TraceParams& p [[buffer(0)]],
                        texture2d<float, access::read> result [[texture(0)]],
                        texture2d<float, access::read> depth [[texture(1)]]) {
    const float2 scene = floor(in.pos.xy) * p.size / p.mask_size;
    const int2 c = min(int2(scene) / int(p.scale), int2(p.trace_size) - 1);
    const float zc = ViewZ(depth, int2(scene), p);
    float lit = 0.0, traced = 0.0, weight = 0.0;
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            const int2 q = clamp(c + int2(dx, dy), int2(0), int2(p.trace_size) - 1);
            const float z = ViewZ(depth, q * int(p.scale), p);
            const float w = (dx == 0 && dy == 0) || abs(z - zc) <= p.depth_tol * zc ? 1.0 : 0.0;
            const float2 r = result.read(uint2(q)).rg;
            lit += w * r.x;
            traced += w * (1.0 - r.y);
            weight += w;
        }
    }
    // The visibility among the rays not deferred replaces the game's value by strength x their
    // share (blend: src * a + dst * (1 - a)). The min pipeline (BB_RT_SHADOW_MIN) ignores a: a
    // pixel with every ray deferred is 1 there, so the game's value wins.
    const float share = traced / max(weight, 1.0);
    const float v = traced > 0.0 ? lit / traced : 1.0;
    return float4(v, v, v, p.strength * share);
}

// The ambient occlusion (mode 6) into the red channel (.x) of the game's occlusion texture (the
// one its mask composite and its local lights sample; the pipeline writes red only): a 5x5
// filter that stays on the pixel's surface, the result to the power `cone` (the contrast).
// rt_ao multiplies the game's own screen-space occlusion with it (the game's holds the fine
// detail of the depth buffer: cobbles, bricks, folds; the traced one what is larger than its
// reach or off screen); rt_ao_replace replaces it (alpha: the weight).
static float AoFiltered(float4 pos, constant TraceParams& p, texture2d<float, access::read> result,
                        texture2d<float, access::read> depth) {
    const float2 scene = floor(pos.xy) * p.size / p.mask_size;
    const int2 c = min(int2(scene) / int(p.scale), int2(p.trace_size) - 1);
    const float zc = ViewZ(depth, int2(scene), p);
    if (zc >= 1e8) {
        return 1.0; // sky
    }
    float sum = 0.0, weight = 0.0;
    for (int dy = -2; dy <= 2; ++dy) {
        for (int dx = -2; dx <= 2; ++dx) {
            const int2 q = clamp(c + int2(dx, dy), int2(0), int2(p.trace_size) - 1);
            const float z = ViewZ(depth, q * int(p.scale), p);
            const float near = (dx == 0 && dy == 0) || abs(z - zc) <= p.depth_tol * zc ? 1.0 : 0.0;
            const float w = near * exp(-float(dx * dx + dy * dy) * 0.25);
            sum += w * result.read(uint2(q)).r;
            weight += w;
        }
    }
    return pow(saturate(sum / max(weight, 1e-6)), max(p.cone, 0.01));
}
fragment float4 rt_ao(FsOut in [[stage_in]], constant TraceParams& p [[buffer(0)]],
                      texture2d<float, access::read> result [[texture(0)]],
                      texture2d<float, access::read> depth [[texture(1)]]) {
    const float v = mix(1.0, AoFiltered(in.pos, p, result, depth), p.strength);
    return float4(v, v, v, 1.0); // blend: dst * src
}
fragment float4 rt_ao_replace(FsOut in [[stage_in]], constant TraceParams& p [[buffer(0)]],
                              texture2d<float, access::read> result [[texture(0)]],
                              texture2d<float, access::read> depth [[texture(1)]]) {
    const float v = AoFiltered(in.pos, p, result, depth);
    return float4(v, v, v, p.strength); // blend: src * a + dst * (1 - a)
}
)MSL";

/// The game's scene constants (cbSceneParam, 864 bytes; CameraMotion::OnConstants reads the
/// camera from the same buffer): far plane 3000, 1 / far, the render size.
inline bool IsSceneParams(const float* data) {
    return data && data[0] == 3000.0f && data[4] >= 64.0f && data[5] >= 64.0f &&
           std::abs(data[1] * data[0] - 1.0f) <= 1e-3f;
}
/// The world direction toward the moon: floats 80-82 of the scene constants (a unit vector,
/// constant while the camera turns and moves; FINDINGS 2026-12-27 "owner's spot"). False when
/// `data` is not the scene constants or holds no unit vector there.
inline bool MoonFromSceneParams(const float* data, std::array<float, 3>& out) {
    if (!IsSceneParams(data)) {
        return false;
    }
    const float x = data[80], y = data[81], z = data[82];
    const float len = std::sqrt(x * x + y * y + z * z);
    if (!std::isfinite(len) || std::abs(len - 1.0f) > 0.05f) {
        return false;
    }
    out = {x / len, y / len, z / len};
    return true;
}
/// How well a moon direction (world) agrees with the light of the game's own shadow cascade 0
/// (scene constants floats 112-127, row-major, input (ndc x, ndc y, depth, 1)): |cos| between
/// the moon and the cascade's null direction (the view-space direction along which its u and v
/// do not change), rotated to world with `inv_view` (view -> world 3x4 rows). `proj`: the
/// camera's x scale, y scale, z scale, z offset (depth = z scale + z offset / view z). -1 when
/// there is no usable cascade. The sign is not checked (the cascade gives the axis only).
inline float MoonCascadeAgreement(const float* data, const std::array<float, 4>& proj,
                                  const std::array<float, 12>& inv_view,
                                  const std::array<float, 3>& moon) {
    if (!data) {
        return -1.0f;
    }
    // Row r of the cascade composed with the camera's view -> (ndc, depth) mapping (times view
    // z): x a*xs, y b*ys, z c*zs + e.
    const auto row = [&](int r) {
        const float* m = data + 112 + r * 4;
        return std::array<float, 3>{m[0] * proj[0], m[1] * proj[1], m[2] * proj[2] + m[3]};
    };
    const auto a = row(0), b = row(1);
    std::array<float, 3> d{a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2],
                           a[0] * b[1] - a[1] * b[0]};
    const float dl = std::sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    if (!std::isfinite(dl) || dl < 1e-12f) {
        return -1.0f;
    }
    const std::array<float, 3> w{
        inv_view[0] * d[0] + inv_view[1] * d[1] + inv_view[2] * d[2],
        inv_view[4] * d[0] + inv_view[5] * d[1] + inv_view[6] * d[2],
        inv_view[8] * d[0] + inv_view[9] * d[1] + inv_view[10] * d[2]};
    const float wl = std::sqrt(w[0] * w[0] + w[1] * w[1] + w[2] * w[2]);
    const float ml = std::sqrt(moon[0] * moon[0] + moon[1] * moon[1] + moon[2] * moon[2]);
    if (!(wl > 1e-12f) || !(ml > 1e-12f)) {
        return -1.0f;
    }
    const float c = std::abs(w[0] * moon[0] + w[1] * moon[1] + w[2] * moon[2]) / (wl * ml);
    return std::isfinite(c) ? c : -1.0f;
}

/// a * b for 3x4 affine matrices (rows [R | t]), as CameraMotion's Multiply.
inline std::array<float, 12> Multiply3x4(const std::array<float, 12>& a,
                                         const std::array<float, 12>& b) {
    std::array<float, 12> out{};
    for (int r = 0; r < 3; ++r) {
        for (int c = 0; c < 4; ++c) {
            float v = c == 3 ? a[r * 4 + 3] : 0.0f;
            for (int k = 0; k < 3; ++k) {
                v += a[r * 4 + k] * b[k * 4 + c];
            }
            out[r * 4 + c] = v;
        }
    }
    return out;
}

/// A TLAS instance's transform (BLAS space = the view of the frame that built it, TLAS space =
/// the current view): view_now * inverse(view_built), as MTLPackedFloat4x3 (four columns of
/// three floats: the 3x3 part's columns, then the translation).
inline constexpr std::array<float, 12> IdentityRows() {
    return {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0};
}

inline std::array<float, 12> InstanceTransform(const std::array<float, 12>& view_now,
                                               const std::array<float, 12>& inv_view_built) {
    const auto m = Multiply3x4(view_now, inv_view_built);
    std::array<float, 12> packed{};
    for (int c = 0; c < 4; ++c) {
        for (int r = 0; r < 3; ++r) {
            packed[c * 3 + r] = m[r * 4 + c];
        }
    }
    return packed;
}

} // namespace Vulkan::RtShaders
