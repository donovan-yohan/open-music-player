import Foundation

// Invoked by check_takeout.py. No export or user account is needed.
@main struct TakeoutInputChecks {
  static func main() throws {
    let cancelled = CommandLine.arguments[1] == "cancel"
    let urls = CommandLine.arguments.dropFirst(2).map { URL(fileURLWithPath: $0) }
    let records = TakeoutRecords(now: Date(timeIntervalSince1970: 1_800_000_000))
    do {
      var calls = 0
      if CommandLine.arguments[1].hasPrefix("spotify") {
        let draft = try SpotifyInput.read(urls, now: ISO8601DateFormatter().date(from: "2026-12-15T12:00:00Z")!) {
          calls += 1
          return CommandLine.arguments[1] == "spotify-cancel" && calls > 8
        }
        try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: draft))
        return
      }
      try TakeoutInput.read(urls, cancelled: { cancelled && calls > 0 }) { data, kind, last in
        calls += 1
        try records.consume(data, kind: kind, final: last)
      }
      let draft = try records.finish()
      try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: draft))
    } catch let error as TakeoutFailure {
      print(error)
    }
  }
}
