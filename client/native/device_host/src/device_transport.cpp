#include "device_internal.h"
#include "device_transport_file.h"
#include "device_transport_output.h"
#include "soundq_transport_device.h"
#include "soundq_deck_mixer.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <limits>
#include <new>
#include <system_error>

namespace tr = soundq::transport;
using sq_host::TransportFile;
namespace {
std::atomic<uint64_t> last_epoch{0};
constexpr uint64_t max_sequence = std::numeric_limits<uint64_t>::max();
static_assert(SQ_TRANSPORT_MAX_PCM_FRAMES == 4 * tr::maxPcmPageFrames);
static_assert(SQ_TRANSPORT_SLOT_COUNT == 2);

bool valid_rate(uint32_t rate) { return rate >= 8000 && rate <= 192000; }
bool valid_speed(double speed) {
  return speed >= tr::minListeningSpeed && speed <= tr::maxListeningSpeed;
}
struct Source {
  std::unique_ptr<float[]> samples;
  tr::PcmWindow window;
  uint64_t identity = 0, generation = 0;
  uint64_t frames = 0;
  double base_speed = 1;
  uint32_t rate = 0;
};
struct FileReplacement {
  sq_transport_replacement_key_v1 key{};
  sq_transport_vacant_peer_v1 vacant_peer{};
  sq_transport_file_state_v1 receipt{};
  // Before commit this is unborrowed candidate storage; after commit it pins
  // the outgoing file/pages until the replacing block is acknowledged.
  std::unique_ptr<TransportFile> other;

  bool matches(const sq_transport_replacement_key_v1 &k) const {
    return key.output_stream_epoch == k.output_stream_epoch && key.slot == k.slot &&
        key.incumbent_source_id == k.incumbent_source_id && key.incumbent_generation == k.incumbent_generation &&
        key.source_id == k.source_id && key.generation == k.generation;
  }

  void reap(uint64_t complete) {
    if (!other) return;
    if (receipt.assignment_sequence) {
      if (complete < receipt.assignment_sequence) return;
      other->stop();
    } else if (receipt.phase != SQ_TRANSPORT_FILE_DRAINING) {
      return;
    }
    if (!other->join_exited()) return;
    other.reset();
    if (!receipt.assignment_sequence) {
      receipt.phase = SQ_TRANSPORT_FILE_DRAINED;
      receipt.flags = SQ_TRANSPORT_FILE_WORKER_JOINED;
    }
  }
};
struct DeckSlot {
  Source source;
  std::unique_ptr<float[]> retiring_pcm;
  std::unique_ptr<TransportFile> file;
  sq_transport_file_state_v1 last_file{};
  FileReplacement replacement;
  uint64_t last_generation = 0;
  uint64_t last_gesture = 0, top = 0, rim = 0, event_order = 0;
  bool explicit_commit = false, play_admitted = false;
  sq_transport_loop_receipt_v1 submitted_loop{}, completed_loop{};
  sq_transport_hotcue_receipt_v1 submitted_hotcue{}, completed_hotcue{}, submitted_cue{}, completed_cue{};

  void settle_loop(uint64_t complete, const tr::DeckSnapshot &deck) {
    auto &pending = submitted_loop;
    if (!pending.sequence || pending.sequence > complete) return;
    const auto &receipt = deck.performance;
    const bool applied = receipt.result == tr::PerformanceResult::Applied;
    const auto traversal = applied && (pending.operation == SQ_TRANSPORT_LOOP_OUT ||
        pending.operation == SQ_TRANSPORT_LOOP_RANGE) ? pending.sequence : pending.command_traversal_revision;
    if (receipt.sequence == pending.sequence && receipt.result != tr::PerformanceResult::None &&
        deck.identity == pending.source_id && deck.generation == pending.generation &&
        deck.traversalRevision == traversal) {
      pending.result = applied ? SQ_TRANSPORT_LOOP_APPLIED : SQ_TRANSPORT_LOOP_REFUSED;
      pending.traversal_revision = traversal;
      pending.loop_in_frame = receipt.loopIn;
      pending.loop_out_frame = receipt.loopOut;
      completed_loop = pending;
    }
    pending = {};
  }

  static void settle_coordinate(uint64_t complete, const tr::DeckSnapshot &deck,
      sq_transport_hotcue_receipt_v1 &pending, sq_transport_hotcue_receipt_v1 &settled) {
    if (!pending.sequence || pending.sequence > complete) return;
    const auto &c = pending.command;
    const auto &receipt = deck.performance;
    if (receipt.sequence == pending.sequence && receipt.result != tr::PerformanceResult::None &&
        deck.identity == c.source_id && deck.generation == c.generation) {
      // Exact command result, not the live traversal: a later Seek/Top Begin
      // can change traversal without replacing this Engine performance result.
      const bool applied = receipt.result == tr::PerformanceResult::Applied;
      pending.result = applied ? SQ_TRANSPORT_HOTCUE_APPLIED : SQ_TRANSPORT_HOTCUE_REFUSED;
      pending.traversal_revision = applied ? pending.sequence : c.traversal_revision;
      pending.reserved = applied && c.reserved == SQ_TRANSPORT_CUE_PRESS && deck.cueReturnFrame >= 0 ? 1u : 0u;
      settled = pending;
    }
    pending = {};
  }

  void settle_coordinates(uint64_t complete, const tr::DeckSnapshot &deck) {
    settle_coordinate(complete, deck, submitted_hotcue, completed_hotcue);
    settle_coordinate(complete, deck, submitted_cue, completed_cue);
  }

  void settle_window(uint64_t complete) {
    if (!file || !file->window_sequence || complete < file->window_sequence) return;
    auto &s = file->state;
    // Initial assignment is unconditional. A replacement has its own result,
    // which the post-block FIFO receipt makes readable (and safe to reuse).
    if (file->window_sequence == s.assignment_sequence || file->window_result == tr::WindowResult::Applied) {
      file->committed = file->submitted;
      s.window_first_frame = file->committed.first * TransportFile::page_frames;
      s.window_end_frame = std::min(s.source_frames,
          (file->committed.first + file->committed.count) * TransportFile::page_frames);
    }
    file->submitted = {};
    file->window_sequence = 0;
  }
  const sq_transport_file_state_v1 &file_state() const { return file ? file->state : last_file; }
};
}

struct sq_transport_device {
  const uint64_t owner;
  const uint32_t rate, block;
  std::array<DeckSlot, SQ_TRANSPORT_SLOT_COUNT> slots;
  sq_host::TransportOutput output; // destroyed before its borrowed PCM or file pages
  sq_device *device = nullptr;
  bool opened = false, headphone_attempted = false;
  uint32_t failed_open = SQ_DEVICE_OK;
  int32_t failed_open_native = 0;
  uint64_t sequence = 0, structural = 0;
  uint32_t service_first = SQ_TRANSPORT_SLOT_A;
  tr::MixerReceipt completed_mixer{};
  uint64_t last_armed[SQ_TRANSPORT_SLOT_COUNT]{};
  uint64_t pending_stem = 0;
  tr::WindowResult stem_result{}; // Engine owns writes until the exact post-block ACK
  tr::MixerReceipt completed_stem{};

  sq_transport_device(uint64_t owner_id, uint32_t hz, uint32_t frames, uint64_t epoch)
      : owner(owner_id), rate(hz), block(frames), output(hz, epoch) {}

  uint32_t device_result() const { return device ? static_cast<uint32_t>(sq_device_error(device)) : failed_open; }
  bool pending() const { return output.engine.completedStructuralSequence() != structural; }
  bool started() const { return opened && device->started && device_result() == SQ_DEVICE_OK; }
  void settle_mixer(uint64_t complete, const tr::MixerReceipt &receipt) {
    if (receipt.sequence > completed_mixer.sequence && receipt.sequence <= complete)
      completed_mixer = receipt;
  }
  void settle_stem(uint64_t complete) {
    if (!pending_stem || pending_stem > complete) return;
    const bool applied = stem_result == tr::WindowResult::Applied;
    completed_stem = {pending_stem, output.epoch, applied ? tr::MixerResult::Applied : tr::MixerResult::Refused};
    pending_stem = 0;
  }
  // At most one outstanding structural operation across both decks.
  bool submit(uint32_t slot, tr::Operation op, uint64_t gesture = 0, double value = 0) {
    const auto &d = slots[slot];
    const bool settle_held_pace_at_end = d.file &&
        (op == tr::Operation::EndScratch || op == tr::Operation::CancelScratch);
    if (!output.engine.submit({op, slot, sequence + 1, d.source.generation, gesture, {}, value,
                               settle_held_pace_at_end}))
      return false;
    structural = ++sequence;
    return true;
  }
  bool move(uint32_t slot, uint64_t gesture, uint64_t time, double speed) {
    if (!output.engine.move({slot, slots[slot].source.generation, gesture, sequence + 1, time, speed}))
      return false;
    ++sequence;
    return true;
  }
  bool step_pace(uint32_t slot, double speed) {
    // Unprocessed PCM at every pace. Only the settled file window may be
    // republished by this immediate pitch-coupled step.
    const auto &d = slots[slot];
    const auto window = d.file ? d.file->window(d.file->committed) : d.source.window;
    if (!output.engine.publishWindowRate(slot, sequence + 1, d.source.generation, window, speed))
      return false;
    structural = ++sequence;
    return true;
  }
};

struct sq_transport_master_reader_v1 {
  uint64_t owner, epoch;
  std::shared_ptr<sq_host::MasterContributions> queue;
};

namespace {
sq_transport_result check(const sq_transport_device *host, uint64_t owner) {
  if (!host || !owner) return SQ_TRANSPORT_INVALID;
  return host->owner == owner ? SQ_TRANSPORT_OK : SQ_TRANSPORT_WRONG_OWNER;
}

sq_transport_result check_deck_traversal(const tr::DeckSnapshot &deck, const tr::MasterSlotKey &key) {
  if (deck.identity != key.identity || deck.generation != key.generation) return SQ_TRANSPORT_STALE_SOURCE;
  if (deck.traversalRevision != key.traversalRevision) return SQ_TRANSPORT_STALE_TRAVERSAL;
  return SQ_TRANSPORT_OK;
}

sq_transport_result attach_file(sq_transport_device *h, uint64_t owner, uint32_t slot,
    uint64_t id, uint64_t gen, TransportFile::Input &input, double base, bool explicit_commit) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (slot >= SQ_TRANSPORT_SLOT_COUNT || !id || !gen || !valid_speed(base) ||
      (input.fd < 0 && !input.path)) return SQ_TRANSPORT_INVALID;
  if (input.path && (input.path[0] != '/' ||
      strnlen(input.path, SQ_TRANSPORT_FILE_MAX_PATH_BYTES + 1) > SQ_TRANSPORT_FILE_MAX_PATH_BYTES))
    return SQ_TRANSPORT_INVALID;
  auto &d = h->slots[slot];
  if (gen <= d.last_generation) return SQ_TRANSPORT_STALE_SOURCE;
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (d.file || d.replacement.other || (!explicit_commit && h->pending())) return SQ_TRANSPORT_BUSY;
  if (d.source.identity) return SQ_TRANSPORT_BAD_STATE;
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  if (!h->pending()) d.retiring_pcm.reset();
  try {
    auto next = std::make_unique<TransportFile>(input, id, gen, base);
    next->start();
    d.file = std::move(next);
  } catch (const std::bad_alloc &) {
    return SQ_TRANSPORT_NO_MEMORY;
  } catch (const std::system_error &) {
    return SQ_TRANSPORT_EXHAUSTED;
  }
  d.explicit_commit = explicit_commit;
  d.play_admitted = false;
  d.last_generation = gen;
  return SQ_TRANSPORT_OK;
}

