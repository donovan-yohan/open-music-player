// Standalone no-hardware macOS probe. From the repository root:
// swiftc -swift-version 5 -import-objc-header client/macos/Runner/FLX4TransportABI.h \
//   -Xcc -Iclient/native/mix_renderer/include client/macos/Runner/FLX4TransportControl.swift \
//   client/macos/Runner/FLX4MIDIInput.swift \
//   client/macos/tests/flx4_midi_input.swift -o <scratch>/flx4-midi-input
// Only fake endpoint operations are invoked. Packet lists use real CoreMIDI memory.
import CoreMIDI
import Foundation

private struct Failure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
  if !condition() { throw Failure(message) }
}

private final class Driver: FLX4SignedTransportDriver {
  static let a = FLX4TransportControl.Assignment(owner: 1, source: 11, generation: 21,
    sourceRateHz: 48_000, baseSpeed: 1, playback: .playing)
  static let b = FLX4TransportControl.Assignment(owner: 1, source: 12, generation: 22,
    sourceRateHz: 48_000, baseSpeed: 1, playback: .playing)
  var anchor = FLX4DeckBAnchor(owner: 1, source: 12, generation: 22, outputEpoch: 31, traversal: 41)
  var lastBGesture: UInt64 = 0
  var bSpeed = 1.0
  var commands: [sq_transport_command_v1] = []
  func submitJog(owner: UInt64, command: sq_transport_command_v1, admit: () -> Bool) -> sq_transport_result {
    guard admit() else { return sq_transport_result(SQ_TRANSPORT_BUSY) }
    precondition(owner == Self.a.owner)
    commands.append(command)
    return sq_transport_result(SQ_TRANSPORT_OK)
  }
  func readTransport(owner: UInt64, into snapshot: inout sq_transport_snapshot_v1) -> sq_transport_result {
    sq_transport_result(SQ_TRANSPORT_OK)
  }
  func deckBInput() -> FLX4DeckBInput? {
    let b = Self.b
    return .init(anchor: anchor,
      assignment: .init(owner: b.owner, source: b.source, generation: b.generation,
                        sourceRateHz: b.sourceRateHz, baseSpeed: bSpeed, playback: b.playback),
      topEnabled: true, lastGesture: lastBGesture)
  }
  func submitDeckBJog(_ anchor: FLX4DeckBAnchor, command: sq_transport_command_v1, admit: () -> Bool)
    -> (result: sq_transport_result, sequence: UInt64) {
    guard admit() else { return (sq_transport_result(SQ_TRANSPORT_BUSY), 0) }
    precondition(anchor == self.anchor)
    commands.append(command)
    let sequence = UInt64(100 + commands.count)
    if command.operation == SQ_TRANSPORT_TOP_BEGIN { self.anchor.traversal = sequence }
    if command.operation == SQ_TRANSPORT_SET_BASE_SPEED { bSpeed = command.value }
    lastBGesture = max(lastBGesture, command.gesture)
    return (sq_transport_result(SQ_TRANSPORT_OK), sequence)
  }
  func revokeJogDriver(failure: sq_transport_result?) { precondition(failure == nil) }
}

private final class Clock {
  private let lock = NSLock()
  private var time: UInt64 = 1_000_000_000
  func now() -> UInt64 { lock.lock(); defer { lock.unlock() }; return time }
  func advance() -> UInt64 { lock.lock(); defer { lock.unlock() }; time += 5_000_000; return time }
}

private final class Endpoints: FLX4MIDIInput.EndpointOperations {
  typealias Property = FLX4MIDIInput.Property
  typealias Topology = FLX4MIDIInput.Topology
  static let endpoint: MIDIEndpointRef = 9
  static let entity: MIDIEntityRef = 10
  static let device: MIDIDeviceRef = 11
  var visible: [MIDIEndpointRef] = [endpoint]
  var virtual: Set<MIDIEndpointRef> = []
  var orphan: Set<MIDIEntityRef> = []
  var offline: Set<MIDIObjectRef> = []
  var overrides: [MIDIObjectRef: [Property: String]] = [:]
  var readBlocks: [MIDIReadBlock] = []
  var notify: ((Topology) -> Void)?
  var clientCreates = 0
  var clientDisposes = 0
  var attempts: [MIDIEndpointRef] = []
  var disconnects: [MIDIEndpointRef] = []
  var portDisposes = 0
  var connectOK = true
  var duringConnect: (() -> Void)?
  var afterOnlineRead: ((MIDIObjectRef) -> Void)?

