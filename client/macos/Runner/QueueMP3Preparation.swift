import AVFoundation
import CoreFoundation
import CryptoKit
import Darwin
import Foundation

/// No output device or mixer authority. Caller owns the input lease, the
/// private cache directory and the lifetime of the newly created WAV.
enum QueueMP3Preparation {
  private static func writeAll(
    _ fd: Int32, _ buffer: UnsafeRawBufferPointer, before deadline: TimeInterval
  ) -> Bool {
    guard let base = buffer.baseAddress else { return false }
    var written = 0
    while written < buffer.count {
      guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
      let n = Darwin.write(fd, base + written, buffer.count - written)
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { return false }
      written += n
    }
    return true
  }

  // Some MP3s expose only the padded packet extent to Apple's reader. It can
  // equal a catalog millisecond by coincidence without defining time zero.
  private static func validFrames(_ url: URL) -> Int64? {
    var file: AudioFileID?
    guard AudioFileOpenURL(url as CFURL, .readPermission, kAudioFileMP3Type, &file) == noErr, let file else { return nil }
    defer { AudioFileClose(file) }
    var table = AudioFilePacketTableInfo(), size = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
    guard AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &size, &table) == noErr,
      size == MemoryLayout<AudioFilePacketTableInfo>.size, table.mPrimingFrames > 0,
      table.mRemainderFrames >= 0, table.mNumberValidFrames > 0 else { return nil }
    return table.mNumberValidFrames
  }

  private struct TimingSource {
    let encodedBytes: Int
    let sourceSha256: String
    let rateHz: Int
    let frames: Int64

    func wire(waveBytes: Int) -> [String: Any] {
      ["waveBytes": waveBytes, "encodedBytes": encodedBytes, "sourceSha256": sourceSha256,
       "sourceRateHz": rateHz, "sourceFrames": frames]
    }
  }

  static func prepare(_ arguments: Any?) -> Int? {
    prepare(arguments, timingSource: nil)
  }

  static func prepareWithTimingSource(_ arguments: Any?) -> [String: Any]? {
    var source: TimingSource?
    guard let bytes = prepare(arguments, timingSource: { source = $0 }) else { return nil }
    return source?.wire(waveBytes: bytes)
  }

  private static func prepare(_ arguments: Any?, timingSource: ((TimingSource) -> Void)?) -> Int? {
    guard let a = arguments as? [String: Any], let path = a["input"] as? String,
      let destination = a["output"] as? String, let size = a["encodedBytes"] as? Int,
      let budget = a["maxWaveBytes"] as? Int, let duration = a["durationMs"] as? Int,
      let digest = a["etag"] as? String, size > 0, size <= 32 * 1024 * 1024,
      duration > 0, duration <= 16_000_000, budget > 44, budget <= 128 * 1024 * 1024,
      digest.utf8.count == 32,
      path.hasPrefix("/"), !path.utf8.contains(0), !destination.utf8.contains(0),
      URL(fileURLWithPath: path).deletingLastPathComponent() == URL(fileURLWithPath: destination).deletingLastPathComponent(),
      URL(fileURLWithPath: destination).lastPathComponent.hasPrefix("dj-pcm-"), destination.hasSuffix(".wav") else { return nil }
    // Only an explicit plain-Queue full-source request may use decoded EOF
    // instead of the supplied nominal placement. All byte checks still apply.
    let measureFullSource: Bool
    if let mode = a["measureFullSource"] {
      guard let flag = mode as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
      measureFullSource = flag.boolValue
    } else {
      measureFullSource = false
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 20
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var st = stat(), fs = statfs()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size == size,
      fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: temp) }
      // Decode the checksum-verified snapshot, never a second open of the
      // mutable cache pathname. A replacement between acquisition and here
      // fails even if it has the same length and plays for the same duration.
      let snapshot = temp.appendingPathComponent("source.mp3")
      var sha256 = timingSource == nil ? nil : SHA256()
      do {
        let staged = open(snapshot.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard staged >= 0 else { return nil }
        var snapshotOpen = true
        defer { if snapshotOpen { close(staged) } }
        var bytes = [UInt8](repeating: 0, count: 64 * 1024), copied = 0, hash = Insecure.MD5()
        while copied <= size {
          guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
          let n = Darwin.read(fd, &bytes, min(bytes.count, size + 1 - copied))
          if n < 0 && errno == EINTR { continue }
          guard n >= 0, copied + n <= size else { return nil }
          if n == 0 { break }
          guard bytes.withUnsafeBytes({ raw in
            let part = UnsafeRawBufferPointer(rebasing: raw[..<n])
            hash.update(bufferPointer: part)
            sha256?.update(bufferPointer: part)
            return writeAll(staged, part, before: deadline)
          }) else { return nil }
          copied += n
        }
        guard copied == size, hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else { return nil }
        snapshotOpen = false
        guard close(staged) == 0 else { return nil }
      }
      let input = try AVAudioFile(forReading: snapshot, commonFormat: .pcmFormatInt16, interleaved: true)
      let fmt = input.processingFormat, channels = Int(fmt.channelCount), hz = fmt.sampleRate
      guard input.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEGLayer3,
        channels == 1 || channels == 2, hz >= 8000, hz <= 48000, hz.rounded() == hz,
        validFrames(snapshot) == input.length, input.length > 0, input.length <= (budget - 44) / (2 * channels),
        // Keep every verified gapless frame; never resize decoded PCM.
        measureFullSource || input.length * 1000 / Int64(hz) == Int64(duration),
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 8192) else { return nil }
      let frames = input.length, block = 2 * channels, pcmBytes = Int(frames) * block
      let out = open(destination, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard out >= 0 else { return nil }
      var openOutput = true
      defer { if openOutput { close(out) } }
      var done = false
      defer { if !done { unlink(destination) } }
      var header = Data("RIFF".utf8)
      func append<T: FixedWidthInteger>(_ n: T) { var le = n.littleEndian; withUnsafeBytes(of: &le) { header.append(contentsOf: $0) } }
      append(UInt32(pcmBytes + 36)); header.append(Data("WAVEfmt ".utf8)); append(UInt32(16))
      append(UInt16(1)); append(UInt16(channels)); append(UInt32(hz)); append(UInt32(Int(hz) * block))
      append(UInt16(block)); append(UInt16(16)); header.append(Data("data".utf8)); append(UInt32(pcmBytes))
      guard header.withUnsafeBytes({ writeAll(out, $0, before: deadline) }) else { return nil }
      var copied: Int64 = 0
      while copied < frames {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        let want = AVAudioFrameCount(min(Int64(buffer.frameCapacity), frames - copied))
        try input.read(into: buffer, frameCount: want)
        guard buffer.frameLength == want, let samples = buffer.int16ChannelData else { return nil }
        let page = UnsafeRawBufferPointer(start: samples[0], count: Int(want) * block)
        guard writeAll(out, page, before: deadline) else { return nil }
        copied += Int64(want)
      }
      guard input.framePosition == frames else { return nil }
      openOutput = false
      guard close(out) == 0, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
      done = true
      if let sha256, let timingSource {
        timingSource(TimingSource(encodedBytes: size,
          sourceSha256: "sha256:" + sha256.finalize().map({ String(format: "%02x", $0) }).joined(),
          rateHz: Int(hz), frames: frames))
      }
      return pcmBytes + 44
    } catch { return nil }
  }
}
