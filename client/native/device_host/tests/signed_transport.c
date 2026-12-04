// Pure-C consumer of the production transport ABI. Only the platform is fake.
#include "soundq_transport_device.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

int32_t sq_ffi_test_reset(void);
int32_t sq_ffi_test_set_result(uint32_t op, int32_t result, int32_t code);
uint32_t sq_ffi_test_calls(uint32_t op);
int32_t sq_ffi_test_callback(uint32_t frames);
float sq_ffi_test_sample(uint32_t sample);
int32_t sq_ffi_test_interrupt_compound(uint32_t frames);
uint32_t sq_ffi_test_output_frames(void);
int32_t sq_ffi_test_hold_signed(uint32_t frames, uint32_t stage);
void sq_ffi_test_finish_block(void);

_Static_assert(sizeof(sq_transport_result) == 4, "typed status");
_Static_assert(sizeof(sq_transport_command_v1) == 56, "v1 command layout");
_Static_assert(sizeof(sq_transport_snapshot_v1) == 176, "v1 snapshot layout");

static const uint64_t owner = 0x81;
static const uint64_t source = 0x91;
static sq_transport_device *host;
static uint64_t generation = 10;
static uint64_t rendered;
static double cursor;
static size_t checked_samples;

static sq_transport_snapshot_v1 snap(void) {
  sq_transport_snapshot_v1 s;
  assert(sq_transport_snapshot(host, owner, &s) == SQ_TRANSPORT_OK);
  assert(s.owner == owner && s.output_stream_epoch != 0);
  return s;
}
static uint64_t command(uint32_t op, uint64_t gesture, uint64_t order,
                        double value, sq_transport_result expected) {
  const sq_transport_command_v1 c = {source, generation, gesture, order,
    op == SQ_TRANSPORT_TOP_MOVE ? 7000 + order : 0, value, op, 0};
  uint64_t seq = UINT64_MAX;
  const sq_transport_result result = sq_transport_control(host, owner, &c, &seq);
  if (result != expected) fprintf(stderr, "op %u gesture %llu: result %u expected %u\n",
    op, (unsigned long long)gesture, result, expected);
  assert(result == expected);
  assert(expected == SQ_TRANSPORT_OK ? seq != 0 : seq == 0);
  return seq;
}
static double source_signal(double frame, unsigned channel) {
  return channel ? -0.125 + frame / 524288.0 : 0.25 + frame / 262144.0;
}
static void check_sample(uint32_t index, float want) {
  const float got = sq_ffi_test_sample(index);
  if (got != want) fprintf(stderr, "sample %u: %.9g expected %.9g (rendered=%llu cursor=%.9f)\n",
      index, got, want, (unsigned long long)rendered, cursor);
  assert(got == want);
  ++checked_samples;
}
static void zeros(uint32_t frames) {
  assert(sq_ffi_test_output_frames() == frames);
  for (uint32_t n = 0; n < frames * 2; ++n) check_sample(n, 0);
}
static void callback(uint32_t frames) {
  assert(sq_ffi_test_callback(frames) == 0);
  rendered += frames;
}
static void assert_position(double position, uint64_t frames) {
  const sq_transport_snapshot_v1 s = snap();
  assert(s.source_frame == position && s.rendered_frames == frames);
}
static void ack(uint64_t sequence) {
  const sq_transport_snapshot_v1 s = snap();
  assert(s.completed_structural_sequence == sequence && s.accepted_structural_sequence == sequence);
}
// Independent closed-form ramp and linear stereo signal, not snapshot-driven.
// All chosen speeds and positions are binary fractions, so exact equality is expected.
static void audio_readback(uint32_t frames, double from, double to, unsigned elapsed,
                           double source_ratio, double reference_speed) {
  assert(sq_ffi_test_output_frames() == frames);
  const double step = (to - from) / 128;
  const unsigned prior = elapsed < 128 ? elapsed : 128;
  for (unsigned n = 0; n <= frames; ++n) {
    const unsigned i = elapsed + n;
    const unsigned ramp = i < 128 ? i : 128;
    const double sum = (ramp - prior) * from +
      (ramp * (ramp + 1) - prior * (prior + 1)) * step / 2 +
      (n - (ramp - prior)) * to;
    const double position = cursor + source_ratio * sum;
    if (n == frames) { cursor = position; break; }
    const double speed = from + (ramp < 128 ? ramp + 1 : 128) * step;
    const double level = reference_speed == 0 ? 1 : fmin(1, fabs(speed) / reference_speed);
    for (unsigned channel = 0; channel < 2; ++channel)
      check_sample(2 * n + channel, (float)(source_signal(position, channel) * level));
  }
  assert_position(cursor, rendered);
}
static void audio(uint32_t frames, double from, double to, unsigned elapsed,
                  double source_ratio, double reference_speed) {
  callback(frames);
  audio_readback(frames, from, to, elapsed, source_ratio, reference_speed);
}
static uint64_t attach(uint32_t hz, uint32_t frames, double base) {
  uint64_t sequence = 0;
  float *pcm = malloc((size_t)frames * 2 * sizeof(float));
  assert(pcm);
  for (uint32_t n = 0; n < frames; ++n)
    for (unsigned ch = 0; ch < 2; ++ch) pcm[2 * n + ch] = (float)source_signal(n, ch);
  assert(sq_transport_attach_pcm(host, owner, source, generation, hz, pcm, frames,
                                  base, &sequence) == SQ_TRANSPORT_OK);
  // The producer's original is modified and freed before the callback pulls.
  pcm[0] = pcm[1] = 0;
  free(pcm);
  assert(sequence);
  return sequence;
}
static void interrupted_boundary(uint64_t sequence, uint64_t old_receipt,
                                 double from, double to, unsigned elapsed) {
  rendered += 3; // a real callback ran while the producer had not completed admission
  audio_readback(3, from, to, elapsed, 1, 1);
  assert(snap().completed_structural_sequence == old_receipt);
  assert(snap().accepted_structural_sequence == sequence);
}
static void trace(void) {
  assert(sq_ffi_test_reset() == 0);
  assert(sq_transport_create(0, 48000, 32, &host) == SQ_TRANSPORT_INVALID && !host);
  assert(sq_transport_create(owner, 48000, 32, &host) == SQ_TRANSPORT_OK && host);
  const uint64_t epoch = snap().output_stream_epoch;
  assert(sq_transport_open_paused(host, owner + 1) == SQ_TRANSPORT_WRONG_OWNER);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_BAD_STATE);
  const float bad[] = {NAN, .25f};
  uint64_t seq = UINT64_MAX;
  assert(sq_transport_attach_pcm(host, owner, source, generation, 48000, bad, 1, 1, &seq)
         == SQ_TRANSPORT_INVALID && seq == 0);
  assert(sq_transport_attach_pcm(host, owner, source, generation, 48000, bad,
           SQ_TRANSPORT_MAX_PCM_FRAMES + 1, 1, &seq) == SQ_TRANSPORT_INVALID && seq == 0);
  const uint64_t assigned = attach(48000, 50000, 1);
  assert(snap().accepted_generation == generation && snap().generation == 0);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_BAD_STATE);
  assert(snap().transport_flags == SQ_TRANSPORT_OUTPUT_OPEN);
  assert(sq_ffi_test_callback(67) == 0); zeros(67);
  assert_position(0, 0);
  assert(snap().completed_structural_sequence == 0);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_ffi_test_calls(0) == 1 && sq_ffi_test_calls(1) == 1);
  callback(1); zeros(1); ack(assigned);
  assert(snap().source_id == source && snap().generation == generation && !snap().playing);

  // Only this explicit paused adoption seeks. All wheel paths use the live cursor.
  cursor = 47830.25;
  seq = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, cursor, SQ_TRANSPORT_OK);
  command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BUSY);
  callback(11); zeros(11); ack(seq);
  assert_position(cursor, rendered);
  const uint64_t ordinary_revision = snap().traversal_revision;
  uint64_t play = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(39, 1, 1, 0, 1, 1); ack(play);
  assert(snap().traversal_revision == ordinary_revision);
  const sq_transport_command_v1 foreign = {source + 1, generation, 0, 0, 0, 0, SQ_TRANSPORT_PAUSE, 0};
  assert(sq_transport_control(host, owner + 1, &foreign, &seq) == SQ_TRANSPORT_WRONG_OWNER && seq == 0);
  assert(sq_transport_control(host, owner, &foreign, &seq) == SQ_TRANSPORT_STALE_SOURCE && seq == 0);
  command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, 1, SQ_TRANSPORT_BAD_STATE);

  assert(sq_ffi_test_interrupt_compound(3) == 0);
  const uint64_t begin = command(SQ_TRANSPORT_TOP_BEGIN, 100, 1, 0, SQ_TRANSPORT_OK);
  interrupted_boundary(begin, play, 1, 1, 0);
  assert(!snap().top_gesture && snap().rate == 1);
  command(SQ_TRANSPORT_TOP_MOVE, 100, 2, 0.5, SQ_TRANSPORT_BUSY);
  audio(41, 1, 0, 0, 1, 1); ack(begin);
  assert(snap().last_move_sequence == begin && snap().top_gesture == 100);
  audio(87, 1, 0, 41, 1, 1);
  assert(snap().transport_flags & SQ_TRANSPORT_TOP_AT_ZERO);
  const double hold = cursor;
  audio(57, 0, 0, 0, 1, 1);
  assert(cursor == hold && snap().playing);

  uint64_t move = command(SQ_TRANSPORT_TOP_MOVE, 100, 2, 0.5, SQ_TRANSPORT_OK);
  command(SQ_TRANSPORT_TOP_MOVE, 100, 2, 0.75, SQ_TRANSPORT_STALE_GESTURE);
  audio(233, 0, .5, 0, 1, 1);
  assert(snap().last_move_sequence == move && snap().completed_structural_sequence == begin);
  assert(cursor > 48000 && snap().rate == .5);
  move = command(SQ_TRANSPORT_TOP_MOVE, 100, 3, -.75, SQ_TRANSPORT_OK);
  audio(196, .5, -.75, 0, 1, 1);
  assert(cursor < 48000 && snap().last_move_sequence == move && snap().rate == -.75);
  const uint64_t end = command(SQ_TRANSPORT_TOP_END, 100, 4, 0, SQ_TRANSPORT_OK);
  command(SQ_TRANSPORT_TOP_MOVE, 100, 5, -1, SQ_TRANSPORT_STALE_GESTURE);
  audio(145, -.75, 1, 0, 1, 1); ack(end);
  assert(snap().top_gesture == 0 && snap().traversal_revision == begin && snap().rate == 1);

  seq = command(SQ_TRANSPORT_RIM_STEP, 101, 1, 1.125, SQ_TRANSPORT_OK);
  audio(37, 1.125, 1.125, 0, 1, 1.125); ack(seq);
  assert(snap().rim_gesture == 101 && snap().traversal_revision == begin);
  command(SQ_TRANSPORT_TOP_BEGIN, 102, 1, 0, SQ_TRANSPORT_BAD_STATE);
  command(SQ_TRANSPORT_RIM_STEP, 101, 2, 1.5, SQ_TRANSPORT_INVALID);
  seq = command(SQ_TRANSPORT_RIM_STEP, 101, 2, .875, SQ_TRANSPORT_OK);
  audio(15, .875, .875, 0, 1, .875); ack(seq);
  seq = command(SQ_TRANSPORT_RIM_RETURN, 101, 3, 0, SQ_TRANSPORT_OK);
  audio(7, .875, 1, 0, 1, 0); ack(seq);
  audio(126, .875, 1, 7, 1, 0);
  assert(snap().rim_gesture == 0 && snap().traversal_revision == begin);
  command(SQ_TRANSPORT_RIM_STEP, 101, 4, 1.125, SQ_TRANSPORT_STALE_GESTURE);

  const uint64_t second_begin = command(SQ_TRANSPORT_TOP_BEGIN, 102, 1, 0, SQ_TRANSPORT_OK);
  audio(128, 1, 0, 0, 1, 1); ack(second_begin);
  command(SQ_TRANSPORT_TOP_MOVE, 102, 2, -1, SQ_TRANSPORT_OK);
  audio(55, 0, -1, 0, 1, 1);
  assert(sq_ffi_test_interrupt_compound(3) == 0);
  const uint64_t pause = command(SQ_TRANSPORT_PAUSE, 0, 0, 0, SQ_TRANSPORT_OK);
  interrupted_boundary(pause, second_begin, 0, -1, 55);
  assert(snap().playing && snap().top_gesture == 102);
  command(SQ_TRANSPORT_TOP_END, 102, 3, 0, SQ_TRANSPORT_STALE_GESTURE);
  command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BUSY);
  callback(1); zeros(1); ack(pause);
  assert_position(cursor, rendered);
  assert(!snap().playing && !snap().top_gesture && snap().rate == 1);

  play = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(2, 1, 1, 0, 1, 1); ack(play);

  seq = command(SQ_TRANSPORT_TOP_BEGIN, 103, 1, 0, SQ_TRANSPORT_OK);
  audio(128, 1, 0, 0, 1, 1); ack(seq);
  seq = command(SQ_TRANSPORT_TOP_CANCEL, 103, 2, 0, SQ_TRANSPORT_OK);
  audio(133, 0, 1, 0, 1, 1); ack(seq);
  assert(snap().top_gesture == 0 && snap().playing);

  assert(sq_ffi_test_hold_signed(3, 1) == 0); // callback already captured old FIFO head
  seq = command(SQ_TRANSPORT_TOP_BEGIN, 104, 1, 0, SQ_TRANSPORT_OK);
  assert(!snap().top_gesture && snap().completed_structural_sequence != seq);
  command(SQ_TRANSPORT_TOP_MOVE, 104, 2, -1, SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block();
  rendered += 3;
  audio_readback(3, 0, 1, 133, 1, 1);
  audio(21, 1, 0, 0, 1, 1); ack(seq);
  const uint64_t old_receipt = seq;
  const sq_transport_command_v1 stale = {source, generation, 104, 2, 0, 0, SQ_TRANSPORT_TOP_END, 0};
  assert(sq_ffi_test_hold_signed(3, 1) == 0); // old FIFO head captured before replacement
  ++generation; // same stable identity, new incarnation; old audio remains borrowed until ACK
  const uint64_t replacement = attach(24000, 16, 1.25);
  assert(snap().generation == generation - 1 && snap().top_gesture == 104);
  assert(snap().accepted_generation == generation && !snap().rim_gesture);
  assert(sq_transport_control(host, owner, &stale, &seq) == SQ_TRANSPORT_STALE_SOURCE && seq == 0);
  sq_ffi_test_finish_block();
  rendered += 3;
  audio_readback(3, 1, 0, 21, 1, 1); // real old PCM after replacement admission
  assert(sq_ffi_test_hold_signed(5, 3) == 0); // new snapshot published; ACK withheld
  assert(snap().generation == generation && !snap().top_gesture);
  assert(snap().completed_structural_sequence == old_receipt);
  command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BUSY);
  sq_ffi_test_finish_block();
  rendered += 5;
  zeros(5); ack(replacement);
  cursor = 0;
  assert_position(cursor, rendered);
  assert(snap().generation == generation && !snap().top_gesture && !snap().playing && snap().rate == 1.25);
  play = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(3, 1.25, 1.25, 0, .5, 1.25); ack(play);
  seq = command(SQ_TRANSPORT_RIM_STEP, 105, 1, 1.125, SQ_TRANSPORT_OK);
  audio(3, 1.125, 1.125, 0, .5, 1.125); ack(seq);
  seq = command(SQ_TRANSPORT_RIM_RETURN, 105, 2, 0, SQ_TRANSPORT_OK);
  audio(3, 1.125, 1.25, 0, .5, 0); ack(seq);
  seq = command(SQ_TRANSPORT_RIM_STEP, 106, 1, 1.125, SQ_TRANSPORT_OK);
  audio(3, 1.125, 1.125, 0, .5, 1.125); ack(seq);
  seq = command(SQ_TRANSPORT_PAUSE, 0, 0, 0, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(seq); assert_position(cursor, rendered);
  assert(!snap().playing && !snap().rim_gesture && snap().rate == 1.25);
  command(SQ_TRANSPORT_RIM_RETURN, 106, 2, 0, SQ_TRANSPORT_STALE_GESTURE);
  assert(snap().traversal_revision == replacement);
  play = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(13, 1.25, 1.25, 0, .5, 1.25); ack(play); // before the final 2 PCM frames
  callback(7); // final 2 PCM frames are endpoint-clamped, then true EOF silence
  check_sample(0, (float)source_signal(15, 0)); check_sample(1, (float)source_signal(15, 1));
  check_sample(2, (float)source_signal(15, 0)); check_sample(3, (float)source_signal(15, 1));
  for (unsigned i = 4; i < 14; ++i) check_sample(i, 0);
  assert_position(16, rendered);
  const sq_transport_snapshot_v1 eof = snap();
  assert(!eof.playing && eof.natural_end_count == 1);
  assert(eof.natural_end_source_id == source && eof.natural_end_generation == generation);
  assert(eof.natural_end_traversal_revision == replacement && eof.natural_end_output_stream_epoch == epoch);
  callback(4); zeros(4); assert(snap().natural_end_count == 1);

  assert(sq_transport_close(&host, owner + 1) == SQ_TRANSPORT_WRONG_OWNER && host);
  assert(sq_ffi_test_set_result(3, SQ_DEVICE_CLOSE_FAILED, -123) == 0);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_DEVICE_ERROR && host);
  assert(snap().device_result == SQ_DEVICE_CLOSE_FAILED && snap().native_error == -123);
  assert(sq_ffi_test_callback(55) == 0); zeros(55); assert_position(16, rendered);
  command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_DEVICE_ERROR);
  assert(sq_ffi_test_set_result(3, SQ_DEVICE_OK, 0) == 0);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
  assert(sq_ffi_test_calls(3) == 2 && sq_ffi_test_callback(1) == 1);
  assert(sq_transport_create(owner + 1, 48000, 32, &host) == SQ_TRANSPORT_OK);
  sq_transport_snapshot_v1 fresh;
  assert(sq_transport_snapshot(host, owner + 1, &fresh) == SQ_TRANSPORT_OK);
  assert(fresh.output_stream_epoch > epoch && !fresh.rendered_frames);
  assert(sq_transport_close(&host, owner + 1) == SQ_TRANSPORT_OK && !host);
}
static void paused_scratch(void) {
  assert(sq_ffi_test_reset() == 0);
  assert(sq_transport_create(owner, 48000, 32, &host) == SQ_TRANSPORT_OK);
  const uint64_t assigned = attach(48000, 8192, 1);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(assigned);
  cursor = 4096.25;
  const uint64_t seek = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, cursor, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(seek);

  const uint64_t begin = command(SQ_TRANSPORT_TOP_BEGIN, 100, 1, 0, SQ_TRANSPORT_OK);
  for (unsigned i = 0; i < 10; ++i) { callback(256); zeros(256); }
  ack(begin); assert_position(cursor, rendered);
  assert(snap().top_gesture == 100 && (snap().transport_flags & SQ_TRANSPORT_TOP_AT_ZERO));
  const double parked = cursor;
  const uint64_t forward = command(SQ_TRANSPORT_TOP_MOVE, 100, 2, .75, SQ_TRANSPORT_OK);
  audio(160, 0, .75, 0, 1, 1);
  assert(cursor > parked && snap().last_move_sequence == forward);
  const double hand_forward = cursor;
  const uint64_t reverse = command(SQ_TRANSPORT_TOP_MOVE, 100, 3, -.75, SQ_TRANSPORT_OK);
  audio(64, .75, -.75, 0, 1, 1);
  assert(snap().rate == 0 && !(snap().transport_flags & SQ_TRANSPORT_TOP_AT_ZERO));
  audio(96, .75, -.75, 64, 1, 1);
  assert(cursor < hand_forward && snap().last_move_sequence == reverse);
  const uint64_t end = command(SQ_TRANSPORT_TOP_END, 100, 4, 0, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(end); assert_position(cursor, rendered);
  assert(!snap().playing && !snap().top_gesture && snap().rate == 1);
  assert(snap().traversal_revision == begin && !snap().natural_end_count);
  // A quick Play must not inherit an unfinished negative-rate release ramp.
  const uint64_t play = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(29, 1, 1, 0, 1, 1); ack(play);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
}

static void stationary_watchdog(void) {
  assert(sq_ffi_test_reset() == 0);
  assert(sq_transport_create(owner, 48000, 32, &host) == SQ_TRANSPORT_OK);
  const uint64_t assigned = attach(48000, 8192, 1);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(assigned);
  cursor = 4096;
  const uint64_t seek = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, cursor, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(seek);
  const uint64_t begin = command(SQ_TRANSPORT_TOP_BEGIN, 100, 1, 0, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(begin);

  const uint64_t move = command(SQ_TRANSPORT_TOP_MOVE, 100, 2, -.5, SQ_TRANSPORT_OK);
  audio(256, 0, -.5, 0, 1, 1);
  for (unsigned i = 1; i < 7; ++i) audio(256, -.5, -.5, 0, 1, 1);
  // At 48 kHz, 7*256 + 128 = 1,920 output frames (40 ms). A stale
  // velocity must reach zero without another event and without losing the lease.
  audio(128, -.5, 0, 0, 1, 1);
  assert(snap().last_move_sequence == move && snap().top_gesture == 100);
  assert(snap().transport_flags & SQ_TRANSPORT_TOP_AT_ZERO);
  for (unsigned i = 0; i < 4; ++i) audio(256, 0, 0, 0, 1, 1);
  const double held = cursor;
  const uint64_t resumed = command(SQ_TRANSPORT_TOP_MOVE, 100, 3, .5, SQ_TRANSPORT_OK);
  audio(159, 0, .5, 0, 1, 1);
  assert(cursor > held && snap().last_move_sequence == resumed);
  command(SQ_TRANSPORT_TOP_MOVE, 100, 4, 0, SQ_TRANSPORT_OK);
  audio(137, .5, 0, 0, 1, 1);
  audio(40, 0, 0, 0, 1, 1);
  const uint64_t cancel = command(SQ_TRANSPORT_TOP_CANCEL, 100, 5, 0, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(cancel); assert_position(cursor, rendered);
  assert(!snap().playing && !snap().top_gesture && snap().rate == 1);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
}

// Wire value used to replay the same fixture against the pre-command host.
enum { set_base_speed = 10 };

static void refused_base_speed(uint64_t request_owner, sq_transport_command_v1 request,
                               sq_transport_result expected) {
  uint64_t seq = UINT64_MAX;
  assert(sq_transport_control(host, request_owner, &request, &seq) == expected && seq == 0);
}

static void persistent_base_speed(void) {
  const double fast = 1.0625, slow = .9375, ratio = .5;
  assert(sq_ffi_test_reset() == 0);
  assert(sq_transport_create(owner, 48000, 32, &host) == SQ_TRANSPORT_OK);
  const uint64_t assigned = attach(24000, 8192, 1);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(assigned);
  uint64_t seq = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(11, 1, 1, 0, ratio, 0); ack(seq);
  const sq_transport_snapshot_v1 before = snap();

  const uint64_t change = command(set_base_speed, 0, 0, fast, SQ_TRANSPORT_OK);
  const sq_transport_snapshot_v1 pending = snap();
  assert(change == seq + 1 && pending.accepted_structural_sequence == change);
  assert(pending.completed_structural_sequence == seq && pending.rate == 1);
  assert_position(cursor, rendered);
  command(set_base_speed, 0, 0, slow, SQ_TRANSPORT_BUSY);
  audio(21, 1, fast, 0, ratio, 0); ack(change);
  assert(snap().rate == 1 + 21 * (fast - 1) / 128);
  audio(120, 1, fast, 21, ratio, 0);
  const sq_transport_snapshot_v1 changed = snap();
  assert(changed.playing && changed.rate == fast && changed.generation == generation);
  assert(changed.source_id == source && changed.output_stream_epoch == before.output_stream_epoch);
  assert(changed.traversal_revision == before.traversal_revision && !changed.natural_end_count);
  assert(changed.last_move_sequence == before.last_move_sequence);

  sq_transport_command_v1 request = {source, generation, 0, 0, 0, slow, set_base_speed, 0};
  refused_base_speed(owner + 1, request, SQ_TRANSPORT_WRONG_OWNER);
  request.source_id++;
  refused_base_speed(owner, request, SQ_TRANSPORT_STALE_SOURCE);
  request.source_id = source;
  request.gesture = 1;
  refused_base_speed(owner, request, SQ_TRANSPORT_INVALID);
  request.gesture = 0; request.event_order = 1;
  refused_base_speed(owner, request, SQ_TRANSPORT_INVALID);
  request.event_order = 0; request.event_time_ns = 1;
  refused_base_speed(owner, request, SQ_TRANSPORT_INVALID);
  const double invalid[] = {NAN, INFINITY, -INFINITY, 0, nextafter(.84, 0), nextafter(1.16, 2)};
  for (size_t i = 0; i < sizeof(invalid) / sizeof(*invalid); ++i)
    command(set_base_speed, 0, 0, invalid[i], SQ_TRANSPORT_INVALID);
  ack(change);

  seq = command(SQ_TRANSPORT_PAUSE, 0, 0, 0, SQ_TRANSPORT_OK);
  callback(3); zeros(3); ack(seq); assert_position(cursor, rendered);
  assert(!snap().playing && snap().rate == fast); // failed/BUSY updates did not replace fast
  cursor = 4096.25;
  const uint64_t seek = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, cursor, SQ_TRANSPORT_OK);
  callback(7); zeros(7); ack(seek); assert_position(cursor, rendered);
  assert(snap().rate == fast);
  const double paused_speeds[] = {.84, 1.16, slow};
  for (size_t i = 0; i < sizeof(paused_speeds) / sizeof(*paused_speeds); ++i) {
    seq = command(set_base_speed, 0, 0, paused_speeds[i], SQ_TRANSPORT_OK);
    callback(5); zeros(5); ack(seq); assert_position(cursor, rendered);
    assert(!snap().playing && snap().rate == paused_speeds[i]);
    assert(snap().traversal_revision == seek && !snap().natural_end_count);
  }

  seq = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(19, slow, slow, 0, ratio, 0); ack(seq);
  const uint64_t begin = command(SQ_TRANSPORT_TOP_BEGIN, 100, 1, 0, SQ_TRANSPORT_OK);
  command(set_base_speed, 0, 0, fast, SQ_TRANSPORT_BAD_STATE);
  audio(128, slow, 0, 0, ratio, 1); ack(begin);
  command(SQ_TRANSPORT_TOP_MOVE, 100, 2, -.5, SQ_TRANSPORT_OK);
  audio(137, 0, -.5, 0, ratio, 1);
  seq = command(SQ_TRANSPORT_TOP_END, 100, 3, 0, SQ_TRANSPORT_OK);
  audio(141, -.5, slow, 0, ratio, slow); ack(seq);
  assert(snap().rate == slow && !snap().top_gesture);

  command(SQ_TRANSPORT_RIM_STEP, 101, 1, 1.1875, SQ_TRANSPORT_INVALID); // exceeds 125% of slow
  seq = command(SQ_TRANSPORT_RIM_STEP, 101, 1, 1.125, SQ_TRANSPORT_OK);
  audio(9, 1.125, 1.125, 0, ratio, 0); ack(seq);
  command(set_base_speed, 0, 0, fast, SQ_TRANSPORT_BAD_STATE);
  seq = command(SQ_TRANSPORT_RIM_RETURN, 101, 2, 0, SQ_TRANSPORT_OK);
  audio(147, 1.125, slow, 0, ratio, 0); ack(seq);
  assert(snap().rate == slow && !snap().rim_gesture);
  assert(snap().traversal_revision == begin && !snap().natural_end_count);

  request = (sq_transport_command_v1){source, generation, 0, 0, 0, fast, set_base_speed, 0};
  ++generation; // same source ID, new occurrence incarnation with its own base
  const uint64_t replacement = attach(24000, 16, 1);
  refused_base_speed(owner, request, SQ_TRANSPORT_STALE_SOURCE);
  callback(3); zeros(3); ack(replacement); cursor = 0;
  assert_position(cursor, rendered);
  refused_base_speed(owner, request, SQ_TRANSPORT_STALE_SOURCE);
  assert(snap().rate == 1 && snap().generation == generation && !snap().playing);
  seq = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(31, 1, 1, 0, ratio, 0); ack(seq);
  callback(3);
  check_sample(0, (float)source_signal(15, 0)); check_sample(1, (float)source_signal(15, 1));
  for (unsigned i = 2; i < 6; ++i) check_sample(i, 0);
  cursor = 16; assert_position(cursor, rendered);
  const sq_transport_snapshot_v1 eof = snap();
  assert(eof.natural_end_count == 1 && !eof.playing);
  seq = command(set_base_speed, 0, 0, fast, SQ_TRANSPORT_OK);
  callback(2); zeros(2); ack(seq); assert_position(cursor, rendered);
  const sq_transport_snapshot_v1 after_end = snap();
  assert(after_end.rate == fast && !after_end.playing);
  assert(after_end.traversal_revision == eof.traversal_revision);
  assert(after_end.natural_end_count == eof.natural_end_count);
  assert(after_end.natural_end_source_id == eof.natural_end_source_id);
  assert(after_end.natural_end_generation == eof.natural_end_generation);
  assert(after_end.natural_end_traversal_revision == eof.natural_end_traversal_revision);
  assert(after_end.natural_end_output_stream_epoch == eof.natural_end_output_stream_epoch);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
}

enum { endpoint = 512, tail = endpoint - 4 };

static void endpoint_wave(FILE *file) {
  // 512 stereo Float32 frames at 48000 Hz, exactly the existing stereo oracle.
  const unsigned char header[] = {
    'R','I','F','F',36,16,0,0, 'W','A','V','E', 'f','m','t',' ',16,0,0,0,
    3,0,2,0,128,187,0,0,0,220,5,0,8,0,32,0, 'd','a','t','a',0,16,0,0,
  };
  assert(fwrite(header, 1, sizeof(header), file) == sizeof(header));
  for (unsigned n = 0; n < endpoint; ++n) for (unsigned ch = 0; ch < 2; ++ch) {
    const float sample = (float)source_signal(n, ch);
    uint32_t bits;
    memcpy(&bits, &sample, sizeof(bits));
    for (unsigned b = 0; b < 4; ++b) assert(fputc((bits >> (8 * b)) & 255, file) != EOF);
  }
}

static void endpoint_sample(unsigned n, double position) {
  for (unsigned ch = 0; ch < 2; ++ch)
    check_sample(2 * n + ch, (float)source_signal(position, ch));
}

static void endpoint_receipt(uint64_t revision, uint64_t epoch) {
  const sq_transport_snapshot_v1 s = snap();
  assert(s.source_frame == endpoint && !s.playing && !s.top_gesture);
  assert(s.traversal_revision == revision && s.natural_end_count == 1);
  assert(s.natural_end_source_id == source && s.natural_end_generation == generation);
  assert(s.natural_end_traversal_revision == revision && s.natural_end_output_stream_epoch == epoch);
}

static void resident_endpoint(uint32_t release) {
  assert(sq_ffi_test_reset() == 0);
  rendered = 0;
  assert(sq_transport_create(owner, 48000, 256, &host) == SQ_TRANSPORT_OK);
  const uint64_t epoch = snap().output_stream_epoch;
  const uint64_t assigned = attach(48000, endpoint, 1);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(assigned);

  cursor = 185.5;
  uint64_t seq = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, cursor, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(seq); assert_position(cursor, rendered);
  seq = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(1, 1, 1, 0, 1, 0); ack(seq);
  const uint64_t begin = command(SQ_TRANSPORT_TOP_BEGIN, 1, 1, 0, SQ_TRANSPORT_OK);
  audio(128, 1, 0, 0, 1, 1); ack(begin);
  const uint64_t move = command(SQ_TRANSPORT_TOP_MOVE, 1, 2, 4, SQ_TRANSPORT_OK);
  audio(128, 0, 4, 0, 1, 1);
  assert(cursor == tail);
  callback(1); endpoint_sample(0, tail); assert_position(endpoint, rendered);
  const sq_transport_snapshot_v1 held = snap();
  assert(held.playing && held.top_gesture == 1 && held.rate == 4);
  assert(held.last_move_sequence == move && !held.natural_end_count);

  seq = command(release, 1, 3, 0, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(seq); assert_position(endpoint, rendered);
  const sq_transport_snapshot_v1 parked = snap();
  assert(!parked.playing && !parked.top_gesture && !parked.natural_end_count);
  assert(parked.traversal_revision == begin && parked.last_move_sequence == move);

  // The resident ramp ticks in the silent release and seek frames. The first
  // resumed frame advances by 503/128, so the second tap proves audible pace.
  const uint64_t seek = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, 500, SQ_TRANSPORT_OK);
  assert(seek == seq + 1);
  callback(1); zeros(1); ack(seek); assert_position(500, rendered);
  const sq_transport_snapshot_v1 sought = snap();
  assert(!sought.playing && !sought.natural_end_count && sought.traversal_revision == seek);
  const uint64_t play = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  assert(play == seek + 1);
  callback(2); ack(play);
  const sq_transport_snapshot_v1 resumed = snap();
  printf("resident op=%u parked=%.9f sought=%.9f resumed=%.9f cursor=%.9f second stereo=(%.9g,%.9g)\n",
         release, parked.rate, sought.rate, resumed.rate, resumed.source_frame,
         sq_ffi_test_sample(2), sq_ffi_test_sample(3));
  fflush(stdout);
  assert(parked.rate == 509.0 / 128 && sought.rate == 506.0 / 128);
  assert(resumed.rate == 500.0 / 128 && resumed.playing && !resumed.natural_end_count);
  assert(sq_ffi_test_output_frames() == 2);
  endpoint_sample(0, 500); endpoint_sample(1, 500 + 503.0 / 128);
  cursor = 500 + (503.0 + 500.0) / 128;
  assert_position(cursor, rendered);
  audio(1, 4, 1, 4, 1, 0);
  callback(1); endpoint_sample(0, endpoint - 1); endpoint_receipt(seek, epoch);

  // Resident Play admission at the endpoint remains a stopped no-op with an
  // ordinary structural receipt; the file-only pre-enqueue guard must not apply.
  seq = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  assert(seq == play + 1);
  callback(1); zeros(1); ack(seq); endpoint_receipt(seek, epoch);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
}

static void endpoint_file(const char *path, uint32_t release, int playing, int exact) {
  assert(sq_ffi_test_reset() == 0);
  rendered = 0;
  assert(sq_transport_create(owner, 48000, 256, &host) == SQ_TRANSPORT_OK);
  const uint64_t epoch = snap().output_stream_epoch;
  assert(sq_transport_attach_file(host, owner, source, generation, path, 1) == SQ_TRANSPORT_OK);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  sq_transport_file_state_v1 f;
  for (unsigned tries = 0;; ++tries) {
    assert(sq_transport_file_poll(host, owner, &f) == SQ_TRANSPORT_OK);
    if (f.phase == SQ_TRANSPORT_FILE_READY) break;
    assert(tries < 1000 && f.phase != SQ_TRANSPORT_FILE_FAILED);
    callback(1); zeros(1);
    nanosleep(&(struct timespec){0, 1000000}, NULL);
  }
  assert(f.source_frames == endpoint && f.source_rate_hz == 48000);
  ack(f.assignment_sequence);
  cursor = playing ? 185.5 : 250; // Play + one held ramp add exactly 64.5 frames.
  uint64_t seq = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, cursor, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(seq); assert_position(cursor, rendered);
  if (playing) {
    seq = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
    audio(1, 1, 1, 0, 1, 0); ack(seq); assert(snap().playing);
  }
  const uint64_t begin = command(SQ_TRANSPORT_TOP_BEGIN, 1, 1, 0, SQ_TRANSPORT_OK);
  if (playing) audio(128, 1, 0, 0, 1, 1);
  else { callback(128); zeros(128); }
  ack(begin); assert_position(250, rendered);
  assert(snap().playing && snap().top_gesture == 1 && snap().rate == 0);
  const uint64_t move = command(SQ_TRANSPORT_TOP_MOVE, 1, 2, 4, SQ_TRANSPORT_OK);
  audio(128, 0, 4, 0, 1, 1);
  assert(cursor == tail && snap().last_move_sequence == move && !snap().natural_end_count);
  if (exact) {
    callback(1); endpoint_sample(0, tail); assert_position(endpoint, rendered);
    assert(snap().playing && !snap().natural_end_count);
  }

  seq = command(release, 1, 3, 0, SQ_TRANSPORT_OK);
  callback(1); ack(seq);
  const sq_transport_snapshot_v1 released = snap();
  assert(!released.top_gesture && released.traversal_revision == begin && !released.natural_end_count);
  if (exact) {
    zeros(1); assert_position(endpoint, rendered); assert(!released.playing);
    assert(sq_transport_file_poll(host, owner, &f) == SQ_TRANSPORT_OK);
    assert(f.phase == SQ_TRANSPORT_FILE_READY && f.source_frames == endpoint && !f.missing_pcm_frames);
    command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BAD_STATE);
    ack(seq); assert(released.rate == 1); // Recovery needs no silent wait for the scratch ramp.
    seq = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, endpoint, SQ_TRANSPORT_OK);
    callback(1); zeros(1); ack(seq); assert_position(endpoint, rendered);
    assert(!snap().natural_end_count);
    command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BAD_STATE);
    ack(seq);
    seq = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, tail, SQ_TRANSPORT_OK);
    callback(1); zeros(1); ack(seq); assert_position(tail, rendered);
    assert(!snap().playing && !snap().natural_end_count);
    assert(sq_transport_file_poll(host, owner, &f) == SQ_TRANSPORT_OK);
    assert(f.phase == SQ_TRANSPORT_FILE_READY && f.source_id == source && f.generation == generation);
  }
  if (exact || !playing) {
    assert(!released.playing && released.rate == 1);
    if (!exact) { zeros(1); assert_position(tail, rendered); }
    const uint64_t play = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
    cursor = tail;
    audio(3, 1, 1, 0, 1, 0); ack(play);
    assert(snap().playing && !snap().natural_end_count);
  } else {
    // Release restores forward playback before EOF; the next frame is the
    // final clamped interpolation tap, not a seek or a scratch receipt.
    endpoint_sample(0, tail);
    assert(released.playing && released.source_frame == tail + 4 - 3.0 / 128);
  }
  callback(1); endpoint_sample(0, endpoint - 1);
  const uint64_t traversal = exact ? seq : begin;
  endpoint_receipt(traversal, epoch);
  command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_BAD_STATE);
  callback(3); zeros(3); endpoint_receipt(traversal, epoch);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
}

