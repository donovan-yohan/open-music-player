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
typedef struct sq_transport_master_reader_v1 sq_transport_master_reader_v1;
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
#define SQ_TRANSPORT_MIN_BASE_SPEED 0.84
#define SQ_TRANSPORT_MAX_BASE_SPEED 1.16

/* Reserved bytes/fields must be zero. All time coordinates are native: value
 * is fractional source frames for SEEK_PAUSED, signed speed multiplier for
 * TOP_MOVE (-8..8; 0 holds), absolute positive multiplier for RIM_STEP
 * (0.25..4, within +/-25% of base_speed), or finite absolute multiplier for
 * SET_BASE_SPEED (0.84..1.16 inclusive). Otherwise value must be 0. Gesture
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
  SQ_TRANSPORT_TOP_AT_ZERO = 4u, SQ_TRANSPORT_CUE_HELD = 8u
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
/* Off-audio-thread only. Consume an independently opened immutable local FD
 * using the same decoder as transport. Return the number of interleaved
 * [minimum, maximum] pairs across both channels (0 on failure), the exact
 * decoded extent, and up to 100 bins/sec, bounded by capacity (1..32768).
 * Bin i covers [floor(i*frames/bins), floor((i+1)*frames/bins)). */
SQ_API uint32_t sq_transport_measure_waveform_fd_v1(int owned_fd, uint32_t capacity,
    float *pairs, uint32_t *rate, uint64_t *frames);
/* Same signed extrema and frame grid as v1. Optionally returns interleaved
 * [low, mid, high] weighted RMS for those exact bins (bands has room for
 * 3 * capacity floats). Read bands only when *band_bins equals the positive
 * return count; 0 band_bins means the extrema were measured without spectrum. */
SQ_API uint32_t sq_transport_measure_waveform_fd_v2(int owned_fd, uint32_t capacity,
    float *pairs, uint32_t *rate, uint64_t *frames, float *bands, uint32_t *band_bins);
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

/* Additive stereo ABI on the same handle/output; no second create/open/start.
 * Legacy unversioned source calls address A. Use poll_v2 (instead of file_poll)
 * to maintain both workers on the same serialized control lane. */
enum { SQ_TRANSPORT_SLOT_A = 0, SQ_TRANSPORT_SLOT_B = 1, SQ_TRANSPORT_SLOT_COUNT = 2 };

/* First nonzero finite resident master summand for a slot assignment. This
 * is evidence of returned PCM, not an audibility test or a playback clock.
 * output_frame is the zero-based Engine output coordinate of that summand;
 * sort order is frame, then slot (A before B on a tie). All keys come from
 * the producing pull, not the live deck at read time. */
typedef struct sq_transport_master_contribution_v1 {
  uint64_t output_stream_epoch, source_id, generation, assignment_sequence;
  uint64_t traversal_revision, structural_sequence, output_frame;
  uint32_t slot, reserved;
} sq_transport_master_contribution_v1;

/* Optional, one reader per host, acquired before opening output. Use only on
 * the serialized control lane. Pass a pointer to a NULL-initialized handle on
 * first open. An occupied destination is refused; failure leaves *out unchanged.
 * This reader stays valid after host close;
 * drain after a successful close, then release. No operation implicitly
 * closes or controls audio. A released reader cannot be reopened. */
SQ_API sq_transport_result sq_transport_master_reader_open_v1(sq_transport_device *host,
    uint64_t owner, uint64_t output_stream_epoch, sq_transport_master_reader_v1 **out);
/* Destructive FIFO read. OK with a zero record means empty (not necessarily
 * closed). If a stalled reader fills the bounded FIFO, return the accepted
 * prefix in order, then EXHAUSTED permanently. Never infer lost occurrences
 * from later snapshots. Wrong owner/epoch does not consume the head. */
SQ_API sq_transport_result sq_transport_master_reader_next_v1(sq_transport_master_reader_v1 *reader,
    uint64_t owner, uint64_t output_stream_epoch, sq_transport_master_contribution_v1 *out);
SQ_API sq_transport_result sq_transport_master_reader_release_v1(
    sq_transport_master_reader_v1 **reader, uint64_t owner);
typedef struct sq_transport_slot_state_v2 {
  sq_transport_snapshot_v1 transport;
  sq_transport_file_state_v1 file;
} sq_transport_slot_state_v2;
typedef struct sq_transport_snapshot_v2 {
  sq_transport_slot_state_v2 slots[SQ_TRANSPORT_SLOT_COUNT];
} sq_transport_snapshot_v2;

/* Same FD custody rules as v1. Generations strictly increase per slot. The
 * worker may reach PRIMED with or without running output; staging never opens
 * output, assigns, starts playback or replaces an occupied slot. */
