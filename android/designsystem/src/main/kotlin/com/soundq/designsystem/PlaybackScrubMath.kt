package com.soundq.designsystem

import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.exp
import kotlin.math.expm1
import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.log10
import kotlin.math.pow
import kotlin.math.roundToLong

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

    fun contains(x: Double): Boolean = x in thumbWidth / 2..width - thumbWidth / 2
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
    songStartsMs: List<Long> = emptyList(),
) {
    private enum class Claim { Pending, Scrubbing, HandedOff }

    // The queue provides strictly ascending starts, never the end of the rail.
    private val starts = if (songStartsMs is RandomAccess) songStartsMs else songStartsMs.toList()
    private val nearThumb = abs(downX - rail.xAt(currentMs)) <= maxOf(slop, 12.0)
    private val gain = PlaybackScrubGain(rail.coarseGain, slop, maxOf(slop + 1, playbackScrubLift(spaceAboveRail)))
    private var anchorMs = if (nearThumb) currentMs else rail.positionAt(downX)
    private var x = downX
    private var y = downY
    private var deltaMs = 0.0
    private var claim = Claim.Pending
    private var movedHorizontally = false
    private var snappedIndex = -1
    private var followDividers = false

    private fun positionForDelta(delta: Double): Long =
        anchorMs + delta.roundToLong().coerceIn(-anchorMs, rail.durationMs - anchorMs)
    private val rawPositionMs: Long get() = positionForDelta(deltaMs)
    val snappedStartMs: Long? get() = starts.getOrNull(snappedIndex)
    val positionMs: Long get() = snappedStartMs ?: rawPositionMs
    val fractionalDigits: Int get() = gain.digits(downY - y)
    val zoom: PlaybackScrubZoom? get() = gain.zoom(downY - y)
    val ownsDrag: Boolean get() = claim == Claim.Scrubbing
    val releasePositionMs: Long? get() = when {
        movedHorizontally -> positionMs
        claim == Claim.Pending -> rail.positionAt(downX).let { starts.getOrNull(snapIndex(it)) ?: it }
        else -> null
    }

    private fun snapIndex(targetMs: Long, fromMs: Long? = null): Int {
        if (starts.isEmpty()) return -1
        val tap = fromMs == null
        val match = starts.binarySearch(targetMs)
        if (match >= 0 && !tap) return match
        // A tap's floored millisecond locates the interval, not its distance to either edge.
        val next = if (match >= 0) match + 1 else -match - 1
        val left = starts.getOrNull(next - 1) ?: 0L
        val right = starts.getOrNull(next) ?: rail.durationMs
        fun distanceMs(edge: Long) = if (tap) {
            abs(downX - rail.xAt(edge)) * rail.coarseGain
        } else {
            abs(targetMs - edge).toDouble()
        }
        val toLeft = distanceMs(left)
        val toRight = distanceMs(right)
        val index = if (toLeft < toRight) next - 1 else next
        val start = starts.getOrNull(index) ?: return -1
        val distance = minOf(toLeft, toRight)
        val held = index == snappedIndex && fromMs != 0L
        // Don't pull a departing thumb back after fine positioning or an endpoint clamp.
        if (!held && fromMs != null && distance >= abs(fromMs - start)) return -1
        // Hold slightly wider than capture, but leave the middle of even a short song free.
        val radiusDp = when {
            tap -> 2.0
            held -> 5.0
            else -> 3.0
        }
        val gapLimit = (right - left) * if (held) 0.35 else 0.2
        val radiusMs = minOf(rail.coarseGain * radiusDp, gapLimit)
        return if (distance <= radiusMs) index else -1
    }

    fun moveTo(nextX: Double, nextY: Double) {
        if (claim == Claim.HandedOff) return
        if (claim == Claim.Pending) {
            val horizontal = slopCrossing(downX, x, nextX)
            val vertical = slopCrossing(downY, y, nextY)
            if (vertical < horizontal && (!nearThumb || nextY > downY)) {
                claim = Claim.HandedOff
                return
            }
            val crossing = minOf(horizontal, vertical)
            if (crossing < 1.0) {
                claim = Claim.Scrubbing
                x += (nextX - x) * crossing
                y += (nextY - y) * crossing
                // Coarse queue travel follows the physical dividers. Slop decides ownership,
                // but must not leave every target a thumb-width behind the finger.
                followDividers = starts.isNotEmpty() && horizontal < vertical
            }
        }
        if (ownsDrag) {
            val fromUp = downY - y
            val toUp = downY - nextY
            if (starts.isNotEmpty() && fromUp <= slop && toUp > slop) {
                // A single move can both catch a divider and lift away from it.
                val crossingX = x + (nextX - x) * ((slop - fromUp) / (toUp - fromUp))
                if (fromUp < slop) advance(horizontalTravel(crossingX), fromUp, slop)
                followDividers = false
                snappedStartMs?.let { held ->
                    // Fine travel starts at the preview, not the finger's unsnapped position.
                    anchorMs = held
                    deltaMs = 0.0
                    snappedIndex = -1
                }
                advance(rail.forward(nextX - crossingX), slop, toUp)
            } else {
                advance(horizontalTravel(nextX), fromUp, toUp)
            }
        }
        x = nextX
        y = nextY
    }

    private fun horizontalTravel(nextX: Double): Double {
        if (!followDividers) return rail.forward(nextX - x)
        val aligned = rail.forward(nextX - rail.xAt(anchorMs)) - deltaMs / rail.coarseGain
        if (!movedHorizontally) return aligned
        val travel = rail.forward(nextX - x)
        if (!rail.contains(nextX)) return travel

        // Keep the full reverse travel up to the edge. Inside, spend half each step
        // closing the offset left by clamping, never jumping back to the finger.
        val offset = aligned - travel
        val fromX = if (rail.contains(x)) x else rail.xAt(if (travel > 0) 0L else rail.durationMs)
        val inside = abs(nextX - fromX)
        if (abs(offset) <= inside / 2) return aligned
        if (offset * travel >= 0) return travel + offset.coerceIn(-inside / 2, inside / 2)

        // If that would pass the next song start too early, meet it at its painted x.
        val fromMs = positionForDelta(deltaMs + rail.forward(fromX - x) * rail.coarseGain)
        val match = starts.binarySearch(fromMs)
        val index = when {
            match >= 0 -> match
            travel > 0 -> -match - 1
            else -> -match - 2
        }
        val target = starts.getOrNull(index) ?: if (travel > 0) rail.durationMs else 0L
        val distance = abs(rail.xAt(target) - fromX).coerceIn(abs(offset), 2 * abs(offset))
        return travel + offset * minOf(1.0, inside / distance)
    }

    private fun advance(dx: Double, fromUp: Double, toUp: Double) {
        if (dx == 0.0) return
        movedHorizontally = true
        val fromMs = if (starts.isNotEmpty() && fromUp <= slop && toUp <= slop) rawPositionMs else null
        deltaMs = (deltaMs + dx * gain.average(fromUp, toUp))
            .coerceIn(-anchorMs.toDouble(), (rail.durationMs - anchorMs).toDouble())
        if (fromMs != null) snappedIndex = snapIndex(rawPositionMs, fromMs)
    }

    private fun slopCrossing(down: Double, previous: Double, next: Double): Double {
        if (abs(next - down) <= slop) return 1.0
        val boundary = down + if (next > down) slop else -slop
        return (boundary - previous) / (next - previous)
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
