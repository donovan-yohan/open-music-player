import Foundation

// Invoked by check_takeout.py. No export or user account is needed.
@main struct TakeoutInputChecks {
  static func main() throws {
    let cancelled = CommandLine.arguments[1] == "cancel"
    let urls = CommandLine.arguments.dropFirst(2).map { URL(fileURLWithPath: $0) }
    let records = TakeoutRecords(now: Date(timeIntervalSince1970: 1_800_000_000))
    do {
      var calls = 0
      try TakeoutInput.read(urls, cancelled: { cancelled && calls > 0 }) { data, history, last in
        calls += 1
        try records.consume(data, history: history, final: last)
      }
      let draft = try records.finish()
      try FileHandle.standardOutput.write(contentsOf: JSONSerialization.data(withJSONObject: draft))
    } catch let error as TakeoutFailure {
      print(error)
    }
  }
}
