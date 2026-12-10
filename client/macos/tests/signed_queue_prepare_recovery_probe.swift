// Standalone, no app or HAL. From client/macos:
// swiftc -D SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS -I ../native/mix_renderer/include \
//   -import-objc-header Runner/FLX4TransportABI.h Runner/FLX4TransportControl.swift \
//   Runner/SignedQueueTransport.swift tests/signed_queue_prepare_recovery_probe.swift -o <scratch>/prepare-recovery
// Run: prepare-recovery <fake-only dylib> <private PCM WAV>.
import Darwin
import Foundation

private typealias Wire = [String: Any]
private typealias Receipt = Result<Wire, SignedQueueError>
private var native: SignedQueueNativeAPI!
private let mutex = NSLock()
private var faultNextClose = false
private var closed = 0

private func lock<T>(_ body: () -> T) -> T {
  mutex.lock(); defer { mutex.unlock() }
  return body()
}

private func require(_ condition: Bool, _ message: String) {
  if !condition {
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(1)
  }
}

private func wait(_ message: String, _ ready: () -> Bool) {
  let deadline = DispatchTime.now() + .seconds(4)
  while !ready() {
    require(DispatchTime.now() < deadline, message)
    RunLoop.main.run(until: Date().addingTimeInterval(0.002))
  }
}

private func error(_ reply: Receipt) -> SignedQueueError? {
  if case .failure(let error) = reply { return error }
  return nil
}

private func closeWitness(_ host: UnsafeMutablePointer<OpaquePointer?>, _ owner: UInt64) -> sq_transport_result {
  let fail = lock { let fail = faultNextClose; faultNextClose = false; return fail }
  if fail { return sq_transport_result(SQ_TRANSPORT_BAD_STATE) }
  let result = native.close(host, owner)
  if result == SQ_TRANSPORT_OK && host.pointee == nil { lock { closed += 1 } }
  return result
}

