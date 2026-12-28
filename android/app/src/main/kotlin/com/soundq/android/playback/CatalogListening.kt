package com.soundq.android.playback

import android.net.Uri
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import com.soundq.android.AppGraph
import com.soundq.android.data.AccountScope
import com.soundq.android.data.Track
import com.soundq.android.data.catalog.RecordingMbid
import com.soundq.android.data.discovery.*
import com.soundq.android.data.preferences.EndOfQueue
import com.soundq.android.playback.nativeengine.NativeCallbackPlayer
import java.util.UUID
import kotlinx.coroutines.*

internal sealed interface CatalogPlay {
    class One(val song: CatalogEntry) : CatalogPlay
    class Radio(val seed: CatalogSeed) : CatalogPlay { init { require(seed !is CatalogSeed.Playlist) } }
}

/** Metadata for controls only. The service player owns the selection, clock and parked queue. */
internal class CatalogNow(val scope: AccountScope, val song: CatalogEntry, val occurrence: String, val radio: Boolean,
    val advancing: Boolean = false, val exhausted: Boolean = false)

/** Service-main work for one temporary listening session. Never inserts a Library or queue occurrence. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class CatalogListening(
    private val graph: AppGraph, private val player: NativeCallbackPlayer, private val jobs: CoroutineScope,
    private val admitted: (AccountScope) -> Boolean, private val retireTail: () -> Unit, private val play: () -> Unit,
) : Player.Listener {
    private class Station(val seed: CatalogSeed, val autoCurrent: (() -> Boolean)?) {
        fun enabled() = autoCurrent?.invoke() != false
        val recent = ArrayDeque<RecordingMbid>()
        fun exclude(song: CatalogEntry) {
            recent.addLast(song.recording)
            if (recent.size > 100) recent.removeFirst()
        }
    }
    private class Next(val current: CatalogNow, val command: () -> Boolean) {
        val calls = DiscoveryCalls()
        val demand = CompletableDeferred<Unit>()
        val requested get() = demand.isCompleted
        var job: Job? = null
        fun cancel() { calls.cancel(); job?.cancel() }
    }
    private var station: Station? = null
    private var next: Next? = null
    private var incoming: String? = null
    private var librarySelection: (() -> Boolean)? = null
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
    private fun clear() { cancelNext(); station = null; now = null }
    fun close() {
        player.removeListener(this); player.onCatalogEnd = null; player.onNaturalQueueEnd = null
        if (graph.catalogListening === this) { clear(); graph.catalogListening = null } else cancelNext()
    }

    override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
        if (graph.catalogListening !== this) return
        if (mediaItem?.mediaId != now?.occurrence && (incoming == null || incoming != mediaItem?.mediaId)) clear()
    }
    override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
        // A newer explicit selection can still be reading when this queue ends.
        librarySelection = if (playWhenReady && player.parkedQueue == null) graph.contextStarts.observeSelection() else null
        val item = now ?: return
        if (!selected(item) || !item.radio) return
        if (!playWhenReady) {
            cancelNext()
            if (item.advancing) now = CatalogNow(item.scope, item.song, item.occurrence, true)
        } else if (next == null && !item.exhausted) {
            prime(item)
            if (player.awaitingCatalog && !advance(item)) exhausted(item)
        }
    }
    override fun onPositionDiscontinuity(oldPosition: Player.PositionInfo, newPosition: Player.PositionInfo, reason: Int) {
        val item = now ?: return
        if (reason == Player.DISCONTINUITY_REASON_SEEK && selected(item) && item.radio && player.playWhenReady) {
            cancelNext()
            val resumed = CatalogNow(item.scope, item.song, item.occurrence, true)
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

    private fun continueLibrary(grant: MediaGrant, ended: () -> Boolean) {
        val preference = graph.listeningPreferences
        val mode = preference.state.value
        val scope = grant.scope
        if (!mode.ready || mode.error || mode.mode != EndOfQueue.DiscoveryRadio || preference.modeChangeInProgress ||
            librarySelection?.invoke() != true || !graph.session.remoteCurrent(scope) || !admitted(scope)) return
        val command = graph.contextStarts.observeIntent()
        fun optedIn() = !preference.modeChangeInProgress && preference.state.value === mode
        fun wire() = command() && optedIn() && graph.session.remoteCurrent(scope) && graph.session.discoveryCurrent(scope)
        fun current() = wire() && ended() && player.playbackState == Player.STATE_ENDED &&
            player.playWhenReady && player.repeatMode == Player.REPEAT_MODE_OFF && !player.hasNextMediaItem()
        // Dispatch after the ordinary completion and ENDED listeners have settled. A failed
        // or late automatic read leaves the queue at its end, without trying another mode.
        jobs.launch(Dispatchers.Main) {
            try {
                withTimeoutOrNull(15_000) {
                    start(scope, CatalogPlay.Radio(CatalogSeed.Library(listOf(grant.track))),
                        PreviewLifetime(::current, ::wire), autoCurrent = ::optedIn)
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { /* Optional catalog continuation is unavailable. */ }
        }
    }

    fun onEndModeChanged() {
        val item = now ?: return
        if (station?.enabled() != false || !selected(item)) return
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
        val route = (request as? CatalogPlay.Radio)?.let { Station(it.seed, autoCurrent) }
        val calls = DiscoveryCalls()
        try {
            val songs = when (request) {
                is CatalogPlay.One -> listOf(request.song)
                is CatalogPlay.Radio -> read(scope, requireNotNull(route), calls) { job.isActive && lifetime.wireCurrent() }
            }
            for (song in songs) {
                if (!current()) return false
                if (install(scope, song, route, null, lifetime.wireCurrent, ::current)) return true
                route?.exclude(song)
            }
            return false
        } finally { calls.cancel() }
    }

    private suspend fun read(scope: AccountScope, route: Station, calls: DiscoveryCalls, valid: () -> Boolean): List<CatalogEntry> {
        val omitted = route.recent.toList()
        return withContext(Dispatchers.IO) {
            suspendCancellableCoroutine { continuation ->
                continuation.invokeOnCancellation { calls.cancel() }
                if (continuation.isActive) continuation.resumeWith(runCatching {
                    graph.api.music.recommendations(scope, route.seed, omitted, calls, valid)
                })
            }
        }
    }

    private suspend fun install(scope: AccountScope, song: CatalogEntry, route: Station?, pending: Next?,
        wire: () -> Boolean, current: () -> Boolean): Boolean {
        val copy = song.copy ?: return false
        // An older in-flight sources reply cannot undo a later Keep or Wrong version.
        fun eligible() = graph.catalogEdits.unchanged(scope, song)
        fun wireCurrent() = wire() && eligible()
        if (song.trackId != null || !current() || !eligible()) return false
        val id = DISCOVERY_PREVIEW_PREFIX + UUID.randomUUID()
        val title = listOf(song.title, song.version).filter(String::isNotBlank).joinToString(" · ")
        val item = MediaItem.Builder().setMediaId(id).setUri(Uri.parse("soundqpreview://play/" + id.substringAfter(':')))
            .setMimeType("audio/mpeg").setMediaMetadata(MediaMetadata.Builder().setTitle(title.take(512))
                .setArtist(song.artist.take(512)).setIsBrowsable(false).setIsPlayable(true).build()).build()
        val input = graph.api.catalogStream(scope, copy, ::wireCurrent)
        val release: (suspend (() -> Boolean) -> Boolean)? = if (pending == null) null else { valid ->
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
        incoming = id
        val accepted = try {
            // The standby job finishes before native Play. Carry the setting check,
            // not the completed job, across the final dispatch.
            val firstPlay = if (pending == null && route?.autoCurrent != null) ::wireCurrent else route?.autoCurrent
            player.prepareDiscoveryPreview(item, input, scope, release, firstPlay) { current() && eligible() }
        } catch (cancelled: CancellationException) { throw cancelled }
        // A missing Library receipt is not a bad song. Do not reopen the stream or try another rank.
        catch (e: NativeCallbackPlayer.PreviewHandoffUnavailable) { throw e }
        catch (_: Exception) { false }
        finally { if (incoming == id) incoming = null }
        if (!accepted) return false
        next = null
        station = route
        route?.exclude(song)
        val installed = CatalogNow(scope, song, id, route != null)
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
                val songs = read(item.scope, route, pending.calls, ::wire)
                for (song in songs) {
                    if (!current()) return@launch
                    if (install(item.scope, song, route, pending, ::wire, ::current)) return@launch
                    if (current()) route.exclude(song)
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { /* A failed page is terminal, never a fallback to an excerpt. */ }
            finally {
                pending.calls.cancel()
                if (next === pending) {
                    val canFinish = current()
                    next = null
                    if (canFinish && pending.requested) player.stop()
                    else if (selected(item) && player.playWhenReady) exhausted(item)
                }
            }
        }
    }

    private fun exhausted(item: CatalogNow) {
        now = CatalogNow(item.scope, item.song, item.occurrence, true, exhausted = true)
        // A new command can retire the old source check, then itself fail. Don't leave
        // the ended selection waiting for an advancement that can no longer arrive.
        if (player.awaitingCatalog) player.releaseCatalog(item.occurrence)
    }

    private fun ended(occurrence: String): Boolean {
        val item = now ?: return false
        if (item.occurrence != occurrence || !item.radio || !selected(item)) return false
        return advance(item)
    }

    private fun advance(item: CatalogNow): Boolean {
        if (station?.enabled() != true) return false
        val pending = next ?: return false
        if (pending.current.occurrence != item.occurrence || !pending.command() || pending.job?.isActive != true) return false
        if (!pending.requested) {
            now = CatalogNow(item.scope, item.song, item.occurrence, true, advancing = true)
            pending.demand.complete(Unit)
        }
        return true
    }

    fun skip(item: CatalogNow) {
        if (!owns(item) || !item.radio || item.advancing || !player.playWhenReady) return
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
