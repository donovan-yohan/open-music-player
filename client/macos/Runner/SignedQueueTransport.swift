import Darwin
import Foundation
import CoreFoundation
import CoreAudio

private extension sq_transport_snapshot_v1 {
  var cueHeld: Bool { transport_flags & UInt32(SQ_TRANSPORT_CUE_HELD) != 0 }
  var ordinaryPlaying: Bool { playing != 0 && !cueHeld }
}

// Inventory is advisory; the host still qualifies the exact device and
// negotiated map before the only authorized initial output open.
struct SignedQueueHeadphoneCandidate {
  let uid: String
  let name: String
  let nominalRate: Double
  let supported: Bool

  static func readCoreAudio() -> [Self]? {
    func property(_ selector: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
      AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    func read<T>(_ object: AudioObjectID, _ selector: UInt32, _ initial: T) -> T? {
      var address = property(selector), value = initial
      var size = UInt32(MemoryLayout<T>.size)
      let result = withUnsafeMutableBytes(of: &value) {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!)
      }
      return result == noErr && size == MemoryLayout<T>.size ? value : nil
    }
    func string(_ object: AudioObjectID, _ selector: UInt32) -> String? {
      guard let result = read(object, selector, Optional<Unmanaged<CFString>>.none), let value = result else { return nil }
      return value.takeRetainedValue() as String
    }
    func outputShape(_ device: AudioObjectID) -> [UInt32]? {
      var address = property(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput)
      let stride = MemoryLayout<AudioBuffer>.stride
      guard let header = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers) else { return nil }
      var size: UInt32 = 0
      guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
        size >= header, size <= header + 2 * stride else { return nil }
      let storage = UnsafeMutableRawPointer.allocate(byteCount: max(Int(size), MemoryLayout<AudioBufferList>.size),
        alignment: MemoryLayout<AudioBufferList>.alignment)
      defer { storage.deallocate() }
      let expected = size
      guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage) == noErr, size == expected else { return nil }
      let list = storage.assumingMemoryBound(to: AudioBufferList.self)
      guard Int(size) == header + Int(list.pointee.mNumberBuffers) * stride else { return nil }
      return UnsafeMutableAudioBufferListPointer(list).map(\.mNumberChannels)
    }
    let system = AudioObjectID(kAudioObjectSystemObject)
    var address = property(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    let stride = UInt32(MemoryLayout<AudioDeviceID>.stride)
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
      size <= 256 * stride, size % stride == 0 else { return nil }
    if size == 0 { return [] }
    var devices = [AudioDeviceID](repeating: 0, count: Int(size / stride))
    let expected = size
    let status = devices.withUnsafeMutableBytes {
      AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
    }
    guard status == noErr, size == expected else { return nil }
    var candidates: [Self] = []
    for device in devices {
      // Fail closed on incomplete UID inventory, even for ineligible devices:
      // an unread UID could be a duplicate of an otherwise eligible choice.
      guard let uid = string(device, kAudioDevicePropertyDeviceUID), !uid.isEmpty else { return nil }
      let flx4 = read(device, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) == 1 &&
        read(device, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeUSB &&
        string(device, kAudioObjectPropertyModelName) == "DDJ-FLX4"
      let shape = flx4 ? outputShape(device) : nil
      let supported = shape == [4] || shape == [2, 2]
      let rate = supported ? (read(device, kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0) : 0
      let name = supported ? string(device, kAudioObjectPropertyName) ?? "DDJ-FLX4" : ""
      candidates.append(Self(uid: uid, name: name, nominalRate: rate, supported: supported))
    }
    return candidates
  }
}

private let transportOK = sq_transport_result(SQ_TRANSPORT_OK)
private let transportBusy = sq_transport_result(SQ_TRANSPORT_BUSY)

// Match the C header's imported types, including its opaque host and out-pointers.
// The production loader has no search path or environment override.
struct SignedQueueNativeAPI {
  typealias Create = @convention(c) (UInt64, UInt32, UInt32, UnsafeMutablePointer<OpaquePointer?>) -> sq_transport_result
  typealias Attach = @convention(c) (OpaquePointer, UInt64, UInt64, UInt64, Int32, Double) -> sq_transport_result
  typealias Poll = @convention(c) (OpaquePointer, UInt64, UnsafeMutablePointer<sq_transport_file_state_v1>) -> sq_transport_result
  typealias Detach = @convention(c) (OpaquePointer, UInt64, UInt64, UInt64, UnsafeMutablePointer<UInt64>) -> sq_transport_result
  typealias Output = @convention(c) (OpaquePointer, UInt64) -> sq_transport_result
  typealias Control = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_command_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
  typealias Snapshot = @convention(c) (OpaquePointer, UInt64, UnsafeMutablePointer<sq_transport_snapshot_v1>) -> sq_transport_result
  typealias Close = @convention(c) (UnsafeMutablePointer<OpaquePointer?>, UInt64) -> sq_transport_result

  typealias TerminalClose = @convention(c) (UnsafeMutablePointer<OpaquePointer?>, UInt64, UInt64, UnsafeMutablePointer<sq_transport_close_outcome_v1>) -> sq_transport_result

  struct TwoSlot {
    typealias Stage = @convention(c) (OpaquePointer, UInt64, UInt32, UInt64, UInt64, Int32, Double) -> sq_transport_result
    typealias Assignment = @convention(c) (OpaquePointer, UInt64, UInt32, UInt64, UInt64, UnsafeMutablePointer<UInt64>) -> sq_transport_result
    typealias Control = @convention(c) (OpaquePointer, UInt64, UInt32, UnsafePointer<sq_transport_command_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
    typealias Poll = @convention(c) (OpaquePointer, UInt64, UnsafeMutablePointer<sq_transport_snapshot_v2>) -> sq_transport_result

    let stage: Stage
    let commit: Assignment
    let control: Control
    let detach: Assignment
    let poll: Poll
  }

  struct Mixer {
    typealias Submit = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_mixer_command_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
    typealias Read = @convention(c) (OpaquePointer, UInt64, UnsafeMutablePointer<sq_transport_mixer_receipt_v1>) -> sq_transport_result

    let submit: Submit
    let read: Read
    let eqSubmit: Submit?
    let gainSubmit: Submit?
    let entranceSubmit: Submit?
  }


  struct MasterReader {
    typealias Open = @convention(c) (OpaquePointer, UInt64, UInt64, UnsafeMutablePointer<OpaquePointer?>) -> sq_transport_result
    typealias Next = @convention(c) (OpaquePointer, UInt64, UInt64, UnsafeMutablePointer<sq_transport_master_contribution_v1>) -> sq_transport_result
    typealias Release = @convention(c) (UnsafeMutablePointer<OpaquePointer?>, UInt64) -> sq_transport_result
    let open: Open
    let next: Next
    let release: Release
  }

  struct HeadphoneRoute {
    typealias Open = @convention(c) (OpaquePointer, UInt64, UnsafePointer<CChar>) -> sq_transport_result
    typealias Read = @convention(c) (OpaquePointer, UInt64, UnsafeMutablePointer<sq_transport_route_state_v1>) -> sq_transport_result

    let open: Open
    let read: Read
    let blendSubmit: Mixer.Submit?
  }

  typealias LoopRangeSubmit = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_loop_command_v1>, Double, Double, UnsafeMutablePointer<UInt64>) -> sq_transport_result

  struct ManualLoop {
    typealias Submit = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_loop_command_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
    typealias Read = @convention(c) (OpaquePointer, UInt64, UInt32, UnsafeMutablePointer<sq_transport_loop_receipt_v1>) -> sq_transport_result

    let submit: Submit
    let read: Read
  }

  struct HotCue {
    typealias Submit = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_hotcue_command_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
    typealias Read = @convention(c) (OpaquePointer, UInt64, UInt32, UnsafeMutablePointer<sq_transport_hotcue_receipt_v1>) -> sq_transport_result

    let submit: Submit
    let read: Read
  }

  let image: Image
  let create: Create
  let attach: Attach
  let poll: Poll
  let detach: Detach
  let openPaused: Output
  let startOutput: Output
  let control: Control
  let snapshot: Snapshot
  let close: Close
  let terminalClose: TerminalClose?
  typealias VacantClose = @convention(c) (UnsafeMutablePointer<OpaquePointer?>, UInt64, UnsafePointer<sq_transport_vacant_a_continue_key_v1>, UnsafeMutablePointer<sq_transport_vacant_a_close_outcome_v1>) -> sq_transport_result
  var vacantClose: VacantClose? = nil
  let twoSlot: TwoSlot?
  let mixer: Mixer?
  let headphoneRoute: HeadphoneRoute?
  let manualLoop: ManualLoop?
  var loopRangeSubmit: LoopRangeSubmit? = nil
  let hotCue: HotCue?
  var transportCue: HotCue? = nil
  var stagedTransportCue: HotCue.Submit? = nil

  typealias HotCueWindow = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_hotcue_command_v1>, UInt64, UInt32, UnsafeMutablePointer<UInt64>) -> sq_transport_result
  var hotCueWindow: HotCueWindow? = nil
  typealias PlayPause = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_play_pause_command_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
  var playPause: PlayPause? = nil
  typealias EntrancePlay = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_entrance_play_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
  var entrancePlay: EntrancePlay? = nil
  typealias PollPlay = @convention(c) (OpaquePointer, UInt64, UnsafeMutablePointer<sq_transport_play_snapshot_v1>) -> sq_transport_result
  var pollPlay: PollPlay? = nil
  typealias ReadMeters = @convention(c) (OpaquePointer, UInt64, UnsafeMutablePointer<sq_transport_meters_v1>) -> sq_transport_result
  var readMeters: ReadMeters? = nil

  struct Replacement {
    typealias Stage = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_replacement_key_v1>, Int32, Double) -> sq_transport_result
    typealias Poll = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_replacement_key_v1>, UnsafeMutablePointer<sq_transport_replacement_state_v1>) -> sq_transport_result
    typealias Commit = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_replacement_key_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
    typealias Cancel = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_replacement_key_v1>) -> sq_transport_result
    let stage: Stage
    let poll: Poll
    let commit: Commit
    let cancel: Cancel
  }
  var replacement: Replacement? = nil
  struct VacantReplacement {
    typealias Read = @convention(c) (OpaquePointer, UInt64, UInt64, UnsafeMutablePointer<sq_transport_vacant_peer_v1>) -> sq_transport_result
    typealias Stage = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_replacement_key_v1>, UnsafePointer<sq_transport_vacant_peer_v1>, Int32, Double) -> sq_transport_result
    typealias Commit = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_replacement_key_v1>, UnsafePointer<sq_transport_vacant_peer_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
    let read: Read
    let stage: Stage
    let commit: Commit
  }
  var vacantReplacement: VacantReplacement? = nil
  var masterReader: MasterReader? = nil
  typealias MeasureWave = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Float>, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<UInt64>) -> UInt32
  var measureWave: MeasureWave? = nil
  typealias MeasureSpectralWave = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Float>, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<Float>, UnsafeMutablePointer<UInt32>) -> UInt32
  var measureSpectralWave: MeasureSpectralWave? = nil
  var canMeasureWave: Bool { measureWave != nil || measureSpectralWave != nil }
  struct Stems {
    typealias Submit = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_stem_command_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
    typealias Read = @convention(c) (OpaquePointer, UInt64, UInt64, UnsafeMutablePointer<sq_transport_mixer_receipt_v1>) -> sq_transport_result
    typealias Enable = @convention(c) (OpaquePointer, UInt64, UnsafePointer<sq_transport_wet_scope_v1>, UnsafeMutablePointer<UInt64>) -> sq_transport_result
    typealias Disable = @convention(c) (OpaquePointer, UInt64, UInt64, UInt64) -> sq_transport_result
    let submit: Submit
    let read: Read
    let enable: Enable
    let disable: Disable
    let current: Disable
  }
  var stems: Stems? = nil

  var explicitlyCommitsPrimary: Bool {
    manualLoop != nil || hotCue != nil || replacement != nil || transportCue != nil
  }

  final class Image {
    let handle: UnsafeMutableRawPointer
    init(_ handle: UnsafeMutableRawPointer) { self.handle = handle }
    deinit { dlclose(handle) }
  }

  static func bundled(in bundle: Bundle = .main) throws -> Self {
    guard let directory = bundle.privateFrameworksURL else { throw SignedQueueError("unavailable") }
    return try load(directory.appendingPathComponent("libsoundq_device.dylib", isDirectory: false))
  }

  // Also used by the offline fixture with the fake-platform build of this ABI.
  static func load(_ url: URL) throws -> Self {
    let path = url.resolvingSymlinksInPath().path
    guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST | RTLD_NODELETE) else {
      throw SignedQueueError("unavailable")
    }
    let image = Image(handle)
    func symbol<T>(_ name: String, _: T.Type) throws -> T {
      var info = Dl_info()
      guard let entry = dlsym(handle, name), dladdr(entry, &info) == 1, let filename = info.dli_fname,
        URL(fileURLWithPath: String(cString: filename)).resolvingSymlinksInPath().path == path else {
        throw SignedQueueError("unavailable")
      }
      return unsafeBitCast(entry, to: T.self)
    }
    // The additive surface is all-or-nothing. Existing v1 playback still loads
    // without it; B never falls back to unversioned (A) source operations.
    let twoSlot = try? TwoSlot(
      stage: symbol("sq_transport_stage_fd_v2", TwoSlot.Stage.self),
      commit: symbol("sq_transport_commit_v2", TwoSlot.Assignment.self),
      control: symbol("sq_transport_control_v2", TwoSlot.Control.self),
      detach: symbol("sq_transport_detach_v2", TwoSlot.Assignment.self),
      poll: symbol("sq_transport_poll_v2", TwoSlot.Poll.self))
    let mixer = twoSlot.flatMap { _ in
      try? Mixer(submit: symbol("sq_transport_mixer_submit_v1", Mixer.Submit.self),
        read: symbol("sq_transport_mixer_read_v1", Mixer.Read.self),
        eqSubmit: try? symbol("sq_transport_mixer_submit_v2", Mixer.Submit.self),
        gainSubmit: try? symbol("sq_transport_mixer_gain_submit_v1", Mixer.Submit.self),
        entranceSubmit: try? symbol("sq_transport_mixer_entrance_submit_v1", Mixer.Submit.self))
    }
    let headphoneRoute = mixer.flatMap { _ in
      try? HeadphoneRoute(open: symbol("sq_transport_open_headphones_v1", HeadphoneRoute.Open.self),
        read: symbol("sq_transport_route_read_v1", HeadphoneRoute.Read.self),
        blendSubmit: try? symbol("sq_transport_mixer_pfl_blend_submit_v1", Mixer.Submit.self))
    }
    let manualLoop = twoSlot.flatMap { _ in
      try? ManualLoop(submit: symbol("sq_transport_loop_submit_v1", ManualLoop.Submit.self),
        read: symbol("sq_transport_loop_read_v1", ManualLoop.Read.self))
    }
    let loopRangeSubmit = manualLoop.flatMap { _ in
      try? symbol("sq_transport_loop_range_submit_v1", LoopRangeSubmit.self)
    }
    let hotCue = twoSlot.flatMap { _ in
      try? HotCue(submit: symbol("sq_transport_hotcue_submit_v1", HotCue.Submit.self),
        read: symbol("sq_transport_hotcue_read_v1", HotCue.Read.self))
    }
    let transportCue = twoSlot.flatMap { _ in
      try? HotCue(submit: symbol("sq_transport_cue_submit_v1", HotCue.Submit.self),
        read: symbol("sq_transport_cue_read_v1", HotCue.Read.self))
    }
    let stagedTransportCue = transportCue.flatMap { _ in
      try? symbol("sq_transport_cue_submit_v2", HotCue.Submit.self)
    }
    var api = try Self(image: image,
      create: symbol("sq_transport_create", Create.self),
      attach: symbol("sq_transport_attach_file_fd", Attach.self),
      poll: symbol("sq_transport_file_poll", Poll.self),
      detach: symbol("sq_transport_detach_file", Detach.self),
      openPaused: symbol("sq_transport_open_paused", Output.self),
      startOutput: symbol("sq_transport_start_output", Output.self),
      control: symbol("sq_transport_control", Control.self),
      snapshot: symbol("sq_transport_snapshot", Snapshot.self),
      close: symbol("sq_transport_close", Close.self),
      terminalClose: try? symbol("sq_transport_close_v1", TerminalClose.self), twoSlot: twoSlot, mixer: mixer,
      headphoneRoute: headphoneRoute, manualLoop: manualLoop, loopRangeSubmit: loopRangeSubmit, hotCue: hotCue)
    api.transportCue = transportCue
    api.stagedTransportCue = stagedTransportCue
    api.hotCueWindow = hotCue.flatMap { _ in try? symbol("sq_transport_hotcue_window_v1", HotCueWindow.self) }
    api.playPause = twoSlot.flatMap { _ in
      try? symbol("sq_transport_play_pause_submit_v1", PlayPause.self)
    }
    api.entrancePlay = try? symbol("sq_transport_entrance_play_submit_v1", EntrancePlay.self)
    api.measureWave = try? symbol("sq_transport_measure_waveform_fd_v1", MeasureWave.self)
    api.readMeters = try? symbol("sq_transport_read_meters_v1", ReadMeters.self)
    api.measureSpectralWave = try? symbol("sq_transport_measure_waveform_fd_v2", MeasureSpectralWave.self)
    api.pollPlay = twoSlot.flatMap { _ in
      try? symbol("sq_transport_poll_play_v1", PollPlay.self)
    }
    api.replacement = twoSlot.flatMap { _ in
      try? Replacement(stage: symbol("sq_transport_replace_stage_fd_v1", Replacement.Stage.self),
        poll: symbol("sq_transport_replace_poll_v1", Replacement.Poll.self),
        commit: symbol("sq_transport_replace_commit_v1", Replacement.Commit.self),
        cancel: symbol("sq_transport_replace_cancel_v1", Replacement.Cancel.self))
    }
    api.vacantReplacement = api.replacement.flatMap { _ in
      try? VacantReplacement(read: symbol("sq_transport_vacant_peer_v1_read", VacantReplacement.Read.self),
        stage: symbol("sq_transport_replace_stage_fd_v2", VacantReplacement.Stage.self),
        commit: symbol("sq_transport_replace_commit_v2", VacantReplacement.Commit.self))
    }
    api.vacantClose = api.vacantReplacement.flatMap { _ in
      try? symbol("sq_transport_close_vacant_a_v1", VacantClose.self)
    }
    api.masterReader = twoSlot.flatMap { _ in
      try? MasterReader(open: symbol("sq_transport_master_reader_open_v1", MasterReader.Open.self),
        next: symbol("sq_transport_master_reader_next_v1", MasterReader.Next.self),
        release: symbol("sq_transport_master_reader_release_v1", MasterReader.Release.self))
    }
    api.stems = twoSlot.flatMap { _ in
      try? Stems(submit: symbol("sq_transport_stem_submit_v1", Stems.Submit.self),
        read: symbol("sq_transport_stem_read_v1", Stems.Read.self),
        enable: symbol("sq_transport_wet_enable_v1", Stems.Enable.self),
        disable: symbol("sq_transport_wet_disable_v1", Stems.Disable.self),
        current: symbol("sq_transport_wet_current_v1", Stems.Disable.self))
    }
    return api
  }
}

struct SignedQueueError: Error {
  let code: String
  let nativeResult: UInt32?
  var decoderStatus: Int32?
  var token: String?
  fileprivate var refusedBStage: SignedQueueTransport.DeckBSource?
  fileprivate var prepareSettlement: [String: Any]?

  init(_ code: String, nativeResult: UInt32? = nil, decoderStatus: Int32? = nil) {
    self.code = code
    self.nativeResult = nativeResult
    self.decoderStatus = decoderStatus
  }

  var details: [String: Any] {
    var result: [String: Any] = prepareSettlement ?? [:]
    if let token { result["token"] = token; result["drained"] = false }
    if let nativeResult { result["nativeResult"] = Int64(nativeResult) }
    if let decoderStatus { result["decoderStatus"] = Int64(decoderStatus) }
    if let id = refusedBStage {
      result["stageNotAdopted"] = true
      result["sourceId"] = Int64(id.source)
      result["generation"] = Int64(id.generation)
    }
    return result
  }
}

// Serialized by the existing owned-driver lane. Only Swift owns addresses
// borrowed by the native FIFO and renderer; MethodChannel bytes are copies.
private final class SignedQueueStemIngress {
  static let methods: Set<String> = ["stemCapture", "stemBind", "stemRefill", "stemGain", "stemObserve", "stemArm", "stemDisable", "stemPosition"]
  private static let maxFrames = 16_384

  private struct Key: Equatable {
    let source, generation, assignment, traversal: UInt64
    init(_ slot: sq_transport_slot_state_v2) {
      source = slot.transport.source_id
      generation = slot.transport.generation
      assignment = source == 0 ? 0 : slot.file.assignment_sequence
      traversal = slot.transport.traversal_revision
    }
    func native(_ binding: UInt64) -> sq_transport_stem_slot_v1 {
      .init(source: source, generation: generation, assignment: assignment, traversal: traversal, binding: binding)
    }
    func sameAssignment(_ current: Key) -> Bool {
      source == current.source && generation == current.generation && assignment == current.assignment
    }
    var wire: [String: Int64] { ["sourceId": Int64(source), "generation": Int64(generation),
      "assignmentSequence": Int64(assignment), "traversalRevision": Int64(traversal)] }
  }

  private final class Page {
    let samples: [UnsafeMutablePointer<Float>]
    let first: UInt64
    let count: UInt32
    init?(first: UInt64, count: UInt32, encoded: [String]) {
      let bytes = Int(count) * 8
      guard encoded.count == 5, encoded.allSatisfy({ $0.utf8.count == 4 * ((bytes + 2) / 3) }) else { return nil }
      let decoded = encoded.compactMap { Data(base64Encoded: $0) }
      guard decoded.count == 5, decoded.allSatisfy({ $0.count == bytes && $0.withUnsafeBytes { raw in
        stride(from: 0, to: bytes, by: 4).allSatisfy {
          Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: UInt32.self))).isFinite
        }
      } }) else { return nil }
      self.first = first
      self.count = count
      samples = decoded.map { data in
        let storage = UnsafeMutablePointer<Float>.allocate(capacity: bytes / 4)
        data.withUnsafeBytes { raw in
          for i in 0..<(bytes / 4) {
            (storage + i).initialize(to: Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))))
          }
        }
        return storage
      }
    }
    deinit { samples.forEach { $0.deallocate() } }
  }

  private struct Bound {
    let epoch: UInt64
    let key: Key
    let binding: UInt64
    let page: Page
  }
  private struct Pending {
    let sequence, epoch: UInt64
    let attemptID: UInt64? // Internal page retirement is not a user-command receipt.
    let slot: Int
    let operation: Int
    var next: Bound?
  }
  private struct Attempt {
    let id, epoch: UInt64
    let captureID: UUID?
    let keys: [Key]
    var grant: UInt64 = 0
  }
  private var next: UInt64 = 0
  private var attempt: Attempt?
  private var pending: Pending?
  private var settled: (attemptID: UInt64, sequence: UInt64, applied: Bool)?
  private var bound: [Bound?] = [nil, nil]
  // Native Retire drops the page but leaves its binding as the next Bind's
  // expected predecessor. This record owns no sample pointers.
  private var predecessor: [(key: Key, binding: UInt64)?] = [nil, nil]
  var needsService: Bool { attempt != nil || pending != nil || bound.contains { $0 != nil } }

  func withdraw(_ host: OpaquePointer, _ owner: UInt64, _ api: SignedQueueNativeAPI.Stems) {
    if let old = attempt, old.grant != 0 { _ = api.disable(host, owner, old.epoch, old.grant) }
    attempt = nil
  }

  func drained() {
    attempt = nil
    pending = nil
    settled = nil
    bound = [nil, nil]
    predecessor = [nil, nil]
  }

  // Called on the owner lane only at B's exact post-unassign, joined-file
  // receipt. A pre-assignment cancel has no render borrow to release. A Bind
  // or Refill may already have completed natively but still await our read:
  // settle its receipt normally without reinstalling its now-detached page.
  func didDrainB(_ read: sq_transport_slot_state_v2, unassign: UInt64) {
    let t = read.transport, f = read.file
    guard unassign != 0 else { return }
    func matches(_ page: Bound?) -> Bool {
      guard let page else { return false }
      return page.epoch == t.output_stream_epoch && page.key.source == f.source_id &&
        page.key.generation == f.generation && page.key.assignment == f.assignment_sequence
    }
    if matches(bound[1]) {
      bound[1] = nil
      predecessor[1] = nil
    }
    if let p = pending, p.slot == 1, p.sequence < unassign, matches(p.next) {
      pending?.next = nil
    }
  }

  // Poll can run after disable. It must settle an already-admitted candidate
  // before retiring a current page. If retirement can no longer be keyed, keep
  // backing until a certified detach/replacement or permanently drained close.
  func service(_ host: OpaquePointer, _ owner: UInt64, _ api: SignedQueueNativeAPI.Stems,
               _ both: sq_transport_snapshot_v2) {
    let keys = [Key(both.slots.0), Key(both.slots.1)]
    let epoch = both.slots.0.transport.output_stream_epoch
    if let live = attempt, live.epoch != epoch || live.keys != keys ||
        (live.grant != 0 && api.current(host, owner, epoch, live.grant) != SQ_TRANSPORT_OK) {
      withdraw(host, owner, api)
    }
    if let p = pending {
      var receipt = sq_transport_mixer_receipt_v1()
      guard api.read(host, owner, p.sequence, &receipt) == SQ_TRANSPORT_OK,
        receipt.sequence == p.sequence, receipt.output_stream_epoch == p.epoch, receipt.completed_structural_sequence >= p.sequence,
        receipt.result == SQ_TRANSPORT_MIXER_APPLIED || receipt.result == SQ_TRANSPORT_MIXER_REFUSED else { return }
      let applied = receipt.result == SQ_TRANSPORT_MIXER_APPLIED
      if applied {
        switch p.operation {
        case SQ_TRANSPORT_STEM_BIND, SQ_TRANSPORT_STEM_REFILL:
          bound[p.slot] = p.next
          predecessor[p.slot] = p.next.map { ($0.key, $0.binding) }
        case SQ_TRANSPORT_STEM_RETIRE: bound[p.slot] = nil
        default: break
        }
      } else if p.operation != SQ_TRANSPORT_STEM_RETIRE {
        withdraw(host, owner, api)
      }
      if let id = p.attemptID { settled = (id, p.sequence, applied) }
      pending = nil
    }
    if attempt == nil {
      for i in keys.indices {
        guard let old = bound[i] else { continue }
        if !old.key.sameAssignment(keys[i]) {
          let slot = i == 0 ? both.slots.0 : both.slots.1
          if slot.transport.output_stream_epoch == old.epoch && keys[i].source > 0 &&
              slot.file.source_id == keys[i].source && slot.file.generation == keys[i].generation &&
              keys[i].assignment > old.key.assignment &&
              slot.transport.completed_structural_sequence >= keys[i].assignment {
            bound[i] = nil
            predecessor[i] = nil
          }
          continue
        }
        // A's tagged EOF can still certify Continue with a paused or vacant B.
        // Retiring either page would advance the frontier owed to a CUE retry.
        // A joined vacancy may retain its callback generation, not its source.
        let a = both.slots.0, b = both.slots.1.transport
        if old.epoch == epoch, old.key == keys[i],
          b.source_id == b.accepted_source_id, b.source_id == 0 || b.generation == b.accepted_generation,
          b.playing == 0, a.transport.playing == 0,
          a.transport.source_id != 0, a.transport.source_id == a.transport.accepted_source_id,
          a.transport.generation == a.transport.accepted_generation,
          SignedQueueFileDriver.Sample(transport: a.transport, file: a.file).eof { continue }
        var c = command(epoch, i, keys[i], old.binding, SQ_TRANSPORT_STEM_RETIRE)
        var sequence: UInt64 = 0
        if api.submit(host, owner, &c, &sequence) == SQ_TRANSPORT_OK {
          pending = Pending(sequence: sequence, epoch: epoch, attemptID: nil, slot: i, operation: SQ_TRANSPORT_STEM_RETIRE, next: nil)
          return
        }
      }
    }
  }

  private func command(_ epoch: UInt64, _ slot: Int, _ key: Key, _ binding: UInt64,
                       _ operation: Int) -> sq_transport_stem_command_v1 {
    var c = sq_transport_stem_command_v1()
    c.epoch = epoch; c.slot = UInt32(slot); c.operation = UInt32(operation)
    c.source = key.source; c.generation = key.generation; c.assignment = key.assignment
    c.traversal = key.traversal; c.binding = binding
    return c
  }

  func request(_ method: String, _ fields: [String: Any], _ host: OpaquePointer, _ owner: UInt64,
               _ api: SignedQueueNativeAPI.Stems, snapshot: () throws -> sq_transport_snapshot_v2?) throws -> [String: Any] {
    func integer(_ k: String) -> UInt64? {
      guard let n = fields[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
      return Int64(n.stringValue).flatMap(UInt64.init(exactly:))
    }
    func response(_ status: String, _ attempt: UInt64, _ sequence: UInt64? = nil) -> [String: Any] {
      var result: [String: Any] = ["status": status, "attempt": Int64(attempt)]
      if let sequence { result["sequence"] = Int64(sequence) }
      return result
    }
    // The caller may have lost Capture's reply. Its UUID is only a cleanup
    // key on this lease, not authority to arm, bind or change a gain.
    let captureID: UUID?
    if let field = fields["captureId"] {
      guard let text = field as? String, text.utf8.count == 36, let uuid = UUID(uuidString: text),
        (method == "stemCapture" || method == "stemDisable"), fields["attempt"] == nil else {
        throw SignedQueueError("invalid_arguments")
      }
      captureID = uuid
    } else { captureID = nil }
    if method == "stemDisable" {
      guard let active = attempt,
        captureID.map({ $0 == active.captureID }) ?? (integer("attempt") == active.id) else {
        throw SignedQueueError("stale_stem_attempt")
      }
      withdraw(host, owner, api)
      return response("disabled", active.id)
    }
    guard let both = try snapshot() else { return ["status": "busy"] }
    service(host, owner, api, both)
    let slots = [both.slots.0, both.slots.1]
    let keys = slots.map(Key.init)
    let epoch = slots[0].transport.output_stream_epoch
    if method == "stemCapture" {
      guard attempt == nil, pending == nil, bound.allSatisfy({ $0 == nil }),
        next < UInt64(Int64.max), epoch > 0, keys[0].assignment > 0 else { return ["status": "busy"] }
      settled = nil // Never relabel a prior operation with the fresh attempt.
      next += 1
      attempt = Attempt(id: next, epoch: epoch, captureID: captureID, keys: keys)
      var reply = response("captured", next)
      reply["outputStreamEpoch"] = Int64(epoch)
      reply["slots"] = zip(keys, slots).map { key, slot -> [String: Any] in
        var value = key.wire.mapValues { $0 as Any }
        value["sourceFrame"] = slot.transport.source_frame
        value["sourceFrames"] = Int64(clamping: slot.file.source_frames)
        value["sourceRateHz"] = Int64(slot.file.source_rate_hz)
        return value
      }
      return reply
    }
    // A callback refusal ends authority, not the observer's right to its result.
    if method == "stemObserve", let settled, !settled.applied,
      integer("attempt") == settled.attemptID, integer("sequence") == settled.sequence {
      return response("refused", settled.attemptID, settled.sequence)
    }
    guard let active = attempt, integer("attempt") == active.id, active.keys == keys, active.epoch == epoch else {
      throw SignedQueueError("stale_stem_attempt")
    }
    if method == "stemPosition" {
      var value = response("current", active.id)
      value["frames"] = slots.map { $0.transport.source_frame }
      return value
    }
    if method == "stemObserve" {
      guard let sequence = integer("sequence"), sequence != 0 else { throw SignedQueueError("invalid_arguments") }
      if pending?.sequence == sequence { return response("pending", active.id, sequence) }
      guard let settled, settled.attemptID == active.id, settled.sequence == sequence else { throw SignedQueueError("stale_stem_receipt") }
      return response(settled.applied ? "applied" : "refused", active.id, sequence)
    }
    guard pending == nil else { return response("busy", active.id) }
    if method == "stemArm" {
      guard active.grant == 0 else { throw SignedQueueError("stale_stem_attempt") }
      let completed = slots[0].transport.completed_structural_sequence
      guard slots.allSatisfy({ $0.transport.owner == owner && $0.transport.output_stream_epoch == epoch &&
        $0.transport.accepted_structural_sequence == completed && $0.transport.completed_structural_sequence == completed }) else {
        return response("busy", active.id)
      }
      var scope = sq_transport_wet_scope_v1(epoch: epoch, structural_sequence: completed,
        slots: (keys[0].native(bound[0]?.binding ?? 0), keys[1].native(bound[1]?.binding ?? 0)))
      var grant: UInt64 = 0
      let result = api.enable(host, owner, &scope, &grant)
      if result == SQ_TRANSPORT_BUSY { return response("busy", active.id) }
      guard result == SQ_TRANSPORT_OK, grant != 0 else {
        withdraw(host, owner, api); throw SignedQueueError("stem_arm_refused", nativeResult: result)
      }
      attempt?.grant = grant
      return response("admitted", active.id)
    }
    guard let index = integer("slot"), index < 2 else { throw SignedQueueError("invalid_arguments") }
    let i = Int(index), slot = slots[i], old = bound[i]
    let operation = method == "stemBind" ? SQ_TRANSPORT_STEM_BIND : method == "stemRefill" ? SQ_TRANSPORT_STEM_REFILL : SQ_TRANSPORT_STEM_GAIN
    let prior = predecessor[i].flatMap { $0.key.sameAssignment(keys[i]) ? $0.binding : nil }
    var c = command(epoch, i, keys[i], old?.binding ?? prior ?? 0, operation)
    var candidate: Page?
    if operation == SQ_TRANSPORT_STEM_GAIN {
      guard active.grant != 0, old != nil, let role = integer("role"), role < 5,
        let gain = fields["gain"] as? NSNumber, CFGetTypeID(gain) != CFBooleanGetTypeID(),
        (0...1).contains(gain.doubleValue) else { throw SignedQueueError("invalid_arguments") }
      c.channel = UInt32(role); c.gain = gain.doubleValue
    } else {
      guard operation == SQ_TRANSPORT_STEM_BIND ? old == nil && active.grant == 0 : old != nil && active.grant != 0,
        keys[i].assignment > 0, slot.file.source_rate_hz == 48_000,
        let first = integer("firstFrame"), let count = integer("frames"), count >= 2, count <= Self.maxFrames,
        first + count <= slot.file.source_frames, let arrays = fields["members"] as? [String],
        let page = Page(first: first, count: UInt32(count), encoded: arrays) else { throw SignedQueueError("invalid_arguments") }
      candidate = page
      c.source_frames = slot.file.source_frames; c.first_frame = page.first; c.frames = page.count
      c.samples = (UnsafePointer(page.samples[0]), UnsafePointer(page.samples[1]), UnsafePointer(page.samples[2]),
        UnsafePointer(page.samples[3]), UnsafePointer(page.samples[4]))
    }
    var sequence: UInt64 = 0
    let result = api.submit(host, owner, &c, &sequence)
    if result == SQ_TRANSPORT_BUSY { return response("busy", active.id) }
    guard result == SQ_TRANSPORT_OK else {
      withdraw(host, owner, api); throw SignedQueueError("stem_submit_refused", nativeResult: result)
    }
    pending = Pending(sequence: sequence, epoch: epoch, attemptID: active.id, slot: i, operation: operation,
      next: candidate.map { Bound(epoch: epoch, key: keys[i], binding: old?.binding ?? sequence, page: $0) })
    return response("submitted", active.id, sequence)
  }
}

// Export only a positive, owner-authenticated observation. The response token
// identifies the lease on the channel; the random native owner stays here.
private struct SignedQueueTerminalReceipt {
  enum OnAir: String { case a = "A", b = "B", aEnded = "AEnded" }
  struct Slot {
    let source, generation, traversal, rate: Int64
    let frame: Double
    let playing: Bool

    init?(_ slot: sq_transport_terminal_slot_v1, frontier: UInt64) {
      guard slot.state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT,
        let source = Int64(exactly: slot.source_id), source > 0,
        let generation = Int64(exactly: slot.generation), generation > 0,
        let traversal = Int64(exactly: slot.traversal_revision), traversal > 0,
        slot.traversal_revision <= frontier, (8000...192000).contains(slot.source_rate_hz),
        slot.source_frame.isFinite, slot.source_frame >= 0 else { return nil }
      self.source = source
      self.generation = generation
      self.traversal = traversal
      rate = Int64(slot.source_rate_hz)
      frame = slot.source_frame
      playing = slot.intent == SQ_TRANSPORT_TERMINAL_INTENT_PLAYING
    }

    var wire: [String: Any] {
      ["sourceId": source, "generation": generation, "traversalRevision": traversal,
       "sourceRateHz": rate, "sourceFrame": frame, "playing": playing]
    }
  }

