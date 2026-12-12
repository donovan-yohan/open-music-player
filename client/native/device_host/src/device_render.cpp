#include "device_internal.h"
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
#include "device_transport_output.h"
#endif
#include <algorithm>
#include <cstring>
#include <new>
#include <thread>

namespace sq_host {
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
namespace {
using namespace soundq::transport;
struct NaturalAReturnFold {
  NaturalAEnd ended{};
  NaturalASpan prefix{};

  void copied(const MasterChunk &chunk, uint32_t offset, uint32_t count,
              const NaturalAEnd &previous_end) noexcept {
    const auto &span = chunk.natural.span;
    if (!span.outputStreamEpoch || span.firstFrame >= span.endFrame || span.endFrame - span.firstFrame != count) {
      *this = {};
      return;
    }
    if (chunk.naturalPhase == NaturalAPhase::Silence) {
      if (!offset) ended = previous_end;
      // Same crossing, no re-stamp. A new callback may extend only an already
      // returned receipt, never an Engine proposal from a refused callback.
      if (ended.crossingFrame && ended.eofCount == chunk.natural.eofCount && span.follows(ended.span))
        ended.span.endFrame = span.endFrame;
      else ended = {};
    } else if (chunk.naturalPhase == NaturalAPhase::Crossing && (!offset || span.follows(prefix))) {
      ended = chunk.natural;
      if (offset) ended.span.firstFrame = prefix.firstFrame;
    } else {
      ended = {};
    }
    if (chunk.naturalPhase != NaturalAPhase::Prefix) prefix = {};
    else if (!offset) prefix = span;
    else if (span.follows(prefix)) prefix.endFrame = span.endFrame;
    else prefix = {};
  }
};
}
#endif
Render::Render(sq_engine *e, uint32_t rate, uint32_t block)
    : engine(e), sample_rate(rate), max_block(block),
      scratch(new(std::nothrow) float[static_cast<size_t>(block)*2]{}) {}
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
Render::Render(TransportOutput &output, uint32_t rate, uint32_t block, bool pfl)
    : engine(nullptr), transport(&output), headphones(pfl), sample_rate(rate), max_block(block),
      scratch(new(std::nothrow) float[static_cast<size_t>(block)*channels()]{}) {}
#endif
bool Render::ready() const { return scratch != nullptr; }
void Render::fail(sq_device_result result, int32_t native) {
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  if (transport) transport->wet.fault(); // same linearization word as selection
#endif
  int32_t expected = SQ_DEVICE_OK;
  if (error.compare_exchange_strong(expected, result, std::memory_order_acq_rel))
    native_error.store(native, std::memory_order_release);
  enabled.store(false); // seq_cst pairs with callback entry/pause drain
}
void Render::pause() {
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  if (transport) transport->wet.pause();
#endif
  enabled.store(false);
  while (active.load() != 0) std::this_thread::yield();
}
sq_device_result Render::resume() {
  const auto result = static_cast<sq_device_result>(error.load(std::memory_order_acquire));
  if (result != SQ_DEVICE_OK) return result;
  enabled.store(true);
  return SQ_DEVICE_OK;
}
bool Render::output(float *out, uint32_t frames) {
  if (!out) { fail(SQ_DEVICE_CALLBACK_FAILED); return false; }
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  const auto width = channels();
#else
  constexpr uint32_t width = 2;
#endif
  std::fill_n(out, static_cast<size_t>(frames)*width, 0.0f);
  if (active.fetch_add(1) != 0) {
    // OS promises serialized data callbacks. Fail closed instead of allowing two
    // consumers to touch the SPSC core or the preallocated scratch buffer.
    fail(SQ_DEVICE_CALLBACK_FAILED);
    active.fetch_sub(1);
    return false;
  }
  bool ok = true;
  uint32_t offset = 0;
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  using soundq::transport::MasterChunk;
  MasterChunk master{};
  NaturalAReturnFold natural;
  MasterContributions::Return contributions(transport ? transport->contributions.get() : nullptr);
  soundq::transport::VacantAMasterChunk vacant_a{};
  const auto wet_scope = transport ? transport->wet.capture(transport->epoch) : SignedWetScope{};
  bool complete_wet = wet_scope.token && frames && frames <= TransportOutput::wetCapacity;
  NaturalASpan wet_span{};
  SignedMeterPull peaks{};
  bool same_output = true, meterable = true;
  uint64_t alternate_end = 0;
#endif
  for (; offset < frames && enabled.load() &&
       error.load(std::memory_order_acquire) == SQ_DEVICE_OK;) {
    const uint32_t count = std::min(max_block, frames-offset);
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
    MasterChunk chunk{};
    soundq::transport::PlayedChunk played{};
    if (transport) {
      auto *cue = headphones ? scratch.get() + static_cast<size_t>(max_block)*2 : nullptr;
      SignedWetPull candidate{&wet_scope, complete_wet ? transport->tentativeMaster.data() + size_t{offset}*2 : nullptr,
                              {}, {contributions.credited_generation(0), contributions.credited_generation(1)}};
      if (cue && complete_wet) candidate.tentativeCue = transport->tentativeCue.data() + size_t{offset}*2;
      const auto prefix = peaks.span;
      transport->pull(scratch.get(), cue, count, chunk, contributions.collecting() ? &played : nullptr, candidate, peaks);
      same_output &= peaks.span.outputStreamEpoch == transport->epoch;
      meterable &= !offset || peaks.span.follows(prefix);
      if (cue) {
        auto *dst = out + static_cast<size_t>(offset)*4;
        for (uint32_t i = 0; i < count; ++i, dst += 4) {
          dst[0] = scratch[2*i]; dst[1] = scratch[2*i+1];
          dst[2] = cue[2*i]; dst[3] = cue[2*i+1];
        }
        natural.copied(chunk, offset, count, returned_a_end);
      }
      if (complete_wet) {
        const auto &span = candidate.span;
        complete_wet = span.outputStreamEpoch == wet_scope.epoch &&
            span.endFrame > span.firstFrame && span.endFrame - span.firstFrame == count &&
            (!offset || span.follows(wet_span));
        if (complete_wet) {
          if (!offset) wet_span = span;
          else wet_span.endFrame = span.endFrame;
          if (candidate.alternateEnd) alternate_end = candidate.alternateEnd;
        }
      }
    } else
#endif
    if (sq_render(engine, scratch.get(), count) != SQ_OK) {
      fail(SQ_DEVICE_RENDER_FAILED);
      std::fill_n(out, static_cast<size_t>(frames)*2, 0.0f);
      ok = false;
      break;
    }
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
    if (!headphones)
#endif
      std::copy_n(scratch.get(), static_cast<size_t>(count)*2,
                  out + static_cast<size_t>(offset)*2);
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
    // A copied prefix owns the candidate. Once disqualified, a later chunk
    // cannot renew it, even if that chunk covers the latest Engine snapshot.
    if (transport) {
      master = (!offset || chunk.continues(master, count)) ? chunk : MasterChunk{};
      contributions.copied(played, count, transport->epoch);
      // This ABI certifies one complete pull, never the tail of a split.
      if (!offset && count == frames) vacant_a = chunk.vacantA;
    }
#endif
    offset += count;
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
    if (wet_scope.token && offset < frames) soundq::transport::test::barrier(8); // copied dry prefix
#endif
  }
#ifdef SQ_DEVICE_SIGNED_TRANSPORT
  // Replace rather than retain: a gated/silent, partial, or empty quantum
  // cannot leave an earlier returned selector authoritative.
  // Discrete audio may be revoked while the last Engine pull is in flight.
  // Do not let a zeroed four-channel buffer certify either kind of handback.
  bool suppressed = headphones && (!enabled.load() || error.load(std::memory_order_acquire) != SQ_DEVICE_OK);
  if (transport) {
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
    if (wet_scope.token) soundq::transport::test::barrier(5); // all dry copies done; no choice
#endif
    const bool qualified = complete_wet && ok && offset == frames && !suppressed && enabled.load() &&
        error.load(std::memory_order_acquire) == SQ_DEVICE_OK && transport->wet.finish(wet_scope.token, wet_span, alternate_end);
    const bool selected = qualified && alternate_end;
    if (selected) {
      const auto *wet = transport->tentativeMaster.data();
      if (headphones) for (uint32_t i = 0; i < frames; ++i) {
        out[4*i] = wet[2*i]; out[4*i+1] = wet[2*i+1];
        out[4*i+2] = transport->tentativeCue[2*i]; out[4*i+3] = transport->tentativeCue[2*i+1];
      }
      else std::copy_n(wet, static_cast<size_t>(frames)*2, out);
    } else {
      if (frames && !qualified) transport->wet.reject(wet_scope.token);
      // A discrete fault that won the order word owns suppression even
      // before diagnostics are published. Explicit withdrawal remains dry.
      if (headphones && wet_scope.token && (transport->wet.faulted_return() || !enabled.load())) suppressed = true;
    }
    if (suppressed) std::fill_n(out, static_cast<size_t>(frames)*width, 0.0f);
    const bool returned = ok && !suppressed && offset == frames;
    returned_master = returned ? master : MasterChunk{};
    returned_a_end = returned ? natural.ended : soundq::transport::NaturalAEnd{};
    returned_vacant_a = returned ? vacant_a : soundq::transport::VacantAMasterChunk{};
    // Played needs copied master PCM, not a settled or complete Continue.
    // Close can still hand back a real stereo prefix; suppression or fault
    // instead discards all speculative receipts from this device return.
    if (ok && offset && !suppressed && error.load(std::memory_order_acquire) == SQ_DEVICE_OK)
      contributions.publish();
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
    if (wet_scope.token) soundq::transport::test::barrier(6); // choice made; device still owns buffer
#endif
    transport->meters.publish(peaks, selected, out, width, returned && same_output ? offset : 0,
                              sample_rate, meterable);
  }
#endif
  active.fetch_sub(1);
  return ok;
}
#if defined(__APPLE__) || defined(SQ_DEVICE_SIGNED_TRANSPORT)
bool Render::output_interleaved(void *out, uint32_t frames, uint32_t width, size_t bytes) {
  if (!out || width != channels() || frames > bytes / (channels()*sizeof(float))) {
    if (out) std::memset(out, 0, bytes);
    fail(SQ_DEVICE_CALLBACK_FAILED);
    return false;
  }
  output(static_cast<float *>(out), frames);
  return true; // Render faults are sticky and emit silence; buffer shape was valid.
}
#endif
}
