import CoreMIDI
import Foundation

// This is a Swift-only handshake with the *selected* signed transport driver.
// No native handle crosses Flutter or enters the MIDI mailbox.
// After claim, all calls on that handle (including snapshot/close) use this lane.
// Implementations must not synchronously reenter the lane or wait for Main.
protocol FLX4SignedTransportDriver: AnyObject {
  func submitJog(owner: UInt64, command: sq_transport_command_v1, admit: () -> Bool) -> sq_transport_result
  func readTransport(owner: UInt64, into snapshot: inout sq_transport_snapshot_v1) -> sq_transport_result

  func deckBInput() -> FLX4DeckBInput?
  func submitDeckBJog(_ anchor: FLX4DeckBAnchor, command: sq_transport_command_v1, admit: () -> Bool)
    -> (result: sq_transport_result, sequence: UInt64)

  // Window teardown or an unexpected non-BUSY ABI refusal. Gate/drain the *owned*
  // output here; the driver owns any later close retry, never Runner or Dart.
  func revokeJogDriver(failure: sq_transport_result?)

  // Retire uncommitted private cue preparations on the native owner. This
  // must not wait for decoder completion or for an admitted render receipt.
  func retirePreparedHotCues()
  func submitPhysicalCrossfader(_ motion: FLX4PhysicalCrossfader, admit: () -> Bool) -> Bool

  // Distinct from scratch and playing rim: a relative, silent paused seek.
  func navigatePausedRim(_ assignment: FLX4TransportControl.Assignment, anchor: FLX4TraversalKey,
                         right: Bool, detents: [Int], admit: () -> Bool) -> (result: sq_transport_result, sequence: UInt64)
}

extension FLX4SignedTransportDriver {
  func retirePreparedHotCues() {}
  func submitPhysicalCrossfader(_ motion: FLX4PhysicalCrossfader, admit: () -> Bool) -> Bool { false }
  func deckBInput() -> FLX4DeckBInput? { nil }
  func submitDeckBJog(_ anchor: FLX4DeckBAnchor, command: sq_transport_command_v1, admit: () -> Bool)
    -> (result: sq_transport_result, sequence: UInt64) { (sq_transport_result(SQ_TRANSPORT_BAD_STATE), 0) }
  func navigatePausedRim(_ assignment: FLX4TransportControl.Assignment, anchor: FLX4TraversalKey,
                         right: Bool, detents: [Int], admit: () -> Bool) -> (result: sq_transport_result, sequence: UInt64) {
    (sq_transport_result(SQ_TRANSPORT_BAD_STATE), 0)
  }
}

typealias FLX4DeckBAnchor = FLX4TraversalKey

struct FLX4TraversalKey: Equatable {
  let owner: UInt64
  let source: UInt64
  let generation: UInt64
  let outputEpoch: UInt64
  var traversal: UInt64
}

struct FLX4DeckBInput {
  var anchor: FLX4DeckBAnchor
  let assignment: FLX4TransportControl.Assignment
  let topEnabled: Bool
  let lastGesture: UInt64
}

// Exact callback assignment, independent of jog traversal and the peer slot.
struct FLX4MixerStripKey: Equatable {
  let outputEpoch, source, generation: Int64
}

// Absolute target captured from one measured packet on the exact pair.
// The ID is private mailbox custody, never a Flutter submit offer.
struct FLX4PhysicalCrossfader {
  let id: UUID
  let visit: Int64
  let a, b: FLX4MixerStripKey
  let value: Double
}

fileprivate struct FLX4MixerStripStamp: Equatable {
  let visit: Int64
  let key: FLX4MixerStripKey
  let notBefore: MIDITimeStamp
  let incarnation: UUID
}

final class FLX4TransportControl {
  // Only a CUE veto carries a frontier that a later Up may release. A busy
  // publication can retry inside this request, never mint a new one.
  enum Cutoff: Equatable {
    case ready(pendingCrossfader: Bool), busy, ineligible, cue(UInt64)
    var readyToPark: Bool {
      if case .ready = self { return true }
      return false
    }
  }

  enum Playback { case playing, paused }
  struct Assignment {
    let owner: UInt64
    let source: UInt64
    let generation: UInt64
    let sourceRateHz: UInt32
    let baseSpeed: Double
    let playback: Playback

    fileprivate var isValid: Bool {
      owner != 0 && source != 0 && generation != 0 &&
        (8_000...192_000).contains(sourceRateHz) && (0.25...4).contains(baseSpeed)
    }
  }

  struct Claim: Equatable {
    fileprivate let id: UUID
    fileprivate let owner: UInt64
  }
  struct Ticket: Equatable {
    let claim: Claim
    fileprivate let epoch: UUID
  }
  enum Update {
    // Only publish an assignment from the driver's currently accepted attach and
    // transport receipt. A queued/Busy Pause, Play, Seek or Attach is not acceptance.
    case accepted(Assignment)
    case parked
    // Only after the signed output is drained and the old prototype is safe again.
    case relinquished
  }
  enum Transition {
    case stale
    // No driver operation ran. Retry using only this successor ticket.
    case draining(Ticket)
    case rejectedAssignment(Ticket)
    case updated(Ticket?)
  }
  enum Observation {
    case snapshot(sq_transport_snapshot_v1, Ticket)
    case refused(sq_transport_result)
  }
  struct LegacyBatch {
    fileprivate let epoch: UUID
    let messages: [FLX4MIDIMessage]
  }

  enum BasicSlot: String { case a = "A", b = "B", pair }

  enum StripControl: String, CaseIterable {
    case fader, gain, filter, eqHigh, eqMid, eqLow

    var opcode: UInt32 {
      switch self {
      case .fader: return UInt32(SQ_TRANSPORT_MIXER_FADER)
      case .gain: return UInt32(SQ_TRANSPORT_MIXER_GAIN)
      case .filter: return UInt32(SQ_TRANSPORT_MIXER_FILTER)
      case .eqHigh: return UInt32(SQ_TRANSPORT_MIXER_EQ_HIGH)
      case .eqMid: return UInt32(SQ_TRANSPORT_MIXER_EQ_MID)
      case .eqLow: return UInt32(SQ_TRANSPORT_MIXER_EQ_LOW)
      }
    }
  }

  fileprivate enum BasicControl: Hashable {
    case playA, playB, crossfader, strip(BasicSlot, StripControl), pflA, pflB
    static let allCases: [Self] = [.playA, .playB, .crossfader] +
      StripControl.allCases.flatMap { [.strip(.a, $0), .strip(.b, $0)] } + [.pflA, .pflB]
  }

  fileprivate struct DiscreteContact: Hashable {
    let slot: BasicSlot
    let note: UInt8
  }

  fileprivate struct HotCueEdge {
    let contact: DiscreteContact
    let clear: Bool
  }

  fileprivate enum BasicAction {
    case play(BasicSlot), pfl(BasicSlot), crossfader(Double), strip(BasicSlot, StripControl, Double), hotCue(HotCueEdge)

    case transportCue(DiscreteContact, Int64)
    case manualLoop(DiscreteContact, String, traversal: Int64, markSequence: Int64)

    var contact: DiscreteContact? {
      switch self {
      case .manualLoop(let contact, _, _, _), .transportCue(let contact, _): return contact
      case .hotCue(let edge): return edge.contact
      default: return nil
      }
    }

    var slot: BasicSlot {
      switch self {
      case .play(let slot), .pfl(let slot), .strip(let slot, _, _): return slot
      case .crossfader: return .pair
      case .manualLoop(let contact, _, _, _), .transportCue(let contact, _): return contact.slot
      case .hotCue(let edge): return edge.contact.slot
      }
    }

    var control: BasicControl? {
      switch self {
      case .play(let slot): return slot == .a ? .playA : .playB
      case .pfl(let slot): return slot == .a ? .pflA : .pflB
      case .crossfader: return .crossfader
      case .strip(let slot, let op, _): return .strip(slot, op)
      case .manualLoop, .transportCue, .hotCue: return nil
      }
    }

    var value: Double? {
      switch self {
      case .crossfader(let value), .strip(_, _, let value): return value
      case .play, .pfl, .manualLoop, .transportCue, .hotCue: return nil
      }
    }

    var hotCue: HotCueEdge? {
      if case .hotCue(let edge) = self { return edge }
      return nil
    }
  }

  struct BasicIntent {
    let id = UUID()
    fileprivate let action: BasicAction
    var slot: BasicSlot { action.slot }
    let time: MIDITimeStamp
    fileprivate let a, b: FLX4MixerStripStamp?

    private func wire(_ stamp: FLX4MixerStripStamp) -> [String: Int64] {
      ["sourceId": stamp.key.source, "generation": stamp.key.generation]
    }

    var fields: [String: Any] {
      var result: [String: Any] = ["status": "intent", "intent": id.uuidString, "slot": slot.rawValue,
        "outputEpoch": (a ?? b)!.key.outputEpoch]
      if let a { result["slotA"] = wire(a) }
      if let b { result["slotB"] = wire(b) }
      switch action {
      case .play: break
      case .pfl: result["operation"] = "pfl"
      case .crossfader(let value): result["value"] = value
      case .strip(_, let op, let value):
        result["operation"] = op.rawValue
        result["value"] = value
      case .transportCue(_, let traversal):
        result["operation"] = "cuePress"
        result["traversalRevision"] = traversal
      case .manualLoop(_, let operation, let traversal, let sequence):
        result["loopMarkSequence"] = sequence
        result["operation"] = operation
        result["traversalRevision"] = traversal
      case .hotCue(let edge):
        result["pad"] = Int(edge.contact.note) + 1
        result["clear"] = edge.clear
      }
      return result
    }
  }

  private let lane = DispatchQueue(label: "soundq.flx4.signed-controls", qos: .userInteractive)
  private let inbox: Inbox
  private let clock: () -> MIDITimeStamp
  private let nanos: (MIDITimeStamp) -> UInt64
  private let automatic: Bool
  private let jogWake: DispatchSourceUserDataOr?
  private var timer: DispatchSourceTimer?
  private var driver: FLX4SignedTransportDriver?
  private var driverRevoked = false
  private var claim: Claim?
  private var epoch = UUID()
  private var closed = false
  private var foreground = false
  private var binding: UUID?
  private let left = GestureLane(right: false)
  private let right = GestureLane(right: true)
  private var primaryRimKey: FLX4TraversalKey?
  private var rightInput: FLX4DeckBInput?
  private var rightParked = false
  private var leftTransaction = false
  private var lastAccepted: Assignment?

  private final class GestureLane {
    let right: Bool
    var assignment: Assignment?
    var wantsTop = false
    var downTime: UInt64?
    var motion: Intent?
    var tempo: Intent?
    var held: Held?
    var lastGesture: UInt64 = 0
    var pointer: PointerContact?
    var lastPointer: UInt64 = 0
    var attempt: (key: PointerKey, epoch: UUID?, published: Bool)?

    init(right: Bool) { self.right = right }

    func retire() {
      assignment = nil
      retireGesture()
    }

    func retireGesture() {
      pointer = nil
      wantsTop = false
      downTime = nil
      motion = nil
      tempo = nil
      if let gesture = held, gesture.terminal == nil {
        held?.terminal = gesture.top ? .cancel : .rimReturn
      }
    }
  }

  private enum Op: Equatable {
    case begin, move, end, cancel, rim, rimReturn
    var wire: UInt32 {
      switch self {
      case .begin: return UInt32(SQ_TRANSPORT_TOP_BEGIN)
      case .move: return UInt32(SQ_TRANSPORT_TOP_MOVE)
      case .end: return UInt32(SQ_TRANSPORT_TOP_END)
      case .cancel: return UInt32(SQ_TRANSPORT_TOP_CANCEL)
      case .rim: return UInt32(SQ_TRANSPORT_RIM_STEP)
      case .rimReturn: return UInt32(SQ_TRANSPORT_RIM_RETURN)
      }
    }
  }
  private struct Held {
    let assignment: Assignment
    let id: UInt64
    let top: Bool
    var anchor: FLX4DeckBAnchor?
    var order: UInt64 = 1
    var terminal: Op?
    var motionUntil: UInt64?
  }

  // Holds are wall-clock bounded when native control is responsive. An ABI Busy
  // retains the owed zero/return/terminal (not a delayed queue of old detents).
  private static let topIdleNs: UInt64 = 40_000_000
  // Hard host-side stop if output is stalled. The native sample-clock
  // watchdog normally stops first, based on the measured packet cadence.
  private static let topStopNs: UInt64 = 70_000_000
  private static let rimIdleNs: UInt64 = 80_000_000
  private static let rightTempoIdleNs: UInt64 = 160_000_000

  init(automatic: Bool = true, inputWake: Bool? = nil, clock: @escaping () -> MIDITimeStamp = mach_absolute_time,
       nanos: @escaping (MIDITimeStamp) -> UInt64 = FLX4TransportControl.hostNanos, packetLock: NSLock = NSLock()) {
    self.automatic = automatic
    self.clock = clock
    self.nanos = nanos
    inbox = Inbox(clock: clock, nanos: nanos, lock: packetLock)
    jogWake = (inputWake ?? automatic) ? DispatchSource.makeUserDataOrSource(queue: lane) : nil
    jogWake?.setEventHandler { [weak self] in self?.drain() }
    jogWake?.activate()
  }

