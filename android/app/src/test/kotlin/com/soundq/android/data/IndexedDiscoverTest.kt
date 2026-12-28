package com.soundq.android.data

import com.soundq.android.data.discovery.*
import kotlinx.serialization.json.*
import mockwebserver3.*
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.*

class IndexedDiscoverTest {
    private fun repository(api: SoundQApi) = DiscoveryRepository(api.session, api,
        unifiedSearch = true, indexedSearch = true, radarAdmitted = true)

    @Test fun oneRankedRequestPerDraftAndKindWithStableOverlapAfterNetworkRetry() = HttpsFixture().use { f ->
        val repo = repository(f.catalogApi()); val route = repo.open()!!
        val another = ENTRY.replace(SONG, SECOND).replace("Beacon", "Second")
        f.server.enqueue(catalogJSON(catalogPage("$ENTRY,$ALBUM,$ARTIST")))
        f.server.enqueue(catalogJSON(catalogPage(ENTRY, more = true)))
        f.server.enqueue(MockResponse.Builder().code(500).build())
        f.server.enqueue(catalogJSON(catalogPage("$ENTRY,$another", more = true)))
        repo.edit(route, "beacon"); val draft = repo.state.value.draft
        repo.searchBlocking(route, draft)
        val mixed = repo.state.value
        assertEquals(listOf("Beacon", "Beacon Hill", "Ária"), mixed.results!!.entities.map { it.title })
        assertNull(repo.claimSearch(route, draft))
        val guard = repo.indexedGuard(route, mixed.results.indexed!!.results.first()); assertTrue(guard())
        val kind = repo.selectType(route, DiscoveryResultType.Song)!!
        assertFalse(guard()); assertNull(repo.selectType(route, DiscoveryResultType.All))
        assertSame(mixed.results, repo.state.value.results); assertFalse(guard())
        assertNull(repo.selectType(route, DiscoveryResultType.Song)); repo.searchBlocking(kind)
        val first = repo.state.value; val more = repo.moreIndexed(route, first)!!
        assertNull(repo.moreIndexed(route, first)); repo.searchBlocking(more)
        val failed = repo.state.value
        assertSame(first.items.first(), failed.items.first()); assertNotNull(failed.error)
        repo.searchBlocking(repo.moreIndexed(route, failed)!!)
        val extended = repo.state.value
        assertEquals(2, extended.items.size); assertSame(first.items.first(), extended.items.first())
        assertEquals(3, extended.results!!.indexed!!.next)
        assertNull(repo.selectType(route, DiscoveryResultType.All)); assertSame(mixed.results, repo.state.value.results)
        assertEquals(4, f.server.requestCount)
        val requests = List(4) { f.server.takeRequest() }
        assertTrue(requests.all { it.url.encodedPath == "/api/v1/catalog/search" })
        assertEquals(listOf("all", "song", "song", "song"), requests.map { it.url.queryParameter("kind") })
        assertEquals(listOf("0", "0", "1", "1"), requests.map { it.url.queryParameter("offset") })
    }

    @Test fun rankedRetryReplacesTheOldSequenceOnlyAfterPageZeroSucceeds() = HttpsFixture().use { f ->
        val repo = repository(f.catalogApi()); val route = repo.open()!!
        val fresh = ENTRY.replace("Beacon", "New title")
        val tail = ENTRY.replace(SONG, SECOND).replace("Beacon", "New tail")
        f.server.enqueue(catalogJSON(catalogPage(ENTRY, more = true)))
        f.server.enqueue(catalogJSON(catalogPage(tail, sequence = 23)))
        f.server.enqueue(MockResponse.Builder().code(503).build())
        f.server.enqueue(catalogJSON(catalogPage(fresh, more = true, sequence = 23)))
        f.server.enqueue(catalogJSON(catalogPage(tail, sequence = 23)))
        repo.edit(route, "beacon"); repo.searchBlocking(route, repo.state.value.draft)
        val original = repo.state.value.results!!
        val guard = repo.indexedGuard(route, original.indexed!!.results.single())
        fun more() = repo.searchBlocking(repo.moreIndexed(route, repo.state.value)!!)
        repeat(2) {
            more(); assertNotNull(repo.state.value.error); assertSame(original, repo.state.value.results); assertTrue(guard())
        }
        more()
        val refreshed = repo.state.value.results!!
        assertNull(repo.state.value.error); assertFalse(guard()); assertNotSame(original.identity, refreshed.identity)
        assertEquals(listOf("New title"), refreshed.entities.map { it.title })
        assertEquals(23L, refreshed.indexed!!.sequence)
        more(); assertEquals(listOf("New title", "New tail"), repo.state.value.results!!.entities.map { it.title })
        assertEquals(5, f.server.requestCount)
        val requests = List(5) { f.server.takeRequest().url }
        assertTrue(requests.all { it.encodedPath == "/api/v1/catalog/search" && it.queryParameter("q") == "beacon" })
        assertEquals(listOf("0", "1", "0", "0", "1"), requests.map { it.queryParameter("offset") })
    }

