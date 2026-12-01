#include "soundq_transport.hpp"

#include <array>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <limits>
#include <string_view>
#include <thread>
#include <vector>

#ifdef NDEBUG
#error "The mixer callback oracle requires assertions"
#endif

namespace soundq::transport::test {
extern std::atomic<unsigned> holdStage, reachedStage;
}
namespace {
using namespace soundq::transport;
constexpr uint32_t rate = 48000, ramp = 480, extent = 24000;
constexpr uint64_t epoch = 17;
constexpr MixerAssignment a{100, 1}, b{200, 1};
constexpr MixerPair pair{a, b};
constexpr double pi = 3.14159265358979323846;

Snapshot snapshot(const Engine& engine) {
    Snapshot value;
    assert(engine.snapshot(value));
    return value;
}

struct Fixture {
    std::vector<float> left, right;
    Engine engine{rate};
    uint64_t sequence = 0;
    uint64_t next() { return ++sequence; }
    explicit Fixture(bool tones = false) : left(extent * 2), right(extent * 2) {
        for (uint32_t i = 0; i < extent; ++i) {
            // Orthogonal speakers identify each deck even during a simultaneous mix.
            const double low = std::sin(2 * pi * 30 * i / rate);
            const double high = std::sin(2 * pi * 12000 * i / rate);
            left[2 * i] = tones ? static_cast<float>((low + high) / 8) : .25f;
            right[2 * i + 1] = tones ? static_cast<float>((low - high) / 8) : -.5f;
        }
        // Real file-host profile: paged source, no signedPerformance opt-in.
        assign(0, a);
        assign(1, b);
        command(0, a, Operation::Play);
        command(1, b, Operation::Play);
    }
    PcmWindow window(uint32_t deck) {
        PcmWindow w;
        w.pages[0] = {deck == 0 ? left.data() : right.data(), 0, extent};
        w.count = 1;
        return w;
    }
    void assign(uint32_t deck, MixerAssignment key) {
        assert(engine.assignPaged(deck, next(), key.generation, {extent, rate, key.identity}, window(deck)));
    }
    void command(uint32_t deck, MixerAssignment key, Operation op, double value = 0) {
        Command c;
        c.deck = deck; c.sequence = next(); c.generation = key.generation; c.operation = op; c.value = value;
        assert(engine.submit(c));
    }
    std::vector<float> render(uint32_t n, uint64_t stream = epoch) {
        std::vector<float> pcm(n * 2, 9);
        engine.renderOutput(pcm.data(), n, stream);
        return pcm;
    }
    void ack(uint64_t seq, MixerResult result = MixerResult::Applied, uint64_t stream = epoch) {
        assert(engine.completedStructuralSequence() == seq);
        auto receipt = snapshot(engine).mixer;
        assert(receipt.sequence == seq && receipt.outputStreamEpoch == stream && receipt.result == result);
    }
};

void near(float got, double expected) { assert(std::abs(got - expected) < 2e-7); }
void exact(const std::vector<float>& pcm, float l, float r) {
    for (size_t i = 0; i < pcm.size(); i += 2) {
        assert(pcm[i] == l && pcm[i + 1] == r);
    }
}

void neutralAndFaders() {
    Fixture f;
    exact(f.render(41), .25f, -.5f);
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::A, a, 0));
    const auto down = f.render(ramp + 16);
    for (uint32_t i = 0; i < ramp; ++i) near(down[2 * i], .25 * (1 - double(i + 1) / ramp));
    for (uint32_t i = ramp - 1; i < down.size() / 2; ++i) assert(down[2 * i] == 0);
    for (size_t i = 1; i < down.size(); i += 2) assert(down[i] == -.5f);
    f.ack(f.sequence);
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::B, b, .5));
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::A, a, 1));
    f.render(ramp);
    exact(f.render(17), .25f, -.25f);
    f.ack(f.sequence);
    f.command(1, b, Operation::SetGain, .5);
    f.render(ramp);
    exact(f.render(17), .25f, -.125f);
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::B, b, 1));
    f.render(ramp);
    exact(f.render(17), .25f, -.25f); // DJ unity does not overwrite transport gain.
    assert(snapshot(f.engine).decks[1].sourceFrame == snapshot(f.engine).decks[0].sourceFrame);
    std::puts("neutral_and_independent_faders");
}

