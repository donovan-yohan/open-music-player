#ifndef SQ_DEVICE_INTERNAL_H
#define SQ_DEVICE_INTERNAL_H
#include "soundq_device.h"
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
#include "soundq_transport.hpp"
#endif
#include <atomic>
#include <memory>

namespace sq_host {
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
struct TransportOutput;
// Explicit FLX4 layout only. Endpoint topology and negotiated AU format/map
// are independent checks; a four-channel count is not device identity.
struct HeadphoneEndpoint {
  uint32_t uid_matches = 0, channels = 0;
  bool alive = false, usb = false, flx4_model = false;
  double nominal_rate = 0;
  bool qualifies(uint32_t rate) const {
    return uid_matches == 1 && channels == 4 && alive && usb && flx4_model && nominal_rate == rate;
  }
};
#endif
static_assert(std::atomic<uint32_t>::is_always_lock_free, "callback atomics must be lock-free");
static_assert(std::atomic<bool>::is_always_lock_free, "callback gate must be lock-free");
static_assert(std::atomic<int32_t>::is_always_lock_free, "callback atomics must be lock-free");
struct Render {
  sq_engine *engine;
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  TransportOutput *transport = nullptr;
  const bool headphones = false;
  soundq::transport::NaturalAEnd returned_a_end{}; // read after callback drain
  soundq::transport::MasterChunk returned_master{}; // whole quantum; read only after teardown/drain
  soundq::transport::VacantAMasterChunk returned_vacant_a{};
#endif
  const uint32_t sample_rate, max_block;
  std::unique_ptr<float[]> scratch;
  std::atomic<bool> enabled{false};
  std::atomic<uint32_t> active{0};
  std::atomic<int32_t> error{SQ_DEVICE_OK}, native_error{0};
  Render(sq_engine *e, uint32_t rate, uint32_t block);
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  Render(TransportOutput &output, uint32_t rate, uint32_t block, bool headphones = false);
#endif
  bool ready() const;
  void fail(sq_device_result result, int32_t native = 0);
  void pause(); // non-real-time; waits for engine reads to finish
  sq_device_result resume();
  // Sole callback consumer; zeroes paused/failed output; splits large quantum.
  bool output(float *out, uint32_t frames);
#if defined(__APPLE__) || defined(SQ_DEVICE_SIGNED_TRANSPORT)
  uint32_t channels() const {
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
    return headphones ? 4u : 2u;
#else
    return 2u;
#endif
  }
  bool output_interleaved(void *out, uint32_t frames, uint32_t channels, size_t bytes);
#endif
};
}
struct sq_device {
  sq_host::Render render;
  void *platform = nullptr;
  bool started = false; // control-thread only; OS may still run after stop error
  sq_device(sq_engine *e, uint32_t rate, uint32_t block) : render(e, rate, block) {}
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  sq_device(sq_host::TransportOutput &t, uint32_t rate, uint32_t block, bool headphones)
      : render(t, rate, block, headphones) {}
#endif
};
namespace sq_host {
sq_device_result platform_open(sq_device *device);
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
sq_device_result platform_open_headphones(sq_device *device, const char *uid);
#endif
sq_device_result platform_start(sq_device *device);
sq_device_result platform_pause(sq_device *device);
sq_device_result platform_close(sq_device *device);
struct DeviceDrainState {
  uint32_t result = SQ_DEVICE_OK;
  int32_t native_error = 0;
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  soundq::transport::MasterChunk returned_master{};
  soundq::transport::NaturalAEnd returned_a_end{};
  soundq::transport::VacantAMasterChunk returned_vacant_a{};
#endif
};
// After successful platform teardown and callback drain, copy sticky host
// diagnostics before deleting the callback context. No live stream read.
sq_device_result close_device(sq_device *device, DeviceDrainState *terminal);
}
#endif
