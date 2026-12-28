// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// Ray tracing: which chips get it and how the start choice resolves. Pure (no Metal), so the
// tests and the settings code share it. Constants live in namespace BbSettings like Upscaler.

#pragma once

#include <cstddef>
#include <cstdio>
#include <string_view>

namespace BbSettings {

/// bbport.ini ray_tracing (Values::ray_tracing).
enum RtMode : int { RtAuto = -1, RtOff = 0, RtOn = 1 };
/// bbport.ini ray_tracing_quality (Values::rt_quality). Low is the default (owner, 2026-12-27)
/// and what a missing or unknown value means.
enum RtQuality : int { RtLow = 0, RtMedium = 1, RtHigh = 2 };
inline constexpr int RtDefaultQuality = RtLow;
/// The ambient occlusion's default strength (ray_tracing_ao_strength, 0-1).
inline constexpr float RtDefaultAoStrength = 0.8f;

enum class RtSupport { Unsupported, Offered, Recommended };

namespace detail {
/// `word` in `text` with a non-alphanumeric character (or the end) after it.
inline bool HasWord(std::string_view text, std::string_view word) {
    for (size_t at = text.find(word); at != std::string_view::npos; at = text.find(word, at + 1)) {
        const size_t end = at + word.size();
        if (end == text.size() || !((text[end] >= 'a' && text[end] <= 'z') ||
                                    (text[end] >= 'A' && text[end] <= 'Z') ||
                                    (text[end] >= '0' && text[end] <= '9'))) {
            return true;
        }
    }
    return false;
}
} // namespace detail

/// Unsupported without the Apple9 family (M3 and later); Recommended on the bigger chips
/// (" Pro", " Max", " Ultra" in Metal's device name); Offered otherwise.
inline RtSupport ClassifyRtChip(std::string_view device_name, bool apple9) noexcept {
    if (!apple9) return RtSupport::Unsupported;
    for (std::string_view word : {" Pro", " Max", " Ultra"}) {
        if (detail::HasWord(device_name, word)) return RtSupport::Recommended;
    }
    return RtSupport::Offered;
}

/// Whether ray tracing starts on: auto only on Recommended, on also on Offered, never on
/// Unsupported.
inline bool ResolveRtStart(int ray_tracing, RtSupport support) noexcept {
    if (support == RtSupport::Unsupported || ray_tracing == RtOff) return false;
    if (ray_tracing == RtOn) return true;
    return support == RtSupport::Recommended;
}

/// Whether a quality level traces ambient occlusion and the lamps' shadows by itself: Low is
/// the moon's shadows alone, Medium and High trace all three.
inline constexpr bool RtLevelHasExtras(int quality) noexcept {
    return quality == RtMedium || quality == RtHigh;
}
/// bbport.ini ray_tracing_ao and ray_tracing_lights (auto|on|off, an RtMode): auto follows the
/// quality level, on and off are the player's own choice at any level. Picking a level in the
/// launcher or the overlay sets both back to auto, so a level is always what its hint says.
inline constexpr bool ResolveRtEffect(int choice, int quality) noexcept {
    return choice == RtOn || (choice != RtOff && RtLevelHasExtras(quality));
}

/// The overlay's "Ray-traced moon shadows" row: whether the switch works, else why not.
struct RtRowInfo {
    bool usable;
    const char* note; ///< "" when usable
};
inline RtRowInfo RtRow(RtSupport support, bool metal_renderer, bool created,
                       bool unavailable) noexcept {
    if (!metal_renderer) return {false, "Needs the Metal renderer"};
    if (unavailable) return {false, "Unavailable this session (see log)"};
    if (support == RtSupport::Unsupported) return {false, "Needs an M3 or newer"};
    if (!created) return {false, "Needs the Metal renderer"};
    return {true, ""};
}

/// The overlay's cost line: "Ray tracing: 1.3 ms".
inline void RtCostLine(char* out, size_t size, float ms) noexcept {
    std::snprintf(out, size, "Ray tracing: %.1f ms", double(ms));
}

} // namespace BbSettings
