package com.soundq.android.playback

import android.net.Uri
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import com.soundq.android.AppGraph
import com.soundq.android.data.AccountScope
import com.soundq.android.data.CATALOG_CALL_SECONDS
import com.soundq.android.data.DiscoveryPreviewInput
import com.soundq.android.data.Track
import com.soundq.android.data.ContextRadio
import com.soundq.android.data.RadioPick
import com.soundq.android.data.RadioReadBudget
import com.soundq.android.data.RadioRecommendation
import com.soundq.android.data.TrackId
import com.soundq.android.data.RadioSourceKey
import com.soundq.android.data.SongRadioMode
import com.soundq.android.data.discovery.*
import com.soundq.android.data.preferences.EndOfQueue
import com.soundq.android.playback.nativeengine.NativeCallbackPlayer
import java.util.UUID
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

private const val RADIO_RANKING_MS = 15_000L

// One automatic handoff owns the deadline, including all of its retries and refills.
private class RadioDeadline : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<RadioDeadline>
    var opening: DiscoveryPreviewInput? = null // service Main only
}

private suspend fun withRadioDeadline(advance: suspend () -> Unit) {
    withTimeoutOrNull(RADIO_RANKING_MS + CATALOG_CALL_SECONDS * 1_000L) {
        val deadline = RadioDeadline()
        val ranking = launch(start = CoroutineStart.UNDISPATCHED) {
            delay(RADIO_RANKING_MS)
            // A queued load or a previous failed stream cannot extend a metadata read.
            if (deadline.opening?.requestActive != true) this@withTimeoutOrNull.cancel()
        }
        try { withContext(deadline) { advance() } } finally { ranking.cancel() }
    }
}

internal sealed interface CatalogPlay {
    class One(val song: CatalogEntry) : CatalogPlay
    class Radio(val seed: CatalogSeed) : CatalogPlay
}

// Whole-Library traversal is not a request for every track. Keep the playing song and explicit requests.
internal fun radioExclusion(item: MediaItem, current: String): Long? {
    val extras = item.mediaMetadata.extras ?: return null
    if (item.mediaId != current && extras.getBoolean("wholeLibrary") &&
        extras.getString("origin") == "Context" && !extras.getBoolean("manual")) return null
    return extras.getLong("trackId").takeIf { it > 0 }
}

internal data class ParkedRadioRows(val requests: List<QueueOccurrence> = emptyList(), val excluded: Set<TrackId> = emptySet())

/** Metadata for controls only. The service player owns the selection, clock and parked queue. */
internal class CatalogNow(val scope: AccountScope, val song: CatalogEntry, val occurrence: String, val radio: Boolean,
    val advancing: Boolean = false, val exhausted: Boolean = false, val automaticPage: ContextRadio? = null,
    val parked: StateFlow<ParkedRadioRows>? = null) {
    fun stationState(advancing: Boolean = false, exhausted: Boolean = false) =
        CatalogNow(scope, song, occurrence, true, advancing, exhausted, automaticPage, parked)
}

