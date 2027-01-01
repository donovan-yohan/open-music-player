package com.soundq.android.playback

import okhttp3.MediaType.Companion.toMediaType
import okhttp3.ResponseBody.Companion.asResponseBody
import okio.buffer
import android.media.AudioManager
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.os.Looper
import android.os.Message
import android.os.MessageQueue
import androidx.media3.common.*
import androidx.media3.session.MediaController
import androidx.media3.session.MediaSession
import androidx.media3.session.SessionCommand
import androidx.media3.session.SessionError
import androidx.media3.session.SessionResult
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.viewModelScope
import com.google.common.util.concurrent.ListenableFuture
import com.soundq.android.*
import com.soundq.android.data.*
import com.soundq.android.data.catalog.RecordingMbid
import com.soundq.android.data.playlists.PlaylistDetail
import com.soundq.android.data.playlists.PlaylistSummary
import com.soundq.android.data.playlists.PlaylistId
import com.soundq.android.data.playlists.PlaylistDraft
import com.soundq.android.data.discovery.CatalogMatch
import com.soundq.android.data.discovery.CatalogSeed
import com.soundq.android.data.discovery.CatalogSource
import com.soundq.android.data.deviceaudio.HistoryKey
import com.soundq.android.data.deviceaudio.ServerAudioId
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.data.preferences.EndOfQueue
import com.soundq.android.playback.nativeengine.*
import com.soundq.android.product.ProductViewModel
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.serialization.json.Json
import mockwebserver3.*
import org.json.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.*
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.RealObject
import org.robolectric.shadow.api.Shadow
import org.robolectric.util.reflector.Direct
import org.robolectric.util.reflector.ForType
import org.robolectric.util.reflector.Reflector.reflector
import java.io.File
import java.security.MessageDigest
import java.time.Duration
import java.util.concurrent.*
import kotlin.coroutines.CoroutineContext

/** Real service, controller projection, account and HTTP; only encoded acquisition and renderer use facades. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28], application = PreviewHandoffApplication::class)
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class DiscoveryPreviewHandoffTest {
    private class Fixture(holdAccountCollector: Boolean = false, playAlong: Boolean = false) : AutoCloseable {
        val app = RuntimeEnvironment.getApplication() as PreviewHandoffApplication
        val graph = app.graph
        val hw = app.hardware
        val lifecycle = Robolectric.buildService(SoundQLibraryService::class.java).also {
            if (holdAccountCollector) app.accountCollector = HeldAccountCollector()
            hw.playAlongFixture = playAlong
        }.create()
        val service = lifecycle.get()
        fun field(name: String) = service.javaClass.getDeclaredField(name).apply { isAccessible = true }.get(service)
        val player = field("player") as NativeCallbackPlayer
        val projection = ControllerProjection(app, (field("session") as MediaSession).token)
        val controller get() = ControllerProjection::class.java.getDeclaredField("controller").apply { isAccessible = true }
            .get(projection) as MediaController
        val jobs = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val completed = mutableListOf<String>()
        val scope = checkNotNull(graph.session.capture())
        init {
            player.addCompletionListener { completed += it.mediaId }
            drain("controller connected") { projection.state.value.connection == PlaybackProjection.Connection.Connected && field("account") != null }
        }
        val ownerLooper get() = (playerField("owner")!!.let { owner ->
            owner.javaClass.getDeclaredField("thread").apply { isAccessible = true }.get(owner)
        } as HandlerThread).looper
        fun drain(label: String, advanceOwner: Boolean = true, predicate: () -> Boolean) {
            val end = System.nanoTime() + TimeUnit.SECONDS.toNanos(8)
            do {
                if (advanceOwner) {
                    player.pumpOwner(ownerLooper, Duration.ofMillis(25))
                }
                Shadows.shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(25))
                if (predicate()) return
                Thread.sleep(4)
            } while (System.nanoTime() < end)
            fail("$label: ${player.nativeDiagnostics()}")
        }
        fun crossAccountCollectorBarrier() {
            val subscriptions = (graph.session.scopeRevision as MutableStateFlow<Long>).subscriptionCount
            val before = subscriptions.value
            val continuations = checkNotNull(app.accountCollector).release()
            // The initial launch, both real combine source subscriptions, and their
            // consuming continuation(s) ran to quiescence on Main before this returns.
            assertTrue("account collector was not dispatched", continuations >= 3)
            assertEquals("account collector subscribed to the real epoch flow", before + 1, subscriptions.value)
            println("player account collector drained: $continuations continuations, auth=${graph.session.state.value}")
        }
        fun playerField(name: String): Any? = NativeCallbackPlayer::class.java.getDeclaredField(name)
            .apply { isAccessible = true }.get(player)
        val recoveryRevision get() = try { playerField("outputRecoveryRevision") as Long? }
            catch (_: NoSuchFieldException) { playerField("outputRecovery")?.let { batch ->
                batch.javaClass.getDeclaredField("revision").apply { isAccessible = true }.getLong(batch)
            } }
        val loaded get() = playerField("selectedLoaded") == true
        val revision get() = playerField("transportRevision") as Long
        val main get() = Shadows.shadowOf(Looper.getMainLooper())
        fun selectOrdinary() {
            val row = Track(TrackId(1), "Ordinary", "Fixture", durationMs = 6000)
            graph.rememberTracks(listOf(row))
            controller.setMediaItem(MediaItem.Builder().setMediaId(row.id.value.toString()).build())
            drain("ordinary occurrence installed") { player.mediaItemCount == 1 }
        }
        fun prepareOrdinary() { selectOrdinary(); player.prepare() }
        fun settled() {
            val polls = hw.polls
            drain("transport and four native polls settled") { player.preparationSettled && hw.polls >= polls + 4 }
        }
        fun pendingPreview(): Any? = NativeCallbackPlayer::class.java.getDeclaredField("previewPreparation")
            .apply { isAccessible = true }.get(player)
        fun pendingInput() = checkNotNull(pendingPreview()).let {
            it.javaClass.getDeclaredField("input").apply { isAccessible = true }.get(it) as DiscoveryPreviewInput
        }
        fun topology() = OrdinaryTopology(
            (0 until player.mediaItemCount).map(player::getMediaItemAt), player.currentMediaItemIndex,
            player.currentPosition, player.repeatMode, player.shuffleModeEnabled, player.nativeTraversalForTest(),
            player.playWhenReady, player.isPlaying, player.playbackState, hw.identity(0),
        )
        fun ordinary(): List<MediaItem> {
            val rows = listOf(Track(TrackId(1), "Ordinary", "Fixture", durationMs = 6000), Track(TrackId(2), "Next", "Fixture", durationMs = 6000))
            graph.rememberTracks(rows)
            projection.playContext(rows, 1)
            drain("ordinary playing") { player.isPlaying && player.mediaItemCount == 2 && player.currentMediaItemIndex == 1 }
            player.repeatMode = Player.REPEAT_MODE_ALL
            player.shuffleModeEnabled = true
            hw.cursor(0, 321)
            drain("moving ordinary cursor") { player.currentPosition == 321L }
            return (0 until player.mediaItemCount).map(player::getMediaItemAt)
        }
        fun preview(name: String, current: () -> Boolean = { true }): Deferred<Boolean> {
            val command = projection.captureContextRead(preview = true)
            val source = checkNotNull(ImportSource.parse(previewUrl(name)))
            return jobs.async(start = CoroutineStart.UNDISPATCHED) {
                projection.startDiscoveryPreview(scope, source, name, "Fixture", wireValid = current) { command() && current() }
            }
        }
        fun <T> await(result: Deferred<T>): T {
            drain("preview result settled") { result.isCompleted }
            return runBlocking { result.await() }
        }
        override fun close() {
            app.saveRelease.countDown()
            try {
                jobs.cancel(); projection.close(); lifecycle.destroy()
                app.accountCollector?.release()
                drain("native owner closed") { player.nativeReleased.isDone }
                assertTrue(player.nativeReleased.get())
            } finally {
                try { app.graph.close() } finally {
                    try { app.fixture.close() } finally { hw.closeWorkers() }
                }
            }
        }
    }

    private data class OrdinaryTopology(
        val rows: List<MediaItem>, val index: Int, val cursor: Long, val repeat: Int, val shuffle: Boolean,
        val traversal: List<Int>, val playIntent: Boolean, val playing: Boolean, val state: Int, val generation: Long,
    )

    @Test fun playAlongSeekCannotCancelRendererOverlapAheadOfMain() = refusedOverlapCue(throughProjection = false)

    @Test fun refusedProjectionCueKeepsItsOwnHeldContextTicket() = refusedOverlapCue(throughProjection = true)

    private fun refusedOverlapCue(throughProjection: Boolean) = Fixture(playAlong = true).use { f ->
        val preferences = f.graph.crossfadePreferences
        preferences.load()
        assertTrue(preferences.setSeconds(checkNotNull(preferences.capture()), 2) { true })
        val rows = listOf(Track(TrackId(1), "Outgoing", "Fixture", durationMs = 6000), Track(TrackId(2), "Incoming", "Fixture", durationMs = 6000))
        f.graph.rememberTracks(rows)
        f.projection.playContext(rows, 0)
        f.drain("outgoing playing with armed successor") {
            f.player.isPlaying && f.hw.fadeArms == 1 && f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null }
        }
        f.hw.cursor(0, 4_400)
        f.drain("pre-overlap sample delivered") { f.player.currentPosition == 4_400L }
        val before = f.projection.state.value
        val source = checkNotNull(before.playAlongSource)
        val authority = checkNotNull(before.clockAuthority)
        val successor = f.hw.identity(1)
        val revision = f.revision
        val releaseSnapshot = CountDownLatch(1)
        val contextReadEntered = CountDownLatch(1)
        val releaseContextRead = CountDownLatch(1)
        val admission = f.graph.contextStarts
        val endpoint = f.graph.endpoint.identity
        val replacement = "replacement-context"
        val delivery = CompletableDeferred<Unit>()
        val context = if (throughProjection) {
            val large = List(QueuePolicy.MAX_CONTEXT_TRACKS + 1) { offset ->
                Track(TrackId(10 + offset.toLong()), "Replacement $offset", "Fixture", durationMs = 6000)
            }
            f.graph.rememberTracks(large)
            f.projection.playContext(large, 0, delivery = delivery, valid = {
                // Stage and claim also validate the ticket. Hold only the real disk read.
                if (Thread.currentThread().stackTrace.any { it.className == ContextStartAdmission::class.java.name && it.methodName == "read" }) {
                    contextReadEntered.countDown()
                    releaseContextRead.await(10, TimeUnit.SECONDS)
                } else true
            })
            null
        } else {
            val capture = admission.capture(endpoint, f.scope.accountId) {
                if (Looper.myLooper() == Looper.getMainLooper()) true else {
                    contextReadEntered.countDown()
                    releaseContextRead.await(10, TimeUnit.SECONDS)
                }
            }
            admission.stage(capture, QueueSnapshot(endpoint, f.scope.accountId,
                listOf(SavedOccurrence(replacement, 2, "Incoming", "Fixture", false, durationMs = 6000)), 0, 0))
            f.controller.sendCustomCommand(SessionCommand(SoundQLibraryService.START_CONTEXT, Bundle.EMPTY),
                Bundle().apply { putString("ticket", capture.ticket) })
        }
        fun contextDone() = context?.isDone ?: delivery.isCompleted
        try {
            f.drain("replacement context reached its disk-read guard") { contextReadEntered.count == 0L }
            assertFalse(contextDone())
            f.hw.holdRendererSnapshot = releaseSnapshot
            try {
                // A poll already past the latch must still see the pre-overlap sample.
                f.hw.startPreMidpointOverlap(holdPublication = true)
                assertTrue(f.hw.isPlaying(1))
                assertEquals(source, f.player.selectedPlayAlongSource())
                var projectedReply: Boolean? = null
                val reply = if (throughProjection) {
                    f.projection.seekPlayAlongClock(checkNotNull(PlayAlongOwner.capture(f.scope, before)), before,
                        PlayerClockMode.Song, 1_500, { true }) { projectedReply = it }
                    null
                } else f.controller.sendCustomCommand(SessionCommand(PLAY_ALONG_SEEK, Bundle.EMPTY), Bundle().apply {
                    putString("clockSeek", Json.encodeToString(ClockSeek(authority, PlayerClockMode.Song, 1_500, ClockDestination(source.occurrence, 1_500))))
                    putString(PLAY_ALONG_SOURCE, Json.encodeToString(source))
                })
                // The renderer has started overlap; its evidence cannot yet reach Main.
                f.drain("service decision ahead of overlap poll", advanceOwner = false) {
                    projectedReply != null || reply?.isDone == true || f.revision != revision
                }
                assertEquals(source, f.player.selectedPlayAlongSource())
                assertEquals("stale Play Along cue changed transport before the overlap poll", revision, f.revision)
                if (throughProjection) assertEquals(false, projectedReply)
                else assertEquals(SessionError.ERROR_INVALID_STATE, checkNotNull(reply).get().resultCode)
                assertEquals(0, f.hw.fadeCancels)
                assertEquals(successor, f.hw.identity(1))
                assertTrue(f.hw.isPlaying(1))
                assertTrue(f.hw.transport.none { it.operation == 3 })
            } finally {
                f.hw.releaseHeldOverlapPublication()
                f.hw.holdRendererSnapshot = null
                releaseSnapshot.countDown()
            }
            f.drain("same overlap is delivered after refusal") { f.player.selectedPlayAlongSource() == null }
        } finally {
            releaseContextRead.countDown()
        }
        f.drain("held context settles after refused cue") { contextDone() }
        if (throughProjection) {
            assertEquals("refused cue revoked the controller's accepted context ticket", "Replacement 0", f.player.currentMediaItem?.mediaMetadata?.title)
        } else {
            assertEquals("refused cue revoked the accepted context ticket", SessionResult.RESULT_SUCCESS, checkNotNull(context).get().resultCode)
            assertEquals(replacement, f.player.currentMediaItem?.mediaId)
        }
    }

    @Test fun cueLosesToSuccessorAdmittedWhileItsJournalLaneIsHeld() = Fixture(playAlong = true).use { f ->
        val repo = f.graph.phoneAudio
        repo.start()
        f.drain("journal store admitted") { repo.current(f.graph.session.version()) }
        val preferences = f.graph.crossfadePreferences
        assertFalse(preferences.state.value.ready) // no arm yet; Song's authority already has no Queue spans
        val rows = listOf(Track(TrackId(1), "Outgoing", "Fixture", durationMs = 6000), Track(TrackId(2), "Incoming", "Fixture", durationMs = 6000))
        f.graph.rememberTracks(rows)
        f.projection.playContext(rows, 0)
        f.drain("outgoing playing on its own") {
            f.player.preparationSettled && f.player.isPlaying && f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null }
        }
        f.hw.cursor(0, 4_400)
        f.drain("outgoing cursor and extras settled") {
            f.player.currentPosition == 4_400L && f.projection.state.value.clockAuthority?.owner?.revision == f.field("clockRevision")
        }
        val captured = f.projection.state.value
        val source = checkNotNull(captured.playAlongSource)
        val authority = checkNotNull(captured.clockAuthority)
        val revision = f.revision
        val serial = repo.javaClass.getDeclaredField("serial").apply { isAccessible = true }.get(repo) as Mutex
        runBlocking { withTimeout(8000) { serial.lock() } }
        val command = SessionCommand(PLAY_ALONG_SEEK, Bundle.EMPTY)
        try {
            val reply = try {
                val result = f.controller.sendCustomCommand(command, Bundle().apply {
                    putString("clockSeek", Json.encodeToString(ClockSeek(authority, PlayerClockMode.Song, 1_500, ClockDestination(source.occurrence, 1_500))))
                    putString(PLAY_ALONG_SOURCE, Json.encodeToString(source))
                })
                val marker = f.controller.sendCustomCommand(command, Bundle.EMPTY)
                f.drain("cue reached service ahead of FIFO marker") { marker.isDone }
                assertEquals(SessionError.ERROR_INVALID_STATE, marker.get().resultCode)
                assertFalse("valid cue must be staged, not settled; ${if (result.isDone) result.get().resultCode else "pending"}, transport=${f.hw.transport}", result.isDone)
                assertTrue(f.hw.transport.none { it.operation == 3 })
                assertEquals(source, f.player.selectedPlayAlongSource())
                preferences.load()
                assertTrue(preferences.setSeconds(checkNotNull(preferences.capture()), 2) { true })
                val polls = f.hw.polls
                // The predecessor can suppress preparation with an optimistic desiredSeek.
                // Use the same schedule there and let the held work resume to expose the effect.
                f.drain("successor can contend while the cue is staged") { f.hw.fadeArms == 1 || f.hw.polls >= polls + 40 }
                if (f.hw.fadeArms == 1) {
                    assertEquals(authority, f.projection.state.value.clockAuthority)
                    f.hw.startPreMidpointOverlap(holdPublication = true)
                }
                result
            } finally { serial.unlock() }
            f.drain("cue decision after the journal barrier and before overlap publication") { reply.isDone }
            assertTrue("cue reached native Seek after staging across successor contention", f.hw.transport.none { it.operation == 3 })
            assertEquals(SessionError.ERROR_INVALID_STATE, reply.get().resultCode)
            assertEquals(revision, f.revision)
            assertEquals(1, f.hw.fadeArms)
            assertEquals(0, f.hw.fadeCancels)
            assertTrue(f.hw.isPlaying(1))
            assertEquals(source, f.player.selectedPlayAlongSource())
            assertEquals(authority, f.projection.state.value.clockAuthority)
        } finally { f.hw.releaseHeldOverlapPublication() }
        f.drain("same overlap is delivered after late refusal") {
            f.player.selectedPlayAlongSource() == null && f.player.currentPosition == 4_500L
        }
        assertEquals(source.occurrence, f.player.currentMediaItem?.mediaId)
    }

    @Test fun zeroNativeCueAdmissionKeepsHeldContextAndPlaybackIntent() = Fixture(playAlong = true).use { f ->
        val repo = f.graph.phoneAudio
        repo.start()
        f.drain("journal store admitted") { repo.current(f.graph.session.version()) }
        f.prepareOrdinary()
        f.drain("paused song ready") { f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null } }
        val captured = f.projection.state.value
        val source = checkNotNull(captured.playAlongSource)
        val revision = f.revision
        val traversal = f.hw.traversal(0)
        val selectionEpoch = f.field("selectionEpoch") as Long
        val journal = f.playerField("journal") as NativeListeningJournal
        val journalStamp = journal.stamp(0).also { assertTrue(it >= 0L) }
        val contextReadEntered = CountDownLatch(1)
        val releaseContextRead = CountDownLatch(1)
        val admission = f.graph.contextStarts
        val endpoint = f.graph.endpoint.identity
        val replacement = "context-after-native-refusal"
        val capture = admission.capture(endpoint, f.scope.accountId) {
            if (Looper.myLooper() == Looper.getMainLooper()) true else {
                contextReadEntered.countDown()
                releaseContextRead.await(10, TimeUnit.SECONDS)
            }
        }
        admission.stage(capture, QueueSnapshot(endpoint, f.scope.accountId,
            listOf(SavedOccurrence(replacement, 2, "Replacement", "Fixture", false, durationMs = 6000)), 0, 0))
        val context = f.controller.sendCustomCommand(SessionCommand(SoundQLibraryService.START_CONTEXT, Bundle.EMPTY),
            Bundle().apply { putString("ticket", capture.ticket) })
        try {
            f.drain("context held beyond service admission") { contextReadEntered.count == 0L }
            assertFalse(context.isDone)
            val admittedContext = f.field("selectionEpoch") as Long
            assertTrue(admittedContext > selectionEpoch)
            f.hw.refuseSeek = true
            val reply = f.controller.sendCustomCommand(SessionCommand(PLAY_ALONG_SEEK, Bundle.EMPTY), Bundle().apply {
                putString("clockSeek", Json.encodeToString(ClockSeek(checkNotNull(captured.clockAuthority), PlayerClockMode.Song,
                    1_500, ClockDestination(source.occurrence, 1_500))))
                putString(PLAY_ALONG_SOURCE, Json.encodeToString(source))
            })
            f.drain("native refused the actual Seek") { f.hw.refusedSeeks > 0 }
            assertEquals("zero native admission must not retire transport", revision, f.revision)
            f.drain("zero-admission refusal reported") { reply.isDone }
            assertEquals(SessionError.ERROR_INVALID_STATE, reply.get().resultCode)
            assertFalse(reply.get().extras.getBoolean("cueSeekAdmitted"))
            assertEquals(admittedContext, f.field("selectionEpoch"))
            assertEquals(journalStamp, journal.stamp(0))
            assertEquals(1, f.hw.refusedSeeks)
            assertEquals(0L, f.player.currentPosition)
            assertEquals(traversal, f.hw.traversal(0))
            assertEquals(source, f.player.selectedPlayAlongSource())
            assertFalse(f.player.playWhenReady)
            assertTrue(f.hw.played.isEmpty())
        } finally {
            f.hw.refuseSeek = false
            releaseContextRead.countDown()
        }
        f.drain("held context survives zero native admission") { context.isDone }
        assertEquals(SessionResult.RESULT_SUCCESS, context.get().resultCode)
        assertEquals(replacement, f.player.currentMediaItem?.mediaId)
    }

    @Test fun admittedCueWithHeldRendererAckIsUnconfirmedNotRefused() = Fixture(playAlong = true).use { f ->
        f.prepareOrdinary()
        f.drain("paused song with source and clock") {
            f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null }
        }
        val captured = f.projection.state.value
        val source = checkNotNull(captured.playAlongSource)
        val epoch = f.field("selectionEpoch") as Long
        f.hw.holdSeek = true
        val reply = f.controller.sendCustomCommand(SessionCommand(PLAY_ALONG_SEEK, Bundle.EMPTY), Bundle().apply {
            putString("clockSeek", Json.encodeToString(ClockSeek(checkNotNull(captured.clockAuthority), PlayerClockMode.Song,
                1_500, ClockDestination(source.occurrence, 1_500))))
            putString(PLAY_ALONG_SOURCE, Json.encodeToString(source))
        })
        f.drain("native admitted a seek whose application is held") { f.hw.heldSeekSamples.isNotEmpty() }
        assertFalse(reply.isDone)
        assertEquals(epoch + 1, f.field("selectionEpoch"))
        assertEquals(0L, f.player.currentPosition)
        f.main.idleFor(Duration.ofMillis(8_100))
        f.drain("exact receipt deadline without a renderer ACK") { reply.isDone }
        assertEquals(SessionError.ERROR_UNKNOWN, reply.get().resultCode)
        assertTrue(reply.get().extras.getBoolean("cueSeekAdmitted"))
        assertEquals(0L, f.player.currentPosition)
        f.hw.acknowledgeHeldSeek()
        f.drain("renderer applies the previously admitted command") { f.player.currentPosition == 1_500L }
        assertEquals(1, f.hw.transport.count { it.operation == 3 })
        assertFalse(f.player.playWhenReady)
        assertTrue(f.hw.played.isEmpty())
    }

    /** Hold the real control lane inside its hardware port, AFTER a positive FIFO
     * sequence has been assigned but BEFORE its continuation can be posted to Main. */
    private class CueReturn(val f: Fixture, target: Long, playAlong: Boolean = true) : AutoCloseable {
        private val entered = CompletableFuture<Long>()
        private val release = CountDownLatch(1)
        val reply: ListenableFuture<SessionResult>
        init {
            val captured = f.projection.state.value
            val source = checkNotNull(captured.playAlongSource)
            f.hw.holdSeek = true
            f.hw.afterSeekAdmission = { sequence ->
                entered.complete(sequence)
                check(release.await(10, TimeUnit.SECONDS))
            }
            val command = if (playAlong) PLAY_ALONG_SEEK else CLOCK_SEEK
            reply = f.controller.sendCustomCommand(SessionCommand(command, Bundle.EMPTY), Bundle().apply {
                putString("clockSeek", Json.encodeToString(ClockSeek(checkNotNull(captured.clockAuthority), PlayerClockMode.Song,
                    target, ClockDestination(source.occurrence, target))))
                if (playAlong) putString(PLAY_ALONG_SOURCE, Json.encodeToString(source))
            })
        }
        fun entered(): Long {
            f.drain("native FIFO accepted cue before Main return", advanceOwner = false) { entered.isDone }
            assertFalse(reply.isDone)
            return entered.get().also { assertTrue(it > 0L) }
        }
        override fun close() { release.countDown() }
    }

    /** Production startup observers, Library parser and Media3 service. Only audio acquisition/output are controlled. */
    private fun Fixture.libraryModel(store: ViewModelStore, count: Int): ProductViewModel {
        app.libraryFixtureRows = count
        graph.javaClass.getDeclaredField("controllerOwner").apply { isAccessible = true }.set(graph, lazyOf(projection))
        val model = ViewModelProvider(store, ViewModelProvider.AndroidViewModelFactory(app))[ProductViewModel::class.java]
        drain("initial Library acknowledgement") { model.library.value.let { it.rows.size == minOf(count, 20) && !it.loading } }
        return model
    }

    @Test fun libraryRowCompleteTapNeedsNoMetadataAndRetapKeepsThePlayingOccurrence() = Fixture().use { f ->
        val store = ViewModelStore()
        try {
            val model = f.libraryModel(store, 12)
            val shown = model.library.value
            val before = f.app.libraryPages.toList()
            model.play(8, shown.rows)
            f.drain("accepted Library row playing") { f.player.isPlaying && model.playback.value.queue.size == 12 }
            f.settled()
            val initial = f.topology()
            assertEquals(8, initial.index)
            assertEquals((10L..21L).toList(), model.playback.value.queue.map { it.trackId })
            assertEquals("No post-tap Library request", before, f.app.libraryPages.toList())
            f.hw.cursor(0, 321)
            f.drain("session cursor advanced") { f.player.currentPosition == 321L }
            val playing = f.topology()
            val loads = f.hw.acceptedLoads.toList()
            val parent = model.viewModelScope.coroutineContext.job
            val beforeTap = parent.children.toSet()
            repeat(3) { model.play(8, shown.rows) }
            f.drain("retaps settled") { parent.children.all { it in beforeTap } }
            f.settled()
            assertEquals(playing, f.topology()); assertEquals(loads, f.hw.acceptedLoads.toList())
            assertSame(shown, model.library.value)
            assertEquals(before, f.app.libraryPages.toList())
            model.play(4, shown.rows)
            f.drain("a distinct Library selection still starts") { f.player.currentMediaItemIndex == 4 && f.player.isPlaying }
            assertEquals("Library 4", f.player.currentMediaItem!!.mediaMetadata.title)
        } finally { store.clear() }
    }

    @Test fun libraryRowPartialWarmSharesTheHeldScanAndPreservesManualOrderAndUndo() = Fixture().use { f ->
        val store = ViewModelStore()
        val page = LibraryPageGate("", 100, 100)
        f.app.libraryGates += page
        try {
            val model = f.libraryModel(store, 501)
            val shown = model.library.value
            f.drain("warm read reached page 100 before the first tap") { page.entered.count == 0L }
            assertEquals(0, f.player.mediaItemCount); assertFalse(f.player.playWhenReady)
            f.projection.playContext(shown.rows.take(3), 1)
            f.drain("old queue") { f.player.mediaItemCount == 3 && f.player.isPlaying }
            f.projection.pause()
            f.drain("paused old queue") { !f.player.playWhenReady && !f.player.isPlaying }
            f.projection.enqueue(shown.rows[8], next = true)
            f.drain("manual row acknowledged") { model.playback.value.queue.getOrNull(2)?.manual == true }
            f.projection.seek(1300)
            f.drain("old cursor") { f.player.currentPosition == 1300L }
            val old = f.topology()
            val loads = f.hw.acceptedLoads.toList()
            val parent = model.viewModelScope.coroutineContext.job
            val before = parent.children.toSet()
            repeat(3) { model.play(8, shown.rows) }
            val read = parent.children.single { it !in before }
            assertEquals(old, f.topology()); assertEquals(loads, f.hw.acceptedLoads.toList())
            assertEquals(1L, page.release.count); assertFalse(read.isCompleted)
            page.release.countDown()
            f.drain("complete context and selected source acknowledged") {
                read.isCompleted && f.player.isPlaying && model.playback.value.queue.size == 502 && !model.timeline.value.writable
            }
            val queue = model.playback.value.queue
            val ids = (0 until 501).map { if (it == 120) 1L else it + 10L }.toMutableList().apply { add(9, 18L) }
            assertEquals(ids, queue.map { it.trackId })
            assertEquals(502, queue.map { it.occurrenceId }.distinct().size)
            assertEquals(8, f.player.currentMediaItemIndex); assertEquals(queue[8].occurrenceId, f.player.currentMediaItem!!.mediaId)
            assertSame(old.rows[2], f.player.getMediaItemAt(9)); assertTrue(queue[9].manual)
            assertEquals(loads.size + 1, f.hw.acceptedLoads.size)
            assertSame(shown, model.library.value)
            assertEquals(listOf(0, 0, 100, 200, 300, 400, 500), f.app.libraryPages.map { it.offset })
            f.projection.undo()
            f.drain("Undo to the exact paused queue") { f.player.mediaItemCount == old.rows.size && !f.player.playWhenReady }
            assertEquals(old.rows, f.topology().rows); assertEquals(old.index, f.player.currentMediaItemIndex)
            assertEquals(old.cursor, f.player.currentPosition); assertFalse(f.player.isPlaying)
        } finally { page.release.countDown(); store.clear() }
    }

    @Test fun libraryRowImmediateRetapsInstallOnceEvenBeforeControllerAcknowledgement() = Fixture().use { f ->
        val store = ViewModelStore()
        try {
            val model = f.libraryModel(store, 12)
            val shown = model.library.value
            // A same-ID selection in another order is not the requested context.
            val other = shown.rows.toMutableList().apply { add(0, removeAt(1)) }
            f.projection.playContext(other, 8)
            f.drain("different queue playing the same song") { f.player.isPlaying && model.playback.value.queue.size == 12 }
            val old = f.topology()
            val changes = mutableListOf<String>()
            f.player.addListener(object : Player.Listener {
                override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) { mediaItem?.let { changes += it.mediaId } }
            })
            repeat(3) { model.play(8, shown.rows) }
            assertEquals("guard the account even while the eager request is masked", f.scope.epoch.toString(),
                f.controller.currentMediaItem?.requestMetadata?.extras?.getString("expectedEpoch"))
            f.drain("new order acknowledged") { f.player.isPlaying && model.playback.value.queue.firstOrNull()?.trackId == 10L }
            f.settled()
            assertEquals((10L..21L).toList(), model.playback.value.queue.map { it.trackId })
            assertEquals(listOf(f.player.currentMediaItem!!.mediaId), changes)
            assertEquals(8, f.player.currentMediaItemIndex)
            f.projection.undo()
            f.drain("exact prior order recovered") { !f.player.playWhenReady && f.player.currentMediaItem?.mediaId == old.rows[8].mediaId }
            assertEquals(old.rows, f.topology().rows)
        } finally { store.clear() }
    }

    @Test fun libraryRowPreparedPartialStartsBeforeAnUnrelatedLaterReadAndSelectsBeyondTheFirstPage() = Fixture().use { f ->
        val store = ViewModelStore()
        val unrelated = LibraryPageGate("", 0, 100)
        try {
            val model = f.libraryModel(store, 501)
            val shown = model.library.value
            val capture = checkNotNull(f.graph.library.capturePlayback(shown.rows, 17))
            f.drain("complete metadata receipt while browse remains a prefix") { f.graph.library.preparedPlayback(capture)?.size == 501 }
            assertSame(shown, model.library.value); assertEquals(20, shown.rows.size)
            assertEquals(0, f.player.mediaItemCount); assertTrue(f.hw.acceptedLoads.isEmpty())
            val wire = f.app.libraryPages.toList()
            f.app.libraryGates += unrelated
            model.play(17, shown.rows)
            f.drain("prepared partial context started") { f.player.isPlaying && model.playback.value.queue.size == 501 }
            assertEquals(wire, f.app.libraryPages.toList()); assertEquals(1L, unrelated.entered.count)
            assertEquals(17, f.player.currentMediaItemIndex); assertEquals("Library 17", f.player.currentMediaItem!!.mediaMetadata.title)
            val selected = f.topology()
            repeat(2) { model.play(17, shown.rows) }
            f.settled()
            assertEquals(selected, f.topology())
            val last = model.playback.value.queue.last()
            f.projection.select(last.occurrenceId)
            f.drain("later occurrence selected") { f.player.currentMediaItemIndex == 500 && !f.player.playWhenReady }
            assertEquals(510L, last.trackId); assertEquals(last.occurrenceId, f.player.currentMediaItem!!.mediaId)
            f.projection.toggle()
            f.drain("later occurrence plays") { f.player.isPlaying && f.hw.acceptedLoads.last().occurrence == last.occurrenceId }
            assertEquals("Library 500", f.player.currentMediaItem!!.mediaMetadata.title)
        } finally { unrelated.release.countDown(); store.clear() }
    }

    @Test fun libraryRowSameSourceNewSelectionSharesOneHeldRead() = sharedRowRead(returnToFirst = false)
    @Test fun libraryRowSameSourceAbaSharesOneHeldRead() = sharedRowRead(returnToFirst = true)
    @Test fun libraryRowSameSourceColdRetrySharesOneHeldRead() = sharedRowRead(returnToFirst = true, cold = true)

    private fun sharedRowRead(returnToFirst: Boolean, cold: Boolean = false) = Fixture().use { f ->
        val store = ViewModelStore()
        val held = LibraryPageGate("", 100, 100)
        val failed = LibraryPageGate("", 0, 100, fail = true).apply { release.countDown() }
        if (cold) f.app.libraryGates += failed
        f.app.libraryGates += held
        try {
            val model = f.libraryModel(store, 501)
            val shown = model.library.value
            if (cold) {
                val scan = ProductViewModel::class.java.getDeclaredField("libraryScan").apply { isAccessible = true }
                f.drain("failed prewarm settled silently") { failed.entered.count == 0L && scan.get(model) == null }
                assertNull(model.playback.value.error)
            } else f.drain("prewarm reached second page") { held.entered.count == 0L }
            fun tap(index: Int): Job {
                val parent = model.viewModelScope.coroutineContext.job
                val before = parent.children.toSet()
                model.play(index, shown.rows)
                return parent.children.single { it !in before }
            }
            val starts = mutableListOf(tap(8))
            if (cold) f.drain("explicit retry reached second page") { held.entered.count == 0L }
            starts += tap(12)
            if (returnToFirst) starts += tap(8)
            assertTrue(starts.none { it.isCompleted })
            assertEquals(0, f.player.mediaItemCount); assertTrue(f.hw.acceptedLoads.isEmpty())
            held.release.countDown()
            f.drain("row requests and selected native playback acknowledged") { starts.all { it.isCompleted } && f.player.isPlaying }
            f.settled()
            val initial = listOf(LibraryWirePage("", 0)) + if (cold) listOf(LibraryWirePage("", 0, 100)) else emptyList()
            assertEquals(initial + (0..500 step 100).map { LibraryWirePage("", it, 100) }, f.app.libraryPages.toList())
            assertNull(model.playback.value.error)
            assertEquals(501, model.playback.value.queue.size)
            assertEquals(if (returnToFirst) 8 else 12, f.player.currentMediaItemIndex)
            assertEquals(listOf(f.player.currentMediaItem!!.mediaId), f.hw.acceptedLoads.map { it.occurrence })
            assertTrue(f.player.isPlaying); assertSame(shown, model.library.value)
        } finally { held.release.countDown(); store.clear() }
    }

    @Test fun libraryRowRejectedTapCannotRetireMixedMetadata() = Fixture().use { f ->
        val store = ViewModelStore()
        val held = LibraryPageGate("", 100, 100)
        f.app.libraryGates += held
        try {
            val model = f.libraryModel(store, 221)
            val shown = model.library.value
            f.drain("prewarm held") { held.entered.count == 0L }
            val mixed = f.jobs.launch(start = CoroutineStart.UNDISPATCHED) { model.completeLibraryProjection(shown) }
            f.projection.close()
            model.play(8, shown.rows)
            held.release.countDown()
            f.drain("mixed metadata settled without a controller") { mixed.isCompleted }
            assertEquals(listOf(LibraryWirePage("", 0)) + (0..200 step 100).map { LibraryWirePage("", it, 100) },
                f.app.libraryPages.toList())
            assertTrue(model.library.value.completeProjection); assertEquals(221, model.library.value.analysis.size)
            assertTrue(f.hw.acceptedLoads.isEmpty()); assertEquals(0, f.player.mediaItemCount)
        } finally { held.release.countDown(); store.clear() }
    }

    @Test fun libraryRowMixedProjectionJoinsHeldWarmReadWithAnalysis() = sharedProjection(failure = false)
    @Test fun libraryRowMixedProjectionCannotReplayFailedTailOrStartFromPrefix() = sharedProjection(failure = true)

    private fun sharedProjection(failure: Boolean) = Fixture().use { f ->
        val store = ViewModelStore()
        val held = LibraryPageGate("", 100, 100, fail = failure)
        f.app.libraryGates += held
        try {
            val model = f.libraryModel(store, 221)
            val shown = model.library.value
            f.drain("prewarm held at second page") { held.entered.count == 0L }
            val mixed = f.jobs.launch(start = CoroutineStart.UNDISPATCHED) { model.completeLibraryProjection(shown) }
            assertFalse(mixed.isCompleted)
            val parent = model.viewModelScope.coroutineContext.job
            val before = parent.children.toSet()
            model.play(8, shown.rows)
            val start = parent.children.single { it !in before }
            assertSame(shown, model.library.value); assertEquals(0, f.player.mediaItemCount)
            held.release.countDown()
            if (failure) {
                f.drain("both failed read consumers settled") { mixed.isCompleted && start.isCompleted }
                assertEquals(listOf(LibraryWirePage("", 0), LibraryWirePage("", 0, 100), LibraryWirePage("", 100, 100)),
                    f.app.libraryPages.toList())
                assertEquals("Playback context could not be loaded. The existing queue is unchanged.", model.playback.value.error)
                assertTrue(model.library.value.projectionError); assertFalse(model.library.value.completeProjection)
                assertSame(shown.rows, model.library.value.rows); assertEquals(0, f.player.mediaItemCount)
                assertTrue(f.hw.acceptedLoads.isEmpty())
                return@use
            }
            f.drain("projection and full playback both received the shared read") {
                mixed.isCompleted && start.isCompleted && f.player.isPlaying && model.playback.value.queue.size == 221
            }
            f.settled()
            assertEquals(listOf(LibraryWirePage("", 0)) + (0..200 step 100).map { LibraryWirePage("", it, 100) },
                f.app.libraryPages.toList())
            val ready = model.library.value
            assertTrue(ready.completeProjection); assertFalse(ready.projectionError)
            assertSame(shown.rows[8], ready.rows[8]); assertEquals(8, f.player.currentMediaItemIndex)
            assertEquals(ready.rows.map { it.id.value }, model.playback.value.queue.map { it.trackId })
            assertEquals(221, ready.analysis.size)
            assertEquals(120.0, ready.analysis[TrackId(10)]?.bpm)
            assertEquals(140.0, ready.analysis[TrackId(230)]?.bpm)
        } finally { held.release.countDown(); store.clear() }
    }

    @Test fun libraryRowSupersededByNewManualEditCannotOverwriteTheAcceptedChange() = heldLibraryRow("manual")
    @Test fun libraryRowSupersededBySecondControllerPauseCannotResumeTheOldQueue() = heldLibraryRow("pause")
    @Test fun libraryRowMixedBrowseKeepsOneScanAfterSecondControllerPause() = heldLibraryRow("pause", mixed = true)
    @Test fun libraryRowCancelledMixedBrowseCannotKeepAPausedScanAlive() = heldLibraryRow("leave", mixed = true)
    @Test fun libraryRowMixedBrowseCannotOutliveTheAccount() = heldLibraryRow("account", mixed = true)
    @Test fun libraryRowMixedBrowseCannotReplaceANewerQuery() = heldLibraryRow("selection", mixed = true)
    @Test fun libraryRowRetiredAccountCannotInstallTheHeldRead() = heldLibraryRow("account")
    @Test fun libraryRowInvalidTailIsRefusedAndExplicitRetryCanStart() = heldLibraryRow("invalid")
    @Test fun libraryRowNewerSelectionWinsBeforeTheOlderPageIsReleased() = heldLibraryRow("selection")

    private fun heldLibraryRow(action: String, mixed: Boolean = false) = Fixture().use { f ->
        val store = ViewModelStore()
        val held = LibraryPageGate("", 100, 100)
        f.app.libraryGates += held
        val remote = MediaController.Builder(f.app, (f.field("session") as MediaSession).token).buildAsync()
        try {
            f.drain("second controller") { remote.isDone }
            val model = f.libraryModel(store, 501)
            val shown = model.library.value
            f.drain("warm scan held") { held.entered.count == 0L }
            f.projection.playContext(shown.rows.take(3), 1)
            f.drain("old playing") { f.player.isPlaying && model.playback.value.queue.size == 3 }
            f.projection.pause(); f.drain("old paused") { !f.player.playWhenReady && !f.player.isPlaying }
            f.projection.seek(1300); f.drain("old seek") { f.player.currentPosition == 1300L }
            val old = f.topology()
            val browse = if (mixed) f.jobs.launch(start = CoroutineStart.UNDISPATCHED) {
                model.completeLibraryProjection(shown)
            }.also { assertFalse(it.isCompleted) } else null
            val jobs = model.viewModelScope.coroutineContext.job
            val before = jobs.children.toSet()
            model.play(8, shown.rows)
            val read = jobs.children.single { it !in before }
            val epoch = f.field("selectionEpoch") as Long
            val transport = f.field("transport") as com.soundq.android.playback.system.ServiceTransportPlayer
            val revision = transport.revision
            val loadsBefore = f.hw.acceptedLoads.toList()
            when(action) {
                "manual" -> {
                    f.projection.enqueue(shown.rows.last(), next = true)
                    f.drain("manual occurrence acknowledged") { model.playback.value.queue.getOrNull(2)?.manual == true }
                }
                "pause", "leave" -> {
                    if (action == "leave") {
                        checkNotNull(browse).cancel()
                        f.drain("mixed browse cancelled before Pause") { browse.isCompleted }
                    }
                    remote.get().pause()
                    f.drain("remote Pause admitted and executed") { (f.field("selectionEpoch") as Long) > epoch && transport.revision > revision }
                }
                "account" -> {
                    assertTrue(old.generation > 0L)
                    f.graph.session.retire()
                    f.drain("account and output retirement acknowledged") {
                        f.field("account") == null && f.player.mediaItemCount == 0 && model.library.value.rows.isEmpty() && f.hw.empty()
                    }
                }
                "invalid" -> f.app.libraryFixtureRows = 502
                "selection" -> {
                    model.refine(LibraryQuery(text = "Library"))
                    f.drain("distinct query accepted while older page held") {
                        model.library.value.let { it.query.text == "Library" && !it.loading && it.rows.size == 20 }
                    }
                    model.play(12, model.library.value.rows)
                    f.drain("newer selection plays independently") { f.player.isPlaying && f.player.currentMediaItemIndex == 12 && model.playback.value.queue.size == 501 }
                    assertEquals((10L..510L).toList(), model.playback.value.queue.map { it.trackId })
                    assertEquals(listOf(LibraryWirePage("Library", 0)) + (0..500 step 100).map { LibraryWirePage("Library", it, 100) },
                        f.app.libraryPages.filter { it.query == "Library" })
                }
                else -> error(action)
            }
            val accepted = f.topology()
            val grants = (f.field("grants") as Map<*, *>).toMap()
            val loads = f.hw.acceptedLoads.toList()
            val requests = f.app.libraryPages.toList()
            assertFalse(read.isCompleted); assertEquals(1L, held.release.count)
            held.release.countDown()
            f.drain("retired or refused read settled") { read.isCompleted && browse?.isCompleted != false }
            f.settled()
            assertEquals(accepted, f.topology()); assertEquals(grants, (f.field("grants") as Map<*, *>).toMap())
            assertEquals(loads, f.hw.acceptedLoads.toList())
            if (mixed && action == "pause") {
                val ready = model.library.value
                assertFalse("Pause retired playback, not the active mixed browse", ready.projectionError)
                assertTrue(ready.completeProjection); assertSame(shown.rows[8], ready.rows[8])
                assertEquals((0 until 501).map { if (it == 120) 1L else it + 10L }, ready.rows.map { it.id.value })
                assertEquals(501, ready.analysis.size)
                assertEquals(listOf(LibraryWirePage("", 0)) + (0..500 step 100).map { LibraryWirePage("", it, 100) },
                    f.app.libraryPages.toList())
            } else assertEquals(requests, f.app.libraryPages.toList())
            if (action != "selection")assertEquals(loadsBefore, loads)
            if (action == "invalid" || action == "pause" || action == "leave")assertEquals(old, accepted)
            if (action == "leave") assertSame(shown, model.library.value)
            if (mixed && action == "account") assertTrue(model.library.value.rows.isEmpty())
            if (mixed && action == "selection") assertEquals("Library", model.library.value.query.text)
            if (action == "invalid") {
                assertEquals("Playback context could not be loaded. The existing queue is unchanged.", model.playback.value.error)
                assertSame(shown, model.library.value)
                f.app.libraryFixtureRows = 501
                model.play(8, shown.rows)
                f.drain("valid explicit retry") { f.player.isPlaying && f.player.currentMediaItemIndex == 8 && model.playback.value.queue.size == 501 }
                assertNull(model.playback.value.error)
            } else assertNull(model.playback.value.error)
        } finally { held.release.countDown(); store.clear(); MediaController.releaseFuture(remote) }
    }

    @Test fun libraryRowUnsupportedCountRefusesWithoutTouchingThePausedQueue() = Fixture().use { f ->
        val store = ViewModelStore()
        try {
            val model = f.libraryModel(store, QueuePolicy.MAX_LOGICAL_TRACKS + 1)
            val shown = model.library.value
            f.projection.playContext(shown.rows.take(3), 1)
            f.drain("old playing") { f.player.isPlaying && model.playback.value.queue.size == 3 }
            f.projection.pause(); f.drain("old paused") { !f.player.playWhenReady && !f.player.isPlaying }
            f.projection.seek(1300); f.drain("old seek") { f.player.currentPosition == 1300L }
            val old = f.topology()
            val loads = f.hw.acceptedLoads.toList()
            val revision = model.playback.value.failureRevision
            model.play(5, shown.rows)
            f.drain("visible context refusal") { model.playback.value.failureRevision > revision }
            assertTrue(model.playback.value.error.orEmpty().contains("existing queue is unchanged"))
            assertEquals(old, f.topology()); assertEquals(loads, f.hw.acceptedLoads.toList())
            assertEquals(listOf(LibraryWirePage("", 0)), f.app.libraryPages.toList())
        } finally { store.clear() }
    }

    @Test fun libraryRowHeldTicketRetapJoinsAndRemotePauseCannotReportASpuriousCapacityError() = Fixture().use { f ->
        val store = ViewModelStore()
        val remote = MediaController.Builder(f.app, (f.field("session") as MediaSession).token).buildAsync()
        try {
            f.drain("second controller") { remote.isDone }
            val model = f.libraryModel(store, 501)
            val shown = model.library.value
            val source = checkNotNull(f.graph.library.capturePlayback(shown.rows, 3))
            f.drain("ready large context") { f.graph.library.preparedPlayback(source) != null }
            f.projection.playContext(shown.rows.take(2), 1)
            f.drain("old playing") { f.player.isPlaying && model.playback.value.queue.size == 2 }
            f.projection.pause(); f.drain("old paused") { !f.player.playWhenReady && !f.player.isPlaying }
            val old = f.topology()
            val errorRevision = model.playback.value.failureRevision
            val admission = f.graph.contextStarts
            val active = ContextStartAdmission::class.java.getDeclaredField("active").apply { isAccessible = true }
            val jobs = model.viewModelScope.coroutineContext.job
            val before = jobs.children.toSet()
            val lock = checkNotNull(QueueSnapshotStore::class.java.getDeclaredField("lock").apply { isAccessible = true }.get(null))
            val delivery = synchronized(lock) {
                model.play(3, shown.rows)
                f.drain("staging held") { active.get(admission) != null }
                val ticket = active.get(admission) as ContextStartAdmission.Capture
                assertTrue(admission.current(ticket))
                repeat(3) { model.play(3, shown.rows) }
                assertSame(ticket, active.get(admission))
                val task = jobs.children.single { it !in before }
                val epoch = f.field("selectionEpoch") as Long
                val transport = f.field("transport") as com.soundq.android.playback.system.ServiceTransportPlayer
                val revision = transport.revision
                remote.get().pause()
                f.drain("remote Pause executed") { (f.field("selectionEpoch") as Long) > epoch && transport.revision > revision }
                assertFalse(admission.current(ticket)); assertFalse(task.isCompleted)
                task
            }
            f.drain("retired ticket settled") { delivery.isCompleted }
            assertEquals(old, f.topology()); assertEquals(errorRevision, model.playback.value.failureRevision)
            assertNull(model.playback.value.error)
        } finally { store.clear(); MediaController.releaseFuture(remote) }
    }

    @Test fun libraryRowHeldServiceReadCannotRemoveANewerManualGrant() = Fixture().use { f ->
        val store = ViewModelStore()
        val remote = MediaController.Builder(f.app, (f.field("session") as MediaSession).token).buildAsync()
        try {
            f.drain("second controller") { remote.isDone }
            val model = f.libraryModel(store, 501)
            val shown = model.library.value
            val source = checkNotNull(f.graph.library.capturePlayback(shown.rows, 3))
            f.drain("accepted metadata before staging") { f.graph.library.preparedPlayback(source) != null }
            f.projection.playContext(shown.rows.take(2), 1)
            f.drain("old playing") { f.player.isPlaying && model.playback.value.queue.size == 2 }
            f.projection.pause(); f.drain("old paused") { !f.player.playWhenReady && !f.player.isPlaying }
            val admission = f.graph.contextStarts
            val ticket = admission.capture(f.graph.endpoint.identity, f.scope.accountId) { f.graph.library.ownsPlayback(source) }
            val saved = checkNotNull(f.graph.library.preparedPlayback(source)).map { track ->
                SavedOccurrence(java.util.UUID.randomUUID().toString(), track.id.value, track.title, track.artist, false, false, track.durationMs)
            }
            admission.stage(ticket, QueueSnapshot(ticket.endpoint, ticket.account, saved, 3, 0))
            val epoch = f.field("selectionEpoch") as Long
            val lock = checkNotNull(QueueSnapshotStore::class.java.getDeclaredField("lock").apply { isAccessible = true }.get(null))
            val (result, accepted, grants) = synchronized(lock) {
                val reply = remote.get().sendCustomCommand(SessionCommand(SoundQLibraryService.START_CONTEXT, Bundle.EMPTY),
                    Bundle().apply { putString("ticket", ticket.ticket) })
                f.drain("service claimed the staged metadata") { (f.field("selectionEpoch") as Long) > epoch }
                assertTrue(admission.current(ticket)); assertFalse(reply.isDone)
                f.projection.enqueue(shown.rows[7], next = true)
                f.drain("newer manual mutation acknowledged") { model.playback.value.queue.getOrNull(2)?.manual == true }
                assertFalse(admission.current(ticket)); assertFalse(reply.isDone)
                val grants = (f.field("grants") as Map<*, *>).toMap()
                assertTrue(grants.containsKey(f.player.getMediaItemAt(2).localConfiguration!!.uri.toString()))
                Triple(reply, f.topology(), grants)
            }
            f.drain("superseded service read refused") { result.isDone }
            assertNotEquals(SessionResult.RESULT_SUCCESS, result.get().resultCode)
            assertEquals(accepted, f.topology()); assertEquals(grants, (f.field("grants") as Map<*, *>).toMap())
            f.projection.select(accepted.rows[2].mediaId)
            f.drain("retained manual selected") { f.player.currentMediaItemIndex == 2 }
            f.projection.toggle()
            f.drain("retained manual plays") { f.player.isPlaying && f.hw.acceptedLoads.last().occurrence == accepted.rows[2].mediaId }
        } finally { store.clear(); MediaController.releaseFuture(remote) }
    }

    @Test fun libraryRowAcceptedBrowseCompletionUnblocksATapWhileTheSpeculativePageIsStillHeld() = browseWinsScan(false)

    @Test fun libraryRowAcceptedMixedProjectionUnblocksTheSameTapWithoutReplacingItsPrefix() = browseWinsScan(true)

    private fun browseWinsScan(mixed: Boolean) = Fixture().use { f ->
        val store = ViewModelStore()
        val held = LibraryPageGate("", 0, 100)
        f.app.libraryGates += held
        try {
            val model = f.libraryModel(store, 41)
            f.drain("speculative read is held") { held.entered.count == 0L }
            val shown = model.library.value
            model.play(12, shown.rows)
            if (mixed) {
                val projection = f.jobs.launch(Dispatchers.IO) { f.graph.library.completeProjection(shown) }
                f.drain("mixed server projection accepted") { projection.isCompleted && model.library.value.completeProjection }
            } else for (count in listOf(40, 41)) {
                model.loadMore(model.library.value) { true }
                f.drain("the ordinary append was accepted") { model.library.value.let { it.rows.size == count && !it.loading } }
            }
            f.drain("the complete accepted browse must win without the outstanding speculative response") {
                f.player.isPlaying && f.player.currentMediaItemIndex == 12 && model.playback.value.queue.size == 41
            }
            assertEquals(1L, held.release.count)
            assertEquals((10L..50L).toList(), model.playback.value.queue.map { it.trackId })
            val installed = f.topology()
            f.app.libraryFixtureRows = 42 // obsolete response must not replace the accepted order
            held.release.countDown()
            val scan = ProductViewModel::class.java.getDeclaredField("libraryScan").apply { isAccessible = true }
            f.drain("obsolete read settled") { scan.get(model) == null }
            f.settled(); assertEquals(installed, f.topology()); assertNull(model.playback.value.error)
            val browse = if (mixed) listOf(0, 20, 40) else listOf(20, 40)
            assertEquals(listOf(LibraryWirePage("", 0), LibraryWirePage("", 0, 100)) + browse.map { LibraryWirePage("", it) }, f.app.libraryPages.toList())
            assertSame(shown.rows[12], model.library.value.rows[12])
        } finally { held.release.countDown(); store.clear() }
    }

    @Test fun libraryReadCapturedAfterCueFifoSurvivesLateCueSettlement() = playLibraryAcrossCueReturn(newerRead = true)

    @Test fun admittedCueStillRetiresOlderLibraryRead() = playLibraryAcrossCueReturn(newerRead = false)

    @Test fun coldLibraryReadCapturedAfterCueFifoSurvivesLateCueSettlement() = playLibraryAcrossCueReturn(newerRead = true, cold = true)

    @Test fun admittedCueStillRetiresOlderColdLibraryRead() = playLibraryAcrossCueReturn(newerRead = false, cold = true)

    private fun playLibraryAcrossCueReturn(newerRead: Boolean, cold: Boolean = false) = Fixture(playAlong = true).use { f ->
        f.app.libraryFixtureRows = QueuePolicy.MAX_CONTEXT_TRACKS + 1 // use the production ticket path after paging
        val query = "Library"
        val like = LibraryPageGate("", 100)
        val readPage = LibraryPageGate(query, 0, 100)
        f.app.libraryGates += like
        val models = ViewModelStore()
        try {
            f.prepareOrdinary()
            // No ViewModel exists yet: this unfiltered paging is the service's
            // real Like reconciliation for the initially selected track.
            f.drain("service Like read is held at its known page") { like.entered.count == 0L }
            assertEquals((0..100 step 20).map { LibraryWirePage("", it) }, f.app.libraryPages.toList())
            f.drain("initial paused song and clock") { f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null } }
            val original = f.player.currentMediaItem?.mediaId
            // ProductViewModel uses the real controller already connected to this test's service token.
            f.graph.javaClass.getDeclaredField("controllerOwner").apply { isAccessible = true }.set(f.graph, lazyOf(f.projection))
            val model = ViewModelProvider(models, ViewModelProvider.AndroidViewModelFactory(f.app))[ProductViewModel::class.java]
            f.drain("Library ViewModel accepted initial TLS rows") { model.library.value.rows.size == 20 && !model.library.value.loading }
            val initial = checkNotNull(f.graph.library.capturePlayback(model.library.value.rows, 0))
            f.drain("unfiltered warm read accepted before refinement") { f.graph.library.preparedPlayback(initial)?.size == f.app.libraryFixtureRows }
            assertEquals((0..100 step 20).map { LibraryWirePage("", it) } + LibraryWirePage("", 0) +
                (0 until f.app.libraryFixtureRows step 100).map { LibraryWirePage("", it, 100) }, f.app.libraryPages.toList())
            val pagesBefore = f.app.libraryPages.size
            // In the cold control the passive request fails before the tap. The original
            // command-timed GET then enters on either side of the actual cue admission.
            val warm = if (cold) LibraryPageGate(query, 0, 100, fail = true).apply { release.countDown() } else readPage
            f.app.libraryGates += warm // distinct from the visible 20-row request
            model.refine(LibraryQuery(text = query))
            f.drain("Library ViewModel accepted the context's distinct query") {
                model.library.value.let { it.rows.size == 20 && !it.loading && it.query.text == query }
            }
            f.drain("passive metadata request entered") { warm.entered.count == 0L }
            if (cold) {
                val scan = ProductViewModel::class.java.getDeclaredField("libraryScan").apply { isAccessible = true }
                f.drain("failed passive read settled") { scan.get(model) == null }
                assertNull(model.playback.value.error)
                f.app.libraryGates += readPage
            }
            val selectionEpoch = f.field("selectionEpoch")
            fun startRead(): Job {
                val scope = model.viewModelScope.coroutineContext.job
                val before = scope.children.toSet()
                model.play(0, model.library.value.rows)
                val task = scope.children.single { it !in before }
                f.drain("owned Library metadata read entered TLS before START_CONTEXT", advanceOwner = false) { readPage.entered.count == 0L }
                assertEquals(selectionEpoch, f.field("selectionEpoch"))
                assertEquals(original, f.player.currentMediaItem?.mediaId)
                return task
            }
            var read = if (newerRead) null else startRead()
            val cue = CueReturn(f, 1500L)
            cue.use {
                cue.entered()
                if (newerRead) read = startRead()
                assertFalse(checkNotNull(read).isCompleted)
                f.hw.acknowledgeHeldSeek()
            }
            f.drain("positive cue settles before releasing Library response") { cue.reply.isDone }
            assertEquals(SessionResult.RESULT_SUCCESS, cue.reply.get().resultCode)
            assertEquals(original, f.player.currentMediaItem?.mediaId)
            assertEquals(1500L, f.player.currentPosition)
            assertFalse(checkNotNull(read).isCompleted)
            like.release.countDown()
            f.drain("service acknowledged the exact Like row while the context request stays held") {
                f.graph.library.likeView(f.scope, TrackId(1))?.track?.liked == false
            }
            assertFalse(checkNotNull(read).isCompleted)
            readPage.release.countDown()
            f.drain("Library paging continuation completed") { checkNotNull(read).isCompleted }
            val interleaving = listOf(LibraryWirePage(query, 0)) +
                List(if (cold) 2 else 1) { LibraryWirePage(query, 0, 100) } + LibraryWirePage("", 120)
            if (newerRead) {
                val remainder = (100 until f.app.libraryFixtureRows step 100).map { LibraryWirePage(query, it, 100) }
                assertEquals("late cue retired a newer Library metadata read", interleaving + remainder,
                    f.app.libraryPages.drop(pagesBefore))
                f.drain("newer Library START_CONTEXT installs its complete metadata") { f.player.mediaItemCount == f.app.libraryFixtureRows }
                assertEquals("Library 0", f.player.currentMediaItem?.mediaMetadata?.title)
                f.drain("newer Library START_CONTEXT is playing") { f.player.isPlaying && f.player.currentMediaItem?.mediaId != original }
            } else {
                assertEquals(interleaving, f.app.libraryPages.drop(pagesBefore))
                assertEquals(original, f.player.currentMediaItem?.mediaId)
                assertEquals(1, f.player.mediaItemCount)
                assertFalse(f.player.playWhenReady)
            }
        } finally { like.release.countDown(); readPage.release.countDown(); models.clear() }
    }

    @Test fun backwardCueAcrossUnpublishedNativeEndResumesThePlayingAssignment() =
        backwardCueNearEnd(rendererEnds = true, pause = false)

    @Test fun backwardCueAcrossUnpublishedNativeEndDoesNotOverrulePause() =
        backwardCueNearEnd(rendererEnds = true, pause = true)

    @Test fun backwardCueWhileRendererKeepsPlayingDoesNotReplayPlay() =
        backwardCueNearEnd(rendererEnds = false, pause = false)

    private fun backwardCueNearEnd(rendererEnds: Boolean, pause: Boolean) = Fixture(playAlong = true).use { f ->
        f.hw.publishNaturalEnd = true
        f.prepareOrdinary()
        f.player.play()
        f.drain("playing source with clock before the renderer ends") {
            f.player.isPlaying && f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null }
        }
        f.hw.cursor(0, 5_900L)
        f.drain("Main saw the pre-end playing sample") { f.player.isPlaying && f.player.currentPosition == 5_900L }
        val occurrence = f.player.currentMediaItem?.mediaId
        val generation = f.hw.identity(0)
        val plays = f.hw.played.size
        val cue = CueReturn(f, 1_500L)
        val sequence = cue.use {
            val seq = cue.entered()
            var oldEnd: NativeNaturalEndReceipt? = null
            if (rendererEnds) {
                // The old audio block ends before consuming the queued Seek. Its
                // only publication to Main will be part of the ready Seek sample.
                f.hw.cursor(0, 6_000L)
                f.hw.eof(0)
                oldEnd = checkNotNull(NativeCallbackSnapshot.parse(f.hw.state(1)).deck.naturalEnd)
                assertFalse(f.hw.isPlaying(0))
                assertTrue(f.player.isPlaying)
                assertEquals(Player.STATE_READY, f.player.playbackState)
            }
            if (pause) {
                f.projection.pause()
                f.drain("newer Pause admitted ahead of the cue return", advanceOwner = false) { !f.player.playWhenReady }
            }
            f.hw.acknowledgeHeldSeek()
            assertEquals(seq, f.hw.appliedSeek(0))
            oldEnd?.let { end ->
                val raw = f.hw.state(1)
                val after = NativeCallbackSnapshot.parse(raw).deck
                assertNull("a saved natural end must not be relabeled as the new seek traversal", after.naturalEnd)
                assertEquals(end.traversalRevision, JSONObject(raw).getJSONArray("decks").getJSONObject(0).getLong("naturalEndTraversalRevision"))
                assertNotEquals(end.traversalRevision, after.traversalRevision)
                assertEquals(1L, after.eofCount)
            }
            seq
        }
        f.drain("ready receipt published for the exact backward cue") { cue.reply.isDone && f.player.currentPosition == 1_500L }
        f.settled()
        assertEquals(generation, f.hw.identity(0))
        assertEquals(occurrence, f.player.currentMediaItem?.mediaId)
        assertEquals(sequence, f.hw.appliedSeek(0))
        assertEquals(1, f.hw.transport.count { it.operation == 3 })
        assertTrue("old renderer EOF must not complete the rewound traversal", f.completed.isEmpty())
        if (pause) {
            assertEquals(SessionError.ERROR_UNKNOWN, cue.reply.get().resultCode)
            assertTrue(cue.reply.get().extras.getBoolean(PLAY_ALONG_SEEK_ADMITTED))
            assertFalse(f.player.playWhenReady)
            assertFalse(f.hw.isPlaying(0))
            assertEquals(plays, f.hw.played.size)
        } else {
            assertEquals(SessionResult.RESULT_SUCCESS, cue.reply.get().resultCode)
            assertTrue(f.player.playWhenReady)
            assertEquals("only a stopped renderer needs Play on the exact backward cue receipt", plays + if (rendererEnds) 1 else 0, f.hw.played.size)
            assertTrue(f.hw.isPlaying(0))
            if (rendererEnds) {
                f.hw.cursor(0, 6_000L)
                f.hw.eof(0)
                val end = checkNotNull(NativeCallbackSnapshot.parse(f.hw.state(1)).deck.naturalEnd)
                assertEquals(NativeNaturalEndReceipt(2, generation, generation, f.hw.traversal(0)), end)
                f.drain("the next traversal really ends once") { f.completed == listOf(occurrence) }
            }
        }
    }

    @Test fun cueAndSameAckNaturalEndAdvanceQueueAndJournalWithoutReplayingOldDeck() =
        naturalEndInSeekAck(playAlong = true)

    @Test fun ordinarySeekAndSameAckNaturalEndAdvanceQueueAndJournalWithoutReplayingOldDeck() =
        naturalEndInSeekAck(playAlong = false)

    @Test fun ordinarySeekHandoffReplyDoesNotOutlivePauseOnTheSuccessor() =
        naturalEndInSeekAck(playAlong = false, laterIntent = LaterIntent.Pause)

    @Test fun ordinarySeekHandoffReplyDoesNotOutliveSeekOnTheSuccessor() =
        naturalEndInSeekAck(playAlong = false, laterIntent = LaterIntent.Seek)

    @Test fun ordinarySeekAtNaturalEndCanAcknowledgeBeforeItsAutomaticRepeat() =
        naturalEndInSeekAck(playAlong = false, hasSuccessor = false, repeatOne = true)

    private enum class LaterIntent { Pause, Seek }

    @Test fun cueAndSameAckNaturalEndDoesNotReplayTheFinalItem() =
        naturalEndInSeekAck(playAlong = true, hasSuccessor = false)

    @Test fun cueAndSameAckNaturalEndSurvivesAnEarlierSampleWithoutTheStructuralReceipt() =
        naturalEndInSeekAck(playAlong = true, splitStructuralReceipt = true)

    @Test fun ordinaryEndpointEofOnAckAdvancesWithSuccess() = naturalEndInSeekAck(playAlong = false, endpoint = true)
    @Test fun ordinaryEndpointEofBeforeAckAdvancesOnlyOnAck() = naturalEndInSeekAck(playAlong = false, endpoint = true, splitStructuralReceipt = true)
    @Test fun cueEndpointEofOnAckAdvancesWithSuccess() = naturalEndInSeekAck(playAlong = true, endpoint = true)
    @Test fun cueEndpointEofBeforeAckAdvancesOnlyOnAck() = naturalEndInSeekAck(playAlong = true, endpoint = true, splitStructuralReceipt = true)
    @Test fun ordinaryEndpointReplyDoesNotOutlivePause() = naturalEndInSeekAck(playAlong = false, endpoint = true, laterIntent = LaterIntent.Pause)
    @Test fun ordinaryEndpointReplyDoesNotOutliveSeek() = naturalEndInSeekAck(playAlong = false, endpoint = true, laterIntent = LaterIntent.Seek)

    @Test fun oldEndpointCountCannotClaimTheNextEndpointAck() = staleEndpointEof(publishBeforeAck = false)
    @Test fun mismatchedEndpointReceiptCannotSettleOrAdvance() = staleEndpointEof(publishBeforeAck = true)

    private fun staleEndpointEof(publishBeforeAck: Boolean) = Fixture(playAlong = true).use { f ->
        f.hw.publishNaturalEnd = true
        val rows = listOf(Track(TrackId(1), "Outgoing", "Fixture", durationMs = 6000),
            Track(TrackId(2), "Successor", "Fixture", durationMs = 6000))
        f.graph.rememberTracks(rows)
        f.projection.playContext(rows, 0)
        f.drain("ordinary queue and clock ready") { f.player.isPlaying && f.projection.state.value.clockAuthority != null && f.projection.state.value.playAlongSource != null }
        val original = f.player.currentMediaItem!!.mediaId
        val oldSeek = f.hw.appliedSeek(0)
        val command = CueReturn(f, 6_000L, playAlong = false)
        val sequence = command.use {
            val seq = command.entered()
            assertNotEquals(oldSeek, seq)
            // The old block stopped before the new seek consumed. The new
            // seek reaches the endpoint while stopped and adds no EOF count.
            f.hw.cursor(0, 6_000L)
            f.hw.eof(0, natural = false)
            if (!publishBeforeAck) f.hw.acknowledgeHeldSeek()
            seq
        }
        if (publishBeforeAck) {
            val polls = f.hw.polls
            f.drain("old stopped endpoint with a mismatched receipt reached Main") {
                val sample = NativeCallbackSnapshot.parse(f.player.nativeDiagnostics()).deck
                f.hw.polls >= polls + 3 && sample.ready && sample.eofCount == 1L && sample.appliedSeekSequence == oldSeek
            }
            assertFalse(command.reply.isDone)
            assertTrue(f.completed.isEmpty())
            f.hw.acknowledgeHeldSeek()
        }
        assertEquals(sequence, f.hw.appliedSeek(0))
        f.drain("endpoint command settled on its exact cursor ACK") { command.reply.isDone }
        f.settled()
        assertTrue("old generic EOF cannot advance on a newer exact endpoint ACK", f.completed.isEmpty())
        assertEquals(original, f.player.currentMediaItem?.mediaId)
        assertEquals(6_000L, f.player.currentPosition)
        assertEquals(SessionResult.RESULT_SUCCESS, command.reply.get().resultCode)
    }

    private fun naturalEndInSeekAck(playAlong: Boolean, hasSuccessor: Boolean = true, splitStructuralReceipt: Boolean = false,
        laterIntent: LaterIntent? = null, repeatOne: Boolean = false, endpoint: Boolean = false) = Fixture(playAlong = true).use { f ->
        val duration = 700_000L
        f.hw.ordinaryDuration = duration
        val repo = f.graph.phoneAudio
        repo.start()
        f.drain("listening store ready") { repo.current(f.graph.session.version()) }
        val rows = buildList {
            add(Track(TrackId(1), "Outgoing", "Fixture", durationMs = duration))
            if (hasSuccessor) add(Track(TrackId(2), "Successor", "Fixture", durationMs = duration))
        }
        f.graph.rememberTracks(rows)
        f.projection.playContext(rows, 0)
        f.drain("outgoing deck playing without crossfade") { f.player.isPlaying && f.projection.state.value.let {
            it.durationMs == duration && it.playAlongSource != null && it.clockAuthority != null
        } }
        if (repeatOne) f.player.repeatMode = Player.REPEAT_MODE_ONE
        fun history() = runBlocking { repo.journal { store, access -> store.snapshot(access)?.history?.singleOrNull {
            (it.key as? HistoryKey.Server)?.id == ServerAudioId(1)
        } } }
        f.hw.cursor(0, 12_000L)
        f.drain("old traversal durably qualified before seeking") { history()?.bookmark?.positionMs == 12_000L }
        val occurrence = f.player.currentMediaItem!!.mediaId
        val identity = f.hw.identity(0)
        val revision = f.hw.traversal(0)
        val oldPlays = f.hw.transport.count { it.operation == 1 && it.identity == identity }
        assertEquals(0, f.hw.fadeArms)
        val seek = CueReturn(f, if (endpoint) duration else duration - 10, playAlong = playAlong)
        // Admit a newer native intent synchronously on the transition notification,
        // after exact ACK and handoff but before the ordinary waiter resumes.
        val laterAdmission = CompletableFuture<Triple<Boolean, Long, Long>>()
        val transition = object : Player.Listener {
            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                if (laterIntent == null || laterAdmission.isDone || mediaItem?.mediaMetadata?.title != "Successor") return
                val outstanding = !seek.reply.isDone
                val revision = f.revision
                when (laterIntent) {
                    LaterIntent.Pause -> f.player.pause()
                    LaterIntent.Seek -> f.player.seekTo(500L)
                }
                laterAdmission.complete(Triple(outstanding, revision, f.revision))
            }
        }
        if (laterIntent != null) f.player.addListener(transition)
        val serial = repo.javaClass.getDeclaredField("serial").apply { isAccessible = true }.get(repo) as Mutex
        val queueOwner = f.field("sourceQueueIncarnation")
        var serviceSelection: Any? = null
        var journalHeld = false
        try {
            seek.use {
                val sequence = seek.entered()
                serviceSelection = f.field("selectionEpoch")
                f.hw.acknowledgeHeldSeek()
                f.hw.holdSeek = false
                assertTrue("seek preserves playing intent on the renderer", f.hw.isPlaying(0))
                f.hw.cursor(0, duration)
                f.hw.eof(0, natural = !endpoint)
                val raw = f.hw.state(1)
                val sample = NativeCallbackSnapshot.parse(raw).deck
                assertEquals(sequence, sample.appliedSeekSequence)
                assertEquals(if (endpoint) null else NativeNaturalEndReceipt(1, identity, identity, revision + 1), sample.naturalEnd)
                assertEquals(1L, sample.eofCount)
                if (endpoint) assertEquals(sequence, JSONObject(raw).getJSONArray("decks").getJSONObject(0).getLong("endpointEofSeekSequence"))
                assertEquals(duration, sample.positionMs)
                assertFalse(sample.playing)
                assertEquals(12_000L, history()?.bookmark?.positionMs)
                assertTrue(f.completed.isEmpty())
                f.hw.withholdAppliedSeek = splitStructuralReceipt
                // Queue settlement and natural retirement must happen before
                // journal IO sees either the seek ACK or its own terminal sample.
                runBlocking { withTimeout(8_000) { serial.lock() } }
                journalHeld = true
            }
            if (splitStructuralReceipt) {
                val before = f.hw.polls
                // JNI samples the structural frontier before capturing the deck.
                // A ready terminal cursor can therefore precede its own Seek ACK.
                f.drain("ready EOF reached Main before the structural receipt") {
                    val early = NativeCallbackSnapshot.parse(f.player.nativeDiagnostics()).deck
                    f.hw.polls >= before + 3 && early.ready && early.eofCount == 1L && early.traversalRevision == revision + 1 &&
                        early.appliedSeekSequence == 0L && (early.naturalEnd == null) == endpoint
                }
                assertFalse(seek.reply.isDone)
                assertTrue(f.completed.isEmpty())
                assertEquals(occurrence, f.player.currentMediaItem?.mediaId)
                f.hw.withholdAppliedSeek = false
            }
            f.drain("exact ready seek/EOF sample reached the real Player") { seek.reply.isDone }
            assertEquals("acknowledging a seek must not consume its own natural EOF", listOf(occurrence), f.completed)
            if (hasSuccessor) assertEquals("Successor", f.player.currentMediaItem?.mediaMetadata?.title)
            if (laterIntent != null) {
                val (outstanding, before, after) = laterAdmission.getNow(null) ?: error("successor intent did not enter")
                assertTrue("new intent must win before the old wire reply", outstanding)
                assertTrue("new intent must advance native transport", after > before)
                assertEquals(queueOwner, f.field("sourceQueueIncarnation"))
                assertEquals("the native transport, not service cancellation, must refuse the old reply", serviceSelection, f.field("selectionEpoch"))
                assertEquals(SessionError.ERROR_INVALID_STATE, seek.reply.get().resultCode)
            }
        } finally {
            f.player.removeListener(transition)
            f.hw.withholdAppliedSeek = false
            if (journalHeld) serial.unlock()
        }
        // A newer explicit transport action can also revoke the held journal's intent.
        if (laterIntent == null)
            f.drain("only a tagged natural EOF clears the journal bookmark") {
                history()?.let { it.bookmark?.positionMs == if (endpoint) duration else null } == true
            }
        if (hasSuccessor) {
            f.drain("actual successor honors the latest intent") {
                f.player.currentMediaItem?.mediaMetadata?.title == "Successor" && when (laterIntent) {
                    LaterIntent.Pause -> f.player.playbackState == Player.STATE_READY && !f.player.playWhenReady && !f.player.isPlaying
                    LaterIntent.Seek -> f.player.isPlaying && f.player.currentPosition == 500L
                    null -> f.player.isPlaying
                }
            }
            assertNotEquals(identity, f.hw.identity(0))
        } else if (repeatOne) {
            f.drain("automatic repeat applies its own seek before playback") {
                f.hw.traversal(0) == revision + 2 && f.player.currentPosition == 0L && f.player.isPlaying
            }
            assertEquals(identity, f.hw.identity(0))
        } else {
            f.settled()
            assertEquals(Player.STATE_ENDED, f.player.playbackState)
            assertEquals(identity, f.hw.identity(0)) // no retirement fence to hide a stray Play
            assertFalse(f.hw.isPlaying(0))
        }
        assertEquals(listOf(occurrence), f.completed)
        val plays = f.hw.transport.filter { it.operation == 1 && it.identity == identity }
        assertEquals("no Play before leaving or rewinding the ended assignment", oldPlays + if (repeatOne) 1 else 0, plays.size)
        if (repeatOne) assertEquals(0L, plays.last().position)
        assertEquals(if (repeatOne) 2 else 1, f.hw.transport.count { it.operation == 3 && it.identity == identity })
        if (laterIntent == null) assertEquals(if (repeatOne) 2 else 1, f.hw.transport.count { it.operation == 3 })
        if (laterIntent == null)
            assertEquals("the wire ACK survives its own natural handoff", SessionResult.RESULT_SUCCESS, seek.reply.get().resultCode)
    }

    @Test fun pauseBeforeCueReturnStillReconcilesExactJournalAndResumedNaturalEnd() = Fixture(playAlong = true).use { f ->
        f.hw.ordinaryDuration = 700_000L
        val repo = f.graph.phoneAudio
        repo.start()
        f.drain("real listening store admitted") { repo.current(f.graph.session.version()) }
        f.prepareOrdinary()
        f.player.play()
        f.drain("playing long assignment and clock admitted") {
            f.player.isPlaying && f.projection.state.value.let { it.durationMs == 700_000L && it.playAlongSource != null && it.clockAuthority != null }
        }
        fun bookmark() = runBlocking { repo.journal { store, access -> store.snapshot(access)?.history?.singleOrNull {
            (it.key as? HistoryKey.Server)?.id == ServerAudioId(1)
        }?.bookmark?.positionMs } }
        f.hw.cursor(0, 12_000L)
        f.drain("real old-traversal bookmark written") { bookmark() == 12_000L }
        val occurrence = f.player.currentMediaItem?.mediaId
        val generation = f.hw.identity(0)
        val traversal = f.hw.traversal(0)
        val plays = f.hw.played.size
        val pausedAt = 90_000L
        val cue = CueReturn(f, pausedAt)
        val sequence = cue.use {
            val seq = cue.entered()
            f.projection.pause()
            f.drain("real controller Pause admitted while Seek result is held", advanceOwner = false) { !f.player.playWhenReady }
            assertTrue(f.hw.isPlaying(0))
            assertEquals(traversal, f.hw.traversal(0))
            seq
        }
        f.drain("Pause applies on the same deck before Seek's renderer receipt") { !f.hw.isPlaying(0) && f.hw.heldSeekSamples.isNotEmpty() }
        assertEquals(12_000L, bookmark())
        assertEquals(plays, f.hw.played.size)
        f.hw.acknowledgeHeldSeek()
        f.drain("the held native Seek applies without replaying Pause") { f.player.currentPosition == pausedAt && !f.player.isPlaying }
        assertEquals(sequence, f.hw.appliedSeek(0))
        assertEquals(generation, f.hw.identity(0))
        assertEquals(occurrence, f.player.currentMediaItem?.mediaId)
        assertFalse(f.player.playWhenReady)
        assertEquals(plays, f.hw.played.size)
        // Renderer polls do not drain the journal's serialized IO.
        f.drain("paused cue bookmark committed before Resume") { bookmark() == pausedAt }
        f.settled()
        assertEquals("Pause discarded the admitted cue's durable traversal acknowledgement", pausedAt, bookmark())
        f.drain("superseded cue presentation settles") { cue.reply.isDone }
        assertEquals(SessionError.ERROR_UNKNOWN, cue.reply.get().resultCode)
        assertTrue(cue.reply.get().extras.getBoolean(PLAY_ALONG_SEEK_ADMITTED))

        f.projection.toggle()
        f.drain("explicit Resume plays the same assignment exactly once") { f.hw.played.size == plays + 1 && f.player.isPlaying }
        f.hw.cursor(0, 96_000L)
        f.drain("resumed traversal writes its own position") { bookmark() == 96_000L }
        f.hw.cursor(0, 700_000L)
        f.hw.eof(0)
        f.drain("new traversal's qualified natural EOF clears its bookmark") { f.completed == listOf(occurrence) && bookmark() == null }
        assertEquals(generation, f.hw.identity(0))
        assertEquals(sequence, f.hw.appliedSeek(0))
        assertEquals(1, f.hw.transport.count { it.operation == 3 })
        assertEquals(plays + 1, f.hw.played.size)
    }

    @Test fun resumeAfterPauseWaitsForIrreversibleCueToApply() = Fixture(playAlong = true).use { f ->
        f.prepareOrdinary()
        f.player.play()
        f.drain("playing source with clock") {
            f.player.isPlaying && f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null }
        }
        val plays = f.hw.played.size
        val generation = f.hw.identity(0)
        val cue = CueReturn(f, 1500L)
        val sequence = cue.use {
            val seq = cue.entered()
            f.projection.pause()
            f.drain("Pause admitted before admitted cue can return", advanceOwner = false) { !f.player.playWhenReady }
            seq
        }
        f.drain("native Pause settles with cue renderer receipt still withheld") { !f.hw.isPlaying(0) && cue.reply.isDone }
        val attempts = f.hw.recoveryOutcomes.size
        f.projection.toggle()
        f.drain("new Resume reached the owner before current cue ready") { f.player.playWhenReady && f.hw.recoveryOutcomes.size > attempts }
        f.settled()
        assertEquals("Resume reached native Play ahead of the held cue receipt", plays, f.hw.played.size)
        assertFalse(f.hw.isPlaying(0))
        f.hw.acknowledgeHeldSeek()
        f.drain("matching Seek receipt permits exactly the latest Resume") {
            f.hw.played.size == plays + 1 && f.player.isPlaying && f.player.currentPosition == 1500L
        }
        assertEquals(sequence, f.hw.appliedSeek(0))
        assertEquals(generation, f.hw.identity(0))
        assertEquals(1, f.hw.transport.count { it.operation == 3 })
    }

    @Test fun heldCueReturnCannotClaimSupersedingOrdinarySeekReceipt() = Fixture(playAlong = true).use { f ->
        f.prepareOrdinary()
        f.drain("ordinary paused source with clock") { f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null } }
        val before = f.projection.state.value
        val generation = f.hw.identity(0)
        val revision = f.revision
        var ordinary: Boolean? = null
        val cue = CueReturn(f, 1500L)
        val oldSequence = cue.use {
            val sequence = cue.entered()
            f.projection.seekClock(before, PlayerClockMode.Song, 1600L, { true }) { ordinary = it }
            f.drain("new ordinary seek claimed transport before old Cue return", advanceOwner = false) { f.revision > revision }
            f.hw.acknowledgeHeldSeek() // subsequent ordinary Seek remains held on its own sequence
            sequence
        }
        f.drain("newer seek admitted while snapshots still describe the old cue") {
            f.hw.transport.count { it.operation == 3 } == 2 && f.hw.heldSeekSamples.size >= 3
        }
        assertEquals(oldSequence, f.hw.appliedSeek(0))
        assertNull(ordinary)
        f.hw.acknowledgeHeldSeek()
        f.drain("only exact newer Seek settles the ordinary request") { ordinary != null && cue.reply.isDone }
        assertEquals(true, ordinary)
        assertEquals(SessionError.ERROR_UNKNOWN, cue.reply.get().resultCode)
        assertEquals(1600L, f.player.currentPosition)
        assertEquals(generation, f.hw.identity(0))
        assertNotEquals(oldSequence, f.hw.appliedSeek(0))
        assertTrue(f.hw.played.isEmpty())
    }

    @Test fun heldCueReturnCannotReconcileAcrossReplacementAssignment() = Fixture(playAlong = true).use { f ->
        f.prepareOrdinary()
        f.drain("ordinary paused source with clock") { f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null } }
        val original = f.player.currentMediaItem?.mediaId
        val oldGeneration = f.hw.identity(0)
        val replacement = Track(TrackId(2), "Replacement assignment", "Fixture", durationMs = 6000)
        f.graph.rememberTracks(listOf(replacement))
        val cue = CueReturn(f, 1500L)
        val oldSequence = cue.use {
            val sequence = cue.entered()
            f.controller.setMediaItem(MediaItem.Builder().setMediaId("2").build(), 700L)
            f.controller.prepare()
            f.drain("replacement selected while old seek receipt is held", advanceOwner = false) { f.player.currentMediaItem?.mediaId != original }
            assertEquals(oldGeneration, f.hw.identity(0))
            f.hw.acknowledgeHeldSeek()
            sequence
        }
        f.drain("replacement decoder ready at its own cursor") { f.player.playbackState == Player.STATE_READY && f.hw.identity(0) != oldGeneration && cue.reply.isDone }
        assertEquals(SessionError.ERROR_UNKNOWN, cue.reply.get().resultCode)
        assertEquals(replacement.title, f.player.currentMediaItem?.mediaMetadata?.title)
        assertEquals(700L, f.player.currentPosition)
        assertNotEquals(oldSequence, f.hw.appliedSeek(0))
        assertEquals(1, f.hw.transport.count { it.operation == 3 })
        assertTrue(f.hw.played.isEmpty())
    }

    @Test fun stalePlayAlongSeekCannotCancelPreMidpointOverlapButOrdinarySeekCan() = Fixture(playAlong = true).use { f ->
        val preferences = f.graph.crossfadePreferences
        preferences.load() // This fixture does not start AppGraph's background preference loaders.
        assertTrue(preferences.setSeconds(checkNotNull(preferences.capture()), 2) { true })
        val rows = listOf(Track(TrackId(1), "Outgoing", "Fixture", durationMs = 6000), Track(TrackId(2), "Incoming", "Fixture", durationMs = 6000))
        f.graph.rememberTracks(rows)
        f.projection.playContext(rows, 0)
        f.drain("outgoing playing with armed successor") {
            f.player.isPlaying && f.hw.fadeArms == 1 && f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null }
        }
        f.hw.cursor(0, 4_400)
        f.drain("outgoing near the overlap") { f.player.currentPosition == 4_400L && f.projection.state.value.positionMs >= 4_400 }
        val before = f.projection.state.value
        val source = checkNotNull(before.playAlongSource)
        val authority = checkNotNull(before.clockAuthority)
        val successor = f.hw.identity(1).also { assertNotEquals(0L, it) }
        val transport = f.revision
        fun request(clock: PlaybackClockAuthority): Bundle = Bundle().apply {
            putString("clockSeek", Json.encodeToString(ClockSeek(clock, PlayerClockMode.Song, 1_500, ClockDestination(source.occurrence, 1_500))))
        }
        val command = SessionCommand(PLAY_ALONG_SEEK, Bundle.EMPTY)
        assertTrue(f.controller.isSessionCommandAvailable(command))
        val capturedCue = request(authority).apply { putString(PLAY_ALONG_SOURCE, Json.encodeToString(source)) }

        f.hw.startPreMidpointOverlap()
        f.drain("native overlap retires Play Along, without selecting incoming") {
            f.player.selectedPlayAlongSource() == null && f.projection.state.value.playAlongSource == null && f.player.currentPosition == 4_500L
        }
        assertEquals(source.occurrence, f.player.currentMediaItem?.mediaId)
        assertEquals(authority, f.projection.state.value.clockAuthority)
        assertEquals(authority.owner.revision, f.field("clockRevision"))
        val stale = f.controller.sendCustomCommand(command, capturedCue)
        f.drain("stale Play Along response") { stale.isDone }
        assertEquals(SessionError.ERROR_INVALID_STATE, stale.get().resultCode)
        assertEquals(transport, f.revision)
        assertEquals(0, f.hw.fadeCancels)
        assertEquals(successor, f.hw.identity(1))
        assertTrue(f.hw.isPlaying(1))
        assertTrue(f.hw.transport.none { it.operation == 3 })

        val ordinary = f.controller.sendCustomCommand(SessionCommand(CLOCK_SEEK, Bundle.EMPTY), request(authority))
        f.drain("ordinary seek acknowledges and the same overlap drains") { ordinary.isDone && f.hw.fadeCancels == 1 }
        assertEquals(SessionResult.RESULT_SUCCESS, ordinary.get().resultCode)
        assertEquals(1, f.hw.transport.count { it.operation == 3 })
        assertEquals(1_500L, f.player.currentPosition)
        assertTrue(f.player.playWhenReady)
        f.drain("same outgoing assignment has a new Play Along boundary and current clock") {
            f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority?.owner?.revision == f.field("clockRevision") }
        }
        val fresh = checkNotNull(f.projection.state.value.playAlongSource)
        assertNotEquals(source.boundary, fresh.boundary)
        assertEquals(source.copy(boundary = fresh.boundary), fresh)
        val replay = f.controller.sendCustomCommand(command, request(checkNotNull(f.projection.state.value.clockAuthority)).apply {
            putString(PLAY_ALONG_SOURCE, Json.encodeToString(source))
        })
        f.drain("retired boundary rejected despite a current song clock and same assignment") { replay.isDone }
        assertEquals(SessionError.ERROR_INVALID_STATE, replay.get().resultCode)
        assertEquals(1, f.hw.transport.count { it.operation == 3 })
    }

    @Test fun freshPlayAlongSeekPreservesPausedIntentAndWaitsForNativeAcknowledgement() = Fixture(playAlong = true).use { f ->
        f.prepareOrdinary()
        f.drain("paused song with Play Along owner and clock") {
            f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null && it.durationMs == 6_000L }
        }
        val captured = f.projection.state.value
        val owner = checkNotNull(PlayAlongOwner.capture(f.scope, captured))
        val command = SessionCommand(PLAY_ALONG_SEEK, Bundle.EMPTY)
        for (badSource in listOf(null, "{}")) {
            val malformed = f.controller.sendCustomCommand(command, Bundle().apply {
                putString("clockSeek", Json.encodeToString(ClockSeek(checkNotNull(captured.clockAuthority), PlayerClockMode.Song, 2_300, ClockDestination(owner.source.occurrence, 2_300))))
                badSource?.let { putString(PLAY_ALONG_SOURCE, it) }
            })
            f.drain("missing or malformed Play Along owner rejected") { malformed.isDone }
            assertEquals(SessionError.ERROR_INVALID_STATE, malformed.get().resultCode)
        }
        assertTrue(f.hw.transport.none { it.operation == 3 })
        f.hw.holdSeek = true
        var confirmed: Boolean? = null
        f.projection.seekPlayAlongClock(owner, captured, PlayerClockMode.Song, 2_300, { true }) { confirmed = it }
        f.drain("seek entered native while real cursor receipt is held") { f.hw.heldSeekSamples.isNotEmpty() }
        assertEquals(0L, f.hw.heldSeekSamples.last().position)
        assertNull(confirmed)
        assertFalse(f.player.playWhenReady)
        f.hw.acknowledgeHeldSeek()
        f.drain("matching native cursor receipt delivered through the controller") { confirmed != null }
        assertEquals(true, confirmed)
        assertEquals(2_300L, f.player.currentPosition)
        assertEquals(1, f.hw.transport.count { it.operation == 3 })
        assertEquals(owner.source, f.player.selectedPlayAlongSource())
        assertFalse(f.player.playWhenReady)
        assertTrue(f.hw.played.isEmpty())
    }

    @Test fun playAlongSeekCannotAcknowledgeNearbyPreSeekSample() = Fixture(playAlong = true).use { f ->
        f.prepareOrdinary()
        f.drain("ordinary native load entered") { f.hw.identity(0) != 0L }
        f.hw.cursor(0, 2_100)
        f.drain("ready paused prior cursor") {
            f.player.currentPosition == 2_100L && f.projection.state.value.let { it.playAlongSource != null && it.clockAuthority != null }
        }
        val captured = f.projection.state.value
        val owner = checkNotNull(PlayAlongOwner.capture(f.scope, captured))
        val oldTraversal = f.hw.traversal(0)
        f.hw.holdSeek = true
        var confirmed: Boolean? = null
        f.projection.seekPlayAlongClock(owner, captured, PlayerClockMode.Song, 2_300, { true }) { confirmed = it }
        f.drain("old traversal sampled repeatedly after seek admission") { f.hw.heldSeekSamples.size >= 3 }
        assertTrue(f.hw.heldSeekSamples.all { it.position == 2_100L && it.traversal == oldTraversal })
        assertNull("sample within 250ms is not the applied seek", confirmed)
        assertFalse(f.player.playWhenReady)
        val samplesBeforeRetime = f.hw.heldSeekSamples.size
        f.hw.retime(0)
        f.drain("unrelated new traversal sampled during held seek") { f.hw.heldSeekSamples.size >= samplesBeforeRetime + 3 }
        assertEquals(oldTraversal + 1, f.hw.heldSeekSamples.last().traversal)
        assertNull("new traversal is not necessarily the requested seek", confirmed)
        f.hw.acknowledgeHeldSeek()
        f.drain("exact applied seek observed") { confirmed != null }
        assertEquals(true, confirmed)
        assertEquals(2_300L, f.player.currentPosition)
        assertEquals(1, f.hw.transport.count { it.operation == 3 })
        assertTrue(f.hw.played.isEmpty())
    }

    @Test fun ordinaryClockSeekCanUseTheStoppedAssignmentsExactLoaderSeek() = Fixture(playAlong = true).use { f ->
        f.prepareOrdinary()
        f.drain("prepared ordinary selection") { f.player.playbackState == Player.STATE_READY }
        f.player.stop()
        f.drain("stopped assignment drained") { f.hw.identity(0) == 0L && f.player.playbackState == Player.STATE_IDLE }
        val captured = f.projection.state.value
        val authority = checkNotNull(captured.clockAuthority)
        val target = ClockDestination(checkNotNull(captured.selectedOccurrence), 200L)
        f.hw.holdOrdinaryReady = true
        val reply = f.controller.sendCustomCommand(SessionCommand(CLOCK_SEEK, Bundle.EMPTY), Bundle().apply {
            putString("clockSeek", Json.encodeToString(ClockSeek(authority, PlayerClockMode.Song, target.positionMs, target)))
        })
        f.drain("second loader admitted the exact requested cursor but is not ready") { f.hw.ordinaryLoads.size == 2 }
        assertEquals(target.positionMs, f.hw.ordinaryLoads.last())
        assertFalse(reply.isDone)
        f.hw.holdOrdinaryReady = false
        f.drain("applied loader seek observed") { reply.isDone }
        assertEquals(SessionResult.RESULT_SUCCESS, reply.get().resultCode)
        assertEquals(target.positionMs, f.player.currentPosition)
        assertTrue(f.hw.transport.none { it.operation == 3 }) // no extra live Seek
        assertFalse(f.player.playWhenReady)
        assertTrue(f.hw.played.isEmpty())
    }

    @Test fun removedOccurrenceCannotReturnAfterAnotherPreview() = replayAfterEdit(QueueEdit.RemoveOther, 777)
    @Test fun movedOccurrenceKeepsNewIndexAndExactZeroAfterAnotherPreview() = replayAfterEdit(QueueEdit.Move, 0)
    @Test fun anotherPreviewWithoutEditKeepsTheSameParkedOccurrence() = replayAfterEdit(QueueEdit.None, 0)
    @Test fun removingSelectedOccurrenceRetiresItsLateCursor() = replayAfterEdit(QueueEdit.RemoveSelected, 777)

    private enum class QueueEdit { RemoveOther, Move, None, RemoveSelected }

    private fun replayAfterEdit(edit: QueueEdit, lateCursor: Long) {
        Fixture().use { f ->
            val (x, y) = f.ordinary()
            val initialLoads = f.hw.acceptedLoads.toList()
            assertEquals(listOf(y.mediaId), initialLoads.map { it.occurrence })
            val (rows, selectedIndex) = when (edit) {
                QueueEdit.RemoveOther -> listOf(y) to 0
                QueueEdit.Move -> listOf(y, x) to 0
                QueueEdit.RemoveSelected -> listOf(x) to 0
                QueueEdit.None -> listOf(x, y) to 1
            }
            val expectedIds = rows.map { it.mediaId }
            val selected = rows[selectedIndex]
            val cursor = if (edit == QueueEdit.RemoveSelected) 0L else lateCursor
            fun ids(player: Player) = (0 until player.mediaItemCount).map { player.getMediaItemAt(it).mediaId }
            fun agrees() = listOf(f.player, f.controller).all {
                ids(it) == expectedIds && it.currentMediaItemIndex == selectedIndex && it.currentMediaItem?.mediaId == selected.mediaId
            } && f.projection.state.value.let { it.queue.map { row -> row.occurrenceId } == expectedIds && it.selectedOccurrence == selected.mediaId }

            f.hw.holdPause = true
            val a = f.preview("A")
            f.drain("A installed with ordinary Pause held") { f.hw.pauseRequests > 0 && f.controller.mediaMetadata.title == "A" }
            f.controller.stop()
            f.drain("Stop admitted and ordinary published") {
                ids(f.player) == listOf(x.mediaId, y.mediaId) && ids(f.controller) == ids(f.player) && !f.player.playWhenReady
            }
            when (edit) {
                QueueEdit.RemoveOther -> f.projection.remove(x.mediaId)
                QueueEdit.Move -> f.projection.moveTo(y.mediaId, 0)
                QueueEdit.RemoveSelected -> f.projection.remove(y.mediaId)
                QueueEdit.None -> Unit
            }
            f.drain("ordinary edit applied at the service and acknowledged by the controller/projection", predicate = ::agrees)
            @Suppress("UNCHECKED_CAST")
            val grants = f.field("grants") as Map<String, MediaGrant>
            val removed = when (edit) { QueueEdit.RemoveOther -> x; QueueEdit.RemoveSelected -> y; else -> null }
            val removedUri = removed?.localConfiguration?.uri?.toString()
            removedUri?.let { assertFalse("removed URI must be pruned before B", grants.containsKey(it)) }
            assertEquals("Pause still held at the entry cursor after edit", if (edit == QueueEdit.RemoveSelected) 0L else 321L, f.player.currentPosition)
            assertNotEquals(0L, f.hw.identity(0))
            assertEquals(initialLoads, f.hw.acceptedLoads.toList())
            f.hw.applyHeldPause(lateCursor)
            f.drain("late Pause published only to its surviving occurrence and all decks drained") {
                a.isCompleted && f.hw.empty() && f.player.currentPosition == cursor && f.controller.currentPosition == cursor &&
                    f.projection.state.value.positionMs == cursor
            }
            assertTrue(agrees())

            // Read service-owned durable state separately from fake decoder receipts.
            val savedFile = if (edit == QueueEdit.None) null else {
                fun snapshots() = f.graph.directory.listFiles().orEmpty().filter { it.name.startsWith("queue-") && it.name.endsWith(".json") }
                f.drain("admitted edit persisted") {
                    snapshots().any {
                        QueueSnapshotStore(it).read(f.graph.endpoint.identity, f.scope.accountId) { true }?.let { snapshot ->
                            snapshot.items.map { row -> row.occurrence } == expectedIds && snapshot.selected == selectedIndex && snapshot.position == cursor
                        } == true
                    }
                }
                snapshots().single()
            }
            val saved = savedFile?.readBytes()
            println("before B: edit=$edit ids=${ids(f.player)} index=${f.player.currentMediaItemIndex} cursor=${f.player.currentPosition} removedGrant=${removedUri?.let(grants::containsKey)}")
            assertTrue(f.await(f.preview("B")))
            f.drain("B actually playing") { f.player.isPlaying && f.controller.mediaMetadata.title == "B" }
            f.controller.stop()
            f.drain("B stopped and retired") { f.hw.empty() && f.player.parkedQueue == null && f.projection.state.value.source == PlaybackSource.Queue }
            val restored = ids(f.player)
            val restoredIndex = f.player.currentMediaItemIndex
            val exactRestore = agrees()
            assertEquals(cursor, f.player.currentPosition)
            assertFalse(f.player.playWhenReady)
            assertEquals(initialLoads, f.hw.acceptedLoads.toList())
            assertTrue(f.completed.isEmpty())
            if (saved != null) assertArrayEquals("preview must not rewrite the admitted edit", saved, savedFile.readBytes())
            f.controller.prepare(); f.controller.play()
            f.drain("explicit replay accepted or refused") { f.player.isPlaying || f.player.playerError != null }
            val loads = f.hw.acceptedLoads.drop(initialLoads.size)
            println("after B: ids=$restored index=$restoredIndex cursor=$cursor; explicit replay=$loads error=${f.player.playerError?.message}")
            assertTrue("B must restore $expectedIds at index $selectedIndex, got $restored at $restoredIndex; replay error=${f.player.playerError?.message}", exactRestore)
            assertEquals(listOf(ProjectionPreviewHardware.OrdinaryLoad(selected.mediaId, cursor)), loads)
            assertNull(f.player.playerError)
            assertTrue(f.player.isPlaying)
        }
    }

    private class Station(private val f: Fixture, private val pageSize: Int = 5) {
        val titles = listOf("First", "Second", "Third", "Fourth")
        val ids = titles.indices.map { "ca123456-1234-1234-1234-12345678901$it" }
        val sources = titles.indices.map { "ce123456-1234-1234-1234-12345678901$it" }
        val streamed = CopyOnWriteArrayList<Int>()
        val checked = CopyOnWriteArrayList<Int>()
        val ranked = CopyOnWriteArrayList<JSONObject>()
        val revoked = ConcurrentHashMap.newKeySet<Int>()
        var beforeCheck: (Int) -> Unit = {}
        var audio: (Int) -> MockResponse = { catalogAudio(ids[it], sources[it]).build() }
        fun entry(i: Int) = ENTRY.replace(SONG, ids[i]).replace(COPY, sources[i]).replace("Beacon", titles[i])
        init {
            f.hw.publishNaturalEnd = true
            f.hw.previewExtent = 4608L
            f.app.catalogReply = { request ->
                check(request.headers["Authorization"] == "Bearer a")
                when (request.url.pathSegments.last()) {
                    "recommendations" -> {
                        val body = JSONObject(request.body!!.utf8()); ranked += body
                        val excluded = body.optJSONArray("excludeMbids")?.toString().orEmpty()
                        val suggestions = ids.indices.filterNot { ids[it] in excluded }.take(pageSize)
                        check(request.url.encodedPath == "/api/v1/radio/recommendations" && body.getString("sources") == "catalog")
                        check(body.getString("mode") == "playlist" && body.getInt("limit") == 5)
                        val rows = suggestions.joinToString(",") { """{"reason":"same_artist","recording":${entry(it)}}""" }
                        MockResponse.Builder().addHeader("Content-Type", "application/json").addHeader("Cache-Control", "private, no-store")
                            .body("""{"algorithmVersion":"context-radio-v3","recommendations":[$rows]}""").build()
                    }
                    "stream" -> {
                        val i = ids.indexOf(request.url.pathSegments.dropLast(1).last())
                        check(request.method == "GET" && request.url.queryParameter("sourceId") == sources[i])
                        streamed += i; audio(i)
                    }
                    "sources" -> {
                        val i = ids.indexOf(request.url.pathSegments.dropLast(1).last())
                        check(request.method == "GET" && request.url.query == null)
                        checked += i; beforeCheck(i)
                        catalogJSON(catalogSources(if (i in revoked) "" else SOURCE.replace(COPY, sources[i]), entry(i)))
                    }
                    else -> error("Unexpected catalog operation")
                }
            }
        }
        fun start() = f.jobs.async(start = CoroutineStart.UNDISPATCHED) {
            f.projection.startCatalog(f.scope, CatalogPlay.Radio(CatalogSeed.Song(RecordingMbid(SONG)))) { true }
        }
        fun staged(index: Int) {
            f.drain("playing $index with next staged") {
                f.projection.state.value.let { it.isPlaying && it.title == "${titles[index]} · Live" && it.queue.isEmpty() } &&
                    f.hw.previewOpened.size == 2 && f.hw.identity(2) > 0 && f.hw.identity(3) > 0 && f.hw.previewLoads.size >= index + 2
            }
        }
    }

    private fun contextReply(rows: String) = MockResponse.Builder().addHeader("Content-Type", "application/json")
        .addHeader("Cache-Control", "private, no-store")
        .body("""{"algorithmVersion":"context-radio-v3","recommendations":[$rows]}""").build()

    private fun ownedRank(id: Int) = """{"track":{"id":$id,"title":"Rank $id","durationMs":6000},"reason":"your_taste"}"""

    @Test fun contextualReenabledStreamContinuesAtEnd() = reenableStream(skip = false)
    @Test fun contextualReenabledStreamContinuesOnNext() = reenableStream(skip = true)

    private fun reenableStream(skip: Boolean) = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply((0..1).joinToString(",") { """{"reason":"new_release","recording":${station.entry(it)}}""" }) }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        f.finishSong()
        f.drain("mixed stream") { f.hw.isPlaying(2) && f.player.isPlaying }
        val first = requireNotNull(f.graph.catalogNow.value)
        val release = CountDownLatch(1)
        station.beforeCheck = { check(release.await(10, TimeUnit.SECONDS)) }
        val listening = requireNotNull(f.graph.catalogListening)
        try {
            listening.skip(first)
            f.drain("old skip held in validation") { 1 in station.checked }
            f.chooseEnd(EndOfQueue.Off)
            f.drain("Off accepted") { f.graph.catalogNow.value?.exhausted == true }
            val owner = f.graph.listeningPreferences
            val capture = checkNotNull(owner.capture())
            f.await(f.jobs.async {
                owner.duringModeChange {
                    assertTrue(withContext(Dispatchers.IO) { owner.setMode(capture, EndOfQueue.ContextRadio) { true } })
                    yield() // The service may collect the new preference before this write window closes.
                }
            })
        } finally { release.countDown() }
        f.drain("old opening drained") { f.pendingPreview() == null && !f.graph.listeningPreferences.modeChangeInProgress }
        f.settled()
        val resumed = requireNotNull(f.graph.catalogNow.value)
        assertEquals(first.occurrence, resumed.occurrence)
        assertSame(first.automaticPage, resumed.automaticPage)
        assertTrue(f.hw.isPlaying(2) && !f.hw.isPlaying(3))
        listening.skip(first) // Retained UI closure must not regain authority.
        assertSame(resumed, f.graph.catalogNow.value)
        if (skip) {
            assertFalse(resumed.exhausted || resumed.advancing)
            listening.skip(resumed)
        } else f.hw.eof(2)
        f.drain("new validation starts next stream") { f.hw.isPlaying(3) && f.graph.catalogNow.value?.song?.mbid == station.ids[1] }
        assertEquals(listOf(0, 1, 1), station.checked.toList())
        assertEquals(queue, f.player.parkedQueue!!.items)
    }

    @Test fun contextualReenableCannotRecaptureANewerLibrarySelection() = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(28)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        f.finishSong()
        f.drain("mixed stream") { f.hw.isPlaying(2) && f.player.isPlaying }
        f.chooseEnd(EndOfQueue.Off)
        f.drain("Off accepted") { f.graph.catalogNow.value?.exhausted == true }
        val newer = f.graph.contextStarts.captureRead()
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.settled()
        f.hw.eof(2)
        f.drain("retired selection returns paused") { f.player.parkedQueue == null }
        assertTrue(newer())
        assertFalse(f.player.playWhenReady)
        assertEquals(queue, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
    }

    @Test fun contextualOffThenManualWinsOnNext() = manualAfterOff(skip = true)
    @Test fun contextualOffThenManualWinsAtEnd() = manualAfterOff(skip = false)

    private fun manualAfterOff(skip: Boolean) = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(28)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val original = f.libraryQueue()
        f.finishSong()
        f.drain("mixed stream") { f.hw.isPlaying(2) && f.player.isPlaying }
        f.chooseEnd(EndOfQueue.Off)
        f.drain("Off before any manual choice") { f.graph.catalogNow.value?.exhausted == true }
        val disabled = requireNotNull(f.graph.catalogNow.value)
        f.projection.enqueue(Track(TrackId(11), "Opening"), next = false)
        f.projection.enqueue(Track(TrackId(23), "Later"), next = true)
        f.drain("both accepted after Off") { f.player.parkedQueue?.items?.size == original.size + 2 }
        val queue = f.player.parkedQueue!!.items
        val manual = queue.drop(original.size)
        assertEquals(listOf(23L, 11L), manual.map { it.mediaMetadata.extras!!.getLong("trackId") })
        val stream = requireNotNull(f.graph.catalogNow.value)
        assertEquals(disabled.occurrence, stream.occurrence)
        assertFalse(stream.exhausted || stream.advancing)
        assertEquals(manual.map { it.mediaId }, stream.parked!!.value.requests.map { it.occurrenceId })
        assertTrue(f.hw.isPlaying(2) && f.player.isPlaying)
        assertTrue(f.projection.state.value.queue.isEmpty())
        if (skip) f.graph.catalogListening!!.skip(stream) else f.hw.eof(2)
        for (item in manual) {
            // Selection may publish in BUFFERING before the outgoing preview slot has drained.
            f.drain("manual ${item.mediaId}") {
                f.player.currentMediaItem?.mediaId == item.mediaId && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
            }
            f.finishSong()
        }
        f.drain("Off still stops") { f.player.playbackState == Player.STATE_ENDED }
        f.settled()
        assertEquals(queue, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        assertEquals(listOf(0), station.checked.toList())
    }

    @Test fun contextualOffKeepsQueuedManualNextButStopsAfterIt() = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(28)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val original = f.libraryQueue()
        f.finishSong()
        f.drain("mixed stream") { f.hw.isPlaying(2) && f.player.isPlaying }
        f.projection.enqueue(Track(TrackId(11), "Opening"), next = true)
        f.drain("manual received") { f.player.parkedQueue?.items?.size == original.size + 1 }
        val picked = f.player.parkedQueue!!.items.last()
        f.chooseEnd(EndOfQueue.Off)
        f.settled()
        val stream = requireNotNull(f.graph.catalogNow.value)
        assertFalse(stream.exhausted || stream.advancing)
        f.graph.catalogListening!!.skip(stream)
        f.drain("manual despite Off") { f.player.currentMediaItem?.mediaId == picked.mediaId && f.hw.isPlaying(0) && f.player.isPlaying }
        f.finishSong()
        f.drain("stopped after manual") { f.player.playbackState == Player.STATE_ENDED }
        f.settled()
        assertEquals(original + picked, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
    }

    @Test fun contextualResumeAfterPausedSuccessorSettlesUsesFreshAuthority() = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply((0..1).joinToString(",") { """{"reason":"new_release","recording":${station.entry(it)}}""" }) }
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.libraryQueue(); f.finishSong()
        f.drain("first stream") { f.hw.isPlaying(2) && f.player.isPlaying }
        val parent = (f.field("jobs") as CoroutineScope).coroutineContext.job
        val before = parent.children.toSet()
        val release = CountDownLatch(1)
        station.beforeCheck = { check(release.await(10, TimeUnit.SECONDS)) }
        try {
            f.hw.eof(2)
            f.drain("second stream held") { f.player.awaitingCatalog && 1 in station.checked }
            f.controller.pause()
            f.drain("pause accepted") { !f.player.playWhenReady }
        } finally { release.countDown() }
        f.drain("paused request drained") { f.pendingPreview() == null && parent.children.none { it !in before } }
        assertFalse(f.hw.isPlaying(3))
        f.controller.play()
        f.drain("fresh handoff") { f.hw.isPlaying(3) && !f.player.awaitingCatalog }
        assertEquals(listOf(0, 1, 1), station.streamed.toList())
    }

    private enum class DuringSkip { End, Pause, Seek, Disable }
    @Test fun contextualSkipJoinsNaturalEnd() = duringSkip(DuringSkip.End)
    @Test fun contextualSkipYieldsToPause() = duringSkip(DuringSkip.Pause)
    @Test fun contextualSkipYieldsToSeek() = duringSkip(DuringSkip.Seek)
    @Test fun contextualSkipYieldsToOptOut() = duringSkip(DuringSkip.Disable)

    private fun duringSkip(action: DuringSkip) = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},{"reason":"new_release","recording":${station.entry(1)}}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        f.finishSong()
        f.drain("first stream before $action") { f.hw.isPlaying(2) && f.player.isPlaying }
        val first = requireNotNull(f.graph.catalogNow.value)
        val release = CountDownLatch(1)
        station.beforeCheck = { check(release.await(10, TimeUnit.SECONDS)) }
        try {
            f.graph.catalogListening!!.skip(first)
            f.drain("next stream held") { 1 in station.checked }
            when (action) {
                DuringSkip.End -> { f.hw.eof(2); f.drain("end joins skip") { f.player.awaitingCatalog } }
                DuringSkip.Pause -> { f.controller.pause(); f.drain("paused") { !f.player.playWhenReady } }
                DuringSkip.Seek -> f.player.seekTo(500L)
                DuringSkip.Disable -> f.chooseEnd(EndOfQueue.Off)
            }
        } finally { release.countDown() }
        if (action == DuringSkip.End) {
            f.drain("one successor") { f.hw.isPlaying(3) && !f.player.awaitingCatalog }
        } else {
            f.drain("$action cancels Next") { f.pendingPreview() == null && f.graph.catalogNow.value?.advancing == false }
            f.settled()
            assertEquals(first.occurrence, f.graph.catalogNow.value?.occurrence)
            assertFalse(f.hw.isPlaying(3))
        }
        assertEquals(listOf(0, 1), station.streamed.toList())
        assertEquals(queue.size, f.player.parkedQueue!!.items.size)
    }

    @Test fun contextualManualDuringStreamWinsAtNaturalEnd() = manualDuringStream(skip = false)
    @Test fun contextualManualDuringStreamWinsOnNext() = manualDuringStream(skip = true)

    private fun manualDuringStream(skip: Boolean) = Fixture().use { f ->
        val station = Station(f)
        val requests = CopyOnWriteArrayList<String>()
        f.app.radioReply = { request ->
            requests += request.body!!.utf8()
            contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(17)},${ownedRank(28)}""")
        }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val original = f.libraryQueue()
        f.finishSong()
        f.drain("automatic stream") { f.hw.isPlaying(2) && f.player.isPlaying && f.controller.currentMediaItem?.mediaId == f.graph.catalogNow.value?.occurrence }
        val stream = requireNotNull(f.graph.catalogNow.value)
        val add = Track(TrackId(17), "Add", durationMs = 6000)
        val next = Track(TrackId(31), "Next", durationMs = 6000)
        f.graph.rememberTracks(listOf(add, next))
        f.projection.enqueue(add, next = false)
        f.projection.enqueue(next, next = true)
        f.projection.enqueue(add, next = false)
        f.drain("service accepted all three parked occurrences") { f.player.parkedQueue?.items?.size == original.size + 3 }
        val parked = f.player.parkedQueue!!.items
        assertEquals(original, parked.take(original.size))
        val manual = parked.drop(original.size)
        assertEquals(listOf(31L, 17L, 17L), manual.map { it.mediaMetadata.extras!!.getLong("trackId") })
        assertTrue(manual.all { it.mediaMetadata.extras!!.getBoolean("manual") })
        assertEquals(3, manual.map { it.mediaId }.distinct().size)
        val visible = requireNotNull(stream.parked).value
        assertEquals(manual.map { it.mediaId }, visible.requests.map { it.occurrenceId })
        assertEquals(listOf(31L, 17L, 17L), visible.requests.map { it.trackId })
        assertTrue(TrackId(17) in visible.excluded && TrackId(28) !in visible.excluded)
        assertSame(stream, f.graph.catalogNow.value)
        assertTrue(f.hw.isPlaying(2) && f.player.isPlaying)
        if (skip) requireNotNull(f.graph.catalogListening).skip(stream) else f.hw.eof(2)
        manual.forEach { item ->
            f.drain("manual ${item.mediaId}") {
                f.player.currentMediaItem?.mediaId == item.mediaId && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
            }
            assertNull(f.graph.catalogNow.value)
            f.finishSong()
        }
        f.drain("remaining eligible rank") {
            f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 28L && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
        }
        assertEquals(parked, parked.indices.map(f.player::getMediaItemAt))
        assertEquals(parked.size + 1, f.player.mediaItemCount)
        assertEquals(1, requests.size)
        assertEquals(listOf(0), station.streamed.toList())
    }

    @Test fun contextualManualPreemptsHeldSkipWithoutConsumingStream() = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply((0..1).joinToString(",") { """{"reason":"new_release","recording":${station.entry(it)}}""" }) }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val original = f.libraryQueue()
        f.finishSong()
        f.drain("stream before skip") { f.hw.isPlaying(2) && f.player.isPlaying }
        val first = requireNotNull(f.graph.catalogNow.value)
        val release = CountDownLatch(1)
        station.beforeCheck = { check(release.await(10, TimeUnit.SECONDS)) }
        try {
            f.graph.catalogListening!!.skip(first)
            f.drain("next stream held") { 1 in station.checked }
            f.projection.enqueue(Track(TrackId(11), "Opening"), next = true)
            f.drain("manual accepted ahead of in-flight stream") { f.player.parkedQueue?.items?.size == original.size + 1 }
        } finally { release.countDown() }
        f.drain("skip retired") { f.pendingPreview() == null && f.graph.catalogNow.value?.advancing == false }
        assertEquals(first.occurrence, f.player.currentMediaItem?.mediaId)
        assertTrue(f.hw.isPlaying(2))
        f.hw.eof(2)
        f.drain("manual plays") { f.player.currentMediaItem?.mediaMetadata?.extras?.getBoolean("manual") == true && f.hw.isPlaying(0) }
        f.finishSong()
        f.drain("same unconsumed stream revalidated") { f.hw.isPlaying(2) && f.graph.catalogNow.value?.song?.mbid == station.ids[1] }
        assertEquals(listOf(0, 1, 1), station.checked.toList())
    }

    @Test fun streamsOnlyManualPreemptsHeldSkipWithoutConsumingStream() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val original = f.libraryQueue()
        f.finishSong(); station.staged(0)
        val first = requireNotNull(f.graph.catalogNow.value)
        val page = requireNotNull(first.automaticPage)
        val release = CountDownLatch(1)
        station.beforeCheck = { check(release.await(10, TimeUnit.SECONDS)) }
        try {
            f.graph.catalogListening!!.skip(first)
            f.drain("staged stream awaiting authorization") { 1 in station.checked }
            f.projection.enqueue(Track(TrackId(11), "Opening"), next = true)
            f.drain("Play next overrides staged song") { f.player.parkedQueue?.items?.size == original.size + 1 }
        } finally { release.countDown() }
        f.drain("staged stream retired") { f.pendingPreview() == null && f.graph.catalogNow.value?.advancing == false }
        assertEquals(listOf(11L), first.parked!!.value.requests.map { it.trackId })
        assertEquals(first.occurrence, f.player.currentMediaItem?.mediaId)
        assertTrue(f.hw.isPlaying(2))
        assertEquals(station.ids[1], (page.state.value.rows!!.first() as RadioPick.Stream).recording.mbid)
        f.hw.eof(2)
        f.drain("manual plays first") {
            f.player.currentMediaItem?.mediaMetadata?.extras?.getBoolean("manual") == true && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
        }
        f.finishSong(); station.staged(1)
        assertSame(page, f.graph.catalogNow.value?.automaticPage)
        assertEquals(1, station.ranked.size)
    }

    @Test fun pausedStreamKeepsItsPlaceWhenEnqueuing() = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(28)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val original = f.libraryQueue()
        f.finishSong()
        f.drain("mixed stream playing") { f.hw.isPlaying(2) && f.player.isPlaying }
        val first = requireNotNull(f.graph.catalogNow.value)
        f.controller.pause()
        f.drain("paused") { !f.player.playWhenReady && !f.hw.isPlaying(2) }
        f.projection.enqueue(Track(TrackId(11), "Opening"), next = false)
        f.drain("append acknowledged") { f.player.parkedQueue?.items?.size == original.size + 1 || f.player.parkedQueue == null }
        assertSame(first, f.graph.catalogNow.value)
        assertEquals(listOf(11L), first.parked!!.value.requests.map { it.trackId })
        assertFalse(f.player.playWhenReady)
        f.controller.play()
        f.drain("same stream resumed") { f.player.currentMediaItem?.mediaId == first.occurrence && f.hw.isPlaying(2) }
        f.hw.eof(2)
        f.drain("request plays") {
            f.player.currentMediaItem?.mediaMetadata?.extras?.getBoolean("manual") == true && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
        }
    }

    @Test fun streamsOnlyAcceptsManualAfterOffAndStopsAfterIt() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val original = f.libraryQueue()
        f.finishSong(); station.staged(0)
        f.turnOffDiscovery()
        f.projection.enqueue(Track(TrackId(11), "Opening"), next = false)
        f.drain("request after Off") { f.player.parkedQueue?.items?.size == original.size + 1 }
        val item = requireNotNull(f.graph.catalogNow.value)
        assertEquals(listOf(11L), item.parked!!.value.requests.map { it.trackId })
        assertFalse(item.exhausted || item.advancing)
        assertTrue(f.hw.isPlaying(2))
        f.graph.catalogListening!!.skip(item)
        f.drain("request plays instead of staged song") {
            f.player.currentMediaItem?.mediaMetadata?.extras?.getBoolean("manual") == true && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
        }
        f.finishSong()
        f.drain("no further Radio playback") { f.player.playbackState == Player.STATE_ENDED }
        f.settled()
        assertNull(f.graph.catalogNow.value)
        assertTrue(station.checked.isEmpty())
        assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
    }

    @Test fun mixedNextWaitsForRetiringStream() = mixedDuringRetirement()
    @Test fun mixedEndWaitsForRetiringStream() = mixedDuringRetirement(end = true)

    @Test fun mixedManualWinsDuringStreamRetirement() = mixedDuringRetirement(edit = Edit.Manual)
    @Test fun mixedPauseDuringStreamRetirement() = mixedDuringRetirement(edit = Edit.Pause)
    @Test fun mixedOffDuringStreamRetirement() = mixedDuringRetirement(edit = Edit.Off)
    @Test fun mixedExitDuringStreamRetirement() = mixedDuringRetirement(edit = Edit.Exit)
    @Test fun mixedSelectionDuringStreamRetirement() = mixedDuringRetirement(edit = Edit.Selection)

    private enum class Edit { Manual, Pause, Off, Exit, Selection }

    private fun mixedDuringRetirement(end: Boolean = false, edit: Edit? = null) = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val original = f.libraryQueue()
        f.finishSong(); station.staged(0)
        val listening = requireNotNull(f.graph.catalogListening)
        val first = requireNotNull(f.graph.catalogNow.value)
        val page = requireNotNull(first.automaticPage)
        val staged = requireNotNull(f.pendingPreview())
        val checking = CountDownLatch(1)
        val release = CountDownLatch(1)
        // Keep the loaded spare inside its client-side authorization even after socket cancellation.
        f.app.afterHeaders = { path ->
            if (path.endsWith("/sources")) {
                checking.countDown(); check(release.await(10, TimeUnit.SECONDS))
            }
        }
        fun ranks() = page.state.value.rows.orEmpty().map { (it as RadioRecommendation).track.id.value }
        var selection: (() -> Boolean)? = null
        val before = f.hw.played.toList()
        try {
            listening.skip(first)
            f.drain("staged decoder in source check") { checking.count == 0L }
            f.app.radioReply = { contextReply("${ownedRank(28)},${ownedRank(17)}") }
            f.chooseEnd(EndOfQueue.ContextRadio)
            f.drain("mixed source accepted") { page.state.value.sources == "all" }
            val mixed = requireNotNull(f.graph.catalogNow.value)
            assertSame(page, mixed.automaticPage)
            f.await(f.jobs.async { page.load(page.state.value, mixed.parked!!.value.excluded) { true } })
            assertEquals(listOf(28L, 17L), ranks())
            if (end) {
                f.hw.eof(2)
                f.drain("catalog end dispatched") { f.player.awaitingCatalog || f.player.parkedQueue == null }
            } else listening.skip(mixed)
            f.main.idle()
            assertSame(staged, f.pendingPreview())
            assertTrue(f.hw.identity(3) > 0)
            assertEquals(listOf(28L, 17L), ranks())
            assertEquals(first.occurrence, f.player.currentMediaItem?.mediaId)
            if (!end) assertTrue(f.hw.isPlaying(2))
            val pending = requireNotNull(f.graph.catalogNow.value)
            when (edit) {
                Edit.Manual -> {
                    f.projection.enqueue(Track(TrackId(11), "Opening"), next = true)
                    f.drain("manual preempted skip") { f.player.hasParkedNext() && f.graph.catalogNow.value?.advancing == false }
                    assertTrue(f.hw.isPlaying(2))
                    listening.skip(requireNotNull(f.graph.catalogNow.value))
                    f.drain("manual plays before drain") {
                        f.player.currentMediaItem?.mediaMetadata?.extras?.getBoolean("manual") == true &&
                            f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
                    }
                    f.finishSong()
                    f.drain("manual end during retirement") { f.player.playbackState == Player.STATE_ENDED }
                }
                Edit.Pause -> { f.controller.pause(); f.drain("paused") { !f.player.playWhenReady } }
                Edit.Off -> { f.chooseEnd(EndOfQueue.Off); f.drain("off") { f.graph.catalogNow.value?.exhausted == true } }
                Edit.Exit -> listening.exit(pending)
                Edit.Selection -> selection = f.graph.contextStarts.captureRead()
                null -> Unit
            }
        } finally { release.countDown() }
        f.drain("spare released") { f.pendingPreview() == null && f.hw.identity(3) == 0L }
        if (edit != null && edit != Edit.Manual) {
            f.drain("old skip finished") { f.graph.catalogNow.value?.advancing != true }
            f.settled()
            assertEquals(before, f.hw.played.toList())
            assertEquals(listOf(28L, 17L), ranks())
            if (edit == Edit.Exit) assertNull(f.player.parkedQueue)
            else assertEquals(first.occurrence, f.player.currentMediaItem?.mediaId)
            selection?.let { assertTrue(it()) }
            return@use
        }
        val expected = listOf(28L, 17L)
        expected.forEachIndexed { index, id ->
            if (index > 0) f.finishSong()
            f.drain("playing rank $id") {
                f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == id &&
                    f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
            }
        }
        f.settled()
        assertEquals(original, original.indices.map(f.player::getMediaItemAt))
        val order = if (edit == Edit.Manual) listOf(11L) + expected else expected
        assertEquals(order, (original.size until f.player.mediaItemCount).map {
            f.player.getMediaItemAt(it).mediaMetadata.extras!!.getLong("trackId")
        })
        assertEquals(order.size, f.hw.played.size - before.size)
        assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
    }

    @Test fun manualPreemptsOwnedPrepareAfterStreamSkip() = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(28)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.libraryQueue(); f.finishSong()
        f.drain("stream playing") { f.hw.isPlaying(2) && f.player.isPlaying }
        val stream = requireNotNull(f.graph.catalogNow.value)
        val page = requireNotNull(stream.automaticPage)
        val before = f.hw.played.toList()
        f.app.beforeOrdinary = { if (it == 28L) f.hw.holdOrdinaryReady = true }
        try {
            f.graph.catalogListening!!.skip(stream)
            f.drain("rank loaded but not ready") { f.hw.holdOrdinaryReady && f.hw.identity(0) > 0 }
            f.projection.enqueue(Track(TrackId(11), "Opening"), next = true)
            f.drain("manual accepted") { f.player.hasParkedNext() && f.graph.catalogNow.value?.advancing == false }
        } finally { f.app.beforeOrdinary = {}; f.hw.holdOrdinaryReady = false }
        f.drain("owned spare retired") { f.player.preparationSettled && f.hw.identity(0) == 0L }
        assertEquals(before, f.hw.played.toList())
        assertTrue(f.hw.isPlaying(2))
        assertEquals(stream.occurrence, f.player.currentMediaItem?.mediaId)
        assertEquals(28L, (page.state.value.rows!!.single() as RadioRecommendation).track.id.value)
        f.hw.eof(2)
        f.drain("manual plays") { f.player.currentMediaItem?.mediaMetadata?.extras?.getBoolean("manual") == true && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot()) }
        f.finishSong()
        f.drain("retained rank plays") { f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 28L && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot()) }
        assertEquals(2, f.hw.played.size - before.size)
    }

    @Test fun streamsOnlyOffThenQueueRadioUsesTheNewSourceChoice() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue(); f.finishSong(); station.staged(0)
        val first = requireNotNull(f.graph.catalogNow.value)
        f.turnOffDiscovery()
        val requests = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            requests += JSONObject(request.body!!.utf8())
            contextReply(ownedRank(28))
        }
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.drain("fresh Queue choice while current song continues") {
            f.graph.catalogNow.value?.let { it.occurrence == first.occurrence && !it.exhausted } == true
        }
        assertSame(first.automaticPage, f.graph.catalogNow.value?.automaticPage)
        assertTrue(f.hw.isPlaying(2))
        f.hw.eof(2)
        f.drain("new source choice admits a saved song") {
            f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 28L && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
        }
        assertEquals("all", requests.first().getString("sources"))
        assertTrue(station.checked.isEmpty())
    }

    @Test fun contextualLeaveKeepsManualAndParkedCursorPaused() = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(28)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val original = f.libraryQueue()
        f.drain("radio Next available") { f.projection.state.value.canNext }
        f.projection.next()
        f.drain("stream after Next") { f.hw.isPlaying(2) && f.player.isPlaying }
        val stream = requireNotNull(f.graph.catalogNow.value)
        val pick = Track(TrackId(11), "Opening")
        f.projection.enqueue(pick, next = false, localOnly = true)
        f.projection.enqueue(pick, next = false, expectedEpoch = f.scope.epoch + 1)
        f.projection.enqueue(pick, next = false)
        f.drain("only fresh Library pick accepted") { f.player.parkedQueue?.items?.size == original.size + 1 }
        val parked = f.player.parkedQueue!!
        f.graph.catalogListening!!.exit(stream)
        f.drain("paused original plus pick") { f.controller.mediaItemCount == parked.items.size && !f.controller.playWhenReady }
        assertEquals(parked.items, parked.items.indices.map(f.player::getMediaItemAt))
        assertEquals(original.last().mediaId, f.player.currentMediaItem?.mediaId)
        assertEquals(parked.position, f.player.currentPosition)
        assertFalse(f.player.playWhenReady)
    }

    @Test fun contextualSkipToStreamFollowsTheSameRankOnce() = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},{"reason":"new_release","recording":${station.entry(1)}},${ownedRank(17)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        f.finishSong()
        f.drain("first stream") { f.hw.isPlaying(2) && f.player.isPlaying }
        val first = requireNotNull(f.graph.catalogNow.value)
        assertTrue(first.radio)
        val service = requireNotNull(f.graph.catalogListening)
        service.skip(first); service.skip(first)
        f.drain("next stream") { f.hw.isPlaying(3) && f.player.isPlaying }
        f.settled()
        val second = requireNotNull(f.graph.catalogNow.value)
        assertTrue(second.radio)
        assertSame(first.automaticPage, second.automaticPage)
        assertEquals(listOf(0, 1), station.streamed.toList())
        assertEquals(queue.size, f.player.parkedQueue!!.items.size)
        service.skip(first)
        assertSame(second, f.graph.catalogNow.value)
        service.skip(second)
        f.drain("back to the saved rank") {
            f.player.isPlaying && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 17L && f.hw.isPlaying(f.ordinarySlot())
        }
        assertEquals(queue.size + 1, f.player.mediaItemCount)
        assertNull(f.graph.catalogNow.value)
        assertTrue(f.app.wirePaths.none { it.endsWith("/save") })
    }

    @Test fun contextualNewSelectionBeforeStreamEndPreemptsAutomaticOwnedRank() = Fixture().use { f ->
        val station = Station(f)
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(17)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        f.finishSong()
        f.drain("first stream") { f.hw.isPlaying(2) && f.player.isPlaying }
        val read = f.graph.contextStarts.captureRead()
        f.hw.eof(2)
        f.drain("stream ended") { f.player.parkedQueue == null }
        f.settled()
        assertTrue(read())
        assertEquals(queue.size, f.player.mediaItemCount)
        assertFalse(f.player.playWhenReady)
    }

    @Test fun contextualPauseDuringDecoderReadinessKeepsExactEndedQueue() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        f.app.radioReply = { contextReply("${ownedRank(28)},${ownedRank(17)}") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        f.app.beforeOrdinary = { if (it == 28L) f.hw.holdOrdinaryReady = true }
        try {
            f.finishSong()
            f.drain("spare loaded") { f.hw.identity(1) > 0 }
            f.controller.pause()
            f.drain("pause accepted") { !f.player.playWhenReady }
        } finally { f.hw.holdOrdinaryReady = false }
        f.drain("spare drained") { f.hw.identity(1) == 0L && f.player.preparationSettled }
        assertEquals(queue, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        assertFalse(f.player.playWhenReady)
        assertTrue(1 !in f.hw.played)
    }

    @Test fun contextualOffAtOwnedPublicationRevokesFirstPlay() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        f.app.radioReply = { contextReply(ownedRank(28)) }
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.libraryQueue()
        f.player.addListener(object : Player.Listener {
            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                if (mediaItem?.mediaMetadata?.extras?.getLong("trackId") == 28L) f.chooseEnd(EndOfQueue.Off)
            }
        })
        f.finishSong()
        f.drain("new selection published") { f.player.mediaItemCount == 3 }
        val retirement = f.playerField("tail") as Job
        f.drain("old slot drained") { retirement.isCompleted }
        f.settled()
        assertTrue(1 !in f.hw.played)
        assertFalse(f.player.playWhenReady)
    }

    @Test fun contextualUnavailableOwnedRankIsNeverPublished() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        f.app.radioReply = { contextReply("${ownedRank(28)},${ownedRank(17)}") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        f.app.beforeOrdinary = { check(it != 28L) }
        f.finishSong()
        f.drain("missing source settled") { f.player.playerError != null || f.player.isPlaying && f.player.mediaItemCount > queue.size }
        assertNull(f.player.playerError)
        assertEquals(17L, f.player.currentMediaItem!!.mediaMetadata.extras!!.getLong("trackId"))
        assertEquals(queue.size + 1, f.player.mediaItemCount)
    }

    @Test fun queueSwitchPreparesOwnedHeadAndNextSelectsItBeforeEnd() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val requests = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            requests += JSONObject(request.body!!.utf8())
            contextReply("${ownedRank(28)},${ownedRank(17)}")
        }
        f.chooseEnd(EndOfQueue.Off)
        val queue = f.libraryQueue()
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.drain("contextual standby before EOF") {
            f.hw.cursor(0, (f.player.currentPosition + 100).coerceAtMost(5000L))
            f.player.captureNaturalSuccessorOwner()?.let(f.player::preparedNaturalSuccessor)
                ?.item?.mediaMetadata?.extras?.getLong("trackId") == 28L
        }
        assertEquals("all", requests.single().getString("sources"))
        assertEquals(queue.size, f.player.mediaItemCount)
        assertTrue(f.hw.isPlaying(0))
        f.projection.next()
        f.drain("explicit Next without EOF") { f.player.isPlaying && f.player.mediaItemCount == 3 }
        assertTrue(f.completed.isEmpty())
        assertEquals(28L, f.player.currentMediaItem!!.mediaMetadata.extras!!.getLong("trackId"))
        assertEquals(1, requests.size)
    }

    @Test fun contextStreamHeadBlocksOwnedStandbyAndSkipReturnsToSamePage() = Fixture().use { f ->
        val station = Station(f)
        val requests = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            requests += JSONObject(request.body!!.utf8())
            contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(17)}""")
        }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        f.drain("stream page accepted before EOF") {
            f.hw.cursor(0, (f.player.currentPosition + 100).coerceAtMost(5000L))
            val page = f.graph.radios.queue(f.scope, queue.first().mediaId, null, emptyList())
            page?.state?.value?.rows?.size == 2 && f.projection.state.value.canNext
        }
        assertTrue(station.streamed.isEmpty())
        assertEquals(0L, f.hw.identity(1))
        f.projection.next()
        f.drain("explicit stream selected") { f.hw.isPlaying(2) && f.player.isPlaying }
        assertTrue(f.completed.isEmpty())
        assertEquals(listOf(0), station.checked.toList())
        assertFalse(f.player.parkedQueue!!.cursor.ended)
        f.graph.catalogListening!!.skip(checkNotNull(f.graph.catalogNow.value))
        f.drain("back to owned radio") { f.player.isPlaying && f.player.mediaItemCount == 3 }
        assertEquals(17L, f.player.currentMediaItem!!.mediaMetadata.extras!!.getLong("trackId"))
        assertEquals(queue, (0..1).map(f.player::getMediaItemAt))
        assertEquals(1, requests.size)
    }

    @Test fun manualAfterContextStandbyWinsAndRetainsTheUnconsumedHead() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val requests = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            requests += JSONObject(request.body!!.utf8())
            contextReply("${ownedRank(28)},${ownedRank(17)}")
        }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        fun ready() = f.drain("standby without consuming the page") {
            f.hw.cursor(f.ordinarySlot(), (f.player.currentPosition + 100).coerceAtMost(5000L))
            f.player.captureNaturalSuccessorOwner()?.let(f.player::preparedNaturalSuccessor)
                ?.item?.mediaMetadata?.extras?.getLong("trackId") == 28L
        }
        ready()
        val manual = Track(TrackId(31), "Manual", durationMs = 6000)
        f.graph.rememberTracks(listOf(manual))
        f.projection.enqueue(manual, next = true)
        f.drain("manual accepted") { f.player.mediaItemCount == 3 && f.controller.hasNextMediaItem() }
        f.projection.next()
        f.drain("manual first") { f.player.isPlaying && f.player.currentMediaItemIndex == 2 }
        assertEquals(31L, f.player.currentMediaItem!!.mediaMetadata.extras!!.getLong("trackId"))
        ready()
        assertEquals(1, requests.size)
        assertEquals(queue, (0..1).map(f.player::getMediaItemAt))
        f.chooseEnd(EndOfQueue.Off)
        f.drain("standby withdrawn") { f.player.preparationSettled && !f.projection.state.value.canNext }
        f.projection.next()
        f.finishSong()
        f.drain("off stays ended") { f.player.playbackState == Player.STATE_ENDED }
        f.settled()
        assertEquals(3, f.player.mediaItemCount)
        assertEquals(1, requests.size)
    }

    @Test fun queueNextDoesNotRequestRadioWhilePausedRepeatingOrInLegacyModes() = Fixture().use { f ->
        val requests = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request -> requests += JSONObject(request.body!!.utf8()); contextReply(ownedRank(28)) }
        f.chooseEnd(EndOfQueue.Off)
        val queue = f.libraryQueue()
        fun refused() {
            f.projection.next()
            f.settled()
            assertFalse(f.projection.state.value.canNext)
            assertEquals(queue.last().mediaId, f.player.currentMediaItem?.mediaId)
            assertTrue(requests.isEmpty())
        }
        refused()
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        refused()
        f.controller.repeatMode = Player.REPEAT_MODE_ONE
        f.drain("repeat admitted") { f.player.repeatMode == Player.REPEAT_MODE_ONE }
        f.chooseEnd(EndOfQueue.ContextRadio)
        refused()
        f.controller.pause()
        f.controller.repeatMode = Player.REPEAT_MODE_OFF
        f.drain("paused") { !f.player.playWhenReady && f.player.repeatMode == Player.REPEAT_MODE_OFF }
        refused()
        f.controller.play()
        f.drain("contextual Next enabled") { f.projection.state.value.canNext }
        f.projection.next()
        f.drain("fresh Next accepted") { f.player.mediaItemCount == 3 && f.player.isPlaying }
        assertTrue(f.completed.isEmpty())
        assertEquals(1, requests.size)
    }

    @Test fun pausedTailAuthorizationDrainsBeforeFreshEnd() = tailAuthorizationAcrossEnd(pause = true)
    @Test fun liveTailAuthorizationJoinsNaturalEnd() = tailAuthorizationAcrossEnd(pause = false)
    @Test fun pausedTailAuthorizationCannotRetakeSelectionDuringDrain() = tailAuthorizationAcrossEnd(pause = true, replace = true)
    @Test fun pausedTailOpenDrainsBeforeFreshEnd() = tailAuthorizationAcrossEnd(pause = true, opening = true)

    private fun tailAuthorizationAcrossEnd(pause: Boolean, replace: Boolean = false, opening: Boolean = false) = Fixture().use { f ->
        val station = Station(f)
        val checking = CountDownLatch(1)
        val release = CountDownLatch(1)
        // Hold the client inside the stream open or final sources call, not just the server.
        // Socket cancellation must not make the retiring preparation disappear early.
        f.app.afterHeaders = { path ->
            if (path.endsWith(if (opening) "/stream" else "/sources")) {
                checking.countDown(); check(release.await(10, TimeUnit.SECONDS))
            }
        }
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(28)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val original = f.libraryQueue()
        try {
            f.drain("Next enabled") { f.projection.state.value.canNext }
            f.projection.next()
            f.drain("held HTTP response") { checking.count == 0L && (opening || f.hw.previewOpened.contains(2)) }
            if (opening) assertTrue(f.hw.previewLoads.isEmpty())
            val preparation = requireNotNull(f.pendingPreview())
            if (pause) {
                f.controller.pause()
                f.drain("paused incumbent") { !f.player.playWhenReady && !f.hw.isPlaying(0) }
                f.controller.play()
                f.drain("resumed incumbent") { f.player.isPlaying && f.hw.isPlaying(0) }
            }
            f.finishSong()
            f.drain("natural end during authorization") { f.player.playbackState == Player.STATE_ENDED }
            assertSame(preparation, f.pendingPreview())
            assertEquals(pause, f.pendingInput().canceled)
            assertFalse(f.hw.isPlaying(2))
            if (replace) f.graph.contextStarts.captureRead()
        } finally { release.countDown() }
        if (replace) {
            f.drain("retired decoder released") { f.pendingPreview() == null && f.hw.identity(2) == 0L }
            f.settled()
            assertTrue(f.hw.previewLoads.single().source.awaitBytes(0) < 0)
            assertTrue(f.hw.played.none { it >= 2 })
            assertEquals(Player.STATE_ENDED, f.player.playbackState)
            assertEquals(original, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
            return@use
        }
        f.drain("validated stream after ordinary end") { f.hw.isPlaying(2) && f.player.isPlaying && f.pendingPreview() == null }
        f.settled()
        val expected = if (pause && !opening) listOf(0, 0) else listOf(0)
        assertEquals(if (pause) listOf(0, 0) else listOf(0), station.streamed.toList())
        assertEquals(expected, station.checked.toList())
        assertEquals(expected.size, f.hw.previewLoads.size)
        if (pause && !opening) assertTrue(f.hw.previewLoads.first().source.awaitBytes(0) < 0)
        assertEquals(f.hw.previewLoads.last().generation, f.hw.identity(2))
        assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
        assertEquals(listOf(original.last().mediaId), f.completed)
        assertEquals(original, f.player.parkedQueue!!.items)
        f.hw.eof(2)
        f.drain("next rank exactly once") { f.player.isPlaying && f.player.mediaItemCount == original.size + 1 && f.hw.identity(2) == 0L }
        assertEquals(28L, f.player.currentMediaItem!!.mediaMetadata.extras!!.getLong("trackId"))
        assertTrue(f.hw.previewLoads.last().source.awaitBytes(0) < 0)
    }

    @Test fun heldOrdinaryNextRetiredByPauseCannotSuppressResumedNaturalEnd() = ordinaryNextAcrossEnd(pause = true)
    @Test fun heldOrdinaryNextJoinsUninterruptedNaturalEnd() = ordinaryNextAcrossEnd(pause = false)

    private fun ordinaryNextAcrossEnd(pause: Boolean) = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val release = CountDownLatch(1)
        val requests = CopyOnWriteArrayList<String>()
        f.app.radioReply = { request ->
            requests += request.body!!.utf8()
            if (requests.size == 1) {
                check(release.await(10, TimeUnit.SECONDS))
                contextReply(ownedRank(17))
            } else contextReply(ownedRank(28))
        }
        f.chooseEnd(EndOfQueue.Off)
        val original = f.libraryQueue()
        f.chooseEnd(EndOfQueue.ContextRadio)
        try {
            f.drain("Next enabled") { f.projection.state.value.canNext }
            f.projection.next()
            f.drain("Next ranking held") { requests.size == 1 && !f.graph.catalogListening!!.contextTailEnabled() }
            if (pause) {
                f.controller.pause()
                f.drain("paused incumbent") { !f.player.playWhenReady && !f.hw.isPlaying(0) }
                f.controller.play()
                f.drain("resumed incumbent") { f.player.isPlaying && f.hw.isPlaying(0) }
            }
            assertEquals(original.last().mediaId, f.player.currentMediaItem?.mediaId)
            f.finishSong()
            f.drain("real end before releasing rank") { f.player.playbackState == Player.STATE_ENDED }
        } finally { release.countDown() }
        f.drain("one valid successor") { f.player.mediaItemCount == original.size + 1 && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot()) }
        f.settled()
        assertEquals(if (pause) 28L else 17L, f.player.currentMediaItem!!.mediaMetadata.extras!!.getLong("trackId"))
        assertEquals(if (pause) 2 else 1, requests.size)
        assertEquals(original, original.indices.map(f.player::getMediaItemAt))
        assertEquals(original.size + 1, f.player.mediaItemCount)
        assertEquals(listOf(original.last().mediaId), f.completed)
    }

    @Test fun heldOrdinaryNextCannotPassManualAdmission() = Fixture().use { f ->
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        f.app.radioReply = {
            entered.countDown()
            check(release.await(10, TimeUnit.SECONDS))
            contextReply(ownedRank(28))
        }
        f.chooseEnd(EndOfQueue.Off)
        val queue = f.libraryQueue()
        f.chooseEnd(EndOfQueue.ContextRadio)
        val manual = Track(TrackId(31), "Manual", durationMs = 6000)
        f.graph.rememberTracks(listOf(manual))
        try {
            f.drain("Next enabled") { f.projection.state.value.canNext }
            f.projection.next()
            f.drain("held request") { entered.count == 0L }
            f.projection.enqueue(manual, next = true)
            f.drain("manual admitted") { f.player.mediaItemCount == 3 && f.controller.hasNextMediaItem() }
        } finally { release.countDown() }
        f.drain("retired read settled") { f.graph.catalogListening!!.contextTailEnabled() }
        assertEquals(queue.last().mediaId, f.player.currentMediaItem?.mediaId)
        f.projection.next()
        f.drain("manual plays") { f.player.currentMediaItemIndex == 2 && f.player.isPlaying }
        assertEquals(31L, f.player.currentMediaItem!!.mediaMetadata.extras!!.getLong("trackId"))
        assertTrue(f.completed.isEmpty())
    }

    @Test fun playlistTailPrefetchSurvivesDismissalAndNaturalEndWithoutReranking() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val station = Station(f)
        val requests = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            requests += JSONObject(request.body!!.utf8())
            contextReply("""${ownedRank(28)},{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(17)}""")
        }
        val tracks = listOf(Track(TrackId(11), "First", durationMs = 6000))
        f.graph.rememberTracks(tracks)
        val detail = PlaylistDetail(PlaylistSummary(PlaylistId(41), PlaylistDraft("Private"), 1, 6000), tracks)
        val page = checkNotNull(f.graph.radios.playlist(f.scope, detail))
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.projection.playContext(tracks, 0, radioToken = page.token)
        f.drain("playlist playing") { f.player.isPlaying && f.hw.isPlaying(0) }
        f.drain("first owned rank ready") {
            f.hw.cursor(0, (f.player.currentPosition + 100).coerceAtMost(5000L))
            f.player.captureNaturalSuccessorOwner()?.let(f.player::preparedNaturalSuccessor)
                ?.item?.mediaMetadata?.extras?.getLong("trackId") == 28L
        }
        val accepted = page.state.value
        assertEquals(41L, requests.single().getLong("playlistId"))
        assertEquals(page.key.variation, requests.single().getInt("variation"))
        page.dismiss(accepted, accepted.rows!!.first())
        f.drain("dismissed standby drained") { f.hw.identity(1) == 0L }
        assertTrue(station.streamed.isEmpty())
        assertTrue(f.hw.isPlaying(0))
        f.finishSong()
        f.drain("first eligible stream after real end") { f.player.isPlaying && f.hw.isPlaying(2) }
        assertEquals(listOf(0), station.checked.toList())
        assertEquals(1, f.completed.size)
        assertEquals(1, requests.size)
        assertEquals(17L, (page.state.value.rows!!.single() as RadioRecommendation).track.id.value)
    }

    @Test fun savedOnlyMissingSourceRefillsUnderSameStandbyOwner() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val ranks = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            ranks += JSONObject(request.body!!.utf8())
            contextReply(ownedRank(if (ranks.size == 1) 28 else 17))
        }
        f.app.beforeOrdinary = { check(it != 28L) }
        f.chooseEnd(EndOfQueue.SimilarTrackRadio)
        val queue = f.libraryQueue()
        f.drain("second standby ready") {
            f.hw.cursor(0, (f.player.currentPosition + 100).coerceAtMost(5000L))
            f.player.captureNaturalSuccessorOwner()?.let(f.player::preparedNaturalSuccessor)?.item?.mediaMetadata?.extras?.getLong("trackId") == 17L
        }
        assertEquals(2, ranks.size)
        assertEquals(queue.size, f.player.mediaItemCount)
        assertTrue(ranks.all { it.getString("sources") == "library" })
        assertTrue(ranks.last().getJSONArray("excludeTrackIds").toString().contains("28"))
    }

    @Test fun savedOnlyMissingSourcesStopAfterThreePages() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val ranks = CopyOnWriteArrayList<JSONObject>()
        val attempts = CopyOnWriteArrayList<Long>()
        f.app.radioReply = { request ->
            ranks += JSONObject(request.body!!.utf8())
            contextReply(ownedRank(30 + ranks.size))
        }
        f.app.beforeOrdinary = { if (it > 30L) { attempts += it; error("missing source") } }
        f.chooseEnd(EndOfQueue.SimilarTrackRadio)
        val queue = f.libraryQueue()
        val driver = f.field("radio") as RadioTailDriver<*, *, *>
        f.drain("standby budget exhausted") {
            f.hw.cursor(0, (f.player.currentPosition + 100).coerceAtMost(5000L))
            attempts.size >= 3 && driver.privateGrantUri == null
        }
        f.settled()
        assertEquals(listOf(31L, 32L, 33L), attempts.toList())
        assertEquals(3, ranks.size)
        assertEquals(queue.size, f.player.mediaItemCount)
        assertTrue(f.player.isPlaying)
    }

    @Test fun contextualDismissWhileOpeningOwnedSongAdvancesWithinSamePage() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        f.app.radioReply = { contextReply("${ownedRank(28)},${ownedRank(17)}") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val track = Track(TrackId(11), "First", durationMs = 6000)
        f.graph.rememberTracks(listOf(track))
        val page = f.graph.radios.library(f.scope, track.id)
        f.projection.playContext(listOf(track), 0, radioToken = page.token)
        f.drain("playing") { f.player.isPlaying && f.hw.isPlaying(0) }
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        val attempts = CopyOnWriteArrayList<Long>()
        f.app.beforeOrdinary = {
            attempts += it
            if (it == 28L) { entered.countDown(); check(release.await(10, TimeUnit.SECONDS)) }
        }
        try {
            f.finishSong()
            f.drain("first recommendation held") { entered.count == 0L }
            val preview = page.state.value
            page.dismiss(preview, preview.rows!!.first())
        } finally { release.countDown() }
        f.drain("next visible recommendation accepted") {
            f.player.isPlaying && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 17L
        }
        assertEquals(listOf(28L, 17L), attempts.toList())
        assertEquals(2, f.player.mediaItemCount)
    }

    @Test fun streamsOnlyDismissWhileOpeningContinuesWithTheVisibleStream() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val track = Track(TrackId(11), "First", durationMs = 6000)
        f.graph.rememberTracks(listOf(track))
        val page = f.graph.radios.library(f.scope, track.id)
        f.projection.playContext(listOf(track), 0, radioToken = page.token)
        f.drain("playing") { f.player.isPlaying && f.hw.isPlaying(0) }
        f.hw.holdPreview = true
        try {
            f.finishSong()
            f.drain("first stream held") { f.hw.previewOpened.contains(2) }
            val snapshot = page.state.value
            page.dismiss(snapshot, snapshot.rows!!.first())
        } finally { f.hw.holdPreview = false }
        f.drain("second stream plays") { f.player.isPlaying && f.graph.catalogNow.value?.song?.mbid == station.ids[1] }
        assertEquals(1, station.ranked.size)
        assertSame(page, f.graph.catalogNow.value?.automaticPage)
    }

    @Test fun contextualOffDuringOwnedPreparationCannotPublishOrAdvance() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        f.app.radioReply = { contextReply("${ownedRank(28)},${ownedRank(17)}") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        val attempts = CopyOnWriteArrayList<Long>()
        f.app.beforeOrdinary = {
            attempts += it; entered.countDown(); check(release.await(10, TimeUnit.SECONDS))
        }
        try {
            f.finishSong()
            f.drain("owned source held") { entered.count == 0L }
            f.chooseEnd(EndOfQueue.Off)
        } finally { release.countDown() }
        f.settled()
        assertEquals(listOf(28L), attempts.toList())
        assertEquals(queue.size, f.player.mediaItemCount)
        assertFalse(f.player.isPlaying)
    }

    @Test fun contextualRevokedPageRefillsOnlyThreeTimes() = Fixture().use { f ->
        val station = Station(f)
        station.revoked.addAll(0..2)
        val ranks = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            val i = ranks.size
            ranks += JSONObject(request.body!!.utf8())
            contextReply("""{"reason":"new_release","recording":${station.entry(i)}}""")
        }
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.libraryQueue(); f.settleEnd()
        assertEquals(listOf(0, 1, 2), station.checked.toList())
        assertEquals(station.ids.take(2), List(2) { ranks.last().getJSONArray("excludeMbids").getString(it) })
        assertTrue(ranks.all { it.getString("sources") == "all" })
    }

    @Test fun contextualWindowSkipsFifteenQueuedRanksAtTheEnd() = longQueue(EndOfQueue.ContextRadio)
    @Test fun libraryWindowSkipsFifteenQueuedRanksBeforeStandby() = longQueue(EndOfQueue.SimilarTrackRadio)
    @Test fun contextualWindowUsesTheLastRefillForFortyQueuedRanks() = longQueue(EndOfQueue.ContextRadio, queued = 168)
    @Test fun contextualWindowStopsOnAnEmptyReplyAfterQueuedRanks() = longQueue(EndOfQueue.ContextRadio, end = WindowEnd.Empty)
    @Test fun unavailableLastRankDoesNotStartAnotherScan() = longQueue(EndOfQueue.ContextRadio, 168, WindowEnd.Unavailable)

    private enum class WindowEnd { Play, Empty, Unavailable }

    private fun longQueue(mode: EndOfQueue, queued: Int = 143, end: WindowEnd = WindowEnd.Play) = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val requests = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            val body = JSONObject(request.body!!.utf8())
            requests += body
            val ids = body.getJSONArray("excludeTrackIds")
            val seeds = body.getJSONArray("seedTrackIds")
            val excluded = List(ids.length(), ids::getInt).toSet() + List(seeds.length(), seeds::getInt)
            val last = if (end == WindowEnd.Empty) queued else queued + 1
            val rows = (1..last).filterNot { it in excluded }.drop(body.optInt("offset")).take(5)
            contextReply(rows.joinToString(",", transform = ::ownedRank))
        }
        f.chooseEnd(mode)
        val tracks = (1L..queued.toLong()).map { Track(TrackId(it), "Track $it", durationMs = 6000) }
        f.graph.rememberTracks(tracks)
        val page = f.graph.radios.library(f.scope, tracks.first().id)
        f.projection.playContext(tracks, tracks.lastIndex, radioToken = page.token)
        f.drain("last explicit track playing") { f.player.isPlaying && f.player.currentMediaItemIndex == tracks.lastIndex && f.hw.isPlaying(0) }
        if (end == WindowEnd.Unavailable) {
            val attempts = CopyOnWriteArrayList<Long>()
            f.app.beforeOrdinary = { attempts += it; error("missing source") }
            f.settleEnd()
            assertEquals(listOf(queued + 1L), attempts.toList())
            assertTrue(page.state.value.filtered)
            assertEquals(queued - 128 + 1, page.state.value.window?.offset)
            assertEquals(queued, f.player.mediaItemCount)
        } else if (end == WindowEnd.Empty) {
            f.settleEnd()
            val terminal = page.state.value
            assertFalse(terminal.failed || terminal.filtered)
            assertTrue(terminal.rows!!.isEmpty())
            assertSame(terminal, page.continuation())
        } else if (mode == EndOfQueue.ContextRadio) {
            f.finishSong()
            f.drain("first unqueued pick playing") {
                f.player.isPlaying && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == queued + 1L
            }
        } else {
            f.drain("first unqueued pick staged") {
                f.hw.cursor(0, (f.player.currentPosition + 100).coerceAtMost(5000L))
                f.player.captureNaturalSuccessorOwner()?.let(f.player::preparedNaturalSuccessor)
                    ?.item?.mediaMetadata?.extras?.getLong("trackId") == queued + 1L
            }
        }
        assertEquals((0..(queued - 128) step 5).toList(), requests.map { it.optInt("offset") })
        assertTrue(requests.all { it.getJSONArray("excludeTrackIds").length() == 128 })
        assertEquals(1, requests.map { it.getJSONArray("excludeTrackIds").toString() }.distinct().size)
        assertTrue(requests.all { it.getString("sources") == mode.radioSources })
    }

    @Test fun streamsOnlyMixWindowSkipsConsumedRecordingsAtNaturalEnd() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val track = Track(TrackId(11), "First", durationMs = 6000)
        f.graph.rememberTracks(listOf(track))
        val page = f.graph.radios.library(f.scope, track.id)
        val prior = (100..146).map { station.ids.first().dropLast(3) + it }
        val offsets = CopyOnWriteArrayList<Int>()
        f.app.radioReply = { request ->
            val body = JSONObject(request.body!!.utf8())
            val mix = body.getString("mode") == "mix"
            val excluded = body.optJSONArray("excludeMbids")?.toString().orEmpty()
            val offset = body.optInt("offset")
            if (mix) offsets += offset
            val ids = if (mix) prior + station.ids.first() else prior
            val bpm = if (mix) "\"bpm\":120," else ""
            contextReply(ids.filterNot { it in excluded }.drop(offset).take(5).joinToString(",") { id ->
                """{${bpm}"reason":"same_artist","recording":${station.entry(0).replace(station.ids.first(), id)}}"""
            })
        }
        page.restrict("catalog")
        f.await(f.jobs.async {
            for (id in prior) {
                val snapshot = checkNotNull(page.load(page.continuation(), emptySet()) { true })
                val row = snapshot.rows!!.first() as RadioPick.Stream
                assertEquals(id, row.recording.mbid)
                page.consume(snapshot, row)
            }
        })
        page.change(page.state.value, SongRadioMode.Mix)
        f.projection.playContext(listOf(track), 0, radioToken = page.token)
        f.drain("playing") { f.player.isPlaying && f.hw.isPlaying(0) }
        f.finishSong()
        f.drain("unheard stream playing after a Mix change") {
            f.player.isPlaying && f.graph.catalogNow.value?.song?.mbid == station.ids.first()
        }
        assertEquals(listOf(0, 5, 10, 15), offsets.take(4))
        assertEquals(listOf(0), station.streamed.toList())
    }

    @Test fun contextualDismissedPageRefills() = dismissedPage(EndOfQueue.ContextRadio)
    @Test fun savedOnlyDismissedPageRefills() = dismissedPage(EndOfQueue.SimilarTrackRadio)

    private fun dismissedPage(mode: EndOfQueue) = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val ranks = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            ranks += JSONObject(request.body!!.utf8())
            contextReply(ownedRank(if (ranks.size == 1) 28 else 17))
        }
        f.chooseEnd(mode)
        val track = Track(TrackId(11), "First", durationMs = 6000)
        f.graph.rememberTracks(listOf(track))
        val page = f.graph.radios.library(f.scope, track.id)
        val snapshot = f.await(f.jobs.async { page.load(page.restrict(mode.radioSources!!), emptySet()) { true } })!!
        page.dismiss(snapshot, snapshot.rows!!.single())
        f.projection.playContext(listOf(track), 0, radioToken = page.token)
        f.drain("playing") { f.player.isPlaying && f.hw.isPlaying(0) }
        repeat(30) { f.graph.radios.library(f.scope, TrackId(100L + it)) }
        assertSame(page, f.graph.radios.find(f.scope, page.token))
        if (mode == EndOfQueue.ContextRadio) {
            f.finishSong()
            f.drain("next page plays") { f.player.isPlaying && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 17L }
        } else {
            f.drain("next page staged") {
                f.hw.cursor(0, (f.player.currentPosition + 100).coerceAtMost(5000L))
                f.player.captureNaturalSuccessorOwner()?.let(f.player::preparedNaturalSuccessor)?.item?.mediaMetadata?.extras?.getLong("trackId") == 17L
            }
            assertEquals(1, f.player.mediaItemCount)
        }
        assertEquals(2, ranks.size)
        assertTrue(ranks.last().getJSONArray("excludeTrackIds").toString().contains("28"))
        assertTrue(ranks.all { it.getString("sources") == mode.radioSources })
    }

    @Test fun queueRefillAfterLibraryCutUsesTheNewSongNotTheOriginalAnchor() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val ranks = CopyOnWriteArrayList<JSONObject>()
        f.app.radioReply = { request ->
            ranks += JSONObject(request.body!!.utf8())
            contextReply(ownedRank(if (ranks.size == 1) 28 else 17))
        }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val queue = f.libraryQueue()
        val page = checkNotNull(f.graph.radios.queue(f.scope, queue.first().mediaId, null, listOf(TrackId(23))))
        val ids = setOf(TrackId(11), TrackId(23))
        fun shown() = f.await(f.jobs.async { page.load(page.state.value, ids) { true } })?.rows?.single() as RadioRecommendation
        assertEquals(28L, shown().track.id.value)
        f.finishSong()
        f.drain("displayed song playing") {
            f.player.isPlaying && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 28L &&
                f.hw.isPlaying(f.ordinarySlot())
        }
        // The Queue can ask first, before the incoming clock advances or the controller publishes its row.
        assertEquals(17L, shown().track.id.value)
        assertEquals(2, ranks.size)
        assertEquals(28L, ranks.last().getJSONArray("seedTrackIds").getLong(0))
        assertFalse(ranks.last().getJSONArray("seedTrackIds").toString().contains("11"))
        assertEquals(page.key.variation, ranks.last().getInt("variation"))
    }

    @Test fun blankLibraryFiltersStartOnlyTheTappedSongAndItsPersonalStation() = Fixture().use { f ->
        val store = ViewModelStore()
        try {
            val model = f.libraryModel(store, 3)
            val query = LibraryQuery(text = "  ", genre = " ")
            model.refine(query)
            f.drain("unfiltered Library accepted") {
                model.library.value.let { !it.loading && it.query == query && it.rows.size == 3 }
            }
            f.chooseEnd(EndOfQueue.ContextRadio)
            model.play(1, model.library.value.rows)
            f.drain("selected song playing") {
                f.player.isPlaying && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 11L
            }
            assertEquals(1, f.player.mediaItemCount)
            val token = f.player.currentMediaItem!!.mediaMetadata.extras!!.getString("radioToken")
            val page = checkNotNull(f.graph.radios.find(f.scope, token))
            assertEquals("library", page.key.context)
            assertEquals(listOf(TrackId(11)), page.key.seeds)
        } finally { store.clear() }
    }

    @Test fun contextualFilteredLibraryKeepsManualThenRemainingRowsBeforeRadio() = Fixture().use { f ->
        val store = ViewModelStore()
        try {
            val model = f.libraryModel(store, 3)
            model.refine(LibraryQuery(text = "Library"))
            f.drain("filtered Library accepted") {
                model.library.value.let { !it.loading && it.query.text == "Library" && it.rows.size == 3 }
            }
            f.hw.publishNaturalEnd = true
            val requests = CopyOnWriteArrayList<JSONObject>()
            f.app.radioReply = { request ->
                requests += JSONObject(request.body!!.utf8())
                contextReply(ownedRank(28))
            }
            f.chooseEnd(EndOfQueue.ContextRadio)
            val filtered = model.library.value.rows
            model.play(0, filtered)
            fun playing(id: Long) = f.drain("playing $id") {
                f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == id && f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot())
            }
            fun order() = (0 until f.player.mediaItemCount).map { f.player.getMediaItemAt(it).mediaMetadata.extras!!.getLong("trackId") }
            playing(10)
            assertEquals(listOf(10L, 11L, 12L), order())
            val manual = Track(TrackId(17), "Manual", durationMs = 6000)
            f.graph.rememberTracks(listOf(manual))
            f.projection.enqueue(manual, next = false)
            f.drain("manual acknowledged") { f.player.mediaItemCount == 4 }
            assertEquals(listOf(10L, 17L, 11L, 12L), order())
            for (id in listOf(17L, 11L, 12L, 28L)) { f.finishSong(); playing(id) }
            assertEquals(listOf(10L, 17L, 11L, 12L, 28L), order())
            assertEquals("[10,17,11,12]", requests.single().getJSONArray("excludeTrackIds").toString())
        } finally { store.clear() }
    }

    @Test fun contextualLibraryStartPlaysSavedStreamSavedWithoutSaving() = Fixture().use { f ->
        val store = ViewModelStore()
        try {
            val model = f.libraryModel(store, 3)
            val station = Station(f)
            val ranks = CopyOnWriteArrayList<JSONObject>()
            f.app.radioReply = { request ->
                ranks += JSONObject(request.body!!.utf8())
                contextReply("""${ownedRank(28)},{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(22)},${ownedRank(24)}""")
            }
            f.chooseEnd(EndOfQueue.ContextRadio)
            model.play(1, model.library.value.rows)
            fun playing(id: Long) = f.drain("ordinary $id") {
                f.player.isPlaying && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == id && f.hw.isPlaying(f.ordinarySlot())
            }
            playing(11)
            assertEquals(1, f.player.mediaItemCount)
            f.finishSong(); playing(28)
            val first = ranks.single()
            assertEquals("library", first.getString("context"))
            assertEquals("all", first.getString("sources"))
            assertEquals("[11]", first.getJSONArray("seedTrackIds").toString())
            f.finishSong()
            f.drain("authorized temporary song playing") { f.hw.isPlaying(2) && f.player.isPlaying }
            assertEquals(listOf(0), station.checked.toList())
            assertEquals(listOf(0), station.streamed.toList())
            val parked = f.player.parkedQueue!!.items
            assertEquals(2, parked.size)
            val automatic = requireNotNull(f.graph.catalogNow.value?.automaticPage)
            assertSame(automatic, f.graph.radios.find(f.scope, parked.first().mediaMetadata.extras!!.getString("radioToken")))
            assertEquals(listOf(22L, 24L), automatic.state.value.rows!!.map { (it as RadioRecommendation).track.id.value })
            f.hw.eof(2); playing(22)
            assertNull(f.player.parkedQueue)
            assertNull(f.graph.catalogNow.value)
            assertEquals(parked, (0..1).map(f.player::getMediaItemAt))
            f.finishSong(); playing(24)
            assertEquals(1, ranks.size)
            assertEquals(listOf(11L, 28L, 22L, 24L), (0..3).map { f.player.getMediaItemAt(it).mediaMetadata.extras!!.getLong("trackId") })
            assertEquals(listOf(10L, 11L, 12L), model.library.value.rows.map { it.id.value })
            f.chooseEnd(EndOfQueue.Off)
            f.finishSong(); f.drain("off stops") { f.player.playbackState == Player.STATE_ENDED }
            assertEquals(1, ranks.size)
        } finally { store.clear() }
    }

    @Test fun contextualPlaylistKeepsPreviewAcrossManualThenSourceAndSkipsManualDuplicate() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val requests = CopyOnWriteArrayList<String>()
        f.app.radioReply = { request ->
            requests += request.body!!.utf8()
            contextReply("${ownedRank(31)},${ownedRank(28)},${ownedRank(17)}")
        }
        val tracks = listOf(Track(TrackId(11), "First", durationMs = 6000), Track(TrackId(23), "Second", durationMs = 6000))
        val manual = Track(TrackId(31), "Manual", durationMs = 6000)
        f.graph.rememberTracks(tracks + manual)
        val detail = PlaylistDetail(PlaylistSummary(PlaylistId(41), PlaylistDraft("Private"), 2, 12000), tracks)
        val page = checkNotNull(f.graph.radios.playlist(f.scope, detail))
        f.chooseEnd(EndOfQueue.Off)
        assertTrue(f.await(f.jobs.async { page.load(page.state.value, emptySet()) { true }?.rows?.size == 3 }))
        assertEquals(0, f.player.mediaItemCount)
        f.projection.playContext(tracks, 0, radioToken = page.token)
        fun playing(id: Long) = f.drain("playing $id") {
            f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot()) && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == id
        }
        playing(11)
        f.projection.enqueue(manual, next = true)
        f.drain("manual admitted") { f.player.mediaItemCount == 3 }
        // Browsing past the cache limit must not replace the page accepted by the service.
        repeat(30) { f.graph.radios.library(f.scope, TrackId(100L + it)) }
        assertSame(page, f.graph.radios.find(f.scope, page.token))
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.finishSong(); playing(31)
        f.finishSong(); playing(23)
        f.finishSong(); playing(28)
        f.finishSong(); playing(17)
        assertEquals(listOf(11L, 31L, 23L, 28L, 17L), (0..4).map { f.player.getMediaItemAt(it).mediaMetadata.extras!!.getLong("trackId") })
        assertEquals("your_taste", f.player.currentMediaItem!!.mediaMetadata.extras!!.getString("radioReason"))
        assertTrue(page.key.variation > 0)
        assertEquals(listOf("""{"context":"playlist","mode":"playlist","sources":"all","playlistId":41,"excludeTrackIds":[],"variation":${page.key.variation},"limit":5}"""), requests.toList())
    }

    @Test fun contextualRevokedStreamIsSkippedWithoutInventingAnOccurrence() = Fixture().use { f ->
        val station = Station(f)
        station.revoked += 0
        f.app.radioReply = { contextReply("""{"reason":"new_release","recording":${station.entry(0)}},${ownedRank(33)}""") }
        f.chooseEnd(EndOfQueue.ContextRadio)
        val old = f.libraryQueue()
        f.finishSong()
        f.drain("revoked copy skipped") { f.player.isPlaying && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == 33L }
        assertEquals(old, (0..1).map(f.player::getMediaItemAt))
        assertEquals(3, f.player.mediaItemCount)
        assertEquals(listOf(0), station.checked.toList())
        assertTrue(f.hw.played.none { it >= 2 })
    }

    @Test fun contextualDismissAndUndoControlTheNextNaturalPlaylistHandoff() = Fixture().use { f ->
        f.hw.publishNaturalEnd = true
        val reads = CopyOnWriteArrayList<String>()
        f.app.radioReply = { request ->
            reads += request.body!!.utf8()
            contextReply("${ownedRank(28)},${ownedRank(17)},${ownedRank(34)}")
        }
        val tracks = listOf(Track(TrackId(11), "First", durationMs = 6000))
        val detail = PlaylistDetail(PlaylistSummary(PlaylistId(41), PlaylistDraft("Private"), 1, 6000), tracks)
        val page = checkNotNull(f.graph.radios.playlist(f.scope, detail))
        val preview = checkNotNull(f.await(f.jobs.async { page.load(page.state.value, emptySet()) { true } }))
        val first = preview.rows!!.first()
        page.dismiss(preview, first)
        val queue = checkNotNull(f.graph.radios.queue(f.scope, "queue", page.token, listOf(TrackId(11))))
        assertSame(page, queue)
        assertEquals(17L, (queue.state.value.rows!!.first() as RadioRecommendation).track.id.value)
        f.graph.rememberTracks(tracks)
        f.chooseEnd(EndOfQueue.ContextRadio)
        f.projection.playContext(tracks, 0, radioToken = page.token)
        fun playing(id: Long) = f.drain("playing $id") {
            f.player.isPlaying && f.hw.isPlaying(f.ordinarySlot()) && f.player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId") == id
        }
        playing(11)
        f.finishSong(); playing(17)
        queue.undo(queue.state.value)
        assertSame(first, page.state.value.rows!!.first())
        f.finishSong(); playing(28)
        assertEquals(1, reads.size)
        assertEquals(34L, (page.state.value.rows!!.single() as RadioRecommendation).track.id.value)
        assertEquals(listOf(11L, 17L, 28L), (0..2).map { f.player.getMediaItemAt(it).mediaMetadata.extras!!.getLong("trackId") })
    }

    @Test fun discoveryOnlyLibraryTapKeepsOneSelectionAndOnePageOnRetap() = Fixture().use { f ->
        val store = ViewModelStore()
        try {
            val model = f.libraryModel(store, 3)
            val station = Station(f)
            f.chooseEnd(EndOfQueue.DiscoveryRadio)
            val shown = model.library.value.rows
            model.play(1, shown)
            f.drain("one selected Library song") { model.playback.value.isPlaying && model.playback.value.queue.singleOrNull()?.trackId == 11L }
            val row = model.playback.value.selectedOccurrence
            model.play(1, shown); f.settled()
            assertEquals(row, model.playback.value.selectedOccurrence)
            f.finishSong(); station.staged(0)
            val rank = station.ranked.single()
            assertEquals("library", rank.getString("context"))
            assertEquals("catalog", rank.getString("sources"))
            assertEquals("[11]", rank.getJSONArray("seedTrackIds").toString())
            assertEquals(1, f.player.parkedQueue!!.items.size)
            assertEquals(listOf(0, 1), station.streamed.toList())
        } finally { store.clear() }
    }

    @Test fun savedOnlyLibraryTapUsesSharedMixPageForNativeStandby() = Fixture().use { f ->
        val store = ViewModelStore()
        try {
            f.hw.publishNaturalEnd = true
            val model = f.libraryModel(store, 3)
            f.chooseEnd(EndOfQueue.SimilarTrackRadio)
            val ranks = CopyOnWriteArrayList<JSONObject>()
            f.app.radioReply = { request ->
                ranks += JSONObject(request.body!!.utf8())
                contextReply(listOf(28, 17).joinToString(",") { ownedRank(it).dropLast(1) + ""","bpm":122}""" })
            }
            model.play(1, model.library.value.rows)
            f.drain("Library row accepted") { model.playback.value.isPlaying && model.playback.value.queue.singleOrNull()?.trackId == 11L }
            val page = checkNotNull(f.graph.radios.find(f.scope, model.playback.value.queue.single().radioToken))
            page.change(page.restrict("library"), SongRadioMode.Mix)
            val preview = checkNotNull(f.await(f.jobs.async { page.load(page.state.value, setOf(TrackId(11))) { true } }))
            page.dismiss(preview, preview.rows!!.first())
            f.drain("private saved standby skips the dismissed track") {
                f.hw.cursor(0, (f.player.currentPosition + 100).coerceAtMost(5000L))
                f.player.captureNaturalSuccessorOwner()?.let(f.player::preparedNaturalSuccessor)
                    ?.item?.mediaMetadata?.extras?.getLong("trackId") == 17L
            }
            val rank = ranks.single()
            assertEquals("library", rank.getString("context"))
            assertEquals("library", rank.getString("sources"))
            assertEquals("mix", rank.getString("mode"))
            assertEquals("[11]", rank.getJSONArray("seedTrackIds").toString())
            assertEquals(1, f.player.mediaItemCount)
            assertEquals(17L, (page.state.value.rows!!.single() as RadioRecommendation).track.id.value)
        } finally { store.clear() }
    }

    private fun Fixture.chooseEnd(mode: EndOfQueue) = graph.listeningPreferences.run {
        if (!state.value.ready) load()
        assertTrue(setMode(checkNotNull(capture()), mode) { true })
    }

    private fun Fixture.libraryQueue(start: Int = 1, localOnly: Boolean = false): List<MediaItem> {
        val tracks = listOf(Track(TrackId(11), "Opening", "Fixture", durationMs = 6000),
            Track(TrackId(23), "Ending", "Fixture", durationMs = 6000))
        graph.rememberTracks(tracks)
        projection.playContext(tracks, start, localOnly)
        drain("ordinary playback acknowledged") { player.isPlaying && player.currentMediaItemIndex == start && hw.isPlaying(0) }
        hw.cursor(0, 3200)
        drain("ordinary cursor advanced") { player.currentPosition == 3200L }
        return (0 until player.mediaItemCount).map(player::getMediaItemAt)
    }

    private fun Fixture.ordinarySlot() = (playerField("ordinaryDeck") as Int).also { check(it in 0..1) }

    private fun Fixture.finishSong(natural: Boolean = true) {
        val slot = ordinarySlot()
        hw.cursor(slot, 6000)
        hw.eof(slot, natural)
    }

    @Test fun discoveryRadioUsesOnlyTheLastNaturalLibraryEndAndReturnsToThatExactQueuePaused() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue(start = 0)
        f.finishSong()
        f.drain("ordinary successor playing") { f.player.isPlaying && f.player.currentMediaItemIndex == 1 && f.hw.isPlaying(0) }
        f.hw.cursor(0, 4100)
        f.drain("last ordinary row advanced") { f.player.currentPosition == 4100L }
        assertTrue(station.ranked.isEmpty())
        f.finishSong()
        station.staged(0)
        assertEquals(rows.map { it.mediaId }, f.completed)
        assertEquals(1, station.ranked.size) // first song and pending come from one page
        for (rank in station.ranked) {
            assertEquals("playlist", rank.getString("mode"))
            assertEquals("song", rank.getString("context"))
            assertEquals("[23]", rank.getJSONArray("seedTrackIds").toString())
            assertFalse(rank.has("seedMbid") || rank.has("playlistId"))
        }
        assertEquals(listOf(0, 1), station.streamed.toList())
        assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
        assertEquals(rows, f.player.parkedQueue!!.items)
        assertEquals(6000L, f.player.parkedQueue!!.position)
        f.hw.eof(2)
        station.staged(1)
        assertEquals(listOf(1), station.checked.toList())
        assertEquals(listOf(2, 3), f.hw.played.filter { it >= 2 })
        f.graph.catalogListening!!.exit(f.graph.catalogNow.value!!)
        f.drain("radio drained and queue restored") { f.hw.empty() && f.projection.state.value.source == PlaybackSource.Queue }
        assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        assertEquals(1, f.player.currentMediaItemIndex)
        assertEquals(6000L, f.player.currentPosition)
        assertFalse(f.player.playWhenReady)
        assertNull(f.graph.catalogNow.value)
        assertEquals(rows.map { it.mediaId }, f.completed)
        assertEquals(1, station.ranked.size)
        assertTrue(f.app.wirePaths.all { it in setOf("/api/v1/library", "/api/v1/me/plays", "/api/v1/radio/recommendations") ||
            it.endsWith("/stream") || it.endsWith("/sources") })
    }

    private fun Fixture.turnOffDiscovery() {
        val owner = graph.listeningPreferences
        val capture = checkNotNull(owner.capture())
        assertTrue(await(jobs.async {
            owner.duringModeChange {
                withContext(Dispatchers.IO) { owner.setMode(capture, EndOfQueue.Off) { true } }
            } == true
        }))
    }

    @Test fun streamsOnlyLateRankingCannotResumePlayback() = lateRanking(EndOfQueue.DiscoveryRadio)
    @Test fun contextualLateRankingCannotResumePlayback() = lateRanking(EndOfQueue.ContextRadio)
    @Test fun streamsOnlyRefillAfterRefusalDoesNotBuyTimeForRanking() = lateRanking(EndOfQueue.DiscoveryRadio, refill = true)

    private fun lateRanking(mode: EndOfQueue, refill: Boolean = false) = Fixture().use { f ->
        val station = Station(f)
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        val audio = station.audio
        station.audio = { if (refill && it == 0) MockResponse.Builder().code(404).build() else audio(it) }
        f.app.radioReply = {
            val index = if (refill && station.streamed.isEmpty()) 0 else {
                entered.countDown(); check(release.await(10, TimeUnit.SECONDS)); 1
            }
            contextReply("""{"reason":"same_artist","recording":${station.entry(index)}}""")
        }
        f.chooseEnd(mode)
        val queue = f.libraryQueue()
        f.settleEnd {
            try {
                finishSong()
                drain("automatic ranking held") { entered.count == 0L }
                main.idleFor(Duration.ofSeconds(16))
            } finally { release.countDown() }
        }
        assertEquals(if (refill) listOf(0) else emptyList(), station.streamed.toList())
        assertEquals(queue.last(), f.player.currentMediaItem)
    }

    @Test fun contextualColdStreamCanFinishAfterRankingDeadline() = coldStream(EndOfQueue.ContextRadio)
    @Test fun streamsOnlyColdStreamCanFinishAfterRankingDeadline() = coldStream(EndOfQueue.DiscoveryRadio)
    @Test fun streamsOnlyColdStreamCannotOutlivePreparationBudget() = coldStream(EndOfQueue.DiscoveryRadio, expire = true)

    private fun coldStream(mode: EndOfQueue, expire: Boolean = false) = Fixture().use { f ->
        val station = Station(f)
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        val audio = station.audio
        station.audio = {
            entered.countDown(); check(release.await(10, TimeUnit.SECONDS))
            audio(it)
        }
        f.app.radioReply = { contextReply("""{"reason":"same_artist","recording":${station.entry(0)}}""") }
        f.chooseEnd(mode)
        val queue = f.libraryQueue()
        val open: Fixture.() -> Unit = {
            try {
                finishSong()
                drain("cold stream awaiting response") { entered.count == 0L }
                main.idleFor(Duration.ofSeconds(if (expire) 91 else 25))
            } finally { release.countDown() }
        }
        if (expire) f.settleEnd(open) else {
            f.open()
            f.drain("prepared stream plays") { f.hw.isPlaying(2) && f.player.isPlaying }
            assertEquals(station.ids[0], f.graph.catalogNow.value?.song?.mbid)
            assertEquals(queue, f.player.parkedQueue?.items)
        }
        assertEquals(listOf(0), station.streamed.toList())
    }

    @Test fun streamsOnlyMixEditDuringAutomaticRankingDiscardsOldPageAndContinues() = Fixture().use { f ->
        val station = Station(f)
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        val modes = CopyOnWriteArrayList<String>()
        f.app.radioReply = { request ->
            val body = JSONObject(request.body!!.utf8())
            check(body.getString("sources") == "catalog")
            modes += body.getString("mode")
            when (modes.size) {
                1 -> {
                    entered.countDown(); check(release.await(10, TimeUnit.SECONDS))
                    contextReply("""{"reason":"same_artist","recording":${station.entry(0)}}""")
                }
                2 -> contextReply("""{"reason":"close_tempo","bpm":120,"recording":${station.entry(1)}}""")
                else -> contextReply("")
            }
        }
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val track = Track(TrackId(11), "First", durationMs = 6000)
        f.graph.rememberTracks(listOf(track))
        val page = f.graph.radios.library(f.scope, track.id)
        f.projection.playContext(listOf(track), 0, radioToken = page.token)
        f.drain("playing") { f.player.isPlaying && f.hw.isPlaying(0) }
        try {
            f.finishSong()
            f.drain("ranking in progress") { entered.count == 0L }
            page.change(page.state.value, SongRadioMode.Mix)
        } finally { release.countDown() }
        f.drain("new Mix stream plays without another Play command") {
            f.player.isPlaying && f.graph.catalogNow.value?.song?.mbid == station.ids[1]
        }
        assertEquals(listOf("playlist", "mix"), modes.take(2))
        assertEquals(listOf(1), station.streamed.toList())
        assertSame(page, f.graph.catalogNow.value?.automaticPage)
    }

    @Test fun streamsOnlyDismissedPreviewRefillsAtNaturalEnd() = Fixture().use { f ->
        val station = Station(f, pageSize = 1)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val track = Track(TrackId(11), "First", durationMs = 6000)
        f.graph.rememberTracks(listOf(track))
        val page = f.graph.radios.library(f.scope, track.id)
        val preview = f.await(f.jobs.async { page.load(page.restrict("catalog"), emptySet()) { true } })!!
        page.dismiss(preview, preview.rows!!.single())
        f.projection.playContext(listOf(track), 0, radioToken = page.token)
        f.drain("playing") { f.player.isPlaying && f.hw.isPlaying(0) }
        assertEquals(1, station.ranked.size)
        f.finishSong()
        f.drain("refill plays instead of the dismissed preview") {
            f.player.isPlaying && f.graph.catalogNow.value?.song?.mbid == station.ids[1]
        }
        assertSame(page, f.graph.catalogNow.value?.automaticPage)
        assertEquals(station.ids[0], station.ranked[1].getJSONArray("excludeMbids").getString(0))
        assertEquals(1, station.streamed.first())
    }

    @Test fun streamsOnlyUnavailablePagesStopAtTheRefillLimit() = Fixture().use { f ->
        val station = Station(f, pageSize = 1)
        station.audio = { MockResponse.Builder().code(404).build() }
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue(); f.settleEnd()
        assertEquals(listOf(0, 1, 2), station.streamed.toList())
        assertEquals(3, station.ranked.size)
        assertEquals(station.ids.take(2), List(2) { station.ranked.last().getJSONArray("excludeMbids").getString(it) })
    }

    @Test fun streamsOnlyRevokedStandbyRefillsWithoutReplayingTheCurrentSong() = Fixture().use { f ->
        val station = Station(f, pageSize = 2)
        station.revoked += 1
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue(); f.finishSong(); station.staged(0)
        assertEquals(1, station.ranked.size)
        f.hw.eof(2)
        f.drain("an authorized replacement plays from the next page") {
            f.player.isPlaying && f.graph.catalogNow.value?.song?.mbid == station.ids[2]
        }
        assertEquals(listOf(1, 2), station.checked.toList())
        assertEquals(listOf(2, 3), f.hw.played.filter { it >= 2 })
        assertEquals(2, station.ranked.size)
        assertEquals(station.ids.take(2), List(2) { station.ranked.last().getJSONArray("excludeMbids").getString(it) })
    }

    @Test fun automaticStationHonorsDismissalAfterStaging() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue()
        f.finishSong(); station.staged(0)
        val page = requireNotNull(f.graph.catalogNow.value?.automaticPage)
        val snapshot = page.state.value
        val dismissed = snapshot.rows!!.first() as RadioPick.Stream
        assertEquals(station.ids[1], dismissed.recording.mbid)
        page.dismiss(snapshot, dismissed)
        f.hw.eof(2)
        f.drain("only the still visible stream is admitted") {
            f.player.isPlaying && f.graph.catalogNow.value?.song?.mbid == station.ids[2]
        }
        assertSame(page, f.graph.catalogNow.value?.automaticPage)
        assertEquals(listOf(2), station.checked.toList())
        assertEquals(1, station.ranked.size)
    }

    @Test fun automaticStationEndsAfterCurrentSongWhenTurnedOff() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        f.finishSong(); station.staged(0)
        assertEquals("catalog", f.graph.catalogNow.value?.automaticPage?.state?.value?.sources)
        f.turnOffDiscovery()
        assertTrue(f.hw.isPlaying(2))
        f.hw.eof(2)
        f.drain("natural end after opting out") { f.hw.isPlaying(3) || f.hw.empty() }
        assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
        assertTrue(station.checked.isEmpty())
        assertEquals(rows.last(), f.player.currentMediaItem)
        assertFalse(f.player.playWhenReady)
        assertNull(f.graph.catalogNow.value)
    }

    @Test fun streamsOnlyDismissDuringRevalidationSkipsToNextVisibleSong() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue(); f.finishSong(); station.staged(0)
        val page = requireNotNull(f.graph.catalogNow.value?.automaticPage)
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        try {
            station.beforeCheck = { entered.countDown(); release.await(10, TimeUnit.SECONDS) }
            f.hw.eof(2)
            f.drain("waiting for second song authorization") { entered.count == 0L && f.player.awaitingCatalog }
            val snapshot = page.state.value
            val dismissed = snapshot.rows!!.first() as RadioPick.Stream
            assertEquals(station.ids[1], dismissed.recording.mbid)
            page.dismiss(snapshot, dismissed)
            release.countDown()
            f.drain("edited stream page continues under the same queue end") {
                f.player.isPlaying && f.graph.catalogNow.value?.song?.mbid == station.ids[2]
            }
            assertSame(page, f.graph.catalogNow.value?.automaticPage)
            assertEquals(listOf(1, 2), station.checked.toList())
            assertEquals(1, station.ranked.size)
        } finally { release.countDown() }
    }

    @Test fun automaticStationCannotAdvanceAfterOptOutDuringSourceCheck() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        f.finishSong(); station.staged(0)
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        try {
            station.beforeCheck = { entered.countDown(); release.await(10, TimeUnit.SECONDS) }
            f.hw.eof(2)
            f.drain("second song awaiting revalidation") { entered.count == 0L && f.player.awaitingCatalog }
            f.turnOffDiscovery()
            f.chooseEnd(EndOfQueue.DiscoveryRadio)
            release.countDown()
            f.drain("retired automatic station") { f.hw.isPlaying(3) || f.hw.empty() }
            assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
            assertEquals(rows.last(), f.player.currentMediaItem)
            assertFalse(f.player.playWhenReady)
            assertNull(f.graph.catalogNow.value)
        } finally { release.countDown() }
    }

    @Test fun explicitStationIgnoresTheEndOfQueuePreference() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue()
        assertTrue(f.await(station.start())); station.staged(0)
        assertNull(f.graph.catalogNow.value?.automaticPage)
        f.turnOffDiscovery(); f.hw.eof(2)
        station.staged(1)
        assertEquals(listOf(2, 3), f.hw.played.filter { it >= 2 })
    }

    @Test fun discoveryRadioAfterLibraryRowPlayback() = radioAfterLibraryTap(retap = false)
    @Test fun discoveryRadioAfterRetappingThePlayingLibraryRow() = radioAfterLibraryTap(retap = true)

    @Test fun discoveryRadioAfterMaskedRetapFollowingNativePlay() = radioAfterLibraryTap(retap = false, maskedRetap = true)

    private fun radioAfterLibraryTap(retap: Boolean, maskedRetap: Boolean = false) = Fixture().use { f ->
        val store = ViewModelStore()
        try {
            val model = f.libraryModel(store, 2)
            val shown = model.library.value.rows
            val station = Station(f)
            f.chooseEnd(EndOfQueue.Off)
            var joined: String? = null
            val listener = object : Player.Listener {
                override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
                    if (!playWhenReady || joined != null) return
                    joined = f.player.currentMediaItem!!.mediaId
                    assertEquals("10", f.controller.currentMediaItem?.mediaId)
                    assertNotEquals(joined, f.controller.currentMediaItem?.mediaId)
                    model.play(0, shown)
                }
            }
            if (maskedRetap) f.player.addListener(listener)
            model.play(0, shown)
            f.drain("first Library song playing") {
                f.player.isPlaying && f.hw.isPlaying(0) && model.playback.value.queue.map { it.trackId } == listOf(10L, 11L)
            }
            if (maskedRetap) {
                f.player.removeListener(listener)
                assertEquals(joined, model.playback.value.selectedOccurrence)
            }
            val queue = model.playback.value.queue
            f.finishSong()
            f.drain("ordinary successor playing") {
                f.hw.isPlaying(0) && model.playback.value.let { it.isPlaying && it.selectedOccurrence == queue.last().occurrenceId }
            }
            f.hw.cursor(0, 3200)
            f.drain("last song advanced") { f.player.currentPosition == 3200L }
            f.settled()
            val playing = f.topology()
            val loads = f.hw.acceptedLoads.toList()
            val plays = f.hw.played.toList()
            if (retap) model.play(1, shown)
            f.chooseEnd(EndOfQueue.DiscoveryRadio)
            f.settled()
            assertEquals(playing, f.topology())
            assertEquals(loads, f.hw.acceptedLoads.toList())
            assertEquals(plays, f.hw.played.toList())
            assertTrue(station.ranked.isEmpty())

            val service = (f.field("jobs") as CoroutineScope).coroutineContext.job
            val before = service.children.toSet()
            f.finishSong()
            f.drain("last completion and automatic choice settled") {
                f.completed.size == 2 && (f.graph.catalogNow.value != null ||
                    f.player.playbackState == Player.STATE_ENDED && service.children.none { it !in before })
            }
            assertEquals(queue.map { it.occurrenceId }, f.completed)
            assertEquals("only the final song seeds radio", "[11]", station.ranked.firstOrNull()?.getJSONArray("seedTrackIds")?.toString())
            station.staged(0)
            assertEquals(listOf("[11]"), station.ranked.map { it.getJSONArray("seedTrackIds").toString() })
            assertEquals(plays + 2, f.hw.played.toList())
            assertEquals(loads, f.hw.acceptedLoads.toList())
        } finally { store.clear() }
    }

    @Test fun discoveryRadioReturnedPlayRestartsTheCompletedLibrarySong() = replayAfterDiscoveryRadio(null)
    @Test fun discoveryRadioReturnedPlayRespectsAnExplicitSeek() = replayAfterDiscoveryRadio(1200L)

    private fun replayAfterDiscoveryRadio(seek: Long?) = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        f.finishSong()
        station.staged(0)
        f.graph.catalogListening!!.exit(f.graph.catalogNow.value!!)
        f.drain("ended song back, unprepared and paused") {
            f.hw.empty() && f.projection.state.value.source == PlaybackSource.Queue &&
                f.controller.playbackState == Player.STATE_IDLE && !f.controller.playWhenReady
        }
        assertEquals(6000L, f.player.currentPosition)
        val before = f.hw.acceptedLoads.size
        if (seek != null) {
            f.projection.seek(seek)
            f.drain("accepted new position") { f.player.currentPosition == seek }
        }
        f.projection.toggle()
        f.drain("explicit replay loaded or refused") { f.hw.acceptedLoads.size > before || f.player.playerError != null }
        assertEquals(listOf(ProjectionPreviewHardware.OrdinaryLoad(rows.last().mediaId, seek ?: 0L)), f.hw.acceptedLoads.drop(before))
        f.drain("same Library occurrence actually playing") { f.player.isPlaying && f.hw.isPlaying(0) }
        assertEquals(rows.last(), f.player.currentMediaItem)
        assertNull(f.graph.catalogNow.value)
        assertEquals(listOf(0, 1), station.streamed.toList())
        assertEquals(listOf(rows.last().mediaId), f.completed)
    }

    private fun Fixture.settleEnd(action: Fixture.() -> Unit = { finishSong() }) {
        val parent = (field("jobs") as CoroutineScope).coroutineContext.job
        val before = parent.children.toSet()
        action()
        drain("ordinary completion published") { player.playbackState == Player.STATE_ENDED && completed.isNotEmpty() }
        settled()
        drain("end-of-queue work settled") { parent.children.none { it !in before } || graph.catalogNow.value != null }
        assertNull(graph.catalogNow.value)
        assertNull(player.parkedQueue)
        assertTrue(hw.played.none { it >= 2 })
        assertNull(player.playerError)
    }

    @Test fun discoveryRadioDoesNotRunWithEndOfQueueOff() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.Off)
        f.libraryQueue()
        f.settleEnd()
        assertTrue(station.ranked.isEmpty())
    }

    @Test fun discoveryRadioRefusesAnOfflineOnlyGrantEvenWhenSignedIn() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue(localOnly = true)
        f.settleEnd()
        assertTrue(station.ranked.isEmpty())
    }

    @Test fun discoveryRadioRequiresANativeNaturalEndNotAGenericEof() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue()
        f.hw.publishNaturalEnd = false
        f.settleEnd()
        assertTrue(station.ranked.isEmpty())
    }

    @Test fun discoveryRadioDoesNotRunOnNextOrOnTheLastSongsEndpointSeek() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue(start = 0)
        f.projection.next()
        f.drain("manual Next reached the final song") { f.player.currentMediaItemIndex == 1 && f.player.isPlaying }
        assertTrue(f.completed.isEmpty())
        f.settleEnd {
            hw.holdSeek = true
            projection.seek(6000)
            drain("endpoint seek admitted") { hw.heldSeekSamples.isNotEmpty() }
            synchronized(hw) {
                hw.acknowledgeHeldSeek()
                hw.holdSeek = false
                finishSong(natural = false)
            }
        }
        assertEquals(listOf(rows.last().mediaId), f.completed)
        assertTrue(station.ranked.isEmpty())
    }

    @Test fun discoveryRadioDoesNotDisplaceRepeatOneOrRepeatAll() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue()
        f.player.repeatMode = Player.REPEAT_MODE_ONE
        f.finishSong()
        f.drain("repeat one replayed last song") { f.completed.size == 1 && f.player.currentPosition == 0L && f.hw.isPlaying(0) }
        f.player.repeatMode = Player.REPEAT_MODE_ALL
        f.finishSong()
        f.drain("repeat all wrapped to first song") { f.completed.size == 2 && f.player.currentMediaItemIndex == 0 && f.player.isPlaying }
        f.settled()
        assertTrue(station.ranked.isEmpty())
    }

    @Test fun discoveryRadioUnavailablePageEndsOnceWithoutFallbackOrReentry() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        val original = checkNotNull(f.app.catalogReply)
        f.app.catalogReply = { request -> original(request); MockResponse.Builder().code(503).body("{}").build() }
        f.settleEnd()
        f.chooseEnd(EndOfQueue.Off)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.settled()
        assertEquals(1, station.ranked.size)
        assertTrue(station.streamed.isEmpty())
        assertEquals(rows.last(), f.player.currentMediaItem)
        assertEquals(6000L, f.player.currentPosition)
        assertTrue(f.app.wirePaths.all { it in setOf("/api/v1/library", "/api/v1/me/plays", "/api/v1/radio/recommendations") })
    }

    @Test fun discoveryRadioCannotOvertakeAnExplicitChoiceAlreadyReadingAtEof() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue()
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        val original = checkNotNull(f.app.catalogReply)
        f.app.catalogReply = { request ->
            val result = original(request)
            if (entered.count > 0L) { entered.countDown(); check(release.await(10, TimeUnit.SECONDS)) }
            result
        }
        val manual = station.start()
        try {
            f.drain("manual seed in flight") { entered.count == 0L }
            f.settleEnd()
            assertEquals(1, station.ranked.size)
            assertTrue(station.streamed.isEmpty())
        } finally { release.countDown() }
        assertTrue(f.await(manual))
        station.staged(0)
        assertTrue(station.ranked.all { it.getString("seedMbid") == SONG })
    }

    private fun refuseHeldDiscovery(command: Fixture.() -> Unit) = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue()
        f.hw.holdPreview = true
        f.finishSong()
        f.drain("first unsaved song waiting on native readiness") {
            f.player.playbackState == Player.STATE_ENDED && f.hw.identity(2) != 0L && 2 in f.hw.previewOpened
        }
        val input = f.pendingInput()
        try { f.command() } finally { f.hw.holdPreview = false }
        f.drain("retired preparation drained") { f.pendingPreview() == null && f.hw.identity(2) == 0L }
        f.settled()
        assertTrue(input.canceled)
        assertNull(f.graph.catalogNow.value)
        assertNull(f.player.parkedQueue)
        assertTrue(f.hw.played.none { it >= 2 })
        assertEquals(1, station.ranked.size)
        assertEquals(listOf(0), station.streamed.toList())
    }

    @Test fun discoveryRadioLosesToPauseDuringPreparation() = refuseHeldDiscovery {
        controller.pause()
        drain("Pause acknowledged") { !player.playWhenReady }
    }

    @Test fun discoveryRadioLosesToStopDuringPreparation() = refuseHeldDiscovery {
        controller.stop()
        drain("Stop acknowledged") { player.playbackState == Player.STATE_IDLE && !player.playWhenReady }
    }

    @Test fun discoveryRadioLosesToPlayNextDuringPreparation() = refuseHeldDiscovery {
        val track = Track(TrackId(42), "Manual next", durationMs = 6000)
        graph.rememberTracks(listOf(track))
        projection.enqueue(track, next = true)
        drain("queue edit committed") { player.mediaItemCount == 3 }
        assertEquals("Manual next", player.getMediaItemAt(2).mediaMetadata.title)
    }

    @Test fun discoveryRadioLosesToAnExplicitPlayDuringPreparation() = refuseHeldDiscovery {
        val track = Track(TrackId(42), "Manual replacement", durationMs = 6000)
        graph.rememberTracks(listOf(track))
        projection.playContext(listOf(track), 0)
        drain("manual replacement playing") { player.isPlaying && player.currentMediaItem?.mediaMetadata?.title == "Manual replacement" }
    }

    @Test fun discoveryRadioRejectsAChangedThenRestoredPreferenceDuringPreparation() = refuseHeldDiscovery {
        chooseEnd(EndOfQueue.Off)
        chooseEnd(EndOfQueue.DiscoveryRadio)
    }

    @Test fun discoveryRadioRejectsAChangedThenRestoredTraversalDuringPreparation() = refuseHeldDiscovery {
        player.repeatMode = Player.REPEAT_MODE_ALL
        player.repeatMode = Player.REPEAT_MODE_OFF
    }

    @Test fun discoveryRadioLosesToANewContextReadBeforeItPublishesAnyRows() = refuseHeldDiscovery {
        assertTrue(projection.captureContextRead()())
    }

    @Test fun discoveryRadioRejectsReplacementOfTheSameAccountDuringPreparation() = refuseHeldDiscovery {
        assertTrue(graph.session.accept(graph.session.beginIntent(), SecretTokens("new", "new-refresh", "fixture")))
        assertFalse(graph.session.current(scope))
    }

    @Test fun discoveryRadioCannotReplayTheQueueAfterStopReentersFromPublication() = Fixture().use { f ->
        Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        var stopped = false
        val listener = object : Player.Listener {
            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                if (!stopped && mediaItem?.mediaId?.startsWith(DISCOVERY_PREVIEW_PREFIX) == true) {
                    stopped = true
                    f.player.stop()
                }
            }
        }
        f.player.addListener(listener)
        try {
            f.finishSong()
            f.drain("listener stopped initial catalog publication") { stopped && f.hw.empty() }
            f.settled()
            assertEquals(rows.last(), f.player.currentMediaItem)
            assertFalse(f.player.playWhenReady)
            assertNull(f.graph.catalogNow.value)
            assertTrue(f.hw.played.none { it >= 2 })
        } finally { f.player.removeListener(listener) }
    }

    @Test fun discoveryRadioLateRecommendationsCannotOvertakeANewCommand() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        f.libraryQueue()
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        val original = checkNotNull(f.app.catalogReply)
        f.app.catalogReply = { request ->
            val result = original(request)
            entered.countDown(); check(release.await(10, TimeUnit.SECONDS))
            result
        }
        try {
            f.settleEnd {
                finishSong()
                drain("automatic rank held") { entered.count == 0L }
                val intent = graph.contextStarts.observeIntent()
                controller.pause()
                drain("Pause reached the service") { !intent() && !player.playWhenReady }
                release.countDown()
            }
            assertEquals(1, station.ranked.size)
            assertTrue(station.streamed.isEmpty())
        } finally { release.countDown() }
    }

    @Test fun discoveryRadioManualCatalogChoiceWinsWhileFirstDeckIsBlocked() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        f.hw.holdPreview = true
        f.finishSong()
        f.drain("auto song borrowed the spare") { f.hw.previewOpened.contains(2) }
        val auto = f.pendingInput()
        val manual = f.jobs.async(start = CoroutineStart.UNDISPATCHED) {
            f.projection.startCatalog(f.scope, CatalogPlay.One(catalogSong(station.entry(3)))) { true }
        }
        f.drain("manual song got a new assignment") { f.hw.previewLoads.size == 2 && f.hw.previewOpened.contains(2) }
        assertTrue(auto.canceled)
        f.hw.holdPreview = false
        assertTrue(f.await(manual))
        f.drain("manual song playing") { f.player.isPlaying && f.hw.isPlaying(2) }
        assertEquals(station.ids[3], f.graph.catalogNow.value?.song?.mbid)
        assertEquals(listOf(0, 3), station.streamed.toList())
        assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
        assertEquals(rows, f.player.parkedQueue!!.items)
    }

    @Test fun discoveryRadioHonorsOptOutWhileWaitingForTheHandoffPause() = Fixture().use { f ->
        Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        val ordinary = f.hw.identity(0)
        val pauses = f.hw.pauseRequests
        // The owner can acknowledge Pause before the media transition listener runs.
        f.hw.holdPause = true
        try {
            f.finishSong()
            f.drain("handoff waiting on the old assignment") {
                f.hw.pauseRequests > pauses && f.player.parkedQueue != null && f.player.playWhenReady
            }
            assertEquals(ordinary, f.hw.identity(0))
            assertTrue(f.hw.played.none { it >= 2 })
            f.chooseEnd(EndOfQueue.Off)
        } finally {
            f.hw.holdPause = false
            f.hw.applyHeldPause(6000)
        }
        f.drain("handoff settled") { f.hw.empty() || f.hw.played.any { it >= 2 } }
        assertTrue(f.hw.played.none { it >= 2 })
        assertEquals(rows.last(), f.player.currentMediaItem)
        assertFalse(f.player.playWhenReady)
        assertNull(f.graph.catalogNow.value)
    }

    @Test fun discoveryRadioCannotRestartAfterAnUnsavedOneShotEnds() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        assertTrue(f.await(f.jobs.async(start = CoroutineStart.UNDISPATCHED) {
            f.projection.startCatalog(f.scope, CatalogPlay.One(catalogSong(station.entry(2)))) { true }
        }))
        f.drain("temporary one-shot playing") { f.hw.isPlaying(2) && f.player.isPlaying }
        f.hw.eof(2)
        f.drain("one-shot returned to ordinary queue") { f.hw.empty() && f.player.parkedQueue == null }
        f.settled()
        assertEquals(rows.last(), f.player.currentMediaItem)
        assertFalse(f.player.playWhenReady)
        assertTrue(station.ranked.isEmpty())
        assertEquals(listOf(2), station.streamed.toList())
    }

    @Test fun discoveryRadioNoPlayableCopyLeavesTheEndedQueueAlone() = Fixture().use { f ->
        val station = Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        station.audio = { MockResponse.Builder().code(404).build() }
        f.settleEnd()
        assertEquals(rows.last(), f.player.currentMediaItem)
        assertEquals(2, station.ranked.size)
        assertEquals(4, station.ranked.last().getJSONArray("excludeMbids").length())
        assertEquals(listOf(0, 1, 2, 3), station.streamed.toList())
        assertTrue(f.app.previewRequests.isEmpty())
        assertTrue(f.hw.previewLoads.isEmpty())
    }

    @Test fun discoveryRadioFreshContextBeforeFirstNativePlayWins() = Fixture().use { f ->
        Station(f)
        f.chooseEnd(EndOfQueue.DiscoveryRadio)
        val rows = f.libraryQueue()
        var newer: (() -> Boolean)? = null
        val listener = object : Player.Listener {
            override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
                if (playWhenReady && f.player.parkedQueue != null) newer = f.graph.contextStarts.captureRead()
            }
        }
        f.player.addListener(listener)
        try {
            f.finishSong()
            f.drain("first native Play decision settled") { newer != null && (f.hw.empty() || f.hw.played.any { it >= 2 }) }
            assertTrue(checkNotNull(newer)())
            assertTrue(f.hw.played.none { it >= 2 })
            assertEquals(rows.last(), f.player.currentMediaItem)
            assertFalse(f.player.playWhenReady)
        } finally { f.player.removeListener(listener) }
    }

    @Test fun catalogNaturalEndAndSkipAdoptOneRevalidatedSpareAndRestoreParkedQueue() = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val parked = f.player.parkedQueue!!.position
        val first = f.graph.catalogNow.value!!
        assertEquals(listOf(0, 1), station.streamed.toList()); assertTrue(station.checked.isEmpty())
        assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
        assertEquals(SONG, station.ranked.first().getString("seedMbid"))
        f.hw.eof(2); station.staged(1)
        assertEquals(listOf(1), station.checked.toList())
        assertEquals(listOf(0, 1, 2), station.streamed.toList())
        val current = f.graph.catalogNow.value!!
        f.graph.catalogListening!!.skip(first)
        assertSame(current, f.graph.catalogNow.value)
        f.graph.catalogListening!!.skip(current); f.graph.catalogListening!!.skip(current)
        station.staged(2)
        assertEquals(listOf(1, 2), station.checked.toList())
        assertEquals(listOf(2, 3, 2), f.hw.played.filter { it >= 2 })
        assertEquals(listOf(0, 1, 2, 3), station.streamed.toList())
        assertTrue(f.completed.isEmpty())
        assertTrue(f.app.wirePaths.none { it.endsWith("/save") || it.endsWith("/preview") || it.endsWith("/plays") })
        f.graph.catalogListening!!.exit(f.graph.catalogNow.value!!)
        f.drain("both temporary assignments drained") { f.hw.empty() && f.projection.state.value.source == PlaybackSource.Queue }
        assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        assertEquals(1, f.player.currentMediaItemIndex); assertEquals(parked, f.player.currentPosition)
        assertFalse(f.player.playWhenReady); assertNull(f.graph.catalogNow.value)
        assertTrue(f.player.shuffleModeEnabled); assertEquals(Player.REPEAT_MODE_ALL, f.player.repeatMode)
    }

    @Test fun catalogEndCannotPutTheNewSongBackIntoBuffering() = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val advance = checkNotNull(f.player.onCatalogEnd)
        var installed = false
        f.player.onCatalogEnd = { occurrence ->
            val requested = advance(occurrence)
            assertTrue(requested)
            // Let the real source check and deck change finish before this callback returns.
            f.drain("successor installed inside end dispatch") { f.graph.catalogNow.value?.song?.mbid == station.ids[1] }
            installed = true
            requested
        }
        f.hw.eof(2)
        f.drain("end dispatch returned") { installed }
        assertFalse("the old EOF cannot own the new song", f.player.awaitingCatalog)
        station.staged(1)
        assertEquals(listOf(1), station.checked.toList())
        assertEquals(listOf(2, 3), f.hw.played.filter { it >= 2 })
        assertEquals(rows, f.player.parkedQueue!!.items)
    }

    @Test fun catalogEndCannotPutTheRestoredQueueBackIntoBuffering() = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val advance = checkNotNull(f.player.onCatalogEnd)
        f.player.onCatalogEnd = { occurrence ->
            val requested = advance(occurrence)
            assertTrue(requested)
            f.player.stop()
            requested
        }
        f.hw.eof(2)
        f.drain("queue restored during end dispatch") { f.hw.empty() && f.player.parkedQueue == null }
        assertFalse("Stop retired the pending catalog end", f.player.awaitingCatalog)
        assertEquals(Player.STATE_IDLE, f.player.playbackState)
        assertEquals(rows.last(), f.player.currentMediaItem)
        assertFalse(f.player.playWhenReady)
    }

    @Test fun catalogPauseInsideEndDispatchWaitsForExplicitResume() = Fixture().use { f ->
        f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val advance = checkNotNull(f.player.onCatalogEnd)
        val release = CountDownLatch(1)
        station.beforeCheck = { check(release.await(10, TimeUnit.SECONDS)) }
        f.player.onCatalogEnd = { occurrence ->
            try {
                advance(occurrence).also { assertTrue(it); f.player.pause() }
            } finally { release.countDown() }
        }
        f.hw.eof(2)
        f.drain("Pause cancels the standby") { !f.player.playWhenReady && f.hw.identity(3) == 0L }
        assertEquals(Player.STATE_READY, f.player.playbackState)
        assertTrue(f.player.awaitingCatalog)
        assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
        f.player.play(); station.staged(1)
        assertEquals(listOf(2, 3), f.hw.played.filter { it >= 2 })
    }

    @Test fun catalogRefusedEnqueueKeepsStagedSuccessorForNaturalEnd() = stagedAfterCommand(enqueue = true)

    @Test fun catalogRedundantPlayKeepsStagedSuccessorForSkip() = stagedAfterCommand(enqueue = false)

    private fun stagedAfterCommand(enqueue: Boolean) = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val first = f.graph.catalogNow.value!!
        f.drain("sealed standby waiting for demand") { f.pendingPreview() != null && f.pendingInput().onStandbyCancelled != null }
        val spare = f.hw.identity(3)
        val command = f.graph.contextStarts.observeIntent()
        if (enqueue) {
            val track = Track(TrackId(3), "Manual", durationMs = 6000)
            f.graph.rememberTracks(listOf(track)); f.projection.enqueue(track, next = true)
        } else f.controller.play()
        f.drain("service handled the command and the controller settled") {
            !command() && f.controller.mediaItemCount == 1 && f.controller.currentMediaItem?.mediaId == first.occurrence
        }
        assertEquals(rows, f.player.parkedQueue!!.items)
        assertTrue(f.player.isPlaying); assertEquals(first.occurrence, f.graph.catalogNow.value?.occurrence)
        if (enqueue) f.hw.eof(2) else f.graph.catalogListening!!.skip(f.graph.catalogNow.value!!)
        f.drain("station advanced or exited") { f.graph.catalogNow.value?.occurrence != first.occurrence }
        assertEquals(station.ids[1], f.graph.catalogNow.value?.song?.mbid)
        station.staged(1)
        assertEquals(spare, f.hw.identity(3)); assertEquals(listOf(1), station.checked.toList())
        assertEquals(listOf(0, 1, 2), station.streamed.toList())
        assertEquals(rows, f.player.parkedQueue!!.items)
    }

    @Test fun catalogFocusGainAfterNaturalEndCannotPlayTheParkedQueue() = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val first = f.graph.catalogNow.value!!
        val played = f.hw.played.toList()
        val focus = checkNotNull(Shadows.shadowOf(f.app.getSystemService(AudioManager::class.java)).lastAudioFocusRequest).listener
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        try {
            station.beforeCheck = { entered.countDown(); check(release.await(10, TimeUnit.SECONDS)) }
            f.hw.cursor(2, 104); f.hw.eof(2)
            f.drain("positive final cursor with the standby check held") {
                entered.count == 0L && f.player.currentPosition > 0 && f.player.playbackState == Player.STATE_BUFFERING
            }
            focus.onAudioFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT)
            assertFalse(f.player.playWhenReady)
            focus.onAudioFocusChange(AudioManager.AUDIOFOCUS_GAIN)
            assertFalse("focus gain must not play the parked Library", f.player.playWhenReady)
            release.countDown()
            f.drain("unheard copy retired") { f.pendingPreview() == null && f.hw.identity(3) == 0L }
            f.settled()
            assertEquals(played, f.hw.played.toList()); assertFalse(f.player.playWhenReady)
            assertEquals(first.occurrence, f.graph.catalogNow.value?.occurrence)
            assertEquals(rows, f.player.parkedQueue!!.items)
            f.projection.toggle(); station.staged(1)
            assertEquals(listOf(1, 1), station.checked.toList())
            assertEquals(listOf(2, 3), f.hw.played.filter { it >= 2 })
        } finally { release.countDown() }
    }

    @Test fun catalogExitDuringTransientLossDoesNotGiveFocusGainToTheQueue() = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val focus = checkNotNull(Shadows.shadowOf(f.app.getSystemService(AudioManager::class.java)).lastAudioFocusRequest).listener
        focus.onAudioFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT)
        assertFalse(f.player.playWhenReady)
        f.graph.catalogListening!!.exit(f.graph.catalogNow.value!!)
        f.drain("queue restored after interrupted exit") { f.hw.empty() && f.player.parkedQueue == null }
        focus.onAudioFocusChange(AudioManager.AUDIOFOCUS_GAIN)
        assertFalse("resume belongs to the interrupted occurrence", f.player.playWhenReady)
        assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
    }

    @Test fun catalogReturnKeepsTheNewerPagedLibraryTap() = libraryTapDuringCatalogReturn()
    @Test fun catalogReturnKeepsTheNewerLibraryTapDuringStaging() = libraryTapDuringCatalogReturn(holdStaging = true)
    @Test fun catalogReturnDoesNotExcuseAnotherSelectionAndBack() = libraryTapDuringCatalogReturn(changeSelection = true)

    @Test fun catalogReturnBeforeControllerPublicationKeepsTheNewerTap() = libraryTapDuringCatalogReturn(beforeProjection = true)
    @Test fun catalogReturnBeforeControllerPublicationDoesNotExcuseAnotherSelectionAndBack() =
        libraryTapDuringCatalogReturn(beforeProjection = true, changeSelection = true)

    @Test fun oneShotRejectionPreservesANewerPagedLibraryTap() = libraryTapDuringCatalogReturn(rejectOne = true)
    @Test fun oneShotRejectionWhileStagingPreservesTheNewerTap() =
        libraryTapDuringCatalogReturn(rejectOne = true, holdStaging = true)
    @Test fun oneShotRejectionCannotExcuseAnotherSelectionAndBack() =
        libraryTapDuringCatalogReturn(rejectOne = true, changeSelection = true)

    private fun libraryTapDuringCatalogReturn(changeSelection: Boolean = false, holdStaging: Boolean = false,
        beforeProjection: Boolean = false, rejectOne: Boolean = false) = Fixture().use { f ->
        val store = ViewModelStore()
        val page = LibraryPageGate("", 100, 100)
        f.app.libraryGates += page
        val checking = CountDownLatch(1); val release = CountDownLatch(1)
        try {
            val model = f.libraryModel(store, 501)
            val shown = model.library.value.rows
            f.drain("Library scan held at the second page") { page.entered.count == 0L }
            f.projection.playContext(shown.take(3), 1)
            f.drain("ordinary queue playing") { f.player.isPlaying && model.playback.value.queue.size == 3 }
            val parked = model.playback.value.queue
            val station = Station(f)
            if (rejectOne) {
                val song = catalogSong(station.entry(0))
                assertTrue(f.await(f.jobs.async { f.projection.startCatalog(f.scope, CatalogPlay.One(song)) { true } }))
                f.drain("one catalog song playing") { f.hw.isPlaying(2) && model.playback.value.source == PlaybackSource.DiscoveryPreview }
                val copy = checkNotNull(song.copy)
                f.app.catalogReply = { request ->
                    when (request.url.pathSegments.last()) {
                        "reject" -> {
                            checking.countDown(); check(release.await(10, TimeUnit.SECONDS))
                            catalogJSON("""{"mbid":"${copy.recording.value}","sourceId":"${copy.sourceId}","rejected":true}""")
                        }
                        "sources" -> catalogJSON(catalogSources("", station.entry(0).replace(
                            """"sourceId":"${copy.sourceId}","canSave":true""", """"canSave":false""")))
                        else -> error("Unexpected catalog operation")
                    }
                }
                f.graph.catalogEdits.reject(f.scope, CatalogSource(copy, CatalogMatch.Authorized, null, null, true)) { true }
                f.drain("Wrong version sent before the Library tap") { checking.count == 0L }
            } else {
                assertTrue(f.await(station.start())); station.staged(0)
                station.beforeCheck = { checking.countDown(); check(release.await(10, TimeUnit.SECONDS)) }
                f.hw.eof(2)
                f.drain("radio waiting for the next source at EOF") {
                    checking.count == 0L && f.player.awaitingCatalog && f.graph.catalogNow.value?.advancing == true
                }
            }
            val jobs = model.viewModelScope.coroutineContext.job
            val before = jobs.children.toSet()
            model.play(8, shown)
            val tap = jobs.children.single { it !in before }
            assertFalse(tap.isCompleted); assertEquals(1L, page.release.count)
            fun restoreQueue() {
                release.countDown()
                f.drain("catalog released and exact paused queue projected") {
                    f.hw.empty() && f.graph.catalogNow.value == null && !f.player.playWhenReady &&
                        model.playback.value.let { it.source == PlaybackSource.Queue && !it.playRequested &&
                            it.queue == parked && it.selectedOccurrence == parked[1].occurrenceId }
                }
                if (rejectOne) assertEquals(MutationOutcome.Confirmed, f.graph.catalogEdits.state.value?.outcome)
                else assertEquals(listOf(1), station.checked.toList())
                assertEquals(listOf(0, 2), f.hw.played.toList())
            }
            fun changeAndReturn() {
                // Change only the player's selection, without a newer controller command masking the ABA.
                for (index in listOf(2, 1)) {
                    f.player.seekTo(index, 0)
                    f.drain("different occurrence projected at $index") { model.playback.value.selectedOccurrence == parked[index].occurrenceId }
                }
            }
            val lock = checkNotNull(QueueSnapshotStore::class.java.getDeclaredField("lock").apply { isAccessible = true }.get(null))
            if (beforeProjection) {
                val capture = checkNotNull(f.graph.library.capturePlayback(shown, 8))
                val scan = ProductViewModel::class.java.getDeclaredField("libraryScan").apply { isAccessible = true }.get(model)
                @Suppress("UNCHECKED_CAST")
                val result = scan.javaClass.getDeclaredField("result").apply { isAccessible = true }.get(scan) as CompletableDeferred<List<Track>?>
                var staged = false
                val listener = object : Player.Listener {
                    override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                        if (mediaItem?.mediaId != parked[1].occurrenceId || staged) return
                        // Deliver the real completed scan before Media3 posts the restored selection.
                        assertNull(f.graph.catalogNow.value)
                        page.release.countDown()
                        val rows = runBlocking { withTimeout(5000) {
                            while (f.graph.library.preparedPlayback(capture) == null) delay(1)
                            checkNotNull(f.graph.library.preparedPlayback(capture))
                        } }
                        assertEquals(501, rows.size)
                        assertEquals(PlaybackSource.DiscoveryPreview, model.playback.value.source)
                        assertTrue(result.complete(rows))
                        staged = f.graph.contextStarts.captureDelivery()()
                    }
                }
                synchronized(lock) {
                    f.player.addListener(listener)
                    try { restoreQueue() } finally { f.player.removeListener(listener) }
                    assertTrue("tap reached staging before restore publication", staged)
                    if (changeSelection) changeAndReturn()
                }
            } else if (holdStaging) {
                synchronized(lock) {
                    page.release.countDown()
                    f.drain("complete Library metadata waiting to stage") { f.graph.contextStarts.captureDelivery()() }
                    restoreQueue()
                    assertFalse(tap.isCompleted)
                }
            } else {
                restoreQueue()
                if (changeSelection) changeAndReturn()
                assertFalse(tap.isCompleted); assertEquals(1L, page.release.count)
                page.release.countDown()
            }
            f.drain("paged Library tap settled") { tap.isCompleted }
            if (changeSelection) {
                assertEquals(parked, model.playback.value.queue)
                assertEquals(parked[1].occurrenceId, f.player.currentMediaItem?.mediaId)
                assertFalse(f.player.playWhenReady)
                assertEquals(listOf(0, 2), f.hw.played.toList())
            } else {
                assertEquals("newer tap installs the complete Library", 501, f.player.mediaItemCount)
                f.drain("tapped row plays on its first request") { f.player.isPlaying && f.hw.isPlaying(0) && model.playback.value.queue.size == 501 }
                val row = model.playback.value.queue[8]
                assertEquals(18L, row.trackId)
                assertEquals(row.occurrenceId, f.player.currentMediaItem?.mediaId)
                assertEquals(listOf(0, 2, 0), f.hw.played.toList())
            }
        } finally { release.countDown(); page.release.countDown(); store.clear() }
    }

    @Test fun catalogStagedSuccessorCannotOvertakeAnExplicitOwnedSelectionStillReading() = ownedSelectionDuringRadio(reject = false)
    @Test fun catalogLateWrongVersionStopsOnlyTheRejectedCopyDuringOwnedLookup() = ownedSelectionDuringRadio(reject = true)

    private fun ownedSelectionDuringRadio(reject: Boolean) = Fixture().use { f ->
        f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        f.drain("sealed standby waiting for demand") { f.pendingPreview() != null && f.pendingInput().onStandbyCancelled != null }
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        val rejecting = CountDownLatch(1); val confirm = CountDownLatch(1)
        val copy = f.graph.catalogNow.value!!.song.copy!!
        val server = f.app.fixture.server
        val original = server.dispatcher
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.url.encodedPath.endsWith("/reject")) {
                    rejecting.countDown(); check(confirm.await(10, TimeUnit.SECONDS))
                    return catalogJSON("""{"mbid":"${copy.recording.value}","sourceId":"${copy.sourceId}","rejected":true}""")
                }
                if (request.url.encodedPath.endsWith("/${copy.recording.value}/sources")) {
                    val removed = station.entry(0).replace(""""sourceId":"${copy.sourceId}","canSave":true""", """"canSave":false""")
                    return catalogJSON(catalogSources("", removed))
                }
                if (request.url.queryParameter("fields")?.contains("mb_recording_id") != true) return original.dispatch(request)
                entered.countDown(); check(release.await(10, TimeUnit.SECONDS))
                return catalogJSON(ownedJson(100))
            }
        }
        try {
            val first = f.graph.catalogNow.value!!
            if (reject) {
                f.graph.catalogEdits.reject(f.scope, CatalogSource(copy, CatalogMatch.Authorized, null, null, true)) { true }
                f.drain("Wrong version sent") { rejecting.count == 0L }
            }
            val start = f.jobs.async(start = CoroutineStart.UNDISPATCHED) {
                f.projection.startCatalog(f.scope, CatalogPlay.One(catalogSong(ownedEntry()))) { true }
            }
            f.drain("owned track read entered") { entered.count == 0L }
            if (reject) {
                assertTrue(f.hw.isPlaying(2))
                confirm.countDown()
                f.drain("confirmed copy stopped before lookup returns") {
                    f.graph.catalogEdits.state.value?.outcome == MutationOutcome.Confirmed &&
                        !f.player.playWhenReady && f.hw.empty() && f.graph.catalogNow.value == null
                }
                assertEquals(1L, release.count)
            } else f.hw.eof(2)
            f.drain("outgoing occurrence ended") { f.graph.catalogNow.value?.occurrence != first.occurrence }
            assertNull(f.graph.catalogNow.value); assertTrue(station.checked.isEmpty())
            release.countDown(); assertTrue(f.await(start))
            f.drain("owned selection accepted") { f.player.isPlaying && f.hw.isPlaying(0) && f.projection.state.value.title == "Saved Beacon" }
            f.settled()
            assertEquals(listOf(0, 2, 0), f.hw.played.toList())
        } finally { confirm.countDown(); release.countDown() }
    }

    @Test fun catalogRejectionBeatsAnOlderPositiveSourceReplyHeldAcrossTheEdit() = Fixture().use { f ->
        f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        val old = checkNotNull(f.app.catalogReply)
        val copy = catalogSong(station.entry(1)).copy!!
        val removed = station.entry(1).replace(""""sourceId":"${copy.sourceId}","canSave":true""", """"canSave":false""")
        f.app.catalogReply = { request ->
            when {
                request.url.encodedPath.endsWith("/reject") -> catalogJSON(
                    """{"mbid":"${copy.recording.value}","sourceId":"${copy.sourceId}","rejected":true}""")
                request.url.encodedPath.endsWith("/${copy.recording.value}/sources") && entered.count == 0L ->
                    catalogJSON(catalogSources("", removed))
                else -> old(request)
            }
        }
        try {
            station.beforeCheck = { if (it == 1) { entered.countDown(); check(release.await(10, TimeUnit.SECONDS)) } }
            f.hw.eof(2); f.drain("old authorization in flight") { entered.count == 0L }
            val source = CatalogSource(copy, CatalogMatch.Authorized, null, null, true)
            f.graph.catalogEdits.reject(f.scope, source) { true }
            f.drain("source rejection observed") { f.graph.catalogEdits.state.value?.outcome == MutationOutcome.Confirmed }
            release.countDown()
            f.drain("handoff complete") { f.graph.catalogNow.value?.song?.mbid != station.ids[0] }
            assertEquals(station.ids[2], f.graph.catalogNow.value?.song?.mbid)
            assertEquals(listOf(1, 2), station.checked.toList())
        } finally { release.countDown() }
    }

    @Test fun catalogRefusesExcerptAndBadDecodedExtentBeforeChangingOrdinaryPlayback() = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        station.audio = { index -> when (index) {
            0 -> catalogAudio(station.ids[index], station.sources[index]).setHeader("X-SoundQ-Preview-Length", "excerpt").build()
            1 -> catalogAudio(station.ids[index], station.sources[index]).setHeader("X-SoundQ-Preview-Frames", 4607).build()
            2 -> catalogAudio(station.ids[index], station.sources[0]).build()
            else -> MockResponse.Builder().code(404).build()
        } }
        assertFalse(f.await(station.start()))
        assertEquals(listOf(0, 1, 2, 3), station.streamed.toList())
        assertTrue(f.player.isPlaying); assertNull(f.graph.catalogNow.value)
        assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        assertTrue(f.hw.played.none { it >= 2 }); assertTrue(f.completed.isEmpty())
    }

    @Test fun catalogRevokedNextSkipsWithoutPlayingAndManualSelectionWinsDuringRecheck() = Fixture().use { f ->
        f.ordinary(); val station = Station(f)
        station.revoked += 1
        assertTrue(f.await(station.start())); station.staged(0)
        f.hw.eof(2)
        f.drain("third after revoked second") {
            f.graph.catalogNow.value?.song?.mbid == station.ids[2] && f.player.isPlaying && f.hw.previewLoads.size == 4 && f.hw.previewOpened.size == 2
        }
        assertEquals(listOf(1, 2), station.checked.toList()); assertEquals(listOf(2, 3), f.hw.played.filter { it >= 2 })
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        try {
            station.beforeCheck = { entered.countDown(); release.await(10, TimeUnit.SECONDS) }
            f.graph.catalogListening!!.skip(f.graph.catalogNow.value!!)
            f.drain("fourth revalidation entered") { entered.count == 0L }
            val manual = Track(TrackId(7), "Manual", durationMs = 6000)
            f.graph.rememberTracks(listOf(manual)); f.projection.playContext(listOf(manual), 0)
            f.drain("new manual owner") { f.player.isPlaying && f.projection.state.value.title == "Manual" }
            release.countDown(); f.settled()
            assertNull(f.graph.catalogNow.value); assertEquals(listOf(2, 3), f.hw.played.filter { it >= 2 })
            assertEquals("Manual", f.projection.state.value.title)
        } finally { release.countDown() }
    }

    @Test fun catalogPauseReleasesUnheardCopyResumeRestagesItAndExitCancelsHeldCheck() = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val service = f.graph.catalogListening!!
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        try {
            station.beforeCheck = { entered.countDown(); release.await(10, TimeUnit.SECONDS) }
            service.skip(f.graph.catalogNow.value!!)
            f.drain("pending verification entered") { entered.count == 0L }
            f.projection.pause()
            f.drain("pause releases the withheld standby without advancing") {
                !f.player.playWhenReady && f.hw.identity(3) == 0L && f.graph.catalogNow.value?.advancing == false
            }
            assertEquals(listOf(2), f.hw.played.filter { it >= 2 }); assertEquals(1, f.hw.previewOpened.size)
            release.countDown(); f.projection.toggle(); station.staged(0)
            assertEquals(listOf(0, 1, 1), station.streamed.toList())
            val nextCheck = CountDownLatch(1); val unblock = CountDownLatch(1)
            try {
                station.beforeCheck = { nextCheck.countDown(); unblock.await(10, TimeUnit.SECONDS) }
                f.hw.eof(2)
                f.drain("natural handoff waiting for authority") { nextCheck.count == 0L && f.player.playbackState == Player.STATE_BUFFERING }
                service.exit(f.graph.catalogNow.value!!)
                f.drain("exit while verification still held") { f.hw.empty() && f.player.parkedQueue == null && !f.player.playWhenReady }
                assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
                assertNull(f.graph.catalogNow.value); assertTrue(f.hw.played.none { it == 3 })
            } finally { unblock.countDown() }
        } finally { release.countDown() }
    }

    @Test fun catalogFailedFreshChoiceCannotLeaveAnEndedStationWaitingOrReviveItsSpare() = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val entered = CountDownLatch(1); val release = CountDownLatch(1)
        try {
            station.beforeCheck = { entered.countDown(); release.await(10, TimeUnit.SECONDS) }
            f.hw.eof(2)
            f.drain("old station held at its natural end") { entered.count == 0L && f.player.playbackState == Player.STATE_BUFFERING }
            station.audio = { MockResponse.Builder().code(404).build() }
            val fresh = f.jobs.async(start = CoroutineStart.UNDISPATCHED) {
                f.projection.startCatalog(f.scope, CatalogPlay.One(catalogSong(station.entry(3)))) { true }
            }
            assertFalse(f.await(fresh))
            f.drain("old station released independently of stale check") { f.hw.empty() && !f.player.playWhenReady && f.graph.catalogNow.value == null }
            release.countDown(); f.settled()
            assertEquals(listOf(0, 1, 3), station.streamed.toList())
            assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
            assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        } finally { release.countDown() }
    }

    @Test fun catalogExhaustedRevalidationRestoresWithoutRepeatingOrFallingBack() = Fixture().use { f ->
        val rows = f.ordinary(); val station = Station(f)
        station.revoked.addAll(listOf(1, 2, 3))
        assertTrue(f.await(station.start())); station.staged(0)
        f.hw.eof(2)
        f.drain("all alternatives unavailable") { f.graph.catalogNow.value == null && f.hw.empty() && !f.player.playWhenReady }
        assertEquals(listOf(0, 1, 2, 3), station.streamed.toList())
        assertEquals(listOf(1, 2, 3), station.checked.toList())
        assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
        assertEquals(2, station.ranked.size)
        assertEquals(4, station.ranked.last().getJSONArray("excludeMbids").length())
        assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        assertTrue(f.completed.isEmpty())
    }

    @Test fun catalogLogoutDrainsEvenWithFullStandbyPrepared() = Fixture().use { f ->
        f.ordinary(); val station = Station(f)
        assertTrue(f.await(station.start())); station.staged(0)
        val captured = f.graph.catalogNow.value!!
        f.graph.session.accept(f.graph.session.beginIntent(), SecretTokens("b", "r-b", "other"))
        f.graph.catalogListening!!.skip(captured)
        f.drain("temporary audio and stale queue retired") { f.hw.empty() && f.graph.catalogNow.value == null && f.player.mediaItemCount == 0 }
        assertTrue(station.checked.isEmpty()); assertEquals(listOf(2), f.hw.played.filter { it >= 2 })
    }

    @Test fun wholeSongShowsItsLengthAndSeeksBeforeTheDownloadEnds() {
        Fixture().use { f ->
            val rows = f.ordinary()
            f.app.previewFrames = 240L * 44_100
            f.hw.previewStillGrowing = true
            assertTrue(f.await(f.preview("A")))
            f.drain("song length published while its end is unknown") {
                f.projection.state.value.let { it.title == "A" && it.isPlaying && it.durationMs == 240_000L }
            }
            val item = f.player.currentMediaItem
            val parked = checkNotNull(f.player.parkedQueue).position
            val forward = 180_000L
            val backward = 20_000L
            val sentAt = SystemClock.elapsedRealtime()
            f.projection.seek(forward)
            f.drain("forward seek acknowledged") {
                f.player.pendingSeekMs == null && f.player.currentPosition == forward && f.projection.state.value.positionMs == forward
            }
            f.hw.holdSeek = true
            f.projection.seek(backward)
            f.drain("held seek entered") { f.hw.heldSeekSamples.isNotEmpty() }
            // Sample the playing controller between receipts. Media3 extrapolates; the deck does not.
            f.projection.usePlayAlongClock(f, true)
            f.main.idle()
            f.projection.usePlayAlongClock(f, false)
            assertEquals(backward, f.player.pendingSeekMs)
            assertTrue(f.hw.heldSeekSamples.all { it.position == forward })
            assertEquals(forward, f.player.currentPosition)
            val projected = f.projection.state.value.positionMs
            assertEquals(f.controller.currentPosition, projected)
            val elapsed = SystemClock.elapsedRealtime() - sentAt
            assertTrue("projected $projected after $elapsed ms while seeking back", projected - forward in 0L..elapsed)
            f.hw.holdSeek = false
            f.hw.acknowledgeHeldSeek()
            f.drain("backward seek acknowledged") {
                f.player.pendingSeekMs == null && f.player.currentPosition == backward && f.projection.state.value.positionMs == backward
            }
            assertSame(item, f.player.currentMediaItem)
            assertTrue(f.player.isPlaying)
            assertEquals(1, f.hw.previewLoads.size)
            assertEquals(parked, checkNotNull(f.player.parkedQueue).position)
            assertFalse(f.player.isCommandAvailable(Player.COMMAND_SEEK_TO_NEXT))
            f.controller.stop()
            f.drain("queue restored") { f.hw.empty() && f.projection.state.value.source == PlaybackSource.Queue }
            assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
            assertEquals(parked, f.player.currentPosition)
            assertTrue(f.completed.isEmpty())
        }
    }

    @Test fun tappingAnotherSongWhileOneWaitsForItsDownloadPlaysTheNewOne() {
        Fixture().use { f ->
            val rows = f.ordinary()
            f.app.previewFrames = 240L * 44_100
            f.hw.previewStillGrowing = true
            f.hw.previewStarved = true
            f.app.holdPreviewTail = CountDownLatch(1)
            try {
                assertTrue(f.await(f.preview("A")))
                f.drain("A waits for its download") { f.player.isPlaying && f.hw.fillsWaiting == 1 }
                val parked = checkNotNull(f.player.parkedQueue).position
                val first = f.hw.previewLoads.single()
                assertTrue(f.await(f.preview("B")))
                f.drain("B plays") { f.projection.state.value.let { it.title == "B" && it.isPlaying } }
                f.drain("A is fully released") { f.hw.identity(first.deck) != first.generation }
                assertTrue(first.source.awaitBytes(0) < 0)
                assertNull(f.player.playerError)
                assertEquals(parked, checkNotNull(f.player.parkedQueue).position)
                f.controller.stop()
                f.drain("queue restored") { f.hw.empty() && f.projection.state.value.source == PlaybackSource.Queue }
                assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
                assertEquals(parked, f.player.currentPosition)
            } finally { f.app.holdPreviewTail?.countDown() }
        }
    }

    @Test fun aSongThatRunsDryWaitsForACushionAndShowsThatItIsWaiting() = songRunsDry(silent = true)
    @Test fun aPollThatMissedTheRendererStartsNoWait() = songRunsDry(silent = false)

    private fun songRunsDry(silent: Boolean) {
        Fixture().use { f ->
            f.ordinary()
            f.app.previewFrames = 240L * 44_100 // 8,192 bytes last 240 seconds, so 60 bytes are under two seconds.
            f.hw.previewStillGrowing = true
            f.hw.previewStarved = true
            // Don't let a startup poll mistake a speculative read for the underrun we're about to test.
            val refill = CountDownLatch(1)
            f.hw.firstRefill = refill
            val body = SteppedPreviewBody(60, 600)
            f.app.previewBody = body
            try {
                assertTrue(f.await(f.preview("A")))
                val transfer = f.hw.previewLoads.single().source
                f.drain("A started") { f.player.isPlaying }
                refill.countDown()
                f.drain("A plays and wants more") { f.player.isPlaying && f.hw.fillsWaiting == 1 && transfer.waitingForFile }
                fun received() = transfer.javaClass.getDeclaredField("available").apply { isAccessible = true }.getLong(transfer)
                synchronized(f.hw) { // one poll must see both
                    f.hw.coherent = silent
                    f.hw.holdPreview = true // its audio is used up, if the poll can tell
                }
                f.drain("the wait is shown") { f.projection.state.value.let { it.preparing && !it.isPlaying && it.error == null } }
                body.steps[0].countDown()
                f.drain("a little more audio arrived") { received() == 4_156L }
                if (!silent) { assertEquals(4_156L, transfer.awaitBytes(4_100)); return }
                assertEquals("one more second must not start playback", 4_096L, transfer.awaitBytes(4_100))
                assertTrue(transfer.waitingForFile)
                assertTrue("a wait the user started offers Pause", f.projection.state.value.waitingToPlay)
                f.controller.pause()
                f.drain("paused while waiting") { f.projection.state.value.let { it.preparing && !it.playRequested } }
                assertFalse("a paused wait offers Play", f.projection.state.value.waitingToPlay)
                f.controller.play()
                f.drain("waiting to play again") { f.projection.state.value.waitingToPlay }
                body.steps[1].countDown()
                f.drain("the cushion arrived") { transfer.awaitBytes(4_100) == 4_756L }
                f.hw.holdPreview = false
                f.drain("A plays on") { f.projection.state.value.let { it.title == "A" && it.isPlaying && !it.preparing } }
            } finally { refill.countDown(); body.steps.forEach { it.countDown() } }
        }
    }

    /** The Library queue is parked at 321 ms and song A plays at 2,500 ms on deck 2. */
    private fun playingSong(test: (Fixture, List<MediaItem>) -> Unit) = Fixture().use { f ->
        val rows = f.ordinary()
        assertTrue(f.await(f.preview("A")))
        f.drain("A playing") { f.player.isPlaying && f.hw.isPlaying(2) }
        f.hw.cursor(2, 2_500)
        f.drain("A moved on") { f.player.currentPosition == 2_500L }
        test(f, rows)
        assertEquals("A is never fetched again", 1, f.app.previewRequests.count { it == f.app.expectedPreview("A", "a") })
        assertTrue(f.completed.isEmpty())
    }

    private fun Fixture.pausedInPlace(label: String) {
        drain("$label: paused") { !player.playWhenReady && !player.isPlaying && !hw.isPlaying(2) }
        settled()
        projection.state.value.let {
            assertEquals(label, PlaybackSource.DiscoveryPreview to "A", it.source to it.title)
            assertFalse(label, it.isPlaying)
        }
        assertEquals(label, 2_500L, player.currentPosition)
        assertEquals(label, 321L, player.parkedQueue?.position)
    }

    private fun Fixture.playsOn(label: String) {
        drain("$label: plays on") { player.isPlaying && hw.isPlaying(2) && projection.state.value.isPlaying }
        assertEquals(label, 2_500L, player.currentPosition)
        assertEquals(label, 1, hw.previewLoads.size)
    }

    @Test fun aPausedSongPlaysOnFromItsPlaceAndStopStillRestoresTheQueue() = playingSong { f, rows ->
        for ((label, pause, play) in listOf<Triple<String, () -> Unit, () -> Unit>>(
            Triple("in the app", { f.projection.toggle() }, { f.projection.toggle() }),
            Triple("media controls", { f.controller.pause() }, { f.controller.play() }),
        )) {
            pause(); f.pausedInPlace(label)
            play(); f.playsOn(label)
        }
        f.controller.pause(); f.pausedInPlace("before Stop")
        f.controller.stop()
        f.drain("queue restored") { f.hw.empty() && f.player.parkedQueue == null && f.projection.state.value.title == "Next" }
        assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        assertEquals(1, f.player.currentMediaItemIndex)
        assertEquals(321L, f.player.currentPosition)
        assertEquals(Player.REPEAT_MODE_ALL, f.player.repeatMode)
        assertTrue(f.player.shuffleModeEnabled)
        assertFalse(f.player.playWhenReady)
    }

    @Test fun aCallResumesTheSongAndLosingTheHeadphonesLeavesItPaused() = playingSong { f, _ ->
        val audio = f.app.getSystemService(android.media.AudioManager::class.java)
        fun focus(change: Int) = checkNotNull(Shadows.shadowOf(audio).lastAudioFocusRequest).listener.onAudioFocusChange(change)
        focus(android.media.AudioManager.AUDIOFOCUS_LOSS_TRANSIENT); f.pausedInPlace("call")
        focus(android.media.AudioManager.AUDIOFOCUS_GAIN); f.playsOn("after the call")
        focus(android.media.AudioManager.AUDIOFOCUS_LOSS); f.pausedInPlace("another player")
        focus(android.media.AudioManager.AUDIOFOCUS_GAIN); f.pausedInPlace("no unasked resume")
        f.controller.play(); f.playsOn("asked to")
        f.app.sendBroadcast(android.content.Intent(android.media.AudioManager.ACTION_AUDIO_BECOMING_NOISY))
        f.pausedInPlace("headphones removed")
        f.controller.play(); f.playsOn("headphones back")
    }

    @Test fun losingTheAudioOutputPausesTheSongAndPlayRecoversIt() = playingSong { f, _ ->
        f.hw.latchRouteFault()
        f.drain("the lost output is reported") { f.player.playerError != null && !f.player.playWhenReady }
        assertEquals("A", f.player.mediaMetadata.title)
        f.controller.prepare(); f.controller.play() // what a media button does after an error
        f.playsOn("output back")
        assertNull(f.player.playerError)
    }

    @Test fun addingToTheQueueWhileASongIsPausedReturnsToTheQueueWithTheAddition() = playingSong { f, rows ->
        val added = Track(TrackId(3), "Added", "Fixture", durationMs = 6000)
        f.graph.rememberTracks(listOf(added))
        f.controller.pause(); f.pausedInPlace("before adding")
        f.projection.enqueue(added, next = true)
        f.drain("queue is back with the addition") { f.hw.empty() && f.player.parkedQueue == null && f.player.mediaItemCount == 3 }
        assertEquals(listOf("Ordinary", "Next", "Added"), (0 until 3).map { f.player.getMediaItemAt(it).mediaMetadata.title })
        assertEquals(rows, (0 until 2).map(f.player::getMediaItemAt))
        assertEquals(1, f.player.currentMediaItemIndex)
        assertEquals(321L, f.player.currentPosition)
        assertFalse(f.player.playWhenReady)
    }

    @Test fun anAdditionTheQueueRefusesLeavesThePausedSongAlone() = playingSong { f, rows ->
        f.controller.pause(); f.pausedInPlace("before the refused addition")
        val refused = MediaItem.Builder().setMediaId("ungranted").setUri("soundq://track/9/ungranted").build()
        assertTrue(runCatching { f.player.addMediaItem(refused); f.drain("addition refused") { true } }.isFailure)
        f.pausedInPlace("after the refused addition")
        assertEquals(rows, checkNotNull(f.player.parkedQueue).items)
    }

    @Test fun tappingAnotherSongReplacesAPausedOneAndKeepsTheSameParkedQueue() = playingSong { f, rows ->
        f.controller.pause(); f.pausedInPlace("before B")
        assertTrue(f.await(f.preview("B")))
        f.drain("B plays alone") { f.player.isPlaying && f.hw.isPlaying(3) && f.hw.identity(2) == 0L }
        f.controller.stop()
        f.drain("queue restored") { f.hw.empty() && f.player.parkedQueue == null }
        assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        assertEquals(321L, f.player.currentPosition)
    }

    @Test fun brokenSongDownloadRestoresTheQueueWithAnError() = brokenSongDownload(paused = false)
    @Test fun aSongPausedWhileItsDownloadBreaksStaysUntilPlayReportsIt() = brokenSongDownload(paused = true)

    private fun brokenSongDownload(paused: Boolean) {
        Fixture().use { f ->
            val rows = f.ordinary()
            f.hw.previewStillGrowing = true
            val release = CountDownLatch(1)
            val body = object : okio.Source {
                var sent = false
                override fun read(sink: okio.Buffer, byteCount: Long): Long {
                    if (!sent) { sent = true; sink.write(ByteArray(4_096)); return 4_096 }
                    check(release.await(10, TimeUnit.SECONDS))
                    throw java.io.IOException("fixture source ended early")
                }
                override fun timeout() = okio.Timeout.NONE
                override fun close() = Unit
            }.buffer()
            val client = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
                okhttp3.Response.Builder().request(chain.request()).protocol(okhttp3.Protocol.HTTP_1_1).code(200).message("OK")
                    .header("Content-Type", "audio/mpeg").header("Content-Length", "100000")
                    .header("X-SoundQ-Preview-Sample-Rate", "44100").header("X-SoundQ-Preview-Frames", "10584000")
                    .body(body.asResponseBody("audio/mpeg".toMediaType(), 100_000)).build()
            }.build()
            val input = DiscoveryPreviewInput(
                { client.newCall(okhttp3.Request.Builder().url("https://fixture.invalid/preview").build()) }, { false }, { true })
            val item = MediaItem.Builder().setMediaId(DISCOVERY_PREVIEW_PREFIX + "A").setUri("soundqpreview://play/A")
                .setMediaMetadata(androidx.media3.common.MediaMetadata.Builder().setTitle("A").build()).build()
            assertTrue(f.await(f.jobs.async(start = CoroutineStart.UNDISPATCHED) { f.player.prepareDiscoveryPreview(item, input, f.scope) { true } }))
            f.player.play()
            f.drain("song playing from its first bytes") { f.player.isPlaying && f.projection.state.value.title == "A" }
            val source = f.hw.previewLoads.single().source
            if (paused) {
                f.controller.pause()
                f.drain("song paused") { !f.player.playWhenReady && !f.hw.isPlaying(2) }
            }
            release.countDown()
            if (paused) {
                f.drain("the drop is known") { source.awaitBytes(5_000) < 0 }
                f.settled()
                assertTrue(f.player.parkedQueue != null && f.player.playerError == null)
                f.controller.play()
            }
            f.drain("queue restored after the drop") { f.hw.empty() && f.player.parkedQueue == null && f.player.playerError != null }
            assertEquals("Preview stopped. Tap the song to try again.", f.player.playerError?.message)
            assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
            assertFalse(f.player.playWhenReady)
            assertTrue(f.graph.directory.listFiles().orEmpty().none { it.name.startsWith("callback-") })
        }
    }

    @Test fun heldHandoffPauseSurvivesImmediateStopAndPublishesExactCursor() {
        Fixture().use { f ->
            val rows = f.ordinary()
            f.hw.holdPause = true
            val a = f.preview("A")
            f.drain("handoff Pause entered") { f.hw.pauseRequests > 0 }
            f.player.stop()
            f.hw.applyHeldPause(777)
            f.drain("handoff resources retired") { a.isCompleted && f.hw.empty() }
            assertEquals("Stop must not restore the earlier moving poll", 777L, f.player.currentPosition)
            f.drain("matching restored controller cursor") { f.projection.state.value.positionMs == 777L }
            assertEquals(rows, (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
            assertEquals(1, f.player.currentMediaItemIndex)
            assertEquals(Player.REPEAT_MODE_ALL, f.player.repeatMode)
            assertTrue(f.player.shuffleModeEnabled)
            assertFalse(f.player.playWhenReady)
            assertTrue(f.hw.played.none { it >= 2 })
            assertTrue(f.completed.isEmpty())
            f.player.prepare(); f.player.play()
            f.drain("first explicit replay") { f.player.isPlaying }
            assertEquals(777L, f.hw.ordinaryLoads.last())
        }
    }

    @Test fun refusedHandoffPauseCannotAuthorizePreviewPlayEvenAfterSuccessfulUnload() {
        Fixture().use { f ->
            f.ordinary(); f.hw.refusePause = true
            val result = f.preview("A")
            f.drain("handoff retired ordinary deck") { result.isCompleted && f.hw.pauseRequests > 0 && f.hw.identity(0) == 0L }
            assertTrue("unload is not a Pause receipt", f.hw.played.none { it >= 2 })
            f.drain("refusal settled") { f.player.playerError != null && f.hw.empty() }
            assertEquals(321L, f.player.currentPosition)
            assertFalse(f.player.playWhenReady)
        }
    }

    @Test fun olderNaturalEofCannotRetireEnteredNewerPreview() {
        Fixture().use { f ->
            f.ordinary()
            assertTrue(f.await(f.preview("A")))
            f.drain("A playing and published") { f.player.isPlaying && f.hw.played.contains(2) && f.projection.state.value.title == "A" }
            f.hw.holdPreview = true
            val b = f.preview("B")
            f.drain("B entered spare deck") { f.hw.identity(3) != 0L && f.hw.previewOpened.contains(3) }
            f.hw.eof(2)
            f.drain("A EOF drained and restored the ordinary controller selection") {
                f.hw.identity(2) == 0L && f.projection.state.value.title == "Next"
            }
            f.hw.holdPreview = false
            assertTrue("A EOF must not consume B's intent", f.await(b))
            f.drain("B playing") { f.player.isPlaying && f.player.mediaMetadata.title == "B" }
            assertEquals(listOf(0, 2, 3), f.hw.played.toList())
            assertTrue(f.completed.isEmpty())
        }
    }

    @Test fun pendingPreviewSurvivesSaveCollectorWithMovingQueue() = pendingPreviewSurvivesSaveCollector(moving = true)
    @Test fun pendingPreviewSurvivesSaveCollectorWithPausedQueue() = pendingPreviewSurvivesSaveCollector(moving = false)

    @Config(shadows = [OrdinaryAssignmentSample::class])
    @Test fun pendingPreviewSurvivesSaveCommittedDuringOrdinaryPoll() =
        pendingPreviewSurvivesSaveCollector(moving = false, releaseDuringPoll = true)

    private fun pendingPreviewSurvivesSaveCollector(moving: Boolean, releaseDuringPoll: Boolean = false) {
        Fixture(holdAccountCollector = true).use { f ->
            val rows = f.ordinary()
            if (!moving) {
                f.player.pause()
                f.drain("ordinary Pause acknowledged") { !f.player.isPlaying && !f.player.playWhenReady && !f.hw.isPlaying(0) }
            }
            // Selecting the ordinary row launches a system Like readback on IO.
            // Settle it before preview admission, not by assuming its wire order.
            f.drain("ordinary Like readback acknowledged") {
                f.graph.library.likeView(f.scope, TrackId(2))?.track?.liked == false
            }
            val before = f.topology()
            assertEquals(rows, before.rows)
            assertEquals(1, before.index)
            assertEquals(321L, before.cursor)
            assertEquals(moving, before.playing)
            assertEquals(Player.STATE_READY, before.state)
            val ordinaryLoads = f.hw.acceptedLoads.toList()
            val session = f.graph.session
            f.app.rotate = true
            f.hw.holdPreview = true
            val work = f.preview("A")
            f.drain("401 rotation withdrew tokens and reached held secure save") { f.app.saveEntered.count == 0L }
            val pending = checkNotNull(f.pendingPreview())
            val input = f.pendingInput()
            // The song opens before any deck is claimed.
            assertTrue(f.hw.previewLoads.isEmpty())
            assertNull(f.player.parkedQueue)
            assertEquals(AuthState.SignedIn(f.scope.accountId), session.state.value)
            assertEquals(f.scope.epoch, session.version())
            assertTrue(session.discoveryReadState(f.scope) is DiscoveryReadState.Saving)
            assertTrue(session.previewOwnerCurrent(f.scope))
            assertNull(session.capture())
            assertFalse(session.current(f.scope))
            assertFalse(session.remoteCurrent(f.scope))
            assertFalse(session.discoveryCurrent(f.scope))
            assertFalse(session.discoveryDispatchCurrent(f.scope, "a"))
            assertEquals(SafeFailure.Reason.Retired, assertThrows(SafeFailure::class.java) {
                f.graph.api.descriptor(f.scope, TrackId(2))
            }.reason)
            assertEquals(SafeFailure.Reason.Retired, assertThrows(SafeFailure::class.java) {
                f.graph.api.like(f.scope, TrackId(2), true)
            }.reason)
            assertFalse(runBlocking {
                f.projection.startDiscoveryPreview(f.scope, checkNotNull(ImportSource.parse(previewUrl("B"))), "B", "Fixture") { true }
            })
            val otherEndpoint = AccountSession(ApiEndpoint.parse("https://other.fixture.invalid/api/v1"), MemoryStore())
            assertTrue(otherEndpoint.accept(otherEndpoint.beginIntent(), SecretTokens("x", "r-x", f.scope.accountId)))
            val foreignScope = checkNotNull(otherEndpoint.capture())
            assertEquals(f.scope.epoch, foreignScope.epoch)
            assertTrue(otherEndpoint.remoteCurrent(foreignScope))
            assertFalse(session.previewOwnerCurrent(foreignScope))
            assertFalse(runBlocking {
                f.projection.startDiscoveryPreview(foreignScope, checkNotNull(ImportSource.parse(previewUrl("B"))), "B", "Fixture") { true }
            })
            assertEquals(listOf(f.app.expectedPreview("A", "a")), f.app.previewRequests.toList())
            assertEquals(listOf("/api/v1/library", "/api/v1/discovery/preview", "/api/v1/auth/refresh"), f.app.wirePaths.toList())

            val polls = f.hw.polls
            f.drain("ordinary readiness observer crossed the held save before the account collector") { f.hw.polls >= polls + 4 }
            assertEquals(before, f.topology())
            assertFalse(input.canceled)
            f.crossAccountCollectorBarrier()
            assertEquals(1L, f.app.saveRelease.count)
            println("held save: moving=$moving canceled=${input.canceled} rows=${f.player.mediaItemCount}")
            assertEquals("account collector must preserve pending input and ordinary topology during save",
                false to before, input.canceled to f.topology())
            assertSame(pending, f.pendingPreview())
            assertFalse(work.isCompleted)
            assertEquals(ordinaryLoads, f.hw.acceptedLoads.toList())
            assertEquals(listOf(0), f.hw.played.toList())

            if (releaseDuringPoll) {
                val saving = session.discoveryReadState(f.scope) as DiscoveryReadState.Saving
                val shadow = Shadow.extract<OrdinaryAssignmentSample>(f.player)
                var sampled = false
                shadow.afterSample = { current ->
                    assertFalse("the ordinary grant was sampled while tokens were withdrawn", current)
                    f.app.saveRelease.countDown()
                    // An unlocked observation lets the real save publish before its decision.
                    // An atomic observation must finish its decision before the saver can publish.
                    if (!Thread.holdsLock(session)) assertTrue(saving.completion.get(8, TimeUnit.SECONDS))
                    sampled = true
                }
                f.drain("ordinary poll sampled the held save") { sampled }
                assertNull(shadow.afterSample)
            } else f.app.saveRelease.countDown()
            f.drain("same preview input reopened but is still held before native readiness") { f.hw.previewOpened.isNotEmpty() }
            val load = f.hw.previewLoads.single()
            assertTrue(session.remoteCurrent(f.scope))
            assertSame(pending, f.pendingPreview())
            assertEquals(listOf(load), f.hw.previewLoads.toList())
            assertEquals(load.generation, f.hw.identity(load.deck))
            assertEquals(before, f.topology())
            assertEquals(listOf(f.app.expectedPreview("A", "a"), f.app.expectedPreview("A", "b")), f.app.previewRequests.toList())
            assertEquals(listOf("/api/v1/library", "/api/v1/discovery/preview", "/api/v1/auth/refresh", "/api/v1/discovery/preview"),
                f.app.wirePaths.toList())
            f.hw.holdPreview = false
            assertTrue(f.await(work))
            f.drain("exact reopened preview active") { f.player.isPlaying && f.projection.state.value.title == "A" }
            assertEquals(load.generation, f.hw.identity(load.deck))
            assertEquals(f.player.currentMediaItem?.mediaId, f.controller.currentMediaItem?.mediaId)
            assertEquals(listOf(0, load.deck), f.hw.played.toList())
            f.controller.stop()
            f.drain("original ordinary occurrence and cursor restored paused") {
                f.hw.empty() && f.player.parkedQueue == null && f.projection.state.value.source == PlaybackSource.Queue
            }
            val restored = f.topology()
            assertEquals(before.copy(playIntent = false, playing = false, state = Player.STATE_IDLE,
                generation = 0L), restored)
            assertEquals(ordinaryLoads, f.hw.acceptedLoads.toList())
            assertTrue(f.completed.isEmpty())
        }
    }

    @Test fun incoherentAndWrongGenerationPauseCannotPublishBeforeExactZero() {
        Fixture().use { f ->
            f.ordinary(); f.hw.holdPause = true
            val a = f.preview("A")
            f.drain("handoff Pause entered") { f.hw.pauseRequests > 0 }
            f.player.stop()
            fun poll() {
                val before = f.hw.polls
                f.drain("candidate receipt polled") { f.hw.polls >= before + 3 }
                assertEquals(321L, f.player.currentPosition)
                assertNotEquals(0L, f.hw.identity(0))
            }
            f.hw.samplePause(906, false, 0); poll()
            f.hw.samplePause(907, true, 1); poll()
            f.hw.samplePause(0, true, 0)
            f.drain("exact zero restored and decoder drained") { a.isCompleted && f.hw.empty() }
            assertEquals(0L, f.player.currentPosition)
            f.player.prepare(); f.player.play()
            f.drain("first explicit replay from zero") { f.player.isPlaying }
            assertEquals(0L, f.hw.ordinaryLoads.last())
        }
    }

    @Test fun explicitStopRetiresEnteredB() = retireB("stop")
    @Test fun routeRetirementRetiresEnteredB() = retireB("route")
    @Test fun accountReplacementRetiresEnteredB() = retireB("account")
    @Test fun newerPreviewRetiresEnteredB() = retireB("C")

    private fun retireB(retirement: String) {
        Fixture().use { f ->
            f.ordinary()
            assertTrue(f.await(f.preview("A")))
            f.drain("A playing") { f.player.isPlaying }
            val route = java.util.concurrent.atomic.AtomicBoolean(true)
            f.hw.holdPreview = true
            val b = f.preview("B", route::get)
            f.drain("B entered") { f.hw.identity(3) != 0L && 3 in f.hw.previewOpened }
            val c = when (retirement) {
                "stop" -> { f.player.stop(); null }
                "route" -> { route.set(false); null }
                "account" -> { f.graph.session.beginIntent(); null }
                else -> f.preview("C")
            }
            f.drain("B permanently refused") { b.isCompleted && (c == null || f.app.previewRequests.size == 3) }
            assertFalse(f.await(b)); assertEquals(listOf(0, 2), f.hw.played.toList())
            if (c != null) {
                f.hw.holdPreview = false
                assertTrue(f.await(c))
                f.drain("C playing") { f.player.isPlaying && f.player.mediaMetadata.title == "C" }
            }
            assertTrue(f.completed.isEmpty())
        }
    }

    @Test fun playDuringOrdinaryPreparationDispatchesOnce() {
        Fixture().use { f ->
            val row = Track(TrackId(1), "Ordinary", "Fixture", durationMs = 6000)
            f.graph.rememberTracks(listOf(row))
            val gainEntered = CountDownLatch(1)
            val gainRelease = CountDownLatch(1)
            f.hw.beforeOrdinaryGain = {
                gainEntered.countDown()
                check(gainRelease.await(8, TimeUnit.SECONDS))
            }
            f.controller.setMediaItem(MediaItem.Builder().setMediaId(row.id.value.toString()).build())
            f.controller.prepare()
            try {
                f.drain("preparation reached its native gain operation", advanceOwner = false) { gainEntered.count == 0L }
                assertFalse(f.player.playWhenReady)
                f.controller.play()
                f.drain("explicit Play admitted while preparation is held", advanceOwner = false) { f.player.playWhenReady }
                assertTrue(f.hw.played.isEmpty())
            } finally {
                gainRelease.countDown()
            }
            val polls = f.hw.polls
            f.drain("preparation and native output settled") { f.player.preparationSettled && f.player.isPlaying && f.hw.polls >= polls + 4 }
            val identity = f.hw.identity(0)
            assertNotEquals(0L, identity)
            assertEquals(listOf(f.player.currentMediaItem?.mediaId), f.hw.acceptedLoads.map { it.occurrence })
            assertEquals(listOf(0), f.hw.played.toList())

            f.controller.pause()
            f.drain("ordinary Pause acknowledged") { !f.player.playWhenReady && !f.player.isPlaying && !f.hw.isPlaying(0) }
            f.controller.play()
            f.drain("fresh Play of the same assignment acknowledged") { f.player.isPlaying && f.hw.isPlaying(0) }
            assertEquals(identity, f.hw.identity(0))
            assertEquals(1, f.hw.acceptedLoads.size)
            assertEquals(listOf(0, 0), f.hw.played.toList())
        }
    }

    // Block the real repository's journal IO after native readiness, not the
    // player dispatcher. Run just the queued bind result before deferred transport.
    private class BindGate(private val f: Fixture) : AutoCloseable {
        private val repo = f.graph.phoneAudio
        private val serial = repo.javaClass.getDeclaredField("serial").apply { isAccessible = true }.get(repo) as Mutex
        private var held = false
        fun ready(): Long {
            repo.start()
            f.drain("listening store available") { repo.current(f.graph.session.version()) }
            f.hw.holdOrdinaryReady = true
            f.hw.trackBindReadiness = true
            f.prepareOrdinary()
            f.drain("native load admitted before withholding journal IO") { f.hw.acceptedLoads.size == 1 }
            runBlocking { withTimeout(8000) { serial.lock() } }
            held = true
            f.hw.holdOrdinaryReady = false
            // A healthy poll cannot prove awaitDeckReady took its own snapshot.
            // Do not inject the output fault until that snapshot has been sampled.
            f.drain("ready snapshot for bind while journal IO is held") { f.hw.bindReadinessSampled }
            assertFalse(f.loaded)
            assertFalse(f.player.preparationSettled)
            assertEquals(listOf(9), f.hw.transport.map { it.operation })
            return checkNotNull(f.hw.readyAssignment).generation
        }
        fun queueResult() {
            f.main.idle()
            val queue = Looper.getMainLooper().queue
            val head = MessageQueue::class.java.getDeclaredField("mMessages").apply { isAccessible = true }
            val next = Message::class.java.getDeclaredField("next").apply { isAccessible = true }
            fun queued(): List<Message> = synchronized(queue) {
                generateSequence(head.get(queue) as? Message) { next.get(it) as? Message }
                    .filter { it.`when` <= SystemClock.uptimeMillis() }.toList()
            }
            fun Message.isBind() = callback?.toString()?.contains("NativeListeningJournal.bind(") == true
            close()
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(8)
            while (System.nanoTime() < deadline) {
                val first = queued().firstOrNull()
                if (first == null) Thread.sleep(1)
                else if (first.isBind()) {
                    assertFalse(f.loaded)
                    println("queued Main journal continuation: ${first.callback}")
                    return
                } else f.main.runOneTask()
                assertFalse("journal completed before transport admission", f.loaded)
            }
            fail("final bind continuation did not reach the head of real Main")
        }
        override fun close() { if (held) { held = false; serial.unlock() } }
    }

    @Test fun preloadedFreshPlayRecoversFailedOutputOnSameAssignment() {
        Fixture().use { f ->
            val generation = BindGate(f).use { bind ->
                val generation = bind.ready()
                f.hw.breakOutput()
                f.drain("real failOutput publication before loaded") { f.player.playerError?.message?.startsWith("Audio output is unavailable") == true }
                assertFalse(f.player.playWhenReady)
                assertFalse(f.loaded)
                bind.queueResult()
                var loadedBeforeDeferred = false
                Handler.createAsync(Looper.getMainLooper()).post { loadedBeforeDeferred = f.loaded }
                val revision = f.revision
                // Public Player command runs on the service's actual Main, ahead of its yielded consumer.
                f.player.play()
                assertTrue(f.player.playWhenReady)
                assertTrue(f.revision > revision)
                assertFalse(f.loaded)
                f.main.idle()
                assertTrue("bind continuation ran before deferred Play", loadedBeforeDeferred)
                println("failed route published; explicit Play r=${f.revision} while unloaded; bind published first, generation=$generation")
                generation
            }
            f.settled()
            println("preloaded recovery: ${f.hw.transport}")
            assertEquals(listOf(9, 9, 1), f.hw.transport.map { it.operation }.filter { it != 7 })
            assertNull(f.player.playerError)
            assertTrue(f.player.isPlaying)
            assertEquals(generation, f.hw.identity(0))
            assertEquals(1, f.hw.acceptedLoads.size)
            assertTrue(f.hw.transport.filter { it.operation == 1 || it.operation == 9 && it.generation != 0L }.all { it.deck == 0 && it.identity == generation && it.generation == generation })
        }
    }

    @Test fun preloadedSeekBackToInitialCursorSubmitsRetainedPlayOnce() {
        Fixture().use { f ->
            val generation = BindGate(f).use { bind ->
                val generation = bind.ready()
                f.player.play()
                f.player.seekTo(900)
                f.drain("retained play and non-initial requested cursor") { f.player.playWhenReady && f.player.currentPosition == 900L }
                assertFalse(f.loaded)
                assertTrue(f.hw.played.isEmpty())
                bind.queueResult()
                var loadedBeforeDeferred = false
                Handler.createAsync(Looper.getMainLooper()).post { loadedBeforeDeferred = f.loaded }
                val revision = f.revision
                f.player.seekTo(0)
                assertEquals(0L, f.player.currentPosition)
                assertTrue(f.revision > revision)
                assertFalse(f.loaded)
                TransportGate().use { gain ->
                    f.hw.beforeOrdinaryGain = gain::hold
                    // Drain the deferred Seek without delivering the gain continuation.
                    f.main.idle()
                    assertTrue("bind continuation ran before deferred Seek transport", loadedBeforeDeferred)
                    assertTrue(gain.entered.await(8, TimeUnit.SECONDS))
                }
                println("explicit Seek-to-initial r=${f.revision} while unloaded; bind published first, generation=$generation")
                generation
            }
            f.settled()
            println("preloaded Seek: ${f.hw.transport}")
            assertEquals(listOf(9, 7, 1), f.hw.transport.map { it.operation })
            assertTrue(f.player.isPlaying)
            assertEquals(generation, f.hw.identity(0))
            assertEquals(1, f.hw.acceptedLoads.size)
            assertEquals(listOf(generation), f.hw.transport.filter { it.operation == 1 }.map { it.generation })
        }
    }

    private class TransportGate : AutoCloseable {
        val entered = CountDownLatch(1)
        private val release = CountDownLatch(1)
        fun hold() { entered.countDown(); check(release.await(8, TimeUnit.SECONDS)) }
        override fun close() { release.countDown() }
    }

    @Test fun seekDuringGainRetainsAcknowledgedCursorAndPlaysOnce() {
        Fixture().use { f ->
            TransportGate().use { gain ->
                f.hw.beforeOrdinaryGain = gain::hold
                f.prepareOrdinary()
                f.drain("ordinary gain held", advanceOwner = false) { gain.entered.count == 0L }
                assertTrue(f.loaded)
                f.player.play()
                f.player.seekTo(900)
                f.main.idle()
                assertEquals(900L, f.playerField("desiredSeek"))
                assertTrue(f.hw.played.isEmpty())
            }
            assertRetainedSeek(f, 900)
            println("Seek during gain: ${f.hw.transport}")
            assertEquals(listOf(9, 7, 3, 1), f.hw.transport.map { it.operation })
        }
    }

    @Test fun seekDuringQueuedFreshRecoveryUsesOnlyExplicitRecoveryAndAcknowledgedSeek() {
        Fixture().use { f ->
            val same = failedOrdinaryOutput(f)
            TransportGate().use { owner ->
                Handler(f.ownerLooper).post(owner::hold)
                assertTrue(owner.entered.await(8, TimeUnit.SECONDS))
                f.player.play()
                f.main.idle() // deferred Play queued op 9 on the held owner
                assertEquals(f.revision, f.recoveryRevision)
                assertEquals(listOf(9, 7, 2), f.hw.transport.map { it.operation })
                f.player.seekTo(900)
                f.main.idle()
                assertTrue(f.recoveryRevision != f.revision)
                assertEquals(900L, f.playerField("desiredSeek"))
                assertTrue(f.hw.played.isEmpty())
            }
            assertRetainedSeek(f, 900)
            println("Seek behind queued recovery: ${f.hw.transport}")
            assertEquals(listOf(9, 7, 2, 9, 3, 1), f.hw.transport.map { it.operation })
            assertEquals(same, f.hw.identity(0))
        }
    }

    private fun assertRetainedSeek(f: Fixture, target: Long) {
        f.drain("native Seek was acknowledged before resumed Play") {
            f.player.currentPosition == target && f.playerField("desiredSeek") == null && f.player.isPlaying
        }
        f.settled()
        assertEquals(1, f.hw.acceptedLoads.size)
        val active = checkNotNull(f.hw.readyAssignment)
        val seek = f.hw.transport.single { it.operation == 3 }
        val play = f.hw.transport.last { it.operation == 1 }
        assertEquals(target, play.position)
        assertFalse(play.playingBefore)
        assertTrue(listOf(seek, play).all { it.deck == active.deck && it.generation == active.generation && it.identity == active.identity })
    }

    private fun playingOrdinary(f: Fixture): ProjectionPreviewHardware.Transport {
        f.prepareOrdinary()
        f.drain("ordinary source ready paused") { f.player.preparationSettled && f.player.playbackState == Player.STATE_READY }
        f.controller.play()
        f.drain("published ordinary Play") { f.player.isPlaying && f.controller.isPlaying }
        f.settled()
        return f.hw.transport.last { it.operation == 1 }.also {
            assertEquals(1, f.hw.played.size)
            assertEquals(1, f.hw.acceptedLoads.size)
            assertNotEquals(0L, it.identity)
        }
    }

    @Test fun loadedPrepareRecoversBeforePollAndReplaysSameClaim() {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val revision = f.revision
            val traversal = f.playerField("seekRevision")
            val failedSamples = f.hw.failedSamples
            val start = f.hw.transport.size
            f.hw.faultBeforeRecovery = true
            // Public SimpleBasePlayer.prepare on the service-owned Player, before
            // advancing the native poll clock. The fault becomes sticky at op9 entry.
            f.player.prepare()
            f.drain("public loaded Prepare entered op9", advanceOwner = false) { f.hw.routeResets == 1 }
            assertEquals(failedSamples, f.hw.failedSamples)
            assertNull(f.player.playerError)
            assertTrue(f.player.playWhenReady)
            assertEquals(revision, f.revision)
            assertEquals(traversal, f.playerField("seekRevision"))
            f.settled()
            val commands = f.hw.transport.drop(start)
            println("loaded Prepare revision=$revision traversal=$traversal: $commands")
            assertEquals(listOf(9, 1), commands.map { it.operation })
            assertTrue(commands.first().playingBefore)
            assertFalse(commands.last().playingBefore)
            assertTrue(commands.all { it.identity == prior.identity && it.generation == prior.generation && it.deck == prior.deck })
            assertTrue(f.hw.isPlaying(0))
            assertTrue(f.player.isPlaying)
            assertEquals(1, f.hw.acceptedLoads.size)
        }
    }

    @Test fun healthyLoadedPrepareDoesNotReplayOrdinaryPlay() {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val revision = f.revision
            val traversal = f.playerField("seekRevision")
            val start = f.hw.transport.size
            // Verify the session path too: MediaController forwards Prepare even in READY.
            repeat(2) { f.controller.prepare(); f.settled() }
            val commands = f.hw.transport.drop(start)
            println("healthy loaded Prepare revision=$revision traversal=$traversal: $commands")
            assertEquals(listOf(9, 9), commands.map { it.operation })
            assertTrue(commands.all { it.identity == prior.identity && it.playingBefore && it.outputError == 0 })
            assertEquals(0, f.hw.routeResets)
            assertEquals(revision, f.revision)
            assertEquals(traversal, f.playerField("seekRevision"))
            assertTrue(f.hw.isPlaying(0))
            assertEquals(1, f.hw.acceptedLoads.size)
        }
    }

    @Test fun pauseDuringLoadedPrepareRecoveryPreventsReplayAndAllowsFreshPlay() {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val revision = f.revision
            val traversal = f.playerField("seekRevision")
            val start = f.hw.transport.size
            f.hw.faultBeforeRecovery = true
            TransportGate().use { recovery ->
                f.hw.beforeRecovery = recovery::hold
                f.controller.prepare()
                f.drain("loaded Prepare entered recovery", advanceOwner = false) { recovery.entered.count == 0L }
                assertNull(f.player.playerError)
                assertEquals(revision, f.revision)
                assertTrue(f.player.playWhenReady)
                f.controller.pause()
                f.drain("Pause reached the service while recovery held", advanceOwner = false) { !f.player.playWhenReady }
                assertEquals(revision + 1, f.revision)
            }
            f.settled()
            assertEquals(1, f.hw.routeResets)
            assertNull(f.player.playerError)
            assertFalse(f.hw.isPlaying(0))
            assertFalse(f.player.playWhenReady)
            assertEquals(Player.STATE_READY, f.player.playbackState)
            assertEquals(listOf(9, 2), f.hw.transport.drop(start).map { it.operation })
            f.controller.play()
            f.drain("fresh explicit Play after loaded Prepare and Pause") { f.player.isPlaying }
            f.settled()
            val commands = f.hw.transport.drop(start)
            println("Pause during loaded Prepare revision=$revision traversal=$traversal: $commands")
            assertEquals(listOf(9, 2, 9, 1), commands.map { it.operation })
            assertTrue(commands.all { it.identity == prior.identity && it.generation == prior.generation && it.deck == prior.deck })
            assertEquals(traversal, f.playerField("seekRevision"))
            assertEquals(1, f.hw.acceptedLoads.size)
        }
    }

    @Test fun resetDoesNotDependOnMissingStateReceipt() = prepareWithUnreadableReceipt(null)

    @Test fun resetDoesNotDependOnInvalidStateReceipt() = prepareWithUnreadableReceipt("invalid")

    private fun prepareWithUnreadableReceipt(receipt: String?) {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val start = f.hw.transport.size
            val revision = f.revision
            val failedSamples = f.hw.failedSamples
            val degradedState = if (receipt == null) """{"error":-10001,"decks":[]}"""
                else """{"outputRecoveryReceipt":"$receipt"}"""
            f.hw.nextPostResetState = degradedState
            f.hw.faultBeforeRecovery = true
            val beforeRecovery = f.hw.recoveryOutcomes.size
            val owner = Handler(f.ownerLooper)
            TransportGate().use { held ->
                assertTrue(owner.post(held::hold))
                assertTrue(held.entered.await(8, TimeUnit.SECONDS))
                f.player.prepare()
                f.main.idle()
            }
            awaitOwnerMarker(f)
            assertEquals(listOf(NativeOutputRecovery.Reset), f.hw.recoveryOutcomes.drop(beforeRecovery))
            assertEquals(1, f.hw.routeResets)
            assertEquals("Reset must arm degraded state without reading it before polling resumes",
                degradedState, f.hw.takeUnreadPostResetState())
            assertFalse(f.hw.isPlaying(prior.deck))
            assertEquals(failedSamples, f.hw.failedSamples)
            f.settled()
            assertEquals(listOf(9, 1), f.hw.transport.drop(start).map { it.operation })
            assertEquals(revision, f.revision)
            assertEquals(prior.identity, f.hw.identity(prior.deck))
            assertEquals(1, f.hw.acceptedLoads.size)
            assertTrue(f.player.isPlaying)
            assertNull(f.player.playerError)
        }
    }

    @Test fun failedPreviewAfterReopenLeavesOrdinaryPlayEligible() {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val start = f.hw.transport.size
            val revision = f.revision
            val traversal = f.hw.traversal(prior.deck)
            val loads = f.hw.acceptedLoads.toList()
            val ordinary = f.player.currentMediaItem
            val failedSamples = f.hw.failedSamples
            val input = f.graph.api.discoveryPreview(f.scope, checkNotNull(ImportSource.parse(previewUrl("A"))))
            f.hw.faultBeforeRecovery = true
            f.hw.failPreviewReadiness = true
            val preparation = f.jobs.async(start = CoroutineStart.UNDISPATCHED) {
                runCatching {
                    f.player.prepareDiscoveryPreview(MediaItem.fromUri("https://fixture.invalid/preview"), input, f.scope) { true }
                }
            }
            f.drain("preview decode failure and spare retirement", advanceOwner = false) { preparation.isCompleted }
            assertTrue(runBlocking { preparation.await() }.exceptionOrNull() is SafeFailure)
            assertEquals(failedSamples, f.hw.failedSamples)
            assertTrue(input.canceled)
            assertEquals(1, f.hw.routeResets)
            assertEquals(0L, f.hw.identity(f.hw.previewLoads.single().deck))
            assertFalse(f.hw.isPlaying(prior.deck))
            assertEquals(ordinary, f.player.currentMediaItem)
            assertNull(f.player.parkedQueue)
            assertTrue(f.loaded)
            assertTrue(f.player.playWhenReady)
            assertEquals(revision, f.revision)
            assertNull(f.player.playerError)
            f.player.prepare()
            f.settled()
            val commands = f.hw.transport.drop(start)
            assertEquals(listOf(9, 9, 1), commands.map { it.operation })
            assertTrue(commands.all { it.identity == prior.identity && it.generation == prior.generation })
            assertEquals(loads, f.hw.acceptedLoads.toList())
            assertEquals(traversal, f.hw.traversal(prior.deck))
            assertEquals(revision, f.revision)
            assertTrue(f.player.isPlaying)
            assertEquals(1, f.app.previewRequests.size)
        }
    }

    @Test fun settledResetSurvivesNewerPlaySkippedByPause() = resetBeforeNewerPlayAndPause(cancelEntered = false)

    @Test fun settledResetSurvivesCancellationAfterNativeEntry() = resetBeforeNewerPlayAndPause(cancelEntered = true)

    private fun resetBeforeNewerPlayAndPause(cancelEntered: Boolean) {
        Fixture().use { f ->
            val identity = failedOrdinaryOutput(f, singlePoll = true)
            val oldError = checkNotNull(f.player.playerError)
            val occurrence = f.player.currentMediaItem
            val nativeTraversal = f.hw.traversal(0)
            val traversal = f.playerField("seekRevision")
            val loads = f.hw.acceptedLoads.toList()
            val start = f.hw.transport.size
            val attempts = f.hw.recoveryOutcomes.size
            val failedSamples = f.hw.failedSamples
            val samples = f.hw.polls
            val revision = f.revision
            val owner = Handler(f.ownerLooper)
            val main = Handler.createAsync(Looper.getMainLooper())
            val ownerReturned = CountDownLatch(1)
            var mainSettledA = false
            lateinit var prepare: Job
            TransportGate().use { held ->
                assertTrue(owner.post(held::hold))
                assertTrue(held.entered.await(8, TimeUnit.SECONDS))
                prepare = admitLoadedPrepare(f)
                f.main.idle()
                assertTrue(owner.post {
                    main.post { mainSettledA = true }
                    ownerReturned.countDown()
                })
            }
            assertTrue(ownerReturned.await(8, TimeUnit.SECONDS))
            assertFalse(mainSettledA)
            assertEquals(listOf(NativeOutputRecovery.Reset), f.hw.recoveryOutcomes.drop(attempts))
            assertSame(oldError, f.player.playerError)
            if (cancelEntered) prepare.cancel()
            // Admit B and supersede it inline, without letting B's yield or A's result run.
            f.player.play()
            assertTrue(f.player.playWhenReady)
            assertEquals(revision + 1, f.revision)
            f.player.pause()
            assertFalse(f.player.playWhenReady)
            assertEquals(revision + 2, f.revision)
            assertFalse(mainSettledA)
            // The owner's marker already posted behind A's result. Drain due work
            // on Main and then the owner without ticking either queue's clock.
            crossOwner(f)
            assertTrue(mainSettledA)
            assertEquals(listOf(NativeOutputRecovery.Reset), f.hw.recoveryOutcomes.drop(attempts))
            assertEquals(failedSamples, f.hw.failedSamples)
            assertEquals(samples, f.hw.polls)
            assertNull("Reset must clear the latched error before another observation", f.playerField("error"))
            assertTrue(f.hw.transport.drop(start).none { it.operation == 1 || it.operation == 8 })
            assertFalse(f.hw.isPlaying(0))
            f.settled()
            println("Reset before skipped Play/Pause (entered cancellation=$cancelEntered): ${f.hw.transport.drop(start)}, state=${f.player.playbackState}, error=${f.player.playerError?.message}")
            assertNull(f.player.playerError)
            assertEquals(Player.STATE_READY, f.player.playbackState)
            assertFalse(f.player.playWhenReady)
            assertFalse(f.player.isPlaying)
            assertEquals(revision + 2, f.revision)
            assertEquals(occurrence, f.player.currentMediaItem)
            assertEquals(traversal, f.playerField("seekRevision"))
            assertEquals(nativeTraversal, f.hw.traversal(0))
            assertEquals(loads, f.hw.acceptedLoads.toList())
            assertTrue(f.hw.transport.drop(start).all { it.identity == identity && it.generation == identity })
            f.player.play()
            f.drain("fresh Play after paused recovery") { f.player.isPlaying }
            f.settled()
            assertEquals(listOf(NativeOutputRecovery.Reset, NativeOutputRecovery.Healthy), f.hw.recoveryOutcomes.drop(attempts))
            assertEquals(identity, f.hw.identity(0))
            assertEquals(loads, f.hw.acceptedLoads.toList())
            assertEquals(listOf(0), f.hw.played.toList())
        }
    }

    @Test fun previewResetSupersedesEarlierPrepareFailureWithoutPlaying() = previewAndLoadedPrepareCross(previewFirst = false)

    @Test fun previewResetCannotMaskLaterPrepareFailure() = previewAndLoadedPrepareCross(previewFirst = true)

    private fun previewAndLoadedPrepareCross(previewFirst: Boolean) {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val occurrence = f.player.currentMediaItem
            val loads = f.hw.acceptedLoads.toList()
            val revision = f.revision
            val traversal = f.hw.traversal(prior.deck)
            val start = f.hw.transport.size
            val attempts = f.hw.recoveryOutcomes.size
            val failedSamples = f.hw.failedSamples
            val failedPolls = f.hw.failedPolls
            val owner = Handler(f.ownerLooper)
            val main = Handler.createAsync(Looper.getMainLooper())
            val ownerReturned = CountDownLatch(1)
            data class Settlement(val request: Int, val failedPolls: Int, val error: String?, val intent: Boolean)
            val settlements = mutableListOf<Settlement>()
            val input = f.graph.api.discoveryPreview(f.scope, checkNotNull(ImportSource.parse(previewUrl("A"))))
            f.hw.reopenResults.addAll(listOf(previewFirst, !previewFirst))
            f.hw.faultBeforeRecovery = true
            f.hw.failPreviewReadiness = true
            lateinit var preview: Deferred<Result<Boolean>>
            TransportGate().use { held ->
                assertTrue(owner.post(held::hold))
                assertTrue(held.entered.await(8, TimeUnit.SECONDS))
                repeat(2) { request ->
                    if ((request == 0) == previewFirst) preview = f.jobs.async(start = CoroutineStart.UNDISPATCHED) {
                        runCatching { f.player.prepareDiscoveryPreview(MediaItem.fromUri("https://fixture.invalid/preview"), input, f.scope) { true } }
                    } else {
                        f.player.prepare()
                        f.main.idle()
                    }
                    assertTrue(owner.post {
                        main.post { settlements += Settlement(request, f.hw.failedPolls, f.player.playerError?.message, f.player.playWhenReady) }
                        if (request == 1) ownerReturned.countDown()
                    })
                }
            }
            assertTrue(ownerReturned.await(8, TimeUnit.SECONDS))
            assertTrue(settlements.isEmpty())
            assertTrue(f.hw.previewLoads.isEmpty())
            assertEquals(listOf(previewFirst, !previewFirst), f.hw.reopenAttempts.toList())
            assertEquals(listOf(NativeOutputRecovery.Failed, NativeOutputRecovery.Reset).let {
                if (previewFirst) it.reversed() else it
            }, f.hw.recoveryOutcomes.drop(attempts))
            assertEquals(failedSamples, f.hw.failedSamples)
            assertNull(f.player.playerError)
            assertTrue(f.player.playWhenReady)
            f.drain("Main crossed both recovery continuations", advanceOwner = false) { settlements.size == 2 }
            assertEquals(listOf(0, 1), settlements.map { it.request })
            val settled = settlements.last()
            assertEquals(failedPolls, settled.failedPolls)
            println("Both Main results (previewFirst=$previewFirst), before any failed poll: $settlements")
            f.drain("preview failure and spare drain", advanceOwner = false) { preview.isCompleted }
            assertTrue(runBlocking { preview.await() }.exceptionOrNull() is SafeFailure)
            assertTrue(input.canceled)
            assertEquals(0L, f.hw.identity(f.hw.previewLoads.single().deck))
            assertEquals(1, f.hw.routeResets)
            if (!previewFirst) assertEquals(failedSamples, f.hw.failedSamples)
            assertEquals(listOf(9, 9), f.hw.transport.drop(start).map { it.operation })
            assertEquals(occurrence, f.player.currentMediaItem)
            assertEquals(prior.identity, f.hw.identity(prior.deck))
            assertEquals(traversal, f.hw.traversal(prior.deck))
            assertEquals(loads, f.hw.acceptedLoads.toList())
            assertNull(f.player.parkedQueue)
            assertTrue(f.loaded)
            assertFalse(f.hw.isPlaying(prior.deck))
            assertEquals(1, f.app.previewRequests.size)
            println("Prepare/Preview (previewFirst=$previewFirst): ${f.hw.transport.drop(start)}, revision=${f.revision}, intent=${f.player.playWhenReady}, error=${f.player.playerError?.message}")
            if (previewFirst) {
                assertTrue(settled.error?.startsWith("Audio output is unavailable") == true)
                assertFalse(settled.intent)
                assertEquals(revision + 1, f.revision)
                assertFalse(f.player.playWhenReady)
                assertTrue(f.player.playerError?.message?.startsWith("Audio output is unavailable") == true)
            } else {
                assertEquals(revision, f.revision)
                assertTrue(settled.intent)
                assertNull(settled.error)
                assertTrue(f.player.playWhenReady)
                assertNull(f.player.playerError)
                f.player.prepare()
                f.drain("later explicit Prepare resumes the retained deck") { f.player.isPlaying }
                f.settled()
                assertEquals(listOf(9, 9, 9, 1), f.hw.transport.drop(start).map { it.operation })
                assertEquals(loads, f.hw.acceptedLoads.toList())
            }
        }
    }

    @Test fun overlappingPrepareFailureThenSuccessPreservesIntent() = overlappingReopens(listOf(false, true))
    @Test fun overlappingPrepareFailuresPublishLastFailure() = overlappingReopens(listOf(false, false))
    @Test fun overlappingPrepareSuccessCannotMaskLaterFailure() = overlappingReopens(listOf(true, false))
    @Test fun canceledSiblingCannotSwallowOnlyReopenFailure() = overlappingReopens(listOf(false), cancelSibling = true)

    private fun overlappingReopens(outcomes: List<Boolean>, cancelSibling: Boolean = false) {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val start = f.hw.transport.size
            val revision = f.revision
            val failedSamples = f.hw.failedSamples
            val owner = Handler(f.ownerLooper)
            val main = Handler.createAsync(Looper.getMainLooper())
            val passed = CountDownLatch(1)
            val settled = mutableListOf<Int>()
            f.hw.reopenResults.addAll(outcomes)
            f.hw.faultBeforeRecovery = true
            TransportGate().use { hold ->
                assertTrue(owner.post(hold::hold))
                assertTrue(hold.entered.await(8, TimeUnit.SECONDS))
                repeat(2) { request ->
                    val admitted = admitLoadedPrepare(f)
                    f.main.idle()
                    assertEquals(revision, f.revision)
                    if (cancelSibling && request == 1) admitted.cancel()
                    assertTrue(owner.post {
                        main.post { settled += request }
                        if (request == 1) passed.countDown()
                    })
                }
            }
            assertTrue(passed.await(8, TimeUnit.SECONDS))
            assertTrue(settled.isEmpty())
            assertEquals(outcomes, f.hw.reopenAttempts.toList())
            assertEquals(List(outcomes.size) { 9 }, f.hw.transport.drop(start).map { it.operation })
            assertEquals(outcomes.count { it }, f.hw.routeResets)
            assertEquals(failedSamples, f.hw.failedSamples)
            assertTrue(f.player.playWhenReady)
            assertNull(f.player.playerError)
            f.drain("both Main markers ran", advanceOwner = false) { settled.size == 2 }
            assertEquals(listOf(0, 1), settled)
            // A sticky native fault must not let a later poll satisfy the failure oracle.
            if (outcomes.last()) {
                f.settled()
                assertEquals(List(outcomes.size) { 9 } + 1, f.hw.transport.drop(start).map { it.operation })
                assertTrue(f.player.playWhenReady)
                assertTrue(f.player.isPlaying)
                assertEquals(revision, f.revision)
                assertNull(f.player.playerError)
            } else {
                assertEquals(failedSamples, f.hw.failedSamples)
                assertEquals(List(outcomes.size) { 9 }, f.hw.transport.drop(start).map { it.operation })
                assertEquals(revision + 1, f.revision)
                assertFalse(f.player.playWhenReady)
                assertFalse(f.hw.isPlaying(prior.deck))
                assertTrue(f.player.playerError?.message?.startsWith("Audio output is unavailable") == true)
            }
            assertEquals(prior.identity, f.hw.identity(prior.deck))
            assertEquals(1, f.hw.acceptedLoads.size)
        }
    }

    private fun admitLoadedPrepare(f: Fixture): Job {
        fun pendingRecoveries(): Int = f.playerField("outputRecovery")?.let { batch ->
            batch.javaClass.getDeclaredField("pending").apply { isAccessible = true }.getInt(batch)
        } ?: 0
        val lifetime = f.playerField("lifetime") as CoroutineScope
        val jobs = lifetime.coroutineContext[Job]!!
        val pending = pendingRecoveries()
        val children = jobs.children.toSet()
        // Loaded Prepare admits recovery inline, then yields. Capture its job before
        // idling Main can deliver a queued poll and launch unrelated journal work.
        f.player.prepare()
        assertEquals("one loaded Prepare admitted", pending + 1, pendingRecoveries())
        return (jobs.children.toSet() - children).single()
    }

    @Test fun revokedLoadedPrepareIsRefusedBeforeNativeRecovery() {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val start = f.hw.transport.size
            f.hw.faultBeforeRecovery = true
            val owner = Handler(f.ownerLooper)
            TransportGate().use { held ->
                assertTrue(owner.post(held::hold))
                assertTrue(held.entered.await(8, TimeUnit.SECONDS))
                f.player.prepare()
                f.main.idle() // request queued, owner has not checked the retained source yet
                f.player.clearMediaItems()
                assertEquals(0, f.player.mediaItemCount)
            }
            f.drain("revoked assignment drained") { f.hw.identity(prior.deck) == 0L }
            f.settled()
            assertTrue(f.hw.transport.drop(start).none { it.operation == 9 || it.operation == 1 })
            assertEquals(0, f.hw.routeResets)
            assertNull(f.player.playerError)
        }
    }

    private fun crossOwner(f: Fixture) {
        f.main.idle()
        awaitOwnerMarker(f)
    }

    private fun awaitOwnerMarker(f: Fixture) {
        val passed = CountDownLatch(1)
        assertTrue(Handler(f.ownerLooper).post { passed.countDown() })
        assertTrue(passed.await(8, TimeUnit.SECONDS))
    }

    @Test fun overlappingLoadedPreparesKeepLaterResetThroughMainSettlement() = overlappingPrepares(reset = 1)

    @Test fun overlappingLoadedPreparesKeepEarlierResetThroughMainSettlement() = overlappingPrepares(reset = 0)

    @Test fun overlappingHealthyLoadedPreparesDoNotReplayOrdinaryPlay() = overlappingPrepares(reset = null)

    @Test fun seekAfterOverlappingPrepareReceiptsFencesTheOldPlay() = overlappingPrepares(reset = 1, seek = true)

    @Test fun newerExplicitPlayOwnsTransportAfterOverlappingPrepareReceipts() = overlappingPrepares(reset = 1, newerPlay = true)

    private fun overlappingPrepares(reset: Int?, seek: Boolean = false, newerPlay: Boolean = false) {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val revision = f.revision
            val traversal = f.playerField("seekRevision")
            val failedSamples = f.hw.failedSamples
            val start = f.hw.transport.size
            val acceptedLoads = f.hw.acceptedLoads.toList()
            val nativeTraversal = f.hw.traversal(prior.deck)
            assertNull(f.playerField("desiredSeek"))
            assertNull(f.playerField("successor"))
            val requests = f.hw.recoveryOutcomes.size
            if (reset == 0) f.hw.faultBeforeRecovery = true
            // A's actual healthy op9 arms the asynchronous fault for B's entry.
            if (reset == 1) f.hw.beforeRecovery = { f.hw.faultBeforeRecovery = true }
            val owner = Handler(f.ownerLooper)
            val main = Handler.createAsync(Looper.getMainLooper())
            val ownerPassedB = CountDownLatch(1)
            val settlements = mutableListOf<Int>()
            val recoveryRevisions = mutableListOf<Any?>()
            TransportGate().use { held ->
                assertTrue(owner.post(held::hold))
                assertTrue(held.entered.await(8, TimeUnit.SECONDS))
                repeat(2) { request ->
                    // The actual pinned service Player admits both commands while
                    // Main has not consumed either withContext completion.
                    f.player.prepare()
                    f.main.idle() // dispatch to the blocked serial native owner
                    assertEquals(revision, f.revision)
                    assertEquals(start, f.hw.transport.size)
                    assertTrue(owner.post {
                        // This owner marker follows the complete native call
                        // and the posting of its continuation back to Main.
                        main.post {
                            settlements += request
                            recoveryRevisions += f.recoveryRevision
                        }
                        if (request == 1) ownerPassedB.countDown()
                    })
                }
            }
            // Don't pump Main until both callbacks
            // are in its queue, in FIFO order around the two positive markers.
            assertTrue("native owner did not pass both recovery calls", ownerPassedB.await(8, TimeUnit.SECONDS))
            assertTrue(settlements.isEmpty())
            val outcomes = f.hw.recoveryOutcomes.drop(requests)
            assertEquals(List(2) { if (it == reset) NativeOutputRecovery.Reset else NativeOutputRecovery.Healthy }, outcomes)
            assertEquals(listOf(9, 9), f.hw.transport.drop(start).map { it.operation })
            assertEquals(listOf(0, 1).map { if (it == reset) -899 else 0 }, f.hw.transport.drop(start).map { it.outputError })
            assertEquals(if (reset == null) 0 else 1, f.hw.routeResets)
            assertEquals(reset == null, f.hw.isPlaying(prior.deck))
            assertEquals(failedSamples, f.hw.failedSamples)
            assertNull(f.player.playerError)
            assertTrue(f.player.playWhenReady)
            if (seek) {
                f.hw.holdSeek = true
                f.player.seekTo(900)
                assertEquals(revision + 1, f.revision)
                assertEquals(900L, f.playerField("desiredSeek"))
            } else if (newerPlay) {
                f.player.play()
                assertEquals(revision + 1, f.revision)
            }
            f.drain("Main crossed both completion markers", advanceOwner = false) { settlements.size == 2 }
            assertEquals(listOf(0, 1), settlements)
            if (seek) {
                f.drain("native observation while Seek ACK is held") { f.hw.heldSeekSamples.isNotEmpty() }
                crossOwner(f)
                f.main.idle()
                crossOwner(f)
                assertTrue(f.hw.heldSeekSamples.all { it == ProjectionPreviewHardware.SeekSample(prior.position, nativeTraversal) })
                assertEquals(900L, f.playerField("desiredSeek"))
                assertEquals(listOf(9, 9, 3), f.hw.transport.drop(start).map { it.operation })
                f.hw.acknowledgeHeldSeek()
                assertRetainedSeek(f, 900)
                assertEquals(nativeTraversal + 1, f.hw.traversal(prior.deck))
            } else f.settled()
            val commands = f.hw.transport.drop(start)
            println("overlapping Prepares reset=$reset seek=$seek newerPlay=$newerPlay r=$revision traversal=$traversal native=$nativeTraversal outcomes=$outcomes Main=$settlements recoveryRevisions=$recoveryRevisions commands=$commands nativePlaying=${f.hw.isPlaying(prior.deck)} intent=${f.player.playWhenReady} error=${f.player.playerError}")
            assertEquals(when {
                seek -> listOf(9, 9, 3, 1)
                newerPlay -> listOf(9, 9, 9, 1)
                reset != null -> listOf(9, 9, 1)
                else -> listOf(9, 9)
            }, commands.map { it.operation })
            if (reset != null) assertFalse(commands.last().playingBefore)
            assertTrue(commands.all { it.deck == prior.deck && it.identity == prior.identity && it.generation == prior.generation })
            if (!seek) {
                assertEquals(revision + if (newerPlay) 1 else 0, f.revision)
                assertEquals(traversal, f.playerField("seekRevision"))
                assertEquals(nativeTraversal, f.hw.traversal(prior.deck))
            }
            assertEquals(acceptedLoads, f.hw.acceptedLoads.toList())
            assertTrue(f.hw.isPlaying(prior.deck))
            assertTrue(f.player.isPlaying)
            assertNull(f.player.playerError)
        }
    }

    private fun failedOrdinaryOutput(f: Fixture, singlePoll: Boolean = false): Long {
        f.prepareOrdinary()
        f.drain("ordinary source ready paused") { f.player.preparationSettled && f.player.playbackState == Player.STATE_READY }
        f.settled()
        val same = f.hw.identity(0)
        assertNotEquals(0L, same)
        fun failurePublished() = f.player.playerError?.message?.startsWith("Audio output is unavailable") == true
        if (singlePoll) {
            // Drain any poll made due by setup while the route is still healthy.
            // Both loopers share the clock: idling Main *for* time after the first
            // failed poll can make its successor due before the recovery hold.
            awaitOwnerMarker(f)
            val failedSamples = f.hw.failedSamples
            val failedPolls = f.hw.failedPolls
            f.hw.breakOutput()
            Shadows.shadowOf(f.ownerLooper).runToNextTask()
            awaitOwnerMarker(f)
            f.main.idle()
            assertEquals(failedSamples + 1, f.hw.failedSamples)
            assertEquals(failedPolls + 1, f.hw.failedPolls)
            assertTrue("first route failure was not published", failurePublished())
        } else {
            f.hw.breakOutput()
            f.drain("route failure published", predicate = ::failurePublished)
        }
        assertFalse(f.player.playWhenReady)
        return same
    }

    @Test fun pauseDuringSuccessfulRecoveryRestoresSameAssignmentPausedThenFreshPlay() {
        Fixture().use { f ->
            val same = failedOrdinaryOutput(f)
            TransportGate().use { recovery ->
                f.hw.beforeRecovery = recovery::hold
                f.controller.play()
                f.drain("explicit native recovery entered", advanceOwner = false) { recovery.entered.count == 0L }
                f.controller.pause()
                f.drain("newer Pause reached the player", advanceOwner = false) { !f.player.playWhenReady }
            }
            f.drain("same source restored READY paused") { f.player.playerError == null && f.player.playbackState == Player.STATE_READY }
            f.settled()
            assertFalse(f.hw.isPlaying(0))
            assertTrue(f.hw.played.isEmpty())
            assertEquals(same, f.hw.identity(0))
            f.controller.play()
            f.drain("subsequent explicit Play reached the same decoder") { f.player.isPlaying }
            f.settled()
            assertEquals(listOf(9, 7, 2, 9, 9, 1), f.hw.transport.map { it.operation })
            assertEquals(same, f.hw.identity(0))
            assertEquals(1, f.hw.acceptedLoads.size)
        }
    }

    @Test fun focusDenialAndSeekOrHealthyPollCannotRecoverFailedOutput() {
        Fixture().use { f ->
            val same = failedOrdinaryOutput(f)
            f.hw.publishHealthyOutput()
            f.player.seekTo(900)
            f.settled()
            assertNotNull(f.player.playerError)
            assertEquals(listOf(9, 7, 2, 3), f.hw.transport.map { it.operation })
            val audio = Shadows.shadowOf(f.app.getSystemService(AudioManager::class.java))
            audio.setNextFocusRequestResponse(AudioManager.AUDIOFOCUS_REQUEST_FAILED)
            val revision = f.revision
            f.player.play()
            assertTrue(f.revision >= revision + 2) // the real service's focus listener supplied Pause
            assertFalse(f.player.playWhenReady)
            f.settled()
            assertNotNull(audio.lastAudioFocusRequest)
            assertNotNull(f.player.playerError)
            assertEquals(listOf(9, 7, 2, 3), f.hw.transport.map { it.operation })
            assertEquals(same, f.hw.identity(0))
        }
    }

    @Test fun enteredLoadedPrepareCannotReplayRetiredSource() = retireDuringLoadedPrepare(replaceAccount = false)

    @Test fun enteredLoadedPrepareCannotReplayRetiredAccount() = retireDuringLoadedPrepare(replaceAccount = true)

    private fun retireDuringLoadedPrepare(replaceAccount: Boolean) {
        Fixture().use { f ->
            val prior = playingOrdinary(f)
            val oldOccurrence = f.player.currentMediaItem!!.mediaId
            val start = f.hw.transport.size
            val revision = f.revision
            TransportGate().use { recovery ->
                f.hw.faultBeforeRecovery = true
                f.hw.beforeRecovery = recovery::hold
                f.player.prepare()
                f.drain("loaded Prepare entered sticky recovery", advanceOwner = false) { recovery.entered.count == 0L }
                assertEquals(revision, f.revision)
                if (replaceAccount) {
                    assertTrue(f.graph.session.accept(f.graph.session.beginIntent(), SecretTokens("c", "r-c", "other")))
                    f.drain("account observer retired the choice", advanceOwner = false) { f.player.mediaItemCount == 0 }
                } else {
                    f.player.clearMediaItems()
                    assertEquals(0, f.player.mediaItemCount)
                }
                assertFalse(f.loaded)
                assertNotEquals(oldOccurrence, f.player.currentMediaItem?.mediaId)
            }
            f.drain("old decoder retired") { f.hw.identity(prior.deck) == 0L }
            f.settled()
            val trace = f.hw.transport.drop(start)
            println("retirement account=$replaceAccount: $trace")
            assertEquals(1, f.hw.routeResets)
            assertEquals(listOf(9, 8), trace.filter { it.operation != 2 }.map { it.operation })
            assertTrue(trace.all { it.deck == prior.deck && it.identity == prior.identity && it.generation == prior.generation })
            assertEquals(1, f.hw.acceptedLoads.size)
            assertEquals(1, f.hw.played.size)
            assertNull(f.player.playerError)
        }
    }

    @Test fun naturalRepeatCanPlaySameAssignmentWithoutNewTransportRevision() {
        Fixture().use { f ->
            f.prepareOrdinary()
            f.settled()
            f.player.repeatMode = Player.REPEAT_MODE_ONE
            f.player.play()
            f.drain("first ordinary Play") { f.hw.played.size == 1 && f.player.isPlaying }
            val same = f.hw.identity(0)
            val revision = f.revision
            val occurrence = checkNotNull(f.player.currentMediaItem).mediaId
            val traversal = f.hw.traversal(0)
            // Prepare's deferred Pause can be superseded by explicit Play. Start
            // the repeat oracle at the first acknowledged Play, not at Prepare.
            val firstPlay = f.hw.transport.toList()
            assertEquals(listOf(9, 1), firstPlay.takeLast(2).map { it.operation })
            f.hw.cursor(0, 6000)
            f.hw.eof(0)
            f.drain("natural repeat Seek and fresh Play") { f.hw.played.size >= 2 && f.player.isPlaying }
            f.settled()
            assertEquals(revision, f.revision)
            assertEquals(same, f.hw.identity(0))
            val repeatCommands = f.hw.transport.drop(firstPlay.size)
            assertEquals(listOf(3, 1), repeatCommands.map { it.operation })
            assertTrue((listOf(firstPlay.last()) + repeatCommands).all {
                it.deck == 0 && it.identity == same && it.generation == same && !it.playingBefore
            })
            assertEquals(listOf(6000L, 0L), repeatCommands.map { it.position })
            assertEquals(traversal + 1, f.hw.traversal(0))
            assertEquals(occurrence, f.player.currentMediaItem?.mediaId)
            assertEquals(listOf(occurrence), f.completed)
            assertEquals(listOf(0, 0), f.hw.played.toList())
            assertTrue(f.hw.isPlaying(0) && f.player.isPlaying)
            assertEquals(1, f.hw.acceptedLoads.size)
            println("same-revision repeat $revision: ${f.hw.transport}")
        }
    }

    @Test fun failedSaveDoesNotReopenAfter401() = refuseReopen("failed save")
    @Test fun localLockDoesNotReopenAfter401() = refuseReopen("lock")
    @Test fun signOutDoesNotReopenAfter401() = refuseReopen("sign-out")
    @Test fun differentAccountLockDoesNotReopenAfter401() = refuseReopen("different account lock")
    @Test fun routeRevocationDoesNotReopenAfter401() = refuseReopen("route")
    @Test fun localPauseIntentDoesNotReopenAfter401() = refuseReopen("pause")

    private fun refuseReopen(retirement: String) {
        Fixture().use { f ->
            f.ordinary()
            f.app.rotate = true
            val live = java.util.concurrent.atomic.AtomicBoolean(true)
            val a = f.preview("A", live::get)
            f.drain("entered secure save") { f.app.saveEntered.count == 0L }
            when (retirement) {
                "failed save" -> f.app.failSave = true
                "lock" -> {
                    assertTrue(f.graph.session.lockLocal())
                    assertEquals(AuthState.LocalLocked, f.graph.session.state.value)
                    assertNull(f.graph.session.capture())
                    assertFalse(f.graph.session.rotationCurrent(f.scope)) // adopted rotation already withdrew tokens
                    assertFalse(f.graph.session.previewOwnerCurrent(f.scope))
                }
                "sign-out" -> f.graph.session.revoke()
                "different account lock" -> {
                    val session = f.graph.session
                    val replacement = session.beginIntent()
                    // Complete the replacement after the previous secure-store holder exits.
                    val accept = f.jobs.async(Dispatchers.IO) { session.accept(replacement, SecretTokens("c", "r-c", "different")) }
                    f.app.saveRelease.countDown()
                    f.drain("replacement accepted") { accept.isCompleted }
                    assertTrue(f.await(accept))
                    assertEquals("different", session.capture()?.accountId)
                    assertTrue(session.lockLocal())
                    assertEquals(AuthState.LocalLocked, session.state.value)
                    assertFalse(session.previewOwnerCurrent(f.scope))
                }
                "route" -> live.set(false)
                "pause" -> f.projection.pause()
            }
            f.app.saveRelease.countDown()
            assertFalse(retirement, f.await(a))
            assertEquals(retirement, listOf(f.app.expectedPreview("A", "a")), f.app.previewRequests.toList())
            assertEquals(listOf(0), f.hw.played.toList())
        }
    }
}

/** Observe the real assignment predicate, without substituting a grant or account result. */
@Implements(NativeCallbackPlayer::class, isInAndroidSdk = false)
class OrdinaryAssignmentSample {
    @RealObject private lateinit var player: NativeCallbackPlayer
    internal var afterSample: ((Boolean) -> Unit)? = null

    @Implementation protected fun assignmentCurrent(): Boolean = reflector(Real::class.java, player).assignmentCurrent().also { current ->
        if (Looper.myLooper() == Looper.getMainLooper()) afterSample?.let { callback ->
            afterSample = null
            callback(current)
        }
    }

    @ForType(NativeCallbackPlayer::class)
    interface Real { @Direct fun assignmentCurrent(): Boolean }
}

// Hold the real player account observer only. Service and native observation
// still use their production dispatchers.
internal class HeldAccountCollector : MainCoroutineDispatcher() {
    override val immediate: MainCoroutineDispatcher get() = this
    @Volatile private var initial: ArrayDeque<Runnable>? = ArrayDeque()
    override fun dispatch(context: CoroutineContext, block: Runnable) {
        val queue = initial
        if (queue != null) {
            check(Looper.myLooper() == Looper.getMainLooper())
            queue.addLast(block)
        } else Dispatchers.Main.dispatch(context, block)
    }
    fun release(): Int {
        val queue = initial ?: return 0
        check(Looper.myLooper() == Looper.getMainLooper())
        var continuations = 0
        while (queue.isNotEmpty()) {
            check(++continuations <= 32)
            queue.removeFirst().run()
        }
        initial = null
        return continuations
    }
}

private fun previewUrl(name: String) = "https://www.youtube.com/watch?v=SQPreview0$name"
internal data class PreviewRequest(val target: String, val method: String?, val body: String, val bearer: String?)
internal data class LibraryWirePage(val query: String, val offset: Int, val limit: Int = 20)
internal class LibraryPageGate(val query: String, val offset: Int, val limit: Int = 20, val fail: Boolean = false) {
    val entered = CountDownLatch(1)
    val release = CountDownLatch(1)
}

class PreviewHandoffApplication : SoundQApplication() {
    internal val fixture = HttpsFixture()
    internal val hardware = ProjectionPreviewHardware()
    internal var renderer: NativeCallbackCalls = hardware
    internal val saveEntered = CountDownLatch(1)
    internal val saveRelease = CountDownLatch(1)
    @Volatile internal var accountCollector: HeldAccountCollector? = null
    internal val previewRequests = CopyOnWriteArrayList<PreviewRequest>()
    internal val wirePaths = CopyOnWriteArrayList<String>()
    internal val libraryPages = CopyOnWriteArrayList<LibraryWirePage>()
    @Volatile internal var libraryFixtureRows = 0
    internal val libraryGates = CopyOnWriteArrayList<LibraryPageGate>()
    internal fun expectedPreview(name: String, generation: String) = PreviewRequest(
        fixture.server.url("/api/v1/discovery/preview").toString(), "POST", """{"url":"${previewUrl(name)}"}""", "Bearer $generation",
    )
    @Volatile internal var rotate = false
    @Volatile internal var previewFrames = 1000L
    @Volatile internal var beforeOrdinary: (Long) -> Unit = {}
    @Volatile internal var radioReply: ((RecordedRequest) -> MockResponse)? = null
    @Volatile internal var catalogReply: ((RecordedRequest) -> MockResponse)? = null
    @Volatile internal var afterHeaders: ((String) -> Unit)? = null
    @Volatile internal var holdPreviewTail: CountDownLatch? = null
    @Volatile internal var previewBody: mockwebserver3.MockResponseBody? = null
    @Volatile internal var failSave = false
    override fun onCreate() {
        val client = fixture.client.newBuilder().eventListener(object : okhttp3.EventListener() {
            override fun responseHeadersEnd(call: okhttp3.Call, response: okhttp3.Response) {
                afterHeaders?.invoke(response.request.url.encodedPath)
            }
        }).build()
        graph = AppGraph(this, fixture.endpoint, client, store = object : SessionStore {
            override fun load(endpoint: ApiEndpoint): SecretTokens? = null
            override fun save(endpoint: ApiEndpoint, tokens: SecretTokens) {
                if (tokens.access == "b") {
                    saveEntered.countDown(); check(saveRelease.await(8, TimeUnit.SECONDS)); check(!failSave)
                }
            }
            override fun clear() {}
        })
        check(graph.session.accept(graph.session.beginIntent(), SecretTokens("a", "r-a", "fixture")))
        fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                wirePaths += request.url.encodedPath
                if (request.url.encodedPath == "/api/v1/radio/recommendations") (radioReply ?: catalogReply)?.let { return it(request) }
                if (request.url.encodedPath.startsWith("/api/v1/catalog/")) catalogReply?.let { return it(request) }
                return when (request.url.encodedPath) {
                    "/api/v1/library" -> if (libraryFixtureRows > 0 && request.method == "GET") {
                        val offset = checkNotNull(request.url.queryParameter("offset")).toInt()
                        val limit = checkNotNull(request.url.queryParameter("limit")).toInt()
                        val query = request.url.queryParameter("q").orEmpty()
                        libraryPages += LibraryWirePage(query, offset, limit)
                        libraryGates.firstOrNull { it.offset == offset && it.query == query && it.limit == limit }?.let { gate ->
                            check(libraryGates.remove(gate)); gate.entered.countDown(); check(gate.release.await(10, TimeUnit.SECONDS))
                            if (gate.fail) return MockResponse.Builder().code(500).body("{}").build()
                        }
                        val page = (offset until minOf(offset + limit, libraryFixtureRows)).map { row ->
                            val (id, title) = if (query.isEmpty() && row == 120) 1 to "Ordinary" else (row + 10) to "Library $row"
                            """{"id":$id,"title":"$title","artist":"Fixture","duration_ms":6000,"is_liked":false,"analysis_summary":{"bpm":{"value":${120 + row % 100}}}}"""
                        }.joinToString(",")
                        MockResponse.Builder().body("""{"tracks":[$page],"total":$libraryFixtureRows,"limit":$limit,"offset":$offset}""").build()
                    } else if (accountCollector != null && request.method == "GET") {
                        MockResponse.Builder().body("""{"tracks":[{"id":2,"title":"Next","artist":"Fixture","duration_ms":6000,"is_liked":false}],"total":1,"limit":20,"offset":0}""").build()
                    } else MockResponse.Builder().code(404).build()
                    "/api/v1/auth/refresh" -> MockResponse.Builder().body(fixture.auth(access = "b")).build()
                    "/api/v1/discovery/preview" -> {
                        check(request.method == "POST" && request.headers["Accept"] == "audio/mpeg")
                        val body = checkNotNull(request.body).utf8()
                        val bearer = request.headers["Authorization"]
                        previewRequests += PreviewRequest(request.url.toString(), request.method, body, bearer)
                        check(JSONObject(body).getString("url") in listOf("A", "B", "C").map(::previewUrl))
                        if (rotate && bearer == "Bearer a") MockResponse.Builder().code(401).build()
                        else MockResponse.Builder().addHeader("Content-Type", "audio/mpeg").addHeader("X-SoundQ-Preview-Sample-Rate", 44100)
                            .addHeader("X-SoundQ-Preview-Frames", previewFrames).run {
                                (previewBody ?: holdPreviewTail?.let(::HeldPreviewBody))?.let { body(it) } ?: body("fixture")
                            }.build()
                    }
                    else -> MockResponse.Builder().code(404).build()
                }
            }
        }
    }
    override fun createCallbackLibraryPlayer(grants: ConcurrentHashMap<String, MediaGrant>, jobs: CoroutineScope): Player =
        NativeCallbackPlayer(graph, grants, jobs, renderer, object : NativeCallbackSource {
            override fun prepare(item: MediaItem, current: () -> Boolean): File {
                beforeOrdinary(item.mediaMetadata.extras!!.getLong("trackId"))
                check(current()); return File.createTempFile("preview-ordinary", ".encoded", graph.directory.apply { mkdirs() }).apply { writeText(item.mediaId) }
            }
            override fun acquire(item: MediaItem, current: () -> Boolean): NativePlaybackSource.OwnedTemporary {
                val file = prepare(item, current)
                // Supply the download receipt for BindGate. Otherwise digest IO posts an earlier
                // NativeListeningJournal.bind continuation indistinguishable from journal IO.
                val digest = if (hardware.trackBindReadiness) {
                    MessageDigest.getInstance("SHA-256").digest(file.readBytes()).joinToString("") { "%02x".format(it) }
                } else null
                return NativePlaybackSource.OwnedTemporary(
                    file, if (hardware.playAlongFixture) "a".repeat(64) else null, contentSha256 = digest,
                )
            }
        }, accountObserverDispatcher = accountCollector ?: Dispatchers.Main)
}

private class HeldPreviewBody(private val release: CountDownLatch) : mockwebserver3.MockResponseBody {
    override val contentLength = 8_192L
    override fun writeTo(sink: okio.BufferedSink) {
        sink.write(ByteArray(4_096)).flush()
        release.await(20, TimeUnit.SECONDS)
        sink.write(ByteArray(4_096)).flush()
    }
}

/** Half of an 8,192-byte song, then each step when released, then the rest with the last one. */
private class SteppedPreviewBody(vararg private val sizes: Int) : mockwebserver3.MockResponseBody {
    val steps = List(sizes.size + 1) { CountDownLatch(1) }
    override val contentLength = 8_192L
    override fun writeTo(sink: okio.BufferedSink) {
        sink.write(ByteArray(4_096)).flush()
        (sizes.toList() + (4_096 - sizes.sum())).forEachIndexed { index, size ->
            steps[index].await(20, TimeUnit.SECONDS)
            sink.write(ByteArray(size)).flush()
        }
    }
}

internal class ProjectionPreviewHardware : NativeCallbackCalls {
    data class OrdinaryLoad(val occurrence: String, val cursor: Long)
    data class PreviewLoad(val deck: Int, val generation: Long, val source: NativePlaybackSource.Growing)
    @Volatile var previewStillGrowing = false
    @Volatile var previewExtent = 264600L
    /** Previews keep waiting for bytes that have not arrived, like a seek past the download. */
    @Volatile var previewStarved = false
    @Volatile var firstRefill: CountDownLatch? = null
    @Volatile var fillsWaiting = 0
        private set
    val previewLoads = CopyOnWriteArrayList<PreviewLoad>()
    private data class Deck(val id: Long = 0, var position: Long = 0, var playing: Boolean = false,
                            var eof: Long = 0, var paused: Boolean = false, var traversal: Long = 1, var boundaryGain: Double = 1.0,
                            val initialSeek: Long = 0, var appliedSeek: Long = initialSeek,
                            var naturalEnd: NativeNaturalEndReceipt? = null, var endpointEofSeekSequence: Long = 0,
                            var fillError: Boolean = false)
    private val decks = Array(4) { Deck() }
    private var seekSequence = 0L
    private val io = Executors.newCachedThreadPool()
    val played = CopyOnWriteArrayList<Int>()
    val acceptedLoads = CopyOnWriteArrayList<OrdinaryLoad>()
    val ordinaryLoads get() = acceptedLoads.map { it.cursor }
    val previewOpened = ConcurrentHashMap.newKeySet<Int>()
    var playAlongFixture = false
    @Volatile var fadeArms = 0
        private set
    @Volatile var fadeCancels = 0
        private set
    @Volatile var beforeOrdinaryGain: (() -> Unit)? = null
    @Volatile var holdPreview = false
    @Volatile var holdPause = false
    @Volatile var refusePause = false
    @Volatile var pauseRequests = 0
    @Volatile var polls = 0
    data class Transport(val operation: Int, val deck: Int, val identity: Long, val generation: Long,
                         val position: Long, val playingBefore: Boolean, val outputError: Int)
    val transport = CopyOnWriteArrayList<Transport>()
    @Volatile var readyAssignment: Transport? = null
        private set
    private var outputError = 0
    @Volatile var faultBeforeRecovery = false
    @Volatile var failedSamples = 0
        private set
    @Volatile var failedPolls = 0
        private set
    private var outputRecoveryReceipt = 0L
    @Volatile var nextPostResetState: String? = null
    private var unreadPostResetState: String? = null
    @Synchronized fun takeUnreadPostResetState(): String? =
        unreadPostResetState.also { unreadPostResetState = null }
    val reopenResults = ConcurrentLinkedQueue<Boolean>()
    val reopenAttempts = CopyOnWriteArrayList<Boolean>()
    @Volatile var failPreviewReadiness = false
    @Volatile var holdSeek = false
    @Volatile var withholdAppliedSeek = false
    @Volatile var afterSeekAdmission: ((Long) -> Unit)? = null
    @Volatile var ordinaryDuration = 6_000L
    @Volatile var publishNaturalEnd = false
    @Volatile var refuseSeek = false
    @Volatile var refusedSeeks = 0
        private set
    private data class PendingSeek(val slot: Int, val target: Long, val sequence: Long)
    private var heldSeek: PendingSeek? = null
    data class SeekSample(val position: Long, val traversal: Long)
    val heldSeekSamples = CopyOnWriteArrayList<SeekSample>()
    @Synchronized fun acknowledgeHeldSeek() {
        val (slot, target, sequence) = checkNotNull(heldSeek)
        decks[slot].apply { position = target; traversal++; appliedSeek = sequence }
        heldSeek = null
    }

    @Volatile var routeResets = 0
        private set
    @Synchronized fun latchRouteFault() { outputError = -899 }
    @Volatile var holdOrdinaryReady = false
    @Volatile var trackBindReadiness = false
    @Volatile var bindReadinessSampled = false
        private set
    @Volatile var beforeRecovery: (() -> Unit)? = null
    @Synchronized fun publishHealthyOutput() { outputError = 0 }
    @Synchronized fun breakOutput() { outputError = 1; decks[0].playing = false }
    @Volatile internal var coherent = true
    private var generationOffset = 0L
    override fun open() = 1L
    @Synchronized override fun load(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long): Boolean {
        acceptedLoads += OrdinaryLoad(File(path).readText(), positionMs)
        decks[deck] = Deck(identity, positionMs, initialSeek = ++seekSequence)
        return true
    }
    @Synchronized override fun loadGrowing(handle: Long, deck: Int, input: NativePlaybackSource.Growing, identity: Long,
        generation: Long, positionMs: Long, speed: Double): Boolean {
        check(deck in 2..3 && identity == generation && positionMs == 0L && speed == 1.0)
        previewLoads += PreviewLoad(deck, generation, input)
        decks[deck] = Deck(generation); previewOpened.remove(deck)
        if (failPreviewReadiness) return true
        io.submit {
            while (true) {
                val available = input.awaitBytes(1)
                if (available < 0) return@submit
                if (available > 0) break
            }
            synchronized(this) { if (decks[deck].id == generation) previewOpened.add(deck) }
            if (!previewStarved) return@submit
            firstRefill?.await()
            synchronized(this) { fillsWaiting++ }
            while (input.awaitBytes(input.length) in 0 until input.length) Unit
            synchronized(this) { if (decks[deck].id == generation) decks[deck].fillError = true }
        }
        return true
    }
    val recoveryOutcomes = CopyOnWriteArrayList<NativeOutputRecovery>()
    @Synchronized override fun recoverOutput(handle: Long): NativeOutputRecovery {
        control(handle, 9, 0, 0.0, 0L)
        return recoveryOutcomes.last()
    }
    override fun seek(handle: Long, deck: Int, generation: Long, positionMs: Double): Long {
        val sequence = synchronized(this) {
            if (decks[deck].id != generation) return 0L
            if (refuseSeek) { refusedSeeks++; return 0L }
            if (control(handle, 3, deck, positionMs, 0L)) seekSequence else return 0L
        }
        afterSeekAdmission?.let { afterSeekAdmission = null; it(sequence) }
        return sequence
    }
    @Synchronized override fun control(handle: Long, operation: Int, deck: Int, value: Double, eventNanos: Long): Boolean {
        if (operation == 7 && deck == 0) beforeOrdinaryGain?.let {
            beforeOrdinaryGain = null
            it()
        }
        if (operation == 9 && faultBeforeRecovery) {
            faultBeforeRecovery = false
            latchRouteFault()
        }
        val d = decks[deck]
        if (deck == 0 && (operation == 9 || d.id != 0L && operation in listOf(1, 2, 3, 7, 8))) {
            transport += Transport(operation, deck, d.id, d.id + generationOffset, d.position, d.playing, outputError)
        }
        if (outputError != 0 && operation in listOf(1, 2, 3)) return false
        when (operation) {
            9 -> {
                beforeRecovery?.let { beforeRecovery = null; it() }
                if (outputError != 0) {
                    // callback_host.cpp quiesces only a failed/recovering route;
                    // it pauses all rendered assignments without seeking them.
                    decks.forEach { it.playing = false; it.paused = false }
                    val reopened = reopenResults.poll()?.also { reopenAttempts += it } ?: true
                    if (!reopened) {
                        recoveryOutcomes += NativeOutputRecovery.Failed
                        return false
                    }
                    if (reopenResults.isNotEmpty()) faultBeforeRecovery = true
                    outputError = 0
                    outputRecoveryReceipt = eventNanos
                    // Only a real Reset arms the next read, even with the typed path's zero stamp.
                    unreadPostResetState = nextPostResetState
                    nextPostResetState = null
                    routeResets++
                    recoveryOutcomes += NativeOutputRecovery.Reset
                } else recoveryOutcomes += NativeOutputRecovery.Healthy
            }
            1 -> { d.playing = true; d.paused = false; played += deck }
            2, 11 -> {
                // Handoff Pause needs its own acknowledgement even after the deck reached EOF.
                if (deck == 0 && d.id != 0L && (d.playing || operation == 11)) {
                    pauseRequests++
                    if (refusePause) return false
                    if (holdPause) return true
                }
                d.playing = false; d.paused = operation == 11
            }
            3 -> {
                val sequence = ++seekSequence
                if (holdSeek) { check(heldSeek == null); heldSeek = PendingSeek(deck, value.toLong(), sequence) }
                else { d.position = value.toLong(); d.traversal++; d.appliedSeek = sequence }
            }
            8 -> { decks[deck] = Deck(); previewOpened.remove(deck) }
        }
        return true
    }
    @Synchronized fun cursor(deck: Int, position: Long) { decks[deck].position = position }
    @Synchronized override fun crossfade(handle: Long, outgoing: Int, outgoingGeneration: Long, incoming: Int, incomingGeneration: Long, milliseconds: Long): Boolean {
        if (!playAlongFixture) return false
        check(decks[outgoing].id == outgoingGeneration && decks[incoming].id == incomingGeneration)
        if (milliseconds > 0) fadeArms++ else {
            fadeCancels++
            decks[outgoing].boundaryGain = 1.0
            decks[incoming].apply { boundaryGain = 1.0; playing = false }
        }
        return true
    }
    private var heldOverlapPublication: String? = null
    @Synchronized fun startPreMidpointOverlap(holdPublication: Boolean = false) {
        check(fadeArms == 1 && decks[0].playing && decks[1].id != 0L)
        if (holdPublication) heldOverlapPublication = snapshot()
        decks[0].apply { position = 4_500; boundaryGain = 0.93 }
        decks[1].apply { position = 400; boundaryGain = 0.35; playing = true }
    }
    @Synchronized fun releaseHeldOverlapPublication() { heldOverlapPublication = null }
    @Synchronized fun eof(deck: Int, natural: Boolean = true) = decks[deck].run {
        playing = false; eof++
        endpointEofSeekSequence = if (natural) 0L else appliedSeek
        if (natural) naturalEnd = NativeNaturalEndReceipt((naturalEnd?.count ?: 0) + 1, id, id, traversal)
    }
    @Synchronized fun applyHeldPause(position: Long) { decks[0].position = position; decks[0].playing = false; decks[0].paused = true }
    @Synchronized fun samplePause(position: Long, coherent: Boolean, generationOffset: Long) {
        applyHeldPause(position); this.coherent = coherent; this.generationOffset = generationOffset
    }
    @Synchronized fun identity(deck: Int) = decks[deck].id
    @Synchronized fun traversal(deck: Int) = decks[deck].traversal
    @Synchronized fun appliedSeek(deck: Int) = decks[deck].appliedSeek
    @Synchronized fun retime(deck: Int) { decks[deck].traversal++ }
    @Synchronized fun isPlaying(deck: Int) = decks[deck].playing
    @Synchronized fun empty() = decks.all { it.id == 0L }
    @Volatile var holdRendererSnapshot: CountDownLatch? = null
    override fun state(handle: Long): String {
        holdRendererSnapshot?.let { check(it.await(10, TimeUnit.SECONDS)) }
        return snapshot()
    }
    @Synchronized private fun snapshot(): String {
        polls++
        heldOverlapPublication?.let { return it }
        heldSeek?.let { (slot, _) -> heldSeekSamples += SeekSample(decks[slot].position, decks[slot].traversal) }
        // A test takes the unread value at its owner barrier before advancing polling.
        takeUnreadPostResetState()?.let { return it }
        if (outputError != 0) {
            failedSamples++
            if (Thread.currentThread().stackTrace.any { it.className.startsWith(NativeCallbackOwner::class.java.name + "\$poll\$") }) failedPolls++
        }
        return JSONObject().put("error", outputError).put("outputRecoveryReceipt", outputRecoveryReceipt).put("coherent", coherent).put("decks", JSONArray().apply {
            decks.forEachIndexed { slot, d ->
                val ready = d.id != 0L && (slot < 2 && !holdOrdinaryReady || slot in previewOpened && !holdPreview)
                if (slot == 0 && ready && readyAssignment == null) readyAssignment =
                    Transport(0, slot, d.id, d.id + generationOffset, d.position, d.playing, outputError)
                if (slot == 0 && ready && outputError == 0 && trackBindReadiness && !bindReadinessSampled) {
                    bindReadinessSampled = Thread.currentThread().stackTrace.any {
                        it.className.startsWith(NativeCallbackOwner::class.java.name + "\$snapshot\$")
                    }
                }
                put(JSONObject().put("traversalRevision", d.traversal).put("identity", d.id).put("generation", d.id + if (slot == 0) generationOffset else 0).put("positionMs", d.position)
                    .put("initialSeekSequence", d.initialSeek).put("appliedSeekSequence", if (withholdAppliedSeek) 0L else d.appliedSeek)
                    .put("durationMs", if (slot < 2) ordinaryDuration else previewExtent * 1000 / 44100).put("sourceRate", 44100).put("sourceFrames", if (slot < 2) ordinaryDuration * 441 / 10 else if (previewStillGrowing) 0 else previewExtent)
                    .put("ready", ready).put("preparing", d.id != 0L && !ready).put("playing", d.playing)
                    .put("handoffPaused", d.paused && !d.fillError).put("boundaryGain", d.boundaryGain).put("eofCount", d.eof).put("error", if (slot >= 2 && d.id != 0L && (failPreviewReadiness || d.fillError)) -1 else 0).put("openDecoders", if (d.id == 0L) 0 else 1)
                    .apply { if (publishNaturalEnd || slot < 2 && ordinaryDuration > 600_000L) {
                        put("rate", 1.0)
                        put("sourceFrame", d.position * 44.1)
                        put("endpointEofSeekSequence", d.endpointEofSeekSequence)
                        d.naturalEnd?.let { end ->
                            put("naturalEndCount", end.count); put("naturalEndGeneration", end.generation)
                            put("naturalEndIdentity", end.identity); put("naturalEndTraversalRevision", end.traversalRevision)
                        }
                    } })
            }
        }).apply { if (publishNaturalEnd || ordinaryDuration > 600_000L) put("naturalEndVersion", 1) }.toString()
    }
    override fun close(handle: Long) = true
    fun closeWorkers() { io.shutdownNow(); check(io.awaitTermination(8, TimeUnit.SECONDS)) }
}
