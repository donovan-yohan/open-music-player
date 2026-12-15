#include "soundq_transport_device.h"

#include <algorithm>
#include <array>
#include <cassert>
#include <chrono>
#include <cinttypes>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <fcntl.h>
#include <limits>
#include <string>
#include <thread>
#include <unistd.h>

extern "C" {
int32_t sq_ffi_test_reset();
int32_t sq_ffi_test_callback(uint32_t);
float sq_ffi_test_sample(uint32_t);
uint32_t sq_ffi_test_calls(uint32_t);
int32_t sq_ffi_test_hold_signed(uint32_t, unsigned);
void sq_ffi_test_finish_block();
void sq_ffi_test_hold_file_source_read(unsigned, uint64_t, uint64_t);
unsigned sq_ffi_test_entered_file_read();
uint64_t sq_ffi_test_finished_file_refills();
}

namespace {
constexpr uint64_t owner = 219;
constexpr uint32_t block = 256, long_extent = 144012, short_extent = 80000;
constexpr uint32_t in = SQ_TRANSPORT_LOOP_IN, out = SQ_TRANSPORT_LOOP_OUT, exit_loop = SQ_TRANSPORT_LOOP_EXIT;
using Command = sq_transport_loop_command_v1;
using Receipt = sq_transport_loop_receipt_v1;
using State = sq_transport_slot_state_v2;

int code(unsigned slot, uint32_t frame, unsigned channel, unsigned variant = 0) {
  // Stereo and deck-distinguishing, with page-dependent phase and no clipping.
  const auto n = static_cast<int>((frame + variant * 37) % 127);
  if (slot == 0) return channel == 0 ? 32 * n + 4400 : 11 * n - 2400;
  return channel == 0 ? 17 * n - 3400 : 28 * n + 3000;
}
void le(FILE *file, uint32_t bits, unsigned bytes) {
  for (unsigned n = 0; n < bytes; ++n) assert(fputc((bits >> (8 * n)) & 255, file) != EOF);
}
void wav(const std::string &path, unsigned slot, uint32_t frames, unsigned variant = 0, uint32_t rate = 24000) {
  auto *file = fopen(path.c_str(), "wb"); assert(file);
  assert(fwrite("RIFF", 1, 4, file) == 4); le(file, 36 + 4 * frames, 4);
  assert(fwrite("WAVEfmt ", 1, 8, file) == 8); le(file, 16, 4);
  le(file, 1, 2); le(file, 2, 2); le(file, rate, 4); le(file, rate * 4, 4);
  le(file, 4, 2); le(file, 16, 2);
  assert(fwrite("data", 1, 4, file) == 4); le(file, 4 * frames, 4);
  for (uint32_t i = 0; i < frames; ++i)
    for (unsigned ch = 0; ch < 2; ++ch) le(file, static_cast<uint16_t>(code(slot, i, ch, variant)), 2);
  assert(fclose(file) == 0);
}
template<class Predicate> void wait_for(Predicate until) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (!until()) {
    assert(std::chrono::steady_clock::now() < deadline);
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
}

struct Model {
  double position = 0, speed = 0, level = 1;
  double lo = -1, hi = -1, clock_ratio = .5;
  bool playing = false;
  uint32_t rate_ramp = 0;
  double target = 0, delta = 0;
  enum Level { unity, scratch, returning } law = unity;
  void ramp(double to) { target = to; delta = (to - speed) / 128; rate_ramp = 128; }
  void step() {
    if (rate_ramp && --rate_ramp == 0) speed = target;
    else if (rate_ramp) speed += delta;
    level = law == scratch ? std::min(1., std::abs(speed)) :
        law == returning ? std::min(1., std::abs(speed) / 1.5) : 1.;
  }
  void advance(uint32_t extent) {
    if (!playing) return;
    position += speed * clock_ratio;
    if (hi >= 0 && position >= hi) position = lo + std::fmod(position - hi, hi - lo);
    else if (position >= extent) { position = extent; playing = false; }
  }
  void clear() { lo = hi = -1; }
};

struct Fixture {
  const unsigned active, peer, active_rate;
  const std::array<std::string, 2> paths;
  std::array<Model, 2> deck{};
  std::array<uint64_t, 2> ids{322, 593}, generations{9, 13};
  std::array<unsigned, 2> variants{};
  sq_transport_device *host = nullptr;
  sq_transport_master_reader_v1 *played = nullptr;
  uint64_t epoch = 0, rendered = 0;

  Fixture(const std::string &dir, unsigned slot, const char *test = "manual-loop", bool read_played = false, unsigned rate = 24000)
      : active(slot), peer(1 - slot), active_rate(rate),
      paths{dir + "/" + test + "-" + std::to_string(slot) + "-A.wav",
            dir + "/" + test + "-" + std::to_string(slot) + "-B.wav"} {
    assert(sq_ffi_test_reset() == 0);
    for (unsigned i : {0, 1}) wav(paths[i], i, extent(i), 0, i == active ? active_rate : 24000);
    assert(sq_transport_create(owner, 48000, block, &host) == SQ_TRANSPORT_OK);
    if (read_played) {
      const auto output_epoch = poll().slots[slot].transport.output_stream_epoch;
      assert(output_epoch && sq_transport_master_reader_open_v1(host, owner, output_epoch, &played) == SQ_TRANSPORT_OK);
    }
    assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
    assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
    epoch = poll().slots[active].transport.output_stream_epoch;
    assert(epoch != 0);
    bind(peer); bind(active);
    play(peer);
  }
  ~Fixture() {
    if (host) assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
    if (played) assert(sq_transport_master_reader_release_v1(&played, owner) == SQ_TRANSPORT_OK && !played);
    assert(sq_ffi_test_calls(0) == 1 && sq_ffi_test_calls(1) == 1 && sq_ffi_test_calls(3) == 1);
    for (const auto &p : paths) assert(unlink(p.c_str()) == 0);
  }
  uint32_t extent(unsigned slot) const { return slot == active ? long_extent : short_extent; }
  sq_transport_snapshot_v2 poll() {
    sq_transport_snapshot_v2 s{};
    assert(sq_transport_poll_v2(host, owner, &s) == SQ_TRANSPORT_OK);
    return s;
  }
  State state() { return poll().slots[active]; }
  void check_clock(uint64_t natural = 0) {
    const auto s = poll();
    for (unsigned slot : {0, 1}) {
      const auto &v = s.slots[slot];
      assert(v.transport.source_frame == deck[slot].position && v.transport.playing == deck[slot].playing);
      assert(v.transport.rendered_frames == rendered && v.transport.output_stream_epoch == epoch);
      assert(v.transport.natural_end_count == (slot == active ? natural : 0));
      assert(v.file.missing_pcm_frames == 0 && !(v.file.flags & SQ_TRANSPORT_FILE_NO_DATA));
    }
  }
  void bind(unsigned slot) {
    const auto fd = open(paths[slot].c_str(), O_RDONLY | O_CLOEXEC); assert(fd >= 0);
    const double base = slot == active ? (active_rate == 48000 ? .75 : 1.5) : .5;
    assert(sq_transport_stage_fd_v2(host, owner, slot, ids[slot], generations[slot], fd, base) == SQ_TRANSPORT_OK);
    wait_for([&] { return poll().slots[slot].file.phase == SQ_TRANSPORT_FILE_PRIMED; });
    const auto staged = poll().slots[slot];
    assert(!staged.transport.source_id && !staged.file.assignment_sequence);
    assert(staged.file.source_frames == extent(slot) && staged.file.source_rate_hz == (slot == active ? active_rate : 24000));
    uint64_t s = 0;
    assert(sq_transport_commit_v2(host, owner, slot, ids[slot], generations[slot], &s) == SQ_TRANSPORT_OK);
    deck[slot] = {}; deck[slot].speed = base; deck[slot].clock_ratio = staged.file.source_rate_hz / 48000.;
    render(1);
    const auto ready = poll().slots[slot];
    assert(s && ready.transport.completed_structural_sequence == s && ready.file.phase == SQ_TRANSPORT_FILE_READY);
    assert(!ready.transport.playing && ready.transport.source_frame == 0);
  }
  Command capture(unsigned op) {
    const auto v = state().transport;
    return {v.output_stream_epoch, v.source_id, v.generation, v.traversal_revision, op, active};
  }
  uint64_t submit(const Command &c, sq_transport_result expected = SQ_TRANSPORT_OK) {
    uint64_t s = UINT64_MAX;
    const auto got = sq_transport_loop_submit_v1(host, owner, &c, &s);
    if (got != expected) {
      std::fprintf(stderr, "slot %u live loop operation %u: expected %u, got %u\n", c.slot, c.operation, expected, got);
      std::abort();
    }
    assert(expected == SQ_TRANSPORT_OK ? s != 0 : s == 0);
    return s;
  }
  Receipt receipt() {
    Receipt r{};
    assert(sq_transport_loop_read_v1(host, owner, active, &r) == SQ_TRANSPORT_OK);
    assert(r.slot == active && r.reserved == 0 && r.completed_structural_sequence >= r.sequence);
    return r;
  }
  void result(const Command &c, uint64_t seq, double lo, double hi, uint32_t want = SQ_TRANSPORT_LOOP_APPLIED) {
    const auto r = receipt();
    assert(r.sequence == seq && r.operation == c.operation && r.result == want);
    assert(r.output_stream_epoch == c.output_stream_epoch && r.source_id == c.source_id && r.generation == c.generation);
    assert(r.command_traversal_revision == c.traversal_revision &&
        r.traversal_revision == (c.operation == out && want == SQ_TRANSPORT_LOOP_APPLIED ? seq : c.traversal_revision));
    assert(r.loop_in_frame == lo && r.loop_out_frame == hi);
  }
  uint64_t control(unsigned slot, unsigned op, double value = 0, uint64_t gesture = 0, uint64_t order = 0) {
    const sq_transport_command_v1 c{ids[slot], generations[slot], gesture, order, 0, value, op, 0};
    uint64_t s = 0;
    assert(sq_transport_control_v2(host, owner, slot, &c, &s) == SQ_TRANSPORT_OK && s);
    return s;
  }
  void seek(double to) {
    assert(!deck[active].playing);
    control(active, SQ_TRANSPORT_SEEK_PAUSED, to);
    deck[active].position = to; deck[active].clear(); render(1);
  }
  void play(unsigned slot) { control(slot, SQ_TRANSPORT_PLAY); deck[slot].playing = true; render(1); }
  void pause() { control(active, SQ_TRANSPORT_PAUSE); deck[active].playing = false; render(1); }
  void samples(uint32_t n, bool missing_active_taps = false) {
    for (uint32_t j = 0; j < n; ++j) {
      for (auto &d : deck) d.step();
      for (unsigned ch : {0, 1}) {
        double sum = 0;
        for (unsigned slot : {0, 1}) {
          const auto &d = deck[slot];
          if (!d.playing || d.speed == 0 || (missing_active_taps && slot == active)) continue;
          const auto f = static_cast<uint32_t>(d.position);
          const auto next = std::min(f + 1, extent(slot) - 1);
          const auto fraction = d.position - f;
          const int low = code(slot, f, ch, variants[slot]), high = code(slot, next, ch, variants[slot]);
          const double pcm = (low + (high - low) * fraction) / 32768.;
          sum += pcm * d.level;
        }
        const auto expected = static_cast<float>(sum);
        const auto found = sq_ffi_test_sample(2 * j + ch);
        if (std::memcmp(&found, &expected, sizeof found) != 0) {
          std::fprintf(stderr, "slot %u exact peer+target PCM mismatch at block frame %u/%u, positions %.9f %.9f: %.9g != %.9g\n",
              active, j, ch, deck[0].position, deck[1].position, found, expected);
          std::abort();
        }
      }
      for (unsigned slot : {0, 1})
        if (!missing_active_taps || slot != active) deck[slot].advance(extent(slot));
    }
    rendered += n;
  }
  void render(uint32_t n) {
    while (n) {
      const auto k = std::min(n, block);
      assert(sq_ffi_test_callback(k) == 0); samples(k); n -= k;
    }
  }
  void retire() {
    uint64_t s = 0;
    assert(sq_transport_detach_v2(host, owner, active, ids[active], generations[active], &s) == SQ_TRANSPORT_OK && s);
    deck[active].playing = false;
    assert(sq_ffi_test_hold_signed(5, 3) == 0);
    wait_for([&] { return state().file.flags & SQ_TRANSPORT_FILE_WORKER_JOINED; });
    const auto held = state();
    assert(!held.transport.source_id && held.transport.completed_structural_sequence < s);
    assert(held.file.phase == SQ_TRANSPORT_FILE_DRAINING && receipt().source_id == ids[active]);
    sq_ffi_test_finish_block(); samples(5);
    wait_for([&] { return state().file.phase == SQ_TRANSPORT_FILE_DRAINED; });
    assert(state().file.flags & SQ_TRANSPORT_FILE_WORKER_JOINED);
    const auto r = receipt();
    assert(!r.sequence && !r.source_id && r.result == SQ_TRANSPORT_LOOP_NONE &&
        r.loop_in_frame == -1 && r.loop_out_frame == -1);
  }
};

void manual(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot);
  auto &d = f.deck[slot];
  f.seek(23997.75); f.play(slot);
  const auto mark = f.capture(in);
  auto invalid = mark;
  ++invalid.output_stream_epoch; f.submit(invalid, SQ_TRANSPORT_STALE_EPOCH);
  assert(sq_ffi_test_hold_signed(1, 1) == 0); // this block already holds the old FIFO head
  const auto mark_seq = f.submit(mark);
  assert(f.receipt().result == SQ_TRANSPORT_LOOP_NONE);
  sq_ffi_test_finish_block(); f.samples(1);
  const double lo = d.lo = d.position;
  assert(lo == 23999.25);
  f.render(1); // executes IN at lo; no receipt read until successor in flight
  f.render(32004);
  const double hi = d.position;
  assert(hi == 48003);

