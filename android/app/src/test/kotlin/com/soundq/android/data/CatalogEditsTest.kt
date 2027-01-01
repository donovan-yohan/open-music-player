package com.soundq.android.data

import com.soundq.android.data.discovery.*
import com.soundq.android.data.playlists.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.first
import mockwebserver3.*
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.*

internal fun ownedEntry(id: Long = 11) = ENTRY.replace(""""sourceId":"$COPY","canSave":true""", """"trackId":$id,"canSave":false""")
internal fun ownedJson(limit: Int, mbid: String = SONG) =
    """{"tracks":[{"id":11,"title":"Saved Beacon","artist":"Ária","duration_ms":6012,"is_liked":false,"mb_verified":true,"mb_recording_id":"$mbid","has_metadata_override":false}],"total":1,"offset":0,"limit":$limit}"""
internal const val OWNED = """{"sourceId":"$SECOND","match":"owned","provider":"library","trackId":11,"canSave":false}"""
internal const val ADDED = """{"mbid":"$SONG","trackId":11,"playlistId":41,"saved":true,"added":true}"""

class CatalogEditsTest {
    @Test fun likeNeedsARealLikedReceiptAndNeverAcceptsAPlaylistOrOwnedTarget() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val owner = api.session.capture()!!
        val song = catalogSong()
        fun send(row: CatalogEntry = song, playlist: PlaylistId? = null) =
            api.music.save(owner, row, playlist, like = true, dispatch = { true }) { true }
        assertThrows(IllegalArgumentException::class.java) { send(playlist = PlaylistId(41)) }
        assertThrows(IllegalArgumentException::class.java) { send(catalogSong(ownedEntry())) }
        assertEquals(0, f.server.requestCount)
        val ack = """{"mbid":"$SONG","trackId":11,"saved":true,"added":false"""
        for (suffix in listOf("", ""","liked":false""", ""","liked":"true"""")) {
            f.server.enqueue(catalogJSON("$ack$suffix}"))
            assertThrows(SafeFailure::class.java) { send() }
        }
        f.server.enqueue(catalogJSON("""$ack,"liked":true}"""))
        assertEquals(TrackId(11), send().track)
    }

