// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// vidlum <movie> <cols> <rows>: per frame "t l0 l1 ..." mean luma (0-255) of each grid cell of the
// inner picture (5%..95% x, 15%..95% y: no HUD, no title bar).
import AVFoundation
import CoreVideo
let args = CommandLine.arguments
let url = URL(fileURLWithPath: args[1])
let cols = Int(args[2]) ?? 8, rows = Int(args[3]) ?? 6
let asset = AVURLAsset(url: url)
let sem = DispatchSemaphore(value: 0)
var track: AVAssetTrack?
Task { track = try? await asset.loadTracks(withMediaType: .video).first; sem.signal() }
sem.wait()
guard let track else { print("no video track"); exit(1) }
let reader = try! AVAssetReader(asset: asset)
let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
reader.add(out); reader.startReading()
while let sb = out.copyNextSampleBuffer() {
  guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
  let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
  CVPixelBufferLockBaseAddress(pb, .readOnly)
  let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
  let p = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
  let x0 = w * 5 / 100, x1 = w * 95 / 100, y0 = h * 15 / 100, y1 = h * 95 / 100
  var line = String(format: "%.4f", t)
  for r in 0..<rows { for c in 0..<cols {
    let ax = x0 + (x1 - x0) * c / cols, bx = x0 + (x1 - x0) * (c + 1) / cols
    let ay = y0 + (y1 - y0) * r / rows, by = y0 + (y1 - y0) * (r + 1) / rows
    var sum: UInt64 = 0, n: UInt64 = 0
    var y = ay
    while y < by { var x = ax
      while x < bx { let q = p + y * bpr + x * 4
        sum += (UInt64(q[0]) * 29 + UInt64(q[1]) * 150 + UInt64(q[2]) * 77) >> 8; n += 1; x += 2 }
      y += 2 }
    line += String(format: " %.3f", Double(sum) / Double(max(n, 1)))
  } }
  print(line)
  CVPixelBufferUnlockBaseAddress(pb, .readOnly)
}
