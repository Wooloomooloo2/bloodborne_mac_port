// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// Ray tracing: which chips get it and how the start choice resolves. Pure (no Metal), so the
// tests and the settings code share it. Constants live in namespace BbSettings like Upscaler.

#pragma once

#include <string_view>

namespace BbSettings {

/// bbport.ini ray_tracing (Values::ray_tracing).
enum RtMode : int { RtAuto = -1, RtOff = 0, RtOn = 1 };
/// bbport.ini ray_tracing_quality (Values::rt_quality).
enum RtQuality : int { RtLow = 0, RtMedium = 1, RtHigh = 2 };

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

} // namespace BbSettings