// Caller holds the one host-wide structural admission and has established
// file readiness. Keep the mailbox's pages reserved on any Engine refusal.
sq_transport_result bind_file(sq_transport_device &h, uint32_t slot, TransportFile &f) {
  auto &d = h.slots[slot];
  auto &s = f.state;
  const auto &reply = *f.ready;
  if (h.sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  // Only explicitly committed v2 raw files opt into the finite DJ mode.
  // The legacy file path and copied PCM retain their existing capabilities.
  const tr::PagedSource extent{reply.frames, reply.rate, s.source_id, f.base_speed, d.explicit_commit};
  const auto window = f.window(reply.plan);
  if (!h.output.engine.assignPaged(slot, h.sequence + 1, s.generation, extent, window))
    return SQ_TRANSPORT_CORE_REJECTED;
  s.assignment_sequence = f.window_sequence = h.structural = ++h.sequence;
  if (d.explicit_commit) s.phase = SQ_TRANSPORT_FILE_BUFFERING;
  d.source = {nullptr, {}, s.source_id, s.generation, s.source_frames, f.base_speed, reply.rate};
  f.submitted = reply.plan;
  f.ready.reset();
  f.work_pending = false;
  return SQ_TRANSPORT_OK;
}

bool same_cue_window(const sq_transport_hotcue_command_v1 &press, const sq_transport_hotcue_command_v1 &c) {
  return press.output_stream_epoch == c.output_stream_epoch && press.slot == c.slot &&
      press.source_id == c.source_id && press.generation == c.generation &&
      press.traversal_revision == c.traversal_revision && press.target_frame == c.target_frame;
}

bool hotcue_refill_due(const TransportFile &f, const tr::DeckSnapshot &deck) {
  const auto end = f.state.window_end_frame;
  return !f.loop_window_pinned && deck.playing && end < f.state.source_frames &&
      (!f.committed.covers(deck.sourceFrame, f.state.source_frames) ||
       deck.sourceFrame + TransportFile::page_frames >= end);
}

void harvest_hotcue_window(TransportFile &f) {
  if (!f.hotcue_window) return;
  TransportFile::Reply reply;
  if (!f.ready && f.harvest(reply)) f.ready = reply;
  if (!f.ready) return; // Even a cancelled read owns its write bank until it exits.
  if (f.ready->status != SQ_FILE_OK) f.hotcue_window.reset(); // ordinary decoder failure path
  else if (!f.hotcue_window->wanted) {
    f.ready.reset();
    f.hotcue_window.reset();
    f.work_pending = false;
  }
}

// Successful staging remains private, never the ordinary refill candidate.
// A worker that failed has exited: pass its failure to the ordinary file owner
// rather than returning its bank to a decoder which can no longer accept jobs.
void harvest_cue_window(TransportFile &f) {
  if (!f.cue_window) return;
  TransportFile::Reply reply;
  if (!f.ready && f.harvest(reply)) f.ready = reply;
  if (!f.ready) return;
  if (f.ready->status != SQ_FILE_OK) f.cue_window.reset();
  else if (!f.cue_window->wanted) {
    f.ready.reset();
    f.cue_window.reset();
    f.work_pending = false;
  }
}

sq_transport_result pump_file(sq_transport_device &h, uint32_t slot, uint64_t complete,
                              const tr::DeckSnapshot &deck) {
  auto &d = h.slots[slot];
  d.replacement.reap(complete);
  if (!d.file) return SQ_TRANSPORT_OK;
  auto &f = *d.file;
  auto &s = f.state;
  if (f.retiring) {
    if (!(s.flags & SQ_TRANSPORT_FILE_WORKER_JOINED) && f.join_exited())
      s.flags |= SQ_TRANSPORT_FILE_WORKER_JOINED;
    if (!(s.flags & SQ_TRANSPORT_FILE_WORKER_JOINED) || complete < s.retire_sequence ||
        (!d.explicit_commit && h.pending()))
      return SQ_TRANSPORT_OK;
    s.phase = SQ_TRANSPORT_FILE_DRAINED;
    s.window_first_frame = s.window_end_frame = 0;
    d.last_file = s;
    d.source = {};
    d.submitted_loop = d.completed_loop = {};
    d.submitted_hotcue = d.completed_hotcue = d.submitted_cue = d.completed_cue = {};
    d.file.reset();
    return SQ_TRANSPORT_OK;
  }
  d.settle_window(complete);
  d.settle_loop(complete, deck);
  d.settle_coordinates(complete, deck);
  const bool idle = complete == h.structural;
  const bool assigned = deck.generation == s.generation && deck.identity == s.source_id;
  if (assigned) {
    // A conditional entrance may have been consumed without applying Play.
    if (deck.appliedPlaySequence && deck.appliedPlaySequence <= complete) d.play_admitted = true;
    const bool missing = !f.committed.covers(deck.sourceFrame, s.source_frames);
    s.flags = (missing ? static_cast<uint32_t>(SQ_TRANSPORT_FILE_NO_DATA) : 0u) |
              (deck.heldZero ? static_cast<uint32_t>(SQ_TRANSPORT_FILE_HELD_ZERO) : 0u);
    s.missing_pcm_frames = deck.missingPcmFrames;
    if (s.phase != SQ_TRANSPORT_FILE_FAILED && complete >= s.assignment_sequence) {
      // The callback snapshot can lead its block ACK and show the jump before
      // its worker bank has become the committed window.
      const bool early_jump = f.window_sequence && (f.window_sequence == d.submitted_cue.sequence ||
          f.window_sequence == d.submitted_loop.sequence) &&
          deck.traversalRevision == f.window_sequence && complete < f.window_sequence;
      s.phase = !early_jump && !missing && complete >= f.seek_sequence ?
          SQ_TRANSPORT_FILE_READY : SQ_TRANSPORT_FILE_BUFFERING;
    }
  }
  if (f.hotcue_window) {
    auto &stage = *f.hotcue_window;
    if (!assigned || stage.command.traversal_revision != deck.traversalRevision ||
        stage.play_sequence != deck.appliedPlaySequence || stage.playing != deck.playing ||
        deck.scratching || hotcue_refill_due(f, deck)) stage.wanted = false;
    harvest_hotcue_window(f);
    if (f.hotcue_window) return SQ_TRANSPORT_OK; // private reply is not normal refill
  }
  if (f.cue_window) {
    auto &staged = *f.cue_window;
    if (!assigned || staged.press.traversal_revision != deck.traversalRevision ||
        staged.play_sequence != deck.appliedPlaySequence || staged.playing != deck.playing ||
        d.top || d.rim || deck.cueReturnFrame >= 0 || hotcue_refill_due(f, deck)) staged.wanted = false;
    harvest_cue_window(f);
    if (f.cue_window) return SQ_TRANSPORT_OK; // the private job still owns these pages
  }
  f.harvest_loop();
  if (f.loop_read) return SQ_TRANSPORT_OK; // worker still owns its reserved slots
  // OUT and explicit range reserve the acknowledged descriptor from admission, before
  // the callback can see it. Existing jobs only write disjoint fresh slots;
  // leave their replies reserved, without publishing or reacting to them.
  // A newer snapshot may expose a clear before its block has returned.
  if (f.loop_window_pinned && s.phase != SQ_TRANSPORT_FILE_FAILED &&
      !(f.ready && f.ready->status != SQ_FILE_OK)) {
    if (!idle || !assigned || deck.performance.loopOut >= 0) return SQ_TRANSPORT_OK;
    f.loop_window_pinned = false;
  }
  // Harvest independently of the peer and the callback FIFO. Initial pages
  // can sit indefinitely in PRIMED without lending any pointer to the Engine.
  TransportFile::Reply reply;
  const bool may_harvest = idle || (d.explicit_commit && !s.assignment_sequence);
  if (may_harvest && f.work_pending && !f.ready && f.harvest(reply)) f.ready = reply;
  if (f.ready && may_harvest) {
    if (f.ready->status != SQ_FILE_OK) {
      s.decoder_status = f.ready->status;
      s.failure_frame = f.ready->failure_frame;
      s.phase = SQ_TRANSPORT_FILE_FAILED;
      f.ready.reset();
      f.work_pending = false;
    } else if (!s.assignment_sequence) {
      s.source_frames = f.ready->frames;
      s.source_rate_hz = f.ready->rate;
      if (idle && h.started() && !d.explicit_commit) return bind_file(h, slot, f);
      s.phase = SQ_TRANSPORT_FILE_PRIMED;
    } else if (idle && h.started()) {
      const auto &plan = f.ready->plan;
      bool publish = assigned && plan.covers(deck.sourceFrame, s.source_frames);
      if (publish && plan.ahead) {
        // Keep early PCM private. Do not evict turnaround coverage or take
        // the shared command frontier until the normal window would slide.
        const auto due = TransportFile::around(s.source_frames, deck.sourceFrame, deck.rate < 0, f.committed);
        const bool reverse = plan.first < f.committed.first;
        if (due.same(f.committed) && deck.scratching && deck.playing &&
            (reverse ? deck.rate < 0 : deck.rate > 0)) return SQ_TRANSPORT_OK;
        publish = reverse ? due.first < f.committed.first : due.first > f.committed.first;
      }
      if (publish) {
        if (h.sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
        const auto window = f.window(plan);
        if (!h.output.engine.publishCoveringWindow(slot, h.sequence + 1, s.generation, window, f.window_result))
          return SQ_TRANSPORT_CORE_REJECTED;
        f.submitted = plan;
        f.window_sequence = h.structural = ++h.sequence;
      }
      // A newer seek or scratch may pass the reply; never displace known-good
      // coverage with a stale plan. Unborrowed pages are reusable in either case.
      f.ready.reset();
      f.work_pending = false;
      if (h.structural != complete) return SQ_TRANSPORT_OK;
    }
  }
  if (s.phase == SQ_TRANSPORT_FILE_FAILED) {
    if (h.started() && idle && s.assignment_sequence && !f.fault_paused) {
      if (h.sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
      if (!h.submit(slot, tr::Operation::PauseRestorePace, d.top, d.source.base_speed))
        return SQ_TRANSPORT_CORE_REJECTED;
      d.top = d.rim = 0;
      f.fault_paused = true;
    }
    return SQ_TRANSPORT_OK;
  }
  if (!idle || !assigned || f.work_pending || !f.committed.count || !h.started()) return SQ_TRANSPORT_OK;
  const auto plan = f.refill(deck);
  if (!plan.same(f.committed)) {
    f.work_pending = true;
    f.request(plan);
  }
  return SQ_TRANSPORT_OK;
}

sq_transport_snapshot_v1 snapshot_common(const sq_transport_device &h, uint64_t complete,
                                         const tr::Snapshot &snapshot) {
  sq_transport_snapshot_v1 out{};
  out.owner = h.owner; out.output_stream_epoch = h.output.epoch;
  out.rendered_frames = snapshot.renderedFrames;
  out.completed_structural_sequence = complete;
  out.accepted_structural_sequence = h.structural;
  out.device_result = h.device_result();
  out.native_error = h.device ? sq_device_native_error(h.device) : h.failed_open_native;
  if (h.opened) out.transport_flags |= SQ_TRANSPORT_OUTPUT_OPEN;
  if (h.opened && h.device->started && out.device_result == SQ_DEVICE_OK)
    out.transport_flags |= SQ_TRANSPORT_OUTPUT_STARTED;
  return out;
}

void fill_snapshot(DeckSlot &d, const tr::DeckSnapshot &deck, sq_transport_snapshot_v1 &out) {
  if (out.completed_structural_sequence == out.accepted_structural_sequence) d.retiring_pcm.reset();
  out.source_id = deck.identity; out.generation = deck.generation;
  out.last_move_sequence = deck.lastMoveSequence;
  out.traversal_revision = deck.traversalRevision;
  out.top_gesture = deck.gesture; out.rim_gesture = d.rim;
  out.accepted_source_id = d.source.identity; out.accepted_generation = d.source.generation;
  out.natural_end_count = deck.naturalEndCount;
  out.natural_end_source_id = deck.naturalEndIdentity;
  out.natural_end_generation = deck.naturalEndGeneration;
  out.natural_end_traversal_revision = deck.naturalEndTraversalRevision;
  out.natural_end_output_stream_epoch = deck.naturalEndOutputStreamEpoch;
  out.source_frame = deck.sourceFrame; out.rate = deck.rate;
  out.playing = deck.playing;
  if (deck.heldZero) out.transport_flags |= SQ_TRANSPORT_TOP_AT_ZERO;
  if (deck.cueReturnFrame >= 0) out.transport_flags |= SQ_TRANSPORT_CUE_HELD;
}

sq_transport_mixer_receipt_v1 mixer_receipt(uint64_t complete, const tr::MixerReceipt &receipt) {
  sq_transport_mixer_receipt_v1 out{receipt.sequence, receipt.outputStreamEpoch, complete, 0, 0};
  switch (receipt.result) {
    case tr::MixerResult::None: out.result = SQ_TRANSPORT_MIXER_NONE; break;
    case tr::MixerResult::Applied: out.result = SQ_TRANSPORT_MIXER_APPLIED; break;
    case tr::MixerResult::Refused: out.result = SQ_TRANSPORT_MIXER_REFUSED; break;
  }
  return out;
}

sq_transport_terminal_slot_v1 terminal_slot(const DeckSlot &d, const tr::DeckSnapshot &deck, uint64_t epoch) {
  sq_transport_terminal_slot_v1 out{};
  if ((d.file && d.file->retiring) || deck.identity != d.source.identity ||
      (deck.identity && deck.generation != d.source.generation)) {
    out.state = SQ_TRANSPORT_TERMINAL_SLOT_RETIRED;
  } else if (!deck.identity) {
    out.state = SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED;
  } else if (d.file && d.file->state.phase == SQ_TRANSPORT_FILE_FAILED) {
    out.state = SQ_TRANSPORT_TERMINAL_SLOT_UNAVAILABLE;
  } else {
    out.source_id = deck.identity;
    out.generation = deck.generation;
    out.traversal_revision = deck.traversalRevision;
    out.source_frame = deck.sourceFrame;
    out.source_rate_hz = d.source.rate;
    out.state = SQ_TRANSPORT_TERMINAL_SLOT_CURRENT;
    const bool ended = !deck.playing && deck.naturalEndCount && deck.naturalEndIdentity == deck.identity &&
        deck.naturalEndGeneration == deck.generation && deck.naturalEndTraversalRevision == deck.traversalRevision &&
        deck.naturalEndOutputStreamEpoch == epoch;
    if (deck.cueReturnFrame >= 0) out.intent = SQ_TRANSPORT_TERMINAL_INTENT_PAUSED;
    else if (deck.scratching) out.intent = SQ_TRANSPORT_TERMINAL_INTENT_SCRATCH;
    else if (ended) out.intent = SQ_TRANSPORT_TERMINAL_INTENT_ENDED;
    else out.intent = deck.playing ? SQ_TRANSPORT_TERMINAL_INTENT_PLAYING : SQ_TRANSPORT_TERMINAL_INTENT_PAUSED;
  }
  return out;
}

// Only called after callback and platform drain. This snapshot is read-only:
// no live device, worker polling, queued-command admission or PCM reclamation.
sq_transport_close_outcome_v1 terminal_close(const sq_transport_device &h, const sq_host::DeviceDrainState &device) {
  sq_transport_close_outcome_v1 out{};
  out.owner = h.owner;
  out.output_stream_epoch = h.output.epoch;
  out.output_rate_hz = h.rate;
  out.drained = 1;
  out.device_result = device.result;
  out.native_error = device.native_error;
  if (device.result != SQ_DEVICE_OK) {
    out.terminal_state = SQ_TRANSPORT_TERMINAL_DEVICE_FAULT;
    return out;
  }
  out.accepted_structural_sequence = h.structural;
  out.completed_structural_sequence = h.output.engine.completedStructuralSequence();
  tr::Snapshot snapshot;
  if (!h.output.engine.snapshot(snapshot)) {
    out.terminal_state = SQ_TRANSPORT_TERMINAL_SNAPSHOT_UNAVAILABLE;
    return out;
  }
  if (!snapshot.renderedFrames) {
    out.terminal_state = SQ_TRANSPORT_TERMINAL_NO_RENDER;
    return out;
  }
  out.terminal_state = SQ_TRANSPORT_TERMINAL_OBSERVED;
  out.rendered_frames = snapshot.renderedFrames;
  for (uint32_t slot = 0; slot < SQ_TRANSPORT_SLOT_COUNT; ++slot)
    out.slots[slot] = terminal_slot(h.slots[slot], snapshot.decks[slot], out.output_stream_epoch);
  const auto &receipt = snapshot.mixer;
  out.mixer = mixer_receipt(out.completed_structural_sequence,
      receipt.sequence <= out.completed_structural_sequence && receipt.outputStreamEpoch == out.output_stream_epoch
          ? receipt : tr::MixerReceipt{});
  out.on_air = SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER;
  // Bind the certificate to this drained device's final returned master data,
  // the same snapshot's keys/cursors, and the acknowledged command frontier.
  const auto &master = device.returned_master;
  const auto matches = [&](uint32_t slot) {
    const auto &deck = out.slots[slot];
    return deck.state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT &&
        master.slots[slot] == tr::MasterSlotKey{deck.source_id, deck.generation, deck.traversal_revision};
  };
  const bool ordinary = snapshot.decks[0].cueReturnFrame < 0 && snapshot.decks[1].cueReturnFrame < 0;
  if (ordinary &&
      master.endFrame == out.rendered_frames && master.outputStreamEpoch == out.output_stream_epoch &&
      master.structuralSequence == out.completed_structural_sequence &&
      out.completed_structural_sequence == out.accepted_structural_sequence &&
      matches(0) && matches(1)) {
    if (master.route == tr::MasterRoute::AOnly) out.on_air = SQ_TRANSPORT_TERMINAL_ON_AIR_A_ONLY;
    if (master.route == tr::MasterRoute::BOnly) out.on_air = SQ_TRANSPORT_TERMINAL_ON_AIR_B_ONLY;
  }
  // Only a complete returned discrete callback can supply this receipt;
  // do not elevate ordinary keyed EOFs or the last unreturned Engine pull.
  const auto &ended = device.returned_a_end;
  const auto &span = ended.span;
  const auto &a = snapshot.decks[0];
  if (ordinary && ended.eofCount && ended.eofCount == a.naturalEndCount &&
      ended.crossingFrame > span.firstFrame && ended.crossingFrame <= span.endFrame &&
      span.endFrame == out.rendered_frames && span.outputStreamEpoch == out.output_stream_epoch &&
      span.structuralSequence == out.completed_structural_sequence &&
      out.completed_structural_sequence == out.accepted_structural_sequence &&
      out.slots[0].state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT &&
      out.slots[0].intent == SQ_TRANSPORT_TERMINAL_INTENT_ENDED &&
      out.slots[0].source_frame == static_cast<double>(h.slots[0].source.frames) &&
      (out.slots[1].state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT ||
       out.slots[1].state == SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED)) {
    const auto same_key = [&](uint32_t slot) {
      const auto &d = snapshot.decks[slot];
      return span.slots[slot] == tr::MasterSlotKey{d.identity, d.generation, d.traversalRevision};
    };
    if (same_key(0) && same_key(1)) out.on_air = SQ_TRANSPORT_TERMINAL_ON_AIR_A_NATURAL_END;
  }
  return out;
}

bool has_vacant_storage(const DeckSlot &b) {
  return !b.file && !b.replacement.other && !b.retiring_pcm && !b.source.identity;
}

sq_transport_result replacement_key(const sq_transport_device *h, uint64_t owner,
                                    const sq_transport_replacement_key_v1 *key) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!key || key->reserved || key->slot >= SQ_TRANSPORT_SLOT_COUNT || !key->output_stream_epoch ||
      !key->incumbent_source_id || !key->incumbent_generation || !key->source_id || !key->generation)
    return SQ_TRANSPORT_INVALID;
  if (key->output_stream_epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  return SQ_TRANSPORT_OK;
}

bool same_vacancy(const sq_transport_vacant_peer_v1 &a, const sq_transport_vacant_peer_v1 &b) {
  return a.output_stream_epoch == b.output_stream_epoch &&
      a.callback_generation == b.callback_generation && a.accepted_generation == b.accepted_generation;
}

sq_transport_result read_vacancy(const sq_transport_device &h, uint64_t epoch, sq_transport_vacant_peer_v1 &out) {
  if (epoch != h.output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  if (h.device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (!h.started()) return SQ_TRANSPORT_BAD_STATE;
  if (h.pending()) return SQ_TRANSPORT_BUSY;
  const auto &b = h.slots[SQ_TRANSPORT_SLOT_B];
  if (!has_vacant_storage(b)) return SQ_TRANSPORT_BAD_STATE;
  tr::Snapshot snapshot;
  if (!h.output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  const auto &deck = snapshot.decks[SQ_TRANSPORT_SLOT_B];
  if (!snapshot.renderedFrames || deck.identity) return SQ_TRANSPORT_BAD_STATE;
  out = {epoch, deck.generation, b.last_generation};
  return SQ_TRANSPORT_OK;
}

sq_transport_result check_vacancy(const sq_transport_device &h, const sq_transport_vacant_peer_v1 &peer) {
  if (peer.output_stream_epoch != h.output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  // Changes even if B was staged then joined without ever reaching render.
  if (peer.accepted_generation != h.slots[SQ_TRANSPORT_SLOT_B].last_generation)
    return SQ_TRANSPORT_STALE_SOURCE;
  sq_transport_vacant_peer_v1 current{};
  const auto status = read_vacancy(h, peer.output_stream_epoch, current);
  if (status != SQ_TRANSPORT_OK) return status;
  return same_vacancy(peer, current) ? SQ_TRANSPORT_OK : SQ_TRANSPORT_STALE_SOURCE;
}

bool has_incumbent(const DeckSlot &d, const sq_transport_replacement_key_v1 &key) {
  return d.source.identity == key.incumbent_source_id && d.source.generation == key.incumbent_generation;
}

sq_transport_vacant_a_continue_v1 vacant_a_continue(const sq_transport_device &h,
    const sq_host::DeviceDrainState &device, const sq_transport_close_outcome_v1 &terminal,
    const sq_transport_vacant_a_continue_key_v1 &key) {
  const auto &a = h.slots[SQ_TRANSPORT_SLOT_A], &b = h.slots[SQ_TRANSPORT_SLOT_B];
  const auto &slot = terminal.slots[SQ_TRANSPORT_SLOT_A];
  const auto &master = device.returned_vacant_a;
  if (terminal.terminal_state != SQ_TRANSPORT_TERMINAL_OBSERVED ||
      terminal.on_air != SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER ||
      terminal.slots[SQ_TRANSPORT_SLOT_B].state != SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED ||
      master.outputStreamEpoch != key.peer.output_stream_epoch || master.endFrame != terminal.rendered_frames ||
      master.firstFrame >= master.endFrame || !(master.gain > 0) || !std::isfinite(master.gain) ||
      master.structuralSequence != key.structural_sequence ||
      terminal.accepted_structural_sequence != key.structural_sequence ||
      terminal.completed_structural_sequence != key.structural_sequence ||
      slot.state != SQ_TRANSPORT_TERMINAL_SLOT_CURRENT || slot.intent != SQ_TRANSPORT_TERMINAL_INTENT_PLAYING ||
      slot.source_id != key.source_id || slot.generation != key.generation || slot.traversal_revision != key.traversal_revision ||
      !(master.a == tr::MasterSlotKey{key.source_id, key.generation, key.traversal_revision}) ||
      !(slot.source_frame > 0 && slot.source_frame < a.source.frames) ||
      !a.explicit_commit || !a.file || a.top || a.rim ||
      (a.replacement.other && !a.replacement.receipt.assignment_sequence) || !has_vacant_storage(b) ||
      master.bGeneration != key.peer.callback_generation || b.last_generation != key.peer.accepted_generation)
    return {};
  return {key.peer, master.firstFrame, master.gain, static_cast<uint32_t>(master.endFrame - master.firstFrame), 1};
}

sq_transport_result close_transport(sq_transport_device **host, uint64_t owner,
    uint64_t epoch, sq_transport_close_outcome_v1 *out,
    const sq_transport_vacant_a_continue_key_v1 *key = nullptr,
    sq_transport_vacant_a_continue_v1 *certificate = nullptr) {
  if (!host) return SQ_TRANSPORT_INVALID;
  auto *h = *host;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (out && epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  // Drain even on semantic refusal, but never let the last callback complete
  // a pending frontier or B retirement and thereby admit this request.
  if (key && (key->structural_sequence != h->structural || check_vacancy(*h, key->peer) != SQ_TRANSPORT_OK))
    key = nullptr;
  sq_host::DeviceDrainState device{h->failed_open, h->failed_open_native};
  if (sq_host::close_device(h->device, out ? &device : nullptr) != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  h->device = nullptr;
  const auto terminal = out ? terminal_close(*h, device) : sq_transport_close_outcome_v1{};
  const auto vacant_a = key ? vacant_a_continue(*h, device, terminal, *key) : sq_transport_vacant_a_continue_v1{};
  for (auto &d : h->slots) {
    if (d.file) d.file->stop();
    if (d.replacement.other) d.replacement.other->stop();
  }
  delete h;
  *host = nullptr;
  if (out) *out = terminal;
  if (certificate) *certificate = vacant_a;
  return SQ_TRANSPORT_OK;
}
}

extern "C" {
sq_transport_result sq_transport_stem_submit_v1(sq_transport_device *h,
    uint64_t owner, const sq_transport_stem_command_v1 *c, uint64_t *sequence) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!c || c->slot >= SQ_TRANSPORT_SLOT_COUNT || !c->source || !c->generation ||
      !c->assignment || !c->traversal || c->operation > SQ_TRANSPORT_STEM_RETIRE) return SQ_TRANSPORT_INVALID;
  if (c->epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  if (!h->started()) return SQ_TRANSPORT_BAD_STATE;
  const auto complete = h->output.engine.completedStructuralSequence();
  if (complete != h->structural) return SQ_TRANSPORT_BUSY;
  h->settle_stem(complete);
  const auto &slot = h->slots[c->slot];
  if (!slot.explicit_commit || !slot.file || slot.file->retiring ||
      slot.source.identity != c->source || slot.source.generation != c->generation ||
      slot.file->state.assignment_sequence != c->assignment) return SQ_TRANSPORT_STALE_SOURCE;
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  const auto &deck = snapshot.decks[c->slot];
  if (deck.identity != c->source || deck.generation != c->generation) return SQ_TRANSPORT_STALE_SOURCE;
  if (deck.traversalRevision != c->traversal) return SQ_TRANSPORT_STALE_TRAVERSAL;
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  h->settle_mixer(complete, snapshot.mixer);
  auto &engine = h->output.engine;
  const auto next = h->sequence + 1;
  const auto id = static_cast<tr::MixerDeck>(c->slot);
  const tr::MixerAssignment assignment{c->source, c->generation};
  tr::SignedStemPage page{c->source_frames, c->first_frame, c->frames, {}, c->traversal};
  if (c->operation == SQ_TRANSPORT_STEM_BIND || c->operation == SQ_TRANSPORT_STEM_REFILL)
    std::copy_n(c->samples, page.samples.size(), page.samples.begin());
  bool admitted = false;
  auto &result = h->stem_result;
  result = {};
  switch (c->operation) {
    case SQ_TRANSPORT_STEM_BIND:
      admitted = engine.bindSignedStemPage(next, c->epoch, id, assignment, c->binding, page, &result);
      break;
    case SQ_TRANSPORT_STEM_REFILL:
      admitted = engine.refillSignedStemPage(next, c->epoch, id, assignment, c->binding, page, result);
      break;
    case SQ_TRANSPORT_STEM_GAIN:
      admitted = engine.setSignedStemGain(next, c->epoch, id, assignment, c->binding,
                                           static_cast<tr::SignedStemChannel>(c->channel), c->gain, &result);
      break;
    case SQ_TRANSPORT_STEM_RETIRE:
      admitted = engine.retireSignedStemPage(next, c->epoch, id, assignment, c->binding, &result);
      break;
  }
  if (!admitted) return SQ_TRANSPORT_CORE_REJECTED;
  h->pending_stem = next;
  *sequence = h->structural = ++h->sequence;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_stem_read_v1(sq_transport_device *h, uint64_t owner,
    uint64_t sequence, sq_transport_mixer_receipt_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!sequence) return SQ_TRANSPORT_INVALID;
  const auto complete = h->output.engine.completedStructuralSequence();
  h->settle_stem(complete);
  if (sequence == h->pending_stem) return SQ_TRANSPORT_BUSY;
  if (sequence != h->completed_stem.sequence) return SQ_TRANSPORT_STALE_SOURCE;
  *out = mixer_receipt(complete, h->completed_stem);
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_wet_enable_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_wet_scope_v1 *s, uint64_t *token) {
  if (!token) return SQ_TRANSPORT_INVALID;
  *token = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!s || !s->epoch || (!s->slots[0].binding && !s->slots[1].binding)) return SQ_TRANSPORT_INVALID;
  if (s->epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  if (!h->started()) return SQ_TRANSPORT_BAD_STATE;
  const auto complete = h->output.engine.completedStructuralSequence();
  if (complete != h->structural) return SQ_TRANSPORT_BUSY;
  if (s->structural_sequence != complete) return SQ_TRANSPORT_STALE_TRAVERSAL;
  if (complete > (UINT64_MAX >> 3)) return SQ_TRANSPORT_EXHAUSTED;
  h->settle_stem(complete);
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  tr::SignedWetScope scope{complete, s->epoch, {}};
  for (unsigned i = 0; i < SQ_TRANSPORT_SLOT_COUNT; ++i) {
    const auto &key = s->slots[i];
    const auto &deck = snapshot.decks[i];
    const auto &slot = h->slots[i];
    if (key.source != deck.identity || key.generation != deck.generation) return SQ_TRANSPORT_STALE_SOURCE;
    if (key.traversal != deck.traversalRevision) return SQ_TRANSPORT_STALE_TRAVERSAL;
    if (key.source) {
      if (!slot.explicit_commit || !slot.file || slot.file->retiring || slot.file->state.phase == SQ_TRANSPORT_FILE_FAILED ||
          slot.file->state.assignment_sequence != key.assignment) return SQ_TRANSPORT_STALE_SOURCE;
    } else if (key.assignment || key.binding) return SQ_TRANSPORT_INVALID;
    if (key.binding) {
      if (deck.signedStemBinding != key.binding || deck.signedStemTraversal != key.traversal ||
          key.binding <= h->last_armed[i] || !deck.playing || deck.cueReturnFrame >= 0 ||
          deck.performance.loopOut >= 0 || deck.scratching || slot.rim || deck.rate != 1 ||
          deck.sourceFrame < 0 || deck.sourceFrame >= slot.source.frames) return SQ_TRANSPORT_BAD_STATE;
      const auto first = static_cast<uint64_t>(deck.sourceFrame);
      const auto next = std::min(first + 1, slot.source.frames - 1);
      if (first < deck.signedStemFirst || next >= deck.signedStemEnd) return SQ_TRANSPORT_BAD_STATE;
    }
    scope.slots[i] = {{key.source, key.generation, key.traversal}, key.assignment, key.binding};
  }
  if (!h->output.wet.arm(scope)) return SQ_TRANSPORT_BAD_STATE;
  for (unsigned i = 0; i < SQ_TRANSPORT_SLOT_COUNT; ++i)
    if (s->slots[i].binding) h->last_armed[i] = s->slots[i].binding;
  *token = scope.token;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_wet_current_v1(sq_transport_device *h, uint64_t owner,
    uint64_t epoch, uint64_t token) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!token || !epoch) return SQ_TRANSPORT_INVALID;
  if (epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  return h->output.wet.capture(epoch).token == token ? SQ_TRANSPORT_OK : SQ_TRANSPORT_STALE_SOURCE;
}

sq_transport_result sq_transport_wet_disable_v1(sq_transport_device *h, uint64_t owner,
    uint64_t epoch, uint64_t token) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!token || !epoch) return SQ_TRANSPORT_INVALID;
  if (epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  return h->output.wet.disable(token) ? SQ_TRANSPORT_OK : SQ_TRANSPORT_STALE_SOURCE;
}

#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
SQ_API uint64_t sq_ffi_test_wet_selected_end(sq_transport_device *h) {
  return h->output.wet.selected_end();
}

// Drive a real Engine peer in the same output, without adding a public deck API.
SQ_API uint64_t sq_ffi_test_play_file_peer(sq_transport_device *h, const float *pcm, uint32_t frames) {
  if (h->pending() || !h->output.engine.submit({tr::Operation::Assign, 1, h->sequence + 1, 1, 0,
                                              {pcm, frames, h->rate, 94}, 0})) return 0;
  h->structural = ++h->sequence;
  if (!h->output.engine.submit({tr::Operation::Play, 1, h->sequence + 1, 1, 0, {}, 0})) return 0;
  return h->structural = ++h->sequence;
}
#endif

sq_transport_result sq_transport_create(uint64_t owner, uint32_t rate, uint32_t block,
                                        sq_transport_device **out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = nullptr;
  if (!owner || !valid_rate(rate) || !block || block > 65536) return SQ_TRANSPORT_INVALID;
  auto epoch = last_epoch.load(std::memory_order_relaxed);
  do {
    if (epoch == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  } while (!last_epoch.compare_exchange_weak(epoch, epoch + 1, std::memory_order_relaxed));
  try {
    *out = new sq_transport_device(owner, rate, block, epoch + 1);
  } catch (const std::bad_alloc &) {
    return SQ_TRANSPORT_NO_MEMORY;
  }
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_master_reader_open_v1(sq_transport_device *h, uint64_t owner,
    uint64_t epoch, sq_transport_master_reader_v1 **out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  if (h->device || h->opened || h->output.contributions || *out) return SQ_TRANSPORT_BAD_STATE;
  try {
    auto reader = std::make_unique<sq_transport_master_reader_v1>();
    reader->owner = owner;
    reader->epoch = epoch;
    reader->queue = std::make_shared<sq_host::MasterContributions>();
    h->output.contributions = reader->queue;
    *out = reader.release();
  } catch (const std::bad_alloc &) {
    return SQ_TRANSPORT_NO_MEMORY;
  }
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_master_reader_next_v1(sq_transport_master_reader_v1 *reader, uint64_t owner,
    uint64_t epoch, sq_transport_master_contribution_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (!reader || !owner) return SQ_TRANSPORT_INVALID;
  if (owner != reader->owner) return SQ_TRANSPORT_WRONG_OWNER;
  if (epoch != reader->epoch) return SQ_TRANSPORT_STALE_EPOCH;
  return reader->queue->next(*out);
}

sq_transport_result sq_transport_master_reader_release_v1(sq_transport_master_reader_v1 **reader, uint64_t owner) {
  if (!reader || !*reader || !owner) return SQ_TRANSPORT_INVALID;
  if (owner != (*reader)->owner) return SQ_TRANSPORT_WRONG_OWNER;
  delete *reader;
  *reader = nullptr;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_attach_pcm(sq_transport_device *h, uint64_t owner,
    uint64_t id, uint64_t gen, uint32_t rate, const float *pcm, uint32_t frames,
    double base, uint64_t *sequence) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!id || !gen || !valid_rate(rate) || !pcm || !frames || frames > SQ_TRANSPORT_MAX_PCM_FRAMES ||
      !valid_speed(base)) return SQ_TRANSPORT_INVALID;
  auto &d = h->slots[SQ_TRANSPORT_SLOT_A];
  if (gen <= d.last_generation) return SQ_TRANSPORT_STALE_SOURCE;
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (h->pending() || d.file || d.replacement.other) return SQ_TRANSPORT_BUSY;
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  d.retiring_pcm.reset(); // previous replacement's post-block receipt is complete
  Source next;
  next.samples.reset(new (std::nothrow) float[static_cast<size_t>(frames) * 2]);
  if (!next.samples) return SQ_TRANSPORT_NO_MEMORY;
  for (size_t i = 0; i < static_cast<size_t>(frames) * 2; ++i) {
    const float v = pcm[i];
    if (!std::isfinite(v) || v < -1 || v > 1) return SQ_TRANSPORT_INVALID;
    next.samples[i] = v;
  }
  for (uint32_t first = 0; first < frames;) {
    const uint32_t count = std::min(tr::maxPcmPageFrames, frames - first);
    next.window.pages[next.window.count++] = {next.samples.get() + 2 * first, first, count};
    first += count;
  }
  next.identity = id; next.generation = gen; next.frames = frames; next.base_speed = base; next.rate = rate;
  if (!h->output.engine.assignPaged(SQ_TRANSPORT_SLOT_A, h->sequence + 1, gen, {frames, rate, id, base}, next.window))
    return SQ_TRANSPORT_CORE_REJECTED; // no command/PCM borrowed on refusal
  d.retiring_pcm = std::move(d.source.samples);
  d.source = std::move(next);
  d.last_generation = gen;
  d.top = d.rim = 0;
  d.explicit_commit = d.play_admitted = false;
  *sequence = h->structural = ++h->sequence;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_attach_file(sq_transport_device *h, uint64_t owner,
    uint64_t id, uint64_t gen, const char *path, double base) {
  TransportFile::Input input(-1, path);
  return attach_file(h, owner, SQ_TRANSPORT_SLOT_A, id, gen, input, base, false);
}

sq_transport_result sq_transport_attach_file_fd(sq_transport_device *h, uint64_t owner,
    uint64_t id, uint64_t gen, int fd, double base) {
  TransportFile::Input input(fd, nullptr);
  return attach_file(h, owner, SQ_TRANSPORT_SLOT_A, id, gen, input, base, false);
}

sq_transport_result sq_transport_stage_fd_v2(sq_transport_device *h, uint64_t owner,
    uint32_t slot, uint64_t id, uint64_t gen, int fd, double base) {
  TransportFile::Input input(fd, nullptr);
  return attach_file(h, owner, slot, id, gen, input, base, true);
}

sq_transport_result sq_transport_commit_v2(sq_transport_device *h, uint64_t owner,
    uint32_t slot, uint64_t id, uint64_t gen, uint64_t *sequence) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (slot >= SQ_TRANSPORT_SLOT_COUNT || !id || !gen) return SQ_TRANSPORT_INVALID;
  const auto &d = h->slots[slot];
  if (!d.file || d.file->state.source_id != id || d.file->state.generation != gen)
    return SQ_TRANSPORT_STALE_SOURCE;
  const auto &f = *d.file;
  if (!d.explicit_commit || f.retiring || f.state.assignment_sequence ||
      f.state.phase == SQ_TRANSPORT_FILE_FAILED) return SQ_TRANSPORT_BAD_STATE;
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (!h->started()) return SQ_TRANSPORT_BAD_STATE;
  if (h->pending() || f.state.phase != SQ_TRANSPORT_FILE_PRIMED) return SQ_TRANSPORT_BUSY;
  const auto result = bind_file(*h, slot, *d.file);
  if (result == SQ_TRANSPORT_OK) *sequence = h->structural;
  return result;
}

sq_transport_result sq_transport_vacant_peer_v1_read(sq_transport_device *h, uint64_t owner,
    uint64_t epoch, sq_transport_vacant_peer_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  return read_vacancy(*h, epoch, *out);
}

static sq_transport_result replace_stage(sq_transport_device *h, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, const sq_transport_vacant_peer_v1 *peer, int fd, double base) {
  TransportFile::Input input(fd, nullptr);
  if (const auto status = replacement_key(h, owner, key); status != SQ_TRANSPORT_OK) return status;
  if (fd < 0 || !valid_speed(base)) return SQ_TRANSPORT_INVALID;
  auto &d = h->slots[key->slot];
  if (!has_incumbent(d, *key) || key->generation <= d.last_generation) return SQ_TRANSPORT_STALE_SOURCE;
  if (h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (!h->started() || !d.explicit_commit || !d.file || d.file->retiring) return SQ_TRANSPORT_BAD_STATE;
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  auto &r = d.replacement;
  r.reap(h->output.engine.completedStructuralSequence());
  if (r.other) return SQ_TRANSPORT_BUSY;
  if (peer) {
    if (key->slot != SQ_TRANSPORT_SLOT_A) return SQ_TRANSPORT_INVALID;
    if (const auto status = check_vacancy(*h, *peer); status != SQ_TRANSPORT_OK) return status;
  }
  try {
    auto candidate = std::make_unique<TransportFile>(input, key->source_id, key->generation, base);
    candidate->start();
    r.key = *key;
    r.vacant_peer = peer ? *peer : sq_transport_vacant_peer_v1{};
    r.receipt = candidate->state;
    r.other = std::move(candidate);
  } catch (const std::bad_alloc &) {
    return SQ_TRANSPORT_NO_MEMORY;
  } catch (const std::system_error &) {
    return SQ_TRANSPORT_EXHAUSTED;
  }
  d.last_generation = key->generation;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_replace_stage_fd_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, int fd, double base) {
  return replace_stage(h, owner, key, nullptr, fd, base);
}

sq_transport_result sq_transport_replace_stage_fd_v2(sq_transport_device *h, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, const sq_transport_vacant_peer_v1 *peer, int fd, double base) {
  if (!peer) { TransportFile::Input input(fd, nullptr); return SQ_TRANSPORT_INVALID; }
  return replace_stage(h, owner, key, peer, fd, base);
}

sq_transport_result sq_transport_replace_poll_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, sq_transport_replacement_state_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = replacement_key(h, owner, key); status != SQ_TRANSPORT_OK) return status;
  auto &r = h->slots[key->slot].replacement;
  if (!r.matches(*key)) return SQ_TRANSPORT_STALE_SOURCE;
  r.reap(h->output.engine.completedStructuralSequence());
  auto &s = r.receipt;
  TransportFile::Reply reply;
  if (s.phase == SQ_TRANSPORT_FILE_PREPARING && r.other->harvest(reply)) {
    if (reply.status != SQ_FILE_OK) {
      s.phase = SQ_TRANSPORT_FILE_FAILED;
      s.decoder_status = reply.status;
      s.failure_frame = reply.failure_frame;
    } else {
      s.phase = SQ_TRANSPORT_FILE_PRIMED;
      s.source_frames = reply.frames;
      s.source_rate_hz = reply.rate;
      r.other->ready = reply;
      r.other->state = s;
    }
  }
  out->candidate = s;
  out->outgoing_drained = s.assignment_sequence && !r.other ? 1u : 0u;
  return SQ_TRANSPORT_OK;
}

static sq_transport_result replace_commit(sq_transport_device *h, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, const sq_transport_vacant_peer_v1 *peer, uint64_t *sequence) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = replacement_key(h, owner, key); status != SQ_TRANSPORT_OK) return status;
  auto &d = h->slots[key->slot];
  auto &r = d.replacement;
  if (!r.matches(*key) || (peer ? !same_vacancy(r.vacant_peer, *peer) : r.vacant_peer.output_stream_epoch != 0))
    return SQ_TRANSPORT_STALE_SOURCE;
  if (r.receipt.assignment_sequence) {
    *sequence = r.receipt.assignment_sequence;
    return SQ_TRANSPORT_OK;
  }
  if (!has_incumbent(d, *key)) return SQ_TRANSPORT_STALE_SOURCE;
  if (h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (!h->started() || !d.file || d.file->retiring || r.receipt.phase == SQ_TRANSPORT_FILE_FAILED ||
      r.receipt.phase == SQ_TRANSPORT_FILE_DRAINING || r.receipt.phase == SQ_TRANSPORT_FILE_DRAINED)
    return SQ_TRANSPORT_BAD_STATE;
  if (peer) {
    const auto status = check_vacancy(*h, *peer);
    if (status != SQ_TRANSPORT_OK) {
      if (status != SQ_TRANSPORT_BUSY) {
        r.receipt.phase = SQ_TRANSPORT_FILE_DRAINING;
        r.other->stop();
      }
      return status;
    }
  }
  if (h->pending() || r.receipt.phase != SQ_TRANSPORT_FILE_PRIMED) return SQ_TRANSPORT_BUSY;
  if (d.top || d.rim) return SQ_TRANSPORT_BAD_STATE;
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  const auto &deck = snapshot.decks[key->slot];
  if (deck.identity != key->incumbent_source_id || deck.generation != key->incumbent_generation)
    return SQ_TRANSPORT_STALE_SOURCE;
  const auto status = bind_file(*h, key->slot, *r.other);
  if (status != SQ_TRANSPORT_OK) return status;
  d.file.swap(r.other);
  r.receipt = d.file->state;
  d.play_admitted = false;
  d.submitted_loop = d.completed_loop = {};
  d.submitted_hotcue = d.completed_hotcue = d.submitted_cue = d.completed_cue = {};
  *sequence = r.receipt.assignment_sequence;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_replace_commit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, uint64_t *sequence) {
  return replace_commit(h, owner, key, nullptr, sequence);
}

sq_transport_result sq_transport_replace_commit_v2(sq_transport_device *h, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, const sq_transport_vacant_peer_v1 *peer, uint64_t *sequence) {
  if (!peer || !peer->output_stream_epoch) { if (sequence) *sequence = 0; return SQ_TRANSPORT_INVALID; }
  return replace_commit(h, owner, key, peer, sequence);
}

sq_transport_result sq_transport_replace_cancel_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_replacement_key_v1 *key) {
  if (const auto status = replacement_key(h, owner, key); status != SQ_TRANSPORT_OK) return status;
  auto &r = h->slots[key->slot].replacement;
  if (!r.matches(*key)) return SQ_TRANSPORT_STALE_SOURCE;
  if (r.receipt.assignment_sequence) return SQ_TRANSPORT_BAD_STATE;
  if (r.receipt.phase != SQ_TRANSPORT_FILE_DRAINED) {
    r.receipt.phase = SQ_TRANSPORT_FILE_DRAINING;
    r.other->stop();
  }
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_file_poll(sq_transport_device *h, uint64_t owner,
                                           sq_transport_file_state_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  auto &d = h->slots[SQ_TRANSPORT_SLOT_A];
  sq_transport_result status = SQ_TRANSPORT_OK;
  if (d.file || d.replacement.other) {
    const auto complete = h->output.engine.completedStructuralSequence();
    tr::Snapshot snapshot;
    if (h->output.engine.snapshot(snapshot))
      status = pump_file(*h, SQ_TRANSPORT_SLOT_A, complete, snapshot.decks[SQ_TRANSPORT_SLOT_A]);
    else status = SQ_TRANSPORT_BUSY;
  }
  *out = d.file_state();
  return status;
}

static sq_transport_result poll_slots(sq_transport_device *h, uint64_t owner,
                                      sq_transport_snapshot_v2 *out, uint64_t *plays) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  const auto complete = h->output.engine.completedStructuralSequence();
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  const auto first = h->service_first;
  sq_transport_result status = SQ_TRANSPORT_OK;
  for (uint32_t i = 0; i < SQ_TRANSPORT_SLOT_COUNT; ++i) {
    const auto slot = (first + i) % SQ_TRANSPORT_SLOT_COUNT;
    const auto before = h->structural;
    const auto result = pump_file(*h, slot, complete, snapshot.decks[slot]);
    if (h->structural != before) h->service_first = (slot + 1) % SQ_TRANSPORT_SLOT_COUNT;
    if (status == SQ_TRANSPORT_OK) status = result;
  }
  const auto common = snapshot_common(*h, complete, snapshot);
  for (uint32_t slot = 0; slot < SQ_TRANSPORT_SLOT_COUNT; ++slot) {
    out->slots[slot].transport = common;
    fill_snapshot(h->slots[slot], snapshot.decks[slot], out->slots[slot].transport);
    out->slots[slot].file = h->slots[slot].file_state();
    if (plays) {
      const auto &d = h->slots[slot];
      const auto &deck = snapshot.decks[slot];
      // Snapshot publication can precede the post-block frontier. Also do
      // not carry old callback evidence across an accepted replacement.
      if (deck.appliedPlaySequence <= complete && d.file && !d.file->retiring &&
          deck.identity == d.source.identity && deck.generation == d.source.generation)
        plays[slot] = deck.appliedPlaySequence;
    }
  }
  return status;
}

sq_transport_result sq_transport_poll_v2(sq_transport_device *h, uint64_t owner,
                                         sq_transport_snapshot_v2 *out) {
  return poll_slots(h, owner, out, nullptr);
}

sq_transport_result sq_transport_read_meters_v1(sq_transport_device *h, uint64_t owner,
                                                sq_transport_meters_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!h->started()) return SQ_TRANSPORT_BAD_STATE;
  sq_transport_meters_v1 sample{};
  if (!h->output.meters.read(sample) || sample.output_stream_epoch != h->output.epoch ||
      sample.structural_sequence != h->structural) return SQ_TRANSPORT_BUSY;
  *out = sample;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_poll_play_v1(sq_transport_device *h, uint64_t owner,
                                              sq_transport_play_snapshot_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  return poll_slots(h, owner, &out->snapshot, out->applied_play_sequences);
}

static sq_transport_result submit_loop(sq_transport_device *h, uint64_t owner,
    const sq_transport_loop_command_v1 *c, uint64_t *sequence,
    bool range, double in_frame = 0, double out_frame = 0) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!c || c->slot >= SQ_TRANSPORT_SLOT_COUNT || !c->output_stream_epoch || !c->source_id ||
      !c->generation || !c->traversal_revision ||
      (range ? c->operation != SQ_TRANSPORT_LOOP_RANGE :
        (c->operation < SQ_TRANSPORT_LOOP_IN || c->operation > SQ_TRANSPORT_LOOP_EXIT)))
    return SQ_TRANSPORT_INVALID;
  if (range && (!std::isfinite(in_frame) || !std::isfinite(out_frame) ||
                in_frame < 0 || out_frame <= in_frame)) return SQ_TRANSPORT_INVALID;
  // This output and its callback epoch are immutable for the handle. Recovery
  // across device loss creates a new handle; there is no in-place reopen.
  if (c->output_stream_epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  auto &d = h->slots[c->slot];
  if (c->source_id != d.source.identity || c->generation != d.source.generation)
    return SQ_TRANSPORT_STALE_SOURCE;
  if (!d.file || !d.explicit_commit || d.file->retiring || d.file->state.phase == SQ_TRANSPORT_FILE_FAILED)
    return SQ_TRANSPORT_BAD_STATE;
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (!h->started()) return SQ_TRANSPORT_BAD_STATE;
  const auto complete = h->output.engine.completedStructuralSequence();
  if (complete != h->structural) return SQ_TRANSPORT_BUSY;
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  const auto &deck = snapshot.decks[c->slot];
  if (c->source_id != deck.identity || c->generation != deck.generation) return SQ_TRANSPORT_STALE_SOURCE;
  if (c->traversal_revision != deck.traversalRevision) return SQ_TRANSPORT_STALE_TRAVERSAL;
  if (d.top || deck.scratching || deck.cueReturnFrame >= 0) return SQ_TRANSPORT_BAD_STATE;
  d.settle_window(complete);
  d.settle_loop(complete, deck); // before a successor can overwrite the callback snapshot
  d.settle_coordinates(complete, deck);
  const auto &marks = deck.performance;
  const auto &window = d.file->committed;
  using tr::Operation;
  auto op = Operation::LoopExit;
  TransportFile::Plan replacement{};
  if (c->operation != SQ_TRANSPORT_LOOP_EXIT) {
    if (deck.rate <= 0) return SQ_TRANSPORT_BAD_STATE;
    if (range) {
      if (marks.loopIn >= 0 || marks.loopOut >= 0) return SQ_TRANSPORT_BAD_STATE;
      if (!window.covers_loop(in_frame, out_frame, d.source.frames)) {
        auto &f = *d.file;
        const auto plan = f.loop_plan(in_frame, out_frame);
        if (!plan) return SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE;
        f.harvest_loop();
        if (f.work_pending) return SQ_TRANSPORT_BUSY;
        if (f.loop_cache_traversal == c->traversal_revision && f.loop_cache.same(*plan)) {
          replacement = f.loop_cache;
        } else {
          // Only decode. The caller must still own this edge and retry after
          // explicit nonadmission; a worker reply cannot enqueue a command.
          f.loop_read = c->traversal_revision; f.work_pending = true;
          f.request(*plan);
          return SQ_TRANSPORT_BUSY;
        }
      }
      op = Operation::LoopRange;
    } else if (c->operation == SQ_TRANSPORT_LOOP_IN) {
      if (deck.sourceFrame >= d.source.frames || !window.covers(deck.sourceFrame, d.source.frames))
        return SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE;
      op = Operation::LoopIn;
    } else {
      if (marks.loopIn < 0 || marks.loopOut >= 0 || deck.sourceFrame <= marks.loopIn)
        return SQ_TRANSPORT_BAD_STATE;
      if (!window.covers_loop(marks.loopIn, deck.sourceFrame, d.source.frames))
        return SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE;
      op = Operation::LoopOut;
    }
  }
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  const auto next = h->sequence + 1;
  const tr::Command command{op, c->slot, next, c->generation, 0, {}, in_frame, false, c->source_id, out_frame};
  if (replacement.count) {
    auto &f = *d.file;
    if (!h->output.engine.submitLoopWithWindow(command, f.window(replacement), f.window_result))
      return SQ_TRANSPORT_CORE_REJECTED;
    f.submitted = replacement; f.window_sequence = next; f.loop_cache = {};
  } else if (!h->output.engine.submit(command)) return SQ_TRANSPORT_CORE_REJECTED;
  d.submitted_loop.sequence = next;
  d.submitted_loop.output_stream_epoch = c->output_stream_epoch;
  d.submitted_loop.source_id = c->source_id;
  d.submitted_loop.generation = c->generation;
  d.submitted_loop.command_traversal_revision = c->traversal_revision;
  d.submitted_loop.operation = c->operation;
  d.submitted_loop.slot = c->slot;
  if (op == Operation::LoopOut || range) d.file->loop_window_pinned = true;
  *sequence = h->structural = ++h->sequence;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_loop_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_loop_command_v1 *c, uint64_t *sequence) {
  return submit_loop(h, owner, c, sequence, false);
}

sq_transport_result sq_transport_loop_range_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_loop_command_v1 *c, double in_frame, double out_frame, uint64_t *sequence) {
  return submit_loop(h, owner, c, sequence, true, in_frame, out_frame);
}

sq_transport_result sq_transport_loop_read_v1(sq_transport_device *h, uint64_t owner,
    uint32_t slot, sq_transport_loop_receipt_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (slot >= SQ_TRANSPORT_SLOT_COUNT) return SQ_TRANSPORT_INVALID;
  // Like mixer readback, sample the post-block frontier before the snapshot.
  const auto complete = h->output.engine.completedStructuralSequence();
  auto &d = h->slots[slot];
  if (d.file && (!d.file->retiring || complete < d.file->state.retire_sequence)) {
    if (d.submitted_loop.sequence && d.submitted_loop.sequence <= complete) {
      tr::Snapshot snapshot;
      if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
      d.settle_loop(complete, snapshot.decks[slot]);
    }
    *out = d.completed_loop;
  }
  out->slot = slot;
  out->completed_structural_sequence = complete;
  if (!out->sequence) out->loop_in_frame = out->loop_out_frame = -1;
  return SQ_TRANSPORT_OK;
}

static sq_transport_result coordinate_submit(sq_transport_device *h, uint64_t owner,
    const sq_transport_hotcue_command_v1 *c, uint64_t *sequence, bool cue, bool staged_api = false, uint64_t ticket = 0, uint32_t action = 0) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  const uint32_t last_cue_op = staged_api ? uint32_t{SQ_TRANSPORT_CUE_CANCEL_STAGED}
                                          : uint32_t{SQ_TRANSPORT_CUE_RELEASE};
  if (!c || c->slot >= SQ_TRANSPORT_SLOT_COUNT || !c->output_stream_epoch || !c->source_id ||
      !c->generation || !c->traversal_revision || !std::isfinite(c->target_frame) ||
      (cue ? (c->reserved < SQ_TRANSPORT_CUE_PRESS || c->reserved > last_cue_op) : c->reserved != 0))
    return SQ_TRANSPORT_INVALID;
  if (c->output_stream_epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  auto &d = h->slots[c->slot];
  if (c->source_id != d.source.identity || c->generation != d.source.generation)
    return SQ_TRANSPORT_STALE_SOURCE;
  if (!d.file || !d.explicit_commit || d.file->retiring || d.file->state.phase == SQ_TRANSPORT_FILE_FAILED)
    return SQ_TRANSPORT_BAD_STATE;
  auto &f = *d.file;
  if (c->reserved == SQ_TRANSPORT_CUE_CANCEL_STAGED) {
    if (f.cue_window && same_cue_window(f.cue_window->press, *c)) {
      f.cue_window->wanted = false; // leave any entered decoder read its own pages
      harvest_cue_window(f);
    }
    return SQ_TRANSPORT_OK;
  }
  const auto exact = [&] {
    if (!f.hotcue_window || f.hotcue_window->ticket != ticket) return false;
    const auto &saved = f.hotcue_window->command;
    return saved.output_stream_epoch == c->output_stream_epoch && saved.source_id == c->source_id &&
        saved.generation == c->generation && saved.traversal_revision == c->traversal_revision &&
        saved.slot == c->slot && saved.target_frame == c->target_frame;
  };
  if (action == SQ_TRANSPORT_HOTCUE_CANCEL) {
    if (exact()) {
      f.hotcue_window->wanted = false;
      harvest_hotcue_window(f);
    }
    return SQ_TRANSPORT_OK;
  }
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (!h->started()) return SQ_TRANSPORT_BAD_STATE;
  const auto complete = h->output.engine.completedStructuralSequence();
  if (complete != h->structural) return SQ_TRANSPORT_BUSY;
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  const auto &deck = snapshot.decks[c->slot];
  // A signed deck's traversal changes only on structural commands. The one
  // outstanding FIFO admission keeps this capture valid through consumption.
  if (const auto status = check_deck_traversal(deck, {c->source_id, c->generation, c->traversal_revision});
      status != SQ_TRANSPORT_OK) return status;
  const bool release = cue && c->reserved == SQ_TRANSPORT_CUE_RELEASE;
  // A's genuine ordinary EOF belongs to Queue. A cue that loses that race
  // cannot convert an unobserved natural end into an uncredited audition.
  if (cue && !release && c->slot == SQ_TRANSPORT_SLOT_A && !deck.playing && deck.naturalEndCount &&
      deck.naturalEndTraversalRevision == deck.traversalRevision &&
      deck.naturalEndOutputStreamEpoch == c->output_stream_epoch) return SQ_TRANSPORT_BAD_STATE;
  if (d.top || deck.scratching || (cue && d.rim) ||
      (release ? (deck.cueReturnFrame < 0 || deck.cueReturnFrame != c->target_frame)
               : (deck.cueReturnFrame >= 0 || deck.rate <= 0))) return SQ_TRANSPORT_BAD_STATE;
  d.settle_window(complete);
  if (c->target_frame < 0 || c->target_frame >= d.source.frames) return SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE;
  const bool resident = f.committed.covers(c->target_frame, d.source.frames);
  const bool commit = c->reserved == SQ_TRANSPORT_CUE_COMMIT_STAGED;
  if (action) {
    if (f.hotcue_window && (f.hotcue_window->command.traversal_revision != deck.traversalRevision ||
        f.hotcue_window->play_sequence != deck.appliedPlaySequence || f.hotcue_window->playing != deck.playing ||
        hotcue_refill_due(f, deck))) f.hotcue_window->wanted = false;
    harvest_hotcue_window(f);
    if (exact() && f.hotcue_window->wanted) {
      if (!f.ready) return SQ_TRANSPORT_BUSY;
      if (!f.ready->plan.covers(c->target_frame, d.source.frames)) return SQ_TRANSPORT_CORE_REJECTED;
      if (action != SQ_TRANSPORT_HOTCUE_COMMIT) {
        f.hotcue_window->prepared = true;
        return SQ_TRANSPORT_HOTCUE_PREPARED;
      }
      if (!f.hotcue_window->prepared) return SQ_TRANSPORT_BAD_STATE;
    } else {
      if (action == SQ_TRANSPORT_HOTCUE_COMMIT || ticket <= f.last_hotcue_ticket) return SQ_TRANSPORT_BAD_STATE;
      if (f.work_pending || hotcue_refill_due(f, deck)) return SQ_TRANSPORT_BUSY;
      f.last_hotcue_ticket = ticket;
      f.hotcue_window = TransportFile::HotCueWindow{*c, ticket, deck.appliedPlaySequence, deck.playing};
      f.work_pending = true;
      f.request(TransportFile::around(d.source.frames, c->target_frame, false, f.committed));
      return SQ_TRANSPORT_BUSY;
    }
  } else if (staged_api && (commit || (!release && !resident))) {
    if (f.cue_window && (f.cue_window->press.traversal_revision != deck.traversalRevision ||
                         f.cue_window->play_sequence != deck.appliedPlaySequence ||
                         f.cue_window->playing != deck.playing)) f.cue_window->wanted = false;
    harvest_cue_window(f);
    const bool exact = f.cue_window && f.cue_window->wanted && same_cue_window(f.cue_window->press, *c);
    if (commit) {
      if (!exact) return SQ_TRANSPORT_BAD_STATE;
      if (!f.ready) return SQ_TRANSPORT_CUE_STAGING;
      if (!f.ready->plan.covers(c->target_frame, d.source.frames)) return SQ_TRANSPORT_CORE_REJECTED;
    } else if (exact) {
      return f.ready ? SQ_TRANSPORT_CUE_STAGED : SQ_TRANSPORT_CUE_STAGING;
    } else {
      if (f.work_pending || hotcue_refill_due(f, deck)) return SQ_TRANSPORT_BUSY;
      f.cue_window = TransportFile::CueWindow{*c, deck.appliedPlaySequence, deck.playing};
      f.work_pending = true;
      f.request(TransportFile::around(d.source.frames, c->target_frame, false, f.committed));
      return SQ_TRANSPORT_CUE_STAGING;
    }
  } else if (!release && !resident) {
    return SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE;
  }
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  // Both commands use the same per-deck Engine result. Capture its completed
  // owner before another performance command can replace it in the callback.
  d.settle_loop(complete, deck);
  d.settle_coordinates(complete, deck);
  const auto next = h->sequence + 1;
  using tr::Operation;
  const auto op = !cue ? Operation::HotCueJump : release ? Operation::CueRelease : Operation::CuePress;
  // An old-head block can stop playback at EOF without changing traversal.
  // Staged jumps carry both expectations separately in the window envelope.
  const bool staged_jump = action == SQ_TRANSPORT_HOTCUE_COMMIT;
  tr::Command command{op, c->slot, next, c->generation, staged_jump ? 0 : c->traversal_revision, {},
                      c->target_frame, false, c->source_id};
  command.expectedCuePlaying = !staged_jump && !release && deck.playing;
  if (commit || staged_jump) {
    const bool admitted = cue ? h->output.engine.submitCueWithWindow(command, f.window(f.ready->plan), f.window_result) :
        h->output.engine.submitHotCueWithWindow(command, f.window(f.ready->plan), f.window_result,
                                                c->traversal_revision, f.hotcue_window->playing);
    if (!admitted)
      return SQ_TRANSPORT_CORE_REJECTED;
    f.submitted = f.ready->plan;
    f.window_sequence = next;
    f.ready.reset();
    f.hotcue_window.reset();
    f.cue_window.reset();
    f.work_pending = false;
  } else if (!h->output.engine.submit(command)) {
    return SQ_TRANSPORT_CORE_REJECTED;
  }
  auto &pending = cue ? d.submitted_cue : d.submitted_hotcue;
  pending.command = *c;
  if (commit) pending.command.reserved = SQ_TRANSPORT_CUE_PRESS;
  pending.sequence = next;
  *sequence = h->structural = ++h->sequence;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_hotcue_window_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_hotcue_command_v1 *c, uint64_t ticket, uint32_t action, uint64_t *sequence) {
  if (!sequence || !ticket || action < SQ_TRANSPORT_HOTCUE_PREPARE || action > SQ_TRANSPORT_HOTCUE_CANCEL) {
    if (sequence) *sequence = 0;
    return SQ_TRANSPORT_INVALID;
  }
  return coordinate_submit(h, owner, c, sequence, false, false, ticket, action);
}

static sq_transport_result coordinate_read(sq_transport_device *h, uint64_t owner,
    uint32_t slot, sq_transport_hotcue_receipt_v1 *out, bool cue) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (slot >= SQ_TRANSPORT_SLOT_COUNT) return SQ_TRANSPORT_INVALID;
  const auto complete = h->output.engine.completedStructuralSequence();
  auto &d = h->slots[slot];
  if (d.file && (!d.file->retiring || complete < d.file->state.retire_sequence)) {
    const auto sequence = (cue ? d.submitted_cue : d.submitted_hotcue).sequence;
    if (sequence && sequence <= complete) {
      tr::Snapshot snapshot;
      if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
      d.settle_coordinates(complete, snapshot.decks[slot]);
    }
    *out = cue ? d.completed_cue : d.completed_hotcue;
  }
  out->command.slot = slot;
  out->completed_structural_sequence = complete;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_hotcue_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_hotcue_command_v1 *c, uint64_t *sequence) {
  return coordinate_submit(h, owner, c, sequence, false);
}
sq_transport_result sq_transport_hotcue_read_v1(sq_transport_device *h, uint64_t owner,
    uint32_t slot, sq_transport_hotcue_receipt_v1 *out) {
  return coordinate_read(h, owner, slot, out, false);
}
sq_transport_result sq_transport_cue_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_hotcue_command_v1 *c, uint64_t *sequence) {
  return coordinate_submit(h, owner, c, sequence, true);
}
sq_transport_result sq_transport_cue_submit_v2(sq_transport_device *h, uint64_t owner,
    const sq_transport_hotcue_command_v1 *c, uint64_t *sequence) {
  return coordinate_submit(h, owner, c, sequence, true, true);
}
sq_transport_result sq_transport_cue_read_v1(sq_transport_device *h, uint64_t owner,
    uint32_t slot, sq_transport_hotcue_receipt_v1 *out) {
  return coordinate_read(h, owner, slot, out, true);
}

enum class MixerSubmit { Legacy, Eq, GainOnly, Entrance, PflBlend };

static sq_transport_result mixer_submit(sq_transport_device *h, uint64_t owner,
    const sq_transport_mixer_command_v1 *c, uint64_t *sequence, MixerSubmit entry) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!c || !c->output_stream_epoch || !std::isfinite(c->value)) return SQ_TRANSPORT_INVALID;
  const bool eq = entry == MixerSubmit::Eq && c->operation >= SQ_TRANSPORT_MIXER_EQ_LOW &&
      c->operation <= SQ_TRANSPORT_MIXER_EQ_HIGH;
  const bool legacy = c->operation >= SQ_TRANSPORT_MIXER_FILTER && c->operation <= SQ_TRANSPORT_MIXER_PFL;
  const bool gain = c->operation == SQ_TRANSPORT_MIXER_GAIN;
  if (entry == MixerSubmit::Entrance && (c->operation != SQ_TRANSPORT_MIXER_CROSSFADER ||
      !c->slots[0].source_id || !c->slots[1].source_id)) return SQ_TRANSPORT_INVALID;
  const bool blend = entry == MixerSubmit::PflBlend;
  if (blend) {
    if (c->operation != SQ_TRANSPORT_MIXER_PFL_BLEND || c->slot != SQ_TRANSPORT_SLOT_A)
      return SQ_TRANSPORT_INVALID;
  } else if (entry == MixerSubmit::GainOnly ? !gain : !(legacy || eq)) return SQ_TRANSPORT_INVALID;
  const bool pair = c->operation == SQ_TRANSPORT_MIXER_CROSSFADER ||
      c->operation == SQ_TRANSPORT_MIXER_CROSSFADER_BYPASS;
  const bool filter = c->operation == SQ_TRANSPORT_MIXER_FILTER;
  const bool pfl = c->operation == SQ_TRANSPORT_MIXER_PFL;
  if ((pair ? c->slot != SQ_TRANSPORT_MIXER_PAIR : c->slot >= SQ_TRANSPORT_SLOT_COUNT) ||
      c->value < (eq ? -6 : filter ? -1 : 0) || c->value > (eq ? 6 : gain ? 2 : 1) ||
      (pfl && c->value != 0 && c->value != 1) ||
      (c->operation == SQ_TRANSPORT_MIXER_CROSSFADER_BYPASS && c->value != 0))
    return SQ_TRANSPORT_INVALID;
  if (pair ? (!c->slots[0].source_id && !c->slots[1].source_id) : !c->slots[c->slot].source_id)
    return SQ_TRANSPORT_INVALID;
  for (uint32_t i = 0; i < SQ_TRANSPORT_SLOT_COUNT; ++i) {
    const auto &key = c->slots[i];
    if ((!pair && i != c->slot && (key.source_id || key.generation)) || (key.source_id && !key.generation))
      return SQ_TRANSPORT_INVALID;
  }
  if (c->output_stream_epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  if ((pfl || blend) && (!h->opened || !h->device->render.headphones || h->device_result() != SQ_DEVICE_OK))
    return SQ_TRANSPORT_ROUTE_UNAVAILABLE;
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (!h->started()) return SQ_TRANSPORT_BAD_STATE;
  const auto complete = h->output.engine.completedStructuralSequence();
  if (complete != h->structural) return SQ_TRANSPORT_BUSY;
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  for (uint32_t i = 0; i < SQ_TRANSPORT_SLOT_COUNT; ++i) {
    if (!pair && i != c->slot) continue;
    const auto &key = c->slots[i];
    const auto &deck = snapshot.decks[i];
    const auto &d = h->slots[i];
    if (key.source_id != deck.identity || key.generation != deck.generation ||
        (key.source_id && (key.source_id != d.source.identity || key.generation != d.source.generation)))
      return SQ_TRANSPORT_STALE_SOURCE;
    if (key.source_id && d.file && (d.file->retiring || d.file->state.phase == SQ_TRANSPORT_FILE_FAILED))
      return SQ_TRANSPORT_BAD_STATE;
  }
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  // Capture the previous outcome before a new command can replace the Engine's
  // latest snapshot, even if the caller never read the previous receipt.
  h->settle_mixer(complete, snapshot.mixer);
  const auto next = h->sequence + 1;
  const auto epoch = c->output_stream_epoch;
  auto &engine = h->output.engine;
  const auto key = [&](uint32_t i) -> tr::MixerAssignment {
    return {c->slots[i].source_id, c->slots[i].generation};
  };
  const auto slot = static_cast<tr::MixerDeck>(c->slot);
  bool accepted = false;
  switch (c->operation) {
    case SQ_TRANSPORT_MIXER_FILTER:
      accepted = engine.setMixerFilter(next, epoch, slot, key(c->slot), c->value); break;
    case SQ_TRANSPORT_MIXER_FADER:
      accepted = engine.setMixerFader(next, epoch, slot, key(c->slot), c->value); break;
    case SQ_TRANSPORT_MIXER_CROSSFADER:
      accepted = engine.setMixerCrossfader(next, epoch, {key(0), key(1)}, c->value, entry == MixerSubmit::Entrance); break;
    case SQ_TRANSPORT_MIXER_CROSSFADER_BYPASS:
      accepted = engine.bypassMixerCrossfader(next, epoch, {key(0), key(1)}); break;
    case SQ_TRANSPORT_MIXER_PFL:
      accepted = engine.setMixerCue(next, epoch, slot, key(c->slot), c->value == 1); break;
    case SQ_TRANSPORT_MIXER_PFL_BLEND:
      accepted = engine.setMixerCueBlend(next, epoch, key(0), c->value); break;
    case SQ_TRANSPORT_MIXER_GAIN:
      accepted = engine.setMixerGain(next, epoch, slot, key(c->slot), c->value); break;
    case SQ_TRANSPORT_MIXER_EQ_LOW: case SQ_TRANSPORT_MIXER_EQ_MID: case SQ_TRANSPORT_MIXER_EQ_HIGH: {
      const auto band = c->operation == SQ_TRANSPORT_MIXER_EQ_LOW ? tr::mixer::EqBand::Low :
        c->operation == SQ_TRANSPORT_MIXER_EQ_MID ? tr::mixer::EqBand::Mid : tr::mixer::EqBand::High;
      accepted = engine.setMixerEq(next, epoch, slot, key(c->slot), band, c->value); break;
    }
  }
  if (!accepted) return SQ_TRANSPORT_CORE_REJECTED;
  *sequence = h->structural = ++h->sequence;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_mixer_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_mixer_command_v1 *c, uint64_t *sequence) {
  return mixer_submit(h, owner, c, sequence, MixerSubmit::Legacy);
}