  func createClient(_ notify: @escaping (Topology) -> Void) -> MIDIClientRef? {
    clientCreates += 1
    self.notify = notify
    return 1
  }
  func disposeClient(_ client: MIDIClientRef) { clientDisposes += 1 }
  func sources() -> [MIDIEndpointRef] { visible }
  func entity(for source: MIDIEndpointRef) -> MIDIEntityRef? { virtual.contains(source) ? nil : source + 1 }
  func device(for entity: MIDIEntityRef) -> MIDIDeviceRef? { orphan.contains(entity) ? nil : entity + 1 }
  func string(_ property: Property, on object: MIDIObjectRef) -> String? {
    if let value = overrides[object]?[property] { return value }
    switch property {
    case .name, .displayName, .model: return "DDJ-FLX4"
    case .manufacturer: return "AlphaTheta Corporation"
    case .driverOwner: return "com.apple.AppleMIDIUSBDriver"
    case .offline: return nil
    }
  }
  func isOnline(_ object: MIDIObjectRef) -> Bool {
    let online = !offline.contains(object)
    afterOnlineRead?(object)
    return online
  }
  func createPort(_ client: MIDIClientRef, _ read: @escaping MIDIReadBlock) -> MIDIPortRef? {
    readBlocks.append(read)
    return 2 // Deliberately reuse CoreMIDI port and endpoint refs on relisten.
  }
  func connect(_ port: MIDIPortRef, _ source: MIDIEndpointRef) -> Bool {
    attempts.append(source)
    duringConnect?()
    return connectOK
  }
  func disconnect(_ port: MIDIPortRef, _ source: MIDIEndpointRef) { disconnects.append(source) }
  func disposePort(_ port: MIDIPortRef) { portDisposes += 1 }

  func signal(_ change: Topology) throws {
    guard let notify else { throw Failure("missing client notification") }
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { notify(change); done.signal() }
    try require(done.wait(timeout: .now() + .seconds(3)) == .success, "topology callback waited on Main or signed lane")
  }
}

private final class Fixture {
  let clock = Clock()
  let control: FLX4TransportControl
  let driver = Driver()
  let ops = Endpoints()
  var input: FLX4MIDIInput!
  let ticket: FLX4TransportControl.Ticket

  init() throws {
    control = FLX4TransportControl(automatic: false, clock: clock.now, nanos: { $0 })
    control.setRoutedInput(true)
    input = FLX4MIDIInput(control: control, ops: ops, clock: clock.now)
    guard let claim = control.claimQuiescedLegacy(driver, owner: Driver.a.owner),
      case .updated(let ticket?) = control.reconfigure(claim, { _ in .accepted(Driver.a) }) else {
      throw Failure("an acknowledged assignment is required before MIDI admission")
    }
    self.ticket = ticket
  }

  deinit { input = nil; control.shutdown() }

  func send(_ messages: [[UInt8]], port index: Int = 0, at time: MIDITimeStamp? = nil) throws {
    try require(ops.readBlocks.indices.contains(index), "missing input port \(index)")
    let time = time ?? clock.advance()
    let capacity = 4096
    let bytes = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<MIDIPacketList>.alignment)
    defer { bytes.deallocate() }
    let list = bytes.bindMemory(to: MIDIPacketList.self, capacity: 1)
    var packet = MIDIPacketListInit(list)
    for message in messages {
      let next: UnsafeMutablePointer<MIDIPacket>? = message.withUnsafeBufferPointer {
        MIDIPacketListAdd(list, capacity, packet, time, $0.count, $0.baseAddress!)
      }
      guard let next else { throw Failure("unable to add real MIDI packet") }
      packet = next
    }
    ops.readBlocks[index](UnsafePointer(list), nil)
  }

  func expect(_ ops: [Int], _ message: String) throws {
    control.service()
    let commands = driver.commands.map { Int($0.operation) }
    try require(commands == ops, "\(message): expected \(ops), observed \(commands)")
  }
}

private func mainBarrier() async {
  await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
}

