// Standalone macOS Swift probe. From the repository root:
// swiftc -import-objc-header client/macos/Runner/FLX4TransportABI.h \
//   -Xcc -Iclient/native/mix_renderer/include \
//   client/macos/Runner/FLX4TransportControl.swift \
//   client/macos/tests/flx4_gesture_ownership.swift -o <scratch>/flx4-ownership
// Run the binary with no arguments for all cases or one exact case name.
// Only CoreMIDI packet-memory APIs are used: there is no client, port, or HAL.
import CoreMIDI
import Foundation

private struct Failure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
  if !condition() { throw Failure(message) }
}

private struct Call: Equatable, CustomStringConvertible {
  let operation: UInt32
  let owner: UInt64
  let source: UInt64
  let generation: UInt64
  let gesture: UInt64
  let order: UInt64
  let time: UInt64
  let value: Double
  let reserved: UInt32
  let anchor: FLX4DeckBAnchor?

  var description: String {
    let slot = anchor == nil ? "A" : "B"
    let lease = anchor.map { " epoch=\($0.outputEpoch) traversal=\($0.traversal)" } ?? ""
    return "\(slot) op=\(operation) owner=\(owner) source=\(source) gen=\(generation) " +
      "gesture=\(gesture) order=\(order) time=\(time) value=\(value) reserved=\(reserved)\(lease)"
  }

  init(_ command: sq_transport_command_v1, owner: UInt64, anchor: FLX4DeckBAnchor? = nil) {
    self.init(command.operation, owner: owner, source: command.source_id, generation: command.generation,
      gesture: command.gesture, order: command.event_order, time: command.event_time_ns,
      value: command.value, reserved: command.reserved, anchor: anchor)
  }

  init(_ operation: UInt32, owner: UInt64, source: UInt64, generation: UInt64, gesture: UInt64,
       order: UInt64, time: UInt64 = 0, value: Double = 0, reserved: UInt32 = 0, anchor: FLX4DeckBAnchor? = nil) {
    self.operation = operation
    self.owner = owner
    self.source = source
    self.generation = generation
    self.gesture = gesture
    self.order = order
    self.time = time
    self.value = value
    self.reserved = reserved
    self.anchor = anchor
  }
}

private final class Driver: FLX4SignedTransportDriver {
  static let owner: UInt64 = 4
  static let a = FLX4TransportControl.Assignment(owner: owner, source: 11, generation: 31,
    sourceRateHz: 48_000, baseSpeed: 1, playback: .playing)
  static let b = FLX4TransportControl.Assignment(owner: owner, source: 12, generation: 32,
    sourceRateHz: 48_000, baseSpeed: 1, playback: .playing)
  static let anchor = FLX4DeckBAnchor(owner: owner, source: b.source, generation: b.generation,
    outputEpoch: 51, traversal: 61)

  var anchor = anchor
  var bGesture: UInt64 = 0
  var wire: [Call] = []
  var busyOnce: UInt32?
  var failures: [sq_transport_result] = []
  var beforeBAdmission: (() -> Void)?
  var bAdmissionRefusals = 0

  func submitJog(owner: UInt64, command: sq_transport_command_v1, admit: () -> Bool) -> sq_transport_result {
    guard admit() else { return sq_transport_result(SQ_TRANSPORT_BUSY) }
    return record(command, owner: owner, anchor: nil)
  }

  func readTransport(owner: UInt64, into snapshot: inout sq_transport_snapshot_v1) -> sq_transport_result {
    failures.append(sq_transport_result(SQ_TRANSPORT_BAD_STATE)) // Not part of this probe.
    return sq_transport_result(SQ_TRANSPORT_BAD_STATE)
  }

  func deckBInput() -> FLX4DeckBInput? {
    FLX4DeckBInput(anchor: anchor, assignment: Self.b, topEnabled: true, lastGesture: bGesture)
  }

  func submitDeckBJog(_ anchor: FLX4DeckBAnchor, command: sq_transport_command_v1, admit: () -> Bool)
    -> (result: sq_transport_result, sequence: UInt64) {
    let hook = beforeBAdmission
    beforeBAdmission = nil
    hook?()
    guard admit() else {
      bAdmissionRefusals += 1
      return (sq_transport_result(SQ_TRANSPORT_BUSY), 0)
    }
    let result = record(command, owner: anchor.owner, anchor: anchor)
    guard result == SQ_TRANSPORT_OK else { return (result, 0) }
    let sequence = UInt64(100 + wire.count)
    if command.operation == SQ_TRANSPORT_TOP_BEGIN { self.anchor.traversal = sequence }
    bGesture = max(bGesture, command.gesture)
    return (result, sequence)
  }