@main private enum SignedQueuePrepareRecoveryProbe {
  static func main() throws {
    let args = CommandLine.arguments
    require(args.count == 3, "fake dylib and private WAV required")
    native = try SignedQueueNativeAPI.load(URL(fileURLWithPath: args[1]))
    func hook<T>(_ name: String, _: T.Type) -> T {
      guard let symbol = dlsym(native.image.handle, name) else {
        require(false, "missing fake-only hook \(name)"); exit(1)
      }
      var info = Dl_info()
      require(dladdr(symbol, &info) == 1 &&
        URL(fileURLWithPath: String(cString: info.dli_fname)).resolvingSymlinksInPath() ==
        URL(fileURLWithPath: args[1]).resolvingSymlinksInPath(), "hook belongs to fixture image")
      return unsafeBitCast(symbol, to: T.self)
    }
    let calls = hook("sq_ffi_test_calls", (@convention(c) (UInt32) -> UInt32).self)
    let render = hook("sq_ffi_test_callback", (@convention(c) (UInt32) -> Int32).self)
    let api = SignedQueueNativeAPI(image: native.image, create: native.create,
      attach: native.attach, poll: native.poll, detach: native.detach,
      openPaused: native.openPaused, startOutput: native.startOutput,
      control: native.control, snapshot: native.snapshot, close: { closeWitness($0, $1) },
      terminalClose: native.terminalClose, twoSlot: native.twoSlot, mixer: native.mixer,
      headphoneRoute: native.headphoneRoute, manualLoop: native.manualLoop, loopRangeSubmit: native.loopRangeSubmit, hotCue: native.hotCue,
      replacement: native.replacement, vacantReplacement: native.vacantReplacement,
      masterReader: native.masterReader)
    var loads = 0 // Runner invokes this only on its serial owner lane.
    let runner = SignedQueueTransport.forNoHALTests(control: FLX4TransportControl(), load: {
      lock { loads += 1 }
      return api
    }, discoverHeadphones: { fatalError("no device inventory") })
    func dispatch(_ method: String, _ args: Wire, pump: Bool = false) -> Receipt {
      var reply: Receipt?
      require(runner.handle(method, args) {
        require(Thread.isMainThread && reply == nil, "one Main receipt for \(method)")
        reply = $0
      }, "Runner did not register \(method)")
      wait("receipt for \(method)") {
        if pump && reply == nil && calls(1) == 1 { require(render(64) == 0, "fake callback") }
        return reply != nil
      }
      return reply!
    }
    func key(_ id: String) -> Wire { ["prepareRequestId": id, "sourceId": 19, "generation": 5] }
    func stage(_ key: Wire, path: String? = nil) -> Wire {
      key.merging(["path": path ?? args[2], "localFileAuthorized": true, "baseRate": 1.0]) { a, _ in a }
    }
    func recovery(_ key: Wire, _ status: String) throws {
      let receipt = try dispatch("recoverPrepare", key).get()
      require(receipt["status"] as? String == status, "exact recovery disposition \(status)")
      require(receipt["token"] == nil, "recovery never exports activation authority")
      if status != "unknown" {
        require(key.allSatisfy { (receipt[$0.key] as? NSObject) == ($0.value as? NSObject) },
                "terminal receipt carries exact immutable key")
      }
    }
    let a = key("9C55B61C-3A84-4902-99FD-4EAA0A0A0001")
    let b = key("9C55B61C-3A84-4902-99FD-4EAA0A0A0002")
    let c = key("9C55B61C-3A84-4902-99FD-4EAA0A0A0003")

    // The bridge deliberately withholds the accepted producer reply. A separate
    // witness sees the warm extent, but the recovering caller has only its key.
    var bridgeWithheld: Wire?
    require(runner.handle("prepare", stage(a)) {
      require(Thread.isMainThread && bridgeWithheld == nil, "one accepted Prepare reply")
      bridgeWithheld = try? $0.get()
    }, "prepare registered")
    wait("native accepted Prepare before lost bridge reply") { bridgeWithheld != nil }
    require(bridgeWithheld?["sourceFrames"] as? Int64 == 4096 && calls(0) == 0 && calls(1) == 0,
      "accepted decoder, no fake open/start")
    try recovery(b, "unknown")
    try recovery(a.merging(["generation": 6]) { _, b in b }, "unknown")
    require(lock { closed == 0 && loads == 1 }, "unmatched probes do not drain or stage")

    let refused = error(dispatch("prepare", stage(c)))
    require(refused?.code == "occupied", "occupied Prepare was affirmatively rejected")
    try recovery(c, "not_admitted")
    require(lock { closed == 0 && loads == 1 }, "non-admission did not touch incumbent")
    print("PASS exact-prepare-non-admission")

    lock { faultNextClose = true }
    let failed = error(dispatch("recoverPrepare", a))
    require(failed?.code == "close_failed" && lock { closed == 0 }, "failed drain is not a receipt")
    try recovery(a, "drained")
    try recovery(a, "drained") // Lost recovery reply: replay, not another drain.
    require(lock { closed == 1 && loads == 1 } && calls(0) == 0 && calls(1) == 0,
      "one real worker/handle drain, no restage or output")
    print("PASS lost-accepted-prepare-one-drain")

    let second = try dispatch("prepare", stage(b)).get()
    require(second["token"] as? String != bridgeWithheld?["token"] as? String, "new lease token")
    // Replay A with B installed, even if A and B reused the same source/generation.
    try recovery(a, "drained")
    require(lock { closed == 1 && loads == 2 }, "old ACK did not drain B")
    let token = second["token"] as! String
    let activation = try dispatch("activate", ["token": token, "sourceFrame": 0], pump: true).get()
    require(activation["token"] as? String == token && calls(0) == 1 && calls(1) == 1,
      "B can still explicitly activate on the fake only")
    try recovery(b, "unknown")
    require(lock { closed == 1 }, "recovery cannot steal an activated lease, even with its key")
    let closedB = try dispatch("close", ["token": token]).get()
    require(closedB["token"] as? String == token && closedB["drained"] as? Bool == true,
      "normal token close still works")
    try recovery(a, "unknown") // B replaced the bounded drain receipt.
    print("PASS newer-and-active-lease-not-stolen")

    let rejectedPath = key("9C55B61C-3A84-4902-99FD-4EAA0A0A0004")
    require(error(dispatch("prepare", stage(rejectedPath, path: args[2] + ".missing")))?.code == "file_unavailable",
      "real stage rejection")
    try recovery(rejectedPath, "drained") // Native's existing automatic failure cleanup.
    print("PASS failed-prepare-existing-drain-replay")

    let legacy = try dispatch("prepare", stage(a).filter { $0.key != "prepareRequestId" }).get()
    require(legacy["prepareRequestId"] == nil, "old Dart Prepare receives legacy envelope")
    let legacyClose = try dispatch("close", ["token": legacy["token"]!]).get()
    require(legacyClose["drained"] as? Bool == true, "old Dart token Close still drains")
    print("PASS legacy-unkeyed-prepare-token-close")
  }
}
