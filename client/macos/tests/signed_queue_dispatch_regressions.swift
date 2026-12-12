// Standalone dispatcher regression; run only with the no-HAL native fixture image.
// From client/macos, compile with:
// swiftc -D SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS -I ../native/mix_renderer/include \
//   -import-objc-header Runner/FLX4TransportABI.h Runner/FLX4TransportControl.swift \
//   Runner/FLX4MIDIInput.swift Runner/SignedQueueTransport.swift tests/signed_queue_dispatch_regressions.swift -o <scratch>/dispatch
// Run: dispatch <case> <fake bundle> <primable PCM WAV or fixture directory>.
// Pass a WAV except for these directory-based modes:
//   manual-pick-a/b: the directory captured by SOUNDQ_MANUAL_PICK_BRIDGE.
//   four-beat-*: SOUNDQ_FOUR_BEAT_BRIDGE capture with A.wav, B.wav and requests.json.
//   flx4-transport-cue, entrance-*, cue-mix-* and cue-cutoff-*: primary.wav and peer.wav.
// entrance-* modes require both files to be 48 kHz stereo PCM16 (one source
// frame per output frame); entrance-stage-* and entrance-pad-* need a nonresident B tail.
// Use a private TMPDIR and a fake-only bundle.
import CoreMIDI
import Darwin
import Foundation

private typealias Wire = [String: Any]
private typealias Driver = SignedQueueTransport
private typealias API = SignedQueueNativeAPI
private typealias Reply = Result<Wire, SignedQueueError>

// Only topology/port delivery is substituted. The packet memory and the
// closure created by FLX4MIDIInput.reconcile are the production path.
private final class FLX4Endpoints: FLX4MIDIInput.EndpointOperations {
  var read: MIDIReadBlock!
  var notify: ((FLX4MIDIInput.Topology) -> Void)!
  func createClient(_ notify: @escaping (FLX4MIDIInput.Topology) -> Void) -> MIDIClientRef? {
    self.notify = notify; return 1
  }
  func disposeClient(_ client: MIDIClientRef) {}
  func sources() -> [MIDIEndpointRef] { [9] }
  func entity(for source: MIDIEndpointRef) -> MIDIEntityRef? { 10 }
  func device(for entity: MIDIEntityRef) -> MIDIDeviceRef? { 11 }
  func isOnline(_ object: MIDIObjectRef) -> Bool { true }
  func string(_ property: FLX4MIDIInput.Property, on object: MIDIObjectRef) -> String? {
    switch property {
    case .name, .displayName, .model: return "DDJ-FLX4"
    case .manufacturer: return "AlphaTheta Corporation"
    case .driverOwner: return "com.apple.AppleMIDIUSBDriver"
    case .offline: return nil
    }
  }
  func createPort(_ client: MIDIClientRef, _ read: @escaping MIDIReadBlock) -> MIDIPortRef? { self.read = read; return 2 }
  func connect(_ port: MIDIPortRef, _ source: MIDIEndpointRef) -> Bool { true }
  func disconnect(_ port: MIDIPortRef, _ source: MIDIEndpointRef) {}
  func disposePort(_ port: MIDIPortRef) {}
}
private let bSlot = UInt32(SQ_TRANSPORT_SLOT_B)
private var native: API!
private var render: (@convention(c) (UInt32) -> Int32)!
private var calls: (@convention(c) (UInt32) -> UInt32)!
private var reset: (@convention(c) () -> Int32)!
private var holdRead: (@convention(c) (UInt32, UInt64, UInt64) -> Void)!
private var enteredRead: (@convention(c) () -> UInt32)!
private var finishedRefills: (@convention(c) () -> UInt64)!
private var sample: (@convention(c) (UInt32) -> Float)!
private let instrumentation = NSLock()
private func locked<T>(_ action: () -> T) -> T { instrumentation.lock(); defer { instrumentation.unlock() }; return action() }
private var stages = [(source: UInt64, generation: UInt64, result: UInt32)]()
private var controls = [(operation: UInt32, result: UInt32, sequence: UInt64)]()
private var primaryRim = [(command: sq_transport_command_v1, result: sq_transport_result, sequence: UInt64)]()
private var traceJog = false
private var holdRimPolls = false
private enum FaceRead { case notReady, failed }
private var nextFaceRead: FaceRead?
private var jogCalls = [(slot: UInt32, command: sq_transport_command_v1, result: sq_transport_result, sequence: UInt64)]()
private var usePeerPlayForPrimary = false
private var file: sq_transport_file_state_v1?
private var raceOperation: UInt32?
private var raceRead: sq_transport_snapshot_v1?
private var pair: sq_transport_snapshot_v2?
private var lastEntrancePoll: sq_transport_play_snapshot_v1?
private var auditEntrance = false
private var mixerHost: (OpaquePointer, UInt64)?
private var playbackCalls = [(command: sq_transport_play_pause_command_v1, result: sq_transport_result, sequence: UInt64)]()
private var primaryPlays = [(source: UInt64, generation: UInt64, sequence: UInt64)]()
private var beforePlayback: ((OpaquePointer, UInt64, sq_transport_play_pause_command_v1) -> Void)?
private var afterPlayback: ((OpaquePointer, UInt64, sq_transport_play_pause_command_v1, UInt64) -> Void)?
private var holdSigned: (@convention(c) (UInt32, UInt32) -> Int32)!
private var finishSigned: (@convention(c) () -> Void)!
private var busyAfterBadState = false
private var refuseNextPoll = false
private var busyFollowUps = 0
private var traceLiveDeck = false
private var liveDeckPollBusy = false
private var wrongFailedAssignment = false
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
private func rejectNextPoll() -> Bool {
  locked {
    guard refuseNextPoll else { return false }
    refuseNextPoll = false
    busyFollowUps += 1
    return true
  }
}

private func recordPoll(_ out: sq_transport_snapshot_v2, _ host: OpaquePointer?, _ owner: UInt64) {
  locked {
    pair = out; file = out.slots.1.file
    if let host { mixerHost = (host, owner) }
  }
}

private var cueSubmits = [(sq_transport_result, UInt64)]()
private var cueWindows = [(UInt32, UInt64, sq_transport_result, UInt64)]()
// Deliver a packet at the actual inbox acquisition, not merely before the RPC.
// Disarm first: the packet callback itself must enter the very same NSLock.
private final class PacketOrderLock: NSLock, @unchecked Sendable {
  private let gate = NSLock()
  private var next: (() -> Void)?
  func beforeNextLock(_ body: @escaping () -> Void) {
    gate.lock(); defer { gate.unlock() }; precondition(next == nil); next = body
  }
  override func lock() {
    gate.lock(); let body = next; next = nil; gate.unlock()
    body?()
    super.lock()
  }
}
private var beforeEntranceEnqueue: (() -> Void)?
private var beforePairPoll: (() -> Void)?
private var beforePrimaryTempoControl: (() -> Void)?

private var beforeTerminalDrain: (() -> Void)?
private var beforeAuditCueSubmit: (() -> Void)?
private var traceMix = false
private var mixerCommands = [(sq_transport_mixer_command_v1, UInt64)]()
private let mixAdmitted = DispatchSemaphore(value: 0)
private var interleaved: (@convention(c) (UInt32, UInt32, UInt32) -> Int32)!
private func drawPhones(_ frames: UInt32) -> Int32 { interleaved(frames, 4, frames * 4) }
private func wrap(_ api: API) -> API {
  let auditCue: API.HotCue? = api.hotCue.map { original in
    .init(submit: { host, owner, command, sequence in
      let f = locked { let old = beforeAuditCueSubmit; beforeAuditCueSubmit = nil; return old }
      f?()
      let result = native.hotCue!.submit(host, owner, command, sequence)
      locked { cueSubmits.append((result, sequence.pointee)) }
      return result
    }, read: original.read)
  }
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
    if traceJog { locked { jogCalls.append((slot, command.pointee, result, sequence.pointee)) } }
    if slot == bSlot { locked { controls.append((command.pointee.operation, result, sequence.pointee)) } }
    return result
  }, detach: api.twoSlot!.detach, poll: { h, owner, out in
    // The C snapshot read can be BUSY during callback publication. Inject
    // only that read result, after a witnessed real BAD_STATE submission.
    let before = locked { let f = beforePairPoll; beforePairPoll = nil; return f }
    before?()
    if rejectNextPoll() { return sq_transport_result(SQ_TRANSPORT_BUSY) }
    let result = native.twoSlot!.poll(h, owner, out)
    if result == SQ_TRANSPORT_OK {
      recordPoll(out.pointee, h, owner)
      // desktopDeck preflights via pollPlay. Only the subsequent submit
      // polls v2 directly, so the passive timer cannot spend this fault.
      if traceJog, let fault = locked({ defer { nextFaceRead = nil }; return nextFaceRead }) {
        need(out.pointee.slots.1.file.phase == SQ_TRANSPORT_FILE_READY, "real B file ready before override")
        switch fault {
        case .notReady: out.pointee.slots.1.file.flags |= UInt32(SQ_TRANSPORT_FILE_NO_DATA)
        case .failed: out.pointee.slots.1.file.phase = UInt32(SQ_TRANSPORT_FILE_FAILED)
        }
      }
    }
    return result
  })
  let auditMix: API.Mixer? = traceMix ? api.mixer.map { original in
    .init(submit: { h, owner, command, sequence in
      let result = native.mixer!.submit(h, owner, command, sequence)
      if result == SQ_TRANSPORT_OK {
        locked { mixerCommands.append((command.pointee, sequence.pointee)) }
        mixAdmitted.signal()
      }
      return result
    }, read: original.read, eqSubmit: original.eqSubmit, gainSubmit: original.gainSubmit, entranceSubmit: original.entranceSubmit == nil ? nil : { h, owner, cmd, seq in
      let hook = locked { let f = beforeEntranceEnqueue; beforeEntranceEnqueue = nil; return f }
      hook?()
      return native.mixer!.entranceSubmit!(h, owner, cmd, seq)
    })
  } : api.mixer
  let terminalClose: API.TerminalClose? = api.terminalClose == nil ? nil : { h, owner, epoch, receipt in
    let before = locked { let f = beforeTerminalDrain; beforeTerminalDrain = nil; return f }
    before?()
    return native.terminalClose!(h, owner, epoch, receipt)
  }
  var wrapped = API(image: api.image, create: api.create, attach: api.attach, poll: api.poll, detach: api.detach,
    openPaused: api.openPaused, startOutput: api.startOutput, control: { h, owner, command, sequence in
      if command.pointee.operation == SQ_TRANSPORT_SET_BASE_SPEED {
        let before = locked { let f = beforePrimaryTempoControl; beforePrimaryTempoControl = nil; return f }
        before?()
      }
      let result = native.control(h, owner, command, sequence)
      if traceJog { locked { jogCalls.append((0, command.pointee, result, sequence.pointee)) } }
      if command.pointee.operation == SQ_TRANSPORT_RIM_STEP || command.pointee.operation == SQ_TRANSPORT_RIM_RETURN {
        locked { primaryRim.append((command.pointee, result, sequence.pointee)) }
      }
      if command.pointee.operation == SQ_TRANSPORT_PLAY, result == SQ_TRANSPORT_OK {
        locked { primaryPlays.append((command.pointee.source_id, command.pointee.generation, sequence.pointee)) }
      }
      return result
    }, snapshot: api.snapshot,
    close: api.close, terminalClose: terminalClose, vacantClose: api.vacantClose, twoSlot: v2,
    mixer: auditMix, headphoneRoute: api.headphoneRoute, manualLoop: api.manualLoop, loopRangeSubmit: api.loopRangeSubmit, hotCue: auditCue,
    replacement: api.replacement, vacantReplacement: api.vacantReplacement)
  wrapped.entrancePlay = api.entrancePlay
  wrapped.masterReader = api.masterReader
  wrapped.readMeters = api.readMeters
  wrapped.transportCue = api.transportCue
  wrapped.stagedTransportCue = api.stagedTransportCue
  if api.hotCueWindow != nil {
    wrapped.hotCueWindow = { host, owner, command, ticket, action, sequence in
      let r = native.hotCueWindow!(host, owner, command, ticket, action, sequence)
      locked { cueWindows.append((action, ticket, r, sequence.pointee)) }
      return r
    }
  }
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
      if result == SQ_TRANSPORT_OK {
        let after = locked { let f = afterPlayback; afterPlayback = nil; return f }
        after?(host, owner, command.pointee, sequence.pointee)
      }
      return result
    }
  }
  if api.pollPlay != nil {
    wrapped.pollPlay = { h, owner, out in
      if rejectNextPoll() || (traceLiveDeck && locked({ liveDeckPollBusy })) ||
          (traceJog && locked({ holdRimPolls && !primaryRim.isEmpty })) {
        return sq_transport_result(SQ_TRANSPORT_BUSY)
      }
      let result = native.pollPlay!(h, owner, out)
      if result == SQ_TRANSPORT_OK {
        recordPoll(out.pointee.snapshot, h, owner)
        if auditEntrance { locked { lastEntrancePoll = out.pointee } }
        if traceLiveDeck && locked({ wrongFailedAssignment }) {
          need(out.pointee.snapshot.slots.1.file.phase == SQ_TRANSPORT_FILE_FAILED, "rekey only a real failed B read")
          out.pointee.snapshot.slots.1.file.assignment_sequence += 1
        }
        if locked({ usePeerPlayForPrimary }) {
          out.pointee.applied_play_sequences.0 = out.pointee.applied_play_sequences.1
        }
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

private func makeWAV(_ url: URL, frames: Int, peer: Bool, rate: Int = 48_000, oscillator: Bool = false) throws {
  // Stereo PCM16, long enough for a real nonresident seek during the test.
  let bytes = frames * 4
  var data = Data()
  func tag(_ value: String) { data.append(contentsOf: value.utf8) }
  func u32(_ value: Int) {
    for shift in [0, 8, 16, 24] { data.append(UInt8(truncatingIfNeeded: value >> shift)) }
  }
  tag("RIFF"); u32(36 + bytes); tag("WAVEfmt "); u32(16)
  u32(0x0002_0001); u32(rate); u32(rate * 4); u32(0x0010_0004)
  tag("data"); u32(bytes)
  for frame in 0..<frames {
    for channel in 0..<2 {
      let phase = 2 * Double.pi * Double(frame % 120) / 120
      let code = oscillator ? Int((sin(phase * Double(channel + 1)) * Double(4600 - 800 * channel)).rounded()) :
        pcm(peer, frame, channel)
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
    if fraction == 0 { return code(floor) } // Integer taps include the final PCM frame.
    return code(floor) + fraction * (code(floor+1) - code(floor))
  }
}

@main private enum SignedQueueDispatchRegressions {
  static func main() throws {
    setbuf(stdout, nil)
    let a = CommandLine.arguments
    let modes = ["activation-refused", "refill-health", "live-deck-failure", "range-source", "range-generation", "cue-play", "cue-pause",
                 "keyed-play-pause", "keyed-stale-play", "keyed-stale-pause", "keyed-eof", "keyed-eof-busy",
                 "keyed-native-refused", "keyed-unavailable", "dry-eq", "dry-eq-legacy", "gain", "gain-legacy", "flx4-dry-rotaries",
                 "manual-pick-a", "manual-pick-b",
                 "keyed-straight-rotation", "keyed-straight-stale", "keyed-straight-manual-a", "keyed-straight-native-veto",
                 "keyed-straight-fast-end-b", "keyed-straight-fast-end-a",
                 "keyed-straight-midi-a", "keyed-straight-midi-a-foreign", "keyed-flx4-authority", "keyed-desktop-tempo-route",
                 "keyed-straight-refill-b", "keyed-straight-refill-a", "keyed-straight-legacy", "flx4-basic",
                 "four-beat-a", "four-beat-b", "four-beat-old-a", "four-beat-old-b",
                 "flx4-pfl-raw-pending", "flx4-pfl-raw-issued", "flx4-pfl-raw-close-first", "flx4-pfl-raw-retired", "flx4-pfl-raw-explicit",
                 "flx4-pfl-raw-replaced", "flx4-pfl-raw-expired", "flx4-pfl-raw-future", "flx4-pfl-raw-stop",
                 "flx4-pfl-raw-cutoff-clock", "flx4-pfl-raw-poll-clock", "flx4-pfl-raw-up-before-submit",
                 "flx4-pfl-raw-first-frontier", "flx4-pfl-raw-deferred-aba", "flx4-pfl-continue-settled", "flx4-pfl-continue-pending", "flx4-pfl-continue-desktop", "flx4-pfl-retry-expired", "flx4-pfl-lock-expired",
                 "flx4-pfl", "flx4-pfl-end-master", "flx4-pfl-end-phones", "flx4-basic-legacy-law", "flx4-transport-cue", "flx4-manual-loop", "flx4-crossfader-wake", "flx4-crossfader-stale-continue", "flx4-hotcue", "keyed-flx4-jog", "keyed-flx4-jog-wake",
                 "entrance-stage-eof-b", "entrance-stage-play-first-b", "entrance-pad-eof-b", "entrance-pad-play-first-b",
                 "cue-cutoff-stereo-eof", "cue-cutoff-vacant", "entrance-pending-continue", "flx4-pfl-delayed-up",
                 "flx4-pfl-blend", "flx4-pfl-blend-legacy",
                 "entrance-eof-a", "entrance-eof-b", "entrance-play-first-a", "entrance-play-first-b",
                 "entrance-packet-first", "entrance-write-first", "entrance-packet-before-start", "cue-mix-before-paired-play", "cue-mix-a", "cue-mix-b", "cue-mix-legacy", "cue-cutoff-held-a", "cue-cutoff-held-b",
                 "cue-cutoff-released-a", "cue-cutoff-released-b",
                 "flx4-cold-b", "flx4-cue-before", "flx4-cue-rebase", "flx4-cue-route",
                 "keyed-flx4-rim-burst", "keyed-flx4-rim-after-up-held", "keyed-flx4-rim-after-up-snapshot",
                 "keyed-flx4-cadence-60",
                 "flx4-hotcue-evicted-a-paused", "flx4-hotcue-evicted-a-playing",
                 "flx4-hotcue-evicted-b-paused", "flx4-hotcue-evicted-b-playing",
                 "flx4-hotcue-evicted-b-eof", "flx4-hotcue-evicted-b-cancel", "flx4-hotcue-evicted-b-jog",
                 "hotcue-lease-renewal", "keyed-flx4-jog-frame", "keyed-desktop-jog", "keyed-jog-collision"]
    need(a.count == 4 && modes.contains(a[1]), "expected a known case, no-HAL bundle and its WAV or fixture directory")
    let mode = a[1]
    let audit: String
    switch mode {
    case "flx4-cold-b", "flx4-cue-before", "flx4-cue-rebase", "flx4-cue-route":
      audit = String(mode.dropFirst("flx4-".count))
    case "keyed-flx4-rim-burst", "keyed-flx4-rim-after-up-held", "keyed-flx4-rim-after-up-snapshot", "keyed-flx4-cadence-60":
      audit = String(mode.dropFirst("keyed-flx4-".count))
    default: audit = ""
    }
    let evictedCue = mode.hasPrefix("flx4-hotcue-evicted-")
    let hotCue = evictedCue || mode == "flx4-hotcue" || mode == "flx4-cold-b" || audit.hasPrefix("cue-")
    let legacyLaw = mode == "flx4-basic-legacy-law"
    let wakeMix = mode.hasPrefix("flx4-crossfader-")
    let fourBeat = mode.hasPrefix("four-beat-")
    let pflCase = mode.hasPrefix("flx4-pfl")
    let entrance = mode.hasPrefix("entrance-")
    auditEntrance = entrance
    let faderRace = ["entrance-packet-first", "entrance-write-first", "entrance-packet-before-start"].contains(mode)
    traceMix = wakeMix || faderRace
    let cueEligibility = entrance || mode.hasPrefix("cue-mix-") || mode.hasPrefix("cue-cutoff-")
    let transportCue = mode == "flx4-transport-cue" || cueEligibility
    let basic = fourBeat || pflCase || transportCue || mode == "flx4-manual-loop" || mode == "flx4-basic" || legacyLaw || hotCue || wakeMix
    let keyed = mode.hasPrefix("keyed-")
    let renewCue = mode == "hotcue-lease-renewal"
    let desktopCue = renewCue || ["cue-play", "cue-pause", "keyed-eof", "keyed-eof-busy"].contains(mode)
    let liveDeckFailure = mode == "live-deck-failure"
    traceLiveDeck = liveDeckFailure
    let rotaryCase = mode == "flx4-dry-rotaries"
    let eqCase = mode.hasPrefix("dry-eq") || rotaryCase
    let manualPick = mode.hasPrefix("manual-pick-")
    let fixture = URL(fileURLWithPath: a[3], isDirectory: true)
    let pickSlot = mode == "manual-pick-a" ? "a" : "b"
    let incumbentURL = fixture.appendingPathComponent("\(pickSlot)-incumbent.wav")
    let gainCase = mode.hasPrefix("gain")
    guard let tmp = ProcessInfo.processInfo.environment["TMPDIR"], tmp.hasPrefix("/") else {
      fatalError("set TMPDIR to an absolute private scratch directory")
    }
    let dir = URL(fileURLWithPath: tmp, isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    ownedScratch = dir
    defer { removeOwnedScratch() }
    let aURL = fourBeat ? fixture.appendingPathComponent("A.wav") : (transportCue ? fixture : dir).appendingPathComponent("primary.wav")
    let bURL = fourBeat ? fixture.appendingPathComponent("B.wav") : manualPick ? fixture.appendingPathComponent("a-peer.wav") : (transportCue ? fixture : dir).appendingPathComponent("peer.wav")
    let refillA = mode == "keyed-straight-refill-a", refillB = mode == "keyed-straight-refill-b"
    let refill = refillA || refillB
    let midiA = mode == "keyed-straight-midi-a" || mode == "keyed-straight-midi-a-foreign"
    let wakeJog = mode == "keyed-flx4-jog-wake"
    let jogFrame = mode == "keyed-flx4-jog-frame"
    let jog = mode == "keyed-jog-collision" || mode == "keyed-desktop-jog" || mode == "keyed-flx4-jog" || jogFrame || wakeJog || (keyed && !audit.isEmpty)
    traceJog = mode == "flx4-transport-cue" || jog || wakeMix || !audit.isEmpty || liveDeckFailure
    let flx4Authority = mode == "keyed-flx4-authority"
    let desktopTempoRoute = mode == "keyed-desktop-tempo-route"
    let foreignA = mode == "keyed-straight-midi-a-foreign"
    let peerFrames = mode == "keyed-desktop-jog" || refillB ? 144_000 : jog ? 32_768 : 96
    if !transportCue && !fourBeat && (keyed || eqCase || gainCase || basic || liveDeckFailure || renewCue) {
      try makeWAV(aURL, frames: evictedCue || renewCue ? 240_000 : eqCase || gainCase || basic || jog ? 32_768 : 4096, peer: false, oscillator: basic)
    }
    if mode != "activation-refused" && !manualPick && !transportCue && !fourBeat {
      try makeWAV(bURL, frames: evictedCue ? 144_000 : eqCase || gainCase ? 32_768 : keyed ? peerFrames : Int(SQ_TRANSPORT_FILE_PAGE_FRAMES) * 7,
        peer: true, rate: refillB ? 24_000 : 48_000)
    }
    let bundleURL = URL(fileURLWithPath: a[2], isDirectory: true)
    let bundle = Bundle(url: bundleURL)!
    let image = bundleURL.appendingPathComponent("Contents/Frameworks/libsoundq_device.dylib").resolvingSymlinksInPath()
    var loads = 0
    let packetLock = PacketOrderLock()
    var midiTime: MIDITimeStamp = 1
    let flx4 = rotaryCase || gainCase || midiA || basic || flx4Authority || jog || desktopTempoRoute || liveDeckFailure || desktopCue
      ? FLX4TransportControl(automatic: false, inputWake: wakeJog || wakeMix || audit.hasPrefix("cue-"), clock: { locked { midiTime } }, nanos: { $0 }, packetLock: packetLock)
      : FLX4TransportControl()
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
      if mode == "keyed-desktop-jog" {
        finishedRefills = hook("sq_ffi_test_finished_file_refills", (@convention(c) () -> UInt64).self)
      }
      if refill || midiA || basic || jog || desktopTempoRoute || liveDeckFailure {
        holdSigned = hook("sq_ffi_test_hold_signed", (@convention(c) (UInt32, UInt32) -> Int32).self)
        finishSigned = hook("sq_ffi_test_finish_block", (@convention(c) () -> Void).self)
      }
      need(reset() == 0, "idle before acquire")
      if wakeMix || gainCase || pflCase {
        typealias SetupRoute = @convention(c) (UInt32, UInt32, Bool, Bool, Bool, Bool) -> Int32
        need(hook("sq_ffi_test_route", SetupRoute.self)(1, 4, true, true, true, true) == 0, "declare fake discrete endpoint")
        interleaved = hook("sq_ffi_test_interleaved", (@convention(c) (UInt32, UInt32, UInt32) -> Int32).self)
        render = drawPhones

      }
      native = api
      print("IMAGE \(image.path)")
      return wrap(api)
    }
    let discover: () -> [SignedQueueHeadphoneCandidate]? = {
      guard pflCase else { fatalError("no device enumeration") }
      return [.init(uid: "fixture:flx4", name: "Fixture DDJ-FLX4", nominalRate: 48_000, supported: true)]
    }
    var runner: Driver?
    #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
    if mode != "activation-refused" {
      runner = .forNoHALTests(control: flx4, timeout: mode.hasSuffix("-expired") && !mode.contains("raw") ? .milliseconds(300) : .seconds(5),
                              load: load, discoverHeadphones: discover)
    }
    #endif
    if runner == nil { runner = Driver(control: flx4, load: load, discoverHeadphones: discover) }
    weak let weakRunner = runner
    func queue(_ method: String, _ arguments: Wire) -> () -> Reply? {
      var reply: Reply?
      need(runner!.handle(method, arguments) { value in
        need(Thread.isMainThread && reply == nil, "single Main reply")
        reply = value
      }, "recognized method \(method)")
      return { reply }
    }
    func dispatch(_ method: String, _ arguments: Wire, pump: Bool = false) -> Reply {
      let reply = queue(method, arguments)
      wait("reply \(method)") {
        if pump && reply() == nil && calls?(1) == 1 { tick() }
        return reply() != nil
      }
      if mode.hasPrefix("keyed-straight-"), case .failure = reply()! {
        print("\(method) \(show(reply()!)) fields=\(arguments)")
      }
      return reply()!
    }
    // A claim rotates the input owner and invalidates this never-delivered packet.
    // The packet witnesses a claim; it does not attest retirement of legacy output.
    let binding = UUID()
    flx4.setBinding(binding)
    if midiA || mode == "keyed-straight-native-veto" {
      _ = try dispatch("flx4RouteAuthority", ["active": true]).get()
    }
    if midiA || flx4Authority || mode == "keyed-straight-native-veto" { flx4.setForeground(true) }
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
    var input: Wire = ["path": manualPick ? incumbentURL.path : keyed || eqCase || gainCase || basic || liveDeckFailure || renewCue ? aURL.path : a[3],
      "localFileAuthorized": true, "baseRate": 1.0, "sourceId": 19, "generation": 5]
    if mode == "cue-cutoff-stereo-eof" {
      let short = dir.appendingPathComponent("short.wav")
      try makeWAV(short, frames: 4096, peer: false, oscillator: true)
      input["path"] = short.path
    }
    if wakeMix || pflCase { input["headphoneOutput"] = ["uid": "fixture:flx4", "nominalRateHz": 48_000] }
    let prepareRequestId = "9C55B61C-3A84-4902-99FD-4EAA0A000618"
    if eqCase { input["prepareRequestId"] = prepareRequestId }
    if gainCase { input["headphoneOutput"] = ["uid": "fixture:flx4", "nominalRateHz": 48_000] }
    let aPflTicket = UUID().uuidString, bPflTicket = UUID().uuidString
    if pflCase {
      input["playedTicket"] = aPflTicket
      let inventory = try dispatch("pflOutputs", [:]).get()
      let rows = inventory["outputs"] as? [Wire]
      need(status(inventory) == "ready" && rows?.count == 1 && rows?.first?["uid"] as? String == "fixture:flx4" && loads == 1 && calls(0) == 0 && calls(1) == 0,
        "advisory ABI inspection does not create an output")
    }
    let prepared = try dispatch("prepare", input).get()
    if eqCase {
      need(prepared["prepareRequestId"] as? String == prepareRequestId &&
        number(prepared, "sourceId") == 19 && number(prepared, "generation") == 5 &&
        prepared["mixerEqVersion"] == nil, "exact Prepare receipt does not advertise EQ before activation")
    }
    let token = prepared["token"] as! String
    let leased: Wire = ["token": token]
    if gainCase {
      need(prepared["mixerGainVersion"] == nil, "Prepare is not Gain discovery")
      need(error(dispatch("mixerState", leased)) != nil, "no mixer discovery before activation")
    }
    need(loads == (pflCase ? 2 : 1) && calls(0) == 0 && calls(1) == 0 && flx4.mayPublish(batch), "prepare did not claim or start")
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
    let active = try activation.get()
    let epoch = number(active, "outputEpoch")
    need(!flx4.mayPublish(batch) && calls(0) == 1 && calls(1) == 1, "explicit fake claim/open/start")
    if desktopCue || gainCase || liveDeckFailure || mode == "keyed-desktop-jog" {
      // Retire the pre-claim witness binding and admit the actual desktop
      // route after signed activation; pointer writes must not depend on MIDI.
      flx4.setBinding(nil)
      flx4.setForeground(true)
      _ = try dispatch("flx4RouteAuthority", ["active": true]).get()
      need(flx4.hotCueInputEpoch != nil, "desktop input route acknowledged without MIDI binding")
    }

    if renewCue {
      func rolled(_ lease: Wire, _ active: Wire) throws -> Wire {
        need(active["hotCueWindowVersion"] as? Int == 1, "actual staged cue ABI")
        _ = try dispatch("play", lease, pump: true).get()
        let slot = lease.merging(["slot": "A"]) { x, _ in x }
        for _ in 0..<800 {
          _ = try dispatch("hotCueState", slot).get()
          if locked({ (pair?.slots.0.file.window_first_frame ?? 0) > 0 }) { break }
          tick(256)
        }
        _ = try dispatch("pause", lease, pump: true).get()
        let ready = try dispatch("hotCueState", slot).get()
        let prior = locked { pair!.slots.0 }
        need(status(ready) == "ready" && prior.file.window_first_frame > 0 && prior.file.missing_pcm_frames == 0,
          "first page unavailable from an otherwise healthy deck")
        return ready.merging(["targetFrame": 0.25]) { x, _ in x }.filter { $0.key != "status" }
      }
      func ticket(_ key: Wire, _ number: Int64) -> Wire {
        key.merging(["preparation": number]) { x, _ in x }
      }
      func prepare(_ args: Wire) throws {
        try wait("private decode settles") {
          let reply = dispatch("hotCuePrepare", args)
          print("PREPARE \(number(args, "preparation")) \(show(reply))")
          let current = try reply.get()
          need(current["sequence"] == nil && (status(current) == "pending" ||
            (status(current) == "prepared" && number(current, "preparation") == number(args, "preparation"))),
            "exact stage without structural admission")
          return status(current) == "prepared"
        }
      }
      let oldKey = try rolled(leased, active)
      let oldOne = ticket(oldKey, 1)
      try prepare(oldOne)
      let abandoned = locked { cueWindows.count }
      // Model a Cancel lost before dispatch. The next legal Prepare must
      // retire the incumbent private bank itself, even while still paused.
      let old = ticket(oldKey, 41)
      try prepare(old)
      need(locked { cueWindows[abandoned].0 == SQ_TRANSPORT_HOTCUE_CANCEL && cueWindows[abandoned].1 == 1 &&
        cueWindows[abandoned].2 == SQ_TRANSPORT_OK }, "next higher Prepare retires an abandoned stage")
      let closed = try dispatch("close", leased).get()
      need(closed["drained"] as? Bool == true && closed["token"] as? String == token && calls(3) == 1,
        "first driver drained before second Prepare on same coordinator")
      let newToken = try dispatch("prepare", input).get()["token"] as! String
      let newLease: Wire = ["token": newToken]
      let reopened = try dispatch("activate", ["token": newToken, "sourceFrame": 0.0], pump: true).get()
      need(newToken != token && loads == 2 && calls(0) == 1 && calls(1) == 1, "new lease really opened")
      _ = try dispatch("flx4RouteAuthority", ["active": true]).get()
      let fresh = try rolled(newLease, reopened)
      let one = ticket(fresh, 1)
      try prepare(one)
      let afterOne = locked { cueWindows.count }
      let foreignCancel = dispatch("hotCueCancel", oldOne)
      need(error(foreignCancel)?.code == "stale_lease" && locked { cueWindows.count } == afterOne,
        "old lease cannot spend successor's private stage")
      let cancel = try dispatch("hotCueCancel", one).get()
      need(status(cancel) == "cancelled" && cancel["token"] as? String == newToken && cancel["slot"] as? String == "A" &&
        locked { cueWindows.last!.0 == SQ_TRANSPORT_HOTCUE_CANCEL && cueWindows.last!.1 == 1 && cueWindows.last!.2 == SQ_TRANSPORT_OK },
        "own ticket cancellation acknowledges the real native cancel")
      let two = ticket(fresh, 2)
      try prepare(two)
      let afterTwo = locked { cueWindows.count }
      let stale = try dispatch("hotCueCancel", one).get()
      need(status(stale) == "cancelled" && locked { cueWindows.count } == afterTwo,
        "an earlier exact cancellation ACK in the live lease does not spend ticket 2")
      need(error(dispatch("hotCuePrepare", one))?.code == "hotcue_conflict" && locked { cueWindows.count } == afterTwo,
        "decreasing ticket is still rejected within the new lease")
      let submit = try dispatch("hotCueCommit", two).get()
      let seq = number(submit, "sequence")
      let observe = fresh.merging(["sequence": seq]) { x, _ in x }
      need(try status(submit) == "submitted" && status(dispatch("hotCueObserve", observe).get()) == "pending",
        "fresh monotonic Commit is not an early receipt")
      tick(32)
      let receipt = try dispatch("hotCueObserve", observe).get()
      need(status(receipt) == "applied" && number(receipt, "sequence") == seq &&
        number(receipt, "commandTraversalRevision") == number(fresh, "traversalRevision") &&
        receipt["targetFrame"] as? Double == 0.25 && number(receipt, "structuralSequence") == seq,
        "exact renewed post-block cue receipt")
      _ = try dispatch("play", newLease, pump: true).get()
      let pcm = try ManualPickPCM(aURL)
      let cursor = try dispatch("snapshot", newLease).get()["sourceFrame"] as! Double
      tick(32)
      for frame in 0..<32 { for channel in 0..<2 {
        need(sample(UInt32(2 * frame + channel)).bitPattern == pcm.sample(cursor + Double(frame), channel).bitPattern,
          "fresh playing cursor returns the recalled stereo PCM")
      } }
      let final = try dispatch("close", newLease).get()
      need(final["drained"] as? Bool == true && final["token"] as? String == newToken && calls(3) == 1 && reset() == 0,
        "successor output also drained")
      runner!.shutdown(); runner = nil
      wait("coordinator deallocated") { weakRunner == nil }
      print("PASS \(mode): first=1,41 fresh=1,2 foreign-cancel=\(show(foreignCancel)) prior-cancel=\(stale) receipt=\(receipt) stereoSamples=64")
      return
    }

    let bID = Driver.DeckBSource(source: refill ? 27 : 31, generation: refill ? 6 : 7)
    func wire(_ id: Driver.DeckBSource) -> Wire {
      ["token": token, "sourceId": Int64(id.source), "generation": Int64(id.generation)]
    }
    let bWire = wire(bID)
    let pWire: Wire = ["token": token, "slot": "B"]
    func typed(_ request: Driver.DeckBRequest) throws -> Driver.DeckBReceipt { try runner!.deckB(token, request) }
    func typedStage(_ id: Driver.DeckBSource) throws -> Driver.DeckBReceipt { try typed(.stage(id, bURL, 1, NSObject())) }
    func wireStage(_ fields: Wire, path: URL? = nil) -> Reply {
      dispatch("deckBStage", fields.merging(["path": (path ?? bURL).path, "localFileAuthorized": true, "baseRate": 1.0]) { x, _ in x })
    }
    func configure(_ id: Driver.DeckBSource, throughWire: Bool, path: URL? = nil) throws -> Int64 {
      if throughWire {
        var fields = wire(id)
        if pflCase { fields["playedTicket"] = bPflTicket }
        let staged = try wireStage(fields, path: path).get()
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
    func finish(pair: Wire? = nil) throws {
      let closed = try dispatch(pair == nil ? "close" : "primaryContinue", pair ?? leased).get()
      if let pair {
        let terminal = closed["terminal"] as? Wire
        let a = terminal?["slotA"] as? Wire, b = terminal?["slotB"] as? Wire
        need(terminal?["onAir"] as? String == "B" && a?["playing"] as? Bool == false &&
             a?["sourceFrame"] as? Double == 4096 && b?["playing"] as? Bool == true &&
             b?["sourceFrame"] as? Double == 552 && b?["generation"] as? Int64 == 9 &&
             b?["traversalRevision"] as? Int64 == pair["peerTraversal"] as? Int64,
             "real drained terminal selects B4 with A3 parked at its exact tagged endpoint; reply \(closed)")
        print("terminal \(terminal!)")
      }
      need(closed["drained"] as? Bool == true && loads == 1 && calls(3) == 1 && reset() == 0, "exactly one close, fake owner drained")
      runner!.shutdown(); runner = nil
      wait("coordinator deallocated") { weakRunner == nil }
    }
      func sendPacket(_ events: [[UInt8]], at time: UInt64?, to receiver: MIDIReadBlock) {
        let timestamp = time ?? locked { midiTime += 1_000_000; return midiTime }
        var packet: UnsafeMutablePointer<MIDIPacket>? = MIDIPacketListInit(list)
        for bytes in events {
          packet = bytes.withUnsafeBufferPointer {
            MIDIPacketListAdd(list, 512, packet!, timestamp, $0.count, $0.baseAddress!)
          }
          need(packet != nil, "packet fits in owned storage")
        }
        receiver(UnsafePointer(list), nil)
      }
    if basic {
      let endpoints = FLX4Endpoints()
      func send(_ events: [[UInt8]], at time: UInt64? = nil, to receiver: MIDIReadBlock? = nil) {
        sendPacket(events, at: time, to: receiver ?? endpoints.read!)
      }
      let midi = FLX4MIDIInput(control: flx4, ops: endpoints, clock: { locked { midiTime } })
      midi.start(foreground: true)
      defer { midi.stop() }
      func route(_ active: Bool) throws {
        _ = try dispatch("flx4RouteAuthority", ["active": active]).get()
        flx4.service()
      }
      try route(true)
      let visitId: Int64 = wakeMix ? 2 : 1
      var visit = leased.merging(["visit": visitId]) { x, _ in x }
      if wakeMix || faderRace || mode == "entrance-pending-continue", active["flx4NativeCrossfaderVersion"] as? Int == 1 { visit["nativeCrossfader"] = true }
      func poll() throws -> Wire { try dispatch("flx4Input", visit).get() }
      let aKey: [String: Int64] = ["sourceId": 19, "generation": 5]
      let aWire = leased.merging(aKey) { x, _ in x }.merging(["outputEpoch": epoch]) { x, _ in x }
      func idle(_ label: String) throws { need(try status(poll()) == "idle", label) }
      func input(_ slot: String) throws -> Wire {
        let event = try poll()
        need(status(event) == "intent" && event["slot"] as? String == slot &&
          event["intent"] is String && number(event, "outputEpoch") == epoch, "exact physical \(slot) offer: \(event)")
        return event
      }
      func identity(_ event: Wire) -> Wire { ["flx4Intent": event["intent"]!] }
      func playA(_ event: Wire, _ playing: Bool) throws {
        need(event["slotA"] as? [String: Int64] == aKey && event["slotB"] == nil, "A authority is independent")
        let result = try dispatch(playing ? "primaryPlay" : "primaryPause", aWire.merging(identity(event)) { x, _ in x }, pump: true).get()
        need(result["playing"] as? Bool == playing && result["rendererPlaying"] as? Bool == playing,
          "A returned its real command receipt")
      }
      func playB(_ event: Wire, _ id: Driver.DeckBSource, _ traversal: Int64, _ playing: Bool) throws {
        need(event["slotA"] == nil && (event["slotB"] as? [String: Int64])?["generation"] == Int64(id.generation),
          "exact independent B authority")
        let args = wire(id).merging(identity(event)) { x, _ in x }.merging([
          "outputEpoch": epoch, "traversalRevision": traversal]) { x, _ in x }
        let admission = try dispatch(playing ? "deckBPlay" : "deckBPause", args).get()
        need(status(admission) == "submitted", "B playback admitted")
        let sequence = number(admission, "sequence")
        let pending = try dispatch("deckBObserve", wire(id)).get()
        need(number(pending, "structuralSequence") < sequence && pending["playing"] as? Bool == !playing,
          "B publication waits for its real callback")
        tick(16)
        let applied = try dispatch("deckBObserve", wire(id)).get()
        need(number(applied, "structuralSequence") == sequence && applied["playing"] as? Bool == playing &&
          number(applied, "traversalRevision") == traversal, "B exact playback sequence and assignment")
      }
      func mixArgs(_ event: Wire) -> Wire {
        var args: Wire = ["token": token, "outputEpoch": epoch, "operation": "crossfader",
          "value": event["value"]!, "flx4Intent": event["intent"]!]
        for key in ["slotA", "slotB"] { args[key] = event[key] }
        if let slot = event["slot"] as? String, slot != "pair" {
          args["operation"] = "fader"
          args["slot"] = slot
          need(event["operation"] as? String == "fader", "new strip offers explicitly identify channel volume")
        }
        return args
      }
      func mixerAck(_ seq: Int64) throws -> Wire {
        try dispatch("mixerObserve", ["token": token, "outputEpoch": epoch, "sequence": seq]).get()
      }
      func mix(_ event: Wire, held: Bool = false, revoke: Bool = false) throws {
        let admission = try dispatch("mixerSubmit", mixArgs(event)).get()
        need(status(admission) == "submitted" && number(admission, "outputEpoch") == epoch, "physical movement enters V1")
        let seq = number(admission, "sequence")
        need(try status(mixerAck(seq)) == "pending", "not applied before rendered block")
        if held {
          need(holdSigned(32, 3) == 0, "real block held after snapshot, before ACK")
          let observed = try mixerAck(seq)
          // Even revoking the controller after submit cannot erase its receipt.
          if revoke { try route(false) }
          finishSigned()
          need(status(observed) == "pending", "snapshot does not acknowledge the write")
        } else { tick(32) }
        let ack = try mixerAck(seq)
        need(status(ack) == "applied" && ack["token"] as? String == token && number(ack, "sequence") == seq &&
          number(ack, "outputEpoch") == epoch && number(ack, "structuralSequence") == seq, "exact V1 post-block receipt")
        if revoke { try route(true) }
        need(error(dispatch("mixerSubmit", mixArgs(event)))?.code == "flx4_expired", "cannot replay an admitted offer")
        for _ in 0..<2 { tick(256) } // Settle gain separately from the ACK.
      }
      let aPCM = try ManualPickPCM(aURL), bPCM = try ManualPickPCM(bURL)
      if entrance { need(aPCM.rate == 48_000 && bPCM.rate == 48_000, "entrance fixtures require 48 kHz stereo PCM16") }
      var checked = 0
      func stereo(_ aGain: Double, _ bGain: Double, _ aPlays: Bool, _ bPlays: Bool) throws {
        func cursors() throws -> (Double, Double) {
          need(try status(dispatch("mixerState", leased).get()) == "ready", "exact callback keys for PCM")
          return locked { (pair!.slots.0.transport.source_frame, pair!.slots.1.transport.source_frame) }
        }
        let (a, b) = try cursors()
        tick(64)
        let (aAfter, bAfter) = try cursors()
        need(aAfter - a == (aPlays ? 64 : 0) && bAfter - b == (bPlays ? 64 : 0), "exact independent cursor deltas")
        for frame in 0..<64 { for ch in 0..<2 {
          let x = aPlays ? Double(aPCM.sample(a + Double(frame), ch)) * aGain : 0
          let y = bPlays ? Double(bPCM.sample(b + Double(frame), ch)) * bGain : 0
          let actual = sample(UInt32(frame * 2 + ch))
          need(actual.bitPattern == Float(x + y).bitPattern, "exact stereo oscillator/peer sample \(frame)/\(ch)")
          checked += 1
        } }
      }

      if pflCase {
        need(active["pflInputVersion"] as? Int == 1, "split activation negotiated channel cue input")
        visit["pflInput"] = true
      }
      try idle("arm exact paused A")
      if transportCue {
        let legacy = mode == "cue-mix-legacy" || mode == "cue-mix-before-paired-play"
        need(mode == "cue-mix-legacy" ? active["transportCueVersion"] == nil : active["transportCueVersion"] as? Int == 1, "cue capability")
        if mode == "cue-cutoff-stereo-eof" {
          need(active["pflInputVersion"] == nil, "ordinary stereo output")
          _ = try dispatch("play", leased, pump: true).get()
          let extent = number(active, "sourceFrames")
          while true {
            _ = try dispatch("mixerState", leased).get()
            let remaining = extent - locked { Int64(pair!.slots.0.transport.source_frame) }
            need(remaining > 0, "A still rolling")
            if remaining <= 32 {
              let anchor = try dispatch("transportCueState", ["token": token, "slot": "A", "targetFrame": 0.0]).get()
              need(status(anchor) == "ready", "A has a stamped CUE target")
              try idle("publish A input before the last callback")
              send([[0x90,0x0c,127]])
              tick(UInt32(remaining + 1)); break
            }
            tick(UInt32(min(256, remaining - 16)))
          }
          var eof: Wire = [:]
          try wait("passive stereo EOF before next physical input poll") {
            eof = try dispatch("snapshot", leased).get()
            return eof["eof"] as? Bool == true
          }
          need(number(eof,"naturalEndCount") == 1 && eof["cueAudition"] as? Bool == false, "ordinary tagged crossing")
          let frontier = number(eof,"structuralSequence")
          let first: Wire = ["token": token, "terminalObservation": true, "observedCutoffSequence": frontier]
          let probe: Wire = ["token": token, "deferredCutoffSequence": frontier]
          let retry = probe.merging(["terminalObservation": true]) { _, x in x }
          func refused(_ args: Wire) throws {
            let result = try dispatch("close",args).get()
            need(result.count == 4 && status(result) == "deferred" && result["token"] as? String == token &&
              result["drained"] as? Bool == false && number(result,"deferredCutoffSequence") == frontier && calls(3) == 0,
              "raw Down retains the original stereo frontier without drain")
          }
          try refused(first)
          need(try dispatch("snapshot",probe).get()["deferredCutoffReady"] as? Bool == false, "original Down held")
          need(try input("A")["operation"] as? String == "cuePress", "same physical Down still available")
          send([[0x80,0x0c,0]])
          need(try dispatch("snapshot",probe).get()["deferredCutoffReady"] as? Bool == true, "Up wakes original EOF")
          send([[0x90,0x0c,127]]) // Readiness did not reserve the input stamp.
          try refused(retry)
          send([[0x80,0x0c,0]])
          let closed = try dispatch("close",retry).get()
          let final = closed["snapshot"] as? Wire
          need(closed["drained"] as? Bool == true && final?["eof"] as? Bool == true &&
            final?["structuralSequence"] as? Int64 == frontier && final?["traversalRevision"] as? Int64 == eof["traversalRevision"] as? Int64 &&
            calls(3) == 1 && reset() == 0, "same stereo EOF drained once")
          runner!.shutdown(); print("PASS \(mode): first and retry deferred before input poll; one drain after Up"); return
        }
        if mode == "cue-cutoff-vacant" {
          _ = try dispatch("play", leased, pump: true).get()
          let state = try dispatch("transportCueState", ["slot":"A", "token":token, "targetFrame":0.0]).get()
          need(status(state) == "ready", "only A has a CUE traversal")
          try idle("arm A with B still vacant")
          let vacancy = try dispatch("primaryVacancy", aWire).get()
          need(status(vacancy) == "vacant", "callback and accepted vacancy")
          let snapshot = try dispatch("primarySnapshot", aWire).get()
          var request = aWire
          for field in ["vacancyCallbackGeneration", "vacancyAcceptedGeneration"] { request[field] = vacancy[field] }
          request["primaryTraversal"] = state["traversalRevision"]
          request["structuralSequence"] = snapshot["structuralSequence"]
          send([[0x90,0x0c,127]])
          let refusal = try dispatch("primaryContinueVacant",request).get()
          need(refusal.count == 3 && refusal["token"] as? String == token && status(refusal) == "deferred" &&
            refusal["drained"] as? Bool == false && calls(3) == 0,
               "pending A press must preserve the vacant visit")
          let offer = try input("A"); need(offer["operation"] as? String == "cuePress", "pending A remains usable")
          send([[0x90,0x0c,0]])
          for (field, value) in [("primaryTraversal", Int64(1)), ("vacancyAcceptedGeneration", Int64(1))] {
            var stale = request; stale[field] = value
            need(number(request, field) != value, "distinct stale vacancy or traversal")
            let refusal = try dispatch("primaryContinueVacant",stale).get()
            need(status(refusal) == "deferred" && calls(3) == 0, "mismatched \(field) cannot park")
          }
          func liveAFrame() throws -> Double {
            _ = try dispatch("mixerState", leased).get() // Poll the callback, not the cached primary snapshot.
            return locked { pair!.slots.0.transport.source_frame }
          }
          let before = try liveAFrame()
          tick(32)
          let finalA = try liveAFrame()
          need(finalA == before + 32 * Double(aPCM.rate) / 48_000, "released A advanced on the fake output")
          let closed = try dispatch("primaryContinueVacant",request).get()
          let certificate = closed["vacantTerminal"] as? Wire, selected = certificate?["slotA"] as? Wire
          need(closed["drained"] as? Bool == true && calls(3) == 1 && selected?["sourceId"] as? Int64 == aKey["sourceId"] &&
            selected?["generation"] as? Int64 == aKey["generation"] && selected?["traversalRevision"] as? Int64 == request["primaryTraversal"] as? Int64 &&
            certificate?["structuralSequence"] as? Int64 == request["structuralSequence"] as? Int64 &&
            selected?["sourceFrame"] as? Double == finalA, "fresh vacant A certificate carries its final native cursor")
          runner!.shutdown(); print("PASS \(mode)"); return
        }
        let bRev = try configure(bID, throughWire: true)
        try idle("arm both assigned decks")
        if cueEligibility {
          let left = mode.hasSuffix("-a"), side = left ? "A" : "B", other = left ? "B" : "A"
          let pairKeys: Wire = ["token": token, "outputEpoch": epoch, "slotA": aKey,
            "slotB": ["sourceId": Int64(bID.source), "generation": Int64(bID.generation)]]
          func fader(_ value: Double, after: Int64? = nil) throws -> Wire {
            var args = pairKeys; args["operation"] = "crossfader"; args["value"] = value
            if let after { args["previousCrossfader"] = after }
            let result = try dispatch(after == nil ? "mixerSubmit" : "mixerEntrance", args).get()
            if status(result) == "submitted" {
              let seq = number(result, "sequence")
              need(try status(mixerAck(seq)) == "pending", "wait for the consuming block")
              tick(256); tick(256)
              let ack = try mixerAck(seq)
              need(status(ack) == "applied" && number(ack, "structuralSequence") == seq, "exact fader ACK")
            }
            return result
          }
          func start(_ deck: String) throws -> Wire {
            let slots = locked { pair!.slots }
            let traversal = (deck == "A" ? slots.0 : slots.1).transport.traversal_revision
            return try dispatch("mixerStartIncoming", pairKeys.merging(["slot": deck,
              "traversalRevision": Int64(traversal)]) { x, _ in x }).get()
          }
          if entrance {
            func manualPlay(_ deck: String) throws {
              if deck == "A" { _ = try dispatch("play", leased, pump: true).get() }
              else {
                let play = try dispatch("deckBPlay", bWire.merging(["outputEpoch": epoch, "traversalRevision": bRev]) { x, _ in x }).get()
                need(status(play) == "submitted", "independent ordinary B Play"); tick(1)
                try expectPlayback(true, bRev, bRev, number(play,"sequence"))
              }
            }
            if mode == "entrance-pending-continue" {
              try manualPlay("A"); try manualPlay("B")
              let seq = number(try fader(0), "sequence")
              try stereo(1, 0, true, true)
              let slots = locked { pair!.slots }
              let request = aWire.merging(["primaryTraversal": Int64(slots.0.transport.traversal_revision),
                "peerSourceId": Int64(bID.source), "peerGeneration": Int64(bID.generation),
                "peerTraversal": bRev, "crossfaderSequence": seq]) { x, _ in x }
              send([[0xb6,0x1f,127]]) // First physical movement; no wake/service before reservation.
              let closed = try dispatch("primaryContinue",request).get()
              need(closed["drained"] as? Bool == true && calls(3) == 1 && closed["terminal"] == nil,
                   "pending physical move cannot certify the old endpoint: \(closed)")
              runner!.shutdown(); print("PASS \(mode) samples=\(checked)"); return
            }
            if faderRace {
              let beforeStart = mode == "entrance-packet-before-start"
              try manualPlay("A"); if !beforeStart { try manualPlay("B") }
              let cut = number(try fader(0), "sequence")
              let packetFirst = beforeStart || mode == "entrance-packet-first"
              let delivered = DispatchSemaphore(value: 0)
              let packet = { DispatchQueue.global().async(execute: DispatchWorkItem {
                send([[0xb6,0x1f,127]]); delivered.signal()
              }) }
              #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
              if packetFirst {
                flx4.beforeEntranceLockForTest = {
                  packetLock.beforeNextLock {
                    packet(); need(delivered.wait(timeout: .now()+3) == .success, "packet captured before entrance lock")
                  }
                }
              } else {
                locked { beforeEntranceEnqueue = {
                  // Automatic owns the lock at its bounded write, while the actual packet
                  // is entering that same lock. Never wait here for packet completion.
                  let attempting = DispatchSemaphore(value: 0)
                  packetLock.beforeNextLock { attempting.signal() }
                  packet(); need(attempting.wait(timeout: .now()+3) == .success, "port entered during automatic enqueue")
                } }
              }
              #endif
              var args = pairKeys; args["operation"] = "crossfader"; args["value"] = 0.5; args["previousCrossfader"] = cut
              let result = beforeStart ? try start("B") : try dispatch("mixerEntrance", args).get()
              #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
              flx4.beforeEntranceLockForTest = nil
              #endif
              print("\(mode) automatic=\(result) prior=\(cut)")
              if packetFirst {
                need(status(result) == "unavailable" && result["sequence"] == nil, "packet won before FIFO admission")
                try stereo(1, 0, true, !beforeStart)
              } else {
                need(status(result) == "submitted" && number(result,"sequence") == cut+1, "automatic FIFO admission won first")
                need(delivered.wait(timeout: .now()+3) == .success, "packet captured after automatic enqueue")
                need(try status(mixerAck(cut+1)) == "pending", "no early automatic ACK")
                tick(256); tick(256)
                need(try status(mixerAck(cut+1)) == "applied", "first admission applied")
                try stereo(1, 1, true, true)
              }
              flx4.service()
              let seq = cut + (packetFirst ? 1 : 2)
              need(try poll()["crossfader"] == nil, "physical admission is not an ACK")
              tick(256); tick(256)
              let physical = try poll()["crossfader"] as? Wire
              need(physical?["value"] as? Double == 1 && physical?["sequence"] as? Int64 == seq &&
                physical?["structuralSequence"] as? Int64 == seq && physical?["outputEpoch"] as? Int64 == epoch,
                "sole exact physical ACK: \(String(describing:physical))")
              try stereo(0, 1, true, !beforeStart)
              if beforeStart {
                try manualPlay("B"); try stereo(0, 1, true, true)
              }
              need(try status(dispatch("mixerEntrance", args).get()) == "unavailable", "old automatic CAS cannot override movement")
              _ = try fader(0); try stereo(1, 0, true, true)
              try finish(); print("PASS \(mode) physical=\(seq) samples=\(checked)"); return
            }
            // side is incoming. Both endpoint files are resident, with independent stereo data.
            let wins = mode.contains("-play-first-")
            _ = try fader(left ? 1 : 0); try manualPlay(other)
            let pcm = left ? bPCM : aPCM
            func incoming() throws -> Wire {
              try dispatch(left ? "primarySnapshot" : "deckBObserve", left ? aWire : bWire).get()
            }
            while true {
              _ = try dispatch("mixerState", leased).get()
              let pos = locked { Int((left ? pair!.slots.1 : pair!.slots.0).transport.source_frame) }
              let leftToPlay = pcm.frames - 1 - pos
              need(leftToPlay >= 0, "must not pass last real outgoing frame")
              if leftToPlay == 0 { break }; tick(UInt32(min(256,leftToPlay)))
            }
            var stage: Wire?
            let pad = mode.hasPrefix("entrance-pad-")
            if pad {
              var key = try dispatch("hotCueState", ["slot":side, "token":token]).get()
              key.removeValue(forKey:"status"); key["targetFrame"] = Double(bPCM.frames - 200); key["preparation"] = 1
              try wait("private Hot Cue window ready before conditional Play") {
                try status(dispatch("hotCuePrepare",key).get()) == "prepared"
              }
              stage = key
            } else if mode.hasPrefix("entrance-stage-") {
              let target = Double(bPCM.frames - 200)
              var press = try dispatch("transportCueState", ["slot":side, "token":token, "targetFrame":target]).get()
              need(status(press) == "stageable", "fixture has a nonresident incoming anchor")
              press.removeValue(forKey:"status"); press["operation"] = "press"; press["targetFrame"] = target
              press["contactId"] = UUID().uuidString
              try wait("paused incoming stage ready before conditional Play") {
                try status(dispatch("transportCueSubmit",press).get()) == "staged"
              }
              var foreign = press; foreign["contactId"] = UUID().uuidString
              need(error(dispatch("transportCueCommit",foreign))?.code == "cue_conflict", "foreign Commit cannot retire the exact stage")
              stage = press
            }
            if !wins { need(holdSigned(1, 1) == 0, "crossing callback captured pre-Play FIFO head") }
            let result = try start(side)
            need(status(result) == "submitted", "Play admitted before EOF publication: \(result)")
            let seq = number(result,"sequence"), before = try incoming()
            need(number(before,"structuralSequence") < seq && before["appliedPlaySequence"] == nil &&
              before["playing"] as? Bool == false, "admission is not application")
            func freshPlay() throws -> (sq_transport_slot_state_v2, UInt64) {
              // B Observe performs an uncached native pair/Play poll on the owner lane.
              _ = try dispatch("deckBObserve", bWire).get()
              return locked {
                let p = lastEntrancePoll!
                return left ? (p.snapshot.slots.0, p.applied_play_sequences.0) : (p.snapshot.slots.1, p.applied_play_sequences.1)
              }
            }
            let (admitted, oldPlay) = try freshPlay()
            need(admitted.transport.accepted_structural_sequence == UInt64(seq) &&
              admitted.transport.completed_structural_sequence < UInt64(seq) && oldPlay == 0, "exact pending native Play")
            func crossingPCM() { for ch in 0..<2 {
              need(sample(UInt32(ch)) == pcm.sample(Double(pcm.frames-1),ch), "last outgoing stereo frame")
            } }
            if !wins { finishSigned(); crossingPCM() }
            need(holdSigned(1, 3) == 0, "hold consuming callback after snapshot, before completion")
            let (held, earlyPlay) = try freshPlay()
            need(held.transport.completed_structural_sequence < UInt64(seq) && earlyPlay == 0,
              "published snapshot never acknowledges an unreturned block")
            finishSigned()
            if wins { crossingPCM() } else { need(sample(0) == 0 && sample(1) == 0, "silence just after EOF") }
            var observed = try incoming()
            try wait("fresh post-block incoming frontier") {
              if number(observed,"structuralSequence") >= seq { return true }
              observed = try incoming(); return false
            }
            let frame = observed["sourceFrame"] as? Double
            print("\(mode) seq=\(seq) frontier=\(number(observed,"structuralSequence")) applied=\(String(describing: observed["appliedPlaySequence"])) cursor=\(String(describing:frame))")
            need(number(observed,"structuralSequence") == seq && observed["playing"] as? Bool == wins &&
              frame == (wins ? 1 : 0) && observed["appliedPlaySequence"] as? Int64 == (wins ? seq : nil),
              "only a callback with an ordinary playing outgoing deck starts its peer")
            if let stage {
              let commit = dispatch(pad ? "hotCueCommit" : "transportCueCommit",stage)
              if wins {
                need(error(commit)?.code == (pad ? "hotcue_conflict" : "cue_conflict"), "applied Play retired the paused stage")
                let slots = locked { pair!.slots }
                let request = aWire.merging(["primaryTraversal": Int64(slots.0.transport.traversal_revision),
                  "peerSourceId": Int64(bID.source), "peerGeneration": Int64(bID.generation),
                  "peerTraversal": bRev]) { x, _ in x }
                let closed = try dispatch("primaryContinue",request).get() // no Cancel delivered
                need(closed["drained"] as? Bool == true && calls(3) == 1, "conflicted stage cannot veto Continue")
                runner!.shutdown()
              } else {
                let admitted = try commit.get(); tick(32)
                var read = stage; read.removeValue(forKey:"preparation"); read["sequence"] = number(admitted,"sequence")
                let ack = try dispatch(pad ? "hotCueObserve" : "transportCueObserve",read).get()
                need(status(admitted) == "submitted" && status(ack) == "applied" && (pad || ack["audition"] as? Bool == true) &&
                  number(ack,"sequence") == number(admitted,"sequence"), "refused Play preserves exact paused CUE stage")
                try finish()
              }
              print("PASS \(mode) stage across conditional Play"); return
            }
            // Expose incoming master even when the rejected target would otherwise be inaudible.
            _ = try fader(left ? 0 : 1); try stereo(left ? 1 : 0, left ? 0 : 1, left && wins, !left && wins)
            if !wins {
              try manualPlay(side); try stereo(left ? 1 : 0, left ? 0 : 1, left, !left)
            }
            try finish(); print("PASS \(mode) samples=\(checked)"); return
          }
          if legacy {
            _ = try dispatch("play", leased, pump: true).get()
            let cut = try fader(0)
            try stereo(1, 0, true, false)
            let admission = try start("B")
            need(status(admission) == "unavailable" && active["mixInVersion"] == nil, "no automation without callback-qualified entrance")
            let play = try dispatch("deckBPlay", bWire.merging(["outputEpoch": epoch, "traversalRevision": bRev]) { x, _ in x }).get()
            tick(32)
            let cursor = try dispatch("deckBObserve", bWire).get()
            need(status(play) == "submitted" && number(cursor,"appliedPlaySequence") == number(play,"sequence"), "ordinary Play remains available")
            need(try status(fader(0.5, after: number(cut,"sequence"))) == "unavailable", "no legacy fallback")
            _ = try fader(0.5); try stereo(1, 1, true, true)
            try finish(); print("PASS \(mode) manual Play and fader; no uncertified automation, samples=\(checked)"); return
          }
          var press = try dispatch("transportCueState", ["token":token,"slot":side,"targetFrame":0.0]).get()
          press.removeValue(forKey:"status"); press["operation"] = "press"; press["targetFrame"] = 0.0
          press["contactId"] = UUID().uuidString
          let down = try dispatch("transportCueSubmit", press).get()
          let repeated = try dispatch("transportCueSubmit", press).get()
          need(status(repeated) == "submitted" && number(repeated,"sequence") == number(down,"sequence"), "same contact replays admission without another C call")
          var foreign = press; foreign["contactId"] = UUID().uuidString
          need(try status(dispatch("transportCueObserve",foreign).get()) == "not_submitted", "fresh contact cannot inherit the pending receipt")
          tick(32)
          let observed = try dispatch("transportCueObserve", press).get()
          need(status(down) == "submitted" && observed["audition"] as? Bool == true,
            "exact paused CUE audition")
          let cut = try fader(left ? 0 : 1)
          try stereo(left ? 1 : 0, left ? 0 : 1, left, !left)
          let frontier = number(cut, "sequence")
          let testingMix = mode.hasPrefix("cue-mix-")
          let first = testingMix ? try start(other) : [:]
          if testingMix { print("\(mode) audition-only Start \(other): \(first)") }
          if status(first) == "submitted" { // Preserve the actual preimage receipt before failing the oracle.
            tick(32)
          } else if left {
            let play = try dispatch("deckBPlay", bWire.merging(["outputEpoch": epoch, "traversalRevision": bRev]) { x, _ in x }).get()
            need(status(play) == "submitted" && number(play,"sequence") == frontier + 1, "refused Start consumed no sequence")
            tick(32)
          } else {
            _ = try dispatch("play", leased, pump: true).get()
          }
          _ = try dispatch("deckBObserve", bWire).get(); _ = try dispatch("primarySnapshot", aWire).get()
          try stereo(left ? 1 : 0, left ? 0 : 1, true, true)
          if testingMix {
            let entrance = try fader(0.5, after: frontier)
            print("\(mode) audition + ordinary Play automated fader: \(entrance)")
            need(status(first) == "unavailable" && first["sequence"] == nil &&
              status(entrance) == "unavailable" && entrance["sequence"] == nil, "neither audition may qualify an entrance")
          }
          let manual = try fader(left ? 1 : 0), seq = number(manual, "sequence")
          need(seq == frontier + 2, "only peer Play and manual fader entered FIFO")
          var release = press; release["operation"] = "release"; release["traversalRevision"] = number(down, "sequence")
          var wrongUp = release; wrongUp["contactId"] = foreign["contactId"]
          need(try status(dispatch("transportCueSubmit",wrongUp).get()) == "superseded", "foreign contact cannot release the original audition")
          let held = mode.contains("-held-")
          if !held {
            let up = try dispatch("transportCueSubmit", release).get(); tick(32)
            let ack = try dispatch("transportCueObserve", release).get()
            need(status(ack) == "applied" && number(ack, "sequence") == number(up, "sequence"), "exact release ACK")
          }
          try stereo(left ? 0 : 1, left ? 1 : 0, held || !left, held || left)
          if mode.hasPrefix("cue-cutoff-") {
            let slots = locked { pair!.slots }
            let request = aWire.merging(["primaryTraversal": Int64(slots.0.transport.traversal_revision),
              "peerSourceId": Int64(bID.source), "peerGeneration": Int64(bID.generation),
              "peerTraversal": Int64(slots.1.transport.traversal_revision), "crossfaderSequence": seq]) { x, _ in x }
            let closed = try dispatch("primaryContinue", request).get()
            if held {
              need(status(closed) == "deferred" && closed["drained"] as? Bool == false && calls(3)==0,
                   "held CUE must not drain Continue: \(closed)")
              let up = try dispatch("transportCueSubmit", release).get(); tick(32)
              let ack = try dispatch("transportCueObserve", release).get()
              need(status(ack) == "applied" && number(ack,"sequence") == number(up,"sequence"), "linked Release still admitted")
              try finish(); print("PASS \(mode): no partial close, linked release then explicit drain"); return
            }
            let selected = (closed["terminal"] as? Wire)?["onAir"] as? String
            need(closed["drained"] as? Bool == true && calls(3) == 1 && selected == other,
              "cutoff never promotes a CUE; genuine peer is selectable after release: \(closed)")
            runner!.shutdown(); print("PASS \(mode) selector=\(String(describing:selected)) samples=\(checked) one drain"); return
          }
          let ordinary = try start(side); tick(32)
          need(status(ordinary) == "submitted", "released deck can start")
          try wait("released deck earns its own ordinary Play") {
            let applied = try dispatch(left ? "primarySnapshot" : "deckBObserve", left ? aWire : bWire).get()
            return applied["appliedPlaySequence"] as? Int64 == number(ordinary, "sequence") && applied["playing"] as? Bool == true
          }
          let cueTarget: Wire = ["token":token, "slot":side, "targetFrame":0.0]
          need(try status(dispatch("transportCueState",cueTarget).get()) == "ready", "arm rolling physical CUE")
          try idle("refresh input grants")
          send([[left ? 0x90 : 0x91,0x0c,127]]) // No poll or Release before automatic admission.
          let blocked = try fader(0.5, after: seq)
          need(status(blocked) == "unavailable" && blocked["sequence"] == nil, "pending physical CUE excludes entrance")
          let ordinaryCut = try fader(left ? 1 : 0)
          need(number(ordinaryCut,"sequence") == number(ordinary,"sequence") + 1, "manual fader remained independent")
          send([[left ? 0x80 : 0x81,0x0c,0]])
          let moved = try fader(0.5, after: number(ordinaryCut,"sequence"))
          need(status(moved) == "submitted", "ordinary pair can automate the fader")
          try stereo(1, 1, true, true)
          if !left {
            // A retained Release from this assignment must not end a new audition of the same file.
            need(try status(dispatch("deckBDetach", bWire).get()) == "submitted", "retire B")
            tick(32)
            try wait("old B drained") { try status(dispatch("deckBObserve", bWire).get()) == "drained" }
            let replacement = Driver.DeckBSource(source: bID.source, generation: bID.generation + 1)
            _ = try configure(replacement, throughWire: true)
            var fresh = try dispatch("transportCueState", ["token":token,"slot":"B","targetFrame":0.0]).get()
            fresh.removeValue(forKey:"status"); fresh["operation"] = "press"; fresh["targetFrame"] = 0.0
            let newDown = try dispatch("transportCueSubmit", fresh).get(); tick(32)
            need(try dispatch("transportCueObserve", fresh).get()["audition"] as? Bool == true, "replacement audition")
            let stale = dispatch("transportCueSubmit", release)
            let refused: Bool
            switch stale {
            case .failure(let error): refused = error.code == "stale_source" || error.code == "stale_traversal"
            case .success(let wire): refused = wire["sequence"] == nil && status(wire) == "superseded"
            }
            need(refused, "old release must not enter successor FIFO: \(show(stale))")
            let current = try dispatch("deckBObserve", wire(replacement)).get()
            need(current["cueAudition"] as? Bool == true && number(current,"structuralSequence") == number(newDown,"sequence"), "new assignment still held")
            fresh["operation"] = "release"; fresh["traversalRevision"] = number(newDown,"sequence")
            _ = try dispatch("transportCueSubmit", fresh).get(); tick(32)
            need(try status(dispatch("transportCueObserve", fresh).get()) == "applied", "only new assignment's release returned")
          }
          try finish(); print("PASS \(mode) Play=\(number(ordinary,"sequence")) automated=\(number(moved,"sequence")) samples=\(checked)"); return
        }
        _ = try dispatch("play", leased, pump: true).get()
        let bPlay = try dispatch("deckBPlay", bWire.merging(["outputEpoch": epoch, "traversalRevision": bRev]) { x, _ in x }).get()
        need(status(bPlay) == "submitted", "B starts independently")
        tick(16)
        _ = try dispatch("deckBObserve", bWire).get()
        try stereo(1, 1, true, true)
        for left in [true, false] {
          let side = left ? "A" : "B", down: UInt8 = left ? 0x90 : 0x91
          let target: Wire = ["token":token, "slot":side, "targetFrame":0.0]
          var state = try dispatch("transportCueState", target).get()
          for _ in 0..<1200 where status(state) != "stageable" {
            tick(256); state = try dispatch("transportCueState", target).get()
          }
          need(status(state) == "stageable", "anchor evicted from the rolling file window")
          if left { _ = try dispatch("pause", leased, pump: true).get() }
          else { _ = try typedControl(.pause); tick(); _ = try dispatch("deckBObserve", bWire).get() }
          state = try dispatch("transportCueState", target).get()
          need(status(state) == "stageable", "paused away from the anchor")
          var edge = state; edge.removeValue(forKey:"status"); edge["operation"] = "press"; edge["targetFrame"] = 0.0; edge["contactId"] = UUID().uuidString
          send([[down,0x0c,127],[down,0x0c,127]])
          let e = try input(side)
          need(e["operation"] as? String == "cuePress" && number(e,"traversalRevision") == number(edge,"traversalRevision"), "raw unshifted CUE, exact traversal")
          let args = edge.merging(identity(e)) { x,_ in x }
          var wrong = args; wrong.removeValue(forKey:"operation"); wrong.removeValue(forKey:"contactId")
          need(error(dispatch("hotCueSubmit",wrong))?.code == "flx4_expired", "CUE cannot authorize a pad")
          try wait("decode private anchor") {
            let r = try dispatch("transportCueSubmit",args).get(); need(r["sequence"] == nil, "no staging sequence")
            return status(r) == "staged"
          }
          send([left ? [down - 0x10,0x0c,64] : [down,0x0c,0]])
          need(error(dispatch("transportCueCommit",args))?.code == "flx4_expired", "physical up fences already staged commit before next Flutter poll")
          need(try status(dispatch("transportCueCancel",edge).get()) == "cancelled", "cancel private stage")
          if !left {
            var desktop = edge; desktop["contactId"] = UUID().uuidString
            try wait("desktop B staged while still paused") { try status(dispatch("transportCueSubmit",desktop).get()) == "staged" }
            let slots = locked { pair!.slots }
            let request = aWire.merging(["primaryTraversal": Int64(slots.0.transport.traversal_revision),
              "peerSourceId": Int64(bID.source), "peerGeneration": Int64(bID.generation),
              "peerTraversal": number(edge,"traversalRevision")]) { x, _ in x }
            let refusal = try dispatch("primaryContinue",request).get()
            need(status(refusal) == "deferred" && refusal["drained"] as? Bool == false && calls(3)==0,
                 "desktop stage still owes B Commit without a raw down")
            need(try status(dispatch("transportCueCancel",desktop).get()) == "cancelled", "desktop stage remains cancellable")
          }
          send([[down,0x0c,127]])
          edge["contactId"] = UUID().uuidString
          let fresh = try input(side), held = edge.merging(identity(fresh)) { x,_ in x }
          try wait("fresh still-held stage") { try status(dispatch("transportCueSubmit",held).get()) == "staged" }
          var oldContact = edge; oldContact["contactId"] = args["contactId"]
          need(try status(dispatch("transportCueObserve",oldContact).get()) == "not_submitted", "old unadmitted press did not enter FIFO")
          _ = try dispatch("transportCueCancel",oldContact).get()
          let admitted = try dispatch("transportCueCommit", held).get(), seq = number(admitted,"sequence")
          need(status(admitted) == "submitted", "atomic window + press")
          need(holdSigned(32, 3) == 0, "entered returning block")
          let pending = try dispatch("transportCueObserve",edge).get(); finishSigned()
          need(status(pending) == "pending", "no pre-ACK cursor credit even without a submit reply")
          let ack = try dispatch("transportCueObserve",edge).get()
          need(status(ack) == "applied" && number(ack,"sequence") == seq && ack["audition"] as? Bool == true, "exact paused audition receipt")
          try stereo(1,1,true,true)
          if left {
            send([[0x90,0x36,127]]); flx4.service()
            need(locked { jogCalls.last?.1.operation == UInt32(SQ_TRANSPORT_TOP_BEGIN) && jogCalls.last?.2 == UInt32(SQ_TRANSPORT_JOG_CUE_CONFLICT) && jogCalls.last?.3 == 0 }, "conflicting top grab reached native without sequence")
            _ = try dispatch("snapshot",leased).get()
            need(calls(3) == 0, "jog conflict does not close the output")
          }
          let contact = try poll()["cueContacts"] as? [String:String]
          need(contact?[side] == fresh["intent"] as? String, "receipt does not retire held contact")
          send([left ? [down,0x0c,0] : [down - 0x10,0x0c,64]])
          need((try poll()["cueContacts"] as? [String:String])?[side] == nil, "physical release observable after ACK")
          var release = edge; release["operation"] = "release"; release["traversalRevision"] = seq
          _ = try dispatch("deckBObserve", bWire).get()
          let up = try dispatch("transportCueSubmit",release).get(); tick(11)
          release["sequence"] = number(up,"sequence")
          need(try status(dispatch("transportCueObserve",release).get()) == "applied", "exact release receipt")
          try stereo(1,1,!left,left)
          _ = try dispatch("transportCueState",target).get()
          let slots = locked { pair!.slots }
          need((left ? slots.0 : slots.1).transport.source_frame == 0, "returned to loaded anchor")
          if left {
            let count = locked { jogCalls.count }
            flx4.service(); tick(3)
            need(locked { jogCalls.count == count }, "releasing CUE cannot replay the rejected grab")
            send([[0x90,0x36,0]]); flx4.service()
            send([[0x90,0x36,127]]); flx4.service(); tick(3)
            need(locked { jogCalls.last?.1.operation == UInt32(SQ_TRANSPORT_TOP_BEGIN) && jogCalls.last?.2 == UInt32(SQ_TRANSPORT_OK) }, "fresh paused grab works")
            send([[0x90,0x36,0]]); flx4.service(); tick(3)
            _ = try dispatch("play",leased,pump:true).get()
          }
        }
        send([[0x92,0x0c,127],[0x90,0x48,127],[0xb0,0x0c,127]]); try idle("unverified alternatives refused")
        let target: Wire = ["token": token, "slot": "B", "targetFrame": 0.0]
        var press = try dispatch("transportCueState", target).get()
        press.removeValue(forKey: "status"); press["operation"] = "press"; press["targetFrame"] = 0.0
        send([[0x91, 0x0c, 127]])
        let retired = try input("B")
        try route(false)
        need(error(dispatch("transportCueSubmit", press))?.code == "flx4_expired", "closed desktop route cannot press")
        try route(true); try idle("renew pair")
        send([[0x91, 0x0c, 127]]); try idle("held B cannot rearm after route retirement")
        need(error(dispatch("transportCueSubmit", press.merging(identity(retired)) { x,_ in x }))?.code == "flx4_expired", "old physical B offer cannot enter renewed visit")
        send([[0x81, 0x0c, 64]])
        let resident = try dispatch("transportCueSubmit", press).get(), residentSeq = number(resident, "sequence")
        tick(8); need(try status(dispatch("transportCueObserve", press).get()) == "applied", "renewed desktop press")
        try stereo(1, 1, true, true)
        _ = try dispatch("deckBObserve", bWire).get()
        try route(false)
        var release = press; release["traversalRevision"] = residentSeq; release["operation"] = "release"
        let up = try dispatch("transportCueSubmit", release).get(); release["sequence"] = number(up, "sequence")
        tick(8); need(try status(dispatch("transportCueObserve", release).get()) == "applied", "old exact return still owed on route retirement")
        try stereo(1, 1, true, false)
        try finish(); print("PASS \(mode): both raw release encodings, evicted A/B, cancelled and applied Commit, exact stereo and peer, \(checked) samples")
        return
      }
      if fourBeat || mode == "flx4-manual-loop" {
        need(active["manualLoopVersion"] as? Int == 1, "real optional manual loop ABI")
        _ = try configure(bID, throughWire: true)
        try idle("arm ready pair")
        send([[0x90, 0x0b, 127], [0x91, 0x0b, 127]])
        // Independent contacts with identical timestamps are not ordered by slot.
        for _ in 0..<2 {
          let e = try poll()
          if e["slot"] as? String == "A" { try playA(e, true) }
          else { try playB(e, bID, number(try dispatch("deckBObserve", bWire).get(), "traversalRevision"), true) }
        }
        try stereo(1, 1, true, true)
        func cursors(_ left: Bool) throws -> (Double, Double) {
          _ = try dispatch("mixerState", leased).get()
          let slots = locked { pair!.slots }
          let a = slots.0.transport.source_frame, b = slots.1.transport.source_frame
          return left ? (a, b) : (b, a)
        }
        if fourBeat {
          let old = mode.contains("-old-"), left = mode.hasSuffix("-a"), slot = left ? "A" : "B"
          let down: UInt8 = left ? 0x90 : 0x91
          let deck = left ? aPCM : bPCM, peer = left ? bPCM : aPCM
          need(deck.frames == 96000 && peer.frames == 96000 && deck.rate == 48000 && peer.rate == 48000, "prepared Queue fixture geometry")
          let data = try Data(contentsOf: fixture.appendingPathComponent("requests.json"))
          let tape = (try JSONSerialization.jsonObject(with: data) as! [Wire]).filter { $0["slot"] as? String == slot }
          need(tape.count == 4, "mounted range/Exit from each input")
          var start = 0, end = 0
          var retiredExit: Wire?
          for (index, row) in tape.enumerated() {
            let range = index % 2 == 0, physical = index >= 2, op = range ? "range" : "exit"
            need(row["operation"] as? String == op && (row["flx4Intent"] != nil) == physical, "routed command order")
            var args = try dispatch("loopState", ["slot":slot,"token":token]).get()
            need(status(args) == "ready" && (args["beatLoop"] as? Bool == true) == !old, "optional ABI discovery")
            args["status"] = nil; args["operation"] = op
            if range {
              start = Int(number(row,"loopInFrame")); end = Int(number(row,"loopOutFrame"))
              args["loopInFrame"] = Double(start); args["loopOutFrame"] = Double(end)
            }
            let (before, other) = try cursors(left)
            if old {
              let frontier = locked { pair!.slots.0.transport.accepted_structural_sequence }
              need(error(dispatch("loopSubmit",args))?.code == "beat_loop_unavailable", "older host refuses range")
              send([[down,0x4d,100]])
              let edge = try input(slot)
              need(edge["operation"] as? String == "exit", "older image keeps manual-only 4D")
              need(error(dispatch("loopSubmit",args.merging(identity(edge)) { x,_ in x }))?.code == "flx4_expired", "old offer cannot start range")
              send([[down,0x4d,0]])
              let (after,p) = try cursors(left)
              need(after == before && p == other && locked { pair!.slots.0.transport.accepted_structural_sequence == frontier }, "absence enqueues nothing")
              break
            }
            if !range && !physical {
              // Issue Exit, then let a pointer Exit win without changing traversal.
              send([[down,0x4d,100]]); retiredExit = try input(slot)
              need(retiredExit?["operation"] as? String == "exit", "captured Exit before pointer release")
              send([[down,0x4d,0]])
            } else if range && physical, let retiredExit {
              need(error(dispatch("loopSubmit",args.merging(identity(retiredExit)) { x,_ in x }))?.code == "flx4_expired", "old Exit cannot spend a fresh idle range")
            }
            var rotary: Wire?
            if physical {
              let e: Wire
              if range {
                visit["browserRevision"] = Int64(23)
                try idle("arm current browser before mixed packet")
                // One timestamp, same slot. Only the idle envelope may carry
                // the turn; a Load behind an unpainted turn is never queued.
                let cueTarget: Wire = ["token":token,"slot":slot,"targetFrame":before]
                var cuePress = try dispatch("transportCueState", cueTarget).get()
                need(status(cuePress) == "ready", "resident CUE on the same loop traversal")
                cuePress["status"] = nil; cuePress["operation"] = "press"; cuePress["targetFrame"] = before
                send([[0xb6,0x40,1],[down,0x4d,100],[down+0x20,0x07,0],[down,0x0c,127],[0x96,0x47,127],[down,0x4d,100]])
                let offers = [try input(slot), try input(slot), try input(slot)]
                need(offers.allSatisfy { $0["browse"] == nil }, "performance before browse")
                guard let knob = offers.first(where: { $0["operation"] as? String == "eqHigh" }),
                      let loop = offers.first(where: { $0["operation"] as? String == "range" }),
                      let cue = offers.first(where: { $0["operation"] as? String == "cuePress" }) else { fatalError("distinct rotary, range and CUE offers") }
                need(number(cue,"traversalRevision") == number(loop,"traversalRevision"), "shared traversal does not grant a sibling operation")
                need(error(dispatch("loopSubmit",args.merging(identity(cue)) { _,new in new }))?.code == "flx4_expired" &&
                     error(dispatch("transportCueSubmit",cuePress.merging(identity(loop)) { _,new in new }))?.code == "flx4_expired", "swapped CUE and range IDs cannot submit")
                e = loop
                need(knob["value"] as? Double == -6 && knob["traversalRevision"] == nil, "captured high shelf")
                rotary = ["token":token,"slot":slot,"slot"+slot:knob["slot"+slot]!,"outputEpoch":epoch,
                          "operation":"eqHigh","value":-6.0,"flx4Intent":knob["intent"]!]
                need(error(dispatch("loopSubmit",args.merging(identity(knob)) { _,new in new }))?.code == "flx4_expired" &&
                     error(dispatch("mixerSubmit",rotary!.merging(identity(loop)) { _,new in new }))?.code == "flx4_expired", "swapped range/shelf IDs cannot submit")
                let next = try poll(), turn = next["browse"] as? Wire
                need(status(next) == "idle" && turn?["action"] as? String == "turn" && turn?["steps"] as? Int == 1 &&
                     turn?["revision"] as? Int64 == 23 && turn?["slot"+slot] as? [String:Int64] == knob["slot"+slot] as? [String:Int64], "one retained rendered turn")
                need((next["cueContacts"] as? [String:String])?[slot] == cue["intent"] as? String, "idle browse delivery preserves the held CUE")
                send([[down,0x0c,0]])
                let released = try poll()
                need(released["browse"] == nil && (released["cueContacts"] as? [String:String])?[slot] == nil, "CUE up; no Load behind turn")
                need(error(dispatch("transportCueSubmit",cuePress.merging(identity(cue)) { _,new in new }))?.code == "flx4_expired", "released CUE cannot spend the still-live range or shelf")
              } else {
                send([[down,0x4d,100],[down,0x4d,100]])
                e = try input(slot)
              }
              need(e["operation"] as? String == op && number(e,"traversalRevision") == number(args,"traversalRevision"),"4D contact captured exact operation")
              args["flx4Intent"] = e["intent"]; try idle("held repeat refused")
              send([range ? [down,0x4d,0] : [down-0x10,0x4d,32]])
            }
            let submit = try dispatch("loopSubmit",args).get(), sequence = number(submit,"sequence")
            need(status(submit) == "submitted", "admitted once")
            if physical { need(error(dispatch("loopSubmit",args))?.code == "flx4_expired","spent offer") }
            args["flx4Intent"] = nil; args["sequence"] = sequence
            need(try status(dispatch("loopObserve",args).get()) == "pending", "no pre-block settlement")
            var rendered = 0
            let length = end - start, frames = range ? length + 37 : 57
            while rendered < frames {
              let n = min(191,frames-rendered); tick(UInt32(n))
              for i in 0..<n { for ch in 0..<2 {
                let elapsed = rendered + i
                let at = range ? Double(start + elapsed % length) : before + Double(elapsed)
                let expected = deck.sample(at,ch) + peer.sample(other + Double(elapsed),ch)
                need(sample(UInt32(2*i+ch)).bitPattern == expected.bitPattern, "prepared stereo/peer mismatch")
                checked += 1
              } }
              rendered += n
            }
            let ack = try dispatch("loopObserve",args).get(), (after,p) = try cursors(left)
            need(status(ack) == "applied" && number(ack,"sequence") == sequence && number(ack,"structuralSequence") >= sequence && ack["operation"] as? String == op &&
              ack["loopInFrame"] as? Double == (range ? Double(start) : -1) && ack["loopOutFrame"] as? Double == (range ? Double(end) : -1),"exact applied pair")
            need(p == other + Double(frames) && after == (range ? Double(start+37) : before + Double(frames)),"nonzero wrap or linear Exit")
            if let rotary {
              // The first wrap above was dry. Consume the independent shelf,
              // then compare the next wrap with the unchanged linear peer.
              let seq = number(try dispatch("mixerSubmit",rotary).get(),"sequence")
              need(try status(mixerAck(seq)) == "pending", "shelf waits for callback")
              var advance = end - Int(after) - 37
              while advance > 0 { let n = min(191, advance); tick(UInt32(n)); advance -= n }
              let applied = try mixerAck(seq), (near, peerAt) = try cursors(left)
              need(status(applied) == "applied" && number(applied,"sequence") == seq && near == Double(end-37), "exact shelf ACK before wrap")
              tick(128)
              let k = tan(Double.pi * 2500 / 48000), g = pow(10.0, -6.0/20) - 1
              var nonDry = false
              for ch in 0..<2 {
                var x1 = 0.0, y1 = 0.0
                for i in -1024..<128 {
                  let at = start + (Int(near) - start + i) % length
                  let x = Double(deck.sample(Double(at),ch)), y = (x-x1+(1-k)*y1)/(1+k)
                  x1 = x; y1 = y
                  if i < 0 { continue }
                  let dry = Double(peer.sample(peerAt+Double(i),ch)) + x
                  let actual = Double(sample(UInt32(i*2+ch)))
                  need(abs(actual-(dry+g*y)) < 1e-7, "shelf across range wrap + independent peer")
                  if abs(actual-dry) > 1e-6 { nonDry = true }
                  checked += 1
                }
              }
              need(nonDry, "non-neutral shelf changed returned PCM")
              send([[0xb6,0x40,1],[down+0x20,0x07,64]])
              let neutral = try input(slot)
              need(neutral["operation"] as? String == "eqHigh" && neutral["value"] as? Double == 0 && neutral["browse"] == nil,
                   "fresh neutral detent does not drain a turn")
              visit["browserRevision"] = Int64(24)
              let repainted = try poll()
              let capturedTurn = repainted["browse"] as? Wire
              need(status(repainted) == "idle" && capturedTurn?["action"] as? String == "turn" &&
                   capturedTurn?["steps"] as? Int == 1 && capturedTurn?["revision"] as? Int64 == 23,
                   "relative turn retains its capture revision across repaint")
              need(try poll()["browse"] == nil, "repaint cannot replay the turn")
              let reset = rotary.merging(["value":0.0,"flx4Intent":neutral["intent"]!]) { _,new in new }
              let resetSeq = number(try dispatch("mixerSubmit",reset).get(),"sequence")
              for _ in 0..<6 { tick(191) }
              need(try status(mixerAck(resetSeq)) == "applied", "restore flat before independent Exit")
            }
          }
          try finish()
          print("PASS \(mode): mounted bounds \(start)..\(end), stereo samples \(checked), one drain")
          return
        }
        for left in [true, false] {
          let side = left ? "A" : "B", down: UInt8 = left ? 0x90 : 0x91
          let discovery: Wire = ["slot": side, "token": token]
          let key = try dispatch("loopState", discovery).get()
          func args(_ op: String) -> Wire { key.merging(["operation": op]) { _, new in new } }
          if !left {
            let oversized = args("range").merging(["loopInFrame": 0.0, "loopOutFrame": Double(bPCM.frames)]) { _, new in new }
            let (cursor, peerCursor) = try cursors(left)
            let frontier = locked { pair!.slots.1.transport.accepted_structural_sequence }
            need(error(dispatch("loopSubmit", oversized))?.code == "loop_range_unavailable", "specific in-file range refusal")
            let (after, other) = try cursors(left)
            need(after == cursor && other == peerCursor && locked { pair!.slots.1.transport.accepted_structural_sequence } == frontier,
                 "unavailable range does not enqueue or move either deck")
          }
          func mark(_ op: String) throws -> Wire {
            let seq = number(try dispatch("loopSubmit", args(op)).get(), "sequence")
            tick(16)
            let ack = try dispatch("loopObserve", args(op).merging(["sequence": seq]) { _, new in new }).get()
            need(status(ack) == "applied", "pointer mark settled")
            return ack
          }
          let issuedNote: UInt8 = left ? 0x11 : 0x10, pendingNote: UInt8 = left ? 0x10 : 0x11
          let issuedOp = left ? "out" : "in"
          send([[down, issuedNote, 127]]) // Keep OUT physically down across the first IN on A.
          if !left { send([[down, issuedNote, 0]]) }
          let beforeIn = try poll()
          // A different contact cannot invalidate the issued one by itself.
          send([[down, pendingNote, 127], [down, pendingNote, 0]])
          let first = try mark("in")
          let marked = try dispatch("loopState", discovery).get()
          need(number(key,"traversalRevision") == number(marked,"traversalRevision"), "IN did not change traversal")
          if status(beforeIn) == "intent" {
            need(beforeIn["operation"] as? String == issuedOp && beforeIn["slot"] as? String == side, "original physical loop contact")
            let stale = dispatch("loopSubmit", args(issuedOp).merging(identity(beforeIn)) { _, new in new })
            need(error(stale)?.code == "flx4_expired", "issued pre-IN \(issuedOp) reached later pointer mark: \(show(stale))")
          } else { need(left && status(beforeIn) == "idle", "only an ineligible OUT may be absent") }
          try idle("pending contact cannot be issued against a later IN")
          if left {
            send([[down, issuedNote, 127]])
            try idle("held OUT repeat cannot retarget the later IN")
            send([[down - 0x10, issuedNote, 0]])
          }
          send([[down, 0x11, 127], [down, 0x11, 0]])
          let out = try input(side)
          send([[down, 0x10, 127], [down, 0x10, 0]])
          let redo = try input(side)
          let second = try mark("in")
          need(second["loopInFrame"] as? Double != first["loopInFrame"] as? Double, "same traversal re-marked at a new frame")
          let renewed = try dispatch("loopState", discovery).get()
          need(number(out,"loopMarkSequence") == number(first,"sequence") &&
               number(redo,"loopMarkSequence") == number(first,"sequence") &&
               number(renewed,"loopMarkSequence") == number(second,"sequence") &&
               number(renewed,"traversalRevision") == number(marked,"traversalRevision"), "distinct exact mark receipts on unchanged traversal")
          for (op, edge) in [("out",out),("in",redo)] {
            need(error(dispatch("loopSubmit", args(op).merging(identity(edge)) { _, new in new }))?.code == "flx4_expired", "issued edge cannot spend replacement mark")
          }
          print("MARK \(side) traversal=\(number(renewed,"traversalRevision")) receipts=\(number(first,"sequence"))->\(number(second,"sequence")); stale pending/issued refused")
          _ = try mark("exit")
        }
        var loopRequest: Int64 = 0
        for physical in [false, true] { for left in [true, false] {
          let slot = left ? "A" : "B", down: UInt8 = left ? 0x90 : 0x91
          func submit(_ op: String, note: UInt8, frames: UInt32) throws -> Wire {
            let s = try dispatch("loopState", ["slot":slot, "token":token]).get()
            need(status(s) == "ready", "exact loop discovery")
            var args = s; args.removeValue(forKey:"status"); args["operation"] = op
            if physical {
              send([[down, note, 127], [down, note, 127]])
              let offer = try input(slot)
              need(offer["operation"] as? String == op && number(offer,"traversalRevision") == number(s,"traversalRevision"), "captured operation/traversal")
              args["flx4Intent"] = offer["intent"]
              var wrong = args; wrong["operation"] = op == "in" ? "exit" : "in"
              need(error(dispatch("loopSubmit", wrong))?.code == "flx4_expired", "another operation cannot spend edge")
              send([[down, note, 127]])
              try idle("held edge cannot repeat")
              send([op == "out" ? [down, note, 0] : [down - 0x10, note, 1]])
            }
            loopRequest += 1; args["loopRequest"] = loopRequest
            let submit = try dispatch("loopSubmit", args).get()
            let seq = number(submit,"sequence")
            need(status(submit) == "submitted", "manual action admitted")
            var recovery = args; recovery["flx4Intent"] = nil
            if !physical {
              loopRequest += 1
              var missed = recovery; missed["loopRequest"] = loopRequest
              need(try status(dispatch("loopObserve", missed).get()) == "not_submitted", "newer absence doesn't erase an admission")
            }
            let resolved = try dispatch("loopObserve", recovery).get()
            need(status(resolved) == "submitted" && number(resolved, "loopRequest") == number(recovery, "loopRequest") &&
              number(resolved, "sequence") == seq, "recover exact admission without its returned sequence")
            if !physical {
              need(try number(dispatch("loopSubmit", args).get(), "sequence") == seq, "duplicate returns same admission")
              var foreign = recovery; foreign["operation"] = op == "exit" ? "in" : "exit"
              need(error(dispatch("loopObserve", foreign))?.code == "loop_request_mismatch", "ID cannot alias another operation")
            }
            if physical { need(error(dispatch("loopSubmit", args))?.code == "flx4_expired", "edge spent") }
            args.removeValue(forKey:"flx4Intent"); args["sequence"] = seq
            need(try status(dispatch("loopObserve", args).get()) == "pending", "no pre-block receipt")
            tick(frames)
            let ack = try dispatch("loopObserve", args).get()
            need(status(ack) == "applied" && number(ack,"sequence") == seq && number(ack,"structuralSequence") >= seq && ack["operation"] as? String == op, "exact receipt")
            return ack
          }
          let (lo, _) = try cursors(left)
          let marked = try submit("in", note: 0x10, frames: 39)
          let (hi, peer) = try cursors(left)
          need(marked["loopInFrame"] as? Double == lo && hi == lo + 39, "exact IN")
          let armed = try submit("out", note: 0x11, frames: 48)
          need(armed["loopInFrame"] as? Double == lo && armed["loopOutFrame"] as? Double == hi, "exact OUT")
          for i in 0..<48 { for ch in 0..<2 {
            let d = (left ? aPCM : bPCM).sample(lo + Double(i % 39), ch)
            let p = (left ? bPCM : aPCM).sample(peer + Double(i), ch)
            need(sample(UInt32(2*i+ch)).bitPattern == (d+p).bitPattern, "wrapped deck + advancing peer stereo")
            checked += 1
          } }
          let (after, other) = try cursors(left)
          need(after == lo + 9 && other == peer + 48, "wrap overshoot; peer never wrapped")
          _ = try submit("exit", note: 0x4d, frames: 48)
          let (exited, peerExit) = try cursors(left)
          need(exited == after + 48 && peerExit == other + 48, "EXIT without jump")
        } }
        send([[0x90, 0x50, 127], [0x91, 0x51, 127], [0x92, 0x11, 127], [0xb1, 0x4d, 127]])
        try idle("shifted, neighboring channel and CC do not trigger loop controls")
        func inArgs() throws -> Wire {
          var state = try dispatch("loopState", ["slot": "B", "token": token]).get()
          need(status(state) == "ready", "ready for new B contact")
          state.removeValue(forKey: "status"); state["operation"] = "in"
          return state
        }
        let old = try inArgs()
        loopRequest += 1
        var missing = old; missing["loopRequest"] = loopRequest
        need(try status(dispatch("loopObserve", missing).get()) == "not_submitted", "confirmed nonadmission")
        need(error(dispatch("loopSubmit", missing))?.code == "loop_request_closed", "late submit fenced")
        send([[0x91, 0x10, 127]])
        let e = try input("B"), oldTime = locked { midiTime }
        try route(false)
        need(error(dispatch("loopSubmit", old))?.code == "flx4_expired", "closed desktop route cannot submit")
        try route(true)
        need(error(dispatch("loopSubmit", old.merging(identity(e)) { x, _ in x }))?.code == "flx4_expired", "old packet cannot cross route ABA")
        let detached = try dispatch("deckBDetach", bWire).get()
        need(status(detached) == "submitted", "retire held B")
        tick(16)
        try wait("old B drained") { try status(dispatch("deckBObserve", bWire).get()) == "drained" }
        _ = try configure(Driver.DeckBSource(source: bID.source, generation: bID.generation + 1), throughWire: true)
        try idle("arm same-source successor")
        let fresh = try inArgs()
        send([[0x91, 0x10, 127]]); try idle("replacement does not rearm a held loop note")
        send([[0x81, 0x10, 0], [0x91, 0x11, 127]], at: oldTime)
        try idle("first delivery of old timestamp cannot target replacement")
        send([[0x81, 0x10, 0], [0x91, 0x10, 127]])
        let next = try input("B")
        let accepted = try dispatch("loopSubmit", fresh.merging(identity(next)) { x, _ in x }).get()
        tick(1)
        need(try status(dispatch("loopObserve", fresh.merging(["sequence":number(accepted,"sequence")]) { x, _ in x }).get()) == "applied", "fresh replacement edge and exact receipt")
        try finish()
        print("PASS \(mode): both decks, pointer/packet, exact nonzero wrap/peer stereo, \(checked) samples, one drain")
        return
      }
      if pflCase {
        let assignment = try configure(bID, throughWire: true)
        _ = try dispatch("play", leased, pump: true).get()
        try idle("arm both exact slots")
        let ak = ["sourceId": Int64(19), "generation": Int64(5)]
        let bk = ["sourceId": Int64(bID.source), "generation": Int64(bID.generation)]
        let cross: Wire = ["token": token, "outputEpoch": epoch, "slotA": ak, "slotB": bk, "operation": "crossfader"]
        func master(_ x: Double) throws -> Int64 {
          let submit = try dispatch("mixerSubmit", cross.merging(["value": x]) { _, new in new }).get()
          need(status(submit) == "submitted", "endpoint admitted")
          for _ in 0..<4 { tick(256) } // Settle the full-width master slew separately from ACK.
          return number(submit, "sequence")
        }
        func cue(_ side: String, _ on: Bool) throws -> Wire {
          let key = side == "A" ? ak : bk
          let op = try input(side)
          need(op["operation"] as? String == "pfl" && op["value"] == nil && op["slot"+side] as? [String:Int64] == key,
               "disjoint CH CUE offer")
          let k = leased.merging(key) { _,new in new }.merging(["slot": side, "outputEpoch": epoch]) { _,new in new }
          let args = k.merging(["enabled":on,"flx4Intent":op["intent"]!]) { _,new in new }
          let wrong = k.merging(["flx4Intent":op["intent"]!,"traversalRevision":assignment]) { _,new in new }
          if side == "B" { need(error(dispatch("deckBPlay", wrong))?.code == "flx4_expired", "PFL ID cannot play B") }
          let seq = number(try dispatch("pflSubmit", args).get(), "sequence")
          let read = k.merging(["sequence":seq]) { _,new in new }
          need(try status(dispatch("pflObserve",read).get()) == "pending", "not an immediate selection")
          need(holdSigned(32, 3) == 0, "split callback held after snapshot, before ACK")
          let held = try dispatch("pflObserve",read).get()
          finishSigned()
          need(status(held) == "pending", "pre-ACK snapshot does not light headphones")
          need(error(dispatch("pflSubmit",args))?.code == "flx4_expired", "spent once")
          return read
        }
        func cueAck(_ read:Wire, _ on:Bool) throws {
          let ack = try dispatch("pflObserve", read).get(), seq = number(read,"sequence")
          need(status(ack)=="applied" && ack["enabled"] as? Bool == on && number(ack,"sequence")==seq && number(ack,"structuralSequence")>=seq, "exact PFL receipt")
        }
        var frames = 0
        func checkBuses(masterB:Bool, phonesA:Bool, phonesB:Bool, playingB:Bool) throws {
          _ = try dispatch("mixerState", leased).get()
          let cursors = locked { (pair!.slots.0.transport.source_frame,pair!.slots.1.transport.source_frame) }
          tick(64)
          for i in 0..<64 { for ch in 0..<2 {
            let a = aPCM.sample(cursors.0+Double(i),ch), b = playingB ? bPCM.sample(cursors.1+Double(i),ch) : 0
            need(sample(UInt32(4*i+ch)).bitPattern == (masterB ? b : a).bitPattern &&
              sample(UInt32(4*i+ch+2)).bitPattern == ((phonesA ? a : 0)+(phonesB ? b : 0)).bitPattern, "bus at block \(frames) frame \(i) channel \(ch) cursors \(cursors) got \(sample(UInt32(4*i+ch)))/\(sample(UInt32(4*i+ch+2))) expected \(masterB ? b:a)/\((phonesA ? a:0)+(phonesB ? b:0))")
          } }
          frames += 64
        }
        if mode == "flx4-pfl-delayed-up" {
          send([[0x91,0x54,127]])
          _ = try input("B")
          let oldUp = locked { midiTime += 1_000_000; return midiTime }
          locked { midiTime += 1_000_000 }; try route(false); try route(true)
          try idle("renew channel cue route")
          send([[0x91,0x54,0]], at: oldUp)
          try idle("older route release clears contact only")
          send([[0x91,0x54,127]])
          let read = try cue("B", true); try cueAck(read, true)
          send([[0x91,0x54,0]], at: oldUp)
          send([[0x91,0x54,127]])
          try idle("older Up cannot clear the successor hold")
          send([[0x91,0x54,0],[0x91,0x54,127]])
          let off = try cue("B", false); try cueAck(off, false)
          let closed = try dispatch("close",leased).get()
          need(closed["drained"] as? Bool == true && calls(3) == 1 && reset() == 0, "one split-output drain")
          runner!.shutdown(); print("PASS \(mode)"); return
        }
        if mode.hasPrefix("flx4-pfl-continue-") {
          let target = try dispatch("transportCueState", ["slot":"B", "token":token, "targetFrame":0.0]).get()
          need(status(target) == "ready", "B CUE ready")
          try idle("arm both inputs before Continue")
          let request = aWire.merging(["primaryTraversal": Int64(locked { pair!.slots.0.transport.traversal_revision }),
            "peerSourceId": Int64(bID.source), "peerGeneration": Int64(bID.generation),
            "peerTraversal": number(target, "traversalRevision")]) { x, _ in x }
          if mode == "flx4-pfl-continue-settled" {
            // Hold the captured request as Dart does during bridge-pin acquisition.
            var press = target; press.removeValue(forKey:"status"); press["operation"] = "press"
            press["targetFrame"] = 0.0; press["contactId"] = UUID().uuidString
            send([[0x91,0x0c,127]])
            let offer = try input("B")
            let down = try dispatch("transportCueSubmit",press.merging(identity(offer)) { x,_ in x }).get(); tick(32)
            need(try dispatch("transportCueObserve",press).get()["audition"] as? Bool == true, "real B Press applied")
            send([[0x81,0x0c,0]])
            var up = press; up["operation"] = "release"; up["traversalRevision"] = number(down,"sequence")
            var stop: Wire = [:]
            try wait("admit linked Release on the post-Press B traversal") {
              _ = try dispatch("deckBObserve", bWire).get()
              stop = try dispatch("transportCueSubmit",up).get()
              if status(stop) == "submitted" { return true }
              let observation = try dispatch("transportCueObserve",up).get()
              need(status(stop) == "pending" && stop["sequence"] == nil && status(observation) == "not_submitted",
                   "only an unadmitted linked Release can retry")
              return false
            }
            tick(32); up["sequence"] = number(stop,"sequence")
            let ack = try dispatch("transportCueObserve",up).get()
            need(status(ack) == "applied" && number(ack,"sequence") == number(stop,"sequence") && ack["audition"] as? Bool == false,
                 "same contact released before Continue dispatch: submit=\(status(stop)) observed=\(status(ack)) seq=\(String(describing:ack["sequence"])) audition=\(String(describing:ack["audition"]))")
            let refused = try dispatch("primaryContinue", request).get()
            need(status(refused) == "deferred" && calls(3) == 0, "completed B CUE traversal cannot drain old Continue")
            let fresh = try dispatch("transportCueState",["slot":"B","token":token,"targetFrame":0.0]).get()
            let rev = number(fresh,"traversalRevision")
            need(rev != number(request,"peerTraversal"), "B traversal really changed")
            let resumed = try dispatch("primaryContinue",request.merging(["peerTraversal":rev]) { _,x in x }).get()
            need(resumed["drained"] as? Bool == true && calls(3)==1 && reset()==0,"only fresh Continue drained")
            print("PASS \(mode): captured Continue rejected after linked raw B Press/Release; fresh traversal drained once"); return
          }
          // Capture Continue on the wire, then deliver a contact before its staging turn.
          let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
          runner!.enqueueNoHALStagingWork { entered.signal(); need(resume.wait(timeout:.now()+3) == .success,"release Continue") }
          need(entered.wait(timeout:.now()+3) == .success,"hold Continue staging")
          let attempt = queue("primaryContinue", request)
          var press = target
          press.removeValue(forKey: "status"); press["operation"] = "press"; press["targetFrame"] = 0.0
          press["contactId"] = UUID().uuidString
          let pending = mode.hasSuffix("desktop") ? queue("transportCueSubmit", press) : nil
          if pending == nil { send([[0x91,0x0c,127]]) }
          resume.signal()
          wait("Continue settled") { attempt() != nil }
          let refusal = try attempt()!.get()
          need(status(refusal) == "deferred" && refusal["drained"] as? Bool == false && calls(3)==0,
               "late pending B must not drain Continue: \(refusal)")
          if let pending {
            wait("original CUE settled") { pending() != nil }
            let down = try pending()!.get(); tick(32)
            let observation = try dispatch("transportCueObserve",press).get()
            need(status(down) == "submitted" && observation["audition"] as? Bool == true,
                 "queued desktop CUE still earns its own ACK")
            let closed = try dispatch("close", leased).get()
            need(closed["drained"] as? Bool == true && calls(3)==1 && reset()==0, "explicit Close drains the held audition")
            print("PASS \(mode): same pending desktop contact reached audition; explicit Close drained"); return
          }
          let offer = try input("B")
          need(offer["operation"] as? String == "cuePress", "original routed B input survived")
          send([[0x81,0x0c,0]])
          let fresh = try dispatch("primaryContinue",request).get()
          need(fresh["drained"] as? Bool == true && calls(3)==1 && reset()==0, "fresh Continue after unsubmitted Up")
          print("PASS \(mode): pending B survived refused Continue; fresh Continue drained once"); return
        }
        let raw = mode.hasPrefix("flx4-pfl-raw-") || mode == "flx4-pfl-retry-expired" || mode == "flx4-pfl-lock-expired"
        if raw || mode.hasPrefix("flx4-pfl-end-") {
          let onMaster = raw || mode == "flx4-pfl-end-master"
          let mixSequence = try master(onMaster ? 0 : 1)
          need(try status(mixerAck(mixSequence)) == "applied", "settled master endpoint")
          send([[0x90,0x54,127]])
          try cueAck(cue("A",true),true)
          let extent = number(active,"sourceFrames")
          var crossingFrames = 0
          var expectedCursor: Int64?
          while true {
            _ = try dispatch("mixerState",leased).get()
            let cursor = locked { Int64(pair!.slots.0.transport.source_frame) }
            if let expectedCursor { need(cursor == expectedCursor, "EOF probe advances one source frame per returned frame") }
            if cursor == extent { break }
            need(cursor >= 0 && cursor < extent, "cursor inside decoded extent")
            let n = min(256, Int(extent - cursor))
            expectedCursor = cursor + Int64(n)
            tick(UInt32(n))
            for i in 0..<n { for ch in 0..<2 {
              let a = aPCM.sample(Double(cursor)+Double(i),ch)
              need(sample(UInt32(4*i+ch)) == (onMaster ? a : 0) && sample(UInt32(4*i+ch+2)) == a,
                   "exact master and phones through EOF")
            } }
            crossingFrames += n
          }
          tick(16)
          let terminalRequest = leased.merging(["terminalObservation":true]) { _,new in new }
          func currentCutoff() throws -> Wire {
            let a = try dispatch("primarySnapshot",aWire).get()
            return terminalRequest.merging(["observedCutoffSequence":number(a,"structuralSequence")]) { _,x in x }
          }
          let automatic = try currentCutoff()
          if raw {
            try wait("real A EOF after the consuming callback") {
              let a = try dispatch("primarySnapshot", aWire).get()
              return a["eof"] as? Bool == true && number(a,"naturalEndCount") == 1
            }
            var press = try dispatch("transportCueState", ["slot":"B", "token":token, "targetFrame":0.0]).get()
            need(status(press) == "ready", "B paused and resident")
            press.removeValue(forKey:"status"); press["operation"] = "press"; press["targetFrame"] = 0.0
            press["contactId"] = UUID().uuidString
            try idle("arm current B")
            if mode == "flx4-pfl-raw-first-frontier" {
              let a = try dispatch("primarySnapshot",aWire).get(), original = number(a,"structuralSequence")
              let missing = try dispatch("close",terminalRequest).get()
              need(missing["drained"] as? Bool == false && calls(3)==0,"unqualified split Close cannot reserve")
              let next = try dispatch("mixerSubmit",cross.merging(["value":0.25]) { _,x in x }).get()
              need(number(next,"sequence") > original, "pair changed since original EOF")
              locked { beforePairPoll = { tick(32) } } // consuming callback before the actual close scope read
              let attempt = try dispatch("close",automatic.merging(["observedCutoffSequence":original]) { _,x in x }).get()
              need(status(attempt) == "deferred" && calls(3)==0 && attempt["deferredCutoffSequence"] == nil,"old first EOF did not reserve or rearm")
              need(try status(mixerAck(number(next,"sequence"))) == "applied", "intervening command applied; same lease live")
              let closed = try dispatch("close",leased).get()
              need(closed["drained"] as? Bool == true && calls(3)==1 && reset()==0,"explicit Close only")
              print("PASS \(mode): intervening mixer callback, original first EOF frontier refused; explicit Close drained"); return
            }
            var issued: Wire?
            let deliverBeforeLock = {
              let returned = DispatchSemaphore(value: 0)
              DispatchQueue.global().async(execute: DispatchWorkItem {
                send([[0x91,0x0c,127]]) // advances the monotonic clock before capture
                returned.signal()
              })
              need(returned.wait(timeout: .now()+3) == .success, "packet callback completed before inbox acquisition")
            }
            if mode == "flx4-pfl-retry-expired" || mode == "flx4-pfl-lock-expired" {
              let retry = mode == "flx4-pfl-retry-expired"
              let a = try dispatch("primarySnapshot", aWire).get()
              let probe = leased.merging(["deferredCutoffSequence": number(a,"structuralSequence")]) { _,new in new }
              let replay = probe.merging(["terminalObservation":true]) { _,new in new }
              if !retry {
                send([[0x91,0x0c,127]])
                need(try status(dispatch("close", automatic).get()) == "deferred", "a legitimate CUE veto")
                send([[0x81,0x0c,0]])
                need(try dispatch("snapshot", probe).get()["deferredCutoffReady"] as? Bool == true, "same EOF owed before expiry")
              }
              var reads = 0
              locked { beforePairPoll = {
                let afterBudget = DispatchTime.now() + .milliseconds(350)
                let hold = { _ = DispatchSemaphore(value: 0).wait(timeout: afterBudget) }
                locked { reads += 1; beforePairPoll = { locked { reads += 1 } } }
                if retry {
                  locked { refuseNextPoll = true }
                  runner!.enqueueNoHALStagingWork { hold() } // BUSY yields before retry.
                } else { packetLock.beforeNextLock(hold) } // Snapshot readable, reservation not entered yet.
              } }
              let refusal = try dispatch("close",retry ? automatic : replay).get()
              let observations = locked { beforePairPoll = nil; return reads }
              need(locked { busyFollowUps } == (retry ? 1 : 0), "only scheduled retry consumed one BUSY scope read")
              need(status(refusal) == "deferred" && refusal["drained"] as? Bool == false && calls(3)==0 && observations==1,
                   "expired cutoff must leave lease live, reads=\(observations) drains=\(calls(3)) reply=\(refusal)")
              locked { beforePairPoll = { locked { reads += 1 } } }
              let ready = try dispatch("snapshot", probe).get()["deferredCutoffReady"] as? Bool
              let repeated = try dispatch("close", replay).get()
              let allReads = locked { beforePairPoll = nil; return reads }
              need(ready != true && status(repeated) == "deferred" && calls(3)==0 && allReads==1,
                   "expiry cannot arm a fresh scope read or drain: ready=\(String(describing:ready)) reads=\(allReads) drains=\(calls(3))")
              send([[0x91,0x0c,127]])
              need(try input("B")["operation"] as? String == "cuePress", "same B still accepts input")
              let explicit = try dispatch("close", leased).get()
              need(explicit["drained"] as? Bool == true && calls(3)==1 && reset()==0,"explicit cleanup retains its own budget")
              print("PASS \(mode): one scope read; no park or drain before explicit Close"); return
            }
            switch mode {
            case "flx4-pfl-raw-cutoff-clock":
              locked { beforePairPoll = {
                need(packetLock.try(), "cutoff native snapshot outside packet lock"); packetLock.unlock()
                packetLock.beforeNextLock(deliverBeforeLock)
              } }
            case "flx4-pfl-raw-poll-clock":
              packetLock.beforeNextLock(deliverBeforeLock)
              issued = try input("B")
            case "flx4-pfl-raw-future":
              send([[0x91,0x0c,127]], at: locked { midiTime + 1_000_000 })
              // A future-at-arrival packet must not become a veto as time advances.
              locked { midiTime += 2_000_000 }
            case "flx4-pfl-raw-close-first": break
            default: send([[0x91,0x0c,127]])
            }
            if mode == "flx4-pfl-raw-explicit" || mode == "flx4-pfl-raw-stop" {
              let malformed = leased.merging(["terminalObservation":1]) { _,new in new }
              need(error(dispatch("close",malformed))?.code == "invalid_arguments" && calls(3)==0,"malformed flag is never explicit cleanup")
              need(error(dispatch("close",["token":UUID().uuidString,"terminalObservation":true]))?.code == "stale_lease" && calls(3)==0,"foreign close")
              if mode.hasSuffix("-stop") { need(try dispatch("park", leased).get()["parked"] as? Bool == true, "Stop parks") }
              let close = try dispatch("close", leased).get()
              need(close["drained"] as? Bool == true && calls(3) == 1 && reset()==0,"explicit close drains despite CUE")
              print("PASS \(mode): explicit retirement supersedes pending B; one drain"); return
            }
            if mode == "flx4-pfl-raw-retired" {
              let old = locked { midiTime }
              let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
              runner!.enqueueNoHALStagingWork { entered.signal(); need(resume.wait(timeout:.now()+6) == .success,"release cutoff") }
              need(entered.wait(timeout:.now()+3) == .success,"cutoff waiting for staging")
              let stale = queue("close", automatic)
              try route(false); try route(true); resume.signal()
              wait("old cutoff settled") { stale() != nil }
              need(try status(stale()!.get()) == "deferred" && calls(3)==0, "old cutoff cannot close reopened route")
              let currentA = try dispatch("primarySnapshot", aWire).get()
              let retry = terminalRequest.merging(["deferredCutoffSequence":number(currentA,"structuralSequence")]) { _,new in new }
              need(try status(dispatch("close",retry).get()) == "deferred" && calls(3)==0,
                   "an outstanding retry cannot recapture the reopened route")
              try idle("retired offer")
              send([[0x81,0x0c,0], [0x91,0x0c,127]], at: old)
              send([[0x91,0x0c]]) // truncated MIDI packet
              send([[0x92,0x0c,127],[0xb1,0x0c,127],[0x91,0x54,127]]) // not transport CUE
            } else if mode == "flx4-pfl-raw-expired" {
              locked { midiTime += 161_000_000 } // Pending downs have the same expiry as poll.
            } else if mode == "flx4-pfl-raw-replaced" {
              need(try status(dispatch("deckBDetach", bWire).get()) == "submitted", "retire old B while held")
              tick(16); try wait("retired B drained") { try status(dispatch("deckBObserve", bWire).get()) == "drained" }
              _ = try configure(Driver.DeckBSource(source:bID.source, generation:bID.generation + 1), throughWire:true)
              // Do not poll away the obsolete pending offer before cutoff checks it.
            } else if mode != "flx4-pfl-raw-close-first" && mode != "flx4-pfl-raw-future" {
              if mode == "flx4-pfl-raw-issued" { issued = try input("B") }
              let refused = try dispatch("close", automatic).get()
              need(refused["status"] as? String == "deferred" && refused["drained"] as? Bool == false && calls(3)==0, "natural close preserves physical CUE before drain")
              if mode == "flx4-pfl-raw-deferred-aba" {
                let owned = number(automatic,"observedCutoffSequence")
                need(number(refused,"deferredCutoffSequence") == owned,"a real CUE veto owns the original route and sequence")
                let probe = leased.merging(["deferredCutoffSequence": owned]) { _,x in x }
                try route(false); try route(true) // identical visible route, no intervening Dart poll
                var reads = 0
                locked { beforePairPoll = { locked { reads += 1 } } }
                let ready = try dispatch("snapshot",probe).get()["deferredCutoffReady"] as? Bool
                let replay = try dispatch("close", probe.merging(["terminalObservation":true]) { _,x in x }).get()
                let total = locked { beforePairPoll = nil; return reads }
                need(ready != true && status(replay) == "deferred" && replay["deferredCutoffSequence"] == nil && total==0 && calls(3)==0,
                     "route ABA cannot renew the original positive CUE deferral")
                let closed = try dispatch("close",leased).get()
                need(closed["drained"] as? Bool == true && calls(3)==1 && reset()==0,"only explicit cleanup drained")
                print("PASS \(mode): old CUE grant cannot read, park or close after route ABA"); return
              }
              if mode == "flx4-pfl-raw-up-before-submit" {
                let a = try dispatch("primarySnapshot", aWire).get()
                let probe = leased.merging(["deferredCutoffSequence":number(a,"structuralSequence")]) { _,new in new }
                func clear() throws -> Bool? { try dispatch("snapshot", probe).get()["deferredCutoffReady"] as? Bool }
                need(try clear() == false && calls(3) == 0, "pending raw Down still owns cutoff; probe must not park")
                send([[0x81,0x0c,0]]) // never polled, never submitted, no new traversal
                need(try clear() == true && calls(3) == 0, "raw Up releases only admission, not output")
                let obsolete = automatic.merging(["observedCutoffSequence":number(a,"structuralSequence") - 1]) { _,new in new }
                need(try status(dispatch("close", obsolete).get()) == "deferred" && calls(3) == 0,
                     "a locally suppressed EOF cannot park a different structural frontier")
                send([[0x91,0x0c,127]]) // A positive probe did not consume the B stamp.
                let retry = probe.merging(["terminalObservation":true]) { _,new in new }
                need(try status(dispatch("close", retry).get()) == "deferred" && calls(3) == 0,
                     "late raw Down still wins at actual reservation")
                send([[0x81,0x0c,0]])
                let closed = try dispatch("close", retry).get()
                need((closed["terminal"] as? Wire)?["onAir"] as? String == "AEnded" && calls(3) == 1,
                     "same returned EOF and one actual drain")
                print("PASS \(mode): raw Up before audition, same returned AEnded, one drain"); return
              }
              let offer = try issued ?? input("B")
              need(offer["operation"] as? String == "cuePress", "same B offer survives")
              send([[0x91,0x54,127]])
              try cueAck(cue("B",true),true)
              let down = try dispatch("transportCueSubmit",press.merging(identity(offer)) { x,_ in x }).get(); tick(32)
              for i in 0..<32 { for ch in 0..<2 {
                need(sample(UInt32(4*i+ch)) == 0 && sample(UInt32(4*i+2+ch)).bitPattern == bPCM.sample(Double(i),ch).bitPattern,
                     "only B audition reaches phones after A EOF")
              } }
              need(try dispatch("transportCueObserve",press).get()["audition"] as? Bool == true, "native audition")
              send([[0x81,0x0c,0]])
              let afterUp = try dispatch("close",automatic).get()
              need(status(afterUp) == "deferred" && calls(3)==0, "raw Up is not the linked Release receipt")
              var up = press; up["operation"] = "release"; up["traversalRevision"] = number(down,"sequence")
              let stop = try dispatch("transportCueSubmit",up).get(); tick(32)
              for i in 0..<128 { need(sample(UInt32(i)) == 0,"both buses silent after Release") }
              let ack = try dispatch("transportCueObserve",up).get()
              need(status(ack)=="applied" && number(ack,"sequence")==number(stop,"sequence") && ack["audition"] as? Bool == false,"linked return")
            }
          }
          let closed: Wire
          if mode == "flx4-pfl-raw-close-first" {
            let entered = DispatchSemaphore(value:0), resume = DispatchSemaphore(value:0)
            locked { beforeTerminalDrain = { entered.signal(); need(resume.wait(timeout:.now()+3) == .success,"packet ingress did not wait on device drain") } }
            let closing = queue("close", automatic)
            need(entered.wait(timeout:.now()+3) == .success,"real drain admitted before raw packet")
            send([[0x91,0x0c,127]]) // Must return while the would-be hardware wait is still held.
            resume.signal(); wait("drained") { closing() != nil }; closed = try closing()!.get()
            need(error(dispatch("flx4Input",visit))?.code == "stale_lease", "late packet cannot revive closed lease")
          } else { closed = try dispatch("close", currentCutoff()).get() }
          let terminal = closed["terminal"] as? Wire
          need(closed["drained"] as? Bool == true && calls(3)==1 && reset()==0 && crossingFrames>0, "one real drain after EOF")
          let auditioned = ["flx4-pfl-raw-pending", "flx4-pfl-raw-issued",
                            "flx4-pfl-raw-cutoff-clock", "flx4-pfl-raw-poll-clock"].contains(mode)
          need(onMaster && !auditioned && mode != "flx4-pfl-raw-replaced" ? terminal?["onAir"] as? String == "AEnded" : terminal == nil,
               "only a returned master crossing grants natural Next")
          print("PASS \(mode): \(crossingFrames) exact four-channel frames through EOF, selector \(terminal?["onAir"] ?? "unavailable")")
          return
        }
        // Hold Runner staging (not the owner lane or audio callback). Both
        // route ACKs overtake the desktop write; neither ingress can rebind.
        let k = leased.merging(ak) { _, new in new }.merging(["slot":"A", "outputEpoch":epoch]) { _, new in new }
        let select = k.merging(["enabled":true]) { _, new in new }
        func frontier() throws -> UInt64 {
          _ = try dispatch("mixerState", leased).get()
          return locked { pair!.slots.0.transport.accepted_structural_sequence }
        }
        let before = try frontier()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        runner!.enqueueNoHALStagingWork {
          entered.signal(); need(release.wait(timeout: .now() + 6) == .success, "release PFL staging")
        }
        need(entered.wait(timeout: .now() + 3) == .success, "entered real Runner staging")
        let oldPointer = queue("pflSubmit", select)
        let blendArgs = k.merging(["masterShare":0.5]) { _, new in new }
        let oldBlend = mode == "flx4-pfl-blend" ? queue("pflBlendSubmit", blendArgs) : nil
        try route(false)
        let closedPointer = queue("pflSubmit", select)
        try route(true)
        need(oldPointer() == nil && closedPointer() == nil, "rapid reopen precedes both dispatches")
        release.signal()
        wait("both pointer outcomes") { oldPointer() != nil && closedPointer() != nil }
        need(error(oldPointer()!)?.code == "flx4_expired" && error(closedPointer()!)?.code == "flx4_expired", "old and closed desktop PFL cannot cross reopen")
        if let oldBlend { need(error(oldBlend()!)?.code == "flx4_expired", "blend cannot cross route ABA") }
        need(try frontier() == before, "no native write from either stale pointer")
        // Now retire the route *inside* PFL preflight, after the owner accepted
        // the ingress token. Neither route reply can pass this owner turn.
        let preflight = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        locked { beforePairPoll = {
          preflight.signal(); need(resume.wait(timeout: .now() + 6) == .success, "release PFL preflight")
        } }
        let enteredPointer = queue("pflSubmit", select)
        need(preflight.wait(timeout: .now() + 3) == .success, "entered native PFL preflight")
        let closing = queue("flx4RouteAuthority", ["active":false])
        let reopening = queue("flx4RouteAuthority", ["active":true])
        need(flx4.hotCueInputEpoch == nil && closing() == nil && reopening() == nil, "rapid reopen remains closed before owner turnover")
        resume.signal()
        wait("retire preflight and reopen") { enteredPointer() != nil && closing() != nil && reopening() != nil }
        _ = try closing()!.get(); _ = try reopening()!.get()
        need(error(enteredPointer()!)?.code == "flx4_expired", "recheck pointer grant immediately before mixer write")
        need(try frontier() == before, "cutoff in preflight consumed no sequence")
        let fresh = try dispatch("pflSubmit", select).get(), seq = number(fresh,"sequence")
        let observe = k.merging(["sequence":seq]) { _, new in new }
        try route(false)
        need(try status(dispatch("pflObserve",observe).get()) == "pending", "closed route retains admitted receipt")
        tick(32); try cueAck(observe,true)
        print("PFL retired before staging/admission: frontier=\(before) unchanged; fresh sequence=\(seq) observed while closed")
        try route(true)
        let off = try dispatch("pflSubmit", k.merging(["enabled":false]) { _, new in new }).get()
        tick(32); try cueAck(k.merging(["sequence":number(off,"sequence")]) { _, new in new },false)
        // Issue both same-slot discrete contacts in one packet. Neither polling
        // the peer nor refusing the swapped operation may spend either offer.
        var loopKey = try dispatch("loopState", ["slot":"B", "token":token]).get()
        need(status(loopKey) == "ready", "B loop discovery on split route")
        loopKey.removeValue(forKey:"status"); loopKey["operation"] = "in"
        let pflKey = leased.merging(bk) { _,new in new }.merging(["slot":"B", "outputEpoch":epoch, "enabled":false]) { _,new in new }
        visit["browserRevision"] = Int64(23)
        try idle("arm the rendered browser beside the split controls")
        send([[0x91,0x10,127],[0x91,0x54,127],[0xb6,0x40,1],[0x96,0x47,127]])
        let offered = [try input("B"), try input("B")]
        need(offered.allSatisfy { $0["browse"] == nil }, "an intent response must not drain an unread browse turn")
        let next = try poll(), browse = next["browse"] as? Wire
        need(status(next) == "idle" && browse?["action"] as? String == "turn" && browse?["steps"] as? Int == 1 && browse?["revision"] as? Int64 == 23,
          "eligible idle response consumes the captured turn, never the Load behind it")
        need(try poll()["browse"] == nil, "one browse delivery")
        guard let lp = offered.first(where: { $0["operation"] as? String == "in" }),
              let ph = offered.first(where: { $0["operation"] as? String == "pfl" }) else { fatalError("distinct simultaneous loop and phones offers") }
        func submitEdge(_ method:String, _ args:Wire, _ edge:Wire) -> Reply {
          dispatch(method,args.merging(["flx4Intent":edge["intent"]!]) { _,new in new })
        }
        need(error(submitEdge("loopSubmit",loopKey,ph))?.code == "flx4_expired" && error(submitEdge("pflSubmit",pflKey,lp))?.code == "flx4_expired", "same-key swapped operations rejected")
        let mark = try submitEdge("loopSubmit",loopKey,lp).get(); tick(16)
        need(try status(dispatch("loopObserve",loopKey.merging(["sequence":number(mark,"sequence")]) { _,new in new }).get()) == "applied", "loop receipt while PFL offer outstanding")
        let phones = try submitEdge("pflSubmit",pflKey,ph).get(); tick(16)
        var readPhones = pflKey; readPhones.removeValue(forKey:"enabled"); readPhones["sequence"] = number(phones,"sequence")
        try cueAck(readPhones,false)
        need(error(submitEdge("loopSubmit",loopKey,lp))?.code == "flx4_expired" && error(submitEdge("pflSubmit",pflKey,ph))?.code == "flx4_expired", "each spent exactly once")
        send([[0x81,0x10,0],[0x91,0x54,0]])
        // A pressed note is a captured offer, not transferable authority after a modal ABA.
        send([[0x91,0x54,127]])
        let old = try input("B")
        try route(false); try route(true); try idle("renewed visit discards captured contact")
        let stale = bWire.merging(["outputEpoch":epoch, "slot":"B", "enabled":true, "flx4Intent":old["intent"]!]) { _,new in new }
        need(error(dispatch("pflSubmit",stale))?.code == "flx4_expired", "expired CH CUE cannot write renewed route")
        send([[0x91,0x54,0]])
        let m = try master(0)
        send([[0x91,0x54,0x7f],[0x91,0x54,0x7f],[0x91,0x0c,0x7f]])
        let bOn = try cue("B",true)
        try idle("held CH CUE and deck transport CUE do not toggle again")
        try cueAck(bOn,true)
        need(try status(mixerAck(m)) == "applied", "master ACK survives later PFL")
        try checkBuses(masterB:false,phonesA:false,phonesB:true,playingB:false)
        let play = try dispatch("deckBPlay", bWire.merging(["outputEpoch":epoch,"traversalRevision":assignment]) { _,new in new }).get()
        need(status(play)=="submitted", "separate B Play"); tick(256)
        try checkBuses(masterB:false,phonesA:false,phonesB:true,playingB:true)
        if mode.hasPrefix("flx4-pfl-blend") {
          let state: Wire = ["token": token, "slot": "A"]
          let discovery = try dispatch("pflState", state).get()
          let prior = try frontier()
          let frameKey = k.merging(["assignmentSequence": number(active, "assignmentSequence")]) { _, new in new }
          if mode == "flx4-pfl-blend-legacy" {
            let frame = try dispatch("djDeckFrame", frameKey).get()
            need(status(frame) == "sample" && (native.readMeters != nil || frame["metersV1"] == nil),
                 "no meter symbol cannot veto a keyed frame or fabricate a level")
            let denied = try dispatch("pflBlendSubmit", blendArgs).get()
            need(active["pflBlendVersion"] == nil && discovery["pflBlendVersion"] == nil &&
                 discovery["masterShare"] == nil && status(denied) == "unavailable" && denied["sequence"] == nil,
                 "older image has PFL but no blend capability")
            need(try frontier() == prior, "unsupported blend cannot enqueue")
          } else {
            need(active["pflBlendVersion"] as? Int == 1 && discovery["pflBlendVersion"] as? Int == 1 &&
                 discovery["masterShare"] as? Double == 0 && number(discovery,"blendSequence") == 0,
                 "pure cue default and two capability checks")
            for invalid: Wire in [["slot":"B"], ["masterShare":true], ["masterShare":1.1], ["enabled":true]] {
              need(error(dispatch("pflBlendSubmit", blendArgs.merging(invalid) { _,new in new }))?.code == "invalid_arguments", "no hybrid or malformed blend")
            }
            for (field, reason) in [("generation", "stale_source"), ("outputEpoch", "stale_epoch")] {
              need(error(dispatch("pflBlendSubmit", blendArgs.merging([field:99]) { _,new in new }))?.code == reason, "stale blend key")
            }
            need(try frontier() == prior, "invalid writes preserve frontier")
            for share in [0.5, 1.0, 0.0] {
              let post = try dispatch("pflBlendSubmit", k.merging(["masterShare":share]) { _,new in new }).get()
              let sequence = number(post,"sequence"), read = k.merging(["sequence":number(post,"sequence")]) { _,new in new }
              need(status(post) == "submitted" && post["masterShare"] == nil, "admission only")
              need(holdSigned(32,3) == 0, "hold blend before structural ACK")
              let held = try dispatch("pflBlendObserve", read).get()
              finishSigned()
              need(status(held) == "pending", "not acknowledged on snapshot publication")
              let later = try master(0)
              try cueAck(bOn,true)
              let ack = try dispatch("pflBlendObserve", read).get()
              need(status(ack) == "applied" && number(ack,"sequence") == sequence && number(ack,"structuralSequence") >= sequence &&
                   ack["masterShare"] as? Double == share && ack["enabled"] == nil, "retained blend receipt")
              need(try status(dispatch("pflObserve", read).get()) == "superseded", "not a cue receipt")
              need(try status(mixerAck(later)) == "applied", "retained master receipt")
              let actual = try dispatch("pflState", state).get()
              need(number(actual,"blendSequence") == sequence && actual["masterShare"] as? Double == share && actual["enabled"] as? Bool == false,
                   "blend readback independent of A cue")
              let pos = locked { (pair!.slots.0.transport.source_frame, pair!.slots.1.transport.source_frame) }
              tick(64)
              for i in 0..<64 { for ch in 0..<2 {
                let a = aPCM.sample(pos.0+Double(i),ch), b = bPCM.sample(pos.1+Double(i),ch)
                let phones = Float(Double(b)*(1-share) + Double(a)*share)
                need(sample(UInt32(4*i+ch)).bitPattern == a.bitPattern && sample(UInt32(4*i+2+ch)).bitPattern == phones.bitPattern,
                     "unchanged A master, B cue blend \(share), sample \(i)/\(ch)")
              } }
              if native.readMeters != nil {
                let frame = try dispatch("djDeckFrame", frameKey).get()
                let meters = frame["metersV1"] as? Wire
                let peer = [Int64(bID.source), Int64(bID.generation), assignment]
                need(meters?["peer"] as? [Int64] == peer, "meters name the playing B assignment")
                for (lane, field) in [(0, "left"), (1, "right")] {
                  let peak = (0..<64).reduce(0.0) { max($0, abs(Double(sample(UInt32(4*$1+lane))))) }
                  need(peak > 0 && (meters?["master"] as? Wire)?[field] as? Double == peak &&
                       (meters?["a"] as? Wire)?[field] as? Double == peak &&
                       (meters?["b"] as? Wire)?[field] as? Double == 0, "B cue must not enter \(field) meters")
                }
                print("PASS split meters share=\(share) A=returned master, B=0")
                // No command in this block. The cursor leads the last returned
                // meter image between transport publication and device return.
                let end = number(meters!, "end")
                need(holdSigned(32, 3) == 0, "hold ordinary callback after snapshot publication")
                let overlap = dispatch("djDeckFrame", frameKey)
                let published = locked { pair!.slots.0.transport.rendered_frames }
                finishSigned()
                let miss = try overlap.get()
                need(status(miss) == "sample" && miss["sourceFrame"] as? Double == pos.0 + 96 &&
                     published == end + 32 && miss["metersV1"] == nil, "advanced cursor without stale meters")
                let settled = try dispatch("djDeckFrame", frameKey).get()
                let fresh = settled["metersV1"] as? Wire
                need(status(settled) == "sample" && settled["sourceFrame"] as? Double == pos.0 + 96 &&
                     fresh?["peer"] as? [Int64] == peer && fresh?["end"] as? Int64 == end + 32,
                     "same cursor gains its own meter image only after return")
                print("PASS barrier 3 end=\(end) published=\(published) sample without metersV1, returned end=\(end + 32)")
              }
              print("PASS blend share=\(share) sequence=\(sequence) retained across master=\(later) 64 exact four-channel frames")
            }
          }
          try checkBuses(masterB:false,phonesA:false,phonesB:true,playingB:true)
        }
        let pageKey = leased.merging(["outputEpoch":epoch]) { _,new in new }
        func playedTickets() throws -> [String] {
          let page = try dispatch("playedRead", pageKey).get()
          need(status(page) == "available" && page["hasMore"] as? Bool == false && page["outputEpoch"] as? Int64 == epoch,
               "real Played reader on the same output: \(page)")
          let rows = page["receipts"] as! [Wire]
          need(rows.allSatisfy { $0["binding"] as? String == "bound" }, "all master contributions bound")
          let ackKey = pageKey.merging(["through":number(page,"deliveredThrough"),"final":page["finished"] as? Bool == true]) { _,new in new }
          let ack = try dispatch("playedAck", ackKey).get()
          need(number(ack,"acknowledgedThrough") == number(page,"deliveredThrough"), "exact Played page settled")
          return rows.map { $0["playedTicket"] as! String }
        }
        need(try playedTickets() == [aPflTicket], "phones-only B earns no Played credit")
        send([[0x90,0x54,127]])
        let aOn = try cue("A",true)
        let mb = try master(1)
        try cueAck(aOn,true); need(try status(mixerAck(mb))=="applied", "PFL ACK survives later master")
        try checkBuses(masterB:true,phonesA:true,phonesB:true,playingB:true)
        send([[0x91,0x54,0],[0x91,0x54,127]])
        try cueAck(cue("B",false),false)
        try checkBuses(masterB:true,phonesA:true,phonesB:false,playingB:true)
        let frontier = number(try dispatch("primarySnapshot",aWire).get(),"structuralSequence")
        let close = try dispatch("close", leased.merging(["terminalObservation":true,"observedCutoffSequence":frontier]) { _,new in new }).get()
        let terminal = close["terminal"] as? Wire
        need(try playedTickets() == [bPflTicket], "B earns its first and only receipt on master")
        need(close["drained"] as? Bool == true && terminal?["onAir"] as? String == "B" && calls(0)==1 && calls(3)==1 && reset()==0,
             "only returned master B can hand back, not phones-only A")
        print("PASS flx4-pfl: \(frames) exact four-channel frames; independent MIDI contacts, held post-snapshot ACK, both receipt orders, master-only Played and drained selector")
        return
      }
      if wakeMix {
        let traversal = try configure(bID, throughWire: true)
        _ = try dispatch("play", leased, pump: true).get()
        let bPlay = try dispatch("deckBPlay", bWire.merging(["outputEpoch": epoch, "traversalRevision": traversal]) { x, _ in x }).get()
        need(status(bPlay) == "submitted", "keyed B play")
        tick(16)
        _ = try dispatch("deckBObserve", bWire).get()
        try idle("arm exact occupied pair once")
        let pairFields: Wire = ["token": token, "outputEpoch": epoch, "slotA": aKey,
          "slotB": ["sourceId": Int64(bID.source), "generation": Int64(bID.generation)]]
        func desktop(_ value: Double) throws -> Wire {
          try dispatch("mixerSubmit", pairFields.merging(["operation": "crossfader", "value": value]) { x, _ in x }).get()
        }
        let center = try desktop(0.5)
        need(status(center) == "submitted" && mixAdmitted.wait(timeout: .now()) == .success, "initial desktop setup")
        tick(256)
        let owed = number(center, "sequence") // Intentionally leave this Dart receipt unread.
        let pfl = try dispatch("pflSubmit", ["token": token, "slot": "A", "outputEpoch": epoch,
          "sourceId": Int64(19), "generation": Int64(5), "enabled": true]).get()
        need(status(pfl) == "submitted" && mixAdmitted.wait(timeout: .now()) == .success, "enable A pre-fader cue")
        tick(256)
        for _ in 0..<5 { tick(256) }
        let jogBaseline = locked { jogCalls.count }
        send([[0x90, 0x36, 127]])
        // No Flutter, no Main run loop and no periodic/manual controller drain.
        func reachedJog(_ count: Int) {
          let deadline = DispatchTime.now() + .seconds(1)
          while locked({ jogCalls.count < count }) && DispatchTime.now() < deadline { usleep(50) }
          need(locked { jogCalls.count == count && jogCalls.last?.result == sq_transport_result(SQ_TRANSPORT_OK) }, "native jog wakes unchanged")
        }
        reachedJog(jogBaseline + 1)
        tick(256)
        send([[0xb0, 0x22, 0x3c]])
        reachedJog(jogBaseline + 2)
        tick(64)
        _ = try dispatch("mixerState", leased).get()
        let start = locked { pair!.slots }
        let mixCount = locked { mixerCommands.count }
        send([[0xb6, 0x1f, 127]])
        let admitted = mixAdmitted.wait(timeout: .now() + .milliseconds(200)) == .success
        // First actual fake output callback after the physical packet. No Dart
        // poll, Main dispatch or manual/timer service between delivery and return.
        tick(64)
        let returned = (0..<256).map { sample(UInt32($0)) }
        _ = try dispatch("mixerState", leased).get()
        let end = locked { pair!.slots }
        var changed = 0, firstChanged: Int?
        var cursor = start.0.transport.source_frame
        let target = locked { jogCalls.last!.command.value }
        var gain = 1.0
        for i in 0..<64 {
          // Remaining half of the incumbent 128-frame signed Move ramp.
          let rate = target * Double(65 + i) / 128
          gain -= 1.0 / 480 // Existing 10 ms crossfader slew at 48 kHz.
          let index = cursor.rounded(.down), fraction = cursor - index
          for ch in 0..<2 {
            let x = Double(aPCM.sample(index, ch)) * (1 - fraction) + Double(aPCM.sample(index + 1, ch)) * fraction
            let y = Double(bPCM.sample(start.1.transport.source_frame + Double(i), ch))
            need(returned[4 * i + 2 + ch].bitPattern == Float(x).bitPattern, "pre-fader signed scratch tap is bit-exact")
            let level = min(1, abs(rate))
            let dryCenter = Float(x * level + y)
            let actual = returned[4 * i + ch]
            if dryCenter.bitPattern != actual.bitPattern { changed += 1; if firstChanged == nil { firstChanged = i } }
            need(actual.bitPattern == Float(x * (level * (admitted ? gain : 1)) + y).bitPattern, "real returned master matches independent fader and scratch ramps")
          }
          cursor += rate
        }
        need(cursor == end.0.transport.source_frame, "exact independent reverse cursor")
        print("FIRST_CALLBACK packetAfter=0 returned=1 nativeAdmission=\(admitted) mixerWrites=\(locked { mixerCommands.count } - mixCount) firstChangedFrame=\(String(describing: firstChanged)) changedMaster=\(changed)/128 bitExactPFL=128 A=\(start.0.transport.source_frame)->\(end.0.transport.source_frame) B=\(start.1.transport.source_frame)->\(end.1.transport.source_frame)")
        need(admitted && changed == 128 && firstChanged == 0 && locked { mixerCommands.count == mixCount + 1 }, "physical crossfader changes first callback without Dart/Main/poll")
        need(end.0.transport.top_gesture == start.0.transport.top_gesture && end.0.transport.source_frame < start.0.transport.source_frame &&
          end.1.transport.source_frame - start.1.transport.source_frame == 64 && end.1.transport.traversal_revision == start.1.transport.traversal_revision,
          "A keeps signed reverse motion while B keeps exact traversal and advance")
        let move = locked { mixerCommands.last! }
        let desktopReceipt = try mixerAck(owed)
        need(move.0.value == 1 && end.0.transport.completed_structural_sequence == move.1 &&
          status(desktopReceipt) == "applied", "physical ingress retained already-applied desktop receipt")
        func observed(_ value: Double, _ sequence: UInt64, generation: UInt64 = 7) throws {
          let polled = try poll()
          let receipt = polled["crossfader"] as? Wire
          need(status(polled) == "idle" && polled["intent"] == nil && receipt?["value"] as? Double == value &&
            receipt?["sequence"] as? Int64 == Int64(sequence) && receipt?["structuralSequence"] as? Int64 == Int64(sequence) &&
            receipt?["visit"] as? Int64 == visitId && receipt?["outputEpoch"] as? Int64 == epoch &&
            receipt?["slotA"] as? [String: Int64] == aKey &&
            receipt?["slotB"] as? [String: Int64] == ["sourceId": Int64(bID.source), "generation": Int64(generation)],
            "read exact post-block physical receipt, never a second write offer: \(polled)")
        }
        func admittedMix(_ value: Double, generation: UInt64 = 7) -> UInt64 {
          need(mixAdmitted.wait(timeout: .now() + .seconds(1)) == .success, "expected real native C admission")
          let last = locked { mixerCommands.last! }
          need(last.0.value == value && last.0.output_stream_epoch == UInt64(epoch) && last.0.slots.0.generation == 5 &&
            last.0.slots.1.generation == generation, "exact C v1 crossfader pair and target")
          return last.1
        }
        try observed(1, move.1)
        let retiredVisit = try dispatch("flx4Input", visit.merging(["visit": Int64(1)]) { _, new in new }).get()
        need(retiredVisit["crossfader"] == nil && retiredVisit["intent"] == nil, "an older visit never receives or rekeys the current pair")
        send([[0xb6, 0x1f, 63]])
        let centerSequence = admittedMix(0.5)
        need(holdSigned(32, 3) == 0, "hold physical callback after snapshot before ACK")
        let beforeBulk = locked { mixerCommands.count }
        try observed(1, move.1) // Published snapshot cannot replace that completed receipt.
        let burstTime = locked { midiTime += 1_000_000; return midiTime }
        for k in 0..<100 { send([[0xb6, 0x1f, UInt8(k % 128)]], at: burstTime) }
        send([[0xb6, 0x1f, 0]], at: burstTime)
        flx4.service()
        need(locked { mixerCommands.count == beforeBulk }, "no physical structural backlog during held ACK")
        let waitDesktop = try desktop(0.5)
        need(status(waitDesktop) == "pending" && waitDesktop["physicalCrossfaderBusy"] as? Bool == true, "desktop receives a typed retry without an admission")
        finishSigned()
        try observed(0.5, centerSequence)
        flx4.service()
        need(locked { mixerCommands.count == beforeBulk }, "busy physical burst cannot steal waiting desktop turn")
        let user = try desktop(0.5)
        need(status(user) == "submitted" && admittedMix(0.5) == UInt64(number(user, "sequence")), "desktop admitted ahead of held physical sample")
        tick(16)
        flx4.service()
        let bulk = admittedMix(0)
        tick(16)
        try observed(0, bulk)
        let afterBulk = locked { mixerCommands.count }
        flx4.service()
        need(afterBulk == beforeBulk + 2 && locked { mixerCommands.count == afterBulk }, "101 samples collapse to one newest write plus the desktop write")
        need(try status(mixerAck(number(user, "sequence"))) == "applied", "physical sample did not overwrite owed desktop receipt")
        print("HELD_ACK burst=101 physicalWrites=1 desktopWrites=1 latest=0.0 oldDesktopACK=preserved")

        send([[0x90, 0x36, 0]])
        reachedJog(jogBaseline + 3)
        tick(256)
        send([[0xb6, 0x1f, 63]])
        let acrossModal = admittedMix(0.5)
        need(holdSigned(32, 3) == 0, "modal starts with physical command admitted but ACK held")
        let modalOld = locked { midiTime }
        try route(false)
        need(try poll()["crossfader"] == nil, "no physical publication while covered")
        send([[0xb6, 0x1f, 127]])
        finishSigned()
        try route(true)
        send([[0xb6, 0x1f, 127]], at: modalOld)
        send([[0xb6, 0x1f, 127]], at: 0)
        send([[0xb6, 0x3f, 127]]) // LSB only.
        flx4.service()
        try observed(0.5, acrossModal)
        let afterModal = afterBulk + 1
        need(locked { mixerCommands.count == afterModal }, "covered, stale, untimed and standalone LSB packets never enqueue")
        flx4.setForeground(false)
        send([[0xb6, 0x1f, 127]])
        flx4.setForeground(true)
        flx4.service()
        need(locked { mixerCommands.count == afterModal }, "foreground cutoff discards physical motion")
        let oldTime = locked { midiTime }
        let detached = try dispatch("deckBDetach", bWire).get()
        need(status(detached) == "submitted", "retire physical pair's B")
        send([[0xb6, 0x1f, 127]])
        flx4.service()
        tick(16)
        try wait("B retired") { try status(dispatch("deckBObserve", bWire).get()) == "drained" }
        let replacementID = Driver.DeckBSource(source: bID.source, generation: bID.generation + 1)
        let replacementTraversal = try configure(replacementID, throughWire: true)
        let replacementWire = wire(replacementID)
        let nextPlay = try dispatch("deckBPlay", replacementWire.merging(["outputEpoch": epoch, "traversalRevision": replacementTraversal]) { x, _ in x }).get()
        need(status(nextPlay) == "submitted", "play same-source replacement")
        tick(16)
        _ = try dispatch("deckBObserve", replacementWire).get()
        need(try poll()["crossfader"] == nil, "old physical readback cannot paint the replacement pair")
        send([[0xb6, 0x1f, 127]], at: oldTime)
        flx4.service()
        need(locked { mixerCommands.count == afterModal }, "old packet's first delivery cannot borrow the replacement key")
        send([[0xb6, 0x1f, 64]])
        let secondCenter = admittedMix(0.5, generation: replacementID.generation)
        tick(256); tick(256)
        try observed(0.5, secondCenter, generation: replacementID.generation)
        send([[0xb6, 0x1f, 127]])
        let endpoint = admittedMix(1, generation: replacementID.generation)
        tick(256); tick(256)
        try observed(1, endpoint, generation: replacementID.generation)
        _ = try dispatch("mixerState", leased).get()
        let atEndpoint = locked { pair!.slots }
        tick(64)
        for i in 0..<64 { for ch in 0..<2 {
          let y = bPCM.sample(atEndpoint.1.transport.source_frame + Double(i), ch)
          let x = aPCM.sample(atEndpoint.0.transport.source_frame + Double(i), ch)
          need(sample(UInt32(i * 4 + ch)).bitPattern == y.bitPattern &&
            sample(UInt32(i * 4 + ch + 2)).bitPattern == x.bitPattern, "bit-exact endpoint master and independent PFL A")
        } }
        // Both schedules have the same exact returned B-only endpoint. Only
        // the command's actual post-block sequence can authorize Continue.
        let oldCutoff = mode == "flx4-crossfader-stale-continue"
        let cutoff = aWire.merging(["primaryTraversal": Int64(atEndpoint.0.transport.traversal_revision),
          "peerSourceId": Int64(replacementID.source), "peerGeneration": Int64(replacementID.generation),
          "peerTraversal": Int64(atEndpoint.1.transport.traversal_revision),
          "crossfaderSequence": Int64(oldCutoff ? secondCenter : endpoint)]) { x, _ in x }
        let drained = try dispatch("primaryContinue", cutoff).get()
        let selected = (drained["terminal"] as? Wire)?["onAir"] as? String
        need(drained["drained"] as? Bool == true && selected == (oldCutoff ? nil : "B") && calls(3) == 1 && reset() == 0,
          "exact endpoint may select B, stale endpoint only drains: \(drained)")
        runner!.shutdown()
        print("CUTOFF modal/foreground/stale/LSB refused; renewedGeneration=\(replacementID.generation) bitExactMaster=128 bitExactPFL=128 staleContinue=\(oldCutoff) selector=\(String(describing: selected))")
        print("PASS \(mode)")
        return
      }
      if hotCue {
        send([[0x99, 0x07, 127]])
        try idle("vacant B consumes its physical contact without offering a pad")
        let bTraversal = try configure(bID, throughWire: true)
        try idle("arm exact B")
        if audit == "cold-b" {
          flx4.service()
          let before = try dispatch("deckBObserve", bWire).get()
          let count = locked { jogCalls.count }
          send([[0xb1, 0x21, 0x41]])
          flx4.service()
          tick(32)
          let after = try dispatch("deckBObserve", bWire).get()
          print("AUDIT cold-b before=\(before["sourceFrame"]!) after=\(after["sourceFrame"]!) seeks=\(locked { jogCalls.count } - count) traversal=\(number(after, "traversalRevision"))")
          need(before["sourceFrame"] as? Double == 0 && after["sourceFrame"] as? Double == 960 &&
            number(after, "traversalRevision") > bTraversal, "fresh rim moves paused READY B before first Play")
          let navigated = number(after, "traversalRevision")
          send([[0x91, 0x36, 0x7f], [0xb1, 0x22, 0x3e], [0xb1, 0x21, 0x41]])
          flx4.service()
          tick(32)
          let blocked = try dispatch("deckBObserve", bWire).get()
          need(number(blocked, "traversalRevision") == navigated && blocked["sourceFrame"] as? Double == 960 &&
            locked { jogCalls.count } == count + 1, "cold top stays disabled and suppresses co-reported rim")
          send([[0x91, 0x36, 0], [0xb1, 0x21, 0x3e], [0xb1, 0x21, 0x42]])
          flx4.service()
          tick(32)
          let opposed = try dispatch("deckBObserve", bWire).get()
          need(opposed["sourceFrame"] as? Double == 1920 && number(opposed, "traversalRevision") > navigated,
            "opposing relative counts preserve wire order at the zero boundary")
          // A packet cannot queue more than 24 counts through the next turn.
          // A further callback without input must not spend overflow as a seek.
          send([[0xb1, 0x21, 0x7f], [0xb1, 0x21, 0x7f], [0xb1, 0x21, 0x01]])
          flx4.service()
          tick(32)
          let capped = try dispatch("deckBObserve", bWire).get()
          need(capped["sourceFrame"] as? Double == 24_960, "one burst is capped at 24 admitted counts")
          flx4.service()
          tick(32)
          let stable = try dispatch("deckBObserve", bWire).get()
          need(stable["sourceFrame"] as? Double == 24_960 && number(stable, "traversalRevision") == number(capped, "traversalRevision"),
            "overflow is not replayed into a newer traversal")
          print("COLD_B paused=960 top=blocked opposing-at-zero=1920 bounded=24960")
          try finish()
          print("PASS \(mode)")
          return
        }
        send([[0x99, 0x07, 127], [0x97, 0x17, 127], [0x90, 0x0c, 127], [0x91, 0x1b, 127]])
        try idle("held vacant press, pad FX, transport CUE and mode selector are not Hot Cue offers")
        func pad(_ slot: String, _ index: Int64, _ clear: Bool) throws -> Wire {
          let event = try input(slot)
          need(number(event, "pad") == index && event["clear"] as? Bool == clear &&
            event["value"] == nil && event["operation"] == nil, "exact Hot Cue pad, never an analog offer")
          return event
        }
        func key(_ slot: String, _ id: Wire, _ target: Double) throws -> Wire {
          let state = try dispatch("hotCueState", ["token": token, "slot": slot]).get()
          need(status(state) == "ready", "addressed slot has acknowledged Hot Cue capability")
          return id.merging(["token": token, "slot": slot, "outputEpoch": epoch,
            "traversalRevision": number(state, "traversalRevision"), "targetFrame": target]) { x, _ in x }
        }
        func recall(_ key: Wire, _ event: Wire, hold: Bool = false, _ verify: () throws -> Void) throws -> Int64 {
          let args = key.merging(identity(event)) { x, _ in x }
          if audit == "cue-before" && hold {
            locked { beforeAuditCueSubmit = { send([[0xb0, 0x21, 0x41]]); print("AUDIT positive ingress before native Hot Cue submit") } }
          }
          let submit = try dispatch("hotCueSubmit", args).get()
          let seq = number(submit, "sequence")
          let observe = key.merging(["sequence": seq]) { x, _ in x }
          need(status(submit) == "submitted" && seq > number(key, "traversalRevision"), "native keyed Hot Cue admitted")
          need(try status(dispatch("hotCueObserve", observe).get()) == "pending", "no receipt before callback")
          if hold {
            need(holdSigned(32, 3) == 0, "real cue block held after snapshot, before ACK")
            let preAck = dispatch("hotCueObserve", observe)
            if audit.hasPrefix("cue-") && key["slot"] as? String == "A" {
              if audit != "cue-before" { send([[0xb0, 0x21, 0x41]]) }
              flx4.service()
              let check = try dispatch("hotCueObserve", observe).get()
              need(status(check) == "pending", "held cue still has no receipt; input already drained")
              if audit == "cue-route" { try route(false); try route(true) }
            }
            finishSigned()
            need(try status(preAck.get()) == "pending", "new snapshot cannot acknowledge Hot Cue")
          } else { tick(32) }
          try verify()
          let ack = try dispatch("hotCueObserve", observe).get()
          need(status(ack) == "applied" && ack["token"] as? String == token && ack["slot"] as? String == key["slot"] as? String &&
            number(ack, "sequence") == seq && number(ack, "traversalRevision") == seq &&
            number(ack, "commandTraversalRevision") == number(key, "traversalRevision") &&
            ack["targetFrame"] as? Double == key["targetFrame"] as? Double, "exact post-block Hot Cue receipt")
          need(error(dispatch("hotCueSubmit", args))?.code == "flx4_expired", "admitted physical offer cannot replay")
          print("HOTCUE \(ack)")
          return seq
        }
        func cursors() throws -> (Double, Double) {
          need(try status(dispatch("mixerState", leased).get()) == "ready", "both native cursors")
          return locked { (pair!.slots.0.transport.source_frame, pair!.slots.1.transport.source_frame) }
        }
        func renderJump(_ slot: String, _ frame: Double, from old: (Double, Double), aPlays: Bool, bPlays: Bool) throws {
          let (oldA, oldB) = old
          let aFrame = slot == "A" ? frame : oldA, bFrame = slot == "B" ? frame : oldB
          for i in 0..<32 { for ch in 0..<2 {
            let a = aPlays ? aPCM.sample(aFrame + Double(i), ch) : 0
            let b = bPlays ? bPCM.sample(bFrame + Double(i), ch) : 0
            need(sample(UInt32(i * 2 + ch)).bitPattern == (a + b).bitPattern, "jump block exact stereo \(slot) \(i)/\(ch)")
            checked += 1
          } }
          var aAfter: Wire = [:]
          try wait("ordinary A sampler publishes the rendered callback") {
            aAfter = try dispatch("primarySnapshot", aWire).get()
            return aAfter["sourceFrame"] as? Double == aFrame + (aPlays ? 32 : 0)
          }
          let bAfter = try dispatch("deckBObserve", bWire).get()
          need(bAfter["sourceFrame"] as? Double == bFrame + (bPlays ? 32 : 0) &&
            aAfter["playing"] as? Bool == aPlays && bAfter["playing"] as? Bool == bPlays, "exact cursors and retained Play intent")
        }
        if evictedCue {
          let slot = mode.contains("-a-") ? "A" : "B"
          let a = slot == "A", eof = mode.hasSuffix("-eof"), paused = mode.hasSuffix("-paused") || eof
          let cancel = mode.hasSuffix("-cancel")
          let down: UInt8 = a ? 0x97 : 0x99
          let id: Wire = a ? aKey : wire(bID)
          let target = 0.25
          func live() throws -> sq_transport_slot_state_v2 {
            _ = try dispatch("mixerState", leased).get()
            return locked { a ? pair!.slots.0 : pair!.slots.1 }
          }
          send([[0x90, 0x0b, 127]])
          try playA(input("A"), true)
          send([[0x91, 0x0b, 127]])
          try playB(input("B"), bID, bTraversal, true)
          let limit = eof ? 144_000.0 : 51_000.0
          for _ in 0..<800 {
            if try live().transport.source_frame >= limit { break }
            tick(256)
          }
          let rolled = try live()
          need(rolled.transport.source_frame >= limit && rolled.file.window_first_frame > 0 &&
            rolled.file.missing_pcm_frames == 0, "normal playback evicted the assigned first page without a miss")
          if paused && !eof {
            let playNote: UInt8 = a ? 0x90 : 0x91
            send([[playNote, 0x0b, 0], [playNote, 0x0b, 127]])
            if a { try playA(input("A"), false) }
            else { try playB(input("B"), bID, bTraversal, false) }
          }
          if eof {
            need(rolled.transport.playing == 0 && rolled.transport.natural_end_count == 1 &&
              rolled.transport.natural_end_traversal_revision == UInt64(bTraversal), "genuine exact prior B EOF")
          }
          let oldKey = try key(slot, id, target)
          if mode.hasSuffix("-jog") {
            send([[0x91, 0x36, 127]])
            flx4.service()
            tick(128)
            need(try live().transport.top_gesture != 0, "actual B platter owns a new traversal")
            send([[0x91, 0x36, 0]])
            flx4.service()
            tick(128)
            let settled = try live().transport
            need(settled.top_gesture == 0 && settled.playing != 0 && settled.rate == 1 &&
              settled.traversal_revision > UInt64(number(oldKey, "traversalRevision")), "B jog released and ordinary pace restored")
          }
          send([[down, 0x07, 0], [down, 0x07, 127]])
          var event = try pad(slot, 8, false)
          let cue = try key(slot, id, target)
          if mode.hasSuffix("-jog") {
            let stale = dispatch("hotCueSubmit", oldKey.merging(identity(event)) { x, _ in x })
            need(error(stale)?.code == "stale_traversal" && locked { cueSubmits.last!.1 == 0 },
              "pre-jog B key cannot submit on a fresh physical edge")
          }
          func fields(_ ticket: Int64) -> Wire {
            cue.merging(identity(event)) { x, _ in x }.merging(["preparation": ticket]) { x, _ in x }
          }
          var oldSubmit = dispatch("hotCueSubmit", cue.merging(identity(event)) { x, _ in x })
          for _ in 0..<8 {
            guard case .success(let reply) = oldSubmit, status(reply) == "pending" else { break }
            tick()
            oldSubmit = dispatch("hotCueSubmit", cue.merging(identity(event)) { x, _ in x })
          }
          let raw = locked { cueSubmits.last! }
          need(error(oldSubmit)?.code == "hotcue_target_unavailable" && raw.0 == SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE && raw.1 == 0,
            "resident-only ABI refuses genuine rolled-window target at sequence zero: \(show(oldSubmit)) native \(raw)")
          print("RESIDENT-ONLY RED \(slot) frame=\(rolled.transport.source_frame) window=[\(rolled.file.window_first_frame),\(rolled.file.window_end_frame)) result=\(raw.0) sequence=\(raw.1)")
          need(active["hotCueWindowVersion"] as? Int == 1, "prepared recall capability must be advertised")
          var ticket: Int64 = 1
          if cancel {
            holdRead(2, UInt64(number(cue, "sourceId")), UInt64(number(cue, "generation")))
            need(try status(dispatch("hotCuePrepare", fields(ticket)).get()) == "pending", "private READ is pending")
            wait("entered actual evicted decode") { enteredRead() == 2 }
            #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
            let aTempo = aWire.merging(["slot": "A", "assignmentSequence": number(active, "assignmentSequence")]) { _, new in new }
            let bTempo = bWire.merging(["slot": "B", "outputEpoch": epoch, "assignmentSequence": bTraversal]) { _, new in new }
            func speed(_ key: Wire, _ rate: Double) -> Wire { key.merging(["speed": rate]) { _, new in new } }
            let beforeCut = try live()
            let (aBeforeCut, bBeforeCut) = try cursors()
            let aWindow = locked { pair!.slots.0.file }
            let aResidentTarget = Double(aWindow.window_first_frame + 64)
            need(aResidentTarget + 32 < Double(aWindow.window_end_frame), "resident desktop cue has measured A coverage")
            let residentCue = try key("A", aKey, aResidentTarget)
            let aTarget = 1.125 // Dyadic: the up/down ramps sum to whole source frames.
            need(try status(dispatch("djDeckTempo", speed(aTempo, aTarget)).get()) == "submitted", "admit A while B decode is held")
            let admitted = try live().transport
            let sequence = admitted.accepted_structural_sequence
            need(sequence == beforeCut.transport.accepted_structural_sequence + 1 && admitted.completed_structural_sequence < sequence,
              "an admitted tempo owes the exact callback receipt")
            need(holdSigned(8, 3) == 0, "hold the real tempo callback after snapshot publication and before ACK")
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            runner!.enqueueNoHALStagingWork {
              entered.signal()
              need(release.wait(timeout: .now() + 6) == .success, "release held cue staging work")
            }
            need(entered.wait(timeout: .now() + 3) == .success, "staging is held before the cutoff")
            let oldArgs = fields(ticket)
            let staleCommit = queue("hotCueCommit", oldArgs)
            // A desktop prepare has no physical offer to reject it. It must
            // keep its ingress epoch, not poison the successor's ticket floor.
            let stalePrepare = queue("hotCuePrepare", cue.merging(["preparation": ticket + 100]) { _, new in new })
            let staleTempo = queue("djDeckTempo", speed(bTempo, 0.86))
            let staleSubmit = queue("hotCueSubmit", residentCue)
            let writes = locked { controls.count }
            let cueWrites = locked { cueSubmits.count }
            try route(false)
            let closedCommit = queue("hotCueCommit", oldArgs)
            let closedSubmit = queue("hotCueSubmit", residentCue)
            try route(true)
            need(staleCommit() == nil && stalePrepare() == nil && staleTempo() == nil &&
              staleSubmit() == nil && closedSubmit() == nil && enteredRead() == 2,
              "close/reopen ACKs overtake staged work, the unfinished tempo callback and the entered decode")
            finishSigned()
            release.signal()
            wait("stale cue and tempo replies settle") {
              staleCommit() != nil && stalePrepare() != nil && staleTempo() != nil && closedCommit() != nil &&
              staleSubmit() != nil && closedSubmit() != nil
            }
            print("DESKTOP RESIDENT CUE stale=\(show(staleSubmit()!)) closed=\(show(closedSubmit()!)) native submits=\(locked { cueSubmits.count } - cueWrites)")
            need(error(staleSubmit()!)?.code == "flx4_expired" && error(closedSubmit()!)?.code == "flx4_expired" &&
              locked { cueSubmits.count } == cueWrites, "retired resident desktop cue cannot reach the signed callback")
            print("CUE/TEMPO STALE prepare=\(show(stalePrepare()!)) commit=\(show(staleCommit()!)) closed=\(show(closedCommit()!)) tempo=\(show(staleTempo()!))")
            need(error(staleCommit()!)?.code == "flx4_expired" && error(stalePrepare()!)?.code == "flx4_expired" &&
              error(closedCommit()!)?.code == "flx4_expired" && error(staleTempo()!)?.code == "stale_route",
              "neither old nor closed-route requests can adopt the reopened route")
            let afterCut = try live()
            let aSettled = try dispatch("djDeckFrame", aTempo).get(), bSettled = try dispatch("djDeckFrame", bTempo).get()
            let retired = locked { cueWindows }
            need(retired.count == 2 && retired[0].0 == SQ_TRANSPORT_HOTCUE_PREPARE &&
              retired[1].0 == SQ_TRANSPORT_HOTCUE_CANCEL && retired[1].1 == UInt64(ticket) &&
              retired[1].2 == SQ_TRANSPORT_OK && retired.allSatisfy { $0.3 == 0 },
              "only the exact private preparation and its successful cancellation reach native")
            need(afterCut.transport.completed_structural_sequence == sequence && afterCut.transport.accepted_structural_sequence == sequence &&
              afterCut.transport.source_frame == beforeCut.transport.source_frame + 8 &&
              afterCut.transport.traversal_revision == beforeCut.transport.traversal_revision &&
              afterCut.file.window_first_frame == beforeCut.file.window_first_frame && afterCut.file.missing_pcm_frames == 0 &&
              locked { controls.count } == writes && aSettled["baseRate"] as? Double == aTarget && bSettled["baseRate"] as? Double == 1,
              "only the earlier tempo settles; B keeps its original advancing traversal and published bank")
            let rampFrames = 128
            let paceStep = (aTarget - 1) / Double(rampFrames)
            for frame in 0..<8 { for ch in 0..<2 {
              let offset = Double(frame)
              let position = aBeforeCut + offset + offset * (offset + 1) * paceStep / 2
              let integer = position.rounded(.down), fraction = position - integer
              let a = (1 - fraction) * Double(aPCM.sample(integer, ch)) + fraction * Double(aPCM.sample(integer + 1, ch))
              let b = Double(bPCM.sample(bBeforeCut + offset, ch))
              need(sample(UInt32(frame * 2 + ch)).bitPattern == Float(a + b).bitPattern, "exact cutoff PCM \(frame)/\(ch)")
              checked += 1
            } }
            print("CUE/TEMPO CUTOFF ticket=\(ticket) cancel=\(retired[1].2) cueSequences=\(retired.map { $0.3 }) receipt=\(sequence) B delta=\(afterCut.transport.source_frame - beforeCut.transport.source_frame) stale native writes=\(locked { controls.count } - writes) exact stereo samples=16")
            tick(UInt32(rampFrames - 8))
            need(try dispatch("djDeckFrame", aTempo).get()["rate"] as? Double == aTarget, "the admitted A speed reaches the renderer")
            need(try status(dispatch("djDeckTempo", speed(aTempo, 1)).get()) == "submitted", "fresh tempo restores A for exact PCM control")
            tick(UInt32(rampFrames))
            let reset = try dispatch("djDeckFrame", aTempo).get()
            need(reset["rate"] as? Double == 1 && reset["sourceFrame"] as? Double == aBeforeCut + Double(rampFrames) * (1 + aTarget),
              "A renderer returns to unity without moving either deck's traversal")
            #else
            try route(false)
            let retired = dispatch("hotCueCommit", fields(ticket))
            holdRead(0, 0, 0)
            need(error(retired)?.code == "flx4_expired" && locked { cueWindows.contains { $0.0 == SQ_TRANSPORT_HOTCUE_CANCEL && $0.3 == 0 } },
              "route retirement cancels actual in-flight read without admitting a commit")
            try route(true)
            #endif
            try idle("retained contact does not re-issue on route reveal")
            send([[down, 0x07, 127]])
            try idle("held physical repeat lost authority")
            send([[down, 0x07, 0], [down, 0x07, 127]])
            event = try pad(slot, 8, false)
            ticket += 1
            #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
            need(try status(dispatch("hotCuePrepare", fields(ticket)).get()) == "pending" && enteredRead() == 2 &&
              locked { cueWindows.last?.2 } == sq_transport_result(SQ_TRANSPORT_BUSY),
              "successor cannot take the private bank while the cancelled decode is still entered")
            holdRead(0, 0, 0)
            #endif
          }
          let before = try live()
          let args = fields(ticket)
          try wait("same private bank decoded") {
            let pending = try dispatch("hotCuePrepare", args).get()
            need(status(pending) == "pending" || (status(pending) == "prepared" &&
              number(pending, "preparation") == ticket && pending["targetFrame"] as? Double == target), "exact stage status")
            need(pending["sequence"] == nil, "private stage has no structural receipt")
            return status(pending) == "prepared"
          }
          let staged = try live()
          need(staged.transport.source_frame == before.transport.source_frame &&
            staged.transport.accepted_structural_sequence == before.transport.accepted_structural_sequence &&
            staged.file.window_first_frame == before.file.window_first_frame, "worker-ready does not publish window, frontier, or cursor")
          if cancel {
            let windows = locked { cueWindows.count }
            let oldCancel = cue.merging(["preparation": ticket - 1]) { _, new in new }
            need(try status(dispatch("hotCueCancel", oldCancel).get()) == "cancelled" && locked { cueWindows.count } == windows,
              "late cleanup of the exact retired ticket cannot spend the successor's prepared bank")
          }
          let old = try cursors()
          let wrong = args.merging(["targetFrame": target + 1]) { _, new in new }
          need(error(dispatch("hotCueCommit", wrong))?.code == "hotcue_conflict", "another target cannot spend the preparation")
          let submitted = try dispatch("hotCueCommit", args).get()
          let sequence = number(submitted, "sequence")
          let observe = cue.merging(["sequence": sequence]) { x, _ in x }
          let pendingAck = try dispatch("hotCueObserve", observe).get()
          need(status(submitted) == "submitted" && UInt64(sequence) == staged.transport.accepted_structural_sequence + 1 &&
            status(pendingAck) == "pending", "atomic command alone advances the frontier")
          need(holdSigned(32, 3) == 0, "hold consuming callback after snapshot and before ACK")
          let hidden = dispatch("hotCueObserve", observe)
          let hiddenReady = dispatch("hotCueState", ["token": token, "slot": slot])
          let preAck = try live()
          finishSigned()
          need(try status(hidden.get()) == "pending" && status(hiddenReady.get()) == "pending" &&
            preAck.file.window_first_frame == staged.file.window_first_frame,
            "new snapshot cannot publish staged window, READY, or receipt before ACK")
          try renderJump(slot, target, from: old, aPlays: !a || !paused, bPlays: a || !paused)
          let ack = try dispatch("hotCueObserve", observe).get()
          let applied = try live()
          need(status(ack) == "applied" && number(ack, "sequence") == sequence && number(ack, "traversalRevision") == sequence &&
            number(ack, "commandTraversalRevision") == number(cue, "traversalRevision") && ack["targetFrame"] as? Double == target &&
            applied.file.window_first_frame == 0 && applied.transport.traversal_revision == UInt64(sequence) &&
            applied.file.missing_pcm_frames == 0, "exact applied journal and private bank adopted together")
          need(locked { cueWindows.allSatisfy { $0.3 == 0 || ($0.0 == SQ_TRANSPORT_HOTCUE_COMMIT && $0.1 == UInt64(ticket) && $0.3 == UInt64(sequence)) } },
            "only the exact commit has a sequence")
          need(error(dispatch("hotCueCommit", args)) != nil, "same pad edge cannot replay commit")
          if eof {
            let ordinary = try dispatch("deckBObserve", bWire).get()
            need(number(ordinary, "naturalEndCount") == 1 && ordinary["eof"] as? Bool == false &&
              ordinary["ready"] as? Bool == true && number(ordinary, "traversalRevision") == sequence,
              "historical EOF is retained without tagging the new paused traversal")
            let stale = bWire.merging(["outputEpoch": epoch, "traversalRevision": bTraversal]) { x, _ in x }
            need(error(dispatch("deckBPlay", stale))?.code == "stale_traversal", "old EOF cursor cannot reopen new traversal")
          }
          if paused {
            let playNote: UInt8 = a ? 0x90 : 0x91
            send([[playNote, 0x0b, 0], [playNote, 0x0b, 127]])
            if a { try playA(input("A"), true) }
            else { try playB(input("B"), bID, sequence, true) }
          }
          try stereo(1, 1, true, true)
          if cancel {
            let old = try cursors()
            let aWindow = locked { pair!.slots.0.file }
            let target = Double(aWindow.window_first_frame + 64)
            need(target + 32 < Double(aWindow.window_end_frame), "fresh desktop cue has measured A coverage")
            let cue = try key("A", aKey, target)
            let reply = try dispatch("hotCueSubmit", cue).get()
            let seq = number(reply, "sequence")
            let observe = cue.merging(["sequence": seq]) { x, _ in x }
            let pending = try dispatch("hotCueObserve", observe).get()
            need(status(reply) == "submitted" && seq > number(cue, "traversalRevision") &&
              status(pending) == "pending", "fresh desktop submit still admits")
            tick(32)
            try renderJump("A", target, from: old, aPlays: true, bPlays: true)
            let applied = try dispatch("hotCueObserve", observe).get()
            need(status(applied) == "applied" && number(applied, "sequence") == seq &&
              number(applied, "traversalRevision") == seq, "fresh desktop submit receives its own post-block ACK")
            print("FRESH DESKTOP CUE sequence=\(seq) received post-block ACK with exact stereo samples")
          }
          print("STAGED HOTCUE \(ack) initial=\(staged.file.window_first_frame) applied=\(applied.file.window_first_frame) samples=\(checked)")
          try finish()
          print("PASS \(mode)")
          return
        }

        send([[0x91, 0x0b, 127], [0xb6, 0x1f, 63], [0xb0, 0x13, 127], [0xb1, 0x13, 127],
              [0x97, 0x07, 127], [0x97, 0x06, 127]])
        let bPlay = try input("B")
        let cross = try input("pair"), aFader = try input("A"), bFader = try input("B")
        let aDown = try pad("A", 8, false)
        let aOtherPad = try pad("A", 7, false)
        try idle("one pending offer per addressed control")
        need(bPlay["operation"] == nil && bPlay["value"] == nil && bPlay["pad"] == nil && bPlay["clear"] == nil,
          "Play has only its deck key")
        need(cross["operation"] == nil && cross["value"] as? Double == 0.5 && cross["pad"] == nil && cross["clear"] == nil,
          "the pair offer has only its exact analog value and pair keys")
        for offer in [aFader, bFader] {
          need(offer["operation"] as? String == "fader" && offer["value"] as? Double == 1 &&
            offer["pad"] == nil && offer["clear"] == nil, "strip offers are not Play or pad edges")
        }
        let wrongCue = try key("A", aKey, 41.5).merging(identity(aFader)) { x, _ in x }
        need(error(dispatch("hotCueSubmit", wrongCue))?.code == "flx4_expired", "A fader cannot authorize an A pad jump")
        let wrongMix = mixArgs(aFader).merging(identity(aDown)) { _, x in x }
        need(error(dispatch("mixerSubmit", wrongMix))?.code == "flx4_expired", "A pad cannot authorize an A fader write")
        try playB(bPlay, bID, bTraversal, true)
        try mix(cross)
        try mix(aFader)
        try mix(bFader)
        let aHot = try key("A", aKey, 43.5)
        let aBefore = try cursors()
        let aCueSeq = try recall(aHot, aDown, hold: true) { try renderJump("A", 43.5, from: aBefore, aPlays: false, bPlays: true) }
        if audit.hasPrefix("cue-") {
          let admissionBefore = locked { jogCalls.count }
          let oldMIDIStamp = locked { midiTime }
          flx4.service()
          tick(32)
          let after = try cursors()
          let nativeA = locked { pair!.slots.0.transport }
          let nativeB = locked { pair!.slots.1.transport }
          let commands = locked { Array(jogCalls.dropFirst(admissionBefore)) }
          print("AUDIT \(audit) cue=\(aCueSeq) expectedFrame=43.5 observedFrame=\(after.0) traversal=\(nativeA.traversal_revision) peerFrame=\(after.1) peerPlaying=\(nativeB.playing) newSubmits=\(commands.map { ($0.slot, $0.command.operation, $0.command.value, $0.result, $0.sequence) })")
          need(after.0 == 43.5 && nativeA.traversal_revision == UInt64(aCueSeq) && commands.isEmpty,
            "pre-cue or unsettled-cue rim cannot move the successor traversal")
          send([[0xb0, 0x21, 0x41]], at: oldMIDIStamp)
          flx4.service()
          tick(32)
          let delayed = try cursors()
          need(delayed.0 == 43.5 && delayed.1 == after.1 + 32 && locked { jogCalls.count } == admissionBefore,
            "a delayed old hardware timestamp cannot obtain the acknowledged successor key")
          send([[0xb0, 0x21, 0x41]])
          flx4.service()
          tick(32)
          let fresh = try cursors()
          let newA = locked { pair!.slots.0.transport }
          need(fresh.0 == 1003.5 && fresh.1 == delayed.1 + 32 && newA.playing == 0 && newA.traversal_revision > UInt64(aCueSeq),
            "a fresh post-cue detent moves only the paused successor")
          print("FRESH_CUE_RIM frame=\(fresh.0) traversal=\(newA.traversal_revision)")
          try finish()
          print("PASS \(mode)")
          return
        }
        let otherHot = try key("A", aKey, 43.5)
        let otherBefore = try cursors()
        _ = try recall(otherHot, aOtherPad) { try renderJump("A", 43.5, from: otherBefore, aPlays: false, bPlays: true) }
        send([[0x98, 0x07, 127], [0x97, 0x07, 127]])
        try idle("shift changes action, not the held pad identity")
        send([[0x88, 0x07, 64], [0x98, 0x07, 127]])
        let clear = try pad("A", 8, true)
        need(error(dispatch("hotCueSubmit", aHot.merging(identity(clear)) { x, _ in x }))?.code == "flx4_expired",
          "shifted clear cannot authorize a native jump")
        send([[0x97, 0x07, 0], [0x90, 0x0b, 127]])
        try playA(input("A"), true)
        send([[0x99, 0x07, 0], [0x99, 0x07, 127]])
        let bDown = try pad("B", 8, false)
        let bHot = try key("B", wire(bID), 61.25)
        let bBefore = try cursors()
        _ = try recall(bHot, bDown) { try renderJump("B", 61.25, from: bBefore, aPlays: true, bPlays: true) }
        send([[0x99, 0x07, 0], [0x99, 0x07, 127]])
        let oldB = try pad("B", 8, false)
        let oldTime = locked { midiTime }
        let detached = try dispatch("deckBDetach", bWire).get()
        need(status(detached) == "submitted", "retire captured B")
        tick(16)
        try wait("B retired") { try status(dispatch("deckBObserve", bWire).get()) == "drained" }
        let b8 = Driver.DeckBSource(source: bID.source, generation: bID.generation + 1)
        _ = try configure(b8, throughWire: true)
        try idle("arm replacement B")
        let replacementKey = try key("B", wire(b8), 57.75)
        need(error(dispatch("hotCueSubmit", replacementKey.merging(identity(oldB)) { x, _ in x }))?.code == "flx4_expired",
          "same source / new generation cannot borrow old offer")
        send([[0x89, 0x07, 1]], at: oldTime - 1)
        send([[0x9a, 0x07, 127]])
        try idle("replacement and shift do not rearm a held B pad")
        try route(false)
        send([[0x97, 0x00, 127], [0x89, 0x07, 1]])
        try idle("covered edge cannot issue work")
        try route(true)
        send([[0x97, 0x00, 127]])
        try idle("reveal does not rearm covered hold")
        send([[0x87, 0x00, 1], [0x97, 0x00, 127]])
        _ = try pad("A", 1, false)
        send([[0x9a, 0x07, 127]])
        _ = try pad("B", 8, true)
        try finish()
        print("PASS \(mode) (\(checked) bit-exact stereo samples; both decks; exact paused/playing ACKs; one drained output)")
        return
      }
      send([[0x91, 0x0b, 0x7f], [0x91, 0x0b, 0], [0xb6, 0x1f, 127], [0xb1, 0x13, 0], [0x90, 0x0e, 127]])
      try idle("vacant B and pair; shifted Play excluded")
      send([[0xb0, 0x13, 127]])
      try mix(input("A"), held: true)
      try idle("A-only volume works without B authority")
      send([[0x90, 0x0b, 0x7f], [0x90, 0x0b, 0x7f]])
      try playA(input("A"), true)
      send([[0x90, 0x0b, 0x7f], [0xb6, 0x3f, 0x7f]])
      try idle("held repeat and standalone LSB do not act")
      let bTraversal = try configure(bID, throughWire: true)
      try idle("arm exact B only after READY")
      send([[0x91, 0x0b, 127]])
      try playB(input("B"), bID, bTraversal, true)
      try stereo(1, 1, true, true)
      send([[0xb0, 0x24, 0], [0xb1, 0x24, 0], [0xb0, 0x33, 127], [0xb1, 0x33, 127],
            [0x90, 0x66, 127], [0x91, 0x52, 127]])
      try idle("trim/volume LSB and shifted fader-start are not channel volume")
      send([[0xb0, 0x13, 127], [0xb0, 0x13, 0], [0xb1, 0x13, 64]])
      let leftVolume = try input("A")
      need(leftVolume["slotA"] as? [String: Int64] == aKey && leftVolume["slotB"] == nil &&
        leftVolume["value"] as? Double == 0, "only the last A level is offered with exact A ownership")
      var wrongOperation = mixArgs(leftVolume)
      wrongOperation["operation"] = "filter"
      need(error(dispatch("mixerSubmit", wrongOperation))?.code == "flx4_expired", "volume offer cannot become Filter")
      var wrongValue = mixArgs(leftVolume)
      wrongValue["value"] = 0.5
      need(error(dispatch("mixerSubmit", wrongValue))?.code == "flx4_expired", "offer does not authorize another level")
      var wrongKey = mixArgs(leftVolume)
      wrongKey["slot"] = "B"; wrongKey["slotA"] = nil
      wrongKey["slotB"] = ["sourceId": bID.source, "generation": bID.generation]
      need(error(dispatch("mixerSubmit", wrongKey))?.code == "flx4_expired", "A offer does not authorize actual current B")
      try mix(leftVolume, held: true)
      try stereo(0, 1, true, true)
      let rightVolume = try input("B")
      need(rightVolume["slotA"] == nil && (rightVolume["slotB"] as? [String: Int64])?["generation"] == Int64(bID.generation),
        "B volume offer has only exact B custody")
      try mix(rightVolume, held: true, revoke: true)
      try stereo(0, 64.0 / 127, true, true)
      send([[0xb0, 0x13, 127], [0xb1, 0x13, 127]])
      try mix(input("A"))
      try mix(input("B"))
      try stereo(1, 1, true, true)

      send([[0xb6, 0x1f, 127]])
      let issuedBeforeModal = try input("pair")
      send([[0x81, 0x0b, 0], [0x91, 0x0b, 127]])
      let beforeModal = locked { midiTime }
      try route(false)
      send([[0xb6, 0x1f, 0]])
      try idle("routed-off port must not issue a pending or fresh offer")
      try route(true)
      need(error(dispatch("mixerSubmit", mixArgs(issuedBeforeModal)))?.code == "flx4_expired",
           "false/true retires an already issued but unadmitted intent")
      send([[0x81, 0x0b, 0], [0xb6, 0x1f, 127]], at: beforeModal)
      send([[0x91, 0x0b, 127]])
      try idle("stale release/movement and held Play cannot cross rearm")
      send([[0x81, 0x0b, 0], [0x91, 0x0b, 127]])
      _ = try input("B")
      try idle("a real fresh Play edge is offered exactly once")

      send([[0xb6, 0x1f, 127], [0xb6, 0x1f, 0], [0xb6, 0x3f, 127]])
      let left = try input("pair")
      need(left["value"] as? Double == 0, "latest MSB wins; LSB ignored")
      try mix(left, held: true, revoke: true)
      try stereo(1, 0, true, true)
      for (code, aGain, bGain) in [(UInt8(62), 1.0, 62.0 / 63), (63, 1, 1), (64, 1, 1), (65, 62.0 / 63, 1)] {
        send([[0xb6, 0x1f, code]])
        let movement = try input("pair")
        if code == 63 || code == 64 { need(movement["value"] as? Double == 0.5, "exact software center") }
        try mix(movement)
        if legacyLaw {
          let position = (code <= 63 ? Double(code) : Double(code) - 1) / 126
          let angle = position * Double.pi / 2
          try stereo(cos(angle), sin(angle), true, true)
        } else {
          try stereo(aGain, bGain, true, true)
        }
      }
      send([[0xb6, 0x1f, 127]])
      try mix(input("pair"))
      try stereo(0, 1, true, true)
      send([[0x90, 0x0b, 0], [0x90, 0x0b, 127]])
      try playA(input("A"), false)
      try stereo(0, 1, false, true)
      send([[0x81, 0x0b, 127], [0x91, 0x0b, 127]])
      try playB(input("B"), bID, bTraversal, false)
      try stereo(0, 1, false, false)

      send([[0xb6, 0x1f, 0]])
      let expired = try input("pair")
      locked { midiTime += 161_000_000 }
      need(error(dispatch("mixerSubmit", mixArgs(expired)))?.code == "flx4_expired", "age rechecked at real submit")
      send([[0xb6, 0x1f, 0]], at: 0)
      try idle("zero timestamp does not mint authority")
      send([[0xb6, 0x1f, 0]])
      let lostFocus = try input("pair")
      midi.setForeground(false)
      need(error(dispatch("mixerSubmit", mixArgs(lostFocus)))?.code == "flx4_expired", "immediate foreground cutoff")
      midi.setForeground(true); flx4.service()
      send([[0xb6, 0x1f, 0]])
      let removed = try input("pair")
      let oldPort = endpoints.read!
      endpoints.notify(.removed(9, .source))
      need(error(dispatch("mixerSubmit", mixArgs(removed)))?.code == "flx4_expired", "topology revokes before Main rebind")
      flx4.service()
      send([[0xb6, 0x1f, 0]], to: oldPort)
      try idle("held former port closure cannot reach new binding")

      // The move and B press were sampled before B retired; neither may
      // target its successor. The A edge in the same batch still acts.
      send([[0x80, 0x0b, 0], [0x81, 0x0b, 0], [0xb6, 0x1f, 0], [0x90, 0x0b, 127],
            [0x91, 0x0b, 127], [0xb0, 0x13, 64], [0xb1, 0x13, 0]])
      let oldPacketTime = locked { midiTime }
      let keptA = try input("A")
      let detached = try dispatch("deckBDetach", bWire).get()
      need(status(detached) == "submitted", "request exact B retirement")
      tick(16)
      try wait("B retired") { try status(dispatch("deckBObserve", bWire).get()) == "drained" }
      try playA(keptA, true)
      let b8 = Driver.DeckBSource(source: bID.source, generation: bID.generation + 1)
      let replacement = try configure(b8, throughWire: true)
      try mix(input("A")) // The A volume from the mixed packet survives B's retirement.
      try idle("B and pair pending work cannot be rekeyed")
      send([[0xb6, 0x1f, 0], [0xb1, 0x13, 0]], at: oldPacketTime)
      try idle("old measured packet first delivery cannot borrow the same source's renewed assignment")
      send([[0x91, 0x0b, 127]])
      try idle("held B repeat after replacement must not play successor")
      send([[0x91, 0x0b, 0], [0x91, 0x0b, 127]])
      try playB(input("B"), b8, replacement, true)
      send([[0xb1, 0x13, 32], [0xb6, 0x1f, 63]])
      try mix(input("pair"))
      try mix(input("B"))
      let centerA = legacyLaw ? cos(Double.pi / 4) : 1
      let centerB = legacyLaw ? sin(Double.pi / 4) : 1
      try stereo(centerA * 64 / 127, centerB * 32 / 127, true, true)
      try finish()
      print("PASS \(mode) (\(checked) bit-exact stereo samples; exact deck/mixer ACKs; one drained output)")
      return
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
    if gainCase {
      let supported = mode == "gain"
      let activationWire = try activation.get()
      need((dlsym(native.image.handle, "sq_transport_mixer_gain_submit_v1") != nil) == supported && native.mixer?.eqSubmit != nil,
        "the exact fake cohort has v2 EQ with the expected optional Gain export")
      need(activationWire["mixerGainVersion"] as? Int == (supported ? 1 : nil) && activationWire["mixerEqVersion"] as? Int == 1,
        "activation advertises only real capabilities and retains EQ")
      let snapshot = try dispatch("snapshot", leased).get()
      need(snapshot["mixerGainVersion"] == nil, "ordinary snapshot is not Gain discovery")
      need(error(dispatch("mixerState", ["token": UUID().uuidString]))?.code == "stale_lease", "foreign lease has no discovery")

      let aKey: [String: Int64] = ["sourceId": 19, "generation": 5]
      func key(_ id: Driver.DeckBSource) -> [String: Int64] { ["sourceId": Int64(id.source), "generation": Int64(id.generation)] }
      let bKey = key(bID)
      @discardableResult func discover(_ peer: [String: Int64]) throws -> sq_transport_snapshot_v2 {
        let state = try dispatch("mixerState", leased).get()
        need(status(state) == "ready" && state["token"] as? String == token && number(state, "outputEpoch") == epoch &&
             state["slotA"] as? [String: Int64] == aKey && state["slotB"] as? [String: Int64] == peer &&
             state["mixerGainVersion"] as? Int == (supported ? 1 : nil) && state["mixerEqVersion"] as? Int == 1,
             "discovery binds both capabilities to the exact live epoch and keys")
        return locked { pair! }
      }
      try discover(["sourceId": 0, "generation": 0])
      _ = try dispatch("play", leased, pump: true).get()
      func playB(_ id: Driver.DeckBSource) throws {
        let assignment = try configure(id, throughWire: true)
        let reply = try dispatch("deckBPlay", wire(id).merging(["outputEpoch": epoch, "traversalRevision": assignment]) { x, _ in x }).get()
        need(status(reply) == "submitted", "B play admits the exact renewed assignment")
        tick()
      }
      try playB(bID)
      let discovered = try discover(bKey)
      let (host, owner) = locked { mixerHost! }
      let mixer = native.mixer!
      // Direct callers still get the actual native legacy ABI refusal.
      for write in [mixer.submit, mixer.eqSubmit!] {
        var command = sq_transport_mixer_command_v1()
        command.output_stream_epoch = UInt64(epoch)
        command.operation = UInt32(SQ_TRANSPORT_MIXER_GAIN)
        command.slot = UInt32(SQ_TRANSPORT_SLOT_A)
        command.slots.0 = .init(source_id: 19, generation: 5)
        command.value = 2
        var seq: UInt64 = 0
        need(write(host, owner, &command, &seq) == SQ_TRANSPORT_INVALID && seq == 0, "v1/v2 reject op 6 with valid keys")
      }
      func command(_ side: String, _ key: [String: Int64], _ value: Double) -> Wire {
        ["token": token, "outputEpoch": epoch, "operation": "gain", "slot": side, "slot\(side)": key, "value": value]
      }
      let aGain = command("A", aKey, 2), bGain = command("B", bKey, 0.5)
      func replacing(_ base: Wire, _ field: String, _ value: Any) -> Wire { base.merging([field: value]) { _, new in new } }
      let malformed = [-0.001, 2.001, Double.nan, Double.infinity].map { replacing(aGain, "value", $0) } + [
        replacing(aGain, "value", true), replacing(aGain, "operation", 6), replacing(aGain, "slot", "B"),
        replacing(aGain, "slotB", ["sourceId": 0, "generation": 0]), replacing(bGain, "slotA", aKey),
        replacing(aGain, "sequence", 1), replacing(aGain, "slotA", ["sourceId": 19, "generation": 5, "extra": 1])]
      for fields in malformed {
        need(error(dispatch("mixerSubmit", fields))?.code == "invalid_arguments", "malformed Gain never reaches native admission")
      }
      for fields in [aGain, bGain] where !supported {
        let refusal = try dispatch("mixerSubmit", fields).get()
        need(status(refusal) == "unavailable" && refusal["token"] as? String == token && refusal["sequence"] == nil,
          "present v2 is not Gain support; legacy never admits op 6")
      }
      let unchanged = try discover(bKey)
      need(unchanged.slots.0.transport.accepted_structural_sequence == discovered.slots.0.transport.accepted_structural_sequence &&
           unchanged.slots.0.transport.completed_structural_sequence == discovered.slots.0.transport.completed_structural_sequence,
           "refusals do not enter the FIFO")
      print("CAPS epoch=\(epoch) gain=\(supported ? "1" : "absent") eq=1; \(malformed.count) invalid envelopes and both direct legacy submits refused")

      func observe(_ seq: Int64) throws -> Wire {
        try dispatch("mixerObserve", ["token": token, "outputEpoch": epoch, "sequence": seq]).get()
      }
      func exact(_ reply: Wire, _ seq: Int64) {
        need(status(reply) == "applied" && reply["token"] as? String == token && number(reply, "outputEpoch") == epoch &&
          number(reply, "sequence") == seq && number(reply, "structuralSequence") == seq, "exact post-block receipt, not admission")
      }
      func apply(_ fields: Wire, holding: Bool = false) throws -> Int64 {
        let submit = try dispatch("mixerSubmit", fields).get()
        need(status(submit) == "submitted" && submit["token"] as? String == token && number(submit, "outputEpoch") == epoch,
          "exact mixer admission for \(fields["slot"]!) \(fields["operation"]!)")
        let seq = number(submit, "sequence")
        let pending = try observe(seq)
        need(status(pending) == "pending", "admission without callback is not applied")
        if holding {
          typealias Hold = @convention(c) (UInt32, UInt32) -> Int32
          typealias Release = @convention(c) () -> Void
          let hold = unsafeBitCast(dlsym(native.image.handle, "sq_ffi_test_hold_signed")!, to: Hold.self)
          let release = unsafeBitCast(dlsym(native.image.handle, "sq_ffi_test_finish_block")!, to: Release.self)
          need(hold(17, 3) == 0, "real callback held after snapshot before ACK")
          let mid = dispatch("mixerObserve", ["token": token, "outputEpoch": epoch, "sequence": seq])
          let state = dispatch("mixerState", leased)
          release()
          let discovery = try state.get()
          need(status(try mid.get()) == "pending" && status(discovery) == "pending" && discovery["mixerGainVersion"] == nil,
            "pre-ACK snapshot neither completes the sequence nor advertises discovery")
        } else { tick(17) }
        let ack = try observe(seq)
        exact(ack, seq)
        if holding {
          print("ACK \(fields["operation"]!) \(fields["slot"]!) epoch=\(epoch) sequence=\(seq) frontier=\(number(ack, "structuralSequence")) held=pending")
        }
        return seq
      }
      // The old image still executes v2 through this same wire, without Gain.
      _ = try apply(replacing(command("A", aKey, 0), "operation", "eqLow"))
      func enableCue(_ side: String, _ key: [String: Int64]) throws -> Wire {
        let request: Wire = ["token": token, "outputEpoch": epoch, "sourceId": key["sourceId"]!,
          "generation": key["generation"]!, "slot": side]
        let admitted = try dispatch("pflSubmit", replacing(request, "enabled", true)).get()
        need(status(admitted) == "submitted", "\(side) PFL admits on the exact fake route")
        tick()
        return replacing(request, "sequence", number(admitted, "sequence"))
      }
      let cueA = try enableCue("A", aKey), cueB = try enableCue("B", bKey)
      func checkCue(_ request: Wire) throws {
        let ack = try dispatch("pflObserve", request).get()
        exact(ack, number(request, "sequence"))
        need(ack["enabled"] as? Bool == true && ack["slot"] as? String == request["slot"] as? String &&
          number(ack, "sourceId") == number(request, "sourceId") && number(ack, "generation") == number(request, "generation"),
          "Gain preserves the exact assignment-owned PFL receipt")
      }
      try checkCue(cueA); try checkCue(cueB)
      var compared = 0
      func compare(_ peer: [String: Int64], _ trimA: Double, _ trimB: Double, cueB: Bool = true) throws {
        let before = try discover(peer)
        let startA = Int(before.slots.0.transport.source_frame), startB = Int(before.slots.1.transport.source_frame)
        let frames = 41
        tick(UInt32(frames))
        for i in 0..<frames {
          for ch in 0..<2 {
            let a = Double(pcm(false, startA + i, ch)) / 32768, b = Double(pcm(true, startB + i, ch)) / 32768
            need(sample(UInt32(4*i + ch)).bitPattern == Float(trimA*a + trimB*b).bitPattern, "exact master PCM \(i):\(ch) at \(trimA)/\(trimB)")
            need(sample(UInt32(4*i + ch + 2)).bitPattern == Float(a + (cueB ? b : 0)).bitPattern,
              "bit-exact unchanged nonzero pre-fader cue \(i):\(ch)")
          }
        }
        let after = try discover(peer)
        need(after.slots.0.transport.source_frame == Double(startA + frames) && after.slots.1.transport.source_frame == Double(startB + frames),
          "same block advances both exact source cursors")
        compared += frames
      }
      try compare(bKey, 1, 1)
      if supported {
        let before = try discover(bKey).slots.0.transport
        need(error(dispatch("mixerSubmit", replacing(aGain, "outputEpoch", epoch + 1)))?.code == "stale_epoch", "Gain rejects stale epoch")
        need(error(dispatch("mixerSubmit", command("A", ["sourceId": 31, "generation": 7], 2)))?.code == "stale_source", "Gain rejects a live key for the wrong slot")
        let after = try discover(bKey).slots.0.transport
        need(before.accepted_structural_sequence == after.accepted_structural_sequence, "stale requests never enqueue")
        let endpoints = FLX4Endpoints()
        let midi = FLX4MIDIInput(control: flx4, ops: endpoints, clock: { locked { midiTime } })
        midi.start(foreground: true)
        defer { midi.stop() }
        _ = try dispatch("flx4RouteAuthority", ["active": true]).get(); flx4.service()
        func pollTrim() throws -> Wire { try dispatch("flx4Input", ["token": token, "visit": 1]).get() }
        need(try status(pollTrim()) == "idle", "arm both strips")
        sendPacket([[0xb0, 0x04, 0], [0xb0, 0x04, 127], [0xb1, 0x04, 63],
                    [0xb0, 0x24, 0], [0xb1, 0x24, 127]], at: nil, to: endpoints.read!)
        func physical(_ side: String, _ key: [String: Int64], _ value: Double) throws -> Wire {
          let offer = try pollTrim()
          need(offer["operation"] as? String == "gain" && offer["slot"] as? String == side &&
               offer["slot" + side] as? [String: Int64] == key && offer["value"] as? Double == value,
               "exact TRIM MSB and strip: \(offer)")
          return command(side, key, value).merging(["flx4Intent": offer["intent"]!]) { _, new in new }
        }
        let physicalA = try physical("A", aKey, 2), physicalB = try physical("B", bKey, 1)
        need(try status(pollTrim()) == "idle", "no LSB or overwritten A offers")
        need(error(dispatch("mixerSubmit", replacing(physicalB, "operation", "fader")))?.code == "flx4_expired",
             "even at identical value and strip, trim is not channel volume")
        sendPacket([[0xb1, 0x13, 127]], at: nil, to: endpoints.read!)
        let level = try pollTrim()
        need(level["operation"] as? String == "fader" && level["value"] as? Double == 1, "independent B fader offer")
        need(error(dispatch("mixerSubmit", replacing(physicalB, "flx4Intent", level["intent"]!)))?.code == "flx4_expired",
             "channel volume cannot authorize trim either")
        _ = try apply(physicalB)
        _ = try apply(physicalA, holding: true)
        need(error(dispatch("mixerSubmit", physicalA))?.code == "flx4_expired", "trim offer spent once")
        tick(128); try compare(bKey, 2, 1)
        sendPacket([[0xb1, 0x04, 64]], at: nil, to: endpoints.read!)
        _ = try apply(physical("B", bKey, 1))  // both middle MSBs map to unity
        sendPacket([[0xb1, 0x04, 21]], at: nil, to: endpoints.read!)
        _ = try apply(physical("B", bKey, 1.0 / 3))
        tick(128); try compare(bKey, 2, 1.0 / 3)
        sendPacket([[0xb1, 0x04, 0]], at: nil, to: endpoints.read!)
        _ = try apply(physical("B", bKey, 0), holding: true)
        tick(128); try compare(bKey, 2, 0)
        let old = try apply(bGain, holding: true)
        tick(128); try compare(bKey, 2, 0.5)
        try checkCue(cueA); try checkCue(cueB)
        sendPacket([[0xb1, 0x04, 0]], at: nil, to: endpoints.read!)
        let retiredOffer = try physical("B", bKey, 0)

        let detach = try dispatch("deckBDetach", bWire).get()
        need(status(detach) == "submitted", "B retire admits")
        tick()
        try wait("B exact worker drain") { try status(dispatch("deckBObserve", bWire).get()) == "drained" }
        let renewed = Driver.DeckBSource(source: bID.source, generation: bID.generation + 1)
        try playB(renewed)
        let fresh = key(renewed)
        let staleReceipt = try observe(old)
        need(status(staleReceipt) == "superseded" && staleReceipt["sequence"] == nil, "old B Gain cannot settle for the same-ID replacement")
        need(error(dispatch("mixerSubmit", bGain))?.code == "stale_source", "old B key cannot write the replacement")
        try compare(fresh, 2, 1, cueB: false)
        try checkCue(cueA)
        need(error(dispatch("pflObserve", cueB))?.code == "stale_source", "B's PFL receipt cannot address the replacement")
        need(try status(pollTrim()) == "idle", "arm only the newly admitted B")
        need(error(dispatch("mixerSubmit", replacing(retiredOffer, "slotB", fresh)))?.code == "flx4_expired",
             "a held B offer cannot be restamped onto the renewed generation")
        sendPacket([[0xb1, 0x04, 0]], at: nil, to: endpoints.read!)
        _ = try apply(physical("B", fresh, 0))
        tick(128); try compare(fresh, 2, 0, cueB: false)
        print("REPLACE B source=\(renewed.source) generation=\(bID.generation)->\(renewed.generation) trim=unity, old sequence=\(old) superseded, A trim and cue retained")
      }
      try finish()
      print("PASS \(mode) exact keyed master and unchanged PFL, \(compared) four-channel frames, one drained endpoint")
      return
    }
    if eqCase {
      let supported = mode == "dry-eq" || rotaryCase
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
      let invalidOpcode = dispatch("mixerSubmit", ["token": token, "outputEpoch": epoch,
        "operation": 6, "slot": "A", "slotA": aKey, "value": 1.0])
      need(error(invalidOpcode)?.code == "invalid_arguments", "raw native opcodes never reach the mixer")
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
      if rotaryCase {
        let endpoints = FLX4Endpoints()
        let midi = FLX4MIDIInput(control: flx4, ops: endpoints, clock: { locked { midiTime } })
        midi.start(foreground: true)
        defer { midi.stop() }
        _ = try dispatch("flx4RouteAuthority", ["active": true]).get(); flx4.service()
        func poll() throws -> Wire { try dispatch("flx4Input", ["token": token, "visit": 1]).get() }
        need(try status(poll()) == "idle", "arm acknowledged A/B")
        sendPacket([[0xb0, 0x17, 64], [0xb1, 0x18, 64], [0xb6, 0x07, 64],
                    [0x96, 0x08, 127], [0xb4, 0x02, 127]], at: nil, to: endpoints.read!)
        need(try status(poll()) == "idle", "wrong bank, Smart CFX and Beat FX do not offer a dry control")
        for side in ["A", "B"] {
          let peer = side == "B", key = peer ? bKey : aKey
          let deck: UInt8 = peer ? 0xb1 : 0xb0
          let rows: [(String, UInt8, UInt8)] = [("filter", 0xb6, peer ? 0x18 : 0x17),
            ("eqHigh", deck, 0x07), ("eqMid", deck, 0x0b), ("eqLow", deck, 0x0f)]
          // All four same-slot/identical-value offers coexist; swapping a real ID
          // between any two controls is refused without consuming either offer.
          sendPacket(rows.map { [$0.1, $0.2, 64] } + rows.map { [$0.1, $0.2 + 0x20, 127] }, at: nil, to: endpoints.read!)
          var issued = [String: Wire]()
          func request(_ op: String, _ value: Double, _ offer: Wire) -> Wire {
            need(status(offer) == "intent" && offer["operation"] as? String == op && offer["slot"] as? String == side &&
              offer["slot" + side] as? [String: Int64] == key && offer["value"] as? Double == value, "exact rotary \(side) \(op) \(value): \(offer)")
            return ["token": token, "outputEpoch": epoch, "slot": side, "slot" + side: key,
              "operation": op, "value": value, "flx4Intent": offer["intent"]!]
          }
          @discardableResult func consume(_ fields: Wire) throws -> Int64 {
            let admit = try dispatch("mixerSubmit", fields).get()
            need(status(admit) == "submitted", "rotary enters FIFO")
            need(try status(observeMixer(admit)) == "pending", "wait for actual consuming callback")
            tick(32)
            let receipt = try observeMixer(admit), sequence = number(admit, "sequence")
            need(status(receipt) == "applied" && receipt["token"] as? String == token &&
                 number(receipt, "outputEpoch") == epoch && number(receipt, "sequence") == sequence &&
                 number(receipt, "structuralSequence") == sequence, "rotary receipt at exact consuming frontier")
            return sequence
          }
          for _ in rows {
            let offer = try poll()
            need(offer["operation"] is String, "no physical rotary offer: \(offer)")
            let op = offer["operation"] as! String
            issued[op] = request(op, 0, offer)
          }
          need(Set(issued.keys) == Set(rows.map { $0.0 }), "separate offers")
          need(try status(poll()) == "idle", "LSBs ignored")
          for (op, fields) in issued {
            for (other, foreign) in issued where other != op {
              let swapped = fields.merging(["flx4Intent": foreign["flx4Intent"]!]) { _, new in new }
              need(error(dispatch("mixerSubmit", swapped))?.code == "flx4_expired", "same-slot same-value swapped \(op)/\(other)")
            }
          }
          for (op, statusByte, cc) in rows {
            try consume(issued[op]!)
            let raw: UInt8 = peer ? 127 : 0
            let value = (peer ? 1.0 : -1.0) * (op == "filter" ? 1 : 6)
            sendPacket([[statusByte, cc, raw]], at: nil, to: endpoints.read!)
            let sequence = try consume(request(op, value, try poll()))
            for _ in 0..<(op == "filter" ? 10 : 5) { tick(256) }
            if op == "filter" { _ = try compare(true, filter: (peer, peer)) }
            else {
              let before = try cursorPair(), count = 128
              let a = Int(before.slots.0.transport.source_frame), b = Int(before.slots.1.transport.source_frame)
              tick(UInt32(count))
              for ch in 0..<2 {
                // Bilinear first-order shelves and normalized second-order band-pass.
                let k = tan(Double.pi * (op == "eqMid" ? 1000 : op == "eqLow" ? 180 : 2500) / 48000)
                let q = sqrt(2.0), g = pow(10, value / 20) - 1
                var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
                for i in -1024..<count {
                  let x = Double(pcm(peer, (peer ? b : a) + i, ch)) / 32768
                  let y: Double
                  if op == "eqMid" {
                    y = (q*k*(x-x2) + 2*(1-k*k)*y1 - (1-q*k+k*k)*y2) / (1+q*k+k*k)
                  } else {
                    y = ((op == "eqLow" ? k*(x+x1) : x-x1) + (1-k)*y1) / (1+k)
                  }
                  (x2,x1,y2,y1) = (x1,x,y1,y)
                  if i >= 0 {
                    let dry = Double(pcm(!peer, (peer ? a : b)+i, ch)) / 32768
                    need(abs(Double(sample(UInt32(2*i+ch))) - (dry + x + g*y)) < 1e-7, "\(side) \(op) returned stereo + dry peer")
                  }
                }
              }
              pcmFrames += count
            }
            let left = sample(0), right = sample(1)
            sendPacket([[statusByte, cc, peer ? 85 : 32]], at: nil, to: endpoints.read!)
            try consume(request(op, (peer ? 1.0 / 3 : -0.5) * (op == "filter" ? 1 : 6), try poll()))
            sendPacket([[statusByte, cc, 64]], at: nil, to: endpoints.read!)
            try consume(request(op, 0, try poll())); settleTone()
            need(try compare(true) == 0, "physical neutral restores exact nonzero dry stereo")
            print("ROTARY \(side) \(op) status=\(statusByte) cc=\(cc) raw=\(raw) value=\(value) postBlock=\(sequence) samples=256 firstStereo=(\(left),\(right)) dryReset=exact")
          }
        }
        try finish(); print("PASS \(mode): eight packet-to-PCM controls, \(pcmFrames) stereo frames, swapped offers refused"); return
      }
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
        need(status(reply) == "cursor", "exact wire B cursor, got \(reply)")
        return locked { pair! }
      }
      if mode == "keyed-desktop-jog" {
        need(active["djDeckJogVersion"] as? Int == 1, "jog capability")
        let apcm = try ManualPickPCM(aURL), bpcm = try ManualPickPCM(bURL)
        func pointer(_ side: String, _ contact: Int, top: Bool, playing: Bool, traversal: Int64) -> Wire {
          var fields: Wire = side == "B" ? bWire : ["token": token, "sourceId": 19, "generation": 5]
          fields["slot"] = side; fields["outputEpoch"] = epoch
          fields["assignmentSequence"] = side == "B" ? assignment : number(active, "assignmentSequence")
          fields["traversalRevision"] = traversal; fields["contact"] = contact
          fields["top"] = top; fields["playing"] = playing
          return fields
        }
        @discardableResult func inputJog(_ fields: Wire, _ action: String, _ value: Double = 0,
                                         _ expected: String = "accepted") throws -> Wire {
          locked { midiTime += 4_000_000 }
          let args = fields.merging(["action": action, "value": value]) { _, v in v }
          let result = try dispatch("djDeckJog", args).get()
          need(status(result) == expected, "expected \(expected) on \(action), got \(result)")
          return result
        }
        let paused = pointer("B", 1, top: false, playing: false, traversal: assignment)
        try inputJog(paused, "begin")
        let pausedCount = locked { jogCalls.count }
        need(error(dispatch("djDeckJog", paused.merging(["action": "contact", "value": 1.0]) { _, v in v })) != nil,
             "a contact cannot carry detents")
        for _ in 1...3 {
          locked { midiTime += 246_000_000 }; flx4.service() // inputJog advances another 4 ms.
          let held = try inputJog(paused, "contact")
          need(number(held, "acceptedTraversal") == assignment && locked { jogCalls.count } == pausedCount,
               "sub-detent motion keeps the paused contact without seeking")
        }
        locked { midiTime += 246_000_000 }; flx4.service()
        let back = try inputJog(paused, "turn", -1)
        need(number(back, "acceptedTraversal") == assignment && locked { jogCalls.count } == pausedCount,
             "backwards at frame zero clamps before the forward step")
        let forward = try inputJog(paused, "turn", 1)
        tick(128)
        let one = try observe().slots.1.transport
        need(one.source_frame == 960 && one.traversal_revision == UInt64(number(forward, "acceptedTraversal")),
             "one forward step after the reversal")
        let pausedBefore = try observe().slots.0.transport.source_frame
        let seek = try inputJog(paused, "turn", 2)
        try inputJog(paused, "end", 0, "released")
        tick(128)
        let after = try observe()
        let at = number(seek, "acceptedTraversal")
        need(after.slots.1.transport.traversal_revision == UInt64(at) && after.slots.1.transport.source_frame == 2880 &&
          after.slots.1.transport.playing == 0, "cold B navigates silently")
        for i in 0..<128 { for ch in 0..<2 {
          need(sample(UInt32(2*i+ch)) == apcm.sample(pausedBefore + Double(i), ch), "silent seek leaves exact A")
        } }
        try inputJog(paused, "contact", 0, "refused")
        try inputJog(paused, "turn", -1, "refused")
        let play = try dispatch("deckBPlay", key(at)).get()
        need(status(play) == "submitted", "ordinary Play on paused jog traversal")
        tick(256)
        var now = try observe()
        func verify(_ aRate: Double, _ bRate: Double) throws {
          let a = now.slots.0.transport.source_frame, b = now.slots.1.transport.source_frame
          tick(128)
          now = try observe()
          for i in 0..<128 { for ch in 0..<2 {
            let expected = apcm.sample(a + Double(i)*aRate, ch) + bpcm.sample(b + Double(i)*bRate, ch)
            need(abs(sample(UInt32(2*i+ch)) - expected) < 0.000002, "returned PCM follows each signed trajectory")
          } }
          need(abs(now.slots.0.transport.source_frame - a - 128*aRate) < 1e-7 &&
            abs(now.slots.1.transport.source_frame - b - 128*bRate) < 1e-7, "independent frame advance")
          print("PCM 128 stereo frames verified A=\(aRate) B=\(bRate)")
        }
        let rim = pointer("A", 1, top: false, playing: true, traversal: Int64(now.slots.0.transport.traversal_revision))
        need(locked { primaryRim.isEmpty }, "first A rim starts on a quiet deck")
        let aKey: Wire = ["token": token, "outputEpoch": epoch, "sourceId": 19, "generation": 5]
        func primary() throws -> Wire { try dispatch("primarySnapshot", aKey).get() }
        func waitForRelease(_ contact: Int64, at least: UInt64) throws {
          try wait("post-block contact receipt on both cached A paths") {
            for read in [try primary(), try dispatch("snapshot", leased).get()] {
              guard read["settledJogContact"] as? Int64 == contact, read["jogSettled"] as? Bool == true,
                    number(read, "structuralSequence") >= least else { return false }
            }
            return true
          }
        }
        // Freeze the passive poll immediately after the first real Rim Step.
        // Both cached reads still have the pre-contact traversal and cursor.
        let frontier = now.slots.0.transport.completed_structural_sequence
        try wait("ordinary quiet A publication") {
          let read = try primary()
          return read["jogSettled"] as? Bool == true && number(read, "structuralSequence") == frontier
        }
        locked { holdRimPolls = true }
        try inputJog(rim, "begin")
        try inputJog(rim, "contact", 0, "refused")
        try inputJog(rim, "turn", 0.125)
        let step = locked { primaryRim.last! }
        need(step.result == SQ_TRANSPORT_OK && step.sequence > frontier, "actual A rim entered")
        need(holdSigned(128, 3) == 0, "hold Rim Step before ACK")
        var foreign = rim; foreign["contact"] = 99
        try inputJog(foreign, "cancel", 0, "refused")
        try inputJog(rim, "end", 0, "released")
        let attempt = locked { primaryRim.last! }
        try inputJog(foreign, "cancel", 0, "refused")
        let staleReads = [try primary(), try dispatch("snapshot", leased).get()]
        locked { holdRimPolls = false }
        finishSigned()
        need(attempt.command.operation == SQ_TRANSPORT_RIM_RETURN && attempt.command.gesture == step.command.gesture &&
             attempt.result == SQ_TRANSPORT_BUSY && attempt.sequence == 0, "A owes exact Return behind Step")
        for read in staleReads {
          need(number(read, "structuralSequence") == frontier && number(read, "traversalRevision") == number(rim, "traversalRevision"),
               "pre-rim cursor is still cached")
          need(read["jogSettled"] as? Bool == false && read["settledJogContact"] == nil,
               "cached pre-rim sample cannot authorize A during Return")
        }
        flx4.service() // Retry on the same owner without a MIDI binding.
        let returned = locked { primaryRim.last! }
        need(returned.command.operation == SQ_TRANSPORT_RIM_RETURN && returned.command.gesture == step.command.gesture &&
             returned.result == SQ_TRANSPORT_OK && returned.sequence > step.sequence, "exact A Return after step")
        need(holdSigned(128, 3) == 0, "hold Return after snapshot before ACK")
        let earlyA = try observe().slots.0.transport
        need(earlyA.rim_gesture == 0 && earlyA.completed_structural_sequence == step.sequence &&
             earlyA.accepted_structural_sequence == returned.sequence, "returned snapshot visible ahead of ACK")
        try wait("A cursor reached Return snapshot without settling") {
          number(try primary(), "renderedFrames") == earlyA.rendered_frames
        }
        let pending = try primary()
        need(pending["jogSettled"] as? Bool == false && pending["settledJogContact"] == nil, "no pre-ACK A receipt")
        finishSigned()
        try waitForRelease(1, at: returned.sequence)
        print("A cached=\(frontier) step=\(step.sequence) Return attempt=\(attempt.result) ACK=\(returned.sequence)")
        var bend = rim; bend["contact"] = 2
        try inputJog(bend, "begin"); try inputJog(bend, "turn", 0.125)
        tick(256); now = try observe(); try verify(1.125, 1)
        try inputJog(bend, "turn", -0.125)
        tick(256); now = try observe(); try verify(0.875, 1)
        try inputJog(bend, "end", 0, "released")
        tick(256); now = try observe(); try verify(1, 1)
        var bad = rim; bad["contact"] = 2; bad["assignmentSequence"] = 1
        bad["generation"] = 999
        need(error(dispatch("djDeckJog", bad.merging(["action": "begin", "value": 0.0]) { _, v in v })) != nil,
          "stale source rejected")
        let top = pointer("B", 2, top: true, playing: true, traversal: at)
        let receipt = try inputJog(top, "begin")
        let begin = locked { jogCalls.last! }
        need(begin.command.operation == SQ_TRANSPORT_TOP_BEGIN && begin.sequence == UInt64(number(receipt, "acceptedTraversal")), "exact top begin")
        need(holdSigned(128, 3) == 0, "hold Begin callback before ACK")
        try inputJog(top, "turn", -1, "pending")
        need(locked { jogCalls.last!.sequence == begin.sequence }, "no Move ahead of Begin ACK")
        finishSigned()
        try inputJog(top, "turn", -1)
        tick(128); now = try observe(); try verify(1, -1)
        try inputJog(top, "turn", 1)
        tick(128); now = try observe(); try verify(1, 1)
        try inputJog(top, "end", 0, "released")
        tick(256); now = try observe(); try verify(1, 1)
        let successor = Int64(now.slots.1.transport.traversal_revision)
        need(successor == Int64(begin.sequence) && now.slots.1.transport.top_gesture == 0, "settled exact B traversal")
        let next = pointer("B", 3, top: true, playing: true, traversal: successor)
        try inputJog(next, "begin"); tick(128)
        try inputJog(top, "end", 0, "refused")
        try inputJog(top, "turn", -2, "refused")
        try inputJog(next, "turn", -1)
        tick(128); now = try observe(); try verify(1, -1)
        flx4.setForeground(false)
        tick(256); now = try observe(); try verify(1, 1)
        need(now.slots.1.transport.top_gesture == 0, "focus loss released")
        flx4.setForeground(true)
        var lost = rim; lost["contact"] = 3
        try inputJog(lost, "begin"); try inputJog(lost, "turn", 0.125)
        tick(256); now = try observe(); try verify(1.125, 1)
        locked { midiTime += 90_000_000 }; flx4.service()
        tick(256); now = try observe(); try verify(1, 1)
        need(now.slots.0.transport.rim_gesture == 0, "watchdog returned rim")
        let idleReturn = locked { primaryRim.last! }
        try wait("idle Return reached passive A") { number(try primary(), "structuralSequence") == idleReturn.sequence }
        let down = try primary()
        need(down["jogSettled"] as? Bool == false && down["settledJogContact"] == nil, "idle is not Up")
        try inputJog(bend, "end", 0, "refused")
        locked { midiTime += 6_000_000 } // 100 ms since motion, including the stale Up.
        try inputJog(lost, "turn", -0.125)
        need(locked { primaryRim.last!.command.gesture > idleReturn.command.gesture }, "new bend on same pointer")
        tick(256); now = try observe(); try verify(0.875, 1)
        try inputJog(lost, "end", 0, "released")
        tick(256); now = try observe(); try verify(1, 1)
        try inputJog(lost, "turn", 0.125, "refused")
        let aTop = pointer("A", 4, top: true, playing: true, traversal: Int64(now.slots.0.transport.traversal_revision))
        let aReceipt = try inputJog(aTop, "begin")
        tick(128); flx4.service()
        try inputJog(aTop, "turn", -1)
        tick(128); now = try observe(); try verify(-1, 1)
        need(now.slots.0.transport.traversal_revision == UInt64(number(aReceipt, "acceptedTraversal")), "A owns its exact Begin")
        locked { midiTime += 760_000_000 }; flx4.service()
        tick(256); now = try observe(); try verify(1, 1)
        need(now.slots.0.transport.top_gesture == 0, "stalled top cancelled")
        try waitForRelease(4, at: now.slots.0.transport.completed_structural_sequence)
        let lostUp = pointer("A", 5, top: false, playing: true, traversal: Int64(now.slots.0.transport.traversal_revision))
        try inputJog(lostUp, "begin"); try inputJog(lostUp, "turn", 0.125)
        need(holdSigned(128, 3) == 0, "hold Step when idle fires")
        locked { midiTime += 100_000_000 }; flx4.service()
        let owed = locked { primaryRim.last! }
        finishSigned()
        need(owed.command.operation == SQ_TRANSPORT_RIM_RETURN && owed.result == SQ_TRANSPORT_BUSY, "idle Return busy")
        try inputJog(lostUp, "turn", -0.125, "pending")
        flx4.service()
        try inputJog(lostUp, "turn", -0.125, "pending")
        tick(256); now = try observe(); try verify(1, 1)
        let idleAck = now.slots.0.transport.completed_structural_sequence
        try wait("no End, cursor past Return") { number(try primary(), "structuralSequence") == idleAck }
        need(try primary()["settledJogContact"] == nil, "lost End stays fenced after idle Return")
        locked { midiTime += 760_000_000 }; flx4.service()
        try waitForRelease(5, at: idleAck)
        try inputJog(lostUp, "turn", -0.125, "refused")
        print("A idle BUSY, unconsumed, lost Up, watchdog recovered at \(idleAck)")
        let bTraversal = Int64(now.slots.1.transport.traversal_revision)
        let bRim = pointer("B", 4, top: false, playing: true, traversal: bTraversal)
        try inputJog(bRim, "begin"); try inputJog(bRim, "turn", -0.125)
        tick(256); flx4.service(); now = try observe(); try verify(1, 0.875)
        locked { midiTime += 100_000_000 }; flx4.service()
        tick(256); now = try observe(); try verify(1, 1)
        need(try dispatch("deckBObserve", bWire).get()["inGesture"] as? Bool == true, "idle B is still held")
        try inputJog(bRim, "turn", 0.125)
        tick(256); now = try observe(); try verify(1, 1.125)
        _ = try dispatch("flx4RouteAuthority", ["active": false]).get()
        tick(256); now = try observe(); try verify(1, 1)
        _ = try dispatch("flx4RouteAuthority", ["active": true]).get()
        try inputJog(bRim, "turn", 0.125, "refused")
        let pause = try dispatch("deckBPause", key(bTraversal)).get()
        need(status(pause) == "submitted", "B Pause after settled jog")
        tick(256); now = try observe()
        let pausedTop = pointer("B", 5, top: true, playing: false, traversal: bTraversal)
        try inputJog(pausedTop, "begin"); tick(128); flx4.service()
        try inputJog(pausedTop, "turn", -1)
        tick(128); now = try observe(); try verify(1, -1)
        try inputJog(pausedTop, "cancel", 0, "released")
        tick(256); now = try observe()
        let still = now.slots.1.transport.source_frame
        tick(128); let settled = try observe()
        need(settled.slots.1.transport.source_frame == still && settled.slots.1.transport.playing == 0 &&
          settled.slots.1.transport.top_gesture == 0, "paused scratch stays paused")
        for i in 0..<128 { for ch in 0..<2 {
          need(sample(UInt32(2*i+ch)) == apcm.sample(now.slots.0.transport.source_frame + Double(i), ch), "silent B after release")
        } }
        let idle = pointer("B", 6, top: false, playing: false,
                           traversal: Int64(settled.slots.1.transport.traversal_revision))
        try inputJog(idle, "begin")
        try inputJog(idle, "contact")
        locked { midiTime += 500_000_000 }
        try inputJog(paused, "contact", 0, "refused")
        try inputJog(paused, "end", 0, "refused")
        locked { midiTime += 242_000_000 }; flx4.service()
        try inputJog(idle, "contact", 0, "refused")
        try inputJog(idle, "turn", 1, "refused")
        print("paused B: 250 ms contact, no early seek, reversal to 960, stale input refused, 750 ms expiry")
        // Deck B crosses the real worker's early-read threshold twice.
        // First turn back into page zero, then release behind the window ACK.
        let resumed = try dispatch("deckBPlay", key(Int64(settled.slots.1.transport.traversal_revision))).get()
        need(status(resumed) == "submitted", "resume from exact paused scratch traversal")
        tick(256); now = try observe()
        let fast = pointer("B", 7, top: true, playing: true, traversal: Int64(now.slots.1.transport.traversal_revision))
        let fastTraversal = UInt64(number(try inputJog(fast, "begin"), "acceptedTraversal"))
        tick(128); now = try observe()
        let gesture = now.slots.1.transport.top_gesture, peer = now.slots.0.transport
        let page = Double(SQ_TRANSPORT_FILE_PAGE_FRAMES)
        let replies = finishedRefills()
        var b = now.slots.1.transport.source_frame, speed = 0.0, checked = 0
        need(gesture != 0 && b < page && now.slots.1.file.window_end_frame == UInt64(4 * page), "initial B bank")
        func checkBlock(_ target: Double) throws {
          let step = (target - speed) / 128
          for i in 0..<128 {
            speed += step
            for ch in 0..<2 {
              let a = apcm.sample(peer.source_frame + Double(checked), ch)
              let expected = a + bpcm.sample(b, ch) * Float(min(1, abs(speed)))
              need(sample(UInt32(i*2+ch)) == expected, "exact fast pointer stereo plus advancing peer at \(checked)")
            }
            b += speed; checked += 1
          }
          now = try observe()
          let s = now.slots
          need(s.0.transport.source_frame == peer.source_frame + Double(checked) &&
               s.0.transport.traversal_revision == peer.traversal_revision && s.0.file.missing_pcm_frames == 0 &&
               s.1.transport.source_frame == b && s.1.transport.rate == target && s.1.file.missing_pcm_frames == 0 &&
               s.1.file.assignment_sequence == UInt64(assignment) && s.1.transport.traversal_revision == fastTraversal,
               "same pair and traversal through every scratch block")
        }
        func turn(_ target: Double) throws {
          try inputJog(fast, "turn", target)
          let move = locked { jogCalls.last! }
          tick(128); try checkBlock(target)
          need(move.command.gesture == gesture && move.command.operation == SQ_TRANSPORT_TOP_MOVE &&
               now.slots.1.transport.last_move_sequence == move.sequence, "first block applied exact pointer Move")
        }
        for pass in 1...2 {
          holdRead(2, bID.source, bID.generation)
          while b < 28_000 { try turn(8) }
          wait("B worker entered before ordinary slide") { enteredRead() == 2 }
          let start = b
          if pass == 2 { while b < 2 * page { try turn(8) } }
          need(enteredRead() == 2 && finishedRefills() == replies + UInt64(pass-1), "B refill still held")
          holdRead(0, 0, 0)
          wait("B worker replied") { finishedRefills() == replies + UInt64(pass) }
          now = try observe()
          let t = now.slots.1.transport
          need(now.slots.1.file.window_first_frame == 0 && t.top_gesture == gesture, "old window until post-block ACK")
          if pass == 1 {
            need(t.accepted_structural_sequence == fastTraversal, "early reply does not take shared FIFO")
            while b >= page { try turn(-8) }
          }
          print("B pointer early read by \(start), pass=\(pass) cursor=\(b) frontier=\(t.accepted_structural_sequence)")
        }
        let slide = now.slots.1.transport.accepted_structural_sequence
        need(slide > fastTraversal && holdSigned(128, 3) == 0, "hold slide after snapshot before ACK")
        var unadmitted = lostUp; unadmitted["contact"] = 6
        try inputJog(unadmitted, "begin", 0, "pending")
        try inputJog(unadmitted, "cancel", 0, "refused")
        let preSlide = try observe().slots.0.transport
        try wait("passive A reached the held refill block") {
          number(try primary(), "renderedFrames") == preSlide.rendered_frames
        }
        let heldRefill = try primary()
        need(preSlide.completed_structural_sequence < slide && heldRefill["jogSettled"] as? Bool == false &&
             heldRefill["settledJogContact"] == nil, "no release receipt from an in-flight refill")
        try inputJog(fast, "turn", -8, "pending")
        try inputJog(fast, "end", 0, "released")
        let busy = locked { jogCalls.last! }
        need(busy.command.operation == SQ_TRANSPORT_TOP_END && busy.command.gesture == gesture &&
             busy.result == SQ_TRANSPORT_BUSY && busy.sequence == 0, "release owes exact terminal behind refill")
        finishSigned(); try checkBlock(8)
        need(now.slots.1.file.window_first_frame == UInt64(page) && now.slots.1.transport.completed_structural_sequence == slide,
             "slide acknowledged on return, B window advanced")
        try waitForRelease(6, at: slide)
        try inputJog(unadmitted, "begin", 0, "refused")
        print("A pending Begin cancelled behind refill=\(slide); no late retry")
        flx4.service()
        let end = locked { jogCalls.last! }
        need(end.command.operation == SQ_TRANSPORT_TOP_END && end.command.gesture == gesture && end.sequence > slide &&
             end.result == SQ_TRANSPORT_OK, "service retries the owed End without a binding")
        need(holdSigned(128, 3) == 0, "hold terminal snapshot before ACK")
        let waiting = try dispatch("deckBObserve", bWire).get()
        let early = locked { pair!.slots.1.transport }
        // Begin never reached Runner. Only Cancel made it across the channel.
        var missing = unadmitted; missing["contact"] = 7
        for field in ["outputEpoch", "sourceId", "generation", "assignmentSequence"] {
          var stale = missing; stale["contact"] = 99; stale[field] = number(stale, field) + 1
          try inputJog(stale, "cancel", 0, "refused")
        }
        let count = locked { jogCalls.count }
        try inputJog(missing, "cancel", 0, "refused")
        let heldA = try observe().slots.0.transport
        try wait("A sees the terminal snapshot before ACK") {
          number(try primary(), "renderedFrames") == heldA.rendered_frames
        }
        let beforeAck = try primary()
        need(beforeAck["jogSettled"] as? Bool == false && beforeAck["settledJogContact"] == nil,
             "unseen Cancel cannot sign a pre-ACK sample")
        finishSigned()
        need(early.top_gesture == 0 && early.completed_structural_sequence == slide && early.accepted_structural_sequence == end.sequence,
             "cleared top is visible ahead of End receipt")
        need(status(waiting) == "pending" || waiting["inGesture"] as? Bool == true, "passive B cannot retire before End ACK")
        try checkBlock(1)
        let released = try dispatch("deckBObserve", bWire).get()
        need(status(released) == "cursor" && released["inGesture"] as? Bool == false &&
             number(released, "structuralSequence") == Int64(end.sequence), "passive B settles on exact End ACK")
        try waitForRelease(7, at: end.sequence)
        try inputJog(missing, "begin", 0, "refused")
        need(locked { jogCalls.count == count }, "unseen Cancel and delayed Begin made no native writes")
        print("A unseen Begin settled only after terminal ACK=\(end.sequence); stale keys and delayed Begin refused")
        try inputJog(fast, "turn", -8, "refused")
        try inputJog(fast, "end", 0, "refused")
        need(now.slots.1.transport.completed_structural_sequence == end.sequence && now.slots.1.transport.top_gesture == 0 &&
             now.slots.1.transport.playing != 0, "B restored after terminal ACK")
        try verify(1, 1)
        print("B pointer refill=\(slide) End=\(end.sequence) stereo frames=\(checked) missing=0/0")
        let face = pointer("B", 8, top: true, playing: true, traversal: Int64(fastTraversal))
        func faultBegin(_ key: Wire, _ read: FaceRead, _ expected: String) throws {
          locked { nextFaceRead = read }
          try inputJog(key, "begin", 0, expected)
          need(locked { nextFaceRead == nil && jogCalls.count == count }, "no Begin admitted on second read")
        }
        try faultBegin(face, .notReady, "pending")
        try inputJog(face, "cancel", 0, "refused")
        try inputJog(face, "begin", 0, "refused")
        var failed = face; failed["contact"] = 9
        try faultBegin(failed, .failed, "refused")
        try inputJog(failed, "begin", 0, "refused")
        var retired = face; retired["contact"] = 10
        try faultBegin(retired, .notReady, "pending")
        _ = try dispatch("flx4RouteAuthority", ["active": false]).get()
        _ = try dispatch("flx4RouteAuthority", ["active": true]).get()
        try inputJog(retired, "begin", 0, "refused")
        var retry = face; retry["contact"] = 11
        try faultBegin(retry, .notReady, "pending")
        var wrong = retry; wrong["top"] = false
        try inputJog(wrong, "cancel", 0, "refused")
        try inputJog(wrong, "begin", 0, "refused")
        let admission = try inputJog(retry, "begin")
        let resumedBegin = locked { jogCalls.last! }
        need(locked { jogCalls.count == count + 1 } && resumedBegin.slot == bSlot &&
             resumedBegin.command.operation == SQ_TRANSPORT_TOP_BEGIN && resumedBegin.result == SQ_TRANSPORT_OK &&
             resumedBegin.sequence == UInt64(number(admission, "acceptedTraversal")), "one exact B Begin after BUSY")
        tick(128)
        let grabbed = try observe().slots.1.transport
        need(grabbed.top_gesture == resumedBegin.command.gesture && grabbed.completed_structural_sequence == resumedBegin.sequence,
             "retried Begin reached callback ACK")
        try inputJog(retry, "cancel", 0, "released")
        tick(256); now = try observe(); try verify(1, 1)
        need(now.slots.1.transport.top_gesture == 0, "retry released on B")
        print("B Begin BUSY cancel fenced, failure refused, exact retry ACK=\(resumedBegin.sequence)")

        let endpoints = FLX4Endpoints()
        let midi = FLX4MIDIInput(control: flx4, ops: endpoints, clock: { locked { midiTime } })
        midi.start(foreground: true)
        defer { midi.stop() }
        flx4.service()
        for id in [8, 9] {
          let before = locked { primaryRim.count }
          sendPacket([[0xb0, 0x21, 0x44]], at: nil, to: endpoints.read!)
          flx4.service()
          let step = locked { primaryRim.last! }
          need(locked { primaryRim.count == before + 1 } && step.command.operation == SQ_TRANSPORT_RIM_STEP &&
               step.result == SQ_TRANSPORT_OK, "physical A rim admitted")
          need(holdSigned(128, 3) == 0, "freeze physical Step before ACK")
          var dropped = missing; dropped["contact"] = id
          if id == 8 { try inputJog(dropped, "cancel", 0, "refused") }
          locked { midiTime += 81_000_000 }; flx4.service()
          let owed = locked { primaryRim.last! }
          need(owed.command.operation == SQ_TRANSPORT_RIM_RETURN && owed.command.gesture == step.command.gesture &&
               owed.result == SQ_TRANSPORT_BUSY, "physical A Return blocked by Step")
          if id == 9 { try inputJog(dropped, "cancel", 0, "refused") }
          try inputJog(missing, "cancel", 0, "refused")
          try inputJog(foreign, "cancel", 0, "refused")
          need(locked { primaryRim.count == before + 2 }, "no desktop terminal submitted for physical A")
          finishSigned(); flx4.service()
          let returned = locked { primaryRim.last! }
          need(returned.command.operation == SQ_TRANSPORT_RIM_RETURN && returned.command.gesture == step.command.gesture &&
               returned.result == SQ_TRANSPORT_OK && returned.sequence > step.sequence, "physical Return retained")
          need(holdSigned(128, 3) == 0, "hold physical Return after snapshot")
          let early = try observe().slots.0.transport
          need(early.rim_gesture == 0 && early.completed_structural_sequence == step.sequence &&
               early.accepted_structural_sequence == returned.sequence, "idle snapshot precedes physical ACK")
          try wait("passive physical Return snapshot") { number(try primary(), "renderedFrames") == early.rendered_frames }
          if id == 9 {
            var queued = dropped; queued["contact"] = 99
            try inputJog(queued, "begin", 0, "refused")
            try inputJog(queued, "cancel", 0, "refused")
          }
          let preAck = try primary()
          need(preAck["jogSettled"] as? Bool == false && preAck["settledJogContact"] == nil, "no early Cancel receipt")
          finishSigned()
          try wait("physical A Return ACK") { number(try primary(), "structuralSequence") == returned.sequence }
          let settled = try primary()
          need(settled["settledJogContact"] as? Int64 == Int64(id),
               "expected dropped A contact \(id) after physical Return, got \(String(describing: settled["settledJogContact"]))")
          try waitForRelease(Int64(id), at: returned.sequence)
          try inputJog(dropped, "begin", 0, "refused")
          need(locked { primaryRim.count == before + 3 }, "no replay writes")
          print("A dropped Begin contact=\(id) physical Step=\(step.sequence) BUSY Return ACK=\(returned.sequence)")
        }
        var fresh = missing; fresh["contact"] = 10
        try inputJog(fresh, "begin"); try inputJog(fresh, "turn", 0.125)
        tick(256); now = try observe(); try verify(1.125, 1)
        try inputJog(fresh, "end", 0, "released")
        tick(256); now = try observe(); try verify(1, 1)
        try waitForRelease(10, at: now.slots.0.transport.completed_structural_sequence)
        try finish()
        print("PASS desktop jog cold/playing, scratch ACK, stale, route, focus, paused and lost release")
        return
      }
      if jog {
        let endpoints = FLX4Endpoints()
        let midi = FLX4MIDIInput(control: flx4, ops: endpoints, clock: { locked { midiTime } })
        midi.start(foreground: true)
        defer { midi.stop() }
        _ = try dispatch("flx4RouteAuthority", ["active": true]).get()
        need(endpoints.read != nil, "fake topology delivered actual port closure")
        let play = try dispatch("deckBPlay", key(assignment)).get()
        need(status(play) == "submitted", "keyed B Play")
        tick(128)
        _ = try observe()
        flx4.service()
        let apcm = try ManualPickPCM(aURL), bpcm = try ManualPickPCM(bURL)
        var ordinal = 0
        var outputFrames = 0
        func packet(_ messages: [UInt8]) -> UInt64 {
          let stamp = locked { midiTime }
          let first = MIDIPacketListInit(list)
          let appended: UnsafeMutablePointer<MIDIPacket>? = messages.withUnsafeBufferPointer {
            MIDIPacketListAdd(list, 512, first, stamp, $0.count, $0.baseAddress!)
          }
          need(appended != nil && list.pointee.numPackets == 1, "vendor bytes in real MIDI packet memory")
          endpoints.read(UnsafePointer(list), nil)
          print("PACKET after=\(ordinal) tick=\(stamp) bytes=\(messages)")
          return stamp
        }
        let setTime = { (ns: UInt64) in locked { midiTime += ns } }
        setTime(1_000_000)
        func draw(_ frames: UInt32, _ note: String = "") throws -> sq_transport_snapshot_v2 {
          tick(frames)
          ordinal += 1
          outputFrames += Int(frames)
          let s = try observe()
          if !note.isEmpty { print("PCM callback=\(ordinal) frame=\(outputFrames) \(note) B=\(s.slots.1.transport.source_frame) move=\(s.slots.1.transport.last_move_sequence) rate=\(s.slots.1.transport.rate)") }
          return s
        }
        for _ in 0..<10 { _ = try draw(240) }
        let start = try observe()
        if wakeJog {
          // No periodic timer or explicit service during the tap series.
          // Positive native admission, not elapsed wall time, gates each
          // actual callback. There is no claim that macOS schedules this fast.
          var got = 0
          for (index, width) in [2600, 3300, 5200, 2800, 6100, 4000, 4600, 2700].enumerated() {
            let slot = UInt32(index % 2)
            let status = UInt8(0x90) + UInt8(slot)
            let before = try observe().slots
            let previous = slot == 0 ? before.0.transport : before.1.transport
            let carrier = ordinal
            setTime(1_000_000)
            let count = locked { jogCalls.count }
            _ = packet([status, 0x36, 0x7f])
            wait("packet arrival must dispatch a fresh tap without a periodic tick") { locked { jogCalls.count == count + 1 } }
            let begin = locked { jogCalls.last! }
            need(begin.slot == slot && begin.result == SQ_TRANSPORT_OK && begin.command.operation == SQ_TRANSPORT_TOP_BEGIN,
                 "fast contact admitted only on its deck")
            let pressed = try draw(128).slots
            let grabbed = slot == 0 ? pressed.0.transport : pressed.1.transport
            let peer = slot == 0 ? pressed.1.transport : pressed.0.transport
            let priorPeer = slot == 0 ? before.1.transport : before.0.transport
            need(grabbed.top_gesture != 0 && grabbed.rate == 0 && grabbed.source_frame == previous.source_frame + 63.5 &&
                 grabbed.completed_structural_sequence == begin.sequence &&
                 peer.source_frame == priorPeer.source_frame + 128 && peer.traversal_revision == priorPeer.traversal_revision,
                 "tap holds on first eligible callback while original peer advances")
            setTime(UInt64(width) * 1000)
            _ = packet([status, 0x36, 0])
            wait("release must dispatch without a periodic tick") { locked { jogCalls.count == count + 2 } }
            let end = locked { jogCalls.last! }
            let released = try draw(128).slots
            let after = slot == 0 ? released.0.transport : released.1.transport
            need(end.slot == slot && end.result == SQ_TRANSPORT_OK && end.command.operation == SQ_TRANSPORT_TOP_END &&
                 end.command.gesture == begin.command.gesture && after.top_gesture == 0 && after.playing == 1 &&
                 after.completed_structural_sequence == end.sequence && ordinal == carrier + 2,
                 "tap release restores owning slot by the next callback")
            got += 1
          }
          try finish()
          print("PASS \(mode) contacts=\(got) misses=0 beginCallbacks=1 endCallbacks=1")
          return
        }
        let bs = start.slots.1.transport
        func collision(_ action: String, _ id: Int, _ wanted: String, faceAt: UInt64? = nil) throws {
          let fields: Wire = ["slot": "B", "outputEpoch": epoch, "assignmentSequence": assignment,
            "contact": id, "top": faceAt != nil, "playing": true, "action": action, "value": 0.0,
            "traversalRevision": Int64(faceAt ?? bs.traversal_revision)]
          let outcome = try dispatch("djDeckJog", bWire.merging(fields) { _, v in v }).get()
          need(status(outcome) == wanted, "hardware arbitration \(action) expected \(wanted), got \(outcome)")
        }
        if mode == "keyed-jog-collision" { try collision("begin", 1, "accepted") }
        // Two first detents share the measured tick. The co-reported rim CC
        // must not become either a bend or a second scratch action.
        let touchStamp = packet([0x91, 0x36, 0x7f, 0xb1, 0x22, 0x41, 0xb1, 0x22, 0x41, 0xb1, 0x21, 0x4f])
        flx4.service()
        let acceptedBegin = locked { jogCalls.last! }
        need(acceptedBegin.command.operation == SQ_TRANSPORT_TOP_BEGIN && acceptedBegin.result == SQ_TRANSPORT_OK, "one real B Begin is admitted")
        if mode == "keyed-jog-collision" {
          try collision("end", 1, "refused")
          tick(128)
          try collision("begin", 2, "refused")
          let current = try observe().slots.1.transport
          need(current.top_gesture == acceptedBegin.command.gesture, "desktop terminal cannot release hardware")
          _ = packet([0x91, 0x36, 0]); flx4.service()
          let base = try draw(128).slots.1.transport
          setTime(3_000_000)
          _ = packet([0xb1, 0x21, 0x44]); flx4.service()
          let bent = try draw(128).slots.1.transport
          need(bent.rim_gesture != 0 && bent.traversal_revision == base.traversal_revision, "physical B bend")
          let count = locked { jogCalls.count }
          try collision("begin", 3, "refused", faceAt: base.traversal_revision)
          need(locked { jogCalls.count == count }, "B preflight rejected before submit")
          setTime(81_000_000); flx4.service()
          let returned = locked { jogCalls.last! }
          let idle = try draw(128).slots.1.transport
          need(returned.command.operation == SQ_TRANSPORT_RIM_RETURN && returned.command.gesture == bent.rim_gesture &&
               idle.completed_structural_sequence == returned.sequence && idle.rim_gesture == 0 &&
               idle.traversal_revision == base.traversal_revision, "B physical Return ACK without traversal change")
          try collision("begin", 3, "refused", faceAt: base.traversal_revision)
          need(locked { jogCalls.count == count + 1 }, "no submit from refused replay")
          try collision("begin", 4, "accepted", faceAt: base.traversal_revision)
          let fresh = locked { jogCalls.last! }
          let grabbed = try draw(128).slots.1.transport
          need(fresh.command.operation == SQ_TRANSPORT_TOP_BEGIN && grabbed.top_gesture == fresh.command.gesture &&
               grabbed.completed_structural_sequence == fresh.sequence, "fresh B Begin ACK on same assignment")
          try collision("cancel", 4, "released", faceAt: base.traversal_revision); _ = try draw(128)
          print("B refused replay fenced across Return ACK=\(returned.sequence), fresh Begin ACK=\(fresh.sequence)")
          try finish()
          print("PASS keyed-jog-collision")
          return
        }
        let jogFrameKey = bWire.merging(["slot": "B", "outputEpoch": epoch, "assignmentSequence": assignment]) { x, _ in x }
        if jogFrame {
          let frame = try dispatch("djDeckFrame", jogFrameKey).get()
          need(frame["scratchTraversal"] == nil, "no scratch retirement on admission")
          let predecessor = locked { pair!.slots.1.transport }
          print("DESKTOP B pre-ACK: status=\(status(frame)) traversal=\(predecessor.traversal_revision) completed=\(predecessor.completed_structural_sequence) Begin=\(acceptedBegin.sequence)")
          need(predecessor.traversal_revision == bs.traversal_revision && predecessor.completed_structural_sequence < acceptedBegin.sequence,
            "desktop poll really sees the predecessor after B Begin admission")
        }
        need(holdSigned(128, 3) == 0, "real Begin callback held before structural completion")
        flx4.service()
        let pending = try dispatch("deckBObserve", bWire).get()
        let held = locked { pair!.slots.1.transport }
        need(status(pending) == "pending", "ordinary should not publish ahead of Begin ACK")
        if jogFrame {
          let frame = try dispatch("djDeckFrame", jogFrameKey).get()
          need(status(frame) == "pending" && frame["scratchTraversal"] == nil, "no scratch retirement before callback completion")
        }
        need(held.completed_structural_sequence < acceptedBegin.sequence && held.top_gesture != 0 &&
             held.last_move_sequence == acceptedBegin.sequence, "Move may not overtake held Begin ACK")
        finishSigned(); ordinal += 1; outputFrames += 128
        flx4.service()
        let first = locked { jogCalls.last! }
        need(first.command.operation == SQ_TRANSPORT_TOP_MOVE && first.command.event_time_ns == touchStamp &&
             first.result == SQ_TRANSPORT_OK, "same-tick Move retries without more packets and retains raw time")
        let moving = try draw(240, "first Move")
        if jogFrame {
          let frame = try dispatch("djDeckFrame", jogFrameKey).get()
          need(frame["jogMotion"] as? String == "scratch" && frame["scratchTraversal"] as? Int64 == Int64(acceptedBegin.sequence),
               "scratch feedback identifies its acknowledged traversal")
        }
        need(moving.slots.1.transport.last_move_sequence == first.sequence &&
             moving.slots.1.transport.completed_structural_sequence == acceptedBegin.sequence &&
             moving.slots.1.file.assignment_sequence == UInt64(assignment), "first eligible callback applies Move without replacing assignment")
        let aFrame = start.slots.0.transport.source_frame + 128
        var cursor = bs.source_frame + 63.5
        for i in 0..<240 {
          let speed = first.command.value * Double(min(i + 1, 128)) / 128
          for ch in 0..<2 {
            let expected = apcm.sample(aFrame + Double(i), ch) + bpcm.sample(cursor, ch) * Float(min(1, speed))
            need(abs(sample(UInt32(i * 2 + ch)) - expected) < 0.000002, "scratch PCM follows independent fractional WAV taps and untouched A")
          }
          cursor += speed
        }
        need(abs(moving.slots.1.transport.source_frame - cursor) < 1e-8, "passive cursor ends at the sampled trajectory")
        print("FIRST packet=10 beginComplete=11 affected=12 burstRate=\(first.command.value) sourceDelta=\(cursor - bs.source_frame - 63.5)")

        // Slow reverse acceleration and long gaps can expose watchdog silence
        // even though there are no file tap misses. Count the actual holes.
        setTime(8_000_000)
        var silent = 0
        var maxDelta: Double = 0
        var previous: Float?
        var reverseFrames = 0
        var previousB = moving.slots.1.transport.source_frame
        let gaps = audit == "cadence-60" ? [5, 7, 9, 10, 11, 12, 12] : [5, 7, 9, 10, 11, 6]
        var gapsEvidence = [String]()
        for (index, blocks) in gaps.enumerated() {
          let silentBefore = silent
          for block in 0..<blocks {
            let stamp = block == 0 ? packet([0xb1, 0x22, 0x3e]) : nil
            flx4.service()
            let before = try observe()
            let p = try draw(240, block == 0 ? "reverse" : "")
            if let stamp {
              let last = locked { jogCalls.last! }
              need(last.command.event_time_ns == stamp && last.command.value < 0 &&
                   p.slots.1.transport.last_move_sequence == last.sequence, "reverse renders on first eligible callback")
              let initial = before.slots.1.transport
              var reverseCursor = initial.source_frame
              for i in 0..<240 {
                let ramp = Double(min(i + 1, 128)) / 128
                let speed = initial.rate + (last.command.value - initial.rate) * ramp
                for ch in 0..<2 {
                  let expected = apcm.sample(before.slots.0.transport.source_frame + Double(i), ch) +
                    bpcm.sample(reverseCursor, ch) * Float(min(1, abs(speed)))
                  need(abs(sample(UInt32(2*i+ch)) - expected) < 0.000002,
                       "reverse rate ramp uses exact signed fractional taps, not a seek or a dry metadata update")
                }
                reverseCursor += speed
              }
              need(abs(reverseCursor - p.slots.1.transport.source_frame) < 1e-8, "reverse taps and passive cursor agree")
            }
            if blocks >= 9 {
              for i in 0..<240 {
                let a = apcm.sample(before.slots.0.transport.source_frame + Double(i), 0)
                let b = sample(UInt32(2 * i)) - a
                if b == 0 { silent += 1 }
                if let previous { maxDelta = max(maxDelta, abs(Double(b - previous))) }
                previous = b
                reverseFrames += 1
              }
            }
            need(p.slots.0.transport.source_frame == before.slots.0.transport.source_frame + 240 &&
                 p.slots.0.transport.traversal_revision == start.slots.0.transport.traversal_revision &&
                 p.slots.1.file.missing_pcm_frames == 0, "peer clock and source unchanged; no missing file taps")
            if blocks >= 7 { need(p.slots.1.transport.source_frame <= previousB, "negative top motion is not a forward seek") }
            previousB = p.slots.1.transport.source_frame
            setTime(5_000_000)
          }
          gapsEvidence.append("\(index):gap=\(blocks * 5)ms holes=\(silent - silentBefore) cursor=\(previousB)")
        }
        if audit == "cadence-60" {
          print("AUDIT cadence-60 \(gapsEvidence)")
          need(silent == 0 && previousB > 0, "bounded 60 ms measured reverse motion has no watchdog gaps or missing taps")
          // No owner service or input: the renderer's own sample-clock
          // watchdog must run out by 70 ms. Read the stationary PCM after it.
          let noInput = locked { jogCalls.count }
          for _ in 0..<3 { setTime(5_000_000); _ = try draw(240, "watchdog coast") }
          let idleStart = try observe()
          let idleEnd = try draw(240, "true idle stopped")
          need(idleStart.slots.1.transport.source_frame == idleEnd.slots.1.transport.source_frame &&
            idleEnd.slots.1.transport.rate == 0 && idleEnd.slots.1.transport.top_gesture != 0 &&
            idleEnd.slots.1.file.missing_pcm_frames == 0 && locked { jogCalls.count } == noInput,
            "actual idle stops at zero without host service, missing taps or a synthetic release")
          for i in 0..<240 { for ch in 0..<2 {
            need(sample(UInt32(2*i+ch)) == apcm.sample(idleStart.slots.0.transport.source_frame + Double(i), ch),
              "true idle is silent for B and preserves advancing A")
          } }
          _ = packet([0x91, 0x36, 0])
          flx4.service()
          let released = try draw(128, "release after idle").slots.1.transport
          need(released.top_gesture == 0 && released.playing == 1 && released.rate == 1 &&
            released.traversal_revision == idleEnd.slots.1.transport.traversal_revision,
            "release clears the exact top and restores pre-grab Play")
          try finish()
          print("PASS \(mode)")
          return
        }
        let beforeUp = try observe().slots.1.transport
        _ = packet([0x91, 0x36, 0])
        flx4.service()
        let ended = try draw(128, "release").slots.1.transport
        need(ended.top_gesture == 0 && ended.playing == 1 && ended.rate == 1 &&
             ended.traversal_revision == beforeUp.traversal_revision, "release restores prior Play without a seek")
        print("REVERSE compared=\(reverseFrames) holes=\(silent) maxAdjacentDelta=\(maxDelta) cursor=\(beforeUp.source_frame)")
        setTime(3_000_000)
        let rimStart = try observe()
        _ = packet([0xb1, 0x21, 0x44])
        flx4.service()
        let bent = try draw(64, "playing rim")
        let at = bent.slots.1.transport, from = rimStart.slots.1.transport
        need(at.rim_gesture != 0 && at.top_gesture == 0 && at.rate == 1.1 &&
             at.traversal_revision == from.traversal_revision && abs(at.source_frame - from.source_frame - 70.4) < 1e-8,
             "CC21 nudges positive playback without grabbing, seeking or changing traversal")
        for i in 0..<64 { for ch in 0..<2 {
          let expected = apcm.sample(rimStart.slots.0.transport.source_frame + Double(i), ch) +
            bpcm.sample(from.source_frame + Double(i) * 1.1, ch)
          need(abs(sample(UInt32(2 * i + ch)) - expected) < 0.000002, "playing rim pitch-coupled original taps")
        } }
        setTime(81_000_000)
        flx4.service()
        let returned = try draw(128, "rim return").slots.1.transport
        need(returned.rate == 1 && returned.rim_gesture == 0 && returned.traversal_revision == from.traversal_revision,
             "free rim returns to accepted base without scratch")
        let pause = try dispatch("deckBPause", key(Int64(returned.traversal_revision))).get()
        need(status(pause) == "submitted", "ordinary keyed B Pause")
        _ = try draw(32)
        flx4.service()
        setTime(3_000_000)
        let parked = try observe()
        if audit == "rim-burst" {
          let first = MIDIPacketListInit(list)
          let bytes: [UInt8] = [0xb1, 0x21, 0x41]
          let firstStamp = locked { midiTime }
          setTime(2_000_000)
          let lastStamp = locked { midiTime }
          let p: UnsafeMutablePointer<MIDIPacket>? = bytes.withUnsafeBufferPointer { MIDIPacketListAdd(list, 512, first, firstStamp, $0.count, $0.baseAddress!) }
          need(p != nil, "first detent fits")
          let q: UnsafeMutablePointer<MIDIPacket>? = bytes.withUnsafeBufferPointer { MIDIPacketListAdd(list, 512, p!, lastStamp, $0.count, $0.baseAddress!) }
          need(q != nil && list.pointee.numPackets == 2, "two separately timed detents in one delivery")
          endpoints.read(UnsafePointer(list), nil)
          flx4.service()
          let after = try draw(64)
          let delta = after.slots.1.transport.source_frame - parked.slots.1.transport.source_frame
          print("AUDIT rim-burst stamps=\(firstStamp),\(lastStamp) two +1 detents delta=\(delta) expected=1920")
          need(abs(delta - 1920) < 1e-8, "both separately timed +1 detents survive a single delivery")
          try finish()
          print("PASS \(mode)")
          return
        }
        _ = packet([0xb1, 0x21, 0x42])
        flx4.service()
        let moved = try draw(64, "paused rim")
        let oldCursor = parked.slots.1.transport, newCursor = moved.slots.1.transport
        let nav = newCursor.source_frame - oldCursor.source_frame
        print("PAUSED_RIM delta=\(nav) top=\(newCursor.top_gesture) rim=\(newCursor.rim_gesture)")
        need(newCursor.playing == 0 && newCursor.top_gesture == 0 && newCursor.rim_gesture == 0 &&
             moved.slots.0.transport.source_frame == parked.slots.0.transport.source_frame + 64,
             "paused rim navigation must not preview scratch or disturb peer playback")
        for i in 0..<64 { for ch in 0..<2 {
          need(sample(UInt32(2*i+ch)) == apcm.sample(parked.slots.0.transport.source_frame + Double(i), ch),
               "paused rim renders only the advancing peer")
        } }
        need(first.command.value >= 1, "bounded inbox must not discard same-tick detent counts")
        need(silent == 0, "moving bar must not fade to silence between measured slow reverse packets")
        need(abs(nav - 1920) < 1e-8, "paused CC21 must move by two coarse 20-ms detents without entering scratch")
        need(newCursor.traversal_revision > oldCursor.traversal_revision && moved.slots.1.file.assignment_sequence == UInt64(assignment),
             "paused rim publishes a new traversal on the exact original assignment")
        need(error(dispatch("deckBPlay", key(Int64(oldCursor.traversal_revision))))?.code == "stale_traversal",
             "paused navigation may not rebase the old Play key")
        setTime(1_000_000)
        _ = packet([0x91, 0x36, 0x7f])
        flx4.service()
        let pausedGrab = try draw(128, "paused top hold")
        need(pausedGrab.slots.1.transport.top_gesture != 0 && pausedGrab.slots.1.transport.rate == 0 &&
             pausedGrab.slots.1.transport.source_frame == newCursor.source_frame, "top on paused deck holds the navigated position")
        setTime(3_000_000)
        _ = packet([0xb1, 0x22, 0x3e, 0xb1, 0x21, 0x58])
        flx4.service()
        let audition = try draw(128, "paused reverse scratch")
        var auditionCursor = newCursor.source_frame
        for i in 0..<128 {
          let speed = -1.25 * Double(i + 1) / 128
          for ch in 0..<2 {
            let expected = apcm.sample(pausedGrab.slots.0.transport.source_frame + Double(i), ch) +
              bpcm.sample(auditionCursor, ch) * Float(min(1, abs(speed)))
            need(abs(sample(UInt32(2*i+ch)) - expected) < 0.000002, "paused top produces signed audible samples at the moving cursor")
          }
          auditionCursor += speed
        }
        need(audition.slots.1.transport.source_frame == auditionCursor, "paused scratch traversed its precise audible samples")
        setTime(4_000_000)
        if audit.hasPrefix("rim-after-up-") {
          let n = locked { jogCalls.count }
          _ = packet([0x91, 0x36, 0, 0xb1, 0x21, 0x41])
          flx4.service()
          let admitted = locked { jogCalls.last! }
          need(admitted.command.operation == SQ_TRANSPORT_TOP_END && admitted.result == SQ_TRANSPORT_OK, "exact original release admitted")
          if audit == "rim-after-up-held" {
            flx4.service() // Force one owner retry before native consumption of End.
            let before = try observe()
            need(before.slots.1.transport.top_gesture != 0 && before.slots.1.transport.completed_structural_sequence < admitted.sequence, "pre-consumption native snapshot still has old top")
          } else {
            need(holdSigned(128, 3) == 0, "hold End after new snapshot but before ACK")
            flx4.service() // Same retry while render shows release but ACK is still held.
            let before = try observe()
            need(before.slots.1.transport.top_gesture == 0 && before.slots.1.transport.completed_structural_sequence < admitted.sequence, "release snapshot precedes its exact ACK")
            finishSigned()
          }
          let ended = try draw(128)
          flx4.service()
          let after = try draw(64)
          let delta = after.slots.1.transport.source_frame - ended.slots.1.transport.source_frame
          let cmds = locked { Array(jogCalls.dropFirst(n)) }
          print("AUDIT \(audit) EndSeq=\(admitted.sequence) detentDelta=\(delta) commands=\(cmds.map { ($0.command.operation, $0.result, $0.sequence) })")
          need(abs(delta - 960) < 1e-8, "fresh post-Up detent survives exact End completion under either retry schedule")
          need(cmds.count == 2 && cmds[1].command.operation == SQ_TRANSPORT_SEEK_PAUSED && cmds[1].result == SQ_TRANSPORT_OK &&
            cmds[1].sequence > admitted.sequence, "one ordinary seek follows End, never an early or replayed submit")
          need(after.slots.1.transport.playing == 0 && after.slots.1.transport.top_gesture == 0 && after.slots.1.transport.rim_gesture == 0 && after.slots.0.transport.source_frame == ended.slots.0.transport.source_frame + 64, "paused addressed deck, uninterrupted peer")
          try finish()
          print("PASS \(mode)")
          return
        }
        _ = packet([0x91, 0x36, 0])
        flx4.service()
        let rearParked = try draw(128, "paused release").slots.1.transport
        need(rearParked.playing == 0 && rearParked.top_gesture == 0 && rearParked.rate == 1 &&
             rearParked.source_frame == auditionCursor, "paused top release restores Pause at cursor, not Play or rewind")
        let resumed = try dispatch("deckBPlay", key(Int64(rearParked.traversal_revision))).get()
        need(status(resumed) == "submitted", "fresh B Play key works after paused rim and top")
        _ = try draw(32)
        _ = try dispatch("pause", leased, pump: true).get()
        flx4.service()
        setTime(2_000_000)
        let beforeA = try observe()
        _ = packet([0xb0, 0x21, 0x3f])
        flx4.service()
        let afterA = try draw(64, "paused A rim")
        need(afterA.slots.0.transport.source_frame == beforeA.slots.0.transport.source_frame - 960 &&
             afterA.slots.0.transport.playing == 0 && afterA.slots.0.transport.top_gesture == 0 &&
             afterA.slots.0.transport.rim_gesture == 0 &&
             afterA.slots.1.transport.source_frame == beforeA.slots.1.transport.source_frame + 64 &&
             afterA.slots.1.transport.traversal_revision == beforeA.slots.1.transport.traversal_revision,
             "counterclockwise A rim seeks only paused A; B's original Play keeps advancing")
        for i in 0..<64 { for ch in 0..<2 {
          need(sample(UInt32(2*i+ch)) == bpcm.sample(beforeA.slots.1.transport.source_frame + Double(i), ch),
               "A's paused positioning leaves B's exact mix contribution untouched")
        } }
        try finish()
        print("PASS \(mode)")
        return
      }
      #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
      if desktopTempoRoute {
        let aKey = leased.merging(["slot": "A", "sourceId": 19, "generation": 5, "outputEpoch": epoch,
          "assignmentSequence": number(try activation.get(), "assignmentSequence")]) { _, right in right }
        let bKey = bWire.merging(["slot": "B", "outputEpoch": epoch, "assignmentSequence": assignment]) { _, right in right }
        func route(_ active: Bool) throws {
          _ = try dispatch("flx4RouteAuthority", ["active": active]).get()
        }
        func tempo(_ key: Wire, _ speed: Double) -> Wire {
          key.merging(["speed": speed]) { _, right in right }
        }
        func queueTempo(_ args: Wire) -> () -> Reply? {
          var reply: Reply?
          need(runner!.handle("djDeckTempo", args) {
            need(Thread.isMainThread && reply == nil, "single Main tempo reply")
            reply = $0
          }, "desktop tempo uses the actual dispatcher")
          return { reply }
        }
        flx4.setBinding(nil)
        try route(true) // Desktop authority does not require MIDI binding or foreground.
        let initial = try observe().slots.0.transport
        need(try status(dispatch("djDeckTempo", tempo(aKey, 1.12)).get()) == "submitted", "admit one desktop A write")
        let admitted = try observe().slots.0.transport
        let sequence = admitted.accepted_structural_sequence
        need(sequence > initial.accepted_structural_sequence && admitted.completed_structural_sequence < sequence,
             "A write owes its callback receipt")
        let unconfirmed = try dispatch("djDeckFrame", aKey).get()
        need(unconfirmed["tempoSequence"] == nil && unconfirmed["baseRate"] as? Double == 1,
             "no Match grant for an unacknowledged base")
        let bWrites = locked { controls.count }
        need(try status(dispatch("djDeckTempo", tempo(bKey, 0.9)).get()) == "pending" && locked { controls.count } == bWrites,
             "real busy frontier does not admit B")
        need(holdSigned(8, 3) == 0, "hold the real render after publishing its snapshot but before its ACK")

        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        runner!.enqueueNoHALStagingWork {
          entered.signal()
          need(release.wait(timeout: .now() + 3) == .success, "release held staging work")
        }
        need(entered.wait(timeout: .now() + 3) == .success, "hold staging before enqueuing B retry")
        let stale = queueTempo(tempo(bKey, 0.9))
        try route(false)
        let closed = queueTempo(tempo(aKey, 0.95))
        try route(true)
        need(stale() == nil, "close and reopen ACKs overtake the staged B retry")
        finishSigned()
        release.signal()
        wait("settle both queued desktop tempo replies") { stale() != nil && closed() != nil }
        let settled = try observe().slots.0.transport
        let aRead = try dispatch("djDeckFrame", aKey).get(), bRead = try dispatch("djDeckFrame", bKey).get()
        let afterWrites = locked { controls.count }
        print("desktop route: busy=pending accepted=\(sequence) beforeACK=\(admitted.completed_structural_sequence) afterACK=\(settled.completed_structural_sequence) frontier=\(settled.accepted_structural_sequence) stale=\(show(stale()!)) closed=\(show(closed()!)) B native calls=\(afterWrites - bWrites) A base=\(aRead["baseRate"]!) B base=\(bRead["baseRate"]!)")
        need(error(stale()!)?.code == "stale_route" && error(closed()!)?.code == "stale_route" && afterWrites == bWrites,
             "a B retry queued across cutoff and an A request made while closed must never be restamped")
        need(settled.completed_structural_sequence == sequence && settled.accepted_structural_sequence == sequence &&
             aRead["baseRate"] as? Double == 1.12 && bRead["baseRate"] as? Double == 1,
             "only the admitted A receipt settled across cutoff, with unchanged B base")

        need(number(aRead, "tempoSequence") == Int64(sequence) && number(bRead, "tempoSequence") == 0,
             "A's ACK does not change the initial B sequence")
        var fresh = tempo(bKey, 0.86)
        for invalid: Any in [true, 0.0, -1, NSNull()] {
          fresh["expectedTempoSequence"] = invalid
          need(error(dispatch("djDeckTempo", fresh))?.code == "invalid_arguments", "reject malformed Match guard")
        }
        fresh["expectedTempoSequence"] = bRead["tempoSequence"]
        need(try status(dispatch("djDeckTempo", fresh).get()) == "submitted", "fresh B intent on reopened route")
        tick(128)
        let bSettled = try dispatch("djDeckFrame", bKey).get(), aAfter = try dispatch("djDeckFrame", aKey).get()
        let final = try observe()
        need(bSettled["baseRate"] as? Double == 0.86 && aAfter["baseRate"] as? Double == 1.12 &&
             final.slots.1.transport.completed_structural_sequence > sequence &&
             final.slots.0.transport.traversal_revision == initial.traversal_revision &&
             final.slots.0.transport.source_frame > settled.source_frame,
             "fresh B receipt, unchanged A traversal and advancing A cursor")

        // Same assignment, no Dart sample between a busy Match and its retry.
        let endpoints = FLX4Endpoints()
        let midi = FLX4MIDIInput(control: flx4, ops: endpoints, clock: { locked { midiTime } })
        midi.start(foreground: true)
        defer { midi.stop() }
        flx4.service()
        var match = tempo(bKey, 0.92)
        match["expectedTempoSequence"] = number(bSettled, "tempoSequence")
        need(try status(dispatch("djDeckTempo", tempo(aKey, 1)).get()) == "submitted", "occupy FIFO with peer tempo")
        need(try status(dispatch("djDeckTempo", match).get()) == "pending", "busy Match did not submit")
        tick(128)
        let beforeMidi = locked { controls.count }
        sendPacket([[0xb1, 0, 0x7f, 0xb1, 0x20, 0x7f]], at: nil, to: endpoints.read!)
        flx4.service()
        let physical = try observe().slots.1.transport.accepted_structural_sequence
        need(locked { controls.count == beforeMidi + 1 && controls.last!.2 == physical && physical != 0 },
             "physical B tempo admitted on the same assignment")
        tick(128)
        let retry = try dispatch("djDeckTempo", match).get()
        let after = try observe().slots.1.transport
        print("B MIDI sequence=\(physical) retry=\(status(retry)) frontier=\(after.accepted_structural_sequence)")
        need(status(retry) == "superseded" && locked { controls.count == beforeMidi + 1 } &&
             after.accepted_structural_sequence == physical && after.completed_structural_sequence == physical,
             "a stale Match must not overwrite a newer FLX4 tempo")
        let renewed = try dispatch("djDeckFrame", bKey).get()
        need(number(renewed, "tempoSequence") == Int64(physical) &&
             renewed["baseRate"] as? Double == SQ_TRANSPORT_MAX_BASE_SPEED, "exact B MIDI receipt survives retry")
        match["expectedTempoSequence"] = renewed["tempoSequence"]
        need(try status(dispatch("djDeckTempo", match).get()) == "submitted", "fresh Match after MIDI ACK")
        tick(128)
        need(try dispatch("djDeckFrame", bKey).get()["baseRate"] as? Double == 0.92, "fresh Match settles")
        try finish()
        print("PASS \(mode): busy B retry retired, exact A callback receipt preserved, fresh B applied")
        return
      }
      #endif
      if flx4Authority {
        func requestRoute(_ active: Bool, allowAbsentOnPredecessor: Bool = false) -> () -> Reply? {
          var reply: Reply?
          let recognized = runner!.handle("flx4RouteAuthority", ["active": active]) { reply = $0 }
          if !recognized && allowAbsentOnPredecessor { return { .success([:]) } }
          need(recognized, "Runner recognizes the routed authority edge")
          return { reply }
        }
        func acknowledgeRoute(_ reply: () -> Reply?) {
          wait("routed authority reply") { reply() != nil }
          need(error(reply()!) == nil, "valid edge acknowledged")
        }
        func route(_ active: Bool, allowAbsentOnPredecessor: Bool = false) {
          acknowledgeRoute(requestRoute(active, allowAbsentOnPredecessor: allowAbsentOnPredecessor))
        }
        func packets(_ bytes: [UInt8], at stamp: UInt64? = nil) {
          let time = locked { midiTime += 1_000_000; return midiTime }
          let start = MIDIPacketListInit(list)
          let appended: UnsafeMutablePointer<MIDIPacket>? = bytes.withUnsafeBufferPointer {
            MIDIPacketListAdd(list, 512, start, stamp ?? time, $0.count, $0.baseAddress!)
          }
          need(appended != nil && list.pointee.numPackets == 1, "allocated real MIDI packet memory")
          _ = flx4.capture(UnsafePointer(list), binding: binding, openedAt: 1)
        }
        let before = try observe().slots.0.transport
        route(false, allowAbsentOnPredecessor: true)
        // Give the parser a complete synthetic 14-bit target. A lone MSB
        // would also do nothing on an open route and cannot prove a cutoff.
        let aMax: [UInt8] = [0xb0, 0, 0x7f, 0xb0, 0x20, 0x7f]
        let bMax: [UInt8] = [0xb1, 0, 0x7f, 0xb1, 0x20, 0x7f]
        packets(aMax)
        flx4.service()
        tick(1)
        let blocked = try observe().slots.0.transport
        print("modal frontier \(before.accepted_structural_sequence) -> \(blocked.accepted_structural_sequence)")
        need(blocked.accepted_structural_sequence == before.accepted_structural_sequence,
             "unanswered modal must block real A tempo admission")
        need(blocked.source_frame == before.source_frame + 1 && blocked.playing == 1 &&
             blocked.traversal_revision == before.traversal_revision, "modal leaves ordinary playback advancing")
        for ch in 0..<2 {
          need(sample(UInt32(ch)).bitPattern == (Float(pcm(false, Int(before.source_frame), ch)) / 32768).bitPattern,
               "modal preserves exact ordinary PCM")
        }
        route(true)
        flx4.service()
        let reachedControl = DispatchSemaphore(value: 0), resumeControl = DispatchSemaphore(value: 0)
        locked {
          beforePrimaryTempoControl = {
            reachedControl.signal()
            need(resumeControl.wait(timeout: .now() + 3) == .success, "release held A control")
          }
        }
        packets(aMax)
        DispatchQueue.global().async { flx4.service() }
        need(reachedControl.wait(timeout: .now() + 3) == .success,
             "A tempo passed final predicate but has not entered real C control")
        let cutoff = requestRoute(false)
        need(cutoff() == nil, "cutoff cannot acknowledge ahead of an in-progress native submission")
        resumeControl.signal()
        acknowledgeRoute(cutoff)
        let admitted = try observe().slots.0.transport
        need(admitted.accepted_structural_sequence > blocked.accepted_structural_sequence &&
             admitted.completed_structural_sequence < admitted.accepted_structural_sequence,
             "cutoff ordered after the native admission but did not wait for callback completion")
        tick(1)
        let settled = try observe().slots.0.transport
        need(settled.completed_structural_sequence == admitted.accepted_structural_sequence,
             "cutoff preserves the already admitted receipt")

        let playB = try dispatch("deckBPlay", key(assignment)).get()
        need(status(playB) == "submitted", "ordinary explicit B Play unaffected while routed MIDI closed")
        tick(1)
        let playingB = try observe().slots.1.transport
        need(playingB.playing == 1, "acknowledged ordinary B Play")
        route(true)
        flx4.service()
        packets([0x91, 0x36, 0x7f])
        flx4.service()
        let began = locked { controls.last! }
        need(began.operation == SQ_TRANSPORT_TOP_BEGIN && began.result == SQ_TRANSPORT_OK &&
             began.sequence > playingB.completed_structural_sequence,
             "fresh B top Begin admitted but not yet rendered")
        route(false)
        flx4.service() // Terminal cannot overtake the unacknowledged B Begin.
        tick(1)
        let held = try observe().slots.1.transport
        need(held.top_gesture != 0 && held.completed_structural_sequence == began.sequence,
             "first callback completes Begin before its owed Cancel")
        flx4.service() // Retry the captured terminal while the modal is still open, no new packet.
        tick(1)
        let ended = try observe().slots.1.transport
        need(ended.top_gesture == 0 && ended.playing == 1 &&
             ended.completed_structural_sequence > held.completed_structural_sequence &&
             locked { controls.filter { $0.operation == SQ_TRANSPORT_TOP_CANCEL && $0.result == SQ_TRANSPORT_OK }.count } == 1,
             "exactly one accepted Cancel drains the held contact and restores play")

        let oldStamp = locked { midiTime }
        route(true)
        flx4.service()
        packets([0x91, 0x36, 0] + bMax, at: oldStamp)
        packets([0x91, 0x36, 0x7f, 0xb1, 0x22, 0x44])
        flx4.service()
        need(try observe().slots.1.transport.accepted_structural_sequence == ended.accepted_structural_sequence,
             "late release and tempo cannot authorize a held repeat or its motion")
        packets([0x91, 0x36, 0])
        flx4.service()

        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        locked {
          beforePairPoll = {
            entered.signal()
            need(resume.wait(timeout: .now() + 3) == .success, "release held owner read")
          }
        }
        let submitsBefore = locked { controls.count }
        packets(bMax)
        DispatchQueue.global().async { flx4.service() }
        need(entered.wait(timeout: .now() + 3) == .success, "B tempo reached held native preflight")
        let closeDuringPreflight = requestRoute(false)
        let reopenDuringPreflight = requestRoute(true)
        packets([0xb0, 0, 0, 0xb0, 0x20, 0, 0xb1, 0, 0, 0xb1, 0x20, 0]) // Rearm requested, not settled.
        resume.signal()
        acknowledgeRoute(closeDuringPreflight)
        acknowledgeRoute(reopenDuringPreflight)
        flx4.service()
        let afterABA = try observe().slots.1.transport
        need(locked { controls.count } == submitsBefore &&
             afterABA.accepted_structural_sequence == ended.accepted_structural_sequence,
             "false/true cannot revive work already taken or work captured during rearm")
        packets([0x91, 0x36, 0x7f])
        flx4.service()
        tick(1)
        let fresh = try observe().slots.1.transport
        need(fresh.top_gesture > held.top_gesture, "fresh post-release B contact starts a different gesture")
        packets([0x91, 0x36, 0])
        flx4.service()
        tick(1)
        need(try observe().slots.1.transport.top_gesture == 0, "ordinary release ends fresh gesture")
        try finish()
        print("PASS \(mode): modal cutoff, exact stereo, retained receipt, B terminal retry, hold, in-owner ABA and fresh release/grab")
        return
      }
      if mode.hasPrefix("keyed-straight-") {
        let activationWire = try activation.get()
        let legacy = mode == "keyed-straight-legacy"
        need((activationWire["straightPlayWithReceipt"] as? Bool == true) == !legacy, "capability requires callback receipt")
        var checked = 0
        func comparePCM(_ isB: Bool, _ offset: Int, _ frames: Int) {
          for i in 0..<frames { for ch in 0..<2 {
            let expected = Float(pcm(isB, offset + i, ch)) / 32768
            need(sample(UInt32(i * 2 + ch)).bitPattern == expected.bitPattern,
                 "single-slot PCM, slot \(isB ? "B" : "A") frame \(offset + i)")
            checked += 1
          } }
        }
        func checkPCM(_ isB: Bool, _ offset: Int, _ frames: Int) {
          tick(UInt32(frames))
          comparePCM(isB, offset, frames)
        }
        let earlyB = key(assignment).merging(["straightPlay": true]) { l, _ in l }
        need(error(dispatch("deckBPlay", earlyB))?.code == (legacy ? "unavailable" : "not_ready") &&
             locked { playbackCalls.isEmpty }, "auto B cannot start while A is sounding")
        let initial = try observe().slots.0.transport
        var cursor = Int(initial.source_frame)
        while cursor < 4096 {
          let count = min(64, 4096 - cursor)
          checkPCM(false, cursor, count)
          cursor += count
        }
        let endedA = try observe().slots.0.transport
        need(endedA.playing == 0 && endedA.natural_end_count == 1 &&
             endedA.traversal_revision == endedA.natural_end_traversal_revision &&
             endedA.output_stream_epoch == endedA.natural_end_output_stream_epoch, "tagged A1 EOF")
        if legacy {
          let autoA: Wire = ["token": token, "sourceId": Int64(19), "generation": Int64(5),
            "outputEpoch": epoch, "traversalRevision": Int64(endedA.traversal_revision)]
          need(error(dispatch("primaryAutoPlay", autoA))?.code == "unavailable" && locked { playbackCalls.isEmpty },
               "legacy image cannot admit automatic A Play or trigger its MIDI publication")
          let manual = try dispatch("deckBPlay", key(assignment)).get()
          need(status(manual) == "submitted", "old image still accepts explicit keyed Play")
          checkPCM(true, 0, 8)
          let cursor = try dispatch("deckBObserve", bWire).get()
          need(cursor["playing"] as? Bool == true && cursor["appliedPlaySequence"] == nil,
               "old image projects explicit Play without advertising an automatic receipt")
          try finish()
          print("PASS \(mode)")
          return
        }
        if mode == "keyed-straight-native-veto" {
          // Physical routes are not opened. Feed the production parser and
          // owner-lane callback through its in-memory MIDI packet entrypoint.
          let start = MIDIPacketListInit(list)
          let tempo: [UInt8] = [0xb0, 0x00, 0x7f, 0xb0, 0x20, 0x7f]
          _ = tempo.withUnsafeBufferPointer {
            MIDIPacketListAdd(list, 512, start, mach_absolute_time(), $0.count, $0.baseAddress!)
          }
          _ = flx4.capture(UnsafePointer(list), binding: binding, openedAt: 1)
          flx4.service()
          tick(8)
          for i in 0..<16 { need(sample(UInt32(i)) == 0, "settled A EOF is silent during manual tempo") }
          var a: Wire = [:]
          try wait("callback-confirmed manual tempo published on original A") {
            a = try dispatch("snapshot", leased).get()
            return a["straightPlayVetoed"] as? Bool == true &&
              number(a, "structuralSequence") > Int64(endedA.completed_structural_sequence)
          }
          need(a["eof"] as? Bool == true &&
               number(a, "traversalRevision") == Int64(initial.traversal_revision), "native veto surfaced without a traversal change")
          need(error(dispatch("deckBPlay", earlyB))?.code == "not_ready" && locked { playbackCalls.isEmpty },
               "same automatic key cannot bypass native manual intent after A EOF")
          let manual = try dispatch("deckBPlay", key(assignment)).get()
          need(status(manual) == "submitted", "manual original key remains playable")
          checkPCM(true, 0, 8)
          try finish()
          print("PASS \(mode) (\(checked) exact stereo values; same-traversal manual intent veto, later manual B Play)")
          return
        }
        // Hold the real Runner submission reply at the consumer boundary.
        // No cursor read is made after Play until the fake callback has
        // rendered the successor to its own natural end.
        func fastEnd(_ method: String, _ key: Wire, _ observer: String, _ observationKey: Wire,
                     _ traversal: Int64, _ isB: Bool, _ frames: Int) throws {
          var heldReply: Reply?
          let count = locked { playbackCalls.count }
          need(runner!.handle(method, key) { heldReply = $0 }, "recognized automatic Play")
          wait("Runner admitted exact Play") { heldReply != nil }
          let hit = locked { playbackCalls.last! }
          need(locked { playbackCalls.count == count + 1 } &&
               Int64(hit.command.traversal_revision) == traversal && hit.result == SQ_TRANSPORT_OK &&
               hit.command.slot == UInt32(isB ? SQ_TRANSPORT_SLOT_B : SQ_TRANSPORT_SLOT_A),
               "submitted reply names one native Play")
          let before = locked { pair!.slots }
          let prior = isB ? before.1 : before.0
          need(prior.transport.completed_structural_sequence < hit.sequence &&
               prior.transport.source_frame == 0 && prior.transport.playing == 0,
               "admission alone did not start the successor")
          var offset = 0
          while offset < frames {
            let block = min(64, frames - offset)
            checkPCM(isB, offset, block)
            offset += block
          }
          tick(8)
          for i in 0..<16 { need(sample(UInt32(i)) == 0, "natural endpoint returned silence") }
          let admitted = try heldReply!.get()
          let sequence = number(admitted, "sequence")
          need(status(admitted) == "submitted" && sequence == Int64(hit.sequence), "exact held admission reply")
          if !isB {
            // Wait for Runner's serial timer to sample the endpoint before
            // asking for its cached A wire. Do not wait on the EOF flag being
            // tested or consume an earlier playing cursor.
            wait("Runner sampled stopped A at the endpoint") {
              locked {
                let t = pair!.slots.0.transport
                return t.generation == hit.command.generation &&
                  t.completed_structural_sequence == hit.sequence &&
                  t.source_frame == Double(frames) && t.playing == 0
              }
            }
          }
          let ended = try dispatch(observer, observationKey).get()
          need(ended["eof"] as? Bool == true && ended["ready"] as? Bool == true &&
               ended["playing"] as? Bool == false && ended["sourceFrame"] as? Double == Double(frames) &&
               number(ended, "sourceFrames") == Int64(frames) && number(ended, "naturalEndCount") == 1 &&
               number(ended, "assignmentSequence") == traversal && number(ended, "traversalRevision") == traversal &&
               number(ended, "appliedPlaySequence") == sequence &&
               number(ended, "structuralSequence") == sequence && number(ended, "outputEpoch") == epoch &&
               number(ended, "sourceId") == Int64(hit.command.source_id) &&
               number(ended, "generation") == Int64(hit.command.generation), "first cursor is the exact tagged EOF: \(ended), expected sequence \(sequence)")
          need(locked { playbackCalls.count == count + 1 }, "no Play replay")
          try finish()
          print("PASS \(mode) (held submitted reply, first cursor exact natural EOF, one Play, \(checked) bit-exact stereo values)")
        }
        func refilled(_ method: String, _ key: Wire, _ observer: String, _ observationKey: Wire,
                      _ traversal: Int64, _ isB: Bool) throws {
          let toEOF = ProcessInfo.processInfo.environment["SOUNDQ_PLAY_REFILL_TO_EOF"] == "1"
          let page = UInt64(SQ_TRANSPORT_FILE_PAGE_FRAMES)
          var refillFrontier: UInt64 = 0
          var returnedFrames = 0
          let count = locked { playbackCalls.count }
          locked {
            afterPlayback = { host, owner, command, sequence in
              let slot = isB ? UInt32(SQ_TRANSPORT_SLOT_B) : UInt32(SQ_TRANSPORT_SLOT_A)
              need(command.slot == slot && command.operation == SQ_TRANSPORT_PLAY &&
                   Int64(command.traversal_revision) == traversal, "exact admitted slot and traversal")
              func read() -> sq_transport_play_snapshot_v1 {
                var out = sq_transport_play_snapshot_v1()
                need(native.pollPlay!(host, owner, &out) == SQ_TRANSPORT_OK, "actual coherent native poll")
                return out
              }
              func selected(_ p: sq_transport_play_snapshot_v1) -> sq_transport_slot_state_v2 {
                isB ? p.snapshot.slots.1 : p.snapshot.slots.0
              }
              func receipt(_ p: sq_transport_play_snapshot_v1) -> UInt64 {
                isB ? p.applied_play_sequences.1 : p.applied_play_sequences.0
              }
              // Same FLX4 owner turn, before the submitted reply or any new
              // Dart observation. Callback barriers never inject motion.
              let queued = read()
              let prior = selected(queued)
              let peerPlay = isB ? queued.applied_play_sequences.0 : queued.applied_play_sequences.1
              need(peerPlay != 0 && peerPlay < sequence && receipt(queued) == 0 &&
                   prior.transport.playing == 0 && prior.transport.completed_structural_sequence < sequence &&
                   prior.file.window_first_frame == 0 && prior.file.window_end_frame == 4 * page,
                   "foreign Play and replaced generation cannot certify this queued Play")
              need(holdSigned(8, 3) == 0, "actual callback held after sample publication")
              let held = read()
              need(selected(held).transport.playing != 0 && receipt(held) == 0 &&
                   selected(held).transport.completed_structural_sequence < sequence,
                   "published playing before the post-block fence grants no receipt")
              finishSigned()
              func compare(_ count: Int) {
                for i in 0..<count { for channel in 0..<2 {
                  let output = returnedFrames + i
                  let tap = output / 2
                  let a = pcm(isB, tap, channel)
                  let b = pcm(isB, min(tap + 1, 143_999), channel)
                  let expected = Float(output % 2 == 0 ? 2 * a : a + b) / 65536
                  need(sample(UInt32(2 * i + channel)).bitPattern == expected.bitPattern,
                       "actual signed resampled PCM across refill: frame \(output) channel \(channel)")
                } }
                returnedFrames += count
              }
              func renderTo(_ target: Int) {
                while returnedFrames < target {
                  let count = min(target - returnedFrames, 256)
                  tick(UInt32(count)); compare(count)
                }
              }
              compare(8)
              let played = read()
              need(receipt(played) == sequence && selected(played).transport.completed_structural_sequence == sequence,
                   "exact callback-applied Play before refill")
              func refillWindow(_ first: UInt64, _ expected: UInt64) {
                holdRead(2, command.source_id, command.generation)
                renderTo(Int((first + 1) * page * 2))
                var readback = read()  // requests the production file worker's next page
                let deadline = DispatchTime.now() + .seconds(2)
                while enteredRead() != 2 {
                  need(DispatchTime.now() < deadline, "real worker entered targeted refill read")
                  usleep(1000)
                }
                holdRead(0, command.source_id, command.generation)
                while selected(readback).transport.accepted_structural_sequence < expected {
                  need(DispatchTime.now() < deadline, "worker publishes real covering window command")
                  usleep(1000)
                  readback = read()
                }
                let accepted = selected(readback)
                need(accepted.transport.accepted_structural_sequence == expected &&
                     accepted.transport.completed_structural_sequence == expected - 1 &&
                     accepted.file.window_first_frame == (first - 1) * page && receipt(readback) == sequence,
                     "pending refill does not change Play, traversal, or committed window")
                renderTo(returnedFrames + 8)
                let complete = read()
                let t = selected(complete).transport, file = selected(complete).file
                need(t.completed_structural_sequence == expected && receipt(complete) == sequence &&
                     t.source_id == command.source_id && t.generation == command.generation &&
                     t.traversal_revision == command.traversal_revision && t.output_stream_epoch == command.output_stream_epoch &&
                     file.assignment_sequence == prior.file.assignment_sequence && file.window_first_frame == first * page &&
                     file.missing_pcm_frames == 0, "callback applied refill while preserving exact original Play")
                refillFrontier = expected
                print("NATIVE play=\(sequence) refill=\(expected) slot=\(slot) windowFirst=\(file.window_first_frame)")
              }
              refillWindow(1, sequence + 1)
              if toEOF {
                refillWindow(2, sequence + 2)
                renderTo(288_000)
                tick(8)
                for i in 0..<16 { need(sample(UInt32(i)) == 0, "silence after real EOF") }
              }
            }
          }
          let admission = try dispatch(method, key).get()
          let sequence = number(admission, "sequence")
          need(status(admission) == "submitted" && refillFrontier > UInt64(sequence), "first reply follows later refill")
          if !isB {
            wait("A timer sampled the real refill frontier before the first Dart read") {
              locked { pair!.slots.0.transport.completed_structural_sequence == refillFrontier }
            }
          }
          let cursor = try dispatch(observer, observationKey).get()
          need(number(cursor, "structuralSequence") == Int64(refillFrontier) &&
               number(cursor, "appliedPlaySequence") == sequence && number(cursor, "assignmentSequence") == traversal &&
               number(cursor, "traversalRevision") == traversal && number(cursor, "outputEpoch") == epoch &&
               cursor["ready"] as? Bool == true && cursor["playing"] as? Bool == !toEOF &&
               cursor["eof"] as? Bool == toEOF && number(cursor, "naturalEndCount") == (toEOF ? 1 : 0) &&
               cursor["sourceFrame"] as? Double == Double(returnedFrames) / 2,
               "first real Runner wire proves Play after refill: \(cursor)")
          let raw: Wire = ["activation": activationWire, "request": key, "admitted": admission, "cursor": cursor]
          let encoded = try JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])
          print("PLAY_REFILL_WIRE \(String(decoding: encoded, as: UTF8.self))")
          need(locked { playbackCalls.count == count + 1 }, "one admitted native Play")
          try finish()
          print("PASS \(mode) (\(2 * returnedFrames) stereo values, receipt after refill, eof=\(toEOF))")
        }
        if refillB {
          try refilled("deckBPlay", earlyB, "deckBObserve", bWire, assignment, true)
          return
        }
        if mode == "keyed-straight-fast-end-b" {
          try fastEnd("deckBPlay", earlyB, "deckBObserve", bWire, assignment, true, 96)
          return
        }
        let playB = try dispatch("deckBPlay", earlyB).get()
        need(status(playB) == "submitted", "exact paused B2 admission")
        checkPCM(true, 0, 4)
        var playing: Wire = [:]
        try wait("B2 Play ACK and peer fence") {
          playing = try dispatch("deckBObserve", bWire).get()
          return playing["playing"] as? Bool == true && number(playing, "structuralSequence") >= number(playB, "sequence") &&
            number(playing, "primaryPeerRevision") > 0
        }
        let aKey: Wire = ["token": token, "outputEpoch": epoch, "sourceId": Int64(refill ? 27 : 19),
                          "generation": Int64(refill ? 7 : 8)]
        let replace = aKey.merging(["incumbentSourceId": Int64(19), "incumbentGeneration": Int64(5),
          "peerSourceId": Int64(bID.source), "peerGeneration": Int64(bID.generation), "peerRevision": number(playing, "primaryPeerRevision"),
          "peerTraversal": assignment, "peerPlaying": true]) { l, _ in l }
        let nextAURL = refillA ? dir.appendingPathComponent("refill-a.wav") : aURL
        if refillA { try makeWAV(nextAURL, frames: 144_000, peer: false, rate: 24_000) }
        let stage = replace.merging(["path": nextAURL.path, "localFileAuthorized": true, "baseRate": 1.0]) { l, _ in l }
        let staged = try dispatch("primaryStage", stage).get()
        need(status(staged) == "staged", "replace ended A under exact playing B")
        try wait("A3 PRIMED") { try status(dispatch("primaryObserve", replace).get()) == "primed" }
        let commit = try dispatch("primaryCommit", replace).get()
        need(status(commit) == "submitted", "A3 commit")
        let aAssignment = number(commit, "sequence")
        checkPCM(true, 4, 4)
        try wait("A3 paused READY and outgoing worker joined") {
          let reply = try dispatch("primaryObserve", replace).get()
          return status(reply) == "ready" && reply["outgoingDrained"] as? Bool == true &&
            reply["sourceFrame"] as? Double == 0 && reply["playing"] as? Bool == false
        }
        let aPlayKey = aKey.merging(["traversalRevision": aAssignment]) { l, _ in l }
        need(error(dispatch("primaryAutoPlay", aPlayKey))?.code == "not_ready" &&
             locked { playbackCalls.count == 1 }, "auto A cannot start while B is sounding")
        if mode == "keyed-straight-manual-a" {
          let oldA = aKey.merging(["generation": Int64(5)]) { _, right in right }
          need(error(dispatch("primaryPlay", oldA))?.code == "stale_source", "old A cannot play its replacement")
          need(error(dispatch("play", leased))?.code == "assignment_required", "token-only A Play cannot rebase")
          need(error(dispatch("deckBPlay", key(assignment + 1)))?.code == "stale_traversal",
               "old/wrong B traversal cannot take motion from the peer")
          let before = try observe().slots.1.transport
          need(before.source_frame == 8 && before.playing == 1 && before.generation == 7,
               "B is still on its original advancing traversal at A READY")
          let oldPlayCount = locked { primaryPlays.count }
          var reply: Reply?
          need(runner!.handle("primaryPlay", aKey) { reply = $0 }, "manual keyed A method exists")
          wait("manual A Play enters the actual FIFO") { locked { primaryPlays.count == oldPlayCount + 1 } }
          need(reply == nil, "a submit is not a post-block Play receipt")
          let admitted = locked { primaryPlays.last! }
          need(admitted.source == 19 && admitted.generation == 8 && Int64(admitted.sequence) > aAssignment,
               "Play names the paused READY replacement")
          tick(8)
          for i in 0..<8 { for ch in 0..<2 {
            let raw = sample(UInt32(i * 2 + ch))
            let expected = Float(pcm(false, i, ch) + pcm(true, 8 + i, ch)) / 32768
            need(raw.bitPattern == expected.bitPattern, "mixed manual A/B PCM on Play receipt")
            print("pcm frame=\(i) channel=\(ch) actual=\(raw.bitPattern) expected=\(expected.bitPattern)")
            checked += 1
          } }
          wait("one post-block A Play receipt") { reply != nil }
          let played = try reply!.get()
          need(played["playing"] as? Bool == true && played["sourceFrame"] as? Double == 8 &&
               number(played, "structuralSequence") == Int64(admitted.sequence) &&
               number(played, "traversalRevision") == aAssignment, "exact A receipt and cursor")
          let after = try observe().slots.1.transport
          need(after.source_id == before.source_id && after.generation == before.generation &&
               after.output_stream_epoch == before.output_stream_epoch && after.traversal_revision == before.traversal_revision &&
               after.source_frame == before.source_frame + 8 && after.playing == 1, "unchanged B keeps moving")
          need(calls(0) == 1 && calls(1) == 1, "manual pair uses one output")
          try finish()
          print("PASS \(mode) (\(checked) exact stereo values, paused A READY, explicit Play, uninterrupted B, old keys refused)")
          return
        }
        checkPCM(true, 8, 64)
        checkPCM(true, 72, 24)
        let endedB = try dispatch("deckBObserve", bWire).get()
        need(endedB["eof"] as? Bool == true && endedB["playing"] as? Bool == false &&
             number(endedB, "traversalRevision") == assignment, "tagged B2 EOF")
        if refillA {
          try refilled("primaryAutoPlay", aPlayKey, "primarySnapshot", aKey, aAssignment, false)
          return
        }
        if mode == "keyed-straight-fast-end-a" {
          try fastEnd("primaryAutoPlay", aPlayKey, "primarySnapshot", aKey, aAssignment, false, 4096)
          return
        }
        if midiA {
          func captureRim() {
            let first = MIDIPacketListInit(list)
            let rim: [UInt8] = [0xb0, 0x21, 0x44]
            let time = locked { midiTime += 1_000_000; return midiTime }
            _ = rim.withUnsafeBufferPointer {
              MIDIPacketListAdd(list, 512, first, time, $0.count, $0.baseAddress!)
            }
            _ = flx4.capture(UnsafePointer(list), binding: binding, openedAt: 1)
          }
          let play = try dispatch("primaryAutoPlay", aPlayKey).get()
          let sequence = number(play, "sequence")
          need(status(play) == "submitted" && sequence > aAssignment, "automatic A3 submitted")
          locked { usePeerPlayForPrimary = foreignA }
          need(holdSigned(4, 3) == 0, "hold real A3 Play callback after snapshot, before ACK")
          try wait("A sampler observed renderer playing before post-block ACK") {
            let held = try dispatch("primarySnapshot", aKey).get()
            need(number(held, "structuralSequence") < sequence && held["playing"] as? Bool == false,
                 "A3 intent stays paused while the real post-block frontier is held")
            return held["rendererPlaying"] as? Bool == true
          }
          captureRim()
          flx4.service()
          need(locked { primaryRim.isEmpty }, "no A rim can enter on a pre-ACK playing snapshot")
          // A second detent is still in the accepted assignment's mailbox when
          // Play settles. Settlement must not rotate the epoch or clear it.
          captureRim()
          finishSigned()
          comparePCM(false, 0, 4)
          var a: Wire = [:]
          try wait("passive A3 observer reached the post-block frontier") {
            a = try dispatch("primarySnapshot", aKey).get()
            return number(a, "structuralSequence") >= sequence
          }
          let expected = foreignA ? number(playB, "sequence") : sequence
          need(a["rendererPlaying"] as? Bool == true && a["playing"] as? Bool == !foreignA &&
               number(a, "appliedPlaySequence") == expected && number(a, "traversalRevision") == aAssignment,
               "same A3 renderer motion, with exact or deliberately foreign Play receipt")
          flx4.service()
          if foreignA {
            need(locked { primaryRim.isEmpty }, "a B2 receipt cannot enable A3 rim even after the frontier advances")
            checkPCM(false, 4, 4)
          } else {
            let rim = locked { primaryRim }
            need(rim.count == 1 && rim[0].result == SQ_TRANSPORT_OK && rim[0].command.source_id == 19 &&
                 rim[0].command.generation == 8, "callback-acknowledged automatic A3 Play enables native A rim")
            tick(4)
            try wait("ordinary A3 sampler observes the accepted native rim") {
              let cursor = try dispatch("primarySnapshot", aKey).get()
              return number(cursor, "structuralSequence") >= Int64(rim[0].sequence)
            }
            captureRim()
            flx4.service()
            let resumed = locked { primaryRim }
            let traversal = try observe().slots.0.transport.traversal_revision
            need(resumed.count == 2 && resumed[1].result == SQ_TRANSPORT_OK &&
                 resumed[1].command.gesture == rim[0].command.gesture &&
                 resumed[1].command.event_order == rim[0].command.event_order + 1 && traversal == UInt64(aAssignment),
                 "repeated Play observation preserves the live gesture and accepted traversal")
            tick(4)
          }
          try finish()
          print("PASS \(mode) (\(checked) exact dry stereo values and callback-gated A rim)")
          return
        }
        if mode == "keyed-straight-stale" {
          locked {
            beforePlayback = { host, owner, command in
              var cue = sq_transport_hotcue_command_v1(output_stream_epoch: command.output_stream_epoch,
                source_id: command.source_id, generation: command.generation, traversal_revision: command.traversal_revision,
                target_frame: 24, slot: command.slot, reserved: 0)
              var sequence: UInt64 = 0
              need(native.hotCue!.submit(host, owner, &cue, &sequence) == SQ_TRANSPORT_OK && sequence != 0,
                   "manual A3 cue admitted between Runner poll and native auto-Play")
            }
          }
          let busy = try dispatch("primaryAutoPlay", aPlayKey).get()
          let hit = locked { playbackCalls.last! }
          need(status(busy) == "pending" && hit.result == SQ_TRANSPORT_BUSY && hit.sequence == 0 &&
               hit.command.slot == UInt32(SQ_TRANSPORT_SLOT_A), "old A auto-Play cannot pass entered cue")
          tick(4)
          let stale = dispatch("primaryAutoPlay", aPlayKey)
          need(error(stale)?.code == "stale_traversal", "same old key must not start the new traversal")
          // The auto-Play admission samples the native frontier directly;
          // primarySnapshot is Runner's separately posted cursor publication.
          try wait("manual A cue's post-block cursor remains parked") {
            let parked = try dispatch("primarySnapshot", aKey).get()
            return parked["playing"] as? Bool == false && parked["sourceFrame"] as? Double == 24 &&
              number(parked, "traversalRevision") > aAssignment
          }
          for i in 0..<8 { need(sample(UInt32(i)) == 0, "stale Play returned silence") }
        } else {
          let play = try dispatch("primaryAutoPlay", aPlayKey).get()
          need(status(play) == "submitted", "keyed A3 Play accepted")
          let hit = locked { playbackCalls.last! }
          need(hit.command.slot == UInt32(SQ_TRANSPORT_SLOT_A) && hit.command.generation == 8 &&
               Int64(hit.command.traversal_revision) == aAssignment && hit.result == SQ_TRANSPORT_OK,
               "A3 Play traverses exact C v1 key")
          checkPCM(false, 0, 4)
          var playedA: Wire = [:]
          try wait("A3 Play ACK") {
            playedA = try dispatch("primarySnapshot", aKey).get()
            return playedA["playing"] as? Bool == true && number(playedA, "structuralSequence") >= number(play, "sequence")
          }
          need(playedA["appliedPlaySequence"] as? Int64 == number(play, "sequence"), "A3 cursor carries its exact applied Play receipt")
          let detached = try dispatch("deckBDetach", bWire).get()
          need(status(detached) == "submitted", "retire exact B2")
          checkPCM(false, 4, 4)
          try wait("B2 worker joined") { try status(dispatch("deckBObserve", bWire).get()) == "drained" }
          let b4 = Driver.DeckBSource(source: 31, generation: 9)
          let lastURL = dir.appendingPathComponent("last-peer.wav")
          try makeWAV(lastURL, frames: 4096, peer: true)
          let b4Assignment = try configure(b4, throughWire: true, path: lastURL)
          // configure() stepped the callback for Commit. A separately posted
          // Runner wire may still contain the earlier A cursor; bind the PCM
          // oracle to the same live two-slot poll as B4's paused READY.
          let readyB4 = try dispatch("deckBObserve", wire(b4)).get()
          need(status(readyB4) == "cursor" && readyB4["sourceFrame"] as? Double == 0 &&
               readyB4["playing"] as? Bool == false && number(readyB4, "assignmentSequence") == b4Assignment,
               "B4 still owns the exact paused READY at the PCM anchor")
          let currentA = locked { pair!.slots.0.transport }
          need(currentA.source_id == 19 && currentA.generation == 8 && currentA.playing == 1 &&
               Int64(currentA.traversal_revision) == aAssignment, "PCM anchor is the advancing A3 traversal")
          cursor = Int(currentA.source_frame)
          while cursor < 4096 {
            let count = min(64, 4096 - cursor)
            checkPCM(false, cursor, count)
            cursor += count
          }
          try wait("tagged A3 EOF") { try dispatch("primarySnapshot", aKey).get()["eof"] as? Bool == true }
          let last = wire(b4).merging(["outputEpoch": epoch, "traversalRevision": b4Assignment, "straightPlay": true]) { l, _ in l }
          let b4Play = try dispatch("deckBPlay", last).get()
          need(status(b4Play) == "submitted", "exact B4 Play")
          checkPCM(true, 0, 32)
          // Rotation deliberately never moves the mix. Continue uses the
          // existing manual, settled master selection, not audible guessing.
          let mix = try dispatch("mixerSubmit", ["token": token, "outputEpoch": epoch,
            "operation": "crossfader", "value": 1.0,
            "slotA": ["sourceId": Int64(19), "generation": Int64(8)],
            "slotB": ["sourceId": Int64(31), "generation": Int64(9)]]).get()
          need(status(mix) == "submitted", "manual B-only crossfader after automatic rotation")
          for offset in stride(from: 32, to: 544, by: 64) { checkPCM(true, offset, 64) }
          let sequence = number(mix, "sequence")
          let ack = try dispatch("mixerObserve", ["token": token, "outputEpoch": epoch, "sequence": sequence]).get()
          need(status(ack) == "applied" && number(ack, "structuralSequence") == sequence, "exact settled mixer ACK")
          checkPCM(true, 544, 8) // A fresh returned block after the ramp has settled.
          let finalB = try dispatch("deckBObserve", wire(b4)).get()
          need(finalB["playing"] as? Bool == true && finalB["sourceFrame"] as? Double == 552, "acknowledged B4 cursor")
          need(number(finalB, "structuralSequence") >= number(b4Play, "sequence"), "B4 Play structural frontier")
          need(finalB["appliedPlaySequence"] as? Int64 == number(b4Play, "sequence"), "B4 cursor carries its exact applied Play receipt")
          need(calls(0) == 1 && calls(1) == 1, "rotation retains one output")
          let cutoff = aKey.merging(["primaryTraversal": aAssignment, "peerSourceId": Int64(31),
            "peerGeneration": Int64(9), "peerTraversal": b4Assignment]) { l, _ in l }
          try finish(pair: cutoff)
          print("PASS \(mode) (\(checked) exact stereo values, one typed drain, existing B4 selector after one manual crossfader)")
          return
        }
        need(calls(0) == 1 && calls(1) == 1, "rotation retains one output")
        try finish()
        print("PASS \(mode) (\(checked) exact stereo values, one open/close, no mixer submission)")
        return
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
      if liveDeckFailure {
        need(native.pollPlay != nil, "fixture exercises the play-aware v2 snapshot path")
        let aKey = leased.merging(["slot": "A", "sourceId": 19, "generation": 5, "outputEpoch": epoch,
          "assignmentSequence": number(active, "assignmentSequence")]) { _, right in right }
        let bKey = bWire.merging(["slot": "B", "outputEpoch": epoch, "assignmentSequence": assignment]) { _, right in right }
        func tempo(_ key: Wire) -> Wire { key.merging(["speed": 1.1]) { _, right in right } }
        _ = try dispatch("play", leased, pump: true).get()
        let validB = try dispatch("djDeckFrame", bKey).get()
        let validA = try dispatch("djDeckFrame", aKey).get()
        let original = locked { pair! }
        need(status(validB) == "sample" && status(validA) == "sample" && validB["sourceFrame"] as? Double == 0 &&
             original.slots.1.file.phase == SQ_TRANSPORT_FILE_READY && original.slots.0.transport.playing != 0,
             "both live frames sampled before inducing a refill failure")
        need((validA["metersV1"] != nil) == (native.readMeters != nil), "healthy pair follows meter capability")

        holdRead(2, bID.source, bID.generation)
        let target = Double(SQ_TRANSPORT_FILE_PAGE_FRAMES) * 5 + 0.25
        let seek = try typedControl(.seekPaused(target))
        let writeCount = locked { jogCalls.count }
        need(holdSigned(8, 3) == 0, "hold actual seek callback after snapshot publication, before its ACK")
        let incomplete = try dispatch("djDeckFrame", bKey).get()
        let owed = locked { pair!.slots.1.transport }
        need(status(incomplete) == "pending" && owed.traversal_revision == UInt64(seek) &&
             owed.completed_structural_sequence < UInt64(seek), "incomplete callback is pending, not failed")
        need(try status(dispatch("djDeckTempo", tempo(bKey)).get()) == "pending", "incomplete callback cannot write tempo")
        finishSigned()
        let buffering = try dispatch("djDeckFrame", bKey).get()
        wait("real B worker entered nonresident refill") { enteredRead() == 2 }
        let bufferFile = locked { file! }
        need(status(buffering) == "sample" && buffering["sourceFrame"] as? Double == target &&
             bufferFile.phase == SQ_TRANSPORT_FILE_BUFFERING && bufferFile.decoder_status == 0 &&
             bufferFile.assignment_sequence == UInt64(assignment), "settled healthy refill is not terminal")
        // Hold the injected boundary for the whole dispatch; the ordinary
        // Runner polling timer must not be able to consume a one-shot fault.
        locked { liveDeckPollBusy = true }
        need(try status(dispatch("djDeckFrame", bKey).get()) == "pending",
             "BUSY at the v2 poll boundary is pending, not failed")
        locked { liveDeckPollBusy = false }
        need(truncate(bURL.path, 44) == 0, "truncate owned B WAV while its native worker is held before reading")
        holdRead(0, 0, 0)

        wait("live poll captured the actual worker failure") {
          _ = dispatch("djDeckFrame", bKey)
          return locked { file?.phase == UInt32(SQ_TRANSPORT_FILE_FAILED) }
        }
        let frame = dispatch("djDeckFrame", bKey)
        let failed = locked { pair!.slots.1 }
        let f = failed.file, t = failed.transport
        need(f.phase == SQ_TRANSPORT_FILE_FAILED && f.decoder_status != 0 && f.failure_frame < f.source_frames &&
             f.source_id == bID.source && f.generation == bID.generation && f.assignment_sequence == UInt64(assignment) &&
             t.owner == original.slots.1.transport.owner && t.owner != 0 && t.output_stream_epoch == UInt64(epoch) &&
             t.device_result == SQ_DEVICE_OK.rawValue && t.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0 &&
             t.source_id == bID.source && t.generation == bID.generation &&
             t.accepted_source_id == bID.source && t.accepted_generation == bID.generation &&
             t.traversal_revision == UInt64(seek) && t.completed_structural_sequence >= UInt64(seek),
             "worker failed under the original exact assignment and settled seek traversal")

        // No callback between these two reads: the tempo preflight sees the
        // same failure and must not wait for (or enqueue behind) the fault pause.
        let tempoReply = dispatch("djDeckTempo", tempo(bKey))
        let preflight = locked { pair!.slots.1 }
        need(preflight.file.phase == f.phase && preflight.file.decoder_status == f.decoder_status &&
             preflight.file.assignment_sequence == f.assignment_sequence && preflight.transport.owner == t.owner &&
             preflight.transport.completed_structural_sequence == t.completed_structural_sequence &&
             preflight.transport.accepted_structural_sequence == t.accepted_structural_sequence &&
             preflight.transport.traversal_revision == t.traversal_revision, "tempo read the same exact failed state")

        let staleKey = bKey.merging(["assignmentSequence": assignment + 1]) { _, right in right }
        need(error(dispatch("djDeckFrame", staleKey))?.code == "stale_source" &&
             error(dispatch("djDeckTempo", tempo(staleKey)))?.code == "stale_source", "stale request cannot claim B failure or write")
        locked { wrongFailedAssignment = true }
        for method in ["djDeckFrame", "djDeckTempo"] {
          let reply = dispatch(method, method == "djDeckFrame" ? bKey : tempo(bKey))
          need(try status(reply.get()) == "pending",
               "failed read naming a different assignment cannot deny the exact current key")
        }
        locked { wrongFailedAssignment = false }
        need(locked { jogCalls.count == writeCount }, "no Swift transport writes to either slot during failure controls")
        tick(8)
        let afterA = try dispatch("djDeckFrame", aKey).get()
        let a = locked { pair!.slots.0.transport }
        need(status(afterA) == "sample" && afterA["baseRate"] as? Double == 1 && a.playing != 0 &&
             a.traversal_revision == original.slots.0.transport.traversal_revision &&
             a.source_frame > original.slots.0.transport.source_frame, "healthy peer retains live frame, base and advancing traversal")
        for i in 0..<8 { for ch in 0..<2 {
          let expected = Float(pcm(false, Int(a.source_frame) - 8 + i, ch)) / 32768
          need(sample(UInt32(i * 2 + ch)).bitPattern == expected.bitPattern, "post-failure stereo is exact healthy A PCM")
        } }
        need(try status(dispatch("djDeckTempo", tempo(aKey)).get()) == "submitted", "current healthy peer tempo still submits")
        tick(8)
        let tempoA = try dispatch("djDeckFrame", aKey).get()
        need(tempoA["baseRate"] as? Double == 1.1 && locked {
          jogCalls.count == writeCount + 1 && jogCalls.last?.slot == UInt32(SQ_TRANSPORT_SLOT_A) &&
          jogCalls.last?.command.operation == UInt32(SQ_TRANSPORT_SET_BASE_SPEED)
        }, "exactly one subsequent write, acknowledged only for healthy A")
        let tempoSequence = locked { Int64(jogCalls.last!.sequence) }
        need(tempoA["metersV1"] == nil && tempoA["tempoSequence"] as? Int64 == tempoSequence,
             "failed B suppresses the meter pair, not A's tempo receipt")
        let top = aKey.merging(["traversalRevision": Int64(a.traversal_revision), "contact": 1,
          "top": true, "playing": true, "action": "begin", "value": 0.0]) { _, right in right }
        let begin = try dispatch("djDeckJog", top).get()
        need(status(begin) == "accepted", "healthy A can still scratch: \(begin)")
        tick(128)
        let scratch = try dispatch("djDeckFrame", aKey).get()
        let traversal = number(begin, "acceptedTraversal")
        need(status(scratch) == "sample" && scratch["jogMotion"] as? String == "scratch" &&
             scratch["scratchTraversal"] as? Int64 == traversal && scratch["tempoSequence"] as? Int64 == tempoSequence &&
             scratch["metersV1"] == nil, "failed B must not strip A's acknowledged scratch or tempo")
        print("PASS failed B, A tempo=\(tempoSequence) scratch=\(traversal) meters omitted, reader=\(native.readMeters != nil)")
        try finish()
        print("WITNESS real B FAILED/status=\(f.decoder_status) page=\(f.failure_frame) assignment=\(assignment) seek=\(seek) frame=\(show(frame)) tempo=\(show(tempoReply)); healthy A stereo=16 exact; failed/stale writes=0")
        need([frame, tempoReply].allSatisfy { reply in
          guard let failure = error(reply) else { return false }
          return failure.code == "decode_failed" && failure.decoderStatus == f.decoder_status
        }, "exact B terminal failure must deny both frame and tempo, not retain the stale sample as pending")
        print("PASS \(mode)")
        return
      } else if mode == "refill-health" {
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
