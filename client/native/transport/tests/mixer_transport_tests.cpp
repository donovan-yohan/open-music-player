#include "soundq_transport.hpp"
#include "soundq_deck_mixer.hpp"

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
    explicit Fixture(bool tones = false, bool signedPair = false, uint32_t extentB = extent)
        : left(extent * 2), right(extent * 2) {
        for (uint32_t i = 0; i < extent; ++i) {
            // Orthogonal speakers identify each deck even during a simultaneous mix.
            const double low = std::sin(2 * pi * 30 * i / rate);
            const double high = std::sin(2 * pi * 12000 * i / rate);
            left[2 * i] = tones ? static_cast<float>((low + high) / 8) : .25f;
            right[2 * i + 1] = tones ? static_cast<float>((low - high) / 8) : -.5f;
        }
        assign(0, a, signedPair);
        assign(1, b, signedPair, extentB);
        command(0, a, Operation::Play);
        command(1, b, Operation::Play);
    }
    PcmWindow window(uint32_t deck, uint32_t frames = extent) {
        PcmWindow w;
        w.pages[0] = {deck == 0 ? left.data() : right.data(), 0, frames};
        w.count = 1;
        return w;
    }
    void assign(uint32_t deck, MixerAssignment key, bool signedPair = false, uint32_t frames = extent) {
        assert(engine.assignPaged(deck, next(), key.generation, {frames, rate, key.identity, 1., signedPair}, window(deck, frames)));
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

void entranceEofRace() {
    Fixture f(false, true, 3);
    exact(f.render(2), .25f, -.5f);
    test::reachedStage.store(0); test::holdStage.store(1);
    std::vector<float> crossing(2);
    std::thread last([&] { f.engine.renderOutput(crossing.data(), 1, epoch); });
    waitFor(1); // Both are playing now; B ends before the next FIFO head.
    assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, 1, true));
    test::holdStage.store(0, std::memory_order_release); last.join();
    exact(crossing, .25f, -.5f);
    exact(f.render(13), .25f, 0);
    f.ack(f.sequence, MixerResult::Refused);
    assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, 1)); // manual cut still works
    f.render(ramp); exact(f.render(11), 0, 0); f.ack(f.sequence);
}
void entrancePlayKeys() {
    for (uint32_t incoming : {0u, 1u}) {
        Fixture f(false, true);
        f.command(incoming, incoming ? b : a, Operation::Pause);
        const auto solo = [&](uint32_t n) { exact(f.render(n), incoming ? .25f : 0.f, incoming ? 0.f : -.5f); };
        solo(1);
        const auto before = snapshot(f.engine);
        std::array<MasterSlotKey, 2> keys{};
        for (uint32_t i = 0; i < keys.size(); ++i) {
            const auto& deck = before.decks[i];
            keys[i] = {deck.identity, deck.generation, deck.traversalRevision};
        }
        for (uint32_t i = 0; i < keys.size(); ++i) {
            auto stale = keys;
            ++stale[i].generation;
            assert(!f.engine.startEntrance(f.next(), epoch, incoming, stale));
            stale = keys;
            ++stale[i].traversalRevision; // same file and generation, wrong traversal
            assert(f.engine.startEntrance(f.next(), epoch, incoming, stale));
            solo(7);
            assert(f.engine.completedStructuralSequence() == f.sequence);
            assert(snapshot(f.engine).decks[incoming].appliedPlaySequence == before.decks[incoming].appliedPlaySequence);
        }
        assert(f.engine.startEntrance(f.next(), epoch + 1, incoming, keys));
        solo(7);
        assert(f.engine.completedStructuralSequence() == f.sequence);
        assert(f.engine.startEntrance(f.next(), epoch, incoming, keys));
        exact(f.render(7), .25f, -.5f);
        assert(snapshot(f.engine).decks[incoming].appliedPlaySequence == f.sequence);
    }
}
void crossfaderEndpointsAndInFlight() {
    entrancePlayKeys();
    entranceEofRace();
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
    exact(f.render(13), .25f, -.5f);
    for (const auto& point : std::array<std::array<double, 3>, 6>{{
        {{.75, .5, 1}}, {{.875, .25, 1}}, {{1, 0, 1}},
        {{.5, 1, 1}}, {{.25, 1, .5}}, {{.125, 1, .25}},
    }}) {
        assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, point[0]));
        const auto slew = f.render(ramp);
        for (size_t i = 0; i < slew.size(); i += 2) {
            if (point[0] > .5) assert(slew[i + 1] == -.5f);
            if (point[0] < .5) assert(slew[i] == .25f);
        }
        exact(f.render(13), float(.25 * point[1]), float(-.5 * point[2]));
        f.ack(f.sequence);
    }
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
    std::puts("atomic_crossfader_center_unity_and_flanks_both_fifo_collisions_and_post_block_ack");
}