SQ_API sq_transport_result sq_transport_stage_fd_v2(sq_transport_device *host, uint64_t owner,
    uint32_t slot, uint64_t source_id, uint64_t generation, int owned_fd, double base_speed);
/* Explicitly assign the exact PRIMED file, paused at zero, on started output.
 * BUSY does not queue intent. After the assignment receipt and tap coverage,
 * explicit Play admits master motion (including later paused top scratch). */
SQ_API sq_transport_result sq_transport_commit_v2(sq_transport_device *host, uint64_t owner,
    uint32_t slot, uint64_t source_id, uint64_t generation, uint64_t *sequence);
/* v1 operations (including file Play refusal at exact decoded EOF), scoped
 * to one slot; gesture IDs increase per slot. PAUSE parks the slot without
 * dropping its assignment or affecting its peer. */
SQ_API sq_transport_result sq_transport_control_v2(sq_transport_device *host, uint64_t owner,
    uint32_t slot, const sq_transport_command_v1 *command, uint64_t *sequence);
SQ_API sq_transport_result sq_transport_detach_v2(sq_transport_device *host, uint64_t owner,
    uint32_t slot, uint64_t source_id, uint64_t generation, uint64_t *sequence);
/* Both transport states come from one callback publication. Output clock and
 * accepted/completed structural sequences are host-wide, not deck clocks.
 * File states are control-lane projections, not callback receipts. DRAINED
 * proves this slot's worker join and (if assigned) its own unassign receipt. */
SQ_API sq_transport_result sq_transport_poll_v2(sq_transport_device *host, uint64_t owner,
    sq_transport_snapshot_v2 *out);

/* Optional extension of the same poll. Index each receipt by its slot in
 * snapshot, whose callback owner, epoch, source, generation and traversal
 * are its key. Zero means no matching post-block Play; a refill, Pause or
 * natural end never writes a Play receipt. v1 and v2 layouts are unchanged. */
typedef struct sq_transport_play_snapshot_v1 {
  sq_transport_snapshot_v2 snapshot;
  uint64_t applied_play_sequences[SQ_TRANSPORT_SLOT_COUNT];
} sq_transport_play_snapshot_v1;
SQ_API sq_transport_result sq_transport_poll_play_v1(sq_transport_device *host, uint64_t owner,
    sq_transport_play_snapshot_v1 *out);

/* Absolute stereo sample maxima of the latest complete device return. A/B
 * are master summands before joint protection, master is returned Float32
 * after protection. No headphone samples. Display levels decay in render
 * time; clip_mask holds >= full scale for 500ms (left bit 0, right bit 1).
 * Join only to the identical output epoch, rendered_frames and completed
 * structural sequence in poll_v2. BUSY means no usable return, not silence. */
typedef struct sq_transport_peak_v1 {
  double left, right, display_left, display_right;
  uint64_t clip_mask;
} sq_transport_peak_v1;
typedef struct sq_transport_meters_v1 {
  uint64_t output_stream_epoch, rendered_frames, structural_sequence;
  sq_transport_peak_v1 a, b, master;
} sq_transport_meters_v1;
SQ_API sq_transport_result sq_transport_read_meters_v1(sq_transport_device *host, uint64_t owner,
    sq_transport_meters_v1 *out);

/* One off-renderer candidate per occupied, explicitly committed file slot.
 * Stage consumes the FD under v2 rules, without changing either live deck.
 * Every operation is keyed to the same output, incumbent and candidate. */
typedef struct sq_transport_replacement_key_v1 {
  uint64_t output_stream_epoch;
  uint64_t incumbent_source_id, incumbent_generation;
  uint64_t source_id, generation;
  uint32_t slot, reserved;
} sq_transport_replacement_key_v1;
typedef struct sq_transport_replacement_state_v1 {
  /* Before commit, this is the off-renderer file. After commit, use poll_v2
   * for the current deck's exact paused READY and assignment receipt. */
  sq_transport_file_state_v1 candidate;
  uint32_t outgoing_drained, reserved;
} sq_transport_replacement_state_v1;
SQ_API sq_transport_result sq_transport_replace_stage_fd_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, int owned_fd, double base_speed);
SQ_API sq_transport_result sq_transport_replace_poll_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, sq_transport_replacement_state_v1 *out);
/* Commit is the irreversible admission point: one FIFO entry replaces only
 * this slot at paused source-frame zero. BUSY does not queue intent. Exact
 * retry returns the same sequence; no implicit bridge to another incumbent. */
SQ_API sq_transport_result sq_transport_replace_commit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, uint64_t *sequence);
/* Cancel retires only an uncommitted candidate, even while the FIFO is busy.
 * Wait for exact candidate DRAINED after cancel, or outgoing_drained after
 * commit, before releasing the corresponding caller file pin. Shared close
 * drains both as well. Candidate receipt is retained until the next stage. */
