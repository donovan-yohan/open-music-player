package com.soundq.android.data

import com.soundq.android.data.playalong.*
import com.soundq.android.playback.*
import kotlinx.coroutines.*
import kotlinx.serialization.json.*
import mockwebserver3.*
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.TimeUnit.SECONDS
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicReference

class PlayAlongTest {
    private val revision = "ab".repeat(32)
    private val lyricsRevision = "12".repeat(32)
    private val track = TrackId(7)

    @Test fun exactAdmittedRevisionTravelsThroughAuthenticatedGetAndExplicitPost() {
        HttpsFixture().use { f ->
            val session = AccountSession(f.endpoint, MemoryStore())
            assertTrue(session.accept(session.beginIntent(), SecretTokens("a", "r", "fixture")))
            val scope = checkNotNull(session.capture())
            val api = SoundQApi(session, f.client)
            f.reply("""{"urls":[{"trackId":7,"url":"https://media.invalid/encoded","expiresAt":"2030-01-01T00:00:00Z","sourceRevision":"$revision"}]}""")
            val descriptor = api.descriptor(scope, track)
            assertEquals(revision, descriptor.sourceRevision)
            assertEquals("/api/v1/playback/urls", f.server.takeRequest(2, SECONDS)?.url?.encodedPath)
            f.noStore(response())
            val read = api.playAlong(scope, track, revision, resolveLyrics = true) { true }
            assertEquals(lyricsRevision, read.lyricsRevision)
            assertTrue(read.lyrics is LyricLane.Ready)
            val get = checkNotNull(f.server.takeRequest(2, SECONDS))
            assertEquals("Bearer a", get.headers["Authorization"])
            assertEquals("GET", get.method)
            assertEquals("/api/v1/tracks/7/play-along", get.url.encodedPath)
            assertEquals("resolve", get.url.queryParameter("lyrics"))
            assertEquals(revision, get.url.queryParameter("source_revision"))
            f.noStore("""{"status":"pending"}""", 202)
            assertEquals(ChordLane.Pending, api.requestPlayAlongChords(scope, track, revision) { true })
            val post = checkNotNull(f.server.takeRequest(2, SECONDS))
            assertEquals("Bearer a", post.headers["Authorization"])
            assertEquals("POST", post.method)
            assertEquals("/api/v1/tracks/7/play-along/chords", post.url.encodedPath)
            assertEquals("""{"source_revision":"$revision"}""", post.body?.utf8())
        }
    }

    @Test fun malformedLaneDoesNotContaminateItsValidSiblingAndTimingIsBounded() {
        val valid = response().replace("\"chords\":{\"status\":\"not_requested\"}", "\"chords\":$chart")
        fun parsed(raw: String) = PlayAlongJson.read(Json.parseToJsonElement(raw).jsonObject, track, revision)
        val ready = parsed(valid)
        assertTrue(ready.lyrics is LyricLane.Ready)
        assertTrue(ready.chords is ChordLane.Ready)
        val badLyrics = parsed(valid.replace("\"start_ms\":4000,\"end_ms\":6800", "\"start_ms\":\"4000\",\"end_ms\":6800"))
        assertEquals(LyricLane.State.Invalid, badLyrics.lyrics)
        assertTrue(badLyrics.chords is ChordLane.Ready)
        val badChord = parsed(valid.replace("\"symbol\":\"D\"", "\"symbol\":\"Anything\""))
        assertEquals(ChordLane.State.Invalid, badChord.chords)
        assertTrue(badChord.lyrics is LyricLane.Ready)
        assertEquals(LyricLane.State.Invalid, parsed(valid.replace("\"lyric_revision\":\"$lyricsRevision\",", "")).lyrics)
        assertTrue((runCatching { parsed(valid.replace(revision, "9".repeat(64))) }.exceptionOrNull() as PlayAlongRefusal).retiredSource)
    }