  const auto refills = sq_ffi_test_finished_file_refills();
  sq_ffi_test_hold_file_source_read(2, f.ids[slot], f.generations[slot]);
  const auto arm = f.capture(out); // queues real refill [24000,120000), which could evict IN
  wait_for([] { return sq_ffi_test_entered_file_read() == 2; });
  const auto arm_seq = f.submit(arm);
  assert(sq_ffi_test_hold_signed(5, 3) == 0); // NEW snapshot, OLD post-block frontier
  const auto held = f.state();
  assert(held.transport.traversal_revision == arm_seq && held.transport.rendered_frames == f.rendered + 5);
  assert(held.transport.completed_structural_sequence == mark_seq && held.file.window_first_frame == 0);
  f.result(mark, mark_seq, lo, -1);
  f.submit(arm, SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block();
  d.position = lo; d.hi = hi; f.samples(5);
  f.result(arm, arm_seq, lo, hi);
  assert(f.state().transport.traversal_revision == arm_seq);

  sq_ffi_test_hold_file_source_read(0, 0, 0);
  wait_for([&] { return sq_ffi_test_finished_file_refills() == refills + 1; });
  f.render(31997); // return near OUT where the ready refill covers cursor but not IN
  assert(d.position >= 48000 && d.position < hi);
  const auto rim = f.control(slot, SQ_TRANSPORT_RIM_STEP, 1.75, 1, 1); // same descriptor, larger fractional step
  d.speed = 1.75;
  f.render(1);
  const auto pinned = f.state(); // ready reply would be submitted here without the pin
  f.render(11); // overshoot wraps into the first page, every sample is checked
  assert(pinned.transport.accepted_structural_sequence == rim && pinned.file.window_first_frame == 0);
  f.check_clock(); f.result(arm, arm_seq, lo, hi);
  f.render(27500); f.check_clock(); // another fractional wrap, even with a ready competing worker reply
  auto stale = arm;
  stale.operation = exit_loop;
  f.submit(stale, SQ_TRANSPORT_STALE_TRAVERSAL);
  const auto release = f.capture(exit_loop);
  const auto release_seq = f.submit(release);
  assert(sq_ffi_test_hold_signed(3, 3) == 0);
  f.result(arm, arm_seq, lo, hi);
  assert(f.state().transport.accepted_structural_sequence == release_seq);
  sq_ffi_test_finish_block();
  d.clear(); f.samples(3); // no cursor jump, remains positive even with rim active
  f.result(release, release_seq, -1, -1);
  const auto resumed = f.state();
  assert(resumed.transport.accepted_structural_sequence > release_seq && resumed.file.window_first_frame == 0);
  f.render(1);
  assert(f.state().file.window_first_frame == 24000);
  f.check_clock();
  f.control(slot, SQ_TRANSPORT_RIM_RETURN, 0, 1, 2); d.ramp(1.5); f.render(128);
  std::printf("slot %u pinned range %.2f..%.2f across real worker reply, exact fractional wraps and structural holds\n", slot, lo, hi);

  // Now let ordinary rolling progress far enough to evict a pending mark.
  f.render(50);
  const auto too_wide = f.capture(in);
  const auto bad_lo = d.lo = d.position;
  const auto bad_mark_seq = f.submit(too_wide); f.render(1);
  f.result(too_wide, bad_mark_seq, bad_lo, -1);
  for (double boundary : {55000., 76000., 98000.}) {
    f.render(static_cast<uint32_t>(std::ceil((boundary - d.position) / .75)));
    auto v = f.state();
    const auto center = static_cast<uint64_t>(d.position) / SQ_TRANSPORT_FILE_PAGE_FRAMES;
    const auto window_first = (center - 1) * SQ_TRANSPORT_FILE_PAGE_FRAMES;
    if (v.file.window_first_frame == window_first) continue;
    wait_for([&] {
      v = f.state();
      if (v.transport.accepted_structural_sequence != v.transport.completed_structural_sequence) f.render(1);
      return v.file.window_first_frame == window_first;
    });
  }
  assert(f.state().file.window_first_frame > bad_lo);
  f.submit(f.capture(out), SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE);
  f.render(101); f.check_clock(); f.result(too_wide, bad_mark_seq, bad_lo, -1);

  f.pause(); f.seek(100000.25); f.play(slot);
  const auto before_top_in = f.capture(in);
  d.lo = d.position; f.submit(before_top_in); f.render(8);
  const auto before_top_out = f.capture(out);
  d.hi = d.position;
  const auto before_top_seq = f.submit(before_top_out);
  d.position = d.lo; f.render(29); f.check_clock();
  f.result(before_top_out, before_top_seq, d.lo, d.hi);
  // Reverse is not a reverse loop: Top Begin takes the traversal, drops the
  // loop and gets exact reverse PCM. Exit cannot steal a live top lease.
  const auto top = f.control(slot, SQ_TRANSPORT_TOP_BEGIN, 0, 2, 1);
  d.clear(); d.law = Model::scratch; d.ramp(0); f.render(128);
  f.control(slot, SQ_TRANSPORT_TOP_MOVE, -1, 2, 2); d.ramp(-1); f.render(129);
  const auto reverse = f.capture(exit_loop);
  assert(reverse.traversal_revision == top && f.state().transport.rate == -1);
  f.submit(reverse, SQ_TRANSPORT_BAD_STATE);
  f.control(slot, SQ_TRANSPORT_TOP_END, 0, 2, 3);
  d.law = Model::returning; d.ramp(1.5); f.render(1);
  assert(f.state().transport.rate < 0);
  const auto reverse_exit = f.submit(reverse);
  f.render(7); f.result(reverse, reverse_exit, -1, -1); f.check_clock();
  f.render(120);
  // A fresh finite loop can exit normally and create exactly one natural EOF.
  f.pause(); f.seek(long_extent - 7.25); f.play(slot);
  const auto end_in = f.capture(in);
  d.lo = d.position; f.submit(end_in); f.render(8);
  const auto end_out = f.capture(out);
  d.hi = d.position; assert(d.hi == long_extent - .5);
  const auto end_seq = f.submit(end_out);
  d.position = d.lo; f.render(8);
  f.control(slot, SQ_TRANSPORT_RIM_STEP, 1.75, 3, 1);
  d.speed = 1.75; f.render(32); f.check_clock(); // a raw step would cross decoded EOF, not just OUT
  const auto eof_exit = f.capture(exit_loop);
  const auto eof_exit_seq = f.submit(eof_exit); d.clear(); f.render(40);
  f.result(eof_exit, eof_exit_seq, -1, -1); f.check_clock(1);
  const auto ended = f.state().transport;
  assert(ended.natural_end_source_id == f.ids[slot] && ended.natural_end_generation == f.generations[slot]);
  assert(ended.natural_end_traversal_revision == end_seq && ended.natural_end_output_stream_epoch == f.epoch);

  f.retire();
  ++f.generations[slot]; f.bind(slot); f.play(slot);
  f.submit(eof_exit, SQ_TRANSPORT_STALE_SOURCE); // identical ID, different generation
  assert(f.receipt().result == SQ_TRANSPORT_LOOP_NONE);
  const auto fresh = f.capture(in);
  const auto fresh_lo = d.position;
  const auto fresh_seq = f.submit(fresh); f.render(3); f.result(fresh, fresh_seq, fresh_lo, -1);
  f.check_clock();
  std::printf("slot %u refused evicted range, reverse ownership, true EOF after exit, same-ID retirement and recovery\n", slot);
}

void advancing_guard_refusal(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot);
  auto &d = f.deck[slot];
  const auto refills = sq_ffi_test_finished_file_refills();
  sq_ffi_test_hold_file_source_read(2, f.ids[slot], f.generations[slot]);
  f.seek(95995.5); f.play(slot);
  const auto mark = f.capture(in); // an ordinary edge refill is now held inside the real worker
  wait_for([] { return sq_ffi_test_entered_file_read() == 2; });
  const auto lo = d.lo = d.position;
  const auto mark_seq = f.submit(mark);
  f.render(3);
  assert(d.position == 95998.5);
  const auto arm = f.capture(out);
  assert(sq_ffi_test_hold_signed(1, 1) == 0);
  const auto arm_seq = f.submit(arm); // current range is resident, captured block still advances
  sq_ffi_test_finish_block(); f.samples(1);
  assert(d.position == 95999.25);
  assert(sq_ffi_test_hold_signed(1, 3) == 0);
  const auto held = f.state();
  assert(held.transport.traversal_revision == arm.traversal_revision && held.file.missing_pcm_frames == 1);
  assert(held.transport.source_frame == d.position && held.transport.playing && !held.transport.natural_end_count);
  f.result(mark, mark_seq, lo, -1);
  sq_ffi_test_finish_block(); f.samples(1, true); // ONLY the intentionally starved deck misses; peer is exact
  f.result(arm, arm_seq, lo, -1, SQ_TRANSPORT_LOOP_REFUSED);

