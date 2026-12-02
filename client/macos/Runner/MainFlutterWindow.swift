import Cocoa
import FlutterMacOS
import just_audio

extension JustAudioPlugin: SignedQueueLegacyOutput {}

class MainFlutterWindow: NSWindow {
  private var signedQueueTransport: SignedQueueTransport?
  private var signedQueueChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let legacyOutput = flutterViewController.valuePublished(byPlugin: "JustAudioPlugin") as? JustAudioPlugin
    let signedQueue = SignedQueueTransport(control: FLX4TransportControl(), legacyOutput: legacyOutput)
    let queueChannel = FlutterMethodChannel(
      name: SignedQueueTransport.channel,
      binaryMessenger: flutterViewController.engine.binaryMessenger,
      codec: FlutterStandardMethodCodec.sharedInstance())
    queueChannel.setMethodCallHandler { [weak signedQueue] call, result in
      guard let signedQueue else {
        result(FlutterError(code: "unavailable", message: nil, details: nil)); return
      }
      if !signedQueue.handle(call.method, call.arguments, reply: { outcome in
        switch outcome {
        case .success(let value): result(value)
        case .failure(let error):
          result(FlutterError(code: error.code, message: nil, details: error.details))
        }
      }) { result(FlutterMethodNotImplemented) }
    }
    signedQueueTransport = signedQueue
    signedQueueChannel = queueChannel

    super.awakeFromNib()
  }

  deinit {
    signedQueueChannel?.setMethodCallHandler(nil)
    signedQueueTransport?.shutdown()
  }
}