private func preserveTransportTicket() throws {
  let control = FLX4TransportControl(automatic: false)
  defer { control.shutdown() }
  let driver = Driver()
  guard let first = control.claimQuiescedLegacy(driver, owner: Driver.a.owner),
    case .updated(let ticket?) = control.reconfigure(first, { _ in .parked }) else {
    throw Failure("could not park an entered transport command")
  }
  let token = UUID()
  control.setForegroundAsync(true)
  control.setBindingFromAppKit(token)
  control.service()
  try require(control.ticket(for: ticket.claim) == ticket,
    "initial MIDI bind/foreground retired an entered transport ticket")
  control.invalidateInput(token)
  control.service()
  control.setForegroundAsync(false)
  control.setBindingFromAppKit(nil)
  control.service()
  guard case .updated = control.reconfigure(ticket, { _ in .accepted(Driver.a) }) else {
    throw Failure("MIDI retirement prevented the entered command's acceptance")
  }
  try require(driver.commands.isEmpty, "input lifecycle issued a non-gesture transport command")
}

@MainActor private func identity() async throws {
  let f = try Fixture()
  let ops = f.ops
  ops.virtual = [9]
  f.input.start(foreground: true)
  try require(ops.readBlocks.isEmpty, "a virtual endpoint's matching name was enough")
  ops.virtual = []
  ops.orphan = [10]
  f.input.start(foreground: true)
  try require(ops.readBlocks.isEmpty, "an entity without an owning device was admitted")
  ops.orphan = []
  let textFields: [(MIDIObjectRef, Endpoints.Property)] = [
    (9, .name), (9, .displayName), (10, .name), (11, .name),
    (11, .model), (11, .manufacturer), (11, .driverOwner),
  ]
  for (object, field) in textFields {
    ops.overrides = [object: [field: "not the observed identity"]]
    f.input.start(foreground: true)
    try require(ops.readBlocks.isEmpty, "wrong \(field) on \(object) was admitted")
  }
  ops.overrides = [:]
  for object: MIDIObjectRef in [9, 10, 11] {
    ops.offline = [object]
    f.input.start(foreground: true)
    try require(ops.readBlocks.isEmpty, "offline object \(object) was admitted")
  }
  ops.offline = []
  ops.visible = [9, 19]
  f.input.start(foreground: true)
  try require(ops.readBlocks.isEmpty, "ambiguous real matches selected a port")
  ops.visible = [9]
  try ops.signal(.removed(19, .source))
  await mainBarrier()
  try require(ops.attempts == [9], "becoming unique did not recover without a new client")
  try ops.signal(.added(.destination))
  try ops.signal(.removed(29, .source))
  await mainBarrier()
  try require(ops.attempts == [9] && ops.disconnects.isEmpty, "unrelated topology retired the binding")
  ops.visible = [9, 19]
  try ops.signal(.added(.source))
  await mainBarrier()
  try require(ops.attempts == [9] && ops.disconnects == [9] && ops.clientCreates == 1,
    "new ambiguity did not retire just the exact connection")
}

private let down: [UInt8] = [0x90, 0x36, 0x7f]
private let up: [UInt8] = [0x90, 0x36, 0]
private let rim: [UInt8] = [0xb0, 0x21, 0x42]
private let tempo: [UInt8] = [0xb0, 0, 0x7f, 0xb0, 0x20, 0x7f]
private let tempoBMin: [UInt8] = [0xb1, 0, 0, 0xb1, 0x20, 0]
private let begin = Int(SQ_TRANSPORT_TOP_BEGIN), move = Int(SQ_TRANSPORT_TOP_MOVE)
private let end = Int(SQ_TRANSPORT_TOP_END), cancel = Int(SQ_TRANSPORT_TOP_CANCEL)
private let rimStep = Int(SQ_TRANSPORT_RIM_STEP), rimReturn = Int(SQ_TRANSPORT_RIM_RETURN)
private let speed = Int(SQ_TRANSPORT_SET_BASE_SPEED)

