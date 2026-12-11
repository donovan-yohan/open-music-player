package com.soundq.designsystem

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackScrubMathTest {
    @Test fun aTapUsesHalfThumbEndpointsAndMirrorsInRtl() {
        val ltr = PlaybackScrubRail(304.0, 4.0, false, 9_000)
        val rtl = PlaybackScrubRail(304.0, 4.0, true, 9_000)
        assertEquals(0L, ltr.positionAt(2.0))
        assertEquals(9_000L, ltr.positionAt(302.0))
        assertEquals(9_000L, rtl.positionAt(2.0))
        assertEquals(0L, rtl.positionAt(302.0))
        val tap = PlaybackScrubMotion(ltr, 32.0, 0.0, 4_537, 8.0, 160.0)
        tap.moveTo(35.0, -3.0)
        assertEquals(900L, tap.releasePositionMs)
        assertFalse(tap.ownsDrag)
    }

    @Test fun nearThumbDragAnchorsAtTheExactCurrentMillisecond() {
        val rail = PlaybackScrubRail(304.0, 4.0, false, 7_200_000)
        val motion = PlaybackScrubMotion(rail, 149.0, 0.0, 3_600_123, 8.0, 160.0)
        motion.moveTo(149.0, -150.0)
        assertTrue(motion.ownsDrag)
        assertEquals(3, motion.fractionalDigits)
        assertEquals(3_600_123L, motion.positionMs)
        assertNull(motion.releasePositionMs)
        motion.moveTo(149.2, -150.0)
        assertEquals(3_600_123L, motion.positionMs)
        motion.moveTo(150.0, -150.0)
        assertEquals(3_600_124L, motion.positionMs)
        motion.moveTo(166.0, -150.0)
        assertEquals(3_600_140L, motion.releasePositionMs)
        motion.moveTo(166.0, 0.0)
        assertEquals(3_600_140L, motion.positionMs)
    }

    @Test fun offThumbVerticalAndOnThumbDownwardWinsPermanentlyHandOff() {
        val rail = PlaybackScrubRail(304.0, 4.0, false, 9_000)
        val offThumb = PlaybackScrubMotion(rail, 32.0, 0.0, 6_000, 8.0, 160.0)
        val thumbX = rail.xAt(6_000)
        val onThumb = PlaybackScrubMotion(rail, thumbX, 0.0, 6_000, 8.0, 160.0)
        offThumb.moveTo(32.0, -72.0)
        onThumb.moveTo(thumbX + 12.0, 20.0)
        for ((motion, x) in listOf(offThumb to 32.0, onThumb to thumbX)) {
            assertFalse(motion.ownsDrag)
            assertNull(motion.releasePositionMs)
            motion.moveTo(x, 0.0)
            motion.moveTo(x + 36.0, -72.0)
            assertFalse(motion.ownsDrag)
            assertNull(motion.releasePositionMs)
        }
    }

    @Test fun horizontalWinnerUsesOnlyTravelBeyondSlopAndKeepsTheContact() {
        val rail = PlaybackScrubRail(304.0, 4.0, false, 9_000)
        val motion = PlaybackScrubMotion(rail, 32.0, 0.0, 6_000, 8.0, 160.0)
        motion.moveTo(40.0, 4.0)
        assertFalse(motion.ownsDrag)
        assertEquals(900L, motion.releasePositionMs)
        motion.moveTo(52.0, 12.0)
        assertTrue(motion.ownsDrag)
        assertEquals(1_260L, motion.releasePositionMs)
        motion.moveTo(52.0, 72.0)
        motion.moveTo(51.0, 72.0)
        assertTrue(motion.ownsDrag)
        assertEquals(1_230L, motion.releasePositionMs)
    }

    @Test fun gainAdaptsToDurationWidthAndAvailableLiftWithoutMakingShortTracksFaster() {
        val short = PlaybackScrubRail(304.0, 4.0, false, 150)
        val long = PlaybackScrubRail(304.0, 4.0, false, 7_200_000)
        val wide = PlaybackScrubRail(604.0, 4.0, false, 7_200_000)
        assertEquals(0.5, short.coarseGain, 0.0)
        assertEquals(24_000.0, long.coarseGain, 0.0)
        assertEquals(12_000.0, wide.coarseGain, 0.0)
        assertEquals(0.5, PlaybackScrubGain(short.coarseGain, 8.0, 132.0).average(132.0, 132.0), 0.0)
        val lift = playbackScrubLift(76.0)
        assertEquals(68.0, lift, 0.0)
        assertEquals(132.0, playbackScrubLift(700.0), 0.0)
        val gain = PlaybackScrubGain(long.coarseGain, 8.0, lift)
        assertEquals(long.coarseGain, gain.average(-10.0, 8.0), 0.0)
        assertEquals(1.0, gain.average(lift, 300.0), 0.0)
        assertTrue(gain.average(30.0, 31.0) in 1.0..long.coarseGain)
    }

    @Test fun liftProjectsTheSameGainAsHorizontalMotionAndRetiresWhenLowered() {
        val total = 7_200_000L
        val position = 3_600_123L
        val rail = PlaybackScrubRail(304.0, 4.0, false, total)
        val motion = PlaybackScrubMotion(rail, rail.xAt(position), 0.0, position, 8.0, 160.0)
        val x = rail.xAt(position)
        motion.moveTo(x, -70.0)
        val partial = requireNotNull(motion.zoom)
        assertEquals(0.5f, partial.liftFraction, 0f)
        assertEquals(kotlin.math.sqrt(24_000.0), partial.msPerDp, 1e-9)
        motion.moveTo(x, -132.0)
        assertEquals(PlaybackScrubZoom(1f, 1.0), motion.zoom)
        motion.moveTo(x + 10.0, -132.0)
        assertEquals(position + 10L, motion.releasePositionMs)
        motion.moveTo(x + 10.0, -70.0)
        assertEquals(partial, motion.zoom)
        motion.moveTo(x + 10.0, -8.0)
        assertNull(motion.zoom)
    }

    @Test fun rulerTicksShowActualTimeOffsetsAndLeaveBeyondSourceBlank() {
        fun ticks(gain: Double, position: Long, duration: Long): List<Pair<Double, Boolean>> = buildList {
            PlaybackScrubZoom(1f, gain).forEachTick(position, duration, -32.0, 32.0) { dp, major ->
                add(dp to major)
            }
        }
        assertEquals(listOf(-23.0 to true, -13.0 to false, -3.0 to false, 7.0 to false, 17.0 to false),
            ticks(1.0, 23, 45))
        assertEquals(listOf(0.0 to true, 10.0 to false, 20.0 to false, 30.0 to false), ticks(1.0, 0, 45))
        assertEquals(listOf(-25.0 to false, -12.5 to false, 0.0 to true, 12.5 to false, 25.0 to false),
            ticks(4.0, 250, 500))
    }

    @Test fun endpointsReverseImmediatelyAndCoarseMotionMirrorsInRtl() {
        val ltr = PlaybackScrubRail(304.0, 4.0, false, 1_000)
        val rtl = PlaybackScrubRail(304.0, 4.0, true, 1_000)
        val left = PlaybackScrubMotion(ltr, 2.0, 0.0, 0, 8.0, 160.0)
        left.moveTo(2.0, -150.0)
        left.moveTo(-500.0, -150.0)
        assertEquals(0L, left.positionMs)
        left.moveTo(-499.0, -150.0)
        assertEquals(1L, left.positionMs)
        val right = PlaybackScrubMotion(ltr, 302.0, 0.0, 1_000, 8.0, 160.0)
        right.moveTo(302.0, -150.0)
        right.moveTo(500.0, -150.0)
        assertEquals(1_000L, right.positionMs)
        right.moveTo(499.0, -150.0)
        assertEquals(999L, right.positionMs)
        val ltrDrag = PlaybackScrubMotion(ltr, 152.0, 0.0, 500, 8.0, 160.0)
        val rtlDrag = PlaybackScrubMotion(rtl, 152.0, 0.0, 500, 8.0, 160.0)
        ltrDrag.moveTo(190.0, 0.0)
        rtlDrag.moveTo(114.0, 0.0)
        assertEquals(600L, ltrDrag.releasePositionMs)
        assertEquals(ltrDrag.releasePositionMs, rtlDrag.releasePositionMs)
    }

    @Test fun straightDiagonalMatchesSubdivisionAcrossHorizontalSlopVerticalSlopAndMaxLift() {
        val rail = PlaybackScrubRail(304.0, 4.0, false, 960_000)
        fun trace(steps: Int): Long {
            val motion = PlaybackScrubMotion(rail, 152.0, 30.0, 480_001, 8.0, 160.0)
            for (i in 1..steps) {
                val t = i.toDouble() / steps
                motion.moveTo(152.0 + 140.0 * t, 30.0 - 184.0 * t)
            }
            for (i in 1..steps) {
                val t = i.toDouble() / steps
                motion.moveTo(292.0 - 76.0 * t, -154.0 + 145.0 * t)
            }
            return motion.positionMs
        }
        val whole = trace(1)
        assertTrue(whole in 480_002L..959_999L)
        assertEquals(whole, trace(7))
        assertEquals(whole, trace(113))
        val gain = PlaybackScrubGain(3_200.0, 8.0, 132.0)
        val mean = gain.average(-5.0, 150.0)
        val weighted = (15 * gain.average(-5.0, 10.0) + 140 * gain.average(10.0, 150.0)) / 155
        assertEquals(mean, weighted, 1e-9)
        assertEquals(mean, gain.average(150.0, -5.0), 1e-9)
    }

    @Test fun nativeSliderPreservesFractionalFlooringAndTooltipShowsRealUnroundedTime() {
        assertEquals(12_345L, nativePlaybackScrubPosition(0.125f, 98_767))
        assertEquals(0L, nativePlaybackScrubPosition(0f, 98_767))
        assertEquals(98_767L, nativePlaybackScrubPosition(1f, 98_767))
        assertEquals("0:00 / 01:00:00", playbackScrubTooltip(45, 3_600_005, 0))
        assertEquals("0:00.0 / 01:00:00.0", playbackScrubTooltip(45, 3_600_005, 1))
        assertEquals("0:00.04 / 01:00:00.00", playbackScrubTooltip(45, 3_600_005, 2))
        assertEquals("0:00.045 / 01:00:00.005", playbackScrubTooltip(45, 3_600_005, 3))
        assertEquals("59:59.999 / 01:00:00", playbackScrubTooltip(3_599_999, 3_600_000, 3))
        assertEquals("01:00:00.140 / 02:00:00", playbackScrubTooltip(3_600_140, 7_200_000, 3))
    }
}