void waitFor(unsigned stage) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (test::reachedStage.load(std::memory_order_acquire) != stage) {
        assert(std::chrono::steady_clock::now() < deadline);
        std::this_thread::yield();
    }
}

void crossfaderEndpointsAndInFlight() {
    Fixture f;
    exact(f.render(23), .25f, -.5f);
    // Interlock with a real callback after it captured the previous FIFO head.
    test::reachedStage.store(0);
    test::holdStage.store(1);
    const auto before = f.sequence;
    const auto old = snapshot(f.engine);
    std::vector<float> previous(74, 9);
    std::thread callback([&] { f.engine.renderOutput(previous.data(), 37, epoch); });
    waitFor(1);
    assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, 0));
    assert(f.engine.completedStructuralSequence() == before);
    test::holdStage.store(0, std::memory_order_release);
    callback.join();
    exact(previous, .25f, -.5f);
    assert(f.engine.completedStructuralSequence() == before);
    auto advanced = snapshot(f.engine);
    assert(advanced.renderedFrames == old.renderedFrames + 37 && advanced.decks[0].sourceFrame == old.decks[0].sourceFrame + 37);
    assert(advanced.mixer.result == MixerResult::None);
    f.render(ramp);
    exact(f.render(13), .25f, 0);
    f.ack(f.sequence);

    assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, 1));
    auto swept = f.render(97);
    auto rest = f.render(ramp - 97);
    swept.insert(swept.end(), rest.begin(), rest.end());
    for (uint32_t i = 0; i < ramp; ++i) {
        const double t = double(i + 1) / ramp;
        near(swept[2 * i], .25 * (1 - t));
        near(swept[2 * i + 1], -.5 * t);
    }
    exact(f.render(13), 0, -.5f);
    f.ack(f.sequence);

    assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, .5));
    f.render(ramp);
    const auto center = f.render(1);
    near(center[0], .25 / std::sqrt(2.));
    near(center[1], -.5 / std::sqrt(2.));
    assert(f.engine.bypassMixerCrossfader(f.next(), epoch, pair));
    f.render(ramp);
    exact(f.render(13), .25f, -.5f);
    f.ack(f.sequence);

    // Reverse collision: a whole pair is staged but its FIFO head is not
    // released. The callback still advances both decks on unchanged PCM.
    test::reachedStage.store(0);
    test::holdStage.store(5);
    const auto prior = f.sequence;
    const auto staged = f.next();
    std::thread producer([&] { assert(f.engine.setMixerCrossfader(staged, epoch, pair, 1)); });
    waitFor(5);
    exact(f.render(31), .25f, -.5f);
    f.ack(prior);
    test::holdStage.store(0, std::memory_order_release);
    producer.join();

    // Snapshot can become visible before the post-block receipt. Neither
    // application nor completion requires a fraction of the old block.
    test::reachedStage.store(0);
    test::holdStage.store(3);
    std::vector<float> after(2 * (ramp + 1), 9);
    std::thread receipt([&] { f.engine.renderOutput(after.data(), ramp + 1, epoch); });
    waitFor(3);
    assert(after[2 * ramp] == 0 && after[2 * ramp + 1] == -.5f);
    assert(snapshot(f.engine).mixer.sequence == staged);
    assert(f.engine.completedStructuralSequence() == prior);
    test::holdStage.store(0, std::memory_order_release);
    receipt.join();
    f.ack(staged);
    std::puts("atomic_crossfader_endpoints_equal_power_both_fifo_collisions_and_post_block_ack");
}

