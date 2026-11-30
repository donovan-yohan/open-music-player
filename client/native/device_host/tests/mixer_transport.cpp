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
#include <vector>

extern "C" {
int32_t sq_ffi_test_callback(uint32_t);
float sq_ffi_test_sample(uint32_t);
uint32_t sq_ffi_test_calls(uint32_t);
int32_t sq_ffi_test_hold_signed(uint32_t, unsigned);
int32_t sq_ffi_test_wait_signed_close_gate();
void sq_ffi_test_finish_block();
int32_t sq_ffi_test_fail(int32_t, int32_t);
int32_t sq_ffi_test_set_result(uint32_t, int32_t, int32_t);
}

namespace {
constexpr uint32_t a = SQ_TRANSPORT_SLOT_A, b = SQ_TRANSPORT_SLOT_B;
constexpr uint32_t filter = SQ_TRANSPORT_MIXER_FILTER, fader = SQ_TRANSPORT_MIXER_FADER;
constexpr uint32_t cross = SQ_TRANSPORT_MIXER_CROSSFADER, bypass = SQ_TRANSPORT_MIXER_CROSSFADER_BYPASS;
// Pin the wire independently so these exact fixture bytes can run on the
// predecessor, which does not name the positive discriminants in its header.
constexpr uint32_t a_only = 2, b_only = 3;
constexpr uint32_t unavailable = SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER;
constexpr uint32_t rate = 48000, block = 240, ramp = 480, extent = 16000;
constexpr uint32_t long_extent = 6 * SQ_TRANSPORT_FILE_PAGE_FRAMES;
constexpr uint64_t owner = 351;
constexpr std::array<uint64_t, 2> ids{702, 403};
constexpr double center = 0.7071067811865475244;
using Snapshot = sq_transport_snapshot_v2;
using Command = sq_transport_mixer_command_v1;
using Receipt = sq_transport_mixer_receipt_v1;
using Key = sq_transport_mixer_assignment_v1;

int sample16(uint32_t slot, uint32_t frame, unsigned ch) {
  constexpr int wave[] = {0, 1, 0, -1};
  if (slot == a) return ch == 0 ? 8000 * wave[frame % 4] : 4096;
  return ch == 0 ? -6144 : 6000 * wave[(frame + 1) % 4];
}
void little(FILE *file, uint32_t bits, unsigned bytes) {
  for (unsigned n = 0; n < bytes; ++n) assert(fputc((bits >> (8 * n)) & 255, file) != EOF);
}
void wav(const std::string &path, uint32_t slot, uint32_t hz, bool silent = false, uint32_t length = extent) {
  auto *file = fopen(path.c_str(), "wb"); assert(file);
  assert(fwrite("RIFF", 1, 4, file) == 4); little(file, 36 + 4 * length, 4);
  assert(fwrite("WAVEfmt ", 1, 8, file) == 8); little(file, 16, 4);
  little(file, 1, 2); little(file, 2, 2); little(file, hz, 4); little(file, hz * 4, 4);
  little(file, 4, 2); little(file, 16, 2);
  assert(fwrite("data", 1, 4, file) == 4); little(file, 4 * length, 4);
  for (uint32_t frame = 0; frame < length; ++frame)
    for (unsigned ch = 0; ch < 2; ++ch) little(file, silent ? 0 : static_cast<uint16_t>(sample16(slot, frame, ch)), 2);
  assert(fclose(file) == 0);
}
float tap(uint32_t slot, double frame, unsigned ch, uint32_t length) {
  const auto i = static_cast<uint32_t>(frame);
  assert(i + 1 < length);
  const auto x = sample16(slot, i, ch) / 32768.;
  const auto y = sample16(slot, i + 1, ch) / 32768.;
  return static_cast<float>(x + (y - x) * (frame - i));
}

struct Fixture {
  const std::array<std::string, 2> paths;
  const std::array<uint32_t, 2> rates;
  const std::array<double, 2> speeds;
  std::array<uint64_t, 2> generations{5, 8};
  std::array<double, 2> cursors{};
  std::array<bool, 2> playing{};
  bool silent_b = false;
  uint32_t length = extent;
  sq_transport_device *host = nullptr;
  uint64_t epoch = 0, rendered = 0, last = 0;

  Fixture(const std::array<std::string, 2> &files, uint32_t b_rate = rate,
      std::array<double, 2> base = {1, 1})
      : paths(files), rates{rate, b_rate}, speeds(base) {
    assert(sq_transport_create(owner, rate, block, &host) == SQ_TRANSPORT_OK);
    epoch = poll().slots[a].transport.output_stream_epoch;
    assert(epoch != 0);
    assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  }
  void start() { assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK); }
  ~Fixture() { if (host) assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host); }
  Snapshot poll() {
    Snapshot s{};
    assert(sq_transport_poll_v2(host, owner, &s) == SQ_TRANSPORT_OK);
    assert(s.slots[a].transport.rendered_frames == s.slots[b].transport.rendered_frames);
    return s;
  }
  Receipt read(uint64_t owner_arg = owner, sq_transport_result want = SQ_TRANSPORT_OK) {
    Receipt r{99, 99, 99, 99, 99};
    assert(sq_transport_mixer_read_v1(host, owner_arg, &r) == want);
    assert(r.reserved == 0);
    if (want != SQ_TRANSPORT_OK) assert(!r.sequence && !r.output_stream_epoch && !r.completed_structural_sequence && !r.result);
    return r;
  }
  void outcome(uint64_t sequence, uint32_t result = SQ_TRANSPORT_MIXER_APPLIED) {
    const auto r = read();
    assert(r.sequence == sequence && r.result == (sequence ? result : static_cast<uint32_t>(SQ_TRANSPORT_MIXER_NONE)));
    assert(r.output_stream_epoch == (sequence ? epoch : 0) && r.completed_structural_sequence >= sequence);
    assert(r.completed_structural_sequence <= last);
  }
  Key key(uint32_t slot) const { return {ids[slot], generations[slot]}; }
  Command strip(uint32_t op, uint32_t slot, double value) const {
    Command c{epoch, {}, value, op, slot};
    c.slots[slot] = key(slot);
    return c;
  }
  Command pair(double value, uint32_t op = cross) const {
    return {epoch, {key(a), key(b)}, value, op, SQ_TRANSPORT_MIXER_PAIR};
  }
  uint64_t admit(sq_transport_result got, sq_transport_result want, uint64_t sequence) {
    if (got != want) fprintf(stderr, "admission: expected %u got %u\n", want, got);
    assert(got == want);
    if (want != SQ_TRANSPORT_OK) assert(sequence == 0);
    else { assert(sequence == last + 1); last = sequence; }
    return sequence;
  }
  uint64_t submit(const Command &c, sq_transport_result want = SQ_TRANSPORT_OK, uint64_t owner_arg = owner) {
    uint64_t s = UINT64_MAX;
    const auto got = sq_transport_mixer_submit_v1(host, owner_arg, &c, &s);
    return admit(got, want, s);
  }
  uint64_t control(uint32_t slot, uint32_t op, double value = 0, sq_transport_result want = SQ_TRANSPORT_OK) {
    uint64_t s = UINT64_MAX;
    const sq_transport_command_v1 c{ids[slot], generations[slot], 0, 0, 0, value, op, 0};
    const auto got = sq_transport_control_v2(host, owner, slot, &c, &s);
    return admit(got, want, s);
  }
  void stage(uint32_t slot) {
    const auto fd = open(paths[slot].c_str(), O_RDONLY | O_CLOEXEC); assert(fd >= 0);
    assert(sq_transport_stage_fd_v2(host, owner, slot, ids[slot], generations[slot], fd, speeds[slot]) == SQ_TRANSPORT_OK);
    wait(slot, SQ_TRANSPORT_FILE_PRIMED);
    const auto p = poll().slots[slot];
    assert(p.file.source_rate_hz == rates[slot] && p.file.source_frames == length);
    assert(!p.transport.source_id && !p.file.assignment_sequence);
  }
  uint64_t commit(uint32_t slot) {
    uint64_t s = UINT64_MAX;
    const auto got = sq_transport_commit_v2(host, owner, slot, ids[slot], generations[slot], &s);
    return admit(got, SQ_TRANSPORT_OK, s);
  }
  void wait(uint32_t slot, uint32_t phase) {
    const auto end = std::chrono::steady_clock::now() + std::chrono::seconds(3);
    while (poll().slots[slot].file.phase != phase) {
      assert(std::chrono::steady_clock::now() < end);
      std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
  }
  template<class Check> void samples(uint32_t n, Check check) {
    for (uint32_t i = 0; i < n; ++i) {
      for (unsigned ch = 0; ch < 2; ++ch) {
        const double va = playing[a] ? tap(a, cursors[a], ch, length) : 0;
        const double vb = playing[b] && !silent_b ? tap(b, cursors[b], ch, length) : 0;
        const float actual = sq_ffi_test_sample(2 * i + ch);
        assert(std::isfinite(actual));
        check(i, ch, va, vb, actual);
      }
      for (uint32_t slot : {a, b}) if (playing[slot]) cursors[slot] += speeds[slot] * rates[slot] / rate;
    }
    rendered += n;
  }
  static void exact(float actual, double expected) {
    const auto wanted = static_cast<float>(expected);
    if (std::memcmp(&actual, &wanted, sizeof actual) != 0) {
      fprintf(stderr, "exact PCM expected %.9g got %.9g\n", wanted, actual); std::abort();
    }
  }
  void exact_samples(uint32_t n, double gain_a, double gain_b, std::vector<float> *dump = nullptr) {
    samples(n, [=](uint32_t, unsigned, double va, double vb, float actual) {
      exact(actual, gain_a * va + gain_b * vb);
      if (dump) dump->push_back(actual);
    });
  }
  void callback(uint32_t n) { assert(sq_ffi_test_callback(n) == 0); }
  void render(uint32_t n, double gain_a = 1, double gain_b = 1, std::vector<float> *dump = nullptr) {
    callback(n); exact_samples(n, gain_a, gain_b, dump);
  }
  void advance_ramp() {
    for (unsigned i = 0; i < ramp / block; ++i) {
      callback(block); samples(block, [](auto, auto, auto, auto, auto) {});
    }
  }
  void ready(uint32_t slot, double gain_a = 1, double gain_b = 1) {
    const auto seq = commit(slot);
    render(1, gain_a, gain_b);
    const auto p = poll().slots[slot];
    assert(p.file.phase == SQ_TRANSPORT_FILE_READY && p.transport.completed_structural_sequence == seq);
    assert(!p.transport.playing && p.transport.source_frame == 0);
    cursors[slot] = 0;
  }
  void play(uint32_t slot, double gain_a = 1, double gain_b = 1) {
    control(slot, SQ_TRANSPORT_PLAY);
    playing[slot] = true;
    render(1, gain_a, gain_b);
  }
  void setup() {
    start();
    stage(a); ready(a); play(a);
    stage(b); ready(b); play(b);
  }
  void check_clocks() {
    const auto s = poll();
    for (uint32_t slot : {a, b}) {
      const auto &d = s.slots[slot].transport;
      assert(d.owner == owner && d.output_stream_epoch == epoch && d.rendered_frames == rendered);
      assert(d.accepted_structural_sequence == last && d.completed_structural_sequence == last);
      assert(d.source_frame == cursors[slot] && d.playing == playing[slot]);
    }
  }
};

