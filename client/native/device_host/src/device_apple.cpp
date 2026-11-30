#include "device_internal.h"
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Block.h>
#include <dispatch/dispatch.h>
#include <array>
#include <cstddef>
#include <cstring>
#include <memory>
#include <new>

namespace {
constexpr AudioObjectPropertyAddress property(AudioObjectPropertySelector selector,
    AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
  return {selector, scope, kAudioObjectPropertyElementMain};
}
// CoreAudio can retain a copied block even when its watched object is gone.
// The block owns this indirection, not the host. Only the serial route queue
// may dereference or revoke the target after listener registration begins.
struct RouteTarget { sq_device *device; };
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
struct StreamRoute {
  AudioStreamID id = kAudioObjectUnknown;
  AudioStreamBasicDescription physical{}, logical{};
};
#endif
struct Apple {
  AudioUnit unit = nullptr;
  AudioDeviceID device = kAudioObjectUnknown;
  bool initialized = false;
  dispatch_queue_t route_queue = nullptr;
  std::shared_ptr<RouteTarget> route_target;
  AudioObjectPropertyListenerBlock listener = nullptr;
  struct Watch {
    AudioObjectID object;
    AudioObjectPropertyAddress address;
    AudioObjectPropertyListenerBlock listener;
  };
  std::array<Watch, 16> watches{};
  size_t watching = 0;
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  CFStringRef uid = nullptr;
  std::array<StreamRoute, 2> streams{};
  AudioStreamBasicDescription client_format{}, hardware_format{};
  AudioObjectPropertyListenerBlock inventory_listener = nullptr;
#endif
};
constexpr auto alive_address = property(kAudioDevicePropertyDeviceIsAlive);
constexpr auto default_address = property(kAudioHardwarePropertyDefaultOutputDevice);
OSStatus output(void *context, AudioUnitRenderActionFlags *, const AudioTimeStamp *,
                UInt32, UInt32 frames, AudioBufferList *buffers) {
  auto *d = static_cast<sq_device *>(context);
  if (!buffers || buffers->mNumberBuffers != 1) {
    if (buffers) for (UInt32 i = 0; i < buffers->mNumberBuffers; ++i)
      if (buffers->mBuffers[i].mData)
        std::memset(buffers->mBuffers[i].mData, 0, buffers->mBuffers[i].mDataByteSize);
    d->render.fail(SQ_DEVICE_CALLBACK_FAILED);
    return kAudio_ParamError;
  }
  const auto &b = buffers->mBuffers[0];
  return d->render.output_interleaved(b.mData, frames, b.mNumberChannels, b.mDataByteSize)
      ? noErr : kAudio_ParamError;
}
sq_device_result fail(sq_device *d, sq_device_result result, OSStatus status) {
  d->render.fail(result, status); return result;
}

OSStatus watch(Apple &p, AudioObjectID object, const AudioObjectPropertyAddress &address,
               AudioObjectPropertyListenerBlock listener = nullptr) {
  if (p.watching == p.watches.size()) return kAudio_ParamError;
  if (!listener) listener = p.listener;
  const auto status = AudioObjectAddPropertyListenerBlock(object, &address, p.route_queue, listener);
  if (status == noErr) p.watches[p.watching++] = {object, address, listener};
  return status;
}

#ifdef SQ_DEVICE_SIGNED_TRANSPORT
constexpr auto devices_address = property(kAudioHardwarePropertyDevices);
constexpr auto stream_config = property(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput);
constexpr auto stream_list = property(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput);
constexpr auto stream_start = property(kAudioStreamPropertyStartingChannel);
constexpr auto stream_physical = property(kAudioStreamPropertyPhysicalFormat);
constexpr auto stream_virtual = property(kAudioStreamPropertyVirtualFormat);
constexpr auto nominal_rate = property(kAudioDevicePropertyNominalSampleRate);
constexpr auto preferred_stereo = property(kAudioDevicePropertyPreferredChannelsForStereo, kAudioDevicePropertyScopeOutput);
constexpr SInt32 discrete_map[]{0, 1, 2, 3};

template<class T> bool read(AudioObjectID id, const AudioObjectPropertyAddress &address, T &value) {
  UInt32 size = sizeof(value);
  return AudioObjectGetPropertyData(id, &address, 0, nullptr, &size, &value) == noErr && size == sizeof(value);
}
template<class T> bool read_unit(AudioUnit unit, AudioUnitPropertyID prop, AudioUnitScope scope, T &value) {
  UInt32 size = sizeof(value);
  return AudioUnitGetProperty(unit, prop, scope, 0, &value, &size) == noErr && size == sizeof(value);
}
bool matches_string(AudioObjectID device, AudioObjectPropertySelector selector, CFStringRef expected, bool &matches) {
  CFStringRef value = nullptr;
  const bool read_ok = read(device, property(selector), value) && value;
  if (read_ok) matches = CFStringCompare(value, expected, 0) == kCFCompareEqualTo;
  if (value) CFRelease(value);
  return read_ok;
}
// Device UID translation alone cannot witness ambiguity. Require one exact
// CoreAudio UID in a complete inventory, and agreement with its resolver.
bool resolve(CFStringRef uid, AudioDeviceID &selected) {
  std::array<AudioDeviceID, 256> devices{};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devices_address, 0, nullptr, &size) != noErr ||
      !size || size > sizeof(devices) || size % sizeof(AudioDeviceID)) return false;
  const auto expected_size = size;
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devices_address, 0, nullptr, &size, devices.data()) != noErr ||
      size != expected_size) return false;
  selected = kAudioObjectUnknown;
  for (size_t i = 0; i < size / sizeof(AudioDeviceID); ++i) {
    bool match = false;
    if (!matches_string(devices[i], kAudioDevicePropertyDeviceUID, uid, match)) return false;
    if (!match) continue;
    if (selected != kAudioObjectUnknown) return false;
    selected = devices[i];
  }
  const auto address = property(kAudioHardwarePropertyTranslateUIDToDevice);
  AudioDeviceID translated = kAudioObjectUnknown;
  size = sizeof(translated);
  return selected != kAudioObjectUnknown &&
      AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, sizeof(uid), &uid, &size, &translated) == noErr &&
      size == sizeof(translated) && translated == selected;
}

