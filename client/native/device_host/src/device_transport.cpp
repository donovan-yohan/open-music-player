#include "device_internal.h"
#include "device_transport_file.h"
#include "device_transport_output.h"
#include "soundq_transport_device.h"

#include <algorithm>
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
};
}

struct sq_transport_device {
  const uint64_t owner;
  const uint32_t rate, block;
  Source source;
  std::unique_ptr<float[]> retiring;
  std::unique_ptr<TransportFile> file;
  sq_transport_file_state_v1 last_file{};
  sq_host::TransportOutput output; // destroyed before its borrowed PCM or file pages
  sq_device *device = nullptr;
  bool opened = false;
  uint32_t failed_open = SQ_DEVICE_OK;
  int32_t failed_open_native = 0;
  uint64_t sequence = 0, structural = 0;
  uint64_t last_generation = 0;
  uint64_t last_gesture = 0, top = 0, rim = 0, event_order = 0;

  sq_transport_device(uint64_t owner_id, uint32_t hz, uint32_t frames, uint64_t epoch)
      : owner(owner_id), rate(hz), block(frames), output(hz, epoch) {}

  uint32_t device_result() const {
    return device ? static_cast<uint32_t>(sq_device_error(device)) : failed_open;
  }
  bool pending() const { return output.engine.completedStructuralSequence() != structural; }
  bool started() const { return opened && device->started && device_result() == SQ_DEVICE_OK; }
  void settle_file_window(uint64_t complete) {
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
  // At most one outstanding structural operation. Commit intent only after
  // its single FIFO admission succeeds.
  bool submit(tr::Operation op, uint64_t gesture = 0, double value = 0) {
    const bool settle_held_pace_at_end = file &&
        (op == tr::Operation::EndScratch || op == tr::Operation::CancelScratch);
    if (!output.engine.submit({op, 0, sequence + 1, source.generation, gesture, {}, value,
                               settle_held_pace_at_end}))
      return false;
    structural = ++sequence;
    return true;
  }
  bool move(uint64_t gesture, uint64_t time, double speed) {
    if (!output.engine.move({0, source.generation, gesture, sequence + 1, time, speed}))
      return false;
    ++sequence;
    return true;
  }
  bool step_pace(double speed) {
    // Unprocessed PCM at every pace. Only the settled file window may be
    // republished by this immediate pitch-coupled step.
    const auto window = file ? file->window(file->committed) : source.window;
    if (!output.engine.publishWindowRate(0, sequence + 1, source.generation, window, speed))
      return false;
    structural = ++sequence;
    return true;
  }
};

namespace {
sq_transport_result check(const sq_transport_device *host, uint64_t owner) {
  if (!host || !owner) return SQ_TRANSPORT_INVALID;
  return host->owner == owner ? SQ_TRANSPORT_OK : SQ_TRANSPORT_WRONG_OWNER;
}

sq_transport_result attach_file(sq_transport_device *h, uint64_t owner, uint64_t id, uint64_t gen,
                                TransportFile::Input &input, double base) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!id || !gen || !valid_speed(base) || (input.fd < 0 && !input.path)) return SQ_TRANSPORT_INVALID;
  if (input.path && (input.path[0] != '/' ||
      strnlen(input.path, SQ_TRANSPORT_FILE_MAX_PATH_BYTES + 1) > SQ_TRANSPORT_FILE_MAX_PATH_BYTES))
    return SQ_TRANSPORT_INVALID;
  if (gen <= h->last_generation) return SQ_TRANSPORT_STALE_SOURCE;
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (h->file || h->pending()) return SQ_TRANSPORT_BUSY;
  if (h->source.identity) return SQ_TRANSPORT_BAD_STATE;
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  h->retiring.reset();
  try {
    auto next = std::make_unique<TransportFile>(input, id, gen, base);
    next->start();
    h->file = std::move(next);
  } catch (const std::bad_alloc &) {
    return SQ_TRANSPORT_NO_MEMORY;
  } catch (const std::system_error &) {
    return SQ_TRANSPORT_EXHAUSTED;
  }
  h->last_generation = gen;
  return SQ_TRANSPORT_OK;
}

