// From client/macos, compile the standalone no-HAL wire probe with:
// MACOSX_DEPLOYMENT_TARGET=11.0 swiftc -swift-version 5 -D SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS \
//   -I ../native/mix_renderer/include -import-objc-header Runner/FLX4TransportABI.h \
//   Runner/FLX4TransportControl.swift Runner/SignedQueueTransport.swift \
//   RunnerTests/SignedQueuePlayedProbe.swift -o <scratch>/played
// Run: played <no-HAL fake dylib> <empty owned fixture directory> <mode>.
import Darwin
import Foundation

private typealias Wire = [String: Any]
private typealias Runner = SignedQueueTransport

private func check(_ value: Bool, _ why: @autoclosure () -> String, line: UInt = #line) {
  guard !value else { return }
  FileHandle.standardError.write(Data("FAIL \(line): \(why())\n".utf8))
  exit(1)
}

// Write each observed record before an assertion can exit the process. Failure
// may originate in a C-facing callback, which cannot unwind through main.
private final class TraceFile {
  private let handle: FileHandle

  init(_ url: URL) throws {
    try Data().write(to: url, options: .withoutOverwriting)
    handle = try FileHandle(forWritingTo: url)
  }

  func line(_ data: Data) {
    do { try handle.write(contentsOf: data + Data([10])) }
    catch { check(false, "writing probe evidence: \(error)") }
  }

  func json(_ fields: Wire) {
    do { line(try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) }
    catch { check(false, "encoding probe evidence: \(error)") }
  }
}

private func until<T>(_ why: String, _ step: () throws -> T?) rethrows -> T {
  let deadline = DispatchTime.now() + .seconds(5)
  while DispatchTime.now() < deadline {
    if let result = try step() { return result }
    RunLoop.main.run(until: Date().addingTimeInterval(0.002))
  }
  check(false, "timeout: \(why)"); exit(1)
}

private struct Endpoint {
  let render: @convention(c) (UInt32) -> Int32
  let sample: @convention(c) (UInt32) -> Float
  let calls: @convention(c) (UInt32) -> UInt32
  let hold: @convention(c) (UInt32, UInt32) -> Int32
  let finish: @convention(c) () -> Void
  let closeGate: @convention(c) () -> Int32
  let setResult: @convention(c) (UInt32, Int32, Int32) -> Int32

  init(_ api: SignedQueueNativeAPI, path: String) {
    func load<T>(_ name: String, _ type: T.Type) -> T {
      var image = Dl_info()
      guard let p = dlsym(api.image.handle, "sq_ffi_test_" + name), dladdr(p, &image) == 1,
        let filename = image.dli_fname,
        URL(fileURLWithPath: String(cString: filename)).resolvingSymlinksInPath().path == path else {
        fatalError("exact no-HAL fake required: \(name)")
      }
      return unsafeBitCast(p, to: type)
    }
    let reset = load("reset", (@convention(c) () -> Int32).self)
    check(reset() == 0, "reset exact fake")
    render = load("callback", type(of: render)); sample = load("sample", type(of: sample))
    calls = load("calls", type(of: calls)); hold = load("hold_signed", type(of: hold))
    finish = load("finish_block", type(of: finish)); closeGate = load("wait_signed_close_gate", type(of: closeGate))
    setResult = load("set_result", type(of: setResult))
    print("loaded \(path)")
  }

  func step(_ count: UInt32 = 17) { check(render(count) == 0, "fake callback") }
}

private struct WAV {
  let variant: Int
  func sample(_ frame: Int, _ channel: Int) -> Float {
    let w = [[29, 67], [101, 83], [19, 43]][variant][channel]
    let b = [[4200, -5300], [-7100, 7000], [1900, -2100]][variant][channel]
    return Float(b + frame * w % 4093) / 32768
  }
  func write(_ url: URL) throws {
    let frames: UInt32 = 65_536
    var data = Data()
    func text(_ s: String) { data.append(contentsOf: s.utf8) }
    func n<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    text("RIFF"); n(36 + 4 * frames); text("WAVEfmt "); n(UInt32(16)); n(UInt16(1)); n(UInt16(2))
    n(UInt32(48000)); n(UInt32(192000)); n(UInt16(4)); n(UInt16(16)); text("data"); n(4 * frames)
    for frame in 0..<Int(frames) { for channel in 0..<2 { n(Int16(sample(frame, channel) * 32768)) } }
    try data.write(to: url, options: .withoutOverwriting)
  }
}

// Forward to the selected real image. An explicitly refused reader open and a
// held reader never manufacture a nonempty native receipt.
private final class Forward {
  static var instance: Forward!
  let api: SignedQueueNativeAPI
  let io: Endpoint
  let refuseOpen: Bool
  let smallBlock: Bool
  let refuseFirstRelease: Bool
  private let nativeTrace: TraceFile
  private let gate = NSLock()
  private var held = false

  private var _opens = 0
  private var _releases = 0
  private var _releaseAttempts = 0
  private var _nativeReads = 0
  private var _plays: [UInt64] = []
  private var _records: [sq_transport_master_contribution_v1] = []

