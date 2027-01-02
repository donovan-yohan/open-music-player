package com.soundq.android.data

import com.soundq.android.data.catalog.*
import com.soundq.android.data.discovery.*
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.data.imports.ImportBatchProgress
import com.soundq.android.data.imports.ImportStatus
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.onEach
import kotlinx.serialization.json.*
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.RecordedRequest
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

private const val ARTIST_ID = "aaa11111-5555-4444-cccc-100000000001"
private const val GROUP_ID = "bbb11111-5555-4444-cccc-100000000001"
private const val EDITION_ID = "ccc11111-5555-4444-cccc-100000000001"
private const val JOB_ID = "ddd11111-5555-4444-cccc-100000000001"
private val REF = "a".repeat(64) + "." + "b".repeat(16)
private fun id(n: Int) = "eee11111-5555-4444-cccc-%012d".format(n)
private fun song(n: Int, extra: String = "") = """{"kind":"song","mbid":"${id(n)}","title":"Song $n","artist":"Beacon","artistMbids":["$ARTIST_ID"],
    "album":"Hill","albumMbid":"$GROUP_ID","version":"","durationMs":141285,"releaseDate":"2026-08-10","coverGroupMbid":"$GROUP_ID","indexRef":"$REF"$extra}"""
private fun page(rows: String, match: String = "strong", more: Boolean = false, source: String = "index", live: Boolean = true, partial: Boolean = false) =
    """{"source":"$source","asOf":"2026-12-29T00:25:59Z","match":"$match","liveAvailable":$live,"partial":$partial,"hasMore":$more,"results":[$rows]}"""
private fun json(body: String, code: Int = 200) = MockResponse.Builder().code(code).addHeader("Content-Type", "application/json").body(body).build()
private fun refusal(code: String, status: Int) = json("""{"code":"$code","message":"private words"}""", status)

/** Discover's music search, pages, uploads and Add over the authenticated client. */
class MusicDiscoverTest {
    private fun repository(api: SoundQApi) = DiscoveryRepository(api.session, api, unifiedSearch = true, indexedSearch = true, radarAdmitted = true, musicSearch = true)
    private fun HttpsFixture.serve(reply: (RecordedRequest) -> MockResponse): CopyOnWriteArrayList<RecordedRequest> {
        val seen = CopyOnWriteArrayList<RecordedRequest>()
        server.dispatcher = object : Dispatcher() { override fun dispatch(request: RecordedRequest): MockResponse { seen += request; return reply(request) } }
        return seen
    }
    private val RecordedRequest.fields get() = Json.parseToJsonElement(body!!.utf8()).jsonObject
    private val RecordedRequest.path get() = url.encodedPath.removePrefix("/api/v1")

    @Test fun oneQuestionAnswersSearchAndNothingReachesAProvider() = HttpsFixture().use { f ->
        val seen = f.serve { request -> json(page((if (request.url.queryParameter("offset") == "0") 1..20 else 20..25).joinToString(",") { song(it) },
            more = request.url.queryParameter("offset") == "0")) }
        val repo = repository(f.catalogApi()); val view = repo.open()!!
        repo.edit(view, "beacon"); repo.searchBlocking(view, repo.state.value.draft)
        val first = repo.state.value
        assertTrue(first.musicFirst && first.music!!.results.size == 20)
        repo.searchBlocking(repo.moreMusic(view, first)!!)
        val music = repo.state.value.music!!
        // The repeated row is dropped, and everything accepted stays the same object in the same place.
        assertEquals(25, music.results.size)
        first.music!!.results.forEachIndexed { index, row -> assertSame(row, music.results[index]) }
        assertNull(music.next)
        assertEquals(listOf("/discover/music"), seen.map { it.path }.distinct())
        assertEquals(listOf("0", "20"), seen.map { it.url.queryParameter("offset") })
    }

    @Test fun onlyAMissingRouteLeadsToTheOlderSearch() {
        val bare = MockResponse.Builder().code(404).build()
        val missing = goRouteMiss()
        for (reply in listOf(missing, bare, json("{}", 404), refusal("MUSIC_UNAVAILABLE", 503), json("{}", 500), json("""{"results":1}""")))
            HttpsFixture().use { f ->
                val seen = f.serve { request -> if (request.path == "/discover/music") reply else catalogJSON(catalogPage(ENTRY)) }
                val repo = repository(f.catalogApi()); val view = repo.open()!!
                repo.edit(view, "beacon"); repo.searchBlocking(view, repo.state.value.draft)
                val state = repo.state.value
                if (reply === missing) {
                    assertFalse(state.musicFirst)
                    assertEquals(SONG, state.results!!.indexed!!.results.single().mbid)
                    // The server is not asked again in this visit.
                    repo.edit(view, "beacon hill"); repo.searchBlocking(view, repo.state.value.draft)
                    assertEquals(listOf("/discover/music", "/catalog/search", "/catalog/search"), seen.map { it.path })
                } else {
                    assertEquals(listOf("/discover/music"), seen.map { it.path })
                    assertEquals(DiscoveryPhase.Failed, state.phase); assertTrue(state.musicFirst); assertNull(state.music)
                }
            }
    }