  // Call only after legacy playback is quiesced and with exclusive custody of
  // the native handle. Claiming the driver does not activate output or open MIDI.
  func claimQuiescedLegacy(_ candidate: FLX4SignedTransportDriver, owner: UInt64) -> Ticket? {
    dispatchPrecondition(condition: .onQueue(.main)) // Serialize with legacy delivery.
    return lane.sync {
      guard !closed, driver == nil, owner != 0 else { return nil }
      let next = Claim(id: UUID(), owner: owner)
      inbox.useLegacy(false)
      claim = next
      left.lastPointer = 0; right.lastPointer = 0
      left.attempt = nil; right.attempt = nil
      driver = candidate
      driverRevoked = false
      rightParked = false
      leftTransaction = false
      startTimer()
      return Ticket(claim: next, epoch: epoch)
    }
  }

  // Capture synchronously before starting work; refresh only from authoritative
  // current driver/route state, not to make an old completion current again.
  func ticket(for candidate: Claim) -> Ticket? {
    lane.sync { claim == candidate ? Ticket(claim: candidate, epoch: epoch) : nil }
  }

  // Polling must not create a new jog epoch or interrupt an accepted gesture.
  func observe(_ candidate: Claim) -> Observation? {
    lane.sync {
      guard candidate == claim, let driver, !driverRevoked else { return nil }
      var snapshot = sq_transport_snapshot_v1()
      let result = driver.readTransport(owner: candidate.owner, into: &snapshot)
      let ticket = Ticket(claim: candidate, epoch: epoch)
      return result == SQ_TRANSPORT_OK ? .snapshot(snapshot, ticket) : .refused(result)
    }
  }

  // Assignment, rate and Play/Pause/Seek changes go through this barrier before the
  // native operation. The old gesture may finish only on its original assignment.
  // The operation may return .parked while waiting for a callback receipt, then a
  // later operation updates the lane with a fresh ticket and the accepted state.
  func reconfigure(_ ticket: Ticket, _ change: (FLX4SignedTransportDriver) -> Update) -> Transition {
    lane.sync {
      guard let driver, let claim, ticket == Ticket(claim: claim, epoch: epoch) else {
        return .stale
      }
      retireAssignment()
      leftTransaction = true
      let next = Ticket(claim: claim, epoch: epoch)
      flushTerminal(left)
      guard epoch == next.epoch else { return .stale }
      guard left.held == nil else { return .draining(next) }
      switch change(driver) {
      case .accepted(let accepted):
        guard !driverRevoked, accepted.owner == claim.owner, accept(accepted) else {
          return .rejectedAssignment(next)
        }
        lastAccepted = accepted
        left.assignment = accepted
        leftTransaction = false
        updateInbox()
      case .parked:
        leftTransaction = true
      case .relinquished:
        retireRight()
        right.held = nil
        self.driver = nil
        self.claim = nil
        lastAccepted = nil
        timer?.cancel()
        timer = nil
        inbox.useLegacy(true)
        return .updated(nil)
      }
      return .updated(next)
    }
  }

  // The low-rate endpoint calls these off Main. Busy/ACK retries must keep
  // the original admitted epoch, even if the claim is still the same.
  func withOwnedDriver<T>(
    claim expected: Claim, ticket: Ticket? = nil,
    _ body: (FLX4SignedTransportDriver) -> T
  ) -> T? {
    lane.sync {
      guard expected == claim, let driver,
        ticket == nil || ticket == Ticket(claim: expected, epoch: epoch) else { return nil }
      return body(driver)
    }
  }

  enum PrimaryCutover {
    case admitted
    case ready(Assignment)
  }

  // The commit and the left-input cutoff share this owner turn. Unlike an
  // ordinary multi-step A operation, the replacement must not suspend B.
  func withPrimaryCutover<T>(claim expected: Claim,
                            _ body: () throws -> (T, PrimaryCutover?)) rethrows -> T? {
    try lane.sync {
      guard expected == claim, driver != nil, !driverRevoked else { return nil }
      let (result, update) = try body()
      switch update {
      case .admitted:
        // Native admits replacement only without an active A top/rim. Do not
        // flush any old terminal or reinterpret an old packet on the new file.
        inbox.setPrimaryPublication(false)
        retireAssignment()
        left.held = nil
      case .ready(let accepted):
        precondition(accepted.owner == expected.owner && accept(accepted))
        lastAccepted = accepted
        left.assignment = accepted
        updateInbox()
        // A discrete edge captured while no A was accepted cannot be
        // delivered to a consumer after the new assignment is published.
        inbox.setPrimaryPublication(true)
      case nil: break
      }
      return result
    }
  }

  // The driver invokes the barrier only after checking the exact B request's
  // source/generation. Wrong or stale channel requests cannot cancel its peer.
  func withDeckBDriver<T>(claim expected: Claim, retiringStrip: Bool = false,
                           _ body: (_ fence: () -> Bool) -> T) -> T? {
    lane.sync {
      guard expected == claim, driver != nil, !driverRevoked else { return nil }
      let result = body {
        // The driver calls this only after validating the exact B request.
        if retiringStrip { inbox.retireMixerStrips(onlyB: true) }
        retireRight()
        flushTerminal(right)
        return right.held == nil
      }
      if !leftTransaction { refreshRight() }
      return result
    }
  }

  @discardableResult
  func parkOwnedDriver(_ expected: Claim, flushGestures: Bool = true, allowPark: () -> Bool = { true }) -> Bool {
    lane.sync {
      guard expected == claim, allowPark() else { return false }
      rightParked = true
      inbox.retireMixerStrips()
      if flushGestures {
        retireBoth()
      } else {
        retireAssignment()
        retireRight()
        left.held = nil
        right.held = nil
        driverRevoked = true
      }
      return true
    }
  }

  // A concrete close gates the callback and drains its storage; it does not
  // require a gesture callback that a failed HAL might never deliver.
  func closeOwnedDriver(
    _ expected: Claim, releasing: Bool, _ drain: (FLX4SignedTransportDriver) -> Bool
  ) -> Bool {
    lane.sync {
      guard expected == claim, let driver else { return false }
      rightParked = true
      inbox.retireMixerStrips()
      retireAssignment()
      retireRight()
      left.held = nil
      right.held = nil
      driverRevoked = true
      guard drain(driver) else { return false }
      if releasing {
        self.driver = nil
        claim = nil
        lastAccepted = nil
        timer?.cancel()
        timer = nil
        inbox.useLegacy(!closed)
      }
      return true
    }
  }

  // Called in the same withOwnedDriver turn that observed the exact automatic
  // A Play receipt. Only playback intent changes; keep the route, epoch and
  // any captured gesture on the already accepted attachment.
  func acknowledgeAutomaticPrimaryPlay(_ accepted: Assignment) {
    dispatchPrecondition(condition: .onQueue(lane))
    guard !driverRevoked, !leftTransaction, accepted.owner == claim?.owner,
      accepted.playback == .playing, lastAccepted?.generation == accepted.generation,
      accept(accepted) else { return }
    lastAccepted = accepted
    if left.assignment != nil { left.assignment = accepted }
  }

  // Do not retire an in-flight ordinary command or revive input after a
  // lifecycle change just because a passive poll observes EOF.
  func endedOwnedPlayback(_ expected: Claim) {
    lane.sync {
      guard expected == claim, let a = left.assignment, a.playback == .playing else { return }
      if left.held?.top == false { left.held?.terminal = .rimReturn }
      if left.motion?.kind == .rim { left.motion = nil }
      let paused = Assignment(owner: a.owner, source: a.source, generation: a.generation,
        sourceRateHz: a.sourceRateHz, baseSpeed: a.baseSpeed, playback: .paused)
      lastAccepted = paused
      left.assignment = paused
    }
  }

  func setForeground(_ active: Bool) {
    let request = inbox.requestForeground(active, notBefore: clock())
    lane.sync { changeForeground(active, request: request) }
  }

  func setForegroundAsync(_ active: Bool) {
    let request = inbox.requestForeground(active, notBefore: clock())
    lane.async { [self] in changeForeground(active, request: request) }
  }

  private func changeForeground(_ active: Bool, request: UUID) {
    guard !closed else { return }
    if active != foreground {
      foreground = active
      retireInputGestures()
    }
    inbox.settleForeground(active, request: request)
  }

  // Cut capture on Main. Acknowledge on the owner lane after any in-progress
  // submission, not after its audio callback receipt. A final admission check
  // that raced the cut cannot put a new command past this acknowledgement.
  func setRoutedInput(_ active: Bool, acknowledged: @escaping () -> Void = {}) {
    dispatchPrecondition(condition: .onQueue(.main))
    let request = inbox.requestRoute(notBefore: clock())
    lane.async { [self] in
      defer { acknowledged() }
      guard !closed else { return }
      retireInputGestures()
      driver?.retirePreparedHotCues()
      inbox.settleRoute(active, request: request, notBefore: clock())
    }
  }

  struct DesktopTempoRoute: Equatable {
    fileprivate let request: UUID
  }

  // Capture before the staging hop, without waiting for the native owner.
  func captureDesktopTempoRoute() -> DesktopTempoRoute? { inbox.desktopTempoRoute }

  #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
  var beforeEntranceLockForTest: (() -> Void)?
  #endif
  // No MIDI binding or AppKit focus is needed for an on-screen fader.
  func withEntrance(_ route: DesktopTempoRoute?, submit: () -> sq_transport_result) -> sq_transport_result? {
    #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
    beforeEntranceLockForTest?()
    #endif
    return inbox.withEntrance(route, submit: submit)
  }

  func admitsDesktopTempo(_ route: DesktopTempoRoute) -> Bool {
    dispatchPrecondition(condition: .onQueue(lane))
    return inbox.desktopTempoRoute == route
  }

  // An input lifetime must not supersede an in-flight transport command. Cut
  // capture immediately, and let the signed lane retire gestures, not claims.
  func setBinding(_ generation: UUID?) {
    inbox.requestBinding(generation)
    lane.sync { changeBinding(generation) }
  }

  func setBindingFromAppKit(_ generation: UUID?) {
    inbox.requestBinding(generation)
    lane.async { [self] in changeBinding(generation) }
  }

  private func changeBinding(_ generation: UUID?) {
    guard !closed, generation != binding else { return }
    binding = generation
    retireInputGestures()
  }

  func shutdown() {
    lane.sync {
      guard !closed else { return }
      closed = true
      binding = nil
      retireAssignment()
      retireRight()
      inbox.useLegacy(false)
      jogWake?.cancel()
      timer?.cancel()
      timer = nil
      if !driverRevoked { driver?.revokeJogDriver(failure: nil) }
      driver = nil
      claim = nil
      left.held = nil
      right.held = nil
    }
  }

  // Called inside the existing CoreMIDI input block. The borrowed list is never
  // retained. This bounded mailbox never calls the driver, Main or an FFI hop.
  func capture(_ packets: UnsafePointer<MIDIPacketList>, binding: UUID,
               openedAt: MIDITimeStamp, projectRaw: Bool = true) -> LegacyBatch? {
    let captured = inbox.capture(packets, binding: binding, openedAt: openedAt, now: clock(), projectRaw: projectRaw)
    // One merged wake regardless of input rate. Submit still occurs only on
    // the serial owner; the periodic drain handles BUSY and owed terminals.
    if captured.ownerPending { jogWake?.or(data: 1) }
    return captured.raw
  }

  func mayPublish(_ batch: LegacyBatch) -> Bool { inbox.mayPublish(batch) }

  func messagesForPublication(_ batch: LegacyBatch) -> [FLX4MIDIMessage] { inbox.messagesForPublication(batch) }

  // Called only on the FLX4 owner lane by signed mixer discovery, using the
  // actual callback-acknowledged assignment keys. No driver read in capture.
  func registerMixerStrips(visit: Int64, a: FLX4MixerStripKey, b: FLX4MixerStripKey?) -> Bool {
    dispatchPrecondition(condition: .onQueue(lane))
    guard claim != nil, !driverRevoked, !rightParked else { return false }
    return inbox.registerMixerStrips(visit: visit, a: a, b: b, notBefore: clock())
  }

  // The lease's Flutter visit takes at most one intent and returns its ID on
  // the incumbent command. Checking at native submit also fences the time
  // an intent spent waiting in Flutter or behind another native receipt.
  func pollBasicInput(visit: Int64, a: FLX4MixerStripKey?, b: FLX4MixerStripKey?,
                      nativeCrossfader: Bool = false, pflInput: Bool = false) -> BasicIntent? {
    dispatchPrecondition(condition: .onQueue(lane))
    guard claim != nil, !driverRevoked, !rightParked else { return nil }
    return inbox.pollBasicInput(visit: visit, a: a, b: b, nativeCrossfader: nativeCrossfader, pflInput: pflInput)
  }

  func pollBrowse(visit: Int64, revision: Int64) -> [String: Any]? {
    dispatchPrecondition(condition: .onQueue(lane))
    guard claim != nil, !driverRevoked, !rightParked else { return nil }
    return inbox.pollBrowse(visit: visit, revision: revision)
  }

  func hasPhysicalCrossfaderVisit(_ visit: Int64) -> Bool {
    dispatchPrecondition(condition: .onQueue(lane))
    return inbox.hasPhysicalCrossfaderVisit(visit)
  }

