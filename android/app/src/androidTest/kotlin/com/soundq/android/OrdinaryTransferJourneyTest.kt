package com.soundq.android

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.AuthState
import com.soundq.android.data.SecretTokens
import com.soundq.android.data.TrackId
import com.soundq.android.product.ProductViewModel
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockResponseBody
import mockwebserver3.RecordedRequest
import mockwebserver3.SocketEffect
import okio.BufferedSink
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** IsolatedCallbackFixtureRunner. Each barrier is below the real media grant,
 * so a new intent has to retire the socket, decoder and assignment, not a mock Job. */
class OrdinaryTransferJourneyTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as IsolatedCallbackFixtureApplication
    private val server get() = ProductTransportFixture.server
    private lateinit var original: Dispatcher
    private lateinit var model: ProductViewModel
    private lateinit var music: ByteArray
    private val held = CountDownLatch(1)
    private val release = CountDownLatch(1)
    private val signs = AtomicInteger()
    private val gets = AtomicInteger()
    private val diagnostics by lazy { app.callbackPlayer.javaClass.getDeclaredMethod("nativeDiagnostics").apply { isAccessible = true } }

    @Before fun start() {
        val graph = app.graph
        compose.signInThroughSettings("ordinary@example.test", "test-only-password") { graph.session.state.value is AuthState.SignedIn }
        model = compose.runOnIdle { ViewModelProvider(compose.activity)[ProductViewModel::class.java] }
        compose.waitUntil(15000) {
            graph.library.state.value.let { !it.loading && it.rows.size == 3 } && graph.storagePreferences.state.value.ready &&
                graph.crossfadePreferences.state.value.ready && model.playback.value.arrangementService.isNotBlank()
        }
        assertTrue(graph.storagePreferences.state.value.temporaryAudioEnabled)
        assertEquals(0, graph.temporaryAudio.clear().failedFiles)
        music = InstrumentationRegistry.getInstrumentation().context.assets.open("callback/frontend.mp3").use { it.readBytes() }
        original = server.dispatcher
    }

    @After fun finish() {
        release.countDown()
        if (::original.isInitialized) server.dispatcher = original
        if (::model.isInitialized) compose.runOnIdle { model.controller.pause() }
    }

    private fun tap(id: Int) {
        compose.onNode(hasClickAction() and hasAnyDescendant(hasText("Fixture $id")) and
            hasAnyDescendant(hasContentDescription("More for Fixture $id")), useUnmergedTree = true)
            .performScrollTo().assertIsDisplayed().performClick()
    }

    private fun deck(slot: Int = 0, condition: (JSONObject) -> Boolean): JSONObject {
        var observed: JSONObject? = null
        compose.waitUntil(5000) {
            val sample = JSONObject(diagnostics.invoke(app.callbackPlayer) as String)
            if (!sample.getBoolean("coherent")) return@waitUntil false
            observed = sample.getJSONArray("decks").getJSONObject(slot)
            condition(requireNotNull(observed))
        }
        return requireNotNull(observed)
    }

    private fun playing(id: Int) = deck {
        it.getBoolean("playing") && it.getBoolean("ready") && it.getLong("positionMs") > 100 &&
            it.getLong("firstNonSilentRenderNanos") > 0 && model.playback.value.let { p -> p.isPlaying && p.title == "Fixture $id" && p.error == null }
    }

    private fun intercept(descriptor: (() -> MockResponse?)? = null, media: () -> MockResponse?) {
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                when (request.url.encodedPath) {
                    "/api/v1/playback/urls" -> if (JSONObject(requireNotNull(request.body).utf8()).getJSONArray("trackIds").getLong(0) == 1L) {
                        signs.incrementAndGet()
                        descriptor?.invoke()?.let { return it }
                    }
                    "/media/1.mp3" -> {
                        check(request.headers["Authorization"] == null)
                        gets.incrementAndGet()
                        media()?.let { return it }
                    }
                }
                return original.dispatch(request)
            }
        }
    }

    private fun hold() {
        held.countDown()
        check(release.await(9, TimeUnit.SECONDS)) { "Old request was not retired in time" }
    }

    private fun slowBody(disconnect: Boolean = false): MockResponse {
        val response = MockResponse.Builder().addHeader("Content-Type", "audio/mpeg")
        if (disconnect) response.onResponseBody(SocketEffect.CloseSocket())
        return response.body(object : MockResponseBody {
            override val contentLength = music.size.toLong()
            override fun writeTo(sink: BufferedSink) {
                val prefix = 64 * 1024
                sink.write(music, 0, prefix).flush()
                hold()
                sink.write(music, prefix, music.size - prefix).flush()
            }
        }).build()
    }

    /** The first object arrives over roughly 12 seconds, in bursts fast enough
     * for continuous playback. No Seek, manual Next or retap helps the player. */
    @Test fun slowDownloadStartsBeforeCompletionAndAdvancesTwiceWithoutRetapping() =
        slowTransfer(Encoding.Gapless)

    @Test fun untaggedMp3PlaysOnOneTapOverASlowConnection() = slowTransfer(Encoding.Untagged)

    @Test fun finiteFallbackDoesNotSpendTheDecoderDeadlineOnNetworkInput() = slowTransfer(Encoding.Finite)

    @Test fun slowId3PrefixDoesNotSpendTheDecoderDeadlineBeforeTheFirstFrame() = slowTransfer(Encoding.Padded)

    private enum class Encoding { Gapless, Untagged, Finite, Padded }

    private fun slowTransfer(encoding: Encoding) {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val fixture = instrumentation.context.assets.open("listening-mp3/long-stereo.mp3").use { it.readBytes() }
        check(String(fixture, 80, 4, Charsets.US_ASCII) == "Info" && String(fixture, 200, 4, Charsets.US_ASCII) == "Lavc")
        val long = when (encoding) {
            Encoding.Gapless -> fixture
            Encoding.Padded -> {
                // Add 1 MiB of legal ID3v2.4 padding, preserving the original MPEG bytes.
                check(fixture.copyOfRange(6, 10).contentEquals(byteArrayOf(0, 0, 0, 34)))
                ByteArray(fixture.size + 1_048_576).also {
                    fixture.copyInto(it, endIndex = 44)
                    it[7] = 64 // Synchsafe size: 1 MiB + 34.
                    fixture.copyInto(it, destinationOffset = 44 + 1_048_576, startIndex = 44)
                }
            }
            // Strip the ID3 and metadata frame. The remaining 767 frames are untrimmed.
            Encoding.Untagged -> fixture.copyOfRange(1088, fixture.size)
            // A valid Info frame from an unrecognized encoder goes to the full-file reader.
            Encoding.Finite -> fixture.apply { "Test".toByteArray().copyInto(this, destinationOffset = 200) }
        }
        val requests = java.util.concurrent.atomic.AtomicIntegerArray(3)
        val prefix = java.util.concurrent.atomic.AtomicLong()
        val tail = java.util.concurrent.atomic.AtomicLong()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.url.encodedPath
                if (path == "/api/v1/playback/urls" && JSONObject(requireNotNull(request.body).utf8()).getJSONArray("trackIds").getLong(0) == 1L) {
                    val url = ProductTransportFixture.origin.resolve("/media/1.mp3")
                    return MockResponse.Builder().addHeader("Content-Type", "application/json")
                        .body("""{"urls":[{"trackId":1,"url":"$url","expiresAt":"2030-01-01T00:00:00Z","contentType":"audio/mpeg","sizeBytes":${long.size}}]}""").build()
                }
                if (!path.startsWith("/media/")) return original.dispatch(request)
                check(request.headers["Authorization"] == null)
                val id = path.removePrefix("/media/").removeSuffix(".mp3").toInt()
                requests.incrementAndGet(id - 1)
                if (id != 1) return original.dispatch(request)
                return MockResponse.Builder().addHeader("Content-Type", "audio/mpeg").body(object : MockResponseBody {
                    override val contentLength = long.size.toLong()
                    override fun writeTo(sink: BufferedSink) {
                        var at = 0
                        if (encoding == Encoding.Padded) repeat(16) {
                            sink.write(long, at, 64 * 1024).flush()
                            at += 64 * 1024
                            TimeUnit.MILLISECONDS.sleep(1100)
                        }
                        sink.write(long, at, 96 * 1024).flush()
                        at += 96 * 1024
                        prefix.set(System.nanoTime())
                        while (at < long.size) {
                            TimeUnit.MILLISECONDS.sleep(if (encoding == Encoding.Gapless || encoding == Encoding.Padded) 1100 else 1500)
                            val count = minOf(64 * 1024, long.size - at)
                            if (at + count == long.size) tail.set(System.nanoTime())
                            sink.write(long, at, count).flush()
                            at += count
                        }
                    }
                }).build()
            }
        }
        val row = compose.onNode(hasClickAction() and hasAnyDescendant(hasText("Fixture 1")) and
            hasAnyDescendant(hasContentDescription("More for Fixture 1")), useUnmergedTree = true).performScrollTo().assertIsDisplayed()
        val tap = System.nanoTime()
        row.performClick()
        val start = LongArray(3)
        val source = LongArray(3)
        val primed = LongArray(3)
        val finished = mutableListOf<JSONObject>()
        var queue = emptyList<String>()
        for (index in 0..2) {
            compose.waitUntil(27000) {
                if (encoding == Encoding.Padded && index == 0) {
                    assertNull("A healthy, incomplete ID3 prefix must not fail preparation", model.playback.value.error)
                }
                val snapshot = JSONObject(diagnostics.invoke(app.callbackPlayer) as String)
                if (!snapshot.getBoolean("coherent")) return@waitUntil false
                val decks = snapshot.getJSONArray("decks")
                val pair = listOf(decks.getJSONObject(0), decks.getJSONObject(1))
                val active = pair.singleOrNull { it.getBoolean("playing") && it.getBoolean("ready") &&
                    it.getLong("firstNonSilentRenderNanos") > tap && it.getLong("positionMs") >= 200 } ?: return@waitUntil false
                if (index > 0 && active.getLong("identity") == source[index - 1]) {
                    pair.singleOrNull { it.getBoolean("ready") && !it.getBoolean("playing") && it.getLong("positionMs") == 0L }
                        ?.let { primed[index] = it.getLong("identity") }
                }
                val p = model.playback.value
                if (!p.isPlaying || p.title != "Fixture ${index + 1}" || p.queue.size != 3) return@waitUntil false
                if (index == 0) queue = p.queue.map { it.occurrenceId }
                assertEquals(queue, p.queue.map { it.occurrenceId })
                assertEquals(queue[index], p.selectedOccurrence)
                assertNull(p.error)
                start[index] = active.getLong("firstNonSilentRenderNanos")
                source[index] = active.getLong("identity")
                if (index > 0) {
                    val terminal = snapshot.getJSONArray("terminalDecks")
                    val old = (0 until terminal.length()).mapNotNull { terminal.optJSONObject(it) }
                        .singleOrNull { it.optLong("identity") == source[index - 1] } ?: return@waitUntil false
                    assertTrue(old.getLong("naturalEndCount") > 0)
                    finished += old
                }
                true
            }
        }
        val report = JSONObject().put("tapToRenderNs", start[0] - tap).put("tapToPrefixNs", prefix.get() - tap)
            .put("tapToTailNs", tail.get() - tap).put("renderSpacingNs", start[1] - start[0]).put("secondSpacingNs", start[2] - start[1])
            .put("firstGets", requests[0]).put("secondGets", requests[1]).put("thirdGets", requests[2])
            .put("standbyUsed", (1..2).all { primed[it] != 0L && primed[it] == source[it] })
            .put("missing", finished.sumOf { it.getLong("missingPcmFrames") })
            .put("sourceFrames", finished[0].getLong("sourceFrames")).put("rate", finished[0].getLong("sourceRate"))
            .put("secondFrames", finished[1].getLong("sourceFrames")).put("secondRate", finished[1].getLong("sourceRate"))
        instrumentation.sendStatus(2, android.os.Bundle().apply { putString("playbackReceipt", report.toString()) })
        assertEquals(3, source.toSet().size)
        assertEquals(listOf(if (encoding == Encoding.Untagged) 883584L else 882000L, 529200L), finished.map { it.getLong("sourceFrames") })
        assertTrue(finished.all { it.getLong("sourceRate") == 44100L })
        assertTrue((0..2).all { requests[it] == 1 })
        assertTrue(tail.get() - prefix.get() >= TimeUnit.SECONDS.toNanos(12))
        if (encoding == Encoding.Padded) {
            assertTrue(prefix.get() - tap > TimeUnit.SECONDS.toNanos(15))
            assertTrue(start[0] >= prefix.get())
        } else if (encoding != Encoding.Gapless) assertTrue(tail.get() - prefix.get() > TimeUnit.SECONDS.toNanos(15))
        if (encoding == Encoding.Finite) assertTrue(start[0] >= tail.get())
        else assertTrue("First sound waited for the MP3 tail: $report", start[0] < tail.get())
        assertTrue("Both transitions must use the observed standby: $report", report.getBoolean("standbyUsed"))
        assertEquals(0L, report.getLong("missing"))
    }

    @Test fun aVisibleRowStartsWhileTheNextBrowsePageIsHeld() {
        val query = "Fixture"
        val all = (1..41).toList()
        val scan = CountDownLatch(1)
        val reads = AtomicInteger()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.url.encodedPath != "/api/v1/library" || request.url.queryParameter("q") != query)
                    return original.dispatch(request)
                val offset = request.url.queryParameter("offset")!!.toInt()
                val limit = request.url.queryParameter("limit")!!.toInt()
                if (limit == 20 && offset == 20) hold()
                if (limit == 100) { reads.incrementAndGet(); scan.countDown() }
                val rows = all.drop(offset).take(limit).joinToString(",") {
                    """{"id":$it,"title":"Fixture $it","artist":"Synthetic ensemble","duration_ms":12000,"is_liked":false}"""
                }
                return MockResponse.Builder().addHeader("Content-Type", "application/json")
                    .body("""{"tracks":[$rows],"total":${all.size},"limit":$limit,"offset":$offset}""").build()
            }
        }
        val library = app.graph.library
        compose.runOnIdle { model.refine(com.soundq.android.data.LibraryQuery(text = query)) }
        compose.waitUntil(5000) { library.state.value.let { !it.loading && it.rows.size == 20 && it.total == all.size } }
        assertTrue(scan.await(5, TimeUnit.SECONDS))
        compose.runOnIdle { model.loadMore() }
        assertTrue(held.await(5, TimeUnit.SECONDS))
        assertTrue(library.state.value.loading)
        tap(1)
        playing(1)
        assertEquals(1L, release.count)
        assertTrue(library.state.value.loading)
        assertEquals(all.map { it.toLong() }, model.playback.value.queue.map { it.trackId })
        val occurrences = model.playback.value.queue.map { it.occurrenceId }
        release.countDown()
        compose.waitUntil(5000) { library.state.value.let { !it.loading && it.rows.size >= 40 } }
        assertEquals(occurrences, model.playback.value.queue.map { it.occurrenceId })
        assertEquals(occurrences.first(), model.playback.value.selectedOccurrence)
        assertEquals(1, reads.get())
    }

    @Test fun anotherTapOvertakesAStalledSigner() {
        intercept(descriptor = { hold(); null }) { null }
        tap(1)
        assertTrue(held.await(5, TimeUnit.SECONDS))
        tap(3)
        playing(3)
        assertEquals(1L, release.count)
        release.countDown()
        deck { it.getLong("positionMs") > 500 && it.getBoolean("playing") }
        assertEquals(0, gets.get())
        assertEquals(1, signs.get())
        assertEquals("Fixture 3", model.playback.value.title)
    }

    @Test fun replacementDrainsAnAudibleBlockedTransferWithoutAdoptingItsCache() {
        intercept { slowBody() }
        tap(1)
        val first = playing(1)
        assertEquals(0L, first.getLong("sourceFrames"))
        assertTrue(held.await(1, TimeUnit.SECONDS))
        tap(3)
        val replacement = playing(3)
        assertNotEquals(first.getLong("identity"), replacement.getLong("identity"))
        assertEquals(1L, release.count)
        val graph = app.graph
        assertNull(graph.temporaryAudio.acquire(requireNotNull(graph.session.capture()), TrackId(1))?.use { it.size })
        assertEquals(1, gets.get())
        release.countDown()
        deck { it.getLong("positionMs") > 500 && it.getBoolean("playing") }
        assertEquals("Fixture 3", model.playback.value.title)
    }

    @Test fun pausedSeekCanReplaceAHeldSeekThenContinueAfterSeal() {
        intercept { slowBody() }
        tap(1)
        val start = playing(1)
        val id = start.getLong("identity")
        assertEquals(0L, start.getLong("sourceFrames"))
        compose.runOnIdle { model.controller.pause() }
        deck { !it.getBoolean("playing") && !model.playback.value.isPlaying }
        compose.runOnIdle { model.controller.seek(8500) }
        val far = deck { it.getLong("appliedSeekSequence") > 0 && it.getLong("positionMs") >= 8499 && !it.getBoolean("ready") }
        compose.runOnIdle { model.controller.seek(400) }
        val back = deck { it.getLong("appliedSeekSequence") > far.getLong("appliedSeekSequence") && it.getBoolean("ready") &&
            !it.getBoolean("playing") && it.getLong("positionMs") in 399..400 }
        assertEquals(id, back.getLong("identity"))
        assertEquals(1L, release.count)
        compose.runOnIdle { model.controller.toggle() }
        deck { it.getBoolean("playing") && it.getLong("positionMs") > 600 && it.getLong("sourceFrames") == 0L }
        release.countDown()
        val sealed = deck { it.getLong("sourceFrames") == 529200L && it.getBoolean("playing") }
        assertEquals(id, sealed.getLong("identity"))
        compose.runOnIdle { model.controller.seek(8500) }
        deck { it.getLong("identity") == id && it.getLong("positionMs") > 8600 && it.getBoolean("playing") }
        assertEquals(1, gets.get())
        assertEquals(1, signs.get())
        assertNull(model.playback.value.error)
    }

    @Test fun aBrokenBodyStaysOutOfCacheAndPlayRetriesThisOccurrence() {
        intercept { if (gets.get() == 1) slowBody(disconnect = true) else null }
        tap(1)
        val start = playing(1)
        val occurrence = requireNotNull(model.playback.value.selectedOccurrence)
        assertEquals(0L, start.getLong("sourceFrames"))
        release.countDown()
        compose.waitUntil(6000) { model.playback.value.let { !it.isPlaying && it.error != null && !it.preparing } }
        val graph = app.graph
        assertNull(graph.temporaryAudio.acquire(requireNotNull(graph.session.capture()), TrackId(1))?.use { it.size })
        assertEquals(1, gets.get())
        assertEquals(occurrence, model.playback.value.selectedOccurrence)
        compose.runOnIdle { model.controller.toggle() }
        val retry = playing(1)
        assertNotEquals(start.getLong("identity"), retry.getLong("identity"))
        assertEquals(occurrence, model.playback.value.selectedOccurrence)
        assertEquals(2, gets.get())
        assertEquals(2, signs.get())
    }

    private fun stagedCopies() = app.graph.directory.listFiles()!!.filter {
        it.name.startsWith("callback-") && it.extension == "encoded"
    }.toSet()

    @Test fun aColdStreamUsesOneSpoolAndClearCannotInterruptIt() = coldSpool(true)
    @Test fun cacheDisabledStreamsWithoutLeavingPlaybackFiles() = coldSpool(false)

    private fun coldSpool(cache: Boolean) {
        val graph = app.graph
        val prefs = graph.storagePreferences
        val existing = stagedCopies()
        if (!cache) assertTrue(prefs.setTemporaryAudio(requireNotNull(prefs.capture()), false) { true })
        try {
            intercept { slowBody() }
            tap(1)
            val start = playing(1)
            assertEquals(1L, release.count)
            assertEquals(0L, start.getLong("sourceFrames"))
            val status = graph.temporaryAudio.status()
            assertEquals(if (cache) 1 else 0, status.writingFiles)
            assertEquals("a stream must not leave a second full-track copy", emptySet<java.io.File>(), stagedCopies() - existing)
            if (cache) assertEquals(0, graph.temporaryAudio.clear().failedFiles)
            release.countDown()
            val complete = deck { it.getLong("sourceFrames") == 529200L && it.getBoolean("playing") && it.getLong("positionMs") > 600 }
            assertEquals(start.getLong("identity"), complete.getLong("identity"))
            assertEquals(0L, complete.getLong("missingPcmFrames"))
            assertEquals(0, graph.temporaryAudio.status().writingFiles)
            assertEquals(0, graph.temporaryAudio.status().files)
            assertEquals(1, gets.get())
            assertEquals(1, signs.get())
        } finally {
            release.countDown()
            if (!cache) assertTrue(prefs.setTemporaryAudio(requireNotNull(prefs.capture()), true) { true })
        }
    }

    @Test fun explicitDownloadKeepsTheVerifiedHandleThroughRemovalAndSeek() {
        val graph = app.graph
        val scope = requireNotNull(graph.session.capture())
        val store = graph.downloads
        val track = graph.library.state.value.rows.first()
        val existing = stagedCopies()
        store.load(scope)
        assertTrue(store.state.value.rows.none { it.track.id == track.id })
        intercept { null }
        val ticket = requireNotNull(store.claim(scope, track) { true })
        try {
            store.transfer(ticket)
            val saved = store.state.value.rows.single { it.track.id == track.id }
            assertTrue(store.ownsComplete(scope, saved))
            assertEquals(1, signs.get())
            assertEquals(1, gets.get())
            compose.runOnIdle { model.playDownload(scope, saved) { true } }
            val playing = playing(1)
            assertTrue(model.playback.value.localOnly)
            assertTrue(store.remove(scope, listOf(saved)))
            assertNull(store.acquire(scope, track.id)?.use { it.size })
            assertTrue("playing a download must not require a private copy", (stagedCopies() - existing).isEmpty())
            compose.runOnIdle { model.controller.seek(8500) }
            deck { it.getLong("identity") == playing.getLong("identity") && it.getLong("positionMs") > 8800 && it.getBoolean("playing") }
            assertEquals(1, signs.get())
            assertEquals(1, gets.get())
            assertNull(model.playback.value.error)
        } finally {
            compose.runOnIdle { model.controller.clear() }
            store.state.value.rows.singleOrNull { it.track.id == track.id }?.let { assertTrue(store.remove(scope, listOf(it))) }
        }
    }

    @Test fun warmReplaySurvivesClearingCacheWithoutAnotherMediaRequest() {
        val existing = stagedCopies()
        intercept { null }
        tap(1)
        val first = playing(1)
        val graph = app.graph
        val scope = requireNotNull(graph.session.capture())
        deck { it.getLong("sourceFrames") == 529200L && it.getBoolean("playing") }
        assertEquals(music.size.toLong(), graph.temporaryAudio.acquire(scope, TrackId(1))?.use { it.size })
        // Another tap during a live Play joins it. Pause first to request an actual replay.
        compose.runOnIdle { model.controller.pause() }
        deck { !it.getBoolean("playing") && !model.playback.value.isPlaying }
        tap(1)
        val second = deck { it.getLong("identity") != first.getLong("identity") && it.getBoolean("playing") &&
            it.getLong("firstNonSilentRenderNanos") > first.getLong("firstNonSilentRenderNanos") }
        val cleared = graph.temporaryAudio.clear()
        assertEquals(0, cleared.failedFiles)
        assertEquals("clearing must retain the actual playing cache lease", 1, cleared.deferredFiles)
        assertTrue("warm replay must not stage another copy", (stagedCopies() - existing).isEmpty())
        assertNull(graph.temporaryAudio.acquire(scope, TrackId(1))?.use { it.size })
        compose.runOnIdle { model.controller.seek(8500) }
        deck { it.getLong("identity") == second.getLong("identity") && it.getLong("positionMs") > 8800 && it.getBoolean("playing") }
        assertEquals(1, gets.get())
        assertEquals(1, signs.get())
        assertNull(model.playback.value.error)
        compose.runOnIdle { model.controller.clear() }
        compose.waitUntil(5000) { graph.temporaryAudio.status().deferredFiles == 0 && model.playback.value.queue.isEmpty() }
    }

    @Test fun identicalTapsDoNotRestartTheSignerOrThePlayingOccurrence() {
        intercept(descriptor = { hold(); null }) { null }
        tap(1)
        assertTrue(held.await(5, TimeUnit.SECONDS))
        val occurrence = requireNotNull(model.playback.value.selectedOccurrence)
        tap(1)
        tap(1)
        release.countDown()
        val running = playing(1)
        tap(1)
        val later = deck { it.getBoolean("playing") && it.getLong("positionMs") > running.getLong("positionMs") + 400 }
        assertEquals(running.getLong("identity"), later.getLong("identity"))
        assertEquals(occurrence, model.playback.value.selectedOccurrence)
        assertEquals(1, signs.get())
        assertEquals(1, gets.get())
    }

    @Test fun queuedPrefixPlaysAtEofWithoutReopeningOrWaitingForItsTail() {
        val starts = AtomicInteger()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.url.encodedPath != "/media/2.mp3") return original.dispatch(request)
                starts.incrementAndGet()
                return slowBody()
            }
        }
        tap(1)
        playing(1)
        deck { it.getLong("sourceFrames") == 529200L }
        val queue = model.playback.value.queue.map { it.occurrenceId }
        compose.runOnIdle { model.controller.seek(9000) }
        assertTrue(held.await(5, TimeUnit.SECONDS))
        val prepared = deck(1) { it.getBoolean("ready") && !it.getBoolean("playing") && it.getLong("sourceFrames") == 0L }
        assertEquals(queue[0], model.playback.value.selectedOccurrence)
        val running = deck(1) { it.getBoolean("playing") && it.getLong("positionMs") > 150 &&
            it.getLong("firstNonSilentRenderNanos") > 0 && model.playback.value.selectedOccurrence == queue[1] }
        assertEquals(1L, release.count)
        assertEquals(0L, running.getLong("sourceFrames"))
        assertEquals(prepared.getLong("identity"), running.getLong("identity"))
        release.countDown()
        val sealed = deck(1) { it.getBoolean("playing") && it.getLong("sourceFrames") == 529200L }
        assertEquals(running.getLong("identity"), sealed.getLong("identity"))
        assertEquals(1, starts.get())
        assertEquals(queue, model.playback.value.queue.map { it.occurrenceId })
        assertNull(model.playback.value.error)
    }

    @Test fun movingTheNextRowAfterStandbyIsReadyPlaysOnlyTheNewSuccessor() {
        tap(1)
        playing(1)
        deck { it.getLong("sourceFrames") == 529200L }
        val queue = model.playback.value.queue.map { it.occurrenceId }
        compose.runOnIdle { model.controller.seek(6800) }
        val held = deck(1) { it.getBoolean("ready") && !it.getBoolean("playing") && it.getLong("sourceFrames") > 0 }
        compose.runOnIdle { model.controller.move(queue[2], -1) }
        val after = listOf(queue[0], queue[2], queue[1])
        compose.waitUntil(3000) { model.playback.value.queue.map { it.occurrenceId } == after }
        val replacement = deck(1) { it.getLong("identity") != held.getLong("identity") && !it.getBoolean("playing") && it.getBoolean("ready") }
        val current = deck(1) { it.getBoolean("playing") && it.getLong("positionMs") > 150 &&
            model.playback.value.let { p -> p.isPlaying && p.selectedOccurrence == queue[2] && p.title == "Fixture 3" } }
        assertEquals(replacement.getLong("identity"), current.getLong("identity"))
        assertEquals(after, model.playback.value.queue.map { it.occurrenceId })
        assertNull(model.playback.value.error)
    }

    @Test fun aSingleTapRecoversOneTransientUnavailableMediaResponse() {
        intercept { if (gets.get() == 1) MockResponse.Builder().code(503).build() else null }
        tap(1)
        playing(1)
        assertEquals(2, gets.get())
        assertEquals(2, signs.get())
    }

    @Test fun aSingleTapRecoversOneTransientSignerFailure() {
        intercept(descriptor = { if (signs.get() == 1) MockResponse.Builder().code(502).build() else null }) { null }
        tap(1)
        playing(1)
        assertEquals(1, gets.get())
        assertEquals(2, signs.get())
    }

    @Test fun permanentRefusalIsNotRetriedAndAnotherSongCanPlay() {
        intercept { MockResponse.Builder().code(404).build() }
        tap(1)
        compose.waitUntil(6000) { model.playback.value.let { !it.isPlaying && it.error != null && !it.preparing } }
        tap(3)
        playing(3)
        assertEquals(1, gets.get())
        assertEquals(1, signs.get())
    }

    @Test fun aPersistentTransientFailureGetsOnlyOneRetry() {
        intercept { MockResponse.Builder().code(503).build() }
        tap(1)
        compose.waitUntil(6000) { model.playback.value.let { !it.isPlaying && it.error != null && !it.preparing } }
        tap(3)
        playing(3)
        assertEquals(2, gets.get())
        assertEquals(2, signs.get())
    }

    @Test fun immediateRetryAfterCannotMultiplyMediaOpens() {
        intercept { MockResponse.Builder().code(503).addHeader("Retry-After", "0").build() }
        tap(1)
        compose.waitUntil(6000) { model.playback.value.let { !it.isPlaying && it.error != null && !it.preparing } }
        tap(3)
        playing(3)
        assertEquals(2, gets.get())
        assertEquals(2, signs.get())
    }

    @Test fun signerAndMediaShareOneRetryAndDoNotIgnoreBackoff() {
        intercept(descriptor = { if (signs.get() == 1) MockResponse.Builder().code(503).addHeader("Retry-After", "0").build() else null }) {
            MockResponse.Builder().code(502).build()
        }
        tap(1)
        compose.waitUntil(6000) { model.playback.value.let { !it.isPlaying && it.error != null && !it.preparing } }
        tap(3)
        playing(3)
        assertEquals(1, gets.get())
        assertEquals(2, signs.get())
        intercept { MockResponse.Builder().code(503).addHeader("Retry-After", "10").build() }
        tap(1)
        compose.waitUntil(6000) { model.playback.value.let { !it.isPlaying && it.error != null && !it.preparing } }
        assertEquals(2, gets.get())
        assertEquals(3, signs.get())
    }

    @Test fun retiredAccountCannotSealOrResumeAnAudiblePrefix() {
        intercept { slowBody() }
        tap(1)
        val first = playing(1)
        assertEquals(0L, first.getLong("sourceFrames"))
        assertTrue(held.await(1, TimeUnit.SECONDS))
        val graph = app.graph
        compose.runOnIdle { graph.session.revoke() }
        deck { it.getLong("identity") == 0L && it.getInt("openDecoders") == 0 && !it.getBoolean("playing") }
        compose.waitUntil(5000) { graph.temporaryAudio.status().writingFiles == 0 && !model.playback.value.isPlaying }
        assertEquals(1L, release.count)
        release.countDown()
        assertEquals(0, graph.temporaryAudio.status().files)
        assertEquals(1, gets.get())
    }

    @Test fun cacheInspectionCannotStarveAnActiveStream() {
        intercept { slowBody() }
        tap(1)
        val start = playing(1)
        assertTrue(held.await(1, TimeUnit.SECONDS))
        assertEquals(0L, start.getLong("sourceFrames"))
        // Hold the directory lock past the playable prefix, just like a slow integrity check.
        val later = synchronized(app.graph.temporaryAudio) {
            release.countDown()
            deck { it.getLong("positionMs") >= 3350 && it.getLong("sourceFrames") == 529200L }
        }
        assertEquals(start.getLong("identity"), later.getLong("identity"))
        assertEquals(0L, later.getLong("missingPcmFrames"))
        assertEquals(1, gets.get())
        assertNull(model.playback.value.error)
    }

    @Test fun credentialsSavingAfterNativeAdmissionDoNotLoseTheTap() {
        intercept {
            MockResponse.Builder().addHeader("Content-Type", "audio/mpeg").body(object : MockResponseBody {
                override val contentLength = music.size.toLong()
                override fun writeTo(sink: BufferedSink) {
                    sink.write(music, 0, 4096).flush()
                    hold()
                    sink.write(music, 4096, music.size - 4096).flush()
                }
            }).build()
        }
        tap(1)
        val first = deck { it.getLong("identity") > 0 && it.getBoolean("preparing") && !it.getBoolean("playing") }
        assertTrue(held.await(2, TimeUnit.SECONDS))
        val session = app.graph.session
        val scope = checkNotNull(session.capture())
        val worker = Executors.newSingleThreadExecutor()
        val saving = CountDownLatch(1)
        val finish = CountDownLatch(1)
        app.beforeFixtureSessionSave = { saving.countDown(); check(finish.await(8, TimeUnit.SECONDS)) }
        try {
            val saved = worker.submit<Boolean> {
                session.refresh(scope) { SecretTokens("synthetic-fixture-access", "new-fixture-pair", scope.accountId) }
            }
            assertTrue(saving.await(3, TimeUnit.SECONDS))
            assertFalse(session.remoteCurrent(scope))
            release.countDown()
            // Require the real owner to sample this assignment repeatedly across the save.
            val frames = HashSet<String>()
            compose.waitUntil(3000) {
                val raw = diagnostics.invoke(app.callbackPlayer) as String
                val snapshot = JSONObject(raw)
                if (!snapshot.getBoolean("coherent")) return@waitUntil false
                val d = snapshot.getJSONArray("decks").getJSONObject(0)
                assertEquals(first.getLong("identity"), d.getLong("identity"))
                assertFalse(d.getBoolean("playing"))
                frames.add(raw)
                frames.size >= 4
            }
            finish.countDown()
            assertTrue(saved.get(3, TimeUnit.SECONDS))
            assertEquals(first.getLong("identity"), playing(1).getLong("identity"))
            assertEquals(1, gets.get())
            assertEquals(1, signs.get())
        } finally {
            finish.countDown()
            app.beforeFixtureSessionSave = null
            worker.shutdownNow()
        }
    }

    @Test fun anAdmittedSongSurvivesSameAccountCredentialSave() {
        intercept { slowBody() }
        tap(1)
        val first = playing(1)
        assertEquals(0L, first.getLong("sourceFrames"))
        assertTrue(held.await(1, TimeUnit.SECONDS))
        val session = app.graph.session
        val scope = checkNotNull(session.capture())
        val worker = Executors.newSingleThreadExecutor()
        val saving = CountDownLatch(1)
        val finish = CountDownLatch(1)
        app.beforeFixtureSessionSave = { saving.countDown(); check(finish.await(8, TimeUnit.SECONDS)) }
        try {
            val saved = worker.submit<Boolean> {
                session.refresh(scope) { SecretTokens("synthetic-fixture-access", "new-fixture-pair", scope.accountId) }
            }
            assertTrue(saving.await(3, TimeUnit.SECONDS))
            assertFalse(session.remoteCurrent(scope))
            release.countDown()
            val heldDeck = deck { it.getLong("positionMs") > first.getLong("positionMs") + 350 || it.getLong("identity") == 0L }
            assertEquals(first.getLong("identity"), heldDeck.getLong("identity"))
            assertTrue(heldDeck.getBoolean("playing"))
            assertFalse(session.remoteCurrent(scope))
            finish.countDown()
            assertTrue(saved.get(3, TimeUnit.SECONDS))
            val complete = deck { it.getLong("sourceFrames") == 529200L && it.getLong("positionMs") > 2600 && it.getBoolean("playing") }
            assertEquals(first.getLong("identity"), complete.getLong("identity"))
            assertEquals(0L, complete.getLong("missingPcmFrames"))
            assertEquals(1, gets.get())
            assertNull(model.playback.value.error)
        } finally {
            finish.countDown()
            app.beforeFixtureSessionSave = null
            worker.shutdownNow()
        }
    }

    @Test fun anEnteredSignerWaitsForASameAccountSaveWithoutAnotherTapOrRequest() {
        val replied = CountDownLatch(1)
        intercept(descriptor = { hold(); replied.countDown(); null }) { null }
        tap(1)
        assertTrue(held.await(5, TimeUnit.SECONDS))
        val session = app.graph.session
        val scope = checkNotNull(session.capture())
        val worker = Executors.newSingleThreadExecutor()
        val saving = CountDownLatch(1)
        val finish = CountDownLatch(1)
        app.beforeFixtureSessionSave = { saving.countDown(); check(finish.await(8, TimeUnit.SECONDS)) }
        try {
            val saved = worker.submit<Boolean> {
                session.refresh(scope) { SecretTokens("synthetic-fixture-access", "new-fixture-pair", scope.accountId) }
            }
            assertTrue(saving.await(3, TimeUnit.SECONDS))
            assertFalse(session.remoteCurrent(scope))
            release.countDown()
            assertTrue(replied.await(2, TimeUnit.SECONDS))
            // The signer call itself returned. No new media call may open
            // against credentials still waiting for secure storage.
            compose.waitUntil(3000) { app.fixtureClient.dispatcher.runningCalls().none { it.request().url.encodedPath == "/api/v1/playback/urls" } }
            assertFalse(session.remoteCurrent(scope))
            assertEquals(0, gets.get())
            finish.countDown()
            assertTrue(saved.get(3, TimeUnit.SECONDS))
            playing(1)
            assertEquals(1, gets.get())
            assertEquals(1, signs.get())
        } finally {
            finish.countDown()
            app.beforeFixtureSessionSave = null
            worker.shutdownNow()
        }
    }
}
