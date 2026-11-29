#include "soundq_transport_device.h"
#include "sq_file_decoder.h"

#include <algorithm>
#include <cassert>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <fcntl.h>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

extern "C" {
int32_t sq_ffi_test_callback(uint32_t);
float sq_ffi_test_sample(uint32_t);
int32_t sq_ffi_test_hold_signed(uint32_t, unsigned);
void sq_ffi_test_finish_block();
void sq_ffi_test_hold_file_read(unsigned);
unsigned sq_ffi_test_entered_file_read();
uint64_t sq_ffi_test_play_file_peer(sq_transport_device *, const float *, uint32_t);
}

namespace {
constexpr uint64_t owner = 51, identity = 93;
constexpr uint32_t page = SQ_TRANSPORT_FILE_PAGE_FRAMES, extent = 12 * page + 137;
constexpr uint32_t rate = 44100;
using Clock = std::chrono::steady_clock;
sq_transport_device *host = nullptr;
uint64_t generation = 1;
static_assert(extent > SQ_TRANSPORT_FILE_PCM_CAP_FRAMES);
static_assert(sizeof(sq_transport_file_state_v1) == 88);

int16_t pcm(uint64_t frame, unsigned channel) {
  return static_cast<int16_t>(500 + (frame * (channel ? 67 : 29) + channel * 8341) % 20000);
}
void little(FILE *f, uint32_t bits, unsigned bytes) {
  for (unsigned n = 0; n < bytes; ++n) assert(fputc((bits >> (8 * n)) & 255, f) != EOF);
}
void make_wav(const std::string &path, uint32_t len = extent, bool late_error = false) {
  const uint32_t block = late_error ? 8 : 4;
  FILE *f = fopen(path.c_str(), "wb"); assert(f);
  assert(fwrite("RIFF", 1, 4, f) == 4); little(f, 36 + len * block, 4);
  assert(fwrite("WAVEfmt ", 1, 8, f) == 8); little(f, 16, 4);
  little(f, late_error ? 3 : 1, 2); little(f, 2, 2);
  little(f, rate, 4); little(f, rate * block, 4); little(f, block, 2); little(f, block * 4, 2);
  assert(fwrite("data", 1, 4, f) == 4); little(f, len * block, 4);
  for (uint32_t i = 0; i < len; ++i) for (unsigned ch = 0; ch < 2; ++ch) {
    if (late_error) little(f, i >= 8 * page ? 0x7fc00000 : 0x3e800000, 4);
    else little(f, static_cast<uint16_t>(pcm(i, ch)), 2);
  }
  assert(fclose(f) == 0);
}
void callback(uint32_t frames = 1) { assert(sq_ffi_test_callback(frames) == 0); }
void silent(uint32_t frames) {
  callback(frames);
  for (uint32_t i = 0; i < frames * 2; ++i) assert(sq_ffi_test_sample(i) == 0);
}
void near(double actual, double expected) {
  if (std::abs(actual - expected) > 1e-6 || !std::isfinite(actual)) {
    fprintf(stderr, "expected %.9f got %.9f\n", expected, actual);
    assert(false);
  }
}
void waveform(uint32_t out, double frame, double gain = 1, const float *peer = nullptr) {
  const auto first = static_cast<uint64_t>(frame);
  const auto second = std::min<uint64_t>(first + 1, extent - 1);
  for (unsigned ch = 0; ch < 2; ++ch) {
    const double t = frame - first;
    const double file = gain * (pcm(first, ch) * (1 - t) + pcm(second, ch) * t) / 32768.0;
    near(sq_ffi_test_sample(out * 2 + ch), file + (peer ? peer[out * 2 + ch] : 0));
  }
}
sq_transport_file_state_v1 poll() {
  sq_transport_file_state_v1 state{};
  assert(sq_transport_file_poll(host, owner, &state) == SQ_TRANSPORT_OK);
  assert(state.window_end_frame >= state.window_first_frame);
  assert(state.window_end_frame - state.window_first_frame <= 4 * page);
  return state;
}
sq_transport_snapshot_v1 snap() {
  sq_transport_snapshot_v1 state{};
  assert(sq_transport_snapshot(host, owner, &state) == SQ_TRANSPORT_OK);
  return state;
}
template <typename Predicate> void await_worker(Predicate predicate) {
  const auto deadline = Clock::now() + std::chrono::seconds(3);
  while (!predicate()) {
    assert(Clock::now() < deadline);
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
}
uint64_t command(uint32_t op, double value = 0, uint64_t gesture = 0, uint64_t order = 0,
                 sq_transport_result expected = SQ_TRANSPORT_OK) {
  sq_transport_command_v1 c{identity, generation, gesture, order, 0, value, op, 0};
  uint64_t seq = UINT64_MAX;
  const auto got = sq_transport_control(host, owner, &c, &seq);
  if (got != expected) fprintf(stderr, "command %u: expected %u got %u\n", op, expected, got);
  assert(got == expected);
  assert(expected == SQ_TRANSPORT_OK ? seq > 0 : seq == 0);
  return seq;
}
sq_transport_file_state_v1 wait_for(uint32_t phase) {
  const auto deadline = Clock::now() + std::chrono::seconds(5);
  do {
    const auto s = poll();
    if (s.phase == phase) return s;
    callback();
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  } while (Clock::now() < deadline);
  const auto s = poll();
  fprintf(stderr, "file phase expected %u got %u decoder %d\n", phase, s.phase, s.decoder_status);
  assert(false); return {};
}
void open_output() {
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
}
void start() {
  assert(sq_transport_create(owner, rate, 256, &host) == SQ_TRANSPORT_OK);
  open_output();
}
void close_host() { assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host); }
sq_transport_file_state_v1 attach(const std::string &wav) {
  assert(sq_transport_attach_file(host, owner, identity, generation, wav.c_str(), 1) == SQ_TRANSPORT_OK);
  const auto state = wait_for(SQ_TRANSPORT_FILE_READY);
  assert(state.source_id == identity && state.generation == generation);
  assert(state.source_rate_hz == rate && state.source_frames == extent);
  assert(state.assignment_sequence && state.assignment_sequence == snap().completed_structural_sequence);
  assert(!snap().playing && snap().source_frame == 0);
  return state;
}
void callback_with_window(uint32_t frames, double first, double last) {
  const auto lo = static_cast<uint64_t>(std::min({first, last, double(extent - 1)}));
  const auto hi = std::min(static_cast<uint64_t>(std::max(first, last)) + 1, uint64_t{extent - 1});
  const auto committed = poll();
  uint64_t replacement = 0;
  if (lo < committed.window_first_frame || hi >= committed.window_end_frame) {
    // Don't advance the fake clock while the real decoder catches up. A poll
    // may have queued the replacement already; only this test drives callbacks.
    await_worker([&] {
      const auto state = poll();
      assert(state.phase == SQ_TRANSPORT_FILE_READY || state.phase == SQ_TRANSPORT_FILE_BUFFERING);
      const auto s = snap();
      if (s.accepted_structural_sequence == s.completed_structural_sequence) return false;
      replacement = s.accepted_structural_sequence;
      return true;
    });
  }
  callback(frames);
  if (replacement) {
    assert(snap().completed_structural_sequence == replacement);
    const auto covered = poll();
    assert(covered.window_first_frame <= lo && hi < covered.window_end_frame);
  }
}
void scratch(double cursor, int direction, uint64_t gesture, uint32_t blocks) {
  command(SQ_TRANSPORT_SEEK_PAUSED, cursor); silent(1);
  assert(snap().source_frame == cursor);
  wait_for(SQ_TRANSPORT_FILE_READY);
  command(SQ_TRANSPORT_TOP_BEGIN, 0, gesture, 1); silent(1);
  const auto stationary = poll();
  assert(stationary.flags & SQ_TRANSPORT_FILE_HELD_ZERO);
  assert(!(stationary.flags & SQ_TRANSPORT_FILE_NO_DATA));
  unsigned crossed = 0;
  for (uint32_t block = 0; block < blocks; ++block) {
    if (block % 4 == 0) {
      while (snap().accepted_structural_sequence != snap().completed_structural_sequence) {
        assert(block > 0);
        callback(); waveform(0, cursor); cursor += direction;
      }
      command(SQ_TRANSPORT_TOP_MOVE, direction, gesture, 2 + block / 4);
    }
    // Monotone motion in this block; the initial ramp moves no farther than
    // the target speed. All actual positions and levels are checked below.
    callback_with_window(192, cursor, cursor + 191 * direction);
    for (uint32_t i = 0; i < 192; ++i) {
      const auto speed = direction * (block ? 1.0 : std::min(1.0, (i + 1) / 128.0));
      waveform(i, cursor, std::min(1.0, std::abs(speed)));
      const auto before = static_cast<uint64_t>(cursor) / page;
      cursor += speed;
      crossed += before != static_cast<uint64_t>(cursor) / page;
    }
    assert(snap().source_frame == cursor);
    assert(poll().missing_pcm_frames == 0);
  }
  assert(crossed);
  if (blocks > 2) assert(crossed >= 3);
  while (snap().accepted_structural_sequence != snap().completed_structural_sequence) {
    callback(); waveform(0, cursor); cursor += direction;
  }
  command(SQ_TRANSPORT_TOP_END, 0, gesture, 2 + (blocks + 3) / 4); silent(1);
  near(snap().source_frame, cursor);
  assert(!snap().playing && snap().rate == 1);
}
void whole(const std::string &wav) {
  start();
  const auto initial = attach(wav);
  assert(initial.window_first_frame == 0 && initial.window_end_frame == 4 * page);
  command(SQ_TRANSPORT_PLAY);
  for (uint32_t from = 0; from < extent; from += 256) {
    callback_with_window(256, from, from + 255);
    for (uint32_t i = 0; i < 256; ++i) {
      if (from + i < extent) waveform(i, from + i);
      else for (unsigned ch = 0; ch < 2; ++ch) assert(sq_ffi_test_sample(i * 2 + ch) == 0);
    }
    assert(poll().missing_pcm_frames == 0);
  }
  const auto eof = snap();
  assert(eof.source_frame == extent && !eof.playing && eof.natural_end_count == 1);
  assert(eof.natural_end_source_id == identity && eof.natural_end_generation == generation);
  assert(eof.natural_end_traversal_revision == initial.assignment_sequence &&
      eof.natural_end_output_stream_epoch == eof.output_stream_epoch);
  const auto tail = poll();
  assert(tail.window_first_frame >= 8 * page && tail.window_end_frame == extent);
  // Reacquire evicted samples in both directions at fractional tap positions.
  scratch(4 * page - 47.25, 1, 100, 2);
  scratch(9 * page + 47.25, -4, 101, 75);
  assert(snap().natural_end_count == 1);
  close_host();
}
void starvation(const std::string &wav) {
  start(); attach(wav);
  command(SQ_TRANSPORT_PLAY);
  for (uint32_t from = 0; from < 4 * page - 1;) {
    const auto n = std::min(256u, 4 * page - 1 - from);
    callback(n); waveform(n - 1, from + n - 1); from += n;
  }
  sq_ffi_test_hold_file_read(2);
  const auto held_at = 4 * page - 1;
  silent(17); // the left tap exists, its right neighbor does not
  auto s = poll();
  assert(s.phase == SQ_TRANSPORT_FILE_BUFFERING && s.flags == SQ_TRANSPORT_FILE_NO_DATA);
  assert(s.missing_pcm_frames == 17 && snap().source_frame == held_at && snap().playing);
  await_worker([] { return sq_ffi_test_entered_file_read() == 2; });
  silent(3); assert(poll().missing_pcm_frames == 20);
  sq_ffi_test_hold_file_read(0);
  const auto previous_seq = snap().accepted_structural_sequence;
  await_worker([&] { poll(); return snap().accepted_structural_sequence > previous_seq; });
  // Publication of the replacing snapshot is not storage retirement.
  assert(sq_ffi_test_hold_signed(11, 3) == 0);
  assert(poll().window_first_frame == 0);
  assert(snap().completed_structural_sequence == previous_seq);
  assert(snap().source_frame == held_at + 11);
  sq_ffi_test_finish_block();
  for (uint32_t i = 0; i < 11; ++i) waveform(i, held_at + i);
  s = poll();
  assert(s.phase == SQ_TRANSPORT_FILE_READY && !s.flags && s.missing_pcm_frames == 20);
  assert(s.window_first_frame == 2 * page);
  close_host();
}
uint64_t detach(sq_transport_result expected = SQ_TRANSPORT_OK) {
  uint64_t sequence = UINT64_MAX;
  assert(sq_transport_detach_file(host, owner, identity, generation, &sequence) == expected);
  return sequence;
}
void check_closed(int fd) { errno = 0; assert(fcntl(fd, F_GETFD) == -1 && errno == EBADF); }
void custody(const std::string &wav, const std::string &fd_wav) {
  assert(sq_transport_create(owner, rate, 256, &host) == SQ_TRANSPORT_OK);
  int fd = open(wav.c_str(), O_RDONLY | O_CLOEXEC); assert(fd >= 0);
  assert(sq_transport_attach_file_fd(host, owner + 1, identity, generation, fd, 1) == SQ_TRANSPORT_WRONG_OWNER);
  check_closed(fd);
  sq_ffi_test_hold_file_read(1);
  fd = open(wav.c_str(), O_RDONLY | O_CLOEXEC); assert(fd >= 0);
  assert(sq_transport_attach_file_fd(host, owner, identity, generation, fd, 1) == SQ_TRANSPORT_OK);
  await_worker([] { return sq_ffi_test_entered_file_read() == 1; });
  assert(poll().phase == SQ_TRANSPORT_FILE_PREPARING && snap().source_id == 0);
  assert(detach() == 0);
  assert(poll().phase == SQ_TRANSPORT_FILE_DRAINING);
  assert(sq_transport_attach_file(host, owner, identity, generation + 1, wav.c_str(), 1) == SQ_TRANSPORT_BUSY);
  sq_ffi_test_hold_file_read(0);
  await_worker([] { return poll().phase == SQ_TRANSPORT_FILE_DRAINED; });
  check_closed(fd);
  assert(poll().flags == SQ_TRANSPORT_FILE_WORKER_JOINED && !poll().assignment_sequence);
  assert(sq_transport_attach_file(host, owner, identity, generation, wav.c_str(), 1) == SQ_TRANSPORT_STALE_SOURCE);

  ++generation;
  assert(sq_transport_attach_file(host, owner, identity, generation, wav.c_str(), 1) == SQ_TRANSPORT_OK);
  // A decoder-primed witness must arrive without opening or pumping output.
  await_worker([] { return poll().source_frames != 0; });
  const auto primed = poll();
  assert(primed.source_frames == extent && primed.source_rate_hz == rate);
  assert(primed.source_id == identity && primed.generation == generation);
  assert(primed.phase == SQ_TRANSPORT_FILE_PRIMED && !primed.assignment_sequence);
  assert(!primed.window_end_frame && !snap().transport_flags && !snap().rendered_frames);
  open_output();
  const auto bound = wait_for(SQ_TRANSPORT_FILE_READY);
  assert(bound.assignment_sequence && bound.source_frames == primed.source_frames);
  assert(bound.source_id == primed.source_id && bound.generation == primed.generation);
  assert(!snap().playing && snap().source_frame == 0);
  const auto primed_retire = detach();
  assert(primed_retire > bound.assignment_sequence);
  assert(wait_for(SQ_TRANSPORT_FILE_DRAINED).retire_sequence == primed_retire);
  assert(poll().flags == SQ_TRANSPORT_FILE_WORKER_JOINED && !snap().source_id);

  ++generation;
  make_wav(fd_wav);
  fd = open(fd_wav.c_str(), O_RDONLY | O_CLOEXEC); assert(fd >= 0);
  assert(unlink(fd_wav.c_str()) == 0); // exclusively retained file, no path reopens
  assert(sq_transport_attach_file_fd(host, owner, identity, generation, fd, 1) == SQ_TRANSPORT_OK);
  assert(wait_for(SQ_TRANSPORT_FILE_READY).source_frames == extent);
  const auto seek = command(SQ_TRANSPORT_SEEK_PAUSED, 10 * page + .5); silent(1);
  sq_ffi_test_hold_file_read(2);
  assert(poll().flags & SQ_TRANSPORT_FILE_NO_DATA);
  command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BUSY);
  await_worker([] { return sq_ffi_test_entered_file_read() == 2; });
  const auto retiring = detach(); assert(retiring > seek);
  silent(2);
  assert(snap().completed_structural_sequence == retiring && !snap().source_id);
  assert(poll().phase == SQ_TRANSPORT_FILE_DRAINING && !poll().flags);
  assert(sq_transport_attach_file(host, owner, identity, generation + 1, wav.c_str(), 1) == SQ_TRANSPORT_BUSY);
  sq_ffi_test_hold_file_read(0);
  assert(wait_for(SQ_TRANSPORT_FILE_DRAINED).retire_sequence == retiring);
  check_closed(fd);