void check_ramp(Fixture &f, uint32_t n, unsigned offset,
    double from_a, double from_b, double to_a, double to_b) {
  f.samples(n, [&](uint32_t i, unsigned, double va, double vb, float actual) {
    const auto t = double(offset + i + 1) / ramp;
    const auto ga = from_a + (to_a - from_a) * t;
    const auto gb = from_b + (to_b - from_b) * t;
    assert(std::abs(actual - (va * ga + vb * gb)) < 3e-8);
  });
}
void ramp_pair(Fixture &f, double from_a, double from_b, double to_a, double to_b, unsigned start = 0) {
  while (start < ramp) {
    const auto n = std::min<uint32_t>(block, ramp - start);
    f.callback(n); check_ramp(f, n, start, from_a, from_b, to_a, to_b); start += n;
  }
}

void crossfader(const std::array<std::string, 2> &paths) {
  Fixture f(paths);
  f.submit(f.pair(0), SQ_TRANSPORT_BAD_STATE);
  f.setup(); f.outcome(0);
  const auto before = f.rendered;
  assert(sq_ffi_test_hold_signed(13, 1) == 0); // callback captured the old FIFO head
  const auto left = f.submit(f.pair(0));
  assert(f.poll().slots[b].transport.rendered_frames == before);
  f.submit(f.pair(1), SQ_TRANSPORT_BUSY);
  f.control(b, SQ_TRANSPORT_PAUSE, 0, SQ_TRANSPORT_BUSY);
  f.outcome(0);
  sq_ffi_test_finish_block(); f.exact_samples(13, 1, 1); f.outcome(0);
  assert(f.poll().slots[a].transport.completed_structural_sequence < left);

  assert(sq_ffi_test_hold_signed(1, 2) == 0); // PCM read, no new render publication
  f.outcome(0);
  sq_ffi_test_finish_block(); check_ramp(f, 1, 0, 1, 1, 1, 0);
  f.outcome(left); // first ramp sample, not the 480-frame destination
  ramp_pair(f, 1, 1, 1, 0, 1); f.render(11, 1, 0);

  const auto mid = f.submit(f.pair(.5));
  ramp_pair(f, 1, 0, center, center); f.render(11, center, center);
  // Deliberately never read mid before queuing the next target.
  const auto right = f.submit(f.pair(1));
  assert(sq_ffi_test_hold_signed(17, 3) == 0); // NEW snapshot, OLD structural ACK
  const auto held = f.poll();
  assert(held.slots[b].transport.rendered_frames == f.rendered + 17);
  assert(held.slots[a].transport.completed_structural_sequence == mid);
  assert(held.slots[a].transport.accepted_structural_sequence == right);
  f.outcome(mid);
  sq_ffi_test_finish_block(); check_ramp(f, 17, 0, center, center, 0, 1);
  f.outcome(right);
  ramp_pair(f, center, center, 0, 1, 17); f.render(11, 0, 1);

  const auto back = f.submit(f.pair(0));
  ramp_pair(f, 0, 1, 1, 0); f.render(11, 1, 0); f.outcome(back);
  const auto forward = f.submit(f.pair(1));
  ramp_pair(f, 1, 0, 0, 1); f.render(11, 0, 1); f.outcome(forward);
  const auto dry = f.submit(f.pair(0, bypass));
  ramp_pair(f, 0, 1, 1, 1); f.render(23); f.outcome(dry); f.check_clocks();
  assert(sq_ffi_test_calls(0) == 1 && sq_ffi_test_calls(1) == 1);
  std::puts("crossfade: exact endpoints/center/bypass, both stereo ramp directions, three callback barriers");
}

