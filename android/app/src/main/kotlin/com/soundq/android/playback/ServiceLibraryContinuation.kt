package com.soundq.android.playback

import androidx.media3.common.*
import com.soundq.android.AppGraph
import com.soundq.android.data.*
import com.soundq.android.data.preferences.EndOfQueue
import com.soundq.android.playback.system.ServiceTransportPlayer
import com.soundq.android.playback.listening.ListeningServicePlayer
import kotlinx.coroutines.*
import java.util.concurrent.atomic.AtomicBoolean

/** Service-private natural-exhaustion capability; never a second queue, clock or output. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class ServiceLibraryContinuation(
    private val player:Player,
    private val transport:ServiceTransportPlayer,
    private val graph:AppGraph,
    private val jobs:CoroutineScope,
    private val resolve:(List<Track>,()->Boolean)->List<MediaItem>,
) {
    private class Attempt(val live:AtomicBoolean=AtomicBoolean(true))
    @Volatile private var attempt:Attempt?=null
    @Volatile private var timelineRevision=0L
    private var armed=false
    private var attempted:String?=null
    private var committing=false
    @Volatile private var closed=false
    private var recentAccount:AccountScope?=null
    private var lastTrack:Long?=null
    private val recent=ArrayDeque<Long>()
    private var inFlight=0
    val pending:Boolean get()=inFlight>0

    fun retire() {attempt?.live?.set(false);attempt=null;armed=false}
    /** Admission revokes only silent work; it must not retire explicit resumption/search reads. */
    var onCommand: () -> Unit = {}
    var onAccountRetired: () -> Unit = {}
    var privateGrantUri: () -> String? = { null }
    var onClose: () -> Unit = {}
    fun command() {retire();onCommand()}
    fun timelineChanged() {if(!committing){timelineRevision++;retire();armed=player.isPlaying && player.playWhenReady;attempted=null}}
    fun positionChanged(reason:Int) {if(!committing && reason==Player.DISCONTINUITY_REASON_SEEK){retire();attempted=null}}
    fun transition() {
        if(!committing)retire()
        armed=player.isPlaying && player.playWhenReady
        attempted=null
        val scope=graph.session.capture()
        if(recentAccount?.let(graph.session::current)!=true){recent.clear();lastTrack=null;recentAccount=scope}
        val id=player.currentMediaItem?.mediaMetadata?.extras?.getLong("trackId")?.takeIf {it>0}
        if(id!=null && id!=lastTrack){recent.remove(id);recent.addLast(id);while(recent.size>20)recent.removeFirst()}
        lastTrack=id
    }
    fun playingChanged(playing:Boolean) {
        if(playing){armed=true;if(lastTrack==null)transition().also {armed=true}}
        else if(!player.playWhenReady)retire()
    }
    fun repeatChanged(){retire();armed=player.isPlaying && player.playWhenReady}
    fun shuffleChanged(){retire();armed=player.isPlaying && player.playWhenReady}
    fun accountRetired(){retire();recent.clear();lastTrack=null;recentAccount=null;attempted=null;onAccountRetired()}
    fun close(){closed=true;accountRetired();onClose()}
    fun ended(state:Int) {
        // Listener arguments can lag a successor that is already READY. Check the
        // canonical player before allocating a read, not only before append.
        if(state!=Player.STATE_ENDED || player.playbackState!=Player.STATE_ENDED || !armed || !player.playWhenReady || player.repeatMode!=Player.REPEAT_MODE_OFF || player.hasNextMediaItem() || closed || pending)return
        val scope=graph.session.capture()?.takeIf(graph.session::remoteCurrent) ?: return
        val mode=graph.listeningPreferences.state.value
        if(!mode.ready || mode.error || mode.mode!=EndOfQueue.ShuffleLibrary || player.mediaItemCount==0)return
        if((0 until player.mediaItemCount).any {val item=player.getMediaItemAt(it);item.localConfiguration?.uri?.scheme!="soundq" || item.mediaMetadata.extras?.getBoolean("localOnly")==true})return
        val selected=player.currentMediaItem?.mediaId ?: return
        if(attempted==selected)return
        attempted=selected;armed=false
        val owner=Attempt().also {attempt=it}
        val revision=timelineRevision
        val intent=transport.revision
        val deadline=System.nanoTime()+15_000_000_000L
        val excluded=setOf(player.currentMediaItem!!.mediaMetadata.extras!!.getLong("trackId"))
        val recentIds=recent.toList()
        fun valid()=owner.live.get() && !closed && System.nanoTime()<deadline && graph.session.remoteCurrent(scope) && transport.revision==intent && graph.listeningPreferences.state.value.let {it.ready&&!it.error&&it.mode==EndOfQueue.ShuffleLibrary&&it.revision==mode.revision}
        fun accepted()=valid() && attempt===owner && revision==timelineRevision && player.currentMediaItem?.mediaId==selected && player.playbackState==Player.STATE_ENDED && player.playWhenReady && player.repeatMode==Player.REPEAT_MODE_OFF && !player.hasNextMediaItem()
        inFlight++
        val read=java.util.concurrent.FutureTask {
            LibraryShuffleContinuationSource(graph.api).fetch(scope,excluded,recentIds,20,deadline,::valid)
        }
        val io=jobs.launch(Dispatchers.IO) {read.run()}
        jobs.launch {
            try {
                // Poll completion on the service looper; never await a blocking socket's
                // cancellation acknowledgement beyond the aggregate admission deadline.
                while(!read.isDone && valid())delay(10)
                if(!valid())return@launch
                val tracks=read.get()
                if(!accepted() || tracks.isEmpty() || !QueuePolicy.acceptsAppend(player.mediaItemCount,tracks.size))return@launch
                // No await after acceptance: grant creation, append, select, prepare and play
                // execute atomically with respect to newer commands on the player looper.
                if(!accepted())return@launch
                val items=resolve(tracks,::accepted)
                if(!accepted())return@launch
                val start=player.mediaItemCount
                committing=true
                try {
                    if(player is ListeningServicePlayer)player.continueExhaustedQueue(items,::accepted) {
                        valid() && attempt===owner && revision==timelineRevision
                    }?.await()
                    else {player.addMediaItems(items);player.seekTo(start,0);player.prepare();player.play()}
                }finally {committing=false}
            }catch(_:Exception){/* Unrequested work fails silently, without playback error/toast. */}
            finally {read.cancel(true);io.cancel();inFlight--;owner.live.set(false);if(attempt===owner)attempt=null}
        }
    }
}

