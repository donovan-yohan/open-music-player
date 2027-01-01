package com.soundq.android.data

import com.soundq.android.data.catalog.*
import com.soundq.android.data.discovery.*
import com.soundq.android.data.playlists.*
import kotlinx.serialization.json.*
import mockwebserver3.*
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.*

internal const val SONG = "aeb44444-dcdc-4123-8234-100000000001"
internal const val GROUP = "aeb44444-dcdc-4123-8234-100000000002"
internal const val CREDIT = "aeb44444-dcdc-4123-8234-100000000003"
internal const val COPY = "bbbb2222-acef-4242-8123-200000000001"
internal const val SECOND = "bbbb2222-acef-4242-8123-200000000002"
internal const val ENTRY = """{"kind":"song","mbid":"$SONG","title":"Beacon","artist":"Ária","version":"Live","sourceId":"$COPY","canSave":true,"reason":"Same artist"}"""
internal const val ALBUM = """{"kind":"album","mbid":"$GROUP","title":"Beacon Hill","artist":"Ária","releaseDate":"2026-01","canSave":false}"""
internal const val ARTIST = """{"kind":"artist","mbid":"$CREDIT","title":"Ária","canSave":false}"""
internal const val SOURCE = """{"sourceId":"$COPY","provider":"catalog","match":"authorized","canSave":true}"""
internal const val LINK = """{"sourceId":"$SECOND","provider":"soundcloud","match":"candidate","url":"https://soundcloud.com/synthetic/beacon","canSave":false}"""
internal fun catalogPage(rows: String, more: Boolean = false, sequence: Int = 22) =
    """{"sequence":$sequence,"asOf":"2026-01-02T00:00:00Z","results":[$rows],"hasMore":$more,"offersEnabled":true}"""
internal fun catalogSources(rows: String = SOURCE, song: String = ENTRY) = """{"recording":$song,"sources":[$rows],"partial":false}"""
internal fun catalogJSON(body: String) = MockResponse.Builder().addHeader("Content-Type", "application/json").body(body).build()
// MPEG-1 Layer III stereo frames with empty side information; 1,152 silent samples per frame.
internal fun silentMp3(packets: Int = 4) = ByteArray(417 * packets).apply {
    repeat(packets) { frame -> byteArrayOf(-1, -5, -112, 0).copyInto(this, frame * 417) }
}
internal fun catalogAudio(song: String = SONG, source: String = COPY, packets: Int = 4) = MockResponse.Builder()
    .addHeader("Content-Type", "audio/mpeg").addHeader("Cache-Control", "private, no-store")
    .addHeader("X-SoundQ-Preview-Sample-Rate", 44100).addHeader("X-SoundQ-Preview-Frames", 1152 * packets)
    .addHeader("X-SoundQ-Preview-Length", "full").addHeader("X-SoundQ-Recording-Id", song)
    .addHeader("X-SoundQ-Source-Id", source).body(okio.Buffer().write(silentMp3(packets)))
internal fun HttpsFixture.catalogApi() = SoundQApi(AccountSession(endpoint, MemoryStore()).apply {
    check(accept(beginIntent(), SecretTokens("fixture", "refresh", "catalog-test")))
}, client)
internal fun catalogSong(entry: String = ENTRY) = MusicCatalogJson.page(Json.parseToJsonElement(catalogPage(entry)).jsonObject,
    DiscoveryResultType.Song, 0, 20).results.single()

internal fun withHidden(base: String, id: String = SECOND, rejection: String = CREDIT) =
    base.dropLast(1) + ""","hiddenSources":[{"sourceId":"$id","rejectionId":"$rejection","label":"SoundCloud · synthetic/beacon"}]}"""

class MusicCatalogTest {
    @Test fun hiddenCopiesCannotBePlayableAndUploadLabelsAreNotSongMetadata() {
        fun parse(json: String) = MusicCatalogJson.sources(Json.parseToJsonElement(json).jsonObject, RecordingMbid(SONG))
        val visible = catalogSources()
        val hidden = withHidden(visible)
        parse(hidden)
        for (bad in listOf(withHidden(visible, COPY), withHidden(visible, rejection = "not-an-id"),
            withHidden(catalogSources(""), COPY), hidden.replace("synthetic/beacon", "x".repeat(193)),
            hidden.replace("SoundCloud · synthetic/beacon", " "), hidden.replace("hiddenSources\":[", "hiddenSources\":[null,"),
            visible.replace("authorized", "authorized\",\"uploader\":\"u"),
            catalogSources(LINK.replace("candidate", "candidate\",\"uploadTitle\":\"${"音".repeat(257)}")))) {
            assertThrows(SafeFailure::class.java) { parse(bad) }
        }
    }