  sq_ffi_test_hold_file_source_read(0, 0, 0);
  wait_for([&] { return sq_ffi_test_finished_file_refills() == refills + 1; });
  assert(f.state().transport.accepted_structural_sequence > arm_seq); // refusal released the pin
  f.render(2);
  const auto recovered = f.state();
  assert(recovered.file.window_first_frame == 48000 && recovered.file.missing_pcm_frames == 1);
  assert(recovered.transport.source_frame == d.position && !recovered.transport.natural_end_count);
  // Crossing 96000 also started the ordinary successor window. Accept that
  // receipt before the retry so runner speed cannot choose BUSY vs admission.
  wait_for([&] {
    const auto v = f.state();
    if (v.transport.accepted_structural_sequence != v.transport.completed_structural_sequence) f.render(1);
    return v.file.window_first_frame == 72000;
  });
  const auto retry = f.capture(out);
  const auto hi = d.hi = d.position;
  const auto retry_seq = f.submit(retry);
  d.position = lo;
  f.render(33);
  f.result(retry, retry_seq, lo, hi);
  f.pause(); f.result(retry, retry_seq, lo, hi); // Pause preserves the active loop, not motion
  f.play(slot); f.render(13);
  assert(f.state().file.missing_pcm_frames == 1 && !f.state().transport.natural_end_count);
  f.retire(); // retire the actual pin, with worker-first / FIFO-last custody
  std::printf("slot %u callback guard refusal after FIFO capture, exact peer while starved, refill recovery and pinned retirement\n", slot);
}

void hotcue(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot, "hotcue");
  auto &d = f.deck[slot];
  using Cue = sq_transport_hotcue_command_v1;
  using Reply = sq_transport_hotcue_receipt_v1;
  const auto capture = [&](double frame) {
    const auto key = f.state().transport;
    return Cue{key.output_stream_epoch, key.source_id, key.generation, key.traversal_revision, frame, slot, 0};
  };
  const auto submit = [&](const Cue &c, sq_transport_result want = SQ_TRANSPORT_OK, uint64_t who = owner) {
    uint64_t seq = UINT64_MAX;
    const auto got = sq_transport_hotcue_submit_v1(f.host, who, &c, &seq);
    if (got != want) {
      std::fprintf(stderr, "slot %u hotcue %.3f: expected %u, got %u\n", c.slot, c.target_frame, want, got);
      std::abort();
    }
    assert(want == SQ_TRANSPORT_OK ? seq != 0 : seq == 0);
    return seq;
  };
  const auto read = [&] {
    Reply r{};
    assert(sq_transport_hotcue_read_v1(f.host, owner, slot, &r) == SQ_TRANSPORT_OK);
    assert(r.command.slot == slot && !r.reserved && !r.command.reserved && r.completed_structural_sequence >= r.sequence);
    return r;
  };
  const auto none = [&] {
    const auto r = read();
    assert(r.result == SQ_TRANSPORT_HOTCUE_NONE && !r.sequence && !r.traversal_revision);
    assert(!r.command.output_stream_epoch && !r.command.source_id && !r.command.generation &&
        !r.command.traversal_revision && r.command.target_frame == 0);
  };
  const auto applied = [&](const Cue &c, uint64_t seq) {
    const auto r = read();
    assert(r.result == SQ_TRANSPORT_HOTCUE_APPLIED && r.sequence == seq && r.traversal_revision == seq);
    assert(r.command.output_stream_epoch == c.output_stream_epoch && r.command.source_id == c.source_id &&
        r.command.generation == c.generation && r.command.traversal_revision == c.traversal_revision &&
        r.command.target_frame == c.target_frame);
    return r.completed_structural_sequence;
  };
  const auto paused = capture(23999.25); // taps straddle two resident pages
  submit(paused, SQ_TRANSPORT_WRONG_OWNER, owner + 1);
  auto bad = paused;
  ++bad.output_stream_epoch; submit(bad, SQ_TRANSPORT_STALE_EPOCH);
  bad = paused; bad.slot = f.peer; submit(bad, SQ_TRANSPORT_STALE_SOURCE);
  bad.slot = SQ_TRANSPORT_SLOT_COUNT; submit(bad, SQ_TRANSPORT_INVALID);
  bad = paused; bad.reserved = 1; submit(bad, SQ_TRANSPORT_INVALID);
  bad = paused; bad.target_frame = std::numeric_limits<double>::quiet_NaN(); submit(bad, SQ_TRANSPORT_INVALID);
  assert(f.state().file.window_end_frame == 96000);
  for (double frame : {-0.25, 95999.25, 120000.25, static_cast<double>(long_extent)}) {
    bad = paused; bad.target_frame = frame; submit(bad, SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE);
  }
  f.render(3); f.check_clock(); none();

  assert(sq_ffi_test_hold_signed(3, 1) == 0); // callback has already captured the old FIFO head
  const auto paused_seq = submit(paused);
  none();
  sq_ffi_test_finish_block(); f.samples(3); // peer only, cue is not consumed here
  assert(f.state().transport.source_frame == 0); none();
  assert(sq_ffi_test_hold_signed(7, 3) == 0); // callback snapshot is newer than the post-block frontier
  const auto early = f.state().transport;
  assert(early.source_frame == paused.target_frame && !early.playing && early.traversal_revision == paused_seq);
  assert(early.rendered_frames == f.rendered + 7 && early.completed_structural_sequence < paused_seq);
  none(); submit(paused, SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block(); d.position = paused.target_frame; f.samples(7);
  assert(applied(paused, paused_seq) == paused_seq);
  f.render(11); f.check_clock(); // every target sample remains silent until an explicit Play
  bad = paused; bad.target_frame = 179.5; submit(bad, SQ_TRANSPORT_STALE_TRAVERSAL);
  f.play(slot); f.render(5); f.check_clock(); applied(paused, paused_seq);

  // Preserve the first loop's receipt until a real successor, and prove the
  // hot cue clears an active loop without playing a second voice or changing pace.
  const auto mark = f.capture(in);
  d.lo = d.position; f.submit(mark); f.render(12);
  const auto arm = f.capture(out);
  const auto arm_seq = f.submit(arm);
  d.hi = d.position; d.position = d.lo; f.render(5);
  const auto lo = d.lo, hi = d.hi;
  const Cue playing{f.epoch, f.ids[slot], f.generations[slot], arm_seq, 42031.5, slot, 0};
  const auto playing_seq = submit(playing); // no poll/read of the just-completed loop before cue admission
  assert(sq_ffi_test_hold_signed(23, 3) == 0);
  assert(applied(paused, paused_seq) < playing_seq);
  f.result(arm, arm_seq, lo, hi);
  sq_ffi_test_finish_block(); d.clear(); d.position = playing.target_frame; f.samples(23);
  const Command next_mark{f.epoch, f.ids[slot], f.generations[slot], playing_seq, in, slot};
  d.lo = d.position; const auto next_mark_seq = f.submit(next_mark); f.render(8);
  assert(applied(playing, playing_seq) == next_mark_seq); // not overwritten by a loop or inferred from its frontier
  f.result(next_mark, next_mark_seq, d.lo, -1);
  f.check_clock();

  // Refuse an unavailable target while both decks are audible; neither clock
  // is rewound, paused, starved, or advanced to a synthetic EOF by this refusal.
  const auto missing = capture(120000.25);
  submit(missing, SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE);
  f.render(43); f.check_clock(); assert(applied(playing, playing_seq) == next_mark_seq);

  const auto retiring = capture(774.75);
  const auto retiring_cue = submit(retiring);
  d.clear(); d.position = retiring.target_frame; f.render(13);
  uint64_t detach = 0; // deliberately don't read/poll the newest successful cue first
  assert(sq_transport_detach_v2(f.host, owner, slot, f.ids[slot], f.generations[slot], &detach) == SQ_TRANSPORT_OK);
  assert(detach > retiring_cue && sq_ffi_test_hold_signed(5, 3) == 0);
  const auto removing = f.state();
  assert(!removing.transport.source_id && removing.transport.completed_structural_sequence < detach);
  assert(applied(retiring, retiring_cue) < detach);
  sq_ffi_test_finish_block(); d.playing = false; f.samples(5); none();
  wait_for([&] { return f.state().file.phase == SQ_TRANSPORT_FILE_DRAINED; });

  // A new file with changed contents reuses the source ID but not the generation.
  ++f.generations[slot]; ++f.variants[slot];
  wav(f.paths[slot], slot, f.extent(slot), f.variants[slot]);
  f.bind(slot); none(); submit(retiring, SQ_TRANSPORT_STALE_SOURCE);
  const auto fresh = capture(paused.target_frame);
  const auto fresh_seq = submit(fresh);
  d.position = fresh.target_frame; f.render(11); f.check_clock(); applied(fresh, fresh_seq);
  f.play(slot); f.render(31); f.check_clock(); applied(fresh, fresh_seq);
  std::printf("slot %u paused and forward recall, exact stereo/peer, loop custody, rejected stale/nonresident keys, same-ID recovery\n", slot);
}

