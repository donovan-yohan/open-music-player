#include "soundq_transport.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <limits>
#include <thread>
#include <new>
#include <cstdlib>
#include <cmath>
#include <cstdio>
#include <stdexcept>
#include <string_view>
#include <vector>

namespace heap_probe {
thread_local bool callback = false;
std::atomic<unsigned> operations{0};
void hit() noexcept { if (callback) operations.fetch_add(1, std::memory_order_relaxed); }
}
void* operator new(std::size_t bytes) {
    heap_probe::hit();
    if (void* memory = std::malloc(bytes == 0 ? 1 : bytes)) return memory;
    throw std::bad_alloc();
}
void* operator new[](std::size_t bytes) { return ::operator new(bytes); }
void operator delete(void* memory) noexcept { heap_probe::hit(); std::free(memory); }
void operator delete[](void* memory) noexcept { ::operator delete(memory); }
void* operator new(std::size_t bytes, std::align_val_t alignment) {
    heap_probe::hit();
    void* memory = nullptr;
    if (posix_memalign(&memory, static_cast<std::size_t>(alignment), bytes == 0 ? 1 : bytes) != 0)
        throw std::bad_alloc();
    return memory;
}
void* operator new[](std::size_t bytes, std::align_val_t alignment) { return ::operator new(bytes, alignment); }
void operator delete(void* memory, std::align_val_t) noexcept { ::operator delete(memory); }
void operator delete[](void* memory, std::align_val_t) noexcept { ::operator delete(memory); }


