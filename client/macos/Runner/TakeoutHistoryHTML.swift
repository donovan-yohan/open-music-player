import Foundation

// Read only the English My Activity export. Never render the page or follow its links.
final class TakeoutHistoryHTML {
    private static let body = Data(#"</head><body><div class="mdl-grid">"#.utf8)
    private static let start = #"<div class="outer-cell mdl-cell mdl-cell--12-col mdl-shadow--2dp"><div class="mdl-grid">"#
    private static let end = Data("</div></div></div>".utf8)
    private static let footer = Data("</div></body></html>".utf8)
    private static let header = try! NSRegularExpression(
        pattern: #"\A\uFEFF?<html><head><title>My Activity History</title>(?:<style(?: type="text/css")?>[^<]*+</style>)?\z"#)
    private var pending = Data()
    private var inBody = false

    func consume(_ data: Data, final: Bool, record: ([String: Any]?) throws -> Void) throws {
        pending.append(data)
        var offset = pending.startIndex
        if !inBody {
            let boundary = pending.range(of: Self.body)
            guard (boundary?.upperBound ?? pending.endIndex) - offset <= 1024 * 1024 else { throw TakeoutFailure.limit }
            guard let boundary else {
                if final { throw TakeoutFailure.unreadable }
                return
            }
            guard let text = String(data: pending[..<boundary.lowerBound], encoding: .utf8),
                  Self.header.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil else {
                throw TakeoutFailure.unreadable
            }
            offset = boundary.upperBound
            inBody = true
        }
        while let end = pending.range(of: Self.end, in: offset..<pending.endIndex) {
            guard pending[offset...].starts(with: Self.start.utf8) else { throw TakeoutFailure.unreadable }
            guard end.upperBound - offset <= 64 * 1024 else { throw TakeoutFailure.limit }
            guard let card = String(data: pending[offset..<end.lowerBound], encoding: .utf8),
                  !card.dropFirst(Self.start.count).contains(Self.start) else {
                throw TakeoutFailure.unreadable
            }
            try record(Self.activity(card))
            offset = end.upperBound
        }
        pending.removeSubrange(..<offset)
        if pending.starts(with: Self.footer) {
            guard pending.dropFirst(Self.footer.count).allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }) else {
                throw TakeoutFailure.unreadable
            }
        } else if final {
            throw TakeoutFailure.unreadable
        }
        guard pending.count <= 64 * 1024 else { throw TakeoutFailure.limit }
    }

    // Match one complete activity, including its product and control. A Details
    // section (for instance an ad), extra links or nested markup disqualify it.
    private static let watched = try! NSRegularExpression(pattern:
        #"\A"# + NSRegularExpression.escapedPattern(for: start) +
        #"<div class="header-cell mdl-cell mdl-cell--12-col"><p class="mdl-typography--title">(YouTube(?: Music)?)<br></p></div>"# +
        #"<div class="content-cell mdl-cell mdl-cell--6-col mdl-typography--body-1">Watched(?:[ \u00A0]|&nbsp;)"# +
        #"<a href="([^"<>&]{1,1024})">([^<]{1,4096})</a><br>"# +
        #"<a href="https://www\.youtube\.com/channel/[A-Za-z0-9_-]{1,64}">([^<]{1,4096})</a><br>([^<]{1,64})<br></div>"# +
        #"<div class="content-cell mdl-cell mdl-cell--6-col mdl-typography--body-1 mdl-typography--text-right"></div>"# +
        #"<div class="content-cell mdl-cell mdl-cell--12-col mdl-typography--caption">"# +
        #"<b>Products:</b><br>&emsp;(YouTube(?: Music)?)<br><b>Why is this here\?</b><br>"# +
        #"&emsp;This activity was saved to your Google Account because the following settings were on:&nbsp;"# +
        #"(YouTube (?:watch history|[Hh]istory))\.&nbsp;You can control these settings &nbsp;"# +
        #"<a href="[^"<>]{1,2048}">[^<]{1,256}</a>\.\z"#)

    private static func activity(_ card: String) -> [String: Any]? {
        let raw = card as NSString
        guard let match = watched.firstMatch(in: card, range: NSRange(location: 0, length: raw.length)) else { return nil }
        func part(_ i: Int) -> String { raw.substring(with: match.range(at: i)) }
        guard let title = decode(part(3)), let artist = decode(part(4)), let time = timestamp(part(5)) else { return nil }
        return ["header": part(1), "titleUrl": part(2), "title": "Watched " + title,
                "subtitles": [["name": artist]], "time": time, "products": [part(6)], "activityControls": [part(7)]]
    }

    private static let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]

    private static func decode(_ text: String) -> String? {
        var decoded = ""
        var rest = text[...]
        while let amp = rest.firstIndex(of: "&") {
            decoded += rest[..<amp]
            rest = rest[amp...].dropFirst()
            guard let semi = rest.prefix(10).firstIndex(of: ";") else { return nil }
            let name = rest[..<semi]
            if let value = entities[String(name)] {
                decoded += value
            } else {
                guard name.hasPrefix("#") else { return nil }
                let hex = name.hasPrefix("#x") || name.hasPrefix("#X")
                let digits = name.dropFirst(hex ? 2 : 1)
                guard !digits.hasPrefix("+"), let number = UInt32(digits, radix: hex ? 16 : 10),
                      let scalar = Unicode.Scalar(number) else { return nil }
                decoded.unicodeScalars.append(scalar)
            }
            rest = rest[semi...].dropFirst()
        }
        return decoded + rest
    }

    private static let clock = try! NSRegularExpression(pattern:
        #"\A([A-Z][a-z]{2}) ([0-9]{1,2}), ([0-9]{4}), ([0-9]{1,2}):([0-9]{2}:[0-9]{2})[ \u00A0\u202F](AM|PM) ([A-Z]{3,4}|GMT[+-][0-9]{2}:[0-9]{2})\z"#)
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    private static let zones = ["UTC": "Z", "GMT": "Z", "EDT": "-04:00", "EST": "-05:00", "CDT": "-05:00",
                                "CST": "-06:00", "MDT": "-06:00", "MST": "-07:00", "PDT": "-07:00",
                                "PST": "-08:00", "AKDT": "-08:00", "AKST": "-09:00", "HST": "-10:00"]

    // Convert the displayed clock to the same explicit-offset format as JSON.
    // The shared watch reader validates calendar dates, recency and duplicates.
    private static func timestamp(_ text: String) -> String? {
        let raw = text as NSString
        guard let match = clock.firstMatch(in: text, range: NSRange(location: 0, length: raw.length)) else { return nil }
        func part(_ i: Int) -> String { raw.substring(with: match.range(at: i)) }
        let zone = part(7)
        guard let month = months.firstIndex(of: part(1)), let day = Int(part(2)),
              let hour = Int(part(4)), (1...12).contains(hour),
              let offset = zones[zone] ?? (zone.hasPrefix("GMT") ? String(zone.dropFirst(3)) : nil) else { return nil }
        let h = hour % 12 + (part(6) == "PM" ? 12 : 0)
        return part(3) + String(format: "-%02d-%02dT%02d:", month + 1, day, h) + part(5) + offset
    }
}
