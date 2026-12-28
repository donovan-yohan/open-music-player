package com.soundq.android.data

import com.soundq.android.data.playlists.*
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.RecordedRequest
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class CatalogPlaylistReceiptTest {
    @Test fun acknowledgedSaveIsNotARefreshFailureWhileTheGetIsPending() = duringReadback(false)
    @Test fun leavingDuringReadbackReleasesPendingButDoesNotAdoptAnotherDestination() = duringReadback(true)

    private fun duringReadback(leave: Boolean) = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val detail = PlaylistDetailRepository(api)
        val owner = PlaylistManagementRepository(api, detail)
        val route = owner.enter()!!
        f.reply(managementDetail())
        detail.open(PlaylistId(41))
        val target = owner.capture(route)!!
        val reading = CountDownLatch(1)
        val release = CountDownLatch(1)
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.method) {
                "POST" -> catalogJSON(ADDED)
                else -> {
                    reading.countDown()
                    check(release.await(5, TimeUnit.SECONDS))
                    catalogJSON(managementDetail(ids = listOf(9, 7, 11)))
                }
            }
        }
        val pool = Executors.newSingleThreadExecutor()
        try {
            val work = owner.addCatalog(target, catalogSong(), {}) { true }!!
            val job = pool.submit { work() }
            assertTrue(reading.await(4, TimeUnit.SECONDS))
            assertEquals(MutationOutcome.Pending, owner.state.value.outcome)
            assertNull(owner.capture(route))
            assertNull(owner.recover(route))
            if (leave) {
                owner.leave(route)
                detail.select(PlaylistId(42))
            }
            release.countDown()
            job.get(4, TimeUnit.SECONDS)
            assertEquals(3, f.server.requestCount)
            if (leave) {
                assertEquals(MutationOutcome.ReadbackFailed, owner.state.value.outcome)
                assertNull(owner.state.value.observed)
                assertEquals(PlaylistId(42), detail.state.value.id)
                assertNull(detail.state.value.detail)
            } else {
                val state = owner.state.value
                assertEquals(MutationOutcome.Confirmed, state.outcome)
                assertEquals(listOf(TrackId(11)), state.ack?.added)
                assertSame(detail.state.value.detail, state.observed)
            }
        } finally {
            release.countDown()
            pool.shutdownNow()
        }
        Unit
    }
}