  init(_ api: SignedQueueNativeAPI, _ io: Endpoint, refuseOpen: Bool, smallBlock: Bool, refuseFirstRelease: Bool,
       nativeTrace: TraceFile) {
    self.api = api; self.io = io; self.refuseOpen = refuseOpen; self.smallBlock = smallBlock
    self.refuseFirstRelease = refuseFirstRelease
    self.nativeTrace = nativeTrace
  }
  func holdReads(_ value: Bool) { gate.withLock { held = value } }

  var opens: Int { gate.withLock { _opens } }
  var releases: Int { gate.withLock { _releases } }
  var releaseAttempts: Int { gate.withLock { _releaseAttempts } }
  var nativeReads: Int { gate.withLock { _nativeReads } }
  var plays: [UInt64] { gate.withLock { _plays } }
  var records: [sq_transport_master_contribution_v1] { gate.withLock { _records } }

  func open(_ host: OpaquePointer, _ owner: UInt64, _ epoch: UInt64,
            _ out: UnsafeMutablePointer<OpaquePointer?>) -> sq_transport_result {
    check(io.calls(0) == io.calls(3) && io.calls(1) == io.calls(3), "reader opens before platform open/start for this host")
    gate.withLock { _opens += 1 }
    let result = api.masterReader!.open(host, owner, refuseOpen ? epoch ^ 1 : epoch, out)
    if refuseOpen {
      check(result == SQ_TRANSPORT_STALE_EPOCH && out.pointee == nil, "real open refusal adopts no handle")
    }
    return result
  }
  func next(_ reader: OpaquePointer, _ owner: UInt64, _ epoch: UInt64,
            _ out: UnsafeMutablePointer<sq_transport_master_contribution_v1>) -> sq_transport_result {
    if gate.withLock({ held }) { out.pointee = .init(); return sq_transport_result(SQ_TRANSPORT_OK) }
    gate.withLock { _nativeReads += 1 }
    let result = api.masterReader!.next(reader, owner, epoch, out)
    let r = out.pointee
    if r.source_id != 0 {
      gate.withLock {
        _records.append(r)
        nativeTrace.json(["outputEpoch": r.output_stream_epoch, "sourceId": r.source_id,
          "generation": r.generation, "assignmentSequence": r.assignment_sequence,
          "traversalRevision": r.traversal_revision, "structuralSequence": r.structural_sequence,
          "outputFrame": r.output_frame, "slot": r.slot, "reserved": r.reserved])
      }
    }
    return result
  }
  func release(_ reader: UnsafeMutablePointer<OpaquePointer?>, _ owner: UInt64) -> sq_transport_result {
    let attempt = gate.withLock { _releaseAttempts += 1; return _releaseAttempts }
    let original = reader.pointee
    let wrongOwner = refuseFirstRelease && attempt == 1
    let result = api.masterReader!.release(reader, wrongOwner ? (owner == 1 ? 2 : 1) : owner)
    if wrongOwner {
      check(result == SQ_TRANSPORT_WRONG_OWNER && reader.pointee == original, "real release refusal preserves exact handle")
    }
    if result == SQ_TRANSPORT_OK { gate.withLock { _releases += 1 } }
    return result
  }
  func control(_ host: OpaquePointer, _ owner: UInt64, _ command: UnsafePointer<sq_transport_command_v1>,
               _ sequence: UnsafeMutablePointer<UInt64>) -> sq_transport_result {
    let result = api.control(host, owner, command, sequence)
    if result == SQ_TRANSPORT_OK && command.pointee.operation == SQ_TRANSPORT_PLAY {
      gate.withLock { _plays.append(sequence.pointee) }
    }
    return result
  }

  func wrapped() -> SignedQueueNativeAPI {
    let create: SignedQueueNativeAPI.Create = { owner, rate, block, out in
      let f = Forward.instance!
      // The pinned fake buffer is only 256 frames. Make the terminal control
      // straddle two real native pulls without changing returned PCM or timing.
      return f.api.create(owner, rate, f.smallBlock ? 16 : block, out)
    }
    var result = SignedQueueNativeAPI(image: api.image, create: create, attach: api.attach,
      poll: api.poll, detach: api.detach, openPaused: api.openPaused, startOutput: api.startOutput,
      control: { Forward.instance.control($0, $1, $2, $3) }, snapshot: api.snapshot, close: api.close,
      terminalClose: api.terminalClose,
      twoSlot: api.twoSlot, mixer: api.mixer, headphoneRoute: api.headphoneRoute, manualLoop: api.manualLoop,
      hotCue: api.hotCue)
    result.replacement = api.replacement
    result.vacantReplacement = api.vacantReplacement
    result.vacantClose = api.vacantClose
    result.playPause = api.playPause
    if api.masterReader != nil {
      result.masterReader = .init(open: { Forward.instance.open($0, $1, $2, $3) },
        next: { Forward.instance.next($0, $1, $2, $3) }, release: { Forward.instance.release($0, $1) })
    }
    return result
  }
}

