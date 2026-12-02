// Standalone dispatcher regression; run only with the no-HAL native fixture image.
// From client/macos, compile with:
// swiftc -D SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS -I ../native/mix_renderer/include \
//   -import-objc-header Runner/FLX4TransportABI.h Runner/FLX4TransportControl.swift \
//   Runner/SignedQueueTransport.swift tests/signed_queue_dispatch_regressions.swift -o <scratch>/dispatch
// Run: dispatch <case> <fake bundle> <primable PCM WAV>. For manual-pick-a/b,
// pass the directory captured by SOUNDQ_MANUAL_PICK_BRIDGE instead of a WAV.
// Use a private TMPDIR and a fake-only bundle.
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
private var sample: (@convention(c) (UInt32) -> Float)!
private let instrumentation = NSLock()
private func locked<T>(_ action: () -> T) -> T { instrumentation.lock(); defer { instrumentation.unlock() }; return action() }
private var stages = [(source: UInt64, generation: UInt64, result: UInt32)]()
private var controls = [(operation: UInt32, result: UInt32, sequence: UInt64)]()
private var file: sq_transport_file_state_v1?
private var raceOperation: UInt32?
private var raceRead: sq_transport_snapshot_v1?
private var pair: sq_transport_snapshot_v2?
private var playbackCalls = [(command: sq_transport_play_pause_command_v1, result: sq_transport_result, sequence: UInt64)]()
private var beforePlayback: ((OpaquePointer, UInt64, sq_transport_play_pause_command_v1) -> Void)?
private var busyAfterBadState = false
private var refuseNextPoll = false
private var busyFollowUps = 0
// Set once after creation, before entering any native callback.
private var ownedScratch: URL?

private func removeOwnedScratch() {
  if let ownedScratch { try? FileManager.default.removeItem(at: ownedScratch) }
}

private func need(_ condition: Bool, _ message: String, line: Int = #line) {
  if !condition {
    FileHandle.standardError.write(Data("FAIL \(line): \(message)\n".utf8))
    // Native callbacks cannot throw to unwind the main scope.
    removeOwnedScratch()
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
    // The C snapshot read can be BUSY during callback publication. Inject
    // only that read result, after a witnessed real BAD_STATE submission.
    if locked({
      guard refuseNextPoll else { return false }
      refuseNextPoll = false
      busyFollowUps += 1
      return true
    }) { return sq_transport_result(SQ_TRANSPORT_BUSY) }
    let result = native.twoSlot!.poll(h, owner, out)
    if result == SQ_TRANSPORT_OK { locked { pair = out.pointee; file = out.pointee.slots.1.file } }
    return result
  })
  var wrapped = API(image: api.image, create: api.create, attach: api.attach, poll: api.poll, detach: api.detach,
    openPaused: api.openPaused, startOutput: api.startOutput, control: api.control, snapshot: api.snapshot,
    close: api.close, terminalClose: api.terminalClose, vacantClose: api.vacantClose, twoSlot: v2,
    mixer: api.mixer, headphoneRoute: api.headphoneRoute, manualLoop: api.manualLoop, hotCue: api.hotCue,
    replacement: api.replacement, vacantReplacement: api.vacantReplacement)
  if api.playPause != nil {
    wrapped.playPause = { host, owner, command, sequence in
      let before = locked { let f = beforePlayback; beforePlayback = nil; return f }
      before?(host, owner, command.pointee)
      let result = native.playPause!(host, owner, command, sequence)
      locked {
        playbackCalls.append((command.pointee, result, sequence.pointee))
        if busyAfterBadState && result == SQ_TRANSPORT_BAD_STATE { refuseNextPoll = true }
        busyAfterBadState = false
      }
      return result
    }
  }
  return wrapped
}

private func pcm(_ peer: Bool, _ frame: Int, _ channel: Int) -> Int {
  let n = frame % 61
  if peer { return channel == 0 ? -2100 + 13 * n : 4100 - 9 * n }
  return channel == 0 ? 3000 + 7 * n : -1200 + 19 * n
}

private func makeWAV(_ url: URL, frames: Int, peer: Bool) throws {
  // Stereo PCM16, long enough for a real nonresident seek during the test.
  let bytes = frames * 4
  var data = Data()
  func tag(_ value: String) { data.append(contentsOf: value.utf8) }
  func u32(_ value: Int) {
    for shift in [0, 8, 16, 24] { data.append(UInt8(truncatingIfNeeded: value >> shift)) }
  }
  tag("RIFF"); u32(36 + bytes); tag("WAVEfmt "); u32(16)
  u32(0x0002_0001); u32(48_000); u32(48_000 * 4); u32(0x0010_0004)
  tag("data"); u32(bytes)
  for frame in 0..<frames {
    for channel in 0..<2 {
      let code = pcm(peer, frame, channel)
      data.append(UInt8(truncatingIfNeeded: code))
      data.append(UInt8(truncatingIfNeeded: code >> 8))
    }
  }
  try data.write(to: url)
}

