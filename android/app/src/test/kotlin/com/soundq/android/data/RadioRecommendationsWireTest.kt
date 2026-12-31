package com.soundq.android.data

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit.SECONDS
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.RecordedRequest
import org.junit.Assert.*
import org.junit.Test

class RadioRecommendationsWireTest {
    private fun SoundQApi.radioRecommendations(
        scope: AccountScope,
        seedTrackIds: List<TrackId>,
        excludeTrackIds: List<TrackId>,
        limit: Int = 5,
        mode: SongRadioMode? = null,
        valid: () -> Boolean,
    ): List<RadioRecommendation> {
        return contextRadio(scope, RadioSourceKey(seeds = seedTrackIds.toList()), excludeTrackIds.toList(),
            emptyList(), mode ?: SongRadioMode.Playlist, "library", limit, valid = valid).map { it as RadioRecommendation }
    }

    private fun SoundQApi.songRadio(scope: AccountScope, query: SongRadioQuery, mode: SongRadioMode,
        valid: () -> Boolean) = contextRadio(scope, RadioSourceKey(seeds = query.seeds), query.excluded.take(128),
            emptyList(), mode, "library", valid = valid).outside(query.excluded, emptySet())

    private val seeds = listOf(TrackId(1), TrackId(2), TrackId(12))
    private val exclusions = listOf(TrackId(7))
    private val empty = """{"algorithmVersion":"context-radio-v3","recommendations":[]}"""
    private val capturedResponse get() = capture("response").replace("owned-radio-v1", "context-radio-v3")

    private fun capture(part: String) = checkNotNull(javaClass.getResourceAsStream("/radio/backend-radio-wire-$part.json"))
        .use { it.readBytes().decodeToString(throwOnInvalidSequence = true) }

    private fun account(fixture: HttpsFixture) = AccountSession(fixture.endpoint, MemoryStore()).apply {
        check(accept(beginIntent(), SecretTokens("radio-fixture", "radio-refresh", "owner")))
    }

    private fun response(body: String, status: Int = 200) = MockResponse.Builder().code(status)
        .addHeader("Content-Type", "application/json").addHeader("Cache-Control", "private, no-store").body(body)

    @Test fun capturedProducerResponseDecodesInWireRankOrderAndRequestMatchesExactProducerBody() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        fixture.server.enqueue(response(capturedResponse).build())

        val rows = api.radioRecommendations(session.capture()!!, seeds, exclusions, limit = 3) { true }