sq_transport_result sq_transport_mixer_submit_v2(sq_transport_device *h, uint64_t owner,
    const sq_transport_mixer_command_v1 *c, uint64_t *sequence) {
  return mixer_submit(h, owner, c, sequence, MixerSubmit::Eq);
}

sq_transport_result sq_transport_mixer_entrance_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_mixer_command_v1 *c, uint64_t *sequence) {
  return mixer_submit(h, owner, c, sequence, MixerSubmit::Entrance);
}

sq_transport_result sq_transport_mixer_gain_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_mixer_command_v1 *c, uint64_t *sequence) {
  return mixer_submit(h, owner, c, sequence, MixerSubmit::GainOnly);
}

sq_transport_result sq_transport_mixer_pfl_blend_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_mixer_command_v1 *c, uint64_t *sequence) {
  return mixer_submit(h, owner, c, sequence, MixerSubmit::PflBlend);
}

sq_transport_result sq_transport_mixer_read_v1(sq_transport_device *h, uint64_t owner,
    sq_transport_mixer_receipt_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  // Load the frontier first. A newer snapshot may be visible before its
  // post-block ACK; keep the last settled outcome in that interval.
  const auto complete = h->output.engine.completedStructuralSequence();
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  h->settle_mixer(complete, snapshot.mixer);
  *out = mixer_receipt(complete, h->completed_mixer);
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_detach_v2(sq_transport_device *h, uint64_t owner, uint32_t slot,
    uint64_t id, uint64_t gen, uint64_t *sequence) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (slot >= SQ_TRANSPORT_SLOT_COUNT || !id || !gen) return SQ_TRANSPORT_INVALID;
  auto &d = h->slots[slot];
  if (!d.file || d.file->state.source_id != id || d.file->state.generation != gen)
    return SQ_TRANSPORT_STALE_SOURCE;
  auto &f = *d.file;
  auto &s = f.state;
  if (f.retiring) {
    *sequence = s.retire_sequence;
    return SQ_TRANSPORT_OK;
  }
  if (s.assignment_sequence) {
    if (h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
    if (h->pending()) return SQ_TRANSPORT_BUSY;
    d.settle_window(h->structural);
    if (d.submitted_loop.sequence || d.submitted_hotcue.sequence || d.submitted_cue.sequence) {
      tr::Snapshot snapshot;
      if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
      d.settle_loop(h->structural, snapshot.decks[slot]);
      d.settle_coordinates(h->structural, snapshot.decks[slot]);
    }
    if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
    if (!h->output.engine.unassign(slot, h->sequence + 1, gen)) return SQ_TRANSPORT_CORE_REJECTED;
    s.retire_sequence = *sequence = h->structural = ++h->sequence;
    d.top = d.rim = 0;
  }
  f.retiring = true;
  s.phase = SQ_TRANSPORT_FILE_DRAINING;
  s.flags = 0;
  f.stop();
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_detach_file(sq_transport_device *h, uint64_t owner,
    uint64_t id, uint64_t gen, uint64_t *sequence) {
  return sq_transport_detach_v2(h, owner, SQ_TRANSPORT_SLOT_A, id, gen, sequence);
}

static sq_transport_result open_output(sq_transport_device *h, const char *uid) {
  if (h->device) return h->device_result() == SQ_DEVICE_OK ? SQ_TRANSPORT_BAD_STATE : SQ_TRANSPORT_DEVICE_ERROR;
  // Once an explicit route crosses into platform open, a refused selection
  // cannot authorize fallback or another attempt on the same output epoch.
  // Keep the existing cleanup/retry policy for unversioned stereo opens.
  if (h->headphone_attempted) return SQ_TRANSPORT_DEVICE_ERROR;
  auto *d = new (std::nothrow) sq_device(h->output, h->rate, h->block, uid != nullptr);
  if (!d || !d->render.ready()) { delete d; return SQ_TRANSPORT_NO_MEMORY; }
  h->headphone_attempted = uid != nullptr;
  h->device = d;
  const auto result = uid ? sq_host::platform_open_headphones(d, uid) : sq_host::platform_open(d);
  if (result != SQ_DEVICE_OK) {
    h->failed_open = result;
    h->failed_open_native = sq_device_native_error(d);
    d->render.fail(result);
    // Unlike legacy open(NULL), this typed handle retains failed cleanup and
    // ownership of the callback context, so the owner can retry close.
    if (sq_device_close(d) == SQ_DEVICE_OK) h->device = nullptr;
    if (result == SQ_DEVICE_NO_MEMORY) return SQ_TRANSPORT_NO_MEMORY;
    if (uid && result == SQ_DEVICE_FORMAT_MISMATCH) return SQ_TRANSPORT_ROUTE_UNAVAILABLE;
    return SQ_TRANSPORT_DEVICE_ERROR;
  }
  h->failed_open = SQ_DEVICE_OK;
  h->failed_open_native = 0;
  h->opened = true;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_open_paused(sq_transport_device *h, uint64_t owner) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  return open_output(h, nullptr);
}

sq_transport_result sq_transport_open_headphones_v1(sq_transport_device *h, uint64_t owner,
    const char *uid) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!uid || !*uid || strnlen(uid, SQ_TRANSPORT_ROUTE_UID_MAX_BYTES + 1) > SQ_TRANSPORT_ROUTE_UID_MAX_BYTES)
    return SQ_TRANSPORT_INVALID;
  return open_output(h, uid);
}