  func revokeJogDriver(failure: sq_transport_result?) {
    if let failure { failures.append(failure) }
  }

  private func record(_ command: sq_transport_command_v1, owner: UInt64,
                      anchor: FLX4DeckBAnchor?) -> sq_transport_result {
    wire.append(Call(command, owner: owner, anchor: anchor))
    if busyOnce == command.operation {
      busyOnce = nil
      return sq_transport_result(SQ_TRANSPORT_BUSY)
    }
    return sq_transport_result(SQ_TRANSPORT_OK)
  }
}

private final class Clock {
  var now: UInt64 = 1_000_000_000
  var beforeRead: (() -> Void)?

  func read() -> UInt64 {
    let hook = beforeRead
    beforeRead = nil
    hook?()
    return now
  }
}

private struct MIDI {
  let time: UInt64
  let bytes: [UInt8]

  init(_ time: UInt64, _ status: UInt8, _ control: UInt8, _ value: UInt8) {
    self.time = time
    bytes = [status, control, value]
  }
}

private final class Fixture {
  let driver = Driver()
  let clock = Clock()
  let binding = UUID()
  let control: FLX4TransportControl
  var ticket: FLX4TransportControl.Ticket

  init() throws {
    control = FLX4TransportControl(automatic: false, clock: { [clock] in clock.read() }, nanos: { $0 })
    guard let initial = control.claimQuiescedLegacy(driver, owner: Driver.owner) else {
      throw Failure("failed to claim synthetic transport")
    }
    ticket = initial
    control.setBinding(binding)
    control.setRoutedInput(true)
    control.setForeground(true)
    try rearmA()
  }

  deinit { control.shutdown() }

  func rearmA() throws {
    guard let current = control.ticket(for: ticket.claim) else { throw Failure("missing A ticket") }
    ticket = current
    try changeA(.accepted(Driver.a))
    control.service() // Publish the fake driver's already acknowledged B assignment.
  }

  func changeA(_ update: FLX4TransportControl.Update) throws {
    guard case .updated(let next?) = control.reconfigure(ticket, { _ in update }) else {
      throw Failure("A transaction did not update the expected ticket")
    }
    ticket = next
  }

  @discardableResult
  func tick(_ delta: UInt64 = 1) -> UInt64 {
    clock.now += delta
    return clock.now
  }

  func capture(_ events: [MIDI], binding: UUID? = nil) throws {
    let capacity = 4_096
    let raw = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<MIDIPacketList>.alignment)
    defer { raw.deallocate() }
    let list = raw.bindMemory(to: MIDIPacketList.self, capacity: 1)
    var packet = MIDIPacketListInit(list)
    for event in events {
      let next: UnsafeMutablePointer<MIDIPacket>? = event.bytes.withUnsafeBufferPointer {
        MIDIPacketListAdd(list, capacity, packet, event.time, $0.count, $0.baseAddress!)
      }
      guard let next else { throw Failure("synthetic packet list capacity exceeded") }
      packet = next
    }
    let rawBatch = control.capture(UnsafePointer(list), binding: binding ?? self.binding, openedAt: 1)
    try require(rawBatch == nil, "signed jog packets must not become raw legacy gestures")
  }

  func expect(_ expected: [Call], _ stage: String) throws {
    try require(driver.failures.isEmpty, "\(stage): synthetic driver unexpectedly revoked or read")
    guard driver.wire == expected else {
      throw Failure("\(stage): expected \(expected); observed \(driver.wire)")
    }
  }
}

private func callB(_ operation: Int, _ gesture: UInt64, _ order: UInt64, value: Double = 0,
                   anchor: FLX4DeckBAnchor = Driver.anchor) -> Call {
  Call(UInt32(operation), owner: Driver.owner, source: Driver.b.source, generation: Driver.b.generation,
    gesture: gesture, order: order, value: value, anchor: anchor)
}

