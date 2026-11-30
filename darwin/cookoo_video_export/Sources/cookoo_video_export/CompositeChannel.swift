import AVFoundation
import CoreImage
#if os(macOS)
import FlutterMacOS
#else
import Flutter
#endif

final class CompositeChannel {
  private var jobs: [String: DarwinCompositeJob] = [:]

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any], let id = args["id"] as? String else {
      result(FlutterError(code: "invalid_arguments", message: "Missing composite job id.", details: nil))
      return
    }
    switch call.method {
    case "start":
      do {
        let job = try DarwinCompositeJob(args)
        guard jobs[id] == nil, !jobs.values.contains(where: { $0.output == job.output }) else {
          throw CompositeFailure("A composite job already owns this destination.")
        }
        jobs[id] = job
        Task { @MainActor in
          defer { self.jobs.removeValue(forKey: id) }
          do {
            result(try await job.run())
          } catch {
            result(FlutterError(code: job.cancelled ? "cancelled" : "composite_failed",
                                message: error.localizedDescription, details: nil))
          }
        }
      } catch {
        result(FlutterError(code: "composite_failed", message: error.localizedDescription, details: nil))
      }
    case "progress":
      result(jobs[id]?.progress)
    case "cancel":
      jobs[id]?.cancel()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func close() {
    jobs.values.forEach { $0.cancel() }
  }
}

struct CompositeFailure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

private final class DarwinCompositeJob {
  let output: URL
  private let source: URL
  private let passthrough: Bool
  private let layers: [DarwinOverlayLayer]
  private var session: AVAssetExportSession?
  private var progressBase: Double = 0
  private var progressScale: Double = 1
  private(set) var cancelled = false

  var progress: Double? { session.map { progressBase + progressScale * Double($0.progress) } }

  init(_ args: [String: Any]) throws {
    guard let sourcePath = args["source"] as? String, let outputPath = args["output"] as? String,
          let tracks = args["tracks"] as? [[[String: Any]]] else {
      throw CompositeFailure("Invalid composite arguments.")
    }
    source = URL(fileURLWithPath: sourcePath).standardizedFileURL.resolvingSymlinksInPath()
    output = URL(fileURLWithPath: outputPath).standardizedFileURL.resolvingSymlinksInPath()
    guard source != output, FileManager.default.fileExists(atPath: source.path),
          !FileManager.default.fileExists(atPath: output.path) else {
      throw CompositeFailure("Source must exist and output must be a new file.")
    }
    passthrough = args["audio"] as? String == "passthrough"
    layers = try tracks.filter { !$0.isEmpty }.map { try DarwinOverlayLayer($0) }
  }

  func cancel() {
    cancelled = true
    session?.cancelExport()
  }

  @MainActor
  func run() async throws -> [String: Any] {
    let started = ProcessInfo.processInfo.systemUptime
    let directory = output.deletingLastPathComponent()
    let silent = directory.appendingPathComponent("composite-\(UUID()).mp4")
    let finalized = directory.appendingPathComponent("composite-\(UUID()).mp4")
    defer {
      try? FileManager.default.removeItem(at: silent)
      try? FileManager.default.removeItem(at: finalized)
    }
    let original = AVURLAsset(url: source)
    let duration = try await original.load(.duration)
    let audios = try await original.loadTracks(withMediaType: .audio)
    let needsMux = passthrough && !audios.isEmpty
    if needsMux && audios.count != 1 { throw CompositeFailure("Only one source audio track is supported.") }
    let video = try await videoTrack(original)
    let assetForRender: AVAsset
    let timingTrack: AVAssetTrack
    if needsMux {
      let composition = AVMutableComposition()
      timingTrack = try await insert(video, from: duration, in: composition, type: .video)
      assetForRender = composition
    } else {
      assetForRender = original
      timingTrack = video
    }

    let compositor = DarwinOverlayRenderer(layers: layers)
    let composition = AVMutableVideoComposition(asset: assetForRender, applyingCIFiltersWithHandler: compositor.render)
    composition.sourceTrackIDForFrameTiming = timingTrack.trackID
    composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
    composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
    composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
    guard let encoder = AVAssetExportSession(asset: assetForRender, presetName: AVAssetExportPresetHighestQuality) else {
      throw CompositeFailure("No compatible AVFoundation H.264 exporter.")
    }
    encoder.videoComposition = composition
    try await export(encoder, to: needsMux ? silent : finalized, base: 0, scale: needsMux ? 0.9 : 1)

    if needsMux, let audio = audios.first {
      let encoded = AVURLAsset(url: silent)
      let mux = AVMutableComposition()
      _ = try await insert(try await videoTrack(encoded), from: try await encoded.load(.duration), in: mux, type: .video)
      _ = try await insert(audio, from: duration, in: mux, type: .audio)
      guard let passthrough = AVAssetExportSession(asset: mux, presetName: AVAssetExportPresetPassthrough) else {
        throw CompositeFailure("Could not create AAC passthrough muxer.")
      }
      try await export(passthrough, to: finalized, base: 0.9, scale: 0.1)
      try DarwinAacEditList.restore(source: source, output: finalized)
    }
    guard !cancelled else { throw CompositeFailure("Composite export cancelled.") }
    let bytes = try finalized.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    try FileManager.default.moveItem(at: finalized, to: output)
    return ["path": output.path, "bytes": bytes,
            "metrics": ["nativeMs": (ProcessInfo.processInfo.systemUptime - started) * 1000,
                        "outputMs": duration.seconds * 1000,
                        "width": Int(composition.renderSize.width),
                        "height": Int(composition.renderSize.height)]]
  }

  private func videoTrack(_ asset: AVAsset) async throws -> AVAssetTrack {
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
      throw CompositeFailure("Source has no video track.")
    }
    return track
  }

  private func insert(_ source: AVAssetTrack, from duration: CMTime,
                      in composition: AVMutableComposition, type: AVMediaType) async throws -> AVMutableCompositionTrack {
    guard let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else {
      throw CompositeFailure("Could not add a \(type.rawValue) track.")
    }
    let range = try await source.load(.timeRange).intersection(CMTimeRange(start: .zero, duration: duration))
    try track.insertTimeRange(range, of: source, at: range.start)
    if type == .video { track.preferredTransform = try await source.load(.preferredTransform) }
    return track
  }

  @MainActor
  private func export(_ encoder: AVAssetExportSession, to url: URL, base: Double, scale: Double) async throws {
    guard !cancelled else { throw CompositeFailure("Composite export cancelled.") }
    session = encoder
    progressBase = base
    progressScale = scale
    encoder.outputURL = url
    encoder.outputFileType = .mp4
    await withCheckedContinuation { continuation in
      encoder.exportAsynchronously { continuation.resume() }
    }
    session = nil
    guard encoder.status == .completed, !cancelled else {
      throw encoder.error ?? CompositeFailure("AVFoundation composite export did not complete.")
    }
  }
}
