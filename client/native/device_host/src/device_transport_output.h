#ifndef SQ_DEVICE_TRANSPORT_OUTPUT_H
#define SQ_DEVICE_TRANSPORT_OUTPUT_H

#include "soundq_transport.hpp"
#include "soundq_transport_device.h"

#include <atomic>
#include <memory>

#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
namespace soundq::transport::test {
uint64_t cue_endpoint_epoch(uint64_t) noexcept;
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

struct TransportOutput {
  soundq::transport::Engine engine;
  const uint64_t epoch;
  // Bound on control before output open and immutable through callback drain.
  std::shared_ptr<MasterContributions> contributions;

  TransportOutput(uint32_t rate, uint64_t stream_epoch) : engine(rate), epoch(stream_epoch) {}
  void pull(float *master, float *cue, uint32_t frames, soundq::transport::MasterChunk &chunk,
            soundq::transport::PlayedChunk *played) noexcept {
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
    const auto render_epoch = cue ? soundq::transport::test::cue_endpoint_epoch(epoch) : epoch;
#else
    const auto render_epoch = epoch;
#endif
    engine.renderOutputWithCue(master, cue, frames, render_epoch, &chunk, played);
  }
};
}
#endif
