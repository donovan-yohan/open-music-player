// Exercise the real Runner dispatcher, FLX4 claim, and registered just_audio
// plugin using a held native seek and the pinned output-free C transport image.
import CoreMIDI
import Darwin
import Foundation

private typealias Wire = [String: Any]

private func check(_ value: @autoclosure () -> Bool, _ reason: String, line: Int = #line) {
  guard value() else { FileHandle.standardError.write(Data("FAIL \(line): \(reason)\n".utf8)); exit(1) }
}

#if !SQR_PREDECESSOR
// MainFlutterWindow uses the same two JustAudioPlugin methods on its published instance.
extension JustAudioPlugin: SignedQueueLegacyOutput {}
#endif

@main private enum IncumbentOutputProbe {
  static func main() throws {
    let args = CommandLine.arguments
    check(args.count == 4 && ["seek-last", "backing-last", "one-path"].contains(args[3]),
      "usage: probe <pinned no-HAL bundle> <fixture.wav> seek-last|backing-last|one-path")
    let onePath = args[3] == "one-path"
    let seekLast = args[3] != "backing-last"
    let aTicket = UUID().uuidString, bTicket = UUID().uuidString
    let bundle = Bundle(path: args[1])!
    let flx4 = FLX4TransportControl()
    let api = try SignedQueueNativeAPI.bundled(in: bundle)
    typealias Calls = @convention(c) (UInt32) -> UInt32
    typealias Render = @convention(c) (UInt32) -> Int32
    typealias Reset = @convention(c) () -> Int32
    typealias SetResult = @convention(c) (UInt32, Int32, Int32) -> Int32
    func hook<T>(_ name: String, _: T.Type) -> T {
      let address = dlsym(api.image.handle, name)!
      var info = Dl_info()
      check(dladdr(address, &info) == 1 && URL(fileURLWithPath: String(cString: info.dli_fname)).resolvingSymlinksInPath() ==
        bundle.bundleURL.appendingPathComponent("Contents/Frameworks/libsoundq_device.dylib").resolvingSymlinksInPath(),
        "use only the pinned fake's hooks")
      return unsafeBitCast(address, to: T.self)
    }
    let calls = hook("sq_ffi_test_calls", Calls.self)
    let render = hook("sq_ffi_test_callback", Render.self)
    let reset = hook("sq_ffi_test_reset", Reset.self)
    let setResult = hook("sq_ffi_test_set_result", SetResult.self)
    check(reset() == 0, "fake starts idle")
    let noHAL: () -> [SignedQueueHeadphoneCandidate]? = { fatalError("HAL discovery forbidden") }
    let plugin = SQRFixtureInstall() as! JustAudioPlugin
    #if SQR_PREDECESSOR
    _ = plugin
    let runner = SignedQueueTransport(control: flx4, load: { api }, discoverHeadphones: noHAL)
    #else
    let runner = SignedQueueTransport(control: flx4, legacyOutput: plugin, load: { api }, discoverHeadphones: noHAL)
    #endif

    // Observe the actual claim as irrevocable invalidation of an otherwise
    // live batch. It is never delivered to a real MIDI or Dart consumer.
    let binding = UUID()
    flx4.setBinding(binding)
    let storage = UnsafeMutableRawPointer.allocate(byteCount: 512, alignment: 8)
    defer { storage.deallocate() }
    let packets = storage.bindMemory(to: MIDIPacketList.self, capacity: 1)
    let first = MIDIPacketListInit(packets)
    let bytes: [UInt8] = [0xb6, 0x40, 1]
    _ = bytes.withUnsafeBufferPointer { MIDIPacketListAdd(packets, 512, first, mach_absolute_time(), $0.count, $0.baseAddress!) }
    let batch = flx4.capture(UnsafePointer(packets), binding: binding, openedAt: 1)!

    func send(_ method: String, _ fields: Wire, pump: Bool = true) -> Result<Wire, SignedQueueError> {
      var result: Result<Wire, SignedQueueError>?
      check(runner.handle(method, fields) { reply in
        check(Thread.isMainThread && result == nil, "one Main reply")
        result = reply
      }, "known method: \(method)")
      let deadline = DispatchTime.now() + .seconds(8)
      while result == nil {
        check(DispatchTime.now() < deadline, "reply: \(method)")
        if pump, calls(1) > calls(3) { check(render(1) == 0, "fake callback only") }
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
      }
      return result!
    }
    func prepare() throws -> String {
      var fields: Wire = ["path": args[2], "localFileAuthorized": true,
        "sourceId": 19, "generation": 5, "baseRate": 1.0]
      if onePath { fields["playedTicket"] = aTicket }
      let reply = try send("prepare", fields).get()
      check(reply["sourceFrames"] as? Int64 == 4096, "exact staged WAV")
      return reply["token"] as! String
    }
    func activate(_ token: String) -> Result<Wire, SignedQueueError> {
      send("activate", ["token": token, "sourceFrame": 0.0])
    }
    func close(_ token: String) throws {
      let reply = try send("close", ["token": token]).get()
      check(reply["token"] as? String == token && reply["drained"] as? Bool == true, "exact Close drain")
    }
    func refuses(_ result: Result<Wire, SignedQueueError>, _ reason: String, token: String?) -> Bool {
      guard case .failure(let error) = result else { return false }
      return error.code == reason && error.token == token
    }
    func noClaim(_ result: Result<Wire, SignedQueueError>, _ token: String, _ phase: String) {
      print("\(phase): claim=\(!flx4.mayPublish(batch)) opens=\(calls(0)) starts=\(calls(1))")
      check(refuses(result, "activation_refused", token: token) && flx4.mayPublish(batch) && calls(0) == 0 && calls(1) == 0,
        "\(phase): must refuse before claim/open/start")
    }

    SQRFixtureEnterSeek()
    let held = try prepare()
    check(flx4.mayPublish(batch) && calls(0) == 0, "Prepare is silent and keeps legacy input")
    noClaim(activate(held), held, "Stop ACK with backing player and seek held")
    noClaim(activate(held), held, "denied activation attempt cannot be reused")
    try close(held)
    #if !SQR_PREDECESSOR
    if seekLast { SQRFixtureDropOutput() } else { SQRFixtureFinishSeek() }
    #endif
    let partial = try prepare()
    noClaim(activate(partial), partial, seekLast ? "backing player gone but entered seek still held" : "seek settled but backing player still held")
    if seekLast { SQRFixtureFinishSeek() }
    #if !SQR_PREDECESSOR
    if !seekLast { SQRFixtureDropOutput() }
    noClaim(activate(partial), partial, "retirement settled but denied token already spent")
    #endif
    try close(partial)
    #if !SQR_PREDECESSOR
    check(SQRFixtureLegacyInit(), "ordinary Queue can reopen after refusal and exact close")
    let live = try prepare()
    noClaim(activate(live), live, "fresh ordinary owner is registered")
    try close(live)
    SQRFixtureLegacyStop()
    #endif
    let fresh = try prepare()
    check(held != partial && partial != fresh && held != fresh, "distinct lease identities")
    check(refuses(activate(held), "stale_lease", token: nil), "old token cannot consume fresh readiness")
    check(refuses(activate(partial), "stale_lease", token: nil), "retired token cannot consume fresh readiness")
    let ready: Wire
    do { ready = try activate(fresh).get() } catch {
      FileHandle.standardError.write(Data("FAIL fresh after exact legacy release: \(error)\n".utf8)); exit(1)
    }
    check(ready["token"] as? String == fresh && (ready["outputEpoch"] as? Int64 ?? 0) > 0 && !flx4.mayPublish(batch) &&
      calls(0) == 1 && calls(1) == 1, "fresh ready claims and opens/starts exactly once")
    check(refuses(activate(fresh), "not_prepared", token: fresh) && calls(0) == 1 && calls(1) == 1, "no second consume")
    #if !SQR_PREDECESSOR
    check(!SQRFixtureLegacyInit(), "legacy native init fenced during signed ownership")
    let owner = SQRFixtureSealedOwner()
    check(owner != 0, "exact native owner is sealed")
    plugin.releaseRetiredOutput(token: held, owner: owner)
    plugin.releaseRetiredOutput(token: fresh, owner: owner ^ 1)
    check(!SQRFixtureLegacyInit(), "foreign token and owner cannot clear the current seal")
    #endif
    if onePath {
      let epoch = ready["outputEpoch"] as! Int64
      let a: Wire = ["sourceId": Int64(19), "generation": Int64(5)]
      let b: Wire = ["sourceId": Int64(27), "generation": Int64(6)]
      func request(_ method: String, _ fields: Wire = [:], pump: Bool = false) throws -> Wire {
        try send(method, ["token": fresh].merging(fields) { _, right in right }, pump: pump).get()
      }
      func until(_ method: String, _ fields: Wire, _ predicate: (Wire) -> Bool) throws -> Wire {
        let deadline = DispatchTime.now() + .seconds(5)
        while DispatchTime.now() < deadline {
          let wire = try request(method, fields)
          if predicate(wire) { return wire }
        }
        throw SignedQueueError("probe_unsettled_\(method)")
      }
      func status(_ wire: Wire, _ value: String) -> Bool { wire["status"] as? String == value }
      func step(_ frames: UInt32) { check(render(frames) == 0, "fake callback succeeds") }
      let stage = b.merging(["path": args[2], "baseRate": 1.0,
        "localFileAuthorized": true, "playedTicket": bTicket]) { _, right in right }
      let staged = try request("deckBStage", stage)
      check(status(staged, "staged"), "B stages on the original signed output")
      _ = try until("deckBObserve", b) { status($0, "primed") }
      let commit = try request("deckBCommit", b)
      check(status(commit, "submitted"), "B has a real commit sequence")
      step(8)
      let paused = try until("deckBObserve", b) { status($0, "cursor") && $0["ready"] as? Bool == true }
      check(paused["playing"] as? Bool == false && paused["sourceFrame"] as? Double == 0 &&
        paused["assignmentSequence"] as? Int64 == commit["sequence"] as? Int64, "exact B commit ACK, paused at zero")
      let pageKey: Wire = ["outputEpoch": epoch]
      let silent = try request("playedRead", pageKey)
      check(silent["status"] as? String == "available" && (silent["receipts"] as? [Wire])?.isEmpty == true,
        "paused READY earned neither ticket")
      _ = try request("play", pump: true)  // Keep A playing through the B-only fade and Continue.
      let playback = b.merging(["outputEpoch": epoch, "traversalRevision": paused["traversalRevision"]!]) { _, right in right }
      let play = try request("deckBPlay", playback)
      check(status(play, "submitted"), "explicit keyed B Play admitted")
      step(8)
      let playing = try until("deckBObserve", b) { status($0, "cursor") && $0["playing"] as? Bool == true }
      check(playing["sourceFrame"] as? Double == 8 &&
        (playing["structuralSequence"] as! Int64) >= (play["sequence"] as! Int64), "B advances only after Play receives its block ACK")
      let mix = try request("mixerSubmit", ["operation": "crossfader", "outputEpoch": epoch,
        "slotA": a, "slotB": b, "value": 1.0])
      check(status(mix, "submitted"), "exact A/B crossfader pair admitted")
      step(256); step(256); step(32)
      let applied = try request("mixerObserve", ["outputEpoch": epoch, "sequence": mix["sequence"]!])
      check(status(applied, "applied"), "same mix sequence applied after block")
      let primary = a.merging(pageKey) { _, right in right }
      let aNow = try request("primarySnapshot", primary), bNow = try request("deckBObserve", b)
      let pair = primary.merging(["peerSourceId": b["sourceId"]!, "peerGeneration": b["generation"]!,
        "primaryTraversal": aNow["traversalRevision"]!, "peerTraversal": bNow["traversalRevision"]!]) { _, right in right }
      let closed = try request("primaryContinue", pair)
      let terminal = closed["terminal"] as? Wire
      let slotB = terminal?["slotB"] as? Wire
      check(closed["token"] as? String == fresh && closed["drained"] as? Bool == true &&
        terminal?["onAir"] as? String == "B" && slotB?["sourceId"] as? Int64 == b["sourceId"] as? Int64 &&
        slotB?["generation"] as? Int64 == b["generation"] as? Int64 && slotB?["sourceFrame"] as? Double == bNow["sourceFrame"] as? Double,
        "typed drain must return B's exact rendered cutoff: \(closed)")
      let final = try request("playedRead", pageKey)
      let receipts = final["receipts"] as? [Wire]
      check(final["status"] as? String == "available" && final["finished"] as? Bool == true &&
        final["hasMore"] as? Bool == false && receipts?.count == 2 &&
        receipts?.allSatisfy { $0["binding"] as? String == "bound" } == true &&
        receipts?.compactMap { $0["playedTicket"] as? String } == [aTicket, bTicket],
        "complete final Played page contains exactly both bound output tickets: \(final)")
      let through = final["deliveredThrough"] as? Int64
      check(through != nil, "final Played delivery has an exact frontier")
      let ack = try request("playedAck", ["outputEpoch": epoch, "through": through!, "final": true])
      check(ack["token"] as? String == fresh && ack["outputEpoch"] as? Int64 == epoch &&
        ack["acknowledgedThrough"] as? Int64 == through && ack["finalAcknowledged"] as? Bool == true,
        "exact final Played ACK")
      let cleanup = try request("close")
      check(cleanup["terminal"] == nil && calls(3) == 1 && reset() == 0, "cleanup cannot replay Continue or reclose")
      check(SQRFixtureLegacyInit(), "exact signed drain reopens the registered ordinary owner")
      SQRFixtureLegacyStop()
      print("PASS one-path: incumbent release, paused B, keyed Play, B cutoff, final Played ACK, ordinary reopen")
      runner.shutdown()
      return
    }
    check(setResult(3, Int32(SQ_DEVICE_CLOSE_FAILED.rawValue), -123) == 0, "hold the actual device close")
    check(refuses(send("close", ["token": fresh]), "close_failed", token: fresh) && calls(3) == 1,
      "failed Close acknowledges no settled drain")
    #if !SQR_PREDECESSOR
    check(!SQRFixtureLegacyInit() && SQRFixtureSealedOwner() == owner, "failed Close retains exact output seal")
    #endif
    check(setResult(3, Int32(SQ_DEVICE_OK.rawValue), 0) == 0, "release actual device close")
    try close(fresh)
    try close(fresh)
    check(calls(3) == 2 && reset() == 0, "one refused Close and one signed drain despite replay")
    check(SQRFixtureLegacyInit(), "exact signed close reopens ordinary native admission")
    SQRFixtureLegacyStop()
    print("PASS held native seek, exact consume, fresh ready, close and ordinary recovery")
    runner.shutdown()
  }
}
