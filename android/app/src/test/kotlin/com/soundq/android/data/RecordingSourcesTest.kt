package com.soundq.android.data

import com.soundq.android.data.catalog.RecordingMbid
import com.soundq.android.data.connect.FeatureFailure
import com.soundq.android.data.discovery.*
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import mockwebserver3.MockResponse
import org.junit.Assert.*
import org.junit.Test

internal val snapshotRef = "ab".repeat(32) + ".0123456789abcdef"
internal val snapshotSong = """{"kind":"song","mbid":"$SONG","title":"Beacon","artist":"Ária","durationMs":95000,"indexRef":"$snapshotRef","canSave":false}"""
internal const val PEER = """{"format":"flac","sizeBytes":23177123,"durationMs":183000,"sampleRateHz":44100,"bitDepth":16}"""
internal fun peerPage(rows: String = PEER) = """{"recordingMbid":"$SONG","searchId":"$CREDIT","partial":false,"listings":[$rows]}"""
internal fun eligible(rows: String, song: String) = catalogSources(rows, song).dropLast(1) + ""","soulseekSearchId":"$CREDIT"}"""
internal fun unpublishedIndex(header: String = "recordings") = MockResponse.Builder().code(404)
    .addHeader("Content-Type", "application/json").addHeader("X-SoundQ-Sources", header)
    .body("""{"code":"CATALOG_NOT_PUBLISHED"}""").build()

class RecordingSourcesTest {
    private val recording = RecordingMbid(SONG)
    private fun json(text: String) = Json.parseToJsonElement(text).jsonObject