// Independent spectral measurement at the known input bins (integer cycles).
double amplitude(const std::vector<float>& pcm, size_t channel, double hz) {
    double re = 0, im = 0;
    for (size_t i = 0; i < pcm.size() / 2; ++i) {
        const double phase = 2 * pi * hz * i / rate;
        re += pcm[2 * i + channel] * std::cos(phase);
        im += pcm[2 * i + channel] * std::sin(phase);
    }
    return 4 * std::hypot(re, im) / pcm.size();
}

void independentFiltersAndMissingPcm() {
    Fixture f(true);
    assert(f.engine.setMixerFilter(f.next(), epoch, MixerDeck::A, a, -1));
    f.render(960);
    const auto start = static_cast<size_t>(snapshot(f.engine).decks[0].sourceFrame);
    const auto lp = f.render(4800);
    for (size_t i = 0; i < lp.size() / 2; ++i) assert(lp[2 * i + 1] == f.right[2 * (start + i) + 1]);
    assert(amplitude(lp, 0, 30) > .10 && amplitude(lp, 0, 12000) < .00001);
    assert(f.engine.setMixerFilter(f.next(), epoch, MixerDeck::B, b, 1));
    f.render(960);
    const auto hp = f.render(4800);
    assert(amplitude(hp, 0, 30) > .10 && amplitude(hp, 0, 12000) < .00001);
    assert(amplitude(hp, 1, 30) < .00001 && amplitude(hp, 1, 12000) > .085);
    f.ack(f.sequence);

    const auto frameA = snapshot(f.engine).decks[0].sourceFrame;
    assert(f.engine.publishWindow(0, f.next(), a.generation, {}));
    assert(f.engine.setMixerFilter(f.next(), epoch, MixerDeck::A, a, 0));
    const auto missing = f.render(ramp);
    for (size_t i = 0; i < missing.size(); i += 2) assert(missing[i] == 0);
    const auto hold = snapshot(f.engine);
    assert(hold.decks[0].missingPcmFrames == ramp && hold.decks[0].sourceFrame == frameA);
    assert(hold.decks[1].sourceFrame == frameA + ramp && amplitude(missing, 1, 12000) > .085);
    assert(f.engine.publishWindow(0, f.next(), a.generation, f.window(0)));
    const auto resumed = f.render(91);
    for (size_t i = 0; i < resumed.size() / 2; ++i) assert(resumed[2 * i] == f.left[2 * (static_cast<size_t>(frameA) + i)]);
    assert(f.engine.setMixerFilter(f.next(), epoch, MixerDeck::B, b, 0));
    f.render(ramp);
    auto state = snapshot(f.engine);
    const auto dry = f.render(137);
    for (size_t i = 0; i < dry.size() / 2; ++i) {
        assert(dry[i * 2] == f.left[2 * (static_cast<size_t>(state.decks[0].sourceFrame) + i)]);
        assert(dry[i * 2 + 1] == f.right[2 * (static_cast<size_t>(state.decks[1].sourceFrame) + i) + 1]);
    }
    std::puts("independent_low_high_transfer_missing_taps_and_exact_dry_return");
}

