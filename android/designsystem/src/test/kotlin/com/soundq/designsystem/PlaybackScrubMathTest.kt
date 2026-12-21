package com.soundq.designsystem

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackScrubMathTest {
    @Test fun queueTapsPickTheExactOccurrenceNearEachDividerButNotFartherIntoASong() {
        // The same song can occur twice. Each start is a distinct queue time.
        val starts = listOf(0L, 100_123L, 200_246L)
        for (rtl in listOf(false, true)) {
            val rail = PlaybackScrubRail(304.0, 4.0, rtl, 300_000)
            fun tap(x: Double): Long? {
                val down = if (rtl) 304.0 - x else x
                val motion = PlaybackScrubMotion(rail, down, 0.0, 12_000, 8.0, 160.0, songStartsMs = starts)
                motion.moveTo(down + 5.0, -2.0)
                assertFalse(motion.ownsDrag)
                return motion.releasePositionMs
            }
            assertEquals(0L, tap(3.0))
            assertEquals(100_123L, tap(101.0))
            assertEquals(200_246L, tap(203.5))
            assertEquals(104_000L, tap(106.0))
            assertEquals(300_000L, tap(302.0))
        }
    }

    @Test fun tapDistanceUsesTheActualDividerRatherThanAMillisecondFloor() {
        val rail = PlaybackScrubRail(304.0, 4.0, false, 90)
        fun tap(x: Double) = PlaybackScrubMotion(
            rail, x, 0.0, 40, 8.0, 160.0, listOf(0L, 5L, 6L),
        ).releasePositionMs
        assertEquals(5L, tap(rail.xAt(5)))
        assertEquals(6L, tap(rail.xAt(6) - 0.25))
        assertEquals(5L, tap(rail.xAt(6) - 1.5))
    }

    @Test fun coarseDragHoldsThroughJitterThenPassesThroughToTheNextOccurrenceInEitherDirection() {
        val starts = listOf(100_123L, 200_246L)
        for (rtl in listOf(false, true)) {
            val rail = PlaybackScrubRail(304.0, 4.0, rtl, 300_000)
            fun x(ltr: Double) = if (rtl) 304.0 - ltr else ltr
            val queue = PlaybackScrubMotion(rail, x(2.0), 0.0, 0, 8.0, 160.0, starts)
            val song = PlaybackScrubMotion(rail, x(2.0), 0.0, 0, 8.0, 160.0)
            fun drag(to: Double, raw: Long, snapped: Long?) {
                queue.moveTo(x(to), 0.0)
                // Song mode has no dividers and still integrates only beyond touch slop.
                song.moveTo(x(to + 8.0), 0.0)
                assertEquals(raw, song.positionMs)
                assertNull(song.snappedStartMs)
                assertEquals(snapped, queue.snappedStartMs)
                assertEquals(snapped ?: raw, queue.positionMs)
                assertEquals(queue.positionMs, queue.releasePositionMs)
            }
            drag(98.0, 96_000, null)
            drag(100.0, 98_000, 100_123)
            drag(98.0, 96_000, 100_123)
            drag(106.0, 104_000, 100_123)
            drag(108.0, 106_000, null)
            drag(203.0, 201_000, 200_246)
            drag(172.0, 170_000, null)
            drag(103.0, 101_000, 100_123)
        }
    }

    @Test fun evenOneDpSongsHaveSelectableInteriorsBetweenStickyStarts() {
        val rail = PlaybackScrubRail(304.0, 4.0, false, 300_000)
        val starts = List(300) { it * 1_000L }
        val motion = PlaybackScrubMotion(rail, 2.0, 0.0, 0, 8.0, 160.0, starts)
        motion.moveTo(102.05, 0.0)
        assertEquals(100_000L, motion.snappedStartMs)
        motion.moveTo(102.5, 0.0)
        assertNull(motion.snappedStartMs)
        assertEquals(100_500L, motion.releasePositionMs)
        motion.moveTo(102.95, 0.0)
        assertEquals(101_000L, motion.snappedStartMs)
        motion.moveTo(301.7, 0.0)
        assertNull(motion.snappedStartMs)
        assertEquals(299_700L, motion.releasePositionMs)
    }

    @Test fun liftDropsTheSnapAtVerticalSlopAndFineTravelStartsAtTheExactHeldMillisecond() {
        for (rtl in listOf(false, true)) {
            val rail = PlaybackScrubRail(304.0, 4.0, rtl, 300_000)
            fun x(ltr: Double) = if (rtl) 304.0 - ltr else ltr
            val motion = PlaybackScrubMotion(rail, x(2.0), 20.0, 0, 8.0, 160.0, listOf(100_123L))
            fun hold(to: Double, y: Double, expected: Long, snapped: Long? = null) {
                motion.moveTo(x(to), y)
                assertEquals(snapped, motion.snappedStartMs)
                assertEquals(expected, motion.positionMs)
                assertEquals(expected, motion.releasePositionMs)
            }
            hold(101.0, 20.0, 100_123, 100_123)
            hold(106.0, 12.0, 100_123, 100_123)
            hold(106.0, 11.9, 100_123)
            assertEquals(0, motion.fractionalDigits)
            hold(106.0, -112.0, 100_123)
            hold(106.25, -112.0, 100_123)
            hold(107.0, -112.0, 100_124)
            hold(107.0, 12.0, 100_124)
            hold(107.0, 20.0, 100_124)
            hold(107.5, 20.0, 100_624)
            hold(115.0, 20.0, 108_124)
            hold(107.0, 20.0, 100_123, 100_123)
        }
    }

    @Test fun diagonalLiftLeavesTheHeldBoundaryAtTheSameSlopCrossingRegardlessOfEventRate() {
        val rail = PlaybackScrubRail(304.0, 4.0, false, 300_000)
        fun lift(steps: Int): Long {
            val motion = PlaybackScrubMotion(rail, 2.0, 0.0, 0, 8.0, 160.0, listOf(100_123L))
            motion.moveTo(101.0, 0.0)
            assertEquals(100_123L, motion.snappedStartMs)
            for (step in 1..steps) {
                val t = step.toDouble() / steps
                motion.moveTo(101.0 + t, -132.0 * t)
            }
            assertNull(motion.snappedStartMs)
            return requireNotNull(motion.releasePositionMs)
        }
        // The first 8/132 dp of horizontal travel is still held inside slop.
        assertEquals(100_259L, lift(132))
        assertEquals(100_259L, lift(1))
        assertEquals(100_259L, lift(7))
    }

    @Test fun diagonalLiftCanCatchADividerBeforePrecisionEvenWithoutAnIntermediateMove() {
        for (rtl in listOf(false, true)) {
            val rail = PlaybackScrubRail(304.0, 4.0, rtl, 300_000)
            fun x(ltr: Double) = if (rtl) 304.0 - ltr else ltr
            fun lift(start: Double, end: Double, split: Boolean): Long? {
                val motion = PlaybackScrubMotion(rail, x(2.0), 0.0, 0, 8.0, 160.0, listOf(0L, 100_123L, 200_246L))
                if (start != 2.0) motion.moveTo(x(start), 0.0)
                assertNull(motion.snappedStartMs)
                if (split) {
                    motion.moveTo(x(104.2), -8.0)
                    assertEquals(100_123L, motion.snappedStartMs)
                }
                motion.moveTo(x(end), -10.0)
                assertNull(motion.snappedStartMs)
                assertEquals(motion.positionMs, motion.releasePositionMs)
                return motion.releasePositionMs
            }
            // Both diagonals cross the lift threshold at x=104.2, one on the first move.
            for (split in listOf(true, false)) {
                assertEquals(101_826L, lift(97.0, 106.0, split))
                assertEquals(124_301L, lift(2.0, 129.75, split))
            }
        }
    }

    @Test fun queueContactDrivesPaintedStartsWithoutAnInvisibleOffsetOnEitherSide() {
        for (rtl in listOf(true, false)) {
            val rail = PlaybackScrubRail(396.0, 4.0, rtl, 240_000)
            val starts = listOf(0L, 60_000L, 120_000L, 180_000L)
            for (sign in listOf(-1, 1)) {
                val start = 120_000L - sign * 30_000L
                val down = rail.xAt(start) + sign * 6.0
                val motion = PlaybackScrubMotion(rail, down, 20.0, start, 8.0, 160.0, starts)
                motion.moveTo(rail.xAt(120_000L) + sign * 2.0, 20.0)
                assertEquals(120_000L, motion.snappedStartMs)
                motion.moveTo(rail.xAt(120_000L) + sign * 4.0, 20.0)
                assertEquals(120_000L, motion.releasePositionMs)
                motion.moveTo(rail.xAt(120_000L) + sign * 8.0, 20.0)
                assertNull(motion.snappedStartMs)
            }
        }
    }

    @Test fun proximityToADividerCannotTurnVerticalMotionIntoASeek() {
        val rail = PlaybackScrubRail(304.0, 4.0, false, 300_000)
        val starts = listOf(100_123L)
        val thumb = PlaybackScrubMotion(rail, 102.0, 0.0, 100_389, 8.0, 160.0, starts)
        thumb.moveTo(102.0, -132.0)
        assertTrue(thumb.ownsDrag)
        assertNull(thumb.snappedStartMs)
        assertEquals(100_389L, thumb.positionMs)
        assertNull(thumb.releasePositionMs)
        thumb.moveTo(101.0, -132.0)
        assertEquals(100_388L, thumb.releasePositionMs)
        val offThumb = PlaybackScrubMotion(rail, 102.0, 0.0, 10_000, 8.0, 160.0, starts)
        offThumb.moveTo(102.0, -32.0)
        offThumb.moveTo(180.0, 0.0)
        assertFalse(offThumb.ownsDrag)
        assertNull(offThumb.snappedStartMs)
        assertNull(offThumb.releasePositionMs)
    }

    @Test fun overshootingEitherQueueEndpointDoesNotConsumeReverseTravel() {
        val rail = PlaybackScrubRail(304.0, 4.0, false, 300_000)
        val motion = PlaybackScrubMotion(rail, 152.0, 0.0, 150_000, 8.0, 160.0, listOf(0L, 100_123L))
        motion.moveTo(-500.0, 0.0)
        assertEquals(0L, motion.positionMs)
        motion.moveTo(-499.0, 0.0)
        assertEquals(1_000L, motion.releasePositionMs)
        motion.moveTo(500.0, 0.0)
        assertEquals(300_000L, motion.positionMs)
        assertNull(motion.snappedStartMs)
        motion.moveTo(499.0, 0.0)
        assertEquals(299_000L, motion.releasePositionMs)
        motion.moveTo(rail.xAt(100_123L), 0.0)
        assertEquals(100_123L, motion.snappedStartMs)
        motion.moveTo(-50.0, 0.0)
        motion.moveTo(rail.xAt(100_123L), 0.0)
        assertEquals(100_123L, motion.releasePositionMs)
    }

    @Test fun reversingIntoTheQueueFromTheEndKeepsMovingBackward() =
        checkQueueReentry(252.0, 332.0, 302 downTo 103, 270_000L)

    @Test fun reversingIntoTheQueueFromTheStartKeepsMovingForward() =
        checkQueueReentry(52.0, -28.0, 2..101, 30_000L)

    @Test fun reentryCanStillSnapWhenTheNextDividerIsCloserThanTheOvershoot() {
        checkQueueReentry(252.0, 427.0, 302 downTo 103, 175_000L)
        checkQueueReentry(52.0, -73.0, 2..101, 75_000L)
    }

    private fun checkQueueReentry(inside: Double, outside: Double, reentry: IntProgression, atEdge: Long) {
        for (rtl in listOf(false, true)) {
            val rail = PlaybackScrubRail(304.0, 4.0, rtl, 300_000)
            val motion = PlaybackScrubMotion(rail, 152.0, 0.0, 150_000, 8.0, 160.0, listOf(0L, 100_123L))
            fun drag(x: Double, y: Double = 0.0): Long {
                motion.moveTo(if (rtl) 304.0 - x else x, y)
                assertEquals(motion.positionMs, motion.releasePositionMs)
                return motion.positionMs
            }
            drag(inside)
            assertEquals(if (outside < 0) 0L else 300_000L, drag(outside))
            assertEquals(atEdge - reentry.step * 1_000L, drag((reentry.first - reentry.step).toDouble()))
            for (x in reentry) {
                val previous = motion.positionMs
                val next = drag(x.toDouble())
                if (x == reentry.first) assertEquals(atEdge, next)
                val travel = (next - previous) * reentry.step
                val continuous = if (motion.snappedStartMs == null) travel in 1L..1_000L else travel >= 0
                assertTrue("x=$x: $previous -> $next", continuous)
            }
            assertEquals(100_123L, motion.snappedStartMs)
            assertEquals(100_123L, drag(reentry.last.toDouble(), -132.0))
            assertNull(motion.snappedStartMs)
            assertEquals(100_124L, drag(reentry.last + 1.0, -132.0))
        }
    }

    @Test fun firstCoarseQueueMoveJustPastEitherEdgeReachesTheEndpoint() {
        for (rtl in listOf(false, true)) {
            val rail = PlaybackScrubRail(304.0, 4.0, rtl, 300_000)
            for (end in listOf(0L, 300_000L)) {
                val motion = PlaybackScrubMotion(rail, 152.0, 0.0, 150_000, 8.0, 160.0, listOf(0L, 100_123L))
                val edge = rail.xAt(end)
                motion.moveTo(if (edge < 152.0) 1.0 else 303.0, 0.0)
                assertEquals(end, motion.releasePositionMs)
            }
        }
    }

    @Test fun coarseMovesDoNotScanTheQueue() {
        val starts = object : AbstractList<Long>(), RandomAccess {
            override val size = 30_000
            var reads = 0
            override fun get(index: Int): Long {
                reads++
                return index * 1_000L
            }
        }
        val rail = PlaybackScrubRail(304.0, 4.0, false, 30_000_000)
        val motion = PlaybackScrubMotion(rail, 2.0, 0.0, 0, 8.0, 160.0, starts)
        for (i in 1..20) {
            val before = starts.reads
            motion.moveTo(2.001 + 10 * i, 0.0)
            assertEquals(i * 1_000_000L, motion.releasePositionMs)
            assertTrue(starts.reads - before < 64)
        }
    }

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
