// SPDX-License-Identifier: GPL-3.0-or-later
// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// The P2P port's source filter (thd_filter.h): only sources we sent to reach the game.
#include "thd/thd_filter.h"
#include "thd/thd_signal.h"

#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>

int main() {
    using BbThd::SourceFilter;
    using namespace std::chrono;
    const auto t0 = SourceFilter::Clock::now();
    SourceFilter f;
    const std::uint64_t peer = 0x0100007fULL | (0x5b0eULL << 32), stranger = 0x0200007fULL | (0x5b0eULL << 32);

    // Nobody is allowed before we send.
    assert(!f.Allowed(peer, t0));
    f.Sent(peer, t0);
    assert(f.Allowed(peer, t0));
    assert(!f.Allowed(stranger, t0));
    // Same address, other port: not the peer.
    assert(!f.Allowed(0x0100007fULL | (0x5b0fULL << 32), t0));

    // Each send refreshes; quiet longer than kKeep expires.
    assert(f.Allowed(peer, t0 + SourceFilter::kKeep));
    assert(!f.Allowed(peer, t0 + SourceFilter::kKeep + seconds(1)));
    f.Sent(peer, t0 + SourceFilter::kKeep);
    assert(f.Allowed(peer, t0 + SourceFilter::kKeep + seconds(1)));

    // Bounded: past kMax the expired go first, then the oldest; the newest stays.
    SourceFilter g;
    for (std::uint64_t i = 0; i < SourceFilter::kMax + 10; ++i) g.Sent(i + 1, t0 + milliseconds(i));
    assert(g.Size() <= SourceFilter::kMax);
    assert(g.Allowed(SourceFilter::kMax + 10, t0 + milliseconds(SourceFilter::kMax + 10)));
    assert(!g.Allowed(1, t0 + milliseconds(SourceFilter::kMax + 10)));
    g.Sent(peer, t0 + hours(1));
    assert(g.Size() <= SourceFilter::kMax);
    assert(g.Allowed(peer, t0 + hours(1)));

    // Signaling: the sender's id, and only a room member's address (any port) or the relay.
    std::uint8_t pkt[BbThd::Signal::kPacket] = {0xfe, 'b', 'b', 's', 0x01, 0};
    std::memcpy(pkt + 6, "Hunter_1", 8);
    assert(BbThd::Signal::FromId(pkt) == "Hunter_1");
    std::memset(pkt + 6, 'A', 16); // no NUL inside the field: 16 bytes, never past it
    pkt[22] = 'B';
    assert(BbThd::Signal::FromId(pkt) == std::string(16, 'A'));
    std::memset(pkt + 6, 0, 16);
    assert(BbThd::Signal::FromId(pkt).empty());
    const std::uint32_t pub = 0x0a0b0c0d, lan = 0x6401a8c0, other = 0x01020304;
    assert(BbThd::Signal::FromMember(pub, false, pub, lan));
    assert(BbThd::Signal::FromMember(lan, false, pub, lan));
    assert(!BbThd::Signal::FromMember(other, false, pub, lan));
    assert(!BbThd::Signal::FromMember(0, false, 0, 0));
    assert(BbThd::Signal::FromMember(other, true, pub, lan));

    std::puts("thd filter: ok");
    return 0;
}
