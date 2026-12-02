import Foundation

@main
struct QueueMP3PrepareProbe {
  static func main() throws {
    let args = try JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile())
    guard let bytes = QueueMP3Preparation.prepare(args) else { exit(2) }
    print(bytes)
  }
}