sq_transport_result sq_transport_route_read_v1(sq_transport_device *h, uint64_t owner,
    sq_transport_route_state_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (h->opened && h->device_result() == SQ_DEVICE_OK) {
    out->output_stream_epoch = h->output.epoch;
    out->layout = h->device->render.headphones ? SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34 : SQ_TRANSPORT_ROUTE_STEREO;
  }
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_start_output(sq_transport_device *h, uint64_t owner) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!h->opened) return SQ_TRANSPORT_BAD_STATE;
  return sq_device_start(h->device) == SQ_DEVICE_OK ? SQ_TRANSPORT_OK : SQ_TRANSPORT_DEVICE_ERROR;
}

static sq_transport_result control(sq_transport_device *h, uint64_t owner, uint32_t slot,
    const sq_transport_command_v1 *c, uint64_t *sequence, const sq_transport_play_pause_command_v1 *key = nullptr) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (slot >= SQ_TRANSPORT_SLOT_COUNT || !c || c->reserved || !c->source_id || !c->generation || !std::isfinite(c->value) ||
      c->operation < SQ_TRANSPORT_PLAY || c->operation > SQ_TRANSPORT_SET_BASE_SPEED) return SQ_TRANSPORT_INVALID;
  auto &d = h->slots[slot];
  const auto op = c->operation;
  if (key) {
    if (!key->output_stream_epoch || !key->traversal_revision ||
        (op != SQ_TRANSPORT_PLAY && op != SQ_TRANSPORT_PAUSE)) return SQ_TRANSPORT_INVALID;
    if (key->output_stream_epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  }
  const bool gesture_op = op >= SQ_TRANSPORT_TOP_BEGIN && op <= SQ_TRANSPORT_RIM_RETURN;
  if ((gesture_op ? (!c->gesture || !c->event_order) : (c->gesture || c->event_order)) ||
      (op != SQ_TRANSPORT_TOP_MOVE && c->event_time_ns) ||
      (op != SQ_TRANSPORT_SEEK_PAUSED && op != SQ_TRANSPORT_TOP_MOVE &&
       op != SQ_TRANSPORT_RIM_STEP && op != SQ_TRANSPORT_SET_BASE_SPEED && c->value != 0)) return SQ_TRANSPORT_INVALID;
  if (c->source_id != d.source.identity || c->generation != d.source.generation)
    return SQ_TRANSPORT_STALE_SOURCE;
  if (key && (!d.file || !d.explicit_commit)) return SQ_TRANSPORT_BAD_STATE;
  if (d.file && (d.file->retiring || (d.file->state.phase == SQ_TRANSPORT_FILE_FAILED &&
                                      op != SQ_TRANSPORT_PAUSE))) return SQ_TRANSPORT_BAD_STATE;
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (!h->opened || !h->device->started) return SQ_TRANSPORT_BAD_STATE;
  if (op == SQ_TRANSPORT_TOP_BEGIN && d.explicit_commit && !d.play_admitted)
    return SQ_TRANSPORT_BAD_STATE;

  const auto g = c->gesture;
  const auto v = c->value;
  const bool starts_rim = op == SQ_TRANSPORT_RIM_STEP && !d.rim;
  if (op == SQ_TRANSPORT_TOP_BEGIN || starts_rim) {
    if (g <= d.last_gesture) return SQ_TRANSPORT_STALE_GESTURE;
    if (d.top || d.rim) return SQ_TRANSPORT_BAD_STATE;
  } else if (gesture_op) {
    const auto expected = op < SQ_TRANSPORT_RIM_STEP ? d.top : d.rim;
    if (g != expected || c->event_order <= d.event_order) return SQ_TRANSPORT_STALE_GESTURE;
  } else if (op != SQ_TRANSPORT_PAUSE && (d.top || d.rim)) {
    return SQ_TRANSPORT_BAD_STATE;
  }
  if ((op == SQ_TRANSPORT_SEEK_PAUSED && (v < 0 || v > d.source.frames)) ||
      (op == SQ_TRANSPORT_TOP_MOVE && (v < -8 || v > 8)) ||
      (op == SQ_TRANSPORT_SET_BASE_SPEED && (v < SQ_TRANSPORT_MIN_BASE_SPEED || v > SQ_TRANSPORT_MAX_BASE_SPEED)) ||
      (op == SQ_TRANSPORT_RIM_STEP && (!valid_speed(v) || v < d.source.base_speed * .75 ||
                                      v > d.source.base_speed * 1.25))) return SQ_TRANSPORT_INVALID;
  if (h->pending()) return SQ_TRANSPORT_BUSY;
  if (!key) {
    d.retiring_pcm.reset();
    d.settle_window(h->structural);
  }

  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  const bool needs_file_taps = d.file && (op == SQ_TRANSPORT_PLAY || op == SQ_TRANSPORT_TOP_BEGIN);
  if (key || starts_rim || op == SQ_TRANSPORT_SEEK_PAUSED || needs_file_taps || d.submitted_cue.sequence || d.completed_cue.sequence) {
    tr::Snapshot snapshot;
    if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
    const auto &deck = snapshot.decks[slot];
    if (key) {
      // The idle post-block frontier above precedes this snapshot. Only this
      // serialized owner can enqueue a traversal change; callback motion,
      // scratch moves, loop wraps and EOF do not change the key. An older
      // captured FIFO head can delay Play/Pause, not retarget it.
      if (const auto status = check_deck_traversal(deck, {c->source_id, c->generation, key->traversal_revision});
          status != SQ_TRANSPORT_OK) return status;
      d.settle_window(h->structural);
    } else if (deck.identity != c->source_id || deck.generation != c->generation) {
      return SQ_TRANSPORT_BUSY;
    }
    d.settle_coordinates(h->structural, deck);
    if (deck.cueReturnFrame >= 0 && (op == SQ_TRANSPORT_TOP_BEGIN || starts_rim))
      return SQ_TRANSPORT_JOG_CUE_CONFLICT;
    if ((op != SQ_TRANSPORT_PAUSE && op != SQ_TRANSPORT_SET_BASE_SPEED && deck.cueReturnFrame >= 0) || (starts_rim && !deck.playing) || (op == SQ_TRANSPORT_SEEK_PAUSED && deck.playing))
      return SQ_TRANSPORT_BAD_STATE;
    // READY describes tap coverage, not the existence of forward audio.
    if (needs_file_taps && op == SQ_TRANSPORT_PLAY && deck.sourceFrame >= d.source.frames)
      return SQ_TRANSPORT_BAD_STATE;
    if (needs_file_taps && !d.file->committed.covers(deck.sourceFrame, d.source.frames))
      return SQ_TRANSPORT_BUSY;
    if (op == SQ_TRANSPORT_SEEK_PAUSED || op == SQ_TRANSPORT_TOP_BEGIN)
      d.settle_loop(h->structural, deck); // these commands clear the Engine's marks
  }

  using tr::Operation;
  bool accepted = false;
  switch (op) {
    case SQ_TRANSPORT_PLAY: accepted = h->submit(slot, Operation::Play); break;
    case SQ_TRANSPORT_PAUSE:
      accepted = h->submit(slot, Operation::PauseRestorePace, d.top, d.source.base_speed);
      if (accepted) d.top = d.rim = 0;
      break;
    case SQ_TRANSPORT_SEEK_PAUSED: accepted = h->submit(slot, Operation::Seek, 0, v); break;
    case SQ_TRANSPORT_TOP_BEGIN:
      accepted = h->submit(slot, Operation::BeginScratchHeld, g);
      if (accepted) d.top = d.last_gesture = g;
      break;
    case SQ_TRANSPORT_TOP_MOVE: accepted = h->move(slot, g, c->event_time_ns, v); break;
    case SQ_TRANSPORT_TOP_END:
    case SQ_TRANSPORT_TOP_CANCEL:
      accepted = h->submit(slot, op == SQ_TRANSPORT_TOP_END ? Operation::EndScratch : Operation::CancelScratch, g);
      if (accepted) d.top = 0;
      break;
    case SQ_TRANSPORT_RIM_STEP:
      accepted = h->step_pace(slot, v);
      if (accepted && starts_rim) d.rim = d.last_gesture = g;
      break;
    case SQ_TRANSPORT_RIM_RETURN:
      accepted = h->submit(slot, Operation::ReturnResidentPace, 0, d.source.base_speed);
      if (accepted) d.rim = 0;
      break;
    case SQ_TRANSPORT_SET_BASE_SPEED:
      accepted = h->submit(slot, Operation::ReturnResidentPace, 0, v);
      if (accepted) d.source.base_speed = v;
      break;
  }
  if (!accepted) return SQ_TRANSPORT_CORE_REJECTED;
  if (d.file && d.file->hotcue_window &&
      (op == SQ_TRANSPORT_PLAY || op == SQ_TRANSPORT_PAUSE || op == SQ_TRANSPORT_SEEK_PAUSED ||
       op == SQ_TRANSPORT_TOP_BEGIN)) d.file->hotcue_window->wanted = false;
  if (d.file && d.file->cue_window && (op == SQ_TRANSPORT_PLAY || op == SQ_TRANSPORT_PAUSE ||
      op == SQ_TRANSPORT_SEEK_PAUSED || op == SQ_TRANSPORT_TOP_BEGIN || starts_rim)) {
    // Retire even a same-traversal Pause/Play ABA before it can reuse a bank
    // staged for the predecessor's playback intent.
    d.file->cue_window->wanted = false;
  }
  if (op == SQ_TRANSPORT_PLAY) d.play_admitted = true;
  if (op == SQ_TRANSPORT_SEEK_PAUSED && d.file) d.file->seek_sequence = h->structural;
  if (gesture_op) d.event_order = c->event_order;
  *sequence = op == SQ_TRANSPORT_TOP_MOVE ? h->sequence : h->structural;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_control_v2(sq_transport_device *h, uint64_t owner, uint32_t slot,
    const sq_transport_command_v1 *c, uint64_t *sequence) {
  return control(h, owner, slot, c, sequence);
}

sq_transport_result sq_transport_entrance_play_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_entrance_play_v1 *c, uint64_t *sequence) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!c || c->reserved || c->incoming >= SQ_TRANSPORT_SLOT_COUNT || !c->output_stream_epoch) return SQ_TRANSPORT_INVALID;
  if (c->output_stream_epoch != h->output.epoch) return SQ_TRANSPORT_STALE_EPOCH;
  if (!h->started()) return SQ_TRANSPORT_BAD_STATE;
  if (h->pending()) return SQ_TRANSPORT_BUSY;
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  std::array<tr::MasterSlotKey, 2> keys{};
  for (uint32_t i = 0; i < keys.size(); ++i) {
    const auto &d = h->slots[i];
    const auto &k = c->slots[i];
    if (!k.source_id || !k.generation || !k.traversal_revision) return SQ_TRANSPORT_INVALID;
    if (k.source_id != d.source.identity || k.generation != d.source.generation) return SQ_TRANSPORT_STALE_SOURCE;
    if (!d.explicit_commit || !d.file || d.file->retiring || d.file->state.phase != SQ_TRANSPORT_FILE_READY || d.top || d.rim)
      return SQ_TRANSPORT_BAD_STATE;
    keys[i] = {k.source_id, k.generation, k.traversal_revision};
  }
  if (!h->output.engine.startEntrance(h->sequence + 1, c->output_stream_epoch, c->incoming, keys)) return SQ_TRANSPORT_CORE_REJECTED;
  *sequence = h->structural = ++h->sequence;
  // Conditional admission is not Play. Pump/Commit compare a private stage's
  // captured applied Play sequence, including when playback already hit EOF.
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_play_pause_submit_v1(sq_transport_device *h, uint64_t owner,
    const sq_transport_play_pause_command_v1 *c, uint64_t *sequence) {
  if (!c) {
    if (sequence) *sequence = 0;
    return SQ_TRANSPORT_INVALID;
  }
  const sq_transport_command_v1 command{c->source_id, c->generation, 0, 0, 0, 0, c->operation, 0};
  return control(h, owner, c->slot, &command, sequence, c);
}

