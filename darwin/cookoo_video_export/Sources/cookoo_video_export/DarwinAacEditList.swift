import CoreMedia
import Foundation

/// Restores the source presentation edit after passthrough muxing, leaving
/// all media bytes at their original offsets in the destination.
enum DarwinAacEditList {
  static func restore(source: URL, output: URL) throws {
    let sourceFile = try FileHandle(forReadingFrom: source)
    defer { try? sourceFile.close() }
    let original = try readMovie(sourceFile).box
    guard let sourceTrack = try audioTrack(original) else { return }
    let sourceMedia = try sourceTrack.required("mdia")
    guard try isAac(sourceMedia) else { throw CompositeFailure("Passthrough needs source AAC.") }
    guard let edit = try sourceTrack.child("edts")?.child("elst")?.data else { return }
    let version = try edit.integer(0, length: 1)
    guard version <= 1, try edit.integer(4) == 1 else { throw CompositeFailure("Unsupported AAC edit list.") }
    let segment = try edit.integer(8, length: version == 0 ? 4 : 8)
    let start = try edit.integer(version == 0 ? 12 : 16, length: version == 0 ? 4 : 8)
    guard start <= UInt64(Int64.max), try edit.integer(version == 0 ? 16 : 24) == 0x10000 else {
      throw CompositeFailure("Unsupported AAC edit offset or rate.")
    }

    let outputFile = try FileHandle(forUpdating: output)
    defer { try? outputFile.close() }
    let (movie, offset) = try readMovie(outputFile)
    guard let outputTrack = try audioTrack(movie) else { throw CompositeFailure("Output AAC track is missing.") }
    let outputMedia = try outputTrack.required("mdia")
    guard try isAac(outputMedia), try timescale(sourceMedia.required("mdhd")) == timescale(outputMedia.required("mdhd")),
          try sampleCount(sourceMedia) == sampleCount(outputMedia) else {
      throw CompositeFailure("AAC passthrough changed the source sample table.")
    }

    let movieHeader = try movie.required("mvhd")
    let rawDuration = (Double(segment) * Double(try timescale(movieHeader)) /
        Double(try timescale(original.required("mvhd")))).rounded()
    guard rawDuration.isFinite, rawDuration < Double(Int64.max) else {
      throw CompositeFailure("AAC edit duration is out of range.")
    }
    let duration = UInt64(rawDuration)
    try writeEdit(to: outputFile, movie: movie, offset: offset, track: outputTrack, duration: duration, start: start)
  }

  /// Trim priming from AAC produced by AudioMux's Apple AAC-LC encoder if
  /// AVFoundation's passthrough muxer omitted the encoder delay.
  static func trimEncoderPriming(output: URL, audioDuration: CMTime) throws {
    let file = try FileHandle(forUpdating: output)
    defer { try? file.close() }
    let (movie, offset) = try readMovie(file)
    guard let track = try audioTrack(movie) else { return }
    let media = try track.required("mdia")
    guard try isAac(media) else { return }
    if let edit = try track.child("edts")?.child("elst") {
      guard edit.version <= 1, try edit.data.integer(4) == 1,
            try edit.data.integer(edit.version == 0 ? 12 : 16, length: edit.version == 0 ? 4 : 8) == 0,
            try edit.data.integer(edit.version == 0 ? 16 : 24) == 0x10000 else { return }
    }

    let header = try media.required("mdhd")
    let mediaTimescale = try timescale(header)
    let movieTimescale = try timescale(movie.required("mvhd"))
    guard mediaTimescale == 48_000, let movieRate = Int32(exactly: movieTimescale) else { return }
    let priming: UInt64 = 2_112
    let samples = try header.data.integer(header.version == 0 ? 16 : 24, length: header.version == 0 ? 4 : 8)
    guard samples > priming, let available = Int64(exactly: samples - priming) else { return }
    let audibleDuration = CMTimeMinimum(audioDuration, CMTime(value: available, timescale: 48_000))
    let duration = CMTimeConvertScale(audibleDuration, timescale: movieRate, method: .roundTowardZero)
    guard duration.isNumeric, duration.value > 0 else { return }
    try writeEdit(to: file, movie: movie, offset: offset, track: track, duration: UInt64(duration.value), start: priming)
  }

  private static func writeEdit(
    to outputFile: FileHandle, movie: Box, offset: UInt64, track outputTrack: Box, duration: UInt64, start: UInt64
  ) throws {
    var elst = Data()
    for value in [0x01000000, 1] { elst.append(integer: UInt64(value), length: 4) }
    elst.append(integer: duration, length: 8)
    elst.append(integer: start, length: 8)
    elst.append(integer: 0x10000, length: 4)
    let children = try outputTrack.children().filter { $0.type != "edts" }.map {
      try $0.type == "tkhd" ? $0.duration(at: trackDurationOffset($0), replacing: duration) : $0
    }
    let edited = Box.container("trak", children + [.container("edts", [Box(type: "elst", data: elst)])])
    var updated = try movie.children().map { $0.type == "trak" && $0.data == outputTrack.data ? edited : $0 }
    let longest: UInt64 = try updated.filter { $0.type == "trak" }.map { track -> UInt64 in
      let header = try track.required("tkhd")
      return try header.data.integer(trackDurationOffset(header), length: header.version == 0 ? 4 : 8)
    }.max() ?? 0
    updated = try updated.map {
      try $0.type == "mvhd" ? $0.duration(at: $0.version == 0 ? 16 : 24, replacing: longest) : $0
    }
    let newMovie = Box.container("moov", updated).encoded
    let end = try outputFile.seekToEnd()
    if offset + UInt64(movie.data.count + 8) == end {
      try outputFile.seek(toOffset: offset)
      try outputFile.write(contentsOf: newMovie)
      try outputFile.truncate(atOffset: offset + UInt64(newMovie.count))
    } else {
      try outputFile.write(contentsOf: newMovie)
      try outputFile.seek(toOffset: offset + 4)
      try outputFile.write(contentsOf: Data("free".utf8))
    }
  }