/** Service-main work for one temporary listening session. Never inserts a Library or queue occurrence. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class CatalogListening(
    private val graph: AppGraph, private val player: NativeCallbackPlayer, private val jobs: CoroutineScope,
    private val admitted: (AccountScope) -> Boolean, private val retireTail: () -> Unit, private val play: () -> Unit,
    private val radioHistory: (TrackId) -> List<TrackId>,
    private val continueOwned: suspend (ContextRadio, RadioRecommendation, String?, () -> Boolean, () -> Boolean) -> Boolean,
) : Player.Listener {
    private class Station(val page: ContextRadio, val automatic: Follow?, private val sourceCurrent: () -> Boolean = { true }) {
        private val valid = page.captureMode()
        fun enabled() = valid() && sourceCurrent() && automatic?.enabled() != false
        fun exclude(song: CatalogEntry) {
            val snapshot = page.state.value
            val row = snapshot.rows?.firstOrNull() as? RadioPick.Stream ?: return
            if (row.recording === song) page.consume(snapshot, row)
        }
    }
    private class Next(val current: CatalogNow, val command: () -> Boolean) {
        val calls = DiscoveryCalls()
        val demand = CompletableDeferred<Unit>()
        val requested get() = demand.isCompleted
        var job: Job? = null
        fun cancel() { calls.cancel(); job?.cancel() }
    }
    private inner class Follow(val page: ContextRadio, val optedIn: () -> Boolean, val skipFrom: String? = null,
        val skipCurrent: (() -> Boolean)? = null, val selection: () -> Boolean = graph.contextStarts.observeSelection(),
        val parked: MutableStateFlow<ParkedRadioRows> = MutableStateFlow(ParkedRadioRows())) {
        val sources = page.state.value.sources
        var pending: Job? = null
        fun publishParkedRows() {
            parked.value = ParkedRadioRows(player.parkedRequests().map { it.sourceOccurrence() }, queuedForRadio())
        }
        fun enabled() = selection() && optedIn() && page.state.value.sources == sources
        fun retirePending() {
            // Detach before cancellation: the old finally must not hand back
            // this stream or change the new owner's controls.
            val old = pending
            pending = null
            old?.cancel()
        }
    }
    private var follow: Follow? = null
    private var station: Station? = null
    private val automaticOwner get() = follow ?: station?.automatic
    val hasAutomaticQueue get() = automaticOwner != null
    private var next: Next? = null
    private var incoming: String? = null
    @Volatile private var librarySelection: (() -> Boolean)? = null
    @Volatile private var librarySkip: Follow? = null
    fun contextTailEnabled() = librarySkip == null && librarySelection?.invoke() == true
    private var now: CatalogNow?
        get() = graph.catalogNow.value
        set(value) {
            if (value?.occurrence != graph.catalogNow.value?.occurrence) {
                graph.contextStarts.catalogReturn = if (value != null) player.captureParkedReturn() else null
            }
            graph.catalogNow.value = value
        }

    init {
        player.addListener(this)
        player.onCatalogEnd = ::ended
        player.onNaturalQueueEnd = ::continueLibrary
    }

    private fun selected(item: CatalogNow) = graph.catalogListening === this && now?.occurrence == item.occurrence &&
        player.currentMediaItem?.mediaId == item.occurrence && graph.session.previewOwnerCurrent(item.scope)

    fun owns(item: CatalogNow) = now === item && selected(item)

    private fun cancelNext() {
        val old = next
        next = null
        old?.cancel()
    }
    private fun clear() { cancelNext(); station = null; follow = null; now = null }
    fun close() {
        player.removeListener(this); player.onCatalogEnd = null; player.onNaturalQueueEnd = null
        if (graph.catalogListening === this) { clear(); graph.catalogListening = null } else cancelNext()
    }

    private fun anchor(): MediaItem? {
        val parked = player.parkedQueue?.items
        val size = parked?.size ?: player.mediaItemCount
        fun item(index: Int) = parked?.get(index) ?: player.getMediaItemAt(index)
        for (index in 0 until size) {
            val row = item(index)
            if (row.mediaMetadata.extras?.getString("origin") == QueueOrigin.Context.name) return row
        }
        return if (size > 0) item(0) else null
    }

    override fun onTimelineChanged(timeline: Timeline, reason: Int) {
        if (graph.catalogListening !== this || reason != Player.TIMELINE_CHANGE_REASON_PLAYLIST_CHANGED) return
        val row = anchor()
        graph.radios.playing(row?.mediaId, row?.mediaMetadata?.extras?.getString("radioToken"))
    }

    override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
        if (graph.catalogListening !== this) return
        if (mediaItem?.mediaId != now?.occurrence && (incoming == null || incoming != mediaItem?.mediaId)) clear()
    }
    override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
        // A newer explicit selection can still be reading when this queue ends.
        librarySelection = if (playWhenReady && player.parkedQueue == null) graph.contextStarts.observeSelection() else null
        val item = now ?: return
        if (!selected(item)) return
        follow?.let { route ->
            if (!playWhenReady) {
                route.pending?.cancel()
                if (item.advancing) now = item.stationState()
            } else if (player.awaitingCatalog && !ended(item.occurrence)) player.releaseCatalog(item.occurrence)
            return
        }
        if (!item.radio) return
        if (!playWhenReady) {
            cancelNext()
            if (item.advancing) now = item.stationState()
        } else if (next == null && !item.exhausted) {
            prime(item)
            if (player.awaitingCatalog && !advance(item)) exhausted(item)
        }
    }
    override fun onPositionDiscontinuity(oldPosition: Player.PositionInfo, newPosition: Player.PositionInfo, reason: Int) {
        val item = now ?: return
        if (reason != Player.DISCONTINUITY_REASON_SEEK || !selected(item) || !item.radio) return
        follow?.let { route ->
            route.pending?.cancel()
            if (item.advancing) now = item.stationState()
            return
        }
        if (player.playWhenReady) {
            cancelNext()
            val resumed = item.stationState()
            now = resumed; prime(resumed)
        }
    }

    /** A confirmed re-tap supersedes earlier reads but doesn't send Play again. */
    fun keepLibrarySelection(occurrence: String) {
        if (player.parkedQueue == null && player.playWhenReady && player.currentMediaItem?.mediaId == occurrence)
            librarySelection = graph.contextStarts.observeSelection()
    }

    /** The controller can still show request IDs after the service has already started Play. */
    fun keepMaskedLibrarySelection(selected: Int, tracks: List<Track>) {
        if (!player.playWhenReady || player.parkedQueue != null || player.currentMediaItemIndex != selected) return
        val occurrence = player.currentMediaItem?.mediaId ?: return
        var index = 0
        for (i in 0 until player.mediaItemCount) {
            val metadata = player.getMediaItemAt(i).mediaMetadata
            val extras = metadata.extras ?: return
            if (extras.getBoolean("manual")) {
                if (index != selected + 1) return
                continue
            }
            val track = tracks.getOrNull(index++) ?: return
            if (extras.getBoolean("localOnly") || extras.getString("origin") != QueueOrigin.Context.name ||
                extras.getLong("trackId") != track.id.value || metadata.title?.toString().orEmpty() != track.title ||
                metadata.artist?.toString().orEmpty() != track.artist || extras.getLong("durationMs") != track.durationMs) return
        }
        if (index == tracks.size) keepLibrarySelection(occurrence)
    }

    private fun skipGrant(occurrence: String): MediaGrant? {
        val preference = graph.listeningPreferences
        val mode = preference.state.value
        if (!contextTailEnabled() || !mode.ready || mode.error || preference.modeChangeInProgress ||
            mode.mode != EndOfQueue.ContextRadio || !player.isPlaying || player.hasNextMediaItem()) return null
        return player.contextSkipGrant(occurrence)?.takeIf { admitted(it.scope) && graph.session.discoveryCurrent(it.scope) }
    }

    fun canSkipLibrary(occurrence: String) = skipGrant(occurrence) != null

    fun skipLibrary(occurrence: String) {
        val grant = skipGrant(occurrence) ?: return
        val current = player.beginContextSkip(occurrence, grant) ?: return
        retireTail()
        requestLibrary(grant, occurrence, current)
    }

    private fun continueLibrary(grant: MediaGrant, drain: Deferred<Boolean>?, ended: () -> Boolean) {
        // Join only the original live Next. Pause/resume can retain the occurrence
        // and preference while retiring both command and native transport authority.
        librarySkip?.let { skip ->
            if (skip.skipFrom == player.currentMediaItem?.mediaId && skip.enabled() &&
                skip.pending?.isActive == true && skip.skipCurrent?.invoke() == true) return
            librarySkip = null
            skip.pending?.cancel()
        }
        requestLibrary(grant, null, ended, drain)
    }

    private fun requestLibrary(grant: MediaGrant, skipFrom: String?, requested: () -> Boolean, drain: Deferred<Boolean>? = null) {
        val preference = graph.listeningPreferences
        val mode = preference.state.value
        val scope = grant.scope
        if (!mode.ready || mode.error || preference.modeChangeInProgress ||
            skipFrom != null && mode.mode != EndOfQueue.ContextRadio ||
            librarySelection?.invoke() != true || !graph.session.remoteCurrent(scope) || !admitted(scope)) return
        val command = graph.contextStarts.observeIntent()
        fun optedIn() = !preference.modeChangeInProgress && preference.state.value === mode
        fun wire() = command() && optedIn() && graph.session.remoteCurrent(scope) && graph.session.discoveryCurrent(scope)
        fun current() = wire() && requested() && (skipFrom != null || player.playbackState == Player.STATE_ENDED) &&
            player.playWhenReady && player.repeatMode == Player.REPEAT_MODE_OFF && !player.hasNextMediaItem()
        if (mode.mode == EndOfQueue.ContextRadio || mode.mode == EndOfQueue.DiscoveryRadio) {
            val anchor = anchor() ?: return
            val token = anchor.mediaMetadata.extras?.getString("radioToken")
            val page = graph.radios.queue(scope, anchor.mediaId, token, listOf(grant.track)) ?: return
            page.restrict(requireNotNull(mode.mode.radioSources))
            if (mode.mode == EndOfQueue.ContextRadio) {
                val route = Follow(page, ::optedIn, skipFrom, if (skipFrom != null) ::current else null)
                if (skipFrom != null) librarySkip = route
                advanceContext(route, null, drain, ::current)
                return
            }
            // Dispatch after the ordinary completion and ENDED listeners have settled. A failed
            // or late automatic read leaves the queue at its end, without trying another mode.
            jobs.launch(Dispatchers.Main) {
                try {
                    withRadioDeadline {
                        if (drain?.await() == false || !current()) return@withRadioDeadline
                        start(scope, CatalogPlay.Radio(CatalogSeed.Page(page)),
                            PreviewLifetime(::current, ::wire), autoCurrent = ::optedIn)
                    }
                } catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { /* Optional catalog continuation is unavailable. */ }
            }
        }
    }

    private fun queuedForRadio(): Set<TrackId> {
        val parked = player.parkedQueue
        val items = parked?.items ?: (0 until player.mediaItemCount).map(player::getMediaItemAt)
        val current = items.getOrNull(parked?.index ?: player.currentMediaItemIndex)?.mediaId ?: return emptySet()
        return items.mapNotNullTo(linkedSetOf()) { radioExclusion(it, current)?.let(::TrackId) }
    }

    /** Natural end or explicit Next on the exact queue tail or its temporary successor. */
    private fun advanceContext(route: Follow, from: CatalogNow?, drain: Deferred<Boolean>? = null, requested: () -> Boolean) {
        val page = route.page
        val command = graph.contextStarts.observeIntent()
        val scope = page.scope
        fun authorized() = command() && route.enabled() && graph.session.remoteCurrent(scope) && graph.session.discoveryCurrent(scope)
        fun current() = authorized() && graph.catalogListening === this && admitted(scope) && requested()
        val previous = route.pending
        route.pending = jobs.launch(Dispatchers.Main) {
            try {
                withRadioDeadline {
                    // Capture the command at EOF, not after the old decoder retires.
                    if (drain?.await() == false || !current()) return@withRadioDeadline
                    val queued = queuedForRadio()
                    val job = currentCoroutineContext().job
                    val budget = RadioReadBudget()
                    repeat(RADIO_PAGE_LIMIT) {
                        if (!job.isActive || !current()) return@withRadioDeadline
                        val mode = page.captureMode()
                        fun wire() = authorized() && mode()
                        val rows = page.load(page.continuation(), queued, budget = budget) { job.isActive && wire() }?.rows
                        if (!mode()) return@repeat
                        if (rows.isNullOrEmpty()) return@withRadioDeadline
                        for (row in rows) {
                            val head = page.state.value
                            fun live() = job.isActive && current() && mode() && page.current(head) && head.rows?.firstOrNull() === row
                            if (!live()) return@repeat
                            val accepted = when (row) {
                                is RadioRecommendation -> row.track.id !in queued && continueOwned(page, row, from?.occurrence ?: route.skipFrom, ::wire, ::live)
                                is RadioPick.Stream -> install(scope, row.recording, null, null, ::wire, ::live, route)
                            }
                            if (!accepted && !live()) return@repeat
                            if (accepted && row is RadioRecommendation) page.consume(head, row, radioHistory(row.track.id))
                            else page.consume(head, row)
                            if (accepted) {
                                if (row is RadioRecommendation) librarySelection = graph.contextStarts.observeSelection()
                                return@withRadioDeadline
                            }
                        }
                    }
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { /* Optional radio cannot replace an unavailable song with an unrelated queue. */ }
            finally {
                if (librarySkip === route) librarySkip = null
                if (route.pending === coroutineContext.job) {
                    route.pending = null
                    if (from != null && owns(from)) {
                        if (player.awaitingCatalog && player.playWhenReady) player.releaseCatalog(from.occurrence)
                        else if (from.advancing) now = from.stationState()
                    }
                }
            }
        }
        previous?.cancel()
    }

    // A staged decoder accelerates an uninterrupted station. A manual edit or
    // new source choice takes it out of service without replacing the queue.
    private fun useQueue(route: Follow) {
        cancelNext()
        station = null
        follow = route
        route.retirePending()
    }

    fun onEndModeChanged() {
        val item = now ?: return
        if (!selected(item)) return
        automaticOwner?.let { route ->
            if (route.enabled()) return
            useQueue(route)
            val preference = graph.listeningPreferences
            val mode = preference.state.value
            val sources = mode.mode.radioSources
            // A new opt-in owns future work, never a held read. Keep the original
            // selection fence even when the preference collector runs mid-write.
            if (mode.ready && !mode.error && sources != null &&
                route.selection() && route.page.current(route.page.state.value) && admitted(item.scope) &&
                graph.session.discoveryCurrent(item.scope) && !player.awaitingCatalog) {
                route.page.restrict(sources)
                follow = Follow(route.page, { !preference.modeChangeInProgress && preference.state.value === mode },
                    selection = route.selection, parked = route.parked)
                now = item.stationState()
            } else if (player.hasParkedNext() && route.selection()) now = item.stationState()
            else exhausted(item)
            return
        }
        if (station?.enabled() != false) return
        cancelNext()
        exhausted(item)
    }

    suspend fun start(scope: AccountScope, request: CatalogPlay, lifetime: PreviewLifetime,
        autoCurrent: (() -> Boolean)? = null): Boolean {
        val job = currentCoroutineContext().job
        fun current() = job.isActive && graph.catalogListening === this && lifetime() && admitted(scope)
        if (!current()) return false
        val previous = now?.takeIf { it.radio && selected(it) }
        cancelNext()
        if (previous != null) exhausted(previous)
        val seed = when (request) {
            is CatalogPlay.One -> return install(scope, request.song, null, null, lifetime.wireCurrent, ::current)
            is CatalogPlay.Radio -> request.seed
        }
        fun song(key: RadioSourceKey, mode: SongRadioMode) = ContextRadio(scope,
            key.copy(variation = kotlin.random.Random.nextInt(1, Int.MAX_VALUE)), graph.api).also { cursor ->
            val initial = cursor.restrict("catalog")
            if (mode != initial.mode) cursor.change(initial, mode)
        }
        val route = when (seed) {
            is CatalogSeed.Song -> Station(song(RadioSourceKey(seedMbid = seed.id.value), SongRadioMode.Playlist), null)
            is CatalogSeed.Library -> Station(song(RadioSourceKey(seeds = listOf(seed.track)), seed.mode), null)
            is CatalogSeed.Page -> {
                val page = seed.cursor
                val valid = page.captureMode()
                if (!valid() || page.scope.epoch != scope.epoch) return false
                if (autoCurrent == null) Station(page.catalogStation(), null, valid)
                else if (page.state.value.sources == "catalog") Station(page, Follow(page, autoCurrent))
                else return false
            }
        }
        val calls = DiscoveryCalls()
        return try {
            advanceStation(scope, route, null, calls, lifetime.wireCurrent, ::current)
        } finally { calls.cancel() }
    }

    private suspend fun advanceStation(scope: AccountScope, route: Station, pending: Next?, calls: DiscoveryCalls,
        wire: () -> Boolean, current: () -> Boolean): Boolean {
        val page = route.page
        if (page.scope.epoch != scope.epoch) return false
        val job = currentCoroutineContext().job
        // An explicit start must not retry a failed station on its own over a playing queue.
        val automaticStart = pending == null && route.automatic != null
        val limit = if (pending == null && !automaticStart) 1 else RADIO_PAGE_LIMIT
        val budget = RadioReadBudget()
        repeat(limit) {
            val active = if (automaticStart) Station(page, route.automatic) else route
            fun live() = current() && active.enabled() && page.state.value.sources == "catalog"
            if (!live()) return false
            val rows = page.load(page.continuation(), emptySet(), calls, budget = budget) {
                job.isActive && wire() && active.enabled()
            }?.rows
            if (automaticStart && !active.enabled()) return@repeat
            if (rows.isNullOrEmpty()) return false
            for (row in rows) {
                val head = page.state.value
                fun eligible() = live() && page.current(head) && head.rows?.firstOrNull() === row
                if (!eligible()) return@repeat
                val song = (row as? RadioPick.Stream)?.recording ?: return false
                if (install(scope, song, active, pending, wire, ::eligible)) return true
                if (!eligible()) return@repeat
                page.consume(head, row)
            }
        }
        return false
    }

    private suspend fun install(scope: AccountScope, song: CatalogEntry, route: Station?, pending: Next?,
        wire: () -> Boolean, current: () -> Boolean, contextual: Follow? = null): Boolean {
        val copy = song.copy ?: return false
        // An older in-flight sources reply cannot undo a later Keep or Wrong version.
        fun eligible() = graph.catalogEdits.unchanged(scope, song)
        fun wireCurrent() = wire() && eligible() && route?.enabled() != false
        if (song.trackId != null || !current() || !eligible()) return false
        val id = DISCOVERY_PREVIEW_PREFIX + UUID.randomUUID()
        val title = listOf(song.title, song.version).filter(String::isNotBlank).joinToString(" · ")
        val item = MediaItem.Builder().setMediaId(id).setUri(Uri.parse("soundqpreview://play/" + id.substringAfter(':')))
            .setMimeType("audio/mpeg").setMediaMetadata(MediaMetadata.Builder().setTitle(title.take(512))
                .setArtist(song.artist.take(512)).setIsBrowsable(false).setIsPlayable(true).build()).build()
        val input = graph.api.catalogStream(scope, copy, ::wireCurrent)
        val release: (suspend (() -> Boolean) -> Boolean)? = if (contextual != null) { valid ->
            val calls = DiscoveryCalls()
            input.onStandbyCancelled = calls::cancel
            try {
                valid() && withContext(Dispatchers.IO) {
                    val check = graph.api.music.sources(scope, copy.recording, calls = calls, valid = { !input.canceled && wireCurrent() })
                    check.recording.trackId == null && check.sources.any { it.match == CatalogMatch.Authorized && it.copy == copy }
                } && valid()
            } finally { input.onStandbyCancelled = null; calls.cancel() }
        } else if (pending == null) null else { valid ->
            // Keep exactly one paused, sealed spare deck. No stale authorization from the rank or stream.
            input.onStandbyCancelled = pending::cancel
            try {
                if (valid()) pending.demand.await()
                valid() && withContext(Dispatchers.IO) {
                    val check = graph.api.music.sources(scope, copy.recording, calls = pending.calls, valid = ::wireCurrent)
                    check.recording.trackId == null && check.sources.any { it.match == CatalogMatch.Authorized && it.copy == copy }
                } && valid()
            } finally { input.onStandbyCancelled = null }
        }
        val deadline = currentCoroutineContext()[RadioDeadline]
        deadline?.opening = input
        incoming = id
        val automatic = contextual ?: route?.automatic
        val accepted = try {
            // The standby job finishes before native Play. Carry the setting check,
            // not the completed job, across the final dispatch.
            val firstPlay = if (pending == null && automatic != null) ::wireCurrent else automatic?.let { it::enabled }
            player.prepareDiscoveryPreview(item, input, scope, release, firstPlay,
                radioSkip = contextual?.skipFrom != null, automaticTail = automatic != null) { current() && eligible() }
        } catch (cancelled: CancellationException) { throw cancelled }
        // A missing Library receipt is not a bad song. Do not reopen the stream or try another rank.
        catch (e: NativeCallbackPlayer.PreviewHandoffUnavailable) { throw e }
        catch (_: Exception) { false }
        finally {
            deadline?.opening = null
            if (incoming == id) incoming = null
        }
        if (!accepted) return false
        next = null
        station = route
        follow = contextual
        route?.exclude(song)
        automatic?.publishParkedRows()
        val installed = CatalogNow(scope, song, id, route != null || contextual != null,
            automaticPage = automatic?.page, parked = automatic?.parked)
        now = installed
        if (!selected(installed)) return false
        if (pending == null) retireTail()
        play()
        if (route != null && selected(installed) && next == null && player.playWhenReady) prime(installed)
        return true
    }

    private fun prime(item: CatalogNow) {
        val route = station ?: return
        if (!route.enabled()) return exhausted(item)
        val pending = Next(item, graph.contextStarts.observeSelection())
        next = pending
        pending.job = jobs.launch {
            val worker = currentCoroutineContext().job
            fun wire() = worker.isActive && pending.command() && route.enabled() && graph.session.previewOwnerCurrent(item.scope)
            fun current() = next === pending && wire() && selected(item) && player.playWhenReady && admitted(item.scope)
            try {
                advanceStation(item.scope, route, pending, pending.calls, ::wire, ::current)
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { /* A failed page is terminal, never a fallback to an excerpt. */ }
            finally {
                pending.calls.cancel()
                if (next === pending) {
                    val canFinish = current()
                    next = null
                    if (canFinish && pending.requested) player.stop()
                    else if (selected(item) && player.playWhenReady) {
                        val edited = pending.requested && worker.isActive && pending.command() && admitted(item.scope) &&
                            route.automatic?.enabled() == true && !route.enabled() && player.awaitingCatalog
                        if (!edited || !ended(item.occurrence)) exhausted(item)
                    }
                }
            }
        }
    }

    private fun exhausted(item: CatalogNow) {
        now = item.stationState(exhausted = true)
        // A new command can retire the old source check, then itself fail. Don't leave
        // the ended selection waiting for an advancement that can no longer arrive.
        if (player.awaitingCatalog) player.releaseCatalog(item.occurrence)
    }

    /** Only automatic radio has a completed or explicitly skipped Library traversal. */
    fun enqueueManual(row: MediaItem) {
        val route = checkNotNull(automaticOwner)
        val item = checkNotNull(now)
        // Off withdraws automatic recommendations, not the parked Library queue.
        val preferences = graph.listeningPreferences
        val mode = preferences.state.value
        val off = mode.ready && !mode.error && mode.mode == EndOfQueue.Off && !preferences.modeChangeInProgress
        check(owns(item) && admitted(item.scope) &&
            (route.enabled() || off && route.selection() && route.page.state.value.sources == route.sources) &&
            graph.session.remoteCurrent(item.scope) && graph.session.discoveryCurrent(item.scope))
        player.enqueueDuringRadio(item.occurrence, row)
        useQueue(route)
        route.publishParkedRows()
        if (item.advancing || item.exhausted) now = item.stationState()
        if (player.awaitingCatalog && player.playWhenReady) playManual(route, item)
    }

    private fun playManual(route: Follow, item: CatalogNow): Boolean {
        if (!route.selection() || !admitted(item.scope) || !player.hasParkedNext()) return false
        librarySelection = route.selection
        return player.playParkedNext(item.occurrence)
    }

    private fun ended(occurrence: String): Boolean {
        val item = now ?: return false
        if (item.occurrence != occurrence || !selected(item)) return false
        follow?.let { if (player.hasParkedNext()) return playManual(it, item) }
        // Changing the shared page retires the staged source, not the listener's radio choice.
        val continuation = follow ?: station?.takeUnless { it.enabled() }?.automatic?.also {
            if (it.page.state.value.sources != "catalog") return false
            useQueue(it)
        }
        continuation?.let { route ->
            if (!route.enabled()) return false
            // A slow explicit skip can outlast the outgoing stream. Keep its single request.
            if (item.advancing && route.pending?.isActive == true) return true
            advanceContext(route, item) { selected(item) && player.awaitingCatalog && player.playWhenReady }
            return true
        }
        if (!item.radio) return false
        return advance(item)
    }

    private fun advance(item: CatalogNow): Boolean {
        if (station?.enabled() != true) return false
        val pending = next ?: return false
        if (pending.current.occurrence != item.occurrence || !pending.command() || pending.job?.isActive != true) return false
        if (!pending.requested) {
            now = item.stationState(advancing = true)
            pending.demand.complete(Unit)
        }
        return true
    }

    fun skip(item: CatalogNow) {
        if (!owns(item) || !item.radio || item.advancing || !player.playWhenReady) return
        follow?.let { route ->
            if (player.hasParkedNext()) { playManual(route, item); return }
            if (player.awaitingCatalog || !route.enabled() || item.exhausted) return
            val advancing = item.stationState(advancing = true)
            now = advancing
            advanceContext(route, advancing) { owns(advancing) && player.playWhenReady }
            return
        }
        if (!advance(item)) exit(item)
    }

    /** The source decision is not a new transport command. A later selection can still be loading. */
    fun rejected(item: CatalogNow) {
        if (!owns(item)) return
        clear(); player.releaseCatalog(item.occurrence)
    }

    fun exit(item: CatalogNow) {
        if (!owns(item)) return
        graph.contextStarts.retire()
        clear(); player.stop()
    }
}