void assignmentAndEpochOwnership() {
    Fixture f;
    f.render(11);
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::A, a, .5));
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::B, b, .5));
    assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, 0));
    f.render(ramp);
    exact(f.render(11), .125f, 0);

    // Same source identity, new generation. A queued valid old update may be
    // consumed before retirement, but none of that strip can reach the successor.
    constexpr MixerAssignment a2{a.identity, 2};
    constexpr MixerPair pair2{a2, b};
    assert(f.engine.setMixerFilter(f.next(), epoch, MixerDeck::A, a, 1));
    const auto oldFilter = f.sequence;
    assert(f.engine.unassign(0, f.next(), a.generation));
    f.assign(0, a2);
    f.command(0, a2, Operation::Play);
    const auto invalid = f.next();
    assert(!f.engine.setMixerFader(invalid, epoch, MixerDeck::A, a, 0));
    assert(!f.engine.setMixerFilter(invalid, epoch, MixerDeck::B, {a2.identity, b.generation}, 1));
    assert(!f.engine.setMixerCrossfader(invalid, epoch, pair, 1));
    assert(!f.engine.setMixerFader(invalid, 0, MixerDeck::A, a2, 0));
    assert(!f.engine.setMixerFader(invalid, epoch, static_cast<MixerDeck>(2), a2, 0));
    assert(!f.engine.setMixerFilter(invalid, epoch, MixerDeck::A, a2, std::numeric_limits<double>::quiet_NaN()));
    assert(!f.engine.setMixerFilter(invalid, epoch, MixerDeck::B, b, -1.01));
    assert(!f.engine.setMixerFader(invalid, epoch, MixerDeck::B, b, -.01));
    assert(!f.engine.setMixerCrossfader(invalid, epoch, pair2, 1.01));
    exact(f.render(11), .25f, 0);
    assert(f.engine.completedStructuralSequence() == invalid - 1);
    assert(snapshot(f.engine).mixer.sequence == oldFilter);

    // The control wrapper owns admission to the host epoch. With a valid pair
    // but a stale captured epoch, Engine's callback independently refuses it.
    assert(f.engine.setMixerCrossfader(invalid, epoch - 1, pair2, 1));
    exact(f.render(ramp + 1), .25f, 0);
    f.ack(invalid, MixerResult::Refused, epoch - 1);
    assert(snapshot(f.engine).appliedSequence == invalid - 1);
    assert(f.engine.setMixerCrossfader(f.next(), epoch, pair2, 1));
    f.render(ramp);
    exact(f.render(11), 0, -.25f); // peer retained its fader across A retirement.
    f.ack(f.sequence);
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::B, b, 0));
    exact(f.render(ramp + 1, epoch + 1), .25f, -.5f);
    f.ack(f.sequence, MixerResult::Refused, epoch);
    assert(f.engine.setMixerFader(f.next(), epoch + 1, MixerDeck::A, a2, 0));
    f.render(ramp, epoch + 1);
    exact(f.render(11, epoch + 1), 0, -.5f);
    f.ack(f.sequence, MixerResult::Applied, epoch + 1);

    // An empty-slot key is its generation tombstone, not a wildcard.
    assert(f.engine.unassign(0, f.next(), a2.generation));
    assert(!f.engine.setMixerCrossfader(f.sequence + 1, epoch + 1, {{}, b}, 0));
    const MixerPair vacant{{0, a2.generation}, b};
    assert(f.engine.setMixerCrossfader(f.next(), epoch + 1, vacant, 0));
    f.render(ramp, epoch + 1);
    exact(f.render(11, epoch + 1), 0, 0);
    f.ack(f.sequence, MixerResult::Applied, epoch + 1);
    assert(f.engine.setMixerCrossfader(f.next(), epoch + 1, vacant, 1));
    // Epoch-zero drains cannot arm or retain a strip.
    f.engine.render(nullptr, 0);
    f.ack(f.sequence, MixerResult::Refused, epoch + 1);
    exact(f.render(11, epoch + 1), 0, -.5f);
    std::puts("generation_aba_atomic_stale_pair_epoch_retirement_vacant_tombstone_and_fresh_recovery");
}

void oneSlotAdmissionAndFullRefusal() {
    Fixture f;
    f.render(1);
    for (unsigned i = 0; i < 63; ++i) f.command(0, a, Operation::SetGain, 1);
    assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, 1)); // Exactly one slot left.
    const auto admitted = f.sequence;
    const auto refused = f.next();
    assert(!f.engine.setMixerCrossfader(refused, epoch, pair, 0));
    assert(!f.engine.setMixerFader(refused, epoch, MixerDeck::B, b, 0));
    f.render(ramp);
    exact(f.render(17), 0, -.5f);
    f.ack(admitted);
    assert(f.engine.setMixerCrossfader(refused, epoch, pair, 0));
    f.render(ramp);
    exact(f.render(17), .25f, 0);
    f.ack(refused);
    std::puts("pair_uses_one_fifo_slot_full_refusal_changes_neither_side");
}

