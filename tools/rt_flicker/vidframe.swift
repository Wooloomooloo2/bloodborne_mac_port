// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// vidframe <movie> <out-prefix> <t1> [t2 ...]: frames at the given seconds as <prefix>-<t>.jpg (half size)
import AVFoundation
import AppKit
let a = CommandLine.arguments
let asset = AVURLAsset(url: URL(fileURLWithPath: a[1]))
let gen = AVAssetImageGenerator(asset: asset)
gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
gen.maximumSize = CGSize(width: 1280, height: 800)
for s in a[3...] {
  let t = CMTime(seconds: Double(s)!, preferredTimescale: 600)
  guard let cg = try? gen.copyCGImage(at: t, actualTime: nil) else { print("no frame at \(s)"); continue }
  let rep = NSBitmapImageRep(cgImage: cg)
  let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])!
  try! data.write(to: URL(fileURLWithPath: "\(a[2])-\(s).jpg"))
}
