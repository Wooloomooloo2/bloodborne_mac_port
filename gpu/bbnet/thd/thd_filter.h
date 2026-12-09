// SPDX-License-Identifier: GPL-3.0-or-later
// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// Which sources may hand datagrams to the game on the P2P port: only those this process sent to
// lately (game datagrams, signaling, hole-punch probes), the way a NAT's filter works. A peer in
// our session gets our signaling answer (and probes) before its game data arrives; anyone else
// who knows the port can no longer put datagrams in front of the game. Relay deliveries are
// keyed server:vport, the same key our sends through the relay use.
#pragma once
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <unordered_map>

namespace BbThd {

class SourceFilter {
public:
    using Clock = std::chrono::steady_clock;
    // Long enough for a quiet stretch in a session (each send refreshes the entry), short enough
    // that a former peer drops out after it leaves.
    static constexpr auto kKeep = std::chrono::minutes(5);
    static constexpr std::size_t kMax = 1024;

    // A destination we sent to (key = addr | port << 32, both network order).
    void Sent(std::uint64_t key, Clock::time_point now = Clock::now()) {
        sent_[key] = now;
        if (sent_.size() > kMax) Trim(now);
    }
    bool Allowed(std::uint64_t key, Clock::time_point now = Clock::now()) const {
        auto it = sent_.find(key);
        return it != sent_.end() && now - it->second <= kKeep;
    }
    std::size_t Size() const { return sent_.size(); }
    void Clear() { sent_.clear(); }

private:
    void Trim(Clock::time_point now) {
        for (auto it = sent_.begin(); it != sent_.end();) {
            it = now - it->second > kKeep ? sent_.erase(it) : std::next(it);
        }
        while (sent_.size() > kMax) {
            auto oldest = sent_.begin();
            for (auto it = sent_.begin(); it != sent_.end(); ++it) {
                if (it->second < oldest->second) oldest = it;
            }
            sent_.erase(oldest);
        }
    }
    std::unordered_map<std::uint64_t, Clock::time_point> sent_;
};

} // namespace BbThd