void authoredPathRemainsDry() {
    Fixture f;
    // Same output speakers exhibit actual additive mix, with simple exact
    // binary-fraction authored gains. A formerly muted slot must stay audible.
    const std::array<float, 8> clipA{.5f, -.125f, .5f, -.125f, .5f, -.125f, .5f, -.125f};
    const std::array<float, 8> clipB{.125f, .25f, .125f, .25f, .125f, .25f, .125f, .25f};
    auto schedule = Schedule::compile(7, rate, {{21, 0, 0, 4, 0, 4, rate, 4, 0, 0, .5},
                                               {22, 1, 0, 4, 0, 4, rate, 4, 0, 0, 1}});
    assert(schedule);
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::A, a, 0));
    assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, 0));
    f.render(ramp);
    exact(f.render(3), 0, 0);
    assert(f.engine.installSchedule(f.next(), schedule.get(), 0));
    auto window = [](const float* pcm) {
        PcmWindow result{};
        result.pages[0] = {pcm, 0, 4}; result.count = 1;
        return result;
    };
    assert(f.engine.bindSchedule(f.next(), 7, 21, window(clipA.data())));
    assert(f.engine.bindSchedule(f.next(), 7, 22, window(clipB.data())));
    assert(!f.engine.setMixerFader(f.sequence + 1, epoch, MixerDeck::A, a, 0));
    assert(!f.engine.setMixerCrossfader(f.sequence + 1, epoch, pair, 1));
    assert(f.engine.scheduleTransport(f.next(), 7, 1, 0));
    exact(f.render(4), .375f, .1875f);
    assert(snapshot(f.engine).scheduleEnded);
    assert(f.engine.installSchedule(f.next(), nullptr, 0));
    f.render(0);
    assert(!f.engine.setMixerFader(f.sequence + 1, epoch, MixerDeck::B, b, 0));
    constexpr MixerAssignment a2{a.identity, 2};
    f.assign(0, a2);
    f.command(0, a2, Operation::Play);
    assert(f.engine.setMixerCrossfader(f.next(), epoch, {a2, {0, b.generation}}, 1));
    f.render(ramp);
    exact(f.render(11), 0, 0);
    f.ack(f.sequence);
    std::puts("authored_overlap_exact_stereo_and_retired_strip_keys");
}