internal class RadioRequest(val seedTrackIds: List<Long>, val excludeTrackIds: List<Long>, val limit: Int = 5,
    queued: Set<Long> = emptySet()) {
    val budget = RadioReadBudget()
    // The frozen wire prefix is smaller than a long queue. Filter against both before staging.
    val denied = excludeTrackIds.toSet() + queued
}

/** Uses acknowledged ordinary position samples, never traversal or selection alone, as heard evidence. */
internal class RadioTailPolicy {
    private data class Clock(val occurrence: String, val position: Long)
    private var clock: Clock? = null
    private val heard = ArrayDeque<Long>()

    fun rebase() { clock = null }
    fun replaceQueue() { rebase(); heard.clear() }

    fun hear(occurrence: String, track: Long, position: Long, duration: Long): Boolean {
        if (track <= 0 || duration <= 0 || position !in 0..duration) { rebase(); return false }
        val previous = clock
        clock = Clock(occurrence, position)
        if (previous?.occurrence != occurrence || previous.position >= position) return false
        heard.remove(track)
        heard.addFirst(track)
        if (heard.size > 20) heard.removeLast()
        return duration - position in 1..25_000L
    }

    fun recent(selected: Long) = listOf(selected) + heard.filter { it != selected }

    fun request(finalTrack: Long, queued: Set<Long>, withdrawn: Collection<Long> = emptyList()): RadioRequest {
        val recent = recent(finalTrack)
        return RadioRequest(recent.take(8), (recent.asSequence() + withdrawn.asSequence() + queued.asSequence())
            .filter { it > 0 }.distinct().take(128).toList(), queued = queued)
    }
}

internal const val RADIO_PAGE_LIMIT = 3

/** The native owner is the only possible publisher of the resolved item. */
internal class RadioStandby(val uri: String, val published: () -> Boolean,
    val revoke: () -> Boolean = { false }, val unavailable: Deferred<Boolean>? = null, val release: () -> Unit)

