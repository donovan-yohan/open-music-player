import Cocoa
import FlutterMacOS
import UniformTypeIdentifiers

/// Only candidate songs and counts leave native code. Neither file paths nor
/// raw history are arguments to the Flutter side of this channel.
final class TakeoutPicker {
  private let channel: FlutterMethodChannel
  private let worker = DispatchQueue(label: "soundq.takeout", qos: .userInitiated)
  private var pending: (id: Int, progress: Progress)?
  private weak var panel: NSOpenPanel?

  init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "soundq/takeout", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self, weak window] call, reply in
      guard let self, let window, let id = call.arguments as? Int else {
        reply(FlutterError(code: "unavailable", message: nil, details: nil))
        return
      }
      switch call.method {
      case "choose", "chooseSpotify":
        self.choose(id: id, spotify: call.method == "chooseSpotify", window: window, reply: reply)
      case "cancel":
        if self.pending?.id == id {
          self.pending?.progress.cancel()
          self.panel?.cancel(nil)
        }
        reply(nil)
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }

  deinit {
    pending?.progress.cancel()
    channel.setMethodCallHandler(nil)
  }

  private func choose(id: Int, spotify: Bool, window: NSWindow, reply: @escaping FlutterResult) {
    guard pending == nil else {
      reply(FlutterError(code: "busy", message: nil, details: nil))
      return
    }
    let progress = Progress(totalUnitCount: -1)
    pending = (id, progress)
    let picker = NSOpenPanel()
    panel = picker
    picker.message = spotify
      ? "Choose Spotify ZIP files or select your listening history and saved tracks as JSON."
      : "Choose ZIP files from one Google Takeout export, or select your music library (CSV) and watch history (HTML or JSON)."
    picker.prompt = "Review"
    picker.allowsMultipleSelection = true
    picker.canChooseDirectories = false
    if #available(macOS 11, *) {
      picker.allowedContentTypes = spotify ? [.zip, .json] : [.zip, .commaSeparatedText, .json, .html]
    } else {
      picker.allowedFileTypes = spotify ? ["zip", "json"] : ["zip", "csv", "json", "html"]
    }
    picker.beginSheetModal(for: window) { [weak self] response in
      self?.panel = nil
      guard let self, response == .OK, !progress.isCancelled else {
        self?.pending = nil
        reply(nil)
        return
      }
      let files = picker.urls
      self.worker.async { [weak self] in
        let draft: Any
        do {
          let granted = files.filter { $0.startAccessingSecurityScopedResource() }
          defer { granted.forEach { $0.stopAccessingSecurityScopedResource() } }
          if spotify {
            draft = try SpotifyInput.read(files, cancelled: { progress.isCancelled })
          } else {
            let records = TakeoutRecords()
            try TakeoutInput.read(files, cancelled: { progress.isCancelled }, consume: records.consume)
            draft = try records.finish()
          }
        } catch {
          let code: String
          switch error {
          case TakeoutFailure.conflict: code = "conflict"
          case TakeoutFailure.limit: code = "limit"
          default: code = "unreadable"
          }
          draft = FlutterError(code: code, message: nil, details: nil)
        }
        DispatchQueue.main.async { [weak self] in
          self?.pending = nil
          reply(progress.isCancelled ? nil : draft)
        }
      }
    }
  }
}
