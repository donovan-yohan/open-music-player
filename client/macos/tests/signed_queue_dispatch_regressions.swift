// Standalone dispatcher regression; run only with the no-HAL native fixture image.
// From client/macos, compile with:
// swiftc -D SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS -I ../native/mix_renderer/include \
//   -import-objc-header Runner/FLX4TransportABI.h Runner/FLX4TransportControl.swift \
//   Runner/SignedQueueTransport.swift tests/signed_queue_dispatch_regressions.swift -o <scratch>/dispatch
// Run: dispatch <case> <fake bundle> <primable PCM WAV>. Use a private TMPDIR.
import CoreMIDI
import Darwin
import Foundation

private typealias Wire = [String: Any]
private typealias Driver = SignedQueueTransport
private typealias API = SignedQueueNativeAPI
private typealias Reply = Result<Wire, SignedQueueError>
private let bSlot = UInt32(SQ_TRANSPORT_SLOT_B)
private var native: API!
private var render: (@convention(c) (UInt32) -> Int32)!
private var calls: (@convention(c) (UInt32) -> UInt32)!
private var reset: (@convention(c) () -> Int32)!
private var holdRead: (@convention(c) (UInt32, UInt64, UInt64) -> Void)!
private var enteredRead: (@convention(c) () -> UInt32)!
private let instrumentation = NSLock()
private func locked<T>(_ action: () -> T) -> T { instrumentation.lock(); defer { instrumentation.unlock() }; return action() }
private var stages = [(source: UInt64, generation: UInt64, result: UInt32)]()
private var controls = [(operation: UInt32, result: UInt32, sequence: UInt64)]()
private var file: sq_transport_file_state_v1?
private var raceOperation: UInt32?
private var raceRead: sq_transport_snapshot_v1?

private func need(_ condition: Bool, _ message: String, line: Int = #line) {
  if !condition {
    FileHandle.standardError.write(Data("FAIL \(line): \(message)\n".utf8))
    exit(1)
  }
}
private func tick(_ frames: UInt32 = 1) { need(render(frames) == 0, "pinned fake callback succeeds") }
private func wait(_ what: String, _ predicate: () throws -> Bool) rethrows {
  let deadline = DispatchTime.now() + .seconds(3)
  while try !predicate() {
    need(DispatchTime.now() < deadline, what)
    RunLoop.main.run(until: Date().addingTimeInterval(0.002))
  }
}
private func number(_ wire: Wire, _ name: String) -> Int64 {
  guard let num = wire[name] as? NSNumber else { fatalError("missing \(name)") }
  return num.int64Value
}
private func status(_ wire: Wire) -> String { wire["status"] as? String ?? "<absent>" }
private func show(_ reply: Reply) -> String {
  switch reply {
  case .failure(let e): return "\(e.code) decoder=\(String(describing: e.decoderStatus))"
  case .success(let w): return status(w)
  }
}
private func error(_ reply: Reply) -> SignedQueueError? {
  guard case .failure(let e) = reply else { return nil }
  return e
}
private func wrap(_ api: API) -> API {
  let v2 = API.TwoSlot(stage: { h, owner, slot, source, generation, fd, speed in
    let result = native.twoSlot!.stage(h, owner, slot, source, generation, fd, speed)
    if slot == bSlot { locked { stages.append((source, generation, result)) } }
    return result
  }, commit: api.twoSlot!.commit, control: { h, owner, slot, command, sequence in
    if slot == bSlot {
      let doRace = locked {
        guard raceOperation == command.pointee.operation else { return false }
        raceOperation = nil
        return true
      }
      if doRace {
        // Runner already consumed its old poll and decided to forward. Let the
        // real fake callback settle the old FIFO head before forwarding to C.
        tick()
        var after = sq_transport_snapshot_v2()
        need(native.twoSlot!.poll(h, owner, &after) == SQ_TRANSPORT_OK, "inspect actual post-cue/seek native snapshot")
        locked { raceRead = after.slots.1.transport }
      }
    }
    let result = native.twoSlot!.control(h, owner, slot, command, sequence)
    if slot == bSlot { locked { controls.append((command.pointee.operation, result, sequence.pointee)) } }
    return result
  }, detach: api.twoSlot!.detach, poll: { h, owner, out in
    let result = native.twoSlot!.poll(h, owner, out)
    if result == SQ_TRANSPORT_OK { locked { file = out.pointee.slots.1.file } }
    return result
  })
  return API(image: api.image, create: api.create, attach: api.attach, poll: api.poll, detach: api.detach,
    openPaused: api.openPaused, startOutput: api.startOutput, control: api.control, snapshot: api.snapshot,
    close: api.close, terminalClose: api.terminalClose, vacantClose: api.vacantClose, twoSlot: v2,
    mixer: api.mixer, headphoneRoute: api.headphoneRoute, manualLoop: api.manualLoop, hotCue: api.hotCue,
    replacement: api.replacement, vacantReplacement: api.vacantReplacement)
}