    @Test fun pendingPollRetainsReadyLyricsOnlyForMatchingLyricRevision() {
        val ready = PlayAlongJson.read(Json.parseToJsonElement(response()).jsonObject, track, revision).lyrics
        fun passive(hash: String?) = PlayAlongDocument(hash, LyricLane.State.NotRequested, ChordLane.Pending)
        assertSame(ready, retainLyrics(ready, passive(lyricsRevision)))
        assertEquals(LyricLane.State.Retryable, retainLyrics(ready, passive("0".repeat(64))))
        assertEquals(LyricLane.State.Retryable, retainLyrics(ready, passive(null)))
        assertEquals(LyricLane.State.Unavailable, retainLyrics(ready, passive(lyricsRevision).copy(lyrics = LyricLane.State.Unavailable)))
        assertEquals(LyricLane.State.Retryable, retainLyrics(LyricLane.State.Unavailable, passive(lyricsRevision)))
    }

    @Test fun heldResolveCannotPublishAfterPassiveLyricRetirement() = runBlocking {
        verifyHeldResolve(retired = true)
    }

    @Test fun heldResolvePublishesAfterPassiveReadOfSameRevision() = runBlocking {
        verifyHeldResolve(retired = false)
    }

    @Test fun heldResolveStillPublishesAfterRepeatBoundaryAdvances() = runBlocking {
        verifyHeldResolve(retired = false, repeat = true)
    }