    @Test fun onlyAnUnpublishedIndexCanOfferLocalSearchAlongsideRss() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val scope = api.session.capture()!!
        fun search() = api.music.sourceSearch(scope, "A & B", DiscoveryResultType.Song, 0, DiscoveryCalls()) { true }
        f.server.enqueue(unpublishedIndex("rss, recordings-preview"))
        assertThrows(NoCatalogSnapshot::class.java) { api.music.search(scope, "A", DiscoveryResultType.All) { true } }
        assertTrue(api.podcastsConfigured.value)
        assertThrows(IllegalArgumentException::class.java) { search() }
        f.server.enqueue(unpublishedIndex("recordings, rss"))
        assertThrows(NoCatalogSnapshot::class.java) { api.music.releases(scope, 0, DiscoveryCalls()) { true } }
        assertTrue(api.podcastsConfigured.value)
        f.server.enqueue(catalogJSON(catalogPage(snapshotSong)))
        val song = search().results.single()
        assertEquals(snapshotRef, song.indexRef?.value)
        f.server.enqueue(catalogJSON(eligible(OWNED, snapshotSong)))
        val page = api.music.sources(scope, song.recording, ref = song.indexRef) { true }
        assertEquals(11L, page.recording.withSource(page.sources.single()).trackId?.value)
        f.server.enqueue(catalogJSON(peerPage()))
        assertEquals(16L, api.music.soulseek(scope, page, DiscoveryCalls()) { true }.listings.single().bitDepth)
        val requests = List(5) { f.server.takeRequest() }
        assertEquals("/api/v1/catalog/source-search?kind=song&q=A%20%26%20B&limit=20&offset=0", requests[2].target)
        assertEquals("/api/v1/catalog/recordings/$SONG/sources?indexRef=$snapshotRef", requests[3].target)
        assertEquals("/api/v1/catalog/recordings/$SONG/soulseek", requests[4].target)
        assertEquals("POST", requests[4].method)
        assertEquals("""{"searchId":"$CREDIT","indexRef":"$snapshotRef"}""", requests[4].body!!.utf8())
        f.server.enqueue(MockResponse.Builder().addHeader("Content-Type", "application/json")
            .addHeader("X-SoundQ-Sources", "recordings").body(catalogPage(ENTRY)).build())
        api.music.search(scope, "A", DiscoveryResultType.All) { true }
        assertNull(api.recordingsAvailable.value)
        assertEquals(6, f.server.requestCount)
    }

    @Test fun peerPostIsNotReplayedOnReauthenticationOrRetryAfterZero() = HttpsFixture().use { f ->
        val api = f.catalogApi(); val scope = api.session.capture()!!
        f.server.enqueue(catalogJSON(eligible(SOURCE, ENTRY)))
        val page = api.music.sources(scope, recording) { true }
        f.server.takeRequest()
        for (status in listOf(401, 409, 503)) {
            f.server.enqueue(MockResponse.Builder().code(status).addHeader("Retry-After", "0").build())
            val failure = assertThrows(FeatureFailure::class.java) { api.music.soulseek(scope, page, DiscoveryCalls()) { true } }
            assertEquals(status, failure.status)
            val request = f.server.takeRequest()
            assertEquals("/api/v1/catalog/recordings/$SONG/soulseek", request.target)
            assertEquals("""{"searchId":"$CREDIT"}""", request.body!!.utf8())
        }
        assertThrows(SafeFailure::class.java) { api.music.soulseek(scope, page, DiscoveryCalls()) { false } }
        assertEquals(4, f.server.requestCount)
    }

    @Test fun copiesHaveTheirOwnFactsAndSnapshotIdentityMustRoundTrip() {
        val audio = ""","audio":{"format":"mp3","origin":"youtube","bitrateKbps":192,"durationMs":121000}}"""
        val body = eligible(OWNED.dropLast(1) + audio + "," + LINK.replace(SECOND, COPY).dropLast(1) + audio, snapshotSong)
        fun read(text: String) = MusicCatalogJson.sources(json(text), recording, IndexRef(snapshotRef))
        val page = read(body)
        assertEquals(121000L, page.sources.first().audio?.durationMs)
        assertEquals(95000L, page.recording.durationMs)
        assertNull(page.sources.last().audio)
        assertNull(page.sources.last().trackId)
        assertFalse(page.sources.last().canSave)
        for (bad in listOf(body.replace(snapshotRef, snapshotRef.uppercase()), body.replace(snapshotRef, "17"),
            body.replace(snapshotRef, "00" + snapshotRef.drop(2)), body.replace(CREDIT, "not-an-id"), eligible(SOURCE, ENTRY),
            eligible(SOURCE, snapshotSong))) {
            assertThrows(SafeFailure::class.java) { read(bad) }
        }
        assertThrows(SafeFailure::class.java) { MusicCatalogJson.sources(json(body), recording) }
        for (bad in listOf(ENTRY, snapshotSong.replace("false", "false,\"sourceId\":\"$COPY\""),
            snapshotSong.replace("false", "false,\"trackId\":11"))) {
            assertThrows(SafeFailure::class.java) {
                MusicCatalogJson.page(json(catalogPage(bad)), DiscoveryResultType.Song, 0, 20, snapshot = true)
            }
        }
    }

    @Test fun peerReportsAreBoundedDistinctAndMatchBothEchoes() {
        fun read(text: String) = MusicCatalogJson.listings(json(text), recording, CREDIT)
        assertTrue(read(peerPage("")).listings.isEmpty())
        val rows = (1..25).map { PEER.replace("23177123", "$it") }
        assertEquals(24, read(peerPage(rows.take(24).joinToString())).listings.size)
        for (bad in listOf(peerPage().replace(SONG, COPY), peerPage().replace(CREDIT, SECOND),
            peerPage("$PEER,$PEER"), peerPage(rows.joinToString()), peerPage().replace("flac", "exe"),
            peerPage().replace("23177123", "1099511627777"), peerPage().replace("23177123", "0"),
            peerPage().replace("183000", "86400001"), peerPage().replace("44100", "768001"),
            peerPage().replace("44100", "\"44100\""), peerPage().replace("16}", "65}"),
            peerPage().replace("bitDepth", "bitrateKbps").replace("16}", "20001}"))) {
            assertThrows(SafeFailure::class.java) { read(bad) }
        }
    }
}