void transport_cue(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot, "transport-cue", true);
  auto &d = f.deck[slot];
  const auto contribution = [&] {
    sq_transport_master_contribution_v1 evidence{};
    assert(sq_transport_master_reader_next_v1(f.played, owner, f.epoch, &evidence) == SQ_TRANSPORT_OK);
    return evidence;
  };
  const auto peer_play = contribution();
  assert(peer_play.slot == f.peer && peer_play.source_id == f.ids[f.peer] &&
      peer_play.generation == f.generations[f.peer]);
  assert(!contribution().source_id);
  using Cue = sq_transport_hotcue_command_v1;
  using Reply = sq_transport_hotcue_receipt_v1;
  const auto capture = [&](double frame, uint32_t op) {
    const auto t = f.state().transport;
    return Cue{t.output_stream_epoch, t.source_id, t.generation, t.traversal_revision, frame, slot, op};
  };
  const auto submit = [&](const Cue &c, sq_transport_result want = SQ_TRANSPORT_OK) {
    uint64_t seq = UINT64_MAX;
    const auto result = sq_transport_cue_submit_v1(f.host, owner, &c, &seq);
    if (result != want) {
      std::fprintf(stderr, "transport cue slot %u op %u got %u want %u\n", slot, c.reserved, result, want);
      std::abort();
    }
    assert((seq != 0) == (want == SQ_TRANSPORT_OK));
    return seq;
  };
  const auto receipt = [&] {
    Reply r{};
    assert(sq_transport_cue_read_v1(f.host, owner, slot, &r) == SQ_TRANSPORT_OK);
    return r;
  };
  const auto applied = [&](const Cue &c, uint64_t seq, uint32_t audition) {
    const auto r = receipt();
    assert(r.sequence == seq && r.completed_structural_sequence >= seq && r.traversal_revision == seq &&
        r.result == SQ_TRANSPORT_HOTCUE_APPLIED && r.reserved == audition);
    assert(r.command.output_stream_epoch == c.output_stream_epoch && r.command.slot == c.slot &&
        r.command.source_id == c.source_id && r.command.generation == c.generation &&
        r.command.traversal_revision == c.traversal_revision && r.command.target_frame == c.target_frame &&
        r.command.reserved == c.reserved);
  };
  f.seek(123.25);
  const auto press = capture(23999.25, SQ_TRANSPORT_CUE_PRESS);
  auto bad = press; ++bad.output_stream_epoch;
  submit(bad, SQ_TRANSPORT_STALE_EPOCH);
  bad = press; bad.target_frame = 130000;
  submit(bad, SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE);
  f.check_clock();
  const auto p = submit(press);
  Cue release = press; release.reserved = SQ_TRANSPORT_CUE_RELEASE; release.traversal_revision = p;
  submit(release, SQ_TRANSPORT_BUSY); // release cannot overtake the consuming block
  assert(sq_ffi_test_hold_signed(9, 3) == 0);
  assert(receipt().sequence == 0 && receipt().completed_structural_sequence < p);
  sq_ffi_test_finish_block(); d.position = press.target_frame; d.playing = true; f.samples(9);
  applied(press, p, 1); f.check_clock();
  assert(f.state().transport.transport_flags & SQ_TRANSPORT_CUE_HELD);
  // This block was bit-compared and audible, but not ordinary Play.
  assert(!contribution().source_id && "transport CUE audition earned ordinary Played credit");
  bad = release; bad.target_frame += 1;
  submit(bad, SQ_TRANSPORT_BAD_STATE);
  const auto stop = submit(release);
  assert(receipt().sequence == p);
  d.position = press.target_frame; d.playing = false; f.render(7);
  applied(release, stop, 0); f.check_clock();
  assert(!(f.state().transport.transport_flags & SQ_TRANSPORT_CUE_HELD));
  submit(release, SQ_TRANSPORT_STALE_TRAVERSAL);

  f.play(slot);
  const auto ordinary = contribution();
  assert(ordinary.slot == slot && ordinary.source_id == f.ids[slot] &&
      ordinary.generation == f.generations[slot] && ordinary.traversal_revision == stop);
  assert(!contribution().source_id);
  const auto moving = capture(391.5, SQ_TRANSPORT_CUE_PRESS);
  const auto jump = submit(moving);
  d.position = moving.target_frame; f.render(13); applied(moving, jump, 0);
  auto moving_up = moving; moving_up.reserved = SQ_TRANSPORT_CUE_RELEASE; moving_up.traversal_revision = jump;
  submit(moving_up, SQ_TRANSPORT_BAD_STATE);
  f.render(3); f.check_clock(); f.pause();
  f.seek(long_extent - 2.25);
  wait_for([&] {
    const auto v = f.state();
    if (v.transport.accepted_structural_sequence != v.transport.completed_structural_sequence) f.render(1);
    return v.file.phase == SQ_TRANSPORT_FILE_READY;
  });
  const auto tail = capture(long_extent - 2.25, SQ_TRANSPORT_CUE_PRESS);
  const auto ending = submit(tail);
  d.playing = true; f.render(12);
  applied(tail, ending, 1); f.check_clock();
  for (unsigned op : {SQ_TRANSPORT_TOP_BEGIN, SQ_TRANSPORT_RIM_STEP}) {
    const sq_transport_command_v1 c{tail.source_id, tail.generation, 1, 1, 0,
        op == SQ_TRANSPORT_RIM_STEP ? 1.5 : 0., op, 0};
    uint64_t seq = UINT64_MAX;
    assert(sq_transport_control_v2(f.host, owner, slot, &c, &seq) == SQ_TRANSPORT_JOG_CUE_CONFLICT && !seq);
  }
  assert(!d.playing && d.position == long_extent && (f.state().transport.transport_flags & SQ_TRANSPORT_CUE_HELD));
  auto tail_up = tail; tail_up.reserved = SQ_TRANSPORT_CUE_RELEASE; tail_up.traversal_revision = ending;
  const auto tail_return = submit(tail_up);
  d.position = tail.target_frame; f.render(5);
  applied(tail_up, tail_return, 0); f.check_clock();

  // Retire while held and install a new incarnation of the same source ID.
  const auto retiring = capture(tail.target_frame, SQ_TRANSPORT_CUE_PRESS);
  const auto old = submit(retiring);
  d.playing = true; f.render(1); applied(retiring, old, 1);
  uint64_t detach = 0;
  assert(sq_transport_detach_v2(f.host, owner, slot, f.ids[slot], f.generations[slot], &detach) == SQ_TRANSPORT_OK);
  d.playing = false; f.render(2);
  wait_for([&] { return f.state().file.phase == SQ_TRANSPORT_FILE_DRAINED; });
  ++f.generations[slot]; ++f.variants[slot];
  wav(f.paths[slot], slot, f.extent(slot), f.variants[slot]);
  f.bind(slot);
  auto stale = retiring; stale.reserved = SQ_TRANSPORT_CUE_RELEASE; stale.traversal_revision = old;
  submit(stale, SQ_TRANSPORT_STALE_SOURCE);
  assert(!receipt().sequence);
  const auto fresh = capture(2.5, SQ_TRANSPORT_CUE_PRESS);
  const auto fresh_seq = submit(fresh);
  d.position = fresh.target_frame; d.playing = true; f.render(5); applied(fresh, fresh_seq, 1);
  assert(!contribution().source_id);
  auto fresh_up = fresh; fresh_up.reserved = SQ_TRANSPORT_CUE_RELEASE; fresh_up.traversal_revision = fresh_seq;
  const auto fresh_end = submit(fresh_up);
  d.position = fresh.target_frame; d.playing = false; f.render(5); applied(fresh_up, fresh_end, 0);
  f.check_clock();
  // Even as the sole audible deck, a held audition cannot authorize Continue.
  f.control(f.peer, SQ_TRANSPORT_PAUSE); f.deck[f.peer].playing = false; f.render(3);
  const auto last = capture(7.5, SQ_TRANSPORT_CUE_PRESS);
  const auto last_seq = submit(last);
  d.position = last.target_frame; d.playing = true; f.render(19); applied(last, last_seq, 1);
  sq_transport_close_outcome_v1 terminal{};
  assert(sq_transport_close_v1(&f.host, owner, f.epoch, &terminal) == SQ_TRANSPORT_OK && !f.host);
  assert(terminal.slots[slot].intent == SQ_TRANSPORT_TERMINAL_INTENT_PAUSED &&
      terminal.on_air == SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER);
  std::printf("slot %u exact signed stereo and peer PCM; pending, hold, return, EOF, playing jump, stale generation and fresh recovery\n", slot);
}

