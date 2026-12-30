import Darwin
import Foundation
import zlib

// Seek via the ZIP directory. A large Google export can include gigabytes of
// unrelated data. Never inflate those files or materialize an extraction tree.
enum TakeoutInput {
  private static let documentLimit = 512 * 1024 * 1024
  private static let chunkSize = 64 * 1024
  private static let directoryLimit = 64 * 1024 * 1024

  enum Kind: String {
    case library = "csv", json, html

    init?(member: String) {
      var parts = member.lowercased().components(separatedBy: "/")
      if parts.first == "takeout" { parts.removeFirst() }
      if ["youtube and youtube music", "youtube music", "youtube"].contains(parts.first ?? "") {
        parts.removeFirst()
      }
      guard (1...2).contains(parts.count), let name = parts.popLast(), parts.first != "" else { return nil }
      let folder = parts.first ?? ""
      switch name {
      case "library.csv", "music-library-songs.csv", "music library songs.csv":
        guard ["", "music-library-songs", "music library songs", "music", "music (library and uploads)"].contains(folder) else { return nil }
        self = .library
      case "watch-history.json", "history.json", "watch-history.html":
        guard folder == "" || folder == "history" else { return nil }
        self = name.hasSuffix(".html") ? .html : .json
      default: return nil
      }
    }
  }

  static func read(_ urls: [URL], cancelled: () -> Bool,
                   consume: (Data, Kind, Bool) throws -> Void) throws {
    guard urls.count <= 64 else { throw TakeoutFailure.limit }
    var library: Document?
    var history: (Kind, Document)?
    func add(_ kind: Kind, _ doc: Document) throws {
      guard doc.size <= documentLimit, doc.packed <= documentLimit + 1024 * 1024 else { throw TakeoutFailure.limit }
      if kind == .library {
        guard library == nil else { throw TakeoutFailure.conflict }
        library = doc
      } else {
        guard history == nil else { throw TakeoutFailure.conflict }
        history = (kind, doc)
      }
    }
    for url in urls {
      if cancelled() { throw TakeoutFailure.cancelled }
      let file = try LocalFile(url)
      let ext = url.pathExtension.lowercased()
      if ext == "zip" {
        try scan(file, cancelled: cancelled, classify: Kind.init(member:), add: add)
      } else if let kind = Kind(rawValue: ext) {
        try add(kind, Document(file: file, offset: 0, packed: file.size, size: file.size, crc: nil, deflated: false))
      } else {
        throw TakeoutFailure.unreadable
      }
    }
    guard library != nil || history != nil else { throw TakeoutFailure.unreadable }
    // The library resolves IDs in otherwise ambiguous watch records.
    for case let (kind, document)? in [library.map { (Kind.library, $0) }, history] {
      try document.stream(cancelled: cancelled) { try consume($0, kind, false) }
      if cancelled() { throw TakeoutFailure.cancelled }
      try consume(Data(), kind, true)
    }
  }

  final class LocalFile {
    private let fd: Int32
    let size: Int

    init(_ url: URL) throws {
      guard url.isFileURL else { throw TakeoutFailure.unreadable }
      let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard descriptor >= 0 else { throw TakeoutFailure.unreadable }
      var info = stat()
      guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_size >= 0, info.st_size <= 1 << 40 else {
        close(descriptor)
        throw TakeoutFailure.unreadable
      }
      fd = descriptor
      size = Int(info.st_size)
    }

    deinit { close(fd) }

