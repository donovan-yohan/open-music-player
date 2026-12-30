import Foundation

// Run with python3 client/test/macos/check_takeout.py.
@main
struct TakeoutRecordsTests {
    static let header = "\u{feff}Video ID,Song Title,Album Title,Artist Name\r\n"
    static let now = ISO8601DateFormatter().date(from: "2026-12-29T00:00:00Z")!
    static let watch = #"{"header":"YouTube","title":"Watched Silver","titleUrl":"https://www.youtube.com/watch?v=saved","subtitles":[{"name":"Blue - Topic"}],"time":"2026-12-28T00:00:00Z"}"#

    static func read(_ csv: String? = nil, json: String? = nil, step: Int = 1) throws -> NSDictionary {
        let records = TakeoutRecords(now: now)
        for (kind, text) in [(TakeoutInput.Kind.library, csv), (.json, json)] {
            guard let text = text else { continue }
            let bytes = Data(text.utf8)
            for i in stride(from: 0, to: bytes.count, by: step) {
                try records.consume(bytes[i..<min(i + step, bytes.count)], kind: kind, final: false)
            }
            try records.consume(Data(), kind: kind, final: true)
        }
        return try records.finish() as NSDictionary
    }

    static func main() throws {
        let csv = header + "saved,\"A, \"\"Song\"\"\",\"multi\nline\", Cafe\u{301}   Duo \r\nsecond,\"a, \"\"song\"\"\",,café duo"
        let draft = try read(csv)
        precondition(draft == ["songs": [["artist": "Café Duo", "title": "A, \"Song\"", "weight": 60]], "skipped": 0, "omitted": 0])
        let names = try read(header + "id1,ΟΣ,,İpek\nid2,οσ,,ipek\nid3,οσ (live),,ipek")
        precondition(names == ["songs": [["artist": "ipek", "title": "οσ (live)", "weight": 60],
                                         ["artist": "İpek", "title": "ΟΣ", "weight": 60]], "skipped": 0, "omitted": 0])
        let numbered = "Video ID,Song Title,Album Title,Artist Name 2,Artist Name 1,Artist Name 3\r\n" +
            "saved,Sea,,Foam,Blue,\r\nother,Unsafe,,Red,private.example.com,\r\nmissing,fields\n"
        let other = watch.replacingOccurrences(of: "saved", with: "foreign")
        let music = other.replacingOccurrences(of: "www.youtube", with: "music.youtube")
        let escaped = music.replacingOccurrences(of: "Silver", with: #"Sea } \"[\" \uD83C\uDF0A"#)
        let same = watch.replacingOccurrences(of: "00:00:00Z", with: "01:00:00.000+01:00")
        let later = watch.replacingOccurrences(of: "00:00:00Z", with: "00:00:00.000000001Z")
        let history = "\u{feff} \n[\(watch),\(same),\(later),\(other),\(escaped)]\n"
        for step in [1, 7, 65_536] {
            let mixed = try read(numbered, json: history, step: step)
            precondition(mixed == ["songs": [["artist": "Blue & Foam", "title": "Sea", "weight": 72],
                                             ["artist": "Blue", "title": "Sea } \"[\" 🌊", "weight": 28]], "skipped": 3, "omitted": 0])
        }
        let old = watch.replacingOccurrences(of: "YouTube", with: "YouTube Music").replacingOccurrences(of: "2026", with: "2020")
        let product = watch.replacingOccurrences(of: "Silver", with: "Dawn").dropLast() + #", "products":["YouTube Music"],"details":[],"activityControls":["YouTube History"]}"#
        let only = try read(json: "[\(product),\(old),\(old)]")
        precondition(only == ["songs": [["artist": "Blue", "title": "Dawn", "weight": 28],
                                       ["artist": "Blue", "title": "Silver", "weight": 24]], "skipped": 0, "omitted": 0])
        let noise = [watch, music.replacingOccurrences(of: "Watched", with: "Searched for"),
                     music.replacingOccurrences(of: "foreign", with: "x&v=y"),
                     music.replacingOccurrences(of: "youtube.com", with: "youtube.com.invalid"),
                     music.replacingOccurrences(of: "Blue", with: "Unknown Artist"),
                     music.replacingOccurrences(of: "2026-12-28", with: "2026-02-30"),
                     music.replacingOccurrences(of: "2026-12-28", with: "2027-01-01"),
                     String(music.dropLast()) + #", "details":[{"name":"From Google Ads"}]}"#,
                     String(music.dropLast()) + #", "products":["Ads"]}"#,
                     String(music.dropLast()) + #", "secret":true}"#] +
            ["[Deleted video]", "an ad", "https://private.invalid", #"A\u0000B"#, "www.private.invalid", "�"].map {
                music.replacingOccurrences(of: "Silver", with: $0)
            }
        let rejected = try read(json: "[" + noise.joined(separator: ",") + "]")
        precondition(rejected == ["songs": [], "skipped": noise.count, "omitted": 0])
        try damaged()
        try bounds()
        print("TakeoutRecords checks passed")
    }

    static func reject(_ expected: TakeoutFailure, _ action: () throws -> Void) {
        do { try action(); fatalError("unexpected acceptance") }
        catch { precondition(error as? TakeoutFailure == expected) }
    }

    static func damaged() throws {
        for text in ["", "{}", "[", "[{},]", "[{}{}]", "[{}]trailing", "[1]", #"[{"x":invalid}]"#,
                     #"[{"title":1,"\u0074itle":2}]"#, #"[{"subtitles":[{"name":1,"name":2}]}]"#,
                     #"[{"x":"\q"}]"#] {
            reject(.unreadable) { _ = try read(json: text) }
        }
        for text in ["", "not takeout", header + "id,\"unfinished", header + "id,\"bad\"tail,,A",
                     header + "a,A,,B\na,C,,D", header.replacingOccurrences(of: "Artist Name", with: "Artist Name 2"),
                     header.replacingOccurrences(of: "Artist Name", with: "Artist Name,Artist Name 1")] {
            reject(.unreadable) { _ = try read(text) }
        }
        let records = TakeoutRecords()
        reject(.unreadable) { try records.consume(Data(header.utf8) + Data([0xff]), kind: .library, final: true) }
        reject(.unreadable) { _ = try records.finish() }
        let duplicate = TakeoutRecords()
        try duplicate.consume(Data(header.utf8), kind: .library, final: true)
        reject(.conflict) { try duplicate.consume(Data(header.utf8), kind: .library, final: true) }
        let mixed = TakeoutRecords()
        try mixed.consume(Data("[".utf8), kind: .json, final: false)
        reject(.conflict) { try mixed.consume(Data(), kind: .html, final: true) }
        reject(.unreadable) { _ = try mixed.finish() }
    }

    static func bounds() throws {
        let long = String(repeating: "a", count: 4097)
        reject(.limit) { _ = try read(header + long) }
        reject(.limit) { _ = try read(header + String(repeating: ",", count: 64)) }
        reject(.limit) { _ = try read(json: "[{\"x\":\"\(long)\"}]") }
        reject(.limit) { _ = try read(json: "[{\"x\":" + String(repeating: "[", count: 17)) }
        reject(.limit) { _ = try read(json: "[{\"x\":[" + String(repeating: "1,", count: 512) + "0]}]") }
        let rows = Data(repeating: 10, count: 50_000)
        let reader = TakeoutRecords()
        try reader.consume(Data(header.utf8), kind: .library, final: false)
        for _ in 0..<20 { try reader.consume(rows, kind: .library, final: false) }
        try reader.consume(Data(), kind: .library, final: true)
        reject(.limit) { try reader.consume(Data("[{}]".utf8), kind: .json, final: true) }

        let many = header + (0..<2050).map { "id\($0),T\($0),,A" }.joined(separator: "\n")
        let plays = (10...25).map { watch.replacingOccurrences(of: "saved", with: "id999").replacingOccurrences(of: "00Z", with: "\($0)Z") }
        let ranked = try read(many, json: "[" + plays.joined(separator: ",") + "]", step: 65_536)
        let songs = ranked["songs"] as! [NSDictionary]
        precondition(songs.count == 2048 && ranked["omitted"] as? Int == 2)
        precondition(songs.first == ["artist": "A", "title": "T999", "weight": 100])

        let unsaved = watch.replacingOccurrences(of: "YouTube", with: "YouTube Music")
            .replacingOccurrences(of: "2026", with: "2020")
        let repeatOnly = (10...20).map { unsaved.replacingOccurrences(of: "00Z", with: "\($0)Z") }
        let repeats = try read(many, json: "[" + repeatOnly.joined(separator: ",") + "]", step: 65_536)
        let reviewed = repeats["songs"] as! [NSDictionary]
        precondition(reviewed.first == ["artist": "Blue", "title": "Silver", "weight": 64])
        precondition(reviewed.count == 2048 && repeats["omitted"] as? Int == 3)

        let catalog = TakeoutRecords()
        try catalog.consume(Data(header.utf8), kind: .library, final: false)
        for base in stride(from: 0, to: 100_000, by: 1000) {
            let chunk = (base..<(base + 1000)).map { "id\($0),Tune \($0),,Group\n" }.joined()
            try catalog.consume(Data(chunk.utf8), kind: .library, final: false)
        }
        try catalog.consume(Data("again,Tune 0,,Group\n".utf8), kind: .library, final: false)
        reject(.limit) { try catalog.consume(Data("new,Extra,,Group".utf8), kind: .library, final: true) }

        let stream = TakeoutRecords(now: now)
        let noise = watch.replacingOccurrences(of: "Silver", with: String(repeating: "x", count: 1800))
        let batch = Data(String(repeating: noise + ",", count: 30).utf8)
        try stream.consume(Data("[".utf8), kind: .json, final: false)
        for _ in 0..<600 { try stream.consume(batch, kind: .json, final: false) }
        let tail = watch.replacingOccurrences(of: "YouTube", with: "YouTube Music") + "]"
        try stream.consume(Data(tail.utf8), kind: .json, final: true)
        let result = try stream.finish() as NSDictionary
        precondition(result == ["songs": [["artist": "Blue", "title": "Silver", "weight": 28]], "skipped": 18000, "omitted": 0])
    }
}