void signedMasterHeadroom() {
    Fixture f(false, true);
    for (std::size_t i = 0; i < f.left.size(); i += 2) {
        f.left[i] = .875f; f.left[i + 1] = -.25f;
        f.right[i] = .625f; f.right[i + 1] = .625f;
    }
    assert(f.engine.setMixerCue(f.next(), epoch, MixerDeck::A, a, true));
    assert(f.engine.setMixerCue(f.next(), epoch, MixerDeck::B, b, true));
    const auto listen = [&](float l, float r) {
        std::vector<float> master(34), cue(34);
        f.engine.renderOutputWithCue(master.data(), cue.data(), 17, epoch);
        exact(master, l, r);
        exact(cue, 1.5f, .375f); // Independent output bus, not normalized by master.
    };
    const auto setPair = [&](double value) {
        assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, value));
        f.render(ramp);
        f.ack(f.sequence);
    };
    f.command(0, a, Operation::Pause);
    f.command(1, b, Operation::Pause);
    setPair(.0625);
    f.command(0, a, Operation::Play);
    f.command(1, b, Operation::Play);
    listen(.953125f, -.171875f); // Two contributors but no premature attenuation.
    setPair(.5);
    listen(1, .25f); // (1.5, .375) / max(|1.5|, |.375|), not per-channel clipping.
    setPair(.0625);
    f.render(rate * 72 / 1000); // A formerly overloaded run can recover to exact unity.
    listen(.953125f, -.171875f);
    setPair(0);
    listen(.875f, -.25f);
    setPair(1);
    listen(.625f, .625f);
    setPair(.5);
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::A, a, 0));
    f.render(ramp);
    f.ack(f.sequence);
    listen(.625f, .625f);
    assert(f.engine.setMixerFader(f.next(), epoch, MixerDeck::B, b, 0));
    f.render(ramp);
    f.ack(f.sequence);
    listen(0, 0); // Headphones still hear both decks with both channels down.
}

