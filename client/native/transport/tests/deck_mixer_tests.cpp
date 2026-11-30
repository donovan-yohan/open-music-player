#include "soundq_deck_mixer.hpp"

#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <type_traits>

namespace {
using namespace soundq::transport::mixer;
constexpr double tau = 6.28318530717958647692;

void require(bool condition, const char* message) {
    if (!condition) {
        std::fprintf(stderr, "FAIL: %s\n", message);
        std::exit(1);
    }
}

void filterSeparatesStereoBands() {
    for (const uint32_t rate : {8000u, 44100u, 48000u, 192000u}) {
        const auto controls = ControlRate::fromHz(rate);
        require(controls.has_value(), "signed host output rate accepted");
        DeckMixer low, high;
        low.applyFilter(*controls->filter(-1));
        high.applyFilter(*controls->filter(1));
        // A different pair of frequencies per channel and independent phases;
        // measuring signed correlations also catches mono or crosswired paths.
        const double bassL = 32, bassR = 46, trebleL = rate / 4., trebleR = rate / 5.;
        struct Energy {
            double sin = 0, cos = 0;
            void add(double sample, double phase) {
                sin += sample * std::sin(phase);
                cos += sample * std::cos(phase);
            }
            double amplitude(uint32_t count) const { return 2 * std::hypot(sin, cos) / count; }
        } lpBassL, lpBassR, lpTrebleL, lpTrebleR, hpBassL, hpBassR, hpTrebleL, hpTrebleR, lpWrong, hpWrong;
        for (uint32_t frame = 0; frame < rate * 3 / 2; ++frame) {
            const double t = tau * frame / rate;
            const double left = .4 * std::sin(bassL * t) + .3 * std::sin(trebleL * t);
            const double right = -.5 * std::cos(bassR * t) + .2 * std::cos(trebleR * t);
            low.advance(); high.advance();
            const auto l = low.process(left, right).main();
            const auto h = high.process(left, right).main();
            if (frame < rate / 2) continue;
            lpBassL.add(l.left, bassL * t); lpBassR.add(l.right, bassR * t);
            lpTrebleL.add(l.left, trebleL * t); lpTrebleR.add(l.right, trebleR * t);
            hpBassL.add(h.left, bassL * t); hpBassR.add(h.right, bassR * t);
            hpTrebleL.add(h.left, trebleL * t); hpTrebleR.add(h.right, trebleR * t);
            lpWrong.add(l.right, bassL * t); hpWrong.add(h.left, trebleR * t);
        }
        require(lpBassL.amplitude(rate) > .30 && lpBassR.amplitude(rate) > .32,
                "left knob passes stereo bass");
        require(lpTrebleL.amplitude(rate) < .01 && lpTrebleR.amplitude(rate) < .01,
                "left knob rejects stereo treble");
        require(hpTrebleL.amplitude(rate) > .14 && hpTrebleR.amplitude(rate) > .08,
                "right knob passes stereo treble");
        require(hpBassL.amplitude(rate) < .003 && hpBassR.amplitude(rate) < .003,
                "right knob rejects stereo bass");
        require(lpWrong.amplitude(rate) < .001 && hpWrong.amplitude(rate) < .001,
                "filter history does not cross the stereo channels");
        std::printf("%u Hz LP L/R bass %.3f/%.3f treble %.5f/%.5f; HP L/R bass %.5f/%.5f treble %.3f/%.3f\n",
                    rate, lpBassL.amplitude(rate), lpBassR.amplitude(rate),
                    lpTrebleL.amplitude(rate), lpTrebleR.amplitude(rate),
                    hpBassL.amplitude(rate), hpBassR.amplitude(rate),
                    hpTrebleL.amplitude(rate), hpTrebleR.amplitude(rate));
    }
}
bool sameBits(double actual, double expected) {
    return std::memcmp(&actual, &expected, sizeof(actual)) == 0;
}

bool sameBits(Stereo actual, Stereo expected) {
    return sameBits(actual.left, expected.left) && sameBits(actual.right, expected.right);
}

void expectStereo(Stereo actual, Stereo expected, double eps, const char* message) {
    require(std::abs(actual.left - expected.left) <= eps &&
            std::abs(actual.right - expected.right) <= eps, message);
}

Stereo add(Stereo a, Stereo b) { return {a.left + b.left, a.right + b.right}; }
Stereo scale(Stereo in, double level) { return {level * in.left, level * in.right}; }

void neutralPreservesRenderBits() {
    const auto controls = *ControlRate::fromHz(48000);
    DeckMixer a, b;
    a.applyFilter(*controls.filter(-0.));
    b.applyFilter(*controls.filter(0));
    const auto subnormal = std::numeric_limits<double>::denorm_min();
    for (const Stereo sample : {Stereo{-.125, .75}, Stereo{-0., +0.}, Stereo{-subnormal, subnormal}}) {
        for (const double level : {1., .875, 0., 8.}) {
            a.advance(); b.advance();
            const auto taps = a.process(sample.left, sample.right, level);
            require(sameBits(taps.neutral, sample), "neutral preserves the PCM bits");
            require(sameBits(taps.prefader, sample), "settled center preserves the PCM bits");
            require(sameBits(taps.main(), scale(sample, level)), "default main preserves old level product bits");
            double left = 0, right = 0, actualLeft = 0, actualRight = 0;
            const auto other = b.process(.375, -.5, .625);
            left += level * sample.left; right += level * sample.right;
            left += .625 * .375; right += .625 * -.5;
            taps.accumulate(actualLeft, actualRight);
            other.accumulate(actualLeft, actualRight);
            require(sameBits({actualLeft, actualRight}, {left, right}), "default sum preserves two-source PCM bits");
        }
    }
}

void bypassSlewsAndSettlesExactly() {
    constexpr std::uint32_t rate = 48000, frames = rate / 100;
    const auto controls = *ControlRate::fromHz(rate);
    DeckMixer mixer;
    const Stereo sample{.75, -.25};
    auto tick = [&] {
        mixer.advance();
        return mixer.process(sample.left, sample.right).prefader;
    };
    auto transition = [&](double knob, double from, double to) {
        mixer.applyFilter(*controls.filter(knob));
        for (unsigned i = 1; i <= frames; ++i) {
            const auto actual = tick();
            expectStereo(actual, scale(sample, from + (to - from) * i / frames), 1e-14,
                         "center/HP DC bypass crossfade slews without a one-frame jump");
        }
    };
    transition(1, 1, 0);
    transition(-1, 0, 1);
    transition(1, 1, 0);
    transition(0, 0, 1);
    require(sameBits(tick(), sample), "returning to center ends in exact dry bypass");
}

void cutoffSlewsWhileFullyWet() {
    constexpr std::uint32_t rate = 48000, frames = rate / 100;
    const auto controls = *ControlRate::fromHz(rate);
    DeckMixer moving, held;
    moving.applyFilter(*controls.filter(.25));
    held.applyFilter(*controls.filter(.25));
    double peak = 0;
    for (unsigned i = 0; i < 12 * frames; ++i) {
        if (i == 8 * frames) moving.applyFilter(*controls.filter(1)); // Both positions are fully wet.
        const double phase = i * tau * 523 / rate;
        moving.advance(); held.advance();
        const double actual = moving.process(std::sin(phase), 0).prefader.left;
        const double ref = held.process(std::sin(phase), 0).prefader.left;
        if (i == 8 * frames) require(std::abs(actual - ref) < .005, "fully wet cutoff change does not jump");
        if (i >= 9 * frames) peak = std::max(peak, std::abs(actual - ref));
    }
    require(peak > .5, "fully wet cutoff slew reaches a distinguishable response");
}

void sweptHistoryIsBoundedAndDeckLocal() {
    for (const std::uint32_t rate : {8000u, 48000u, 192000u}) {
        const auto controls = *ControlRate::fromHz(rate);
        DeckMixer sweeping, peer, peerReference;
        peer.applyFilter(*controls.filter(-.56));
        peerReference.applyFilter(*controls.filter(-.56));
        double peak = 0;
        for (unsigned i = 0; i < rate * 2; ++i) {
            if (i % 17 == 0) {
                const auto pick = (i * 193u) % 401u;
                sweeping.applyFilter(*controls.filter((static_cast<int>(pick) - 200) / 200.));
            }
            sweeping.advance(); peer.advance(); peerReference.advance();
            const auto reference = peerReference.process(0, (i & 32u) ? .8 : -.4).main();
            if (i % 313 == 0) {
                // A PCM discontinuity only clears this strip's history. No
                // synthetic input or recursive tail is mixed during missing PCM.
                sweeping.clearHistory();
            } else {
                const double t = i * tau / rate;
                const auto taps = sweeping.process(.65 * std::sin(57 * t) + .35 * std::sin(.22 * rate * t),
                                                    (i & 16u) ? .74 : -.93);
                const auto actual = taps.main();
                require(std::isfinite(actual.left) && std::isfinite(actual.right), "rapid sweeps remain finite");
                peak = std::max({peak, std::abs(actual.left), std::abs(actual.right)});
            }
            require(sameBits(peer.process(0, (i & 32u) ? .8 : -.4).main(), reference),
                    "wildly swept deck never perturbs peer filter state");
            require(reference.left == 0, "active peer never leaks right to left");
        }
        require(peak > .6 && peak < 1.6, "rapid sweeps render audible test energy without runaway");
        const std::uint32_t frames = (rate + 99) / 100;
        sweeping.applyFilter(*controls.filter(0));
        sweeping.applyFader(*controls.fader(0));
        for (std::uint32_t i = 0; i < frames; ++i) { sweeping.advance(); sweeping.clearHistory(); }
        const auto resumed = sweeping.process(.875, -.375);
        require(sameBits(resumed.prefader, resumed.neutral), "bypass ramp settles while deck PCM is absent");
        expectStereo(resumed.main(), {}, 0, "fader reaches exact mute while deck PCM is absent");
        std::printf("%u Hz rapid sweep peak %.3f\n", rate, peak);
    }
}

void faderAndCrossfaderMix() {
    constexpr std::uint32_t rate = 48000, frames = rate / 100;
    const auto controls = *ControlRate::fromHz(rate);
    DeckMixer a, b;
    const Stereo leftDeck{.5, -.25}, rightDeck{-.125, .75};
    const double transportA = .5, transportB = .75;
    auto frame = [&] {
        a.advance(); b.advance();
        return std::array<DeckTaps, 2>{a.process(leftDeck.left, leftDeck.right, transportA),
                                       b.process(rightDeck.left, rightDeck.right, transportB)};
    };
    a.applyFader(*controls.fader(.25));
    for (unsigned i = 1; i <= frames; ++i) {
        if (i == 30) a.applyFader(*controls.fader(.25)); // repeated input must not extend the ramp
        const auto pair = frame();
        expectStereo(pair[0].main(), scale(leftDeck, transportA * (1 - .75 * i / frames)),
                     1e-14, "channel fader slews to its own target");
        require(sameBits(pair[1].main(), scale(rightDeck, transportB)), "left fader leaves peer bit-identical");
        require(sameBits(pair[0].prefader, leftDeck), "channel fader leaves deck cue tap unattenuated");
    }
    b.applyFader(*controls.fader(.5));
    for (unsigned i = 0; i < frames; ++i) {
        require(sameBits(frame()[0].main(), scale(leftDeck, .125)), "right fader leaves the left channel setting intact");
    }
    for (const double pos : {0., .25, .5, .75, 1.}) {
        const auto cross = *controls.crossfader(pos);
        a.applyCrossfader(cross, CrossfaderSide::left);
        b.applyCrossfader(cross, CrossfaderSide::right);
        for (unsigned i = 1; i < frames; ++i) frame();
        const auto pair = frame();
        // Independent equal-power oracle (square root of half-angle identities).
        const double c = std::cos(tau * .5 * pos);
        const double ga = std::sqrt((1 + c) / 2), gb = std::sqrt((1 - c) / 2);
        if (pos == 0) {
            require(sameBits(pair[0].main(), scale(leftDeck, .125)), "left endpoint preserves the left deck");
            expectStereo(pair[1].main(), {}, 0, "left endpoint exactly mutes the right deck");
        } else if (pos == 1) {
            expectStereo(pair[0].main(), {}, 0, "right endpoint exactly mutes the left deck");
            require(sameBits(pair[1].main(), scale(rightDeck, .375)), "right endpoint preserves the right deck");
        }
        expectStereo(pair[0].main(), scale(leftDeck, .125 * ga), 1e-14, "left uses its equal-power gain and channel fader");
        expectStereo(pair[1].main(), scale(rightDeck, .375 * gb), 1e-14, "right uses its equal-power gain and channel fader");
        Stereo mix;
        pair[0].accumulate(mix.left, mix.right);
        pair[1].accumulate(mix.left, mix.right);
        expectStereo(mix, add(scale(leftDeck, .125 * ga), scale(rightDeck, .375 * gb)),
                     1e-14, "two-deck stereo mix equals independently known contributions");
        const double actualA = pair[0].main().left / (.125 * leftDeck.left);
        const double actualB = pair[1].main().right / (.375 * rightDeck.right);
        require(std::abs(actualA * actualA + actualB * actualB - 1) <= 1e-14, "settled crossfader preserves total power");
        require(sameBits(pair[0].prefader, leftDeck) && sameBits(pair[1].prefader, rightDeck), "crossfader cannot attenuate either cue tap");
    }
    const auto bypass = controls.crossfaderBypass();
    a.applyCrossfader(bypass, CrossfaderSide::left);
    b.applyCrossfader(bypass, CrossfaderSide::right);
    const auto first = frame();
    expectStereo(first[0].main(), scale(leftDeck, .125 / frames), 1e-14, "crossfader does not jump on release");
    for (unsigned i = 2; i < frames; ++i) frame();
    const auto restored = frame();
    require(sameBits(restored[0].main(), scale(leftDeck, .125)) &&
            sameBits(restored[1].main(), scale(rightDeck, .375)), "crossfader bypass restores exact independent levels");
}

void invalidControlsAreNotPrepared() {
    for (const auto rate : {0u, 7999u, 192001u, std::numeric_limits<uint32_t>::max()})
        require(!ControlRate::fromHz(rate), "invalid sample rate rejected on producer");
    const auto controls = *ControlRate::fromHz(48000);
    for (const auto value : {std::numeric_limits<double>::quiet_NaN(), std::numeric_limits<double>::infinity(),
                             -std::numeric_limits<double>::infinity(), -1.01, 1.01}) {
        require(!controls.filter(value), "invalid filter position rejected on producer");
        require(!controls.fader(value), "invalid fader gain rejected on producer");
        require(!controls.crossfader(value), "invalid crossfader position rejected on producer");
    }
    require(!controls.fader(-.001) && !controls.crossfader(-.001), "fader/crossfader are unipolar");
    static_assert(std::is_trivially_copyable_v<FilterTarget> && std::is_trivially_copyable_v<FaderTarget> &&
                  std::is_trivially_copyable_v<CrossfaderTarget>, "targets travel by value in the command FIFO");
}
} // namespace

int main() {
    filterSeparatesStereoBands();
    std::puts("PASS filter separates stereo bands");
    neutralPreservesRenderBits();
    std::puts("PASS neutral preserves render bits");
    bypassSlewsAndSettlesExactly();
    std::puts("PASS wet/bypass transitions slew and settle exactly");
    cutoffSlewsWhileFullyWet();
    std::puts("PASS cutoff slews while fully wet");
    sweptHistoryIsBoundedAndDeckLocal();
    std::puts("PASS rapid sweeps remain bounded and deck-local");
    faderAndCrossfaderMix();
    std::puts("PASS exact two-deck mix and independent faders");
    invalidControlsAreNotPrepared();
    std::puts("PASS invalid controls refused before render");
}
