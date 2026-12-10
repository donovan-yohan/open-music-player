// No app/device/MIDI binding: actual Runner wire dispatcher + real fake-platform ABI.
import CoreMIDI
import Darwin
import Foundation

private typealias Wire = [String: Any]
private func require(_ ok: Bool, _ why: String, line: Int = #line) {
  if !ok { FileHandle.standardError.write(Data("FAIL \(line): \(why)\n".utf8)); exit(1) }
}
private func number(_ w: Wire, _ key: String) -> Int64 { (w[key] as! NSNumber).int64Value }

@main private enum Probe {
  static func main() throws {
    let args = CommandLine.arguments
    require(args.count == 4 || (args.count == 5 && ["--bridge", "--discover", "--master", "--mp3", "--loop-range", "--stereo-eof", "--paused-b-eof", "--vacated-b-eof", "--stem-refusal", "--jog-admission"].contains(args[4])), "usage: probe <no-HAL image> <qualified pair input> <fresh verified decode output>")
    let image = URL(fileURLWithPath: args[1]).resolvingSymlinksInPath()
    let fixture = URL(fileURLWithPath: args[2], isDirectory: true)
    let wav = fixture.appendingPathComponent("A/source.wav")
    let wavB = fixture.appendingPathComponent("B/source.wav")
    let originals = try [wav, wavB].map { try findWaveSamples(Data(contentsOf: $0)) }
    let roles = ["vocals", "melody", "bass", "kick", "perc"]
    let mp3 = args.last == "--mp3"
    let stereoEOF = args.last == "--stereo-eof", pausedB = args.last == "--paused-b-eof", vacatedB = args.last == "--vacated-b-eof"
    let refusal = args.last == "--stem-refusal", jog = args.last == "--jog-admission"
    let boundaryProbe = stereoEOF || pausedB || vacatedB || refusal || jog
    let discovery = args.last == "--discover" || mp3, masterOnly = args.last == "--master" || mp3 || stereoEOF || refusal || jog
    let pcm: [[Data]] = discovery ? [] : try ["A","B"].map { side in try roles.map { role in
      try Data(contentsOf: URL(fileURLWithPath: args[3]).appendingPathComponent("\(side)/\(role).f32"))
    } }
    let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.appendingPathComponent("route-bindings.json"))) as! [String: Wire]
    let ids = [number(rows["A"]!,"track_id"), number(rows["B"]!,"track_id")]
    let api = try SignedQueueNativeAPI.load(image)
    func hook<T>(_ name: String, _: T.Type) -> T {
      var info = Dl_info()
      guard let ptr = dlsym(api.image.handle, name), dladdr(ptr, &info) == 1,
        URL(fileURLWithPath: String(cString: info.dli_fname)).resolvingSymlinksInPath() == image else { fatalError(name) }
      return unsafeBitCast(ptr, to: T.self)
    }
    let render = hook("sq_ffi_test_callback", (@convention(c) (UInt32) -> Int32).self)
    let calls = hook("sq_ffi_test_calls", (@convention(c) (UInt32) -> UInt32).self)
    let sample = hook("sq_ffi_test_raw_sample", (@convention(c) (UInt32) -> Float).self)
    let reset = hook("sq_ffi_test_reset", (@convention(c) () -> Int32).self)
    require(reset() == 0, "fresh fake endpoint")
    let route = hook("sq_ffi_test_route", (@convention(c) (UInt32, UInt32, Bool, Bool, Bool, Bool) -> Int32).self)
    require(route(1,masterOnly ? 2 : 4,true,!masterOnly,!masterOnly,true) == 0,"private endpoint shape")
    func tick(_ frames: UInt32 = 1) { require(render(frames) == 0, "real callback") }
    // Mirror the window foreground notification; no MIDI endpoint is attached.
    let control = FLX4TransportControl()
    let binding = UUID()
    if boundaryProbe { control.setBinding(binding) }
    control.setForeground(true)
    let runner = SignedQueueTransport.forNoHALTests(control: control, load: { api })
    let idle = SignedQueueTransport(control: FLX4TransportControl(), load: { fatalError("a stale lease cannot load native") })
    @discardableResult func wire(_ method: String, _ fields: Wire, pump: Bool = false,
                                 on transport: SignedQueueTransport? = nil) throws -> Wire {
      var result: Result<Wire, SignedQueueError>?
      guard (transport ?? runner).handle(method, fields, reply: { result = $0 }) else { throw NSError(domain:"missing:\(method)", code:1) }
      let deadline = DispatchTime.now() + .seconds(4)
      while result == nil {
        require(DispatchTime.now() < deadline, "reply \(method)")
        if pump && calls(1) == 1 { _ = render(1) }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.004))
      }
      switch result! {
      case .success(let value): return value
      case .failure(let error): throw NSError(domain: "\(method):\(error.code)", code: Int(error.nativeResult ?? 0))
      }
    }
    if boundaryProbe {
      // Withhold the input poll across a real crossing on the sealed source.
      // A callback that extends beyond EOF rejects the alternate return. Its
      // automatic page cleanup must not change the frontier owed to Close.
      let extent = originals[0].count / 4
      var prepare: Wire = ["path":wav.path, "localFileAuthorized":true, "sourceId":ids[0], "generation":5, "baseRate":1.0]
      if !masterOnly { prepare["headphoneOutput"] = ["uid":"fixture:flx4", "nominalRateHz":48000] }
      let prepared = try wire("prepare", prepare)
      let token = prepared["token"] as! String
      @discardableResult func send(_ method: String, _ args: Wire = [:], pump: Bool = false) throws -> Wire {
        try wire(method, args.merging(["token":token]) { $1 }, pump:pump)
      }
      let active = try send("activate", ["sourceFrame":Double(extent - 4096)], pump:true)
      require(active["transportCueVersion"] as? Int == 1 && (active["pflInputVersion"] == nil) == masterOnly, "endpoint CUE/PFL shape")
      try wire("flx4RouteAuthority", ["active":true])
      if pausedB || vacatedB {
        let b = SignedQueueTransport.DeckBSource(source: UInt64(ids[1]), generation: 6)
        func waitB(_ ready: (SignedQueueTransport.DeckBReceipt) -> Bool) throws {
          let limit = DispatchTime.now() + .seconds(3)
          while !ready(try runner.deckB(token, .observe(b))) {
            require(DispatchTime.now() < limit, "B setup"); tick(); Thread.sleep(forTimeInterval: 0.001)
          }
        }
        guard case .staged = try runner.deckB(token, .stage(b, wavB, 1, NSObject())) else { fatalError("stage B") }
        try waitB { if case .primed = $0 { return true }; return false }
        guard case .submitted = try runner.deckB(token, .commit(b)) else { fatalError("commit B") }
        try waitB { if case .cursor(let c) = $0 { return c.ready && !c.playing && c.sourceFrame == 0 }; return false }
        if vacatedB {
          guard case .submitted = try runner.deckB(token, .detach(b)) else { fatalError("detach B") }
          try waitB { if case .drained = $0 { return true }; return false }
        }
      }
      try send("play", pump:true)
      let captureID = UUID().uuidString.lowercased()
      if refusal {
        // Dart can lose the attempt reply. Only its original capture UUID can
        // cancel that attempt without the number, never a later one.
        let lost = UUID().uuidString.lowercased()
        require(try send("stemCapture", ["captureId":lost])["status"] as? String == "captured", "admit unobserved capture")
        require(try send("stemDisable", ["captureId":lost])["status"] as? String == "disabled", "retire without attempt number")
        let fresh = try send("stemCapture", ["captureId":captureID]); require(fresh["status"] as? String == "captured", "same-assignment recovery")
        do { try send("stemDisable", ["captureId":lost]); require(false,"late cancellation spent new capture") }
        catch { require((error as NSError).domain == "stemDisable:stale_stem_attempt", "old UUID refused") }
        try send("stemDisable", ["attempt":fresh["attempt"]!])
      }
      let cap = try send("stemCapture"), attempt = number(cap,"attempt")
      let slots = cap["slots"] as! [Wire], key = slots[0]
      require(number(slots[1],"sourceId") == (pausedB ? ids[1] : 0) &&
        (!vacatedB || number(slots[1],"generation") == 6), "captured exact B assignment or vacancy")
      func cursor() throws -> Int {
        let read = try send("djDeckFrame", ["slot":"A", "outputEpoch":cap["outputStreamEpoch"]!,
          "sourceId":ids[0], "generation":5, "assignmentSequence":key["assignmentSequence"]!])
        require(read["status"] as? String == "sample", "exact A cursor")
        return Int(number(read,"sourceFrame"))
      }
      func apply(_ method: String, _ args: Wire) throws {
        let op = try send(method, args.merging(["attempt":attempt]) { $1 })
        require(op["status"] as? String == "submitted", "admitted \(method)"); tick()
        let ack = try send("stemObserve", ["attempt":attempt, "sequence":op["sequence"]!])
        require(ack["status"] as? String == "applied", "post-block \(method)")
      }
      let first = try cursor() - 4
      try apply("stemBind", ["slot":0, "firstFrame":first, "frames":extent-first,
        "members":pcm[0].map { $0.subdata(in:first*8..<extent*8).base64EncodedString() }])
      require(try send("stemArm", ["attempt":attempt])["status"] as? String == "admitted", "armed")
      try apply("stemGain", ["slot":0, "role":2, "gain":0.0]); tick(480)
      func master(_ frame: Int, _ channel: Int) -> Float { sample(UInt32(frame*(masterOnly ? 2 : 4)+channel)) }
      func raw(_ index: Int) -> Float { originals[0].withUnsafeBytes {
        Float(Int16(littleEndian:$0.loadUnaligned(fromByteOffset:2*index,as:Int16.self))) / 32768 } }
      func checkCut(_ wet: Bool) throws {
        let start = try cursor(); tick(97); var changed = [false,false]
        for i in 0..<194 {
          let index = start*2+i, dry = raw(index)
          let bass = pcm[0][2].withUnsafeBytes { Double($0.loadUnaligned(fromByteOffset:4*index,as:Float.self)) }
          let actual = master(i/2,i%2)
          require(actual.bitPattern == (wet ? Float(Double(dry)-bass) : dry).bitPattern, "returned bass cut=\(wet)")
          changed[i%2] = changed[i%2] || Float(Double(dry)-bass) != dry
        }
        require(changed.allSatisfy { $0 }, "distinguishable cut on each channel")
      }
      try checkCut(true)
      if jog {
        var cmd = sq_transport_command_v1(source_id:UInt64(ids[0]), generation:5, gesture:1, event_order:1,
          event_time_ns:0, value:1, operation:UInt32(SQ_TRANSPORT_RIM_STEP), reserved:0)
        cmd.generation += 1
        require(runner.submitNoHALJog(token,cmd) { true } == UInt32(SQ_TRANSPORT_STALE_SOURCE), "stale packet"); try checkCut(true)
        cmd.generation -= 1
        require(runner.submitNoHALJog(token,cmd) { false } == UInt32(SQ_TRANSPORT_BUSY), "lost packet admission"); try checkCut(true)
        cmd.value = 100
        require(runner.submitNoHALJog(token,cmd) { true } == UInt32(SQ_TRANSPORT_INVALID), "native refusal"); try checkCut(true)
        cmd.value = 1
        require(runner.submitNoHALJog(token,cmd) { true } == UInt32(SQ_TRANSPORT_OK), "admitted rim packet"); try checkCut(false)
        require(try send("close")["drained"] as? Bool == true && reset() == 0, "drained jog fixture")
        print("PASS stale, non-admitted and native-refused jog preserve the cut; admitted jog returns Original Mix"); return
      }
      if refusal {
        // Valid page/assignment, but the current interpolation taps are outside it.
        let reply = try send("stemRefill", ["attempt":attempt, "slot":0, "firstFrame":0, "frames":8,
          "members":pcm[0].map { $0.prefix(64).base64EncodedString() }])
        require(reply["status"] as? String == "submitted", "submitted uncovered refill")
        let sequence = number(reply,"sequence"), observed: Wire = ["attempt":attempt,"sequence":sequence]
        require(try send("stemObserve",observed)["status"] as? String == "pending", "not refused before callback"); tick()
        for _ in 0..<2 {
          let ack = try send("stemObserve",observed)
          require(ack["status"] as? String == "refused" && number(ack,"attempt") == attempt && number(ack,"sequence") == sequence, "exact user refusal survives Retire")
          tick() // Complete the internal Retire; it must not overwrite the user result.
        }
        do { try send("stemGain",["attempt":attempt,"slot":0,"role":2,"gain":0]); require(false,"refusal granted authority") }
        catch { require((error as NSError).domain == "stemGain:stale_stem_attempt","withdrawn authority") }
        for bad: Wire in [["attempt":attempt+1,"sequence":sequence], ["attempt":attempt,"sequence":sequence+1]] {
          do { try send("stemObserve",bad); require(false,"foreign attempt or internal Retire receipt leaked") }
          catch { require((error as NSError).domain == "stemObserve:stale_stem_attempt","exact refusal keys required") }
        }
        try checkCut(false)
        let fresh = try send("stemCapture"); require(number(fresh,"attempt") != attempt,"fresh capture")
        do { try send("stemObserve",observed); require(false,"old result in new capture") }
        catch { require((error as NSError).domain == "stemObserve:stale_stem_attempt","retired capture") }
        require(try send("close")["drained"] as? Bool == true && reset() == 0,"drained refusal fixture")
        print("PASS callback-refused refill stays readable without a grant, including after internal Retire"); return
      }
      let limit = DispatchTime.now() + .seconds(3)
      var last = try cursor()
      while last < extent-32 {
        require(DispatchTime.now() < limit, "EOF boundary stalled: cursor=\(last), target=\(extent-32)")
        tick(UInt32(min(128,extent-32-last))); last = try cursor()
      }
      let cue = try send("transportCueState", ["slot":"A", "targetFrame":Double(try cursor())])
      let visit: Wire = ["visit":Int64(1)]
      let idleInput = try send("flx4Input", visit)
      require(cue["status"] as? String == "ready" && idleInput["status"] as? String == "idle", "stamp A")
      func edge(_ down: Bool) {
        let storage = UnsafeMutableRawPointer.allocate(byteCount:512,alignment:16); defer { storage.deallocate() }
        let list = storage.bindMemory(to:MIDIPacketList.self,capacity:1), start = MIDIPacketListInit(list)
        let bytes: [UInt8] = [down ? 0x90 : 0x80,0x0c,down ? 127 : 0]
        let added: UnsafeMutablePointer<MIDIPacket>? = bytes.withUnsafeBufferPointer {
          MIDIPacketListAdd(list,512,start,mach_absolute_time(),3,$0.baseAddress!)
        }
        require(added != nil,"raw CUE packet"); _ = control.capture(UnsafePointer(list),binding:binding,openedAt:0,projectRaw:false)
      }
      let originalFrontier = number(try send("snapshot"),"structuralSequence")
      let crossing = try cursor(); require(crossing == extent-32, "exact crossing start")
      edge(true); tick(33)
      for frame in 0..<33 { for ch in 0..<2 {
        let expected: Float = crossing+frame < extent ? raw((crossing+frame)*2+ch) : 0
        require(master(frame,ch).bitPattern == expected.bitPattern, "raw EOF crossing frame=\(frame) ch=\(ch)")
      } }
      let until = DispatchTime.now() + .seconds(3); var eof: Wire
      repeat { eof = try send("snapshot"); require(DispatchTime.now() < until,"tagged crossing") } while eof["eof"] as? Bool != true
      let seq = number(eof,"structuralSequence"), probe: Wire = ["deferredCutoffSequence":seq]
      require(seq == originalFrontier, "retirement changed the original crossing frontier")
      let retry = probe.merging(["terminalObservation":true]) { $1 }
      func deferred(_ fields: Wire) throws {
        let r = try send("close",fields)
        require(r["token"] as? String == token && r["drained"] as? Bool == false && r["status"] as? String == "deferred" &&
          r["deferredCutoffSequence"] as? Int64 == seq && calls(3) == 0,"retain original EOF and CUE")
      }
      try deferred(["terminalObservation":true,"observedCutoffSequence":seq]); tick()
      require(try send("flx4Input",visit)["operation"] as? String == "cuePress","unspent physical Down")
      edge(false); require(try send("snapshot",probe)["deferredCutoffReady"] as? Bool == true,"first Up")
      edge(true); try deferred(retry); edge(false)
      let close = try send("close",retry), final = close["snapshot"] as? Wire
      require(close["drained"] as? Bool == true && final?["structuralSequence"] as? Int64 == seq &&
        final?["eof"] as? Bool == true && calls(3) == 1 && reset() == 0,"one original EOF after release")
      if !masterOnly {
        let terminal = close["terminal"] as? Wire, peer = terminal?["slotB"] as? Wire
        require(terminal?["onAir"] as? String == "AEnded" && terminal?["structuralSequence"] as? Int64 == seq &&
          (pausedB ? peer?["sourceId"] as? Int64 == ids[1] && peer?["playing"] as? Bool == false : peer == nil), "exact returned AEnded with original peer: \(String(describing: terminal))")
      }
      print("PASS \(args.last!): raw crossing and silence, CUE first and retry on the original EOF frontier"); return
    }
    if args.count == 5 && args.last != "--loop-range" {
      var lease = "", attemptID: Int64 = 0, keys = [Wire]()
      var epoch: Int64 = 0
      var derivative: Data?
      func emit(_ reply: Wire) throws {
        var doubles = [[String]]()
        func visit(_ value: Any, _ path: [String]) {
          if let map = value as? Wire { for (k,v) in map { visit(v,path+[k]) } }
          else if let list = value as? [Any] { for (i,v) in list.enumerated() {visit(v,path+[String(i)])} }
          else if let n = value as? NSNumber, ["f","d"].contains(String(cString:n.objCType)) { doubles.append(path) }
        }
        var output = reply
        let field = SignedQueueTransport.waveformBandsField
        if let bands = output[field] as? Data { output[field] = bands.base64EncodedString() }
        visit(output,[])
        var line = try JSONSerialization.data(withJSONObject:["reply":output,"doubles":doubles]); line.append(10)
        FileHandle.standardOutput.write(line)
      }
      while let line = readLine() {
        let request = try JSONSerialization.jsonObject(with:Data(line.utf8)) as! Wire
        let method = request["method"] as! String
        var fields = request["args"] as! Wire
        do {
          if method == "fixturePrepareMP3" {
            guard mp3, let bytes = QueueMP3Preparation.prepare(fields), let path = fields["output"] as? String else { throw NSError(domain:"failed MP3 decode",code:1) }
            derivative = try findWaveSamples(Data(contentsOf: URL(fileURLWithPath:path)))
            try emit(["bytes": bytes]); continue
          }
          if method == "fixtureBassCut" && masterOnly {
            let paired = fields["paired"] as! Bool
            require(keys.count == 2 && (number(keys[1],"sourceId") != 0) == paired, "captured B assignment")
            let position = try wire("stemPosition", ["token":lease,"attempt":attemptID])
            require(position["status"] as? String == "current", "live A attempt")
            let first = (position["frames"] as! [NSNumber])[0].intValue, n = 97
            tick(UInt32(n)); var changed = [false,false]
            for i in 0..<2*n {
              let index = first*2+i
              let dry = originals[0].withUnsafeBytes { Double(Int16(littleEndian:$0.loadUnaligned(fromByteOffset:2*index,as:Int16.self)))/32768 }
              let bass = pcm[0][2].withUnsafeBytes { Double($0.loadUnaligned(fromByteOffset:4*index,as:Float.self)) }
              let actual = sample(UInt32(i))
              require(actual.bitPattern == Float(dry-bass).bitPattern, "returned A bass cut")
              changed[i%2] = changed[i%2] || actual != Float(dry)
            }
            require(changed.allSatisfy { $0 }, "bass cut differs from original on both channels")
            try emit(["frames":n]); continue
          }
          if method == "fixtureStep" { tick(UInt32(number(fields,"frames"))); try emit([:]); continue }
          if method == "fixtureDiscoveryDry" {
            require(discovery, "normal metadata discovery only")
            tick(480)
            let state = try wire("snapshot", ["token": lease])
            let frame = try wire("djDeckFrame", ["token":lease,"slot":"A","outputEpoch":state["outputEpoch"]!,"sourceId":state["sourceId"]!,"generation":state["generation"]!,"assignmentSequence":state["assignmentSequence"]!])
            require(frame["status"] as? String == "sample", "current source frame")
            let first = Int(number(frame, "sourceFrame"))
            require(state["playing"] as? Bool == true && number(state, "sourceId") == ids[0], "incumbent playing")
            let reference = mp3 ? derivative! : originals[0]
            let stride = masterOnly ? 2 : 4
            let n = 97; tick(UInt32(n)); var audible = false
            for i in 0..<2*n {
              let index = first*2+i
              let raw = reference.withUnsafeBytes { Float(Int16(littleEndian:$0.loadUnaligned(fromByteOffset:2*index,as:Int16.self)))/32768 }
              require(sample(UInt32(i/2*stride+i%2)).bitPattern == raw.bitPattern, "unchanged original master cursor=\(first) i=\(i) actual=\(sample(UInt32(i/2*stride+i%2))) raw=\(raw)")
              audible = audible || raw != 0
            }
            require(audible, "non-silent original"); try emit(["frames": n]); continue
          }
          if method == "fixturePfl" {
            let slot = Int(number(fields,"slot")), enabled = fields["enabled"] as! Bool
            var key: Wire = ["token":lease,"slot":slot == 0 ? "A":"B","sourceId":keys[slot]["sourceId"]!,"generation":keys[slot]["generation"]!,"outputEpoch":epoch]
            let pending = try wire("pflSubmit",key.merging(["enabled":enabled]) { $1 }); tick()
            key["sequence"] = pending["sequence"]; let ack = try wire("pflObserve",key)
            require(ack["status"] as? String == "applied","selected PFL");try emit(ack);continue
          }
          if method == "fixtureSamples" || method == "fixtureAfterDisable" {
            // Test-only observer; not an application transport command. No
            // guessed cursor or inferred gain: sample actual device return.
            let restored = method == "fixtureAfterDisable"
            let cursors: [NSNumber]
            if restored {
              do { _ = try wire("stemGain",["token":lease,"attempt":attemptID,"slot":1,"role":2,"gain":0.0]);require(false,"retired account or disabled attempt") } catch { require((error as NSError).domain == "stemGain:stale_stem_attempt", "exact retired attempt refused") }
              cursors = try keys.enumerated().map { i,key in
                let read = try wire("djDeckFrame",["token":lease,"slot": i==0 ? "A":"B","outputEpoch":epoch,"sourceId":key["sourceId"]!,"generation":key["generation"]!,"assignmentSequence":key["assignmentSequence"]!]);require(read["status"] as? String == "sample","keyed original cursor");return read["sourceFrame"] as! NSNumber
              }
            } else {let pos = try wire("stemPosition",["token":lease,"attempt":attemptID]);cursors = pos["frames"] as! [NSNumber]}
            let slot = Int(number(fields,"slot")), role = restored ? -1 : Int(number(fields,"mute")), n = 97
            tick(UInt32(n)); var different = [false,false]
            for i in 0..<2*n {
              var v = [Double]()
              for deck in 0..<2 {
                let index = cursors[deck].intValue*2+i
                let dry = originals[deck].withUnsafeBytes { Double(Int16(littleEndian:$0.loadUnaligned(fromByteOffset:2*index,as:Int16.self)))/32768 }
                let cut = deck == slot && role >= 0 ? pcm[deck][role].withUnsafeBytes { Double(Float(bitPattern:UInt32(littleEndian:$0.loadUnaligned(fromByteOffset:4*index,as:UInt32.self)))) } : 0
                different[i%2] = different[i%2] || abs(cut)>1e-8; v.append(dry-cut)
              }
              let offset = UInt32(i/2*(masterOnly ? 2 : 4)+i%2)
              require(sample(offset).bitPattern == Float(v[0]+v[1]).bitPattern && (masterOnly || sample(offset+2).bitPattern == Float(v[slot]).bitPattern),"mounted master/PFL return slot \(slot), role \(role), cursors \(cursors), frame \(i)")
            }
            require(role < 0 || different.allSatisfy { $0 },"distinguishable mounted role")
            try emit(["frames":n]);continue
          }
          if method == "fixtureExit" { require(reset()==0,"bridge drained");try emit([:]);return }
          if method == "prepare" && !masterOnly { fields["headphoneOutput"] = ["uid":"fixture:flx4","nominalRateHz":48000] }
          let result = try wire(method,fields,pump:true)
          if method == "prepare" { lease = result["token"] as! String }
          if method == "stemCapture", result["status"] as? String == "captured" {
            keys = result["slots"] as! [Wire]; epoch = number(result,"outputStreamEpoch"); attemptID=number(result,"attempt")
          }
          if ["deckBObserve","stemObserve","mixerObserve"].contains(method) && result["status"] as? String != "applied" && calls(1)==1 { tick() }
          try emit(result)
        } catch { try emit(["fixtureError":(error as NSError).domain]) }
      }
      return
    }
    do { try wire("stemCapture", ["token": "fixture"], on: idle); require(false, "default refused") }
    catch { require((error as NSError).domain == "stemCapture:stale_lease", "ordinary initializer requires a current lease") }
    print("PASS ordinary Runner refuses a stale capture without loading native")
    let prepared = try wire("prepare", ["path": wav.path, "localFileAuthorized": true, "headphoneOutput": ["uid":"fixture:flx4","nominalRateHz":48000], "sourceId": ids[0],
      "generation": 5, "baseRate": 1.0, "playedTicket": UUID().uuidString])
    let base: Wire = ["token": prepared["token"]!]
    let token = base["token"] as! String
    @discardableResult func send(_ method: String, _ fields: Wire = [:], pump: Bool = false) throws -> Wire {
      try wire(method, base.merging(fields) { original, _ in original }, pump: pump)
    }
    try send("activate", ["sourceFrame": 200.0], pump: true)
    try wire("flx4RouteAuthority", ["active":true])
    try send("play", pump: true)
    tick(17)
    try send("pause", pump: true)
    try send("seek", ["sourceFrame": 11900.0, "playing": false], pump: true)
    var b = SignedQueueTransport.DeckBSource(source: UInt64(ids[1]), generation: 6)
    func bReq(_ request: SignedQueueTransport.DeckBRequest) throws -> SignedQueueTransport.DeckBReceipt {
      try runner.deckB(token, request)
    }
    func wait<T>(_ why: String, step: () throws -> T?) throws -> T {
      let deadline = DispatchTime.now() + .seconds(3)
      while true {
        if let value = try step() { return value }
        require(DispatchTime.now() < deadline, why)
        tick()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.004))
      }
    }
    guard case .staged = try bReq(.stage(b, wavB, 1, NSObject(), playedTicket: UUID().uuidString)) else { fatalError("B stage") }
    let _: Bool = try wait("B primed") { if case .primed = try bReq(.observe(b)) { return true }; return nil }
    guard case .submitted = try bReq(.commit(b)) else { fatalError("B commit") }
    func bReady(_ frame: Double? = nil, playing: Bool = false) throws -> SignedQueueTransport.DeckBCursor {
      try wait("B ready") {
        if case .cursor(let c) = try bReq(.observe(b)), c.ready, c.playing == playing,
          frame == nil || c.sourceFrame == frame { return c }
        return nil
      }
    }
    _ = try bReady(0)
    func bControl(_ op: SignedQueueTransport.DeckBControl) throws {
      let _: Bool = try wait("B command submitted") { if case .submitted = try bReq(.control(b, op)) { return true }; return nil }
    }
    try bControl(.seekPaused(50050))
    _ = try bReady(50050)
    try bControl(.play)
    _ = try bReady(playing: true)
    tick(17)
    try bControl(.pause)
    _ = try bReady()
    try bControl(.seekPaused(23000))
    _ = try bReady(23000)
    try send("play", pump: true)
    try bControl(.play)
    _ = try bReady(playing: true)
    let captured = try send("stemCapture")
    require(captured["status"] as? String == "captured", "captured exact two-slot render scope")
    let initial = captured["slots"] as! [Wire]
    var a = Int((initial[0]["sourceFrame"] as! NSNumber).doubleValue)
    var bb = Int((initial[1]["sourceFrame"] as! NSNumber).doubleValue)
    var attempt = number(captured, "attempt")
    @discardableResult func stem(_ method: String, _ fields: Wire = [:]) throws -> Wire {
      try send(method, fields.merging(["attempt": attempt]) { x, _ in x })
    }
    func advance(_ frames: UInt32) { tick(frames); a += Int(frames); bb += Int(frames) }
    @discardableResult func submit(_ method: String, _ fields: Wire) throws -> Int64 {
      let queued = try stem(method, fields)
      require(queued["status"] as? String == "submitted", "submitted \(method): \(queued)")
      let sequence = number(queued, "sequence")
      let pending = try stem("stemObserve", ["sequence": sequence])
      require(pending["status"] as? String == "pending", "pre-block ACK must not adopt")
      advance(1)
      let ack = try stem("stemObserve", ["sequence": sequence])
      require(ack["status"] as? String == "applied" && number(ack, "sequence") == sequence, "exact post-block ACK")
      return sequence
    }
    func page(_ slot: Int, _ first: Int, _ n: Int) -> Wire {
      ["slot":slot, "firstFrame":first, "frames":n,
       "members":pcm[slot].map { $0.subdata(in:first*8..<(first+n)*8).base64EncodedString() }]
    }
    func source(_ slot: Int, _ i: Int) -> Double { originals[slot].withUnsafeBytes {
      Double(Int16(littleEndian: $0.loadUnaligned(fromByteOffset: 2*i, as: Int16.self))) / 32768 } }
    func part(_ slot: Int, _ role: Int, _ i: Int) -> Double { pcm[slot][role].withUnsafeBytes {
      Double(Float(bitPattern: UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4*i, as: UInt32.self)))) } }
    var phones = [false,false]
    func pfl(_ slot: Int, _ enabled: Bool) throws {
      let key: Wire = ["slot": slot == 0 ? "A" : "B", "sourceId": ids[slot], "generation": 5+slot, "outputEpoch": captured["outputStreamEpoch"]!]
      let receipt = try send("pflSubmit", key.merging(["enabled":enabled]) { $1 })
      require(receipt["status"] as? String == "submitted", "PFL submitted: \(receipt)")
      advance(1)
      let ack = try send("pflObserve", key.merging(["sequence":receipt["sequence"]!]) { $1 })
      require(ack["status"] as? String == "applied", "PFL ACK: \(ack)")
      phones[slot] = enabled
    }
    var checked = 0
    func verify(_ label: String, muted: (Int,Int)? = nil, finishHeld: (() -> Void)? = nil) {
      let starts = [a,bb]; let n = 97
      if let finishHeld { finishHeld(); a += n; bb += n } else { advance(UInt32(n)) }
      var nonzero = [false,false]
      for i in 0..<2*n {
        var v = [source(0,starts[0]*2+i),source(1,starts[1]*2+i)]
        if let (slot,role) = muted {
          let delta = part(slot,role,starts[slot]*2+i)
          nonzero[i%2] = nonzero[i%2] || abs(delta) > 1e-8
          v[slot] -= delta
        }
        let actual = [sample(UInt32(i/2*4+i%2)),sample(UInt32(i/2*4+2+i%2))]
        let expected = [Float(v[0]+v[1]), Float((phones[0] ? v[0] : 0) + (phones[1] ? v[1] : 0))]
        require(zip(actual,expected).allSatisfy { $0.bitPattern == $1.bitPattern }, "\(label) frame \(i/2) ch \(i%2): \(actual) != \(expected)")
      }
      require(muted == nil || nonzero.allSatisfy { $0 }, "distinguishable stereo contribution")
      checked += n
    }
    try submit("stemBind", page(0, a-10, 16384)); try submit("stemBind", page(1,bb-10,16384))
    verify("staged dry")
    let armed = try stem("stemArm"); require(armed["status"] as? String == "admitted", "arm")
    if args.last == "--loop-range" {
      let state = try send("loopState", ["slot":"A"])
      require(state["status"] as? String == "ready" && state["beatLoop"] as? Bool == true, "keyed range support")
      let traversal = number(state,"traversalRevision")
      let key: Wire = ["slot":"A", "sourceId":ids[0], "generation":5,
                       "outputEpoch":captured["outputStreamEpoch"]!, "traversalRevision":traversal]
      func range(_ id: Int, _ lo: Double = 48000, _ hi: Double = 144000) -> Wire {
        key.merging(["operation":"range", "loopRequest":id, "loopInFrame":lo, "loopOutFrame":hi]) { $1 }
      }
      func pending(_ r: Wire) { require(r["status"] as? String == "pending" && r["sequence"] == nil, "not admitted: \(r)") }
      func checkPositions() throws {
        for (i,k) in initial.enumerated() {
          let frame = try send("djDeckFrame", ["slot":i == 0 ? "A":"B", "sourceId":k["sourceId"]!,
            "generation":k["generation"]!, "assignmentSequence":k["assignmentSequence"]!, "outputEpoch":key["outputEpoch"]!])
          require(frame["status"] as? String == "sample" && number(frame,"sourceFrame") == Int64(i == 0 ? a:bb), "exact advancing slot \(i): \(frame)")
        }
      }
      func frontier() throws -> Int64 {
        let peer = try send("deckBObserve", ["sourceId":ids[1], "generation":6])
        require(peer["status"] as? String == "cursor" && number(peer,"traversalRevision") == number(initial[1],"traversalRevision"), "original peer traversal")
        return number(peer,"structuralSequence")
      }
      let hold = hook("sq_ffi_test_hold_file_source_read", (@convention(c) (UInt32, UInt64, UInt64) -> Void).self)
      let entered = hook("sq_ffi_test_entered_file_read", (@convention(c) () -> UInt32).self)
      let finished = hook("sq_ffi_test_finished_file_refills", (@convention(c) () -> UInt64).self)
      let holdBlock = hook("sq_ffi_test_hold_signed", (@convention(c) (UInt32, UInt32) -> Int32).self)
      let finishBlock = hook("sq_ffi_test_finish_block", (@convention(c) () -> Void).self)
      func awaitMarker(_ label: String, _ done: () -> Bool) {
        let until = DispatchTime.now() + .seconds(3)
        while !done() { require(DispatchTime.now() < until, label); usleep(250) }
      }
      try pfl(1,true)
      try submit("stemGain", ["slot":1,"role":2,"gain":0.0]); advance(480)
      try checkPositions(); verify("pre-submit", muted:(1,2))
      let before = try frontier()
      hold(2,UInt64(ids[0]),5); defer { hold(0,0,0) }
      pending(try send("loopSubmit",range(1)))
      awaitMarker("entered A file decode") { entered() == 2 }
      verify("A decode held; B bass cut", muted:(1,2)); try checkPositions()
      pending(try send("loopSubmit",range(1)))
      require(try frontier() == before, "retry has no structural sequence")
      verify("busy retry", muted:(1,2))
      let readCount = finished()
      require(entered() == 2, "reader still held after retry")
      hold(0,0,0); awaitMarker("completed private read") { entered() == 0 && finished() > readCount }
      verify("decoded but not submitted", muted:(1,2)); try checkPositions()
      require(try frontier() == before, "worker cannot submit")
      // In-file over-pool on the long fixture, out-of-extent on shorter sealed audio.
      let unavailable = range(2,0, max(144001, Double(originals[0].count / 4)))
      do { try send("loopSubmit",unavailable); require(false,"unrepresentable range") }
      catch { require((error as NSError).domain == "loopSubmit:loop_range_unavailable", "native range refusal: \(error)") }
      require(try send("loopObserve",unavailable)["status"] as? String == "not_submitted", "confirmed nonadmission")
      verify("native refusal", muted:(1,2)); try checkPositions()
      let cmd = range(3)
      require(holdBlock(97,1) == 0,"callback captured pre-jump FIFO head")
      let admitted = try send("loopSubmit",cmd)
      require(admitted["status"] as? String == "submitted" && number(admitted,"sequence") == before + 1,"exact single admission: \(admitted)")
      let seq = number(admitted,"sequence"), observe = cmd.merging(["sequence":seq]) { $1 }
      pending(try send("loopObserve",observe))
      require(try send("loopSubmit",cmd)["sequence"] as? Int64 == seq,"same admission replay before consumption")
      verify("admitted but callback has old head", muted:(1,2), finishHeld:finishBlock); try checkPositions()
      require(holdBlock(97,3) == 0,"jump consumed, post-block ACK withheld")
      pending(try send("loopObserve",observe))
      a = 48000
      verify("first jump block returns dry", finishHeld:finishBlock); try checkPositions()
      let ack = try send("loopObserve",observe)
      require(ack["status"] as? String == "applied" && number(ack,"sequence") == seq && number(ack,"traversalRevision") == seq && number(ack,"loopInFrame") == 48000 && number(ack,"loopOutFrame") == 144000,"exact applied range: \(ack)")
      do { try stem("stemPosition"); require(false,"jump retired old grant") }
      catch { require((error as NSError).domain == "stemPosition:stale_stem_attempt","old attempt") }
      let fresh: Wire = try wait("fresh B binding after range") {
        let r = try send("stemCapture"); return r["status"] as? String == "captured" ? r:nil
      }
      let slots = fresh["slots"] as! [Wire]
      require(number(slots[0],"traversalRevision") == seq && number(slots[1],"traversalRevision") == number(initial[1],"traversalRevision"),"new A traversal, same advancing B")
      attempt = number(fresh,"attempt"); a = Int(number(slots[0],"sourceFrame")); bb = Int(number(slots[1],"sourceFrame"))
      try submit("stemBind",page(1,bb-4,16384)); require(try stem("stemArm")["status"] as? String == "admitted", "fresh B-only grant")
      try submit("stemGain",["slot":1,"role":2,"gain":0.0]); advance(480)
      verify("fresh cut",muted:(1,2))
      let renewedFrontier = try frontier()
      require(try send("loopSubmit",cmd)["sequence"] as? Int64 == seq,"historical receipt only")
      do { try send("loopSubmit",range(4)); require(false,"stale traversal") }
      catch { require((error as NSError).domain == "loopSubmit:stale_traversal","stale range refusal") }
      require(try frontier() == renewedFrontier,"no replay or stale admission")
      verify("historical replay and stale submit preserve fresh cut",muted:(1,2)); try checkPositions()
      // EXIT and IN are mark edits, not jumps. A range behind an unconsumed
      // IN is first busy, then refused by that exact mark.
      let newKey = key.merging(["traversalRevision":seq]) { $1 }
      func mark(_ op: String, _ id: Int, blocked: Wire? = nil) throws {
        let m = newKey.merging(["operation":op,"loopRequest":id]) { $1 }
        var r = try send("loopSubmit",m)
        let deadline = DispatchTime.now() + .seconds(3)
        while r["status"] as? String == "pending" {
          pending(r); require(DispatchTime.now() < deadline, "mark admission")
          verify("mark waiting for file frontier", muted:(1,2)); r = try send("loopSubmit",m)
        }
        require(r["status"] as? String == "submitted", "mark admitted: \(r)")
        let expected: Int64 = op == "in" ? Int64(a) : -1
        let n = number(r,"sequence")
        if let blocked { pending(try send("loopSubmit",blocked)) }
        verify("manual \(op) without jump", muted:(1,2)); try checkPositions()
        let receipt = try send("loopObserve",m.merging(["sequence":n]) { $1 })
        require(receipt["status"] as? String == "applied" && number(receipt,"sequence") == n &&
          number(receipt,"traversalRevision") == seq && number(receipt,"loopInFrame") == expected &&
          number(receipt,"loopOutFrame") == -1, "exact manual mark: \(receipt)")
      }
      try mark("exit",5)
      let conflict = range(7).merging(["traversalRevision":seq]) { $1 }
      try mark("in",6,blocked:conflict)
      let markFrontier = try frontier()
      do { try send("loopSubmit",conflict); require(false,"range cannot overwrite manual IN") }
      catch { require((error as NSError).domain == "loopSubmit:loop_conflict", "manual mark conflict") }
      verify("refused against IN",muted:(1,2)); require(try frontier() == markFrontier, "no conflict sequence")
      try mark("exit",8)
      // Explicit disable still wins a captured old-head return. No old grant
      // may be resurrected by the later consuming callback.
      let stopRange = range(9,Double(a+512),Double(a+2048)).merging(["traversalRevision":seq]) { $1 }
      require(holdBlock(97,1) == 0,"held pre-stop block")
      let stopAdmission = try send("loopSubmit",stopRange)
      require(stopAdmission["status"] as? String == "submitted", "resident range admitted")
      require(try stem("stemDisable")["status"] as? String == "disabled","explicit Original Mix")
      verify("explicitly disabled old head", finishHeld:finishBlock)
      a = Int(number(stopRange,"loopInFrame"))
      verify("still dry on subsequent jump"); try checkPositions()
      let last = try send("loopObserve",stopRange.merging(["sequence":stopAdmission["sequence"]!]) { $1 })
      require(last["status"] as? String == "applied" && number(last,"traversalRevision") == number(stopAdmission,"sequence"), "second jump settled")
      require(try send("close",pump:true)["drained"] as? Bool == true && reset() == 0,"range scenario drained")
      print("PASS Runner range: private read, busy retry, native refusal, old-head admission, post-block jump, fresh-grant replay and Original Mix; \(checked) exact master/PFL frames")
      return
    }
    for slot in 0..<2 {
      try pfl(slot,true)
      for role in 0..<roles.count {
        try submit("stemGain", ["slot":slot,"role":role,"gain":0.0]); advance(480)
        verify("slot \(slot) \(roles[role])", muted:(slot,role))
        try submit("stemRefill", page(slot, (slot == 0 ? a : bb)-4, 16384)); verify("refill", muted:(slot,role))
        try submit("stemGain", ["slot":slot,"role":role,"gain":1.0]);advance(480)
        verify("neutral")
      }
      try pfl(slot,false)
    }
    try pfl(1,true)
    try submit("stemGain", ["slot":1,"role":2,"gain":0.0]); advance(480)
    verify("before withdrawal",muted:(1,2))
    let disabled = try stem("stemDisable"); require(disabled["status"] as? String == "disabled", "withdraw")
    verify("withdrawal dry")
    do { try stem("stemGain", ["slot":1,"role":2,"gain":0.0]); require(false,"stale gain") }
    catch { require((error as NSError).domain == "stemGain:stale_stem_attempt", "exact refusal") }
    let fresh: Wire = try wait("rebind after retirement") {
      let r = try send("stemCapture"); return r["status"] as? String == "captured" ? r : nil
    }
    attempt = number(fresh,"attempt"); let renewed = fresh["slots"] as! [Wire]
    a = Int(number(renewed[0],"sourceFrame")); bb = Int(number(renewed[1],"sourceFrame"))
    try submit("stemBind",page(1,bb-4,16384)); let rearmed = try stem("stemArm")
    require(rearmed["status"] as? String == "admitted","fresh exact binding"); try stem("stemDisable"); verify("retired rebind")
    // Re-key each traversal independently while the peer keeps playing.
    func recapture() throws {
      let fresh: Wire = try wait("retired pages released") {
        let r = try send("stemCapture"); return r["status"] as? String == "captured" ? r : nil
      }
      attempt = number(fresh,"attempt"); let k = fresh["slots"] as! [Wire]
      a = Int(number(k[0],"sourceFrame")); bb = Int(number(k[1],"sourceFrame"))
    }
    for slot in 0..<2 {
      try recapture();try submit("stemBind",page(slot,(slot == 0 ? a:bb)-4,16384));try stem("stemArm")
      try submit("stemGain",["slot":slot,"role":2,"gain":0.0]);advance(480);verify("before seek",muted:(slot,2))
      let peerFrame = slot == 0 ? bb : a
      if slot == 0 { try send("seek",["sourceFrame":52000.0,"playing":true],pump:true) }
      else { try bControl(.pause);_ = try bReady();try bControl(.seekPaused(63000));_ = try bReady(63000);try bControl(.play);_ = try bReady(playing:true) }
      do { try stem("stemGain",["slot":slot,"role":2,"gain":0.0]);require(false,"old traversal") }
      catch { require((error as NSError).domain == "stemGain:stale_stem_attempt","old traversal refusal") }
      try recapture();require((slot == 0 ? bb : a) >= peerFrame,"independent peer advanced")
      verify("post-seek dry peer and original");try stem("stemDisable")
    }
    func staleGain(_ slot: Int) throws {
      do {try stem("stemGain",["slot":slot,"role":0,"gain":0.0]);require(false,"replaced binding")}
      catch {require((error as NSError).domain == "stemGain:stale_stem_attempt","replaced attempt refused")}
    }
    try pfl(1,false);try recapture();try submit("stemBind",page(1,bb-4,16384));try stem("stemArm")
    let lastBResult = try submit("stemGain",["slot":1,"role":0,"gain":0.0]);advance(480);verify("before B replacement",muted:(1,0))
    let aBefore = a
    // Hold the old FIFO head, then the *unassigning* block after publication but
    // before its ACK. B is the only bound page: neither projection may free it.
    let hold = hook("sq_ffi_test_hold_signed", (@convention(c) (UInt32, UInt32) -> Int32).self)
    let finish = hook("sq_ffi_test_finish_block", (@convention(c) () -> Void).self)
    require(hold(7, 1) == 0, "entered callback with B still bound")
    guard case .submitted(let detach) = try bReq(.detach(b)), detach > UInt64(number(initial[1], "assignmentSequence")) else { fatalError("B detach admission") }
    func stillBorrowed() throws {
      guard case .draining(let seq) = try bReq(.observe(b)), seq == detach else { fatalError("wrong drain frontier") }
      require(try send("stemCapture")["status"] as? String == "busy", "retain B backing until exact detach completes")
    }
    try stillBorrowed(); finish()
    require(hold(7, 3) == 0, "vacant B published before unassign ACK")
    try stillBorrowed(); finish()
    // The stem poll may receive the joined native receipt before the UI's next
    // deckBObserve. A late repeat of that observation must not revoke A.
    let retiredAttempt = attempt
    let solo: Wire = try wait("A capture after exact B unassign, without restaging B") {
      let r = try send("stemCapture"); return r["status"] as? String == "captured" ? r : nil
    }
    let keys = solo["slots"] as! [Wire]
    attempt = number(solo,"attempt"); a = Int(number(keys[0],"sourceFrame"))
    require(attempt > retiredAttempt && a > aBefore && number(keys[1],"sourceId") == 0 &&
      number(keys[1],"assignmentSequence") == 0 && number(keys[1],"generation") == Int64(b.generation) &&
      number(solo,"outputStreamEpoch") == number(captured,"outputStreamEpoch"), "same epoch, B vacancy tombstone, advancing A")
    do { try stem("stemObserve",["sequence":lastBResult]); require(false,"old B receipt relabeled with solo attempt") }
    catch { require((error as NSError).domain == "stemObserve:stale_stem_receipt","previous attempt receipt refused") }
    try submit("stemBind", page(0,a-4,16384)); require(try stem("stemArm")["status"] as? String == "admitted", "solo wet grant")
    try submit("stemGain", ["slot":0,"role":0,"gain":0.0]); advance(480)
    guard case .drained = try bReq(.observe(b)) else { fatalError("late exact B drain") }
    do { try send("stemDisable",["attempt":retiredAttempt]); require(false,"old disable revoked fresh A") }
    catch { require((error as NSError).domain == "stemDisable:stale_stem_attempt","old attempt refused") }
    func soloReturn(wet: Bool) throws {
      let first = a; advance(97)
      var returned = Data()
      var changed = [false,false]
      for i in 0..<194 {
        let raw = Float(source(0,first*2+i)), cut = Float(Double(raw)-part(0,0,first*2+i))
        changed[i%2] = changed[i%2] || raw.bitPattern != cut.bitPattern
        var bits = sample(UInt32(i/2*4+i%2)).bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { returned.append(contentsOf: $0) }
        require(UInt32(littleEndian: bits) == (wet ? cut : raw).bitPattern, "A-only returned master: wet=\(wet), sample=\(i)")
      }
      require(changed.allSatisfy { $0 }, "distinguishable stereo cut")
      if let dir = ProcessInfo.processInfo.environment["SOUNDQ_STEM_VACANCY_EVIDENCE"] {
        let name = "A-\(first)-\(wet ? "wet" : "original").f32le"
        try returned.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name), options: .withoutOverwriting)
      }
    }
    try soloReturn(wet:true); try stem("stemDisable"); try soloReturn(wet:false)
    print("PASS exact B detach \(detach), pre-ACK and held-head retention, A-only fresh attempt \(attempt), 97 wet + 97 Original Mix stereo frames")
    let retiredB = b
    try staleGain(1);b = .init(source:UInt64(ids[1]),generation:7)
    guard case .staged = try bReq(.stage(b,wavB,1,NSObject())) else {fatalError("renewed B stage")}
    let _: Bool = try wait("renewed B primed") { if case .primed = try bReq(.observe(b)) {return true};return nil }
    guard case .submitted = try bReq(.commit(b)) else {fatalError("renewed B commit")}
    _ = try bReady(0); try bControl(.seekPaused(42000));_ = try bReady(42000);try bControl(.play);_ = try bReady(playing:true)
    try recapture();require(a>aBefore,"surviving A advanced");verify("renewed B starts without old cut");
    try submit("stemBind",page(0,a-4,16384));try stem("stemArm");try submit("stemGain",["slot":0,"role":1,"gain":0.0]);advance(480)
    verify("before A replacement",muted:(0,1)); let bBefore=bb
    let peer = try send("deckBObserve", ["sourceId":ids[1],"generation":7])
    let key:Wire = ["outputEpoch":captured["outputStreamEpoch"]!,"sourceId":ids[0],"generation":8,"incumbentSourceId":ids[0],"incumbentGeneration":5,
      "peerSourceId":ids[1],"peerGeneration":7,"peerRevision":peer["primaryPeerRevision"]!,"peerTraversal":peer["traversalRevision"]!,"peerPlaying":true]
    let stage=try send("primaryStage",key.merging(["path":wav.path,"localFileAuthorized":true,"baseRate":1.0]){$1});require(stage["status"] as? String == "staged","A replacement stage")
    let _:Bool=try wait("renewed A primed"){try send("primaryObserve",key)["status"] as? String == "primed" ? true:nil}
    let _:Bool=try wait("renewed A commit"){let r=try send("primaryCommit",key);let status=r["status"] as? String;require(["pending","committing","submitted"].contains(status),"A commit: \(String(describing:status))");return status == "pending" ? nil:true}
    let _:Bool=try wait("renewed A joined"){ let r=try send("primaryObserve",key);return r["status"] as? String == "ready" && r["outgoingDrained"] as? Bool == true ? true:nil }
    try staleGain(0);try send("primaryPlay",["sourceId":ids[0],"generation":8,"outputEpoch":captured["outputStreamEpoch"]!],pump:true)
    try recapture();require(bb>bBefore,"surviving B advanced");verify("renewed A starts without old cut")
    // Same source, new B generation and backing. The old detach observation
    // is not a receipt for this page. Nor is an unrelated refill's frontier.
    try submit("stemBind",page(1,bb-4,16384)); try stem("stemArm")
    try submit("stemGain",["slot":1,"role":0,"gain":0.0]); advance(480)
    do { _ = try bReq(.observe(retiredB)); require(false,"stale B drained current bank") }
    catch let e as SignedQueueError { require(e.code == "stale_source", "stale B drain identity") }
    verify("new B wet after stale drain",muted:(1,0))
    let refill = try stem("stemRefill",page(1,bb-4,16384))
    require(refill["status"] as? String == "submitted", "refill occupies structural FIFO")
    guard case .pending = try bReq(.detach(b)) else { fatalError("detach must not get a sequence") }
    require(hold(7,3) == 0, "unrelated refill published")
    guard case .draining(nil) = try bReq(.observe(b)) else { fatalError("refill is not an unassign") }
    require(try send("stemCapture")["status"] as? String == "busy", "retain unresolved backing")
    finish() // Only the refill completes. Do not retry detach.
    guard case .draining(nil) = try bReq(.observe(b)) else { fatalError("past refill ACK is not B drain") }
    let closed = try send("close",pump:true); require(closed["drained"] as? Bool == true && reset() == 0,"drained close")
    print("PASS two signed sources, ten independent post-block gains, settled master and selected PFL, rolling pages and withdrawal: \(checked) exact four-channel frames")
  }
  private static func findWaveSamples(_ data: Data) throws -> Data {
    var cursor = 12
    while cursor + 8 <= data.count {
      let tag = data.subdata(in: cursor..<(cursor+4))
      let size = Int(UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor + 4, as: UInt32.self) }))
      cursor += 8
      if tag == Data("data".utf8), cursor + size <= data.count { return data.subdata(in: cursor..<(cursor+size)) }
      cursor += size + size % 2
    }
    throw NSError(domain: "missing WAV payload", code: 1)
  }
}