SQ_API sq_transport_result sq_transport_replace_cancel_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_replacement_key_v1 *key);

/* Positive B vacancy on the running output. A successful observation binds
 * the callback tombstone and producer frontier separately. The callback
 * generation is zero until B has bound; the accepted generation can already
 * be nonzero after a never-bound stage drains. Neither zero is a wildcard.
 * No file, reader join or structural command may be owed.
 * This is replacement admission, never a mixer or terminal master key. */
typedef struct sq_transport_vacant_peer_v1 {
  uint64_t output_stream_epoch, callback_generation, accepted_generation;
} sq_transport_vacant_peer_v1;
SQ_API sq_transport_result sq_transport_vacant_peer_v1_read(sq_transport_device *host, uint64_t owner,
    uint64_t expected_output_stream_epoch, sq_transport_vacant_peer_v1 *out);
/* A-only replacement that retains the exact vacancy through FIFO admission.
 * Stage consumes the FD on all returns. A stale vacancy at commit retires
 * the candidate; poll/cancel and drain custody use the existing v1 endpoints.
 * The v1 commit cannot bypass a vacancy-qualified stage. */
SQ_API sq_transport_result sq_transport_replace_stage_fd_v2(sq_transport_device *host, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, const sq_transport_vacant_peer_v1 *peer,
    int owned_fd, double base_speed);
SQ_API sq_transport_result sq_transport_replace_commit_v2(sq_transport_device *host, uint64_t owner,
    const sq_transport_replacement_key_v1 *key, const sq_transport_vacant_peer_v1 *peer, uint64_t *sequence);

/* Additive mixer ABI on the same owner lane and output as v1/v2. */
enum {
  SQ_TRANSPORT_MIXER_FILTER = 1, SQ_TRANSPORT_MIXER_FADER = 2,
  SQ_TRANSPORT_MIXER_CROSSFADER = 3, SQ_TRANSPORT_MIXER_CROSSFADER_BYPASS = 4,
  SQ_TRANSPORT_MIXER_PFL = 5,
  SQ_TRANSPORT_MIXER_GAIN = 6, /* Gain-only submit; rejected by submit_v1/v2. */
  SQ_TRANSPORT_MIXER_EQ_LOW = 7, SQ_TRANSPORT_MIXER_EQ_MID = 8, SQ_TRANSPORT_MIXER_EQ_HIGH = 9,
  SQ_TRANSPORT_MIXER_PFL_BLEND = 10,
  SQ_TRANSPORT_MIXER_PAIR = 2,
  SQ_TRANSPORT_STALE_EPOCH = 11,
  SQ_TRANSPORT_ROUTE_UNAVAILABLE = 12
};
enum {
  SQ_TRANSPORT_MIXER_NONE = 0, SQ_TRANSPORT_MIXER_APPLIED = 1,
  SQ_TRANSPORT_MIXER_REFUSED = 2
};
typedef struct sq_transport_mixer_assignment_v1 {
  uint64_t source_id, generation;
} sq_transport_mixer_assignment_v1;
typedef struct sq_transport_mixer_command_v1 {
  uint64_t output_stream_epoch;
  sq_transport_mixer_assignment_v1 slots[SQ_TRANSPORT_SLOT_COUNT];
  double value;
  uint32_t operation, slot;
} sq_transport_mixer_command_v1;
typedef struct sq_transport_mixer_receipt_v1 {
  uint64_t sequence, output_stream_epoch, completed_structural_sequence;
  uint32_t result, reserved;
} sq_transport_mixer_receipt_v1;

/* Same close and owner lane as sq_transport_close, with a terminal observation
 * from the incumbent output. No handle is available after successful close.
 * A non-OK return clears out, does not grant drain, and retains a live handle
 * (if any). On OK, drained=1 does not by itself grant a handback. Match the
 * captured owner, epoch and current occurrence ticket before using a CURRENT
 * slot. Compare the structural frontiers to detect unconsumed commands. */