bool inspect(AudioDeviceID id, uint32_t rate, std::array<StreamRoute, 2> &route) {
  sq_host::HeadphoneEndpoint info{};
  UInt32 alive = 0, transport = 0, stereo[2]{};
  if (!read(id, alive_address, alive) || !read(id, property(kAudioDevicePropertyTransportType), transport) ||
      !matches_string(id, kAudioObjectPropertyModelName, CFSTR("DDJ-FLX4"), info.flx4_model) ||
      !read(id, nominal_rate, info.nominal_rate) || info.nominal_rate != rate) return false;
  // CoreAudio's system stereo-to-mono setting targets this preferred pair.
  // Do not admit a layout in which that pair can span master and headphones.
  if (!read(id, preferred_stereo, stereo) || stereo[0] != 1 || stereo[1] != 2) return false;
  info.uid_matches = 1; // resolve supplied the unique identity
  info.alive = alive == 1;
  info.usb = transport == kAudioDeviceTransportTypeUSB;

  std::array<AudioStreamID, 2> streams{};
  UInt32 size = sizeof(streams);
  if (AudioObjectGetPropertyData(id, &stream_list, 0, nullptr, &size, streams.data()) != noErr ||
      (size != sizeof(AudioStreamID) && size != sizeof(streams))) return false;
  const auto count = size / sizeof(AudioStreamID);
  constexpr auto header = offsetof(AudioBufferList, mBuffers);
  alignas(AudioBufferList) std::array<unsigned char, header + 2 * sizeof(AudioBuffer)> config{};
  size = config.size();
  if (AudioObjectGetPropertyData(id, &stream_config, 0, nullptr, &size, config.data()) != noErr ||
      size != header + count * sizeof(AudioBuffer)) return false;
  UInt32 buffers = 0;
  std::memcpy(&buffers, config.data(), sizeof(buffers));
  if (buffers != count) return false;
  for (size_t i = 0; i < count; ++i) {
    AudioBuffer b{};
    std::memcpy(&b, config.data() + header + i * sizeof(b), sizeof(b));
    UInt32 first = 0;
    AudioStreamBasicDescription physical{}, logical{};
    if (b.mNumberChannels != 4 / count || streams[i] == kAudioObjectUnknown ||
        !read(streams[i], stream_start, first) || first != info.channels + 1 ||
        !read(streams[i], stream_physical, physical) || !read(streams[i], stream_virtual, logical) ||
        physical.mFormatID != kAudioFormatLinearPCM || logical.mFormatID != kAudioFormatLinearPCM ||
        physical.mChannelsPerFrame != b.mNumberChannels || logical.mChannelsPerFrame != b.mNumberChannels) return false;
    route[i] = {streams[i], physical, logical};
    info.channels += b.mNumberChannels;
  }
  return info.qualifies(rate);
}

