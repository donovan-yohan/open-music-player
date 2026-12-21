package com.soundq.android

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.ComposeTestRule
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.AuthState
import com.soundq.android.product.ProductViewModel
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockResponseBody
import mockwebserver3.RecordedRequest
import okio.BufferedSink
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

// AndroidJUnitRunner can reuse the application and service across test methods.
internal fun ComposeTestRule.retireOrdinarySession(app: IsolatedCallbackFixtureApplication) {
    val graph = app.graph
    val retired = runOnIdle {
        graph.controller.pause()
        graph.controller.clear()
        graph.session.revoke()
    }
    graph.session.clearRetired(retired)
    waitUntil(5000) {
        graph.session.state.value is AuthState.SignedOut &&
            graph.controller.state.value.let { !it.isPlaying && it.queue.isEmpty() }
    }
}

/** IsolatedCallbackFixtureRunner only. Keep the actual Library tap, signed media,
 * callback engine, MediaSession and natural end in the measurement. */
class OrdinaryStartupJourneyTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as IsolatedCallbackFixtureApplication

    @After fun finish() = compose.retireOrdinarySession(app)

    @Test fun firstTapRendersBeforeBodyCompletionAndNextIsReadyBeforeEnd() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val graph = app.graph
        compose.signInThroughSettings("ordinary@example.test", "test-only-password") {
            graph.session.state.value is AuthState.SignedIn
        }
        val model = compose.runOnIdle { ViewModelProvider(compose.activity)[ProductViewModel::class.java] }
        compose.waitUntil(15000) {
            graph.library.state.value.let { !it.loading && it.rows.size == 3 } &&
                graph.crossfadePreferences.state.value.ready && model.playback.value.arrangementService.isNotBlank()
        }
        assertEquals(0, graph.crossfadePreferences.state.value.seconds)
        assertEquals(0, graph.temporaryAudio.clear().failedFiles)
        val music = instrumentation.context.assets.open("callback/frontend.mp3").use { it.readBytes() }
        val server = ProductTransportFixture.server
        val original = server.dispatcher
        val first = AtomicInteger()
        val second = AtomicInteger()
        val signed = AtomicLong()
        val prefix = AtomicLong()
        val tail = AtomicLong()
        val secondRequest = AtomicLong()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                return when (request.url.encodedPath) {
                    "/api/v1/playback/urls" -> {
                        signed.compareAndSet(0, System.nanoTime())
                        original.dispatch(request)
                    }
                    "/media/1.mp3", "/media/2.mp3" -> {
                        check(request.headers["Authorization"] == null)
                        val one = request.url.encodedPath == "/media/1.mp3"
                        if (one) first.incrementAndGet() else {
                            second.incrementAndGet()
                            secondRequest.compareAndSet(0, System.nanoTime())
                        }
                        return MockResponse.Builder().addHeader("Content-Type", "audio/mpeg")
                            .body(object : MockResponseBody {
                                override val contentLength = music.size.toLong()
                                override fun writeTo(sink: BufferedSink) {
                                    if (one) {
                                        val bytes = 64 * 1024
                                        sink.write(music, 0, bytes).flush()
                                        prefix.set(System.nanoTime())
                                        // Deliberately slow the wire, not the caller or the renderer.
                                        TimeUnit.MILLISECONDS.sleep(1500)
                                        tail.set(System.nanoTime())
                                        sink.write(music, bytes, music.size - bytes).flush()
                                    } else {
                                        TimeUnit.MILLISECONDS.sleep(1200)
                                        sink.write(music).flush()
                                    }
                                }
                            }).build()
                    }
                    else -> original.dispatch(request)
                }
            }
        }
        val diagnostics = app.callbackPlayer.javaClass.getDeclaredMethod("nativeDiagnostics").apply { isAccessible = true }
        fun native() = JSONObject(diagnostics.invoke(app.callbackPlayer) as String)
        fun JSONObject.deck(slot: Int) = getJSONArray("decks").getJSONObject(slot)
        try {
            val row = compose.onNode(hasClickAction() and hasAnyDescendant(hasText("Fixture 1")) and
                hasAnyDescendant(hasContentDescription("More for Fixture 1")), useUnmergedTree = true)
                .performScrollTo().assertIsDisplayed()
            val tap = System.nanoTime()
            row.performClick()
            var start = 0L
            var outgoing = 0L
            compose.waitUntil(15000) {
                val snapshot = native()
                if (!snapshot.optBoolean("coherent")) return@waitUntil false
                val a = snapshot.deck(0)
                if (a.getBoolean("ready") && a.getBoolean("playing") &&
                    a.getLong("positionMs") > 0 && a.getLong("firstNonSilentRenderNanos") > tap &&
                    model.playback.value.let { it.isPlaying && it.title == "Fixture 1" && it.queue.size == 3 }) {
                    start = a.getLong("firstNonSilentRenderNanos")
                    outgoing = a.getLong("identity")
                    true
                } else false
            }
            assertTrue(outgoing > 0)
            val queue = model.playback.value.queue.map { it.occurrenceId }
            assertEquals(3, queue.distinct().size)
            var standby = 0L
            var secondStart = 0L
            var incoming = 0L
            var missing = 0L
            compose.waitUntil(24000) {
                val snapshot = native()
                if (!snapshot.optBoolean("coherent")) return@waitUntil false
                val a = snapshot.deck(0)
                val b = snapshot.deck(1)
                if (a.getLong("identity") == outgoing && a.getBoolean("playing")) {
                    missing = maxOf(missing, a.getLong("missingPcmFrames"))
                    if (b.getBoolean("ready") && !b.getBoolean("playing") && b.getLong("positionMs") == 0L)
                        standby = b.getLong("identity")
                }
                val selected = listOf(a, b).singleOrNull {
                    it.getLong("identity") != outgoing && it.getBoolean("playing") && it.getBoolean("ready") &&
                        it.getLong("positionMs") > 300 && it.getLong("firstNonSilentRenderNanos") > start
                }
                if (selected != null && model.playback.value.let { it.isPlaying && it.title == "Fixture 2" }) {
                    secondStart = selected.getLong("firstNonSilentRenderNanos")
                    incoming = selected.getLong("identity")
                    true
                } else false
            }
            val terminal = native().getJSONArray("terminalDecks").getJSONObject(0)
            assertEquals(outgoing, terminal.getLong("identity"))
            assertTrue(terminal.getLong("naturalEndCount") > 0)
            val receipt = JSONObject().put("tapToRenderNs", start - tap).put("tapToSignerNs", signed.get() - tap)
                .put("tapToPrefixNs", prefix.get() - tap).put("tapToTailNs", tail.get() - tap)
                .put("secondRequestNs", secondRequest.get() - start).put("renderSpacingNs", secondStart - start)
                .put("standbyUsed", standby > 0 && standby == incoming).put("missing", terminal.getLong("missingPcmFrames"))
                .put("sourceFrames", terminal.getLong("sourceFrames")).put("rate", terminal.getLong("sourceRate"))
                .put("firstGets", first.get()).put("secondGets", second.get())
            instrumentation.sendStatus(2, android.os.Bundle().apply { putString("playbackReceipt", receipt.toString()) })
            assertEquals(queue, model.playback.value.queue.map { it.occurrenceId })
            assertEquals(queue[1], model.playback.value.selectedOccurrence)
            assertNull(model.playback.value.error)
            assertEquals(1, first.get())
            assertEquals(1, second.get())
            assertTrue(signed.get() in tap..prefix.get() && tail.get() > prefix.get())
            assertTrue("First sound waited for the MP3 tail: $receipt", start < tail.get())
            assertTrue("The next queued track wasn't prepared: $receipt", standby > 0 && standby == incoming)
            assertEquals(0L, missing)
            assertEquals(0L, terminal.getLong("missingPcmFrames"))
        } finally {
            server.dispatcher = original
        }
    }
}