  let onAir: OnAir
  let epoch, rendered, frontier: Int64
  let a: Slot
  let b: Slot?

  init?(_ receipt: sq_transport_close_outcome_v1, owner: UInt64, epoch: UInt64) {
    guard receipt.owner == owner, receipt.output_stream_epoch == epoch,
      let epoch = Int64(exactly: epoch), epoch > 0, receipt.drained == 1,
      receipt.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED,
      receipt.device_result == SQ_DEVICE_OK.rawValue, receipt.native_error == 0,
      let rendered = Int64(exactly: receipt.rendered_frames), rendered > 0,
      receipt.accepted_structural_sequence == receipt.completed_structural_sequence,
      let frontier = Int64(exactly: receipt.completed_structural_sequence),
      let a = Slot(receipt.slots.0, frontier: receipt.completed_structural_sequence) else { return nil }
    let b = Slot(receipt.slots.1, frontier: receipt.completed_structural_sequence)
    switch Int(receipt.on_air) {
    case SQ_TRANSPORT_TERMINAL_ON_AIR_A_ONLY where a.playing && b != nil: onAir = .a
    case SQ_TRANSPORT_TERMINAL_ON_AIR_B_ONLY where b?.playing == true: onAir = .b
    case SQ_TRANSPORT_TERMINAL_ON_AIR_A_NATURAL_END
      where receipt.slots.0.intent == SQ_TRANSPORT_TERMINAL_INTENT_ENDED &&
        (b != nil || receipt.slots.1.state == SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED): onAir = .aEnded
    default: return nil
    }
    self.epoch = epoch
    self.rendered = rendered
    self.frontier = frontier
    self.a = a
    self.b = b
  }

  func matches(_ pair: SignedQueueTransport.PrimaryContinuePair) -> Bool {
    // Genuine vacancy can attest natural EOF, never a typed A/B continue.
    guard onAir != .aEnded, let b else { return false }
    return UInt64(epoch) == pair.primary.epoch &&
      UInt64(a.source) == pair.primary.source.source && UInt64(a.generation) == pair.primary.source.generation &&
      UInt64(b.source) == pair.peer.source && UInt64(b.generation) == pair.peer.generation &&
      UInt64(a.traversal) == pair.primaryTraversal && UInt64(b.traversal) == pair.peerTraversal
  }

  var wire: [String: Any] {
    var result: [String: Any] = ["schema": 1, "onAir": onAir.rawValue, "outputEpoch": epoch,
      "renderedFrames": rendered, "structuralSequence": frontier, "slotA": a.wire]
    if let b { result["slotB"] = b.wire }
    return result
  }
}

// A separate projection: neither v1 pair selection nor natural completion.
private struct SignedQueueVacantReceipt {
  let wire: [String: Any]

  init?(_ result: sq_transport_vacant_a_close_outcome_v1, owner: UInt64,
        key: SignedQueueTransport.PrimaryContinueVacant) {
    let terminal = result.terminal, certificate = result.vacant_a
    guard terminal.owner == owner, terminal.drained == 1,
      terminal.output_stream_epoch == key.primary.epoch,
      terminal.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED,
      terminal.device_result == SQ_DEVICE_OK.rawValue, terminal.native_error == 0,
      terminal.on_air == SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER,
      terminal.slots.1.state == SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED,
      terminal.accepted_structural_sequence == key.frontier,
      terminal.completed_structural_sequence == key.frontier,
      certificate.certified == 1, certificate.peer.output_stream_epoch == key.primary.epoch,
      certificate.peer.callback_generation == key.vacancy.callback,
      certificate.peer.accepted_generation == key.vacancy.accepted,
      certificate.master_gain.isFinite, certificate.master_gain > 0,
      let rendered = Int64(exactly: terminal.rendered_frames),
      let first = Int64(exactly: certificate.master_block_first_frame),
      certificate.master_block_frames > 0, first < rendered,
      rendered - first == Int64(certificate.master_block_frames),
      let a = SignedQueueTerminalReceipt.Slot(terminal.slots.0, frontier: key.frontier),
      a.playing, a.frame > 0, UInt64(a.source) == key.primary.source.source,
      UInt64(a.generation) == key.primary.source.generation,
      UInt64(a.traversal) == key.traversal else { return nil }
    wire = ["schema": 1, "outputEpoch": Int64(key.primary.epoch),
      "renderedFrames": rendered, "structuralSequence": Int64(key.frontier),
      "vacancyCallbackGeneration": Int64(key.vacancy.callback),
      "vacancyAcceptedGeneration": Int64(key.vacancy.accepted),
      "masterBlockFirstFrame": first, "masterBlockFrames": Int64(certificate.master_block_frames),
      "masterGain": certificate.master_gain, "slotA": a.wire]
  }
}


// Mutated only on the native owner lane until verified close releases that
// claim. Afterwards the wire coordinator owns this mailbox, not the driver.
private final class SignedQueuePlayedJournal {
  private struct Key: Hashable {
    let slot: UInt32
    let source, generation, sequence: UInt64
  }
  private enum Binding {
    case ticket(String), unbound
  }

  private static let nativeCapacity = 64
  private static let liveCapacity = 64
  private static let admissionCapacity = 256
  private static let pageSize = 16
  private let api: SignedQueueNativeAPI.MasterReader?
  private var reader: OpaquePointer?
  private var epoch: UInt64?
  private var status: String
  private var reason: String?
  private(set) var opened = false
  private var finalNativeDrainDone = false
  private var finished = false
  private var finishedDeliveredThrough: Int64?
  private(set) var retireable = false
  private var tickets: [Key: Binding] = [:]
  private var receipts: [[String: Any]] = []
  private var lastPosition: (frame: UInt64, slot: UInt32)?
  private var serial: Int64 = 0
  private var acknowledged: Int64 = 0
  private var delivered: Int64 = 0

  init(_ api: SignedQueueNativeAPI.MasterReader?, unavailable reason: String?) {
    self.api = api
    self.reason = reason
    status = api == nil ? "unavailable" : "pending"
  }

  func open(_ host: OpaquePointer, owner: UInt64, snapshot: SignedQueueNativeAPI.Snapshot) {
    guard let api, status == "pending" else { return }
    var sample = sq_transport_snapshot_v1()
    guard snapshot(host, owner, &sample) == transportOK, sample.owner == owner,
      let exactEpoch = Int64(exactly: sample.output_stream_epoch), exactEpoch > 0 else {
      status = "unavailable"; reason = "epoch_unavailable"
      return
    }
    epoch = sample.output_stream_epoch
    guard api.open(host, owner, sample.output_stream_epoch, &reader) == transportOK, reader != nil else {
      status = "unavailable"; reason = "reader_refused"
      return
    }
    opened = true
    status = "available"
  }

  func admit(slot: UInt32, source: UInt64, generation: UInt64, sequence: UInt64, ticket: String?) {
    guard status == "available", tickets.count < Self.admissionCapacity else { return }
    // Never evict an uncredited incumbent on cutover. A post-capacity key
    // encountering real PCM will report an unresolved record and an explicit gap.
    let key = Key(slot: slot, source: source, generation: generation, sequence: sequence)
    tickets[key] = ticket.map(Binding.ticket) ?? .unbound
  }

  func drain(owner: UInt64, final: Bool = false) {
    guard !finalNativeDrainDone, status == "available", let api, let reader, let epoch else { return }
    let limit = Self.liveCapacity + (final ? Self.nativeCapacity : 0)
    // At successful close the producer has joined. Reserve an entire native
    // FIFO beyond the live limit so cleanup never waits for an app ACK.
    while final || receipts.count < limit {
      var native = sq_transport_master_contribution_v1()
      let result = api.next(reader, owner, epoch, &native)
      if result == SQ_TRANSPORT_EXHAUSTED { gap("native_exhausted"); return }
      guard result == transportOK else { gap("native_read_failed"); return }
      if native.source_id == 0 && native.output_stream_epoch == 0 && native.generation == 0 &&
        native.assignment_sequence == 0 && native.traversal_revision == 0 && native.structural_sequence == 0 &&
        native.output_frame == 0 && native.slot == 0 && native.reserved == 0 { return }
      guard receipts.count < limit else { gap("native_capacity_mismatch"); return }
      guard native.output_stream_epoch == epoch, native.reserved == 0,
        (native.slot == SQ_TRANSPORT_SLOT_A || native.slot == SQ_TRANSPORT_SLOT_B),
        let source = Int64(exactly: native.source_id), source > 0,
        let generation = Int64(exactly: native.generation), generation > 0,
        let assignment = Int64(exactly: native.assignment_sequence), assignment > 0,
        let traversal = Int64(exactly: native.traversal_revision), traversal >= assignment,
        let frontier = Int64(exactly: native.structural_sequence), frontier >= traversal,
        let frame = Int64(exactly: native.output_frame), serial < Int64.max,
        lastPosition.map({ native.output_frame > $0.frame ||
          (native.output_frame == $0.frame && native.slot > $0.slot) }) ?? true else {
        gap("native_receipt_invalid"); return
      }
      let key = Key(slot: native.slot, source: native.source_id, generation: native.generation,
        sequence: native.assignment_sequence)
      serial += 1
      var wire: [String: Any] = ["receiptId": serial, "slot": native.slot == SQ_TRANSPORT_SLOT_A ? "A" : "B",
        "outputEpoch": Int64(epoch), "sourceId": source, "generation": generation,
        "assignmentSequence": assignment, "traversalRevision": traversal,
        "structuralSequence": frontier, "outputFrame": frame]
      let binding = tickets.removeValue(forKey: key)
      switch binding {
      case .ticket(let ticket): wire["binding"] = "bound"; wire["playedTicket"] = ticket
      case .unbound: wire["binding"] = "unbound"
      case nil: wire["binding"] = "unresolved"
      }
      lastPosition = (native.output_frame, native.slot)
      receipts.append(wire)
      // All valid load admissions and destructive reads share one lane. No
      // pending commit can supply a key after this read. Retain the exact raw
      // record, but never remap it or trust a suffix past uncertain identity.
      if binding == nil { gap("assignment_unresolved"); return }
    }
  }

  private func gap(_ reason: String) { status = "gap"; self.reason = reason }

  func finish(owner: UInt64) throws {
    guard !finished else { return }
    drain(owner: owner, final: true)
    finalNativeDrainDone = true
    if reader != nil {
      guard let api else { throw SignedQueueError("close_failed") }
      let result = api.release(&reader, owner)
      guard result == transportOK, reader == nil else {
        throw SignedQueueError("close_failed", nativeResult: result)
      }
    }
    tickets.removeAll()
    if status == "pending" { status = "unavailable"; reason = "not_started" }
    finished = true
  }

  func read(token: String, expectedEpoch: UInt64?, owner: UInt64?) throws -> [String: Any] {
    if let epoch, let expectedEpoch, expectedEpoch != epoch { throw SignedQueueError("stale_epoch") }
    if let owner { drain(owner: owner) }
    // Keep an outstanding page's end fixed across later audio. A partial ACK
    // exposes its remaining suffix, not entries the caller has not yet seen.
    let count = delivered > acknowledged ? Int(delivered - acknowledged) : Self.pageSize
    let page = Array(receipts.prefix(count))
    let end = (page.last?["receiptId"] as? Int64) ?? acknowledged
    delivered = max(delivered, end)
    if finished { finishedDeliveredThrough = end }
    var wire: [String: Any] = ["schema": 1, "token": token, "status": status, "finished": finished,
      "acknowledgedThrough": acknowledged, "deliveredThrough": end, "receipts": page,
      "hasMore": receipts.count > page.count]
    if let epoch { wire["outputEpoch"] = Int64(epoch) }
    if let reason { wire["reason"] = reason }
    return wire
  }

  func acknowledge(token: String, expectedEpoch: UInt64?, through: Int64, final: Bool) throws -> [String: Any] {
    guard expectedEpoch == epoch else { throw SignedQueueError("stale_epoch") }
    guard through <= delivered, !final || (finishedDeliveredThrough == serial && through == serial) else {
      throw SignedQueueError("invalid_played_ack")
    }
    if through > acknowledged {
      receipts.removeFirst(Int(through - acknowledged))
      acknowledged = through
    }
    if final { retireable = true }
    var wire: [String: Any] = ["schema": 1, "token": token, "acknowledgedThrough": acknowledged,
      "finalAcknowledged": retireable]
    if let epoch { wire["outputEpoch"] = Int64(epoch) }
    return wire
  }
}

/// Independent descriptor, but exactly the inode handed to the transport's
/// worker. Neither a path nor equal decoded duration proves rendition.
private final class SignedQueueWaveInput {
  let path: String
  let statAtStage: stat

  init?(_ fd: Int32, path: String) {
    var info = stat()
    guard fstat(fd, &info) == 0 else { return nil }
    self.path = path
    statAtStage = info
  }

  private func unchanged(_ fd: Int32) -> Bool {
    var info = stat()
    let at = statAtStage
    return fstat(fd, &info) == 0 && info.st_dev == at.st_dev && info.st_ino == at.st_ino &&
      info.st_size == at.st_size && info.st_mtimespec.tv_sec == at.st_mtimespec.tv_sec &&
      info.st_mtimespec.tv_nsec == at.st_mtimespec.tv_nsec
  }

  func measure(_ api: SignedQueueNativeAPI, rate: UInt32, frames: UInt64) -> (minMax: [Float], bands: Data?)? {
    guard api.canMeasureWave else { return nil }
    let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { Darwin.close(fd) }
    guard unchanged(fd) else { return nil }
    // C consumes its descriptor. Retain this independently opened one to
    // compare the final stamp to the original transport admission, not only
    // to C's pre-decode stat (which might already see a change).
    let decoderFD = fcntl(fd, F_DUPFD_CLOEXEC, 0)
    guard decoderFD >= 0 else { return nil }
    let capacity: UInt32 = 32_768
    var pairs = [Float](repeating: 0, count: Int(capacity) * 2)
    var bands: [Float] = []
    var measuredRate: UInt32 = 0
    var measuredFrames: UInt64 = 0
    var measuredBandBins: UInt32 = 0
    let count = withExtendedLifetime(api.image) {
      if let measure = api.measureSpectralWave {
        bands = [Float](repeating: 0, count: Int(capacity) * 3)
        return measure(decoderFD, capacity, &pairs, &measuredRate, &measuredFrames, &bands, &measuredBandBins)
      }
      return api.measureWave!(decoderFD, capacity, &pairs, &measuredRate, &measuredFrames)
    }
    guard count > 0, count <= capacity, measuredRate == rate, measuredFrames == frames,
      unchanged(fd) else { return nil }
    pairs.removeLast(pairs.count - Int(count) * 2)
    let spectral = measuredBandBins == count ? bands.withUnsafeBufferPointer {
      Data(bytes: $0.baseAddress!, count: Int(count) * 3 * MemoryLayout<Float>.size)
    } : nil
    return (pairs, spectral)
  }
}

private final class SignedQueueFileDriver: FLX4SignedTransportDriver {
  private typealias Queue = SignedQueueTransport
  private static let slotA = UInt32(SQ_TRANSPORT_SLOT_A)
  private static let slotB = UInt32(SQ_TRANSPORT_SLOT_B)

  private struct PFLAdmission {
    let key: Queue.PFLKey
    let sequence: UInt64
    let target: Queue.PFLTarget
  }

  private struct PFLSettlement {
    let admission: PFLAdmission
    let frontier: Int64
    let applied: Bool

    var enabled: Bool { applied && admission.target == .cue(true) }
    var blend: Double {
      if applied, case .blend(let value) = admission.target { return value }
      return 0
    }
  }

  private enum PendingTraversal {
    case loopJump(sq_transport_loop_command_v1, Queue.LoopRange?, UInt64)
    case hotCue(sq_transport_hotcue_command_v1, UInt64)

    var sequence: UInt64 {
      switch self { case .loopJump(_, _, let sequence), .hotCue(_, let sequence): return sequence }
    }
  }

  private final class Standby {
    let source: Queue.DeckBSource
    let fileLease: AnyObject
    let playedTicket: String?
    var extent: Queue.DeckBExtent?
    var waveInput: SignedQueueWaveInput?
    var assignment: UInt64?
    var reachedReady = false
    var retiring = false
    var unassign: UInt64?
    var base: Double
    var previousBase: Double? // Prior post-block base, until the new sequence completes.
    var tempoSequence: UInt64 = 0
    var midiAnchor: FLX4DeckBAnchor?
    var midiVisible = false
    var midiPlaying = false
    var firstPlayAcknowledged = false
    var lastGesture: UInt64 = 0
    var ordinary: (sequence: UInt64, action: Queue.DeckBControl, conditional: Bool)?
    var pendingTraversal: PendingTraversal?
    var traversalRimReturn: (anchor: FLX4DeckBAnchor, gesture: UInt64, traversal: UInt64)?
    // Per-B authority, not the host-wide FIFO frontier. Play/Pause and a rim
    // return can leave both B's mode and traversal looking exactly as before.
    var peerRevision: UInt64 = 1
    var peerSequence: UInt64 = 0
    var jogTerminalSequence: UInt64 = 0

    func recordPeerCommand(_ sequence: UInt64, operation: UInt32? = nil) {
      peerRevision += 1
      peerSequence = max(peerSequence, sequence)
      if let operation, operation == SQ_TRANSPORT_TOP_END || operation == SQ_TRANSPORT_TOP_CANCEL ||
        operation == SQ_TRANSPORT_RIM_RETURN {
        jogTerminalSequence = sequence
      }
    }

    init(_ source: Queue.DeckBSource, _ fileLease: AnyObject, base: Double, playedTicket: String?) {
      self.source = source
      self.fileLease = fileLease
      self.base = base
      self.playedTicket = playedTicket
    }
  }

  private final class PrimaryReplacement {
    let key: Queue.PrimaryReplacementKey
    let peerFence: Queue.PrimaryPeerFence?
    let base: Double
    let playedTicket: String?
    var pin: AnyObject?
    var outgoing: AnyObject?
    var extent: Queue.DeckBExtent?
    var waveInput: SignedQueueWaveInput?
    var sequence: UInt64?
    var ready: Queue.DeckBCursor?
    var retiring = false
    var drained = false

    init(_ key: Queue.PrimaryReplacementKey, _ peerFence: Queue.PrimaryPeerFence?, _ base: Double, _ pin: AnyObject,
        playedTicket: String?) {
      self.key = key
      self.peerFence = peerFence
      self.base = base
      self.pin = pin
      self.playedTicket = playedTicket
    }
  }

  let owner = UInt64.random(in: 1...UInt64.max)
  private(set) var source: UInt64
  private(set) var generation: UInt64
  private var primaryPin: AnyObject?
  private var waveInput: SignedQueueWaveInput?
  private var primaryReplacement: PrimaryReplacement?
  private var replacingPrimary: Bool { primaryReplacement?.sequence != nil && primaryReplacement?.ready == nil }
  var primaryKey: SignedQueueTransport.PrimaryKey? {
    guard let epoch = primaryOutputEpoch, !replacingPrimary else { return nil }
    return .init(epoch: epoch, source: .init(source: source, generation: generation))
  }
  var basicStandbyKey: FLX4MixerStripKey? {
    guard let b = standby, b.reachedReady, !b.retiring, let epoch = primaryOutputEpoch else { return nil }
    return .init(outputEpoch: Int64(epoch), source: Int64(b.source.source), generation: Int64(b.source.generation))
  }

  private var baseRate: Double
  private var previousBase: Double?
  private var tempoSequence: UInt64 = 0
  private let api: SignedQueueNativeAPI
  var supportsNativeCrossfader: Bool { api.twoSlot != nil && api.mixer != nil }
  var supportsTransportCue: Bool { api.transportCue != nil }
  var supportsManualLoop: Bool { api.manualLoop != nil }
  var supportsHotCue: Bool { api.hotCue != nil }
  private let headphoneOutput: Queue.HeadphoneOutput?
  let played: SignedQueuePlayedJournal
  private let initialPlayedTicket: String?
  private let explicitlyCommitsPrimary: Bool
  private var host: OpaquePointer?
  private var hasFile = false
  private var detaching = false
  private var starting = false
  private(set) var primaryAssignment: UInt64?
  private var primaryOutputEpoch: UInt64?
  private var primaryPlayAdmitted = false
  private(set) var primaryScratchSequence: UInt64 = 0
  private var stagedCuePresses: [UInt32: (command: sq_transport_hotcue_command_v1, contact: UUID?, desktopInput: UUID?)] = [:]
  private var cueAdmissions: [UInt32: (sq_transport_hotcue_command_v1, UInt64, UUID?)] = [:]
  private var closing = false
  private var standby: Standby?
  private var lastBSource: Queue.DeckBSource?
  private enum MixerScope: Equatable {
    // Bind the receipt to the submit's keys, not today's primary assignment.
    case primary(Queue.DeckBSource), standby(Queue.DeckBSource), pair(Queue.DeckBSource, Queue.DeckBSource)
  }
  private struct MixerAdmission {
    let sequence, epoch: UInt64
    let scope: MixerScope
    let crossfader: sq_transport_mixer_command_v1?
  }
  private enum PendingMixer {
    case normal(MixerAdmission), phones(PFLAdmission), physical(MixerAdmission, visit: Int64)

    var wireKey: (sequence: UInt64, epoch: UInt64) {
      switch self {
      case .normal(let a), .physical(let a, _): return (a.sequence, a.epoch)
      case .phones(let a): return (a.sequence, a.key.epoch)
      }
    }
  }
  private var pendingMixer: PendingMixer?
  private let stemIngress = SignedQueueStemIngress()
  private var settledMixer: (admission: MixerAdmission, frontier: Int64, applied: Bool)?
  private var settledCrossfader: (admission: MixerAdmission, visit: Int64?, frontier: Int64)?
  private var admittedPhysicalCrossfader = false
  private var desktopMixerPriorityUntil = DispatchTime(uptimeNanoseconds: 0)
  private var pflClearedThrough: UInt64 = 0
  private var settledPFL: [UInt32: PFLSettlement] = [:]
  private var settledBlend: PFLSettlement?
  private(set) var failure: SignedQueueError?
  private(set) var extent: (rate: UInt32, frames: UInt64)?
  private(set) var playing = false
  private(set) var terminalReceipt: SignedQueueTerminalReceipt?
  private(set) var vacantReceipt: SignedQueueVacantReceipt?

  var supportsDeckB: Bool { api.twoSlot != nil }
  var supportsPflInput: Bool { headphoneOutput != nil && api.headphoneRoute != nil }
  var supportsPflBlend: Bool { supportsPflInput && api.headphoneRoute?.blendSubmit != nil }
  var supportsMixerGain: Bool { api.mixer?.gainSubmit != nil }
  var supportsEntrance: Bool { supportsStraightPlay && api.entrancePlay != nil && api.mixer?.entranceSubmit != nil }

  var supportsStraightPlay: Bool {
    supportsDeckB && api.playPause != nil && api.pollPlay != nil && api.replacement != nil
  }
  private var straightPrimaryPlay: (key: Queue.PrimaryKey, sequence: UInt64, traversal: UInt64)?
  // Native jog/pitch can be consumed without going through a Flutter control.
  // Keep their intent on this driver, never as a new scheduler or a global flag.
  private(set) var straightPlayVetoed = false

  private func recordManualMotion(_ operation: UInt32) {
    if operation == SQ_TRANSPORT_TOP_BEGIN || operation == SQ_TRANSPORT_RIM_STEP ||
      operation == SQ_TRANSPORT_SET_BASE_SPEED { straightPlayVetoed = true }
  }

  struct Sample {
    let transport: sq_transport_snapshot_v1
    let file: sq_transport_file_state_v1
    var appliedPlaySequence: UInt64 = 0
    var eof: Bool {
      transport.natural_end_count != 0 && transport.source_id == transport.natural_end_source_id &&
        transport.generation == transport.natural_end_generation &&
        transport.traversal_revision == transport.natural_end_traversal_revision &&
        transport.output_stream_epoch == transport.natural_end_output_stream_epoch
    }
    var ready: Bool {
      file.phase == SQ_TRANSPORT_FILE_READY && file.flags & UInt32(SQ_TRANSPORT_FILE_NO_DATA) == 0
    }
  }

  init(api: SignedQueueNativeAPI, source: UInt64, generation: UInt64, baseRate: Double,
       headphoneOutput: SignedQueueTransport.HeadphoneOutput?, playedTicket: String?, hasPlayedCapacity: Bool) {
    self.api = api
    self.source = source
    self.generation = generation
    self.baseRate = baseRate
    self.headphoneOutput = headphoneOutput
    initialPlayedTicket = playedTicket
    let unavailable: String?
    if playedTicket == nil { unavailable = "not_requested" }
    else if api.masterReader == nil { unavailable = "symbols_unavailable" }
    else if !hasPlayedCapacity { unavailable = "mailbox_capacity" }
    else { unavailable = nil }
    let reader = unavailable == nil ? api.masterReader : nil
    played = SignedQueuePlayedJournal(reader, unavailable: unavailable)
    explicitlyCommitsPrimary = api.explicitlyCommitsPrimary || reader != nil
  }

  // Before transfer ONLY, on the candidate lane. Keep the identical exclusive
  // descriptor in the native worker; never reopen by path at activation.
  func stage(_ path: String) throws {
    let fd = try Self.openLocalFile(path)
    waveInput = SignedQueueWaveInput(fd, path: path)
    var transferred = false
    defer { if !transferred { Darwin.close(fd) } }
    try check(api.create(owner, headphoneOutput?.rate ?? 48_000, 4096, &host))
    guard let host else { throw SignedQueueError("native_refused") }
    transferred = true  // C consumes every nonnegative FD, including refusal.
    if explicitlyCommitsPrimary, let v2 = api.twoSlot {
      // Signed performance commands require explicitly committed v2 files.
      // Keep the auto-bound v1 path on images with neither complete pair.
      try check(v2.stage(host, owner, Self.slotA, source, generation, fd, baseRate))
    } else {
      try check(api.attach(host, owner, source, generation, fd, baseRate))
    }
    hasFile = true
  }

