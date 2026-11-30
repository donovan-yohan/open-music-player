#include "soundq_transport.hpp"

#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <string_view>
#include <thread>
#include <vector>

#ifdef NDEBUG
#error "The PFL callback oracle requires assertions"
#endif

namespace soundq::transport::test {
extern std::atomic<unsigned> holdStage, reachedStage;
}

namespace {
using namespace soundq::transport;
using Stereo = std::array<float, 2>;
constexpr uint32_t rate = 48000, extent = 16384, ramp = 480;
constexpr uint64_t epoch = 37;
constexpr MixerAssignment a{101, 1}, b{202, 1};
constexpr MixerPair pair{a, b};
constexpr Stereo silence{};

#define CHECK(test) do { if (!(test)) { \
    std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #test); std::abort(); \
} } while (false)

Stereo pcm(uint32_t slot, uint32_t frame) {
    // Both channels, neither channel symmetric; frame coordinates matter.
    const auto n = static_cast<float>(frame);
    if (slot == 0) return {.125f + n / 131072, -.25f + n / 262144};
    return {-.375f + n / 262144, .5f - n / 131072};
}
Stereo sum(Stereo l, Stereo r) { return {l[0] + r[0], l[1] + r[1]}; }

struct Block {
    explicit Block(uint32_t frames) : master(frames * 2 + 2, -99), cue(master) {}
    float* masterOut() { return master.data() + 1; }
    float* cueOut() { return cue.data() + 1; }
    void bounds() const {
        CHECK(master.front() == -99 && master.back() == -99);
        CHECK(cue.front() == -99 && cue.back() == -99);
    }
    std::vector<float> master, cue;
};
void sample(const std::vector<float>& buffer, uint32_t i, Stereo expected, const char* bus) {
    const auto* got = buffer.data() + 1 + 2 * i;
    if (std::memcmp(got, expected.data(), sizeof(float) * 2) != 0) {
        std::fprintf(stderr, "%s frame %u: got (%a, %a), expected (%a, %a)\n", bus, i,
                     got[0], got[1], expected[0], expected[1]);
        std::abort();
    }
}

bool sameBytes(const std::vector<float>& lhs, const std::vector<float>& rhs) {
    return lhs.size() == rhs.size() && std::memcmp(lhs.data(), rhs.data(), lhs.size() * sizeof(float)) == 0;
}

