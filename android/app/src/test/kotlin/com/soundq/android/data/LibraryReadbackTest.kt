package com.soundq.android.data

import com.soundq.android.data.catalog.RecordingMbid
import com.soundq.android.data.discovery.*
import com.soundq.android.playback.PreviewHandoffApplication
import com.soundq.android.data.catalog.ReleaseGroupMbid
import com.soundq.android.product.ProductViewModel
import com.soundq.android.product.discovery.MusicSong
import com.soundq.android.product.discovery.MusicSongActions
import com.soundq.android.product.discovery.RadarArtworkRoute
import com.soundq.android.product.discovery.song
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.RecordedRequest
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

private fun id(n: Int) = "eee11111-5555-4444-cccc-%012d".format(n)
private const val HILL = "aaa11111-5555-4444-cccc-000000000077"
private const val HILL_CD = """{"releaseMbid":"aaa11111-5555-4444-cccc-000000000078","date":"2026-08-10","discCount":1,"trackCount":3}"""
private fun facts(n: Int) = SongFacts(RecordingMbid(id(n)), "Song $n", "Beacon")

/** What a Library change may cost. The app's own graph joins Discover's adds to Library readbacks, as it does on a phone. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = PreviewHandoffApplication::class)
class LibraryReadbackTest {
    private val reads = CopyOnWriteArrayList<String>()
    private val open = AtomicInteger()
    private val most = AtomicInteger()
    private val library = CopyOnWriteArrayList<Int>()
    @Volatile private var gate: Semaphore? = null
    @Volatile private var heldAdd: CountDownLatch? = null
    @Volatile private var heldSearch: CountDownLatch? = null
    @Volatile private var total: (Int) -> Int = { library.size }
    private val asked = CopyOnWriteArrayList<String>()
    /** Off is a server from before one track could be asked for. */
    @Volatile private var filters = true
    /** What GET /downloads answers, or nothing when it fails. */
    @Volatile private var downloads: List<String>? = emptyList()

    private fun row(track: Int) = """{"id":$track,"title":"Song ${track - 70}","artist":"Beacon","album":"Hill","duration_ms":147000,"is_liked":false,"has_metadata_override":false,"mb_verified":false}"""
    private val app get() = RuntimeEnvironment.getApplication() as PreviewHandoffApplication
    private val graph get() = app.graph
    private val adds get() = graph.musicAdds
    private fun scope() = graph.session.capture()!!
    private fun readback(track: Int) = graph.api.trackDetailsSnapshot(scope(), TrackId(track.toLong())) { true }
    private fun phase(n: Int) = adds.state.value[facts(n).recording]?.phase

    private fun withGraph(run: () -> Unit) {
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.url.encodedPath.removePrefix("/api/v1")
                asked += "${request.method} $path"
                /** As the server answers a Discover question: the account's own copy is named on the song. */
                fun song(n: Int, recording: String) = """"$recording":"${id(n)}","title":"Song $n","artist":"Beacon","durationMs":141285${if (70 + n in library) ",\"trackId\":${70 + n}" else ""}}"""
                fun json(body: String, code: Int = 200) = MockResponse.Builder().code(code).addHeader("Content-Type", "application/json").body(body).build()
                return when {
                    path == "/library" -> {
                        reads += request.url.toString(); most.accumulateAndGet(open.incrementAndGet(), ::maxOf)
                        try {
                            gate?.tryAcquire(10, TimeUnit.SECONDS)
                            val words = request.url.queryParameter("q").orEmpty()
                            val one = request.url.queryParameter("track_id")?.toInt()?.takeIf { filters }
                            val rows = library.filter { (words.isEmpty() || "Song ${it - 70}" == words) && (one == null || it == one) }
                            val offset = request.url.queryParameter("offset")!!.toInt(); val limit = request.url.queryParameter("limit")!!.toInt()
                            json("""{"tracks":[${rows.drop(offset).take(limit).joinToString(",", transform = ::row)}],"total":${if (words.isEmpty() && one == null) total(offset) else rows.size},"limit":$limit,"offset":$offset}""")
                        } finally { open.decrementAndGet() }
                    }
                    path == "/downloads" -> downloads?.let { json("""{"jobs":[${it.joinToString(",")}]}""") } ?: json("{}", 503)
                    path == "/discover/music" -> {
                        val rows = (1..3).joinToString(",") { """{"kind":"song",${song(it, "mbid")}""" }
                        heldSearch?.await(10, TimeUnit.SECONDS)
                        json("""{"source":"index","match":"strong","liveAvailable":false,"partial":false,"hasMore":false,"results":[$rows]}""")
                    }
                    path == "/discover/releases/$HILL" -> json("""{"releaseGroupMbid":"$HILL","title":"Hill","artist":"Beacon","artistCredits":[],"releaseType":"EP","releaseDate":"2026-08-10",
                        "edition":$HILL_CD,"editions":[$HILL_CD],"editionsTruncated":false,"tracks":[${(1..3).joinToString(",") { """{"disc":1,"position":$it,"number":"$it","kind":"track",${song(it, "recordingMbid")}""" }}]}""")
                    path.startsWith("/library/tracks/") && request.method == "DELETE" -> {
                        library -= path.substringAfterLast("/").toInt()
                        MockResponse.Builder().code(204).build()
                    }
                    path.endsWith("/add") -> {
                        val n = path.substringBeforeLast("/").takeLast(12).toInt()
                        if (n == 1) heldAdd?.await(10, TimeUnit.SECONDS)
                        if (70 + n !in library) library += 70 + n
                        json("""{"trackId":${70 + n},"recordingMbid":"${id(n)}"}""")
                    }
                    else -> json("{}", 404)
                }
            }
        }
        try { run() } finally { gate?.release(1_000); heldAdd?.countDown(); heldSearch?.countDown(); app.graph.close(); app.fixture.close(); app.hardware.closeWorkers() }
    }
    private fun until(what: String, condition: () -> Boolean) { repeat(500) { if (condition()) return; Thread.sleep(10) }; fail(what) }
    /** How many more Library reads arrive while nothing else happens. */
    private fun after(ms: Long, act: () -> Unit): Int { val before = reads.size; act(); Thread.sleep(ms); return reads.size - before }
    private fun save(vararg songs: Int) = songs.forEach { n ->
        assertEquals(AddOutcome.Accepted, runBlocking { adds.add(scope(), facts(n), null).await() })
        until("song $n is saved") { phase(n) == AddPhase.Saved }
    }

    @Test fun savedSongsNeverTurnAReadbackIntoALoop() = withGraph {
        // Each save reads its own length. Nothing it learns is news to anyone else.
        assertTrue("two saves: $reads", after(1_500) { save(1, 2) } <= 4)
        // One read asked for, and one check that covers both saved songs.
        assertEquals("a readback: ${reads.takeLast(12)}", 2, after(3_000) { assertNotNull(readback(71)) })
        save(3, 4, 5)
        Thread.sleep(500)
        assertEquals("the number of saved songs changes nothing", 2, after(1_500) { assertNotNull(readback(72)) })
        (1..5).forEach { assertEquals(AddPhase.Saved, phase(it)) }
    }

    @Test fun aBurstOfReadbacksSharesOneCheckAndOwesOnlyOneMore() = withGraph {
        save(1, 2); Thread.sleep(500); most.set(0)
        val wait = Semaphore(1).also { gate = it }
        // The first readback goes through and its check is held open.
        val before = reads.size
        readback(71)
        until("the check is on the wire") { reads.size == before + 2 }
        repeat(20) { adds.recheck(scope()) }
        Thread.sleep(500)
        assertEquals("Nothing joins a check that is still open", before + 2, reads.size); assertEquals(1, most.get())
        wait.release(1_000)
        Thread.sleep(1_000)
        assertEquals("Twenty changes meanwhile are one more look", before + 3, reads.size); assertEquals(1, most.get())
    }

    @Test fun aSongRemovedHereOrElsewhereCanBeAddedAgain() = withGraph {
        save(1, 2, 3); Thread.sleep(500)
        // Another device removed it: any later readback notices, from whichever page asks.
        library -= 72
        readback(71)
        until("the song removed elsewhere") { phase(2) == null }
        Thread.sleep(500) // The one check that follows a readback.
        assertEquals(AddPhase.Saved, phase(1)); assertEquals(AddPhase.Saved, phase(3))
        // Removed on this phone: its own readback already answers, and nothing more is read.
        library -= 73
        assertEquals(1, after(1_000) { assertNull(readback(73)) })
        assertNull(phase(3)); assertEquals(AddPhase.Saved, phase(1))
        save(2, 3)
    }

    /** A finished download of song [n]. Without a song it is an ordinary link. */
    private fun finished(job: Int, n: Int?, track: Int, created: Int, completed: Int?) = """{"job_id":"123e4567-e89b-12d3-a456-${"%012d".format(job)}","status":"complete","progress":100,"track_id":$track,
        "source_type":"youtube","created_at":"2026-12-29T12:%02d:00Z","completed_at":${completed?.let { "\"2026-12-29T13:%02d:00Z\"".format(it) }}${n?.let { ""","recording":{"mbid":"${id(it)}","title":"Song $it","chosen":"listener"}""" }.orEmpty()}}""".format(created)
    private fun start() { adds.resume(scope()) }
    private fun readLibrary() = graph.api.library(scope(), LibraryQuery(), 0)
    private fun now(track: Int) = adds.changes.value.copy(TrackId(track.toLong()))?.value?.toInt()

    /** The app was closed when a newer pick took a copy's place. Only the server's list of downloads says which one it was. */
    @Test fun aCopyReplacedWhileTheAppWasClosedIsFollowedOnceTheLibraryHasLetGoOfIt() = withGraph {
        library += listOf(72, 76, 77)
        downloads = listOf(
            // The last one to finish counts, not the last one asked for.
            finished(1, 2, 72, created = 1, completed = 9), finished(2, 2, 82, created = 5, completed = 6), finished(3, 2, 92, created = 3, completed = 4),
            // The account put the first copy of this one back.
            finished(4, 6, 76, created = 1, completed = 1), finished(5, 6, 86, created = 2, completed = 2),
            // Neither names a song, so neither says anything.
            finished(6, null, 83, created = 1, completed = 1), finished(7, null, 77, created = 2, completed = 2),
            // One track under two songs could be either of them.
            finished(8, 7, 84, created = 1, completed = 1), finished(9, 7, 77, created = 2, completed = 2), finished(10, 8, 84, created = 3, completed = 3),
            // This song is gone altogether.
            finished(11, 9, 85, created = 1, completed = 1), finished(12, 9, 89, created = 2, completed = 2))
        assertEquals("The list of downloads asks the Library nothing", 0, after(800) { start() })
        assertEquals("And alone it proves nothing", 82, now(82))
        assertEquals(1, after(800) { readLibrary() })
        assertEquals(listOf(72, 72), listOf(now(82), now(92)))
        assertEquals("The account still has it", 76, now(76))
        assertEquals("No other track is touched", listOf(72, 83, 84, 85, 86, 89), listOf(72, 83, 84, 85, 86, 89).map(::now))
        assertTrue("Nothing was removed, added or announced", adds.changes.value.gone.isEmpty() && adds.state.value.isEmpty())

        // Opening Imports reads the same list again. What is settled stays settled.
        library -= 76
        start(); adds.take(scope(), graph.api.recentImports(scope())); readLibrary()
        assertEquals("It left the Library; nothing took its place", 76, now(76)); assertEquals(72, now(82))
        // Put back later, by an ordinary link.
        library += 82; readLibrary()
        assertEquals("The account has it again", 82, now(82)); assertEquals(72, now(92))
        graph.session.accept(graph.session.beginIntent(), SecretTokens("synthetic-fixture-access", "synthetic-fixture-refresh", "somebody-else"))
        until("another account starts without any of it") { now(92) == 92 }
    }

    @Test fun aLibraryReadInPartSaysOnlyWhatItShows() = withGraph {
        library += (200..260); library += 72
        downloads = listOf(finished(1, 2, 82, created = 1, completed = 1), finished(2, 2, 72, created = 2, completed = 2))
        start()
        readLibrary() // Twenty of sixty-two.
        assertEquals(82, now(82))
        (20..60 step 20).forEach { graph.api.library(scope(), LibraryQuery(), it) }
        assertEquals("The last page makes it whole", 72, now(82))
    }

    /** What the player does for a queued song, when nothing else has shown the whole Library. */
    @Test fun oneTrackAskedForByItsIdSettlesItWithoutReadingTheLibrary() = withGraph {
        library += (200..260); library += listOf(72, 76, 86)
        downloads = listOf(finished(1, 2, 82, created = 1, completed = 1), finished(2, 2, 72, created = 2, completed = 2),
            finished(3, 6, 76, created = 1, completed = 1), finished(4, 6, 86, created = 2, completed = 2))
        start()
        fun ask(track: Int) = graph.api.libraryTrack(scope(), TrackId(track.toLong())) { true }?.id?.value?.toInt()
        filters = false
        assertTrue("Other songs are no answer", runCatching { ask(82) }.isFailure)
        filters = true
        val before = reads.size
        assertNull(ask(82)); assertEquals("It is gone, and what came after it is not known to be there", 82, now(82))
        assertEquals(72, ask(72)); assertEquals(72, now(82))
        assertEquals(76, ask(76)); assertEquals("Both are there", 76, now(76)); assertNull(adds.changes.value.unsure(TrackId(76)))
        assertEquals(before + 3, reads.size); assertTrue(reads.drop(before).all { "track_id=" in it })

        // The new copy went as well. That one was removed.
        library -= 72
        assertNull(ask(72)); assertNull(now(82)); assertEquals(setOf(TrackId(72)), adds.changes.value.gone)
        library += 72
        assertEquals(72, ask(72)); assertEquals(72, now(82))
    }

    /** A row on screen still names the old copy, and the player asks about that one first. */
    @Test fun anOldCopyThatIsAskedAboutFirstIsNotARemovalEither() = withGraph {
        library += listOf(71, 72)
        val row = search()
        val other = TrackId(71)
        val gone = CopyOnWriteArrayList<TrackId>()
        val tell = graph.api.presence.onGone; graph.api.presence.onGone = { scope, tracks -> gone += tracks; tell(scope, tracks) }
        library -= setOf(71, 72); library += 82
        downloads = listOf(finished(1, 2, 72, created = 1, completed = 1), finished(2, 2, 82, created = 2, completed = 2),
            finished(3, 1, 71, created = 1, completed = 1), finished(4, 1, 81, created = 2, completed = 2))
        start(); until("the list is read") { adds.changes.value.unsure(TrackId(72)) != null }
        fun ask(track: Int) = graph.api.libraryTrack(scope(), TrackId(track.toLong())) { true }?.id?.value?.toInt()
        assertNull(ask(72)); assertEquals("Not known yet", emptyList<TrackId>(), gone.toList()); assertEquals(72L, row.copy())
        assertEquals(82, ask(82)); assertEquals(82L, row.copy()); assertEquals("It was replaced", emptyList<TrackId>(), gone.toList())
        // Here the new copy is gone as well, so the song really was removed.
        assertNull(ask(71)); assertEquals(emptyList<TrackId>(), gone.toList())
        assertNull(ask(81)); assertEquals(listOf(other), gone.toList()); assertNull(adds.changes.value.copy(other))
    }

    @Test fun aWholeReadJustBeforeTheListIsEnough() = withGraph {
        library += 72
        downloads = listOf(finished(1, 2, 82, created = 1, completed = 1), finished(2, 2, 72, created = 2, completed = 2))
        readLibrary()
        assertEquals(0, after(500) { start() })
        assertEquals(72, now(82))
    }

    @Test fun aReplacedCopyThatDiscoverKnewIsNotARemoval() = withGraph {
        library += 72
        val row = search()
        assertEquals(72L, row.copy())
        library -= 72; library += 82
        downloads = listOf(finished(1, 2, 72, created = 1, completed = 1), finished(2, 2, 82, created = 2, completed = 2))
        start(); readLibrary()
        assertEquals("The row goes on with the new copy", 82L, row.copy()); assertTrue(adds.changes.value.gone.isEmpty())
        // And when that one goes, the song can be added again.
        library -= 82; readLibrary()
        assertNull(row.copy())
    }

    @Test fun withoutTheListNothingIsGuessed() = withGraph {
        library += 72; downloads = null
        start(); readLibrary()
        assertEquals(82, now(82)); assertTrue(adds.changes.value.gone.isEmpty())
        downloads = listOf(finished(1, 2, 82, created = 1, completed = null), finished(2, 2, 72, created = 2, completed = null))
        start(); readLibrary()
        assertEquals("An answer without finishing times still has an order", 72, now(82))
    }

    private val actions by lazy { MusicSongActions(ProductViewModel(app), scope(), graph.io, RadarArtworkRoute()) }
    /** What a row of song 2 offers: a copy to play, or nothing, which is when Add and Choose source are there. */
    private fun MusicSong.copy() = actions.track(this)?.value
    private fun search() = graph.api.musicReads.search(scope(), "song", DiscoveryResultType.Song, valid = { true }).results[1].song()
    private fun remove(track: Int) = graph.api.trackDetailsRemove(scope(), TrackId(track.toLong())) { true }

    /** Saved in an earlier session, so only the server's answer says that it is in the Library. */
    @Test fun aSongTheServerCalledSavedIsOfferedAgainAtOnceWhenRemovedHere() = withGraph {
        library += listOf(71, 72)
        val found = search()
        val page = graph.api.musicReads.release(scope(), ReleaseGroupMbid(HILL), null, DiscoveryCalls()) { true }.tracks[1]
        val track = MusicSong(page, facts(2), page.trackId)
        assertEquals(72L, found.copy()); assertEquals(72L, track.copy())

        val before = asked.size
        remove(72)
        assertNull("a search result", found.copy()); assertNull("a release page", track.copy())
        assertEquals("Nothing is asked to find out", listOf("DELETE /library/tracks/72"), asked.drop(before))
        assertEquals("Its neighbour stays", 71L, graph.api.musicReads.search(scope(), "song", DiscoveryResultType.Song, valid = { true }).results[0].song().copy())

        // The same upload can come back as the same track, and the rows already on screen show it.
        save(2)
        assertEquals(72L, found.copy()); assertEquals(72L, track.copy())
        remove(72)
        assertNull(found.copy()); assertNull(phase(2))
    }

    @Test fun aSongRemovedElsewhereIsOfferedAgainAfterTheNextWholeRead() = withGraph {
        library += (1..45).map { 70 + it }
        val found = search()
        library -= 72
        // A filtered list, or the first page of a longer one, does not say what is missing.
        graph.library.refine(LibraryQuery(text = "Song 1")); assertEquals(72L, found.copy())
        graph.library.refine(LibraryQuery()); assertEquals(20, graph.library.state.value.rows.size); assertEquals(72L, found.copy())
        graph.library.loadMore(); assertEquals(72L, found.copy())
        graph.library.loadMore(); assertEquals(44, graph.library.state.value.rows.size)
        assertNull(found.copy())

        // Saved again elsewhere: the next answer that holds it says so, a page of the Library or Discover's own.
        library.add(0, 72)
        graph.library.refine(LibraryQuery()); assertEquals(72L, found.copy())
        library -= 72
        assertNull("Trying to play it is a whole read too", graph.api.music.accountCopy(scope(), TrackId(72)) { true }); assertNull(found.copy())
        library += 72
        assertEquals(72L, search().copy()); assertEquals(72L, found.copy())
    }

    @Test fun anAnswerFromBeforeTheRemovalNeverBringsTheSongBack() = withGraph {
        library += listOf(71, 72)
        val held = CountDownLatch(1).also { heldSearch = it }
        var late: MusicSong? = null
        val reading = kotlin.concurrent.thread { late = search() }
        until("the question is out") { asked.any { it == "GET /discover/music" } }
        remove(72)
        held.countDown(); reading.join(10_000)
        assertNull("The answer was already on its way", late!!.copy())

        // A list that changed while it was read is not a whole read.
        library.clear(); library += (1..130).map { 70 + it }
        val found = search(); assertEquals(72L, found.copy())
        library -= 72; total = { offset -> if (offset == 0) 130 else 129 }
        runCatching { graph.api.music.accountCopy(scope(), TrackId(72)) { true } }
        assertEquals(72L, found.copy())
    }

    @Test fun anotherAccountStartsWithNothingRemoved() = withGraph {
        library += listOf(71, 72)
        search(); remove(72)
        graph.session.accept(graph.session.beginIntent(), SecretTokens("c", "r-c", "another"))
        library += 72
        until("the other account is signed in") { graph.session.capture() != null }
        val theirs = MusicSongActions(ProductViewModel(app), scope(), graph.io, RadarArtworkRoute())
        assertEquals(72L, theirs.track(search())?.value)
    }

    @Test fun anAddSurvivesAnotherAddFromALaterPage() = withGraph {
        // Each page captures the account for itself. They are still the same signed-in account.
        val held = CountDownLatch(1).also { heldAdd = it }
        val first = adds.add(scope(), facts(1), null)
        save(2)
        held.countDown()
        assertEquals(AddOutcome.Accepted, runBlocking { first.await() })
        assertEquals("The earlier page's song is finished too", AddPhase.Saved, phase(1)); assertEquals(AddPhase.Saved, phase(2))
        assertEquals("and a third page sees both", setOf(AddPhase.Saved), setOf(1, 2).map { adds.find(scope(), facts(it).recording)?.phase }.toSet())
    }
}
