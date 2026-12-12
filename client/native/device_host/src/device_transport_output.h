#ifndef SQ_DEVICE_TRANSPORT_OUTPUT_H
#define SQ_DEVICE_TRANSPORT_OUTPUT_H

#include "soundq_transport.hpp"
#include "soundq_transport_device.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>

#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
namespace soundq::transport::test {
uint64_t cue_endpoint_epoch(uint64_t) noexcept;
void barrier(unsigned) noexcept;
void after_wet_scope_read() noexcept;
}
#endif

namespace sq_host {
// One callback writer, one serialized control reader. A speculative tail may
// span multiple Engine pulls but becomes visible in one publish at handback.
class MasterContributions {
  static constexpr uint64_t capacity = 64;
  static_assert(std::atomic<uint64_t>::is_always_lock_free, "callback FIFO indices must be lock-free");
  static_assert(std::atomic<bool>::is_always_lock_free, "callback cutoff must be lock-free");
  sq_transport_master_contribution_v1 ring_[capacity]{};
  std::atomic<uint64_t> head_{0}, tail_{0};
  std::atomic<bool> exhausted_{false};
  // Callback-exclusive. Host assignment generations strictly increase per slot.
  uint64_t credited_[SQ_TRANSPORT_SLOT_COUNT]{};

public:
  struct Return {
    explicit Return(MasterContributions *q) noexcept : queue(q) {
      if (!queue || queue->exhausted_.load(std::memory_order_relaxed)) { queue = nullptr; return; }
      head = queue->head_.load(std::memory_order_relaxed);
      for (auto slot : {0u, 1u}) credited[slot] = queue->credited_[slot];
    }
    bool collecting() const noexcept { return queue && !cutoff; }
    uint64_t credited_generation(unsigned slot) const noexcept { return credited[slot]; }
    void copied(const soundq::transport::PlayedChunk &chunk, uint32_t count, uint64_t epoch) noexcept {
      if (!collecting()) return;
      if (!epoch || chunk.outputStreamEpoch != epoch || chunk.endFrame <= chunk.firstFrame ||
          chunk.endFrame - chunk.firstFrame != count) { queue = nullptr; return; }
      const auto a = chunk.slots[0].offsetPlusOne, b = chunk.slots[1].offsetPlusOne;
      const uint32_t first = b && (!a || b < a) ? 1 : 0;
      for (auto slot : {first, 1u - first}) {
        const auto &c = chunk.slots[slot];
        const auto &key = c.key;
        if (!c.offsetPlusOne || c.offsetPlusOne > count || !key.identity ||
            key.generation <= credited[slot] || !c.assignmentSequence) continue;
        if (head - queue->tail_.load(std::memory_order_acquire) == capacity) { cutoff = true; break; }
        queue->ring_[head++ % capacity] = {epoch, key.identity, key.generation, c.assignmentSequence,
            key.traversalRevision, chunk.structuralSequence, chunk.firstFrame + c.offsetPlusOne - 1, slot, 0};
        credited[slot] = key.generation;
      }
    }
    void publish() noexcept {
      if (!queue) return;
      for (auto slot : {0u, 1u}) queue->credited_[slot] = credited[slot];
      queue->head_.store(head, std::memory_order_release);
      if (cutoff) queue->exhausted_.store(true, std::memory_order_release);
    }

  private:
    MasterContributions *queue;
    uint64_t head = 0, credited[SQ_TRANSPORT_SLOT_COUNT]{};
    bool cutoff = false;
  };