// Independent decoder for the mounted fixture's canonical stereo PCM16 WAV.
private struct ManualPickPCM {
  let bytes: [UInt8]
  let rate: Int, frames: Int

  init(_ url: URL) throws {
    let data = [UInt8](try Data(contentsOf: url))
    need(data.count >= 44, "PCM16 header exists")
    func le(_ offset: Int, _ count: Int) -> Int {
      (0..<count).reduce(0) { $0 | (Int(data[offset+$1]) << (8*$1)) }
    }
    need(String(decoding: data[0..<4], as: UTF8.self) == "RIFF" &&
         String(decoding: data[8..<16], as: UTF8.self) == "WAVEfmt " &&
         String(decoding: data[36..<40], as: UTF8.self) == "data" &&
         le(16, 4) == 16 && le(20, 2) == 1 && le(22, 2) == 2 && le(34, 2) == 16 &&
         le(4, 4) == data.count - 8 && le(40, 4) == data.count - 44 && (data.count - 44) % 4 == 0,
         "exact stereo PCM16 extent")
    bytes = data; rate = le(24, 4); frames = le(40, 4) / 4
    need(rate == 24_000 || rate == 48_000, "exact fixture sample rate")
  }

  func sample(_ frame: Double, _ channel: Int) -> Float {
    func code(_ f: Int) -> Float {
      need(f >= 0 && f < frames, "PCM oracle frame in file")
      let offset = 44 + f*4 + channel*2
      return Float(Int16(bitPattern: UInt16(bytes[offset]) | UInt16(bytes[offset+1]) << 8)) / 32768
    }
    let floor = Int(frame)
    let fraction = Float(frame - Double(floor))
    return code(floor) + fraction * (code(floor+1) - code(floor))
  }
}