void failed_staged_cue_under_loop(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot, "failed-staged-cue");
  auto &d = f.deck[slot];
  f.play(slot);
  f.submit(f.capture(in)); d.lo = d.position; f.render(17);
  f.submit(f.capture(out)); d.hi = d.position; d.position = d.lo; f.render(3);
  const auto t = f.state().transport;
  const sq_transport_hotcue_command_v1 press{f.epoch, t.source_id, t.generation, t.traversal_revision,
      119999.25, slot, SQ_TRANSPORT_CUE_PRESS};
  sq_ffi_test_hold_file_source_read(2, t.source_id, t.generation);
  uint64_t sequence = UINT64_MAX;
  assert(sq_transport_cue_submit_v2(f.host, owner, &press, &sequence) == SQ_TRANSPORT_CUE_STAGING && !sequence);
  wait_for([] { return sq_ffi_test_entered_file_read() == 2; });
  assert(truncate(f.paths[slot].c_str(), 44) == 0);
  sq_ffi_test_hold_file_source_read(0, 0, 0);
  wait_for([&] { return f.state().file.phase == SQ_TRANSPORT_FILE_FAILED; });
  d.playing = false; f.render(7); f.check_clock();
  assert(f.state().file.decoder_status != 0);
}

void nonresident_cue(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot, "nonresident-cue");
  auto &d = f.deck[slot];
  using Cue = sq_transport_hotcue_command_v1;
  using Submit = decltype(&sq_transport_cue_submit_v1);
  auto submit = reinterpret_cast<Submit>(dlsym(RTLD_DEFAULT, "sq_transport_cue_submit_v2"));
  if (!submit) submit = sq_transport_cue_submit_v1; // identical test against resident predecessor
  const auto at = f.state().transport;
  const Cue press{f.epoch, at.source_id, at.generation, at.traversal_revision, 119999.25, slot, SQ_TRANSPORT_CUE_PRESS};
  assert(!f.state().file.window_first_frame && f.state().file.window_end_frame == 96000);
  uint64_t seq = UINT64_MAX;
  constexpr int staging = 16, staged = 17; // literal additive wire; predecessor has neither
  const auto send = [&](const Cue &c) { seq = UINT64_MAX; return submit(f.host, owner, &c, &seq); };
  sq_ffi_test_hold_file_source_read(2, at.source_id, at.generation);
  const auto result = send(press);
  if (result != staging || seq != 0) {
    std::fprintf(stderr, "FAIL slot %u: nonresident PRESS must start private worker staging with seq=0; got %d seq=%llu\n",
        slot, static_cast<int>(result), static_cast<unsigned long long>(seq));
    std::exit(1);
  }
  wait_for([] { return sq_ffi_test_entered_file_read() == 2; });
  f.render(13); f.check_clock();
  assert(f.state().transport.accepted_structural_sequence == at.accepted_structural_sequence);
  Cue cancel = press; cancel.reserved = 4; // CANCEL_STAGED
  assert(send(cancel) == SQ_TRANSPORT_OK && !seq);
  const auto refills = sq_ffi_test_finished_file_refills();
  sq_ffi_test_hold_file_source_read(0, 0, 0);
  wait_for([&] { return sq_ffi_test_finished_file_refills() > refills; });
  f.render(11); f.check_clock();
  assert(f.state().transport.accepted_structural_sequence == at.accepted_structural_sequence);
  Cue commit = press; commit.reserved = 3; // COMMIT_STAGED
  assert(send(commit) == SQ_TRANSPORT_BAD_STATE && !seq);
  assert(send(press) == staging && !seq);
  wait_for([&] { const auto s = send(press); assert((s == staging || s == staged) && !seq); return s == staged; });
  f.render(7); f.check_clock(); // the read exited, but no jump was admitted
  assert(f.state().file.window_first_frame == 0 && f.state().transport.accepted_structural_sequence == at.accepted_structural_sequence);
  assert(sq_ffi_test_hold_signed(3, 1) == 0); // callback already captured old FIFO
  assert(send(commit) == SQ_TRANSPORT_OK && seq == at.accepted_structural_sequence + 1);
  const auto start = seq;
  sq_ffi_test_finish_block(); f.samples(3);
  assert(sq_ffi_test_hold_signed(9, 3) == 0);
  const auto early = f.state();
  assert(early.transport.traversal_revision == start && early.transport.completed_structural_sequence < start);
  assert(early.file.window_first_frame == 0 && early.file.phase != SQ_TRANSPORT_FILE_READY);
  sq_transport_hotcue_receipt_v1 receipt{};
  assert(sq_transport_cue_read_v1(f.host, owner, slot, &receipt) == SQ_TRANSPORT_OK && !receipt.sequence);
  sq_ffi_test_finish_block(); d.position = press.target_frame; d.playing = true; f.samples(9);
  f.check_clock();
  assert(sq_transport_cue_read_v1(f.host, owner, slot, &receipt) == SQ_TRANSPORT_OK);
  assert(receipt.sequence == start && receipt.result == SQ_TRANSPORT_HOTCUE_APPLIED && receipt.reserved == 1 &&
      receipt.command.reserved == SQ_TRANSPORT_CUE_PRESS && receipt.command.traversal_revision == press.traversal_revision &&
      receipt.command.target_frame == press.target_frame);
  auto release = press; release.reserved = SQ_TRANSPORT_CUE_RELEASE; release.traversal_revision = start;
  assert(send(release) == SQ_TRANSPORT_OK && seq == start + 1);
  d.position = press.target_frame; d.playing = false; f.render(7); f.check_clock();
  assert(sq_transport_cue_read_v1(f.host, owner, slot, &receipt) == SQ_TRANSPORT_OK && receipt.sequence == seq &&
      receipt.result == SQ_TRANSPORT_HOTCUE_APPLIED && !receipt.reserved);
  assert(f.state().file.window_first_frame > 23999);
  f.play(slot);
  auto playing = press; playing.target_frame = 23999.25;
  playing.traversal_revision = f.state().transport.traversal_revision;
  auto playing_commit = playing; playing_commit.reserved = 3;
  sq_ffi_test_hold_file_source_read(2, at.source_id, at.generation);
  assert(send(playing) == staging && !seq);
  wait_for([] { return sq_ffi_test_entered_file_read() == 2; });
  f.render(23); f.check_clock(); // both old-cursor contributors stay exact
  sq_ffi_test_hold_file_source_read(0, 0, 0);
  wait_for([&] { const auto s = send(playing); assert((s == staging || s == staged) && !seq); return s == staged; });
  const auto playing_frontier = f.state().transport.accepted_structural_sequence;
  assert(send(playing_commit) == SQ_TRANSPORT_OK && seq == playing_frontier + 1);
  const auto jump = seq;
  d.position = playing.target_frame; f.render(17); f.check_clock();
  assert(sq_transport_cue_read_v1(f.host, owner, slot, &receipt) == SQ_TRANSPORT_OK && receipt.sequence == jump &&
      receipt.result == SQ_TRANSPORT_HOTCUE_APPLIED && !receipt.reserved);
  auto moving_up = playing; moving_up.reserved = SQ_TRANSPORT_CUE_RELEASE; moving_up.traversal_revision = jump;
  assert(send(moving_up) == SQ_TRANSPORT_BAD_STATE && !seq);
  f.render(8); f.check_clock(); f.pause();
  assert(f.state().file.window_end_frame < long_extent);

  auto tail = press; tail.target_frame = long_extent - 2.25; tail.traversal_revision = jump;
  auto tail_commit = tail; tail_commit.reserved = 3;
  assert(send(tail) == staging && !seq);
  wait_for([&] { const auto s = send(tail); assert((s == staging || s == staged) && !seq); return s == staged; });
  assert(send(tail_commit) == SQ_TRANSPORT_OK && seq > jump);
  const auto ending = seq;
  d.position = tail.target_frame; d.playing = true; f.render(13); f.check_clock();
  assert(!d.playing && d.position == long_extent && (f.state().transport.transport_flags & SQ_TRANSPORT_CUE_HELD));
  auto tail_up = tail; tail_up.reserved = SQ_TRANSPORT_CUE_RELEASE; tail_up.traversal_revision = ending;
  assert(send(tail_up) == SQ_TRANSPORT_OK && seq == ending + 1);
  d.position = tail.target_frame; f.render(7); f.check_clock();

  // A prior block can reach ordinary EOF after Commit enters the FIFO.
  // Refusal must leave the old window leased, with no partial PCM adoption.
  f.play(slot);
  playing.traversal_revision = f.state().transport.traversal_revision;
  playing_commit = playing; playing_commit.reserved = 3;
  const auto tail_window = f.state().file.window_first_frame;
  assert(send(playing) == staging && !seq);
  wait_for([&] { const auto s = send(playing); assert((s == staging || s == staged) && !seq); return s == staged; });
  assert(sq_ffi_test_hold_signed(5, 1) == 0);
  assert(send(playing_commit) == SQ_TRANSPORT_OK && seq);
  const auto refused = seq;
  sq_ffi_test_finish_block(); f.samples(5); // admitted old block consumes EOF
  f.render(9); f.check_clock(1);
  assert(f.state().file.window_first_frame == tail_window && f.state().transport.traversal_revision == playing.traversal_revision);
  assert(sq_transport_cue_read_v1(f.host, owner, slot, &receipt) == SQ_TRANSPORT_OK && receipt.sequence == refused &&
      receipt.result == SQ_TRANSPORT_HOTCUE_REFUSED && receipt.traversal_revision == playing.traversal_revision);
  f.seek(long_extent - 101.25); // leave the natural end traversal before another press

  // Return to the old anchor again, but drop the assignment while its read
  // is entered. Old window and worker custody survive until actual drain.
  playing.traversal_revision = f.state().transport.traversal_revision;
  playing_commit = playing; playing_commit.reserved = 3;
  sq_ffi_test_hold_file_source_read(2, at.source_id, at.generation);
  assert(send(playing) == staging && !seq);
  wait_for([] { return sq_ffi_test_entered_file_read() == 2; });
  uint64_t detach = 0;
  assert(sq_transport_detach_v2(f.host, owner, slot, f.ids[slot], f.generations[slot], &detach) == SQ_TRANSPORT_OK);
  f.render(2);
  assert(f.state().file.phase == SQ_TRANSPORT_FILE_DRAINING && !(f.state().file.flags & SQ_TRANSPORT_FILE_WORKER_JOINED));
  assert(send(playing_commit) == SQ_TRANSPORT_BAD_STATE && !seq);
  sq_ffi_test_hold_file_source_read(0, 0, 0);
  wait_for([&] { return f.state().file.phase == SQ_TRANSPORT_FILE_DRAINED; });
  ++f.generations[slot]; ++f.variants[slot];
  wav(f.paths[slot], slot, f.extent(slot), f.variants[slot]);
  f.bind(slot);
  assert(send(playing_commit) == SQ_TRANSPORT_STALE_SOURCE && !seq);
  assert(send(tail_up) == SQ_TRANSPORT_STALE_SOURCE && !seq);
  f.render(4); f.check_clock();

  // The new assignment can still release an audition after rolling off its
  // anchor, even with an unrelated ordinary refill holding the decoder.
  const auto ready = [&] {
    wait_for([&] {
      const auto v = f.state();
      if (v.transport.accepted_structural_sequence != v.transport.completed_structural_sequence) {
        f.render(1);
        return false;
      }
      return v.file.phase == SQ_TRANSPORT_FILE_READY;
    });
  };
  f.seek(press.target_frame); ready();
  const auto replaced = f.state().transport;
  const Cue low{f.epoch, replaced.source_id, replaced.generation, replaced.traversal_revision,
                23999.25, slot, SQ_TRANSPORT_CUE_PRESS};
  auto low_commit = low; low_commit.reserved = 3;
  assert(send(low) == staging && !seq);
  wait_for([&] { const auto s = send(low); assert((s == staging || s == staged) && !seq); return s == staged; });
  assert(send(low_commit) == SQ_TRANSPORT_OK && seq);
  const auto low_start = seq;
  d.position = low.target_frame; d.playing = true; f.render(32001);
  assert(d.position == 48000);
  wait_for([&] {
    const auto v = f.state();
    if (v.transport.accepted_structural_sequence != v.transport.completed_structural_sequence) f.render(1);
    return v.file.window_first_frame == 24000;
  });
  sq_ffi_test_hold_file_source_read(2, replaced.source_id, replaced.generation);
  f.render(32000); f.check_clock();
  wait_for([] { return sq_ffi_test_entered_file_read() == 2; });
  auto low_up = low; low_up.reserved = SQ_TRANSPORT_CUE_RELEASE; low_up.traversal_revision = low_start;
  assert(send(low_up) == SQ_TRANSPORT_OK && seq);
  const auto parked = seq;
  d.position = low.target_frame; d.playing = false; f.render(7); // peer-only PCM while the read is still held
  const auto unfilled = f.state();
  assert(unfilled.transport.source_frame == low.target_frame && !unfilled.transport.playing &&
      unfilled.transport.natural_end_count == 0 && unfilled.file.phase == SQ_TRANSPORT_FILE_BUFFERING &&
      unfilled.file.window_first_frame == 24000 && sq_ffi_test_entered_file_read() == 2);
  assert(sq_transport_cue_read_v1(f.host, owner, slot, &receipt) == SQ_TRANSPORT_OK && receipt.sequence == parked &&
      receipt.result == SQ_TRANSPORT_HOTCUE_APPLIED && receipt.command.traversal_revision == low_start);
  sq_ffi_test_hold_file_source_read(0, 0, 0);
  ready(); f.check_clock();
  std::printf("slot %u worker cancellation, private anchor staging, one FIFO command, exact stereo/peer, playing rewind, EOF return, atomic EOF-race refusal, old-generation refusal and evicted return during entered refill\n", slot);
}