private func makePeerWAV(_ url: URL) throws {
  // Stereo PCM16, long enough for a real nonresident seek during the test.
  let bytes = Int(SQ_TRANSPORT_FILE_PAGE_FRAMES) * 7 * 4
  var data = Data()
  func tag(_ value: String) { data.append(contentsOf: value.utf8) }
  func u32(_ value: Int) {
    for shift in [0, 8, 16, 24] { data.append(UInt8(truncatingIfNeeded: value >> shift)) }
  }
  tag("RIFF"); u32(36 + bytes); tag("WAVEfmt "); u32(16)
  u32(0x0002_0001); u32(48_000); u32(48_000 * 4); u32(0x0010_0004)
  tag("data"); u32(bytes); data.append(Data(repeating: 0x01, count: bytes))
  try data.write(to: url)
}

@main private enum SignedQueueDispatchRegressions {
  static func main() throws {
    setbuf(stdout, nil)
    let a = CommandLine.arguments
    let modes = ["activation-refused", "refill-health", "range-source", "range-generation", "cue-play", "cue-pause"]
    need(a.count == 4 && modes.contains(a[1]), "known case, no-HAL bundle and A WAV arguments")
    let mode = a[1]
    let bundleURL = URL(fileURLWithPath: a[2], isDirectory: true)
    let bundle = Bundle(url: bundleURL)!
    let image = bundleURL.appendingPathComponent("Contents/Frameworks/libsoundq_device.dylib").resolvingSymlinksInPath()
    var loads = 0
    let flx4 = FLX4TransportControl()
    let load = {
      loads += 1
      let api = try API.bundled(in: bundle)
      func hook<T>(_ name: String, _: T.Type) -> T {
        guard let symbol = dlsym(api.image.handle, name) else { fatalError("missing fake-only symbol \(name)") }
        var info = Dl_info()
        need(dladdr(symbol, &info) == 1 && URL(fileURLWithPath: String(cString: info.dli_fname)).resolvingSymlinksInPath() == image,
             "all hooks from exact private image")
        return unsafeBitCast(symbol, to: T.self)
      }
      render = hook("sq_ffi_test_callback", (@convention(c) (UInt32) -> Int32).self)
      calls = hook("sq_ffi_test_calls", (@convention(c) (UInt32) -> UInt32).self)
      reset = hook("sq_ffi_test_reset", (@convention(c) () -> Int32).self)
      holdRead = hook("sq_ffi_test_hold_file_source_read", (@convention(c) (UInt32, UInt64, UInt64) -> Void).self)
      enteredRead = hook("sq_ffi_test_entered_file_read", (@convention(c) () -> UInt32).self)
      need(reset() == 0, "idle before acquire")
      native = api
      print("IMAGE \(image.path)")
      return wrap(api)
    }
    let discover: () -> [SignedQueueHeadphoneCandidate]? = { fatalError("no device enumeration") }
    var runner: Driver?
    #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
    if mode != "activation-refused" {
      runner = .forNoHALTests(control: flx4, load: load, discoverHeadphones: discover)
    }
    #endif
    if runner == nil { runner = Driver(control: flx4, load: load, discoverHeadphones: discover) }
    weak let weakRunner = runner
    func dispatch(_ method: String, _ arguments: Wire, pump: Bool = false) -> Reply {
      var reply: Reply?
      need(runner!.handle(method, arguments) { value in
        need(Thread.isMainThread && reply == nil, "single Main reply")
        reply = value
      }, "recognized method \(method)")
      wait("reply \(method)") {
        if pump && reply == nil && calls?(1) == 1 { tick() }
        return reply != nil
      }
      return reply!
    }
    // A claim rotates the input owner and invalidates this never-delivered packet.
    // The packet witnesses a claim; it does not attest retirement of legacy output.
    let binding = UUID()
    flx4.setBinding(binding)
    let storage = UnsafeMutableRawPointer.allocate(byteCount: 512, alignment: 8)
    defer { storage.deallocate() }
    let list = storage.bindMemory(to: MIDIPacketList.self, capacity: 1)
    let first = MIDIPacketListInit(list)
    let bytes: [UInt8] = [0xb6, 0x40, 1]
    _ = bytes.withUnsafeBufferPointer {
      MIDIPacketListAdd(list, 512, first, mach_absolute_time(), $0.count, $0.baseAddress!)
    }
    let batch = flx4.capture(UnsafePointer(list), binding: binding, openedAt: 1)!
    need(batch.messages.count == 1 && flx4.mayPublish(batch), "pre-claim witness is live")
    let input: Wire = ["path": a[3], "localFileAuthorized": true, "baseRate": 1.0, "sourceId": 19, "generation": 5]
    let prepared = try dispatch("prepare", input).get()
    let token = prepared["token"] as! String
    let leased: Wire = ["token": token]
    need(loads == 1 && calls(0) == 0 && calls(1) == 0 && flx4.mayPublish(batch), "prepare did not claim or start")
    let activate = leased.merging(["sourceFrame": 0.0]) { x, _ in x }
    let activation = dispatch("activate", activate, pump: true)
    if mode == "activation-refused" {
      let claimed = !flx4.mayPublish(batch)
      let opened = calls(0), started = calls(1)
      let closed = try dispatch("close", leased).get()
      let replay = try dispatch("close", leased).get()
      need(closed["token"] as? String == token && closed["drained"] as? Bool == true &&
           NSDictionary(dictionary: closed).isEqual(to: replay) && reset() == 0, "exact drain and replay")
      need(error(activation)?.code == "activation_refused" && error(activation)?.token == token &&
           !claimed && opened == 0 && started == 0 && calls(3) == 0,
           "default never claims or opens output; got \(show(activation)) claim=\(claimed) open/start=\(opened)/\(started)")
      print("PASS \(mode)")
      return
    }
    let epoch = number(try activation.get(), "outputEpoch")
    need(!flx4.mayPublish(batch) && calls(0) == 1 && calls(1) == 1, "explicit fake claim/open/start")
    guard let tmp = ProcessInfo.processInfo.environment["TMPDIR"], tmp.hasPrefix("/") else {
      fatalError("set TMPDIR to an absolute private scratch directory")
    }
    let dir = URL(fileURLWithPath: tmp, isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let bURL = dir.appendingPathComponent("peer.wav")
    try makePeerWAV(bURL)
    let bID = Driver.DeckBSource(source: 31, generation: 7)
    func wire(_ id: Driver.DeckBSource) -> Wire {
      ["token": token, "sourceId": Int64(id.source), "generation": Int64(id.generation)]
    }
    let bWire = wire(bID)
    let pWire: Wire = ["token": token, "slot": "B"]
    func typed(_ request: Driver.DeckBRequest) throws -> Driver.DeckBReceipt { try runner!.deckB(token, request) }
    func typedStage(_ id: Driver.DeckBSource) throws -> Driver.DeckBReceipt { try typed(.stage(id, bURL, 1, NSObject())) }
    func wireStage(_ fields: Wire) -> Reply {
      dispatch("deckBStage", fields.merging(["path": bURL.path, "localFileAuthorized": true, "baseRate": 1.0]) { x, _ in x })
    }
    func configure(_ id: Driver.DeckBSource, throughWire: Bool) throws -> Int64 {
      if throughWire {
        let staged = try wireStage(wire(id)).get()
        need(status(staged) == "staged", "wire stage accepted")
        try wait("wire prime") { try status(dispatch("deckBObserve", wire(id)).get()) == "primed" }
        let commit = try dispatch("deckBCommit", wire(id)).get()
        need(status(commit) == "submitted", "wire commit accepted")
        tick()
        let cursor = try dispatch("deckBObserve", wire(id)).get()
        let seq = number(commit, "sequence")
        need(status(cursor) == "cursor" && cursor["ready"] as? Bool == true && number(cursor, "assignmentSequence") == seq &&
             number(cursor, "traversalRevision") == seq && cursor["playing"] as? Bool == false, "wire B starts exact ready and paused")
        return seq
      }
      guard case .staged = try typedStage(id) else { fatalError("typed stage") }
      try wait("typed prime") { if case .primed = try typed(.observe(id)) { return true }; return false }
      guard case .submitted(let seq) = try typed(.commit(id)) else { fatalError("typed commit") }
      tick()
      guard case .cursor(let cursor) = try typed(.observe(id)) else { fatalError("typed cursor") }
      need(cursor.ready && !cursor.playing && cursor.source == id && cursor.assignmentSequence == seq && cursor.traversal == seq,
           "typed B starts exact ready and paused")
      return Int64(seq)
    }
    func typedControl(_ action: Driver.DeckBControl) throws -> Int64 {
      guard case .submitted(let seq) = try typed(.control(bID, action)) else { fatalError("typed B control not submitted") }
      return Int64(seq)
    }
    func expectPlayback(_ playing: Bool, _ traversal: Int64, _ assignment: Int64, _ sequence: Int64) throws {
      let cursor = try dispatch("deckBObserve", bWire).get()
      need(status(cursor) == "cursor" && cursor["playing"] as? Bool == playing &&
           number(cursor, "assignmentSequence") == assignment && number(cursor, "structuralSequence") >= sequence &&
           number(cursor, "traversalRevision") == traversal, "same assignment, exact post-block traversal and motion")
    }
    func finish() throws {
      let closed = try dispatch("close", leased).get()
      need(closed["drained"] as? Bool == true && loads == 1 && calls(3) == 1 && reset() == 0, "exactly one close, fake owner drained")
      runner!.shutdown(); runner = nil
      wait("coordinator deallocated") { weakRunner == nil }
    }
    var pass = true
    if mode.hasPrefix("range-") {
      let bad = UInt64(Int64.max) + 1
      let field = mode.contains("generation") ? "generation" : "sourceId"
      let badID = field == "generation" ? Driver.DeckBSource(source: 31, generation: bad) : Driver.DeckBSource(source: bad, generation: 7)
      let malformed = wire(bID).merging([field: NSNumber(value: bad)]) { _, y in y }
      need(error(wireStage(malformed))?.code == "invalid_arguments" && locked { stages.isEmpty }, "wire parser rejects overflow before C")
      for zero in [Driver.DeckBSource(source: 0, generation: 7), Driver.DeckBSource(source: 31, generation: 0)] {
        do { _ = try typedStage(zero); need(false, "zero must not stage") }
        catch let e as SignedQueueError { need(e.code == "invalid_arguments" && locked { stages.isEmpty }, "zero refused before C") }
      }
      let maxID = Driver.DeckBSource(source: UInt64(Int64.max), generation: UInt64(Int64.max))
      do {
        let receipt = try typedStage(badID)
        if case .staged = receipt { print("WITNESS typed oversized \(field) adopted; native stages=\(locked { stages })") }
        else { print("WITNESS typed oversized \(field) unexpected receipt \(receipt)") }
        pass = false
      } catch let e as SignedQueueError {
        need(e.code == "invalid_arguments" && locked { stages.isEmpty }, "typed overflow refuses before C")
        let before = try dispatch("mixerState", leased).get()
        need(status(before) == "ready" && number(before["slotB"] as! Wire, "generation") == 0, "vacancy unchanged after refused stage")
        let seq = try configure(maxID, throughWire: false)
        let assigned = try dispatch("mixerState", leased).get()["slotB"] as! Wire
        need(number(assigned, "sourceId") == Int64.max && number(assigned, "generation") == Int64.max, "maximum exact assigned key")
        let det = try dispatch("deckBDetach", wire(maxID)).get()
        need(status(det) == "submitted" && number(det, "sequence") > seq, "exact max wire key detaches")
        tick()
        try wait("max generation exact worker drain") { try status(dispatch("deckBObserve", wire(maxID)).get()) == "drained" }
        let vacancy = try dispatch("mixerState", leased).get()["slotB"] as! Wire
        need(number(vacancy, "sourceId") == 0 && number(vacancy, "generation") == Int64.max && locked { stages.count == 1 },
             "maximum exact vacancy tombstone; overflow didn't poison admission")
        print("WITNESS \(field) max+1 refused pre-C; Int64.max committed and drained with exact tombstone")
      }
    } else {
      let assignment = try configure(bID, throughWire: true)
      if mode == "refill-health" {
        _ = try dispatch("play", leased, pump: true).get()
        holdRead(2, bID.source, bID.generation)
        let target = Double(SQ_TRANSPORT_FILE_PAGE_FRAMES) * 5 + 0.25
        let seek = try typedControl(.seekPaused(target))
        tick()
        let buffering = try dispatch("deckBObserve", bWire).get()
        wait("real B decoder held on requested nonresident refill") { enteredRead() == 2 }
        let bufferFile = locked { file! }
        need(status(buffering) == "cursor" && buffering["ready"] as? Bool == false && number(buffering, "traversalRevision") == seek &&
             buffering["sourceFrame"] as? Double == target && bufferFile.phase == SQ_TRANSPORT_FILE_BUFFERING &&
             bufferFile.decoder_status == 0 && bufferFile.assignment_sequence == UInt64(assignment), "actual healthy B buffering")
        let methods = ["loopState", "hotCueState"]
        for method in methods {
          // Healthy buffering still exposes the exact performance key: this
          // projection is not a claim that every possible target is resident.
          let healthy = try dispatch(method, pWire).get()
          need(status(healthy) == "ready" && number(healthy, "traversalRevision") == seek, "\(method) preserves healthy buffering semantics")
        }
        let beforeA = try dispatch("snapshot", leased).get()
        need(truncate(bURL.path, 44) == 0, "truncate owned fixture while real refill read is held")
        holdRead(0, 0, 0)
        var observed: SignedQueueError?
        wait("terminal decoder failure on original assignment") {
          observed = error(dispatch("deckBObserve", bWire))
          if observed?.code != "decode_failed" { return false }
          tick()
          return true
        }
        let failed = locked { file! }
        need(failed.phase == SQ_TRANSPORT_FILE_FAILED && failed.source_id == bID.source && failed.generation == bID.generation &&
             failed.assignment_sequence == UInt64(assignment) && failed.decoder_status != 0 &&
             failed.decoder_status == observed?.decoderStatus, "real FAILED phase and decoder status on same assignment")
        for method in methods {
          let now = dispatch(method, pWire)
          let e = error(now)
          let matched = e?.code == "decode_failed" && e?.decoderStatus == failed.decoder_status && e?.token == token &&
            number(e!.details, "decoderStatus") == Int64(failed.decoder_status)
          print("WITNESS \(method) healthy=ready; after FAILED/status=\(failed.decoder_status) response=\(show(now))")
          pass = pass && matched
        }
        tick(8)
        let afterA = try dispatch("snapshot", leased).get()
        need(afterA["playing"] as? Bool == true && (afterA["sourceFrame"] as! Double) > (beforeA["sourceFrame"] as! Double) &&
             number(afterA, "generation") == 5, "A keeps playing independently")
      } else {
        let pause = mode == "cue-pause"
        if pause {
          let play = try typedControl(.play)
          tick()
          try expectPlayback(true, assignment, assignment, play)
        }
        let old = try dispatch("deckBObserve", bWire).get()
        let beforeJump = number(old, "traversalRevision")
        let method = pause ? "deckBPause" : "deckBPlay"
        let operation = UInt32(pause ? SQ_TRANSPORT_PAUSE : SQ_TRANSPORT_PLAY)
        let cue = pWire.merging(["outputEpoch": epoch, "sourceId": 31, "generation": 7,
                                 "traversalRevision": beforeJump, "targetFrame": 12.25]) { x, _ in x }
        let admitted = try dispatch("hotCueSubmit", cue).get()
        need(status(admitted) == "submitted", "real cue entered the FIFO")
        let afterJump = number(admitted, "sequence")
        need(afterJump > beforeJump, "successor traversal differs")
        let before = locked { controls.count }
        locked { raceOperation = operation }
        let raced = dispatch(method, bWire)
        let atCEntry = locked { raceRead }
        if let atCEntry {
          need(Int64(atCEntry.traversal_revision) == afterJump && Int64(atCEntry.completed_structural_sequence) >= afterJump,
               "callback completed new traversal between Runner poll and real C control")
        }
        locked { raceOperation = nil }
        tick()
        let afterObservation = try dispatch("deckBObserve", bWire).get()
        need(number(afterObservation, "traversalRevision") == afterJump, "published successor observation")
        // A fresh caller and a caller replaying the old intent have identical
        // envelopes. Neither may reach native even after the cue is settled.
        let oldIntent = dispatch(method, bWire)
        let freshIntent = dispatch(method, wire(bID))
        let delta = locked { Array(controls.dropFirst(before)) }
        let refusal = [raced, oldIntent, freshIntent].allSatisfy {
          error($0)?.code == "unavailable" && error($0)?.token == token
        }
        print("WITNESS \(method) old=\(beforeJump) new=\(afterJump) early=\(show(raced)) old=\(show(oldIntent)) fresh=\(show(freshIntent)) nativeCalls=\(delta.count)")
        pass = refusal && delta.isEmpty
        tick()
        if pass {
          try expectPlayback(pause, afterJump, assignment, afterJump)
          // The internal, no-HAL typed seam still provides ordinary transport
          // controls to the fixtures. It is not an observed-traversal wire.
          let change = try typedControl(pause ? .pause : .play)
          tick()
          try expectPlayback(!pause, afterJump, assignment, change)
        }
        let applied = try dispatch("hotCueObserve", cue.merging(["sequence": afterJump]) { x, _ in x }).get()
        need(status(applied) == "applied" && number(applied, "traversalRevision") == afterJump &&
             number(applied, "sequence") == afterJump, "exact native Hot Cue receipt applied")
      }
    }
    try finish()
    need(pass, "review invariant \(mode)")
    print("PASS \(mode)")
  }
}
