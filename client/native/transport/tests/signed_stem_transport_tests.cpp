#include "soundq_transport.hpp"

#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <new>
#include <thread>

using namespace soundq::transport;

namespace soundq::transport::test {
extern std::atomic<unsigned> holdStage, reachedStage;
}

namespace heap_probe {
thread_local bool inRender = false;
thread_local unsigned operations = 0;
}
void* operator new(std::size_t size) {
    if (heap_probe::inRender) ++heap_probe::operations;
    if (auto* ptr = std::malloc(size ? size : 1)) return ptr;
    throw std::bad_alloc();
}
void* operator new[](std::size_t size) { return ::operator new(size); }
void operator delete(void* ptr) noexcept {
    if (heap_probe::inRender) ++heap_probe::operations;
    std::free(ptr);
}
void operator delete[](void* ptr) noexcept { ::operator delete(ptr); }
void operator delete(void* ptr, std::size_t) noexcept { ::operator delete(ptr); }
void operator delete[](void* ptr, std::size_t) noexcept { ::operator delete[](ptr); }

namespace {
constexpr uint64_t epoch = 19;
constexpr uint32_t frames = 8192, first = 500, count = 6000;
constexpr MixerAssignment a{41, 1}, b{42, 1};
constexpr std::array channels{SignedStemChannel::Vocals, SignedStemChannel::Melody,
                              SignedStemChannel::Bass, SignedStemChannel::Kick,
                              SignedStemChannel::Percussion};

void check(bool ok, const char* reason) {
    if (!ok) { std::fprintf(stderr, "%s\n", reason); std::exit(1); }
}

struct Audio {
    std::array<float, 2 * frames> original{}, peer{}, replacement{};
    std::array<std::array<float, 2 * count>, 5> stems{};

    Audio() {
        for (uint32_t i = 0; i < 2 * frames; ++i) {
            original[i] = (i % 2 ? -0.625f : 0.5625f) + (i / 2 % 19) / 512.f;
            peer[i] = i % 2 ? -0.125f : 0.25f;
            replacement[i] = i % 2 ? 0.1875f : -0.3125f;
        }
        for (unsigned c = 0; c < stems.size(); ++c)
            for (uint32_t i = 0; i < count; ++i) {
                stems[c][2 * i] = (3 + 7 * c + (i + first) % (17 + c)) / 1024.f;
                stems[c][2 * i + 1] = -(2 + 11 * int(c) + int((i + first) % (19 + c))) / 1024.f;
            }
    }