@main private enum SignedQueuePlayedProbe {
  static func main() throws {
    let args = CommandLine.arguments
    check(args.count == 4, "fake image, empty fixture dir, mode")
    let path = URL(fileURLWithPath: args[1]).resolvingSymlinksInPath().path
    let api = try SignedQueueNativeAPI.load(URL(fileURLWithPath: path))
    let io = Endpoint(api, path: path)
    let mode = args[3]
    let finalCase = ["final", "close-refused", "release-refused"].contains(mode)
    let dir = URL(fileURLWithPath: args[2], isDirectory: true)
    let wireTrace = try TraceFile(dir.appendingPathComponent("wire.ndjson"))
    let nativeTrace = try TraceFile(dir.appendingPathComponent("native.ndjson"))
    let pcmTrace = try TraceFile(dir.appendingPathComponent("pcm.csv"))
    pcmTrace.line(Data("phase,frame,channel,actual,expected".utf8))
    let forward = Forward(api, io, refuseOpen: mode == "reader-refused", smallBlock: finalCase,
      refuseFirstRelease: mode == "release-refused", nativeTrace: nativeTrace)
    Forward.instance = forward
    let wrapped = forward.wrapped()
    let aFile = dir.appendingPathComponent("a.wav"), a = WAV(variant: 0)
    try a.write(aFile)
    let control = FLX4TransportControl(automatic: false)
    control.setForeground(true); control.setBinding(UUID())
    let runner = Runner.forNoHALTests(control: control, load: { wrapped },
      discoverHeadphones: { fatalError("no OS inventory") })
    let aTicket = "db2a5171-5dee-4d42-9390-24275fe682bf"

    func send(_ method: String, _ fields: Wire, _ reply: @escaping Runner.Reply) -> Bool {
      runner.handle(method, fields) { result in
        var record: Wire = ["method": method, "request": fields]
        switch result {
        case .success(let value): record["success"] = value
        case .failure(let failure):
          record["failure"] = ["code": failure.code, "details": failure.details]
        }
        wireTrace.json(record)
        reply(result)
      }
    }
    defer {
      print("native opens=\(forward.opens) next=\(forward.nativeReads) records=\(forward.records.count) releaseAttempts=\(forward.releaseAttempts) releases=\(forward.releases) platformCloses=\(io.calls(3))")
    }
    func call(_ method: String, _ fields: Wire, pump: () -> Void = {}) throws -> Wire {
      var reply: Result<Wire, SignedQueueError>?
      check(send(method, fields) { reply = $0 }, "unknown Runner method \(method)")
      return try until(method) { () -> Result<Wire, SignedQueueError>? in
        if let reply { return reply }
        pump()
        return nil
      }.get()
    }
    func refuse(_ code: String, _ body: () throws -> Wire) throws {
      do { let result = try body(); check(false, "expected \(code), got \(result)") }
      catch let e as SignedQueueError { check(e.code == code, "expected \(code), got \(e.code)") }
    }
    var rendered: Int64 = 0
    func step(_ frames: UInt32 = 17) { io.step(frames); rendered += Int64(frames) }
    func pump() { if io.calls(1) > io.calls(3) { step() } }
    func pcm(_ phase: String, _ frames: Int, _ left: (WAV, Int)? = nil, _ right: (WAV, Int)? = nil,
             tail: Int = 0) {
      for f in 0..<(frames + tail) { for c in 0..<2 {
        let expected: Float = f < frames ?
          (left.map { $0.0.sample($0.1 + f, c) } ?? 0) + (right.map { $0.0.sample($0.1 + f, c) } ?? 0) : 0
        let actual = io.sample(UInt32(2 * f + c))
        pcmTrace.line(Data("\(phase),\(f),\(c),\(actual),\(expected)".utf8))
        check(actual.bitPattern == expected.bitPattern, "\(phase) exact PCM \(f)/\(c): \(actual) != \(expected)")
      } }
    }

    func opening(_ ticket: String? = nil) throws -> String {
      var fields: Wire = ["sourceId": 71, "generation": 1, "baseRate": 1.0, "localFileAuthorized": true, "path": aFile.path]
      if let ticket { fields["playedTicket"] = ticket }
      return try call("prepare", fields)["token"] as! String
    }
    try refuse("invalid_arguments") { ["token": try opening("not-a-ticket")] }
    let token = try opening(mode == "not-requested" ? nil : aTicket)
    func request(_ method: String, _ extra: Wire = [:], pump: () -> Void = {}) throws -> Wire {
      try call(method, ["token": token].merging(extra) { _, right in right }, pump: pump)
    }
    let noReader = ["unavailable", "not-requested", "partial-symbols"].contains(mode)
    let availability = noReader || mode == "reader-refused" ? "unavailable" : "available"
    let initial = try request("playedRead")
    check(initial["status"] as? String == (noReader ? "unavailable" : "pending") &&
      initial["outputEpoch"] == nil && initial["finished"] as? Bool == false && forward.opens == 0,
      "no reader epoch before output ownership")
    let activated = try request("activate", ["sourceFrame": 0], pump: pump)
    func int(_ w: Wire, _ key: String) -> Int64 { w[key] as! Int64 }
    let epoch = int(activated, "outputEpoch")
    func read(_ selected: String = token, _ chosen: Int64 = epoch) throws -> Wire {
      try call("playedRead", ["token": selected, "outputEpoch": chosen])
    }
    func page(_ read: Wire) -> [Wire] { read["receipts"] as! [Wire] }
    func ack(_ through: Int64, final: Bool = false, token selected: String = token, epoch chosen: Int64 = epoch) throws -> Wire {
      try call("playedAck", ["token": selected, "outputEpoch": chosen, "through": through, "final": final])
    }
    func equal(_ lhs: [Wire], _ rhs: [Wire]) -> Bool { NSArray(array: lhs).isEqual(to: rhs) }
    func verify(_ wire: Wire, raw: sq_transport_master_contribution_v1, id: Int64, slot: String, generation: Int64,
                sequence: Int64, traversal: Int64, frame: Int64, ticket: String?) {
      check(int(wire, "receiptId") == id && int(wire, "outputEpoch") == epoch &&
        int(wire, "sourceId") == 71 && int(wire, "generation") == generation && wire["slot"] as? String == slot &&
        int(wire, "assignmentSequence") == sequence && int(wire, "traversalRevision") == traversal &&
        int(wire, "outputFrame") == frame && wire["playedTicket"] as? String == ticket &&
        wire["binding"] as? String == (ticket == nil ? "unbound" : "bound"), "exact producing owner ticket \(wire)")
      check(raw.source_id == 71 && raw.output_stream_epoch == UInt64(epoch) && raw.generation == UInt64(generation) &&
        raw.assignment_sequence == UInt64(sequence) && raw.traversal_revision == UInt64(traversal) &&
        raw.structural_sequence == UInt64(int(wire, "structuralSequence")) && raw.output_frame == UInt64(frame) &&
        raw.slot == (slot == "A" ? 0 : 1) && raw.reserved == 0, "wire preserves actual native record")
      let json = try! JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys])
      print("receipt \(String(decoding: json, as: UTF8.self))")
    }
    func startPlay(_ method: String = "play", _ args: Wire = [:]) -> () throws -> Wire {
      let before = forward.plays.count
      var reply: Result<Wire, SignedQueueError>?
      check(send(method, ["token": token].merging(args) { _, right in right }) { reply = $0 }, "Play dispatch")
      _ = until("real Play FIFO admission") { forward.plays.count == before + 1 ? true : nil }
      check(reply == nil, "Play reply is pending before callback consumption")
      return { try until("Play reply") { try reply?.get() } }
    }

    let ready = try read()
    check(ready["status"] as? String == availability && page(ready).isEmpty, "paused output never credits")
    if ready["outputEpoch"] != nil {
      try refuse("stale_epoch") { try read(token, epoch + 1) }
      try refuse("stale_epoch") { try ack(0, epoch: epoch + 1) }
    }
    try refuse("stale_lease") { try read(UUID().uuidString, epoch) }
    if availability == "unavailable" {
      let finish = startPlay(); step(); pcm(mode, 17, (a, 0)); _ = try finish()
      check(try page(read()).isEmpty && forward.opens == (noReader ? 0 : 1) && forward.nativeReads == 0,
        "optional failure never guesses or retries")
      check(try request("close")["drained"] as? Bool == true && forward.releases == 0, "unchanged close")
      let final = try request("playedRead")
      let reason = mode == "reader-refused" ? "reader_refused" : mode == "not-requested" ? "not_requested" : "symbols_unavailable"
      check(final["finished"] as? Bool == true && final["status"] as? String == "unavailable" &&
        final["reason"] as? String == reason && (final["outputEpoch"] == nil) == noReader, "closed unavailable")
      var args: Wire = ["through": 0, "final": true]
      if noReader { try refuse("stale_epoch") { try ack(0, final: true) } }
      else { args["outputEpoch"] = epoch }
      check(try request("playedAck", args)["finalAcknowledged"] as? Bool == true, "ACK the actual epoch shape")
      print("PASS \(mode)"); return
    }
    try refuse("invalid_arguments") { try request("playedRead", ["outputEpoch": true]) }
    try refuse("invalid_arguments") { try request("playedAck", ["outputEpoch": epoch, "through": 0, "final": 1]) }
    try refuse("invalid_played_ack") { try ack(1) }
    try refuse("invalid_played_ack") { try ack(0, final: true) }

    let oldAssignment = int(activated, "assignmentSequence"), oldTraversal = int(activated, "traversalRevision")
    if finalCase {
      let first = rendered
      _ = startPlay()
      check(io.hold(17, 1) == 0, "held callback before full returned buffer")
      check(try page(read()).isEmpty && forward.records.isEmpty, "held render hasn't published a receipt")
      if mode == "close-refused" {
        check(io.setResult(3, Int32(SQ_DEVICE_CLOSE_FAILED.rawValue), 91) == 0, "refuse actual platform close")
      }
      var close: Result<Wire, SignedQueueError>?
      check(send("close", ["token": token, "terminalObservation": true]) { close = $0 }, "typed close")
      check(io.closeGate() == 0 && close == nil && forward.releases == 0, "close joined behind actual in-flight return")
      io.finish(); rendered += 16
      let closed: Wire
      if mode == "close-refused" {
        try refuse("close_failed") { try until("actual typed close failure") { try close?.get() } }
        forward.holdReads(true)
        let retained = try read()
        check(io.calls(3) == 1 && forward.releases == 0 && retained["finished"] as? Bool == false && page(retained).isEmpty,
          "failed native close retains the original host, reader and unread native prefix")
        forward.holdReads(false)
        check(io.setResult(3, Int32(SQ_DEVICE_OK.rawValue), 0) == 0, "allow exact native close retry")
        closed = try request("close", ["terminalObservation": true])
      } else if mode == "release-refused" {
        try refuse("close_failed") { try until("reader release failure") { try close?.get() } }
        let reads = forward.nativeReads
        let retained = try read()
        check(io.calls(3) == 1 && forward.releases == 0 && forward.releaseAttempts == 1 &&
          retained["finished"] as? Bool == false && page(retained).count == 1,
          "native host already closed; its page and reader await release retry")
        try refuse("invalid_played_ack") { try ack(1, final: true) }
        closed = try request("close")
        check(forward.releaseAttempts == 2 && forward.nativeReads == reads, "retry only reader release")
      } else {
        closed = try until("typed close reply") { try close?.get() }
      }
      check(closed["drained"] as? Bool == true && closed["terminal"] == nil && forward.releases == 1 &&
        io.calls(3) == (mode == "close-refused" ? 2 : 1),
        "typed selector is unavailable, but original reader is drained and released")
      pcm("terminal_copied_prefix", 16, (a, 0), tail: 1)
      try refuse("invalid_played_ack") { try ack(1, final: true) }
      let final = try read(), events = page(final)
      check(final["finished"] as? Bool == true && events.count == 1, "final stereo prefix is credit")
      verify(events[0], raw: forward.records[0], id: 1, slot: "A", generation: 1, sequence: oldAssignment,
        traversal: oldTraversal, frame: first, ticket: aTicket)
      let successor = try opening() // Also replace the legacy one-deep close replay ACK.
      check(try call("close", ["token": successor])["drained"] as? Bool == true, "later unrelated token closes")
      check(try equal(page(read()), events), "successor close cannot erase prior unacked final credit")
      try refuse("stale_lease") { try request("close", ["terminalObservation": true]) }
      try refuse("stale_lease") { try request("play") }
      check(try ack(1, final: true)["finalAcknowledged"] as? Bool == true, "final credit acknowledged")
      check(try ack(1, final: true)["finalAcknowledged"] as? Bool == true, "lost final ack can replay")
      print("PASS \(mode)"); return
    }

    if mode == "basic" {
      let first = rendered, finish = startPlay()
      step(); pcm("A_first", 17, (a, 0)); _ = try finish()
      let lost = try read(), events = page(lost)
      check(events.count == 1 && forward.opens == 1 && forward.records.count == 1, "one reader and one receipt")
      verify(events[0], raw: forward.records[0], id: 1, slot: "A", generation: 1, sequence: oldAssignment,
        traversal: oldTraversal, frame: first, ticket: aTicket)
      step(13); _ = try request("snapshot")
      check(try equal(page(read()), events), "a later output/snapshot cannot erase a lost page")
      try refuse("invalid_played_ack") { try ack(2) }
      check(try int(ack(1), "acknowledgedThrough") == 1 && int(ack(0), "acknowledgedThrough") == 1 &&
        page(read()).isEmpty, "ack through exact visible prefix; stale ack harmless")
      _ = try request("seek", ["sourceFrame": 123, "playing": true], pump: pump)
      step(7); check(try page(read()).isEmpty && forward.records.count == 1, "fresh traversal cannot replay assignment credit")
      check(try request("close")["drained"] as? Bool == true && forward.releases == 1, "untyped close releases once")
      check(try read()["finished"] as? Bool == true && ack(1, final: true)["finalAcknowledged"] as? Bool == true,
        "empty suffix terminal after verified close")
      print("PASS \(mode)"); return
    }

    if mode == "parked" {
      forward.holdReads(true)
      let first = rendered, finish = startPlay()
      step(); pcm("before_automatic_gate_close", 17, (a, 0)); _ = try finish()
      check(try page(read()).isEmpty, "old record still in native FIFO")
      forward.holdReads(false)
      check(try request("park")["parked"] as? Bool == true, "park queues automatic close")
      _ = until("real automatic close and independent reader release") { forward.releases == 1 ? true : nil }
      let finished = try read(), events = page(finished)
      check(finished["finished"] as? Bool == true && events.count == 1 && io.calls(3) == 1,
        "parked lease serves the final page without transport reuse")
      verify(events[0], raw: forward.records[0], id: 1, slot: "A", generation: 1, sequence: oldAssignment,
        traversal: oldTraversal, frame: first, ticket: aTicket)
      try refuse("not_active") { try request("play") }
      check(try request("close")["drained"] as? Bool == true && io.calls(3) == 1,
        "explicit cleanup releases the parked claim without a second native close")
      check(try equal(page(read()), events) && ack(1, final: true)["finalAcknowledged"] as? Bool == true,
        "archiving the parked lease preserves its page")
      print("PASS \(mode)"); return
    }

    if mode == "mailbox" {
      let finish = startPlay(); step(); pcm("archive_original", 17, (a, 0)); _ = try finish()
      check(try request("close")["drained"] as? Bool == true, "archive original")
      let original = try page(read())
      check(original.count == 1, "old token owns one unacknowledged receipt")
      for _ in 2...8 {
        let next = try opening(UUID().uuidString)
        _ = try call("activate", ["token": next, "sourceFrame": 0], pump: pump)
        check(try call("close", ["token": next])["drained"] as? Bool == true, "archive reserved token")
      }
      let blocked = try opening(UUID().uuidString)
      let blockedActive = try call("activate", ["token": blocked, "sourceFrame": 0], pump: pump)
      let blockedRead = try read(blocked, int(blockedActive, "outputEpoch"))
      check(blockedRead["status"] as? String == "unavailable" && blockedRead["reason"] as? String == "mailbox_capacity" &&
        page(blockedRead).isEmpty && forward.opens == 8, "do not evict unacknowledged closed tokens to open another reader")
      check(try call("play", ["token": blocked], pump: pump)["playing"] as? Bool == true &&
        call("close", ["token": blocked])["drained"] as? Bool == true, "mailbox capacity leaves ordinary output usable")
      check(try equal(page(read()), original) && ack(1, final: true)["finalAcknowledged"] as? Bool == true, "original remains owed")
      let next = try opening(UUID().uuidString)
      let opened = try call("activate", ["token": next, "sourceFrame": 0], pump: pump)
      check(try read(next, int(opened, "outputEpoch"))["status"] as? String == "available" && forward.opens == 9,
        "only a terminally acknowledged archive is reusable")
      try refuse("stale_lease") { try read() }
      check(try call("close", ["token": next])["drained"] as? Bool == true && forward.releases == 9, "no reader left open")
      print("PASS \(mode)"); return
    }

    let b = WAV(variant: 1), bFile = dir.appendingPathComponent("b.wav")
    let replacement = WAV(variant: 2), replacementFile = dir.appendingPathComponent("replacement.wav")
    try b.write(bFile); try replacement.write(replacementFile)
    func bKey(_ gen: Int64) -> Wire { ["sourceId": 71, "generation": gen] }
    func stageB(_ gen: Int64, ticket: String?) throws -> Int64 {
      var fields = bKey(gen)
      fields["path"] = bFile.path; fields["baseRate"] = 1.0; fields["localFileAuthorized"] = true
      if let ticket { fields["playedTicket"] = ticket }
      check(try request("deckBStage", fields)["status"] as? String == "staged", "B stages exact captured file")
      let submit = try until("B commit") {
        let w = try request("deckBCommit", bKey(gen))
        return w["status"] as? String == "submitted" ? w : nil
      }
      step(3)
      _ = try until("B paused READY") { () -> Wire? in
        let w = try request("deckBObserve", bKey(gen))
        guard w["ready"] as? Bool == true else { return nil }
        check(int(w, "assignmentSequence") == int(submit, "sequence"), "B READY independently reads the exact admitted assignment")
        return w
      }
      return int(submit, "sequence")
    }
    func playB(_ gen: Int64) throws -> Int64 {
      let key = bKey(gen)
      let cursor = try request("deckBObserve", key)
      check(cursor["outputEpoch"] as? Int64 == epoch, "B Play has an observed host epoch")
      var fields = key
      fields["outputEpoch"] = epoch
      fields["traversalRevision"] = int(cursor, "traversalRevision")
      let submit = try request("deckBPlay", fields)
      check(submit["status"] as? String == "submitted", "exact B Play")
      return int(submit, "sequence")
    }
    func detachB(_ gen: Int64) throws {
      _ = try request("deckBObserve", bKey(gen))
      let detach = try request("deckBDetach", bKey(gen))
      check(detach["status"] as? String == "submitted", "exact B detach")
      step(3)
      _ = try until("B worker drained") {
        let w = try request("deckBObserve", bKey(gen))
        return w["status"] as? String == "drained" ? w : nil
      }
    }
    if mode == "capacity" {
      var expected: [(Int64, Int64, String)] = []
      for gen in Int64(1)...129 {
        let ticket = UUID().uuidString
        let assignment = try stageB(gen, ticket: ticket)
        _ = try playB(gen)
        expected.append((assignment, rendered, ticket))
        step(2); pcm("B_gen_\(gen)", 2, nil, (b, 0)); try detachB(gen)
        let observe = try read()
        check(observe["status"] as? String == "available" && int(observe, "acknowledgedThrough") == 0 &&
          page(observe).count == 1 && int(observe, "deliveredThrough") == 1,
          "held first page never grows; full live journal never destructive-overreads")
      }
      check(forward.records.count == 64, "exactly 64 native records transferred to the full live mailbox")
      check(try request("close")["drained"] as? Bool == true && forward.releases == 1 && forward.records.count == 128,
        "final reserve drains exactly 64 more without waiting for Dart")
      var seen = 0
      repeat {
        let terminal = try read(), events = page(terminal)
        let n = seen == 0 ? 1 : min(16, 128 - seen)
        check(terminal["status"] as? String == "gap" && terminal["reason"] as? String == "native_exhausted" &&
          terminal["finished"] as? Bool == true && events.count == n && int(terminal, "acknowledgedThrough") == seen &&
          terminal["hasMore"] as? Bool == (seen + n < 128), "explicit sticky gap with ordered page \(seen)")
        if seen == 0 { try refuse("invalid_played_ack") { try ack(128, final: true) } }
        let raw = forward.records
        for w in events {
          let e = expected[seen]
          verify(w, raw: raw[seen], id: Int64(seen + 1), slot: "B", generation: Int64(seen + 1), sequence: e.0,
            traversal: e.0, frame: e.1, ticket: e.2)
          seen += 1
        }
        check(try int(ack(Int64(seen)), "acknowledgedThrough") == seen, "ack exact page")
      } while seen < 128
      check(try page(read()).isEmpty && read()["status"] as? String == "gap" &&
        ack(128, final: true)["finalAcknowledged"] as? Bool == true, "no guessed suffix")
      print("PASS \(mode)"); return
    }

    if mode == "vacant-cutover" {
      forward.holdReads(true)
      let aFirst = rendered, finish = startPlay()
      step(); pcm("vacant_old_A", 17, (a, 0)); _ = try finish()
      _ = try request("pause", pump: pump)
      let original: Wire = ["sourceId": 71, "generation": 1, "outputEpoch": epoch]
      func vacancy(_ selected: Wire) throws -> Wire {
        let reply = try request("primaryVacancy", selected)
        check(reply["status"] as? String == "vacant" && reply["vacantContinue"] as? Bool == true,
          "actual native B vacancy")
        return ["vacancyCallbackGeneration": reply["vacancyCallbackGeneration"]!,
          "vacancyAcceptedGeneration": reply["vacancyAcceptedGeneration"]!]
      }
      let key: Wire = ["sourceId": 71, "generation": 2, "outputEpoch": epoch]
      let transaction = try key.merging(vacancy(original)) { lhs, _ in lhs }
        .merging(["incumbentSourceId": 71, "incumbentGeneration": 1]) { lhs, _ in lhs }
      let ticket = UUID().uuidString
      let stage = transaction.merging(["playedTicket": ticket, "path": replacementFile.path, "baseRate": 1.0,
        "localFileAuthorized": true]) { lhs, _ in lhs }
      check(try request("primaryStage", stage)["status"] as? String == "staged", "same ID vacant A stage")
      let commit = try until("same-ID vacant A commit") {
        let w = try request("primaryCommit", transaction)
        return w["status"] as? String == "submitted" ? w : nil
      }
      let sequence = int(commit, "sequence")
      step(3)
      _ = try until("vacant READY and outgoing worker joined") { () -> Wire? in
        let w = try request("primaryObserve", transaction)
        guard w["outgoingDrained"] as? Bool == true else { return nil }
        check(int(w, "assignmentSequence") == sequence, "vacant READY names the admitted assignment")
        return w
      }
      let next = startPlay("primaryPlay", key), nextFrame = rendered
      step(); pcm("vacant_new_A", 17, (replacement, 0)); _ = try next()
      check(try page(read()).isEmpty && forward.records.isEmpty, "both records remain unread until actual vacant close")
      let cursor = try request("primarySnapshot", key)
      let cutoff = try key.merging(vacancy(key)) { lhs, _ in lhs }.merging([
        "primaryTraversal": int(cursor, "traversalRevision"), "structuralSequence": int(cursor, "structuralSequence")
      ]) { lhs, _ in lhs }
      forward.holdReads(false)
      let closed = try request("primaryContinueVacant", cutoff)
      check(closed["drained"] as? Bool == true && closed["vacantTerminal"] != nil && forward.releases == 1,
        "positive vacant selector is an independent close result")
      let terminal = try read(), events = page(terminal)
      check(terminal["finished"] as? Bool == true && events.count == 2 && forward.records.count == 2,
        "vacant close seals old and current A evidence")
      verify(events[0], raw: forward.records[0], id: 1, slot: "A", generation: 1, sequence: oldAssignment,
        traversal: oldTraversal, frame: aFirst, ticket: aTicket)
      verify(events[1], raw: forward.records[1], id: 2, slot: "A", generation: 2, sequence: sequence,
        traversal: sequence, frame: nextFrame, ticket: ticket)
      check(try request("close")["vacantTerminal"] == nil && io.calls(3) == 1, "token-only replay strips typed selector")
      let successor = try opening()
      check(try call("close", ["token": successor])["drained"] as? Bool == true, "retire one-deep close replay")
      try refuse("stale_lease") { try request("primaryContinueVacant", cutoff) }
      check(try equal(page(read()), events) && ack(2, final: true)["finalAcknowledged"] as? Bool == true,
        "final page survives without reviving Continue")
      try refuse("stale_lease") { try request("primaryContinueVacant", cutoff) }
      print("PASS \(mode)"); return
    }

    check(mode == "cutover", "known Played probe mode")
    let bTicket = UUID().uuidString, aNewTicket = UUID().uuidString
    forward.holdReads(true)
    let bOld = try stageB(1, ticket: bTicket)
    let bFrontier = try playB(1), bFirst = rendered
    step(); pcm("B_old_first", 17, nil, (b, 0))
    check(try request("deckBObserve", bKey(1))["playing"] as? Bool == true, "B ordinary Play observation settles its peer fence")
    let aFinish = startPlay(), aFirst = rendered
    step(); pcm("A_old_first_with_B", 17, (a, 0), (b, 17)); let aPlayed = try aFinish()
    let seek = try request("seek", ["sourceFrame": 143, "playing": false], pump: pump)
    check(int(seek, "traversalRevision") > oldTraversal && int(seek, "assignmentSequence") == oldAssignment,
      "seek changes traversal without changing assignment")
    let aKey: Wire = ["sourceId": 71, "generation": 2, "outputEpoch": epoch]
    let transaction = aKey.merging(["incumbentSourceId": 71, "incumbentGeneration": 1,
      "peerSourceId": 71, "peerGeneration": 1]) { lhs, _ in lhs }
    let stage = transaction.merging(["path": replacementFile.path, "baseRate": 1.0,
      "localFileAuthorized": true, "playedTicket": aNewTicket]) { lhs, _ in lhs }
    check(try request("primaryStage", stage)["status"] as? String == "staged", "replacement ticket staged on exact transaction")
    try refuse("stale_source") {
      try request("primaryStage", stage.merging(["playedTicket": UUID().uuidString]) { _, newer in newer })
    }
    let commit = try until("same-id A replacement") {
      let w = try request("primaryCommit", transaction)
      return w["status"] as? String == "submitted" ? w : nil
    }
    let aNew = int(commit, "sequence")
    step(3)
    _ = try until("post-block replacement ACK and join") { () -> Wire? in
      let w = try request("primaryObserve", transaction)
      guard w["outgoingDrained"] as? Bool == true else { return nil }
      check(int(w, "assignmentSequence") == aNew, "A READY independently reads the exact admitted assignment")
      return w
    }
    try detachB(1)
    let aNewFinish = startPlay("primaryPlay", aKey), aNewFirst = rendered
    step(); pcm("A_new_same_id_first", 17, (replacement, 0)); _ = try aNewFinish()
    _ = try request("primaryPause", aKey, pump: pump)
    let bNew = try stageB(2, ticket: nil)
    _ = try playB(2)
    let bNewFirst = rendered
    step(); pcm("B_new_unbound_same_id_first", 17, nil, (b, 0))
    check(try page(read()).isEmpty && forward.records.isEmpty, "repeated empty polls did not consume native receipts")
    forward.holdReads(false)
    let late = try read(), events = page(late), raw = forward.records
    check(events.count == 4 && raw.count == 4, "exact late FIFO across both retirements")
    verify(events[0], raw: raw[0], id: 1, slot: "B", generation: 1, sequence: bOld, traversal: bOld, frame: bFirst, ticket: bTicket)
    verify(events[1], raw: raw[1], id: 2, slot: "A", generation: 1, sequence: oldAssignment, traversal: oldTraversal, frame: aFirst, ticket: aTicket)
    verify(events[2], raw: raw[2], id: 3, slot: "A", generation: 2, sequence: aNew, traversal: aNew, frame: aNewFirst, ticket: aNewTicket)
    verify(events[3], raw: raw[3], id: 4, slot: "B", generation: 2, sequence: bNew, traversal: bNew, frame: bNewFirst, ticket: nil)
    check(int(events[0], "structuralSequence") == bFrontier && int(events[1], "structuralSequence") == int(aPlayed, "structuralSequence"),
      "frontiers are from producing callback, not the latest owner poll")
    check(try equal(page(read()), events), "lost wire reply during cutover repeats the full prefix")
    check(try int(ack(2), "acknowledgedThrough") == 2 && equal(page(read()), Array(events.dropFirst(2))), "prefix ACK keeps newer credit")
    let aClose = try request("primarySnapshot", aKey), bClose = try request("deckBObserve", bKey(2))
    let pair = aKey.merging(["peerSourceId": 71, "peerGeneration": 2,
      "primaryTraversal": int(aClose, "traversalRevision"), "peerTraversal": int(bClose, "traversalRevision")]) { lhs, _ in lhs }
    check(try request("primaryContinue", pair)["drained"] as? Bool == true && forward.releases == 1, "one typed shared close")
    let cleanup = try request("close")
    check(cleanup["drained"] as? Bool == true && cleanup["terminal"] == nil && io.calls(3) == 1,
      "cleanup replay cannot transfer the typed selector or re-close the host")
    check(try equal(page(read()), Array(events.dropFirst(2))) && ack(4, final: true)["finalAcknowledged"] as? Bool == true,
      "final close replays older unacknowledged exact data")
    print("PASS \(mode)")
  }
}
