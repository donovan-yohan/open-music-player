package com.soundq.android.playback

import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class RadioTailDriverTest {
    @Test fun heardRequiresMovementInTheSameOccurrenceAndSeedsAreBoundedNewestFirst() {
        val policy = RadioTailPolicy()
        for (track in 1L..22) {
            assertFalse(policy.hear("$track", track, 0, 90_000))
            assertFalse(policy.hear("$track", track, 200, 90_000))
        }
        assertFalse(policy.hear("unheard", 29, 80_000, 90_000))
        policy.rebase() // A seek into the trigger window is not render evidence.
        assertFalse(policy.hear("tail", 42, 80_000, 90_000))
        assertTrue(policy.hear("tail", 42, 80_200, 90_000))
        val request = policy.request(42, (100L..300L).toSet())
        assertEquals(listOf(42L, 22L, 21L, 20L, 19L, 18L, 17L, 16L), request.seedTrackIds)
        assertEquals(128, request.excludeTrackIds.size)
        assertFalse(29L in request.excludeTrackIds)
        assertFalse(3L in request.excludeTrackIds)
        assertTrue(4L in request.excludeTrackIds)
        policy.replaceQueue()
        assertEquals(listOf(42L), policy.request(42, emptySet()).seedTrackIds)
    }

    @Test fun rejectsRankedQueueIdsBeyondTheWireCapAndNeverRetriesTheSameAttempt() = runBlocking {
        val scope = Any()
        val reads = AtomicInteger()
        val staged = mutableListOf<Long>()
        var stageCurrent: (() -> Boolean)? = null
        var releases = 0
        val jobs = CoroutineScope(SupervisorJob() + coroutineContext.minusKey(Job))
        val driver = RadioTailDriver(
            jobs, { 1L }, { 1L }, { s: Any -> s === scope }, { 42 }, { (1L..211L).toSet() },
            { _, request, _ ->
                reads.incrementAndGet()
                check(request.excludeTrackIds.size == 128 && 211L !in request.excludeTrackIds)
                listOf(211L, 0L, 300L, 301L)
            }, { it }, { _, _, row, current ->
                staged += row
                stageCurrent = current
                RadioStandby("private", { false }) { releases++ }
            },
        )
        try {
            driver.observe(scope, "tail", 1, 10_000, 90_000)
            driver.observe(scope, "tail", 1, 20_000, 90_000)
            assertEquals(0, reads.get())
            driver.observe(scope, "tail", 1, 70_000, 90_000)
            jobs.coroutineContext[Job]!!.children.toList().joinAll()
            assertEquals(listOf(300L), staged)
            assertEquals("private", driver.privateGrantUri)
            assertTrue(stageCurrent!!())
            driver.retire()
            assertFalse(stageCurrent!!())
            assertNull(driver.privateGrantUri)
            assertEquals(1, releases)
            driver.observe(scope, "tail", 1, 70_200, 90_000)
            driver.observe(scope, "tail", 1, 70_400, 90_000)
            jobs.coroutineContext[Job]!!.children.toList().joinAll()
            assertEquals(1, reads.get())
        } finally { jobs.coroutineContext[Job]!!.cancelAndJoin() }
    }

    @Test fun noRoomDoesNotSpendAttemptAndEmptyRankDoesNotRetryAfterSameAccountRefresh() = runBlocking {
        data class Scope(val epoch: Long)
        val reads = AtomicInteger()
        var room = false
        val jobs = CoroutineScope(SupervisorJob() + coroutineContext.minusKey(Job))
        val driver = RadioTailDriver(
            jobs, { 1L }, { 1L }, { s: Scope -> s.epoch == 1L }, { 1 }, { if (room) setOf(1L) else null },
            { _, _, _ -> reads.incrementAndGet(); emptyList<Long>() }, { it },
            { _, _, _, _ -> error("Empty result reached prepare") }, sameAccount = { a, b -> a.epoch == b.epoch },
        )
        try {
            val scope = Scope(1)
            driver.observe(scope, "tail", 1, 70_000, 90_000)
            driver.observe(scope, "tail", 1, 70_200, 90_000)
            jobs.coroutineContext[Job]!!.children.toList().joinAll()
            assertEquals(0, reads.get())
            room = true
            driver.observe(scope, "tail", 1, 70_400, 90_000)
            jobs.coroutineContext[Job]!!.children.toList().joinAll()
            assertEquals(1, reads.get())
            driver.observe(Scope(1), "tail", 1, 70_600, 90_000)
            driver.observe(Scope(1), "tail", 1, 70_800, 90_000)
            jobs.coroutineContext[Job]!!.children.toList().joinAll()
            assertEquals(1, reads.get())
            assertNull(driver.privateGrantUri)
        } finally { jobs.coroutineContext[Job]!!.cancelAndJoin() }
    }

    @Test fun eachPublishedSongCanSeedAnotherButSwitchingOffWithdrawsTheUnplayedSong() = runBlocking {
        val account = Any()
        val jobs = CoroutineScope(SupervisorJob() + coroutineContext.minusKey(Job))
        var mode: Long? = 1L
        val queue = linkedSetOf(1L)
        val requests = java.util.concurrent.CopyOnWriteArrayList<RadioRequest>()
        val released = mutableListOf<Long>()
        val driver = RadioTailDriver(
            jobs, { mode }, { 1L }, { it: Any -> it === account }, { queue.last() }, { queue },
            { _, request, _ -> requests += request; listOf(request.seedTrackIds.first() + 1) }, { it },
            { _, _, id, _ -> RadioStandby("private/$id", { id in queue }) { released += id } },
        )
        suspend fun advance(track: Long) {
            driver.observe(account, "song-$track", track, 70_000, 90_000)
            driver.observe(account, "song-$track", track, 70_200, 90_000)
            jobs.coroutineContext[Job]!!.children.toList().joinAll()
        }
        try {
            for (track in 1L..3L) {
                advance(track)
                assertEquals("private/${track + 1}", driver.privateGrantUri)
                if (track < 3L) {
                    queue.add(track + 1)
                    driver.topologyChanged(true)
                }
            }
            assertTrue(released.isEmpty())
            driver.retire()
            mode = null
            advance(3L)
            assertNull(driver.privateGrantUri)
            assertEquals(listOf(4L), released)
            assertEquals(listOf(listOf(1L), listOf(2L, 1L), listOf(3L, 2L, 1L)), requests.map { it.seedTrackIds })
        } finally { jobs.coroutineContext[Job]!!.cancelAndJoin() }
    }

    @Test fun withdrawnStandbyIsNotOfferedAgainAfterPlayNextButFreshQueueCanUseIt() = runBlocking {
        val scope = Any()
        val requests = java.util.concurrent.CopyOnWriteArrayList<RadioRequest>()
        val staged = mutableListOf<Long>()
        var releases = 0
        var rows = (100L..310L).toSet() + 2L
        val jobs = CoroutineScope(SupervisorJob() + coroutineContext.minusKey(Job))
        val driver = RadioTailDriver(
            jobs, { 1L }, { 1L }, { s: Any -> s === scope }, { 1 }, { rows },
            { _, request, _ -> requests += request; listOf(3L, 5L) }, { it },
            { _, _, id, _ -> staged += id; RadioStandby("private/$id", { false }) { releases++ } },
        )
        suspend fun advance(occurrence: String, track: Long) {
            driver.observe(scope, occurrence, track, 70_000, 90_000)
            driver.observe(scope, occurrence, track, 70_200, 90_000)
            jobs.coroutineContext[Job]!!.children.toList().joinAll()
        }
        try {
            advance("B", 2L)
            assertEquals(listOf(3L), staged)
            driver.retire() // Play Next intent precedes its timeline publication.
            assertEquals(1, releases)
            rows = rows + 4L
            driver.topologyChanged(true)
            advance("D", 4L)
            assertEquals(listOf(4L, 2L), requests[1].seedTrackIds)
            assertEquals(128, requests[1].excludeTrackIds.size)
            assertTrue("the withdrawn standby must be sent even with a full exclusion list", 3L in requests[1].excludeTrackIds)
            assertEquals(listOf(3L, 5L), staged) // Ignore a server that returns the withdrawn track anyway.

            driver.topologyChanged(false)
            rows = setOf(6L)
            advance("fresh", 6L)
            assertEquals(2, releases)
            assertEquals(listOf(6L), requests[2].seedTrackIds)
            assertFalse(3L in requests[2].excludeTrackIds)
            assertEquals(listOf(3L, 5L, 3L), staged)
        } finally { jobs.coroutineContext[Job]!!.cancelAndJoin() }
    }

    @Test fun invalidatedLeaseRejectsHeldReadAndFreshTopologyCanTry() = runBlocking {
        val scope = Any()
        val held = CountDownLatch(1)
        val release = CountDownLatch(1)
        val reads = AtomicInteger()
        var captured: (() -> Boolean)? = null
        var staged = 0
        val jobs = CoroutineScope(SupervisorJob() + coroutineContext.minusKey(Job))
        val driver = RadioTailDriver(
            jobs, { 1L }, { 1L }, { s: Any -> s === scope }, { 1 }, { setOf(1L) },
            { _, _, current ->
                if (reads.incrementAndGet() == 1) {
                    captured = current
                    held.countDown()
                    release.await(5, TimeUnit.SECONDS)
                }
                listOf(2L)
            }, { it }, { _, _, _, _ -> staged++; null },
        )
        try {
            driver.observe(scope, "tail", 1, 70_000, 90_000)
            driver.observe(scope, "tail", 1, 70_200, 90_000)
            assertTrue(withContext(Dispatchers.IO) { held.await(5, TimeUnit.SECONDS) })
            driver.topologyChanged(true)
            assertFalse(captured!!())
            release.countDown()
            jobs.coroutineContext[Job]!!.children.toList().joinAll()
            assertEquals(0, staged)
            driver.observe(scope, "tail", 1, 70_400, 90_000)
            driver.observe(scope, "tail", 1, 70_600, 90_000)
            jobs.coroutineContext[Job]!!.children.toList().joinAll()
            assertEquals(2, reads.get())
            assertEquals(1, staged)
        } finally { release.countDown(); jobs.coroutineContext[Job]!!.cancelAndJoin() }
    }
}
