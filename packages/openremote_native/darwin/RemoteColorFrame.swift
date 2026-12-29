// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import CoreImage
import CoreVideo
import Foundation

/// A decoded HDR picture (BT.2020 PQ).
struct RemoteColorFrame {
  let decodedHDR: CVPixelBuffer
  let width: Int
  let height: Int
  let serial: UInt32

  init(decodedHDR: CVPixelBuffer, serial: UInt32) {
    self.decodedHDR = decodedHDR
    self.serial = serial
    width = CVPixelBufferGetWidth(decodedHDR)
    height = CVPixelBufferGetHeight(decodedHDR)
  }

  func snapshotPNG() -> Data? {
    guard let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ),
          let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let image = CIImage(cvPixelBuffer: decodedHDR, options: [.colorSpace: pq])
    return CIContext(options: [.cacheIntermediates: false]).pngRepresentation(
      of: image, format: .RGBA8, colorSpace: srgb)
  }
}

/// Sparse, display-referred samples of the native video under the stats.
/// The normalized Flutter crop starts at the top left, Core Image at the bottom left.
enum ViewerRegionLuma {
  private static let context = CIContext(options: [.cacheIntermediates: false])

  static func read(_ buffer: CVPixelBuffer?, hdr: Bool, crop: Any?, result: @escaping (Any?) -> Void) {
    guard let buffer, let rect = crop as? [Double], rect.count == 4,
          rect.allSatisfy({ (0...1).contains($0) }),
          rect[2] > rect[0], rect[3] > rect[1] else { return result(nil) }
    DispatchQueue.global(qos: .utility).async {
      let luma = median(buffer, hdr: hdr, rect: rect)
      DispatchQueue.main.async { result(luma) }
    }
  }

  static func median(_ buffer: CVPixelBuffer, hdr: Bool, rect: [Double]) -> Int? {
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    var options: [CIImageOption: Any] = [:]
    if hdr { options[.colorSpace] = CGColorSpace(name: CGColorSpace.itur_2100_PQ) }
    let image = CIImage(cvPixelBuffer: buffer, options: options)
    let w = image.extent.width, h = image.extent.height
    let side = 15
    let sx = CGFloat(side) / ((rect[2] - rect[0]) * w)
    let sy = CGFloat(side) / ((rect[3] - rect[1]) * h)
    let tile = image.samplingNearest().transformed(by: CGAffineTransform(
      a: sx, b: 0, c: 0, d: sy, tx: -rect[0] * w * sx, ty: -(1 - rect[3]) * h * sy))
    var pixels = [UInt8](repeating: 0, count: side * side * 4)
    context.render(tile, toBitmap: &pixels, rowBytes: side * 4,
                   bounds: CGRect(x: 0, y: 0, width: side, height: side),
                   format: .RGBA8, colorSpace: srgb)
    var samples: [Int] = []
    for i in stride(from: 0, to: pixels.count, by: 4) {
      let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
      samples.append((54 * r + 183 * g + 19 * b) >> 8)
    }
    samples.sort()
    return samples[samples.count / 2]
  }
}
