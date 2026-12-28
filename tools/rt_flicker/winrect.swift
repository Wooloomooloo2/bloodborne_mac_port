// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as! [[String: Any]]
for w in list {
  let owner = w[kCGWindowOwnerName as String] as? String ?? ""
  let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
  let h = b["Height"] as? Double ?? 0
  if owner.hasPrefix("bbgpu-host"), h > 300 {
    print("\(w[kCGWindowNumber as String]!) \(Int(b["X"] as? Double ?? 0)),\(Int(b["Y"] as? Double ?? 0)),\(Int(b["Width"] as? Double ?? 0)),\(Int(h))"); break }
}