void strips(const std::array<std::string, 2> &paths) {
  Fixture f(paths); f.setup();
  const auto ga = f.submit(f.strip(fader, a, .5));
  f.advance_ramp(); f.render(23, .5, 1); f.outcome(ga);
  const auto gb = f.submit(f.strip(fader, b, .25));
  f.advance_ramp(); f.render(23, .5, .25); f.outcome(gb);
  const auto lp = f.submit(f.strip(filter, a, -1));
  f.advance_ramp(); f.outcome(lp);
  // Measure stop-band energy after the 70 Hz filter's initial transient.
  f.advance_ramp(); f.advance_ramp();
  f.callback(block);
  double lp_energy = 0, dry_a = 0;
  f.samples(block, [&](uint32_t, unsigned ch, double va, double vb, float actual) {
    if (ch == 1) Fixture::exact(actual, .5 * va + .25 * vb); // A DC and unmodified B tone
    else { lp_energy += std::pow(actual - .25 * vb, 2); dry_a += std::pow(.5 * va, 2); }
  });
  assert(lp_energy / dry_a < 0.001);
  auto neutral = f.submit(f.strip(filter, a, 0));
  f.advance_ramp(); f.render(23, .5, .25); f.outcome(neutral);

  const auto hp = f.submit(f.strip(filter, b, 1));
  f.advance_ramp(); f.outcome(hp);
  f.callback(block);
  double hp_energy = 0, dry_b = 0, dc_leak = 0;
  f.samples(block, [&](uint32_t, unsigned ch, double va, double vb, float actual) {
    if (ch == 0) { dc_leak = std::max(dc_leak, std::abs(actual - .5 * va)); }
    else { hp_energy += std::pow(actual - .5 * va, 2); dry_b += std::pow(.25 * vb, 2); }
  });
  assert(dc_leak < 1e-7 && hp_energy / dry_b > .45 && hp_energy / dry_b < .70);
  neutral = f.submit(f.strip(filter, b, 0));
  f.advance_ramp(); f.render(23, .5, .25); f.outcome(neutral);
  const auto mute_a = f.submit(f.strip(fader, a, 0));
  f.advance_ramp(); f.render(23, 0, .25); f.outcome(mute_a);
  f.submit(f.strip(fader, a, .5)); f.advance_ramp();
  const auto mute_b = f.submit(f.strip(fader, b, 0));
  f.advance_ramp(); f.render(23, .5, 0); f.outcome(mute_b); f.check_clocks();
  printf("filter: A LP energy ratio %.9g; B HP ratio %.9g, DC leak %.9g\n", lp_energy / dry_a,
      hp_energy / dry_b, dc_leak);
}

void custody(const std::array<std::string, 2> &paths) {
  uint64_t retired_epoch = 0;
  {
    Fixture f(paths); f.setup(); retired_epoch = f.epoch;
    auto bad = f.pair(1);
    f.read(owner + 1, SQ_TRANSPORT_WRONG_OWNER);
    f.submit(bad, SQ_TRANSPORT_WRONG_OWNER, owner + 1);
    bad.output_stream_epoch = f.epoch + 1; f.submit(bad, SQ_TRANSPORT_STALE_EPOCH);
    bad = f.pair(std::numeric_limits<double>::quiet_NaN()); f.submit(bad, SQ_TRANSPORT_INVALID);
    bad = f.pair(.1, bypass); f.submit(bad, SQ_TRANSPORT_INVALID);
    bad = f.pair(0); bad.slot = a; f.submit(bad, SQ_TRANSPORT_INVALID);
    bad = f.strip(fader, a, .5); bad.slots[b] = f.key(b); f.submit(bad, SQ_TRANSPORT_INVALID);
    bad = f.pair(1); bad.slots[a].source_id++; f.submit(bad, SQ_TRANSPORT_STALE_SOURCE);
    bad = f.pair(0); bad.slots[b].generation--; f.submit(bad, SQ_TRANSPORT_STALE_SOURCE);
    f.render(19); f.outcome(0); f.check_clocks();

    f.submit(f.strip(fader, a, .375)); f.advance_ramp();
    f.submit(f.strip(fader, b, .25)); f.advance_ramp();
    const auto mid = f.submit(f.pair(.5)); f.advance_ramp(); f.outcome(mid);
    f.render(29, .375 * center, .25 * center);
    const auto before = f.poll().slots[a].transport;
    const auto stale_pair = f.pair(0);
    const auto stale_strip = f.strip(fader, b, 0);
    uint64_t s = UINT64_MAX;
    const auto res = sq_transport_detach_v2(f.host, owner, b, ids[b], f.generations[b], &s);
    const auto retire = f.admit(res, SQ_TRANSPORT_OK, s);
    f.submit(stale_pair, SQ_TRANSPORT_BUSY);
    f.playing[b] = false;
    f.render(19, .375 * center, 0); f.wait(b, SQ_TRANSPORT_FILE_DRAINED);
    const auto vacant = f.poll().slots[b].transport;
    assert(!vacant.source_id && vacant.generation == f.generations[b] && vacant.completed_structural_sequence == retire);
    f.submit(stale_pair, SQ_TRANSPORT_STALE_SOURCE);
    f.submit(stale_strip, SQ_TRANSPORT_STALE_SOURCE);
    bad = f.pair(1); bad.slots[b] = {0, 0}; f.submit(bad, SQ_TRANSPORT_STALE_SOURCE);
    f.outcome(mid);
    ++f.generations[b]; f.stage(b);
    bad = f.pair(1); f.submit(bad, SQ_TRANSPORT_STALE_SOURCE); // PRIMED is not assigned
    auto with_vacancy = f.pair(.5);
    with_vacancy.slots[b] = {0, vacant.generation};
    const auto vacant_mid = f.submit(with_vacancy);
    f.render(7, .375 * center, 0); f.outcome(vacant_mid);
    f.ready(b, .375 * center, 0);
    f.submit(stale_pair, SQ_TRANSPORT_STALE_SOURCE);
    f.submit(stale_strip, SQ_TRANSPORT_STALE_SOURCE);
    f.submit(with_vacancy, SQ_TRANSPORT_STALE_SOURCE);
    f.play(b, .375 * center, 1); f.render(29, .375 * center, 1);
    const auto after = f.poll().slots[a].transport;
    assert(before.source_id == after.source_id && before.generation == after.generation && before.playing && after.playing);
    assert(before.traversal_revision == after.traversal_revision && after.source_frame > before.source_frame);
    const auto reissue = f.submit(f.pair(.5)); f.advance_ramp(); f.outcome(reissue);
    f.render(29, .375 * center, center); f.check_clocks();
  }
  {
    Fixture successor(paths); successor.setup();
    auto previous_lifetime = successor.pair(1);
    assert(successor.epoch != retired_epoch);
    previous_lifetime.output_stream_epoch = retired_epoch;
    successor.submit(previous_lifetime, SQ_TRANSPORT_STALE_EPOCH);
    successor.render(23); successor.outcome(0); successor.check_clocks();
  }
  std::puts("custody: full-pair refusal, real previous epoch, vacant renderer tombstone, neutral replacement with live peer");
}

// Same C v2 phase/seek/Play sequence in every run; no DSP is used by the
// expected PCM oracle. Mixer-neutral inserts extra paused callbacks only.
std::vector<float> neutral_pcm(const std::array<std::string, 2> &paths, bool explicit_neutral) {
  Fixture f(paths, rate / 2, {.75, 1.25});
  f.start(); f.stage(a); f.ready(a); f.stage(b); f.ready(b);
  f.control(a, SQ_TRANSPORT_SEEK_PAUSED, 35.25); f.cursors[a] = 35.25; f.render(1);
  f.control(b, SQ_TRANSPORT_SEEK_PAUSED, 51.5); f.cursors[b] = 51.5; f.render(1);
  if (explicit_neutral) {
    for (uint32_t slot : {a, b}) {
      f.submit(f.strip(filter, slot, 0)); f.render(1);
      f.submit(f.strip(fader, slot, 1)); f.render(1);
    }
    const auto neutral = f.submit(f.pair(0, bypass));
    f.render(1); f.outcome(neutral);
  }
  std::vector<float> pcm;
  f.control(a, SQ_TRANSPORT_PLAY); f.playing[a] = true; f.render(1, 1, 1, &pcm);
  f.control(b, SQ_TRANSPORT_PLAY); f.playing[b] = true; f.render(17, 1, 1, &pcm);
  for (unsigned i = 0; i < 4; ++i) f.render(block, 1, 1, &pcm);
  f.check_clocks();
  return pcm;
}

