#include "soundq_transport_device.h"

#include <algorithm>
#include <cassert>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include <fcntl.h>
#include <string>
#include <thread>
#include <unistd.h>

extern "C" {
int32_t sq_ffi_test_callback(uint32_t);
float sq_ffi_test_sample(uint32_t);
uint32_t sq_ffi_test_calls(uint32_t);
int32_t sq_ffi_test_set_result(uint32_t, int32_t, int32_t);
int32_t sq_ffi_test_hold_signed(uint32_t, unsigned);
void sq_ffi_test_finish_block();
void sq_ffi_test_hold_file_source_read(unsigned, uint64_t, uint64_t);
unsigned sq_ffi_test_entered_file_read();
void sq_ffi_test_hold_file_read(unsigned);
uint64_t sq_ffi_test_finished_file_refills();
}

namespace {
constexpr uint32_t a = SQ_TRANSPORT_SLOT_A, b = SQ_TRANSPORT_SLOT_B;
constexpr uint64_t owner = 421, a_id = 10, b_id = 23, a_gen = 41;
constexpr uint32_t rate = 48000, block = 256, page = SQ_TRANSPORT_FILE_PAGE_FRAMES;
constexpr uint32_t extent = 12 * page + 137;
static_assert(sizeof(sq_transport_command_v1) == 56);
static_assert(sizeof(sq_transport_snapshot_v1) == 176);
static_assert(sizeof(sq_transport_file_state_v1) == 88);
static_assert(sizeof(sq_transport_snapshot_v2) == 528);
static_assert(offsetof(sq_transport_slot_state_v2, file) == 176);
sq_transport_device *host = nullptr;
uint64_t b_gen = 1, epoch = 0, seen_frames = 0, compared = 0;
double a_frame = 0, b_frame = 0, peak = 0;
const char *phase = "initial";
uint32_t a_wave = a;
bool a_muted = false;
FILE *raw = nullptr;

int pcm(uint32_t deck, uint64_t i, unsigned ch) {
  const int sample = static_cast<int>((i * (deck == a ? (ch ? 67 : 29) :
      deck == b ? (ch ? 83 : 101) : (ch ? 17 : 31))) % 4703);
  if (deck == a) return ch ? -5100 - sample : 4100 + sample;
  if (deck == b) return ch ? 7000 + sample : -7100 - sample;
  return ch ? -2100 + sample : 2100 - sample;
}
void little(FILE *file, uint32_t bits, unsigned bytes) {
  for (unsigned n = 0; n < bytes; ++n) assert(fputc((bits >> (8 * n)) & 255, file) != EOF);
}
void wav(const std::string &path, uint32_t deck, uint32_t frames = extent) {
  auto *file = fopen(path.c_str(), "wb"); assert(file);
  assert(fwrite("RIFF", 1, 4, file) == 4); little(file, 36 + 4 * frames, 4);
  assert(fwrite("WAVEfmt ", 1, 8, file) == 8); little(file, 16, 4);
  little(file, 1, 2); little(file, 2, 2); little(file, rate, 4); little(file, rate * 4, 4);
  little(file, 4, 2); little(file, 16, 2);
  assert(fwrite("data", 1, 4, file) == 4); little(file, 4 * frames, 4);
  for (uint32_t i = 0; i < frames; ++i)
    for (unsigned ch = 0; ch < 2; ++ch) little(file, static_cast<uint16_t>(pcm(deck, i, ch)), 2);
  assert(fclose(file) == 0);
}
double tap(uint32_t deck, double frame, unsigned ch) {
  const auto i = static_cast<uint64_t>(frame);
  const auto j = std::min<uint64_t>(i + 1, extent - 1);
  const double t = frame - i;
  return (pcm(deck, i, ch) * (1 - t) + pcm(deck, j, ch) * t) / 32768.;
}
void check_pcm(uint32_t n, bool play_a = true, bool play_b = false, bool reverse = false) {
  for (uint32_t i = 0; i < n; ++i) {
    const double speed = reverse ? -std::min(1., (i + 1) / 128.) : 1.;
    for (unsigned ch = 0; ch < 2; ++ch) {
      const auto expected = (play_a && !a_muted && a_frame < extent ? tap(a_wave, a_frame, ch) : 0.) +
          (play_b && b_frame < extent ? std::abs(speed) * tap(b, b_frame, ch) : 0.);
      const double actual = sq_ffi_test_sample(2 * i + ch);
      if (raw) fprintf(raw, "%s,%llu,%u,%.5f,%.5f,%.9g,%.9g\n", phase,
          static_cast<unsigned long long>(compared + i), ch, a_frame, b_frame, expected, actual);
      const auto error = std::abs(actual - expected);
      if (!std::isfinite(actual) || error > (raw ? 0 : 1e-7)) {
        fprintf(stderr, "%s: frame %llu ch %u A=%.5f B=%.5f expected %.9f got %.9f\n", phase,
            static_cast<unsigned long long>(compared + i), ch, a_frame, b_frame, expected, actual);
        std::abort();
      }
      peak = std::max(peak, error);
    }
    if (play_a) a_frame = std::min<double>(extent, a_frame + 1);
    if (play_b) b_frame = std::clamp(b_frame + speed, 0., static_cast<double>(extent));
  }
  compared += n;
}
void render(uint32_t n = 1, bool play_a = true, bool play_b = false, bool reverse = false) {
  assert(sq_ffi_test_callback(n) == 0);
  check_pcm(n, play_a, play_b, reverse);
}
sq_transport_snapshot_v2 poll() {
  sq_transport_snapshot_v2 s{};
  assert(sq_transport_poll_v2(host, owner, &s) == SQ_TRANSPORT_OK);
  const auto &sa = s.slots[a].transport, &sb = s.slots[b].transport;
  if (!epoch) epoch = sa.output_stream_epoch;
  assert(epoch && sa.output_stream_epoch == epoch && sb.output_stream_epoch == epoch);
  assert(sa.owner == owner && sb.owner == owner);
  assert(sa.rendered_frames == sb.rendered_frames && sa.rendered_frames >= seen_frames);
  seen_frames = sa.rendered_frames;
  assert(sa.accepted_structural_sequence == sb.accepted_structural_sequence);
  assert(sa.completed_structural_sequence == sb.completed_structural_sequence);
  assert(sa.device_result == sb.device_result && sa.native_error == sb.native_error);
  for (const auto &d : s.slots) {
    assert(d.file.window_first_frame <= d.file.window_end_frame);
    assert(d.file.window_end_frame - d.file.window_first_frame <= 4 * page);
  }
  return s;
}
template <class Pred, class Tick> void until(Pred pred, Tick tick) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (!pred()) {
    if (std::chrono::steady_clock::now() >= deadline) {
      fprintf(stderr, "%s: observation deadline\n", phase); std::abort();
    }
    tick();
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
}
sq_transport_slot_state_v2 wait_phase(uint32_t slot, uint32_t file_phase, bool play_a, bool play_b) {
  sq_transport_slot_state_v2 s{};
  until([&] { s = poll().slots[slot]; return s.file.phase == file_phase; },
        [&] { render(1, play_a, play_b); });
  return s;
}
void wait_held(unsigned stage, bool play_a = true) {
  until([&] { return sq_ffi_test_entered_file_read() == stage; }, [&] { render(1, play_a); });
}
int fd(const std::string &path, bool cloexec = true) {
  const int f = open(path.c_str(), O_RDONLY | (cloexec ? O_CLOEXEC : 0)); assert(f >= 0); return f;
}
void closed(int f) { errno = 0; assert(fcntl(f, F_GETFD) == -1 && errno == EBADF); }
uint64_t receipt(sq_transport_result result, sq_transport_result want, uint64_t seq,
                 bool permits_zero = false) {
  if (result != want) fprintf(stderr, "%s: expected status %u got %u\n", phase, want, result);
  assert(result == want);
  assert(want != SQ_TRANSPORT_OK || permits_zero || seq > 0);
  assert(want == SQ_TRANSPORT_OK || seq == 0);
  return seq;
}
uint64_t control(uint32_t slot, uint64_t id, uint64_t gen, uint32_t op, double value = 0,
                 uint64_t gesture = 0, uint64_t order = 0, sq_transport_result want = SQ_TRANSPORT_OK) {
  uint64_t seq = UINT64_MAX;
  const sq_transport_command_v1 c{id, gen, gesture, order, 0, value, op, 0};
  const auto result = sq_transport_control_v2(host, owner, slot, &c, &seq);
  return receipt(result, want, seq);
}
uint64_t commit(uint32_t slot, uint64_t id, uint64_t gen, sq_transport_result want = SQ_TRANSPORT_OK) {
  uint64_t seq = UINT64_MAX;
  const auto result = sq_transport_commit_v2(host, owner, slot, id, gen, &seq);
  return receipt(result, want, seq);
}
uint64_t detach(uint32_t slot, uint64_t id, uint64_t gen, sq_transport_result want = SQ_TRANSPORT_OK) {
  uint64_t seq = UINT64_MAX;
  const auto result = sq_transport_detach_v2(host, owner, slot, id, gen, &seq);
  return receipt(result, want, seq, true);
}
void b_hold(unsigned stage) { sq_ffi_test_hold_file_source_read(stage, b_id, b_gen); }
void ready_to_command(bool play_a, bool play_b) {
  until([] { const auto s = poll().slots[a].transport;
            return s.completed_structural_sequence == s.accepted_structural_sequence; },
        [&] { render(1, play_a, play_b); });
}
void verify_eof(const sq_transport_snapshot_v1 &s, uint64_t id, uint64_t gen, uint64_t traversal) {
  assert(s.source_frame == extent && !s.playing && s.natural_end_count == 1);
  assert(s.natural_end_source_id == id && s.natural_end_generation == gen);
  assert(s.natural_end_traversal_revision == traversal && s.natural_end_output_stream_epoch == epoch);
}

// Equal-distance scratch in opposite directions. Poll once per 8 ms, not per
// sample. Derive the first inaccessible tap from the original acknowledged
// windows, independently of when a worker wakes or a new window is submitted.
void scratch_pressure(const std::string &left, const std::string &right, const std::string &mode) {
  const bool exhaust = mode == "refill_edge", short_a = mode == "refill_short";
  constexpr uint32_t quantum = 128, group = 3 * quantum, delay = 18 * group;
  static_assert(1000 * delay == 144 * rate);
  assert(sq_transport_create(owner, rate, 4096, &host) == SQ_TRANSPORT_OK);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  for (auto slot : {a, b}) {
    const auto id = slot == a ? a_id : b_id, gen = slot == a ? a_gen : b_gen;
    assert(sq_transport_stage_fd_v2(host, owner, slot, id, gen, fd(slot == a ? left : right), 1) == SQ_TRANSPORT_OK);
    wait_phase(slot, SQ_TRANSPORT_FILE_PRIMED, false, false);
    commit(slot, id, gen); render(1, false, false);
    assert(poll().slots[slot].file.phase == SQ_TRANSPORT_FILE_READY);
  }
  control(b, b_id, b_gen, SQ_TRANSPORT_SEEK_PAUSED, 12 * page - 130);
  render(1, false, false);
  wait_phase(b, SQ_TRANSPORT_FILE_READY, false, false);
  control(a, a_id, a_gen, SQ_TRANSPORT_PLAY); render(4);
  control(a, a_id, a_gen, SQ_TRANSPORT_TOP_BEGIN, 0, 1, 1);
  assert(sq_ffi_test_callback(quantum) == 0);
  control(b, b_id, b_gen, SQ_TRANSPORT_PLAY); assert(sq_ffi_test_callback(1) == 0);
  control(b, b_id, b_gen, SQ_TRANSPORT_TOP_BEGIN, 0, 1, 1);
  assert(sq_ffi_test_callback(quantum) == 0);
  auto snap = poll();
  const auto initial = snap;
  double pos[]{67.5, 12 * page - 65.5};
  const auto upper = initial.slots[a].file.window_end_frame;
  const auto lower = initial.slots[b].file.window_first_frame;
  assert(upper == 4 * page && lower == 8 * page);
  for (auto slot : {a, b}) {
    assert(snap.slots[slot].transport.source_frame == pos[slot]);
    assert(snap.slots[slot].file.flags == SQ_TRANSPORT_FILE_HELD_ZERO);
  }
  // The first 128 steps sum to 516, 508 fewer than a full-speed block.
  const uint32_t edge[]{static_cast<uint32_t>(std::ceil((upper - 1 - pos[a] + 508) / 8)),
                        static_cast<uint32_t>((pos[b] - lower + 508) / 8) + 1};
  const auto replies = sq_ffi_test_finished_file_refills();
  sq_ffi_test_hold_file_read(2);
  uint32_t elapsed = 0, missed[2]{};
  bool slides[2]{};
  double speed = 0;
  auto tick = [&](double target = 8.) {
    const auto prior = snap.slots[a].transport;
    const bool pending = prior.accepted_structural_sequence != prior.completed_structural_sequence;
    // B was the last seek serviced, so A wins a simultaneous reply.
    const bool extended[]{slides[a] || pending, slides[b] || (pending && slides[a])};
    const sq_transport_mixer_command_v1 center{epoch, {{a_id, a_gen}, {b_id, b_gen}}, .5,
        SQ_TRANSPORT_MIXER_CROSSFADER, SQ_TRANSPORT_MIXER_PAIR};
    uint64_t mixer = 0, moves[2]{};
    if (pending) assert(sq_transport_mixer_submit_v1(host, owner, &center, &mixer) == SQ_TRANSPORT_BUSY && !mixer);
    for (unsigned block_index = 0; block_index < 3; ++block_index) {
      if (block_index == unsigned(pending)) {
        const auto order = 2 + elapsed / group;
        moves[a] = control(a, a_id, a_gen, SQ_TRANSPORT_TOP_MOVE, target, 1, order);
        moves[b] = control(b, b_id, b_gen, SQ_TRANSPORT_TOP_MOVE, -target, 1, order);
        assert(sq_transport_mixer_submit_v1(host, owner, &center, &mixer) == SQ_TRANSPORT_OK && mixer > moves[b]);
      }
      assert(sq_ffi_test_callback(quantum) == 0);
      const double step = (target - speed) / quantum;
      for (unsigned i = 0; i < quantum; ++i, ++elapsed) {
        speed += step;
        double sum[2]{};
        for (auto slot : {a, b}) {
          if (!extended[slot] && (slot == a ? pos[a] >= upper - 1 : pos[b] < lower)) {
            assert(missed[slot] || elapsed == edge[slot]);
            ++missed[slot];
            continue;
          }
          for (unsigned ch = 0; ch < 2; ++ch) sum[ch] += tap(slot, pos[slot], ch) * std::min(1., std::abs(speed));
          pos[slot] += slot == a ? speed : -speed;
        }
        for (unsigned ch = 0; ch < 2; ++ch) assert(sq_ffi_test_sample(2 * i + ch) == float(sum[ch]));
      }
    }
    sq_transport_mixer_receipt_v1 ack{};
    assert(sq_transport_mixer_read_v1(host, owner, &ack) == SQ_TRANSPORT_OK);
    assert(ack.sequence == mixer && ack.result == SQ_TRANSPORT_MIXER_APPLIED && ack.completed_structural_sequence == mixer);
    snap = poll();
    for (auto slot : {a, b}) {
      const auto &d = snap.slots[slot];
      assert(d.transport.playing && d.transport.source_frame == pos[slot] && d.transport.rate == (slot == a ? target : -target));
      assert(d.transport.last_move_sequence == moves[slot] && d.transport.top_gesture == 1);
      assert(d.transport.traversal_revision == initial.slots[slot].transport.traversal_revision);
      assert(d.transport.rendered_frames == initial.slots[slot].transport.rendered_frames + elapsed);
      assert(!d.file.decoder_status && d.file.missing_pcm_frames == missed[slot]);
      slides[slot] = d.file.window_first_frame != initial.slots[slot].file.window_first_frame;
    }
  };
  // Fixed checkpoints on the gesture clock. Hold past both old edges as a
  // negative control; otherwise give the workers exactly 144 ms of pressure.
  while (elapsed < (exhaust ? 16 : 9) * group) tick();
  phase = "scratch refill did not start by the tap budget checkpoint";
  until([] { return sq_ffi_test_entered_file_read() == 2; }, [] {});
  if (mode == "refill_turn" || short_a) {
    // Do not poll again until all expected workers have replied. One entered
    // gate alone cannot prove simultaneous requests. A fully resident A
    // must not try to read past the last page even at full scratch speed.
    const auto expected = replies + (short_a ? 1 : 2);
    sq_ffi_test_hold_file_read(0);
    phase = "scratch workers requested by the same checkpoint";
    until([&] { return sq_ffi_test_finished_file_refills() == expected; }, [] {});
    snap = poll();
    const auto &t = snap.slots[a].transport;
    assert(t.completed_structural_sequence == t.accepted_structural_sequence);
    // Turn back into the pages an immediate slide would have evicted.
    for (int i = 0; i < 16; ++i) tick(-1);
    assert(pos[a] < page && pos[b] > 11 * page);
    for (int i = 0; i < 8; ++i) tick(0);
    for (const auto &d : snap.slots) assert(d.file.flags == SQ_TRANSPORT_FILE_HELD_ZERO);
    for (int i = 0; i < 48; ++i) tick(1);
    assert(pos[a] > page && pos[b] < 11 * page && !slides[a] && !slides[b]);
    assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
    assert(sq_ffi_test_finished_file_refills() == expected);
    return;
  }
  const auto start = elapsed;
  while (elapsed < start + delay) tick();
  assert(sq_ffi_test_entered_file_read() == 2 && sq_ffi_test_finished_file_refills() == replies);
  assert(!slides[a] && !slides[b]);
  printf("at=%u delay=%u first unavailable A/B=%u/%u remaining=%u/%u missing=%u/%u cursor=%.1f/%.1f\n",
         start, delay, edge[a], edge[b], edge[a] - start, edge[b] - start, missed[a], missed[b], pos[a], pos[b]);
  fflush(stdout);
  sq_ffi_test_hold_file_read(0);
  until([&] { return sq_ffi_test_finished_file_refills() == replies + 2; }, [] {});
  snap = poll();
  assert(snap.slots[a].transport.accepted_structural_sequence > snap.slots[a].transport.completed_structural_sequence);
  // The shared frontier admits one replacement at a time. Hold any further
  // catch-up reads so the first pair alone must clear the original edges.
  sq_ffi_test_hold_file_read(2);
  tick(); assert(slides[a] && !slides[b]);
  const auto ack_a = elapsed;
  tick(); assert(slides[a] && slides[b]);
  const auto ack_b = elapsed;
  while (elapsed < 36 * group) tick();
  assert(snap.slots[a].file.window_end_frame == upper + page && snap.slots[b].file.window_first_frame == lower - page);
  for (auto slot : {a, b}) {
    assert(missed[slot] == (exhaust ? start + delay + slot * group - edge[slot] : 0));
    assert(snap.slots[slot].file.phase == SQ_TRANSPORT_FILE_READY);
  }
  printf("slides observed by A/B=%u/%u; checked %u frames; total missing=%u/%u\n",
         ack_a, ack_b, elapsed, missed[a], missed[b]);
  sq_ffi_test_hold_file_read(0);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
}

void exercise(const std::string &a_wav, const std::string &b_wav) {
  assert(sq_transport_create(owner, rate, block, &host) == SQ_TRANSPORT_OK);
  const int a_fd = fd(a_wav);
  assert(sq_transport_attach_file_fd(host, owner, a_id, a_gen, a_fd, 1) == SQ_TRANSPORT_OK);
  const int bad_slot = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner, 2, b_id, b_gen, bad_slot, 1) == SQ_TRANSPORT_INVALID);
  closed(bad_slot);
  const int wrong_owner = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner + 1, b, b_id, b_gen, wrong_owner, 1) == SQ_TRANSPORT_WRONG_OWNER);
  closed(wrong_owner);

  phase = "stage without output, then cancel";
  const int canceled = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner, b, b_id, b_gen, canceled, 1) == SQ_TRANSPORT_OK);
  until([] { return poll().slots[b].file.phase == SQ_TRANSPORT_FILE_PRIMED; }, [] {});
  auto s = poll();
  assert(s.slots[b].file.source_frames == extent && s.slots[b].file.source_rate_hz == rate);
  assert(!s.slots[b].file.assignment_sequence && !s.slots[b].transport.source_id);
  assert(!s.slots[b].transport.transport_flags && !s.slots[b].transport.rendered_frames);
  assert(sq_ffi_test_calls(0) == 0 && sq_ffi_test_calls(1) == 0);
  commit(b, b_id, b_gen, SQ_TRANSPORT_BAD_STATE);
  assert(detach(b, b_id, b_gen) == 0);
  until([] { return poll().slots[b].file.phase == SQ_TRANSPORT_FILE_DRAINED; }, [] {});
  closed(canceled);

  phase = "B decoder refusal, A forward";
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  const auto initial_a = wait_phase(a, SQ_TRANSPORT_FILE_READY, false, false);
  assert(initial_a.file.assignment_sequence && initial_a.transport.traversal_revision == initial_a.file.assignment_sequence);
  const auto play_a = control(a, a_id, a_gen, SQ_TRANSPORT_PLAY);
  const int rejected = fd(b_wav, false);
  ++b_gen;
  assert(sq_transport_stage_fd_v2(host, owner, b, b_id, b_gen, rejected, 1) == SQ_TRANSPORT_OK);
  // The B worker may fail before wait_phase needs to render. Give admitted A Play
  // a real callback, independently of B worker scheduling, and verify its PCM.
  render(1);
  assert(wait_phase(b, SQ_TRANSPORT_FILE_FAILED, true, false).file.decoder_status != 0);
  commit(b, b_id, b_gen, SQ_TRANSPORT_BAD_STATE);
  assert(detach(b, b_id, b_gen) == 0);
  assert(wait_phase(b, SQ_TRANSPORT_FILE_DRAINED, true, false).file.flags == SQ_TRANSPORT_FILE_WORKER_JOINED);
  closed(rejected);
  assert(poll().slots[a].transport.completed_structural_sequence == play_a);

  phase = "B initial worker held across A refill";
  ++b_gen;
  const int active = fd(b_wav);
  b_hold(1);
  assert(sq_transport_stage_fd_v2(host, owner, b, b_id, b_gen, active, 1) == SQ_TRANSPORT_OK);
  wait_held(1);
  commit(b, b_id, b_gen, SQ_TRANSPORT_BUSY);
  while (a_frame < 2 * page + block) { render(block); poll(); }
  until([] { return poll().slots[a].file.window_first_frame == page; }, [] { render(); });
  s = poll();
  assert(sq_ffi_test_entered_file_read() == 1 && s.slots[b].file.phase == SQ_TRANSPORT_FILE_PREPARING);
  assert(!s.slots[b].transport.source_id && s.slots[a].file.missing_pcm_frames == 0);
  const auto a_refill = s.slots[a].transport.completed_structural_sequence;
  assert(a_refill > play_a);
  b_hold(0);
  const auto primed = wait_phase(b, SQ_TRANSPORT_FILE_PRIMED, true, false);
  assert(!primed.file.assignment_sequence && !primed.transport.source_id && !primed.transport.playing);
  render(29); assert(poll().slots[b].transport.accepted_structural_sequence == a_refill);
  commit(a, b_id, b_gen, SQ_TRANSPORT_STALE_SOURCE);
  commit(b, b_id, b_gen - 1, SQ_TRANSPORT_STALE_SOURCE);
  control(b, b_id, b_gen, SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_STALE_SOURCE);
  const int occupied = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner, b, b_id, b_gen + 1, occupied, 1) == SQ_TRANSPORT_BUSY);
  closed(occupied);

  phase = "B commit only, post-block receipt";
  const auto binding = commit(b, b_id, b_gen);
  assert(binding > a_refill);
  control(b, b_id, b_gen, SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BUSY);
  control(a, a_id, a_gen, SQ_TRANSPORT_PAUSE, 0, 0, 0, SQ_TRANSPORT_BUSY);
  assert(sq_ffi_test_hold_signed(17, 3) == 0);
  const auto before_ack = poll().slots[b];
  assert(before_ack.transport.source_id == b_id && before_ack.transport.generation == b_gen);
  assert(!before_ack.transport.playing && before_ack.transport.source_frame == 0);
  assert(before_ack.file.assignment_sequence == binding && before_ack.file.window_end_frame == 0);
  assert(before_ack.transport.completed_structural_sequence == a_refill);
  sq_ffi_test_finish_block(); check_pcm(17);
  const auto bound = poll().slots[b];
  assert(bound.file.phase == SQ_TRANSPORT_FILE_READY && bound.file.window_end_frame == 4 * page);
  assert(bound.transport.traversal_revision == binding);
  control(b, b_id, b_gen, SQ_TRANSPORT_TOP_BEGIN, 0, 7, 1, SQ_TRANSPORT_BAD_STATE);
  render(31);

  phase = "B seek, one stereo sum, exact A/B stamps";
  const auto cue = control(b, b_id, b_gen, SQ_TRANSPORT_SEEK_PAUSED, 512.5);
  b_frame = 512.5; render(47);
  s = poll();
  assert(s.slots[b].transport.traversal_revision == cue && s.slots[b].transport.source_frame == b_frame);
  assert(s.slots[a].transport.traversal_revision == initial_a.file.assignment_sequence);
  control(b, b_id, b_gen, SQ_TRANSPORT_PLAY); render(73, true, true);
  control(a, a_id, a_gen - 1, SQ_TRANSPORT_PAUSE, 0, 0, 0, SQ_TRANSPORT_STALE_SOURCE);
  control(b, a_id, a_gen, SQ_TRANSPORT_PAUSE, 0, 0, 0, SQ_TRANSPORT_STALE_SOURCE);
  detach(b, b_id, b_gen - 1, SQ_TRANSPORT_STALE_SOURCE);
  render(61, true, true);
  s = poll();
  assert(s.slots[a].transport.source_frame == a_frame && s.slots[b].transport.source_frame == b_frame);

  phase = "B park, reverse, return; A advances";
  control(b, b_id, b_gen, SQ_TRANSPORT_PAUSE); render(17);
  const auto top = control(b, b_id, b_gen, SQ_TRANSPORT_TOP_BEGIN, 0, 7, 1); render(13);
  s = poll();
  assert(s.slots[b].transport.top_gesture == 7 && s.slots[b].transport.traversal_revision == top);
  assert(s.slots[b].file.flags == SQ_TRANSPORT_FILE_HELD_ZERO && !s.slots[a].transport.top_gesture);
  const auto reverse = control(b, b_id, b_gen, SQ_TRANSPORT_TOP_MOVE, -1, 7, 2);
  render(192, true, true, true);
  assert(poll().slots[b].transport.last_move_sequence == reverse);
  control(b, b_id, b_gen, SQ_TRANSPORT_TOP_END, 0, 7, 3); render(19);
  s = poll();
  assert(!s.slots[b].transport.playing && s.slots[b].transport.source_frame == b_frame);

  phase = "B nonresident cue/refill and independently attributed EOF";
  b_hold(2);
  const auto tail_seek = control(b, b_id, b_gen, SQ_TRANSPORT_SEEK_PAUSED, extent - 19.5);
  b_frame = extent - 19.5; render(9);
  assert(poll().slots[b].file.phase == SQ_TRANSPORT_FILE_BUFFERING);
  wait_held(2);
  control(b, b_id, b_gen, SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BUSY);
  for (unsigned i = 0; i < 4; ++i) { render(67); poll(); }
  assert(sq_ffi_test_entered_file_read() == 2);
  b_hold(0);
  const auto refilled = wait_phase(b, SQ_TRANSPORT_FILE_READY, true, false);
  assert(refilled.file.window_first_frame >= 8 * page && refilled.file.window_end_frame == extent);
  assert(refilled.transport.source_frame == b_frame && refilled.transport.traversal_revision == tail_seek);
  const auto endpoint_seek = control(b, b_id, b_gen, SQ_TRANSPORT_SEEK_PAUSED, extent);
  b_frame = extent; render(9);
  const auto endpoint = poll().slots[b];
  assert(endpoint.file.phase == SQ_TRANSPORT_FILE_READY && endpoint.transport.source_frame == b_frame);
  assert(endpoint.transport.traversal_revision == endpoint_seek && endpoint.transport.completed_structural_sequence == endpoint_seek);
  assert(!endpoint.transport.playing && !endpoint.transport.natural_end_count);
  // Main's exact decoded-endpoint contract applies to explicit v2 slots as
  // well. READY proves taps, not that an ordinary Play has forward audio.
  control(b, b_id, b_gen, SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BAD_STATE);
  render(5); // A alone; the rejected Play consumed no FIFO slot.
  const auto still_parked = poll().slots[b].transport;
  assert(still_parked.accepted_structural_sequence == endpoint.transport.accepted_structural_sequence);
  assert(still_parked.source_frame == extent && !still_parked.natural_end_count);
  const auto last_cue = control(b, b_id, b_gen, SQ_TRANSPORT_SEEK_PAUSED, extent - 19.5);
  b_frame = extent - 19.5; render(9);
  const auto resumed = poll().slots[b];
  assert(resumed.file.phase == SQ_TRANSPORT_FILE_READY && resumed.transport.source_frame == b_frame);
  assert(resumed.transport.traversal_revision == last_cue && !resumed.transport.natural_end_count);
  control(b, b_id, b_gen, SQ_TRANSPORT_PLAY); render(43, true, true);
  s = poll();
  verify_eof(s.slots[b].transport, b_id, b_gen, last_cue);
  assert(!s.slots[a].transport.natural_end_count);

  phase = "B unassign ACK before held worker exit";
  b_hold(2);
  control(b, b_id, b_gen, SQ_TRANSPORT_SEEK_PAUSED, 2 * page + .25); render(7); poll();
  wait_held(2);
  const auto retired = detach(b, b_id, b_gen);
  assert(retired > last_cue);
  render(37);
  const auto draining = poll().slots[b];
  assert(!draining.transport.source_id && draining.transport.completed_structural_sequence == retired);
  assert(draining.file.phase == SQ_TRANSPORT_FILE_DRAINING && !draining.file.flags);
  assert(draining.file.window_end_frame == extent && fcntl(active, F_GETFD) >= 0);
  const int premature = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner, b, b_id, b_gen + 1, premature, 1) == SQ_TRANSPORT_BUSY);
  closed(premature);
  const auto peer_pending = control(a, a_id, a_gen, SQ_TRANSPORT_SET_BASE_SPEED, 1);
  assert(peer_pending > retired);
  b_hold(0);
  // B has its own unassign receipt. Deliberately don't pump A's later receipt.
  sq_transport_slot_state_v2 drained{};
  until([&] { drained = poll().slots[b]; return drained.file.phase == SQ_TRANSPORT_FILE_DRAINED; }, [] {});
  assert(drained.transport.completed_structural_sequence == retired);
  assert(drained.transport.accepted_structural_sequence == peer_pending);
  assert(drained.file.flags == SQ_TRANSPORT_FILE_WORKER_JOINED && drained.file.retire_sequence == retired);
  assert(!drained.file.window_end_frame && !drained.transport.accepted_source_id);
  closed(active);
  render(19);

  phase = "B reuse; A retires after worker-first but before ACK";
  ++b_gen;
  const int incoming = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner, b, b_id, b_gen, incoming, 1) == SQ_TRANSPORT_OK);
  wait_phase(b, SQ_TRANSPORT_FILE_PRIMED, true, false);
  commit(b, b_id, b_gen); render(3); poll();
  b_frame = 0; control(b, b_id, b_gen, SQ_TRANSPORT_PLAY); render(15, true, true);
  detach(b, b_id, b_gen - 1, SQ_TRANSPORT_STALE_SOURCE);
  control(b, b_id, b_gen - 1, SQ_TRANSPORT_SEEK_PAUSED, 1, 0, 0, SQ_TRANSPORT_STALE_SOURCE);
  control(a, a_id, a_gen, SQ_TRANSPORT_PAUSE); render(8, false, true);
  const auto a_last_cue = control(a, a_id, a_gen, SQ_TRANSPORT_SEEK_PAUSED, extent - 17.25);
  a_frame = extent - 17.25; render(11, false, true);
  wait_phase(a, SQ_TRANSPORT_FILE_READY, false, true);
  control(a, a_id, a_gen, SQ_TRANSPORT_PLAY); render(31, true, true);
  s = poll();
  verify_eof(s.slots[a].transport, a_id, a_gen, a_last_cue);
  assert(!s.slots[b].transport.natural_end_count);
  ready_to_command(false, true);
  const auto retire_a = detach(a, a_id, a_gen);
  assert(sq_ffi_test_hold_signed(7, 3) == 0);
  until([] { return poll().slots[a].file.flags == SQ_TRANSPORT_FILE_WORKER_JOINED; }, [] {});
  s = poll();
  assert(s.slots[a].file.phase == SQ_TRANSPORT_FILE_DRAINING && s.slots[a].file.window_end_frame == extent);
  assert(s.slots[a].transport.completed_structural_sequence < retire_a && !s.slots[a].transport.source_id);
  assert(s.slots[b].transport.source_frame == b_frame + 7 && s.slots[b].transport.playing);
  sq_ffi_test_finish_block(); check_pcm(7, false, true);
  assert(poll().slots[a].file.phase == SQ_TRANSPORT_FILE_DRAINED); closed(a_fd);
  control(a, a_id, a_gen, SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_STALE_SOURCE);
  render(23, false, true);

  phase = "A reuse leaves B intact; failed close retains both owners";
  const int replacement = fd(a_wav);
  assert(sq_transport_stage_fd_v2(host, owner, a, a_id, a_gen + 1, replacement, 1) == SQ_TRANSPORT_OK);
  wait_phase(a, SQ_TRANSPORT_FILE_PRIMED, false, true);
  commit(a, a_id, a_gen + 1); render(9, false, true);
  s = poll();
  assert(s.slots[a].file.phase == SQ_TRANSPORT_FILE_READY && s.slots[a].transport.generation == a_gen + 1);
  assert(s.slots[b].transport.playing && s.slots[b].transport.source_frame == b_frame);
  detach(a, a_id, a_gen, SQ_TRANSPORT_STALE_SOURCE);
  control(a, a_id, a_gen, SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_STALE_SOURCE);
  render(13, false, true);
  assert(sq_ffi_test_calls(0) == 1 && sq_ffi_test_calls(1) == 1 && sq_ffi_test_calls(3) == 0);
  assert(sq_ffi_test_set_result(3, SQ_DEVICE_CLOSE_FAILED, -909) == 0);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_DEVICE_ERROR && host);
  s = poll();
  assert(s.slots[a].transport.device_result == SQ_DEVICE_CLOSE_FAILED && s.slots[b].transport.native_error == -909);
  assert(fcntl(replacement, F_GETFD) >= 0 && fcntl(incoming, F_GETFD) >= 0);
  assert(sq_ffi_test_set_result(3, SQ_DEVICE_OK, 0) == 0);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
  assert(sq_ffi_test_calls(3) == 2); closed(incoming); closed(replacement);
  printf("two-slot real stereo: %llu every-frame comparisons, max absolute error %.9g; one open/start, close retry proved\n",
      static_cast<unsigned long long>(compared), peak);
}
// Resolve the additive ABI at runtime so the identical fixture can exercise the
// occupied-v2-stage blocker on the predecessor (not just fail to link).
template<class Fn> Fn symbol(const char *name) { return reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, name)); }
int replace_a(const std::string &a_wav, const std::string &b_wav,
              const std::string &next_wav, bool renew_pair) {
  auto stage = symbol<decltype(&sq_transport_replace_stage_fd_v1)>("sq_transport_replace_stage_fd_v1");
  auto observe = symbol<decltype(&sq_transport_replace_poll_v1)>("sq_transport_replace_poll_v1");
  auto swap = symbol<decltype(&sq_transport_replace_commit_v1)>("sq_transport_replace_commit_v1");
  auto cancel = symbol<decltype(&sq_transport_replace_cancel_v1)>("sq_transport_replace_cancel_v1");
  assert(sq_transport_create(owner, rate, block, &host) == SQ_TRANSPORT_OK);
  const int incumbent = fd(a_wav), peer = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner, a, a_id, a_gen, incumbent, 1) == SQ_TRANSPORT_OK);
  assert(sq_transport_stage_fd_v2(host, owner, b, b_id, b_gen, peer, 1) == SQ_TRANSPORT_OK);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  for (uint32_t slot : {a, b}) {
    wait_phase(slot, SQ_TRANSPORT_FILE_PRIMED, false, false);
    commit(slot, slot == a ? a_id : b_id, slot == a ? a_gen : b_gen);
    render(1, false, false);
    assert(poll().slots[slot].file.phase == SQ_TRANSPORT_FILE_READY);
  }
  control(a, a_id, a_gen, SQ_TRANSPORT_PLAY); render(9);
  control(b, b_id, b_gen, SQ_TRANSPORT_PLAY); render(11, true, true);
  const auto cutoff = poll().slots[a].transport.completed_structural_sequence;
  phase = "occupied v2 stage blocker";
  const int occupied = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner, a, a_id + 1, a_gen + 1, occupied, 1) == SQ_TRANSPORT_BUSY);
  closed(occupied); render(13, true, true);
  assert(poll().slots[a].transport.completed_structural_sequence == cutoff);
  if (!stage || !observe || !swap || !cancel) {
    fprintf(stderr, "RED: occupied v2 stage returned BUSY and consumed fd with exact incumbent A+B PCM; no safe staging primitive\n");
    assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
    return 23;
  }
  auto key = sq_transport_replacement_key_v1{epoch, a_id, a_gen, a_id + 1, a_gen + 1, a, 0};
  auto state = [&]() {
    sq_transport_replacement_state_v1 read{};
    assert(observe(host, owner, &key, &read) == SQ_TRANSPORT_OK);
    assert(read.candidate.source_id == key.source_id && read.candidate.generation == key.generation);
    return read;
  };
  auto replace = [&](sq_transport_result want) {
    uint64_t seq = UINT64_MAX;
    const auto got = swap(host, owner, &key, &seq);
    return receipt(got, want, seq);
  };
  phase = "retire off-renderer candidate during captured callback";
  sq_ffi_test_hold_file_source_read(1, key.source_id, key.generation);
  const int cancelled = fd(b_wav);
  assert(stage(host, owner, &key, cancelled, 1) == SQ_TRANSPORT_OK);
  until([] { return sq_ffi_test_entered_file_read() == 1; }, [&] { render(1, true, true); });
  assert(state().candidate.phase == SQ_TRANSPORT_FILE_PREPARING);
  replace(SQ_TRANSPORT_BUSY);
  assert(sq_ffi_test_hold_signed(17, 1) == 0);
  const auto peer_pending = control(b, b_id, b_gen, SQ_TRANSPORT_SET_BASE_SPEED, 1);
  assert(cancel(host, owner, &key) == SQ_TRANSPORT_OK);
  assert(state().candidate.phase == SQ_TRANSPORT_FILE_DRAINING);
  replace(SQ_TRANSPORT_BAD_STATE);
  auto hold = poll();
  assert(hold.slots[a].transport.generation == a_gen && hold.slots[a].transport.playing &&
      hold.slots[a].transport.completed_structural_sequence == cutoff);
  sq_ffi_test_finish_block(); check_pcm(17, true, true);
  render(19, true, true);
  assert(poll().slots[b].transport.completed_structural_sequence == peer_pending);
  sq_ffi_test_hold_file_source_read(0, 0, 0);
  until([&] { return state().candidate.phase == SQ_TRANSPORT_FILE_DRAINED; }, [] {});
  closed(cancelled);
  const int stale_retry = fd(b_wav);
  assert(stage(host, owner, &key, stale_retry, 1) == SQ_TRANSPORT_STALE_SOURCE);
  closed(stale_retry);

  phase = "reject malformed original without taking incumbent";
  ++key.generation;
  // A real acquired descriptor that the decoder must reject (read-only dir).
  const auto slash = a_wav.find_last_of('/');
  const int bad = fd(a_wav.substr(0, slash));
  assert(stage(host, owner, &key, bad, 1) == SQ_TRANSPORT_OK);
  until([&] { return state().candidate.phase == SQ_TRANSPORT_FILE_FAILED; }, [&] { render(1, true, true); });
  assert(state().candidate.decoder_status != 0);
  replace(SQ_TRANSPORT_BAD_STATE);
  assert(poll().slots[a].transport.completed_structural_sequence == peer_pending);
  assert(cancel(host, owner, &key) == SQ_TRANSPORT_OK);
  until([&] { return state().candidate.phase == SQ_TRANSPORT_FILE_DRAINED; }, [] {});
  closed(bad);

  phase = "prime without borrowing incumbent slot";
  ++key.generation;
  const int candidate = fd(next_wav);
  assert(stage(host, owner, &key, candidate, 1) == SQ_TRANSPORT_OK);
  until([&] { return state().candidate.phase == SQ_TRANSPORT_FILE_PRIMED; }, [&] { render(1, true, true); });
  assert(state().candidate.assignment_sequence == 0 && state().candidate.source_frames == extent);
  auto wrong = key; ++wrong.output_stream_epoch;
  uint64_t seq = UINT64_MAX;
  assert(swap(host, owner, &wrong, &seq) == SQ_TRANSPORT_STALE_EPOCH && seq == 0);
  wrong = key; ++wrong.incumbent_generation;
  assert(swap(host, owner, &wrong, &seq) == SQ_TRANSPORT_STALE_SOURCE && seq == 0);
  assert(cancel(host, owner, &wrong) == SQ_TRANSPORT_STALE_SOURCE);

  phase = "commit after callback captured incumbent FIFO";
  assert(sq_ffi_test_hold_signed(31, 1) == 0);
  const auto accepted = replace(SQ_TRANSPORT_OK);
  assert(replace(SQ_TRANSPORT_OK) == accepted);
  assert(cancel(host, owner, &key) == SQ_TRANSPORT_BAD_STATE);
  assert(!state().outgoing_drained && fcntl(incumbent, F_GETFD) >= 0);
  control(a, a_id, a_gen, SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_STALE_SOURCE);
  sq_ffi_test_finish_block(); check_pcm(31, true, true);
  phase = "new snapshot held before structural ACK";
  assert(sq_ffi_test_hold_signed(23, 3) == 0);
  hold = poll();
  assert(hold.slots[a].transport.generation == key.generation);
  assert(hold.slots[a].transport.completed_structural_sequence < accepted);
  assert(hold.slots[a].file.phase != SQ_TRANSPORT_FILE_READY);
  control(a, key.source_id, key.generation, SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BUSY);
  assert(!state().outgoing_drained && fcntl(incumbent, F_GETFD) >= 0);
  sq_ffi_test_finish_block(); check_pcm(23, false, true);
  auto assert_ready = [&](uint64_t accepted_sequence) {
    const auto both = poll();
    const auto &x = both.slots[a], &y = both.slots[b];
    assert(x.file.phase == SQ_TRANSPORT_FILE_READY && x.file.source_rate_hz == rate &&
           x.file.source_frames == extent && x.file.assignment_sequence == accepted_sequence);
    assert(x.transport.source_id == key.source_id && x.transport.generation == key.generation &&
           x.transport.accepted_source_id == key.source_id && x.transport.accepted_generation == key.generation &&
           x.transport.traversal_revision == accepted_sequence &&
           x.transport.completed_structural_sequence == accepted_sequence &&
           !x.transport.playing && !x.transport.source_frame && !x.transport.natural_end_count);
    assert(y.transport.source_id == b_id && y.transport.generation == b_gen &&
           y.transport.source_frame == b_frame && y.transport.playing && !y.transport.natural_end_count);
  };
  assert_ready(accepted);
  until([&] { return state().outgoing_drained != 0; }, [] {});
  closed(incumbent);
  phase = "explicit Play of new A PCM and unchanged peer";
  a_frame = 0; a_wave = 2;
  control(a, key.source_id, key.generation, SQ_TRANSPORT_PLAY);
  render(43, true, true);
  const auto before_repeat = key;

  phase = "repeat same source id with a distinct generation and B-only master";
  sq_transport_mixer_command_v1 mix{epoch, {{key.source_id, key.generation}, {b_id, b_gen}},
      1, SQ_TRANSPORT_MIXER_CROSSFADER, SQ_TRANSPORT_MIXER_PAIR};
  assert(sq_transport_mixer_submit_v1(host, owner, &mix, &seq) == SQ_TRANSPORT_OK);
  // 10 ms master slew at 48 kHz; resume the independent PCM comparison
  // after all 480 ramp frames (which still advance both source cursors).
  for (unsigned n = 0; n < 2; ++n) assert(sq_ffi_test_callback(240) == 0);
  a_frame += 480; b_frame += 480;
  a_muted = true;
  render(29, true, true);
  key.incumbent_source_id = key.source_id; key.incumbent_generation = key.generation; ++key.generation;
  const int repeated = fd(next_wav);
  assert(stage(host, owner, &key, repeated, 1) == SQ_TRANSPORT_OK);
  until([&] { return state().candidate.phase == SQ_TRANSPORT_FILE_PRIMED; }, [&] { render(1, true, true); });
  assert(swap(host, owner, &before_repeat, &seq) == SQ_TRANSPORT_STALE_SOURCE && seq == 0);
  // Primed does not authorize queuing over the peer's entered structural work.
  assert(sq_ffi_test_hold_signed(7, 1) == 0);
  const auto pace = control(b, b_id, b_gen, SQ_TRANSPORT_SET_BASE_SPEED, 1);
  replace(SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block(); check_pcm(7, true, true);
  render(9, true, true);
  assert(poll().slots[b].transport.completed_structural_sequence == pace);
  const auto repeated_seq = replace(SQ_TRANSPORT_OK);
  a_frame = 0;
  render(37, false, true);
  assert_ready(repeated_seq);
  until([&] { return state().outgoing_drained != 0; }, [] {});
  closed(candidate);
  assert(sq_transport_mixer_submit_v1(host, owner, &mix, &seq) == SQ_TRANSPORT_STALE_SOURCE && seq == 0);
  uint64_t terminal_sequence = repeated_seq;
  if (renew_pair) {
    phase = "fresh pair re-certifies B without touching B PCM";
    mix.slots[a].generation = key.generation;
    assert(sq_transport_mixer_submit_v1(host, owner, &mix, &terminal_sequence) == SQ_TRANSPORT_OK);
    for (unsigned n = 0; n < 2; ++n) render(240, false, true);
  }
  render(23, false, true);
  assert(sq_ffi_test_calls(0) == 1 && sq_ffi_test_calls(1) == 1 && sq_ffi_test_calls(2) == 0 && sq_ffi_test_calls(3) == 0);
  sq_transport_close_outcome_v1 terminal{};
  assert(sq_transport_close_v1(&host, owner, epoch, &terminal) == SQ_TRANSPORT_OK && !host);
  assert(sq_ffi_test_calls(3) == 1 && terminal.drained && terminal.owner == owner && terminal.output_stream_epoch == epoch);
  assert(terminal.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED &&
         terminal.on_air == (renew_pair ? SQ_TRANSPORT_TERMINAL_ON_AIR_B_ONLY :
             SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER));
  assert(terminal.accepted_structural_sequence == terminal_sequence && terminal.completed_structural_sequence == terminal_sequence);
  assert(terminal.slots[a].state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT &&
         terminal.slots[a].source_id == key.source_id && terminal.slots[a].generation == key.generation &&
         terminal.slots[a].source_frame == 0 && terminal.slots[a].intent == SQ_TRANSPORT_TERMINAL_INTENT_PAUSED);
  assert(terminal.slots[b].state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT &&
         terminal.slots[b].source_id == b_id && terminal.slots[b].generation == b_gen &&
         terminal.slots[b].source_frame == b_frame && terminal.slots[b].intent == SQ_TRANSPORT_TERMINAL_INTENT_PLAYING);
  closed(repeated); closed(peer);
  printf("A replacement: %llu stereo frames max error %.9g; assignment ACKs %llu,%llu; epoch %llu; terminal A=%llu/%llu@0 B=%llu/%llu@%.0f; selector %s; open/start/pause/close 1/1/0/1\n",
      static_cast<unsigned long long>(compared), peak, static_cast<unsigned long long>(accepted),
      static_cast<unsigned long long>(repeated_seq), static_cast<unsigned long long>(epoch),
      static_cast<unsigned long long>(key.source_id), static_cast<unsigned long long>(key.generation),
      static_cast<unsigned long long>(b_id), static_cast<unsigned long long>(b_gen), b_frame,
      renew_pair ? "B (renewed pair)" : "unavailable (old pair)");
  return 0;
}
int replace_vacant(const std::string &a_wav, const std::string &b_wav, const std::string &next_wav, bool retry_close) {
  auto vacancy = symbol<decltype(&sq_transport_vacant_peer_v1_read)>("sq_transport_vacant_peer_v1_read");
  auto stage = symbol<decltype(&sq_transport_replace_stage_fd_v2)>("sq_transport_replace_stage_fd_v2");
  auto swap = symbol<decltype(&sq_transport_replace_commit_v2)>("sq_transport_replace_commit_v2");
  auto observe = symbol<decltype(&sq_transport_replace_poll_v1)>("sq_transport_replace_poll_v1");
  auto swap_v1 = symbol<decltype(&sq_transport_replace_commit_v1)>("sq_transport_replace_commit_v1");
  assert(sq_transport_create(owner, rate, block, &host) == SQ_TRANSPORT_OK);
  const int incumbent = fd(a_wav);
  assert(sq_transport_stage_fd_v2(host, owner, a, a_id, a_gen, incumbent, 1) == SQ_TRANSPORT_OK);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  until([] { return poll().slots[a].file.phase == SQ_TRANSPORT_FILE_PRIMED; }, [] {});
  if (!vacancy || !stage || !swap || !observe || !swap_v1) {
    commit(a, a_id, a_gen);
    render(7, false);
    assert(poll().slots[a].file.phase == SQ_TRANSPORT_FILE_READY && !poll().slots[b].transport.source_id);
    control(a, a_id, a_gen, SQ_TRANSPORT_PLAY); render(9);
    const int rejected = fd(next_wav);
    assert(sq_transport_stage_fd_v2(host, owner, a, a_id, a_gen + 1, rejected, 1) == SQ_TRANSPORT_BUSY);
    closed(rejected); render(13);
    fprintf(stderr, "RED: no vacancy-qualified replacement ABI; incumbent A returned exact PCM and B stayed empty\n");
    assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
    return 23;
  }
  auto read = [&](sq_transport_result want) {
    sq_transport_vacant_peer_v1 proof{UINT64_MAX, UINT64_MAX, UINT64_MAX};
    assert(vacancy(host, owner, epoch, &proof) == want);
    assert(proof.output_stream_epoch == (want == SQ_TRANSPORT_OK ? epoch : 0));
    return proof;
  };
  read(SQ_TRANSPORT_BAD_STATE); // Started but no rendered callback.
  commit(a, a_id, a_gen);
  read(SQ_TRANSPORT_BUSY);
  phase = "initial A and render-vacant B";
  render(7, false);
  assert(poll().slots[a].file.phase == SQ_TRANSPORT_FILE_READY);
  const auto first = read(SQ_TRANSPORT_OK);
  assert(!first.callback_generation && !first.accepted_generation);
  sq_transport_vacant_peer_v1 bad{};
  assert(vacancy(host, owner + 1, epoch, &bad) == SQ_TRANSPORT_WRONG_OWNER);
  assert(vacancy(host, owner, epoch + 1, &bad) == SQ_TRANSPORT_STALE_EPOCH);
  control(a, a_id, a_gen, SQ_TRANSPORT_PLAY); render(9);
  auto key = sq_transport_replacement_key_v1{epoch, a_id, a_gen, a_id, a_gen + 1, a, 0};
  auto state = [&] {
    sq_transport_replacement_state_v1 s{};
    assert(observe(host, owner, &key, &s) == SQ_TRANSPORT_OK);
    return s;
  };
  auto replace = [&](const sq_transport_vacant_peer_v1 &proof, sq_transport_result want) {
    uint64_t seq = UINT64_MAX;
    const auto result = swap(host, owner, &key, &proof, &seq);
    return receipt(result, want, seq);
  };
  auto prepare = [&](const sq_transport_vacant_peer_v1 &proof) {
    auto file = fd(next_wav);
    assert(stage(host, owner, &key, &proof, file, 1) == SQ_TRANSPORT_OK);
    return file;
  };
  auto drain_b = [&](int peer) {
    read(SQ_TRANSPORT_BAD_STATE);
    assert(poll().slots[b].file.phase == SQ_TRANSPORT_FILE_DRAINING && fcntl(peer, F_GETFD) >= 0);
    b_hold(0);
    until([] { return poll().slots[b].file.phase == SQ_TRANSPORT_FILE_DRAINED; }, [] {});
    closed(peer);
    return read(SQ_TRANSPORT_OK);
  };
  auto drain_candidate = [&](int file) {
    until([&] { return state().candidate.phase == SQ_TRANSPORT_FILE_DRAINED; }, [] {});
    assert(state().candidate.flags == SQ_TRANSPORT_FILE_WORKER_JOINED);
    closed(file);
    ++key.generation;
  };
  phase = "render-empty B stage and held reader invalidate first vacancy";
  auto candidate = prepare(first);
  b_hold(1);
  auto peer = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner, b, b_id, b_gen, peer, 1) == SQ_TRANSPORT_OK);
  until([] { return sq_ffi_test_entered_file_read() == 1; }, [] {});
  assert(!poll().slots[b].transport.source_id);
  read(SQ_TRANSPORT_BAD_STATE);
  replace(first, SQ_TRANSPORT_STALE_SOURCE);
  assert(detach(b, b_id, b_gen) == 0);
  const auto second = drain_b(peer);
  assert(!second.callback_generation && second.accepted_generation == b_gen);
  drain_candidate(candidate);
  candidate = prepare(second);
  phase = "occupied B then callback tombstone held past unassign ACK";
  ++b_gen;
  peer = fd(b_wav);
  assert(sq_transport_stage_fd_v2(host, owner, b, b_id, b_gen, peer, 1) == SQ_TRANSPORT_OK);
  until([] { return poll().slots[b].file.phase == SQ_TRANSPORT_FILE_PRIMED; }, [] {});
  commit(b, b_id, b_gen); read(SQ_TRANSPORT_BUSY); render(11);
  assert(poll().slots[b].file.phase == SQ_TRANSPORT_FILE_READY);
  read(SQ_TRANSPORT_BAD_STATE);
  b_hold(2);
  control(b, b_id, b_gen, SQ_TRANSPORT_SEEK_PAUSED, 2 * page + .25); render(7); poll();
  until([] { return sq_ffi_test_entered_file_read() == 2; }, [] {});
  const auto retired = detach(b, b_id, b_gen);
  read(SQ_TRANSPORT_BUSY);
  assert(sq_ffi_test_hold_signed(13, 3) == 0);
  assert(!poll().slots[b].transport.source_id); read(SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block(); check_pcm(13);
  const auto draining = poll().slots[b];
  assert(draining.transport.completed_structural_sequence == retired && draining.transport.generation == b_gen);
  const auto third = drain_b(peer);
  assert(third.callback_generation == b_gen && third.accepted_generation == b_gen);
  replace(second, SQ_TRANSPORT_STALE_SOURCE); // delayed commit after vacant -> occupied -> vacant
  drain_candidate(candidate);
  const int rejected = fd(next_wav);
  assert(stage(host, owner, &key, &second, rejected, 1) == SQ_TRANSPORT_STALE_SOURCE);
  closed(rejected);
  phase = "current vacancy commits A only";
  candidate = prepare(third);
  until([&] { return state().candidate.phase == SQ_TRANSPORT_FILE_PRIMED; }, [] {});
  uint64_t seq = UINT64_MAX;
  assert(swap_v1(host, owner, &key, &seq) == SQ_TRANSPORT_STALE_SOURCE && !seq);
  replace(second, SQ_TRANSPORT_STALE_SOURCE); // wrong ticket cannot cancel the legitimate one
  assert(sq_ffi_test_hold_signed(17, 1) == 0);
  const auto accepted = replace(third, SQ_TRANSPORT_OK);
  assert(replace(third, SQ_TRANSPORT_OK) == accepted);
  control(a, a_id, a_gen, SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_STALE_SOURCE);
  sq_ffi_test_finish_block(); check_pcm(17);
  phase = "new A callback publication held before READY";
  assert(sq_ffi_test_hold_signed(19, 3) == 0);
  auto x = poll().slots[a];
  assert(x.transport.generation == key.generation && x.file.phase != SQ_TRANSPORT_FILE_READY);
  assert(x.transport.completed_structural_sequence < accepted && fcntl(incumbent, F_GETFD) >= 0);
  assert(!state().outgoing_drained); read(SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block(); check_pcm(19, false);
  x = poll().slots[a];
  assert(x.file.phase == SQ_TRANSPORT_FILE_READY && x.file.assignment_sequence == accepted);
  assert(x.transport.source_id == key.source_id && x.transport.generation == key.generation &&
      x.transport.traversal_revision == accepted && !x.transport.source_frame && !x.transport.playing);
  assert(read(SQ_TRANSPORT_OK).callback_generation == third.callback_generation);
  until([&] { return state().outgoing_drained != 0; }, [] {});
  closed(incumbent);
  phase = "no implicit Play"; render(23, false);
  phase = "explicit Play current A with B still empty";
  a_frame = 0; a_wave = 2;
  const auto played = control(a, key.source_id, key.generation, SQ_TRANSPORT_PLAY); render(31);
  phase = "shared close with the live file and an unadmitted replacement";
  key.incumbent_generation = key.generation;
  ++key.generation;
  const auto pending_fd = prepare(third);
  until([&] { return state().candidate.phase == SQ_TRANSPORT_FILE_PRIMED; }, [] {});
  assert(state().candidate.assignment_sequence == 0);
  const auto before_close = poll().slots[a].transport;
  assert(before_close.source_id == a_id && before_close.generation == key.incumbent_generation &&
      before_close.source_frame == 31 && before_close.playing &&
      before_close.accepted_structural_sequence == played && before_close.completed_structural_sequence == played);
  sq_transport_close_outcome_v1 terminal{};
  if (retry_close) {
    assert(sq_ffi_test_set_result(3, SQ_DEVICE_CLOSE_FAILED, -909) == 0);
    assert(sq_transport_close_v1(&host, owner, epoch, &terminal) == SQ_TRANSPORT_DEVICE_ERROR && host);
    assert(!terminal.drained && fcntl(candidate, F_GETFD) >= 0 && fcntl(pending_fd, F_GETFD) >= 0);
    assert(sq_ffi_test_set_result(3, SQ_DEVICE_OK, 0) == 0);
  }
  assert(sq_transport_close_v1(&host, owner, epoch, &terminal) == SQ_TRANSPORT_OK && !host);
  assert(terminal.drained && terminal.owner == owner && terminal.output_stream_epoch == epoch);
  if (retry_close) {
    assert(terminal.terminal_state == SQ_TRANSPORT_TERMINAL_DEVICE_FAULT &&
        terminal.device_result == SQ_DEVICE_CLOSE_FAILED && terminal.native_error == -909 &&
        terminal.on_air == SQ_TRANSPORT_TERMINAL_ON_AIR_NONE && !terminal.rendered_frames);
  } else {
    assert(terminal.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED &&
        terminal.accepted_structural_sequence == played && terminal.completed_structural_sequence == played);
    assert(terminal.slots[a].source_id == key.source_id && terminal.slots[a].generation == key.incumbent_generation &&
        terminal.slots[a].source_frame == 31 && terminal.slots[a].intent == SQ_TRANSPORT_TERMINAL_INTENT_PLAYING);
    assert(terminal.slots[b].state == SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED &&
        terminal.on_air == SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER);
  }
  closed(candidate); closed(pending_fd);
  const unsigned close_attempts = retry_close ? 2 : 1;
  assert(sq_ffi_test_calls(0) == 1 && sq_ffi_test_calls(1) == 1 && sq_ffi_test_calls(2) == 0 &&
      sq_ffi_test_calls(3) == close_attempts);
  printf("vacancy: %llu stereo frames max error %.9g; B tombstones %llu/%llu -> %llu/%llu -> %llu/%llu; "
         "explicit A at %.0f; no selector (%s); open/start/pause/close attempts 1/1/0/%u\n",
      static_cast<unsigned long long>(compared), peak,
      static_cast<unsigned long long>(first.callback_generation), static_cast<unsigned long long>(first.accepted_generation),
      static_cast<unsigned long long>(second.callback_generation), static_cast<unsigned long long>(second.accepted_generation),
      static_cast<unsigned long long>(third.callback_generation), static_cast<unsigned long long>(third.accepted_generation),
      before_close.source_frame, retry_close ? "sticky device fault" : "vacant v1", close_attempts);
      return 0;
}
}

