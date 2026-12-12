#pragma once
#define SOUNDQ_LIVE_TEMPO_API 1
#define SOUNDQ_NATURAL_END_API 1

#include <array>
#include <atomic>
#include <cstdint>
#include <memory>
#include <vector>

namespace soundq::transport {

// Portable engine, not an OS player. One serialized producer, one render consumer.
// Borrowed PCM is immutable interleaved stereo float32 at sourceRate. Keep it alive
// until output is quiesced and Engine destroyed (prototype lifetime policy).
struct Source {
    const float* samples = nullptr;
    uint64_t frames = 0;
    uint32_t sourceRate = 0;
    uint64_t identity = 0;
};

// Logical extent is independent of resident PCM. Decoder workers fill immutable
// pages, then the serialized control producer publishes descriptors. Missing
// interpolation taps hold/silence only that deck, never create logical EOF.
struct PagedSource {
    // Zero explicitly means unknown/unsealed decoded end, NOT current coverage.
    // Positive frames are exact. Only ordinary paged playback permits unknown.
    uint64_t frames = 0;
    uint32_t sourceRate = 0;
    uint64_t identity = 0;
    // Initial ordinary listening speed, applied with the first window and no
    // ramp. The producer must supply pages already prepared for this speed.
    double speed = 1;
    // Opt-in for raw, unshifted, finite source-coordinate PCM on signed DJ
    // decks. Replacements/rate changes must retain that same coordinate map.
    // Not compatible with queue crossfades or ordinary single-stem bindings.
    bool signedPerformance = false;
};
// Ordinary listening speed bounds accepted by the engine envelope. Products may
// admit a narrower range; the engine never interprets speed as BPM/tempo law.
constexpr double minListeningSpeed = 0.25, maxListeningSpeed = 4;
constexpr uint32_t maxPcmPageFrames = 48000;
struct PcmPage {
    const float* samples = nullptr;
    uint64_t firstFrame = 0;
    uint32_t frames = 0;
};
struct PcmWindow {
    std::array<PcmPage, 4> pages{};
    uint32_t count = 0;
};

enum class WindowResult { Refused, Applied };

// Internal qualification only: one aligned stereo window on ordinary deck 0,
// on the same 48 kHz rate-one source clock. The caller has already authorized
// the member and verified its decoded origin (0), stereo geometry and extent.
struct PreparedStemKey {
    uint64_t identity = 0, generation = 0, sourceFrames = 0;
    uint32_t sourceRate = 0;
};
enum class StemResult : uint64_t { None, Bound, GainApplied, Retired, Refused };
struct StemReceipt {
    uint64_t sequence = 0, binding = 0, missingFrames = 0;
    StemResult result = StemResult::None;
    // Refill has a separate receipt: maintenance must not overwrite the last
    // explicit bind/gain/retire result. Only a post-block ACK releases storage.
    uint64_t windowSequence = 0, windowApplied = 0, windowFirst = 0, windowEnd = 0;
    bool revoked = false;
    int refillError = 0; // Host worker qualification, not callback state
};

enum class PerformanceResult : uint64_t { None, Applied, Refused };
struct PerformanceReceipt {
    // Latest callback DJ command outcome for this assignment. After the
    // post-block structural receipt, match deck generation/identity and sequence.
    uint64_t sequence = 0;
    PerformanceResult result = PerformanceResult::None;
    // Current marks, independent of latest outcome; cleared by Seek etc.
    // Source frames; -1 means unset. Both set means the half-open loop is active.
    double loopIn = -1, loopOut = -1;
};

// The two signed output slots. A vacant slot's key is {0, last generation};
// before its first assignment the generation is also zero.
enum class MixerDeck : uint32_t { A = 0, B = 1 };
namespace mixer { enum class EqBand : std::uint32_t; }
struct MixerAssignment { uint64_t identity = 0, generation = 0; };
struct MixerPair { MixerAssignment a, b; };
enum class MixerResult : uint64_t { None, Applied, Refused };
struct MixerReceipt {
    uint64_t sequence = 0, outputStreamEpoch = 0;
    MixerResult result = MixerResult::None;
};

// Independent linear controls in canonical stems5-hybrid-v1 order; not the
// FLX4 EZRemix group law. The full drums member is a reference, never a bus.
enum class SignedStemChannel : uint32_t { Vocals, Melody, Bass, Kick, Percussion };
struct SignedStemPage {
    // One bounded, coextensive window of unshifted 48 kHz stereo float32.
    uint64_t sourceFrames = 0, firstFrame = 0;
    uint32_t frames = 0;
    std::array<const float*, 5> samples{};
    uint64_t traversal = 0;
};

struct DeckSnapshot {
    uint64_t generation = 0;
    uint64_t identity = 0;
    // Most recent successful Play applied to this assignment and traversal.
    uint64_t appliedPlaySequence = 0;
    double sourceFrame = 0;
    double rate = 0;
    bool playing = false;
    bool scratching = false;
    uint64_t gesture = 0;
    uint64_t eofCount = 0;
    uint64_t missingPcmFrames = 0;
    uint32_t residentPages = 0;
    double nominalSourceFrame = 0;
    uint64_t lastMoveEventNanos = 0, lastMoveAppliedNanos = 0, lastMoveSequence = 0;
    bool heldZero = false;
    uint64_t syncReference = 0, syncBoundaryFrame = 0;
    uint32_t syncBeats = 0, syncState = 0;
    double syncPhaseErrorFrames = 0, demandSourceFrame = -1;
    uint64_t processingEpoch = 0;
    double effectiveBpm = 0;
    uint64_t tempoGeneration = 0;
    double boundaryGain = 1;
    // Ordinary (not schedule/scratch) decoded-EOF consumption only. The deck
    // index plus generation/identity bind the receipt to the caller's occurrence.
    // Assign/Seek/SetRate, scratch Begin, LoopOut/LoopRange and HotCueJump can change revision.
    // Compare captured revision to CURRENT traversal before acting on a receipt;
    // count is cumulative within an assignment, not authority for a later seek.
    uint64_t traversalRevision = 0;
    uint64_t naturalEndCount = 0, naturalEndGeneration = 0, naturalEndIdentity = 0;
    uint64_t naturalEndTraversalRevision = 0;
    // Output stream of the crossing, not of the latest block or observer.
    uint64_t naturalEndOutputStreamEpoch = 0;
    // Latest exact Seek on this assignment, independent of rate/other traversal changes.
    uint64_t appliedSeekSequence = 0;
    // Exact Seek that produced the last generic EOF by landing at the extent,
    // not by consuming PCM. Retained with eofCount; never relabeled by Seek.
    uint64_t endpointEofSeekSequence = 0;
    // Start of the first output block with a non-silent ordinary deck
    // contribution after assignment. Zero until observed; not hardware presentation.
    uint64_t firstNonSilentRenderNanos = 0;
    PerformanceReceipt performance{};
    double cueReturnFrame = -1; // pending momentary audition; valid even after its EOF
    uint64_t signedStemBinding = 0, signedStemTraversal = 0, signedStemFirst = 0, signedStemEnd = 0;
};
struct LiveSync {
    uint64_t incoming = 0, reference = 0;
    uint32_t beats = 0;
    double referenceBpm = 0, referenceAnchorMs = 0, referenceOriginMs = -1;
    double incomingBpm = 0, incomingAnchorMs = 0, incomingOriginMs = -1;
};
// Immutable metadata, compiled off callback. Frame endpoints use floor(ms*rate/1000).
// Source trims are fractional source frames so millisecond intent is not truncated.
// Absolute output-frame shared law. Original beat anchor stays in source frames.
enum class TempoOverlapPolicy : uint32_t {
    StrictSharedPhase = 1, // legacy: identical absolute law and integer beat phase
    IndependentConstant = 2, // endpoints must agree; no shared pulse or phase claim
    SharedSourceBounds = 3, // identical absolute law; no beat-phase claim
};
struct TempoLaw {
    bool preserve = false;
    uint32_t curve = 0; // 0 linear BPM, 1 smoothstep BPM
    double sourceBpm = 0, startBpm = 0, endBpm = 0;
    double first = 0, end = 0; // exact fractional output-frame boundaries
    double sourceAnchor = 0;
    TempoOverlapPolicy overlapPolicy = TempoOverlapPolicy::StrictSharedPhase;
};
struct TempoSegment {
    TempoLaw tempo{};
    double frame = 0, source = 0;
};
constexpr size_t maxTempoSegments = 64;
struct ScheduleClip {
    uint64_t instance = 0;
    uint32_t slot = 0;
    uint64_t start = 0, end = 0;
    double trimIn = 0, trimOut = 0;
    uint32_t sourceRate = 0;
    uint64_t sourceFrames = 0;
    uint64_t fadeIn = 0, fadeOut = 0;
    double gain = 1;
    TempoLaw tempo{};
    // Runtime continuation anchor. Authored start/trims/fades remain unchanged.
    double mapFrame = -1, mapSource = 0;
    // Immutable bounded prefix for ordinary backward seek. Latest law is above.
    // A new edit after seeking replaces only segments at/after its boundary.
    std::vector<TempoSegment> tempoHistory{};
};
class Schedule {
public:
    struct Span { uint64_t start = 0, end = 0; std::array<int32_t,4> clips{{-1,-1,-1,-1}}; };
    static std::unique_ptr<Schedule> compile(uint64_t revision, uint32_t outputRate,
                                           const std::vector<ScheduleClip>& clips);
    uint64_t revision = 0, duration = 0;
    uint32_t outputRate = 0;
    bool hasPreservedTempo = false;
    std::vector<ScheduleClip> clips;
    std::vector<Span> spans;
    std::vector<uint32_t> banks;
};
struct LatencySample { uint64_t eventNanos = 0, appliedNanos = 0, sequence = 0; };
enum class MasterRoute : uint64_t { Unavailable, AOnly, BOnly };
struct MasterSlotKey {
    uint64_t identity = 0, generation = 0, traversalRevision = 0;
    bool operator==(const MasterSlotKey& other) const noexcept {
        return identity == other.identity && generation == other.generation &&
            traversalRevision == other.traversalRevision;
    }
};
// Same-consumer Played facts for one pull, independent of either Continue
// certificate. A nonzero offset names the first real master summand per slot.
struct PlayedChunk {
    uint64_t outputStreamEpoch = 0, structuralSequence = 0, firstFrame = 0, endFrame = 0;
    struct Slot {
        MasterSlotKey key{};
        uint64_t assignmentSequence = 0;
        uint32_t offsetPlusOne = 0;
    } slots[2]{};
};
// One device-owner grant, with both exact deck incarnations frozen. Zero
// binding means that slot contributes raw PCM only.
struct SignedWetScope {
    uint64_t token = 0, epoch = 0;
    struct Slot { MasterSlotKey key{}; uint64_t assignment = 0, binding = 0; } slots[2]{};
};
// Discrete-only evidence. Quiet pulls may extend a returned crossing, but
// never create one. The slot and frontier keys fence every copied extent.
enum class NaturalAPhase { Unavailable, Prefix, Crossing, Silence };
struct NaturalASpan {
    uint64_t outputStreamEpoch = 0, structuralSequence = 0, firstFrame = 0, endFrame = 0;
    std::array<MasterSlotKey, 2> slots{};
    bool follows(const NaturalASpan& prefix) const noexcept {
        return outputStreamEpoch && outputStreamEpoch == prefix.outputStreamEpoch &&
            structuralSequence == prefix.structuralSequence && firstFrame == prefix.endFrame &&
            firstFrame < endFrame && slots == prefix.slots;
    }
};
// One callback's post-strip, post-fader summands, before joint protection.
// Keep both branches until the device chooses the actual stereo return.
struct SignedMeterPull {
    struct Peak { double left = 0, right = 0; } raw[2]{}, alternate[2]{};
    NaturalASpan span{};
};
struct SignedWetPull {
    const SignedWetScope* scope = nullptr;
    float* tentativeMaster = nullptr;
    NaturalASpan span{}; // only populated for complete, post-block-ACKed pulls
    std::array<uint64_t, 2> creditedGeneration{};
    float* tentativeCue = nullptr; // selected together with master, never independently
    uint64_t alternateEnd = 0; // last covered frame (exclusive); zero for an entirely raw gap
};
struct NaturalAEnd {
    NaturalASpan span{};
    uint64_t crossingFrame = 0, eofCount = 0; // crossing is exclusive on the output clock
};
// Independent of paired selection, tagged EOF and Played. Only a copied,
// unbroken single-pull device return may promote this proposal.
struct VacantAMasterChunk {
    uint64_t outputStreamEpoch = 0, structuralSequence = 0, firstFrame = 0, endFrame = 0;
    MasterSlotKey a{};
    uint64_t bGeneration = 0;
    double gain = 0;
};
// Evidence about one rendered chunk, not about copying or returning output.
// Passed directly to the serialized output consumer, never via the snapshot.
struct MasterChunk {
    uint64_t outputStreamEpoch = 0, structuralSequence = 0, endFrame = 0;
    MasterRoute route = MasterRoute::Unavailable;
    std::array<MasterSlotKey, 2> slots{};