bool playedSummands() {
    constexpr float max = std::numeric_limits<float>::max();
    constexpr float inf = std::numeric_limits<float>::infinity();
    constexpr uint64_t loadA = 1, loadB = 2, seekB = 4, frontier = 6;
    const auto run = [&](const char* name, std::array<float, 2> pcmA, std::array<float, 2> pcmB, double gain,
                         std::array<float, 2> expected, bool creditA, bool creditB, bool output = true) {
        // Repeat each stereo tap so B can seek independently of A without
        // depending on interpolation or the decoded EOF boundary.
        const auto repeat = [](auto pcm) {
            return std::array<float, 6>{pcm[0], pcm[1], pcm[0], pcm[1], pcm[0], pcm[1]};
        };
        const auto left = repeat(pcmA), right = repeat(pcmB);
        Engine engine(rate);
        const auto assign = [&](uint32_t deck, MixerAssignment key, uint64_t load, const float* pcm) {
            PcmWindow window{};
            window.count = 1;
            window.pages[0] = {pcm, 0, 3};
            assert(engine.assignPaged(deck, load, key.generation, {3, rate, key.identity}, window));
        };
        const auto command = [&](uint32_t deck, MixerAssignment key, uint64_t sequence, Operation op, double value = 0) {
            Command c{};
            c.deck = deck; c.generation = key.generation; c.sequence = sequence; c.operation = op; c.value = value;
            assert(engine.submit(c));
        };
        assign(0, a, loadA, left.data());
        assign(1, b, loadB, right.data());
        command(0, a, 3, Operation::SetGain, gain);
        command(1, b, seekB, Operation::Seek, 1);
        engine.renderOutput(nullptr, ramp, epoch); // settle transport gain while both decks are paused
        command(0, a, 5, Operation::Play);
        command(1, b, frontier, Operation::Play);
        std::array<float, 2> pcm{9, 9};
        PlayedChunk played{};
        engine.renderOutputWithCue(output ? pcm.data() : nullptr, nullptr, 1, epoch, nullptr, &played);
        const auto s = snapshot(engine);
        assert(s.decks[0].sourceFrame == 1 && s.decks[1].sourceFrame == 2);
        assert(engine.completedStructuralSequence() == frontier);
        assert(pcm == expected);
        assert(played.outputStreamEpoch == epoch && played.structuralSequence == frontier &&
            played.firstFrame == ramp && played.endFrame == ramp + 1);
        std::printf("%s: pcm=(%a,%a) epoch=%llu frontier=%llu frame=%llu\n", name, pcm[0], pcm[1],
            static_cast<unsigned long long>(played.outputStreamEpoch), static_cast<unsigned long long>(played.structuralSequence),
            static_cast<unsigned long long>(played.firstFrame));
        bool correct = true;
        for (unsigned slot = 0; slot < 2; ++slot) {
            const auto& tag = played.slots[slot];
            const bool credit = slot == 0 ? creditA : creditB;
            const auto key = slot == 0 ? a : b;
            const MasterSlotKey expectedKey = credit ? MasterSlotKey{key.identity, key.generation, slot == 0 ? loadA : seekB}
                : MasterSlotKey{};
            std::printf("  slot %u: source=%llu gen=%llu load=%llu traversal=%llu offset=%u\n", slot,
                static_cast<unsigned long long>(tag.key.identity), static_cast<unsigned long long>(tag.key.generation),
                static_cast<unsigned long long>(tag.assignmentSequence), static_cast<unsigned long long>(tag.key.traversalRevision),
                tag.offsetPlusOne);
            correct &= tag.key == expectedKey && tag.assignmentSequence == (credit ? (slot == 0 ? loadA : loadB) : 0)
                && tag.offsetPlusOne == (credit ? 1u : 0u);
        }
        if (!correct) std::printf("RED: %s exact PCM but incorrect Played tags\n", name);
        return correct;
    };
    bool ok = run("wide finite summands", {max, -max}, {-max, max}, 2, {max, -max}, true, true);
    ok = run("zero PCM", {0, 0}, {.25f, -.5f}, 2, {.25f, -.5f}, false, true) && ok;
    ok = run("exact cancellation", {max, -max}, {-max, max}, 1, {0, 0}, true, true) && ok;
    ok = run("nonfinite right output", {0, max}, {.25f, 0}, 2, {.25f, inf}, false, false) && ok;
    ok = run("no output buffer", {max, -max}, {-max, max}, 2, {9, 9}, false, false, false) && ok;
    return ok;
}

} // namespace

int main(int argc, char** argv) {
    assert(argc == 2);
    const std::string_view test = argv[1];
    if (test == "faders") neutralAndFaders();
    else if (test == "crossfader") crossfaderEndpointsAndInFlight();
    else if (test == "filters") independentFiltersAndMissingPcm();
    else if (test == "ownership") assignmentAndEpochOwnership();
    else if (test == "capacity") oneSlotAdmissionAndFullRefusal();
    else if (test == "authored") authoredPathRemainsDry();
    else if (test == "played_summands") return playedSummands() ? 0 : 1;
    else assert(false);
}
