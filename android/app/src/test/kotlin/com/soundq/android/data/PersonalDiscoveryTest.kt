package com.soundq.android.data

import com.soundq.android.data.connect.FeatureFailure
import com.soundq.android.data.discovery.*
import com.soundq.android.data.taste.TasteSong
import com.soundq.android.product.discovery.indexNotice
import kotlinx.serialization.json.*
import mockwebserver3.MockResponse
import org.junit.Assert.*
import org.junit.Test

private const val SAMPLE = """{"artist":"Ária","title":"Summer","weight":70}"""
private const val EMPTY_SELECTION = """{"songCount":0,"artistCount":0,"samples":[]}"""
private const val ONE_SELECTION = """{"songCount":1,"artistCount":1,"samples":[$SAMPLE]}"""
private const val INITIAL = """{"revision":"none","songCount":0,"artistCount":0,"samples":[],"onlineArtistCount":0,"canMatch":false,"imports":{"youtube":$EMPTY_SELECTION,"spotify":$EMPTY_SELECTION}}"""
private const val IMPORTED = """{"revision":"$SONG","songCount":1,"artistCount":1,"samples":[$SAMPLE],"onlineArtistCount":0,"canMatch":true,"imports":{"youtube":$ONE_SELECTION,"spotify":$EMPTY_SELECTION}}"""
private const val PICKS = """{"revision":"$SONG","status":"ready","source":"catalog","songs":[$ENTRY],"releases":[]}"""
private fun privateJSON(body: String) = MockResponse.Builder().addHeader("Content-Type", "application/json")
    .addHeader("Cache-Control", "private, no-store").body(body).build()

private const val METADATA = """{"kind":"song","mbid":"$SONG","title":"Beacon","artist":"Ária","canSave":false,"releaseDate":"2026-12-14"}"""
private const val STAMP = "2026-12-28T00:01:02.123456789Z"
private const val INDEX = """{"revision":"$COPY","status":"ready","source":"index","indexAsOf":"$STAMP","songs":[$METADATA],"releases":[]}"""

