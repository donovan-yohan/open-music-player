package com.soundq.android

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.*
import com.soundq.android.data.preferences.EndOfQueue
import com.soundq.android.playback.nativeengine.NativeCallbackPlayer
import com.soundq.android.product.ProductViewModel
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import java.io.File

/** End-to-end catalog acceptance against an isolated SoundQ instance (NativeJamBackendRunner).
 * The fixture starts with Cedar in After hours, short silent full songs and public catalog metadata.
 * Never point this test at an existing account or use a live provider.
 */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class CatalogReceivingTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private val app get() = instrumentation.targetContext.applicationContext as NativeJamBackendApplication
    private val graph get() = app.graph
    private val api get() = graph.api
    private val model get() = compose.runOnIdle { ViewModelProvider(compose.activity)[ProductViewModel::class.java] }
    private fun phase(text: String) {
        check(text.matches(Regex("[a-z0-9 -]+")))
        File(instrumentation.targetContext.filesDir,"journey.txt").appendText(text + "\n")
    }
    private fun capture(tag: String) {
        if (tag in setOf("mixed", "linked", "hidden", "suggestions", "add", "after-add")) {
            // The semantics tree can update before the previous surface has left the display.
            instrumentation.waitForIdleSync()
            instrumentation.uiAutomation.waitForIdle(350, 3000)
        }
        val image=checkNotNull(instrumentation.uiAutomation.takeScreenshot())
        try {
            File(instrumentation.targetContext.filesDir,"$tag.png").outputStream().use {
                check(image.compress(android.graphics.Bitmap.CompressFormat.PNG,100,it))
            }
        } finally { image.recycle() }
    }
    private fun signIn(count:Int) {
        phase("starting")
        compose.signInThroughSettings("tester@example.test", "fixture-only-password") {graph.session.state.value is AuthState.SignedIn}
        phase("logged in")
        compose.waitUntil(15000) { graph.library.state.value.let { !it.loading && it.error==null && it.rows.size==count } }
        phase("library loaded")
    }
    private fun diagnostics() = compose.runOnIdle { JSONObject((app.callbackPlayer as NativeCallbackPlayer).nativeDiagnostics()) }
    private fun choose(name: String, pause: Boolean = true) {
        val vm = model
        compose.onNode(hasContentDescription("Library search query") and hasSetTextAction()).performTextReplacement(name)
        compose.onNode(hasContentDescription("Search library") and hasClickAction()).performClick()
        compose.waitUntil(15000) {graph.library.state.value.let { !it.loading && it.error==null && it.query.text==name && it.rows.singleOrNull()?.title==name }}
        val selected=graph.library.state.value.rows.single().id.value
        phase("search ${name.lowercase()}")
        compose.onNode(hasClickAction() and hasAnyDescendant(hasText(name)) and
            hasAnyDescendant(hasContentDescription("More for $name")),useUnmergedTree=true).performScrollTo().performClick()
        compose.waitUntil(18000){vm.playback.value.let {it.isPlaying && it.positionMs>=350 && it.queue.singleOrNull()?.trackId==selected}}
        val info=diagnostics()
        assertEquals(0,info.getInt("error"));assertTrue(info.getLong("renderedFrames")>0L)
        phase("playing ${name.lowercase()} ${info.getLong("renderedFrames")} frames")
        if (!pause) return
        compose.onNodeWithContentDescription("Pause").performClick()
        compose.waitUntil(10000){!vm.playback.value.isPlaying && !vm.playback.value.preparing && vm.playback.value.positionMs>0}
        phase("paused ${name.lowercase()} ${vm.playback.value.positionMs}")
        capture(name.lowercase())
    }

    private fun see(text: String) {
        compose.waitUntil(conditionDescription = text, timeoutMillis = 10000) {
            compose.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty()
        }
    }

    private fun tap(text: String) {
        val selector = hasText(text) and hasClickAction()
        compose.waitUntil(conditionDescription = text, timeoutMillis = 10000) {
            compose.onAllNodes(selector).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNode(selector).apply { if (!isDisplayed()) performScrollTo() }.assertIsDisplayed().assertIsEnabled().performClick()
    }

    private fun icon(text: String) {
        compose.waitUntil(conditionDescription = text, timeoutMillis = 10000) {
            compose.onAllNodesWithContentDescription(text).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithContentDescription(text).apply { if (!isDisplayed()) performScrollTo() }.assertIsDisplayed().assertIsEnabled().performClick()
    }

    private fun observeRadio(vm: ProductViewModel, name: String): String {
        compose.waitUntil(conditionDescription = "Output for $name", timeoutMillis = 16500) {
            val current = graph.catalogNow.value
            current?.song?.title == name && current.radio && vm.playback.value.let {
                it.isPlaying && it.selectedOccurrence == current.occurrence && it.positionMs >= 300
            }
        }
        val receipt = checkNotNull(graph.catalogNow.value)
        assertEquals(name, receipt.song.title)
        assertNull(receipt.song.trackId)
        val status = diagnostics()
        assertEquals(0, status.getInt("error"))
        assertTrue(status.getLong("renderedFrames") > 0)
        phase("radio ${name.lowercase()} ${status.getLong("renderedFrames")} frames")
        return checkNotNull(receipt.song.sourceId)
    }

    @Test fun continueOnCandidate() = automaticRadio(optOut = false)
    @Test fun optOutOnCandidate() = automaticRadio(optOut = true)

    private fun automaticRadio(optOut: Boolean) {
        assumeTrue(instrumentation.targetContext.applicationContext is NativeJamBackendApplication)
        signIn(1)
        val vm = model
        val scope = checkNotNull(graph.session.capture())
        try {
            compose.waitUntil(10000) { graph.listeningPreferences.state.value.ready }
            icon("Settings")
            compose.onNode(hasText("End of queue") and hasClickAction()).performScrollTo()
                .assert(hasText("Shuffle library")).performClick()
            val discovery = compose.onNode(hasText("Discovery radio") and isSelectable())
            discovery.performScrollTo().assertIsNotSelected().performClick()
            compose.waitUntil(10000) { graph.listeningPreferences.state.value.mode == EndOfQueue.DiscoveryRadio }
            discovery.assertIsSelected()
            capture("autoplay-setting")
            icon("Back")
            compose.onNode(hasText("End of queue") and hasClickAction()).performScrollTo().assert(hasText("Discovery radio"))
            icon("Back")
            phase("automatic discovery selected")
            choose("Cedar", pause = false)
            val queue = vm.playback.value
            assertEquals("Cedar", queue.queue.single().title)
            assertNull(graph.catalogNow.value)
            // No seek, Skip or explicit radio start. Both transitions are natural.
            val first = observeRadio(vm, "Glass")
            capture("automatic-first")
            val second = observeRadio(vm, "Sand")
            assertNotEquals(first, second)
            capture("automatic-next")
            assertEquals(listOf("Cedar"), api.library(scope, LibraryQuery(), 0).tracks.map { it.title })
            if (optOut) {
                icon("Settings")
                compose.onNode(hasText("End of queue") and hasClickAction()).performScrollTo().performClick()
                val off = compose.onNode(hasText("Off") and isSelectable())
                off.performScrollTo().assertIsNotSelected().performClick()
                compose.waitUntil(5000) { graph.listeningPreferences.state.value.mode == EndOfQueue.Off &&
                    graph.catalogNow.value?.exhausted == true }
                off.assertIsSelected()
                assertEquals(second, graph.catalogNow.value?.song?.sourceId)
                assertTrue(vm.playback.value.isPlaying)
                phase("automatic discovery off while playing")
                capture("automatic-off")
                icon("Back"); icon("Back")
            } else tap("Exit")
            compose.waitUntil(conditionDescription = "Paused return to the same completed queue", timeoutMillis = 10000) {
                val active = graph.catalogNow.value
                if (optOut && active != null) assertEquals(second, active.song.sourceId)
                active == null && vm.playback.value.let {
                    it.selectedOccurrence == queue.selectedOccurrence && !it.playRequested && !it.isPlaying && !it.preparing
                }
            }
            val restored = vm.playback.value
            phase("returned to queue at ${restored.positionMs} ms")
            assertEquals(queue.queue, restored.queue)
            assertEquals(6000L, restored.positionMs)
            compose.waitUntil(conditionDescription = "Returned player controls", timeoutMillis = 8000) {
                compose.onAllNodesWithText("Exit").fetchSemanticsNodes().isEmpty() &&
                    compose.onAllNodesWithContentDescription("Play").fetchSemanticsNodes().size == 1
            }
            compose.waitForIdle()
            capture("automatic-return")
            // This is a new, deliberate traversal. Loading the old half-open
            // end as a start position must not immediately trigger more radio.
            icon("Play")
            compose.waitUntil(conditionDescription = "Explicit replay of the original Library song", timeoutMillis = 12000) {
                graph.catalogNow.value == null && vm.playback.value.let {
                    it.isPlaying && it.selectedOccurrence == queue.selectedOccurrence && it.positionMs in 350L..4500L
                }
            }
            icon("Pause")
            compose.waitUntil(5000) { !vm.playback.value.isPlaying }
            assertNull(graph.catalogNow.value)
            phase("replayed library song")
            phase("automatic listening complete")
        } catch (t: Throwable) {
            phase("stopped")
            runCatching { capture("issue") }
            throw t
        } finally {
            compose.runOnIdle { if (app.callbackPlayer.isPlaying) app.callbackPlayer.pause() }
        }
    }

    @Test fun discoverOnCandidate() {
        assumeTrue(instrumentation.targetContext.applicationContext is NativeJamBackendApplication)
        signIn(1)
        val vm = model
        val scope = checkNotNull(graph.session.capture())
        val playlist = api.playlists(scope, 0).rows.single { it.name == "After hours" }.id
        fun members() = api.playlistDetail(scope, playlist).tracks.map { it.title }
        fun library() = api.library(scope, LibraryQuery(), 0).tracks.map { it.title }.sorted()
        try {
            assertEquals(listOf("Cedar"), members())
            choose("Cedar")
            val parked = vm.playback.value
            phase("parked ${parked.positionMs} ms")
            tap("Discover")
            see("Nurture")
            capture("releases")
            phase("new releases")
            val query = compose.onNodeWithContentDescription("Music search query")
            val start = android.os.SystemClock.elapsedRealtime()
            query.performTextReplacement("porter")
            see("Something Comforting")
            see("Porter Robinson")
            phase("mixed results ${android.os.SystemClock.elapsedRealtime() - start} ms")
            capture("mixed")
            val viewport = compose.onNodeWithTag("discover-list").fetchSemanticsNode().boundsInRoot
            for (title in listOf("Porter Robinson", "Something Comforting")) {
                val heading = hasTestTag("media-title") and hasText(title)
                compose.onNode(heading, useUnmergedTree = true).assertIsDisplayed()
                val row = compose.onNode(hasClickAction() and hasAnyDescendant(heading), useUnmergedTree = true)
                    .assertIsDisplayed().fetchSemanticsNode()
                val bottom = row.positionInRoot.y + row.size.height
                assertTrue("$title should fit inside $viewport while typing; bottom=$bottom",
                    row.positionInRoot.y >= viewport.top && bottom <= viewport.bottom)
            }
            icon("More for Something Comforting")
            see("Open YouTube")
            capture("linked")
            phase("linked source")
            tap("Wrong version")
            see("Source removed")
            compose.onNodeWithText("Open YouTube").assertDoesNotExist()
            icon("Close Sources")
            icon("More for Something Comforting")
            see("Hidden sources")
            capture("hidden")
            tap("Undo")
            see("Wrong version undone")
            see("Open YouTube")
            compose.onNodeWithText("Undo").assertDoesNotExist()
            assertEquals(listOf("Cedar"), library())
            assertEquals(listOf("Cedar"), members())
            phase("restored link no saves")
            icon("Close Sources")
            query.performTextReplacement("Lamp")
            icon("More for Cedar")
            see("Play from Library")
            capture("owned")
            phase("catalog seed")
            tap("Play beyond Library")
            val first = observeRadio(vm, "Glass")
            capture("playing")
            val second = observeRadio(vm, "Sand")
            compose.onNodeWithText("Keep").assertDoesNotExist()
            icon("Skip")
            val third = observeRadio(vm, "Ember")
            assertEquals(3, setOf(first, second, third).size)
            assertEquals(listOf("Cedar"), members())
            assertEquals(listOf("Cedar"), library())
            phase("skipped without saving")
            tap("Keep")
            compose.waitUntil(10000) { graph.catalogEdits.state.value?.outcome == MutationOutcome.Confirmed }
            assertEquals(listOf("Cedar", "Ember"), library())
            phase("kept ember")
            tap("Exit")
            compose.waitUntil(10000) {
                graph.catalogNow.value == null && vm.playback.value.let {
                    it.selectedOccurrence == parked.selectedOccurrence && !it.playRequested && !it.isPlaying && !it.preparing
                }
            }
            val restored = vm.playback.value
            phase("restored ${restored.positionMs} ms")
            assertEquals(parked.queue, restored.queue)
            assertEquals(parked.positionMs, restored.positionMs)
            tap("Playlists")
            tap("After hours")
            see("1 track")
            compose.onNodeWithText("Source unavailable—relink required").assertDoesNotExist()
            icon("Playlist actions")
            tap("Similar songs")
            see("Glass")
            capture("suggestions")
            compose.onNodeWithContentDescription("Add to this playlist: Ember").assertIsDisplayed()
            icon("Dismiss Glass")
            see("Undo dismissal")
            assertEquals(listOf("Cedar"), members())
            assertEquals(listOf("Cedar", "Ember"), library())
            phase("dismissed without saving")
            tap("Refresh")
            see("No more suggestions")
            tap("Start over")
            see("Ember")
            compose.onNodeWithContentDescription("Save and add: Glass").assertDoesNotExist()
            assertEquals(listOf("Cedar"), members())
            assertEquals(listOf("Cedar", "Ember"), library())
            phase("refreshed without restoring dismissal")
            tap("Undo dismissal")
            compose.waitUntil(6000) { compose.onAllNodesWithContentDescription("Save and add: Glass").fetchSemanticsNodes().size == 1 }
            compose.waitForIdle()
            capture("add")
            icon("Save and add: Glass")
            compose.waitUntil(10000) { vm.playlistDetail.value.detail?.tracks?.lastOrNull()?.title == "Glass" }
            assertEquals(listOf("Cedar", "Glass"), members())
            assertEquals(listOf("Cedar", "Ember", "Glass"), library())
            see("Similar songs")
            see("Added to After hours")
            compose.waitUntil(6000) { compose.onAllNodes(hasContentDescription("Save and add: Glass") and hasAnyAncestor(isDialog())).fetchSemanticsNodes().isEmpty() }
            compose.onNodeWithText("Change saved; playlist could not be refreshed").assertDoesNotExist()
            compose.waitForIdle()
            capture("after-add")
            phase("added glass")
            icon("Add to this playlist: Ember")
            compose.waitUntil(10000) { vm.playlistDetail.value.detail?.tracks?.map { it.title } == listOf("Cedar", "Glass", "Ember") }
            assertEquals(listOf("Cedar", "Glass", "Ember"), members())
            assertEquals(listOf("Cedar", "Ember", "Glass"), library())
            see("Similar songs")
            icon("Close Similar songs")
            see("3 tracks")
            compose.waitForIdle()
            capture("finished")
            phase("playlist readback success")
        } catch (t: Throwable) {
            phase("stopped")
            runCatching { capture("issue") }
            throw t
        } finally {
            compose.runOnIdle { if (app.callbackPlayer.isPlaying) app.callbackPlayer.pause() }
        }
    }
}