    @Test fun releasesRetryAfterSequenceChangeNeverFallsBackOrAppendsToTheOldFeed() = HttpsFixture().use { f ->
        val repo = repository(f.catalogApi()); val route = repo.open()!!
        repo.showRadar(route) { true }
        val fresh = ALBUM.replace("Beacon Hill", "New release")
        val tail = ALBUM.replace(GROUP, SECOND).replace("Beacon Hill", "New tail")
        f.server.enqueue(catalogJSON(catalogPage(ALBUM, more = true)))
        f.server.enqueue(catalogJSON(catalogPage(tail, sequence = 23)))
        f.server.enqueue(MockResponse.Builder().code(503).build())
        f.server.enqueue(catalogJSON(catalogPage(fresh, more = true, sequence = 23)))
        f.server.enqueue(catalogJSON(catalogPage(tail, sequence = 23)))
        repo.loadRadar(repo.claimRadar(route, automatic = true)!!)
        val original = repo.radar.value.releases!!
        val guard = repo.indexedGuard(route, original.results.single())
        fun more() = repo.loadRadar(repo.moreReleases(route, repo.radar.value.releases!!)!!)
        repeat(2) {
            more(); assertNotNull(repo.radar.value.error); assertSame(original, repo.radar.value.releases); assertTrue(guard())
        }
        more(); assertNull(repo.radar.value.error); assertFalse(guard()); assertNull(repo.moreReleases(route, original))
        assertEquals(listOf("New release"), repo.radar.value.releases!!.results.map { it.title })
        more(); assertEquals(listOf("New release", "New tail"), repo.radar.value.releases!!.results.map { it.title })
        assertEquals(5, f.server.requestCount)
        val requests = List(5) { f.server.takeRequest().url }
        assertTrue(requests.all { it.encodedPath == "/api/v1/catalog/releases" })
        assertEquals(listOf("0", "1", "0", "0", "1"), requests.map { it.queryParameter("offset") })
    }

    @Test fun blankShowsPublicReleasesEvenWithNoLibraryAndUploadsAreDeliberate() = HttpsFixture().use { f ->
        val repo = repository(f.catalogApi()); val route = repo.open()!!
        repo.showRadar(route) { true }
        f.server.enqueue(catalogJSON(catalogPage(ALBUM)))
        repo.loadRadar(repo.claimRadar(route, automatic = true)!!)
        assertEquals(GROUP, repo.radar.value.releases!!.results.single().mbid)
        assertEquals("/api/v1/catalog/releases", f.server.takeRequest().url.encodedPath)
        f.server.enqueue(catalogJSON(catalogPage("")))
        repo.edit(route, "unusual"); repo.searchBlocking(route, repo.state.value.draft)
        val empty = repo.state.value
        assertEquals(DiscoveryPhase.Ready, empty.phase); assertTrue(empty.items.isEmpty())
        assertEquals(2, f.server.requestCount)
        f.server.takeRequest()
        f.server.dispatcher = legacy()
        repo.searchBlocking(repo.otherUploads(route, empty)!!)
        assertTrue(repo.state.value.uploadsOnly)
        f.takeSongRequests()
        assertTrue(repo.back(route)); assertSame(empty.results, repo.state.value.results)
        assertEquals(4, f.server.requestCount)
    }

