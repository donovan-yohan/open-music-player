package com.soundq.designsystem

import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.exp
import kotlin.math.expm1
import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.log10
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.roundToLong

internal fun playbackScrubPlayheadX(widthPx: Int, thumbWidthPx: Int, fraction: Float, reversed: Boolean): Int {
    // Pinned Material Slider places the thumb center on its half-thumb endpoints.
    val span = (widthPx - thumbWidthPx).coerceAtLeast(0)
    val center = (span * fraction).roundToInt() + thumbWidthPx / 2
    return if (reversed) widthPx - center else center
}

internal data class PlaybackScrubZoom(val liftFraction: Float, val msPerDp: Double) {
    fun forEachTick(positionMs: Long, durationMs: Long, fromDp: Double, toDp: Double, tick: (Double, Boolean) -> Unit) {
        // Use clock-aligned 1/2/5 intervals with room between marks at this exact gain.
        val minimum = (msPerDp * 7.0).coerceAtLeast(1.0)
        val magnitude = 10.0.pow(floor(log10(minimum)))
        val step = (magnitude * when {
            minimum <= magnitude -> 1
            minimum <= 2 * magnitude -> 2
            minimum <= 5 * magnitude -> 5
            else -> 10
        }).toLong()
        val remainder = positionMs % step
        val base = positionMs / step
        val from = maxOf(fromDp * msPerDp, -positionMs.toDouble())
        val to = minOf(toDp * msPerDp, (durationMs - positionMs).toDouble())
        val first = ceil((from + remainder) / step).toLong()
        val last = floor((to + remainder) / step).toLong()
        for (index in first..last) {
            val offsetMs = index.toDouble() * step - remainder
            tick(offsetMs / msPerDp, (base % 5 + index) % 5 == 0L)
        }
    }
}

/** Horizontal geometry in dp, using the same half-thumb endpoints as Material's Slider. */
internal class PlaybackScrubRail(
    private val width: Double,
    private val thumbWidth: Double,
    private val reversed: Boolean,
    val durationMs: Long,
) {
    private val span = width - thumbWidth
    val coarseGain = durationMs / span

    fun positionAt(x: Double): Long =
        (((if (reversed) width - x else x) - thumbWidth / 2) / span)
            .coerceIn(0.0, 1.0).let { (it * durationMs).toLong() }

    fun xAt(positionMs: Long): Double {
        val x = thumbWidth / 2 + span * (positionMs.toDouble() / durationMs)
        return if (reversed) width - x else x
    }

    fun forward(delta: Double): Double = if (reversed) -delta else delta
}

internal fun playbackScrubLift(spaceAboveRail: Double): Double =
    (spaceAboveRail - 8.0).coerceIn(16.0, 132.0)

/** Continuous gain between the lift thresholds, constant on both sides. */
internal class PlaybackScrubGain(
    private val coarse: Double,
    private val slop: Double,
    private val lift: Double,
) {
    private val fine = minOf(1.0, coarse)
    private val logRatio = ln(fine / coarse)

    private fun progress(up: Double): Double = ((up - slop) / (lift - slop)).coerceIn(0.0, 1.0)

    fun digits(up: Double): Int = (progress(up) * 4).toInt().coerceAtMost(3)

    fun zoom(up: Double): PlaybackScrubZoom? {
        val liftFraction = progress(up)
        if (liftFraction == 0.0) return null
        return PlaybackScrubZoom(liftFraction.toFloat(), average(up, up))
    }

    fun average(fromUp: Double, toUp: Double): Double {
        if (logRatio == 0.0) return coarse
        val low = minOf(fromUp, toUp)
        val high = maxOf(fromUp, toUp)
        if (high <= slop) return coarse
        if (low >= lift) return fine
        if (high == low) return coarse * exp(logRatio * progress(low))

        // Split at vertical slop and max lift. For a straight segment each part occupies
        // the same fraction of horizontal travel as it does of vertical travel.
        val start = low.coerceAtLeast(slop)
        val end = high.coerceAtMost(lift)
        val startGain = coarse * exp(logRatio * progress(start))
        val exponent = logRatio * (end - start) / (lift - slop)
        val rampGain = if (exponent == 0.0) startGain else startGain * expm1(exponent) / exponent
        return (coarse * (slop - low).coerceAtLeast(0.0) + rampGain * (end - start) +
            fine * (high - lift).coerceAtLeast(0.0)) / (high - low)
    }
}

/** One contact. Lift can claim precision without moving the current target. */
internal class PlaybackScrubMotion(
    private val rail: PlaybackScrubRail,
    private val downX: Double,
    private val downY: Double,
    currentMs: Long,
    private val slop: Double,
    spaceAboveRail: Double,
) {
    private val nearThumb = abs(downX - rail.xAt(currentMs)) <= maxOf(slop, 12.0)
    private val anchorMs = if (nearThumb) currentMs else rail.positionAt(downX)
    private val gain = PlaybackScrubGain(rail.coarseGain, slop, maxOf(slop + 1, playbackScrubLift(spaceAboveRail)))
    private var x = downX
    private var y = downY
    private var deltaMs = 0.0
    private var acquired = false
    private var movedHorizontally = false
    private var tapCandidate = true

    val positionMs: Long
        get() = anchorMs + deltaMs.roundToLong().coerceIn(-anchorMs, rail.durationMs - anchorMs)
    val fractionalDigits: Int get() = gain.digits(downY - y)
    val zoom: PlaybackScrubZoom? get() = gain.zoom(downY - y)
    val showsPreview: Boolean get() = movedHorizontally || (nearThumb && acquired)
    val releasePositionMs: Long? get() = when {
        movedHorizontally -> positionMs
        tapCandidate -> rail.positionAt(downX)
        else -> null
    }

    fun moveTo(nextX: Double, nextY: Double) {
        if (abs(nextY - downY) > slop) tapCandidate = false
        if (!acquired) {
            val horizontal = if (abs(nextX - downX) > slop) {
                val boundary = downX + if (nextX > downX) slop else -slop
                (boundary - x) / (nextX - x)
            } else 1.0
            val upward = if (downY - nextY > slop) (downY - slop - y) / (nextY - y) else 1.0
            val crossing = minOf(horizontal, upward)
            if (crossing < 1.0) {
                acquired = true
                tapCandidate = false
                x += (nextX - x) * crossing
                y += (nextY - y) * crossing
            }
        }
        if (acquired && nextX != x) {
            movedHorizontally = true
            deltaMs = (deltaMs + rail.forward(nextX - x) * gain.average(downY - y, downY - nextY))
                .coerceIn(-anchorMs.toDouble(), (rail.durationMs - anchorMs).toDouble())
        }
        x = nextX
        y = nextY
    }
}

internal fun nativePlaybackScrubPosition(fraction: Float, durationMs: Long): Long =
    (fraction.coerceIn(0f, 1f).toDouble() * durationMs).toLong()

internal fun playbackScrubTooltip(positionMs: Long, durationMs: Long, fractionalDigits: Int): String {
    fun time(ms: Long, digits: Int): String {
        val base = formatSongTime(ms)
        if (digits == 0) return base
        val milliseconds = (ms.coerceAtLeast(0) % 1000).toString().padStart(3, '0')
        return "$base.${milliseconds.take(digits)}"
    }
    val totalDigits = if (durationMs % 1000 == 0L) 0 else fractionalDigits
    return "${time(positionMs, fractionalDigits)} / ${time(durationMs, totalDigits)}"
}
