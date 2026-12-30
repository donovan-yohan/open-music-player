import Foundation

// One selection, one budget. Never extract an archive or keep a history array.
enum SpotifyInput {
    fileprivate enum Kind {
        case library, standard, extended

        init?(member: String) {
            guard member.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            var parts = member.lowercased().components(separatedBy: "/")
            guard let name = parts.popLast(), parts.isEmpty || (parts.count == 1 &&
                ["spotify account data", "spotify extended streaming history", "mydata"].contains(parts[0])) else { return nil }
            if name == "yourlibrary.json" {
                self = .library
            } else if name.range(of: #"\Astreaminghistory(?:_music_)?[0-9]+\.json\z"#, options: .regularExpression) != nil {
                self = .standard
            } else if name.range(of: #"\A(?:endsong_[0-9]+|streaming_history_audio_(?:[0-9]+|[0-9]{4}(?:-[0-9]{4})?(?:_[0-9]+)?))\.json\z"#, options: .regularExpression) != nil {
                self = .extended
            } else { return nil }
        }
    }

    static func read(_ urls: [URL], now: Date = Date(), cancelled: () -> Bool) throws -> [String: Any] {
        guard !urls.isEmpty else { throw TakeoutFailure.unreadable }
        guard urls.count <= 64 else { throw TakeoutFailure.limit }
        let selection = SpotifySelection(now: now)
        var remaining = 512 * 1024 * 1024
        var packed = remaining + 1024 * 1024
        var documents = 0
        func consume(_ expected: Kind?, _ document: TakeoutInput.Document) throws {
            guard documents < 256, document.size <= remaining, document.packed <= packed else { throw TakeoutFailure.limit }
            remaining -= document.size
            packed -= document.packed
            documents += 1
            let parser = SpotifyDocument(selection: selection, expected: expected)
            try document.stream(cancelled: cancelled) { chunk in
                try autoreleasepool { try parser.feed(chunk) }
            }
            try parser.finish()
        }
        do {
            for url in urls {
                if cancelled() { throw TakeoutFailure.cancelled }
                let file = try TakeoutInput.LocalFile(url)
                switch url.pathExtension.lowercased() {
                case "zip":
                    let previous = documents
                    try TakeoutInput.scan(file, cancelled: cancelled, classify: Kind.init(member:)) { try consume($0, $1) }
                    guard previous != documents else { throw TakeoutFailure.unreadable }
                case "json":
                    try consume(nil, TakeoutInput.Document(file: file, offset: 0, packed: file.size,
                                                            size: file.size, crc: nil, deflated: false))
                default: throw TakeoutFailure.unreadable
                }
            }
            if cancelled() { throw TakeoutFailure.cancelled }
            let result = try selection.draft()
            if cancelled() { throw TakeoutFailure.cancelled }
            return result
        } catch {
            throw error as? TakeoutFailure ?? .unreadable
        }
    }
}

// Frame each entry of the history array and each top-level library array.
// Even ignored fields go through the strict, duplicate-aware JSON decoder.
private final class SpotifyDocument {
    typealias Kind = SpotifyInput.Kind
    private enum State { case start, key, colon, field, nextField, first, item, done }
    private let selection: SpotifySelection
    private let expected: Kind?
    private let initialRows: Int
    private var kind: Kind?
    private var keys = Set<String>()
    private var key = ""
    private var state = State.start
    private var buffer = [UInt8]()
    private var depth = 0
    private var quoted = false, escaped = false
    private var bom = 0
    private var matched = false

    init(selection: SpotifySelection, expected: Kind?) {
        self.selection = selection
        self.expected = expected
        initialRows = selection.rows
    }

    func finish() throws {
        guard state == .done else { throw TakeoutFailure.unreadable }
        // A split export can have an empty part. Only a known archive path
        // identifies an empty document, and it cannot supersede other history.
        if let expected, initialRows == selection.rows {
            if expected == .library && kind == .library && keys.contains("tracks") { return }
            if expected != .library && kind == nil { return }
        }
        guard matched, expected == nil || expected == kind else { throw TakeoutFailure.unreadable }
    }