void neutral(const std::array<std::string, 2> &paths) {
  const auto dry = neutral_pcm(paths, false), set = neutral_pcm(paths, true);
  assert(!dry.empty() && dry.size() == set.size());
  assert(std::memcmp(dry.data(), set.data(), dry.size() * sizeof(float)) == 0);
  printf("neutral: %zu exact stereo frames, mixed rates and fractional taps\n", dry.size() / 2);
}

using Close = sq_transport_close_outcome_v1;

void close_race(const std::array<std::string, 2> &paths) {
  Fixture f(paths, rate / 2);
  const auto opens = sq_ffi_test_calls(0), starts = sq_ffi_test_calls(1), closes = sq_ffi_test_calls(3);
  f.start();
  f.stage(a); f.ready(a);
  f.stage(b); f.ready(b);
  const auto a_traversal = f.control(a, SQ_TRANSPORT_SEEK_PAUSED, 160);
  f.cursors[a] = 160;
  f.render(1);
  const auto b_traversal = f.control(b, SQ_TRANSPORT_SEEK_PAUSED, 80);
  f.cursors[b] = 80;
  f.render(1);
  const auto b_target = f.submit(f.pair(1));
  f.advance_ramp();
  f.outcome(b_target);
  f.play(b, 0, 1);
  const auto final_mix = f.submit(f.strip(fader, a, .25));
  const auto before = f.poll();
  assert(before.slots[a].transport.source_frame == 160 && !before.slots[a].transport.playing);
  assert(before.slots[b].transport.source_frame == 80.5 && before.slots[b].transport.playing);
  assert(before.slots[b].transport.completed_structural_sequence < final_mix);
  assert(f.read().sequence == b_target);
  std::printf("pre-close: A=%.1f B=%.1f, mixer=%llu pending=%llu\n",
      before.slots[a].transport.source_frame, before.slots[b].transport.source_frame,
      (unsigned long long)b_target, (unsigned long long)final_mix);
  assert(sq_ffi_test_hold_signed(32, 1) == 0); // entered Render and Engine, before consumption
  int gate = -1;
  std::thread release([&] {
    gate = sq_ffi_test_wait_signed_close_gate(); // positively gated with active == 1
    sq_ffi_test_finish_block();
  });
  Close out{};
  const auto result = sq_transport_close_v1(&f.host, owner, f.epoch, &out);
  release.join();
  assert(gate == 0 && result == SQ_TRANSPORT_OK && !f.host && out.drained == 1);
  assert(sq_ffi_test_calls(0) == opens && sq_ffi_test_calls(1) == starts + 1 && sq_ffi_test_calls(3) == closes + 1);
  f.exact_samples(32, 0, 1); // independently decoded signed B-only stereo, all 64 samples
  std::printf("callback drained: B PCM matched at 80.5 through 96; close reported A=%.1f B=%.1f\n",
      out.slots[a].source_frame, out.slots[b].source_frame);
  std::fflush(stdout);
  assert(out.slots[b].source_frame == 96.5 && out.slots[b].source_frame != before.slots[b].transport.source_frame);
  assert(out.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED && !out.device_result && !out.native_error);
  assert(out.owner == owner && out.output_stream_epoch == f.epoch && out.output_rate_hz == rate);
  assert(out.rendered_frames == before.slots[b].transport.rendered_frames + 32);
  assert(out.accepted_structural_sequence == final_mix && out.completed_structural_sequence == final_mix);
  assert(out.slots[a].state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT && out.slots[b].state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT);
  assert(out.slots[a].source_id == ids[a] && out.slots[a].generation == f.generations[a]);
  assert(out.slots[b].source_id == ids[b] && out.slots[b].generation == f.generations[b]);
  assert(out.slots[a].source_rate_hz == rate && out.slots[b].source_rate_hz == rate / 2);
  assert(out.slots[a].traversal_revision == a_traversal && out.slots[b].traversal_revision == b_traversal);
  assert(out.slots[a].source_frame == 160 && out.slots[a].intent == SQ_TRANSPORT_TERMINAL_INTENT_PAUSED);
  assert(out.slots[b].intent == SQ_TRANSPORT_TERMINAL_INTENT_PLAYING);
  assert(out.mixer.sequence == final_mix && out.mixer.result == SQ_TRANSPORT_MIXER_APPLIED);
  assert(out.mixer.output_stream_epoch == f.epoch && out.mixer.completed_structural_sequence == final_mix);
  // Fixed wire discriminant so this exact fixture also compiles on the predecessor.
  std::printf("terminal on_air=%u, expected B_ONLY=3\n", out.on_air);
  std::fflush(stdout);
  assert(out.on_air == b_only);
}