    @Test fun scopesAndCopiesAreExactAndExternalLookupsAreExplicit() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val recording = RecordingMbid(SONG)
        f.server.enqueue(catalogJSON(catalogPage("$ARTIST,$ALBUM,$ENTRY,$ENTRY")))
        val page = api.music.search(scope, "aria & beacon", DiscoveryResultType.All) { true }
        assertEquals(listOf(CREDIT, GROUP, SONG), page.results.map { it.mbid })
        assertEquals("Live", page.results.last().version)
        assertTrue(page.offersEnabled)
        assertEquals("2026-01-02T00:00:00Z", page.asOf.toString())
        f.server.enqueue(catalogJSON(catalogPage(ENTRY)))
        api.music.search(scope, "", DiscoveryResultType.Song, within = page.results.first()) { true }
        f.server.enqueue(catalogJSON(catalogPage(ENTRY)))
        api.music.search(scope, "", DiscoveryResultType.Song, within = page.results[1]) { true }
        assertEquals(3, f.server.requestCount)
        f.server.enqueue(catalogJSON(catalogSources()))
        assertEquals(CatalogMatch.Authorized, api.music.sources(scope, recording) { true }.sources.single().match)
        f.server.enqueue(catalogJSON(catalogSources("$SOURCE,$LINK")))
        val found = api.music.sources(scope, recording, providers = true) { true }
        assertEquals("https://soundcloud.com/synthetic/beacon", found.sources.last().link?.url)
        assertFalse(found.sources.last().canSave)
        f.server.enqueue(catalogJSON("""{"mbid":"$SONG","sourceId":"$SECOND","rejected":true}"""))
        api.music.reject(scope, found.sources.last(), { true }) { true }
        f.server.enqueue(catalogJSON("""{"offers":[{"title":"Beacon","indexer":"Example","sizeBytes":4321}],"partial":true}"""))
        assertTrue(api.music.offers(scope, ReleaseGroupMbid(GROUP), DiscoveryCalls()) { true }.partial)
        val requests = List(7) { f.server.takeRequest(2, TimeUnit.SECONDS)!! }
        assertTrue(requests.all { it.headers["Authorization"] == "Bearer fixture" })
        assertEquals("aria & beacon", requests[0].url.queryParameter("q"))
        assertEquals(CREDIT, requests[1].url.queryParameter("artistMbid"))
        assertEquals(GROUP, requests[2].url.queryParameter("albumMbid"))
        assertNull(requests[3].url.query)
        assertEquals("lookup=providers", requests[4].url.query)
        assertEquals("/api/v1/catalog/recordings/$SONG/reject", requests[5].target)
        assertEquals("""{"sourceId":"$SECOND"}""", requests[5].body!!.utf8())
        assertEquals("/api/v1/catalog/release-groups/$GROUP/offers", requests[6].target)
    }

    @Test fun rejectsUntrustedLinksSwappedRowsAndWrongSaveAck() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val body = catalogSources("$SOURCE,$LINK")
        for (bad in listOf(body.replace(SONG, CREDIT), body.replace(SECOND, COPY), body.replace("soundcloud.com/", "soundcloud.com.evil.invalid/"),
            body.replace("soundcloud.com/", "user@soundcloud.com/"), body.replace("https://", "http://"), body.replace("/beacon", "/sets"),
            body.replace("/synthetic/", "/tags/"), body.replace("candidate", "authorized"),
            body.replace("soundcloud.com/", "soundcloud.com:8080/"))) {
            f.server.enqueue(catalogJSON(bad))
            assertThrows(SafeFailure::class.java) { api.music.sources(scope, RecordingMbid(SONG)) { true } }
        }
        val ack = """{"mbid":"$SONG","trackId":11,"saved":false,"playlistId":20,"added":false}"""
        val track = catalogSong(ENTRY.replace(""""sourceId":"$COPY","canSave":true""", """"trackId":11,"canSave":false"""))
        for (bad in listOf(ack.replace("20", "19"), ack.replace(SONG, GROUP), ack.replace("11", "12"))) {
            f.server.enqueue(catalogJSON(bad))
            assertThrows(SafeFailure::class.java) { api.music.save(scope, track, PlaylistId(20), dispatch = { true }) { true } }
        }
        f.server.enqueue(catalogJSON(ack))
        assertFalse(api.music.save(scope, track, PlaylistId(20), dispatch = { true }) { true }.added)
        val requests = List(f.server.requestCount) { f.server.takeRequest() }
        assertEquals(4, requests.count { it.method == "POST" })
        assertTrue(requests.takeLast(4).all { it.body!!.utf8() == """{"trackId":11,"playlistId":20}""" })
    }

    @Test fun onlyStreamAndSourceSaveWaitForColdPreparation() = HttpsFixture().use { f ->
        val limits = mutableListOf<Pair<Int, Long>>()
        val client = f.client.newBuilder().addNetworkInterceptor { chain ->
            limits.add(chain.readTimeoutMillis() to chain.call().timeout().timeoutNanos())
            chain.proceed(chain.request())
        }.build()
        val api = SoundQApi(f.catalogApi().session, client)
        val scope = api.session.capture()!!
        val song = catalogSong()
        f.server.enqueue(catalogJSON(catalogSources()))
        api.music.sources(scope, song.recording) { true }
        f.server.enqueue(catalogAudio().build())
        val input = api.catalogStream(scope, song.copy!!) { true }
        try {
            assertEquals(4608L, input.open().last())
        } finally { input.close() }
        f.server.enqueue(catalogJSON("""{"mbid":"$SONG","trackId":11,"saved":true,"added":false}"""))
        assertTrue(api.music.save(scope, song, null, dispatch = { true }) { true }.saved)
        assertEquals(3, limits.size)
        assertTrue(limits.first().first <= 20_000 && limits.first().second <= TimeUnit.SECONDS.toNanos(20))
        assertTrue(limits.drop(1).all { it.first > 65_000 && it.second in TimeUnit.SECONDS.toNanos(66)..TimeUnit.SECONDS.toNanos(90) })
    }

    @Test fun noExcerptRedirectDuplicateHeaderOrCrossOwnerStream() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val scope = api.session.capture()!!; val copy = catalogSong().copy!!
        val bad = listOf(catalogAudio(source = SECOND), catalogAudio(song = CREDIT),
            catalogAudio().setHeader("X-SoundQ-Preview-Length", "excerpt"), catalogAudio().removeHeader("X-SoundQ-Preview-Length"),
            catalogAudio().addHeader("X-SoundQ-Source-Id", COPY), catalogAudio().removeHeader("Cache-Control"),
            catalogAudio().setHeader("X-SoundQ-Preview-Frames", 26460001), catalogAudio().setHeader("X-SoundQ-Preview-Sample-Rate", 22050),
            catalogAudio().body(okio.Buffer().write(silentMp3().apply { this[3] = -64 })),
            catalogAudio().body("not an mp3"), catalogAudio().code(302).addHeader("Location", "/other"))
        bad.forEach { response ->
            f.server.enqueue(response.build()); val input = api.catalogStream(scope, copy) { true }
            try { assertThrows(SafeFailure::class.java) { input.open() } } finally { input.close() }
        }
        f.server.enqueue(catalogAudio().build())
        val input = api.catalogStream(scope, copy) { true }
        try {
            val audio = silentMp3()
            assertArrayEquals(longArrayOf(audio.size.toLong(), 44100, 4608), input.open())
            val buffer = ByteArray(audio.size)
            var offset = 0
            while (offset < audio.size) offset += input.readEncoded(buffer, offset, buffer.size - offset)
            assertArrayEquals(audio, buffer)
            assertEquals(-1, input.readEncoded(ByteArray(8)))
            api.session.accept(api.session.beginIntent(), SecretTokens("b", "other", scope.accountId))
            assertThrows(SafeFailure::class.java) { input.checkCurrent() }
            assertThrows(SafeFailure::class.java) { api.catalogStream(scope, copy) { true } }
        } finally { input.close() }
        assertEquals(bad.size + 1, f.server.requestCount)
        repeat(f.server.requestCount) {
            val request = f.server.takeRequest(); assertEquals("GET", request.method)
            assertEquals("/api/v1/catalog/recordings/$SONG/stream?sourceId=$COPY", request.target)
        }
    }
}