private func browseControls() throws {
  let f = try Fixture()
  f.input.start(foreground: true)
  try f.expect([], "initial bind")
  var rev: Int64 = 1
  let a = FLX4MixerStripKey(outputEpoch: 1, source: 19, generation: 5)
  var b: FLX4MixerStripKey?
  func poll() -> [String: Any]? {
    f.control.withOwnedDriver(claim: f.ticket.claim) { _ in
      _ = f.control.pollBasicInput(visit: 1, a: a, b: b)
      return f.control.pollBrowse(visit: 1, revision: rev)
    } ?? nil
  }
  try require(poll() == nil, "arming is inert")
  try f.send([[0xb6,0x40,3],[0xb6,0x40,127],[0x96,0x47,127]])
  let turn = poll()
  try require(turn?["steps"] as? Int == 2 && turn?["action"] as? String == "turn" && poll() == nil, "relative counts; no Load behind unpainted turn")
  try f.send([[0x96,0x47,127]])
  try require(poll() == nil, "unpainted press consumes hold")
  try f.send([[0x86,0x47,4],[0x96,0x47,127]])
  let load = poll()
  try require(load?["action"] as? String == "loadB" && load?["slotB"] == nil, "vacant B uses incumbent host")
  let captured = rev
  try f.send([[0xb6,0x40,2],[0x96,0x46,127]])
  rev += 1
  let continued = poll()
  try require(continued?["revision"] as? Int64 == captured && continued?["steps"] as? Int == 2 && poll() == nil,
    "detent between highlight paint and poll must survive once, with original revision and no Load")
  try f.send([[0x86,0x46,1],[0x96,0x46,127]])
  rev += 1
  try require(poll() == nil, "changed rendered pick retires pending A")
  try f.send([[0x96,0x46,127],[0x96,0x68,127],[0x96,0x7a,127],[0xb6,0x64,2],[0xb6,0x40,64],[0x95,0x47,127]])
  try require(poll() == nil, "held, shifted, neutral and foreign controls inert")
  try f.send([[0x96,0x46,0],[0x96,0x46,127]])
  try require(poll()?["action"] as? String == "loadA", "fresh A")
  try f.send([[0x96,0x47,0],[0x96,0x47,127]])
  b = .init(outputEpoch: 1, source: 27, generation: 6)
  try require(poll() == nil, "new peer cannot take a vacant Load")
  for (note, label): (UInt8,String) in [(0x41,"open"),(0x42,"nextTab")] {
    try f.send([[0x86,0x41,1],[0x96,note,127]])
    try require(poll()?["action"] as? String == label, label)
  }
  try f.send([[0xb6,0x40,126]])
  try require(poll()?["steps"] as? Int == -2, "negative relative count")
  try f.send([[0x86,0x46,1],[0x96,0x68,127],[0x96,0x46,127]])
  try require(poll() == nil, "shifted hold cannot become a normal Load")
  try f.send([[0x96,0x68,0],[0x96,0x46,127]])
  f.input.setForeground(false)
  try f.expect([], "focus cutoff")
  f.input.setForeground(true)
  try f.expect([], "focus restored")
  try require(poll() == nil, "queued Load does not replay on resume")
  try f.send([[0x96,0x46,127]])
  try require(poll() == nil, "resume cannot rearm a held Load")
  try f.send([[0x86,0x46,1],[0x96,0x46,127]])
  try require(poll()?["action"] as? String == "loadA", "rearmed after fresh release")
  try f.expect([], "browser did not submit a transport command")
}