enum {
  SQ_TRANSPORT_TERMINAL_NONE = 0, SQ_TRANSPORT_TERMINAL_OBSERVED = 1,
  SQ_TRANSPORT_TERMINAL_NO_RENDER = 2, SQ_TRANSPORT_TERMINAL_DEVICE_FAULT = 3,
  SQ_TRANSPORT_TERMINAL_SNAPSHOT_UNAVAILABLE = 4
};
enum {
  SQ_TRANSPORT_TERMINAL_SLOT_NONE = 0, SQ_TRANSPORT_TERMINAL_SLOT_CURRENT = 1,
  SQ_TRANSPORT_TERMINAL_SLOT_UNASSIGNED = 2, SQ_TRANSPORT_TERMINAL_SLOT_RETIRED = 3,
  SQ_TRANSPORT_TERMINAL_SLOT_UNAVAILABLE = 4
};
enum {
  SQ_TRANSPORT_TERMINAL_INTENT_NONE = 0, SQ_TRANSPORT_TERMINAL_INTENT_PAUSED = 1,
  SQ_TRANSPORT_TERMINAL_INTENT_PLAYING = 2, SQ_TRANSPORT_TERMINAL_INTENT_SCRATCH = 3,
  SQ_TRANSPORT_TERMINAL_INTENT_ENDED = 4
};
enum {
  SQ_TRANSPORT_TERMINAL_ON_AIR_NONE = 0,
  SQ_TRANSPORT_TERMINAL_ON_AIR_UNAVAILABLE_NO_SETTLED_MASTER = 1,
  SQ_TRANSPORT_TERMINAL_ON_AIR_A_ONLY = 2,
  SQ_TRANSPORT_TERMINAL_ON_AIR_B_ONLY = 3,
  /* Discrete route only: returned sole-A natural EOF, not a moving master. */
  SQ_TRANSPORT_TERMINAL_ON_AIR_A_NATURAL_END = 4
};
typedef struct sq_transport_terminal_slot_v1 {
  uint64_t source_id, generation, traversal_revision;
  double source_frame;
  uint32_t source_rate_hz, state, intent, reserved;
} sq_transport_terminal_slot_v1;
typedef struct sq_transport_close_outcome_v1 {
  uint64_t owner, output_stream_epoch, rendered_frames;
  uint64_t accepted_structural_sequence, completed_structural_sequence;
  uint32_t output_rate_hz, drained, terminal_state, on_air;
  uint32_t device_result;
  int32_t native_error;
  sq_transport_terminal_slot_v1 slots[SQ_TRANSPORT_SLOT_COUNT];
  sq_transport_mixer_receipt_v1 mixer;
} sq_transport_close_outcome_v1;

/* With OBSERVED, CURRENT slots carry exact callback end cursors in source
 * frames at that slot's source_rate_hz and renderer intent (not producer
 * admission). SCRATCH and ENDED are not playable ordinary intents. Other slot
 * states carry no cursor/key. A_ONLY/B_ONLY attest the final returned master
 * block for these two CURRENT assignments, epoch, and equal structural
 * frontiers: one ordinary playing route with PCM and the peer held at settled
 * zero master gain. This is routing even for digital silence; PFL and mixer
 * command receipts are independent. A_NATURAL_END is a discrete-only receipt
 * for an exact, returned A crossing with only silence on both buses afterward;
 * it never selects a moving slot. Other values never authorize handback.
 * None of these fields are hardware presentation timing. */
SQ_API sq_transport_result sq_transport_close_v1(sq_transport_device **host, uint64_t owner,
    uint64_t expected_output_stream_epoch, sq_transport_close_outcome_v1 *out);

/* Additive explicit Continue request. Capture current A and the exact
 * positively observed B vacancy under the same output epoch; structural_sequence
 * must be accepted AND completed when the request enters and at cutoff. */
typedef struct sq_transport_vacant_a_continue_key_v1 {
  sq_transport_vacant_peer_v1 peer;
  uint64_t source_id, generation, traversal_revision, structural_sequence;
} sq_transport_vacant_a_continue_key_v1;
typedef struct sq_transport_vacant_a_continue_v1 {
  sq_transport_vacant_peer_v1 peer;
  uint64_t master_block_first_frame; /* Output-frame clock, not a source cursor. */
  double master_gain;
  uint32_t master_block_frames, certified;
} sq_transport_vacant_a_continue_v1;
typedef struct sq_transport_vacant_a_close_outcome_v1 {
  sq_transport_close_outcome_v1 terminal;
  sq_transport_vacant_a_continue_v1 vacant_a;
} sq_transport_vacant_a_close_outcome_v1;
/* Same one-close operation and unchanged v1 terminal projection; a valid
 * same-epoch request still drains on semantic refusal. Only certified == 1
 * authorizes explicit A continuation using terminal.slots[A]'s final interior
 * cursor. No natural EOF or device presentation timestamp is certified here.
 * Incomplete/suppressed callbacks and quanta split into multiple Engine blocks
 * are not certified by this version. Shape, owner or epoch errors don't close. */
SQ_API sq_transport_result sq_transport_close_vacant_a_v1(sq_transport_device **host, uint64_t owner,
    const sq_transport_vacant_a_continue_key_v1 *key, sq_transport_vacant_a_close_outcome_v1 *out);