bool same_format(const AudioStreamBasicDescription &a, const AudioStreamBasicDescription &b) {
  return a.mSampleRate == b.mSampleRate && a.mFormatID == b.mFormatID && a.mFormatFlags == b.mFormatFlags &&
      a.mChannelsPerFrame == b.mChannelsPerFrame && a.mBytesPerFrame == b.mBytesPerFrame &&
      a.mBytesPerPacket == b.mBytesPerPacket && a.mFramesPerPacket == b.mFramesPerPacket &&
      a.mBitsPerChannel == b.mBitsPerChannel;
}

bool same_stream(const StreamRoute &a, const StreamRoute &b) {
  return a.id == b.id && same_format(a.physical, b.physical) && same_format(a.logical, b.logical);
}

bool verify_route(const Apple &p) {
  const auto &client = p.client_format;
  AudioDeviceID selected = kAudioObjectUnknown, bound = kAudioObjectUnknown;
  std::array<StreamRoute, 2> streams{};
  AudioStreamBasicDescription actual{}, hardware{};
  SInt32 map[4]{};
  return resolve(p.uid, selected) && selected == p.device &&
      inspect(selected, static_cast<uint32_t>(client.mSampleRate), streams) &&
      same_stream(streams[0], p.streams[0]) && same_stream(streams[1], p.streams[1]) &&
      read_unit(p.unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, bound) && bound == selected &&
      read_unit(p.unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, actual) && same_format(actual, client) &&
      read_unit(p.unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, hardware) &&
      same_format(hardware, p.hardware_format) &&
      read_unit(p.unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, map) &&
      std::memcmp(map, discrete_map, sizeof(map)) == 0;
}

bool verify_route_on_queue(const Apple &p) {
  const auto *platform = &p;
  __block bool valid = false;
  dispatch_sync(p.route_queue, ^{ valid = verify_route(*platform); });
  return valid;
}

OSStatus watch_route(Apple &p) {
  auto status = watch(p, kAudioObjectSystemObject, devices_address, p.inventory_listener);
  if (status != noErr) return status;
  for (const auto &address : {stream_config, stream_list, nominal_rate, preferred_stereo}) {
    status = watch(p, p.device, address);
    if (status != noErr) return status;
  }
  for (const auto &address : {property(kAudioDevicePropertyDeviceHasChanged),
       property(kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeOutput),
       property(kAudioDevicePropertyIOStoppedAbnormally)}) {
    if (!AudioObjectHasProperty(p.device, &address)) continue;
    status = watch(p, p.device, address);
    if (status != noErr) return status;
  }
  for (const auto &stream : p.streams) {
    if (stream.id == kAudioObjectUnknown) break;
    for (const auto &address : {stream_start, stream_physical, stream_virtual}) {
      status = watch(p, stream.id, address);
      if (status != noErr) return status;
    }
  }
  return noErr;
}
#endif

