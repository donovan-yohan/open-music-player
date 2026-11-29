#ifndef SOUNDQ_TRANSPORT_DEVICE_H
#define SOUNDQ_TRANSPORT_DEVICE_H

#include "soundq_device.h"

#ifdef __cplusplus
extern "C" {
#endif

/* macOS libsoundq_device only (and the offline fake-platform test library).
 * This is not an sq_engine or sq_device handle. One serialized non-realtime
 * control owner calls this API, including reads and close. Never use a handle
 * after successful close. Transport is an alternative output backend: quiesce
 * other playback before starting it. No callbacks enter the caller. */
typedef struct sq_transport_device sq_transport_device;
typedef uint32_t sq_transport_result;
enum {
  SQ_TRANSPORT_OK = 0, SQ_TRANSPORT_INVALID = 1, SQ_TRANSPORT_WRONG_OWNER = 2,
  SQ_TRANSPORT_STALE_SOURCE = 3, SQ_TRANSPORT_STALE_GESTURE = 4,
  SQ_TRANSPORT_BUSY = 5, SQ_TRANSPORT_BAD_STATE = 6, SQ_TRANSPORT_NO_MEMORY = 7,
  SQ_TRANSPORT_DEVICE_ERROR = 8, SQ_TRANSPORT_EXHAUSTED = 9,
  SQ_TRANSPORT_CORE_REJECTED = 10
};
enum {
  SQ_TRANSPORT_PLAY = 1, SQ_TRANSPORT_PAUSE = 2, SQ_TRANSPORT_SEEK_PAUSED = 3,
  SQ_TRANSPORT_TOP_BEGIN = 4, SQ_TRANSPORT_TOP_MOVE = 5,
  SQ_TRANSPORT_TOP_END = 6, SQ_TRANSPORT_TOP_CANCEL = 7,
  SQ_TRANSPORT_RIM_STEP = 8, SQ_TRANSPORT_RIM_RETURN = 9,
  SQ_TRANSPORT_SET_BASE_SPEED = 10
};
enum { SQ_TRANSPORT_MAX_PCM_FRAMES = 192000 };

/* Reserved bytes/fields must be zero. All time coordinates are native: value
 * is fractional source frames for SEEK_PAUSED, signed speed multiplier for
 * TOP_MOVE (-8..8; 0 holds), absolute positive multiplier for RIM_STEP
 * (0.25..4, within +/-25% of base_speed), or finite absolute multiplier for
 * SET_BASE_SPEED (0.92..1.08 inclusive). Otherwise value must be 0. Gesture
 * and event_order are nonzero for TOP/RIM only. New gesture IDs strictly
 * increase per handle; event_order strictly increases within a gesture.
 * event_time_ns is original monotonic input time or 0 if unavailable; only
 * TOP_MOVE uses it. The held-top watchdog stops stale motion, not the lease;
 * there is no implicit release or rim return. */
typedef struct sq_transport_command_v1 {
  uint64_t source_id, generation, gesture, event_order, event_time_ns;
  double value;
  uint32_t operation, reserved;
} sq_transport_command_v1;

/* Native post-block evidence, not a hardware playback timestamp. source_frame
 * may decrease; rendered_frames counts all frames actually processed by the
 * transport (including paused silence), not gated host frames. completed_* is
 * a conservative post-block lower bound: the snapshot may already show a
 * newer block. last_move_sequence is the callback-observed motion target,
 * initialized by the Begin sequence and updated by Move; it is NOT a structural
 * receipt. playing reports renderer motion admission, including paused cueing
 * during a top lease, not the intent that will be restored at release.
 * accepted_* and rim_gesture are serialized control-side intent, not callback
 * evidence. Device failure fields are independent sticky snapshots. */
typedef struct sq_transport_snapshot_v1 {
  uint64_t owner, output_stream_epoch, source_id, generation;
  uint64_t completed_structural_sequence, last_move_sequence, rendered_frames;
  uint64_t traversal_revision, top_gesture, rim_gesture;
  uint64_t accepted_source_id, accepted_generation, accepted_structural_sequence;
  uint64_t natural_end_count, natural_end_source_id, natural_end_generation;
  uint64_t natural_end_traversal_revision, natural_end_output_stream_epoch;
  double source_frame, rate;
  uint32_t playing, transport_flags, device_result;
  int32_t native_error;
} sq_transport_snapshot_v1;
enum {
  SQ_TRANSPORT_OUTPUT_OPEN = 1u, SQ_TRANSPORT_OUTPUT_STARTED = 2u,
  SQ_TRANSPORT_TOP_AT_ZERO = 4u
};

/* Nonzero owner identifies this output lifetime. Sample rate 8000..192000 Hz,
 * block limit 1..65536 stereo frames. Create does not open an OS device. */
SQ_API sq_transport_result sq_transport_create(uint64_t owner, uint32_t output_rate_hz,
    uint32_t max_block_frames, sq_transport_device **out);
/* One fully resident local stereo Float32 source with finite samples in the
 * inclusive range [-1, 1], copied synchronously; caller may free input
 * immediately. No encoded input. source_id/generation nonzero,
 * generation strictly increases; base_speed in 0.25..4 (pitch-coupled).
 * Replacement is paused at frame zero and retires any accepted top/rim lease.
 * Submitted structural operations return a sequence; only submit one
 * at a time (BUSY until the preceding callback completion). Failed operations
 * return sequence 0. After open-paused, start_output lets callbacks acknowledge
 * Attach/Seek/etc.; PLAY is separate. No audio is played by start_output alone. */
SQ_API sq_transport_result sq_transport_attach_pcm(sq_transport_device *host, uint64_t owner,
    uint64_t source_id, uint64_t generation, uint32_t source_rate_hz, const float *stereo_pcm,
    uint32_t source_frames, double base_speed, uint64_t *sequence);

enum {
  SQ_TRANSPORT_FILE_NONE = 0, SQ_TRANSPORT_FILE_PREPARING = 1,
  SQ_TRANSPORT_FILE_READY = 2, SQ_TRANSPORT_FILE_BUFFERING = 3,
  SQ_TRANSPORT_FILE_FAILED = 4, SQ_TRANSPORT_FILE_DRAINING = 5,
  SQ_TRANSPORT_FILE_DRAINED = 6, SQ_TRANSPORT_FILE_PRIMED = 7
};
enum {
  SQ_TRANSPORT_FILE_HELD_ZERO = 1u, SQ_TRANSPORT_FILE_NO_DATA = 2u,
  SQ_TRANSPORT_FILE_WORKER_JOINED = 4u
};
enum {
  SQ_TRANSPORT_FILE_PAGE_FRAMES = 24000, SQ_TRANSPORT_FILE_PCM_CAP_FRAMES = 192000,
  SQ_TRANSPORT_FILE_MAX_PATH_BYTES = 4095, SQ_TRANSPORT_FILE_MAX_BYTES = 134217728
};

/* source_frames/source_rate_hz is exact duration in seconds. Before prepare
 * settles both are zero. PRIMED confirms the worker decoded the initial window
 * without starting output. It does not attest to callback residency or permit
 * Play. assignment_sequence is the Engine FIFO sequence or
 * zero before assignment. retire_sequence is zero for a pre-assignment cancel.
 * Window bounds describe the last post-block-acknowledged page set [first,end).
 * missing_pcm_frames counts actual renderer misses; NO_DATA describes the
 * current cursor, including paused seek demand. HELD_ZERO is scratch rest, not
 * a decoder miss. decoder_status is the signed sq_file_status (0 on success);
 * failure_frame is the failed read page start, or UINT64_MAX for a prepare error.
 * The terminal readback remains attributable after drain (until the next file).
 */
typedef struct sq_transport_file_state_v1 {
  uint64_t source_id, generation, source_frames, assignment_sequence, retire_sequence;
  uint64_t window_first_frame, window_end_frame, missing_pcm_frames, failure_frame;
  uint32_t source_rate_hz, phase, flags;
  int32_t decoder_status;
} sq_transport_file_state_v1;

/* Asynchronous local prepare. No URL, network or remote acquisition. The
 * control owner authorizes an immutable regular file and retains that lease
 * through DRAINED/close. Path is copied, absolute, and final symlinks refused;
 * caller owns ancestor/local-volume trust. The FD variant takes exclusive
 * ownership of each nonnegative fd on EVERY outcome; it must be read-only,
 * CLOEXEC, and must not be used via an alias. One active file; a new source must
 * wait for actual drain. First file attach requires no PCM source (use a fresh
 * host if previously attached via PCM). Generations strictly increase across
 * admitted attaches, including failed or canceled prepares. */
SQ_API sq_transport_result sq_transport_attach_file(sq_transport_device *host, uint64_t owner,
    uint64_t source_id, uint64_t generation, const char *absolute_path, double base_speed);
SQ_API sq_transport_result sq_transport_attach_file_fd(sq_transport_device *host, uint64_t owner,
    uint64_t source_id, uint64_t generation, int owned_fd, double base_speed);
/* Call continuously on the serialized control lane (e.g. every 10 ms while
 * active), including while paused, seeking, failing, or draining. It consumes
 * bounded worker results and submits structural page updates; these may also
 * advance snapshot structural sequences. Poll without starting output to
 * obtain PRIMED (or FAILED). Start output to obtain assign/seek/
 * detach receipts. READY authorizes a Play attempt, which may still return BUSY
 * behind a structural receipt. No synchronous decode or worker wait here. */
SQ_API sq_transport_result sq_transport_file_poll(sq_transport_device *host, uint64_t owner,
    sq_transport_file_state_v1 *out);
/* Cancel an unassigned preparation or retire the assigned file. Retry BUSY
 * behind a prior FIFO receipt. DRAINED (not OK here) proves both the post-block
 * unassign and worker join. A failed HAL that cannot deliver the receipt must
 * instead be closed successfully before giving up the caller's source lease. */
SQ_API sq_transport_result sq_transport_detach_file(sq_transport_device *host, uint64_t owner,
    uint64_t source_id, uint64_t generation, uint64_t *sequence);

SQ_API sq_transport_result sq_transport_open_paused(sq_transport_device *host, uint64_t owner);
SQ_API sq_transport_result sq_transport_start_output(sq_transport_device *host, uint64_t owner);
/* PAUSE atomically stops source motion, retires both gesture kinds and settles
 * base pace without stopping the HAL. TOP_BEGIN admits a zero target in one
 * operation: exact zero if paused, or a 128-output-frame ramp if playing.
 * TOP_MOVE may coalesce; it cannot supersede initial hold before Begin ACK.
 * Without a fresher Move, held motion reaches zero after 40 ms of processed
 * frames from Move consumption, including the ramp. TOP_END and TOP_CANCEL
 * restore the pre-grab playing/paused intent at the current source cursor.
 * At the exact finite end, release parks at the restored pace: no forward
 * audio remains, and scratch does not produce a natural-end receipt. File
 * PLAY at that cursor returns BAD_STATE with sequence zero, even if READY.
 * To play again, SEEK_PAUSED to a frame before the end, await its receipt and
 * matching READY, then PLAY. Seeking to the exact end is only positioning.
 * Rim operations change only pace, never traversal; RIM_RETURN ramps over 128
 * output frames while playing. SET_BASE_SPEED replaces the pitch-coupled base
 * for this source/generation, ramping over 128 output frames while playing
 * (if the rate changes) or applying immediately while paused. It preserves
 * cursor continuity, play intent, traversal and EOF evidence; it is BAD_STATE
 * while either gesture is active. A structural ACK is not a ramp-completion ACK.
 * Top and rim cannot overlap. A BUSY retry must still belong to the captured owner. */
SQ_API sq_transport_result sq_transport_control(sq_transport_device *host, uint64_t owner,
    const sq_transport_command_v1 *command, uint64_t *sequence);
SQ_API sq_transport_result sq_transport_snapshot(sq_transport_device *host, uint64_t owner,
    sq_transport_snapshot_v1 *out);
/* On success drains the shared HAL lifecycle then releases the engine/PCM and
 * nulls *host. On DEVICE_ERROR the gated handle remains valid; retry close. */
SQ_API sq_transport_result sq_transport_close(sq_transport_device **host, uint64_t owner);

#ifdef __cplusplus
}
#endif
#endif