class PersonalDiscoveryTest {
    @Test fun snapshotPicksShowUtcDateAndOnlyOfferExplicitSearch() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        fun read(body: String): PersonalPicks {
            f.server.enqueue(privateJSON(body))
            return api.personal.picks(scope, DiscoveryCalls()) { true }
        }
        val songs = read(INDEX)
        val releases = read(INDEX.replace(STAMP, "2026-12-28T23:59:59Z")
            .replace("[$METADATA]", "[]").replace("\"releases\":[]", "\"releases\":[$METADATA]"))
        for (picks in listOf(songs, releases)) {
            assertEquals(PicksStatus.Ready, picks.status)
            assertFalse(picks.online)
            assertTrue(picks.metadataOnly)
            assertEquals("Local index · Dec 28, 2026", picks.indexNotice)
            val song = (picks.songs + picks.releases).single()
            assertNull(song.trackId)
            assertNull(song.copy)
            assertFalse(song.canSave)
        }
        assertEquals(SONG, songs.songs.single().mbid)
        assertEquals(SONG, releases.releases.single().mbid)
        val online = read(PICKS.replace("catalog", "musicbrainz").replace(ENTRY, METADATA))
        assertTrue(online.online && online.metadataOnly)
        assertNull(online.indexNotice)
        val catalog = read(PICKS)
        assertFalse(catalog.metadataOnly)
        assertNull(catalog.indexNotice)
        assertEquals(4, f.server.requestCount)
        repeat(4) { assertEquals("/api/v1/me/discovery/picks", f.server.takeRequest().url.encodedPath) }
    }

    @Test fun snapshotRequiresDatedNonemptyMetadataWithoutAuthority() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        val malformed = listOf(
            INDEX.dropLast(1) + ""","indexRefs":{}}""",
            INDEX.dropLast(1) + ""","indexRefs":{"$COPY":"$snapshotRef"}}""",
            INDEX.dropLast(1) + ""","indexRefs":{"$SONG":"$snapshotRef","$COPY":"$snapshotRef"}}""",
            INDEX.dropLast(1) + ""","indexRefs":{"$SONG":"bad"}}""",
            PICKS.dropLast(1) + ""","indexRefs":{"$SONG":"$snapshotRef"}}""",
            INDEX.replace("\"indexAsOf\":\"$STAMP\",", ""), INDEX.replace("\"$STAMP\"", "null"),
            INDEX.replace(STAMP, "2026-02-30T00:00:00Z"), INDEX.replace(STAMP, "2026-12-28"),
            INDEX.replace(STAMP, "2026-12-28T00:00Z"), INDEX.replace(STAMP, "2026-12-28T00:00:00-05:00"),
            INDEX.replace("index\"", "catalog\""), INDEX.replace("index\"", "musicbrainz\""),
            INDEX.replace(METADATA, ""), INDEX.replace(METADATA, "").replace("ready", "empty"),
            INDEX.replace(METADATA, ENTRY), INDEX.replace("false", "true"),
            INDEX.replace("false", "false,\"sourceId\":\"$COPY\""), INDEX.replace("false", "false,\"trackId\":5"),
            INDEX.replace("false", "false,\"playable\":true"), INDEX.replace("false", "false,\"owned\":true"),
        )
        for (body in malformed) {
            f.server.enqueue(privateJSON(body))
            assertEquals(SafeFailure.Reason.InvalidResponse, assertThrows(SafeFailure::class.java) {
                api.personal.picks(scope, DiscoveryCalls()) { true }
            }.reason)
        }
    }

    @Test fun picksFitBothFullyEscapedCatalogShelvesButRemainBounded() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        fun read() = api.personal.picks(scope, DiscoveryCalls()) { true }
        val escaped = "\\u0026".repeat(2048)
        fun id(n: Int) = SONG.dropLast(4) + n.toString().padStart(4, '0')
        val artists = (101..228).joinToString(",") { "\"${id(it)}\"" }
        fun shelf(ids: IntRange, date: String) = ids.joinToString(",") {
            """{"kind":"song","mbid":"${id(it)}","title":"$escaped","artist":"$escaped","artistMbids":[$artists],"album":"$escaped","albumMbid":"$GROUP","version":"$escaped","durationMs":2147483647,"releaseDate":"$date","sourceId":"${id(300 + it)}","canSave":true,"reason":"Same artist"}"""
        }
        val songs = shelf(1..20, "2000-01-01")
        val releases = shelf(21..40, "2026-09-13")
        val body = """{"revision":"$COPY","status":"ready","source":"catalog","songs":[$songs],"releases":[$releases]}"""
        f.server.enqueue(privateJSON(body))
        val picks = read()
        assertEquals(20, picks.songs.size)
        assertEquals(20, picks.releases.size)
        (picks.songs + picks.releases).forEachIndexed { index, row ->
            assertEquals(id(index + 1), row.mbid)
            assertEquals(id(index + 301), row.sourceId)
            assertEquals(128, row.artists.size)
            assertTrue(listOf(row.title, row.artist, row.album, row.version).all { it == "&".repeat(2048) })
        }
        f.server.enqueue(privateJSON(body.padEnd(2304 * 1024 + 1)))
        assertEquals(SafeFailure.Reason.InvalidResponse, assertThrows(SafeFailure::class.java) { read() }.reason)
    }

    @Test fun startersFitTenFullyEscapedPairsButRemainBounded() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        fun read() = api.personal.starters(scope, DiscoveryCalls()) { true }
        val escaped = "\\u0026".repeat(2000)
        val rows = (1..10).joinToString(",") { """{"id":$it,"title":"$escaped","artist":"$escaped"}""" }
        val body = """{"tracks":[$rows]}"""
        f.server.enqueue(privateJSON(body))
        val tracks = read()
        assertEquals(10, tracks.size)
        assertTrue(tracks.all { it.artist == "&".repeat(2000) && it.title == it.artist })
        f.server.enqueue(privateJSON(body.padEnd(256 * 1024 + 1)))
        assertEquals(SafeFailure.Reason.InvalidResponse, assertThrows(SafeFailure::class.java) { read() }.reason)
    }

    @Test fun libraryStartersArePrivateOwnedIdentitiesOnly() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        fun read() = api.personal.starters(scope, DiscoveryCalls()) { true }
        val row = """{"id":12,"title":"Saved Harbor","artist":"Ária"}"""
        f.server.enqueue(privateJSON("""{"tracks":[$row]}"""))
        val track = read().single()
        assertEquals(TrackId(12), track.id)
        assertEquals("Saved Harbor", track.title)
        val request = f.server.takeRequest()
        assertEquals("GET", request.method)
        assertEquals("/api/v1/me/discovery/starters", request.url.encodedPath)
        assertNull(request.url.query)
        listOf(row.replace("12", "0"), row.replace("12", "\"12\""), "$row,$row",
            row.replace("Saved Harbor", "https://example.invalid/stream"),
            row.replace("Saved Harbor", "s".repeat(2001)), row.replace("12", "12,\"sourceId\":\"$COPY\""),
            (1..11).joinToString(",") { row.replace("12", it.toString()) }).forEach {
            f.server.enqueue(privateJSON("""{"tracks":[$it]}"""))
            assertThrows(SafeFailure::class.java) { read() }
        }
        f.server.enqueue(privateJSON("""{"tracks":[]}"""))
        assertTrue(read().isEmpty())
    }

    @Test fun importIsSeparateFromExplicitLookupsAndUsesOnlyReviewedFields() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        val calls = DiscoveryCalls()
        f.server.enqueue(privateJSON(INITIAL))
        val before = api.personal.profile(scope,calls) { true }
        assertEquals(0,before.songCount)
        f.server.enqueue(privateJSON(IMPORTED))
        val receipt = api.personal.replace(scope,before,TasteSource.YouTube,listOf(TasteSong("Ária","Summer",70)),calls) { true }
        assertTrue(receipt.canMatch)
        assertEquals(2,f.server.requestCount)
        assertEquals("GET",f.server.takeRequest().method)
        val submit = f.server.takeRequest()
        assertEquals("/api/v1/me/discovery/taste/imports",submit.url.encodedPath)
        assertEquals("POST",submit.method)
        assertNull(submit.url.query)
        assertEquals(Json.parseToJsonElement("""{"revision":"none","source":"youtube","songs":[$SAMPLE]}"""),Json.parseToJsonElement(submit.body!!.utf8()))
        val linked = IMPORTED.replace(SONG,CREDIT).replace("onlineArtistCount\":0","onlineArtistCount\":1").replace("true","false")
        f.server.enqueue(privateJSON(linked))
        val after = api.personal.match(scope,receipt,true,calls) { true }
        assertEquals(1,after.onlineArtistCount)
        val req = f.server.takeRequest()
        assertEquals("/api/v1/me/discovery/taste/imports/match",req.url.encodedPath)
        assertEquals(Json.parseToJsonElement("""{"revision":"$SONG","enabled":true}"""),Json.parseToJsonElement(req.body!!.utf8()))
        f.server.enqueue(privateJSON(INITIAL.replace("none",GROUP)))
        assertEquals(0,api.personal.remove(scope,after,TasteSource.YouTube,calls) { true }.songCount)
        assertEquals(Json.parseToJsonElement("""{"revision":"$CREDIT","source":"youtube","remove":true}"""),Json.parseToJsonElement(f.server.takeRequest().body!!.utf8()))
    }

    @Test fun sourceReceiptsKeepTheOtherSelectionAndCountOneOverlappingSong() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        val calls = DiscoveryCalls()
        f.server.enqueue(privateJSON(IMPORTED))
        val before = api.personal.profile(scope, calls) { true }
        assertEquals("/api/v1/me/discovery/taste/imports", f.server.takeRequest().url.encodedPath)
        val both = IMPORTED.replace(SONG, COPY).replace(EMPTY_SELECTION, ONE_SELECTION.replace("70", "60"))
        val songs = listOf(TasteSong("Ária", "Summer", 60))
        fun save() = api.personal.replace(scope, before, TasteSource.Spotify, songs, calls) { true }
        f.server.enqueue(privateJSON(both))
        val combined = save()
        assertEquals(1, combined.songCount)
        assertEquals(70, combined.samples.single().weight)
        assertEquals(songs, combined.selection(TasteSource.Spotify).samples)
        val post = f.server.takeRequest()
        assertEquals("/api/v1/me/discovery/taste/imports", post.url.encodedPath)
        val expected = """{"revision":"$SONG","source":"spotify","songs":[${SAMPLE.replace("70", "60")}]}"""
        assertEquals(Json.parseToJsonElement(expected), Json.parseToJsonElement(post.body!!.utf8()))
        f.server.enqueue(privateJSON(IMPORTED.replace(SONG, GROUP)))
        val remaining = api.personal.remove(scope, combined, TasteSource.Spotify, calls) { true }
        assertEquals(1, remaining.songCount)
        val remove = """{"revision":"$COPY","source":"spotify","remove":true}"""
        assertEquals(Json.parseToJsonElement(remove), Json.parseToJsonElement(f.server.takeRequest().body!!.utf8()))
        for (wrong in listOf(both.replace(COPY, SONG), both.replace("70", "60"),
            both.replace("60", "90"), both.replace("spotify", "unknown"),
            both.replaceFirst("songCount\":1", "songCount\":3"), IMPORTED)) {
            f.server.enqueue(privateJSON(wrong))
            assertThrows(SafeFailure::class.java) { save() }
        }
    }

    @Test fun bothFullSourcesFitNineEscapedSamplesButUnboundedOrLegacyRepliesFail() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        val escaped = "\\u0026"
        fun selection(first: Int, size: Int): String {
            val samples = (first..first+2).joinToString(",") {
                """{"artist":"${escaped.repeat(159)}$it","title":"${escaped.repeat(240)}","weight":100}"""
            }
            return """{"songCount":$size,"artistCount":$size,"samples":[$samples]}"""
        }
        val body = """{"revision":"$COPY","onlineArtistCount":0,"canMatch":true,"imports":{"youtube":${selection(0, 2048)},"spotify":${selection(3, 2048)}},${selection(0, 4096).drop(1)}"""
        fun read() = api.personal.profile(scope, DiscoveryCalls()) { true }
        f.server.enqueue(privateJSON(body))
        assertEquals(4096, read().songCount)
        for (wrong in listOf(body + " ".repeat(32768), body.replace("2048", "2049"),
            IMPORTED.substringBefore(",\"imports\"") + "}")) {
            f.server.enqueue(privateJSON(wrong))
            assertThrows(SafeFailure::class.java) { read() }
        }
        f.server.enqueue(MockResponse.Builder().code(404).build())
        assertEquals(404, assertThrows(FeatureFailure::class.java) { read() }.status)
        assertEquals(5, f.server.requestCount)
    }

    @Test fun typedShelvesCannotGrantMetadataPlaybackOrDuplicateAnEdition() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        fun read() = api.personal.picks(scope, DiscoveryCalls()) { true }
        f.server.enqueue(privateJSON(PICKS))
        assertEquals(COPY, read().songs.single().sourceId)
        assertEquals("/api/v1/me/discovery/picks",f.server.takeRequest().url.encodedPath)
        val malformed = listOf(PICKS.replace("catalog","musicbrainz"), PICKS.replace(ENTRY,"$ENTRY,$ENTRY"),
            PICKS.replace(ENTRY,ALBUM), PICKS.replace("ready","empty"), PICKS.replace(SONG,"none"),
            PICKS.replace("\"releases\":[]","\"releases\":[$ENTRY]"))
        for (body in malformed) {
            f.server.enqueue(privateJSON(body))
            assertThrows(SafeFailure::class.java) { read() }
        }
        f.server.enqueue(catalogJSON(PICKS))
        assertThrows(SafeFailure::class.java) { read() }
        assertEquals(2 + malformed.size, f.server.requestCount)
    }

    @Test fun retiredUiDoesNotDispatchAndAnUncertainPostIsNeverRepeated() = HttpsFixture().use { f ->
        val api = f.catalogApi()
        val scope = api.session.capture()!!
        val calls = DiscoveryCalls()
        f.server.enqueue(privateJSON(IMPORTED))
        val profile = api.personal.profile(scope,calls) { true }
        assertThrows(SafeFailure::class.java) { api.personal.match(scope,profile,true,calls) { false } }
        assertEquals(1,f.server.requestCount)
        f.server.enqueue(MockResponse.Builder().code(503).addHeader("Retry-After","0").build())
        assertEquals(503, assertThrows(FeatureFailure::class.java) { api.personal.remove(scope,profile,TasteSource.YouTube,calls) { true } }.status)
        assertEquals(2,f.server.requestCount)
        f.server.enqueue(privateJSON(IMPORTED))
        assertThrows(SafeFailure::class.java) { api.personal.remove(scope,profile,TasteSource.YouTube,calls) { true } }
        calls.cancel()
        assertThrows(SafeFailure::class.java) { api.personal.profile(scope,calls) { true } }
        assertEquals(3,f.server.requestCount)
    }
}