struct Fixture {
    std::array<std::vector<float>, 2> sources;
    Engine engine{rate};
    uint64_t sequence = 0;
    uint64_t next() { return ++sequence; }
    explicit Fixture(bool signedPerformance = false, Stereo (*sourceSample)(uint32_t, uint32_t) = pcm) {
        for (uint32_t slot = 0; slot < sources.size(); ++slot) {
            auto& dest = sources[slot];
            dest.resize(2 * extent);
            for (uint32_t i = 0; i < extent; ++i) {
                const auto s = sourceSample(slot, i);
                dest[2 * i] = s[0]; dest[2 * i + 1] = s[1];
            }
        }
        assign(0, a, signedPerformance);
        assign(1, b, signedPerformance);
        command(0, a, Operation::Play);
        command(1, b, Operation::Play);
    }
    PcmWindow window(uint32_t slot) const { return {{{{sources[slot].data(), 0, extent}}}, 1}; }
    void assign(uint32_t slot, MixerAssignment key, bool signedPerformance = false) {
        CHECK(engine.assignPaged(slot, next(), key.generation,
                                 {extent, rate, key.identity, 1, signedPerformance}, window(slot)));
    }
    void command(uint32_t slot, MixerAssignment key, Operation op, double value = 0, uint64_t gesture = 0) {
        Command c;
        c.deck = slot; c.operation = op; c.sequence = next(); c.generation = key.generation;
        c.expectedIdentity = key.identity; c.value = value; c.gesture = gesture;
        CHECK(engine.submit(c));
    }
    void select(MixerDeck slot, MixerAssignment key, bool enabled, uint64_t stream = epoch) {
        CHECK(engine.setMixerCue(next(), stream, slot, key, enabled));
    }
    void fader(MixerDeck slot, MixerAssignment key, double gain) {
        CHECK(engine.setMixerFader(next(), epoch, slot, key, gain));
    }
    Snapshot state() const {
        Snapshot value;
        CHECK(engine.snapshot(value));
        return value;
    }
    void ack(uint64_t seq, MixerResult result = MixerResult::Applied, uint64_t stream = epoch) const {
        CHECK(engine.completedStructuralSequence() == seq);
        const auto receipt = state().mixer;
        CHECK(receipt.sequence == seq && receipt.outputStreamEpoch == stream && receipt.result == result);
    }
    Block render(uint32_t frames, uint64_t stream = epoch, bool withCue = true) {
        Block out(frames);
        if (withCue) engine.renderOutputWithCue(out.masterOut(), out.cueOut(), frames, stream);
        else engine.renderOutput(out.masterOut(), frames, stream);
        out.bounds();
        return out;
    }
    void exact(uint32_t frames, unsigned masterMask, unsigned cueMask, uint64_t stream = epoch) {
        const auto before = state();
        const auto out = render(frames, stream);
        for (uint32_t i = 0; i < frames; ++i) {
            const auto expected = [&](unsigned mask) {
                return sum(mask & 1 ? pcm(0, static_cast<uint32_t>(before.decks[0].sourceFrame) + i) : silence,
                           mask & 2 ? pcm(1, static_cast<uint32_t>(before.decks[1].sourceFrame) + i) : silence);
            };
            sample(out.master, i, expected(masterMask), "master");
            sample(out.cue, i, expected(cueMask), "cue");
        }
    }
};

void finiteHeadphoneEgress() {
    constexpr float peak = std::numeric_limits<float>::max();
    // Two independently resident streams and a literal both-selected oracle.
    // Begin the extreme samples after both master faders have settled at zero.
    static constexpr Stereo cases[][3] = {
        {{peak, -peak}, {peak, -peak}, {peak, -peak}},
        {{-peak, peak}, {-peak, peak}, {-peak, peak}},
        {{peak, -peak}, {-peak, peak}, silence},
        {{peak, peak}, {peak, -peak / 2}, {peak, peak / 2}},
        {{-peak, peak}, {peak / 2, peak}, {-peak / 2, peak}},
        {{peak / 2, -peak / 2}, {peak / 2, -peak / 2}, {peak, -peak}},
        {{2, -4}, {.25f, -.5f}, {2.25f, -4.5f}},
        {{.125f, -.25f}, {-.375f, .5f}, {-.25f, .25f}},
    };
    constexpr uint32_t count = sizeof cases / sizeof cases[0];
    Fixture f(false, [](uint32_t slot, uint32_t frame) {
        return frame < ramp ? pcm(slot, frame) : cases[(frame - ramp) % count][slot];
    });
    f.render(0);
    f.fader(MixerDeck::A, a, 0);
    f.fader(MixerDeck::B, b, 0);
    f.render(ramp);
    f.ack(f.sequence);

    const auto check = [&](uint32_t column) {
        const auto before = f.state();
        const auto out = f.render(count);
        f.ack(f.sequence);
        const auto after = f.state();
        CHECK(after.renderedFrames == before.renderedFrames + count);
        for (uint32_t slot = 0; slot < 2; ++slot) {
            const auto& d = after.decks[slot];
            const auto key = slot == 0 ? a : b;
            CHECK(d.identity == key.identity && d.generation == key.generation);
            CHECK(d.playing && d.residentPages == 1 && !d.missingPcmFrames);
            CHECK(d.sourceFrame == before.decks[slot].sourceFrame + count);
        }
        for (uint32_t i = 0; i < count; ++i) sample(out.master, i, silence, "muted master");
        bool allFinite = true;
        for (uint32_t i = 0; i < count * 2; ++i) {
            const auto value = out.cue[i + 1];
            if (!std::isfinite(value)) {
                std::fprintf(stderr, "non-finite phones: frame %u channel %u: %a\n", i / 2, i % 2, value);
                allFinite = false;
            }
        }
        CHECK(allFinite);
        for (uint32_t i = 0; i < count; ++i) sample(out.cue, i, cases[i][column], "phones");
    };

    f.select(MixerDeck::A, a, true);
    check(0); // A alone: proves the source actually yields extreme finite taps.
    f.select(MixerDeck::A, a, false);
    f.select(MixerDeck::B, b, true);
    check(1); // B alone: same retained B window and playback.
    f.select(MixerDeck::A, a, true);
    check(2); // Both selected: same-sign overflow and opposing cancellation.
    std::puts("finite phones at float limits, bit-exact cancellation/single taps/ordinary audio, muted master");
}