/* FILTER: [-1,1] = LP / exact dry center / HP. FADER: linear [0,1].
 * Both address one assigned slot (A/B); zero the other key. CROSSFADER and
 * CROSSFADER_BYPASS use slot=MIXER_PAIR and both callback keys from poll_v2's
 * transport.source_id/generation (not accepted_* or file state). A vacant
 * slot uses {0, callback generation}; at least one slot must be assigned.
 * CROSSFADER: [0,1] = A only to B only. Each side remains at unity on
 * its own half and both are at unity at 0.5, before master peak protection.
 * BYPASS: value=0, targets unity for both assigned sides. A new assignment
 * starts dry/unity with PFL off; reissue targets with the new keys. PFL
 * addresses one assigned slot (zero the other key); value is exactly 0 (off)
 * or 1 (on). It requires a started MASTER_12_PHONES_34 route, never folds to
 * stereo, does not change transport intent, and bypasses mixer attenuation.
 * OK means queued in the shared structural FIFO; any failure sets *sequence
 * to 0. BUSY does not retain intent. No mixer control starts a deck. */
SQ_API sq_transport_result sq_transport_mixer_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_mixer_command_v1 *command, uint64_t *sequence);
/* Same command and post-block receipt as v1. Additionally admits ±6 dB
 * EQ_LOW/MID/HIGH on one exact deck. 0 dB is flat. EQ precedes the sweep
 * filter and all DJ attenuation; PFL uses the same pre-fader tone tap. */
SQ_API sq_transport_result sq_transport_mixer_submit_v2(sq_transport_device *host, uint64_t owner,
    const sq_transport_mixer_command_v1 *command, uint64_t *sequence);
/* Optional capability: admits only GAIN on one exact assigned deck (zero
 * peer key), finite linear trim [0,2] with unity at 1. Master only; does not
 * set the channel fader, transport gain or PFL. New assignments start at 1.
 * Uses the same command layout, FIFO and post-block mixer_read_v1 receipt. */
SQ_API sq_transport_result sq_transport_mixer_gain_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_mixer_command_v1 *command, uint64_t *sequence);
/* Optional PFL_BLEND only. On a started split output, anchor this shared
 * control to primary A (zero peer key), independent of B occupancy. Slew
 * phones from pure selected PFL (0, default) to post-sum master (1).
 * A replacement or epoch change resets it. Same FIFO and mixer_read_v1. */
SQ_API sq_transport_result sq_transport_mixer_pfl_blend_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_mixer_command_v1 *command, uint64_t *sequence);
/* Automatic entrance only: same exact pair and post-block receipt as a manual
 * crossfader. Refused by the renderer unless both decks are ordinarily playing. */
SQ_API sq_transport_result sq_transport_mixer_entrance_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_mixer_command_v1 *command, uint64_t *sequence);
/* Latest callback outcome at or below the reported post-block structural
 * frontier, not a history, enqueue receipt or ramp-completion ACK. NONE has
 * zero sequence/epoch; otherwise epoch is the submitted epoch, even on
 * REFUSED. Stem commands advance the frontier but report only to stem_read.
 * Pre-admission refusals do not change the receipt. Match result, sequence
 * and epoch. This read does not service file workers; continue poll_v2. */
SQ_API sq_transport_result sq_transport_mixer_read_v1(sq_transport_device *host, uint64_t owner,
    sq_transport_mixer_receipt_v1 *out);

enum { SQ_TRANSPORT_STEM_BIND, SQ_TRANSPORT_STEM_REFILL, SQ_TRANSPORT_STEM_GAIN, SQ_TRANSPORT_STEM_RETIRE };
typedef struct sq_transport_stem_slot_v1 {
  uint64_t source, generation, assignment, traversal, binding;
} sq_transport_stem_slot_v1;
typedef struct sq_transport_stem_command_v1 {
  uint64_t epoch, source, generation, assignment, traversal, binding;
  uint32_t slot, operation;
  uint64_t source_frames, first_frame;
  uint32_t frames, channel;
  const float *samples[5]; /* vocals, melody, bass, kick, percussion */
  double gain;
} sq_transport_stem_command_v1;
typedef struct sq_transport_wet_scope_v1 {
  uint64_t epoch, structural_sequence;
  sq_transport_stem_slot_v1 slots[SQ_TRANSPORT_SLOT_COUNT];
} sq_transport_wet_scope_v1;

/* Same serialized mixer producer. Bind/refill stage immutable, independently
 * origin-qualified 48 kHz member PCM for this exact signed raw assignment.
 * Both stage dry unless selected by an existing exact wet grant. Bind names
 * the prior binding (zero for fresh assignment); a successful bind creates
 * the sequence as its binding. Gain is linear [0,1]. Zero unused fields.
 *
 * On OK, keep all admitted arrays alive. Refused completion releases only the
 * candidate; Applied replacement/retire releases only the outgoing borrow.
 * Also safe after exact assignment retirement ACK or permanent drained close.
 * No other queued/current borrow may reference released bytes. Read the exact
 * stem receipt before submitting another stem operation; unrelated mixer
 * commands cannot overwrite this lane. None of disable, pause, or returned
 * audio is a release fence. */