private func buttonLifetimes(rebind: Bool) throws {
  let f = try Fixture()
  f.input.start(foreground: true)
  try f.expect([], "initial button binding")
  let a = FLX4MixerStripKey(outputEpoch: 1, source: 19, generation: 5)
  let downs: [[UInt8]] = [[0x96,0x46,127], [0x90,0x0b,127], [0x90,0x54,127],
    [0x90,0x0c,127], [0x90,0x10,127], [0x97,0,127]]
  let ups = downs.map { [$0[0], $0[1], UInt8(0)] }
  let expected = ["loadA", "play", "pfl", "cuePress", "in", "pad"].sorted()
  func offers() -> [String] {
    f.control.withOwnedDriver(claim: f.ticket.claim) { _ in
      var result = [String]()
      for _ in 0..<8 {
        guard let intent = f.control.pollBasicInput(visit: 1, a: a, b: nil, pflInput: true) else { break }
        let fields = intent.fields
        result.append(fields["operation"] as? String ?? (fields["pad"] == nil ? "play" : "pad"))
      }
      f.control.registerTransportCue(.a, key: a, traversal: 7)
      f.control.registerLoop(.a, key: a, traversal: 7, markSequence: 0, four: "four")
      if let label = f.control.pollBrowse(visit: 1, revision: 3)?["action"] as? String { result.append(label) }
      return result.sorted()
    } ?? []
  }
  try require(offers().isEmpty, "initially inert")
  try f.send(downs)
  try require(offers() == expected, "all initial contacts are distinct")
  if rebind {
    f.input.stop()
    f.input.start(foreground: true)
    try f.expect([], "replacement port")
    try require(offers().isEmpty, "binding did not replay old offers")
    try f.send(downs, port: 0)
    try require(offers().isEmpty, "retired port cannot install a hold")
    try f.send(downs, port: 1)
    try require(offers() == expected, "first downs on replacement port lost to old contacts")
    try f.send(ups, port: 0)
    try f.send(downs, port: 1)
    try require(offers().isEmpty, "retired release cannot clear successor holds")
  } else {
    func reopen() throws -> (before: UInt64, during: UInt64) {
      f.control.setRoutedInput(false); f.control.service()
      let stale = f.clock.advance()
      let entered = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
      DispatchQueue.global().async {
        _ = f.control.withOwnedDriver(claim: f.ticket.claim) { _ in
          entered.signal(); _ = finish.wait(timeout: .now() + .seconds(4))
        }
      }
      let during: UInt64
      do {
        defer { finish.signal() }
        try require(entered.wait(timeout: .now() + .seconds(3)) == .success, "lane hold")
        _ = f.clock.advance(); f.control.setRoutedInput(true)
        during = f.clock.advance(); _ = f.clock.advance()
      }
      f.control.service()
      return (stale, during)
    }
    let (stale, during) = try reopen()
    try require(offers().isEmpty, "reopening cannot mint offers")
    try f.send(ups, at: stale)
    try f.send(downs)
    try require(offers().isEmpty, "pre-request releases cannot rearm held contacts")
    // A later edge supersedes the delayed release at 'during'.
    try f.send(ups, at: during)
    try f.send(downs)
    try require(offers().isEmpty, "older releases cannot clear newer contacts")
    // Reproduce the useful delayed-release order with no intervening edge.
    let releaseTime = try reopen().during
    try require(offers().isEmpty, "settlement is inert")
    try f.send(ups, at: releaseTime)
    try require(offers().isEmpty, "a delayed release is not an offer")
    try f.send(downs)
    try require(offers() == expected, "release between request and settle was dropped on delayed delivery")
    try f.send(ups)
    let closedDown = try reopen().during
    try require(offers().isEmpty, "third settlement")
    try f.send(downs, at: closedDown)
    try f.send(downs)
    try require(offers().isEmpty, "pre-settle downs suppress repeats but do not mint offers")
    try f.send(ups + downs)
    try require(offers() == expected, "fresh release/down after suppressed repeat")
  }
}

private func nativeControls() throws {
  let f = try Fixture()
  f.input.start(foreground: true)
  try f.expect([], "bind did not itself submit a command")
  let first = f.clock.advance()
  try f.send([rim, down, [0xb0, 0x22, 0x43]], at: first)
  try f.expect([begin], "initial same-tick rim/down/top must begin, not bend")
  try f.expect([begin, move], "first top target must survive the Begin turn")
  let forward = f.driver.commands[1]
  try require(forward.event_time_ns == first && forward.value > 0 && forward.event_order == 2,
    "first half-turn did not retain its time, sign and order")
  let second = f.clock.advance()
  try f.send([[0xb0, 0x22, 0x3d]], at: second)
  try f.expect([begin, move, move], "reverse top target")
  let reverse = f.driver.commands[2]
  try require(reverse.event_time_ns == second && reverse.value < 0 && reverse.event_order == 3 &&
    reverse.gesture == forward.gesture && reverse.source_id == Driver.a.source,
    "reverse half-turn did not stay on the original groove")
  var expected = [begin, move, move, end]
  try f.send([up])
  try f.expect(expected, "release ends the top hold")
  try f.send([[0xb0, 0x20, 0x7f], [0x90, 0x0b, 0x7f], [0x90, 0x0c, 0x7f], [0xb6, 0x1f, 0x7f]])
  try f.expect(expected, "standalone LSB, Play/Cue and mixer are not native transport input")
  try f.send([tempo, tempoBMin])
  expected += [speed, speed]
  try f.expect(expected, "absolute tempos target only the two accepted decks")
  try require(f.driver.commands[4].value == 1.16 && f.driver.commands[4].source_id == Driver.a.source &&
    f.driver.commands[5].value == 0.84 && f.driver.commands[5].source_id == Driver.b.source,
    "absolute tempo values or slot identities changed")
  try f.send([rim])
  expected += [rimStep]
  try f.expect(expected, "free rim bends A")
  try require(f.driver.commands.last!.value > 1.16, "rim did not bend relative to accepted tempo")
  for _ in 0..<17 { _ = f.clock.advance() }
  expected += [rimReturn]
  try f.expect(expected, "rim returns without another MIDI packet")
  try f.send([[0x91, 0x36, 0x7f], [0xb1, 0x22, 0x3e]])
  try f.expect(expected + [begin], "B top begins on its existing signed anchor")
  try f.expect(expected + [begin, move], "B first detent survives Begin receipt")
  try f.send([[0x81, 0x36, 0]])
  try f.expect(expected + [begin, move, end], "B note-off releases top")
  try require(f.driver.commands.suffix(3).allSatisfy { $0.source_id == Driver.b.source }, "B touched A")
  let split = try Fixture()
  split.input.start(foreground: true)
  try split.expect([], "publish both MIDI assignments before first packet")
  try split.send([tempoBMin])
  try split.expect([speed], "B min control before split packets")
  try split.send([[0xb0, 0, 0x40], [0xb1, 0, 0x40]])
  try split.expect([speed], "an MSB without its LSB is not a tempo target")
  try split.send([[0xb1, 0x20, 0], [0xb0, 0x20, 1]])
  try split.expect([speed, speed, speed], "split pairs preserve center and low-bit motion")
  try require(split.driver.commands[1].value == 1 + (1.16 - 1) / 8191 &&
    split.driver.commands[2].value == 1, "each deck kept its own complete 14-bit value")
}

