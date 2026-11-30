// Compile the real Apple producer against SDK declarations, but supply every
// AudioObject/AudioUnit entrypoint here. No CoreAudio/AudioToolbox linkage.
#include "soundq_transport_device.h"
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Block.h>
#include <dispatch/dispatch.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <thread>
#include <vector>

namespace {
constexpr uint64_t owner = 37;
constexpr AudioObjectID stereo = 10, other = 11, flx = 20, clone = 21, stream = 30, phones = 31;
constexpr char uid[] = "fixture-only-flx4";
constexpr AudioObjectPropertyAddress address(AudioObjectPropertySelector s,
    AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
  return {s, scope, kAudioObjectPropertyElementMain};
}
constexpr auto inventory = address(kAudioHardwarePropertyDevices);
constexpr auto default_output = address(kAudioHardwarePropertyDefaultOutputDevice);
constexpr auto alive = address(kAudioDevicePropertyDeviceIsAlive);
constexpr auto physical = address(kAudioStreamPropertyPhysicalFormat);
constexpr auto logical = address(kAudioStreamPropertyVirtualFormat);
constexpr auto starting = address(kAudioStreamPropertyStartingChannel);
constexpr auto abnormal = address(kAudioDevicePropertyIOStoppedAbnormally);

bool equal(const AudioObjectPropertyAddress &a, const AudioObjectPropertyAddress &b) {
  return a.mSelector == b.mSelector && a.mScope == b.mScope && a.mElement == b.mElement;
}
struct Watch {
  AudioObjectID id;
  AudioObjectPropertyAddress property;
  dispatch_queue_t queue;
  AudioObjectPropertyListenerBlock block;
};
struct Unit {
  AudioDeviceID device = kAudioObjectUnknown;
  AudioStreamBasicDescription client{}, hardware{};
  std::array<SInt32, 4> map{};
  AURenderCallbackStruct callback{};
};
std::vector<Watch> watches, removals;
std::vector<AudioDeviceID> devices{stereo, flx};
AudioDeviceID default_device = stereo, translated = flx;
AudioStreamID first_stream = stream;
Float64 rate = 48000;
UInt32 flx_alive = 1;
AudioObjectPropertySelector changed_format = 0;
CFStringRef flx_uid = CFSTR("fixture-only-flx4");
AudioObjectID refused_object = kAudioObjectUnknown;
OSStatus refusal = noErr;
bool stream_vanished = false;
unsigned created = 0, binds = 0, started = 0, stopped = 0, uninitialized = 0, disposed = 0;
Unit *unit = nullptr;
std::atomic<unsigned> inventory_reads{0};
dispatch_semaphore_t read_entered = nullptr, allow_read = nullptr, close_entered = nullptr;
std::atomic<bool> hold_read{false};
thread_local bool closing = false;
bool stop_notifies = false;
unsigned reads_at_stop = 0;

void wait(dispatch_semaphore_t s) {
  assert(dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
}
void run_block(void *block) { reinterpret_cast<dispatch_block_t>(block)(); }
void drain(dispatch_queue_t q) { dispatch_sync_f(q, nullptr, [](void *) {}); }
AudioStreamBasicDescription pcm(UInt32 channels) {
  return {48000, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, channels * 4, 1,
          channels * 4, channels, 32, 0};
}
const Watch *find(AudioObjectID id, const AudioObjectPropertyAddress &a) {
  for (const auto &w : watches) if (w.id == id && equal(w.property, a)) return &w;
  return nullptr;
}
void post(const Watch &w) {
  const auto a = w.property;
  const auto block = w.block;
  dispatch_async(w.queue, ^{ block(1, &a); });
}
void notify(AudioObjectID id, const AudioObjectPropertyAddress &a) {
  if (const auto *w = find(id, a)) {
    post(*w);
    drain(w->queue);
  }
}
Watch copy(const Watch &w) {
  dispatch_retain(w.queue);
  return {w.id, w.property, w.queue, Block_copy(w.block)};
}
void release(const Watch &w) { Block_release(w.block); dispatch_release(w.queue); }
void purge() { for (const auto &w : watches) release(w); watches.clear(); }

template<class T> OSStatus get(const T &v, UInt32 *size, void *out) {
  if (*size < sizeof(T)) return kAudioHardwareBadPropertySizeError;
  std::memcpy(out, &v, sizeof(T));
  *size = sizeof(T);
  return noErr;
}
OSStatus string(CFStringRef s, UInt32 *size, void *out) {
  const auto result = get(s, size, out);
  if (result == noErr) CFRetain(s);
  return result;
}
}

// Fixture-only observation of the close fence; submission/draining uses real
// libdispatch (including its queue retention and Blocks copy/dispose helpers).
extern "C" void sq_test_dispatch_sync(dispatch_queue_t q, DISPATCH_NOESCAPE dispatch_block_t b) {
  if (closing && close_entered) dispatch_semaphore_signal(close_entered);
  dispatch_sync_f(q, b, run_block);
}

OSStatus AudioObjectGetPropertyDataSize(AudioObjectID id, const AudioObjectPropertyAddress *a,
    UInt32 qsize, const void *qualifier, UInt32 *size) {
  assert(id == kAudioObjectSystemObject && equal(*a, inventory) && !qsize && !qualifier);
  ++inventory_reads;
  if (hold_read.exchange(false)) {
    dispatch_semaphore_signal(read_entered);
    wait(allow_read);
  }
  *size = static_cast<UInt32>(devices.size() * sizeof(AudioDeviceID));
  return noErr;
}
OSStatus AudioObjectGetPropertyData(AudioObjectID id, const AudioObjectPropertyAddress *a,
    UInt32 qsize, const void *qualifier, UInt32 *size, void *out) {
  if (id == kAudioObjectSystemObject) {
    if (equal(*a, inventory)) {
      assert(!qsize && !qualifier && *size == devices.size() * sizeof(AudioDeviceID));
      std::memcpy(out, devices.data(), *size);
      return noErr;
    }
    if (equal(*a, default_output)) return get(default_device, size, out);
    assert(equal(*a, address(kAudioHardwarePropertyTranslateUIDToDevice)) && qsize == sizeof(CFStringRef));
    assert(CFEqual(*static_cast<CFStringRef const *>(qualifier), CFSTR("fixture-only-flx4")));
    return get(translated, size, out);
  }
  assert(!qsize && !qualifier);
  if (a->mSelector == kAudioDevicePropertyDeviceUID) {
    switch (id) {
      case flx: return string(flx_uid, size, out);
      case clone: return string(CFSTR("fixture-only-flx4"), size, out);
      case other: return string(CFSTR("fixture-only-other"), size, out);
      case stereo: return string(CFSTR("fixture-only-stereo"), size, out);
      default: return kAudioHardwareBadObjectError;
    }
  }
  if (id == flx) {
    switch (a->mSelector) {
      case kAudioDevicePropertyDeviceIsAlive: return get(flx_alive, size, out);
      case kAudioDevicePropertyTransportType: return get(UInt32{kAudioDeviceTransportTypeUSB}, size, out);
      case kAudioObjectPropertyModelName: return string(CFSTR("DDJ-FLX4"), size, out);
      case kAudioDevicePropertyNominalSampleRate: return get(rate, size, out);
      case kAudioDevicePropertyPreferredChannelsForStereo: return get(std::array<UInt32, 2>{1, 2}, size, out);
      case kAudioDevicePropertyStreams: return get(std::array<AudioStreamID, 2>{first_stream, phones}, size, out);
      case kAudioDevicePropertyStreamConfiguration: {
        AudioBuffer b{2, 0, nullptr};
        struct Buffers { UInt32 count; AudioBuffer data[2]; } buffers{2, {b, b}};
        static_assert(offsetof(Buffers, data) == offsetof(AudioBufferList, mBuffers));
        return get(buffers, size, out);
      }
    }
  }
  if (id == stream || id == phones || id == first_stream) {
    if (id == phones && stream_vanished) return kAudioHardwareBadObjectError;
    if (equal(*a, starting)) return get(UInt32{id == phones ? 3u : 1u}, size, out);
    auto format = pcm(2);
    assert(equal(*a, physical) || equal(*a, logical));
    if (id == phones && a->mSelector == changed_format) format.mFormatFlags ^= kAudioFormatFlagIsPacked;
    return get(format, size, out);
  }
  assert(false && "unhandled HAL property read");
  return kAudioHardwareUnknownPropertyError;
}
Boolean AudioObjectHasProperty(AudioObjectID id, const AudioObjectPropertyAddress *) { return id == flx; }
OSStatus AudioObjectAddPropertyListenerBlock(AudioObjectID id, const AudioObjectPropertyAddress *a,
    dispatch_queue_t queue, AudioObjectPropertyListenerBlock block) {
  assert(queue && block && !find(id, *a));
  watches.push_back(copy({id, *a, queue, block}));
  return noErr;
}
OSStatus AudioObjectRemovePropertyListenerBlock(AudioObjectID id, const AudioObjectPropertyAddress *a,
    dispatch_queue_t queue, AudioObjectPropertyListenerBlock block) {
  const auto *w = find(id, *a);
  assert(w && w->queue == queue && w->block == block);
  removals.push_back(*w);
  // Deliberately keep the API-owned queue and block on refusals, including
  // invalid-object. We do not assume HAL releases them for that result.
  if (id == refused_object && refusal != noErr) return refusal;
  if (id == phones && stream_vanished) return kAudioHardwareBadObjectError;
  release(*w);
  watches.erase(watches.begin() + (w - watches.data()));
  return noErr;
}

AudioComponent AudioComponentFindNext(AudioComponent prev, const AudioComponentDescription *d) {
  assert(!prev && d->componentType == kAudioUnitType_Output && d->componentSubType == kAudioUnitSubType_HALOutput);
  return reinterpret_cast<AudioComponent>(&created);
}
OSStatus AudioComponentInstanceNew(AudioComponent component, AudioComponentInstance *out) {
  assert(component == reinterpret_cast<AudioComponent>(&created) && !unit);
  ++created;
  unit = new Unit;
  *out = reinterpret_cast<AudioUnit>(unit);
  return noErr;
}
OSStatus AudioUnitSetProperty(AudioUnit au, AudioUnitPropertyID id, AudioUnitScope scope,
    AudioUnitElement element, const void *in, UInt32 size) {
  assert(au == reinterpret_cast<AudioUnit>(unit));
  switch (id) {
    case kAudioOutputUnitProperty_EnableIO:
      assert(size == sizeof(UInt32) && ((scope == kAudioUnitScope_Output && element == 0) ||
          (scope == kAudioUnitScope_Input && element == 1)));
      return noErr;
    case kAudioOutputUnitProperty_CurrentDevice:
      assert(scope == kAudioUnitScope_Global && element == 0 && size == sizeof(unit->device));
      ++binds;
      std::memcpy(&unit->device, in, size);
      return noErr;
    case kAudioUnitProperty_StreamFormat:
      assert(scope == kAudioUnitScope_Input && element == 0 && size == sizeof(unit->client));
      std::memcpy(&unit->client, in, size);
      unit->hardware = pcm(unit->client.mChannelsPerFrame);
      return noErr;
    case kAudioOutputUnitProperty_ChannelMap:
      assert(scope == kAudioUnitScope_Output && element == 0 && size == sizeof(unit->map));
      std::memcpy(unit->map.data(), in, size);
      return noErr;
    case kAudioUnitProperty_SetRenderCallback:
      assert(scope == kAudioUnitScope_Input && element == 0 && size == sizeof(unit->callback));
      std::memcpy(&unit->callback, in, size);
      return noErr;
  }
  assert(false && "unhandled AudioUnit property write");
  return kAudio_ParamError;
}
OSStatus AudioUnitGetProperty(AudioUnit au, AudioUnitPropertyID id, AudioUnitScope scope,
    AudioUnitElement element, void *out, UInt32 *size) {
  assert(au == reinterpret_cast<AudioUnit>(unit) && element == 0);
  if (id == kAudioOutputUnitProperty_CurrentDevice && scope == kAudioUnitScope_Global)
    return get(unit->device, size, out);
  if (id == kAudioUnitProperty_StreamFormat)
    return get(scope == kAudioUnitScope_Input ? unit->client : unit->hardware, size, out);
  assert(id == kAudioOutputUnitProperty_ChannelMap && scope == kAudioUnitScope_Output);
  return get(unit->map, size, out);
}
OSStatus AudioUnitInitialize(AudioUnit au) { assert(au == reinterpret_cast<AudioUnit>(unit)); return noErr; }
OSStatus AudioUnitUninitialize(AudioUnit au) {
  assert(au == reinterpret_cast<AudioUnit>(unit)); ++uninitialized; return noErr;
}
OSStatus AudioOutputUnitStart(AudioUnit au) {
  assert(au == reinterpret_cast<AudioUnit>(unit)); ++started; return noErr;
}
OSStatus AudioOutputUnitStop(AudioUnit au) {
  assert(au == reinterpret_cast<AudioUnit>(unit));
  ++stopped;
  reads_at_stop = inventory_reads;
  if (stop_notifies) {
    notify(kAudioObjectSystemObject, inventory);
    notify(flx, abnormal);
  }
  return noErr;
}
OSStatus AudioComponentInstanceDispose(AudioComponentInstance au) {
  assert(au == reinterpret_cast<AudioUnit>(unit));
  ++disposed;
  delete unit;
  unit = nullptr;
  return noErr;
}

namespace {
struct Host {
  sq_transport_device *h = nullptr;
  uint64_t epoch = 0;
  explicit Host(bool explicit_route = true) {
    assert(sq_transport_create(owner, 48000, 8, &h) == SQ_TRANSPORT_OK);
    sq_transport_snapshot_v2 snapshot{};
    assert(sq_transport_poll_v2(h, owner, &snapshot) == SQ_TRANSPORT_OK);
    epoch = snapshot.slots[0].transport.output_stream_epoch;
    assert(epoch);
    if (explicit_route) {
      assert(sq_transport_open_headphones_v1(h, owner, uid) == SQ_TRANSPORT_OK);
      assert(unit->device == flx && unit->client.mChannelsPerFrame == 4);
      assert((unit->map == std::array<SInt32, 4>{0, 1, 2, 3}));
      route(SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34);
    } else {
      assert(sq_transport_open_paused(h, owner) == SQ_TRANSPORT_OK);
      assert(unit->device == default_device && unit->client.mChannelsPerFrame == 2);
      route(SQ_TRANSPORT_ROUTE_STEREO);
    }
  }
  void route(uint32_t layout) const {
    sq_transport_route_state_v1 out{99, 99, 99};
    assert(sq_transport_route_read_v1(h, owner, &out) == SQ_TRANSPORT_OK);
    assert(out.layout == layout && out.output_stream_epoch == (layout ? epoch : 0) && !out.reserved);
  }
  void start() { assert(sq_transport_start_output(h, owner) == SQ_TRANSPORT_OK); }
  void no_reopen() {
    assert(sq_transport_start_output(h, owner) == SQ_TRANSPORT_DEVICE_ERROR);
    assert(sq_transport_open_paused(h, owner) == SQ_TRANSPORT_DEVICE_ERROR);
    assert(sq_transport_open_headphones_v1(h, owner, uid) == SQ_TRANSPORT_DEVICE_ERROR);
    assert(created == 1 && binds == 1);
    route(SQ_TRANSPORT_ROUTE_NONE);
  }
  sq_transport_close_outcome_v1 close(sq_device_result diagnostic) {
    sq_transport_close_outcome_v1 out{};
    assert(sq_transport_close_v1(&h, owner, epoch, &out) == SQ_TRANSPORT_OK && !h);
    assert(out.drained && out.device_result == static_cast<uint32_t>(diagnostic));
    return out;
  }
};

void stereo_default() {
  Host first(false);
  first.start();
  devices.push_back(other);
  notify(kAudioObjectSystemObject, inventory);
  first.route(SQ_TRANSPORT_ROUTE_STEREO);
  default_device = other;
  notify(kAudioObjectSystemObject, default_output);
  first.no_reopen();
  first.close(SQ_DEVICE_DISCONNECTED);
  Host second(false);
  second.start();
  notify(other, alive);
  second.route(SQ_TRANSPORT_ROUTE_NONE);
  second.close(SQ_DEVICE_DISCONNECTED);
  assert(created == 2 && binds == 2 && started == 2 && disposed == 2 && watches.empty());
}
void explicit_default() {
  Host h;
  h.start();
  default_device = other;
  notify(kAudioObjectSystemObject, default_output);
  h.route(SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34);
  assert(!find(kAudioObjectSystemObject, default_output));
  assert(created == 1 && binds == 1 && started == 1 && unit->device == flx);
  h.close(SQ_DEVICE_OK);
  assert(watches.empty() && disposed == 1);
}
void explicit_inventory() {
  Host h;
  const auto before = inventory_reads.load();
  devices = {other, flx, stereo};
  notify(kAudioObjectSystemObject, inventory);
  h.route(SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34);
  assert(inventory_reads == before + 1);
  h.start();
  devices = {flx, stereo};
  notify(kAudioObjectSystemObject, inventory);
  h.route(SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34);
  assert(inventory_reads == before + 3 && created == 1 && binds == 1 && started == 1 && unit->device == flx);
  h.close(SQ_DEVICE_OK);
  assert(watches.empty());
}
void latch(const char *name) {
  Host h;
  h.start();
  if (!std::strcmp(name, "alive")) {
    flx_alive = 0;
    notify(flx, alive);
  } else if (!std::strcmp(name, "abnormal")) {
    notify(flx, abnormal); // I/O loss need not change readable format/UID.
  } else if (!std::strcmp(name, "stream_notice")) {
    changed_format = physical.mSelector;
    notify(phones, physical);
  } else {
    if (!std::strcmp(name, "uid")) flx_uid = CFSTR("fixture-only-changed");
    else if (!std::strcmp(name, "gone")) devices = {stereo};
    else if (!std::strcmp(name, "duplicate")) devices.push_back(clone);
    else if (!std::strcmp(name, "translated")) translated = clone;
    else if (!std::strcmp(name, "stream")) first_stream = 40;
    else if (!std::strcmp(name, "rate")) rate = 44100;
    else if (!std::strcmp(name, "physical")) changed_format = physical.mSelector;
    else if (!std::strcmp(name, "virtual")) changed_format = logical.mSelector;
    else if (!std::strcmp(name, "client")) unit->client.mFramesPerPacket = 7;
    else if (!std::strcmp(name, "hardware")) unit->hardware.mBitsPerChannel = 24;
    else if (!std::strcmp(name, "binding")) unit->device = stereo;
    else if (!std::strcmp(name, "map")) std::swap(unit->map[1], unit->map[2]);
    else assert(false && "unknown route mutation");
    notify(kAudioObjectSystemObject, inventory);
  }
  h.no_reopen();
  h.close(SQ_DEVICE_DISCONNECTED);
  assert(watches.empty() && disposed == 1);
}
void changed_before_start() {
  Host h;
  // No callback has announced the change: Start must recheck the pinned
  // format itself, before allowing AudioOutputUnitStart.
  changed_format = logical.mSelector;
  h.no_reopen();
  assert(started == 0);
  assert(h.close(SQ_DEVICE_DISCONNECTED).native_error == kAudio_ParamError);
  assert(watches.empty());
}
void close_refusal(AudioObjectID object, OSStatus status) {
  Host h;
  h.start();
  const auto *w = find(phones, physical);
  assert(w);
  const auto old = copy(*w);
  const auto total = watches.size();
  refused_object = object;
  refusal = status;
  sq_transport_close_outcome_v1 out{};
  out.drained = 99;
  const auto *exact = h.h;
  assert(sq_transport_close_v1(&h.h, owner, h.epoch, &out) == SQ_TRANSPORT_DEVICE_ERROR);
  assert(h.h == exact && !out.drained && stopped == 1 && uninitialized == 1 && disposed == 0);
  h.route(SQ_TRANSPORT_ROUTE_NONE);
  assert(!removals.empty() && removals.back().id == object);
  const auto tried = removals.size();
  post(old);
  drain(old.queue);
  refusal = noErr;
  assert(h.close(SQ_DEVICE_CLOSE_FAILED).native_error == status);
  assert(stopped == 1 && uninitialized == 1 && disposed == 1 && watches.empty() && removals.size() == total + 1);
  assert(removals[tried].id == removals[tried - 1].id && equal(removals[tried].property, removals[tried - 1].property));
  post(old);
  drain(old.queue);
  release(old);
}
void vanished() {
  Host h;
  h.start();
  const auto old_inventory = copy(*find(kAudioObjectSystemObject, inventory));
  stream_vanished = true;
  notify(kAudioObjectSystemObject, inventory);
  h.no_reopen();
  const auto total = watches.size();
  assert(h.close(SQ_DEVICE_DISCONNECTED).native_error == 0);
  assert(stopped == 1 && uninitialized == 1 && disposed == 1 && removals.size() == total);
  assert(watches.size() == 3);
  for (const auto &w : watches) assert(w.id == phones);
  const auto late_invalid_watch = copy(*find(phones, physical));
  stream_vanished = false;
  // A successor with reused object IDs must not inherit either old callback.
  // Keep the old API-owned references separately, as a real HAL may do.
  auto retired = std::move(watches);
  watches.clear();
  Host successor;
  successor.start();
  const auto before = inventory_reads.load();
  post(old_inventory);
  post(late_invalid_watch);
  drain(old_inventory.queue);
  assert(inventory_reads == before);
  successor.route(SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34);
  successor.close(SQ_DEVICE_OK);
  assert(watches.empty() && disposed == 2);
  release(old_inventory);
  release(late_invalid_watch);
  for (const auto &w : retired) release(w);
}
void mixed_retirement() {
  Host h;
  h.start();
  const auto total = watches.size();
  stream_vanished = true;
  refused_object = kAudioObjectSystemObject;
  refusal = kAudioHardwareIllegalOperationError;
  auto *exact = h.h;
  sq_transport_close_outcome_v1 out{};
  assert(sq_transport_close_v1(&h.h, owner, h.epoch, &out) == SQ_TRANSPORT_DEVICE_ERROR);
  assert(h.h == exact && !out.drained && !disposed && stopped == 1 && uninitialized == 1);
  assert(removals.back().id == kAudioObjectSystemObject);
  const auto attempted = removals.size();
  assert(std::count_if(removals.begin(), removals.end(), [](const Watch &w) { return w.id == phones; }) == 3);
  h.route(SQ_TRANSPORT_ROUTE_NONE);
  refusal = noErr;
  assert(h.close(SQ_DEVICE_CLOSE_FAILED).native_error == kAudioHardwareIllegalOperationError);
  assert(removals[attempted].id == kAudioObjectSystemObject && removals.size() == total + 1);
  assert(stopped == 1 && uninitialized == 1 && disposed == 1 && watches.size() == 3);
  for (const auto &w : watches) assert(w.id == phones);
}
void close_queue() {
  Host h;
  h.start();
  const auto old = copy(*find(kAudioObjectSystemObject, inventory));
  const auto before = inventory_reads.load();
  read_entered = dispatch_semaphore_create(0);
  allow_read = dispatch_semaphore_create(0);
  close_entered = dispatch_semaphore_create(0);
  hold_read = true;
  stop_notifies = true;
  post(old);
  // The predecessor has no validation read: timeout here is a test failure,
  // not an asserted reproduction of the original refusal finding.
  wait(read_entered);
  post(old);
  std::thread closer([&] { closing = true; h.close(SQ_DEVICE_OK); });
  wait(close_entered); // an entered revalidation and one enqueued precede this close fence
  dispatch_semaphore_signal(allow_read);
  closer.join();
  assert(reads_at_stop == before + 2 && inventory_reads == before + 2);
  assert(stopped == 1 && uninitialized == 1 && disposed == 1 && watches.empty());
  post(old);
  drain(old.queue);
  assert(inventory_reads == before + 2);
  release(old);
  dispatch_release(read_entered);
  dispatch_release(allow_read);
  dispatch_release(close_entered);
}
}
int main(int argc, char **argv) {
  assert(argc == 2);
  const auto *name = argv[1];
  if (!std::strcmp(name, "stereo_default")) stereo_default();
  else if (!std::strcmp(name, "explicit_default")) explicit_default();
  else if (!std::strcmp(name, "explicit_inventory")) explicit_inventory();
  else if (!std::strcmp(name, "changed_before_start")) changed_before_start();
  else if (!std::strcmp(name, "vanished")) vanished();
  else if (!std::strcmp(name, "mixed_retirement")) mixed_retirement();
  else if (!std::strcmp(name, "close_refusal")) close_refusal(phones, kAudioHardwareIllegalOperationError);
  else if (!std::strcmp(name, "close_system_invalid")) close_refusal(kAudioObjectSystemObject, kAudioHardwareBadObjectError);
  else if (!std::strcmp(name, "close_queue")) close_queue();
  else latch(name);
  purge();
  std::printf("apple_route_lifetime %s: PASS\n", name);
}
