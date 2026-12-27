// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import Metal

/// Which Macs get ray-traced moon shadows. Mirrors gpu/shim/bbport_rt_support.h ClassifyRtChip
/// (tests/test_rt_settings.cpp and launcher/Tests/main.swift use the same case table).
enum RtSupport: Equatable {
    case unsupported, offered, recommended

    /// Not Apple9 (M3 and later): unsupported. " Pro", " Max" or " Ultra" as a whole word in
    /// Metal's device name: recommended. Otherwise offered.
    static func classify(name: String, apple9: Bool) -> RtSupport {
        if !apple9 { return .unsupported }
        for word in [" Pro", " Max", " Ultra"] {
            var from = name.startIndex
            while let r = name.range(of: word, range: from..<name.endIndex) {
                if r.upperBound == name.endIndex || !(name[r.upperBound].isASCII && (name[r.upperBound].isLetter || name[r.upperBound].isNumber)) {
                    return .recommended
                }
                from = name.index(after: r.lowerBound)
            }
        }
        return .offered
    }

    /// What "Auto" resolves to at start.
    var autoStartsOn: Bool { self == .recommended }

    /// This Mac's GPU, from the system default Metal device.
    static func current() -> RtSupport {
        guard let device = MTLCreateSystemDefaultDevice() else { return .unsupported }
        return classify(name: device.name, apple9: device.supportsFamily(.apple9))
    }
}
