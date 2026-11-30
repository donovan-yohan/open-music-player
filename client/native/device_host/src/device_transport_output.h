#ifndef SQ_DEVICE_TRANSPORT_OUTPUT_H
#define SQ_DEVICE_TRANSPORT_OUTPUT_H

#include "soundq_transport.hpp"

namespace sq_host {
struct TransportOutput {
  soundq::transport::Engine engine;
  const uint64_t epoch;

  TransportOutput(uint32_t rate, uint64_t stream_epoch) : engine(rate), epoch(stream_epoch) {}
  void pull(float *out, uint32_t frames, soundq::transport::MasterChunk &chunk) noexcept {
    engine.renderOutput(out, frames, epoch, &chunk);
  }
};
}
#endif