  private static func openLocalFile(_ path: String) throws -> Int32 {
    let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw SignedQueueError("file_unavailable") }
    var info = stat()
    var fs = statfs()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size > 0, info.st_size <= Int64(SQ_TRANSPORT_FILE_MAX_BYTES),
      fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else {
      Darwin.close(fd)
      throw SignedQueueError("file_unavailable")
    }
    return fd
  }

  func warm() throws -> Bool {
    guard let host else { throw SignedQueueError("native_refused") }
    guard let file = try pollFile(host) else { return false }
    // Before start there cannot be a callback READY. Warm metadata is only a
    // successful worker receipt, never permission to start/play/jog.
    guard file.phase == SQ_TRANSPORT_FILE_PRIMED, file.assignment_sequence == 0, file.source_frames > 0,
      (8_000...192_000).contains(file.source_rate_hz) else { return false }
    extent = (file.source_rate_hz, file.source_frames)
    return true
  }

  func beginOutput() throws {
    guard let host, extent != nil, !starting, failure == nil else {
      throw SignedQueueError("native_refused")
    }
    starting = true
    played.open(host, owner: owner, snapshot: api.snapshot)
    if let selection = headphoneOutput, let route = api.headphoneRoute {
      // This is the first and only output open. The host verifies the exact UID,
      // nominal rate and channel topology before allocating AUHAL, then verifies
      // the negotiated channel map. Never fall back or reconfigure a live lease.
      let result = selection.uid.withCString { route.open(host, owner, $0) }
      try check(result, code: result == SQ_TRANSPORT_ROUTE_UNAVAILABLE ? "route_unavailable" : "native_refused")
      var negotiated = sq_transport_route_state_v1()
      try check(route.read(host, owner, &negotiated))
      guard negotiated.layout == SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34,
        negotiated.output_stream_epoch > 0, negotiated.reserved == 0 else {
        throw SignedQueueError("route_unavailable")
      }
    } else if headphoneOutput == nil {
      try check(api.openPaused(host, owner))
    } else {
      throw SignedQueueError("route_unavailable")
    }
    try check(api.startOutput(host, owner))
  }

  private func pollFile(_ host: OpaquePointer) throws -> sq_transport_file_state_v1? {
    var file = sq_transport_file_state_v1()
    let result = api.poll(host, owner, &file)
    guard result != transportBusy else { return nil }
    try check(result)
    try checkPrimary(file)
    return file
  }

  private func checkPrimary(_ file: sq_transport_file_state_v1) throws {
    guard file.source_id == source, file.generation == generation else {
      throw SignedQueueError("native_identity")
    }
    if file.phase == SQ_TRANSPORT_FILE_FAILED {
      throw SignedQueueError("decode_failed", decoderStatus: file.decoder_status)
    }
  }

  // After transfer ONLY, on FLX4's serial lane. Service file work while paused
  // or waiting for a structural receipt, even if Dart isn't requesting reads.
  func sample() throws -> Sample? {
    if let failure { throw failure }
    // The replacement progression above the ordinary sampler services both
    // files until the exact new assignment can be published atomically.
    guard starting, !replacingPrimary, let host, let extent else { return nil }
    let file: sq_transport_file_state_v1
    var read = sq_transport_snapshot_v1()
    var appliedPlaySequence: UInt64 = 0
    if (standby != nil || explicitlyCommitsPrimary), let twoSlot = api.twoSlot {
      guard let poll = try pollBothWithPlay(host, twoSlot) else { return nil }
      let both = poll.snapshot
      appliedPlaySequence = poll.applied_play_sequences.0
      file = both.slots.0.file
      read = both.slots.0.transport
      if let b = standby { reconcileBTraversal(b, both.slots.1) }
      try checkPrimary(file)
    } else {
      guard let primary = try pollFile(host) else { return nil }
      file = primary
      let status = api.snapshot(host, owner, &read)
      guard status != transportBusy else { return nil }
      try check(status)
    }
    guard read.device_result == SQ_DEVICE_OK.rawValue,
      read.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0 else {
      throw SignedQueueError("output_failed", nativeResult: read.device_result)
    }
    if explicitlyCommitsPrimary, let v2 = api.twoSlot {
      guard let assignment = primaryAssignment else {
        guard file.phase == SQ_TRANSPORT_FILE_PRIMED, file.assignment_sequence == 0 else { return nil }
        var sequence: UInt64 = 0
        let result = v2.commit(host, owner, Self.slotA, source, generation, &sequence)
        if result == transportBusy { return nil }
        try check(result)
        guard sequence != 0 else { throw SignedQueueError("native_receipt") }
        primaryAssignment = sequence
        played.admit(slot: Self.slotA, source: source, generation: generation, sequence: sequence,
          ticket: initialPlayedTicket)
        return nil
      }
      guard file.assignment_sequence == assignment else { throw SignedQueueError("native_identity") }
      // poll_v2 samples the frontier before the snapshot. Do not publish a
      // traversal from a callback whose ACK is still held.
      guard read.completed_structural_sequence >= read.traversal_revision else { return nil }
    }
    guard file.assignment_sequence != 0,
      read.completed_structural_sequence >= file.assignment_sequence else { return nil }
    guard read.owner == owner, read.source_id == source, read.generation == generation,
      read.accepted_source_id == source, read.accepted_generation == generation,
      read.output_stream_epoch > 0, read.traversal_revision > 0,
      file.source_rate_hz == extent.rate, file.source_frames == extent.frames,
      read.source_frame.isFinite, (0...Double(extent.frames)).contains(read.source_frame) else {
      throw SignedQueueError("native_identity")
    }
    if primaryOutputEpoch == nil { primaryOutputEpoch = read.output_stream_epoch }
    let sample = Sample(transport: read, file: file, appliedPlaySequence: appliedPlaySequence)
    if let pending = straightPrimaryPlay, read.completed_structural_sequence >= pending.sequence {
      straightPrimaryPlay = nil
      if primaryKey == pending.key, read.output_stream_epoch == pending.key.epoch,
        sample.appliedPlaySequence == pending.sequence, read.traversal_revision == pending.traversal {
        primaryPlayAdmitted = true
        playing = read.playing != 0
      }
    }
    if sample.eof && read.top_gesture == 0 { playing = false }
    return sample
  }

  // Only the automatic successor uses this exact paused-at-zero envelope.
  // Never rebase a stale traversal against a fresh observation.
  func submitStraightPrimary(_ key: SignedQueueTransport.PrimaryKey, traversal: UInt64) throws -> UInt64? {
    guard primaryKey == key else { throw SignedQueueError("stale_source") }
    guard supportsStraightPlay, let host, let submit = api.playPause, let v2 = api.twoSlot, explicitlyCommitsPrimary else {
      throw SignedQueueError("unavailable")
    }
    guard straightPrimaryPlay == nil, let both = try pollBoth(host, v2) else { return nil }
    guard !straightPlayVetoed, isStoppedNaturalEnd(both.slots.1) else { throw SignedQueueError("not_ready") }
    let sample = Sample(transport: both.slots.0.transport, file: both.slots.0.file)
    let t = sample.transport
    guard t.completed_structural_sequence == t.accepted_structural_sequence else { return nil }
    guard t.traversal_revision == traversal, sample.file.assignment_sequence == traversal else {
      throw SignedQueueError("stale_traversal")
    }
    guard sample.ready, t.source_frame == 0, t.playing == 0, !sample.eof,
      t.top_gesture == 0, t.rim_gesture == 0,
      !hasManualPFL(slot: Self.slotA, source: key.source, epoch: key.epoch) else {
      throw SignedQueueError("not_ready")
    }
    var command = sq_transport_play_pause_command_v1(output_stream_epoch: key.epoch,
      source_id: key.source.source, generation: key.source.generation, traversal_revision: traversal,
      operation: UInt32(SQ_TRANSPORT_PLAY), slot: Self.slotA)
    var sequence: UInt64 = 0
    let result = submit(host, owner, &command, &sequence)
    if result == transportBusy { return nil }
    if result == SQ_TRANSPORT_STALE_TRAVERSAL { throw SignedQueueError("stale_traversal") }
    try check(result)
    guard sequence > t.completed_structural_sequence else { throw SignedQueueError("native_receipt") }
    primaryPlayAdmitted = true
    straightPrimaryPlay = (key, sequence, traversal)
    return sequence
  }

  private func isStoppedNaturalEnd(_ slot: sq_transport_slot_state_v2) -> Bool {
    let t = slot.transport
    let f = slot.file
    return t.owner == owner && t.source_id != 0 && f.source_id == t.source_id && f.generation == t.generation &&
      f.assignment_sequence > 0 && t.completed_structural_sequence >= max(f.assignment_sequence, t.traversal_revision) &&
      t.source_frame == Double(f.source_frames) && t.playing == 0 && t.top_gesture == 0 && t.rim_gesture == 0 &&
      Sample(transport: t, file: f).eof
  }

  private func hasManualPFL(slot: UInt32, source: Queue.DeckBSource, epoch: UInt64) -> Bool {
    let key = Queue.PFLKey(slot: slot, source: source, epoch: epoch)
    if case .phones(let pending) = pendingMixer, pending.key == key, case .cue = pending.target { return true }
    return settledPFL[slot]?.admission.key == key
  }

  enum Submission {
    case busy, admitted(UInt64), unadmittedPlayRefusal
  }

  func submit(_ op: Int, frame: Double = 0) throws -> Submission {
    withdrawStems()
    guard let host, failure == nil else { throw SignedQueueError("native_refused") }
    var command = sq_transport_command_v1(source_id: source, generation: generation,
      gesture: 0, event_order: 0, event_time_ns: 0, value: frame, operation: UInt32(op), reserved: 0)
    var sequence: UInt64 = 0
    let result = api.control(host, owner, &command, &sequence)
    if result == transportBusy { return .busy }
    if op == SQ_TRANSPORT_PLAY, result == SQ_TRANSPORT_BAD_STATE, sequence == 0 {
      return .unadmittedPlayRefusal
    }
    try check(result)
    guard sequence != 0 else { throw SignedQueueError("native_receipt") }
    if op == SQ_TRANSPORT_PLAY { primaryPlayAdmitted = true }
    return .admitted(sequence)
  }

  func acknowledgePlaying(_ value: Bool) { playing = value }

  func submitJog(owner: UInt64, command: sq_transport_command_v1, admit: () -> Bool) -> sq_transport_result {
    guard let host, failure == nil else { return sq_transport_result(SQ_TRANSPORT_BAD_STATE) }
    guard !replacingPrimary, command.source_id == source, command.generation == generation else {
      return sq_transport_result(SQ_TRANSPORT_STALE_SOURCE)
    }
    // The v2 file contract requires an explicit first Play before scratch.
    // Refuse the pre-Play grab without revoking an otherwise healthy A lease.
    if explicitlyCommitsPrimary, command.operation == SQ_TRANSPORT_TOP_BEGIN, !primaryPlayAdmitted {
      return transportBusy
    }
    var command = command
    var sequence: UInt64 = 0
    guard admit() else { return transportBusy }
    let result = api.control(host, owner, &command, &sequence)
    if result == SQ_TRANSPORT_OK, sequence != 0 {
      if owner == self.owner { withdrawStems() }
      if command.operation == SQ_TRANSPORT_TOP_BEGIN { primaryScratchSequence = sequence }
      recordManualMotion(command.operation)
    }
    if result == SQ_TRANSPORT_OK, sequence != 0, command.operation == SQ_TRANSPORT_SET_BASE_SPEED {
      previousBase = baseRate
      tempoSequence = sequence
      baseRate = command.value
    }
    if result == SQ_TRANSPORT_BAD_STATE, command.operation == SQ_TRANSPORT_RIM_STEP {
      var read = sq_transport_snapshot_v1()
      // EOF can win immediately before a new rim step. Don't invent a rim
      // lease or close a healthy host; the next file poll will park this rim.
      if api.snapshot(host, owner, &read) == transportOK, read.playing == 0,
        read.rim_gesture == 0, read.natural_end_count != 0,
        read.natural_end_source_id == source, read.natural_end_generation == generation,
        read.natural_end_traversal_revision == read.traversal_revision,
        read.natural_end_output_stream_epoch == read.output_stream_epoch {
        return transportBusy
      }
    }
    return result
  }

  func readTransport(owner: UInt64, into snapshot: inout sq_transport_snapshot_v1) -> sq_transport_result {
    guard let host else { return sq_transport_result(SQ_TRANSPORT_BAD_STATE) }
    if replacingPrimary { return transportBusy }
    let result = api.snapshot(host, owner, &snapshot)
    if result == transportOK, explicitlyCommitsPrimary,
      snapshot.completed_structural_sequence < snapshot.traversal_revision { return transportBusy }
    return result
  }

  func navigatePausedRim(_ assignment: FLX4TransportControl.Assignment, anchor: FLX4TraversalKey,
                         right: Bool, detents: [Int], admit: () -> Bool) -> (result: sq_transport_result, sequence: UInt64) {
    let none = (sq_transport_result(SQ_TRANSPORT_STALE_SOURCE), UInt64(0))
    guard let host, assignment.owner == owner, anchor.owner == owner,
      anchor.source == assignment.source, anchor.generation == assignment.generation,
      !closing, failure == nil else { return none }
    let snapshot: sq_transport_snapshot_v1
    let frames: UInt64
    let peer: (Standby, SignedQueueNativeAPI.TwoSlot)?
    if right {
      guard let b = standby, let native = api.twoSlot, b.midiAnchor == anchor, b.midiVisible,
        !b.retiring, let bExtent = b.extent, b.source.source == assignment.source,
        b.source.generation == assignment.generation else { return none }
      guard b.ordinary == nil, b.pendingTraversal == nil,
        let pair = try? pollBoth(host, native) else { return (transportBusy, 0) }
      let read = pair.slots.1
      snapshot = read.transport
      guard read.file.assignment_sequence == b.assignment, read.file.phase != SQ_TRANSPORT_FILE_FAILED else { return none }
      frames = bExtent.frames
      peer = (b, native)
    } else {
      guard assignment.source == source, assignment.generation == generation, !replacingPrimary,
        let extent else { return none }
      var read = sq_transport_snapshot_v1()
      let result = api.snapshot(host, owner, &read)
      guard result == transportOK else { return (result, 0) }
      snapshot = read
      frames = extent.frames
      peer = nil
    }
    guard snapshot.owner == owner, snapshot.source_id == assignment.source, snapshot.generation == assignment.generation,
      snapshot.accepted_source_id == assignment.source, snapshot.accepted_generation == assignment.generation,
      snapshot.output_stream_epoch == anchor.outputEpoch,
      snapshot.device_result == SQ_DEVICE_OK.rawValue, snapshot.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0 else { return none }
    // The accepted End can precede both the released snapshot and its ACK.
    // In that window gesture flags describe the predecessor, not a refusal.
    let frontier = max(anchor.traversal, snapshot.accepted_structural_sequence, snapshot.traversal_revision)
    guard snapshot.completed_structural_sequence >= frontier else { return (transportBusy, 0) }
    guard snapshot.traversal_revision == anchor.traversal, snapshot.playing == 0,
      snapshot.top_gesture == 0, snapshot.rim_gesture == 0, snapshot.source_frame.isFinite, frames > 0 else { return none }
    let framesPerCount = 0.020 * Double(assignment.sourceRateHz)
    let target = detents.reduce(snapshot.source_frame) { frame, delta in
      min(Double(frames - 1), max(0, frame + Double(delta) * framesPerCount))
    }
    guard target != snapshot.source_frame else { return (transportOK, 0) }
    var command = sq_transport_command_v1(source_id: assignment.source, generation: assignment.generation,
      gesture: 0, event_order: 0, event_time_ns: 0, value: target, operation: UInt32(SQ_TRANSPORT_SEEK_PAUSED), reserved: 0)
    var sequence: UInt64 = 0
    guard admit() else { return (transportBusy, 0) }
    let result: sq_transport_result
    if let (b, native) = peer {
      result = native.control(host, owner, Self.slotB, &command, &sequence)
      if result == transportOK, sequence != 0 {
        b.recordPeerCommand(sequence)
        b.midiAnchor?.traversal = sequence
      }
    } else {
      result = api.control(host, owner, &command, &sequence)
    }
    if result == transportOK, sequence != 0 { straightPlayVetoed = true }
    return (result, sequence)
  }

  func revokeJogDriver(failure: sq_transport_result?) {
    self.failure = SignedQueueError("jog_revoked", nativeResult: failure)
  }

  func close(terminalObservation: Bool = false, vacant: SignedQueueTransport.PrimaryContinueVacant? = nil) throws -> Bool {
    withdrawStems()
    closing = true
    guard let current = host else { return try finishClose() }
    // Before start, cancel and poll the worker to join without blocking the
    // staging lane. After start, native close gates/drains HAL independently
    // of any unresponsive structural ACK or failed device.
    if !starting && hasFile {
      if !detaching {
        var sequence: UInt64 = 0
        let status = api.detach(current, owner, source, generation, &sequence)
        if status == transportBusy { return false }
        try check(status)
        detaching = true
      }
      var file = sq_transport_file_state_v1()
      let result = api.poll(current, owner, &file)
      if result == transportBusy { return false }
      try check(result)
      guard file.source_id == source, file.generation == generation,
        file.phase == SQ_TRANSPORT_FILE_DRAINED,
        file.flags & UInt32(SQ_TRANSPORT_FILE_WORKER_JOINED) != 0 else { return false }
      hasFile = false
    }
    if let vacant, let close = api.vacantClose {
      var key = vacant.native, outcome = sq_transport_vacant_a_close_outcome_v1()
      let status = close(&host, owner, &key, &outcome)
      if status == SQ_TRANSPORT_STALE_EPOCH {
        try check(api.close(&host, owner), code: "close_failed") // Cleanup only.
      } else {
        try check(status, code: "close_failed")
        guard host == nil else { throw SignedQueueError("close_failed") }
        vacantReceipt = SignedQueueVacantReceipt(outcome, owner: owner, key: vacant)
      }
    } else if terminalObservation, vacant == nil, let close = api.terminalClose, let epoch = primaryOutputEpoch {
      var outcome = sq_transport_close_outcome_v1()
      let status = close(&host, owner, epoch, &outcome)
      if status == SQ_TRANSPORT_STALE_EPOCH {
        // Same handle/owner, but cannot attest its epoch. Cleanup only.
        try check(api.close(&host, owner), code: "close_failed")
      } else {
        try check(status, code: "close_failed")
        guard host == nil else { throw SignedQueueError("close_failed") }
        // Native can still report a current B after a BUSY detach. The
        // Runner request already revoked that assignment's terminal authority.
        // Join the drained observation with our exact accepted peer or vacancy
        // on this same owner lane, before discarding standby custody.
        let peer = outcome.slots.1
        let eligiblePeer: Bool
        if let b = standby {
          eligiblePeer = !b.retiring && b.reachedReady &&
            b.assignment.map { $0 <= outcome.completed_structural_sequence } == true &&
            peer.state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT &&
            peer.source_id == b.source.source && peer.generation == b.source.generation
        } else {
          eligiblePeer = peer.state == SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED
        }
        if eligiblePeer {
          terminalReceipt = SignedQueueTerminalReceipt(outcome, owner: owner, epoch: epoch)
        }
      }
    } else {
      try check(api.close(&host, owner), code: "close_failed")
    }
    guard host == nil else { throw SignedQueueError("close_failed") }
    return try finishClose()
  }

  private func finishClose() throws -> Bool {
    stemIngress.drained()
    // This can retry a refused reader release after host close; never invoke a
    // second native host close or publish a new terminal observation for that.
    try played.finish(owner: owner)
    standby = nil // Successful native close gated output and joined every worker.
    primaryReplacement = nil
    primaryPin = nil
    playing = false
    return true
  }

  private func check(_ result: sq_transport_result, code: String = "native_refused") throws {
    guard result == transportOK else { throw SignedQueueError(code, nativeResult: result) }
  }

  var assignment: FLX4TransportControl.Assignment? {
    extent.map { FLX4TransportControl.Assignment(owner: owner, source: source, generation: generation,
      sourceRateHz: $0.rate, baseSpeed: baseRate, playback: playing ? .playing : .paused) }
  }

  func wire(_ sample: Sample, token: String, activating: Bool = false) -> [String: Any] {
    let t = sample.transport
    let f = sample.file
    var wire: [String: Any] = ["token": token, "sourceId": Int64(source), "generation": Int64(generation),
      "assignmentSequence": Int64(clamping: f.assignment_sequence),
      "sourceRateHz": Int64(f.source_rate_hz), "sourceFrames": Int64(clamping: f.source_frames),
      "sourceFrame": t.source_frame, "playing": playing, "rendererPlaying": t.playing != 0,
      "cueAudition": t.cueHeld,
      "ready": sample.ready, "outputEpoch": Int64(clamping: t.output_stream_epoch),
      "traversalRevision": Int64(clamping: t.traversal_revision), "eof": sample.eof,
      "naturalEndCount": Int64(clamping: t.natural_end_count),
      "missingPcmFrames": Int64(clamping: f.missing_pcm_frames),
      "missingPcm": f.flags & UInt32(SQ_TRANSPORT_FILE_NO_DATA) != 0,
      "renderedFrames": Int64(clamping: t.rendered_frames),
      "structuralSequence": Int64(clamping: t.completed_structural_sequence)]
    wire["jogSettled"] = t.top_gesture == 0 && t.rim_gesture == 0 &&
      t.completed_structural_sequence >= t.accepted_structural_sequence
    if sample.appliedPlaySequence != 0 { wire["appliedPlaySequence"] = Int64(exactly: sample.appliedPlaySequence) }
    if straightPlayVetoed { wire["straightPlayVetoed"] = true }
    if activating, api.mixer?.eqSubmit != nil { wire["mixerEqVersion"] = 1 }
    if activating, api.twoSlot != nil {
      wire["djDeckFrameVersion"] = 1
      wire["djDeckJogVersion"] = 1
    }
    if activating, api.canMeasureWave { wire["djDeckPeaksVersion"] = 1 }
    return wire
  }

  private func pollBoth(_ host: OpaquePointer, _ v2: SignedQueueNativeAPI.TwoSlot) throws -> sq_transport_snapshot_v2? {
    var read = sq_transport_snapshot_v2()
    let result = v2.poll(host, owner, &read)
    if result == transportBusy { return nil }
    try check(result)
    if let b = standby, b.retiring, stemIngress.needsService {
      _ = certifyBDrain(b, read.slots.1)
    }
    return read
  }

  func hasStagedDesktopCue(_ input: UUID, matches: CutoffMatches) -> Bool {
    stagedCuePresses.contains { slot, stage in
      let c = stage.command
      return stage.desktopInput == input && matches(slot == Self.slotA ? .a : .b,
        .init(outputEpoch: Int64(c.output_stream_epoch), source: Int64(c.source_id), generation: Int64(c.generation)),
        Int64(c.traversal_revision))
    }
  }

  typealias CutoffMatches = (FLX4TransportControl.BasicSlot, FLX4MixerStripKey, Int64) -> Bool
  func withCueCutoffScope(until: DispatchTime, expectedSequence: UInt64?, reserve: (UInt64, CutoffMatches) -> FLX4TransportControl.Cutoff) throws -> FLX4TransportControl.Cutoff {
    // The driver lane may have been occupied since this request was queued.
    guard DispatchTime.now() < until else { return .ineligible }
    guard let host else { throw SignedQueueError("not_active") }
    guard let v2 = api.twoSlot else {
      // No two-slot transport means no admissible two-slot physical CUE.
      return expectedSequence == nil ? reserve(0) { _, _, _ in false } : .ineligible
    }
    // Native publication is read on the serial file owner, outside the packet lock.
    guard let both = try pollBoth(host, v2) else { return .busy }
    let a = both.slots.0.transport, b = both.slots.1.transport
    if let seq = expectedSequence, a.completed_structural_sequence != seq || a.accepted_structural_sequence != seq {
      return .ineligible // An intervening command broke the original returned span.
    }
    for (slot, t) in [(Self.slotA, a), (Self.slotB, b)] {
      if t.cueHeld { return .cue(a.completed_structural_sequence) }
      if let (c, sequence, _) = cueAdmissions[slot], c.source_id == t.source_id,
        c.generation == t.generation, sequence > t.completed_structural_sequence { return .cue(a.completed_structural_sequence) }
    }
    return reserve(a.completed_structural_sequence) { slot, key, rev in
      let t = slot == .a ? a : b
      return t.source_id == key.source && t.generation == key.generation &&
        t.output_stream_epoch == key.outputEpoch && t.traversal_revision == rev
    }
  }

  private func pollBothWithPlay(_ host: OpaquePointer, _ v2: SignedQueueNativeAPI.TwoSlot) throws -> sq_transport_play_snapshot_v1? {
    var read = sq_transport_play_snapshot_v1()
    guard let poll = api.pollPlay else {
      guard let snapshot = try pollBoth(host, v2) else { return nil }
      read.snapshot = snapshot
      return read
    }
    let result = poll(host, owner, &read)
    if result == transportBusy { return nil }
    try check(result)
    return read
  }

  func desktopWaveInput(_ key: SignedQueueTransport.PrimaryKey, slot: UInt32,
                        assignment: UInt64) -> (SignedQueueWaveInput, SignedQueueNativeAPI, UInt32, UInt64)? {
    guard !closing, failure == nil, api.canMeasureWave, primaryOutputEpoch == key.epoch else { return nil }
    if slot == Self.slotA {
      guard primaryKey == key, primaryAssignment == assignment, let extent, let waveInput else { return nil }
      return (waveInput, api, extent.rate, extent.frames)
    }
    guard let b = standby, b.reachedReady, !b.retiring, b.source == key.source,
      b.assignment == assignment, let extent = b.extent, let waveInput = b.waveInput else { return nil }
    return (waveInput, api, extent.rate, extent.frames)
  }

  func ownsDesktopDeck(_ key: SignedQueueTransport.PrimaryKey, slot: UInt32, assignment: UInt64) -> Bool {
    guard primaryOutputEpoch == key.epoch else { return false }
    if slot == Self.slotA { return primaryKey == key && primaryAssignment == assignment }
    guard let b = standby, b.reachedReady, !b.retiring else { return false }
    return b.source == key.source && b.assignment == assignment
  }

  // One native callback sample on the existing output owner. The source cursor
  // is never derived from the listening clock or from a transport command ACK.
  func desktopDeck(_ key: SignedQueueTransport.PrimaryKey, slot: UInt32, assignment: UInt64,
                   speed: Double?, expectedTempoSequence: UInt64?, canSubmitTempo: () -> Bool,
                   jogInput: ((sq_transport_snapshot_v1) -> [String: Any])? = nil) throws -> [String: Any] {
    guard let host, let v2 = api.twoSlot, !closing, failure == nil,
      ownsDesktopDeck(key, slot: slot, assignment: assignment) else { throw SignedQueueError("stale_source") }
    let pending: [String: Any] = ["status": "pending"]
    let peer = slot == Self.slotA ? nil : standby
    let preflight = try pollBothWithPlay(host, v2)
    // Main can retire the captured route while the owner's native read is in
    // flight. Refuse even a busy result so it cannot offer a stale retry.
    if speed != nil, !canSubmitTempo() { throw SignedQueueError("stale_route") }
    guard let poll = preflight else { return pending }
    let read = slot == Self.slotA ? poll.snapshot.slots.0 : poll.snapshot.slots.1
    let t = read.transport, f = read.file
    guard t.owner == owner, t.output_stream_epoch == key.epoch,
      t.device_result == SQ_DEVICE_OK.rawValue,
      t.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0,
      t.source_id == key.source.source, t.generation == key.source.generation,
      t.accepted_source_id == key.source.source, t.accepted_generation == key.source.generation,
      f.source_id == key.source.source, f.generation == key.source.generation,
      f.assignment_sequence == assignment,
      t.completed_structural_sequence >= max(assignment, t.traversal_revision) else { return pending }
    // A settled failure for this exact assignment invalidates its last live
    // frame. Pending would retain that frame and invite another tempo retry.
    if f.phase == SQ_TRANSPORT_FILE_FAILED {
      throw SignedQueueError("decode_failed", decoderStatus: f.decoder_status)
    }
    guard f.source_frames > 0, (8_000...192_000).contains(f.source_rate_hz),
      (0...Double(f.source_frames)).contains(t.source_frame) else { return pending }
    if let b = peer {
      reconcileBTraversal(b, read)
      let status = try observeB(b, read, appliedPlaySequence: poll.applied_play_sequences.1)
      observeDeckBInput(b, status)
    }
    if let jogInput {
      guard !t.cueHeld else { return ["status": "refused"] }
      return jogInput(t)
    }
    let target = peer?.base ?? baseRate
    let rateSequence = peer?.tempoSequence ?? tempoSequence
    if let speed {
      guard canSubmitTempo() else { throw SignedQueueError("stale_route") }
      // A controller move can win before Flutter sees its next sample. Compare
      // the target assignment's latest admission, not the shared FIFO frontier.
      if let expectedTempoSequence, expectedTempoSequence != rateSequence {
        return ["status": "superseded"]
      }
      guard t.completed_structural_sequence >= t.accepted_structural_sequence,
        t.top_gesture == 0, t.rim_gesture == 0 else { return pending }
      if speed == target { return ["status": "unchanged"] }
      var command = sq_transport_command_v1(source_id: key.source.source, generation: key.source.generation,
        gesture: 0, event_order: 0, event_time_ns: 0, value: speed,
        operation: UInt32(SQ_TRANSPORT_SET_BASE_SPEED), reserved: 0)
      var sequence: UInt64 = 0
      let result = v2.control(host, owner, slot, &command, &sequence)
      if result == transportBusy { return pending }
      try check(result)
      guard sequence > t.completed_structural_sequence else { throw SignedQueueError("native_receipt") }
      recordManualMotion(command.operation)
      if let peer {
        peer.recordPeerCommand(sequence)
        peer.previousBase = target
        peer.base = speed
        peer.tempoSequence = sequence
      } else {
        previousBase = target
        baseRate = speed
        tempoSequence = sequence
      }
      return ["status": "submitted"]
    }
    let completed = rateSequence <= t.completed_structural_sequence
    let prior = peer == nil ? previousBase : peer?.previousBase
    let base = completed ? target : (prior ?? target)
    // While scratching the jog's signed speed is not a music tempo. Keep the
    // acknowledged base BPM. Ordinary positive rate includes ramp and rim.
    let rate = completed && t.top_gesture == 0 && t.rate.isFinite && t.rate > 0 ? t.rate : base
    // Top is callback-observed, unlike the control-side rim lease. Only
    // advertise a rim bend when a settled callback also shows its effect.
    let jog = t.top_gesture != 0 ? "scratch" :
      (t.rim_gesture != 0 && t.completed_structural_sequence == t.accepted_structural_sequence &&
        t.playing != 0 && rate != base ? "rimBend" : "idle")
    var sample: [String: Any] = ["status": "sample", "sourceFrame": t.source_frame,
      "sourceRateHz": Int64(f.source_rate_hz), "sourceFrames": Int64(clamping: f.source_frames),
      "baseRate": base, "rate": rate, "jogMotion": jog,
      "minSpeed": SQ_TRANSPORT_MIN_BASE_SPEED, "maxSpeed": SQ_TRANSPORT_MAX_BASE_SPEED]
    // Zero is the initial base. Never pair an unacknowledged sequence with the prior base.
    if completed { sample["tempoSequence"] = Int64(exactly: rateSequence) }
    if t.top_gesture != 0 { sample["scratchTraversal"] = Int64(exactly: t.traversal_revision) }
    // One coherent pair per A cursor read. A skipped or older meter image
    // cannot veto a cursor sample or introduce another command/poll lane.
    var meters = sq_transport_meters_v1()
    if slot == Self.slotA, let measure = api.readMeters, measure(host, owner, &meters) == transportOK,
      meters.output_stream_epoch == t.output_stream_epoch, meters.rendered_frames == t.rendered_frames,
      meters.structural_sequence == t.completed_structural_sequence {
      let b = poll.snapshot.slots.1
      func peak(_ p: sq_transport_peak_v1) -> [String: Any] {
        ["left": p.left, "right": p.right, "displayLeft": p.display_left,
         "displayRight": p.display_right, "clip": Int64(p.clip_mask)]
      }
      var wire: [String: Any] = ["end": Int64(clamping: meters.rendered_frames),
        "a": peak(meters.a), "master": peak(meters.master)]
      if b.transport.source_id != 0 {
        guard b.transport.source_id == b.transport.accepted_source_id,
          b.transport.generation == b.transport.accepted_generation,
          b.file.source_id == b.transport.source_id, b.file.generation == b.transport.generation,
          b.file.assignment_sequence > 0, b.file.assignment_sequence <= meters.structural_sequence,
          b.file.phase != SQ_TRANSPORT_FILE_FAILED else { return sample }
        wire["b"] = peak(meters.b)
        wire["peer"] = [Int64(clamping: b.transport.source_id), Int64(clamping: b.transport.generation),
          Int64(clamping: b.file.assignment_sequence)]
      }
      sample["metersV1"] = wire
    }
    return sample
  }

  func withdrawStems() {
    if let host, let stems = api.stems { stemIngress.withdraw(host, owner, stems) }
  }

  func serviceStems() {
    guard stemIngress.needsService, let host, let stems = api.stems, let v2 = api.twoSlot,
      let both = try? pollBoth(host, v2) else { return }
    stemIngress.service(host, owner, stems, both)
  }

  func stemRequest(_ method: String, _ fields: [String: Any]) throws -> [String: Any] {
    guard let host, let stems = api.stems, let v2 = api.twoSlot else { throw SignedQueueError("unavailable") }
    return try stemIngress.request(method, fields, host, owner, stems) { try pollBoth(host, v2) }
  }

  // Same native host and FLX4 owner lane as transport and both gesture streams.
  // Fader and strip writes do not change playback intent or gesture leases.
  func mixer(_ request: SignedQueueTransport.MixerRequest, admit: () -> Bool = { true },
             withEntrance: (() -> sq_transport_result) -> sq_transport_result?,
             registerStrips: (Int64, FLX4MixerStripKey, FLX4MixerStripKey?) -> Bool) throws -> [String: Any] {
    guard let v2 = api.twoSlot, let mixer = api.mixer else { return ["status": "unavailable"] }
    guard let host, starting, !closing, failure == nil else { throw SignedQueueError("not_active") }
    let pending = ["status": "pending"]
    switch request {
    case .start(let slot, let epoch, let a, let b, let traversal):
      let no = ["status": "unavailable"]
      guard supportsEntrance, let submit = api.entrancePlay, primaryOutputEpoch == epoch,
        primaryKey?.source == a, let peer = standby, peer.source == b, peer.reachedReady,
        !peer.retiring, !replacingPrimary, peer.ordinary == nil, straightPrimaryPlay == nil,
        let read = try pollBoth(host, v2) else { return no }
      let left = slot == Self.slotA
      let incoming = left ? read.slots.0 : read.slots.1
      let outgoing = left ? read.slots.1 : read.slots.0
      for (state, key) in [(read.slots.0, a), (read.slots.1, b)] {
        let t = state.transport, sample = Sample(transport: t, file: state.file)
        guard t.owner == owner, t.output_stream_epoch == epoch,
          t.source_id == key.source, t.generation == key.generation,
          t.accepted_source_id == key.source, t.accepted_generation == key.generation,
          state.file.source_id == key.source, state.file.generation == key.generation,
          t.completed_structural_sequence == t.accepted_structural_sequence,
          t.device_result == SQ_DEVICE_OK.rawValue, sample.ready, !sample.eof, !t.cueHeld,
          t.source_frame < Double(state.file.source_frames), t.top_gesture == 0, t.rim_gesture == 0 else { return no }
      }
      guard incoming.transport.traversal_revision == traversal, incoming.transport.playing == 0,
        outgoing.transport.playing != 0,
        admit() else { return no }
      func key(_ t: sq_transport_snapshot_v1) -> sq_transport_entrance_slot_v1 {
        .init(source_id: t.source_id, generation: t.generation, traversal_revision: t.traversal_revision)
      }
      var command = sq_transport_entrance_play_v1(output_stream_epoch: epoch,
        slots: (key(read.slots.0.transport), key(read.slots.1.transport)), incoming: slot, reserved: 0)
      var sequence: UInt64 = 0
      guard let result = withEntrance({ submit(host, owner, &command, &sequence) }) else { return no }
      guard result == transportOK else {
        guard sequence == 0 else { throw SignedQueueError("native_receipt") }
        return no
      }
      guard sequence > incoming.transport.completed_structural_sequence else { throw SignedQueueError("native_receipt") }
      straightPlayVetoed = true
      if left {
        straightPrimaryPlay = (.init(epoch: epoch, source: a), sequence, traversal)
      } else {
        peer.midiVisible = false
        peer.recordPeerCommand(sequence)
        peer.ordinary = (sequence, .play, true)
      }
      return ["status": "submitted", "sequence": Int64(sequence), "outputEpoch": Int64(epoch)]
    case .state(let stripVisit):
      guard let read = try pollBoth(host, v2) else { return pending }
      let a = read.slots.0.transport, b = read.slots.1.transport
      guard a.owner == owner, b.owner == owner, let epoch = Int64(exactly: a.output_stream_epoch), epoch > 0,
        a.output_stream_epoch == b.output_stream_epoch else { throw SignedQueueError("native_identity") }
      guard a.device_result == SQ_DEVICE_OK.rawValue,
        a.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0 else {
        throw SignedQueueError("output_failed", nativeResult: a.device_result)
      }
      guard a.completed_structural_sequence == a.accepted_structural_sequence,
        a.source_id == source, a.generation == generation,
        a.source_id == a.accepted_source_id, a.generation == a.accepted_generation,
        b.source_id == b.accepted_source_id,
        b.source_id == 0 || (b.generation == b.accepted_generation && standby?.retiring == false) else {
        return pending
      }
      // Vacant B uses the callback's tombstone, not the staged file generation
      // or the producer's zeroed accepted key.
      func key(_ t: sq_transport_snapshot_v1) -> [String: Int64] {
        ["sourceId": Int64(t.source_id), "generation": Int64(t.generation)]
      }
      var wire: [String: Any] = ["status": "ready", "outputEpoch": epoch, "slotA": key(a), "slotB": key(b)]
      if supportsEntrance { wire["mixInVersion"] = 1 }
      if mixer.eqSubmit != nil { wire["mixerEqVersion"] = 1 }
      if mixer.gainSubmit != nil { wire["mixerGainVersion"] = 1 }
      if let stripVisit {
        func strip(_ t: sq_transport_snapshot_v1) -> FLX4MixerStripKey {
          .init(outputEpoch: epoch, source: Int64(t.source_id), generation: Int64(t.generation))
        }
        if registerStrips(stripVisit, strip(a), b.source_id == 0 ? nil : strip(b)) {
          wire["stripVisit"] = stripVisit
        }
      }
      return wire
    case .submit(var command, let previous):
      if let previous {
        // A manual cut may have entered on the native lane before Flutter
        // observed it. Never retry an entrance against that newer receipt.
        let a = Queue.DeckBSource(source: command.slots.0.source_id, generation: command.slots.0.generation)
        let b = Queue.DeckBSource(source: command.slots.1.source_id, generation: command.slots.1.generation)
        guard try settleMixerJournal(host, mixer), let prior = settledCrossfader?.admission,
          prior.sequence == previous, prior.epoch == command.output_stream_epoch, prior.scope == .pair(a, b),
          let both = try pollBoth(host, v2),
          both.slots.0.transport.ordinaryPlaying, both.slots.1.transport.ordinaryPlaying,
          admit() else { return ["status": "unavailable"] }
      }
      if replacingPrimary && command.slot != Self.slotB { return pending }
      let submit: SignedQueueNativeAPI.Mixer.Submit
      // The legacy submitters intentionally refuse Gain, even when EQ is available.
      if previous != nil {
        guard supportsEntrance, let entranceSubmit = mixer.entranceSubmit else { return ["status": "unavailable"] }
        submit = entranceSubmit
      } else if command.operation == UInt32(SQ_TRANSPORT_MIXER_GAIN) {
        guard let gainSubmit = mixer.gainSubmit else { return ["status": "unavailable"] }
        submit = gainSubmit
      } else if command.operation >= UInt32(SQ_TRANSPORT_MIXER_EQ_LOW) {
        guard let eqSubmit = mixer.eqSubmit else { return ["status": "unavailable"] }
        submit = eqSubmit
      } else { submit = mixer.submit }
      // Runner retires B even if its native detach hits BUSY.
      if command.slots.1.source_id != 0, standby?.retiring == true { throw SignedQueueError("retiring") }
      if let epoch = primaryOutputEpoch, epoch != command.output_stream_epoch {
        try check(sq_transport_result(SQ_TRANSPORT_STALE_EPOCH), code: "stale_epoch")
      }
      let a = Queue.DeckBSource(source: command.slots.0.source_id, generation: command.slots.0.generation)
      let b = Queue.DeckBSource(source: command.slots.1.source_id, generation: command.slots.1.generation)
      let scope: MixerScope = command.slot == SQ_TRANSPORT_MIXER_PAIR ? .pair(a, b) :
        command.slot == Self.slotB ? .standby(b) : .primary(a)
      let epoch = command.output_stream_epoch
      let crossfader = command.slot == SQ_TRANSPORT_MIXER_PAIR ? command : nil
      let wireSequence = try submitMixer(host, mixer, &command, submit: submit, admit: admit, gate: withEntrance) {
        .normal(MixerAdmission(sequence: $0, epoch: epoch, scope: scope, crossfader: crossfader))
      }
      guard let wireSequence else {
        if case .physical = pendingMixer { return ["status": "pending", "physicalCrossfaderBusy": true] }
        return pending
      }
      return ["status": "submitted", "sequence": wireSequence, "outputEpoch": Int64(epoch)]
    case .observe(let epoch, let sequence):
      guard epoch == primaryOutputEpoch else { throw SignedQueueError("stale_epoch") }
      let settled = try settleMixerJournal(host, mixer)
      if !settled, case .normal(let admission) = pendingMixer, admission.sequence == sequence { return pending }
      guard let result = settledMixer, result.admission.sequence == sequence,
        result.admission.epoch == epoch else { return ["status": "superseded"] }
      guard let current = try mixerScopeCurrent(result.admission.scope, host, v2, epoch: epoch) else { return pending }
      guard current else { return ["status": "superseded"] }
      return ["status": result.applied ? "applied" : "refused",
        "sequence": Int64(sequence), "outputEpoch": Int64(epoch),
        "structuralSequence": result.frontier]
    }
  }

  // CoreMIDI provides only the latest absolute target. Keep it until the
  // incumbent journal/C lane admits it; never queue another structural write.
  func submitPhysicalCrossfader(_ motion: FLX4PhysicalCrossfader, admit: () -> Bool) -> Bool {
    guard let mixer = api.mixer, let host, starting, !closing, failure == nil,
      let key = primaryKey, motion.a.outputEpoch == Int64(key.epoch),
      motion.a.source == Int64(key.source.source), motion.a.generation == Int64(key.source.generation),
      motion.b == basicStandbyKey else { return true } // Retired target, not retryable.
    guard DispatchTime.now() >= desktopMixerPriorityUntil else { return false }
    var command = sq_transport_mixer_command_v1()
    command.output_stream_epoch = key.epoch
    command.operation = UInt32(SQ_TRANSPORT_MIXER_CROSSFADER)
    command.slot = UInt32(SQ_TRANSPORT_MIXER_PAIR)
    command.value = motion.value
    command.slots.0 = .init(source_id: key.source.source, generation: key.source.generation)
    let b = Queue.DeckBSource(source: UInt64(motion.b.source), generation: UInt64(motion.b.generation))
    command.slots.1 = .init(source_id: b.source, generation: b.generation)
    let captured = command
    do {
      guard try submitMixer(host, mixer, &command, admit: admit, physical: true, { seq in
        .physical(.init(sequence: seq, epoch: key.epoch, scope: .pair(key.source, b),
          crossfader: captured), visit: motion.visit)
      }) != nil else { return false }
      admittedPhysicalCrossfader = true
    } catch {
      // No revival on an ABI refusal, expired route, or changed owner.
    }
    return true
  }

  func physicalCrossfaderReceipt(visit: Int64) throws -> [String: Any]? {
    guard let host, let mixer = api.mixer, let v2 = api.twoSlot else { return nil }
    // Even during a continuous burst, sample the last completed receipt.
    // A newer in-flight command is not a readback, nor can it hide a prior ACK.
    _ = try settleMixerJournal(host, mixer)
    guard let result = settledCrossfader, result.visit == visit, let command = result.admission.crossfader,
      try mixerScopeCurrent(result.admission.scope, host, v2, epoch: result.admission.epoch) == true else { return nil }
    func assignment(_ key: sq_transport_mixer_assignment_v1) -> [String: Int64] {
      ["sourceId": Int64(key.source_id), "generation": Int64(key.generation)]
    }
    return ["visit": visit, "outputEpoch": Int64(result.admission.epoch),
      "sequence": Int64(result.admission.sequence), "structuralSequence": result.frontier,
      "slotA": assignment(command.slots.0), "slotB": assignment(command.slots.1), "value": command.value]
  }

  // Called at the native park turn; a stale UI endpoint is not a cutoff grant.
  // A normal drain still succeeds but cannot promote the returned selector.
  func agreesWithPhysicalCrossfader(_ pair: SignedQueueTransport.PrimaryContinuePair, pending: Bool) -> Bool {
    if pending { return false }
    guard admittedPhysicalCrossfader else { return true }
    guard let host, let mixer = api.mixer, (try? settleMixerJournal(host, mixer)) == true,
      let observed = settledCrossfader?.admission, observed.sequence == pair.crossfaderSequence,
      observed.epoch == pair.primary.epoch, observed.scope == .pair(pair.primary.source, pair.peer),
      let command = observed.crossfader, command.operation == SQ_TRANSPORT_MIXER_CROSSFADER,
      command.value == 0 || command.value == 1 else { return false }
    return true
  }

  // nil is an inconclusive native poll, not retirement. Only pair receipts
  // involve B's vacant tombstone; a B strip requires the exact live READY key.
  private func mixerScopeCurrent(_ scope: MixerScope, _ host: OpaquePointer, _ v2: SignedQueueNativeAPI.TwoSlot,
      epoch: UInt64) throws -> Bool? {
    switch scope {
    case .primary(let key):
      guard !replacingPrimary, source == key.source, generation == key.generation else { return false }
    case .standby(let key):
      guard let b = standby, b.source == key, b.reachedReady, !b.retiring else { return false }
    case .pair(let a, let key):
      guard !replacingPrimary, source == a.source, generation == a.generation else { return false }
      if standby?.retiring == true { return false }
      if key.source != 0 {
        guard let b = standby, b.source == key, b.reachedReady else { return false }
      }
    }
    guard let read = try pollBoth(host, v2) else { return nil }
    func matches(_ t: sq_transport_snapshot_v1, _ key: Queue.DeckBSource) -> Bool {
      t.owner == owner && t.output_stream_epoch == epoch &&
        t.source_id == key.source && t.generation == key.generation &&
        t.accepted_source_id == key.source && (key.source == 0 || t.accepted_generation == key.generation)
    }
    switch scope {
    case .primary(let key): return matches(read.slots.0.transport, key)
    case .standby(let key): return matches(read.slots.1.transport, key)
    case .pair(let a, let b): return matches(read.slots.0.transport, a) && matches(read.slots.1.transport, b)
    }
  }

  // Native has one latest receipt across both families. Snapshot the typed
  // result before admitting any command capable of superseding it.
  private func readMixer(_ host: OpaquePointer, _ mixer: SignedQueueNativeAPI.Mixer,
      sequence: UInt64, epoch: UInt64) throws -> sq_transport_mixer_receipt_v1? {
    var receipt = sq_transport_mixer_receipt_v1()
    let result = mixer.read(host, owner, &receipt)
    if result == transportBusy { return nil }
    try check(result)
    guard receipt.completed_structural_sequence >= sequence else { return nil }
    guard receipt.sequence == sequence, receipt.output_stream_epoch == epoch,
      receipt.reserved == 0, Int64(exactly: receipt.completed_structural_sequence) != nil,
      receipt.result == SQ_TRANSPORT_MIXER_APPLIED || receipt.result == SQ_TRANSPORT_MIXER_REFUSED else {
      throw SignedQueueError("native_receipt")
    }
    return receipt
  }

  private func settleMixerJournal(_ host: OpaquePointer, _ mixer: SignedQueueNativeAPI.Mixer) throws -> Bool {
    guard let pending = pendingMixer else { return true }
    let key = pending.wireKey
    guard let receipt = try readMixer(host, mixer, sequence: key.sequence, epoch: key.epoch) else { return false }
    let frontier = Int64(receipt.completed_structural_sequence)
    let applied = receipt.result == SQ_TRANSPORT_MIXER_APPLIED
    switch pending {
    case .normal(let admission):
      settledMixer = (admission, frontier, applied)
      if admission.crossfader != nil {
        settledCrossfader = applied ? (admission, nil, frontier) : nil
      }
    case .physical(let admission, let visit):
      // Do not overwrite (or consume) the receipt still owed to Flutter.
      settledCrossfader = applied ? (admission, visit, frontier) : nil
    case .phones(let admission):
      // A consumer epoch mismatch can clear both selections. REFUSED cannot
      // prove that either previously applied indication is still current.
      if !applied {
        settledPFL.removeAll()
        settledBlend = nil
        pflClearedThrough = admission.sequence
      }
      let result = PFLSettlement(admission: admission, frontier: frontier, applied: applied)
      switch admission.target {
      case .cue: settledPFL[admission.key.slot] = result
      case .blend: settledBlend = result
      }
    }
    pendingMixer = nil
    return true
  }

  // The sole producer write for both families: a successful native submit
  // records one typed obligation before either family can write again.
  private func submitMixer(_ host: OpaquePointer, _ mixer: SignedQueueNativeAPI.Mixer,
      _ command: inout sq_transport_mixer_command_v1, submit: SignedQueueNativeAPI.Mixer.Submit? = nil,
      admit: () -> Bool = { true }, physical: Bool = false,
      gate: (() -> sq_transport_result) -> sq_transport_result? = { $0() }, _ admission: (UInt64) -> PendingMixer) throws -> Int64? {
      guard try settleMixerJournal(host, mixer) else {
      if !physical { yieldPhysicalToDesktop() }
      return nil
      }
    guard admit() else { throw SignedQueueError("flx4_expired") }
    var sequence: UInt64 = 0
    guard let result = gate({ (submit ?? mixer.submit)(host, owner, &command, &sequence) }) else { throw SignedQueueError("entrance_unavailable") }
    guard result == transportOK else {
      guard sequence == 0 else { throw SignedQueueError("native_receipt") }
      if result == transportBusy { return nil }
      if result == SQ_TRANSPORT_ROUTE_UNAVAILABLE { throw SignedQueueError("route_unavailable", nativeResult: result) }
      if result == SQ_TRANSPORT_STALE_SOURCE { throw SignedQueueError("stale_source", nativeResult: result) }
      if result == SQ_TRANSPORT_STALE_EPOCH { throw SignedQueueError("stale_epoch", nativeResult: result) }
      throw SignedQueueError("native_refused", nativeResult: result)
    }
    guard let wireSequence = Int64(exactly: sequence), wireSequence > 0 else { throw SignedQueueError("native_receipt") }
    pendingMixer = admission(sequence)
    if !physical { desktopMixerPriorityUntil = DispatchTime(uptimeNanoseconds: 0) }
    return wireSequence
  }

  private func yieldPhysicalToDesktop() {
    // A waiting desktop write gets a bounded next turn. A lost caller cannot
    // permanently starve physical movement, and held motion still expires.
    if case .physical = pendingMixer { desktopMixerPriorityUntil = .now() + .milliseconds(100) }
  }

  // The same owner lane handles the route, assignment, submit and observation.
  // Only the initial activation can open output; none of these methods can.
  func pfl(_ request: SignedQueueTransport.PFLRequest, canSubmit: Bool, admit: () -> Bool) throws -> [String: Any] {
    let unavailable = ["status": "unavailable"]
    let pending = ["status": "pending"]
    guard headphoneOutput != nil, let route = api.headphoneRoute, let mixer = api.mixer,
      let v2 = api.twoSlot else { return unavailable }
    guard let host, starting, !closing, failure == nil else { throw SignedQueueError("not_active") }
    var negotiated = sq_transport_route_state_v1()
    try check(route.read(host, owner, &negotiated))
    guard negotiated.layout == SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34, negotiated.reserved == 0,
      negotiated.output_stream_epoch == primaryOutputEpoch,
      let epoch = Int64(exactly: negotiated.output_stream_epoch), epoch > 0 else { return unavailable }

    let slot = request.slot
    if slot == Self.slotA && replacingPrimary { return pending }
    let b = slot == Self.slotB ? standby : nil
    if b?.retiring == true { throw SignedQueueError("retiring") }
    let id = slot == Self.slotA ? Queue.DeckBSource(source: source, generation: generation) : b?.source
    if let captured = request.key {
      guard captured.epoch == negotiated.output_stream_epoch else { throw SignedQueueError("stale_epoch") }
      guard captured.source == id else { throw SignedQueueError("stale_source") }
    }
    guard let id else { return ["status": "unassigned"] }
    guard b?.reachedReady != false, let both = try pollBoth(host, v2) else { return pending }
    let read = slot == Self.slotA ? both.slots.0 : both.slots.1
    let t = read.transport, f = read.file
    guard t.device_result == SQ_DEVICE_OK.rawValue, t.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0,
      t.output_stream_epoch == negotiated.output_stream_epoch else { return unavailable }
    guard f.phase != SQ_TRANSPORT_FILE_FAILED, f.phase != SQ_TRANSPORT_FILE_DRAINING else { return unavailable }
    guard f.assignment_sequence != 0, t.completed_structural_sequence >= f.assignment_sequence else { return pending }
    guard t.owner == owner, t.source_id == id.source, t.generation == id.generation,
      t.accepted_source_id == id.source, t.accepted_generation == id.generation,
      f.source_id == id.source, f.generation == id.generation,
      (slot == Self.slotA ? primaryAssignment : b?.assignment).map({ $0 == f.assignment_sequence }) != false else {
      throw SignedQueueError("native_identity")
    }
    let key = Queue.PFLKey(slot: slot, source: id, epoch: negotiated.output_stream_epoch)
    let journalSettled = try settleMixerJournal(host, mixer)
    let phonesPending: PFLAdmission?
    if case .phones(let pending) = pendingMixer { phonesPending = pending } else { phonesPending = nil }
    let last = settledPFL[slot].flatMap { $0.admission.key == key ? $0 : nil }
    let blend = settledBlend.flatMap { $0.admission.key == key ? $0 : nil }
    var wire: [String: Any] = ["outputEpoch": epoch, "sourceId": Int64(id.source), "generation": Int64(id.generation)]
    switch request {
    case .state:
      wire["status"] = "ready"
      wire["enabled"] = last?.enabled ?? false
      if phonesPending == nil { wire["stateSequence"] = Int64(max(pflClearedThrough, last?.admission.sequence ?? 0)) }
      if slot == Self.slotA, supportsPflBlend, phonesPending == nil {
        wire["pflBlendVersion"] = 1
        wire["masterShare"] = blend?.blend ?? 0.0
        wire["blendSequence"] = Int64(max(pflClearedThrough, blend?.admission.sequence ?? 0))
      }
    case .submit(_, let target):
      guard canSubmit else { return pending }
      guard journalSettled else { yieldPhysicalToDesktop(); return pending }
      var command = sq_transport_mixer_command_v1()
      command.output_stream_epoch = key.epoch
      command.slot = slot
      let submit: SignedQueueNativeAPI.Mixer.Submit
      switch target {
      case .cue(let enabled):
        submit = mixer.submit
        command.operation = UInt32(SQ_TRANSPORT_MIXER_PFL)
        command.value = enabled ? 1 : 0
      case .blend(let value):
        guard let write = route.blendSubmit else { return unavailable }
        submit = write
        command.operation = UInt32(SQ_TRANSPORT_MIXER_PFL_BLEND)
        command.value = value
      }
      let assignment = sq_transport_mixer_assignment_v1(source_id: id.source, generation: id.generation)
      if slot == Self.slotA { command.slots.0 = assignment } else { command.slots.1 = assignment }
      let submitted: Int64?
      do {
        submitted = try submitMixer(host, mixer, &command, submit: submit, admit: admit) {
          .phones(PFLAdmission(key: key, sequence: $0, target: target))
        }
      } catch let error as SignedQueueError where error.nativeResult == UInt32(SQ_TRANSPORT_ROUTE_UNAVAILABLE) {
        return unavailable
      }
      guard let submitted else { return pending }
      wire["status"] = "submitted"
      wire["sequence"] = submitted
    case .observe(_, let sequence, let isBlend):
      if phonesPending?.key == key, phonesPending?.sequence == sequence { return pending }
      guard let result = isBlend ? blend : last, result.admission.sequence == sequence else { return ["status": "superseded"] }
      wire["status"] = result.applied ? "applied" : "refused"
      wire["sequence"] = Int64(sequence)
      wire["structuralSequence"] = result.frontier
      if result.applied {
        if isBlend { wire["masterShare"] = result.blend } else { wire["enabled"] = result.enabled }
      }
    }
    return wire
  }

  // Loop marks are callback evidence, never a projection of a requested frame
  // or of a host-wide frontier. The native journal has one receipt per slot.
  // A bounded admission log on the same serial lane as native submit. A
  // resolve for an unseen ID tombstones it before reporting non-admission.
  private struct LoopRequestKey: Equatable {
    let id, epoch, source, generation, traversal: UInt64
    let operation: UInt32
    let start, end: Double?
    init(_ id: UInt64, _ c: sq_transport_loop_command_v1, _ range: SignedQueueTransport.LoopRange?) {
      self.id = id; epoch = c.output_stream_epoch; source = c.source_id; generation = c.generation
      traversal = c.traversal_revision; operation = c.operation; start = range?.start; end = range?.end
    }
  }
  private enum LoopAdmission { case open, uncertain, retired }
  // A newer refused or never-delivered request cannot erase the last actual admission.
  private var admittedLoop: [UInt32: (key: LoopRequestKey, sequence: Int64)] = [:]
  private var loopRequests: [UInt32: (key: LoopRequestKey, admission: LoopAdmission)] = [:]
  private var lastLoopSubmission: [UInt32: UInt64] = [:]

  func manualLoop(_ request: SignedQueueTransport.LoopRequest, canSubmit: Bool) throws -> [String: Any] {
    // A submit may only stage file pages or replay a receipt. The renderer
    // checks both traversal keys on the consuming block; serviceStems retires
    // that attempt on the observed change, not on an unconsumed request.
    let slot = request.slot
    let pending = ["status": "pending"]
    guard let v2 = api.twoSlot, let loop = api.manualLoop else { return ["status": "unavailable"] }
    if slot == Self.slotA && replacingPrimary { return pending }
    guard let host, starting, !closing, failure == nil else { throw SignedQueueError("not_active") }
    let b = slot == Self.slotB ? standby : nil
    if b?.retiring == true { throw SignedQueueError("retiring") }
    let id = slot == Self.slotA ? Queue.DeckBSource(source: source, generation: generation) : b?.source
    let assignment = slot == Self.slotA ? primaryAssignment : b?.assignment
    switch request {
    case .state:
      return try performanceState(slot, id: id, assignment: assignment, b: b, host: host, v2: v2,
                                  minimumSequence: lastLoopSubmission[slot] ?? 0, loop: loop)
    case .resolve(let command, let operation, let range, let request):
      guard id?.source == command.source_id, id?.generation == command.generation else { throw SignedQueueError("stale_source") }
      guard command.output_stream_epoch == primaryOutputEpoch else { throw SignedQueueError("stale_epoch") }
      let key = LoopRequestKey(request, command, range)
      var wire = loopIdentity(command, operation)
      wire["loopRequest"] = Int64(request)
      if let admitted = admittedLoop[slot], admitted.key.id == request {
        guard admitted.key == key else { throw SignedQueueError("loop_request_mismatch") }
        wire["status"] = "submitted"; wire["sequence"] = admitted.sequence; return wire
      }
      if let prior = loopRequests[slot], prior.key.id >= request {
        guard prior.key.id == request else { wire["status"] = "superseded"; return wire }
        guard prior.key == key else { throw SignedQueueError("loop_request_mismatch") }
        switch prior.admission {
        case .uncertain: return pending
        case .open, .retired: break
        }
      }
      loopRequests[slot] = (key, .retired)
      wire["status"] = "not_submitted"
      return wire
    case .submit(var command, let operation, let range, let request):
      guard id?.source == command.source_id, id?.generation == command.generation else { throw SignedQueueError("stale_source") }
      guard command.output_stream_epoch == primaryOutputEpoch else { throw SignedQueueError("stale_epoch") }
      let key = request.map { LoopRequestKey($0, command, range) }
      if let key {
        if let admitted = admittedLoop[slot], admitted.key.id == key.id {
          guard admitted.key == key else { throw SignedQueueError("loop_request_mismatch") }
          var wire = loopIdentity(command, operation)
          wire["status"] = "replayed"; wire["sequence"] = admitted.sequence; return wire
        }
        if let prior = loopRequests[slot], prior.key.id >= key.id {
          guard prior.key == key else { throw SignedQueueError("loop_request_mismatch") }
          switch prior.admission {
          case .open: break
          case .uncertain, .retired: throw SignedQueueError("loop_request_closed")
          }
        }
        loopRequests[slot] = (key, .open)
      }
      guard canSubmit, assignment != nil, b?.reachedReady != false, b?.ordinary == nil,
        b?.pendingTraversal == nil else { return pending }
      var sequence: UInt64 = 0
      let result: sq_transport_result
      if let range {
        guard let submit = api.loopRangeSubmit else { throw SignedQueueError("beat_loop_unavailable") }
        result = submit(host, owner, &command, range.start, range.end, &sequence)
      } else {
        result = loop.submit(host, owner, &command, &sequence)
      }
      guard result == transportOK else {
        guard sequence == 0 else {
          if let key { loopRequests[slot] = (key, .uncertain) }
          throw SignedQueueError("native_receipt")
        }
        if result == transportBusy { return pending }
        if let key { loopRequests[slot] = (key, .retired) }
        let code: String
        switch Int(result) {
        case SQ_TRANSPORT_STALE_SOURCE: code = "stale_source"
        case SQ_TRANSPORT_STALE_EPOCH: code = "stale_epoch"
        case SQ_TRANSPORT_STALE_TRAVERSAL: code = "stale_traversal"
        case SQ_TRANSPORT_BAD_STATE: code = "loop_conflict"
        case SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE where range != nil: code = "loop_range_unavailable"
        case SQ_TRANSPORT_DEVICE_ERROR: code = "output_failed"
        default: code = "native_refused"
        }
        throw SignedQueueError(code, nativeResult: result)
      }
      guard sequence > command.traversal_revision, let wireSequence = Int64(exactly: sequence) else {
        if let key { loopRequests[slot] = (key, .uncertain) }
        throw SignedQueueError("native_receipt")
      }
      admittedLoop[slot] = key.map { ($0, wireSequence) }
      if let key { loopRequests[slot] = (key, .retired) }
      b?.recordPeerCommand(sequence)
      lastLoopSubmission[slot] = sequence
      if operation == .out || operation == .range { b?.pendingTraversal = .loopJump(command, range, sequence) }
      var wire = loopIdentity(command, operation)
      wire["status"] = "submitted"
      wire["sequence"] = wireSequence
      return wire
    case .observe(let command, let operation, let range, let sequence, let request):
      guard id?.source == command.source_id, id?.generation == command.generation else {
        throw SignedQueueError("stale_source")
      }
      guard command.output_stream_epoch == primaryOutputEpoch else { throw SignedQueueError("stale_epoch") }
      if let request {
        guard let admission = admittedLoop[slot], admission.key.id == request else { return ["status": "superseded"] }
        guard admission.key == LoopRequestKey(request, command, range), admission.sequence == Int64(sequence) else {
          throw SignedQueueError("loop_request_mismatch")
        }
      }
      var receipt = sq_transport_loop_receipt_v1()
      let result = loop.read(host, owner, slot, &receipt)
      if result == transportBusy { return pending }
      try check(result)
      guard receipt.sequence == sequence else {
        // A completed frontier can only prove that an exact receipt is no
        // longer available, never that this captured command applied.
        return ["status": receipt.completed_structural_sequence >= sequence ? "superseded" : "pending"]
      }
      guard receipt.output_stream_epoch == command.output_stream_epoch else { throw SignedQueueError("stale_epoch") }
      guard receipt.source_id == command.source_id, receipt.generation == command.generation else {
        throw SignedQueueError("stale_source")
      }
      guard receipt.command_traversal_revision == command.traversal_revision else {
        throw SignedQueueError("stale_traversal")
      }
      guard exactLoopReceipt(receipt, command, range, sequence),
        let frontier = Int64(exactly: receipt.completed_structural_sequence) else {
        throw SignedQueueError("native_receipt")
      }
      var wire = loopIdentity(command, operation)
      wire["status"] = receipt.result == SQ_TRANSPORT_LOOP_APPLIED ? "applied" : "refused"
      wire["sequence"] = Int64(sequence)
      wire["structuralSequence"] = frontier
      wire["traversalRevision"] = Int64(receipt.traversal_revision)
      wire["loopInFrame"] = receipt.loop_in_frame
      wire["loopOutFrame"] = receipt.loop_out_frame
      return wire
    }
  }

  private func performanceState(_ slot: UInt32, id: Queue.DeckBSource?, assignment: UInt64?,
                                b: Standby?, host: OpaquePointer, v2: SignedQueueNativeAPI.TwoSlot,
                                minimumSequence: UInt64 = 0, cueTarget: Double? = nil, loop: SignedQueueNativeAPI.ManualLoop? = nil) throws -> [String: Any] {
    let pending = ["status": "pending"]
    guard let id else { return ["status": "unassigned"] }
    guard let assignment, b?.reachedReady != false, let both = try pollBoth(host, v2) else { return pending }
    let read = slot == Self.slotA ? both.slots.0 : both.slots.1
    let t = read.transport, f = read.file
    guard t.completed_structural_sequence >= minimumSequence,
      t.completed_structural_sequence >= max(assignment, t.traversal_revision) else { return pending }
    guard t.device_result == SQ_DEVICE_OK.rawValue,
      t.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0 else {
      throw SignedQueueError("output_failed", nativeResult: t.device_result)
    }
    guard t.owner == owner, t.source_id == id.source, t.generation == id.generation,
      t.accepted_source_id == id.source, t.accepted_generation == id.generation,
      f.source_id == id.source, f.generation == id.generation, f.assignment_sequence == assignment,
      let epoch = Int64(exactly: t.output_stream_epoch), epoch > 0,
      let traversal = Int64(exactly: t.traversal_revision), traversal > 0 else {
      throw SignedQueueError("native_identity")
    }
    if f.phase == SQ_TRANSPORT_FILE_FAILED {
      throw SignedQueueError("decode_failed", decoderStatus: f.decoder_status)
    }
    var status = "ready"
    if let target = cueTarget {
      guard f.source_frames > 0, target < Double(f.source_frames) else { return ["status": "target_unavailable"] }
      if target < Double(f.window_first_frame) ||
        min(floor(target) + 1, Double(f.source_frames - 1)) >= Double(f.window_end_frame) {
        guard api.stagedTransportCue != nil else { return ["status": "target_unavailable"] }
        status = "stageable" // eligibility, not decoded coverage or callback READY
      }
    }
    var wire: [String: Any] = ["status": status, "sourceId": Int64(id.source), "generation": Int64(id.generation),
      "outputEpoch": epoch, "traversalRevision": traversal]
    if let loop {
      // IN, re-mark and EXIT need not advance traversal. Only the post-block
      // loop journal versions the marks; never rediscover the pre-submit state.
      guard t.accepted_structural_sequence == t.completed_structural_sequence else { return pending }
      var r = sq_transport_loop_receipt_v1()
      let result = loop.read(host, owner, slot, &r)
      if result == transportBusy { return pending }
      try check(result)
      let current = r.output_stream_epoch == t.output_stream_epoch && r.source_id == id.source &&
        r.generation == id.generation && r.traversal_revision == t.traversal_revision
      guard r.slot == slot, r.sequence <= r.completed_structural_sequence,
        let sequence = Int64(exactly: r.sequence) else { throw SignedQueueError("native_receipt") }
      wire["loopMarkSequence"] = current ? sequence : Int64(0)
      if api.loopRangeSubmit != nil {
        wire["beatLoop"] = true
        // Resolve 4D's operation and mark ticket from the same post-block read.
        wire["fourBeatIdle"] = !(current && sequence != 0 && r.loop_in_frame >= 0)
      }
    }
    return wire
  }

  // The native slot journal is the receipt owner. Observe matches the full
  // admitted command, not the live cursor or a shared completed frontier.
  var supportsHotCueWindow: Bool { api.hotCueWindow != nil }

  private struct PreparedPad {
    let command: sq_transport_hotcue_command_v1
    let ticket: UInt64
    let input: UUID
    let physical: UUID?
  }
  private var preparedPads: [UInt32: PreparedPad] = [:]
  private var lastPadTicket: [UInt32: UInt64] = [:]

  func retirePreparedHotCues() { cancelPreparedPads(unless: nil) }

  private func cancelPreparedPads(unless input: UUID?) {
    for (slot, pad) in preparedPads where pad.input != input {
      cancelPreparedPad(slot)
    }
  }

  private func cancelPreparedPad(_ slot: UInt32) {
    guard let pad = preparedPads.removeValue(forKey: slot), let host, let window = api.hotCueWindow else { return }
    var command = pad.command
    var sequence: UInt64 = 0
    // Exact, non-waiting cancellation. Native keeps a cancelled decode's
    // write bank reserved until its reply is harvested; nothing joins here.
    _ = window(host, owner, &command, pad.ticket, UInt32(SQ_TRANSPORT_HOTCUE_CANCEL), &sequence)
  }

  func hotCue(_ request: SignedQueueTransport.HotCueRequest, canSubmit: Bool, transportCue: Bool = false, input: UUID?, physical: UUID?, contact: UUID? = nil,
              performPress: ((sq_transport_hotcue_command_v1, () -> sq_transport_result) throws -> sq_transport_result)? = nil,
              admitsPhysical: (sq_transport_hotcue_command_v1, Bool) -> Bool) throws -> [String: Any] {
    if case .submit = request { withdrawStems() }
    let slot = request.slot
    let pending = ["status": "pending"]
    guard let v2 = api.twoSlot, let cue = transportCue ? api.transportCue : api.hotCue else { return ["status": "unavailable"] }
    if !transportCue { cancelPreparedPads(unless: input) }
    if case .window(let c, let ticket, .cancel) = request {
      if let pad = preparedPads[slot], pad.ticket == ticket, sameCueCommand(pad.command, c) { cancelPreparedPad(slot) }
      return ["status": "cancelled"]
    }
    if slot == Self.slotA && replacingPrimary { return pending }
    guard let host, starting, !closing, failure == nil else { throw SignedQueueError("not_active") }
    let b = slot == Self.slotB ? standby : nil
    if b?.retiring == true { throw SignedQueueError("retiring") }
    let id = slot == Self.slotA ? Queue.DeckBSource(source: source, generation: generation) : b?.source
    let assignment = slot == Self.slotA ? primaryAssignment : b?.assignment
    switch request {
    case .state(_, let target):
      return try performanceState(slot, id: id, assignment: assignment, b: b, host: host, v2: v2, cueTarget: target)
    case .cancel(let command):
      guard id?.source == command.source_id, id?.generation == command.generation else { throw SignedQueueError("stale_source") }
      try cancelCueWindow(host, command, contact: contact)
      return ["status": "cancelled"]
    case .submit, .window:
      var command: sq_transport_hotcue_command_v1
      let stage: (UInt64, Queue.HotCueWindowAction)?
      var commitStaged = false
      switch request {
      case .submit(let c, let commit): (command, stage, commitStaged) = (c, nil, commit)
      case .window(let c, let ticket, let action): (command, stage) = (c, (ticket, action))
      default: preconditionFailure("not a cue request")
      }
      guard id?.source == command.source_id, id?.generation == command.generation else {
        throw SignedQueueError("stale_source")
      }
      if transportCue, let contact, let prior = cueAdmissions[slot], prior.2 == contact,
        sameCueCommand(prior.0, command) {
        var wire = hotCueIdentity(command)
        wire["status"] = "submitted"; wire["sequence"] = Int64(prior.1)
        return wire // Historical admission only, never a second native call.
      }
      guard canSubmit, assignment != nil, b?.reachedReady != false, b?.ordinary == nil,
        b?.pendingTraversal == nil else { return pending }
      var sequence: UInt64 = 0
      let result: sq_transport_result
      let cueStage = transportCue && command.reserved == SQ_TRANSPORT_CUE_PRESS ? api.stagedTransportCue : nil
      if transportCue {
        if command.reserved == SQ_TRANSPORT_CUE_RELEASE, let prior = cueAdmissions[slot],
          prior.2 != contact { return ["status": "superseded"] }
        guard admitsPhysical(command, false) else { throw SignedQueueError("flx4_expired") }
        var native = command
        if commitStaged {
          guard cueStage != nil else { return ["status": "unavailable"] }
          guard let staged = stagedCuePresses[slot], staged.contact == contact,
            sameCueCommand(staged.command, command) else { throw SignedQueueError("cue_conflict") }
          native.reserved = UInt32(SQ_TRANSPORT_CUE_COMMIT_STAGED)
        }
        if command.reserved == SQ_TRANSPORT_CUE_PRESS {
          guard let performPress else { throw SignedQueueError("flx4_expired") }
          // Another contact cannot adopt an abandoned private decode with the
          // same target and traversal. The worker retains its bank until exit.
          var cancelError: Error?
          result = try performPress(command) {
            if let staged = self.stagedCuePresses[slot], staged.contact != contact,
              staged.command.source_id == command.source_id, staged.command.generation == command.generation {
              do { try self.cancelCueWindow(host, staged.command, contact: staged.contact) }
              catch { cancelError = error; return sq_transport_result(SQ_TRANSPORT_BAD_STATE) }
            }
            return (cueStage ?? cue.submit)(host, owner, &native, &sequence)
          }
          if let cancelError { throw cancelError }
        } else { result = cue.submit(host, owner, &native, &sequence) }
      } else if let (ticket, action) = stage {
        guard let window = api.hotCueWindow else { return ["status": "unavailable"] }
        guard let input else { throw SignedQueueError("flx4_expired") }
        let previous = preparedPads[slot]
        let exact = previous.map {
          $0.ticket == ticket && $0.input == input && $0.physical == physical && sameCueCommand($0.command, command)
        } == true
        guard exact || (action == .prepare && ticket > (lastPadTicket[slot] ?? 0)) else {
          throw SignedQueueError("hotcue_conflict")
        }
        guard admitsPhysical(command, exact) else {
          if exact { cancelPreparedPad(slot) }
          throw SignedQueueError("flx4_expired")
        }
        if !exact {
          cancelPreparedPad(slot)
          lastPadTicket[slot] = ticket
          preparedPads[slot] = PreparedPad(command: command, ticket: ticket, input: input, physical: physical)
        }
        result = window(host, owner, &command, ticket, action.native, &sequence)
        if action == .prepare && result == SQ_TRANSPORT_HOTCUE_PREPARED {
          guard sequence == 0 else { throw SignedQueueError("native_receipt") }
          var wire = hotCueIdentity(command)
          wire["status"] = "prepared"
          wire["preparation"] = Int64(ticket)
          return wire
        }
        if result == transportOK && action == .commit { preparedPads.removeValue(forKey: slot) }
        else if result != transportBusy { cancelPreparedPad(slot) }
        if result == transportOK && action != .commit { throw SignedQueueError("native_receipt") }
      } else {
        guard admitsPhysical(command, false) else { throw SignedQueueError("flx4_expired") }
        cancelPreparedPad(slot)
        result = cue.submit(host, owner, &command, &sequence)
      }
      guard result == transportOK else {
        guard sequence == 0 else { throw SignedQueueError("native_receipt") }
        if result == transportBusy { return pending }
        if cueStage != nil && (result == SQ_TRANSPORT_CUE_STAGING || result == SQ_TRANSPORT_CUE_STAGED) {
          var wire = hotCueIdentity(command)
          stagedCuePresses[slot] = (command, contact, physical == nil ? input : nil)
          wire["status"] = result == SQ_TRANSPORT_CUE_STAGED ? "staged" : "staging"
          return wire
        }
        // Commit was checked against this exact contact and command above.
        // Native refused it definitively; a best-effort Cancel may never arrive.
        if commitStaged && result == SQ_TRANSPORT_BAD_STATE {
          do { try cancelCueWindow(host, command, contact: contact) }
          catch { stagedCuePresses.removeValue(forKey: slot) } // Preserve the definitive Commit refusal below.
        }
        let code: String
        switch Int(result) {
        case SQ_TRANSPORT_STALE_SOURCE: code = "stale_source"
        case SQ_TRANSPORT_STALE_EPOCH: code = "stale_epoch"
        case SQ_TRANSPORT_STALE_TRAVERSAL: code = "stale_traversal"
        case SQ_TRANSPORT_BAD_STATE: code = transportCue ? "cue_conflict" : "hotcue_conflict"
        case SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE: code = "hotcue_target_unavailable"
        case SQ_TRANSPORT_DEVICE_ERROR: code = "output_failed"
        default: code = "native_refused"
        }
        throw SignedQueueError(code, nativeResult: result)
      }
      guard sequence > command.traversal_revision, let wireSequence = Int64(exactly: sequence) else {
        throw SignedQueueError("native_receipt")
      }
      b?.recordPeerCommand(sequence)
      if transportCue {
        stagedCuePresses.removeValue(forKey: slot)
        cueAdmissions[slot] = (command, sequence, contact)
      }
      b?.pendingTraversal = .hotCue(command, sequence)
      var wire = hotCueIdentity(command)
      wire["status"] = "submitted"
      wire["sequence"] = wireSequence
      return wire
    case .observe(let command, let requestedSequence):
      guard id?.source == command.source_id, id?.generation == command.generation else {
        throw SignedQueueError("stale_source")
      }
      guard command.output_stream_epoch == primaryOutputEpoch else { throw SignedQueueError("stale_epoch") }
      let sequence: UInt64
      if transportCue {
        // Lost submit replies are recoverable, never grounds to resend. The
        // serialized lane knows whether this exact edge ever entered the FIFO.
        guard let (admitted, accepted, capture) = cueAdmissions[slot], capture == contact, sameCueCommand(admitted, command) else {
          // A lost staging reply cannot arm a deferred Press. Retire its
          // exact unadmitted worker job before authorizing another contact.
          if requestedSequence != 0, let newer = cueAdmissions[slot], newer.1 > requestedSequence {
            return ["status": "superseded"]
          }
          if requestedSequence == 0 && command.reserved == SQ_TRANSPORT_CUE_PRESS {
            try cancelCueWindow(host, command, contact: contact)
          }
          return ["status": "not_submitted"]
        }
        guard requestedSequence == 0 || requestedSequence == accepted else { return ["status": "not_submitted"] }
        sequence = accepted
      } else {
        sequence = requestedSequence
      }
      var receipt = sq_transport_hotcue_receipt_v1()
      let result = cue.read(host, owner, slot, &receipt)
      if result == transportBusy { return pending }
      try check(result)
      guard receipt.sequence == sequence else {
        return ["status": receipt.completed_structural_sequence >= sequence ? "superseded" : "pending"]
      }
      guard receipt.command.output_stream_epoch == command.output_stream_epoch else { throw SignedQueueError("stale_epoch") }
      guard receipt.command.source_id == command.source_id, receipt.command.generation == command.generation else {
        throw SignedQueueError("stale_source")
      }
      guard receipt.command.traversal_revision == command.traversal_revision else { throw SignedQueueError("stale_traversal") }
      guard exactHotCueReceipt(receipt, command, sequence),
        let frontier = Int64(exactly: receipt.completed_structural_sequence) else {
        throw SignedQueueError("native_receipt")
      }
      var wire = hotCueIdentity(command)
      wire["status"] = receipt.result == SQ_TRANSPORT_HOTCUE_APPLIED ? "applied" : "refused"
      wire["sequence"] = Int64(sequence)
      wire["structuralSequence"] = frontier
      wire["traversalRevision"] = Int64(receipt.traversal_revision)
      if transportCue { wire["audition"] = receipt.reserved == 1 }
      return wire
    }
  }

  private func cancelCueWindow(_ host: OpaquePointer, _ command: sq_transport_hotcue_command_v1, contact: UUID?) throws {
    guard let stage = api.stagedTransportCue, let staged = stagedCuePresses[command.slot],
      staged.contact == contact, sameCueCommand(staged.command, command) else { return }
    var native = command, sequence: UInt64 = 0
    native.reserved = UInt32(SQ_TRANSPORT_CUE_CANCEL_STAGED)
    let result = stage(host, owner, &native, &sequence)
    guard sequence == 0 else { throw SignedQueueError("native_receipt") }
    // A failed or retired file has no admissible staging work.
    if result != SQ_TRANSPORT_BAD_STATE { try check(result) }
    stagedCuePresses.removeValue(forKey: command.slot)
  }

  private func hotCueIdentity(_ c: sq_transport_hotcue_command_v1) -> [String: Any] {
    var wire: [String: Any] = ["outputEpoch": Int64(c.output_stream_epoch), "sourceId": Int64(c.source_id),
      "generation": Int64(c.generation), "commandTraversalRevision": Int64(c.traversal_revision), "targetFrame": c.target_frame]
    if c.reserved != 0 { wire["operation"] = c.reserved == SQ_TRANSPORT_CUE_PRESS ? "press" : "release" }
    return wire
  }

  private func sameCueCommand(_ k: sq_transport_hotcue_command_v1, _ c: sq_transport_hotcue_command_v1) -> Bool {
    k.slot == c.slot && k.reserved == c.reserved && k.output_stream_epoch == c.output_stream_epoch &&
      k.source_id == c.source_id && k.generation == c.generation && k.traversal_revision == c.traversal_revision &&
      k.target_frame == c.target_frame
  }

  private func exactHotCueReceipt(_ r: sq_transport_hotcue_receipt_v1, _ c: sq_transport_hotcue_command_v1,
                                  _ sequence: UInt64) -> Bool {
    let k = r.command, applied = r.result == SQ_TRANSPORT_HOTCUE_APPLIED
    return r.sequence == sequence && r.completed_structural_sequence >= sequence &&
      (r.reserved == 0 || (r.reserved == 1 && applied && c.reserved == SQ_TRANSPORT_CUE_PRESS)) &&
      sameCueCommand(k, c) && (applied || r.result == SQ_TRANSPORT_HOTCUE_REFUSED) &&
      r.traversal_revision == (applied ? sequence : c.traversal_revision)
  }

  private func loopIdentity(_ c: sq_transport_loop_command_v1, _ op: Queue.LoopOperation) -> [String: Any] {
    ["outputEpoch": Int64(c.output_stream_epoch), "sourceId": Int64(c.source_id), "generation": Int64(c.generation),
      "commandTraversalRevision": Int64(c.traversal_revision), "operation": op.rawValue]
  }

  private func exactLoopReceipt(_ r: sq_transport_loop_receipt_v1, _ c: sq_transport_loop_command_v1,
                                _ range: Queue.LoopRange?, _ sequence: UInt64) -> Bool {
    let applied = r.result == SQ_TRANSPORT_LOOP_APPLIED
    let out = c.operation == SQ_TRANSPORT_LOOP_OUT || c.operation == SQ_TRANSPORT_LOOP_RANGE
    if applied, let range, r.loop_in_frame != range.start || r.loop_out_frame != range.end { return false }
    return r.sequence == sequence && r.completed_structural_sequence >= sequence && r.reserved == 0 &&
      r.slot == c.slot && r.operation == c.operation && r.output_stream_epoch == c.output_stream_epoch &&
      r.source_id == c.source_id && r.generation == c.generation &&
      r.command_traversal_revision == c.traversal_revision && (applied || r.result == SQ_TRANSPORT_LOOP_REFUSED) &&
      r.traversal_revision == (applied && out ? sequence : c.traversal_revision) &&
      r.loop_in_frame.isFinite && r.loop_out_frame.isFinite &&
      (r.loop_in_frame == -1 || r.loop_in_frame >= 0) &&
      (r.loop_out_frame == -1 || (r.loop_in_frame >= 0 && r.loop_out_frame > r.loop_in_frame)) &&
      (!applied || (out ? r.loop_out_frame >= 0 : r.loop_out_frame == -1 &&
        (c.operation == SQ_TRANSPORT_LOOP_IN ? r.loop_in_frame >= 0 : r.loop_in_frame == -1)))
  }

  private func reconcileBTraversal(_ b: Standby, _ read: sq_transport_slot_state_v2) {
    guard !b.retiring, let pending = b.pendingTraversal, let host else { return }
    let t = read.transport, sequence = pending.sequence
    guard t.completed_structural_sequence >= sequence else { return }
    let result: sq_transport_result
    let applied: Bool
    let epoch: UInt64, oldTraversal: UInt64
    switch pending {
    case .loopJump(let c, let range, _):
      guard let loop = api.manualLoop else { return }
      var r = sq_transport_loop_receipt_v1()
      result = loop.read(host, owner, Self.slotB, &r)
      applied = exactLoopReceipt(r, c, range, sequence) && r.result == SQ_TRANSPORT_LOOP_APPLIED
      (epoch, oldTraversal) = (c.output_stream_epoch, c.traversal_revision)
    case .hotCue(let c, _):
      guard let cue = c.reserved == 0 ? api.hotCue : api.transportCue else { return }
      var r = sq_transport_hotcue_receipt_v1()
      result = cue.read(host, owner, Self.slotB, &r)
      applied = exactHotCueReceipt(r, c, sequence) && r.result == SQ_TRANSPORT_HOTCUE_APPLIED
      (epoch, oldTraversal) = (c.output_stream_epoch, c.traversal_revision)
    }
    if result == transportBusy { return }
    b.pendingTraversal = nil
    guard result == transportOK, applied, t.traversal_revision == sequence,
      t.owner == owner, t.output_stream_epoch == epoch,
      t.source_id == b.source.source, t.generation == b.source.generation,
      t.accepted_source_id == b.source.source, t.accepted_generation == b.source.generation,
      let status = try? observeB(b, read) else { return }
    // Performance jumps change traversal but not pace. The old right rim
    // may return once on its exact still-native gesture; never rebase a Move
    // or a Top touch that was captured on a predecessor traversal.
    if t.rim_gesture != 0 {
      if b.traversalRimReturn?.gesture == t.rim_gesture, b.traversalRimReturn?.traversal == oldTraversal {
        b.traversalRimReturn?.traversal = sequence
      } else if let old = b.midiAnchor, old.traversal == oldTraversal {
        b.traversalRimReturn = (old, t.rim_gesture, sequence)
      }
    }
    observeDeckBInput(b, status, sampledPlayReceipt: false)
  }

  func deckBInput() -> FLX4DeckBInput? {
    guard let b = standby, let anchor = b.midiAnchor, let extent = b.extent,
      b.midiVisible, !b.retiring, !closing, failure == nil else { return nil }
    return FLX4DeckBInput(anchor: anchor, assignment: .init(owner: owner,
      source: b.source.source, generation: b.source.generation, sourceRateHz: extent.rate,
      baseSpeed: b.base, playback: b.midiPlaying ? .playing : .paused),
      topEnabled: b.firstPlayAcknowledged, lastGesture: b.lastGesture)
  }

  func submitDeckBJog(_ anchor: FLX4DeckBAnchor, command: sq_transport_command_v1, admit: () -> Bool)
    -> (result: sq_transport_result, sequence: UInt64) {
    let op = command.operation
    let terminal = op == SQ_TRANSPORT_TOP_END || op == SQ_TRANSPORT_TOP_CANCEL || op == SQ_TRANSPORT_RIM_RETURN
    let stale = sq_transport_result(SQ_TRANSPORT_STALE_SOURCE)
    let badState = sq_transport_result(SQ_TRANSPORT_BAD_STATE)
    guard let host, let v2 = api.twoSlot, let b = standby, let assignment = b.assignment,
      !closing, failure == nil, (!b.retiring || (terminal && b.unassign == nil)),
      anchor.owner == owner,
      command.source_id == b.source.source, command.generation == b.source.generation else {
      return (stale, 0)
    }
    func owesRimReturn() -> Bool {
      op == SQ_TRANSPORT_RIM_RETURN && b.traversalRimReturn?.anchor == anchor && b.traversalRimReturn?.gesture == command.gesture
    }
    guard b.midiAnchor == anchor || owesRimReturn() else { return (stale, 0) }
    guard terminal || b.midiVisible else { return (stale, 0) }
    let read: sq_transport_slot_state_v2
    do {
      guard let both = try pollBoth(host, v2) else { return (transportBusy, 0) }
      read = both.slots.1
    } catch {
      b.midiVisible = false
      return (sq_transport_result(SQ_TRANSPORT_DEVICE_ERROR), 0)
    }
    reconcileBTraversal(b, read)
    let t = read.transport, f = read.file
    guard t.owner == anchor.owner, t.output_stream_epoch == anchor.outputEpoch,
      t.device_result == SQ_DEVICE_OK.rawValue,
      t.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0,
      t.source_id == anchor.source, t.generation == anchor.generation,
      t.accepted_source_id == anchor.source, t.accepted_generation == anchor.generation,
      f.source_id == anchor.source, f.generation == anchor.generation,
      f.assignment_sequence == assignment else {
      b.midiVisible = false
      return (stale, 0)
    }
    // A Begin owns its admitted successor traversal immediately, but no Move
    // or terminal may overtake the callback's post-block structural receipt.
    guard t.completed_structural_sequence >= max(anchor.traversal, t.traversal_revision) else { return (transportBusy, 0) }
    guard t.traversal_revision == anchor.traversal ||
      (owesRimReturn() && t.rim_gesture == command.gesture && t.traversal_revision == b.traversalRimReturn?.traversal) else {
      // Keep an already published replacement anchor visible for a fresh edge.
      if b.midiAnchor == anchor { b.midiVisible = false }
      return (stale, 0)
    }
    if !terminal {
      if f.phase == SQ_TRANSPORT_FILE_FAILED {
        b.midiVisible = false
        return (badState, 0)
      }
      if op == SQ_TRANSPORT_TOP_BEGIN {
        guard b.firstPlayAcknowledged else { return (badState, 0) }
        guard Sample(transport: t, file: f).ready else { return (transportBusy, 0) }
      }
      if op == SQ_TRANSPORT_RIM_STEP && t.playing == 0 {
        b.midiPlaying = false
        return (transportBusy, 0)
      }
    }
    var argument = command
    var sequence: UInt64 = 0
    guard admit() else { return (transportBusy, 0) }
    withdrawStems()
    let result = v2.control(host, owner, Self.slotB, &argument, &sequence)
    if result == transportOK, sequence != 0 {
      b.recordPeerCommand(sequence, operation: op)
      recordManualMotion(op)
      if op == SQ_TRANSPORT_RIM_RETURN { b.traversalRimReturn = nil }
      if op == SQ_TRANSPORT_TOP_BEGIN { b.midiAnchor?.traversal = sequence }
      b.lastGesture = max(b.lastGesture, command.gesture)
      if op == SQ_TRANSPORT_SET_BASE_SPEED {
        b.previousBase = b.base
        b.tempoSequence = sequence
        b.base = command.value
      }
      return (result, sequence)
    }
    if result == SQ_TRANSPORT_BAD_STATE && op == SQ_TRANSPORT_RIM_STEP && t.rim_gesture == 0 {
      // EOF can win between the exact read and a fresh rim submission.
      return (transportBusy, 0)
    }
    if result != transportBusy && result != SQ_TRANSPORT_JOG_CUE_CONFLICT { b.midiVisible = false }
    return (result == transportOK ? badState : result, 0)
  }

  private func observeDeckBInput(_ b: Standby, _ status: Queue.DeckBReceipt, sampledPlayReceipt: Bool = true) {
    // TOP_BEGIN reserves the next input traversal on admission. A passive
    // desktop read can still see the predecessor until that block completes.
    guard case .cursor(let cursor) = status, cursor.completed >= cursor.traversal,
      cursor.traversal >= (b.midiAnchor?.traversal ?? 0) else { return }
    let t = cursor.native
    let inGesture = cursor.inGesture
    if let ordinary = b.ordinary {
      guard cursor.completed >= ordinary.sequence, !inGesture else { return }
      switch ordinary.action {
      case .play:
        if ordinary.conditional {
          guard sampledPlayReceipt else { return }
          if cursor.appliedPlaySequence == ordinary.sequence { b.firstPlayAcknowledged = true }
        } else {
          guard cursor.playing || Sample(transport: t, file: .init()).eof else { return }
          b.firstPlayAcknowledged = true
        }
      case .pause:
        guard !cursor.playing else { return }
      case .seekPaused(let frame):
        guard !cursor.playing, cursor.traversal == ordinary.sequence, cursor.sourceFrame == frame else { return }
      case .jog: preconditionFailure("not an ordinary command")
      }
      b.ordinary = nil
    }
    if !b.midiVisible {
      // Do not adopt a gesture driven through the explicit typed test seam
      // or republish a retired lease while its terminal is still in flight.
      guard !inGesture, cursor.ready else { return }
    }
    if t.top_gesture == 0 { b.midiPlaying = cursor.playing }
    b.midiAnchor = FLX4DeckBAnchor(owner: owner, source: b.source.source,
      generation: b.source.generation, outputEpoch: cursor.outputEpoch, traversal: cursor.traversal)
    b.midiVisible = true
  }

  var supportsPrimaryReplacement: Bool { api.replacement != nil }
  var supportsVacantContinue: Bool { api.vacantClose != nil }

  private func ownsPeer(_ source: Queue.DeckBSource) -> Bool {
    guard let b = standby else { return false }
    return b.source == source && !b.retiring && b.reachedReady
  }

  func primaryVacancy(_ key: SignedQueueTransport.PrimaryKey) throws -> SignedQueueTransport.PrimaryVacancy? {
    guard primaryKey == key, let api = self.api.vacantReplacement, let host,
      standby == nil, starting, !closing, failure == nil else { return nil }
    var proof = sq_transport_vacant_peer_v1()
    let status = api.read(host, owner, key.epoch, &proof)
    if status == transportBusy || status == SQ_TRANSPORT_BAD_STATE { return nil }
    try check(status)
    guard proof.output_stream_epoch == key.epoch,
      proof.callback_generation <= proof.accepted_generation,
      proof.accepted_generation <= UInt64(Int64.max) else { throw SignedQueueError("native_receipt") }
    return .init(epoch: key.epoch, callback: proof.callback_generation, accepted: proof.accepted_generation)
  }

  private func ownsPrimaryPeer(_ admission: Queue.PrimaryPeerAdmission) -> Bool {
    switch admission {
    case .occupied(let source, _): return ownsPeer(source)
    case .vacant: return standby == nil && api.vacantReplacement != nil
    }
  }

  private func stablePeer(_ key: Queue.PrimaryReplacementKey, _ host: OpaquePointer,
                          _ v2: SignedQueueNativeAPI.TwoSlot) throws -> Queue.PrimaryPeerFence? {
    guard case .occupied(let source, _) = key.admission, ownsPeer(source), let b = standby,
      let both = try pollBoth(host, v2) else { return nil }
    reconcileBTraversal(b, both.slots.1)
    let status = try observeB(b, both.slots.1)
    guard case .cursor(let cursor) = status, cursor.outputEpoch == key.incumbent.epoch else { return nil }
    return cursor.primaryPeerFence
  }

  func canClosePair(_ pair: SignedQueueTransport.PrimaryContinuePair) -> Bool {
    primaryKey == pair.primary && ownsPeer(pair.peer) && pair.primaryTraversal != 0 && pair.peerTraversal != 0
  }

  func canCloseVacant(_ key: SignedQueueTransport.PrimaryContinueVacant) -> Bool {
    supportsVacantContinue && standby == nil && starting && !closing && failure == nil && primaryKey == key.primary
  }

  private func readReplacement(_ r: PrimaryReplacement, _ host: OpaquePointer,
                               _ api: SignedQueueNativeAPI.Replacement) throws -> sq_transport_replacement_state_v1? {
    var key = r.key.native, state = sq_transport_replacement_state_v1()
    let result = api.poll(host, owner, &key, &state)
    if result == transportBusy { return nil }
    try check(result)
    guard state.reserved == 0, state.outgoing_drained <= 1,
      state.candidate.source_id == r.key.candidate.source, state.candidate.generation == r.key.candidate.generation,
      state.candidate.assignment_sequence == (r.sequence ?? 0) else { throw SignedQueueError("native_receipt") }
    return state
  }

  private func cancelReplacement(_ r: PrimaryReplacement, _ host: OpaquePointer,
                                 _ api: SignedQueueNativeAPI.Replacement) throws {
    guard r.sequence == nil, !r.retiring else { return }
    var key = r.key.native
    try check(api.cancel(host, owner, &key))
    r.retiring = true
  }

  // Called under the same FLX4 turn that fences old A input. No stage, poll or
  // positive non-admission changes A's current assignment or parks the peer.
  func replacePrimary(_ key: SignedQueueTransport.PrimaryReplacementKey,
                      _ request: SignedQueueTransport.PrimaryReplacementRequest,
                      canCommit: Bool, stillCurrent: () -> Bool)
    throws -> (SignedQueueTransport.PrimaryReplacementReceipt, FLX4TransportControl.PrimaryCutover?) {
    guard let api = self.api.replacement, let v2 = self.api.twoSlot else { throw SignedQueueError("unavailable") }
    guard let host, starting, !closing, failure == nil else { throw SignedQueueError("not_active") }
    guard key.incumbent.epoch == primaryOutputEpoch else { throw SignedQueueError("stale_epoch") }
    if case .stage(let file, let base, let pin, let playedTicket) = request {
      if let old = primaryReplacement, old.key == key {
        guard old.playedTicket == playedTicket else { throw SignedQueueError("stale_source") }
        return (try observeReplacement(old, host, api), nil) // Exact stage replay never reopens a path.
      }
      guard primaryKey == key.incumbent, key.candidate.generation > generation, ownsPrimaryPeer(key.admission), stillCurrent() else {
        throw SignedQueueError("stale_source")
      }
      guard primaryReplacement == nil || primaryReplacement?.drained == true else { throw SignedQueueError("occupied") }
      let path = file.path
      guard file.isFileURL, [nil, "", "localhost"].contains(file.host), path.hasPrefix("/"),
        !path.utf8.contains(0), path.utf8.count <= Int(SQ_TRANSPORT_FILE_MAX_PATH_BYTES),
        key.candidate.source > 0, key.candidate.source <= UInt64(Int64.max),
        key.candidate.generation <= UInt64(Int64.max), (0.25...4).contains(base) else {
        throw SignedQueueError("invalid_arguments")
      }
      let peer: Queue.PrimaryPeerFence?
      switch key.admission {
      case .occupied(_, let fence):
        guard let read = try stablePeer(key, host, v2), fence.map({ $0 == read }) ?? read.playing else {
          return (.pending, nil)
        }
        peer = read
      case .vacant(let captured):
        guard let current = try primaryVacancy(key.incumbent) else { return (.pending, nil) }
        guard current == captured else { throw SignedQueueError("stale_source") }
        peer = nil
      }
      guard stillCurrent() else { return (.pending, nil) }
      let r = PrimaryReplacement(key, peer, base, pin, playedTicket: playedTicket)
      var native = key.native
      let status: sq_transport_result
      // Both native stages consume the FD on every return.
      switch key.admission {
      case .vacant(let vacancy):
        guard let vacantAPI = self.api.vacantReplacement else { throw SignedQueueError("unavailable") }
        var proof = vacancy.native
        let fd = try Self.openLocalFile(path)
        r.waveInput = SignedQueueWaveInput(fd, path: path)
        status = vacantAPI.stage(host, owner, &native, &proof, fd, base)
      case .occupied:
        let fd = try Self.openLocalFile(path)
        r.waveInput = SignedQueueWaveInput(fd, path: path)
        status = api.stage(host, owner, &native, fd, base)
      }
      if status == transportBusy { return (.pending, nil) }
      try check(status)
      primaryReplacement = r
      return (.staged, nil)
    }
    // Exact cancellation can close an uncertain Stage even if it never
    // acquired a native descriptor. Do not certify a differently keyed
    // transaction for the same candidate.
    if case .cancel = request, primaryKey == key.incumbent,
      primaryReplacement?.key.candidate != key.candidate { return (.drained, nil) }
    guard let r = primaryReplacement, r.key == key else { throw SignedQueueError("stale_source") }
    if case .observe = request { return (try observeReplacement(r, host, api), nil) }
    // After admission, even a revoked caller can reconcile this exact result;
    // never dispatch the commit again, cancel the accepted source, or rebase it.
    if let seq = r.sequence { return (.submitted(seq), nil) }
    if case .cancel = request {
      try cancelReplacement(r, host, api)
      return (try observeReplacement(r, host, api), nil)
    }
    guard !r.retiring, primaryKey == key.incumbent, ownsPrimaryPeer(key.admission), stillCurrent() else {
      try cancelReplacement(r, host, api)
      return (try observeReplacement(r, host, api), nil)
    }
    guard canCommit else { return (.pending, nil) }
    let observed = try observeReplacement(r, host, api)
    guard case .primed = observed else { return (observed, nil) }
    if case .occupied = key.admission, try stablePeer(key, host, v2) != r.peerFence { return (.pending, nil) }
    guard stillCurrent() else {
      try cancelReplacement(r, host, api)
      return (try observeReplacement(r, host, api), nil)
    }
    var native = key.native, sequence: UInt64 = 0
    let status: sq_transport_result
    switch key.admission {
    case .vacant(let vacancy):
      guard let vacantAPI = self.api.vacantReplacement else { throw SignedQueueError("unavailable") }
      var proof = vacancy.native
      status = vacantAPI.commit(host, owner, &native, &proof, &sequence)
      if status == SQ_TRANSPORT_STALE_SOURCE {
        try cancelReplacement(r, host, api)
        return (try observeReplacement(r, host, api), nil)
      }
    case .occupied:
      status = api.commit(host, owner, &native, &sequence)
    }
    if sequence == 0 && (status == transportBusy || status == SQ_TRANSPORT_BAD_STATE) {
      // An entered A gesture may still own the incumbent. Do not retire it
      // or sweep the peer just to make a replacement admissible.
      return (.pending, nil)
    }
    try check(status)
    guard sequence != 0 else { throw SignedQueueError("native_receipt") }
    r.sequence = sequence
    played.admit(slot: Self.slotA, source: r.key.candidate.source, generation: r.key.candidate.generation,
      sequence: sequence, ticket: r.playedTicket)
    r.outgoing = primaryPin
    primaryPin = nil
    return (.submitted(sequence), .admitted)
  }

  private func observeReplacement(_ r: PrimaryReplacement, _ host: OpaquePointer,
                                  _ api: SignedQueueNativeAPI.Replacement) throws -> Queue.PrimaryReplacementReceipt {
    if let ready = r.ready { return .ready(ready, outgoingDrained: r.drained) }
    if let sequence = r.sequence { return .committing(sequence) }
    if r.drained { return .drained }
    guard let file = try readReplacement(r, host, api)?.candidate else { return .pending }
    if r.retiring {
      if file.phase == SQ_TRANSPORT_FILE_DRAINED, file.flags & UInt32(SQ_TRANSPORT_FILE_WORKER_JOINED) != 0 {
        r.drained = true
        r.pin = nil
        return .drained
      }
      return .draining
    }
    if file.phase == SQ_TRANSPORT_FILE_FAILED { return .failed(file.decoder_status) }
    if file.phase == SQ_TRANSPORT_FILE_PRIMED {
      let size = Queue.DeckBExtent(rate: file.source_rate_hz, frames: file.source_frames)
      guard (8000...192000).contains(size.rate), size.frames > 0, r.extent == nil || r.extent == size else {
        throw SignedQueueError("native_identity")
      }
      r.extent = size
      return .primed(size)
    }
    return .preparing
  }

  // Timer custody, independent of the initiating reply. An exact admission
  // always settles even if the caller disappears or loses the reply.
  func advancePrimaryReplacement() throws -> FLX4TransportControl.PrimaryCutover? {
    guard let r = primaryReplacement, !r.drained, let host,
      let api = self.api.replacement, let v2 = self.api.twoSlot else { return nil }
    guard let sequence = r.sequence else {
      var invalid = !ownsPrimaryPeer(r.key.admission)
      switch r.key.admission {
      case .occupied: invalid = invalid || standby?.peerRevision != r.peerFence?.revision
      case .vacant(let expected):
        if !invalid, !r.retiring, let current = try primaryVacancy(r.key.incumbent) {
          invalid = current != expected
        }
      }
      if invalid { try cancelReplacement(r, host, api) }
      if r.retiring { _ = try observeReplacement(r, host, api) }
      return nil
    }
    var update: FLX4TransportControl.PrimaryCutover?
    if r.ready == nil {
      guard let both = try pollBoth(host, v2) else { return nil }
      let t = both.slots.0.transport, f = both.slots.0.file
      if let b = standby { reconcileBTraversal(b, both.slots.1) }
      guard t.device_result == SQ_DEVICE_OK.rawValue else {
        throw SignedQueueError("output_failed", nativeResult: t.device_result)
      }
      // A callback can replace the renderer before the old file worker
      // finishes. Keep A/pair ingress fenced until both receipts agree.
      guard t.completed_structural_sequence >= sequence,
        try readReplacement(r, host, api)?.outgoing_drained == 1 else { return nil }
      let sample = Sample(transport: t, file: f)
      guard let size = r.extent, sample.ready, t.owner == owner,
        t.output_stream_epoch == r.key.incumbent.epoch,
        t.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0,
        t.accepted_structural_sequence >= sequence, t.traversal_revision == sequence,
        t.source_id == r.key.candidate.source, t.generation == r.key.candidate.generation,
        t.accepted_source_id == t.source_id, t.accepted_generation == t.generation,
        f.source_id == t.source_id, f.generation == t.generation, f.assignment_sequence == sequence,
        f.source_rate_hz == size.rate, f.source_frames == size.frames,
        t.source_frame == 0, t.playing == 0, t.top_gesture == 0, t.rim_gesture == 0, !sample.eof else {
        throw SignedQueueError("native_receipt")
      }
      source = t.source_id
      generation = t.generation
      extent = (size.rate, size.frames)
      baseRate = r.base
      waveInput = r.waveInput
      previousBase = nil
      tempoSequence = 0
      primaryAssignment = sequence
      primaryPlayAdmitted = false
      playing = false
      primaryPin = r.pin
      r.pin = nil
      r.outgoing = nil
      r.drained = true
      settledPFL.removeValue(forKey: Self.slotA)
      settledBlend = nil
      r.ready = .init(source: r.key.candidate, extent: size, ready: true, assignmentSequence: sequence,
                      native: t, inGesture: false)
      update = assignment.map { .ready($0) }
      return update
    }
    if try readReplacement(r, host, api)?.outgoing_drained == 1 {
      r.drained = true
      r.outgoing = nil
    }
    return nil
  }

  // Runs on the same FLX4 owner lane as every v1 call after A's claim. No B
  // request can create/close output, publish A's jog assignment, or auto-Play.
  func deckB(_ request: SignedQueueTransport.DeckBRequest, fence: () -> Bool, admit: () -> Bool = { true })
    throws -> SignedQueueTransport.DeckBReceipt {
    guard let v2 = api.twoSlot else { throw SignedQueueError("unavailable") }
    guard let host, starting, !closing, failure == nil else { throw SignedQueueError("not_active") }
    let slot = Self.slotB
    if case let .stage(id, localFile, base, lease, playedTicket) = request {
      let path = localFile.path
      // Typed ingress shares the wire's identity range, including the generation
      // retained in the vacancy receipt after this assignment drains.
      let wireIDs = 1...UInt64(Int64.max)
      guard wireIDs.contains(id.source), wireIDs.contains(id.generation), (0.25...4).contains(base),
        localFile.isFileURL, [nil, "", "localhost"].contains(localFile.host),
        path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= Int(SQ_TRANSPORT_FILE_MAX_PATH_BYTES) else {
        throw SignedQueueError("invalid_arguments")
      }
      guard id.generation > (lastBSource?.generation ?? 0) else { throw SignedQueueError("stale_source") }
      guard standby == nil else { throw SignedQueueError("occupied") }
      let candidate = Standby(id, lease, base: base, playedTicket: playedTicket)
      let fd = try Self.openLocalFile(path)
      candidate.waveInput = SignedQueueWaveInput(fd, path: path)
      // This consumes fd even on BUSY/refusal. Only OK takes file-lease custody.
      let status = v2.stage(host, owner, slot, id.source, id.generation, fd, base)
      if status == transportBusy { return .pending }
      try check(status)
      standby = candidate
      lastBSource = id
      return .staged
    }

    let id = request.source
    guard lastBSource == id else { throw SignedQueueError("stale_source") }
    guard let b = standby else {
      switch request {
      case .observe, .detach: return .drained
      default: throw SignedQueueError("stale_source")
      }
    }

    if case .detach = request {
      // Retire admission immediately, even if the shared FIFO is BUSY or
      // output has failed. Retry only the exact detach or close the owner.
      b.midiVisible = false
      b.retiring = true
      guard fence() else { return .pending }
      if let sequence = b.unassign { return .submitted(sequence) }
      var sequence: UInt64 = 0
      let status = v2.detach(host, owner, slot, id.source, id.generation, &sequence)
      if status == transportBusy { return .pending }
      try check(status)
      b.unassign = sequence
      guard (sequence == 0) == (b.assignment == nil) else { throw SignedQueueError("native_receipt") }
      return .submitted(sequence) // Zero is a pre-assignment cancellation.
    }

    if b.retiring {
      guard case .observe = request else { throw SignedQueueError("retiring") }
    }
    if case .control = request {
      b.midiVisible = false
      guard fence() else { return .pending }
    }
    guard let poll = try pollBothWithPlay(host, v2) else { return .pending }
    let both = poll.snapshot
    let read = both.slots.1
    reconcileBTraversal(b, read)
    let status = try observeB(b, read, appliedPlaySequence: poll.applied_play_sequences.1)
    var sequence: UInt64 = 0
    let result: sq_transport_result
    switch request {
    case .observe:
      if case .cursor(let cursor) = status,
        cursor.completed < cursor.traversal || cursor.traversal < (b.midiAnchor?.traversal ?? 0) {
        return .pending
      }
      observeDeckBInput(b, status)
      return status
    case .commit:
      guard b.assignment == nil else { throw SignedQueueError("already_committed") }
      guard case .primed = status else { return .pending }
      result = v2.commit(host, owner, slot, id.source, id.generation, &sequence)
      if result == transportOK, sequence != 0 {
        b.assignment = sequence
        played.admit(slot: slot, source: id.source, generation: id.generation, sequence: sequence,
          ticket: b.playedTicket)
      }
    case .playback(_, let epoch, let traversal, let playing, let onlyAtStart):
      guard let submit = api.playPause else { throw SignedQueueError("unavailable") }
      guard case .cursor(let cursor) = status else { throw SignedQueueError("not_ready") }
      guard cursor.outputEpoch == epoch else { throw SignedQueueError("stale_epoch") }
      // A snapshot may already show a new traversal before its post-block ACK.
      // Return non-admission while the lane is busy, never recapture on retry.
      guard cursor.completed == cursor.native.accepted_structural_sequence else { return .pending }
      guard cursor.traversal == traversal else { throw SignedQueueError("stale_traversal") }
      if onlyAtStart {
        guard supportsStraightPlay else { throw SignedQueueError("unavailable") }
        guard playing, !straightPlayVetoed, isStoppedNaturalEnd(both.slots.0),
          cursor.assignmentSequence == traversal, cursor.sourceFrame == 0,
          !cursor.playing, cursor.primaryPeerFence != nil,
          !hasManualPFL(slot: slot, source: id, epoch: epoch) else { throw SignedQueueError("not_ready") }
      }
      if playing {
        guard cursor.sourceFrame < Double(cursor.extent.frames) else { throw SignedQueueError("at_end") }
        guard cursor.ready else { throw SignedQueueError("not_ready") }
      }
      guard fence() else { return .pending }
      var command = sq_transport_play_pause_command_v1(output_stream_epoch: epoch,
        source_id: id.source, generation: id.generation, traversal_revision: traversal,
        operation: UInt32(playing ? SQ_TRANSPORT_PLAY : SQ_TRANSPORT_PAUSE), slot: slot)
      guard admit() else { throw SignedQueueError("flx4_expired") }
      result = submit(host, owner, &command, &sequence)
      switch Int(result) {
      case SQ_TRANSPORT_OK:
        guard sequence > cursor.completed else { throw SignedQueueError("native_receipt") }
        b.midiVisible = false
        b.recordPeerCommand(sequence)
        b.ordinary = (sequence, playing ? .play : .pause, false)
      case SQ_TRANSPORT_STALE_TRAVERSAL: try check(result, code: "stale_traversal")
      case SQ_TRANSPORT_STALE_EPOCH: try check(result, code: "stale_epoch")
      case SQ_TRANSPORT_STALE_SOURCE: try check(result, code: "stale_source")
      case SQ_TRANSPORT_BAD_STATE where playing:
        // Natural EOF can advance after the poll without changing traversal.
        // A busy read cannot classify the refusal. Keep the original key
        // pending without admitting or resubmitting anything in this turn.
        guard let latest = try pollBoth(host, v2)?.slots.1 else { return .pending }
        if case .cursor(let end) = try observeB(b, latest), end.outputEpoch == epoch,
          end.traversal == traversal, end.sourceFrame == Double(end.extent.frames) {
          throw SignedQueueError("at_end")
        }
      default: break
      }
    case .control(_, let action):
      guard case .cursor(let cursor) = status else { throw SignedQueueError("not_ready") }
      var command = sq_transport_command_v1(source_id: id.source, generation: id.generation,
        gesture: 0, event_order: 0, event_time_ns: 0, value: 0, operation: 0, reserved: 0)
      switch action {
      case .play:
        guard cursor.ready else { throw SignedQueueError("not_ready") }
        guard cursor.sourceFrame < Double(cursor.extent.frames) else { throw SignedQueueError("at_end") }
        command.operation = UInt32(SQ_TRANSPORT_PLAY)
      case .pause:
        command.operation = UInt32(SQ_TRANSPORT_PAUSE)
      case .seekPaused(let frame):
        guard (0...Double(cursor.extent.frames)).contains(frame) else { throw SignedQueueError("invalid_arguments") }
        guard !cursor.playing else { throw SignedQueueError("not_paused") }
        command.operation = UInt32(SQ_TRANSPORT_SEEK_PAUSED)
        command.value = frame
      case .jog(let captured):
        guard captured.source_id == id.source, captured.generation == id.generation else {
          throw SignedQueueError("stale_source")
        }
        guard (UInt32(SQ_TRANSPORT_TOP_BEGIN)...UInt32(SQ_TRANSPORT_SET_BASE_SPEED)).contains(captured.operation) else {
          throw SignedQueueError("invalid_arguments")
        }
        command = captured
      }
      result = v2.control(host, owner, slot, &command, &sequence)
      if result == transportOK, sequence != 0 {
        b.recordPeerCommand(sequence, operation: command.operation)
        switch action {
        case .jog:
          b.lastGesture = max(b.lastGesture, command.gesture)
          if command.operation == SQ_TRANSPORT_SET_BASE_SPEED {
            b.previousBase = b.base
            b.tempoSequence = sequence
            b.base = command.value
          }
        case .play, .pause, .seekPaused:
          b.ordinary = (sequence, action, false)
        }
      }
    case .stage, .detach: preconditionFailure("handled above")
    }
    if result == transportBusy { return .pending }
    try check(result)
    guard sequence != 0 else { throw SignedQueueError("native_receipt") }
    return .submitted(sequence)
  }

  // Either the stem service or the explicit B observer may poll the joined
  // receipt first. Only the latter retires Standby's file-lease bookkeeping.
  private func certifyBDrain(_ b: Standby, _ read: sq_transport_slot_state_v2) -> Bool {
    let f = read.file, t = read.transport
    guard b.retiring, let sequence = b.unassign, t.owner == owner,
      t.output_stream_epoch == primaryOutputEpoch, f.source_id == b.source.source,
      f.generation == b.source.generation, f.phase == SQ_TRANSPORT_FILE_DRAINED,
      f.retire_sequence == sequence, f.assignment_sequence == (b.assignment ?? 0),
      sequence == 0 || (sequence > f.assignment_sequence && t.generation == b.source.generation),
      f.flags & UInt32(SQ_TRANSPORT_FILE_WORKER_JOINED) != 0,
      t.completed_structural_sequence >= sequence, t.source_id == 0, t.accepted_source_id == 0 else { return false }
    stemIngress.didDrainB(read, unassign: sequence)
    return true
  }

  private func observeB(_ b: Standby, _ read: sq_transport_slot_state_v2,
                        appliedPlaySequence: UInt64 = 0) throws -> Queue.DeckBReceipt {
    let f = read.file, t = read.transport, id = b.source
    guard f.source_id == id.source, f.generation == id.generation,
      t.owner == owner, t.output_stream_epoch > 0 else { throw SignedQueueError("native_identity") }
    if b.retiring {
      if certifyBDrain(b, read) {
        standby = nil
        return .drained
      }
      return .draining(b.unassign)
    }
    guard t.device_result == SQ_DEVICE_OK.rawValue,
      t.transport_flags & UInt32(SQ_TRANSPORT_OUTPUT_STARTED) != 0 else {
      throw SignedQueueError("output_failed", nativeResult: t.device_result)
    }
    if f.phase == SQ_TRANSPORT_FILE_FAILED {
      throw SignedQueueError("decode_failed", decoderStatus: f.decoder_status)
    }
    if b.assignment == nil {
      guard f.phase == SQ_TRANSPORT_FILE_PRIMED else { return .preparing }
      guard f.assignment_sequence == 0, t.accepted_source_id == 0, t.source_id == 0,
        f.source_frames > 0, (8_000...192_000).contains(f.source_rate_hz) else {
        throw SignedQueueError("native_identity")
      }
      let extent = Queue.DeckBExtent(rate: f.source_rate_hz, frames: f.source_frames)
      guard b.extent == nil || b.extent == extent else { throw SignedQueueError("native_identity") }
      b.extent = extent
      return .primed(extent)
    }
    guard let sequence = b.assignment, sequence != 0, let extent = b.extent,
      f.assignment_sequence == sequence, t.accepted_structural_sequence >= sequence,
      t.accepted_source_id == id.source, t.accepted_generation == id.generation,
      f.source_rate_hz == extent.rate, f.source_frames == extent.frames else {
      throw SignedQueueError("native_identity")
    }
    guard t.completed_structural_sequence >= sequence else { return .committing(sequence) }
    guard t.source_id == id.source, t.generation == id.generation, t.traversal_revision > 0,
      (0...Double(extent.frames)).contains(t.source_frame) else { throw SignedQueueError("native_identity") }
    let ready = Sample(transport: t, file: f).ready
    if !b.reachedReady {
      guard ready else { return .committing(sequence) }
      guard t.traversal_revision == sequence, t.source_frame == 0, t.playing == 0,
        t.top_gesture == 0, t.rim_gesture == 0 else { throw SignedQueueError("native_receipt") }
      b.reachedReady = true
    }
    // The gesture can disappear from the snapshot before its terminal block
    // returns. A refill ACK is not the End, Cancel or Rim Return receipt.
    let inGesture = t.top_gesture != 0 || t.rim_gesture != 0 || t.completed_structural_sequence < b.jogTerminalSequence
    let stable = !t.cueHeld && ready && !Sample(transport: t, file: f).eof && t.source_frame < Double(extent.frames) &&
      !inGesture && b.ordinary == nil && b.pendingTraversal == nil &&
      t.completed_structural_sequence >= max(t.traversal_revision, b.peerSequence)
    let peer: Queue.PrimaryPeerFence? = stable
      ? .init(revision: b.peerRevision, traversal: t.traversal_revision, playing: t.playing != 0) : nil
    return .cursor(.init(source: id, extent: extent, ready: ready, assignmentSequence: sequence, native: t,
      inGesture: inGesture, primaryPeerFence: peer, appliedPlaySequence: appliedPlaySequence))
  }
}

