import Foundation

enum TakeoutFailure: Error {
    case unreadable, limit, conflict, cancelled
}

// One reader per selection. The library must precede history so ordinary
// YouTube watches can only contribute to songs already known by video ID.
final class TakeoutRecords {
    final class Song {
        let artist: String
        let title: String
        let saved: Bool
        var plays = 0
        var recent = false
        var weight: Int { min(100, (saved ? 60 : 20) + plays * 4 + (recent ? 4 : 0)) }

        init(_ artist: String, _ title: String, saved: Bool) {
            self.artist = artist
            self.title = title
            self.saved = saved
        }
    }

    private enum Phase: Equatable { case start, reading(TakeoutInput.Kind), libraryDone, historyDone, closed }
    private var phase = Phase.start
    private let html = TakeoutHistoryHTML()
    private var bomIndex = 0
    private let now: Date
    private var songs = [String: Song]()
    private var library = [String: Song]()
    private var rows = 0
    private var skipped = 0

    init(now: Date = Date()) { self.now = now }

    func consume(_ data: Data, kind: TakeoutInput.Kind, final: Bool) throws {
        do {
            guard phase == .start || phase == .reading(kind) ||
                  (phase == .libraryDone && kind != .library) else { throw TakeoutFailure.conflict }
            phase = .reading(kind)
            try autoreleasepool {
                if kind == .html {
                    try html.consume(data, final: final) { record in
                        try countRow()
                        guard let record, try watch(record) else { skipped += 1; return }
                    }
                    if final { phase = .historyDone }
                    return
                }
                for byte in data {
                    if bomIndex < 3 {
                        if byte == [0xef, 0xbb, 0xbf][bomIndex] {
                            bomIndex += 1
                            continue
                        }
                        guard bomIndex == 0 else { throw TakeoutFailure.unreadable }
                        bomIndex = 3
                    }
                    if kind == .json { try historyByte(byte) } else { try csvByte(byte) }
                }
                if final {
                    if kind == .json {
                        guard arrayState == .done else { throw TakeoutFailure.unreadable }
                        phase = .historyDone
                    } else {
                        guard quote != .inside else { throw TakeoutFailure.unreadable }
                        if !fields.isEmpty || !field.isEmpty || quote == .closed { try endRow() }
                        guard columns != nil else { throw TakeoutFailure.unreadable }
                        phase = .libraryDone
                    }
                    bomIndex = 0
                }
            }
        } catch {
            phase = .closed
            throw error as? TakeoutFailure ?? .unreadable
        }
    }

    func finish() throws -> [String: Any] {
        guard phase == .libraryDone || phase == .historyDone else { throw TakeoutFailure.unreadable }
        phase = .closed
        return Self.draft(Array(songs.values), skipped: skipped)
    }

    static func draft(_ songs: [Song], skipped: Int) -> [String: Any] {
        let ranked = songs.sorted {
            if $0.weight != $1.weight { return $0.weight > $1.weight }
            if $0.artist != $1.artist { return $0.artist.utf16.lexicographicallyPrecedes($1.artist.utf16) }
            return $0.title.utf16.lexicographicallyPrecedes($1.title.utf16)
        }
        let review: [[String: Any]] = ranked.prefix(2048).map {
            ["artist": $0.artist, "title": $0.title, "weight": $0.weight]
        }
        return ["songs": review, "skipped": skipped, "omitted": ranked.count - review.count]
    }

    private func countRow() throws {
        guard rows < 1_000_000 else { throw TakeoutFailure.limit }
        rows += 1
    }

    // Keep dotted and colon names (will.i.am, NieR:Automata) and the joiners used in Persian and emoji.
    private static let unsafe = try! NSRegularExpression(
        pattern: #"(?![\u200C\u200D])[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}�]|//|www\.|https?:|\b[\w-]+\.(?:com|net|org)\b|\bspotify:[a-z]+:\S"#,
        options: .caseInsensitive)
    private static let missing: Set<String> = [
        "unknown", "unknown artist", "unknown title", "unknown song", "unknown track", "n/a", "null",
        "deleted video", "private video", "ad", "an ad", "advertisement", "an advertisement", "ads",
        "a video", "unavailable video", "various artists"
    ]

