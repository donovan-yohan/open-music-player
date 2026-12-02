import Cocoa
import FlutterMacOS
import just_audio

extension JustAudioPlugin: SignedQueueLegacyOutput {}

class MainFlutterWindow: NSWindow {
  private var signedQueueTransport: SignedQueueTransport?
  private var signedQueueChannel: FlutterMethodChannel?
  private var flx4Input: FLX4MIDIInput?
  private var flx4Observers: [NSObjectProtocol] = []

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let legacyOutput = flutterViewController.valuePublished(byPlugin: "JustAudioPlugin") as? JustAudioPlugin
    let control = FLX4TransportControl()
    let signedQueue = SignedQueueTransport(control: control, legacyOutput: legacyOutput)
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
    registerFLX4Input(control)
  }

  private func registerFLX4Input(_ control: FLX4TransportControl) {
    let input = FLX4MIDIInput(control: control)
    flx4Input = input
    let app = NSApplication.shared
    let center = NotificationCenter.default
    for (name, object) in [(NSApplication.didBecomeActiveNotification, app as AnyObject),
                           (NSWindow.didBecomeKeyNotification, self as AnyObject)] {
      flx4Observers.append(center.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
        guard let self, self.isKeyWindow, NSApplication.shared.isActive else { return }
        self.flx4Input?.start(foreground: true)
      })
    }
    for (name, object) in [(NSApplication.willResignActiveNotification, app as AnyObject),
                           (NSWindow.didResignKeyNotification, self as AnyObject)] {
      flx4Observers.append(center.addObserver(forName: name, object: object, queue: nil) { [weak input] _ in
        input?.setForeground(false)
      })
    }
    flx4Observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: self, queue: nil) {
      [weak self] _ in self?.retireFLX4Input()
    })
    input.start(foreground: app.isActive && isKeyWindow)
  }

  private func retireFLX4Input() {
    for observer in flx4Observers { NotificationCenter.default.removeObserver(observer) }
    flx4Observers.removeAll()
    flx4Input?.stop()
  }

  deinit {
    retireFLX4Input()
    signedQueueChannel?.setMethodCallHandler(nil)
    signedQueueTransport?.shutdown()
  }
}
