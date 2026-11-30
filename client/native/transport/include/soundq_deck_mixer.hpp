#ifndef SOUNDQ_DECK_MIXER_HPP
#define SOUNDQ_DECK_MIXER_HPP

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <optional>

namespace soundq::transport::mixer {

struct Stereo { double left = 0, right = 0; };

struct DeckTaps {
    Stereo neutral;  // Resident deck PCM after interpolation and source effects.
    Stereo prefader; // Post-filter, before DJ faders and transport attenuation.
    double mainLevel;

    Stereo main() const noexcept { return {mainLevel * prefader.left, mainLevel * prefader.right}; }
    void accumulate(double& left, double& right) const noexcept {
        // Keep the signed renderer's existing multiply/add form and summing order.
        left += mainLevel * prefader.left;
        right += mainLevel * prefader.right;
    }
};

class FilterTarget {
    friend class ControlRate;
    friend class DeckMixer;
    FilterTarget() noexcept = default;
    double coefficient_ = 0, lowWet_ = 0, highWet_ = 0, invFrames_ = 0;
    std::uint32_t frames_ = 0;
};

class FaderTarget {
    friend class ControlRate;
    friend class DeckMixer;
    FaderTarget(double gain, std::uint32_t frames, double inverse) noexcept
        : gain_(gain), invFrames_(inverse), frames_(frames) {}
    double gain_, invFrames_;
    std::uint32_t frames_;
};

enum class CrossfaderSide { left, right }; // Deck assignment, not PCM speaker channel.

class CrossfaderTarget {
    friend class ControlRate;
    friend class DeckMixer;
    CrossfaderTarget(double left, double right, std::uint32_t frames, double inverse) noexcept
        : left_(left), right_(right), invFrames_(inverse), frames_(frames) {}
    double left_, right_, invFrames_;
    std::uint32_t frames_;
};

// Control producer only. Construct for this output stream's sample rate (not
// the deck source rate), then enqueue the prepared values through Engine's FIFO.
class ControlRate {
public:
    static std::optional<ControlRate> fromHz(std::uint32_t hz) noexcept {
        if (hz < 8000 || hz > 192000) return std::nullopt; // signed device bounds
        return ControlRate(hz);
    }

    std::optional<FilterTarget> filter(double position) const noexcept {
        if (!std::isfinite(position) || position < -1 || position > 1) return std::nullopt;
        FilterTarget out;
        out.frames_ = frames_;
        out.invFrames_ = invFrames_;
        if (position == 0) return out;
        const double amount = std::abs(position);
        const double edge = std::min(amount * 8, 1.0);
        const double wet = edge * edge * (3 - 2 * edge);
        const bool low = position < 0;
        const double ceiling = .22 * hz_;
        const double near = low ? std::min(16000., ceiling) : 35.;
        const double far = low ? 70. : std::min(8000., ceiling);
        const double cutoff = near * std::pow(far / near, amount);
        const double g = std::tan(3.14159265358979323846 * cutoff / hz_);
        out.coefficient_ = g / (1 + g);
        out.lowWet_ = low ? wet : 0;
        out.highWet_ = low ? 0 : wet;
        return out;
    }

    std::optional<FaderTarget> fader(double gain) const noexcept {
        if (!unipolar(gain)) return std::nullopt;
        return FaderTarget(gain == 0 ? 0 : gain, frames_, invFrames_);
    }

    std::optional<CrossfaderTarget> crossfader(double position) const noexcept {
        if (!unipolar(position)) return std::nullopt;
        if (position == 0) return CrossfaderTarget(1, 0, frames_, invFrames_);
        if (position == 1) return CrossfaderTarget(0, 1, frames_, invFrames_);
        // Match the gain_envelope.dart law. Each deck linearly slews to the
        // prepared gain; equal-power applies at settled positions, not to every
        // intermediate sample of that short dezipper ramp.
        const double angle = position * 1.57079632679489661923;
        return CrossfaderTarget(std::cos(angle), std::sin(angle), frames_, invFrames_);
    }

    CrossfaderTarget crossfaderBypass() const noexcept {
        return CrossfaderTarget(1, 1, frames_, invFrames_);
    }

private:
    static bool unipolar(double value) noexcept { return value >= 0 && value <= 1; }
    explicit ControlRate(std::uint32_t hz) noexcept
        : hz_(hz), frames_((hz + 99) / 100), invFrames_(1.0 / frames_) {} // ~10 ms
    std::uint32_t hz_, frames_;
    double invFrames_;
};

// One render-owned strip per deck. No synchronization or source coordinates.
// Apply only prepared targets at the existing command boundary; advance once for
// every output frame, including when that deck has no admitted PCM. Call process
// at most once for a resident frame, and never mix a synthetic frame on a miss.
class DeckMixer {
public:
    void applyFilter(FilterTarget target) noexcept {
        if (target.lowWet_ != lowWet_.target || target.highWet_ != highWet_.target) {
            // Both weights use the same interval; even mid-ramp retargets are
            // a convex blend of dry/LP/HP. The old mode fades when crossing zero.
            lowWet_.set(target.lowWet_, target.frames_, target.invFrames_);
            highWet_.set(target.highWet_, target.frames_, target.invFrames_);
        }
        if (target.lowWet_ > 0) low_.tune(target);
        if (target.highWet_ > 0) high_.tune(target);
    }