private func callA(_ operation: Int, _ gesture: UInt64, _ order: UInt64, time: UInt64 = 0,
                   value: Double = 0) -> Call {
  Call(UInt32(operation), owner: Driver.owner, source: Driver.a.source, generation: Driver.a.generation,
    gesture: gesture, order: order, time: time, value: value)
}

private func rimReturnDuringAPark() throws {
  let f = try Fixture()
  let bendAt = f.tick()
  try f.capture([MIDI(bendAt, 0xb1, 0x21, 0x44)])
  f.control.service()
  let bend = callB(Int(SQ_TRANSPORT_RIM_STEP), 1, 1, value: 1.10)
  let release = callB(Int(SQ_TRANSPORT_RIM_RETURN), 1, 2)
  try f.expect([bend], "B bend before A park")
  try f.changeA(.parked)
  f.tick(79_999_999)
  f.control.service()
  try f.expect([bend], "no early return while A is parked")

  // This new B detent cannot renew the admitted bend during the A transaction.
  try f.capture([MIDI(f.tick(), 0xb1, 0x21, 0x3c)])
  f.driver.busyOnce = UInt32(SQ_TRANSPORT_RIM_RETURN)
  f.control.service()
  try f.expect([bend, release], "expired B rim return attempted during A park")
  f.tick()
  f.control.service() // No intervening packet: retry on the captured gesture/anchor.
  try f.expect([bend, release, release], "owed B return retries during A park")
  f.control.service()
  try f.expect([bend, release, release], "no new B command until A settles")

  try f.changeA(.accepted(Driver.a))
  f.control.service()
  let next = callB(Int(SQ_TRANSPORT_RIM_STEP), 2, 1, value: 0.90)
  try f.expect([bend, release, release, next], "still-fresh B detent after A settlement")
  f.tick(80_000_000)
  f.control.service()
  try f.expect([bend, release, release, next, callB(Int(SQ_TRANSPORT_RIM_RETURN), 2, 2)],
    "ordinary B return after settlement")
}

private func bReleaseDuringAPark() throws {
  let f = try Fixture()
  try f.capture([MIDI(f.tick(), 0x91, 0x36, 0x7f)])
  f.control.service()
  let begin = callB(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1)
  try f.expect([begin], "B starts before A parks")
  var heldAnchor = Driver.anchor
  heldAnchor.traversal = 101
  let end = callB(Int(SQ_TRANSPORT_TOP_END), 1, 2, anchor: heldAnchor)
  try f.changeA(.parked)
  try f.capture([MIDI(f.tick(), 0xb1, 0x22, 0x44)])
  f.control.service()
  try f.expect([begin], "B move held while A is parked")
  try f.capture([MIDI(f.tick(), 0x81, 0x36, 0x32)])
  f.driver.busyOnce = UInt32(SQ_TRANSPORT_TOP_END)
  f.control.service()
  try f.expect([begin, end], "B release serviced while A is parked")
  f.control.service()
  try f.expect([begin, end, end], "B release retries on captured successor traversal")
  try f.changeA(.accepted(Driver.a))
  f.control.service()
  try f.expect([begin, end, end], "released B move is never replayed")
}

private func extractedDownUsesCapturedPort() throws {
  let f = try Fixture()
  let down = f.tick()
  try f.capture([MIDI(down, 0x90, 0x36, 0x7f), MIDI(down, 0x91, 0x36, 0x7f)])
  var cut = false
  // The first clock read in this service is in A's per-deck drain, after
  // Inbox.take has returned the batch and its captured invalidation state.
  f.clock.beforeRead = {
    cut = true
    f.control.invalidateInput(f.binding)
  }
  f.control.service()
  try require(cut, "invalidation cut was not reached after batch extraction")
  try f.expect([], "extracted A/B downs cannot submit after captured-port invalidation")
  try require(f.driver.bAdmissionRefusals == 0, "B must refuse the stale batch before driver entry")
  f.control.service()
  try f.expect([], "nothing to retire after rejecting the stale batch")

  let replacement = UUID()
  f.control.setBinding(replacement)
  try f.rearmA()
  f.control.invalidateInput(f.binding) // A late old-port notification cannot revoke the successor.
  let fresh = f.tick()
  try f.capture([MIDI(fresh, 0x90, 0x36, 0x7f), MIDI(fresh, 0x91, 0x36, 0x7f)], binding: f.binding)
  f.control.service()
  try f.expect([], "old port cannot borrow the successor's A/B assignment")
  try f.capture([MIDI(fresh, 0x90, 0x36, 0x7f), MIDI(fresh, 0x91, 0x36, 0x7f)], binding: replacement)
  f.control.service()
  let a = callA(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1)
  let b = callB(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1)
  try f.expect([a, b], "fresh port admits both gestures in slot order")
  let up = f.tick()
  try f.capture([MIDI(up, 0x90, 0x36, 0), MIDI(up, 0x91, 0x36, 0)], binding: replacement)
  f.control.service()
  var heldAnchor = Driver.anchor
  heldAnchor.traversal = 102
  try f.expect([a, b, callA(Int(SQ_TRANSPORT_TOP_END), 1, 2),
    callB(Int(SQ_TRANSPORT_TOP_END), 1, 2, anchor: heldAnchor)], "fresh port terminals in slot order")
}