void hotcue_eof_race(const std::string &dir, unsigned slot, bool staged) {
  Fixture f(dir, slot, staged ? "hotcue-staged-eof" : "hotcue-resident-eof");
  f.seek(long_extent - 2.0);
  wait_for([&] {
    if (f.state().file.phase == SQ_TRANSPORT_FILE_READY) return true;
    f.render(1);
    return false;
  });
  f.play(slot);
  const auto initial = f.poll();
  const auto &before = initial.slots[slot];
  const auto &t = before.transport;
  assert(t.playing && t.source_frame == long_extent - 1.25 && !t.natural_end_count &&
      before.file.window_first_frame > 24000 && before.file.window_end_frame == long_extent);
  const sq_transport_hotcue_command_v1 cue{t.output_stream_epoch, t.source_id, t.generation,
      t.traversal_revision, staged ? 23999.75 : long_extent - 2.0, slot, 0};
  const auto window = [&](uint64_t ticket, uint32_t action, sq_transport_result want) {
    uint64_t seq = UINT64_MAX;
    const auto result = sq_transport_hotcue_window_v1(f.host, owner, &cue, ticket, action, &seq);
    assert(result == want);
    assert((seq != 0) == (action == SQ_TRANSPORT_HOTCUE_COMMIT && result == SQ_TRANSPORT_OK));
    return seq;
  };
  const auto prepare = [&](uint64_t ticket) {
    wait_for([&] {
      uint64_t seq = UINT64_MAX;
      const auto r = sq_transport_hotcue_window_v1(f.host, owner, &cue, ticket, SQ_TRANSPORT_HOTCUE_PREPARE, &seq);
      assert(!seq && (r == SQ_TRANSPORT_BUSY || r == SQ_TRANSPORT_HOTCUE_PREPARED));
      return r == SQ_TRANSPORT_HOTCUE_PREPARED;
    });
  };
  const auto receipt = [&] {
    sq_transport_hotcue_receipt_v1 r{};
    assert(sq_transport_hotcue_read_v1(f.host, owner, slot, &r) == SQ_TRANSPORT_OK);
    return r;
  };
  const auto resident = [&](const sq_transport_hotcue_command_v1 &cmd) {
    uint64_t seq = 0;
    assert(sq_transport_hotcue_submit_v1(f.host, owner, &cmd, &seq) == SQ_TRANSPORT_OK && seq);
    return seq;
  };
  if (staged) {
    uint64_t seq = UINT64_MAX;
    assert(sq_transport_hotcue_submit_v1(f.host, owner, &cue, &seq) == SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE && !seq);
    prepare(1);
    assert(f.state().file.window_first_frame == before.file.window_first_frame);
    assert(f.state().transport.accepted_structural_sequence == t.accepted_structural_sequence);
  }
  assert(sq_ffi_test_hold_signed(4, 1) == 0); // callback already owns the old FIFO head
  const auto seq = staged ? window(1, SQ_TRANSPORT_HOTCUE_COMMIT, SQ_TRANSPORT_OK) : resident(cue);
  assert(!receipt().sequence);
  sq_ffi_test_finish_block();
  f.samples(4);
  // No control poll between the natural end and the consuming callback.
  assert(!f.deck[slot].playing && f.deck[slot].position == long_extent);
  assert(sq_ffi_test_hold_signed(11, 3) == 0); // snapshot published, ACK still withheld
  const auto pending = receipt();
  sq_ffi_test_finish_block();
  assert(!pending.sequence && pending.completed_structural_sequence < seq);
  f.samples(11);
  const auto after = f.poll();
  const auto &ended = after.slots[slot].transport;
  const auto refused = receipt();
  std::fprintf(stderr, "slot %u %s EOF race: sequence %" PRIu64 " result %u, traversal %" PRIu64 " -> %" PRIu64
      ", frame %.2f playing %u, natural ends %" PRIu64 " on traversal %" PRIu64 "\n", slot, staged ? "staged" : "resident",
      seq, refused.result, t.traversal_revision, ended.traversal_revision, ended.source_frame, ended.playing,
      ended.natural_end_count, ended.natural_end_traversal_revision);
  assert(refused.sequence == seq && refused.completed_structural_sequence == seq &&
      refused.result == SQ_TRANSPORT_HOTCUE_REFUSED && refused.traversal_revision == t.traversal_revision &&
      refused.command.slot == slot && refused.command.output_stream_epoch == cue.output_stream_epoch &&
      refused.command.source_id == cue.source_id && refused.command.generation == cue.generation &&
      refused.command.traversal_revision == cue.traversal_revision && refused.command.target_frame == cue.target_frame);
  assert(!ended.playing && !(ended.transport_flags & SQ_TRANSPORT_CUE_HELD) && ended.source_frame == long_extent &&
      ended.natural_end_count == 1 && ended.natural_end_source_id == t.source_id &&
      ended.natural_end_generation == t.generation && ended.natural_end_output_stream_epoch == t.output_stream_epoch &&
      ended.natural_end_traversal_revision == t.traversal_revision);
  for (unsigned i : {slot, f.peer}) {
    const auto &a = initial.slots[i], &b = after.slots[i];
    assert(a.transport.source_id == b.transport.source_id && a.transport.generation == b.transport.generation &&
        a.transport.traversal_revision == b.transport.traversal_revision && a.transport.rate == b.transport.rate &&
        a.file.assignment_sequence == b.file.assignment_sequence && a.file.window_first_frame == b.file.window_first_frame &&
        a.file.window_end_frame == b.file.window_end_frame);
  }
  f.check_clock(1);
  // Same exact cursor key, but an intentionally new pad intent at paused EOF.
  if (staged) {
    window(1, SQ_TRANSPORT_HOTCUE_PREPARE, SQ_TRANSPORT_BAD_STATE);
    prepare(2);
  }
  const auto paused = staged ? window(2, SQ_TRANSPORT_HOTCUE_COMMIT, SQ_TRANSPORT_OK) : resident(cue);
  f.deck[slot].position = cue.target_frame;
  f.render(11);
  assert(receipt().sequence == paused && receipt().result == SQ_TRANSPORT_HOTCUE_APPLIED &&
      f.state().transport.traversal_revision == paused);
  f.check_clock(1);
  f.play(slot);
  if (!staged) {
    // A shorter old-head block leaves a playing sample before EOF.
    auto jump = cue;
    jump.traversal_revision = paused;
    jump.target_frame = long_extent - 100.25;
    assert(sq_ffi_test_hold_signed(1, 1) == 0);
    const auto playing = resident(jump);
    sq_ffi_test_finish_block(); f.samples(1);
    assert(f.deck[slot].playing && f.deck[slot].position == long_extent - .5);
    f.deck[slot].position = jump.target_frame;
    f.render(11);
    assert(receipt().sequence == playing && receipt().result == SQ_TRANSPORT_HOTCUE_APPLIED &&
        f.state().transport.traversal_revision == playing);
  }
  f.render(16); // stereo interpolates across the staged page seam while the peer advances
  f.check_clock(1);
  std::printf("slot %u %s: EOF refusal, intact windows, fresh paused jump and %s with exact stereo peer\n",
      slot, staged ? "staged" : "resident", staged ? "seam PCM" : "pre-EOF playing jump");
}

