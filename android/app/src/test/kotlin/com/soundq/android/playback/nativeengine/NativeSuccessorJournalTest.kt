package com.soundq.android.playback.nativeengine

import android.app.Application
import android.content.ContextWrapper
import android.net.Uri
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.common.SimpleBasePlayer
import androidx.media3.session.MediaLibraryService
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaController
import androidx.media3.session.SessionCommand
import androidx.media3.session.SessionError
import androidx.media3.session.SessionResult
import com.soundq.android.playback.CLOCK_APPEND_REQUEST
import com.soundq.android.playback.CLOCK_SEEK
import com.soundq.android.playback.ControllerProjection
import com.soundq.android.playback.ClockDestination
import com.soundq.android.playback.ClockSeek
import com.soundq.android.playback.ClockSeekCustody
import com.soundq.android.playback.HeldAccountCollector
import com.soundq.android.playback.PlaybackProjection
import com.soundq.android.playback.PlayerClockMode
import com.soundq.android.playback.projectPlayerClock
import com.soundq.android.playback.system.SystemAudioInterruption
import kotlinx.serialization.json.Json
import com.google.common.util.concurrent.ListenableFuture
import com.soundq.android.AppGraph
import com.soundq.android.data.ApiEndpoint
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.SecretTokens
import com.soundq.android.data.SessionStore
import com.soundq.android.data.TrackId
import com.soundq.android.data.deviceaudio.*
import com.soundq.android.data.preferences.EndOfQueue
import com.soundq.android.playback.ListeningSpeedKey
import com.soundq.android.playback.ListeningSpeedPreferences
import com.soundq.android.playback.MediaGrant
import com.soundq.android.playback.PlaybackRef
import com.soundq.android.playback.ServiceLibraryContinuation
import com.soundq.android.playback.SoundQLibraryService
import com.soundq.android.playback.system.ServiceTransportPlayer
import java.io.File
import java.nio.ByteBuffer
import java.nio.file.Files
import java.time.Duration
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowEnvironment

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [30], application = Application::class, shadows = [NativeSuccessorJournalTest.StoragePermission::class])
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class NativeSuccessorJournalTest {
    @Implements(Environment::class)
    class StoragePermission : ShadowEnvironment() {
        companion object {
            @JvmStatic @Implementation(minSdk = 30) fun isExternalStorageManager() = false
        }
    }

    @Test fun reviewPauseThenPlayAcrossProjectionDeadlineDoesNotSplitTransport() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true))
        f.hardware.holdCutPause = true
        val transport = ServiceTransportPlayer(f.player) { true }
        transport.pause()
        f.drain("exact Pause dispatched") { f.hardware.cutPauses.isNotEmpty() }
        transport.play()
        val pending = f.pendingOperations().toList()
        assertEquals(2, pending.size)
        f.whileRotationSaving {
            f.hardware.publishNaturalReceipt = true
            f.hardware.holdCutPause = false
            f.drain("exact Pause applied with both public operations settled") {
                !f.hardware.bufferedOutput(1) && pending.all { it.isDone }
            }
        }
        f.drain("same B promoted") { f.accepted.size == 1 && f.player.currentMediaItem?.mediaId == f.items[1].mediaId }
        assertEquals("ready B must not publish live Play intent while paused with no native Play owed",
            f.player.playWhenReady, f.hardware.bufferedOutput(1))
        assertEquals("only the acknowledged Pause succeeded", 1, pending.count { runCatching { it.get(1, TimeUnit.SECONDS) }.isSuccess })
        assertFalse(f.player.playWhenReady); assertEquals(listOf(0), f.hardware.plays)
        transport.play()
        f.drain("new Play after refusal reaches the paused B") { f.player.isPlaying && f.hardware.bufferedOutput(1) }
        assertEquals(listOf(0, 1), f.hardware.plays)
    }

    @Test fun reviewClockSeekWithServiceQueueIncarnationFence() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural(); f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        var queue = 0
        f.player.addListener(object : Player.Listener {
            override fun onTimelineChanged(timeline: androidx.media3.common.Timeline, reason: Int) {
                if (reason == Player.TIMELINE_CHANGE_REASON_PLAYLIST_CHANGED) queue++
            }
        })
        val service = f.installClockService()
        val captured = service.incarnation()
        f.hardware.holdInitialSeekAck = true
        val task = service.seek()
        try {
            f.hardware.publishNaturalReceipt = true
            f.drain("service listener rotated queue, replay reloaded A before native ACK") {
                queue > 0 && captured != service.incarnation() && f.hardware.loads.size == 3 && f.player.playbackState == Player.STATE_READY
            }
            assertFalse(task.isCompleted)
            assertEquals(f.items[0], f.player.currentMediaItem)
            f.hardware.holdInitialSeekAck = false
            f.drain("promoted B and clock command completed") { f.accepted.size == 1 && task.isCompleted }
            assertTrue("the actual Media3 promotion invalidated the caller's queue incarnation before seek replay; queue=$queue loads=${f.hardware.loads}", runBlocking { task.await() })
        } finally { task.cancel() }
    }

    private fun holdRegisteredQueueClock(f: Fixture, direct: Boolean = false, observePromotionFirst: Boolean = false): HeldQueueClock {
        val (a, b, rawX) = f.items
        val x = rawX.buildUpon().setMediaMetadata(rawX.mediaMetadata.buildUpon()
            .setExtras(Bundle(rawX.mediaMetadata.extras!!).apply { putLong("durationMs", DURATION) }).build()).build()
        f.player.setMediaItems(listOf(x, a), 1, 0)
        f.armNatural()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        val port = f.installProjectionClockService()
        val projection = port.projection
        f.drain("registered MediaController sees exact [X, A] clock") {
            projectPlayerClock(projection.state.value, PlayerClockMode.Queue).destination(1500L) == ClockDestination(x.mediaId, 1500L)
        }
        val before = projection.state.value
        assertEquals(a.mediaId, before.selectedOccurrence)
        val staleWire = ClockSeek(checkNotNull(before.clockAuthority), PlayerClockMode.Queue, 1500L, ClockDestination(x.mediaId, 1500L))
        val request = UUID.randomUUID().toString()
        val results = mutableListOf<Boolean>()
        val poll = if (observePromotionFirst) f.holdNativePoll() else null
        val readsBeforeSeek = f.hardware.polls.get()
        f.hardware.holdInitialSeekAck = true
        val wireReply = if (direct) port.sendWire(staleWire, request) else null
        if (!direct) projection.seekClock(before, PlayerClockMode.Queue, 1500L, { true }, request) { results += it }
        try {
            // The suspended seek retries after 10 ms. Advancing the usual 50 ms here
            // can put its second read ahead of the poll that must publish B separately.
            f.drain("real service admitted Queue request before hidden publication", advanceTime = { !observePromotionFirst }) {
                port.selectionEpoch() == 1L && (!observePromotionFirst || f.hardware.polls.get() > readsBeforeSeek)
            }
            if (observePromotionFirst) assertEquals(1, f.hardware.polls.get() - readsBeforeSeek)
            f.hardware.publishNaturalReceipt = true
        } finally { poll?.close() }
        if (observePromotionFirst) {
            f.deliverCurrentNativeAndMainTurns()
            assertEquals("registered controller separately saw the committed B promotion", b.mediaId, projection.state.value.selectedOccurrence)
            assertEquals(request, projection.state.value.clockSeekAppend?.request)
        }
        // X opens on real IO. Pump its due work without racing the simulated
        // seek deadline ahead of the load, then let the native poll publish X.
        f.drain("registered controller sees exact [X, A, B] and X owes native seek ACK",
            advanceTime = { f.player.preparationSettled }) {
            projection.state.value.let { it.sourceQueueIncarnation != before.sourceQueueIncarnation && it.selectedOccurrence == x.mediaId && it.queue.size == 3 } &&
                f.hardware.loads.size == 3 && f.player.preparationSettled && f.player.playbackState == Player.STATE_READY &&
                NativeCallbackSnapshot.parse(f.player.nativeDiagnostics()).deck.let { it.ready && it.generation == f.hardware.loads.last().second }
        }
        val loaded = NativeCallbackSnapshot.parse(f.player.nativeDiagnostics()).deck
        assertTrue("X loaded with a native seek", loaded.initialSeekSequence > 0)
        assertEquals("the renderer has not acknowledged X yet", 0L, loaded.appliedSeekSequence)
        val after = projection.state.value
        val append = checkNotNull(after.clockSeekAppend)
        assertEquals(request, append.request)
        assertEquals(before.sourceQueueIncarnation to after.sourceQueueIncarnation, append.before to append.after)
        assertEquals(before.sessionIdentity to after.sessionIdentity, append.beforeSession to append.afterSession)
        assertNotEquals(before.sessionIdentity, after.sessionIdentity)
        assertEquals(listOf(x.mediaId, a.mediaId, b.mediaId), after.queue.map { it.occurrenceId })
        assertEquals(listOf(a.mediaId, b.mediaId, x.mediaId), f.acquired)
        assertTrue("the controller still owns this seek across the append",
            ClockSeekCustody(before, staleWire.destination, request).accepts(after))
        assertTrue("real native cursor receipt is still owed", results.isEmpty() && wireReply?.isDone != true)
        return HeldQueueClock(port, after, staleWire, results, wireReply)
    }

    private class HeldQueueClock(val port: Fixture.ProjectionClockPort,
        val after: PlaybackProjection, val staleWire: ClockSeek, val results: List<Boolean>, val wireReply: ListenableFuture<SessionResult>?)

    @Test fun registeredQueueClockAcknowledgesDifferentTargetAcrossHiddenAppend() = Fixture(authoredSuccessor = false).use { f ->
        val held = holdRegisteredQueueClock(f)
        f.hardware.holdInitialSeekAck = false
        f.drain("exact seek reply returned through MediaController") { held.results.isNotEmpty() }
        assertEquals(listOf(true), held.results)
        assertEquals(held.staleWire.destination.occurrence, f.player.currentMediaItem?.mediaId)
        assertEquals(1500L, f.player.currentPosition)

        val oldWire = held.port.sendWire(held.staleWire)
        f.drain("old authority refused by registered service, not just controller dispatch") { oldWire.isDone }
        assertEquals(SessionError.ERROR_INVALID_STATE, oldWire.get().resultCode)
        assertEquals(1L, held.port.selectionEpoch())
        assertEquals(3, f.hardware.loads.size)
    }

    @Test fun registeredQueueClockAcknowledgesDifferentTargetAfterObservedPromotion() = Fixture(authoredSuccessor = false).use { f ->
        val held = holdRegisteredQueueClock(f, observePromotionFirst = true)
        val receipt = checkNotNull(field(f.player, "clockSeekReceipt"))
        assertEquals(1500L, field(receipt, "target"))
        assertEquals("X loaded at the requested cursor", true, field(receipt, "loadedAtTarget"))
        assertEquals(false, field(receipt, "acknowledged"))

        // Deliver the first poll with X's applied sequence before advancing the seek deadline.
        f.holdNativePoll().use { f.hardware.holdInitialSeekAck = false }
        f.deliverCurrentNativeAndMainTurns()
        val x = NativeCallbackSnapshot.parse(f.player.nativeDiagnostics()).deck
        assertEquals(field(receipt, "generation"), x.generation)
        assertTrue(x.initialSeekSequence > 0)
        assertEquals(x.initialSeekSequence, x.appliedSeekSequence)
        assertEquals("the player consumed X's native receipt", true, field(receipt, "acknowledged"))
        f.drain("exact seek reply returned through MediaController") { held.results.isNotEmpty() }
        assertEquals(listOf(true), held.results)
        assertEquals(held.staleWire.destination.occurrence, f.player.currentMediaItem?.mediaId)
        assertEquals(1500L, f.player.currentPosition)
    }

    @Test fun registeredQueueClockRefusesAnUnacknowledgedLoadAtTheTarget() = Fixture(authoredSuccessor = false).use { f ->
        val held = holdRegisteredQueueClock(f, direct = true, observePromotionFirst = true)
        val reply = checkNotNull(held.wireReply)
        assertEquals(held.staleWire.destination.occurrence, f.player.currentMediaItem?.mediaId)
        assertEquals(1500L, f.player.currentPosition)
        // The published cursor is not the renderer's applied sequence. Keep that
        // sequence withheld for the entire production seek deadline.
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(8))
        f.drain("service refused the unacknowledged seek", advanceTime = { false }) { reply.isDone }
        assertEquals(SessionError.ERROR_INVALID_STATE, reply.get().resultCode)
    }

    @Test fun registeredQueueClockRejectsUnrelatedQueueOrJamRotationWhileAwaitingNativeAck() {
        for (jamOnly in listOf(false, true)) Fixture(authoredSuccessor = false).use { f ->
            val held = holdRegisteredQueueClock(f, direct = true)
            val projection = held.port.projection
            val after = held.after
            if (jamOnly) {
                f.rotateJamForClock()
                held.port.publishExtras()
            } else {
                val b = f.player.getMediaItemAt(2)
                f.player.replaceMediaItem(2, b.buildUpon().setMediaId("unrelated-occurrence").build())
            }
            f.drain("unrelated rotation delivered to the registered controller") {
                projection.state.value.let { it.sessionIdentity != after.sessionIdentity &&
                    (jamOnly || it.sourceQueueIncarnation != after.sourceQueueIncarnation) }
            }
            assertEquals(after.selectedOccurrence, projection.state.value.selectedOccurrence)
            if (jamOnly) assertEquals(after.sourceQueueIncarnation, projection.state.value.sourceQueueIncarnation)
            val reply = checkNotNull(held.wireReply)
            f.hardware.holdInitialSeekAck = false
            f.drain("rotated request settled as refused by the service itself") { reply.isDone }
            assertEquals(SessionError.ERROR_INVALID_STATE, reply.get().resultCode)
            assertNull(projection.state.value.clockSeekAppend)
        }
    }

    @Test fun reviewedPauseThenAcceptedPlayTargetsThePromotedAssignment() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural(); f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true)); f.hardware.holdCutPause = true
        val transport = ServiceTransportPlayer(f.player) { true }
        transport.pause(); f.drain("qualified Pause dispatched") { f.hardware.cutPauses.isNotEmpty() }
        transport.play(); val pending = f.pendingOperations().toList(); assertEquals(2, pending.size)
        f.hardware.holdCutPause = false
        f.drain("quiet while publication pending") { !f.hardware.bufferedOutput(1) }
        assertEquals(listOf(0), f.hardware.plays)
        f.hardware.publishNaturalReceipt = true
        f.drain("later Play really replayed on B") { pending.all { it.isDone } && f.hardware.bufferedOutput(1) && f.player.isPlaying }
        pending.forEach { it.get(1, TimeUnit.SECONDS) }
        assertTrue(f.player.playWhenReady); assertEquals(listOf(0, 1), f.hardware.plays)
    }

    @Test fun serviceClockSeekCannotCarryASecondQueueChangeWhileAwaitingAck() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural(); f.hardware.publishNaturalReceipt = false; assertTrue(f.hardware.crossNatural())
        f.hardware.holdInitialSeekAck = true
        val service = f.installClockService(); val before = service.incarnation(); val task = service.seek()
        f.hardware.publishNaturalReceipt = true
        f.drain("exact append admitted, A reloaded and still owes its native ACK") {
            before != service.incarnation() && f.hardware.loads.size == 3 && f.player.playbackState == Player.STATE_READY
        }
        assertFalse(task.isCompleted); val afterAppend = service.incarnation()
        val replacement = f.items[1].buildUpon().setMediaId("replacement-occurrence").build()
        f.player.replaceMediaItem(1, replacement) // Same A, queue size and B's backing; different occurrence.
        assertEquals(replacement, f.player.getMediaItemAt(1))
        assertNotEquals(afterAppend, service.incarnation()); assertEquals(f.items[0], f.player.currentMediaItem)
        f.hardware.holdInitialSeekAck = false
        f.drain("second queue rotation refused") { task.isCompleted }
        assertFalse(runBlocking { task.await() }); assertEquals(listOf(0, 1, 0), f.hardware.loads.map { it.first })
    }

    /** A song's Library copy can be replaced while it waits in the queue. Nobody's turn changes. */
    @Test fun aRowReplacedByAnotherKeepsEveryTurnInAShuffledQueue() = Fixture(authoredSuccessor = false, includePlayNextRow = true).use { f ->
        f.player.setMediaItems(f.items); f.player.shuffleModeEnabled = true
        fun turns() = f.player.currentTimeline.let { line ->
            generateSequence(line.getFirstWindowIndex(true)) { line.getNextWindowIndex(it, Player.REPEAT_MODE_OFF, true) }.takeWhile { it >= 0 }.toList()
        }
        val before = turns(); assertEquals(f.items.size, before.size)
        repeat(10) { n ->
            val row = f.items.indices.filter { it != f.player.currentMediaItemIndex }.let { it[n % it.size] }
            f.player.replaceMediaItem(row, f.player.getMediaItemAt(row).buildUpon().setMediaId("copy-$n").build())
            assertEquals("copy-$n", f.player.getMediaItemAt(row).mediaId); assertEquals(before, turns())
        }
    }

    @Test fun serviceClockSeekRefusesUnrelatedInsertionAndRevokedAccount() {
        for (revoke in listOf(false, true)) Fixture(authoredSuccessor = false).use { f ->
            f.armNatural(); f.hardware.publishNaturalReceipt = false; assertTrue(f.hardware.crossNatural())
            val service = f.installClockService(); val task = service.seek()
            if (revoke) f.retireAccount() else {
                // An unrelated edit retains A and appends another row. A's presence is not admission.
                f.player.addMediaItem(f.items[2])
            }
            f.hardware.publishNaturalReceipt = true
            f.drain("stale service command refused") { task.isCompleted }
            assertFalse(runBlocking { task.await() })
            assertEquals(2, f.hardware.loads.size)
        }
    }

    @Test fun ordinaryShuffledPlayNextPrecedesLowerIndexManualWithoutChangingAppendOrder() {
        for (playNext in listOf(false, true)) Fixture(authoredSuccessor = false, encoded = true, includePlayNextRow = true).use { f ->
            val (a, b, manual, raw) = f.items
            val transport = ServiceTransportPlayer(f.player) { true }
            transport.setMediaItems(listOf(a, b), 1, 1700L)
            transport.shuffleModeEnabled = true
            transport.addMediaItem(0, manual)
            assertEquals(listOf(2, 0, 1), f.player.nativeTraversalForTest())
            val added = raw.buildUpon().setMediaMetadata(raw.mediaMetadata.buildUpon()
                .setExtras(Bundle(raw.mediaMetadata.extras!!).apply { putBoolean("playNext", playNext) }).build()).build()
            transport.addMediaItem(3, added)
            assertEquals(listOf(manual, a, b, added), f.queue())
            assertEquals(b, transport.currentMediaItem)
            assertEquals(if (playNext) listOf(2, 3, 0, 1) else listOf(2, 0, 3, 1), f.player.nativeTraversalForTest())
            assertEquals(if (playNext) added else manual, transport.getMediaItemAt(transport.nextMediaItemIndex))
        }
    }

    @Test fun staleRadioAppendCannotPauseOrRetireReplacementPlayback() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        val stale = f.accountVersion()
        f.retireAccount()
        f.drain("prior account removed") { f.player.mediaItemCount == 0 }
        assertNotEquals(stale, f.accountVersion())
        f.installReplacement()
        f.startTail()
        val service = f.installClockService()
        val before = f.grants.toMap()
        val revision = service.transport.revision
        fun append(epoch: Long) = service.add(MediaItem.Builder().setMediaId("3").setRequestMetadata(
            MediaItem.RequestMetadata.Builder().setExtras(Bundle().apply {
                putBoolean("manual", true); putBoolean("playNext", true); putString("expectedEpoch", epoch.toString())
            }).build()).build())
        val error = runCatching { append(stale).get(1, TimeUnit.SECONDS) }.exceptionOrNull()
        assertTrue(error?.cause is SafeFailure)
        f.deliverCurrentNativeAndMainTurns()
        assertTrue("Stale radio append paused the replacement", f.player.isPlaying)
        assertTrue(f.player.playWhenReady)
        assertEquals(revision, service.transport.revision)
        assertEquals(listOf(f.items[1]), f.queue())
        assertEquals(before, f.grants)
        val admitted = append(f.accountVersion()).get(1, TimeUnit.SECONDS).single()
        assertTrue(admitted.mediaMetadata.extras!!.getBoolean("playNext"))
        assertTrue(f.grants.containsKey(admitted.localConfiguration!!.uri.toString()))
    }

    @Test fun enablingShuffleKeepsThePendingManualPrefixBeforeContext() =
        Fixture(authoredSuccessor = false, encoded = true).use { f ->
            val (a, b, manual) = f.items
            val rows = listOf(a, manual, b)
            f.player.setMediaItems(rows)
            f.player.shuffleModeEnabled = true
            assertEquals(rows, f.queue())
            assertEquals(a, f.player.currentMediaItem)
            assertEquals(manual, f.player.getMediaItemAt(f.player.nextMediaItemIndex))
            assertEquals(listOf(0, 1, 2), f.player.nativeTraversalForTest())
        }

    @Test fun restoringShuffleKeepsManualRequestsInOrderFromTheSavedCursor() {
        for (alreadyEnabled in listOf(false, true))
            Fixture(authoredSuccessor = false, encoded = true, includePlayNextRow = true).use { f ->
                val (prior, current, first, second) = f.items
                val rows = listOf(prior, current, first, second)
                f.player.shuffleModeEnabled = alreadyEnabled
                f.player.restoringShuffle(true) { f.player.setMediaItems(rows, 1, 1700L) }
                f.player.shuffleModeEnabled = true
                assertEquals(rows, f.queue())
                assertEquals(current, f.player.currentMediaItem)
                assertEquals(1700L, f.player.currentPosition)
                assertEquals(listOf(1, 2, 3, 0), f.player.nativeTraversalForTest())
            }
    }

    @Test fun committedAddQueuesBehindThePromotedSongNotBehindTheOldCursor() =
        Fixture(authoredSuccessor = false, includePlayNextRow = true).use { f ->
            f.armNatural(); f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural())
            val picks = f.items.drop(2)
            val transport = ServiceTransportPlayer(f.player) { true }
            transport.addMediaItems(transport.currentMediaItemIndex + 1, picks)
            val pending = f.pendingOperations().single()
            assertFalse(pending.isDone)
            f.hardware.publishNaturalReceipt = true
            f.drain("manual batch applied after radio promotion") { pending.isDone && f.accepted.size == 1 }
            pending.get(1, TimeUnit.SECONDS)
            val incoming = f.accepted.single().incoming
            assertEquals(listOf(f.items.first(), incoming) + picks, f.queue())
            assertEquals(incoming, transport.currentMediaItem)
            assertEquals(picks.first(), transport.getMediaItemAt(transport.nextMediaItemIndex))
        }

    @Test fun committedPlayNextResolvesAgainstPromotedSelection() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural(); f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        val d = f.items[2]
        val next = d.buildUpon().setMediaMetadata(d.mediaMetadata.buildUpon().setExtras(Bundle(d.mediaMetadata.extras!!).apply { putBoolean("playNext", true) }).build()).build()
        f.player.addMediaItem(f.player.currentMediaItemIndex + 1, next)
        val pending = f.pendingOperations().single()
        f.hardware.publishNaturalReceipt = true
        f.drain("insertion applied after promotion") { pending.isDone && f.accepted.size == 1 }
        assertEquals(listOf(f.items[0], f.accepted.single().incoming, next), f.queue())
        assertEquals(next, f.player.getMediaItemAt(f.player.nextMediaItemIndex))
    }

    @Test fun deferredShuffledPlayNextPrecedesTheRemainingManualPrefix() =
        Fixture(authoredSuccessor = false, encoded = true, includePlayNextRow = true).use { f ->
            val (a, rawB, c, rawD) = f.items
            val b = rawB.buildUpon().setMediaMetadata(rawB.mediaMetadata.buildUpon()
                .setExtras(Bundle(rawB.mediaMetadata.extras!!).apply {
                    putBoolean("manual", true); putString("origin", "Manual"); putBoolean("playNext", true)
                }).build()).build()
            val d = rawD.buildUpon().setMediaMetadata(rawD.mediaMetadata.buildUpon()
                .setExtras(Bundle(rawD.mediaMetadata.extras!!).apply { putBoolean("playNext", true) }).build()).build()
            val transport = ServiceTransportPlayer(f.player) { true }
            transport.setMediaItems(listOf(a, c))
            transport.shuffleModeEnabled = true
            // Put B first in traversal without moving physical C.
            transport.addMediaItem(2, b)
            f.setEndOfQueue(EndOfQueue.SimilarTrackRadio)
            f.hardware.incomingReady = true
            f.startTail()
            f.drain("queued manual B armed ahead of physical C") { f.hardware.naturalArm > 0 }
            val incoming = checkNotNull(f.hardware.assignment(1))
            assertEquals(listOf(a, c, b), f.queue())
            assertEquals(a, transport.currentMediaItem)
            assertEquals(b.mediaId, transport.getMediaItemAt(transport.nextMediaItemIndex).mediaId)
            f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural(buffered = true))
            transport.addMediaItem(transport.currentMediaItemIndex + 1, d)
            val operation = f.pendingOperations().single()
            assertFalse(operation.isDone)
            assertTrue(f.accepted.isEmpty())

            f.hardware.publishNaturalReceipt = true
            f.drain("B receipt and deferred public Play Next settle") { operation.isDone && f.accepted.size == 1 }
            operation.get(1, TimeUnit.SECONDS)
            assertEquals(incoming, f.accepted.single().receipt.incomingAssignment)
            assertEquals(listOf(a, c, b, d), f.queue())
            assertEquals(b.mediaId, transport.currentMediaItem?.mediaId)
            assertEquals(d.mediaId, transport.getMediaItemAt(transport.nextMediaItemIndex).mediaId)
            assertEquals(listOf(0, 2, 3, 1), f.player.nativeTraversalForTest())
        }

    @Test fun committedExplicitClearAndSingleRemovalAreDistinct() {
        for (clear in listOf(false, true)) Fixture(authoredSuccessor = false).use { f ->
            f.armNatural(); f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural())
            val transport = ServiceTransportPlayer(f.player) { true }
            if (clear) transport.clearMediaItems() else transport.removeMediaItem(0)
            val pending = f.pendingOperations().single()
            f.hardware.publishNaturalReceipt = true
            f.drain("removal replay settled") { pending.isDone && f.accepted.size == 1 }
            assertEquals(if (clear) emptyList() else listOf(f.accepted.single().incoming), f.queue())
            if (clear) f.drain("Clear stopped and drained the accepted decoder") { f.readers[1].closed && !f.hardware.bufferedOutput(1) }
        }
    }

    @Test fun committedPauseStopsExactDeckBeforeSecureSaveCanPublish() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural(); val identity = f.hardware.assignment(1)!!
        f.whileRotationSaving {
            assertTrue(f.hardware.crossNatural(buffered = true)); f.player.pause()
            val operation = f.pendingOperations().single()
            f.drain("exact hidden Pause confirmed while publication held") { !f.hardware.bufferedOutput(1) }
            assertEquals(listOf(1 to identity), f.hardware.cutPauses)
            f.drain("Pause settles independently of the projection deadline") { operation.isDone }
            operation.get(1, TimeUnit.SECONDS)
            assertTrue(f.accepted.isEmpty())
        }
        f.drain("same decoder published paused") { f.accepted.size == 1 && !f.player.playWhenReady }
        assertFalse(f.hardware.bufferedOutput(1)); assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun stopAloneQuietsCommittedDeckDuringHeldSaveAndTearsDown() {
        for (pastDeadline in listOf(false, true)) Fixture(authoredSuccessor = false).use { f ->
            f.armNatural()
            val incoming = checkNotNull(f.hardware.assignment(1))
            val outgoing = checkNotNull(f.hardware.assignment(0))
            lateinit var operation: ListenableFuture<*>
            f.whileRotationSaving {
                assertTrue(f.hardware.crossNatural(buffered = true))
                f.hardware.holdCutPause = true
                ServiceTransportPlayer(f.player) { true }.stop()
                operation = f.pendingOperations().single()
                f.drain("Stop submitted the exact Pause or reached its old projection timeout") {
                    f.hardware.cutPauses.isNotEmpty() || operation.isDone
                }
                assertEquals(listOf(1 to incoming), f.hardware.cutPauses)
                assertTrue("Pause admission alone is not silence", f.hardware.bufferedOutput(1))
                assertFalse(operation.isDone)
                f.hardware.holdCutPause = false
                f.drain("matching post-block Pause ACK before secure save releases") {
                    f.hardware.acknowledgedHandoffPause() == (1 to incoming)
                }
                assertFalse(f.hardware.bufferedOutput(1))
                assertTrue(f.accepted.isEmpty())
                if (pastDeadline) {
                    f.hardware.heldUnloadDeck = 1
                    try {
                        f.drain("receipt deadline detached B and entered its exact unassign") { f.hardware.unassignPending() == 1 }
                        assertEquals(incoming, f.hardware.assignment(1))
                        assertEquals(outgoing, f.hardware.assignment(0))
                        assertTrue(f.readers.take(2).none { it.closed })
                        // Deliver a fresh periodic sample while only B's drain and
                        // the same-account save are still held, before A can retire.
                        assertEquals(outgoing, f.captureOwnerPoll().decks[0].identity)
                        shadowOf(Looper.getMainLooper()).idle()
                        assertFalse("Stop still owes B's exact drain", operation.isDone)
                    } finally { f.hardware.heldUnloadDeck = -1 }
                    f.drain("the same Stop completed ordinary teardown without a publishable receipt") {
                        operation.isDone && f.retirementSettled()
                    }
                    operation.get(1, TimeUnit.SECONDS)
                    assertTrue(f.readers.take(2).all { it.closed })
                    assertTrue(f.accepted.isEmpty())
                    assertTrue(f.queue().none { it.mediaId == f.items[1].mediaId })
                }
            }
            f.drain("the original Stop has drained both assignments") { operation.isDone && f.retirementSettled() }
            operation.get(1, TimeUnit.SECONDS)
            assertEquals(Player.STATE_IDLE, f.player.playbackState)
            assertFalse(f.player.playWhenReady)
            assertNull(f.hardware.assignment(0)); assertNull(f.hardware.assignment(1))
            assertTrue(f.readers.take(2).all { it.closed })
            assertEquals(listOf(0), f.hardware.plays)
            assertEquals(listOf(1 to incoming), f.hardware.cutPauses)
        }
    }

    @Test fun admittedStopOutlivesWithdrawalOfOnlyTheCommittedIncomingGrant() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val outgoing = checkNotNull(f.hardware.assignment(0))
        val incoming = checkNotNull(f.hardware.assignment(1))
        val outgoingGrant = f.grants.getValue(f.uris[0])
        val incomingGrant = f.grants.getValue(f.uris[1])
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true))
        f.hardware.holdCutPause = true
        f.hardware.heldUnloadDeck = 1
        val transport = ServiceTransportPlayer(f.player) { true }
        val stop: ListenableFuture<*>
        val play: ListenableFuture<*>
        val stopSettledBeforeBDrain: Boolean
        try {
            transport.stop()
            stop = f.pendingOperations().single()
            f.drain("the public Stop entered its exact B Pause") { f.hardware.cutPauses.isNotEmpty() }
            assertEquals(listOf(1 to incoming), f.hardware.cutPauses)
            assertTrue(f.hardware.bufferedOutput(1))
            assertNull(f.hardware.acknowledgedHandoffPause())
            transport.play()
            play = f.pendingOperations().single { it !== stop }
            assertTrue(f.grants.remove(f.uris[1], incomingGrant))
            f.drain("observer detached B while its native Pause ACK remained held") { field(f.player, "successor") == null }
            assertTrue(f.hardware.bufferedOutput(1))
            assertSame(outgoingGrant, f.grants[f.uris[0]])
            assertTrue(f.accountCurrent(outgoingGrant))
            assertTrue(f.accepted.isEmpty())

            f.hardware.holdCutPause = false
            f.drain("B Pause ACK arrived and exact B unassign is now held") { f.hardware.unassignPending() == 1 }
            assertEquals(1 to incoming, f.hardware.acknowledgedHandoffPause())
            assertEquals(incoming, f.hardware.assignment(1))
            assertEquals(outgoing, f.hardware.assignment(0))
            assertFalse(f.readers[0].closed); assertFalse(f.readers[1].closed)
            stopSettledBeforeBDrain = stop.isDone
        } finally {
            f.hardware.holdCutPause = false
            f.hardware.heldUnloadDeck = -1
        }
        f.drain("Stop, dependent Play and the retirement tail settled") {
            stop.isDone && play.isDone && f.retirementSettled()
        }
        assertEquals(Player.STATE_IDLE, transport.playbackState)
        assertFalse("Stop finished before B's exact drain", stopSettledBeforeBDrain)
        stop.get(1, TimeUnit.SECONDS)
        assertTrue("deferred Play must not inherit an unavailable receipt", runCatching { play.get(1, TimeUnit.SECONDS) }.isFailure)
        assertNull(f.hardware.assignment(0)); assertNull(f.hardware.assignment(1))
        assertTrue(f.readers.take(2).all { it.closed })
        assertEquals(listOf(1 to incoming), f.hardware.cutPauses)
        assertEquals(listOf(0), f.hardware.plays)
        assertFalse(transport.playWhenReady)

        f.hardware.countPublishedReceiptPolls = true
        val before = f.hardware.polls.get()
        f.hardware.publishNaturalReceipt = true
        f.drain("withheld receipt arrived after exact Stop drains") { f.hardware.polls.get() > before }
        assertEquals(Player.STATE_IDLE, transport.playbackState)
        assertEquals(listOf(f.items[0]), f.queue())
        assertSame(outgoingGrant, f.grants[f.uris[0]])
        assertFalse(f.grants.containsKey(f.uris[1]))
        assertTrue(f.accepted.isEmpty()); assertTrue(f.completed.isEmpty())
    }

    @Test fun newerSelectionOrAccountSupersedesStopWhileDetachedBDrains() {
        for (replaceAccount in listOf(false, true)) Fixture(authoredSuccessor = false).use { f ->
            f.armNatural()
            val transport = ServiceTransportPlayer(f.player) { true }
            val outgoingGrant = f.grants.getValue(f.uris[0])
            f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural(buffered = true))
            f.hardware.holdCutPause = true
            f.hardware.heldUnloadDeck = 1
            val stop: ListenableFuture<*>
            try {
                transport.stop()
                stop = f.pendingOperations().single()
                f.drain("Stop entered B's exact Pause") { f.hardware.cutPauses.isNotEmpty() }
                assertNotNull(f.grants.remove(f.uris[1]))
                f.drain("B detached before newer ownership") { field(f.player, "successor") == null }
                f.hardware.holdCutPause = false
                f.drain("B drain entered and remains held") { f.hardware.unassignPending() == 1 }
                assertFalse(stop.isDone)
                val previousEpoch = field(f.player, "epoch")
                if (replaceAccount) {
                    f.retireAccount()
                    f.drain("account retirement advanced canonical selection") { field(f.player, "epoch") != previousEpoch }
                    assertFalse(f.accountCurrent(outgoingGrant))
                } else {
                    transport.setMediaItem(f.items[2])
                    assertNotEquals(previousEpoch, field(f.player, "epoch"))
                    transport.prepare()
                    transport.play()
                }
            } finally {
                f.hardware.holdCutPause = false
                f.hardware.heldUnloadDeck = -1
            }
            f.drain("old Stop settled behind B's drain") { stop.isDone && f.readers.take(2).all { it.closed } }
            assertTrue(stop.isCancelled)
            assertTrue(f.accepted.isEmpty())
            if (replaceAccount) {
                assertEquals(emptyList<MediaItem>(), f.queue())
                assertEquals(listOf(0), f.hardware.plays)
            } else {
                f.drain("new explicit selection reached playback despite old Stop") { f.player.isPlaying }
                assertEquals(f.items[2], f.player.currentMediaItem)
                assertEquals(listOf(0, 0), f.hardware.plays)
                assertFalse(f.readers[2].closed)
            }
        }
    }

    @Test fun accountVersionAloneSupersedesStopWhileDetachedBDrains() {
        val accountCollector = HeldAccountCollector()
        Fixture(authoredSuccessor = false, accountObserverDispatcher = accountCollector).use { f ->
            f.armNatural()
            val outgoing = checkNotNull(f.hardware.assignment(0))
            val incoming = checkNotNull(f.hardware.assignment(1))
            f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural(buffered = true))
            f.hardware.heldUnloadDeck = 1
            try {
                ServiceTransportPlayer(f.player) { true }.stop()
                val stop = f.pendingOperations().single()
                f.drain("Stop acknowledged its exact cut Pause") { f.hardware.acknowledgedHandoffPause() == (1 to incoming) }
                assertNotNull(f.grants.remove(f.uris[1]))
                f.drain("B detached and awaits exact unassign") { f.hardware.unassignPending() == 1 }
                assertFalse(stop.isDone)
                f.holdNativePoll().use {
                    val epoch = field(f.player, "epoch")
                    val version = f.accountVersion()
                    f.retireAccount() // Same account ID, new version; both retirement observers are held.
                    assertNotEquals(version, f.accountVersion())
                    f.hardware.heldUnloadDeck = -1
                    f.drain("old Stop settled after exact B drain") { stop.isDone }
                    assertTrue(stop.isCancelled)
                    assertEquals(epoch, field(f.player, "epoch"))
                    assertEquals(outgoing, f.hardware.assignment(0))
                    assertFalse(f.readers[0].closed)
                    assertNull(f.hardware.assignment(1)); assertTrue(f.readers[1].closed)
                    assertTrue(f.accepted.isEmpty()); assertEquals(listOf(0), f.hardware.plays)
                }
            } finally {
                f.hardware.heldUnloadDeck = -1
                assertTrue(accountCollector.release() > 0)
            }
            f.drain("real account retirement drained A") { f.readers[0].closed && f.retirementSettled() }
            assertNull(f.hardware.assignment(0)); assertTrue(f.queue().isEmpty())
        }
    }

    @Test fun refusedCommittedPauseDrainsHiddenAssignmentWithoutPublishingIt() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural(); val incoming = f.hardware.assignment(1)!!
        f.hardware.publishNaturalReceipt = false; f.hardware.refuseCutPause = true
        assertTrue(f.hardware.crossNatural(buffered = true)); f.player.pause()
        f.drain("refused exact pause forced reserved decoder to retire") {
            f.readers[1].closed && !f.grants.containsKey(f.uris[1]) && f.hardware.assignment(1) == null
        }
        assertEquals(listOf(1 to incoming), f.hardware.cutPauses)
        assertEquals(f.items[0], f.player.currentMediaItem); assertFalse(f.player.playWhenReady)
        assertTrue(f.accepted.isEmpty()); assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun committedClockSeekWaitsForAppliedOccurrenceOrRefusesWithoutReceipt() {
        for (revoke in listOf(false, true)) Fixture(authoredSuccessor = false).use { f ->
            f.armNatural(); f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural())
            var current = true
            val task = CoroutineScope(Dispatchers.Main.immediate).async { f.player.seekClock(0, 1500L) { current } }
            try {
                assertNull("unapplied seek acquired a receipt", field(f.player, "clockSeekReceipt"))
                if (revoke) current = false
                f.hardware.holdInitialSeekAck = true
                f.hardware.publishNaturalReceipt = true
                if (!revoke) {
                    f.drain("A reloaded at target but not acknowledged") { f.hardware.loads.size == 3 && f.player.playbackState == Player.STATE_READY }
                    assertFalse(task.isCompleted)
                    f.hardware.holdInitialSeekAck = false
                }
                f.drain("clock result settled") { task.isCompleted }
                assertEquals(!revoke, runBlocking { task.await() })
                if (revoke) assertEquals(2, f.hardware.loads.size) else {
                    assertEquals(f.items[0], f.player.currentMediaItem); assertEquals(1500L, f.player.currentPosition)
                    assertEquals(listOf(0, 1, 0), f.hardware.loads.map { it.first })
                }
            } finally { task.cancel() }
        }
    }

    @Test fun maskedPromotionRetainsDiscardedBackingUntilReaderClose() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val incoming = f.grants.getValue(f.uris[1]); val mask = com.google.common.util.concurrent.SettableFuture.create<Any?>()
        val field = SimpleBasePlayer::class.java.getDeclaredField("pendingOperations").apply { isAccessible = true }
        @Suppress("UNCHECKED_CAST") val pending = field.get(f.player) as MutableSet<ListenableFuture<*>>
        pending.add(mask)
        val closing = CountDownLatch(1); val release = CountDownLatch(1)
        try {
            assertTrue(f.hardware.crossNatural()); f.drain("masked promotion") { f.accepted.size == 1 && f.readers[0].closed }
            f.readers[1].beforeClose = { closing.countDown(); check(release.await(8, TimeUnit.SECONDS)) }
            f.failSaveThenRetryOffMain(); f.drain("B entered destruction") { closing.count == 0L }
            assertSame(incoming, f.grants[f.uris[1]]); assertTrue(f.player.retainsNaturalSourceGrant(f.uris[1], incoming))
        } finally { release.countDown(); pending.remove(mask) }
        f.drain("discarded B grant retired after close") { f.readers[1].closed && !f.grants.containsKey(f.uris[1]) }
    }

    @Test fun privatelyReadyCandidateNeverDisplacesAnInsertedPlayNext() = Fixture(authoredSuccessor = false).use { f ->
        f.startTail()
        val permit = f.captureNaturalOwner()
        assertTrue(f.stageNatural(permit))
        f.drain("hidden reader assigned before readiness") { f.hardware.assignment(1) != null }
        assertNull(f.readyNatural(permit))
        f.hardware.incomingReady = true
        f.drain("exact spare deck ready and armed before outgoing EOF") { f.readyNatural(permit) != null && f.hardware.naturalArm > 0 }
        val ready = checkNotNull(f.readyNatural(permit))
        assertEquals(f.items[1], ready.item)
        assertEquals(f.hardware.assignment(1), ready.assignment)
        assertEquals(1, ready.deck)
        assertEquals(1, f.player.mediaItemCount)
        assertFalse(f.player.hasNextMediaItem())
        assertEquals(f.items[0], f.player.currentMediaItem)
        assertEquals(0, f.readers[1].binds.get())
        assertFalse(f.hardware.armed)
        f.hardware.advance(0, 10_000)
        f.drain("incumbent still advancing") { f.player.currentPosition >= 10_000L }
        f.player.addMediaItem(f.player.currentMediaItemIndex + 1, f.items[2])
        assertNull(f.readyNatural(permit))
        assertFalse(f.hardware.crossNatural())
        f.drain("Play Next reached through ordinary EOF") { f.player.currentMediaItem == f.items[2] && f.player.isPlaying }
        assertEquals(listOf(f.items[0], f.items[2]), (0 until f.player.mediaItemCount).map(f.player::getMediaItemAt))
        assertEquals(listOf(0, 0), f.hardware.plays)
        assertTrue(f.readers[1].closed)
        assertFalse(f.grants.containsKey(f.uris[1]))
    }

    @Test fun ordinaryNextPreparesOnlyNearEofAndNativeCutReusesTheExactAssignment() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        f.hardware.incomingReady = true
        f.startTail()
        f.hardware.advance(0, 20_000)
        f.drain("early acknowledged cursor") { f.player.currentPosition == 20_000L }
        assertEquals(listOf(f.items.first().mediaId), f.acquired)
        assertNull(f.hardware.assignment(1))
        f.hardware.advance(0, DURATION - 10_000)
        f.drain("settled near-end observation") { f.player.currentPosition == DURATION - 10_000 && f.player.preparationSettled }
        f.drainJournalPoll()
        val before = f.captureOwnerPoll()
        f.deliverCurrentNativeAndMainTurns()
        val standby = f.hardware.assignment(1)
        val acquisitionCount = f.acquired.size
        val loads = f.hardware.loads.toList()
        val arm = f.hardware.naturalArm
        assertEquals(f.items[0], f.player.currentMediaItem)
        assertEquals(f.items, f.queue())
        assertTrue(f.completed.isEmpty())
        assertTrue(f.accepted.isEmpty())
        assertTrue(before.decks[0].playing)
        assertFalse(f.hardware.armed)
        val cut = f.hardware.crossNatural()
        f.drain("selected and playing next occurrence") { f.player.currentMediaItem == f.items[1] && f.player.isPlaying }
        f.drainJournalPoll()
        println("ordinary EOF: pre-acquisitions=$acquisitionCount loads=$loads arm=$arm cut=$cut; " +
            "settled acquisitions=${f.acquired.size} loads=${f.hardware.loads} plays=${f.hardware.plays}")
        assertEquals(2, acquisitionCount)
        assertNotNull(standby)
        assertEquals(standby, before.decks[1].generation)
        assertTrue(before.decks[1].ready && !before.decks[1].playing && before.decks[1].sourceFrame == 0.0)
        assertTrue(cut)
        assertEquals(arm, f.accepted.single().receipt.token)
        assertEquals(standby, f.accepted.single().receipt.incomingAssignment)
        assertEquals(standby, f.hardware.assignment(1))
        assertEquals(f.items.map { it.mediaId }, f.acquired)
        assertEquals(loads, f.hardware.loads)
        assertEquals(listOf(0), f.hardware.plays)
        assertEquals(listOf(f.items[0].mediaId), f.completed)
        assertEquals(f.items, f.queue())
    }

    @Test fun radioWaitsForTheOutgoingDecoderBeforeSpendingItsTailAttempt() =
        Fixture(authoredSuccessor = false, encoded = true).use { f ->
            f.setEndOfQueue(EndOfQueue.SimilarTrackRadio)
            f.insertManual()
            f.armOrdinaryNext()
            val firstArm = f.hardware.naturalArm
            f.hardware.heldUnloadDeck = 0
            try {
                assertTrue(f.hardware.crossNatural())
                f.drain("manual song playing while the previous decoder is still assigned") {
                    f.player.currentMediaItem == f.items[2] && f.player.isPlaying && f.hardware.unassignPending() == 0
                }
                f.hardware.advance(1, DURATION - 10_000)
                f.drain("tail clock advanced into the radio window") { f.player.currentPosition == DURATION - 10_000 }
                assertNull(f.player.captureNaturalSuccessorOwner())
            } finally { f.hardware.heldUnloadDeck = -1 }
            f.drain("tail eligible once the outgoing slot drains") { f.player.captureNaturalSuccessorOwner() != null }
            val permit = f.captureNaturalOwner()
            assertTrue(f.stageNatural(permit))
            f.drain("radio armed on the released slot") { f.hardware.naturalArm > firstArm && f.readyNatural(permit) != null }
            assertEquals(listOf(f.items[0], f.items[2]), f.queue())
            assertEquals(listOf(0, 2, 1).map { f.items[it].mediaId }, f.acquired)
            assertTrue(f.player.isPlaying)
        }

    @Test fun radioWaitsForThePromotedSongsJournalBeforeSpendingItsTailAttempt() =
        Fixture(authoredSuccessor = false, encoded = true).use { f ->
            f.setEndOfQueue(EndOfQueue.SimilarTrackRadio)
            f.armNatural()
            val firstArm = f.hardware.naturalArm
            f.holdJournal().use {
                assertTrue(f.hardware.crossNatural())
                f.drain("radio song playing and outgoing decoder drained") {
                    f.accepted.size == 1 && f.player.isPlaying && f.hardware.assignment(0) == null &&
                        field(f.player, "retiringSuccessors") == 0
                }
                f.hardware.advance(1, DURATION - 10_000)
                f.drain("radio song advanced while history is pending") { f.player.currentPosition == DURATION - 10_000 }
                assertEquals(-1L, f.journal.stamp(1))
                assertNull(f.player.captureNaturalSuccessorOwner())
            }
            f.drain("history settled before the next attempt") { f.player.captureNaturalSuccessorOwner() != null }
            val permit = f.captureNaturalOwner()
            assertTrue(f.player.stageNaturalSuccessor(permit, f.items[2]) { true })
            f.drain("second recommendation armed on the released decoder") {
                f.hardware.naturalArm > firstArm && f.readyNatural(permit) != null
            }
            assertEquals(f.items.map { it.mediaId }, f.acquired)
            assertEquals(2, f.player.mediaItemCount)
            assertTrue(f.player.isPlaying)
        }

    @Test fun ordinaryNextKeepsEnteredAcquisitionAcrossEof() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        f.onAcquire = { i ->
            if (i == 1) { entered.countDown(); check(release.await(8, TimeUnit.SECONDS)) }
        }
        f.hardware.incomingReady = true
        f.startTail()
        try {
            f.hardware.advance(0, DURATION - 5_000)
            f.drain("next source acquisition entered before EOF") { entered.count == 0L }
            assertTrue(f.player.isPlaying)
            f.hardware.eof(0)
            f.drain("waiting at EOF for the entered acquisition") { f.player.playbackState == Player.STATE_BUFFERING }
            assertFalse(f.player.isPlaying)
            assertTrue(f.player.playWhenReady)
            assertEquals(listOf(0), f.hardware.plays)
        } finally { release.countDown() }
        f.drain("next plays once after the late source arrives") { f.player.currentMediaItem == f.items[1] && f.player.isPlaying }
        f.drainJournalPoll()
        println("entered at EOF: acquisitions=${f.acquired.size} loads=${f.hardware.loads} plays=${f.hardware.plays}")
        assertEquals(f.items.map { it.mediaId }, f.acquired)
        assertEquals(listOf(0, 1), f.hardware.loads.map { it.first })
        assertEquals(listOf(0, 1), f.hardware.plays)
        assertEquals(listOf(f.items[0].mediaId), f.completed)
        assertTrue(f.accepted.isEmpty()) // No native frame-zero receipt was earned.
        assertEquals(0L, f.hardware.naturalArm)
    }

    @Test fun ordinaryNextRetriesOnlyTransientColdAcquisitionOnce() {
        for (failure in listOf(SafeFailure.Reason.Network, SafeFailure.Reason.AudioUnavailable,
                SafeFailure.Reason.Uncertain, SafeFailure.Reason.Retired)) Fixture(encoded = true).use { f ->
            f.useDefaultAdvance()
            val attempts = AtomicInteger()
            f.onAcquire = { i -> if (i == 1 && attempts.incrementAndGet() == 1) throw SafeFailure(failure) }
            f.startTail()
            f.hardware.eof(0) // No poll in the lead window: the next occurrence is now demanded.
            f.drain("demanded source settled for $failure") {
                f.player.currentMediaItem == f.items[1] && f.player.preparationSettled && (f.player.isPlaying || f.player.playerError != null)
            }
            f.drainJournalPoll()
            println("cold advance: failure=$failure attempts=${attempts.get()} loads=${f.hardware.loads} plays=${f.hardware.plays}")
            val recoverable = failure == SafeFailure.Reason.Network
            assertEquals(if (recoverable) 2 else 1, attempts.get())
            assertEquals(recoverable, f.player.isPlaying)
            assertEquals(recoverable, f.player.playerError == null)
            assertEquals(if (recoverable) listOf(0, 0) else listOf(0), f.hardware.plays)
            assertEquals(if (recoverable) 2 else 1, f.hardware.loads.size)
            assertEquals(listOf(f.items[0].mediaId), f.completed)
        }
    }

    @Test fun ordinaryNextUsesShuffledOccurrenceAndRearmsAfterPlayNext() =
        Fixture(authoredSuccessor = false, encoded = true, includePlayNextRow = true).use { f ->
            f.useDefaultAdvance()
            val (a, b, c, raw) = f.items
            val d = raw.buildUpon().setMediaMetadata(raw.mediaMetadata.buildUpon().setExtras(
                Bundle(raw.mediaMetadata.extras!!).apply { putBoolean("playNext", true) }).build()).build()
            val transport = ServiceTransportPlayer(f.player) { true }
            transport.setMediaItems(listOf(a, b, c))
            transport.shuffleModeEnabled = true // The three-row permutation must differ from canonical order.
            assertEquals(listOf(0, 2, 1), f.player.nativeTraversalForTest())
            f.armOrdinaryNext()
            val token = f.hardware.naturalArm
            assertEquals(listOf(a.mediaId, c.mediaId), f.acquired)
            f.hardware.heldUnloadDeck = 1
            try {
                transport.addMediaItem(1, d)
                f.drain("overridden standby held through unassign") { f.hardware.unassignPending() == 1 }
                assertEquals(token, f.hardware.lastRevokedToken)
                assertEquals(listOf(a.mediaId, c.mediaId), f.acquired)
                assertTrue(f.player.isPlaying)
            } finally { f.hardware.heldUnloadDeck = -1 }
            f.drain("manual override armed") { f.hardware.naturalArm > token }
            val assignment = checkNotNull(f.hardware.assignment(1))
            assertTrue(f.hardware.crossNatural())
            f.drain("manual occurrence selected without replacing the queue") { f.accepted.size == 1 }
            assertEquals(assignment, f.accepted.single().receipt.incomingAssignment)
            assertEquals(d, f.player.currentMediaItem)
            assertEquals(listOf(a, d, b, c), f.queue())
            assertEquals(listOf(0, 1, 3, 2), f.player.nativeTraversalForTest())
            assertEquals(c, f.player.getMediaItemAt(f.player.nextMediaItemIndex))
            assertEquals(listOf(a.mediaId, c.mediaId, d.mediaId), f.acquired)
            assertEquals(listOf(0), f.hardware.plays)
        }

    @Test fun ordinaryNextRespectsPausedPreparationRepeatOneAndRepeatAllWrap() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        f.hardware.incomingReady = true
        f.player.setMediaItems(f.items, 1, DURATION - 5_000)
        f.player.repeatMode = Player.REPEAT_MODE_ALL
        f.player.prepare()
        f.drain("paused near-end prepare") { f.player.playbackState == Player.STATE_READY && f.player.preparationSettled }
        f.drainJournalPoll()
        assertFalse(f.player.playWhenReady)
        assertEquals(listOf(f.items.last().mediaId), f.acquired)
        f.player.repeatMode = Player.REPEAT_MODE_ONE
        f.player.play()
        f.drain("Repeat One playing") { f.player.isPlaying }
        f.drainJournalPoll()
        assertEquals(listOf(f.items.last().mediaId), f.acquired)
        f.player.repeatMode = Player.REPEAT_MODE_ALL
        f.drain("Repeat All wraps to first occurrence") { f.hardware.naturalArm > 0 }
        assertEquals(f.items.reversed().map { it.mediaId }, f.acquired)
        assertTrue(f.hardware.crossNatural())
        f.drain("traversal head promoted") { f.player.currentMediaItemIndex == 0 && f.player.isPlaying }
        assertEquals(listOf(f.items.last().mediaId), f.completed)
        assertEquals(listOf(0), f.hardware.plays)
        assertEquals(f.items, f.queue())
    }

    @Test fun ordinaryNextKeepsPublishedShuffleBatchSeparateFromTheEndOfQueue() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        val published = f.items.map { row -> row.buildUpon().setMediaMetadata(row.mediaMetadata.buildUpon()
            .setExtras(Bundle(row.mediaMetadata.extras!!).apply { putString("origin", "Continuation") }).build()).build() }
        f.player.setMediaItems(published)
        f.armOrdinaryNext()
        assertNull(f.player.captureNaturalSuccessorOwner())
        assertTrue(f.hardware.crossNatural())
        f.drain("playing last published shuffle occurrence") { f.player.currentMediaItem == published[1] && f.player.isPlaying }
        f.hardware.advance(1, DURATION - 5_000)
        f.drain("real tail remains eligible for separate continuation") { f.player.captureNaturalSuccessorOwner() != null }
        f.hardware.eof(1)
        f.drain("ordinary final EOF") { f.player.playbackState == Player.STATE_ENDED }
        assertEquals(published, f.queue())
        assertEquals(published.map { it.mediaId }, f.acquired)
        assertEquals(f.acquired, f.completed)
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun ordinaryNextWithdrawsArmedDeckForPauseStopRemovalOrRevocation() {
        for (action in listOf("pause", "stop", "remove", "grant", "account")) Fixture(encoded = true).use { f ->
            f.useDefaultAdvance()
            f.armOrdinaryNext()
            val token = f.hardware.naturalArm
            when (action) {
                "pause" -> f.player.pause()
                "stop" -> f.player.stop()
                "remove" -> f.player.removeMediaItem(1)
                "grant" -> f.grants.remove(f.uris[1])
                "account" -> f.retireAccount()
            }
            f.drain("$action revoked the exact arm and drained standby") {
                f.hardware.lastRevokedToken == token && f.retirementSettled() && f.hardware.assignment(1) == null
            }
            assertFalse(f.encodedFiles[1].single().exists())
            assertTrue(f.accepted.isEmpty())
            assertEquals(listOf(0), f.hardware.plays)
            if (action == "remove" || action == "grant") {
                assertTrue(f.player.isPlaying)
                assertFalse(f.hardware.crossNatural())
                f.drain("$action settled without adopting stale audio") {
                    if (action == "remove") f.player.playbackState == Player.STATE_ENDED else f.player.playerError != null
                }
                assertEquals(listOf(0), f.hardware.plays)
            } else assertFalse(f.player.playWhenReady)
        }
    }

    @Test fun ordinaryNextDoesNotSpeculateOnAnotherOccurrenceOfTheSameSource() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        val uri = "soundq://track/1/replay"
        f.grants[uri] = MediaGrant(f.grants.getValue(f.uris.first()).scope, TrackId(1))
        val replay = f.items.first().buildUpon().setUri(uri).setMediaId(f.items.last().mediaId).build()
        f.player.setMediaItems(listOf(f.items.first(), replay))
        f.startTail()
        f.hardware.advance(0, DURATION - 5_000)
        f.drain("near-end current occurrence checkpoint") { f.firstServerHistory()?.bookmark?.positionMs == DURATION - 5_000 }
        f.drainJournalPoll()
        assertEquals(listOf(f.items.first().mediaId), f.acquired)
        assertEquals(0L, f.hardware.naturalArm)
        f.hardware.eof(0)
        f.drain("fresh replay through normal Prepare") { f.player.currentMediaItem == replay && f.player.isPlaying }
        assertNotNull(f.firstServerHistory())
        assertNull(f.firstServerHistory()?.bookmark)
        assertEquals(0L, f.player.currentPosition)
        assertEquals(listOf(f.items.first().mediaId), f.completed)
        assertEquals(listOf(0, 0), f.hardware.plays)
    }

    @Test fun ordinaryNextLatchesFailedStandbyUntilDemandedAtEof() {
        for (stage in listOf("acquire", "decoder", "deadline")) Fixture(encoded = true).use { f ->
            f.useDefaultAdvance()
            val attempts = AtomicInteger()
            f.onAcquire = { i -> if (i == 1 && attempts.incrementAndGet() == 1 && stage == "acquire")
                throw SafeFailure(SafeFailure.Reason.Network) }
            f.startTail()
            f.hardware.advance(0, DURATION - 10_000)
            if (stage != "acquire") {
                f.drain("assigned but unready spare") { f.hardware.assignment(1) != null }
                if (stage == "decoder") f.hardware.incomingError = 7
                else {
                    f.drain("native readiness wait entered") { f.hardware.sawIncomingReadinessWait }
                    shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(15_001))
                    f.drain("existing readiness deadline releases the spare") { f.hardware.assignment(1) == null }
                }
            }
            f.drain("$stage failed standby released") { attempts.get() > 0 && f.player.preparationSettled && f.retirementSettled() }
            f.hardware.incomingError = 0
            f.hardware.incomingReady = true
            f.player.pause()
            f.drain("paused current") { !f.hardware.bufferedOutput(0) }
            f.player.play()
            f.drain("resumed current") { f.player.isPlaying && f.hardware.bufferedOutput(0) }
            f.hardware.advance(0, DURATION - 1_000)
            f.drain("post-failure cursor") { f.player.currentPosition == DURATION - 1_000 }
            repeat(5) { f.drainJournalPoll() }
            assertEquals(1, attempts.get())
            assertNull(f.hardware.assignment(1))
            assertEquals(0L, f.hardware.naturalArm)
            assertNull(f.player.playerError)
            f.hardware.eof(0)
            f.drain("only foreground demand can try the failed row again") { f.player.currentMediaItemIndex == 1 && f.player.isPlaying }
            assertEquals(2, attempts.get())
            assertEquals(listOf(f.items.first().mediaId), f.completed)
            assertEquals(listOf(0, 0, 0), f.hardware.plays)
        }
    }

    @Test fun ordinaryNextExhaustedRetryStopsOnTheFailedRowInsteadOfSkipping() =
        Fixture(authoredSuccessor = false, encoded = true).use { f ->
            f.useDefaultAdvance()
            f.player.setMediaItems(f.items)
            f.onAcquire = { i -> if (i == 1) throw SafeFailure(SafeFailure.Reason.Network) }
            f.startTail()
            f.hardware.eof(0)
            f.drain("bounded failure") { f.player.playerError != null && f.player.preparationSettled && f.retirementSettled() }
            repeat(3) { f.drainJournalPoll() }
            assertEquals(f.items[1], f.player.currentMediaItem)
            assertEquals(listOf(0, 1, 1).map { f.items[it].mediaId }, f.acquired)
            assertEquals(listOf(0), f.hardware.plays)
            assertFalse(f.player.playWhenReady)
            assertEquals(f.items, f.queue())
        }

    @Test fun ordinaryNextRetainedSelectionKeepsItsRetryWhenTheRestOfTheQueueChanges() {
        for (shuffle in listOf(false, true))
            Fixture(authoredSuccessor = false, encoded = true, includePlayNextRow = true).use { f ->
                f.useDefaultAdvance()
                f.player.setMediaItems(f.items)
                val release = CountDownLatch(1)
                val entered = CountDownLatch(1)
                val attempts = AtomicInteger()
                f.onAcquire = { i -> if (i == 1 && attempts.incrementAndGet() == 1) {
                    entered.countDown()
                    check(release.await(8, TimeUnit.SECONDS))
                    throw SafeFailure(SafeFailure.Reason.Network)
                } }
                f.startTail()
                try {
                    f.hardware.eof(0)
                    f.drain("B is demanded") { entered.count == 0L && f.player.currentMediaItem == f.items[1] }
                    if (shuffle) f.player.shuffleModeEnabled = true else f.player.moveMediaItem(3, 2)
                    assertEquals(f.items[1], f.player.currentMediaItem)
                } finally { release.countDown() }
                f.drain("demanded retry settled") { f.player.preparationSettled }
                assertEquals(2, attempts.get())
                f.drain("retained B plays") { f.player.isPlaying }
                assertEquals(f.items[1], f.player.currentMediaItem)
                assertEquals(listOf(0, 0), f.hardware.plays)
                assertEquals(listOf(f.items.first().mediaId), f.completed)
                assertNull(f.player.playerError)
            }
    }

    @Test fun ordinaryPreparationWaitsAcrossASaveAfterNativeLoadAndPlaysOnce() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        f.hardware.coherent = false
        f.player.prepare()
        f.player.play()
        f.drain("native load entered before credential save") { f.hardware.loads.size == 1 }
        val loaded = f.hardware.assignment(0)
        assertNotNull(loaded)
        f.whileRotationSaving {
            f.hardware.coherent = true
            repeat(4) { f.captureOwnerPoll(); shadowOf(Looper.getMainLooper()).idle() }
            assertEquals(loaded, f.hardware.assignment(0))
            assertTrue(f.hardware.plays.isEmpty())
            assertTrue(f.player.playWhenReady)
            assertNull(f.player.playerError)
        }
        f.drain("same native load becomes audible") { f.player.isPlaying && f.player.preparationSettled }
        assertEquals(loaded, f.hardware.assignment(0))
        assertEquals(1, f.hardware.loads.size)
        assertEquals(listOf(0), f.hardware.plays)
        assertNull(f.player.playerError)
    }

    @Test fun ordinaryPreparationExplicitSeekBeforeReadinessPreventsBookmarkSubmission() =
        supersedeBookmark(beforeReady = true, target = 32_000L)

    @Test fun ordinaryPreparationExplicitZeroWinsWhileBookmarkAcknowledgementIsPending() =
        supersedeBookmark(beforeReady = false, target = 0L)

    private fun supersedeBookmark(beforeReady: Boolean, target: Long) = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        f.seedManualBookmark(14_000L)
        f.player.setMediaItem(f.items[2])
        f.hardware.coherent = !beforeReady
        f.hardware.holdResumeAck = !beforeReady
        f.hardware.acceptPublicSeek = true
        f.hardware.holdInitialSeekAck = true
        f.player.prepare()
        f.player.play()
        f.drain("bookmark ${if (beforeReady) "waiting for decoder" else "submitted"}") {
            if (beforeReady) f.hardware.sawInitialReadinessWait else f.hardware.seeks.isNotEmpty()
        }
        assertFalse(f.player.preparationSettled)
        val prior = if (beforeReady) emptyList() else listOf(0 to 14_000L)
        assertEquals(prior, f.hardware.seeks)
        f.player.seekTo(target)
        f.hardware.coherent = true
        f.hardware.holdResumeAck = false
        f.drain("native positioning decision") {
            f.hardware.seeks.lastOrNull() == (0 to target) || f.hardware.plays.isNotEmpty() || f.player.playerError != null
        }
        val held = f.captureOwnerPoll().deck
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(prior + (0 to target), f.hardware.seeks)
        assertEquals(target, held.positionMs)
        assertEquals(0L, held.appliedSeekSequence)
        assertTrue("Play before the explicit Seek receipt", f.hardware.plays.isEmpty())
        f.hardware.holdInitialSeekAck = false
        f.drain("explicit seek acknowledged and playing") { f.player.isPlaying }
        assertEquals(target, f.player.currentPosition)
        assertEquals(target, f.captureOwnerPoll().deck.positionMs)
        assertEquals(listOf(0), f.hardware.plays)
        assertEquals(1, f.hardware.loads.size)
        assertNull(f.player.playerError)
    }

    @Test fun ordinaryNextDoesNotRetryOrPlayAcrossNewerIntentOrRevokedSource() {
        for (action in listOf("pause", "stop", "select", "account", "grant"))
            Fixture(authoredSuccessor = false, encoded = true).use { f ->
                f.useDefaultAdvance()
                f.player.setMediaItems(f.items)
                val release = CountDownLatch(1)
                val entered = CountDownLatch(1)
                f.onAcquire = { i -> if (i == 1) {
                    entered.countDown()
                    check(release.await(8, TimeUnit.SECONDS))
                    throw SafeFailure(SafeFailure.Reason.Network)
                } }
                f.startTail()
                try {
                    f.hardware.eof(0)
                    f.drain("next acquisition entered") { entered.count == 0L && f.player.currentMediaItemIndex == 1 }
                    when (action) {
                        "pause" -> f.player.pause()
                        "stop" -> f.player.stop()
                        "select" -> f.player.seekToNextMediaItem()
                        "account" -> f.retireAccount()
                        "grant" -> f.grants.remove(f.uris[1])
                    }
                } finally { release.countDown() }
                f.drain("$action settles revocation") { f.player.preparationSettled && f.retirementSettled() &&
                    if (action == "select") f.player.currentMediaItem == f.items[2] && f.player.isPlaying else !f.player.playWhenReady }
                assertEquals(1, f.acquired.count { it == f.items[1].mediaId })
                assertEquals(if (action == "select") listOf(0, 0) else listOf(0), f.hardware.plays)
                assertNull(f.player.playerError)
            }
    }

    @Test fun ordinaryNextAllowsOnlyAConfirmedEndToUseAnUnarmedReadyDeck() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        f.hardware.incomingReady = true
        f.startTail()
        f.hardware.advance(0, DURATION - 5_000)
        f.drain("standby armed") { f.hardware.naturalArm > 0 }
        val standby = checkNotNull(f.hardware.assignment(1))
        f.hardware.eof(0) // No renderer cut: the reservation must lose to withdrawal before Play.
        f.drain("ready spare starts once via ordinary intent") { f.player.currentMediaItemIndex == 1 && f.player.isPlaying }
        f.drainJournalPoll()
        assertEquals(f.hardware.naturalArm, f.hardware.lastRevokedToken)
        assertEquals(standby, f.hardware.assignment(1))
        assertEquals(f.items.map { it.mediaId }, f.acquired)
        assertEquals(listOf(0, 1), f.hardware.plays)
        assertTrue(f.accepted.isEmpty())
    }

    @Test fun ordinaryManualPlaySurvivesRotationBeforeRecoveryAdmission() = manualPlayAcrossSave(afterRecovery = false)

    @Test fun ordinaryManualPlaySurvivesRotationBeforeRecoverySettlement() = manualPlayAcrossSave(afterRecovery = true)

    private fun manualPlayAcrossSave(afterRecovery: Boolean) = Fixture(encoded = true).use { f ->
        f.preparePaused()
        val assignment = f.hardware.assignment(0)
        val calls = f.hardware.recoveries.get()
        f.rotateDuringRecovery(afterRecovery) { }
        f.drain("retained Play after output recovery") { f.player.isPlaying || f.player.playerError != null }
        f.drainJournalPoll()
        assertNull(f.player.playerError)
        assertTrue(f.player.isPlaying)
        assertEquals(assignment, f.hardware.assignment(0))
        assertEquals(1, f.hardware.loads.size)
        assertEquals(calls + 1, f.hardware.recoveries.get())
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun ordinaryManualPlayAfterRecoveryStillRequiresTheRetainedIntent() {
        for (afterRecovery in listOf(false, true)) {
            for (action in listOf("pause", "replace", "account")) Fixture(encoded = true).use { f ->
                f.preparePaused()
                val previousPauses = f.hardware.pauses.size
                f.rotateDuringRecovery(afterRecovery) { if (action == "pause") f.player.pause() }
                when (action) {
                    "replace" -> { f.player.setMediaItem(f.items.last()); f.player.prepare() }
                    "account" -> f.retireAccount()
                }
                f.drain("$action supersedes held manual Play") {
                    when (action) {
                        "pause" -> f.hardware.pauses.size > previousPauses && !f.player.playWhenReady
                        "replace" -> f.player.currentMediaItem == f.items.last() && f.player.isPlaying
                        else -> f.player.mediaItemCount == 0 && f.retirementSettled()
                    }
                }
                f.drainJournalPoll()
                assertNull(f.player.playerError)
                assertEquals(if (action == "replace") listOf(0) else emptyList(), f.hardware.plays)
            }
        }
    }

    @Test fun ordinaryNextWarmPlayWaitsForRotationAtOwnerAdmission() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        f.armOrdinaryNext()
        val standby = checkNotNull(f.hardware.assignment(1))
        f.rotateBeforeWarmPlay { }
        f.drain("warm Play settled after save") { f.player.isPlaying || f.player.playerError != null }
        f.drainJournalPoll()
        assertNull(f.player.playerError)
        assertTrue(f.player.isPlaying)
        assertEquals(standby, f.hardware.assignment(1))
        assertEquals(listOf(0, 1), f.hardware.plays)
        assertEquals(listOf(0, 1), f.hardware.loads.map { it.first })
        assertEquals(f.items.map { it.mediaId }, f.acquired)
    }

    @Test fun ordinaryNextWarmPlayAfterRotationStillRequiresItsOriginalIntent() {
        for (action in listOf("pause", "select", "account", "lost reply")) Fixture(encoded = true).use { f ->
            f.useDefaultAdvance()
            f.armOrdinaryNext()
            f.rotateBeforeWarmPlay { if (action == "pause") f.player.pause() }
            when (action) {
                "select" -> { f.player.setMediaItem(f.items.first()); f.player.prepare() }
                "account" -> f.retireAccount()
                "lost reply" -> f.hardware.losePlayReply = true
            }
            f.drain("$action after withheld warm Play") {
                when (action) {
                    "pause" -> 1 in f.hardware.pauses
                    "select" -> f.player.currentMediaItem == f.items.first() && f.player.isPlaying
                    "account" -> f.player.mediaItemCount == 0 && f.retirementSettled()
                    else -> f.player.playerError != null && f.retirementSettled()
                }
            }
            f.drainJournalPoll()
            assertEquals(when (action) {
                "select" -> listOf(0, 0)
                "lost reply" -> listOf(0, 1)
                else -> listOf(0)
            }, f.hardware.plays)
            assertFalse(f.hardware.bufferedOutput(1))
            if (action != "lost reply") assertNull(f.player.playerError)
        }
    }

    @Test fun ordinaryNextMayWarmFromDurationHintButCannotArmUntilDecodedEnd() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        val a = f.items.first()
        val withHint = a.buildUpon().setMediaMetadata(a.mediaMetadata.buildUpon().setExtras(
            Bundle(a.mediaMetadata.extras!!).apply { putLong("durationMs", DURATION) }).build()).build()
        f.player.setMediaItems(listOf(withHint, f.items.last()))
        f.hardware.unsealedOutgoing = true
        f.hardware.incomingReady = true
        f.startTail()
        f.hardware.advance(0, DURATION - 5_000)
        f.drain("standby ready from hint") { f.hardware.assignment(1) != null && f.player.preparationSettled }
        f.drainJournalPoll()
        assertEquals(0L, f.captureOwnerPoll().deck.sourceFrames)
        assertEquals(0L, f.hardware.naturalArm)
        assertTrue(f.hardware.armTraversals.isEmpty())
        val standby = checkNotNull(f.hardware.assignment(1))
        f.hardware.unsealedOutgoing = false
        f.drain("sealed outgoing end allows arm") { f.hardware.naturalArm > 0 }
        assertTrue(f.hardware.crossNatural())
        f.drain("incoming assignment promoted") { f.accepted.size == 1 }
        assertEquals(standby, f.accepted.single().receipt.incomingAssignment)
        assertEquals(f.items.map { it.mediaId }, f.acquired)
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun ordinaryNextDeclinesWarmPlayWhenTheStoppedTraversalChangedAtZero() = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        f.armOrdinaryNext()
        val stale = f.hardware.assignment(1)
        assertTrue(f.hardware.control(1L, 3, 1, 0.0, 0L)) // Same frame and generation, different traversal.
        f.hardware.eof(0)
        f.drain("fresh authorized load, not the changed traversal") { f.player.currentMediaItemIndex == 1 && f.player.isPlaying }
        assertNotEquals(stale, f.hardware.assignment(0))
        assertNull(f.hardware.assignment(1))
        assertEquals(listOf(0, 0), f.hardware.plays)
        assertEquals(listOf(0, 1, 0), f.hardware.loads.map { it.first })
        assertTrue(f.accepted.isEmpty())
    }

    @Test fun ordinaryNextWarmPlayCannotOvertakePauseOrRepeatAnUncertainCommand() {
        for (pause in listOf(true, false)) Fixture(encoded = true).use { f ->
            f.useDefaultAdvance()
            f.armOrdinaryNext()
            if (pause) f.player.addListener(object : Player.Listener {
                override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                    if (mediaItem == f.items.last()) f.player.pause()
                }
            }) else f.hardware.losePlayReply = true
            f.hardware.eof(0)
            f.drain("warm Play superseded or uncertain, no automatic replay") {
                f.player.currentMediaItemIndex == 1 && !f.player.playWhenReady && f.retirementSettled() &&
                    if (pause) 1 in f.hardware.pauses else f.player.playerError != null && f.hardware.assignment(1) == null
            }
            repeat(3) { f.drainJournalPoll() }
            assertEquals(if (pause) listOf(0) else listOf(0, 1), f.hardware.plays)
            assertFalse(f.hardware.bufferedOutput(1))
            assertEquals(f.items.map { it.mediaId }, f.acquired)
            assertEquals(listOf(f.items[0].mediaId), f.completed)
        }
    }

    @Test fun ordinaryNextReusesPrimedDecoderWhenEofBeatsArm() = unarmedStandby(unavailable = false)
    @Test fun ordinaryNextDoesNotPollForANewReservation() = unarmedStandby(unavailable = true)

    private fun unarmedStandby(unavailable: Boolean) = Fixture(encoded = true).use { f ->
        f.useDefaultAdvance()
        f.hardware.incomingReady = true
        f.hardware.reserveUnavailable = unavailable
        if (!unavailable) f.hardware.afterReserve = { f.hardware.eof(0) }
        f.startTail()
        f.hardware.advance(0, DURATION - 5_000)
        f.drain("one attempt to arm the primed decoder") { f.hardware.reservations.get() > 0 }
        if (unavailable) {
            repeat(3) { f.drainJournalPoll() }
            assertTrue(f.player.isPlaying)
            f.hardware.eof(0)
        }
        f.drain("uncommitted standby reused after natural EOF") { f.player.currentMediaItemIndex == 1 && f.player.isPlaying }
        assertEquals(1, f.hardware.reservations.get())
        assertEquals(0L, f.hardware.naturalArm)
        assertEquals(if (unavailable) 0 else 1, f.hardware.armTraversals.size)
        assertEquals(f.items.map { it.mediaId }, f.acquired)
        assertEquals(listOf(0, 1), f.hardware.plays)
        assertTrue(f.accepted.isEmpty())
    }

    @Test fun radioPlayNextArmsExactQueuedOccurrenceBeforeOutgoingEof() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        f.setEndOfQueue(EndOfQueue.SimilarTrackRadio)
        f.armNatural()
        val hiddenToken = f.hardware.naturalArm
        val hiddenAssignment = f.hardware.assignment(1)
        val manualGrant = f.grants.getValue(f.uris[2])
        f.player.addMediaItem(f.player.currentMediaItemIndex + 1, f.items[2])
        f.drain("manual successor armed on the drained spare before outgoing EOF") {
            f.hardware.naturalArm > hiddenToken && f.hardware.assignment(1) != hiddenAssignment
        }
        val manualAssignment = checkNotNull(f.hardware.assignment(1))
        assertFalse(f.encodedFiles[1].single().exists())
        assertFalse(f.grants.containsKey(f.uris[1]))
        assertSame(manualGrant, f.grants[f.uris[2]])
        assertEquals(listOf(f.items[0], f.items[2]), f.queue())
        assertEquals(f.items[0], f.player.currentMediaItem)
        assertTrue(f.hardware.crossNatural())
        f.drain("exact queued occurrence and receipt published") { f.player.currentMediaItem == f.items[2] && f.accepted.size == 1 }
        assertEquals(manualAssignment, f.accepted.single().receipt.incomingAssignment)
        assertEquals(f.items[2], f.accepted.single().incoming)
        assertEquals(listOf(f.items[0], f.items[2]), f.queue())
        assertSame(manualGrant, f.grants[f.uris[2]])
        assertEquals(f.items.map { it.mediaId }, f.acquired)
        assertEquals(listOf(0), f.hardware.plays)
        assertEquals(listOf(f.items[0].mediaId), f.completed)
    }

    @Test fun queuedManualCutSurvivesPassiveBufferingAndHeldReceiptThenPausesExactDeck() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        val assignment = f.armQueuedManual()
        val token = f.hardware.naturalArm
        f.hardware.coherent = false
        f.drain("unready observation published with unchanged Play intent") { f.player.playbackState == Player.STATE_BUFFERING }
        assertTrue(f.player.playWhenReady)
        assertEquals(token, f.hardware.naturalArm)
        assertEquals(assignment, f.hardware.assignment(1))
        f.hardware.coherent = true
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        val priorPauses = f.hardware.pauses.size
        f.player.pause()
        f.drain("Pause reached the committed gate with receipt still held") { f.hardware.sawCommittedRevoke }
        assertTrue(f.accepted.isEmpty())
        assertEquals(priorPauses, f.hardware.pauses.size)
        f.hardware.publishNaturalReceipt = true
        f.drain("held cut followed by Pause on the incoming assignment") {
            f.accepted.size == 1 && f.hardware.pauses.size > priorPauses && !f.player.isPlaying
        }
        assertEquals(f.items[2], f.player.currentMediaItem)
        assertEquals(assignment, f.accepted.single().receipt.incomingAssignment)
        assertEquals(listOf(1), f.hardware.pauses.drop(priorPauses))
        assertEquals(listOf(0), f.hardware.plays)
        assertEquals(listOf(f.items[0], f.items[2]), f.queue())
    }

    @Test fun bothNextEntryPointsKeepTheAlreadyCommittedOccurrenceThenFreshNextGetsC() {
        for (next in listOf<(Player) -> Unit>({ it.seekToNext() }, { it.seekToNextMediaItem() }))
            Fixture(authoredSuccessor = false, encoded = true).use { f ->
                val a = f.items[0]; val b = f.items[2]; val c = f.items[1]
                f.setEndOfQueue(EndOfQueue.SimilarTrackRadio)
                f.player.setMediaItems(listOf(a, b, c))
                f.hardware.incomingReady = true
                f.startTail()
                f.drain("exact queued manual B is armed before EOF") { f.hardware.naturalArm > 0 }
                val incoming = checkNotNull(f.hardware.assignment(1))
                val loads = f.hardware.loads.toList()
                assertEquals(b.mediaId, f.player.getMediaItemAt(f.player.nextMediaItemIndex).mediaId)
                f.hardware.publishNaturalReceipt = false
                assertTrue(f.hardware.crossNatural())
                f.hardware.advance(1, 750L)
                next(f.player)
                val operation = f.pendingOperations().single()
                assertFalse(operation.isDone)
                assertTrue(f.accepted.isEmpty())
                f.hardware.publishNaturalReceipt = true
                f.drain("admitted Next and outgoing drain settled") { operation.isDone && f.retirementSettled() }
                operation.get(1, TimeUnit.SECONDS)
                assertEquals(b.mediaId, f.player.currentMediaItem?.mediaId)
                assertEquals(750L, f.player.currentPosition)
                assertEquals(incoming, f.hardware.assignment(1))
                assertEquals(loads, f.hardware.loads)
                assertTrue(f.hardware.seeks.isEmpty())
                assertTrue(f.hardware.bufferedOutput(1))
                assertEquals(listOf(a.mediaId), f.completed)
                assertEquals(listOf(0), f.hardware.plays)

                next(f.player)
                f.drain("a deliberately fresh Next selects and plays C") {
                    f.player.currentMediaItem?.mediaId == c.mediaId && f.player.isPlaying && f.hardware.loads.size == 3
                }
                assertEquals(listOf(a.mediaId, b.mediaId, c.mediaId), f.acquired)
                assertEquals(listOf(0, 0), f.hardware.plays)
            }
    }

    @Test fun bothNextEntryPointsPreserveNoTargetAtAdmission() {
        for (next in listOf<(Player) -> Unit>({ it.seekToNext() }, { it.seekToNextMediaItem() }))
            Fixture(authoredSuccessor = false).use { f ->
                f.armNatural()
                assertFalse(f.player.hasNextMediaItem())
                val incoming = checkNotNull(f.hardware.assignment(1))
                f.hardware.publishNaturalReceipt = false
                assertTrue(f.hardware.crossNatural(buffered = true))
                f.hardware.advance(1, 750L)
                next(f.player)
                val operation = f.pendingOperations().single()
                assertFalse(operation.isDone)
                f.hardware.publishNaturalReceipt = true
                f.drain("admitted INDEX_UNSET settled after the hidden append") { operation.isDone && f.retirementSettled() }
                operation.get(1, TimeUnit.SECONDS)
                assertEquals(f.items[1].mediaId, f.player.currentMediaItem?.mediaId)
                assertEquals(750L, f.player.currentPosition)
                assertEquals(incoming, f.hardware.assignment(1))
                assertEquals(listOf(0, 1), f.hardware.loads.map { it.first })
                assertEquals(listOf(0), f.hardware.plays)
                assertTrue(f.hardware.seeks.isEmpty())
            }
    }

    @Test fun previousKeepsItsAdmittedOccurrenceAcrossHiddenAppend() = previousAcrossHiddenAppend { it.seekToPrevious() }
    @Test fun previousMediaItemKeepsItsAdmittedOccurrenceAcrossHiddenAppend() = previousAcrossHiddenAppend { it.seekToPreviousMediaItem() }

    private fun previousAcrossHiddenAppend(previous: (Player) -> Unit) = Fixture(authoredSuccessor = false).use { f ->
        val (a, b, x) = f.items
        f.player.setMediaItems(listOf(x, a), 1, 0)
        f.armNatural()
        assertEquals(x, f.player.getMediaItemAt(f.player.previousMediaItemIndex))
        assertEquals(0L, f.player.currentPosition)
        val incoming = checkNotNull(f.hardware.assignment(1))
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true))
        previous(f.player)
        val operation = f.pendingOperations().single()
        assertFalse(operation.isDone)
        assertTrue(f.accepted.isEmpty())
        f.hardware.publishNaturalReceipt = true
        f.drain("admitted Previous and the replacement owner settled") { operation.isDone && f.retirementSettled() }
        operation.get(1, TimeUnit.SECONDS)
        assertEquals(listOf(b.mediaId), f.accepted.map { it.incoming.mediaId })
        assertEquals("Previous captured X from visible [X, A], not A from promoted B", x, f.player.currentMediaItem)
        assertEquals(listOf(a.mediaId, b.mediaId, x.mediaId), f.acquired)
        assertEquals(0L, f.player.currentPosition)
        assertTrue(f.hardware.seeks.isEmpty())
        assertFalse(f.hardware.bufferedOutput(1))
        assertNotEquals(incoming, f.hardware.assignment(0))
    }

    @Test fun previousMediaItemPreservesNoTargetWhileFreshPreviousUsesPromotedB() {
        for (fresh in listOf<(Player) -> Unit>({ it.seekToPrevious() }, { it.seekToPreviousMediaItem() }))
            Fixture(authoredSuccessor = false).use { f ->
                val (a, b) = f.items
                f.armNatural()
                assertFalse(f.player.hasPreviousMediaItem())
                f.hardware.publishNaturalReceipt = false
                assertTrue(f.hardware.crossNatural(buffered = true))
                f.hardware.advance(1, 750L)
                f.player.seekToPreviousMediaItem()
                val operation = f.pendingOperations().single()
                assertFalse(operation.isDone)
                f.hardware.publishNaturalReceipt = true
                f.drain("admitted INDEX_UNSET and outgoing drain settled") { operation.isDone && f.retirementSettled() }
                operation.get(1, TimeUnit.SECONDS)
                assertEquals(b.mediaId, f.player.currentMediaItem?.mediaId)
                assertEquals(750L, f.player.currentPosition)
                assertEquals(listOf(a.mediaId, b.mediaId), f.acquired)
                assertTrue(f.hardware.seeks.isEmpty())
                assertTrue(f.hardware.bufferedOutput(1))

                fresh(f.player)
                f.drain("a fresh Previous from published B and its owner settled") { f.retirementSettled() }
                assertEquals(a, f.player.currentMediaItem)
                assertEquals(listOf(a.mediaId, b.mediaId, a.mediaId), f.acquired)
            }
    }

    @Test fun previousPastTheMedia3ThresholdRestartsTheAdmittedOccurrence() = Fixture(authoredSuccessor = false).use { f ->
        val (a, b, x) = f.items
        f.player.setMediaItems(listOf(x, a), 1, 0)
        f.armNatural()
        val afterThreshold = f.player.maxSeekToPreviousPosition + 1
        f.hardware.advance(0, afterThreshold)
        f.drain("Media3 sees A above its Previous restart threshold") { f.player.currentPosition == afterThreshold }
        assertTrue(f.player.hasPreviousMediaItem())
        f.borrowedResume = a.mediaId to 12_000L // acquisition can still carry a saved cursor
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true))
        f.player.seekToPrevious()
        val operation = f.pendingOperations().single()
        assertFalse(operation.isDone)
        f.hardware.publishNaturalReceipt = true
        f.drain("admitted restart and the replacement owner settled") { operation.isDone && f.retirementSettled() }
        operation.get(1, TimeUnit.SECONDS)
        assertEquals(a, f.player.currentMediaItem)
        assertEquals(listOf(a.mediaId, b.mediaId, a.mediaId), f.acquired)
        assertEquals("An explicit restart must not restore the saved cursor", 0L, f.player.currentPosition)
    }

    @Test fun bothPreviousEntryPointsRefuseAStaleAccountOwner() {
        for (previous in listOf<(Player) -> Unit>({ it.seekToPrevious() }, { it.seekToPreviousMediaItem() }))
            Fixture(authoredSuccessor = false).use { f ->
                val (a, b, x) = f.items
                f.player.setMediaItems(listOf(x, a), 1, 0)
                f.armNatural()
                f.hardware.publishNaturalReceipt = false
                assertTrue(f.hardware.crossNatural(buffered = true))
                previous(f.player)
                val operation = f.pendingOperations().single()
                assertFalse(operation.isDone)
                f.retireAccount()
                f.hardware.publishNaturalReceipt = true
                f.drain("old account command and reader retired") { operation.isDone && f.readers[1].closed && f.player.mediaItemCount == 0 }
                assertTrue(operation.isCancelled)
                assertTrue(f.accepted.isEmpty())
                assertEquals(listOf(a.mediaId, b.mediaId), f.acquired)
                assertTrue(f.hardware.seeks.isEmpty())
            }
    }

    @Test fun savedQueuedSpeedKeepsCommittedCutAndSettlesOnThePausedIncomingAssignment() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        val save = f.installSongSpeed()
        val assignment = f.armQueuedManual()
        val token = f.hardware.naturalArm
        val grant = f.grants.getValue(f.uris[2])
        val loads = f.hardware.loads.toList()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        f.hardware.advance(1, 700)

        save(1.25)
        assertTrue("Speed invalidation met the native committed token", f.hardware.sawCommittedRevoke)
        assertTrue("Committed manual Grant lost exact decoder custody during the save",
            f.player.retainsNaturalSourceGrant(f.uris[2], grant))
        assertSame(grant, f.grants[f.uris[2]])
        assertEquals(f.items[0], f.player.currentMediaItem)
        assertTrue(f.accepted.isEmpty())
        // A fresh user Pause after the save must still queue behind this exact receipt.
        val priorPauses = f.hardware.pauses.size
        f.player.pause()
        val pause = f.pendingOperations().single()
        val heldPoll = f.hardware.polls.get()
        f.drain("native observation while the cut receipt is withheld") { f.hardware.polls.get() > heldPoll }
        assertFalse(pause.isDone)
        assertEquals(priorPauses, f.hardware.pauses.size)
        assertTrue(f.hardware.speedCommands.isEmpty())

        f.hardware.publishNaturalReceipt = true
        f.drain("original cut, queued Pause, and incoming speed admission") {
            pause.isDone && f.accepted.size == 1 && f.hardware.pauses.size > priorPauses && f.hardware.speedCommands.isNotEmpty()
        }
        pause.get(1, TimeUnit.SECONDS)
        assertEquals(token, f.accepted.single().receipt.token)
        assertEquals(assignment, f.accepted.single().receipt.incomingAssignment)
        assertEquals(listOf(1), f.hardware.pauses.drop(priorPauses))
        assertEquals(listOf(Triple(1, assignment, 1.25)), f.hardware.speedCommands)
        assertEquals(1.0, f.player.listeningSpeed()!!.accepted, 0.0)
        f.hardware.applySpeed()
        f.drain("same incoming assignment reports the applied speed and paused cursor") {
            f.player.listeningSpeed()?.accepted == 1.25 && f.player.currentPosition == 700L && !f.player.isPlaying
        }
        assertFalse(f.player.playWhenReady)
        assertEquals(f.items[2], f.player.currentMediaItem)
        assertEquals(assignment, f.hardware.assignment(1))
        assertSame(grant, f.grants[f.uris[2]])
        assertEquals(loads, f.hardware.loads)
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun staleOwnerPollCannotAcceptResetAheadOfAdmittedSuccessorRate() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        val save = f.installSongSpeed()
        val assignment = f.armQueuedManual()
        val grant = f.grants.getValue(f.uris[2])
        val loads = f.hardware.loads.toList()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        save(1.25)
        f.hardware.publishNaturalReceipt = true
        f.captureOwnerPoll()
        f.runMainThrough("promotion") { f.player.currentMediaItem == f.items[2] }
        assertTrue(f.hardware.speedCommands.isEmpty())

        // Capture P1 and P2 on the actual owner while the renderer is still at
        // 1x. Distinct cursors positively witness each delivery to the Player.
        f.hardware.advance(1, 700)
        assertEquals(1.0, f.captureOwnerPoll().decks[1].rate, 0.0)
        f.hardware.advance(1, 701)
        val p2 = f.captureOwnerPoll().decks[1]
        assertEquals(701L, p2.positionMs)
        assertEquals(1.0, p2.speed, 0.0)
        assertEquals(1.0, p2.rate, 0.0)
        f.runMainThrough("P1") { f.player.currentPosition == 700L }
        // Execute the older control on the owner but withhold its renderer apply.
        f.captureOwnerPoll()
        assertEquals(listOf(Triple(1, assignment, 1.25)), f.hardware.speedCommands)

        val reset = f.setSelectedSpeed(1.0)
        assertFalse(reset.isDone)
        f.runMainThrough("pre-captured P2") { f.player.currentPosition == 701L }
        assertFalse("P2 acknowledged reset before native ordering against admitted 1.25x", reset.isDone)
        assertEquals(1.25, f.savedManualSpeed()!!, 0.0)

        f.drain("reset submitted behind the older rate") { f.hardware.speedCommands.size == 2 }
        assertEquals(listOf(Triple(1, assignment, 1.25), Triple(1, assignment, 1.0)), f.hardware.speedCommands)
        f.hardware.advance(1, 702)
        val fresh = f.captureOwnerPoll().decks[1]
        assertEquals(702L, fresh.positionMs)
        assertEquals(1.0, fresh.speed, 0.0)
        assertEquals(1.0, fresh.rate, 0.0)
        f.runMainThrough("fresh equal-valued poll before either apply") { f.player.currentPosition == 702L }
        assertFalse("A fresh 1x poll is not a receipt while the old apply is held", reset.isDone)

        val pauses = f.hardware.pauses.size
        f.player.pause()
        f.drain("native Pause admitted") { f.hardware.pauses.size > pauses }
        assertFalse(f.captureOwnerPoll().decks[1].playing)
        f.hardware.applySpeed(0)
        f.drain("older renderer apply observed") { f.player.listeningSpeed()?.accepted == 1.25 }
        assertFalse(reset.isDone)
        f.hardware.applySpeed(1)
        f.drain("exact reset receipt") { reset.isDone }
        val reply = reset.get(1, TimeUnit.SECONDS)
        assertEquals(SessionResult.RESULT_SUCCESS, reply.resultCode)
        assertTrue(reply.extras.getBoolean("persisted"))
        assertNull("1x clears the stored override", f.savedManualSpeed())
        assertEquals(1.0, f.player.listeningSpeed()!!.accepted, 0.0)
        assertEquals(702L, f.player.currentPosition)
        assertFalse(f.player.playWhenReady)
        assertFalse(f.player.isPlaying)
        assertEquals(listOf(1), f.hardware.pauses.drop(pauses))
        assertEquals(assignment, f.hardware.assignment(1))
        assertSame(grant, f.grants[f.uris[2]])
        assertEquals(loads, f.hardware.loads)
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun selectedSpeedWithoutAnAssignmentIsAcceptedForTheNextLoad() = Fixture(encoded = true).use { f ->
        f.installSongSpeed()
        f.drain("native speed capability before source load") { f.player.listeningSpeedBounds.second == 2.0 }
        assertEquals(SessionResult.RESULT_SUCCESS, f.setSelectedSpeed(1.25).get(1, TimeUnit.SECONDS).resultCode)
        assertTrue(f.hardware.loads.isEmpty())
        assertTrue(f.hardware.speedCommands.isEmpty())
        f.player.prepare()
        f.drain("first source is loaded at the saved speed") { f.player.playbackState == Player.STATE_READY }
        assertEquals(1.25, f.captureOwnerPoll().decks[0].rate, 0.0)
        assertEquals(0, f.hardware.speedCommands.size)
        assertTrue(f.hardware.plays.isEmpty())
    }

    @Test fun savedQueuedSpeedRevokesUncommittedCutAndRepreparesAtTheNewSpeed() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        val save = f.installSongSpeed()
        val original = f.armQueuedManual()
        val token = f.hardware.naturalArm
        val grant = f.grants.getValue(f.uris[2])
        save(1.25)
        assertEquals(token, f.hardware.lastRevokedToken)
        assertFalse(f.hardware.sawCommittedRevoke)
        f.drain("a different cut and prepared assignment own the saved speed") { f.hardware.naturalArm > token }
        assertNotEquals(original, f.hardware.assignment(1))
        assertSame(grant, f.grants[f.uris[2]])
        assertTrue(f.hardware.crossNatural())
        f.drain("reprepared cut publishes at its saved speed") { f.accepted.size == 1 && f.player.listeningSpeed()?.accepted == 1.25 }
        assertEquals(f.hardware.assignment(1), f.accepted.single().receipt.incomingAssignment)
        assertTrue(f.hardware.speedCommands.isEmpty())
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun queuedManualCutRetainsExactGrantsAcrossHeldReceiptAndNewerQueueEdit() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        val assignment = f.armQueuedManual()
        val outgoingGrant = f.grants.getValue(f.uris[0])
        val manualGrant = f.grants.getValue(f.uris[2])
        val prune = f.installServiceGrantPruning(bindRetirement = true, hiddenCandidate = false)
        f.hardware.heldUnloadDeck = 0
        try {
            f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural())
            f.player.removeMediaItem(0)
            val edit = f.pendingOperations().single()
            prune()
            assertSame(outgoingGrant, f.grants[f.uris[0]])
            assertSame(manualGrant, f.grants[f.uris[2]])
            f.hardware.publishNaturalReceipt = true
            f.drain("edit accepted after commit, outgoing decoder still held") {
                edit.isDone && f.accepted.size == 1 && f.hardware.unassignPending() == 0
            }
            edit.get(1, TimeUnit.SECONDS)
            assertEquals(listOf(f.items[2]), f.queue())
            assertSame(outgoingGrant, f.grants[f.uris[0]])
            assertSame(manualGrant, f.grants[f.uris[2]])
            assertEquals(assignment, f.hardware.assignment(1))
        } finally { f.hardware.heldUnloadDeck = -1 }
        f.drain("exact outgoing drain and grant-retirement callback settled") { f.retiredGrants.any { it.first == f.uris[0] } && f.retirementSettled() }
        assertEquals(listOf(f.uris[0] to outgoingGrant), f.retiredGrants)
        assertFalse(f.grants.containsKey(f.uris[0]))
        assertSame(manualGrant, f.grants[f.uris[2]])
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun queuedManualRetiredCutDrainsWithoutDeletingQueueRow() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        val assignment = f.armQueuedManual()
        val manualGrant = f.grants.getValue(f.uris[2])
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true))
        f.failSaveThenRetryOffMain()
        f.drain("same-realm revoked cut stopped and exact slot drain settled") {
            f.hardware.cutPauses.contains(1 to assignment) && f.retirementSettled()
        }
        assertFalse(f.encodedFiles[2].single().exists())
        assertFalse(f.hardware.bufferedOutput(1))
        assertTrue(f.accepted.isEmpty())
        assertEquals(listOf(f.items[0], f.items[2]), f.queue())
        assertEquals(f.items[0], f.player.currentMediaItem)
        assertSame(manualGrant, f.grants[f.uris[2]])
        f.player.seekToNextMediaItem()
        f.player.play()
        f.hardware.publishNaturalReceipt = true
        f.drain("explicit fresh selection, not replay of the retired cut") { f.player.currentMediaItem == f.items[2] && f.player.isPlaying }
        assertNotEquals(assignment, f.hardware.assignment(0))
        assertTrue(f.accepted.isEmpty())
        assertSame(manualGrant, f.grants[f.uris[2]])
    }

    @Test fun queuedManualLateOrFailedDecoderFallsBackToOrdinaryDWithoutC() {
        for (failDecoder in listOf(false, true)) Fixture(authoredSuccessor = false, encoded = true).use { f ->
            f.setEndOfQueue(EndOfQueue.SimilarTrackRadio)
            f.armNatural()
            val hiddenToken = f.hardware.naturalArm
            val hiddenAssignment = f.hardware.assignment(1)
            val manualGrant = f.grants.getValue(f.uris[2])
            f.hardware.incomingReady = false
            f.hardware.heldUnloadDeck = 1
            try {
                f.insertManual()
                f.drain("C revoke issued and its unassign receipt withheld") { f.hardware.unassignPending() == 1 }
                assertEquals(hiddenToken, f.hardware.lastRevokedToken)
                assertTrue(f.encodedFiles[1].single().exists())
                assertFalse(f.acquired.contains(f.items[2].mediaId))
            } finally { f.hardware.heldUnloadDeck = -1 }
            f.drain("D assigned on drained spare before EOF with readiness held") {
                f.hardware.assignment(1)?.let { it != hiddenAssignment } == true
            }
            val manualAssignment = checkNotNull(f.hardware.assignment(1))
            if (failDecoder) {
                f.hardware.incomingError = 7
                f.drain("failed optional D fully drained before ordinary fallback") { f.hardware.assignment(1) == null && f.retirementSettled() }
                assertFalse(f.encodedFiles[2].single().exists())
                assertSame(manualGrant, f.grants[f.uris[2]])
            }
            synchronized(f.hardware) {
                f.hardware.eof(0)
                f.hardware.incomingError = 0
                f.hardware.incomingReady = true
            }
            f.drain("ordinary D starts after EOF, with no speculative commit") { f.player.currentMediaItem == f.items[2] && f.player.isPlaying }
            assertEquals(hiddenToken, f.hardware.naturalArm)
            assertEquals(if (failDecoder) listOf(0, 0) else listOf(0, 1), f.hardware.plays)
            assertEquals(if (failDecoder) 2 else 1, f.acquired.count { it == f.items[2].mediaId })
            if (!failDecoder) assertEquals(manualAssignment, f.hardware.assignment(1))
            assertEquals(listOf(f.items[0].mediaId), f.completed)
            assertTrue(f.accepted.isEmpty())
            assertEquals(listOf(f.items[0], f.items[2]), f.queue())
            assertFalse(f.grants.containsKey(f.uris[1]))
            assertSame(manualGrant, f.grants[f.uris[2]])
        }
    }

    @Test fun queuedManualWithKnownBookmarkDeclinesCutAndResumesThroughOrdinaryPrepare() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        f.setEndOfQueue(EndOfQueue.SimilarTrackRadio)
        f.seedManualBookmark(14_000L)
        f.startTail()
        val manualGrant = f.grants.getValue(f.uris[2])
        f.hardware.incomingReady = true
        f.insertManual()
        f.drain("exact standby refused and grant preserved because ordinary resume is nonzero") {
            f.encodedFiles[2].singleOrNull()?.exists() == false && f.retirementSettled()
        }
        assertEquals(0L, f.hardware.naturalArm)
        assertSame(manualGrant, f.grants[f.uris[2]])
        f.hardware.eof(0)
        f.drain("ordinary D is playing from the saved cursor") { f.player.currentMediaItem == f.items[2] && f.player.isPlaying }
        assertEquals(14_000L, f.player.currentPosition)
        assertEquals(listOf(0, 0), f.hardware.plays)
        assertEquals(0L, f.hardware.naturalArm)
        assertTrue(f.accepted.isEmpty())
    }

    @Test fun queuedManualZeroCutDoesNotChangeOffShuffleDefaultOrNonzeroCrossfade() {
        for (mode in listOf(null, EndOfQueue.Off, EndOfQueue.SimilarTrackRadio)) Fixture(authoredSuccessor = false, encoded = true).use { f ->
            mode?.let(f::setEndOfQueue)
            val overlaps = mode == EndOfQueue.SimilarTrackRadio
            if (overlaps) f.setCrossfade(2)
            f.startTail()
            f.hardware.incomingReady = true
            f.insertManual()
            f.hardware.advance(0, 14_000L)
            f.drain("ordinary B keeps advancing after insertion") { f.player.currentPosition == 14_000L }
            if (overlaps) {
                f.drain("ordinary crossfade arm") { f.hardware.armed }
                assertEquals(1, f.acquired.count { it == f.items[2].mediaId })
            } else {
                assertFalse(f.acquired.contains(f.items[2].mediaId))
                f.hardware.eof(0)
                f.drain("ordinary D after EOF") { f.player.currentMediaItem == f.items[2] && f.player.isPlaying }
                assertEquals(listOf(0, 0), f.hardware.plays)
            }
            assertEquals(0L, f.hardware.naturalArm)
            assertTrue(f.accepted.isEmpty())
        }
    }

    @Test fun queuedManualZeroCutRequiresRepeatOffAndTheCanonicalImmediateManualRow() {
        for (repeatOne in listOf(false, true)) Fixture(authoredSuccessor = false, encoded = true).use { f ->
            f.setEndOfQueue(EndOfQueue.SimilarTrackRadio)
            if (repeatOne) f.player.repeatMode = Player.REPEAT_MODE_ONE
            f.startTail()
            f.hardware.incomingReady = true
            if (repeatOne) f.insertManual() else f.player.addMediaItems(listOf(f.items[1], f.items[2]))
            f.hardware.advance(0, 22_000L)
            f.drain("ready B observed after canonical edit") { f.player.currentPosition == 22_000L }
            assertEquals(listOf(f.items[0].mediaId), f.acquired)
            assertEquals(0L, f.hardware.naturalArm)
            assertFalse(f.hardware.armed)
            assertEquals(if (repeatOne) listOf(f.items[0], f.items[2]) else f.items, f.queue())
        }
    }

    @Test fun queuedManualZeroCutWithdrawsBeforeNonzeroCrossfadeWriteFinishes() = Fixture(authoredSuccessor = false, encoded = true).use { f ->
        f.armQueuedManual()
        f.setCrossfade(2, beforeCommit = { assertFalse(f.hardware.crossNatural()) })
        f.drain("ordinary fallback to the exact queued D") { f.player.currentMediaItem == f.items[2] && f.player.isPlaying }
        assertEquals(listOf(f.items[0], f.items[2]), f.queue())
        assertEquals(listOf(0, 0), f.hardware.plays)
        assertTrue(f.accepted.isEmpty())
    }

    @Test fun rendererReceiptPromotesExactHiddenOccurrenceWithoutExtraPlayOrLoad() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        assertEquals(1, f.player.mediaItemCount)
        assertEquals(0, f.readers[1].binds.get())
        assertTrue(f.accepted.isEmpty())
        val incoming = f.hardware.assignment(1)
        val incomingGrant = f.grants.getValue(f.uris[1])
        assertTrue(f.hardware.crossNatural())
        f.drain("accepted frame-zero transition") { f.player.currentMediaItem?.mediaId == f.items[1].mediaId && f.accepted.size == 1 }
        assertEquals(f.items[0], f.accepted.single().outgoing)
        val acceptedItem = f.accepted.single().incoming
        assertEquals(f.items[1].mediaId, acceptedItem.mediaId)
        assertEquals(f.items[1].localConfiguration?.uri, acceptedItem.localConfiguration?.uri)
        assertNull(f.items[1].mediaMetadata.extras?.getString("origin"))
        for (item in listOf(acceptedItem, f.player.getMediaItemAt(1), f.player.currentMediaItem)) {
            val extras = checkNotNull(item?.mediaMetadata?.extras)
            assertEquals("Continuation", extras.getString("origin"))
            assertEquals("harmonic_tempo", extras.getString("radioReason"))
            assertEquals(2L, extras.getLong("trackId"))
        }
        assertEquals(incoming, f.accepted.single().receipt.incomingAssignment)
        assertEquals(listOf(f.items[0].mediaId), f.completed)
        assertEquals(listOf(0, 1), f.hardware.loads.map { it.first })
        assertEquals(listOf(0), f.hardware.plays)
        assertTrue(f.player.isPlaying)
        f.drain("outgoing drain and incoming journal binding") { f.readers[0].closed && f.journal.stamp(1) >= 0 }
        assertSame(incomingGrant, f.grants[f.uris[1]])
        assertTrue(f.hardware.cutPauses.isEmpty())
        assertFalse(f.readers[1].closed)
        assertEquals(1, f.accepted.size)
        assertEquals(1, f.readers[1].binds.get())
    }

    @Test fun pauseAfterRendererClaimWaitsForReceiptThenTargetsIncomingAssignment() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val priorPauses = f.hardware.pauses.size // Initial ordinary Prepare may submit its own Pause.
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        f.player.pause()
        f.drain("command saw already-committed token") { f.hardware.sawCommittedRevoke }
        assertEquals(priorPauses, f.hardware.pauses.size)
        assertTrue(f.accepted.isEmpty())
        f.hardware.publishNaturalReceipt = true
        f.drain("receipt reconciled followed by Pause on incoming slot") { f.accepted.size == 1 && f.hardware.pauses.contains(1) }
        assertEquals(f.items[1].mediaId, f.player.currentMediaItem?.mediaId)
        assertFalse(f.player.playWhenReady)
        assertEquals(listOf(1), f.hardware.pauses.drop(priorPauses))
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun firstFaultObservationReconcilesRenderedSuccessorAndExplicitRetryKeepsItsCursor() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val incoming = f.hardware.assignment(1)
        synchronized(f.hardware) {
            assertTrue(f.hardware.crossNatural())
            f.hardware.advance(1, 245)
            f.hardware.outputError = -899
        }
        f.drain("fault and committed successor observed together") { f.player.playerError != null && f.accepted.size == 1 }
        val accepted = f.accepted.single()
        assertEquals(incoming, accepted.receipt.incomingAssignment)
        assertEquals(f.uris[1], accepted.incoming.localConfiguration?.uri.toString())
        assertEquals(accepted.incoming, f.player.currentMediaItem)
        assertEquals(245L, f.player.currentPosition)
        assertEquals(Player.STATE_IDLE, f.player.playbackState)
        assertFalse(f.player.playWhenReady)
        assertEquals(listOf(0), f.hardware.plays)
        assertTrue(f.grants.containsKey(f.uris[1]))

        f.player.play()
        f.drain("explicit retry played retained B without reloading") {
            f.player.playerError == null && f.player.isPlaying && f.hardware.plays == listOf(0, 1)
        }
        assertEquals(accepted.incoming, f.player.currentMediaItem)
        assertEquals(245L, f.player.currentPosition)
        assertEquals(listOf(0, 1), f.hardware.loads.map { it.first })
        f.drain("retained successor bound once") { f.readers[1].binds.get() == 1 }
        assertEquals(1, f.accepted.size)
        assertEquals(listOf(f.items[0].mediaId), f.completed)
    }

    @Test fun publicSetPreparePlayBehindCommittedReceiptTargetsOnlyTheReplacement() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val oldRecoveries = f.hardware.recoveries.get()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        f.player.setMediaItems(listOf(f.items[2]))
        f.player.prepare()
        f.player.play()
        val pending = f.pendingOperations()
        f.drain("renderer receipt still held across a native poll") { f.hardware.sawCommittedRevoke && f.hardware.polls.get() >= 2 }
        val recoveriesWhileHeld = f.hardware.recoveries.get()
        assertEquals(listOf(0), f.hardware.plays)
        assertTrue(f.accepted.isEmpty())
        f.hardware.publishNaturalReceipt = true
        f.drain("replacement loaded and played through public FIFO") { f.player.currentMediaItem == f.items[2] && f.player.isPlaying && f.hardware.plays.size == 2 }
        assertEquals(oldRecoveries, recoveriesWhileHeld)
        assertEquals(3, pending.size)
        pending.forEach { it.get(1, TimeUnit.SECONDS) }
        assertTrue(f.pendingOperations().isEmpty())
        assertEquals(1, f.accepted.size)
        assertEquals(listOf(f.items[0].mediaId, f.items[1].mediaId, f.items[2].mediaId), f.acquired)
        assertEquals(listOf(0, 1, 0), f.hardware.loads.map { it.first })
        assertEquals(listOf(0, 0), f.hardware.plays)
    }

    @Test fun refusedPromotedRetirementBlocksReplacementUntilAnExplicitDrain() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.installServiceGrantPruning(bindRetirement = true)
        val (a, b, replacement) = f.items
        val grantB = f.grants.getValue(f.uris[1])
        val incoming = checkNotNull(f.hardware.assignment(1))
        val recoveries = f.hardware.recoveries.get()
        f.hardware.publishNaturalReceipt = false
        f.hardware.refuseCutPause = true
        f.hardware.refuseOrdinaryPauseDeck = 1
        f.hardware.refuseUnloadDeck = 1
        assertTrue(f.hardware.crossNatural(buffered = true))
        f.player.setMediaItems(listOf(replacement))
        f.player.prepare()
        f.player.play()
        val operations = f.pendingOperations()
        assertEquals(3, operations.size)
        assertTrue(operations.none { it.isDone })
        f.hardware.publishNaturalReceipt = true
        f.drain("one promoted-B unassign refusal and the replacement owner settled") {
            f.hardware.refusedUnloads == listOf(1) && operations.all { it.isDone } && f.retirementSettled()
        }
        assertEquals(listOf(b.mediaId), f.accepted.map { it.incoming.mediaId })
        assertTrue("B is still rendering buffered audio", f.hardware.bufferedOutput(1))
        assertEquals("replacement must not acquire with audible B", listOf(a.mediaId, b.mediaId), f.acquired)
        assertEquals(listOf(1 to incoming), f.hardware.cutPauses)
        assertNull(f.hardware.acknowledgedHandoffPause())
        assertTrue(f.readers[0].closed)
        assertSame(grantB, f.grants[f.uris[1]])
        assertFalse(f.readers[1].closed)
        assertEquals(incoming, f.hardware.assignment(1))
        assertEquals(listOf(0, 1), f.hardware.loads.map { it.first })
        assertEquals(listOf(0), f.hardware.plays)
        assertEquals(recoveries, f.hardware.recoveries.get())
        assertFalse(f.player.playWhenReady)
        assertNotNull(f.player.playerError)

        // A new selection epoch is not a drain receipt, even when slot 0 is vacant.
        f.player.setMediaItems(listOf(replacement))
        f.player.prepare()
        f.player.play()
        f.drain("new selection retried exact retirement but still refused") {
            f.hardware.refusedUnloads == listOf(1, 1) && f.retirementSettled()
        }
        assertEquals(listOf(a.mediaId, b.mediaId), f.acquired)
        assertEquals(listOf(0), f.hardware.plays)
        assertTrue(f.hardware.bufferedOutput(1))
        assertSame(grantB, f.grants[f.uris[1]])

        // Pause still refuses. A positive exact drain (including reader destruction)
        // is the independent recovery path; a Stop request alone is not that receipt.
        f.hardware.heldUnloadDeck = 1
        f.hardware.refuseUnloadDeck = -1
        try {
            f.player.stop()
            f.drain("fresh Stop reached exact B unassign, before its receipt") { f.hardware.unassignPending() == 1 }
            assertEquals(incoming, f.hardware.assignment(1))
            assertTrue(f.hardware.bufferedOutput(1))
            assertFalse(f.readers[1].closed)
            assertSame(grantB, f.grants[f.uris[1]])
        } finally { f.hardware.heldUnloadDeck = -1 }
        f.drain("exact B drain acknowledged and backing closed") { f.readers[1].closed && f.retirementSettled() }
        assertNull(f.hardware.assignment(1))
        assertFalse(f.grants.containsKey(f.uris[1]))
        assertEquals(listOf(0), f.hardware.plays)
        f.player.prepare()
        f.player.play()
        f.drain("fresh replacement became audible after confirmed drain") {
            f.player.isPlaying && f.hardware.bufferedOutput(0) && f.hardware.plays.size == 2
        }
        assertEquals(replacement, f.player.currentMediaItem)
        assertEquals(listOf(a.mediaId, b.mediaId, replacement.mediaId), f.acquired)
        assertFalse(f.hardware.bufferedOutput(1))
    }

    private enum class SupersedeWaitingPrepare { Set, Stop, Account }

    @Test fun sameAccountSetCannotOvertakePromotedDrainThroughCancelledPrepare() =
        supersedePrepareWaitingForPromotedDrain(SupersedeWaitingPrepare.Set)

    @Test fun sameAccountStopCannotOvertakePromotedDrainThroughCancelledPrepare() =
        supersedePrepareWaitingForPromotedDrain(SupersedeWaitingPrepare.Stop)

    @Test fun accountRetirementCancelsPrepareWithoutOvertakingPromotedDrain() =
        supersedePrepareWaitingForPromotedDrain(SupersedeWaitingPrepare.Account)

    private fun supersedePrepareWaitingForPromotedDrain(command: SupersedeWaitingPrepare) = Fixture(authoredSuccessor = false).use { f ->
        val sameAccount = command != SupersedeWaitingPrepare.Account
        f.armNatural()
        f.installServiceGrantPruning(bindRetirement = true)
        val (a, b, replacement) = f.items
        val grantB = f.grants.getValue(f.uris[1])
        val account = f.accountVersion()
        val incoming = checkNotNull(f.hardware.assignment(1))
        val recoveries = f.hardware.recoveries.get()
        f.hardware.publishNaturalReceipt = false
        f.hardware.refuseCutPause = true
        f.hardware.refuseOrdinaryPauseDeck = 1
        val destructorEntered = CountDownLatch(1)
        val allowDestructor = CountDownLatch(1)
        f.readers[1].beforeClose = {
            destructorEntered.countDown()
            check(allowDestructor.await(4, TimeUnit.SECONDS))
        }
        try {
            f.hardware.heldUnloadDeck = 1
            assertTrue(f.hardware.crossNatural(buffered = true))
            f.player.setMediaItems(listOf(replacement))
            f.player.prepare()
            val operations = f.pendingOperations()
            f.hardware.publishNaturalReceipt = true
            f.drain("first retirement owns B's held unassign; replacement Prepare is waiting") {
                f.hardware.unassignPending() == 1 && operations.all { it.isDone }
            }
            val waiter = checkNotNull(field(f.player, "pending") as Job?)
            assertTrue(waiter.isActive)
            assertEquals(listOf(1 to incoming), f.hardware.cutPauses)
            assertEquals(1, f.hardware.cutUnassignAttempts.get())

            when (command) {
                SupersedeWaitingPrepare.Set -> f.player.setMediaItems(listOf(replacement), 0, 1_000)
                SupersedeWaitingPrepare.Stop -> f.player.stop()
                SupersedeWaitingPrepare.Account -> {
                    f.retireAccount()
                    f.drain("account observer removed the retired queue") { f.player.mediaItemCount == 0 }
                }
            }
            assertTrue("the public command superseded the waiting Prepare", waiter.isCancelled)
            if (sameAccount) {
                assertEquals(account, f.accountVersion())
                if (command == SupersedeWaitingPrepare.Stop) assertEquals(Player.STATE_IDLE, f.player.playbackState)
                f.player.prepare()
                f.player.play()
                assertNotSame(waiter, checkNotNull(field(f.player, "pending") as Job?))
            } else assertTrue(account != f.accountVersion())
            f.hardware.countPublishedReceiptPolls = true
            val polls = f.hardware.polls.get()
            f.drain("cancelled waiter settled while the real drain still owns B") {
                waiter.isCompleted && f.hardware.polls.get() >= polls + 10
            }
            assertEquals("no second native unassign while B's first unassign is awaiting ACK", 1,
                f.hardware.cutUnassignAttempts.get())
            assertEquals("no second exact Pause while B's first unassign is awaiting ACK", listOf(1 to incoming), f.hardware.cutPauses)
            assertEquals(incoming, f.hardware.assignment(1))
            assertTrue(f.hardware.bufferedOutput(1))
            assertFalse(f.readers[1].closed)
            assertSame(grantB.takeIf { sameAccount }, f.grants[f.uris[1]])
            assertEquals(listOf(a.mediaId, b.mediaId), f.acquired)
            assertEquals(recoveries, f.hardware.recoveries.get())
            assertEquals(listOf(0), f.hardware.plays)

            f.hardware.heldUnloadDeck = -1
            f.drain("native ACK arrived; reader destruction still owns the slot") { destructorEntered.count == 0L }
            assertNull(f.hardware.assignment(1))
            assertFalse(f.readers[1].closed)
            assertSame(grantB.takeIf { sameAccount }, f.grants[f.uris[1]])
            assertTrue(f.retiredGrants.none { it.first == f.uris[1] })
            assertEquals(listOf(a.mediaId, b.mediaId), f.acquired)
            assertEquals(recoveries, f.hardware.recoveries.get())
            assertEquals(listOf(0), f.hardware.plays)
        } finally {
            f.hardware.heldUnloadDeck = -1
            allowDestructor.countDown()
        }

        f.drain("exact B receipt and backing settlement") { f.player.preparationSettled && f.retirementSettled() }
        assertEquals(1, f.hardware.cutUnassignAttempts.get())
        assertEquals(listOf(1 to incoming), f.hardware.cutPauses)
        assertTrue(f.readers[1].closed)
        assertEquals(if (sameAccount) 1 else 0, f.retiredGrants.count { it.first == f.uris[1] && it.second === grantB })
        assertFalse(f.grants.containsKey(f.uris[1]))
        assertFalse(f.hardware.bufferedOutput(1))
        if (!sameAccount) {
            assertEquals(0, f.player.mediaItemCount)
            assertEquals(recoveries, f.hardware.recoveries.get())
            assertEquals(listOf(0), f.hardware.plays)
            assertEquals(listOf(a.mediaId, b.mediaId), f.acquired)
        } else {
            f.drain("the still-authorized successor plays after backing settlement") { f.player.isPlaying }
            assertEquals(recoveries + 1, f.hardware.recoveries.get())
            assertEquals(listOf(0, 0), f.hardware.plays)
            assertEquals(replacement, f.player.currentMediaItem)
            assertEquals(listOf(a.mediaId, b.mediaId, replacement.mediaId), f.acquired)
        }
    }

    @Test fun accountOrPlayerRetirementRefusesHeldFaultReceiptAndDeferredCommands() {
        for (release in listOf(false, true)) Fixture(authoredSuccessor = false).use { f ->
            f.armNatural()
            synchronized(f.hardware) {
                f.hardware.publishNaturalReceipt = false
                assertTrue(f.hardware.crossNatural())
                f.hardware.outputError = -899
            }
            f.player.setMediaItems(listOf(f.items[2]))
            f.player.prepare()
            f.player.play()
            val pending = f.pendingOperations()
            f.drain("fault reached Main with receipt still withheld") { f.hardware.sawCommittedRevoke && f.hardware.polls.get() >= 2 }
            if (release) f.player.release() else f.retireAccount()
            f.hardware.publishNaturalReceipt = true
            f.drain("retirement settles deferred operations without replay") {
                pending.all { it.isDone } && f.readers[1].closed && (if (release) f.player.nativeReleased.isDone else f.player.mediaItemCount == 0)
            }
            assertEquals(3, pending.size)
            assertTrue(pending.all { it.isCancelled })
            assertTrue(f.accepted.isEmpty())
            assertEquals(listOf(f.items[0].mediaId, f.items[1].mediaId), f.acquired)
            assertEquals(listOf(0), f.hardware.plays)
        }
    }

    @Test fun removalOfExactGrantIsNotReceiptPublicationOrPermissionToReplay() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        f.player.setMediaItems(listOf(f.items[2]))
        f.player.prepare()
        f.player.play()
        val pending = f.pendingOperations()
        f.grants.remove(f.uris[1])
        f.hardware.publishNaturalReceipt = true
        f.drain("receipt no longer owns the incoming grant") { f.readers[1].closed && pending.all { it.isDone } }
        assertEquals(3, pending.size)
        assertTrue(pending.all { it.isCancelled })
        assertTrue(f.accepted.isEmpty())
        assertEquals(f.items[0], f.player.currentMediaItem)
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun newerPauseBehindReceiptSupersedesDeferredReplacementPlay() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        f.player.setMediaItems(listOf(f.items[2]))
        f.player.prepare()
        f.player.play()
        f.player.pause()
        val pending = f.pendingOperations()
        f.hardware.publishNaturalReceipt = true
        f.drain("replacement prepared paused by newer intent") {
            f.player.currentMediaItem == f.items[2] && f.player.playbackState == Player.STATE_READY && pending.all { it.isDone }
        }
        assertEquals(4, pending.size)
        pending.forEach { it.get(1, TimeUnit.SECONDS) }
        assertFalse(f.player.playWhenReady)
        assertEquals(listOf(0), f.hardware.plays)
        assertEquals(listOf(f.items[0].mediaId, f.items[1].mediaId, f.items[2].mediaId), f.acquired)
        f.player.play()
        f.drain("fresh explicit Play resumes prepared D") { f.player.isPlaying && f.hardware.plays.size == 2 }
        assertEquals(listOf(0, 0), f.hardware.plays)
    }

    @Test fun offMainRefreshRetiresArmedFrameBeforePlayerObserverRuns() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.failRefreshOffMain()
        assertTrue("Main must still be withheld", f.player.isPlaying)
        assertFalse("Retired scope still emitted incoming frame zero", f.hardware.crossNatural(buffered = true))
        f.drain("stale player and standby cleaned up") { f.player.mediaItemCount == 0 && f.readers[1].closed }
        assertTrue(f.accepted.isEmpty())
        assertFalse(f.grants.containsKey(f.uris[1]))
    }

    @Test fun frameAlreadyCommittedSurvivesRetireAdmissionButIsNotPublishedIntoOldRealm() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        f.failRefreshOffMain()
        assertTrue("Retirement did not reconcile the exact committed token", f.hardware.sawCommittedRevoke)
        assertEquals(1, f.player.mediaItemCount)
        assertTrue(f.grants.containsKey(f.uris[1]))
        assertFalse(f.readers[1].closed)
        f.hardware.publishNaturalReceipt = true
        f.drain("old realm cleanup, not queue promotion") { f.readers[1].closed && f.player.mediaItemCount == 0 }
        assertTrue(f.accepted.isEmpty())
        assertFalse(f.grants.containsKey(f.uris[1]))
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun epochRetiredBetweenNativeReserveAndRegistrationNeverArmsTheToken() = Fixture(authoredSuccessor = false).use { f ->
        f.startTail()
        val permit = f.captureNaturalOwner()
        assertTrue(f.stageNatural(permit))
        val reserved = CountDownLatch(1)
        val release = CountDownLatch(1)
        f.hardware.afterReserve = { reserved.countDown(); check(release.await(5, TimeUnit.SECONDS)) }
        val worker = Executors.newSingleThreadExecutor()
        try {
            val invalidation = worker.submit {
                check(reserved.await(5, TimeUnit.SECONDS))
                try { f.failRefresh() } finally { release.countDown() }
            }
            f.hardware.incomingReady = true
            f.drain("stale reservation rejected and standby drained") { f.readers.getOrNull(1)?.closed == true }
            invalidation.get(5, TimeUnit.SECONDS)
            assertEquals(0L, f.hardware.naturalArm)
            assertTrue(f.hardware.lastRevokedToken > 0)
            assertTrue(f.accepted.isEmpty())
            assertFalse(f.grants.containsKey(f.uris[1]))
        } finally {
            release.countDown()
            worker.shutdownNow()
        }
    }

    @Test fun reviewerOptimisticTimelinePruneMustNotInvalidateCommittedCut() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        var sawOptimisticD = false
        f.installServiceGrantPruning {
            if (f.player.currentMediaItem?.mediaId == f.items[2].mediaId && !f.hardware.publishNaturalReceipt) sawOptimisticD = true
        }
        val outgoing = f.grants.getValue(f.uris[0])
        val incoming = f.grants.getValue(f.uris[1])
        f.player.setMediaItems(listOf(f.items[2]))
        f.player.prepare()
        f.player.play()
        val pending = f.pendingOperations()
        f.drain("actual service prune ran against [D] while receipt held") { sawOptimisticD }
        val grantsWhileHeld = f.grants[f.uris[0]] === outgoing && f.grants[f.uris[1]] === incoming
        f.hardware.publishNaturalReceipt = true
        f.drain("batch settles") { pending.all { it.isDone } }
        assertTrue("accepted=${f.accepted.size}, canceled=${pending.count { it.isCancelled }}, A/B while held=$grantsWhileHeld",
            grantsWhileHeld && f.accepted.size == 1 && pending.none { it.isCancelled })
        f.drain("D plays, old readers retire and service no longer retains their grants") {
            f.player.isPlaying && f.hardware.plays == listOf(0, 0) && f.readers.take(2).all { it.closed } && f.grants.keys == setOf(f.uris[2])
        }
        assertEquals(f.items[2], f.player.currentMediaItem)
    }

    @Test fun reviewerRejectedDeferredSetMustNotPlayPreviousOccurrence() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        synchronized(f.hardware) {
            f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural())
            f.hardware.outputError = -899
        }
        f.player.setMediaItems(listOf(f.items[2]))
        f.player.prepare()
        f.player.play()
        val pending = f.pendingOperations()
        f.drain("fault while receipt held") { f.hardware.sawCommittedRevoke && f.hardware.polls.get() >= 2 }
        f.grants.remove(f.uris[2])
        f.hardware.publishNaturalReceipt = true
        f.drain("deferred batch settled") { pending.all { it.isDone } }
        val outcomes = pending.map { runCatching { it.get(1, TimeUnit.SECONDS) }.exceptionOrNull() }
        f.drain("observe any illicit B Play or explicit dependent refusals") {
            f.accepted.size == 1 && (f.hardware.plays.contains(1) || outcomes.all { it != null })
        }
        assertFalse("refused D Set lent its Prepare/Play to B; futures=$outcomes, acquired=${f.acquired}, plays=${f.hardware.plays}", f.hardware.plays.contains(1))
        assertEquals(1, outcomes.count { it?.cause?.message == "Source grant required" })
        assertEquals(2, outcomes.count { it is java.util.concurrent.CancellationException })
        assertEquals(f.items[1].mediaId, f.player.currentMediaItem?.mediaId)
        f.player.prepare()
        f.player.play()
        f.drain("fresh explicit retry owns B") { f.player.isPlaying && f.hardware.plays == listOf(0, 1) }
        assertEquals(listOf(0, 1), f.hardware.loads.map { it.first })
    }

    @Test fun reviewerPauseReenteredDuringDeferredSetIsNewerThanQueuedPlay() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        var reentered = false
        f.player.onPerformanceChanged = {
            if (f.accepted.isNotEmpty() && !reentered) {
                reentered = true
                f.player.pause()
            }
        }
        f.player.setMediaItems(listOf(f.items[2]))
        f.player.prepare()
        f.player.play()
        val pending = f.pendingOperations()
        f.hardware.publishNaturalReceipt = true
        f.drain("reentered Pause and older queued commands settled") {
            reentered && pending.all { it.isDone } && f.player.currentMediaItem == f.items[2] && f.player.playbackState == Player.STATE_READY
        }
        assertFalse("newer reentrant Pause was overtaken by queued Play; plays=${f.hardware.plays}", f.player.playWhenReady)
        assertEquals(listOf(0), f.hardware.plays)
        f.player.play()
        f.drain("fresh explicit Play resumes D") { f.player.isPlaying && f.hardware.plays == listOf(0, 0) }
    }

    @Test fun committedGrantCleanupWaitsForEachExactNativeRetirementAndPreservesUnrelatedStaging() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val prune = f.installServiceGrantPruning(bindRetirement = true)
        val outgoing = f.grants.getValue(f.uris[0])
        val incoming = f.grants.getValue(f.uris[1])
        f.hardware.publishNaturalReceipt = false
        f.hardware.heldUnloadDeck = 0
        assertTrue(f.hardware.crossNatural())
        f.player.setMediaItems(listOf(f.items[2]))
        f.player.prepare()
        val pending = f.pendingOperations()
        try {
            f.hardware.publishNaturalReceipt = true
            f.drain("canonical D admitted but outgoing decoder still owes native release") {
                pending.all { it.isDone } && f.hardware.unloadEntered == 0 && f.player.currentMediaItem == f.items[2]
            }
            assertSame(outgoing, f.grants[f.uris[0]])
            assertSame(incoming, f.grants[f.uris[1]])
            val unrelatedUri = "soundq://track/3/unrelated-staged-grant"
            val unrelated = MediaGrant(incoming.scope, TrackId(3))
            f.grants[unrelatedUri] = unrelated
            f.hardware.heldUnloadDeck = 1 // Allow A's receipt, now hold B's.
            f.drain("only outgoing grant released; incoming still owes native release") { f.uris[0] !in f.grants.keys && f.hardware.unloadEntered == 1 }
            assertSame(incoming, f.grants[f.uris[1]])
            assertSame(unrelated, f.grants[unrelatedUri])
            f.grants.remove(unrelatedUri, unrelated)
            // A stale native retirement callback cannot remove a replacement at B's URI.
            val replacement = MediaGrant(incoming.scope, incoming.track)
            f.grants[f.uris[1]] = replacement
            f.player.onNaturalGrantRetired?.invoke(f.uris[1], incoming)
            assertSame(replacement, f.grants[f.uris[1]])
        } finally { f.hardware.heldUnloadDeck = -1 }
        f.drain("both old readers retired before D is ready") { f.readers.take(2).all { it.closed } && f.player.playbackState == Player.STATE_READY }
        repeat(2) { prune(); assertEquals(setOf(f.uris[2]), f.grants.keys.toSet()) }
    }

    @Test fun refusedOutgoingUnassignKeepsHiddenGrantUntilLaterFullDrain() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.installServiceGrantPruning(bindRetirement = true)
        val a = f.grants.getValue(f.uris[0])
        val b = f.grants.getValue(f.uris[1])
        val originalAssignment = f.hardware.assignment(0)
        f.hardware.refuseUnloadDeck = 0
        f.replaceAfterHeldCut()
        f.drain("scoped A retirement and first full unload both refuse A") {
            f.hardware.refusedUnloads == listOf(0, 0) && f.retirementSettled()
        }
        assertEquals(originalAssignment, f.hardware.assignment(0))
        assertFalse(f.readers[0].closed)
        assertTrue("no false A callback: ${f.retiredGrants}", f.retiredGrants.isEmpty())
        assertSame(a, f.grants[f.uris[0]])
        assertSame(b, f.grants[f.uris[1]])

        f.hardware.heldUnloadDeck = 0
        f.hardware.refuseUnloadDeck = -1
        try {
            f.player.stop() // An existing explicit full owner retirement, not a retry loop.
            f.drain("fresh full retirement entered on the exact A assignment") { f.hardware.unassignPending() == 0 }
            val unrelatedUri = "soundq://track/3/staged-during-drain"
            val unrelated = MediaGrant(a.scope, TrackId(3))
            val replacement = MediaGrant(b.scope, b.track)
            f.grants[unrelatedUri] = unrelated
            f.grants[f.uris[1]] = replacement
            assertSame(a, f.grants[f.uris[0]])
            assertFalse(f.readers[0].closed)
            f.hardware.heldUnloadDeck = -1
            f.drain("full destruction closes both readers and releases the exact A grant") {
                f.retirementSettled() && f.retiredGrants.size == 2 && f.readers.take(2).all { it.closed }
            }
            assertEquals(listOf(f.uris[0] to a, f.uris[1] to b), f.retiredGrants)
            assertFalse(f.grants.containsKey(f.uris[0]))
            assertSame(replacement, f.grants[f.uris[1]])
            assertSame(unrelated, f.grants[unrelatedUri])
            assertEquals(listOf(0, 0), f.hardware.refusedUnloads)
            assertEquals(listOf(0), f.hardware.plays)
        } finally { f.hardware.heldUnloadDeck = -1 }
    }

    @Test fun fullRetirementReportsReleasedOutgoingSlotEvenWhenIncomingRefuses() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.installServiceGrantPruning(bindRetirement = true)
        val a = f.grants.getValue(f.uris[0]); val b = f.grants.getValue(f.uris[1])
        val outgoing = f.hardware.assignment(0); val incoming = f.hardware.assignment(1)
        f.hardware.refuseUnloadDeck = 0
        f.replaceAfterHeldCut()
        f.drain("scoped and full A unassign both refused before reaching B") {
            f.hardware.refusedUnloads == listOf(0, 0) && f.retirementSettled()
        }
        assertEquals(outgoing, f.hardware.assignment(0))
        assertEquals(incoming, f.hardware.assignment(1))
        assertFalse(f.readers[0].closed); assertFalse(f.readers[1].closed)
        assertTrue(f.retiredGrants.isEmpty())
        assertSame(a, f.grants[f.uris[0]]); assertSame(b, f.grants[f.uris[1]])

        f.hardware.refuseUnloadDeck = 1
        f.player.stop()
        f.drain("one full unload released exact A but refused B") {
            f.hardware.refusedUnloads == listOf(0, 0, 1) && f.retirementSettled()
        }
        assertTrue(f.readers[0].closed); assertNull(f.hardware.assignment(0))
        assertFalse(f.readers[1].closed); assertEquals(incoming, f.hardware.assignment(1))
        assertEquals(listOf(f.uris[0] to a), f.retiredGrants)
        assertFalse(f.grants.containsKey(f.uris[0])); assertSame(b, f.grants[f.uris[1]])

        f.hardware.refuseUnloadDeck = -1
        f.player.stop()
        f.drain("fresh Stop settled only the remaining B debt") { f.readers[1].closed && f.retirementSettled() }
        assertEquals(listOf(f.uris[0] to a, f.uris[1] to b), f.retiredGrants)
        assertFalse(f.grants.containsKey(f.uris[1]))
    }

    @Test fun refusedIncomingUnassignKeepsHiddenGrantUntilOwnerCloseDestroysReader() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val prune = f.installServiceGrantPruning(bindRetirement = true)
        val a = f.grants.getValue(f.uris[0])
        val b = f.grants.getValue(f.uris[1])
        val originalAssignment = f.hardware.assignment(1)
        f.hardware.refuseUnloadDeck = 1
        f.replaceAfterHeldCut()
        f.drain("A really drains, but incoming B refuses full unassign") {
            f.hardware.refusedUnloads == listOf(1) && f.retirementSettled()
        }
        assertTrue(f.readers[0].closed)
        assertFalse(f.readers[1].closed)
        assertEquals(originalAssignment, f.hardware.assignment(1))
        assertEquals("only A had a positive destruction receipt", listOf(f.uris[0] to a), f.retiredGrants)
        assertSame(b, f.grants[f.uris[1]])

        val destructorEntered = java.util.concurrent.CountDownLatch(1)
        val allowDestructor = java.util.concurrent.CountDownLatch(1)
        f.readers[1].beforeClose = {
            destructorEntered.countDown()
            check(allowDestructor.await(4, TimeUnit.SECONDS))
        }
        try {
            f.player.release() // Its explicit unload also refuses; close must own the final release.
            f.drain("native close returned, but exact B reader destruction is held") { destructorEntered.count == 0L }
            assertEquals(listOf(1, 1), f.hardware.refusedUnloads)
            assertNull(f.hardware.assignment(1))
            assertFalse(f.player.nativeReleased.isDone)
            prune() // Even a late timeline prune cannot substitute for owner destruction.
            assertFalse(f.readers[1].closed)
            assertSame(b, f.grants[f.uris[1]])
            assertEquals(listOf(f.uris[0] to a), f.retiredGrants)
            val unrelatedUri = "soundq://track/3/staged-during-close"
            val unrelated = MediaGrant(b.scope, TrackId(3))
            f.grants[unrelatedUri] = unrelated
            allowDestructor.countDown()
            f.drain("successful exact owner close and B grant settlement") {
                f.player.nativeReleased.isDone && f.retiredGrants.size == 2
            }
            assertTrue(f.player.nativeReleased.get())
            assertTrue(f.readers[1].closed)
            assertEquals(listOf(f.uris[0] to a, f.uris[1] to b), f.retiredGrants)
            assertFalse(f.grants.containsKey(f.uris[1]))
            assertSame(unrelated, f.grants[unrelatedUri])
            assertEquals(listOf(0), f.hardware.plays)
        } finally { allowDestructor.countDown() }
    }

    @Test fun sameUriReplacementIsNotCommittedGrantAuthority() {
        for (slot in 0..1) Fixture(authoredSuccessor = false).use { f ->
            f.armNatural()
            val prune = f.installServiceGrantPruning(bindRetirement = true)
            f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural())
            f.player.setMediaItems(listOf(f.items[2]))
            f.player.prepare()
            f.player.play()
            val pending = f.pendingOperations()
            val old = f.grants.getValue(f.uris[slot])
            f.grants[f.uris[slot]] = MediaGrant(old.scope, old.track)
            prune()
            assertFalse(f.grants.containsKey(f.uris[slot]))
            f.hardware.publishNaturalReceipt = true
            f.drain("replaced identity cannot settle receipt or authorize deferred D") { pending.all { it.isDone } && f.readers[1].closed }
            assertTrue(pending.all { it.isCancelled })
            assertTrue(f.accepted.isEmpty())
            assertEquals(listOf(0), f.hardware.plays)
        }
    }

    @Test fun uncommittedRadioHasNoGrantAfterOrdinaryReplacementAndRepeatedPrune() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val prune = f.installServiceGrantPruning(bindRetirement = true)
        f.player.setMediaItems(listOf(f.items[2]))
        f.player.prepare()
        f.player.play()
        f.drain("revoked B never becomes public, D owns transport") { f.readers.size == 3 && f.readers[1].closed && f.player.isPlaying }
        repeat(2) { prune(); assertEquals(setOf(f.uris[2]), f.grants.keys.toSet()) }
        assertTrue(f.accepted.isEmpty())
        assertEquals(listOf(0, 0), f.hardware.plays)
    }

    @Test fun realAccountRetirementCannotPinOldPairThroughOptimisticReplacement() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val prune = f.installServiceGrantPruning(bindRetirement = true)
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural())
        f.player.setMediaItems(listOf(f.items[2]))
        f.player.prepare()
        f.player.play()
        val pending = f.pendingOperations()
        assertTrue(f.uris.take(2).all(f.grants::containsKey))
        f.retireAccount()
        prune()
        assertTrue(f.uris.take(2).none(f.grants::containsKey))
        f.hardware.publishNaturalReceipt = true
        f.drain("old held receipt and operations refuse across account retirement") { pending.all { it.isDone } && f.player.mediaItemCount == 0 }
        assertTrue(pending.all { it.isCancelled })
        assertTrue(f.accepted.isEmpty())
        assertEquals(listOf(0), f.hardware.plays)
    }


    @Test fun reviewerCommittedCutRetiresAfterCoalescedSameEpochSaveFailureAndRetry() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true))
        f.failSaveThenRetryOffMain()
        assertTrue(f.hardware.sawCommittedRevoke)
        assertTrue(f.grants.containsKey(f.uris[1]))
        val incoming = f.hardware.assignment(1)
        f.hardware.countPublishedReceiptPolls = true
        f.hardware.publishNaturalReceipt = true
        val before = f.hardware.polls.get()
        f.drain("actual player consumes multiple polls with the now-visible receipt") {
            f.hardware.polls.get() >= before + 5 && f.readers[1].closed && !f.grants.containsKey(f.uris[1])
        }
        assertTrue(f.accepted.isEmpty())
        assertFalse((0 until f.player.mediaItemCount).any { f.player.getMediaItemAt(it).mediaId == f.items[1].mediaId })
        assertTrue("retired registration retained B: before=$incoming now=${f.hardware.assignment(1)}, grant=${f.grants.containsKey(f.uris[1])}, readerClosed=${f.readers[1].closed}",
            f.readers[1].closed && !f.grants.containsKey(f.uris[1]))
    }

    @Test fun reviewerSameRealmSaveKeepsPromotedDecoderWhileFirstPublicProjectionIsMasked() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val field = SimpleBasePlayer::class.java.getDeclaredField("pendingOperations").apply { isAccessible = true }
        @Suppress("UNCHECKED_CAST")
        val pending = field.get(f.player) as MutableSet<ListenableFuture<*>>
        val mask = com.google.common.util.concurrent.SettableFuture.create<Any?>()
        pending.add(mask) // Simulate Media3 masking without any deferred command side effects.
        try {
            assertTrue(f.hardware.crossNatural(buffered = true))
            f.drain("B prepared for first projection but still not in public timeline") { f.accepted.size == 1 && f.readers[0].closed }
            assertEquals(1, f.player.mediaItemCount)
            f.hardware.publishNaturalReceipt = false // Count actual native state reads while save is held.
            val before = f.hardware.polls.get()
            f.whileRotationSaving {
                f.drain("first-publication mask stays active through save") { f.hardware.polls.get() > before + 3 }
                assertFalse("successful same-epoch secure save retired accepted B before first projection", f.readers[1].closed)
            }
        } finally { pending.remove(mask) }
    }

    @Test fun heldRetiredCutDrainsWithoutReceiptAndCannotReplayOverFreshSelection() {
        for (faulted in listOf(false, true)) Fixture(authoredSuccessor = false).use { f ->
            f.armNatural()
            val incumbent = f.hardware.assignment(0)
            val incumbentGrant = f.grants.getValue(f.uris[0])
            f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural(buffered = true))
            f.player.setMediaItems(listOf(f.items[2]))
            f.player.prepare()
            f.player.play()
            val deferred = f.pendingOperations()
            assertEquals(3, deferred.size)
            if (faulted) f.hardware.outputError = -899
            val closeEntered = java.util.concurrent.CountDownLatch(1)
            val allowClose = java.util.concurrent.CountDownLatch(1)
            val readerClosed = java.util.concurrent.CountDownLatch(1)
            val candidateGrant = f.grants.getValue(f.uris[1])
            f.readers[1].beforeClose = {
                closeEntered.countDown()
                check(allowClose.await(8, TimeUnit.SECONDS))
            }
            f.readers[1].afterClose = { readerClosed.countDown() }
            // Reader destruction is observed on IO; the exact grant settles on Main afterward.
            fun settled() =
                f.readers[1].closed && f.hardware.assignment(1) == null && deferred.all { it.isDone } &&
                    f.retirementSettled()
            try {
                f.failSaveThenRetryOffMain()
                f.drain("retired cut has entered reader destruction") {
                    closeEntered.count == 0L && deferred.all { it.isDone }
                }
                assertNull(f.hardware.assignment(1))
                assertSame(candidateGrant, f.grants[f.uris[1]])
                allowClose.countDown()
                assertTrue(readerClosed.await(4, TimeUnit.SECONDS)) // Do not pump Main before checking settlement.
                assertSame(candidateGrant, f.grants[f.uris[1]])
                assertFalse("reader destruction is not Main grant settlement", settled())
                f.drain("exact retired cut drains while receipt remains withheld", predicate = ::settled)
            } finally {
                allowClose.countDown()
            }
            assertTrue(deferred.all { it.isCancelled })
            assertEquals(f.items[0], f.player.currentMediaItem)
            assertEquals(1, f.player.mediaItemCount)
            assertEquals(DURATION, f.player.currentPosition)
            assertEquals(if (faulted) Player.STATE_IDLE else Player.STATE_ENDED, f.player.playbackState)
            assertEquals(faulted, f.player.playerError != null)
            assertFalse(f.player.playWhenReady)
            assertFalse(f.player.isPlaying)
            assertEquals(incumbent, f.hardware.assignment(0))
            assertSame(incumbentGrant, f.grants[f.uris[0]])
            assertFalse(f.readers[0].closed)
            assertFalse(f.grants.containsKey(f.uris[1]))
            assertTrue(f.completed.isEmpty())
            assertTrue(f.accepted.isEmpty())
            assertEquals(listOf(0, 1), f.hardware.loads.map { it.first })
            assertEquals(listOf(0), f.hardware.plays)

            f.player.setMediaItems(listOf(f.items[2]))
            f.player.prepare()
            f.drain("fresh replacement is prepared without replayed Play") {
                f.player.currentMediaItem == f.items[2] && f.player.playbackState == Player.STATE_READY
            }
            assertFalse(f.player.playWhenReady)
            assertEquals(listOf(0), f.hardware.plays)
            f.player.play()
            f.drain("fresh explicit Play starts only the replacement") { f.player.isPlaying }
            val freshAssignment = f.hardware.assignment(0)
            assertNotEquals(incumbent, freshAssignment)
            f.hardware.countPublishedReceiptPolls = true
            val before = f.hardware.polls.get()
            f.hardware.publishNaturalReceipt = true
            f.drain("old receipt arrives after fresh selection") { f.hardware.polls.get() >= before + 3 }
            assertEquals(f.items[2], f.player.currentMediaItem)
            assertEquals(freshAssignment, f.hardware.assignment(0))
            assertTrue(f.player.isPlaying)
            assertFalse(f.readers[2].closed)
            assertTrue(f.accepted.isEmpty())
            assertFalse(f.grants.containsKey(f.uris[1]))
            assertEquals(listOf(0, 1, 0), f.hardware.loads.map { it.first })
            assertEquals(listOf(0, 0), f.hardware.plays)
        }
    }

    @Test fun refusedUnprojectedCutUnassignCannotLeaveBRenderingOrReleaseItsBacking() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val assignment = checkNotNull(f.hardware.assignment(1))
        val backing = f.grants.getValue(f.uris[1])
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true))
        assertTrue(f.hardware.bufferedOutput(1))
        f.hardware.rejectCutUnassign = 1
        f.hardware.heldUnloadDeck = 1
        try {
            f.failSaveThenRetryOffMain()
            f.drain("the first hidden-cut unassign refused") { f.hardware.cutUnassignRefusals.get() == 1 }
            val before = f.hardware.polls.get()
            f.drain("real owner reobserves the previously audible cut") { f.hardware.polls.get() >= before + 4 }
            assertFalse("refused unassign left retired B rendering buffered audio", f.hardware.bufferedOutput(1))
            assertEquals(listOf(1 to assignment), f.hardware.cutPauses)
            assertEquals(assignment, f.hardware.assignment(1))
            assertSame(backing, f.grants[f.uris[1]])
            assertTrue(f.player.retainsNaturalSourceGrant(f.uris[1], backing))
            assertFalse(f.readers[1].closed)
            assertTrue(f.accepted.isEmpty())
        } finally { f.hardware.heldUnloadDeck = -1 }
        f.drain("bounded cleanup drains and releases only B") {
            f.readers[1].closed && f.hardware.assignment(1) == null && !f.grants.containsKey(f.uris[1])
        }
        assertEquals(2, f.hardware.cutUnassignAttempts.get())
        assertEquals(f.items[0], f.player.currentMediaItem)
        assertEquals(Player.STATE_ENDED, f.player.playbackState)
        assertTrue(f.completed.isEmpty())
        assertEquals(listOf(0), f.hardware.plays)

        f.player.setMediaItems(listOf(f.items[2])); f.player.prepare()
        f.drain("fresh D is prepared on its own assignment") { f.player.currentMediaItem == f.items[2] && f.player.playbackState == Player.STATE_READY }
        f.player.play()
        f.drain("fresh explicit Play, not the old cut") { f.player.isPlaying }
        val fresh = f.hardware.assignment(0)
        f.hardware.countPublishedReceiptPolls = true
        f.hardware.publishNaturalReceipt = true
        val before = f.hardware.polls.get()
        f.drain("the old receipt is sampled behind D") { f.hardware.polls.get() >= before + 3 }
        assertEquals(fresh, f.hardware.assignment(0))
        assertTrue(f.hardware.bufferedOutput(0))
        assertEquals(2, f.hardware.cutUnassignAttempts.get())
        assertEquals(listOf(1 to assignment), f.hardware.cutPauses)
        assertEquals(listOf(0, 0), f.hardware.plays)
        assertTrue(f.accepted.isEmpty())
    }

    @Test fun committedCutWithWithdrawnOrReplacedGrantQuietsBeforeRefusedUnassign() {
        for (slot in 0..1) for (replace in listOf(false, true)) Fixture(authoredSuccessor = false).use { f ->
            f.armNatural()
            val incoming = checkNotNull(f.hardware.assignment(1))
            val backing = f.grants.getValue(f.uris[1])
            val uri = f.uris[slot]
            val old = f.grants.getValue(uri)
            val replacement = if (replace) MediaGrant(old.scope, old.track) else null
            f.hardware.publishNaturalReceipt = false
            assertTrue(f.hardware.crossNatural(buffered = true))
            assertTrue(f.hardware.bufferedOutput(1))
            f.hardware.rejectCutUnassign = 1
            f.hardware.heldUnloadDeck = 1
            try {
                if (replacement == null) f.grants.remove(uri) else f.grants[uri] = replacement
                f.hardware.publishNaturalReceipt = true
                f.drain("committed B's first unassign was refused") { f.hardware.cutUnassignRefusals.get() == 1 }
                assertEquals(listOf(1 to incoming), f.hardware.cutPauses)
                assertEquals(1 to incoming, f.hardware.acknowledgedHandoffPause())
                assertFalse("buffered B must be silent despite the refusal", f.hardware.bufferedOutput(1))
                assertEquals(incoming, f.hardware.assignment(1))
                assertFalse(f.readers[1].closed)
                assertSame(replacement, f.grants[uri])
                if (slot == 0) {
                    assertSame(backing, f.grants[f.uris[1]])
                    assertTrue(f.player.retainsNaturalSourceGrant(f.uris[1], backing))
                }
                assertTrue(f.accepted.isEmpty()); assertTrue(f.completed.isEmpty())
            } finally { f.hardware.heldUnloadDeck = -1 }
            f.drain("the bounded B drain and owning tail settled") { f.readers[1].closed && f.retirementSettled() }
            assertEquals(2, f.hardware.cutUnassignAttempts.get())
            assertSame(replacement, f.grants[uri])
            if (slot == 0) assertFalse(f.grants.containsKey(f.uris[1]))
            assertTrue(f.queue().none { it.mediaId == f.items[1].mediaId })
            assertTrue(f.accepted.isEmpty()); assertTrue(f.completed.isEmpty())
            assertEquals(listOf(0), f.hardware.plays)
        }
    }

    @Test fun hiddenCutPauseAdmissionDoesNotCertifySilenceOrRelease() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val assignment = checkNotNull(f.hardware.assignment(1))
        val backing = f.grants.getValue(f.uris[1])
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true))
        f.hardware.holdCutPause = true
        f.hardware.rejectCutUnassign = 1
        try {
            f.failSaveThenRetryOffMain()
            f.drain("Pause entered or the old unassign-only path was exercised") {
                f.hardware.cutPauses.isNotEmpty() || f.hardware.cutUnassignRefusals.get() > 0
            }
            assertEquals(listOf(1 to assignment), f.hardware.cutPauses)
            assertTrue("admission was not a consuming-block acknowledgement", f.hardware.bufferedOutput(1))
            assertEquals(0, f.hardware.cutUnassignAttempts.get())
            assertSame(backing, f.grants[f.uris[1]])
            assertFalse(f.readers[1].closed)
        } finally { f.hardware.holdCutPause = false }
        f.drain("post-block Pause and bounded unassign confirm") { f.readers[1].closed && !f.grants.containsKey(f.uris[1]) }
        assertEquals(2, f.hardware.cutUnassignAttempts.get())
        assertFalse(f.hardware.bufferedOutput(1))
    }

    @Test fun hiddenCutWithNeitherStopNorDrainReceiptClosesWithoutReleasingBackingEarly() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val assignment = checkNotNull(f.hardware.assignment(1))
        val backing = f.grants.getValue(f.uris[1])
        f.hardware.publishNaturalReceipt = false
        assertTrue(f.hardware.crossNatural(buffered = true))
        f.hardware.refuseCutPause = true
        f.hardware.rejectCutUnassign = 2
        val finishReader = CountDownLatch(1)
        val readerEntered = CountDownLatch(1)
        f.readers[1].beforeClose = { readerEntered.countDown(); check(finishReader.await(8, TimeUnit.SECONDS)) }
        try {
            f.failSaveThenRetryOffMain()
            f.drain("a real unassign refusal occurred") { f.hardware.cutUnassignRefusals.get() >= 1 }
            val before = f.hardware.polls.get()
            f.drain("terminal close or continued polls after refusal") {
                readerEntered.count == 0L || f.hardware.polls.get() >= before + 5 && f.hardware.closeCalls.get() == 0
            }
            assertEquals("the unconfirmed audible cut needs the existing terminal owner close", 1, f.hardware.closeCalls.get())
            f.drain("native close reached exact decoder destruction") { readerEntered.count == 0L }
            assertEquals(listOf(1 to assignment), f.hardware.cutPauses)
            assertEquals(2, f.hardware.cutUnassignAttempts.get())
            assertFalse(f.hardware.bufferedOutput(1))
            assertFalse(f.player.nativeReleased.isDone)
            assertSame(backing, f.grants[f.uris[1]])
            assertTrue(f.player.retainsNaturalSourceGrant(f.uris[1], backing))
            assertNotNull(f.player.playerError)
            assertTrue(f.accepted.isEmpty())
        } finally { finishReader.countDown() }
        f.drain("concrete ownership closes exactly once") {
            f.player.nativeReleased.isDone && f.readers[1].closed && !f.grants.containsKey(f.uris[1])
        }
        assertTrue(f.player.nativeReleased.get())
        assertEquals(1, f.hardware.closeCalls.get())
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun heldSuccessfulSavePreservesCommittedCutBeforeNativeReceiptCanPromoteIt() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        val incoming = f.hardware.assignment(1)
        f.hardware.countPublishedReceiptPolls = true
        f.whileRotationSaving {
            assertTrue(f.hardware.crossNatural(buffered = true))
            val before = f.hardware.polls.get()
            f.drain("the committed receipt is observed while secure save is still held") { f.hardware.polls.get() >= before + 5 }
            assertEquals(f.items[0], f.player.currentMediaItem)
            assertEquals(incoming, f.hardware.assignment(1))
            assertTrue(f.grants.containsKey(f.uris[1]))
            assertFalse(f.readers[1].closed)
            assertTrue(f.accepted.isEmpty())
        }
        f.drain("same reservation promotes after secure save") { f.accepted.size == 1 && f.player.currentMediaItem?.mediaId == f.items[1].mediaId }
        assertEquals(incoming, f.accepted.single().receipt.incomingAssignment)
        assertTrue(f.player.isPlaying)
        assertEquals(listOf(0), f.hardware.plays)
    }

    @Test fun staleReadinessCannotArmAfterEitherDeckSeeksAtTheSameCursor() {
        for (seekSlot in listOf(0, 1, null)) Fixture(authoredSuccessor = false).use { f ->
            f.startTail()
            val permit = f.captureNaturalOwner()
            assertTrue(f.stageNatural(permit))
            f.drain("both exact assignments loaded before readiness") { f.hardware.assignment(1) != null }
            val assignments = (0..1).map(f.hardware::assignment)
            f.hardware.afterReserve = {
                // Reserve runs after the Player took its readiness sample. Model a
                // native Seek applied at the same cursor before JNI handles Arm.
                if (seekSlot != null) assertTrue(f.hardware.control(1L, 3, seekSlot, 0.0, 0L))
            }
            f.hardware.incomingReady = true
            f.drain("exact stale or fresh traversal stamps actually reached JNI Arm") { f.hardware.armTraversals.isNotEmpty() }
            val actual = (if (seekSlot == 0) 2L else 1L) to (if (seekSlot == 1) 2L else 1L)
            assertEquals(listOf((1L to 1L) to actual), f.hardware.armTraversals)
            assertEquals(if (seekSlot == null) emptyList() else listOf(seekSlot to 0L), f.hardware.seeks)
            assertEquals(assignments[0], f.hardware.assignment(0))
            if (seekSlot != null) {
                assertEquals("same cursor and generation do not validate stale traversal", 0L, f.hardware.naturalArm)
                f.drain("rejected standby reader drained") { f.readers[1].closed }
                assertFalse(f.hardware.crossNatural(buffered = true))
                f.drain("A reaches ordinary EOF without a successor receipt") { f.player.playbackState == Player.STATE_ENDED }
                assertTrue(f.accepted.isEmpty())
                assertTrue(f.queue().none { it.mediaId == f.items[1].mediaId })
            } else {
                assertEquals(assignments[1], f.hardware.assignment(1))
                assertTrue(f.hardware.crossNatural())
                f.drain("unchanged traversals allow the exact native cut") { f.accepted.size == 1 }
                assertEquals(assignments[1], f.accepted.single().receipt.incomingAssignment)
            }
            assertEquals(listOf(0), f.hardware.plays)
        }
    }

    @Test fun borrowedOriginalCanOwnNativeHandoffButNotAContextRadioSkip() {
        Fixture(authoredSuccessor = false).use { f ->
            f.startTail()
            val occurrence = f.items.first().mediaId
            assertNotNull(f.grants.getValue(f.uris.first()).phoneAdmission)
            assertNull(f.player.contextSkipGrant(occurrence))
            assertNull(f.player.captureNaturalSuccessorOwner(contextRadio = true))
            assertEquals(occurrence, f.captureNaturalOwner().occurrence)
        }
        Fixture(authoredSuccessor = false, encoded = true).use { f ->
            f.startTail()
            val grant = f.grants.getValue(f.uris.first())
            assertNull(grant.phoneAdmission)
            assertEquals(f.captureNaturalOwner(), f.player.captureNaturalSuccessorOwner(contextRadio = true))
            assertSame(grant, f.player.contextSkipGrant(f.items.first().mediaId))
        }
    }

    @Test fun readinessFirstSeenAtOrAfterEofIsNeverAccepted() = Fixture(authoredSuccessor = false).use { f ->
        f.startTail()
        val permit = f.captureNaturalOwner()
        assertTrue(f.stageNatural(permit))
        f.drain("hidden reader assigned but pending") { f.hardware.assignment(1) != null }
        synchronized(f.hardware) { f.hardware.eof(0); f.hardware.incomingReady = true }
        f.drain("ordinary EOF and private decoder drain") {
            f.player.playbackState == Player.STATE_ENDED && f.readers[1].closed
        }
        assertNull(f.readyNatural(permit))
        assertFalse(f.stageNatural(permit))
        assertEquals(1, f.player.mediaItemCount)
        assertEquals(listOf(0), f.hardware.plays)
        assertNull(f.player.playerError)
    }

    @Test fun standbyDecoderFailureDoesNotInterruptTheSelectedTrack() = Fixture(authoredSuccessor = false).use { f ->
        f.startTail()
        val permit = f.captureNaturalOwner()
        assertTrue(f.stageNatural(permit))
        f.drain("incoming assignment entered") { f.hardware.assignment(1) != null }
        f.hardware.incomingError = 7
        f.drain("failed incoming assignment drained") { f.readers[1].closed }
        assertNull(f.readyNatural(permit))
        assertNull(f.player.playerError)
        assertTrue(f.player.isPlaying)
        f.hardware.eof(0)
        f.drain("ordinary natural end") { f.player.playbackState == Player.STATE_ENDED }
        assertEquals(listOf(0), f.hardware.plays)
        assertEquals(1, f.player.mediaItemCount)
    }

    @Test fun explicitTransportAndPreferenceAbaRevokeTheHiddenReadiness() {
        for (retire in listOf<(Fixture) -> Unit>(
            { it.player.pause(); it.player.play() },
            { it.player.seekToNextMediaItem() },
            { it.player.seekTo(500L) },
            { it.player.repeatMode = Player.REPEAT_MODE_ONE; it.player.repeatMode = Player.REPEAT_MODE_OFF },
            { assertFalse(it.player.revokeNaturalSuccessor()); it.preferenceRevision++ },
            { it.player.setMediaItems(listOf(it.items[0])) },
            { it.retireAccount() },
        )) Fixture(authoredSuccessor = false).use { f ->
            f.startTail()
            val permit = f.captureNaturalOwner()
            assertTrue(f.stageNatural(permit))
            f.hardware.incomingReady = true
            f.drain("hidden reader armed") { f.readyNatural(permit) != null && f.hardware.naturalArm > 0 }
            retire(f)
            f.drain("retired reader closed") { f.readers[1].closed }
            assertNull(f.readyNatural(permit))
            assertFalse(f.hardware.armed)
            assertTrue(f.hardware.plays.none { it == 1 })
            assertTrue((0 until f.player.mediaItemCount).none { f.player.getMediaItemAt(it).mediaId == f.items[1].mediaId })
        }
    }

    @Test fun naturalPromotionRetainsExactlyOneLateBorrowedJournal() = Fixture().use { f ->
        f.start()
        f.holdJournal().use {
            f.readyAndArmed()
            val outgoing = checkNotNull(f.hardware.assignment(0))
            val incoming = checkNotNull(f.hardware.assignment(1))
            f.hardware.eof(0, startIncoming = true)
            f.drain("EOF promotion and outgoing decoder ACK while binding is held") {
                f.player.currentMediaItem?.mediaId == f.items[1].mediaId && f.readers[0].closed
            }
            assertEquals(listOf(f.items[0].mediaId), f.completed)
            assertEquals(incoming, f.hardware.assignment(1))
            assertEquals(listOf(0 to outgoing, 1 to incoming), f.hardware.loads)
            assertEquals(listOf(0), f.hardware.plays)
            assertTrue(f.player.isPlaying)
            // The retired outgoing grant is no longer authority for this decoder or its journal.
            f.grants.remove(f.uris[0])
            f.hardware.advance(1, 2_000)
            f.drain("consumed incoming cursor while binding is held") { f.player.currentPosition == 2_000L }
            assertEquals(-1L, f.journal.stamp(1))
            assertEquals(0, f.readers[1].binds.get())
            assertNull(f.history(1))
        }
        f.drain("borrowed successor preparation settled") { f.player.preparationSettled }
        assertTrue("promoted assignment lost its journal binding", f.journal.stamp(1) >= 0)
        assertEquals(1, f.readers[1].binds.get())
        f.drainJournalPoll()
        // The completion callback was delivered, but the outgoing grant was
        // revoked before its queued durable EOF could be accepted.
        assertEquals(6_000L, f.history(0)?.bookmark)
        assertNull("binding plus a stationary playing cursor is not durable evidence", f.history(1))
        f.hardware.advance(1, 8_000)
        f.drain("incoming consumed samples became a checkpoint") { f.history(1)?.bookmark == 8_000L }
        f.hardware.eof(1)
        f.drain("incoming qualified end cleared its own checkpoint") {
            f.completed.size == 2 && f.history(1)?.bookmark == null
        }
        assertEquals(f.items.map { it.mediaId }, f.completed)
        assertEquals(1, f.readers[1].binds.get())
        assertEquals(2, f.hardware.loads.size)
        assertNull(f.player.playerError)
    }

    @Test fun cancellingAnUnselectedHeldBindingCannotAttachOrRetireOutgoingPlayback() = Fixture().use { f ->
        f.start()
        f.holdJournal().use {
            f.readyAndArmed()
            f.player.repeatMode = androidx.media3.common.Player.REPEAT_MODE_ONE
            f.drain("cancelled incoming decoder ACK before journal IO release") { f.readers[1].closed }
            assertEquals(f.items[0].mediaId, f.player.currentMediaItem?.mediaId)
            assertTrue(f.player.isPlaying)
        }
        f.hardware.advance(0, 12_000)
        f.drain("outgoing checkpoint after cancelled optional source") { f.history(0)?.bookmark == 12_000L }
        assertEquals(-1L, f.journal.stamp(1))
        assertNull(f.history(1))
        assertEquals(0, f.readers[1].binds.get())
        assertEquals(listOf(0), f.hardware.plays)
        assertTrue(f.completed.isEmpty())
    }

    @Test fun revokedHeldPromotedSourceCannotAttachToTheRetiredAssignment() = Fixture().use { f ->
        f.start()
        f.holdJournal().use {
            f.readyAndArmed()
            f.hardware.eof(0, startIncoming = true)
            f.drain("incoming selection while binding is held") { f.player.currentMediaItem?.mediaId == f.items[1].mediaId }
            f.grants.remove(f.uris[1])
            f.drain("promoted source authority revoked while journal IO is held") { !f.player.playWhenReady }
            assertEquals(-1L, f.journal.stamp(1))
        }
        f.drain("revoked promoted source decoder ACK and settled preparation") { f.readers[1].closed && f.player.preparationSettled }
        assertFalse(f.player.isPlaying)
        assertEquals(-1L, f.journal.stamp(1))
        assertEquals(0, f.readers[1].binds.get())
        assertNull(f.history(1))
    }

    private class Reader(private val current: () -> Boolean) : NativePcmReader {
        val binds = AtomicInteger()
        @Volatile var closed = false
        private var revoked = false
        override fun open() = 48_000
        override fun read(first: Long, count: Int, destination: ByteBuffer): Int {
            check(current() && !revoked && !closed)
            destination.putShort(42)
            return count
        }
        override fun endFrames() = DURATION * 48
        // For this finite long source, the real journal invokes it exactly once per bind.
        override fun longFormConfirmed(): Boolean { binds.incrementAndGet(); return true }
        override fun revoke() { revoked = true }
        @Volatile var beforeClose: (() -> Unit)? = null
        @Volatile var afterClose: (() -> Unit)? = null
        override fun closeReader(): Boolean { beforeClose?.invoke(); closed = true; afterClose?.invoke(); return true }
    }

    /** Only the JNI boundary is modeled; Player, handler owner, wire parser and journal are real. */
    private class Hardware : NativeCallbackCalls {
        private data class Deck(val id: Long, val reader: NativePcmReader?, var position: Long = 0, val initialSeekSequence: Long = if (position > 0) id else 0, var playing: Boolean = false, var eof: Long = 0, var traversal: Long = 1, var speed: Double = 1.0, var configuredSpeed: Double = speed, var appliedSpeedRequest: Long = 0) {
            var appliedSeekSequence = initialSeekSequence
        }
        private val decks = arrayOfNulls<Deck>(2)
        @Volatile var holdInitialSeekAck = false
        @Volatile var acceptPublicSeek = false
        @Volatile var holdResumeAck = false
        @Volatile var sawInitialReadinessWait = false
        @Volatile var coherent = true
        @Volatile var incomingReady = false
        @Volatile var unsealedOutgoing = false
        @Volatile var incomingError = 0
        @Volatile var naturalArm = 0L
        val reservations = AtomicInteger()
        @Volatile var reserveUnavailable = false
        @Volatile var publishNaturalReceipt = true
        @Volatile var outputError = 0
        @Volatile var sawCommittedRevoke = false
        @Volatile var heldUnloadDeck = -1
        @Volatile var refuseUnloadDeck = -1
        val refusedUnloads = CopyOnWriteArrayList<Int>()
        @Volatile var unloadEntered = -1
        @Volatile var rejectCutUnassign = 0
        @Volatile var holdCutPause = false
        @Volatile var refuseCutPause = false
        @Volatile var refuseOrdinaryPauseDeck = -1
        val closeCalls = AtomicInteger()
        val cutUnassignRefusals = AtomicInteger()
        val cutUnassignAttempts = AtomicInteger()
        val cutPauses = CopyOnWriteArrayList<Pair<Int, Long>>()
        private var pendingCutPause: Pair<Int, Long>? = null
        private var acknowledgedCutPause: Pair<Int, Long>? = null
        private var pendingUnload = -1
        val polls = AtomicInteger()
        @Volatile var countPublishedReceiptPolls = false
        val recoveries = AtomicInteger()
        @Volatile var lastRevokedToken = 0L
        @Volatile var afterReserve: (() -> Unit)? = null
        private var naturalToken = 0L
        private var naturalLive = false
        private var cut: NativeNaturalHandoffReceipt? = null
        @Volatile var sawIncomingReadySnapshot = false
        @Volatile var sawIncomingReadinessWait = false
        @Volatile var losePlayReply = false
        @Volatile var armed = false
        val loads = CopyOnWriteArrayList<Pair<Int, Long>>()
        val plays = CopyOnWriteArrayList<Int>()
        val pauses = CopyOnWriteArrayList<Int>()
        @Volatile var variableSpeed = false
        val speedCommands = CopyOnWriteArrayList<Triple<Int, Long, Double>>()
        val seeks = CopyOnWriteArrayList<Pair<Int, Long>>()
        val armTraversals = CopyOnWriteArrayList<Pair<Pair<Long, Long>, Pair<Long?, Long?>>>()
        @Synchronized fun acknowledgedHandoffPause() = acknowledgedCutPause
        private val speedRequests = mutableListOf<Long>()
        @Synchronized fun applySpeed(index: Int = speedCommands.lastIndex) {
            val (slot, identity, speed) = speedCommands[index]
            checkNotNull(decks[slot]).apply {
                check(id == identity)
                this.speed = speed
                appliedSpeedRequest = if (index == speedCommands.lastIndex) speedRequests[index] else 0
            }
        }
        override fun open() = 1L
        @Synchronized override fun recoverOutput(handle: Long): NativeOutputRecovery {
            recoveries.incrementAndGet()
            if (outputError == 0) return NativeOutputRecovery.Healthy
            decks.forEach { it?.playing = false }
            outputError = 0
            return NativeOutputRecovery.Reset
        }
        override fun load(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long) =
            loadSpeed(handle, deck, path, identity, generation, positionMs, 1.0)
        @Synchronized override fun loadSpeed(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean {
            check(identity == generation && decks[deck] == null && File(path).length() == 1L)
            decks[deck] = Deck(identity, null, positionMs, speed = speed)
            loads += deck to identity
            return true
        }
        @Synchronized override fun loadReader(handle: Long, deck: Int, reader: NativePcmReader, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean {
            check(identity == generation && decks[deck] == null && reader.open() == 48_000)
            decks[deck] = Deck(identity, reader, positionMs, speed = speed)
            loads += deck to identity
            return true
        }
        @Synchronized override fun control(handle: Long, operation: Int, deck: Int, value: Double, eventNanos: Long): Boolean {
            when (operation) {
                1 -> {
                    decks[deck]!!.playing = true
                    plays += deck
                    if (losePlayReply) { losePlayReply = false; error("Play reply lost after submission") }
                }
                2 -> {
                    if (deck == refuseOrdinaryPauseDeck) return false
                    pauses += deck; decks[deck]?.playing = false
                }
                3 -> checkNotNull(decks[deck]).apply { position = value.toLong(); traversal++; seeks += deck to position }
                8 -> {
                    unloadEntered = deck
                    if (deck == refuseUnloadDeck) {
                        refusedUnloads += deck
                        return false // No unassign or storage destruction took place.
                    }
                    if (cut?.incomingAssignment == decks[deck]?.id && decks[deck] != null) {
                        cutUnassignAttempts.incrementAndGet()
                        if (rejectCutUnassign > 0) {
                            rejectCutUnassign--
                            cutUnassignRefusals.incrementAndGet()
                            return false // Refused before changing deck or output state.
                        }
                    }
                    if (deck != heldUnloadDeck) decks[deck] = null else pendingUnload = deck
                }
                10 -> {
                    val d = checkNotNull(decks[deck])
                    d.configuredSpeed = value
                    d.appliedSpeedRequest = 0
                    speedRequests += eventNanos
                    speedCommands += Triple(deck, d.id, value)
                }
                11 -> {
                    if (decks[deck]?.id != eventNanos || outputError != 0) return false
                    cutPauses += deck to eventNanos
                    if (refuseCutPause) return false
                    pendingCutPause = deck to eventNanos
                }
            }
            return true
        }
        @Synchronized override fun seek(handle: Long, deck: Int, generation: Long, positionMs: Double): Long {
            check(decks[deck]?.id == generation)
            seeks += deck to positionMs.toLong()
            if (!acceptPublicSeek) return 0
            val d = checkNotNull(decks[deck])
            d.position = positionMs.toLong()
            d.traversal++
            d.appliedSeekSequence = generation + d.traversal
            return d.appliedSeekSequence
        }
        @Synchronized override fun crossfade(handle: Long, outgoing: Int, outgoingGeneration: Long, incoming: Int, incomingGeneration: Long, milliseconds: Long): Boolean {
            check(decks[outgoing]?.id == outgoingGeneration && decks[incoming]?.id == incomingGeneration)
            if (milliseconds > 0) armed = true
            return true
        }
        override fun reserveNaturalHandoff(handle: Long): Long {
            reservations.incrementAndGet()
            if (reserveUnavailable) return 0
            val token = synchronized(this) { (++naturalToken).also { naturalLive = true } }
            afterReserve?.invoke()
            return token
        }
        @Synchronized override fun revokeNaturalHandoff(handle: Long, token: Long): Boolean {
            if (token != naturalToken) return false
            lastRevokedToken = token
            if (cut?.token == token) { sawCommittedRevoke = true; return true }
            naturalLive = false
            return false
        }
        @Synchronized override fun armNaturalHandoff(handle: Long, token: Long, out: Int, og: Long, ot: Long, incoming: Int, ig: Long, it: Long): Boolean {
            val accepted = naturalLive && token == naturalToken && incomingReady &&
                decks[out]?.let { deck -> deck.id == og && deck.traversal == ot && deck.playing } == true &&
                decks[incoming]?.let { deck -> deck.id == ig && deck.traversal == it } == true
            if (accepted) naturalArm = token
            armTraversals += (ot to it) to (decks[out]?.traversal to decks[incoming]?.traversal)
            return accepted
        }
        @Synchronized fun crossNatural(buffered: Boolean = false): Boolean {
            // An audio callback can already hold decoded A/B PCM; a Java source
            // read refusal is not evidence that the native frame gate stopped it.
            if (buffered) checkNotNull(decks[0]).apply { check(playing); position = DURATION; eof++; playing = false }
            else eof(0)
            if (!naturalLive || naturalArm == 0L || naturalArm != naturalToken || !incomingReady) return false
            val a = checkNotNull(decks[0]); val b = checkNotNull(decks[1])
            check(b.position == 0L && !b.playing)
            naturalLive = false
            cut = NativeNaturalHandoffReceipt(naturalArm, a.id, b.id, a.eof, DURATION * 48)
            b.playing = true
            if (buffered) b.position = 10L else advance(1, 10L)
            return true
        }
        @Synchronized fun assignment(deck: Int) = decks[deck]?.id
        @Synchronized fun unassignPending() = pendingUnload
        // Already decoded PCM is independent of the borrowed-reader revoke bit.
        @Synchronized fun bufferedOutput(deck: Int) = outputError == 0 && decks[deck]?.playing == true
        @Synchronized fun advance(deck: Int, position: Long) {
            val d = checkNotNull(decks[deck]); check(d.playing)
            d.reader?.let { reader ->
                val buffer = ByteBuffer.allocate(2)
                check(reader.read(position * 48, 1, buffer) == 1 && buffer.getShort(0) == 42.toShort())
            }
            d.position = position
        }
        @Synchronized fun eof(deck: Int, startIncoming: Boolean = false) {
            advance(deck, DURATION)
            decks[deck]!!.apply { eof++; playing = false }
            if (startIncoming) {
                check(armed)
                decks[1]!!.playing = true
                advance(1, 1_000)
            }
        }
        @Synchronized override fun state(handle: Long): String {
            // Distinguish the real readiness snapshot from periodic owner polls.
            if ((decks[1] != null || !coherent && decks[0] != null) && Thread.currentThread().stackTrace.any {
                it.className.startsWith(NativeCallbackOwner::class.java.name + "\$snapshot\$")
            }) {
                if (!coherent && decks[0] != null) sawInitialReadinessWait = true
                if (decks[1] != null) { if (incomingReady) sawIncomingReadySnapshot = true else sawIncomingReadinessWait = true }
            }
            pendingCutPause?.takeUnless { holdCutPause }?.let { (slot, generation) ->
                decks[slot]?.takeIf { it.id == generation }?.let {
                    it.playing = false
                    acknowledgedCutPause = slot to generation
                }
                pendingCutPause = null
            }
            if (pendingUnload >= 0 && pendingUnload != heldUnloadDeck) {
                decks[pendingUnload] = null
                pendingUnload = -1
            }
            val fault = outputError
            // The test can release the handoff as soon as it observes this poll.
            // Count and serialize the same native snapshot, not two volatile reads.
            val publish = publishNaturalReceipt
            if (cut != null && (!publish || countPublishedReceiptPolls)) polls.incrementAndGet()
            val root = JSONObject().put("error", fault).put("sampleRate", 48_000).put("coherent", coherent)
            if (variableSpeed) root.put("speedMin", 0.5).put("speedMax", 2.0)
            root.put("naturalEndVersion", 1).put("decks", JSONArray().apply { decks.forEachIndexed { slot, d ->
                    val id = d?.id ?: 0L
                    val duration = if (slot == 0 && unsealedOutgoing) 0L else DURATION
                    put(JSONObject().put("identity", id).put("generation", id).put("positionMs", d?.position ?: 0)
                        .put("sourceFrame", (d?.position ?: 0L) * 48.0)
                        .put("durationMs", duration).put("sourceRate", 48_000).put("sourceFrames", duration * 48)
                        .put("ready", coherent && fault == 0 && d != null && (slot == 0 || incomingReady) &&
                            (!holdResumeAck || d.traversal == 1L)).put("preparing", false)
                        .put("playing", d?.playing == true).put("rate", d?.speed ?: 1.0).put("speed", d?.configuredSpeed ?: 1.0).put("eofCount", d?.eof ?: 0)
                        .put("appliedSpeedRequest", d?.appliedSpeedRequest ?: 0)
                        .put("initialSeekSequence", d?.initialSeekSequence ?: 0L)
                        .put("appliedSeekSequence", if (holdInitialSeekAck) 0L else d?.appliedSeekSequence ?: 0L)
                        .put("handoffPaused", acknowledgedCutPause == (slot to id))
                        .put("error", if (slot == 1 && d != null) incomingError else 0)
                        .put("openDecoders", if (d == null) 0 else 1).put("traversalRevision", if (fault == 0) d?.traversal ?: 0 else 0)
                        .put("naturalEndCount", if (fault == 0) d?.eof ?: 0 else 0).put("naturalEndIdentity", if (fault == 0) id else 0)
                        .put("naturalEndGeneration", if (fault == 0) id else 0).put("naturalEndTraversalRevision", if (fault == 0) d?.traversal ?: 0 else 0))
                } })
            if (publish) cut?.let { root.put("naturalHandoffToken", it.token)
                .put("naturalHandoffFrom", it.outgoingAssignment).put("naturalHandoffTo", it.incomingAssignment)
                .put("naturalHandoffEndCount", it.endCount).put("naturalHandoffFirstFrame", it.firstOutputFrame) }
            else cut?.let { root.put("naturalHandoffPending", it.token) }
            return root.toString()
        }
        @Synchronized override fun close(handle: Long): Boolean { closeCalls.incrementAndGet(); decks.fill(null); return true }
    }

    private class Fixture(authoredSuccessor: Boolean = true, encoded: Boolean = false, includePlayNextRow: Boolean = false,
        accountObserverDispatcher: MainCoroutineDispatcher = Dispatchers.Main) : AutoCloseable {
        @Volatile private var refuseSave = false
        @Volatile private var gateSave: (() -> Unit)? = null
        private val root = Files.createTempDirectory("native-successor-journal-").toFile()
        private val store = DeviceListeningStore(File(root, "listening.json"))
        private val jobs = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        private val graph = AppGraph(object : ContextWrapper(RuntimeEnvironment.getApplication()) {
            override fun getNoBackupFilesDir() = root
        }, ApiEndpoint.parse("https://fixture.invalid/api/v1"), store = object : SessionStore {
            override fun load(endpoint: ApiEndpoint): SecretTokens? = null
            override fun save(endpoint: ApiEndpoint, tokens: SecretTokens) { if (refuseSave) throw java.io.IOException("fixture save failure"); gateSave?.invoke() }
            override fun clear() {}
        }, openPhoneAudioStore = { store })
        val hardware = Hardware()
        val grants = ConcurrentHashMap<String, MediaGrant>()
        val uris = listOf("soundq://track/1/outgoing", "soundq://track/2/incoming", "soundq://track/3/manual", "soundq://track/4/play-next")
            .take(if (authoredSuccessor) 2 else if (includePlayNextRow) 4 else 3)
        val items = uris.mapIndexed { i, uri ->
            MediaItem.Builder().setMediaId(UUID(0, i + 1L).toString()).setUri(Uri.parse(uri))
                .setMediaMetadata(MediaMetadata.Builder().setExtras(Bundle().apply {
                    putLong("trackId", i + 1L)
                    if (!authoredSuccessor && i == 1) putString("radioReason", "harmonic_tempo")
                    if (i >= 2) putBoolean("manual", true)
                    if (encoded) putString("origin", if (i >= 2) "Manual" else "Context")
                }).build()).build()
        }
        val readers = CopyOnWriteArrayList<Reader>()
        val acquired = CopyOnWriteArrayList<String>()
        @Volatile var onAcquire: ((Int) -> Unit)? = null
        @Volatile var borrowedResume: Pair<String, Long>? = null
        val encodedFiles = List(uris.size) { CopyOnWriteArrayList<File>() }
        val completed = mutableListOf<String>()
        val retiredGrants = mutableListOf<Pair<String, MediaGrant>>()
        val accepted = mutableListOf<NativeCallbackPlayer.AcceptedNaturalSuccessor>()
        private val admissions: List<com.soundq.android.data.device.PhoneSourceAdmission>
        val player: NativeCallbackPlayer
        val journal: NativeListeningJournal
        private val ownerThread: HandlerThread

        init {
            val seedAccess = store.unlock()
            val scan = ScanGrant(ScanGrantId(UUID(1, 1)), GrantKind.INDEXED, "fixture", ProviderLocator("fixture", "index"), true)
            check(store.putGrant(seedAccess, scan) != Mutation.REFUSED)
            check(store.publishScan(checkNotNull(store.beginScan(seedAccess, scan.id)), items.mapIndexed { i, _ ->
                DiscoveredAudio(ProviderObjectId("fixture", "source-$i"), ProviderLocator("fixture", "content://fixture/$i"),
                    ContentRevision((i + 1).toString().repeat(64), 64), OriginalMetadata("source-$i.mp3"), DURATION)
            }) != Mutation.REFUSED)
            check(graph.session.accept(graph.session.beginIntent(), SecretTokens("fixture", "fixture", "fixture")))
            graph.phoneAudio.start()
            admissions = runBlocking {
                withTimeout(4_000) {
                    // The initial snapshot predates the storage grant, which invalidates earlier admissions.
                    val state = graph.phoneAudio.state.first { it.scan != null && graph.phoneAudio.current(graph.session.version()) }
                    val rows = checkNotNull(state.snapshot).files.sortedBy { it.objectId.objectId }
                    rows.map { checkNotNull(graph.phoneAudio.admit(it)) }.also { check(it.size == items.size) }
                }
            }
            graph.crossfadePreferences.load()
            check(graph.crossfadePreferences.setSeconds(checkNotNull(graph.crossfadePreferences.capture()), if (authoredSuccessor) 2 else 0) { true })
            uris.forEachIndexed { i, uri -> grants[uri] = MediaGrant(checkNotNull(graph.session.capture()), TrackId(i + 1L)) }
            player = NativeCallbackPlayer(graph, grants, jobs, hardware, object : NativeCallbackSource {
                override fun prepare(item: MediaItem, current: () -> Boolean): File = error("Expected typed acquisition")
                override fun acquire(item: MediaItem, current: () -> Boolean): NativePlaybackSource {
                    val i = items.indexOfFirst { it.mediaId == item.mediaId }
                    acquired += item.mediaId
                    onAcquire?.invoke(i)
                    if (encoded) return NativePlaybackSource.OwnedTemporary(File.createTempFile("source-$i-", ".encoded", root).also {
                        val content = item.mediaMetadata.extras!!.getLong("trackId") - 1
                        it.writeBytes(byteArrayOf(content.toByte())); encodedFiles[i] += it
                    })
                    checkNotNull(grants[uris[i]]).phoneAdmission = admissions[i]
                    val reader = Reader(current).also { readers += it }
                    return NativePlaybackSource.BorrowedOriginal(reader, borrowedResume?.takeIf { it.first == item.mediaId }?.second ?: 0L, DURATION, admissions[i].row.canonicalId, current)
                }
            }, accountObserverDispatcher = accountObserverDispatcher)
            journal = field(player, "journal") as NativeListeningJournal
            ownerThread = field(field(player, "owner"), "thread") as HandlerThread
            player.setMediaItems(if (authoredSuccessor) items else items.take(1))
            player.addCompletionListener { completed += it.mediaId }
            player.onNaturalSuccessorAccepted = { accepted += it }
        }

        // Only the service's Android mounting is omitted. The listener invokes the
        // same prune body over the real masked SimpleBasePlayer and grant map.
        fun installServiceGrantPruning(bindRetirement: Boolean = false, hiddenCandidate: Boolean = true, afterPrune: () -> Unit = {}): () -> Unit {
            val service = SoundQLibraryService()
            val continuation = ServiceLibraryContinuation(player, ServiceTransportPlayer(player) { true }, graph, jobs) { _, _ ->
                error("Unexpected library continuation")
            }
            if (hiddenCandidate) {
                val staged = grants.getValue(uris[1])
                continuation.privateGrantUri = { uris[1].takeIf { accepted.isEmpty() && grants[it] === staged } }
            }
            mapOf("player" to player, "grants" to grants, "continuation" to continuation).forEach { (name, value) ->
                SoundQLibraryService::class.java.getDeclaredField(name).apply { isAccessible = true }.set(service, value)
            }
            if (bindRetirement) player.onNaturalGrantRetired = { uri, grant ->
                retiredGrants += uri to grant
                service.prunePlaybackGrants(uri to grant)
            }
            player.addListener(object : Player.Listener {
                override fun onTimelineChanged(timeline: androidx.media3.common.Timeline, reason: Int) {
                    service.prunePlaybackGrants()
                    afterPrune()
                }
            })
            return { service.prunePlaybackGrants() }
        }

        fun retirementSettled() = (field(player, "tail") as Job?)?.isCompleted == true
        class ClockPort(val incarnation: () -> String, val transport: ServiceTransportPlayer,
            val add: (MediaItem) -> ListenableFuture<List<MediaItem>>, val seek: () -> Deferred<Boolean>)
        private var closeClock: (() -> Unit)? = null
        fun installClockService(): ClockPort {
            val app = RuntimeEnvironment.getApplication() as Application
            val service = org.robolectric.Robolectric.buildService(SoundQLibraryService::class.java).get()
            val type = SoundQLibraryService::class.java
            val transport = ServiceTransportPlayer(player) { true }
            val continuation = ServiceLibraryContinuation(player, transport, graph, jobs) { _, _ -> error("unexpected continuation") }
            val interrupts = SystemAudioInterruption(app, player, { true }, {})
            mapOf("graph" to graph, "account" to graph.session.capture(), "player" to player, "transport" to transport,
                "grants" to grants, "continuation" to continuation, "interruptions" to interrupts, "jobs" to jobs,
                "restoring" to true).forEach { (name, value) -> type.getDeclaredField(name).apply { isAccessible = true }.set(service, value) }
            val session = MediaSession.Builder(app, transport).build()
            val callback = type.declaredClasses.single { it.simpleName == "Callback" }.getDeclaredConstructor(type)
                .apply { isAccessible = true }.newInstance(service) as MediaSession.Callback
            val controller = MediaSession.ControllerInfo.createTestOnlyControllerInfo(app.packageName, android.os.Process.myPid(),
                app.applicationInfo.uid, 1, 1, true, Bundle.EMPTY, true)
            type.getDeclaredMethod("bindPlaybackListener").apply { isAccessible = true }.invoke(service)
            closeClock = { interrupts.close(); session.release() }
            return ClockPort({ field(service, "sourceQueueIncarnation") as String }, transport,
                { item -> callback.onAddMediaItems(session, controller, listOf(item)) }) {
                val p = type.getDeclaredMethod("clockProjection").apply { isAccessible = true }.invoke(service) as PlaybackProjection
                val mode = PlayerClockMode.Song
                val request = ClockSeek(checkNotNull(p.clockAuthority), mode, 1500L, checkNotNull(projectPlayerClock(p, mode).destination(1500L)))
                val reply = callback.onCustomCommand(session, controller, SessionCommand(CLOCK_SEEK, Bundle.EMPTY),
                    Bundle().apply { putString("clockSeek", Json.encodeToString(request)) })
                jobs.async { while (!reply.isDone) delay(10); reply.get().resultCode == SessionResult.RESULT_SUCCESS }
            }
        }
        fun installProjectionClockService(): ProjectionClockPort {
            val app = RuntimeEnvironment.getApplication() as Application
            val service = org.robolectric.Robolectric.buildService(SoundQLibraryService::class.java).get()
            val type = SoundQLibraryService::class.java
            val transport = ServiceTransportPlayer(player) { true }
            val continuation = ServiceLibraryContinuation(player, transport, graph, jobs) { _, _ -> error("unexpected continuation") }
            val interrupts = SystemAudioInterruption(app, player, { true }, {})
            val callback = type.declaredClasses.single { it.simpleName == "Callback" }.getDeclaredConstructor(type)
                .apply { isAccessible = true }.newInstance(service) as MediaLibraryService.MediaLibrarySession.Callback
            val session = MediaLibraryService.MediaLibrarySession.Builder(service, transport, callback).build()
            mapOf("graph" to graph, "account" to graph.session.capture(), "player" to player, "transport" to transport,
                "grants" to grants, "continuation" to continuation, "interruptions" to interrupts, "jobs" to jobs,
                "session" to session, "restoring" to true).forEach { (name, value) -> type.getDeclaredField(name).apply { isAccessible = true }.set(service, value) }
            type.getDeclaredMethod("bindPlaybackListener").apply { isAccessible = true }.invoke(service)
            graph.jamAdmission.attachOwner(field(service, "serviceIncarnation") as String)
            graph.jamAdmission.bindAccount(graph.session.capture())
            type.getDeclaredMethod("publishSessionExtras").apply { isAccessible = true }.invoke(service)
            val projection = ControllerProjection(app, session.token)
            closeClock = { projection.close(); interrupts.close(); session.release() }
            return ProjectionClockPort(projection, service)
        }
        fun rotateJamForClock() { graph.jamAdmission.replaceOwner() }
        class ProjectionClockPort(val projection: ControllerProjection, private val service: SoundQLibraryService) {
            fun selectionEpoch() = field(service, "selectionEpoch") as Long
            fun sendWire(request: ClockSeek, appendId: String? = null): ListenableFuture<SessionResult> =
                (field(projection, "controller") as MediaController).sendCustomCommand(SessionCommand(CLOCK_SEEK, Bundle.EMPTY),
                    Bundle().apply {
                        putString("clockSeek", Json.encodeToString(request))
                        appendId?.let { putString(CLOCK_APPEND_REQUEST, it) }
                    })
            fun publishExtras() {
                SoundQLibraryService::class.java.getDeclaredMethod("publishSessionExtras").apply { isAccessible = true }.invoke(service)
            }
        }

        private lateinit var speedService: SoundQLibraryService
        private val speedFile = File(root, "listening-speed.json")
        private fun manualSpeedTarget() = PlaybackRef.Server(graph.endpoint.identity, "fixture", 3)
        fun savedManualSpeed() = ListeningSpeedPreferences(speedFile).speed(ListeningSpeedKey.of(manualSpeedTarget()))
        @Suppress("UNCHECKED_CAST")
        fun setSelectedSpeed(speed: Double): ListenableFuture<SessionResult> = SoundQLibraryService::class.java
            .getDeclaredMethod("setListeningSpeed", Bundle::class.java).apply { isAccessible = true }
            .invoke(speedService, Bundle().apply {
                putString("occurrence", player.currentMediaItem!!.mediaId)
                putDouble("speed", speed)
            }) as ListenableFuture<SessionResult>
        fun installSongSpeed(): (Double) -> Unit {
            val service = SoundQLibraryService()
            speedService = service
            val speeds = ListeningSpeedPreferences(speedFile)
            val serviceType = SoundQLibraryService::class.java
            mapOf("player" to player, "graph" to graph, "grants" to grants, "speeds" to speeds).forEach { (name, value) ->
                serviceType.getDeclaredField(name).apply { isAccessible = true }.set(service, value)
            }
            player.speedFor = { item ->
                item.localConfiguration?.uri?.toString()?.let(grants::get)?.let { grant ->
                    speeds.speed(ListeningSpeedKey.server(graph.endpoint.identity, grant.scope.accountId, grant.track.value))
                } ?: 1.0
            }
            hardware.variableSpeed = true
            val command = serviceType.getDeclaredMethod("songSpeed", Bundle::class.java).apply { isAccessible = true }
            val target = manualSpeedTarget()
            return { speed ->
                val reply = (command.invoke(service, Bundle().apply {
                    putLong("version", graph.session.version())
                    putString("target", target.wire())
                    putDouble("speed", speed)
                }) as ListenableFuture<*>).get(1, TimeUnit.SECONDS) as SessionResult
                assertEquals(SessionResult.RESULT_SUCCESS, reply.resultCode)
                assertEquals(speed, savedManualSpeed()!!, 0.0)
            }
        }
        fun replaceAfterHeldCut() {
            hardware.publishNaturalReceipt = false
            assertTrue(hardware.crossNatural())
            player.setMediaItems(listOf(items[2]))
            val pending = pendingOperations().single()
            hardware.publishNaturalReceipt = true
            drain("one accepted cut with old A and B hidden by canonical D") {
                pending.isDone && accepted.size == 1 && player.mediaItemCount == 1 && player.currentMediaItem == items[2]
            }
            pending.get(1, TimeUnit.SECONDS)
        }

        @Volatile var preferenceRevision = 0L
        fun pendingOperations(): List<ListenableFuture<*>> {
            // Inspect actual settled/cancelled command futures, not optimistic state masking.
            val field = SimpleBasePlayer::class.java.getDeclaredField("pendingOperations").apply { isAccessible = true }
            return (field.get(player) as Set<*>).filterIsInstance<ListenableFuture<*>>()
        }
        fun startTail() { player.prepare(); player.play(); drain("active outgoing tail") { player.isPlaying } }
        fun preparePaused() {
            useDefaultAdvance()
            player.prepare()
            drain("initial Pause") { player.preparationSettled && player.playbackState == Player.STATE_READY && hardware.pauses.isNotEmpty() }
            assertTrue(hardware.plays.isEmpty())
        }
        fun rotateDuringRecovery(afterRecovery: Boolean, duringSave: () -> Unit) {
            val owner = shadowOf(ownerThread.looper)
            val calls = hardware.recoveries.get()
            owner.pause()
            try {
                player.play()
                shadowOf(Looper.getMainLooper()).idle()
                assertNotNull(field(player, "outputRecovery"))
                assertEquals(calls, hardware.recoveries.get())
                if (afterRecovery) {
                    owner.idle() // Native recovery returned. Main has not settled it yet.
                    assertEquals(calls + 1, hardware.recoveries.get())
                    assertNotNull(field(player, "outputRecovery"))
                }
                whileRotationSaving {
                    repeat(3) { deliverCurrentNativeAndMainTurns() }
                    assertTrue(hardware.plays.isEmpty())
                    assertTrue(player.playWhenReady)
                    assertNull(player.playerError)
                    duringSave()
                }
            } finally { owner.unPause() }
        }
        fun queue() = (0 until player.mediaItemCount).map(player::getMediaItemAt)
        fun armOrdinaryNext() {
            hardware.incomingReady = true
            startTail()
            hardware.advance(0, DURATION - 5_000)
            drain("queued successor armed before EOF") { hardware.naturalArm > 0 }
        }
        fun rotateBeforeWarmPlay(duringSave: () -> Unit) {
            hardware.eof(0)
            captureOwnerPoll()
            val owner = shadowOf(ownerThread.looper)
            owner.pause()
            try {
                // Run the EOF publication and deferred dispatch, but not owner admission.
                shadowOf(Looper.getMainLooper()).idle()
                assertEquals(items.last(), player.currentMediaItem)
                assertTrue(player.playWhenReady)
                whileRotationSaving {
                    repeat(3) { deliverCurrentNativeAndMainTurns() }
                    assertEquals(listOf(0), hardware.plays)
                    assertNull(player.playerError)
                    duringSave()
                }
            } finally { owner.unPause() }
        }
        fun useDefaultAdvance() {
            setCrossfade(0)
            graph.listeningPreferences.load()
            assertEquals(EndOfQueue.ShuffleLibrary, graph.listeningPreferences.state.value.mode)
        }
        fun setEndOfQueue(mode: EndOfQueue) = graph.listeningPreferences.run {
            load()
            check(setMode(checkNotNull(capture()), mode) { true })
        }
        fun insertManual() = player.addMediaItem(player.currentMediaItemIndex + 1, items[2])
        fun armQueuedManual(): Long {
            setEndOfQueue(EndOfQueue.SimilarTrackRadio)
            armNatural()
            val previous = hardware.naturalArm
            insertManual()
            drain("exact queued manual cut armed after withdrawing C") { hardware.naturalArm > previous }
            return checkNotNull(hardware.assignment(1))
        }
        fun setCrossfade(seconds: Int, beforeCommit: () -> Unit = {}) = graph.crossfadePreferences.run {
            var validations = 0
            check(setSeconds(checkNotNull(capture()), seconds) {
                if (++validations == 2) beforeCommit()
                true
            })
        }
        fun firstServerHistory() = runBlocking { graph.phoneAudio.journal { store, access -> store.snapshot(access)?.history?.singleOrNull {
            (it.key as? HistoryKey.Server)?.id == ServerAudioId(1)
        } } }
        fun seedManualBookmark(positionMs: Long) = runBlocking {
            val key = HistoryKey.Server(ServerAccount(graph.endpoint.identity, "fixture"), ServerAudioId(3))
            val digest = java.security.MessageDigest.getInstance("SHA-256").digest(byteArrayOf(2)).joinToString("") { "%02x".format(it) }
            checkNotNull(graph.phoneAudio.journal { store, access ->
                val source = checkNotNull(store.bindServerContent(access, key, ContentRevision(digest, 1), DURATION))
                val traversal = checkNotNull(store.beginTraversal(source, UUID.randomUUID(), 1, 0, 0, DURATION))
                check(store.played(SuccessfulPlaybackReceipt(traversal, 1, 1_000)) == Mutation.APPLIED)
                check(store.checkpoint(SourcePositionCheckpoint(traversal, 2, positionMs)) == Mutation.APPLIED)
            })
        }
        fun armNatural() {
            startTail()
            val permit = captureNaturalOwner()
            assertTrue(stageNatural(permit))
            hardware.incomingReady = true
            drain("exact hidden successor armed") { hardware.naturalArm > 0 && readyNatural(permit) != null }
        }
        fun failRefresh() {
            val scope = checkNotNull(graph.session.capture())
            assertFalse(graph.session.refresh(scope) { throw SafeFailure(SafeFailure.Reason.Retired) })
            assertFalse(graph.session.current(scope))
        }
        fun failRefreshOffMain() {
            val worker = Executors.newSingleThreadExecutor()
            try { worker.submit { failRefresh() }.get(5, TimeUnit.SECONDS) }
            finally { worker.shutdownNow() }
        }
        fun failSaveThenRetryOffMain() {
            val worker = Executors.newSingleThreadExecutor()
            try { worker.submit {
                val scope = checkNotNull(graph.session.capture())
                val epoch = graph.session.version()
                refuseSave = true
                assertFalse(graph.session.refresh(scope) { SecretTokens("rotated", "rotated", scope.accountId) })
                assertFalse(graph.session.current(scope))
                refuseSave = false
                assertTrue(graph.session.retrySave())
                assertEquals(epoch, graph.session.version())
                assertTrue(graph.session.remoteCurrent(scope))
            }.get(5, TimeUnit.SECONDS) } finally { worker.shutdownNow() }
        }
        fun whileRotationSaving(probe: () -> Unit) {
            val worker = Executors.newSingleThreadExecutor()
            val entered = CountDownLatch(1)
            val release = CountDownLatch(1)
            val scope = checkNotNull(graph.session.capture())
            gateSave = { entered.countDown(); check(release.await(10, TimeUnit.SECONDS)) }
            try {
                val result = worker.submit<Boolean> { graph.session.refresh(scope) { SecretTokens("rotated", "rotated", scope.accountId) } }
                assertTrue(entered.await(5, TimeUnit.SECONDS))
                assertFalse(graph.session.remoteCurrent(scope))
                try { probe() } finally { release.countDown(); assertTrue(result.get(5, TimeUnit.SECONDS)) }
            } finally { release.countDown(); gateSave=null; worker.shutdownNow() }
        }
        fun accountCurrent(grant: MediaGrant) = graph.session.remoteCurrent(grant.scope)
        fun accountVersion() = graph.session.version()

        fun installReplacement() {
            grants.clear()
            grants[uris[1]] = MediaGrant(checkNotNull(graph.session.capture()), TrackId(2))
            graph.rememberTracks(listOf(com.soundq.android.data.Track(TrackId(3), "Suggested")))
            player.setMediaItems(listOf(items[1]))
        }
        fun retireAccount() {
            graph.session.revoke()
            check(graph.session.accept(graph.session.beginIntent(), SecretTokens("fixture", "fixture", "fixture")))
        }
        fun captureNaturalOwner() = checkNotNull(player.captureNaturalSuccessorOwner())
        fun stageNatural(owner: NativeCallbackPlayer.NaturalSuccessorOwner): Boolean {
            val revision = preferenceRevision
            return player.stageNaturalSuccessor(owner, items[1]) { preferenceRevision == revision }
        }
        fun readyNatural(owner: NativeCallbackPlayer.NaturalSuccessorOwner) = player.preparedNaturalSuccessor(owner)

        fun start() {
            player.prepare()
            player.play()
            drain("outgoing playing and incoming assigned but not ready") { player.isPlaying && hardware.assignment(1) != null }
            // The journal credits play only when it sees the cursor move while playing. Moving it before
            // the first playing observation is saved would leave nothing to compare, and no checkpoint.
            drain("journal observed the outgoing deck playing") { observedPlaying(0) }
            hardware.advance(0, 6_000)
            drain("outgoing durable checkpoint before the hold") { history(0)?.bookmark == 6_000L }
        }
        fun readyAndArmed() {
            hardware.incomingReady = true
            drain("both decks ready and the owner acknowledged the native arm") {
                hardware.sawIncomingReadySnapshot && hardware.armed && (field(player, "successor")?.let { field(it, "armed") } == true)
            }
            assertEquals(-1L, journal.stamp(1))
            assertEquals(0, readers[1].binds.get())
            assertNull(history(1))
        }
        fun holdJournal(): AutoCloseable {
            val mutex = field(graph.phoneAudio, "serial") as Mutex
            val token = Any()
            runBlocking(Dispatchers.IO) { withTimeout(2_000) { mutex.lock(token) } }
            return AutoCloseable { mutex.unlock(token) }
        }
        fun observedPlaying(slot: Int): Boolean {
            val bound = (field(journal, "bindings") as Map<*, *>)[slot] ?: return false
            return (field(field(bound, "binding"), "previous") as NativeCallbackDeck?)?.playing == true
        }
        fun history(slot: Int): History? {
            val source = admissions[slot].source
            val entry = store.snapshot(source.access)?.history?.singleOrNull { it.key == source.owner.key } ?: return null
            return History(entry.bookmark?.positionMs)
        }
        fun drainJournalPoll() {
            val before = field(journal, "tail")
            var next: Job? = null
            drain("fresh native journal observation") {
                next = (field(journal, "tail") as Job?)?.takeUnless { it === before }
                next != null
            }
            drain("fresh journal observation completed") { checkNotNull(next).isCompleted }
        }
        fun captureOwnerPoll(): NativeCallbackSnapshot {
            shadowOf(ownerThread.looper).idleFor(Duration.ofMillis(50))
            return NativeCallbackSnapshot.parse(player.nativeDiagnostics())
        }
        fun holdNativePoll(): AutoCloseable {
            val owner = field(player, "owner")
            val handler = field(owner, "handler") as Handler
            val poll = field(owner, "poll") as Runnable
            assertTrue(handler.hasCallbacks(poll))
            handler.removeCallbacks(poll)
            shadowOf(Looper.getMainLooper()).idle() // Deliver any already-posted poll under the old account.
            return AutoCloseable { handler.post(poll) }
        }
        fun deliverCurrentNativeAndMainTurns() {
            shadowOf(ownerThread.looper).idle()
            shadowOf(Looper.getMainLooper()).idle()
        }
        fun runMainThrough(stage: String, predicate: () -> Boolean) {
            val main = shadowOf(Looper.getMainLooper())
            repeat(100) {
                if (predicate()) return
                // Run only queued Main turns at the current virtual time, not a deadline.
                check(!main.isIdle) { "Missing Main publication: $stage" }
                main.runOneTask()
            }
            fail("Main did not deliver $stage")
        }
        fun drain(stage: String, advanceTime: () -> Boolean = { true }, predicate: () -> Boolean) {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(4)
            do {
                val step = if (advanceTime()) Duration.ofMillis(50) else Duration.ZERO
                // Once close has acknowledged on Main, the owner can already be quitting.
                // Main still needs pumping for any subsequent grant settlement.
                player.pumpOwner(ownerThread.looper, step)
                shadowOf(Looper.getMainLooper()).idle()
                if (predicate()) return
                Thread.sleep(5) // real repository IO is not a shadow looper
            } while (System.nanoTime() < deadline)
            fail("$stage; completions=$completed loads=${hardware.loads} binds=${readers.map { it.binds.get() }} stamp=${journal.stamp(1)}")
        }
        override fun close() {
            try {
                closeClock?.invoke()
                player.release()
                drain("player owner close") { player.nativeReleased.isDone }
                assertTrue(player.nativeReleased.get())
                assertTrue(readers.all { it.closed })
            } finally {
                jobs.cancel()
                graph.close()
                root.deleteRecursively()
            }
        }
    }

    private data class History(val bookmark: Long?)
    private companion object {
        const val DURATION = 720_000L
        fun field(owner: Any?, name: String): Any? = checkNotNull(owner).javaClass.getDeclaredField(name).apply { isAccessible = true }.get(owner)
    }
}
