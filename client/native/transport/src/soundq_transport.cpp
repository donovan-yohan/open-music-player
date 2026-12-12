#include "soundq_transport.hpp"
#include "soundq_deck_mixer.hpp"
#include "soundq_tempo_map.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstring>
#include <limits>
#include <stdexcept>
#include <set>
#include <chrono>
#include <optional>
#include <type_traits>
#include <variant>

namespace soundq::transport {
#ifdef SOUNDQ_TRANSPORT_TEST_BARRIERS
namespace test {
std::atomic<unsigned> holdStage{0};
std::atomic<unsigned> reachedStage{0};
void barrier(unsigned stage) noexcept {
    if (holdStage.load(std::memory_order_acquire) != stage) return;
    reachedStage.store(stage, std::memory_order_release);
    while (holdStage.load(std::memory_order_acquire) == stage) {}
}
}
#endif
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
namespace test { void beforeSignedCommandPublish() noexcept; }
#endif
namespace {
constexpr uint64_t queueCapacity = 64;
constexpr std::size_t deckWords = 44;
constexpr std::size_t stemAt = 5 + 4 * deckWords + 10 + 64 * 3;
constexpr std::size_t mixerAt = stemAt + 9;
constexpr std::size_t naturalAt = mixerAt + 3;
constexpr std::size_t snapshotWords = naturalAt + 6;
constexpr uint32_t stemRate = 48000, stemRampFrames = 480;
constexpr uint32_t motionRampFrames = 128;
static_assert(std::atomic<uint64_t>::is_always_lock_free,
              "Transport requires lock-free 64-bit atomics");
uint64_t bits(double value) noexcept {
    uint64_t result;
    std::memcpy(&result, &value, sizeof(result));
    return result;
}
double number(uint64_t value) noexcept {
    double result;
    std::memcpy(&result, &value, sizeof(result));
    return result;
}
// All payload words are atomic. Sequential consistency orders the version and
// payload across overlapping reads; no non-atomic seqlock data races are possible.
template<std::size_t N> struct AtomicPublication {
    std::atomic<uint64_t> version{0};
    std::array<std::atomic<uint64_t>, N> words{};
    void store(const std::array<uint64_t, N>& input) noexcept {
        version.fetch_add(1);
        for (std::size_t i = 0; i < N; ++i) words[i].store(input[i]);
        version.fetch_add(1);
    }
    bool load(std::array<uint64_t, N>& output) const noexcept {
        for (unsigned attempt = 0; attempt < 8; ++attempt) {
            const auto before = version.load();
            if ((before & 1U) != 0) continue;
            for (std::size_t i = 0; i < N; ++i) output[i] = words[i].load();
            if (before == version.load()) return true;
        }
        return false;
    }
};
struct Ramp {
    double value = 1;
    double target = 1;
    double step = 0;
    uint32_t remaining = 0;
    void set(double next, uint32_t frames = motionRampFrames) noexcept {
        target = next; remaining = frames; step = (target - value) / frames;
    }
    void jump(double next) noexcept { value = target = next; remaining = 0; }
    void advance() noexcept {
        if (remaining != 0 && --remaining == 0) value = target;
        else if (remaining != 0) value += step;
    }
};
enum class EnvelopeKind { Command, AssignPaged, Window, WindowRate, Unassign, ScheduleInstall, ScheduleBind, ScheduleTransport, Scratch, Sync, TempoHandoff, TempoUnchanged, Crossfade, StemBind, StemGain, StemRetire, StemWindow, Mixer, EntrancePlay, NaturalHandoff };
struct NaturalCut {
    NaturalHandoffGate* gate = nullptr;
    uint64_t token = 0, outGeneration = 0, inGeneration = 0, outTraversal = 0, inTraversal = 0;
    uint64_t crossing = 0, outputEpoch = 0;
    uint32_t out = 0, in = 0;
};
struct CueTarget { bool enabled; };
struct CueBlendTarget { double masterShare; };
struct GainTarget { double value; };
struct SignedStemBind { uint64_t expected; SignedStemPage page; bool refill; };
struct SignedStemGain { uint64_t binding; uint32_t channel; double gain; };
struct SignedStemRetire { uint64_t binding; };
using MixerTarget = std::variant<std::monostate, mixer::FilterTarget, mixer::EqTarget, mixer::FaderTarget,
                                 mixer::CrossfaderTarget, CueTarget, CueBlendTarget, GainTarget,
                                 SignedStemBind, SignedStemGain, SignedStemRetire>;
static_assert(std::is_trivially_copyable_v<MixerTarget>);
struct MixerChange {
    uint64_t epoch = 0;
    std::array<MixerAssignment, 2> assignments{}; // slot-indexed; pair consumes both
    MixerTarget target{};
    bool entrance = false;
    WindowResult* signedStemResult = nullptr;
};
struct Envelope {
    EnvelopeKind kind = EnvelopeKind::Command;
    Command command{};
    PcmWindow window{};
    WindowResult* windowResult = nullptr;
    const Schedule* schedule = nullptr;
    uint64_t frame = 0;
    uint32_t clip = 0;
    uint64_t eventNanos = 0;
    LiveSync sync{};
    uint64_t tempoTag=0; uint32_t changedMask=0;
    std::array<PcmWindow,4> tempoWindows{};
    bool signedPerformance = false;
    bool hotCuePlaying = false;
    MixerChange mixer{};
    NaturalCut cut{};
    struct { uint64_t epoch; std::array<MasterSlotKey, 2> slots; } entrance{};
    std::array<uint64_t, 4> retiredGenerations{}; // ScheduleInstall
};
struct WindowAttempt {
    PcmWindow window;
    WindowResult* result;
    uint32_t next;
    bool coversAtDequeue;
    WindowResult decision;
};
struct WindowAttempts {
    // A captured batch has at most queueCapacity envelopes, including all
    // decks. Index zero is the list terminator; only occupied slots are read.
    std::array<WindowAttempt, queueCapacity> entries;
    std::array<uint32_t, 4> first{}, last{};
    uint32_t count = 0;

    void add(uint32_t deck, const PcmWindow& window, WindowResult* result, bool eligible,
             bool covers) noexcept {
        const auto slot = ++count;
        entries[slot - 1] = {window, result, 0, covers, WindowResult::Refused};
        if (!eligible) return;
        if (last[deck]) entries[last[deck] - 1].next = slot;
        else first[deck] = slot;
        last[deck] = slot;
    }
    void supersede(uint32_t deck) noexcept {
        // No PCM can render from the superseded windows. Settle their FIFO
        // tap-pair decisions without overwriting the newer residency command.
        for (auto slot = first[deck]; slot; slot = entries[slot - 1].next) {
            auto& attempt = entries[slot - 1];
            if (attempt.coversAtDequeue) attempt.decision = WindowResult::Applied;
        }
        first[deck] = last[deck] = 0;
    }
};
bool validExtent(uint64_t frames, uint32_t rate, uint64_t identity) noexcept {
    return frames != 0 && rate != 0 && identity != 0 && frames <= (uint64_t{1} << 52) &&
           frames <= std::numeric_limits<std::size_t>::max() / (2 * sizeof(float));
}
bool validWindow(const PcmWindow& window, uint64_t extent) noexcept {
    if (window.count > window.pages.size()) return false;
    uint64_t previousEnd = 0;
    for (uint32_t i = 0; i < window.count; ++i) {
        const auto& page = window.pages[i];
        if (!page.samples || page.frames == 0 || page.frames > maxPcmPageFrames ||
            page.firstFrame > (extent ? extent : (uint64_t{1} << 52)) ||
            page.frames > (extent ? extent : (uint64_t{1} << 52)) - page.firstFrame ||
            page.firstFrame < previousEnd) return false;
        const auto bytes = static_cast<uint64_t>(page.frames) * 2 * sizeof(float);
        if (bytes > std::numeric_limits<std::size_t>::max() ||
            bytes > static_cast<uint64_t>(std::numeric_limits<std::ptrdiff_t>::max()) ||
            reinterpret_cast<std::uintptr_t>(page.samples) >
                std::numeric_limits<std::uintptr_t>::max() - bytes ||
            reinterpret_cast<std::uintptr_t>(page.samples) % alignof(float) != 0) return false;
        previousEnd = page.firstFrame + page.frames;
        for (uint64_t sample = 0; sample < static_cast<uint64_t>(page.frames) * 2; ++sample)
            if (!std::isfinite(page.samples[sample])) return false;
    }
    return true;
}
struct SignedStemMix {
    uint64_t binding = 0; // stays fenced after retire, until assignment/epoch retirement
    SignedStemPage page{};
    std::array<Ramp, 5> gains{};

    void advance() noexcept {
        if (page.frames) for (auto& gain : gains) gain.advance();
    }
    static bool covers(const SignedStemPage& page, uint64_t first, uint64_t next) noexcept {
        return first >= page.firstFrame && next >= page.firstFrame &&
            first - page.firstFrame < page.frames && next - page.firstFrame < page.frames;
    }
    static uint64_t end(const SignedStemPage& p) noexcept { return p.firstFrame + p.frames; }
    static uint32_t weight(const SignedStemPage& p, uint64_t first, uint32_t previous) noexcept {
        // Caller proved the interpolation pair. Use the source index for the
        // edge (including fractional playback) and one processed-frame attack.
        return static_cast<uint32_t>(std::min<uint64_t>(end(p) - 1 - first,
            std::min(stemRampFrames, previous + 1)));
    }
    void sample(uint64_t traversal, uint64_t first, uint64_t next, double fraction,
                double& l, double& r, double envelope = 1.) const noexcept {
        // No partial mix. At an uncovered tap retain the exact raw stereo
        // pair and do not stall/rewind the shared signed cursor.
        if (traversal != page.traversal || !covers(page, first, next)) return;
        const auto a = (first - page.firstFrame) * 2, b = (next - page.firstFrame) * 2;
        for (size_t i = 0; i < gains.size(); ++i) {
            const auto delta = (gains[i].value - 1) * envelope;
            if (delta == 0) continue; // bit-exact raw at unity, not a resynthesized stem sum
            const auto* pcm = page.samples[i];
            l += delta * (pcm[a] * (1 - fraction) + pcm[b] * fraction);
            r += delta * (pcm[a + 1] * (1 - fraction) + pcm[b + 1] * fraction);
        }
    }
};
const float* pagedTap(const PcmWindow& window, uint64_t frame) noexcept {
    for (uint32_t i = 0; i < window.count; ++i) {
        const auto& page = window.pages[i];
        if (frame >= page.firstFrame && frame - page.firstFrame < page.frames)
            return page.samples + static_cast<std::size_t>(frame - page.firstFrame) * 2;
    }
    return nullptr;
}
uint64_t nextTap(uint64_t index, uint64_t frames) noexcept {
    return frames ? std::min(index + 1, frames - 1) : index + 1;
}
enum class RateRampPolicy { Varispeed, ListeningPace, ScratchRelease };
struct Deck {
    const ScheduleClip* scheduledClip = nullptr;
    Source source{};
    PcmWindow window{};
    bool paged = false;
    bool signedPerformance = false;
    PerformanceReceipt dj{};
    std::optional<mixer::DeckMixer> strip;
    Ramp mixerTrim{};
    bool cueSelected = false;
    Ramp cueBlend{0, 0}; // Owned by the primary assignment, not either PFL switch.
    SignedStemMix signedStems{};
    void clearLoop() noexcept { dj.loopIn = dj.loopOut = -1; }
    bool residentThrough(uint64_t first, uint64_t last) const noexcept {
        for (uint32_t i = 0; i < window.count; ++i) {
            const auto& page = window.pages[i];
            if (page.firstFrame > first) return false;
            const auto end = page.firstFrame + page.frames;
            if (end > last) return true;
            if (end > first) first = end;
        }
        return false;
    }
    bool residentAt(double frame) const noexcept {
        if (frame < 0 || frame >= source.frames) return false;
        const auto first = static_cast<uint64_t>(frame);
        return residentThrough(first, std::min(first + 1, source.frames - 1));
    }
    uint64_t missingPcmFrames = 0;
    const float* tap(uint64_t frame) const noexcept {
        return paged ? pagedTap(window, frame) : source.samples + static_cast<std::size_t>(frame) * 2;
    }
    uint64_t generation = 0;
    double cursor = 0;
    Ramp rate{};
    Ramp gain{};
    // Accepted ordinary listening speed (pitch-compensated pages). It sets pace
    // only; rate attenuation is measured relative to it, never as a level cut.
    double listening = 1;
    bool playing = false;
    bool scratching = false;
    bool heldScratch = false;
    RateRampPolicy rateRampPolicy = RateRampPolicy::Varispeed;
    bool savedPlaying = false;
    double savedRate = 1;
    uint64_t gesture = 0;
    uint64_t moveSequence = 0;
    uint64_t eofCount = 0;
    uint64_t traversalRevision = 0, assignmentSequence = 0;
    uint64_t appliedPlaySequence = 0, appliedPlayTraversal = 0;
    uint64_t naturalEndCount = 0, naturalEndGeneration = 0, naturalEndIdentity = 0;
    uint64_t naturalEndTraversalRevision = 0;
    uint64_t naturalEndOutputStreamEpoch = 0;
    uint64_t appliedSeekSequence = 0;
    uint64_t endpointEofSeekSequence = 0;
    uint64_t firstNonSilentRenderNanos = 0;
    bool atEnd = false;
    double cueReturnFrame = -1;
    void returnFromCue(uint64_t sequence) noexcept {
        cursor = cueReturnFrame;
        cueReturnFrame = -1;
        playing = atEnd = false;
        traversalRevision = sequence;
    }
    bool performance = false;
    double nominal = 0;
    double sampleCursor = 0;
    bool residentNow = false;
    uint64_t moveEvent = 0, moveApplied = 0, moveFrame = 0, moveAge = 0;
    uint64_t heldMoveEvent = 0, heldMoveRunFrames = 0;
    LiveSync link{};
    uint32_t syncState = 0;
    uint64_t boundary = 0;
    double targetCursor = -1, lockRate = 1, lockCursor = 0;
    uint64_t lockFrame = 0;
    double phaseError = 0;
    uint32_t fadeUp = 0;
};
struct ProducerDeck {
    uint64_t generation = 0;
    uint64_t frames = 0;
    uint64_t gesture = 0;
    uint64_t lastGesture = 0;
    uint64_t moveSequence = 0;
    bool paged = false;
    bool signedPerformance = false;
    uint64_t identity = 0;
};
bool isDjCommand(Operation op) noexcept { return op >= Operation::LoopIn && op <= Operation::CueRelease; }
bool mixerMatches(MixerAssignment key, uint64_t identity, uint64_t generation) noexcept {
    return key.identity == identity && key.generation == generation;
}
} // namespace

struct Engine::Impl {
    explicit Impl(uint32_t rate) : outputRate(rate) { publish(); }
    const uint32_t outputRate;
    std::array<Envelope, queueCapacity> queue{};
    alignas(64) std::atomic<uint64_t> head{0};
    alignas(64) std::atomic<uint64_t> tail{0};
    std::array<Deck, 4> decks{};
    std::array<ProducerDeck, 4> producerDecks{}; // serialized control producer only
    std::array<std::optional<mixer::DeckMixer>, 2> wetStrips{};
    // Both forks return to raw together, so slew one weight against the
    // earliest member-page edge on the two independently advancing cursors.
    uint32_t wetCoverage = 0;
    uint64_t wetToken = 0; // render-consumer only, never installed back into raw
    struct Stem {
        PreparedStemKey key{};
        uint64_t traversal = 0;
        PcmWindow window{};
        Ramp gain{};
        uint32_t wetFrames = stemRampFrames;
        bool rolling = false;
        uint64_t end() const noexcept {
            if (!window.count) return 0;
            const auto& last = window.pages[window.count-1];
            return last.firstFrame + last.frames;
        }
        bool covers(double cursor) const noexcept {
            return window.count && cursor >= window.pages[0].firstFrame && cursor < end();
        }
    } stem;
    // Callback-owned scalars, never borrowed PCM. An explicit retire can free
    // the window while this short same-clock tail is still audible.
    struct {
        double left = 0, right = 0;
        uint32_t remaining = 0;
        bool nonzero() const noexcept { return left != 0 || right != 0; }
    } stemCorrection;
    StemReceipt stemReceipt{};
    struct Boundary { uint32_t out=0,in=1; uint64_t outGeneration=0,inGeneration=0,length=0,elapsed=0; double start=0; bool begun=false; } boundary;
    NaturalCut naturalCut{};
    NaturalHandoffReceipt naturalReceipt{};
    bool naturalPair(const NaturalCut& c) const noexcept {
        const auto& a=decks[c.out];const auto& b=decks[c.in];
        return !schedule && !boundaryCurrent() && a.source.identity && b.source.identity &&
            a.source.frames && b.source.frames && a.generation==c.outGeneration && b.generation==c.inGeneration &&
            a.traversalRevision==c.outTraversal && b.traversalRevision==c.inTraversal &&
            !a.scratching && !b.scratching && !a.signedPerformance && !b.signedPerformance &&
            !b.playing && b.cursor==0 && b.rate.value>0 && b.rate.target>0 && b.tap(0) && b.tap(std::min(uint64_t{1},b.source.frames-1));
    }
    void startNaturalFrame(uint64_t epoch, uint64_t frame) noexcept {
        if (!naturalCut.crossing) return;
        const auto c=naturalCut;naturalCut={}; // the next frame is the only chance; never start late
        const auto& a=decks[c.out];auto& b=decks[c.in];
        if (epoch!=c.outputEpoch || !naturalPair(c) || a.playing || a.naturalEndCount!=c.crossing) return;
#ifdef SOUNDQ_TRANSPORT_TEST_BARRIERS
        test::barrier(6); // even an arm in this block's captured FIFO is still revocable
#endif
        if (!c.gate->commit(c.token)) return;
        // Both frame-zero taps and immutable assignment have been established.
        // FIFO/assignment changes cannot intervene before this frame is written.
#ifdef SOUNDQ_TRANSPORT_TEST_BARRIERS
        test::barrier(7);
#endif
        b.playing=true;
        naturalReceipt={c.token,c.outGeneration,c.inGeneration,c.crossing,frame};
    }
    bool boundaryCurrent() const noexcept {
        return boundary.length && decks[boundary.out].generation==boundary.outGeneration &&
            decks[boundary.in].generation==boundary.inGeneration && decks[boundary.out].source.identity && decks[boundary.in].source.identity;
    }
    double boundaryGain(uint32_t slot) const noexcept {
        if(!boundaryCurrent())return 1;
        if(!boundary.begun)return slot==boundary.in?0:1;
        const auto phase=std::min(1.,double(boundary.elapsed)/boundary.length)*1.57079632679489661923;
        return slot==boundary.out?std::cos(phase):slot==boundary.in?std::sin(phase):1;
    }
    // A listening-speed change on the outgoing deck of an accepted fade: keep the
    // gain phase continuous and re-fit the remainder so it still ends at EOF.
    void retimeBoundary(uint32_t slot, double previous) noexcept {
        if(!boundaryCurrent() || slot!=boundary.out || !(previous>0))return;
        const auto& a=decks[boundary.out];const double rate=a.rate.value;
        if(!(rate>0) || a.cursor>=a.source.frames)return;
        const auto remaining=static_cast<uint64_t>(std::ceil((a.source.frames-a.cursor)*outputRate/(a.source.sourceRate*rate)));
        if(!boundary.begun) {
            boundary.length=std::min(boundary.length,remaining);
            boundary.start=a.source.frames-double(boundary.length)*rate*a.source.sourceRate/outputRate;
            return;
        }
        if(boundary.elapsed>=boundary.length || remaining==0)return;
        const double done=double(boundary.elapsed)/boundary.length;
        const auto length=static_cast<uint64_t>(std::llround(double(remaining)/(1-done)));
        boundary.length=std::max<uint64_t>(length,remaining);
        boundary.elapsed=boundary.length-remaining;
    }
    bool boundarySample() noexcept {
        if(!boundaryCurrent()) {boundary={};return true;}
        auto& a=decks[boundary.out];auto& b=decks[boundary.in];
        if(!boundaryOverlap(a.playing,a.cursor,boundary.begun,b.playing,boundary.elapsed))return true;
        // Missing PCM cannot advance just one side of an accepted overlap.
        for(auto* d:{&a,&b}) {const auto n=static_cast<uint64_t>(d->cursor);if(n>=d->source.frames || !d->tap(n) || !d->tap(std::min(n+1,d->source.frames-1))){++d->missingPcmFrames;return false;}}
        return true;
    }
    bool boundaryOverlap(bool outPlaying, double outCursor, bool& begun,
                         bool& inPlaying, uint64_t elapsed) const noexcept {
        if (!outPlaying || outCursor >= decks[boundary.out].source.frames) return false;
        if (!begun && outCursor >= boundary.start) { begun = true; inPlaying = true; }
        return advancesBoundary(outPlaying, begun, elapsed);
    }
    bool advancesBoundary(bool outPlaying, bool begun, uint64_t elapsed) const noexcept {
        return outPlaying && begun && elapsed < boundary.length;
    }
    const Schedule* schedule = nullptr;
    const Schedule* producerSchedule = nullptr;
    uint64_t globalFrame = 0;
    Envelope pendingTempo{}; bool hasPendingTempo=false;
    std::atomic<uint64_t> latestTempo{0};
    const Schedule* producerTempoGraph=nullptr;uint64_t producerTempoSequence=0;
    uint64_t tempoApplied=0,tempoTerminal=0,producerTempoTag=0;
    std::array<uint64_t,4> tempoGenerations{},tempoInstances{};
    std::array<double,4> tempoSourceBpms{};
    bool schedulePlaying = false, scheduleBuffering = false;
    Ramp masterGain{};
    std::size_t span = 0;
    struct Binding { uint64_t instance = 0; PcmWindow window{}; };
    std::array<std::array<Binding,2>,4> bindings{};
    uint64_t renderedFrames = 0;
    // Callback-owned copy of conditional descriptors. The producer may reuse
    // FIFO slots before the mailbox drain, but cannot reclaim borrowed PCM.
    WindowAttempts windowAttempts;
    uint64_t appliedSequence = 0;
    uint64_t admittedSequence = 0; // producer only
    uint64_t consumedStructuralSequence = 0; // render consumer only
    std::atomic<uint64_t> completedStructural{0};
    std::atomic<uint64_t> refused{0};
    AtomicPublication<snapshotWords> publication;
    std::array<AtomicPublication<5>, 4> moves{};
    uint64_t lastGestureSequence = 0;
    uint64_t lastGestureEventNanos = 0;
    uint64_t lastGestureAppliedFrame = 0;
    uint64_t callbackNanos = 0;
    uint64_t mixerEpoch = 0; // render consumer only
    // Carry only gain across pulls. Traversal revisions also change on
    // assignment, so a newly assigned deck cannot inherit attenuation.
    std::array<uint64_t, 2> masterTraversals{};
    double overlapGain = 1;
    uint32_t overlapHold = 0;
    MixerReceipt mixerReceipt{};
    std::array<MixerAssignment, 2> crossfaderPair{};
    uint64_t producerGesture = 0, producerInstance = 0, producerLastGesture = 0, producerEvent = 0;
    uint64_t producerBeginSequence = 0;
    uint64_t cancelledGesture = 0, cancelledInstance = 0, cancelledEvent = 0;
    uint64_t latencyCount = 0, syncReschedules = 0;
    std::array<LatencySample,64> latency{};
    std::atomic<uint64_t> movesCoalesced{0};
    std::array<std::atomic<uint64_t>,4> consumedMoves{};