    NaturalAPhase naturalPhase = NaturalAPhase::Unavailable;
    NaturalAEnd natural{};
    VacantAMasterChunk vacantA{};

    bool continues(const MasterChunk& prefix, uint32_t frames) const noexcept {
        return route != MasterRoute::Unavailable && route == prefix.route &&
            outputStreamEpoch == prefix.outputStreamEpoch && structuralSequence == prefix.structuralSequence &&
            endFrame > prefix.endFrame && endFrame - prefix.endFrame == frames && slots == prefix.slots;
    }
};
// The gate outlives the Engine's queued arm and renderer. The one-shot token
// orders a synchronous revocation against commitment of the first incoming frame.
class NaturalHandoffGate {
public:
    uint64_t reserve() noexcept;
    bool live(uint64_t token) const noexcept;
    bool revoke(uint64_t token) noexcept; // true: this exact token already committed
    bool commit(uint64_t token) noexcept;
    void retireLive() noexcept;
private:
    static_assert(std::atomic<uint64_t>::is_always_lock_free);
    std::atomic<uint64_t> word_{0};
};
struct NaturalHandoffReceipt {
    uint64_t token = 0, outgoingGeneration = 0, incomingGeneration = 0, naturalEndCount = 0, firstOutputFrame = 0;
};

struct Snapshot {
    uint64_t scheduleRevision = 0, globalFrame = 0, durationFrames = 0;
    bool schedulePlaying = false, scheduleEnded = false, scheduleBuffering = false;
    uint64_t tempoApplied = 0, tempoTerminal = 0;
    uint64_t renderedFrames = 0;
    uint64_t appliedSequence = 0;
    uint64_t lastGestureEventNanos = 0;
    uint64_t lastGestureAppliedFrame = 0;
    uint64_t refusedCommands = 0;
    std::array<DeckSnapshot, 4> decks{};
    std::array<LatencySample, 64> latency{};
    uint64_t latencyCount = 0, movesCoalesced = 0, syncReschedules = 0;
    StemReceipt stem{};
    MixerReceipt mixer{}; // Latest callback outcome; pair has one receipt.
    NaturalHandoffReceipt naturalHandoff{};
    uint64_t naturalHandoffPending = 0; // EOF at last frame; next output frame has not been committed
};

enum class Operation : uint32_t {
    Assign, Play, Pause, Seek, SetRate, SetGain,
    BeginScratch, EndScratch, CancelScratch,
    // Resident pitch-coupled host variants. Begin starts from exact zero when
    // paused or ramps to zero when playing; stale moves decay to zero. Pause
    // retires the matching gesture (zero if none) and settles pace from value.
    // Standalone resident return smooths to value without replacing any PCM.
    BeginScratchHeld, PauseRestorePace, ReturnResidentPace,
    // Signed performance only. In and Out capture the consumed cursor; Out
    // jumps to In if the complete loop and its ordinary interpolation taps
    // are resident. Exit continues from the current cursor. HotCueJump uses
    // value (fractional source frames), requires both destination taps, clears
    // the loop, and preserves play/pause intent. These do not stage or pin PCM.
    // LoopRange uses explicit resident source bounds and preserves play intent.
    // Seek/scratch Begin/nonpositive SetRate clear both loop marks.
    LoopIn, LoopOut, LoopExit, HotCueJump, LoopRange, CuePress, CueRelease
};
struct Command {
    Operation operation = Operation::Pause;
    uint32_t deck = 0;
    uint64_t sequence = 0;
    uint64_t generation = 0;
    // CuePress/Release and file-host resident HotCueJump carry the captured
    // traversal here. Unkeyed HotCueJump (zero) keeps callback-time intent.
    uint64_t gesture = 0;
    Source source{};
    double value = 0;
    // File-lease End/Cancel opt-in: settle saved pace if held release parks at EOF.
    bool settleHeldPaceAtEnd = false;
    uint64_t expectedIdentity = 0; // required for signed performance commands
    double rangeEnd = 0; // Exclusive source frame for LoopRange.
    bool expectedCuePlaying = false; // CuePress and keyed jumps must not absorb a racing EOF
};
struct ScratchMove {
    uint32_t deck = 0;
    uint64_t generation = 0;
    uint64_t gesture = 0;
    uint64_t sequence = 0;
    uint64_t eventNanos = 0;
    double rate = 0;
};

class Engine {
public:
    explicit Engine(uint32_t outputRate);
    ~Engine();
    Engine(const Engine&) = delete;
    Engine& operator=(const Engine&) = delete;
    // Schedule and all windows remain borrowed until replacing/retiring post-block receipt.
    bool installSchedule(uint64_t sequence, const Schedule* schedule, uint64_t globalFrame) noexcept;
    bool bindSchedule(uint64_t sequence, uint64_t revision, uint64_t instance, const PcmWindow& window) noexcept;
    // Latest intent invalidates an older pending handoff without changing audio.
    bool tempoIntent(uint64_t revision, uint64_t tag) noexcept;
    // Callback-consumed receipt for a mathematically unchanged constant law.
    bool acknowledgeTempo(uint64_t sequence, uint64_t revision, uint64_t instance,
                          uint64_t tag, double sourceBpm, double targetBpm) noexcept;
    // Refresh producer metadata from the post-block receipt after a handoff.
    bool settleTempo(uint64_t tag) noexcept;
    // Rejected/stale descriptor: reclaim only after tempoTerminal >= tag AND
    // structural completion. Applied graph stays borrowed until a later applied
    // handoff or install/retire post-block receipt; pages until binding replacement.
    // changedMask addresses stable slots; unchanged bindings/decks are retained.
    bool handoffTempo(uint64_t sequence, const Schedule* graph, uint64_t tag,
                      uint64_t boundary, uint32_t changedMask,
                      const std::array<PcmWindow,4>& windows) noexcept;
    // 1 Play, 2 Pause, 3 atomic paused Seek; 7 master gain in millionths.
    bool scheduleTransport(uint64_t sequence, uint64_t revision, uint32_t operation, uint64_t globalFrame) noexcept;
    bool scratch(uint64_t sequence, uint64_t revision, uint32_t operation, uint64_t instance,
                 uint64_t gesture, uint64_t eventNanos, double rate) noexcept;
    bool sync(uint64_t sequence, uint64_t revision, const LiveSync& request) noexcept;
    // Zero frames cancels the ordinary pair, keeping outgoing at its current cursor.
    bool crossfade(uint64_t sequence, uint32_t outgoing, uint64_t outgoingGeneration,
                   uint32_t incoming, uint64_t incomingGeneration, uint64_t frames) noexcept;
    // Pre-EOF only: consume Play against the exact paused/playing signed pair.
    bool startEntrance(uint64_t sequence, uint64_t epoch, uint32_t incoming,
                       const std::array<MasterSlotKey, 2>& slots) noexcept;
    // Admission is FIFO only. The renderer certifies both assignments, exact
    // traversal and zero-frame taps before consuming the one-shot live token.
    bool armNaturalHandoff(uint64_t sequence, uint32_t outgoing, uint64_t outgoingGeneration, uint64_t outgoingTraversal,
                           uint32_t incoming, uint64_t incomingGeneration, uint64_t incomingTraversal,
                           uint64_t token, NaturalHandoffGate& gate) noexcept;
    // Callback timestamp is CLOCK_MONOTONIC / Android uptime. Zero uses steady_clock.
    void renderAt(float* stereoOutput, uint32_t frames, uint64_t callbackNanos) noexcept;
    // Return false on malformed command or full fixed-capacity structural queue.
    // Sequence and assignment generations are caller-provided nonzero values.
    bool submit(const Command& command) noexcept;
    // File-host Hot Cue only: commit both borrowed pages and the jump, or neither.
    bool submitHotCueWithWindow(const Command&, const PcmWindow&, WindowResult&,
                                uint64_t traversal, bool playing) noexcept;
    // A signed CuePress may borrow a worker window instead of incumbent taps.
    // Adoption and jump are one callback decision. Retain both windows and
    // result storage through this sequence's post-block structural receipt.
    bool submitCueWithWindow(const Command& command, const PcmWindow& window, WindowResult& result) noexcept;
    // Atomically adopt a staged signed range and its guard, or neither.
    bool submitLoopWithWindow(const Command&, const PcmWindow&, WindowResult&) noexcept;
    // Same producer/FIFO/sequence namespace as submit. Failure borrows nothing.
    // Pages are sorted, nonoverlapping and inside the exact logical source.
    bool assignPaged(uint32_t deck, uint64_t sequence, uint64_t generation,
                     const PagedSource& source, const PcmWindow& window) noexcept;
    // Replace residency only, preserving cursor/rate/gain/gesture and logical EOF.
    // A signed-loop producer must retain its full interval and interpolation
    // coverage until exit; missing taps stall at the first unreadable position.
    bool publishWindow(uint32_t deck, uint64_t sequence, uint64_t generation,
                       const PcmWindow& window) noexcept;
    // Exact-extent replacement conditional on the current tap pair and on
    // preserving its FIFO predecessor's rendered coverage after this block's moves.
    // A later unconditional window or source change keeps its FIFO position;
    // earlier attempts it replaces before rendering settle on their dequeue pair.
    // A true return only queues the attempt. Retain both windows through this
    // sequence's post-block structural receipt. Keep each result writable until
    // the post-block structural receipt of its last queued writer, and do not
    // read it before that fence. The callback writes once per attempt in FIFO
    // order. Use distinct result objects to read per-attempt decisions; shared
    // storage exposes only the last queued writer's decision. Applied describes
    // an attempt, not necessarily final residency.
    bool publishCoveringWindow(uint32_t deck, uint64_t sequence, uint64_t generation,
                               const PcmWindow& window, WindowResult& result) noexcept;
    // Ordinary listening speed handoff: replace residency AND set the deck rate
    // in the same consumed block, without a smoothing ramp. Source cursor,
    // traversal revision, logical extent and EOF/natural-end evidence are
    // unchanged; only consumption pace changes. Refused while scratching.
    bool publishWindowRate(uint32_t deck, uint64_t sequence, uint64_t generation,
                           const PcmWindow& window, double rate) noexcept;
    // Same-generation decoded-EOS seal plus final window/rate. Positive exact end
    // is immutable once sealed. Does not move cursor or mint a traversal/receipt.
    bool publishWindowEnd(uint32_t deck, uint64_t sequence, uint64_t generation,
                          const PcmWindow& window, uint64_t exactEnd, double speed) noexcept;
    // Keeps generation tombstone, clears source/play/gesture. A newer assignment
    // must use a larger generation. Pending old decoder replies stay inadmissible.
    bool unassign(uint32_t deck, uint64_t sequence, uint64_t generation) noexcept;
    // Producer-side preparation on this Engine's output sample rate. Commands
    // need a nonzero captured stream epoch, exact assignment keys and a fresh
    // sequence in the shared FIFO. Admission is not application: match mixer
    // receipt sequence/epoch/result after completedStructuralSequence().
    // Filter is [-1,1] (LP/dry/HP), fader and crossfader are [0,1]. Only
    // assigned members receive a pair update; at least one must be assigned.
    // A replacement starts dry/unity; the retained peer is unchanged. Reissue
    // the current physical crossfader position for a new pair if desired.
    // Independent of signedPerformance (loops/cues), not for authored schedules.
    bool setMixerFilter(uint64_t sequence, uint64_t outputStreamEpoch, MixerDeck deck,
                        MixerAssignment assignment, double position) noexcept;
    bool setMixerEq(uint64_t sequence, uint64_t outputStreamEpoch, MixerDeck deck,
                    MixerAssignment assignment, mixer::EqBand band, double db) noexcept;
    // Assignment-scoped master trim, independent of SetGain and the PFL tap.
    bool setMixerGain(uint64_t sequence, uint64_t outputStreamEpoch, MixerDeck deck,
                      MixerAssignment assignment, double gain) noexcept;
    bool setMixerFader(uint64_t sequence, uint64_t outputStreamEpoch, MixerDeck deck,
                       MixerAssignment assignment, double gain) noexcept;
    bool setMixerCrossfader(uint64_t sequence, uint64_t outputStreamEpoch, MixerPair pair,
                            double position, bool entrance = false) noexcept;
    bool bypassMixerCrossfader(uint64_t sequence, uint64_t outputStreamEpoch, MixerPair pair) noexcept;
    // Headphone PFL, not a transport CUE/jump. Same FIFO and mixer receipt;
    // assignment replacement, unassign, schedule install or epoch change clears it.
    bool setMixerCue(uint64_t sequence, uint64_t outputStreamEpoch, MixerDeck deck,
                     MixerAssignment assignment, bool enabled) noexcept;
    bool setMixerCueBlend(uint64_t sequence, uint64_t outputStreamEpoch,
                          MixerAssignment primary, double masterShare) noexcept;
    // Internal signed renderer seam, not content authorization. The producer
    // must own the exact qualified five-stem publication, tied to the actual
    // raw assignment's source bytes and decoded origin, before borrowing PCM.
    // A successful bind starts at unity; its token is its sequence. Use zero
    // expectedBinding only before the first bind in the exact assignment and
    // epoch. Retire keeps a tombstone: the next bind still compares that token.
    // A supplied result receives this command's outcome instead of updating
    // snapshot.mixer. Keep it alive and read it only after acquiring the
    // post-block frontier. Without a result, serialize with mixer commands
    // when observing the shared mixer receipt.
    // A gain ACK means the target was installed, not that its ramp settled.
    // A bind returning false takes no new borrow. Keep all five admitted PCM
    // ranges immutable and alive while queued or bound. For a mixer command,
    // acquire completedStructuralSequence() >= its sequence, then match the
    // sequence, epoch and result in snapshot.mixer to the submitted command
    // (and thus its exact deck, assignment and binding).
    // - A Refused bind ends only its candidate borrow, not the current one.
    // - An Applied replacing bind or retire ends the borrow it targets, not
    //   any new binding. A Refused replacement/retire does not end that borrow.
    // A structural operation retiring the exact assignment also ends its
    // binding after that operation's acquired post-block completion. Verify
    // the assignment retired; the completion frontier alone does not show it.
    // Reclaim only when no other queued or current borrow uses those bytes.
    // Without that evidence, teardown must permanently shut down Engine
    // consumption (including future renders or control drains) and wait for
    // in-flight users to finish. A temporary pause, drain or stop is not
    // teardown and does not release a binding.
    // This queued retire only affects a block that captures it. The fallback
    // is raw input to the existing strip, not a second dry filter history.
    bool bindSignedStemPage(uint64_t sequence, uint64_t outputStreamEpoch, MixerDeck deck,
                           MixerAssignment assignment, uint64_t expectedBinding,
                           const SignedStemPage& page, WindowResult* result = nullptr) noexcept;
    // Replace residency of an existing binding, retaining its token and gain
    // ramps. The callback checks the exact traversal and live interpolation
    // pair; old traversal PCM is never used, even after a same-position seek.
    // Keep a distinct result and both page backings alive until this sequence's
    // post-block frontier. Refused releases only the candidate; Applied
    // replaces the previous page (unless later/current references borrow it).
    bool refillSignedStemPage(uint64_t sequence, uint64_t outputStreamEpoch, MixerDeck deck,
                             MixerAssignment assignment, uint64_t binding,
                             const SignedStemPage& page, WindowResult& result) noexcept;
    bool setSignedStemGain(uint64_t sequence, uint64_t outputStreamEpoch, MixerDeck deck,
                          MixerAssignment assignment, uint64_t binding,
                          SignedStemChannel channel, double gain, WindowResult* result = nullptr) noexcept;
    bool retireSignedStemPage(uint64_t sequence, uint64_t outputStreamEpoch, MixerDeck deck,
                             MixerAssignment assignment, uint64_t binding,
                             WindowResult* result = nullptr) noexcept;
    // Binding token is the bind sequence. Serialize bind/control and observe
    // snapshot.stem.sequence AND completedStructuralSequence() before reusing
    // storage. Keep the immutable window alive through Refused bind, Retired,
    // or output quiescence. A later ordinary motion can revoke it without
    // changing ordinary playback; explicit retire remains the release receipt.
    bool bindPreparedStem(uint64_t sequence, const PreparedStemKey& key, const PcmWindow& window) noexcept;
    // Empty rolling attachment; no gain other than unity until a qualified
    // window covers the current cursor. Publish at most two contiguous pages.
    bool bindRollingPreparedStem(uint64_t sequence, const PreparedStemKey& key, uint64_t traversal) noexcept;
    bool publishPreparedStemWindow(uint64_t sequence, uint64_t binding, uint64_t traversal,
                                   const PcmWindow& window) noexcept;
    bool controlPreparedStem(uint64_t sequence, uint64_t binding, double gain, bool retire) noexcept;
    // Release/acquire post-block FIFO receipt, independent of coalesced moves.
    // A replaced window may be reclaimed after its replacing structural receipt
    // ONLY if no later queued/current publication references those same bytes.
    // Once callbacks stop, quiesce output before releasing any remaining pages.
    // For signed stem pages, temporary quiescence is not teardown; use the
    // signed borrow rules above.
    uint64_t completedStructuralSequence() const noexcept;
    // Bounded coalescing lane, never stores structural events. Move can arrive
    // before Begin is rendered; do not consume it until its matching lease applies.
    bool move(const ScratchMove& movement) noexcept;
    // No heap operations, mutex, IO, decoder, JNI or caller callbacks here.
    void render(float* stereoOutput, uint32_t frames) noexcept;
    // Host output callback with its admitted stream epoch. Offline renders and
    // control drains leave the stream coordinate unspecified (zero). A change
    // of epoch retires mixer state; epoch zero is dry and refuses mixer updates.
    void renderOutput(float* stereoOutput, uint32_t frames, uint64_t outputStreamEpoch) noexcept;
    // Optional same-consumer evidence, sealed after this chunk's ordinary ACK.
    void renderOutput(float* stereoOutput, uint32_t frames, uint64_t outputStreamEpoch,
                      MasterChunk* chunk) noexcept;
    // Two non-overlapping interleaved stereo destinations, each 2 * frames.
    // Cue gets the unity sum of selected resident post-EQ/filter taps, without
    // another render clock or transport/DJ attenuation. Null discards the bus.
    void renderOutputWithCue(float* stereoMaster, float* stereoCue, uint32_t frames,
                             uint64_t outputStreamEpoch, MasterChunk* chunk = nullptr) noexcept;
    void renderOutputWithCue(float* stereoMaster, float* stereoCue, uint32_t frames,
                             uint64_t outputStreamEpoch, MasterChunk* chunk, PlayedChunk* played) noexcept;
    // Master and cue are raw. The same advance may additionally produce a
    // bounded alternate master for subsequent whole-device selection.
    void renderSignedDevice(float* master, float* cue, uint32_t frames, uint64_t epoch,
                            MasterChunk& chunk, PlayedChunk* played, SignedWetPull& wet) noexcept;
    void renderSignedMetered(float* master, float* cue, uint32_t frames, uint64_t epoch,
                             MasterChunk& chunk, PlayedChunk* played, SignedWetPull& wet,
                             SignedMeterPull& meters) noexcept;
    // Coherent published snapshot. Nonblocking: false if reader falls behind.
    bool snapshot(Snapshot& destination) const noexcept;
private:
    bool submitCommand(const Command& command, const PcmWindow* window, WindowResult* result) noexcept;
    bool enqueueSignedStemPage(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                               MixerAssignment assignment, uint64_t binding,
                               const SignedStemPage& page, bool refill, WindowResult* result) noexcept;
    bool enqueueWindow(uint32_t deck, uint64_t sequence, uint64_t generation,
                       const PcmWindow& window, WindowResult* result) noexcept;
    void renderBlock(float* stereoOutput, float* stereoCue, uint32_t frames, uint64_t callbackNanos,
                     uint64_t outputStreamEpoch, MasterChunk* chunk, PlayedChunk* played = nullptr,
                     SignedWetPull* wet = nullptr, SignedMeterPull* meters = nullptr) noexcept;
    bool attachPreparedStem(uint64_t sequence, const PreparedStemKey& key, const PcmWindow& window,
                            uint64_t traversal) noexcept;
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace soundq::transport
