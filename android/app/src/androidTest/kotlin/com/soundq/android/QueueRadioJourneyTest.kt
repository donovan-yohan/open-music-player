package com.soundq.android

import android.graphics.Bitmap
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.ViewModelProvider
import androidx.media3.common.Player
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.AuthState
import com.soundq.android.data.preferences.EndOfQueue
import com.soundq.android.playback.QueueOrigin
import com.soundq.android.playback.nativeengine.NativeCallbackPlayer
import com.soundq.android.product.ProductViewModel
import mockwebserver3.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean

/** CallbackFrontendFixtureRunner: production playback, loopback TLS and the bundled MP3 fixture. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class QueueRadioJourneyTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()

    private fun capture(name: String) {
        compose.waitForIdle()
        val bitmap = checkNotNull(instrumentation.uiAutomation.takeScreenshot())
        try {
            File(instrumentation.targetContext.filesDir, "queue-radio-$name.png").outputStream().use {
                check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it))
            }
        } finally { bitmap.recycle() }
    }

    @Test fun manualThenSourceThenTwoRecommendationsAndOffBeforeTheNextCut() = exerciseQueue(wholeLibrary = false)

    @Test fun wholeLibraryCanRecommendEarlierSongsWithoutReplayingRequests() = exerciseQueue(wholeLibrary = true)

    @Test fun legacyLibraryOnlyFilteredQueueStillPrepares() = exerciseQueue(wholeLibrary = false, libraryOnly = true)

    @Test fun legacyLibraryOnlyWholeQueueStillPrepares() = exerciseQueue(wholeLibrary = true, libraryOnly = true)

    private fun exerciseQueue(wholeLibrary: Boolean, libraryOnly: Boolean = false) {
        val app = instrumentation.targetContext.applicationContext as CallbackFrontendFixtureApplication
        val graph = app.graph
        val server = ProductTransportFixture.server
        val fallback = server.dispatcher
        val ranks = CopyOnWriteArrayList<JSONObject>()
        val browsing = CopyOnWriteArrayList<JSONObject>()
        val catalog = AtomicBoolean()
        val songs = listOf("Night air", "Night train", "Night walk", "Sunrise", "Low tide", "Shore")
        val libraryOrder = listOf(4, 5, 6, 1, 2, 3)
        fun track(id: Int) = """{"id":$id,"title":"${songs[id-1]}","artist":"Harbour","durationMs":12000}"""
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                fun reply(body: String) = MockResponse.Builder().addHeader("Content-Type", "application/json")
                    .addHeader("Cache-Control", "private, no-store").body(body).build()
                return when (request.url.encodedPath) {
                    "/api/v1/library" -> {
                        val query = request.url.queryParameter("q").orEmpty()
                        val found = libraryOrder.filter { songs[it - 1].contains(query, ignoreCase = true) }
                        val rows = found.joinToString(",") {
                            track(it).dropLast(1).replace("durationMs", "duration_ms") + ",\"is_liked\":false}"
                        }
                        reply("""{"tracks":[$rows],"total":${found.size},"limit":20,"offset":0}""")
                    }
                    "/api/v1/radio/recommendations" -> {
                        val body = JSONObject(request.body!!.utf8())
                        if (body.getString("sources") == "catalog") catalog.set(true)
                        check(body.getString("context") == "song" && body.getInt("limit") == 5)
                        val excluded = body.getJSONArray("excludeTrackIds")
                        val next = (4..6).firstOrNull { id -> (0 until excluded.length()).none { excluded.getInt(it) == id } }
                        if (body.getJSONArray("seedTrackIds").getLong(0) == 2L) browsing += body else ranks += body
                        val row = next?.let {
                            val reason = if (it == 4) "close_tempo" else "similar_vibe"
                            """{"track":${track(it)},"reason":"$reason"}"""
                        }.orEmpty()
                        reply("""{"algorithmVersion":"context-radio-v3","recommendations":[$row]}""")
                    }
                    else -> fallback.dispatch(request)
                }
            }
        }
        try {
            graph.session.retire()
            compose.signInThroughSettings("radio@example.test", "test-only-password") { graph.session.state.value is AuthState.SignedIn }
            compose.waitUntil(15000) { graph.library.state.value.rows.size == songs.size && graph.listeningPreferences.capture() != null }
            // A whole-Library tap with Radio already on starts a personal station instead.
            val settings = graph.listeningPreferences
            if (settings.state.value.mode != EndOfQueue.Off) {
                assertTrue(settings.setMode(settings.capture()!!, EndOfQueue.Off) { graph.session.state.value is AuthState.SignedIn })
            }
            val model = compose.runOnIdle { ViewModelProvider(compose.activity)[ProductViewModel::class.java] }
            fun playing(id: Long, origin: QueueOrigin) {
                try {
                    compose.waitUntil(22000) {
                        val state = model.playback.value
                        val current = state.queue.singleOrNull { it.occurrenceId == state.selectedOccurrence }
                        if (!state.isPlaying || state.positionMs < 600 ||
                            current?.trackId != id || current.origin != origin) return@waitUntil false
                        compose.runOnIdle {
                            val native = app.callbackPlayer as NativeCallbackPlayer
                            if (native.currentMediaItem?.mediaId != current.occurrenceId ||
                                !native.isPlaying || native.currentPosition <= 0) return@runOnIdle false
                            assertEquals(model.playback.value.selectedOccurrence, native.currentMediaItem?.mediaId)
                            val diagnostics = JSONObject(native.nativeDiagnostics())
                            assertEquals(0, diagnostics.getInt("error"))
                            assertTrue(diagnostics.getLong("renderedFrames") > 0)
                            true
                        }
                    }
                } catch (error: ComposeTimeoutException) {
                    val observed = compose.runOnIdle {
                        val native = app.callbackPlayer as NativeCallbackPlayer
                        val state = model.playback.value
                        val track = state.queue.singleOrNull { it.occurrenceId == state.selectedOccurrence }?.trackId
                        val prepared = native.captureNaturalSuccessorOwner()?.let(native::preparedNaturalSuccessor)
                        "controller=$track/${state.positionMs}/${state.isPlaying}, native=${native.currentMediaItemIndex}/" +
                            "${native.currentPosition}/${native.isPlaying}, ready=${prepared != null}, requests=${ranks.size}"
                    }
                    throw AssertionError("Waiting for $origin track $id: $observed", error)
                }
            }
            if (!wholeLibrary) {
                compose.onNode(hasContentDescription("Library search query") and hasSetTextAction()).performTextReplacement("Night")
                compose.onNode(hasContentDescription("Search library") and hasClickAction()).performClick()
                compose.waitUntil(15000) { graph.library.state.value.let { !it.loading && it.query.text == "Night" && it.rows.size == 3 } }
            }
            val context = if (wholeLibrary) libraryOrder else listOf(1, 2, 3)
            compose.onNode(hasClickAction() and hasAnyDescendant(hasText("Night train")) and
                hasAnyDescendant(hasContentDescription("More for Night train")), useUnmergedTree = true).performScrollTo().performClick()
            playing(2L, QueueOrigin.Context)
            compose.onNodeWithContentDescription("Pause").performClick()
            val selected = model.playback.value.selectedOccurrence
            fun paused(size: Int) = compose.waitUntil(12000) { compose.runOnIdle {
                acknowledgedQueueObservation(model).readback.acknowledged(size, selected)
            } }
            paused(context.size)
            compose.onNodeWithContentDescription("More for Night air").performScrollTo().performClick()
            compose.onNodeWithText("Add to listening queue").performScrollTo().performClick()
            paused(context.size + 1)
            val original = model.playback.value.queue
            assertEquals((context.dropLast(1) + listOf(1, 3)).map { it.toLong() }, original.map { it.trackId })
            assertEquals(listOf(original[original.lastIndex - 1]), original.filter { it.manual })
            compose.onNodeWithContentDescription("Open listening queue").performClick()
            val queueList = compose.onNode(hasScrollToIndexAction() and hasAnyAncestor(isDialog()))
            fun visibleRequest() {
                queueList.performScrollToNode(hasText("Queued by you"))
                compose.onNodeWithText("Queued by you").assertIsDisplayed()
            }
            visibleRequest()
            if (wholeLibrary) {
                compose.onNodeWithContentDescription("Queue actions").performClick()
                compose.onNodeWithText("Browse similar songs").performClick()
                compose.waitUntil(10000) { browsing.isNotEmpty() }
                assertEquals("playlist", browsing.single().getString("mode"))
                assertEquals("[2]", browsing.single().getJSONArray("seedTrackIds").toString())
                assertEquals("[2,1]", browsing.single().getJSONArray("excludeTrackIds").toString())
                compose.waitUntil(10000) { compose.onAllNodesWithText("Close tempo", substring = true).fetchSemanticsNodes().isNotEmpty() }
                compose.onNodeWithContentDescription("Close Song radio").performClick()
                paused(original.size)
            }
            val radio = compose.onNode(hasText("Radio after queue") and isToggleable())
            radio.assertIsOff().performClick()
            compose.waitUntil(10000) { graph.listeningPreferences.state.value.mode == EndOfQueue.ContextRadio }
            radio.assertIsOn()
            fun visiblePick(id: Int) {
                val pick = hasContentDescription("${songs[id - 1]}, Harbour") and hasAnyAncestor(isDialog()) and
                    SemanticsMatcher.keyIsDefined(androidx.compose.ui.semantics.SemanticsProperties.Disabled)
                // History can push the lazy footer below the viewport after each handoff.
                queueList.performScrollToIndex(model.playback.value.queue.lastIndex)
                compose.waitUntil(8000) { compose.onAllNodes(pick).fetchSemanticsNodes().size == 1 }
                val row = compose.onNode(pick).performScrollTo().assertIsDisplayed().assertIsNotEnabled()
                val header = compose.onNodeWithText("Up next from radio").assertIsDisplayed()
                assertTrue(header.fetchSemanticsNode().boundsInRoot.bottom <= row.fetchSemanticsNode().boundsInRoot.top)
            }
            visiblePick(4)
            assertEquals("all", browsing.single().getString("sources"))
            assertEquals(if (wholeLibrary) "[2]" else "[2,1]", browsing.single().getJSONArray("seedTrackIds").toString())
            assertEquals(if (wholeLibrary) "[2,1]" else "[2,1,3]", browsing.single().getJSONArray("excludeTrackIds").toString())
            if (libraryOnly) {
                assertTrue(settings.setMode(settings.capture()!!, EndOfQueue.SimilarTrackRadio) { true })
                compose.waitUntil(8000) { browsing.size == 2 }
                visiblePick(4)
                assertEquals("library", browsing.last().getString("sources"))
                radio.assertIsOn()
            }
            paused(original.size)
            assertEquals(original, model.playback.value.queue)
            capture("on")
            compose.onNodeWithText("Waveforms").performClick()
            radio.assertDoesNotExist()
            compose.onNodeWithText("List").performClick()
            compose.onNodeWithText("Listening queue").assertIsDisplayed()
            if (!wholeLibrary) {
                compose.onNodeWithContentDescription("Queue actions").performClick()
                compose.onNodeWithText("Arrangement list").performClick()
                compose.onNodeWithContentDescription("Arrangement tracks, ${original.size} songs").assertIsDisplayed()
                radio.assertDoesNotExist()
                compose.showSourceListeningQueue()
            }
            radio.assertIsOn()
            visibleRequest()
            paused(original.size)
            assertEquals(original, model.playback.value.queue)
            visiblePick(4)
            assertEquals(if (libraryOnly) 2 else 1, browsing.size)
            compose.onNode(hasContentDescription("Play") and hasAnyAncestor(isDialog())).performClick()
            playing(2L, QueueOrigin.Context)
            playing(1L, QueueOrigin.Manual)
            assertTrue(ranks.isEmpty())
            playing(3L, QueueOrigin.Context)
            compose.waitUntil(8000) { compose.runOnIdle {
                val native = app.callbackPlayer as NativeCallbackPlayer
                native.isPlaying && native.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 3L &&
                    native.captureNaturalSuccessorOwner()?.let(native::preparedNaturalSuccessor)
                        ?.item?.mediaMetadata?.extras?.getLong("trackId") == 4L
            } }
            // Queue already accepted this rank before either the request or the source finished.
            assertTrue(ranks.isEmpty())
            visiblePick(4)
            playing(4L, QueueOrigin.Continuation)
            visiblePick(5)
            capture("first")
            playing(5L, QueueOrigin.Continuation)
            visiblePick(6)
            compose.waitUntil(8000) { compose.runOnIdle {
                val native = app.callbackPlayer as NativeCallbackPlayer
                native.captureNaturalSuccessorOwner()?.let(native::preparedNaturalSuccessor)
                    ?.item?.mediaMetadata?.extras?.getLong("trackId") == 6L
            } }
            val current = model.playback.value
            assertEquals(original, current.queue.take(original.size))
            assertEquals(listOf(4L, 5L), current.queue.drop(original.size).map { it.trackId })
            assertTrue(current.queue.drop(original.size).none { it.manual })
            assertEquals(listOf("close_tempo", "similar_vibe"), current.queue.drop(original.size).map { it.radioReason })
            assertEquals(current.queue.size, current.queue.distinctBy { it.occurrenceId }.size)
            compose.onNodeWithText("Radio continuation · Close tempo").assertIsDisplayed()
            compose.onNodeWithText("Radio continuation · Similar vibe").assertIsDisplayed()
            capture("playing")
            radio.assertIsOn().performClick()
            compose.waitUntil(8000) { graph.listeningPreferences.state.value.mode == EndOfQueue.Off }
            radio.assertIsOff()
            compose.onNodeWithText("Up next from radio").assertDoesNotExist()
            assertTrue(model.playback.value.isPlaying)
            assertEquals(current.selectedOccurrence, model.playback.value.selectedOccurrence)
            compose.waitUntil(18000) { !model.playback.value.isPlaying && compose.runOnIdle { app.callbackPlayer.playbackState == Player.STATE_ENDED } }
            assertEquals(current.queue, model.playback.value.queue)
            assertEquals(current.selectedOccurrence, model.playback.value.selectedOccurrence)
            assertFalse(catalog.get())
            val sources = if (libraryOnly) "library" else "all"
            assertTrue(ranks.all { it.optString("mode") == "playlist" && it.getString("sources") == sources })
            assertEquals(if (libraryOnly) 2 else 1, browsing.size)
            assertEquals(listOf("[4,3,1,2]", "[5,4,3,1,2]"), ranks.map { it.getJSONArray("seedTrackIds").toString() })
            val variation = (browsing + ranks).map { it.getInt("variation") }.distinct().single()
            assertTrue(variation > 0)
            capture("off")
        } catch (error: Throwable) {
            runCatching { capture("failure") }
            throw error
        } finally {
            server.dispatcher = fallback
            graph.session.retire()
        }
    }
}
