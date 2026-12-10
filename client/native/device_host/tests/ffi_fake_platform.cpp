// Test-only platform: actual host/render/core, no OS audio APIs or Dart callback.
#include "device_internal.h"
#include <array>
#include <chrono>
#include <cstring>
#include <cstdlib>
#include <thread>

#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
#include "device_transport_output.h"
namespace soundq::transport::test {
extern std::atomic<unsigned> holdStage, reachedStage;
void beforeSignedCommandPublish() noexcept;
}
#endif

namespace {
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
constexpr uint32_t max_frames = 4096;
#else
constexpr uint32_t max_frames = 256;
#endif
sq_device *device = nullptr; // control-thread only; never exported
std::array<sq_device_result, 4> results{}; // open/start/pause/close
std::array<int32_t, 4> native_codes{};
std::array<uint32_t, 4> calls{};
std::array<float, max_frames * 4 + 8> output{};
uint32_t output_frames = 0;
std::thread worker;
std::atomic<bool> hold{false}, waiting{false};
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
sq_host::HeadphoneEndpoint endpoint;
bool negotiated = false;
constexpr float tail = 123.25f;
#endif
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
uint32_t compound_frames = 0;
std::atomic<uint64_t> next_cue_epoch{0};
thread_local bool finish_on_scope_read = false;
#endif

sq_device_result control(unsigned op, sq_device *d) {
  ++calls[op];
  if (results[op] != SQ_DEVICE_OK) d->render.fail(results[op], native_codes[op]);
  return results[op];
}
}

#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
uint64_t soundq::transport::test::cue_endpoint_epoch(uint64_t epoch) noexcept {
  const auto replacement = next_cue_epoch.exchange(0);
  return replacement ? replacement : epoch;
}
void soundq::transport::test::beforeSignedCommandPublish() noexcept {
  if (!compound_frames || !device) return;
  output_frames = compound_frames;
  compound_frames = 0;
  device->render.output(output.data(), output_frames);
}
#endif
namespace sq_host {
sq_device_result platform_open(sq_device *d) {
  const auto result = control(0, d);
  if (result == SQ_DEVICE_OK) device = d;
  return result;
}
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
sq_device_result platform_open_headphones(sq_device *d, const char *uid) {
  auto candidate = endpoint;
  // The original fake ABI models a device at the requested rate unless a
  // route test explicitly supplies the nominal rate via the new test hook.
  if (candidate.nominal_rate == 0) candidate.nominal_rate = d->render.sample_rate;
  if (std::strcmp(uid, "fixture:flx4") == 0 && candidate.qualifies(d->render.sample_rate) && negotiated)
    return platform_open(d);
  ++calls[0];
  return SQ_DEVICE_FORMAT_MISMATCH;
}
#endif
sq_device_result platform_start(sq_device *d) { return control(1, d); }
sq_device_result platform_pause(sq_device *d) { return control(2, d); }
sq_device_result platform_close(sq_device *d) {
  // Fake teardown must not remove an endpoint with a held real callback.
  if (d->render.active.load() != 0) std::abort();
  const auto result = control(3, d);
  if (result == SQ_DEVICE_OK && device == d) device = nullptr;
  return result;
}
}