void routing() {
    Fixture dual, stereo;
    const auto check = [&](uint32_t frames, unsigned masterMask, unsigned cueMask) {
        const auto before = dual.state();
        const auto split = dual.render(frames);
        const auto legacy = stereo.render(frames, epoch, false);
        CHECK(sameBytes(split.master, legacy.master));
        for (uint32_t i = 0; i < frames; ++i) {
            const auto x = pcm(0, static_cast<uint32_t>(before.decks[0].sourceFrame) + i);
            const auto y = pcm(1, static_cast<uint32_t>(before.decks[1].sourceFrame) + i);
            sample(split.master, i, sum(masterMask & 1 ? x : silence, masterMask & 2 ? y : silence), "master");
            sample(split.cue, i, sum(cueMask & 1 ? x : silence, cueMask & 2 ? y : silence), "cue");
        }
        const auto after = dual.state(), other = stereo.state();
        CHECK(after.renderedFrames == before.renderedFrames + frames && after.renderedFrames == other.renderedFrames);
        for (uint32_t i = 0; i < 2; ++i) {
            CHECK(after.decks[i].sourceFrame == before.decks[i].sourceFrame + frames);
            CHECK(after.decks[i].sourceFrame == other.decks[i].sourceFrame);
            CHECK(after.decks[i].traversalRevision == before.decks[i].traversalRevision);
        }
    };
    dual.render(1); stereo.render(1, epoch, false); // Consume assignments.
    check(17, 3, 0);
    dual.select(MixerDeck::A, a, true);
    check(29, 3, 1);
    dual.ack(dual.sequence);
    for (auto* f : {&dual, &stereo}) {
        CHECK(f->engine.setMixerCrossfader(f->next(), epoch, pair, 1));
    }
    const auto sweepStart = static_cast<uint32_t>(dual.state().decks[0].sourceFrame);
    const auto sweepingAwayA = dual.render(ramp);
    const auto legacyAwayA = stereo.render(ramp, epoch, false);
    CHECK(sameBytes(sweepingAwayA.master, legacyAwayA.master));
    for (uint32_t i = 0; i < ramp; ++i) sample(sweepingAwayA.cue, i, pcm(0, sweepStart + i), "cue during crossfade");
    check(31, 2, 1);
    for (auto* f : {&dual, &stereo}) {
        CHECK(f->engine.bypassMixerCrossfader(f->next(), epoch, pair));
        f->fader(MixerDeck::A, a, 0);
    }
    CHECK(sameBytes(dual.render(ramp).master, stereo.render(ramp, epoch, false).master));
    check(31, 2, 1);
    dual.select(MixerDeck::B, b, true);
    check(7, 2, 3);
    dual.select(MixerDeck::A, a, false);
    check(37, 2, 2);
    for (auto* f : {&dual, &stereo}) {
        CHECK(f->engine.setMixerCrossfader(f->next(), epoch, pair, 0));
        f->fader(MixerDeck::A, a, 1);
    }
    const auto sweepingAwayB = dual.render(ramp);
    const auto legacyAwayB = stereo.render(ramp, epoch, false);
    CHECK(sameBytes(sweepingAwayB.master, legacyAwayB.master));
    check(13, 1, 2);
    for (auto* f : {&dual, &stereo}) {
        CHECK(f->engine.bypassMixerCrossfader(f->next(), epoch, pair));
        f->fader(MixerDeck::B, b, 0);
    }
    CHECK(sameBytes(dual.render(ramp).master, stereo.render(ramp, epoch, false).master));
    check(13, 1, 2);
    dual.select(MixerDeck::B, b, false);
    check(19, 1, 0);
    dual.ack(dual.sequence);
    std::puts("exact both directions, dual sum, immediate toggles and legacy master parity");
    finiteHeadphoneEgress();
}