void signedHeadroomSpectrum() {
    // A symmetric wave must not be peak-flattened, even with very small
    // callbacks. Measure settled harmonics, not just a bounded peak.
    for (const uint32_t block : {1u, 71u, 256u, 513u}) {
        Fixture wave(false, true);
        constexpr uint32_t period = rate / 500, warmup = period * 36, count = period * 8;
        for (uint32_t i = 0; i < extent; ++i) {
            const auto s = std::sin(2 * pi * (i % period) / period);
            wave.left[2*i] = wave.right[2*i] = static_cast<float>(.6875 * s);
            wave.left[2*i+1] = wave.right[2*i+1] = static_cast<float>(-.3125 * s);
        }
        assert(wave.engine.setMixerCrossfader(wave.next(), epoch, pair, .5));
        std::vector<float> settled;
        for (uint32_t start = 0; start < warmup + count;) {
            const auto n = std::min(block, warmup + count - start);
            const auto pcm = wave.render(n);
            for (uint32_t i = 0; i < n; ++i) {
                assert(std::abs(pcm[2*i]) <= 1 && std::abs(pcm[2*i+1]) <= 1);
                if (start + i >= warmup) {
                    near(pcm[2*i+1], pcm[2*i] * (-5. / 11.));
                    settled.push_back(pcm[2*i]);
                }
            }
            start += n;
        }
        const auto power = [&](uint32_t harmonic) {
            double real = 0, imag = 0;
            for (uint32_t i = 0; i < count; ++i) {
                const auto phase = 2 * pi * harmonic * (i % period) / period;
                real += settled[i] * std::cos(phase);
                imag += settled[i] * std::sin(phase);
            }
            return real*real + imag*imag;
        };
        double harmonics = 0;
        for (uint32_t h = 2; h < period / 2; ++h) harmonics += power(h);
        const auto thd = std::sqrt(harmonics / power(1));
        std::fprintf(stderr, "settled signed master 500 Hz block %u: THD %.8f%%\n", block, thd * 100);
        assert(power(1) > count * count / 8. && thd < .01);
        wave.ack(wave.sequence);
    }
}

