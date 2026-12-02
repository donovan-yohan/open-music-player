import CoreMIDI
import Foundation

// The Runner owns only input-side CoreMIDI resources. The signed transport remains the sole
// owner of the driver, assignments, native output, and route retirement.
final class FLX4MIDIInput {
  enum Property: CaseIterable {
    case name, displayName, model, manufacturer, driverOwner, offline
  }

  enum Topology {
    case added(MIDIObjectType)
    case removed(MIDIObjectRef, MIDIObjectType)
    case identityChanged(MIDIObjectRef, MIDIObjectType)
  }

  protocol EndpointOperations {
    func createClient(_ notify: @escaping (Topology) -> Void) -> MIDIClientRef?
    func disposeClient(_ client: MIDIClientRef)
    func sources() -> [MIDIEndpointRef]
    func entity(for source: MIDIEndpointRef) -> MIDIEntityRef?
    func device(for entity: MIDIEntityRef) -> MIDIDeviceRef?
    func string(_ property: Property, on object: MIDIObjectRef) -> String?
    func isOnline(_ object: MIDIObjectRef) -> Bool
    func createPort(_ client: MIDIClientRef, _ read: @escaping MIDIReadBlock) -> MIDIPortRef?
    func connect(_ port: MIDIPortRef, _ source: MIDIEndpointRef) -> Bool
    func disconnect(_ port: MIDIPortRef, _ source: MIDIEndpointRef)
    func disposePort(_ port: MIDIPortRef)
  }

  private struct Source: Equatable {
    let endpoint: MIDIEndpointRef
    let entity: MIDIEntityRef
    let device: MIDIDeviceRef

    func owns(_ object: MIDIObjectRef) -> Bool {
      object == endpoint || object == entity || object == device
    }
  }

  // CoreMIDI may deliver notifications off Main. This lock covers only the
  // topology epoch and immediate inbox cutoff; never call CoreMIDI under it.
  private final class Fence {
    private let lock = NSLock()
    private weak var control: FLX4TransportControl?
    private var listening = false
    private var revision = UUID()
    private var active: (Source, UUID)?

    init(_ control: FLX4TransportControl) { self.control = control }

    func start() -> UUID {
      lock.lock()
      defer { lock.unlock() }
      listening = true
      return revision
    }

    func stop() {
      lock.lock()
      defer { lock.unlock() }
      listening = false
      revoke()
    }

    func topology(_ change: Topology) -> UUID? {
      lock.lock()
      defer { lock.unlock() }
      guard listening else { return nil }
      let type: MIDIObjectType
      let changed: MIDIObjectRef?
      switch change {
      case .added(let added): (type, changed) = (added, nil)
      case .identityChanged(let object, let modified): (type, changed) = (modified, object)
      case .removed(let object, let removed): (type, changed) = (removed, object)
      }
      guard type == .source || type == .entity || type == .device else { return nil }
      // Cut a known change to the incumbent on this callback. Foreign events
      // must also invalidate any unfinished scan, without cutting live input.
      if let changed, active?.0.owns(changed) == true { revokeBinding() }
      revision = UUID()
      return revision
    }

    func isCurrent(_ expected: UUID) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      return listening && expected == revision
    }

