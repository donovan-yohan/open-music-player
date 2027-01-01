package com.soundq.android

import android.graphics.*
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.AuthState
import com.soundq.android.data.MutationOutcome
import com.soundq.android.data.Track
import com.soundq.android.data.TrackId
import com.soundq.android.data.offline.DownloadStatus
import com.soundq.android.playback.PlaybackProjection
import com.soundq.android.product.ProductViewModel
import mockwebserver3.*
import okio.Buffer
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean

/** Production Activity and MediaController, trusted loopback fixture only. */
class SongRadioJourneyTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private fun capture(name: String) {
        compose.waitForIdle()
        val bitmap = checkNotNull(instrumentation.uiAutomation.takeScreenshot())
        try {
            File(instrumentation.targetContext.filesDir, "song-radio-$name.png").outputStream().use {
                check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it))
            }
        } finally { bitmap.recycle() }
    }

    private fun art(): ByteArray {
        val image = Bitmap.createBitmap(144, 144, Bitmap.Config.ARGB_8888)
        try {
            Canvas(image).apply {
                drawColor(Color.rgb(17, 49, 87))
                val ink = Paint(Paint.ANTI_ALIAS_FLAG)
                ink.color = Color.rgb(255, 133, 63)
                drawCircle(70f, 56f, 40f, ink)
                ink.color = Color.rgb(24, 168, 171)
                for (y in 68..140 step 12) drawRect(0f, y.toFloat(), 144f, y + 7f, ink)
            }
            return ByteArrayOutputStream().also { check(image.compress(Bitmap.CompressFormat.PNG, 100, it)) }.toByteArray()
        } finally { image.recycle() }
    }

    private fun signIn(graph: AppGraph) {
        graph.session.retire()
        compose.signInThroughSettings("radio@example.test", "test-only-password") { graph.session.state.value is AuthState.SignedIn }
    }

    @Test fun loadMoreResumesPastQueuedSongsWithoutChangingPlayback() {
        val graph = (instrumentation.targetContext.applicationContext as FixtureApplication).graph
        val server = ProductTransportFixture.server
        val fallback = server.dispatcher
        val offsets = CopyOnWriteArrayList<Int>()
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.url.encodedPath != "/api/v1/radio/recommendations") return fallback.dispatch(request)
                val body = JSONObject(request.body!!.utf8())
                val excluded = body.getJSONArray("excludeTrackIds")
                val offset = body.optInt("offset")
                offsets += offset
                check(List(excluded.length(), excluded::getInt) == (1..128).toList())
                val rows = (129..174).drop(offset).take(body.getInt("limit")).joinToString(",") { id ->
                    """{"track":{"id":$id,"title":"Signal $id","durationMs":12000},"reason":"similar_vibe"}"""
                }
                return MockResponse.Builder().addHeader("Content-Type", "application/json")
                    .addHeader("Cache-Control", "private, no-store")
                    .body("""{"algorithmVersion":"context-radio-v3","recommendations":[$rows]}""").build()
            }
        }
        fun radioText(label: String) = hasText(label) and hasAnyAncestor(isDialog())
        fun waitText(label: String) = compose.waitUntil(12000) { compose.onAllNodes(radioText(label)).fetchSemanticsNodes().isNotEmpty() }
        try {
            signIn(graph)
            compose.waitUntil(12000) { graph.library.state.value.rows.size == 3 }
            val model = compose.runOnIdle { ViewModelProvider(compose.activity)[ProductViewModel::class.java] }
            val tracks = (1L..173).map { Track(TrackId(it), "Signal $it", durationMs = 12000) }
            compose.runOnIdle {
                graph.rememberTracks(tracks)
                model.controller.playContext(tracks, 0)
            }
            compose.waitUntil(15000) { model.playback.value.let { it.queue.size == tracks.size && it.isPlaying && it.positionMs > 0 } }
            compose.runOnIdle { model.controller.pause() }
            val paused = compose.settledPausedPlayback(model).projection
            compose.onNodeWithContentDescription("Open listening queue").performClick()
            compose.onNodeWithContentDescription("Queue actions").performClick()
            compose.onNodeWithText("Browse similar songs").performClick()
            waitText("Load more")
            compose.onNode(radioText("No new matches.")).assertDoesNotExist()
            assertEquals((0..40 step 5).toList(), offsets.toList())
            val resume = compose.onNode(radioText("Load more")).performScrollTo().assertIsDisplayed()
            capture("load-more")
            resume.performClick()
            waitText("Signal 174")
            compose.onNode(radioText("Signal 174")).performScrollTo().assertIsDisplayed()
            compose.onNode(radioText("Load more")).assertDoesNotExist()
            capture("resumed")
            assertEquals((0..45 step 5).toList(), offsets.toList())
            val after = compose.settledPausedPlayback(model).projection
            assertEquals(paused.queue, after.queue)
            assertEquals(paused.selectedOccurrence, after.selectedOccurrence)
        } catch (error: Throwable) {
            runCatching { capture("resume-failure") }
            throw error
        } finally {
            server.dispatcher = fallback
            graph.session.retire()
        }
    }

    @Test fun browseDismissUndoDownloadAddAndFollowPausedQueue() {
        val app = instrumentation.targetContext.applicationContext as FixtureApplication
        val graph = app.graph
        val server = ProductTransportFixture.server
        val fallback = server.dispatcher
        val queries = CopyOnWriteArrayList<String>()
        val catalogSeeds = CopyOnWriteArrayList<String>()
        val writes = CopyOnWriteArrayList<String>()
        val added = AtomicBoolean(false)
        val cover = art()
        val songs = listOf("Night air", "Morning light", "Low tide", "Over water", "Sixth street")
        fun track(id: Int) = """{"id":$id,"title":"${songs[id-1]}","artist":"Harbour","album":"Outside","durationMs":12000}"""
        fun members() = if (added.get()) listOf(2, 1, 3) else listOf(2, 1)
        fun summary() = """{"id":41,"name":"Night route","isPublic":false,"trackCount":${members().size},"durationMs":${members().size*12000}}"""
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                fun reply(body: String) = MockResponse.Builder().addHeader("Content-Type", "application/json")
                    .addHeader("Cache-Control", "private, no-store").body(body).build()
                val path = request.url.encodedPath
                when (path) {
                    "/api/v1/library" -> {
                        val rows = (1..5).joinToString(",") { id ->
                            val art = if (id == 3) ",\"cover_art_url\":\"${ProductTransportFixture.origin.resolve("/art.png")}\"" else ""
                            track(id).dropLast(1).replace("durationMs", "duration_ms") + ",\"is_liked\":false$art}"
                        }
                        return reply("""{"tracks":[$rows],"total":5,"limit":20,"offset":0}""")
                    }
                    "/art.png" -> {
                        check(request.headers["Authorization"] == null)
                        return MockResponse.Builder().body(Buffer().write(cover)).build()
                    }
                    "/api/v1/playlists" -> return reply("""{"data":[${summary()}],"total":1,"limit":20,"offset":0}""")
                    "/api/v1/playlists/41" -> return reply(summary().dropLast(1) + ",\"tracks\":[${members().joinToString(",", transform = ::track)}]}")
                    "/api/v1/playlists/41/source-sync" -> return reply("""{"eligible":true,"bindingId":64}""")
                    "/api/v1/playlists/41/private-tracks" -> {
                        writes += request.body!!.utf8()
                        added.set(true)
                        return reply("""{"playlist":${summary()},"added":[3],"skipped":[]}""")
                    }
                    "/api/v1/radio/recommendations" -> {
                        check(request.method == "POST" && request.headers["Authorization"] == "Bearer synthetic-fixture-access")
                        val body = JSONObject(request.body!!.utf8())
                        val mode = body.getString("mode")
                        if (body.getString("sources") == "catalog") {
                            check(body.getString("context") == "song" && mode == "playlist" && !body.has("playlistId"))
                            catalogSeeds += body.getJSONArray("seedTrackIds").toString()
                            return MockResponse.Builder().code(404).addHeader("Content-Type", "application/json")
                                .addHeader("X-SoundQ-Sources", "recordings")
                                .body("""{"code":"CATALOG_NOT_PUBLISHED","message":"catalog not published"}""").build()
                        }
                        check(body.getString("context") == "playlist" && body.getLong("playlistId") == 41L)
                        check(!body.has("seedTrackIds") && body.getString("sources") == "all" && body.getInt("limit") == 5)
                        queries += "$mode:41"
                        if (queries.size == 1) return MockResponse.Builder().code(503).body("{}").build()
                        val exclude = body.getJSONArray("excludeTrackIds")
                        val rows = (3..5).filterNot { id -> id in members() || (0 until exclude.length()).any { exclude.getInt(it) == id } }.joinToString(",") { id ->
                            if (mode == "mix") """{"track":${track(id)},"reason":"close_tempo","bpm":${118 + id}}"""
                            else """{"track":${track(id)},"reason":"similar_vibe"}"""
                        }
                        return reply("""{"algorithmVersion":"context-radio-v3","recommendations":[$rows]}""")
                    }
                    else -> return fallback.dispatch(request)
                }
            }
        }
        fun click(label: String) = compose.onNode(hasText(label) and hasClickAction() and hasAnyAncestor(isDialog())).performScrollTo().performClick()
        fun waitText(label: String) = compose.waitUntil(12000) { compose.onAllNodes(hasText(label) and hasAnyAncestor(isDialog())).fetchSemanticsNodes().isNotEmpty() }
        fun openRadio() = compose.onNodeWithContentDescription("Song radio").assertIsDisplayed().performClick()
        try {
            signIn(graph)
            compose.waitUntil(12000) { graph.library.state.value.rows.size == 5 }
            val model = compose.runOnIdle { ViewModelProvider(compose.activity)[ProductViewModel::class.java] }
            compose.onNodeWithText("Playlists").performClick()
            compose.waitUntil(12000) { compose.onAllNodesWithText("Night route").fetchSemanticsNodes().isNotEmpty() }
            compose.onNode(hasText("Night route") and hasClickAction()).performScrollTo().performClick()
            compose.waitUntil(12000) { graph.playlistDetail.capturePlayback() != null }
            compose.waitUntil(12000) { graph.playlistSync.canStart() }
            compose.onNodeWithText("Sync source").assertDoesNotExist()
            // The fixture account can restore a paused Queue from a preceding journey.
            // Establish an empty baseline before any Song radio action, not after Undo.
            compose.waitUntil(12000) { model.playback.value.connection == PlaybackProjection.Connection.Connected }
            compose.runOnIdle {
                model.controller.pause()
                model.controller.clear()
            }
            compose.waitUntil(12000) { compose.runOnIdle {
                acknowledgedQueueObservation(model).readback.acknowledged(0, null)
            } }
            capture("detail")
            compose.onNodeWithContentDescription("Playlist actions").performClick()
            compose.onNode(hasText("Sync source") and hasAnyAncestor(isDialog())).assertIsDisplayed().assertIsEnabled()
            capture("playlist-menu")
            compose.onNodeWithContentDescription("Close Playlist actions").performClick()
            compose.onNodeWithText("Sync source").assertDoesNotExist()
            openRadio()
            waitText("Could not load suggestions")
            assertEquals(listOf("playlist:41"), queries.toList())
            click("Retry")
            waitText("Low tide")
            assertEquals(listOf("playlist:41", "playlist:41"), queries.toList())
            compose.onNode(hasText("Mix compatibility") and hasAnyAncestor(isDialog())).performClick()
            waitText("121 BPM · Close tempo")
            capture("mix")
            click("Low tide")
            capture("actions")
            click("Dismiss for this session")
            compose.onNode(hasText("Low tide") and hasAnyAncestor(isDialog())).assertDoesNotExist()
            click("Undo dismissal")
            waitText("Low tide")
            assertTrue(model.playback.value.queue.isEmpty())
            assertTrue(writes.isEmpty())
            assertTrue(model.downloads.value.rows.none { it.track.id.value == 3L })
            click("Low tide")
            click("Download")
            compose.waitUntil(15000) { model.downloads.value.rows.any { it.track.id.value == 3L && it.status == DownloadStatus.Complete } }
            compose.onNode(hasText("Song similarity") and hasAnyAncestor(isDialog())).performClick()
            waitText("Low tide")
            capture("playlist")
            click("Low tide")
            click("Add to this playlist")
            compose.waitUntil(12000) { model.playlistManagement.value.outcome == MutationOutcome.Confirmed }
            assertEquals(listOf("""{"trackIds":[3]}"""), writes.toList())
            assertEquals(listOf(2L, 1L, 3L), model.playlistDetail.value.detail!!.tracks.map { it.id.value })
            waitText("Based on this playlist")
            assertTrue(model.playback.value.queue.isEmpty())
            compose.onNodeWithContentDescription("Close Song radio").performClick()
            compose.onNodeWithContentDescription("Play playlist").performClick()
            compose.waitUntil(15000) { model.playback.value.isPlaying && model.playback.value.positionMs > 0 }
            compose.onNodeWithContentDescription("Pause").performClick()
            compose.waitUntil(10000) { !model.playback.value.isPlaying }
            val compact = hasText("Morning light") and hasClickAction() and !hasAnyDescendant(hasContentDescription("More for Morning light"))
            compose.onNode(compact).performClick()
            compose.onNodeWithText("Now playing").assertIsDisplayed()
            val player = hasAnyAncestor(hasTestTag("player-window"))
            compose.onNode(hasContentDescription("Song radio") and player).assertDoesNotExist()
            capture("player")
            compose.onNode(hasContentDescription("Open listening queue") and player).assertIsDisplayed().performClick()
            compose.onNode(hasText("Radio after queue") and isToggleable()).assertIsDisplayed().assertIsOff()
            compose.onNodeWithContentDescription("Queue actions").performClick()
            compose.onNodeWithText("Browse similar songs").assertIsDisplayed().performClick()
            waitText("Based on this playlist")
            waitText("Over water")
            assertEquals("playlist:41", queries.last())
            val paused = model.playback.value
            capture("live")
            assertTrue(catalogSeeds.isEmpty())
            click("Play beyond Library")
            waitText("Radio beyond your Library isn’t available")
            compose.onNodeWithText("Play beyond Library").assertDoesNotExist()
            compose.onNodeWithText("Could not load music").assertDoesNotExist()
            assertEquals(listOf("[2]"), catalogSeeds.toList())
            assertEquals(paused.queue, model.playback.value.queue)
            assertFalse(model.playback.value.isPlaying)
            capture("unavailable")
            click("Over water")
            click("Add to playlist")
            waitText("Create new playlist")
            compose.onNodeWithContentDescription("Close Add to playlist").performClick()
            waitText("Over water")
            click("Over water")
            click("Play next")
            compose.waitUntil(12000) { compose.runOnIdle {
                val observed = acknowledgedQueueObservation(model).readback
                observed.acknowledged(paused.queue.size + 1, observed.serviceSelected)
            } }
            val queued = model.playback.value
            assertEquals(paused.selectedOccurrence, queued.selectedOccurrence)
            assertFalse(queued.isPlaying)
            assertEquals(listOf(2L, 4L, 1L, 3L), queued.queue.map { it.trackId })
            assertTrue(queued.queue[1].manual)
            compose.onNodeWithText("Play beyond Library").assertDoesNotExist()
            compose.onNodeWithContentDescription("Close Song radio").performClick()
            compose.onNodeWithText("Queued by you").assertIsDisplayed()
            compose.onNode(hasContentDescription("Play") and hasAnyAncestor(isDialog())).performClick()
            compose.waitUntil(10000) { model.playback.value.let { it.isPlaying && it.selectedOccurrence == paused.selectedOccurrence } }
            compose.onNodeWithContentDescription("Queue actions").performClick()
            compose.onNodeWithText("Browse similar songs").performClick()
            waitText("Based on this playlist")
            compose.waitUntil(22000) { model.playback.value.let {
                it.isPlaying && it.positionMs > 0 && it.selectedOccurrence == queued.queue[1].occurrenceId
            } }
            waitText("Based on this playlist")
            waitText("Sixth street")
            assertEquals("playlist:41", queries.last())
            compose.onNode(hasText("Mix compatibility") and hasAnyAncestor(isDialog())).performClick()
            waitText("123 BPM · Close tempo")
            assertEquals("mix:41", queries.last())
            assertEquals(listOf("[2]"), catalogSeeds.toList())
            compose.onNodeWithContentDescription("Close Song radio").performClick()
            compose.onNode(hasContentDescription("Pause") and hasAnyAncestor(isDialog())).performClick()
            compose.waitUntil(10000) { !model.playback.value.isPlaying }
            assertEquals(queued.queue[1].occurrenceId, model.playback.value.selectedOccurrence)
            compose.onNodeWithText("Queued by you").assertIsDisplayed()
            capture("manual")
            assertEquals(1, writes.size)
            compose.onNodeWithContentDescription("Queue actions").performClick()
            compose.onNodeWithText("Browse similar songs").performClick()
            waitText("Based on this playlist")
            graph.session.retire()
            compose.waitUntil(10000) { compose.onAllNodesWithText("Based on this playlist").fetchSemanticsNodes().isEmpty() }
        } catch (error: Throwable) {
            runCatching { capture("failure") }
            throw error
        } finally { server.dispatcher = fallback }
    }
}