    void applyFader(FaderTarget target) noexcept {
        if (fader_.target != target.gain_) fader_.set(target.gain_, target.frames_, target.invFrames_);
    }

    void applyCrossfader(CrossfaderTarget target, CrossfaderSide side) noexcept {
        const double gain = side == CrossfaderSide::left ? target.left_ : target.right_;
        if (crossfader_.target != gain) crossfader_.set(gain, target.frames_, target.invFrames_);
    }

    void advance() noexcept {
        lowWet_.advance(); highWet_.advance();
        low_.coefficient.advance(); high_.coefficient.advance();
        fader_.advance(); crossfader_.advance();
        // Once dry, do not carry a prior effect's history into a fresh attack.
        if (lowWet_.value == 0) low_.primed = false;
        if (highWet_.value == 0) high_.primed = false;
    }

    // For a true PCM discontinuity or skipped deck frame. Does not reset the
    // controls, their ramps, or any peer's history; no filter tail on starvation.
    void clearHistory() noexcept { low_.primed = high_.primed = false; }

    // A settled hard zero masks a moving channel fader. The strip can attest
    // to routing, not waveform amplitude or the availability of source PCM.
    std::optional<double> settledMasterGain() const noexcept {
        if (crossfader_.remaining) return std::nullopt;
        if (crossfader_.value == 0) return 0;
        if (fader_.remaining) return std::nullopt;
        return fader_.value * crossfader_.value;
    }

    // Stereo input and transportLevel are already validated/admitted upstream.
    // Deck fader and crossfader both default to unity, independent of SetGain.
    DeckTaps process(double left, double right, double transportLevel = 1) noexcept {
        const Stereo neutral{left, right};
        const double djGain = fader_.value * crossfader_.value;
        return {neutral, filtered(neutral), djGain == 1 ? transportLevel : transportLevel * djGain};
    }

private:
    struct Ramp {
        double value = 0, target = 0, step = 0;
        std::uint32_t remaining = 0;
        void set(double next, std::uint32_t frames, double inverse) noexcept {
            target = next;
            remaining = value == next ? 0 : frames;
            step = (next - value) * inverse;
        }
        void jump(double next) noexcept { value = target = next; remaining = 0; }
        void advance() noexcept {
            if (remaining != 0) value = (--remaining == 0) ? target : value + step;
        }
    };

    // Two cascaded TPT one-pole sections (12 dB/octave). At the cutoff ceiling
    // the coefficient is < 1/2, so each state update is a convex combination
    // even during cutoff slews. Stereo histories never share a recursive state.
    struct Section {
        double state = 0;
        double tick(double sample, double coefficient, bool low) noexcept {
            const double v = coefficient * (sample - state);
            const double lp = state + v;
            const double next = lp + v;
            state = (next > -1e-30 && next < 1e-30) ? 0 : next;
            return low ? lp : sample - lp;
        }
    };
    template<bool Low> struct Branch {
        Ramp coefficient;
        Section l1, l2, r1, r2;
        bool primed = false;
        void tune(FilterTarget target) noexcept {
            if (!primed) coefficient.jump(target.coefficient_);
            else if (coefficient.target != target.coefficient_)
                coefficient.set(target.coefficient_, target.frames_, target.invFrames_);
        }
        Stereo tick(Stereo sample) noexcept {
            if (!primed) {
                l1.state = sample.left; r1.state = sample.right;
                l2.state = Low ? sample.left : 0; r2.state = Low ? sample.right : 0;
                primed = true;
            }
            const double g = coefficient.value;
            return {l2.tick(l1.tick(sample.left, g, Low), g, Low),
                    r2.tick(r1.tick(sample.right, g, Low), g, Low)};
        }
    };
    Stereo filtered(Stereo dry) noexcept {
        const double l = lowWet_.value, h = highWet_.value;
        if (l == 0 && h == 0) return dry; // settled center: bit-transparent, no DSP
        if (l == 1 && h == 0) return low_.tick(dry);
        if (h == 1 && l == 0) return high_.tick(dry);
        const auto lp = l > 0 ? low_.tick(dry) : dry;
        const auto hp = h > 0 ? high_.tick(dry) : dry;
        return {dry.left + l * (lp.left - dry.left) + h * (hp.left - dry.left),
                dry.right + l * (lp.right - dry.right) + h * (hp.right - dry.right)};
    }

    Ramp lowWet_, highWet_;
    Ramp fader_{1, 1}, crossfader_{1, 1};
    Branch<true> low_;
    Branch<false> high_;
};

} // namespace soundq::transport::mixer
#endif
