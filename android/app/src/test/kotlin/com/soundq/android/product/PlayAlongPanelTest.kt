package com.soundq.android.product

import android.os.Bundle
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.compose.runtime.collectAsState
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.viewModelScope
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.common.SimpleBasePlayer
import androidx.media3.session.MediaSession
import androidx.media3.session.SessionCommand
import androidx.media3.session.SessionError
import androidx.media3.session.SessionResult
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import com.google.common.util.concurrent.SettableFuture
import com.soundq.android.AppGraph
import com.soundq.android.SoundQApplication
import com.soundq.android.data.HttpsFixture
import com.soundq.android.data.MemoryStore
import com.soundq.android.data.SecretTokens
import com.soundq.android.playback.*
import com.soundq.designsystem.SoundQTheme
import kotlinx.coroutines.cancel
import kotlinx.serialization.json.Json
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.RecordedRequest
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowToast
import java.util.concurrent.CountDownLatch
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit.SECONDS
import java.util.concurrent.atomic.AtomicInteger

/** Real Play Along composition, account, authenticated lane API and MediaController; no decoder. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = PlayAlongPanelApplication::class, qualifiers = "w412dp-h915dp")
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class PlayAlongPanelTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun repeatBoundaryKeepsSettledLanesAndAdmitsOnlyFreshSeeks() = withPanel { f ->
        val line = compose.onNodeWithTag("play-along-lyric-0")
        line.performClick()
        waitForPlayer("first seek entered MediaSession") { f.seekReads.size == 1 }
        assertEquals(listOf(f.source), f.seekReads)
        val rail = compose.onNodeWithTag("player-clock-progress")
        rail.assertIsNotEnabled()
        assertEquals(1_000f / 12_000, rail.fetchSemanticsNode().config[SemanticsProperties.ProgressBarRangeInfo].current, .00001f)
        compose.onNodeWithTag("playback-seek-shimmer", useUnmergedTree = true).assertDoesNotExist()
        val initial = f.model.playback.value
        val repeated = f.source.copy(boundary = 2)
        compose.runOnIdle { f.mediaSession.setSessionExtras(f.extras("a", repeated)) }
        waitForPlayer("controller publishes the same-assignment repeat boundary") { f.model.playback.value.playAlongSource == repeated }
        assertEquals(initial.selectionIncarnation, f.model.playback.value.selectionIncarnation)
        assertEquals(initial.queue, f.model.playback.value.queue)
        line.assertIsDisplayed()
        compose.onNodeWithText("Estimated chords").assertIsDisplayed()
        assertEquals("Repeat One should not read either lane again", 2, f.laneReads.get())
        rail.assertIsEnabled()
        // The fixture is playing. Media3 can advance beyond its 1,500 ms starting position.
        assertTrue(rail.fetchSemanticsNode().config[SemanticsProperties.ProgressBarRangeInfo].current >= 1_500f / 12_000)
        compose.runOnIdle { f.firstSeek.set(SessionResult(SessionResult.RESULT_SUCCESS)) }
        compose.waitForIdle()
        assertEquals(listOf(f.source), f.seekReads)
        line.performClick()
        waitForPlayer("fresh seek entered MediaSession") { f.seekReads.size == 2 }
        assertEquals(listOf(f.source, repeated), f.seekReads)
        compose.waitUntil(5_000) { SemanticsProperties.Disabled !in rail.fetchSemanticsNode().config }
        compose.onNodeWithTag("playback-seek-shimmer", useUnmergedTree = true).assertDoesNotExist()

        // Compose's semantics action forwards to the current node. Hold recomposition so this
        // is genuinely the old rendered action, while the controller already has a new boundary.
        val staleClick = checkNotNull(line.fetchSemanticsNode().config[SemanticsActions.OnClick].action)
        val nextRepeat = repeated.copy(boundary = 3)
        compose.mainClock.autoAdvance = false
        try {
            compose.runOnUiThread { f.mediaSession.setSessionExtras(f.extras("a", nextRepeat)) }
            waitForPlayer("controller advances before Compose gets a frame") { f.model.playback.value.playAlongSource == nextRepeat }
            compose.runOnUiThread { staleClick() }
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(listOf(f.source, repeated), f.seekReads)
        } finally { compose.mainClock.autoAdvance = true }
        line.assertIsDisplayed()
        assertEquals(2, f.laneReads.get())
    }

    @Test fun failedLyricSeekIsAToastAndLeavesTheLanesWhereTheyAre() = withPanel { f ->
        ShadowToast.reset()
        val lanes = listOf("player-clock-progress", "player-clock-time", "play-along-lyrics", "play-along-chords")
        fun places() = lanes.map { compose.onNodeWithTag(it, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot }
        val before = places()
        compose.onNodeWithTag("play-along-lyric-0").performClick()
        waitForPlayer("seek entered MediaSession") { f.seekReads.size == 1 }
        assertEquals(before, places())
        assertEquals(0, ShadowToast.shownToastCount())
        compose.runOnIdle { f.firstSeek.set(SessionResult(SessionError.ERROR_INVALID_STATE)) }
        waitForPlayer("failed seek is said") { ShadowToast.shownToastCount() == 1 }
        assertEquals("Couldn't seek", ShadowToast.getTextOfLatestToast())
        assertEquals(before, places())
        compose.onNodeWithTag("player-clock-progress").assertIsEnabled()
    }

    @Test fun playingSuccessorWithoutLanesCanPauseOnlyWithLiveRouteAndCapability() = withPanel { f ->
        compose.runOnIdle { f.player.selectSuccessor(); f.mediaSession.setSessionExtras(f.extras("b", null)) }
        waitForPlayer("controller publishes the playing ineligible successor") {
            f.model.playback.value.let { it.selectedOccurrence == "b" && it.playAlongSource == null && it.isPlaying }
        }
        compose.onNodeWithText("Play Along is unavailable for this audio.").assertIsDisplayed()
        compose.onNodeWithTag("play-along-lyric-0").assertDoesNotExist()
        compose.onNodeWithTag("play-along-chords").assertDoesNotExist()
        val pause = compose.onNodeWithContentDescription("Pause").assertIsEnabled()
        compose.onNodeWithContentDescription("Previous track").assertIsEnabled()
        compose.onNodeWithContentDescription("Next track").assertIsNotEnabled()
        val captured = checkNotNull(pause.fetchSemanticsNode().config[SemanticsActions.OnClick].action)
        val contextRead = compose.runOnIdle { f.model.controller.captureContextRead() }
        assertTrue(contextRead())
        compose.runOnIdle { f.playerRoute = false; captured(); f.playerRoute = true }
        compose.waitForIdle()
        assertTrue("retired route must not dispatch into the controller", contextRead())
        assertTrue(f.player.playRequests.isEmpty())
        compose.runOnIdle { f.player.allowToggle(false) }
        waitForPlayer("play/pause command withdrawn") { !f.model.playback.value.canPlay }
        pause.assertIsNotEnabled()
        compose.runOnIdle { captured() }
        compose.waitForIdle()
        assertTrue("withdrawn capability must not dispatch into the controller", contextRead())
        assertTrue(f.player.playRequests.isEmpty())
        compose.runOnIdle { f.player.allowToggle(true) }
        waitForPlayer("play/pause command restored") { f.model.playback.value.canPlay }
        val queue = f.model.playback.value.queue
        pause.assertIsEnabled().performClick()
        waitForPlayer("successor paused") { !f.model.playback.value.isPlaying }
        assertEquals(listOf(false), f.player.playRequests)
        assertEquals("b", f.model.playback.value.selectedOccurrence)
        assertEquals(queue, f.model.playback.value.queue)
        compose.onNodeWithTag("play-along-screen").assertIsDisplayed()
        assertTrue(f.seekReads.isEmpty())
        assertEquals(2, f.laneReads.get())
    }

    private fun waitForPlayer(label: String, condition: () -> Boolean) {
        compose.waitUntil(conditionDescription = label, timeoutMillis = 5_000) {
            shadowOf(Looper.getMainLooper()).idle()
            condition()
        }
    }

    private fun withPanel(run: (Fixture) -> Unit) {
        HttpsFixture().use { peer ->
            val fixture = compose.runOnIdle { Fixture(peer) }
            try {
                waitForPlayer("controller publishes the admitted song") { fixture.model.playback.value.playAlongSource == fixture.source }
                compose.setContent {
                    SoundQTheme {
                        val playback = fixture.model.playback.collectAsState().value
                        val panel = rememberPlayerPlayAlong(fixture.model, playback) { fixture.playerRoute }
                        panel.content?.invoke() ?: androidx.compose.material3.Button(onClick = { panel.open?.invoke() }) {
                            androidx.compose.material3.Text("Open Play Along fixture")
                        }
                    }
                }
                compose.onNodeWithText("Open Play Along fixture").performClick()
                compose.waitUntil(5_000) {
                    compose.onAllNodesWithTag("play-along-lyric-0").fetchSemanticsNodes().isNotEmpty() &&
                        compose.onAllNodesWithText("Estimated chords").fetchSemanticsNodes().isNotEmpty()
                }
                compose.onNodeWithText("Estimated chords").assertIsDisplayed()
                assertEquals(2, fixture.laneReads.get())
                run(fixture)
            } finally {
                fixture.releaseReads.countDown()
                compose.runOnIdle {
                    fixture.playerRoute = false
                    fixture.firstSeek.cancel(false)
                    fixture.model.viewModelScope.cancel()
                    fixture.model.graph.close()
                    fixture.mediaSession.release()
                    fixture.player.release()
                }
            }
        }
    }

    private class Fixture(peer: HttpsFixture) {
        val laneReads = AtomicInteger()
        val releaseReads = CountDownLatch(1)
        val seekReads = CopyOnWriteArrayList<SelectedPlayAlongSource>()
        val firstSeek = SettableFuture.create<SessionResult>()
        var playerRoute = true
        val model: ProductViewModel
        val player: TestPlayer
        val mediaSession: MediaSession
        val source: SelectedPlayAlongSource
        private val epoch: Long

        init {
            val app = RuntimeEnvironment.getApplication() as PlayAlongPanelApplication
            val graph = AppGraph(app, peer.endpoint, peer.client, MemoryStore())
            assertTrue(graph.session.accept(graph.session.beginIntent(), SecretTokens("fixture", "fixture-refresh", "account")))
            val account = checkNotNull(graph.session.capture())
            epoch = account.epoch
            val revision = "12".repeat(32)
            source = SelectedPlayAlongSource("a", 7, epoch, 21, 1, revision)
            peer.server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse {
                    if (request.url.encodedPath != "/api/v1/tracks/7/play-along") return MockResponse.Builder().code(404).build()
                    if (request.headers["Authorization"] != "Bearer fixture") return MockResponse.Builder().code(401).build()
                    // Keep unexpected rereads suspended so they cannot repaint the original lanes and hide a reset.
                    if (laneReads.incrementAndGet() > 2) releaseReads.await(8, SECONDS)
                    val lyrics = if (request.url.queryParameter("lyrics") == "resolve") {
                        """{"status":"ready","cues":{"provider":"amll","provider_id":"7","match":"isrc","timing":"line","lines":[{"start_ms":1000,"end_ms":7000,"text":"First cue"}]}}"""
                    } else """{"status":"not_requested"}"""
                    val chords = """{"status":"ready","chart":{"analyzer":"chordino","analyzer_version":"fixture-v1","duration_ms":12000,"segments":[{"start_ms":0,"end_ms":12000,"symbol":"C"}]}}"""
                    return MockResponse.Builder().addHeader("Content-Type", "application/json").addHeader("Cache-Control", "private,no-store")
                        .body("""{"track_id":7,"source_revision":"$revision","lyric_revision":"${"34".repeat(32)}","duration_ms":12000,"lyrics":$lyrics,"chords":$chords}""").build()
                }
            }
            player = TestPlayer(PlaybackRef.Server(peer.endpoint.identity, account.accountId, 7).wire())
            val command = SessionCommand(PLAY_ALONG_SEEK, Bundle.EMPTY)
            mediaSession = MediaSession.Builder(app, player).setSessionExtras(extras("a", source)).setCallback(object : MediaSession.Callback {
                override fun onConnect(session: MediaSession, controller: MediaSession.ControllerInfo): MediaSession.ConnectionResult =
                    MediaSession.ConnectionResult.AcceptedResultBuilder(session, controller)
                        .setAvailableSessionCommands(MediaSession.ConnectionResult.DEFAULT_SESSION_COMMANDS.buildUpon().add(command).build()).build()

                override fun onCustomCommand(session: MediaSession, controller: MediaSession.ControllerInfo, customCommand: SessionCommand,
                    args: Bundle): ListenableFuture<SessionResult> {
                    check(customCommand == command)
                    seekReads += Json.decodeFromString<SelectedPlayAlongSource>(checkNotNull(args.getString(PLAY_ALONG_SOURCE)))
                    return if (seekReads.size == 1) firstSeek else Futures.immediateFuture(SessionResult(SessionResult.RESULT_SUCCESS))
                }
            }).build()
            // Use the production projection against this test MediaSession instead of the app's service.
            AppGraph::class.java.getDeclaredField("controllerOwner").apply { isAccessible = true }
                .set(graph, lazy { ControllerProjection(app, mediaSession.token) })
            app.graph = graph
            model = ProductViewModel(app)
        }

        fun extras(occurrence: String, selected: SelectedPlayAlongSource?) = Bundle().apply {
            putLong("accountEpoch", epoch)
            putString("incarnation", "panel-session")
            putString("arrangementService", "panel-service")
            putString("sourceQueueIncarnation", "panel-queue")
            putString("playbackClock", Json.encodeToString(PlaybackClockAuthority(ClockOwner("panel-service", epoch, "panel-queue", 1, occurrence), null)))
            if (selected != null) putString(PLAY_ALONG_SOURCE, Json.encodeToString(selected))
        }
    }

    private class TestPlayer(ref: String) : SimpleBasePlayer(Looper.getMainLooper()) {
        private val items = listOf("a", "b").mapIndexed { index, id ->
            val metadata = MediaMetadata.Builder().setTitle("Fixture $id").setExtras(Bundle().apply {
                putLong("trackId", 7L + index)
                putLong("durationMs", 12_000)
                if (index == 0) putString("playbackRef", ref)
            }).build()
            MediaItemData.Builder(id).setMediaItem(MediaItem.Builder().setMediaId(id).setMediaMetadata(metadata).build())
                .setDurationUs(12_000_000).setIsSeekable(true).build()
        }
        val playRequests = mutableListOf<Boolean>()
        private var playing = true
        private var index = 0
        private var toggle = true
        fun selectSuccessor() { index = 1; invalidateState() }
        fun allowToggle(allowed: Boolean) { toggle = allowed; invalidateState() }
        override fun getState(): State = State.Builder().setAvailableCommands(Player.Commands.Builder().addAllCommands()
            .apply { if (!toggle) remove(Player.COMMAND_PLAY_PAUSE) }.build())
            .setPlaylist(items).setCurrentMediaItemIndex(index).setContentPositionMs(1_500)
            .setPlaybackState(Player.STATE_READY).setPlayWhenReady(playing, Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST).build()

        override fun handleSetPlayWhenReady(playWhenReady: Boolean): ListenableFuture<*> {
            playRequests += playWhenReady
            playing = playWhenReady
            return Futures.immediateVoidFuture()
        }

        override fun handleRelease() = Futures.immediateVoidFuture()
    }
}

class PlayAlongPanelApplication : SoundQApplication() {
    override fun onCreate() = Unit // The test supplies a graph with its own HTTPS peer and session token.
}