void traversal_play_pause(const std::string &dir) {
  constexpr auto slot = SQ_TRANSPORT_SLOT_B;
  Fixture f(dir, slot, "traversal-play-pause");
  auto &d = f.deck[slot];
  const auto initial = f.poll();
  const auto peer = initial.slots[f.peer].transport;
  const auto state = [&](uint64_t accepted, uint64_t completed) {
    const auto s = f.poll();
    const auto &a = s.slots[f.peer].transport;
    const auto &b = s.slots[slot].transport;
    assert(a.source_id == peer.source_id && a.generation == peer.generation &&
           a.traversal_revision == peer.traversal_revision && a.output_stream_epoch == peer.output_stream_epoch);
    assert(b.accepted_structural_sequence == accepted && b.completed_structural_sequence == completed);
    return b;
  };
  const auto capture = [&](const sq_transport_snapshot_v1 &s, uint32_t op) {
    return sq_transport_play_pause_command_v1{s.output_stream_epoch, s.source_id,
        s.generation, s.traversal_revision, op, slot};
  };
  const auto submit = [&](const sq_transport_play_pause_command_v1 &cmd, sq_transport_result want) {
    uint64_t sequence = UINT64_MAX;
    const auto got = sq_transport_play_pause_submit_v1(f.host, owner, &cmd, &sequence);
    if (got != want) {
      std::fprintf(stderr, "Deck B traversal %llu op %u: expected %u, got %u\n",
          static_cast<unsigned long long>(cmd.traversal_revision), cmd.operation, want, got);
      std::abort();
    }
    assert(want == SQ_TRANSPORT_OK ? sequence != 0 : sequence == 0);
    return sequence;
  };

  auto frontier = peer.completed_structural_sequence;
  double target = 23.25;
  for (auto op : {SQ_TRANSPORT_PLAY, SQ_TRANSPORT_PAUSE}) {
    const auto old = capture(state(frontier, frontier), op);
    const sq_transport_hotcue_command_v1 cue{old.output_stream_epoch, old.source_id, old.generation,
        old.traversal_revision, target, slot, 0};
    uint64_t jump = 0;
    assert(sq_transport_hotcue_submit_v1(f.host, owner, &cue, &jump) == SQ_TRANSPORT_OK && jump == frontier + 1);
    submit(old, SQ_TRANSPORT_BUSY); // pending, not yet captured by the callback
    assert(state(jump, frontier).traversal_revision == old.traversal_revision);

    assert(sq_ffi_test_hold_signed(7, 3) == 0); // new traversal visible before ACK
    const auto early = state(jump, frontier);
    assert(early.traversal_revision == jump && early.playing == d.playing);
    submit(old, SQ_TRANSPORT_BUSY);
    submit(capture(early, op), SQ_TRANSPORT_BUSY);
    state(jump, frontier);
    sq_ffi_test_finish_block(); d.position = target; f.samples(7);
    sq_transport_hotcue_receipt_v1 cue_receipt{};
    assert(sq_transport_hotcue_read_v1(f.host, owner, slot, &cue_receipt) == SQ_TRANSPORT_OK);
    assert(cue_receipt.result == SQ_TRANSPORT_HOTCUE_APPLIED && cue_receipt.sequence == jump &&
           cue_receipt.traversal_revision == jump && cue_receipt.completed_structural_sequence == jump);

    submit(old, SQ_TRANSPORT_STALE_TRAVERSAL);
    f.render(9); f.check_clock(); // stale Play stays silent; stale Pause leaves B audible
    const auto current = state(jump, jump);
    assert(current.traversal_revision == jump && current.playing == d.playing);
    const auto fresh = capture(current, op);
    auto wrong = fresh;
    ++wrong.output_stream_epoch; submit(wrong, SQ_TRANSPORT_STALE_EPOCH);
    wrong = fresh; ++wrong.generation; submit(wrong, SQ_TRANSPORT_STALE_SOURCE);
    wrong = fresh; ++wrong.source_id; submit(wrong, SQ_TRANSPORT_STALE_SOURCE);
    wrong = fresh; wrong.traversal_revision = 0; submit(wrong, SQ_TRANSPORT_INVALID);
    wrong = fresh; wrong.operation = SQ_TRANSPORT_SEEK_PAUSED; submit(wrong, SQ_TRANSPORT_INVALID);

    // Publish into the FIFO after the callback has captured its old head.
    assert(sq_ffi_test_hold_signed(5, 1) == 0);
    frontier = submit(fresh, SQ_TRANSPORT_OK);
    assert(frontier == jump + 1);
    sq_ffi_test_finish_block(); f.samples(5);
    assert(state(frontier, jump).playing == d.playing);
    auto ahead = cue; ahead.traversal_revision = jump;
    uint64_t not_queued = UINT64_MAX;
    assert(sq_transport_hotcue_submit_v1(f.host, owner, &ahead, &not_queued) == SQ_TRANSPORT_BUSY && !not_queued);
    d.playing = op == SQ_TRANSPORT_PLAY;
    f.render(11); f.check_clock();
    const auto applied = state(frontier, frontier);
    assert(applied.traversal_revision == jump && applied.playing == d.playing);
    target = 419.5;
  }

  // Callback-only EOF can happen before an admitted Play is consumed. It is
  // not a new traversal, and the existing consumer must not restart B there.
  f.seek(long_extent - 1.5);
  wait_for([&] {
    const auto b = f.state();
    if (b.transport.accepted_structural_sequence != b.transport.completed_structural_sequence) f.render(1);
    return b.file.phase == SQ_TRANSPORT_FILE_READY;
  });
  f.play(slot);
  const auto tail = f.state().transport;
  assert(tail.playing && tail.source_frame == long_extent - .75 && !tail.natural_end_count);
  const auto replay = capture(tail, SQ_TRANSPORT_PLAY);
  assert(sq_ffi_test_hold_signed(1, 1) == 0); // head captured before this Play can be queued
  const auto next = submit(replay, SQ_TRANSPORT_OK);
  assert(next == tail.completed_structural_sequence + 1);
  sq_ffi_test_finish_block(); f.samples(1);
  const auto ended = state(next, tail.completed_structural_sequence);
  assert(!ended.playing && ended.natural_end_count == 1 && ended.traversal_revision == replay.traversal_revision &&
         ended.natural_end_traversal_revision == replay.traversal_revision);
  f.render(7); f.check_clock(1);
  assert(!state(next, next).playing);
  submit(replay, SQ_TRANSPORT_BAD_STATE);
  state(next, next);
}

