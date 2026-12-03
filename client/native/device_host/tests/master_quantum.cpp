// Offline, private Render test: no platform callback hooks or exported test ABI.
#include "device_internal.h"
#include "device_transport_output.h"

#include <array>
#include <cassert>
#include <cstdio>

namespace tr = soundq::transport;
namespace {
constexpr uint32_t rate = 48000, block = 240, quantum = block + 1, extent = 2048;
constexpr uint64_t epoch = 3;
constexpr tr::MixerAssignment a{71, 1}, b{83, 2};

void continuity(const tr::MasterChunk &full) {
  auto tail = full;
  ++tail.endFrame;
  assert(tail.continues(full, 1));
  assert(!tail.continues({}, 1) && !tail.continues(full, 2));
  assert(!full.continues(full, 1)); // stale/noncontiguous extent
  for (auto route : {tr::MasterRoute::AOnly, tr::MasterRoute::Unavailable}) {
    auto changed = tail;
    changed.route = route;
    assert(!changed.continues(full, 1));
  }
  for (auto coord : {&tr::MasterChunk::outputStreamEpoch, &tr::MasterChunk::structuralSequence}) {
    auto changed = tail;
    ++(changed.*coord);
    assert(!changed.continues(full, 1));
  }
  for (auto coord : {&tr::MasterSlotKey::identity, &tr::MasterSlotKey::generation,
                    &tr::MasterSlotKey::traversalRevision}) {
    for (auto slot : {0u, 1u}) {
      auto changed = tail;
      ++(changed.slots[slot].*coord);
      assert(!changed.continues(full, 1));
    }
  }
}
}

int main() {
  std::array<float, extent * 2> left{}, right{};
  for (uint32_t i = 0; i < extent; ++i) {
    left[2 * i] = .125f;
    right[2 * i] = -.25f;
    right[2 * i + 1] = (i % 2 == 0 ? .5f : -.5f);
  }
  sq_host::TransportOutput source(rate, epoch);
  sq_host::Render render(source, rate, block);
  assert(render.ready());
  auto &engine = source.engine;
  const tr::PcmWindow wa{{tr::PcmPage{left.data(), 0, extent}}, 1};
  const tr::PcmWindow wb{{tr::PcmPage{right.data(), 0, extent}}, 1};
  assert(engine.assignPaged(0, 1, a.generation, {extent, rate, a.identity}, wa));
  assert(engine.assignPaged(1, 2, b.generation, {extent, rate, b.identity}, wb));
  assert(engine.submit({tr::Operation::Play, 0, 3, a.generation}));
  assert(engine.submit({tr::Operation::Play, 1, 4, b.generation}));
  assert(engine.setMixerCrossfader(5, epoch, {a, b}, 1));
  assert(render.resume() == SQ_DEVICE_OK);
  std::array<float, (2 * block + 1) * 2> pcm{};
  assert(render.output(pcm.data(), block) && render.output(pcm.data(), block));
  auto forward = [&](uint32_t start, uint32_t frames) {
    assert(render.output(pcm.data(), frames));
    assert(render.returned_master.route == tr::MasterRoute::BOnly);
    assert(render.returned_master.endFrame == start + frames);
    assert(render.returned_master.structuralSequence == 5 && render.returned_master.outputStreamEpoch == epoch);
    assert((render.returned_master.slots == std::array<tr::MasterSlotKey, 2>{{
        {a.identity, a.generation, 1}, {b.identity, b.generation, 2}}}));
    for (uint32_t i = 0; i < frames * 2; ++i) assert(pcm[i] == right[2 * start + i]);
  };
  forward(2 * block, quantum);
  continuity(render.returned_master);
  render.pause();
  assert(render.output(pcm.data(), 2 * block + 1)); // completely zeroed, not rendered
  for (const auto sample : pcm) assert(sample == 0);
  tr::Snapshot snapshot{};
  assert(engine.snapshot(snapshot) && snapshot.renderedFrames == 2 * block + quantum);
  assert(render.returned_master.route == tr::MasterRoute::Unavailable);
  assert(render.resume() == SQ_DEVICE_OK);
  forward(2 * block + quantum, 2 * block + 1); // later, 3 wholly qualified chunks at the same frontier
  assert(render.output(pcm.data(), 0));
  assert(render.returned_master.route == tr::MasterRoute::Unavailable);
  assert(!render.output(nullptr, quantum) && render.error.load() == SQ_DEVICE_CALLBACK_FAILED);
  assert(engine.snapshot(snapshot) && snapshot.renderedFrames == 4 * block + quantum + 1);
  std::puts("exact split B output, isolated route/key/frontier/extent negatives, gated zero, empty and faulted returns, fresh recovery");
}
