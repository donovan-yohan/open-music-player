#include "soundq_transport_device.h"
#include "soundq_deck_mixer.hpp"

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
#include <vector>

extern "C" {
int32_t sq_ffi_test_callback(uint32_t);
float sq_ffi_test_sample(uint32_t);
uint32_t sq_ffi_test_calls(uint32_t);
int32_t sq_ffi_test_hold_signed(uint32_t, unsigned);
int32_t sq_ffi_test_step_signed_split();
uint32_t sq_ffi_test_block();
uint32_t sq_ffi_test_output_frames();
int32_t sq_ffi_test_wait_signed_close_gate();
void sq_ffi_test_finish_block();
void sq_ffi_test_finish_during_wet_query();
uint64_t sq_ffi_test_wet_selected_end(sq_transport_device *);
int32_t sq_ffi_test_pause_signed();
int32_t sq_ffi_test_signed_after_ack();
int32_t sq_ffi_test_route(uint32_t, uint32_t, bool, bool, bool, bool);
int32_t sq_ffi_test_route_nominal_rate(double);
int32_t sq_ffi_test_interleaved(uint32_t, uint32_t, uint32_t);
float sq_ffi_test_raw_sample(uint32_t);
void sq_ffi_test_next_cue_epoch(uint64_t);
int32_t sq_ffi_test_fail(int32_t, int32_t);
int32_t sq_ffi_test_set_result(uint32_t, int32_t, int32_t);
}

namespace {
constexpr uint32_t a = SQ_TRANSPORT_SLOT_A, b = SQ_TRANSPORT_SLOT_B;
constexpr uint32_t filter = SQ_TRANSPORT_MIXER_FILTER, fader = SQ_TRANSPORT_MIXER_FADER;
constexpr uint32_t cross = SQ_TRANSPORT_MIXER_CROSSFADER, bypass = SQ_TRANSPORT_MIXER_CROSSFADER_BYPASS;
constexpr uint32_t pfl = SQ_TRANSPORT_MIXER_PFL;
// Pin the wire independently so these exact fixture bytes can run on the
// predecessor, which does not name the positive discriminants in its header.
constexpr uint32_t a_only = 2, b_only = 3;
constexpr uint32_t unavailable = SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER;
constexpr char explicit_uid[] = "fixture:flx4";
constexpr float sentinel = 123.25f;
constexpr uint32_t rate = 48000, block = 240, ramp = 480, extent = 16000;
constexpr uint32_t long_extent = 6 * SQ_TRANSPORT_FILE_PAGE_FRAMES;
constexpr uint64_t owner = 351;
constexpr std::array<uint64_t, 2> ids{702, 403};
constexpr double center = 1.;
using Snapshot = sq_transport_snapshot_v2;
using Command = sq_transport_mixer_command_v1;
using Receipt = sq_transport_mixer_receipt_v1;
using Key = sq_transport_mixer_assignment_v1;

int sample16(uint32_t slot, uint32_t frame, unsigned ch) {
  constexpr int wave[] = {0, 1, 0, -1};
  if (slot == a) return ch == 0 ? 8000 * wave[frame % 4] : 4096;
  return ch == 0 ? -6144 : 6000 * wave[(frame + 1) % 4];
}
constexpr uint32_t headroom_period = rate / 500;
constexpr double tau = 6.28318530717958647692;
int headroom_tone(uint32_t frame, unsigned ch) {
  const auto phase = tau * (frame % headroom_period) / headroom_period;
  return static_cast<int>(std::lround((ch == 0 ? 22528 : -10240) * std::sin(phase)));
}
void little(FILE *file, uint32_t bits, unsigned bytes) {
  for (unsigned n = 0; n < bytes; ++n) assert(fputc((bits >> (8 * n)) & 255, file) != EOF);
}
void wav(const std::string &path, uint32_t slot, uint32_t hz, bool silent = false,
    uint32_t length = extent, uint32_t leading_silence = 0, bool oppose_a = false,
    const std::array<int, 2> *fixed = nullptr, bool bright_overlap = false) {
  auto *file = fopen(path.c_str(), "wb"); assert(file);
  assert(fwrite("RIFF", 1, 4, file) == 4); little(file, 36 + 4 * length, 4);
  assert(fwrite("WAVEfmt ", 1, 8, file) == 8); little(file, 16, 4);
  little(file, 1, 2); little(file, 2, 2); little(file, hz, 4); little(file, hz * 4, 4);
  little(file, 4, 2); little(file, 16, 2);
  assert(fwrite("data", 1, 4, file) == 4); little(file, 4 * length, 4);
  for (uint32_t frame = 0; frame < length; ++frame)
    for (unsigned ch = 0; ch < 2; ++ch) {
      const int sample = bright_overlap ? headroom_tone(frame + (slot == b), ch) :
        fixed ? (*fixed)[ch] : oppose_a ? -sample16(a, frame, ch) : sample16(slot, frame, ch);
      little(file, silent || frame < leading_silence ? 0 : static_cast<uint16_t>(sample), 2);
    }
  assert(fclose(file) == 0);
}
float tap(uint32_t slot, double frame, unsigned ch, uint32_t length) {
  const auto i = static_cast<uint32_t>(frame);
  assert(i + 1 < length);
  const auto x = sample16(slot, i, ch) / 32768.;
  const auto y = sample16(slot, i + 1, ch) / 32768.;
  return static_cast<float>(x + (y - x) * (frame - i));
}

struct Played {
  using Event = sq_transport_master_contribution_v1;
  using Reader = sq_transport_master_reader_v1;
  decltype(&sq_transport_master_reader_open_v1) open = nullptr;
  decltype(&sq_transport_master_reader_next_v1) next = nullptr;
  decltype(&sq_transport_master_reader_release_v1) release = nullptr;
  Reader *reader = nullptr;
  uint64_t epoch = 0;
  bool compare_predecessor = false;

  void bind(sq_transport_device *host, uint64_t stream_epoch) {
    Dl_info info{};
    assert(dladdr(dlsym(RTLD_DEFAULT, "sq_transport_create"), &info) != 0);
    printf("loaded %s\n", info.dli_fname);
    open = reinterpret_cast<decltype(open)>(dlsym(RTLD_DEFAULT, "sq_transport_master_reader_open_v1"));
    next = reinterpret_cast<decltype(next)>(dlsym(RTLD_DEFAULT, "sq_transport_master_reader_next_v1"));
    release = reinterpret_cast<decltype(release)>(dlsym(RTLD_DEFAULT, "sq_transport_master_reader_release_v1"));
    assert((open && next && release) || (!open && !next && !release));
    epoch = stream_epoch;
    if (!open) {
      assert(compare_predecessor && "candidate fixture requires the Played reader ABI");
      return;
    }
    assert(open(host, owner + 1, epoch, &reader) == SQ_TRANSPORT_WRONG_OWNER && !reader);
    assert(open(host, owner, epoch + 1, &reader) == SQ_TRANSPORT_STALE_EPOCH && !reader);
    assert(open(host, owner, epoch, &reader) == SQ_TRANSPORT_OK && reader);
    Reader *second = nullptr;
    assert(open(host, owner, epoch, &second) == SQ_TRANSPORT_BAD_STATE && !second);
  }
  ~Played() {
    if (reader) assert(release(&reader, owner) == SQ_TRANSPORT_OK && !reader);
  }
  Event read(sq_transport_result want = SQ_TRANSPORT_OK) {
    Event out{};
    if (reader) assert(next(reader, owner, epoch, &out) == want);
    else assert(compare_predecessor && !open && want == SQ_TRANSPORT_OK);
    return out;
  }
  void empty(sq_transport_result want = SQ_TRANSPORT_OK) {
    const Event zero{};
    const auto out = read(want);
    assert(std::memcmp(&out, &zero, sizeof out) == 0);
  }
  bool expect(uint32_t slot, uint64_t gen, uint64_t assignment, uint64_t traversal,
      uint64_t frontier, uint64_t frame) {
    if (reader) {
      Event out{1, 2, 3, 4, 5, 6, 7, 8, 9};
      const Event zero{};
      assert(next(reader, owner + 1, epoch, &out) == SQ_TRANSPORT_WRONG_OWNER);
      assert(std::memcmp(&out, &zero, sizeof out) == 0);
      assert(next(reader, owner, epoch + 1, &out) == SQ_TRANSPORT_STALE_EPOCH);
      assert(std::memcmp(&out, &zero, sizeof out) == 0);
    }
    const auto out = read();
    printf("Played: epoch=%" PRIu64 " slot=%u source=%" PRIu64 " gen=%" PRIu64 " load=%" PRIu64
        " traversal=%" PRIu64 " frontier=%" PRIu64 " frame=%" PRIu64 "\n",
        out.output_stream_epoch, out.slot, out.source_id, out.generation, out.assignment_sequence,
        out.traversal_revision, out.structural_sequence, out.output_frame);
    if (!out.source_id) {
      printf("RED: exact returned PCM but no receipt for slot=%u gen=%" PRIu64 " frame=%" PRIu64 "\n", slot, gen, frame);
      return false;
    }
    assert(out.output_stream_epoch == epoch && out.source_id == ids[slot] && out.generation == gen);
    assert(out.assignment_sequence == assignment && out.traversal_revision == traversal &&
        out.structural_sequence == frontier && out.output_frame == frame && out.slot == slot && !out.reserved);
    return true;
  }
};

struct Fixture {
  const std::array<std::string, 2> paths;
  const std::array<uint32_t, 2> rates;
  const std::array<double, 2> speeds;
  const uint32_t width;
  std::array<uint64_t, 2> generations{5, 8};
  std::array<double, 2> cursors{};
  std::array<bool, 2> playing{};
  bool silent_a = false, silent_b = false;
  uint32_t length = extent;
  sq_transport_device *host = nullptr;
  uint64_t epoch = 0, rendered = 0, last = 0;

