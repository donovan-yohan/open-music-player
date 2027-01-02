package com.soundq.android.playback.nativeengine

import android.os.Bundle
import android.os.Looper
import androidx.media3.common.*
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import com.google.common.util.concurrent.SettableFuture
import com.soundq.android.AppGraph
import com.soundq.android.data.AccountScope
import com.soundq.android.data.AuthState
import com.soundq.android.data.DiscoveryPreviewInput
import com.soundq.android.data.DiscoveryReadState
import com.soundq.android.data.RemoteReadiness
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.observeAccountState
import com.soundq.android.data.deviceaudio.HistoryKey
import com.soundq.android.data.preferences.EndOfQueue
import com.soundq.android.playback.*
import com.soundq.android.playback.QueuePolicy
import com.soundq.android.playback.system.ServiceTransportPlayer
import com.soundq.android.data.timeline.*
import com.soundq.android.playback.listening.ListeningCompletionPlayer
import kotlinx.coroutines.*
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import kotlin.random.Random

private const val QUEUED_LEAD_MS = 15_000L
private const val UNKNOWN_BYTES_PER_SECOND = 24_000.0
internal const val PREVIEW_STOPPED = "Preview stopped. Tap the song to try again."

internal class DeckReadinessExpired : IllegalStateException("Audio deck did not become ready")

