import AVFoundation
import CoreImage

private struct DarwinTimedImage {
  let url: URL
  let start: Int64
  let end: Int64
  let placement: CGRect
  let keyframes: [(time: Int64, scale: CGFloat)]

  init(_ args: [String: Any]) throws {
    guard let file = args["path"] as? String, let start = args["startUs"] as? NSNumber,
          let end = args["endUs"] as? NSNumber, let left = args["left"] as? NSNumber,
          let top = args["top"] as? NSNumber, let width = args["width"] as? NSNumber,
          let height = args["height"] as? NSNumber else { throw CompositeFailure("Invalid overlay image.") }
    url = URL(fileURLWithPath: file)
    self.start = start.int64Value
    self.end = end.int64Value
    placement = CGRect(x: left.doubleValue, y: top.doubleValue, width: width.doubleValue, height: height.doubleValue)
    keyframes = try (args["keyframes"] as? [[String: NSNumber]] ?? []).map {
      guard let time = $0["timeUs"], let scale = $0["scale"] else { throw CompositeFailure("Invalid keyframe.") }
      return (time.int64Value, CGFloat(scale.doubleValue))
    }
  }

  func scale(at time: Int64) -> CGFloat {
    let relative = time - start
    guard let next = keyframes.firstIndex(where: { $0.time >= relative }) else { return keyframes.last?.scale ?? 1 }
    let to = keyframes[next]
    guard next > 0 else { return to.scale }
    let from = keyframes[next - 1]
    let fraction = CGFloat(relative - from.time) / CGFloat(to.time - from.time)
    return from.scale + (to.scale - from.scale) * fraction
  }
}

final class DarwinOverlayLayer {
  private let images: [DarwinTimedImage]
  private var cached: (url: URL, image: CIImage)?
  private let lock = NSLock()

  init(_ args: [[String: Any]]) throws {
    images = try args.map(DarwinTimedImage.init)
  }

  func image(at time: Int64, in bounds: CGRect) throws -> CIImage? {
    var lo = 0
    var hi = images.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if images[mid].start <= time { lo = mid + 1 } else { hi = mid }
    }
    guard lo > 0, time < images[lo - 1].end else { return nil }
    let frame = images[lo - 1]
    let bitmap = try decodedImage(at: frame.url)
    let p = frame.placement
    let scale = frame.scale(at: time)
    let width = p.width * bounds.width * scale
    let height = p.height * bounds.height * scale
    let x = bounds.minX + (p.midX * bounds.width) - width / 2
    let y = bounds.maxY - (p.midY * bounds.height) - height / 2
    return bitmap.transformed(by: CGAffineTransform(translationX: -bitmap.extent.minX, y: -bitmap.extent.minY))
      .transformed(by: CGAffineTransform(scaleX: width / bitmap.extent.width, y: height / bitmap.extent.height))
      .transformed(by: CGAffineTransform(translationX: x, y: y))
  }

  private func decodedImage(at url: URL) throws -> CIImage {
    lock.lock()
    defer { lock.unlock() }
    if let cached, cached.url == url { return cached.image }
    guard let image = CIImage(contentsOf: url), image.extent.width > 0, image.extent.height > 0 else {
      throw CompositeFailure("Could not decode PNG overlay.")
    }
    cached = (url, image)
    return image
  }
}

final class DarwinOverlayRenderer {
  private let layers: [DarwinOverlayLayer]

  init(layers: [DarwinOverlayLayer]) { self.layers = layers }

  func render(_ request: AVAsynchronousCIImageFilteringRequest) {
    autoreleasepool {
      do {
        let bounds = request.sourceImage.extent
        let time = CMTimeConvertScale(request.compositionTime, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
        var composed = request.sourceImage
        for layer in layers {
          if let overlay = try layer.image(at: time, in: bounds) {
            composed = overlay.composited(over: composed)
          }
        }
        request.finish(with: composed.cropped(to: bounds), context: nil)
      } catch {
        request.finish(with: error)
      }
    }
  }
}