Close close_final(Fixture &f) {
  Close out{};
  assert(sq_transport_close_v1(&f.host, owner, f.epoch, &out) == SQ_TRANSPORT_OK && !f.host);
  assert(out.drained == 1 && out.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED && !out.device_result);
  assert(out.owner == owner && out.output_stream_epoch == f.epoch && out.output_rate_hz == rate);
  return out;
}
Close close_held(Fixture &f) {
  int gate = -1;
  std::thread release([&] {
    gate = sq_ffi_test_wait_signed_close_gate();
    sq_ffi_test_finish_block();
  });
  const auto out = close_final(f);
  release.join();
  assert(gate == 0);
  return out;
}
void check_final_pair(const Fixture &f, const Close &out, const Snapshot &snapshot) {
  assert(out.rendered_frames == f.rendered);
  for (auto slot : {a, b}) {
    const auto &d = out.slots[slot];
    assert(d.state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT && d.source_id == ids[slot]);
    assert(d.generation == f.generations[slot] && d.traversal_revision == snapshot.slots[slot].transport.traversal_revision);
    assert(d.source_frame == f.cursors[slot] && d.source_rate_hz == f.rates[slot]);
    assert(d.intent == SQ_TRANSPORT_TERMINAL_INTENT_PLAYING);
  }
}
void close_master_end(const std::array<std::string, 2> &paths, uint32_t selected, bool split = false) {
  Fixture f(paths);
  const auto opens = sq_ffi_test_calls(0), starts = sq_ffi_test_calls(1), closes = sq_ffi_test_calls(3);
  f.setup();
  const auto ga = selected == a ? 1 : 0, gb = 1 - ga;
  f.submit(f.pair(ga));
  ramp_pair(f, 1, 1, gb, ga);
  const auto end = f.submit(f.pair(gb));
  ramp_pair(f, gb, ga, ga, gb);
  const auto before = f.poll();
  const auto frames = split ? block + 1 : 31;
  Close out{};
  if (split) {
    f.render(frames, ga, gb);
    out = close_final(f);
  } else {
    assert(sq_ffi_test_hold_signed(frames, 1) == 0);
    out = close_held(f);
    f.exact_samples(frames, ga, gb);
  }
  check_final_pair(f, out, before);
  assert(out.rendered_frames == before.slots[selected].transport.rendered_frames + frames);
  assert(out.accepted_structural_sequence == end && out.completed_structural_sequence == end);
  assert(sq_ffi_test_calls(0) == opens && sq_ffi_test_calls(1) == starts + 1 && sq_ffi_test_calls(3) == closes + 1);
  std::printf("both playing, exact %c-only PCM: final A=%.1f B=%.1f on_air=%u\n",
      selected == a ? 'A' : 'B', out.slots[a].source_frame, out.slots[b].source_frame, out.on_air);
  std::fflush(stdout);
  assert(out.on_air == (selected == a ? a_only : b_only));
}
// Hold the first chunk after FIFO head capture; commands below can only
// affect the tail. Test settlement at the full returned-quantum seam.
bool close_master_split_boundary(const std::array<std::string, 2> &paths, const std::string &test) {
  constexpr auto frames = block + 1;
  const bool traversal = test == "close_master_split_traversal";
  const bool mixed = test == "close_master_split_mixed";
  const bool route = test == "close_master_split_route";
  const bool absent = test == "close_master_split_silent_prefix";
  const bool retire = test == "close_master_split_retire";
  Fixture f(paths); f.setup();
  const auto mix = f.submit(f.pair(1));
  if (mixed) {
    f.callback(block); check_ramp(f, block, 0, 1, 1, 0, 1);
  } else {
    ramp_pair(f, 1, 1, 0, 1);
    if (traversal) {
      f.control(a, SQ_TRANSPORT_PAUSE); f.playing[a] = false; f.render(1, 0, 1);
    }
    f.render(frames, 0, 1); // deliberately seed an older fully qualified return
    if (absent) {
      f.control(b, SQ_TRANSPORT_PAUSE); f.playing[b] = false; f.render(1, 0, 0);
    }
  }
  const auto before = f.poll();
  auto last = f.last;
  if (mixed) {
    f.callback(frames);
    f.samples(frames, [](uint32_t i, unsigned, double va, double vb, float actual) {
      const double t = static_cast<double>(std::min(ramp, block + i + 1)) / ramp;
      assert(std::abs(actual - ((1 - t) * va + vb)) < 3e-8);
      if (i >= block - 1) Fixture::exact(actual, vb);
    });
  } else {
    assert(sq_ffi_test_hold_signed(frames, 1) == 0);
    if (traversal) last = f.control(a, SQ_TRANSPORT_SEEK_PAUSED, 512);
    else if (route) last = f.control(b, SQ_TRANSPORT_PAUSE);
    else if (absent) last = f.control(b, SQ_TRANSPORT_PLAY);
    else if (retire) {
      uint64_t seq{};
      const auto result = sq_transport_detach_v2(f.host, owner, a, ids[a], f.generations[a], &seq);
      last = f.admit(result, SQ_TRANSPORT_OK, seq);
    } else last = f.submit(f.pair(1)); // same keys, route and PCM, new structural frontier
    const auto queued = f.poll();
    assert(queued.slots[b].transport.accepted_structural_sequence == last);
    assert(queued.slots[b].transport.completed_structural_sequence < last);
    assert(queued.slots[b].transport.rendered_frames == before.slots[b].transport.rendered_frames);
    sq_ffi_test_finish_block();
    f.exact_samples(block, 0, 1);
    if (route || absent) f.playing[b] = absent;
    if (retire) f.playing[a] = false;
    if (traversal) f.cursors[a] = 512;
    for (unsigned ch = 0; ch < 2; ++ch)
      Fixture::exact(sq_ffi_test_sample(2 * block + ch), route ? 0 : tap(b, f.cursors[b], ch, f.length));
    for (auto slot : {a, b}) if (f.playing[slot]) ++f.cursors[slot];
    ++f.rendered;
  }
  if (retire) f.wait(a, SQ_TRANSPORT_FILE_DRAINED);
  const auto after = f.poll();
  const auto out = close_final(f);
  assert(out.accepted_structural_sequence == last && out.completed_structural_sequence == last);
  assert(out.rendered_frames == before.slots[b].transport.rendered_frames + frames);
  assert(out.rendered_frames == f.rendered && out.slots[b].source_frame == f.cursors[b]);
  if (traversal) {
    assert(out.slots[a].source_frame == 512 && out.slots[a].traversal_revision == last);
  } else if (retire) {
    assert(out.slots[a].state == SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED);
  } else assert(out.slots[a].source_frame == f.cursors[a]);
  assert(out.slots[b].intent == (route ? SQ_TRANSPORT_TERMINAL_INTENT_PAUSED : SQ_TRANSPORT_TERMINAL_INTENT_PLAYING));
  assert(out.slots[b].traversal_revision == before.slots[b].transport.traversal_revision);
  assert(out.mixer.sequence == (test == "close_master_split_frontier" ? last : mix));
  assert(after.slots[b].transport.completed_structural_sequence == last);
  std::printf("%s ACK=%llu rendered=%llu frames=%u on_air=%u expected=%u\n",
      test.c_str(), static_cast<unsigned long long>(last), static_cast<unsigned long long>(out.rendered_frames),
      frames, out.on_air, unavailable);
  return out.on_air == unavailable;
}