    func feed(_ bytes: Data) throws {
        for byte in bytes {
            if bom < 3 {
                if byte == [0xef, 0xbb, 0xbf][bom] { bom += 1; continue }
                guard bom == 0 else { throw TakeoutFailure.unreadable }
                bom = 3
            }
            if buffer.isEmpty && jsonWhitespace(byte) { continue }
            switch state {
            case .start:
                if byte == 91 { state = .first; continue }
                guard byte == 123 else { throw TakeoutFailure.unreadable }
                guard !selection.hasLibrary else { throw TakeoutFailure.conflict }
                selection.hasLibrary = true
                kind = .library
                state = .key
            case .key:
                guard byte == 34 else { throw TakeoutFailure.unreadable }
                state = .colon
                try append(byte)
            case .colon:
                if !quoted && byte == 58 {
                    guard keys.count < 128 else { throw TakeoutFailure.limit }
                    guard let name = try decode() as? String, keys.insert(name).inserted else { throw TakeoutFailure.unreadable }
                    key = name
                    state = .field
                } else { try append(byte) }
            case .field:
                if buffer.isEmpty {
                    if byte == 91 { state = .first; continue }
                    guard key != "tracks" else { throw TakeoutFailure.unreadable }
                }
                if !quoted && depth == 0 && (byte == 44 || byte == 125) {
                    _ = try decode()
                    state = byte == 44 ? .key : .done
                } else { try append(byte) }
            case .nextField:
                guard byte == 44 || byte == 125 else { throw TakeoutFailure.unreadable }
                state = byte == 44 ? .key : .done
            case .first, .item:
                if !quoted && depth == 0 && (byte == 44 || byte == 93) {
                    if state == .item || byte == 44 {
                        guard selection.entries < 1_000_000 else { throw TakeoutFailure.limit }
                        selection.entries += 1
                        let entry = try decode()
                        if kind != .library || key == "tracks" { try row(entry) }
                    }
                    state = byte == 44 ? .item : (kind == .library ? .nextField : .done)
                } else {
                    state = .item
                    try append(byte)
                }
            case .done: throw TakeoutFailure.unreadable
            }
        }
    }

    private func append(_ byte: UInt8) throws {
        guard buffer.count < 3 * 16384 else { throw TakeoutFailure.limit }
        buffer.append(byte)
        if escaped { escaped = false; return }
        if byte == 34 { quoted.toggle(); return }
        if quoted { escaped = byte == 92; return }
        if byte == 123 || byte == 91 { depth += 1 }
        if byte == 125 || byte == 93 { depth -= 1 }
        guard depth >= 0 else { throw TakeoutFailure.unreadable }
        guard depth <= 17 else { throw TakeoutFailure.limit }
    }

    private func decode() throws -> Any {
        while let last = buffer.last, jsonWhitespace(last) { buffer.removeLast() }
        guard !buffer.isEmpty else { throw TakeoutFailure.unreadable }
        var parser = HistoryObject(bytes: buffer)
        defer { buffer.removeAll(keepingCapacity: true) }
        return try parser.readValue()
    }

    private static let standard = ["endTime", "artistName", "trackName", "msPlayed"]
    private static let extended = ["ts", "master_metadata_album_artist_name", "master_metadata_track_name", "ms_played", "spotify_track_uri"]
    private static let saved = ["artist", "track", "uri"]

    private func row(_ value: Any) throws {
        selection.rows += 1
        guard let fields = value as? [String: Any] else { return }
        let standard = Self.standard.filter { fields[$0] != nil }.count
        let extended = Self.extended.filter { fields[$0] != nil }.count
        let saved = Self.saved.filter { fields[$0] != nil }.count
        if kind != .library, extended > 0, let account = fields["username"] {
            try selection.checkAccount(account)
        }
        let shape: Kind
        if kind == .library {
            guard saved == Self.saved.count, standard == 0, extended == 0 else { return }
            shape = .library
        } else if extended == Self.extended.count && standard == 0 && saved == 0 {
            shape = .extended
        } else if standard == Self.standard.count && extended == 0 && saved == 0 {
            shape = .standard
        } else { return }
        guard kind == nil || kind == shape, expected == nil || expected == shape else { throw TakeoutFailure.unreadable }
        kind = shape
        // Missing or mistyped timestamps alone cannot identify an export
        // and displace a separately selected standard history.
        if shape == .library || fields[shape == .extended ? "ts" : "endTime"] is String { matched = true }
        try selection.record(fields, shape)
    }
}