    @Test fun likeRequiresVerifiedLikedMembershipAndReconcilesLostReplyWithoutReplay() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val owner = api.session.capture()!!
        val jobs = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val refreshed = CopyOnWriteArrayList<AccountScope>()
        val edits = CatalogEdits(api, jobs, { refreshed += it }) { _, _ -> error("Not a rejection") }
        var song = catalogSong()
        val ack = """{"mbid":"$SONG","trackId":11,"saved":true,"added":false,"liked":true}"""
        val liked = ownedJson(100).replace("\"is_liked\":false", "\"is_liked\":true")
        fun attempt(library: String, lost: Boolean = false): CatalogEdit {
            f.server.enqueue(if (lost) MockResponse.Builder().code(503).addHeader("Retry-After", "0").build() else catalogJSON(ack))
            f.server.enqueue(catalogJSON(catalogSources(OWNED, ownedEntry())))
            f.server.enqueue(catalogJSON(library))
            edits.like(owner, song) { true }
            val result = runBlocking { withTimeout(5000) { edits.state.first { it?.busy == false } } }!!
            assertEquals(CatalogDecision.Like, result.decision)
            assertEquals(refreshed.size * 3, f.server.requestCount)
            val post = f.server.takeRequest()
            assertEquals("POST", post.method); assertEquals("/api/v1/catalog/recordings/$SONG/save", post.target)
            assertEquals("""{"sourceId":"$COPY","like":true}""", post.body!!.utf8())
            assertEquals("/api/v1/catalog/recordings/$SONG/sources", f.server.takeRequest().target)
            assertEquals("GET", f.server.takeRequest().method)
            return result
        }
        try {
            edits.like(owner, song) { false }
            edits.like(owner, catalogSong(ownedEntry())) { true }
            edits.like(owner, song.withoutPlayback()) { true }
            assertNull(edits.state.value)
            assertEquals(MutationOutcome.Uncertain, attempt(ownedJson(100)).outcome)
            assertEquals(MutationOutcome.Uncertain, attempt(liked.replace(SONG, CREDIT)).outcome)
            assertEquals(MutationOutcome.Uncertain, attempt(ownedJson(100), lost = true).outcome)
            assertEquals(MutationOutcome.Confirmed, attempt(liked).outcome)
            song = catalogSong()
            val result = attempt(liked, lost = true)
            assertEquals(MutationOutcome.Confirmed, result.outcome)
            assertEquals(TrackId(11), result.action(owner, song).trackId)
            edits.like(owner, song) { true }; edits.keep(owner, song) { true }
            assertSame(result, edits.state.value)
            assertEquals(List(5) { owner }, refreshed.toList())
            assertEquals(15, f.server.requestCount)
        } finally { jobs.cancel() }
    }

    @Test fun undoAfterNavigationUsesOnePostThenChecksTheCurrentRejectionAndNeverGrantsAudio() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val owner = api.session.capture()!!
        val jobs = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val edits = CatalogEdits(api, jobs, { error("No Library refresh") }) { _, _ -> error("No transport") }
        val row = catalogSong()
        val unavailable = catalogSources("", ENTRY.replace(""""sourceId":"$COPY","canSave":true""", """"canSave":false"""))
        f.server.enqueue(catalogJSON(withHidden(unavailable, COPY)))
        val hidden = api.music.sources(owner, row.recording) { true }.hidden!!.single()
        fun undo(status: Int, body: String): CatalogEdit {
            f.reply("{}", status)
            f.server.enqueue(catalogJSON(body))
            var visible = true
            edits.restore(owner, hidden) { visible.also { visible = false } }
            return runBlocking { withTimeout(5000) { edits.state.first { it?.busy == false } } }!!
        }
        try {
            val newer = withHidden(unavailable, COPY, SECOND)
            edits.restore(owner, hidden) { false }; assertNull(edits.state.value)
            val conflict = undo(409, newer)
            assertEquals(MutationOutcome.Refused, conflict.outcome)
            assertEquals(SECOND, conflict.observed!!.hidden!!.single().rejectionId)
            assertEquals(MutationOutcome.Uncertain, undo(503, newer).outcome)
            assertEquals(MutationOutcome.Uncertain, undo(503, unavailable).outcome)
            val result = undo(503, unavailable.dropLast(1) + ""","hiddenSources":[]}""")
            assertEquals(MutationOutcome.Confirmed, result.outcome)
            assertNull(result.action(owner, row).copy)
            assertNull(result.action(owner, row).trackId)
            assertEquals(9, f.server.requestCount); f.server.takeRequest()
            repeat(4) {
                val post = f.server.takeRequest()
                assertEquals("POST", post.method); assertEquals("/api/v1/catalog/recordings/$SONG/restore", post.target)
                assertEquals("""{"sourceId":"$COPY","rejectionId":"$CREDIT"}""", post.body!!.utf8())
                assertEquals("/api/v1/catalog/recordings/$SONG/sources", f.server.takeRequest().target)
            }
            api.session.accept(api.session.beginIntent(), SecretTokens("new", "refresh", owner.accountId))
            edits.retireObsolete(); edits.restore(owner, hidden) { true }
            assertNull(edits.state.value); assertEquals(9, f.server.requestCount)
        } finally { jobs.cancel() }
    }

    @Test fun keepLostAckUsesOnlySourceAndVerifiedLibraryReadsAndDoubleTapSendsOnce() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val owner = api.session.capture()!!
        val jobs = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val sent = CountDownLatch(1); val release = CountDownLatch(1)
        val refreshed = CopyOnWriteArrayList<AccountScope>()
        val edits = CatalogEdits(api, jobs, { refreshed += it }) { _, _ -> error("Not a rejection") }
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when {
                request.method == "POST" -> {
                    sent.countDown(); release.await(5, TimeUnit.SECONDS)
                    MockResponse.Builder().code(503).addHeader("Retry-After", "0").build()
                }
                request.url.encodedPath.endsWith("/sources") -> catalogJSON(catalogSources(OWNED, ownedEntry()))
                else -> catalogJSON(ownedJson(100))
            }
        }
        try {
            val song = catalogSong()
            edits.keep(owner, song) { true }
            assertTrue(sent.await(3, TimeUnit.SECONDS))
            edits.keep(owner, song) { true }; release.countDown()
            val result = runBlocking { withTimeout(5000) { edits.state.first { it?.busy == false } } }!!
            assertEquals(MutationOutcome.Confirmed, result.outcome)
            assertEquals(listOf(owner), refreshed.toList())
            assertEquals(3, f.server.requestCount)
            val save = f.server.takeRequest()
            assertEquals("/api/v1/catalog/recordings/$SONG/save", save.target)
            assertEquals("""{"sourceId":"$COPY"}""", save.body!!.utf8())
            assertEquals("GET", f.server.takeRequest().method); assertEquals("GET", f.server.takeRequest().method)
        } finally { release.countDown(); jobs.cancel() }
    }

    @Test fun keepReconcilesAfterAnOverlappingSecureSaveWithoutRepeatingThePost() = HttpsFixture().use { f ->
        val saving = CountDownLatch(1); val release = CountDownLatch(1)
        val session = AccountSession(f.endpoint, object : SessionStore {
            override fun load(endpoint: ApiEndpoint): SecretTokens? = null
            override fun clear() {}
            override fun save(endpoint: ApiEndpoint, tokens: SecretTokens) {
                if (tokens.access == "fresh") { saving.countDown(); check(release.await(5, TimeUnit.SECONDS)) }
            }
        })
        check(session.accept(session.beginIntent(), SecretTokens("a", "r", "fixture")))
        val scope = session.capture()!!; val api = SoundQApi(session, f.client)
        val jobs = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val withdrawn = CompletableDeferred<Unit>()
        val edits = CatalogEdits(api, jobs, {
            jobs.launch { session.refresh(scope) { SecretTokens("fresh", "rotated", "fixture") } }
            check(saving.await(3, TimeUnit.SECONDS)); withdrawn.complete(Unit)
        }) { _, _ -> error("Not a rejection") }
        try {
            f.reply("{}", 503)
            f.server.enqueue(catalogJSON(catalogSources(OWNED, ownedEntry())))
            f.server.enqueue(catalogJSON(ownedJson(100)))
            edits.keep(scope, catalogSong()) { true }
            runBlocking { withTimeout(5000) { withdrawn.await() } }
            assertFalse(session.remoteCurrent(scope)); assertEquals(1, f.server.requestCount)
            release.countDown()
            val result = runBlocking { withTimeout(5000) { edits.state.first { it?.busy == false } } }!!
            assertEquals(MutationOutcome.Confirmed, result.outcome)
            assertEquals(3, f.server.requestCount)
            val requests = List(3) { f.server.takeRequest() }
            assertEquals(listOf("POST", "GET", "GET"), requests.map { it.method })
            assertEquals(listOf("Bearer a", "Bearer fresh", "Bearer fresh"), requests.map { it.headers["Authorization"] })
        } finally { release.countDown(); jobs.cancel() }
    }

    @Test fun replacingEvenTheSameAccountWhileKeepIsOnTheWireCannotRefreshOrPublishToIt() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val old = api.session.capture()!!
        val sent = CountDownLatch(1); val release = CountDownLatch(1)
        val refreshed = CopyOnWriteArrayList<AccountScope>()
        val jobs = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val edits = CatalogEdits(api, jobs, { refreshed += it }) { _, _ -> error("Not a rejection") }
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                sent.countDown(); release.await(5, TimeUnit.SECONDS)
                return catalogJSON("""{"mbid":"$SONG","trackId":11,"saved":true,"added":false}""")
            }
        }
        try {
            edits.keep(old, catalogSong()) { true }
            assertTrue(sent.await(3, TimeUnit.SECONDS))
            api.session.accept(api.session.beginIntent(), SecretTokens("fresh", "new", old.accountId))
            release.countDown()
            runBlocking { withTimeout(5000) { jobs.coroutineContext.job.children.toList().joinAll() } }
            assertNull(edits.state.value); assertTrue(refreshed.isEmpty()); assertEquals(1, f.server.requestCount)
            edits.keep(old, catalogSong()) { true }
            assertNull(edits.state.value); assertEquals(1, f.server.requestCount)
        } finally { release.countDown(); jobs.cancel() }
    }

    @Test fun anUnverifiedNewReadCannotKeepAnOldSavePositiveOrDisplaceAnotherRecording() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val owner = api.session.capture()!!
        val jobs = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val edits = CatalogEdits(api, jobs, {}) { _, _ -> error("Not a rejection") }
        val old = catalogSong()
        val other = catalogSong(ENTRY.replace(SONG, CREDIT).replace(COPY, SECOND))
        fun save(song: CatalogEntry, verified: String): CatalogEdit {
            val id = if (song.mbid == SONG) 11L else 12L
            f.server.enqueue(catalogJSON("""{"mbid":"${song.mbid}","trackId":$id,"saved":true,"added":false}"""))
            f.server.enqueue(catalogJSON(catalogSources(OWNED.replace(":11,", ":$id,"), ownedEntry(id).replace(SONG, song.mbid))))
            f.server.enqueue(catalogJSON(ownedJson(100, verified).replace(":11,", ":$id,")))
            edits.keep(owner, song) { true }
            return runBlocking { withTimeout(5000) { edits.state.first { it?.busy == false } } }!!
        }
        try {
            assertEquals(MutationOutcome.Confirmed, save(old, SONG).outcome)
            val both = save(other, CREDIT)
            assertEquals(TrackId(11), both.action(owner, old).trackId)
            assertEquals(TrackId(12), both.action(owner, other).trackId)
            val update = save(catalogSong(), CREDIT)
            assertEquals(MutationOutcome.Uncertain, update.outcome)
            assertSame(old, update.action(owner, old)); assertEquals(TrackId(12), update.action(owner, other).trackId)
            assertEquals(9, f.server.requestCount)
            api.session.accept(api.session.beginIntent(), SecretTokens("new", "refresh", owner.accountId))
            assertSame(other, update.action(api.session.capture()!!, other)); assertSame(other, update.action(owner, other))
            edits.retireObsolete(); assertNull(edits.state.value)
        } finally { jobs.cancel() }
    }

    @Test fun playlistAddBindsPrivateTargetAndReadbackAndDeniesStaleSelection() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val detail = PlaylistDetailRepository(api)
        val owner = PlaylistManagementRepository(api, detail); val route = owner.enter()!!
        f.reply(managementDetail()); detail.open(PlaylistId(41))
        val target = owner.capture(route)!!; val song = catalogSong()
        var refreshed = 0
        val send = owner.addCatalog(target, song, { refreshed++ }) { true }!!
        assertNull(owner.addCatalog(target, song, { refreshed++ }) { true })
        f.server.enqueue(catalogJSON(ADDED)); f.reply(managementDetail(ids = listOf(9, 7, 11)))
        send(); send()
        assertEquals(MutationOutcome.Confirmed, owner.state.value.outcome)
        assertEquals(listOf(9L, 7L, 11L), detail.state.value.detail!!.tracks.map { it.id.value })
        assertEquals(1, refreshed)
        assertNull(owner.addCatalog(target, song, { refreshed++ }) { true })
        assertEquals(3, f.server.requestCount)
        f.server.takeRequest(); val request = f.server.takeRequest()
        assertEquals("""{"sourceId":"$COPY","playlistId":41}""", request.body!!.utf8())
        assertEquals("/api/v1/playlists/41", f.server.takeRequest().target)
        val retained = owner.capture(route)!!
        val pending = owner.addCatalog(retained, song, { refreshed++ }) { true }!!
        f.reply(managementDetail(id = 42)); detail.open(PlaylistId(42)); pending()
        assertEquals(MutationOutcome.Refused, owner.state.value.outcome); assertEquals(4, f.server.requestCount)
    }

    @Test fun uncertainPlaylistSaveReadsOnlyThatPlaylistAndAlreadyOwnedAddsByTrack() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val detail = PlaylistDetailRepository(api)
        val owner = PlaylistManagementRepository(api, detail); val route = owner.enter()!!
        f.reply(managementDetail()); detail.open(PlaylistId(41))
        val song = catalogSong(ownedEntry())
        f.reply("{}", 503); f.reply(managementDetail(ids = listOf(9, 7, 11)))
        owner.addCatalog(owner.capture(route)!!, song, { error("No Library write") }) { true }!!.invoke()
        assertEquals(MutationOutcome.Uncertain, owner.state.value.outcome); assertTrue(owner.state.value.reconciled)
        assertEquals(listOf(9L, 7L, 11L), detail.state.value.detail!!.tracks.map { it.id.value })
        assertNull(owner.addCatalog(owner.capture(route)!!, song, {}) { true })
        assertEquals(3, f.server.requestCount); f.server.takeRequest()
        assertEquals("""{"trackId":11,"playlistId":41}""", f.server.takeRequest().body!!.utf8())
        assertEquals("/api/v1/playlists/41", f.server.takeRequest().target)
    }

    @Test fun publicOrForeignPlaylistNeverGrantsSuggestionWrites() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val detail = PlaylistDetailRepository(api)
        val owner = PlaylistManagementRepository(api, detail); val route = owner.enter()!!
        f.reply(managementDetail().replace("\"isPublic\":false", "\"isPublic\":true,\"canManage\":true"))
        detail.open(PlaylistId(41))
        assertNull(owner.addCatalog(owner.capture(route)!!, catalogSong(), {}) { true })
        f.reply(managementDetail().replace("\"isPublic\":false", "\"isPublic\":false,\"canManage\":false"))
        detail.open(PlaylistId(41)); assertNull(owner.capture(route))
        assertEquals(2, f.server.requestCount)
    }
}