void close_master_frontiers(const std::array<std::string, 2> &paths) {
  for (const auto settlement : {false, true}) {
    Fixture f(paths); f.setup();
    const auto end = f.submit(f.pair(1));
    if (settlement) ramp_pair(f, 1, 1, 0, 1); // final sample settled, not the whole final block
    else { f.callback(19); check_ramp(f, 19, 0, 1, 1, 0, 1); }
    const auto out = close_final(f);
    assert(out.mixer.sequence == end && out.mixer.result == SQ_TRANSPORT_MIXER_APPLIED && out.on_air == unavailable);
  }
  {
    Fixture f(paths); f.setup();
    f.submit(f.pair(.5)); ramp_pair(f, 1, 1, center, center);
    f.render(19, center, center);
    assert(close_final(f).on_air == unavailable);
  }
  {
    Fixture f(paths); f.setup();
    const auto on_b = f.submit(f.pair(1)); ramp_pair(f, 1, 1, 0, 1);
    f.render(13, 0, 1);
    const auto before = f.poll();
    assert(sq_ffi_test_hold_signed(29, 1) == 0); // captured old FIFO head
    const auto next = f.submit(f.pair(0)); // belongs to a following block that never runs
    f.outcome(on_b);
    const auto out = close_held(f);
    f.exact_samples(29, 0, 1);
    check_final_pair(f, out, before);
    assert(out.accepted_structural_sequence == next && out.completed_structural_sequence == on_b);
    assert(out.on_air == unavailable && out.mixer.sequence == on_b);
  }
  {
    Fixture f(paths); f.setup();
    f.submit(f.pair(1)); ramp_pair(f, 1, 1, 0, 1);
    assert(sq_ffi_test_hold_signed(block + 1, 1) == 0);
    const auto out = close_held(f); // Engine's first block, then a gated device tail
    f.exact_samples(block, 0, 1);
    Fixture::exact(sq_ffi_test_sample(2 * block), 0);
    Fixture::exact(sq_ffi_test_sample(2 * block + 1), 0);
    assert(out.rendered_frames == f.rendered && out.on_air == unavailable);
  }
  puts("unavailable: mid-slew, exact settlement edge, both live, following-block mixer command, truncated device callback");
}
void close_master_assignments(const std::array<std::string, 2> &paths) {
  for (auto replaced : {a, b}) for (bool reissue : {false, true}) {
    Fixture f(paths); f.setup();
    const auto ga = replaced == a ? 1 : 0, gb = 1 - ga;
    const auto old = f.pair(gb);
    f.submit(old); ramp_pair(f, 1, 1, ga, gb);
    f.render(7, ga, gb);
    uint64_t sequence = 0;
    assert(sq_transport_detach_v2(f.host, owner, replaced, ids[replaced], f.generations[replaced], &sequence) == SQ_TRANSPORT_OK);
    f.admit(SQ_TRANSPORT_OK, SQ_TRANSPORT_OK, sequence);
    f.playing[replaced] = false;
    f.render(7, ga, gb); f.wait(replaced, SQ_TRANSPORT_FILE_DRAINED);
    ++f.generations[replaced]; f.stage(replaced); f.ready(replaced, ga, gb);
    f.play(replaced, ga, gb); // exact same PCM; surviving deck's old hard zero remains
    f.submit(old, SQ_TRANSPORT_STALE_SOURCE);
    if (reissue) {
      const auto fresh = f.submit(f.pair(gb));
      f.render(7, ga, gb); f.outcome(fresh);
    } else f.render(7, ga, gb);
    const auto before = f.poll();
    const auto out = close_final(f);
    check_final_pair(f, out, before);
    assert(out.on_air == (reissue ? (replaced == a ? a_only : b_only) : unavailable));
  }
  for (auto retired : {a, b}) for (bool consumed : {false, true}) {
    Fixture f(paths); f.setup();
    const auto ga = retired == b ? 1 : 0, gb = 1 - ga;
    f.submit(f.pair(gb)); ramp_pair(f, 1, 1, ga, gb);
    f.render(7, ga, gb);
    uint64_t sequence = 0;
    assert(sq_transport_detach_v2(f.host, owner, retired, ids[retired], f.generations[retired], &sequence) == SQ_TRANSPORT_OK);
    if (consumed) {
      f.playing[retired] = false;
      f.render(7, ga, gb);
      f.wait(retired, SQ_TRANSPORT_FILE_DRAINED);
    }
    const auto out = close_final(f);
    assert(out.on_air == unavailable && out.accepted_structural_sequence == sequence);
    assert((out.completed_structural_sequence == sequence) == consumed);
    assert(out.slots[retired].state == (consumed ? SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED : SQ_TRANSPORT_TERMINAL_SLOT_RETIRED));
    assert(!out.slots[retired].source_id && !out.slots[retired].source_frame && !out.slots[retired].intent);
  }
  puts("same-ID generation replacement refuses old crossfader pair even with exact PCM; fresh pair restores authority; both pending/acked tombstones refuse");
}
void close_master_silence(const std::array<std::string, 2> &paths) {
  for (auto exclusive : {false, true}) {
    Fixture f(paths); f.silent_b = true; f.setup();
    if (exclusive) { f.submit(f.strip(fader, a, 0)); f.advance_ramp(); }
    f.render(19, exclusive ? 0 : 1, 1); // B has valid zero PCM in both cases
    const auto before = f.poll();
    assert(!before.slots[b].file.missing_pcm_frames);
    const auto out = close_final(f);
    check_final_pair(f, out, before);
    assert(out.on_air == (exclusive ? b_only : unavailable));
  }
  puts("resident digital silence: both routed is not A-only, exact fader mute selects silent-but-Playing B");
}
void close_master_scratch(const std::array<std::string, 2> &paths) {
  Fixture f(paths); f.setup();
  f.submit(f.pair(1)); ramp_pair(f, 1, 1, 0, 1);
  f.control(b, SQ_TRANSPORT_PAUSE);
  f.playing[b] = false; f.render(7, 0, 1);
  sq_transport_command_v1 gesture{ids[b], f.generations[b], 11, 1, 0, 0, SQ_TRANSPORT_TOP_BEGIN, 0};
  uint64_t sequence = 0;
  assert(sq_transport_control_v2(f.host, owner, b, &gesture, &sequence) == SQ_TRANSPORT_OK);
  f.admit(SQ_TRANSPORT_OK, SQ_TRANSPORT_OK, sequence);
  f.render(7, 0, 1);
  gesture.operation = SQ_TRANSPORT_TOP_MOVE; gesture.event_order = 2; gesture.value = 1;
  assert(sq_transport_control_v2(f.host, owner, b, &gesture, &sequence) == SQ_TRANSPORT_OK);
  f.callback(128); f.rendered += 128;
  const auto before = f.poll();
  assert(before.slots[b].transport.source_frame > f.cursors[b]);
  f.cursors[b] = before.slots[b].transport.source_frame;
  f.cursors[a] = before.slots[a].transport.source_frame;
  f.playing[b] = true; // PCM oracle, not an ordinary Play admission
  f.render(19, 0, 1);
  const auto out = close_final(f);
  assert(out.slots[b].source_frame == f.cursors[b] && out.slots[b].intent == SQ_TRANSPORT_TERMINAL_INTENT_SCRATCH);
  assert(out.on_air == unavailable);
  puts("paused-intent scratch preview produced exact B PCM but did not select ordinary B playback");
}

// All chosen rates and ramp steps are binary fractions. Derive taps and
// positions from the submitted controls, not from a renderer cursor/rate read.
constexpr uint32_t motion_frames = 128;
void close_motion(Fixture &f, uint32_t selected, uint32_t moving, uint32_t frames,
    double from, double to, uint32_t offset, bool attenuate, bool record = false) {
  f.callback(frames);
  for (uint32_t i = 0; i < frames; ++i) {
    const auto velocity = from + (to - from) * std::min(motion_frames, offset + i + 1) / motion_frames;
    const auto position = f.cursors[selected];
    const auto first = static_cast<uint32_t>(position);
    const auto fraction = position - first;
    const auto gain = attenuate ? std::min(1.0, std::abs(velocity)) : 1.0;
    std::array<float, 2> pcm{};
    assert(first > 0 && first + 1 < f.length);
    for (unsigned ch = 0; ch < 2; ++ch) {
      const auto x = sample16(selected, first, ch) / 32768.;
      const auto y = sample16(selected, first + 1, ch) / 32768.;
      pcm[ch] = sq_ffi_test_sample(2 * i + ch);
      Fixture::exact(pcm[ch], gain == 0 ? 0 : (x + (y - x) * fraction) * gain);
    }
    if (record) std::printf("returned[%u] tap=%a rate=%a stereo=(%a,%a)\n",
        i, position, velocity, static_cast<double>(pcm[0]), static_cast<double>(pcm[1]));
    for (const auto slot : {a, b}) f.cursors[slot] += slot == moving ? velocity : 1;
  }
  f.rendered += frames;
}