SQ_API sq_transport_result sq_transport_stem_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_stem_command_v1 *command, uint64_t *sequence);
SQ_API sq_transport_result sq_transport_stem_read_v1(sq_transport_device *host, uint64_t owner,
    uint64_t sequence, sq_transport_mixer_receipt_v1 *out);

/* Explicitly enable only after the exact current page(s) and structural
 * frontier are complete. Zero a peer's binding to leave it raw, not its
 * assignment/traversal key. Returned token is scoped to this owner/epoch;
 * disable it before leaving the visit or changing its source/traversal.
 * Disable never queues, also works during a held callback, and only revokes
 * that token. Only natural interior exhaustion of the still-current page
 * can return raw and keep the grant for a later coherent covered refill. A
 * lost or split-incoherent return retires it; a fresh grant needs fresh
 * binding(s). This is admission, not evidence of a wet
 * return. No UI or automatic activation is provided by these operations. */
SQ_API sq_transport_result sq_transport_wet_enable_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_wet_scope_v1 *scope, uint64_t *token);
/* Control-lane liveness only; not an audible-selection receipt. */
SQ_API sq_transport_result sq_transport_wet_current_v1(sq_transport_device *host, uint64_t owner,
    uint64_t epoch, uint64_t token);
SQ_API sq_transport_result sq_transport_wet_disable_v1(sq_transport_device *host, uint64_t owner,
    uint64_t epoch, uint64_t token);

enum {
  SQ_TRANSPORT_ROUTE_NONE = 0,
  SQ_TRANSPORT_ROUTE_STEREO = 1,
  SQ_TRANSPORT_ROUTE_MASTER_12_PHONES_34 = 2,
  SQ_TRANSPORT_ROUTE_UID_MAX_BYTES = 1023
};
typedef struct sq_transport_route_state_v1 {
  uint64_t output_stream_epoch;
  uint32_t layout, reserved;
} sq_transport_route_state_v1;

/* Alternative to open_paused, NOT a reconfiguration. Pass the exact, locally
 * selected CoreAudio device UID (NUL-terminated UTF-8; no display name, MIDI
 * ID, prefix or default device alias). Only an independently qualified USB
 * DDJ-FLX4 with an exact nominal rate matching create() and negotiated
 * 1/2 master + 3/4 phones is admitted. No fallback or
 * change to the system default. After a failed platform attempt or loss,
 * close the retained handle and use a fresh owner/epoch; no retry or stereo
 * fallback on the same handle. Argument validation never opens an output. */
SQ_API sq_transport_result sq_transport_open_headphones_v1(sq_transport_device *host, uint64_t owner,
    const char *output_device_uid);
/* Negotiated output, not an inventory or proof of jack connection. NONE and
 * epoch 0 before open and after failure/retirement. A negotiated paused route
 * can be read before Start; PFL admission additionally requires Start. Continue
 * using poll_v2 to service workers, mixer_read_v1 for the post-block receipt. */
SQ_API sq_transport_result sq_transport_route_read_v1(sq_transport_device *host, uint64_t owner,
    sq_transport_route_state_v1 *out);

/* Manual source-coordinate loops for explicitly committed (v2) files only.
 * Same serialized owner, slots and output; no change to v1/v2 layouts. */
enum {
  SQ_TRANSPORT_LOOP_IN = 1, SQ_TRANSPORT_LOOP_OUT = 2, SQ_TRANSPORT_LOOP_EXIT = 3,
  SQ_TRANSPORT_LOOP_RANGE = 4,
  SQ_TRANSPORT_STALE_TRAVERSAL = 13, SQ_TRANSPORT_LOOP_RANGE_UNAVAILABLE = 14
};
enum { SQ_TRANSPORT_LOOP_NONE = 0, SQ_TRANSPORT_LOOP_APPLIED = 1, SQ_TRANSPORT_LOOP_REFUSED = 2 };
typedef struct sq_transport_loop_command_v1 {
  uint64_t output_stream_epoch, source_id, generation, traversal_revision;
  uint32_t operation, slot;
} sq_transport_loop_command_v1;
typedef struct sq_transport_loop_receipt_v1 {
  uint64_t sequence, completed_structural_sequence, output_stream_epoch, source_id, generation;
  uint64_t command_traversal_revision, traversal_revision;
  double loop_in_frame, loop_out_frame;
  uint32_t result, operation, slot, reserved;
} sq_transport_loop_receipt_v1;