    func needsRebind(to source: Source?, at expected: UUID) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      guard listening, expected == revision else { return false }
      if let (incumbent, _) = active, incumbent == source { return false }
      // The previously unique owner disappeared or another qualified source
      // made it ambiguous. Cut its packets before disconnecting the port.
      revokeBinding()
      return true
    }

    func publish(_ source: Source, _ token: UUID, at expected: UUID) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      guard listening, expected == revision, let control else { return false }
      active = (source, token)
      control.setBindingFromAppKit(token)
      return true
    }

    private func revoke() {
      revokeBinding()
      revision = UUID()
    }

    private func revokeBinding() {
      if let (_, token) = active { control?.invalidateInput(token) }
      active = nil
    }
  }

  private let control: FLX4TransportControl
  private let ops: EndpointOperations
  private let clock: () -> MIDITimeStamp
  private let fence: Fence
  private var client: MIDIClientRef?
  private var port: (MIDIPortRef, Source)?
  private var foreground: Bool?

  convenience init(control: FLX4TransportControl) {
    self.init(control: control, ops: SystemEndpoints())
  }

  init(control: FLX4TransportControl, ops: EndpointOperations,
       clock: @escaping () -> MIDITimeStamp = mach_absolute_time) {
    self.control = control
    self.ops = ops
    self.clock = clock
    fence = Fence(control)
  }

  func start(foreground active: Bool) {
    dispatchPrecondition(condition: .onQueue(.main))
    setForeground(active)
    let revision = fence.start()
    if client == nil {
      client = ops.createClient { [fence, weak self] change in
        guard let revision = fence.topology(change) else { return }
        DispatchQueue.main.async { [weak self] in self?.reconcile(revision) }
      }
    }
    reconcile(revision)
  }

  func setForeground(_ active: Bool) {
    dispatchPrecondition(condition: .onQueue(.main))
    guard foreground != active else { return }
    foreground = active
    control.setForegroundAsync(active)
  }

  func stop() {
    dispatchPrecondition(condition: .onQueue(.main))
    fence.stop()
    setForeground(false)
    closePort()
    // MIDIClientDispose of the last client can make future creates fail for
    // this process. Keep it across relisten, unplug, and foreground changes.
  }

  deinit {
    stop()
    if let client { ops.disposeClient(client) }
  }

  private func closePort() {
    guard let (port, source) = port else { return }
    self.port = nil
    control.setBindingFromAppKit(nil)
    ops.disconnect(port, source.endpoint)
    ops.disposePort(port)
  }

  private func reconcile(_ revision: UUID) {
    guard fence.isCurrent(revision), let client else { return }
    let candidate = uniqueSource()
    guard fence.needsRebind(to: candidate, at: revision) else { return }
    closePort()
    guard let source = candidate, fence.isCurrent(revision) else { return }
    let token = UUID()
    let openedAt = clock()
    guard let port = ops.createPort(client, { [weak control] packets, _ in
      // Decode on the CoreMIDI callback while packet memory is borrowed. There
      // is no Flutter consumer for discrete controls/raw MIDI in this Runner.
      _ = control?.capture(packets, binding: token, openedAt: openedAt, projectRaw: false)
    }) else { return }
    guard ops.connect(port, source.endpoint) else { ops.disposePort(port); return }
    self.port = (port, source)
    if !fence.publish(source, token, at: revision) { closePort() }
  }

  private func uniqueSource() -> Source? {
    let name = "DDJ-FLX4"
    var match: Source?
    for endpoint in ops.sources() {
      guard ops.string(.name, on: endpoint) == name,
        ops.string(.displayName, on: endpoint) == name,
        let entity = ops.entity(for: endpoint), let device = ops.device(for: entity),
        ops.string(.name, on: entity) == name, ops.string(.name, on: device) == name,
        ops.string(.model, on: device) == name,
        ops.string(.manufacturer, on: device) == "AlphaTheta Corporation",
        ops.string(.driverOwner, on: device) == "com.apple.AppleMIDIUSBDriver",
        ops.isOnline(endpoint), ops.isOnline(entity), ops.isOnline(device) else { continue }
      guard match == nil else { return nil }
      match = Source(endpoint: endpoint, entity: entity, device: device)
    }
    return match
  }

  private struct SystemEndpoints: EndpointOperations {
    func createClient(_ notify: @escaping (Topology) -> Void) -> MIDIClientRef? {
      var client = MIDIClientRef()
      guard MIDIClientCreateWithBlock("SoundQ FLX4" as CFString, &client, { message in
        // The notification pointer belongs to CoreMIDI; copy only what the
        // fence uses, on this callback. SetupChanged duplicates these messages.
        switch message.pointee.messageID {
        case .msgObjectAdded, .msgObjectRemoved:
          guard message.pointee.messageSize >= MemoryLayout<MIDIObjectAddRemoveNotification>.size else { return }
          let detail = UnsafeRawPointer(message).assumingMemoryBound(to: MIDIObjectAddRemoveNotification.self).pointee
          notify(detail.messageID == .msgObjectAdded ? .added(detail.childType) : .removed(detail.child, detail.childType))
        case .msgPropertyChanged:
          guard message.pointee.messageSize >= MemoryLayout<MIDIObjectPropertyChangeNotification>.size else { return }
          let detail = UnsafeRawPointer(message).assumingMemoryBound(to: MIDIObjectPropertyChangeNotification.self).pointee
          let name = detail.propertyName.takeUnretainedValue()
          if Property.allCases.contains(where: { CFEqual($0.key, name) }) {
            notify(.identityChanged(detail.object, detail.objectType))
          }
        default: break
        }
      }) == noErr, client != 0 else { return nil }
      return client
    }

    func disposeClient(_ client: MIDIClientRef) { MIDIClientDispose(client) }

    func sources() -> [MIDIEndpointRef] {
      (0..<MIDIGetNumberOfSources()).map(MIDIGetSource).filter { $0 != 0 }
    }

    func entity(for source: MIDIEndpointRef) -> MIDIEntityRef? {
      var entity = MIDIEntityRef()
      guard MIDIEndpointGetEntity(source, &entity) == noErr, entity != 0 else { return nil }
      return entity
    }

    func device(for entity: MIDIEntityRef) -> MIDIDeviceRef? {
      var device = MIDIDeviceRef()
      guard MIDIEntityGetDevice(entity, &device) == noErr, device != 0 else { return nil }
      return device
    }

    func string(_ property: Property, on object: MIDIObjectRef) -> String? {
      var value: Unmanaged<CFString>?
      guard MIDIObjectGetStringProperty(object, property.key, &value) == noErr else { return nil }
      return value?.takeRetainedValue() as String?
    }

    func isOnline(_ object: MIDIObjectRef) -> Bool {
      var offline: Int32 = 1
      return MIDIObjectGetIntegerProperty(object, kMIDIPropertyOffline, &offline) == noErr && offline == 0
    }

    func createPort(_ client: MIDIClientRef, _ read: @escaping MIDIReadBlock) -> MIDIPortRef? {
      var port = MIDIPortRef()
      // Runner supports 10.15. The only input codec we use is MIDIPacketList.
      guard MIDIInputPortCreateWithBlock(client, "SoundQ FLX4 Input" as CFString, &port, read) == noErr,
        port != 0 else { return nil }
      return port
    }

    func connect(_ port: MIDIPortRef, _ source: MIDIEndpointRef) -> Bool {
      MIDIPortConnectSource(port, source, nil) == noErr
    }
    func disconnect(_ port: MIDIPortRef, _ source: MIDIEndpointRef) { MIDIPortDisconnectSource(port, source) }
    func disposePort(_ port: MIDIPortRef) { MIDIPortDispose(port) }
  }
}

private extension FLX4MIDIInput.Property {
  var key: CFString {
    switch self {
    case .name: return kMIDIPropertyName
    case .displayName: return kMIDIPropertyDisplayName
    case .model: return kMIDIPropertyModel
    case .manufacturer: return kMIDIPropertyManufacturer
    case .driverOwner: return kMIDIPropertyDriverOwner
    case .offline: return kMIDIPropertyOffline
    }
  }
}
