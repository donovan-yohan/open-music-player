import Foundation

@main
struct QueueMP3PrepareProbe {
  static func main() throws {
    let args = try JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile())
    if CommandLine.arguments.dropFirst().elementsEqual(["--timing-source"]) {
      guard let source = QueueMP3Preparation.prepareWithTimingSource(args) else { exit(2) }
      let json = try JSONSerialization.data(withJSONObject: source, options: .sortedKeys)
      FileHandle.standardOutput.write(json)
      return
    }
    guard let bytes = QueueMP3Preparation.prepare(args) else { exit(2) }
    print(bytes)
  }
}