int main(int argc, char **argv) {
  const std::string mode = argc == 3 ? argv[2] : "";
  const bool refill = mode == "refill_pressure" || mode == "refill_edge" || mode == "refill_turn" || mode == "refill_short";
  if (argc != 2 && !refill && mode != "replace" && mode != "replace_renewed" &&
      mode != "vacant" && mode != "vacant_close_retry") {
    fprintf(stderr, "usage: %s directory [refill_pressure|refill_edge|refill_turn|refill_short|"
                    "replace|replace_renewed|vacant|vacant_close_retry]\n", argv[0]);
    return 2;
  }
  std::string dir = std::string(argv[1]) + "/two-slot-XXXXXX";
  assert(mkdtemp(dir.data()));
  const auto a_wav = dir + "/a.wav", b_wav = dir + "/b.wav";
  wav(a_wav, a, mode == "refill_short" ? 4 * page : extent);
  wav(b_wav, b, refill ? 12 * page : extent);
  int status = 0;
  if (refill) {
    scratch_pressure(a_wav, b_wav, mode);
  } else if (argc == 3) {
    const auto next_wav = dir + "/next.wav";
    wav(next_wav, 2);
    raw = fopen((std::string(argv[1]) + "/" + argv[2] + "-a-pcm.csv").c_str(), "w"); assert(raw);
    fputs("phase,compared_frame,channel,a_frame,b_frame,expected,actual\n", raw);
    if (std::string(argv[2]) == "vacant" || std::string(argv[2]) == "vacant_close_retry")
      status = replace_vacant(a_wav, b_wav, next_wav, std::string(argv[2]) == "vacant_close_retry");
    else status = replace_a(a_wav, b_wav, next_wav, std::string(argv[2]) == "replace_renewed");
    assert(fclose(raw) == 0);
    assert(unlink(next_wav.c_str()) == 0);
  } else {
    exercise(a_wav, b_wav);
  }
  assert(unlink(a_wav.c_str()) == 0 && unlink(b_wav.c_str()) == 0 && rmdir(dir.c_str()) == 0);
  return status;
}