  Fixture(const std::array<std::string, 2> &files, uint32_t b_rate = rate,
      std::array<double, 2> base = {1, 1}, bool phones = false, uint32_t limit = block,
      Played *played = nullptr)
      : paths(files), rates{rate, b_rate}, speeds(base), width(phones ? 4 : 2) {
    assert(sq_transport_create(owner, rate, limit, &host) == SQ_TRANSPORT_OK);
    epoch = poll().slots[a].transport.output_stream_epoch;
    assert(epoch != 0);
    if (played) played->bind(host, epoch);
    if (phones) {
      route(SQ_TRANSPORT_ROUTE_NONE);
      assert(sq_ffi_test_route(1, 4, true, true, true, true) == 0);
      assert(sq_transport_open_headphones_v1(host, owner, explicit_uid) == SQ_TRANSPORT_OK);
      route(SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34);
    } else {
      assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
      route(SQ_TRANSPORT_ROUTE_STEREO);
    }
  }
  void start() { assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK); }
  ~Fixture() { if (host) assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host); }
  void route(uint32_t layout) {
    sq_transport_route_state_v1 out{99, 99, 99};
    assert(sq_transport_route_read_v1(host, owner, &out) == SQ_TRANSPORT_OK);
    assert(out.layout == layout && out.reserved == 0 && out.output_stream_epoch == (layout ? epoch : 0));
  }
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
  uint64_t blend(const Command &c, sq_transport_result want = SQ_TRANSPORT_OK) {
    using Submit = decltype(&sq_transport_mixer_pfl_blend_submit_v1);
    const auto write = reinterpret_cast<Submit>(dlsym(RTLD_DEFAULT, "sq_transport_mixer_pfl_blend_submit_v1"));
    assert(write);
    uint64_t seq = UINT64_MAX;
    const auto got = write(host, owner, &c, &seq);
    return admit(got, want, seq);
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
        const double va = playing[a] && !silent_a ? tap(a, cursors[a], ch, length) : 0;
        const double vb = playing[b] && !silent_b ? tap(b, cursors[b], ch, length) : 0;
        const float actual = width == 2 ? sq_ffi_test_sample(2 * i + ch) : sq_ffi_test_raw_sample(4 * i + ch);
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
  void callback(uint32_t n) {
    if (width == 2) assert(sq_ffi_test_callback(n) == 0);
    else {
      assert(sq_ffi_test_interleaved(n, 4, 4 * n + 4) == 0);
      for (uint32_t i = 4 * n; i < 4 * n + 8; ++i) exact(sq_ffi_test_raw_sample(i), sentinel);
    }
  }
  void pfl_samples(uint32_t n, double ga, double gb, bool ca, bool cb) {
    assert(width == 4);
    samples(n, [&](uint32_t i, unsigned ch, double va, double vb, float actual) {
      exact(actual, 0.0 + ga * va + gb * vb); // summing into silence gives positive zero on mute
      exact(sq_ffi_test_raw_sample(4 * i + ch + 2), (ca ? va : 0) + (cb ? vb : 0));
    });
  }
  void phones(uint32_t n, double ga, double gb, bool ca, bool cb) {
    callback(n); pfl_samples(n, ga, gb, ca, cb);
  }
  void render(uint32_t n, double gain_a = 1, double gain_b = 1, std::vector<float> *dump = nullptr) {
    callback(n); exact_samples(n, gain_a, gain_b, dump);
  }
  void advance_ramp() {
    for (unsigned i = 0; i < ramp / block; ++i) {
      callback(block); samples(block, [](auto, auto, auto, auto, auto) {});
    }
  }
  uint64_t ready(uint32_t slot, double gain_a = 1, double gain_b = 1) {
    const auto seq = commit(slot);
    render(1, gain_a, gain_b);
    const auto p = poll().slots[slot];
    assert(p.file.phase == SQ_TRANSPORT_FILE_READY && p.transport.completed_structural_sequence == seq);
    assert(!p.transport.playing && p.transport.source_frame == 0);
    cursors[slot] = 0;
    return seq;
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

sq_transport_wet_scope_v1 wet_scope(Fixture &f, uint64_t bind_a, uint64_t bind_b = 0) {
  const auto s = f.poll();
  sq_transport_wet_scope_v1 key{f.epoch, f.last, {}};
  for (uint32_t slot : {a, b}) {
    const auto &d = s.slots[slot];
    key.slots[slot] = {d.transport.source_id, d.transport.generation, d.file.assignment_sequence,
                      d.transport.traversal_revision, slot == a ? bind_a : bind_b};
  }
  return key;
}
uint64_t enable(Fixture &f, const sq_transport_wet_scope_v1 &key, sq_transport_result want = SQ_TRANSPORT_OK) {
  uint64_t token = UINT64_MAX;
  assert(sq_transport_wet_enable_v1(f.host, owner, &key, &token) == want);
  assert(token == (want == SQ_TRANSPORT_OK ? key.structural_sequence : 0));
  return token;
}

void signed_stem_windows(const std::array<std::string, 2> &paths) {
  constexpr uint32_t a_frames = 1100, b_frames = 4096, refill_start = 900;
  constexpr uint32_t vocals = 0, kick = 3;
  // Independent fixture PCM, kept alive through final drain.
  const auto member = [](uint32_t slot, uint32_t channel, uint32_t frame, uint32_t side, bool refill) {
    if (slot == b && channel == kick) return side ? -.125f : .25f;
    const auto v = static_cast<int>(13 * slot + 7 * channel + (frame % 19) + 3 * side + (refill ? 8 : 1));
    return (side ? -v : v) / 1024.f;
  };
  using Bank = std::array<std::vector<float>, 5>;
  const auto make_bank = [&](uint32_t slot, uint32_t first, uint32_t frames, bool refill = false) {
    Bank bank;
    for (uint32_t c = 0; c < bank.size(); ++c) {
      for (uint32_t i = first; i < first + frames; ++i) {
        bank[c].push_back(member(slot, c, i, 0, refill));
        bank[c].push_back(member(slot, c, i, 1, refill));
      }
    }
    return bank;
  };
  const auto initial_a = make_bank(a, 0, a_frames);
  const auto initial_b = make_bank(b, 0, b_frames);
  const auto refill_a = make_bank(a, refill_start, b_frames, true);
  Fixture f(paths);
  f.setup();
  const auto command = [&](uint32_t slot, uint32_t op, uint64_t token = 0) {
    const auto s = f.poll().slots[slot];
    return sq_transport_stem_command_v1{f.epoch, s.transport.source_id, s.transport.generation,
        s.file.assignment_sequence, s.transport.traversal_revision, token, slot, op, 0, 0, 0, 0, {}, 0};
  };
  const auto submit = [&](const sq_transport_stem_command_v1 &c, sq_transport_result want = SQ_TRANSPORT_OK) {
    uint64_t seq = UINT64_MAX;
    const auto status = sq_transport_stem_submit_v1(f.host, owner, &c, &seq);
    return f.admit(status, want, seq);
  };
  const auto page = [&](sq_transport_stem_command_v1 c, const Bank &bank, uint32_t first) {
    c.source_frames = extent; c.first_frame = first; c.frames = static_cast<uint32_t>(bank[0].size() / 2);
    for (uint32_t role = 0; role < bank.size(); ++role) c.samples[role] = bank[role].data();
    return c;
  };
  const auto stem_outcome = [&](uint64_t seq, uint32_t outcome = SQ_TRANSPORT_MIXER_APPLIED) {
    Receipt r{};
    assert(sq_transport_stem_read_v1(f.host, owner, seq, &r) == SQ_TRANSPORT_OK);
    assert(r.sequence == seq && r.output_stream_epoch == f.epoch && r.result == outcome &&
           r.completed_structural_sequence == f.last && !r.reserved);
  };
  const auto bind_a = page(command(a, SQ_TRANSPORT_STEM_BIND), initial_a, 0);
  auto incomplete = bind_a;
  incomplete.samples[4] = nullptr;
  submit(incomplete, SQ_TRANSPORT_CORE_REJECTED);
  auto stale = bind_a;
  ++stale.assignment;
  submit(stale, SQ_TRANSPORT_STALE_SOURCE);
  f.render(1);
  const auto a_token = submit(bind_a);
  f.render(1); stem_outcome(a_token);
  const auto b_token = submit(page(command(b, SQ_TRANSPORT_STEM_BIND), initial_b, 0));
  f.render(1); stem_outcome(b_token);

  const auto scope = wet_scope(f, a_token, b_token);
  const auto grant = enable(f, scope);

  std::array<double, 2> last_covered{}, first_gap{};
  const auto expect_mix = [&](uint32_t n, bool a_cut, bool b_cut) {
    f.callback(n);
    f.samples(n, [&](uint32_t, uint32_t side, double raw_a, double raw_b, float actual) {
      const auto x = static_cast<uint32_t>(f.cursors[a]), y = static_cast<uint32_t>(f.cursors[b]);
      const auto residual = actual - (raw_a + raw_b);
      if (x + 2 == a_frames) last_covered[side] = residual;
      if (x + 1 == a_frames) first_gap[side] = residual;
      if (x + 1 < a_frames) {
        const auto weight = double(std::min(ramp, a_frames - 1 - x)) / ramp;
        if (a_cut) raw_a -= weight * member(a, vocals, x, side, false);
        if (b_cut) raw_b -= weight * member(b, kick, y, side, false);
      }
      Fixture::exact(actual, raw_a + raw_b);
    });
    f.check_clocks();
  };
  auto cut_a = command(a, SQ_TRANSPORT_STEM_GAIN, a_token);
  cut_a.channel = vocals; cut_a.gain = 0;
  const auto a_gain = submit(cut_a);
  f.advance_ramp(); stem_outcome(a_gain);
  expect_mix(16, true, false);
  auto cut_b = command(b, SQ_TRANSPORT_STEM_GAIN, b_token);
  cut_b.channel = kick; cut_b.gain = 0;
  const auto b_gain = submit(cut_b);
  f.advance_ramp(); stem_outcome(b_gain);
  assert(f.cursors[a] + 1 < a_frames && f.cursors[a] + 160 >= a_frames);
  expect_mix(16, true, true);
  expect_mix(160, true, true); // tapered prefix, then raw A+B in the genuine gap
  expect_mix(8, false, false);
  for (unsigned ch : {0u, 1u}) {
    assert(first_gap[ch] == 0 && std::abs(last_covered[ch]) > 0 && std::abs(last_covered[ch]) < .001);
  }
  printf("last covered master correction L/R %.9g/%.9g; first missing 0/0\n", last_covered[0], last_covered[1]);
  f.outcome(0); // bind and gain also used only the stem lane
  assert(sq_transport_wet_disable_v1(f.host, owner, f.epoch, grant) == SQ_TRANSPORT_OK);

  // Runner has not read the fader yet. A consumed periodic refill, including
  // a refused attempt, must not become the mixer's latest result.
  const auto level = f.submit(f.strip(fader, b, .5)); f.advance_ramp();
  const auto refill = page(command(a, SQ_TRANSPORT_STEM_REFILL, a_token), refill_a, refill_start);
  const auto reloaded = submit(refill);
  assert(sq_ffi_test_hold_signed(19, 3) == 0);
  Receipt pending{};
  assert(sq_transport_stem_read_v1(f.host, owner, reloaded, &pending) == SQ_TRANSPORT_BUSY && !pending.sequence);
  sq_ffi_test_finish_block(); f.exact_samples(19, 1, .5);
  stem_outcome(reloaded); f.outcome(level);
  assert(f.read().completed_structural_sequence == reloaded);
  printf("post-refill frontier %llu; exact fader receipt %llu\n",
         (unsigned long long)reloaded, (unsigned long long)level);
  auto wrong_binding = refill; wrong_binding.binding = b_token;
  const auto refused = submit(wrong_binding);
  f.render(19, 1, .5); stem_outcome(refused, SQ_TRANSPORT_MIXER_REFUSED); f.outcome(level);
  assert(sq_transport_stem_read_v1(f.host, owner, reloaded, &pending) == SQ_TRANSPORT_STALE_SOURCE && !pending.sequence);
  enable(f, wet_scope(f, a_token, b_token), SQ_TRANSPORT_BAD_STATE);
  const auto retired_a = submit(command(a, SQ_TRANSPORT_STEM_RETIRE, a_token));
  f.render(19, 1, .5); stem_outcome(retired_a); f.outcome(level);
  const auto retired_b = submit(command(b, SQ_TRANSPORT_STEM_RETIRE, b_token));
  f.render(19, 1, .5); stem_outcome(retired_b); f.outcome(level);
}

#include "signed_wet_return.hpp"
#include "signed_wet_performance.hpp"
#include "signed_wet_taper.hpp"
#include "signed_music_jumps.hpp"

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

void headroom(const std::array<std::string, 2> &paths) {
  Fixture f(paths, rate, {1, 1}, true);
  f.start(); f.stage(a); f.ready(a); f.stage(b); f.ready(b);
  f.submit(f.pair(.5)); f.advance_ramp();
  f.submit(f.strip(pfl, a, 1)); f.advance_ramp();
  f.submit(f.strip(pfl, b, 1)); f.advance_ramp();
  f.submit(f.strip(fader, b, 0)); f.advance_ramp();
  for (const auto slot : {a, b}) {
    f.control(slot, SQ_TRANSPORT_PLAY); f.playing[slot] = true;
    f.callback(1); f.samples(1, [](auto, auto, auto, auto, auto) {});
  }
  double last_gain = 1;
  double last_left = .875;
  bool shared_attenuation_below_full_scale = false;
  const auto heard = [&](uint32_t n, const auto &gainB, int direction) {
    f.samples(n, [&](uint32_t i, unsigned ch, double, double, float actual) {
      const double bLevel = gainB(i);
      const double sum[] = {.875 + .625 * bLevel, -.25 + .625 * bLevel};
      if (ch == 0) {
        const double gain = actual / sum[0];
        assert(gain >= 2. / 3. - 1e-7 && gain <= 1. + 1e-7 && std::abs(actual) <= 1);
        if (direction > 0) assert(gain <= last_gain + 2e-7);
        if (direction < 0) {
          assert(gain >= last_gain - 2e-7);
          // The known hard-mute endpoint cannot expose a ducked peer one
          // sample before the fader reaches zero.
          assert(std::abs(actual - last_left) < .003);
        }
        if (bLevel == 0) Fixture::exact(actual, .875);
        if (actual < .999 && gain < .999) shared_attenuation_below_full_scale = true;
        last_gain = gain;
        last_left = actual;
      } else {
        assert(std::abs(actual - sum[1] * last_gain) < 6e-8);
        if (bLevel == 0) Fixture::exact(actual, -.25);
      }
      Fixture::exact(sq_ffi_test_raw_sample(4 * i + ch + 2), ch == 0 ? 1.5 : .375);
    });
  };
  f.callback(17); heard(17, [](auto) { return 0.; }, 0); // exact solo/reference
  const auto before = f.last;
  const auto level = f.submit(f.strip(fader, b, 1));
  assert(sq_ffi_test_hold_signed(block, 3) == 0);
  assert(f.poll().slots[b].transport.completed_structural_sequence == before);
  sq_ffi_test_finish_block();
  heard(block, [](auto i) { return (i + 1.) / ramp; }, 1);
  f.outcome(level); // consumed only by the completed block, not the gain destination
  f.callback(block); heard(block, [](auto i) { return (block + i + 1.) / ramp; }, 1);
  f.callback(17); heard(17, [](auto) { return 1.; }, 0);
  Fixture::exact(static_cast<float>(last_left), 1.);
  const auto mute = f.submit(f.strip(fader, b, 0));
  f.callback(block); heard(block, [](auto i) { return 1. - (i + 1.) / ramp; }, -1);
  f.outcome(mute);
  f.callback(block); heard(block, [](auto i) { return 1. - (block + i + 1.) / ramp; }, -1);
  f.callback(17); heard(17, [](auto) { return 0.; }, 0);
  assert(shared_attenuation_below_full_scale);
  f.check_clocks();
  std::puts("peak protection: 480 stereo frames each ramp direction, no dry-endpoint step, exact discrete phones");
}

void headroom_spectrum(const std::array<std::string, 2> &paths) {
  for (const auto slot : {a, b}) wav(paths[slot], slot, rate, false, extent, 0, false, nullptr, true);
  Fixture f(paths, rate, {1, 1}, true);
  f.start(); f.stage(a); f.ready(a); f.stage(b); f.ready(b);
  f.submit(f.strip(pfl, a, 1)); f.advance_ramp();
  f.submit(f.strip(pfl, b, 1)); f.advance_ramp();
  const auto middle = f.submit(f.pair(.5)); f.advance_ramp(); f.outcome(middle);
  for (const auto slot : {a, b}) {
    f.control(slot, SQ_TRANSPORT_PLAY); f.playing[slot] = true;
    f.callback(1); f.samples(1, [](auto, auto, auto, auto, auto) {});
  }
  std::vector<double> settled;
  constexpr uint32_t count = 20 * headroom_period;
  for (uint32_t step = 0; step < 2 * count; step += block) {
    f.callback(block);
    f.samples(block, [&](uint32_t i, unsigned ch, double, double, float actual) {
      const auto raw = (headroom_tone(step + i + 2, ch) * 2) / 32768.;
      Fixture::exact(sq_ffi_test_raw_sample(4 * i + ch + 2), raw);
      assert(std::abs(actual) <= 1);
      if (step >= count && ch == 0) settled.push_back(actual);
    });
  }
  assert(settled.size() == count);
  double total = 0, real = 0, imag = 0;
  for (uint32_t i = 0; i < count; ++i) {
    const auto phase = tau * (i % headroom_period) / headroom_period;
    total += settled[i] * settled[i];
    real += settled[i] * std::cos(phase);
    imag += settled[i] * std::sin(phase);
  }
  const auto signal = 2 * (real * real + imag * imag) / count;
  const auto residual = std::sqrt(std::max(0., total / signal - 1));
  printf("returned PCM16 WAV 500 Hz pair residual %.7f%%, exact discrete phones\n", residual * 100);
  assert(signal > count / 4. && residual < .01);
  f.check_clocks();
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

void stereo_pfl_refused(const std::array<std::string, 2> &paths) {
  // The old entry point is stereo even if a qualified endpoint is selectable.
  assert(sq_ffi_test_route(1, 4, true, true, true, true) == 0);
  Fixture f(paths); f.setup();
  f.submit(f.strip(pfl, a, 1), SQ_TRANSPORT_ROUTE_UNAVAILABLE);
  f.render(19); f.outcome(0); f.check_clocks();
  // Even a misreported four-channel HAL callback on the stereo handle is
  // rejected; none of the purported 3/4 channels become a cue destination.
  assert(sq_ffi_test_interleaved(19, 4, 76) == 2);
  for (uint32_t i = 0; i < 76; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
  Fixture::exact(sq_ffi_test_raw_sample(76), sentinel);
  f.route(SQ_TRANSPORT_ROUTE_NONE); f.check_clocks();
}

void pfl_blend(const std::array<std::string, 2> &paths) {
  constexpr auto blend = SQ_TRANSPORT_MIXER_PFL_BLEND;
  {
    Fixture stereo(paths); stereo.setup();
    stereo.blend(stereo.strip(blend, a, 1), SQ_TRANSPORT_ROUTE_UNAVAILABLE);
    stereo.render(19); stereo.outcome(0); stereo.check_clocks();
  }
  Fixture f(paths, rate, {1, 1}, true);
  const auto half = f.strip(blend, a, .5);
  f.blend(half, SQ_TRANSPORT_BAD_STATE);
  f.setup();
  for (auto legacy : {sq_transport_mixer_submit_v1, sq_transport_mixer_submit_v2,
                      sq_transport_mixer_gain_submit_v1, sq_transport_mixer_entrance_submit_v1}) {
    uint64_t seq = UINT64_MAX;
    assert(legacy(f.host, owner, &half, &seq) == SQ_TRANSPORT_INVALID && !seq);
  }
  f.blend(f.strip(pfl, a, 1), SQ_TRANSPORT_INVALID);
  f.blend(f.strip(blend, b, 1), SQ_TRANSPORT_INVALID);
  auto bad = half; bad.slots[b] = f.key(b); f.blend(bad, SQ_TRANSPORT_INVALID);
  bad = half; ++bad.output_stream_epoch; f.blend(bad, SQ_TRANSPORT_STALE_EPOCH);
  bad = half; ++bad.slots[a].generation; f.blend(bad, SQ_TRANSPORT_STALE_SOURCE);
  for (double value : {-0.1, 1.1, std::numeric_limits<double>::quiet_NaN()})
    f.blend(f.strip(blend, a, value), SQ_TRANSPORT_INVALID);
  f.submit(f.pair(0)); f.advance_ramp();
  const auto on = f.submit(f.strip(pfl, b, 1)); f.phones(7, 1, 0, false, true);
  const auto seq = f.blend(half);
  f.blend(half, SQ_TRANSPORT_BUSY);
  assert(sq_ffi_test_hold_signed(32, 3) == 0);
  f.outcome(on);
  sq_ffi_test_finish_block();
  const auto check = [&](uint32_t n, double start, double target, bool both, bool held = false) {
    if (!held) f.callback(n);
    f.samples(n, [&](uint32_t i, unsigned ch, double va, double vb, float main) {
      const double x = start + (target - start) * std::min(i + 1, 128u) / 128;
      Fixture::exact(main, va);
      const float sum = static_cast<float>(both ? va + vb : vb);
      Fixture::exact(sq_ffi_test_raw_sample(4*i + 2 + ch), (1 - x)*sum + x*main);
    });
    f.check_clocks();
  };
  check(32, 0, .5, false, true); f.outcome(seq);
  // Retarget mid-ramp, including the tail of a split device callback.
  f.blend(f.strip(blend, a, 1)); check(block + 1, .125, 1, false);
  f.submit(f.strip(pfl, a, 1)); check(19, 1, 1, true);
  f.blend(half); check(block + 1, 1, .5, true);
  f.blend(f.strip(blend, a, 0)); check(block + 1, .5, 0, true);
  f.phones(11, 1, 0, true, true);
  f.blend(half); check(128, 0, .5, true);
  const auto refused = f.blend(f.strip(blend, a, 1));
  sq_ffi_test_next_cue_epoch(f.epoch + 1);
  f.phones(17, 1, 1, false, false); f.outcome(refused, SQ_TRANSPORT_MIXER_REFUSED);
  f.phones(17, 1, 1, false, false); f.check_clocks();
  f.blend(f.strip(blend, a, 1)); f.render(128);
  f.phones(17, 1, 1, true, true); // No taps selected; listening to master only.
  uint64_t detach = 0;
  const auto result = sq_transport_detach_v2(f.host, owner, a, ids[a], f.generations[a], &detach);
  f.admit(result, SQ_TRANSPORT_OK, detach);
  f.playing[a] = false;
  f.phones(17, 0, 1, false, false); f.wait(a, SQ_TRANSPORT_FILE_DRAINED);
  ++f.generations[a]; f.stage(a); f.ready(a, 0, 1); f.play(a);
  f.blend(half, SQ_TRANSPORT_STALE_SOURCE);
  f.phones(17, 1, 1, false, false); f.check_clocks();
  f.blend(f.strip(blend, a, 1));
  assert(sq_ffi_test_hold_signed(19, 2) == 0);
  assert(sq_ffi_test_fail(SQ_DEVICE_DISCONNECTED, -50) == 0);
  f.blend(f.strip(blend, a, .25), SQ_TRANSPORT_ROUTE_UNAVAILABLE);
  sq_ffi_test_finish_block();
  for (uint32_t i = 0; i < 76; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
  puts("PFL blend: split PCM, two selected taps, ramp retarget, exact ACK, route reset and stereo refusal");
}

void pfl_blend_peak(const std::array<std::string, 2> &paths) {
  Fixture f(paths, rate, {1, 1}, true);
  f.start(); f.stage(a); f.ready(a);
  // Set the monitor before B is loaded. Loading a peer is not a reset.
  const auto seq = f.blend(f.strip(SQ_TRANSPORT_MIXER_PFL_BLEND, a, .5));
  f.render(128); f.outcome(seq);
  f.stage(b); f.ready(b);
  for (const auto slot : {a, b}) {
    f.submit(f.strip(pfl, slot, 1)); f.render(1);
  }
  for (const auto slot : {a, b}) {
    f.control(slot, SQ_TRANSPORT_PLAY); f.playing[slot] = true;
    f.callback(1); f.samples(1, [](auto, auto, auto, auto, auto) {});
  }
  f.callback(block + 1);
  f.samples(block + 1, [](uint32_t i, unsigned ch, double, double, float main) {
    // Unity PFL sums to (1.5, .375). Only the master has linked protection.
    const double master = ch == 0 ? 1. : .25;
    Fixture::exact(main, master);
    Fixture::exact(sq_ffi_test_raw_sample(4*i + ch + 2), ch == 0 ? 1.25 : .3125);
  });
  f.check_clocks();
}

void pfl_blend_meters(const std::array<std::string, 2> &paths) {
  Fixture f(paths, rate, {1, 1}, true, 17);
  f.start(); f.stage(a); f.ready(a); f.stage(b); f.ready(b);
  f.submit(f.strip(fader, b, 0)); f.advance_ramp();
  for (auto slot : {a, b}) {
    f.submit(f.strip(pfl, slot, 1)); f.callback(1);
    f.control(slot, SQ_TRANSPORT_PLAY); f.callback(1);
  }
  auto read = [&] {
    sq_transport_meters_v1 m{};
    assert(sq_transport_read_meters_v1(f.host, owner, &m) == SQ_TRANSPORT_OK);
    assert(m.output_stream_epoch == f.epoch && m.structural_sequence == f.last &&
           m.rendered_frames == f.poll().slots[a].transport.rendered_frames);
    return m;
  };
  // Both cue taps are live. The muted B must not light a meter even when
  // phones exceed full scale throughout a split 128-frame blend ramp.
  const auto seq = f.blend(f.strip(SQ_TRANSPORT_MIXER_PFL_BLEND, a, .5));
  f.callback(129); f.outcome(seq);
  for (unsigned i = 0; i < 129; ++i) {
    const double x = std::min(i + 1, 128u) / 256.;
    Fixture::exact(sq_ffi_test_raw_sample(4*i), .875);
    Fixture::exact(sq_ffi_test_raw_sample(4*i+1), -.25);
    Fixture::exact(sq_ffi_test_raw_sample(4*i+2), (1-x)*1.5 + x*.875);
    Fixture::exact(sq_ffi_test_raw_sample(4*i+3), (1-x)*.375 - x*.25);
  }
  auto m = read();
  assert(m.a.left == .875 && m.a.right == .25 && !m.a.clip_mask);
  assert(!m.b.left && !m.b.right && !m.b.display_left && !m.b.display_right && !m.b.clip_mask);
  assert(m.master.left == .875 && m.master.right == .25 && !m.master.clip_mask);
  f.submit(f.strip(fader, b, 1)); f.advance_ramp(); f.callback(31);
  m = read();
  assert(m.a.left == .875 && m.a.right == .25 && m.b.left == .625 && m.b.right == .625);
  assert(m.master.left == 1 && m.master.right == .25 && m.master.clip_mask == 1);
  Fixture::exact(sq_ffi_test_raw_sample(2), 1.25);
  Fixture::exact(sq_ffi_test_raw_sample(3), .3125);
  f.control(b, SQ_TRANSPORT_PAUSE); f.callback(1);
  f.control(a, SQ_TRANSPORT_PAUSE);
  for (unsigned left = rate / 2 - 2; left;) {
    const auto n = std::min(left, block);
    f.callback(n); left -= n;
  }
  m = read();
  assert(!m.master.left && !m.master.display_left && m.master.clip_mask == 1);
  f.callback(1); assert(!read().master.clip_mask);
  puts("PASS 128-frame split blend, over-range PFL excluded, protected master, 500 ms clip expiry");
}

void pfl_exact(const std::array<std::string, 2> &paths) {
  Fixture f(paths, rate, {1, 1}, true);
  f.submit(f.strip(pfl, a, 1), SQ_TRANSPORT_BAD_STATE);
  f.callback(7); // opened/paused, no Engine invocation yet
  for (uint32_t i = 0; i < 28; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
  f.check_clocks(); f.setup();
  f.phones(19, 1, 1, false, false);
  const auto ca = f.submit(f.strip(pfl, a, 1));
  f.outcome(0);
  f.submit(f.strip(pfl, b, 1), SQ_TRANSPORT_BUSY);
  f.phones(256, 1, 1, true, false); // one endpoint callback, 240 + 16 bounded Engine frames
  f.outcome(ca); f.check_clocks();

  const auto cb = f.submit(f.strip(pfl, b, 1));
  f.phones(23, 1, 1, true, true); f.outcome(cb);
  f.submit(f.strip(fader, a, 0)); f.advance_ramp();
  f.phones(41, 0, 1, true, true); // channel A mute affects master only
  f.submit(f.strip(fader, a, .5)); f.advance_ramp();
  f.phones(17, .5, 1, true, true);
  f.submit(f.pair(0)); f.advance_ramp();
  f.phones(29, .5, 0, true, true); // crossfader excludes B from master only
  f.submit(f.strip(fader, a, 0)); f.advance_ramp();
  f.phones(31, 0, 0, true, true); // both inaudible on master, both present on phones
  const auto oa = f.submit(f.strip(pfl, a, 0));
  f.phones(5, 0, 0, false, true); f.outcome(oa);
  const auto ob = f.submit(f.strip(pfl, b, 0));
  f.phones(5, 0, 0, false, false); f.outcome(ob);
  f.check_clocks();
  assert(sq_ffi_test_calls(0) == 1 && sq_ffi_test_calls(1) == 1);
  puts("PFL exact: independent L/R pairs, both speakers muted, crossfader, fader, OFF, 256-frame callback plus tail");
}

using Stereo = std::array<float, 2>;

void gain_wav(const std::string &path, const Stereo &pcm) {
  auto *file = fopen(path.c_str(), "wb"); assert(file);
  assert(fwrite("RIFF", 1, 4, file) == 4); little(file, 36 + 8 * extent, 4);
  assert(fwrite("WAVEfmt ", 1, 8, file) == 8); little(file, 16, 4);
  little(file, 3, 2); little(file, 2, 2); little(file, rate, 4); little(file, rate * 8, 4);
  little(file, 8, 2); little(file, 32, 2);
  assert(fwrite("data", 1, 4, file) == 4); little(file, 8 * extent, 4);
  for (uint32_t i = 0; i < extent; ++i) for (float x : pcm) {
    uint32_t bits; std::memcpy(&bits, &x, sizeof bits); little(file, bits, 4);
  }
  assert(fclose(file) == 0);
}

void meter_hold(const std::array<std::string, 2> &paths) {
  constexpr auto split = block + 1;
  for (const auto slot : {a, b}) {
    const bool phones = slot == b;
    const Stereo pcm = phones ? Stereo{.25f, -1.25f} : Stereo{-1.25f, .25f};
    const uint64_t clip_bit = phones ? 2 : 1;
    gain_wav(paths[slot], pcm);
    Fixture f(paths, rate, {1, 1}, phones);
    f.start(); f.stage(slot); f.ready(slot);
    const auto read = [&] {
      sq_transport_meters_v1 m{};
      assert(sq_transport_read_meters_v1(f.host, owner, &m) == SQ_TRANSPORT_OK);
      assert(m.output_stream_epoch == f.epoch && m.structural_sequence == f.last &&
             m.rendered_frames == f.poll().slots[slot].transport.rendered_frames);
      return m;
    };
    const auto busy = [&] {
      sq_transport_meters_v1 m{};
      m.rendered_frames = 1;
      assert(sq_transport_read_meters_v1(f.host, owner, &m) == SQ_TRANSPORT_BUSY && !m.rendered_frames);
    };
    const auto clip = [&] {
      f.control(slot, SQ_TRANSPORT_PLAY); f.callback(1);
      const auto m = read();
      for (auto p : {slot == a ? m.a : m.b, m.master}) {
        assert(p.left == std::abs(pcm[0]) && p.right == std::abs(pcm[1]));
        assert(p.clip_mask == clip_bit);
      }
      return m.rendered_frames;
    };
    const auto quiet = [&](double left, double right, uint64_t mask) {
      const auto m = read();
      for (auto p : {slot == a ? m.a : m.b, m.master}) {
        assert(!p.left && !p.right);
        if (p.clip_mask != mask)
          fprintf(stderr, "frame=%" PRIu64 " slot=%u clip=%" PRIu64 " expected=%" PRIu64 " display=%.6f/%.6f\n",
                  m.rendered_frames, slot, p.clip_mask, mask, p.display_left, p.display_right);
        assert(p.clip_mask == mask);
        assert(std::abs(p.display_left - left) < 1e-12 && std::abs(p.display_right - right) < 1e-12);
      }
    };

    // A first clip confined to an unmeterable tail cannot light a fresh lamp.
    assert(sq_ffi_test_hold_signed(split, 1) == 0);
    f.control(slot, SQ_TRANSPORT_PLAY); sq_ffi_test_finish_block();
    for (unsigned ch = 0; ch < 2; ++ch)
      Fixture::exact(sq_ffi_test_raw_sample(f.width * block + ch), pcm[ch]);
    busy();
    f.control(slot, SQ_TRANSPORT_PAUSE); f.callback(1); quiet(0, 0, 0);

    const auto start = clip();
    // A is quiet across the split. B still clips, but a rejected return
    // must neither refresh the hold nor attack the display envelope.
    if (!phones) { f.control(slot, SQ_TRANSPORT_PAUSE); f.callback(1); }
    const auto before = read();
    assert(sq_ffi_test_hold_signed(split, 3) == 0); // first pull published, before its ACK
    const auto seq = f.submit(f.strip(fader, slot, 1));
    assert(sq_ffi_test_step_signed_split() == 0);
    const auto prefix = f.poll().slots[slot].transport;
    assert(prefix.rendered_frames == before.rendered_frames + block &&
           prefix.completed_structural_sequence == before.structural_sequence);
    sq_ffi_test_finish_block(); f.outcome(seq);
    for (unsigned i = 0; i < split; ++i) for (unsigned ch = 0; ch < f.width; ++ch)
      Fixture::exact(sq_ffi_test_raw_sample(f.width * i + ch), phones && ch < 2 ? pcm[ch] : 0);
    busy();
    if (phones) f.control(slot, SQ_TRANSPORT_PAUSE);
    f.callback(1);
    const auto elapsed = split + (phones ? 1 : 2);
    assert(read().rendered_frames == start + elapsed);
    const double decay = elapsed / 14400.; // 300 ms at 48 kHz
    quiet((phones ? .25 : 1.) - decay, (phones ? 1. : .25) - decay, clip_bit);
    for (unsigned left = rate / 2 - 1 - elapsed; left;) {
      const auto n = std::min(left, block);
      f.callback(n); left -= n;
    }
    assert(read().rendered_frames == start + 23999);
    quiet(0, 0, clip_bit);
    f.callback(1); assert(read().rendered_frames == start + 24000); quiet(0, 0, 0);

    clip();
    if (phones) {
      sq_ffi_test_next_cue_epoch(f.epoch + 1); // only the first pull leaves this output
      f.callback(split); busy();
      f.control(slot, SQ_TRANSPORT_PAUSE); f.callback(1);
    } else {
      assert(sq_ffi_test_hold_signed(split, 1) == 0);
      uint64_t detach = 0;
      const auto result = sq_transport_detach_v2(f.host, owner, slot, ids[slot], f.generations[slot], &detach);
      f.admit(result, SQ_TRANSPORT_OK, detach);
      sq_ffi_test_finish_block(); busy(); f.wait(slot, SQ_TRANSPORT_FILE_DRAINED);
      f.callback(1); quiet(0, 0, 0);
      ++f.generations[slot]; f.stage(slot); f.ready(slot);
    }
    quiet(0, 0, 0);
  }
  puts("PASS split mixer ACK, BUSY, release, 500 ms hold, assignment and output reset");
}

void meters(const std::array<std::string, 2> &paths) {
  for (bool phones : {false, true}) {
    Fixture f(paths, rate, {1, 1}, phones);
    sq_transport_meters_v1 m{};
    auto read = [&] {
      assert(sq_transport_read_meters_v1(f.host, owner, &m) == SQ_TRANSPORT_OK);
      assert(m.output_stream_epoch == f.epoch && m.rendered_frames == f.rendered && m.structural_sequence == f.last);
    };
    f.start(); f.stage(a); f.ready(a); read();
    assert(!m.master.left && !m.master.right && !m.a.left && !m.b.right);
    f.play(a); f.stage(b); f.ready(b); f.play(b);
    if (phones) f.submit(f.strip(pfl, b, 1));
    f.callback(241); // the last pull alone cannot account for both peaks
    double expected[3][2]{};
    f.samples(241, [&](unsigned, unsigned ch, double av, double bv, float actual) {
      Fixture::exact(actual, av + bv);
      for (unsigned i = 0; i < 3; ++i) {
        const double values[] = {av, bv, actual};
        expected[i][ch] = std::max(expected[i][ch], std::abs(values[i]));
      }
    });
    read();
    unsigned bus = 0;
    for (auto p : {m.a, m.b, m.master}) {
      assert(p.left == expected[bus][0] && p.right == expected[bus][1]);
      ++bus;
    }
    assert(sq_transport_read_meters_v1(f.host, owner + 1, &m) == SQ_TRANSPORT_WRONG_OWNER && !m.rendered_frames);
    f.submit(f.pair(0)); f.advance_ramp();
    if (phones) f.phones(31, 1, 0, false, true); else f.render(31, 1, 0);
    read();
    assert(m.a.left > 0 && !m.b.left && !m.b.right && m.master.right == m.a.right);
    f.submit(f.strip(fader, a, 0)); f.advance_ramp();
    if (phones) f.phones(31, 0, 0, false, true);
    else {
      f.callback(31);
      f.samples(31, [](auto, auto, auto, auto, float value) { Fixture::exact(value, 0); });
    }
    read();
    assert(!m.a.left && !m.a.right && !m.master.left && !m.master.right);
    uint64_t seq = 0;
    const auto result = sq_transport_detach_v2(f.host, owner, b, ids[b], f.generations[b], &seq);
    f.admit(result, SQ_TRANSPORT_OK, seq);
    assert(sq_transport_read_meters_v1(f.host, owner, &m) == SQ_TRANSPORT_BUSY && !m.rendered_frames);
    f.playing[b] = false;
    f.render(1, 0, 0); f.wait(b, SQ_TRANSPORT_FILE_DRAINED);
    ++f.generations[b]; f.stage(b); f.ready(b, 0, 0); read();
    assert(!m.b.display_left && !m.b.display_right && !m.master.display_left);
  }
  gain_wav(paths[a], {1.25f, -.25f}); gain_wav(paths[b], {-.75f, -.5f});
  Fixture f(paths);
  f.start(); f.stage(a); f.ready(a);
  f.control(a, SQ_TRANSPORT_PLAY); f.callback(16);
  sq_transport_meters_v1 m{};
  auto read = [&] { assert(sq_transport_read_meters_v1(f.host, owner, &m) == SQ_TRANSPORT_OK); };
  read();
  assert(m.master.left == 1.25 && m.master.right == .25 && m.master.clip_mask == 1 && m.a.clip_mask == 1);
  f.stage(b); f.commit(b); f.callback(1); f.control(b, SQ_TRANSPORT_PLAY); f.callback(16); read();
  assert(m.a.left == 1.25 && m.b.left == .75 && m.master.left == .5 && m.master.right == .75);
  Fixture::exact(sq_ffi_test_sample(0), .5); Fixture::exact(sq_ffi_test_sample(1), -.75);
  f.control(a, SQ_TRANSPORT_PAUSE); f.callback(16); read();
  assert(!m.a.left && m.a.clip_mask && m.a.display_left > 0);
  for (unsigned i = 0; i < 150; ++i) f.callback(block);
  read();
  assert(!m.a.clip_mask && !m.a.display_left && !m.master.clip_mask && !m.master.display_left);
  puts("PASS whole-return stereo summands, master cancellation, silent PFL isolation, retirement, clip and release");
}

bool strip_gain(const std::array<std::string, 2> &paths) {
  constexpr uint32_t gain = 6; // same fixture compiles against installed v1/v2 headers
  using Submit = decltype(&sq_transport_mixer_submit_v1);
  const auto write_gain = reinterpret_cast<Submit>(dlsym(RTLD_DEFAULT, "sq_transport_mixer_gain_submit_v1"));
  Dl_info image{};
  assert(dladdr(dlsym(RTLD_DEFAULT, "sq_transport_mixer_submit_v2"), &image));
  printf("loaded %s\n", image.dli_fname);
  constexpr float limit = std::numeric_limits<float>::max();
  constexpr std::array<Stereo, 2> input{{{.375f, -.3125f}, {-.3125f, .375f}}};
  gain_wav(paths[a], input[a]); gain_wav(paths[b], input[b]);
  for (bool quad : {false, true}) {
    Fixture f(paths, rate, {1, 1}, quad); f.start();
    const auto submit = [&](Submit fn, const Command &cmd, sq_transport_result want = SQ_TRANSPORT_OK,
                            uint64_t token = owner) {
      uint64_t seq = UINT64_MAX;
      const auto got = fn(f.host, token, &cmd, &seq);
      return f.admit(got, want, seq);
    };
    const auto returned = [&](uint32_t n, double ga, double gb, bool cue_a, bool cue_b) {
      const auto narrow = [](double x) { return std::clamp(x, -double(limit), double(limit)); };
      for (uint32_t i = 0; i < n; ++i) for (unsigned ch = 0; ch < 2; ++ch) {
        const double va = f.playing[a] ? input[a][ch] : 0;
        const double vb = f.playing[b] ? input[b][ch] : 0;
        const float actual = quad ? sq_ffi_test_raw_sample(4 * i + ch) : sq_ffi_test_sample(2 * i + ch);
        assert(std::isfinite(actual));
        Fixture::exact(actual, narrow(ga * va + gb * vb));
        if (quad) Fixture::exact(sq_ffi_test_raw_sample(4 * i + ch + 2),
            narrow((cue_a ? va : 0) + (cue_b ? vb : 0)));
      }
      for (auto slot : {a, b}) if (f.playing[slot]) f.cursors[slot] += n;
      f.rendered += n;
      f.check_clocks();
    };
    const auto render = [&](uint32_t n, double ga = 1, double gb = 1, bool ca = true, bool cb = true) {
      f.callback(n); returned(n, ga, gb, ca, cb);
    };
    const auto assign = [&](uint32_t slot, double ga = 1) {
      f.stage(slot); const auto seq = f.commit(slot); render(1, ga);
      const auto state = f.poll().slots[slot];
      assert(state.file.phase == SQ_TRANSPORT_FILE_READY && state.file.assignment_sequence == seq);
      assert(state.transport.source_id == ids[slot] && state.transport.generation == f.generations[slot]);
    };
    const auto play = [&](uint32_t slot, bool on, double ga = 1, double gb = 1, bool cb = true) {
      f.control(slot, on ? SQ_TRANSPORT_PLAY : SQ_TRANSPORT_PAUSE);
      f.playing[slot] = on; render(1, ga, gb, true, cb);
    };
    const auto expect = [&](uint64_t seq, uint64_t frontier) {
      f.outcome(seq);
      assert(f.read().completed_structural_sequence == frontier);
    };

    assign(a); assign(b);
    const auto v1 = sq_transport_mixer_submit_v1, v2 = sq_transport_mixer_submit_v2;
    auto legacy = submit(v1, f.strip(filter, a, 0)); render(1); expect(legacy, legacy);
    for (auto op : {SQ_TRANSPORT_MIXER_EQ_LOW, SQ_TRANSPORT_MIXER_EQ_MID, SQ_TRANSPORT_MIXER_EQ_HIGH}) {
      const auto eq = f.strip(op, b, 0);
      submit(v1, eq, SQ_TRANSPORT_INVALID);
      legacy = submit(v2, eq); render(1); expect(legacy, legacy);
    }
    for (auto slot : {a, b}) for (double value : {0., 1., 2.}) {
      submit(v1, f.strip(gain, slot, value), SQ_TRANSPORT_INVALID);
      submit(v2, f.strip(gain, slot, value), SQ_TRANSPORT_INVALID);
    }
    if (!write_gain) {
      f.control(a, SQ_TRANSPORT_PLAY); f.playing[a] = true;
      render(block + 1, 1, 1, false, false); expect(legacy, f.last);
      fprintf(stderr, "Gain capability absent; legacy admission/refusal and dry PCM retained\n");
      return false;
    }
    Dl_info gain_image{};
    assert(dladdr(dlsym(RTLD_DEFAULT, "sq_transport_mixer_gain_submit_v1"), &gain_image));
    assert(gain_image.dli_fbase == image.dli_fbase);
    for (unsigned op = 0; op <= 10; ++op) if (op != gain)
      submit(write_gain, f.strip(op, a, 0), SQ_TRANSPORT_INVALID);
    for (auto fn : {v1, v2, write_gain}) for (unsigned op : {0u, 10u, UINT32_MAX})
      submit(fn, f.strip(op, a, 0), SQ_TRANSPORT_INVALID);
    for (double invalid : {std::nextafter(0., -1.), std::nextafter(2., 3.),
                            std::numeric_limits<double>::infinity(), std::numeric_limits<double>::quiet_NaN()})
      submit(write_gain, f.strip(gain, a, invalid), SQ_TRANSPORT_INVALID);
    const auto boost = f.strip(gain, a, 2);
    submit(write_gain, boost, SQ_TRANSPORT_WRONG_OWNER, owner + 1);
    auto wrong = boost; ++wrong.output_stream_epoch;
    submit(write_gain, wrong, SQ_TRANSPORT_STALE_EPOCH);
    wrong = boost; wrong.slots[b] = f.key(b);
    submit(write_gain, wrong, SQ_TRANSPORT_INVALID);
    wrong = boost; wrong.slot = SQ_TRANSPORT_MIXER_PAIR;
    submit(write_gain, wrong, SQ_TRANSPORT_INVALID);
    wrong = boost; ++wrong.slots[a].source_id;
    submit(write_gain, wrong, SQ_TRANSPORT_STALE_SOURCE);
    if (quad) for (auto slot : {a, b}) { legacy = f.submit(f.strip(pfl, slot, 1)); render(1); }

    play(a, true);
    const auto before = f.last;
    const auto seq = submit(write_gain, boost);
    submit(v2, f.strip(SQ_TRANSPORT_MIXER_EQ_LOW, b, 0), SQ_TRANSPORT_BUSY);
    expect(legacy, before);
    assert(sq_ffi_test_hold_signed(1, 3) == 0); // consumed, snapshot visible, ACK withheld
    const auto held = f.poll().slots[a].transport;
    assert(held.owner == owner && held.output_stream_epoch == f.epoch && held.accepted_structural_sequence == seq);
    assert(held.rendered_frames == f.rendered + 1 && held.completed_structural_sequence == before);
    expect(legacy, before);
    sq_ffi_test_finish_block(); returned(1, 1 + 1. / 128, 1, true, true); expect(seq, seq);
    const auto settle = [&](double ga, double gb, bool cb = true) {
      f.callback(block); // inspect every ramp sample for finiteness; destination verified on next return
      for (uint32_t i = 0; i < block * f.width; ++i) assert(std::isfinite(sq_ffi_test_raw_sample(i)));
      for (auto slot : {a, b}) if (f.playing[slot]) f.cursors[slot] += block;
      f.rendered += block;
      render(block + 1, ga, gb, true, cb); // split device callback, actual returned PCM
    };
    settle(2, 1);
    play(b, true, 2); // opposing signals: amplify A independently without disturbing the peer
    render(block + 1, 2, 1);
    const auto unity = submit(write_gain, f.strip(gain, a, 1)); settle(1, 1); expect(unity, unity);
    const auto gb = submit(write_gain, f.strip(gain, b, 2)); settle(1, 2); expect(gb, gb);
    play(a, false, 1, 2); // B boosted alone; cue stays bit-exact pre-fader
    render(block + 1, 1, 2);
    play(a, true, 1, 2); // B remains boosted when A returns
    const auto mute = submit(write_gain, f.strip(gain, b, 0)); settle(1, 0); expect(mute, mute);

    const auto trim_a = submit(write_gain, f.strip(gain, a, .5)); settle(.5, 0);
    const auto stale = f.strip(gain, b, 2);
    uint64_t retire = UINT64_MAX;
    const auto result = sq_transport_detach_v2(f.host, owner, b, ids[b], f.generations[b], &retire);
    f.admit(result, SQ_TRANSPORT_OK, retire);
    submit(write_gain, stale, SQ_TRANSPORT_BUSY);
    f.playing[b] = false; f.cursors[b] = 0;
    render(1, .5, 0); f.wait(b, SQ_TRANSPORT_FILE_DRAINED);
    expect(trim_a, retire); submit(write_gain, stale, SQ_TRANSPORT_STALE_SOURCE);
    ++f.generations[b]; assign(b, .5);
    submit(write_gain, stale, SQ_TRANSPORT_STALE_SOURCE);
    play(b, true, .5, 1, false); // B resets to unity, A keeps its trim; B PFL also starts off
    const auto renewed = submit(write_gain, f.strip(gain, b, .5)); settle(.5, .5, false); expect(renewed, renewed);
    printf("Gain %s: both slots, exact held ACK, finite split returns, cancellation, unity and replacement\n",
           quad ? "discrete" : "stereo");
  }
  return true;
}

void pfl_replacement(const std::array<std::string, 2> &paths) {
  uint64_t retired_epoch = 0;
  {
    Fixture f(paths, rate, {1, 1}, true); f.setup(); retired_epoch = f.epoch;
    auto stale = f.strip(pfl, b, 1);
    f.submit(stale, SQ_TRANSPORT_WRONG_OWNER, owner + 1);
    auto invalid = stale; invalid.value = .5; f.submit(invalid, SQ_TRANSPORT_INVALID);
    invalid = stale; invalid.slots[a] = f.key(a); f.submit(invalid, SQ_TRANSPORT_INVALID);
    invalid = stale; ++invalid.slots[b].source_id; f.submit(invalid, SQ_TRANSPORT_STALE_SOURCE);
    f.phones(13, 1, 1, false, false); f.outcome(0);
    f.submit(f.strip(pfl, a, 1)); f.phones(5, 1, 1, true, false);
    const auto on_b = f.submit(stale); f.phones(7, 1, 1, true, true);
    uint64_t seq = UINT64_MAX;
    const auto res = sq_transport_detach_v2(f.host, owner, b, ids[b], f.generations[b], &seq);
    f.admit(res, SQ_TRANSPORT_OK, seq);
    f.submit(stale, SQ_TRANSPORT_BUSY);
    f.playing[b] = false;
    f.phones(23, 1, 0, true, false); f.wait(b, SQ_TRANSPORT_FILE_DRAINED); f.outcome(on_b);
    f.submit(stale, SQ_TRANSPORT_STALE_SOURCE);
    ++f.generations[b]; f.stage(b);
    f.submit(f.strip(pfl, b, 1), SQ_TRANSPORT_STALE_SOURCE); // primed not resident
    f.ready(b, 1, 0); f.play(b);
    f.submit(stale, SQ_TRANSPORT_STALE_SOURCE); // same source ID, wrong generation
    f.phones(23, 1, 1, true, false);
    auto again = f.submit(f.strip(pfl, b, 1)); f.phones(23, 1, 1, true, true); f.outcome(again);
    f.check_clocks();
  }
  {
    Fixture f(paths, rate, {1, 1}, true); f.setup();
    assert(f.epoch != retired_epoch);
    auto stale = f.strip(pfl, b, 1); stale.output_stream_epoch = retired_epoch;
    f.submit(stale, SQ_TRANSPORT_STALE_EPOCH);
    f.phones(23, 1, 1, false, false); f.outcome(0); f.check_clocks();
  }
  puts("PFL custody: stale key/stale real epoch rejected, requested retire clears only its pair, fresh generation unselected");
}

void pfl_refusal(const std::array<std::string, 2> &paths) {
  Fixture f(paths, rate, {1, 1}, true); f.setup();
  const auto a_on = f.submit(f.strip(pfl, a, 1)); f.phones(19, 1, 1, true, false);
  const auto refused = f.submit(f.strip(pfl, b, 1));
  // Endpoint fault only after valid C admission, not an early rejection or
  // fabricated ACK. The Engine consumes the command with the wrong epoch.
  sq_ffi_test_next_cue_epoch(f.epoch + 1);
  assert(sq_ffi_test_hold_signed(17, 3) == 0);
  f.outcome(a_on);
  sq_ffi_test_finish_block(); f.pfl_samples(17, 1, 1, false, false);
  f.outcome(refused, SQ_TRANSPORT_MIXER_REFUSED);
  f.phones(11, 1, 1, false, false); // returning epoch does not re-enable old selection
  const auto fresh = f.submit(f.strip(pfl, b, 1)); f.phones(23, 1, 1, false, true);
  f.outcome(fresh); f.check_clocks();
  puts("PFL refusal: previous unread result while held after publication, exact dry/zero PCM and REFUSED, fresh recovery");
}

void route_negatives() {
  using Case = std::array<uint32_t, 6>;
  for (const auto c : {Case{0,4,1,1,1,1}, Case{2,4,1,1,1,1}, Case{1,2,1,1,1,1},
       Case{1,4,0,1,1,1}, Case{1,4,1,0,1,1}, Case{1,4,1,1,0,1}, Case{1,4,1,1,1,0}, Case{1,4,1,1,1,1}}) {
    sq_transport_device *h = nullptr;
    assert(sq_transport_create(owner, rate, block, &h) == SQ_TRANSPORT_OK);
    assert(sq_transport_open_headphones_v1(h, owner + 1, explicit_uid) == SQ_TRANSPORT_WRONG_OWNER);
    assert(sq_transport_open_headphones_v1(h, owner, nullptr) == SQ_TRANSPORT_INVALID);
    assert(sq_transport_open_headphones_v1(h, owner, "") == SQ_TRANSPORT_INVALID);
    const std::string too_long(SQ_TRANSPORT_ROUTE_UID_MAX_BYTES + 1, 'x');
    assert(sq_transport_open_headphones_v1(h, owner, too_long.c_str()) == SQ_TRANSPORT_INVALID);
    assert(sq_ffi_test_route(c[0], c[1], c[2], c[3], c[4], c[5]) == 0);
    const auto opens = sq_ffi_test_calls(0);
    const auto *uid = c == Case{1,4,1,1,1,1} ? "DDJ-FLX4" : explicit_uid;
    assert(sq_transport_open_headphones_v1(h, owner, uid) == SQ_TRANSPORT_ROUTE_UNAVAILABLE);
    assert(sq_ffi_test_calls(0) == opens + 1 && sq_ffi_test_calls(1) == 0);
    sq_transport_route_state_v1 out{99, 99, 99};
    assert(sq_transport_route_read_v1(h, owner + 1, &out) == SQ_TRANSPORT_WRONG_OWNER);
    assert(!out.layout && !out.output_stream_epoch && !out.reserved);
    assert(sq_transport_route_read_v1(h, owner, &out) == SQ_TRANSPORT_OK);
    assert(!out.layout && !out.output_stream_epoch && !out.reserved);
    assert(sq_transport_start_output(h, owner) == SQ_TRANSPORT_BAD_STATE);
    assert(sq_transport_open_paused(h, owner) == SQ_TRANSPORT_DEVICE_ERROR);
    assert(sq_transport_open_headphones_v1(h, owner, explicit_uid) == SQ_TRANSPORT_DEVICE_ERROR);
    assert(sq_ffi_test_calls(0) == opens + 1 && sq_ffi_test_calls(1) == 0);
    assert(sq_transport_close(&h, owner) == SQ_TRANSPORT_OK && !h);
  }
}

void pfl_route(const std::array<std::string, 2> &paths) {
  route_negatives();
  // Same exact UID and four-channel topology, but an independently stated
  // integer-mismatched or fractional nominal rate must not start or fall back.
  for (double nominal : {44100., 48000.25, 48000.}) {
    sq_transport_device *h = nullptr;
    assert(sq_transport_create(owner, rate, block, &h) == SQ_TRANSPORT_OK);
    assert(sq_ffi_test_route(1, 4, true, true, true, true) == 0);
    assert(sq_ffi_test_route_nominal_rate(nominal) == 0);
    const auto opens = sq_ffi_test_calls(0), starts = sq_ffi_test_calls(1);
    const bool exact = nominal == rate;
    const auto expected = exact ? sq_transport_result{SQ_TRANSPORT_OK}
                                : sq_transport_result{SQ_TRANSPORT_ROUTE_UNAVAILABLE};
    assert(sq_transport_open_headphones_v1(h, owner, explicit_uid) == expected);
    sq_transport_route_state_v1 route{};
    assert(sq_transport_route_read_v1(h, owner, &route) == SQ_TRANSPORT_OK);
    assert(route.layout == (exact ? SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34 : SQ_TRANSPORT_ROUTE_NONE));
    assert((route.output_stream_epoch != 0) == exact);
    if (exact) {
      assert(sq_transport_open_paused(h, owner) == SQ_TRANSPORT_BAD_STATE);
      assert(sq_transport_start_output(h, owner) == SQ_TRANSPORT_OK);
    } else {
      assert(sq_transport_start_output(h, owner) == SQ_TRANSPORT_BAD_STATE);
      assert(sq_transport_open_paused(h, owner) == SQ_TRANSPORT_DEVICE_ERROR);
      assert(sq_transport_open_headphones_v1(h, owner, explicit_uid) == SQ_TRANSPORT_DEVICE_ERROR);
    }
    assert(sq_ffi_test_calls(0) == opens + 1 && sq_ffi_test_calls(1) == starts + (exact ? 1 : 0));
    assert(sq_transport_close(&h, owner) == SQ_TRANSPORT_OK && !h);
  }
  assert(sq_ffi_test_route_nominal_rate(0) == 0); // reset to the original fixture's mode
  {
    Fixture f(paths, rate, {1, 1}, true); f.setup();
    f.submit(f.strip(pfl, a, 1)); f.phones(19, 1, 1, true, false);
    assert(sq_transport_open_paused(f.host, owner) == SQ_TRANSPORT_BAD_STATE);
    assert(sq_transport_open_headphones_v1(f.host, owner, explicit_uid) == SQ_TRANSPORT_BAD_STATE);
    // Retire while the callback owns PCM but before its handback. Not just
    // a subsequent silent block; observe exact zero in this buffer as well.
    assert(sq_ffi_test_hold_signed(19, 2) == 0);
    assert(sq_ffi_test_fail(SQ_DEVICE_DISCONNECTED, -50) == 0);
    f.route(SQ_TRANSPORT_ROUTE_NONE);
    f.submit(f.strip(pfl, b, 1), SQ_TRANSPORT_ROUTE_UNAVAILABLE);
    sq_ffi_test_finish_block();
    for (uint32_t i = 0; i < 76; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
    f.callback(19);
    for (uint32_t i = 0; i < 76; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
    assert(sq_transport_start_output(f.host, owner) == SQ_TRANSPORT_DEVICE_ERROR);
    assert(sq_ffi_test_set_result(3, SQ_DEVICE_CLOSE_FAILED, -51) == 0);
    assert(sq_transport_close(&f.host, owner) == SQ_TRANSPORT_DEVICE_ERROR && f.host);
    f.route(SQ_TRANSPORT_ROUTE_NONE);
    assert(sq_ffi_test_set_result(3, SQ_DEVICE_OK, 0) == 0); // destructor retries
  }
  for (const auto width : {2u, 4u}) {
    Fixture f(paths, rate, {1, 1}, true); f.setup();
    f.submit(f.strip(pfl, a, 1)); f.phones(19, 1, 1, true, false);
    const auto before = f.poll().slots[a].transport.rendered_frames;
    const uint32_t capacity = width == 4 ? 75 : 38;
    assert(sq_ffi_test_interleaved(19, width, capacity) == 2);
    for (uint32_t i = 0; i < capacity; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
    Fixture::exact(sq_ffi_test_raw_sample(capacity), sentinel);
    f.route(SQ_TRANSPORT_ROUTE_NONE);
    assert(f.poll().slots[a].transport.rendered_frames == before);
    f.callback(19);
    for (uint32_t i = 0; i < 76; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
  }
  puts("PFL routes: absent/ambiguous/dead/stereo/unknown/unnegotiated or wrong nominal rate unavailable, in-flight loss and malformed callback gated");
}

using Close = sq_transport_close_outcome_v1;
constexpr uint32_t played_cutoff_lead = 2;
bool vacant_positive(const std::string &mode) {
  return mode == "stereo" || mode == "retained" || mode == "replace" || mode == "replace_quad";
}
template<class Fn> Fn symbol(const char *name) { return reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, name)); }
int vacant_continue(const std::array<std::string, 2> &paths, const std::string &mode,
                    const std::string &evidence_dir, bool compare_predecessor, Played *played = nullptr) {
  const auto close = symbol<decltype(&sq_transport_close_vacant_a_v1)>("sq_transport_close_vacant_a_v1");
  const auto read_vacancy = symbol<decltype(&sq_transport_vacant_peer_v1_read)>("sq_transport_vacant_peer_v1_read");
  const auto stage = symbol<decltype(&sq_transport_replace_stage_fd_v2)>("sq_transport_replace_stage_fd_v2");
  const auto observe = symbol<decltype(&sq_transport_replace_poll_v1)>("sq_transport_replace_poll_v1");
  const auto commit = symbol<decltype(&sq_transport_replace_commit_v2)>("sq_transport_replace_commit_v2");
  Dl_info image{};
  assert(dladdr(dlsym(RTLD_DEFAULT, "sq_transport_create"), &image));
  printf("loaded %s; vacant close capability=%d, vacancy read capability=%d\n",
      image.dli_fname, close != nullptr, read_vacancy != nullptr);
  const bool has_load_a = read_vacancy && stage && observe && commit;
  // The pre-Load A base can only compare the never-bound stereo cutoff.
  // A Load A predecessor can also prove the retained and replaced schedules.
  const bool base_stereo = mode == "stereo" && !read_vacancy && !stage && !observe && !commit;
  if (compare_predecessor ? close || !(has_load_a || base_stereo) : !close || !has_load_a) {
    fprintf(stderr, "%s: %s\n", mode.c_str(), compare_predecessor
        ? "unsupported predecessor capability set for vacant Continue comparison"
        : "candidate fixture requires vacant close, vacancy read and replacement ABI");
    return 1;
  }
  const bool replace = mode == "replace" || mode == "replace_quad" || mode == "stale_a";
  const bool retained = mode == "retained" || mode == "stale_b" || mode == "phones_only";
  const bool quad = mode == "replace_quad" || mode == "suppress_quad" || mode == "phones_only" || mode == "eof";
  const bool truncated = mode == "truncate_stereo", split = mode == "split_stereo";
  const bool suppress = mode == "suppress_quad", eof = mode == "eof", occupied = mode == "occupied";
  const bool pending = mode == "pending", retry = mode == "retry";
  const bool staged = mode == "staged", stage_aba = mode == "stage_aba";
  const bool positive = vacant_positive(mode);
  const uint32_t lead = played && !replace ? played_cutoff_lead : 0;
  if (played) assert(close && (mode == "replace" || truncated || split || suppress));
  const auto opens = sq_ffi_test_calls(0), starts = sq_ffi_test_calls(1), closes = sq_ffi_test_calls(3);
  Fixture f(paths, rate, {1, 1}, quad, block, played);
  f.start(); f.stage(a);
  const auto first_load = f.ready(a);
  const auto first_frame = f.rendered;
  f.silent_a = lead != 0;
  f.play(a);
  f.silent_a = false;
  const auto first_play = f.poll().slots[a].transport;
  uint64_t next_load = 0, next_play = 0, next_frame = 0;
  const auto vacancy = [&](sq_transport_result want = SQ_TRANSPORT_OK) {
    sq_transport_vacant_peer_v1 result{};
    assert(read_vacancy && read_vacancy(f.host, owner, f.epoch, &result) == want);
    if (want != SQ_TRANSPORT_OK) assert(!result.output_stream_epoch && !result.callback_generation && !result.accepted_generation);
    return result;
  };
  sq_transport_vacant_peer_v1 first{};
  if (read_vacancy) {
    first = vacancy();
    assert(first.output_stream_epoch == f.epoch && !first.callback_generation && !first.accepted_generation);
  }
  auto peer = first;
  double gain = 1;
  if (replace || retained || occupied) {
    f.stage(b); f.ready(b); vacancy(SQ_TRANSPORT_BAD_STATE);
    const auto old_pair = f.pair(.625);
    const auto mix = f.submit(old_pair);
    f.advance_ramp(); f.outcome(mix);
    gain = .75; // Deliberately attenuated A with B paused, not center unity.
    f.render(13, gain, 0);
    if (!occupied) {
      uint64_t seq = UINT64_MAX;
      const auto result = sq_transport_detach_v2(f.host, owner, b, ids[b], f.generations[b], &seq);
      f.admit(result, SQ_TRANSPORT_OK, seq);
      vacancy(SQ_TRANSPORT_BUSY);
      f.render(7, gain, 0); f.wait(b, SQ_TRANSPORT_FILE_DRAINED);
      const auto retired = f.poll().slots[b];
      peer = vacancy();
      assert(!retired.transport.source_id && (retired.file.flags & SQ_TRANSPORT_FILE_WORKER_JOINED));
      assert(retired.transport.completed_structural_sequence == seq && peer.callback_generation == f.generations[b] &&
          peer.accepted_generation == f.generations[b]);
      f.submit(old_pair, SQ_TRANSPORT_STALE_SOURCE); // A fresh mixed pair cannot be required to resume.
      printf("old pair=%" PRIu64 " retired B=%" PRIu64 "/%" PRIu64 " frontier=%" PRIu64 "\n",
          mix, peer.callback_generation, peer.accepted_generation, seq);
    }
  }
  if (staged || stage_aba) {
    f.stage(b);
    vacancy(SQ_TRANSPORT_BAD_STATE); // No rendered B, but the worker owns storage.
    if (stage_aba) {
      uint64_t seq = UINT64_MAX;
      assert(sq_transport_detach_v2(f.host, owner, b, ids[b], f.generations[b], &seq) == SQ_TRANSPORT_OK && !seq);
      f.wait(b, SQ_TRANSPORT_FILE_DRAINED);
      peer = vacancy();
      assert(peer.callback_generation == first.callback_generation && peer.accepted_generation == f.generations[b]);
    }
  }
  if (occupied) {
    const auto mix = f.submit(f.pair(0)); f.advance_ramp(); f.outcome(mix);
    gain = 1; // The new Close must still produce the incumbent valid paired A selection.
  }
  const auto old_a = f.poll().slots[a].transport;
  if (replace) {
    const sq_transport_replacement_key_v1 key{f.epoch, ids[a], f.generations[a], ids[a], f.generations[a] + 1, a, 0};
    // Same source ID, distinct stereo waveform: no stale strip or PCM by identity collision.
    const int fd = open(paths[b].c_str(), O_RDONLY | O_CLOEXEC); assert(fd >= 0);
    assert(stage(f.host, owner, &key, &peer, fd, 1) == SQ_TRANSPORT_OK);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
    sq_transport_replacement_state_v1 status{};
    do {
      assert(observe(f.host, owner, &key, &status) == SQ_TRANSPORT_OK);
      assert(std::chrono::steady_clock::now() < deadline);
      std::this_thread::yield();
    } while (status.candidate.phase != SQ_TRANSPORT_FILE_PRIMED);
    uint64_t seq = UINT64_MAX;
    const auto result = commit(f.host, owner, &key, &peer, &seq);
    f.admit(result, SQ_TRANSPORT_OK, seq);
    f.control(a, SQ_TRANSPORT_PLAY, 0, SQ_TRANSPORT_STALE_SOURCE);
    ++f.generations[a];
    f.playing[a] = false;
    f.render(3); f.wait(a, SQ_TRANSPORT_FILE_READY);
    const auto now = f.poll().slots[a].transport;
    assert(now.generation == key.generation && now.traversal_revision == seq && !now.playing && !now.source_frame);
    gain = 1;
    next_load = seq;
    next_frame = now.rendered_frames;
    next_play = f.control(a, SQ_TRANSPORT_PLAY);
    f.callback(17);
    if (played) {
      assert(now.source_id == ids[a] && now.completed_structural_sequence == next_load &&
          f.poll().slots[a].file.assignment_sequence == next_load);
      for (uint32_t i = 0; i < 17; ++i) for (unsigned ch = 0; ch < 2; ++ch)
        Fixture::exact(sq_ffi_test_sample(2 * i + ch), sample16(b, i, ch) / 32768.);
    }
  }
  if (retained) {
    const auto mixed = f.submit(f.strip(fader, a, mode == "phones_only" ? 0. : .5));
    f.advance_ramp(); f.outcome(mixed);
    gain *= mode == "phones_only" ? 0 : .5;
  }
  if (quad) {
    const auto cue = f.submit(f.strip(pfl, a, 1)); f.callback(1); f.outcome(cue);
  }
  if (eof) {
    f.control(a, SQ_TRANSPORT_PAUSE); f.callback(1);
    f.control(a, SQ_TRANSPORT_SEEK_PAUSED, extent - 10.); f.callback(1);
    f.control(a, SQ_TRANSPORT_PLAY); f.callback(1);
  }
  const auto before = f.poll().slots[a].transport;
  assert(before.playing && before.generation == f.generations[a] && before.source_id == ids[a]);
  assert(before.completed_structural_sequence == f.last && before.accepted_structural_sequence == f.last);
  if (lead) {
    // The settled assignment has crossed only silent taps. Its first eligible
    // master summand is in the cutoff callback, not a previously credited pull.
    assert(before.source_frame == (suppress ? 2. : 1.));
    played->empty();
  }
  if (read_vacancy && !occupied && !staged) {
    const auto current = vacancy();
    assert(current.callback_generation == peer.callback_generation && current.accepted_generation == peer.accepted_generation);
  } else if (base_stereo) {
    // Legacy poll can observe the unassigned deck, but not certify vacancy.
    assert(!f.poll().slots[b].transport.source_id);
  }
  if (pending) {
    f.submit(f.strip(fader, a, 1));
    vacancy(SQ_TRANSPORT_BUSY);
  }
  sq_transport_vacant_a_continue_key_v1 key{};
  sq_transport_vacant_a_close_outcome_v1 out{};
  const auto zero = [](const sq_transport_vacant_a_continue_v1 &x) {
    assert(!x.certified && !x.master_block_frames && !x.master_block_first_frame && !x.master_gain &&
        !x.peer.output_stream_epoch && !x.peer.callback_generation && !x.peer.accepted_generation);
  };
  if (!compare_predecessor) {
    key = {mode == "stale_b" || stage_aba ? first : peer, ids[a], mode == "stale_a" ? old_a.generation : before.generation,
        mode == "stale_a" ? old_a.traversal_revision : before.traversal_revision, f.last};
    auto wrong = key;
    wrong.traversal_revision = 0;
    assert(close(&f.host, owner, &wrong, &out) == SQ_TRANSPORT_INVALID && f.host && !out.terminal.drained);
    wrong = key; ++wrong.peer.output_stream_epoch;
    assert(close(&f.host, owner, &wrong, &out) == SQ_TRANSPORT_STALE_EPOCH && f.host && !out.terminal.drained);
    assert(close(&f.host, owner + 1, &key, &out) == SQ_TRANSPORT_WRONG_OWNER && f.host && !out.terminal.drained);
    zero(out.vacant_a);
  }
  const auto n = truncated || split ? block + 1 : 31u;
  const bool held = truncated || suppress || pending || mode == "stereo" || mode == "replace";
  // At cutoff, stereo still returns the in-flight first pull; a split loses
  // its final frame. Discrete instead zeros the entire in-flight return.
  if (held) assert(sq_ffi_test_hold_signed(n, 1) == 0);
  else f.callback(n);
  if (lead && held) played->empty(); // Snapshot published, callback has not returned.
  int gate = -1;
  std::thread release;
  if (held) release = std::thread([&] {
    gate = sq_ffi_test_wait_signed_close_gate(); sq_ffi_test_finish_block();
  });
  const auto drain = [&] {
    if (compare_predecessor) return sq_transport_close_v1(&f.host, owner, f.epoch, &out.terminal);
    return close(&f.host, owner, &key, &out);
  };
  if (retry) {
    assert(sq_ffi_test_set_result(3, SQ_DEVICE_CLOSE_FAILED, -51) == 0);
    assert(drain() == SQ_TRANSPORT_DEVICE_ERROR && f.host && !out.terminal.drained);
    zero(out.vacant_a);
    assert(sq_ffi_test_set_result(3, SQ_DEVICE_OK, 0) == 0);
  }
  const auto result = drain();
  if (held) { release.join(); assert(gate == 0); }
  const auto &t = out.terminal;
  assert(result == SQ_TRANSPORT_OK && !f.host && t.drained && t.owner == owner && t.output_stream_epoch == f.epoch);
  assert(sq_ffi_test_calls(0) == opens + 1 && sq_ffi_test_calls(1) == starts + 1 && sq_ffi_test_calls(3) == closes + (retry ? 2 : 1));
  assert(sq_ffi_test_output_frames() == n);
  const auto advanced = truncated ? block : n;
  const auto end = std::min(static_cast<double>(extent), before.source_frame + advanced);
  if (retry) assert(t.terminal_state == SQ_TRANSPORT_TERMINAL_DEVICE_FAULT && t.device_result == SQ_DEVICE_CLOSE_FAILED);
  else {
    const auto &current = t.slots[a];
    assert(t.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED && !t.device_result && !t.native_error);
    assert(t.accepted_structural_sequence == f.last && t.completed_structural_sequence == f.last);
    assert(t.rendered_frames == before.rendered_frames + advanced && t.output_rate_hz == rate);
    assert(t.on_air == (eof ? uint32_t{SQ_TRANSPORT_TERMINAL_ON_AIR_A_NATURAL_END}
                            : occupied ? a_only : unavailable));
    assert(t.slots[b].state == (occupied ? SQ_TRANSPORT_TERMINAL_SLOT_CURRENT : SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED));
    assert(current.state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT && current.source_id == ids[a] &&
        current.generation == before.generation && current.traversal_revision == before.traversal_revision &&
        current.source_frame == end && current.intent == (eof ? SQ_TRANSPORT_TERMINAL_INTENT_ENDED : SQ_TRANSPORT_TERMINAL_INTENT_PLAYING));
  }
  auto *pcm = fopen((evidence_dir + "/vacant_continue_" + (played ? "played-" : "") + mode + ".pcm.csv").c_str(), "w"); assert(pcm);
  fprintf(pcm, "frame,lane,wave,source_frame,gain,actual\n");
  for (uint32_t i = 0; i < n; ++i) for (uint32_t ch = 0; ch < f.width; ++ch) {
    const auto frame = static_cast<uint32_t>(before.source_frame) + i;
    const auto wave = replace ? b : a;
    const double scale = !suppress && i < advanced && frame >= lead && frame < extent ? (ch < 2 ? gain : 1.) : 0.;
    const auto got = quad ? sq_ffi_test_raw_sample(f.width * i + ch) : sq_ffi_test_sample(f.width * i + ch);
    Fixture::exact(got, scale ? scale * sample16(wave, frame, ch % 2) / 32768. : 0.);
    fprintf(pcm, "%u,%u,%u,%u,%a,%a\n", i, ch, wave, frame, scale, static_cast<double>(got));
  }
  assert(fclose(pcm) == 0);
  printf("cutoff mode=%s terminal=%u on_air=%u A=%g gain=%.17g rendered=%" PRIu64 " certified=%u; %u x %u exact PCM\n",
      mode.c_str(), t.terminal_state, t.on_air, t.slots[a].source_frame, gain, t.rendered_frames, out.vacant_a.certified, n, f.width);
  if (!positive || compare_predecessor) zero(out.vacant_a);
  else {
    const auto &c = out.vacant_a;
    assert(c.certified == 1 && c.master_gain == gain && c.master_block_frames == n && c.master_block_first_frame == before.rendered_frames);
    assert(c.peer.output_stream_epoch == f.epoch && c.peer.callback_generation == peer.callback_generation &&
        c.peer.accepted_generation == peer.accepted_generation);
  }
  if (compare_predecessor) puts("RED: one real drained close, exact returned PCM and no v1 selector; additive capability absent");
  if (played) {
    bool credit = true;
    if (replace) {
      // The first event was never read while replacing, reaching paused READY,
      // playing the new incarnation, or draining. Do not restamp it to live A.
      assert(before.traversal_revision == next_load && before.completed_structural_sequence == next_play);
      credit = played->expect(a, first_play.generation, first_load, first_play.traversal_revision,
                              first_play.completed_structural_sequence, first_frame);
      credit = played->expect(a, before.generation, next_load, before.traversal_revision, next_play, next_frame) && credit;
    } else if (split || truncated) {
      const auto offset = lead - static_cast<uint32_t>(before.source_frame);
      assert(offset < advanced);
      credit = played->expect(a, before.generation, first_load, before.traversal_revision,
                              before.completed_structural_sequence, before.rendered_frames + offset);
    }
    // No third/peer event on replacement, no duplicate for the split tail,
    // and no event at all for the suppressed four-channel return.
    played->empty();
    if (!credit) return 1;
    printf("joint cutoff %s: exact Played FIFO drained with no extra event\n", mode.c_str());
  }
  return compare_predecessor ? 23 : 0;
}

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
void close_master_pfl(const std::array<std::string, 2> &paths) {
  for (auto mode : {0, 1, 2}) {
    Fixture f(paths, rate, {1, 1}, true); f.setup();
    f.submit(f.pair(1)); f.advance_ramp();
    f.submit(f.strip(pfl, a, 1)); f.phones(block + 1, 0, 1, true, false); // same paired authority over both pulls
    if (mode == 1) {
      f.submit(f.strip(fader, b, 0)); f.advance_ramp();
      f.phones(19, 0, 0, true, false); // cue-only signal is not a master route
    }
    const auto before = f.poll();
    if (mode == 2) assert(sq_ffi_test_hold_signed(21, 1) == 0);
    const auto out = mode == 2 ? close_held(f) : close_final(f);
    if (mode != 2) check_final_pair(f, out, before);
    if (mode == 2) {
      assert(out.rendered_frames == f.rendered + 21);
      for (uint32_t i = 0; i < 4 * 21; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
    }
    assert(out.on_air == (mode == 0 ? b_only : unavailable));
  }
  puts("PFL: muted A on cue cannot change B-only master, cue-only is not master, and suppressed in-flight 4ch callback cannot certify");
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

bool close_quantum_peer_eof(const std::array<std::string, 2> &paths, const std::string &test) {
  constexpr uint32_t frames = 241;
  const bool stereo = test == "close_quantum_peer_eof_stereo";
  const bool phones = test == "close_quantum_peer_eof_pfl";
  const bool peer_master = test == "close_quantum_peer_eof_peer_master";
  const bool earlier = test == "close_quantum_peer_eof_earlier";
  const bool same = test == "close_quantum_peer_eof_same";
  const bool late_a = test == "close_quantum_peer_eof_late_a";
  const uint32_t a_end = late_a ? 238 : 232, b_end = earlier ? 231 : same ? 232 : late_a ? 240 : 236;
  const std::array<uint32_t, 2> ends{a_end, b_end}; // one-based consumed-tap counts
  std::vector<float> reference;
  bool passed = true;
  for (const uint32_t limit : {230u, 231u, 232u, 233u, 234u, 235u, 236u, 237u, 238u, 240u, frames}) {
    const auto opens = sq_ffi_test_calls(0), starts = sq_ffi_test_calls(1), closes = sq_ffi_test_calls(3);
    Fixture f(paths, rate, {1, 1}, !stereo, limit);
    f.start(); f.stage(a); f.ready(a); f.stage(b); f.ready(b);
    assert(sq_ffi_test_block() == limit);
    f.submit(f.pair(peer_master ? 1. : 0.));
    f.callback(1); ++f.rendered;
    const auto mix = stereo ? f.submit(f.strip(fader, b, 0)) : f.submit(f.strip(pfl, b, phones ? 1. : 0.));
    f.advance_ramp(); f.outcome(mix);
    // The ABI permits one outstanding structural command. A consumes two
    // one-frame setup pulls and B consumes one before the tested return.
    for (const auto slot : {a, b}) {
      f.control(slot, SQ_TRANSPORT_SEEK_PAUSED, f.length - ends[slot] - (slot == a ? 1.5 : .5));
      f.callback(1); ++f.rendered;
    }
    for (const auto slot : {a, b}) {
      f.control(slot, SQ_TRANSPORT_PLAY);
      f.callback(1); ++f.rendered;
    }
    const auto before = f.poll();
    const auto frontier = f.last;
    assert(frontier == 8 && before.slots[a].transport.rendered_frames == f.rendered);
    for (const auto slot : {a, b}) {
      const auto &s = before.slots[slot].transport;
      assert(s.source_frame == f.length - ends[slot] + .5 && s.playing && s.rate == 1 && !s.natural_end_count);
      assert(s.source_id == ids[slot] && s.generation == f.generations[slot] && s.output_stream_epoch == f.epoch);
      assert(s.accepted_structural_sequence == frontier && s.completed_structural_sequence == frontier);
      assert(!before.slots[slot].file.missing_pcm_frames);
    }

    // One real device return regardless of Engine split. Observe the first
    // pull before the second consumes any data when there is an internal split.
    Snapshot prefix{};
    if (limit < frames) {
      assert(sq_ffi_test_hold_signed(frames, 3) == 0);
      assert(sq_ffi_test_step_signed_split() == 0);
      prefix = f.poll();
      sq_ffi_test_finish_block();
    } else f.callback(frames);
    const auto after = f.poll();
    if (limit == frames) prefix = after;
    assert(sq_ffi_test_output_frames() == frames);
    for (const auto slot : {a, b}) {
      const auto &pre = before.slots[slot].transport;
      for (const auto n : {limit, frames}) {
        const auto &point = n == limit ? prefix : after;
        const auto &d = point.slots[slot].transport;
        const bool ended = n >= ends[slot];
        assert(d.rendered_frames == f.rendered + n);
        assert(d.source_frame == (ended ? f.length : pre.source_frame + n));
        assert(d.playing == !ended && d.natural_end_count == ended);
        assert(d.source_id == pre.source_id && d.generation == pre.generation && d.traversal_revision == pre.traversal_revision);
        assert(d.output_stream_epoch == f.epoch && !point.slots[slot].file.missing_pcm_frames);
        assert(d.accepted_structural_sequence == frontier && d.completed_structural_sequence == frontier);
        if (ended) assert(d.natural_end_source_id == pre.source_id && d.natural_end_generation == pre.generation &&
            d.natural_end_traversal_revision == pre.traversal_revision && d.natural_end_output_stream_epoch == f.epoch);
      }
    }

    // Independent decoded WAV oracle, including final clamped interpolation
    // tap. The peer's PFL/main tails are deliberately nonzero in the negatives.
    const auto pcm = [&](uint32_t slot, uint32_t i, unsigned ch) {
      if (i >= ends[slot]) return 0.;
      const auto first = f.length - ends[slot] + i;
      const auto next = std::min(first + 1, f.length - 1);
      return (sample16(slot, first, ch) + sample16(slot, next, ch)) / 65536.;
    };
    std::vector<float> samples;
    for (uint32_t i = 0; i < frames; ++i) {
      for (unsigned ch = 0; ch < f.width; ++ch) {
        const float actual = stereo ? sq_ffi_test_sample(2*i + ch) : sq_ffi_test_raw_sample(4*i + ch);
        const double expected = ch < 2 ? pcm(peer_master ? b : a, i, ch) : phones ? pcm(b, i, ch-2) : 0.;
        Fixture::exact(actual, expected);
        samples.push_back(actual);
      }
    }
    if (reference.empty()) reference = samples;
    else assert(std::memcmp(samples.data(), reference.data(), samples.size() * sizeof(float)) == 0);
    f.rendered += frames;

    const auto out = close_final(f);
    assert(out.drained && out.terminal_state == SQ_TRANSPORT_TERMINAL_OBSERVED && out.device_result == SQ_DEVICE_OK);
    assert(out.output_stream_epoch == f.epoch && out.rendered_frames == f.rendered);
    assert(out.accepted_structural_sequence == frontier && out.completed_structural_sequence == frontier);
    assert(out.mixer.sequence == mix && out.mixer.output_stream_epoch == f.epoch && out.mixer.result == SQ_TRANSPORT_MIXER_APPLIED);
    assert(sq_ffi_test_calls(0) == opens + 1 && sq_ffi_test_calls(1) == starts + 1 && sq_ffi_test_calls(3) == closes + 1);
    auto u = [](uint64_t value) { return static_cast<unsigned long long>(value); };
    for (const auto slot : {a, b}) {
      const auto &d = out.slots[slot];
      const auto &tag = after.slots[slot].transport;
      assert(d.state == SQ_TRANSPORT_TERMINAL_SLOT_CURRENT && d.intent == SQ_TRANSPORT_TERMINAL_INTENT_ENDED);
      assert(d.source_frame == f.length && d.source_rate_hz == rate);
      assert(d.source_id == tag.natural_end_source_id && d.generation == tag.natural_end_generation &&
          d.traversal_revision == tag.natural_end_traversal_revision);
      printf("%c=%a key=%llu/%llu/%llu/%llu event=%llu crossing=%u ", slot == a ? 'A' : 'B', d.source_frame,
          u(d.source_id), u(d.generation), u(d.traversal_revision), u(tag.natural_end_output_stream_epoch),
          u(tag.natural_end_count), ends[slot]);
    }
    const auto expected = stereo || phones || peer_master || earlier ? unavailable :
        static_cast<uint32_t>(SQ_TRANSPORT_TERMINAL_ON_AIR_A_NATURAL_END);
    printf("%s limit=%u values=%zu frontier=%llu/%llu cutoff=%llu on_air=%u expected=%u\n", test.c_str(), limit,
        samples.size(), u(out.accepted_structural_sequence), u(out.completed_structural_sequence), u(out.rendered_frames),
        out.on_air, expected);
    passed &= out.on_air == expected;
  }
  return passed;
}

void close_discrete_eof_fences(const std::array<std::string, 2> &paths) {
  enum Case { Paused, Unassigned, Frontier, Epoch, Suppressed, Retired };
  for (const auto which : {Paused, Unassigned, Frontier, Epoch, Suppressed, Retired}) {
    constexpr uint32_t frames = block + 1, crossing = 232;
    const auto opens = sq_ffi_test_calls(0), starts = sq_ffi_test_calls(1), closes = sq_ffi_test_calls(3);
    Fixture f(paths, rate, {1, 1}, true);
    f.start(); f.stage(a); f.ready(a);
    if (which != Unassigned) { f.stage(b); f.ready(b); }
    f.control(a, SQ_TRANSPORT_SEEK_PAUSED, f.length - crossing - .5);
    f.cursors[a] = f.length - crossing - .5;
    f.render(1); f.play(a);
    const auto entry = f.poll().slots[a].transport;
    assert(entry.source_frame == f.length - crossing + .5 && entry.playing && !entry.natural_end_count);
    const auto frontier = f.last;
    if (which == Frontier || which == Suppressed) assert(sq_ffi_test_hold_signed(frames, 1) == 0);
    if (which == Frontier) {
      const auto next = f.submit(f.strip(pfl, a, 0)); // new FIFO frontier, identical PCM
      assert(next > frontier && f.poll().slots[a].transport.completed_structural_sequence == frontier);
      sq_ffi_test_finish_block();
      f.outcome(next);
    } else if (which == Suppressed) {
      const auto out = close_held(f); // after A's first pull, the gate drops every output channel
      assert(out.on_air == unavailable && out.rendered_frames == entry.rendered_frames + block);
      assert(out.slots[a].source_frame == f.length && out.slots[a].intent == SQ_TRANSPORT_TERMINAL_INTENT_ENDED);
      assert(out.completed_structural_sequence == frontier && out.accepted_structural_sequence == frontier);
      for (uint32_t i = 0; i < 4 * frames; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
      assert(sq_ffi_test_calls(3) == closes + 1);
      continue;
    } else f.callback(frames);
    for (uint32_t i = 0; i < frames; ++i) for (unsigned ch = 0; ch < 4; ++ch) {
      double want = 0;
      if (i < crossing && ch < 2) {
        const auto first = f.length - crossing + i;
        want = (sample16(a, first, ch) + sample16(a, std::min(first + 1, f.length - 1), ch)) / 65536.;
      }
      Fixture::exact(sq_ffi_test_raw_sample(4 * i + ch), want);
    }
    const auto ended = f.poll().slots[a].transport;
    assert(!ended.playing && ended.source_frame == f.length && ended.natural_end_count == 1);
    assert(ended.natural_end_source_id == ids[a] && ended.natural_end_generation == f.generations[a] &&
           ended.natural_end_traversal_revision == entry.traversal_revision && ended.natural_end_output_stream_epoch == f.epoch);
    if (which == Epoch) sq_ffi_test_next_cue_epoch(f.epoch + 1);
    for (const auto quiet : {1u, block + 1}) {
      f.callback(quiet);
      for (uint32_t i = 0; i < 4 * quiet; ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
    }
    if (which == Retired) {
      uint64_t sequence = 0;
      assert(sq_transport_detach_v2(f.host, owner, b, ids[b], f.generations[b], &sequence) == SQ_TRANSPORT_OK);
      assert(sequence == frontier + 1); // deliberately do not consume unassign
    }
    const auto out = close_final(f);
    assert(out.rendered_frames == entry.rendered_frames + frames + 1 + block + 1);
    assert(out.slots[a].intent == SQ_TRANSPORT_TERMINAL_INTENT_ENDED && out.slots[a].source_frame == f.length);
    assert(out.slots[a].traversal_revision == entry.traversal_revision);
    assert(out.slots[b].state == (which == Retired ? SQ_TRANSPORT_TERMINAL_SLOT_RETIRED :
        which == Unassigned ? SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED : SQ_TRANSPORT_TERMINAL_SLOT_CURRENT));
    assert(out.accepted_structural_sequence == frontier + (which == Retired || which == Frontier));
    assert(out.completed_structural_sequence == frontier + (which == Frontier));
    assert(out.on_air == (which == Paused || which == Unassigned ?
        static_cast<uint32_t>(SQ_TRANSPORT_TERMINAL_ON_AIR_A_NATURAL_END) : unavailable));
    assert(sq_ffi_test_calls(0) == opens + 1 && sq_ffi_test_calls(1) == starts + 1 && sq_ffi_test_calls(3) == closes + 1);
  }
  puts("discrete EOF: paused and unassigned B quiet carry; identical-PCM frontier, epoch ABA, held close and admitted retire refuse");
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
bool played_direction(const std::array<std::string, 2> &paths, uint32_t selected) {
  Played receipts;
  Fixture f(paths, rate, {1, 1}, false, block, &receipts); f.start();
  f.stage(a); const auto load_a = f.ready(a);
  f.stage(b); const auto load_b = f.ready(b);
  receipts.empty(); // loaded/acknowledged, but never played
  const auto seek = f.control(selected, SQ_TRANSPORT_SEEK_PAUSED, 8);
  f.render(1, 0, 0); f.cursors[selected] = 8;
  f.submit(f.pair(selected == a ? 0 : 1)); f.advance_ramp();
  const auto ga = selected == a ? 1 : 0, gb = 1 - ga;
  f.play(1 - selected, ga, gb); // muted but running with resident nonzero PCM
  receipts.empty();
  f.check_clocks();
  const auto first = f.rendered;
  const auto play = f.control(selected, SQ_TRANSPORT_PLAY); f.playing[selected] = true;
  assert(sq_ffi_test_hold_signed(block + 1, 3) == 0);
  assert(f.poll().slots[selected].transport.completed_structural_sequence < play);
  receipts.empty(); // Engine rendered and published snapshot, but no ACK or copy
  assert(sq_ffi_test_step_signed_split() == 0);
  assert(f.poll().slots[selected].transport.completed_structural_sequence == play);
  receipts.empty(); // first chunk ACKed and copied, entire callback still in flight
  sq_ffi_test_finish_block(); f.exact_samples(block + 1, ga, gb); f.check_clocks();
  printf("exclusive %c: exact %u returned stereo frames, moving muted peer, no pre-handback receipt\n",
      selected == a ? 'A' : 'B', block + 1);
  const auto ok = receipts.expect(selected, f.generations[selected], selected == a ? load_a : load_b, seek, play, first);
  receipts.empty();
  // Reverse the ownership: the formerly hard-muted deck earns credit on
  // the first nonzero slew sample, not when the exclusive endpoint settles.
  const auto first_slew = f.rendered;
  const auto cross_sequence = f.submit(f.pair(selected == a ? 1 : 0));
  ramp_pair(f, ga, gb, gb, ga);
  f.render(13, gb, ga); f.check_clocks();
  const auto peer = 1 - selected;
  const auto peer_load = peer == a ? load_a : load_b;
  const auto slewed = receipts.expect(peer, f.generations[peer], peer_load, peer_load, cross_sequence, first_slew);
  receipts.empty();
  assert(close_final(f).on_air == (peer == a ? a_only : b_only));
  return ok && slewed;
}

bool played_both(const std::array<std::string, 2> &paths, bool tie, bool cancels = false) {
  constexpr auto lead = 32u;
  Played receipts;
  Fixture f(paths, rate, {1, 1}, false, block, &receipts); f.start();
  f.stage(a); const auto load_a = f.ready(a);
  f.stage(b); const auto load_b = f.ready(b);
  const auto seek = f.control(b, SQ_TRANSPORT_SEEK_PAUSED, tie ? 1 : 4);
  f.render(1); f.cursors[b] = tie ? 1 : 4;
  // The two positive contributions exercise the crossfader's unity center.
  // The cancellation control leaves the mix at its original unity setting.
  if (!cancels) { f.submit(f.pair(.5)); f.advance_ramp(); }
  const double gain = cancels ? 1 : center;
  f.silent_a = f.silent_b = true;
  f.play(a, gain, gain); f.play(b, gain, gain);
  receipts.empty(); // both active but initial decoded samples are zero
  const auto first = f.rendered;
  const auto cursor = f.cursors;
  f.callback(48);
  f.samples(48, [&](uint32_t i, unsigned ch, double, double, float actual) {
    const auto pa = cursor[a] + i, pb = cursor[b] + i;
    Fixture::exact(actual, gain * (pa < lead ? 0 : tap(a, pa, ch, extent)) +
        gain * (pb < lead ? 0 : cancels ? -tap(a, pb, ch, extent) : tap(b, pb, ch, extent)));
  });
  f.check_clocks();
  printf("mixed: %s, exact 48 stereo frames with decoded silent prefix\n", cancels ? "opposing summands cancel to zero" : tie ? "same-frame A/B" : "B precedes A");
  const auto read_a = [&] { return receipts.expect(a, f.generations[a], load_a, load_a, f.last, first + lead - 2); };
  const auto read_b = [&] { return receipts.expect(b, f.generations[b], load_b, seek, f.last, first + lead - (tie ? 2 : 5)); };
  bool ok;
  if (tie) { ok = read_a(); ok = read_b() && ok; }
  else { ok = read_b(); ok = read_a() && ok; }
  receipts.empty();
  assert(close_final(f).on_air == unavailable); // not an exclusive Continue
  return ok;
}

void played_refusals(const std::array<std::string, 2> &paths) {
  Played receipts;
  Fixture f(paths, rate, {1, 1}, true, block, &receipts); f.start();
  f.stage(a); f.ready(a); f.stage(b); f.ready(b);
  f.submit(f.strip(fader, b, 0)); f.advance_ramp();
  f.submit(f.strip(pfl, b, 1)); f.phones(1, 1, 0, false, true);
  f.silent_a = true;
  f.play(a, 1, 0); f.play(b, 1, 0);
  f.phones(19, 1, 0, false, true); f.check_clocks(); receipts.empty();
  f.submit(f.strip(fader, a, 0)); f.advance_ramp();
  f.phones(block + 1, 0, 0, false, true); f.check_clocks(); receipts.empty();
  assert(close_final(f).on_air == unavailable); receipts.empty();
  puts("silent PCM, both faders down and PFL-only: nonzero returned cue with zero master, no receipts");
}

void played_missing(const std::array<std::string, 2> &paths) {
  Played receipts;
  Fixture f(paths, rate, {1, 1}, false, block, &receipts); f.length = long_extent; f.start();
  f.stage(a); f.ready(a);
  const auto end = f.poll().slots[a].file.window_end_frame;
  assert(end > 9 && end < long_extent);
  f.submit(f.strip(fader, a, 0)); f.advance_ramp();
  f.control(a, SQ_TRANSPORT_SEEK_PAUSED, end - 9); f.render(1); f.cursors[a] = end - 9;
  f.play(a, 0, 0); f.render(7, 0, 0);
  assert(f.cursors[a] == end - 1); receipts.empty();
  // The next interpolation guard is absent. Lift the fader without an
  // intervening poll or refill; transport stays admitted but produces no tap.
  const auto lifted = f.submit(f.strip(fader, a, 1));
  f.playing[a] = false; f.render(13, 0, 0);
  const auto s = f.poll().slots[a];
  assert(s.transport.playing && s.transport.source_frame == end - 1 &&
      s.transport.completed_structural_sequence == lifted && s.file.missing_pcm_frames == 13);
  receipts.empty(); close_final(f); receipts.empty();
  puts("missing interpolation guard: 13 exact silent frames after fader lift; no receipt");
}

bool played_eof(const std::array<std::string, 2> &paths) {
  Played receipts;
  Fixture f(paths, rate, {1, 1}, false, block, &receipts); f.start();
  f.stage(a); const auto load = f.ready(a); f.stage(b); f.ready(b);
  f.submit(f.pair(0)); f.advance_ramp();
  for (auto slot : {b, a}) {
    const auto traversal = f.control(slot, SQ_TRANSPORT_SEEK_PAUSED, extent - 1); f.render(1);
    const auto first = f.rendered;
    const auto play = f.control(slot, SQ_TRANSPORT_PLAY); f.callback(1); ++f.rendered;
    for (unsigned ch = 0; ch < 2; ++ch)
      Fixture::exact(sq_ffi_test_sample(ch), slot == b ? 0 : sample16(a, extent - 1, ch) / 32768.);
    const auto s = f.poll().slots[slot].transport;
    assert(!s.playing && s.source_frame == extent && s.natural_end_count == 1 &&
        s.natural_end_source_id == ids[slot] && s.natural_end_generation == f.generations[slot] &&
        s.natural_end_traversal_revision == traversal && s.natural_end_output_stream_epoch == f.epoch);
    if (slot == b) { receipts.empty(); continue; }
    // The keyed EOF is intact in both cases; only A's returned last tap earns Played.
    const auto ok = receipts.expect(a, f.generations[a], load, traversal, play, first);
    f.render(3); receipts.empty();
    assert(close_final(f).on_air == unavailable);
    puts("both keyed natural EOFs observed, but only the nonzero returned A tap credited");
    return ok;
  }
  return false;
}

bool played_replacement(const std::array<std::string, 2> &paths) {
  Played receipts;
  Fixture f(paths, rate, {1, 1}, false, block, &receipts); f.start();
  f.stage(b); const auto load = f.ready(b);
  const auto traversal = f.control(b, SQ_TRANSPORT_SEEK_PAUSED, 8); f.render(1); f.cursors[b] = 8;
  const auto gen = f.generations[b];
  const auto first = f.rendered;
  const auto play = f.control(b, SQ_TRANSPORT_PLAY); f.playing[b] = true;
  assert(sq_ffi_test_hold_signed(block + 1, 3) == 0);
  assert(sq_ffi_test_step_signed_split() == 0); // next pull already captured the old FIFO head
  receipts.empty();
  uint64_t detach = UINT64_MAX;
  const auto result = sq_transport_detach_v2(f.host, owner, b, ids[b], gen, &detach);
  f.admit(result, SQ_TRANSPORT_OK, detach);
  sq_ffi_test_finish_block(); f.exact_samples(block + 1, 0, 1);
  f.playing[b] = false; f.render(1, 0, 0); f.wait(b, SQ_TRANSPORT_FILE_DRAINED);
  const auto retired = f.poll().slots[b];
  assert(!retired.transport.source_id && retired.transport.completed_structural_sequence == detach);
  ++f.generations[b]; f.stage(b); const auto next_load = f.ready(b);
  const auto now = f.poll().slots[b];
  assert(now.file.assignment_sequence == next_load && now.transport.traversal_revision == next_load &&
      now.transport.generation == gen + 1 && now.transport.source_frame == 0 && !now.transport.playing);
  const auto first_new = f.rendered;
  f.play(b); const auto new_play = f.last;
  f.control(b, SQ_TRANSPORT_PAUSE); f.playing[b] = false; f.render(1);
  f.control(b, SQ_TRANSPORT_SEEK_PAUSED, 13); f.render(1); f.cursors[b] = 13;
  f.play(b); f.render(2); f.check_clocks();
  close_final(f);
  const auto old_ok = receipts.expect(b, gen, load, traversal, play, first);
  const auto new_ok = receipts.expect(b, gen + 1, next_load, next_load, new_play, first_new);
  receipts.empty(); // no duplicate after seek/replay; both unread receipts survived host close
  return old_ok && new_ok;
}

bool played_handback(const std::array<std::string, 2> &paths) {
  bool ok = true;
  for (bool discrete : {false, true}) {
    Played receipts;
    Fixture f(paths, rate, {1, 1}, discrete, block, &receipts); f.start();
    f.stage(a); const auto load = f.ready(a);
    const auto first = f.rendered;
    const auto play = f.control(a, SQ_TRANSPORT_PLAY); f.playing[a] = true;
    assert(sq_ffi_test_hold_signed(block + 1, 1) == 0);
    receipts.empty();
    const auto close = close_held(f);
    assert(close.on_air == unavailable && close.rendered_frames == first + block);
    if (discrete) {
      for (uint32_t i = 0; i < 4 * (block + 1); ++i) Fixture::exact(sq_ffi_test_raw_sample(i), 0);
      receipts.empty(); // the real Engine prefix was zeroed before return
    } else {
      f.exact_samples(block, 1, 0);
      for (uint32_t i = 2 * block; i < 2 * (block + 1); ++i) Fixture::exact(sq_ffi_test_sample(i), 0);
      ok = receipts.expect(a, f.generations[a], load, load, play, first) && ok;
      receipts.empty(); // uncopied tail does not prevent credit for copied stereo prefix
    }
    printf("held close %s: exact returned buffer; Continue unavailable\n", discrete ? "suppressed discrete" : "stereo prefix");
  }
  return ok;
}

bool played_reader_open() {
  Played receipts;
  sq_transport_device *host = nullptr;
  assert(sq_transport_create(owner, rate, block, &host) == SQ_TRANSPORT_OK);
  Snapshot state{};
  assert(sq_transport_poll_v2(host, owner, &state) == SQ_TRANSPORT_OK);
  const auto epoch = state.slots[a].transport.output_stream_epoch;
  assert(epoch);
  receipts.bind(host, epoch);
  assert(receipts.reader);
  const auto original = receipts.reader;
  assert(receipts.release(&receipts.reader, owner + 1) == SQ_TRANSPORT_WRONG_OWNER && receipts.reader == original);
  // Output has never opened: the live reader alone must refuse the duplicate.
  const auto duplicate = receipts.open(host, owner, epoch, &receipts.reader);
  const bool preserved = receipts.reader == original;
  printf("duplicate open: status=%d preserved=%d\n", static_cast<int>(duplicate), preserved);
  assert(duplicate == SQ_TRANSPORT_BAD_STATE);
  // Keep the actual observation separate from cleanup: on RED only this test
  // has a spare copy, so it can still prove and release the stranded reader.
  if (!preserved) receipts.reader = original;
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  constexpr float pcm[]{.125f, -.25f, .125f, -.25f};
  uint64_t load = 0, play = 0;
  assert(sq_transport_attach_pcm(host, owner, ids[a], 5, rate, pcm, 2, 1, &load) == SQ_TRANSPORT_OK && load);
  assert(sq_ffi_test_callback(1) == 0 && sq_ffi_test_sample(0) == 0 && sq_ffi_test_sample(1) == 0);
  receipts.empty();
  const sq_transport_command_v1 go{ids[a], 5, 0, 0, 0, 0, SQ_TRANSPORT_PLAY, 0};
  assert(sq_transport_control(host, owner, &go, &play) == SQ_TRANSPORT_OK && play > load);
  assert(sq_ffi_test_callback(1) == 0 && sq_ffi_test_sample(0) == pcm[0] && sq_ffi_test_sample(1) == pcm[1]);
  Close closed{};
  assert(sq_transport_close_v1(&host, owner, epoch, &closed) == SQ_TRANSPORT_OK && !host && closed.drained);
  const bool earned = receipts.expect(a, 5, load, load, play, 1);
  receipts.empty();
  assert(receipts.release(&receipts.reader, owner) == SQ_TRANSPORT_OK && !receipts.reader);
  return preserved && earned;
}

bool played_reader_destination() {
  Played receipts;
  Fixture f({}, rate, {1, 1}, false, block, &receipts);
  assert(receipts.reader);
  const auto original = receipts.reader;
  constexpr auto peer = owner + 1;
  sq_transport_device *other = nullptr;
  assert(sq_transport_create(peer, rate, block, &other) == SQ_TRANSPORT_OK);
  Snapshot other_state{};
  assert(sq_transport_poll_v2(other, peer, &other_state) == SQ_TRANSPORT_OK);
  const auto epoch = other_state.slots[a].transport.output_stream_epoch;
  assert(epoch && epoch != f.epoch);
  // Even a different vacant host must not replace a caller's occupied output.
  auto destination = original;
  const auto wrong_owner = receipts.open(other, owner, epoch, &destination);
  const bool owner_preserved = destination == original;
  destination = original;
  const auto stale = receipts.open(other, peer, f.epoch, &destination);
  const bool epoch_preserved = destination == original;
  destination = original;
  const auto occupied = receipts.open(other, peer, epoch, &destination);
  const bool occupied_preserved = destination == original;
  printf("occupied output: wrong owner=%d preserved=%d stale epoch=%d preserved=%d valid peer=%d preserved=%d\n",
      static_cast<int>(wrong_owner), owner_preserved, static_cast<int>(stale), epoch_preserved,
      static_cast<int>(occupied), occupied_preserved);
  assert(wrong_owner == SQ_TRANSPORT_WRONG_OWNER && stale == SQ_TRANSPORT_STALE_EPOCH);
  // If a regression admitted the occupied call, release that new handle too.
  if (occupied == SQ_TRANSPORT_OK) assert(receipts.release(&destination, peer) == SQ_TRANSPORT_OK && !destination);
  Played::Reader *fresh = nullptr;
  assert(receipts.open(other, peer, epoch, nullptr) == SQ_TRANSPORT_INVALID);
  const auto first = receipts.open(other, peer, epoch, &fresh);
  const bool opened = first == SQ_TRANSPORT_OK && fresh;
  printf("null-initialized peer first open: status=%d opened=%d\n", static_cast<int>(first), opened);
  assert(sq_transport_close(&other, peer) == SQ_TRANSPORT_OK && !other);
  if (fresh) assert(receipts.release(&fresh, peer) == SQ_TRANSPORT_OK && !fresh);
  return owner_preserved && epoch_preserved && occupied == SQ_TRANSPORT_BAD_STATE && occupied_preserved && opened;
}

bool played_discrete(const std::array<std::string, 2> &paths, bool compare_predecessor) {
  Played receipts;
  receipts.compare_predecessor = compare_predecessor;
  Fixture f(paths, rate, {1, 1}, true, block, &receipts); f.start();
  f.stage(a); f.ready(a); f.stage(b); const auto load = f.ready(b);
  const auto traversal = f.control(b, SQ_TRANSPORT_SEEK_PAUSED, 8);
  f.phones(1, 0, 1, false, false); f.cursors[b] = 8;
  f.submit(f.pair(1)); f.advance_ramp(); // A hard-muted on master, B at unity
  f.submit(f.strip(pfl, a, 1)); f.phones(1, 0, 1, true, false);
  const auto cue_play = f.control(a, SQ_TRANSPORT_PLAY); f.playing[a] = true;
  f.phones(1, 0, 1, true, false);
  f.check_clocks(); receipts.empty(); // A is already playing, but only on phones

  constexpr auto frames = block + 1;
  const auto first = f.rendered;
  const auto play = f.control(b, SQ_TRANSPORT_PLAY); f.playing[b] = true;
  assert(sq_ffi_test_hold_signed(frames, 3) == 0);
  const auto held = f.poll().slots[b].transport;
  assert(held.rendered_frames == first + block && held.completed_structural_sequence == cue_play);
  receipts.empty(); // first pull published, not yet ACKed or copied
  assert(sq_ffi_test_step_signed_split() == 0);
  const auto prefix = f.poll().slots[b].transport;
  assert(prefix.rendered_frames == first + block && prefix.completed_structural_sequence == play);
  receipts.empty(); // ACKed and copied prefix, but no whole callback return

  sq_ffi_test_finish_block();
  f.pfl_samples(frames, 0, 1, true, false); f.check_clocks();
  printf("discrete: exact %u returned frames, B master and A phones, no receipt while held\n", frames);
  const auto ok = receipts.expect(b, f.generations[b], load, traversal, play, first);
  receipts.empty(); // no A receipt and no second B receipt
  f.phones(1, 0, 1, true, false); receipts.empty(); // same assignment stays credited once
  close_final(f); receipts.empty();
  return ok;
}

void played_saturation() {
  Played receipts;
  Fixture f({}, rate, {1, 1}, false, block, &receipts);
  assert(receipts.reader); // successor-only capacity/control check
  f.start();
  constexpr float pcm[]{.125f, -.25f, .125f, -.25f};
  bool ok = true;
  const auto step = [&](uint64_t gen) {
    uint64_t seq = 0;
    assert(sq_transport_attach_pcm(f.host, owner, ids[a], gen, rate, pcm, 2, 1, &seq) == SQ_TRANSPORT_OK);
    f.admit(SQ_TRANSPORT_OK, SQ_TRANSPORT_OK, seq);
    f.callback(1); Fixture::exact(sq_ffi_test_sample(0), 0);
    f.control(a, SQ_TRANSPORT_PLAY);
    f.callback(1); Fixture::exact(sq_ffi_test_sample(0), pcm[0]); Fixture::exact(sq_ffi_test_sample(1), pcm[1]);
  };
  for (uint64_t gen = 1; gen <= 65; ++gen) { f.generations[a] = gen; step(gen); }
  for (uint64_t gen = 1; gen <= 64; ++gen)
    ok = receipts.expect(a, gen, gen * 2 - 1, gen * 2 - 1, gen * 2, gen * 2 - 1) && ok;
  assert(ok); receipts.empty(SQ_TRANSPORT_EXHAUSTED);
  f.generations[a] = 66; step(66); receipts.empty(SQ_TRANSPORT_EXHAUSTED);
  close_final(f); receipts.empty(SQ_TRANSPORT_EXHAUSTED);
}
}

int main(int argc, char **argv) {
  assert(argc == 3 || argc == 4);
  const std::string test(argv[2]);
  const bool compare_predecessor = argc == 4 && std::strcmp(argv[3], "--compare-predecessor") == 0;
  constexpr std::array performance_cases{"stem_cue_A", "stem_cue_B", "stem_rim_A", "stem_rim_B", "stem_top_A", "stem_top_B", "stem_range_A", "stem_range_B"};
  if (std::find(performance_cases.begin(), performance_cases.end(), test) != performance_cases.end()) {
    wet_performance(argv[1], test, argc == 4 ? argv[3] : nullptr);
    return 0;
  }
  constexpr std::array release_cases{
      "close_release_a_end", "close_release_a_cancel", "close_release_b_end", "close_release_b_cancel",
      "close_release_mixed", "close_release_forward_unsettled", "close_release_settled_a", "close_release_settled_b",
      "close_release_base_pace", "close_release_rim_return", "close_release_muted_peer",
      "close_release_split_end", "close_release_split_cancel", "close_release_split_later"};
  constexpr std::array split_boundary_cases{
      "close_master_split_mixed", "close_master_split_frontier", "close_master_split_traversal",
      "close_master_split_route", "close_master_split_retire", "close_master_split_silent_prefix"};
  constexpr std::array peer_eof_cases{
      "close_quantum_peer_eof_later", "close_quantum_peer_eof_late_a",
      "close_quantum_peer_eof_same", "close_quantum_peer_eof_earlier",
      "close_quantum_peer_eof_pfl", "close_quantum_peer_eof_peer_master",
      "close_quantum_peer_eof_stereo"};
  const auto listed = [&](const auto &cases) {
    return std::find(cases.begin(), cases.end(), test) != cases.end();
  };
  const bool release = listed(release_cases), split_boundary = listed(split_boundary_cases);
  const bool peer_eof = listed(peer_eof_cases);
  if ((test.rfind("close_quantum_peer_eof_", 0) == 0 && !peer_eof) ||
      (test.rfind("close_release_", 0) == 0 && !release) ||
      (test.rfind("close_master_split_", 0) == 0 && !split_boundary &&
          test != "close_master_split_a" && test != "close_master_split_b")) {
    std::fprintf(stderr, "unknown mixer transport case: %s\n", test.c_str());
    return 2;
  }
  constexpr std::array played_cases{
      "played_a", "played_b", "played_both", "played_order", "played_cancel", "played_refusals",
      "played_missing", "played_eof", "played_replacement", "played_handback", "played_discrete",
      "played_saturation", "played_reader_open", "played_reader_destination"};
  if (test.rfind("played_", 0) == 0 && !listed(played_cases)) {
    std::fprintf(stderr, "unknown mixer transport case: %s\n", test.c_str());
    return 2;
  }
  constexpr std::array vacant_cases{
      "stereo", "retained", "replace", "replace_quad", "truncate_stereo", "split_stereo", "suppress_quad",
      "occupied", "eof", "stale_a", "stale_b", "staged", "stage_aba", "phones_only", "pending", "retry", "played"};
  constexpr char vacant_prefix[] = "vacant_continue_";
  const bool vacant = test.rfind(vacant_prefix, 0) == 0;
  const auto vacant_mode = vacant ? test.substr(sizeof(vacant_prefix) - 1) : std::string{};
  constexpr char wet_prefix[] = "wet_return_";
  const bool wet = test.rfind(wet_prefix, 0) == 0;
  const auto wet_mode = wet ? test.substr(sizeof(wet_prefix) - 1) : std::string{};
  if (wet && !wet_return_case(wet_mode)) return 2;
  constexpr char taper_prefix[] = "wet_taper_";
  const bool taper = test.rfind(taper_prefix,0) == 0;
  const auto taper_mode = taper ? test.substr(sizeof(taper_prefix)-1) : std::string{};
  if (taper && !wet_taper_case(taper_mode)) return 2;
  if (vacant && std::find(vacant_cases.begin(), vacant_cases.end(), vacant_mode) == vacant_cases.end()) return 2;
  if (argc == 4 && !(compare_predecessor && (test == "played_discrete" || vacant_positive(vacant_mode)))) return 2;
  std::string dir = std::string(argv[1]) + "/host-mixer-XXXXXX";
  assert(mkdtemp(dir.data()));
  const std::array<std::string, 2> paths{dir + "/a.wav", dir + "/b.wav"};
  const auto length = test == "close_master_window" || test == "played_missing" ? long_extent : extent;
  const auto lead = test == "played_both" || test == "played_order" || test == "played_cancel" ? 32u : 0u;
  constexpr std::array<int, 2> loud_a{28672, -8192}, loud_b{20480, 20480};
  const bool loud = test == "headroom" || test == "pfl_blend_peak" || test == "pfl_blend_meters";
  wav(paths[a], a, rate, test == "played_refusals", length, lead, false,
      loud ? &loud_a : nullptr);
  wav(paths[b], b, (test == "neutral" || test == "close_race") ? rate / 2 : rate,
      test == "close_master_silence", length, lead, test == "played_cancel",
      loud ? &loud_b : nullptr);
  bool passed = true;
  int vacant_status = 0;
  if (vacant_mode == "played") {
    for (const std::string mode : {"replace", "split_stereo", "truncate_stereo", "suppress_quad"}) {
      if (mode == "split_stereo") wav(paths[a], a, rate, false, extent, played_cutoff_lead);
      Played receipts;
      passed = vacant_continue(paths, mode, argv[1], false, &receipts) == 0 && passed;
    }
  } else if (vacant) vacant_status = vacant_continue(paths, vacant_mode, argv[1], compare_predecessor);
  else if (test == "music_jumps") music_jumps(paths);
  else if (test == "meters") meters(paths);
  else if (test == "meter_hold") meter_hold(paths);
  else if (test == "crossfader") crossfader(paths);
  else if (test == "headroom") { headroom(paths); headroom_spectrum(paths); }
  else if (test == "signed_stem_windows") signed_stem_windows(paths);
  else if (wet) wet_return(paths, wet_mode);
  else if (taper) wet_taper(paths, taper_mode);
  else if (test == "strips") strips(paths);
  else if (test == "strip_gain") passed = strip_gain(paths);
  else if (test == "custody") custody(paths);
  else if (test == "neutral") neutral(paths);
  else if (test == "stereo_pfl_refused") stereo_pfl_refused(paths);
  else if (test == "pfl_exact") pfl_exact(paths);
  else if (test == "pfl_blend") pfl_blend(paths);
  else if (test == "pfl_blend_peak") pfl_blend_peak(paths);
  else if (test == "pfl_blend_meters") pfl_blend_meters(paths);
  else if (test == "pfl_replacement") pfl_replacement(paths);
  else if (test == "pfl_refusal") pfl_refusal(paths);
  else if (test == "pfl_route") pfl_route(paths);
  else if (test == "close_master_pfl") close_master_pfl(paths);
  else if (test == "close_discrete_eof_fences") close_discrete_eof_fences(paths);
  else if (peer_eof) passed = close_quantum_peer_eof(paths, test);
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
  else if (test == "played_a" || test == "played_b") passed = played_direction(paths, test == "played_a" ? a : b);
  else if (test == "played_both" || test == "played_order" || test == "played_cancel")
    passed = played_both(paths, test != "played_order", test == "played_cancel");
  else if (test == "played_refusals") played_refusals(paths);
  else if (test == "played_missing") played_missing(paths);
  else if (test == "played_eof") passed = played_eof(paths);
  else if (test == "played_replacement") passed = played_replacement(paths);
  else if (test == "played_handback") passed = played_handback(paths);
  else if (test == "played_discrete") passed = played_discrete(paths, compare_predecessor);
  else if (test == "played_saturation") played_saturation();
  else if (test == "played_reader_open") passed = played_reader_open();
  else if (test == "played_reader_destination") passed = played_reader_destination();
  else assert(false);
  assert(unlink(paths[a].c_str()) == 0 && unlink(paths[b].c_str()) == 0 && rmdir(dir.c_str()) == 0);
  return passed ? vacant_status : 1;
}