void filterAndStarvation() {
    for (uint32_t slot = 0; slot < 2; ++slot) {
        Fixture dual, stereo;
        const auto selected = static_cast<MixerDeck>(slot), other = static_cast<MixerDeck>(1 - slot);
        const auto key = slot == 0 ? a : b, peer = slot == 0 ? b : a;
        dual.select(selected, key, true);
        dual.fader(selected, key, 0);
        dual.command(slot, key, Operation::SetGain, 0); // Also before transport attenuation.
        stereo.fader(other, peer, 0);
        for (auto* f : {&dual, &stereo})
            CHECK(f->engine.setMixerFilter(f->next(), epoch, selected, key, slot == 0 ? -1 : 1));
        dual.render(ramp); stereo.render(ramp, epoch, false);
        const auto check = [&](uint32_t count, bool missing) {
            const auto before = dual.state();
            const auto out = dual.render(count), ref = stereo.render(count, epoch, false);
            // The other Engine has the same filter history but renders the selected
            // deck only to master at unity; any extra DSP tick breaks byte parity.
            CHECK(sameBytes(out.cue, ref.master));
            const auto start = static_cast<uint32_t>(before.decks[slot].sourceFrame);
            const auto peerStart = static_cast<uint32_t>(before.decks[1 - slot].sourceFrame);
            bool differentFromDry = false;
            for (uint32_t i = 0; i < count; ++i) {
                const auto dry = pcm(slot, start + i);
                sample(out.master, i, pcm(1 - slot, peerStart + i), "filtered master peer");
                if (missing) sample(out.cue, i, silence, "missing PFL");
                else if (std::memcmp(out.cue.data() + 1 + 2 * i, dry.data(), 2 * sizeof(float))) differentFromDry = true;
            }
            const auto after = dual.state();
            CHECK(after.decks[slot].sourceFrame == start + (missing ? 0 : count));
            CHECK(after.decks[slot].missingPcmFrames == before.decks[slot].missingPcmFrames + (missing ? count : 0));
            if (!missing) CHECK(differentFromDry);
        };
        check(91, false);
        for (auto* f : {&dual, &stereo}) CHECK(f->engine.publishWindow(slot, f->next(), key.generation, {}));
        check(13, true);
        for (auto* f : {&dual, &stereo})
            CHECK(f->engine.publishWindow(slot, f->next(), key.generation, f->window(slot)));
        check(131, false);
        CHECK(dual.engine.setMixerFilter(dual.next(), epoch, selected, key, 0));
        dual.render(ramp);
        dual.exact(31, 1U << (1 - slot), 1U << slot);
        dual.select(selected, key, false);
        dual.exact(17, 1U << (1 - slot), 0);
    }
    std::puts("post-filter once, pre-transport gain, no starvation tail, exact dry and off for both decks");
}