bool close_release(const std::array<std::string, 2> &paths, const std::string &test) {
  const auto selected = test == "close_release_a_end" || test == "close_release_a_cancel" ||
      test == "close_release_settled_a" || test == "close_release_base_pace" ? a : b;
  const auto peer = 1 - selected;
  const auto moving = test == "close_release_muted_peer" ? peer : selected;
  const bool base = test == "close_release_base_pace", rim = test == "close_release_rim_return";
  const bool mixed = test == "close_release_mixed", forward = test == "close_release_forward_unsettled";
  const bool settled = test == "close_release_settled_a" || test == "close_release_settled_b";
  const bool split = test.rfind("close_release_split_", 0) == 0;
  const bool later = test == "close_release_split_later";
  const auto expected = base || rim || settled || later || moving != selected ?
      (selected == a ? a_only : b_only) : unavailable;
  const auto opens = sq_ffi_test_calls(0), starts = sq_ffi_test_calls(1), closes = sq_ffi_test_calls(3);
  Fixture f(paths);
  f.start();
  f.stage(a); f.ready(a);
  f.stage(b); f.ready(b);
  // One Play sample, 128 samples decelerating from +1, then 128 to -4.
  const auto seek = split ? 2241.5 : 2048.;
  f.control(selected, SQ_TRANSPORT_SEEK_PAUSED, seek);
  f.cursors[selected] = seek;
  f.render(1);
  f.play(peer);
  const auto mix = f.submit(f.pair(selected == a ? 0 : 1));
  const double ga = selected == a ? 1 : 0, gb = 1 - ga;
  ramp_pair(f, 1, 1, ga, gb);
  f.play(selected, ga, gb);
  f.outcome(mix);

  auto gesture = [&](uint32_t op, uint64_t order, double value = 0) {
    const sq_transport_command_v1 command{ids[moving], f.generations[moving], 37, order, 0, value, op, 0};
    uint64_t sequence = 0;
    const auto result = sq_transport_control_v2(f.host, owner, moving, &command, &sequence);
    return f.admit(result, SQ_TRANSPORT_OK, sequence);
  };
  const double from = split ? -4 : base ? 1 : rim ? .75 : mixed ? -.75 : -1;
  const double to = base ? .9375 : 1;
  uint64_t release{};
  if (base) {
    release = f.control(moving, SQ_TRANSPORT_SET_BASE_SPEED, to);
  } else if (rim) {
    gesture(SQ_TRANSPORT_RIM_STEP, 1, from);
    close_motion(f, selected, moving, motion_frames, from, from, 0, false);
    f.check_clocks();
    release = gesture(SQ_TRANSPORT_RIM_RETURN, 2);
  } else {
    const auto begin = gesture(SQ_TRANSPORT_TOP_BEGIN, 1);
    close_motion(f, selected, moving, motion_frames, 1, 0, 0, moving == selected);
    f.check_clocks();
    const auto move = gesture(SQ_TRANSPORT_TOP_MOVE, 2, from);
    close_motion(f, selected, moving, motion_frames, 0, from, 0, moving == selected);
    const auto held = f.poll().slots[moving].transport;
    assert(held.top_gesture == 37 && held.last_move_sequence == move && held.rate == from);
    assert(held.accepted_structural_sequence == begin && held.completed_structural_sequence == begin);
    assert(held.traversal_revision == begin && held.source_frame == f.cursors[moving]);
    release = gesture(test == "close_release_a_cancel" || test == "close_release_b_cancel" ||
        test == "close_release_split_cancel" ? SQ_TRANSPORT_TOP_CANCEL : SQ_TRANSPORT_TOP_END, 3);
  }
  // The command is admitted but not yet ACKed. No mixer/routing work is pending.
  const auto pending = f.poll().slots[moving].transport;
  assert(pending.accepted_structural_sequence == release && pending.completed_structural_sequence < release);
  assert(pending.source_frame == f.cursors[moving] && pending.rate == from);
  const bool attenuate = !base && !rim && moving == selected;
  const uint32_t offset = settled ? motion_frames : forward ? 96 : 0;
  if (offset) close_motion(f, selected, moving, offset, from, to, 0, attenuate);
  const auto start = f.cursors[moving];
  const auto count = split ? block + 1 : mixed ? motion_frames : 8u;
  const auto before_callback = f.rendered;
  close_motion(f, selected, moving, count, from, to, offset, attenuate, true);
  f.check_clocks();
  if (split) {
    assert(start == 2048 && f.cursors[b] == 1971.5 && f.rendered == before_callback + 241);
    // A single actual no-HAL callback: the last tap of this quantum is the
    // first tap of the one-frame tail; prefix and tail both reached output.
    Fixture::exact(sq_ffi_test_sample(2 * block), tap(b, 1970.5, 0, f.length));
    Fixture::exact(sq_ffi_test_sample(2 * block + 1), tap(b, 1970.5, 1, f.length));
    std::printf("split callback B=2048->1970.5->1971.5 ACK=%llu rendered=%llu\n",
        static_cast<unsigned long long>(release), static_cast<unsigned long long>(f.rendered));
    if (later) {
      f.render(block + 1, 0, 1);
      assert(f.cursors[b] == 2212.5);
      std::printf("later callback B=1971.5->2212.5 rendered=%llu\n",
          static_cast<unsigned long long>(f.rendered));
    }
  }
  const auto consumed = f.poll();
  const auto &d = consumed.slots[moving].transport;
  const auto end_rate = from + (to - from) * std::min(motion_frames, offset + count) / motion_frames;
  assert(d.rate == end_rate && !d.top_gesture && !d.rim_gesture && !d.natural_end_count);
  assert(d.traversal_revision == pending.traversal_revision);
  // No callback between this particular returned block and the drained close.
  const auto out = close_final(f);
  check_final_pair(f, out, consumed);
  assert(out.accepted_structural_sequence == release && out.completed_structural_sequence == release);
  assert(out.mixer.sequence == mix && out.mixer.result == SQ_TRANSPORT_MIXER_APPLIED && out.mixer.output_stream_epoch == f.epoch);
  assert(sq_ffi_test_calls(0) == opens + 1 && sq_ffi_test_calls(1) == starts + 1 && sq_ffi_test_calls(3) == closes + 1);
  std::printf("%s selected=%c moving=%c epoch=%llu ACK=%llu rendered=%llu frames=%u cursor=%a->%a rate=%a on_air=%u expected=%u\n",
      test.c_str(), selected == a ? 'A' : 'B', moving == a ? 'A' : 'B',
      static_cast<unsigned long long>(f.epoch), static_cast<unsigned long long>(release),
      static_cast<unsigned long long>(out.rendered_frames), count, start, d.source_frame, d.rate, out.on_air, expected);
  return out.on_air == expected;
}

void close_master_window(const std::array<std::string, 2> &paths) {
  for (auto missing : {a, b}) {
    Fixture f(paths); f.length = long_extent; f.setup();
    const auto end = f.poll().slots[missing].file.window_end_frame;
    assert(end > 9 && end < long_extent);
    f.submit(f.pair(1)); ramp_pair(f, 1, 1, 0, 1);
    f.control(missing, SQ_TRANSPORT_PAUSE); f.playing[missing] = false; f.render(1, 0, 1);
    f.control(missing, SQ_TRANSPORT_SEEK_PAUSED, end - 9); f.cursors[missing] = end - 9; f.render(1, 0, 1);
    f.play(missing, 0, 1); f.render(7, 0, 1);
    assert(f.cursors[missing] == end - 1);
    f.playing[missing] = false; // only for the sample oracle; the Engine did not Pause
    f.render(13, 0, 1);
    const auto before = f.poll();
    assert(before.slots[missing].file.flags == SQ_TRANSPORT_FILE_NO_DATA);
    assert(before.slots[missing].file.missing_pcm_frames == 13);
    const auto out = close_final(f);
    assert(out.accepted_structural_sequence == f.last && out.completed_structural_sequence == f.last);
    check_final_pair(f, out, before);
    assert(out.on_air == unavailable);
  }
  puts("real WAV window starvation: still-playing B with zero PCM, and still-playing muted A with exact B PCM, both decline selection");
}