  func admitsBasicInput(_ id: UUID, slot: BasicSlot, a: FLX4MixerStripKey? = nil,
                       b: FLX4MixerStripKey? = nil, value: Double? = nil, strip: StripControl? = nil, pfl: Bool = false, hotCue: Bool = false,
                        preparedHotCue: Bool = false, loop: String? = nil, traversal: Int64? = nil) -> Bool {
    dispatchPrecondition(condition: .onQueue(lane))
    return inbox.admitsBasicInput(id, slot: slot, a: a, b: b, value: value, strip: strip, pfl: pfl, hotCue: hotCue, loop: loop, traversal: traversal, preparedHotCue: preparedHotCue)
  }

  func registerLoop(_ slot: BasicSlot, key: FLX4MixerStripKey, traversal: Int64, markSequence: Int64, four: String) {
    dispatchPrecondition(condition: .onQueue(lane))
    inbox.registerLoop(slot, key: key, traversal: traversal, markSequence: markSequence, four: four, now: clock())
  }

  func retireLoop(_ slot: BasicSlot) {
    dispatchPrecondition(condition: .onQueue(lane))
    inbox.retireLoop(slot)
  }

  func registerTransportCue(_ slot: BasicSlot, key: FLX4MixerStripKey, traversal: Int64) {
    inbox.registerTransportCue(slot, key: key, traversal: traversal, now: clock())
  }
  var transportCueContacts: [String: String] { inbox.transportCueContacts }
  func withCuePress(_ input: UUID?, _ id: UUID?, slot: BasicSlot, key: FLX4MixerStripKey, traversal: Int64,
                    submit: () -> sq_transport_result) -> sq_transport_result? {
    inbox.withCuePress(input, id, slot: slot, key: key, traversal: traversal, submit: submit)
  }

  var cutoffRoute: UUID { inbox.cutoffRoute }
  func checkCueCutoff(_ route: UUID, until: DispatchTime, reserving: Bool, sequence: UInt64, desktopPending: (UUID) -> Bool, matches: (BasicSlot, FLX4MixerStripKey, Int64) -> Bool) -> Cutoff {
    dispatchPrecondition(condition: .onQueue(lane))
    return inbox.checkCueCutoff(route, until: until, reserving: reserving, sequence: sequence, desktopPending: desktopPending, matches: matches)
  }
  var hotCueInputEpoch: UUID? { inbox.routedHotCueEpoch }

  func finishBasicInput(_ id: UUID) {
    dispatchPrecondition(condition: .onQueue(lane))
    inbox.finishBasicInput(id)
  }

  // CoreMIDI topology callback can cut off a known port before AppKit handles
  // its notification. The lane still owns cancellation and terminal retries.
  func invalidateInput(_ generation: UUID) { inbox.invalidate(generation) }

  // The deterministic test pump and the actual DispatchSourceTimer share drain().
  func service() { lane.sync { drain() } }

  private func startTimer() {
    guard automatic else { return }
    let timer = DispatchSource.makeTimerSource(queue: lane)
    timer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
    timer.setEventHandler { [weak self] in self?.drain() }
    self.timer = timer
    timer.resume()
  }

  private func updateInbox() {
    let generation = foreground && binding != nil ? left.assignment?.generation : nil
    primaryRimKey = nil
    inbox.configure(binding: binding, generation: generation, notBefore: clock())
    refreshPrimaryRim()
  }

  // Publication is on the same owner lane as seeks and performance jumps. The
  // packet callback reads this key, never a native snapshot. Keep the old key
  // during an unacknowledged jump so old or in-flight detents cannot acquire it.
  func refreshPrimaryRim() {
    dispatchPrecondition(condition: .onQueue(lane))
    guard let current = left.assignment, current.playback == .paused, foreground,
      binding != nil, let driver, !driverRevoked else { return }
    var read = sq_transport_snapshot_v1()
    guard driver.readTransport(owner: current.owner, into: &read) == SQ_TRANSPORT_OK,
      read.owner == current.owner, read.source_id == current.source, read.generation == current.generation,
      read.output_stream_epoch != 0, read.traversal_revision != 0,
      read.completed_structural_sequence >= read.traversal_revision,
      read.playing == 0 || read.top_gesture != 0 else { return }
    let key = FLX4TraversalKey(owner: current.owner, source: current.source, generation: current.generation,
      outputEpoch: read.output_stream_epoch, traversal: read.traversal_revision)
    if let old = primaryRimKey, old.outputEpoch == key.outputEpoch, old.traversal > key.traversal { return }
    publishPrimaryRim(key)
  }

  private func publishPrimaryRim(_ key: FLX4TraversalKey) {
    guard primaryRimKey != key else { return }
    primaryRimKey = key
    inbox.setRimKey(key, right: false, notBefore: clock())
  }

  private func accept(_ next: Assignment) -> Bool {
    guard next.isValid else { return false }
    guard let previous = lastAccepted else { return true }
    guard previous.owner == next.owner else { return false }
    if next.generation > previous.generation { return true }
    // Seek/Play/Pause can acknowledge the same attachment, but may not change
    // the parameters established by its accepted PCM attach.
    return next.generation == previous.generation && next.source == previous.source &&
      next.baseSpeed == previous.baseSpeed && next.sourceRateHz == previous.sourceRateHz
  }

  private func retireAssignment() {
    epoch = UUID()
    left.retire()
    updateInbox()
  }

  private func retireRight() {
    rightInput = nil
    right.retire()
    inbox.configureRight(generation: nil, top: false, rimKey: nil, notBefore: clock())
  }

  private func retireBoth() {
    retireAssignment()
    retireRight()
    flushTerminal(left)
    flushTerminal(right)
  }

  private func retireInputGestures() {
    // Preserve the last ACKed A assignment (or its parked state). A fresh
    // port/focus can use it without a second Play or a new transport ticket.
    left.retireGesture()
    updateInbox()
    retireRight()
    flushTerminal(left)
    flushTerminal(right)
  }

  private func refreshRight() {
    let next = foreground && inbox.isRouted && (binding != nil || right.pointer != nil) && !rightParked && !driverRevoked
      ? driver?.deckBInput() : nil
    if next?.anchor != rightInput?.anchor {
      retireRight()
    }
    guard let next, right.held?.terminal == nil else { return }
    if rightInput == nil || rightInput?.topEnabled != next.topEnabled {
      inbox.configureRight(generation: next.assignment.generation, top: next.topEnabled,
        rimKey: next.anchor, notBefore: clock())
    }
    if next.assignment.playback == .paused, right.held?.top == false {
      right.held?.terminal = .rimReturn
      right.motion = nil
    }
    rightInput = next
    right.assignment = next.assignment
    right.lastGesture = max(right.lastGesture, next.lastGesture)
  }

  private func drain() {
    // Reconcile before extracting packets: replacing authority clears the old
    // mailbox, so an already-captured batch cannot be interpreted on its successor.
    if !leftTransaction {
      refreshPrimaryRim()
      refreshRight()
    }
    let (a, b, revoked) = inbox.take()
    if let revoked, revoked == binding {
      binding = nil
      retireInputGestures()
      return
    }
    drain(left, a)
    // Do not interleave new B commands into the incumbent multi-step A wire
    // transaction. Consume B's edges and keep the latest bounded target so
    // a release cannot disappear, but only service its owed terminal here.
    drain(right, b, suspended: leftTransaction)
    // Jog (including owed release) gets this turn first. One latest target,
    // no packet queue and no synchronous call from CoreMIDI or the audio thread.
    guard !leftTransaction, !rightParked, !driverRevoked, let driver,
      let motion = inbox.physicalCrossfader() else { return }
    if driver.submitPhysicalCrossfader(motion, admit: {
      self.inbox.physicalCrossfader()?.id == motion.id
    }) {
      inbox.finishPhysicalCrossfader(motion.id)
    }
  }

  private func drain(_ deck: GestureLane, _ batch: [Intent], suspended: Bool = false) {
    if let pointer = deck.pointer {
      // Physical contact wins. Consume its edges below only after detaching
      // the pointer, so neither a Move nor a delayed Up can borrow its lease.
      let collision = batch.contains { $0.kind != .tempo }
      let now = nanos(clock())
      if collision || now >= pointer.until || !admitsPointer(deck, pointer) {
        finishPointer(deck, cancel: true)
      } else {
        for intent in batch where intent.kind == .tempo { deck.tempo = intent }
        if let held = deck.held, let stop = held.motionUntil, now >= stop {
          if !held.top {
            // Idle ends this bend, not the mouse contact. A new bend needs
            // a new gesture after this exact Return clears the FIFO.
            deck.held?.terminal = .rimReturn
            flushTerminal(deck)
          } else if send(.move, to: held, deck: deck, order: held.order + 1) == .accepted {
            deck.held?.order += 1
            deck.held?.motionUntil = nil
          }
        }
        return
      }
    }
    for intent in batch {
      switch intent.kind {
      case .down:
        deck.wantsTop = true
        deck.downTime = intent.time
        deck.motion = nil
        if deck.held?.top == false { deck.held?.terminal = .rimReturn }
      case .up, .cancel:
        deck.wantsTop = false
        deck.downTime = nil
        deck.motion = nil
        if let gesture = deck.held, gesture.terminal == nil {
          if gesture.top { deck.held?.terminal = intent.kind == .up ? .end : .cancel }
          else if intent.kind == .cancel { deck.held?.terminal = .rimReturn }
        }
      case .top:
        if deck.wantsTop { deck.motion = intent }
      case .rim:
        if !deck.wantsTop, deck.assignment != nil {
          deck.motion = deck.motion.map { $0.coalescingRim(intent) } ?? intent
        }
      case .tempo:
        deck.tempo = intent
      }
    }
    if deck.held?.terminal != nil { flushTerminal(deck); return }
    if suspended {
      // Pending detents cannot renew a bend while new commands are suspended.
      if let gesture = deck.held, !gesture.top, let until = gesture.motionUntil, nanos(clock()) >= until {
        deck.held?.terminal = .rimReturn
        flushTerminal(deck)
      }
      return
    }
    guard let assignment = deck.assignment else { return }
    let now = nanos(clock())
    if let latest = deck.motion, now >= deadline(for: latest) { deck.motion = nil }
    if deck.right {
      if let target = deck.tempo, now - min(now, target.time) >= Self.rightTempoIdleNs {
        deck.tempo = nil
      }
      // Busy can hold a Begin, but it cannot turn an old finger-down into a
      // fresh grab. The mailbox still waits for the real edge up.
      if deck.held?.top != true, let down = deck.downTime,
        now - min(now, down) >= Self.rimIdleNs {
        deck.wantsTop = false
        deck.downTime = nil
        deck.motion = nil
      }
    }

    if deck.wantsTop {
      if let gesture = deck.held {
        if let latest = deck.motion, latest.kind == .top {
          if send(.move, to: gesture, deck: deck, order: gesture.order + 1,
                  time: latest.time, value: latest.value) == .accepted {
            deck.held?.order += 1
            deck.held?.motionUntil = latest.time + Self.topStopNs
            deck.motion = nil
          }
        } else if let until = gesture.motionUntil, now >= until {
          // Synthetic stationary target: no packet timestamp is fabricated.
          if send(.move, to: gesture, deck: deck, order: gesture.order + 1) == .accepted {
            deck.held?.order += 1
            deck.held?.motionUntil = nil
          }
        }
      } else {
        start(.begin, deck: deck, on: assignment, value: 0, until: nil)
      }
    } else if let latest = deck.motion, latest.kind == .rim {
      if assignment.playback == .paused {
        if deck.held == nil { navigatePausedRim(latest, on: assignment, deck: deck) }
        return
      }
      let value = min(4, max(0.25, assignment.baseSpeed * (1 + latest.value)))
      if let gesture = deck.held {
        if send(.rim, to: gesture, deck: deck, order: gesture.order + 1, value: value) == .accepted {
          deck.held?.order += 1
          deck.held?.motionUntil = deadline(for: latest)
          deck.motion = nil
        }
      } else if start(.rim, deck: deck, on: assignment, value: value, until: deadline(for: latest)) == .accepted {
        deck.motion = nil
      }
    } else if let gesture = deck.held, !gesture.top, let until = gesture.motionUntil, now >= until {
      deck.held?.terminal = .rimReturn
      flushTerminal(deck)
    } else if deck.held == nil, let target = deck.tempo {
      applyTempo(target, to: assignment, deck: deck)
    }
  }

  private func navigatePausedRim(_ target: Intent, on assignment: Assignment, deck: GestureLane) {
    guard let rim = target.rim, let anchor = rim.key,
      anchor == (deck.right ? rightInput?.anchor : primaryRimKey),
      nanos(clock()) < rim.started + Self.rimIdleNs else { deck.motion = nil; return }
    guard let driver, let binding, inbox.isCurrent(binding, right: deck.right) else { return }
    let receipt = driver.navigatePausedRim(assignment, anchor: anchor, right: deck.right, detents: rim.runs) {
      nanos(clock()) < rim.started + Self.rimIdleNs && inbox.isCurrent(binding, right: deck.right)
    }
    if receipt.result == SQ_TRANSPORT_BUSY { return }
    deck.motion = nil
    if receipt.result == SQ_TRANSPORT_OK, receipt.sequence != 0 {
      var successor = anchor
      successor.traversal = receipt.sequence
      if deck.right {
        rightInput?.anchor = successor
        inbox.setRimKey(successor, right: true, notBefore: clock())
      } else {
        publishPrimaryRim(successor)
      }
    }
  }