sq_transport_result sq_transport_control(sq_transport_device *h, uint64_t owner,
    const sq_transport_command_v1 *command, uint64_t *sequence) {
  return sq_transport_control_v2(h, owner, SQ_TRANSPORT_SLOT_A, command, sequence);
}

sq_transport_result sq_transport_snapshot(sq_transport_device *h, uint64_t owner,
                                          sq_transport_snapshot_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  const auto complete = h->output.engine.completedStructuralSequence();
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  *out = snapshot_common(*h, complete, snapshot);
  fill_snapshot(h->slots[SQ_TRANSPORT_SLOT_A], snapshot.decks[SQ_TRANSPORT_SLOT_A], *out);
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_close(sq_transport_device **host, uint64_t owner) {
  return close_transport(host, owner, 0, nullptr);
}

sq_transport_result sq_transport_close_v1(sq_transport_device **host, uint64_t owner,
    uint64_t expected_output_stream_epoch, sq_transport_close_outcome_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (!expected_output_stream_epoch) return SQ_TRANSPORT_INVALID;
  return close_transport(host, owner, expected_output_stream_epoch, out);
}

sq_transport_result sq_transport_close_vacant_a_v1(sq_transport_device **host, uint64_t owner,
    const sq_transport_vacant_a_continue_key_v1 *key, sq_transport_vacant_a_close_outcome_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (!key || !key->peer.output_stream_epoch || key->peer.callback_generation > key->peer.accepted_generation ||
      !key->source_id || !key->generation || !key->traversal_revision || key->structural_sequence < key->traversal_revision)
    return SQ_TRANSPORT_INVALID;
  return close_transport(host, owner, key->peer.output_stream_epoch, &out->terminal, key, &out->vacant_a);
}
}