void signedHeadroomBoundaries() {
    // Right-dominant isolated crest: leave it at the same sample index, but
    // vary what earlier samples can see. Check both buses and release over
    // many pulls, including a one-deck digital-zero sample under gain hold.
    for (const uint32_t split : {96u, 127u, 128u, 129u, 256u}) {
        Fixture f(false, true);
        for (uint32_t i = 0; i < extent; ++i) {
            f.left[2*i] = .25f;
            f.left[2*i+1] = i == 128 ? -.9375f : -.4375f;
            f.right[2*i] = i == 130 ? 0.f : .125f;
            f.right[2*i+1] = i == 128 ? -.9375f : i == 130 ? 0.f : -.4375f;
        }
        assert(f.engine.setMixerCue(f.next(), epoch, MixerDeck::A, a, true));
        assert(f.engine.setMixerCue(f.next(), epoch, MixerDeck::B, b, true));
        assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, .5));
        constexpr uint32_t count = 4096;
        std::vector<float> master(2 * count), cue(2 * count);
        for (uint32_t start = 0; start < count;) {
            const auto n = std::min(start == 0 ? split : 256u, count - start);
            f.engine.renderOutputWithCue(master.data()+2*start, cue.data()+2*start, n, epoch);
            start += n;
        }
        for (uint32_t i = 0; i < count; ++i) {
            const auto rawL = f.left[2*i] + f.right[2*i];
            const auto rawR = f.left[2*i+1] + f.right[2*i+1];
            assert(cue[2*i] == rawL && cue[2*i+1] == rawR);
            assert(std::abs(master[2*i+1]) <= 1 && std::abs(master[2*i]) <= 1);
            near(master[2*i], master[2*i+1] * (double(rawL) / rawR));
        }
        assert(master[0] == .375f && master[1] == -.875f);
        assert(master[2*128+1] == -1.f); // same peak frame, no delay line
        assert(std::abs(master[2*129+1]) < .5f); // do not immediately restore the old gain
        assert(master[2*130] == .25f && master[2*130+1] == -.4375f); // exact solo within overlap
        assert(master[2*(count-1)] == .375f && master[2*(count-1)+1] == -.875f);
        if (split >= 128) assert(master[2*127+1] == -.875f); // pull or tile edge
        else assert(std::abs(master[2*127+1]) < .5f); // one real ahead frame
        const auto state = snapshot(f.engine);
        assert(state.renderedFrames == count && state.decks[0].sourceFrame == count && state.decks[1].sourceFrame == count);
        f.ack(f.sequence);
    }

    // Both decks overload the master before a deliberate mute. The dry peer
    // must return smoothly, whether zero lands at callback entry or inside it.
    for (auto deck : {MixerDeck::A, MixerDeck::B}) {
        const auto key = deck == MixerDeck::A ? a : b;
        for (bool trim : {false, true}) for (bool splitAtMute : {false, true}) {
            Fixture f(false, true);
            for (uint32_t i = 0; i < extent; ++i) {
                f.left[2*i] = f.right[2*i] = .75f;
                f.left[2*i+1] = f.right[2*i+1] = -.375f;
            }
            assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, .5));
            assert(f.engine.setMixerCue(f.next(), epoch, deck, key, true));
            exact(f.render(ramp), 1.f, -.5f);
            assert(trim ? f.engine.setMixerGain(f.next(), epoch, deck, key, 0)
                        : f.engine.setMixerFader(f.next(), epoch, deck, key, 0));
            const uint32_t muteFrames = trim ? 128 : ramp;
            std::vector<float> master(2 * (muteFrames + 2)), cue(master.size());
            const uint32_t first = splitAtMute ? muteFrames - 1 : muteFrames + 1;
            f.engine.renderOutputWithCue(master.data(), cue.data(), first, epoch);
            f.engine.renderOutputWithCue(master.data()+2*first, cue.data()+2*first,
                                         muteFrames + 2 - first, epoch);
            f.ack(f.sequence);
            exact(cue, .75f, -.375f);
            const auto before = master[2 * (muteFrames - 2)], at = master[2 * (muteFrames - 1)];
            std::fprintf(stderr, "%s %s mute %s: %.9f -> %.9f\n", deck == MixerDeck::A ? "A" : "B",
                         trim ? "trim" : "fader", splitAtMute ? "at callback entry" : "inside callback", before, at);
            near(before, .75 * (1. + 1. / muteFrames)); // unity protection by the last overlap frame
            for (uint32_t i = 0; i < muteFrames + 2; ++i) {
                assert(master[2*i] <= 1.f && master[2*i+1] == -.5f * master[2*i]);
                if (i) assert(std::abs(master[2*i] - master[2*i-2]) < .01f);
                if (i >= muteFrames - 1) assert(master[2*i] == .75f);
            }
        }
    }

    // Lose a real resident peer at true EOF. A quiet tail permits unity at
    // the exit, and B's retirement cannot duck the surviving deck.
    for (const uint32_t split : {511u, 512u, 513u}) {
        Fixture f(false, true, 512);
        for (uint32_t i = 0; i < extent; ++i) {
            f.left[2*i] = .875f; f.left[2*i+1] = -.125f;
            f.right[2*i] = i < 452 ? .625f : .03125f;
            f.right[2*i+1] = .0625f;
        }
        assert(f.engine.setMixerCrossfader(f.next(), epoch, pair, .5));
        auto pcm = f.render(split);
        const auto rest = f.render(576 - split);
        pcm.insert(pcm.end(), rest.begin(), rest.end());
        assert(pcm[2*511] == .90625f && pcm[2*511+1] == -.0625f);
        exact(std::vector<float>(pcm.begin() + 2*512, pcm.end()), .875f, -.125f);
        const auto state = snapshot(f.engine);
        assert(state.renderedFrames == 576 && state.decks[0].sourceFrame == 576);
        assert(state.decks[1].sourceFrame == 512 && state.decks[1].naturalEndCount == 1);
        f.ack(f.sequence);
    }
    std::puts("signed master: right-dominant transient, interior and split edges, released unity and exact dry EOF");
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