private func bRechecksInsideDriver() throws {
  let f = try Fixture()
  try f.capture([MIDI(f.tick(), 0x91, 0x36, 0x7f)])
  f.driver.beforeBAdmission = { f.control.invalidateInput(f.binding) }
  f.control.service()
  try require(f.driver.bAdmissionRefusals == 1, "B must reject the port cut at driver admission")
  f.control.service()
  try f.expect([], "no late B wire submission or phantom retirement")
}

private func owedTerminalsSurvivePortCutoff() throws {
  let f = try Fixture()
  let down = f.tick()
  try f.capture([MIDI(down, 0x90, 0x36, 0x7f), MIDI(down, 0x91, 0x36, 0x7f)])
  f.control.service()
  let a = callA(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1)
  let b = callB(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1)
  try f.expect([a, b], "both slots' commands admitted before the shared port cutoff")
  var heldAnchor = Driver.anchor
  heldAnchor.traversal = 102
  let cancelA = callA(Int(SQ_TRANSPORT_TOP_CANCEL), 1, 2)
  let cancelB = callB(Int(SQ_TRANSPORT_TOP_CANCEL), 1, 2, anchor: heldAnchor)
  f.driver.busyOnce = UInt32(SQ_TRANSPORT_TOP_CANCEL)
  f.control.invalidateInput(f.binding)
  f.control.service()
  try f.expect([a, b, cancelA, cancelB], "A/B cancellation stays eligible on captured leases")
  f.control.service()
  f.control.service()
  try f.expect([a, b, cancelA, cancelB, cancelA], "only the Busy A terminal retries after port retirement")
}

private func overflowA(_ f: Fixture) throws -> UInt64 {
  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0x7f)])
  f.control.service()
  try f.expect([callA(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1)], "A gesture before overflow")
  let time = f.tick(2)
  // 31 alternating edges, one rim, then the 33rd intent is a down. All
  // original packet timestamps match; only real wire order separates edges.
  let edges = (0..<31).map { MIDI(time, 0x90, 0x36, $0 % 2 == 0 ? 0 : 0x7f) }
  try f.capture(edges + [MIDI(time, 0xb0, 0x21, 0x44), MIDI(time, 0x90, 0x36, 0x7f)])
  return time
}

private func overflowKeepsCancelAndPhysicalUp() throws {
  let f = try Fixture()
  let time = try overflowA(f)
  try f.capture([MIDI(time, 0x90, 0x36, 0), MIDI(time, 0x90, 0x36, 0),
    MIDI(time, 0xb0, 0x21, 0x44), MIDI(time, 0xb0, 0x22, 0x44)])
  let begin = callA(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1)
  let cancel = callA(Int(SQ_TRANSPORT_TOP_CANCEL), 1, 2)
  f.driver.busyOnce = UInt32(SQ_TRANSPORT_TOP_CANCEL)
  f.control.service()
  try f.expect([begin, cancel], "overflow preserves the one queued cancel, not an end")
  f.control.service()
  f.control.service()
  try f.expect([begin, cancel, cancel], "Busy cancel retries without queued jog/motion replay")

  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0x7f)])
  f.control.service()
  let fresh = callA(Int(SQ_TRANSPORT_TOP_BEGIN), 2, 1)
  try f.expect([begin, cancel, cancel, fresh], "physical up before overflow drain reopens fresh contact")
  let motion = f.tick(4_000_000)
  try f.capture([MIDI(motion, 0xb0, 0x22, 0x44)])
  f.control.service()
  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0)])
  f.control.service()
  try f.expect([begin, cancel, cancel, fresh, callA(Int(SQ_TRANSPORT_TOP_MOVE), 2, 2, time: motion, value: 2.5),
    callA(Int(SQ_TRANSPORT_TOP_END), 2, 3)], "fresh contact move and release preserve time and sequence")
}