// Only the registered incumbent native player owner can grant this seal.
// Consume and release run on Main, serialized with legacy player admission.
protocol SignedQueueLegacyOutput: AnyObject {
  func consumeRetiredOutput(token: String, owner: UInt64) -> Bool
  func releaseRetiredOutput(token: String, owner: UInt64)
}

// Low-rate wire coordinator; no Flutter dependency or audio callback enters
// this queue. It owns the candidate, then only the token and command progress.
// After Main's claim, the pointer and all native reads/mutations are FLX4-only.
final class SignedQueueTransport {
  static let channel = "soundq/signed_queue_transport"
  typealias Reply = (Result<[String: Any], SignedQueueError>) -> Void

  struct DeckBSource: Equatable {
    let source: UInt64
    let generation: UInt64
  }
  struct DeckBExtent: Equatable {
    let rate: UInt32
    let frames: UInt64
  }
  struct DeckBCursor {
    let source: DeckBSource
    let extent: DeckBExtent
    let ready: Bool
    let assignmentSequence: UInt64
    let native: sq_transport_snapshot_v1
    var inGesture: Bool
    var primaryPeerFence: PrimaryPeerFence? = nil
    var appliedPlaySequence: UInt64 = 0
    var sourceFrame: Double { native.source_frame }
    // Renderer motion, not the ordinary Play intent that a top grab restores.
    var playing: Bool { native.ordinaryPlaying }
    var traversal: UInt64 { native.traversal_revision }
    var outputEpoch: UInt64 { native.output_stream_epoch }
    var completed: UInt64 { native.completed_structural_sequence }
  }
  enum DeckBControl {
    case play, pause, seekPaused(Double)
    // Exact already-captured B command (tempo/top/rim), not MIDI routing.
    case jog(sq_transport_command_v1)
  }
  enum DeckBRequest {
    // The supplied lease pins an authorized immutable local file and may not
    // be explicitly revoked by the submitter while Runner holds it. Lease
    // destruction on drain must not reenter either owner lane or wait for Main.
    case stage(DeckBSource, URL, Double, AnyObject, playedTicket: String? = nil)
    case observe(DeckBSource), commit(DeckBSource), control(DeckBSource, DeckBControl), detach(DeckBSource)
    case playback(DeckBSource, epoch: UInt64, traversal: UInt64, playing: Bool, onlyAtStart: Bool)