    @Test fun failedReleaseContinuationPreservesTheAcceptedRowsAndNeverStartsRadar() = HttpsFixture().use { f ->
        val repo = repository(f.catalogApi()); val route = repo.open()!!
        repo.showRadar(route) { true }
        f.server.enqueue(catalogJSON(catalogPage(ALBUM, more = true)))
        repo.loadRadar(repo.claimRadar(route, automatic = true)!!)
        val first = repo.radar.value.releases!!
        val captured = repo.indexedGuard(route, first.results.single())
        f.server.enqueue(MockResponse.Builder().code(500).build())
        repo.loadRadar(repo.moreReleases(route, first)!!)
        assertNotNull(repo.radar.value.error); assertSame(first, repo.radar.value.releases); assertTrue(captured())
        f.server.enqueue(catalogJSON(catalogPage(ALBUM.replace(GROUP, SECOND))))
        repo.loadRadar(repo.moreReleases(route, first)!!)
        assertNull(repo.radar.value.error); assertTrue(captured())
        assertEquals(listOf(GROUP, SECOND), repo.radar.value.releases!!.results.map { it.mbid })
        assertNull(repo.moreReleases(route, first)); assertEquals(3, f.server.requestCount)
        val requests = List(3) { f.server.takeRequest().url }
        assertTrue(requests.all { it.encodedPath == "/api/v1/catalog/releases" })
        assertEquals(listOf("0", "1", "1"), requests.map { it.queryParameter("offset") })
    }

    private fun unavailable(status: Int, missing: MockResponse? = null): MockResponse =
        if (status == 404) missing ?: MockResponse.Builder().code(404)
            .addHeader("Content-Type", "application/json")
            .body("""{"code":"CATALOG_NOT_PUBLISHED","message":"catalog not published"}""").build()
        else MockResponse.Builder().code(status).addHeader("Retry-After", "0").build()