void ownership() {
    Fixture f;
    f.render(0);
    f.select(MixerDeck::A, a, true);
    f.select(MixerDeck::B, b, true);
    f.exact(11, 3, 3);
    f.ack(f.sequence);
    const auto vacantSequence = f.sequence + 1;
    CHECK(!f.engine.setMixerCue(vacantSequence, epoch, MixerDeck::A, b, false));
    CHECK(!f.engine.setMixerCue(vacantSequence, epoch, MixerDeck::A, {a.identity, 2}, false));
    CHECK(!f.engine.setMixerCue(vacantSequence, 0, MixerDeck::A, a, false));
    CHECK(!f.engine.setMixerCue(vacantSequence, epoch, static_cast<MixerDeck>(2), b, false));
    CHECK(!f.engine.setMixerCue(f.sequence, epoch, MixerDeck::A, a, false));
    f.exact(7, 3, 3);
    f.ack(f.sequence);

    f.select(MixerDeck::B, b, false, epoch - 1); // Producer queues; callback refuses the stale output.
    f.exact(13, 3, 3);
    f.ack(f.sequence, MixerResult::Refused, epoch - 1);
    CHECK(f.state().appliedSequence == f.sequence - 1);

    // Apply a valid old enable in the same FIFO prefix as same-source replacement.
    f.select(MixerDeck::A, a, true);
    const auto old = f.sequence;
    CHECK(f.engine.unassign(0, f.next(), a.generation));
    constexpr MixerAssignment a2{a.identity, 2};
    f.assign(0, a2);
    f.command(0, a2, Operation::Play);
    CHECK(!f.engine.setMixerCue(f.sequence + 1, epoch, MixerDeck::A, a, true));
    const auto beforeReplaceB = static_cast<uint32_t>(f.state().decks[1].sourceFrame);
    const auto replacement = f.render(17);
    for (uint32_t i = 0; i < 17; ++i) {
        const auto peer = pcm(1, beforeReplaceB + i);
        sample(replacement.master, i, sum(pcm(0, i), peer), "replacement master");
        sample(replacement.cue, i, peer, "only retained B cue");
    }
    CHECK(f.state().mixer.sequence == old && f.engine.completedStructuralSequence() == f.sequence);
    f.select(MixerDeck::A, a2, true);
    f.exact(19, 3, 3);
    f.ack(f.sequence);

    CHECK(f.engine.unassign(1, f.next(), b.generation));
    CHECK(!f.engine.setMixerCue(f.sequence + 1, epoch, MixerDeck::B, b, true));
    CHECK(!f.engine.setMixerCue(f.sequence + 1, epoch, MixerDeck::B, {0, b.generation}, true));
    f.exact(11, 1, 1);
    f.select(MixerDeck::A, a2, true);
    f.exact(13, 1, 0, epoch + 1);
    f.ack(f.sequence, MixerResult::Refused, epoch);
    f.select(MixerDeck::A, a2, true, epoch + 1);
    f.exact(17, 1, 1, epoch + 1);
    f.ack(f.sequence, MixerResult::Applied, epoch + 1);
    f.select(MixerDeck::A, a2, false, epoch + 1);
    f.engine.render(nullptr, 0);
    f.ack(f.sequence, MixerResult::Refused, epoch + 1);
    f.exact(17, 1, 0, epoch + 2);
    std::puts("producer exact key and replay refusal, callback epoch refusal, peer survives replacement, retirement and rearm");
}

