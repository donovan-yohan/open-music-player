#ifndef SQ_DEVICE_TRANSPORT_OUTPUT_H
#define SQ_DEVICE_TRANSPORT_OUTPUT_H

#include "soundq_transport.hpp"

#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
namespace soundq::transport::test {
uint64_t cue_endpoint_epoch(uint64_t) noexcept;
}
#endif

namespace sq_host {
struct TransportOutput {
  soundq::transport::Engine engine;
  const uint64_t epoch;

  TransportOutput(uint32_t rate, uint64_t stream_epoch) : engine(rate), epoch(stream_epoch) {}
  void pull(float *master, float *cue, uint32_t frames, soundq::transport::MasterChunk &chunk) noexcept {
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
    const auto render_epoch = cue ? soundq::transport::test::cue_endpoint_epoch(epoch) : epoch;
#else
    const auto render_epoch = epoch;
#endif
    engine.renderOutputWithCue(master, cue, frames, render_epoch, &chunk);
  }
};
}
#endif