private func overflowTriggeredByUp(_ releaseControl: UInt8) throws {
  let f = try Fixture()
  let begin = callA(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1)
  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0x7f)])
  f.control.service()
  try f.expect([begin], "original contact is admitted before filling the mailbox")

  let time = f.tick()
  // 29 alternating edges end up; rim, down and top motion bring the queue
  // to exactly 32 without coalescing, with the last contact still down.
  let edges = (0..<29).map { MIDI(time, 0x90, 0x36, $0 % 2 == 0 ? 0 : 0x7f) }
  try f.capture(edges + [MIDI(time, 0xb0, 0x21, 0x44), MIDI(time, 0x90, 0x36, 0x7f), MIDI(time, 0xb0, 0x22, 0x44)])
  let released = f.tick(2)
  try f.capture([MIDI(released, 0x90, releaseControl, 0)]) // The 33rd intent.
  try f.capture([MIDI(released - 1, 0x90, 0x36, 0x7f)]) // A stale down cannot undo that release.
  let canceled = [begin, callA(Int(SQ_TRANSPORT_TOP_CANCEL), 1, 2)]
  f.control.service()
  f.control.service()
  try f.expect(canceled, "the 33rd release leaves one owed cancel, not a replay of the full queue")

  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0x7f)])
  f.control.service()
  let fresh = canceled + [callA(Int(SQ_TRANSPORT_TOP_BEGIN), 2, 1)]
  try f.expect(fresh, "first fresh down after cancel drain must not need a second release")
  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0)])
  f.control.service()
  try f.expect(fresh + [callA(Int(SQ_TRANSPORT_TOP_END), 2, 2)], "the fresh gesture releases normally")
}

private func overflowRejectsStaleUps() throws {
  let f = try Fixture()
  let time = try overflowA(f)
  try f.capture([MIDI(time - 1, 0x90, 0x36, 0)]) // Out of order, after the assignment cutoff.
  try f.capture([MIDI(0, 0x90, 0x36, 0)]) // Unknown timestamp.
  try f.capture([MIDI(time + 1, 0x90, 0x67, 0)]) // Future even when shifted.
  let initial = [callA(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1), callA(Int(SQ_TRANSPORT_TOP_CANCEL), 1, 2)]
  f.control.service()
  try f.expect(initial, "stale ups must neither replace nor append to the queued cancel")
  try f.capture([MIDI(f.tick(2), 0x90, 0x36, 0x7f)])
  f.control.service()
  try f.expect(initial, "stale ups must not release the overflow tombstone")
  let fresh = f.tick()
  try f.capture([MIDI(fresh, 0x90, 0x67, 0), MIDI(fresh, 0x90, 0x36, 0x7f)])
  f.control.service()
  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0)])
  f.control.service()
  try f.expect(initial + [callA(Int(SQ_TRANSPORT_TOP_BEGIN), 2, 1), callA(Int(SQ_TRANSPORT_TOP_END), 2, 2)],
    "legitimate shifted up and same-tick down after rejected ups")
}

private func overflowSuppressesRegrabUntilRelease() throws {
  let f = try Fixture()
  let time = try overflowA(f)
  let regrab = f.tick()
  try f.capture([MIDI(time, 0x90, 0x67, 0), MIDI(regrab, 0x90, 0x36, 0x7f)])
  try f.capture([MIDI(time, 0x90, 0x67, 0)]) // Not the newer contact's up.
  let initial = [callA(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1), callA(Int(SQ_TRANSPORT_TOP_CANCEL), 1, 2)]
  f.control.service()
  try f.expect(initial, "down during overflow must not displace cancel or enqueue a begin")
  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0x7f)])
  f.control.service()
  try f.expect(initial, "repeat of suppressed contact is not fresh after drain")
  let fresh = f.tick()
  try f.capture([MIDI(fresh, 0x90, 0x36, 0), MIDI(fresh, 0x90, 0x36, 0x7f)])
  f.control.service()
  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0)])
  f.control.service()
  try f.expect(initial + [callA(Int(SQ_TRANSPORT_TOP_BEGIN), 2, 1), callA(Int(SQ_TRANSPORT_TOP_END), 2, 2)],
    "physical release of suppressed contact permits the next same-tick down")
}