    fileprivate var source: DeckBSource {
      switch self {
      case .stage(let id, _, _, _, _), .observe(let id), .commit(let id), .control(let id, _),
           .detach(let id), .playback(let id, _, _, _, _): return id
      }
    }
  }
  enum DeckBReceipt {
    // Pending submits no intent; retry the same request with its original owner.
    case pending, staged, preparing, primed(DeckBExtent), committing(UInt64)
    // Submitted is admission only. Cursor evidence is B-specific but its
    // completion frontier is host-wide. Match Seek traversal + frame; Top Move
    // uses native.last_move_sequence instead of the structural frontier.
    case submitted(UInt64), cursor(DeckBCursor), draining(UInt64?), drained
  }

  // Internal Runner seam only; no Flutter method names or occurrence policy.
  struct PrimaryKey: Equatable {
    let epoch: UInt64
    let source: DeckBSource
  }
  struct PrimaryPeerFence: Equatable {
    let revision, traversal: UInt64
    let playing: Bool
  }
  struct PrimaryVacancy: Equatable {
    let epoch, callback, accepted: UInt64
    fileprivate var native: sq_transport_vacant_peer_v1 {
      .init(output_stream_epoch: epoch, callback_generation: callback, accepted_generation: accepted)
    }
  }
  enum PrimaryPeerAdmission: Equatable {
    case occupied(DeckBSource, PrimaryPeerFence?) // nil retains the older playing-only consumer.
    case vacant(PrimaryVacancy)
  }
  struct PrimaryReplacementKey: Equatable {
    let incumbent: PrimaryKey
    let admission: PrimaryPeerAdmission
    let candidate: DeckBSource