sq_device_result open(sq_device *d, const char *uid) {
  auto *p = new(std::nothrow) Apple;
  if (!p) return SQ_DEVICE_NO_MEMORY;
  d->platform = p;
  OSStatus status;
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  if (uid) {
    p->uid = CFStringCreateWithCString(kCFAllocatorDefault, uid, kCFStringEncodingUTF8);
    if (!p->uid || !resolve(p->uid, p->device) || !inspect(p->device, d->render.sample_rate, p->streams))
      return fail(d, SQ_DEVICE_FORMAT_MISMATCH, kAudio_ParamError);
  } else
#else
  (void)uid;
#endif
  {
    UInt32 size = sizeof(p->device);
    status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &default_address,
                                        0, nullptr, &size, &p->device);
    if (status != noErr || p->device == kAudioObjectUnknown)
      return fail(d, SQ_DEVICE_OPEN_FAILED, status);
  }
  AudioComponentDescription description{};
  description.componentType = kAudioUnitType_Output;
  description.componentSubType = kAudioUnitSubType_HALOutput;
  description.componentManufacturer = kAudioUnitManufacturer_Apple;
  auto component = AudioComponentFindNext(nullptr, &description);
  if (!component) return fail(d, SQ_DEVICE_OPEN_FAILED, kAudio_ParamError);
  status = AudioComponentInstanceNew(component, &p->unit);
  if (status != noErr) return fail(d, SQ_DEVICE_OPEN_FAILED, status);
  const UInt32 one = 1, zero = 0;
  status = AudioUnitSetProperty(p->unit, kAudioOutputUnitProperty_EnableIO,
                               kAudioUnitScope_Output, 0, &one, sizeof(one));
  if (status != noErr) return fail(d, SQ_DEVICE_OPEN_FAILED, status);
  status = AudioUnitSetProperty(p->unit, kAudioOutputUnitProperty_EnableIO,
                               kAudioUnitScope_Input, 1, &zero, sizeof(zero));
  if (status != noErr) return fail(d, SQ_DEVICE_OPEN_FAILED, status);
  status = AudioUnitSetProperty(p->unit, kAudioOutputUnitProperty_CurrentDevice,
                               kAudioUnitScope_Global, 0, &p->device, sizeof(p->device));
  if (status != noErr) return fail(d, SQ_DEVICE_OPEN_FAILED, status);
  AudioStreamBasicDescription format{};
  format.mSampleRate = d->render.sample_rate;
  format.mFormatID = kAudioFormatLinearPCM;
  format.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;
  format.mChannelsPerFrame = d->render.channels();
  format.mBytesPerPacket = format.mBytesPerFrame = format.mChannelsPerFrame*sizeof(float);
  format.mFramesPerPacket = 1;
  format.mBitsPerChannel = 8*sizeof(float);
  status = AudioUnitSetProperty(p->unit, kAudioUnitProperty_StreamFormat,
                               kAudioUnitScope_Input, 0, &format, sizeof(format));
  if (status != noErr) return fail(d, SQ_DEVICE_FORMAT_MISMATCH, status);
  AudioStreamBasicDescription actual{}; UInt32 size = sizeof(actual);
  status = AudioUnitGetProperty(p->unit, kAudioUnitProperty_StreamFormat,
                               kAudioUnitScope_Input, 0, &actual, &size);
  if (status != noErr || actual.mSampleRate != format.mSampleRate ||
      actual.mFormatID != format.mFormatID || actual.mFormatFlags != format.mFormatFlags ||
      actual.mChannelsPerFrame != format.mChannelsPerFrame || actual.mBytesPerFrame != format.mBytesPerFrame)
    return fail(d, SQ_DEVICE_FORMAT_MISMATCH, status);
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  if (uid) {
    status = AudioUnitSetProperty(p->unit, kAudioOutputUnitProperty_ChannelMap,
                                 kAudioUnitScope_Output, 0, discrete_map, sizeof(discrete_map));
    if (status != noErr) return fail(d, SQ_DEVICE_FORMAT_MISMATCH, status);
  }
#endif
  const AURenderCallbackStruct callback{output, d};
  status = AudioUnitSetProperty(p->unit, kAudioUnitProperty_SetRenderCallback,
                               kAudioUnitScope_Input, 0, &callback, sizeof(callback));
  if (status != noErr) return fail(d, SQ_DEVICE_OPEN_FAILED, status);
  // The AudioUnit owns output buffers; our scratch is allocated once in Render.
  // HAL quantum can exceed engine max: shared Render splits into bounded blocks.
  status = AudioUnitInitialize(p->unit);
  if (status != noErr) return fail(d, SQ_DEVICE_OPEN_FAILED, status);
  p->initialized = true;
  try {
    p->route_target = std::make_shared<RouteTarget>(RouteTarget{d});
  } catch (const std::bad_alloc &) {
    return fail(d, SQ_DEVICE_NO_MEMORY, 0);
  }
  const auto target = p->route_target;
  p->route_queue = dispatch_queue_create("soundq.device.route", DISPATCH_QUEUE_SERIAL);
  p->listener = Block_copy(^(UInt32, const AudioObjectPropertyAddress *) {
    if (auto *device = target->device) device->render.fail(SQ_DEVICE_DISCONNECTED);
  });
  if (!p->route_queue || !p->listener) return fail(d, SQ_DEVICE_NO_MEMORY, 0);
  status = watch(*p, p->device, alive_address);
  if (status != noErr) return fail(d, SQ_DEVICE_OPEN_FAILED, status);
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  if (uid) {
    p->client_format = format;
    if (!read_unit(p->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, p->hardware_format) ||
        p->hardware_format.mChannelsPerFrame != 4 || p->hardware_format.mSampleRate != format.mSampleRate)
      return fail(d, SQ_DEVICE_FORMAT_MISMATCH, kAudio_ParamError);
    // Only system inventory is advisory. A selected-device/stream event
    // still latches the route, including abnormal I/O stop with unchanged
    // properties. A system default change has no authority over this UID.
    p->inventory_listener = Block_copy(^(UInt32, const AudioObjectPropertyAddress *) {
      if (auto *device = target->device) {
        if (sq_device_error(device) == SQ_DEVICE_OK && !verify_route(*static_cast<Apple *>(device->platform)))
          device->render.fail(SQ_DEVICE_DISCONNECTED);
      }
    });
    if (!p->inventory_listener) return fail(d, SQ_DEVICE_NO_MEMORY, 0);
    status = watch_route(*p);
    if (status != noErr) return fail(d, SQ_DEVICE_FORMAT_MISMATCH, status);
    // Close the discovery/negotiation versus listener-install gap before
    // publishing capability. Never re-negotiate a running output in place.
    if (!verify_route_on_queue(*p)) return fail(d, SQ_DEVICE_FORMAT_MISMATCH, kAudio_ParamError);
    if (sq_device_error(d) != SQ_DEVICE_OK) return sq_device_error(d);
  } else
