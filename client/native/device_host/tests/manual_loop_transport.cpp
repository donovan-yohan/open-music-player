#include "soundq_transport_device.h"

#include <algorithm>
#include <array>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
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
void wav(const std::string &path, unsigned slot, uint32_t frames, unsigned variant = 0) {
  auto *file = fopen(path.c_str(), "wb"); assert(file);
  assert(fwrite("RIFF", 1, 4, file) == 4); le(file, 36 + 4 * frames, 4);
  assert(fwrite("WAVEfmt ", 1, 8, file) == 8); le(file, 16, 4);
  le(file, 1, 2); le(file, 2, 2); le(file, 24000, 4); le(file, 96000, 4);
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
  double lo = -1, hi = -1;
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
    position += speed / 2; // both WAV clocks are 24k, output is 48k
    if (hi >= 0 && position >= hi) position = lo + std::fmod(position - hi, hi - lo);
    else if (position >= extent) { position = extent; playing = false; }
  }
  void clear() { lo = hi = -1; }
};

struct Fixture {
  const unsigned active, peer;
  const std::array<std::string, 2> paths;
  std::array<Model, 2> deck{};
  std::array<uint64_t, 2> ids{322, 593}, generations{9, 13};
  std::array<unsigned, 2> variants{};
  sq_transport_device *host = nullptr;
  uint64_t epoch = 0, rendered = 0;

  Fixture(const std::string &dir, unsigned slot, const char *test = "manual-loop") : active(slot), peer(1 - slot),
      paths{dir + "/" + test + "-" + std::to_string(slot) + "-A.wav",
            dir + "/" + test + "-" + std::to_string(slot) + "-B.wav"} {
    assert(sq_ffi_test_reset() == 0);
    for (unsigned i : {0, 1}) wav(paths[i], i, extent(i));
    assert(sq_transport_create(owner, 48000, block, &host) == SQ_TRANSPORT_OK);
    assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
    assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
    epoch = poll().slots[active].transport.output_stream_epoch;
    assert(epoch != 0);
    bind(peer); bind(active);
    play(peer);
  }
  ~Fixture() {
    assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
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
    const double base = slot == active ? 1.5 : .5;
    assert(sq_transport_stage_fd_v2(host, owner, slot, ids[slot], generations[slot], fd, base) == SQ_TRANSPORT_OK);
    wait_for([&] { return poll().slots[slot].file.phase == SQ_TRANSPORT_FILE_PRIMED; });
    const auto staged = poll().slots[slot];
    assert(!staged.transport.source_id && !staged.file.assignment_sequence);
    assert(staged.file.source_frames == extent(slot) && staged.file.source_rate_hz == 24000);
    uint64_t s = 0;
    assert(sq_transport_commit_v2(host, owner, slot, ids[slot], generations[slot], &s) == SQ_TRANSPORT_OK);
    deck[slot] = {}; deck[slot].speed = base;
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

void hotcue_staged_eof_race(const std::string &dir, unsigned slot) {
  Fixture f(dir, slot, "hotcue-staged-eof");
  f.seek(long_extent - 2.0);
  wait_for([&] {
    if (f.state().file.phase == SQ_TRANSPORT_FILE_READY) return true;
    f.render(1);
    return false;
  });
  f.play(slot);
  const auto before = f.state();
  const auto t = before.transport;
  assert(t.playing && t.source_frame == long_extent - 1.25 && before.file.window_first_frame > 24000);
  const sq_transport_hotcue_command_v1 cue{t.output_stream_epoch, t.source_id, t.generation,
      t.traversal_revision, 23999.75, slot, 0};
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
  uint64_t seq = UINT64_MAX;
  assert(sq_transport_hotcue_submit_v1(f.host, owner, &cue, &seq) == SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE && !seq);
  prepare(1);
  assert(f.state().file.window_first_frame == before.file.window_first_frame);
  assert(f.state().transport.accepted_structural_sequence == t.accepted_structural_sequence);
  assert(sq_ffi_test_hold_signed(4, 1) == 0); // callback already owns the old FIFO head
  seq = window(1, SQ_TRANSPORT_HOTCUE_COMMIT, SQ_TRANSPORT_OK);
  assert(!receipt().sequence);
  sq_ffi_test_finish_block();
  f.samples(4);
  f.check_clock(1);
  assert(!receipt().sequence);
  f.render(11);
  const auto refused = receipt();
  assert(refused.sequence == seq && refused.result == SQ_TRANSPORT_HOTCUE_REFUSED &&
      refused.traversal_revision == t.traversal_revision);
  assert(f.state().file.window_first_frame == before.file.window_first_frame);
  f.check_clock(1);
  // Same exact cursor key, but an intentionally new pad intent at paused EOF.
  window(1, SQ_TRANSPORT_HOTCUE_PREPARE, SQ_TRANSPORT_BAD_STATE);
  prepare(2);
  seq = window(2, SQ_TRANSPORT_HOTCUE_COMMIT, SQ_TRANSPORT_OK);
  f.deck[slot].position = cue.target_frame;
  f.render(11);
  assert(receipt().sequence == seq && receipt().result == SQ_TRANSPORT_HOTCUE_APPLIED);
  f.check_clock(1);
  f.play(slot);
  f.render(16); // stereo interpolates across the staged page seam while the peer advances
  f.check_clock(1);
  std::printf("slot %u EOF won old FIFO: no half-adoption; fresh paused jump and seam PCM verified\n", slot);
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
}

int main(int argc, char **argv) {
  assert((argc == 3 || argc == 4) &&
      (std::strcmp(argv[2], "A") == 0 || std::strcmp(argv[2], "B") == 0));
  const unsigned slot = argv[2][0] == 'A' ? 0u : 1u;
  if (argc == 4) {
    if (std::strcmp(argv[3], "hotcue") == 0) {
      hotcue(argv[1], slot);
      hotcue_staged_eof_race(argv[1], slot);
    }
    else if (slot == SQ_TRANSPORT_SLOT_B && std::strcmp(argv[3], "play_pause") == 0) traversal_play_pause(argv[1]);
    else return 2;
    return 0;
  }
  manual(argv[1], slot);
  advancing_guard_refusal(argv[1], slot);
}