private func overflowUntimedRegrabRejectsReplayedUp(replayBeforeDrain: Bool) throws {
  let f = try Fixture()
  _ = try overflowA(f)
  let oldUp = MIDI(f.tick(), 0x90, 0x36, 0)
  try f.capture([oldUp]) // Release the first contact while cancel is still queued.
  f.tick()
  try f.capture([MIDI(0, 0x90, 0x36, 0x7f)]) // Later packet, unknown device time.
  if replayBeforeDrain { try f.capture([oldUp]) }

  let begin = callA(Int(SQ_TRANSPORT_TOP_BEGIN), 1, 1)
  let cancel = callA(Int(SQ_TRANSPORT_TOP_CANCEL), 1, 2)
  f.driver.busyOnce = UInt32(SQ_TRANSPORT_TOP_CANCEL)
  f.control.service()
  try f.expect([begin, cancel], "untimed regrab and replay must not displace the queued cancel")
  f.control.service()
  f.control.service()
  let canceled = [begin, cancel, cancel]
  try f.expect(canceled, "Busy cancel retries exactly once on the original gesture")

  if !replayBeforeDrain { try f.capture([oldUp]) }
  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0x7f)])
  f.control.service()
  try f.expect(canceled, "replay of the old up must not admit TOP_BEGIN from the still-held regrab")

  let fresh = f.tick()
  try f.capture([MIDI(fresh, 0x90, 0x36, 0), MIDI(fresh, 0x90, 0x36, 0x7f)])
  f.control.service()
  try f.expect(canceled + [callA(Int(SQ_TRANSPORT_TOP_BEGIN), 2, 1)],
    "real later up reopens contact for the next measured down in same-tick wire order")
  try f.capture([MIDI(f.tick(), 0x90, 0x36, 0)])
  f.control.service()
  try f.expect(canceled + [callA(Int(SQ_TRANSPORT_TOP_BEGIN), 2, 1), callA(Int(SQ_TRANSPORT_TOP_END), 2, 2)],
    "new contact releases normally on its own gesture")
}

@main
private enum Probe {
  static func main() {
    let cases: [(String, () throws -> Void)] = [
      ("rim-return-during-a-park", rimReturnDuringAPark),
      ("b-release-during-a-park", bReleaseDuringAPark),
      ("extracted-down-uses-captured-port", extractedDownUsesCapturedPort),
      ("b-rechecks-inside-driver", bRechecksInsideDriver),
      ("owed-terminals-survive-port-cutoff", owedTerminalsSurvivePortCutoff),
      ("overflow-keeps-cancel-and-physical-up", overflowKeepsCancelAndPhysicalUp),
      ("overflow-triggered-by-up", { try overflowTriggeredByUp(0x36) }),
      ("overflow-triggered-by-shift-up", { try overflowTriggeredByUp(0x67) }),
      ("overflow-rejects-stale-ups", overflowRejectsStaleUps),
      ("overflow-suppresses-regrab-until-release", overflowSuppressesRegrabUntilRelease),
      ("overflow-untimed-regrab-rejects-replayed-up", { try overflowUntimedRegrabRejectsReplayedUp(replayBeforeDrain: true) }),
      ("drained-overflow-untimed-regrab-rejects-replayed-up", { try overflowUntimedRegrabRejectsReplayedUp(replayBeforeDrain: false) }),
    ]
    let arguments = Array(CommandLine.arguments.dropFirst())
    let selected = arguments.isEmpty ? cases : cases.filter { arguments == [$0.0] }
    guard !selected.isEmpty else {
      print("usage: flx4-ownership [\(cases.map(\.0).joined(separator: "|"))]")
      exit(2)
    }
    var failed = false
    for (name, run) in selected {
      do { try run(); print("PASS \(name)") }
      catch { failed = true; print("FAIL \(name): \(error)") }
    }
    exit(failed ? 1 : 0)
  }
}