void abandoned_loop_read(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot, "stale-measured-loop", false, 48000);
  const auto old = f.capture(SQ_TRANSPORT_LOOP_RANGE);
  const auto frontier = f.state().transport.accepted_structural_sequence;
  const auto finished = sq_ffi_test_finished_file_refills();
  sq_ffi_test_hold_file_source_read(2, f.ids[slot], f.generations[slot]);
  const auto submit = [&](const Command &key, uint64_t &seq) {
    return sq_transport_loop_range_submit_v1(f.host, owner, &key, 0, 96000, &seq);
  };
  uint64_t seq = UINT64_MAX;
  assert(submit(old, seq) == SQ_TRANSPORT_BUSY && !seq);
  wait_for([] { return sq_ffi_test_entered_file_read() == 2; });
  assert(submit(old, seq) == SQ_TRANSPORT_BUSY && !seq);
  f.render(5); f.check_clock();
  assert(f.state().transport.accepted_structural_sequence == frontier);
  f.seek(123); // takes ownership before the old read returns
  sq_ffi_test_hold_file_source_read(0, 0, 0);
  wait_for([&] { return sq_ffi_test_finished_file_refills() > finished; });
  assert(submit(old, seq) == SQ_TRANSPORT_STALE_TRAVERSAL && !seq);
  const auto fresh = f.capture(SQ_TRANSPORT_LOOP_RANGE);
  assert(f.state().transport.accepted_structural_sequence == fresh.traversal_revision && !f.receipt().sequence);
  // Fresh traversal must stage again. Retire this assignment during that read.
  sq_ffi_test_hold_file_source_read(2, f.ids[slot], f.generations[slot]);
  assert(submit(fresh, seq) == SQ_TRANSPORT_BUSY && !seq);
  wait_for([] { return sq_ffi_test_entered_file_read() == 2; });
  uint64_t detach = 0;
  assert(sq_transport_detach_v2(f.host, owner, slot, f.ids[slot], f.generations[slot], &detach) == SQ_TRANSPORT_OK);
  f.render(3); sq_ffi_test_hold_file_source_read(0, 0, 0);
  wait_for([&] { return f.state().file.phase == SQ_TRANSPORT_FILE_DRAINED; });
  ++f.generations[slot]; ++f.variants[slot];
  wav(f.paths[slot], slot, f.extent(slot), f.variants[slot], 48000); f.bind(slot);
  assert(submit(fresh, seq) == SQ_TRANSPORT_STALE_SOURCE && !seq && !f.receipt().sequence);
  f.play(slot);
  const auto replacement = f.capture(SQ_TRANSPORT_LOOP_RANGE);
  wait_for([&] { const auto r = submit(replacement, seq); assert(r == SQ_TRANSPORT_OK || (r == SQ_TRANSPORT_BUSY && !seq)); return seq != 0; });
  f.deck[slot].position = f.deck[slot].lo = 0; f.deck[slot].hi = 96000;
  f.render(13); f.check_clock();
  assert(f.receipt().sequence == seq && f.receipt().generation == f.generations[slot]);
}

void common_tempo_loop(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot, "measured-loop", false, 48000);
  f.seek(60000);
  // Allow the ordinary cursor refill to settle before holding the range read.
  wait_for([&] {
    const auto s = f.state();
    if (s.transport.accepted_structural_sequence != s.transport.completed_structural_sequence) f.render(1);
    return s.file.window_first_frame == 24000;
  });
  f.play(slot);
  auto &d = f.deck[slot];
  for (double beat : {24000., 28800.}) { // 120 and 100 BPM; four measured intervals
    const double start = beat == 24000 ? 48000 : 0, end = start + 4 * beat;
    const auto c = f.capture(SQ_TRANSPORT_LOOP_RANGE);
    auto submit = [&](uint64_t &seq) { return sq_transport_loop_range_submit_v1(f.host, owner, &c, start, end, &seq); };
    uint64_t seq = UINT64_MAX;
    wait_for([&] {
      const auto result = submit(seq);
      if (result == SQ_TRANSPORT_OK) return true;
      assert(result == SQ_TRANSPORT_BUSY && !seq); // private staging never commands playback
      const auto state = f.state();
      assert(state.transport.traversal_revision == c.traversal_revision);
      if (state.transport.accepted_structural_sequence != state.transport.completed_structural_sequence) f.render(1);
      return false;
    });
    const auto g = f.state().file;
    assert(sq_ffi_test_hold_signed(3, 3) == 0);
    const auto held = f.state();
    assert(held.transport.traversal_revision == seq && held.transport.completed_structural_sequence < seq);
    assert(held.file.phase != SQ_TRANSPORT_FILE_READY && held.file.window_first_frame == g.window_first_frame &&
           held.file.window_end_frame == g.window_end_frame);
    sq_ffi_test_finish_block(); d.lo = d.position = start; d.hi = end; f.samples(3);
    assert(f.receipt().sequence == seq && f.receipt().loop_out_frame == end);
    f.render(static_cast<unsigned>((end-start)/d.speed) - 4);
    assert(d.position == end - .75);
    f.render(1); // stereo interpolation reads the guard at end, then wraps
    assert(d.position == start);
    f.render(3); f.check_clock();
    const auto exit = f.capture(exit_loop);
    const auto done = f.submit(exit); d.clear(); f.render(1); f.result(exit, done, -1, -1);
  }
}

void beat_loop(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot, "beat-loop");
  const auto peer_key = f.poll().slots[f.peer].transport.traversal_revision;
  auto &d = f.deck[slot];
  const auto key = f.capture(SQ_TRANSPORT_LOOP_RANGE);
  constexpr double start = 23998.25, end = 26101.75;
  auto submit = [&](const Command &c, double lo, double hi, sq_transport_result expected) {
    uint64_t sequence = UINT64_MAX;
    const auto got = sq_transport_loop_range_submit_v1(f.host, owner, &c, lo, hi, &sequence);
    assert(got == expected && (expected == SQ_TRANSPORT_OK ? sequence > c.traversal_revision : sequence == 0));
    return sequence;
  };
  f.submit(key, SQ_TRANSPORT_INVALID); // old API cannot silently accept a range
  auto stale = key;
  ++stale.traversal_revision;
  submit(stale, start, end, SQ_TRANSPORT_STALE_TRAVERSAL);
  ++stale.generation;
  submit(stale, start, end, SQ_TRANSPORT_STALE_SOURCE);
  submit(key, start, std::numeric_limits<double>::infinity(), SQ_TRANSPORT_INVALID);
  submit(key, end, end, SQ_TRANSPORT_INVALID);
  submit(key, start, long_extent + 1, SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE);
  submit(key, start, long_extent, SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE);
  assert(f.receipt().sequence == 0);
  f.check_clock();

  const auto mark = f.capture(in);
  const auto marked = f.submit(mark);
  d.lo = d.position;
  f.render(1);
  f.result(mark, marked, d.lo, -1);
  submit(key, start, end, SQ_TRANSPORT_BAD_STATE); // cannot overwrite manual In
  f.result(mark, marked, d.lo, -1);
  const auto clear = f.capture(exit_loop);
  const auto cleared = f.submit(clear);
  d.clear(); f.render(1); f.result(clear, cleared, -1, -1);
  f.play(slot);
  const auto seq = submit(key, start, end, SQ_TRANSPORT_OK);
  const auto accepted = f.state().transport;
  assert(accepted.accepted_structural_sequence == seq && accepted.completed_structural_sequence < seq);
  assert(accepted.source_frame == d.position);
  // Callback's new snapshot is not the completion fence.
  assert(sq_ffi_test_hold_signed(11, 3) == 0);
  assert(f.state().transport.traversal_revision == seq);
  f.result(clear, cleared, -1, -1);
  sq_ffi_test_finish_block();
  d.lo = d.position = start; d.hi = end;
  f.samples(11);
  const auto active = f.receipt();
  assert(active.sequence == seq && active.operation == SQ_TRANSPORT_LOOP_RANGE &&
      active.result == SQ_TRANSPORT_LOOP_APPLIED && active.traversal_revision == seq &&
      active.command_traversal_revision == key.traversal_revision && active.source_id == key.source_id &&
      active.generation == key.generation && active.output_stream_epoch == key.output_stream_epoch &&
      active.loop_in_frame == start && active.loop_out_frame == end);
  auto current = f.capture(SQ_TRANSPORT_LOOP_RANGE);
  submit(current, start, end, SQ_TRANSPORT_BAD_STATE);
  f.render(2801); // total 2812 * .75: wrap once with 5.5 source frames overshoot
  f.check_clock();
  assert(d.position == start + 5.5);
  const auto release = f.capture(exit_loop);
  const auto release_seq = f.submit(release);
  d.clear(); f.render(19); f.check_clock(); f.result(release, release_seq, -1, -1);
  f.pause();
  current = f.capture(SQ_TRANSPORT_LOOP_RANGE);
  const auto parked_seq = submit(current, start, end, SQ_TRANSPORT_OK);
  d.lo = d.position = start; d.hi = end;
  f.render(11); f.check_clock();
  assert(f.receipt().sequence == parked_seq && f.receipt().loop_out_frame == end);
  assert(f.poll().slots[f.peer].transport.traversal_revision == peer_key);
  std::printf("slot %u range %.2f..%.2f: exact stereo and advancing peer, post-block receipt, wrap, Exit and paused arm\n",
      slot, start, end);
}
}

int main(int argc, char **argv) {
  assert((argc == 3 || argc == 4) &&
      (std::strcmp(argv[2], "A") == 0 || std::strcmp(argv[2], "B") == 0));
  const unsigned slot = argv[2][0] == 'A' ? 0u : 1u;
  if (argc == 4) {
    if (std::strcmp(argv[3], "hotcue") == 0) {
      hotcue(argv[1], slot);
      hotcue_eof_race(argv[1], slot, true);
      hotcue_eof_race(argv[1], slot, false);
    }
    else if (!std::strcmp(argv[3], "transport-cue")) transport_cue(argv[1], slot);
    else if (!std::strcmp(argv[3], "nonresident-cue")) { nonresident_cue(argv[1], slot); failed_staged_cue_under_loop(argv[1], slot); }
    else if (std::strcmp(argv[3], "beatloop") == 0) { beat_loop(argv[1], slot); common_tempo_loop(argv[1], slot); abandoned_loop_read(argv[1], slot); }
    else if (slot == SQ_TRANSPORT_SLOT_B && std::strcmp(argv[3], "play_pause") == 0) traversal_play_pause(argv[1]);
    else return 2;
    return 0;
  }
  manual(argv[1], slot);
  advancing_guard_refusal(argv[1], slot);
}