private func foreground() throws {
  let f = try Fixture()
  f.input.start(foreground: false)
  try f.expect([], "initial background bind")
  try f.send([down, tempo, tempoBMin])
  try f.expect([], "initial background must suppress both decks")
  f.input.start(foreground: true)
  try f.expect([], "activation must not play or restore suppressed input")
  try f.send([down, rim])
  try f.expect([], "activation must not reinterpret a held top")
  try f.send([up, down])
  try f.expect([begin], "fresh same-tick up/down after foreground")
  try f.send([[0xb0, 0x22, 0x42], tempo])
  f.input.setForeground(false) // No signed drain has accepted either pending target.
  try f.expect([begin, cancel], "resign drops pending motion/tempo and returns the original lease")
  f.input.start(foreground: true)
  try f.expect([begin, cancel], "return did not send Play or open a new input port")
  try f.send([down])
  try f.expect([begin, cancel], "resign/reveal cannot regrab a continuously held top")
  try f.send([up, tempo])
  try f.expect([begin, cancel, speed], "the already accepted deck remains controllable after reveal")
  try require(f.ops.attempts == [9] && f.control.ticket(for: f.ticket.claim) == f.ticket,
    "foreground changed port or transport ticket")
}

@MainActor private func unrelatedArrival() async throws {
  let f = try Fixture()
  f.input.start(foreground: true)
  try f.expect([], "initial port")
  try f.send([down, [0x91, 0x36, 0x7f]])
  try f.expect([begin, begin], "both decks have accepted top holds")
  let gestures = f.driver.commands.map(\.gesture)
  f.ops.visible = [9, 29]
  f.ops.virtual = [29]
  f.ops.overrides = [29: [.name: "Unrelated Virtual Source"]]
  try f.ops.signal(.added(.source))
  try f.expect([begin, begin], "a foreign arrival cannot cancel either hold before enumeration")
  await mainBarrier()
  try f.expect([begin, begin], "a unique unchanged FLX4 must retain both holds")
  try f.ops.signal(.identityChanged(29, .source))
  await mainBarrier()
  try f.expect([begin, begin], "a foreign identity change cannot cancel either hold")
  try require(f.ops.attempts == [9] && f.ops.disconnects.isEmpty, "foreign arrival rebound the same FLX4")
  try f.send([[0xb0, 0x22, 0x42], [0xb1, 0x22, 0x3e]])
  try f.expect([begin, begin, move, move], "original port still drives both captured gestures")
  try require(Array(f.driver.commands.suffix(2).map(\.gesture)) == gestures,
    "foreign arrival changed either gesture identity")
  try f.send([up, [0x81, 0x36, 0]])
  try f.expect([begin, begin, move, move, end, end], "both original gestures finish normally")
  try require(f.control.ticket(for: f.ticket.claim) == f.ticket, "foreign arrival changed the transport ticket")
}