    init(incumbent: PrimaryKey, admission: PrimaryPeerAdmission, candidate: DeckBSource) {
      self.incumbent = incumbent
      self.admission = admission
      self.candidate = candidate
    }
    init(incumbent: PrimaryKey, peer: DeckBSource, candidate: DeckBSource, peerFence: PrimaryPeerFence? = nil) {
      self.init(incumbent: incumbent, admission: .occupied(peer, peerFence), candidate: candidate)
    }

    fileprivate var native: sq_transport_replacement_key_v1 {
      .init(output_stream_epoch: incumbent.epoch, incumbent_source_id: incumbent.source.source,
        incumbent_generation: incumbent.source.generation, source_id: candidate.source,
        generation: candidate.generation, slot: UInt32(SQ_TRANSPORT_SLOT_A), reserved: 0)
    }
  }
  enum PrimaryReplacementRequest {
    // Same immutable-file pin rules as B; never explicitly revoke a retained pin.
    case stage(URL, Double, AnyObject, playedTicket: String? = nil), observe, commit, cancel
  }
  enum PrimaryReplacementReceipt {
    case pending, staged, preparing, primed(DeckBExtent), failed(Int32), draining, drained
    case submitted(UInt64), committing(UInt64), ready(DeckBCursor, outgoingDrained: Bool)
  }
  enum PrimaryControl {
    case play, pause, seek(Double, Bool?)
  }
  struct PrimaryContinuePair: Equatable {
    let primary: PrimaryKey
    let primaryTraversal: UInt64
    let peer: DeckBSource
    let peerTraversal: UInt64
    var crossfaderSequence: UInt64? = nil
  }

  fileprivate struct PrimaryContinueVacant: Equatable {
    let primary: PrimaryKey
    let traversal, frontier: UInt64
    let vacancy: PrimaryVacancy

    var native: sq_transport_vacant_a_continue_key_v1 {
      .init(peer: vacancy.native, source_id: primary.source.source, generation: primary.source.generation,
        traversal_revision: traversal, structural_sequence: frontier)
    }
  }
  private enum ContinueCutoff: Equatable {
    case pair(PrimaryContinuePair), vacant(PrimaryContinueVacant)

    var vacantKey: PrimaryContinueVacant? {
      if case .vacant(let key) = self { return key }
      return nil
    }
  }

  fileprivate enum MixerRequest {
    case start(slot: UInt32, epoch: UInt64, a: DeckBSource, b: DeckBSource, traversal: UInt64)
    case state(stripVisit: Int64?), submit(sq_transport_mixer_command_v1, previous: UInt64? = nil), observe(epoch: UInt64, sequence: UInt64)
  }

  fileprivate struct HeadphoneOutput {
    let uid: String
    let rate: UInt32
  }

  fileprivate struct PFLKey: Equatable {
    let slot: UInt32
    let source: DeckBSource
    let epoch: UInt64
  }

  fileprivate enum PFLTarget: Equatable {
    case cue(Bool), blend(Double)
  }

  fileprivate enum PFLRequest {
    case state(UInt32), submit(PFLKey, PFLTarget), observe(PFLKey, UInt64, blend: Bool)

    var slot: UInt32 {
      switch self {
      case .state(let slot): return slot
      case .submit(let key, _), .observe(let key, _, _): return key.slot
      }
    }

    var key: PFLKey? {
      switch self {
      case .state: return nil
      case .submit(let key, _), .observe(let key, _, _): return key
      }
    }
  }

  fileprivate enum LoopOperation: String {
    case `in`, out, exit, range

    var native: UInt32 {
      switch self {
      case .in: return UInt32(SQ_TRANSPORT_LOOP_IN)
      case .out: return UInt32(SQ_TRANSPORT_LOOP_OUT)
      case .exit: return UInt32(SQ_TRANSPORT_LOOP_EXIT)
      case .range: return UInt32(SQ_TRANSPORT_LOOP_RANGE)
      }
    }
  }

  fileprivate typealias LoopRange = (start: Double, end: Double)

  fileprivate enum LoopRequest {
    case state(UInt32)
    case submit(sq_transport_loop_command_v1, LoopOperation, LoopRange?, UInt64?)
    case resolve(sq_transport_loop_command_v1, LoopOperation, LoopRange?, UInt64)
    case observe(sq_transport_loop_command_v1, LoopOperation, LoopRange?, UInt64, UInt64?)

    var slot: UInt32 {
      switch self {
      case .state(let slot): return slot
      case .submit(let c, _, _, _), .resolve(let c, _, _, _), .observe(let c, _, _, _, _): return c.slot
      }
    }
  }

  fileprivate enum HotCueWindowAction: String {
    case prepare = "hotCuePrepare", commit = "hotCueCommit", cancel = "hotCueCancel"
    var native: UInt32 {
      switch self {
      case .prepare: return UInt32(SQ_TRANSPORT_HOTCUE_PREPARE)
      case .commit: return UInt32(SQ_TRANSPORT_HOTCUE_COMMIT)
      case .cancel: return UInt32(SQ_TRANSPORT_HOTCUE_CANCEL)
      }
    }
  }

  fileprivate enum HotCueRequest {
    case state(UInt32, target: Double? = nil)
    case submit(sq_transport_hotcue_command_v1, commitStaged: Bool = false)
    case window(sq_transport_hotcue_command_v1, UInt64, HotCueWindowAction)
    case observe(sq_transport_hotcue_command_v1, UInt64)
    case cancel(sq_transport_hotcue_command_v1)

    var requiresRoutedInput: Bool {
      switch self {
      case .submit: return true
      case .window(_, _, let action): return action != .cancel
      case .state, .observe, .cancel: return false
      }
    }

    var slot: UInt32 {
      switch self {
      case .state(let slot, _): return slot
      case .submit(let c, _), .observe(let c, _), .cancel(let c), .window(let c, _, _): return c.slot
      }
    }
  }

  private struct PrepareKey: Equatable {
    let id: String
    let source, generation: UInt64

    func settled(_ status: String) -> [String: Any] {
      ["prepareRequestId": id, "sourceId": Int64(source), "generation": Int64(generation), "status": status]
    }
  }

  private enum Request {
    case pflOutputs
    case prepare(String, UInt64, UInt64, Double, HeadphoneOutput?, playedTicket: String?, recovery: PrepareKey?)
    case recoverPrepare(PrepareKey)
    case activate(Double), snapshot(deferredSequence: UInt64?), play, pause, seek(Double, Bool?), park
    case close(terminalObservation: Bool, expectedSequence: UInt64? = nil, retry: Bool = false)
    case playedRead(UInt64?), playedAck(UInt64?, through: Int64, final: Bool)
    case deckBAvailability(DeckBSource), deckB(DeckBRequest), unqualifiedDeckBPlayback
    case mixer(MixerRequest), flx4Input(Int64, nativeCrossfader: Bool, pflInput: Bool, browser: Int64?)
    case pfl(PFLRequest)
    case loop(LoopRequest), hotCue(HotCueRequest), transportCue(HotCueRequest)
  }
  private enum Action {
    case activate(Double), play, pause, seek(Double, Bool?)
  }
  private enum Step {
    case barrier, open, attach, submitPause, waitPause(UInt64), submitSeek
    case waitSeek(UInt64), waitSeekData, submitPlay, verifyPlayRefusal(SignedQueueFileDriver.Sample)
    case waitPlay(UInt64), publish
  }
  private final class Operation {
    let action: Action
    let reply: Reply
    let until: DispatchTime
    var ticket: FLX4TransportControl.Ticket
    var step = Step.barrier
    var target: Double?
    var acceptedFrame: Double?
    var resume = false
    var atEnd = false
    var flx4Intent: UUID?
    var flx4Expired = false

    init(_ action: Action, _ ticket: FLX4TransportControl.Ticket, _ until: DispatchTime, _ reply: @escaping Reply) {
      self.action = action
      self.ticket = ticket
      self.until = until
      self.reply = reply
    }
  }
  private enum Teardown {
    case draining(until: DispatchTime)
    case retry(notBefore: DispatchTime, delayMs: Int)
  }
  private final class Lease {
    let token = UUID().uuidString
    let prepareKey: PrepareKey?
    // Strong custody even if a native failure prevents release.
    let driver: SignedQueueFileDriver
    var claim: FLX4TransportControl.Claim?
    var handoff = false
    var activationSpent = false
    var prepared = false
    var active = false
    var parked = false
    var failure: SignedQueueError?
    var lastSnapshot: [String: Any]?
    var preparing: (DispatchTime, Reply)?
    var closing: (DispatchTime, Reply)?
    var teardown: Teardown?
    var operation: Operation?
    var automaticClose = false
    var terminalObservation = false
    var deferredCutoff: (route: UUID, sequence: UInt64)?
    var replacedPrimary = false
    var continueCutoff: ContinueCutoff?

    init(_ driver: SignedQueueFileDriver, prepareKey: PrepareKey?) {
      self.driver = driver
      self.prepareKey = prepareKey
    }
  }

  // A staged contact can find its taps resident again before Submit reaches
  // the lane. Fence both Press entry points, not just explicit staged Commit.
  // Native submit is bounded and never waits for a file read or callback.
  private struct CuePressKey: Hashable {
    let token: String
    let slot: UInt32
    let contact: UUID?
    let epoch, source, generation, traversal: UInt64
    let frame: Double

    init(_ token: String, _ c: sq_transport_hotcue_command_v1, _ contact: UUID?) {
      self.contact = contact
      self.token = token
      (slot, epoch, source, generation, traversal, frame) =
        (c.slot, c.output_stream_epoch, c.source_id, c.generation, c.traversal_revision, c.target_frame)
    }
  }
  private let cueGate = NSLock()
  private var cuePresses: [CuePressKey: (ticket: UUID, desktopInput: UUID?)] = [:]

  private let lane = DispatchQueue(label: "soundq.signed-queue.stage", qos: .userInitiated)
  private let waveLane = DispatchQueue(label: "soundq.signed-queue.waveform", qos: .utility)
  private var wavesInFlight = 0
  private let inventoryLane = DispatchQueue(label: "soundq.signed-queue.endpoint-inventory", qos: .userInitiated)
  private var inventoryInFlight = false
  private let flx4: FLX4TransportControl
  private let legacyOutput: SignedQueueLegacyOutput?
  private let load: () throws -> SignedQueueNativeAPI
  private let discoverHeadphones: () -> [SignedQueueHeadphoneCandidate]?
  private let timeout: DispatchTimeInterval
  private var timer: DispatchSourceTimer?
  private var lease: Lease?
  // Replay only the most recent exact close ACK if its reply was lost.
  private var lastClose: (token: String, cutoff: ContinueCutoff?, wire: [String: Any], prepare: PrepareKey?)?
  // One positive non-admission receipt; missing history is never non-admission.
  private var lastRejectedPrepare: PrepareKey?
  // Journals have their own retention and never confer transport authority.
  private static let playedMailboxLimit = 8
  private var closedPlayed: [String: SignedQueuePlayedJournal] = [:]
  private var lastUnopenedPlayed: (token: String, journal: SignedQueuePlayedJournal)?
  private var stopped = false
  // On window destruction only. Keep the lease and its staging lane alive
  // until native confirms drain, even if the window has dropped its reference.
  private var teardownCustody: SignedQueueTransport?

  init(control: FLX4TransportControl, legacyOutput: SignedQueueLegacyOutput? = nil,
       timeout: DispatchTimeInterval = .seconds(5),
       load: @escaping () throws -> SignedQueueNativeAPI = { try .bundled() },
       discoverHeadphones: @escaping () -> [SignedQueueHeadphoneCandidate]? = SignedQueueHeadphoneCandidate.readCoreAudio) {
    flx4 = control
    self.timeout = timeout
    self.load = load
    self.discoverHeadphones = discoverHeadphones
    self.legacyOutput = legacyOutput
  }

  #if SOUNDQ_SIGNED_QUEUE_NO_HAL_TESTS
  private final class NoHALIncumbent: SignedQueueLegacyOutput {
    func consumeRetiredOutput(token: String, owner: UInt64) -> Bool { true }
    func releaseRetiredOutput(token: String, owner: UInt64) {}
  }

  // Standalone fixtures only: no incumbent output and an explicitly supplied fake image.
  static func forNoHALTests(control: FLX4TransportControl, timeout: DispatchTimeInterval = .seconds(5),
                            load: @escaping () throws -> SignedQueueNativeAPI,
                            discoverHeadphones: @escaping () -> [SignedQueueHeadphoneCandidate]? = { nil }) -> SignedQueueTransport {
    return SignedQueueTransport(control: control, legacyOutput: NoHALIncumbent(), timeout: timeout, load: load,
      discoverHeadphones: discoverHeadphones)
  }

  // Exercise a packet captured before the last owner-lane admission check.
  func submitNoHALJog(_ token: String, _ command: sq_transport_command_v1, admit: () -> Bool) -> sq_transport_result? {
    lane.sync {
      guard let lease, lease.token == token, let claim = lease.claim else { return nil }
      return flx4.withOwnedDriver(claim: claim) { $0.submitJog(owner: lease.driver.owner, command: command, admit: admit) }
    }
  }

  // Hold staging independently of the native submission/route owner.
  func enqueueNoHALStagingWork(_ work: @escaping @Sendable () -> Void) {
    lane.async(execute: work)
  }
  #endif

  // Calls from a non-owner lane only. The host token remains lifetime
  // authority; an A command additionally requires an accepted assignment key.
  func primaryReplacementAvailable(_ token: String) -> Bool {
    lane.sync { primaryAvailableOnLane(token) }
  }

  private func primaryAvailableOnLane(_ token: String) -> Bool {
    guard let lease, lease.token == token, (try? deckBClaim(lease)) != nil else { return false }
    return lease.driver.supportsPrimaryReplacement
  }

  func replacePrimary(_ token: String, key: PrimaryReplacementKey, _ request: PrimaryReplacementRequest,
                      stillCurrent: () -> Bool) throws -> PrimaryReplacementReceipt {
    try lane.sync { try replacePrimaryOnLane(token, key: key, request, stillCurrent: stillCurrent) }
  }

  private func replacePrimaryOnLane(_ token: String, key: PrimaryReplacementKey, _ request: PrimaryReplacementRequest,
                                    stillCurrent: () -> Bool) throws -> PrimaryReplacementReceipt {
    guard let lease, lease.token == token else { throw SignedQueueError("stale_lease") }
    let claim = try deckBClaim(lease)
    guard let receipt = try flx4.withPrimaryCutover(claim: claim, {
      if case .observe = request {} else { lease.driver.withdrawStems() }
      let (result, update) = try lease.driver.replacePrimary(key, request,
        canCommit: lease.operation == nil, stillCurrent: stillCurrent)
      if case .admitted = update {
        lease.replacedPrimary = true
        lease.lastSnapshot = nil
      }
      return (result, update)
    }) else { throw ownedError("stale_lease", lease) }
    return receipt
  }

  func primarySnapshot(_ token: String, key: PrimaryKey) throws -> [String: Any] {
    try lane.sync { try primarySnapshotOnLane(token, key: key) }
  }

  private func primarySnapshotOnLane(_ token: String, key: PrimaryKey) throws -> [String: Any] {
    guard let lease, lease.token == token else { throw SignedQueueError("stale_lease") }
    let claim = try deckBClaim(lease)
    guard flx4.withOwnedDriver(claim: claim, { _ in lease.driver.primaryKey == key }) == true else {
      throw ownedError("stale_source", lease)
    }
    guard let wire = lease.lastSnapshot else { throw ownedError("busy", lease) }
    guard (wire["outputEpoch"] as? Int64) == Int64(exactly: key.epoch),
      (wire["sourceId"] as? Int64) == Int64(exactly: key.source.source),
      (wire["generation"] as? Int64) == Int64(exactly: key.source.generation) else {
      throw ownedError("stale_source", lease)
    }
    return wire
  }

  func primaryCommand(_ token: String, key: PrimaryKey, _ control: PrimaryControl,
                      flx4Intent: UUID? = nil, reply: @escaping Reply) {
    let complete: Reply = { result in DispatchQueue.main.async { reply(result) } }
    lane.async { [self] in
      do {
        guard let lease, lease.token == token else { throw SignedQueueError("stale_lease") }
        let claim = try deckBClaim(lease)
        guard flx4.withOwnedDriver(claim: claim, { _ in lease.driver.primaryKey == key }) == true else {
          throw ownedError("stale_source", lease)
        }
        let action: Action
        switch control {
        case .play: action = .play
        case .pause: action = .pause
        case .seek(let frame, let resume):
          guard frame.isFinite, frame >= 0 else { throw ownedError("invalid_arguments", lease) }
          action = .seek(frame, resume)
        }
        if let flx4Intent, flx4.withOwnedDriver(claim: claim, { _ in
          flx4.admitsBasicInput(flx4Intent, slot: .a, a: Self.flx4Key(key.epoch, key.source))
        }) != true { throw ownedError("flx4_expired", lease) }
        command(action, lease, complete, flx4Intent: flx4Intent)
      } catch { complete(.failure(asError(error))) }
    }
  }

  // Match a queued desktop Press and a raw physical down against the same
  // native publication. Preserve the submit lock order: contact, then packet.
  private func checkCueCutoff(_ lease: Lease, route: UUID, until: DispatchTime = .distantFuture, reserving: Bool,
                              expectedSequence: UInt64? = nil, cutoff: ContinueCutoff? = nil) throws -> FLX4TransportControl.Cutoff {
    if case .vacant(let key) = cutoff, try lease.driver.primaryVacancy(key.primary) != key.vacancy { return .ineligible }
    return try lease.driver.withCueCutoffScope(until: until, expectedSequence: cutoff?.vacantKey?.frontier ?? expectedSequence) { sequence, matches in
      if case .vacant(let key) = cutoff, !matches(.a, Self.flx4Key(key.primary.epoch, key.primary.source), Int64(key.traversal)) { return .ineligible }
      if case .pair(let pair) = cutoff, !(matches(.a, Self.flx4Key(pair.primary.epoch, pair.primary.source), Int64(pair.primaryTraversal)) &&
          matches(.b, Self.flx4Key(pair.primary.epoch, pair.peer), Int64(pair.peerTraversal))) { return .ineligible }
      cueGate.lock(); defer { cueGate.unlock() }
      return flx4.checkCueCutoff(route, until: until, reserving: reserving, sequence: sequence, desktopPending: { input in
        cuePresses.contains { key, capture in
          guard capture.desktopInput == input, key.token == lease.token else { return false }
          return matches(key.slot == SQ_TRANSPORT_SLOT_A ? .a : .b,
            Self.flx4Key(key.epoch, DeckBSource(source: key.source, generation: key.generation)), Int64(key.traversal))
        } || lease.driver.hasStagedDesktopCue(input, matches: matches)
      }, matches: matches)
    }
  }

  func closePrimaryPair(_ token: String, pair: PrimaryContinuePair, reply: @escaping Reply) {
    closePrimary(token, cutoff: .pair(pair), reply: reply)
  }

  private func closePrimary(_ token: String, cutoff: ContinueCutoff, reply: @escaping Reply) {
    let route = flx4.cutoffRoute // Capture before the staging wait, not on a reopened route.
    let complete: Reply = { result in DispatchQueue.main.async { reply(result) } }
    lane.async { [self] in
      do {
        guard !stopped else { throw SignedQueueError("unavailable") }
        if let closed = lastClose, closed.token == token, closed.cutoff == cutoff {
          complete(.success(closed.wire)); return
        }
        guard let lease, lease.token == token else { throw SignedQueueError("stale_lease") }
        let claim = try deckBClaim(lease)
        guard lease.closing == nil, lease.operation == nil else { throw ownedError("busy", lease) }
        guard flx4.withOwnedDriver(claim: claim, { _ in
          switch cutoff {
          case .pair(let pair): return lease.driver.canClosePair(pair)
          case .vacant(let key): return lease.driver.canCloseVacant(key)
          }
        }) == true else { throw ownedError("stale_source", lease) }
        var terminalAllowed = true, failure: Error?
        let parked = park(lease, flushGestures: false, allowPark: {
          do {
            guard case .ready(let pending) = try checkCueCutoff(lease, route: route, reserving: true, cutoff: cutoff) else { return false }
            if case .pair(let pair) = cutoff {
              terminalAllowed = lease.driver.agreesWithPhysicalCrossfader(pair, pending: pending)
            }
            return true
          } catch { failure = error; return false }
        })
        guard parked else {
          if let failure { throw failure }
          complete(.success(["token": token, "drained": false, "status": "deferred"])); return
        }
        lease.continueCutoff = cutoff
        lease.terminalObservation = terminalAllowed
        lease.closing = (.now() + timeout, complete)
        tick()
      } catch { complete(.failure(asError(error))) }
    }
  }

  // Runner-only entry point: call from a non-owner lane, never a MIDI callback.
  // Bind every call to the active A lease token and the originally captured B
  // generation. A's existing timer services both files when B owns a slot.
  func deckB(_ token: String, _ request: DeckBRequest) throws -> DeckBReceipt {
    try lane.sync {
      guard let lease, lease.token == token else { throw SignedQueueError("stale_lease") }
      return try deckBOnLane(lease, request)
    }
  }

  private func deckBClaim(_ lease: Lease) throws -> FLX4TransportControl.Claim {
    guard !stopped, lease.active, !lease.parked, lease.failure == nil, let claim = lease.claim else {
      throw ownedError("not_active", lease)
    }
    return claim
  }

  private static func flx4Key(_ epoch: UInt64, _ source: DeckBSource) -> FLX4MixerStripKey {
    .init(outputEpoch: Int64(epoch), source: Int64(source.source), generation: Int64(source.generation))
  }

  private func deckBOnLane(_ lease: Lease, _ request: DeckBRequest, flx4Intent: UUID? = nil) throws -> DeckBReceipt {
    let claim = try deckBClaim(lease)
    let retiringStrip: Bool
    if case .detach = request { retiringStrip = true } else { retiringStrip = false }
    guard let result = flx4.withDeckBDriver(claim: claim, retiringStrip: retiringStrip, { fence in
      Result {
        func admit() -> Bool {
          guard let flx4Intent else { return true }
          guard case .playback(let source, let epoch, _, _, false) = request else { return false }
          return self.flx4.admitsBasicInput(flx4Intent, slot: .b, b: Self.flx4Key(epoch, source))
        }
        guard admit() else { throw SignedQueueError("flx4_expired") }
        if case .observe = request {} else { lease.driver.withdrawStems() }
        let result = try lease.driver.deckB(request, fence: fence, admit: admit)
        // An idle Return can clear the renderer while the pointer is still
        // down. Observe must not rearm B on a lost Up in that gap.
        if case .cursor(var cursor) = result, flx4.deckBPointerActive {
          cursor.inGesture = true
          cursor.primaryPeerFence = nil
          return DeckBReceipt.cursor(cursor)
        }
        if let flx4Intent, case .submitted = result { self.flx4.finishBasicInput(flx4Intent) }
        return result
      }
    }) else {
      throw ownedError("stale_lease", lease)
    }
    return try result.get()
  }

  private static let primaryMethods: Set<String> = ["primaryAvailability", "primaryVacancy", "primaryStage", "primaryObserve", "primaryAutoPlay",
    "primaryCommit", "primaryCancel", "primarySnapshot", "primaryPlay", "primaryPause", "primaryContinue", "primaryContinueVacant"]