/** Service-owned occurrence queue. Native acknowledgements are the only running position clock. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class NativeCallbackPlayer(
    private val graph: AppGraph,
    private val grants: ConcurrentHashMap<String, MediaGrant>,
    jobs: CoroutineScope,
    calls: NativeCallbackCalls = JniNativeCallbackCalls,
    private val source: NativeCallbackSource = OriginalAwareNativeSource(graph, grants),
    private val random: Random = Random.Default,
    accountObserverDispatcher: MainCoroutineDispatcher = Dispatchers.Main,
) : SimpleBasePlayer(Looper.getMainLooper()), ListeningCompletionPlayer, ServiceTransportPlayer.SessionQueueClear {
    private var clockAppendPublication: Any? = null
    private var items = emptyList<MediaItem>()
        set(value) { field = value; clockAppendPublication = null }
    private var order = emptyList<Int>()
    private var index = 0
    private var position = 0L
    private var playback = Player.STATE_IDLE
    @Volatile private var intent = false
    private var repeat = Player.REPEAT_MODE_OFF
    private var shuffle = false
    private var restoredShuffle: Boolean? = null
    private var queueScope: AccountScope? = null
    private var error: PlaybackException? = null
    private var outputUnavailable = false
    private class OutputRecoveryBatch(val generation: Long, revision: Long, val error: PlaybackException?) {
        var pending = 0 // Main only
        @Volatile var revision = revision // fences JNI admission, not settlement of the retained source
        @Volatile var lastAttempt: NativeOutputRecovery? = null // only this batch's explicit calls
    }
    @Volatile private var outputRecovery: OutputRecoveryBatch? = null
    private var disconnectedPrepare: Long? = null // Main: only a fault seen before this Prepare
    private var arrangement: NativeCallbackArrangement? = null
    private var nativeScheduleRevision = 0L
    private var arrangementGrants = emptyMap<String, MediaGrant>()
    private var arrangementSourceItems = emptyList<MediaItem>()
    private var preparedArrangement: NativeCallbackArrangement? = null
    private var selectedLoaded = false
    private var activeGrant: MediaGrant? = null
    private var activeUri: String? = null
    private var acknowledgedPlaying = false
    private var eofCount = 0L
    private var ordinaryDeck = 0
    @Volatile private var ordinaryIdentity = 0L
    private var ordinaryPlayAlongRevision: String? = null
    private var growingSource: NativePlaybackSource.Growing? = null
    private var playAlongBoundary = 0L
    private var playAlongOverlap = false
    private var retiringSuccessors = 0
    private var cueReserved = false // Main only: excludes successor custody during native submission/receipt
    private var publishedPlayAlongSource: SelectedPlayAlongSource? = null
    var onPlayAlongSourceChanged: (() -> Unit)? = null

    /** The audible deck, not a Library row or an ID reused on subsequent prepares. Main only. */
    fun selectedPlayAlongSource(): SelectedPlayAlongSource? {
        val token = ordinaryPlayAlongRevision ?: return null
        val item = selected() ?: return null
        val grant = activeGrant?.takeIf { it.device == null && !it.localOnly && !it.originalOnly } ?: return null
        if (!selectedLoaded || preview != null || arrangement != null || playAlongOverlap || (durations[item.mediaId] ?: 0) <= 0 ||
            item.localConfiguration?.uri?.toString() != activeUri || !assignmentCurrent() || !graph.session.remoteCurrent(grant.scope)) return null
        return SelectedPlayAlongSource(item.mediaId, grant.track.value, grant.scope.epoch, ordinaryIdentity, playAlongBoundary, token)
    }

    /** Main admission fence, not a second sample of the renderer's last poll.
     * An armed (or arming) successor may cross the boundary in the next block.
     * Take custody before acquisition can arm and retain it through unassign ACK. */
    private fun canSeekPlayAlong(source: SelectedPlayAlongSource): Boolean =
        successor == null && retiringSuccessors == 0 && selectedPlayAlongSource() == source

    private fun publishPlayAlongSource() {
        val published = selectedPlayAlongSource()
        if (published != publishedPlayAlongSource) {
            publishedPlayAlongSource = published
            onPlayAlongSourceChanged?.invoke()
        }
    }
    private var sourceSequence = 0L
    internal class ParkedCursor(initialPosition: Long, val ended: Boolean) {
        var position: Long = initialPosition
            private set
        fun acknowledgePause(cursor: Long) { position = cursor }
    }
    internal class ParkedQueue(val items: List<MediaItem>, val index: Int, internal val cursor: ParkedCursor, val radioSkip: Boolean) {
        val position get() = cursor.position
    }
    private class Preview(val input: DiscoveryPreviewInput, val scope: AccountScope,
        var queue: ParkedQueue, var order: List<Int>, val durations: Map<String, Long>,
        var firstPlayCurrent: (() -> Boolean)?)
    private class PreviewPreparation(val input: DiscoveryPreviewInput, val scope: AccountScope, val automaticTail: Boolean) {
        val drained = CompletableDeferred<Boolean>()
    }
    private var previewPreparation: PreviewPreparation? = null
    private var previewStartFence: Deferred<Boolean>? = null
    @Volatile private var preview: Preview? = null
    internal var onCatalogEnd: ((String) -> Boolean)? = null
    internal var onNaturalQueueEnd: ((MediaGrant, Deferred<Boolean>?, () -> Boolean) -> Unit)? = null
    internal var awaitingCatalog = false
        private set
    // Once the ordinary queue is live, only its retained selection owns the
    // late Pause and first explicit reload (including zero), never old rows.
    @Volatile private var restoredPark: ParkedCursor? = null
    internal val parkedQueue get() = preview?.queue
    @Volatile internal var previewQueueTransient = false
        private set

    /** Captured on Main, checked during paging and staging. Only the immediate return
     * to this park counts, never another preview or a replacement using the same rows. */
    internal fun captureParkedReturn(): (() -> Boolean)? {
        val cursor = parkedQueue?.cursor ?: return null
        val restoredEpoch = epoch + 1
        return { epoch == restoredEpoch && restoredPark === cursor && previewQueueTransient }
    }
    internal val queueShuffleEnabled get() = shuffle

    internal class PreviewHandoffUnavailable : IllegalStateException()

    /** Called on Main. Native loads a paused spare deck; old audio remains selected and playing. */
    internal suspend fun prepareDiscoveryPreview(item: MediaItem, input: DiscoveryPreviewInput, scope: AccountScope,
        beforeCommit: (suspend (() -> Boolean) -> Boolean)? = null, firstPlayCurrent: (() -> Boolean)? = null,
        radioSkip: Boolean = false, automaticTail: Boolean = false, current: () -> Boolean): Boolean {
        while (true) {
            if (!current() || released || arrangement != null) return false
            val previous = previewPreparation ?: break
            previous.input.cancel()
            if (!previous.drained.await()) return false
        }
        val request = PreviewPreparation(input, scope, automaticTail)
        previewPreparation = request
        // Catalog audio loads on a separate deck. Keep the Library standby through a failed open.
        if (input.expected == null || successor?.natural?.destination != NaturalDestination.HiddenRecommendation)
            cancelNaturalSuccessor()
        val deck = if (ordinaryDeck == 2) 3 else 2
        val generation = maxOf(epoch, sourceSequence) + 2
        sourceSequence = generation
        var committed = false
        var borrowed = false
        var opening: Deferred<ServerAudioTransfer>? = null
        fun valid() = !released && previewPreparation === request && !input.canceled && current() && graph.session.previewOwnerCurrent(scope)
        // Only thread-safe fields reach the owner. UI eligibility is checked on Main at each suspension.
        fun nativeCurrent() = graph.session.previewOwnerCurrent(scope) && !released && !input.canceled
        try {
            tail?.join() // a previous accepted preview may still be retiring its old deck
            if (!valid() || !ordinaryRetirementDrained) return false
            if (!owner.recoverOutput(::nativeCurrent) || !valid()) return false
            // Not a child of this request: a blocked open must stay reachable by cancel.
            val open = lifetime.async(Dispatchers.IO) { openPreviewTransfer(input, graph.directory) }
            opening = open
            while (!open.isCompleted) { if (!valid()) return false; delay(20) }
            val source = open.await()
            // Only catalog streams require the whole entity. The existing anonymous spool publishes
            // its receipt after exact HTTP EOF; a full spool makes the native decoder seal on open.
            if (input.expected != null) {
                while (source.contentSha256 == null && !source.failed && valid()) delay(20)
                if (source.contentSha256 == null || source.failed) return false
            }
            if (!valid()) return false
            borrowed = true
            if (!withContext(NonCancellable) { owner.loadPreview(deck, source, generation, ::nativeCurrent) }) return false
            val ready = awaitDeckReady(deck, generation, ::valid, ::nativeCurrent, source)
            if (input.expected != null && (ready.sourceFrames != input.frames || ready.sourceRate.toLong() != input.sampleRate)) return false
            if (beforeCommit != null && (!beforeCommit(::valid) || !valid())) return false
            if (!owner.controlDeck(deck, 7, volume.toDouble(), ::nativeCurrent) || !valid()) return false
            if (revokeNaturalSuccessor()) {
                // The renderer already started B. Keep the sealed preview paused while the
                // ordinary observer qualifies the receipt and publishes B as the park target.
                val cut = checkNotNull(successor)
                val revision = transportRevision
                fun stillRequested() = valid() && revision == transportRevision && naturalCommands == null
                val settled = withTimeoutOrNull(2_000) {
                    while (successor === cut && stillRequested()) delay(10)
                    true
                }
                if (!stillRequested()) throw CancellationException("Preview superseded during handoff")
                if (settled != true || retainedSuccessor !== cut || cut.natural?.published != true ||
                    pendingNaturalProjection != null || ordinaryIdentity != cut.identity || activeGrant !== cut.grant ||
                    selected()?.mediaId != cut.item.mediaId || !assignmentCurrent()) throw PreviewHandoffUnavailable()
            }
            val previous = preview
            val parked = previous?.queue ?: ParkedQueue(items, index,
                restoredPark ?: ParkedCursor(position, ended = playback == Player.STATE_ENDED), radioSkip)
            val next = Preview(input, scope, parked, previous?.order ?: order, previous?.durations ?: durations.toMap(), firstPlayCurrent)
            previewPreparation = null
            retireSelection(forPreview = true, park = parked.cursor.takeIf { previous == null })
            previewQueueTransient = true
            preview = next
            items = listOf(item); index = 0; position = 0; order = listOf(0)
            durations.clear(); durations[item.mediaId] = input.durationMs; error = null; outputUnavailable = false
            growingSource = source
            epoch = maxOf(epoch, generation); ordinaryDeck = deck; ordinaryIdentity = generation; eofCount = ready.eofCount
            selectedLoaded = true; intent = false; playback = Player.STATE_READY
            committed = true
            val publication = transportRevision
            invalidateState()
            // A listener can synchronously Stop or replace this preview. Never let the
            // original caller issue Play against the restored queue or the new selection.
            if (released || preview !== next) return false
            if (firstPlayCurrent != null && (publication != transportRevision || !firstPlayCurrent())) {
                if (!intent) finishDiscoveryPreview(keepPending = true)
                return false
            }
            return true
        } catch (e: PreviewHandoffUnavailable) { throw e }
        catch (_: DeckReadinessExpired) {
            if (valid()) throw SafeFailure(SafeFailure.Reason.Network)
            return false
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            if (valid()) throw SafeFailure(input.failure ?: SafeFailure.Reason.InvalidResponse)
            return false
        } finally {
            if (!committed) input.cancel()
            withContext(NonCancellable) {
                val drained = committed || if (borrowed) owner.unloadDeck(deck)
                    else opening?.let { runCatching { it.await() }.getOrNull() }?.let { owner.releaseUnborrowed(it) } != false
                // Failed drain stays latched and refuses successors. Owner retains JNI custody.
                if ((committed || drained) && previewPreparation === request) previewPreparation = null
                request.drained.complete(drained)
            }
        }
    }

    /** Main only. Next can request a fresh grant, never synthesize a renderer receipt. */
    internal fun contextSkipGrant(occurrence: String): MediaGrant? {
        if (captureNaturalSuccessorOwner(contextRadio = true)?.occurrence != occurrence) return null
        return activeGrant
    }

    internal fun beginContextSkip(occurrence: String, grant: MediaGrant): (() -> Boolean)? {
        if (contextSkipGrant(occurrence) !== grant || revokeNaturalSuccessor()) return null
        // Revoking a silent cut increments successorRevision. Capture after revocation,
        // then let the usual prepare path join that decoder's exact drain.
        val transport = transportRevision
        val queue = successorRevision
        val seek = explicitSeek
        val outgoing = selected()
        return {
            !released && intent && transport == transportRevision && queue == successorRevision &&
                seek == explicitSeek && selected() === outgoing && activeGrant === grant && assignmentCurrent() &&
                repeat == Player.REPEAT_MODE_OFF && immediateSuccessor() == null &&
                (playback == Player.STATE_READY || playback == Player.STATE_ENDED)
        }
    }

    /** An automatic stream parks at the traversal tail. Only new manual rows can
     * follow it, even if Shuffle left already-heard rows after its physical index. */
    internal fun enqueueDuringRadio(occurrence: String, item: MediaItem) {
        val installed = checkNotNull(preview)
        check(!released && selected()?.mediaId == occurrence && assignmentCurrent())
        val parked = installed.queue
        check(installed.input.expected != null && (parked.cursor.ended || parked.radioSkip))
        val extras = requireNotNull(item.mediaMetadata.extras)
        require(extras.getBoolean("manual") && !extras.getBoolean("localOnly") && item.localConfiguration?.uri?.scheme == "soundq")
        val next = parked.index + 1
        val future = installed.order.drop(installed.order.indexOf(parked.index) + 1)
        val playNext = extras.getBoolean("playNext")
        val at = if (playNext) next else next + future.size
        val rows = parked.items.toMutableList().apply { add(at, item) }
        validate(rows)
        installed.order = NativeCallbackTraversal.insert(installed.order, at, 1, parked.index,
            manual = true, continuation = false, oldManual = future.toSet(), shuffled = shuffle, prioritizePlayNext = playNext)
        installed.queue = ParkedQueue(rows, parked.index, parked.cursor, parked.radioSkip)
    }

    /** Match playParkedNext's traversal, not the physical rows after a shuffled selection. */
    internal fun parkedRequests(): List<MediaItem> {
        val installed = preview ?: return emptyList()
        val parked = installed.queue
        val at = installed.order.indexOf(parked.index)
        if (at < 0) return emptyList()
        return installed.order.drop(at + 1).map(parked.items::get)
            .takeWhile { it.mediaMetadata.extras?.getBoolean("manual") == true }
    }

    internal fun hasParkedNext() = preview?.let { it.order.lastOrNull() != it.queue.index } == true

    internal fun playParkedNext(occurrence: String): Boolean {
        val installed = preview ?: return false
        if (released || !intent || selected()?.mediaId != occurrence || !assignmentCurrent()) return false
        val at = NativeCallbackTraversal.next(installed.order, installed.queue.index, Player.REPEAT_MODE_OFF, true) ?: return false
        if (installed.queue.items[at].mediaMetadata.extras?.getBoolean("manual") != true) return false
        finishDiscoveryPreview(publish = false)
        restoredPark = null
        previewQueueTransient = false
        index = at
        position = 0
        intent = true
        applyPrepare(null, allowSavedResume = false, naturalAdvance = true)
        invalidateState()
        return true
    }

    /** Keep the outgoing queue or its temporary radio song until the spare decoder confirms this source. */
    internal suspend fun continueContextRadio(item: MediaItem, from: String?, wire: () -> Boolean, current: () -> Boolean): Boolean {
        // A changed Radio source can leave the former automatic spare inside
        // authorization or native unload. Contention is not a failed rank.
        previewPreparation?.let { previous ->
            if (!previous.automaticTail || !previous.drained.await() || previewPreparation != null)
                throw PreviewHandoffUnavailable()
        }
        if (released || !intent || repeat != Player.REPEAT_MODE_OFF || naturalCommands != null ||
            arrangement != null || cueReserved || !current()) return false
        val parked = preview
        if (parked == null) {
            if (immediateSuccessor() != null) return false
            if (from == null) {
                if (playback != Player.STATE_ENDED) return false
            } else if (selected()?.mediaId != from || !assignmentCurrent() ||
                playback != Player.STATE_READY && playback != Player.STATE_ENDED) return false
        } else if (from == null || selected()?.mediaId != from || parked.input.expected == null ||
            !parked.queue.cursor.ended && !parked.queue.radioSkip) return false
        val previous = parked?.queue?.items ?: items
        val next = previous + item
        validate(next)
        val uri = item.localConfiguration!!.uri.toString()
        val grant = grants[uri] ?: return false
        val generation = epoch
        val transport = transportRevision
        val job = currentCoroutineContext().job
        val deck = if (ordinaryDeck == 0) 1 else 0
        val identity = maxOf(epoch, sourceSequence) + 2
        sourceSequence = identity
        fun permitted() = !released && job.isActive && generation == epoch && transport == transportRevision &&
            intent && wire() && grants[uri] === grant && grant.current(graph)
        fun assigned() = !released && epoch == generation + 1 && ordinaryIdentity == identity &&
            grants[uri] === grant && grant.current(graph)
        fun valid() = permitted() && current() && preview === parked && previewPreparation == null &&
            successor == null && naturalCommands == null && repeat == Player.REPEAT_MODE_OFF && !cueReserved
        var file: NativePlaybackSource? = null
        var borrowed = false
        var committed = false
        val drain = CompletableDeferred<Unit>()
        preparing.incrementAndGet()
        try {
            tail?.join()
            if (!valid() || !ordinaryRetirementDrained || retiringSuccessors != 0) return false
            tail = drain
            source.receive(item, false, { permitted() || assigned() }) { file = it }
            if (!valid()) return false
            val acquired = requireNotNull(file)
            val speed = loadSpeed(item)
            borrowed = true
            if (!withContext(NonCancellable) { owner.loadDeck(deck, acquired, identity, identity, 0L, ::permitted, speed) }) return false
            val ready = awaitDeckReady(deck, identity, ::valid, ::permitted, acquired)
            if (!owner.controlDeck(deck, 7, volume.toDouble(), ::permitted) || !valid()) return false
            if (parked != null) finishDiscoveryPreview(publish = false)
            else retireSelection(natural = from == null, keepSpare = true)
            restoredPark = null
            previewQueueTransient = false
            items = next
            order = order + next.lastIndex
            index = next.lastIndex
            position = 0
            playback = Player.STATE_READY
            error = null
            ordinaryDeck = deck
            ordinaryIdentity = identity
            ordinaryPlayAlongRevision = (acquired as? NativePlaybackSource.OwnedTemporary)?.playAlongRevision
            activeGrant = grant
            activeUri = uri
            eofCount = ready.eofCount
            selectedLoaded = true
            intent = true
            committed = true
            val retirement = tail
            val revision = transportRevision
            tail = lifetime.launch {
                retirement?.join()
                if (!assigned()) return@launch
                try { journal.bind(item, grant, acquired, ready, deck, ::assigned) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) {
                    if (acquired is NativePlaybackSource.BorrowedOriginal && assigned()) {
                        fail("Audio source could not be prepared. Check Local audio access or choose the file again.")
                        return@launch
                    }
                }
                if (assigned() && transportRevision == revision) dispatchIntent(firstOrdinaryPlay = wire)
            }
            invalidateState()
            return true
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { return committed }
        finally {
            try {
                if (!committed) withContext(NonCancellable) {
                    if (borrowed) {
                        if (!owner.unloadDeck(deck)) throw PreviewHandoffUnavailable()
                    } else file?.let { owner.releaseUnborrowed(it) }
                }
            } finally {
                preparing.decrementAndGet()
                drain.complete(Unit)
            }
        }
    }

    internal fun releaseCatalog(occurrence: String) {
        if (preview?.input?.expected != null && selected()?.mediaId == occurrence)
            finishDiscoveryPreview(keepPending = true)
    }

    private fun finishDiscoveryPreview(failure: String? = null, restore: Boolean = true, keepPending: Boolean = false,
        publish: Boolean = true) {
        val installed = preview ?: return
        retireSelection(keepPending = keepPending)
        preview = null
        restoredPark = installed.queue.cursor.takeIf { restore }
        items = if (restore) installed.queue.items else emptyList()
        index = if (restore) installed.queue.index else 0
        position = if (restore) installed.queue.position else 0
        order = if (restore) installed.order else emptyList()
        durations.clear(); if (restore) durations.putAll(installed.durations)
        if (!restore) queueScope = null
        intent = false; playback = Player.STATE_IDLE
        error = failure?.let { PlaybackException(it, null, PlaybackException.ERROR_CODE_IO_UNSPECIFIED) }
        if (publish) invalidateState()
    }
    /** Main-only capture before recommendation IO. Playback and topology ABA are distinct. */
    internal data class NaturalSuccessorOwner(
        val occurrence: String, val assignment: Long, val transport: Long, val seek: Long, val queue: Long, val eof: Long,
    )
    internal data class NaturalSuccessorReady(val item: MediaItem, val deck: Int, val assignment: Long)
    internal data class AcceptedNaturalSuccessor(val outgoing: MediaItem, val incoming: MediaItem, val receipt: NativeNaturalHandoffReceipt)
    internal var onNaturalSuccessorAccepted: ((AcceptedNaturalSuccessor) -> Unit)? = null
    private enum class NaturalDestination { HiddenRecommendation, Queued }
    private class NaturalPreparation(val owner: NaturalSuccessorOwner, val destination: NaturalDestination,
        val admissionCurrent: () -> Boolean) {
        var unavailable: CompletableDeferred<Boolean>? = null
        var ready: NaturalSuccessorReady? = null // Main only; evidence, not permission to Play
        var mayReserve = true
        @Volatile var handoff: NativeCallbackOwner.NaturalHandoff? = null
        val token get() = handoff?.token ?: 0L
        var source: NativePlaybackSource? = null
        @Volatile var committed = false // The exact decoder may outlive the recommendation intent.
        var clockAppendTicket: Any? = null // Main only, issued to an admitted ordinary clock seek.
        var published = false // Main only; a removed standby is not publication.
    }

    private class Successor(val item: MediaItem, val grant: MediaGrant, val uri: String,
        val deck: Int, val identity: Long, val outgoing: MediaItem, val outgoingGrant: MediaGrant,
        val outgoingUri: String, val outgoingDeck: Int, val outgoingIdentity: Long, val outgoingEof: Long,
        val speed: Double = 1.0, val natural: NaturalPreparation? = null) {
        var canArm = false
        var preparedTraversal = 0L
        var bindingFollowsSource = false
        var armed = false
        var arming = false
        var completed = false
        var playAlongRevision: String? = null
    }
    // A committed pair can outlive both the speculative Media3 timeline and
    // the foreground assignment. Keep only this exact pair through canonical
    // admission and the existing outgoing/incoming decoder retirement paths.
    private class AcceptedNaturalGrants(val candidate: Successor) {
        var outgoingDraining = true
        var incomingDraining = true
        var discardedIncoming = false
    }
    private var acceptedNaturalGrants: AcceptedNaturalGrants? = null
    internal var onNaturalGrantRetired: ((String, MediaGrant) -> Unit)? = null

    internal fun retainsNaturalSourceGrant(uri: String, grant: MediaGrant): Boolean {
        retiringUnprojectedCut?.let {
            if (uri == it.uri && grant === it.grant && grants[uri] === grant)
                return graph.session.radioRealmReadiness(grant.scope) != RemoteReadiness.Retired
        }
        if (grants[uri] !== grant) return false
        val staged = successor?.takeIf { !released && it.natural != null }
        if (staged != null && (uri == staged.outgoingUri && grant === staged.outgoingGrant || uri == staged.uri && grant === staged.grant) &&
            grants[staged.outgoingUri] === staged.outgoingGrant && grants[staged.uri] === staged.grant)
            return graph.session.radioRealmReadiness(grant.scope) != RemoteReadiness.Retired
        val accepted = acceptedNaturalGrants ?: return false
        val c = accepted.candidate
        val required = when {
            uri == c.outgoingUri && grant === c.outgoingGrant -> accepted.outgoingDraining || (!released && hasNaturalRow(c.outgoing, uri))
            uri == c.uri && grant === c.grant -> accepted.incomingDraining || (!released && hasNaturalRow(c.item, uri))
            else -> false
        }
        // A same-realm secure save may withhold a bearer without ending custody.
        // Retention alone cannot admit playback or publish a receipt.
        return required && graph.session.radioRealmReadiness(grant.scope) != RemoteReadiness.Retired
    }

    private fun hasNaturalRow(item: MediaItem, uri: String): Boolean = items.any {
        it.mediaId == item.mediaId && it.localConfiguration?.uri?.toString() == uri
    }

    private fun settleNaturalGrantRetirement(record: AcceptedNaturalGrants, outgoing: Boolean) {
        if (acceptedNaturalGrants !== record) return
        val owed = if (outgoing) record.outgoingDraining else record.incomingDraining
        if (!owed) return // A later full unload/close must not duplicate a per-deck receipt.
        if (outgoing) record.outgoingDraining = false else record.incomingDraining = false
        val c = record.candidate
        if (!record.outgoingDraining && !record.incomingDraining &&
            (released || !hasNaturalRow(c.outgoing, c.outgoingUri) && !hasNaturalRow(c.item, c.uri))) {
            acceptedNaturalGrants = null
        }
        if (!outgoing && record.discardedIncoming) grants.remove(c.uri, c.grant)
        val grant = if (outgoing) c.outgoingGrant else c.grant
        // Actual realm teardown owns its grant map. Only report to a still-current realm.
        if (graph.session.radioRealmReadiness(grant.scope) != RemoteReadiness.Retired) {
            onNaturalGrantRetired?.invoke(if (outgoing) c.outgoingUri else c.uri, grant)
        }
    }

    private fun settleNaturalGrantSlot(record: AcceptedNaturalGrants?, deck: Int) {
        if (record == null) return
        when (deck) {
            record.candidate.outgoingDeck -> settleNaturalGrantRetirement(record, outgoing = true)
            record.candidate.deck -> settleNaturalGrantRetirement(record, outgoing = false)
        }
    }

    private fun settleNaturalGrantPair(record: AcceptedNaturalGrants?) {
        if (record == null) return
        settleNaturalGrantRetirement(record, outgoing = true)
        settleNaturalGrantRetirement(record, outgoing = false)
    }

    @Volatile private var successor: Successor? = null
    @Volatile private var retainedSuccessor: Successor? = null
    private var successorJob: Job? = null
    @Volatile private var successorRevision = 0L
    private var successorAttempt: String? = null
    private enum class NaturalCommand(val readsTopology: Boolean = false, val writesTopology: Boolean = false,
        val startsPlayback: Boolean? = null) {
        Set(writesTopology = true), Edit(readsTopology = true, writesTopology = true),
        Prepare(readsTopology = true), Seek(readsTopology = true), Play(readsTopology = true, startsPlayback = true),
        Pause(startsPlayback = false), Stop(startsPlayback = false), Mode,
    }
    private class NaturalTopology { var accepted = false }
    private class NaturalTransport(val startsPlayback: Boolean)
    private class NaturalCommands(val preparation: NaturalPreparation, val accountVersion: Long, @Volatile var generation: Long) {
        var tail: Job? = null
        var unsettledTopology: NaturalTopology? = null
        var receiptUnavailable = false
        val pendingStops = mutableSetOf<SettableFuture<Any?>>()
        var cutPause: Deferred<Boolean>? = null
        var unprojectedDrain: Job? = null
        @Volatile var transport: NaturalTransport? = null
    }
    @Volatile private var naturalCommands: NaturalCommands? = null
    private fun successorCurrent(c: Successor): Boolean {
        if (successor !== c || grants[c.uri] !== c.grant || grants[c.outgoingUri] !== c.outgoingGrant) return false
        val natural = c.natural ?: return currentScope() && c.grant.current(graph) && c.outgoingGrant.current(graph)
        val reservation = natural.handoff
        val realmCurrent = if (reservation == null) graph.session.remoteCurrent(c.grant.scope)
            else graph.session.radioFrameReadiness(c.grant.scope, reservation) != RemoteReadiness.Retired
        return realmCurrent && natural.owner.transport == transportRevision && natural.admissionCurrent()
    }

    private fun naturalIncumbentCurrent(c: Successor) = selectedLoaded && ordinaryDeck == c.outgoingDeck &&
        ordinaryIdentity == c.outgoingIdentity && selected()?.mediaId == c.outgoing.mediaId &&
        activeGrant === c.outgoingGrant && activeUri == c.outgoingUri && arrangement == null && preview == null

    private fun naturalAssignmentCurrent(c: Successor) = naturalIncumbentCurrent(c) &&
        grants[c.outgoingUri] === c.outgoingGrant && grants[c.uri] === c.grant


    internal fun captureNaturalSuccessorOwner(contextRadio: Boolean = false): NaturalSuccessorOwner? {
        val outgoing = selected() ?: return null
        val grant = activeGrant ?: return null
        // An ordinary Library grant may be playing its linked original. It can still
        // own a native handoff, but cannot authorize a mixed-source Radio request.
        if (contextRadio && grant.phoneAdmission != null) return null
        // The single radio attempt includes preparation, which joins the operation tail. A promoted
        // song can still be binding its history after the previous decoder has drained.
        if (successor == null && tail?.isCompleted == false) return null
        if (released || retiringSuccessors != 0 || arrangement != null || preview != null || previewPreparation != null || previewQueueTransient ||
            !selectedLoaded || playback != Player.STATE_READY || !intent || !acknowledgedPlaying || seekAwaitingObservation() || cueReserved || naturalCommands != null ||
            repeat != Player.REPEAT_MODE_OFF || NativeCallbackTraversal.next(activeOrder(), index, repeat, true) != null ||
            grant.device != null || grant.localOnly || grant.originalOnly ||
            outgoing.mediaMetadata.extras?.getString("soundqJam") != null ||
            !assignmentCurrent() || !graph.session.remoteCurrent(grant.scope) ||
            !QueuePolicy.acceptsAppend(items.size, 1)) return null
        return NaturalSuccessorOwner(outgoing.mediaId, ordinaryIdentity, transportRevision, explicitSeek, successorRevision, eofCount)
    }

    /** Uses the service-issued full-source grant, never a caller URL or preview.
     * [admissionCurrent] must be nonblocking/thread-safe and fence the captured mode/deadline.
     * The spare stays hidden until an exact renderer-owned natural handoff. */
    internal fun stageNaturalSuccessor(capture: NaturalSuccessorOwner, item: MediaItem,
        unavailable: CompletableDeferred<Boolean>? = null, admissionCurrent: () -> Boolean): Boolean {
        if (capture != captureNaturalSuccessorOwner() || successor != null || successorJob != null || !admissionCurrent()) return false
        val uri = item.localConfiguration?.uri?.takeIf { it.scheme == "soundq" }?.toString() ?: return false
        val grant = grants[uri] ?: return false
        val outgoing = activeGrant ?: return false
        val metadata = item.mediaMetadata.extras ?: return false
        if (grant.device != null || grant.localOnly || grant.originalOnly || !grant.current(graph) ||
            grant.scope.epoch != outgoing.scope.epoch || grant.scope.accountId != outgoing.scope.accountId ||
            grant.track == outgoing.track || metadata.getLong("trackId") != grant.track.value ||
            metadata.getBoolean("localOnly") || metadata.getString("originalImportOperation") != null || item.mediaId.isBlank() ||
            items.any { it.mediaId == item.mediaId || it.localConfiguration?.uri?.toString() == uri }) return false
        val preparation = NaturalPreparation(capture, NaturalDestination.HiddenRecommendation, admissionCurrent)
        preparation.unavailable = unavailable
        return startSuccessor(item, grant, uri, preparation)
    }

    internal fun preparedNaturalSuccessor(capture: NaturalSuccessorOwner): NaturalSuccessorReady? {
        val candidate = successor ?: return null
        val preparation = candidate.natural ?: return null
        return preparation.ready?.takeIf { preparation.owner == capture && capture == captureNaturalSuccessorOwner() && successorCurrent(candidate) }
    }

    /** Name only this hidden preparation, never another append of the same occurrence. */
    internal fun captureClockAppend(): Any? {
        val p = successor?.natural?.takeIf { it.destination == NaturalDestination.HiddenRecommendation } ?: return null
        return p.clockAppendTicket ?: Any().also { p.clockAppendTicket = it }
    }

    /** Called by the service playlist listener. An optimistic/masked edit is not the
     * authoritative appended list. Any subsequent row write invalidates the ticket. */
    internal fun takeClockAppendPublication(): Any? {
        val ticket = clockAppendPublication ?: return null
        clockAppendPublication = null
        return ticket.takeIf { mediaItemCount == items.size && items.indices.all { getMediaItemAt(it) === items[it] } }
    }

    private fun cancelNaturalSuccessor() {
        val preparation = successor?.natural ?: return
        cancelSuccessor(preserveAttempt = preparation.destination == NaturalDestination.Queued)
    }

    private fun naturalCommitWon(natural: NaturalPreparation): Boolean =
        natural.committed || (natural.handoff?.revokeExact() == true).also { if (it) natural.committed = true }

    private fun finishNaturalAdmission(natural: NaturalPreparation) {
        naturalCommitWon(natural)
        natural.handoff?.takeUnless { pendingNaturalProjection?.reservation === it }
            ?.let(graph.session::unregisterRadioFrame)
    }

    /** Service command/preference admission calls this *before* advancing its
     * own intent stamp. No lock, coroutine dispatch or queued cancel can win
     * this race for it. True means native frame-zero commitment already won. */
    internal fun revokeNaturalSuccessor(): Boolean {
        val natural = successor?.natural ?: return false
        if (naturalCommitWon(natural)) return true
        cancelNaturalSuccessor()
        return false
    }

    /** Preference admission may run off Main. Withdraw only the lock-free exact
     * frame gate; normal observation owns all Player state and decoder drain. */
    private val withdrawQueuedNaturalFrame: () -> Unit = {
        successor?.natural?.takeIf { it.destination == NaturalDestination.Queued }?.handoff?.revokeExact()
    }

    internal fun withdrawRecommendationFrame() {
        successor?.natural?.takeIf { it.destination == NaturalDestination.HiddenRecommendation }?.handoff?.revokeExact()
    }

    init {
        graph.listeningPreferences.beforeQueuedFrameChange = withdrawQueuedNaturalFrame
        graph.crossfadePreferences.beforeChange = withdrawQueuedNaturalFrame
    }

    private fun ownsNaturalCommands(batch: NaturalCommands): Boolean =
        !released && naturalCommands === batch && batch.generation == epoch && graph.session.version() == batch.accountVersion

    // Only the private effect crossing its own epoch boundary can carry replay
    // forward. A public call from a listener is a new admission, not that effect.
    private fun advanceSelectionEpoch(next: Long, replay: NaturalCommands?) {
        if (replay != null) check(ownsNaturalCommands(replay))
        epoch = next
        if (replay != null) replay.generation = next
    }

    /** Silence an already committed assignment even if its public row cannot yet be read.
     * This runs ahead of topology replay, but cannot stop a replacement occupying the slot. */
    private suspend fun pauseCommittedCut(batch: NaturalCommands): Boolean {
        if (!ownsNaturalCommands(batch)) return false
        val c = successor?.takeIf { it.natural === batch.preparation } ?: return false
        // The retirement observer may detach B while this exact Pause is in flight.
        // Its drain can join the same acknowledgement instead of sending a second Pause.
        val pause = batch.cutPause ?: lifetime.async(start = CoroutineStart.LAZY) { pauseNaturalDeck(c) }
            .also { batch.cutPause = it }
        val quiet = pause.await()
        // The FIFO keeps later Play effects behind this job. A newer *request* can
        // refuse or time out; it cannot undo an acknowledged Pause on this assignment.
        if (!ownsNaturalCommands(batch) || successor !== c) return false
        if (intent) journal.transportIntent(false)
        intent = false; acknowledgedPlaying = false
        if (!quiet) {
            // The reserved reader is still ours. Revoke publication and serialize its drain;
            // an unqualified Pause on the public (outgoing) row would not stop this slot.
            endUnprojectedCut(c, batch.preparation, null)
            invalidateState()
        }
        return quiet
    }

    /** Serialize command admission behind the exact cut, not Media3's optimistic
     * timeline. A dependent command captures the unsettled topology it was
     * admitted against; a later deliberate retry does not inherit that debt. */
    private fun admitNaturalCommand(command: NaturalCommand, action: (NaturalCommands?) -> ListenableFuture<*>): ListenableFuture<*> {
        val batch = naturalCommands?.takeIf(::ownsNaturalCommands) ?: run {
            val preparation = successor?.natural?.takeIf(::naturalCommitWon) ?: return action(null)
            NaturalCommands(preparation, graph.session.version(), epoch).also { naturalCommands = it }
        }
        // A fresh explicit selection after detachment is not dependent on B's receipt.
        // Its successful Set advances the selection epoch and supersedes the old Stop.
        if (batch.unprojectedDrain != null && command == NaturalCommand.Set) return action(null)
        val stopping = command == NaturalCommand.Stop
        val predecessor = batch.tail
        val dependency = batch.unsettledTopology.takeIf { command.readsTopology }
        val topology = if (command.writesTopology) NaturalTopology().also { batch.unsettledTopology = it } else null
        val transport = command.startsPlayback?.let { NaturalTransport(it).also { batch.transport = it } }
        val result = SettableFuture.create<Any?>()
        if (stopping) batch.pendingStops += result
        fun settleTopology(accepted: Boolean) {
            if (topology == null) return
            topology.accepted = accepted
            // Clear before completing the public future: completion can admit a fresh retry.
            if (batch.unsettledTopology === topology) batch.unsettledTopology = null
        }
        val job = lifetime.launch(start = CoroutineStart.LAZY) {
            try {
                // Neither a delayed Set nor held row publication owns safety silence.
                val cutPaused = (command == NaturalCommand.Pause || stopping) && pauseCommittedCut(batch)
                predecessor?.join()
                if (!batch.receiptUnavailable && !batch.preparation.published && ownsNaturalCommands(batch)) {
                    val timedOut = withTimeoutOrNull(2_000) {
                        while (successor?.natural === batch.preparation && ownsNaturalCommands(batch)) {
                            val sample = owner.snapshot { !released }
                            if (!ownsNaturalCommands(batch)) break
                            observe(sample)
                            if (successor?.natural === batch.preparation) delay(10)
                        }
                        true
                    } == null
                    if (!batch.preparation.published && !batch.receiptUnavailable && ownsNaturalCommands(batch)) {
                        // Refuse this batch's timeline effects, not its exact safety silence.
                        // An earlier edit may be the first waiter to hit the deadline.
                        if (timedOut) batch.receiptUnavailable = true
                        else { naturalCommands = null; result.cancel(false); return@launch }
                    }
                }
                if (!ownsNaturalCommands(batch) || result.isCancelled || dependency?.accepted == false) {
                    settleTopology(false)
                    result.cancel(false)
                    return@launch
                }
                if (batch.receiptUnavailable) {
                    if (!stopping) {
                        if (cutPaused) result.set(null)
                        else result.setException(IllegalStateException("Committed successor receipt is unavailable"))
                        return@launch
                    }
                    // Stop does not require a public B row. Detach only its exact
                    // unpublished cut, then run the normal full Stop retirement.
                    successor?.takeIf { it.natural === batch.preparation }?.let {
                        endUnprojectedCut(it, batch.preparation, null)
                    }
                    batch.unprojectedDrain?.join()
                    if (!ownsNaturalCommands(batch) || result.isCancelled) {
                        result.cancel(false)
                        return@launch
                    }
                }
                if (command == NaturalCommand.Play && batch.transport !== transport) {
                    result.set(null) // Superseded intent is settled, but never sent to native.
                    return@launch
                }
                // Private handlers synchronously admit their effect (native readiness is separate).
                // Never accept topology from an exception or a still-pending effect future.
                val applied = Futures.getDone(action(batch))
                val owned = ownsNaturalCommands(batch)
                settleTopology(owned)
                if (owned) result.set(applied) else result.cancel(false)
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                settleTopology(false)
                result.setException(e)
            } finally {
                if (stopping) batch.pendingStops -= result
                if (topology != null && batch.unsettledTopology === topology) settleTopology(false)
                if (naturalCommands === batch && batch.tail === coroutineContext[Job]) naturalCommands = null
            }
        }
        job.invokeOnCompletion { if (!result.isDone && it != null) result.cancel(false) }
        batch.tail = job
        job.start()
        return result
    }

    /** Explicit edits permit retry; a failed optional source stays latched across polls. */
    private fun cancelSuccessor(preserveAttempt: Boolean = false,natural:Boolean=false) {
        val c = successor
        // Publish the exact kept deck to the reader before revoking pair authority.
        // This also covers an edit after the overlap already selected the incoming deck.
        val kept = c?.takeIf { ordinaryDeck == it.deck && ordinaryIdentity == it.identity }
        if (kept != null) retainedSuccessor = kept
        c?.natural?.let(::finishNaturalAdmission)
        if (kept?.natural?.published == true) acceptedNaturalGrants = AcceptedNaturalGrants(kept)
        val radioGrants = acceptedNaturalGrants
        val keepBinding = kept?.bindingFollowsSource == true
        val preparation = successorJob
        successorRevision++
        if (c != null && !keepBinding) preparation?.cancel()
        if (!preserveAttempt) successorAttempt = null
        successor = null
        if (c?.natural?.destination == NaturalDestination.HiddenRecommendation && kept == null) grants.remove(c.uri, c.grant)
        if (c != null) {
            val keepDeck = ordinaryDeck; val keepIdentity = ordinaryIdentity
            val otherDeck = if (keepDeck == c.deck) c.outgoingDeck else c.deck
            val otherIdentity = if (keepDeck == c.deck) c.outgoingIdentity else c.identity
            retiringSuccessors++
            journal.retire(otherDeck,drain=natural)
            // The borrowed decoder's load/gain commands already settled before arm.
            // Its retained journal wait does not own the outgoing decoder's drain.
            val predecessor = tail.takeUnless { keepBinding && it === preparation }
            tail = lifetime.launch {
                predecessor?.join()
                if (c.armed || c.arming) owner.crossfade(keepDeck, keepIdentity, otherDeck, otherIdentity, 0) { true }
                val unloaded = owner.unloadDeck(otherDeck)
                if (unloaded) {
                    retiringSuccessors--
                    // A positive serialized slot drain also covers a matching accepted debt
                    // left by an earlier refusal. A false result leaves the backing owned.
                    settleNaturalGrantSlot(radioGrants, otherDeck)
                }
                if (!unloaded && !released && c.natural == null) fail("Crossfade source could not be released")
                if (unloaded && ordinaryIdentity == keepIdentity && playAlongOverlap) {
                    playAlongOverlap = false
                    publishPlayAlongSource()
                }
            }
        }
    }

    private fun immediateSuccessor() = NativeCallbackTraversal.next(activeOrder(), index, repeat, true)

    /** Acquire only one immediate traversal successor. IO and decoding remain off callback. */
    private fun prepareSuccessor() {
        val preference = graph.crossfadePreferences.state.value
        if (!preference.ready || preference.error || released || arrangement != null || preview != null ||
            !selectedLoaded || playback != Player.STATE_READY || successor != null || successorJob != null || retiringSuccessors != 0 || seekAwaitingObservation() || cueReserved) return
        // Prioritize the active download. A duration hint does not establish a finite endpoint.
        if (growingSource != null) return
        if (preference.seconds == 0) {
            if (graph.crossfadePreferences.changeInProgress) return
            prepareQueuedSuccessor(preference.revision)
            return
        }
        // Finite crossfade scheduling needs sealed endpoints. Do not repeatedly
        // acquire/cancel successors while this local source end is still unknown.
        if (activeGrant?.device != null && selected()?.mediaId !in durations) return
        val next = NativeCallbackTraversal.next(activeOrder(), index, repeat, true) ?: return
        if (next == index) return // Repeat One is the existing source-local cycle.
        val item = items[next]; val uri = item.localConfiguration!!.uri.toString()
        val grant = grants[uri] ?: return
        val attempt = "$ordinaryIdentity/${item.mediaId}/${preference.revision}"
        if (successorAttempt == attempt) return
        successorAttempt = attempt
        startSuccessor(item, grant, uri)
    }

    private fun prepareQueuedSuccessor(crossfadeRevision: Long) {
        if (!intent || !acknowledgedPlaying || repeat == Player.REPEAT_MODE_ONE || items.size < 2 ||
            naturalCommands != null || previewPreparation != null || previewQueueTransient ||
            graph.listeningPreferences.modeChangeInProgress) return
        val outgoing = selected() ?: return
        val mode = graph.listeningPreferences.state.value
        val radio = mode.ready && !mode.error && mode.mode == EndOfQueue.SimilarTrackRadio && repeat == Player.REPEAT_MODE_OFF
        // An estimate may wake acquisition, never arm a cut. Leave startup and at
        // least the first half of short tracks free of speculative network work.
        val length = duration(outgoing)
        val nearEnd = position > 0 && length > position && length - position <= minOf(QUEUED_LEAD_MS, length / 2)
        if (!nearEnd && !radio) return
        val grant = activeGrant ?: return
        if (grant.device != null || !assignmentCurrent()) return
        val next = immediateSuccessor() ?: return
        if (next == index) return
        val item = items[next]
        val metadata = item.mediaMetadata.extras ?: return
        // Preserve Radio's existing immediate manual override, even before the lead window.
        if (!nearEnd && (!metadata.getBoolean("manual") || QueueOrigin.read(metadata.getString("origin"), true) != QueueOrigin.Manual)) return
        val uri = item.localConfiguration?.uri?.takeIf { it.scheme == "soundq" }?.toString() ?: return
        val incoming = grants[uri] ?: return
        if (listOf(outgoing, item).any { it.mediaMetadata.extras?.let { extras ->
                extras.getString("soundqJam") != null || extras.getString("originalImportOperation") != null ||
                    (!nearEnd && extras.getString("origin") == "Continuation")
            } == true } ||
            listOf(grant, incoming).any { it.device != null || it.localOnly || it.originalOnly || it.phoneAdmission != null } ||
            !graph.session.remoteCurrent(grant.scope) || !graph.session.remoteCurrent(incoming.scope) ||
            grant.scope.epoch != incoming.scope.epoch || grant.scope.accountId != incoming.scope.accountId || grant.track == incoming.track) return
        val attempt = "queued/$ordinaryIdentity/${item.mediaId}/$crossfadeRevision/${mode.revision}"
        if (successorAttempt == attempt) return
        val capture = NaturalSuccessorOwner(outgoing.mediaId, ordinaryIdentity, transportRevision, explicitSeek, successorRevision, eofCount)
        successorAttempt = attempt
        startSuccessor(item, incoming, uri, NaturalPreparation(capture, NaturalDestination.Queued) {
            // A writer that started before the arm's reservation became visible may have missed its revoke hook.
            !graph.listeningPreferences.modeChangeInProgress && graph.listeningPreferences.state.value.revision == mode.revision &&
                !graph.crossfadePreferences.changeInProgress && graph.crossfadePreferences.state.value.let {
                    it.ready && !it.error && it.seconds == 0 && it.revision == crossfadeRevision
                }
        })
    }

    private fun startSuccessor(item: MediaItem, grant: MediaGrant, uri: String, natural: NaturalPreparation? = null): Boolean {
        val generation = epoch; val revision = successorRevision
        sourceSequence = maxOf(sourceSequence, epoch) + 2
        val c = Successor(item, grant, uri, 1 - ordinaryDeck, sourceSequence, selected() ?: return false,
            activeGrant ?: return false, activeUri ?: return false, ordinaryDeck, ordinaryIdentity, eofCount, loadSpeed(item), natural)
        successor = c
        fun current() = !released && epoch == generation && successorRevision == revision && successorCurrent(c)
        // Acquisition/JNI still need the pair. A kept decoder and listening binding
        // outlive that pair and require only their own grant and the selection lifetime.
        fun sourceCurrent() = current() || (!released && epoch == generation &&
            (retainedSuccessor === c || successor === c && natural?.committed == true) &&
            currentScope() && grants[uri] === grant && grant.current(graph))
        val predecessor = tail
        preparing.incrementAndGet()
        val job = lifetime.launch(start = CoroutineStart.LAZY) {
            var file: NativePlaybackSource? = null; var transferred = false
            try {
                predecessor?.join(); check(current())
                val queued = natural?.destination == NaturalDestination.Queued
                source.receive(item, queued && c.speed == 1.0, ::sourceCurrent) { file = it }
                ensureActive(); check(current())
                val acquired = requireNotNull(file)
                // A numeric server row may still resolve to a borrowed original.
                // That source requires ordinary bookmark and descriptor admission.
                check(!queued || acquired !is NativePlaybackSource.BorrowedOriginal && grant.phoneAdmission == null)
                val initialPosition = if (natural == null) journal.initialResume(acquired, grant, c.deck) else 0L
                transferred = true
                check(withContext(NonCancellable) { owner.loadDeck(c.deck, acquired, c.identity, c.identity, initialPosition, ::current, c.speed) })
                check(current())
                c.playAlongRevision = (acquired as? NativePlaybackSource.OwnedTemporary)?.playAlongRevision
                if (natural != null) {
                    check(owner.controlDeck(c.deck, 7, volume.toDouble(), ::current))
                    check(current())
                    // A bounded wait uses the same native receipt as ordinary load.
                    // Only a subsequent coherent pair sample records pre-EOF readiness.
                    val ready = awaitDeckReady(c.deck, c.identity, ::current, source = acquired)
                    check(current())
                    // Ordinary remote Prepare resolves its bookmark after decoding. A
                    // known resume must take that path, never a frame-zero cut.
                    if (queued) {
                        check(journal.bind(item, grant, acquired, ready, c.deck, ::sourceCurrent) == 0L)
                        check(current())
                    }
                    c.preparedTraversal = ready.traversalRevision
                    natural.source = acquired
                    c.canArm = true
                    natural.unavailable?.complete(false)
                } else if (acquired is NativePlaybackSource.BorrowedOriginal) {
                    owner.controlDeck(c.deck, 7, volume.toDouble(), ::current)
                    check(current())
                    c.bindingFollowsSource = true
                    c.canArm = true
                    // A borrowed original has no post-bind resume Seek. Its journal can
                    // follow the retained assignment without delaying native playback.
                    fun bindingCurrent() = sourceCurrent() && acquired.versionCurrent()
                    bindJournal(item,grant,acquired,c.deck,c.identity,true,::bindingCurrent)
                } else {
                    c.canArm = true
                    bindJournal(item,grant,acquired,c.deck,c.identity,true,::current,::sourceCurrent)
                    owner.controlDeck(c.deck, 7, volume.toDouble(), ::current)
                }
            } catch (_: CancellationException) { if (natural != null && current()) cancelNaturalSuccessor() }
            catch (_: Exception) {
                if (c.bindingFollowsSource && ordinaryDeck == c.deck && ordinaryIdentity == c.identity && sourceCurrent())
                    fail("Audio source could not be prepared. Check Local audio access or choose the file again.")
                else if (current()) {
                    cancelSuccessor(preserveAttempt = true)
                    natural?.unavailable?.let { receipt ->
                        val cleanup = tail
                        val expected = natural.owner.copy(queue = revision + 1)
                        lifetime.launch {
                            cleanup?.join()
                            receipt.complete(natural.admissionCurrent() && captureNaturalSuccessorOwner() == expected)
                        }
                    }
                }
            }
            finally {
                try {
                    if (!transferred) withContext(NonCancellable + Dispatchers.IO) { file?.let {owner.releaseUnborrowed(it)} }
                } finally {
                    // Returning from NonCancellable IO to a revoked job can throw
                    // again. That must not strand the retained acquisition handle.
                    if (successorJob === currentCoroutineContext()[Job]) successorJob = null
                }
            }
        }
        job.invokeOnCompletion { preparing.decrementAndGet() }
        successorJob = job; tail = job; job.start()
        return true
    }

    /** A failed save or withdrawn/replaced grant can reject publication without
     * retiring the realm. Even before its receipt arrives, silence and drain the
     * exact committed cut rather than treating it as a silent standby. */
    private fun drainRetiredNaturalCut(snapshot: NativeCallbackSnapshot?): Boolean {
        val c = successor ?: return false
        val preparation = c.natural?.takeUnless { it.published } ?: return false
        val reservation = preparation.handoff ?: return false
        if (!naturalIncumbentCurrent(c)) return false
        val unpublishableInLiveRealm = synchronized(graph.session) {
            graph.session.radioRealmReadiness(c.grant.scope) == RemoteReadiness.Ready &&
                (!naturalAssignmentCurrent(c) || graph.session.radioFrameReadiness(c.grant.scope, reservation) == RemoteReadiness.Retired)
        }
        if (!unpublishableInLiveRealm || !naturalCommitWon(preparation)) return false

        endUnprojectedCut(c, preparation, snapshot)
        return true
    }

    private fun endUnprojectedCut(c: Successor, preparation: NaturalPreparation, snapshot: NativeCallbackSnapshot?) {
        // The cut proves A crossed EOF, not that B may become visible. Keep A
        // selected, spend its crossing without dispatching completion, and let
        // the ordinary per-slot drain close B before that slot can be reused.
        val ended = snapshot?.decks?.getOrNull(c.outgoingDeck)?.takeIf {
            it.identity == c.outgoingIdentity && it.generation == c.outgoingIdentity && it.eofCount > c.outgoingEof
        }
        position = ended?.positionMs?.coerceAtLeast(0) ?: duration(c.outgoing).takeIf { it > 0 } ?: position
        eofCount = maxOf(eofCount, ended?.eofCount ?: (c.outgoingEof + 1))
        val batch = naturalCommands?.takeIf { it.preparation === preparation }
        val stopReplay = batch?.takeIf { ownsNaturalCommands(it) && it.pendingStops.any { stop -> !stop.isDone } }
        if (stopReplay != null) stopReplay.receiptUnavailable = true
        else if (batch != null) naturalCommands = null
        transportRevision++
        intent = false; acknowledgedPlaying = false
        if (!outputUnavailable && (snapshot == null || snapshot.error == 0)) playback = Player.STATE_ENDED
        val drain = retireAudibleUnprojectedCut(c, preparation, batch?.cutPause)
        stopReplay?.unprojectedDrain = drain
        drain.start()
    }

    private var retiringUnprojectedCut: Successor? = null
    private var unprojectedCutCloseAfter: Job? = null

    private fun settleUnprojectedCut(c: Successor) {
        if (retiringUnprojectedCut !== c) return
        retiringUnprojectedCut = null
        if (c.natural?.destination == NaturalDestination.HiddenRecommendation) grants.remove(c.uri, c.grant)
    }

    private fun NativeCallbackDeck.acknowledgesHandoffPause(assignment: Long): Boolean =
        identity == assignment && generation == assignment && error == 0 && handoffPaused && !playing

    // Operation 11 names B's generation. FIFO admission is not quiet;
    // handoffPaused is the native post-block structural acknowledgement.
    private suspend fun pauseNaturalDeck(c: Successor): Boolean = owner.pauseForHandoff(c.deck, c.identity) && withTimeoutOrNull(2_000) {
        var acknowledged = false
        while (!acknowledged) {
            val state = owner.snapshot { true } ?: break
            if (state.error != 0) break
            val deck = state.decks.getOrNull(c.deck) ?: break
            if (deck.identity != c.identity || deck.generation != c.identity) break
            acknowledged = deck.acknowledgesHandoffPause(c.identity)
            if (!acknowledged) delay(10)
        }
        acknowledged
    } == true

    private fun retireAudibleUnprojectedCut(c: Successor, preparation: NaturalPreparation, cutPause: Deferred<Boolean>?): Job {
        // Detach publication/command authority immediately, but pin the exact
        // hidden backing until the serialized slot (or owner) releases it.
        retiringUnprojectedCut = c
        finishNaturalAdmission(preparation)
        successor = null; successorRevision++; successorAttempt = null
        successorJob?.cancel()
        retiringSuccessors++
        journal.retire(c.deck)
        val predecessor = tail
        val drain = lifetime.launch(start = CoroutineStart.LAZY) {
            predecessor?.join()
            val paused = cutPause?.await() ?: pauseNaturalDeck(c)
            // One fallback on the same reserved slot, not a retry loop. A
            // decoder/reader release, not silence, authorizes removing the grant.
            if (owner.unloadDeck(c.deck) || owner.unloadDeck(c.deck)) {
                retiringSuccessors--
                settleUnprojectedCut(c)
            } else if (!released) {
                // No new slot can load ahead of this tail. Close the owner if
                // the exact cut cannot be drained; never reopen it for old work.
                unprojectedCutCloseAfter = coroutineContext[Job]
                error = PlaybackException(if (paused) "Audio source could not be released" else "Audio output could not be stopped",
                    null, PlaybackException.ERROR_CODE_IO_UNSPECIFIED)
                handleRelease()
                invalidateState()
            }
        }
        tail = drain
        return drain
    }

    private fun observeNaturalReceipt(snapshot: NativeCallbackSnapshot): Boolean {
        val c = successor ?: return false
        val preparation = c.natural ?: return false
        val receipt = snapshot.naturalHandoff ?: return false
        // The cut itself proves a natural crossing, even when the route error
        // masks the ordinary deck's readiness and journal end projection.
        val a = snapshot.decks.getOrNull(c.outgoingDeck)
        val b = snapshot.decks.getOrNull(c.deck)
        if (receipt.token != preparation.token || receipt.outgoingAssignment != c.outgoingIdentity ||
            receipt.incomingAssignment != c.identity || receipt.endCount <= 0 || receipt.firstOutputFrame <= 0 ||
            a?.identity != c.outgoingIdentity || a.generation != c.outgoingIdentity || a.eofCount <= c.outgoingEof ||
            b?.identity != c.identity || b.generation != c.identity || b.sourceRate <= 0 || b.sourceFrames <= 0) return false
        preparation.committed = true
        val reservation = preparation.handoff ?: return false
        if (graph.session.radioFrameReadiness(c.grant.scope, reservation) != RemoteReadiness.Ready) return false
        // Policy/deadline may revoke pending work, not a frame already returned.
        // The actual ordinary selection and both live account grants still own publication.
        if (!naturalAssignmentCurrent(c)) {
            if (drainRetiredNaturalCut(snapshot)) invalidateState()
            // Save/realm retirement may own this cut instead. Do not fall through
            // to the generic unassign or dispatch the outgoing EOF as completion.
            return true
        }
        return promoteNatural(c, preparation, b, receipt)
    }

    // A seek back to frame zero is not the traversal we primed and bound.
    private fun NativeCallbackDeck.untouchedStandby(c: Successor) =
        identity == c.identity && generation == c.identity && traversalRevision > 0 && traversalRevision == c.preparedTraversal &&
            ready && !preparing && !playing && !scratching && error == 0 && sourceRate > 0 && sourceFrame == 0.0 && eofCount == 0L

    private fun observeNaturalPreparation(c: Successor, preparation: NaturalPreparation, snapshot: NativeCallbackSnapshot): Boolean {
        preparation.handoff?.let { reservation ->
            when (graph.session.radioFrameReadiness(c.grant.scope, reservation)) {
                RemoteReadiness.Saving -> return true // Hold the standby/receipt through same-realm secure save.
                RemoteReadiness.Retired -> {
                    if (naturalCommitWon(preparation)) return true // Only realm cleanup owns this grant now.
                    cancelNaturalSuccessor()
                    return false
                }
                RemoteReadiness.Ready -> Unit
            }
        }
        val a = snapshot.decks.getOrNull(c.outgoingDeck)
        val b = snapshot.decks.getOrNull(c.deck)
        val ended = a?.let { it.identity == c.outgoingIdentity && it.generation == c.outgoingIdentity && it.eofCount > c.outgoingEof } == true
        if (!successorCurrent(c) || (preparation.source as? ServerAudioTransfer)?.failed == true ||
            // While loading, awaitDeckReady owns decoder refusal and the exact retry receipt.
            ((c.canArm || preparation.unavailable == null) && b?.let { it.identity == c.identity && it.generation == c.identity && it.error != 0 } == true)) {
            // A published older poll may be missing a commitment that already won.
            if (naturalIncumbentCurrent(c) && naturalCommitWon(preparation)) {
                if (drainRetiredNaturalCut(snapshot)) invalidateState()
                return true
            }
            cancelNaturalSuccessor()
            return false
        }
        if (ended) {
            if (preparation.token != 0L && (snapshot.naturalHandoffPending == preparation.token || naturalCommitWon(preparation))) return true
            // A queued row is already authorized by the timeline. A recommendation
            // that missed the cut is not. Never wait for or synthesize its Play.
            if (preparation.destination == NaturalDestination.Queued && a?.naturalEnd != null && !a.playing &&
                intent && !seekAwaitingObservation() && naturalAssignmentCurrent(c) && assignmentCurrent()) {
                if (c.canArm) return false // Spend the EOF through ordinary completion and live traversal below.
                if (successorJob?.isActive == true) {
                    // Keep the crossing unspent while the existing acquisition/readiness
                    // wait settles. Commands can still withdraw it on this same owner.
                    if (acknowledgedPlaying || playback != Player.STATE_BUFFERING) {
                        position = a.positionMs.coerceAtLeast(0)
                        acknowledgedPlaying = false
                        playback = Player.STATE_BUFFERING
                        invalidateState()
                    }
                    return true
                }
            }
            cancelNaturalSuccessor()
            return false
        }
        preparation.ready = if (c.canArm && a != null && b != null && a.identity == c.outgoingIdentity && a.generation == c.outgoingIdentity &&
            a.playing && a.ready && a.error == 0 && a.sourceFrames > 0 && a.eofCount == c.outgoingEof &&
            b.sourceFrames > 0 && b.untouchedStandby(c))
            NaturalSuccessorReady(c.item, c.deck, c.identity) else null
        if (preparation.ready != null && preparation.mayReserve && a != null && b != null && a.traversalRevision > 0) {
            val reservation = owner.reserveNaturalHandoff()
            // Queue demand can use the primed deck without a renderer cut. Never
            // poll for a new reservation on the same queued preparation.
            preparation.mayReserve = reservation == null && preparation.destination == NaturalDestination.HiddenRecommendation
            if (reservation == null) return false
            if (!graph.session.registerRadioFrame(c.grant.scope, reservation)) {
                reservation.revokeExact() // Never armed; the account monitor did not adopt it.
                cancelNaturalSuccessor()
                return false
            }
            preparation.handoff = reservation
            lifetime.launch {
                val armed = owner.armNaturalHandoff(reservation, c.outgoingDeck, c.outgoingIdentity, a.traversalRevision,
                    c.deck, c.identity, b.traversalRevision) { successorCurrent(c) }
                // EOF can beat JNI admission. Withdraw the token, not the queued
                // decoder; the ordinary EOF path still requires a fresh ready pair.
                if (!armed && successor === c && !naturalCommitWon(preparation) &&
                    (preparation.destination == NaturalDestination.HiddenRecommendation || !successorCurrent(c))) cancelNaturalSuccessor()
            }
        }
        return false
    }

    // Media3 may defer getState while a command is pending. A native commitment is
    // not yet a public row; keep its preimage until the first realm-qualified read.
    private class NaturalProjection(val grant: MediaGrant, val uri: String, val occurrence: String,
        val priorOccurrence: String, val priorPosition: Long, val reservation: NativeCallbackOwner.NaturalHandoff,
        val destination: NaturalDestination) {
        fun matches(item: MediaItem) = item.mediaId == occurrence && item.localConfiguration?.uri?.toString() == uri
    }
    private var pendingNaturalProjection: NaturalProjection? = null
    private fun discardUnprojectedNatural() {
        val projection = pendingNaturalProjection ?: return
        pendingNaturalProjection = null
        graph.session.unregisterRadioFrame(projection.reservation)
        val removed = items.indexOfFirst(projection::matches)
        if (removed < 0) return
        val hidden = projection.destination == NaturalDestination.HiddenRecommendation
        if (hidden) {
            items = items.filterIndexed { i, _ -> i != removed }
            order = order.filter { it != removed }.map { if (it > removed) it - 1 else it }
        }
        if (index == removed) {
            val prior = items.indexOfFirst { it.mediaId == projection.priorOccurrence }
            index = if (prior >= 0) prior else removed.coerceAtMost(items.lastIndex).coerceAtLeast(0)
            position = if (prior >= 0) projection.priorPosition else 0
        } else if (hidden && index > removed) index--
        if (hidden) {
            durations.remove(projection.occurrence)
            val record = acceptedNaturalGrants
            if (record != null && record.candidate.grant === projection.grant &&
                record.candidate.uri == projection.uri && record.incomingDraining) record.discardedIncoming = true
            else grants.remove(projection.uri, projection.grant)
        }
    }

    /** The renderer did not commit. Reuse only the exact ready, untouched
     * decoder, after ordinary completion listeners have had their say. */
    private fun takeQueuedAtEnd(nextIndex: Int, snapshot: NativeCallbackSnapshot): Boolean {
        val c = successor ?: return false
        val preparation = c.natural ?: return false
        val b = snapshot.decks.getOrNull(c.deck) ?: return false
        if (preparation.destination != NaturalDestination.Queued || !c.canArm || preparation.committed ||
            !intent || !naturalAssignmentCurrent(c) || !successorCurrent(c) || !assignmentCurrent() ||
            items[nextIndex] !== c.item || !b.untouchedStandby(c)) return false
        adoptNaturalDeck(c, preparation, b, nextIndex)
        return true
    }

    private fun adoptNaturalDeck(c: Successor, preparation: NaturalPreparation, b: NativeCallbackDeck, nextIndex: Int) {
        index = nextIndex
        ordinaryDeck = c.deck; ordinaryIdentity = c.identity; activeGrant = c.grant; activeUri = c.uri
        observedSpeed = c.identity to (b.rate.takeIf { it.isFinite() && it > 0 && !b.scratching } ?: c.speed)
        reconcileNaturalSpeedOn = c.identity
        if (b.durationMs > 0) durations[c.item.mediaId] = b.durationMs
        val transfer = preparation.source as? NativePlaybackSource.Growing
        growingSource = transfer?.takeIf { b.sourceFrames == 0L }
        ordinaryPlayAlongRevision = c.playAlongRevision ?: transfer?.playAlongRevision?.takeIf { b.sourceFrames > 0 }
        position = b.positionMs; eofCount = 0
        // A faulted route cannot authorize transport; keep its error/IDLE while
        // publishing the decoder and consumed cursor that explicit retry owns.
        acknowledgedPlaying = !outputUnavailable && b.playing
        if (!outputUnavailable) playback = if (b.ready) Player.STATE_READY else Player.STATE_BUFFERING
        preparation.published = true
        cancelSuccessor(natural = true) // keep B, drain accepted A evidence, then unassign/join A
    }

    private fun promoteNatural(c: Successor, preparation: NaturalPreparation, b: NativeCallbackDeck, receipt: NativeNaturalHandoffReceipt): Boolean {
        val reservation = preparation.handoff ?: return false
        if (graph.session.radioFrameReadiness(c.grant.scope, reservation) != RemoteReadiness.Ready) return true
        val acquired = preparation.source ?: return false
        val hidden = preparation.destination == NaturalDestination.HiddenRecommendation
        val incoming: MediaItem
        val nextIndex: Int
        if (hidden) {
            val extras = (c.item.mediaMetadata.extras?.let(::Bundle) ?: Bundle()).apply { putString("origin", "Continuation") }
            incoming = c.item.buildUpon().setMediaMetadata(c.item.mediaMetadata.buildUpon().setExtras(extras).build()).build()
            nextIndex = items.size
            order = NativeCallbackTraversal.insert(order, nextIndex, 1, index, false, true, emptySet(), shuffle)
            items = items + incoming
            clockAppendPublication = preparation.clockAppendTicket
        } else {
            nextIndex = immediateSuccessor() ?: return false
            incoming = items[nextIndex]
            if (incoming.mediaId != c.item.mediaId || incoming.localConfiguration?.uri?.toString() != c.uri) return false
        }
        val projection = NaturalProjection(c.grant, c.uri, incoming.mediaId, c.outgoing.mediaId, position, reservation, preparation.destination)
        pendingNaturalProjection = projection
        adoptNaturalDeck(c, preparation, b, nextIndex)
        val retirement = tail
        val generation = epoch
        fun journalCurrent() = !released && epoch == generation && retainedSuccessor === c && grants[c.uri] === c.grant && c.grant.current(graph)
        if (hidden) tail = lifetime.launch {
            retirement?.join()
            if (journalCurrent()) try { journal.bind(incoming, c.grant, acquired, b, c.deck, ::journalCurrent) }
            catch (e: CancellationException) { throw e }
            catch (_: Exception) { /* Optional history must not interrupt admitted audio. */ }
        }
        val accepted = AcceptedNaturalSuccessor(c.outgoing, incoming, receipt)
        val revision = transportRevision
        invalidateState()
        if (graph.session.radioRealmReadiness(c.grant.scope) == RemoteReadiness.Retired ||
            pendingNaturalProjection === projection && graph.session.radioFrameReadiness(c.grant.scope, reservation) == RemoteReadiness.Retired) return true
        onNaturalSuccessorAccepted?.invoke(accepted)
        for (callback in completions.toList()) {
            if (epoch != generation || transportRevision != revision ||
                graph.session.radioRealmReadiness(c.grant.scope) == RemoteReadiness.Retired) break
            callback(c.outgoing)
        }
        return true
    }

    /** Native gains and cursors, never a UI/poll gain scheduler. Returns true on EOF handoff. */
    private fun observeSuccessor(snapshot: NativeCallbackSnapshot): Boolean {
        val c = successor ?: return false
        c.natural?.let { return observeNaturalReceipt(snapshot) || successor === c && observeNaturalPreparation(c, it, snapshot) }
        if (!successorCurrent(c)) { intent = false; retireSelection(); playback = Player.STATE_IDLE; return true }
        val a = snapshot.decks.getOrNull(c.outgoingDeck) ?: return false
        val b = snapshot.decks.getOrNull(c.deck) ?: return false
        if (a.identity != c.outgoingIdentity || b.identity != c.identity || a.generation != c.outgoingIdentity || b.generation != c.identity) return false
        if (b.error != 0) { cancelSuccessor(preserveAttempt = true); return false }
        if (c.canArm && !c.armed && !c.arming && b.ready && a.ready && a.eofCount == c.outgoingEof) {
            val preference = graph.crossfadePreferences.state.value
            if (!preference.ready || preference.error || preference.seconds == 0) { cancelSuccessor(); return false }
            val length = minOf(preference.seconds * 1000L, a.durationMs / 2, b.durationMs / 2)
            if (length <= 0) { cancelSuccessor(preserveAttempt = true); return false }
            c.arming = true
            val generation = epoch; val revision = successorRevision
            lifetime.launch {
                val accepted = owner.crossfade(c.outgoingDeck, c.outgoingIdentity, c.deck, c.identity, length) {
                    !released && epoch == generation && successorRevision == revision && successorCurrent(c)
                }
                if (successor === c) { c.arming = false; c.armed = accepted }
            }
        }
        if (!c.armed) return false
        // Native installs an overlap only from incoming cursor zero. A resumed successor whose seek
        // landed first keeps both gains at 1; it stays paused until the outgoing EOF handoff below.
        val overlap = a.boundaryGain < 1.0 || b.boundaryGain < 1.0
        if (!playAlongOverlap && overlap && a.eofCount <= c.outgoingEof && (b.playing || b.positionMs > 0)) {
            playAlongOverlap = true
            playAlongBoundary++
        }
        if (overlap && (b.playing || b.positionMs > 0) && b.boundaryGain >= a.boundaryGain - 1e-12 && ordinaryDeck != c.deck) {
            index = items.indexOfFirst { it.mediaId == c.item.mediaId }
            if (index < 0) { intent = false; retireSelection(); return true }
            ordinaryDeck = c.deck; ordinaryIdentity = c.identity; activeGrant = c.grant; activeUri = c.uri
            position = b.positionMs; eofCount = b.eofCount
            ordinaryPlayAlongRevision = c.playAlongRevision
        }
        if (a.eofCount <= c.outgoingEof) return false
        val generation = epoch; val revision = transportRevision
        // Completion is the outgoing occurrence's exact native EOF, not selection midpoint.
        val callbacks = if (c.completed) emptyList() else completions.toList()
        c.completed = true
        for (callback in callbacks) {
            if (generation != epoch || revision != transportRevision || successor !== c) return true
            callback(c.outgoing)
        }
        if (generation != epoch || revision != transportRevision || successor !== c) return true
        index = items.indexOfFirst { it.mediaId == c.item.mediaId }
        ordinaryDeck = c.deck; ordinaryIdentity = c.identity; activeGrant = c.grant; activeUri = c.uri
        durations[c.item.mediaId] = b.durationMs
        ordinaryPlayAlongRevision = c.playAlongRevision
        position = b.positionMs; eofCount = b.eofCount; acknowledgedPlaying = b.playing
        playback = if (b.ready) Player.STATE_READY else Player.STATE_BUFFERING
        cancelSuccessor(natural=true) // keeps incoming; releases outgoing only after its unassign receipt
        // The callback can reach outgoing EOF between a readiness observation
        // and arm consumption. Reuse the prepared incoming source in that case;
        // only still-current explicit Play may start it, never Pause/revocation.
        if (intent && b.ready && !b.playing && b.eofCount == 0L) dispatchIntent()
        invalidateState()
        return true
    }
    @Volatile private var seekRevision = 0L
    private var desiredSeek: Long? = null
    private var submittedSeek: Long? = null
    private var submittedSeekSequence = 0L
    /** The already admitted native command is not retryable or owned by Play/Pause intent. */
    private class CueApplication(val sequence: Long, val target: Long, val presentation: ClockSeekReceipt?, var resumeRevision: Long?)
    private var cueApplication: CueApplication? = null
    /** Where an accepted seek is heading. [getCurrentPosition] stays at the old position until the output confirms it. */
    internal val pendingSeekMs: Long? get() = desiredSeek
    private fun seekAwaitingObservation() = desiredSeek != null || cueApplication != null
    private var acknowledgedSeekPosition: Long? = null
    private var pausePosition: Long? = null
    private var acknowledgedPausePosition: Long? = null
    private var modeRestored = false
    private var volume = 1f
    private val durations = mutableMapOf<String, Long>()
    private val completions = mutableListOf<(MediaItem) -> Unit>()
    @Volatile private var epoch = 1L
    @Volatile private var released = false
    @Volatile private var transportRevision = 0L
    private var pending: Job? = null
    private var tail: Job? = null
    // The operation tail can be a cancellable acquisition waiting for the real
    // retirement. Slot-wide cleanup has its own lifetime, not the waiter's.
    private var selectionRetirementTail: Job? = null
    private class OrdinaryRetirement(val assignment: Long) {
        var receipt: NativeCallbackOwner.UnloadReceipt? = null
    }
    private var ordinaryRetirement: OrdinaryRetirement? = null
    private val ordinaryRetirementDrained get() = ordinaryRetirement.let { it == null || it.receipt?.fullyDrained == true }
    private val ordinaryRetirementRefused get() = ordinaryRetirement?.receipt?.fullyDrained == false
    private val preparing = AtomicInteger()
    // Intentionally not a child of service jobs. Cancellation may revoke IO, never native close.
    private val lifetime = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val owner = NativeCallbackOwner(calls, ::observe,graph.phoneAudio::originalDescriptorsDrained)
    private val journal = NativeListeningJournal(graph,lifetime)
    private var explicitSeek=0L

    // ---- Ordinary listening speed (never arrangement tempo/BPM) ----
    /** Service-owned per-track preference consulted at each ordinary deck load. */
    var speedFor: (MediaItem) -> Double = { 1.0 }
    var onSpeedChanged: (() -> Unit)? = null
    private var speedBounds = 1.0 to 1.0
    internal val listeningSpeedBounds get() = speedBounds
    /** Explicit original-file mutation barrier. It grants no filesystem deletion authority. */
    internal suspend fun retirePhoneFile(ref:com.soundq.android.playback.PlaybackRef.Device):Boolean {
        fun logical(item:MediaItem)=(PlaybackRef.read(item.mediaMetadata.extras?.getString("playbackRef")) as? PlaybackRef.Device)?.let {graph.phoneAudio.sameFile(it,ref)}==true
        if (parkedQueue?.items?.any(::logical) == true) finishDiscoveryPreview()
        if(arrangement!=null&&arrangementSourceItems.any(::logical))return false
        val catalog = graph.phoneAudio.state.value.snapshot
        val target = catalog?.authorityTarget(ref.contentOwner) ?: ref.fileId
        val fileIds = mutableSetOf(target.value.toString())
        // A fold changes the catalog ID, not the ID already registered by a decoder
        // or a failed descriptor close. The catalog normalizes redirects to the survivor.
        catalog?.retired?.forEach { if (it.into == target) fileIds += (it.from.key as HistoryKey.Device).id.value.toString() }
        fun borrowed(grant: MediaGrant?): Boolean {
            val row = grant?.takeIf { it.device == null }?.phoneAdmission?.row ?: return false
            if (graph.phoneAudio.sourceFileId(graph.phoneAudio.reference(row)) != target) return false
            fileIds += row.canonicalId // registered lease key can predate an acknowledged provider fold
            return true
        }
        val selectedLogical = selected()?.let(::logical) == true
        val selectedPhysical = borrowed(activeGrant)
        val selectedTarget = selectedLogical || selectedPhysical
        val pair = successor
        val incomingTarget = pair?.let { borrowed(it.grant) || logical(it.item) } == true
        val outgoingTarget = pair?.let { borrowed(it.outgoingGrant) || logical(it.outgoing) } == true
        val logicalRows = items.any(::logical)
        // A previously failed close can retain custody without a native identity or queue row.
        if (!selectedTarget && !incomingTarget && !outgoingTarget && !logicalRows)
            return fileIds.all { owner.sourcesDrained(it) }
        val acquisition=if(selectedTarget)pending else null
        val nextAcquisition=if(selectedTarget || incomingTarget || outgoingTarget || logicalRows) successorJob else null
        val identities=mutableSetOf<Long>()
        if(selectedTarget)identities+=ordinaryIdentity
        if(incomingTarget && pair!=null)identities+=pair.identity
        if(outgoingTarget && pair!=null)identities+=pair.outgoingIdentity
        if(selectedTarget) {pause();stop()}
        else if(incomingTarget||outgoingTarget) cancelSuccessor(preserveAttempt = true)
        // Numeric occurrences keep their identity and queue slot. Only an authored phone row
        // gets removed by the pre-existing device Delete policy. Never re-prepare here.
        if(logicalRows) {
            val remaining=items.filterNot(::logical)
            val fallback=index.coerceIn(0,(remaining.size-1).coerceAtLeast(0))
            mutate(remaining,rebuilt(remaining,fallback),fallback,null,!selectedLogical)
        }
        invalidateState()
        val retired = tail
        return withTimeoutOrNull(30_000) {
            acquisition?.join();nextAcquisition?.join();retired?.join()
            val snapshot=owner.snapshot {true} ?: return@withTimeoutOrNull false
            snapshot.decks.none {it.identity > 0 && it.identity in identities} && fileIds.all { owner.sourcesDrained(it) }
        }==true
    }
    /** Set when the native capability first arrives (or changes): a deck loaded before it
     * could only start at 1.0, so the selected source re-applies its stored speed once. */
    private var reconcileSpeed = false
    private var reconcileNaturalSpeedOn: Long? = null
    private var observedSpeed: Pair<Long, Double>? = null // ordinary deck identity -> applied engine rate
    private class SpeedRequest(val occurrence: String, val speed: Double, val done: (Boolean) -> Unit) {
        var submittedIdentity = 0L
        var receipt = 0L
        var finished = false
        fun finish(ok: Boolean) { if (!finished) { finished = true; done(ok) } }
    }
    private var speedRequest: SpeedRequest? = null
    private var nextSpeedReceipt = 0L
    private var speedDeadline: Job? = null
    private fun loadSpeed(item: MediaItem): Double {
        val (min, max) = speedBounds
        // Jam occurrences follow the shared party clock; never a private listening pace.
        if (item.mediaMetadata.extras?.getString("soundqJam") != null) return 1.0
        val wanted = runCatching { speedFor(item) }.getOrDefault(1.0)
        // Before the first native capability report only normal speed is admissible.
        return if (wanted.isFinite() && (wanted == 1.0 || (min < 1.0 && max > 1.0 && wanted in min..max))) wanted else 1.0
    }
    private fun retireSpeedRequest() {
        val request = speedRequest ?: return
        speedRequest = null; speedDeadline?.cancel(); speedDeadline = null
        request.finish(false)
    }
    /** Accepted speed for the selected occurrence: the native deck's applied rate once its
     * source is assigned, otherwise the stored preference that will apply at load. */
    internal fun listeningSpeed(): com.soundq.android.playback.ListeningSpeedState? {
        if (preview != null) return null
        val item = selected() ?: return null
        val (min, max) = speedBounds
        val reason = when {
            arrangement != null -> com.soundq.android.playback.ListeningSpeedUnavailable.Arrangement
            item.mediaMetadata.extras?.getString("soundqJam") != null -> com.soundq.android.playback.ListeningSpeedUnavailable.Jam
            !(min < 1.0 && max > 1.0) -> com.soundq.android.playback.ListeningSpeedUnavailable.Source
            else -> null
        }
        val applied = observedSpeed?.takeIf { selectedLoaded && it.first == ordinaryIdentity && arrangement == null }?.second
        return com.soundq.android.playback.ListeningSpeedState(item.mediaId, if (reason != null && arrangement != null) 1.0 else applied ?: loadSpeed(item), min, max, reason)
    }
    /** One latest-wins request for exactly [occurrence]. Completion is the native applied-rate
     * receipt (or, with no assigned source, acceptance of the preference for its next load).
     * A selection change, refusal or timeout completes false without accepting a preference. */
    internal fun requestSpeed(occurrence: String, speed: Double, done: (Boolean) -> Unit) {
        retireSpeedRequest()
        val item = selected()
        val state = listeningSpeed()
        if (released || item == null || item.mediaId != occurrence || state == null || state.unavailable != null ||
            !speed.isFinite() || speed !in state.min..state.max || !currentScope()) { done(false); return }
        reconcileNaturalSpeedOn = null // A valid selected-source request is newer than the saved handoff preference.
        val request = SpeedRequest(occurrence, speed, done)
        if (!selectedLoaded && pending == null) { request.finish(true); return } // applies at next load
        speedRequest = request
        speedDeadline = lifetime.launch { delay(8_000); if (speedRequest === request) retireSpeedRequest() }
    }
    /** Withdraw a stale prepared speed only if the exact frame-zero commit has not won. */
    internal fun speedPreferenceChanged() {
        val c = successor
        if (c == null) {
            // Media3 can still expose the outgoing item after the assignment has promoted.
            if (pendingNaturalProjection != null) reconcileNaturalSpeedOn = ordinaryIdentity
            return
        }
        if (loadSpeed(c.item) == c.speed || c.natural?.let(::naturalCommitWon) == true) return
        cancelSuccessor()
    }
    private fun observeSpeed(deck: NativeCallbackDeck) {
        val previous = observedSpeed
        if ((reconcileSpeed || reconcileNaturalSpeedOn == ordinaryIdentity) && speedRequest == null && deck.ready && arrangement == null) {
            reconcileSpeed = false
            reconcileNaturalSpeedOn = null
            selected()?.let { item ->
                val wanted = loadSpeed(item)
                if (deck.speed != wanted) requestSpeed(item.mediaId, wanted) { invalidateState(); onSpeedChanged?.invoke() }
            }
        }
        if (deck.rate.isFinite() && deck.rate > 0 && !deck.scratching) observedSpeed = ordinaryIdentity to deck.rate
        val request = speedRequest
        if (request != null) {
            if (selected()?.mediaId != request.occurrence) retireSpeedRequest()
            else if (deck.ready && request.submittedIdentity == ordinaryIdentity && request.receipt != 0L &&
                deck.appliedSpeedRequest == request.receipt) {
                speedRequest = null; speedDeadline?.cancel(); speedDeadline = null; request.finish(true)
            } else if (deck.ready && request.submittedIdentity != ordinaryIdentity) {
                // Even an apparent no-op needs its own receipt: an older rate
                // may already be queued behind this poll on the native side.
                request.submittedIdentity = ordinaryIdentity
                val receipt = ++nextSpeedReceipt
                request.receipt = receipt
                val generation = epoch; val identity = ordinaryIdentity; val slot = ordinaryDeck
                lifetime.launch {
                    val admitted = owner.setSpeed(slot, request.speed, receipt) {
                        !released && generation == epoch && identity == ordinaryIdentity && speedRequest === request
                    }
                    if (!admitted && speedRequest === request) retireSpeedRequest()
                }
            }
        }
        if (previous != observedSpeed) { invalidateState(); onSpeedChanged?.invoke() }
    }
    val nativeReleased get() = owner.released
    val preparationSettled get() = preparing.get() == 0
    @JvmName("nativeDiagnostics")
    internal fun nativeDiagnostics(): String = owner.diagnostics
    internal fun nativeTraversalForTest(): List<Int> = order.toList()
    private val accountJob = jobs.observeAccountState(graph.session, accountObserverDispatcher) { (auth, _) ->
        preview?.let { installed ->
            if (graph.session.previewOwnerCurrent(installed.scope)) return@observeAccountState
            finishDiscoveryPreview(restore =
                graph.session.rotationCurrent(installed.scope) || graph.session.resumesLocal(installed.scope))
        }
        val scope = queueScope
        if(items.isNotEmpty()&&scope==null&&!graph.phoneAudio.current(queueVersion)){clearQueue();invalidateState()}
        if (items.isNotEmpty() && scope != null && synchronized(graph.session) {
                !graph.session.current(scope) && graph.session.discoveryReadState(scope) !is DiscoveryReadState.Saving
            }) {
            // A same-account secure save can withdraw ordinary authority while
            // the already-admitted preview still owns its pending handoff.
            if (previewPreparation?.let { !it.input.canceled && graph.session.previewOwnerCurrent(it.scope) } == true &&
                graph.session.previewOwnerCurrent(scope)) return@observeAccountState
            if (auth is AuthState.LocalLocked || graph.session.resumesLocal(scope)) {
                discardUnprojectedNatural()
                retireSelection()
                intent = false
                playback = Player.STATE_IDLE
                if (graph.session.resumesLocal(scope)) queueScope = graph.session.capture()
            } else clearQueue()
            invalidateState()
        }
    }

    @Volatile var performanceDecks: Map<String, PerformanceDeck> = emptyMap()
        private set
    var onPerformanceChanged: (() -> Unit)? = null
    private var performanceIdentity: ArrangementIdentity? = null
    private class CapturedSync(val qualified: () -> Boolean) {
        var unlinkAdmitted = false
    }
    private val syncQualifications = mutableMapOf<String, CapturedSync>()
    internal fun syncRetirementObserved(identity: ArrangementIdentity, incoming: String): Boolean =
        performanceIdentity == identity && incoming !in syncQualifications &&
            performanceDecks[incoming]?.let { it.target.identity == identity && it.syncState == LiveSyncState.Off } == true
    @Volatile private var performanceLifetime = 0L
    @Volatile private var performanceTransportHeld = false
    internal fun retirePerformanceTransport() {
        performanceTransportHeld = true
        revokePerformance()
        performanceDecks = emptyMap()
        onPerformanceChanged?.invoke()
    }
    /** One service-owned transaction. Native schedule stays immutable across durable revision adoption. */
    private class CapturedTempo(val lease: TempoPreviewLease, val epoch: Long, val schedule: Long,
        val document: TimelineDocument, val grants: Map<String, MediaGrant>, val qualified: () -> Boolean,
        val callerCurrent: () -> Boolean) {
        var reservation: NativeTempoReservation? = null
        var state = TempoPreviewState(lease)
        var closed = false
        var latest: Pair<Double, Long>? = null
        var pump: Job? = null
        var terminal: Job? = null
        var deadline: Job? = null
    }
    private var tempoPreview: CapturedTempo? = null
    private var durablePerformanceDocument: TimelineDocument? = null
    internal var tempoPreviewState: TempoPreviewState? = null
        private set
    private fun publishTempo(c: CapturedTempo, next: TempoPreviewState) {
        c.state = next
        if (tempoPreview === c) { tempoPreviewState = next; onPerformanceChanged?.invoke() }
    }
    private fun tempoOwnerCurrent(c: CapturedTempo): Boolean = tempoPreview === c && !released && epoch == c.epoch &&
        arrangement?.revision == c.schedule && performanceIdentity == c.lease.target.identity &&
        performanceLifetime == c.lease.transport && assignmentCurrent() && c.qualified() && c.callerCurrent() &&
        c.grants.all { (uri, grant) -> grants[uri] === grant && grant.current(graph) }
    internal suspend fun beginTempo(target: PerformanceTarget, source: TempoSourceIdentity, qualified: () -> Boolean,
        current: () -> Boolean): TempoPreviewLease? {
        val active = arrangement ?: return null
        val document = durablePerformanceDocument ?: active.document
        val deck = readyDeck(target.occurrence) ?: return null
        val clip = document.clips.singleOrNull { it.occurrence == target.occurrence } ?: return null
        if (!canPerform(target.identity) || !intent || !deck.playing || tempoPreview != null || scratch != null ||
            !qualified() || !current() || source.occurrence != clip.occurrence || source.track != clip.track ||
            source.durationMs != clip.sourceDurationMs || !source.supportsTempoOnly() || deck.scratching ||
            deck.syncState != LiveSyncState.Off || document.phaseLink?.contains(clip.occurrence) == true ||
            document.tempoRamps.any { it.outgoing.occurrence == clip.occurrence || it.incoming.occurrence == clip.occurrence } ||
            clip.rates.segments.isNotEmpty()) return null
        val origin = deck.effectiveBpm ?: (deck.rate * source.sourceBpm)
        if (!origin.isFinite() || origin !in 10.0..600.0 || origin / source.sourceBpm !in 0.8..1.5) return null
        val lease = TempoPreviewLease(target, java.util.UUID.randomUUID().toString(), performanceLifetime, source, origin)
        val c = CapturedTempo(lease, epoch, active.revision, document, arrangementGrants.toMap(), qualified, current)
        tempoPreview = c // serialize competing Begin while native claims headroom
        val beginJob = currentCoroutineContext()[Job]
        val reservation = withContext(NonCancellable) {
            owner.reserveTempo(c.schedule, instance(target.occurrence) ?: 0, source.sourceBpm, origin) { beginJob?.isActive != false && tempoOwnerCurrent(c) }
        }
        c.reservation = reservation
        if (reservation == null || beginJob?.isActive == false || !tempoOwnerCurrent(c)) {
            if (tempoPreview === c) tempoPreview = null
            reservation?.finished = true
            reservation?.let { withContext(NonCancellable) { owner.releaseTempo(it) { !released && epoch == c.epoch && arrangement?.revision == c.schedule && c.callerCurrent() } } }
            return null
        }
        publishTempo(c, c.state)
        return lease
    }
    internal fun previewTempo(lease: TempoPreviewLease, revision: Long, bpm: Double, glideMs: Long): Boolean {
        val c = tempoPreview ?: return false
        if (c.lease != lease || c.closed || !tempoOwnerCurrent(c) || revision <= c.state.revision ||
            !bpm.isFinite() || bpm !in 10.0..600.0 || bpm / lease.source.sourceBpm !in 0.8..1.5 || glideMs !in 0..10_000) return false
        publishTempo(c, c.state.copy(revision = revision, desiredTag = 0, desiredBpm = bpm, phase = TempoPreviewPhase.Preparing, message = null))
        c.latest = bpm to glideMs
        if (c.pump?.isActive != true) c.pump = lifetime.launch {
            while (!c.closed && tempoOwnerCurrent(c)) {
                val next = c.latest ?: break
                c.latest = null
                val request = c.state.revision
                val tag = owner.liveTempo(c.schedule, instance(lease.target.occurrence) ?: break,
                    lease.source.sourceBpm, next.first, next.second, c.reservation ?: break) { !c.closed && tempoOwnerCurrent(c) && c.state.revision == request }
                if (c.closed || !tempoOwnerCurrent(c)) break
                if (c.state.revision == request) publishTempo(c, c.state.copy(desiredTag = tag ?: 0,
                    phase = if (tag == null) TempoPreviewPhase.Refused else TempoPreviewPhase.Preparing,
                    message = if (tag == null) "Live BPM refused. No BPM was saved. Try another value or Cancel." else null))
            }
        }
        return true
    }
    private fun observeTempo(snapshot: NativeCallbackSnapshot) {
        val c = tempoPreview ?: return
        if (!tempoOwnerCurrent(c)) { retireTempo("Preview retired because its source, account or transport changed."); return }
        val tag = c.state.desiredTag
        if (tag == 0L) return
        val deck = snapshot.decks.singleOrNull { it.identity == instance(c.lease.target.occurrence) && it.generation == c.schedule }
        if (snapshot.scheduleRevision != c.schedule) return
        if (snapshot.tempoRefused == tag) publishTempo(c, c.state.copy(phase = TempoPreviewPhase.Refused,
            message = "Native rendering refused this BPM. No BPM was saved. Cancel to restore."))
        else if (snapshot.tempoApplied == tag && deck?.tempoGeneration == tag && deck.effectiveBpm.isFinite()) {
            val reached = kotlin.math.abs(deck.effectiveBpm - c.state.desiredBpm) < 0.00001
            val phase = if (reached && !c.closed) TempoPreviewPhase.Applied else c.state.phase
            publishTempo(c, c.state.copy(appliedTag = tag, appliedBpm = deck.effectiveBpm, phase = phase))
        }
    }
    private suspend fun awaitTempo(c: CapturedTempo): Boolean = withTimeoutOrNull(8_000) {
        while (tempoOwnerCurrent(c)) {
            if (c.state.phase == TempoPreviewPhase.Refused) return@withTimeoutOrNull false
            if (c.state.desiredTag > 0 && c.state.appliedTag == c.state.desiredTag &&
                kotlin.math.abs(c.state.appliedBpm - c.state.desiredBpm) < 0.00001) return@withTimeoutOrNull true
            delay(20)
        }
        false
    } ?: false
    /** Close is revocable by Cancel while waiting for native receipt, never by late motion. */
    internal fun saveTempo(lease: TempoPreviewLease, revision: Long, commit: suspend (Double, () -> Boolean) -> TimelineDocument?,
        done: (TimelineDocument?) -> Unit) {
        val completed = java.util.concurrent.atomic.AtomicBoolean(false)
        val reply: (TimelineDocument?) -> Unit = { if(completed.compareAndSet(false,true)) done(it) }
        val c = tempoPreview
        if (c == null || c.lease != lease || c.closed || c.state.revision != revision || !tempoOwnerCurrent(c)) { reply(null); return }
        // Drain the one latest target before closing motion. No coroutine cancellation owns cleanup.
        tempoDeadline(c) { reply(null) }
        c.closed = true
        val pendingTarget = c.latest; c.latest = null
        c.terminal = lifetime.launch {
            c.pump?.join()
            if (!tempoOwnerCurrent(c) || c.state.phase == TempoPreviewPhase.Restoring) { reply(null); return@launch }
            if (pendingTarget != null || c.state.desiredTag == 0L) {
                val target = pendingTarget ?: (c.state.desiredBpm to 0L)
                val tag = owner.liveTempo(c.schedule, instance(lease.target.occurrence) ?: 0,
                    lease.source.sourceBpm, target.first, target.second, requireNotNull(c.reservation)) { tempoOwnerCurrent(c) && c.state.phase != TempoPreviewPhase.Restoring }
                publishTempo(c, c.state.copy(desiredTag = tag ?: 0, phase = if (tag == null) TempoPreviewPhase.Refused else TempoPreviewPhase.Saving))
            } else publishTempo(c, c.state.copy(phase = TempoPreviewPhase.Saving))
            if (!awaitTempo(c) || c.state.phase == TempoPreviewPhase.Restoring) {
                if (tempoPreview === c && c.state.phase != TempoPreviewPhase.Restoring) {
                    c.deadline?.cancel(); c.closed = false; publishTempo(c, c.state.copy(phase = TempoPreviewPhase.Refused, message = "BPM was not saved. Native application did not complete. Cancel to restore."))
                }
                reply(null); return@launch
            }
            val accepted = commit(c.state.desiredBpm) { tempoPreview === c && tempoOwnerCurrent(c) && c.state.phase == TempoPreviewPhase.Saving }
            if (accepted != null && tempoPreview === c && tempoOwnerCurrent(c)) {
                // No suspension between the durable write and identity adoption.
                // This capability may now release headroom, never restore audio.
                c.reservation?.finished = true
                c.reservation?.let { reservation -> lifetime.launch {
                    owner.releaseTempo(reservation) { tempoOwnerCurrent(c) }
                } }
                durablePerformanceDocument = accepted
                performanceIdentity = lease.target.identity.copy(revision = accepted.revision)
                publishTempo(c, c.state.copy(phase = TempoPreviewPhase.Saved, message = "BPM saved. Playback continues."))
                c.deadline?.cancel(); tempoPreview = null
                reply(accepted)
            } else {
                c.deadline?.cancel(); c.closed = false; publishTempo(c, c.state.copy(phase = TempoPreviewPhase.Applied, message = "BPM is live only. Save failed; prior saved arrangement is unchanged. Retry or Cancel to restore.")); reply(null)
            }
        }
        c.terminal?.invokeOnCompletion { cause -> if (cause != null) reply(null) }
    }
    internal fun cancelTempo(lease: TempoPreviewLease, done: (Boolean) -> Unit = {}) {
        val completed = java.util.concurrent.atomic.AtomicBoolean(false)
        val reply: (Boolean) -> Unit = { if(completed.compareAndSet(false,true)) done(it) }
        val c = tempoPreview
        if (c == null || c.lease != lease) { reply(false); return }
        if (c.state.phase == TempoPreviewPhase.Restoring) { reply(false); return }
        c.closed = true; c.latest = null
        c.terminal?.cancel() // Cancel revokes a waiting Save before it may publish or persist.
        publishTempo(c, c.state.copy(revision = c.state.revision + 1, desiredTag = 0, desiredBpm = lease.originBpm,
            phase = TempoPreviewPhase.Restoring, message = "Restoring accepted BPM…"))
        tempoDeadline(c) { reply(false) }
        lifetime.launch {
            c.pump?.join()
            val tag = c.reservation?.let { owner.restoreTempo(it) { tempoOwnerCurrent(c) && tempoPreview === c && c.state.phase == TempoPreviewPhase.Restoring } }
            if (tempoPreview !== c) { reply(false); return@launch }
            publishTempo(c, c.state.copy(desiredTag = tag ?: 0))
            val restored = tag != null && awaitTempo(c)
            c.reservation?.finished = true
            if (tempoPreview === c) {
                publishTempo(c, c.state.copy(phase = if (restored) TempoPreviewPhase.Restored else TempoPreviewPhase.Retired,
                    message = if (restored) "Accepted BPM restored." else "Restore did not complete. Saved arrangement is unchanged; playback may retain the live BPM."))
                c.deadline?.cancel(); tempoPreview = null
            }
            reply(restored)
        }
    }
    private fun tempoDeadline(c: CapturedTempo, complete: () -> Unit) {
        c.deadline?.cancel()
        c.deadline = lifetime.launch {
            delay(10_000)
            if (tempoPreview === c) {
                retireTempo("Live BPM completion timed out. Saved arrangement is unchanged; playback may retain the live BPM.")
                complete()
            }
        }
    }
    private fun retireTempo(message: String) {
        val c = tempoPreview ?: return
        c.closed = true; c.latest = null; c.deadline?.cancel(); c.terminal?.cancel()
        c.reservation?.finished = true
        publishTempo(c, c.state.copy(phase = TempoPreviewPhase.Retired, message = message))
        tempoPreview = null
        c.reservation?.let { reservation -> lifetime.launch {
            owner.releaseTempo(reservation) { !released && epoch == c.epoch && arrangement?.revision == c.schedule && c.callerCurrent() }
        } }
    }
    internal fun cancelOwnedTempo() { tempoPreview?.let { cancelTempo(it.lease) } }

    private var gestureSequence = 0L
    private var lastScratchEvent = 0L
    @Volatile private var scratch: CapturedScratch? = null
    private class CapturedScratch(val lease: ScratchLease, val instance: Long, val epoch: Long, val grants: Map<String, MediaGrant>) {
        @Volatile var terminal = false
        @Volatile var admitted = false
        var event = 0L
    }
    internal suspend fun sourceReturn(identity: ArrangementIdentity, current: () -> Boolean): Pair<String, Long>? {
        val active = arrangement ?: return null
        val generation = epoch
        val snapshot = owner.snapshot { !released && generation == epoch && performanceIdentity == identity && assignmentCurrent() && current() } ?: return null
        if (snapshot.scheduleRevision != active.revision || generation != epoch || !current()) return null
        val global = snapshot.globalPositionMs
        val running = snapshot.decks.firstOrNull { deck ->
            val clip = active.document.clips.getOrNull((deck.identity - 1).toInt())
            clip != null && deck.generation == active.revision && !snapshot.scheduleEnded && deck.ready &&
                deck.sourceFrame.isFinite() && deck.sourceRate > 0 &&
                deck.sourceFrame < minOf(deck.sourceFrames.toDouble(), clip.sourceOutMs * deck.sourceRate / 1000.0) &&
                (deck.playing || deck.tempoGeneration > 0)
        }
        val clip = running?.let { active.document.clips[(it.identity - 1).toInt()] }
            ?: active.document.clips.firstOrNull { global >= it.globalStartMs && global < it.globalEndMs }
        if (clip == null) {
            if (snapshot.scheduleEnded || snapshot.scheduleDurationMs > 0 && global >= snapshot.scheduleDurationMs) {
                val last = active.document.clips.maxByOrNull { it.globalEndMs } ?: return null
                return last.occurrence to last.sourceOutMs
            }
            return null
        }
        val ordinal = active.document.clips.indexOf(clip) + 1L
        val deck = snapshot.decks.singleOrNull { it.identity == ordinal && it.generation == active.revision } ?: return null
        if (!deck.sourceFrame.isFinite() || deck.sourceRate <= 0) return null
        return clip.occurrence to (deck.sourceFrame * 1000.0 / deck.sourceRate).toLong().coerceIn(clip.sourceInMs, clip.sourceOutMs)
    }
    internal fun bindPerformance(identity: ArrangementIdentity) {
        check((durablePerformanceDocument ?: arrangement?.document)?.revision == identity.revision && selected()?.mediaId == identity.install)
        performanceIdentity = identity
    }
    internal fun canPerform(identity: ArrangementIdentity): Boolean = !released && performanceIdentity == identity &&
        !performanceTransportHeld && selectedLoaded && arrangement != null && assignmentCurrent() && desiredSeek == null && playback == Player.STATE_READY
    private fun performanceCurrent(capture: CapturedScratch): Boolean = !released && capture.epoch == epoch &&
        capture.lease.transport == performanceLifetime && performanceIdentity == capture.lease.target.identity &&
        capture.grants.all { (uri, grant) -> grants[uri] === grant && grant.current(graph) } && assignmentCurrent()
    private fun instance(occurrence: String): Long? = arrangement?.document?.clips?.indexOfFirst { it.occurrence == occurrence }
        ?.takeIf { it >= 0 }?.let { it + 1L }
    private fun readyDeck(occurrence: String): PerformanceDeck? = performanceDecks[occurrence]?.takeIf {
        it.target.identity == performanceIdentity && it.ready && it.sourcePositionMs.isFinite() && it.rate.isFinite()
    }
    private fun validEvent(event: Long): Boolean {
        val now = android.os.SystemClock.uptimeMillis() * 1_000_000L
        return event > 0 && event > lastScratchEvent && event <= now + 1_000_000L && now - event <= 2_000_000_000L
    }
    internal fun beginScratch(target: PerformanceTarget, eventNanos: Long, current: () -> Boolean, done: (ScratchLease?) -> Unit) {
        if (!current() || !canPerform(target.identity) || scratch != null || tempoPreview != null || !validEvent(eventNanos)) return done(null)
        val deck = readyDeck(target.occurrence) ?: return done(null)
        if (deck.keylock || deck.scratching || performanceDecks.values.any { it.syncReferenceOccurrence == target.occurrence && it.syncState !in listOf(LiveSyncState.Off, LiveSyncState.Failed) }) return done(null)
        val nativeInstance = instance(target.occurrence) ?: return done(null)
        check(gestureSequence < Long.MAX_VALUE)
        val lease = ScratchLease(target, ++gestureSequence, java.util.UUID.randomUUID().toString(), performanceLifetime)
        val capture = CapturedScratch(lease, nativeInstance, epoch, arrangementGrants.toMap()).also { it.event = eventNanos }
        scratch = capture; lastScratchEvent = eventNanos
        owner.offerScratch(1, nativeInstance, lease.id, eventNanos, 0.0, { performanceCurrent(capture) && !capture.terminal && current() }) { accepted ->
            capture.admitted = accepted
            if (accepted && scratch === capture && !capture.terminal && performanceCurrent(capture) && current()) done(lease)
            else { if (scratch === capture) revokePerformance(); done(null) }
        }
    }
    internal fun moveScratch(lease: ScratchLease, rate: Double, eventNanos: Long): Boolean {
        val capture = scratch ?: return false
        if (capture.lease != lease || capture.terminal || !capture.admitted || !performanceCurrent(capture) ||
            !rate.isFinite() || rate !in -8.0..8.0 || !validEvent(eventNanos) || eventNanos <= capture.event) return false
        capture.event = eventNanos; lastScratchEvent = eventNanos
        owner.offerScratch(2, capture.instance, lease.id, eventNanos, rate, { performanceCurrent(capture) && !capture.terminal })
        return true
    }
    internal fun finishScratch(lease: ScratchLease, eventNanos: Long, cancel: Boolean): Boolean {
        val capture = scratch ?: return false
        if (capture.lease != lease || capture.terminal || !performanceCurrent(capture)) return false
        val now = android.os.SystemClock.uptimeMillis() * 1_000_000L
        if (eventNanos > now + 1_000_000L) return false
        // Terminals express causal cleanup, not motion. Equal-ms Up/coroutine Cancel
        // must follow the last accepted Move even when its physical event is old.
        val terminalEvent = if (validEvent(eventNanos) && eventNanos > capture.event) eventNanos
            else maxOf(now, lastScratchEvent + 1, capture.event + 1)
        if (!validEvent(terminalEvent)) return false
        capture.terminal = true; lastScratchEvent = terminalEvent
        // Dispatch still checks captured lifetime, not the mutable active-gesture pointer.
        owner.offerScratch(if (cancel) 4 else 3, capture.instance, lease.id, terminalEvent, 0.0, { performanceCurrent(capture) }) { accepted ->
            if (scratch === capture) {
                if (!accepted && performanceCurrent(capture)) revokePerformance()
                else scratch = null
            }
        }
        return true
    }
    /** Called synchronously at transport/lifecycle admission, before queued JNI can resume. */
    internal fun revokePerformance() {
        retireTempo("Preview retired by transport or playback lifecycle. Saved arrangement is unchanged.")
        val capture = scratch
        scratch = null; capture?.terminal = true
        performanceLifetime++
        if (capture != null) {
            val event = maxOf(android.os.SystemClock.uptimeMillis() * 1_000_000L, capture.event + 1)
            lastScratchEvent = maxOf(lastScratchEvent, event)
            // Reliable cancellation targets only this native immutable schedule. Never a successor.
            owner.offerScratch(4, capture.instance, capture.lease.id, event, 0.0,
                { !released && epoch == capture.epoch && arrangement != null })
        }
    }
    internal suspend fun syncIncoming(identity: ArrangementIdentity, reference: String, incoming: String, beats: Int,
        referenceGrid: QualifiedLiveGrid, incomingGrid: QualifiedLiveGrid, qualified: () -> Boolean = { true }, current: () -> Boolean): Boolean {
        if (!current() || !canPerform(identity) || reference == incoming || scratch != null || tempoPreview != null || incoming in syncQualifications) return false
        val a = readyDeck(reference) ?: return false
        val b = readyDeck(incoming) ?: return false
        if (a.keylock || b.keylock || a.scratching || b.scratching || a.rate <= 0 || a.syncState in listOf(LiveSyncState.Pending, LiveSyncState.Rejoining, LiveSyncState.ScratchSuspended)) return false
        val document = arrangement?.document ?: return false
        val ca = document.clips.singleOrNull { it.occurrence == reference } ?: return false
        val cb = document.clips.singleOrNull { it.occurrence == incoming } ?: return false
        if (!referenceGrid.valid(ca.sourceDurationMs, beats) || !incomingGrid.valid(cb.sourceDurationMs, beats)) return false
        val ratio = a.rate * referenceGrid.bpm / incomingGrid.bpm
        if (!ratio.isFinite() || ratio !in 0.25..4.0) return false
        // Native rejects cycles too; retain a cheap exact occurrence check here.
        var next: String? = reference
        val seen = mutableSetOf(incoming)
        while (next != null) { if (!seen.add(next)) return false; next = performanceDecks[next]?.syncReferenceOccurrence }
        val generation = epoch; val lifetime = performanceLifetime
        val nativeIncoming = instance(incoming) ?: return false
        val nativeReference = instance(reference) ?: return false
        // Claim before suspending: neither another controller nor an unobserved
        // native ACK may reconfigure this installed incoming.
        val capture = CapturedSync(qualified)
        syncQualifications[incoming] = capture
        val accepted = owner.sync(nativeIncoming, nativeReference, beats, referenceGrid, incomingGrid) {
            current() && qualified() && generation == epoch && lifetime == performanceLifetime && canPerform(identity)
        }
        if (epoch != generation || syncQualifications[incoming] !== capture) return false
        if (!accepted) syncQualifications.remove(incoming)
        return accepted
    }
    internal fun revokePerformanceTarget(identity: ArrangementIdentity, occurrence: String) {
        if (performanceIdentity == identity) {
            performanceDecks = performanceDecks - occurrence
            scratch?.takeIf { it.lease.target.occurrence == occurrence }?.let { revokePerformance() }
        }
    }
    internal suspend fun unlinkForRetirement(identity: ArrangementIdentity, incoming: String, current: () -> Boolean): Boolean {
        val generation = epoch
        val capture = syncQualifications[incoming] ?: return false
        val accepted = owner.sync(instance(incoming) ?: return false, 0, 0, null, null) {
            !released && generation == epoch && performanceIdentity == identity && syncQualifications[incoming] === capture && assignmentCurrent() && current()
        }
        if (accepted && generation == epoch && syncQualifications[incoming] === capture) capture.unlinkAdmitted = true
        return accepted
    }
    internal suspend fun unlinkIncoming(identity: ArrangementIdentity, incoming: String, current: () -> Boolean): Boolean {
        if (!current() || !canPerform(identity) || readyDeck(incoming) == null) return false
        val generation = epoch; val lifetime = performanceLifetime
        val capture = syncQualifications[incoming] ?: CapturedSync { true }.also { syncQualifications[incoming] = it }
        val accepted = owner.sync(instance(incoming) ?: return false, 0, 0, null, null) {
            current() && generation == epoch && lifetime == performanceLifetime && syncQualifications[incoming] === capture && canPerform(identity)
        }
        if (accepted && generation == epoch && syncQualifications[incoming] === capture) capture.unlinkAdmitted = true
        return accepted
    }
    private fun publishPerformance(snapshot: NativeCallbackSnapshot, active: NativeCallbackArrangement, notify: Boolean = true) {
        val identity = performanceIdentity ?: return
        val clips = active.document.clips
        performanceDecks = snapshot.decks.asSequence().filter { it.identity in 1..clips.size.toLong() && it.generation == active.revision }
            .mapNotNull { deck ->
                val clip = clips[(deck.identity - 1).toInt()]
                if (snapshot.globalPositionMs < clip.globalStartMs || (deck.tempoGeneration == 0L && snapshot.globalPositionMs >= clip.globalEndMs) ||
                    (deck.tempoGeneration > 0L && (snapshot.scheduleEnded || deck.sourceFrame >= minOf(deck.sourceFrames.toDouble(), clip.sourceOutMs * deck.sourceRate / 1000.0))) ||
                    !deck.sourceFrame.isFinite() || !deck.nominalSourceFrame.isFinite() || !deck.rate.isFinite() || deck.sourceRate <= 0 ||
                    deck.syncState !in 0..5 || !deck.syncPhaseErrorFrames.isFinite()) return@mapNotNull null
                val qualification = syncQualifications[clip.occurrence]
                if (qualification != null) {
                    // JNI admission is not an unlink ACK. Only this installed
                    // native Off observation retires the exact obsolete capture.
                    if (qualification.unlinkAdmitted && deck.syncState == 0 && deck.syncReference == 0L && deck.syncBeats == 0)
                        syncQualifications.remove(clip.occurrence)
                    else if (!qualification.qualified()) return@mapNotNull null
                }
                val reference = clips.getOrNull((deck.syncReference - 1).toInt())?.occurrence.takeIf { deck.syncReference > 0 }
                val ready = deck.ready && deck.error == 0 && !deck.preparing
                clip.occurrence to PerformanceDeck(PerformanceTarget(identity, clip.occurrence), deck.sourceFrame * 1000.0 / deck.sourceRate,
                    deck.rate, deck.nominalSourceFrame * 1000.0 / deck.sourceRate, ready, deck.playing, deck.scratching, deck.gesture, deck.heldZero,
                    reference, deck.syncBeats, if (!ready && deck.syncState == 2) LiveSyncState.Failed else LiveSyncState.entries[deck.syncState],
                    deck.syncPhaseErrorFrames, deck.lastMoveEventNanos, deck.lastMoveAppliedNanos, deck.lastMoveSequence,
                    deck.pitchPreserved,deck.processingEpoch,deck.effectiveBpm.takeIf {it.isFinite()&&it>0},deck.tempoGeneration)
            }.take(4).toMap()
        scratch?.let { if (readyDeck(it.lease.target.occurrence) == null) revokePerformance() }
        if (notify) onPerformanceChanged?.invoke()
    }

    private fun done(): ListenableFuture<*> = Futures.immediateVoidFuture()
    private var queueVersion=-1L
    private fun currentScope() = preview?.let { graph.session.previewOwnerCurrent(it.scope) }
        ?: if(queueScope!=null)queueScope?.let(graph.session::current)==true else graph.phoneAudio.current(queueVersion)
    private fun assignmentCurrent() = currentScope() && if (preview != null) true else if (arrangement != null)
        arrangementGrants.isNotEmpty() && arrangementGrants.all { (uri, grant) -> grants[uri] === grant && grant.current(graph) }
        else activeGrant?.let { grants[activeUri] === it && it.current(graph) } == true
    private fun selected() = items.getOrNull(index)
    private fun activeOrder() = if (shuffle) order else items.indices.toList()
    private fun duration(item: MediaItem): Long = durations[item.mediaId]
        ?: (item.mediaMetadata.extras?.getLong("durationMs") ?: 0L).takeIf { it > 0 }
        ?: C.TIME_UNSET
    private fun bounded(item: MediaItem, value: Long): Long {
        // Local metadata duration is a UI hint until a decoded-EOS seal arrives.
        if(grants[item.localConfiguration?.uri.toString()]?.device!=null && item.mediaId !in durations)
            return value.coerceIn(0,24L*60*60*1000)
        val duration = duration(item)
        return if (duration == C.TIME_UNSET) value.coerceAtLeast(0) else value.coerceIn(0, duration)
    }

    /** Pure complete-queue admission precedes any state change, cancellation or IO. */
    internal fun validateQueueMetadata(next:List<MediaItem>)=validate(next)
    private fun validate(next: List<MediaItem>) {
        require(QueuePolicy.acceptsAppend(0,next.size)) // Full metadata only. Native source residency is unchanged.
        require(next.map { it.mediaId }.toSet().size == next.size) { "Occurrence IDs must be distinct" }
        var scope: AccountScope? = null
        var metadataBytes=0L
        next.forEach { item ->
            val rowBytes=QueuePolicy.metadataBytes(item.mediaId,item.mediaMetadata.title?.toString().orEmpty(),item.mediaMetadata.artist?.toString().orEmpty())
            require(rowBytes<=500_000) // Every durable page must be independently representable.
            metadataBytes+=rowBytes
            require(metadataBytes<=QueuePolicy.MAX_METADATA_BYTES)
            require(item.mediaId.isNotBlank())
            val uri = requireNotNull(item.localConfiguration).uri
            require(uri.scheme in setOf("soundq","soundqdevice")) { "Native callback supports ordinary sources only" }
            val grant = requireNotNull(grants[uri.toString()]) { "Source grant required" }
            if(grant.device==null)check(grant.current(graph))
            if(grant.device==null) {
                if (scope == null) scope = grant.scope
                require(scope.accountId == grant.scope.accountId && scope.epoch == grant.scope.epoch)
            }
            val metadata = requireNotNull(item.mediaMetadata.extras)
            if(grant.device==null) {
                require(metadata.getLong("trackId") == grant.track.value)
                PlaybackRef.read(metadata.getString("playbackRef"))?.let {ref->require(ref is PlaybackRef.Server&&ref.endpoint==graph.endpoint.identity&&ref.account==grant.scope.accountId&&ref.trackId==grant.track)}
            }
            else require(uri.scheme=="soundqdevice"&&PlaybackRef.read(metadata.getString("playbackRef"))==grant.device)
            require(metadata.getBoolean("localOnly") == grant.localOnly)
        }
    }

    override fun getState(): State {
        val commandBuilder = Player.Commands.Builder().addAll(
            Player.COMMAND_PLAY_PAUSE, Player.COMMAND_PREPARE, Player.COMMAND_STOP, Player.COMMAND_RELEASE,
            Player.COMMAND_CHANGE_MEDIA_ITEMS, Player.COMMAND_SET_MEDIA_ITEM, Player.COMMAND_GET_TIMELINE,
            Player.COMMAND_GET_CURRENT_MEDIA_ITEM, Player.COMMAND_GET_METADATA, Player.COMMAND_SET_REPEAT_MODE,
            Player.COMMAND_SET_SHUFFLE_MODE, Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM,
            Player.COMMAND_SEEK_TO_MEDIA_ITEM, Player.COMMAND_SEEK_TO_DEFAULT_POSITION,
            Player.COMMAND_SEEK_TO_NEXT, Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM,
            Player.COMMAND_SEEK_TO_PREVIOUS, Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM,
            Player.COMMAND_GET_VOLUME, Player.COMMAND_SET_VOLUME, Player.COMMAND_GET_AUDIO_ATTRIBUTES,
        )
        if (preview != null) commandBuilder.removeAll(
            Player.COMMAND_SEEK_TO_MEDIA_ITEM, Player.COMMAND_SEEK_TO_DEFAULT_POSITION, Player.COMMAND_SEEK_TO_NEXT,
            Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM, Player.COMMAND_SEEK_TO_PREVIOUS, Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM)
        val commands = commandBuilder.build()
        fun qualifyNaturalProjection(state: State): State {
            val projection = pendingNaturalProjection ?: return state
            if (items.any(projection::matches)) {
                if (!graph.session.takeRadioFrameProjection(projection.grant.scope, projection.reservation))
                    return State.Builder().setAvailableCommands(commands).build()
            } else graph.session.unregisterRadioFrame(projection.reservation)
            pendingNaturalProjection = null
            return state
        }
        val rows = items.map { item ->
            val duration = duration(item)
            MediaItemData.Builder(item.mediaId).setMediaItem(item).setIsSeekable(true)
                .setDurationUs(if (duration == C.TIME_UNSET) C.TIME_UNSET else Math.multiplyExact(duration, 1000)).build()
        }
        val base = State.Builder().setAvailableCommands(commands).setPlaylist(rows)
            .setPlayWhenReady(intent, Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
            .setPlaybackSuppressionReason(if (intent && !acknowledgedPlaying && playback == Player.STATE_READY)
                Player.PLAYBACK_SUPPRESSION_REASON_TRANSIENT_AUDIO_FOCUS_LOSS else Player.PLAYBACK_SUPPRESSION_REASON_NONE)
            .setPlaybackState(playback).setIsLoading(playback == Player.STATE_BUFFERING)
            .setPlayerError(error).setRepeatMode(if (preview == null) repeat else Player.REPEAT_MODE_OFF)
            .setShuffleModeEnabled(preview == null && shuffle).setVolume(volume)
            // Accepted listening pace only (controllers extrapolate source position with it).
            // COMMAND_SET_SPEED_AND_PITCH is not offered: requests use the receipted service command.
            .setPlaybackParameters(PlaybackParameters((listeningSpeed()?.takeIf { it.unavailable == null }?.accepted ?: 1.0).toFloat()))
            .setAudioAttributes(AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_MUSIC).build())
        acknowledgedSeekPosition?.let { base.setPositionDiscontinuity(Player.DISCONTINUITY_REASON_SEEK, it) }
        if (acknowledgedSeekPosition == null) acknowledgedPausePosition?.let {
            // Keep the final correction separate from a user Seek.
            base.setPositionDiscontinuity(Player.DISCONTINUITY_REASON_INTERNAL, it)
        }
        acknowledgedSeekPosition = null
        acknowledgedPausePosition = null
        if (items.isNotEmpty()) {
            // Passing Long here makes SimpleBasePlayer extrapolate. Always use a constant supplier.
            val fixed = position
            base.setCurrentMediaItemIndex(index).setContentPositionMs(PositionSupplier { fixed })
                .setContentBufferedPositionMs(PositionSupplier { fixed }).setTotalBufferedDurationMs(PositionSupplier { 0 })
            val built = base.build()
            val sounding = performanceDecks.values.filter { it.playing }.map { it.target.occurrence }.toSet()
            val metadataDocument = arrangement?.document
            val metadata = if (metadataDocument != null && sounding.isNotEmpty()) arrangementMetadata(
                metadataDocument.clips.filter { it.occurrence in sounding }.map { clip ->
                    val names = arrangementSourceItems.firstOrNull { it.mediaId == clip.occurrence }?.mediaMetadata
                    ArrangementMetadataClip(clip.occurrence, names?.title?.toString()?.takeIf { it.isNotBlank() } ?: clip.title,
                        names?.artist?.toString().orEmpty(), 0, Long.MAX_VALUE)
                }, position)
            else metadataDocument?.arrangementMetadata(position) { occurrence ->
                arrangementSourceItems.firstOrNull { it.mediaId == occurrence }?.mediaMetadata?.let {
                    it.title?.toString().orEmpty() to it.artist?.toString().orEmpty()
                }
            }
            // Publish genuine current metadata without replacing the installed row, UID, URI or grants.
            val currentMetadata = metadata?.let { built.currentMetadata.buildUpon().setTitle(it.title).setArtist(it.artist).build() }
                ?: built.currentMetadata
            return qualifyNaturalProjection(built.buildUpon().setPlaylist(TraversalTimeline(built.timeline, activeOrder()), built.currentTracks, currentMetadata).build())
        }
        return qualifyNaturalProjection(base.build())
    }

    /** Acquire/probe a frozen candidate without changing the accepted selection. */
    internal suspend fun prepareArrangement(document: TimelineDocument, sourceItems: List<MediaItem>, current: () -> Boolean): NativeCallbackArrangement {
        validate(sourceItems)
        check(preparedArrangement == null)
        val captured = sourceItems.associate { it.localConfiguration!!.uri.toString() to grants.getValue(it.localConfiguration!!.uri.toString()) }
        val preparationEpoch = epoch
        fun valid() = !released && epoch == preparationEpoch && current() && captured.all { (uri, grant) -> grants[uri] === grant && grant.current(graph) }
        val revision = ++nativeScheduleRevision
        var candidate: NativeCallbackArrangement? = null
        // Settle the prior ordinary acquisition before reserving aggregate bytes.
        tail?.join()
        check(valid() && ordinaryRetirementDrained)
        // Apply may beat the periodic route-error observation. Retire the old
        // play intent before reopening, so preparing a new draft cannot replay
        // the previously accepted graph on its next healthy READY snapshot.
        val beforeRecovery = owner.snapshot(::valid)
        check(valid())
        if (beforeRecovery == null || beforeRecovery.error != 0) failOutput()
        check(owner.recoverOutput(::valid)) { "Audio output could not be reopened" }
        check(valid())
        outputUnavailable = false; error = null
        val budget = NativeCallbackArrangement.MAX_ENCODED_BYTES - owner.retainedBytes()
        try {
            withContext(NonCancellable + Dispatchers.IO) { candidate = NativeCallbackArrangement.prepare(document, revision, sourceItems, source, budget, ::valid) }
            currentCoroutineContext().ensureActive()
            check(valid())
            check(withContext(NonCancellable) { owner.prepareSchedule(requireNotNull(candidate), revision, ::valid) })
            currentCoroutineContext().ensureActive()
            check(valid())
            return requireNotNull(candidate).also { preparedArrangement = it }
        } catch (failure: Throwable) {
            withContext(NonCancellable) { owner.discardSchedule() }
            withContext(NonCancellable + Dispatchers.IO) { candidate?.close() }
            throw failure
        }
    }
    internal suspend fun discardArrangement(candidate: NativeCallbackArrangement) {
        if (preparedArrangement === candidate) {
            preparedArrangement = null
            withContext(NonCancellable) { owner.discardSchedule() }
            withContext(NonCancellable + Dispatchers.IO) { candidate.close() }
        }
    }
    /** Service commits the single synthetic row only after full encoded/extent admission. */
    internal fun installArrangement(candidate: NativeCallbackArrangement, item: MediaItem, sourceItems: List<MediaItem>) {
        check(preparedArrangement === candidate)
        val captured = sourceItems.associate { it.localConfiguration!!.uri.toString() to grants.getValue(it.localConfiguration!!.uri.toString()) }
        retireSelection()
        preparedArrangement = null
        arrangement = candidate; arrangementGrants = captured; arrangementSourceItems = sourceItems.toList()
        items = listOf(item); order = listOf(0); index = 0; position = 0; intent = false
        queueScope = captured.values.first().scope
        durations[item.mediaId] = candidate.document.clips.maxOf { it.globalEndMs }
        error = null; playback = Player.STATE_BUFFERING
        val generation = epoch
        val predecessor = tail
        preparing.incrementAndGet()
        val job = lifetime.launch(start = CoroutineStart.LAZY) {
            var transferred = false
            try {
                predecessor?.join()
                check(!released && epoch == generation && assignmentCurrent())
                if (!ordinaryRetirementDrained) { fail("Previous audio source could not be released"); return@launch }
                transferred = true
                check(withContext(NonCancellable) { owner.installSchedule(candidate) { !released && epoch == generation && assignmentCurrent() } })
                check(epoch == generation && assignmentCurrent())
                selectedLoaded = true
                // Seek may have arrived while the predecessor's decoder-release
                // receipt held installation. Forward it only to this generation.
                desiredSeek?.let(::seekNative)
                withContext(NonCancellable) { owner.arrangement(7, (volume * 1_000_000).toLong()) { !released && epoch == generation } }
                // READY arrives from the native graph and all target-active binding receipts.
            } catch (_: CancellationException) { }
            catch (_: Exception) { if (epoch == generation) { retireSelection(); fail("Arrangement could not be installed") } }
            finally {
                if (!transferred) { withContext(NonCancellable) { owner.discardSchedule() }; withContext(NonCancellable + Dispatchers.IO) { candidate.close() } }
                if (epoch == generation) { pending = null; if (!released) invalidateState() }
            }
        }
        job.invokeOnCompletion { preparing.decrementAndGet() }
        pending = job; tail = job; job.start()
        invalidateState()
    }

    fun <T> restoringShuffle(enabled: Boolean, action: () -> T): T {
        check(restoredShuffle == null)
        restoredShuffle = enabled
        return try { action() } finally { restoredShuffle = null }
    }

    override fun handleSetMediaItems(mediaItems: List<MediaItem>, startIndex: Int, startPositionMs: Long): ListenableFuture<*> {
        return admitNaturalCommand(NaturalCommand.Set) { applySetMediaItems(mediaItems, startIndex, startPositionMs, it) }
    }

    private fun applySetMediaItems(mediaItems: List<MediaItem>, startIndex: Int, startPositionMs: Long, replay: NaturalCommands?): ListenableFuture<*> {
        val next = mediaItems.toList()
        validate(next)
        val selected = if (startIndex == C.INDEX_UNSET) 0 else startIndex
        require(next.isEmpty() || selected in next.indices)
        retireSelection(replay = replay)
        preview = null
        previewQueueTransient = false
        items = next
        if (next.isEmpty()) intent = false
        index = selected
        position = next.getOrNull(index)?.let { bounded(it, if (startPositionMs == C.TIME_UNSET) 0 else startPositionMs) } ?: 0
        queueVersion=graph.session.version()
        queueScope = next.firstOrNull()?.localConfiguration?.uri?.toString()?.let { grants[it]?.takeIf {g->g.device==null}?.scope }
        order = traversalFor(next, index, restoredShuffle == true)
        modeRestored = restoredShuffle != null && restoredShuffle != shuffle
        durations.keys.retainAll(next.map { it.mediaId }.toSet())
        playback = Player.STATE_IDLE
        error = null
        return done()
    }

    /** Revocation is synchronous. The old acquisition then joins before any successor is admitted. */
    private fun retireSelection(natural:Boolean=false, forPreview:Boolean=false, park:ParkedCursor?=null,
        keepPending: Boolean = false, keepPark: Boolean = false, replay: NaturalCommands? = null, keepSpare: Boolean = false) {
        awaitingCatalog = false
        if (!natural && !forPreview && !keepPending) previewPreparation?.input?.cancel()
        if (!keepPark) restoredPark = null
        val needsHandoffPause = forPreview && selectedLoaded
        val retiringArrangement = arrangement
        previewStartFence = null
        // A deck waiting for its download reports an error once that download is canceled, and a
        // failed deck cannot confirm its Pause. Replacing a preview cancels it after the Pause.
        if (!needsHandoffPause) preview?.input?.cancel()
        retireSpeedRequest(); observedSpeed = null; reconcileNaturalSpeedOn = null
        if(!natural)journal.freeze()
        cancelSuccessor(natural=natural)
        revokePerformance()
        performanceIdentity = null; durablePerformanceDocument = null; syncQualifications.clear(); performanceDecks = emptyMap(); onPerformanceChanged?.invoke()
        advanceSelectionEpoch(epoch + 1, replay)
        // Decoder debt can still be owed after the prior selection dropped retainedSuccessor.
        val radioRetirement = acceptedNaturalGrants
        retainedSuccessor = null
        successorJob?.cancel()
        transportRevision++
        pending?.cancel()
        pending = null
        selectedLoaded = false
        activeGrant = null
        activeUri = null
        ordinaryPlayAlongRevision = null
        growingSource = null
        playAlongOverlap = false
        publishPlayAlongSource()
        arrangement = null
        arrangementGrants = emptyMap()
        arrangementSourceItems = emptyList()
        acknowledgedPlaying = false
        desiredSeek = null
        submittedSeek = null
        cueApplication = null
        acknowledgedSeekPosition = null
        pausePosition = null; acknowledgedPausePosition = null
        val retirement = epoch
        val retiringPreview = preview
        val retiringNatural = radioRetirement?.takeIf { it.incomingDraining && retiringPreview == null }?.candidate
        val retiringDeck=ordinaryDeck;val retiringIdentity=ordinaryIdentity
        val predecessor = tail
        val precedingRetirement = selectionRetirementTail
        val startFence = if (forPreview) CompletableDeferred<Boolean>().also { previewStartFence = it } else null
        // While Prepare is only waiting, the native assignment has not changed.
        // Share its unresolved or successful attempt; only a later retirement
        // admitted after an actual refusal may retry the same assignment.
        val inherited = ordinaryRetirement?.takeIf {
            !forPreview && retiringPreview == null && retiringArrangement == null &&
                it.assignment == retiringIdentity && it.receipt?.fullyDrained != false
        }
        val attempt = if (retiringPreview == null && inherited == null)
            OrdinaryRetirement(retiringIdentity).also { ordinaryRetirement = it } else null
        val cleanup = lifetime.launch(start = CoroutineStart.LAZY) {
            precedingRetirement?.join()
            if (predecessor !== precedingRetirement) predecessor?.join()
            if (unprojectedCutCloseAfter != null) { startFence?.complete(false); return@launch }
            if (inherited != null) {
                if (inherited.receipt?.fullyDrained != true && !released && epoch == retirement)
                    fail("Audio source could not be released")
                return@launch
            }
            var pauseAccepted = !needsHandoffPause
            if (needsHandoffPause && owner.pauseForHandoff(retiringDeck, retiringIdentity)) {
                val cursor = withTimeoutOrNull(2_000) {
                    var acknowledged: Long? = null
                    while (acknowledged == null) {
                        val snap = owner.snapshot { true }
                        if (snap != null && snap.error != 0) break
                        val d = snap?.decks?.getOrNull(retiringDeck)
                        if (d != null && d.identity == retiringIdentity && d.generation == retiringIdentity &&
                            d.error == 0 && !d.playing && d.handoffPaused && d.sourceRate > 0 && d.positionMs >= 0) {
                            acknowledged = d.positionMs
                        } else delay(10)
                    }
                    acknowledged
                }
                pauseAccepted = cursor != null
                if (park != null && cursor != null) {
                    park.acknowledgePause(cursor)
                    if (!released && restoredPark === park && position != cursor) {
                        position = cursor
                        acknowledgedPausePosition = cursor
                        invalidateState()
                    }
                }
            } else if (!forPreview) {
                if (retiringNatural == null) owner.controlDeck(retiringDeck,2) {true}
                else {
                    // A Stop/Pause may already have obtained this exact post-block ACK.
                    val state = owner.snapshot { true }
                    if (state?.error != 0 || state.decks.getOrNull(retiringNatural.deck)
                            ?.acknowledgesHandoffPause(retiringNatural.identity) != true) pauseNaturalDeck(retiringNatural)
                }
            }
            retiringPreview?.input?.cancel()
            if (forPreview || retiringPreview != null) journal.retire() else {
                var final = owner.snapshot { true }
                if (retiringNatural == null) withTimeoutOrNull(2_000) {
                    while (final?.decks?.getOrNull(retiringDeck)?.let { it.identity == retiringIdentity && it.playing } == true) {
                        delay(10); final = owner.snapshot { true }
                    }
                }
                journal.finalCursor(final)
            }
            val drained = if (retiringPreview != null) owner.unloadDeck(retiringDeck) else {
                val receipt = if (keepSpare) {
                    val releasedDeck = owner.unloadDeck(retiringDeck)
                    NativeCallbackOwner.UnloadReceipt(releasedDeck, if (releasedDeck) setOf(retiringDeck) else emptySet())
                } else owner.unload()
                if (receipt.fullyDrained) {
                    retiringSuccessors = 0
                    settleNaturalGrantPair(radioRetirement)
                } else receipt.releasedOrdinaryDecks.forEach { settleNaturalGrantSlot(radioRetirement, it) }
                checkNotNull(attempt).receipt = receipt
                receipt.fullyDrained
            }
            // Outage/refusal restores paused at the explicitly degraded entry
            // checkpoint. Drain proves custody only, never authorizes Play.
            startFence?.complete(pauseAccepted && drained)
            if (!drained && !released && epoch == retirement) fail("Audio source could not be released")
        }
        selectionRetirementTail = cleanup
        tail = cleanup
        cleanup.start()
    }

    private fun clearQueue(replay: NaturalCommands? = null) {
        discardUnprojectedNatural()
        retireSelection(replay = replay)
        preview = null
        previewQueueTransient = false
        items = emptyList(); order = emptyList(); index = 0; position = 0
        queueScope = null; intent = false; playback = Player.STATE_IDLE; error = null
        durations.clear()
    }

    override fun handlePrepare(): ListenableFuture<*> {
        return admitNaturalCommand(NaturalCommand.Prepare) { applyPrepare(it) }
    }

    private fun applyPrepare(replay: NaturalCommands?, allowSavedResume: Boolean = true,
        naturalAdvance: Boolean = false): ListenableFuture<*> {
        if (released || items.isEmpty() || pending != null) return done()
        if (selectedLoaded) { dispatchIntent(recoverOutput = true); return done() }
        if (arrangement != null || preview != null) return done()
        try { validate(items) } catch (_: Exception) { fail("Audio source is no longer available"); return done() }
        val item = requireNotNull(selected())
        val uri = item.localConfiguration!!.uri.toString()
        val grant = grants.getValue(uri)
        activeGrant = grant
        activeUri = uri
        queueScope = if(grant.device==null)grant.scope else null
        advanceSelectionEpoch(maxOf(epoch, sourceSequence) + 2, replay)
        val generation = epoch
        sourceSequence = generation
        val predecessor = tail
        val seekAtPreparation = explicitSeek
        val transportAtPreparation = transportRevision
        val fromPark = restoredPark
        if (outputUnavailable && !naturalAdvance) disconnectedPrepare = generation
        fun current() = !released && generation == epoch && grants[uri] === grant && grant.retained(graph)
        suspend fun awaitAccess() {
            while (current() && grant.saving(graph)) delay(20)
            check(current())
        }
        playback = Player.STATE_BUFFERING
        error = null
        eofCount = 0
        preparing.incrementAndGet()
        val job = lifetime.launch(start = CoroutineStart.LAZY) {
            var file: NativePlaybackSource? = null
            var transferred = false
            try {
                predecessor?.join()
                check(current())
                if (!ordinaryRetirementDrained) {
                    fail("Previous audio source could not be released. Stop playback, then retry.")
                    return@launch
                }
                // A cancellable waiter is not a new physical assignment. Stamp
                // it only after the predecessor's exact drain can no longer be bypassed.
                ordinaryDeck = 0; ordinaryIdentity = generation
                val recovered = owner.recoverOutput(::current)
                if (disconnectedPrepare == generation) disconnectedPrepare = null
                if (!current()) return@launch
                if (!recovered) { failOutput(); return@launch }
                outputUnavailable = false; error = null
                awaitAccess()
                val progressive = position == 0L && fromPark == null && loadSpeed(item) == 1.0
                // Only a typed network failure before custody or native submission
                // can repeat. Keep this one retry inside the demanded Prepare job.
                try {
                    source.receive(item, progressive, ::current) { file = it }
                } catch (failure: SafeFailure) {
                    if (!naturalAdvance || failure.reason != SafeFailure.Reason.Network || grant.device != null ||
                        grant.localOnly || grant.originalOnly || grant.phoneAdmission != null ||
                        item.mediaMetadata.extras?.getString("originalImportOperation") != null ||
                        item.mediaMetadata.extras?.getString("soundqJam") != null) throw failure
                    // Queue edits can revoke speculation without replacing the demanded occurrence.
                    fun retryCurrent() = current() && intent && transportRevision == transportAtPreparation &&
                        selected()?.mediaId == item.mediaId && graph.session.remoteCurrent(grant.scope)
                    awaitAccess()
                    if (!retryCurrent()) throw CancellationException()
                    delay(250)
                    awaitAccess()
                    if (previewPreparation != null || !retryCurrent()) throw CancellationException()
                    source.receive(item, progressive, ::current) { file = it }
                }
                ensureActive()
                awaitAccess()
                val original=file as? NativePlaybackSource.BorrowedOriginal
                val seekAtLoad = explicitSeek
                val noNewSeek = seekAtLoad == seekAtPreparation && pendingClockSeek() == null
                val allowResume = allowSavedResume && fromPark == null && position == 0L && noNewSeek
                // Exit restores the completed position, but that decoder is gone.
                // A fresh Prepare must replay, not load another deck at EOF.
                val initialPosition = when {
                    fromPark?.ended == true && restoredPark === fromPark && noNewSeek -> 0L
                    allowResume && original != null -> journal.initialResume(original, grant, ordinaryDeck)
                    else -> position
                }
                if(initialPosition!=position){position=initialPosition;acknowledgedSeekPosition=initialPosition}
                transferred = true
                val accepted = withContext(NonCancellable) { owner.load(requireNotNull(file), generation, generation, initialPosition, ::current, loadSpeed(item)) }
                check(current())
                check(accepted)
                val resumeStarted = bindJournal(item,grant,requireNotNull(file),ordinaryDeck,generation,allowResume&&explicitSeek==seekAtPreparation,::current)
                awaitAccess()
                if (restoredPark === fromPark) restoredPark = null
                selectedLoaded = true
                ordinaryPlayAlongRevision = (file as? NativePlaybackSource.OwnedTemporary)?.playAlongRevision
                growingSource = file as? NativePlaybackSource.Growing
                // A seek back to the load cursor is already satisfied unless bookmark
                // restoration started a new traversal while the deck was loading.
                val stillAtLoad = !resumeStarted && position == initialPosition
                val clockSeek = pendingClockSeek()
                if (clockSeek != null) {
                    clockSeek.loadedAtTarget = stillAtLoad && initialPosition == clockSeek.target
                    desiredSeek = clockSeek.target.takeUnless { clockSeek.loadedAtTarget }
                } else if (explicitSeek == seekAtLoad || stillAtLoad) desiredSeek = null
                withContext(NonCancellable) { owner.control(7, volume.toDouble(), ::current) }
                // Play is deferred one main turn so existing focus listener can reject it first.
                dispatchIntent(generation)
            } catch (failure: Exception) {
                if (failure !is CancellationException && current()) {
                    fail(if (grant.device != null || item.mediaMetadata.extras?.getString("originalImportOperation") != null)
                        "Audio source could not be prepared. Check Local audio access or choose the file again."
                    else "Audio source could not be prepared. Try again when the server is available.")
                }
                // load() takes custody before it can refuse. A lost grant is not
                // authority to publish an error, but still owes that exact drain.
                if (generation == epoch && !released && transferred && !selectedLoaded) {
                    intent = false
                    playback = Player.STATE_IDLE
                    retireSelection()
                    invalidateState()
                }
            } finally {
                if (disconnectedPrepare == generation) disconnectedPrepare = null
                if (!transferred) withContext(NonCancellable + Dispatchers.IO) { file?.let {owner.releaseUnborrowed(it)} }
                if (generation == epoch) {
                    pending = null
                    if (!selectedLoaded && playback == Player.STATE_BUFFERING) {
                        intent = false
                        playback = Player.STATE_IDLE
                    }
                    if (!released) invalidateState()
                }
            }
        }
        job.invokeOnCompletion { preparing.decrementAndGet() }
        pending = job
        tail = job
        job.start()
        return done()
    }

    private suspend fun awaitDeckReady(
        slot: Int, identity: Long, current: () -> Boolean, nativeCurrent: () -> Boolean = current,
        source: NativePlaybackSource? = null,
    ): NativeCallbackDeck {
        val input = source as? NativePlaybackSource.Growing
        var ready: NativeCallbackDeck? = null
        suspend fun observe() {
            check(current())
            val snapshot = checkNotNull(owner.snapshot(nativeCurrent))
            check(snapshot.error == 0)
            val d = snapshot.decks.getOrNull(slot)
            if (d != null && d.identity == identity && d.generation == identity) {
                check(d.error == 0)
                if (d.ready && !d.preparing && d.sourceRate > 0) ready = d
            }
            if (ready == null) delay(20)
        }
        // A large ID3 tag can require several distinct prefix reads before the
        // first frame. Bound them together, not as a fresh timeout per read.
        withTimeoutOrNull(300_000) {
            while (ready == null) {
                if (input?.waitingForFile == true) {
                    // The worker may already be fetching ahead of playable PCM.
                    observe()
                } else {
                    withTimeoutOrNull(15_000) {
                        do { observe() } while (ready == null && input?.waitingForFile != true)
                    } ?: throw DeckReadinessExpired()
                }
            }
        } ?: throw DeckReadinessExpired()
        return checkNotNull(ready)
    }

    /** True once a bookmark traversal started, even if a newer seek superseded it before acknowledgement. */
    private suspend fun bindJournal(item:MediaItem,grant:MediaGrant,file:NativePlaybackSource,slot:Int,identity:Long,allowResume:Boolean,current:()->Boolean,journalCurrent:()->Boolean=current): Boolean {
        val resumeRevision = seekRevision
        val ready=awaitDeckReady(slot,identity,current,source=file)
        while (grant.saving(graph)) { check(current()); delay(20) }
        check(current())
        val resume=try {journal.bind(item,grant,file,ready,slot,journalCurrent)}catch(failure:Exception){if(grant.device!=null||file is NativePlaybackSource.BorrowedOriginal)throw failure else {check(current());return false}}
        if(allowResume && resumeRevision == seekRevision && resume > 0 && file !is NativePlaybackSource.BorrowedOriginal) {
            journal.fenceSeek(slot)
            check(journal.beginSeek(slot,2,ready.naturalEnd?.count ?: 0))
            val accepted = owner.controlDeck(slot, 3, resume.toDouble()) { resumeRevision == seekRevision && current() }
            if (resumeRevision != seekRevision) return true
            check(current() && accepted)
            val acknowledged = withTimeout(8000) {
                while (resumeRevision == seekRevision) {
                    check(current())
                    val next = owner.snapshot(current)?.decks?.getOrNull(slot)
                    if (next != null && next.identity == identity && next.generation == identity && next.ready &&
                        next.traversalRevision > ready.traversalRevision && kotlin.math.abs(next.positionMs - resume) <= 250)
                        return@withTimeout next
                    delay(20)
                }
                null
            } ?: return true
            if (resumeRevision != seekRevision || !current()) return true
            journal.acknowledgeSeek(slot,acknowledged.traversalRevision,acknowledged.positionMs)
            if(slot==ordinaryDeck){position=acknowledged.positionMs;acknowledgedSeekPosition=position}
            return true
        }
        return false
    }

    private fun recoveryCurrent(batch: OutputRecoveryBatch): Boolean {
        if (released || batch.generation != epoch || !selectedLoaded || outputRecovery !== batch || error !== batch.error) return false
        val scope = queueScope
        val grant = activeGrant
        if (preview != null || arrangement != null || scope == null || grant == null || grant.device != null) return assignmentCurrent()
        // Reopening the existing route does not authorize Play. Preserve the actual
        // recovery result during a same-account save; admitPlay waits for access.
        return synchronized(graph.session) {
            assignmentCurrent() || (grants[activeUri] === grant && grant.saving(graph) &&
                graph.session.discoveryReadState(scope) is DiscoveryReadState.Saving)
        }
    }

    private fun settleRecovery(batch: OutputRecoveryBatch): Boolean {
        if (--batch.pending != 0 || outputRecovery !== batch) return false
        val valid = recoveryCurrent(batch)
        outputRecovery = null
        val attempt = batch.lastAttempt ?: return false // every request was refused before JNI
        if (!valid) return false
        // Reconcile the retained source against the last actual owner outcome. A later
        // reopen by a different caller can obsolete this result, but cannot grant Play.
        if (owner.latestOutputRecovery?.ready != true) { failOutput(); return false }
        outputUnavailable = false; error = null
        if (playback == Player.STATE_IDLE) playback = Player.STATE_BUFFERING
        return attempt.ready
    }

    private fun naturalPauseOwed(generation: Long): Boolean = naturalCommands?.let { batch ->
        batch.generation == generation && batch.transport?.startsPlayback == false
    } == true

    private fun dispatchIntent(generation: Long = epoch, recoverOutput: Boolean = false, firstOrdinaryPlay: (() -> Boolean)? = null) {
        val revision = transportRevision
        val batch = if (recoverOutput) {
            val retained = outputRecovery?.takeIf { it.generation == generation && it.error === error }
            (retained ?: OutputRecoveryBatch(generation, revision, error)).also {
                it.revision = revision
                it.pending++
                outputRecovery = it
            }
        } else null
        lifetime.launch(start = CoroutineStart.UNDISPATCHED) {
            var recovered = false
            val playing: Boolean
            val ordinary = preview == null && arrangement == null
            // The automatic command must still own the first Play after the outgoing
            // Pause and route recovery. Later explicit transport has its own authority.
            val firstPlay = if (intent) preview?.firstPlayCurrent?.also { preview?.firstPlayCurrent = null } else null
            val identity = ordinaryIdentity
            val traversal = seekRevision
            val grant = activeGrant
            val uri = activeUri
            fun live() = !released && generation == epoch && revision == transportRevision && selectedLoaded
            fun refusedFirstPlay() {
                if (firstOrdinaryPlay != null && live() && !firstOrdinaryPlay()) {
                    intent = false
                    invalidateState()
                }
            }
            // Saving can start after Main dispatch. Suspend only before the owner
            // enters JNI, then revalidate the same assignment and transport intent.
            suspend fun admitPlay(): Boolean {
                if (grant == null || uri == null) return false
                fun ownsPlay() = live() && intent && !naturalPauseOwed(generation) && identity == ordinaryIdentity &&
                    traversal == seekRevision && activeGrant === grant && grants[uri] === grant && firstOrdinaryPlay?.invoke() != false
                if (grant.device != null) return ownsPlay() && assignmentCurrent()
                while (true) {
                    synchronized(graph.session) {
                        if (!ownsPlay()) return false
                        if (!grant.saving(graph)) return assignmentCurrent()
                    }
                    delay(20)
                }
            }
            try {
                yield()
                if (!live()) return@launch
                playing = intent && (ordinary || assignmentCurrent())
                if (batch != null && playing && ordinary && !admitPlay()) return@launch
                if (playing && preview != null && previewStartFence?.await() == false) {
                    if (!released && generation == epoch && revision == transportRevision) fail("Preview audio output could not be prepared")
                    return@launch
                }
                // Pause/Seek revoke transport, not completed recovery of the retained source.
                if (batch != null) owner.recoverOutput({ recoveryCurrent(batch) && batch.revision == revision }) {
                    batch.lastAttempt = it
                }
            } finally {
                // Settle the latest native attempt, not the latest admitted request:
                // a skipped sibling must not erase a genuine outcome.
                if (batch != null) recovered = settleRecovery(batch)
            }
            if ((batch != null && !recovered) || outputUnavailable) return@launch
            val current = {
                !released && generation == epoch && revision == transportRevision && (!playing ||
                    intent && assignmentCurrent() && !naturalPauseOwed(generation))
            }
            if (playing && ordinary) {
                if (!admitPlay()) return@launch refusedFirstPlay()
            } else if (!current()) return@launch
            if (desiredSeek != null) { seekNative(requireNotNull(desiredSeek)); return@launch }
            if (playing) cueApplication?.let { it.resumeRevision = revision; return@launch }
            if (arrangement != null && intent && playback != Player.STATE_READY) return@launch
            val accepted = when {
                arrangement != null -> owner.arrangement(if (playing) 1 else 2, current = current)
                playing && ordinary -> owner.playOrdinary(ordinaryDeck, identity, revision, traversal, ::admitPlay) ?: return@launch refusedFirstPlay()
                playing && firstPlay != null -> owner.controlDeck(ordinaryDeck, 1) { current() && firstPlay() }
                else -> owner.controlDeck(ordinaryDeck, if (playing) 1 else 2, current = current)
            }
            if (!accepted && generation == epoch && revision == transportRevision && !naturalPauseOwed(generation)) {
                if (firstPlay != null && !firstPlay()) {
                    finishDiscoveryPreview(keepPending = true)
                    return@launch
                }
                val state = owner.snapshot { !released && generation == epoch && revision == transportRevision }
                if (released || generation != epoch || revision != transportRevision) return@launch
                if (state?.error != 0) failOutput() else fail("Audio output refused transport")
            }
        }
    }

    override fun handleSetPlayWhenReady(playWhenReady: Boolean): ListenableFuture<*> {
        return admitNaturalCommand(if (playWhenReady) NaturalCommand.Play else NaturalCommand.Pause) { applySetPlayWhenReady(playWhenReady, it) }
    }

    private fun applySetPlayWhenReady(playWhenReady: Boolean, replay: NaturalCommands?): ListenableFuture<*> {
        if (awaitingCatalog) {
            // EOF stopped this deck. Pause keeps the station selected, and the next Play
            // requests a fresh validated handoff rather than replaying the ended deck.
            transportRevision++
            intent = playWhenReady && currentScope()
            playback = if (intent) Player.STATE_BUFFERING else Player.STATE_READY
            return done()
        }
        if (playWhenReady && preview != null && downloadFailed()) { fail(PREVIEW_STOPPED); return done() }
        // Set → Play → Prepare can record intent while the old deck is still
        // draining. Prepare still needs the receipt before any native load.
        // Only a settled refusal blocks Play when no Prepare owns the intent.
        if (playWhenReady && !selectedLoaded && pending == null && ordinaryRetirementRefused) return done()
        cancelNaturalSuccessor()
        if (preview == null || !playWhenReady) previewPreparation?.input?.cancel()
        if (preview == null) {
            if (playWhenReady) previewQueueTransient = false
            if(playWhenReady!=intent)journal.transportIntent(playWhenReady)
        }
        revokePerformance()
        if (!playWhenReady && arrangement != null) { performanceTransportHeld = true; performanceDecks = emptyMap() }
        transportRevision++
        pausePosition = if (!playWhenReady && selectedLoaded) position else null
        intent = playWhenReady && items.isNotEmpty() && currentScope()
        if (intent && playback == Player.STATE_ENDED) {
            applySeek(index, 0, Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM, replay)
        }
        dispatchIntent(recoverOutput = playWhenReady)
        return done()
    }

    override fun handleStop(): ListenableFuture<*> {
        return admitNaturalCommand(NaturalCommand.Stop) { applyStop(it) }
    }

    private fun applyStop(replay: NaturalCommands?): ListenableFuture<*> {
        if (preview != null) { finishDiscoveryPreview(); return done() }
        // A stopped synthetic row has no ordinary source capability. Restore the
        // exact authorized originals paused; service timeline observation retires
        // accepted arrangement metadata. Native bytes still drain via old owner.
        val sources = arrangementSourceItems.takeIf { arrangement != null && assignmentCurrent() }
        intent = false
        retireSelection(keepPark = true, replay = replay)
        if (sources != null) {
            items = sources; index = 0; position = 0
            order = traversalFor(items, index)
            durations.keys.retainAll(items.map { it.mediaId }.toSet())
        }
        playback = Player.STATE_IDLE
        error = null
        return done()
    }

    override fun handleRelease(): ListenableFuture<*> {
        if (released) return done()
        intent = false
        playback = Player.STATE_IDLE
        released = true
        accountJob.cancel()
        if (graph.listeningPreferences.beforeQueuedFrameChange === withdrawQueuedNaturalFrame) graph.listeningPreferences.beforeQueuedFrameChange = null
        if (graph.crossfadePreferences.beforeChange === withdrawQueuedNaturalFrame) graph.crossfadePreferences.beforeChange = null
        discardUnprojectedNatural()
        val forcedClose = unprojectedCutCloseAfter
        if (forcedClose == null) retireSelection() else journal.freeze()
        val predecessor = forcedClose ?: tail
        val preparingPreview = previewPreparation
        lifetime.launch {
            predecessor?.join()
            preparingPreview?.drained?.await()
            val radioRetirement = acceptedNaturalGrants
            owner.close()
            // Closing the JNI handle alone is insufficient: this receipt also covers borrowed storage destruction.
            if (owner.released.getNow(false)) settleNaturalGrantPair(radioRetirement)
            if (owner.released.getNow(false)) retiringUnprojectedCut?.let(::settleUnprojectedCut)
            lifetime.cancel()
        }
        return done()
    }

    override fun handleSetRepeatMode(repeatMode: Int): ListenableFuture<*> {
        return admitNaturalCommand(NaturalCommand.Mode) { applySetRepeatMode(repeatMode) }
    }

    private fun applySetRepeatMode(repeatMode: Int): ListenableFuture<*> {
        if (preview == null) { previewQueueTransient = false; cancelSuccessor(); repeat = repeatMode }
        return done()
    }
    override fun handleSetShuffleModeEnabled(shuffleModeEnabled: Boolean): ListenableFuture<*> {
        return admitNaturalCommand(NaturalCommand.Mode) { applySetShuffleModeEnabled(shuffleModeEnabled) }
    }

    private fun applySetShuffleModeEnabled(shuffleModeEnabled: Boolean): ListenableFuture<*> {
        if (preview != null) return done()
        previewQueueTransient = false
        cancelSuccessor()
        if (shuffle != shuffleModeEnabled) {
            shuffle = shuffleModeEnabled
            if (!modeRestored) order = traversalFor(items, index)
        }
        modeRestored = false
        return done()
    }
    @Suppress("OVERRIDE_DEPRECATION")
    override fun handleSetVolume(volume: Float): ListenableFuture<*> {
        this.volume = volume
        val generation = epoch
        lifetime.launch { if (arrangement == null) {
            owner.controlDeck(ordinaryDeck, 7, volume.toDouble()) { !released && generation == epoch }
            successor?.let { c -> owner.controlDeck(if (ordinaryDeck == c.deck) c.outgoingDeck else c.deck, 7, volume.toDouble()) { !released && generation == epoch && successor === c } }
        }
            else owner.arrangement(7, (volume * 1_000_000).toLong()) { !released && generation == epoch } }
        return done()
    }

    private fun mutate(next: List<MediaItem>, nextOrder: List<Int>, fallback: Int, replay: NaturalCommands?, preserveCurrent: Boolean = true): ListenableFuture<*> {
        validate(next)
        previewQueueTransient = false
        cancelSuccessor()
        if (next.isEmpty()) { clearQueue(replay); return done() }
        val previous = selected()?.mediaId
        val retained = if (preserveCurrent) next.indexOfFirst {
            it.mediaId == previous && it.localConfiguration == selected()?.localConfiguration
        } else -1
        val needsPreparation = selectedLoaded || pending != null || playback != Player.STATE_IDLE
        if (retained < 0) retireSelection(replay = replay)
        items = next
        order = nextOrder
        index = if (retained >= 0) retained else fallback.coerceIn(next.indices)
        queueScope = grants.getValue(next.first().localConfiguration!!.uri.toString()).let { if (it.device == null) it.scope else null }
        if (retained < 0) { position = 0; playback = Player.STATE_IDLE; error = null; if (needsPreparation) applyPrepare(replay) }
        durations.keys.retainAll(next.map { it.mediaId }.toSet())
        return done()
    }

    override fun handleAddMediaItems(insertionIndex: Int, mediaItems: List<MediaItem>): ListenableFuture<*> {
        val playNext = mediaItems.isNotEmpty() && mediaItems.all { it.mediaMetadata.extras?.getBoolean("playNext") == true }
        val manual = mediaItems.isNotEmpty() && mediaItems.all { it.mediaMetadata.extras?.getBoolean("manual") == true }
        return admitNaturalCommand(NaturalCommand.Edit) { replay ->
            // Adding while a preview is paused returns to the queue. The controller's index counted only the preview.
            val leavingPreview = preview != null && !intent && mediaItems.isNotEmpty()
            // Refuse a queue that cannot take the addition before the song is given up for it.
            if (leavingPreview) preview?.let { validate(it.queue.items + mediaItems) }
            // Publishing before the insert would drop the new row's grant as unused.
            if (leavingPreview) finishDiscoveryPreview(publish = false)
            val at = if (playNext && (replay != null || leavingPreview)) (index + 1).coerceAtMost(items.size)
                else if (leavingPreview || (replay != null && manual))
                    QueuePolicy.manualInsert(items.map { it.mediaMetadata.extras?.getBoolean("manual") == true }, index)
                else insertionIndex
            val prioritizePlayNext = playNext && (replay == null || retainedSuccessor?.let {
                it.natural === replay.preparation && it.deck == ordinaryDeck && it.identity == ordinaryIdentity
            } == true)
            applyAddMediaItems(at, mediaItems, replay, prioritizePlayNext, manual)
        }
    }

    private fun applyAddMediaItems(insertionIndex: Int, mediaItems: List<MediaItem>, replay: NaturalCommands?,
        prioritizePlayNext: Boolean, manual: Boolean): ListenableFuture<*> {
        if (preview != null || mediaItems.isEmpty()) return done()
        val next = items.toMutableList().apply { addAll(insertionIndex, mediaItems) }
        val nextOrder = NativeCallbackTraversal.insert(order, insertionIndex, mediaItems.size, index,
            manual,
            mediaItems.all { it.mediaMetadata.extras?.getString("origin") == "Continuation" },
            items.indices.filter { items[it].mediaMetadata.extras?.getBoolean("manual") == true }.toSet(), shuffle,
            prioritizePlayNext = prioritizePlayNext)
        return mutate(next, nextOrder, 0, replay)
    }
    private fun traversalFor(rows: List<MediaItem>, current: Int, shuffled: Boolean = shuffle): List<Int> {
        if (!shuffled) return rows.indices.toList()
        return NativeCallbackTraversal.permutation(rows.size, current, random) {
            rows[it].mediaMetadata.extras?.getBoolean("manual") == true
        }
    }
    private fun rebuilt(next: List<MediaItem>, fallback: Int): List<Int> {
        val selected = next.indexOfFirst { it.mediaId == selected()?.mediaId }.takeIf { it >= 0 } ?: fallback
        return traversalFor(next, selected)
    }
    override fun clearSessionQueue() {
        // Preserve ordinary removal (including preview cancellation) unless replay owns the queue.
        if (naturalCommands?.let(::ownsNaturalCommands) == true || successor?.natural?.let(::naturalCommitWon) == true)
            setMediaItems(emptyList())
        else clearMediaItems()
    }

    override fun handleRemoveMediaItems(fromIndex: Int, toIndex: Int): ListenableFuture<*> {
        return admitNaturalCommand(NaturalCommand.Edit) { applyRemoveMediaItems(fromIndex, toIndex, it) }
    }

    private fun applyRemoveMediaItems(fromIndex: Int, toIndex: Int, replay: NaturalCommands?): ListenableFuture<*> {
        if (preview != null) { if (fromIndex == 0 && toIndex == 1) finishDiscoveryPreview(); return done() }
        val next = items.toMutableList().apply { subList(fromIndex, toIndex).clear() }
        return mutate(next, rebuilt(next, fromIndex), fromIndex, replay, index !in fromIndex until toIndex)
    }
    override fun handleMoveMediaItems(fromIndex: Int, toIndex: Int, newIndex: Int): ListenableFuture<*> {
        return admitNaturalCommand(NaturalCommand.Edit) { applyMoveMediaItems(fromIndex, toIndex, newIndex, it) }
    }

    private fun applyMoveMediaItems(fromIndex: Int, toIndex: Int, newIndex: Int, replay: NaturalCommands?): ListenableFuture<*> {
        if (preview != null) return done()
        val next = items.toMutableList().apply { val moved = subList(fromIndex, toIndex).toList(); subList(fromIndex, toIndex).clear(); addAll(newIndex, moved) }
        return mutate(next, rebuilt(next, 0), 0, replay)
    }
    override fun handleReplaceMediaItems(fromIndex: Int, toIndex: Int, mediaItems: List<MediaItem>): ListenableFuture<*> {
        return admitNaturalCommand(NaturalCommand.Edit) { applyReplaceMediaItems(fromIndex, toIndex, mediaItems, it) }
    }

    private fun applyReplaceMediaItems(fromIndex: Int, toIndex: Int, mediaItems: List<MediaItem>, replay: NaturalCommands?): ListenableFuture<*> {
        if (preview != null) return done()
        val next = items.toMutableList().apply { subList(fromIndex, toIndex).clear(); addAll(fromIndex, mediaItems) }
        // One row for another keeps its turn, in a shuffled queue too.
        val sameTurns = mediaItems.size == toIndex - fromIndex
        return mutate(next, if (sameTurns) order else rebuilt(next, fromIndex), fromIndex, replay, index !in fromIndex until toIndex)
    }

    override fun handleSeek(mediaItemIndex: Int, positionMs: Long, seekCommand: Int): ListenableFuture<*> {
        val next = seekCommand == Player.COMMAND_SEEK_TO_NEXT || seekCommand == Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM
        val previous = seekCommand == Player.COMMAND_SEEK_TO_PREVIOUS || seekCommand == Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM
        if (!next && !previous)
            return admitNaturalCommand(NaturalCommand.Seek) { applySeek(mediaItemIndex, positionMs, seekCommand, it) }
        // Media3 resolves traversal (including Previous's restart threshold) at
        // admission. Keep that occurrence or INDEX_UNSET across publication.
        val occurrence = mediaItemIndex.takeIf { it in 0 until mediaItemCount }?.let { getMediaItemAt(it).mediaId }
        return admitNaturalCommand(NaturalCommand.Seek) { replay ->
            val target = if (occurrence == null) C.INDEX_UNSET else items.indexOfFirst { it.mediaId == occurrence }
            val committed = retainedSuccessor
            if (next && target == index && replay != null && committed != null && committed.natural === replay.preparation &&
                committed.deck == ordinaryDeck && committed.identity == ordinaryIdentity) done()
            else applySeek(target, positionMs, seekCommand, replay)
        }
    }

    private fun applySeek(mediaItemIndex: Int, positionMs: Long, seekCommand: Int, replay: NaturalCommands?): ListenableFuture<*> {
        if (items.isEmpty()) return done()
        if (preview != null) {
            awaitingCatalog = false
            // Only within the song. The parked queue keeps its own cursor and history.
            if (seekCommand == Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM && positionMs != C.TIME_UNSET) {
                transportRevision++
                submittedSeek = null
                bounded(items[index], positionMs).let { desiredSeek = it; seekNative(it) }
                dispatchIntent()
            }
            return done()
        }
        cancelNaturalSuccessor() // Includes a manual Next that finds no visible successor.
        previewPreparation?.input?.cancel()
        restoredPark = null
        previewQueueTransient = false
        explicitSeek++;journal.fenceSeek(ordinaryDeck)
        val next = when (seekCommand) {
            Player.COMMAND_SEEK_TO_NEXT, Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM,
            Player.COMMAND_SEEK_TO_PREVIOUS, Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM ->
                mediaItemIndex.takeUnless { it == C.INDEX_UNSET } ?: return done()
            else -> if (mediaItemIndex == C.INDEX_UNSET) index else mediaItemIndex
        }
        require(next in items.indices)
        cueApplication = null
        cancelSuccessor()
        retirePerformanceTransport()
        pausePosition = null
        val target = bounded(items[next], if (positionMs == C.TIME_UNSET || seekCommand in listOf(Player.COMMAND_SEEK_TO_NEXT, Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM, Player.COMMAND_SEEK_TO_PREVIOUS, Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM)) 0 else positionMs)
        transportRevision++
        seekRevision++
        submittedSeek = null
        if (next == index) {
            if (playback == Player.STATE_ENDED) playback = if (selectedLoaded) Player.STATE_READY else Player.STATE_IDLE
            desiredSeek = target
            if (!selectedLoaded) {
                if (arrangement == null) position = target
            } else seekNative(target)
            dispatchIntent()
        } else {
            val prepare = selectedLoaded || pending != null || playback != Player.STATE_IDLE
            retireSelection(replay = replay)
            index = next; position = target; playback = Player.STATE_IDLE; error = null
            // Media3 passes an explicit zero for a Previous restart, and
            // TIME_UNSET for previous-item navigation. A deferred restart may
            // need to reload the old occurrence, but must not restore its bookmark.
            if (prepare) applyPrepare(replay, allowSavedResume = seekCommand != Player.COMMAND_SEEK_TO_PREVIOUS || positionMs != 0L)
        }
        return done()
    }

    /** A cue never enters generic handleSeek: that path cancels peers and retires
     * command/journal intent before the native FIFO can accept a seek. */
    internal suspend fun seekPlayAlongClock(index: Int, target: Long, source: SelectedPlayAlongSource,
        current: () -> Boolean, ownerCurrent: () -> Boolean, onAdmitted: () -> Unit): Boolean {
        fun mayAdmit() = !released && error == null && this.index == index && !seekAwaitingObservation() &&
            !cueReserved && canSeekPlayAlong(source) && current()
        if (!mayAdmit()) return false
        val staged = withTimeoutOrNull(8_000) {
            tail?.join()
            mayAdmit() && journal.stageCueSeek(ordinaryDeck)
        } == true
        if (!staged || !mayAdmit()) return false

        // Every arm has Main-owned successor custody, continuously through its
        // unassign ACK. Claim against that same owner before crossing to JNI;
        // no new successor can arm between this check and the Seek's receipt.
        val grant = activeGrant ?: return false
        val uri = activeUri ?: return false
        val generation = epoch; val transport = transportRevision; val seek = seekRevision
        val slot = ordinaryDeck; val identity = ordinaryIdentity
        val position = bounded(items[index], target)
        val request = currentCoroutineContext().job
        fun assignmentOwnsSeek() = !released && generation == epoch && seek == seekRevision &&
            grants[uri] === grant && grant.current(graph)
        var receipt: ClockSeekReceipt? = null
        cueReserved = true
        try {
            // Once entered, carry a positive FIFO receipt back to Main even if
            // the caller leaves. Cancellation before native entry isn't admission.
            withContext(NonCancellable) {
                val sequence = owner.seek(slot, identity, position) {
                    request.isActive && transport == transportRevision && assignmentOwnsSeek() && ownerCurrent()
                }
                if (sequence == 0L) return@withContext
                if (assignmentOwnsSeek() && slot == ordinaryDeck && identity == ordinaryIdentity) {
                    // A newer Pause/Play owns transport, but cannot unsubmit this
                    // Seek. Record its source traversal without restoring old intent.
                    if (transport == transportRevision) {
                        previewPreparation?.input?.cancel()
                        restoredPark = null; previewQueueTransient = false
                        pausePosition = null
                        // Preserve accepted-cue restart semantics without publishing the target early.
                        if (playback == Player.STATE_ENDED) playback = Player.STATE_READY
                        receipt = ClockSeekReceipt(generation, ++transportRevision, position)
                    }
                    explicitSeek++; seekRevision++
                    journal.beginAdmittedCueSeek(slot,seekRevision+2)
                    // The renderer can reach EOF before Main observes it. Retain
                    // current Play independently of Main's sampled playback state.
                    cueApplication = CueApplication(sequence, position, receipt, receipt?.revision?.takeIf { intent })
                }
                onAdmitted()
            }
            val accepted = receipt ?: return false
            return withTimeoutOrNull(8_000) {
                while (!accepted.acknowledged && cueApplication?.presentation === accepted &&
                    accepted.revision == transportRevision && error == null && !released) delay(10)
                accepted.acknowledged
            } ?: false
        } finally {
            cueReserved = false
        }
    }

    private class ClockSeekReceipt(val generation: Long, val revision: Long, val target: Long) {
        data class Handoff(val generation: Long, val revision: Long, val index: Int)
        var loadedAtTarget = false
        var acknowledged = false
        var handoff: Handoff? = null
    }
    private var clockSeekReceipt:ClockSeekReceipt?=null
    private fun pendingClockSeek(): ClockSeekReceipt? = clockSeekReceipt?.takeIf {
        it.generation == epoch && it.revision == transportRevision
    }

    private fun acknowledgeClockSeek(target: Long): ClockSeekReceipt? =
        pendingClockSeek()?.takeIf { !it.acknowledged && it.target == target }?.also { it.acknowledged = true }

    /** One indexed seek, retaining play intent. Completion requires a latched native
     * cursor receipt, not command admission, controller masking or a later moving cursor. */
    internal suspend fun seekClock(index:Int,target:Long,current:()->Boolean):Boolean {
        if (!current() || index !in 0 until mediaItemCount) return false
        val occurrence = getMediaItemAt(index).mediaId
        var applied: ClockSeekReceipt? = null
        var appliedIndex = -1
        val effect = admitNaturalCommand(NaturalCommand.Seek) { replay ->
            val at = items.indexOfFirst { it.mediaId == occurrence }
            if (at >= 0 && current() && !released && preview == null) {
                applySeek(at, target, Player.COMMAND_SEEK_TO_MEDIA_ITEM, replay)
                if (!selectedLoaded && pending == null && playback == Player.STATE_IDLE) applyPrepare(replay)
                appliedIndex = at
                applied = ClockSeekReceipt(epoch, transportRevision, bounded(items[at], target))
                clockSeekReceipt = applied
                invalidateState()
            }
            done()
        }
        val settled = CompletableDeferred<Unit>()
        effect.addListener({ settled.complete(Unit) }, Runnable::run)
        return try {
            settled.await()
            if (effect.isCancelled || runCatching { Futures.getDone(effect) }.isFailure) return false
            val receipt = applied ?: return false
            fun owns(): Boolean {
                val handoff = receipt.handoff
                return current() && !released && error == null && epoch == (handoff?.generation ?: receipt.generation) &&
                    transportRevision == (handoff?.revision ?: receipt.revision) && this.index == (handoff?.index ?: appliedIndex)
            }
            withTimeoutOrNull(8_000) {
                while (owns()) {
                    if (receipt.acknowledged) return@withTimeoutOrNull true
                    delay(10)
                }
                false
            } ?: false
        } finally {
            effect.cancel(false) // Withdraw an unapplied replay if the clock coroutine was cancelled.
            if (clockSeekReceipt === applied) clockSeekReceipt = null
        }
    }

    private fun seekNative(target: Long,naturalRepeat:Boolean=false) {
        if (submittedSeek == target) return
        val generation = epoch
        val revision = ++seekRevision
        submittedSeek = target
        submittedSeekSequence = 0
        val journalDeck=ordinaryDeck;val identity=ordinaryIdentity;val journalStamp=journal.stamp(journalDeck)
        lifetime.launch {
            val current = { !released && generation == epoch && revision == seekRevision && assignmentCurrent() }
            if(naturalRepeat&&!journal.fenceNaturalRepeat(journalDeck,journalStamp,current)){if(generation==epoch&&revision==seekRevision)submittedSeek=null;return@launch}
            if(arrangement==null&&!journal.beginSeek(ordinaryDeck,revision+2,eofCount)){if(generation==epoch&&revision==seekRevision)submittedSeek=null;return@launch}
            if (arrangement != null) {
                val accepted = owner.arrangement(3, target, current)
                if (!accepted && generation == epoch && revision == seekRevision) submittedSeek = null
                return@launch
            }
            tail?.join()
            val sequence = owner.seek(journalDeck, identity, target, current)
            if (generation == epoch && revision == seekRevision) {
                submittedSeekSequence = sequence
                if (sequence == 0L) submittedSeek = null
            }
        }
    }

    private fun downloadFailed() = (growingSource as? ServerAudioTransfer)?.failed == true

    private fun fail(message: String) {
        if (released) return
        if (preview != null) { finishDiscoveryPreview(message, keepPending = true); return }
        if (selectedLoaded) retireSelection()
        intent = false; acknowledgedPlaying = false; playback = Player.STATE_IDLE
        error = PlaybackException(message, null, PlaybackException.ERROR_CODE_IO_UNSPECIFIED)
        invalidateState()
    }

    /** A route error is not a source-release receipt. Keep selection and cursor. */
    private fun failOutput(snapshot: NativeCallbackSnapshot? = null) {
        if (released) return
        revokeNaturalSuccessor() // retain a winning token even if its snapshot has not arrived
        if (!outputUnavailable) {
            revokePerformance()
            performanceTransportHeld = true; performanceDecks = emptyMap()
            transportRevision++
        }
        outputUnavailable = true
        intent = false; acknowledgedPlaying = false; playback = Player.STATE_IDLE
        submittedSeek = null
        error = PlaybackException("Audio output is unavailable. Press Play to retry.", null, PlaybackException.ERROR_CODE_IO_UNSPECIFIED)
        if (snapshot == null || !observeNaturalReceipt(snapshot)) invalidateState()
    }

    /** Publish the final native Pause cursor once, not each in-flight moving poll. */
    private fun acknowledgePausePosition(ready: Boolean) {
        val before = pausePosition ?: return
        if (intent || acknowledgedPlaying || !ready || seekAwaitingObservation()) return
        pausePosition = null
        // Media3 ignores inferred changes under 1000 ms and stops periodic
        // session position updates while paused. This is not a user Seek.
        if (position != before) acknowledgedPausePosition = position
    }

    private fun observe(snapshot: NativeCallbackSnapshot?) {
        try { observePlayback(snapshot) } finally { publishPlayAlongSource() }
    }

    private fun observePlayback(snapshot: NativeCallbackSnapshot?) {
        if (released) return
        pendingNaturalProjection?.let { projection ->
            if (items.none(projection::matches)) discardUnprojectedNatural()
            else if (graph.session.radioFrameReadiness(projection.grant.scope, projection.reservation) == RemoteReadiness.Retired) {
                // A same-epoch failed save and retry may coalesce at the auth observer.
                // Dispose only the exact never-published radio occurrence.
                discardUnprojectedNatural()
                intent = false; retireSelection(); playback = Player.STATE_IDLE; invalidateState()
                return
            }
        }
        // While an explicit selection drains the old deck, its already observed disconnect
        // may be reported again. A new fault during healthy playback still stops transport.
        val recovering = outputRecovery != null || disconnectedPrepare == epoch
        if (drainRetiredNaturalCut(snapshot)) {
            if ((snapshot == null || snapshot.error != 0) && !recovering) failOutput() else invalidateState()
            return
        }
        if (snapshot == null || snapshot.error != 0) {
            // A queued old-route observation cannot cancel fresh explicit intent
            // while its serialized recovery is waiting to start or settle.
            if (!recovering) failOutput(snapshot)
            return
        }
        // Healthy observation alone never resumes an interrupted intent.
        if (outputUnavailable) { observeNaturalReceipt(snapshot); return }
        val activeArrangement = arrangement
        if (activeArrangement != null) {
            if (!selectedLoaded || snapshot.scheduleRevision != activeArrangement.revision) return
            if (!assignmentCurrent()) { intent = false; retireSelection(); playback = Player.STATE_IDLE; invalidateState(); return }
            // Per-instance decode/missing-page failures remain visible in native diagnostics.
            // The shared clock and healthy peers continue; a late binding rejoins its phase.
            if (performanceTransportHeld && desiredSeek == null && snapshot.decks.none { it.scratching || it.syncState != 0 }) performanceTransportHeld = false
            // Build the deck projection before exposing an Applied tempo receipt.
            // Both belong to this same native snapshot, never adjacent polls.
            if (!performanceTransportHeld) publishPerformance(snapshot, activeArrangement, notify = false)
            observeTempo(snapshot)
            if (!performanceTransportHeld) onPerformanceChanged?.invoke()
            acknowledgedPlaying = snapshot.schedulePlaying
            position = snapshot.globalPositionMs
            if (snapshot.scheduleDurationMs > 0) selected()?.let { durations[it.mediaId] = snapshot.scheduleDurationMs }
            val target = desiredSeek
            val acknowledgedTarget = target?.let { if (snapshot.scheduleDurationMs > 0) minOf(it, snapshot.scheduleDurationMs) else it }
            if (target != null && submittedSeek == target && snapshot.scheduleReady && kotlin.math.abs(position-requireNotNull(acknowledgedTarget)) <= 1) {
                desiredSeek = null; submittedSeek = null
                // Small acknowledged seeks may be below SimpleBasePlayer's
                // inferred-discontinuity threshold. Publish the native cursor
                // explicitly so MediaController cannot retain its older position.
                acknowledgedSeekPosition = position
                if (intent) dispatchIntent()
            }
            val wasReady = playback == Player.STATE_READY
            playback = if (snapshot.scheduleEnded) Player.STATE_ENDED else if (snapshot.scheduleReady || snapshot.schedulePlaying) Player.STATE_READY else Player.STATE_BUFFERING
            if (!wasReady && playback == Player.STATE_READY && intent && !acknowledgedPlaying && desiredSeek == null) dispatchIntent()
            acknowledgePausePosition(snapshot.scheduleReady)
            // Synthetic graph completion is not a track-listen event.
            invalidateState()
            return
        }
        if (snapshot.speedMax > snapshot.speedMin && (snapshot.speedMin to snapshot.speedMax) != speedBounds) {
            speedBounds = snapshot.speedMin to snapshot.speedMax; reconcileSpeed = true
            speedPreferenceChanged(); onSpeedChanged?.invoke()
        }
        val journalOrdinary = preview == null && !previewQueueTransient
        val seekPending = seekAwaitingObservation()
        if (journalOrdinary && !seekPending) journal.observe(snapshot, allowNatural = intent)
        if (observeSuccessor(snapshot)) return
        val deck = snapshot.decks.getOrNull(ordinaryDeck) ?: return
        if (!selectedLoaded || deck.identity != ordinaryIdentity || deck.generation != ordinaryIdentity) return
        val scope = queueScope
        val detachedStop = naturalCommands?.takeIf { it.unprojectedDrain != null }
        val current = if (preview == null && scope != null && activeGrant?.device == null) {
            // Credential publication cannot split these samples: an ordinary grant
            // refused during Saving is not evidence of retirement after the save.
            synchronized(graph.session) {
                val assigned = assignmentCurrent()
                if (!assigned) {
                    if (previewPreparation != null && graph.session.discoveryReadState(scope) is DiscoveryReadState.Saving) return
                    if (detachedStop == null && activeGrant?.let { grants[activeUri] === it && !it.localOnly && !it.originalOnly } == true &&
                        graph.session.discoveryReadState(scope) is DiscoveryReadState.Saving) return
                    // B is already detached, but this Stop still owns A's retirement
                    // behind B's exact drain. A withheld bearer must not advance its epoch.
                    if (detachedStop != null && ownsNaturalCommands(detachedStop) && detachedStop.pendingStops.any { !it.isDone } &&
                        activeGrant?.let { grants[activeUri] === it } == true &&
                        graph.session.radioRealmReadiness(scope) == RemoteReadiness.Saving) return
                }
                assigned
            }
        } else assignmentCurrent()
        if (!current) {
            if (preview != null) return // account observer restores or discards the parked owner
            intent = false; retireSelection(); playback = Player.STATE_IDLE; invalidateState(); return
        }
        if (downloadFailed()) {
            // A paused song keeps its place on screen. Pressing Play is what reports the lost download.
            if (preview != null && !intent) return
            fail(if (preview != null) PREVIEW_STOPPED else "Audio transfer stopped. Press Play to retry.")
            return
        }
        if (deck.error != 0) { fail("Audio format could not be decoded"); return }
        if (awaitingCatalog) return
        if (deck.sourceFrames > 0 && growingSource != null) {
            ordinaryPlayAlongRevision = growingSource?.playAlongRevision
            growingSource = null
        }
        if (deck.sourceRate > 0 && deck.sourceFrames > 0) selected()?.let { durations[it.mediaId] = deck.durationMs }
        acknowledgedPlaying = deck.playing
        observeSpeed(deck)
        var resumeAfterSeek = false
        var seekEnd = false
        cueApplication?.let { cue ->
            if (deck.ready && deck.appliedSeekSequence == cue.sequence) {
                cueApplication = null
                seekEnd = observeAppliedSeek(deck, cue.target)
                cue.presentation?.takeIf { it.revision == transportRevision }?.acknowledged = true
                if (playback == Player.STATE_ENDED) playback = Player.STATE_READY
                // Resume only the still-current Play intent, and only when the
                // exact ready renderer receipt says the assignment has stopped.
                resumeAfterSeek = !deck.playing && intent && cue.resumeRevision == transportRevision
            }
        }
        val seekTarget = desiredSeek
        // JNI Seek is admission, not cursor ACK. Ignore an older EOF until native cursor arrives.
        val clockSeekAtEnd = if (seekTarget != null && submittedSeek == seekTarget && deck.ready &&
            submittedSeekSequence > 0 && deck.appliedSeekSequence == submittedSeekSequence) {
            desiredSeek = null
            submittedSeek = null
            seekEnd = observeAppliedSeek(deck, seekTarget)
            resumeAfterSeek = intent
            acknowledgeClockSeek(seekTarget)?.takeIf { seekEnd }
        } else null
        // Queue the exact sample after its traversal ACK, before EOF can retire
        // the binding or start a repeat/successor. There may be no later poll.
        if (journalOrdinary && seekPending && !seekAwaitingObservation()) journal.observe(snapshot, allowNatural = intent)
        if (!seekAwaitingObservation()) position = deck.positionMs.coerceAtLeast(0)
        // Load already seeks on its own structural sequence. This is only the
        // exact requested load target, on its matching assignment, not cursor proximity.
        if (!seekAwaitingObservation() && deck.ready && deck.initialSeekSequence > 0 && deck.appliedSeekSequence == deck.initialSeekSequence)
            pendingClockSeek()?.takeIf { it.loadedAtTarget }?.acknowledged = true
        if (deck.ready && desiredSeek != null) seekNative(requireNotNull(desiredSeek))
        if (playback != Player.STATE_ENDED) playback = if (deck.ready) Player.STATE_READY else Player.STATE_BUFFERING
        val awaitingSeek = seekAwaitingObservation()
        if (snapshot.coherent) (growingSource as? ServerAudioTransfer)?.let { transfer ->
            val seconds = selected()?.let(::duration)?.takeIf { it > 0 }?.div(1000.0) ?: (transfer.length / UNKNOWN_BYTES_PER_SECOND)
            transfer.observeDeck(deck.ready, awaitingSeek, intent, transfer.length / seconds * deck.speed)
        }
        val eof = !awaitingSeek && (seekEnd || deck.eofCount > eofCount)
        // The renderer's generic EOF can arrive ahead of the structural ACK.
        // Defer spending it until we can attribute it, but keep legacy behavior
        // when the producer cannot distinguish an older generic count.
        if (!awaitingSeek || deck.endpointEofSeekSequence == null) eofCount = maxOf(eofCount, deck.eofCount)
        if (eof) {
            if (preview != null) {
                val occurrence = selected()?.mediaId
                if (intent && !seekEnd && deck.naturalEnd != null && occurrence != null && preview?.input?.expected != null) {
                    // Requesting the next song can install it inline. Replacement, Stop and
                    // Seek all clear the wait; never put their selection back into buffering.
                    awaitingCatalog = true
                    val requested = onCatalogEnd?.invoke(occurrence) == true
                    if (!awaitingCatalog) return
                    if (requested) {
                        playback = if (intent) Player.STATE_BUFFERING else Player.STATE_READY
                        invalidateState()
                        return
                    }
                }
                finishDiscoveryPreview(keepPending = true)
                return
            }
            val outgoing = selected() ?: return
            if (intent && !seekEnd && !deck.playing && deck.naturalEnd != null && playback != Player.STATE_ENDED)
                offerLibraryEnd(outgoing)
            val generation = epoch
            val revision = transportRevision
            completions.toList().forEach { callback ->
                if (epoch != generation || transportRevision != revision) return
                callback(outgoing)
            }
            if (epoch != generation || transportRevision != revision) return
            val successor = NativeCallbackTraversal.next(activeOrder(), index, repeat, true)
            if (successor == null) playback = Player.STATE_ENDED
            else if (successor == index) { playAlongBoundary++; desiredSeek = 0; seekNative(0,naturalRepeat=true); dispatchIntent() }
            else if (takeQueuedAtEnd(successor, snapshot)) dispatchIntent()
            else {
                retireSelection(natural=true); index = successor; position = 0; playback = Player.STATE_IDLE
                applyPrepare(null, naturalAdvance = intent && !seekEnd && deck.naturalEnd != null)
                // Only this sample's exact Seek ACK may cross its own natural
                // advance. A later command must still invalidate the waiter.
                if (transportRevision == revision + 1 && index == successor)
                    clockSeekAtEnd?.handoff = ClockSeekReceipt.Handoff(epoch, transportRevision, successor)
            }
        } else if (resumeAfterSeek) dispatchIntent()
        acknowledgePausePosition(deck.ready)
        prepareSuccessor()
        invalidateState()
    }

    /** Capture before completion listeners can issue a new command. The service rechecks
     * this exact assignment and traversal after ENDED publication and before handoff. */
    private fun offerLibraryEnd(outgoing: MediaItem) {
        val offer = onNaturalQueueEnd ?: return
        val grant = activeGrant ?: return
        // An independent audition still owns its handoff. A radio preparation can
        // instead be the same live Next, or a retired request still unloading.
        val preparing = previewPreparation
        if (repeat != Player.REPEAT_MODE_OFF || previewQueueTransient || preparing?.automaticTail == false ||
            naturalCommands != null || cueReserved || grant.device != null || grant.localOnly || grant.originalOnly ||
            grant.phoneAdmission != null || outgoing.localConfiguration?.uri?.scheme != "soundq" ||
            outgoing.mediaMetadata.extras?.getString("soundqJam") != null || immediateSuccessor() != null) return
        val transport = transportRevision
        val queue = successorRevision
        val seek = explicitSeek
        offer(grant, preparing?.drained) {
            !released && intent && playback == Player.STATE_ENDED && transport == transportRevision &&
                queue == successorRevision && seek == explicitSeek && selected() === outgoing &&
                activeGrant === grant && assignmentCurrent()
        }
    }

    private fun observeAppliedSeek(deck: NativeCallbackDeck, target: Long): Boolean {
        acknowledgedSeekPosition = deck.positionMs.coerceAtLeast(0)
        journal.acknowledgeSeek(ordinaryDeck, deck.traversalRevision, deck.positionMs)
        val endpoint = deck.appliedSeekSequence > 0 && deck.endpointEofSeekSequence == deck.appliedSeekSequence &&
            deck.durationMs > 0 && target >= deck.durationMs && deck.sourceFrames > 0 && deck.sourceFrame >= deck.sourceFrames.toDouble() &&
            !deck.playing && deck.eofCount > eofCount
        // Below-end seeks fence old EOF. A modern producer must also prove an
        // endpoint count belongs to this exact seek, not to a stopped old block.
        if (target < deck.durationMs || (deck.endpointEofSeekSequence != null && !endpoint)) eofCount = maxOf(eofCount, deck.eofCount)
        return deck.naturalEnd != null || endpoint
    }

    override fun addCompletionListener(listener: (MediaItem) -> Unit) { completions.add(listener) }
    override fun removeCompletionListener(listener: (MediaItem) -> Unit) { completions.remove(listener) }

    /** Immutable timeline forwarding rows and actual durations, overriding only traversal policy. */
    private class TraversalTimeline(private val source: Timeline, private val order: List<Int>) : Timeline() {
        override fun getWindowCount() = source.windowCount
        override fun getPeriodCount() = source.periodCount
        override fun getWindow(index: Int, window: Window, defaultPositionProjectionUs: Long) = source.getWindow(index, window, defaultPositionProjectionUs)
        override fun getPeriod(index: Int, period: Period, setIds: Boolean) = source.getPeriod(index, period, setIds)
        override fun getIndexOfPeriod(uid: Any) = source.getIndexOfPeriod(uid)
        override fun getUidOfPeriod(periodIndex: Int): Any = source.getUidOfPeriod(periodIndex)
        override fun getFirstWindowIndex(shuffleModeEnabled: Boolean) = if (shuffleModeEnabled) order.firstOrNull() ?: C.INDEX_UNSET else source.getFirstWindowIndex(false)
        override fun getLastWindowIndex(shuffleModeEnabled: Boolean) = if (shuffleModeEnabled) order.lastOrNull() ?: C.INDEX_UNSET else source.getLastWindowIndex(false)
        override fun getNextWindowIndex(windowIndex: Int, repeatMode: Int, shuffleModeEnabled: Boolean): Int =
            if (shuffleModeEnabled) NativeCallbackTraversal.next(order, windowIndex, repeatMode, true) ?: C.INDEX_UNSET else source.getNextWindowIndex(windowIndex, repeatMode, false)
        override fun getPreviousWindowIndex(windowIndex: Int, repeatMode: Int, shuffleModeEnabled: Boolean): Int =
            if (!shuffleModeEnabled) source.getPreviousWindowIndex(windowIndex, repeatMode, false)
            else if (repeatMode == Player.REPEAT_MODE_ONE) windowIndex
            else if (order.firstOrNull() == windowIndex && repeatMode != Player.REPEAT_MODE_ALL) C.INDEX_UNSET
            else NativeCallbackTraversal.previous(order, windowIndex, repeatMode)
        override fun equals(other: Any?) = other is TraversalTimeline && source == other.source && order == other.order
        override fun hashCode() = 31 * source.hashCode() + order.hashCode()
    }
}