  sq_transport_result next(sq_transport_master_contribution_v1 &out) noexcept {
    // Read the cutoff before head so a published exhaustion cannot overtake
    // any records in its final accepted batch.
    const auto exhausted = exhausted_.load(std::memory_order_acquire);
    const auto tail = tail_.load(std::memory_order_relaxed);
    if (tail == head_.load(std::memory_order_acquire))
      return exhausted ? SQ_TRANSPORT_EXHAUSTED : SQ_TRANSPORT_OK;
    out = ring_[tail % capacity];
    tail_.store(tail + 1, std::memory_order_release);
    return SQ_TRANSPORT_OK;
  }
};

// One serialized producer and one device consumer. Selection, withdrawal,
// and faults share the order word; the scope contains no borrowed pointers.
// Scope cells also use seq_cst: an observer that sees any newer cell must
// observe the intervening retirement at its second order load. No retries
// or waiting on the device thread.
class SignedWetReturn {
  static constexpr uint64_t choice = 1, withdrawn = 2, faulted = 4;
  static_assert(std::atomic<uint64_t>::is_always_lock_free);
  using Scope = soundq::transport::SignedWetScope;
  std::atomic<uint64_t> order_{0}; // [monotone token:61 | fault | withdrawn | choice parity]
  std::atomic<uint64_t> keys_[2][5]{};
  uint64_t consumerToken_ = 0, returnedThrough_ = 0; // callback only; includes certified raw gaps
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
  std::atomic<uint64_t> selected_end_{0};
#endif
public:
  SignedWetReturn() noexcept { for (auto &slot : keys_) for (auto &word : slot) std::atomic_init(&word, uint64_t{0}); }
  bool arm(const Scope &scope) noexcept {
    auto expected = order_.load();
    if (scope.token <= (expected >> 3) || scope.token > (UINT64_MAX >> 3) ||
        (expected & faulted) || (expected && !(expected & withdrawn))) return false;
    for (unsigned i = 0; i < 2; ++i) {
      const auto &s = scope.slots[i];
      keys_[i][0].store(s.key.identity); keys_[i][1].store(s.key.generation);
      keys_[i][2].store(s.key.traversalRevision); keys_[i][3].store(s.assignment);
      keys_[i][4].store(s.binding);
    }
    return order_.compare_exchange_strong(expected, scope.token << 3);
  }
  Scope capture(uint64_t epoch) const noexcept {
    const auto order = order_.load();
    if (!order || (order & (withdrawn | faulted))) return {};
    Scope scope{order >> 3, epoch, {}};
    for (unsigned i = 0; i < 2; ++i) scope.slots[i] = {
        {keys_[i][0].load(), keys_[i][1].load(), keys_[i][2].load()},
        keys_[i][3].load(), keys_[i][4].load()};
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
    soundq::transport::test::after_wet_scope_read();
#endif
    // Selection toggles parity but never changes the scope. A different token,
    // withdrawal or fault still invalidates the keys sampled above.
    return (order_.load() & ~choice) == (order & ~choice) ? scope : Scope{};
  }
  bool disable(uint64_t token) noexcept {
    auto expected = order_.load();
    while (token && (expected >> 3) == token) {
      if ((expected & withdrawn) || order_.compare_exchange_strong(expected, expected | withdrawn)) return true;
    }
    return false;
  }
  void reject(uint64_t token) noexcept {
    auto expected = order_.load();
    // Selection is serialized with this callback. A concurrent change can
    // only be withdrawal, fault, or activation of a different token.
    if (token && (expected >> 3) == token && !(expected & withdrawn))
      order_.compare_exchange_strong(expected, expected | withdrawn);
  }
  void pause() noexcept {
    // Don't create a phantom token when no grant was ever armed.
    const auto order = order_.load();
    if (order >> 3) disable(order >> 3);
  }
  void fault() noexcept { order_.fetch_or(withdrawn | faulted); }
  bool faulted_return() const noexcept { return (order_.load() & faulted) != 0; }
  bool finish(uint64_t token, const soundq::transport::NaturalASpan &span, uint64_t alternateEnd) noexcept {
    const bool continues = consumerToken_ == token;
    if (continues ? span.firstFrame != returnedThrough_ : !alternateEnd) return false;
    auto expected = order_.load();
    if (!token || (expected >> 3) != token || (expected & (withdrawn | faulted))) return false;
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
    soundq::transport::test::barrier(7); // hold the actual loaded CAS expected value
#endif
    if (!order_.compare_exchange_strong(expected, expected ^ choice)) return false;
    consumerToken_ = token;
    returnedThrough_ = span.endFrame;
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
    if (alternateEnd) selected_end_.store(alternateEnd);
#endif
    return true;
  }
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
  uint64_t selected_end() const noexcept { return selected_end_.load(); }
#endif
};

// Single callback writer. Like the engine snapshot, every payload word is
// atomic. A reader overlapping publication skips the sample, never the audio.
class OutputMeters {
  using Pull = soundq::transport::SignedMeterPull;
  using Sample = sq_transport_meters_v1;
  static constexpr size_t count = sizeof(Sample) / sizeof(uint64_t);
  static_assert(sizeof(Sample) == 18 * sizeof(uint64_t));
  std::atomic<uint64_t> version_{0};
  std::array<std::atomic<uint64_t>, count> words_{};
  std::array<soundq::transport::MasterSlotKey, 2> keys_{};
  struct Lane {
    double level = 0;
    uint32_t clip = 0;
    void advance(double peak, uint32_t frames, uint32_t rate) noexcept {
      // Immediate attack, 300ms full-scale release, independent clip lamp.
      level = std::max(std::min(peak, 1.), level - frames / (.3 * rate));
      clip = peak >= 1 ? rate / 2 : clip - std::min(clip, frames);
    }
  } lanes_[6]{};

public:
  void publish(const Pull &pull, bool selected, const float *out, uint32_t width,
               uint32_t frames, uint32_t rate, bool meterable) noexcept {
    Sample sample{};
    if (keys_ != pull.span.slots || !frames) {
      keys_ = pull.span.slots;
      for (auto &lane : lanes_) lane = {};
    }
    if (frames && !meterable) {
      // A split frontier hides the whole sample, not elapsed render time.
      // Release existing lanes without accepting peaks from either pull.
      for (auto &lane : lanes_) lane.advance(0, frames, rate);
    } else if (frames) {
      Pull::Peak master{};
      for (uint32_t i = 0; i < frames; ++i, out += width) {
        master.left = std::max(master.left, std::abs(double(out[0])));
        master.right = std::max(master.right, std::abs(double(out[1])));
      }
      const auto bus = [&](unsigned i, Pull::Peak peak) {
        auto &l = lanes_[2*i], &r = lanes_[2*i+1];
        l.advance(peak.left, frames, rate);
        r.advance(peak.right, frames, rate);
        return sq_transport_peak_v1{peak.left, peak.right, l.level, r.level,
                                    (l.clip ? 1u : 0u) | (r.clip ? 2u : 0u)};
      };
      const auto *channels = selected ? pull.alternate : pull.raw;
      sample = {pull.span.outputStreamEpoch, pull.span.endFrame, pull.span.structuralSequence,
                bus(0, channels[0]), bus(1, channels[1]), bus(2, master)};
    }
    std::array<uint64_t, count> data;
    std::memcpy(data.data(), &sample, sizeof sample);
    const auto v = version_.load();
    version_.store(v + 1);
    for (size_t i = 0; i < count; ++i) words_[i].store(data[i]);
    version_.store(v + 2);
  }