void waitFor(unsigned stage) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (test::reachedStage.load(std::memory_order_acquire) != stage) {
        CHECK(std::chrono::steady_clock::now() < deadline);
        std::this_thread::yield();
    }
}
void fifo() {
    Fixture f;
    f.render(0);
    const auto initial = f.sequence;
    test::reachedStage.store(0);
    test::holdStage.store(1);
    Block old(17);
    std::thread callback([&] { f.engine.renderOutputWithCue(old.masterOut(), old.cueOut(), 17, epoch); });
    waitFor(1);
    f.select(MixerDeck::A, a, true);
    CHECK(f.engine.completedStructuralSequence() == initial);
    test::holdStage.store(0, std::memory_order_release);
    callback.join();
    old.bounds();
    for (uint32_t i = 0; i < 17; ++i) {
        sample(old.master, i, sum(pcm(0, i), pcm(1, i)), "captured master");
        sample(old.cue, i, silence, "captured old cue");
    }
    CHECK(f.engine.completedStructuralSequence() == initial);

    test::reachedStage.store(0);
    test::holdStage.store(3);
    Block fresh(13);
    std::thread publish([&] { f.engine.renderOutputWithCue(fresh.masterOut(), fresh.cueOut(), 13, epoch); });
    waitFor(3);
    fresh.bounds();
    const auto settled = f.state();
    CHECK(settled.renderedFrames == 30 && settled.mixer.sequence == f.sequence);
    for (uint32_t i = 0; i < 13; ++i) sample(fresh.cue, i, pcm(0, 17 + i), "rendered before structural ACK");
    CHECK(f.engine.completedStructuralSequence() == initial);
    test::holdStage.store(0, std::memory_order_release);
    publish.join();
    f.ack(f.sequence);

    for (uint32_t i = 0; i < 63; ++i) f.command(0, a, Operation::SetGain, 1);
    f.select(MixerDeck::B, b, true); // Exactly one slot left.
    const auto full = f.sequence;
    CHECK(!f.engine.setMixerCue(full + 1, epoch, MixerDeck::A, a, false));
    f.exact(7, 3, 3);
    f.ack(full);
    f.select(MixerDeck::A, a, false); // Retry the same not-admitted sequence.
    f.exact(11, 3, 2);
    f.ack(full + 1);
    std::puts("one FIFO slot, full refusal, captured-block isolation and post-block ACK");
}

Stereo fractional(uint32_t slot, double position) {
    const auto i = static_cast<uint32_t>(position);
    const auto x = pcm(slot, i), y = pcm(slot, i + 1);
    const auto f = position - i;
    return {static_cast<float>(x[0] + f * (y[0] - x[0])), static_cast<float>(x[1] + f * (y[1] - x[1]))};
}

void scratch() {
    Fixture f(true);
    f.render(0);
    f.command(0, a, Operation::Pause);
    f.command(0, a, Operation::Seek, 2048.5);
    f.fader(MixerDeck::A, a, 0);
    f.select(MixerDeck::A, a, true);
    f.exact(ramp, 2, 0);
    CHECK(f.state().decks[0].sourceFrame == 2048.5);
    // A stopped platter must not repeat DC just because its PFL is selected.
    constexpr uint64_t gesture = 55;
    f.command(0, a, Operation::BeginScratchHeld, 0, gesture);
    f.exact(9, 2, 0);
    CHECK(f.state().decks[0].heldZero);
    CHECK(f.engine.move({0, a.generation, gesture, f.next(), 1, -.5}));
    f.render(31); f.render(97); // One 128-frame smoothing ramp across a block seam.
    const auto before = f.state();
    CHECK(before.decks[0].scratching && before.decks[0].rate == -.5);
    // Negative ramp consumes (1 + ... + 128) / 256 source frames.
    constexpr double reverseStart = 2048.5 - (128 * 129 / 2) / 256.0;
    CHECK(before.decks[0].sourceFrame == reverseStart);
    const auto reverse = f.render(37);
    for (uint32_t i = 0; i < 37; ++i) {
        sample(reverse.master, i, pcm(1, static_cast<uint32_t>(before.decks[1].sourceFrame) + i), "master scratching peer");
        sample(reverse.cue, i, fractional(0, reverseStart - .5 * i), "reverse PFL at unity");
    }
    const auto after = f.state();
    CHECK(after.renderedFrames == before.renderedFrames + 37);
    CHECK(after.decks[0].sourceFrame == reverseStart - .5 * 37);
    CHECK(after.decks[1].sourceFrame == before.decks[1].sourceFrame + 37);
    CHECK(f.engine.move({0, a.generation, gesture, f.next(), 2, 0}));
    f.render(128);
    const auto held = f.state().decks[0].sourceFrame;
    f.exact(19, 2, 0);
    CHECK(f.state().decks[0].heldZero && f.state().decks[0].sourceFrame == held);
    f.command(0, a, Operation::EndScratch, 0, gesture);
    f.exact(13, 2, 0);
    CHECK(!f.state().decks[0].playing && f.state().decks[0].sourceFrame == held);
    std::puts("reverse fractional scratch PFL at unity, peer and shared clock exact, stationary hold silent");
}