  private func applyTempo(_ target: Intent, to current: Assignment, deck: GestureLane) {
    guard let driver, let binding, inbox.isCurrent(binding, right: deck.right) else { return }
    let speed = target.value
    if speed == current.baseSpeed { deck.tempo = nil; return }
    let command = sq_transport_command_v1(source_id: current.source, generation: current.generation,
      gesture: 0, event_order: 0, event_time_ns: 0, value: speed,
      operation: UInt32(SQ_TRANSPORT_SET_BASE_SPEED), reserved: 0)
    let result: sq_transport_result
    if deck.right {
      guard let anchor = rightInput?.anchor else { return }
      result = driver.submitDeckBJog(anchor, command: command) {
        let now = nanos(clock())
        return now - min(now, target.time) < Self.rightTempoIdleNs && inbox.isCurrent(binding, right: true)
      }.result
    } else {
      result = driver.submitJog(owner: current.owner, command: command) {
        inbox.isCurrent(binding, right: false)
      }
    }
    if result == SQ_TRANSPORT_BUSY { return }
    deck.tempo = nil
    // The driver serializes controls behind the callback's structural receipt.
    // Keep the accepted base coherent for the next rim/transport command.
    guard result == SQ_TRANSPORT_OK else { return }
    let updated = Assignment(owner: current.owner, source: current.source, generation: current.generation,
      sourceRateHz: current.sourceRateHz, baseSpeed: speed, playback: current.playback)
    deck.assignment = updated
    if !deck.right { lastAccepted = updated }
  }

  // The desktop fader submitted through the same signed driver's FIFO, not
  // through CoreMIDI. Keep A's subsequent Play/rim publication on that base.
  func adoptDesktopTempo(_ updated: Assignment) {
    dispatchPrecondition(condition: .onQueue(lane))
    guard let previous = lastAccepted, previous.owner == updated.owner,
      previous.source == updated.source, previous.generation == updated.generation else { return }
    lastAccepted = updated
    if left.assignment != nil { left.assignment = updated }
  }

  struct PointerKey: Equatable {
    let start: FLX4TraversalKey
    let assignment, contact: UInt64
    let top, playing: Bool
  }

  enum PointerAction: String { case begin, turn, contact, end, cancel }
  private struct PointerContact {
    let key: PointerKey
    let epoch: UUID
    var anchor: FLX4TraversalKey
    var until: UInt64
  }

  private func admitsPointer(_ deck: GestureLane, _ pointer: PointerContact) -> Bool {
    nanos(clock()) < pointer.until && inbox.admitsPointer(pointer.epoch, onRight: deck.right)
  }

  private func finishPointer(_ deck: GestureLane, cancel: Bool) {
    deck.pointer = nil
    if let held = deck.held {
      deck.held?.terminal = held.top ? (cancel ? .cancel : .end) : .rimReturn
      flushTerminal(deck) // BUSY leaves the exact terminal on the shared retry lane.
    }
  }

  // Called only under withOwnedDriver. The pointer never becomes a MIDI
  // packet. It borrows the same gesture counter, terminal and signed driver.
  func desktopJog(_ key: PointerKey, right useRight: Bool, action: PointerAction,
                  epoch: UUID?, at stamp: UInt64, value: Double, sample: sq_transport_snapshot_v1?,
                  beginSequence: () -> UInt64) -> [String: Any] {
    dispatchPrecondition(condition: .onQueue(lane))
    let deck = useRight ? right : left
    let no = ["status": "refused"], busy = ["status": "pending"]
    let now = nanos(clock())
    if action == .end || action == .cancel {
      guard deck.pointer?.key == key else {
        if deck.pointer == nil { spendJogAttempt(key, right: useRight) }
        return no
      }
      finishPointer(deck, cancel: action == .cancel)
      return ["status": "released"]
    }
    guard let epoch, let driver, !driverRevoked, !leftTransaction,
      !(useRight && rightParked), now >= stamp, now - stamp < Self.rimIdleNs,
      inbox.admitsPointer(epoch, onRight: useRight), let t = sample else { return no }
    guard t.completed_structural_sequence >= t.accepted_structural_sequence else { return busy }
    if action == .begin {
      guard deck.pointer == nil, key.contact > deck.lastPointer, !deck.wantsTop,
        deck.attempt?.key == key, deck.attempt?.epoch == epoch,
        deck.held == nil, deck.motion == nil, t.top_gesture == 0, t.rim_gesture == 0,
        t.traversal_revision == key.start.traversal, (t.playing != 0) == key.playing else { return no }
      if useRight {
        guard let input = driver.deckBInput(), input.anchor == key.start,
          !key.top || input.topEnabled else { return no }
        rightInput = input
        deck.assignment = input.assignment
        deck.lastGesture = max(deck.lastGesture, input.lastGesture)
      }
      guard let a = deck.assignment, a.source == key.start.source, a.generation == key.start.generation,
        (a.playback == .playing) == key.playing else { return no }
      deck.pointer = PointerContact(key: key, epoch: epoch, anchor: key.start, until: stamp + 750_000_000)
      if key.top {
        let result = start(.begin, deck: deck, on: a, value: 0, until: nil)
        if result != .accepted {
          deck.pointer = nil
          if useRight && result == .busy { return busy }
          return no
        }
        deck.pointer?.anchor.traversal = useRight ? rightInput!.anchor.traversal : beginSequence()
      }
    } else {
      guard let pointer = deck.pointer, pointer.key == key, pointer.epoch == epoch,
        admitsPointer(deck, pointer), let a = deck.assignment else { return no }
      guard t.traversal_revision == pointer.anchor.traversal else {
        if t.completed_structural_sequence < pointer.anchor.traversal { return busy }
        finishPointer(deck, cancel: true); return no
      }
      if action == .contact {
        // A sub-detent arc renews only this paused rim, never a seek or rate.
        guard !key.top, !key.playing, t.playing == 0, t.top_gesture == 0, t.rim_gesture == 0 else { return no }
      } else if key.top {
        guard let held = deck.held, t.top_gesture == held.id else { return no }
        guard send(.move, to: held, deck: deck, order: held.order + 1, time: stamp, value: value) == .accepted else { return busy }
        deck.held?.order += 1
        deck.held?.motionUntil = stamp + Self.topStopNs
      } else if key.playing {
        guard t.playing != 0 else { finishPointer(deck, cancel: true); return no }
        let speed = min(4, max(0.25, a.baseSpeed * (1 + value)))
        if let held = deck.held {
          guard held.terminal == nil,
            send(.rim, to: held, deck: deck, order: held.order + 1, value: speed) == .accepted else { return busy }
          deck.held?.order += 1
          deck.held?.motionUntil = stamp + Self.rimIdleNs
        } else if start(.rim, deck: deck, on: a, value: speed, until: stamp + Self.rimIdleNs) != .accepted { return busy }
      } else {
        let turn = driver.navigatePausedRim(a, anchor: pointer.anchor, right: useRight, detents: [Int(value)]) {
          admitsPointer(deck, pointer)
        }
        if turn.result == SQ_TRANSPORT_BUSY { return busy }
        guard turn.result == SQ_TRANSPORT_OK else { return no }
        if turn.sequence != 0 {
          deck.pointer?.anchor.traversal = turn.sequence
          if useRight {
            rightInput?.anchor.traversal = turn.sequence
            inbox.setRimKey(rightInput?.anchor, right: true, notBefore: clock())
          } else if let anchor = deck.pointer?.anchor { publishPrimaryRim(anchor) }
        }
      }
      deck.pointer?.until = stamp + 750_000_000
    }
    guard let anchor = deck.pointer?.anchor else { return no }
    return ["status": "accepted", "acceptedTraversal": Int64(clamping: anchor.traversal)]
  }

  // Reserve the full key before preflight. BUSY may retry this contact on
  // the same route; admission, definitive refusal or its terminal spends it.
  func recordJogAttempt(_ key: PointerKey, right useRight: Bool, action: PointerAction, epoch: UUID?) -> Bool {
    dispatchPrecondition(condition: .onQueue(lane))
    let deck = useRight ? right : left
    guard deck.pointer == nil, key.contact > deck.lastPointer else { return false }
    if let prior = deck.attempt {
      if prior.key == key { return action == .begin && prior.epoch == epoch }
      guard key.contact > prior.key.contact else { return false }
      // A hardware hold can outlive a missing Begin. Reserve its Cancel
      // independently, but never overwrite a desktop receipt still owed.
      if !useRight, !prior.published, prior.key.assignment == key.assignment,
        prior.key.start.outputEpoch == key.start.outputEpoch { return false }
    }
    deck.attempt = (key, epoch, false)
    return true
  }

  func spendJogAttempt(_ key: PointerKey, right useRight: Bool) {
    dispatchPrecondition(condition: .onQueue(lane))
    let deck = useRight ? right : left
    guard deck.attempt?.key == key else { return }
    deck.lastPointer = key.contact
  }

  var deckBPointerActive: Bool {
    dispatchPrecondition(condition: .onQueue(lane))
    return right.pointer != nil
  }

  var primaryJogIdle: Bool {
    dispatchPrecondition(condition: .onQueue(lane))
    return left.pointer == nil && left.held == nil
  }

  func publishRetiredPrimaryJog(_ t: sq_transport_snapshot_v1, assignment: UInt64) -> Int64? {
    guard primaryJogIdle, let key = left.attempt?.key, key.contact == left.lastPointer,
      key.assignment == assignment, key.start.outputEpoch == t.output_stream_epoch,
      key.start.source == t.source_id, key.start.generation == t.generation else { return nil }
    left.attempt?.published = true
    return Int64(key.contact)
  }

  var pointerTime: UInt64 { nanos(clock()) }

  private func deadline(for intent: Intent) -> UInt64 {
    intent.time + (intent.kind == .top ? Self.topIdleNs : Self.rimIdleNs)
  }

  private enum GestureResult { case accepted, busy, refused }

  @discardableResult
  private func start(_ op: Op, deck: GestureLane, on assignment: Assignment, value: Double, until: UInt64?) -> GestureResult {
    guard deck.lastGesture < UInt64.max else { return .refused }
    var gesture = Held(assignment: assignment, id: deck.lastGesture + 1, top: op == .begin,
                       anchor: deck.right ? rightInput?.anchor : nil, motionUntil: until)
    let result = send(op, to: gesture, deck: deck, order: gesture.order, value: value)
    guard result == .accepted else { return result }
    if deck.right { gesture.anchor = rightInput?.anchor }
    deck.lastGesture = gesture.id
    deck.held = gesture
    return .accepted
  }

  private func flushTerminal(_ deck: GestureLane) {
    guard let gesture = deck.held, let terminal = gesture.terminal else { return }
    if send(terminal, to: gesture, deck: deck, order: gesture.order + 1) == .accepted { deck.held = nil }
  }

  private func send(_ op: Op, to gesture: Held, deck: GestureLane, order: UInt64,
                    time: UInt64 = 0, value: Double = 0) -> GestureResult {
    guard let driver else { return .refused }
    let a = gesture.assignment
    let command = sq_transport_command_v1(source_id: a.source, generation: a.generation,
      gesture: gesture.id, event_order: order, event_time_ns: time, value: value,
      operation: op.wire, reserved: 0)
    let terminal = op == .end || op == .cancel || op == .rimReturn
    // Invalidation can clear the inbox after take() has handed us a batch.
    // Only a terminal may still use its captured lease after that cutoff.
    func admitted() -> Bool {
      if terminal { return true }
      if let pointer = deck.pointer { return admitsPointer(deck, pointer) }
      return binding.map { inbox.isCurrent($0, right: deck.right) } == true
    }
    guard admitted() else { return .refused }
    func refusedCueGrab(_ result: sq_transport_result) -> Bool {
      guard result == SQ_TRANSPORT_JOG_CUE_CONFLICT, op == .begin || op == .rim else { return false }
      // Inbox owns the down tombstone until Up. Drop this intent, not the lease.
      deck.wantsTop = false; deck.downTime = nil; deck.motion = nil
      return true
    }
    if deck.right {
      guard let anchor = gesture.anchor else { return .refused }
      guard terminal || rightInput?.anchor == anchor else { return .refused }
      let expires: UInt64?
      switch op {
      case .begin: expires = deck.downTime.map { $0 + Self.rimIdleNs }
      case .rim: expires = deck.motion.map(deadline)
      case .move: expires = time == 0 ? nil : time + Self.topIdleNs
      case .end, .cancel, .rimReturn: expires = nil
      }
      let receipt = driver.submitDeckBJog(anchor, command: command) {
        (expires.map { nanos(clock()) < $0 } ?? true) && admitted()
      }
      if receipt.result == SQ_TRANSPORT_OK {
        if op == .begin {
          rightInput?.anchor.traversal = receipt.sequence
          inbox.setRimKey(rightInput?.anchor, right: true, notBefore: clock())
        }
        return .accepted
      }
      if refusedCueGrab(receipt.result) { return .refused }
      if receipt.result == SQ_TRANSPORT_BUSY { return .busy }
      // B never revokes or submits to A. A definitive B refusal retires
      // the gesture and requires a physical release before a fresh grab.
      retireRight()
      // Only stale native custody proves there is no terminal left to send.
      if terminal || receipt.result == SQ_TRANSPORT_STALE_SOURCE ||
        receipt.result == SQ_TRANSPORT_STALE_GESTURE { deck.held = nil }
      return .refused
    }
    let result = driver.submitJog(owner: a.owner, command: command) {
      admitted()
    }
    if result == SQ_TRANSPORT_OK { return .accepted }
    if result == SQ_TRANSPORT_BUSY { return .busy }
    if refusedCueGrab(result) { return .refused }
    // A stale/invalid/bad-state response is not a cue to retry on the new source or
    // to go back to legacy playback. Fail closed and transfer drain to the driver.
    retireAssignment()
    retireRight()
    left.held = nil
    driverRevoked = true
    inbox.retireMixerStrips()
    driver.revokeJogDriver(failure: result)
    return .refused
  }

