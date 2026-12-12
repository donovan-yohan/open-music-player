package com.soundq.android

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.AuthState
import com.soundq.android.product.ProductViewModel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import mockwebserver3.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/** Ordinary ProductFixtureRunner Activity and TLS peer; all audio and cues are synthetic. */
class PlayAlongJourneyTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()

    @Test fun nowPlayingLoadsMatchedLanesAndScrubsTogetherWithoutReopeningAudio() {
        val graph = (InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as SoundQApplication).graph
        val fixture = ProductTransportFixture
        val server = fixture.server
        val fallback = server.dispatcher
        val revision = "ab".repeat(32)
        val lyricRevision = "42".repeat(32)
        val post = CopyOnWriteArrayList<String>()
        val resolve = CopyOnWriteArrayList<String>()
        val poll = AtomicInteger()
        val finishChords = AtomicBoolean()
        val generated = AtomicBoolean()
        fixture.playAlongDescriptorRevisions = mapOf(1L to revision)
        val lyrics = """{"status":"ready","cues":{"provider":"amll","provider_id":"2","match":"isrc","timing":"word","lines":[{"start_ms":1000,"end_ms":4900,"text":"Silver skies","words":[{"start_ms":1000,"end_ms":2400,"text":"Silver"},{"start_ms":2400,"end_ms":4900,"text":" skies"}]},{"start_ms":6600,"end_ms":10700,"text":"Quiet stars","words":[{"start_ms":6600,"end_ms":8200,"text":"Quiet"},{"start_ms":8200,"end_ms":10700,"text":" stars"}]}]}}"""
        val chart = """{"status":"ready","chart":{"analyzer":"chordino","analyzer_version":"synthetic-v1","duration_ms":12000,"segments":[{"start_ms":0,"end_ms":4900,"symbol":"C"},{"start_ms":6600,"end_ms":10900,"symbol":"G"}]}}"""
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.url.encodedPath
                if (!path.startsWith("/api/v1/tracks/1/play-along")) return fallback.dispatch(request)
                fun response(code: Int, body: String) = MockResponse.Builder().code(code)
                    .addHeader("Content-Type", "application/json").addHeader("Cache-Control", "private, no-store").body(body).build()
                if (request.headers["Authorization"] != "Bearer synthetic-fixture-access") return response(401, "{}")
                if (request.method == "POST" && path.endsWith("/chords")) {
                    val body = request.body?.utf8().orEmpty()
                    post.add(body)
                    if (body != """{"source_revision":"$revision"}""") return response(409, """{"code":"SOURCE_CHANGED"}""")
                    generated.set(true)
                    return response(202, """{"status":"pending"}""")
                }
                val resolving = request.url.queryParameter("lyrics") == "resolve"
                if (resolving) {
                    val token = request.url.queryParameter("source_revision").orEmpty()
                    resolve.add(token)
                    if (token != revision) return response(409, """{"code":"SOURCE_CHANGED"}""")
                } else {
                    if (request.url.query != null) return response(400, "{}")
                    if (generated.get()) poll.incrementAndGet()
                }
                val chordLane = when {
                    finishChords.get() -> chart
                    generated.get() -> """{"status":"pending"}"""
                    else -> """{"status":"not_requested"}"""
                }
                val lyricLane = if (resolving) lyrics else """{"status":"not_requested"}"""
                return response(200, """{"track_id":1,"source_revision":"$revision","lyric_revision":"$lyricRevision","duration_ms":12000,"lyrics":$lyricLane,"chords":$chordLane}""")
            }
        }
        var restoreCache = false
        try {
            graph.session.retire()
            compose.signInThroughSettings("play-along@example.test", "test-only-password") { graph.session.state.value is AuthState.SignedIn }
            compose.waitUntil(10000) { graph.library.state.value.rows.isNotEmpty() && graph.storagePreferences.state.value.ready }
            if (graph.storagePreferences.state.value.temporaryAudioEnabled) {
                assertTrue(graph.storagePreferences.setTemporaryAudio(checkNotNull(graph.storagePreferences.capture()), false) { true })
                restoreCache = true
            }
            val model = compose.runOnIdle { ViewModelProvider(compose.activity)[ProductViewModel::class.java] }
            val row = hasText("Fixture 1") and hasClickAction() and hasAnyDescendant(hasContentDescription("More for Fixture 1"))
            compose.onNode(hasScrollToNodeAction()).performScrollToNode(row)
            compose.onNode(row).assertIsDisplayed().performClick()
            compose.waitUntil(15000) { model.playback.value.isPlaying && model.playback.value.playAlongSource?.revision == revision }
            val compact = hasText("Fixture 1") and hasClickAction() and !hasAnyDescendant(hasContentDescription("More for Fixture 1"))
            compose.onNode(compact).performClick()
            compose.onNode(hasContentDescription("Pause") and hasAnyAncestor(hasTestTag("player-body")))
                .performScrollTo().performClick()
            compose.waitUntil(10000) { !model.playback.value.isPlaying }
            compose.onNodeWithContentDescription("Whole queue clock").performScrollTo().performClick()
            val ready = model.playback.value
            val descriptors = fixture.requests.count { it == "POST /api/v1/playback/urls" }
            compose.onNodeWithContentDescription("Play Along").performScrollTo().assertIsDisplayed().performClick()
            compose.onNodeWithTag("play-along-screen").assertExists()
            compose.waitUntil(10000) { compose.onAllNodesWithText("Silver skies").fetchSemanticsNodes().isNotEmpty() }
            compose.onNodeWithText("Generate chords").assertIsDisplayed().performClick()
            compose.waitUntil(10000) { poll.get() >= 1 }
            compose.onNodeWithText("Preparing chords…").assertIsDisplayed()
            compose.onNodeWithText("Silver skies").assertIsDisplayed()
            finishChords.set(true)
            compose.waitUntil(10000) { compose.onAllNodesWithText("Estimated chords").fetchSemanticsNodes().isNotEmpty() }
            val before = model.playback.value.positionMs
            val clock = compose.onNodeWithTag("player-clock-progress").assertIsEnabled()
            val tooltip = compose.onNodeWithTag("playback-scrub-tooltip", useUnmergedTree = true)
            clock.performTouchInput { down(Offset(width * 0.20f, center.y)); moveTo(Offset(width * 0.71f, center.y)) }
            tooltip.assertIsDisplayed()
            compose.onNodeWithTag("play-along-lyric-1").assertIsSelected()
            compose.onNodeWithTag("play-along-chord-now").assertTextEquals("G")
            assertEquals(before, model.playback.value.positionMs)
            clock.performTouchInput { cancel() }
            compose.waitForIdle()
            tooltip.assertDoesNotExist()
            assertEquals(before, model.playback.value.positionMs)
            clock.performTouchInput { down(Offset(width * 0.20f, center.y)); moveTo(Offset(width * 0.71f, center.y)); up() }
            compose.waitUntil(10000) { model.playback.value.positionMs in 7600..9400 }
            compose.onNodeWithTag("play-along-chord-now").assertTextEquals("G")
            compose.onNodeWithTag("play-along-lyric-0").performClick()
            compose.waitUntil(10000) { model.playback.value.positionMs in 950..1250 }
            compose.onNodeWithTag("play-along-chord-now").assertTextEquals("C")
            if (InstrumentationRegistry.getArguments().getString("capturePlayAlong") == "true") {
                captureListeningStage("play-along")
            }
            // Use the actual rate command/receipt while Play Along is mounted. This
            // does not add a BPM editor or substitute a fake player/media clock.
            val pace = model.playback.value
            assertNotNull(pace.listeningSpeed)
            assertNull(pace.listeningSpeed?.unavailable)
            val acceptedSpeed = AtomicBoolean()
            compose.runOnIdle {
                model.controller.setListeningSpeed(pace, 0.75,
                    { model.playback.value.playAlongSource == pace.playAlongSource }, acceptedSpeed::set)
            }
            compose.waitUntil(10000) { acceptedSpeed.get() && model.playback.value.listeningSpeed?.accepted == 0.75 }
            val playAlong = hasAnyAncestor(hasTestTag("play-along-screen"))
            val primary = compose.onNode(hasContentDescription("Play") and playAlong).assertIsEnabled()
            // Play and Pause share the mounted transport action. Capture it before Play
            // so a second Espresso idle barrier can't run through the rest of this short source.
            val toggle = checkNotNull(primary.fetchSemanticsNode().config[SemanticsActions.OnClick].action)
            val runningCursor = AtomicLong(-1)
            val pauseAccepted = AtomicBoolean()
            val observer = compose.runOnIdle {
                CoroutineScope(Dispatchers.Main.immediate).launch(start = CoroutineStart.UNDISPATCHED) {
                    val playing = model.playback.first {
                        it.selectedOccurrence != pace.selectedOccurrence || it.isPlaying && it.positionMs >= 2600
                    }
                    if (playing.selectedOccurrence == pace.selectedOccurrence && playing.playAlongSource == pace.playAlongSource &&
                        playing.positionMs in 2600L until 4900L) {
                        runningCursor.set(playing.positionMs)
                        pauseAccepted.set(toggle())
                    }
                }
            }
            try {
                primary.performClick()
                compose.waitUntil(10000) { observer.isCompleted }
                assertTrue("Mounted transport did not pause the playing source inside the first cue", pauseAccepted.get())
                compose.waitUntil(10000) { !model.playback.value.isPlaying }
            } finally { observer.cancel() }
            val paused = model.playback.value
            val sampled = runningCursor.get()
            assertEquals("Selection after playback sample $sampled ms, pause ${paused.positionMs} ms", pace.selectedOccurrence, paused.selectedOccurrence)
            assertEquals("Play Along source after playback sample $sampled ms, pause ${paused.positionMs} ms", pace.playAlongSource, paused.playAlongSource)
            assertTrue("Pause left the first cue window: sample=$sampled ms, pause=${paused.positionMs} ms", paused.positionMs in 2600L until 4900L)
            compose.onNodeWithTag("play-along-lyric-0").assertIsSelected()
            compose.onNodeWithTag("play-along-chord-now").assertTextEquals("C")
            compose.onNodeWithContentDescription("Back to Now playing").performClick()
            compose.onNodeWithContentDescription("Whole queue clock").performScrollTo().assertIsSelected()
            assertFalse(model.playback.value.isPlaying)
            assertEquals(ready.selectedOccurrence, model.playback.value.selectedOccurrence)
            assertEquals(ready.queue, model.playback.value.queue)
            assertEquals(listOf(revision), resolve.toList())
            assertEquals(listOf("""{"source_revision":"$revision"}"""), post.toList())
            assertEquals(descriptors, fixture.requests.count { it == "POST /api/v1/playback/urls" })
        } finally {
            fixture.playAlongDescriptorRevisions = emptyMap()
            server.dispatcher = fallback
            if (restoreCache) graph.storagePreferences.capture()?.let { graph.storagePreferences.setTemporaryAudio(it, true) { true } }
            graph.session.retire()
        }
    }
}