extern "C" {
// Core is built with only its sq_render symbol renamed. This forwarding seam
// parks an active real host callback before entering the UNMODIFIED real core.
// It neither replaces output nor fabricates cursor/revision acknowledgements.
sq_result sq_ffi_actual_render(sq_engine *, float *, uint32_t);
SQ_API sq_result sq_render(sq_engine *e, float *out, uint32_t frames) {
  if (hold.load()) {
    waiting.store(true);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
    while (hold.load() && std::chrono::steady_clock::now() < deadline)
      std::this_thread::yield();
    hold.store(false); // bounded even if a failing Dart test never releases us
    waiting.store(false);
  }
  return sq_ffi_actual_render(e, out, frames);
}
SQ_API int32_t sq_ffi_test_reset() {
  if (device || worker.joinable()) return 1;
  results.fill(SQ_DEVICE_OK); native_codes.fill(0); calls.fill(0);
  output.fill(0); output_frames = 0;
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  endpoint = {};
  negotiated = false;
#endif
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
  compound_frames = 0;
  next_cue_epoch.store(0);
#endif
  return 0;
}
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
SQ_API void sq_ffi_test_next_cue_epoch(uint64_t epoch) { next_cue_epoch.store(epoch); }
SQ_API int32_t sq_ffi_test_interrupt_compound(uint32_t frames) {
  if (!device || worker.joinable() || !frames || frames > max_frames || compound_frames) return 1;
  compound_frames = frames;
  output_frames = 0;
  return 0;
}
SQ_API uint32_t sq_ffi_test_output_frames() { return output_frames; }
SQ_API int32_t sq_ffi_test_pause_signed() {
  return device ? sq_device_pause(device) : SQ_DEVICE_INVALID;
}
// Called only with a positively held signed render. That callback pins the
// context until the caller releases the barrier; no fake device read after it.
SQ_API int32_t sq_ffi_test_wait_signed_close_gate() {
  const auto stage = soundq::transport::test::reachedStage.load();
  if (!device || (stage != 1 && stage != 8)) return 1;
  const auto &render = device->render;
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (render.enabled.load() && std::chrono::steady_clock::now() < deadline)
    std::this_thread::yield();
  return !render.enabled.load() && render.active.load() == 1 ? 0 : 2;
}
// Move an already-held callback from post-publication of its first Engine
// pull to pre-FIFO of its next pull. No callback, command or PCM is injected.
SQ_API int32_t sq_ffi_test_step_signed_split() {
  using namespace soundq::transport::test;
  if (!worker.joinable() || reachedStage.load() != 3 || holdStage.load() != 3) return 1;
  holdStage.store(1);
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (reachedStage.load() != 1 && std::chrono::steady_clock::now() < deadline)
    std::this_thread::yield();
  return reachedStage.load() == 1 ? 0 : 2;
}
SQ_API int32_t sq_ffi_test_signed_after_ack() {
  using namespace soundq::transport::test;
  if (!worker.joinable() || reachedStage.load() != 3 || holdStage.load() != 3) return 1;
  holdStage.store(5);
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (reachedStage.load() != 5 && std::chrono::steady_clock::now() < deadline)
    std::this_thread::yield();
  return reachedStage.load() == 5 ? 0 : 2;
}
SQ_API int32_t sq_ffi_test_hold_signed(uint32_t frames, unsigned stage) {
  using namespace soundq::transport::test;
  if (!device || !device->render.transport || worker.joinable() || !frames ||
      frames > max_frames || stage < 1 || stage > 8) return 1;
  output_frames = frames;
  reachedStage.store(0);
  holdStage.store(stage);
  worker = std::thread([frames] {
    const auto width = device->render.channels();
    device->render.output_interleaved(output.data(), frames, width, frames * width * sizeof(float));
  });
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (reachedStage.load() != stage && std::chrono::steady_clock::now() < deadline)
    std::this_thread::yield();
  if (reachedStage.load() == stage) return 0;
  holdStage.store(0);
  worker.join();
  return 2;
}
#endif
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
SQ_API int32_t sq_ffi_test_route(uint32_t matches, uint32_t width, bool alive, bool usb,
    bool product, bool accepted_format_and_map) {
  if (device || worker.joinable()) return 1;
  endpoint = {matches, width, alive, usb, product};
  negotiated = accepted_format_and_map;
  return 0;
}
SQ_API int32_t sq_ffi_test_route_nominal_rate(double rate) {
  if (device || worker.joinable()) return 1;
  endpoint.nominal_rate = rate;
  return 0;
}
// Test HAL buffer, including its advertised capacity and an independent tail.
SQ_API int32_t sq_ffi_test_interleaved(uint32_t frames, uint32_t channels, uint32_t capacity) {
  if (!device || worker.joinable() || frames > max_frames || capacity > output.size()) return 1;
  output.fill(tail);
  output_frames = frames;
  return device->render.output_interleaved(output.data(), frames, channels, capacity * sizeof(float)) ? 0 : 2;
}
SQ_API float sq_ffi_test_raw_sample(uint32_t sample) {
  return !worker.joinable() && sample < output.size() ? output[sample] : 0;
}
#endif
SQ_API int32_t sq_ffi_test_set_result(uint32_t op, int32_t result, int32_t code) {
  if (op >= results.size() || result < SQ_DEVICE_OK || result > SQ_DEVICE_CALLBACK_FAILED)
    return 1;
  results[op] = static_cast<sq_device_result>(result); native_codes[op] = code;
  return 0;
}
SQ_API uint32_t sq_ffi_test_calls(uint32_t op) {
  return op < calls.size() ? calls[op] : 0;
}
SQ_API uint32_t sq_ffi_test_rate() { return sq_device_sample_rate(device); }
SQ_API uint32_t sq_ffi_test_block() { return sq_device_max_block_frames(device); }
SQ_API int32_t sq_ffi_test_callback(uint32_t frames) {
  if (!device || !frames || frames > max_frames || worker.joinable()) return 1;
  output_frames = frames;
  return device->render.output(output.data(), frames) ? 0 : 2;
}
SQ_API float sq_ffi_test_sample(uint32_t sample) {
  if (worker.joinable() || sample >= output_frames * 2) return 0;
  return output[sample];
}
SQ_API int32_t sq_ffi_test_begin_block(uint32_t frames) {
  if (!device || !frames || frames > max_frames || worker.joinable()) return 1;
  output_frames = frames; waiting.store(false); hold.store(true);
  worker = std::thread([frames] { device->render.output(output.data(), frames); });
  return 0;
}
SQ_API int32_t sq_ffi_test_waiting() { return waiting.load() ? 1 : 0; }
SQ_API void sq_ffi_test_finish_block() {
  hold.store(false);
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
  soundq::transport::test::holdStage.store(0);
#endif
  if (worker.joinable()) worker.join();
}
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
// Release a held callback inside the control reader, after its scope cells are loaded.
SQ_API void sq_ffi_test_finish_during_wet_query() {
  const auto stage = soundq::transport::test::reachedStage.load();
  if (!worker.joinable() || (stage != 5 && stage != 7)) std::abort();
  finish_on_scope_read = true;
}
#endif
SQ_API int32_t sq_ffi_test_fail(int32_t result, int32_t code) {
  if (!device || result <= SQ_DEVICE_OK || result > SQ_DEVICE_CALLBACK_FAILED) return 1;
  device->render.fail(static_cast<sq_device_result>(result), code);
  return 0;
}
}
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
void soundq::transport::test::after_wet_scope_read() noexcept {
  if (!finish_on_scope_read) return;
  finish_on_scope_read = false;
  sq_ffi_test_finish_block();
}
#endif