  static func hostNanos(_ ticks: MIDITimeStamp) -> UInt64 {
    let ratio = timebase
    let product = ticks.multipliedFullWidth(by: ratio.numerator)
    if product.high >= ratio.denominator { return .max }
    return ratio.denominator.dividingFullWidth(product).quotient
  }

  private static let timebase: (numerator: UInt64, denominator: UInt64) = {
    var info = mach_timebase_info_data_t()
    precondition(mach_timebase_info(&info) == KERN_SUCCESS && info.denom != 0)
    return (UInt64(info.numer), UInt64(info.denom))
  }()

  private struct RimDetents {
    let key: FLX4TraversalKey?
    let started: UInt64
    private(set) var runs: [Int] = []
    private var remaining = 24 // At most 480 ms of source movement per seek.

    init(key: FLX4TraversalKey?, started: UInt64) {
      self.key = key
      self.started = started
    }

    mutating func append(_ delta: Int) {
      let magnitude = min(remaining, abs(delta))
      guard magnitude != 0 else { return }
      remaining -= magnitude
      let signed = delta < 0 ? -magnitude : magnitude
      if let last = runs.last, (last < 0) == (signed < 0) { runs[runs.count - 1] += signed }
      else { runs.append(signed) }
    }
  }

  private struct Intent {
    enum Kind { case down, up, cancel, top, rim, tempo }
    let kind: Kind
    let time: UInt64  // Original packet time converted to host nanoseconds.
    var value: Double = 0
    var counts: Int = 0 // Same-tick top velocity counts, not paused navigation.
    var rim: RimDetents?

    func coalescingRim(_ next: Intent) -> Intent {
      guard var batch = rim, let incoming = next.rim, batch.key == incoming.key,
        next.time < batch.started + FLX4TransportControl.rimIdleNs else { return next }
      // The bend uses the latest rate. Paused navigation consumes each run in
      // wire order (including opposite runs at the source boundary), once.
      for delta in incoming.runs { batch.append(delta) }
      var result = next
      result.rim = batch
      return result
    }
  }

  private final class Inbox {
    private let lock: NSLock
    // Decisions about stored packets sample monotonic time under their lock.
    // An arrival that completed first must not look like a future packet.
    private let clock: () -> MIDITimeStamp
    private let nanos: (MIDITimeStamp) -> UInt64
    private var binding: UUID?
    private var requestedBinding: UUID?
    private var invalidated: UUID?
    private var legacy = true
    private var legacyEpoch = UUID()
    private var primaryEpoch = UUID()
    private var publishesPrimary = true
    private var rekeyedPrimary = false
    private var foregroundRequest = UUID()
    private var inputForeground = false
    private var routeRequest = UUID()
    private var inputRouted = false
    // Contact edges follow the request; new offers must also postdate settlement.
    private var routeContactSince: MIDITimeStamp = 0
    private var routeSince: MIDITimeStamp = 0
    private let left = Mailbox()
    private let right = Mailbox()
    private typealias DiscreteOwner = (generation: UInt64, notBefore: MIDITimeStamp)
    private var leftDiscreteOwner: DiscreteOwner?, rightDiscreteOwner: DiscreteOwner?
    private var stripVisit: Int64 = 0
    private var stripA: FLX4MixerStripStamp?, stripB: FLX4MixerStripStamp?
    private var stripStream = UUID()
    private var stripForegroundSince: MIDITimeStamp = 0
    // One latest intent per control, never a backlog of audible actions.
    private var basicVisit: Int64 = 0
    private var nativeCrossfader = false
    private var basicA: FLX4MixerStripStamp?, basicB: FLX4MixerStripStamp?
    private var basicPending: [BasicControl: BasicIntent] = [:]
    private var basicIssued: [BasicControl: BasicIntent] = [:]
    // Physical contacts survive a track/visit/focus cutoff until release.
    private var basicHeld: Set<BasicControl> = []
    private var basicEdgeTime: [BasicControl: MIDITimeStamp] = [:]
    private var basicAnalogTime: [BasicControl: MIDITimeStamp] = [:]
    private var discreteHeld: Set<DiscreteContact> = []
    private var discreteEdgeTime: [DiscreteContact: MIDITimeStamp] = [:]
    // At most one pending down per physical pad. Other basic controls retain
    // their existing coalescing policy and cannot spend a pad's authority.
    private var discretePending: [BasicIntent] = []
    private var discreteIssued: [DiscreteContact: BasicIntent] = [:]
    private struct BrowseTarget: Equatable {
      let revision: Int64
      let a: FLX4MixerStripStamp
      let b: FLX4MixerStripStamp?
    }
    private var browseTarget: BrowseTarget?
    private var browseSince: MIDITimeStamp = 0
    private var browsePending: (action: String, steps: Int, time: MIDITimeStamp)?
    private var browseHeld = Set<UInt8>()
    private var browseEdgeTime: [UInt8: MIDITimeStamp] = [:]
    private var hotCueEpoch = UUID()
    private var loopKeys: [BasicSlot: (key: FLX4MixerStripKey, traversal: Int64, markSequence: Int64, four: String, notBefore: MIDITimeStamp)] = [:]

    func retireLoop(_ slot: BasicSlot) {
      lock.lock(); defer { lock.unlock() }
      loopKeys.removeValue(forKey: slot)
    }

    func registerLoop(_ slot: BasicSlot, key: FLX4MixerStripKey, traversal: Int64, markSequence: Int64, four: String, now: MIDITimeStamp) {
      lock.lock(); defer { lock.unlock() }
      if let old = loopKeys[slot], old.key == key, old.traversal == traversal, old.markSequence == markSequence, old.four == four { return }
      loopKeys[slot] = (key, traversal, markSequence, four, now)
    }

    private var spentCue: [BasicSlot: UUID] = [:]
    private var cueKeys: [BasicSlot: (key: FLX4MixerStripKey, traversal: Int64, notBefore: MIDITimeStamp)] = [:]
    func registerTransportCue(_ slot: BasicSlot, key: FLX4MixerStripKey, traversal: Int64, now: MIDITimeStamp) {
      lock.lock(); defer { lock.unlock() }
      if let old = cueKeys[slot], old.key == key, old.traversal == traversal { return }
      cueKeys[slot] = (key, traversal, now)
    }
    func withEntrance(_ route: DesktopTempoRoute?, submit: () -> sq_transport_result) -> sq_transport_result? {
      lock.lock(); defer { lock.unlock() }
      guard inputRouted, route?.request == routeRequest, physicalCrossfaderLocked() == nil else { return nil }
      func blocks(_ intent: BasicIntent) -> Bool {
        if case .transportCue(let contact, _) = intent.action { return discreteHeld.contains(contact) }
        return false
      }
      guard !discretePending.contains(where: blocks), !discreteIssued.values.contains(where: blocks) else { return nil }
      return submit() // Same packet lock as down/up; no polling or native read under it.
    }
    var cutoffRoute: UUID { lock.lock(); defer { lock.unlock() }; return routeRequest }
    func checkCueCutoff(_ route: UUID, until: DispatchTime, reserving: Bool, sequence: UInt64, desktopPending: (UUID) -> Bool,
                          matches: (BasicSlot, FLX4MixerStripKey, Int64) -> Bool) -> Cutoff {
      lock.lock(); defer { lock.unlock() }
      guard route == routeRequest else { return .ineligible }
      let now = clock()
      func blocks(_ offer: BasicIntent, issued: Bool) -> Bool {
        guard case .transportCue(let contact, let rev) = offer.action, discreteHeld.contains(contact),
          let stamp = offer.a ?? offer.b, matches(contact.slot, stamp.key, rev) else { return false }
        // Undelivered offers expire at poll; an issued held CUE can still Commit.
        return basicCurrent(offer, now: now, maxAge: issued ? .max : 160_000_000)
      }
      let blocked = (inputRouted && inputForeground && !legacy && desktopPending(hotCueEpoch)) ||
        discretePending.contains(where: { blocks($0, issued: false) }) ||
        discreteIssued.values.contains(where: { blocks($0, issued: true) })
      let pending = reserving && !blocked && physicalCrossfaderLocked(at: now) != nil
      guard DispatchTime.now() < until else { return .ineligible }
      if blocked { return .cue(sequence) }
      // Linearization point: captureBasic can no longer stamp a new down. The
      // owner lane finishes parking before another poll can rearm either stamp.
      if reserving { basicA = nil; basicB = nil }
      return .ready(pendingCrossfader: pending)
    }
    var transportCueContacts: [String: String] {
      lock.lock(); defer { lock.unlock() }
      var held: [String: String] = [:]
      for (contact, offer) in discreteIssued where discreteHeld.contains(contact) {
        if case .transportCue = offer.action { held[contact.slot.rawValue] = offer.id.uuidString }
      }
      return held
    }
    // The same packet lock linearizes physical Up (and route retirement)
    // against the final nonblocking native admission, including staged Commit.
    func withCuePress(_ input: UUID?, _ id: UUID?, slot: BasicSlot, key: FLX4MixerStripKey, traversal: Int64,
                      submit: () -> sq_transport_result) -> sq_transport_result? {
      lock.lock(); defer { lock.unlock() }
      guard input == hotCueEpoch, !legacy, inputRouted, inputForeground else { return nil }
      if let id {
        let contact = DiscreteContact(slot: slot, note: 0x0c)
        guard spentCue[slot] != id, discreteHeld.contains(contact), let offer = discreteIssued[contact], offer.id == id,
          case .transportCue(_, let rev) = offer.action, rev == traversal,
          let stamp = offer.a ?? offer.b, stamp.key == key, stamp == (slot == .a ? basicA : basicB)
          else { return nil }
      }
      let result = submit()
      if let id, result == SQ_TRANSPORT_OK { spentCue[slot] = id }
      return result
    }

    func admitsPointer(_ epoch: UUID, onRight: Bool) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return inputForeground && inputRouted && !legacy && hotCueEpoch == epoch &&
        !(onRight ? right : left).physicalContact
    }

    var routedHotCueEpoch: UUID? {
      lock.lock()
      defer { lock.unlock() }
      return !legacy && inputRouted && inputForeground ? hotCueEpoch : nil
    }

    init(clock: @escaping () -> MIDITimeStamp, nanos: @escaping (MIDITimeStamp) -> UInt64, lock: NSLock) {
      self.clock = clock; self.nanos = nanos; self.lock = lock
    }

    var isRouted: Bool {
      lock.lock()
      defer { lock.unlock() }
      return inputRouted
    }

    var desktopTempoRoute: DesktopTempoRoute? {
      lock.lock()
      defer { lock.unlock() }
      return inputRouted ? DesktopTempoRoute(request: routeRequest) : nil
    }

    func requestRoute(notBefore: MIDITimeStamp) -> UUID {
      lock.lock()
      defer { lock.unlock() }
      routeRequest = UUID()
      inputRouted = false
      routeContactSince = notBefore
      routeSince = notBefore
      clearBasicInput() // Offers only; accepted driver operations own their receipts.
      left.suspend(notBefore: notBefore)
      right.suspend(notBefore: notBefore)
      return routeRequest
    }

    func settleRoute(_ active: Bool, request: UUID, notBefore: MIDITimeStamp) {
      lock.lock()
      defer { lock.unlock() }
      guard routeRequest == request else { return }
      if active { routeSince = notBefore }
      inputRouted = active
    }

    func requestForeground(_ active: Bool, notBefore: MIDITimeStamp) -> UUID {
      lock.lock()
      defer { lock.unlock() }
      foregroundRequest = UUID()
      stripStream = UUID()
      stripForegroundSince = notBefore
      clearBasicInput()
      if !active {
        inputForeground = false
        left.clear()
        right.clear()
      }
      return foregroundRequest
    }

    func settleForeground(_ active: Bool, request: UUID) {
      lock.lock()
      defer { lock.unlock() }
      if request == foregroundRequest { inputForeground = active }
    }

    func requestBinding(_ next: UUID?) {
      lock.lock()
      defer { lock.unlock() }
      guard next != requestedBinding else { return }
      requestedBinding = next
      // A new port never observed the predecessor’s physical downs. Keep
      // tombstones on same-binding route/focus/assignment changes only.
      browseHeld.removeAll(); browseEdgeTime.removeAll()
      basicHeld.removeAll(); basicEdgeTime.removeAll(); basicAnalogTime.removeAll()
      discreteHeld.removeAll(); discreteEdgeTime.removeAll()
      invalidated = nil
      legacyEpoch = UUID()
      clearBasicInput()
      left.clear()
      right.clear()
    }