    bool reject() noexcept { refused.fetch_add(1, std::memory_order_relaxed); return false; }
    void publish() noexcept {
        std::array<uint64_t, snapshotWords> data{};
        data[0] = renderedFrames; data[1] = appliedSequence;
        data[2] = lastGestureEventNanos; data[3] = lastGestureAppliedFrame;
        data[4] = refused.load(std::memory_order_relaxed);
        for (std::size_t i = 0; i < 4; ++i) {
            const auto& d = decks[i]; const auto at = 5 + i * deckWords;
            data[at] = d.generation; data[at + 1] = d.source.identity;
            data[at + 2] = bits(d.cursor); data[at + 3] = bits(d.rate.value);
            data[at + 4] = d.playing; data[at + 5] = d.scratching;
            data[at + 6] = d.gesture; data[at + 7] = d.eofCount;
            data[at + 8] = d.missingPcmFrames; data[at + 9] = d.paged ? d.window.count : 0;
            const auto* c=d.scheduledClip;
            data[at+10]=bits(c?std::min(c->trimOut,sourceAt(*c,static_cast<double>(std::max(globalFrame,c->start)),outputRate)):d.nominal); data[at+11]=d.moveEvent; data[at+12]=d.moveApplied;
            data[at+13]=d.moveSequence;data[at+14]=d.scratching && d.rate.value==0 && (!d.heldScratch || d.rate.target==0);
            data[at+15]=d.link.reference; data[at+16]=d.link.beats; data[at+17]=d.syncState;
            data[at+18]=bits(d.phaseError); data[at+19]=bits(d.targetCursor); data[at+20]=d.boundary;
            data[at+21]=c && c->tempo.preserve?schedule->revision:0; data[at+22]=bits(c && c->tempo.preserve?tempoRate(*c,globalFrame)*c->tempo.sourceBpm:(c && tempoInstances[i]==c->instance?tempoSourceBpms[i]:0));
            data[at+23]=tempoInstances[i]==d.source.identity?tempoGenerations[i]:0;
            data[at+24]=bits(boundaryGain(static_cast<uint32_t>(i)));
            data[at+25]=d.traversalRevision; data[at+26]=d.naturalEndCount;
            data[at+27]=d.naturalEndGeneration; data[at+28]=d.naturalEndIdentity;
            data[at+29]=d.naturalEndTraversalRevision;
            data[at+30]=d.firstNonSilentRenderNanos;
            data[at+31]=d.naturalEndOutputStreamEpoch;
            data[at+32]=d.appliedSeekSequence;
            data[at+33]=d.endpointEofSeekSequence;
            data[at+34]=d.dj.sequence; data[at+35]=static_cast<uint64_t>(d.dj.result);
            data[at+36]=bits(d.dj.loopIn); data[at+37]=bits(d.dj.loopOut);
            data[at+38]=d.appliedPlayTraversal == d.traversalRevision ? d.appliedPlaySequence : 0;
            data[at+39]=bits(d.cueReturnFrame);
            const auto& page = d.signedStems.page;
            data[at+40]=d.signedStems.binding; data[at+41]=page.traversal;
            data[at+42]=page.firstFrame; data[at+43]=page.firstFrame + page.frames;
        }
        constexpr auto at=5+4*deckWords;
        data[at] = schedule ? schedule->revision : 0;
        data[at+1] = globalFrame; data[at+2] = schedule ? schedule->duration : 0;
        data[at+3] = (schedulePlaying?1U:0U)|(scheduleBuffering?2U:0U); data[at+4] = schedule && globalFrame >= schedule->duration;
        data[at+5]=latencyCount; data[at+6]=movesCoalesced.load(); data[at+7]=syncReschedules;
        for(size_t i=0;i<latency.size();++i) {data[at+8+3*i]=latency[i].eventNanos;data[at+9+3*i]=latency[i].appliedNanos;data[at+10+3*i]=latency[i].sequence;}
        data[stemAt-2]=tempoApplied;data[stemAt-1]=tempoTerminal;
        data[stemAt]=stemReceipt.sequence;data[stemAt+1]=stemReceipt.binding;
        data[stemAt+2]=stemReceipt.missingFrames;data[stemAt+3]=static_cast<uint64_t>(stemReceipt.result);
        data[stemAt+4]=stemReceipt.windowSequence;data[stemAt+5]=stemReceipt.windowApplied;
        data[stemAt+6]=stem.window.count ? stem.window.pages[0].firstFrame : 0;
        data[stemAt+7]=stem.end();data[stemAt+8]=stemReceipt.revoked;
        data[mixerAt] = mixerReceipt.sequence; data[mixerAt + 1] = mixerReceipt.outputStreamEpoch;
        data[mixerAt + 2] = static_cast<uint64_t>(mixerReceipt.result);
        data[naturalAt]=naturalReceipt.token;data[naturalAt+1]=naturalReceipt.outgoingGeneration;
        data[naturalAt+2]=naturalReceipt.incomingGeneration;data[naturalAt+3]=naturalReceipt.naturalEndCount;
        data[naturalAt+4]=naturalReceipt.firstOutputFrame;
        data[naturalAt+5]=naturalCut.crossing ? naturalCut.token : 0;
        publication.store(data);
    }
    bool enqueueMixer(uint64_t sequence, uint64_t epoch, MixerDeck slot,
                      MixerPair pair, MixerTarget target, WindowResult* result = nullptr,
                      bool entrance = false) noexcept {
        const auto deck = static_cast<uint32_t>(slot);
        if (producerSchedule || deck >= 2 || !sequence || sequence <= admittedSequence || !epoch)
            return reject();
        const std::array<MixerAssignment, 2> assignments{pair.a, pair.b};
        const auto matches = [&](uint32_t i) {
            const auto& source = producerDecks[i];
            return mixerMatches(assignments[i], source.identity, source.generation);
        };
        if (std::holds_alternative<mixer::CrossfaderTarget>(target)) {
            if ((!pair.a.identity && !pair.b.identity) || !matches(0) || !matches(1)) return reject();
        } else if (!assignments[deck].identity || !matches(deck)) return reject();
        Envelope e;
        e.kind = EnvelopeKind::Mixer;
        e.command.deck = deck; e.command.sequence = sequence;
        e.mixer = {epoch, assignments, target, entrance, result};
        return enqueue(e, producerDecks[deck]);
    }
    bool enqueueSignedStems(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                            MixerAssignment assignment, MixerTarget target,
                            WindowResult* result = nullptr) noexcept {
        const auto slot = static_cast<uint32_t>(deck);
        if (slot >= 2 || !producerDecks[slot].signedPerformance) return reject();
        const MixerPair pair = deck == MixerDeck::A ? MixerPair{assignment, {}} : MixerPair{{}, assignment};
        return enqueueMixer(sequence, epoch, deck, pair, target, result);
    }
    bool applySignedStems(Deck& deck, const MixerTarget& target, uint64_t sequence,
                          bool protectCoverage, uint32_t previousWeight) const noexcept {
        if (!deck.signedPerformance || deck.source.sourceRate != stemRate) return false;
        auto& stems = deck.signedStems;
        if (const auto* bind = std::get_if<SignedStemBind>(&target)) {
            if (bind->expected != stems.binding || bind->page.sourceFrames != deck.source.frames ||
                bind->page.traversal != deck.traversalRevision || deck.cursor >= deck.source.frames) return false;
            const auto first = static_cast<uint64_t>(deck.cursor);
            if (!SignedStemMix::covers(bind->page, first, nextTap(first, deck.source.frames))) return false;
            if (bind->refill) {
                if (!stems.page.frames) return false; // Retire is final for this bind token.
                // Do not install a shorter live page that lowers the next
                // covered weight. A naturally exhausted page has no pair to protect.
                if (protectCoverage && deck.playing && stems.page.traversal == deck.traversalRevision &&
                    SignedStemMix::covers(stems.page, first, nextTap(first, deck.source.frames)) &&
                    SignedStemMix::weight(bind->page, first, previousWeight) <
                    SignedStemMix::weight(stems.page, first, previousWeight)) return false;
                stems.page = bind->page;
            } else {
                stems = {sequence, bind->page, {}};
            }
            return true;
        }
        if (!stems.page.frames) return false;
        if (const auto* gain = std::get_if<SignedStemGain>(&target)) {
            if (gain->binding != stems.binding) return false;
            const auto next = gain->gain;
            auto& ramp = stems.gains[gain->channel];
            if (ramp.target != next) ramp.set(next, std::max(1U, outputRate / 100));
            return true;
        }
        if (const auto* retire = std::get_if<SignedStemRetire>(&target)) {
            if (retire->binding != stems.binding) return false;
            stems.page = {};
            return true;
        }
        return false;
    }
    void applyMixer(const Envelope& envelope, const SignedWetScope* wet) noexcept {
        const auto& update = envelope.mixer;
        const auto i = envelope.command.deck;
        const auto matches = [&](uint32_t slot) {
            const auto& deck = decks[slot];
            return mixerMatches(update.assignments[slot], deck.source.identity, deck.generation);
        };
        if (update.signedStemResult) *update.signedStemResult = WindowResult::Refused;
        else mixerReceipt = {envelope.command.sequence, update.epoch, MixerResult::Refused};
        if (schedule || !mixerEpoch || update.epoch != mixerEpoch) { reject(); return; }
        const auto strip = [&](uint32_t slot) -> mixer::DeckMixer& {
            auto& current = decks[slot].strip;
            if (!current) current.emplace();
            return *current;
        };
        if (const auto* cross = std::get_if<mixer::CrossfaderTarget>(&update.target)) {
            // Validate the complete assignment pair before changing either side.
            if (!matches(0) || !matches(1) || (update.entrance &&
                (!decks[0].playing || !decks[1].playing || decks[0].cueReturnFrame >= 0 || decks[1].cueReturnFrame >= 0))) {
                reject(); return;
            }
            if (update.assignments[0].identity) strip(0).applyCrossfader(*cross, mixer::CrossfaderSide::left);
            if (update.assignments[1].identity) strip(1).applyCrossfader(*cross, mixer::CrossfaderSide::right);
            crossfaderPair = update.assignments;
        } else {
            if (!matches(i)) { reject(); return; }
            if (const auto* filter = std::get_if<mixer::FilterTarget>(&update.target)) {
                strip(i).applyFilter(*filter);
                if (wetStrips[i]) wetStrips[i]->applyFilter(*filter);
            }
            else if (const auto* eq = std::get_if<mixer::EqTarget>(&update.target)) {
                strip(i).applyEq(*eq);
                if (wetStrips[i]) wetStrips[i]->applyEq(*eq);
            }
            else if (const auto* fader = std::get_if<mixer::FaderTarget>(&update.target)) strip(i).applyFader(*fader);
            else if (const auto* cue = std::get_if<CueTarget>(&update.target)) decks[i].cueSelected = cue->enabled;
            else if (const auto* blend = std::get_if<CueBlendTarget>(&update.target)) {
                auto& ramp = decks[0].cueBlend;
                if (ramp.target != blend->masterShare) ramp.set(blend->masterShare);
            }
            else if (const auto* gain = std::get_if<GainTarget>(&update.target)) {
                auto& trim = decks[i].mixerTrim;
                if (trim.target != gain->value) trim.set(gain->value);
            }
            else {
                auto& d = decks[i];
                const auto* key = wet && wet->epoch == mixerEpoch ? &wet->slots[i] : nullptr;
                const bool protect = key && key->binding && key->binding == d.signedStems.binding &&
                    key->key == MasterSlotKey{d.source.identity, d.generation, d.traversalRevision} &&
                    key->assignment == d.assignmentSequence;
                if (!applySignedStems(d, update.target, envelope.command.sequence, protect, wetCoverage)) {
                    reject(); return;
                }
            }
        }
        if (update.signedStemResult) *update.signedStemResult = WindowResult::Applied;
        else mixerReceipt.result = MixerResult::Applied;
        appliedSequence = std::max(appliedSequence, envelope.command.sequence);
    }
    MasterRoute settledMasterRoute(bool ending = false) const noexcept {
        // Scope the certificate to the signed two-slot master, not authored
        // schedules, boundary fades, solo, or a half-replaced pair.
        if (!mixerEpoch || schedule || boundaryCurrent() || decks[2].source.identity || decks[3].source.identity)
            return MasterRoute::Unavailable;
        const bool pairControlled = crossfaderPair[0].identity || crossfaderPair[1].identity;
        std::array<double, 2> gains{};
        for (uint32_t i = 0; i < 2; ++i) {
            const auto& d = decks[i];
            if (d.scratching || d.cueReturnFrame >= 0 || (pairControlled && !mixerMatches(crossfaderPair[i], d.source.identity, d.generation)))
                return MasterRoute::Unavailable;
            // Only discrete natural EOF may accept an already inactive B
            // without a paired strip; paired A/B handback stays unchanged.
            if (ending && i == 1 && !d.playing) continue;
            if (!d.source.identity) return MasterRoute::Unavailable;
            const auto gain = d.strip ? d.strip->settledMasterGain() : std::optional<double>{1};
            if (!gain) return MasterRoute::Unavailable;
            // A strip already at exact mute stays silent even during a trim ramp.
            if (*gain != 0 && d.mixerTrim.remaining) return MasterRoute::Unavailable;
            gains[i] = *gain * d.mixerTrim.value;
        }
        const auto settledPlaying = [](const Deck& d) noexcept {
            // End/Cancel restores Playing before the signed release ramp settles.
            // Decide at block entry; even a block that finishes the ramp is not settled.
            return d.playing && !(d.rate.remaining && d.rateRampPolicy == RateRampPolicy::ScratchRelease);
        };
        if (gains[0] > 0 && gains[1] == 0 && settledPlaying(decks[0])) return MasterRoute::AOnly;
        if (!ending && gains[1] > 0 && gains[0] == 0 && settledPlaying(decks[1])) return MasterRoute::BOnly;
        return MasterRoute::Unavailable;
    }
    double settledVacantAMasterGain() const noexcept {
        const auto& a = decks[0];
        if (!mixerEpoch || schedule || boundaryCurrent() || decks[2].source.identity || decks[3].source.identity ||
                decks[1].source.identity || !a.source.identity || !a.signedPerformance || !a.playing ||
                a.scratching || a.cueReturnFrame >= 0 || a.rate.value <= 0 || a.rate.remaining || a.gain.remaining || a.mixerTrim.remaining)
            return 0;
        // Only paired handback needs the historical crossfader assignment
        // pair. A retained A keeps its settled attenuation; replacement A's
        // strip starts fresh. Neither needs a new write keyed to absent B.
        const auto strip = a.strip ? a.strip->settledMasterGain() : std::optional<double>{1};
        const auto level = a.gain.value * std::min(1.0, a.rate.value / a.listening);
        return strip ? (level * *strip) * a.mixerTrim.value : 0;
    }
    bool stemUnitClock() const noexcept {
        const auto& d = decks[0];
        return !schedule && d.paged && !d.signedPerformance &&
            !d.scratching && d.listening == 1 && d.rate.target == 1 && d.rate.value == 1 &&
            d.cursor == std::floor(d.cursor);
    }
    bool stemClockMatches(const PreparedStemKey& key) const noexcept {
        const auto& d = decks[0];
        return d.source.identity == key.identity && d.generation == key.generation &&
            d.source.frames == key.sourceFrames && d.source.sourceRate == key.sourceRate && stemUnitClock();
    }
    bool stemEligible(const PreparedStemKey& key) const noexcept {
        return stemClockMatches(key) && !decks[1].source.identity && !decks[2].source.identity && !decks[3].source.identity;
    }
    void applyStem(const Envelope& e) noexcept {
        const auto& c = e.command;
        const auto& d = decks[0];
        if (e.kind == EnvelopeKind::StemWindow) {
            stemReceipt.windowSequence = c.sequence;
            const auto& last = e.window.pages[e.window.count-1];
            if (stemReceipt.binding == e.frame && stem.rolling && !stemReceipt.revoked &&
                stem.traversal == c.gesture && d.traversalRevision == c.gesture && stemEligible(stem.key) &&
                d.cursor >= e.window.pages[0].firstFrame && d.cursor < last.firstFrame + last.frames) {
                stem.window = e.window;
                stemReceipt.windowApplied = c.sequence;
                appliedSequence = std::max(appliedSequence, c.sequence);
            } else reject();
            return;
        }
        stemReceipt.sequence = c.sequence;
        stemReceipt.result = StemResult::Refused;
        if (e.kind == EnvelopeKind::StemBind) {
            const PreparedStemKey key{c.source.identity,c.generation,c.source.frames,c.source.sourceRate};
            if (!stemReceipt.binding && stemEligible(key) && d.cursor < d.source.frames &&
                (!e.frame || e.frame == d.traversalRevision)) {
                stem = {key,d.traversalRevision,e.window,{},stemRampFrames,e.frame != 0};
                stemCorrection = {};
                stemReceipt.binding = c.sequence;
                stemReceipt.revoked = false;
                stemReceipt.result = StemResult::Bound;
            }
        } else if (stemReceipt.binding == e.frame) {
            const auto pageEnd = stem.end();
            if (e.kind == EnvelopeKind::StemRetire) {
                // Refuse an audible hard bypass. Pause, revocation or a past
                // page edge is already dry; otherwise settle gain to unity first.
                if (!stem.window.count || !d.playing || d.cursor >= pageEnd ||
                    (stem.gain.target == 1 && stem.gain.value == 1)) {
                    stem = {};
                    stemReceipt.binding = 0;
                    stemReceipt.result = StemResult::Retired;
                }
            } else if (!stemReceipt.revoked && ((c.value == 1 && (stem.rolling || stem.window.count)) ||
                (stem.covers(d.cursor) && d.cursor + stemRampFrames < pageEnd))) {
                if (stem.gain.target != c.value) stem.gain.set(c.value, stemRampFrames);
                stemReceipt.result = StemResult::GainApplied;
            }
        }
        if (stemReceipt.result == StemResult::Refused) reject();
        else appliedSequence = std::max(appliedSequence, c.sequence);
    }
    const float* stemTap(uint64_t index, double& delta) noexcept {
        stem.gain.advance();
        if (stem.gain.value == 1) return nullptr; // exact original, no stem load or arithmetic
        delta = stem.gain.value - 1;
        if (!stem.covers(static_cast<double>(index))) {
            ++stemReceipt.missingFrames;
            stem.wetFrames = 0;
            return nullptr;
        }
        // Taper at the acknowledged coverage edge, not at an internal page
        // seam. If a page arrives late, recover smoothly even during a taper.
        const auto remaining = stem.end() - 1 - index;
        const auto wet = std::min<uint64_t>(remaining,stem.rolling ?
            std::min(stemRampFrames,stem.wetFrames+1) : stemRampFrames);
        stem.wetFrames = static_cast<uint32_t>(wet);
        if (!wet) return nullptr;
        if (wet < stemRampFrames) delta *= double(wet) / stemRampFrames;
        const auto& page = stem.window.pages[index < stem.window.pages[0].firstFrame + stem.window.pages[0].frames ? 0 : 1];
        return page.samples + (index - page.firstFrame) * 2;
    }
    void sampleStem(uint64_t index, double& left, double& right) noexcept {
        if (stemCorrection.remaining) {
            if (--stemCorrection.remaining) {
                const auto wet = double(stemCorrection.remaining) / stemRampFrames;
                left += wet * stemCorrection.left;
                right += wet * stemCorrection.right;
            } else stemCorrection = {}; // terminal sample is exactly dry
        } else if (stem.window.count || (stem.rolling && !stemReceipt.revoked)) {
            double delta;
            if (const auto* member = stemTap(index,delta)) {
                const auto l = member[0], r = member[1];
                stemCorrection = {delta * l,delta * r,0};
                // Preserve the normal mix's multiply-add rounding; the stored
                // products are only for a later revocation tail.
                left += delta * l;
                right += delta * r;
            } else stemCorrection = {};
        }
    }
    bool applyDj(const Command& c, Deck& d, const PcmWindow* replacement) noexcept {
        if (schedule || !d.signedPerformance || c.expectedIdentity != d.source.identity || d.scratching) return false;
        if (c.operation == Operation::CueRelease) {
            if (d.cueReturnFrame < 0 || c.gesture != d.traversalRevision || c.value != d.cueReturnFrame) return false;
            d.returnFromCue(c.sequence); // no taps are required while parked
            return true;
        }
        if (d.cueReturnFrame >= 0) return false;
        if (c.operation == Operation::LoopExit) {
            d.clearLoop();
            return true;
        }
        if (d.rate.value <= 0 || d.rate.target <= 0) return false;
        if (c.operation == Operation::HotCueJump || c.operation == Operation::CuePress) {
            const bool cue = c.operation == Operation::CuePress;
            if ((cue || c.gesture) && (c.gesture != d.traversalRevision || c.expectedCuePlaying != d.playing))
                return false;
            if (replacement ? !d.paged || !coversPair(d, *replacement, static_cast<uint64_t>(c.value))
                            : !d.residentAt(c.value)) return false;
            if (replacement) {
                windowAttempts.supersede(c.deck);
                d.window = *replacement;
            }
            if (cue && !d.playing) {
                d.cueReturnFrame = c.value;
                d.playing = true;
            }
            d.clearLoop();
            d.cursor = c.value;
            d.atEnd = false;
            d.traversalRevision = c.sequence;
            return true;
        }
        if (c.operation == Operation::LoopIn) {
            if (!d.residentAt(d.cursor)) return false;
            d.dj.loopIn = d.cursor;
            d.dj.loopOut = -1;
            return true;
        }
        const bool explicitRange = c.operation == Operation::LoopRange;
        const double in = explicitRange ? c.value : d.dj.loopIn;
        const double out = explicitRange ? c.rangeEnd : d.cursor;
        // An explicit range may not trample a manual mark (or another loop).
        if ((explicitRange && d.dj.loopIn >= 0) || d.dj.loopOut >= 0 ||
            in < 0 || out <= in || out > d.source.frames) return false;
        // Ordinary interpolation in [in, out) can read the guard tap at
        // ceil(out), unless it clamps at true EOF.
        if (!coversRange(replacement ? *replacement : d.window, static_cast<uint64_t>(in),
                         std::min(static_cast<uint64_t>(std::ceil(out)), d.source.frames - 1))) return false;
        if (replacement) {
            windowAttempts.supersede(c.deck);
            d.window = *replacement;
        }
        d.dj.loopIn = in;
        d.dj.loopOut = out;
        d.cursor = in;
        d.atEnd = false;
        d.traversalRevision = c.sequence;
        return true;
    }
    void apply(const Command& c, const PcmWindow* window, WindowResult* adoption) noexcept {
        auto& d = decks[c.deck];
        if (adoption) *adoption = WindowResult::Refused;
        if (c.operation == Operation::Assign) {
            d = Deck{}; d.source = c.source; d.generation = c.generation;
            d.assignmentSequence = d.traversalRevision = c.sequence;
        } else if (c.generation != d.generation) {
            refused.fetch_add(1, std::memory_order_relaxed); return;
        } else if (isDjCommand(c.operation)) {
            d.dj.sequence = c.sequence;
            const auto applied = applyDj(c, d, window);
            if (adoption && applied) *adoption = WindowResult::Applied;
            d.dj.result = applied ? PerformanceResult::Applied : PerformanceResult::Refused;
            if (!applied) { reject(); return; }
        } else if (d.cueReturnFrame >= 0 && (c.operation == Operation::Seek || c.operation == Operation::Play ||
                   c.operation == Operation::SetRate || c.operation == Operation::BeginScratch ||
                   c.operation == Operation::BeginScratchHeld)) {
            reject(); return; // Physical release still owns this traversal, even at EOF.
        } else if (c.operation == Operation::Play) {
            d.playing = d.cursor < static_cast<double>(d.source.frames) || d.rate.target < 0 || !d.atEnd;
            if (d.playing) {
                d.appliedPlaySequence = c.sequence;
                d.appliedPlayTraversal = d.traversalRevision;
            }
        } else if (c.operation == Operation::Pause) {
            if (d.cueReturnFrame >= 0) d.returnFromCue(c.sequence);
            d.playing = false;
        } else if (c.operation == Operation::PauseRestorePace) {
            if (d.cueReturnFrame >= 0) d.returnFromCue(c.sequence);
            d.playing = d.scratching = d.heldScratch = false;
            d.gesture = 0;
            d.rateRampPolicy = RateRampPolicy::Varispeed;
            d.rate.jump(d.listening = c.value);
        } else if (c.operation == Operation::ReturnResidentPace) {
            d.listening = c.value;
            if (d.playing && d.rate.value != c.value) {
                // A release receipt can precede ramp settlement. Retarget its
                // motion without bypassing attenuation around zero.
                if (!d.rate.remaining || d.rateRampPolicy != RateRampPolicy::ScratchRelease)
                    d.rateRampPolicy = RateRampPolicy::ListeningPace;
                d.rate.set(c.value);
            } else d.rate.jump(c.value);
        } else if (c.operation == Operation::Seek) {
            // Seeking positions the cursor. Completion belongs to admitted forward
            // motion, including Play after a paused seek to the exact endpoint.
            d.cursor = c.value; d.atEnd = false;
            d.clearLoop();
            d.traversalRevision = c.sequence;
            d.appliedSeekSequence = c.sequence;
        } else if (c.operation == Operation::SetRate) {
            // Quiescence reasserts ordinary rate after Pause. An unchanged rate
            // is not a new traversal and must not strand the listening journal.
            if (c.value != d.rate.target) d.traversalRevision = c.sequence;
            if (c.value <= 0) d.clearLoop();
            d.rateRampPolicy = RateRampPolicy::Varispeed;
            d.rate.set(c.value);
            d.moveSequence = std::max(d.moveSequence, c.sequence);
        } else if (c.operation == Operation::SetGain) {
            d.gain.set(c.value);
        } else if (c.operation == Operation::BeginScratch || c.operation == Operation::BeginScratchHeld) {
            d.traversalRevision = c.sequence;
            d.clearLoop();
            d.savedPlaying = d.playing; d.savedRate = d.rate.target;
            d.scratching = true; d.gesture = c.gesture; d.moveSequence = c.sequence;
            d.rateRampPolicy = RateRampPolicy::Varispeed;
            d.heldScratch = c.operation == Operation::BeginScratchHeld;
            if (d.heldScratch) {
                d.heldMoveEvent = 0;
                if (d.savedPlaying) d.rate.set(0);
                else d.rate.jump(0);
            }
            d.playing = true;
        } else if (c.operation == Operation::EndScratch || c.operation == Operation::CancelScratch) {
            if (d.scratching && d.gesture == c.gesture) {
                d.scratching = false; d.gesture = 0;
                d.playing = d.savedPlaying && (!d.source.frames || d.cursor < static_cast<double>(d.source.frames) || d.savedRate < 0);
                if (d.heldScratch && (!d.savedPlaying || (c.settleHeldPaceAtEnd && !d.playing))) {
                    // A paused grab always restores pace immediately. Only the file
                    // lease opts out of the resident ramp when a playing grab parks.
                    d.rate.jump(d.savedRate);
                } else {
                    d.rateRampPolicy = RateRampPolicy::ScratchRelease;
                    d.rate.set(d.savedRate);
                }
                d.heldScratch = false;
            }
        }
        if (d.strip && (c.operation == Operation::Seek || c.operation == Operation::HotCueJump ||
                        c.operation == Operation::CuePress || c.operation == Operation::CueRelease ||
                        c.operation == Operation::LoopOut || c.operation == Operation::LoopRange)) d.strip->clearHistory();
        appliedSequence = std::max(appliedSequence, c.sequence);
    }
    void advanceDeckRate(const Deck& d, Ramp& rate, uint64_t frame) const noexcept {
        if (d.heldScratch && rate.target != 0 && frame - d.moveFrame >= d.heldMoveRunFrames)
            rate.set(0);
        rate.advance();
    }
    double steppedCursor(const Deck& d, double position, double rate) const noexcept {
        const auto next = position + rate * d.source.sourceRate / outputRate;
        if (d.dj.loopOut < 0 || next < d.dj.loopOut) return next;
        const auto overshoot = next - d.dj.loopOut;
        const auto length = d.dj.loopOut - d.dj.loopIn;
        const auto wrapped = d.dj.loopIn + (overshoot < length ? overshoot : std::fmod(overshoot, length));
        // Floating-point addition can round up to the excluded bound.
        return wrapped < d.dj.loopOut ? wrapped : d.dj.loopIn;
    }
    // Sorted, non-overlapping pages were validated on the producer. Adjacent
    // descriptors form one continuous run even when PCM storage is separate.
    static bool coversRange(const PcmWindow& window, uint64_t first, uint64_t last) noexcept {
        for (uint32_t i = 0; i < window.count; ++i) {
            const auto& page = window.pages[i];
            const auto end = page.firstFrame + page.frames;
            if (first >= end) continue;
            if (first < page.firstFrame) return false;
            if (last < end) return true;
            first = end;
        }
        return false;
    }
    static uint64_t currentTap(const Deck& d) noexcept {
        return std::min(static_cast<uint64_t>(d.cursor), d.source.frames - 1);
    }
    static bool coversPair(const Deck& d, const PcmWindow& window, uint64_t tap) noexcept {
        return coversRange(window, tap, nextTap(tap, d.source.frames));
    }
    struct BlockTaps {
        Ramp rate;
        double cursor;
        uint32_t frame = 0;
        bool done = false;
    };
    bool nextBlockTap(const Deck& d, BlockTaps& trace, uint32_t frames, uint64_t& tap) const noexcept {
        if (!d.playing || trace.done) return false;
        const auto end = static_cast<double>(d.source.frames);
        while (trace.frame < frames) {
            advanceDeckRate(d, trace.rate, renderedFrames + trace.frame++);
            if (trace.rate.value == 0) {
                if (!trace.rate.remaining && trace.rate.target == 0) break;
                continue;
            }
            double position = trace.cursor;
            if (position >= end) {
                if (trace.rate.value > 0) {
                    if (!d.scratching) break;
                    continue;
                }
                position = static_cast<double>(d.source.frames - 1);
            }
            if (position == 0 && trace.rate.value < 0) continue;
            tap = static_cast<uint64_t>(position);
            trace.cursor = std::clamp(steppedCursor(d, position, trace.rate.value), 0., end);
            trace.done = trace.cursor == end && !d.scratching;
            return true;
        }
        trace.done = true;
        return false;
    }
    bool coversPrefix(const Deck& d, const PcmWindow& window, uint64_t low, uint64_t high,
                      uint32_t taps, uint32_t frames) const noexcept {
        if (!taps || coversRange(window, low, nextTap(high, d.source.frames))) return true;
        if (!coversPair(d, window, low) || !coversPair(d, window, high)) return false;
        // Only a sparse candidate covering both extrema reaches here. The
        // discrete trajectory can jump a hole, so extrema alone cannot reject it.
        BlockTaps replay{d.rate, d.cursor};
        uint64_t tap;
        for (; taps; --taps) {
            if (!nextBlockTap(d, replay, frames, tap) || !coversPair(d, window, tap)) return false;
        }
        return true;
    }
    // Trace only the two deck clocks and descriptor coverage, never PCM. When
    // the overlap gate blocks, neither cursor nor the fade clock moves, so
    // no more pairs are reachable in this block. Ramps alone cannot unblock
    // the gate. A paused incoming deck can start mid-block.
    template<class Visit>
    bool visitBoundaryTaps(uint32_t frames, Visit visit) const noexcept {
        struct Motion { Ramp rate; double cursor; bool playing; };
        const std::array<const Deck*, 2> pair{&decks[boundary.out], &decks[boundary.in]};
        std::array<Motion, 2> motion{{{pair[0]->rate, pair[0]->cursor, pair[0]->playing},
                                      {pair[1]->rate, pair[1]->cursor, pair[1]->playing}}};
        auto begun = boundary.begun;
        auto elapsed = boundary.elapsed;
        for (uint32_t frame = 0; frame < frames; ++frame) {
            if (!motion[0].playing && !motion[1].playing) break;
            const bool overlap = boundaryOverlap(motion[0].playing, motion[0].cursor, begun,
                                                  motion[1].playing, elapsed);
            if (overlap) {
                std::array<uint64_t, 2> taps{};
                for (uint32_t i = 0; i < pair.size(); ++i) {
                    const auto& d = *pair[i];
                    taps[i] = static_cast<uint64_t>(motion[i].cursor);
                    if (taps[i] >= d.source.frames) return true;
                    if (d.paged && !coversPair(d, d.window, taps[i])) return visit(i, taps[i], false);
                }
                // Even a stationary member's pair gates its peer and the
                // fade clock. An already blocked overlap protects neither.
                for (uint32_t i = 0; i < pair.size(); ++i)
                    if (!visit(i, taps[i], true)) return false;
            }
            // At the outgoing EOF sentinel the renderer skips the gate, but
            // can still advance a begun fade while reversing off the endpoint.
            if (advancesBoundary(motion[0].playing, begun, elapsed)) ++elapsed;
            for (uint32_t i = 0; i < pair.size(); ++i) {
                const auto& d = *pair[i];
                auto& m = motion[i];
                advanceDeckRate(d, m.rate, renderedFrames + frame);
                if (!m.playing || m.rate.value == 0) continue;
                const auto end = static_cast<double>(d.source.frames);
                double position = m.cursor;
                if (position >= end) {
                    if (m.rate.value > 0) {
                        if (!d.scratching) m.playing = false;
                        continue;
                    }
                    position = end - 1;
                }
                if (position == 0 && m.rate.value < 0) continue;
                if (!overlap) { // Within overlap both tap pairs were checked above.
                    const auto tap = static_cast<uint64_t>(position);
                    const bool covered = !d.paged || coversPair(d, d.window, tap);
                    if (!visit(i, tap, covered)) return false;
                    if (!covered) continue;
                }
                m.cursor = std::clamp(steppedCursor(d, position, m.rate.value), 0., end);
                if (m.cursor == end && !d.scratching) m.playing = false;
            }
        }
        return true;
    }
    void applyBoundaryWindows(uint32_t frames) noexcept {
        auto out = windowAttempts.first[boundary.out];
        auto in = windowAttempts.first[boundary.in];
        constexpr auto noTap = std::numeric_limits<uint64_t>::max();
        struct Coverage { uint64_t low = noTap, high = 0, missing = noTap; };
        std::array<Coverage, 2> coverage{};
        bool traced = false;
        while (out || in) {
            // Only the paired decks share a clock; merge their existing FIFO
            // lists so a refill can extend the next attempt's protected reach.
            const uint32_t member = out && (!in || out < in) ? 0 : 1;
            auto& slot = member == 0 ? out : in;
            auto& attempt = windowAttempts.entries[slot - 1];
            slot = attempt.next;
            auto& d = decks[member == 0 ? boundary.out : boundary.in];
            if (!coversPair(d, attempt.window, currentTap(d))) continue;
            if (!traced) {
                coverage = {};
                visitBoundaryTaps(frames, [&](uint32_t i, uint64_t tap, bool covered) noexcept {
                    auto& span = coverage[i];
                    if (covered) { span.low = std::min(span.low, tap); span.high = std::max(span.high, tap); }
                    else if (span.missing == noTap) span.missing = tap;
                    return true;
                });
                traced = true;
            }
            const auto& span = coverage[member];
            if (span.low != noTap && !coversRange(attempt.window, span.low, nextTap(span.high, d.source.frames))) {
                // A sparse window can skip over unvisited intervals, just as
                // in the unpaired trace. Only replay when extrema are covered.
                if (!coversPair(d, attempt.window, span.low) || !coversPair(d, attempt.window, span.high) ||
                    !visitBoundaryTaps(frames, [&](uint32_t i, uint64_t tap, bool covered) noexcept {
                        return i != member || !covered || coversPair(d, attempt.window, tap);
                    })) continue;
            }
            d.window = attempt.window;
            attempt.decision = WindowResult::Applied;
            // A missing pair holds its cursor. Only filling that first miss
            // can extend this trace; covering-only swaps reuse both summaries.
            if (span.missing != noTap && coversPair(d, d.window, span.missing)) traced = false;
        }
    }
    void applyWindows(uint32_t frames) noexcept {
        if (!windowAttempts.count) return;
        const bool paired = frames && boundaryCurrent() && decks[boundary.out].playing &&
            boundary.elapsed < boundary.length;
        if (paired) applyBoundaryWindows(frames);
        for (std::size_t i = 0; i < decks.size(); ++i) {
            if (paired && (i == boundary.out || i == boundary.in)) continue;
            auto slot = windowAttempts.first[i];
            if (!slot) continue;
            auto& d = decks[i];
            BlockTaps trace{d.rate, d.cursor};
            uint64_t tap = 0, low = std::numeric_limits<uint64_t>::max(), high = 0;
            uint32_t protectedTaps = 0;
            bool started = false, hasTap = false;
            for (; slot; slot = windowAttempts.entries[slot - 1].next) {
                auto& attempt = windowAttempts.entries[slot - 1];
                if (!coversPair(d, attempt.window, currentTap(d))) continue;
                if (!started) {
                    hasTap = nextBlockTap(d, trace, frames, tap);
                    started = true;
                }
                // Each accepted window preserves the preceding playable prefix.
                // Keep its first missing pair pending: the next window can only
                // extend the prefix, never rewind the shared block trajectory.
                while (hasTap && coversPair(d, d.window, tap)) {
                    low = std::min(low, tap);
                    high = std::max(high, tap);
                    ++protectedTaps;
                    hasTap = nextBlockTap(d, trace, frames, tap);
                }
                const bool applied = coversPrefix(d, attempt.window, low, high, protectedTaps, frames);
                if (applied) {
                    d.window = attempt.window;
                    attempt.decision = WindowResult::Applied;
                }
            }
        }
        // Resolve per deck, but write each result exactly once in FIFO order.
        for (uint32_t i = 0; i < windowAttempts.count; ++i) {
            const auto& attempt = windowAttempts.entries[i];
            *attempt.result = attempt.decision;
        }
        windowAttempts.first = {};
        windowAttempts.last = {};
        windowAttempts.count = 0;
    }
    void apply(const Envelope& envelope, const SignedWetScope* wet) noexcept {
        const auto& c = envelope.command;
        const auto originalTraversal = decks[0].traversalRevision;
        if (envelope.kind == EnvelopeKind::StemBind || envelope.kind == EnvelopeKind::StemGain ||
            envelope.kind == EnvelopeKind::StemRetire || envelope.kind == EnvelopeKind::StemWindow) {
            applyStem(envelope);
        } else if (envelope.kind == EnvelopeKind::Mixer) {
            applyMixer(envelope, wet);
        } else if (envelope.kind == EnvelopeKind::EntrancePlay) {
            bool eligible = !schedule && mixerEpoch == envelope.entrance.epoch;
            for (uint32_t i = 0; i < 2; ++i) {
                const auto& d = decks[i];
                const MasterSlotKey current{d.source.identity, d.generation, d.traversalRevision};
                eligible = eligible && current == envelope.entrance.slots[i] && d.playing == (i != c.deck) &&
                    !d.scratching && d.cueReturnFrame < 0 && !d.atEnd && d.residentAt(d.cursor);
            }
            if (eligible) {
                naturalCut = {};
                apply(c, nullptr, nullptr);
            } else reject(); // Advance the consumed frontier, never the applied Play receipt.
        } else if(envelope.kind==EnvelopeKind::NaturalHandoff) {
            const auto& cut=envelope.cut;
            if (cut.gate->live(cut.token) && naturalPair(cut) && decks[cut.out].playing &&
                decks[cut.out].rate.value>0 && decks[cut.out].cursor<decks[cut.out].source.frames) naturalCut=cut;
        } else if(envelope.kind==EnvelopeKind::Crossfade) {
            const auto out=c.deck,in=envelope.clip;
            if(decks[out].generation==c.generation && decks[in].generation==c.gesture) {
                if(!envelope.frame) {decks[in].playing=false;boundary={};}
                else {
                    auto& a=decks[out];auto& b=decks[in];
                    // Ordinary listening speed changes wall-clock pace, not source
                    // coordinates: the fade spans output frames and ends at EOF.
                    const double ar=a.rate.target>0?a.rate.target:1,br=b.rate.target>0?b.rate.target:1;
                    const auto remaining=static_cast<uint64_t>(std::ceil((a.source.frames-a.cursor)*outputRate/(a.source.sourceRate*ar)));
                    const auto incoming=static_cast<uint64_t>(std::floor(b.source.frames*double(outputRate)/(b.source.sourceRate*br)/2));
                    const auto length=std::min({envelope.frame,remaining,incoming});
                    if(length && !b.playing && b.cursor==0 && !a.scratching && !b.scratching) {
                        boundary={out,in,c.generation,c.gesture,length,0,a.source.frames-double(length)*ar*a.source.sourceRate/outputRate,false};
                    }
                }
            }
        } else if (envelope.kind == EnvelopeKind::ScheduleInstall) {
            for (uint32_t deck = 0; deck < decks.size(); ++deck) windowAttempts.supersede(deck);
            boundary={};
            naturalCut={};
            schedule = envelope.schedule; globalFrame = envelope.frame; schedulePlaying = false; span = 0;
            bindings = {}; decks = {};
            if (!schedule) for (std::size_t i = 0; i < decks.size(); ++i)
                decks[i].generation = envelope.retiredGenerations[i];
            if(hasPendingTempo)tempoTerminal=std::max(tempoTerminal,pendingTempo.tempoTag);
            hasPendingTempo=false;tempoGenerations={};tempoInstances={};tempoSourceBpms={};
            if(schedule) span=static_cast<std::size_t>(std::upper_bound(schedule->spans.begin(),schedule->spans.end(),globalFrame,[](uint64_t f,const Schedule::Span& s){return f<s.end;})-schedule->spans.begin());
        } else if(envelope.kind==EnvelopeKind::TempoUnchanged) {
            if(schedule && schedule->revision==c.generation && envelope.tempoTag==latestTempo.load(std::memory_order_acquire)) {
                for(const auto& clip:schedule->clips)if(clip.instance==c.source.identity && globalFrame>=clip.start && globalFrame<clip.end) {
                    const auto& law=clip.tempo;
                    const bool constant=clip.tempoHistory.empty() || globalFrame>=clip.mapFrame;
                    if(constant && (!law.preserve ? c.value==1 : (law.startBpm==law.endBpm || globalFrame>=law.end) && law.endBpm/law.sourceBpm==c.value)) {
                        tempoApplied=envelope.tempoTag;tempoGenerations[clip.slot]=envelope.tempoTag;
                        tempoInstances[clip.slot]=clip.instance;tempoSourceBpms[clip.slot]=envelope.sync.incomingBpm;
                    }
                }
            }
            tempoTerminal=std::max(tempoTerminal,envelope.tempoTag);
        } else if(envelope.kind==EnvelopeKind::TempoHandoff) {
            if(hasPendingTempo)tempoTerminal=std::max(tempoTerminal,pendingTempo.tempoTag);
            pendingTempo=envelope;hasPendingTempo=true;
        } else if (envelope.kind == EnvelopeKind::ScheduleBind) {
            if (schedule && schedule->revision == c.generation) {
                const auto& clip = schedule->clips[envelope.clip];
                bindings[clip.slot][schedule->banks[envelope.clip]] = {clip.instance, envelope.window};
            }
        } else if (envelope.kind == EnvelopeKind::Scratch) {
            auto* d = active(c.source.identity);
            if (!d || !schedule || schedule->revision!=c.generation) { reject(); }
            else if(c.operation==Operation::BeginScratch) {
                bool master=false;for(const auto& peer:decks)if(peer.link.reference==d->source.identity && peer.syncState!=0 && peer.syncState!=5)master=true;
                if(master || d->scratching || !d->residentNow) {reject();consumedStructuralSequence=c.sequence;return;}
                d->savedPlaying=schedulePlaying; d->savedRate=d->rate.target;
                d->performance=true; d->scratching=true; d->gesture=c.gesture;
                d->rate=Ramp{}; d->rate.value=d->rate.target=0;
                d->moveSequence=c.sequence; d->moveEvent=envelope.eventNanos;
                d->moveApplied=callbackNanos; d->moveFrame=renderedFrames;
                d->moveAge=callbackNanos>envelope.eventNanos?std::min<uint64_t>(outputRate,(callbackNanos-envelope.eventNanos)*outputRate/1000000000):0;
                d->targetCursor=-1; d->boundary=0;
                if(d->link.reference)d->syncState=3;
                receipt(envelope.eventNanos,c.sequence);
            } else if(d->scratching && d->gesture==c.gesture) {
                // A terminal never depends on a conflated move being consumed.
                d->scratching=false; d->gesture=0; d->rate.set(d->savedRate);d->fadeUp=64;
                if(d->link.reference && d->savedPlaying && schedulePlaying) {d->syncState=4;d->boundary=0;}
                else if(!d->savedPlaying) {d->rate.value=d->rate.target=d->savedRate;d->rate.remaining=0;}
                receipt(envelope.eventNanos,c.sequence);
            }
        } else if (envelope.kind == EnvelopeKind::Sync) {
            if(auto* d=active(envelope.sync.incoming)) {
                auto* ref=active(envelope.sync.reference);
                bool master=false;for(const auto& peer:decks)if(peer.link.reference==d->source.identity && peer.syncState!=0 && peer.syncState!=5)master=true;
                if(envelope.sync.beats && (!ref || ref->scratching || d->scratching || master || ref->syncState==1 || ref->syncState==4 || ref->rate.remaining))reject();
                else {d->link=envelope.sync.beats?envelope.sync:LiveSync{}; d->boundary=0;d->targetCursor=-1;d->syncState=d->link.beats?1:0;}
            }
        } else if (envelope.kind == EnvelopeKind::ScheduleTransport) {
            if (schedule && schedule->revision == c.generation) {
                if((c.gesture==2 || c.gesture==3) && hasPendingTempo){tempoTerminal=std::max(tempoTerminal,pendingTempo.tempoTag);hasPendingTempo=false;}
                if (c.gesture == 3) { globalFrame = envelope.frame; span = static_cast<std::size_t>(std::upper_bound(schedule->spans.begin(),schedule->spans.end(),globalFrame,[](uint64_t f,const Schedule::Span& s){return f<s.end;})-schedule->spans.begin()); schedulePlaying = false;decks={}; }
                else if(c.gesture==7) masterGain.set(c.value);
                else schedulePlaying = c.gesture == 1 && globalFrame < schedule->duration;
                if(c.gesture==2)for(auto& d:decks) {
                    if(d.scratching){d.scratching=false;d.gesture=0;d.rate.value=d.rate.target=d.savedRate;d.rate.remaining=0;}
                    d.link={};d.syncState=0;d.boundary=0;d.targetCursor=-1;
                }
            }
        } else if (envelope.kind == EnvelopeKind::Command) {
            if (naturalCut.gate && (c.deck==naturalCut.out || c.deck==naturalCut.in) && c.generation==decks[c.deck].generation &&
                (c.operation==Operation::Pause || c.operation==Operation::PauseRestorePace ||
                 c.operation==Operation::Play || c.operation==Operation::Seek)) naturalCut={};
            if (c.operation == Operation::Assign) windowAttempts.supersede(c.deck);
            if (envelope.windowResult && c.operation == Operation::HotCueJump) {
                auto& deck = decks[c.deck];
                *envelope.windowResult = WindowResult::Refused;
                if (deck.paged && deck.generation == c.generation &&
                    deck.source.identity == c.expectedIdentity &&
                    deck.traversalRevision == envelope.frame && deck.playing == envelope.hotCuePlaying) {
                    const auto incumbent = deck.window;
                    deck.window = envelope.window;
                    apply(c, nullptr, nullptr);
                    if (deck.dj.result == PerformanceResult::Applied) {
                        windowAttempts.supersede(c.deck);
                        *envelope.windowResult = WindowResult::Applied;
                    } else deck.window = incumbent;
                } else {
                    if (deck.generation == c.generation && deck.source.identity == c.expectedIdentity) {
                        deck.dj.sequence = c.sequence;
                        deck.dj.result = PerformanceResult::Refused;
                    }
                    reject();
                }
            } else apply(c, envelope.windowResult ? &envelope.window : nullptr, envelope.windowResult);
            if(boundaryCurrent() && (c.deck==boundary.out || c.deck==boundary.in)) {
                if(c.operation==Operation::Pause || c.operation==Operation::PauseRestorePace) {decks[boundary.out].playing=false;decks[boundary.in].playing=false;}
                if(c.operation==Operation::Play) {
                    auto& a=decks[boundary.out];auto& b=decks[boundary.in];
                    a.playing=a.cursor<a.source.frames;b.playing=boundary.begun && b.cursor<b.source.frames;
                }
            }
        } else {
            auto& d = decks[c.deck];
            if (envelope.kind == EnvelopeKind::AssignPaged) {
                windowAttempts.supersede(c.deck);
                d = Deck{}; d.source = c.source; d.generation = c.generation;
                d.assignmentSequence = d.traversalRevision = c.sequence;
                d.paged = true; d.window = envelope.window;
                d.signedPerformance = envelope.signedPerformance;
                d.rate.value = d.rate.target = d.listening = c.value; d.rate.remaining = 0;
            } else if (envelope.kind == EnvelopeKind::Window) {
                if (envelope.windowResult) {
                    const bool eligible = d.paged && d.generation == c.generation && d.source.frames;
                    windowAttempts.add(c.deck, envelope.window, envelope.windowResult, eligible,
                                       eligible && coversPair(d, envelope.window, currentTap(d)));
                } else {
                    windowAttempts.supersede(c.deck);
                    d.window = envelope.window;
                }
            } else if (envelope.kind == EnvelopeKind::WindowRate) {
                // Pages and pace change in this one block. Generation is fenced
                // by the producer; a scratch admitted later in FIFO order owns
                // rate afterwards. Not a traversal: cursor/EOF evidence remain.
                if (d.generation == c.generation && !d.scratching) {
                    windowAttempts.supersede(c.deck);
                    if (envelope.frame) d.source.frames = envelope.frame;
                    const auto previous = d.rate.value;
                    d.window = envelope.window;
                    d.rateRampPolicy = RateRampPolicy::Varispeed;
                    d.rate.value = d.rate.target = d.listening = c.value; d.rate.remaining = 0;
                    retimeBoundary(c.deck, previous);
                } else refused.fetch_add(1, std::memory_order_relaxed);
            } else {
                windowAttempts.supersede(c.deck);
                d = Deck{}; d.generation = c.generation;
            }
            appliedSequence = std::max(appliedSequence, c.sequence);
        }
        // Do this per command, not per block: an away-and-back rate change,
        // same-frame seek or A/B/A assignment cannot revive a borrowed member.
        const auto& original = decks[0];
        if (stemCorrection.nonzero() && (!original.playing || original.traversalRevision != originalTraversal || !stemUnitClock()))
            stemCorrection = {};
        if ((stem.window.count || stem.rolling) && !stemReceipt.revoked) {
            if (!stemEligible(stem.key)) {
                // Peer admission can revoke coverage without changing deck 0's
                // clock. Smooth only that case, using the last applied correction.
                if (stem.window.count && original.traversalRevision == stem.traversal && stemClockMatches(stem.key) &&
                    stemCorrection.nonzero() && std::isfinite(stemCorrection.left) && std::isfinite(stemCorrection.right))
                    stemCorrection.remaining = stemRampFrames;
                else stemCorrection = {};
                stem.window = {};
                if (stem.rolling) stemReceipt.revoked = true;
            } else if (original.traversalRevision != stem.traversal) {
                stem.window = {};
                if (stem.rolling) {
                    stem.traversal = original.traversalRevision;
                    stem.wetFrames = 0;
                }
            }
        }
        consumedStructuralSequence = c.sequence;
    }
    bool enqueue(const Envelope& envelope, const ProducerDeck& next) noexcept {
        const auto position = head.load(std::memory_order_relaxed);
        if (position - tail.load(std::memory_order_acquire) >= queueCapacity) return reject();
        queue[position % queueCapacity] = envelope;
#ifdef SOUNDQ_TRANSPORT_TEST_BARRIERS
        if (envelope.kind == EnvelopeKind::Mixer) test::barrier(5); // Staged, not published.
#endif
#ifdef SQ_DEVICE_SIGNED_TEST_HOOKS
        const auto operation = envelope.command.operation;
        if (operation == Operation::BeginScratchHeld || operation == Operation::PauseRestorePace)
            test::beforeSignedCommandPublish(); // staged bytes, still invisible to callback
#endif
        head.store(position + 1, std::memory_order_release);
        producerDecks[envelope.command.deck] = next;
        admittedSequence = envelope.command.sequence;
        return true;
    }
    Deck* active(uint64_t id) noexcept {
        if(!schedule)return nullptr;
        for(auto& d:decks)if(d.source.identity==id && d.scheduledClip && globalFrame>=d.scheduledClip->start && globalFrame<d.scheduledClip->end)return &d;
        return nullptr;
    }
    const ScheduleClip* clip(uint64_t id)const noexcept {
        for(const auto& d:decks)if(d.source.identity==id)return d.scheduledClip;
        return nullptr;
    }
    void receipt(uint64_t event,uint64_t seq) noexcept {
        latency[latencyCount++%latency.size()]={event,callbackNanos,seq};
        lastGestureEventNanos=event;lastGestureAppliedFrame=renderedFrames;
    }
    bool planBoundary(Deck& d,const ScheduleClip& c) noexcept {
        auto* ref=active(d.link.reference);const auto* rc=clip(d.link.reference);
        if(!ref || !rc || ref->scratching || ref->rate.target<=0 || ref->rate.remaining) return false;
        const double speed=ref->rate.target*d.link.referenceBpm/d.link.incomingBpm;
        if(speed<.25 || speed>4)return false;
        const double rp=rc->sourceRate*60./d.link.referenceBpm;
        const double ip=c.sourceRate*60./d.link.incomingBpm;
        const double referencePhase=(ref->sampleCursor-d.link.referenceAnchorMs*rc->sourceRate/1000.)/rp;
        const double incomingPhase=(d.sampleCursor-d.link.incomingAnchorMs*c.sourceRate/1000.)/ip;
        // Before the scheduled jump publish the actual phase residual, not an
        // assumed zero. The grouped residual is relative to explicit origins.
        d.phaseError=std::remainder(incomingPhase-referencePhase,static_cast<double>(d.link.beats))*60.*outputRate/(d.link.referenceBpm*ref->rate.target);
        const double ro=(d.link.beats==1?d.link.referenceAnchorMs:d.link.referenceOriginMs)*rc->sourceRate/1000.;
        const double io=(d.link.beats==1?d.link.incomingAnchorMs:d.link.incomingOriginMs)*c.sourceRate/1000.;
        const double step=ref->rate.target*rc->sourceRate/outputRate;
        const auto lead=std::max<uint64_t>(256,outputRate/10); // 100ms off-callback preparation lead.
        const double period=rp*d.link.beats;
        const double k=std::ceil((ref->sampleCursor+lead*step-ro)/period);
        const double rtarget=ro+k*period;
        const auto delta=static_cast<uint64_t>(std::ceil((rtarget-ref->sampleCursor)/step));
        if(delta>c.end-globalFrame || globalFrame+delta>=c.end || globalFrame+delta>=rc->end)return false;
        // Choose a legal incoming group nearest its forward continuation. No wrap.
        const double future=d.cursor+delta*speed*c.sourceRate/outputRate;
        const double first=std::ceil((c.trimIn-io)/(ip*d.link.beats));
        const double last=std::floor((std::nextafter(c.trimOut,c.trimIn)-io)/(ip*d.link.beats));
        if(first>last)return false;
        const double ik=std::clamp(std::round((future-io)/(ip*d.link.beats)),first,last);
        d.boundary=globalFrame+delta;
        // Subframe boundary correction keeps both pulse trains within one output frame.
        d.targetCursor=io+ik*ip*d.link.beats+(delta*step-(rtarget-ref->sampleCursor))*speed*c.sourceRate/(ref->rate.target*rc->sourceRate);
        d.lockRate=speed;
        return d.targetCursor>=c.trimIn && d.targetCursor<c.trimOut;
    }
    void consumeTempo() noexcept {
        if(!hasPendingTempo)return;
        const auto& p=pendingTempo;
        if(p.tempoTag!=latestTempo.load(std::memory_order_acquire) || !schedule || p.schedule->revision!=schedule->revision || globalFrame>p.frame) {
            tempoTerminal=std::max(tempoTerminal,p.tempoTag);hasPendingTempo=false;return;
        }
        if(globalFrame!=p.frame)return;
        schedule=p.schedule;
        for(size_t i=0;i<schedule->clips.size();++i){const auto& c=schedule->clips[i];if((p.changedMask&(1U<<c.slot)) && globalFrame>=c.start && globalFrame<c.end){bindings[c.slot][schedule->banks[i]]={c.instance,p.tempoWindows[c.slot]};tempoGenerations[c.slot]=p.tempoTag;tempoInstances[c.slot]=c.instance;}}
        for(auto& d:decks)if(d.scheduledClip){for(const auto& c:schedule->clips)if(c.instance==d.source.identity){d.scheduledClip=&c;break;}}
        span=static_cast<size_t>(std::upper_bound(schedule->spans.begin(),schedule->spans.end(),globalFrame,[](uint64_t f,const Schedule::Span& s){return f<s.end;})-schedule->spans.begin());
        tempoApplied=p.tempoTag;tempoTerminal=std::max(tempoTerminal,p.tempoTag);hasPendingTempo=false;
    }
    void scheduleSample(double& left, double& right, uint64_t outputFrame) noexcept {
        consumeTempo();
        masterGain.advance();
        for (auto& d : decks) d.playing = false;
        if (!schedule) return;
        while (span < schedule->spans.size() && globalFrame >= schedule->spans[span].end) ++span;
        // Establish the complete active set at this sample before consulting a
        // master. Slot order is not time order and must not add one-frame skew.
        if(span<schedule->spans.size())for(const auto ci:schedule->spans[span].clips) {
            if(ci<0)continue;
            const auto& c=schedule->clips[ci];auto& d=decks[c.slot];
            if(d.source.identity!=c.instance){d=Deck{};d.generation=schedule->revision;d.cursor=sourceAt(c,static_cast<double>(globalFrame),outputRate);}
            d.source={nullptr,c.sourceFrames,c.sourceRate,c.instance};d.scheduledClip=&c;
            const auto& b=bindings[c.slot][schedule->banks[ci]];d.paged=true;d.window=b.instance==c.instance?b.window:PcmWindow{};
            if(!d.performance)d.cursor=sourceAt(c,static_cast<double>(globalFrame),outputRate);
            d.sampleCursor=d.syncState==2?d.lockCursor+static_cast<double>(globalFrame-d.lockFrame)*d.lockRate*c.sourceRate/outputRate:d.cursor;
            const auto tap=static_cast<uint64_t>(std::clamp(d.sampleCursor,0.,static_cast<double>(c.sourceFrames-1)));
            d.residentNow=d.sampleCursor>=c.trimIn && d.sampleCursor<c.trimOut && d.tap(tap) && d.tap(std::min(tap+1,c.sourceFrames-1));
        }
        if (span < schedule->spans.size()) for (const auto ci : schedule->spans[span].clips) {
            if (ci < 0) continue;
            const auto& c = schedule->clips[ci];
            auto& d = decks[c.slot];
            const auto& binding = bindings[c.slot][schedule->banks[ci]];
            if (d.source.identity != c.instance) { d = Deck{}; d.generation = schedule->revision;d.cursor=sourceAt(c,static_cast<double>(globalFrame),outputRate); }
            d.source = {nullptr,c.sourceFrames,c.sourceRate,c.instance}; d.paged = true;
            d.scheduledClip=&c;
            d.window = binding.instance == c.instance ? binding.window : PcmWindow{};
            d.nominal = std::min(c.trimOut,sourceAt(c,static_cast<double>(globalFrame),outputRate));
            if(!d.performance)d.cursor=d.nominal;
            d.playing = schedulePlaying || d.scratching;
            if(c.tempo.preserve) {
                d.rate.value=d.rate.target=tempoRate(c,static_cast<double>(globalFrame));d.rate.remaining=0;
                const double position=preparedAt(c,globalFrame,outputRate);
                const auto index=static_cast<uint64_t>(position), last=preparedExtent(c,outputRate)-1;
                const auto* a=d.tap(index);const auto* b=d.tap(std::min(index+1,last));
                d.residentNow=a && b;
                if(d.playing && a && b) {
                    const auto local=globalFrame-c.start;
                    double shape=1;
                    if(c.fadeIn && local<c.fadeIn)shape=static_cast<double>(local)/c.fadeIn;
                    if(c.fadeOut && c.end-globalFrame<c.fadeOut)shape=std::min(shape,static_cast<double>(c.end-globalFrame)/c.fadeOut);
                    const double gain=masterGain.value*c.gain*std::sin(shape*1.57079632679489661923), f=position-index;
                    left+=gain*(a[0]*(1-f)+b[0]*f);right+=gain*(a[1]*(1-f)+b[1]*f);
                }
                d.cursor=d.nominal=std::min(c.trimOut,sourceAt(c,static_cast<double>(globalFrame+(schedulePlaying?1:0)),outputRate));
                d.rate.value=d.rate.target=tempoRate(c,static_cast<double>(globalFrame+(schedulePlaying?1:0)));
                continue;
            }
            if(d.scratching && outputFrame-d.moveFrame+d.moveAge>=uint64_t{outputRate}*40/1000-std::min<uint32_t>(128,outputRate*40/1000) && d.rate.target!=0)d.rate.set(0);
            d.rate.advance();
            if((d.syncState==1 || d.syncState==4) && schedulePlaying && !d.boundary) {
                if(!planBoundary(d,c)){d.syncState=5;d.targetCursor=-1;d.rate.value=d.rate.target=0;d.rate.remaining=0;d.performance=true;}
            }
            if((d.syncState==1 || d.syncState==4) && d.boundary && globalFrame>=d.boundary) {
                const auto* a=d.tap(static_cast<uint64_t>(d.targetCursor));
                const auto* b=d.tap(std::min(static_cast<uint64_t>(d.targetCursor)+1,c.sourceFrames-1));
                const auto* ref=active(d.link.reference);
                if(a && b && ref && ref->residentNow && !ref->scratching) {
                    d.cursor=d.targetCursor; d.rate.value=d.rate.target=d.lockRate;d.rate.remaining=0;
                    d.performance=true;d.lockFrame=globalFrame;d.lockCursor=d.cursor;d.syncState=2;d.fadeUp=64;d.targetCursor=-1;
                } else {++syncReschedules;d.boundary=0;d.targetCursor=-1;if(!planBoundary(d,c)){d.syncState=5;d.rate.value=d.rate.target=0;d.rate.remaining=0;d.performance=true;}}
            }
            if(d.syncState==2) {
                if(!active(d.link.reference)) {d.syncState=5;d.targetCursor=-1;d.rate.value=d.rate.target=0;d.rate.remaining=0;}
                else if(!active(d.link.reference)->residentNow){d.syncState=4;d.boundary=0;d.targetCursor=-1;}
                else {
                    d.cursor=d.lockCursor+static_cast<double>(globalFrame-d.lockFrame)*d.lockRate*c.sourceRate/outputRate;
                    const auto* ref=active(d.link.reference);const auto* rc=ref->scheduledClip;
                    const double ro=(d.link.beats==1?d.link.referenceAnchorMs:d.link.referenceOriginMs)*rc->sourceRate/1000.;
                    const double io=(d.link.beats==1?d.link.incomingAnchorMs:d.link.incomingOriginMs)*c.sourceRate/1000.;
                    const double rb=(ref->sampleCursor-ro)/rc->sourceRate*d.link.referenceBpm/60.;
                    const double ib=(d.cursor-io)/c.sourceRate*d.link.incomingBpm/60.;
                    d.phaseError=std::remainder(ib-rb,static_cast<double>(d.link.beats))*60.*outputRate/(d.link.referenceBpm*ref->rate.target);
                }
            }
            if (!d.playing) continue;
            const double position=d.cursor;
            if(d.syncState==2 && (position<c.trimIn || position>=c.trimOut)){d.syncState=5;d.cursor=std::clamp(d.cursor,c.trimIn,c.trimOut);}
            const bool audible=position>=c.trimIn && position<c.trimOut && d.rate.value!=0 && !(position==c.trimIn && d.rate.value<0);
            if(!audible) {
                if(d.performance && d.rate.value<0)d.cursor=std::clamp(d.cursor+d.rate.value*c.sourceRate/outputRate,c.trimIn,c.trimOut);
                continue;
            }
            const auto index = static_cast<uint64_t>(d.cursor);
            const auto next = std::min(index+1,c.sourceFrames-1);
            const auto* a = d.tap(index); const auto* b = d.tap(next);
            const bool resident=a && b;
            if(!resident) {++d.missingPcmFrames;if(d.syncState==2){d.syncState=4;d.boundary=0;d.targetCursor=-1;}}
            const auto local = globalFrame-c.start;
            double shape = 1;
            if (c.fadeIn && local < c.fadeIn) shape = static_cast<double>(local)/c.fadeIn;
            if (c.fadeOut && c.end-globalFrame < c.fadeOut) shape = std::min(shape,static_cast<double>(c.end-globalFrame)/c.fadeOut);
            double transition=1;
            if((d.syncState==1 || d.syncState==4) && d.boundary>globalFrame && d.boundary-globalFrame<=64)transition=static_cast<double>(d.boundary-globalFrame)/64;
            if(d.fadeUp){transition*=static_cast<double>(64-d.fadeUp)/64;--d.fadeUp;}
            const auto gain = masterGain.value * c.gain * std::sin(shape*1.57079632679489661923)*transition*(d.scratching?std::min(1.,std::abs(d.rate.value)):1.);
            const auto fraction = d.cursor-index;
            if(resident) {left += gain*(a[0]*(1-fraction)+b[0]*fraction);right += gain*(a[1]*(1-fraction)+b[1]*fraction);}
            if(d.performance) d.cursor=std::clamp(d.cursor+d.rate.value*c.sourceRate/outputRate,c.trimIn,c.trimOut);
            else d.cursor=std::min(c.trimOut,c.trimIn+static_cast<double>(globalFrame+1-c.start)*c.sourceRate/outputRate);
            d.nominal=std::min(c.trimOut,c.trimIn+static_cast<double>(globalFrame+1-c.start)*c.sourceRate/outputRate);
        }
        if (schedulePlaying && ++globalFrame >= schedule->duration) { schedulePlaying = false; for(auto& d:decks)d.playing=false; }
        for(auto& d:decks)if(d.source.identity) {const auto* c=d.scheduledClip;if(!c || globalFrame>=c->end){d.playing=false;d.scratching=false;d.gesture=0;d.link={};d.syncState=0;d.targetCursor=-1;d.boundary=0;}}
    }
    bool preparedBlock(uint32_t frames) noexcept {
        if(!schedule || !schedulePlaying)return true;
        if(!schedule->hasPreservedTempo && !hasPendingTempo)return true;
        size_t at=span;
        const uint64_t duration=hasPendingTempo && pendingTempo.tempoTag==latestTempo.load(std::memory_order_acquire)?std::max(schedule->duration,pendingTempo.schedule->duration):schedule->duration;
        for(uint32_t n=0;n<frames && globalFrame+n<duration;++n) {
            const uint64_t frame=globalFrame+n;
            const bool next=hasPendingTempo && pendingTempo.tempoTag==latestTempo.load(std::memory_order_acquire) && frame>=pendingTempo.frame && globalFrame<=pendingTempo.frame;
            const auto* graph=next?pendingTempo.schedule:schedule;
            if(next)at=static_cast<size_t>(std::upper_bound(graph->spans.begin(),graph->spans.end(),frame,[](uint64_t f,const Schedule::Span& s){return f<s.end;})-graph->spans.begin());
            else while(at<graph->spans.size() && frame>=graph->spans[at].end)++at;
            if(at==graph->spans.size())break;
            for(auto ci:graph->spans[at].clips)if(ci>=0) {
                const auto& c=graph->clips[ci];
                Binding b=bindings[c.slot][graph->banks[ci]];
                if(next && (pendingTempo.changedMask&(1U<<c.slot)) && pendingTempo.frame>=c.start && pendingTempo.frame<c.end)b={c.instance,pendingTempo.tempoWindows[c.slot]};
                // Raw performance keeps legacy independent residency semantics.
                // Its signed cursor/ramp can diverge from nominal global time and
                // is not a member of a preserved shared pulse.
                if(!c.tempo.preserve && decks[c.slot].source.identity==c.instance && decks[c.slot].performance)continue;
                double cursor=c.tempo.preserve?preparedAt(c,frame,outputRate):sourceAt(c,frame,outputRate);
                const auto extent=c.tempo.preserve?preparedExtent(c,outputRate):c.sourceFrames;
                const auto tap=static_cast<uint64_t>(std::clamp(cursor,0.,static_cast<double>(extent-1)));
                auto has=[&](uint64_t x){if(b.instance!=c.instance)return false;for(unsigned j=0;j<b.window.count;++j){const auto& p=b.window.pages[j];if(x>=p.firstFrame && x-p.firstFrame<p.frames)return true;}return false;};
                if(!has(tap) || !has(std::min(tap+1,extent-1))) {
                    decks[c.slot].missingPcmFrames+=frames;return false;
                }
            }
        }
        return true;
    }
    void applyMoves() noexcept {
        for (std::size_t i = 0; i < 4; ++i) {
            auto& d = decks[i];
            if (!d.scratching) continue; // Do not acknowledge pre-Begin payloads.
            std::array<uint64_t, 5> data{};
            if (!moves[i].load(data) || data[0] != d.generation || data[1] != d.gesture ||
                data[2] <= d.moveSequence) continue;
            d.rate.set(number(data[4])); d.moveSequence = data[2];
            if (d.heldScratch) {
                // Preserve the ordinary 40-ms stop for the first/untimed
                // move. A measured slow cadence may need one longer interval
                // to reach the next adjacent detent without falling silent.
                // The margin covers modest packet jitter, never an unbounded
                // coast, and the watchdog still consumes rendered frames only.
                const auto event = data[3];
                const auto gap = d.heldMoveEvent && event > d.heldMoveEvent ? event - d.heldMoveEvent : 0;
                // Match the FLX4 velocity estimator's measured range; past
                // 58 ms clamp the grace rather than dropping back to 40 ms.
                // The 70-ms ceiling also matches the host-side hard stop.
                const auto nanos = gap <= 64'000'000
                    ? std::clamp<uint64_t>(gap + 12'000'000, 40'000'000, 70'000'000) : 40'000'000;
                d.heldMoveRunFrames = std::max<uint64_t>(motionRampFrames,
                    uint64_t{outputRate} * nanos / 1'000'000'000) - motionRampFrames;
                d.heldMoveEvent = event;
                d.moveFrame = renderedFrames;
            }
            if(schedule){d.moveEvent=data[3];d.moveApplied=callbackNanos;d.moveFrame=renderedFrames;d.moveAge=callbackNanos>data[3]?std::min<uint64_t>(outputRate,(callbackNanos-data[3])*outputRate/1000000000):0;receipt(data[3],data[2]);consumedMoves[i].store(data[2]);}
            appliedSequence = std::max(appliedSequence, data[2]);
            if (data[2] > lastGestureSequence) {
                lastGestureSequence = data[2];
                lastGestureEventNanos = data[3]; lastGestureAppliedFrame = renderedFrames;
            }
        }
    }
};

Engine::Engine(uint32_t outputRate) {
    if (outputRate == 0) throw std::invalid_argument("outputRate must be nonzero");
    impl_ = std::make_unique<Impl>(outputRate);
}
Engine::~Engine() = default;

bool Engine::startEntrance(uint64_t sequence, uint64_t epoch, uint32_t incoming,
                           const std::array<MasterSlotKey, 2>& slots) noexcept {
    auto& p = *impl_;
    if (p.producerSchedule || incoming >= 2 || !epoch || sequence <= p.admittedSequence) return p.reject();
    for (uint32_t i = 0; i < 2; ++i) {
        const auto& d = p.producerDecks[i];
        const auto& key = slots[i];
        if (!d.signedPerformance || d.gesture || key.identity != d.identity || key.generation != d.generation ||
            !key.traversalRevision || key.traversalRevision >= sequence) return p.reject();
    }
    Envelope e;
    e.kind = EnvelopeKind::EntrancePlay;
    e.command = {Operation::Play, incoming, sequence, slots[incoming].generation};
    e.entrance = {epoch, slots};
    return p.enqueue(e, p.producerDecks[incoming]);
}

bool Engine::submit(const Command& c) noexcept {
    return submitCommand(c, nullptr, nullptr);
}
bool Engine::submitCueWithWindow(const Command& c, const PcmWindow& window, WindowResult& result) noexcept {
    return c.operation == Operation::CuePress ? submitCommand(c, &window, &result) : impl_->reject();
}
bool Engine::submitLoopWithWindow(const Command& c, const PcmWindow& window, WindowResult& result) noexcept {
    return c.operation == Operation::LoopRange ? submitCommand(c, &window, &result) : impl_->reject();
}
bool Engine::submitCommand(const Command& c, const PcmWindow* window, WindowResult* result) noexcept {
    auto& p = *impl_;
    if (p.producerSchedule || c.deck >= 4 || c.sequence == 0 || c.sequence <= p.admittedSequence || c.generation == 0 ||
        static_cast<uint32_t>(c.operation) > static_cast<uint32_t>(Operation::CueRelease) ||
        !std::isfinite(c.value) || !std::isfinite(c.rangeEnd) ||
        (c.operation != Operation::LoopRange && c.rangeEnd != 0)) return p.reject();
    if ((c.operation == Operation::SetRate && (c.value < -8 || c.value > 8)) ||
        (c.operation == Operation::SetGain && (c.value < 0 || c.value > 8)) ||
        ((c.operation == Operation::PauseRestorePace || c.operation == Operation::ReturnResidentPace) &&
         (c.value < minListeningSpeed || c.value > maxListeningSpeed))) return p.reject();
    if (c.operation == Operation::Assign &&
        (!c.source.samples || !validExtent(c.source.frames, c.source.sourceRate, c.source.identity))) return p.reject();
    auto next = p.producerDecks[c.deck];
    if (window && (!next.paged || !next.frames ||
                   !validWindow(*window, next.frames))) return p.reject();
    if (c.operation == Operation::Assign) {
        if (c.generation <= next.generation) return p.reject();
        next = ProducerDeck{}; next.generation = c.generation; next.frames = c.source.frames;
        next.identity = c.source.identity;
    } else {
        if (c.generation != next.generation || (next.frames == 0 && !next.paged)) return p.reject();
        if (isDjCommand(c.operation)) {
            const bool cue = c.operation == Operation::CuePress || c.operation == Operation::CueRelease;
            const bool keyed = cue || (c.operation == Operation::HotCueJump && c.gesture != 0);
            const bool validValue = c.operation == Operation::HotCueJump || cue ?
                c.value >= 0 && c.value < next.frames : c.operation == Operation::LoopRange ?
                c.value >= 0 && c.value < c.rangeEnd && c.rangeEnd <= next.frames : c.value == 0;
            // A queued grab might be refused behind a held CUE. Only the
            // callback can arbitrate its exact release against actual scratch.
            if (!next.signedPerformance || c.expectedIdentity != next.identity ||
                (next.gesture && c.operation != Operation::CueRelease) ||
                (keyed ? !c.gesture || c.gesture >= c.sequence : c.gesture != 0) || !validValue) return p.reject();
        }
        if (c.operation == Operation::Seek && (c.value < 0 || c.value > static_cast<double>(next.frames ? next.frames : (uint64_t{1} << 52))))
            return p.reject();
        if (c.operation == Operation::BeginScratch || c.operation == Operation::BeginScratchHeld) {
            if (c.gesture == 0 || c.gesture <= next.lastGesture || next.gesture != 0) return p.reject();
            next.gesture = c.gesture; next.lastGesture = c.gesture; next.moveSequence = c.sequence;
        } else if (c.operation == Operation::EndScratch || c.operation == Operation::CancelScratch) {
            if (next.gesture == 0 || c.gesture != next.gesture) return p.reject();
            next.gesture = 0;
        } else if (c.operation == Operation::PauseRestorePace) {
            if (c.gesture != next.gesture) return p.reject();
            next.gesture = 0;
        } else if (c.operation == Operation::ReturnResidentPace) {
            if (next.gesture || c.gesture || !next.paged || !next.frames) return p.reject();
        }
    }
    const auto head = p.head.load(std::memory_order_relaxed);
    if (head - p.tail.load(std::memory_order_acquire) >= queueCapacity) return p.reject();
    // Source validation is intentionally control-side and linear in source extent.
    // The caller still owns valid storage and immutable PCM for Engine lifetime.
    if (c.operation == Operation::Assign) {
        for (uint64_t sample = 0; sample < c.source.frames * 2; ++sample)
            if (!std::isfinite(c.source.samples[sample])) return p.reject();
    }
    Envelope envelope{EnvelopeKind::Command, c, {}};
    if (window) envelope.window = *window;
    envelope.windowResult = result;
    return p.enqueue(envelope, next);
}

bool Engine::submitHotCueWithWindow(const Command& c, const PcmWindow& window, WindowResult& result,
                                    uint64_t traversal, bool playing) noexcept {
    auto& p = *impl_;
    if (p.producerSchedule || c.operation != Operation::HotCueJump || c.deck >= 4 ||
        !traversal || c.sequence <= traversal || c.sequence <= p.admittedSequence || !c.generation ||
        !std::isfinite(c.value) || c.value < 0 || c.gesture) return p.reject();
    const auto& next = p.producerDecks[c.deck];
    if (!next.paged || !next.signedPerformance || next.gesture || c.generation != next.generation ||
        c.expectedIdentity != next.identity || c.value >= next.frames || !validWindow(window, next.frames))
        return p.reject();
    Envelope envelope{EnvelopeKind::Command, c, window, &result};
    envelope.frame = traversal;
    envelope.hotCuePlaying = playing;
    return p.enqueue(envelope, next);
}
bool Engine::assignPaged(uint32_t deck, uint64_t sequence, uint64_t generation,
                         const PagedSource& source, const PcmWindow& window) noexcept {
    auto& p = *impl_;
    if (p.producerSchedule || deck >= 4 || sequence == 0 || sequence <= p.admittedSequence || generation == 0 ||
        generation <= p.producerDecks[deck].generation ||
        (source.signedPerformance && (!source.frames || !p.outputRate)) ||
        !(source.frames ? validExtent(source.frames, source.sourceRate, source.identity) : source.sourceRate != 0 && source.identity != 0) ||
        !std::isfinite(source.speed) || source.speed < minListeningSpeed || source.speed > maxListeningSpeed ||
        !validWindow(window, source.frames)) return p.reject();
    Envelope envelope;
    envelope.kind = EnvelopeKind::AssignPaged;
    auto& c = envelope.command;
    c.deck = deck; c.sequence = sequence; c.generation = generation;
    c.source = {nullptr, source.frames, source.sourceRate, source.identity};
    c.value = source.speed;
    envelope.window = window;
    envelope.signedPerformance = source.signedPerformance;
    ProducerDeck next;
    next.generation = generation; next.frames = source.frames; next.paged = true;
    next.signedPerformance = source.signedPerformance; next.identity = source.identity;
    return p.enqueue(envelope, next);
}
bool Engine::publishWindow(uint32_t deck, uint64_t sequence, uint64_t generation,
                           const PcmWindow& window) noexcept {
    return enqueueWindow(deck, sequence, generation, window, nullptr);
}
bool Engine::publishCoveringWindow(uint32_t deck, uint64_t sequence, uint64_t generation,
                                  const PcmWindow& window, WindowResult& result) noexcept {
    return enqueueWindow(deck, sequence, generation, window, &result);
}
bool Engine::enqueueWindow(uint32_t deck, uint64_t sequence, uint64_t generation,
                           const PcmWindow& window, WindowResult* result) noexcept {
    auto& p = *impl_;
    if (p.producerSchedule || deck >= 4 || sequence == 0 || sequence <= p.admittedSequence || generation == 0)
        return p.reject();
    const auto& current = p.producerDecks[deck];
    if (generation != current.generation || !current.paged || (result && !current.frames) ||
        !validWindow(window, current.frames)) return p.reject();
    Envelope envelope;
    envelope.kind = EnvelopeKind::Window;
    envelope.command.deck = deck; envelope.command.sequence = sequence;
    envelope.command.generation = generation; envelope.window = window; envelope.windowResult = result;
    return p.enqueue(envelope, current);
}
bool Engine::publishWindowRate(uint32_t deck, uint64_t sequence, uint64_t generation,
                               const PcmWindow& window, double rate) noexcept {
    auto& p = *impl_;
    if (p.producerSchedule || deck >= 4 || sequence == 0 || sequence <= p.admittedSequence || generation == 0 ||
        !std::isfinite(rate) || rate < minListeningSpeed || rate > maxListeningSpeed)
        return p.reject();
    const auto& current = p.producerDecks[deck];
    if (generation != current.generation || !current.paged || current.gesture != 0 ||
        !validWindow(window, current.frames)) return p.reject();
    Envelope envelope;
    envelope.kind = EnvelopeKind::WindowRate;
    envelope.command.deck = deck; envelope.command.sequence = sequence;
    envelope.command.generation = generation; envelope.command.value = rate; envelope.window = window;
    return p.enqueue(envelope, current);
}
bool Engine::publishWindowEnd(uint32_t deck, uint64_t sequence, uint64_t generation,
                              const PcmWindow& window, uint64_t end, double speed) noexcept {
    auto& p = *impl_;
    if (p.producerSchedule || deck >= 4 || !sequence || sequence <= p.admittedSequence || !generation ||
        !end || end > (uint64_t{1} << 52) || !std::isfinite(speed) || speed < minListeningSpeed || speed > maxListeningSpeed)
        return p.reject();
    auto next = p.producerDecks[deck];
    if (generation != next.generation || !next.paged || next.gesture ||
        (next.frames && next.frames != end) || !validWindow(window,end)) return p.reject();
    Envelope e; e.kind=EnvelopeKind::WindowRate; e.command.deck=deck;
    e.command.sequence=sequence; e.command.generation=generation; e.command.value=speed;
    e.window=window; e.frame=end; next.frames=end;
    return p.enqueue(e,next);
}
bool Engine::unassign(uint32_t deck, uint64_t sequence, uint64_t generation) noexcept {
    auto& p = *impl_;
    if (p.producerSchedule || deck >= 4 || sequence == 0 || sequence <= p.admittedSequence || generation == 0)
        return p.reject();
    const auto& current = p.producerDecks[deck];
    if (generation != current.generation || (current.frames == 0 && !current.paged)) return p.reject();
    Envelope envelope;
    envelope.kind = EnvelopeKind::Unassign;
    envelope.command.deck = deck; envelope.command.sequence = sequence;
    envelope.command.generation = generation;
    ProducerDeck next;
    next.generation = generation;
    return p.enqueue(envelope, next);
}
bool Engine::setMixerFilter(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                            MixerAssignment assignment, double position) noexcept {
    auto& p = *impl_;
    const auto rate = mixer::ControlRate::fromHz(p.outputRate);
    const auto target = rate ? rate->filter(position) : std::nullopt;
    const MixerPair pair = deck == MixerDeck::A ? MixerPair{assignment, {}} : MixerPair{{}, assignment};
    return target ? p.enqueueMixer(sequence, epoch, deck, pair, *target) : p.reject();
}
bool Engine::setMixerEq(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                        MixerAssignment assignment, mixer::EqBand band, double db) noexcept {
    auto& p = *impl_;
    const auto rate = mixer::ControlRate::fromHz(p.outputRate);
    const auto target = rate ? rate->eq(band, db) : std::nullopt;
    const MixerPair pair = deck == MixerDeck::A ? MixerPair{assignment, {}} : MixerPair{{}, assignment};
    return target ? p.enqueueMixer(sequence, epoch, deck, pair, *target) : p.reject();
}
bool Engine::setMixerGain(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                          MixerAssignment assignment, double gain) noexcept {
    if (!std::isfinite(gain) || gain < 0 || gain > 2) return impl_->reject();
    const MixerPair pair = deck == MixerDeck::A ? MixerPair{assignment, {}} : MixerPair{{}, assignment};
    return impl_->enqueueMixer(sequence, epoch, deck, pair, GainTarget{gain});
}
bool Engine::setMixerFader(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                           MixerAssignment assignment, double gain) noexcept {
    auto& p = *impl_;
    const auto rate = mixer::ControlRate::fromHz(p.outputRate);
    const auto target = rate ? rate->fader(gain) : std::nullopt;
    const MixerPair pair = deck == MixerDeck::A ? MixerPair{assignment, {}} : MixerPair{{}, assignment};
    return target ? p.enqueueMixer(sequence, epoch, deck, pair, *target) : p.reject();
}
bool Engine::setMixerCrossfader(uint64_t sequence, uint64_t epoch, MixerPair pair, double position, bool entrance) noexcept {
    auto& p = *impl_;
    const auto rate = mixer::ControlRate::fromHz(p.outputRate);
    const auto target = rate ? rate->crossfader(position) : std::nullopt;
    return target ? p.enqueueMixer(sequence, epoch, MixerDeck::A, pair, *target, nullptr, entrance) : p.reject();
}
bool Engine::bypassMixerCrossfader(uint64_t sequence, uint64_t epoch, MixerPair pair) noexcept {
    auto& p = *impl_;
    const auto rate = mixer::ControlRate::fromHz(p.outputRate);
    return rate ? p.enqueueMixer(sequence, epoch, MixerDeck::A, pair, rate->crossfaderBypass()) : p.reject();
}
bool Engine::setMixerCue(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                         MixerAssignment assignment, bool enabled) noexcept {
    const MixerPair pair = deck == MixerDeck::A ? MixerPair{assignment, {}} : MixerPair{{}, assignment};
    return impl_->enqueueMixer(sequence, epoch, deck, pair, CueTarget{enabled});
}
bool Engine::setMixerCueBlend(uint64_t sequence, uint64_t epoch, MixerAssignment primary, double share) noexcept {
    if (!std::isfinite(share) || share < 0 || share > 1) return impl_->reject();
    return impl_->enqueueMixer(sequence, epoch, MixerDeck::A, {primary, {}}, CueBlendTarget{share});
}
bool Engine::bindSignedStemPage(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                               MixerAssignment assignment, uint64_t expected, const SignedStemPage& page,
                               WindowResult* result) noexcept {
    return enqueueSignedStemPage(sequence, epoch, deck, assignment, expected, page, false, result);
}
bool Engine::refillSignedStemPage(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                                 MixerAssignment assignment, uint64_t binding, const SignedStemPage& page,
                                 WindowResult& result) noexcept {
    if (!binding) return impl_->reject();
    return enqueueSignedStemPage(sequence, epoch, deck, assignment, binding, page, true, &result);
}
bool Engine::enqueueSignedStemPage(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                                   MixerAssignment assignment, uint64_t expected, const SignedStemPage& page,
                                   bool refill, WindowResult* result) noexcept {
    auto& p = *impl_;
    const auto slot = static_cast<uint32_t>(deck);
    if (slot >= 2 || !epoch || expected >= sequence || !page.traversal || page.traversal >= sequence ||
        sequence <= p.admittedSequence || p.producerSchedule ||
        p.producerDecks[slot].frames != page.sourceFrames ||
        !p.producerDecks[slot].signedPerformance ||
        !mixerMatches(assignment, p.producerDecks[slot].identity, p.producerDecks[slot].generation))
        return p.reject();
    for (size_t channel = 0; channel < page.samples.size(); ++channel) {
        const auto* pcm = page.samples[channel];
        // Reuse the existing off-callback geometry, pointer and finite PCM checks.
        const PcmWindow window{{PcmPage{pcm, page.firstFrame, page.frames}}, 1};
        if (!validWindow(window, page.sourceFrames)) return p.reject();
        for (size_t peer = 0; peer < channel; ++peer) {
            const auto a = reinterpret_cast<std::uintptr_t>(pcm);
            const auto b = reinterpret_cast<std::uintptr_t>(page.samples[peer]);
            if (std::max(a, b) - std::min(a, b) < uint64_t{page.frames} * 2 * sizeof(float))
                return p.reject();
        }
    }
    return p.enqueueSignedStems(sequence, epoch, deck, assignment, SignedStemBind{expected, page, refill}, result);
}
bool Engine::setSignedStemGain(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                              MixerAssignment assignment, uint64_t binding,
                              SignedStemChannel channel, double gain, WindowResult* result) noexcept {
    auto& p = *impl_;
    const auto index = static_cast<uint32_t>(channel);
    if (!binding || binding >= sequence || index > static_cast<uint32_t>(SignedStemChannel::Percussion) ||
        !std::isfinite(gain) || gain < 0 || gain > 1) return p.reject();
    return p.enqueueSignedStems(sequence, epoch, deck, assignment, SignedStemGain{binding, index, gain}, result);
}
bool Engine::retireSignedStemPage(uint64_t sequence, uint64_t epoch, MixerDeck deck,
                                 MixerAssignment assignment, uint64_t binding, WindowResult* result) noexcept {
    auto& p = *impl_;
    if (!binding || binding >= sequence) return p.reject();
    return p.enqueueSignedStems(sequence, epoch, deck, assignment, SignedStemRetire{binding}, result);
}
bool Engine::bindPreparedStem(uint64_t sequence, const PreparedStemKey& key, const PcmWindow& window) noexcept {
    return attachPreparedStem(sequence,key,window,0);
}
bool Engine::bindRollingPreparedStem(uint64_t sequence, const PreparedStemKey& key, uint64_t traversal) noexcept {
    return traversal ? attachPreparedStem(sequence,key,{},traversal) : impl_->reject();
}
bool Engine::attachPreparedStem(uint64_t sequence, const PreparedStemKey& key, const PcmWindow& window, uint64_t traversal) noexcept {
    auto& p = *impl_;
    const auto& current = p.producerDecks[0];
    if (p.producerSchedule || !sequence || sequence <= p.admittedSequence || !current.paged || current.signedPerformance ||
        !key.generation || key.generation != current.generation || current.frames != key.sourceFrames ||
        key.sourceRate != stemRate || p.outputRate != stemRate ||
        !validExtent(key.sourceFrames,key.sourceRate,key.identity) || window.count != (traversal ? 0U : 1U) || !validWindow(window,key.sourceFrames))
        return p.reject();
    Envelope e;
    e.kind = EnvelopeKind::StemBind;
    e.command.sequence = sequence; e.command.generation = key.generation;
    e.command.source = {nullptr,key.sourceFrames,key.sourceRate,key.identity};
    e.window = window; e.frame = traversal;
    return p.enqueue(e,current);
}
bool Engine::publishPreparedStemWindow(uint64_t sequence, uint64_t binding, uint64_t traversal, const PcmWindow& window) noexcept {
    auto& p = *impl_;
    const auto& current = p.producerDecks[0];
    if (p.producerSchedule || !sequence || sequence <= p.admittedSequence || !binding || binding >= sequence ||
        !traversal || !current.paged || !current.frames || window.count < 1 || window.count > 2 ||
        !validWindow(window,current.frames) || (window.count == 2 &&
        window.pages[0].firstFrame + window.pages[0].frames != window.pages[1].firstFrame)) return p.reject();
    Envelope e;
    e.kind = EnvelopeKind::StemWindow;
    e.command.sequence = sequence; e.command.gesture = traversal; e.frame = binding; e.window = window;
    return p.enqueue(e,current);
}
bool Engine::controlPreparedStem(uint64_t sequence, uint64_t binding, double gain, bool retire) noexcept {
    auto& p = *impl_;
    if (!sequence || sequence <= p.admittedSequence || !binding || binding >= sequence ||
        !std::isfinite(gain) || gain < 0 || gain > 1) return p.reject();
    Envelope e;
    e.kind = retire ? EnvelopeKind::StemRetire : EnvelopeKind::StemGain;
    e.command.sequence = sequence; e.command.value = gain; e.frame = binding;
    return p.enqueue(e,p.producerDecks[0]);
}
std::unique_ptr<Schedule> Schedule::compile(uint64_t revision, uint32_t outputRate, const std::vector<ScheduleClip>& input) {
    if (!revision || !outputRate || input.empty() || input.size()>500) return nullptr;
    auto result=std::make_unique<Schedule>(); result->revision=revision; result->outputRate=outputRate;
    result->clips=input; result->banks.resize(input.size());
    struct Event {uint64_t frame; bool start; uint32_t clip;};
    std::vector<Event> events; std::set<uint64_t> ids;
    for(uint32_t i=0;i<input.size();++i) {
        auto& c=result->clips[i];
        if(!std::isfinite(c.mapFrame) || !std::isfinite(c.mapSource) || (c.mapFrame>=0 && (c.mapFrame<c.start || c.mapFrame>=(uint64_t{1}<<52) || c.mapSource<c.trimIn || c.mapSource>=c.trimOut)))return nullptr;
        if(c.tempoHistory.size()>maxTempoSegments)return nullptr;
        if(!c.tempoHistory.empty()) {
            if(!c.tempo.preserve || c.mapFrame<0 || c.tempoHistory.front().frame!=c.start || c.tempoHistory.front().source!=c.trimIn)return nullptr;
            for(size_t j=0;j<c.tempoHistory.size();++j) {
                const auto& s=c.tempoHistory[j];const auto& t=s.tempo;
                const double end=j+1<c.tempoHistory.size()?c.tempoHistory[j+1].frame:c.mapFrame;
                const double source=j+1<c.tempoHistory.size()?c.tempoHistory[j+1].source:c.mapSource;
                if(!std::isfinite(s.frame) || !std::isfinite(s.source) || s.frame<c.start || end<=s.frame || s.source<c.trimIn || source>=c.trimOut)return nullptr;
                if(t.preserve && (t.overlapPolicy!=TempoOverlapPolicy::IndependentConstant || t.curve>1 || !std::isfinite(t.first) || !std::isfinite(t.end) || t.first<0 || t.end<=t.first || t.end>(uint64_t{1}<<52) || !std::isfinite(t.sourceBpm) || !std::isfinite(t.startBpm) || !std::isfinite(t.endBpm) || t.sourceBpm<10 || t.sourceBpm>600 || t.startBpm<10 || t.startBpm>600 || t.endBpm<10 || t.endBpm>600 || t.startBpm/t.sourceBpm<.8 || t.startBpm/t.sourceBpm>1.5 || t.endBpm/t.sourceBpm<.8 || t.endBpm/t.sourceBpm>1.5))return nullptr;
                const double mapped=s.source+(t.preserve?(tempoIntegral(t,end)-tempoIntegral(t,s.frame))/t.sourceBpm:end-s.frame)*c.sourceRate/outputRate;
                if(!std::isfinite(mapped) || std::abs(mapped-source)>1e-6)return nullptr;
            }
        }
        if(c.tempo.preserve) {
            result->hasPreservedTempo=true;
            if(c.start>=(uint64_t{1}<<52) || !validExtent(c.sourceFrames,c.sourceRate,c.instance) || c.sourceRate<8000 || c.sourceRate>192000)return nullptr;
            const auto& t=c.tempo;
            if((t.overlapPolicy!=TempoOverlapPolicy::StrictSharedPhase && t.overlapPolicy!=TempoOverlapPolicy::IndependentConstant &&
                t.overlapPolicy!=TempoOverlapPolicy::SharedSourceBounds) ||
               (t.overlapPolicy==TempoOverlapPolicy::IndependentConstant && c.mapFrame<0 && t.startBpm!=t.endBpm))return nullptr;
            if(t.curve>1 || !std::isfinite(t.first) || !std::isfinite(t.end) || t.first<0 || t.end<=t.first || t.end>(uint64_t{1}<<52) ||
               !std::isfinite(t.sourceBpm) || !std::isfinite(t.startBpm) || !std::isfinite(t.endBpm) ||
               t.sourceBpm<10 || t.sourceBpm>600 || t.startBpm<10 || t.startBpm>600 || t.endBpm<10 || t.endBpm>600 ||
               t.startBpm/t.sourceBpm<.8 || t.startBpm/t.sourceBpm>1.5 || t.endBpm/t.sourceBpm<.8 || t.endBpm/t.sourceBpm>1.5 ||
               !std::isfinite(t.sourceAnchor) || t.sourceAnchor<0 || t.sourceAnchor>=c.sourceFrames ||
               !std::isfinite(c.trimIn) || !std::isfinite(c.trimOut) || c.trimOut<=c.trimIn || c.trimIn<0 || !c.sourceRate)return nullptr;
            // First discrete output point at/after original selected EOF. Binary
            // inversion avoids unstable quadratic roots and supports both curves.
            uint64_t lo=c.start, hi=(uint64_t{1}<<52);
            if(sourceAt(c,static_cast<double>(hi),outputRate)<c.trimOut)return nullptr;
            while(hi-lo>1){const auto mid=lo+(hi-lo)/2;if(sourceAt(c,static_cast<double>(mid),outputRate)>=c.trimOut)hi=mid;else lo=mid;}
            c.end=hi;
        }
        if(!c.instance || !ids.insert(c.instance).second || c.slot>=4 || c.end<=c.start ||
           c.end>(uint64_t{1}<<52) || !validExtent(c.sourceFrames,c.sourceRate,c.instance) ||
           !std::isfinite(c.trimIn) || !std::isfinite(c.trimOut) || c.trimIn<0 || c.trimOut<=c.trimIn ||
           c.trimOut>c.sourceFrames || !std::isfinite(c.gain) || c.gain<0 || c.gain>1 ||
           c.fadeIn>c.end-c.start || c.fadeOut>c.end-c.start-c.fadeIn) return nullptr;
        // The final rendered point must be inside the exact selected source extent.
        if(sourceAt(c,static_cast<double>(c.end-1),outputRate)>=c.trimOut) return nullptr;
        events.push_back({c.start,true,i}); events.push_back({c.end,false,i});
        result->duration=std::max(result->duration,c.end);
    }
    for(size_t i=0;i<result->clips.size();++i)for(size_t j=0;j<i;++j) {
        const auto& a=result->clips[i];const auto& b=result->clips[j];
        if(!a.tempo.preserve || !b.tempo.preserve || a.end<=b.start || b.end<=a.start)continue;
        const auto& x=a.tempo;const auto& y=b.tempo;
        // No overlap can silently downgrade another member's pulse contract.
        if(x.overlapPolicy!=y.overlapPolicy)return nullptr;
        if(x.overlapPolicy==TempoOverlapPolicy::IndependentConstant)continue;
        if(x.first!=y.first || x.end!=y.end || x.curve!=y.curve || x.startBpm!=y.startBpm || x.endBpm!=y.endBpm)return nullptr;
        if(x.overlapPolicy==TempoOverlapPolicy::SharedSourceBounds)continue;
        const auto at=std::max(a.start,b.start);
        const double phase=(sourceAt(a,at,outputRate)-x.sourceAnchor)/a.sourceRate*x.sourceBpm/60.-(sourceAt(b,at,outputRate)-y.sourceAnchor)/b.sourceRate*y.sourceBpm/60.;
        if(std::abs(std::remainder(phase,1.))>1e-7)return nullptr;
    }
    std::sort(events.begin(),events.end(),[](const Event&a,const Event&b){return a.frame!=b.frame?a.frame<b.frame:a.start<b.start;});
    // Bound event work in any 256-frame callback block, independent of depth.
    for(size_t i=0,j=0;i<events.size();++i) {while(events[i].frame-events[j].frame>=256)++j; if(i-j>=64)return nullptr;}
    std::array<int32_t,4> active{{-1,-1,-1,-1}}; std::array<unsigned,4> bank{};
    uint64_t previous=0;
    for(size_t at=0;at<events.size();) {
        const auto frame=events[at].frame;
        if(frame>previous) result->spans.push_back({previous,frame,active});
        while(at<events.size() && events[at].frame==frame) {
            const auto e=events[at++]; auto& c=result->clips[e.clip];
            if(e.start) {
                // Caller slot is a hint only. Color all occurrence intervals here.
                auto it=std::find(active.begin(),active.end(),-1); if(it==active.end())return nullptr;
                c.slot=static_cast<uint32_t>(it-active.begin()); *it=e.clip;
                result->banks[e.clip]=bank[c.slot]++%2;
            } else {
                auto it=std::find(active.begin(),active.end(),static_cast<int32_t>(e.clip));
                if(it==active.end())return nullptr;
                *it=-1;
            }
        }
        previous=frame;
    }
    return result;
}
bool Engine::installSchedule(uint64_t sequence,const Schedule* schedule,uint64_t frame) noexcept {
    auto& p=*impl_;
    if(!sequence || sequence<=p.admittedSequence || (schedule && (schedule->outputRate!=p.outputRate || frame>schedule->duration)))return p.reject();
    Envelope e; e.kind=EnvelopeKind::ScheduleInstall; e.command.sequence=sequence; e.schedule=schedule; e.frame=frame;
    for (std::size_t i = 0; i < p.producerDecks.size(); ++i)
        e.retiredGenerations[i] = p.producerDecks[i].generation;
    if(!p.enqueue(e,p.producerDecks[0]))return false;
    // The renderer retires every live transport deck on schedule install.
    // Keep anti-ABA tombstones, not the old source keys or readiness.
    for (std::size_t i = 0; i < p.producerDecks.size(); ++i) {
        p.producerDecks[i] = {};
        p.producerDecks[i].generation = e.retiredGenerations[i];
    }
    p.producerSchedule=schedule;p.producerGesture=p.producerInstance=0;p.cancelledGesture=p.cancelledInstance=p.cancelledEvent=0; return true;
}
bool Engine::crossfade(uint64_t sequence,uint32_t out,uint64_t og,uint32_t in,uint64_t ig,uint64_t frames) noexcept {
    auto& p=*impl_;
    if(p.producerSchedule || out>=4 || in>=4 || out==in || !og || !ig ||
        p.producerDecks[out].generation!=og || p.producerDecks[in].generation!=ig ||
        p.producerDecks[out].signedPerformance || p.producerDecks[in].signedPerformance ||
        (frames && (!p.producerDecks[out].frames || !p.producerDecks[in].frames)) ||
        !sequence || sequence<=p.admittedSequence || frames>uint64_t{p.outputRate}*12)return p.reject();
    Envelope e;e.kind=EnvelopeKind::Crossfade;e.command.deck=out;e.command.generation=og;
    e.command.gesture=ig;e.command.sequence=sequence;e.clip=in;e.frame=frames;
    return p.enqueue(e,p.producerDecks[out]);
}
uint64_t NaturalHandoffGate::reserve() noexcept {
    auto old=word_.load(std::memory_order_acquire);
    constexpr auto limit=UINT64_MAX>>2;
    if ((old&3)==1 || (old>>2)==limit) return 0;
    const auto token=(old>>2)+1;
    return word_.compare_exchange_strong(old,(token<<2)|1) ? token : 0;
}
bool NaturalHandoffGate::live(uint64_t token) const noexcept {
    return token && token<=(UINT64_MAX>>2) && word_.load(std::memory_order_acquire)==((token<<2)|1);
}
bool NaturalHandoffGate::revoke(uint64_t token) noexcept {
    if (!token || token>(UINT64_MAX>>2)) return false;
    auto expected=(token<<2)|1;
    return !word_.compare_exchange_strong(expected,token<<2) && expected==((token<<2)|2);
}
bool NaturalHandoffGate::commit(uint64_t token) noexcept {
    if (!token || token>(UINT64_MAX>>2)) return false;
    auto expected=(token<<2)|1;
    return word_.compare_exchange_strong(expected,(token<<2)|2);
}
void NaturalHandoffGate::retireLive() noexcept { revoke(word_.load(std::memory_order_acquire)>>2); }
bool Engine::armNaturalHandoff(uint64_t sequence,uint32_t out,uint64_t og,uint64_t ot,
                               uint32_t in,uint64_t ig,uint64_t it,uint64_t token,NaturalHandoffGate& gate) noexcept {
    auto& p=*impl_;
    if (p.producerSchedule || out>=2 || in>=2 || out==in || !og || !ig || !ot || !it || !gate.live(token) ||
        p.producerDecks[out].generation!=og || p.producerDecks[in].generation!=ig ||
        p.producerDecks[out].signedPerformance || p.producerDecks[in].signedPerformance ||
        !p.producerDecks[out].frames || !p.producerDecks[in].frames || !sequence || sequence<=p.admittedSequence) return p.reject();
    Envelope e;e.kind=EnvelopeKind::NaturalHandoff;e.command.deck=out;e.command.sequence=sequence;
    e.cut={&gate,token,og,ig,ot,it,0,0,out,in};
    return p.enqueue(e,p.producerDecks[out]);
}
bool Engine::settleTempo(uint64_t tag) noexcept {
    Snapshot snap;if(tag!=impl_->producerTempoTag || !snapshot(snap) || snap.tempoTerminal<tag)return false;
    if(impl_->completedStructural.load(std::memory_order_acquire)<impl_->producerTempoSequence)return false;
    impl_->producerSchedule=snap.tempoApplied==tag?impl_->producerTempoGraph:impl_->producerSchedule;return true;
}
bool Engine::tempoIntent(uint64_t revision,uint64_t tag) noexcept {
    auto& p=*impl_;
    if(!p.producerSchedule || p.producerSchedule->revision!=revision || !tag || tag<=p.latestTempo.load())return p.reject();
    p.latestTempo.store(tag,std::memory_order_release);return true;
}
bool Engine::acknowledgeTempo(uint64_t sequence,uint64_t revision,uint64_t instance,uint64_t tag,double sourceBpm,double targetBpm) noexcept {
    auto& p=*impl_;
    if(!p.producerSchedule || p.producerSchedule->revision!=revision || !instance || !tag || tag!=p.latestTempo.load() || !sequence || sequence<=p.admittedSequence || !std::isfinite(sourceBpm) || sourceBpm<=0 || !std::isfinite(targetBpm))return p.reject();
    Envelope e;e.kind=EnvelopeKind::TempoUnchanged;e.command.sequence=sequence;e.command.generation=revision;
    e.command.source.identity=instance;e.command.value=targetBpm/sourceBpm;e.tempoTag=tag;e.sync.incomingBpm=sourceBpm;
    return p.enqueue(e,p.producerDecks[0]);
}
bool Engine::handoffTempo(uint64_t sequence,const Schedule* graph,uint64_t tag,uint64_t boundary,uint32_t mask,const std::array<PcmWindow,4>& windows) noexcept {
    auto& p=*impl_;const auto* old=p.producerSchedule;
    if(!old || !graph || !tag || !mask || mask>15 || !sequence || sequence<=p.admittedSequence || graph->revision!=old->revision || graph->outputRate!=p.outputRate || graph->clips.size()!=old->clips.size())return p.reject();
    Snapshot snap;if(!snapshot(snap) || boundary<=snap.globalFrame || boundary>=graph->duration)return p.reject();
    const auto latest=p.latestTempo.load();if(tag<latest)return p.reject();
    // Exactly one borrowed descriptor may be outstanding. A newer intent can
    // invalidate it, but its storage still waits for the callback terminal ACK.
    if(p.producerTempoTag && snap.tempoTerminal<p.producerTempoTag)return p.reject();
    uint32_t seen=0;
    for(size_t i=0;i<graph->clips.size();++i){
        const auto& a=old->clips[i];const auto& b=graph->clips[i];
        if(a.instance!=b.instance || a.slot!=b.slot || old->banks[i]!=graph->banks[i] || a.start!=b.start || a.trimIn!=b.trimIn || a.trimOut!=b.trimOut || a.fadeIn!=b.fadeIn || a.fadeOut!=b.fadeOut || a.gain!=b.gain || a.sourceRate!=b.sourceRate || a.sourceFrames!=b.sourceFrames)return p.reject();
        if((mask&(1U<<a.slot)) && boundary>=a.start && boundary<a.end){
            if(seen&(1U<<a.slot))return p.reject();
            seen|=1U<<a.slot;
            if(snap.decks[a.slot].scratching || snap.decks[a.slot].syncState || !b.tempo.preserve || boundary<a.start || boundary>=a.end || boundary>=b.end || std::abs(sourceAt(a,boundary,p.outputRate)-sourceAt(b,boundary,p.outputRate))>1e-6 || !validWindow(windows[b.slot],preparedExtent(b,p.outputRate)))return p.reject();
            const auto first=static_cast<uint64_t>(preparedAt(b,boundary,p.outputRate));
            const auto last=std::min(preparedExtent(b,p.outputRate)-1,first+static_cast<uint64_t>(std::ceil(257.*b.sourceRate/p.outputRate)));
            auto has=[&](uint64_t n){for(unsigned j=0;j<windows[b.slot].count;++j){const auto& w=windows[b.slot].pages[j];if(n>=w.firstFrame && n-w.firstFrame<w.frames)return true;}return false;};
            if(!has(first)||!has(last))return p.reject();
        }else{
            const auto& x=a.tempo;const auto& y=b.tempo;
            if(a.end!=b.end || a.mapFrame!=b.mapFrame || a.mapSource!=b.mapSource || !sameHistory(a,b) || x.preserve!=y.preserve || x.curve!=y.curve || x.sourceBpm!=y.sourceBpm || x.startBpm!=y.startBpm || x.endBpm!=y.endBpm || x.first!=y.first || x.end!=y.end || x.sourceAnchor!=y.sourceAnchor || x.overlapPolicy!=y.overlapPolicy)return p.reject();
        }
    }
    if(seen!=mask)return p.reject();
    Envelope e;e.kind=EnvelopeKind::TempoHandoff;e.command.sequence=sequence;e.schedule=graph;e.frame=boundary;e.tempoTag=tag;e.changedMask=mask;e.tempoWindows=windows;
    if(!p.enqueue(e,p.producerDecks[0]))return false;
    p.latestTempo.store(tag,std::memory_order_release);p.producerTempoTag=tag;p.producerTempoGraph=graph;p.producerTempoSequence=sequence;return true;
}
bool Engine::bindSchedule(uint64_t sequence,uint64_t revision,uint64_t instance,const PcmWindow& window) noexcept {
    auto& p=*impl_; const auto* s=p.producerSchedule;
    if(!s || revision!=s->revision || !sequence || sequence<=p.admittedSequence)return p.reject();
    auto it=std::find_if(s->clips.begin(),s->clips.end(),[instance](const ScheduleClip& c){return c.instance==instance;});
    if(it==s->clips.end() || !validWindow(window,it->tempo.preserve?preparedExtent(*it,s->outputRate):it->sourceFrames))return p.reject();
    Envelope e; e.kind=EnvelopeKind::ScheduleBind; e.command.sequence=sequence; e.command.generation=revision;
    e.clip=static_cast<uint32_t>(it-s->clips.begin()); e.window=window;
    return p.enqueue(e,p.producerDecks[0]);
}
bool Engine::scheduleTransport(uint64_t sequence,uint64_t revision,uint32_t op,uint64_t frame) noexcept {
    auto& p=*impl_; const auto* s=p.producerSchedule;
    if(!s || revision!=s->revision || !sequence || sequence<=p.admittedSequence || (op<1 || (op>3 && op!=7)) || (op!=7 && frame>s->duration) || (op==7 && frame>1000000))return p.reject();
    Envelope e; e.kind=EnvelopeKind::ScheduleTransport; e.command.sequence=sequence; e.command.generation=revision;
    e.command.gesture=op; e.command.value=static_cast<double>(frame)/1000000; e.frame=frame;
    if(!p.enqueue(e,p.producerDecks[0]))return false;
    if(op==2 || op==3)p.producerGesture=p.producerInstance=0;
    return true;
}
bool Engine::scratch(uint64_t sequence,uint64_t revision,uint32_t op,uint64_t instance,uint64_t gesture,uint64_t event,double rate) noexcept {
    auto& p=*impl_;const auto* s=p.producerSchedule;
    if(!s || revision!=s->revision || !sequence || sequence<=p.admittedSequence || op<1 || op>4 || !gesture || !event || !std::isfinite(rate) || rate< -8 || rate>8)return p.reject();
    // Exact Cancel replay is an idempotent ACK, not a new lease or callback event.
    if(op==4 && !p.producerGesture && gesture==p.cancelledGesture && instance==p.cancelledInstance && event==p.cancelledEvent)return true;
    Snapshot snap;if(!snapshot(snap) || snap.scheduleRevision!=revision)return p.reject();
    if(p.producerGesture && p.completedStructural.load(std::memory_order_acquire)>=p.producerBeginSequence) {
        const auto previous=std::find_if(snap.decks.begin(),snap.decks.end(),[&](const DeckSnapshot& d){return d.identity==p.producerInstance && d.scratching && d.gesture==p.producerGesture;});
        if(previous==snap.decks.end())p.producerGesture=p.producerInstance=0;
    }
    const auto it=std::find_if(s->clips.begin(),s->clips.end(),[&](const ScheduleClip& c){return c.instance==instance;});
    if(it==s->clips.end() || it->tempo.preserve || snap.decks[it->slot].processingEpoch || (p.producerTempoTag && snap.tempoTerminal<p.producerTempoTag) || snap.globalFrame<it->start || snap.globalFrame>=it->end)return p.reject();
    const auto slot=it->slot;const auto& d=snap.decks[slot];
    if(op==1) {
        if(p.producerGesture || gesture<=p.producerLastGesture || event<=p.producerEvent || d.identity!=instance || !d.residentPages)return p.reject();
        for(const auto& peer:snap.decks)if(peer.syncReference==instance && peer.syncState!=0 && peer.syncState!=5)return p.reject();
    } else if(p.producerGesture!=gesture || p.producerInstance!=instance || event<=p.producerEvent)return p.reject();
    if(op==2) {
        std::array<uint64_t,5> old{};
        if(p.moves[slot].load(old) && old[0]==revision && old[1]==gesture && old[2]>p.consumedMoves[slot].load())p.movesCoalesced.fetch_add(1);
        p.moves[slot].store({revision,gesture,sequence,event,bits(rate)});
        p.admittedSequence=sequence;p.producerEvent=event;return true;
    }
    Envelope e;e.kind=EnvelopeKind::Scratch;e.command.sequence=sequence;e.command.generation=revision;e.command.gesture=gesture;e.command.source.identity=instance;e.eventNanos=event;
    e.command.operation=op==1?Operation::BeginScratch:op==3?Operation::EndScratch:Operation::CancelScratch;
    if(!p.enqueue(e,p.producerDecks[0]))return false;
    p.producerEvent=event;
    if(op==1){p.producerGesture=gesture;p.producerInstance=instance;p.producerLastGesture=gesture;p.producerBeginSequence=sequence;}
    else {p.producerGesture=p.producerInstance=0;}
    if(op==4){p.cancelledGesture=gesture;p.cancelledInstance=instance;p.cancelledEvent=event;}
    return true;
}
bool Engine::sync(uint64_t sequence,uint64_t revision,const LiveSync& r) noexcept {
    auto& p=*impl_;const auto* s=p.producerSchedule;
    if(!s || revision!=s->revision || !sequence || sequence<=p.admittedSequence)return p.reject();
    Snapshot snap;if(!snapshot(snap) || snap.scheduleRevision!=revision)return p.reject();
    auto find=[&](uint64_t id)->const ScheduleClip*{for(const auto& c:s->clips)if(c.instance==id && snap.globalFrame>=c.start && snap.globalFrame<c.end)return &c;return nullptr;};
    const auto* incoming=find(r.incoming);if(!incoming || incoming->tempo.preserve || snap.decks[incoming->slot].processingEpoch || (p.producerTempoTag && snap.tempoTerminal<p.producerTempoTag))return p.reject();
    if(r.beats) {
        const auto* reference=find(r.reference);
        if(!reference || reference->tempo.preserve || snap.decks[reference->slot].processingEpoch || reference==incoming || (r.beats!=1 && r.beats!=4 && r.beats!=16 && r.beats!=32))return p.reject();
        if(!std::isfinite(r.referenceBpm) || !std::isfinite(r.incomingBpm) || r.referenceBpm<10 || r.referenceBpm>600 || r.incomingBpm<10 || r.incomingBpm>600)return p.reject();
        auto timing=[&](const ScheduleClip& c,double a,double o,double bpm){
            if(!std::isfinite(a)||!std::isfinite(o)||a<0||a>=c.sourceFrames*1000./c.sourceRate)return false;
            if(r.beats==1)return true;
            if(o<0||o>=c.sourceFrames*1000./c.sourceRate)return false;
            const double offset=(o-a)*bpm/60000.;
            return std::abs(offset-std::round(offset))*60.*c.sourceRate/bpm<=1.;
        };
        if(!timing(*reference,r.referenceAnchorMs,r.referenceOriginMs,r.referenceBpm)||!timing(*incoming,r.incomingAnchorMs,r.incomingOriginMs,r.incomingBpm))return p.reject();
        const auto& rd=snap.decks[reference->slot];const auto& id=snap.decks[incoming->slot];
        if(rd.identity!=r.reference || id.identity!=r.incoming || rd.scratching || id.scratching || !rd.residentPages || !id.residentPages || rd.rate<=0)return p.reject();
        const double rate=rd.rate*r.referenceBpm/r.incomingBpm;if(rate<.25 || rate>4)return p.reject();
        // Keep one constant master law. No cycles/chains or changing a live master.
        if(rd.syncState==1 || rd.syncState==4)return p.reject();
        for(const auto& d:snap.decks)if(d.syncReference==r.incoming && d.syncState!=0 && d.syncState!=5)return p.reject();
    }
    Envelope e;e.kind=EnvelopeKind::Sync;e.command.sequence=sequence;e.command.generation=revision;e.sync=r;
    return p.enqueue(e,p.producerDecks[0]);
}
uint64_t Engine::completedStructuralSequence() const noexcept {
    return impl_->completedStructural.load(std::memory_order_acquire);
}
bool Engine::move(const ScratchMove& movement) noexcept {
    auto& p = *impl_;
    if (p.producerSchedule || movement.deck >= 4 || movement.sequence == 0 || movement.sequence <= p.admittedSequence ||
        !std::isfinite(movement.rate) || movement.rate < -8 || movement.rate > 8) return p.reject();
    auto& d = p.producerDecks[movement.deck];
    if (movement.generation != d.generation || movement.gesture == 0 || movement.gesture != d.gesture ||
        movement.sequence <= d.moveSequence) return p.reject();
    p.moves[movement.deck].store({movement.generation, movement.gesture, movement.sequence,
                                 movement.eventNanos, bits(movement.rate)});
    d.moveSequence = movement.sequence; p.admittedSequence = movement.sequence;
    return true;
}

void Engine::render(float* output, uint32_t frames) noexcept {
    renderOutput(output, frames, 0);
}
void Engine::renderOutput(float* output, uint32_t frames, uint64_t outputStreamEpoch) noexcept {
    renderOutput(output, frames, outputStreamEpoch, nullptr);
}
void Engine::renderOutput(float* output, uint32_t frames, uint64_t outputStreamEpoch, MasterChunk* chunk) noexcept {
    renderOutputWithCue(output, nullptr, frames, outputStreamEpoch, chunk);
}
void Engine::renderOutputWithCue(float* output, float* cue, uint32_t frames, uint64_t outputStreamEpoch,
                                 MasterChunk* chunk) noexcept {
    renderOutputWithCue(output, cue, frames, outputStreamEpoch, chunk, nullptr);
}
void Engine::renderOutputWithCue(float* output, float* cue, uint32_t frames, uint64_t outputStreamEpoch,
                                 MasterChunk* chunk, PlayedChunk* played) noexcept {
    const auto now = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count());
    renderBlock(output, cue, frames, now, outputStreamEpoch, chunk, played);
}
void Engine::renderAt(float* output, uint32_t frames, uint64_t now) noexcept {
    renderBlock(output, nullptr, frames, now, 0, nullptr);
}
void Engine::renderSignedDevice(float* output, float* cue, uint32_t frames, uint64_t epoch,
                                MasterChunk& chunk, PlayedChunk* played, SignedWetPull& wet) noexcept {
    const auto now = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count());
    renderBlock(output, cue, frames, now, epoch, &chunk, played, &wet);
}
void Engine::renderSignedMetered(float* output, float* cue, uint32_t frames, uint64_t epoch,
                                 MasterChunk& chunk, PlayedChunk* played, SignedWetPull& wet,
                                 SignedMeterPull& meters) noexcept {
    const auto now = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count());
    renderBlock(output, cue, frames, now, epoch, &chunk, played, &wet, &meters);
}
void Engine::renderBlock(float* output, float* cue, uint32_t frames, uint64_t now, uint64_t outputStreamEpoch,
                         MasterChunk* chunk, PlayedChunk* played, SignedWetPull* wet, SignedMeterPull* meters) noexcept {
    auto& p = *impl_;
    p.callbackNanos=now;
    if (p.mixerEpoch != outputStreamEpoch) {
        for (auto& deck : p.decks) {
            deck.strip.reset();
            deck.mixerTrim.jump(1);
            deck.cueSelected = false;
            deck.cueBlend.jump(0);
            deck.signedStems = {};
        }
        p.mixerEpoch = outputStreamEpoch;
        p.crossfaderPair = {};
        p.overlapGain = 1;
        p.overlapHold = 0;
        p.wetToken = 0;
        p.wetStrips = {};
    }
    const auto* scope = wet && wet->tentativeMaster ? wet->scope : nullptr;
    const auto token = scope ? scope->token : 0;
    if (p.wetToken != token) {
        p.wetToken = token;
        p.wetStrips = {};
        p.wetCoverage = stemRampFrames;
        // Seed before FIFO filter targets: the raw filter may already be hot.
        if (scope) for (unsigned i = 0; i < 2; ++i) if (scope->slots[i].binding) {
            if (p.decks[i].strip) p.wetStrips[i] = p.decks[i].strip;
            else p.wetStrips[i].emplace();
        }
    }
    auto tail = p.tail.load(std::memory_order_relaxed);
    const auto end = p.head.load(std::memory_order_acquire);
#ifdef SOUNDQ_TRANSPORT_TEST_BARRIERS
    test::barrier(1); // Capture head independently from newer mailbox moves.
#endif
    while (tail != end) { p.apply(p.queue[tail % queueCapacity], scope); ++tail; }
    p.tail.store(tail, std::memory_order_release);
#ifdef SOUNDQ_TRANSPORT_TEST_BARRIERS
    test::barrier(4); // FIFO slots reusable before conditional window resolution.
#endif
    p.applyMoves();
    // The FIFO slots can be reused; the copied descriptors and result storage
    // still borrow the two plans through the existing post-block receipt.
    p.applyWindows(frames);
    if(p.hasPendingTempo && p.pendingTempo.tempoTag!=p.latestTempo.load(std::memory_order_acquire)){p.tempoTerminal=std::max(p.tempoTerminal,p.pendingTempo.tempoTag);p.hasPendingTempo=false;}
    const bool prepared=p.preparedBlock(frames);p.scheduleBuffering=!prepared;
    // Freeze the eligibility at block entry. A ramp reaching zero within this
    // block does not retroactively make the whole block settled.
    const auto route = chunk && output && frames ? p.settledMasterRoute() : MasterRoute::Unavailable;
    const uint32_t selected = route == MasterRoute::AOnly ? 0 : 1;
    std::array<uint32_t, 2> covered{};
    const bool peerPlaying = p.decks[1 - selected].playing;
    const auto& a = p.decks[0];
    const double vacantGain = chunk && output && frames ? p.settledVacantAMasterGain() : 0;
    uint32_t vacantCovered = 0;
    const bool observeEnd = chunk && cue && output && frames && outputStreamEpoch;
    const bool aEndEligible = observeEnd && a.signedPerformance &&
        (route == MasterRoute::AOnly || p.settledMasterRoute(true) == MasterRoute::AOnly);
    const auto atNaturalEnd = [&] {
        return a.signedPerformance && a.source.identity && a.source.frames && !a.playing && !a.scratching &&
            a.cursor == static_cast<double>(a.source.frames) && a.naturalEndCount &&
            a.naturalEndIdentity == a.source.identity && a.naturalEndGeneration == a.generation &&
            a.naturalEndTraversalRevision == a.traversalRevision && a.naturalEndOutputStreamEpoch == outputStreamEpoch;
    };
    const bool startedEnded = observeEnd && atNaturalEnd();
    const bool endPeerPlaying = p.decks[1].playing;
    uint32_t aForward = 0, mutedPeerPrefix = 0, crossing = 0;
    bool silentEndTail = true;
    uint32_t contributionOffsets[2]{};
    const bool observePlayed = played && output && outputStreamEpoch;
    const bool signedPair = output && !p.schedule && p.decks[0].signedPerformance && p.decks[1].signedPerformance;
    const std::array<uint64_t, 2> traversals{p.decks[0].traversalRevision, p.decks[1].traversalRevision};
    const auto resetOverlap = [&] { p.overlapGain = 1; p.overlapHold = 0; };
    if (!signedPair || traversals != p.masterTraversals) resetOverlap();
    p.masterTraversals = traversals;
    const auto toBoundedFloat = [](double sample) noexcept {
        constexpr double limit = std::numeric_limits<float>::max();
        return std::isfinite(sample) ? static_cast<float>(std::clamp(sample, -limit, limit)) : 0.0f;
    };
    const auto writeMaster = [&](uint32_t frame, double left, double right, bool eqLeft, bool eqRight,
                                 const bool* contributes) noexcept {
        const auto offset = static_cast<std::size_t>(frame) * 2;
        // Bound only the EQ-affected final sum, not a deck's wide summand:
        // an opposing peer can bring it back into range before narrowing.
        output[offset] = eqLeft ? toBoundedFloat(left) : static_cast<float>(left);
        output[offset + 1] = eqRight ? toBoundedFloat(right) : static_cast<float>(right);
        if ((contributes[0] || contributes[1]) && std::isfinite(output[offset]) && std::isfinite(output[offset + 1]))
            for (uint32_t slot = 0; slot < 2; ++slot)
                if (contributes[slot] && !contributionOffsets[slot]) contributionOffsets[slot] = frame + 1;
    };
    // Look ahead only into samples already rendered for this call. Never
    // retain audio for the next call or advance a deck/tap twice. At a pull
    // or tile edge an unseen peak can still need immediate gain reduction.
    struct OverlapFrame {
        double left, right, ceiling;
        uint32_t exitFrames;
        bool scale, eqLeft, eqRight, contributes[2];
    };
    std::array<OverlapFrame, 128> overlap;
    uint32_t overlapCount = 0;
    const auto attackStep = 1. / std::max(1., p.outputRate * .003);
    const auto holdFrames = static_cast<uint32_t>(uint64_t{p.outputRate} * 12 / 1000);
    const auto releaseStep = 1. / std::max(1., p.outputRate * .060);
    const auto eofSlewFrames = std::max(1., p.outputRate * .003);
    const auto flushOverlap = [&](uint32_t endFrame) noexcept {
        double ceiling = 1;
        for (auto i = overlapCount; i != 0; --i) {
            auto& f = overlap[i - 1];
            ceiling = std::min(f.ceiling, ceiling + attackStep);
            f.ceiling = ceiling;
        }
        const auto firstFrame = endFrame - overlapCount;
        for (uint32_t i = 0; i < overlapCount; ++i) {
            const auto& f = overlap[i];
            // Bridge recurring crests instead of following the waveform. The
            // release continues across render partitions, in sample time.
            if (f.ceiling < 1 && f.ceiling <= p.overlapGain) {
                p.overlapGain = f.ceiling;
                p.overlapHold = holdFrames;
            } else if (p.overlapHold) {
                --p.overlapHold;
            } else {
                p.overlapGain = std::min(f.ceiling, p.overlapGain + releaseStep);
            }
            // A known fade to hard mute or a steady forward EOF is about to
            // expose an exact dry peer. Relax toward unity on that clock if
            // the rendered peaks permit it, rather than wait out the hold.
            if (f.exitFrames && p.overlapGain < f.ceiling)
                p.overlapGain = std::min(f.ceiling, p.overlapGain + (1 - p.overlapGain) / f.exitFrames);
            const auto gain = f.scale ? p.overlapGain : 1.;
            writeMaster(firstFrame + i, f.left * gain, f.right * gain, f.eqLeft, f.eqRight, f.contributes);
        }
        overlapCount = 0;
    };
    uint32_t wetMask = 0;
    bool candidate = scope && scope->epoch == outputStreamEpoch && output && frames &&
        !p.schedule && !p.boundaryCurrent() && !p.decks[2].source.identity && !p.decks[3].source.identity;
    if (candidate) for (unsigned i = 0; i < 2; ++i) {
        const auto& d = p.decks[i];
        const auto& key = scope->slots[i];
        candidate &= key.key == MasterSlotKey{d.source.identity, d.generation, d.traversalRevision} &&
            (!d.source.identity || key.assignment == d.assignmentSequence);
        if (!key.binding) continue;
        wetMask |= 1U << i;
        candidate &= d.signedPerformance && d.playing && d.cueReturnFrame < 0 && !d.scratching && d.dj.loopOut < 0 &&
            d.listening == 1 && d.rate.value == 1 && d.rate.target == 1 &&
            d.signedStems.binding == key.binding && d.signedStems.page.traversal == d.traversalRevision &&
            d.signedStems.page.frames;
    }
    candidate &= wetMask != 0;
    uint32_t wetThrough = 0;
    bool endedInGap = false;
    const auto counts = [](double l, double r) noexcept {
        return std::isfinite(l) && std::isfinite(r) && (l != 0 || r != 0);
    };
    const auto audible = [](double l, double r) noexcept {
        return std::abs(l) > 0.000001 || std::abs(r) > 0.000001;
    };
    for (uint32_t frame = 0; frame < frames; ++frame) {
        if (output) p.startNaturalFrame(outputStreamEpoch,p.renderedFrames+frame);
        else if (p.naturalCut.crossing) p.naturalCut={};
        double left = 0; double right = 0;
        double cueLeft = 0, cueRight = 0;
        bool eqLeft = false, eqRight = false;
        unsigned signedTaps = 0, signedSummands = 0, wetSummands = 0;
        uint32_t exitFrames = 0;
        bool contributes[2]{};
        double wetLeft = 0, wetRight = 0, wetCueLeft = 0, wetCueRight = 0;
        uint32_t renderedWet = 0;
        bool gap = false;
        auto weight = stemRampFrames;
        if (candidate) for (unsigned i = 0; i < 2; ++i) if (wetMask & (1U << i)) {
            const auto& d = p.decks[i];
            if (!d.playing || d.cursor < 0 || d.cursor >= d.source.frames) { candidate = false; break; }
            const auto index = static_cast<uint64_t>(d.cursor);
            const auto next = nextTap(index, d.source.frames);
            const auto& page = d.signedStems.page;
            if (!SignedStemMix::covers(page, index, next)) {
                // Only the natural interior tail of the current installed
                // page can carry the token. A hole at its head or EOF cannot.
                if (index < page.firstFrame || SignedStemMix::end(page) >= d.source.frames) {
                    candidate = false; break;
                }
                gap = true;
            } else weight = std::min(weight, SignedStemMix::weight(page, index, p.wetCoverage));
        }
        if (candidate) p.wetCoverage = gap ? 0 : weight;
        const bool boundaryReady=p.schedule || p.boundarySample();
        const bool advanceBoundary = !p.schedule && boundaryReady && p.boundaryCurrent() &&
            p.advancesBoundary(p.decks[p.boundary.out].playing, p.boundary.begun, p.boundary.elapsed);
        if (p.schedule) {if(prepared)p.scheduleSample(left,right,p.renderedFrames+frame);}
        else for (auto& d : p.decks) {
            const bool stemDeck = &d == &p.decks[0];
            // Count only processed output frames since the last consumed Move.
            // No timer, callback-clock conversion or stale mailbox replay.
            p.advanceDeckRate(d, d.rate, p.renderedFrames + frame);
            d.gain.advance();
            d.mixerTrim.advance();
            if (d.strip) d.strip->advance();
            d.signedStems.advance();
            if (!d.playing || d.rate.value == 0 || (!boundaryReady && p.boundaryCurrent() && (&d==&p.decks[p.boundary.out] || &d==&p.decks[p.boundary.in]))) {
                if (stemDeck && p.stemCorrection.nonzero()) p.stemCorrection = {};
                if (d.strip) d.strip->clearHistory();
                continue;
            }
            double position = d.cursor;
            if (d.source.frames && position >= static_cast<double>(d.source.frames)) {
                if (d.rate.value >= 0) {
                    if (!d.scratching) {
                        if (!d.atEnd) {
                            ++d.eofCount; d.atEnd = true;
                            d.endpointEofSeekSequence = d.traversalRevision == d.appliedSeekSequence ? d.appliedSeekSequence : 0;
                        }
                        d.playing = false;
                    }
                    if (d.strip) d.strip->clearHistory();
                    continue;
                }
                position = static_cast<double>(d.source.frames - 1);
            }
            if (position == 0 && d.rate.value < 0) {
                if (d.strip) d.strip->clearHistory();
                continue;
            }
            const auto index = static_cast<uint64_t>(position);
            const auto next = nextTap(index, d.source.frames);
            const auto fraction = position - static_cast<double>(index);
            // Scratch/varispeed slow motion attenuates; an accepted listening speed does not.
            const auto slow = d.scratching ? std::abs(d.rate.value) :
                (d.rateRampPolicy == RateRampPolicy::ListeningPace && d.rate.remaining
                 ? 1.0 : std::abs(d.rate.value) / d.listening);
            const auto level = d.gain.value * std::min(1.0, slow) * p.boundaryGain(static_cast<uint32_t>(&d-p.decks.data()));
            const auto* firstTap = d.tap(index);
            const auto* nextTap = d.tap(next);
            if (!firstTap || !nextTap) {
                candidate = false; // a raw underrun is not a natural member gap
                if (stemDeck) p.stemCorrection = {};
                if (d.strip) d.strip->clearHistory();
                ++d.missingPcmFrames; continue;
            }
            double l = firstTap[0] * (1 - fraction) + nextTap[0] * fraction;
            double r = firstTap[1] * (1 - fraction) + nextTap[1] * fraction;
            if (!wet && stemDeck) p.sampleStem(index,l,r);
            // Standalone Engine clients keep their original in-block mix.
            // A device callback never mixes borrowed members into raw history.
            if (!wet) d.signedStems.sample(d.traversalRevision, index, next, fraction, l, r);
            const auto slot = static_cast<uint32_t>(&d - p.decks.data());
            const bool scopedSlot = candidate && ((wetMask >> slot) & 1U);
            if (scopedSlot) renderedWet |= 1U << slot;
            const bool fork = scopedSlot && !gap;
            double wl = l, wr = r;
            if (fork) {
                d.signedStems.sample(d.traversalRevision, index, next, fraction, wl, wr, double(weight) / stemRampFrames);
                auto& strip = *p.wetStrips[slot];
                strip.advance();
                const auto taps = strip.process(wl, wr).prefader;
                wl = taps.left; wr = taps.right;
            }
            auto mainLevel = level;
            if (d.strip) {
                const auto taps = d.strip->process(l, r, level);
                l = taps.prefader.left; r = taps.prefader.right;
                mainLevel = taps.mainLevel;
            }
            const auto trim = d.mixerTrim.value;
            if (trim != 1) mainLevel *= trim;
            left += mainLevel * l;
            right += mainLevel * r;
            if (meters && slot < 2) {
                const auto measure = [mainLevel](SignedMeterPull::Peak& peak, double x, double y) {
                    peak.left = std::max(peak.left, std::abs(mainLevel * x));
                    peak.right = std::max(peak.right, std::abs(mainLevel * y));
                };
                measure(meters->raw[slot], l, r);
                if (candidate) measure(meters->alternate[slot], fork ? wl : l, fork ? wr : r);
            }
            if (signedPair && &d <= &p.decks[1] && mainLevel != 0) {
                const auto masterLeft = mainLevel * l, masterRight = mainLevel * r;
                if (std::isfinite(masterLeft) && std::isfinite(masterRight)) {
                    ++signedTaps;
                    if (masterLeft != 0 || masterRight != 0) ++signedSummands;
                    const auto considerExit = [&](uint32_t framesLeft) {
                        if (framesLeft && (!exitFrames || framesLeft < exitFrames)) exitFrames = framesLeft;
                    };
                    if (d.strip) considerExit(d.strip->framesUntilMute());
                    if (d.mixerTrim.target == 0) considerExit(d.mixerTrim.remaining);
                    if (!d.scratching && !d.rate.remaining && d.rate.value > 0 && d.source.frames && d.dj.loopOut < 0) {
                        const auto step = d.rate.value * d.source.sourceRate / p.outputRate;
                        const auto distance = static_cast<double>(d.source.frames) - position;
                        if (distance <= step * eofSlewFrames)
                            considerExit(static_cast<uint32_t>(std::ceil(distance / step)));
                    }
                }
            }
            // Only actual EQ or amplifying-trim contributions qualify the
            // channel. Muted/silent strips must not change dry peer headroom.
            if ((trim > 1 || (d.strip && d.strip->eqActive())) && mainLevel != 0) {
                eqLeft |= mainLevel * l != 0;
                eqRight |= mainLevel * r != 0;
            }
            if (candidate && !gap) {
                // Same deck order and pre-narrowing peer summand as raw.
                const auto ml = mainLevel * (fork ? wl : l), mr = mainLevel * (fork ? wr : r);
                wetLeft += ml; wetRight += mr;
                if (signedPair && counts(ml, mr)) ++wetSummands;
                if (fork && d.cueReturnFrame < 0 && !d.firstNonSilentRenderNanos)
                    candidate &= audible(mainLevel * l, mainLevel * r) == audible(mainLevel * wl, mainLevel * wr);
            }
            if (observePlayed && d.cueReturnFrame < 0 && &d <= &p.decks[1]) {
                const uint32_t slot = stemDeck ? 0 : 1;
                if (!contributionOffsets[slot] && mainLevel > 0) {
                    // Classify the summands at mix precision: a wide finite
                    // product can cancel with its peer before float egress.
                    const auto lMaster = mainLevel * l;
                    const auto rMaster = mainLevel * r;
                    contributes[slot] = counts(lMaster, rMaster);
                    // Raw Played facts may be reused only if the tentative
                    // return earns the very same first-summand witness.
                    if (fork && d.generation > wet->creditedGeneration[slot])
                        candidate &= contributes[slot] == counts(mainLevel * wl, mainLevel * wr);
                }
            }
            // Count only real resident A taps at the settled master gain.
            // Phones alone cannot qualify, and digital silence is valid PCM.
            if (stemDeck && vacantGain > 0 && mainLevel == vacantGain && d.rate.value > 0)
                ++vacantCovered;
            if (route != MasterRoute::Unavailable) {
                const uint32_t slot = stemDeck ? 0 : 1; // eligibility excluded additional decks
                // Use the actual master summand and its admitted taps, never
                // sample magnitude (digital silence is PCM).
                if (slot == selected ? mainLevel > 0 && d.rate.value > 0 : mainLevel == 0) ++covered[slot];
            }
            if (aEndEligible) {
                if (stemDeck && mainLevel > 0 && d.rate.value > 0 && aForward == frame) ++aForward;
                if (&d == &p.decks[1] && mainLevel == 0 && mutedPeerPrefix == frame) ++mutedPeerPrefix;
            }
            // Borrow the same resident frame/filter result; no second DSP
            // invocation, cursor advance or master attenuation.
            if (cue && d.cueSelected) {
                cueLeft += l;
                cueRight += r;
                if (candidate && wet->tentativeCue) {
                    wetCueLeft += fork ? wl : l;
                    wetCueRight += fork ? wr : r;
                }
            }
            if (d.cueReturnFrame < 0 && !d.firstNonSilentRenderNanos && output &&
                audible(mainLevel * l, mainLevel * r))
                d.firstNonSilentRenderNanos = now;
            d.cursor = p.steppedCursor(d, position, d.rate.value);
            if (d.dj.loopOut >= 0) d.atEnd = false;
            else if (d.source.frames && d.cursor >= static_cast<double>(d.source.frames)) {
                d.cursor = static_cast<double>(d.source.frames);
                // Both resident taps were consumed from before true decoded EOF.
                // Do not reuse generic EOF: it also marks sought endpoints and
                // scratch crossings. Capture this source, never overlap dominance.
                if (!d.atEnd && !d.scratching && d.cueReturnFrame < 0 && d.rate.value > 0) {
                    ++d.naturalEndCount;
                    d.naturalEndGeneration = d.generation;
                    d.naturalEndIdentity = d.source.identity;
                    d.naturalEndTraversalRevision = d.traversalRevision;
                    d.naturalEndOutputStreamEpoch = outputStreamEpoch;
                    if (output && p.naturalCut.gate && &d==&p.decks[p.naturalCut.out] &&
                        d.generation==p.naturalCut.outGeneration && d.traversalRevision==p.naturalCut.outTraversal) {
                        // A callback boundary can apply new PCM windows before the
                        // first incoming frame. Readiness must already hold at EOF;
                        // the next frame revalidates it but cannot create eligibility.
                        if (p.naturalPair(p.naturalCut)) {
                            p.naturalCut.crossing=d.naturalEndCount;
                            p.naturalCut.outputEpoch=outputStreamEpoch;
                        } else p.naturalCut={};
                    }
                    if (aEndEligible && stemDeck && aForward == frame + 1) crossing = frame + 1;
                }
                if (!d.atEnd) { ++d.eofCount; d.atEnd = true; d.endpointEofSeekSequence = 0; }
                if (!d.scratching) d.playing = false;
            } else {
                d.cursor = std::max(0.0, d.cursor); d.atEnd = false;
            }
        }
        if(advanceBoundary)++p.boundary.elapsed;
        if(p.schedule && p.schedule->hasPreservedTempo) {
            left=std::isfinite(left)?std::clamp(left,-1.,1.):0;
            right=std::isfinite(right)?std::clamp(right,-1.,1.):0;
        }
        if (output) {
            if (signedTaps == 2 && std::isfinite(left) && std::isfinite(right)) {
                // Resident digital zero bridges an envelope run (e.g. a sine
                // zero crossing), but only two actual summands may be scaled.
                const bool scale = signedSummands == 2;
                const auto peak = std::max(std::abs(left), std::abs(right));
                overlap[overlapCount++] = {left, right, scale && peak > 1 ? 1 / peak : 1.,
                                           exitFrames, scale, eqLeft, eqRight, {contributes[0], contributes[1]}};
                if (overlapCount == overlap.size()) flushOverlap(frame + 1);
            } else {
                if (overlapCount) flushOverlap(frame);
                if (p.overlapGain != 1) resetOverlap();
                writeMaster(frame, left, right, eqLeft, eqRight, contributes);
            }
            const auto offset = static_cast<std::size_t>(frame) * 2;
            if (candidate) {
                const auto wl = gap ? static_cast<float>(left) : static_cast<float>(wetLeft);
                const auto wr = gap ? static_cast<float>(right) : static_cast<float>(wetRight);
                candidate = renderedWet == wetMask && std::isfinite(wl) && std::isfinite(wr) &&
                    std::isfinite(left) && std::isfinite(right) &&
                    // Solo (including a paused or muted signed peer) has no
                    // overlap limiter. Keep finite solo headroom on either bus;
                    // refuse to substitute an unprotected overlapping sum.
                    (signedSummands != 2 || (p.overlapGain == 1 && std::max(std::abs(left), std::abs(right)) <= 1)) &&
                    (wetSummands != 2 || (p.overlapGain == 1 && std::max(std::abs(wetLeft), std::abs(wetRight)) <= 1));
                if (candidate) {
                    wet->tentativeMaster[offset] = wl; wet->tentativeMaster[offset + 1] = wr;
                    if (wet->tentativeCue) {
                        wet->tentativeCue[offset] = toBoundedFloat(gap ? cueLeft : wetCueLeft);
                        wet->tentativeCue[offset + 1] = toBoundedFloat(gap ? cueRight : wetCueRight);
                    }
                    endedInGap = gap;
                    if (!gap) wetThrough = frame + 1;
                }
            }
        }
        if (cue) {
            const auto offset = static_cast<std::size_t>(frame) * 2;
            // Bound only the final narrowing, after all unity taps can cancel.
            cue[offset] = toBoundedFloat(cueLeft);
            cue[offset + 1] = toBoundedFloat(cueRight);
        }
    }
    if (overlapCount) flushOverlap(frames);
    // A monitor preference must not hide a live cue tail from handback.
    if (observeEnd && (startedEnded || crossing)) {
        for (uint32_t frame = startedEnded ? 0 : crossing; frame < frames; ++frame) {
            const auto offset = static_cast<std::size_t>(frame) * 2;
            silentEndTail &= output[offset] == 0 && output[offset + 1] == 0 &&
                cue[offset] == 0 && cue[offset + 1] == 0;
        }
    }
    // Only now is every protected master sample final. Advance one ramp per
    // frame for both candidate returns, never another deck or filter pass.
    auto& blend = p.decks[0].cueBlend;
    if (cue && output && (blend.value != 0 || blend.remaining)) {
        for (uint32_t frame = 0; frame < frames; ++frame) {
            blend.advance();
            const auto share = blend.value;
            if (!share && !blend.remaining) break;
            const auto mix = [&](float* phones, const float* master) {
                for (auto i = size_t{frame} * 2; i < size_t{frame} * 2 + 2; ++i) {
                    const double main = std::isfinite(master[i]) ? master[i] : 0;
                    phones[i] = toBoundedFloat((1 - share) * phones[i] + share * main);
                }
            };
            mix(cue, output);
            if (candidate && wet->tentativeCue) mix(wet->tentativeCue, wet->tentativeMaster);
        }
    }
    // Installed pages cannot change inside a pull. The global gap ends that
    // recursive branch; seed the next attack from the continuing raw strips.
    if (candidate && endedInGap) {
        for (unsigned i = 0; i < 2; ++i) if (wetMask & (1U << i)) {
            if (p.decks[i].strip) p.wetStrips[i] = p.decks[i].strip;
            else p.wetStrips[i].emplace();
        }
    }
#ifdef SOUNDQ_TRANSPORT_TEST_BARRIERS
    test::barrier(2); // All PCM reads finished, receipt not yet published.
#endif
    p.renderedFrames += frames;
    p.publish();
#ifdef SOUNDQ_TRANSPORT_TEST_BARRIERS
    test::barrier(3); // Snapshot visible; structural retirement is still withheld.
#endif
    // FIFO capacity release is not PCM retirement. Complete only after every
    // sample read from this block, and never copy the mixed move-lane maximum.
    p.completedStructural.store(p.consumedStructuralSequence, std::memory_order_release);
    if (meters) {
        meters->span = {outputStreamEpoch, p.consumedStructuralSequence,
                        p.renderedFrames - frames, p.renderedFrames, {}};
        for (unsigned i = 0; i < 2; ++i) {
            const auto& d = p.decks[i];
            meters->span.slots[i] = {d.source.identity, d.generation, d.traversalRevision};
        }
    }
    if (wet) {
        wet->span = {};
        wet->alternateEnd = 0;
        if (candidate) {
            // Ordinary decoded EOF is not a resumable coverage gap.
            for (unsigned i = 0; i < 2; ++i) if ((wetMask & (1U << i)) && !p.decks[i].playing) candidate = false;
            if (candidate) {
                wet->span = {outputStreamEpoch, p.consumedStructuralSequence,
                    p.renderedFrames - frames, p.renderedFrames, {scope->slots[0].key, scope->slots[1].key}};
                if (wetThrough) wet->alternateEnd = wet->span.firstFrame + wetThrough;
            }
        }
    }
    if (played) {
        *played = {outputStreamEpoch, p.consumedStructuralSequence, p.renderedFrames - frames, p.renderedFrames, {}};
        for (uint32_t slot = 0; slot < 2; ++slot) {
            if (!contributionOffsets[slot]) continue;
            const auto& d = p.decks[slot];
            played->slots[slot] = {{d.source.identity, d.generation, d.traversalRevision},
                                   d.assignmentSequence, contributionOffsets[slot]};
        }
    }
    if (chunk) {
        *chunk = {};
        if (route != MasterRoute::Unavailable && covered[selected] == frames && p.decks[selected].playing &&
            (!peerPlaying || covered[1 - selected] == frames)) {
            *chunk = {outputStreamEpoch, p.consumedStructuralSequence, p.renderedFrames, route, {}};
            for (uint32_t i = 0; i < 2; ++i) {
                const auto& d = p.decks[i];
                chunk->slots[i] = {d.source.identity, d.generation, d.traversalRevision};
            }
        }
        if (vacantGain > 0 && vacantCovered == frames && a.playing && a.cursor > 0 && a.residentAt(a.cursor))
            chunk->vacantA = {outputStreamEpoch, p.consumedStructuralSequence, p.renderedFrames - frames,
                             p.renderedFrames, {a.source.identity, a.generation, a.traversalRevision},
                             p.decks[1].generation, vacantGain};
        if (observeEnd) {
            auto& ended = chunk->natural;
            ended.span = {outputStreamEpoch, p.consumedStructuralSequence,
                          p.renderedFrames - frames, p.renderedFrames, {}};
            for (uint32_t i = 0; i < 2; ++i) {
                const auto& d = p.decks[i];
                ended.span.slots[i] = {d.source.identity, d.generation, d.traversalRevision};
            }
            if (aEndEligible) {
                // Require B's resident mute through A's crossing tap, inclusive.
                // After it, actual silence on both buses suffices even if B ends.
                if (crossing && (!endPeerPlaying || mutedPeerPrefix >= crossing) && silentEndTail && atNaturalEnd()) {
                    chunk->naturalPhase = NaturalAPhase::Crossing;
                    ended.crossingFrame = ended.span.firstFrame + crossing;
                    ended.eofCount = a.naturalEndCount;
                } else if (!crossing && aForward == frames && a.playing &&
                           (!endPeerPlaying || (mutedPeerPrefix == frames && p.decks[1].playing))) {
                    // A peer stopping on the last prefix tap cannot appear
                    // inactive in the next pull of this same device quantum.
                    chunk->naturalPhase = NaturalAPhase::Prefix;
                }
            } else if (startedEnded && silentEndTail && atNaturalEnd()) {
                chunk->naturalPhase = NaturalAPhase::Silence;
                ended.eofCount = a.naturalEndCount;
            }
        }
    }
}