/* Use the exact callback key from poll_v2, including traversal_revision.
 * IN captures the consuming cursor (and clears a previous OUT). OUT captures
 * the consuming cursor, activates [in,out) and jumps to IN without changing
 * Play/Pause intent. EXIT clears both marks and never moves the cursor or
 * changes pace, even during rate return. Top scratch owns the cursor and
 * refuses loop commands while leased; starting scratch or seeking clears marks.
 * IN/OUT require forward pace. OUT requires an IN on this traversal and the
 * complete range, including interpolation taps, in the acknowledged window
 * (normally four 24,000-frame pages; no allocation or seek for manual loops). Known
 * nonresident range returns LOOP_RANGE_UNAVAILABLE: place closer marks within
 * the current window. The consuming cursor may advance beyond coverage before
 * application; then read REFUSED and re-mark within coverage. Neither refusal
 * jumps or interrupts playback. Pin remains through a post-block loop clear
 * or assignment retirement; ordinary refill resumes afterward.
 * OK only queues the operation; failures set *sequence to zero. */
SQ_API sq_transport_result sq_transport_loop_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_loop_command_v1 *command, uint64_t *sequence);
/* Additive atomic [in_frame,out_frame) on the same signed file slot. Command
 * operation must be RANGE. Coordinates are finite source frames, not output
 * frames. A missing range and its interpolation guard may be staged by the
 * assigned decoder in unused slots of its fixed PCM pool. BUSY with sequence
 * zero never queued a loop: retry only the original still-authorized edge.
 * A range that cannot fit alongside live pages returns LOOP_RANGE_UNAVAILABLE.
 * Staging alone never changes marks, cursor or playback. Adoption of staged
 * PCM and the jump are one callback operation, settled at its post-block ACK.
 * A manual mark/active loop or held top refuses admission. Consumption jumps
 * to in_frame without changing Play/Pause. Read through loop_read_v1. */
SQ_API sq_transport_result sq_transport_loop_range_submit_v1(sq_transport_device *host,
    uint64_t owner, const sq_transport_loop_command_v1 *command,
    double in_frame, double out_frame, uint64_t *sequence);
/* Latest exact post-block loop command for this slot/assignment, not a queue
 * or live cursor. Match sequence, epoch, slot, source, generation, submitted
 * traversal and operation. APPLIED OUT or RANGE establishes a new traversal
 * (equal to sequence). Marks are as of that outcome (-1 means unset); a later
 * Seek or Top Begin invalidates them by changing the deck traversal. After
 * acknowledged detach, NONE has only slot/frontier and unset marks. A newer
 * pre-ACK snapshot and pre-admission failures never replace the old receipt.
 * Continue poll_v2 for worker service and current traversal. */
SQ_API sq_transport_result sq_transport_loop_read_v1(sq_transport_device *host, uint64_t owner,
    uint32_t slot, sq_transport_loop_receipt_v1 *out);

enum { SQ_TRANSPORT_HOTCUE_TARGET_UNAVAILABLE = 15 };
enum { SQ_TRANSPORT_HOTCUE_NONE = 0, SQ_TRANSPORT_HOTCUE_APPLIED = 1, SQ_TRANSPORT_HOTCUE_REFUSED = 2 };
typedef struct sq_transport_hotcue_command_v1 {
  uint64_t output_stream_epoch, source_id, generation, traversal_revision;
  double target_frame;
  uint32_t slot, reserved;
} sq_transport_hotcue_command_v1;
typedef struct sq_transport_hotcue_receipt_v1 {
  sq_transport_hotcue_command_v1 command;
  uint64_t sequence, completed_structural_sequence, traversal_revision;
  uint32_t result, reserved;
} sq_transport_hotcue_receipt_v1;

/* Recall a fractional source frame on an explicitly committed v2 file. Use the
 * exact poll_v2 callback key, including traversal. The forward native voice
 * keeps its consuming Play/Pause intent and pace; no Play is implicit. Recall
 * clears the deck's loop on success. A target must be in [0, source_frames)
 * with both taps in the acknowledged window, otherwise TARGET_UNAVAILABLE
 * (no seek/refill fallback). Normal rolling page service still applies after
 * recall. Reserved fields must be zero. OK only queues; failures set sequence
 * to zero; a BUSY retry may use only the originally captured command. */
SQ_API sq_transport_result sq_transport_hotcue_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_hotcue_command_v1 *command, uint64_t *sequence);
/* Latest exact post-block recall for this slot/assignment. Match the submitted
 * command and sequence, not the shared frontier or current cursor. APPLIED
 * establishes traversal=sequence; REFUSED leaves the submitted traversal.
 * Later operations can already have advanced the live traversal. NONE after
 * acknowledged detach has only command.slot and the shared frontier set.
 * Continue poll_v2 for current traversal and worker service. */