    static func clean(_ raw: String, _ limit: Int) -> String? {
        let length = raw.utf16.count
        guard length <= 1024, Self.unsafe.firstMatch(in: raw, range: NSRange(location: 0, length: length)) == nil else { return nil }
        let text = raw.precomposedStringWithCanonicalMapping.components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard !text.isEmpty, text.utf8.count <= limit,
              !Self.missing.contains(text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "<>[]() "))) else { return nil }
        return text
    }

    static func key(_ artist: String, _ title: String) -> String {
        // Go uses simple scalar lowercase (İ -> i; Σ never becomes final sigma).
        var key = ""
        for scalar in (artist + "\0" + title).unicodeScalars {
            key.unicodeScalars.append(scalar.properties.lowercaseMapping.unicodeScalars.first ?? scalar)
        }
        return key
    }

    private func song(_ artist: String, _ title: String, saved: Bool) throws -> Song {
        let key = Self.key(artist, title)
        if let existing = songs[key] { return existing }
        guard songs.count < 100_000 else { throw TakeoutFailure.limit }
        let result = Song(artist, title, saved: saved)
        songs[key] = result
        return result
    }

    private struct Columns {
        let count: Int
        let id: Int
        let title: Int
        let artists: [Int]

        init(_ fields: [String]) throws {
            let names = fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard Set(names).count == names.count, let id = names.firstIndex(of: "video id"),
                  let title = names.firstIndex(of: "song title"), names.contains("album title") else { throw TakeoutFailure.unreadable }
            count = names.count
            self.id = id
            self.title = title
            let numbered = names.filter { $0.hasPrefix("artist name ") }.count
            if let single = names.firstIndex(of: "artist name") {
                guard numbered == 0 else { throw TakeoutFailure.unreadable }
                artists = [single]
            } else {
                guard numbered > 0 else { throw TakeoutFailure.unreadable }
                artists = try (1...numbered).map {
                    guard let index = names.firstIndex(of: "artist name \($0)") else { throw TakeoutFailure.unreadable }
                    return index
                }
            }
        }
    }

    private enum Quote { case plain, inside, closed }
    private var quote = Quote.plain
    private var afterCR = false
    private var field = [UInt8]()
    private var fields = [String]()
    private var rowLength = 0
    private var columns: Columns?

    private func csvByte(_ byte: UInt8) throws {
        if afterCR {
            afterCR = false
            if byte == 10 { return }
        }
        if byte == 34 {
            switch quote {
            case .plain:
                guard field.isEmpty else { throw TakeoutFailure.unreadable }
                quote = .inside
                return
            case .inside: quote = .closed; return
            case .closed: quote = .inside // doubled quote
            }
        } else if quote != .inside {
            if byte == 44 { try endField(); return }
            if byte == 10 || byte == 13 {
                afterCR = byte == 13
                try endRow()
                return
            }
            guard quote != .closed else { throw TakeoutFailure.unreadable }
        }
        guard field.count < 4096 * 3 else { throw TakeoutFailure.limit }
        field.append(byte)
    }

    private func endField() throws {
        guard let value = String(bytes: field, encoding: .utf8) else { throw TakeoutFailure.unreadable }
        rowLength += value.utf16.count
        guard value.utf16.count <= 4096, rowLength <= 16384, fields.count < 64 else { throw TakeoutFailure.limit }
        fields.append(value)
        field.removeAll(keepingCapacity: true)
        quote = .plain
    }

    private func endRow() throws {
        try endField()
        defer { fields.removeAll(keepingCapacity: true); rowLength = 0 }
        guard let layout = columns else { columns = try Columns(fields); return }
        try countRow()
        guard fields.count == layout.count else { skipped += 1; return }
        let id = fields[layout.id].trimmingCharacters(in: .whitespacesAndNewlines)
        var names = [String]()
        for index in layout.artists {
            let raw = fields[index]
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            guard let name = Self.clean(raw, 160) else { skipped += 1; return }
            names.append(name)
        }
        guard id.range(of: #"\A[A-Za-z0-9_-]{1,64}\z"#, options: .regularExpression) != nil,
              let artist = Self.clean(names.joined(separator: " & "), 160), let title = Self.clean(fields[layout.title], 240) else {
            skipped += 1
            return
        }
        let track = try song(artist, title, saved: true)
        if let previous = library[id], previous !== track { throw TakeoutFailure.unreadable }
        library[id] = track
    }

    private enum ArrayState { case start, first, required, object, separator, done }
    private var arrayState = ArrayState.start
    private var object = [UInt8]()
    private var depth = 0
    private var inString = false
    private var escaped = false
    private var padding = 0

    private func historyByte(_ byte: UInt8) throws {
        if arrayState != .object {
            if jsonWhitespace(byte) {
                padding += 1
                guard padding <= (arrayState == .start ? 4096 : 16384) else { throw TakeoutFailure.limit }
                return
            }
            padding = 0
            switch (arrayState, byte) {
            case (.start, 91): arrayState = .first; return
            case (.first, 93), (.separator, 93): arrayState = .done; return
            case (.separator, 44): arrayState = .required; return
            case (.first, 123), (.required, 123): arrayState = .object
            default: throw TakeoutFailure.unreadable
            }
        }
        guard object.count < 16384 * 3 else { throw TakeoutFailure.limit }
        object.append(byte)
        if escaped { escaped = false; return }
        if byte == 34 { inString.toggle(); return }
        if inString { escaped = byte == 92; return }
        if byte == 123 || byte == 91 {
            depth += 1
            guard depth <= 17 else { throw TakeoutFailure.limit }
        } else if byte == 125 || byte == 93 {
            depth -= 1
            if depth == 0 {
                try countRow()
                var parser = HistoryObject(bytes: object)
                if try !watch(parser.read()) { skipped += 1 }
                object.removeAll(keepingCapacity: true)
                arrayState = .separator
            }
        }
    }

    private struct Watch: Hashable {
        let id: String
        let second: Int64
        let nanos: Int
    }
    private var watched = Set<Watch>()
    private static let allowedFields: Set<String> = ["header", "title", "titleUrl", "subtitles", "time", "products", "activityControls", "details"]
    private static let sources: Set<String> = ["YouTube", "YouTube Music"]
    private static let controls: Set<String> = ["YouTube watch history", "YouTube History", "YouTube history"]
    private static let watchURL = try! NSRegularExpression(pattern: #"\Ahttps://((?:www\.|m\.|music\.)?youtube\.com)/watch\?v=([A-Za-z0-9_-]{1,64})(?:&[^\s#]+)?\z"#)
    private static let timestamp = try! NSRegularExpression(pattern: #"\A([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]{1,9}))?(Z|[+-](?:(?:0[0-9]|1[0-7]):[0-5][0-9]|18:00))\z"#)
    private let dateParser: DateFormatter = {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.calendar = Calendar(identifier: .gregorian)
        parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        parser.isLenient = false
        return parser
    }()

    private func watch(_ record: [String: Any]) throws -> Bool {
        guard record.keys.allSatisfy(Self.allowedFields.contains),
              let header = (record["header"] ?? "YouTube") as? String, Self.sources.contains(header),
              let products = (record["products"] ?? []) as? [String], products.allSatisfy(Self.sources.contains),
              let controls = (record["activityControls"] ?? []) as? [String], controls.allSatisfy(Self.controls.contains),
              let details = (record["details"] ?? []) as? [Any], details.isEmpty,
              let url = record["titleUrl"] as? String, !url.contains("&v="),
              let match = Self.watchURL.firstMatch(in: url, range: NSRange(location: 0, length: url.utf16.count)) else { return false }
        let id = (url as NSString).substring(with: match.range(at: 2))
        let saved = library[id]
        guard saved != nil || header == "YouTube Music" || products.contains("YouTube Music") || url.hasPrefix("https://music.youtube.com/"),
              let activity = record["title"] as? String, activity.hasPrefix("Watched "),
              let title = Self.clean(String(activity.dropFirst(8)), 240),
              let subtitles = record["subtitles"] as? [[String: Any]], subtitles.count == 1,
              var channel = subtitles[0]["name"] as? String,
              let time = record["time"] as? String, time.utf16.count <= 64,
              let stamp = Self.timestamp.firstMatch(in: time, range: NSRange(location: 0, length: time.utf16.count)) else { return false }
        while channel.last == " " { channel.removeLast() }
        if channel.hasSuffix(" - Topic") { channel.removeLast(8) }
        guard let artist = Self.clean(channel, 160) else { return false }

        // Date alone loses precision for distinct sub-millisecond watches.
        let raw = time as NSString
        let whole = raw.substring(with: stamp.range(at: 1)) + raw.substring(with: stamp.range(at: 3))
        guard let date = dateParser.date(from: whole) else { return false }
        let fraction = stamp.range(at: 2)
        let nanos = fraction.length == 0 ? 0 : Int((raw.substring(with: fraction) + "000000000").prefix(9)) ?? 0
        let second = Int64(date.timeIntervalSince1970.rounded())
        let current = Int64(floor(now.timeIntervalSince1970))
        guard second < current || (second == current && Double(nanos) <= (now.timeIntervalSince1970 - Double(current)) * 1e9) else { return false }
        if watched.insert(Watch(id: id, second: second, nanos: nanos)).inserted {
            let track = try saved ?? song(artist, title, saved: false)
            track.plays += 1
            if current - second <= 90 * 86400 { track.recent = true }
        }
        return true
    }
}

func jsonWhitespace(_ byte: UInt8) -> Bool {
    byte == 32 || byte == 9 || byte == 10 || byte == 13
}

// Foundation dictionary decoders discard duplicate keys. Reject them before
// conflicting activity evidence can disappear, including escaped spellings.
struct HistoryObject {
    struct Primitive { let token: String }
    private static let primitive = try! NSRegularExpression(
        pattern: #"\A(?:true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[Ee][+-]?[0-9]+)?)\z"#)
    let bytes: [UInt8]
    var index = 0
    var nodes = 0

    mutating func read() throws -> [String: Any] {
        guard let result = try readValue() as? [String: Any] else { throw TakeoutFailure.unreadable }
        return result
    }

    mutating func readValue() throws -> Any {
        guard let text = String(bytes: bytes, encoding: .utf8) else { throw TakeoutFailure.unreadable }
        guard text.utf16.count <= 16384 else { throw TakeoutFailure.limit }
        let result = try value(0)
        guard index == bytes.count else { throw TakeoutFailure.unreadable }
        return result
    }

    mutating func take(_ byte: UInt8) -> Bool {
        while index < bytes.count && jsonWhitespace(bytes[index]) { index += 1 }
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }

    mutating func value(_ depth: Int) throws -> Any {
        nodes += 1
        guard nodes <= 512, depth <= 16 else { throw TakeoutFailure.limit }
        if take(123) {
            var fields = [String: Any]()
            if take(125) { return fields }
            repeat {
                let key = try string()
                guard fields[key] == nil, take(58) else { throw TakeoutFailure.unreadable }
                fields[key] = try value(depth + 1)
            } while take(44)
            guard take(125) else { throw TakeoutFailure.unreadable }
            return fields
        }
        if take(91) {
            var items = [Any]()
            if take(93) { return items }
            repeat { items.append(try value(depth + 1)) } while take(44)
            guard take(93) else { throw TakeoutFailure.unreadable }
            return items
        }
        if index < bytes.count && bytes[index] == 34 { return try string() }
        let start = index
        while index < bytes.count && !jsonWhitespace(bytes[index]) && ![44, 93, 125].contains(bytes[index]) {
            guard index - start < 128 else { throw TakeoutFailure.limit }
            index += 1
        }
        let token = String(decoding: bytes[start..<index], as: UTF8.self)
        guard Self.primitive.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)) != nil else { throw TakeoutFailure.unreadable }
        return Primitive(token: token) // Keep integers distinct from quoted numbers and booleans.
    }

    mutating func string() throws -> String {
        guard take(34) else { throw TakeoutFailure.unreadable }
        let start = index
        var escaped = false
        while index < bytes.count && bytes[index] != 34 {
            guard bytes[index] >= 32 else { throw TakeoutFailure.unreadable }
            if bytes[index] == 92 { escaped = true; index += 1 }
            index += 1
        }
        guard index < bytes.count else { throw TakeoutFailure.unreadable }
        let text: String
        if escaped {
            var data = Data([91])
            data.append(contentsOf: bytes[(start - 1)...index])
            data.append(93)
            guard let strings = try JSONSerialization.jsonObject(with: data) as? [String], strings.count == 1 else { throw TakeoutFailure.unreadable }
            text = strings[0]
        } else {
            text = String(decoding: bytes[start..<index], as: UTF8.self)
        }
        guard text.utf16.count <= 4096 else { throw TakeoutFailure.limit }
        index += 1
        return text
    }
}
