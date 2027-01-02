package com.soundq.android.product.discovery

import com.soundq.android.data.discovery.DiscoveryResultType
import org.junit.Assert.assertEquals
import org.junit.Test
import java.time.Instant

/** The accepted wording where a rule, not only a label, decides what shows. */
class DiscoverCopyTest {
    @Test fun wordsAreCutInsideTheQuotesAndSpokenWhole() {
        val long = "a name that is much longer than forty characters in all"
        assertEquals("Search uploads for “a name that is much longer than forty ch…”", DiscoverCopy.offer(" $long "))
        assertEquals("Search uploads for “$long”", DiscoverCopy.offerSpoken(long))
        assertEquals("Search podcasts for “love”", DiscoverCopy.offerPodcasts("love"))
        // Cutting counts characters, so an emoji is never split.
        assertEquals("Search uploads for “${"🎵".repeat(40)}…”", DiscoverCopy.offer("🎵".repeat(41)))
    }
    @Test fun datesShowOnlyWhatIsKnown() {
        assertEquals(listOf("10 Aug 2026", "Aug 2026", "2026", "", "2026-13-40"), listOf("2026-08-10", "2026-08", "2026", "", "2026-13-40").map(DiscoverCopy::date))
        val asOf = Instant.parse("2026-12-29T23:59:00Z")
        assertEquals("This list is from 29 Dec 2026", DiscoverCopy.listDate(asOf))
        assertEquals("Look for newer music. This list is from 29 December 2026", DiscoverCopy.newerSpoken(asOf))
        assertEquals("This list is from 3 Sep 2026", DiscoverCopy.listDate(Instant.parse("2026-09-03T00:00:00Z")))
    }
    @Test fun lengthsAreSpokenInWords() {
        assertEquals("2 minutes 21 seconds", DiscoverCopy.spokenLength(141_285))
        assertEquals("1 hour 1 second", DiscoverCopy.spokenLength(3_601_000))
        assertEquals("0:24 longer", DiscoverCopy.difference(24_000)); assertEquals("24 seconds shorter than the song", DiscoverCopy.differenceSpoken(-24_000))
    }
    @Test fun countsPlacesAndFormatsReadAsWords() {
        assertEquals("1 song · 3:00", DiscoverCopy.songCount(1, 180_000)); assertEquals("6 songs", DiscoverCopy.songCount(6, null))
        assertEquals("Play", DiscoverCopy.play(6, 6)); assertEquals("Play 1 song", DiscoverCopy.play(1, 6)); assertEquals("Play 2 songs from Hill", DiscoverCopy.playSpoken(2, 6, "Hill"))
        assertEquals("Digital + CD + Vinyl", DiscoverCopy.formats(listOf("Digital Media", "CD", "12\" Vinyl", "CD")))
        assertEquals(listOf("Worldwide", "Europe", "South Korea", ""), listOf("XW", "XE", "KR", "").map(DiscoverCopy::place))
        assertEquals("No albums found", DiscoverCopy.none(DiscoveryResultType.Album)); assertEquals("No matches", DiscoverCopy.none(DiscoveryResultType.All))
        assertEquals("1 more result", DiscoverCopy.arrived(1))
    }
}