    func configure(binding next: UUID?, generation: UInt64?, notBefore: MIDITimeStamp) {
      lock.lock()
      defer { lock.unlock() }
      let newBinding = next != binding
      if newBinding {
        legacyEpoch = UUID()
        rightDiscreteOwner = nil
        right.configure(armed: false, top: false, notBefore: notBefore, newBinding: true)
      }
      binding = next
      leftDiscreteOwner = generation.map { ($0, notBefore) }
      left.configure(armed: generation != nil, top: generation != nil, notBefore: notBefore, newBinding: newBinding)
    }

    func configureRight(generation: UInt64?, top: Bool, rimKey: FLX4TraversalKey?, notBefore: MIDITimeStamp) {
      lock.lock()
      defer { lock.unlock() }
      rightDiscreteOwner = generation.map { ($0, notBefore) }
      right.configure(armed: generation != nil, top: top, notBefore: notBefore, newBinding: false)
      right.setRimKey(rimKey, notBefore: notBefore)
    }

    func setRimKey(_ key: FLX4TraversalKey?, right useRight: Bool, notBefore: MIDITimeStamp) {
      lock.lock()
      defer { lock.unlock() }
      (useRight ? right : left).setRimKey(key, notBefore: notBefore)
    }

    func useLegacy(_ value: Bool) {
      lock.lock()
      defer { lock.unlock() }
      legacy = value
      legacyEpoch = UUID()
      stripVisit = 0
      stripA = nil
      stripB = nil
      publishesPrimary = true
      rekeyedPrimary = false
      basicVisit = 0
      nativeCrossfader = false
      basicA = nil
      basicB = nil
      clearBasicInput()
    }