  private static func audioTrack(_ movie: Box) throws -> Box? {
    let tracks = try movie.children().filter {
      guard $0.type == "trak", let header = try $0.child("mdia")?.child("hdlr") else { return false }
      return try header.data.integer(8) == 0x736f756e
    }
    guard tracks.count <= 1 else { throw CompositeFailure("Only one source audio track is supported.") }
    return tracks.first
  }

  private static func timescale(_ box: Box) throws -> UInt64 {
    let rate = try box.data.integer(box.version == 0 ? 12 : 20)
    guard rate > 0 else { throw CompositeFailure("Invalid MP4 timescale.") }
    return rate
  }

  private static func trackDurationOffset(_ box: Box) -> Int { box.version == 0 ? 20 : 28 }

  private static func table(_ media: Box) throws -> Box {
    try media.required("minf").required("stbl")
  }

  private static func isAac(_ media: Box) throws -> Bool {
    try table(media).required("stsd").data.integer(12) == 0x6d703461
  }

  private static func sampleCount(_ media: Box) throws -> UInt64 {
    try table(media).required("stsz").data.integer(8)
  }

  private static func readMovie(_ file: FileHandle) throws -> (box: Box, offset: UInt64) {
    let length = try file.seekToEnd()
    var offset: UInt64 = 0
    while offset <= length, length - offset >= 8 {
      try file.seek(toOffset: offset)
      guard let header = try file.read(upToCount: 8), header.count == 8 else { break }
      let type = String(decoding: header.suffix(4), as: UTF8.self)
      let size = try header.integer(0)
      var boxSize = size == 0 ? length - offset : size
      if size == 1 {
        guard let extended = try file.read(upToCount: 8) else { break }
        boxSize = try extended.integer(0, length: 8)
      }
      let headerSize: UInt64 = size == 1 ? 16 : 8
      guard boxSize >= headerSize, boxSize <= length - offset else { throw CompositeFailure("Invalid MP4 box.") }
      if type == "moov" {
        guard size > 1, size <= 16 * 1024 * 1024,
              let data = try file.read(upToCount: Int(size - 8)), data.count == Int(size - 8) else {
          throw CompositeFailure("Unsupported MP4 movie metadata size.")
        }
        return (Box(type: type, data: data), offset)
      }
      offset += boxSize
    }
    throw CompositeFailure("MP4 movie metadata is missing.")
  }

  private struct Box {
    let type: String
    let data: Data
    var version: UInt8 { data.first ?? 0 }
    var encoded: Data {
      var result = Data()
      result.append(integer: UInt64(data.count + 8), length: 4)
      result.append(contentsOf: type.utf8)
      result.append(data)
      return result
    }

    static func container(_ type: String, _ boxes: [Box]) -> Box {
      Box(type: type, data: boxes.reduce(into: Data()) { $0.append($1.encoded) })
    }

    func children() throws -> [Box] {
      var result: [Box] = []
      var offset = 0
      while offset < data.count {
        let size = Int(try data.integer(offset))
        guard size >= 8, size <= data.count - offset else { throw CompositeFailure("Invalid MP4 child box.") }
        let name = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
        result.append(Box(type: name, data: data.subdata(in: (offset + 8)..<(offset + size))))
        offset += size
      }
      return result
    }

    func child(_ type: String) throws -> Box? { try children().first { $0.type == type } }

    func required(_ type: String) throws -> Box {
      guard let box = try child(type) else { throw CompositeFailure("Missing MP4 box: \(type).") }
      return box
    }

    func duration(at offset: Int, replacing duration: UInt64) throws -> Box {
      let length = version == 0 ? 4 : 8
      guard offset + length <= data.count, length == 8 || duration <= UInt32.max else {
        throw CompositeFailure("Unsupported MP4 duration.")
      }
      var encoded = Data()
      encoded.append(integer: duration, length: length)
      var updated = data
      updated.replaceSubrange(offset..<(offset + length), with: encoded)
      return Box(type: type, data: updated)
    }
  }
}

private extension Data {
  func integer(_ offset: Int, length: Int = 4) throws -> UInt64 {
    guard offset >= 0, offset + length <= count else { throw CompositeFailure("Truncated MP4 metadata.") }
    return self[offset..<(offset + length)].reduce(0) { ($0 << 8) | UInt64($1) }
  }

  mutating func append(integer: UInt64, length: Int) {
    for index in (0..<length).reversed() { append(UInt8(truncatingIfNeeded: integer >> (8 * index))) }
  }
}
