import Cocoa
import FlutterMacOS
import just_audio

extension JustAudioPlugin: SignedQueueLegacyOutput {}

class MainFlutterWindow: NSWindow {
  private var signedQueueTransport: SignedQueueTransport?
  private var signedQueueChannel: FlutterMethodChannel?
  private var queueMP3Channel: FlutterMethodChannel?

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

    let worker = DispatchQueue(label: "soundq.queue.mp3", qos: .userInitiated)
    let mp3Channel = FlutterMethodChannel(
      name: "soundq/queue_mp3_preparation",
      binaryMessenger: flutterViewController.engine.binaryMessenger,
      codec: FlutterStandardMethodCodec.sharedInstance())
    mp3Channel.setMethodCallHandler { call, result in
      guard call.method == "prepare" else { result(FlutterMethodNotImplemented); return }
      worker.async {
        let bytes = QueueMP3Preparation.prepare(call.arguments)
        DispatchQueue.main.async { result(bytes) }
      }
    }
    queueMP3Channel = mp3Channel

    super.awakeFromNib()
  }

  deinit {
    queueMP3Channel?.setMethodCallHandler(nil)
    signedQueueChannel?.setMethodCallHandler(nil)
    signedQueueTransport?.shutdown()
  }
}