        val request = checkNotNull(fixture.server.takeRequest(2, SECONDS))
        assertEquals("POST", request.method)
        assertEquals("/api/v1/radio/recommendations", request.target)
        assertEquals("Bearer radio-fixture", request.headers["Authorization"])
        // The retained capture file ends in LF; the client sends compact JSON without that whitespace.
        assertEquals("""{"context":"song","mode":"playlist","sources":"library",""" + capture("request").trim().drop(1), request.body!!.utf8())
        assertEquals(1, fixture.server.requestCount)
        assertEquals(listOf(
            RadioRecommendation(Track(TrackId(3), "Ranked close", "Other Artist", durationMs = 180001), RadioReason.HarmonicTempo),
            RadioRecommendation(Track(TrackId(4), "Corrected fallback", "Displayed alias", durationMs = 180002), RadioReason.SameArtist),
            RadioRecommendation(Track(TrackId(5), "Earlier context fallback", "Previous Artist", durationMs = 180003), RadioReason.SameArtist),
        ), rows)
    }

    @Test fun responseOrderWinsEvenWhenTrackIdsAreNotAscending() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        val body = capturedResponse.replace("\"id\":3", "\"id\":13")
        fixture.server.enqueue(response(body).build())
        assertEquals(listOf(13L, 4L, 5L), api.radioRecommendations(session.capture()!!, seeds, exclusions) { true }
            .map { it.track.id.value })
    }

    @Test fun emptySuccessIsDistinctFromOldServerOutageAndAuthRefusalWithoutReplay() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        val scope = session.capture()!!
        fixture.server.enqueue(response(empty).build())
        assertTrue(api.radioRecommendations(scope, seeds, exclusions) { true }.isEmpty())
        fixture.server.enqueue(MockResponse.Builder().code(404).body("404 page not found\n").build())
        fixture.server.enqueue(response("""{"code":"RADIO_UNAVAILABLE","message":"private error"}""", 503).addHeader("Retry-After", "0").build())
        fixture.server.enqueue(response("""{"code":"UNAUTHORIZED"}""", 401).build())
        for (reason in listOf(SafeFailure.Reason.ServiceUnavailable, SafeFailure.Reason.ServiceUnavailable, SafeFailure.Reason.Refused)) {
            assertEquals(reason, assertThrows(SafeFailure::class.java) {
                api.radioRecommendations(scope, seeds, exclusions) { true }
            }.reason)
        }
        assertEquals(4, fixture.server.requestCount)
        repeat(4) { assertEquals("/api/v1/radio/recommendations", fixture.server.takeRequest(2, SECONDS)?.target) }
    }

    @Test fun malformedOrIneligibleCandidateRejectsTheWholeResponseAndNeverReturnsAPrefix() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        val scope = session.capture()!!
        val raw = capturedResponse
        val invalidNumbers = listOf("0", "-1", "\"6\"", "6.0", "6e0", "9223372036854775808", "null", "true")
        val cases = invalidNumbers.map { raw.replace("\"id\":5", "\"id\":$it") } +
            invalidNumbers.map { raw.replace("\"durationMs\":180003", "\"durationMs\":$it") } + listOf(
                raw.replace("context-radio-v3", "owned-radio-v2"), raw.replace("same_artist", "shuffle"),
                raw.replace("\"id\":5", "\"id\":3"), // duplicate result
                raw.replace("\"id\":5", "\"id\":12"), // submitted seed
                raw.replace("\"id\":5", "\"id\":7"), // submitted exclusion
                raw.replace("\"title\":\"Earlier context fallback\",", ""),
                raw.replace("\"durationMs\":180003", "\"duration_ms\":180003"),
                raw.replace("\"durationMs\":180003", "\"durationMs\":180003,\"url\":\"https://fixture.invalid/audio\""),
                raw.replace("\"artist\":\"Previous Artist\"", "\"artist\":null"),
                "", "{}", "not json", empty + "{}",
            )
        for (body in cases) {
            fixture.server.enqueue(response(body).build())
            assertEquals(body, SafeFailure.Reason.InvalidResponse, assertThrows(SafeFailure::class.java) {
                api.radioRecommendations(scope, seeds, exclusions, limit = 3) { true }
            }.reason)
        }
        fixture.server.enqueue(response(raw).build())
        assertEquals(SafeFailure.Reason.InvalidResponse, assertThrows(SafeFailure::class.java) {
            api.radioRecommendations(scope, seeds, exclusions, limit = 2) { true }
        }.reason)
        assertEquals(cases.size + 1, fixture.server.requestCount)
    }

    @Test fun successRequiresExactStatusAndPrivateJsonContract() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        val scope = session.capture()!!
        val malformedUtf8 = response(empty).body(okio.Buffer().writeUtf8(empty.dropLast(1)).writeByte(0xff)).build()
        for (reply in listOf(response(empty, 201).build(), response(empty).removeHeader("Content-Type").build(),
            response(empty).removeHeader("Cache-Control").build(), malformedUtf8)) {
            fixture.server.enqueue(reply)
            assertEquals(SafeFailure.Reason.InvalidResponse, assertThrows(SafeFailure::class.java) {
                api.radioRecommendations(scope, seeds, exclusions) { true }
            }.reason)
        }
    }

    @Test fun signed64BitIdsAndDurationAreNotCoercedAndOptionalDisplayFieldsMayBeAbsent() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        val duration = Long.MAX_VALUE
        fixture.server.enqueue(response("""{"algorithmVersion":"context-radio-v3","recommendations":[{"track":{"id":${Long.MAX_VALUE},"title":"Integer exact","durationMs":$duration},"reason":"same_artist"}]}""").build())
        val row = api.radioRecommendations(session.capture()!!, seeds, emptyList(), limit = 1) { true }.single()
        assertEquals(Track(TrackId(Long.MAX_VALUE), "Integer exact", durationMs = duration), row.track)
    }

    @Test fun invalidRequestBoundsOrRetiredCallerEmitNoWire() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        val scope = session.capture()!!
        for (s in listOf(emptyList(), List(9) { TrackId(1) })) {
            assertThrows(IllegalArgumentException::class.java) { api.radioRecommendations(scope, s, exclusions) { true } }
        }
        assertThrows(IllegalArgumentException::class.java) { api.radioRecommendations(scope, seeds, List(129) { TrackId(7) }) { true } }
        for (limit in listOf(0, 11)) {
            assertThrows(IllegalArgumentException::class.java) { api.radioRecommendations(scope, seeds, exclusions, limit) { true } }
        }
        assertEquals(SafeFailure.Reason.Retired, assertThrows(SafeFailure::class.java) {
            api.radioRecommendations(scope, seeds, exclusions) { false }
        }.reason)
        assertEquals(0, fixture.server.requestCount)
    }

    @Test fun modesUseOwnedMetadataAndKeepLocalExclusionsBeyondWireWindow() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        val scope = session.capture()!!
        val query = SongRadioQuery(listOf(TrackId(1)) + (1L..129).map(::TrackId), listOf(TrackId(130)))
        val row = """{"track":{"id":131,"title":"Night","artist":"Bay","album":"Tide","durationMs":5000},"reason":"similar_vibe"}"""
        val hidden = row.replace("131", "130")
        fixture.server.enqueue(response("""{"algorithmVersion":"context-radio-v3","recommendations":[$hidden,$row]}""").build())
        val suggestion = api.songRadio(scope, query, SongRadioMode.Playlist) { true }.single()
        assertEquals(RadioRecommendation(Track(TrackId(131), "Night", "Bay", "Tide", 5000), RadioReason.SimilarVibe), suggestion)
        val request = fixture.server.takeRequest(2, SECONDS)!!
        assertEquals("POST", request.method)
        assertEquals("/api/v1/radio/recommendations", request.target)
        assertEquals("Bearer radio-fixture", request.headers["Authorization"])
        val ids = (1..128).joinToString(",")
        assertEquals("""{"context":"song","mode":"playlist","sources":"library","seedTrackIds":[1,2,3,4,5,6,7,8],"excludeTrackIds":[$ids],"limit":5}""", request.body!!.utf8())
        val mix = row.replace("\"similar_vibe\"", "\"close_tempo\",\"bpm\":122.5")
        fixture.server.enqueue(response("""{"algorithmVersion":"context-radio-v3","recommendations":[$mix]}""").build())
        assertEquals((suggestion as RadioRecommendation).copy(reason = RadioReason.CloseTempo, bpm = 122.5), api.songRadio(scope, query, SongRadioMode.Mix) { true }.single())
        assertTrue(fixture.server.takeRequest(2, SECONDS)!!.body!!.utf8().contains("\"mode\":\"mix\""))
    }

    @Test fun modeVersionReasonAndTempoCannotCrossContracts() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        val scope = session.capture()!!
        val query = SongRadioQuery(seeds)
        val row = """{"track":{"id":7,"title":"Song","durationMs":20000},"reason":"close_tempo","bpm":128}"""
        fun body(row: String) = """{"algorithmVersion":"context-radio-v3","recommendations":[$row]}"""
        val invalid = listOf(empty.replace("context-radio-v3", "owned-radio-v1"), body(row).replace("context-radio-v3", "owned-radio-playlist-v2"), body("$row,$row"),
            body(row.replace("close_tempo", "unknown_reason")), body(row.replace("Song", " ")),
            body(row.replace(",\"bpm\":128", "")), body(row.replace("7,", "1,"))) +
            listOf("29.99", "300.1", "null", "\"128\"", "1e999").map { body(row.replace("128", it)) }
        for (reply in invalid) {
            fixture.server.enqueue(response(reply).build())
            assertEquals(SafeFailure.Reason.InvalidResponse, assertThrows(SafeFailure::class.java) {
                api.songRadio(scope, query, SongRadioMode.Mix) { true }
            }.reason)
        }
        fixture.server.enqueue(response(capturedResponse.replace("same_artist", "unknown_reason")).build())
        assertEquals(SafeFailure.Reason.InvalidResponse, assertThrows(SafeFailure::class.java) {
            api.radioRecommendations(scope, seeds, exclusions) { true }
        }.reason)
    }

    @Test fun heldReplyCannotEscapeCallerRetirementOrSameAccountReplacement() = HttpsFixture().use { fixture ->
        val session = account(fixture)
        val api = SoundQApi(session, fixture.client)
        val callerIsValid = java.util.concurrent.atomic.AtomicBoolean(true)
        val executor = Executors.newSingleThreadExecutor()
        try {
            for (songRadio in listOf(false, true)) for (replaceAccount in listOf(false, true)) {
                val scope = session.capture()!!
                val entered = CountDownLatch(1)
                val release = CountDownLatch(1)
                fixture.server.dispatcher = object : Dispatcher() {
                    override fun dispatch(request: RecordedRequest): MockResponse {
                        entered.countDown()
                        check(release.await(5, SECONDS))
                        return response(if (songRadio) empty else capturedResponse).build()
                    }
                }
                val result = executor.submit<SafeFailure.Reason> {
                    assertThrows(SafeFailure::class.java) {
                        if (songRadio) api.songRadio(scope, SongRadioQuery(seeds), SongRadioMode.Mix, callerIsValid::get)
                        else api.radioRecommendations(scope, seeds, exclusions, limit = 3, valid = callerIsValid::get)
                    }.reason
                }
                try {
                    assertTrue(entered.await(3, SECONDS))
                    if (replaceAccount) check(session.accept(session.beginIntent(), SecretTokens("new", "new-refresh", "owner")))
                    else callerIsValid.set(false)
                } finally { release.countDown() }
                assertEquals(SafeFailure.Reason.Retired, result.get(3, SECONDS))
                callerIsValid.set(true)
            }
        } finally { executor.shutdownNow() }
        assertEquals(4, fixture.server.requestCount)
    }
}