@main private enum SignedQueueDispatchRegressions {
  static func main() throws {
    setbuf(stdout, nil)
    let a = CommandLine.arguments
    let modes = ["activation-refused", "refill-health", "range-source", "range-generation", "cue-play", "cue-pause",
                 "keyed-play-pause", "keyed-stale-play", "keyed-stale-pause", "keyed-eof", "keyed-eof-busy",
                 "keyed-native-refused", "keyed-unavailable", "dry-eq", "dry-eq-legacy",
                 "manual-pick-a", "manual-pick-b"]
    need(a.count == 4 && modes.contains(a[1]), "known case, no-HAL bundle and A WAV arguments")
    let mode = a[1]
    let keyed = mode.hasPrefix("keyed-")
    let eqCase = mode.hasPrefix("dry-eq")
    let manualPick = mode.hasPrefix("manual-pick-")
    let fixture = URL(fileURLWithPath: a[3], isDirectory: true)
    let pickSlot = mode == "manual-pick-a" ? "a" : "b"
    let incumbentURL = fixture.appendingPathComponent("\(pickSlot)-incumbent.wav")
    guard let tmp = ProcessInfo.processInfo.environment["TMPDIR"], tmp.hasPrefix("/") else {
      fatalError("set TMPDIR to an absolute private scratch directory")
    }
    let dir = URL(fileURLWithPath: tmp, isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    ownedScratch = dir
    defer { removeOwnedScratch() }
    let aURL = dir.appendingPathComponent("primary.wav")
    let bURL = manualPick ? fixture.appendingPathComponent("a-peer.wav") : dir.appendingPathComponent("peer.wav")
    let peerFrames = 96
    if keyed || eqCase { try makeWAV(aURL, frames: eqCase ? 32_768 : 4096, peer: false) }
    if mode != "activation-refused" && !manualPick {
      try makeWAV(bURL, frames: eqCase ? 32_768 : keyed ? peerFrames : Int(SQ_TRANSPORT_FILE_PAGE_FRAMES) * 7, peer: true)
    }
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
      sample = hook("sq_ffi_test_raw_sample", (@convention(c) (UInt32) -> Float).self)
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
    var input: Wire = ["path": manualPick ? incumbentURL.path : keyed || eqCase ? aURL.path : a[3],
      "localFileAuthorized": true, "baseRate": 1.0, "sourceId": 19, "generation": 5]
    let prepareRequestId = "9C55B61C-3A84-4902-99FD-4EAA0A000618"
    if eqCase { input["prepareRequestId"] = prepareRequestId }
    let prepared = try dispatch("prepare", input).get()
    if eqCase {
      need(prepared["prepareRequestId"] as? String == prepareRequestId &&
        number(prepared, "sourceId") == 19 && number(prepared, "generation") == 5 &&
        prepared["mixerEqVersion"] == nil, "exact Prepare receipt does not advertise EQ before activation")
    }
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
    if manualPick {
      let receipt = try JSONSerialization.jsonObject(with:
        Data(contentsOf: fixture.appendingPathComponent("\(pickSlot)-wire.json"))) as! Wire
      let pickedURL = fixture.appendingPathComponent("\(pickSlot)-picked.wav")
      let picked = try ManualPickPCM(pickedURL), incumbent = try ManualPickPCM(incumbentURL)
      var stage = receipt["stage"] as! Wire
      stage["token"] = token
      stage["path"] = pickedURL.path
      let identity = stage.filter { ["token", "sourceId", "generation"].contains($0.key) }
      _ = try dispatch("play", leased, pump: true).get()
      var checked = 0
      func compare(_ aPCM: ManualPickPCM?, _ aFrame: Double, _ bPCM: ManualPickPCM?, _ bFrame: Double) {
        tick(16)
        for i in 0..<16 { for ch in 0..<2 {
          let x = aPCM.map { $0.sample(aFrame + Double(i * $0.rate) / 48000, ch) } ?? 0
          let y = bPCM.map { $0.sample(bFrame + Double(i * $0.rate) / 48000, ch) } ?? 0
          let expected = x + y
          let actual = sample(UInt32(i*2+ch))
          need(actual.bitPattern == expected.bitPattern,
               "\(pickSlot) exact stereo frame \(i)/\(ch): \(actual.bitPattern) vs \(expected.bitPattern)")
          checked += 1
        } }
      }
      if pickSlot == "b" {
        need(status(try dispatch("deckBStage", stage).get()) == "staged", "mounted B Stage admitted")
        try wait("mounted B PRIMED exact extent") {
          let observed = try dispatch("deckBObserve", identity).get()
          return status(observed) == "primed" && number(observed, "sourceRateHz") == Int64(picked.rate) &&
            number(observed, "sourceFrames") == Int64(picked.frames)
        }
        let commit = try dispatch("deckBCommit", identity).get()
        need(status(commit) == "submitted", "B exact Commit")
        let seq = number(commit, "sequence")
        let before = try dispatch("deckBObserve", identity).get()
        need(status(before) == "committing", "no B READY before returned block")
        let aStart = locked { pair!.slots.0.transport.source_frame }
        compare(incumbent, aStart, nil, 0)
        let ready = try dispatch("deckBObserve", identity).get()
        need(status(ready) == "cursor" && ready["playing"] as? Bool == false && ready["ready"] as? Bool == true &&
             ready["sourceFrame"] as? Double == 0 && number(ready, "assignmentSequence") == seq &&
             number(ready, "structuralSequence") >= seq && number(ready, "traversalRevision") == seq,
             "exact decoded B already installed but paused at zero")
        var play = receipt["play"] as! Wire
        play["token"] = token
        need(number(play, "traversalRevision") == seq && number(play, "outputEpoch") == epoch,
             "same captured mounted Play key")
        var wrong = play
        wrong["generation"] = number(play, "generation") + 1
        need(error(dispatch("deckBPlay", wrong))?.code == "stale_source", "foreign generation refused")
        let submitted = try dispatch("deckBPlay", play).get()
        need(status(submitted) == "submitted", "captured B Play enters FIFO")
        let playStart = locked { pair!.slots.0.transport.source_frame }
        compare(incumbent, playStart, picked, 0)
        let playing = try dispatch("deckBObserve", identity).get()
        need(playing["playing"] as? Bool == true && playing["sourceFrame"] as? Double == 16 &&
             number(playing, "structuralSequence") >= number(submitted, "sequence"), "keyed B Play ACK")
        let detach = try dispatch("deckBDetach", identity).get()
        need(status(detach) == "submitted" && number(detach, "sequence") > number(submitted, "sequence"), "captured B unassign")
        let pending = try dispatch("deckBObserve", identity).get()
        need(status(pending) == "draining" && number(pending, "sequence") == number(detach, "sequence"), "same unassign pending")
        var next = stage
        next["generation"] = number(stage, "generation") + 1
        need(error(dispatch("deckBStage", next))?.code == "occupied", "no B Stage before exact join")
        tick()
        try wait("exact B worker joined") { try status(dispatch("deckBObserve", identity).get()) == "drained" }
        need(status(try dispatch("deckBStage", next).get()) == "staged", "successor B can stage after worker join")
      } else {
        let peer = try ManualPickPCM(bURL)
        let b = Driver.DeckBSource(source: UInt64(number(stage, "peerSourceId")), generation: UInt64(number(stage, "peerGeneration")))
        let bKey = wire(b)
        let assignment = try configure(b, throughWire: true)
        let bPlay = try dispatch("deckBPlay", bKey.merging(["outputEpoch": epoch, "traversalRevision": assignment]) { l, _ in l }).get()
        need(status(bPlay) == "submitted", "captured B begins from explicit keyed Play")
        let beforeA = locked { pair!.slots.0.transport.source_frame }
        compare(incumbent, beforeA, peer, 0)
        var bCursor: Wire = [:]
        try wait("accepted B Play and stable peer revision") {
          bCursor = try dispatch("deckBObserve", bKey).get()
          return bCursor["playing"] as? Bool == true && number(bCursor, "primaryPeerRevision") > 0
        }
        need(number(stage, "outputEpoch") == epoch && number(stage, "peerTraversal") == assignment &&
             number(stage, "peerRevision") == number(bCursor, "primaryPeerRevision"),
             "same captured B traversal and revision (native: \(bCursor))")
        var wrong = stage
        wrong["peerRevision"] = number(stage, "peerRevision") + 1
        need(status(try dispatch("primaryStage", wrong).get()) == "pending", "wrong B revision cannot stage A")
        need(status(try dispatch("primaryStage", stage).get()) == "staged", "mounted occupied A Stage admitted")
        let admission = stage.filter { !["path", "localFileAuthorized", "baseRate"].contains($0.key) }
        try wait("mounted A PRIMED exact extent") {
          let read = try dispatch("primaryObserve", admission).get()
          return status(read) == "primed" && number(read, "sourceRateHz") == Int64(picked.rate) &&
            number(read, "sourceFrames") == Int64(picked.frames)
        }
        let commit = try dispatch("primaryCommit", admission).get()
        let sequence = number(commit, "sequence")
        need(status(commit) == "submitted", "manual A exact Commit")
        let pre = try dispatch("primaryObserve", admission).get()
        need(status(pre) == "committing", "A not READY before callback")
        let bStart = bCursor["sourceFrame"] as! Double
        compare(nil, 0, peer, bStart)
        try wait("paused-zero A with exact outgoing join") {
          let read = try dispatch("primaryObserve", admission).get()
          return status(read) == "ready" && read["outgoingDrained"] as? Bool == true &&
            read["sourceFrame"] as? Double == 0 && read["playing"] as? Bool == false &&
            number(read, "sequence") == sequence && number(read, "traversalRevision") == sequence &&
            number(read, "assignmentSequence") == sequence
        }
        let aKey = identity.merging(["outputEpoch": epoch]) { l, _ in l }
        var staleA = aKey
        staleA["sourceId"] = number(admission, "incumbentSourceId")
        staleA["generation"] = number(admission, "incumbentGeneration")
        need(error(dispatch("primaryPlay", staleA))?.code == "stale_source", "old A cannot rebase")
        var reply: Reply?
        let oldControlCount = locked { controls.count }
        need(runner!.handle("primaryPlay", aKey) { reply = $0 }, "explicit keyed A Play")
        // The v1 driver may poll/submit on its timer; wait until the accepted
        // structural sequence is observable, without rendering a sample.
        try wait("A Play enters FIFO") {
          _ = try dispatch("deckBObserve", bKey).get()
          return locked { pair!.slots.0.transport.accepted_structural_sequence > UInt64(sequence) }
        }
        need(reply == nil && locked { controls.count == oldControlCount }, "admission is not a Play ACK or a B mutation")
        compare(picked, 0, peer, bStart + 16 * Double(peer.rate) / 48000)
        wait("post-block A wire Play ACK") { reply != nil }
        let played = try reply!.get()
        let finalB = try dispatch("deckBObserve", bKey).get()
        need(played["playing"] as? Bool == true && number(played, "traversalRevision") == sequence &&
             finalB["playing"] as? Bool == true && number(finalB, "traversalRevision") == assignment &&
             finalB["sourceFrame"] as? Double == bStart + 32 * Double(peer.rate) / 48000,
             "one explicit A Play and unchanged advancing B")
      }
      try finish()
      print("PASS \(mode): \(checked) exact stereo values, exact Stage, paused READY, keyed Play, worker join, one close")
      return
    }
    if eqCase {
      let supported = mode == "dry-eq"
      need((native.mixer?.eqSubmit != nil) == supported, "exact optional export")
      let activationWire = try activation.get()
      need(activationWire["prepareRequestId"] == nil &&
        activationWire["mixerEqVersion"] as? Int == (supported ? 1 : nil), "activation advertises only the real export")
      _ = try dispatch("play", leased, pump: true).get()
      let aKey: [String: Int64] = ["sourceId": 19, "generation": 5]
      let bKey: [String: Int64] = ["sourceId": 31, "generation": 7]
      func checkState(_ occupied: Bool) throws {
        let state = try dispatch("mixerState", leased).get()
        let peer = state["slotB"] as? [String: Int64]
        need(status(state) == "ready" && number(state, "outputEpoch") == epoch &&
             state["slotA"] as? [String: Int64] == aKey &&
             peer == (occupied ? bKey : ["sourceId": 0, "generation": 0]) &&
             state["mixerEqVersion"] as? Int == (supported ? 1 : nil), "exact discovered epoch and strip keys")
      }
      func submitStrip(_ side: String, _ op: String, _ value: Double) throws -> Wire {
        try dispatch("mixerSubmit", ["token": token, "outputEpoch": epoch, "operation": op,
          "slot": side, "slot\(side)": side == "A" ? aKey : bKey, "value": value]).get()
      }
      func observeMixer(_ admission: Wire) throws -> Wire {
        try dispatch("mixerObserve", ["token": token, "outputEpoch": epoch,
          "sequence": number(admission, "sequence")]).get()
      }
      func confirmed(_ admission: Wire) throws {
        let got = try observeMixer(admission)
        need(status(got) == "applied" && got["token"] as? String == token &&
             number(got, "outputEpoch") == epoch && number(got, "sequence") == number(admission, "sequence") &&
             number(got, "structuralSequence") >= number(admission, "sequence"), "post-block exact receipt")
      }
      func apply(_ side: String, _ op: String, _ target: Double, held: Bool = false) throws {
        let admission = try submitStrip(side, op, target)
        need(status(admission) == "submitted", "one mixer admission for \(side) \(op)")
        let pending = try observeMixer(admission)
        need(status(pending) == "pending", "no receipt before the callback")
        if held {
          typealias Hold = @convention(c) (UInt32, UInt32) -> Int32
          typealias Release = @convention(c) () -> Void
          let hold = unsafeBitCast(dlsym(native.image.handle, "sq_ffi_test_hold_signed")!, to: Hold.self)
          let release = unsafeBitCast(dlsym(native.image.handle, "sq_ffi_test_finish_block")!, to: Release.self)
          need(hold(32, 3) == 0, "real block published its snapshot before ACK")
          let mid = try observeMixer(admission)
          release()
          need(status(mid) == "pending", "staged snapshot is not an ACK")
        } else {
          tick(32)
        }
        try confirmed(admission)
      }
      var pcmFrames = 0
      func cursorPair() throws -> sq_transport_snapshot_v2 {
        let state = try dispatch("mixerState", leased).get()
        need(status(state) == "ready", "cursor sample from current device poll")
        return locked { pair! }
      }
      func settleTone() { for _ in 0..<2 { tick(256) } }
      // Independent direct-form bilinear transform of two first-order
      // sections. Use a long warm-up from the known stereo source rather
      // than importing the renderer's TPT implementation or state.
      func swept(_ peer: Bool, _ high: Bool, _ start: Int, _ count: Int, _ channel: Int) -> [Float] {
        need(start >= 2048, "the settled oracle has a full input history")
        let g = tan(Double.pi * (high ? 8_000 : 70) / 48_000)
        let b = (high ? 1 : g) / (1 + g), feedback = (1 - g) / (1 + g)
        var x1 = 0.0, y1 = 0.0, y2 = 0.0
        return (start - 2048 ..< start + count).compactMap { index in
          let x = Double(pcm(peer, index, channel)) / 32768
          let y = b * (x + (high ? -x1 : x1)) + feedback * y1
          let z = b * (y + (high ? -y1 : y1)) + feedback * y2
          (x1, y1, y2) = (x, y, z)
          return index < start ? nil : Float(z)
        }
      }
      func compare(_ peer: Bool, _ count: Int = 128, filter: (peer: Bool, high: Bool)? = nil) throws -> Double {
        let before = try cursorPair()
        let aStart = Int(before.slots.0.transport.source_frame)
        let bStart = Int(before.slots.1.transport.source_frame)
        let expectedFilter = filter.map { strip in
          (peer: strip.peer, samples: (0..<2).map { swept(strip.peer, strip.high, strip.peer ? bStart : aStart, count, $0) })
        }
        tick(UInt32(count))
        var sum = 0.0
        for i in 0..<count {
          for channel in 0..<2 {
            let rawA = Float(pcm(false, aStart+i, channel)) / 32768
            let rawB = peer ? Float(pcm(true, bStart+i, channel)) / 32768 : 0
            let expected = expectedFilter.map { $0.samples[channel][i] + ($0.peer ? rawA : rawB) } ?? (rawA + rawB)
            let actual = sample(UInt32(2*i+channel))
            need(actual.isFinite, "finite returned PCM")
            let delta = Double(actual - expected)
            if expectedFilter != nil { need(abs(delta) < 1e-7, "each returned sample matches the selected strip plus its dry peer") }
            sum += delta * delta
            if delta == 0 { need(actual.bitPattern == expected.bitPattern, "bit exact nonzero dry PCM") }
          }
        }
        let after = try cursorPair()
        need(Int(after.slots.0.transport.source_frame) == aStart + count, "A cursor advances exactly once")
        if peer {
          need(Int(after.slots.1.transport.source_frame) == bStart + count, "B cursor advances exactly once")
        }
        pcmFrames += count
        return sqrt(sum / Double(2*count))
      }
      try checkState(false)
      let beforeUnsupported = try cursorPair()
      let invalidGain = dispatch("mixerSubmit", ["token": token, "outputEpoch": epoch,
        "operation": "gain", "slot": "A", "slotA": aKey, "value": 1.0])
      need(error(invalidGain)?.code == "invalid_arguments", "unsupported Gain never reaches the mixer")
      let afterUnsupported = try cursorPair()
      need(beforeUnsupported.slots.0.transport.accepted_structural_sequence == afterUnsupported.slots.0.transport.accepted_structural_sequence &&
           beforeUnsupported.slots.0.transport.completed_structural_sequence == afterUnsupported.slots.0.transport.completed_structural_sequence,
           "Gain leaves both frontiers unchanged")
      let dryA = try compare(false)
      need(dryA == 0, "old and new A start bit exact")
      if supported {
        try apply("A", "eqLow", 6, held: true)
        settleTone()
        let lowError = try compare(false)
        need(lowError > 0.04, "A low shelf shapes DC and bass")
        try apply("A", "eqLow", 0)
      } else {
        let refusal = try submitStrip("A", "eqLow", 6)
        need(status(refusal) == "unavailable" && refusal["sequence"] == nil, "old dylib refuses without admission")
      }
      // Both images retain the v1 filter and fader through the same dispatcher.
      try apply("A", "filter", 0)
      try apply("A", "fader", 1)
      let assignment = try configure(bID, throughWire: true)
      try checkState(true)
      let play = try dispatch("deckBPlay", bWire.merging(["outputEpoch": epoch, "traversalRevision": assignment]) { x, _ in x }).get()
      need(status(play) == "submitted", "EQ/discovery did not play B")
      settleTone()
      let dryBoth = try compare(true)
      need(dryBoth == 0, "exact nonzero A+B at flat, both images")
      let beforeStale = try cursorPair()
      let stale = dispatch("mixerSubmit", ["token": token, "outputEpoch": epoch,
        "operation": "filter", "slot": "B", "slotB": ["sourceId": Int64(31), "generation": Int64(6)], "value": -1.0])
      need(error(stale)?.nativeResult == UInt32(SQ_TRANSPORT_STALE_SOURCE), "same source with old generation is refused")
      let afterStale = try cursorPair()
      need(beforeStale.slots.1.transport.accepted_structural_sequence == afterStale.slots.1.transport.accepted_structural_sequence &&
           beforeStale.slots.1.transport.completed_structural_sequence == afterStale.slots.1.transport.completed_structural_sequence,
           "stale Filter leaves both frontiers unchanged")
      for (side, value) in [("A", -1.0), ("B", 1.0)] {
        try apply(side, "filter", value, held: true)
        for _ in 0..<10 { tick(256) }
        let error = try compare(true, filter: (side == "B", value > 0))
        need(error < 1e-7, "\(side) Filter matches its per-channel poles plus the untouched peer")
        try apply(side, "filter", 0)
        settleTone()
        let dryAgain = try compare(true)
        need(dryAgain == 0, "\(side) Filter returns to bit-exact stereo Dry")
        print("sweep \(side) target=\(value) stereo rms error=\(error); exact dry reset")
      }
      if supported {
        for op in ["eqMid", "eqHigh"] {
          try apply("B", op, -6)
          settleTone()
          let difference = try compare(true)
          need(difference > 0.0002, "B \(op) changes returned stereo")
          print("shape B \(op) rms=\(difference)")
          try apply("B", op, 0)
          settleTone()
          let dryAgain = try compare(true)
          need(dryAgain == 0, "exact neutral after warmed B \(op)")
        }
      }
      try finish()
      print("PASS \(mode) exact keyed stereo, \(pcmFrames) compared frames, one drained endpoint")
      return
    }
    if keyed {
      _ = try dispatch("play", leased, pump: true).get()
      let assignment = try configure(bID, throughWire: true)
      func key(_ traversal: Int64) -> Wire {
        bWire.merging(["outputEpoch": epoch, "traversalRevision": traversal]) { _, right in right }
      }
      func observe() throws -> sq_transport_snapshot_v2 {
        let reply = try dispatch("deckBObserve", bWire).get()
        need(status(reply) == "cursor", "exact wire B cursor")
        return locked { pair! }
      }
      let start = try observe()
      need(start.slots.1.transport.source_frame == 0 && start.slots.1.transport.playing == 0 &&
           start.slots.1.transport.completed_structural_sequence == UInt64(assignment), "B commit ACK remains paused at zero")
      var checkedSamples = 0
      func block(_ frames: Int, bStart: Int? = nil) throws -> sq_transport_snapshot_v2 {
        let a = try observe().slots.0.transport
        tick(UInt32(frames))
        for i in 0..<frames {
          for ch in 0..<2 {
            var value = pcm(false, Int(a.source_frame) + i, ch)
            if let bStart, bStart + i < peerFrames { value += pcm(true, bStart + i, ch) }
            let expected = Float(value) / 32768
            need(sample(UInt32(i * 2 + ch)).bitPattern == expected.bitPattern,
                 "exact returned stereo at A \(a.source_frame)+\(i), B \(String(describing: bStart)) ch \(ch)")
            checkedSamples += 1
          }
        }
        let after = try observe()
        let next = after.slots.0.transport
        need(a.source_id == 19 && a.generation == 5 && next.source_id == a.source_id && next.generation == a.generation &&
             next.traversal_revision == a.traversal_revision && next.output_stream_epoch == a.output_stream_epoch &&
             next.playing == 1 && next.source_frame == a.source_frame + Double(frames), "A PCM and owner are uninterrupted")
        return after
      }
      _ = try block(4)
      func refusal(_ method: String, _ fields: Wire, _ code: String, owned: Bool = true) {
        let reply = dispatch(method, fields)
        need(error(reply)?.code == code && (!owned || error(reply)?.token == token), "\(method) \(code), got \(show(reply))")
      }
      func submit(_ method: String, _ traversal: Int64) throws -> Int64 {
        let reply = try dispatch(method, key(traversal)).get()
        need(status(reply) == "submitted" && reply["token"] as? String == token &&
             number(reply, "sourceId") == 31 && number(reply, "generation") == 7, "on-wire admission \(method)")
        let seq = number(reply, "sequence")
        let hit = locked { playbackCalls.last! }
        need(hit.command.slot == bSlot && Int64(hit.command.output_stream_epoch) == epoch &&
             hit.command.source_id == 31 && hit.command.generation == 7 && Int64(hit.command.traversal_revision) == traversal &&
             hit.command.operation == UInt32(method == "deckBPlay" ? SQ_TRANSPORT_PLAY : SQ_TRANSPORT_PAUSE) &&
             hit.result == SQ_TRANSPORT_OK && hit.sequence == UInt64(seq), "same-image v1 forwarded exactly the captured key")
        return seq
      }
      if mode == "keyed-unavailable" {
        need(native.playPause == nil, "actual predecessor image has no keyed export")
        refusal("deckBPlay", key(assignment), "unavailable")
        refusal("deckBPause", key(assignment), "unavailable")
        try expectPlayback(false, assignment, assignment, assignment)
        _ = try block(8)
      } else if mode == "keyed-play-pause" {
        refusal("deckBPlay", bWire, "unavailable")
        let malformed: [(String, Any)] = [("slot", "A"), ("traversalRevision", true), ("traversalRevision", 0),
                                         ("outputEpoch", UInt64(Int64.max) + 1)]
        for (field, value) in malformed {
          refusal("deckBPlay", key(assignment).merging([field: value]) { _, r in r }, "invalid_arguments", owned: false)
        }
        refusal("deckBPlay", key(assignment).merging(["outputEpoch": epoch + 1]) { _, r in r }, "stale_epoch")
        for field in ["sourceId", "generation"] {
          refusal("deckBPlay", key(assignment).merging([field: 999]) { _, r in r }, "stale_source")
        }
        need(locked { playbackCalls.isEmpty }, "malformed and wrong keys never reach native submit")
        let play = try submit("deckBPlay", assignment)
        let pending = try observe().slots.1.transport
        need(pending.playing == 0 && pending.source_frame == 0 && pending.accepted_structural_sequence == UInt64(play) &&
             pending.completed_structural_sequence == UInt64(assignment), "admission is not audible before callback ACK")
        _ = try block(8, bStart: 0)
        try expectPlayback(true, assignment, assignment, play)
        let pause = try submit("deckBPause", assignment)
        _ = try block(7)
        try expectPlayback(false, assignment, assignment, pause)
        let parked = try observe().slots.1.transport
        need(parked.source_frame == 8 && play + 1 == pause && locked { playbackCalls.count == 2 }, "one deliberate Play and one Pause")
      } else if mode.hasPrefix("keyed-stale-") {
        let pause = mode.hasSuffix("pause")
        if pause { _ = try submit("deckBPlay", assignment); _ = try block(5, bStart: 0) }
        let method = pause ? "deckBPause" : "deckBPlay"
        let cut = locked { playbackCalls.count }
        // Introduce a real structural Hot Cue at the v1 seam after the Runner
        // poll. C, not a fabricated status, must report BUSY on the old key.
        locked {
          beforePlayback = { host, owner, command in
            var cue = sq_transport_hotcue_command_v1(output_stream_epoch: command.output_stream_epoch,
              source_id: command.source_id, generation: command.generation, traversal_revision: command.traversal_revision,
              target_frame: 24, slot: command.slot, reserved: 0)
            var sequence: UInt64 = 0
            need(native.hotCue!.submit(host, owner, &cue, &sequence) == SQ_TRANSPORT_OK && sequence != 0,
                 "real Hot Cue queued between poll and keyed admission")
          }
        }
        let request = key(assignment)
        let busy = try dispatch(method, request).get()
        let hit = locked { playbackCalls.last! }
        need(status(busy) == "pending" && hit.result == SQ_TRANSPORT_BUSY && hit.sequence == 0 &&
             hit.command.traversal_revision == UInt64(assignment), "native BUSY refused original key")
        let after = try block(4, bStart: pause ? 24 : nil).slots.1.transport
        let traversal = Int64(after.traversal_revision)
        need(traversal > assignment && after.completed_structural_sequence == UInt64(traversal), "real cue settled on new traversal")
        refusal(method, request, "stale_traversal")
        need(locked { playbackCalls.count == cut + 1 }, "stale BUSY retry did not fall back or resubmit with latest key")
        _ = try block(3, bStart: pause ? 28 : nil)
        let admitted = try submit(method, traversal)
        _ = try block(3, bStart: pause ? nil : 24)
        try expectPlayback(!pause, traversal, assignment, admitted)
      } else if mode == "keyed-native-refused" {
        _ = try submit("deckBPlay", assignment)
        _ = try block(5, bStart: 0)
        locked {
          beforePlayback = { host, owner, key in
            var rim = sq_transport_command_v1(source_id: key.source_id, generation: key.generation,
              gesture: 1, event_order: 1, event_time_ns: 0, value: 1,
              operation: UInt32(SQ_TRANSPORT_RIM_STEP), reserved: 0)
            var seq: UInt64 = 0
            need(native.twoSlot!.control(host, owner, key.slot, &rim, &seq) == SQ_TRANSPORT_OK && seq != 0,
                 "active native rim entered after the first poll")
            tick()
          }
        }
        let refused = dispatch("deckBPlay", key(assignment))
        let (hit, count, followUp) = locked { (playbackCalls.last!, playbackCalls.count, pair!.slots.1.transport) }
        need(hit.result == SQ_TRANSPORT_BAD_STATE && hit.sequence == 0 && count == 2 &&
          followUp.output_stream_epoch == UInt64(epoch) && followUp.source_id == bID.source &&
          followUp.generation == bID.generation && followUp.traversal_revision == UInt64(assignment) &&
          followUp.source_frame < Double(peerFrames), "conclusive same-key read after genuine non-EOF BAD_STATE")
        need(error(refused)?.code == "native_refused" && error(refused)?.token == token &&
          error(refused)?.nativeResult == UInt32(SQ_TRANSPORT_BAD_STATE), "genuine native refusal is not EOF or pending")
      } else {
        let play = try submit("deckBPlay", assignment)
        let tail = try block(peerFrames - 1, bStart: 0)
        need(tail.slots.1.transport.source_frame == Double(peerFrames - 1), "pre-submit sample is before EOF")
        let busy = mode == "keyed-eof-busy"
        let request = key(assignment)
        locked {
          beforePlayback = { _, _, _ in tick() }
          busyAfterBadState = busy
        }
        let raced = dispatch("deckBPlay", request)
        let hit = locked { playbackCalls.last! }
        need(hit.result == SQ_TRANSPORT_BAD_STATE && hit.sequence == 0 && locked { playbackCalls.count == 2 } &&
          hit.command.output_stream_epoch == UInt64(epoch) && hit.command.source_id == bID.source &&
          hit.command.generation == bID.generation && hit.command.traversal_revision == UInt64(assignment),
             "same-key EOF between poll and C: no admission or replay")
        need(locked { busyFollowUps == (busy ? 1 : 0) }, "only the post-BAD_STATE poll sees BUSY")
        if busy {
          let pending = try? raced.get()
          need(pending.map(status) == "pending" && pending?["sequence"] == nil && pending?["token"] as? String == token &&
            pending?["sourceId"] as? Int64 == Int64(bID.source) && pending?["generation"] as? Int64 == Int64(bID.generation),
            "settle inconclusive EOF as pending for the original key, got \(show(raced))")
        } else {
          need(error(raced)?.code == "at_end" && error(raced)?.token == token, "conclusive same-key EOF")
        }
        let aTail = Int(tail.slots.0.transport.source_frame)
        for ch in 0..<2 {
          let value = pcm(false, aTail, ch) + pcm(true, peerFrames - 1, ch)
          need(sample(UInt32(ch)).bitPattern == (Float(value) / 32768).bitPattern, "EOF block preserves A and last B sample")
          checkedSamples += 1
        }
        let observed = try dispatch("deckBObserve", bWire).get()
        need(status(observed) == "cursor" && observed["eof"] as? Bool == true && observed["playing"] as? Bool == false &&
          number(observed, "outputEpoch") == epoch && number(observed, "traversalRevision") == assignment &&
          observed["sourceFrame"] as? Double == Double(peerFrames), "next observation proves same-key EOF before retry")
        let ended = try block(7).slots.1.transport
        need(ended.traversal_revision == UInt64(assignment) && ended.natural_end_count == 1 &&
             ended.natural_end_traversal_revision == UInt64(assignment) && ended.playing == 0 &&
             ended.accepted_structural_sequence == UInt64(play) && ended.completed_structural_sequence == UInt64(play),
             "native natural end is same-traversal; no frontier advance")
        refusal("deckBPlay", request, "at_end")
        need(locked { playbackCalls.count == 2 }, "retry cannot dispatch or start retired EOF")
        let back = try dispatch("hotCueSubmit", key(assignment).merging(["slot": "B", "targetFrame": 3.0]) { l, _ in l }).get()
        need(status(back) == "submitted", "deliberate seek-back enters FIFO")
        _ = try block(3)
        let seek = number(back, "sequence")
        let resumed = try submit("deckBPlay", seek)
        _ = try block(3, bStart: 3)
        try expectPlayback(true, seek, assignment, resumed)
      }
      need(locked { controls.isEmpty }, "no Deck B control_v2 fallback")
      try finish()
      print("PASS \(mode) (\(checkedSamples) bit-exact stereo values, \(locked { playbackCalls.count }) v1 calls, zero B v2 calls)")
      return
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
