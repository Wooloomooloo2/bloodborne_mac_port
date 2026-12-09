// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>

namespace BbThd {
inline constexpr int kNpUtilErrorNotMatch = static_cast<int>(0x80550609);
inline constexpr std::size_t kMaxDatagram = 65507;

namespace Signal {
inline constexpr std::size_t kPacket = 46;     // what NpSignaling reads
inline constexpr std::size_t kMaxWire = 64;    // drop anything longer on the P2P port
inline constexpr int kMaxQueued = 256;         // pending dispatcher jobs for signaling

inline bool IsSignal(const std::uint8_t* data, std::size_t size) {
    static constexpr std::uint8_t kMagic[4] = {0xfe, 'b', 'b', 's'};
    return size >= sizeof(kMagic) && std::memcmp(data, kMagic, sizeof(kMagic)) == 0;
}
// Wire length we will accept on the P2P port (before copying the first kPacket bytes).
inline bool WireOk(std::size_t size) { return size >= kPacket && size <= kMaxWire; }

// The sender's online id (the vendored packet's `from`: 16 bytes after magic, kind and reason,
// NUL-padded). Only after WireOk.
inline constexpr std::size_t kFromAt = 6, kIdLen = 16;
inline std::string FromId(const std::uint8_t* data) {
    const char* p = reinterpret_cast<const char*>(data + kFromAt);
    std::size_t n = 0;
    while (n < kIdLen && p[n]) ++n;
    return std::string(p, n);
}
// Whether a signaling datagram from `source` (network order) may come from the room member whose
// addresses the server gave us: its public or LAN address (any port: NATs may pick another), or
// through the server's relay, which names the sender itself. Anyone else must not get our answer
// (which would also open the source filter to them) nor make the vendored code keep state.
inline bool FromMember(std::uint32_t source, bool via_relay, std::uint32_t member_addr, std::uint32_t member_local) {
    if (via_relay) return true;
    return source && (source == member_addr || source == member_local);
}
}

inline int CompareOnlineId(const void* a, const void* b) {
    return std::strncmp(static_cast<const char*>(a), static_cast<const char*>(b), 16) != 0 ? kNpUtilErrorNotMatch : 0;
}

inline int CompareNpId(const void* a, const void* b) {
    const auto* x = static_cast<const std::uint8_t*>(a);
    const auto* y = static_cast<const std::uint8_t*>(b);
    if (CompareOnlineId(x, y) != 0) return kNpUtilErrorNotMatch;
    if (std::memcmp(x + 20, y + 20, 8) != 0) return kNpUtilErrorNotMatch;
    if (std::memcmp(x + 28, y + 28, 8) != 0) return kNpUtilErrorNotMatch;
    return 0;
}
}