  // Only assignment-keyed commands cross this adapter. Dart retains the real
  // cache pin; the descriptor and transaction marker live on the owner lane.
  private func handlePrimary(_ method: String, _ args: Any?, reply: @escaping Reply) {
    let complete: Reply = { result in DispatchQueue.main.async { reply(result) } }
    func invalid() { complete(.failure(SignedQueueError("invalid_arguments"))) }
    guard let fields = args as? [String: Any], let token = fields["token"] as? String, !token.isEmpty else {
      invalid(); return
    }
    func number(_ key: String) -> NSNumber? {
      guard let n = fields[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
      return n
    }
    func id(_ key: String) -> UInt64? {
      guard let n = number(key), let value = Int64(n.stringValue), value > 0 else { return nil }
      return UInt64(value)
    }
    if method == "primaryAvailability" {
      lane.async { [self] in
        complete(.success(["token": token, "status": primaryAvailableOnLane(token) ? "available" : "unavailable"]))
      }
      return
    }
    guard let epoch = id("outputEpoch"), let source = id("sourceId"), let generation = id("generation") else {
      invalid(); return
    }
    let primary = PrimaryKey(epoch: epoch, source: .init(source: source, generation: generation))
    func perform(_ body: @escaping () throws -> [String: Any]) {
      lane.async { [self] in
        do { complete(.success(try body())) }
        catch {
          var failure = asError(error)
          failure.token = token
          complete(.failure(failure))
        }
      }
    }
    if method == "primaryVacancy" {
      perform { [self] in
        var wire: [String: Any] = ["token": token, "outputEpoch": Int64(epoch),
          "sourceId": Int64(source), "generation": Int64(generation), "status": "unavailable"]
        guard let lease, lease.token == token, let claim = try? deckBClaim(lease), lease.operation == nil,
          let result = flx4.withOwnedDriver(claim: claim, { _ in Result { try lease.driver.primaryVacancy(primary) } }),
          let vacancy = try result.get() else { return wire }
        wire["status"] = "vacant"
        wire["vacancyCallbackGeneration"] = Int64(vacancy.callback)
        wire["vacancyAcceptedGeneration"] = Int64(vacancy.accepted)
        if lease.driver.supportsVacantContinue { wire["vacantContinue"] = true }
        return wire
      }
      return
    }
    if method == "primarySnapshot" {
      perform { [self] in try primarySnapshotOnLane(token, key: primary) }; return
    }
    if method == "primaryAutoPlay" {
      guard let traversal = id("traversalRevision") else { invalid(); return }
      perform { [self] in
        guard let lease, lease.token == token else { throw SignedQueueError("stale_lease") }
        let claim = try deckBClaim(lease)
        var wire: [String: Any] = ["token": token, "outputEpoch": Int64(epoch),
          "sourceId": Int64(source), "generation": Int64(generation),
          "traversalRevision": Int64(traversal), "status": "pending"]
        guard lease.operation == nil else { return wire }
        guard let result = flx4.withOwnedDriver(claim: claim, { _ in
          Result { try lease.driver.submitStraightPrimary(primary, traversal: traversal) }
        }) else { throw SignedQueueError("stale_lease") }
        if let sequence = try result.get() {
          guard let exact = Int64(exactly: sequence) else { throw SignedQueueError("native_receipt") }
          wire["status"] = "submitted"
          wire["sequence"] = exact
        }
        return wire
      }; return
    }
    if method == "primaryPlay" || method == "primaryPause" {
      let intent = (fields["flx4Intent"] as? String).flatMap(UUID.init(uuidString:))
      guard fields["flx4Intent"] == nil || intent != nil else { invalid(); return }
      primaryCommand(token, key: primary, method == "primaryPlay" ? .play : .pause,
        flx4Intent: intent, reply: reply); return
    }
    let vacancyFields = ["vacancyCallbackGeneration", "vacancyAcceptedGeneration"]
    let usesVacancy = vacancyFields.contains { fields[$0] != nil }
    if method == "primaryContinue" {
      guard !usesVacancy, let peerSource = id("peerSourceId"), let peerGeneration = id("peerGeneration"),
        let aTraversal = id("primaryTraversal"), let bTraversal = id("peerTraversal"),
      fields["crossfaderSequence"] == nil || id("crossfaderSequence") != nil else { invalid(); return }
      closePrimaryPair(token, pair: .init(primary: primary, primaryTraversal: aTraversal,
        peer: .init(source: peerSource, generation: peerGeneration), peerTraversal: bTraversal,
        crossfaderSequence: id("crossfaderSequence")), reply: reply)
      return
    }
    if method == "primaryContinueVacant" {
      guard !["peerSourceId", "peerGeneration", "peerTraversal", "peerRevision", "peerPlaying"].contains(where: { fields[$0] != nil }),
        let traversal = id("primaryTraversal"), let frontier = id("structuralSequence"), traversal <= frontier,
        let callback = number(vacancyFields[0]).flatMap({ UInt64($0.stringValue) }),
        let accepted = number(vacancyFields[1]).flatMap({ UInt64($0.stringValue) }),
        callback <= accepted, accepted <= UInt64(Int64.max) else { invalid(); return }
      let vacancy = PrimaryVacancy(epoch: epoch, callback: callback, accepted: accepted)
      closePrimary(token, cutoff: .vacant(.init(primary: primary, traversal: traversal, frontier: frontier,
        vacancy: vacancy)), reply: reply)
      return
    }
    guard let incumbentSource = id("incumbentSourceId"), let incumbentGeneration = id("incumbentGeneration"),
      generation > incumbentGeneration else { invalid(); return }
    let fenceFields = ["peerRevision", "peerTraversal", "peerPlaying"]
    let admission: PrimaryPeerAdmission
    if usesVacancy {
      guard !(fenceFields + ["peerSourceId", "peerGeneration"]).contains(where: { fields[$0] != nil }),
        let callback = number(vacancyFields[0]).flatMap({ UInt64($0.stringValue) }),
        let accepted = number(vacancyFields[1]).flatMap({ UInt64($0.stringValue) }),
        callback <= accepted, accepted <= UInt64(Int64.max) else { invalid(); return }
      admission = .vacant(.init(epoch: epoch, callback: callback, accepted: accepted))
    } else {
      guard let peerSource = id("peerSourceId"), let peerGeneration = id("peerGeneration") else { invalid(); return }
      let fence: PrimaryPeerFence?
      if fenceFields.contains(where: { fields[$0] != nil }) {
        guard let revision = id("peerRevision"), let traversal = id("peerTraversal"),
          let playback = fields["peerPlaying"] as? NSNumber,
          CFGetTypeID(playback) == CFBooleanGetTypeID() else { invalid(); return }
        fence = .init(revision: revision, traversal: traversal, playing: playback.boolValue)
      } else { fence = nil }
      admission = .occupied(.init(source: peerSource, generation: peerGeneration), fence)
    }
    let key = PrimaryReplacementKey(incumbent: .init(epoch: epoch, source: .init(source: incumbentSource,
      generation: incumbentGeneration)), admission: admission, candidate: primary.source)
    let request: PrimaryReplacementRequest
    switch method {
    case "primaryStage":
      guard let authorized = fields["localFileAuthorized"] as? NSNumber,
        CFGetTypeID(authorized) == CFBooleanGetTypeID(), authorized.boolValue,
        let path = fields["path"] as? String, path.hasPrefix("/"), !path.utf8.contains(0),
        path.utf8.count <= Int(SQ_TRANSPORT_FILE_MAX_PATH_BYTES),
        let rate = number("baseRate")?.doubleValue, (0.25...4).contains(rate) else { invalid(); return }
      guard Self.validOptionalPlayedTicket(fields) else { invalid(); return }
      cueGate.lock()
      cuePresses = cuePresses.filter { $0.key.token != token || $0.key.slot != SQ_TRANSPORT_SLOT_A ||
        $0.key.source != incumbentSource || $0.key.generation != incumbentGeneration }
      cueGate.unlock()
      request = .stage(URL(fileURLWithPath: path), rate, NSObject(), playedTicket: fields["playedTicket"] as? String)
    case "primaryObserve": request = .observe
    case "primaryCancel": request = .cancel
    case "primaryCommit": request = .commit
    default: invalid(); return
    }
    perform { [self] in
      let receipt = try replacePrimaryOnLane(token, key: key, request, stillCurrent: { true })
      var wire: [String: Any] = ["token": token, "outputEpoch": Int64(epoch),
        "sourceId": Int64(source), "generation": Int64(generation),
        "incumbentSourceId": Int64(incumbentSource), "incumbentGeneration": Int64(incumbentGeneration)]
      switch admission {
      case .occupied(let peer, let fence):
        wire["peerSourceId"] = Int64(peer.source)
        wire["peerGeneration"] = Int64(peer.generation)
        if let fence {
          wire["peerRevision"] = Int64(fence.revision)
          wire["peerTraversal"] = Int64(fence.traversal)
          wire["peerPlaying"] = fence.playing
        }
      case .vacant(let proof):
        wire["vacancyCallbackGeneration"] = Int64(proof.callback)
        wire["vacancyAcceptedGeneration"] = Int64(proof.accepted)
      }
      func extent(_ size: DeckBExtent) {
        wire["sourceRateHz"] = Int64(size.rate); wire["sourceFrames"] = Int64(clamping: size.frames)
      }
      switch receipt {
      case .pending: wire["status"] = "pending"
      case .staged: wire["status"] = "staged"
      case .preparing: wire["status"] = "preparing"
      case .primed(let size): wire["status"] = "primed"; extent(size)
      case .failed(let reason): wire["status"] = "failed"; wire["decoderStatus"] = Int64(reason)
      case .draining: wire["status"] = "draining"
      case .drained: wire["status"] = "drained"
      case .submitted(let seq): wire["status"] = "submitted"; wire["sequence"] = Int64(clamping: seq)
      case .committing(let seq): wire["status"] = "committing"; wire["sequence"] = Int64(clamping: seq)
      case .ready(let cursor, let outgoingDrained):
        wire["status"] = "ready"; extent(cursor.extent)
        wire["sequence"] = Int64(clamping: cursor.traversal)
        wire["assignmentSequence"] = Int64(clamping: cursor.assignmentSequence)
        wire["traversalRevision"] = Int64(clamping: cursor.traversal)
        wire["structuralSequence"] = Int64(clamping: cursor.completed)
        wire["renderedFrames"] = Int64(clamping: cursor.native.rendered_frames)
        wire["sourceFrame"] = cursor.sourceFrame
        wire["playing"] = cursor.playing
        wire["ready"] = cursor.ready
        wire["eof"] = false // The typed assignment receipt excludes EOF.
        wire["outgoingDrained"] = outgoingDrained
      }
      return wire
    }
  }

  func handle(_ method: String, _ arguments: Any?, reply: @escaping Reply) -> Bool {
    if SignedQueueStemIngress.methods.contains(method) {
      handleStems(method, arguments, reply: reply)
      return true
    }
    if method == "djDeckFrame" || method == "djDeckTempo" || method == "djDeckPeaks" || method == "djDeckJog" {
      handleDesktopDeck(method, arguments, reply: reply)
      return true
    }
    if method == "flx4RouteAuthority" {
      guard let fields = arguments as? [String: Any], fields.count == 1,
        let active = fields["active"] as? NSNumber, CFGetTypeID(active) == CFBooleanGetTypeID() else {
        reply(.failure(SignedQueueError("invalid_arguments")))
        return true
      }
      flx4.setRoutedInput(active.boolValue) {
        DispatchQueue.main.async { reply(.success([:])) }
      }
      return true
    }
    if Self.primaryMethods.contains(method) { handlePrimary(method, arguments, reply: reply); return true }
    let known = ["prepare", "recoverPrepare", "activate", "snapshot", "play", "pause", "seek", "park", "close", "playedRead", "playedAck",
      "deckBAvailability", "deckBStage", "deckBObserve", "deckBCommit", "deckBPlay", "deckBPause", "deckBDetach",
      "mixerState", "mixerSubmit", "mixerEntrance", "mixerStartIncoming", "mixerObserve", "flx4Input", "loopState", "loopSubmit", "loopObserve",
      "hotCueState", "hotCueSubmit", "hotCueObserve", "hotCuePrepare", "hotCueCommit", "hotCueCancel", "pflState", "pflSubmit", "pflObserve", "pflOutputs",
      "pflBlendSubmit", "pflBlendObserve",
      "transportCueState", "transportCueSubmit", "transportCueObserve", "transportCueCommit", "transportCueCancel"]
    guard known.contains(method) else { return false }
    let completion: Reply = { result in DispatchQueue.main.async { reply(result) } }
    guard let fields = arguments as? [String: Any], let request = Self.request(method, fields) else {
      completion(.failure(SignedQueueError("invalid_arguments")))
      return true
    }
    let token = fields["token"] as? String
    let intent = (fields["flx4Intent"] as? String).flatMap(UUID.init(uuidString:))
    if fields["flx4Intent"] != nil {
      guard intent != nil, ["deckBPlay", "deckBPause", "mixerSubmit", "loopSubmit", "pflSubmit", "hotCueSubmit", "hotCuePrepare", "hotCueCommit", "transportCueSubmit", "transportCueCommit"].contains(method),
        fields["straightPlay"] == nil else {
        completion(.failure(SignedQueueError("invalid_arguments"))); return true
      }
      if case .unqualifiedDeckBPlayback = request {
        completion(.failure(SignedQueueError("invalid_arguments"))); return true
      }
    }
    // Desktop presses have no physical offer to fence them. Stamp the
    // input lifetime before staging, never from a reopened route.
    let cueInput: UUID?
    let mixInRoute = method == "mixerEntrance" || method == "mixerStartIncoming" ? flx4.captureDesktopTempoRoute() : nil
    if case .close(true, _, _) = request { cueInput = flx4.cutoffRoute }
    else if case .loop(.submit) = request { cueInput = flx4.hotCueInputEpoch }
    else if case .pfl(.submit) = request { cueInput = flx4.hotCueInputEpoch }
    else if case .hotCue(let cue) = request, cue.requiresRoutedInput { cueInput = flx4.hotCueInputEpoch }
    else if case .transportCue(.submit(let c, _)) = request, c.reserved == SQ_TRANSPORT_CUE_PRESS { cueInput = flx4.hotCueInputEpoch }
    else { cueInput = nil }
    let contact = (fields["contactId"] as? String).flatMap(UUID.init(uuidString:))
    if fields["contactId"] != nil {
      guard case .transportCue = request, contact != nil else {
        completion(.failure(SignedQueueError("invalid_arguments"))); return true
      }
    }
    let cueClaim = token.flatMap { captureCuePress(request, token: $0, contact: contact, desktopInput: intent == nil ? cueInput : nil) }
    lane.async { [self] in
      defer { if let cueClaim { retireCuePress(cueClaim) } }
      receive(request, token: token, flx4Intent: intent, cueInput: cueInput, cueClaim: cueClaim, contact: contact, mixInRoute: mixInRoute, reply: completion)
    }
    return true
  }

  private func handleDesktopDeck(_ method: String, _ args: Any?, reply: @escaping Reply) {
    let done: Reply = { outcome in DispatchQueue.main.async { reply(outcome) } }
    guard let f = args as? [String: Any], let token = f["token"] as? String,
      let side = f["slot"] as? String, side == "A" || side == "B" else {
      done(.failure(SignedQueueError("invalid_arguments"))); return
    }
    func numeric(_ name: String) -> NSNumber? {
      guard let n = f[name] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
      return n
    }
    func id(_ name: String) -> UInt64? {
      guard let n = numeric(name), let i = Int64(n.stringValue), i > 0 else { return nil }
      return UInt64(i)
    }
    let speed = numeric("speed")?.doubleValue
    let expectedTempoSequence = numeric("expectedTempoSequence").flatMap { n -> UInt64? in
      guard !CFNumberIsFloatType(n), let value = Int64(n.stringValue), value >= 0 else { return nil }
      return UInt64(value)
    }
    guard let epoch = id("outputEpoch"), let source = id("sourceId"),
      let generation = id("generation"), let assignment = id("assignmentSequence"),
      (method == "djDeckJog" ? f.count == 12 : method != "djDeckTempo" ? f.count == 6 :
        f.count == (expectedTempoSequence == nil ? 7 : 8) &&
        speed.map({ (SQ_TRANSPORT_MIN_BASE_SPEED...SQ_TRANSPORT_MAX_BASE_SPEED).contains($0) }) == true) else {
      done(.failure(SignedQueueError("invalid_arguments"))); return
    }
    let slot = UInt32(side == "A" ? SQ_TRANSPORT_SLOT_A : SQ_TRANSPORT_SLOT_B)
    let key = PrimaryKey(epoch: epoch, source: .init(source: source, generation: generation))
    if method == "djDeckJog" {
      func flag(_ name: String) -> Bool? {
        guard let n = f[name] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
      }
      guard let contact = id("contact"), let traversal = id("traversalRevision"), traversal >= assignment,
        let name = f["action"] as? String, let action = FLX4TransportControl.PointerAction(rawValue: name),
        let top = flag("top"), let playing = flag("playing"), let value = numeric("value")?.doubleValue,
        value.isFinite, (action == .turn ? top ? abs(value) <= 8 : playing ? abs(value) <= 0.20 :
          (1...45).contains(abs(value)) && value.rounded() == value : value == 0) else {
        done(.failure(SignedQueueError("invalid_arguments"))); return
      }
      let input = flx4.hotCueInputEpoch, stamp = flx4.pointerTime
      lane.async { [self] in
        do {
          guard let lease, lease.token == token else { throw SignedQueueError("stale_lease") }
          let claim = try deckBClaim(lease)
          let anchor = FLX4TraversalKey(owner: lease.driver.owner, source: source, generation: generation,
            outputEpoch: epoch, traversal: traversal)
          let capture = FLX4TransportControl.PointerKey(start: anchor, assignment: assignment,
            contact: contact, top: top, playing: playing)
          guard let result = flx4.withOwnedDriver(claim: claim, { _ in
            Result<[String: Any], Error> {
              func submit(_ sample: sq_transport_snapshot_v1?) -> [String: Any] {
                flx4.desktopJog(capture, right: side == "B", action: action, epoch: input,
                  at: stamp, value: value, sample: sample, beginSequence: { lease.driver.primaryScratchSequence })
              }
              // Only pending leaves the exact reservation retryable. Preflight
              // can refuse or throw without ever entering desktopJog.
              var pending = false
              defer {
                if action == .begin && !pending { flx4.spendJogAttempt(capture, right: side == "B") }
              }
              if action == .begin || (side == "A" && action == .cancel),
                lease.driver.ownsDesktopDeck(key, slot: slot, assignment: assignment) {
                let recorded = flx4.recordJogAttempt(capture, right: side == "B", action: action, epoch: input)
                if !recorded && action == .begin { return ["status": "refused"] }
                if recorded && side == "A" {
                  // Keep the cached cursor, but revoke its release authority
                  // before either snapshot method can serve it again.
                  lease.lastSnapshot?["jogSettled"] = false
                  lease.lastSnapshot?["settledJogContact"] = nil
                }
              }
              if action == .end || action == .cancel { return submit(nil) }
              guard lease.operation == nil else { return ["status": "refused"] }
              let result = try lease.driver.desktopDeck(key, slot: slot, assignment: assignment, speed: nil,
                expectedTempoSequence: nil, canSubmitTempo: { false }, jogInput: { submit($0) })
              pending = result["status"] as? String == "pending"
              return result
            }
          }) else { throw SignedQueueError("stale_lease") }
          done(.success(f.merging(try result.get()) { _, next in next }))
        } catch { done(.failure(asError(error))) }
      }
      return
    }
    let tempoRoute: FLX4TransportControl.DesktopTempoRoute?
    if speed != nil {
      guard let route = flx4.captureDesktopTempoRoute() else {
        done(.failure(SignedQueueError("stale_route"))); return
      }
      tempoRoute = route
    } else { tempoRoute = nil }
    lane.async { [self] in
      do {
        guard let lease, lease.token == token else { throw SignedQueueError("stale_lease") }
        let claim = try deckBClaim(lease)
        var fields = f
        fields.removeValue(forKey: "speed")
        if method == "djDeckPeaks" {
          readDesktopWave(lease, claim: claim, key: key, slot: slot,
            assignment: assignment, fields: fields, done: done)
          return
        }
        guard let result = flx4.withOwnedDriver(claim: claim, { _ in
          Result<[String: Any], Error> {
            func canSubmitTempo() -> Bool {
              tempoRoute.map { flx4.admitsDesktopTempo($0) } ?? true
            }
            guard canSubmitTempo() else { throw SignedQueueError("stale_route") }
            guard speed == nil || lease.operation == nil else { return ["status": "pending"] }
            let wire = try lease.driver.desktopDeck(key, slot: slot, assignment: assignment,
              speed: speed, expectedTempoSequence: expectedTempoSequence, canSubmitTempo: canSubmitTempo)
            if side == "A", wire["status"] as? String == "submitted", let update = lease.driver.assignment {
              flx4.adoptDesktopTempo(update)
            }
            return wire
          }
        }) else { throw SignedQueueError("stale_lease") }
        fields.merge(try result.get()) { _, value in value }
        done(.success(fields))
      } catch { done(.failure(asError(error))) }
    }
  }

  static let waveformBandsField = "lowMidHighF32V1"

  private func readDesktopWave(_ lease: Lease, claim: FLX4TransportControl.Claim,
                               key: PrimaryKey, slot: UInt32, assignment: UInt64,
                               fields: [String: Any], done: @escaping Reply) {
    guard let job = flx4.withOwnedDriver(claim: claim, { _ in
      lease.driver.desktopWaveInput(key, slot: slot, assignment: assignment)
    }) ?? nil else { done(.success(fields.merging(["status": "unavailable"]) { _, new in new })); return }
    guard wavesInFlight < 2 else {
      done(.success(fields.merging(["status": "pending"]) { _, new in new })); return
    }
    wavesInFlight += 1
    waveLane.async { [self] in
      let (input, api, rate, frames) = job
      let peaks = input.measure(api, rate: rate, frames: frames)
      lane.async { [self] in
        wavesInFlight -= 1
        var wire = fields
        guard self.lease === lease, (try? deckBClaim(lease)) == claim,
          flx4.withOwnedDriver(claim: claim, { _ in
            lease.driver.desktopWaveInput(key, slot: slot, assignment: assignment)?.0 === input
          }) == true, let peaks else {
          wire["status"] = "unavailable"
          done(.success(wire)); return
        }
        wire["status"] = "measured"
        wire["sourceRateHz"] = Int64(rate)
        wire["sourceFrames"] = Int64(clamping: frames)
        wire["minMax"] = peaks.minMax
        if let bands = peaks.bands { wire[Self.waveformBandsField] = bands }
        done(.success(wire))
      }
    }
  }

  private func handleStems(_ method: String, _ arguments: Any?, reply: @escaping Reply) {
    let complete: Reply = { result in DispatchQueue.main.async { reply(result) } }
    guard let fields = arguments as? [String: Any], let token = fields["token"] as? String else {
      complete(.failure(SignedQueueError("unavailable")))
      return
    }
    lane.async { [self] in
      do {
        guard !stopped, let lease, lease.token == token else { throw SignedQueueError("stale_lease") }
        let claim = try deckBClaim(lease)
        guard lease.operation == nil || method == "stemDisable" else { throw ownedError("busy", lease) }
        guard let result = flx4.withOwnedDriver(claim: claim, { _ in
          Result { try lease.driver.stemRequest(method, fields) }
        }) else { throw ownedError("stale_lease", lease) }
        var wire = try result.get()
        wire["token"] = lease.token
        complete(.success(wire))
      } catch { complete(.failure(asError(error))) }
    }
  }

  private static func validOptionalPlayedTicket(_ fields: [String: Any]) -> Bool {
    guard let value = fields["playedTicket"] else { return true }
    guard let ticket = value as? String, ticket.utf8.count == 36 else { return false }
    return UUID(uuidString: ticket) != nil
  }

  private func captureCuePress(_ request: Request, token: String, contact: UUID?, desktopInput: UUID?) -> (CuePressKey, UUID)? {
    cueGate.lock(); defer { cueGate.unlock() }
    switch request {
    case .transportCue(.submit(let c, _)) where c.reserved == SQ_TRANSPORT_CUE_PRESS:
      let key = CuePressKey(token, c, contact), ticket = UUID()
      cuePresses[key] = (ticket, desktopInput)
      return (key, ticket)
    case .transportCue(.cancel(let c)):
      cuePresses.removeValue(forKey: CuePressKey(token, c, contact))
    case .park, .close(false, _, _):
      cuePresses = cuePresses.filter { $0.key.token != token }
    case .deckB(.detach(let id)):
      cuePresses = cuePresses.filter {
        let key = $0.key
        return key.token != token || key.slot != SQ_TRANSPORT_SLOT_B ||
          key.source != id.source || key.generation != id.generation
      }
    default: break
    }
    return nil
  }

  private func retireCuePress(_ claim: (CuePressKey, UUID)) {
    cueGate.lock(); defer { cueGate.unlock() }
    if cuePresses[claim.0]?.ticket == claim.1 { cuePresses.removeValue(forKey: claim.0) }
  }

  private static func request(_ method: String, _ f: [String: Any]) -> Request? {
    func number(_ key: String) -> NSNumber? {
      guard let n = f[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
      return n
    }
    func flag(_ key: String) -> Bool? {
      guard let n = f[key] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
      return n.boolValue
    }
    func id(_ key: String) -> UInt64? {
      guard let n = number(key), let value = Int64(n.stringValue), value > 0 else { return nil }
      return UInt64(value)
    }
    func prepareKey(_ source: UInt64, _ generation: UInt64) -> PrepareKey? {
      guard let request = f["prepareRequestId"] as? String, request.utf8.count == 36,
        UUID(uuidString: request) != nil else { return nil }
      return PrepareKey(id: request, source: source, generation: generation)
    }
    if method == "pflOutputs" { return f.isEmpty ? .pflOutputs : nil }
    if method == "recoverPrepare" {
      guard f.count == 3, let source = id("sourceId"), let generation = id("generation"),
        let key = prepareKey(source, generation) else { return nil }
      return .recoverPrepare(key)
    }
    if method == "prepare" {
      guard flag("localFileAuthorized") == true, let path = f["path"] as? String,
        path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= Int(SQ_TRANSPORT_FILE_MAX_PATH_BYTES),
        let source = id("sourceId"), let generation = id("generation"),
        let base = number("baseRate")?.doubleValue, (0.25...4).contains(base) else { return nil }
      var output: HeadphoneOutput?
      if let selected = f["headphoneOutput"] {
        guard let device = selected as? [String: Any], let uid = device["uid"] as? String,
          !uid.isEmpty, !uid.utf8.contains(0), uid.utf8.count <= Int(SQ_TRANSPORT_ROUTE_UID_MAX_BYTES),
          let rate = device["nominalRateHz"] as? NSNumber, CFGetTypeID(rate) != CFBooleanGetTypeID(),
          let hz = UInt32(rate.stringValue), (8_000...192_000).contains(hz) else { return nil }
        output = HeadphoneOutput(uid: uid, rate: hz)
      }
      let recovery = prepareKey(source, generation)
      guard validOptionalPlayedTicket(f), f["prepareRequestId"] == nil || recovery != nil else { return nil }
      return .prepare(path, source, generation, base, output, playedTicket: f["playedTicket"] as? String, recovery: recovery)
    }
    guard let token = f["token"] as? String, UUID(uuidString: token) != nil else { return nil }
    if method == "flx4Input" {
      let native = f["nativeCrossfader"] != nil
      let pfl = f["pflInput"] != nil
      let browser = id("browserRevision").flatMap { Int64(exactly: $0) }
      guard f["browserRevision"] == nil || browser != nil,
        f.count == (native ? 3 : 2) + (browser == nil ? 0 : 1) + (pfl ? 1 : 0), !pfl || flag("pflInput") == true, !native || flag("nativeCrossfader") == true,
        let visit = id("visit") else { return nil }
      return .flx4Input(Int64(visit), nativeCrossfader: native, pflInput: pfl, browser: browser)
    }
    if method == "playedRead" || method == "playedAck" {
      let epoch = id("outputEpoch")
      guard f["outputEpoch"] == nil || epoch != nil else { return nil }
      if method == "playedRead" { return .playedRead(epoch) }
      guard let value = number("through"), let through = Int64(value.stringValue), through >= 0,
        let final = flag("final") else { return nil }
      return .playedAck(epoch, through: through, final: final)
    }
    if method.hasPrefix("pfl") {
      let slot: UInt32
      switch f["slot"] as? String {
      case "A": slot = UInt32(SQ_TRANSPORT_SLOT_A)
      case "B": slot = UInt32(SQ_TRANSPORT_SLOT_B)
      default: return nil
      }
      if method == "pflState" { return .pfl(.state(slot)) }
      guard let epoch = id("outputEpoch"), let source = id("sourceId"), let generation = id("generation") else { return nil }
      let key = PFLKey(slot: slot, source: DeckBSource(source: source, generation: generation), epoch: epoch)
      if method == "pflBlendSubmit" || method == "pflBlendObserve" {
        guard slot == SQ_TRANSPORT_SLOT_A, f.count == 6, f["token"] is String else { return nil }
        if method == "pflBlendObserve", let sequence = id("sequence") { return .pfl(.observe(key, sequence, blend: true)) }
        guard method == "pflBlendSubmit", let value = number("masterShare")?.doubleValue,
              value.isFinite, (0...1).contains(value) else { return nil }
        return .pfl(.submit(key, .blend(value)))
      }
      guard f["masterShare"] == nil else { return nil }
      if method == "pflSubmit", let enabled = flag("enabled"), f["sequence"] == nil {
        return .pfl(.submit(key, .cue(enabled)))
      }
      if method == "pflObserve", let sequence = id("sequence"), f["enabled"] == nil { return .pfl(.observe(key, sequence, blend: false)) }
      return nil
    }
    let transportCue = method.hasPrefix("transportCue")
    if method.hasPrefix("loop") || method.hasPrefix("hotCue") || transportCue {
      let slot: UInt32
      switch f["slot"] as? String {
      case "A": slot = UInt32(SQ_TRANSPORT_SLOT_A)
      case "B": slot = UInt32(SQ_TRANSPORT_SLOT_B)
      default: return nil
      }
      if method == "loopState" { return .loop(.state(slot)) }
      if method == "hotCueState" { return .hotCue(.state(slot)) }
      if method == "transportCueState" {
        guard let target = number("targetFrame")?.doubleValue, target.isFinite, target >= 0 else { return nil }
        return .transportCue(.state(slot, target: target))
      }
      if method.hasPrefix("hotCue") || transportCue {
        let operation: UInt32
        switch (transportCue, f["operation"] as? String) {
        case (true, "press"): operation = UInt32(SQ_TRANSPORT_CUE_PRESS)
        case (true, "release"): operation = UInt32(SQ_TRANSPORT_CUE_RELEASE)
        case (false, nil) where f["operation"] == nil: operation = 0
        default: return nil
        }
        guard let epoch = id("outputEpoch"), let source = id("sourceId"), let generation = id("generation"),
          let traversal = id("traversalRevision"), let target = number("targetFrame")?.doubleValue,
          target.isFinite, target >= 0, f["sourceFrame"] == nil, f["value"] == nil else { return nil }
        let command = sq_transport_hotcue_command_v1(output_stream_epoch: epoch, source_id: source, generation: generation,
          traversal_revision: traversal, target_frame: target, slot: slot, reserved: operation)
        guard !transportCue || f["preparation"] == nil else { return nil }
        if method == "transportCueSubmit", f["sequence"] == nil { return .transportCue(.submit(command)) }
        if f["sequence"] == nil && operation == SQ_TRANSPORT_CUE_PRESS {
          if method == "transportCueCommit" { return .transportCue(.submit(command, commitStaged: true)) }
          if method == "transportCueCancel" { return .transportCue(.cancel(command)) }
        }
        if method == "transportCueObserve" {
          if f["sequence"] == nil { return .transportCue(.observe(command, 0)) }
          if let sequence = id("sequence"), sequence > traversal { return .transportCue(.observe(command, sequence)) }
          return nil
        }
        if let action = HotCueWindowAction(rawValue: method), let ticket = id("preparation"), f["sequence"] == nil {
          return .hotCue(.window(command, ticket, action))
        }
        guard f["preparation"] == nil else { return nil }
        if method == "hotCueSubmit", f["sequence"] == nil { return .hotCue(.submit(command)) }
        if method == "hotCueObserve", let sequence = id("sequence"), sequence > traversal {
          return .hotCue(.observe(command, sequence))
        }
        return nil
      }
      guard let epoch = id("outputEpoch"), let source = id("sourceId"), let generation = id("generation"),
        let traversal = id("traversalRevision"), let name = f["operation"] as? String,
        let op = LoopOperation(rawValue: name), f["sourceFrame"] == nil, f["value"] == nil else { return nil }
      let command = sq_transport_loop_command_v1(output_stream_epoch: epoch, source_id: source, generation: generation,
        traversal_revision: traversal, operation: op.native, slot: slot)
      let range: LoopRange?
      if op == .range {
        guard let start = number("loopInFrame")?.doubleValue, let end = number("loopOutFrame")?.doubleValue,
          start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
        range = (start, end)
      } else {
        guard f["loopInFrame"] == nil, f["loopOutFrame"] == nil else { return nil }
        range = nil
      }
      let request = id("loopRequest")
      guard f["loopRequest"] == nil || request != nil else { return nil }
      if method == "loopSubmit", f["sequence"] == nil { return .loop(.submit(command, op, range, request)) }
      if method == "loopObserve", f["sequence"] == nil, let request { return .loop(.resolve(command, op, range, request)) }
      if method == "loopObserve", let sequence = id("sequence"), sequence > traversal {
        return .loop(.observe(command, op, range, sequence, request))
      }
      return nil
    }
    if method.hasPrefix("mixer") {
      if method == "mixerState" {
        if f["stripVisit"] == nil { return .mixer(.state(stripVisit: nil)) }
        guard let visit = id("stripVisit") else { return nil }
        return .mixer(.state(stripVisit: Int64(visit)))
      }
      guard let epoch = id("outputEpoch") else { return nil }
      if method == "mixerObserve" {
        guard let sequence = id("sequence") else { return nil }
        return .mixer(.observe(epoch: epoch, sequence: sequence))
      }
      if method == "mixerStartIncoming" {
        func source(_ name: String) -> DeckBSource? {
          guard let key = f[name] as? [String: Any], key.count == 2 else { return nil }
          func field(_ keyName: String) -> UInt64? {
            guard let n = key[keyName] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let v = Int64(n.stringValue), v > 0 else { return nil }
            return UInt64(v)
          }
          guard let s = field("sourceId"), let g = field("generation") else { return nil }
          return .init(source: s, generation: g)
        }
        guard f.count == 6, let side = f["slot"] as? String, side == "A" || side == "B",
          let a = source("slotA"), let b = source("slotB"), let traversal = id("traversalRevision") else { return nil }
        return .mixer(.start(slot: UInt32(side == "A" ? SQ_TRANSPORT_SLOT_A : SQ_TRANSPORT_SLOT_B), epoch: epoch,
          a: a, b: b, traversal: traversal))
      }
      if method == "mixerEntrance" {
        guard f.count == 7, let previous = id("previousCrossfader"),
          let command = mixerCommand(f, epoch, number("value")?.doubleValue),
          command.operation == SQ_TRANSPORT_MIXER_CROSSFADER else { return nil }
        return .mixer(.submit(command, previous: previous))
      }
      guard method == "mixerSubmit", let command = mixerCommand(f, epoch, number("value")?.doubleValue) else { return nil }
      return .mixer(.submit(command))
    }
    if method.hasPrefix("deckB") {
      guard let source = id("sourceId"), let generation = id("generation") else { return nil }
      let captured = DeckBSource(source: source, generation: generation)
      switch method {
      case "deckBAvailability": return .deckBAvailability(captured)
      case "deckBStage":
        guard flag("localFileAuthorized") == true, let path = f["path"] as? String,
          path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= Int(SQ_TRANSPORT_FILE_MAX_PATH_BYTES),
          let base = number("baseRate")?.doubleValue, (0.25...4).contains(base) else { return nil }
        // Swift owns the native descriptor and this marker. Dart holds the
        // actual cache pin until an exact drain/close ACK crosses the channel.
        guard validOptionalPlayedTicket(f) else { return nil }
        return .deckB(.stage(captured, URL(fileURLWithPath: path, isDirectory: false), base, NSObject(),
          playedTicket: f["playedTicket"] as? String))
      case "deckBObserve": return .deckB(.observe(captured))
      case "deckBCommit": return .deckB(.commit(captured))
      case "deckBPlay", "deckBPause":
        if f["outputEpoch"] == nil && f["traversalRevision"] == nil { return .unqualifiedDeckBPlayback }
        guard (f["slot"] == nil || f["slot"] as? String == "B"),
          let epoch = id("outputEpoch"), let traversal = id("traversalRevision") else { return nil }
        let onlyAtStart: Bool
        if let raw = f["straightPlay"] {
          guard method == "deckBPlay", let flag = raw as? NSNumber,
            CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else { return nil }
          onlyAtStart = true
        } else { onlyAtStart = false }
        return .deckB(.playback(captured, epoch: epoch, traversal: traversal,
          playing: method == "deckBPlay", onlyAtStart: onlyAtStart))
      case "deckBDetach": return .deckB(.detach(captured))
      default: return nil
      }
    }
    let deferred = id("deferredCutoffSequence")
    if f["deferredCutoffSequence"] != nil && (deferred == nil ||
        !(method == "snapshot" || method == "close" && flag("terminalObservation") == true)) { return nil }
    switch method {
    case "snapshot": return .snapshot(deferredSequence: deferred)
    case "play": return .play
    case "pause": return .pause
    case "park": return .park
    case "close":
      guard f["terminalObservation"] == nil || flag("terminalObservation") != nil else { return nil }
      let observed = id("observedCutoffSequence")
      guard f["observedCutoffSequence"] == nil ||
        (observed != nil && deferred == nil && flag("terminalObservation") == true) else { return nil }
      return .close(terminalObservation: flag("terminalObservation") == true,
                    expectedSequence: deferred ?? observed, retry: deferred != nil)
    case "activate", "seek":
      guard let frame = number("sourceFrame")?.doubleValue, frame.isFinite, frame >= 0 else { return nil }
      if method == "activate" { return .activate(frame) }
      let playing = flag("playing")
      guard f["playing"] == nil || playing != nil else { return nil }
      return .seek(frame, playing)
    default: return nil
    }
  }

  // Explicit master mixer surface: no PFL, transport gain, or raw ABI opcodes.
  // The caller sends captured keys; never retarget a delayed intent.
  private static func mixerCommand(_ f: [String: Any], _ epoch: UInt64, _ value: Double?) -> sq_transport_mixer_command_v1? {
    guard let value, value.isFinite, let operation = f["operation"] as? String else { return nil }
    let gain = operation == "gain"
    // Gain addresses one exact strip, not a pair or a transport command.
    if gain && f.count != (f["flx4Intent"] == nil ? 6 : 7) { return nil }
    func key(_ name: String) -> sq_transport_mixer_assignment_v1? {
      guard let fields = f[name] as? [String: Any], !gain || fields.count == 2 else { return nil }
      func field(_ name: String) -> UInt64? {
        guard let n = fields[name] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
          let i = Int64(n.stringValue), i >= 0 else { return nil }
        return UInt64(i)
      }
      guard let source = field("sourceId"), let generation = field("generation"), source == 0 || generation > 0 else {
        return nil
      }
      return .init(source_id: source, generation: generation)
    }
    let eq = operation == "eqLow" || operation == "eqMid" || operation == "eqHigh"
    let min = eq ? -6.0 : operation == "filter" ? -1.0 : 0
    let max = eq ? 6.0 : gain ? 2.0 : 1.0
    guard (min...max).contains(value) else { return nil }
    var command = sq_transport_mixer_command_v1()
    command.output_stream_epoch = epoch
    command.value = value
    if let strip = FLX4TransportControl.StripControl(rawValue: operation) {
      command.operation = strip.opcode
      switch f["slot"] as? String {
      case "A":
        guard let a = key("slotA"), a.source_id != 0, f["slotB"] == nil else { return nil }
        command.slot = UInt32(SQ_TRANSPORT_SLOT_A); command.slots.0 = a
      case "B":
        guard let b = key("slotB"), b.source_id != 0, f["slotA"] == nil else { return nil }
        command.slot = UInt32(SQ_TRANSPORT_SLOT_B); command.slots.1 = b
      default: return nil
      }
    } else if operation == "crossfader" || operation == "crossfaderBypass" {
      guard f["slot"] == nil, let a = key("slotA"), let b = key("slotB"), a.source_id != 0 || b.source_id != 0,
        operation != "crossfaderBypass" || value == 0 else { return nil }
      command.operation = UInt32(operation == "crossfader" ? SQ_TRANSPORT_MIXER_CROSSFADER : SQ_TRANSPORT_MIXER_CROSSFADER_BYPASS)
      command.slot = UInt32(SQ_TRANSPORT_MIXER_PAIR); command.slots = (a, b)
    } else { return nil }
    return command
  }

  private func receive(_ request: Request, token: String?, flx4Intent: UUID?, cueInput: UUID?, cueClaim: (CuePressKey, UUID)?,
                       contact: UUID? = nil, mixInRoute: FLX4TransportControl.DesktopTempoRoute? = nil, reply: @escaping Reply) {
    guard !stopped else { reply(.failure(SignedQueueError("unavailable"))); return }
    if case .pflOutputs = request {
      readHeadphoneInventory(reply)
      return
    }
    if case .recoverPrepare(let key) = request {
      recoverPrepare(key, reply: reply)
      return
    }
    if case let .prepare(path, source, generation, rate, output, ticket, key) = request {
      if let key, lease?.prepareKey == key || lastClose?.prepare == key || lastRejectedPrepare == key {
        // A retry is cleanup-only. Never restage or rewrite this request's proof.
        reply(.failure(SignedQueueError("duplicate_prepare"))); return
      }
      func refuse(_ error: SignedQueueError) {
        var failure = error
        if let key {
          lastRejectedPrepare = key
          failure.prepareSettlement = key.settled("not_admitted")
        }
        reply(.failure(failure))
      }
      guard lease == nil else { refuse(SignedQueueError("occupied")); return }
      do {
        let api = try load()
        if output != nil, api.headphoneRoute == nil { throw SignedQueueError("route_unavailable") }
        if ticket != nil, api.masterReader != nil, closedPlayed.count >= Self.playedMailboxLimit,
          let evict = closedPlayed.first(where: { $0.value.retireable })?.key {
          closedPlayed.removeValue(forKey: evict)
        }
        let d = SignedQueueFileDriver(api: api, source: source, generation: generation, baseRate: rate,
          headphoneOutput: output, playedTicket: ticket, hasPlayedCapacity: closedPlayed.count < Self.playedMailboxLimit)
        let candidate = Lease(d, prepareKey: key)
        lease = candidate
        candidate.preparing = (.now() + timeout, reply)
        startTimer()
        do { try d.stage(path) } catch { rejectPreparation(candidate, asError(error)) }
      } catch { refuse(asError(error)) }
      return
    }
    if case .close = request, let closed = lastClose, closed.token == token {
      // A token-only retry can recover cleanup, not an assignment-scoped
      // selector that was collected by a different caller.
      reply(.success(closed.cutoff == nil ? closed.wire : ["token": closed.token, "drained": true])); return
    }
    switch request {
    case .playedRead(let epoch):
      receivePlayed(token, reply: reply) { try $0.read(token: $1, expectedEpoch: epoch, owner: $2) }; return
    case .playedAck(let epoch, let through, let final):
      receivePlayed(token, reply: reply) { journal, token, _ in
        try journal.acknowledge(token: token, expectedEpoch: epoch, through: through, final: final)
      }; return
    default: break
    }
    guard let lease, lease.token == token else {
      reply(.failure(SignedQueueError("stale_lease"))); return
    }
    switch request {
    case .prepare, .recoverPrepare, .pflOutputs, .playedRead, .playedAck: break
    case .close(let terminalObservation, let expectedSequence, let retry):
      guard lease.closing == nil else { reply(.failure(ownedError("busy", lease))); return }
      // A Continue close fences new input, but neither flushes a gesture into
      // the callback nor detaches B before the incumbent drains.
      if terminalObservation {
        guard let route = cueInput else { reply(.failure(ownedError("invalid_arguments", lease))); return }
        guard !lease.driver.supportsPflInput || expectedSequence != nil else {
          reply(.success(["token": lease.token, "drained": false, "status": "deferred"])); return
        }
        if retry {
          guard let owed = lease.deferredCutoff, owed.route == route, owed.sequence == expectedSequence else {
            reply(.success(["token": lease.token, "drained": false, "status": "deferred"])); return
          }
          lease.deferredCutoff = nil // Consume once. Only another current CUE veto can rearm it.
        }
        closeAtNaturalCutoff(lease, route: route, until: .now() + timeout, expectedSequence: expectedSequence, reply: reply)
      } else {
        park(lease)
        startClose(lease, terminal: false, reply: reply)
      }
    case .park:
      let shouldGate = !lease.parked && lease.claim != nil
      park(lease)
      if shouldGate { lease.automaticClose = true }
      reply(.success(["parked": true]))
    case .snapshot(let deferred):
      if lease.replacedPrimary {
        reply(.failure(ownedError("assignment_required", lease)))
      } else if lease.parked || lease.failure != nil {
        reply(.failure(lease.failure ?? ownedError("parked", lease)))
      } else if var snapshot = lease.lastSnapshot, lease.active {
        if let seq = deferred, let owed = lease.deferredCutoff, owed.sequence == seq, owed.route == flx4.cutoffRoute, let claim = lease.claim {
          // Read-only on the existing poll cadence. Do not consume a CUE,
          // invalidate input stamps, or close until a separate reservation wins.
          do {
            let read = flx4.withOwnedDriver(claim: claim) { _ in
              Result { try self.checkCueCutoff(lease, route: owed.route, reserving: false, expectedSequence: seq) }
            }
            snapshot["deferredCutoffReady"] = try read?.get().readyToPark == true
          } catch { reply(.failure(asError(error))); return }
        }
        reply(.success(snapshot))
      } else {
        reply(.failure(ownedError("not_active", lease)))
      }
    case .activate(let frame):
      guard lease.prepared, lease.claim == nil, !lease.handoff, !lease.parked,
        let extent = lease.driver.extent, frame <= Double(extent.frames) else {
        reply(.failure(ownedError("not_prepared", lease))); return
      }
      guard let legacyOutput, !lease.activationSpent else {
        reply(.failure(ownedError("activation_refused", lease))); return
      }
      lease.activationSpent = true
      lease.handoff = true
      // No other candidate-lane work may touch the driver from here. Claim on
      // Main to serialize invalidation of already queued legacy raw batches.
      let driver = lease.driver
      let owner = driver.owner
      DispatchQueue.main.async { [self] in
        let current = lane.sync { self.lease === lease && !stopped && !lease.parked }
        let ticket: FLX4TransportControl.Ticket?
        if current && legacyOutput.consumeRetiredOutput(token: lease.token, owner: owner) {
          ticket = flx4.claimQuiescedLegacy(driver, owner: owner)
          if ticket == nil { legacyOutput.releaseRetiredOutput(token: lease.token, owner: owner) }
        } else {
          ticket = nil
        }
        lane.async { [self] in
          lease.claim = ticket?.claim
          lease.handoff = false
          guard let ticket, !lease.parked else {
            reply(.failure(ownedError("activation_refused", lease))); return
          }
          lease.operation = Operation(.activate(frame), ticket, .now() + timeout, reply)
        }
      }
    case .play: legacyPrimaryCommand(.play, lease, reply)
    case .pause: legacyPrimaryCommand(.pause, lease, reply)
    case .seek(let frame, let playing): legacyPrimaryCommand(.seek(frame, playing), lease, reply)
    case .loop(let request):
      receivePerformance(lease, slot: request.slot, reply: reply) { canSubmit in
        let slot: FLX4TransportControl.BasicSlot = request.slot == UInt32(SQ_TRANSPORT_SLOT_A) ? .a : .b
        if case .submit(let c, let op, _, _) = request {
          guard let cueInput, cueInput == self.flx4.hotCueInputEpoch else { throw SignedQueueError("flx4_expired") }
          if let flx4Intent {
            let key = Self.flx4Key(c.output_stream_epoch, DeckBSource(source: c.source_id, generation: c.generation))
            guard self.flx4.admitsBasicInput(flx4Intent, slot: slot, a: slot == .a ? key : nil,
              b: slot == .b ? key : nil, loop: op.rawValue, traversal: Int64(exactly: c.traversal_revision))
              else { throw SignedQueueError("flx4_expired") }
          }
        }
        var wire = try lease.driver.manualLoop(request, canSubmit: canSubmit)
        if wire["status"] as? String == "replayed" {
          wire["status"] = "submitted" // no new FIFO admission or input retirement
          return wire
        }
        if case .state = request, wire["status"] as? String == "ready",
          let epoch = wire["outputEpoch"] as? Int64, let source = wire["sourceId"] as? Int64,
          let generation = wire["generation"] as? Int64, let traversal = wire["traversalRevision"] as? Int64,
          let sequence = wire["loopMarkSequence"] as? Int64 {
          self.flx4.registerLoop(slot, key: .init(outputEpoch: epoch, source: source, generation: generation), traversal: traversal, markSequence: sequence,
            four: wire["fourBeatIdle"] as? Bool == true ? "range" : "exit")
        } else if case .submit = request, wire["status"] as? String == "submitted" {
          self.flx4.retireLoop(slot)
          if let flx4Intent { self.flx4.finishBasicInput(flx4Intent) }
        }
        return wire
      }
    case .hotCue(let request):
      receivePerformance(lease, slot: request.slot, reply: reply) { canSubmit in
        let currentInput = self.flx4.hotCueInputEpoch
        if request.requiresRoutedInput, cueInput == nil || cueInput != currentInput {
          throw SignedQueueError("flx4_expired")
        }
        let input = request.requiresRoutedInput ? cueInput : currentInput
        let result = try lease.driver.hotCue(request, canSubmit: canSubmit, input: input,
          physical: flx4Intent) { command, prepared in
            if request.requiresRoutedInput, input != self.flx4.hotCueInputEpoch { return false }
            guard let flx4Intent else { return true }
            let a = request.slot == UInt32(SQ_TRANSPORT_SLOT_A)
            let key = Self.flx4Key(command.output_stream_epoch,
              DeckBSource(source: command.source_id, generation: command.generation))
            return self.flx4.admitsBasicInput(flx4Intent, slot: a ? .a : .b,
              a: a ? key : nil, b: a ? nil : key, hotCue: true, preparedHotCue: prepared)
          }
        if let flx4Intent, result["status"] as? String == "submitted" {
          self.flx4.finishBasicInput(flx4Intent)
        }
        return result
      }
    case .pfl(let request):
      receivePerformance(lease, slot: request.slot, reply: reply) { canSubmit in
        if case .submit = request {
          guard let cueInput, cueInput == self.flx4.hotCueInputEpoch else { throw SignedQueueError("flx4_expired") }
        }
        let result = try lease.driver.pfl(request, canSubmit: canSubmit) {
          guard let cueInput, cueInput == self.flx4.hotCueInputEpoch else { return false }
          guard let flx4Intent else { return true }
          guard case .submit(let captured, _) = request else { return false }
          let a = captured.slot == UInt32(SQ_TRANSPORT_SLOT_A)
          let key = Self.flx4Key(captured.epoch, captured.source)
          return self.flx4.admitsBasicInput(flx4Intent, slot: a ? .a : .b, a: a ? key : nil, b: a ? nil : key, pfl: true)
        }
        if let flx4Intent, result["status"] as? String == "submitted" { self.flx4.finishBasicInput(flx4Intent) }
        return result
      }
    case .flx4Input(let visit, let nativeCrossfader, let pflInput, let browser):
      var wire: [String: Any] = ["token": lease.token, "status": "idle"]
      if lease.operation == nil, let claim = try? deckBClaim(lease) {
        _ = flx4.withOwnedDriver(claim: claim) { _ in
          let native = nativeCrossfader && lease.driver.supportsNativeCrossfader
          if let intent = self.flx4.pollBasicInput(visit: visit,
            a: lease.driver.primaryKey.map { Self.flx4Key($0.epoch, $0.source) }, b: lease.driver.basicStandbyKey,
            nativeCrossfader: native, pflInput: pflInput && lease.driver.supportsPflInput) {
            wire.merge(intent.fields) { _, new in new }
          } else if let browser, let event = self.flx4.pollBrowse(visit: visit, revision: browser) {
            // Dart consumes browse only on idle. Keep its one-use edge for the
            // next eligible poll, which rechecks the rendered target and age.
            wire["browse"] = event
          }
          if lease.driver.supportsTransportCue { wire["cueContacts"] = self.flx4.transportCueContacts }
          if native, let receipt = try? lease.driver.physicalCrossfaderReceipt(visit: visit),
            self.flx4.hasPhysicalCrossfaderVisit(visit) { wire["crossfader"] = receipt }
        }
      }
      reply(.success(wire))
    case .transportCue(let request):
      receivePerformance(lease, slot: request.slot, reply: reply) { canSubmit in
        let slot: FLX4TransportControl.BasicSlot = request.slot == UInt32(SQ_TRANSPORT_SLOT_A) ? .a : .b
        if cueClaim != nil { self.cueGate.lock() }; defer { if cueClaim != nil { self.cueGate.unlock() } }
        if let cueClaim, self.cuePresses[cueClaim.0]?.ticket != cueClaim.1 { return ["status": "pending"] }
        let wire = try lease.driver.hotCue(request, canSubmit: canSubmit, transportCue: true,
          input: cueInput, physical: flx4Intent, contact: contact, performPress: { c, submit in
            let key = Self.flx4Key(c.output_stream_epoch, DeckBSource(source: c.source_id, generation: c.generation))
            guard let result = self.flx4.withCuePress(cueInput, flx4Intent, slot: slot, key: key,
              traversal: Int64(c.traversal_revision), submit: submit) else { throw SignedQueueError("flx4_expired") }
            return result
          }) { c, _ in flx4Intent == nil || c.reserved == SQ_TRANSPORT_CUE_PRESS }
        if case .state = request, ["ready", "stageable"].contains(wire["status"] as? String ?? ""),
          let epoch = wire["outputEpoch"] as? Int64, let source = wire["sourceId"] as? Int64,
          let generation = wire["generation"] as? Int64, let traversal = wire["traversalRevision"] as? Int64 {
          self.flx4.registerTransportCue(slot, key: .init(outputEpoch: epoch, source: source, generation: generation), traversal: traversal)
        }
        return wire
      }
    case .mixer(let request):
      do {
        let claim = try deckBClaim(lease)
        // Like Deck B, do not admit controls into an in-flight A operation.
        if lease.operation != nil {
          switch request {
          case .start, .submit: reply(.success(["token": lease.token, "status": "pending"])); return
          default: break
          }
        }
        guard let result = flx4.withOwnedDriver(claim: claim, { _ in
          Result {
            func admit() -> Bool {
              // Automated requests take their route, CUE and physical fader
              // decision together in withEntrance, immediately around enqueue.
              guard let flx4Intent else { return true }
              guard case .submit(let command, _) = request else { return false }
              let a = command.slots.0, b = command.slots.1
              let epoch = command.output_stream_epoch
              let slot: FLX4TransportControl.BasicSlot
              let strip = FLX4TransportControl.StripControl.allCases.first { $0.opcode == command.operation }
              if strip != nil {
                slot = command.slot == SQ_TRANSPORT_SLOT_A ? .a : .b
              } else if command.operation == SQ_TRANSPORT_MIXER_CROSSFADER {
                slot = .pair
              } else { return false }
              return self.flx4.admitsBasicInput(flx4Intent, slot: slot,
                a: slot == .b ? nil : Self.flx4Key(epoch, .init(source: a.source_id, generation: a.generation)),
                b: slot == .a ? nil : Self.flx4Key(epoch, .init(source: b.source_id, generation: b.generation)),
                value: command.value, strip: strip)
            }
            if !admit() {
              if flx4Intent != nil { throw SignedQueueError("flx4_expired") }
              return ["status": "unavailable"] as [String: Any]
            }
            let result = try lease.driver.mixer(request, admit: admit, withEntrance: { native in
              switch request {
              case .start, .submit(_, .some): return self.flx4.withEntrance(mixInRoute, submit: native)
              default: return native()
              }
            }) { visit, a, b in
              self.flx4.registerMixerStrips(visit: visit, a: a, b: b)
            }
            if let flx4Intent, result["status"] as? String == "submitted" { self.flx4.finishBasicInput(flx4Intent) }
            return result
          }
        }) else { throw ownedError("stale_lease", lease) }
        var wire = try result.get()
        wire["token"] = lease.token
        reply(.success(wire))
      } catch let error as SignedQueueError where error.code == "entrance_unavailable" {
        reply(.success(["status": "unavailable", "token": lease.token]))
      } catch {
        var error = asError(error)
        error.token = lease.token
        reply(.failure(error))
      }
    case .deckBAvailability(let id):
      do {
        _ = try deckBClaim(lease)
        var wire = deckBIdentity(lease, id)
        wire["status"] = lease.driver.supportsDeckB ? "available" : "unavailable"
        reply(.success(wire))
      } catch { reply(.failure(asError(error))) }
    case .unqualifiedDeckBPlayback:
      // These wire requests carry no caller-observed traversal, and v2.control
      // cannot enforce one at admission. A fresh poll cannot make either true.
      // Refuse without constructing a native Play/Pause command.
      do {
        _ = try deckBClaim(lease)
        reply(.failure(ownedError("unavailable", lease)))
      } catch { reply(.failure(asError(error))) }
    case .deckB(let request):
      do {
        _ = try deckBClaim(lease)
        // An A operation spans multiple ticks. Do not insert B work into
        // it, except detach: retirement must fence B even on native BUSY.
        let receipt: DeckBReceipt
        if case .detach = request { receipt = try deckBOnLane(lease, request) }
        else if lease.operation != nil { receipt = .pending }
        else { receipt = try deckBOnLane(lease, request, flx4Intent: flx4Intent) }
        reply(.success(deckBWire(lease, request.source, receipt)))
      } catch {
        var error = asError(error)
        // The typed stage cannot throw after adopting the descriptor. A
        // transport/plugin failure does not carry this non-adoption proof.
        if case .stage = request { error.refusedBStage = request.source }
        error.token = lease.token
        reply(.failure(error))
      }
    }
  }

  private func receivePlayed(_ token: String?, reply: Reply,
                             _ body: (SignedQueuePlayedJournal, String, UInt64?) throws -> [String: Any]) {
    do {
      guard let token else { throw SignedQueueError("stale_lease") }
      if let lease, lease.token == token {
        guard !lease.handoff else { throw ownedError("busy", lease) }
        if let claim = lease.claim {
          guard let result = flx4.withOwnedDriver(claim: claim, { _ in
            Result { try body(lease.driver.played, token, lease.driver.owner) }
          }) else { throw ownedError("stale_lease", lease) }
          reply(.success(try result.get()))
        } else {
          reply(.success(try body(lease.driver.played, token, nil)))
        }
      } else if let journal = closedPlayed[token] ?? (lastUnopenedPlayed?.token == token ? lastUnopenedPlayed?.journal : nil) {
        reply(.success(try body(journal, token, nil)))
      } else {
        throw SignedQueueError("stale_lease")
      }
    } catch {
      var failure = asError(error)
      failure.token = token
      reply(.failure(failure))
    }
  }

  private func readHeadphoneInventory(_ reply: @escaping Reply) {
    // Never queue HAL property I/O behind incumbent refill/command ticks.
    // This lane owns neither lease nor AudioUnit and admits one bounded read.
    guard !inventoryInFlight else { reply(.success(["status": "unavailable"])); return }
    inventoryInFlight = true
    inventoryLane.async { [self] in
      let outputs = headphoneInventory()
      lane.async { [self] in
        inventoryInFlight = false
        if !stopped, let outputs { reply(.success(["status": "ready", "outputs": outputs])) }
        else { reply(.success(["status": "unavailable"])) }
      }
    }
  }

  private func headphoneInventory() -> [[String: Any]]? {
    guard (try? load().headphoneRoute) != nil,
      let inventory = discoverHeadphones(), inventory.count <= 256 else { return nil }
    let counts = Dictionary(grouping: inventory, by: { $0.uid }).mapValues(\.count)
    let outputs: [[String: Any]] = inventory.compactMap { item in
      guard item.supported, counts[item.uid] == 1, !item.uid.isEmpty, !item.uid.utf8.contains(0),
        item.uid.utf8.count <= Int(SQ_TRANSPORT_ROUTE_UID_MAX_BYTES),
        let hz = Int(exactly: item.nominalRate), (8_000...192_000).contains(hz) else { return nil }
      return ["uid": item.uid, "name": item.name.isEmpty ? "DDJ-FLX4" : item.name, "nominalRateHz": hz]
    }
    return outputs.count <= 16 ? outputs : nil
  }

  private func receivePerformance(_ lease: Lease, slot: UInt32, reply: Reply,
                                  _ invoke: (Bool) throws -> [String: Any]) {
    do {
      let claim = try deckBClaim(lease)
      let canSubmit = lease.operation == nil
      guard let result = flx4.withOwnedDriver(claim: claim, { _ in
        Result {
          let wire = try invoke(canSubmit)
          if slot == SQ_TRANSPORT_SLOT_A, wire["traversalRevision"] != nil {
            flx4.refreshPrimaryRim()
          }
          return wire
        }
      }) else { throw ownedError("stale_lease", lease) }
      var wire = try result.get()
      wire["token"] = lease.token
      wire["slot"] = slot == SQ_TRANSPORT_SLOT_A ? "A" : "B"
      reply(.success(wire))
    } catch {
      var error = asError(error)
      error.token = lease.token
      reply(.failure(error))
    }
  }

  private func deckBIdentity(_ lease: Lease, _ id: DeckBSource) -> [String: Any] {
    ["token": lease.token, "sourceId": Int64(id.source), "generation": Int64(id.generation)]
  }

  private func deckBWire(_ lease: Lease, _ id: DeckBSource, _ receipt: DeckBReceipt) -> [String: Any] {
    var wire = deckBIdentity(lease, id)
    func extent(_ value: DeckBExtent) {
      wire["sourceRateHz"] = Int64(value.rate)
      wire["sourceFrames"] = Int64(clamping: value.frames)
    }
    func status(_ value: String, _ sequence: UInt64? = nil) {
      wire["status"] = value
      if let sequence { wire["sequence"] = Int64(clamping: sequence) }
    }
    switch receipt {
    case .pending: status("pending")
    case .staged: status("staged")
    case .preparing: status("preparing")
    case .primed(let value): status("primed"); extent(value)
    case .committing(let sequence): status("committing", sequence)
    case .submitted(let sequence): status("submitted", sequence)
    case .draining(let sequence): status("draining", sequence)
    case .drained: status("drained")
    case .cursor(let cursor):
      let t = cursor.native
      status("cursor"); extent(cursor.extent)
      wire["assignmentSequence"] = Int64(clamping: cursor.assignmentSequence)
      wire["sourceFrame"] = cursor.sourceFrame
      wire["ready"] = cursor.ready
      wire["playing"] = cursor.playing
      if t.cueHeld { wire["cueAudition"] = true }
      wire["primaryPeerRevision"] = Int64(clamping: cursor.primaryPeerFence?.revision ?? 0)
      if lease.driver.straightPlayVetoed { wire["straightPlayVetoed"] = true }
      wire["inGesture"] = cursor.inGesture
      wire["outputEpoch"] = Int64(clamping: cursor.outputEpoch)
      wire["traversalRevision"] = Int64(clamping: cursor.traversal)
      wire["structuralSequence"] = Int64(clamping: cursor.completed)
      if cursor.appliedPlaySequence != 0 { wire["appliedPlaySequence"] = Int64(exactly: cursor.appliedPlaySequence) }
      wire["renderedFrames"] = Int64(clamping: t.rendered_frames)
      wire["naturalEndCount"] = Int64(clamping: t.natural_end_count)
      wire["eof"] = t.natural_end_count != 0 && t.natural_end_source_id == id.source &&
        t.natural_end_generation == id.generation && t.natural_end_traversal_revision == cursor.traversal &&
        t.natural_end_output_stream_epoch == cursor.outputEpoch
    }
    return wire
  }

  private func legacyPrimaryCommand(_ action: Action, _ lease: Lease, _ reply: @escaping Reply) {
    guard !lease.replacedPrimary else { reply(.failure(ownedError("assignment_required", lease))); return }
    command(action, lease, reply)
  }

  private func command(_ action: Action, _ lease: Lease, _ reply: @escaping Reply, flx4Intent: UUID? = nil) {
    guard lease.active, !lease.parked, let claim = lease.claim else {
      reply(.failure(lease.failure ?? ownedError("not_active", lease))); return
    }
    guard lease.operation == nil else { reply(.failure(ownedError("busy", lease))); return }
    if case .seek(let frame, _) = action,
      let total = lease.lastSnapshot?["sourceFrames"] as? Int64, frame > Double(total) {
      reply(.failure(ownedError("invalid_arguments", lease))); return
    }
    guard let ticket = flx4.ticket(for: claim) else {
      reply(.failure(ownedError("stale_lease", lease))); return
    }
    lease.operation = Operation(action, ticket, .now() + timeout, reply)
    lease.operation?.flx4Intent = flx4Intent
    tick()
  }

  private func startTimer() {
    guard timer == nil else { return }
    let tick = DispatchSource.makeTimerSource(queue: lane)
    tick.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(2))
    tick.setEventHandler { [weak self] in self?.tick() }
    timer = tick
    tick.resume()
  }

  private func tick() {
    guard let lease, !lease.handoff else { return }
    if let closing = lease.closing {
      close(lease, deadline: closing.0, reply: closing.1)
      return
    }
    if stopped {
      if let teardown = lease.teardown { advanceTeardown(lease, teardown) }
      return
    }
    if lease.automaticClose {
      lease.automaticClose = false
      if let claim = lease.claim {
        _ = flx4.closeOwnedDriver(claim, releasing: false) { _ in
          if let sample = try? lease.driver.sample() {
            lease.lastSnapshot = lease.driver.wire(sample, token: lease.token)
          }
          do { return try lease.driver.close() } catch {
            var failure = self.asError(error)
            failure.token = lease.token
            lease.failure = failure
            return false
          }
        }
      }
      return
    }
    if let preparing = lease.preparing {
      do {
        if DispatchTime.now() >= preparing.0 { throw SignedQueueError("prepare_timeout") }
        if try lease.driver.warm(), let extent = lease.driver.extent {
          lease.prepared = true
          lease.preparing = nil
          var wire: [String: Any] = ["token": lease.token, "sourceId": Int64(lease.driver.source),
            "generation": Int64(lease.driver.generation), "sourceRateHz": Int64(extent.rate),
            "sourceFrames": Int64(clamping: extent.frames)]
          if let key = lease.prepareKey { wire["prepareRequestId"] = key.id }
          preparing.1(.success(wire))
        }
      } catch { rejectPreparation(lease, asError(error)) }
      return
    }
    guard let claim = lease.claim, !lease.parked else { return }
    if let operation = lease.operation {
      do { try advance(lease, operation) } catch { fault(lease, asError(error)) }
    } else if lease.active {
      do {
        _ = try flx4.withPrimaryCutover(claim: claim) { ((), try lease.driver.advancePrimaryReplacement()) }
      } catch { fault(lease, asError(error)); return }
      let result = flx4.withOwnedDriver(claim: claim) { _ in
        Result { () -> (snapshot: [String: Any], ended: Bool)? in
          lease.driver.played.drain(owner: lease.driver.owner)
          lease.driver.serviceStems()
          let wasPlaying = lease.driver.playing
          guard let sample = try lease.driver.sample() else { return nil }
          // A passive sample can enter playing only from its exact keyed
          // Play receipt. Publish on this claim's turn, not via the ordinary
          // command barrier that retires captured FLX4 input.
          if !wasPlaying, lease.driver.playing, let accepted = lease.driver.assignment {
            flx4.acknowledgeAutomaticPrimaryPlay(accepted)
          }
          var wire = lease.driver.wire(sample, token: lease.token)
          // Stamp only at sample acquisition on the gesture owner. A cached
          // quiet sample cannot prove that a later same-traversal rim ended.
          if !flx4.primaryJogIdle || !(sample.ready || sample.eof) {
            wire["jogSettled"] = false
          } else if wire["jogSettled"] as? Bool == true {
            wire["settledJogContact"] = flx4.publishRetiredPrimaryJog(sample.transport, assignment: sample.file.assignment_sequence)
          }
          return (wire, wasPlaying && !lease.driver.playing)
        }
      }
      do {
        if let observed = try result?.get() {
          lease.lastSnapshot = observed.snapshot
          if observed.ended { flx4.endedOwnedPlayback(claim) }
        }
      } catch { fault(lease, asError(error)) }
    }
  }

  private func advance(_ lease: Lease, _ op: Operation) throws {
    guard DispatchTime.now() < op.until else {
      if case .verifyPlayRefusal = op.step {
        throw SignedQueueError("native_refused", nativeResult: UInt32(SQ_TRANSPORT_BAD_STATE))
      }
      throw SignedQueueError("receipt_timeout")
    }
    if case .barrier = op.step {
      switch flx4.reconfigure(op.ticket, { _ in .parked }) {
      case .draining(let next): op.ticket = next; return
      case .updated(let next?): op.ticket = next
      default: throw SignedQueueError("stale_command")
      }
      switch op.action {
      case .activate(let frame): op.target = frame; op.step = .open
      case .seek(let frame, _): op.target = frame; op.step = .submitPause
      case .play: op.step = .submitPlay
      case .pause: op.step = .submitPause
      }
    }
    let d = lease.driver
    let claim = op.ticket.claim
    guard let result = flx4.withOwnedDriver(claim: claim, ticket: op.ticket, { _ in
      Result { try self.advanceOnOwner(op, d, token: lease.token) }
    }) else { throw SignedQueueError("stale_command") }
    guard var wire = try result.get() else { return }
    // Atomically publish the accepted ordinary intent to the same jog lane.
    let transition = flx4.reconfigure(op.ticket) { _ in
      guard let assignment = d.assignment else { return .parked }
      return .accepted(assignment)
    }
    guard case .updated(.some) = transition else { throw SignedQueueError("stale_command") }
    if let frame = op.acceptedFrame { wire["acceptedSourceFrame"] = frame }
    if case .activate = op.action, d.supportsStraightPlay { wire["straightPlayWithReceipt"] = true }
    lease.active = true
    lease.lastSnapshot = wire
    if case .activate = op.action {
      if d.supportsNativeCrossfader && d.supportsEntrance { wire["mixInVersion"] = 1 }
      if d.supportsMixerGain { wire["mixerGainVersion"] = 1 }
      if d.supportsPflInput { wire["pflInputVersion"] = 1 }
      if d.supportsPflBlend { wire["pflBlendVersion"] = 1 }
      wire["flx4BasicInput"] = true
      wire["flx4BrowseVersion"] = 1
      if d.supportsNativeCrossfader { wire["flx4NativeCrossfaderVersion"] = 1 }
      if d.supportsTransportCue { wire["transportCueVersion"] = 1 }
      if d.supportsManualLoop { wire["manualLoopVersion"] = 1 }
      if d.supportsHotCue { wire["hotCueVersion"] = 1 }
      if d.supportsHotCueWindow { wire["hotCueWindowVersion"] = 1 }
    }
    lease.operation = nil
    if op.flx4Expired { op.reply(.failure(ownedError("flx4_expired", lease))) }
    else if op.atEnd { op.reply(.failure(ownedError("at_end", lease))) }
    else { op.reply(.success(wire)) }
  }

  private func advanceOnOwner(_ op: Operation, _ d: SignedQueueFileDriver, token: String) throws -> [String: Any]? {
    if case .open = op.step {
      try d.beginOutput()
      op.step = .attach
      return nil
    }
    d.played.drain(owner: d.owner)
    guard let sample = try d.sample() else { return nil }
    let t = sample.transport
    let completed = t.completed_structural_sequence
    func admitPhysical() -> Bool {
      guard let id = op.flx4Intent else { return true }
      if let key = d.primaryKey, flx4.admitsBasicInput(id, slot: .a, a: Self.flx4Key(key.epoch, key.source)) {
        return true
      }
      op.flx4Expired = true
      op.step = .publish
      return false
    }
    func finishPhysical() {
      if let id = op.flx4Intent { flx4.finishBasicInput(id) }
    }
    switch op.step {
    case .barrier, .open: return nil
    case .attach:
      guard sample.ready, t.playing == 0 else { return nil }
      op.step = .submitSeek
    case .submitPause:
      if case .seek(_, let playing) = op.action { op.resume = playing ?? d.playing }
      if admitPhysical(), case .admitted(let seq) = try d.submit(SQ_TRANSPORT_PAUSE) {
        finishPhysical(); op.step = .waitPause(seq)
      }
    case .waitPause(let seq):
      guard completed >= seq, t.playing == 0, t.top_gesture == 0, t.rim_gesture == 0 else { return nil }
      d.acknowledgePlaying(false)
      op.step = op.target == nil ? .publish : .submitSeek
    case .submitSeek:
      guard let target = op.target else { throw SignedQueueError("native_receipt") }
      if case .admitted(let seq) = try d.submit(SQ_TRANSPORT_SEEK_PAUSED, frame: target) { op.step = .waitSeek(seq) }
    case .waitSeek(let seq):
      guard completed >= seq, t.traversal_revision == seq, t.source_frame == op.target,
        t.playing == 0 else { return nil }
      // The file poll in sample() can precede the callback that advanced the
      // read below. Poll again on a later turn with the cursor now stationary.
      op.acceptedFrame = t.source_frame
      op.step = .waitSeekData
    case .waitSeekData:
      guard sample.ready, t.source_frame == op.acceptedFrame, t.playing == 0 else { return nil }
      op.step = op.resume && t.source_frame < Double(sample.file.source_frames) ? .submitPlay : .publish
    case .submitPlay:
      guard admitPhysical() else { return d.wire(sample, token: token) }
      guard sample.ready else { return nil }
      if t.source_frame == Double(sample.file.source_frames) {
        // Reject replay without losing the otherwise usable paused lease.
        d.acknowledgePlaying(false)
        op.atEnd = true
        op.step = .publish
      } else {
        switch try d.submit(SQ_TRANSPORT_PLAY) {
        case .busy: return nil
        case .admitted(let seq): finishPhysical(); op.step = .waitPlay(seq)
        case .unadmittedPlayRefusal: op.step = .verifyPlayRefusal(sample)
        }
      }
    case .verifyPlayRefusal(let before):
      // The callback may have reached EOF between our READY sample and native
      // Play's own read. Wait for a fresh sample, never re-submit this Play.
      let prior = before.transport
      guard t.owner == prior.owner, t.source_id == prior.source_id, t.generation == prior.generation,
        t.output_stream_epoch == prior.output_stream_epoch, t.traversal_revision == prior.traversal_revision,
        sample.file.assignment_sequence == before.file.assignment_sequence, completed >= t.traversal_revision,
        t.rendered_frames > prior.rendered_frames, t.natural_end_count > prior.natural_end_count, sample.eof,
        t.source_frame == Double(sample.file.source_frames), t.playing == 0, t.top_gesture == 0, t.rim_gesture == 0 else {
        throw SignedQueueError("native_refused", nativeResult: UInt32(SQ_TRANSPORT_BAD_STATE))
      }
      d.acknowledgePlaying(false)
      op.atEnd = true
      op.step = .publish
    case .waitPlay(let seq):
      guard completed >= seq, t.playing != 0 || sample.eof else { return nil }
      d.acknowledgePlaying(!sample.eof)
      op.step = .publish
    case .publish: break
    }
    if case .publish = op.step {
      if case .activate = op.action { return d.wire(sample, token: token, activating: true) }
      return d.wire(sample, token: token)
    }
    return nil
  }

  @discardableResult
  private func park(_ lease: Lease, flushGestures: Bool = true, allowPark: () -> Bool = { true }) -> Bool {
    guard !lease.parked else { return true }
    if let claim = lease.claim, !flx4.parkOwnedDriver(claim, flushGestures: flushGestures, allowPark: {
      guard allowPark() else { return false }
      // A refused cutoff keeps the advancing stem grant. Withdraw only once
      // the owner lane has admitted this park and before it parks the driver.
      lease.driver.withdrawStems()
      return true
    }) { return false }
    lease.parked = true
    if let operation = lease.operation {
      lease.operation = nil
      operation.reply(.failure(ownedError("parked", lease)))
    }
    if let pending = lease.preparing {
      lease.preparing = nil
      pending.1(.failure(ownedError("parked", lease)))
    }
    return true
  }

  private func startClose(_ lease: Lease, terminal: Bool, reply: @escaping Reply) {
    lease.continueCutoff = nil
    lease.terminalObservation = terminal
    lease.closing = (.now() + timeout, reply)
    tick()
  }

  private func closeAtNaturalCutoff(_ lease: Lease, route: UUID, until: DispatchTime, expectedSequence: UInt64?, reply: @escaping Reply) {
    func deferCutoff() {
      reply(.success(["token": lease.token, "drained": false, "status": "deferred"]))
    }
    guard self.lease === lease else { reply(.failure(SignedQueueError("stale_lease"))); return }
    guard !stopped, DispatchTime.now() < until, lease.closing == nil, !lease.parked, !lease.replacedPrimary,
      lease.claim != nil, route == flx4.cutoffRoute else { deferCutoff(); return }
    var decision = FLX4TransportControl.Cutoff.ineligible, failure: Error?
    let parked = park(lease, flushGestures: false, allowPark: {
      do { decision = try checkCueCutoff(lease, route: route, until: until, reserving: true, expectedSequence: expectedSequence) }
      catch { failure = error }
      return decision.readyToPark
    })
    if parked { startClose(lease, terminal: true, reply: reply) }
    else if let failure { reply(.failure(asError(failure))) }
    else if decision == .busy, DispatchTime.now() < until {
      // A busy snapshot is not a CUE veto. Yield both owners and keep the
      // original lease/route; an explicit close or route retirement may win.
      lane.asyncAfter(deadline: .now() + .milliseconds(2)) { [self] in
        closeAtNaturalCutoff(lease, route: route, until: until, expectedSequence: expectedSequence, reply: reply)
      }
    } else {
      if case .cue(let sequence) = decision, DispatchTime.now() < until {
        lease.deferredCutoff = (route, sequence)
        reply(.success(["token": lease.token, "drained": false, "status": "deferred", "deferredCutoffSequence": Int64(sequence)]))
      } else { deferCutoff() }
    }
  }

  private func fault(_ lease: Lease, _ error: SignedQueueError) {
    var error = error
    error.token = lease.token
    lease.failure = error
    let pending = lease.operation
    lease.operation = nil
    park(lease)
    lease.automaticClose = true  // Gate output, but do not return to legacy on a fault.
    pending?.reply(.failure(error))
  }

  private func rejectPreparation(_ lease: Lease, _ error: SignedQueueError) {
    guard let pending = lease.preparing else { return }
    lease.preparing = nil
    lease.parked = true
    lease.closing = (.now() + timeout, { result in
      if case .failure(let failure) = result { pending.1(.failure(failure)) }
      else {
        var drained = error
        drained.prepareSettlement = lease.prepareKey?.settled("drained")
        pending.1(.failure(drained))
      }
    })
  }

  private func recoverPrepare(_ key: PrepareKey, reply: @escaping Reply) {
    if lastClose?.prepare == key { reply(.success(key.settled("drained"))); return }
    if lastRejectedPrepare == key { reply(.success(key.settled("not_admitted"))); return }
    guard let lease, lease.prepareKey == key, !lease.activationSpent,
      lease.preparing == nil, lease.closing == nil else {
      reply(.success(["status": "unknown"])); return
    }
    // Match and reserve Close in the same owner-lane turn. No token is exposed
    // to the recovery caller and no output may open once Close parks the lease.
    receive(.close(terminalObservation: false), token: lease.token, flx4Intent: nil, cueInput: nil, cueClaim: nil) { result in
      switch result {
      case .success: reply(.success(key.settled("drained")))
      case .failure(var failure):
        failure.token = nil
        reply(.failure(failure))
      }
    }
  }

  private func drain(_ lease: Lease, forReply: Bool) throws -> Bool {
    func closeDriver() throws -> Bool {
      try lease.driver.close(terminalObservation: forReply && lease.terminalObservation,
        vacant: forReply ? lease.continueCutoff?.vacantKey : nil)
    }
    guard let claim = lease.claim else { return try closeDriver() }
    var result: Result<Bool, Error>?
    // Shutdown keeps FLX4 fenced until shutdown() drops the drained driver;
    // only a live close can return ownership to legacy input.
    let drained = flx4.closeOwnedDriver(claim, releasing: !stopped) { _ in
      if forReply, !lease.terminalObservation, let sample = try? lease.driver.sample() {
        lease.lastSnapshot = lease.driver.wire(sample, token: lease.token)
      }
      let next = Result { try closeDriver() }
      result = next
      return (try? next.get()) == true
    }
    guard let result else { throw SignedQueueError("close_failed") }
    return try result.get() && drained
  }

  private func close(_ lease: Lease, deadline: DispatchTime, reply: @escaping Reply) {
    do {
      if DispatchTime.now() >= deadline { throw SignedQueueError("close_timeout") }
      guard try drain(lease, forReply: true) else { return }
      var wire: [String: Any] = ["token": lease.token, "drained": true]
      if !lease.replacedPrimary, lease.continueCutoff == nil, let snapshot = lease.lastSnapshot {
        wire["snapshot"] = snapshot
      }
      if lease.terminalObservation, lease.failure == nil {
        switch lease.continueCutoff {
        case .vacant: if let receipt = lease.driver.vacantReceipt { wire["vacantTerminal"] = receipt.wire }
        case .pair(let pair):
          if let terminal = lease.driver.terminalReceipt, terminal.matches(pair) { wire["terminal"] = terminal.wire }
        case nil:
          if !lease.replacedPrimary, let terminal = lease.driver.terminalReceipt { wire["terminal"] = terminal.wire }
        }
      }
      if !stopped {
        lastClose = (lease.token, lease.continueCutoff, wire, lease.prepareKey)
        let journal = lease.driver.played
        if journal.opened { closedPlayed[lease.token] = journal }
        else { lastUnopenedPlayed = (lease.token, journal) }
      }
      lease.closing = nil
      retireDrainedLease()
      reply(.success(wire))
      finishShutdownIfPossible()
    } catch {
      lease.closing = nil
      var failure = asError(error)
      failure.token = lease.token
      lease.failure = failure
      reply(.failure(failure))
      // The reserved reply settled once. No observation or reply authority
      // carries over into shutdown's cleanup-only retry.
      if stopped { scheduleTeardownRetry(lease, delayMs: 128) }
    }
  }

  private func retireDrainedLease() {
    if let lease, lease.claim != nil, let legacyOutput {
      let token = lease.token
      let owner = lease.driver.owner
      // Same Main FIFO as the Close reply. Failed or automatic output-only
      // drain never relinquishes the incumbent admission seal.
      DispatchQueue.main.async { legacyOutput.releaseRetiredOutput(token: token, owner: owner) }
    }
    lease = nil
    timer?.cancel()
    timer = nil
  }

  private func scheduleTeardownRetry(_ lease: Lease, delayMs: Int) {
    let notBefore = DispatchTime.now() + .milliseconds(delayMs)
    lease.teardown = .retry(notBefore: notBefore, delayMs: delayMs)
    // Replace the fast receipt timer with one shot. A still-held worker or
    // failing endpoint gets only one drain turn per backoff interval.
    timer?.schedule(deadline: notBefore, leeway: .milliseconds(8))
  }

  private func advanceTeardown(_ lease: Lease, _ teardown: Teardown) {
    let nextDelay: Int
    switch teardown {
    case .draining(let until):
      nextDelay = 128
      guard DispatchTime.now() < until else { scheduleTeardownRetry(lease, delayMs: nextDelay); return }
    case .retry(let notBefore, let delayMs):
      guard DispatchTime.now() >= notBefore else {
        timer?.schedule(deadline: notBefore, leeway: .milliseconds(8))
        return
      }
      nextDelay = min(delayMs * 2, 1_000)
    }
    do {
      if try drain(lease, forReply: false) {
        retireDrainedLease()
        finishShutdownIfPossible()
        return
      }
      if case .draining = teardown { return } // Still within the original close deadline.
    } catch {
      // A failed native drain still owns the host, callback and file pins.
    }
    scheduleTeardownRetry(lease, delayMs: nextDelay)
  }

  func shutdown() {
    lane.async { [self] in
      guard !stopped else { return }
      stopped = true
      lastClose = nil
      guard let lease else { finishShutdownIfPossible(); return }
      teardownCustody = self
      park(lease)
      // A close already admitted keeps its original deadline and one reply.
      if lease.closing == nil { lease.teardown = .draining(until: .now() + timeout) }
    }
  }

  private func finishShutdownIfPossible() {
    if stopped && lease == nil {
      flx4.shutdown()
      teardownCustody = nil
    }
  }

  private func asError(_ error: Error) -> SignedQueueError {
    error as? SignedQueueError ?? SignedQueueError("native_refused")
  }

  private func ownedError(_ code: String, _ lease: Lease) -> SignedQueueError {
    var error = SignedQueueError(code)
    error.token = lease.token
    return error
  }
}