SQ_API sq_transport_result sq_transport_hotcue_read_v1(sq_transport_device *host, uint64_t owner,
    uint32_t slot, sq_transport_hotcue_receipt_v1 *out);

// Optional file-host capability. PREPARE reserves private decoder pages and
// returns BUSY or PREPARED, always with sequence zero. Exact COMMIT alone can
// publish a jump; CANCEL never changes the current cursor or renderer window.
enum { SQ_TRANSPORT_HOTCUE_PREPARE = 1, SQ_TRANSPORT_HOTCUE_COMMIT = 2, SQ_TRANSPORT_HOTCUE_CANCEL = 3 };
enum { SQ_TRANSPORT_HOTCUE_PREPARED = 16 };
SQ_API sq_transport_result sq_transport_hotcue_window_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_hotcue_command_v1 *command, uint64_t ticket, uint32_t action, uint64_t *sequence);

/* Ordinary Play/Pause on an explicitly committed v2 file. Use the exact
 * poll_v2 key captured with the intent. Only SQ_TRANSPORT_PLAY and
 * SQ_TRANSPORT_PAUSE are accepted. A BUSY retry must keep the same key.
 * OK queues on the shared structural lane; failures set sequence to zero.
 * Observe the post-block frontier and current state via poll_v2. */
typedef struct sq_transport_play_pause_command_v1 {
  uint64_t output_stream_epoch, source_id, generation, traversal_revision;
  uint32_t operation, slot;
} sq_transport_play_pause_command_v1;
SQ_API sq_transport_result sq_transport_play_pause_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_play_pause_command_v1 *command, uint64_t *sequence);

/* Automatic pre-EOF Mix In only. Both traversals must still be eligible at
 * dequeue. OK reserves a structural sequence, not a Play receipt. After the
 * consuming block poll_play_v1 reports that sequence only if Play applied. */
typedef struct sq_transport_entrance_slot_v1 { uint64_t source_id, generation, traversal_revision; } sq_transport_entrance_slot_v1;
typedef struct sq_transport_entrance_play_v1 {
  uint64_t output_stream_epoch;
  sq_transport_entrance_slot_v1 slots[SQ_TRANSPORT_SLOT_COUNT];
  uint32_t incoming, reserved;
} sq_transport_entrance_play_v1;
SQ_API sq_transport_result sq_transport_entrance_play_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_entrance_play_v1 *command, uint64_t *sequence);

/* Transport CUE reuses the fixed coordinate receipt shape, not the hot-cue
 * command or journal. In the CUE functions, command.reserved carries its
 * operation; v1 accepts only PRESS or RELEASE. PRESS jumps and starts a momentary preview if paused, or
 * jumps and keeps playing if already in Play. RELEASE requires the exact PRESS
 * traversal and same target, and returns only a momentary preview (even at EOF
 * or after the original taps rolled out). Readiness then follows file refill.
 * Submit OK is admission only. Read returns the exact post-block result;
 * receipt.reserved is one only for an applied paused-to-audition PRESS. */
enum { SQ_TRANSPORT_CUE_PRESS = 1, SQ_TRANSPORT_CUE_RELEASE = 2 };
/* A new jog gesture conflicts with a held transport CUE. No gesture or sequence was admitted. */
enum { SQ_TRANSPORT_JOG_CUE_CONFLICT = 18 };
SQ_API sq_transport_result sq_transport_cue_submit_v1(sq_transport_device *host, uint64_t owner,
    const sq_transport_hotcue_command_v1 *command, uint64_t *sequence);
SQ_API sq_transport_result sq_transport_cue_read_v1(sq_transport_device *host, uint64_t owner,
    uint32_t slot, sq_transport_hotcue_receipt_v1 *out);

/* v2 PRESS at a nonresident anchor stages a private worker window. STAGING
 * and STAGED have sequence zero and never arm deferred callback work. Only
 * COMMIT_STAGED on the same captured key can submit that window and PRESS
 * together; the v1 read receipt still names PRESS. CANCEL_STAGED revokes the
 * exact unadmitted request, even during an entered read, with OK/sequence 0.
 * Poll normally to maintain the incumbent window while staging. A resident
 * PRESS and RELEASE retain v1 behavior. */
enum { SQ_TRANSPORT_CUE_COMMIT_STAGED = 3, SQ_TRANSPORT_CUE_CANCEL_STAGED = 4 };
enum { SQ_TRANSPORT_CUE_STAGING = 16, SQ_TRANSPORT_CUE_STAGED = 17 };
SQ_API sq_transport_result sq_transport_cue_submit_v2(sq_transport_device *host, uint64_t owner,
    const sq_transport_hotcue_command_v1 *command, uint64_t *sequence);

#ifdef __cplusplus
}
#endif
#endif