  ++generation;
  const auto installed = attach(wav);
  assert(installed.generation == generation && installed.assignment_sequence > retiring);
  const auto retire2 = detach(); assert(retire2 > installed.assignment_sequence);
  assert(sq_ffi_test_hold_signed(7, 3) == 0);
  await_worker([] { return poll().flags == SQ_TRANSPORT_FILE_WORKER_JOINED; });
  assert(poll().phase == SQ_TRANSPORT_FILE_DRAINING && !snap().source_id);
  assert(snap().completed_structural_sequence < retire2);
  assert(sq_transport_attach_file(host, owner, identity, generation + 1, wav.c_str(), 1) == SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block();
  assert(poll().phase == SQ_TRANSPORT_FILE_DRAINED);
  // Legacy PCM succeeds after real drain, not before it.
  const float pcm_source[] = {.25f, -.5f, .5f, -.25f};
  uint64_t seq = 0; ++generation;
  assert(sq_transport_attach_pcm(host, owner, identity, generation, rate, pcm_source, 2, 1, &seq) == SQ_TRANSPORT_OK);
  silent(1); command(SQ_TRANSPORT_PLAY); callback(2);
  assert(sq_ffi_test_sample(0) == .25f && sq_ffi_test_sample(3) == -.25f);
  close_host();
}
void failures(const std::string &base, const std::string &wav) {
  start(); generation = 1;
  const std::string bad = base + "/late.wav", too_big = base + "/too-big", link = base + "/link.wav";
  assert(poll().phase == SQ_TRANSPORT_FILE_NONE);
  assert(sq_transport_attach_file(host, owner, identity, generation, "https://fixture.invalid/a", 1) == SQ_TRANSPORT_INVALID);
  const std::string long_path = "/" + std::string(SQ_TRANSPORT_FILE_MAX_PATH_BYTES, 'a');
  assert(sq_transport_attach_file(host, owner, identity, generation, long_path.c_str(), 1) == SQ_TRANSPORT_INVALID);
  assert(symlink(wav.c_str(), link.c_str()) == 0);
  assert(sq_transport_attach_file(host, owner, identity, generation, link.c_str(), 1) == SQ_TRANSPORT_OK);
  assert(wait_for(SQ_TRANSPORT_FILE_FAILED).decoder_status == SQ_FILE_IO);
  assert(detach() == 0); wait_for(SQ_TRANSPORT_FILE_DRAINED); ++generation;
  assert(unlink(link.c_str()) == 0);
  int fd = open(too_big.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600); assert(fd >= 0);
  assert(ftruncate(fd, SQ_TRANSPORT_FILE_MAX_BYTES + 1ll) == 0 && close(fd) == 0);
  auto check_oversize = [&] {
    const auto s = wait_for(SQ_TRANSPORT_FILE_FAILED);
    assert(s.generation == generation && s.decoder_status == SQ_FILE_LIMIT && !s.assignment_sequence);
    assert(s.failure_frame == UINT64_MAX && !s.source_frames && !s.source_rate_hz);
    assert(detach() == 0); wait_for(SQ_TRANSPORT_FILE_DRAINED); ++generation;
  };
  assert(sq_transport_attach_file(host, owner, identity, generation, too_big.c_str(), 1) == SQ_TRANSPORT_OK);
  check_oversize();
  fd = open(too_big.c_str(), O_RDONLY | O_CLOEXEC); assert(fd >= 0);
  assert(sq_transport_attach_file_fd(host, owner, identity, generation, fd, 1) == SQ_TRANSPORT_OK);
  check_oversize(); check_closed(fd);
  assert(unlink(too_big.c_str()) == 0);
  fd = open(wav.c_str(), O_RDONLY); assert(fd >= 0);
  assert(sq_transport_attach_file_fd(host, owner, identity, generation, fd, 1) == SQ_TRANSPORT_OK);
  assert(wait_for(SQ_TRANSPORT_FILE_FAILED).decoder_status == SQ_FILE_INVALID_ARGUMENT);
  assert(detach() == 0); wait_for(SQ_TRANSPORT_FILE_DRAINED); ++generation; check_closed(fd);
  make_wav(bad, extent, true);
  const auto initial = attach(bad);
  command(SQ_TRANSPORT_PLAY); callback(9); assert(sq_ffi_test_sample(16) == .25f);
  command(SQ_TRANSPORT_PAUSE); silent(1);
  command(SQ_TRANSPORT_SEEK_PAUSED, 10 * page); silent(1);
  const auto failed = wait_for(SQ_TRANSPORT_FILE_FAILED);
  assert(failed.source_id == identity && failed.generation == generation);
  assert(failed.assignment_sequence == initial.assignment_sequence && failed.source_frames == extent);
  assert(failed.decoder_status == SQ_FILE_DECODE && failed.failure_frame == 9 * page);
  silent(12); command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BAD_STATE);
  assert(!snap().playing && !snap().natural_end_count);
  assert(detach() != 0);
  assert(wait_for(SQ_TRANSPORT_FILE_DRAINED).decoder_status == SQ_FILE_DECODE);
  ++generation; attach(wav);
  command(SQ_TRANSPORT_PLAY); callback(11); waveform(10, 10);
  close_host(); assert(unlink(bad.c_str()) == 0);
}
void seek_race(const std::string &wav) {
  start(); attach(wav);
  sq_ffi_test_hold_file_read(2);
  command(SQ_TRANSPORT_SEEK_PAUSED, 9 * page + .25); silent(1);
  assert(poll().flags == SQ_TRANSPORT_FILE_NO_DATA);
  await_worker([] { return sq_ffi_test_entered_file_read() == 2; });
  const double returned = 2 * page + .25;
  const auto seek_back = command(SQ_TRANSPORT_SEEK_PAUSED, returned); silent(1);
  assert(poll().phase == SQ_TRANSPORT_FILE_READY);
  sq_ffi_test_hold_file_read(0);
  await_worker([&] { poll(); return snap().accepted_structural_sequence > seek_back; });
  silent(1);
  const auto settled = poll();
  assert(settled.phase == SQ_TRANSPORT_FILE_READY && settled.window_first_frame == page);
  assert(settled.window_end_frame == 5 * page && snap().source_frame == returned);
  command(SQ_TRANSPORT_PLAY); callback(9); waveform(0, returned); waveform(8, returned + 8);
  close_host();
}
enum class ReverseCrossing { BeforeReplacement, DuringReplacement, PendingMove };
void stale_window(const std::string &wav, ReverseCrossing crossing) {
  start();
  const auto initial = attach(wav);
  const bool pending_move = crossing == ReverseCrossing::PendingMove;
  const bool crossed_early = crossing == ReverseCrossing::BeforeReplacement;
  const double start_frame = page + (pending_move ? .5 : crossed_early ? 64.5 : 65.);
  // Demand a forward window that drops page zero, but keep decoding at a
  // real worker barrier while a paused seek returns to its left edge.
  sq_ffi_test_hold_file_read(2);
  command(SQ_TRANSPORT_SEEK_PAUSED, 2 * page + .5); silent(1);
  assert(poll().phase == SQ_TRANSPORT_FILE_READY);
  await_worker([] { return sq_ffi_test_entered_file_read() == 2; });
  const auto seek = command(SQ_TRANSPORT_SEEK_PAUSED, start_frame); silent(1);
  assert(snap().traversal_revision == seek && snap().source_frame == start_frame);
  const auto begin = command(SQ_TRANSPORT_TOP_BEGIN, 0, 1, 1); silent(1);
  std::vector<float> peer(4096 * 2);
  for (unsigned i = 0; i < 4096; ++i) {
    peer[i * 2] = static_cast<float>(1 + i % 13) / 128;
    peer[i * 2 + 1] = -static_cast<float>(1 + i % 29) / 128;
  }
  const auto peer_seq = sq_ffi_test_play_file_peer(host, peer.data(), 4096);
  const auto peer_start = snap().rendered_frames;
  assert(peer_seq > begin);
  callback();
  assert(snap().completed_structural_sequence == peer_seq);
  near(sq_ffi_test_sample(0), peer[0]); near(sq_ffi_test_sample(1), peer[1]);
  auto peer_at = [&](uint64_t rendered) { return peer.data() + 2 * (rendered - peer_start); };

  assert(poll().window_first_frame == 0);
  const auto moving_peer = peer_at(snap().rendered_frames);
  // Queue [page, 5*page) behind the captured FIFO head. Submit Move before
  // the independent mailbox read to settle here, or after snapshot publication
  // to make the next block consume both the replacement and the move.
  const unsigned approach_frames = pending_move ? 1 : crossed_early ? 129 : 128;
  assert(sq_ffi_test_hold_signed(approach_frames, pending_move ? 3 : 1) == 0);
  const auto reverse = command(SQ_TRANSPORT_TOP_MOVE, -1, 1, 2);
  sq_ffi_test_hold_file_read(0);
  await_worker([&] { poll(); return snap().accepted_structural_sequence > reverse; });
  const auto stale = snap().accepted_structural_sequence;
  assert(snap().source_frame == start_frame && snap().completed_structural_sequence == peer_seq);
  sq_ffi_test_finish_block();
  double cursor = start_frame;
  for (unsigned i = 0; i < approach_frames; ++i) {
    const double speed = pending_move ? 0 : std::min(1., (i + 1) / 128.);
    waveform(i, cursor, speed, moving_peer); cursor -= speed;
  }
  const auto before = snap();
  assert(cursor == (crossed_early ? page - 1. : page + .5) && before.source_frame == cursor);
  assert(before.last_move_sequence == (pending_move ? begin : reverse) && before.rate == (pending_move ? 0 : -1));
  assert(snap().accepted_structural_sequence == stale && snap().completed_structural_sequence == peer_seq);
  const auto refusing_peer = peer_at(snap().rendered_frames);
  // For a settled -1 this block reads one covered pair, then needs page-1.
  // A pending move must also affect coverage before the first PCM read.
  assert(sq_ffi_test_hold_signed(17, 3) == 0);
  sq_ffi_test_hold_file_read(2);
  for (unsigned i = 0; i < 3; ++i) {
    const auto s = poll();
    assert(s.window_first_frame == 0 && s.window_end_frame == 4 * page);
    assert(snap().accepted_structural_sequence == stale && snap().completed_structural_sequence == peer_seq);
    assert(sq_ffi_test_entered_file_read() == 0);
  }
  assert(detach(SQ_TRANSPORT_BUSY) == 0);
  command(SQ_TRANSPORT_TOP_END, 0, 1, 3, SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block();
  for (unsigned i = 0; i < 17; ++i) {
    const double speed = pending_move ? (i + 1) / 128. : 1.;
    waveform(i, cursor, speed, refusing_peer); cursor -= speed;
  }
  auto s = poll();
  const auto refused = snap();
  assert(cursor < page && refused.source_frame == cursor && refused.last_move_sequence == reverse);
  assert(refused.completed_structural_sequence == stale && refused.rendered_frames == before.rendered_frames + 17);
  assert(refused.traversal_revision == begin && refused.generation == generation && !refused.natural_end_count);
  assert(s.phase == SQ_TRANSPORT_FILE_READY && !s.flags && !s.missing_pcm_frames);
  assert(s.assignment_sequence == initial.assignment_sequence && s.window_first_frame == 0 && s.window_end_frame == 4 * page);

  auto render_with_peer = [&](uint32_t frames, auto file_sample) {
    const auto *bytes = peer_at(snap().rendered_frames);
    callback(frames);
    for (unsigned i = 0; i < frames; ++i) file_sample(i, bytes);
  };
  const auto peer_only = [](unsigned i, const float *bytes) {
    near(sq_ffi_test_sample(i * 2), bytes[i * 2]); near(sq_ffi_test_sample(i * 2 + 1), bytes[i * 2 + 1]);
  };
  command(SQ_TRANSPORT_TOP_END, 0, 1, 3);
  render_with_peer(1, peer_only);
  assert(snap().source_frame == cursor && !snap().playing);
  command(SQ_TRANSPORT_PLAY);
  render_with_peer(1, [&](unsigned i, const float *bytes) { waveform(i, cursor++, 1, bytes); });
  command(SQ_TRANSPORT_RIM_STEP, 1.25, 2, 1);
  render_with_peer(4, [&](unsigned i, const float *bytes) { waveform(i, cursor, 1, bytes); cursor += 1.25; });
  command(SQ_TRANSPORT_PAUSE);
  render_with_peer(1, peer_only);

  // An explicit uncovered paused seek can now request real replacement work.
  const double target = 9 * page + .25;
  const auto seek_again = command(SQ_TRANSPORT_SEEK_PAUSED, target);
  render_with_peer(1, peer_only);
  assert(snap().completed_structural_sequence == seek_again && snap().source_frame == target);
  assert(poll().flags == SQ_TRANSPORT_FILE_NO_DATA);
  await_worker([] { return sq_ffi_test_entered_file_read() == 2; });
  render_with_peer(2, peer_only);
  assert(poll().window_first_frame == 0 && snap().completed_structural_sequence == seek_again);
  sq_ffi_test_hold_file_read(0);
  await_worker([&] { poll(); return snap().accepted_structural_sequence > seek_again; });
  const auto recovery = snap().accepted_structural_sequence;
  assert(poll().window_first_frame == 0);
  render_with_peer(1, peer_only);
  s = poll();
  assert(s.phase == SQ_TRANSPORT_FILE_READY && !s.flags && !s.missing_pcm_frames);
  assert(s.window_first_frame == 8 * page && s.window_end_frame == 12 * page);
  assert(s.assignment_sequence == initial.assignment_sequence && snap().completed_structural_sequence == recovery);
  command(SQ_TRANSPORT_PLAY);
  render_with_peer(9, [&](unsigned i, const float *bytes) { waveform(i, target + i, 1, bytes); });
  assert(snap().source_frame == target + 9 && snap().traversal_revision == seek_again);
  close_host();
}
void stale_guard_tap(const std::string &wav) {
  start(); attach(wav);
  auto wait_for_window_after = [](uint64_t after) {
    await_worker([&] { poll(); return snap().accepted_structural_sequence > after; });
    return snap().accepted_structural_sequence;
  };
  const auto seek_right = command(SQ_TRANSPORT_SEEK_PAUSED, 2 * page + .5); silent(1);
  wait_for_window_after(seek_right); silent(1);
  assert(poll().window_first_frame == page && poll().window_end_frame == 5 * page);

  sq_ffi_test_hold_file_read(2);
  command(SQ_TRANSPORT_SEEK_PAUSED, page + .5); silent(1);
  assert(poll().phase == SQ_TRANSPORT_FILE_READY);
  await_worker([] { return sq_ffi_test_entered_file_read() == 2; }); // stages [0, 4*page)
  double cursor = 4 * page - 65.5;
  command(SQ_TRANSPORT_SEEK_PAUSED, cursor); silent(1);
  const auto begin = command(SQ_TRANSPORT_TOP_BEGIN, 0, 1, 1); silent(1);
  assert(sq_ffi_test_hold_signed(128, 1) == 0);
  const auto move = command(SQ_TRANSPORT_TOP_MOVE, 1, 1, 2);
  sq_ffi_test_hold_file_read(0);
  const auto stale = wait_for_window_after(move);
  sq_ffi_test_finish_block();
  for (unsigned i = 0; i < 128; ++i) {
    const double speed = (i + 1) / 128.;
    waveform(i, cursor, speed); cursor += speed;
  }
  // Only the left tap is in the submitted window; both taps are in the old one.
  assert(cursor == 4 * page - 1 && snap().source_frame == cursor && snap().last_move_sequence == move);
  assert(sq_ffi_test_hold_signed(17, 3) == 0);
  sq_ffi_test_hold_file_read(2);
  const auto pending = poll();
  assert(pending.window_first_frame == page && pending.window_end_frame == 5 * page);
  assert(snap().completed_structural_sequence == begin && snap().accepted_structural_sequence == stale);
  assert(sq_ffi_test_entered_file_read() == 0);
  command(SQ_TRANSPORT_TOP_END, 0, 1, 3, SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block();
  for (unsigned i = 0; i < 17; ++i) waveform(i, cursor++);
  assert(snap().source_frame == cursor && snap().completed_structural_sequence == stale);
  const auto old = poll();
  assert(old.window_first_frame == page && old.window_end_frame == 5 * page && !old.missing_pcm_frames);
  // The continuing cursor already demands a different plan. A real fill can
  // start after refusal settles, with no new move, seek, or assignment.
  await_worker([] { return sq_ffi_test_entered_file_read() == 2; });
  callback(7);
  for (unsigned i = 0; i < 7; ++i) waveform(i, cursor++);
  assert(snap().source_frame == cursor && snap().accepted_structural_sequence == stale);
  sq_ffi_test_hold_file_read(0);
  const auto covering = wait_for_window_after(stale);
  callback(9);
  for (unsigned i = 0; i < 9; ++i) waveform(i, cursor++);
  const auto recovered = poll();
  assert(recovered.phase == SQ_TRANSPORT_FILE_READY && !recovered.missing_pcm_frames);
  assert(recovered.window_first_frame == 3 * page && recovered.window_end_frame == 7 * page);
  assert(snap().completed_structural_sequence == covering && snap().source_frame == cursor);
  assert(snap().traversal_revision == begin && snap().last_move_sequence == move);
  close_host();
}
void changed_file(const std::string &wav) {
  start();
  const auto admitted = attach(wav);
  sq_ffi_test_hold_file_read(2);
  command(SQ_TRANSPORT_SEEK_PAUSED, 10 * page); silent(1);
  assert(poll().phase == SQ_TRANSPORT_FILE_BUFFERING);
  await_worker([] { return sq_ffi_test_entered_file_read() == 2; });
  // Deliberately break this synthetic fixture's lease, not a user/cache file.
  assert(truncate(wav.c_str(), 44 + 4 * page * 4) == 0);
  sq_ffi_test_hold_file_read(0);
  const auto failed = wait_for(SQ_TRANSPORT_FILE_FAILED);
  assert(failed.generation == admitted.generation && failed.assignment_sequence == admitted.assignment_sequence);
  assert(failed.decoder_status == SQ_FILE_IO && failed.failure_frame == 9 * page);
  silent(2);
  assert(!snap().playing && !snap().natural_end_count);
  close_host();
}
void mp3_smoke(const char *path, const char *reference) {
  constexpr uint32_t output_rate = 48000;
  FILE *file = fopen(reference, "rb"); assert(file);
  std::vector<float> oracle(2 * extent);
  assert(fread(oracle.data(), sizeof(float), oracle.size(), file) == oracle.size());
  assert(fgetc(file) == EOF && !ferror(file) && fclose(file) == 0);
  assert(sq_transport_create(owner, output_rate, 256, &host) == SQ_TRANSPORT_OK);
  open_output();
  attach(path);
  command(SQ_TRANSPORT_PLAY);
  uint64_t compared = 0;
  double cursor = 0, peak = 0, sumsq = 0;
  while (cursor < extent) {
    callback_with_window(256, cursor, cursor + 255 * (double(rate) / output_rate));
    for (uint32_t i = 0; i < 256; ++i) {
      if (cursor >= extent) { assert(sq_ffi_test_sample(i * 2) == 0); continue; }
      const auto first = static_cast<uint64_t>(cursor), second = std::min<uint64_t>(first + 1, extent - 1);
      for (unsigned ch = 0; ch < 2; ++ch) {
        const double frac = cursor - first;
        const double expected = oracle[first * 2 + ch] * (1 - frac) + oracle[second * 2 + ch] * frac;
        const double difference = std::abs(sq_ffi_test_sample(i * 2 + ch) - expected);
        assert(std::isfinite(difference));
        peak = std::max(peak, difference); sumsq += difference * difference;
        ++compared;
      }
      cursor += double(rate) / output_rate;
    }
    assert(poll().missing_pcm_frames == 0);
  }
  const auto rms = std::sqrt(sumsq / compared);
  fprintf(stderr, "MP3 vs FFmpeg: %llu samples, peak %.9g RMS %.9g\n",
      static_cast<unsigned long long>(compared), peak, rms);
  assert(peak < .0045 && rms < .0005);
  const auto eof = snap();
  assert(eof.source_frame == extent && !eof.playing && eof.natural_end_count == 1);
  close_host();
}
}

int main(int argc, char **argv) {
  if (argc == 4 && std::string(argv[2]) == "mp3") {
    mp3_smoke(argv[1], argv[3]); return 0;
  }
  assert(argc == 3);
  const std::string test = argv[2];
  const std::string base = std::string(argv[1]) + "/file-" + test + "-XXXXXX";
  std::string dir = base;
  assert(mkdtemp(dir.data()));
  const std::string wav = dir + "/generated.wav";
  make_wav(wav);
  if (test == "whole") whole(wav);
  else if (test == "starvation") starvation(wav);
  else if (test == "custody") custody(wav, dir + "/fd.wav");
  else if (test == "failures") failures(dir, wav);
  else if (test == "seek_race") seek_race(wav);
  else if (test == "stale_window") {
    stale_window(wav, ReverseCrossing::BeforeReplacement);
    stale_window(wav, ReverseCrossing::DuringReplacement);
    stale_window(wav, ReverseCrossing::PendingMove);
  }
  else if (test == "stale_guard_tap") stale_guard_tap(wav);
  else if (test == "changed_file") changed_file(wav);
  else assert(false);
  assert(unlink(wav.c_str()) == 0 && rmdir(dir.c_str()) == 0);
}
