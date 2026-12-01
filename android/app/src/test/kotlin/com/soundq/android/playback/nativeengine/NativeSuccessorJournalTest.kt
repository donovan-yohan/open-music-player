package com.soundq.android.playback.nativeengine

import android.app.Application
import android.content.ContextWrapper
import android.net.Uri
import android.os.Bundle
import android.os.Environment
import android.os.HandlerThread
import android.os.Looper
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.common.SimpleBasePlayer
import com.google.common.util.concurrent.ListenableFuture
import com.soundq.android.AppGraph
import com.soundq.android.data.ApiEndpoint
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.SecretTokens
import com.soundq.android.data.SessionStore
import com.soundq.android.data.TrackId
import com.soundq.android.data.deviceaudio.*
import com.soundq.android.playback.MediaGrant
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

    @Test fun rendererReceiptPromotesExactHiddenOccurrenceWithoutExtraPlayOrLoad() = Fixture(authoredSuccessor = false).use { f ->
        f.armNatural()
        assertEquals(1, f.player.mediaItemCount)
        assertEquals(0, f.readers[1].binds.get())
        assertTrue(f.accepted.isEmpty())
        val incoming = f.hardware.assignment(1)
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
        f.drain("actual player consumes multiple polls with the now-visible receipt") { f.hardware.polls.get() >= before + 5 }
        assertTrue(f.accepted.isEmpty())
        assertFalse((0 until f.player.mediaItemCount).any { f.player.getMediaItemAt(it) == f.items[1] })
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
                f.drain("exact retired cut drains while receipt remains withheld", ::settled)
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
            assertTrue((0 until f.player.mediaItemCount).none { f.player.getMediaItemAt(it) == f.items[1] })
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
        private data class Deck(val id: Long, val reader: NativePcmReader, var position: Long = 0, var playing: Boolean = false, var eof: Long = 0)
        private val decks = arrayOfNulls<Deck>(2)
        @Volatile var incomingReady = false
        @Volatile var incomingError = 0
        @Volatile var naturalArm = 0L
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
        @Volatile var armed = false
        val loads = CopyOnWriteArrayList<Pair<Int, Long>>()
        val plays = CopyOnWriteArrayList<Int>()
        val pauses = CopyOnWriteArrayList<Int>()
        override fun open() = 1L
        @Synchronized override fun recoverOutput(handle: Long): NativeOutputRecovery {
            recoveries.incrementAndGet()
            if (outputError == 0) return NativeOutputRecovery.Healthy
            decks.forEach { it?.playing = false }
            outputError = 0
            return NativeOutputRecovery.Reset
        }
        override fun load(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long) = error("Expected a borrowed original")
        @Synchronized override fun loadReader(handle: Long, deck: Int, reader: NativePcmReader, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean {
            check(identity == generation && decks[deck] == null && reader.open() == 48_000)
            decks[deck] = Deck(identity, reader, positionMs)
            loads += deck to identity
            return true
        }
        @Synchronized override fun control(handle: Long, operation: Int, deck: Int, value: Double, eventNanos: Long): Boolean {
            when (operation) {
                1 -> { decks[deck]!!.playing = true; plays += deck }
                2 -> { pauses += deck; decks[deck]?.playing = false }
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
                11 -> {
                    if (decks[deck]?.id != eventNanos || outputError != 0) return false
                    cutPauses += deck to eventNanos
                    if (refuseCutPause) return false
                    pendingCutPause = deck to eventNanos
                }
            }
            return true
        }
        @Synchronized override fun crossfade(handle: Long, outgoing: Int, outgoingGeneration: Long, incoming: Int, incomingGeneration: Long, milliseconds: Long): Boolean {
            check(decks[outgoing]?.id == outgoingGeneration && decks[incoming]?.id == incomingGeneration)
            if (milliseconds > 0) armed = true
            return true
        }
        override fun reserveNaturalHandoff(handle: Long): Long {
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
            if (!naturalLive || token != naturalToken || decks[out]?.id != og || decks[incoming]?.id != ig || !incomingReady) return false
            naturalArm = token
            return true
        }
        @Synchronized fun crossNatural(buffered: Boolean = false): Boolean {
            // An audio callback can already hold decoded A/B PCM; a Java source
            // read refusal is not evidence that the native frame gate stopped it.
            if (buffered) checkNotNull(decks[0]).apply { check(playing); position = DURATION; eof++; playing = false }
            else eof(0)
            if (!naturalLive || naturalArm == 0L || !incomingReady) return false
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
            val buffer = ByteBuffer.allocate(2)
            check(d.reader.read(position * 48, 1, buffer) == 1 && buffer.getShort(0) == 42.toShort())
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
            if (incomingReady && decks[1] != null && Thread.currentThread().stackTrace.any {
                it.className.startsWith(NativeCallbackOwner::class.java.name + "\$snapshot\$")
            }) sawIncomingReadySnapshot = true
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
            if (cut != null && (!publishNaturalReceipt || countPublishedReceiptPolls)) polls.incrementAndGet()
            val root = JSONObject().put("error", fault).put("sampleRate", 48_000).put("coherent", true)
                .put("naturalEndVersion", 1).put("decks", JSONArray().apply { decks.forEachIndexed { slot, d ->
                    val id = d?.id ?: 0L
                    put(JSONObject().put("identity", id).put("generation", id).put("positionMs", d?.position ?: 0)
                        .put("sourceFrame", (d?.position ?: 0L) * 48.0)
                        .put("durationMs", DURATION).put("sourceRate", 48_000).put("sourceFrames", DURATION * 48)
                        .put("ready", fault == 0 && d != null && (slot == 0 || incomingReady)).put("preparing", false)
                        .put("playing", d?.playing == true).put("rate", 1.0).put("eofCount", d?.eof ?: 0)
                        .put("handoffPaused", acknowledgedCutPause == (slot to id))
                        .put("error", if (slot == 1 && d != null) incomingError else 0)
                        .put("openDecoders", if (d == null) 0 else 1).put("traversalRevision", if (fault == 0) 1 else 0)
                        .put("naturalEndCount", if (fault == 0) d?.eof ?: 0 else 0).put("naturalEndIdentity", if (fault == 0) id else 0)
                        .put("naturalEndGeneration", if (fault == 0) id else 0).put("naturalEndTraversalRevision", if (fault == 0) 1 else 0))
                } })
            if (publishNaturalReceipt) cut?.let { root.put("naturalHandoffToken", it.token)
                .put("naturalHandoffFrom", it.outgoingAssignment).put("naturalHandoffTo", it.incomingAssignment)
                .put("naturalHandoffEndCount", it.endCount).put("naturalHandoffFirstFrame", it.firstOutputFrame) }
            else cut?.let { root.put("naturalHandoffPending", it.token) }
            return root.toString()
        }
        @Synchronized override fun close(handle: Long): Boolean { closeCalls.incrementAndGet(); decks.fill(null); return true }
    }

    private class Fixture(authoredSuccessor: Boolean = true) : AutoCloseable {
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
        val uris = listOf("soundq://track/1/outgoing", "soundq://track/2/incoming", "soundq://track/3/manual")
            .take(if (authoredSuccessor) 2 else 3)
        val items = uris.mapIndexed { i, uri ->
            MediaItem.Builder().setMediaId(UUID(0, i + 1L).toString()).setUri(Uri.parse(uri))
                .setMediaMetadata(MediaMetadata.Builder().setExtras(Bundle().apply {
                    putLong("trackId", i + 1L)
                    if (!authoredSuccessor && i == 1) putString("radioReason", "harmonic_tempo")
                    if (i == 2) putBoolean("manual", true)
                }).build()).build()
        }
        val readers = CopyOnWriteArrayList<Reader>()
        val acquired = CopyOnWriteArrayList<String>()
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
                    while (!graph.phoneAudio.current(graph.session.version()) || graph.phoneAudio.state.value.snapshot == null) delay(10)
                    val rows = graph.phoneAudio.state.value.snapshot!!.files.sortedBy { it.objectId.objectId }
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
                    checkNotNull(grants[uris[i]]).phoneAdmission = admissions[i]
                    val reader = Reader(current).also { readers += it }
                    return NativePlaybackSource.BorrowedOriginal(reader, 0, DURATION, admissions[i].row.canonicalId, current)
                }
            })
            journal = field(player, "journal") as NativeListeningJournal
            ownerThread = field(field(player, "owner"), "thread") as HandlerThread
            player.setMediaItems(if (authoredSuccessor) items else items.take(1))
            player.addCompletionListener { completed += it.mediaId }
            player.onNaturalSuccessorAccepted = { accepted += it }
        }

        // Only the service's Android mounting is omitted. The listener invokes the
        // same prune body over the real masked SimpleBasePlayer and grant map.
        fun installServiceGrantPruning(bindRetirement: Boolean = false, afterPrune: () -> Unit = {}): () -> Unit {
            val service = SoundQLibraryService()
            val continuation = ServiceLibraryContinuation(player, ServiceTransportPlayer(player) { true }, graph, jobs) { _, _ ->
                error("Unexpected library continuation")
            }
            val staged = grants.getValue(uris[1])
            continuation.privateGrantUri = { uris[1].takeIf { accepted.isEmpty() && grants[it] === staged } }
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
        fun drain(stage: String, predicate: () -> Boolean) {
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(4)
            do {
                ownerThread.looper?.let { shadowOf(it).idleFor(Duration.ofMillis(50)) }
                shadowOf(Looper.getMainLooper()).idle()
                if (predicate()) return
                Thread.sleep(5) // real repository IO is not a shadow looper
            } while (System.nanoTime() < deadline)
            fail("$stage; completions=$completed loads=${hardware.loads} binds=${readers.map { it.binds.get() }} stamp=${journal.stamp(1)}")
        }
        override fun close() {
            try {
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