private final class SpotifySelection {
    typealias Kind = SpotifyInput.Kind
    typealias Song = TakeoutRecords.Song
    typealias Primitive = HistoryObject.Primitive
    private struct Instant: Hashable {
        let seconds: Int64
        let nanos: Int
    }
    private struct Play: Hashable {
        let song: Int
        let time: Instant
        let extended: Bool
    }
    private final class Candidate {
        let id: Int
        var saved: Song?
        var standard: Song?
        var extended: Song?
        init(id: Int) { self.id = id }

        func credit(_ artist: String, _ title: String, kind: Kind) -> Song {
            let slot: ReferenceWritableKeyPath<Candidate, Song?>
            switch kind {
            case .library: slot = \.saved
            case .standard: slot = \.standard
            case .extended: slot = \.extended
            }
            let previous = self[keyPath: slot]
            if let previous {
                let earlier = artist != previous.artist
                    ? artist.utf16.lexicographicallyPrecedes(previous.artist.utf16)
                    : title.utf16.lexicographicallyPrecedes(previous.title.utf16)
                if !earlier { return previous }
            }
            let song = Song(artist, title, saved: kind == .library)
            song.plays = previous?.plays ?? 0
            song.recent = previous?.recent ?? false
            self[keyPath: slot] = song
            return song
        }
    }
    private var candidates = [String: Candidate]()
    private var plays = Set<Play>()
    private var hasExtended = false
    private var hasStandard = false
    private var extendedEvidence = false
    private var username: String?
    private let now: TimeInterval
    var hasLibrary = false
    var entries = 0
    var rows = 0

    init(now: Date) { self.now = now.timeIntervalSince1970 }

