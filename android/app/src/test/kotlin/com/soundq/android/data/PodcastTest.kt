package com.soundq.android.data

import com.soundq.android.data.discovery.DiscoveryCalls
import com.soundq.android.data.discovery.DiscoveryDraft
import com.soundq.android.data.discovery.DiscoveryView
import com.soundq.android.data.deviceaudio.*
import com.soundq.android.product.discovery.EntityBrowseVisit
import com.soundq.android.product.discovery.PodcastResults
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.*
import com.soundq.android.data.podcast.*
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import mockwebserver3.MockResponse
import org.junit.Assert.*
import org.junit.Test

class PodcastTest {
    private val id = "7".repeat(64)
    private val episode = """{"id":"$id","title":"NF42: Night Drive","show":"Night Frequencies","showId":"nf","date":"2026-06-03","mediaType":"audio/mpeg","sizeBytes":180000000,"durationMs":12600000,"hasArtwork":false}"""
    private fun page(row: String = episode) = catalogJSON("""{"enabled":true,"hasMore":false,"partial":false,"period":"June 2026","results":[$row]}""")

    @Test fun anExistingCatalogReadDiscoversRSSWithoutSpeculativeProviderTraffic() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        fun read() = api.music.releases(scope, 0, DiscoveryCalls()) { true }
        assertFalse(api.podcastsConfigured.value)
        f.server.enqueue(MockResponse.Builder().code(404).addHeader("X-SoundQ-Sources", "rss")
            .addHeader("Content-Type", "application/json").body("""{"code":"CATALOG_NOT_PUBLISHED"}""").build())
        assertThrows(com.soundq.android.data.discovery.NoCatalogSnapshot::class.java) { read() }
        assertTrue(api.podcastsConfigured.value)
        f.server.enqueue(catalogJSON(catalogPage("")))
        read()
        assertFalse(api.podcastsConfigured.value)
        assertEquals(2, f.server.requestCount)
        repeat(2) { assertEquals("/api/v1/catalog/releases", f.server.takeRequest().url.encodedPath) }
    }

    @Test fun dateQueryUsesTheAccountEndpointAndAcceptsLongEpisodesWithoutImporting() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        f.server.enqueue(page())
        val result = api.podcasts(scope, "NF june", 0, DiscoveryCalls()) { true }
        assertEquals("June 2026", result.period)
        val item = result.episodes.single()
        assertEquals("Night Frequencies", item.show)
        assertEquals("2026-06-03", item.date.toString())
        assertEquals(12_600_000L, item.durationMs)
        assertEquals(180_000_000L, item.sizeBytes)
        val request = f.server.takeRequest()
        assertEquals("/api/v1/discovery/podcasts", request.url.encodedPath)
        assertEquals("NF june", request.url.queryParameter("q"))
        assertEquals("Bearer fixture", request.headers["Authorization"])
        assertEquals(1, f.server.requestCount)
    }

    @Test fun unsupportedServerUntrustedIDsAndDuplicateRows() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        fun query() = api.podcasts(api.session.capture()!!, "", 0, DiscoveryCalls()) { true }
        f.reply("", 404)
        assertFalse(query().enabled)
        for (bad in listOf(episode.replace(id, "../login"), "$episode,$episode", episode.replace("audio/mpeg", "video/mp4"),
                episode.replace("2026-06-03", "2026-06-31"), episode.replace("180000000", "-1"))) {
            f.server.enqueue(page(bad))
            assertThrows(SafeFailure::class.java) { query() }
        }
    }

    @Test fun onlyEpisodeAudioWaitsForTheChunkedPublisherBudget() = HttpsFixture().use { f ->
        val limits = mutableListOf<Pair<Int, Long>>()
        val client = f.client.newBuilder().addNetworkInterceptor { chain ->
            limits.add(chain.readTimeoutMillis() to chain.call().timeout().timeoutNanos())
            chain.proceed(chain.request())
        }.build()
        val api = SoundQApi(f.catalogApi().session, client)
        val scope = api.session.capture()!!
        f.server.enqueue(page())
        val item = api.podcasts(scope, "", 0, DiscoveryCalls()) { true }.episodes.single()
        for (art in listOf(true, false)) {
            f.server.enqueue(MockResponse.Builder().addHeader("X-SoundQ-Episode-Id", id)
                .addHeader("Content-Type", if (art) "image/png" else "audio/mpeg").body("fixture").build())
            api.podcastMedia(scope, item, art, DiscoveryCalls(), { true }) { stream, _ -> stream.readBytes() }
        }
        assertEquals(3, limits.size)
        assertTrue(limits.take(2).all { it.first <= 30_000 && it.second <= TimeUnit.SECONDS.toNanos(30) })
        assertEquals(1_800_000 to TimeUnit.MINUTES.toNanos(30), limits.last())
    }

    @Test fun mediaIsBoundToIdAndOnlyAnIntactBodyCounts() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        f.server.enqueue(page())
        val item = api.podcasts(scope, "", 0, DiscoveryCalls()) { true }.episodes.single()
        f.server.takeRequest()
        val bytes = silentMp3()
        fun response(selected: String) = MockResponse.Builder().addHeader("X-SoundQ-Episode-Id", selected)
            .addHeader("Content-Type", "audio/mpeg").body(okio.Buffer().write(bytes)).build()
        val calls = DiscoveryCalls()
        val out = ByteArrayOutputStream()
        fun save() = api.podcastMedia(scope, item, false, calls, { true }) { input, length ->
            copyEpisode(input, length, out, { true }) {}
        }
        f.server.enqueue(response("8".repeat(64)))
        assertThrows(SafeFailure::class.java) { save() }
        assertEquals(0, out.size())
        f.server.enqueue(MockResponse.Builder().code(302).addHeader("Location", f.server.url("/foreign")).build())
        assertThrows(SafeFailure::class.java) { save() }
        f.server.enqueue(response(id))
        val revision = save()
        assertEquals(bytes.size.toLong(), revision.byteLength)
        assertArrayEquals(bytes, out.toByteArray())
        repeat(3) {
            val sent = f.server.takeRequest()
            assertEquals("/api/v1/discovery/podcasts/$id/audio", sent.url.encodedPath)
            assertEquals("identity", sent.headers["Accept-Encoding"])
        }
        api.session.retire()
        assertThrows(SafeFailure::class.java) { save() }
        assertEquals(4, f.server.requestCount)
    }

    @Test fun partialFirstPageKeepsRetryUntilRefreshRestoresTheMissingEpisode() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val route = DiscoveryView(api.session.capture()!!)
        val results = PodcastResults(route, DiscoveryDraft("june"))
        val visit = EntityBrowseVisit { true }
        val newest = episode.replace(id, "9".repeat(64)).replace("NF42", "NF43")
        val older = episode.replace(id, "8".repeat(64)).replace("NF42", "NF41")
        runBlocking {
            f.server.enqueue(catalogJSON("""{"enabled":true,"hasMore":true,"showMatch":false,"period":"June 2026","partial":true,"results":[$episode]}"""))
            results.load(visit, api) { assertTrue(it) }
            assertEquals("0", f.server.takeRequest().url.queryParameter("offset"))
            assertTrue(results.page!!.partial)

            // A slow feed inserted the newest episode ahead of the cursor.
            results.request()
            f.server.enqueue(page("$episode,$older"))
            results.load(visit, api) { assertTrue(it) }
            assertEquals("1", f.server.takeRequest().url.queryParameter("offset"))
            assertEquals(listOf(id, "8".repeat(64)), results.page!!.episodes.map { it.id })
            assertTrue("pagination cannot repair a gap before the cursor", results.page!!.partial)

            results.request(refresh = true)
            f.server.enqueue(page("$newest,$episode,$older"))
            results.load(visit, api) { assertTrue(it) }
            assertEquals("0", f.server.takeRequest().url.queryParameter("offset"))
            assertFalse(results.page!!.partial)
            assertEquals(listOf("9".repeat(64), id, "8".repeat(64)), results.page!!.episodes.map { it.id })
            visit.retire()
        }
    }

    @Test fun repeatedPageKeepsOriginalRankAndRetiredDraftCannotPublish() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val route = DiscoveryView(api.session.capture()!!)
        val old = PodcastResults(route, DiscoveryDraft("NF june"))
        val active = EntityBrowseVisit { true }
        val second = episode.replace(id, "8".repeat(64)).replace("NF42", "NF41")
        runBlocking {
            val job = launch(Dispatchers.Default) { old.load(active, api) { fail("retired results published") } }
            assertNotNull(f.server.takeRequest(5, TimeUnit.SECONDS))
            active.retire()
            withTimeout(3000) { job.join() }
            assertNull(old.page)
            f.server.enqueue(page()) // release the retired HTTP exchange
            val fresh = PodcastResults(route, DiscoveryDraft("NF june"))
            val visit = EntityBrowseVisit { true }
            f.server.enqueue(catalogJSON("""{"enabled":true,"hasMore":true,"showMatch":true,"period":"June 2026","partial":false,"results":[$episode]}"""))
            fresh.load(visit, api) { assertTrue(it) }
            assertEquals("0", f.server.takeRequest().url.queryParameter("offset"))
            assertEquals(1, fresh.page?.next)
            assertTrue(fresh.page!!.showMatch)
            val first = fresh.page!!.episodes.first()
            fresh.request()
            f.server.enqueue(MockResponse.Builder().code(502).build())
            fresh.load(visit, api) { fail("provider failure changed enablement") }
            assertEquals("1", f.server.takeRequest().url.queryParameter("offset"))
            assertTrue(fresh.failed)
            assertSame(first, fresh.page!!.episodes.single())
            fresh.request()
            f.server.enqueue(page("$episode,$second"))
            fresh.load(visit, api) { assertTrue(it) }
            assertEquals("1", f.server.takeRequest().url.queryParameter("offset"))
            assertEquals(listOf(id, "8".repeat(64)), fresh.page!!.episodes.map { it.id })
            assertSame(first, fresh.page!!.episodes.first())
            assertNull(fresh.page!!.next)
            visit.retire()
        }
    }

    @Test fun saveConsentCannotCrossCancelOrSignInAgainAsTheSameAccount() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val captured = api.session.capture()!!
        f.server.enqueue(page())
        val item = api.podcasts(captured, "", 0, DiscoveryCalls()) { true }.episodes.single()
        val cancelled = EpisodeSave(captured, item)
        val retired = EpisodeSave(captured, item)
        cancelled.cancel()
        assertFalse(cancelled.active)
        assertFalse(cancelled.publish())
        assertFalse(cancelled.calls.track {})
        val session = api.session
        session.retire()
        assertTrue(session.accept(session.beginIntent(), SecretTokens("next", "again", captured.accountId)))
        assertFalse(retired.active)
        assertFalse(retired.publish())
        val current = EpisodeSave(session.capture()!!, item)
        assertTrue(current.publish())
        assertFalse(current.publish())
    }

    @Test fun aNewEpisodeNeedsRoomInBothThePhoneIndexAndTheListeningStore() {
        assertTrue(canIndexEpisode(19_999, 19_999))
        assertFalse(canIndexEpisode(20_000, 1))
        assertFalse(canIndexEpisode(0, 20_000))
        assertFalse(canIndexEpisode(0, 20_001))
    }

    @Test fun onlyTheExactPublishedFileMayUseEpisodeMetadataAndPlay() {
        val key = "media:fixture:content://media/external_primary/audio/media/47:5"
        val receipt = EpisodeCopy(key, "content://media/external_primary/audio/media/47", "Episode", "Show", id, 1100L)
        val row = DeviceAudio(DeviceFileId(UUID.randomUUID()), ProviderObjectId("android-content", key),
            ContentRevision(id, 1100L), 1, OriginalMetadata("file.mp3"), 30_000,
            listOf(LocatorAccess(ScanGrantId(UUID.randomUUID()), ProviderLocator("media", receipt.uri), AccessState.AVAILABLE)))
        assertTrue(receipt.matches(row))
        assertFalse(receipt.matches(row.copy(aliases = emptyList())))
        assertFalse(receipt.matches(row.copy(revision = row.revision.copy(byteLength=1099L))))
        assertFalse(receipt.matches(row.copy(revision = row.revision.copy(sha256 = "b".repeat(64)))))
        assertFalse(receipt.matches(row.copy(objectId = row.objectId.copy(objectId = "$key-reused"))))
        assertFalse(receipt.matches(row.copy(objectId = row.objectId.copy(provider = "unrelated"))))
    }

    @Test fun artworkNeverTakesTheDiscoveryLockUnderTheAccountLock() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val repo = com.soundq.android.data.discovery.DiscoveryRepository(api.session, api)
        val view = repo.open()!!
        f.server.enqueue(page())
        val item = api.podcasts(view.scope, "", 0, DiscoveryCalls()) { repo.current(view) }.episodes.single()
        f.server.enqueue(MockResponse.Builder().addHeader("X-SoundQ-Episode-Id", id)
            .addHeader("Content-Type", "image/png").body("fixture").build())
        val value = api.podcastMedia(view.scope, item, true, DiscoveryCalls(), {
            // DiscoveryRepository.current takes repository then session. The reverse order freezes Main.
            assertFalse("cover read held the account while entering Discover", Thread.holdsLock(api.session))
            repo.current(view)
        }) { stream, _ -> stream.readBytes().decodeToString() }
        assertEquals("fixture", value)
        assertFalse(DiscoveryCalls().awaitPlaybackRead(view.scope) {
            api.session.retire()
            true
        })
    }

    @Test fun publicFileNameCannotEscapeThePodcastFolderOrSplitUtf8() {
        val title = "../\\..\u0000:\u202E " + "🌙".repeat(90)
        val name = episodeFileName(title, EpisodeFormat.Mp3)
        assertTrue(name.endsWith(".mp3"))
        assertTrue(name.toByteArray().size <= 200)
        assertEquals(name, name.toByteArray().decodeToString())
        assertFalse(name.startsWith('.'))
        assertTrue(name.none { it in "/\\:\u0000\u202E" })
        assertEquals("Episode.m4a", episodeFileName(" .. ", EpisodeFormat.M4a))
    }

    @Test fun longEpisodeCopiesInSmallBlocksAndRefusesShortOrExcessData() {
        val size = 165L * 1024 * 1024
        var consumed = 0L
        var written = 0L
        val input = object : InputStream() {
            override fun read() = if (consumed == size) -1 else error("unbounded read")
            override fun read(bytes: ByteArray, off: Int, len: Int): Int {
                check(len <= 65_536)
                if (consumed == size) return -1
                return minOf(size-consumed, len.toLong()).toInt().also { consumed += it }
            }
        }
        val output = object : OutputStream() {
            override fun write(value: Int) = error("per byte copy")
            override fun write(bytes: ByteArray, off: Int, len: Int) { check(len <= 65_536); written += len }
        }
        var progress = 0
        val proof = copyEpisode(input, size, output, {true}) { progress=it }
        assertEquals(size, proof.byteLength); assertEquals(size, written); assertEquals(100, progress)
        for (length in listOf(-1L, 0L, 15L, 17L, 2_147_483_649L)) {
            assertThrows(Exception::class.java) { copyEpisode(ByteArrayInputStream(ByteArray(16)), length, output, {true}) {} }
        }
        assertThrows(Exception::class.java) { copyEpisode(ByteArrayInputStream(ByteArray(16)), 16, output, {false}) {} }
    }
}