void close_custody(const std::array<std::string, 2> &paths) {
  const Close empty{};
  uint64_t old_epoch;
  {
    Fixture f(paths);
    old_epoch = f.epoch;
    f.setup();
    f.submit(f.pair(1)); ramp_pair(f, 1, 1, 0, 1);
    f.render(7, 0, 1); // a previously certifiable route must not survive the close fault
    const auto closes = sq_ffi_test_calls(3);
    Close out{};
    out.owner = 99;
    assert(sq_transport_close_v1(&f.host, owner + 1, f.epoch, &out) == SQ_TRANSPORT_WRONG_OWNER);
    assert(f.host && !std::memcmp(&out, &empty, sizeof out) && sq_ffi_test_calls(3) == closes);
    // A real failed shutdown has no grant and preserves both sources. A
    // successful retry frees the host but cannot certify a faulted episode.
    assert(sq_ffi_test_set_result(3, SQ_DEVICE_CLOSE_FAILED, -777) == 0);
    out.owner = 99;
    assert(sq_transport_close_v1(&f.host, owner, f.epoch, &out) == SQ_TRANSPORT_DEVICE_ERROR);
    assert(f.host && !std::memcmp(&out, &empty, sizeof out) && sq_ffi_test_calls(3) == closes + 1);
    const auto held = f.poll();
    assert(held.slots[a].transport.source_id == ids[a] && held.slots[b].transport.source_id == ids[b]);
    assert(held.slots[a].transport.device_result == SQ_DEVICE_CLOSE_FAILED);
    assert(held.slots[a].transport.native_error == -777);
    f.callback(23);
    for (uint32_t i = 0; i < 46; ++i) Fixture::exact(sq_ffi_test_sample(i), 0);
    assert(f.poll().slots[b].transport.source_frame == held.slots[b].transport.source_frame);
    assert(sq_ffi_test_set_result(3, SQ_DEVICE_OK, 0) == 0);
    assert(sq_transport_close_v1(&f.host, owner, f.epoch, &out) == SQ_TRANSPORT_OK && !f.host);
    assert(out.drained && out.owner == owner && out.output_stream_epoch == f.epoch);
    assert(out.terminal_state == SQ_TRANSPORT_TERMINAL_DEVICE_FAULT && !out.on_air && !out.mixer.sequence);
    assert(out.device_result == SQ_DEVICE_CLOSE_FAILED && out.native_error == -777);
    assert(!out.slots[a].state && !out.slots[b].state && sq_ffi_test_calls(3) == closes + 2);
  }
  {
    Fixture f(paths);
    f.setup();
    f.submit(f.pair(1)); ramp_pair(f, 1, 1, 0, 1);
    f.render(7, 0, 1);
    assert(sq_ffi_test_hold_signed(19, 1) == 0);
    int gate = -1, fault = -1;
    std::thread release([&] {
      gate = sq_ffi_test_wait_signed_close_gate();
      if (gate == 0) fault = sq_ffi_test_fail(SQ_DEVICE_DISCONNECTED, -778);
      sq_ffi_test_finish_block();
    });
    Close out{};
    const auto result = sq_transport_close_v1(&f.host, owner, f.epoch, &out);
    release.join();
    assert(!gate && !fault && result == SQ_TRANSPORT_OK && !f.host);
    assert(out.drained && out.terminal_state == SQ_TRANSPORT_TERMINAL_DEVICE_FAULT);
    assert(out.device_result == SQ_DEVICE_DISCONNECTED && out.native_error == -778);
    assert(!out.slots[a].state && !out.slots[b].state && !out.on_air);
  }
  {
    Fixture f(paths); // same owner, genuinely different output epoch
    const auto closes = sq_ffi_test_calls(3);
    Close out{};
    out.owner = 99;
    assert(f.epoch != old_epoch);
    assert(sq_transport_close_v1(&f.host, owner, old_epoch, &out) == SQ_TRANSPORT_STALE_EPOCH);
    assert(f.host && !std::memcmp(&out, &empty, sizeof out) && sq_ffi_test_calls(3) == closes);
    f.start(); // successfully started, but not a single callback
    assert(sq_transport_close_v1(&f.host, owner, f.epoch, &out) == SQ_TRANSPORT_OK && !f.host);
    assert(out.drained && out.terminal_state == SQ_TRANSPORT_TERMINAL_NO_RENDER && !out.on_air);
  }
  {
    Fixture f(paths);
    f.setup();
    // A mixer APPLIED is not a settled ramp even with a matching current pair.
    const auto applied = f.submit(f.pair(1));
    f.callback(1);
    check_ramp(f, 1, 0, 1, 1, 0, 1);
    assert(f.read().sequence == applied);
    const auto pending = f.submit(f.pair(0)); // never consumed by the engine
    Close out{};
    assert(sq_transport_close_v1(&f.host, owner, f.epoch, &out) == SQ_TRANSPORT_OK && !f.host);
    assert(out.drained && out.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED);
    assert(out.accepted_structural_sequence == pending && out.completed_structural_sequence == applied);
    assert(out.mixer.result == SQ_TRANSPORT_MIXER_APPLIED && out.mixer.sequence == applied);
    assert(out.on_air == SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER);
  }
  {
    Fixture f(paths);
    f.setup();
    const auto before = f.poll();
    uint64_t detach = 0;
    assert(sq_transport_detach_v2(f.host, owner, b, ids[b], f.generations[b], &detach) == SQ_TRANSPORT_OK);
    assert(detach > before.slots[b].transport.completed_structural_sequence);
    Close out{};
    assert(sq_transport_close_v1(&f.host, owner, f.epoch, &out) == SQ_TRANSPORT_OK && !f.host);
    assert(out.drained && out.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED);
    assert(out.accepted_structural_sequence == detach && out.completed_structural_sequence < detach);
    assert(out.slots[a].state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT);
    assert(out.slots[b].state == SQ_TRANSPORT_TERMINAL_SLOT_RETIRED && !out.slots[b].source_id &&
        !out.slots[b].generation && !out.slots[b].source_frame && !out.slots[b].intent);
  }
  {
    Fixture f(paths);
    f.start();
    // Calls shaped like the legacy API still cannot control an unassigned slot.
    uint64_t sequence = 99;
    const sq_transport_command_v1 play{ids[a], f.generations[a], 0, 0, 0, 0, SQ_TRANSPORT_PLAY, 0};
    assert(sq_transport_control(f.host, owner, &play, &sequence) == SQ_TRANSPORT_STALE_SOURCE && !sequence);
    f.render(4);
    Close out{};
    assert(sq_transport_close_v1(&f.host, owner, f.epoch, &out) == SQ_TRANSPORT_OK && !f.host);
    assert(out.drained && out.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED && out.rendered_frames == 4);
    assert(out.slots[a].state == SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED && !out.slots[a].intent);
    assert(out.slots[b].state == SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED && !out.slots[b].intent);
  }
  puts("close custody: stale owner/epoch, retained failed close, faulted retry and in-drain disconnect, unsettled/queued mixer, detached and unassigned controls");
}
}

int main(int argc, char **argv) {
  assert(argc == 3);
  const std::string test(argv[2]);
  constexpr std::array release_cases{
      "close_release_a_end", "close_release_a_cancel", "close_release_b_end", "close_release_b_cancel",
      "close_release_mixed", "close_release_forward_unsettled", "close_release_settled_a", "close_release_settled_b",
      "close_release_base_pace", "close_release_rim_return", "close_release_muted_peer",
      "close_release_split_end", "close_release_split_cancel", "close_release_split_later"};
  constexpr std::array split_boundary_cases{
      "close_master_split_mixed", "close_master_split_frontier", "close_master_split_traversal",
      "close_master_split_route", "close_master_split_retire", "close_master_split_silent_prefix"};
  const auto listed = [&](const auto &cases) {
    return std::find(cases.begin(), cases.end(), test) != cases.end();
  };
  const bool release = listed(release_cases), split_boundary = listed(split_boundary_cases);
  if ((test.rfind("close_release_", 0) == 0 && !release) ||
      (test.rfind("close_master_split_", 0) == 0 && !split_boundary &&
          test != "close_master_split_a" && test != "close_master_split_b")) {
    std::fprintf(stderr, "unknown mixer transport case: %s\n", test.c_str());
    return 2;
  }
  std::string dir = std::string(argv[1]) + "/host-mixer-XXXXXX";
  assert(mkdtemp(dir.data()));
  const std::array<std::string, 2> paths{dir + "/a.wav", dir + "/b.wav"};
  const auto length = test == "close_master_window" ? long_extent : extent;
  wav(paths[a], a, rate, false, length);
  wav(paths[b], b, (test == "neutral" || test == "close_race") ? rate / 2 : rate, test == "close_master_silence", length);
  bool passed = true;
  if (test == "crossfader") crossfader(paths);
  else if (test == "strips") strips(paths);
  else if (test == "custody") custody(paths);
  else if (test == "neutral") neutral(paths);
  else if (test == "close_race") close_race(paths);
  else if (test == "close_master_a") close_master_end(paths, a);
  else if (test == "close_master_b") close_master_end(paths, b);
  else if (test == "close_master_split_a") close_master_end(paths, a, true);
  else if (test == "close_master_split_b") close_master_end(paths, b, true);
  else if (split_boundary) passed = close_master_split_boundary(paths, test);
  else if (test == "close_master_frontiers") close_master_frontiers(paths);
  else if (test == "close_master_assignments") close_master_assignments(paths);
  else if (test == "close_master_silence") close_master_silence(paths);
  else if (test == "close_master_scratch") close_master_scratch(paths);
  else if (release) passed = close_release(paths, test);
  else if (test == "close_master_window") close_master_window(paths);
  else if (test == "close_custody") close_custody(paths);
  else assert(false);
  assert(unlink(paths[a].c_str()) == 0 && unlink(paths[b].c_str()) == 0 && rmdir(dir.c_str()) == 0);
  return passed ? 0 : 1; // A route-only RED, after every PCM, cursor and ACK assertion passed.
}