#endif
  {
    status = watch(*p, kAudioObjectSystemObject, default_address);
    if (status != noErr) return fail(d, SQ_DEVICE_OPEN_FAILED, status);
  }
  return SQ_DEVICE_OK;
}
}
namespace sq_host {
sq_device_result platform_open(sq_device *d) { return open(d, nullptr); }
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
sq_device_result platform_open_headphones(sq_device *d, const char *uid) { return open(d, uid); }
#endif
sq_device_result platform_start(sq_device *d) {
  auto &p = *static_cast<Apple *>(d->platform);
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  if (p.uid) {
    if (!verify_route_on_queue(p)) return fail(d, SQ_DEVICE_DISCONNECTED, kAudio_ParamError);
    if (sq_device_error(d) != SQ_DEVICE_OK) return sq_device_error(d);
  }
#endif
  const auto status = AudioOutputUnitStart(p.unit);
  return status == noErr ? SQ_DEVICE_OK : fail(d, SQ_DEVICE_START_FAILED, status);
}
sq_device_result platform_pause(sq_device *d) {
  const auto status = AudioOutputUnitStop(static_cast<Apple *>(d->platform)->unit);
  return status == noErr ? SQ_DEVICE_OK : fail(d, SQ_DEVICE_PAUSE_FAILED, status);
}
sq_device_result platform_close(sq_device *d) {
  auto *p = static_cast<Apple *>(d->platform);
  if (!p) return SQ_DEVICE_OK;
  if (p->route_queue && p->route_target) {
    // Wait for entered and earlier enqueued listeners before touching their
    // AudioUnit. Later deliveries, including after a failed close or after
    // final release, can reach only the block-owned, detached target.
    dispatch_sync(p->route_queue, ^{ p->route_target->device = nullptr; });
    p->route_target.reset();
  }
  OSStatus status;
  if (p->unit && p->initialized) {
    status = AudioOutputUnitStop(p->unit);
    if (status != noErr) return fail(d, SQ_DEVICE_CLOSE_FAILED, status);
    status = AudioUnitUninitialize(p->unit);
    if (status != noErr) return fail(d, SQ_DEVICE_CLOSE_FAILED, status);
    p->initialized = false;
  }
  while (p->watching) {
    const auto &w = p->watches[p->watching - 1];
    status = AudioObjectRemovePropertyListenerBlock(w.object, &w.address, p->route_queue, w.listener);
    // !obj means this ID no longer maps to a valid AudioObject. Retire only
    // that concrete device/stream watch; it is not an unregister ACK or a
    // promise that CoreAudio released its copy. Other errors remain retryable.
    if (status != noErr && !(status == kAudioHardwareBadObjectError && w.object != kAudioObjectSystemObject))
      return fail(d, SQ_DEVICE_CLOSE_FAILED, status);
    --p->watching;
  }
  if (p->unit) {
    status = AudioComponentInstanceDispose(p->unit);
    if (status != noErr) return fail(d, SQ_DEVICE_CLOSE_FAILED, status);
    p->unit = nullptr;
  }
  // Drain submissions already made during teardown. The detached target,
  // not this barrier, protects against any subsequent delivery.
  if (p->route_queue) dispatch_sync(p->route_queue, ^{});
  if (p->listener) Block_release(p->listener);
  if (p->route_queue) dispatch_release(p->route_queue);
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  if (p->inventory_listener) Block_release(p->inventory_listener);
  if (p->uid) CFRelease(p->uid);
#endif
  delete p; d->platform = nullptr;
  return SQ_DEVICE_OK;
}
}
