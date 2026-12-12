// Exercise the real Runner dispatcher, FLX4 claim, and registered just_audio
// plugin using a held native seek and the pinned output-free C transport image.
import CoreMIDI
import Darwin
import FlutterMacOS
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
    check(args.count == 4 && ["seek-last", "backing-last", "one-path", "live-decks", "spectral-decks", "browse", "mix-in-A", "mix-in-B", "mix-in-muted", "mix-in-controls"].contains(args[3]),
      "usage: probe <pinned no-HAL bundle> <fixture.wav> seek-last|backing-last|one-path|live-decks|spectral-decks|browse|mix-in-A|mix-in-B|mix-in-muted")
    let browse = args[3] == "browse"
    let mixIn = args[3].hasPrefix("mix-in-")
    let controls = args[3] == "mix-in-controls"
    let onePath = args[3] == "one-path" || browse || mixIn
    let spectralDecks = args[3] == "spectral-decks"
    let liveDecks = args[3] == "live-decks" || spectralDecks
    let spectralRoot = URL(fileURLWithPath: args[2]).deletingLastPathComponent()
    let seekLast = args[3] != "backing-last"
    let aTicket = UUID().uuidString, bTicket = UUID().uuidString
    let bundle = Bundle(path: args[1])!
    let flx4 = FLX4TransportControl(automatic: !liveDecks && !browse && !controls)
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
      if onePath || liveDecks { fields["playedTicket"] = aTicket }
      let reply = try send("prepare", fields).get()
      check(reply["sourceFrames"] as? Int64 == (spectralDecks || mixIn ? 96000 : 4096), "exact staged WAV")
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
    if onePath || liveDecks {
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
      func verifyBrowse(_ occupied: Bool) throws {
        check(ready["flx4BrowseVersion"] as? Int == 1, "Runner advertises optional browser wire")
        _ = try send("flx4RouteAuthority", ["active":true], pump:false).get()
        flx4.setForeground(true)
        let fields: Wire = ["visit":1, "browserRevision":occupied ? 9 : 5]
        let idle = try request("flx4Input",fields)
        check(tryIdle(idle), "fresh target is idle")
        func packet(_ message: [UInt8]) {
          let list = MIDIPacketListInit(packets)
          let next: UnsafeMutablePointer<MIDIPacket>? = message.withUnsafeBufferPointer { MIDIPacketListAdd(packets,512,list,mach_absolute_time(),$0.count,$0.baseAddress!) }
          check(next != nil,"exact measured packet")
          _ = flx4.capture(UnsafePointer(packets), binding:binding, openedAt:1, projectRaw:false)
        }
        for (message, action): ([UInt8],String) in [([0xb6,0x40,126],"turn"),([0x96,0x46,127],"loadA"),([0x96,0x47,127],"loadB")] {
          packet(message)
          let wire = try request("flx4Input",fields)
          guard let event = wire["browse"] as? Wire else { throw SignedQueueError("missing_browse_\(action)") }
          check(event["action"] as? String == action && event["revision"] as? Int64 == (occupied ? 9 : 5) && event["visit"] as? Int64 == 1 && event["outputEpoch"] as? Int64 == epoch, "exact browse wire")
          check((event["slotA"] as? [String:Int64]) == ["sourceId":19,"generation":5] && (event["slotB"] as? [String:Int64]) == (occupied ? ["sourceId":27,"generation":6] : nil), "actual callback assignments on browse")
          if action == "turn" { check(event["steps"] as? Int == -2,"negative count") }
          else { packet([0x86,message[1],1]) }
        }
      }
      func tryIdle(_ wire: Wire) -> Bool { status(wire,"idle") && wire["browse"] == nil }
      if browse { try verifyBrowse(false) }
      let stage = b.merging(["path": mixIn ? spectralRoot.appendingPathComponent("entrance-1.wav").path : spectralDecks ? spectralRoot.appendingPathComponent("spectral-B.wav").path : args[2], "baseRate": 1.0,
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
      if browse {
        try verifyBrowse(true)
        try close(fresh)
        runner.shutdown()
        print("PASS signed Runner packet→poll wire: turned -2, Load A/B, vacant and occupied keys, exact drain")
        return
      }
      let pageKey: Wire = ["outputEpoch": epoch]
      let meterKey = a.merging(["slot": "A", "outputEpoch": epoch,
        "assignmentSequence": ready["assignmentSequence"]!]) { _, value in value }
      func meterSample(_ count: UInt32) throws -> Wire {
        let frame = try request("djDeckFrame", meterKey)
        guard let meters = frame["metersV1"] as? Wire, let master = meters["master"] as? Wire,
          let peer = meters["peer"] as? [Int64], peer == [27, 6, paused["assignmentSequence"] as! Int64]
          else { throw SignedQueueError("missing_meter_receipt") }
        typealias Sample = @convention(c) (UInt32) -> Float
        let pcm = hook("sq_ffi_test_sample", Sample.self)
        for (lane, field) in [(UInt32(0), "left"), (UInt32(1), "right")] {
          let peak = (0..<count).reduce(0.0) { max($0, abs(Double(pcm(2 * $1 + lane)))) }
          check(master[field] as? Double == peak, "meter vs returned \(field) PCM")
        }
        return meters
      }
      let silent = try request("playedRead", pageKey)
      check(silent["status"] as? String == "available" && (silent["receipts"] as? [Wire])?.isEmpty == true,
        "paused READY earned neither ticket")
      if mixIn {
        let left = args[3] == "mix-in-A"
        let muted = args[3] == "mix-in-muted"
        let out: Double = left ? 1 : 0
        let pair: Wire = ["outputEpoch": epoch, "slotA": a, "slotB": b, "operation": "crossfader"]
        _ = try send("flx4RouteAuthority", ["active": true], pump: false).get()
        if controls { flx4.setForeground(true) } else { flx4.setBinding(nil) }
        flx4.service() // Original three cases stay pointer-only.
        check(ready["mixInVersion"] as? Int == 1, "activation supports keyed Mix in")
        func cross(_ position: Double, after: Int64? = nil) throws -> Wire {
          var fields = pair; fields["value"] = position
          if let after { fields["previousCrossfader"] = after }
          return try request(after == nil ? "mixerSubmit" : "mixerEntrance", fields)
        }
        func ack(_ seq: Int64) throws {
          let receipt = try request("mixerObserve", ["outputEpoch": epoch, "sequence": seq])
          check(status(receipt, "applied") && receipt["sequence"] as? Int64 == seq, "post-block fader ACK")
        }
        let endpoint = try cross(out)["sequence"] as! Int64
        step(240); step(240); try ack(endpoint)
        func trim(_ value: Double) throws -> Int64 {
          let trim = try request("mixerSubmit", ["operation":"fader", "slot":"B", "slotB":b,
            "outputEpoch":epoch, "value":value]); return trim["sequence"] as! Int64
        }
        if muted { let seq = try trim(0); step(240); step(240); try ack(seq) }
        if left {
          _ = try request("seek", ["sourceFrame": 37.0, "playing": false], pump: true)
          let cmd = b.merging(["outputEpoch": epoch, "traversalRevision": paused["traversalRevision"]!]) { _, v in v }
          _ = try request("deckBPlay", cmd); step(16)
          _ = try until("deckBObserve", b) { $0["playing"] as? Bool == true }
        } else { _ = try request("play", pump: true) }
        let primary = a.merging(pageKey) { _, v in v }
        let oldA = try request("primarySnapshot", primary), oldB = try request("deckBObserve", b)
        let key: Wire = ["slot": left ? "A" : "B", "outputEpoch": epoch, "slotA": a, "slotB": b,
          "traversalRevision": (left ? oldA : oldB)["traversalRevision"]!]
        let wrong = key.merging(["slotB":["sourceId":27,"generation":7]]) { _, v in v }
        let wrongStart = try request("mixerStartIncoming", wrong)
        check(status(wrongStart, "unavailable") && wrongStart["sequence"] == nil, "retired pair cannot start")
        _ = try send("flx4RouteAuthority", ["active":false], pump:false).get()
        let retired = try request("mixerStartIncoming", key)
        check(status(retired, "unavailable") && retired["sequence"] == nil, "inactive visit cannot start")
        _ = try send("flx4RouteAuthority", ["active":true], pump:false).get()
        let started = try request("mixerStartIncoming", key)
        check(status(started, "submitted"), "only paused incoming assignment starts: \(started)")
        step(12)
        let originA = try until("primarySnapshot", primary) { $0["structuralSequence"] as? Int64 == started["sequence"] as? Int64 && $0["rendererPlaying"] as? Bool == true && (!left || $0["appliedPlaySequence"] as? Int64 == started["sequence"] as? Int64) }
        let originB = try request("deckBObserve", b)
        check(left || originB["appliedPlaySequence"] as? Int64 == started["sequence"] as? Int64, "actual B Play sequence")
        let twice = try request("mixerStartIncoming", key)
        check(status(twice, "unavailable") && twice["sequence"] == nil, "repeat cannot Play or Pause")
        let before = try request("playedRead", pageKey)
        check((before["receipts"] as? [Wire])?.compactMap { $0["playedTicket"] as? String } == [left ? bTicket : aTicket], "running hard-muted incoming has no Played receipt")
        _ = try request("playedAck", ["outputEpoch":epoch, "through":before["deliveredThrough"]!, "final":false])
        let startFrame = originA["renderedFrames"] as! Int64
        let offsetA = Int(originA["sourceFrame"] as! Double), offsetB = Int(originB["sourceFrame"] as! Double)
        typealias Sample = @convention(c) (UInt32) -> Float
        let sample = hook("sq_ffi_test_sample", Sample.self)
        var prev = endpoint, advanced = 0
        func block(_ from: Double, _ to: Double, offset: Int = 0) {
          step(240)
          for i in 0..<240 {
            let gain = from + (to-from) * Double(offset+i+1)/480
            let ga = left ? gain : 1, gb = muted ? 0 : left ? 1 : gain
            let x = offsetA + advanced + i, y = offsetB + advanced + i
            let l = (ga * Double(1000+x%349) + gb * Double(5000+y%349))/32768
            let r = (ga * Double(-3000-x%179) + gb * Double(-2000-y%179))/32768
            check(abs(Double(sample(UInt32(2*i))) - l) < 2e-7 && abs(Double(sample(UInt32(2*i+1))) - r) < 2e-7,
              "returned stereo frame \(advanced+i), expected \(l) \(r), got \(sample(UInt32(2*i))) \(sample(UInt32(2*i+1))) at A \(x) B \(y)")
          }
          advanced += 240
        }
        // Exercise concurrent non-crossfader packet offers on the same pair.
        // Release CUE before native press: an admitted transport CUE would be
        // an intentional deck transport change, not a mixer interruption.
        func controlTurn() throws -> Int64 {
          let fields: Wire = ["visit":1, "browserRevision":23]
          let idle = try request("flx4Input", fields)
          check(tryIdle(idle), "arm the current browser and strip")
          let key = try request("transportCueState", ["slot":"B", "targetFrame":0.0])
          check(status(key,"ready") || status(key,"stageable"), "arm current B CUE")
          func packet(_ messages: [[UInt8]]) {
            var last: UnsafeMutablePointer<MIDIPacket>? = MIDIPacketListInit(packets)
            let timestamp = mach_absolute_time()
            for bytes in messages {
              last = bytes.withUnsafeBufferPointer { MIDIPacketListAdd(packets,512,last!,timestamp,$0.count,$0.baseAddress!) }
              check(last != nil, "control packet fits owned storage")
            }
            _ = flx4.capture(UnsafePointer(packets), binding:binding, openedAt:1, projectRaw:false)
          }
          packet([[0xb6,0x40,1],[0xb1,0x07,64],[0x91,0x0c,127]])
          let offers = [try request("flx4Input",fields), try request("flx4Input",fields)]
          guard let shelf = offers.first(where: { $0["operation"] as? String == "eqHigh" }),
                let cue = offers.first(where: { $0["operation"] as? String == "cuePress" }) else { throw SignedQueueError("missing_controls") }
          check(offers.allSatisfy { $0["browse"] == nil && $0["slot"] as? String == "B" }, "current B performance offers before browse")
          let turned = try request("flx4Input", fields)
          check(status(turned,"idle") && (turned["browse"] as? Wire)?["steps"] as? Int == 1 &&
            (turned["cueContacts"] as? [String:String])?["B"] == cue["intent"] as? String, "turn does not spend held CUE")
          packet([[0x81,0x0c,0]])
          let up = try request("flx4Input", fields)
          check(tryIdle(up) && (up["cueContacts"] as? [String:String])?["B"] == nil, "independent CUE up")
          let rotary = try request("mixerSubmit", ["operation":"eqHigh","slot":"B","slotB":b,"outputEpoch":epoch,
            "value":0.0,"flx4Intent":shelf["intent"]!])
          check(status(rotary,"submitted"), "independent neutral shelf admitted")
          return rotary["sequence"] as! Int64
        }
        for tick in 1...30 {
          let shelf = controls && tick == 12 ? try controlTurn() : nil
          let from = Double(tick-1)/30, to = Double(tick)/30
          for _ in 0..<(tick == 1 ? 6 : 4) { block(from, from) }
          if let shelf { try ack(shelf) } // not a previousCrossfader receipt
          let target = try cross(out + (0.5 - out)*to, after: prev)
          check(status(target, "submitted"), "entrance CAS: \(target)")
          block(from,to); block(from,to,offset:240)
          prev = target["sequence"] as! Int64; try ack(prev)
        }
        let finalA = try until("primarySnapshot", primary) { $0["structuralSequence"] as? Int64 == prev }
        let finalB = try request("deckBObserve", b)
        if api.readMeters != nil {
          let meters = try meterSample(240)
          guard let aPeak = meters["a"] as? Wire, let bPeak = meters["b"] as? Wire else { throw SignedQueueError("missing_strips") }
          check((aPeak["left"] as! Double) > 0 && ((bPeak["right"] as! Double) == 0) == muted,
            "master summands distinguish muted B from playing B")
          print("PASS signed meters: \(meters)")
        }
        check(finalA["sourceFrame"] as? Double == Double(offsetA+43680) && finalB["sourceFrame"] as? Double == Double(offsetB+43680), "both exact uninterrupted cursors")
        let cut = try cross(out)["sequence"] as! Int64; step(240); step(240); try ack(cut)
        let stale = try cross(0.5, after: prev)
        check(status(stale, "unavailable") && stale["sequence"] == nil, "new manual receipt rejects stale ramp")
        let page = try request("playedRead", pageKey)
        let events = page["receipts"] as? [Wire]
        if muted {
          check(events?.isEmpty == true, "no incoming ticket across a user-muted entrance")
        } else {
          check(events?.count == 1 && events?.first?["playedTicket"] as? String == (left ? aTicket : bTicket) &&
            events?.first?["outputFrame"] as? Int64 == startFrame + 1440, "ticket on first contributing returned frame: \(page)")
        }
        try close(fresh); runner.shutdown()
        print("PASS \(args[3]): 30 keyed fader ACKs, 43680 exact returned stereo frames including final slew, muted=\(muted), no duplicate start or stale tick")
        return
      }
      _ = try request("play", pump: true)  // Keep A playing through the B-only fade and Continue.
      let playback = b.merging(["outputEpoch": epoch, "traversalRevision": paused["traversalRevision"]!]) { _, right in right }
      let play = try request("deckBPlay", playback)
      check(status(play, "submitted"), "explicit keyed B Play admitted")
      step(8)
      let playing = try until("deckBObserve", b) { status($0, "cursor") && $0["playing"] as? Bool == true }
      check(playing["sourceFrame"] as? Double == (spectralDecks ? 4 : 8) &&
        (playing["structuralSequence"] as! Int64) >= (play["sequence"] as! Int64), "B advances only after Play receives its block ACK")
      if liveDecks {
        let djA = a.merging(["slot": "A", "outputEpoch": epoch,
          "assignmentSequence": ready["assignmentSequence"]!]) { _, new in new }
        let djB = b.merging(["slot": "B", "outputEpoch": epoch,
          "assignmentSequence": paused["assignmentSequence"]!]) { _, new in new }
        if spectralDecks {
          let legacy = ProcessInfo.processInfo.environment["SQR_EXPECT_LEGACY_WAVEFORM"] == "1"
          var export: [String: Wire] = [:]
          if api.readMeters != nil {
            step(240)
            export["meters"] = try meterSample(240)
          }
          for (side, key, hz, frames, expected) in [
            ("A", djA, 48000, 96000, [0, 1, 2]), ("B", djB, 24000, 144000, [2, 1, 0]),
          ] {
            let bytes = try Data(contentsOf: spectralRoot.appendingPathComponent("spectral-\(side).wav"))
            check(bytes.count == 44 + frames * 4, "exact independent stereo input")
            let measured = try request("djDeckPeaks", key)
            let peaks = measured["minMax"] as? [Float] ?? []
            let bins = frames * 100 / hz
            check(status(measured, "measured") && measured["token"] as? String == fresh &&
              measured["slot"] as? String == side && measured["sourceFrames"] as? Int64 == Int64(frames) &&
              measured["sourceRateHz"] as? Int64 == Int64(hz) && peaks.count == bins * 2 &&
              ["outputEpoch", "sourceId", "generation", "assignmentSequence"].allSatisfy {
                measured[$0] as? Int64 == key[$0] as? Int64
              }, "exact admitted assignment, rate, extent and bin count for \(side)")
            for bin in 0..<bins {
              var lo: Float = 1, hi: Float = -1
              for frame in (bin * frames / bins)..<((bin + 1) * frames / bins) {
                for offset in [44 + frame * 4, 46 + frame * 4] {
                  let sample = Float(bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int16.self).littleEndian }) / 32768
                  lo = min(lo, sample); hi = max(hi, sample)
                }
              }
              check(peaks[2 * bin] == lo && peaks[2 * bin + 1] == hi, "\(side) exact signed bin \(bin)")
            }
            let spectral = (measured["lowMidHighF32V1"] as? Data).map {
              FlutterStandardTypedData(float32: $0)
            }
            if legacy {
              check(spectral == nil, "legacy image must keep signed extrema without fabricating bands")
              continue
            }
            check(spectral?.elementCount == UInt32(bins * 3), "measured \(side) missing low/mid/high float32 wire")
            let bands = spectral!.data.withUnsafeBytes { bytes in
              (0..<(bins * 3)).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
            }
            check(bands.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 } && bands.max() == 1,
              "one common normalization scalar across all bands and bins")
            for (bin, dominant) in zip([0, bins / 2, bins - 1], expected) {
              let b = Array(bands[(3 * bin)..<(3 * bin + 3)])
              // A finite-bandwidth filter has real crossover leakage, notably
              // in the brief first bin's startup. Require dominance, not zero.
              check(b[dominant] > 2.5 * b.enumerated().filter { $0.offset != dominant }.map(\.element).max()!,
                "\(side) bin \(bin) must measure band \(dominant): \(b)")
              print("spectral \(side) bin \(bin): \(b)")
            }
            for (bin, dominant) in zip([bins / 6, bins / 2, (5 * bins) / 6], expected) {
              // Well inside each equal-amplitude sinusoid, weighted band RMS
              // should track the shared 1:1.6:2.8 ratio, not normalize each band.
              let target: Float = [1 / 2.8, 1.6 / 2.8, 1][dominant]
              check(abs(bands[3 * bin + dominant] - target) < 0.08,
                "\(side) normalized band \(dominant) at bin \(bin)")
            }
            var row = measured
            row["lowMidHighF32V1"] = bands
            export[side] = row
          }
          // Same slot/source/frame extent and exact path are not enough when
          // the staged inode was swapped for another valid rendition.
          let original = URL(fileURLWithPath: args[2])
          let parked = spectralRoot.appendingPathComponent("parked-spectral-A.wav")
          let originalBytes = try Data(contentsOf: original)
          var alternate = originalBytes
          alternate[44] = originalBytes[44] ^ 0x80
          try FileManager.default.moveItem(at: original, to: parked)
          try alternate.write(to: original)
          let foreign = try request("djDeckPeaks", djA)
          check(status(foreign, "unavailable") && foreign["minMax"] == nil &&
            foreign["lowMidHighF32V1"] == nil, "same-path replacement is not the admitted rendition")
          try FileManager.default.removeItem(at: original)
          try FileManager.default.moveItem(at: parked, to: original)
          try JSONSerialization.data(withJSONObject: export, options: [.sortedKeys]).write(
            to: spectralRoot.appendingPathComponent("spectral-wire.json"))
          try close(fresh)
          print("PASS spectral-decks: \(legacy ? "legacy amplitude fallback" : "matched stereo extrema and weighted frequency bands")")
          runner.shutdown()
          return
        }
        _ = try send("flx4RouteAuthority", ["active": true], pump: false).get()
        let aBefore = try request("djDeckFrame", djA), bBefore = try request("djDeckFrame", djB)
        check(aBefore["jogMotion"] as? String == "idle" && bBefore["jogMotion"] as? String == "idle",
          "ordinary playback is not controller motion")
        for (key, peer, speed) in [(djA, djB, 1.16), (djB, djA, 0.84)] {
          let previous = try request("djDeckFrame", key)
          let peerBefore = try request("djDeckFrame", peer)
          let submit = try request("djDeckTempo", key.merging(["speed": speed]) { _, new in new })
          let pending = try request("djDeckFrame", key)
          check(status(submit, "submitted") && pending["baseRate"] as? Double == 1 &&
            pending["sourceFrame"] as? Double == previous["sourceFrame"] as? Double,
            "tempo admission is not an accepted tempo or seek")
          step(8)
          let ramp = try request("djDeckFrame", key)
          check(ramp["baseRate"] as? Double == speed && ramp["rate"] as? Double != speed,
            "post-block base ACK is distinct from actual rate settlement")
          step(128)
          let settled = try request("djDeckFrame", key), peerAfter = try request("djDeckFrame", peer)
          check(settled["rate"] as? Double == speed && settled["sourceId"] as? Int64 == key["sourceId"] as? Int64 &&
            (settled["sourceFrame"] as! Double) > (previous["sourceFrame"] as! Double) &&
            peerAfter["baseRate"] as? Double == peerBefore["baseRate"] as? Double &&
            (peerAfter["sourceFrame"] as! Double) > (peerBefore["sourceFrame"] as! Double),
            "actual rate settles without seeking or changing peer tempo")
          print("tempo \(key["slot"]!): pending=\(pending["baseRate"]!), ramp=\(ramp["rate"]!), settled=\(settled["rate"]!), sourceFrame=\(settled["sourceFrame"]!), peer=\(peerAfter["sourceFrame"]!)")
        }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        let totalFrames = 4_096, bins = 9
        for key in [djA, djB] {
          let measured = try request("djDeckPeaks", key)
          let peaks = measured["minMax"] as? [Float] ?? []
          check(status(measured, "measured") && measured["sourceFrames"] as? Int64 == Int64(totalFrames) &&
            measured["sourceRateHz"] as? Int64 == 48000 && peaks.count == bins * 2,
            "exact independently opened same-rendition extrema")
          for bin in 0..<bins {
            var lo: Float = 1, hi: Float = -1
            for frame in (bin * totalFrames / bins)..<((bin + 1) * totalFrames / bins) {
              for offset in [44 + frame * 4, 46 + frame * 4] {
                let word = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                let sample = Float(Int16(bitPattern: word)) / 32768
                lo = min(lo, sample); hi = max(hi, sample)
              }
            }
            check(peaks[bin * 2] == lo && peaks[bin * 2 + 1] == hi, "decoded waveform bin \(bin)")
          }
          print("waveform \(key["slot"]!): sourceFrame=\(key["slot"] as? String == "A" ? aBefore["sourceFrame"]! : bBefore["sourceFrame"]!) bins=\(bins), stereo peak pairs exactly match WAV")
        }
        flx4.setForeground(true)
        flx4.service()
        func midi(_ bytes: [UInt8]) {
          let packet = MIDIPacketListInit(packets)
          _ = bytes.withUnsafeBufferPointer {
            MIDIPacketListAdd(packets, 512, packet, mach_absolute_time(), $0.count, $0.baseAddress!)
          }
          _ = flx4.capture(UnsafePointer(packets), binding: binding, openedAt: 1)
          flx4.service()
        }
        for (key, peer, channel) in [(djA, djB, UInt8(0)), (djB, djA, UInt8(1))] {
          midi([0x90 | channel, 0x36, 0x7f])
          step(128)
          let hold = try request("djDeckFrame", key), other = try request("djDeckFrame", peer)
          midi([0xb0 | channel, 0x22, 0x3c])
          step(128)
          let reverse = try request("djDeckFrame", key), advancing = try request("djDeckFrame", peer)
          check((reverse["sourceFrame"] as! Double) < (hold["sourceFrame"] as! Double) &&
            (advancing["sourceFrame"] as! Double) > (other["sourceFrame"] as! Double),
            "signed source read follows actual reverse jog on one deck while its peer advances")
          check(hold["jogMotion"] as? String == "scratch" && reverse["jogMotion"] as? String == "scratch" &&
            hold["rate"] as? Double == hold["baseRate"] as? Double &&
            reverse["rate"] as? Double == reverse["baseRate"] as? Double && advancing["jogMotion"] as? String == "idle",
            "callback-observed scratch is keyed to its deck and never an effective BPM")
          print("reverse \(key["slot"]!): \(hold["sourceFrame"]!) -> \(reverse["sourceFrame"]!), peer \(other["sourceFrame"]!) -> \(advancing["sourceFrame"]!)")
          midi([0x90 | channel, 0x36, 0])
          step(128)
          flx4.service()
          let released = try request("djDeckFrame", key)
          check(released["jogMotion"] as? String == "idle", "post-block release retires the scratch display")
          midi([0xb0 | channel, 0x21, 0x48])
          let pendingRim = try request("djDeckFrame", key)
          check(pendingRim["jogMotion"] as? String == "idle", "rim ingress alone is not rendered motion")
          step(32)
          let rim = try request("djDeckFrame", key)
          check(rim["jogMotion"] as? String == "rimBend" && rim["rate"] as? Double != rim["baseRate"] as? Double,
            "a playing rim sample reports a callback-observed bend rather than a scratch")
          // The peer slot must still be available for the next independent jog.
          let rimPeer = try request("djDeckFrame", peer)
          check(rimPeer["jogMotion"] as? String == "idle", "rim feedback is deck-local")
          // Retire the bend before probing the other deck's independent state.
          Thread.sleep(forTimeInterval: 0.13)
          flx4.service()
          step(128)
          let returned = try request("djDeckFrame", key)
          check(returned["jogMotion"] as? String == "idle", "rim return retires the bend display")
        }
        try close(fresh)
        check(SQRFixtureLegacyInit(), "live deck probe released the same signed output")
        SQRFixtureLegacyStop()
        print("PASS live-decks: actual A/B native tempo, scratch and rim feedback, exact decoded waveform, output drained")
        runner.shutdown()
        return
      }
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