namespace soundq::transport::test {
extern std::atomic<unsigned> holdStage;
extern std::atomic<unsigned> reachedStage;
}
using namespace soundq::transport;
namespace {
void check(bool condition, const char* message) {
    if (!condition) throw std::runtime_error(message);
}
void near(double actual, double expected, const char* message) {
    if (!std::isfinite(actual) || std::abs(actual - expected) > 1e-6) {
        std::fprintf(stderr, "%s: actual=%.17g expected=%.17g\n", message, actual, expected);
        throw std::runtime_error(message);
    }
}
Command command(Operation operation, uint64_t sequence, double value = 0, uint32_t deck = 0,
                uint64_t generation = 1) {
    Command result;
    result.operation = operation; result.sequence = sequence; result.value = value;
    result.deck = deck; result.generation = generation;
    return result;
}
Snapshot snapshot(Engine& engine) {
    Snapshot result;
    check(engine.snapshot(result), "coherent snapshot");
    return result;
}
PcmWindow window(const float* samples, uint64_t first, uint32_t frames) {
    PcmWindow result;
    result.count = 1; result.pages[0] = {samples, first, frames};
    return result;
}
void conditional_window_fifo() {
    const std::array<float, 16> pcm{1, -2, 3, -4, 5, -6, 7, -8,
                                    9, -10, 11, -12, 13, -14, 15, -16};
    Engine engine(48000);
    check(engine.assignPaged(0, 1, 1, {8, 48000, 42}, window(pcm.data(), 0, 2)), "FIFO initial [0,2)");
    check(engine.submit(command(Operation::Play, 2)), "FIFO playing");
    engine.render(nullptr, 0);
    check(engine.completedStructuralSequence() == 2, "FIFO initial receipt");
    WindowResult a = WindowResult::Refused, b = WindowResult::Applied;
    check(engine.publishCoveringWindow(0, 3, 1, window(pcm.data(), 0, 8), a), "FIFO A [0,8) admitted");
    check(engine.publishCoveringWindow(0, 4, 1, window(pcm.data() + 8, 4, 4), b), "FIFO B [4,8) admitted");
    check(engine.completedStructuralSequence() == 2, "FIFO results not yet borrowed back");
    std::array<float, 8> output{};
    engine.render(output.data(), 4);
    check(engine.completedStructuralSequence() == 4, "both attempts completed after the block");
    const auto state = snapshot(engine).decks[0];
    std::printf("conditional FIFO: A=%s B=%s cursor=%.17g missing=%llu PCM=",
                a == WindowResult::Applied ? "Applied" : "Refused",
                b == WindowResult::Applied ? "Applied" : "Refused", state.sourceFrame,
                static_cast<unsigned long long>(state.missingPcmFrames));
    for (float sample : output) std::printf(" %.9g", sample);
    std::puts("");
    check(a == WindowResult::Applied && b == WindowResult::Refused && state.sourceFrame == 4 &&
          state.missingPcmFrames == 0 && output == std::array<float, 8>{1, -2, 3, -4, 5, -6, 7, -8},
          "later refused B must not discard applied A or starve its exact stereo block");
}
void conditional_window_protects_fifo_predecessor() {
    const std::array<float, 16> a{1, -2, 3, -4, 5, -6, 7, -8,
                                  9, -10, 11, -12, 13, -14, 15, -16};
    const std::array<float, 16> c{-1, 2, -3, 4, -5, 6, -7, 8,
                                  -9, 10, -11, 12, -13, 14, -15, 16};
    for (const bool finalExtension : {false, true}) {
        Engine engine(48000);
        check(engine.assignPaged(0, 1, 1, {8, 48000, 42}, window(a.data(), 0, 2)), "conditional short original");
        check(engine.submit(command(Operation::Play, 2)), "conditional FIFO play");
        PcmWindow adjacent = window(a.data(), 0, 3);
        adjacent.count = 2; adjacent.pages[1] = {a.data() + 6, 3, 5};
        WindowResult first{}, weaker{}, later{};
        check(engine.publishCoveringWindow(0, 3, 1, adjacent, first), "two adjacent pages extend original");
        check(engine.publishCoveringWindow(0, 4, 1, window(a.data(), 0, 2), weaker), "weaker B has initial pair");
        if (finalExtension)
            check(engine.publishCoveringWindow(0, 5, 1, window(c.data(), 0, 8), later), "eligible C after refused B");
        std::array<float, 8> pcm{};
        engine.render(pcm.data(), 4);
        check(engine.completedStructuralSequence() == (finalExtension ? 5 : 4), "full-block sequence receipt");
        const auto& expected = finalExtension ? c : a;
        const auto d = snapshot(engine).decks[0];
        check(first == WindowResult::Applied && weaker == WindowResult::Refused &&
              (!finalExtension || later == WindowResult::Applied) &&
              std::equal(pcm.begin(), pcm.end(), expected.begin()) && d.sourceFrame == 4 &&
              d.missingPcmFrames == 0 && d.residentPages == (finalExtension ? 1 : 2),
              "B cannot give back A's newly playable prefix; eligible C still wins in order");
    }
}
void conditional_window_supersession() {
    const std::array<float, 16> pcm{1, -2, 3, -4, 5, -6, 7, -8,
                                    9, -10, 11, -12, 13, -14, 15, -16};
    const std::array<float, 16> next{-1, 2, -3, 4, -5, 6, -7, 8,
                                     -9, 10, -11, 12, -13, 14, -15, 16};
    enum class Replacement { Window, WindowRate, Paged, Resident, Unassign };
    for (const auto kind : {Replacement::Window, Replacement::WindowRate, Replacement::Paged,
                           Replacement::Resident, Replacement::Unassign}) {
        Engine engine(48000);
        auto borrowed = std::make_unique<std::array<float, 16>>(pcm);
        check(engine.assignPaged(0, 1, 1, {8, 48000, 42}, window(pcm.data(), 0, 2)), "supersession original");
        check(engine.submit(command(Operation::Play, 2)), "supersession original play");
        engine.render(nullptr, 0);
        WindowResult accepted{}, refused = WindowResult::Applied;
        check(engine.publishCoveringWindow(0, 3, 1, window(borrowed->data(), 0, 2), accepted), "earlier window covers FIFO cursor");
        check(engine.publishCoveringWindow(0, 4, 1, window(pcm.data() + 8, 4, 4), refused), "earlier window misses FIFO cursor");
        check(engine.submit(command(Operation::Seek, 5, 4)), "seek after both attempts but before supersession");
        uint64_t receipt = 6;
        WindowResult after = WindowResult::Applied;
        switch (kind) {
        case Replacement::Window:
            check(engine.publishWindow(0, 6, 1, window(next.data(), 0, 8)), "unconditional Window supersedes");
            check(engine.publishCoveringWindow(0, ++receipt, 1, window(pcm.data(), 0, 2), after),
                  "later conditional cannot steal unconditional residency");
            break;
        case Replacement::WindowRate:
            check(engine.publishWindowRate(0, 6, 1, window(next.data(), 0, 8), 0.5), "WindowRate supersedes");
            break;
        case Replacement::Paged:
            check(engine.assignPaged(0, 6, 2, {8, 48000, 43}, window(next.data(), 0, 8)), "paged generation supersedes");
            check(engine.submit(command(Operation::Play, ++receipt, 0, 0, 2)), "paged successor play");
            break;
        case Replacement::Resident: {
            auto assign = command(Operation::Assign, 6, 0, 0, 2);
            assign.source = {next.data(), 8, 48000, 43};
            check(engine.submit(assign), "resident generation supersedes");
            check(engine.submit(command(Operation::Play, ++receipt, 0, 0, 2)), "resident successor play");
            break;
        }
        case Replacement::Unassign:
            check(engine.unassign(0, 6, 1), "unassign supersedes");
            break;
        }
        std::array<float, 2> audio{};
        engine.render(audio.data(), 1);
        check(engine.completedStructuralSequence() == receipt, "supersession post-block receipt");
        check(accepted == WindowResult::Applied && refused == WindowResult::Refused &&
              (kind != Replacement::Window || after == WindowResult::Refused), "supersession receipts retain their own tap-pair decisions");
        borrowed.reset();
        const auto d = snapshot(engine).decks[0];
        if (kind == Replacement::Unassign) {
            check(audio == std::array<float, 2>{} && d.generation == 1 && d.identity == 0 && !d.playing &&
                  d.sourceFrame == 0 && d.residentPages == 0, "unassign wins and keeps generation tombstone");
        } else if (kind == Replacement::Window || kind == Replacement::WindowRate) {
            const double pace = kind == Replacement::Window ? 1 : 0.5;
            check(audio == std::array<float, 2>{-9, 10} && d.generation == 1 && d.identity == 42 &&
                  d.sourceFrame == 4 + pace && d.rate == pace && d.missingPcmFrames == 0,
                  "unconditional replacement owns PCM and WindowRate owns pace");
        } else {
            check(audio == std::array<float, 2>{-1, 2} && d.generation == 2 && d.identity == 43 &&
                  d.sourceFrame == 1 && d.missingPcmFrames == 0, "new assignment owns PCM and begins at its own cursor");
        }
        engine.render(nullptr, 1); // no old descriptors reachable after reclaim
    }
}
void conditional_window_armed_crossfade(bool covering) {
    const std::array<float, 16> outgoing{1, -2, 3, -4, 5, -6, 7, -8,
                                         9, -10, 11, -12, 13, -14, 15, -16};
    const std::array<float, 16> incoming{2, -1, 4, -3, 6, -5, 8, -7,
                                         10, -9, 12, -11, 14, -13, 16, -15};
    const std::array<float, 8> replacement{-2, 1, -4, 3, -6, 5, -8, 7};
    Engine engine(48000);
    check(engine.assignPaged(0, 1, 1, {8, 48000, 42}, window(outgoing.data(), 0, 8)), "assign outgoing");
    check(engine.assignPaged(1, 2, 1, {8, 48000, 43}, window(incoming.data(), 0, 8)), "assign incoming");
    check(engine.crossfade(3, 0, 1, 1, 1, 4), "arm four-frame fade");
    check(engine.submit(command(Operation::Play, 4)), "play the armed pair");
    engine.render(nullptr, 3);
    const auto armed = snapshot(engine).decks;
    check(armed[0].sourceFrame == 3 && armed[0].playing && armed[1].sourceFrame == 0 &&
          !armed[1].playing && armed[1].boundaryGain == 0, "block starts before the armed threshold");

    WindowResult result{};
    check(engine.publishCoveringWindow(1, 5, 1, window(replacement.data(), 0, covering ? 4 : 2), result),
          "incoming replacement covering the current pair queued");
    check(engine.completedStructuralSequence() == 4, "replacement pending before render");
    std::array<float, 8> pcm{};
    const auto heapBefore = heap_probe::operations.load();
    heap_probe::callback = true;
    engine.render(pcm.data(), 4);
    heap_probe::callback = false;
    const auto receipt = engine.completedStructuralSequence();
    check(receipt == 5, "replacement decision published after the block");
    const auto state = snapshot(engine).decks;
    std::printf("armed crossfade (%s): result=%s receipt=%llu cursors=%.17g,%.17g missing=%llu,%llu stereo=",
                covering ? "covering" : "short", result == WindowResult::Applied ? "Applied" : "Refused",
                static_cast<unsigned long long>(receipt), state[0].sourceFrame, state[1].sourceFrame,
                static_cast<unsigned long long>(state[0].missingPcmFrames),
                static_cast<unsigned long long>(state[1].missingPcmFrames));
    for (float sample : pcm) std::printf(" %.9g", sample);
    std::puts("");

    // Independent unit-rate PCM oracle: one outgoing-only frame then three
    // overlap frames, with gains for phases 0, pi/8 and pi/4.
    const std::array<double, 4> a{1, 1, 0.9238795325112867, 0.7071067811865476};
    const std::array<double, 4> b{0, 0, 0.3826834323650898, 0.7071067811865476};
    const auto* in = covering ? replacement.data() : incoming.data();
    bool stereo = true;
    for (std::size_t frame = 0; frame < a.size(); ++frame) {
        for (std::size_t channel = 0; channel < 2; ++channel) {
            const auto expected = a[frame] * outgoing[(frame + 3) * 2 + channel] +
                b[frame] * in[(frame ? frame - 1 : 0) * 2 + channel];
            stereo = stereo && std::abs(pcm[2 * frame + channel] - expected) <= 1e-6;
        }
    }
    const bool decision = result == (covering ? WindowResult::Applied : WindowResult::Refused);
    const bool cursors = state[0].sourceFrame == 7 && state[1].sourceFrame == 3 &&
        state[0].playing && state[1].playing;
    const bool missing = state[0].missingPcmFrames == 0 && state[1].missingPcmFrames == 0;
    std::printf("armed crossfade assertions: decision=%d stereo=%d cursors=%d no-missing=%d\n",
                decision, stereo, cursors, missing);
    check(decision && stereo && cursors && missing, "conditional incoming window must preserve the admitted overlap");
    check(heap_probe::operations.load() == heapBefore, "crossfade admission neither allocates nor frees");
}
void conditional_window_crossfade_fifo(bool refillFirst) {
    const std::array<float, 16> outgoing{1, -2, 3, -4, 5, -6, 7, -8,
                                         9, -10, 11, -12, 13, -14, 15, -16};
    const std::array<float, 16> incoming{2, -1, 4, -3, 6, -5, 8, -7,
                                         10, -9, 12, -11, 14, -13, 16, -15};
    Engine engine(48000);
    check(engine.assignPaged(0, 1, 1, {8, 48000, 42}, window(outgoing.data(), 0, 5)), "short outgoing residency");
    check(engine.assignPaged(1, 2, 1, {8, 48000, 43}, window(incoming.data(), 0, 8)), "full incoming residency");
    check(engine.submit(command(Operation::Seek, 3, 3)), "seek just before the boundary");
    engine.render(nullptr, 0);
    WindowResult shortIn{}, refill{};
    // Both changes precede Crossfade and Play in the callback's FIFO.
    check(engine.publishCoveringWindow(refillFirst ? 0 : 1, 4, 1,
          refillFirst ? window(outgoing.data(), 0, 8) : window(incoming.data(), 0, 2),
          refillFirst ? refill : shortIn), "first paired attempt");
    check(engine.publishCoveringWindow(refillFirst ? 1 : 0, 5, 1,
          refillFirst ? window(incoming.data(), 0, 2) : window(outgoing.data(), 0, 8),
          refillFirst ? shortIn : refill), "second paired attempt");
    check(engine.crossfade(6, 0, 1, 1, 1, 4), "arm after both windows");
    check(engine.submit(command(Operation::Play, 7)), "start after both windows");
    std::array<float, 8> pcm{};
    engine.render(pcm.data(), 4);
    check(engine.completedStructuralSequence() == 7, "cross-deck FIFO receipt");
    const auto d = snapshot(engine).decks;
    std::printf("cross-deck FIFO (%s first): in=%s out=%s cursors=%.17g,%.17g missing=%llu,%llu\n",
                refillFirst ? "out" : "in", shortIn == WindowResult::Applied ? "Applied" : "Refused",
                refill == WindowResult::Applied ? "Applied" : "Refused", d[0].sourceFrame, d[1].sourceFrame,
                static_cast<unsigned long long>(d[0].missingPcmFrames),
                static_cast<unsigned long long>(d[1].missingPcmFrames));
    check(refill == WindowResult::Applied, "outgoing refill may extend an already blocked prefix");
    check(shortIn == (refillFirst ? WindowResult::Refused : WindowResult::Applied), "incoming sees the FIFO predecessor's actual reach");
    check(d[0].sourceFrame == (refillFirst ? 7 : 5) && d[1].sourceFrame == (refillFirst ? 3 : 1), "cross-deck cursors");
    check(d[0].missingPcmFrames == 0 && d[1].missingPcmFrames == (refillFirst ? 0 : 2), "cross-deck misses");
    check(std::equal(pcm.begin(), pcm.begin() + 4, outgoing.begin() + 6), "cross-deck starts with outgoing stereo");
    if (refillFirst) {
        near(pcm[4], 11 * 0.9238795325112867 + 4 * 0.3826834323650898, "cross-deck overlap left");
        near(pcm[5], -12 * 0.9238795325112867 - 3 * 0.3826834323650898, "cross-deck overlap right");
        near(pcm[6], 19 * 0.7071067811865476, "cross-deck overlap final left");
        near(pcm[7], -19 * 0.7071067811865476, "cross-deck overlap final right");
    } else check(std::all_of(pcm.begin() + 4, pcm.end(), [](float s) { return s == 0; }), "existing incoming gap still stalls the pair");
}
void conditional_window_crossfade_controls() {
    enum class Case { Cancelled, NotReached, BlockedBeforeFade, GenuineStall, ShortOutgoing, Active, Ramped, Reverse };
    const std::array<float, 16> a{1, -2, 3, -4, 5, -6, 7, -8, 9, -10, 11, -12, 13, -14, 15, -16};
    const std::array<float, 16> b{2, -1, 4, -3, 6, -5, 8, -7, 10, -9, 12, -11, 14, -13, 16, -15};
    constexpr double c = 0.9238795325112867, s = 0.3826834323650898, m = 0.7071067811865476;
    bool all = true;
    for (const auto kind : {Case::Cancelled, Case::NotReached, Case::BlockedBeforeFade,
                           Case::GenuineStall, Case::ShortOutgoing, Case::Active, Case::Ramped, Case::Reverse}) {
        const bool stall = kind == Case::GenuineStall || kind == Case::ShortOutgoing;
        const bool active = kind == Case::Active, ramped = kind == Case::Ramped, reverse = kind == Case::Reverse;
        Engine engine(48000);
        check(engine.assignPaged(0, 1, 1, {8, 48000, 42}, window(a.data(), 0, kind == Case::BlockedBeforeFade ? 4 : 8)),
              "crossfade control outgoing assignment");
        check(engine.assignPaged(1, 2, 1, {8, 48000, 43}, window(b.data(), 0, stall ? 2 : 8)), "crossfade control incoming assignment");
        check(engine.submit(command(Operation::Seek, 3, kind == Case::NotReached ? 0 : 3)), "crossfade control seek");
        uint64_t seq = 4;
        check(engine.crossfade(seq, 0, 1, 1, 1, 4), "crossfade control arm");
        if (reverse) {
            check(engine.submit(command(Operation::SetRate, ++seq, -1, 1)), "prepare reverse incoming rate");
            engine.render(nullptr, 128); // both decks remain paused
        }
        check(engine.submit(command(Operation::Play, ++seq)), "crossfade control play");
        engine.render(nullptr, active ? 2 : 0);
        if (active) {
            const auto d = snapshot(engine).decks;
            check(d[0].sourceFrame == 5 && d[1].sourceFrame == 1 && d[1].playing, "positive already active fade");
        }
        WindowResult result{};
        if (kind != Case::GenuineStall) {
            const bool out = kind == Case::ShortOutgoing;
            const auto start = reverse ? 4 : active ? 1 : 0;
            const auto candidate = out ? window(a.data() + 6, 3, 4) : window(b.data() + 2 * start, start, 2);
            check(engine.publishCoveringWindow(out ? 0 : 1, ++seq, 1, candidate, result), "crossfade control window queued");
        }
        if (kind == Case::Cancelled) check(engine.crossfade(++seq, 0, 1, 1, 1, 0), "cancel after conditional window");
        if (ramped) check(engine.submit(command(Operation::SetRate, ++seq, -1, 1)), "signed incoming ramp after conditional window");
        if (reverse) check(engine.submit(command(Operation::Seek, ++seq, 4, 1)), "seek into reverse incoming after conditional window");
        std::array<float, 8> pcm{};
        const uint32_t frames = active ? 2 : (stall || ramped || reverse ? 4 : 3);
        engine.render(pcm.data(), frames);
        check(engine.completedStructuralSequence() == seq, "crossfade control receipt");
        const auto d = snapshot(engine).decks;
        std::array<double, 8> expected{};
        double out = 0, in = 0;
        uint64_t missingOut = 0, missingIn = 0;
        switch (kind) {
        case Case::Cancelled: out = 6; expected = {7, -8, 9, -10, 11, -12}; break;
        case Case::NotReached: out = 3; expected = {1, -2, 3, -4, 5, -6}; break;
        case Case::BlockedBeforeFade: out = 3; missingOut = 3; break;
        case Case::GenuineStall:
        case Case::ShortOutgoing: out = 5; in = 1; missingIn = 2; expected = {7, -8, 9, -10}; break;
        case Case::Active: out = 7; in = 3; expected = {11*c + 4*s, -12*c - 3*s, 19*m, -19*m}; break;
        case Case::Ramped:
            out = 7; in = 183. / 64;
            expected = {7, -8, 9, -10, 11*c + 3.9375*s*61/64, -12*c - 2.9375*s*61/64,
                        (13 + 5.84375*60/64)*m, (-14 - 4.84375*60/64)*m};
            near(d[1].rate, 60. / 64, "incoming ramp includes the paused frame before activation");
            break;
        case Case::Reverse:
            out = 7; in = 1; expected = {7, -8, 9, -10, 11*c + 8*s, -12*c - 7*s, 19*m, -19*m};
            near(d[1].rate, -1, "incoming reverse rate persists");
            break;
        }
        const bool decision = kind == Case::GenuineStall || result == ((active || ramped || reverse) ? WindowResult::Refused : WindowResult::Applied);
        const bool cursors = d[0].sourceFrame == out && d[1].sourceFrame == in && d[1].playing == (in > 0);
        const bool misses = d[0].missingPcmFrames == missingOut && d[1].missingPcmFrames == missingIn;
        bool stereo = true;
        for (uint32_t i = 0; i < 2 * frames; ++i) stereo = stereo && std::abs(pcm[i] - expected[i]) <= 1e-6;
        std::printf("crossfade control %d: decision=%d stereo=%d cursors=%d missing=%d\n", int(kind), decision, stereo, cursors, misses);
        all = all && decision && stereo && cursors && misses;
    }
    check(all, "crossfade control decisions and rendered states");
}
void conditional_window_crossfade_eof_reverse() {
    const std::array<float, 16> a{1, -2, 3, -4, 5, -6, 7, -8, 9, -10, 11, -12, 13, -14, 15, -16};
    const std::array<float, 16> b{2, -1, 4, -3, 6, -5, 8, -7, 10, -9, 12, -11, 14, -13, 16, -15};
    Engine engine(48000);
    check(engine.assignPaged(0, 1, 1, {8, 48000, 42}, window(a.data(), 0, 8)), "EOF reverse outgoing");
    check(engine.assignPaged(1, 2, 1, {8, 48000, 43}, window(b.data(), 0, 5)), "EOF reverse incoming");
    check(engine.submit(command(Operation::Seek, 3, 3)) && engine.crossfade(4, 0, 1, 1, 1, 4) &&
          engine.submit(command(Operation::Play, 5)), "EOF reverse start overlap");
    engine.render(nullptr, 4);
    const auto active = snapshot(engine).decks;
    check(active[0].sourceFrame == 7 && active[1].sourceFrame == 3 && active[1].playing, "one fade step remains");
    check(engine.submit(command(Operation::Pause, 6)) && engine.submit(command(Operation::SetRate, 7, -1)), "settle reverse while paused");
    engine.render(nullptr, 128);
    check(engine.submit(command(Operation::Play, 8)) && engine.submit(command(Operation::Seek, 9, 8)), "seek playing outgoing to EOF");
    WindowResult result{};
    check(engine.publishCoveringWindow(0, 10, 1, window(a.data() + 12, 6, 2), result), "short outgoing covers EOF reverse pair");
    std::array<float, 6> pcm{};
    engine.render(pcm.data(), 3);
    check(engine.completedStructuralSequence() == 10, "EOF reverse receipt");
    const auto d = snapshot(engine).decks;
    std::printf("EOF reverse: result=%s cursors=%.17g,%.17g missing=%llu,%llu\n",
                result == WindowResult::Applied ? "Applied" : "Refused", d[0].sourceFrame, d[1].sourceFrame,
                static_cast<unsigned long long>(d[0].missingPcmFrames), static_cast<unsigned long long>(d[1].missingPcmFrames));
    check(result == WindowResult::Refused && d[0].sourceFrame == 4 && d[1].sourceFrame == 4 &&
          d[0].missingPcmFrames == 0 && d[1].missingPcmFrames == 2, "EOF sentinel consumes the last fade step without its gate");
    constexpr double c = 0.9238795325112867, s = 0.3826834323650898;
    near(pcm[0], 15*s + 8*c, "EOF reverse stereo left");
    near(pcm[1], -16*s - 7*c, "EOF reverse stereo right");
    for (std::size_t i = 2; i < pcm.size(); ++i) near(pcm[i], 0, "fade is over while only outgoing cursor advances");
}
void conditional_window_sparse_trajectory() {
    const std::array<float, 20> pcm{1, -2, 3, -4, 5, -6, 7, -8, 9, -10,
                                    11, -12, 13, -14, 15, -16, 17, -18, 19, -20};
    PcmWindow skipped = window(pcm.data(), 0, 2);
    skipped.count = 3;
    skipped.pages[1] = {pcm.data() + 8, 4, 2}; skipped.pages[2] = {pcm.data() + 16, 8, 2};
    PcmWindow missing = skipped;
    missing.count = 2; missing.pages[1] = skipped.pages[2];
    Engine engine(48000);
    check(engine.assignPaged(0, 1, 1, {10, 192000, 42}, window(pcm.data(), 0, 10)), "sparse reference source");
    check(engine.submit(command(Operation::Play, 2)), "sparse play");
    WindowResult a{}, b = WindowResult::Applied;
    check(engine.publishCoveringWindow(0, 3, 1, skipped, a), "sparse window can skip gaps between actual pairs");
    check(engine.publishCoveringWindow(0, 4, 1, missing, b), "sparse candidate covers extrema but not interior pair");
    std::array<float, 6> output{};
    engine.render(output.data(), 3);
    check(engine.completedStructuralSequence() == 4, "sparse receipt");
    const auto d = snapshot(engine).decks[0];
    check(a == WindowResult::Applied && b == WindowResult::Refused && d.residentPages == 3 &&
          output == std::array<float, 6>{1, -2, 9, -10, 17, -18} && d.sourceFrame == 10 &&
          !d.playing && d.naturalEndCount == 1 && d.missingPcmFrames == 0,
          "exact discrete trajectory allows jumped gaps but guards a missing interior pair");
}
void conditional_window_capacity_and_receipt() {
    constexpr uint32_t frames = 4096;
    auto a = std::make_unique<std::vector<float>>((frames + 1) * 2, 0.25F);
    auto b = std::make_unique<std::vector<float>>((frames + 1) * 2, -0.125F);
    const auto next = std::array<float, 6>{0.5F, -0.5F, 0.75F, -0.75F, 1, -1};
    Engine engine(48000);
    check(engine.assignPaged(0, 1, 1, {frames + 3, 48000, 42}, window(a->data(), 0, 2)), "capacity original A");
    check(engine.assignPaged(1, 2, 1, {frames + 3, 48000, 43}, window(b->data(), 0, 2)), "capacity original B");
    check(engine.submit(command(Operation::Play, 3)) && engine.submit(command(Operation::Play, 4, 0, 1)), "capacity play both");
    engine.render(nullptr, 0);
    std::array<WindowResult, 64> results{};
    for (uint32_t i = 0; i < results.size(); ++i) {
        const auto deck = i % 2;
        check(engine.publishCoveringWindow(deck, i + 5, 1, window((deck ? b : a)->data(), 0, frames + 1), results[i]),
              "one captured full FIFO of conditional attempts");
    }
    WindowResult overflow = WindowResult::Applied;
    check(!engine.publishCoveringWindow(0, 69, 1, window(a->data(), 0, 2), overflow), "conditional FIFO overflow refused");
    const auto heapBefore = heap_probe::operations.load();
    std::vector<float> audio(frames * 2);
    test::reachedStage.store(0); test::holdStage.store(4);
    std::thread callback([&] {
        heap_probe::callback = true;
        engine.render(audio.data(), frames);
        heap_probe::callback = false;
    });
    while (test::reachedStage.load(std::memory_order_acquire) != 4) std::this_thread::yield();
    // Reuse every FIFO slot before resolution/rendering of the copied batch.
    bool reused = true;
    for (uint64_t seq = 69; seq < 133; ++seq)
        reused = engine.publishWindow(seq % 2, seq, 1, window(next.data(), frames, 2)) && reused;
    test::holdStage.store(3, std::memory_order_release);
    while (test::reachedStage.load(std::memory_order_acquire) != 3) std::this_thread::yield();
    const auto beforeReceipt = engine.completedStructuralSequence();
    // The mix and snapshot are physically ready, but result words are still
    // borrowed. Do not read them until the structural receipt is released.
    test::holdStage.store(0, std::memory_order_release); callback.join();
    check(reused && beforeReceipt == 4 && engine.completedStructuralSequence() == 68, "FIFO capacity frees before result borrowing ends");
    check(std::all_of(results.begin(), results.end(), [](auto r) { return r == WindowResult::Applied; }) &&
          overflow == WindowResult::Applied, "all 64 admitted attempts get their own result, overflow untouched");
    check(std::all_of(audio.begin(), audio.end(), [](float sample) { return sample == 0.125F; }), "both decks render exact full FIFO mix");
    const auto d = snapshot(engine).decks;
    check(d[0].sourceFrame == frames && d[1].sourceFrame == frames &&
          d[0].missingPcmFrames == 0 && d[1].missingPcmFrames == 0, "interleaved decks protect independent trajectories");
    std::array<float, 2> later{};
    engine.render(later.data(), 1);
    check(engine.completedStructuralSequence() == 132 && later == std::array<float, 2>{1, -1}, "later batch owns render and receipt");
    a.reset(); b.reset();
    WindowResult latest = WindowResult::Applied;
    check(engine.publishCoveringWindow(1, 133, 1, window(next.data(), frames, 3), latest), "earlier deck 1 extends");
    check(engine.publishCoveringWindow(0, 134, 1, {}, latest), "later deck 0 refuses");
    engine.render(nullptr, 0);
    check(engine.completedStructuralSequence() == 134 && latest == WindowResult::Refused,
          "shared last-result slot follows FIFO, not deck traversal order");
    std::array<float, 4> tail{};
    engine.render(tail.data(), 2);
    check(tail == std::array<float, 4>{0.75F, -0.75F, 1, -1}, "earlier deck 1 really installed despite the final refusal");
    check(heap_probe::operations.load() == heapBefore, "conditional capacity callback neither allocates nor frees");
}
void paged_seam_fractional_reverse() {
    const std::array<float, 16> continuous{1, -1, 3, -3, 7, -7, 13, -13,
                                          21, -21, 31, -31, 43, -43, 57, -57};
    const std::vector<float> firstPage(continuous.begin(), continuous.begin() + 8);
    const std::vector<float> secondPage(continuous.begin() + 8, continuous.end());
    PcmWindow pages = window(firstPage.data(), 0, 4);
    pages.count = 2; pages.pages[1] = {secondPage.data(), 4, 4};
    Engine paged(48000), full(48000);
    check(paged.assignPaged(0, 1, 1, {8, 24000, 77}, pages), "paged assignment admitted");
    auto assign = command(Operation::Assign, 1);
    assign.source = {continuous.data(), 8, 24000, 77};
    check(full.submit(assign), "continuous reference admitted");
    for (double rate : {1.0, -1.0}) {
        for (Engine* engine : {&paged, &full}) {
            check(engine->submit(command(Operation::SetRate, rate > 0 ? 2 : 6, rate)), "rate admitted");
            engine->render(nullptr, 128);
            check(engine->submit(command(Operation::Seek, rate > 0 ? 3 : 7, rate > 0 ? 2.25 : 6.75)), "seam seek");
            check(engine->submit(command(Operation::Play, rate > 0 ? 4 : 8)), "seam play");
        }
        std::array<float, 24> actual{}, expected{};
        paged.render(actual.data(), 12); full.render(expected.data(), 12);
        check(actual == expected, "seam/final-clamp fractional PCM bit identical");
        const auto state = snapshot(paged).decks[0];
        check(state.generation == 1 && state.identity == 77 && state.residentPages == 2,
              "logical assignment and coherent resident descriptors");
        check(state.missingPcmFrames == 0, "adjacent pages have both interpolation taps");
        near(state.sourceFrame, snapshot(full).decks[0].sourceFrame, "fractional seam cursor");
        if (rate > 0) {
            check(state.eofCount == 1 && !state.playing, "logical EOF only at source extent");
            check(paged.submit(command(Operation::Pause, 5)), "pause paged for reverse settle");
            check(full.submit(command(Operation::Pause, 5)), "pause reference for reverse settle");
        }
    }
    Engine rolling(48000), reference(48000);
    check(rolling.assignPaged(0, 1, 1, {8, 24000, 77}, pages), "ramped paged reference");
    assign.sequence = 1;
    check(reference.submit(assign), "ramped continuous reference");
    for (Engine* engine : {&rolling, &reference}) {
        check(engine->submit(command(Operation::Seek, 2, 3.25)), "ramped seam seek");
        check(engine->submit(command(Operation::SetGain, 3, 0.2)), "window gain ramp");
        auto begin = command(Operation::BeginScratch, 4); begin.gesture = 1;
        check(engine->submit(begin), "window reference gesture");
        check(engine->move({0, 1, 1, 5, 7, -0.75}), "window reference rate ramp");
    }
    std::array<float, 38> actual{}, expected{};
    rolling.render(actual.data(), 19); reference.render(expected.data(), 19);
    check(actual == expected, "pre-window live ramps match");
    check(rolling.publishWindow(0, 6, 1, pages), "replace descriptors without resetting live ramps");
    for (unsigned block = 0; block < 8; ++block) {
        rolling.render(actual.data(), 19); reference.render(expected.data(), 19);
        check(actual == expected, "window preserves every gain/rate ramp output sample");
        const auto a = snapshot(rolling).decks[0];
        const auto b = snapshot(reference).decks[0];
        check(a.sourceFrame == b.sourceFrame && a.rate == b.rate && a.eofCount == b.eofCount &&
              a.playing == b.playing && a.scratching == b.scratching && a.gesture == b.gesture,
              "live window replacement preserves exact policy and EOF transitions");
    }
}
void starvation_holds_only_missing_deck() {
    const std::array<float, 16> pcm{1, -1, 2, -2, 4, -4, 8, -8, 16, -16, 32, -32, 64, -64, 128, -128};
    Engine engine(48000), peer(48000);
    check(engine.assignPaged(0, 1, 1, {8, 24000, 42}, window(pcm.data(), 0, 2)), "partial source");
    check(engine.submit(command(Operation::Seek, 2, 1.5)), "missing second tap seek");
    auto begin = command(Operation::BeginScratch, 3); begin.gesture = 9;
    check(engine.submit(begin), "starved gesture");
    check(engine.move({0, 1, 9, 4, 888, -1}), "starved reverse ramp");
    check(engine.submit(command(Operation::SetGain, 5, 0)), "starved gain ramp");
    for (Engine* target : {&engine, &peer}) {
        auto c = command(Operation::Assign, 6, 0, 1);
        c.source = {pcm.data(), 8, 24000, 42};
        check(target->submit(c), "independent peer assignment");
        check(target->submit(command(Operation::Play, 7, 0, 1)), "independent peer play");
    }
    std::array<float, 256> actual{}, expected{};
    engine.render(actual.data(), 128); peer.render(expected.data(), 128);
    check(actual == expected, "missing deck silenced, peer PCM bit identical");
    const auto state = snapshot(engine).decks[0];
    near(state.sourceFrame, 1.5, "missing tap holds only missing deck cursor");
    near(state.rate, -1, "rate ramp advances under starvation");
    check(state.eofCount == 0 && state.playing && state.scratching && state.gesture == 9 &&
          state.identity == 42 && state.missingPcmFrames == 127 && state.residentPages == 1,
          "starvation is not EOF and counts active nonzero-rate missed frames");
    // Reverse from logical EOF must not move the sentinel until PCM is available.
    Engine end(48000);
    check(end.assignPaged(0, 1, 1, {8, 48000, 42}, {}), "empty initial window allowed");
    check(end.submit(command(Operation::SetRate, 2, -1)), "EOF reverse target");
    end.render(nullptr, 128);
    check(end.submit(command(Operation::Seek, 3, 8)), "EOF sentinel seek");
    check(end.submit(command(Operation::Play, 4)), "reverse from EOF");
    end.render(nullptr, 3);
    const auto endState = snapshot(end).decks[0];
    near(endState.sourceFrame, 8, "starved reverse preserves logical EOF cursor");
    check(endState.missingPcmFrames == 3 && endState.eofCount == 0, "missing sentinel taps do not synthesize EOF");
}
void residency_updates_and_tombstones() {
    const std::array<float, 16> pcm{1, -1, 2, -2, 4, -4, 8, -8, 16, -16, 32, -32, 64, -64, 128, -128};
    Engine engine(48000);
    check(engine.assignPaged(0, 1, 1, {8, 24000, 42}, window(pcm.data(), 0, 2)), "initial partial window");
    check(engine.submit(command(Operation::Seek, 2, 1.5)), "gap seek");
    check(engine.submit(command(Operation::Play, 3)), "gap play");
    engine.render(nullptr, 3);
    auto before = snapshot(engine).decks[0];
    check(before.missingPcmFrames == 3 && before.eofCount == 0, "missing frames before recovery");
    check(engine.publishWindow(0, 4, 1, window(pcm.data(), 0, 8)), "complete second tap");
    engine.render(nullptr, 0);
    auto after = snapshot(engine).decks[0];
    near(after.sourceFrame, before.sourceFrame, "window preserves fractional cursor");
    check(after.generation == before.generation && after.identity == before.identity &&
          after.rate == before.rate && after.playing == before.playing &&
          after.missingPcmFrames == before.missingPcmFrames && after.eofCount == 0,
          "window changes residency only");
    std::array<float, 2> output{};
    engine.render(output.data(), 1);
    near(output[0], 3, "replenishment resumes held sample"); near(output[1], -3, "resumed right channel");
    check(engine.publishWindow(0, 5, 1, {}), "empty replacement admitted");
    auto begin = command(Operation::BeginScratch, 6); begin.gesture = 19;
    check(engine.submit(begin), "gesture before missing PCM");
    check(engine.move({0, 1, 19, 7, 55, -1}), "ramp before missing PCM");
    engine.render(nullptr, 40);
    before = snapshot(engine).decks[0];
    check(before.residentPages == 0 && before.scratching && before.gesture == 19, "empty residency keeps gesture");
    check(engine.publishWindow(0, 8, 1, window(pcm.data(), 0, 8)), "window during live ramp");
    engine.render(nullptr, 0);
    after = snapshot(engine).decks[0];
    check(after.sourceFrame == before.sourceFrame && after.rate == before.rate &&
          after.scratching && after.gesture == 19 && after.eofCount == before.eofCount,
          "update preserves cursor ramp and lease");
    engine.render(nullptr, 88);
    near(snapshot(engine).decks[0].rate, -1, "window did not reset ramp progress");
    check(engine.unassign(0, 9, 1), "exact generation unassign admitted");
    // Delayed worker storage can disappear after a refused call, even before render.
    auto late = std::make_unique<std::array<float, 2>>(); late->fill(0.5F);
    check(!engine.publishWindow(0, 10, 1, window(late->data(), 0, 1)), "stale completion refused after admitted retirement");
    late.reset();
    check(!engine.move({0, 1, 19, 10, 56, 1}), "unassign revokes producer gesture immediately");
    check(!engine.submit(command(Operation::Play, 10)), "unassigned generation has no source");
    check(!engine.assignPaged(0, 10, 1, {8, 24000, 42}, {}), "tombstone refuses same generation");
    check(!engine.unassign(0, 10, 2), "wrong generation unassign refused");
    check(!engine.unassign(0, 10, 1), "already retired source refused");
    engine.render(nullptr, 0);
    after = snapshot(engine).decks[0];
    check(after.generation == 1 && after.identity == 0 && after.sourceFrame == 0 &&
          !after.playing && !after.scratching && after.gesture == 0 && after.eofCount == 0 &&
          after.missingPcmFrames == 0 && after.residentPages == 0, "render state cleared with generation tombstone");
    check(engine.completedStructuralSequence() == 9, "retirement receipt");
    check(engine.assignPaged(0, 10, 2, {8, 24000, 42}, window(pcm.data(), 0, 8)), "new occurrence larger generation");
    check(!engine.publishWindow(0, 11, 1, window(pcm.data(), 0, 8)), "old completion cannot change replacement");
    check(engine.submit(command(Operation::Play, 11, 0, 0, 2)), "new occurrence plays");
    engine.render(nullptr, 16);
    after = snapshot(engine).decks[0];
    check(after.generation == 2 && after.eofCount == 1 && !after.playing && after.sourceFrame == 8,
          "ordinary successor reaches actual EOF");
    check(engine.publishWindow(0, 12, 2, {}), "replace residency at logical EOF");
    engine.render(nullptr, 1);
    after = snapshot(engine).decks[0];
    check(after.eofCount == 1 && !after.playing && after.sourceFrame == 8 && after.missingPcmFrames == 0,
          "window at EOF does not restart or count starvation");
}
void paged_validation_and_capacity() {
    std::vector<float> pcm(static_cast<std::size_t>(maxPcmPageFrames + 1) * 2, 0.25F);
    Engine engine(48000);
    const PagedSource source{1000000, 48000, 19};
    check(!engine.assignPaged(4, 1, 1, source, {}), "invalid paged deck");
    check(!engine.assignPaged(0, 0, 1, source, {}), "zero sequence");
    check(!engine.assignPaged(0, 1, 0, source, {}), "zero generation");
    // Ordinary streaming can start with an unsealed end; zero is not EOF.
    Engine unsealed(48000);
    check(unsealed.assignPaged(0, 1, 1, {0, 48000, 19}, {}), "unknown ordinary extent is admitted");
    check(unsealed.submit(command(Operation::Play, 2)), "play unsealed empty window");
    unsealed.render(nullptr, 1);
    const auto waiting = snapshot(unsealed).decks[0];
    check(waiting.playing && waiting.missingPcmFrames == 1 && waiting.eofCount == 0,
          "unknown extent with no taps starves, not EOF");
    for (const PagedSource invalid : {PagedSource{0, 0, 19}, PagedSource{0, 48000, 0}, PagedSource{1, 0, 19},
                                      PagedSource{1, 48000, 0}, PagedSource{UINT64_MAX, 48000, 19}})
        check(!engine.assignPaged(0, 1, 1, invalid, {}), "invalid logical extent metadata");
    PcmWindow invalid;
    invalid.count = 5;
    check(!engine.assignPaged(0, 1, 1, source, invalid), "more than four pages");
    for (const PcmPage bad : {PcmPage{nullptr, 0, 1}, PcmPage{pcm.data(), 0, 0},
                             PcmPage{pcm.data(), 0, maxPcmPageFrames + 1},
                             PcmPage{pcm.data(), 1000000, 1}, PcmPage{pcm.data(), UINT64_MAX, 4},
                             PcmPage{reinterpret_cast<const float*>(UINTPTR_MAX - 3), 0, 1},
                             PcmPage{reinterpret_cast<const float*>(1), 0, 1}}) {
        invalid = {}; invalid.count = 1; invalid.pages[0] = bad;
        check(!engine.assignPaged(0, 1, 1, source, invalid), "invalid descriptor arithmetic");
    }
    invalid = window(pcm.data(), 10, 10); invalid.count = 2;
    invalid.pages[1] = {pcm.data(), 19, 2};
    check(!engine.assignPaged(0, 1, 1, source, invalid), "overlapping pages");
    invalid.pages[1] = {pcm.data(), 0, 2};
    check(!engine.assignPaged(0, 1, 1, source, invalid), "unsorted pages");
    pcm[1] = std::numeric_limits<float>::infinity();
    check(!engine.assignPaged(0, 1, 1, source, window(pcm.data(), 0, 1)), "infinite PCM");
    pcm[1] = std::nanf("");
    check(!engine.assignPaged(0, 1, 1, source, window(pcm.data(), 0, 1)), "NaN PCM");
    pcm[1] = 0.25F;
    PcmWindow four;
    four.count = 4;
    for (unsigned i = 0; i < 4; ++i) four.pages[i] = {pcm.data(), i * maxPcmPageFrames, maxPcmPageFrames};
    check(engine.assignPaged(0, 1, 1, source, four), "four maximum pages within large logical source");
    engine.render(nullptr, 0);
    check(snapshot(engine).decks[0].residentPages == 4, "all four resident descriptors coherent");
    check(!engine.publishWindow(0, 2, 1, invalid), "invalid publication refuses without new references");
    for (uint64_t seq = 2; seq <= 65; ++seq)
        check(engine.submit(command(Operation::Pause, seq)), "fill existing 64-slot queue");
    check(!engine.publishWindow(0, 66, 1, {}), "full queue rejects page replacement");
    check(!engine.unassign(0, 66, 1), "full queue rejects unassign");
    check(!engine.assignPaged(0, 66, 2, source, {}), "full queue rejects assignment");
    auto begin = command(Operation::BeginScratch, 66); begin.gesture = 1;
    check(!engine.submit(begin), "all structural kinds share FIFO capacity");
    engine.render(nullptr, 0);
    check(snapshot(engine).decks[0].residentPages == 4, "refused publications do not change current window");
    check(engine.publishWindow(0, 66, 1, {}), "failed assign and unassign left producer ownership unchanged");
    check(engine.submit(command(Operation::Seek, 67, 900000)), "seek uses logical extent, not resident pages");
    check(engine.submit(command(Operation::Play, 68)), "play empty residency");
    engine.render(nullptr, 2);
    check(snapshot(engine).decks[0].missingPcmFrames == 2, "logical seek starves instead of EOF");
    auto assign = command(Operation::Assign, 69, 0, 0, 2);
    assign.source = {pcm.data(), 8, 48000, 19};
    check(engine.submit(assign), "fullPCM can replace paged mode");
    check(!engine.publishWindow(0, 70, 2, {}), "window cannot mutate fullPCM source");
    check(engine.unassign(0, 70, 2), "fullPCM unassign supported");
    engine.render(nullptr, 0);
    check(engine.assignPaged(0, 71, 3, source, {}), "paged mode can follow retired fullPCM");
    Engine leased(48000);
    check(leased.assignPaged(0, 1, 1, source, {}), "lease pressure source");
    auto lease = command(Operation::BeginScratch, 2); lease.gesture = 88;
    check(leased.submit(lease), "lease before full FIFO");
    for (uint64_t seq = 3; seq <= 64; ++seq)
        check(leased.submit(command(Operation::Pause, seq)), "lease full FIFO");
    check(!leased.unassign(0, 65, 1), "failed unassign with active gesture");
    check(!leased.assignPaged(0, 65, 2, source, {}), "failed reassignment with active gesture");
    check(leased.move({0, 1, 88, 65, 1, -1}), "failed unassign/reassign do not revoke gesture");
    leased.render(nullptr, 0);
    check(!leased.unassign(0, 65, 1), "accepted move advanced shared admission sequence");
    check(leased.unassign(0, 66, 1), "retirement can retry with fresh sequence");

}
void structural_receipt_cannot_be_overtaken() {
    auto oldPage = std::make_unique<std::array<float, 16>>(); oldPage->fill(0.25F);
    const std::array<float, 16> nextPage{1, -1, 2, -2, 3, -3, 4, -4, 5, -5, 6, -6, 7, -7, 8, -8};
    Engine engine(48000);
    check(engine.assignPaged(0, 1, 1, {8, 48000, 42}, window(oldPage->data(), 0, 8)), "receipt initial page");
    auto begin = command(Operation::BeginScratch, 2); begin.gesture = 1;
    check(engine.submit(begin), "receipt gesture");
    engine.render(nullptr, 0);
    check(engine.completedStructuralSequence() == 2, "initial postblock receipt");
    test::reachedStage.store(0); test::holdStage.store(1);
    std::array<float, 2> output{};
    std::thread callback([&] { engine.render(output.data(), 1); });
    while (test::reachedStage.load(std::memory_order_acquire) != 1) std::this_thread::yield();
    const bool accepted = engine.publishWindow(0, 3, 1, window(nextPage.data(), 0, 8));
    const bool moved = engine.move({0, 1, 1, 4, 99, 1});
    test::holdStage.store(0, std::memory_order_release); callback.join();
    check(accepted && moved, "window and newer move admitted after block capture");
    check(snapshot(engine).appliedSequence == 4, "move overtook uncaptured structural publication");
    near(output[0], 0.25, "captured block still read old PCM");
    check(engine.completedStructuralSequence() == 2, "mixed applied sequence cannot release uncaptured page update");
    test::reachedStage.store(0); test::holdStage.store(2);
    std::thread replacement([&] { engine.render(output.data(), 1); });
    while (test::reachedStage.load(std::memory_order_acquire) != 2) std::this_thread::yield();
    const bool premature = engine.completedStructuralSequence() >= 3;
    test::holdStage.store(0, std::memory_order_release); replacement.join();
    check(!premature, "structural receipt withheld until postblock completion");
    check(engine.completedStructuralSequence() == 3, "receipt advances by structural sequence, never move maximum");
    oldPage.reset(); // safe after acquire, no current or pending reference to old bytes
    near(output[0], 2, "replacement actually sampled after acknowledged turnover");
    engine.render(output.data(), 1);
    near(output[0], 3, "continued output after old PCM reclaimed");
    check(engine.completedStructuralSequence() == 3, "move-only blocks never inflate receipt");
}
void rolling_publication_reclaim_and_heap() {
    Engine engine(48000);
    const std::vector<float> peer(400000, 0.5F);
    auto peerAssign = command(Operation::Assign, 1, 0, 1);
    peerAssign.source = {peer.data(), peer.size() / 2, 1, 42};
    check(engine.submit(peerAssign), "rolling independent peer");
    check(engine.submit(command(Operation::Play, 2, 0, 1)), "rolling peer play");
    using Page = std::array<float, 130>;
    std::array<std::unique_ptr<Page>, 2> pool;
    pool[0] = std::make_unique<Page>(); pool[0]->fill(0.25F);
    constexpr uint64_t iterations = 500;
    check(engine.assignPaged(0, 3, 1, {iterations * 64 + 1000, 48000, 42}, window(pool[0]->data(), 0, 65)), "rolling initial page");
    check(engine.submit(command(Operation::Play, 4)), "rolling play");
    engine.render(nullptr, 66); // Establish positive starvation before concurrent replenishment.
    const auto before = heap_probe::operations.load();
    std::atomic<bool> done{false};
    std::atomic<unsigned> errors{0}, snapshots{0};
    std::thread observer([&] {
        while (!done.load(std::memory_order_acquire)) {
            Snapshot state;
            if (!engine.snapshot(state)) continue;
            snapshots.fetch_add(1, std::memory_order_relaxed);
            const auto& d = state.decks[0];
            if (d.generation != 1 || d.identity != 42 || d.residentPages > 1 ||
                d.eofCount != 0 || !std::isfinite(d.sourceFrame)) errors.fetch_add(1);
        }
    });
    std::thread callback([&] {
        std::array<float, 16> output{};
        while (!done.load(std::memory_order_acquire)) {
            heap_probe::callback = true;
            engine.render(output.data(), 8);
            heap_probe::callback = false;
            for (float sample : output)
                if (sample != 0.5F && sample != 0.75F) errors.fetch_add(1);
        }
    });
    uint64_t sequence = 4;
    for (uint64_t i = 1; i <= iterations; ++i) {
        const auto slot = static_cast<std::size_t>(i % 2);
        pool[slot] = std::make_unique<Page>(); pool[slot]->fill(0.25F);
        const auto replacing = ++sequence;
        while (!engine.publishWindow(0, replacing, 1, window(pool[slot]->data(), i * 64, 65)))
            std::this_thread::yield();
        while (engine.completedStructuralSequence() < replacing) std::this_thread::yield();
        // No pending/current descriptors refer to the omitted slot. Free and
        // reuse off callback only after the actual acquire release receipt.
        pool[1 - slot].reset();
        const auto seek = ++sequence;
        while (!engine.submit(command(Operation::Seek, seek, static_cast<double>(i * 64))))
            std::this_thread::yield();
        while (engine.completedStructuralSequence() < seek) std::this_thread::yield();
    }
    done.store(true, std::memory_order_release); callback.join(); observer.join();
    check(errors.load() == 0 && snapshots.load() > 0, "rolling snapshots and independent peer PCM coherent during reclamation");
    check(heap_probe::operations.load() == before, "rolling callback makes no C++ heap operations");
    const auto state = snapshot(engine).decks[0];
    check(state.missingPcmFrames > 0 && state.eofCount == 0 && state.playing && state.residentPages == 1,
          "repeated replacements remain logical source, not occurrence turnover");
}
}
int main(int argc, char** argv) {
    try {
        const bool fifoOnly = argc == 2 && std::string_view(argv[1]) == "conditional_window_fifo";
        const bool fadeOnly = argc == 2 && std::string_view(argv[1]) == "conditional_window_armed_crossfade";
        const bool pairOnly = argc == 2 && std::string_view(argv[1]) == "conditional_window_crossfade_fifo";
        const bool controlsOnly = argc == 2 && std::string_view(argv[1]) == "conditional_window_crossfade_controls";
        const bool eofOnly = argc == 2 && std::string_view(argv[1]) == "conditional_window_crossfade_eof_reverse";
        check(argc == 1 || fifoOnly || fadeOnly || pairOnly || controlsOnly || eofOnly, "unknown residency case");
        if (argc == 1 || fadeOnly) {
            conditional_window_armed_crossfade(true);
            conditional_window_armed_crossfade(false);
            std::puts("PASS conditional_window_armed_crossfade");
        }
        if (fadeOnly) return 0;
        if (argc == 1 || pairOnly) {
            conditional_window_crossfade_fifo(false);
            conditional_window_crossfade_fifo(true);
            std::puts("PASS conditional_window_crossfade_fifo");
        }
        if (pairOnly) return 0;
        if (argc == 1 || controlsOnly) {
            conditional_window_crossfade_controls();
            std::puts("PASS conditional_window_crossfade_controls");
        }
        if (controlsOnly) return 0;
        if (argc == 1 || eofOnly) {
            conditional_window_crossfade_eof_reverse();
            std::puts("PASS conditional_window_crossfade_eof_reverse");
        }
        if (eofOnly) return 0;
        conditional_window_fifo();
        std::puts("PASS conditional_window_fifo");
        if (fifoOnly) return 0;
        conditional_window_protects_fifo_predecessor();
        std::puts("PASS conditional_window_protects_fifo_predecessor");
        conditional_window_supersession();
        std::puts("PASS conditional_window_supersession");
        conditional_window_sparse_trajectory();
        std::puts("PASS conditional_window_sparse_trajectory");
        conditional_window_capacity_and_receipt();
        std::puts("PASS conditional_window_capacity_and_receipt");
        paged_seam_fractional_reverse();
        std::puts("PASS paged_seam_fractional_reverse");
        starvation_holds_only_missing_deck();
        std::puts("PASS starvation_holds_only_missing_deck");
        residency_updates_and_tombstones();
        std::puts("PASS residency_updates_and_tombstones");
        paged_validation_and_capacity();
        std::puts("PASS paged_validation_and_capacity");
        structural_receipt_cannot_be_overtaken();
        std::puts("PASS structural_receipt_cannot_be_overtaken");
        rolling_publication_reclaim_and_heap();
        std::puts("PASS rolling_publication_reclaim_and_heap");
        std::puts("15/15 residency families passed");
        return 0;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "FAIL: %s\n", error.what());
        return 1;
    }
}