static void write_test_wave(const char *dir, char path[4096]) {
  const int length = snprintf(path, 4096, "%s/signed-XXXXXX", dir);
  assert(length > 0 && length < 4096);
  const int fd = mkstemp(path);
  assert(fd >= 0);
  FILE *file = fdopen(fd, "wb");
  assert(file);
  endpoint_wave(file);
  assert(fclose(file) == 0);
}

static void file_endpoint(const char *dir, uint32_t release, int playing) {
  char path[4096];
  write_test_wave(dir, path);
  endpoint_file(path, release, playing, 1);
  endpoint_file(path, release, playing, 0);
  assert(unlink(path) == 0);
}

static void file_scratch_base_speed(const char *dir) {
  const double slow = .9375, fast = 1.0625;
  char path[4096];
  write_test_wave(dir, path);
  assert(sq_ffi_test_reset() == 0);
  assert(sq_transport_create(owner, 48000, 256, &host) == SQ_TRANSPORT_OK);
  assert(sq_transport_attach_file(host, owner, source, generation, path, 1) == SQ_TRANSPORT_OK);
  assert(sq_transport_open_paused(host, owner) == SQ_TRANSPORT_OK);
  assert(sq_transport_start_output(host, owner) == SQ_TRANSPORT_OK);
  sq_transport_file_state_v1 f;
  for (unsigned tries = 0;; ++tries) {
    assert(sq_transport_file_poll(host, owner, &f) == SQ_TRANSPORT_OK);
    if (f.phase == SQ_TRANSPORT_FILE_READY) break;
    assert(tries < 1000 && f.phase != SQ_TRANSPORT_FILE_FAILED);
    callback(1); zeros(1);
    nanosleep(&(struct timespec){0, 1000000}, NULL);
  }
  assert(f.source_frames == endpoint && f.source_rate_hz == 48000);
  ack(f.assignment_sequence);
  cursor = 40;
  uint64_t seq = command(SQ_TRANSPORT_SEEK_PAUSED, 0, 0, cursor, SQ_TRANSPORT_OK);
  callback(1); zeros(1); ack(seq); assert_position(cursor, rendered);
  seq = command(SQ_TRANSPORT_PLAY, 0, 0, 0, SQ_TRANSPORT_OK);
  audio(1, 1, 1, 0, 1, 0); ack(seq);

  // Ordinary changes to and from sub-unity pace keep full gain even mid-ramp.
  seq = command(SQ_TRANSPORT_SET_BASE_SPEED, 0, 0, slow, SQ_TRANSPORT_OK);
  audio(131, 1, slow, 0, 1, 0); ack(seq);
  printf("ordinary full gain: seq=%llu rate=%a cursor=%a\n",
         (unsigned long long)seq, snap().rate, cursor);
  seq = command(SQ_TRANSPORT_SET_BASE_SPEED, 0, 0, 1, SQ_TRANSPORT_OK);
  audio(128, slow, 1, 0, 1, 0); ack(seq);

  const uint64_t begin = command(SQ_TRANSPORT_TOP_BEGIN, 1, 1, 0, SQ_TRANSPORT_OK);
  audio(128, 1, 0, 0, 1, 1); ack(begin);
  const uint64_t move = command(SQ_TRANSPORT_TOP_MOVE, 1, 2, -.5, SQ_TRANSPORT_OK);
  audio(128, 0, -.5, 0, 1, 1);
  const uint64_t end = command(SQ_TRANSPORT_TOP_END, 1, 3, 0, SQ_TRANSPORT_OK);
  command(SQ_TRANSPORT_SET_BASE_SPEED, 0, 0, slow, SQ_TRANSPORT_BUSY);
  audio(16, -.5, 1, 0, 1, 1); ack(end);
  const sq_transport_snapshot_v1 released = snap();
  assert(released.playing && !released.top_gesture && released.rate == -.3125);
  assert(released.traversal_revision == begin && released.last_move_sequence == move);

  seq = command(SQ_TRANSPORT_SET_BASE_SPEED, 0, 0, slow, SQ_TRANSPORT_OK);
  const sq_transport_snapshot_v1 pending = snap();
  assert(seq == end + 1 && pending.accepted_structural_sequence == seq);
  assert(pending.completed_structural_sequence == end && pending.rate == released.rate);
  assert_position(cursor, rendered);
  printf("base pending: accepted=%llu completed=%llu rate=%a cursor=%a\n",
         (unsigned long long)pending.accepted_structural_sequence,
         (unsigned long long)pending.completed_structural_sequence, pending.rate, pending.source_frame);
  callback(48); ack(seq);
  const sq_transport_snapshot_v1 crossed = snap();
  assert_position(cursor - 225.0 / 64, rendered);
  assert(crossed.playing && !crossed.top_gesture && crossed.rate == .15625);
  assert(crossed.source_id == source && crossed.generation == generation);
  assert(crossed.output_stream_epoch == released.output_stream_epoch && !crossed.natural_end_count);
  assert(crossed.traversal_revision == begin && crossed.last_move_sequence == move);
  printf("base completed: accepted=%llu completed=%llu epoch=%llu rate=%a cursor=%a "
         "stereo[first]=(%a,%a) stereo[before-zero]=(%a,%a) stereo[zero]=(%a,%a) stereo[after-zero]=(%a,%a)\n",
         (unsigned long long)crossed.accepted_structural_sequence,
         (unsigned long long)crossed.completed_structural_sequence,
         (unsigned long long)crossed.output_stream_epoch, crossed.rate, crossed.source_frame,
         sq_ffi_test_sample(0), sq_ffi_test_sample(1), sq_ffi_test_sample(60), sq_ffi_test_sample(61),
         sq_ffi_test_sample(62), sq_ffi_test_sample(63), sq_ffi_test_sample(64), sq_ffi_test_sample(65));
  fflush(stdout);
  audio_readback(48, -.3125, slow, 0, 1, slow);

  // A second update on the positive side of zero must not erase the release
  // tail either. The last ramp sample and steady listening are then full gain.
  seq = command(SQ_TRANSPORT_SET_BASE_SPEED, 0, 0, fast, SQ_TRANSPORT_OK);
  audio(131, .15625, fast, 0, 1, fast); ack(seq);
  assert(snap().rate == fast && snap().traversal_revision == begin);
  printf("settled full gain: seq=%llu rate=%a cursor=%a\n", (unsigned long long)seq, snap().rate, cursor);
  seq = command(SQ_TRANSPORT_SET_BASE_SPEED, 0, 0, 1.078125, SQ_TRANSPORT_OK);
  audio(19, fast, 1.078125, 0, 1, 0); ack(seq);
  assert(sq_transport_file_poll(host, owner, &f) == SQ_TRANSPORT_OK);
  assert(f.phase == SQ_TRANSPORT_FILE_READY && !f.missing_pcm_frames);
  assert(sq_transport_close(&host, owner) == SQ_TRANSPORT_OK && !host);
  assert(unlink(path) == 0);
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "paused") == 0) paused_scratch();
  else if (argc == 2 && strcmp(argv[1], "watchdog") == 0) stationary_watchdog();
  else if (argc == 2 && strcmp(argv[1], "base_speed") == 0) persistent_base_speed();
  else if (argc == 3 && strcmp(argv[1], "file_scratch_base_speed") == 0) file_scratch_base_speed(argv[2]);
  else if (argc == 3 && strcmp(argv[1], "resident_endpoint") == 0) {
    const int end = strcmp(argv[2], "end") == 0;
    assert(end || strcmp(argv[2], "cancel") == 0);
    resident_endpoint(end ? SQ_TRANSPORT_TOP_END : SQ_TRANSPORT_TOP_CANCEL);
  }
  else if (argc == 5 && strcmp(argv[1], "file_endpoint") == 0) {
    const int end = strcmp(argv[3], "end") == 0, playing = strcmp(argv[4], "playing") == 0;
    assert(end || strcmp(argv[3], "cancel") == 0);
    assert(playing || strcmp(argv[4], "paused") == 0);
    file_endpoint(argv[2], end ? SQ_TRANSPORT_TOP_END : SQ_TRANSPORT_TOP_CANCEL, playing);
  } else { assert(argc == 1); trace(); }
  printf("signed ABI: %zu exact stereo samples checked; %llu rendered frames\n",
         checked_samples, (unsigned long long)rendered);
  return 0;
}