sq_transport_result pump_file(sq_transport_device &h) {
  auto &f = *h.file;
  auto &s = f.state;
  if (f.retiring) {
    if (f.join_exited()) s.flags |= SQ_TRANSPORT_FILE_WORKER_JOINED;
    if (!(s.flags & SQ_TRANSPORT_FILE_WORKER_JOINED) || h.pending()) return SQ_TRANSPORT_OK;
    s.phase = SQ_TRANSPORT_FILE_DRAINED;
    s.window_first_frame = s.window_end_frame = 0;
    h.last_file = s;
    h.source = {};
    h.file.reset();
    return SQ_TRANSPORT_OK;
  }
  const auto complete = h.output.engine.completedStructuralSequence();
  h.settle_file_window(complete);
  const bool idle = complete == h.structural;
  tr::Snapshot snapshot;
  if (!h.output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  const auto &deck = snapshot.decks[0];
  if (deck.generation == s.generation && deck.identity == s.source_id) {
    const bool missing = !f.committed.covers(deck.sourceFrame, s.source_frames);
    s.flags = 0;
    if (missing) s.flags |= SQ_TRANSPORT_FILE_NO_DATA;
    if (deck.heldZero) s.flags |= SQ_TRANSPORT_FILE_HELD_ZERO;
    s.missing_pcm_frames = deck.missingPcmFrames;
    if (s.phase != SQ_TRANSPORT_FILE_FAILED && complete >= s.assignment_sequence) {
      s.phase = !missing && complete >= f.seek_sequence ? SQ_TRANSPORT_FILE_READY : SQ_TRANSPORT_FILE_BUFFERING;
    }
  }
  // Only harvest a success when the previous FIFO borrower has settled. For
  // warm preparation, the mailbox keeps the decoded pages until HAL start.
  if (idle && f.work_pending) {
    TransportFile::Reply reply;
    if (!f.ready && f.harvest(reply)) f.ready = reply;
    if (f.ready && f.ready->status == SQ_FILE_OK && !s.assignment_sequence && !h.started()) {
      // Keep the decoded pages in the worker's reply, not an engine binding.
      // A preparing backend can prove its file before quiescing legacy audio.
      s.source_frames = f.ready->frames;
      s.source_rate_hz = f.ready->rate;
      s.phase = SQ_TRANSPORT_FILE_PRIMED;
    }
    if (f.ready && (f.ready->status != SQ_FILE_OK || h.started())) {
      reply = *f.ready;
      f.ready.reset();
      f.work_pending = false;
      if (reply.status != SQ_FILE_OK) {
        s.decoder_status = reply.status;
        s.failure_frame = reply.failure_frame;
        s.phase = SQ_TRANSPORT_FILE_FAILED;
      } else if (!s.assignment_sequence || reply.plan.covers(deck.sourceFrame, s.source_frames)) {
        if (h.sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
        const auto next = h.sequence + 1;
        if (!s.assignment_sequence) {
          const tr::PagedSource extent{reply.frames, reply.rate, s.source_id, f.base_speed};
          s.source_frames = reply.frames;
          s.source_rate_hz = reply.rate;
          const auto window = f.window(reply.plan);
          if (!h.output.engine.assignPaged(0, next, s.generation, extent, window))
            return SQ_TRANSPORT_CORE_REJECTED;
          s.assignment_sequence = next;
          h.source = {nullptr, {}, s.source_id, s.generation, s.source_frames, f.base_speed};
        } else {
          const auto window = f.window(reply.plan);
          if (!h.output.engine.publishCoveringWindow(0, next, s.generation, window, f.window_result))
            return SQ_TRANSPORT_CORE_REJECTED;
        }
        f.submitted = reply.plan;
        f.window_sequence = h.structural = ++h.sequence;
        return SQ_TRANSPORT_OK;
      }
      // A seek or fast scratch can pass a successful reply before publication.
      // Its unborrowed slots may be reused; never displace known-good coverage.
    }
  }
  if (s.phase == SQ_TRANSPORT_FILE_FAILED) {
    if (h.started() && idle && s.assignment_sequence && !f.fault_paused) {
      if (h.sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
      if (!h.submit(tr::Operation::PauseRestorePace, h.top, h.source.base_speed)) return SQ_TRANSPORT_CORE_REJECTED;
      h.top = h.rim = 0;
      f.fault_paused = true;
    }
    return SQ_TRANSPORT_OK;
  }
  if (!idle || f.work_pending || !f.committed.count || !h.started()) return SQ_TRANSPORT_OK;
  const auto plan = TransportFile::around(s.source_frames, deck.sourceFrame, deck.rate < 0, f.committed);
  if (!plan.same(f.committed)) {
    f.work_pending = true;
    f.request(plan);
  }
  return SQ_TRANSPORT_OK;
}
}

extern "C" {
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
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

sq_transport_result sq_transport_attach_pcm(sq_transport_device *h, uint64_t owner,
    uint64_t id, uint64_t gen, uint32_t rate, const float *pcm, uint32_t frames,
    double base, uint64_t *sequence) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!id || !gen || !valid_rate(rate) || !pcm || !frames || frames > SQ_TRANSPORT_MAX_PCM_FRAMES ||
      !valid_speed(base)) return SQ_TRANSPORT_INVALID;
  if (gen <= h->last_generation) return SQ_TRANSPORT_STALE_SOURCE;
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (h->pending() || h->file) return SQ_TRANSPORT_BUSY;
  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  h->retiring.reset(); // previous replacement's post-block receipt is complete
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
  next.identity = id; next.generation = gen; next.frames = frames; next.base_speed = base;
  if (!h->output.engine.assignPaged(0, h->sequence + 1, gen, {frames, rate, id, base}, next.window))
    return SQ_TRANSPORT_CORE_REJECTED; // no command/PCM borrowed on refusal
  h->retiring = std::move(h->source.samples);
  h->source = std::move(next);
  h->last_generation = gen;
  h->top = h->rim = 0;
  *sequence = h->structural = ++h->sequence;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_attach_file(sq_transport_device *h, uint64_t owner,
    uint64_t id, uint64_t gen, const char *path, double base) {
  TransportFile::Input input(-1, path);
  return attach_file(h, owner, id, gen, input, base);
}

sq_transport_result sq_transport_attach_file_fd(sq_transport_device *h, uint64_t owner,
    uint64_t id, uint64_t gen, int fd, double base) {
  TransportFile::Input input(fd, nullptr);
  return attach_file(h, owner, id, gen, input, base);
}

sq_transport_result sq_transport_file_poll(sq_transport_device *h, uint64_t owner,
                                          sq_transport_file_state_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  const auto status = h->file ? pump_file(*h) : static_cast<sq_transport_result>(SQ_TRANSPORT_OK);
  *out = h->file ? h->file->state : h->last_file;
  return status;
}

sq_transport_result sq_transport_detach_file(sq_transport_device *h, uint64_t owner,
    uint64_t id, uint64_t gen, uint64_t *sequence) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!id || !gen) return SQ_TRANSPORT_INVALID;
  if (!h->file || h->file->state.source_id != id || h->file->state.generation != gen)
    return SQ_TRANSPORT_STALE_SOURCE;
  auto &f = *h->file;
  auto &s = f.state;
  if (f.retiring) {
    *sequence = s.retire_sequence;
    return SQ_TRANSPORT_OK;
  }
  if (s.assignment_sequence) {
    if (h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
    if (h->pending()) return SQ_TRANSPORT_BUSY;
    h->settle_file_window(h->structural);
    if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
    if (!h->output.engine.unassign(0, h->sequence + 1, gen)) return SQ_TRANSPORT_CORE_REJECTED;
    s.retire_sequence = *sequence = h->structural = ++h->sequence;
    h->top = h->rim = 0;
  }
  f.retiring = true;
  s.phase = SQ_TRANSPORT_FILE_DRAINING;
  s.flags = 0;
  f.stop();
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_open_paused(sq_transport_device *h, uint64_t owner) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (h->device) return h->device_result() == SQ_DEVICE_OK ? SQ_TRANSPORT_BAD_STATE : SQ_TRANSPORT_DEVICE_ERROR;
  auto *d = new (std::nothrow) sq_device(h->output, h->rate, h->block);
  if (!d || !d->render.ready()) { delete d; return SQ_TRANSPORT_NO_MEMORY; }
  h->device = d;
  const auto result = sq_host::platform_open(d);
  if (result != SQ_DEVICE_OK) {
    h->failed_open = result;
    h->failed_open_native = sq_device_native_error(d);
    d->render.fail(result);
    // Unlike legacy open(NULL), this typed handle retains failed cleanup and
    // ownership of the callback context, so the owner can retry close.
    if (sq_device_close(d) == SQ_DEVICE_OK) h->device = nullptr;
    return result == SQ_DEVICE_NO_MEMORY ? SQ_TRANSPORT_NO_MEMORY : SQ_TRANSPORT_DEVICE_ERROR;
  }
  h->failed_open = SQ_DEVICE_OK;
  h->failed_open_native = 0;
  h->opened = true;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_start_output(sq_transport_device *h, uint64_t owner) {
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!h->opened) return SQ_TRANSPORT_BAD_STATE;
  return sq_device_start(h->device) == SQ_DEVICE_OK ? SQ_TRANSPORT_OK : SQ_TRANSPORT_DEVICE_ERROR;
}

sq_transport_result sq_transport_control(sq_transport_device *h, uint64_t owner,
    const sq_transport_command_v1 *c, uint64_t *sequence) {
  if (!sequence) return SQ_TRANSPORT_INVALID;
  *sequence = 0;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (!c || c->reserved || !c->source_id || !c->generation || !std::isfinite(c->value) ||
      c->operation < SQ_TRANSPORT_PLAY || c->operation > SQ_TRANSPORT_SET_BASE_SPEED) return SQ_TRANSPORT_INVALID;
  const auto op = c->operation;
  const bool gesture_op = op >= SQ_TRANSPORT_TOP_BEGIN && op <= SQ_TRANSPORT_RIM_RETURN;
  if ((gesture_op ? (!c->gesture || !c->event_order) : (c->gesture || c->event_order)) ||
      (op != SQ_TRANSPORT_TOP_MOVE && c->event_time_ns) ||
      (op != SQ_TRANSPORT_SEEK_PAUSED && op != SQ_TRANSPORT_TOP_MOVE &&
       op != SQ_TRANSPORT_RIM_STEP && op != SQ_TRANSPORT_SET_BASE_SPEED && c->value != 0)) return SQ_TRANSPORT_INVALID;
  if (c->source_id != h->source.identity || c->generation != h->source.generation)
    return SQ_TRANSPORT_STALE_SOURCE;
  if (h->file && (h->file->retiring || (h->file->state.phase == SQ_TRANSPORT_FILE_FAILED &&
                                      op != SQ_TRANSPORT_PAUSE))) return SQ_TRANSPORT_BAD_STATE;
  if (h->device && h->device_result() != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  if (!h->opened || !h->device->started) return SQ_TRANSPORT_BAD_STATE;

  const auto g = c->gesture;
  const auto v = c->value;
  const bool starts_rim = op == SQ_TRANSPORT_RIM_STEP && !h->rim;
  if (op == SQ_TRANSPORT_TOP_BEGIN || starts_rim) {
    if (g <= h->last_gesture) return SQ_TRANSPORT_STALE_GESTURE;
    if (h->top || h->rim) return SQ_TRANSPORT_BAD_STATE;
  } else if (gesture_op) {
    const auto expected = op < SQ_TRANSPORT_RIM_STEP ? h->top : h->rim;
    if (g != expected || c->event_order <= h->event_order) return SQ_TRANSPORT_STALE_GESTURE;
  } else if (op != SQ_TRANSPORT_PAUSE && (h->top || h->rim)) {
    return SQ_TRANSPORT_BAD_STATE;
  }
  if ((op == SQ_TRANSPORT_SEEK_PAUSED && (v < 0 || v > h->source.frames)) ||
      (op == SQ_TRANSPORT_TOP_MOVE && (v < -8 || v > 8)) ||
      (op == SQ_TRANSPORT_SET_BASE_SPEED && (v < .92 || v > 1.08)) ||
      (op == SQ_TRANSPORT_RIM_STEP && (!valid_speed(v) || v < h->source.base_speed * .75 ||
                                      v > h->source.base_speed * 1.25))) return SQ_TRANSPORT_INVALID;
  if (h->pending()) return SQ_TRANSPORT_BUSY;
  h->retiring.reset();
  h->settle_file_window(h->structural);

  if (h->sequence == max_sequence) return SQ_TRANSPORT_EXHAUSTED;
  const bool needs_file_taps = h->file && (op == SQ_TRANSPORT_PLAY || op == SQ_TRANSPORT_TOP_BEGIN);
  if (starts_rim || op == SQ_TRANSPORT_SEEK_PAUSED || needs_file_taps) {
    tr::Snapshot snapshot;
    if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
    const auto &deck = snapshot.decks[0];
    if ((starts_rim && !deck.playing) || (op == SQ_TRANSPORT_SEEK_PAUSED && deck.playing))
      return SQ_TRANSPORT_BAD_STATE;
    // READY describes tap coverage, not the existence of forward audio.
    if (needs_file_taps && op == SQ_TRANSPORT_PLAY && deck.sourceFrame >= h->source.frames)
      return SQ_TRANSPORT_BAD_STATE;
    if (needs_file_taps && !h->file->committed.covers(deck.sourceFrame, h->source.frames))
      return SQ_TRANSPORT_BUSY;
  }

  using tr::Operation;
  bool accepted = false;
  switch (op) {
    case SQ_TRANSPORT_PLAY: accepted = h->submit(Operation::Play); break;
    case SQ_TRANSPORT_PAUSE:
      accepted = h->submit(Operation::PauseRestorePace, h->top, h->source.base_speed);
      if (accepted) h->top = h->rim = 0;
      break;
    case SQ_TRANSPORT_SEEK_PAUSED: accepted = h->submit(Operation::Seek, 0, v); break;
    case SQ_TRANSPORT_TOP_BEGIN:
      accepted = h->submit(Operation::BeginScratchHeld, g);
      if (accepted) h->top = h->last_gesture = g;
      break;
    case SQ_TRANSPORT_TOP_MOVE: accepted = h->move(g, c->event_time_ns, v); break;
    case SQ_TRANSPORT_TOP_END:
    case SQ_TRANSPORT_TOP_CANCEL:
      accepted = h->submit(op == SQ_TRANSPORT_TOP_END ? Operation::EndScratch : Operation::CancelScratch, g);
      if (accepted) h->top = 0;
      break;
    case SQ_TRANSPORT_RIM_STEP:
      accepted = h->step_pace(v);
      if (accepted && starts_rim) h->rim = h->last_gesture = g;
      break;
    case SQ_TRANSPORT_RIM_RETURN:
      accepted = h->submit(Operation::ReturnResidentPace, 0, h->source.base_speed);
      if (accepted) h->rim = 0;
      break;
    case SQ_TRANSPORT_SET_BASE_SPEED:
      accepted = h->submit(Operation::ReturnResidentPace, 0, v);
      if (accepted) h->source.base_speed = v;
      break;
  }
  if (!accepted) return SQ_TRANSPORT_CORE_REJECTED;
  if (op == SQ_TRANSPORT_SEEK_PAUSED && h->file) h->file->seek_sequence = h->structural;
  if (gesture_op) h->event_order = c->event_order;
  *sequence = op == SQ_TRANSPORT_TOP_MOVE ? h->sequence : h->structural;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_snapshot(sq_transport_device *h, uint64_t owner,
                                           sq_transport_snapshot_v1 *out) {
  if (!out) return SQ_TRANSPORT_INVALID;
  *out = {};
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  const auto complete = h->output.engine.completedStructuralSequence();
  tr::Snapshot snapshot;
  if (!h->output.engine.snapshot(snapshot)) return SQ_TRANSPORT_BUSY;
  if (complete == h->structural) h->retiring.reset();
  const auto &deck = snapshot.decks[0];
  out->owner = owner; out->output_stream_epoch = h->output.epoch;
  out->source_id = deck.identity; out->generation = deck.generation;
  out->rendered_frames = snapshot.renderedFrames;
  out->completed_structural_sequence = complete;
  out->last_move_sequence = deck.lastMoveSequence;
  out->traversal_revision = deck.traversalRevision;
  out->top_gesture = deck.gesture; out->rim_gesture = h->rim;
  out->accepted_source_id = h->source.identity; out->accepted_generation = h->source.generation;
  out->accepted_structural_sequence = h->structural;
  out->natural_end_count = deck.naturalEndCount;
  out->natural_end_source_id = deck.naturalEndIdentity;
  out->natural_end_generation = deck.naturalEndGeneration;
  out->natural_end_traversal_revision = deck.naturalEndTraversalRevision;
  out->natural_end_output_stream_epoch = deck.naturalEndOutputStreamEpoch;
  out->source_frame = deck.sourceFrame; out->rate = deck.rate;
  out->playing = deck.playing;
  out->device_result = h->device_result();
  out->native_error = h->device ? sq_device_native_error(h->device) : h->failed_open_native;
  if (h->opened) out->transport_flags |= SQ_TRANSPORT_OUTPUT_OPEN;
  if (h->opened && h->device->started && out->device_result == SQ_DEVICE_OK)
    out->transport_flags |= SQ_TRANSPORT_OUTPUT_STARTED;
  if (deck.heldZero) out->transport_flags |= SQ_TRANSPORT_TOP_AT_ZERO;
  return SQ_TRANSPORT_OK;
}

sq_transport_result sq_transport_close(sq_transport_device **host, uint64_t owner) {
  if (!host) return SQ_TRANSPORT_INVALID;
  auto *h = *host;
  if (const auto status = check(h, owner); status != SQ_TRANSPORT_OK) return status;
  if (sq_device_close(h->device) != SQ_DEVICE_OK) return SQ_TRANSPORT_DEVICE_ERROR;
  delete h;
  *host = nullptr;
  return SQ_TRANSPORT_OK;
}
}