    private fun legacy(status: Int = 404, missing: MockResponse? = null) = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
            val query = request.url.queryParameter("q")
            val provider = request.url.queryParameter("providers")
            return when (request.url.encodedPath) {
                "/api/v1/catalog/search" -> if (query == "new") catalogJSON(catalogPage(ENTRY))
                    else unavailable(status, missing)
                "/api/v1/discovery/catalog" -> catalogJSON("""{"results":[],"hasMore":false}""")
                "/api/v1/discovery/search" -> catalogJSON("""{"query":"$query","results":[],"providers":[{"provider":"$provider","status":"ok"}]}""")
                else -> error("Unexpected read")
            }
        }
    }

    @Test fun personalReleasesCanUseTheServerBudgetAfterAnUnpublishedIndex() = HttpsFixture().use { f ->
        val limits = ConcurrentLinkedQueue<Int>()
        val client = f.client.newBuilder().readTimeout(1, TimeUnit.SECONDS)
            .addNetworkInterceptor { chain ->
                limits.add(chain.readTimeoutMillis())
                chain.proceed(chain.request())
            }.build()
        val repo = repository(SoundQApi(f.catalogApi().session, client)); val route = repo.open()!!
        repo.showRadar(route) { true }
        f.server.enqueue(unavailable(404))
        f.server.enqueue(MockResponse.Builder().headersDelay(1500, TimeUnit.MILLISECONDS)
            .body(javaClass.getResource("/release-radar-wire.json")!!.readText()).build())
        repo.loadRadar(repo.claimRadar(route, automatic = true)!!)
        assertEquals(RadarPhase.Ready, repo.radar.value.phase)
        assertEquals("Synthetic newest song", repo.radar.value.page!!.songs.single().title)
        assertEquals("/api/v1/catalog/releases", f.server.takeRequest().url.encodedPath)
        val personal = f.server.takeRequest()
        assertEquals("/api/v1/me/discovery/releases", personal.url.encodedPath)
        assertEquals("recording-radar-v2", personal.headers["X-SoundQ-Radar-Policy"])
        assertEquals(listOf(1000, 20000), limits.toList())
    }

    @Test fun aMissingLibraryCheckIsRetryableNotAnEmptyReleaseList() = HttpsFixture().use { f ->
        val repo = repository(f.catalogApi()); val route = repo.open()!!
        repo.showRadar(route) { true }
        val good = javaClass.getResource("/release-radar-wire.json")!!.readText()
        val page = Json.parseToJsonElement(good).jsonObject
        val coverage = page.getValue("coverage").jsonObject
        fun withoutSongs(reasons: List<String>, owned: Int?) = JsonObject(page + mapOf(
            "items" to JsonArray(emptyList()),
            "coverage" to JsonObject(coverage + mapOf(
                "partial" to JsonPrimitive(reasons.isNotEmpty()),
                "reasons" to JsonArray(reasons.map { JsonPrimitive(it) }),
                "ownedExcluded" to JsonPrimitive(owned),
                "returned" to JsonPrimitive(0),
            )),
        )).toString()
        f.server.enqueue(unavailable(404)); f.reply(withoutSongs(listOf("membership_unavailable"), null))
        repo.loadRadar(repo.claimRadar(route, automatic = true)!!)
        assertEquals(RadarPhase.Failed, repo.radar.value.phase)
        assertNull(repo.radar.value.page)
        assertNull(repo.claimRadar(route, automatic = true))
        f.server.enqueue(unavailable(404)); f.reply(good)
        repo.loadRadar(repo.claimRadar(route, refresh = true)!!)
        assertEquals(RadarPhase.Ready, repo.radar.value.phase)
        assertEquals("Synthetic newest song", repo.radar.value.page!!.songs.single().title)
        f.server.enqueue(unavailable(404)); f.reply(withoutSongs(listOf("seed_limit"), 1))
        repo.loadRadar(repo.claimRadar(route, refresh = true)!!)
        assertEquals(RadarPhase.Ready, repo.radar.value.phase)
        assertTrue(repo.radar.value.page!!.songs.isEmpty())
        assertEquals(6, f.server.requestCount)
    }

    @Test fun aFailedDailyReadDoesNotReplayAnImmediateGatewayRetry() = HttpsFixture().use { f ->
        val repo = repository(f.catalogApi()); val route = repo.open()!!
        repo.showRadar(route) { true }
        f.server.enqueue(unavailable(404)); f.server.enqueue(unavailable(503))
        f.reply(javaClass.getResource("/release-radar-wire.json")!!.readText())
        repo.loadRadar(repo.claimRadar(route, automatic = true)!!)
        assertEquals(2, f.server.requestCount)
        assertEquals(RadarPhase.Failed, repo.radar.value.phase)
        assertNull(repo.radar.value.page)
    }

    @Test fun absentReleaseIndexStillUsesPersonalRadarButNetworkFailuresDoNotMasqueradeAsEmpty() {
        for (code in listOf(404, 503, 500)) HttpsFixture().use { f ->
            val repo = repository(f.catalogApi()); val route = repo.open()!!
            repo.showRadar(route) { true }
            f.server.enqueue(unavailable(code))
            f.reply(javaClass.getResource("/release-radar-wire.json")!!.readText())
            repo.loadRadar(repo.claimRadar(route, automatic = true)!!)
            assertEquals("/api/v1/catalog/releases", f.server.takeRequest().url.encodedPath)
            if (code != 404) {
                assertEquals(1, f.server.requestCount); assertEquals(RadarPhase.Failed, repo.radar.value.phase)
                assertNull(repo.radar.value.page)
            } else {
                assertEquals(2, f.server.requestCount); assertEquals(RadarPhase.Ready, repo.radar.value.phase)
                assertEquals("/api/v1/me/discovery/releases", f.server.takeRequest().url.encodedPath)
                assertEquals("Synthetic newest song", repo.radar.value.page!!.songs.single().title)
            }
        }
    }

    @Test fun anUnrelatedNotFoundDoesNotDiscloseTheFirstSearch() {
        val old = MockResponse.Builder().code(404).addHeader("Content-Type", "text/plain; charset=utf-8")
            .addHeader("X-Request-ID", "router").body("404 page not found\n").build()
        for (response in listOf(old,
            MockResponse.Builder().code(404).build(),
            MockResponse.Builder().code(404).addHeader("Content-Type", "application/json").body("""{"code":"NOT_FOUND"}""").build(),
            MockResponse.Builder().code(404).addHeader("Content-Type", "text/plain").body("404 page not found\n").build(),
            MockResponse.Builder().code(404).addHeader("Content-Type", "text/html").body("Not found").build(),
            MockResponse.Builder().code(404).addHeader("Content-Type", "application/json")
                .body("""{"code":"CATALOG_NOT_PUBLISHED"}""" + " ".repeat(512)).build()
        )) HttpsFixture().use { f ->
            f.server.dispatcher = legacy(missing = response)
            val repo = repository(f.catalogApi()); val view = repo.open()!!
            repo.edit(view, "rare"); repo.searchBlocking(view, repo.state.value.draft)
            assertEquals(if (response === old) 5 else 1, f.server.requestCount)
            assertEquals(if (response === old) DiscoveryPhase.Ready else DiscoveryPhase.Failed, repo.state.value.phase)
        }
    }

    @Test fun unpublishedIndexDoesNotSendPartialDraftsAtLocalSearchSpeed() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val repo = repository(api); val view = repo.open()!!
        val responses = legacy()
        val calls = ConcurrentLinkedQueue<Long>()
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.url.encodedPath.startsWith("/api/v1/discovery/")) calls.add(System.nanoTime())
                return responses.dispatch(request)
            }
        }
        // Establish the TLS connection with an indexed result first.
        repo.edit(view, "new"); repo.searchBlocking(view, repo.state.value.draft)
        assertTrue(calls.isEmpty())
        val edit = System.nanoTime()
        repo.edit(view, "ne"); repo.searchBlocking(view, repo.state.value.draft)
        assertEquals(4, calls.size)
        val first = TimeUnit.NANOSECONDS.toMillis(calls.min() - edit)
        assertTrue("provider fallback started after only $first ms", first >= 350L)
    }

    @Test fun onlyMissingOrUnpublishedCatalogRestoresOldFlowAndNextDraftSeesUpgrade() {
        for (code in listOf(404, 503, 500, 403)) HttpsFixture().use { f ->
            f.server.dispatcher = legacy(code)
            val repo = repository(f.catalogApi()); val view = repo.open()!!
            repo.edit(view, "old"); repo.searchBlocking(view, repo.state.value.draft)
            if (code == 404) {
                assertEquals(5, f.server.requestCount); assertEquals(DiscoveryPhase.Ready, repo.state.value.phase)
                assertFalse(repo.state.value.catalogFirst)
            } else {
                assertEquals(1, f.server.requestCount); assertEquals(DiscoveryPhase.Failed, repo.state.value.phase)
            }
            val count = f.server.requestCount
            repo.edit(view, "new"); repo.searchBlocking(view, repo.state.value.draft)
            assertEquals(SONG, repo.state.value.results!!.indexed!!.results.single().mbid)
            assertEquals(count + 1, f.server.requestCount)
        }
    }

    @Test fun editedDraftCancelsHeldReadAndSameAccountReplacementRetiresOldRows() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val repo = repository(api); val view = repo.open()!!
        val held = CountDownLatch(1); val release = CountDownLatch(1)
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.url.queryParameter("q") == "held") {
                    held.countDown(); release.await(10, TimeUnit.SECONDS); return catalogJSON(catalogPage(ALBUM))
                }
                return catalogJSON(catalogPage(ENTRY))
            }
        }
        val executor = Executors.newSingleThreadExecutor()
        try {
            repo.edit(view, "held"); val request = repo.claimSearch(view, repo.state.value.draft)!!
            val work = executor.submit { repo.searchBlocking(request) }
            assertTrue(held.await(3, TimeUnit.SECONDS)); repo.edit(view, "new")
            work.get(3, TimeUnit.SECONDS)
            repo.searchBlocking(view, repo.state.value.draft)
            val song = repo.state.value.results!!.indexed!!.results.single()
            assertEquals(SONG, song.mbid); val valid = repo.indexedGuard(view, song); assertTrue(valid())
            api.session.accept(api.session.beginIntent(), SecretTokens("b", "x", view.scope.accountId))
            assertFalse(valid()); assertNull(repo.otherUploads(view, repo.state.value))
            assertEquals(2, f.server.requestCount)
        } finally { release.countDown(); executor.shutdownNow() }
    }
}