/** Main-confined driver. Only the lease predicate crosses to IO/native; it never reads the player. */
internal class RadioTailDriver<Scope : Any, Owner : Any, Candidate : Any>(
    private val jobs: CoroutineScope,
    private val modeRevision: () -> Long?,
    private val intentRevision: () -> Long,
    private val accountCurrent: (Scope) -> Boolean,
    private val capture: () -> Owner?,
    private val queuedTracks: () -> Set<Long>?,
    private val read: (Scope, RadioRequest, () -> Boolean) -> List<Candidate>,
    private val eligibleId: (Candidate) -> Long?,
    private val stage: (Scope, Owner, Candidate, () -> Boolean) -> RadioStandby?,
    private val sameAccount: (Scope, Scope) -> Boolean = { a, b -> a === b },
    private val skip: (Candidate) -> Unit = {},
    private val preservePage: () -> Boolean = { false },
) {
    private data class Staged(val track: Long, val standby: RadioStandby)
    private class Attempt {
        val live = AtomicBoolean(true)
        var job: Job? = null
        var staged: Staged? = null
    }

    private val policy = RadioTailPolicy()
    private var attempt: Attempt? = null
    private var account: Scope? = null
    private var attemptedMode: Long? = null
    private val attemptedOccurrences = mutableSetOf<String>()
    private val withdrawnStandbys = ArrayDeque<Long>()
    val privateGrantUri: String? get() = attempt?.staged?.standby?.uri

    fun retire() {
        policy.rebase()
        val old = attempt ?: return
        attempt = null
        // Withdraw the renderer token before changing the service intent predicate.
        val staged = old.staged
        val kept = staged?.standby?.let { it.revoke() || it.published() } == true
        old.live.set(false)
        old.job?.cancel()
        if (staged != null && !kept) {
            // A retained queue may gain a new tail, but must not re-offer its withdrawn standby.
            withdrawnStandbys.remove(staged.track)
            withdrawnStandbys.addFirst(staged.track)
            if (withdrawnStandbys.size > 20) withdrawnStandbys.removeLast()
            staged.standby.release()
        }
    }

    fun topologyChanged(retainsQueue: Boolean) {
        retire()
        attemptedOccurrences.clear()
        if (!retainsQueue) {
            withdrawnStandbys.clear()
            policy.replaceQueue()
        }
    }

    fun recent(selected: Long) = policy.recent(selected)

    fun observe(scope: Scope, occurrence: String, track: Long, position: Long, duration: Long) {
        if (!accountCurrent(scope)) { retire(); return }
        if (account?.let { sameAccount(it, scope) } != true) { topologyChanged(false); account = scope }
        if (!policy.hear(occurrence, track, position, duration) || attempt != null) return
        val mode = modeRevision() ?: return
        if (attemptedMode != mode) { attemptedMode = mode; attemptedOccurrences.clear() }
        if (occurrence in attemptedOccurrences) return
        val owner = capture() ?: return
        val queued = queuedTracks() ?: return
        if (track !in queued) return
        // A contextual standby is a loan from the visible page. A manual insert or Pause
        // revokes the loan, not the rank. Legacy Library-only predictions retain their veto.
        val request = policy.request(track, queued, if (preservePage()) emptyList() else withdrawnStandbys)
        attemptedOccurrences.add(occurrence)
        val active = Attempt().also { attempt = it }
        val intent = intentRevision()
        fun current() = active.live.get() && modeRevision() == mode && intentRevision() == intent && accountCurrent(scope)
        active.job = jobs.launch(start = CoroutineStart.LAZY) {
            try {
                withTimeoutOrNull(6_000L) {
                    val budget = currentCoroutineContext().job
                    var expected = owner
                    repeat(RADIO_PAGE_LIMIT) {
                        if (!current() || capture() != expected) return@withTimeoutOrNull
                        val ranked = runInterruptible(Dispatchers.IO) { read(scope, request) { budget.isActive && current() } }
                        if (ranked.isEmpty()) return@withTimeoutOrNull
                        for (row in ranked) {
                            if (!current() || capture() != expected) return@withTimeoutOrNull
                            val id = eligibleId(row)
                            if (id != null && id > 0 && id !in request.denied) {
                                val standby = stage(scope, expected, row, ::current) ?: return@withTimeoutOrNull
                                if (attempt !== active) {
                                    if (!standby.revoke() && !standby.published()) standby.release()
                                    return@withTimeoutOrNull
                                }
                                active.staged = Staged(id, standby)
                                // Only a confirmed failure and drain can renew the native queue revision.
                                if (standby.unavailable?.await() != true || !current()) return@withTimeoutOrNull
                                active.staged = null
                                standby.release()
                                expected = capture() ?: return@withTimeoutOrNull
                            }
                            skip(row)
                        }
                    }
                } ?: run {
                    if (attempt === active) retire()
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Optional continuation never changes ordinary EOF into an error or a fallback read.
            } finally {
                if (active.staged == null) {
                    active.live.set(false)
                    if (attempt === active) attempt = null
                }
            }
        }
        active.job?.start()
    }
}