    func registerMixerStrips(visit: Int64, a: FLX4MixerStripKey, b: FLX4MixerStripKey?,
                             notBefore: MIDITimeStamp) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      guard !legacy, publishesPrimary, visit > 0, visit >= stripVisit else { return false }
      func stamp(_ old: FLX4MixerStripStamp?, _ key: FLX4MixerStripKey) -> FLX4MixerStripStamp {
        if let old, old.visit == visit, old.key == key { return old }
        return .init(visit: visit, key: key, notBefore: notBefore, incarnation: UUID())
      }
      stripA = stamp(stripA, a)
      stripB = b.map { stamp(stripB, $0) }
      stripVisit = visit
      return true
    }

    func retireMixerStrips(onlyB: Bool = false) {
      lock.lock()
      defer { lock.unlock() }
      if !onlyB { stripA = nil }
      stripB = nil
      if !onlyB { basicA = nil }
      basicB = nil
    }

    func setPrimaryPublication(_ enabled: Bool) {
      lock.lock()
      primaryEpoch = UUID()
      publishesPrimary = enabled
      rekeyedPrimary = true
      if !enabled { stripA = nil; basicA = nil }
      lock.unlock()
    }

    private func clearBasicInput() {
      hotCueEpoch = UUID()
      spentCue.removeAll()
      browseTarget = nil
      browsePending = nil
      basicPending.removeAll()
      basicIssued.removeAll()
      discretePending.removeAll()
      discreteIssued.removeAll()
    }

    func pollBasicInput(visit: Int64, a: FLX4MixerStripKey?, b: FLX4MixerStripKey?,
                        nativeCrossfader: Bool, pflInput: Bool) -> BasicIntent? {
      lock.lock()
      defer { lock.unlock() }
      guard !legacy, inputRouted, visit >= basicVisit, visit > 0 else { return nil }
      let now = clock()
      if visit != basicVisit {
        basicVisit = visit
        self.nativeCrossfader = false
        clearBasicInput()
      }
      // No downgrade on a later read from the same visit. Switching to native
      // discards undelivered old offers rather than restamping them.
      if nativeCrossfader, !self.nativeCrossfader {
        self.nativeCrossfader = true
        basicPending.removeValue(forKey: .crossfader)
        basicIssued.removeValue(forKey: .crossfader)
      }
      func arm(_ previous: FLX4MixerStripStamp?, _ key: FLX4MixerStripKey?) -> FLX4MixerStripStamp? {
        guard let key else { return nil }
        if let previous, previous.visit == visit, previous.key == key { return previous }
        return .init(visit: visit, key: key, notBefore: now, incarnation: UUID())
      }
      basicA = arm(basicA, a)
      basicB = arm(basicB, b)
      // Each control owns its undelivered sample and last issued offer. An
      // unrelated poll cannot retire it while its own write is waiting.
      // Choose the oldest surviving basic sample or the head pad contact.
      var next: (key: BasicControl, intent: BasicIntent)?
      for control in BasicControl.allCases {
        if self.nativeCrossfader && control == .crossfader { continue }
        if !pflInput && (control == .pflA || control == .pflB) { basicPending.removeValue(forKey: control); continue }
        guard let candidate = basicPending[control] else { continue }
        if !basicCurrent(candidate, now: now) { basicPending.removeValue(forKey: control); continue }
        if let next, next.intent.time <= candidate.time { continue }
        next = (control, candidate)
      }
      while let pad = discretePending.first, !basicCurrent(pad, now: now) { discretePending.removeFirst() }
      if let pad = discretePending.first, let contact = pad.action.contact,
        next.map({ pad.time < $0.intent.time }) ?? true {
        discretePending.removeFirst()
        discreteIssued[contact] = pad
        return pad
      }
      guard let next else { return nil }
      basicPending.removeValue(forKey: next.key)
      basicIssued[next.key] = next.intent
      return next.intent
    }

    func hasPhysicalCrossfaderVisit(_ visit: Int64) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return nativeCrossfader && basicVisit == visit && inputRouted && inputForeground
    }

    func physicalCrossfader() -> FLX4PhysicalCrossfader? {
      lock.lock()
      defer { lock.unlock() }
      return physicalCrossfaderLocked()
    }

    private func physicalCrossfaderLocked(at now: MIDITimeStamp? = nil) -> FLX4PhysicalCrossfader? {
      guard nativeCrossfader, let input = basicPending[.crossfader] else { return nil }
      guard basicCurrent(input, now: now ?? clock()), let a = input.a, let b = input.b,
        a.visit == basicVisit, b.visit == basicVisit, let value = input.action.value else {
        basicPending.removeValue(forKey: .crossfader)
        return nil
      }
      return .init(id: input.id, visit: basicVisit, a: a.key, b: b.key, value: value)
    }

    func finishPhysicalCrossfader(_ id: UUID) {
      lock.lock()
      defer { lock.unlock() }
      // A newer packet may have arrived concurrently with the C call.
      if basicPending[.crossfader]?.id == id { basicPending.removeValue(forKey: .crossfader) }
    }

    func admitsBasicInput(_ id: UUID, slot: BasicSlot, a: FLX4MixerStripKey?, b: FLX4MixerStripKey?,
                         value: Double?, strip: StripControl?, pfl: Bool, hotCue: Bool, loop: String?, traversal: Int64?, preparedHotCue: Bool) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      let candidate: BasicIntent?
      if let loop {
        candidate = discreteIssued.values.first { input in
          guard case .manualLoop(_, let op, let rev, _) = input.action else { return false }
          return input.id == id && op == loop && rev == traversal
        }
      } else if hotCue {
        candidate = discreteIssued.values.first { $0.id == id && $0.action.hotCue?.clear == false }
      } else {
        candidate = basicIssued.values.first { $0.id == id }
      }
      guard let offer = candidate, offer.id == id, offer.slot == slot,
        offer.a?.key == a, offer.b?.key == b, offer.action.value == value else { return false }
      if case .strip(_, let op, _) = offer.action {
        guard strip == op else { return false }
      } else if strip != nil { return false }
      let isPfl = offer.action.control == .pflA || offer.action.control == .pflB
      guard pfl == isPfl else { return false }
      return basicCurrent(offer, now: clock(), maxAge: hotCue && preparedHotCue ? 2_000_000_000 : 160_000_000)
    }

    func finishBasicInput(_ id: UUID) {
      lock.lock()
      if let key = basicIssued.first(where: { $0.value.id == id })?.key { basicIssued.removeValue(forKey: key) }
      if let pad = discreteIssued.first(where: { $0.value.id == id })?.key { discreteIssued.removeValue(forKey: pad) }
      lock.unlock()
    }

    private func basicCurrent(_ input: BasicIntent, now: MIDITimeStamp, maxAge: UInt64 = 160_000_000) -> Bool {
      guard !legacy, inputRouted, inputForeground, input.time > routeSince, input.time >= stripForegroundSince,
        input.time <= now, nanos(now - input.time) <= maxAge else { return false }
      // Recheck at both offer publication and spend, not just at packet capture.
      if case .manualLoop(let contact, _, let traversal, let sequence) = input.action {
        guard let live = loopKeys[contact.slot], live.traversal == traversal,
          live.markSequence == sequence, input.time > live.notBefore else { return false }
      }
      if let a = input.a, a != basicA { return false }
      if let b = input.b, b != basicB { return false }
      return true
    }

    func pollBrowse(visit: Int64, revision: Int64) -> [String: Any]? {
      lock.lock()
      defer { lock.unlock() }
      guard revision > 0, visit == basicVisit, !legacy, inputForeground, inputRouted,
        let a = basicA, a.visit == visit else { browseTarget = nil; browsePending = nil; return nil }
      let now = clock()
      let target = BrowseTarget(revision: revision, a: a, b: basicB)
      let captured = browseTarget
      defer { browsePending = nil }
      if captured != target {
        browseTarget = target
        browseSince = now
        // Only motion is portable. Echo its ORIGINAL revision; Flutter can
        // tell a highlight change from a different tab, page, account or query.
        guard captured?.a == a, captured?.b == basicB, browsePending?.action == "turn" else { return nil }
      }
      guard let captured, let event = browsePending, event.time <= now, nanos(now - event.time) <= 160_000_000 else { return nil }
      var wire: [String: Any] = ["visit": visit, "revision": captured.revision, "action": event.action,
        "outputEpoch": a.key.outputEpoch, "slotA": ["sourceId": a.key.source, "generation": a.key.generation]]
      if let b = basicB { wire["slotB"] = ["sourceId": b.key.source, "generation": b.key.generation] }
      if event.action == "turn" { wire["steps"] = event.steps }
      return wire
    }

    // DDJ-FLX4 MIDI Message List E1, page 2, rows 4-1 through 4-3.
    // Navigation stays in the existing signed port, not the legacy raw sink.
    private func captureBrowse(_ m: FLX4MIDIMessage, now: MIDITimeStamp) {
      let shiftedLoad = (m.status == 0x86 || m.status == 0x96 && (m.data2 == 0 || m.data2 == 127)) && (m.data1 == 0x68 || m.data1 == 0x7a)
      guard Self.isBrowse(m) || shiftedLoad, m.time > routeContactSince, m.time <= now else { return }
      let action: String, steps: Int
      if m.status == 0xb6 {
        action = "turn"; steps = Int(m.data2) - (m.data2 > 64 ? 128 : 0)
      } else {
        // Shift changes the encoder-press note, not the physical contact.
        let contact: UInt8
        switch m.data1 {
        case 0x42: contact = 0x41
        case 0x68: contact = 0x46
        case 0x7a: contact = 0x47
        default: contact = m.data1
        }
        guard m.time >= browseEdgeTime[contact, default: 0] else { return }
        browseEdgeTime[contact] = m.time
        if m.status == 0x86 || m.data2 == 0 { browseHeld.remove(contact); return }
        guard browseHeld.insert(contact).inserted else { return }
        switch m.data1 {
        case 0x41: action = "open"
        case 0x42: action = "nextTab"
        case 0x46: action = "loadA"
        case 0x47: action = "loadB"
        default: return
        }
        steps = 0
      }
      guard !legacy, inputForeground, inputRouted, let target = browseTarget,
        target.a == basicA, target.b == basicB, m.time > routeSince, m.time > max(browseSince, stripForegroundSince),
        nanos(now - m.time) <= 160_000_000 else { return }
      if let old = browsePending, old.time <= now, nanos(now - old.time) <= 160_000_000 {
        // Never queue a Load behind an unpainted change of highlight.
        guard old.action == "turn", action == "turn", m.time >= old.time else { return }
        browsePending = (action, min(4096, max(-4096, old.steps + steps)), m.time)
      } else { browsePending = (action, steps, m.time) }
    }

    private func captureBasic(_ message: FLX4MIDIMessage, now: MIDITimeStamp) {
      // While closed still track fresh Play and pad contacts, never mint an offer.
      // CH CUE Up owns only its recorded contact edge, not a routed offer.
      let channelUp = message.isChannelCue && message.data2 == 0
      guard message.time != 0, message.time <= now, channelUp || message.time > routeContactSince else { return }
      let action: BasicAction
      if message.isTransportCue || message.isManualLoop || message.isHotCuePad {
        let loop = message.isManualLoop, noteStatus = message.status | 0x10
        let left = (loop || message.isTransportCue) ? message.status & 1 == 0 : noteStatus <= 0x98
        let slot: BasicSlot = left ? .a : .b
        let contact = DiscreteContact(slot: slot, note: message.data1)
        guard message.time >= discreteEdgeTime[contact, default: 0] else { return }
        discreteEdgeTime[contact] = message.time
        if message.status < 0x90 || message.data2 == 0 {
          discreteHeld.remove(contact)
          if message.isTransportCue {
            discretePending.removeAll { $0.action.contact == contact }
            discreteIssued.removeValue(forKey: contact)
          }
          return
        }
        guard discreteHeld.insert(contact).inserted else { return }
        if message.isTransportCue {
          guard let key = cueKeys[slot], key.key == (left ? basicA : basicB)?.key,
            message.time > key.notBefore else { return }
          action = .transportCue(contact, key.traversal)
        } else if loop {
          guard let key = loopKeys[slot], key.key == (left ? basicA : basicB)?.key,
            message.time > key.notBefore else { return }
          let operation = message.data1 == 0x10 ? "in" : message.data1 == 0x11 ? "out" : key.four
          action = .manualLoop(contact, operation, traversal: key.traversal, markSequence: key.markSequence)
        } else {
          action = .hotCue(.init(contact: contact, clear: noteStatus == 0x98 || noteStatus == 0x9a))
        }
      } else if message.isPlay || message.isChannelCue {
        let slot: BasicSlot = message.status & 1 == 0 ? .a : .b
        action = message.isChannelCue ? .pfl(slot) : .play(slot)
        guard let contact = action.control, message.time >= basicEdgeTime[contact, default: 0] else { return }
        basicEdgeTime[contact] = message.time
        if message.status < 0x90 || message.data2 == 0 {
          basicHeld.remove(contact)
          return
        }
        guard message.data2 == 0x7f, basicHeld.insert(contact).inserted else { return }
      } else if message.isCrossfaderMSB {
        // E1 specifies the 14-bit endpoints, not a physical center reading.
        // With MSB-only input the two central codes straddle 0.5. Map both
        // to exact software center and retain monotone, symmetric flanks.
        let code = Double(message.data2)
        action = .crossfader(code <= 63 ? code / 126 : 1 - (127 - code) / 126)
      } else if message.data1 == 0x04, message.data2 <= 127, message.status == 0xb0 || message.status == 0xb1 {
        // DDJ-FLX4 E1 Fig. 3-3: deck-local TRIM MSB; ignore standalone 0x24 LSB.
        let code = Double(message.data2)
        action = .strip(message.status == 0xb0 ? .a : .b, .gain, code <= 63 ? code / 63 : 2 - (127 - code) / 63)
      } else if let slot = message.channelFaderSlot {
        action = .strip(slot, .fader, Double(message.data2) / 127)
      } else if let (slot, op) = message.dryRotary {
        // Absolute MSB only. 0x40 is software neutral, not a measured detent.
        let displacement = Double(message.data2) - 64
        let unit = displacement / (displacement <= 0 ? 64 : 63)
        action = .strip(slot, op, unit * (op == .filter ? 1 : 6))
      } else { return }
      let slot = action.slot
      let a = slot == .b ? nil : basicA
      let b = slot == .a ? nil : basicB
      guard (slot == .b || a != nil), (slot == .a || b != nil),
        message.time > max(a?.notBefore ?? 0, b?.notBefore ?? 0) else { return }
      let input = BasicIntent(action: action, time: message.time, a: a, b: b)
      guard basicCurrent(input, now: now) else { return }
      if let contact = action.contact {
        discretePending.removeAll { $0.action.contact == contact }
        discreteIssued.removeValue(forKey: contact)
        discretePending.append(input)
      } else if let control = action.control {
        if action.value != nil {
          guard message.time >= basicAnalogTime[control, default: 0] else { return }
          basicAnalogTime[control] = message.time
        }
        basicPending[control] = input
      }
    }

    func mayPublish(_ batch: LegacyBatch) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return legacyEpoch == batch.epoch && batch.messages.allSatisfy(canPublish)
    }

    func messagesForPublication(_ batch: LegacyBatch) -> [FLX4MIDIMessage] {
      lock.lock()
      defer { lock.unlock() }
      guard legacyEpoch == batch.epoch else { return [] }
      return batch.messages.filter(canPublish)
    }

    // A delayed CoreMIDI delivery can contain both decks. Stamp at receipt
    // and retire only the addressed work. Old transport CUE edges retain
    // their capture generation (or no stamp on release) for Dart's physical
    // contact tombstone, never the successor's command authority.
    private func canPublish(_ message: FLX4MIDIMessage) -> Bool {
      if let capture = message.mixerStripCapture, let right = message.mixerStripSlot {
        return !legacy && inputForeground && stripStream == capture.stream &&
          (right ? stripB : stripA) == capture.stamp
      }
      if let primary = message.primaryCapture {
        return publishesPrimary && primary.eligible && primary.epoch == primaryEpoch
      }
      return true
    }

    func invalidate(_ generation: UUID) {
      lock.lock()
      defer { lock.unlock() }
      // Topology may revoke a newly connected port before the signed lane has
      // processed AppKit's bind. Its pending UUID is already visible here.
      guard requestedBinding == generation, invalidated != generation else { return }
      invalidated = generation
      legacyEpoch = UUID()
      clearBasicInput()
      left.clear()
      right.clear()
    }

    func isCurrent(_ expected: UUID, right useRight: Bool) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return inputRouted && inputForeground && (useRight ? right : left).armed &&
        requestedBinding == expected && binding == expected && invalidated != expected
    }

    func take() -> ([Intent], [Intent], UUID?) {
      lock.lock()
      defer { lock.unlock() }
      return (left.take(), right.take(), invalidated)
    }

    func capture(_ packets: UnsafePointer<MIDIPacketList>, binding expected: UUID,
                 openedAt: MIDITimeStamp, now: MIDITimeStamp, projectRaw: Bool) -> (raw: LegacyBatch?, ownerPending: Bool) {
      lock.lock()
      defer { lock.unlock() }
      guard requestedBinding == expected, binding == expected, invalidated != expected else { return (nil, false) }
      var raw: [FLX4MIDIMessage] = []
      let previousCrossfader = nativeCrossfader ? basicPending[.crossfader]?.id : nil
      FLX4MIDIMessage.visit(packets, openedAt: openedAt) { message in
        if !projectRaw { captureBasic(message, now: now); captureBrowse(message, now: now) }
        if projectRaw, !legacy, let right = message.mixerStripSlot {
          guard inputForeground, let stamp = right ? stripB : stripA,
            message.time != 0, message.time >= max(stamp.notBefore, stripForegroundSince) else { return }
          var event = message
          event.mixerStripCapture = (stamp, stripStream)
          raw.append(event)
          return
        }
        // The routed UI owns discrete controls and mixer MSBs. Native jog and
        // tempo remain on their existing signed mailboxes.
        if projectRaw && (Self.isBrowse(message) || legacy || message.isPlay || message.isManualLoop
          || message.isHotCuePad || message.isTransportCue || message.isCrossfaderMSB) {
          var event = message
          if message.isBeatLoopPress || message.isTransportCuePress {
            // Stamp at packet capture, never main-queue publication. A
            // timestamped old packet cannot borrow a newer assignment, and an
            // unassigned press still reaches Dart to consume its physical hold.
            let owner = message.status == 0x90 ? leftDiscreteOwner : rightDiscreteOwner
            let generation = owner.flatMap { owner in
              message.time != 0 && message.time >= owner.notBefore ? Int(clamping: owner.generation) : nil
            } ?? 0
            if message.isBeatLoopPress, !legacy { event.loopGeneration = generation }
            if message.isTransportCuePress { event.cueGeneration = !legacy && inputForeground ? generation : 0 }
          }
          if Self.addressesPrimary(message) && !Self.isPrimaryRelease(message) {
            let eligible = !rekeyedPrimary ||
              leftDiscreteOwner.map { message.time != 0 && message.time >= $0.notBefore } == true
            event.primaryCapture = (primaryEpoch, eligible)
          }
          raw.append(event)
        }
        // Keep physical contact while closed, but don't let an old measured
        // packet delivered after rearm affect even the new contact state.
        if inputRouted, message.time != 0, message.time <= routeSince { return }
        let suspended = !inputRouted || !inputForeground
        switch message.status {
        case 0x90, 0xb0:
          // Observe contact release even while signed A is between assignments.
          // Mailbox will not turn disabled motion or an old held down into work.
          if left.armed || !legacy { left.ingest(message, now: now, nanos: nanos, suspended: suspended) }
        case 0x91, 0x81, 0xb1:
          // Track release while unarmed; never reinterpret a held finger as a
          // new physical grab after the first Play, Pause or assignment change.
          right.ingest(message, now: now, nanos: nanos, suspended: suspended)
        default: break
        }
      }
      let wakeCrossfader = nativeCrossfader && basicPending[.crossfader]?.id != previousCrossfader
      return (raw.isEmpty ? nil : LegacyBatch(epoch: legacyEpoch, messages: raw), left.hasJog || right.hasJog || wakeCrossfader)
    }

    private static func addressesPrimary(_ message: FLX4MIDIMessage) -> Bool {
      // Include pair controls in the primary cutoff, not B-only traffic.
      if message.isCrossfaderMSB { return true }
      if (message.status == 0x96 || message.status == 0x86) && message.data1 == 0x46 { return true }
      if message.isHotCuePad { return [0x97, 0x98, 0x87, 0x88].contains(message.status) }
      return (message.status == 0x90 || message.status == 0x80) &&
        (message.isPlay || message.isManualLoop)
    }

    private static func isPrimaryRelease(_ message: FLX4MIDIMessage) -> Bool {
      addressesPrimary(message) && !message.isCrossfaderMSB && (message.status < 0x90 || message.data2 == 0)
    }

    // AlphaTheta DDJ-FLX4 MIDI Message List E1, section 4. These discrete
    // UI messages remain on the existing port/sink when signed jog owns MIDI.
    private static func isBrowse(_ message: FLX4MIDIMessage) -> Bool {
      switch (message.status, message.data1, message.data2) {
      case (0xb6, 0x40, 1...63), (0xb6, 0x40, 65...127): return true
      case (0x96, 0x41, 0), (0x96, 0x42, 0), (0x96, 0x46, 0), (0x96, 0x47, 0),
           (0x96, 0x41, 127), (0x96, 0x42, 127), (0x96, 0x46, 127), (0x96, 0x47, 127),
           (0x86, 0x41, _), (0x86, 0x42, _), (0x86, 0x46, _), (0x86, 0x47, _): return true
      default: return false
      }
    }

  }

  // Accessed only while Inbox owns its lock. Each deck has independent packet
  // bounds, contact, timestamps and coalesced targets.
  private final class Mailbox {
    private enum Contact { case up, down, awaitingUp }
    private var contact: Contact = .up
    private var notBefore: MIDITimeStamp = 0
    private var latest: MIDITimeStamp = 0
    // The measured prefix at delivery of an untimed suppressed down, not
    // a device timestamp for that down. Releases must be newer than it.
    private var untimedDownReleaseFloor: MIDITimeStamp?
    private var latestTempo: MIDITimeStamp = 0
    private var rimKey: FLX4TraversalKey?
    private var rimNotBefore: MIDITimeStamp = 0
    private var tempoMSB: (value: Int, time: MIDITimeStamp)?
    private var lastTop: UInt64?
    private var topInterval: UInt64 = 4_000_000
    private var intents: [Intent] = []
    private var tempo: Intent?
    private var overflowed = false
    private static let limit = 32
    private(set) var armed = false
    private var top = false
    var hasJog: Bool { !intents.isEmpty }
    var physicalContact: Bool { contact != .up || hasJog }

    func configure(armed: Bool, top: Bool, notBefore: MIDITimeStamp, newBinding: Bool) {
      if newBinding {
        contact = .up
        untimedDownReleaseFloor = nil
      } else if contact == .down { contact = .awaitingUp }
      self.armed = armed
      self.top = top
      self.notBefore = notBefore
      latest = notBefore
      latestTempo = notBefore
      rimKey = nil
      rimNotBefore = notBefore
      tempoMSB = nil
      lastTop = nil
      clear()
    }

    func setRimKey(_ key: FLX4TraversalKey?, notBefore: MIDITimeStamp) {
      guard key != rimKey else { return }
      rimKey = key
      rimNotBefore = notBefore
    }

    func clear() {
      intents.removeAll(keepingCapacity: true)
      tempo = nil
      overflowed = false
    }

    func suspend(notBefore: MIDITimeStamp) {
      if contact == .down { contact = .awaitingUp }
      latest = max(latest, notBefore)
      latestTempo = max(latestTempo, notBefore)
      tempoMSB = nil
      clear()
    }

    func take() -> [Intent] {
      var result = intents
      if let tempo { result.append(tempo) }
      clear()
      return result
    }

    func ingest(_ message: FLX4MIDIMessage, now: MIDITimeStamp, nanos: (MIDITimeStamp) -> UInt64,
                suspended: Bool = false) {
      let time = message.time
      if let jog = message.jog { ingest(jog, at: time, now: now, nanos: nanos, suspended: suspended) }
      guard armed, !suspended, let part = message.tempoPart,
        time > notBefore, time >= latestTempo, time <= now else { return }
      latestTempo = time
      if part.msb {
        tempoMSB = (part.value, time)
      } else if let high = tempoMSB {
        tempoMSB = nil
        guard nanos(time) - nanos(high.time) <= 20_000_000 else { return }
        let delta = Double((high.value << 7 | part.value) - 0x2000)
        let speed = delta >= 0
          ? 1 + (SQ_TRANSPORT_MAX_BASE_SPEED - 1) * (delta / 8191)
          : 1 + (1 - SQ_TRANSPORT_MIN_BASE_SPEED) * (delta / 8192)
        tempo = Intent(kind: .tempo, time: nanos(time), value: speed)
      }
    }

    private func ingest(_ jog: FLX4MIDIMessage.Jog, at time: MIDITimeStamp,
                        now: MIDITimeStamp, nanos: (MIDITimeStamp) -> UInt64, suspended: Bool) {
      if !armed || suspended || (!top && !jog.isFreeRim) {
        trackSuppressedContact(jog, at: time, now: now)
        return
      }
      guard now > notBefore else { return }
      if time != 0 && time <= notBefore { return }
      if overflowed {
        // Keep the queued cancel intact, but don't lose the physical release.
        // A subsequent down before the drain is suppressed until its own up.
        trackSuppressedContact(jog, at: time, now: now)
        return
      }
      guard time != 0, time >= latest, time <= now else {
        if jog.isEdge { cancel(at: time == 0 ? 0 : nanos(time)) }
        return
      }
      latest = time  // Equal timestamp is allowed; order is the actual wire order.
      let ns = nanos(time)
      guard ns <= UInt64.max - FLX4TransportControl.rimIdleNs else { return }
      switch jog {
      case .down:
        guard contact == .up else { return }
        contact = .down
        lastTop = nil
        append(Intent(kind: .down, time: ns))
      case .up, .shiftUp:
        let wasDown = contact == .down
        guard releaseContact(at: time) else { return }
        lastTop = nil
        if wasDown { append(Intent(kind: jog == .up ? .up : .cancel, time: ns)) }
      case .shiftDown, .shiftMotion:
        if contact == .down || jog == .shiftDown { cancel(at: ns) }
      case .top(let delta):
        guard contact == .down, delta != 0 else { return }
        // FLX4 reports differences, not a target. Same-tick messages in a
        // delivery share one measured interval: keep their counts instead of
        // dividing the last detent by a fabricated interval. As in Mixxx's
        // FLX4 mapping, 720 detents at 33 1/3 RPM mean 2.5 ms of source/count.
        if let previous = lastTop {
          if ns > previous { topInterval = min(64_000_000, max(1_000_000, ns - previous)) }
        } else { topInterval = 4_000_000 }
        let previousCounts = intents.last.flatMap { $0.kind == .top && $0.time == ns ? $0.counts : nil } ?? 0
        let counts = min(256, max(-256, previousCounts + delta))
        lastTop = ns
        let speed = Double(counts) * 2_500_000 / Double(topInterval)
        append(Intent(kind: .top, time: ns, value: min(8, max(-8, speed)), counts: counts))
      case .rim(let delta):
        guard contact == .up, delta != 0, time > rimNotBefore else { return }
        var detents = RimDetents(key: rimKey, started: ns)
        detents.append(delta)
        append(Intent(kind: .rim, time: ns, value: min(0.20, max(-0.20, Double(delta) * 0.025)), rim: detents))
      case .vinylOff:
        break
      }
    }

    private func trackSuppressedContact(_ jog: FLX4MIDIMessage.Jog, at time: MIDITimeStamp, now: MIDITimeStamp) {
      switch jog {
      case .up, .shiftUp:
        if time != 0, time >= latest, time <= now, releaseContact(at: time) { latest = time }
      case .down, .shiftDown:
        if time == 0 || (time >= latest && time <= now) {
          contact = .awaitingUp
          if time == 0 { untimedDownReleaseFloor = max(untimedDownReleaseFloor ?? 0, latest) }
          else { latest = time }
        }
      default: break
      }
    }

    private func releaseContact(at time: MIDITimeStamp) -> Bool {
      if let floor = untimedDownReleaseFloor, time <= floor { return false }
      untimedDownReleaseFloor = nil
      contact = .up
      return true
    }

    private func cancel(at time: UInt64) {
      contact = .awaitingUp
      lastTop = nil
      append(Intent(kind: .cancel, time: time))
    }

    private func append(_ intent: Intent) {
      if intent.kind == .rim, let last = intents.last, last.kind == .rim {
        intents[intents.count - 1] = last.coalescingRim(intent)
      } else if intent.kind == .top && intents.last?.kind == .top {
        intents[intents.count - 1] = intent
      } else if intents.count == Self.limit {
        // Cancel the gesture, but keep physical release already accepted by ingress.
        intents.removeAll(keepingCapacity: true)
        if contact == .down { contact = .awaitingUp }
        lastTop = nil
        overflowed = true
        intents.append(Intent(kind: .cancel, time: intent.time))
      } else {
        intents.append(intent)
      }
    }
  }
}