    SignedStemPage page(uint64_t traversal) const {
        SignedStemPage p;
        p.sourceFrames = frames; p.firstFrame = first; p.frames = count; p.traversal = traversal;
        for (unsigned c = 0; c < stems.size(); ++c) p.samples[c] = stems[c].data();
        return p;
    }
};

void assign(Engine& e, uint32_t slot, uint64_t seq, MixerAssignment key,
            const float* samples, bool signedDeck = true, uint32_t rate = 48000) {
    PcmWindow w;
    w.pages[0] = {samples, 0, frames}; w.count = 1;
    check(e.assignPaged(slot, seq, key.generation, {frames, rate, key.identity, 1, signedDeck}, w),
          "source assignment admitted");
}

void command(Engine& e, uint32_t slot, uint64_t seq, MixerAssignment key, Operation op, double value = 0) {
    check(e.submit({op, slot, seq, key.generation, 0, {}, value}), "transport command admitted");
}

void receipt(Engine& e, uint64_t seq, MixerResult result, uint64_t ep = epoch) {
    Snapshot s;
    check(e.completedStructuralSequence() == seq && e.snapshot(s) &&
          s.mixer.sequence == seq && s.mixer.outputStreamEpoch == ep && s.mixer.result == result,
          "expected exact post-block mixer receipt");
}

DeckSnapshot deck(Engine& e, unsigned slot = 0) {
    Snapshot s;
    check(e.snapshot(s), "transport snapshot");
    return s.decks[slot];
}

void render(Engine& e, float* main, uint32_t count, uint64_t ep = epoch, float* cue = nullptr) {
    heap_probe::inRender = true;
    e.renderOutputWithCue(main, cue, count, ep);
    heap_probe::inRender = false;
    check(heap_probe::operations == 0, "no C++ heap operations in signed callback");
}

std::array<float, 2> sample(Engine& e, uint64_t ep = epoch) {
    std::array<float, 2> out{};
    render(e, out.data(), 1, ep);
    return out;
}

void exact(std::array<float, 2> actual, const float* want, const char* reason) {
    check(std::memcmp(actual.data(), want, 2 * sizeof(float)) == 0, reason);
}

void correction(Engine& e, const Audio& audio, unsigned channel, const char* reason) {
    const double cursor = deck(e).sourceFrame;
    const auto i = static_cast<uint32_t>(cursor);
    const auto frac = cursor - i;
    check(i >= first && i + 1 < first + count, "oracle has both independent stem taps");
    const auto actual = sample(e);
    for (unsigned side = 0; side < 2; ++side) {
        const auto interpolate = [frac, side](const float* pcm, uint32_t frame) {
            return pcm[2 * frame + side] * (1 - frac) + pcm[2 * (frame + 1) + side] * frac;
        };
        const auto want = interpolate(audio.original.data(), i) -
                          interpolate(audio.stems[channel].data(), i - first);
        check(std::abs(actual[side] - want) < 1e-7, reason);
    }
}

void contributions() {
    Audio audio;
    for (unsigned c = 0; c < channels.size(); ++c) {
        Engine e(48000);
        assign(e, 0, 1, a, audio.original.data());
        command(e, 0, 2, a, Operation::Seek, 3100);
        command(e, 0, 3, a, Operation::Play);
        check(e.bindSignedStemPage(4, epoch, MixerDeck::A, a, 0, audio.page(2)), "five-channel binding admitted");
        check(e.completedStructuralSequence() == 0, "admission did not complete the callback");
        exact(sample(e), &audio.original[6200], "bound at unity is exact original stereo, not a stem sum");
        receipt(e, 4, MixerResult::Applied);
        check(e.setSignedStemGain(5, epoch, MixerDeck::A, a, 4, channels[c], 0), "independent stem cut admitted");
        const auto firstStep = sample(e);
        receipt(e, 5, MixerResult::Applied);
        for (unsigned side = 0; side < 2; ++side) {
            const auto want = audio.original[6202 + side] - audio.stems[c][2 * (3101 - first) + side] / 480.0;
            check(std::abs(firstStep[side] - want) < 1e-7, "gain receipt installs a 10ms ramp, not a step");
        }
        render(e, nullptr, 599);
        correction(e, audio, c, "isolated signed stereo contribution at forward cursor");

        command(e, 0, 6, a, Operation::SetRate, -1.5);
        command(e, 0, 7, a, Operation::Seek, 4900.25);
        WindowResult reverseResult;
        check(e.refillSignedStemPage(8, epoch, MixerDeck::A, a, 4, audio.page(7), reverseResult),
              "refresh page for reverse traversal");
        e.renderOutput(nullptr, 261, epoch);
        check(e.completedStructuralSequence() == 8 && reverseResult == WindowResult::Applied,
              "the reverse refill applied before its PCM was consumed");
        const auto before = deck(e);
        check(before.rate == -1.5 && std::floor(before.sourceFrame) != before.sourceFrame,
              "actual signed reverse rate and fractional cursor");
        correction(e, audio, c, "isolated signed stereo contribution at reverse fractional cursor");
        check(deck(e).sourceFrame == before.sourceFrame - 1.5, "same single reverse clock advances once");

        check(e.setSignedStemGain(9, epoch, MixerDeck::A, a, 4, channels[c], 1), "neutral restoration admitted");
        command(e, 0, 10, a, Operation::SetRate, 1);
        render(e, nullptr, 600);
        command(e, 0, 11, a, Operation::Seek, 3000);
        exact(sample(e), &audio.original[6000], "settled neutral returns bit-exact original");
    }
    std::puts("five distinct signed stereo cuts, reverse interpolation and byte-exact neutral");
}

void ownership() {
    Audio audio;
    Engine e(48000);
    assign(e, 0, 1, a, audio.original.data());
    assign(e, 1, 2, b, audio.peer.data());
    command(e, 0, 3, a, Operation::Seek, 2000);
    command(e, 1, 4, b, Operation::Seek, 2000);
    command(e, 0, 5, a, Operation::Play);
    command(e, 1, 6, b, Operation::Play);
    auto wrong = audio.page(4);
    wrong.samples[4] = nullptr;
    check(!e.bindSignedStemPage(7, epoch, MixerDeck::A, a, 0, wrong), "four buses cannot bind as five");
    wrong = audio.page(4); wrong.samples[4] = wrong.samples[3];
    check(!e.bindSignedStemPage(7, epoch, MixerDeck::A, a, 0, wrong), "duplicate member refused");
    wrong = audio.page(4); wrong.sourceFrames = frames + 1;
    check(!e.bindSignedStemPage(7, epoch, MixerDeck::A, a, 0, wrong), "different decoded extent refused");
    check(!e.bindSignedStemPage(7, epoch, MixerDeck::B, a, 0, audio.page(4)), "foreign deck key refused");
    check(e.bindSignedStemPage(7, epoch, MixerDeck::B, b, 0, audio.page(4)), "B bind admitted");
    check(e.setSignedStemGain(8, epoch, MixerDeck::B, b, 7, SignedStemChannel::Kick, 0), "B kick cut");
    render(e, nullptr, 600);
    receipt(e, 8, MixerResult::Applied);
    auto both = [&] {
        const auto af = static_cast<uint32_t>(deck(e).sourceFrame);
        const auto bf = static_cast<uint32_t>(deck(e, 1).sourceFrame);
        const auto actual = sample(e);
        for (uint32_t side = 0; side < 2; ++side) {
            const auto want = audio.original[2 * af + side] + audio.peer[2 * bf + side] -
                              audio.stems[3][2 * (bf - first) + side];
            check(actual[side] == want, "B stem changes only B's contribution; A retains raw PCM");
        }
    };
    both();
    check(e.bindSignedStemPage(9, epoch, MixerDeck::B, b, 0, audio.page(4)), "conflicting bind enters FIFO");
    (void)sample(e);
    receipt(e, 9, MixerResult::Refused);
    both();
    check(!e.setSignedStemGain(10, epoch, MixerDeck::B, b, 7, SignedStemChannel::Kick,
                               std::numeric_limits<double>::quiet_NaN()), "nonfinite gain refused");
    check(!e.setSignedStemGain(10, epoch, MixerDeck::B, b, 7, static_cast<SignedStemChannel>(5), 0),
          "nonexistent channel refused");
    check(e.setSignedStemGain(10, epoch + 1, MixerDeck::B, b, 7, SignedStemChannel::Kick, 1), "epoch fenced at callback");
    (void)sample(e);
    receipt(e, 10, MixerResult::Refused, epoch + 1);
    both();

    // Renew B with the same source identity and verify its old cut/binding did not survive.
    const MixerAssignment again{b.identity, 2};
    assign(e, 1, 11, again, audio.replacement.data());
    check(!e.setSignedStemGain(12, epoch, MixerDeck::B, b, 7, SignedStemChannel::Kick, 0), "old assignment refused");
    check(e.setSignedStemGain(12, epoch, MixerDeck::B, again, 7, SignedStemChannel::Kick, 0), "old binding enters FIFO");
    (void)sample(e);
    receipt(e, 12, MixerResult::Refused);
    command(e, 1, 13, again, Operation::Seek, 2100);
    command(e, 1, 14, again, Operation::Play);
    auto expected = [&](const float* rightDeck) {
        const auto af = static_cast<uint32_t>(deck(e).sourceFrame);
        return std::array{audio.original[2 * af] + rightDeck[0],
                          audio.original[2 * af + 1] + rightDeck[1]};
    };
    auto want = expected(audio.replacement.data());
    exact(sample(e), want.data(), "renewed B starts raw; A remains on air");
    check(e.bindSignedStemPage(15, epoch, MixerDeck::B, again, 0, audio.page(13)), "fresh binding admitted");
    check(e.setSignedStemGain(16, epoch, MixerDeck::B, again, 15, SignedStemChannel::Bass, 0), "fresh cut admitted");
    render(e, nullptr, 600);
    check(e.retireSignedStemPage(17, epoch, MixerDeck::B, again, 15), "retire admitted");
    check(e.completedStructuralSequence() == 16, "retire admission still borrows PCM");
    want = expected(audio.replacement.data());
    test::reachedStage = 0;
    test::holdStage = 3; // snapshot visible; structural retirement is still withheld
    std::array<float, 2> out{};
    std::thread callback([&] { render(e, out.data(), 1); });
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (test::reachedStage.load() != 3 && std::chrono::steady_clock::now() < deadline)
        std::this_thread::yield();
    Snapshot s;
    const bool staged = test::reachedStage.load() == 3 && e.snapshot(s) &&
                        s.mixer.sequence == 17 && e.completedStructuralSequence() == 16;
    test::holdStage = 0;
    callback.join();
    check(staged, "retire snapshot alone cannot release borrowed PCM before the post-block frontier");
    exact(out, want.data(), "retire block returns exact original with peer unchanged");
    receipt(e, 17, MixerResult::Applied);

    check(e.bindSignedStemPage(18, epoch, MixerDeck::B, again, 0, audio.page(13)), "prebind ABA enters FIFO");
    (void)sample(e);
    receipt(e, 18, MixerResult::Refused);
    check(e.bindSignedStemPage(19, epoch, MixerDeck::B, again, 15, audio.page(13)), "fresh compare-and-bind after retire");
    (void)sample(e);
    receipt(e, 19, MixerResult::Applied);
    check(e.bindSignedStemPage(20, epoch, MixerDeck::B, again, 19, audio.page(13)), "compare-and-replace page while bound");
    (void)sample(e);
    receipt(e, 20, MixerResult::Applied);
    check(e.setSignedStemGain(21, epoch, MixerDeck::B, again, 19, SignedStemChannel::Kick, 0), "superseded control enters FIFO");
    want = expected(audio.replacement.data());
    exact(sample(e), want.data(), "superseded token cannot cut successor page");
    receipt(e, 21, MixerResult::Refused);
    std::puts("atomic five-channel page, assignment/binding/epoch fencing, peer and retire");
}

void fallback() {
    Audio audio;
    Engine e(48000);
    assign(e, 0, 1, a, audio.original.data(), false);
    check(!e.bindSignedStemPage(2, epoch, MixerDeck::A, a, 0, audio.page(1)), "ordinary deck excluded");
    const MixerAssignment rateMismatch{41, 2}, signedA{41, 3};
    assign(e, 0, 2, rateMismatch, audio.original.data(), true, 44100);
    // Rate incompatibility may be refused on admission or at consumption, but cannot bind.
    if (e.bindSignedStemPage(3, epoch, MixerDeck::A, rateMismatch, 0, audio.page(2))) {
        (void)sample(e);
        receipt(e, 3, MixerResult::Refused);
    }
    assign(e, 0, 4, signedA, audio.original.data());
    command(e, 0, 5, signedA, Operation::Seek, 2000);
    command(e, 0, 6, signedA, Operation::Play);
    check(e.bindSignedStemPage(7, epoch, MixerDeck::A, signedA, 0, audio.page(5)), "bind page");
    check(e.setSignedStemGain(8, epoch, MixerDeck::A, signedA, 7, SignedStemChannel::Vocals, 0), "cut vocals");
    render(e, nullptr, 600);
    correction(e, audio, 0, "positive covered control before fallback");
    command(e, 0, 9, signedA, Operation::Seek, first + count - 1);
    exact(sample(e), &audio.original[2 * (first + count - 1)], "one missing stem tap uses exact raw, no partial mix");
    exact(sample(e), &audio.original[2 * (first + count)], "uncovered stem range uses exact raw");
    check(deck(e).sourceFrame == first + count + 1 && deck(e).missingPcmFrames == 0,
          "missing stems do not stall the signed raw clock");
    command(e, 0, 10, signedA, Operation::Seek, 2500);
    exact(sample(e, epoch + 1), &audio.original[5000], "output epoch change retires stem state");
    check(e.setSignedStemGain(11, epoch + 1, MixerDeck::A, signedA, 7, SignedStemChannel::Vocals, 0), "stale epoch bind control enters FIFO");
    exact(sample(e, epoch + 1), &audio.original[5002], "old binding does not revive in new epoch");
    receipt(e, 11, MixerResult::Refused, epoch + 1);
    std::puts("non-signed/rate exclusion, exact raw fallback on missing tap and stream renewal");
}

void existingStrip() {
    Audio audio;
    Engine e(48000);
    assign(e, 0, 1, a, audio.original.data());
    assign(e, 1, 2, b, audio.peer.data());
    command(e, 0, 3, a, Operation::Seek, 2000);
    command(e, 1, 4, b, Operation::Seek, 3000);
    command(e, 0, 5, a, Operation::Play);
    command(e, 1, 6, b, Operation::Play);
    check(e.bindSignedStemPage(7, epoch, MixerDeck::A, a, 0, audio.page(3)), "bind A");
    check(e.bindSignedStemPage(8, epoch, MixerDeck::B, b, 0, audio.page(4)), "bind B independently");
    check(e.setSignedStemGain(9, epoch, MixerDeck::A, a, 7, SignedStemChannel::Vocals, 0), "cut A vocals");
    check(e.setSignedStemGain(10, epoch, MixerDeck::A, a, 7, SignedStemChannel::Percussion, 0.5), "attenuate A perc independently");
    check(e.setSignedStemGain(11, epoch, MixerDeck::B, b, 8, SignedStemChannel::Melody, 0), "cut B melody");
    check(e.setMixerFader(12, epoch, MixerDeck::B, b, 0), "B fader uses existing strip");
    check(e.setMixerCue(13, epoch, MixerDeck::B, b, true), "B PFL uses existing strip");
    render(e, nullptr, 600);
    receipt(e, 13, MixerResult::Applied);
    std::array<float, 2> main{}, cue{};
    render(e, main.data(), 1, epoch, cue.data());
    for (unsigned side = 0; side < 2; ++side) {
        const auto at = 2 * (2600 - first) + side;
        check(main[side] == audio.original[5200 + side] - audio.stems[0][at] - 0.5f * audio.stems[4][at],
              "A simultaneous independent cuts reach master; B fader mutes B only");
        check(cue[side] == audio.peer[7200 + side] - audio.stems[1][2 * (3600 - first) + side],
              "B stem cut reaches existing pre-fader cue while B is muted on master");
    }
    check(deck(e, 0).sourceFrame == 2601 && deck(e, 1).sourceFrame == 3601,
          "master and cue use a single cursor per live deck");
    std::puts("simultaneous independent A/B gains through existing master and pre-fader cue");
}

void dryReference() {
    Audio audio;
    Engine dry(48000), stems(48000);
    for (auto* e : {&dry, &stems}) {
        assign(*e, 0, 1, a, audio.original.data());
        assign(*e, 1, 2, b, audio.peer.data());
        command(*e, 0, 3, a, Operation::Seek, 700.25);
        command(*e, 1, 4, b, Operation::Seek, 900.5);
        command(*e, 0, 5, a, Operation::Play);
        command(*e, 1, 6, b, Operation::Play);
        check(e->setMixerCrossfader(7, epoch, {a, b}, 0.25), "use existing pair gain");
        check(e->setMixerCue(8, epoch, MixerDeck::A, a, true), "monitor A pre-fader");
    }
    const auto sameCursors = [&] {
        for (unsigned slot = 0; slot < 2; ++slot) {
            const auto actual = deck(stems, slot), control = deck(dry, slot);
            check(actual.sourceFrame == control.sourceFrame && actual.missingPcmFrames == 0,
                  "stems preserve the never-bound raw transport cursor");
        }
    };
    constexpr uint32_t n = 11;
    struct Block { std::array<float, n * 2> master{}, cue{}; };
    const auto renderBlock = [&](Engine& engine, Block& out) {
        render(engine, out.master.data(), n, epoch, out.cue.data());
    };
    const auto compare = [](const Block& actual, const Block& raw, bool wet, const char* reason) {
        for (size_t i = 0; i < actual.master.size(); ++i) {
            const bool masterSame = std::memcmp(&actual.master[i], &raw.master[i], sizeof(float)) == 0;
            const bool cueSame = std::memcmp(&actual.cue[i], &raw.cue[i], sizeof(float)) == 0;
            check(masterSame == !wet && cueSame == !wet, reason);
        }
    };
    const auto both = [&](bool wet, const char* reason) {
        Block actual, raw;
        renderBlock(stems, actual);
        renderBlock(dry, raw);
        compare(actual, raw, wet, reason);
        sameCursors();
    };
    both(false, "absent page is bit-exact never-bound master and cue");
    check(stems.bindSignedStemPage(9, epoch, MixerDeck::A, a, 0, audio.page(3)), "bind unity for dry reference");
    both(false, "unity page is bit-exact never-bound master and cue");
    receipt(stems, 9, MixerResult::Applied);
    check(stems.setSignedStemGain(10, epoch, MixerDeck::A, a, 9, SignedStemChannel::Melody, 0), "make covered output wet");
    render(stems, nullptr, 600); render(dry, nullptr, 600);
    both(true, "covered cut must change every lane against the never-bound reference");

    for (auto* e : {&dry, &stems}) command(*e, 0, 11, a, Operation::Seek, first + count - 1.25);
    WindowResult edge;
    check(stems.refillSignedStemPage(12, epoch, MixerDeck::A, a, 9, audio.page(11), edge),
          "refill at last covered interpolation pair");
    // The first frame has both taps; the next has only the first stem tap.
    Block actual, raw;
    renderBlock(stems, actual); renderBlock(dry, raw);
    check(stems.completedStructuralSequence() == 12 && edge == WindowResult::Applied,
          "the fractional edge was armed with fresh coverage");
    for (size_t i = 0; i < actual.master.size(); ++i) {
        const bool masterSame = std::memcmp(&actual.master[i], &raw.master[i], sizeof(float)) == 0;
        const bool cueSame = std::memcmp(&actual.cue[i], &raw.cue[i], sizeof(float)) == 0;
        check(masterSame == (i >= 2) && cueSame == (i >= 2), "fractional gap returns exact dry from the first missing tap");
    }
    sameCursors();
    for (auto* e : {&dry, &stems}) command(*e, 0, 13, a, Operation::Seek, 2500.25);
    WindowResult restored;
    check(stems.refillSignedStemPage(14, epoch, MixerDeck::A, a, 9, audio.page(13), restored),
          "fresh coverage after seeking back to the previous range");
    both(true, "return to covered coordinates must restore the active independent cut");
    check(stems.completedStructuralSequence() == 14 && restored == WindowResult::Applied,
          "restored coverage owes its own exact receipt");
    check(stems.retireSignedStemPage(15, epoch, MixerDeck::A, a, 8), "stale retire enters the real FIFO");
    both(true, "a refused retire must not change the active mix");
    receipt(stems, 15, MixerResult::Refused);

    // Withhold the callback on the same Engine. Audio stays alive, and no
    // replacement, retirement or epoch change is used to resume.
    Snapshot idleStart, idleEnd;
    check(stems.snapshot(idleStart), "snapshot before withholding callbacks");
    renderBlock(dry, raw);
    check(stems.snapshot(idleEnd) && idleEnd.renderedFrames == idleStart.renderedFrames &&
          stems.completedStructuralSequence() == 15, "callback-free interval consumes no frames or commands");
    renderBlock(stems, actual);
    compare(actual, raw, true, "same Engine and epoch resume wet after a callback-free interval");
    sameCursors();

    renderBlock(dry, raw);
    test::reachedStage = 0;
    test::holdStage = 1; // hold after capturing the FIFO head, before reading PCM
    std::thread callback([&] { renderBlock(stems, actual); });
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (test::reachedStage.load() != 1 && std::chrono::steady_clock::now() < deadline)
        std::this_thread::yield();
    const bool captured = test::reachedStage.load() == 1;
    const bool queued = captured && stems.retireSignedStemPage(16, epoch, MixerDeck::A, a, 9);
    const auto before = stems.completedStructuralSequence();
    test::holdStage = 0;
    callback.join();
    check(queued && before == 15 && stems.completedStructuralSequence() == 15,
          "late retire cannot affect the block owning the captured old FIFO head");
    compare(actual, raw, true, "captured old block still returns wet before queued retirement applies");
    sameCursors();
    renderBlock(stems, actual); renderBlock(dry, raw);
    receipt(stems, 16, MixerResult::Applied);
    compare(actual, raw, false, "the consuming retire block must return exact never-bound dry master and cue");
    sameCursors();
    both(false, "retired page stays dry in its former covered range");
    std::puts("never-bound stereo master/PFL reference: absent, unity, fractional gap, refused retire, captured head and applied retire");
    std::puts("signed borrow control: callback-free interval, same-epoch wet resume, matched retire to dry");
}
void staleTraversal() {
    Audio audio;
    Engine e(48000);
    assign(e, 0, 1, a, audio.original.data());
    command(e, 0, 2, a, Operation::Seek, 2000);
    command(e, 0, 3, a, Operation::Play);
    check(e.bindSignedStemPage(4, epoch, MixerDeck::A, a, 0, audio.page(2)), "bind at the original traversal");
    check(e.setSignedStemGain(5, epoch, MixerDeck::A, a, 4, SignedStemChannel::Vocals, 0), "cut is admitted");
    render(e, nullptr, 600);
    correction(e, audio, 0, "positive wet cut before same-position seek");
    const auto before = deck(e);
    command(e, 0, 6, a, Operation::Seek, before.sourceFrame);
    const auto actual = sample(e);
    const auto after = deck(e);
    check(after.traversalRevision == 6 && after.traversalRevision != before.traversalRevision &&
          after.sourceFrame == before.sourceFrame + 1, "same-position seek consumed and dry cursor advanced");
    exact(actual, &audio.original[2 * static_cast<uint64_t>(before.sourceFrame)],
          "new traversal must not consume the old five-member page");

    // The read started before the seek; even a fully covering descriptor with
    // valid pointers and assignment must not reacquire the new traversal.
    WindowResult late;
    check(e.refillSignedStemPage(7, epoch, MixerDeck::A, a, 4, audio.page(2), late), "late refill enters FIFO");
    const auto at = static_cast<uint64_t>(after.sourceFrame);
    exact(sample(e), &audio.original[2 * at], "late refill remains bit-exact dry");
    check(e.completedStructuralSequence() == 7 && late == WindowResult::Refused,
          "the actual stale refill is refused at consumption");

    auto incomplete = audio.page(6);
    incomplete.frames = static_cast<uint32_t>(at + 2 - first);
    WindowResult missing;
    check(e.refillSignedStemPage(8, epoch, MixerDeck::A, a, 4, incomplete, missing), "short refill enters FIFO");
    exact(sample(e), &audio.original[2 * (at + 1)], "short refill remains bit-exact dry");
    check(e.completedStructuralSequence() == 8 && missing == WindowResult::Refused,
          "coverage must include the second live interpolation tap");

    Audio successor;
    for (auto& value : successor.stems[0]) value *= 2;
    WindowResult fresh;
    check(e.refillSignedStemPage(9, epoch, MixerDeck::A, a, 4, successor.page(6), fresh), "fresh traversal refill");
    check(e.setMixerFader(10, epoch, MixerDeck::A, a, 1), "another mixer outcome may follow this refill");
    correction(e, successor, 0, "fresh backing resumes wet with the original cut and the same raw clock");
    receipt(e, 10, MixerResult::Applied);
    check(fresh == WindowResult::Applied, "per-attempt refill receipt survives later mixer publication");

    WindowResult retired, afterRetire;
    check(e.retireSignedStemPage(11, epoch, MixerDeck::A, a, 4, &retired), "retire exact binding");
    check(e.refillSignedStemPage(12, epoch, MixerDeck::A, a, 4, audio.page(6), afterRetire),
          "in-flight refill against retiring binding enters FIFO");
    exact(sample(e), &audio.original[2 * (at + 3)], "consumed retirement is bit-exact dry");
    check(e.completedStructuralSequence() == 12 && retired == WindowResult::Applied &&
          afterRetire == WindowResult::Refused, "retired binding cannot be rearmed by a queued refill");
}
} // namespace

int main(int argc, char** argv) {
    if (argc == 2 && std::strcmp(argv[1], "stale_traversal") == 0) {
        staleTraversal();
        return 0;
    }
    if (argc == 2 && std::strcmp(argv[1], "dry_reference") == 0) {
        dryReference();
        return 0;
    }
    check(argc == 1, "unexpected signed stem test selector");
    contributions();
    ownership();
    fallback();
    existingStrip();
}