@MainActor private func topologyChangesRetireOnlyTheAffectedBinding() async throws {
  let f = try Fixture()
  f.input.start(foreground: true)
  try f.expect([], "initial port")
  try f.send([down])
  try f.expect([begin], "known source holds before going offline")
  f.ops.offline = [11]
  try f.ops.signal(.identityChanged(11, .device))
  try f.expect([begin, cancel], "known device loss must cut the input before Main runs")
  await mainBarrier()
  try require(f.ops.disconnects == [9], "offline incumbent must be disconnected")
  f.ops.offline = []
  try f.ops.signal(.identityChanged(11, .device))
  await mainBarrier()
  try f.expect([begin, cancel], "online again must not revive a hold")
  try f.send([up, down, [0x91, 0x36, 0x7f]], port: 1)
  try f.expect([begin, cancel, begin, begin], "fresh connection can hold both decks")
  f.ops.visible = [9, 19]
  try f.ops.signal(.added(.source))
  await mainBarrier()
  try f.expect([begin, cancel, begin, begin, cancel, cancel], "a confirmed second match retires both holds")
  try f.send([tempo, down], port: 1)
  try f.expect([begin, cancel, begin, begin, cancel, cancel], "ambiguous topology refuses the retired callback")
  try require(f.ops.attempts == [9, 9] && f.ops.disconnects == [9, 9], "ambiguity must not select either source")
}

@MainActor private func transientSecondMatchDoesNotDisconnect() async throws {
  let f = try Fixture()
  f.input.start(foreground: true)
  try f.expect([], "initial port")
  try f.send([down, [0x91, 0x36, 0x7f]])
  try f.expect([begin, begin], "both holds are live before the topology scan")
  f.ops.visible = [9, 19]
  let notify = f.ops.notify!
  f.ops.afterOnlineRead = { [weak ops = f.ops] object in
    guard let ops, object == 21 else { return }
    ops.afterOnlineRead = nil
    ops.visible = [9]
    // The old scan has already sampled the second match's last property.
    notify(.removed(19, .source))
  }
  try f.ops.signal(.added(.source))
  await mainBarrier()
  await mainBarrier()
  try require(f.ops.afterOnlineRead == nil, "the scan never reached the second match")
  try f.expect([begin, begin], "the obsolete two-match scan must not cancel the incumbent")
  try require(f.ops.attempts == [9] && f.ops.disconnects.isEmpty, "the obsolete scan disconnected the incumbent")
  try f.send([up, [0x81, 0x36, 0]])
  try f.expect([begin, begin, end, end], "the original port still completes both holds")
}

@MainActor private func reconnect() async throws {
  let f = try Fixture()
  f.input.start(foreground: true)
  try f.expect([], "initial port")
  try f.send([down])
  try f.expect([begin], "original port drives touch")
  try f.send([[0xb0, 0x22, 0x42]])
  f.ops.visible = []
  try f.ops.signal(.removed(11, .device))
  // Still on the initiating Main turn. The original port is still connected.
  try require(f.ops.disconnects.isEmpty, "Main reconciliation ran before the cutoff check")
  try f.send([[0xb0, 0x22, 0x43], tempo])
  try f.expect([begin, cancel], "unplug cuts both queued and new work before Main and sends owed cancel")
  await mainBarrier()
  try require(f.ops.disconnects == [9] && f.ops.portDisposes == 1, "unplug did not dispose just the old port")
  f.ops.visible = [9]
  try f.ops.signal(.added(.source))
  await mainBarrier()
  try f.expect([begin, cancel], "hotplug is not Play")
  try f.send([tempo, down], port: 0) // Same endpoint and port refs, different callback UUID.
  try f.expect([begin, cancel], "retained old port block crossed reused refs")
  try f.send([tempo], port: 1, at: 1) // A current port cannot carry a pre-bind packet.
  try f.expect([begin, cancel], "pre-port timestamp survived rebind")
  try f.send([tempo], port: 1)
  try f.expect([begin, cancel, speed], "hotplug uses the currently ACKed assignment without replaying Play")
  try f.ops.signal(.identityChanged(11, .device)) // Leave one reconciliation queued across stop/start.
  f.input.stop()
  f.input.start(foreground: true)
  await mainBarrier()
  try require(f.ops.attempts == [9, 9, 9] && f.ops.clientCreates == 1 && f.ops.clientDisposes == 0,
    "a stale reconciliation or relisten recreated the port/client")
  try f.send([down], port: 1)
  try f.expect([begin, cancel, speed], "old listener had rights after relisten")
  try f.send([down], port: 2)
  try f.expect([begin, cancel, speed, begin], "fresh listener did not recover")
  f.control.parkOwnedDriver(f.ticket.claim)
  try f.expect([begin, cancel, speed, begin, cancel], "signed route still retires its lease")
  try f.send([up, down, tempo], port: 2)
  try f.expect([begin, cancel, speed, begin, cancel], "an active port cannot revive a parked route")
  f.input = nil
  try require(f.ops.clientDisposes == 1 && f.ops.disconnects == [9, 9, 9] && f.ops.portDisposes == 3,
    "owner teardown didn't release just the retained client and its last port")
}