struct FLX4MIDIMessage {
  let time: MIDITimeStamp
  let status: UInt8
  let data1: UInt8
  let data2: UInt8

  fileprivate var loopGeneration: Int? = nil
  fileprivate var cueGeneration: Int? = nil
  fileprivate var mixerStripCapture: (stamp: FLX4MixerStripStamp, stream: UUID)? = nil
  fileprivate var primaryCapture: (epoch: UUID, eligible: Bool)? = nil

  var eventFields: [String: Int] {
    var fields = ["status": Int(status), "data1": Int(data1), "data2": Int(data2)]
    if let loopGeneration { fields["loopGeneration"] = loopGeneration }
    if let cueGeneration { fields["cueGeneration"] = cueGeneration }
    if let stamp = mixerStripCapture?.stamp {
      fields["stripVisit"] = Int(stamp.visit)
      fields["stripOutputEpoch"] = Int(stamp.key.outputEpoch)
      fields["stripSourceId"] = Int(stamp.key.source)
      fields["stripGeneration"] = Int(stamp.key.generation)
    }
    return fields
  }

  var isBeatLoopPress: Bool {
    (status == 0x90 || status == 0x91) && data1 == 0x4d && data2 != 0
  }

  // DDJ-FLX4 E1 Fig. 1-1: unshifted Play/Pause, with either release encoding.
  var isPlay: Bool {
    (status == 0x90 || status == 0x80 || status == 0x91 || status == 0x81) && data1 == 0x0b
  }

  // DDJ-FLX4 MIDI Message List E1, Fig. 3-6 CH CUE (not transport CUE).
  var isChannelCue: Bool {
    (status == 0x90 || status == 0x91) && data1 == 0x54 && (data2 == 0 || data2 == 0x7f)
  }

  // Normal deck CUE only; not shifted transport, Hot Cue, or mixer PFL.
  var isTransportCue: Bool {
    data1 == 0x0c && ((0x80...0x81).contains(status) ||
      ((0x90...0x91).contains(status) && (data2 == 0x7f || data2 == 0)))
  }

  var isTransportCuePress: Bool {
    data1 == 0x0c && (status == 0x90 || status == 0x91) && data2 == 0x7f
  }

  // DDJ-FLX4 E1, Figs. 1-5...1-7. Only the unshifted controls, with either
  // MIDI release encoding; publish the original bytes to the shell edge owner.
  var isManualLoop: Bool {
    switch (status, data1) {
    case (0x80...0x81, 0x10), (0x80...0x81, 0x11), (0x80...0x81, 0x4d),
         (0x90...0x91, 0x10), (0x90...0x91, 0x11), (0x90...0x91, 0x4d): return true
    default: return false
    }
  }

  // DDJ-FLX4 E1, section 5-5: eight Hot Cue pads, normal/shifted on
  // both decks. Other performance modes use different note numbers.
  var isHotCuePad: Bool {
    guard data1 <= 0x07 else { return false }
    switch (status, data2) {
    case (0x97...0x9a, 0x7f), (0x97...0x9a, 0x00), (0x87...0x8a, _): return true
    default: return false
    }
  }

  // DDJ-FLX4 E1, Fig. 3-7; Mixxx maps these to volume, not pregain.
  var channelFaderSlot: FLX4TransportControl.BasicSlot? {
    guard data1 == 0x13, data2 <= 0x7f else { return nil }
    switch status {
    case 0xb0: return .a
    case 0xb1: return .b
    default: return nil
    }
  }

  // DDJ-FLX4 E1, Figs. 3-5/3-7. Only MSBs; CFX uses the common channel.
  var mixerStripSlot: Bool? {
    if let slot = channelFaderSlot { return slot == .b }
    return cfxSlot.map { $0 == .b }
  }

  private var cfxSlot: FLX4TransportControl.BasicSlot? {
    guard status == 0xb6, data2 <= 0x7f else { return nil }
    switch data1 {
    case 0x17: return .a
    case 0x18: return .b
    default: return nil
    }
  }

  // AlphaTheta DDJ-FLX4 E1 p.2, Mixer 3-4 / 3-5, ordinary Rotate.
  // Standalone low bytes, Smart CFX and Beat FX have no dry-strip binding.
  var dryRotary: (FLX4TransportControl.BasicSlot, FLX4TransportControl.StripControl)? {
    if let slot = cfxSlot { return (slot, .filter) }
    guard data2 <= 0x7f, status == 0xb0 || status == 0xb1 else { return nil }
    let slot: FLX4TransportControl.BasicSlot = status == 0xb0 ? .a : .b
    switch data1 {
    case 0x07: return (slot, .eqHigh)
    case 0x0b: return (slot, .eqMid)
    case 0x0f: return (slot, .eqLow)
    default: return nil
    }
  }

  // DDJ-FLX4 E1, Fig. 3-8: only B6/1F (7-bit absolute MSB), not the
  // standalone 3F LSB, shifted fader-start notes, or either channel fader.
  var isCrossfaderMSB: Bool { status == 0xb6 && data1 == 0x1f && data2 <= 0x7f }

  // FLX4 E1 Fig. 1-11 and Mixxx's FLX4 mapping: CC 00 then CC 20,
  // independently on channels 1 and 2. Only the complete pair is actionable.
  var tempoPart: (msb: Bool, value: Int)? {
    guard (status == 0xb0 || status == 0xb1), (data1 == 0 || data1 == 0x20),
      data2 <= 0x7f else { return nil }
    return (data1 == 0, Int(data2))
  }

  enum Jog: Equatable {
    case down, up, shiftDown, shiftUp, shiftMotion, top(Int), rim(Int), vinylOff
    var isFreeRim: Bool {
      if case .rim = self { return true }
      return false
    }
    var isEdge: Bool {
      switch self {
      case .down, .up, .shiftDown, .shiftUp, .shiftMotion: return true
      case .top, .rim, .vinylOff: return false
      }
    }
  }

  // AlphaTheta DDJ-FLX4 E1, Fig. 1-4: decks use channels 1/2, same
  // controls. Shift rim is wire-identical. Never apply rim under top contact.
  var jog: Jog? {
    switch (status, data1, data2) {
    case (0x90, 0x36, 0x7f), (0x91, 0x36, 0x7f): return .down
    case (0x90, 0x36, 0), (0x91, 0x36, 0), (0x81, 0x36, _): return .up
    case (0x90, 0x67, 0x7f), (0x91, 0x67, 0x7f): return .shiftDown
    case (0x90, 0x67, 0), (0x91, 0x67, 0), (0x81, 0x67, _): return .shiftUp
    case (0xb0, 0x29, _), (0xb1, 0x29, _): return .shiftMotion
    case (0xb0, 0x22, _), (0xb1, 0x22, _): return .top(Int(data2) - 0x40)
    case (0xb0, 0x21, _), (0xb1, 0x21, _): return .rim(Int(data2) - 0x40)
    case (0xb0, 0x23, _), (0xb1, 0x23, _): return .vinylOff
    default: return nil
    }
  }

  static func visit(_ list: UnsafePointer<MIDIPacketList>, openedAt: MIDITimeStamp,
                    emit: (FLX4MIDIMessage) -> Void) {
    // Variable-length CoreMIDI packets: don't copy the imported fixed-size tuple.
    let packetOffset = MemoryLayout<MIDIPacketList>.offset(of: \.packet)!
    let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \.data)!
    var packet = UnsafeRawPointer(list).advanced(by: packetOffset).assumingMemoryBound(to: MIDIPacket.self)
    for index in 0..<list.pointee.numPackets {
      let time = packet.pointee.timeStamp
      if time == 0 || time >= openedAt {
        let bytes = UnsafeRawBufferPointer(
          start: UnsafeRawPointer(packet).advanced(by: dataOffset), count: Int(packet.pointee.length))
        visitPacket(bytes, at: time, emit: emit)
      }
      if index + 1 < list.pointee.numPackets { packet = UnsafePointer(MIDIPacketNext(packet)) }
    }
  }

  private static func visitPacket(_ bytes: UnsafeRawBufferPointer, at time: MIDITimeStamp,
                                  emit: (FLX4MIDIMessage) -> Void) {
    var offset = 0
    while offset < bytes.count {
      let status = bytes[offset]
      offset += 1
      let count: Int
      switch status {
      case 0x80...0xBF, 0xE0...0xEF, 0xF2: count = 2
      case 0xC0...0xDF, 0xF1, 0xF3: count = 1
      case 0xF6, 0xF8...0xFF: count = 0
      default: return // No running status; SysEx occupies its own packet.
      }
      guard offset + count <= bytes.count else { return }
      let data1 = count > 0 ? bytes[offset] : 0
      let data2 = count > 1 ? bytes[offset + 1] : 0
      guard data1 < 0x80, data2 < 0x80 else { return }
      if status < 0xF0 { emit(FLX4MIDIMessage(time: time, status: status, data1: data1, data2: data2)) }
      offset += count
    }
  }
}