    private static let track = try! NSRegularExpression(pattern: #"\Aspotify:track:[a-zA-Z0-9]{22}\z"#)
    private static let uri = try! NSRegularExpression(pattern: #"(?i)spotify:|(?:^|\s)[a-z][a-z0-9+.-]*:\S"#)
    private static let skipFlags = ["skipped", "isSkipped", "is_skipped"]
    private static let mediaTypes = ["type", "media_type", "mediaType"]
    private static let excludedFlags = ["incognito_mode", "incognitoMode", "private_session", "privateSession", "private", "incognito",
                                        "is_private", "isPrivate", "isPrivateSession", "is_private_session", "private_mode", "privateMode",
                                        "isLocal", "is_local", "isAd", "is_ad", "isEpisode", "isPodcast", "isAudiobook"]
    private static let otherMedia = ["episode_name", "episode_show_name", "spotify_episode_uri", "episodeName", "podcastName",
                                    "audiobook_title", "audiobook_uri", "audiobook_chapter_uri", "audiobook_chapter_title",
                                    "spotify_audiobook_uri", "spotify_video_uri", "spotify_ad_uri", "showName", "episodeUri",
                                    "audiobookTitle", "chapterName", "ad_id", "videoName", "episode", "spotify_audiobook_chapter_uri",
                                    "audiobook_chapter_name"]

    private func credit(_ value: Any?, _ limit: Int) -> String? {
        guard let raw = value as? String, let text = TakeoutRecords.clean(raw, limit),
              Self.uri.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil else { return nil }
        return text
    }

    func checkAccount(_ account: Any) throws {
        if (account as? Primitive)?.token == "null" { return }
        guard let name = account as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TakeoutFailure.unreadable
        }
        guard username == nil || username == name else { throw TakeoutFailure.conflict }
        username = name
    }

    func record(_ fields: [String: Any], _ kind: Kind) throws {
        func token(_ name: String) -> String? { (fields[name] as? Primitive)?.token }
        if kind == .standard { hasStandard = true }
        if kind == .extended {
            hasExtended = true
            // A skipped or private row still identifies a real extended export.
            if !extendedEvidence, let raw = fields["ts"] as? String, timestamp(raw, extended: true) != nil,
               let duration = token("ms_played"), let ms = Int(duration), ms >= 0,
               fields["spotify_track_uri"] is String || token("spotify_track_uri") == "null" {
                extendedEvidence = true
            }
        }
        guard Self.skipFlags.allSatisfy({ fields[$0] == nil || token($0) == "false" || token($0) == "null" }),
              Self.excludedFlags.allSatisfy({ fields[$0] == nil || token($0) == "false" }),
              Self.mediaTypes.allSatisfy({ fields[$0] == nil || fields[$0] as? String == "track" || fields[$0] as? String == "music" }),
              Self.otherMedia.allSatisfy({ fields[$0] == nil || token($0) == "null" }) else { return }
        if kind != .standard {
            guard let uri = fields[kind == .library ? "uri" : "spotify_track_uri"] as? String,
                  Self.track.firstMatch(in: uri, range: NSRange(uri.startIndex..., in: uri)) != nil else { return }
        }
        let artistKey: String, titleKey: String
        switch kind {
        case .library: (artistKey, titleKey) = ("artist", "track")
        case .standard: (artistKey, titleKey) = ("artistName", "trackName")
        case .extended: (artistKey, titleKey) = ("master_metadata_album_artist_name", "master_metadata_track_name")
        }
        var instant: Instant?
        if kind != .library {
            guard let duration = token(kind == .extended ? "ms_played" : "msPlayed"),
                  let ms = Int(duration), ms >= 30_000,
                  let raw = fields[kind == .extended ? "ts" : "endTime"] as? String,
                  let time = timestamp(raw, extended: kind == .extended) else { return }
            instant = time
        }
        guard let artist = credit(fields[artistKey], 160), let title = credit(fields[titleKey], 240) else { return }
        let key = TakeoutRecords.key(artist, title)
        let candidate: Candidate
        if let existing = candidates[key] { candidate = existing }
        else {
            guard candidates.count < 100_000 else { throw TakeoutFailure.limit }
            candidate = Candidate(id: candidates.count)
            candidates[key] = candidate
        }
        let song = candidate.credit(artist, title, kind: kind)
        if let time = instant, plays.insert(Play(song: candidate.id, time: time, extended: kind == .extended)).inserted {
            song.plays += 1
            if Double(time.nanos) >= (now - 90 * 86400 - Double(time.seconds)) * 1e9 { song.recent = true }
        }
    }

    // Use UTC calendar components, not a lenient formatter. Compare fractions
    // separately so sub-millisecond plays stay distinct even at the end of today.
    private static let standardTime = try! NSRegularExpression(pattern: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}\z"#)
    private static let extendedTime = try! NSRegularExpression(pattern: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.([0-9]{1,9}))?(?:Z|\+00:00)\z"#)
    private func timestamp(_ text: String, extended: Bool) -> Instant? {
        let pattern = extended ? Self.extendedTime : Self.standardTime
        guard text.utf8.count <= 40, let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let bytes = Array(text.utf8)
        func digits(_ start: Int, _ count: Int = 2) -> Int32 {
            bytes[start..<(start + count)].reduce(0) { $0 * 10 + Int32($1 - 48) }
        }
        var parts = tm()
        parts.tm_year = digits(0, 4) - 1900
        parts.tm_mon = digits(5) - 1
        parts.tm_mday = digits(8)
        parts.tm_hour = digits(11)
        parts.tm_min = digits(14)
        parts.tm_sec = extended ? digits(17) : 0
        let original = parts
        let seconds = timegm(&parts)
        guard original.tm_year > -1900, parts.tm_year == original.tm_year, parts.tm_mon == original.tm_mon,
              parts.tm_mday == original.tm_mday, parts.tm_hour == original.tm_hour,
              parts.tm_min == original.tm_min, parts.tm_sec == original.tm_sec else { return nil }
        var nanos = 0
        if extended, let range = Range(match.range(at: 1), in: text) {
            nanos = Int((text[range] + "000000000").prefix(9)) ?? 0
        }
        guard Double(nanos) <= (now - Double(seconds)) * 1e9 else { return nil }
        return Instant(seconds: Int64(seconds), nanos: nanos)
    }

    func draft() throws -> [String: Any] {
        guard !hasExtended || !hasStandard || extendedEvidence else { throw TakeoutFailure.unreadable }
        var skipped = rows
        let songs = candidates.values.compactMap { candidate -> Song? in
            let history = hasExtended ? candidate.extended : candidate.standard
            guard let song = candidate.saved ?? history else { return nil }
            song.plays = history?.plays ?? 0
            song.recent = history?.recent ?? false
            skipped -= song.plays + (song.saved ? 1 : 0)
            return song
        }
        return TakeoutRecords.draft(songs, skipped: skipped)
    }
}