@MainActor private func cutoffBeforeSignedBind() async throws {
  let f = try Fixture()
  let entered = DispatchSemaphore(value: 0)
  let release = DispatchSemaphore(value: 0)
  let hold = DispatchWorkItem { [control = f.control, claim = f.ticket.claim] in
    _ = control.withOwnedDriver(claim: claim) { _ in
      entered.signal()
      _ = release.wait(timeout: .now() + .seconds(10))
    }
  }
  DispatchQueue.global().async(execute: hold)
  do {
    defer { release.signal() }
    try require(entered.wait(timeout: .now() + .seconds(3)) == .success, "signed lane did not enter hold")
    f.input.start(foreground: true)
    f.ops.visible = []
    try f.ops.signal(.removed(9, .source))
  }
  try f.expect([], "signed lane has settled the queued binding while Main is still held")
  try f.send([tempo, down])
  try f.expect([], "an invalidated pending binding cannot be published by the signed lane")
  try require(f.ops.disconnects.isEmpty, "test must sample before Main disposes the port")
  await mainBarrier()
  try require(f.ops.disconnects == [9], "cutoff did not wake Main reconciliation")
}

@MainActor private func failedOrRacedConnect() async throws {
  let f = try Fixture()
  f.ops.connectOK = false
  f.input.start(foreground: true)
  try f.send([tempo])
  try f.expect([], "a connect failure never publishes its callback")
  try require(f.ops.portDisposes == 1 && f.ops.disconnects.isEmpty, "failure did not dispose unopened port")
  f.ops.connectOK = true
  var topologyError: Error?
  f.ops.duringConnect = {
    f.ops.visible = []
    do { try f.ops.signal(.removed(10, .entity)) } catch { topologyError = error }
  }
  f.input.start(foreground: true)
  f.ops.duringConnect = nil
  if let topologyError { throw topologyError }
  try f.send([tempo], port: 1)
  try f.expect([], "a connection racing relevant topology cannot publish")
  await mainBarrier()
  try require(f.ops.portDisposes == 2 && f.ops.disconnects == [9], "raced connection was not torn down")
  f.ops.visible = [9]
  try f.ops.signal(.added(.source))
  await mainBarrier()
  try f.expect([], "retry bind does not alter transport")
  try f.send([tempo], port: 2)
  try f.expect([speed], "fresh port didn't recover after refused/raced connects")
}

@main private enum Probe {
  @MainActor static func main() async {
    do {
      try preserveTransportTicket()
      print("PASS transport ticket survives MIDI lifecycle")
      try await identity()
      print("PASS exact device identity and ambiguous discovery")
      try browseControls()
      print("PASS signed FLX4 browse and both Load packet paths, held/shifted/stale refusal")
      try buttonLifetimes(rebind: true)
      print("PASS new binding owns fresh browse, play, PFL, CUE, loop and pad contacts")
      try buttonLifetimes(rebind: false)
      print("PASS request-time release and settlement-time offer cutoffs")
      try nativeControls()
      print("PASS native touch, first half-turn ordering, reverse, rim and absolute tempo")
      try foreground()
      print("PASS initial foreground, resign, physical release and recovery")
      try await unrelatedArrival()
      print("PASS unrelated source arrival preserves both live gestures")
      try await topologyChangesRetireOnlyTheAffectedBinding()
      print("PASS known device loss and confirmed ambiguity cut the bound port")
      try await transientSecondMatchDoesNotDisconnect()
      print("PASS a removal during enumeration discards the stale ambiguity")
      try await reconnect()
      print("PASS pre-Main cutoff, hotplug, relisten, route retirement and owner disposal")
      try await cutoffBeforeSignedBind()
      print("PASS topology revokes a binding pending on the signed lane")
      try await failedOrRacedConnect()
      print("PASS failed and raced connects never publish their callbacks")
    } catch {
      print("FAIL \(error)")
      exit(1)
    }
  }
}
