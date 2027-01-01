package com.soundq.android.data

import com.soundq.android.data.playlists.*
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit.SECONDS
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.RecordedRequest
import org.junit.Assert.*
import org.junit.Test

class ContextRadioTest {
    private val mbid = "12345678-1234-1234-1234-123456789abc"
    private val copy = "12345678-1234-1234-1234-123456789def"
    private val stream = """{"reason":"new_release","recording":{"kind":"song","mbid":"$mbid","sourceId":"$copy","title":"Stream","canSave":false}}"""
    private fun track(id: Int) = """{"reason":"your_taste","track":{"id":$id,"title":"Owned","durationMs":1200}}"""
    private fun response(rows: String) = MockResponse.Builder().addHeader("Content-Type", "application/json")
        .addHeader("Cache-Control", "private, no-store")
        .body("""{"algorithmVersion":"context-radio-v3","recommendations":[$rows]}""").build()
    private fun session(fixture: HttpsFixture) = AccountSession(fixture.endpoint, MemoryStore()).apply {
        check(accept(beginIntent(), SecretTokens("radio-fixture", "radio-refresh", "owner")))
    }

    @Test fun committedStandbySurvivesUnrelatedDismissalAndSeedsRefill() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val page = ContextRadio(account.capture()!!, RadioSourceKey(seeds = listOf(TrackId(11))), SoundQApi(account, f.client))
        suspend fun load(): RadioPageState {
            f.server.enqueue(response("${track(28)},${track(17)}"))
            return checkNotNull(page.load(page.state.value, emptySet()) { true })
        }
        val staged = load()
        val first = staged.rows!!.first()
        val recent = listOf(TrackId(28), TrackId(11))
        // Frame zero has won; dismissal runs on Main before the staged receipt arrives.
        page.dismiss(staged, staged.rows.last())
        page.acceptStandby(staged, first, recent)
        val consumed = page.state.value
        assertNull(consumed.rows)
        assertEquals(recent, consumed.recent)
        assertSame(staged.rows.last(), consumed.hidden.single())
        page.acceptStandby(staged, first)
        assertSame(consumed, page.state.value)
        f.server.takeRequest(2, SECONDS)!!
        f.server.enqueue(response(track(22)))
        val refill = checkNotNull(page.load(consumed, emptySet()) { true })
        val body = Json.parseToJsonElement(f.server.takeRequest(2, SECONDS)!!.body!!.utf8()).jsonObject
        assertEquals("[28,11]", body["seedTrackIds"].toString())
        page.acceptStandby(staged, first)
        assertSame(refill, page.state.value)
    } }

    @Test fun lateStandbyCannotConsumeHiddenOrReloadedRank() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val page = ContextRadio(account.capture()!!, RadioSourceKey(playlistId = 41), SoundQApi(account, f.client))
        suspend fun load(): RadioPageState {
            f.server.enqueue(response("${track(28)},${track(17)}"))
            return checkNotNull(page.load(page.state.value, emptySet()) { true })
        }
        val staged = load()
        val first = staged.rows!!.first()
        fun reject() {
            val current = page.state.value
            page.acceptStandby(staged, first, listOf(TrackId(28)))
            assertSame(current, page.state.value)
        }
        page.dismiss(staged, first)
        reject()
        page.undo(page.state.value)
        page.restrict("library")
        reject()
        page.restrict("all")
        val replacement = load()
        assertEquals(first, replacement.rows!!.first())
        reject()

        // Undo can also restore a higher rank while the second song's receipt is pending.
        page.dismiss(replacement, replacement.rows.first())
        val second = page.state.value
        page.undo(second)
        page.acceptStandby(second, second.rows!!.single(), listOf(TrackId(17)))
        assertSame(replacement.rows.first(), page.state.value.rows!!.single())
        assertEquals(listOf(TrackId(17)), page.state.value.recent)
        val remaining = page.state.value
        page.retire()
        page.acceptStandby(remaining, remaining.rows!!.single())
        assertSame(remaining, page.state.value)
    } }

    @Test fun previewAndTailShareExactRanksAndOnlyRefillAfterHandoffs() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val page = ContextRadio(account.capture()!!, RadioSourceKey(playlistId = 41), SoundQApi(account, f.client))
        f.server.enqueue(response("${track(8)},$stream,${track(2)}"))
        suspend fun load() = checkNotNull(page.load(page.state.value, emptySet()) { true })
        val accepted = load()
        assertSame(accepted, load())
        assertEquals("""{"context":"playlist","mode":"playlist","sources":"all","playlistId":41,"excludeTrackIds":[],"limit":5}""",
            f.server.takeRequest(2, SECONDS)!!.body!!.utf8())
        val rows = accepted.rows!!
        assertEquals(8L, (rows[0] as RadioRecommendation).track.id.value)
        assertEquals(copy, (rows[1] as RadioPick.Stream).recording.copy!!.sourceId)
        assertEquals(2L, (rows[2] as RadioRecommendation).track.id.value)
        page.consume(accepted, rows.last())
        assertSame(accepted, load())
        rows.forEach { row ->
            val head = load()
            assertSame(row, head.rows!!.first())
            page.consume(head, row)
            page.consume(head, row)
        }
        assertEquals(1, f.server.requestCount)
        f.server.enqueue(response(""))
        assertTrue(load().rows!!.isEmpty())
        assertEquals("""{"context":"playlist","mode":"playlist","sources":"all","playlistId":41,"excludeTrackIds":[8,2],"excludeMbids":["$mbid"],"limit":5}""",
            f.server.takeRequest(2, SECONDS)!!.body!!.utf8())
    } }

    @Test fun longStationScansPastTheWireWindowWithoutRepeatingOrCachingLocalRejections() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val page = ContextRadio(account.capture()!!, RadioSourceKey(playlistId = 41), SoundQApi(account, f.client))
        val ids = (1..100).map { mbid.dropLast(3) + it.toString().padStart(3, '0') }
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val body = Json.parseToJsonElement(request.body!!.utf8()).jsonObject
                val excluded = body["excludeMbids"]?.jsonArray.orEmpty().map { it.jsonPrimitive.content }
                check(excluded.size <= 32)
                val offset = body["offset"]?.jsonPrimitive?.int ?: 0
                return response((ids - excluded.toSet()).drop(offset).take(5).joinToString(",") { stream.replace(mbid, it) })
            }
        }
        page.restrict("catalog")
        suspend fun next() = checkNotNull(page.load(page.continuation(), emptySet()) { true })
        for (id in ids) {
            val head = next()
            val row = head.rows?.firstOrNull() as? RadioPick.Stream
            assertEquals("lost rank $id", id, row?.recording?.mbid)
            page.consume(head, checkNotNull(row))
        }
        val end = next()
        assertTrue(end.rows!!.isEmpty())
        assertSame(end, next())
        assertTrue(f.server.requestCount <= 24)
    } }

    @Test fun queuedTracksOutsideTheRequestDoNotMakeAFalseEnd() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val page = ContextRadio(account.capture()!!, RadioSourceKey(library = true), SoundQApi(account, f.client))
        val queued = (1L..133).mapTo(linkedSetOf(), ::TrackId)
        f.server.enqueue(response((129..133).joinToString(",") { track(it) }))
        f.server.enqueue(response(track(134)))
        val preview = checkNotNull(page.load(page.restrict("library"), queued) { true })
        assertEquals(134L, (preview.rows?.singleOrNull() as? RadioRecommendation)?.track?.id?.value)
        f.server.takeRequest(2, SECONDS)!!
        val body = Json.parseToJsonElement(f.server.takeRequest(2, SECONDS)!!.body!!.utf8()).jsonObject
        assertEquals(5, body.getValue("offset").jsonPrimitive.int)
        assertEquals(128, body.getValue("excludeTrackIds").jsonArray.size)
    } }

    @Test fun newVisitsVaryButAnAcceptedPlaylistAndQueueKeepTheirPage() = HttpsFixture().use { f ->
        val account = session(f)
        val scope = account.capture()!!
        val radios = ContextRadios(SoundQApi(account, f.client))
        val detail = PlaylistDetail(PlaylistSummary(PlaylistId(41), PlaylistDraft("Private"), 1, 6000),
            listOf(Track(TrackId(11), "Saved", durationMs = 6000)))
        val page = checkNotNull(radios.playlist(scope, detail))
        assertTrue(page.key.variation > 0)
        radios.playing("first", page.token)
        radios.accept(scope, 41, detail, newVisit = true)
        assertSame(page, radios.playlist(scope, detail))
        radios.playing("second", null)
        radios.accept(scope, 41, detail, newVisit = true)
        val fresh = checkNotNull(radios.playlist(scope, detail))
        assertNotEquals(page.key.variation, fresh.key.variation)
        assertNull(radios.find(scope, page.token))
        val first = checkNotNull(radios.queue(scope, "a", null, listOf(TrackId(11))))
        assertSame(first, radios.queue(scope, "a", null, listOf(TrackId(22))))
        val next = checkNotNull(radios.queue(scope, "b", null, listOf(TrackId(11))))
        assertTrue(first.key.variation > 0)
        assertNotEquals(first.key.variation, next.key.variation)
    }

    @Test fun tokenlessQueueKeepsTheRankingAnchorUntilTheWindowResets() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val radios = ContextRadios(SoundQApi(account, f.client))
        val page = checkNotNull(radios.queue(account.capture()!!, "first", null, listOf(TrackId(1))))
        val requests = java.util.concurrent.CopyOnWriteArrayList<JsonObject>()
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val body = Json.parseToJsonElement(request.body!!.utf8()).jsonObject
                requests += body
                val blocked = (body.getValue("seedTrackIds").jsonArray + body.getValue("excludeTrackIds").jsonArray)
                    .mapTo(mutableSetOf()) { it.jsonPrimitive.int }
                val offset = body["offset"]?.jsonPrimitive?.int ?: 0
                val ids = (130..135).filterNot { it in blocked }.drop(offset).take(5)
                return response(ids.joinToString(",", transform = ::track))
            }
        }
        page.restrict("library")
        val queue = (1L..129).mapTo(linkedSetOf(), ::TrackId)
        suspend fun fill() = checkNotNull(page.load(page.continuation(), queue, heard = queue.toList().takeLast(6).asReversed()) { true })
        for (id in 130L..135L) {
            val head = fill()
            val next = head.rows?.firstOrNull() as? RadioRecommendation
            assertEquals(id, next?.track?.id?.value)
            page.consume(head, checkNotNull(next))
            queue += next.track.id
        }
        assertEquals(2, requests.size)
        assertEquals(requests.first().getValue("seedTrackIds"), requests.last().getValue("seedTrackIds"))
        assertEquals(listOf(page.key.variation), requests.map { it.getValue("variation").jsonPrimitive.int }.distinct())
        assertEquals(129, requests.first().getValue("seedTrackIds").jsonArray.first().jsonPrimitive.int)
        assertEquals(5, requests.last().getValue("offset").jsonPrimitive.int)
        page.change(page.state.value)
        assertTrue(fill().rows!!.isEmpty())
        assertFalse(requests.last().containsKey("offset"))
        assertEquals(135, requests.last().getValue("seedTrackIds").jsonArray.first().jsonPrimitive.int)
    } }

    @Test fun previewAndAutoplayShareTheFirstUnqueuedSongPastThreeFilteredPages() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val page = ContextRadio(account.capture()!!, RadioSourceKey(library = true), SoundQApi(account, f.client))
        val queued = (1L..168).mapTo(linkedSetOf(), ::TrackId)
        for (first in 129..168 step 5) f.server.enqueue(response((first until first + 5).joinToString(",") { track(it) }))
        f.server.enqueue(response(track(169)))
        val preview = checkNotNull(page.load(page.restrict("library"), queued) { true })
        assertEquals(169L, (preview.rows?.singleOrNull() as? RadioRecommendation)?.track?.id?.value)
        assertSame(preview, page.load(page.continuation(), queued) { true })
        assertEquals(9, f.server.requestCount)
    } }

    @Test fun filteredScanIsBoundedAndResumesFromTheNextRank() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val page = ContextRadio(account.capture()!!, RadioSourceKey(library = true), SoundQApi(account, f.client))
        val queued = (1L..173).mapTo(linkedSetOf(), ::TrackId)
        for (first in 129..173 step 5) f.server.enqueue(response((first until first + 5).joinToString(",") { track(it) }))
        f.server.enqueue(response(track(174)))
        val preview = checkNotNull(page.load(page.restrict("library"), queued) { true })
        assertTrue(preview.filtered)
        assertEquals(9, f.server.requestCount)
        assertEquals(45, preview.window?.offset)
        page.change(preview, advance = true)
        val resumed = checkNotNull(page.load(page.state.value, queued) { true })
        assertEquals(preview.variation, resumed.variation)
        assertEquals(46, resumed.window?.offset)
        assertEquals(174L, (resumed.rows?.singleOrNull() as? RadioRecommendation)?.track?.id?.value)
        assertEquals(10, f.server.requestCount)
    } }

    @Test fun orderedMembershipAndSourceEditsRetireOnlyTheirOwnAcceptedPage() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val scope = account.capture()!!
        val pages = ContextRadios(SoundQApi(account, f.client))
        fun detail(vararg ids: Long) = PlaylistDetail(PlaylistSummary(PlaylistId(41), PlaylistDraft("Private"), ids.size, 12000),
            ids.map { Track(TrackId(it), "Saved", durationMs = 6000) })
        val page = checkNotNull(pages.playlist(scope, detail(2, 4)))
        val mode = page.captureMode()
        f.server.enqueue(response("$stream,${track(8)}"))
        val preview = checkNotNull(page.load(page.state.value, emptySet()) { true })
        val first = preview.rows!!.first()
        page.dismiss(preview, first)
        assertFalse(mode())
        assertSame(page, pages.playlist(scope, detail(2, 4)))
        val shared = checkNotNull(pages.queue(scope, "occurrence", page.token, listOf(TrackId(9))))
        assertSame(preview.rows.last(), shared.state.value.rows!!.single())
        shared.undo(shared.state.value)
        assertSame(first, page.state.value.rows!!.first())
        assertEquals(1, f.server.requestCount)
        pages.accept(scope, 41, detail(4, 2))
        assertNull(page.state.value.rows)
        f.server.enqueue(response(track(8)))
        val saved = checkNotNull(page.load(page.restrict("library"), emptySet()) { true })
        assertEquals("library", saved.sources)
        pages.accept(scope, 41, detail(4, 2, 8))
        assertFalse(page.current(saved))
        assertNull(page.state.value.rows)
        val beforeRepeat = page.captureMode()
        pages.accept(scope, 41, detail(4, 2, 8, 2))
        assertFalse(beforeRepeat())
        pages.accept(scope, 41, null)
        assertNull(pages.queue(scope, "occurrence", page.token, listOf(TrackId(9))))
        assertEquals(2, f.server.requestCount)
        Unit
    } }

    @Test fun streamsOnlyPageDistinguishesMissingCatalogFromTransportFailure() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val page = ContextRadio(account.capture()!!, RadioSourceKey(playlistId = 41), SoundQApi(account, f.client))
        fun missing(code: String) = MockResponse.Builder().code(404).addHeader("Content-Type", "application/json")
            .addHeader("Cache-Control", "private, no-store").body("""{"code":"$code"}""").build()
        f.server.enqueue(missing("CATALOG_NOT_PUBLISHED"))
        val empty = checkNotNull(page.load(page.restrict("catalog"), emptySet()) { true })
        assertFalse(empty.failed)
        assertTrue(empty.rows!!.isEmpty())
        page.change(empty)
        f.server.enqueue(missing("NOT_FOUND"))
        assertTrue(checkNotNull(page.load(page.state.value, emptySet()) { true }).failed)
        assertEquals(2, f.server.requestCount)
        Unit
    } }

    @Test fun playbackCanRetryATransientPreviewFailureButNotAGenuineEmptyReply() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        val page = ContextRadio(account.capture()!!, RadioSourceKey(playlistId = 41), SoundQApi(account, f.client))
        f.server.enqueue(MockResponse.Builder().code(503).build())
        val failed = checkNotNull(page.load(page.state.value, emptySet()) { true })
        assertTrue(failed.failed)
        assertSame(failed, page.load(failed, emptySet()) { true })
        assertEquals(1, f.server.requestCount)
        f.server.enqueue(response(""))
        val available = checkNotNull(page.load(page.continuation(), emptySet()) { true })
        assertFalse(available.failed)
        assertTrue(available.rows!!.isEmpty())
        assertSame(available, page.load(page.continuation(), emptySet()) { true })
        assertEquals(2, f.server.requestCount)
    } }

    @Test fun malformedStreamInvalidatesEntirePage() = HttpsFixture().use { f ->
        val account = session(f)
        val api = SoundQApi(account, f.client)
        for (bad in listOf(stream.replace("sourceId", "url"), stream.replace("sourceId", "trackId"),
            stream.replace(mbid, mbid.uppercase()), "$stream,$stream", stream.replace("new_release", "other"),
            stream.replace("false", "false,\"trackId\":2"), stream.replace("false", "false,\"url\":\"test\""))) {
            f.server.enqueue(response("${track(8)},$bad"))
            assertEquals(SafeFailure.Reason.InvalidResponse, assertThrows(SafeFailure::class.java) {
                api.contextRadio(account.capture()!!, RadioSourceKey(library = true), emptyList(), emptyList(),
                    SongRadioMode.Playlist, "all") { true }
            }.reason)
        }
    }

    @Test fun heldLibraryPageCannotPublishAfterModeChangeOptOutOrAccountReplacement() = HttpsFixture().use { f -> runBlocking {
        val account = session(f)
        repeat(3) { case ->
            val page = ContextRadio(account.capture()!!, RadioSourceKey(library = true, seeds = listOf(TrackId(4)), variation = 123),
                SoundQApi(account, f.client))
            val release = CountDownLatch(1)
            val enabled = java.util.concurrent.atomic.AtomicBoolean(true)
            f.server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    check(release.await(5, SECONDS))
                    return response(track(8))
                }
            }
            val held = async(Dispatchers.Default) { page.load(page.state.value, emptySet(), valid = enabled::get) }
            try {
                assertEquals("""{"context":"library","mode":"playlist","sources":"all","seedTrackIds":[4],"excludeTrackIds":[],"variation":123,"limit":5}""",
                    f.server.takeRequest(3, SECONDS)!!.body!!.utf8())
                when (case) {
                    0 -> page.change(page.state.value, SongRadioMode.Mix)
                    1 -> enabled.set(false)
                    else -> check(account.accept(account.beginIntent(), SecretTokens("next", "refresh", "owner")))
                }
            } finally { release.countDown() }
            assertNull(held.await())
            assertNull(page.state.value.rows)
        }
    } }
}
