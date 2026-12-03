#ifndef SOUNDQ_DECK_MIXER_HPP
#define SOUNDQ_DECK_MIXER_HPP

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <optional>

namespace soundq::transport::mixer {

struct Stereo { double left = 0, right = 0; };

struct DeckTaps {
    Stereo neutral;  // Resident deck PCM after interpolation and source effects.
    Stereo prefader; // Post-EQ/filter, before DJ faders and transport attenuation.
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

enum class EqBand : std::uint32_t { Low, Mid, High };

class EqTarget {
    friend class ControlRate;
    friend class DeckMixer;
    EqTarget() noexcept = default;
    EqBand band_ = EqBand::Low;
    double a1_ = 0, a2_ = 0, a3_ = 0, delta_ = 0, invFrames_ = 0;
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

    // Broad DJ tone controls: ±6 dB, 180 Hz low shelf, 1 kHz bell
    // (Q ≈ 0.71) and 2.5 kHz high shelf (lower at very low output rates).
    // Prepare fixed TPT poles off the callback; only the band mix is slewed.
    std::optional<EqTarget> eq(EqBand band, double db) const noexcept {
        if (band > EqBand::High || !std::isfinite(db) || db < -6 || db > 6) return std::nullopt;
        EqTarget out;
        out.band_ = band;
        out.frames_ = frames_;
        out.invFrames_ = invFrames_;
        out.delta_ = db == 0 ? 0 : std::pow(10., db / 20) - 1;
        const double hz = band == EqBand::Low ? 180. : band == EqBand::Mid ? 1000. : std::min(2500., .22 * hz_);
        const double g = std::tan(3.14159265358979323846 * hz / hz_);
        if (band == EqBand::Mid) {
            out.a1_ = 1 / (1 + g * (g + 1.414213562373095));
            out.a2_ = g * out.a1_;
            out.a3_ = g * out.a2_;
        } else out.a1_ = g / (1 + g);
        return out;
    }

    std::optional<FaderTarget> fader(double gain) const noexcept {
        if (!unipolar(gain)) return std::nullopt;
        return FaderTarget(gain == 0 ? 0 : gain, frames_, invFrames_);
    }

    std::optional<CrossfaderTarget> crossfader(double position) const noexcept {
        if (!unipolar(position)) return std::nullopt;
        // Each deck stays at unity on its own half. Only its opposite
        // half changes gain, with exact unity at the shared center.
        return CrossfaderTarget(std::min(1., 2 * (1 - position)),
                                std::min(1., 2 * position), frames_, invFrames_);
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

    void applyEq(EqTarget target) noexcept {
        const auto i = static_cast<std::uint32_t>(target.band_);
        auto& eq = eq_[i];
        eq.a1 = target.a1_; eq.a2 = target.a2_; eq.a3 = target.a3_;
        if (eq.mix.target != target.delta_) eq.mix.set(target.delta_, target.frames_, target.invFrames_);
        if (eq.mix.value != 0 || eq.mix.remaining) eqMask_ |= 1U << i;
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
        if (eqMask_) for (std::uint32_t i = 0; i < eq_.size(); ++i) if (eqMask_ & (1U << i)) {
            auto& eq = eq_[i];
            eq.mix.advance();
            if (eq.mix.value == 0 && !eq.mix.remaining) {
                eq.primed = false;
                eqMask_ &= ~(1U << i);
            }
        }
    }

    // For a true PCM discontinuity or skipped deck frame. Does not reset the
    // controls, their ramps, or any peer's history; no filter tail on starvation.
    void clearHistory() noexcept {
        low_.primed = high_.primed = false;
        if (eqMask_) for (auto& eq : eq_) eq.primed = false;
    }

    bool eqActive() const noexcept { return eqMask_ != 0; }

    // Distance from the current rendered frame to an already-targeted mute.
    std::uint32_t framesUntilMute() const noexcept {
        if (fader_.target != 0) return crossfader_.target == 0 ? crossfader_.remaining : 0;
        if (crossfader_.target != 0) return fader_.remaining;
        return std::min(fader_.remaining, crossfader_.remaining);
    }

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
        return {neutral, filtered(eqMask_ ? equalized(neutral) : neutral),
                djGain == 1 ? transportLevel : transportLevel * djGain};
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

    struct EqSection {
        Ramp mix;
        double a1 = 0, a2 = 0, a3 = 0;
        bool primed = false;
        struct Channel {
            Section shelf, mid;
            double tick(double sample, const EqSection& eq, EqBand band) noexcept {
                if (!eq.primed) { shelf.state = sample; mid.state = 0; }
                if (band != EqBand::Mid) return shelf.tick(sample, eq.a1, band == EqBand::Low);
                // State-variable band-pass, unity at the center after Q normalization.
                const double v3 = sample - shelf.state;
                const double v1 = eq.a1 * mid.state + eq.a2 * v3;
                const double v2 = shelf.state + eq.a2 * mid.state + eq.a3 * v3;
                const double s1 = 2 * v1 - mid.state, s2 = 2 * v2 - shelf.state;
                mid.state = std::abs(s1) < 1e-30 ? 0 : s1;
                shelf.state = std::abs(s2) < 1e-30 ? 0 : s2;
                return 1.414213562373095 * v1;
            }
        } left, right;
    };
    Stereo equalized(Stereo sample) noexcept {
        // Cascaded independent bands; no arithmetic at settled neutral. When a
        // ramp reverses through zero its live history must not be discarded.
        for (std::uint32_t i = 0; i < eq_.size(); ++i) if (eqMask_ & (1U << i)) {
            auto& eq = eq_[i];
            const auto band = static_cast<EqBand>(i);
            const auto l = eq.left.tick(sample.left, eq, band);
            const auto r = eq.right.tick(sample.right, eq, band);
            eq.primed = true;
            if (eq.mix.value != 0) {
                sample.left += eq.mix.value * l;
                sample.right += eq.mix.value * r;
            }
        }
        return sample;
    }

    std::array<EqSection, 3> eq_{};
    std::uint32_t eqMask_ = 0;
    Ramp lowWet_, highWet_;
    Ramp fader_{1, 1}, crossfader_{1, 1};
    Branch<true> low_;
    Branch<false> high_;
};

} // namespace soundq::transport::mixer
#endif