    /** The landing page's songs can be played and added the new way only where the new routes exist. */
    @Test fun aServerIsAskedOnceWhetherItHasMusicAndThenRemembered() = HttpsFixture().use { f ->
        val home = java.nio.file.Files.createTempDirectory("discover-music-server").toFile()
        try {
            val api = f.catalogApi()
            fun launched() = DiscoveryRepository(api.session, api, java.io.File(home, "history"), unifiedSearch = true, indexedSearch = true, musicSearch = true)
            var reply = refusal("INVALID_REQUEST", 400)
            val seen = f.serve { reply }
            fun DiscoveryRepository.asks(view: DiscoveryView = open()!!): Pair<Boolean, Int> { val before = seen.size; return servesMusic(view, DiscoveryCalls()) { true } to seen.size - before }

            assertEquals("An older server, asked once in a visit", false to 1, launched().run { reply = goRouteMiss(); val view = open()!!; asks(view).also { assertEquals(false to 0, asks(view)); assertFalse(musicAvailable) } })
            assertEquals("It may have been updated since", false to 1, launched().asks())
            // Busy or refusing is not missing. Without any answer nothing is known, so nothing is kept.
            reply = MockResponse.Builder().onRequestStart(mockwebserver3.SocketEffect.CloseSocket()).build()
            assertTrue(launched().asks().first)
            reply = refusal("INVALID_REQUEST", 400)
            assertEquals(true to 1, launched().asks())
            assertNull("The question is empty", seen.last().url.query); assertEquals("/discover/music", seen.last().path)
            assertEquals("The next launch asks nothing", true to 0, launched().asks())

            // A server that went back shows it on the first search, and the next launch starts over.
            reply = goRouteMiss()
            launched().run { val view = open()!!; edit(view, "beacon"); searchBlocking(view, state.value.draft); assertFalse(musicAvailable) }
            assertEquals(false to 1, launched().asks())
            // Any answered search is enough to know.
            reply = json(page(song(1)))
            launched().run { val view = open()!!; edit(view, "beacon"); searchBlocking(view, state.value.draft) }
            assertEquals(true to 0, launched().asks())
        } finally { home.deleteRecursively() }
    }