void independentToneControls() {
    using mixer::EqBand;
    for (const uint32_t hz : {8000U, 44100U, rate, 192000U}) {
        const std::array<double, 3> tones{40, 1000, hz == 8000 ? 3000. : 9000.};
        const uint32_t measure = hz / 10, settle = hz / 50, frames = hz;
        std::vector<float> left(frames * 2), right(frames * 2);
        for (uint32_t i = 0; i < frames; ++i) {
            for (const auto frequency : tones) left[2*i] += std::sin(2*pi*frequency*i/hz) / 16;
            right[2*i+1] = (i % 71) / 512.f - .05f;
        }
        Engine engine(hz);
        uint64_t seq = 0;
        auto load = [&](uint32_t slot, MixerAssignment key, const std::vector<float>& samples) {
            PcmWindow window{};
            for (uint32_t start = 0; start < frames; start += maxPcmPageFrames)
                window.pages[window.count++] = {samples.data() + 2*start, start,
                    std::min(maxPcmPageFrames, frames - start)};
            assert(engine.assignPaged(slot, ++seq, key.generation, {frames, hz, key.identity}, window));
            Command play{};
            play.deck = slot; play.sequence = ++seq; play.generation = key.generation; play.operation = Operation::Play;
            assert(engine.submit(play));
        };
        load(0, a, left);
        load(1, b, right);
        auto pull = [&](uint32_t size, uint64_t stream = epoch) {
            std::vector<float> pcm(size * 2);
            engine.renderOutput(pcm.data(), size, stream);
            for (const auto sample : pcm) assert(std::isfinite(sample));
            return pcm;
        };
        auto cursor = [&](uint32_t slot) { return static_cast<uint32_t>(snapshot(engine).decks[slot].sourceFrame); };
        auto set = [&](EqBand band, double gain) {
            assert(engine.setMixerEq(++seq, epoch, MixerDeck::A, a, band, gain));
        };
        auto exactDry = [&](uint32_t size, uint64_t stream = epoch) {
            const auto atA = cursor(0), atB = cursor(1);
            const auto pcm = pull(size, stream);
            for (uint32_t i = 0; i < size; ++i) {
                assert(pcm[2*i] == left[2*(atA+i)]);
                assert(pcm[2*i+1] == right[2*(atB+i)+1]);
            }
        };
        pull(0);
        exactDry(11);
        const auto db = [&](const auto& pcm, double f) {
            double real = 0, imag = 0;
            for (uint32_t i = 0; i < measure; ++i) {
                const double phase = 2*pi*f*i/hz;
                real += pcm[2*i] * std::cos(phase);
                imag += pcm[2*i] * std::sin(phase);
            }
            return 20*std::log10(std::hypot(real, imag)*32/measure);
        };
        for (unsigned i = 0; i < tones.size(); ++i) {
            const auto band = static_cast<EqBand>(i);
            double previousTarget = 0;
            for (const double target : {6., -6.}) {
                const auto at = cursor(0);
                // A full warm boost retargets directly to cut. Its first frame
                // must follow the old trajectory with only one dezipper step.
                std::vector<float> unchanged;
                if (previousTarget != 0) unchanged = pull(1);
                set(band, target);
                const auto first = pull(1);
                assert(engine.completedStructuralSequence() == seq && snapshot(engine).mixer.result == MixerResult::Applied);
                if (previousTarget == 0) assert(std::abs(first[0] - left[2*at]) < .002f);
                else assert(std::abs(first[0] - unchanged[0]) < std::abs(left[2*(at+1)] - left[2*at]) * 2 + .008f);
                pull(settle);
                const auto peer = cursor(1);
                const auto pcm = pull(measure);
                for (uint32_t j = 0; j < measure; ++j) assert(pcm[2*j+1] == right[2*(peer+j)+1]);
                std::array<double, 3> gains{};
                for (unsigned j = 0; j < tones.size(); ++j) gains[j] = db(pcm, tones[j]);
                assert((target > 0 ? 1 : -1) * gains[i] > 4.8 && std::abs(gains[i]) < 6.1);
                for (unsigned j = 0; j < tones.size(); ++j)
                    if (i != j) assert(std::abs(gains[j]) < .55 * std::abs(gains[i]));
                std::printf("EQ %u Hz band=%u input=%+.0f dB measured [%+.2f, %+.2f, %+.2f] dB\n",
                            hz, i, target, gains[0], gains[1], gains[2]);
                previousTarget = target;
            }
            set(band, 0);
            pull(settle);
            exactDry(17);
        }
        assert(!engine.setMixerEq(seq+1, epoch, MixerDeck::A, a, EqBand::Low, std::numeric_limits<double>::quiet_NaN()));
        assert(!engine.setMixerEq(seq+1, epoch, MixerDeck::A, a, EqBand::High, 6.1));
        assert(engine.setMixerEq(++seq, epoch, MixerDeck::B, b, EqBand::Low, 6));
        set(EqBand::Mid, -6);
        pull(settle);
        const MixerAssignment renewed{a.identity, a.generation + 1};
        load(0, renewed, left);
        assert(!engine.setMixerEq(seq+1, epoch, MixerDeck::A, a, EqBand::High, -6));
        const auto atB = cursor(1);
        const auto pcm = pull(37);
        bool peerStillWet = false;
        for (uint32_t i = 0; i < 37; ++i) {
            assert(pcm[2*i] == left[2*i]);
            peerStillWet |= pcm[2*i+1] != right[2*(atB+i)+1];
        }
        assert(peerStillWet);
        assert(engine.setMixerEq(++seq, epoch, MixerDeck::A, renewed, EqBand::Low, 6));
        exactDry(32, epoch+1);
        const auto refused = snapshot(engine).mixer;
        assert(refused.sequence == seq && refused.outputStreamEpoch == epoch && refused.result == MixerResult::Refused);
    }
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

bool eqMasterEgress() {
    constexpr float max = std::numeric_limits<float>::max();
    constexpr float inf = std::numeric_limits<float>::infinity();
    const double boosted = std::pow(10., 6. / 20.);
    using Pair = std::array<float, 2>;
    bool ok = true;
    const auto check = [&](const char* name, float got, float expected) {
        if (got != expected) {
            std::printf("%s: expected %a, got %a\n", name, expected, got);
            ok = false;
        }
    };
    const auto run = [&](Pair inputA, Pair inputB, double gainB, bool eq, Pair expected,
                         bool checkRamp = false, bool muteA = false) {
        Engine engine{rate};
        constexpr uint32_t frames = 2048;
        std::array<float, 2 * frames> pcmA{}, pcmB{};
        for (uint32_t i = 0; i < frames; ++i) {
            pcmA[2 * i] = inputA[0]; pcmA[2 * i + 1] = inputA[1];
            pcmB[2 * i] = inputB[0]; pcmB[2 * i + 1] = inputB[1];
        }
        uint64_t seq = 0;
        const auto assign = [&](uint32_t slot, MixerAssignment key, const auto& pcm) {
            PcmWindow window;
            window.pages[0] = {pcm.data(), 0, frames}; window.count = 1;
            assert(engine.assignPaged(slot, ++seq, key.generation, {frames, rate, key.identity}, window));
        };
        const auto submit = [&](uint32_t slot, MixerAssignment key, Operation op, double value = 0) {
            Command c;
            c.deck = slot; c.sequence = ++seq; c.generation = key.generation; c.operation = op; c.value = value;
            assert(engine.submit(c));
        };
        const auto ack = [&] {
            const auto r = snapshot(engine).mixer;
            assert(engine.completedStructuralSequence() == seq && r.sequence == seq &&
                   r.outputStreamEpoch == epoch && r.result == MixerResult::Applied);
        };
        assign(0, a, pcmA); assign(1, b, pcmB);
        submit(1, b, Operation::SetGain, gainB);
        if (muteA) assert(engine.setMixerFader(++seq, epoch, MixerDeck::A, a, 0));
        engine.renderOutput(nullptr, ramp, epoch); // settle gains while paused
        submit(0, a, Operation::Play); submit(1, b, Operation::Play);
        Pair pcm{};
        engine.renderOutput(pcm.data(), 1, epoch);
        if (checkRamp) assert(pcm == inputA); // raw extremes are exact, not pre-clamped or normalized
        if (eq) {
            const auto before = seq;
            assert(engine.setMixerEq(++seq, epoch, MixerDeck::A, a, mixer::EqBand::Low, 6));
            assert(engine.completedStructuralSequence() == before);
            std::array<float, 2 * ramp> attack{};
            engine.renderOutput(attack.data(), ramp, epoch);
            ack();
            if (checkRamp) {
                assert(attack[0] > inputA[0] && attack[0] < max);
                assert(attack[1] < inputA[1] && attack[1] > -max);
                check("left before EQ settles", attack[2 * (ramp - 2)], max);
                check("right before EQ settles", attack[2 * (ramp - 2) + 1], -max);
            }
        }
        engine.renderOutput(pcm.data(), 1, epoch);
        check("settled left", pcm[0], expected[0]);
        check("settled right", pcm[1], expected[1]);
        if (checkRamp) {
            assert(engine.setMixerEq(++seq, epoch, MixerDeck::A, a, mixer::EqBand::Low, 0));
            std::array<float, 2 * ramp> release{};
            engine.renderOutput(release.data(), ramp, epoch);
            ack();
            check("left during EQ release", release[0], max);
            check("right during EQ release", release[1], -max);
            engine.renderOutput(pcm.data(), 1, epoch);
            assert(pcm == inputA);
        }
    };
    run({.75f * max, -.625f * max}, {}, 1, true, {max, -max}, true);
    // A's left summand is wider than float, but B brings the final sum in range.
    const Pair high{.75f * max, -.125f * max}, peer{-.625f * max, .25f * max};
    run(high, peer, 1, true, {static_cast<float>(boosted * high[0] + peer[0]),
                            static_cast<float>(boosted * high[1] + peer[1])});
    const Pair widePeer{.75f * max, -.625f * max};
    run({}, widePeer, 2, false, {inf, -inf}); // legacy, no EQ command
    run({}, widePeer, 2, true, {inf, -inf}); // resident digital silence on the EQ deck
    run(high, widePeer, 2, true, {inf, -inf}, false, true); // post-fader mute
    run({.25f * max, 0}, widePeer, 2, true, {max, -inf}); // only left is EQ-affected
    if (ok) std::puts("EQ master egress bounds only contributing lanes, after the double sum");
    return ok;
}

void gainCustody() {
    using Pair = std::array<float, 2>;
    constexpr float max = std::numeric_limits<float>::max(), inf = std::numeric_limits<float>::infinity();
    constexpr Pair inputA{.125f * max, 0}, inputB{.75f * max, .75f * max};
    constexpr uint32_t frames = 4096;
    std::array<float, 2 * frames> pcmA{}, pcmB{};
    for (uint32_t i = 0; i < frames; ++i) {
        pcmA[2 * i] = inputA[0]; pcmB[2 * i] = pcmB[2 * i + 1] = inputB[0];
    }
    Engine engine{rate};
    uint64_t seq = 0;
    const auto assign = [&](uint32_t slot, MixerAssignment key, const auto& pcm) {
        PcmWindow window{};
        window.pages[0] = {pcm.data(), 0, frames}; window.count = 1;
        assert(engine.assignPaged(slot, ++seq, key.generation, {frames, rate, key.identity}, window));
    };
    const auto submit = [&](uint32_t slot, MixerAssignment key, Operation op, double value = 0) {
        Command c{};
        c.deck = slot; c.sequence = ++seq; c.generation = key.generation; c.operation = op; c.value = value;
        assert(engine.submit(c));
    };
    Pair master{}, cue{};
    const auto pull = [&](uint64_t stream = epoch) {
        engine.renderOutput(nullptr, ramp, stream);
        engine.renderOutputWithCue(master.data(), cue.data(), 1, stream);
        assert(engine.completedStructuralSequence() == seq);
    };
    assign(0, a, pcmA); assign(1, b, pcmB);
    submit(1, b, Operation::SetGain, 2);
    assert(engine.setMixerCue(++seq, epoch, MixerDeck::A, a, true));
    submit(0, a, Operation::Play); submit(1, b, Operation::Play);
    pull(); assert((master == Pair{inf, inf} && cue == inputA)); // incumbent transport gain, not the DJ trim

    assert(engine.setMixerGain(++seq, epoch, MixerDeck::A, a, 2));
    pull(); assert((master == Pair{max, inf} && cue == inputA)); // silent R must not bound a dry R peer
    assert(engine.setMixerFader(++seq, epoch, MixerDeck::A, a, 0));
    pull(); assert((master == Pair{inf, inf} && cue == inputA)); // muted boosted A must not bound either lane

    assert(engine.setMixerFader(++seq, epoch, MixerDeck::A, a, .5));
    assert(engine.setMixerEq(++seq, epoch, MixerDeck::A, a, mixer::EqBand::Low, 6));
    submit(0, a, Operation::SetGain, .5); submit(1, b, Operation::SetGain, .5);
    pull(); // Both legacy SetGain edits, the fader, EQ and the accepted trim compose on one master lane.
    const double eq = std::pow(10., .3) * inputA[0];
    const double peer = .5 * inputB[0];
    assert((master == Pair{static_cast<float>(.5 * .5 * 2 * eq + peer), static_cast<float>(peer)}));
    assert((cue == Pair{static_cast<float>(eq), 0}));

    pull(epoch + 1); // Retire mixer state, not either occupied deck or its legacy transport gain.
    assert((master == Pair{static_cast<float>(.5 * inputA[0] + peer), static_cast<float>(peer)} && cue == Pair{}));
    assert(snapshot(engine).decks[0].identity == a.identity && snapshot(engine).decks[1].identity == b.identity);
    // An opposing peer must rescue a wide trim summand before float narrowing.
    // Above-limit detector policy for the signed pair is covered separately.
    assert(engine.unassign(0, ++seq, a.generation)); assert(engine.unassign(1, ++seq, b.generation));
    pull();
    for (uint32_t i = 0; i < frames; ++i) {
        pcmA[2*i] = .75f * max; pcmA[2*i+1] = -.75f * max;
        pcmB[2*i] = -.625f * max; pcmB[2*i+1] = .625f * max;
    }
    auto freshA = a, freshB = b; ++freshA.generation; ++freshB.generation;
    assign(0, freshA, pcmA); assign(1, freshB, pcmB);
    submit(0, freshA, Operation::Play); submit(1, freshB, Operation::Play);
    assert(engine.setMixerGain(++seq, epoch, MixerDeck::A, freshA, 2));
    pull();
    const auto rescued = static_cast<float>(2. * pcmA[0] + pcmB[0]);
    assert((master == Pair{rescued, -rescued}));
    std::puts("Gain composes with EQ/fader/SetGain, bounds only its contributing lanes, and resets with mixer epoch");
}

} // namespace

int main(int argc, char** argv) {
    assert(argc == 2);
    const std::string_view test = argv[1];
    if (test == "faders") neutralAndFaders();
    else if (test == "signed_headroom") {
        signedHeadroomSpectrum(); signedMasterHeadroom(); signedHeadroomBoundaries();
    }
    else if (test == "crossfader") crossfaderEndpointsAndInFlight();
    else if (test == "filters") independentFiltersAndMissingPcm();
    else if (test == "ownership") assignmentAndEpochOwnership();
    else if (test == "capacity") oneSlotAdmissionAndFullRefusal();
    else if (test == "authored") authoredPathRemainsDry();
    else if (test == "eq") independentToneControls();
    else if (test == "eq_master_egress") return eqMasterEgress() ? 0 : 1;
    else if (test == "gain_custody") gainCustody();
    else if (test == "played_summands") return playedSummands() ? 0 : 1;
    else assert(false);
}