    private suspend fun CoroutineScope.verifyHeldResolve(retired: Boolean, repeat: Boolean = false) {
        HttpsFixture().use { f ->
            val session = AccountSession(f.endpoint, MemoryStore())
            assertTrue(session.accept(session.beginIntent(), SecretTokens("a", "r", "fixture")))
            val account = checkNotNull(session.capture())
            val projection = PlaybackProjection(connection = PlaybackProjection.Connection.Connected, accountEpoch = account.epoch,
                selectedOccurrence = "a", selectionIncarnation = 4, sourceQueueIncarnation = "queue", arrangementService = "service", sessionIdentity = "session",
                playAlongSource = SelectedPlayAlongSource("a", 7, account.epoch, 8, 0, revision),
                queue = listOf(QueueOccurrence("a", 7, "Song", "Ensemble", false, 12000, ref = PlaybackRef.Server(f.endpoint.identity, account.accountId, 7))))
            val owner = checkNotNull(PlayAlongOwner.capture(account, projection))
            val reached = CountDownLatch(1)
            val release = CountDownLatch(1)
            val observedRevision = if (retired) "23".repeat(32) else lyricsRevision
            val observedStatus = if (retired) "unavailable" else "not_requested"
            val passive = """{"track_id":7,"source_revision":"$revision","lyric_revision":"$observedRevision","duration_ms":12000,"lyrics":{"status":"$observedStatus"},"chords":$chart}"""
            f.server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    if (request.headers["Authorization"] != "Bearer a") return MockResponse.Builder().code(401).build()
                    val resolve = request.url.queryParameter("lyrics") == "resolve"
                    if (resolve) {
                        reached.countDown()
                        check(release.await(8, SECONDS))
                    }
                    return MockResponse.Builder().addHeader("Cache-Control", "private,no-store")
                        .addHeader("Content-Type", "application/json").body(if (resolve) response() else passive).build()
                }
            }
            val latest = AtomicReference(projection)
            val visit = PlayAlongVisit(account, owner, latest::get, SoundQApi(session, f.client), this)
            try {
                visit.start()
                val pending = coroutineContext[Job]!!.children.toList()
                assertTrue(withContext(Dispatchers.IO) { reached.await(4, SECONDS) })
                withTimeout(5000) { while (visit.state.value.chords !is ChordLane.Ready) yield() }
                val acceptedChart = visit.state.value.chords
                if (repeat) {
                    latest.set(projection.copy(playAlongSource = projection.playAlongSource?.copy(boundary = 1)))
                    assertFalse("pre-repeat seek owner must still retire", owner.matches(latest.get()))
                }
                release.countDown()
                withTimeout(5000) { pending.joinAll() }
                if (retired) assertEquals(LyricLane.State.Unavailable, visit.state.value.lyrics)
                else assertEquals(lyricsRevision, (visit.state.value.lyrics as? LyricLane.Ready)?.revision)
                assertSame(acceptedChart, visit.state.value.chords)
                assertEquals(2, f.server.requestCount)
            } finally { release.countDown(); visit.close() }
        }
    }

    @Test fun sameSourceCursorProjectsExclusiveBoundariesAndNeverHoldsAcrossSilence() {
        val root = Json.parseToJsonElement(response()).jsonObject.toMutableMap()
        root["chords"] = Json.parseToJsonElement(chart)
        val doc = PlayAlongJson.read(JsonObject(root), track, revision)
        val chords = doc.chords as ChordLane.Ready
        val lines = (doc.lyrics as LyricLane.Ready).lines
        assertEquals(ChordNowNext("C", "D"), chords.at(3999))
        assertEquals(ChordNowNext(null, "D"), chords.at(4000))
        assertEquals(ChordNowNext(null, "D"), chords.at(5500))
        assertEquals(ChordNowNext("D", null), chords.at(7000))
        assertEquals(ChordNowNext(null, null), chords.at(12000))
        assertEquals(-1, activeLyric(lines, 1999))
        assertEquals(0, activeLyric(lines, 2000))
        assertEquals(-1, activeLyric(lines, 7000))
    }

    @Test fun heldAuthenticatedReadCannotPublishOrDispatchFromRetiredSelectionEvenOnSameOccurrence() = runBlocking {
        HttpsFixture().use { f ->
            val session = AccountSession(f.endpoint, MemoryStore())
            assertTrue(session.accept(session.beginIntent(), SecretTokens("a", "r", "fixture")))
            val account = checkNotNull(session.capture())
            val p = PlaybackProjection(connection = PlaybackProjection.Connection.Connected, accountEpoch = account.epoch,
                selectedOccurrence = "a", selectionIncarnation = 4, sourceQueueIncarnation = "queue", arrangementService = "service", sessionIdentity = "session",
                playAlongSource = SelectedPlayAlongSource("a", 7, account.epoch, 8, 0, revision),
                queue = listOf(QueueOccurrence("a", 7, "Song", "Ensemble", false, 12000, ref = PlaybackRef.Server(f.endpoint.identity, account.accountId, 7))))
            val latest = AtomicReference(p)
            assertNull(PlayAlongOwner.capture(account, p.copy(playAlongSource = null)))
            assertNull(PlayAlongOwner.capture(account, p.copy(localOnly = true)))
            assertNull(PlayAlongOwner.capture(account, p.copy(source = PlaybackSource.Arrangement)))
            val owner = checkNotNull(PlayAlongOwner.capture(account, p))
            assertTrue(owner.matches(p.copy(positionMs = 6234, isPlaying = false)))
            assertFalse(owner.matches(p.copy(arrangementService = "other")))
            assertFalse(owner.matches(p.copy(playAlongSource = p.playAlongSource?.copy(assignment = 9))))
            val reached = CountDownLatch(2)
            val release = CountDownLatch(1)
            f.server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    if (request.headers["Authorization"] != "Bearer a") return MockResponse.Builder().code(401).build()
                    reached.countDown()
                    check(release.await(5, SECONDS))
                    val body = if (request.url.queryParameter("lyrics") == "resolve") response() else
                        """{"track_id":7,"source_revision":"$revision","lyric_revision":"$lyricsRevision","duration_ms":12000,"lyrics":{"status":"not_requested"},"chords":{"status":"not_requested"}}"""
                    return MockResponse.Builder().addHeader("Cache-Control", "private,no-store")
                        .addHeader("Content-Type", "application/json").body(body).build()
                }
            }
            val api = SoundQApi(session, f.client)
            val visit = PlayAlongVisit(account, owner, latest::get, api, this)
            try {
                visit.start()
                assertTrue(withContext(Dispatchers.IO) { reached.await(4, SECONDS) })
                latest.set(p.copy(selectedOccurrence = "b", selectionIncarnation = 5))
                latest.set(p.copy(selectionIncarnation = 6))
                val held = coroutineContext[Job]!!.children.toList()
                release.countDown()
                withTimeout(5000) { held.joinAll() }
                assertEquals(PlayAlongState(), visit.state.value)
                assertFalse(visit.current())
                assertTrue(runCatching { api.requestPlayAlongChords(account, track, revision, visit::current) }.exceptionOrNull() is SafeFailure)
                assertEquals(2, f.server.requestCount)
                val fresh = checkNotNull(PlayAlongOwner.capture(account, latest.get()))
                val successor = PlayAlongVisit(account, fresh, latest::get, api, this)
                try {
                    successor.start()
                    withTimeout(5000) { while (successor.state.value.lyrics !is LyricLane.Ready) yield() }
                    assertTrue(successor.current())
                    val accepted = latest.get()
                    val source = checkNotNull(accepted.playAlongSource)
                    latest.set(accepted.copy(playAlongSource = source.copy(assignment = source.assignment + 1)))
                    assertFalse("same occurrence is not the same native assignment", successor.current())
                    latest.set(accepted.copy(playAlongSource = source.copy(revision = "45".repeat(32))))
                    assertFalse("same assignment is not the same admitted source revision", successor.current())
                    latest.set(accepted)
                    assertTrue(successor.current())
                    session.retire()
                    assertFalse(successor.current())
                } finally { successor.close() }
            } finally { release.countDown(); visit.close() }
        }
    }

    @Test fun busyGenerationNeverReplaysPostAndSourceChangeFailsClosed() {
        HttpsFixture().use { f ->
            val session = AccountSession(f.endpoint, MemoryStore())
            assertTrue(session.accept(session.beginIntent(), SecretTokens("a", "r", "fixture")))
            val api = SoundQApi(session, f.client)
            val account = checkNotNull(session.capture())
            f.server.enqueue(MockResponse.Builder().code(503).addHeader("Retry-After", "3")
                .addHeader("Content-Type", "application/json").body("""{"code":"CHORD_WORKER_BUSY"}""").build())
            assertEquals(ChordLane.Busy(3), api.requestPlayAlongChords(account, track, revision) { true })
            f.server.enqueue(MockResponse.Builder().code(503).addHeader("Retry-After", "0")
                .addHeader("Content-Type", "application/json").body("""{"code":"CHORD_WORKER_BUSY"}""").build())
            assertTrue(runCatching { api.requestPlayAlongChords(account, track, revision) { true } }.exceptionOrNull() is SafeFailure)
            assertEquals(2, f.server.requestCount)
            f.noStore("""{"code":"SOURCE_CHANGED","message":"not displayed"}""", 409)
            assertTrue((runCatching { api.requestPlayAlongChords(account, track, revision) { true } }.exceptionOrNull() as PlayAlongRefusal).retiredSource)
            assertEquals(3, f.server.requestCount)
        }
    }

    private val chart = """{"status":"ready","chart":{"analyzer":"chordino","analyzer_version":"fixture-v1","duration_ms":12000,"segments":[{"start_ms":0,"end_ms":4000,"symbol":"C"},{"start_ms":5000,"end_ms":6000,"symbol":"N"},{"start_ms":6900,"end_ms":11000,"symbol":"D"}]}}"""

    private fun HttpsFixture.noStore(body: String, code: Int = 200) {
        server.enqueue(MockResponse.Builder().code(code).addHeader("Content-Type", "application/json")
            .addHeader("Cache-Control", "private, no-store").body(body).build())
    }

    private fun response() = """{"track_id":7,"source_revision":"$revision","lyric_revision":"$lyricsRevision","duration_ms":12000,"lyrics":{"status":"ready","cues":{"provider":"amll","provider_id":"7","match":"isrc","timing":"word","lines":[{"start_ms":2000,"end_ms":7000,"text":"Sing now","words":[{"start_ms":2000,"end_ms":4000,"text":"Sing"},{"start_ms":4000,"end_ms":6800,"text":" now"}]}]}},"chords":{"status":"not_requested"}}"""
}