bool Engine::snapshot(Snapshot& destination) const noexcept {
    std::array<uint64_t, snapshotWords> data{};
    // An unchanged structural sequence is not an ACK for a newer block.
    if (!impl_->publication.load(data)) return false;
    Snapshot result;
    result.renderedFrames = data[0]; result.appliedSequence = data[1];
    result.lastGestureEventNanos = data[2]; result.lastGestureAppliedFrame = data[3];
    result.refusedCommands = data[4];
    constexpr auto at=5+4*deckWords;
    result.scheduleRevision=data[at]; result.globalFrame=data[at+1]; result.durationFrames=data[at+2];
    result.schedulePlaying=(data[at+3]&1U)!=0; result.scheduleBuffering=(data[at+3]&2U)!=0; result.scheduleEnded=data[at+4]!=0;
    result.latencyCount=data[at+5];result.movesCoalesced=data[at+6];result.syncReschedules=data[at+7];
    for(size_t i=0;i<64;++i)result.latency[i]={data[at+8+3*i],data[at+9+3*i],data[at+10+3*i]};
    for (std::size_t i = 0; i < 4; ++i) {
        auto& d = result.decks[i]; const auto at = 5 + i * deckWords;
        d.generation = data[at]; d.identity = data[at + 1]; d.boundaryGain=number(data[at+24]);
        d.sourceFrame = number(data[at + 2]); d.rate = number(data[at + 3]);
        d.playing = data[at + 4] != 0; d.scratching = data[at + 5] != 0;
        d.gesture = data[at + 6]; d.eofCount = data[at + 7];
        d.traversalRevision=data[at+25]; d.naturalEndCount=data[at+26];
        d.naturalEndGeneration=data[at+27]; d.naturalEndIdentity=data[at+28];
        d.naturalEndTraversalRevision=data[at+29];
        d.firstNonSilentRenderNanos=data[at+30];
        d.naturalEndOutputStreamEpoch=data[at+31];
        d.appliedSeekSequence=data[at+32];
        d.endpointEofSeekSequence=data[at+33];
        d.signedStemBinding = data[at+40]; d.signedStemTraversal = data[at+41];
        d.signedStemFirst = data[at+42]; d.signedStemEnd = data[at+43];
        d.performance = {data[at+34], static_cast<PerformanceResult>(data[at+35]),
                         number(data[at+36]), number(data[at+37])};
        d.appliedPlaySequence=data[at+38];
        d.cueReturnFrame = number(data[at+39]);
        d.missingPcmFrames = data[at + 8]; d.residentPages = static_cast<uint32_t>(data[at + 9]);
        d.nominalSourceFrame=number(data[at+10]);d.lastMoveEventNanos=data[at+11];d.lastMoveAppliedNanos=data[at+12];d.lastMoveSequence=data[at+13];d.heldZero=data[at+14]!=0;
        d.syncReference=data[at+15];d.syncBeats=static_cast<uint32_t>(data[at+16]);d.syncState=static_cast<uint32_t>(data[at+17]);d.syncPhaseErrorFrames=number(data[at+18]);d.demandSourceFrame=number(data[at+19]);d.syncBoundaryFrame=data[at+20];d.processingEpoch=data[at+21];d.effectiveBpm=number(data[at+22]);d.tempoGeneration=data[at+23];
    }
    result.tempoApplied=data[stemAt-2];result.tempoTerminal=data[stemAt-1];
    result.stem={data[stemAt],data[stemAt+1],data[stemAt+2],static_cast<StemResult>(data[stemAt+3])};
    result.stem.windowSequence=data[stemAt+4];result.stem.windowApplied=data[stemAt+5];
    result.stem.windowFirst=data[stemAt+6];result.stem.windowEnd=data[stemAt+7];result.stem.revoked=data[stemAt+8]!=0;
    result.mixer = {data[mixerAt], data[mixerAt + 1], static_cast<MixerResult>(data[mixerAt + 2])};
    result.naturalHandoff={data[naturalAt],data[naturalAt+1],data[naturalAt+2],data[naturalAt+3],data[naturalAt+4]};
    result.naturalHandoffPending=data[naturalAt+5];
    destination = result;
    return true;
}
} // namespace soundq::transport
