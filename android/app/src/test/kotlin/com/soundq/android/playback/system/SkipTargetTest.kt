package com.soundq.android.playback.system

import org.junit.Assert.assertEquals
import org.junit.Test

class SkipTargetTest {
    private var time=0L
    private val skips=SkipTarget {time}
    @Test fun aSecondTapCountsFromTheFirstUntilItLands() {
        assertEquals(40_000,skips.from("a",40_000,1))
        skips.sent("a",55_000,2)
        assertEquals(55_000,skips.from("a",40_010,2))
        skips.landed(40_000) // An older seek confirming late.
        assertEquals(55_000,skips.from("a",40_010,2))
        skips.landed(55_020)
        assertEquals(58_000,skips.from("a",58_000,2))
    }
    @Test fun anotherSongCommandOrALostSeekDropsTheTarget() {
        skips.sent("a",55_000,2)
        assertEquals(1_000,skips.from("b",1_000,2))
        assertEquals(41_000,skips.from("a",41_000,3))
        time=3_000
        assertEquals(43_000,skips.from("a",43_000,2))
    }
}