    func bytes(_ offset: Int, _ count: Int) throws -> Data {
      guard count >= 0, offset >= 0, offset <= size - count else { throw TakeoutFailure.unreadable }
      var data = Data(count: count)
      try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
        var read = 0
        while read < count {
          let n = pread(fd, buffer.baseAddress!.advanced(by: read), count - read, off_t(offset + read))
          if n < 0 && errno == EINTR { continue }
          guard n > 0 else { throw TakeoutFailure.unreadable }
          read += n
        }
      }
      return data
    }
  }

  struct Document {
    let file: LocalFile
    let offset, packed, size: Int
    let crc: Int?
    let deflated: Bool

    func stream(cancelled: () -> Bool, feed: (Data) throws -> Void) throws {
      var decoder = z_stream()
      if deflated {
        guard inflateInit2_(&decoder, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
          throw TakeoutFailure.unreadable
        }
      }
      defer { if deflated { inflateEnd(&decoder) } }
      var emitted = 0, checksum: uLong = 0, ended = false
      func deliver(_ bytes: Data) throws {
        if cancelled() { throw TakeoutFailure.cancelled }
        emitted += bytes.count
        guard emitted <= size else { throw TakeoutFailure.unreadable }
        if crc != nil {
          checksum = bytes.withUnsafeBytes { crc32(checksum, $0.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count)) }
        }
        try feed(bytes)
      }
      for at in stride(from: 0, to: packed, by: chunkSize) {
        if cancelled() { throw TakeoutFailure.cancelled }
        let count = min(chunkSize, packed - at)
        var data = try file.bytes(offset + at, count)
        if !deflated {
          try deliver(data)
          continue
        }
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
          decoder.next_in = buffer.bindMemory(to: UInt8.self).baseAddress
          decoder.avail_in = uInt(count)
          repeat {
            var output = Data(count: chunkSize)
            let status = output.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) -> Int32 in
              decoder.next_out = out.bindMemory(to: UInt8.self).baseAddress
              decoder.avail_out = uInt(chunkSize)
              return inflate(&decoder, Z_NO_FLUSH)
            }
            if status == Z_BUF_ERROR && decoder.avail_in == 0 { break }
            guard status == Z_OK || status == Z_STREAM_END else { throw TakeoutFailure.unreadable }
            output.count -= Int(decoder.avail_out)
            if !output.isEmpty { try deliver(output) }
            if status == Z_STREAM_END {
              guard decoder.avail_in == 0, at + count == packed else { throw TakeoutFailure.unreadable }
              ended = true
              break
            }
          } while decoder.avail_in > 0 || decoder.avail_out == 0
        }
      }
      guard (!deflated || ended), emitted == size, crc == nil || crc == Int(checksum) else {
        throw TakeoutFailure.unreadable
      }
    }
  }

  static func scan<Member>(_ file: LocalFile, cancelled: () -> Bool,
                           classify: (String) -> Member?,
                           add: (Member, Document) throws -> Void) throws {
    let (directory, offset, entries) = try centralDirectory(file)
    var cursor = 0
    for _ in 0..<entries {
      if cancelled() { throw TakeoutFailure.cancelled }
      guard try directory.number(cursor, 4) == 0x02014b50,
            try directory.number(cursor + 34, 2) == 0 else { throw TakeoutFailure.unreadable }
      let nameSize = try directory.number(cursor + 28, 2)
      let extraSize = try directory.number(cursor + 30, 2)
      let at = cursor + 46
      let next = try at + nameSize + extraSize + directory.number(cursor + 32, 2)
      guard next <= directory.count else { throw TakeoutFailure.unreadable }
      defer { cursor = next }
      guard nameSize <= 1024,
            let name = String(data: directory[at..<(at + nameSize)], encoding: .utf8),
            let kind = classify(name) else { continue }
      let flags = try directory.number(cursor + 8, 2)
      let method = try directory.number(cursor + 10, 2)
      let crc = try directory.number(cursor + 16, 4)
      // ZIP64 extra values only appear for sentinel fields, in this order.
      var fields = try [24, 20, 42].map { try directory.number(cursor + $0, 4) }
      if fields.contains(0xffffffff) {
        var pos = at + nameSize
        let end = pos + extraSize
        while pos + 4 <= end {
          let tag = try directory.number(pos, 2)
          let length = try directory.number(pos + 2, 2)
          pos += 4
          guard pos + length <= end else { throw TakeoutFailure.unreadable }
          if tag == 1 {
            let bound = pos + length
            for i in fields.indices where fields[i] == 0xffffffff {
              guard pos + 8 <= bound else { throw TakeoutFailure.unreadable }
              fields[i] = try directory.number(pos, 8)
              pos += 8
            }
            break
          }
          pos += length
        }
        guard !fields.contains(0xffffffff) else { throw TakeoutFailure.unreadable }
      }
      let size = fields[0], packed = fields[1], start = fields[2]
      let header = try file.bytes(start, 30 + nameSize)
      guard flags & ~0x080e == 0, method == 8 || (method == 0 && packed == size),
            try header.number(0, 4) == 0x04034b50, try header.number(6, 2) == flags,
            try header.number(8, 2) == method, try header.number(26, 2) == nameSize,
            header.suffix(nameSize) == directory[at..<(at + nameSize)] else { throw TakeoutFailure.unreadable }
      let body = try start + 30 + nameSize + header.number(28, 2)
      guard body <= offset - packed else { throw TakeoutFailure.unreadable }
      try add(kind, Document(file: file, offset: body, packed: packed, size: size, crc: crc, deflated: method == 8))
    }
    guard cursor == directory.count else { throw TakeoutFailure.unreadable }
  }

  private static func centralDirectory(_ file: LocalFile) throws -> (Data, Int, Int) {
    let length = min(file.size, 22 + 65535)
    let tail = try file.bytes(file.size - length, length)
    guard let end = try stride(from: length - 22, through: 0, by: -1).first(where: { i in
      try tail[i] == 0x50 && tail.number(i, 4) == 0x06054b50 && tail.number(i + 20, 2) == length - i - 22
    }), try tail.number(end + 4, 4) == 0,
       try tail.number(end + 8, 2) == tail.number(end + 10, 2) else { throw TakeoutFailure.unreadable }
    var boundary = file.size - length + end
    var entries = try tail.number(end + 10, 2)
    var size = try tail.number(end + 12, 4)
    var offset = try tail.number(end + 16, 4)
    if boundary >= 20 {
      let locator = try file.bytes(boundary - 20, 20)
      if try locator.number(0, 4) == 0x07064b50 {
        let pos = try locator.number(8, 8)
        let record = try file.bytes(pos, 56)
        guard try locator.number(4, 4) == 0, try locator.number(16, 4) == 1,
              try record.number(0, 4) == 0x06064b50,
              try record.number(4, 8) == boundary - 20 - pos - 12,
              try record.number(16, 8) == 0,
              try record.number(24, 8) == record.number(32, 8) else { throw TakeoutFailure.unreadable }
        boundary = pos
        entries = try record.number(32, 8)
        size = try record.number(40, 8)
        offset = try record.number(48, 8)
      }
    }
    guard entries <= 250_000, size <= directoryLimit else { throw TakeoutFailure.limit }
    guard offset == boundary - size else { throw TakeoutFailure.unreadable }
    return (try file.bytes(offset, size), offset, entries)
  }
}

private extension Data {
  // Bound every offset before arithmetic, including untrusted ZIP64 values.
  func number(_ at: Int, _ width: Int) throws -> Int {
    guard at >= 0, at <= count - width else { throw TakeoutFailure.unreadable }
    var out: UInt64 = 0
    for i in 0..<width { out |= UInt64(self[at + i]) << (8 * i) }
    guard out <= 1 << 40 else { throw TakeoutFailure.limit }
    return Int(out)
  }
}
