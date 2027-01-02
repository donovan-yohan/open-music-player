package com.soundq.android.data

import com.soundq.android.data.catalog.RecordingMbid
import com.soundq.android.data.discovery.*
import com.soundq.android.playback.PreviewHandoffApplication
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
                fun json(body: String, code: Int = 200) = MockResponse.Builder().code(code).addHeader("Content-Type", "application/json").body(body).build()
                return when {
                    path == "/library" -> {
                        reads += request.url.toString(); most.accumulateAndGet(open.incrementAndGet(), ::maxOf)
                        try {
                            gate?.tryAcquire(10, TimeUnit.SECONDS)
                            json("""{"tracks":[${library.joinToString(",", transform = ::row)}],"total":${library.size},"limit":${request.url.queryParameter("limit")},"offset":0}""")
                        } finally { open.decrementAndGet() }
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
        try { run() } finally { gate?.release(1_000); heldAdd?.countDown(); app.graph.close(); app.fixture.close(); app.hardware.closeWorkers() }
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
        assertEquals(AddPhase.Saved, phase(1)); assertEquals(AddPhase.Saved, phase(3))
        // Removed on this phone: its own readback already answers, and nothing more is read.
        library -= 73
        assertEquals(1, after(1_000) { assertNull(readback(73)) })
        assertNull(phase(3)); assertEquals(AddPhase.Saved, phase(1))
        save(2, 3)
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