    @Test fun aLooseMatchAsksForNewerOnceAndAnEmptyAnswerSaysNothingFoundOnlyWhenAsked() = HttpsFixture().use { f ->
        var late = page("", match = "none", source = "musicbrainz", live = false)
        val seen = f.serve { request -> if (request.url.queryParameter("live") == "1") json(late) else json(page(song(1), match = "weak")) }
        val repo = repository(f.catalogApi()); val view = repo.open()!!
        repo.edit(view, "beacon"); repo.searchBlocking(view, repo.state.value.draft)
        assertTrue(repo.state.value.asksNewer)
        repo.searchBlocking(repo.newerMusic(view, repo.state.value, asked = false)!!)
        val quiet = repo.state.value
        assertEquals(NewerMusic.Nothing, quiet.newer); assertFalse(quiet.newerAsked); assertFalse(quiet.asksNewer)
        assertNull(quiet.music!!.newerFrom)
        assertNull("One question for each list", repo.newerMusic(view, quiet, asked = true))

        late = page("${song(1, ",\"releaseType\":null")},${song(2)}", source = "musicbrainz", live = false)
        repo.edit(view, "beacon two"); repo.searchBlocking(view, repo.state.value.draft)
        val row = repo.state.value.music!!.results.single()
        repo.searchBlocking(repo.newerMusic(view, repo.state.value, asked = false)!!)
        val found = repo.state.value.music!!
        assertEquals(listOf(id(1), id(2)), found.results.map { it.mbid }); assertSame(row, found.results[0]); assertEquals(1, found.newerFrom)
        assertEquals(4, seen.size)
    }

    @Test fun aBusyMusicBrainzKeepsTheListAndOffersTheSameQuestionAgain() = HttpsFixture().use { f ->
        var busy = true
        f.serve { request -> if (request.url.queryParameter("live") != "1") json(page(song(1)))
            else if (busy) refusal("MUSIC_UNAVAILABLE", 503) else json(page(song(2), source = "musicbrainz", live = false)) }
        val repo = repository(f.catalogApi()); val view = repo.open()!!
        repo.edit(view, "beacon"); repo.searchBlocking(view, repo.state.value.draft)
        assertFalse("A strong list waits for the listener", repo.state.value.asksNewer)
        repo.searchBlocking(repo.newerMusic(view, repo.state.value, asked = true)!!)
        assertEquals(NewerMusic.Failed, repo.state.value.newer); assertEquals(1, repo.state.value.music!!.results.size); assertNull(repo.state.value.error)
        busy = false
        repo.searchBlocking(repo.newerMusic(view, repo.state.value, asked = true)!!)
        assertEquals(NewerMusic.Found, repo.state.value.newer); assertEquals(2, repo.state.value.music!!.results.size)
    }

    @Test fun uploadsWaitForTheirTabAndOneProviderCanBeAskedAgain() = HttpsFixture().use { f ->
        var cloud = 503
        fun provider(name: String, url: String) = """{"query":"beacon","results":[{"candidateId":"$name","provider":"$name","sourceUrl":"$url","title":"Upload $name","durationMs":1000,"downloadable":true}],
            "providers":[{"provider":"$name","status":"ok"}],"selectionRequired":true,"selectionSessionId":"${id(if (name == "youtube") 91 else 92)}","selectionExpiresAt":"2030-01-01T00:00:00Z"}"""
        val seen = f.serve { request -> when {
            request.path == "/discover/music" -> json(page("", match = "none"))
            request.url.queryParameter("providers") == "soundcloud" -> if (cloud != 200) json("{}", cloud) else json(provider("soundcloud", "https://soundcloud.com/fixture/beacon"))
            else -> json(provider("youtube", "https://youtu.be/fixturebeac"))
        } }
        val repo = repository(f.catalogApi()); val view = repo.open()!!
        repo.edit(view, "beacon"); repo.searchBlocking(view, repo.state.value.draft)
        assertTrue(seen.none { it.path == "/discovery/search" })
        repo.searchBlocking(repo.openUploads(view)!!)
        val one = repo.state.value
        assertTrue(one.uploadsOnly); assertEquals(listOf("Upload youtube"), one.results!!.rows.map { it.title })
        cloud = 200
        repo.searchBlocking(repo.retryUploads(view, one, SourceProvider.SoundCloud)!!)
        val both = repo.state.value.results!!
        assertEquals(listOf("Upload youtube", "Upload soundcloud"), both.rows.map { it.title }); assertSame(one.results.rows.single(), both.rows.first())
        assertTrue(both.providers.all { it.status == "ok" })
        assertEquals(listOf("soundcloud"), seen.takeLast(1).map { it.url.queryParameter("providers") })
        // Other words stay in the tab the listener chose.
        repo.edit(view, "beacon hill"); assertTrue(repo.state.value.uploadsOnly)
        repo.edit(view, ""); assertFalse(repo.state.value.uploadsOnly)
    }

    private fun release(tracks: String, edition: String = """{"releaseMbid":"$EDITION_ID","date":"2026-08-10","country":"XW","formats":["CD"],"disambiguation":"","discCount":1,"trackCount":2}""") =
        """{"releaseGroupMbid":"$GROUP_ID","title":"Hill","artist":"Beacon","artistCredits":[{"mbid":"$ARTIST_ID","name":"Beacon"}],"releaseType":"EP","releaseDate":"2026-08-10",
            "edition":$edition,"editions":[$edition],"editionsTruncated":false,"tracks":[$tracks]}"""
    private fun track(position: Int, kind: String = "track", recording: Boolean = true) = """{"disc":1,"position":$position,"number":"$position","kind":"$kind","title":"Track $position","artist":"Beacon"
        ${if (recording) ",\"recordingMbid\":\"${id(position + 1)}\"" else ""},"durationMs":100000}"""

    @Test fun aSlowReleasePageIsWaitedForAndCountsOnlySongs() = HttpsFixture().use { f ->
        // The server keeps asking a busy MusicBrainz for up to 10.5 seconds before it answers.
        val seen = f.serve {
            Thread.sleep(11_000)
            json(release("${track(0, "pregap")},${track(1)},${track(2)},${track(3, "data", recording = false)}"))
        }
        val api = f.catalogApi()
        val page = api.musicReads.release(api.session.capture()!!, ReleaseGroupMbid(GROUP_ID), null, DiscoveryCalls()) { true }
        assertEquals(2, page.edition.songs); assertEquals(4, page.tracks.size); assertEquals(2, page.tracks.count { it.counted })
        assertNull("A data track cannot be added", page.tracks.last().song)
        assertEquals(1, seen.size)
    }

    @Test fun anUnorderedOrMismatchedReleaseIsNeverShownAsATracklist() {
        for (body in listOf(release("${track(2)},${track(1)}"), release(track(1)).replaceFirst(GROUP_ID, "not-an-id"), release(track(1)).replaceFirst(EDITION_ID, ARTIST_ID), release(track(1)).replace("\"position\":1,", "")))
            HttpsFixture().use { f ->
                f.serve { json(body) }
                val api = f.catalogApi()
                val failure = runCatching { api.musicReads.release(api.session.capture()!!, ReleaseGroupMbid(GROUP_ID), ReleaseMbid(EDITION_ID), DiscoveryCalls()) { true } }.exceptionOrNull()
                assertEquals(SafeFailure.Reason.InvalidResponse, (failure as SafeFailure).reason)
            }
    }

    /** MusicBrainz joins two entries for one album, and the old address answers with the album that is left. */
    @Test fun aMergedReleaseOpensUnderTheIdTheServerAnswersWith() = HttpsFixture().use { f ->
        val seen = f.serve { json(release("${track(1)},${track(2)}")) }
        val api = f.catalogApi()
        val page = api.musicReads.release(api.session.capture()!!, ReleaseGroupMbid(ARTIST_ID), null, DiscoveryCalls()) { true }
        assertEquals("/discover/releases/$ARTIST_ID", seen.single().path)
        assertEquals(GROUP_ID, page.group.value); assertEquals("Hill", page.title); assertEquals(2, page.tracks.size)
    }

    private val facts = SongFacts(RecordingMbid(id(1)), "Pop Off", "Beacon", "Hill", edition = ReleaseMbid(EDITION_ID), index = IndexRef(REF))
    private fun upload(n: Int = 1, more: String = "") = """{"url":"https://www.youtube.com/watch?v=fixture000$n","provider":"youtube","title":"Upload $n","uploader":"Channel","durationMs":147000,
        "fit":"possible","lengthDeltaMs":5715,"differs":false,"automatic":false$more}"""
    private fun uploads(rows: String, cloud: String = "ok") = """{"recording":{"mbid":"${id(1)}","title":"Pop Off","artist":"Beacon"},"query":"Beacon Pop Off",
        "providers":[{"provider":"youtube","status":"ok"},{"provider":"soundcloud","status":"$cloud"}],"uploads":[$rows]}"""

    @Test fun uploadsKeepTheServersOrderAndFactsAndNeverItsMessages() = HttpsFixture().use { f ->
        var reply = json(uploads("${upload(2, ",\"versionWord\":\"live\"")},${upload(1)}", cloud = "failed"))
        val seen = f.serve { reply }
        val api = f.catalogApi(); val scope = api.session.capture()!!
        fun read() = api.musicReads.uploads(scope, facts.recording, "pop off", IndexRef(REF), SourceProvider.YouTube, ReleaseMbid(EDITION_ID)) { true }
        val page = read()
        assertEquals(listOf("Upload 2", "Upload 1"), page.uploads.map { it.title })
        assertEquals("live", page.uploads[0].versionWord); assertEquals(5715L, page.uploads[0].lengthDeltaMs); assertEquals(setOf(SourceProvider.SoundCloud), page.failed)
        assertEquals(mapOf("q" to "pop off", "provider" to "youtube", "editionMbid" to EDITION_ID, "indexRef" to REF),
            seen.single().url.let { url -> url.queryParameterNames.associateWith(url::queryParameter) })
        for ((code, status, reason) in listOf(Triple("UNSUPPORTED_LINK", 400, MusicRefusal.UnsupportedLink), Triple("PROTECTED_LINK", 400, MusicRefusal.ProtectedLink), Triple("MUSIC_UNAVAILABLE", 503, MusicRefusal.Unavailable), Triple("NEW_CODE", 409, MusicRefusal.Other))) {
            reply = refusal(code, status)
            val refused = runCatching { read() }.exceptionOrNull() as MusicRefused
            assertEquals(reason, refused.reason); assertFalse("$refused ${refused.message}".contains("private"))
        }
    }

    private val dropped = CopyOnWriteArrayList<String>()
    private val announced = CopyOnWriteArrayList<TrackId?>()
    @Volatile private var heard: Map<String, ImportStatus?>? = null
    private fun adds(api: SoundQApi, jobs: MutableStateFlow<Map<String, ImportStatus?>>, io: CoroutineScope) =
        MusicAdds(api, io, { _, job -> jobs.value += job.value to ImportStatus.Queued; null }, { dropped += it.value }) { _, track, _ -> announced += track?.id }.also { adds -> io.launch { adds.observe(jobs.onEach { heard = it }) } }
    private fun until(what: String, condition: () -> Boolean) { repeat(300) { if (condition()) return; Thread.sleep(10) }; fail(what) }

    @Test fun addSendsIdentityOnlyUsesThePlayedChoiceAndIsAddedOnlyWithATrack() = HttpsFixture().use { f ->
        val added = """{"id":71,"title":"Pop Off","artist":"Beacon","album":"Hill","duration_ms":147000,"is_liked":false,"has_metadata_override":false,"mb_verified":false,
            "recording_mbid":"${id(1)}","release_group_mbid":"$GROUP_ID","release_mbid":"$EDITION_ID","disc_number":1,"track_number":3,"a_later_field":{"any":[1]}}"""
        var job = """{"job_id":"$JOB_ID","status":"complete","progress":100,"track_id":null,"source_type":"youtube","created_at":"2026-12-29T12:00:00Z"}"""
        val seen = f.serve { request -> when {
            request.path.endsWith("/add") -> if ("url" in request.fields) json("""{"jobId":"$JOB_ID","status":"queued","recordingMbid":"${id(1)}","chosen":"listener","missing":["edition","trackPosition"]}""", 201)
                else refusal("NO_SOURCE_FOUND", 409)
            request.path.startsWith("/downloads/") -> json(job)
            else -> json("""{"tracks":[$added],"total":1,"limit":100,"offset":0}""")
        } }
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val io = CoroutineScope(SupervisorJob() + Dispatchers.IO); val jobs = MutableStateFlow<Map<String, ImportStatus?>>(emptyMap())
        try {
            val adds = adds(api, jobs, io)
            fun now() = adds.find(scope, facts.recording)!!
            assertEquals(AddOutcome.NeedsSource, runBlocking { adds.add(scope, facts, null).await() })
            assertEquals(SourceNeed.NotFound, now().need); assertEquals(AddPhase.Idle, now().phase)
            val chosen = this@MusicDiscoverTest.chosen(1)
            adds.chose(scope, facts, chosen)
            assertEquals(SourceNeed.None, now().need); assertSame(chosen, now().pick)
            assertEquals(AddOutcome.Accepted, runBlocking { adds.add(scope, facts, now().pick).await() })
            val body = seen.last { it.path.endsWith("/add") }.fields
            assertEquals(mapOf("url" to chosen.source.url, "editionMbid" to EDITION_ID, "indexRef" to REF), body.mapValues { it.value.jsonPrimitive.content })
            assertEquals("An accepted job is still adding", AddPhase.Working, now().phase)
            jobs.value += JOB_ID to ImportStatus.Complete
            until("a finished job without a track is not in the Library") { now().phase == AddPhase.Unknown }
            job = job.replace("null", "71")
            jobs.value += JOB_ID to ImportStatus.Downloading
            until("the same job is running again") { now().phase == AddPhase.Working }
            jobs.value += JOB_ID to ImportStatus.Complete
            until("it is in the Library") { now().let { it.phase == AddPhase.Saved && it.track == TrackId(71) } }
            assertEquals("The real audio's own length", 147_000L, now().lengthMs)
            assertEquals("Pop Off", api.library(scope, LibraryQuery(), 0).tracks.single().title)
        } finally { io.cancel() }
    }

    @Test fun onlyAMissingSourceAsksForOne() = HttpsFixture().use { f ->
        var reply = refusal("NO_SOURCE_FOUND", 409)
        f.serve { reply }
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val io = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val chosen = this@MusicDiscoverTest.chosen(1)
            for ((code, status) in listOf("NO_SOURCE_FOUND" to 409, "SOURCES_UNAVAILABLE" to 503, "EDITION_MISMATCH" to 400, "INVALID_URL" to 400, "PROTECTED_LINK" to 400,
                "UPLOAD_ALREADY_USED" to 409, "INVALID_REQUEST" to 400, "RECORDING_NOT_FOUND" to 404, "DOWNLOAD_UNAVAILABLE" to 503, "MUSIC_UNAVAILABLE" to 503)) for (upload in listOf(null, chosen)) {
                reply = refusal(code, status)
                val adds = adds(api, MutableStateFlow(emptyMap()), io)
                val asks = upload == null && code in setOf("NO_SOURCE_FOUND", "SOURCES_UNAVAILABLE")
                assertEquals(code, if (asks) AddOutcome.NeedsSource else AddOutcome.Failed, runBlocking { adds.add(scope, facts, upload).await() })
                assertEquals(code, if (asks) AddPhase.Idle else AddPhase.Failed, adds.find(scope, facts.recording)!!.phase)
            }
        } finally { io.cancel() }
    }

    private fun chosen(n: Int) = MusicJson.uploads(Json.parseToJsonElement(uploads(upload(n))).jsonObject, facts.recording).uploads.single()
    private fun RecordedRequest.picks(n: Int) = fields["url"]?.jsonPrimitive?.content?.endsWith("fixture000$n") == true
    private fun accepted(job: String) = json("""{"jobId":"$job","status":"queued","recordingMbid":"${id(1)}","chosen":"listener"}""", 201)

    @Test fun anUploadSavedAsAnotherSongIsNamedAndAnotherOneCanBeChosen() = HttpsFixture().use { f ->
        var used = """{"code":"UPLOAD_ALREADY_USED","message":"private words","usedBy":{"recordingMbid":"${id(9)}","title":"Ever2Late!"}}"""
        f.serve { request -> if (request.picks(1)) json(used, 409) else accepted(JOB_ID) }
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val io = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val adds = adds(api, MutableStateFlow(emptyMap()), io)
            fun now() = adds.find(scope, facts.recording)!!
            assertEquals(AddOutcome.AlreadySaved("Ever2Late!"), runBlocking { adds.add(scope, facts, chosen(1)).await() })
            assertEquals(AddPhase.Failed, now().phase); assertEquals("Ever2Late!", now().usedBy)
            assertEquals("It does not mean no source was found", SourceNeed.None, now().need)
            for (other in listOf(used.replace("Ever2Late!", " "), """{"code":"UPLOAD_ALREADY_USED","usedBy":null}""")) {
                used = other
                assertEquals("A reply without the song's title", AddOutcome.Failed, runBlocking { adds.add(scope, facts, chosen(1)).await() })
            }
            assertEquals(AddOutcome.Accepted, runBlocking { adds.add(scope, facts, chosen(2)).await() })
            assertEquals(AddPhase.Working, now().phase); assertNull(now().usedBy)
        } finally { io.cancel() }
    }

    @Test fun theNewestChoiceTakesOverAndTheOlderDownloadIsForgotten() = HttpsFixture().use { f ->
        val second = JOB_ID.dropLast(1) + "2"
        val arrived = CountDownLatch(1); val release = CountDownLatch(1)
        val seen = f.serve { request -> when {
            request.path.startsWith("/downloads/") -> json("""{"job_id":"${request.path.substringAfterLast('/')}","status":"complete","progress":100,
                "track_id":${if (request.path.endsWith(second)) 72 else 71},"source_type":"youtube","created_at":"2026-12-29T12:00:00Z"}""")
            !request.path.endsWith("/add") -> json("""{"tracks":[],"total":0,"limit":100,"offset":0}""")
            request.picks(1) -> { arrived.countDown(); release.await(10, TimeUnit.SECONDS); accepted(JOB_ID) }
            request.picks(2) -> accepted(second)
            else -> refusal("PROTECTED_LINK", 400)
        } }
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val io = CoroutineScope(SupervisorJob() + Dispatchers.IO); val jobs = MutableStateFlow<Map<String, ImportStatus?>>(emptyMap())
        try {
            val adds = adds(api, jobs, io)
            fun now() = adds.find(scope, facts.recording)!!
            val first = adds.add(scope, facts, chosen(1))
            assertTrue(arrived.await(5, TimeUnit.SECONDS))
            val newer = adds.add(scope, facts, chosen(2))
            Thread.sleep(100)
            assertEquals("The newer choice waits its turn, so the server hears it last", 1, seen.count { it.path.endsWith("/add") })
            release.countDown()
            assertEquals("The older answer has nothing to tell", AddOutcome.Ignored, runBlocking { first.await() })
            assertEquals(AddOutcome.Accepted, runBlocking { newer.await() })
            assertEquals(second, now().job!!.value); assertEquals(setOf(JOB_ID), now().replaced.map { it.value }.toSet()); assertEquals(listOf(JOB_ID), dropped)

            // The same upload again is the same download, and a refused one leaves the running download alone.
            assertEquals(AddOutcome.Accepted, runBlocking { adds.add(scope, facts, chosen(2)).await() })
            assertEquals(second, now().job!!.value); assertEquals(listOf(JOB_ID), dropped)
            assertEquals(AddOutcome.Failed, runBlocking { adds.add(scope, facts, chosen(3)).await() })
            assertEquals(AddPhase.Working, now().phase); assertEquals(second, now().job!!.value)

            jobs.value += JOB_ID to ImportStatus.Failed
            Thread.sleep(100)
            assertEquals("The older job's failure is not this song's", AddPhase.Working, now().phase)
            jobs.value += JOB_ID to ImportStatus.Complete
            Thread.sleep(100)
            assertEquals(AddPhase.Working, now().phase)
            jobs.value += second to ImportStatus.Complete
            until("the newest upload is the one saved") { now().phase == AddPhase.Saved }
            assertEquals(TrackId(72), now().track)
        } finally { release.countDown(); io.cancel() }
    }

    /** Whatever finished behind the sheet, a pick is sent. The copy there is stays until the new one is saved in its place. */
    @Test fun aPickForASavedSongIsSentAndItsTrackTakesTheOldOnesPlace() = HttpsFixture().use { f ->
        fun job(n: Int) = JOB_ID.dropLast(1) + n
        var library = listOf(71)
        val seen = f.serve { request -> when {
            request.path.startsWith("/downloads/") -> { val n = request.path.last().digitToInt(); library = listOf(70 + n)
                json("""{"job_id":"${job(n)}","status":"complete","progress":100,"track_id":${70 + n},"source_type":"youtube","created_at":"2026-12-29T12:00:00Z"}""") }
            !request.path.endsWith("/add") -> json("""{"tracks":[${library.joinToString(",") { """{"id":$it,"title":"Pop Off","artist":"Beacon","album":"Hill","duration_ms":147000,"is_liked":false,"has_metadata_override":false,"mb_verified":false}""" }}],
                "total":${library.size},"limit":100,"offset":0}""")
            // The server knows which upload the copy in the Library came from.
            (1..4).any { request.picks(it) && library == listOf(70 + it) } -> json("""{"trackId":${library.single()},"recordingMbid":"${id(1)}"}""")
            else -> accepted(job((1..4).first { request.picks(it) }))
        } }
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val io = CoroutineScope(SupervisorJob() + Dispatchers.IO); val jobs = MutableStateFlow<Map<String, ImportStatus?>>(emptyMap())
        try {
            val adds = adds(api, jobs, io)
            fun now() = adds.find(scope, facts.recording)!!
            fun pick(n: Int, copy: Int? = null) = runBlocking { adds.add(scope, facts, chosen(n), copy?.let { TrackId(it.toLong()) }).await() }
            // These jobs run again under the same ID. A listener that missed the step between would see no change at all.
            fun tell(n: Int, status: ImportStatus) { until("the listener is up to date") { heard == jobs.value }; jobs.value += job(n) to status }
            fun finish(n: Int) { tell(n, ImportStatus.Complete); until("upload $n is saved") { now().phase == AddPhase.Saved } }
            fun sent() = seen.count { it.path.endsWith("/add") }
            library = emptyList()
            assertEquals(AddOutcome.Accepted, pick(1)); assertFalse(now().replaces); finish(1)
            assertEquals(TrackId(71), now().track); assertFalse("A first add replaces nothing", now().replaces)

            assertEquals("The pick is sent", AddOutcome.Accepted, pick(2)); assertEquals(2, sent())
            assertEquals(AddPhase.Working, now().phase); assertEquals("The copy to play meanwhile", TrackId(71), now().copy)
            assertEquals(TrackId(71), adds.changes.value.copy(TrackId(71)))
            finish(2)
            assertEquals(TrackId(72), now().track); assertTrue(now().replaces)
            assertEquals("A row with the old answer finds the new copy", TrackId(72), adds.changes.value.copy(TrackId(71)))
            // The next whole read has only the new one. That is no removal.
            assertEquals(1, api.music.accountCopies(scope, listOf(TrackId(72))) { true }.size)
            assertEquals(AddPhase.Saved, now().phase); assertTrue(adds.changes.value.gone.isEmpty())
            assertEquals(listOf(TrackId(71), TrackId(72)), announced)
            val batch = ImportBatchProgress(1, 0, 1, 0, 0)
            assertNull("Two downloads, one of them unknown to it", adds.batch(batch.copy(complete = 3)))
            assertEquals("The strip names the song", listOf(TrackId(72)), adds.batch(batch)!!.map { it.track })

            assertEquals(AddOutcome.AlreadyYours, pick(2)); assertEquals(3, sent())
            assertEquals(AddPhase.Saved, now().phase); assertEquals(TrackId(72), now().track)
            assertEquals("Nothing changed", 2, announced.size)

            // Going back to the copy you have takes back a pick that is still downloading.
            assertEquals(AddOutcome.Accepted, pick(3)); assertEquals(AddOutcome.AlreadyYours, pick(2))
            assertEquals(listOf(job(3)), dropped); assertEquals(TrackId(72), now().track); assertFalse(now().busy)

            assertEquals(AddOutcome.Accepted, pick(4)); tell(4, ImportStatus.Failed)
            until("the new download failed") { now().phase == AddPhase.Failed }
            assertEquals(1, adds.batch(ImportBatchProgress(2, 0, 0, 1, 0))!!.size)
            assertEquals(AddOutcome.Accepted, pick(4))
            assertEquals("A retry in the same batch is still one song", 1, adds.batch(ImportBatchProgress(2, 1, 0, 0, 0))!!.size)
            tell(4, ImportStatus.Downloading); until("it runs") { now().phase == AddPhase.Working }
            tell(4, ImportStatus.Failed); until("it failed again") { now().phase == AddPhase.Failed }
            assertEquals("The copy is still there", TrackId(72), adds.changes.value.copy(now().copy!!))
            // Saved in an earlier session: the row knows the copy, and this session did not add it.
            adds.retire()
            assertEquals(AddOutcome.Accepted, pick(1, copy = 72)); assertEquals(TrackId(72), now().copy); finish(1)
            assertEquals("Back to an upload it had before", TrackId(71), adds.changes.value.copy(TrackId(72)))
        } finally { io.cancel() }
    }

    /** After a restart the server's list is all there is. It is in no order, and a song may be in it more than once. */
    @Test fun aRestartFindsTheAddsThatWereRunningOrHadFailed() = HttpsFixture().use { f ->
        fun job(n: Int) = JOB_ID.dropLast(1) + n
        fun row(n: Int, song: Int?, status: String, minute: Int, track: Int? = null, chosen: String = "listener", extra: String = "") = """{"job_id":"${job(n)}","status":"$status","progress":5,"track_id":$track,
            "url":"https://www.youtube.com/watch?v=fixture000$n","source_type":"youtube","created_at":"2026-12-29T12:0$minute:00Z","error":"private words"${song?.let { """,
            "recording":{"mbid":"${id(it)}","title":"Song $it","chosen":"$chosen"$extra}""" }.orEmpty()}}"""
        val cover = "https://coverartarchive.org/release/$EDITION_ID/front-250"
        var rows = listOf(row(1, 1, "failed", 2, extra = ""","artist":"Beacon","album":"Hill","editionMbid":"$EDITION_ID","coverArtUrl":"$cover","durationMs":141285"""),
            row(2, 1, "failed", 1), row(3, 2, "downloading", 3, chosen = "automatic"), row(4, 3, "complete", 5, track = 73), row(5, 3, "failed", 4), row(6, null, "failed", 6),
            row(7, 4, "downloading", 7).replace(id(4), "not-an-id"),
            row(9, 5, "complete", 1, track = 75), row(0, 5, "failed", 8))
        val seen = f.serve { request -> if (request.path.endsWith("/add")) accepted(job(8)) else json("""{"jobs":[${rows.joinToString(",")}]}""") }
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val io = CoroutineScope(SupervisorJob() + Dispatchers.IO); val jobs = MutableStateFlow<Map<String, ImportStatus?>>(emptyMap())
        try {
            val adds = adds(api, jobs, io)
            fun song(n: Int) = adds.find(scope, RecordingMbid(id(n)))
            adds.resume(scope); adds.resume(scope)
            assertEquals("Once for each sign-in", listOf("/downloads"), seen.map { it.path })
            val failed = song(1)!!
            assertEquals(AddPhase.Failed, failed.phase); assertEquals("The newest one", job(1), failed.job!!.value)
            assertEquals(listOf("Song 1", "Beacon", "Hill", 141_285L, EDITION_ID), failed.song.let { listOf(it.title, it.artist, it.album, it.lengthMs, it.edition?.value) })
            assertEquals(listOf(cover), failed.song.covers.map { it.entryUrl })
            assertEquals(AddPhase.Working, song(2)!!.phase); assertTrue("It is followed again", job(3) in jobs.value)
            assertNull("It was saved after it had failed once", song(3)); assertNull("Nothing to go on", song(4))
            // It was to take the place of a copy, and that copy is still there.
            assertEquals(AddPhase.Failed to TrackId(75), song(5)!!.let { it.phase to it.copy })
            assertEquals(setOf(job(1), job(3), job(0)), adds.started(scope, adds.state.value).map { it.job!!.value }.toSet())
            assertEquals("An old failure is not part of what runs now", listOf("Song 2"), adds.batch(ImportBatchProgress(1, 1, 0, 0, 0))!!.map { it.song.title })

            // Retry asks for the upload the listener had picked.
            assertEquals(AddOutcome.Accepted, runBlocking { adds.add(scope, failed.song, failed.pick).await() })
            assertEquals(mapOf("url" to "https://www.youtube.com/watch?v=fixture0001", "editionMbid" to EDITION_ID), seen.last().fields.mapValues { it.value.jsonPrimitive.content })
            assertEquals(job(8), song(1)!!.job!!.value)
            assertNull("Its own match is made again", song(2)!!.pick)
            // The list still has the old failure, and it changes nothing that is newer here.
            adds.take(scope, api.recentImports(scope)); assertEquals(AddPhase.Working, song(1)!!.phase); assertEquals(job(8), song(1)!!.job!!.value)
        } finally { io.cancel() }
    }

    /** The server finishes an add whose answer was lost. Its list is where it turns up. */
    @Test fun anAddWhoseAnswerWasLostIsFoundInTheList() = HttpsFixture().use { f ->
        var list = "[]"
        f.serve { request -> when {
            request.path.endsWith("/add") -> MockResponse.Builder().code(503).build()
            request.path == "/downloads" -> json("""{"jobs":$list}""")
            else -> json("""{"tracks":[],"total":0,"limit":100,"offset":0}""")
        } }
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val io = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val adds = adds(api, MutableStateFlow(emptyMap()), io)
            fun now() = adds.find(scope, facts.recording)!!
            assertEquals(AddOutcome.Failed, runBlocking { adds.add(scope, facts, chosen(1)).await() })
            list = """[{"job_id":"$JOB_ID","status":"downloading","progress":5,"track_id":null,"source_type":"youtube","created_at":"2026-12-29T12:00:00Z","recording":{"mbid":"${id(1)}","title":"Pop Off","chosen":"listener"}}]"""
            adds.take(scope, api.recentImports(scope))
            assertEquals(AddPhase.Working, now().phase); assertEquals(JOB_ID, now().job!!.value)
            assertEquals("What the listener saw stays", "Hill", now().song.album); assertNotNull(now().pick)
        } finally { io.cancel() }
    }

    @Test fun anUncertainAddIsSentOnceAndAnotherAccountSeesNoneOfIt() = HttpsFixture().use { f ->
        val arrived = CountDownLatch(1); val release = CountDownLatch(1)
        val seen = f.serve { request ->
            if (request.path.endsWith("/add")) { arrived.countDown(); release.await(10, TimeUnit.SECONDS) }
            MockResponse.Builder().code(503).addHeader("Retry-After", "0").build()
        }
        val api = f.catalogApi(); val scope = api.session.capture()!!
        val io = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val adds = adds(api, MutableStateFlow(emptyMap()), io)
            val sent = adds.add(scope, facts, null)
            assertTrue(arrived.await(5, TimeUnit.SECONDS))
            assertEquals("A second tap while it is pending", AddOutcome.Ignored, runBlocking { adds.add(scope, facts, null).await() })
            release.countDown()
            assertEquals(AddOutcome.Failed, runBlocking { sent.await() })
            assertEquals(AddPhase.Failed, adds.find(scope, facts.recording)!!.phase)
            assertEquals(1, seen.count { it.path.endsWith("/add") })
            api.session.accept(api.session.beginIntent(), SecretTokens("b", "r", "B"))
            adds.retireObsolete()
            assertTrue(adds.state.value.isEmpty()); assertNull(adds.find(api.session.capture()!!, facts.recording))
            assertEquals(AddOutcome.Ignored, runBlocking { adds.add(scope, facts, null).await() })
        } finally { release.countDown(); io.cancel() }
    }
}