void transportCueAndLoop() {
    Fixture f(true);
    f.render(0);
    f.command(0, a, Operation::Pause);
    f.command(0, a, Operation::HotCueJump, 32.25);
    const auto parked = f.sequence;
    f.exact(11, 2, 0);
    auto deck = f.state().decks[0];
    CHECK(deck.performance.sequence == parked && deck.performance.result == PerformanceResult::Applied);
    CHECK(!deck.playing && deck.sourceFrame == 32.25);
    f.select(MixerDeck::A, a, true);
    f.exact(7, 2, 0);
    deck = f.state().decks[0];
    CHECK(!deck.playing && deck.sourceFrame == 32.25 && deck.performance.sequence == parked);
    f.command(0, a, Operation::Play);
    f.command(0, a, Operation::LoopIn);
    f.render(4);
    f.command(0, a, Operation::LoopOut);
    const auto loop = f.sequence;
    const auto bStart = static_cast<uint32_t>(f.state().decks[1].sourceFrame);
    const auto looping = f.render(11);
    for (uint32_t i = 0; i < 11; ++i) {
        const auto s = fractional(0, 32.25 + i % 4);
        sample(looping.master, i, sum(s, pcm(1, bStart + i)), "loop master");
        sample(looping.cue, i, s, "loop PFL");
    }
    deck = f.state().decks[0];
    CHECK(deck.performance.sequence == loop && deck.performance.result == PerformanceResult::Applied);
    CHECK(deck.performance.loopIn == 32.25 && deck.performance.loopOut == 36.25);
    CHECK(deck.sourceFrame == 35.25);
    f.select(MixerDeck::A, a, false);
    const auto disabled = f.render(2);
    for (uint32_t i = 0; i < 2; ++i) sample(disabled.cue, i, silence, "disabled, loop stays active");
    deck = f.state().decks[0];
    CHECK(deck.sourceFrame == 33.25 && deck.performance.sequence == loop);
    f.command(0, a, Operation::HotCueJump, 70.5);
    const auto jumped = f.render(3);
    for (uint32_t i = 0; i < 3; ++i) {
        sample(jumped.master, i, sum(fractional(0, 70.5 + i), pcm(1, bStart + 13 + i)), "jumped master");
        sample(jumped.cue, i, silence, "hot cue does not enable PFL");
    }
    deck = f.state().decks[0];
    CHECK(deck.performance.sequence == f.sequence && deck.performance.result == PerformanceResult::Applied);
    CHECK(deck.playing && deck.sourceFrame == 73.5 && deck.performance.loopIn == -1 && deck.performance.loopOut == -1);
    std::puts("transport CUE and loop receipts, pause, wrap and position independent of headphone selection");
}