  bool read(Sample &sample) const noexcept {
    const auto v = version_.load();
    if (!v || (v & 1)) return false;
    std::array<uint64_t, count> data;
    for (size_t i = 0; i < count; ++i) data[i] = words_[i].load();
    if (version_.load() != v) return false;
    std::memcpy(&sample, data.data(), sizeof sample);
    return sample.rendered_frames != 0;
  }
};

struct TransportOutput {
  soundq::transport::Engine engine;
  const uint64_t epoch;
  static constexpr uint32_t wetCapacity = 2048; // whole device quantum, not max pull
  std::array<float, 2 * wetCapacity> tentativeMaster{}, tentativeCue{};
  SignedWetReturn wet;
  OutputMeters meters;
  // Bound on control before output open and immutable through callback drain.
  std::shared_ptr<MasterContributions> contributions;

  TransportOutput(uint32_t rate, uint64_t stream_epoch) : engine(rate), epoch(stream_epoch) {}
  void pull(float *master, float *cue, uint32_t frames, soundq::transport::MasterChunk &chunk,
            soundq::transport::PlayedChunk *played, soundq::transport::SignedWetPull &candidate,
            soundq::transport::SignedMeterPull &peaks) noexcept {
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
    const auto render_epoch = cue ? soundq::transport::test::cue_endpoint_epoch(epoch) : epoch;
#else
    const auto render_epoch = epoch;
#endif
    engine.renderSignedMetered(master, cue, frames, render_epoch, chunk, played, candidate, peaks);
  }
};
}
#endif