void optionalAndBypass() {
    // Schedule and bindings outlive the Engine even on early return.
    const std::array<float, 8> clipA{.5f, -.125f, .5f, -.125f, .5f, -.125f, .5f, -.125f};
    const std::array<float, 8> clipB{.125f, .25f, .125f, .25f, .125f, .25f, .125f, .25f};
    auto schedule = Schedule::compile(7, rate, {{21, 0, 0, 4, 0, 4, rate, 4, 0, 0, .5},
                                               {22, 1, 0, 4, 0, 4, rate, 4, 0, 0, 1}});
    CHECK(schedule);
    Fixture f;
    {
        Fixture only;
        only.select(MixerDeck::B, b, true);
        Block output(1);
        only.engine.renderOutputWithCue(nullptr, output.cueOut(), 1, epoch);
        sample(output.cue, 0, pcm(1, 0), "cue-only first sample");
        CHECK(only.state().decks[1].firstNonSilentRenderNanos == 0);
        only.exact(1, 3, 2);
        CHECK(only.state().decks[1].firstNonSilentRenderNanos != 0);
    }
    f.render(0, 0);
    f.exact(5, 3, 0, 0);
    f.select(MixerDeck::A, a, true);
    const auto legacy = f.render(13, epoch, false);
    for (uint32_t i = 0; i < 13; ++i) {
        sample(legacy.master, i, sum(pcm(0, 5 + i), pcm(1, 5 + i)), "ordinary stereo-only master");
        sample(legacy.cue, i, {-99, -99}, "legacy never writes cue");
    }
    f.ack(f.sequence);
    Block cueOnly(17);
    f.engine.renderOutputWithCue(nullptr, cueOnly.cueOut(), 17, epoch);
    cueOnly.bounds();
    for (uint32_t i = 0; i < 17; ++i) sample(cueOnly.cue, i, pcm(0, 18 + i), "cue-only output");
    CHECK(f.state().renderedFrames == 35 && f.state().decks[0].sourceFrame == 35);
    // Legacy timestamped entry retires the stream just like render(...).
    Block offline(3);
    f.engine.renderAt(offline.masterOut(), 3, 123);
    for (uint32_t i = 0; i < 3; ++i) sample(offline.master, i, sum(pcm(0, 35 + i), pcm(1, 35 + i)), "offline master");
    f.exact(7, 3, 0, epoch + 1);
    f.select(MixerDeck::A, a, true, epoch + 1);
    f.select(MixerDeck::B, b, true, epoch + 1);
    f.exact(11, 3, 3, epoch + 1);

    CHECK(f.engine.installSchedule(f.next(), schedule.get(), 0));
    CHECK(!f.engine.setMixerCue(f.sequence + 1, epoch + 1, MixerDeck::B, b, true));
    for (const auto& clip : schedule->clips) {
        const auto* data = clip.instance == 21 ? clipA.data() : clipB.data();
        CHECK(f.engine.bindSchedule(f.next(), 7, clip.instance, {{{{data, 0, 4}}}, 1}));
    }
    CHECK(f.engine.scheduleTransport(f.next(), 7, 1, 0));
    const auto authored = f.render(7, epoch + 1);
    for (uint32_t i = 0; i < 7; ++i) {
        sample(authored.master, i, i < 4 ? Stereo{.375f, .1875f} : silence, "authored master");
        sample(authored.cue, i, silence, "authored PFL bypass");
    }
    CHECK(f.state().scheduleEnded && f.state().globalFrame == 4);
    CHECK(f.engine.installSchedule(f.next(), nullptr, 0));
    CHECK(!f.engine.setMixerCue(f.sequence + 1, epoch + 1, MixerDeck::B, b, true));
    constexpr MixerAssignment a2{a.identity, 2};
    f.assign(0, a2);
    f.command(0, a2, Operation::Play);
    f.render(0, epoch + 1);
    f.exact(19, 1, 0, epoch + 1);
    f.select(MixerDeck::A, a2, true, epoch + 1);
    f.exact(23, 1, 1, epoch + 1);
    std::puts("stereo-only, absent master, epoch-zero, authored and returning-live bypass");
}
} // namespace

int main(int argc, char** argv) {
    CHECK(argc == 2);
    const std::string_view test = argv[1];
    if (test == "routing") routing();
    else if (test == "filter") filterAndStarvation();
    else if (test == "ownership") ownership();
    else if (test == "fifo") fifo();
    else if (test == "scratch") scratch();
    else if (test == "transport") transportCueAndLoop();
    else if (test == "bypass") optionalAndBypass();
    else CHECK(false);
}
