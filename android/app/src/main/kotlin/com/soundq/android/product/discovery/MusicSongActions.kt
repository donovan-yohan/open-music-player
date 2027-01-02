package com.soundq.android.product.discovery

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.ime
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.*
import com.soundq.android.data.catalog.*
import com.soundq.android.data.discovery.*
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.playback.CatalogPlay
import com.soundq.android.playback.PlaybackSource
import com.soundq.android.product.ProductViewModel
import com.soundq.designsystem.SoundQRowImport
import kotlinx.coroutines.*

/** One song on one row. [key] is the row's own accepted object, so two rows of one recording stay apart. */
internal class MusicSong(val key: Any, val facts: SongFacts, val trackId: TrackId? = null, val entry: CatalogEntry? = null,
    val artists: List<DiscoverArtistCredit> = emptyList(), val album: ReleaseGroupMbid? = null) {
    val recording get() = facts.recording
    /** What a screen reader needs to tell this song from another with the same title. */
    val spoken get() = spoken(facts.title, facts.artist, facts.version)
}

internal fun CatalogEntry.song(cover: ReleaseGroupMbid? = this.cover): MusicSong {
    val covers = listOfNotNull(cover?.let { CaaArtworkRef.Group(it) })
    val artists = artists.map { DiscoverArtistCredit(it, artist) }
    return MusicSong(this, SongFacts(recording, title, artist, album, version, durationMs?.takeIf { it > 0 }, covers, indexRef), trackId, this, artists, group)
}

internal fun RadarSong.song() = MusicSong(this, SongFacts(recording, title, artist, covers = listOfNotNull(artwork)),
    artists = creditedSeeds.take(1).map { DiscoverArtistCredit(it, artist) }, album = releaseGroupMbid)

/** Where a row stands right now, so a late answer can tell whether the listener is still looking at it. */
internal class SongPlace(val current: () -> Boolean, val onScreen: () -> Boolean = { true })

internal enum class SourceIntent { Play, Add }
/** One Choose source visit. Its song never changes, whatever upload is picked. */
internal class SourceRequest(val row: MusicSong, val intent: SourceIntent, val place: SongPlace, val first: UploadPage? = null,
    /** An upload that already failed for this song, and what to say on its row. */
    val marked: Pair<ImportSource, String>? = null, val automatic: ImportSource? = null) {
    val song get() = row.facts
    /** What the sheet has found and what is typed in it. It lasts as long as the sheet is open, whoever draws it. */
    val search by lazy { SourceSearch(this) }
}

internal class SongRow(val trackId: TrackId?, val lengthMs: Long?, val adding: SoundQRowImport, val preparing: Boolean, val note: String?,
    val playing: Boolean)

/** Playing a source either starts, turns out to have no audio, or fails for a reason that says nothing about it. */
internal enum class Audition { Started, NoAudio, Failed, Retired }

/**
 * Taps on songs for one page. Retiring it drops pending reads and sheets. It never stops playback that started, nor
 * an Add the server was already asked for.
 */
internal class MusicSongActions(private val model: ProductViewModel, val scope: AccountScope, private val work: CoroutineScope,
    private val root: RadarArtworkRoute, private val sheet: SheetSlot = SheetSlot()) {
    private class Pending(val key: Any) { var job: Job? = null }
    private var preparing by mutableStateOf<Pending?>(null)
    private var failed by mutableStateOf<Map<Any, String>>(emptyMap())
    private var attention = Any()
    internal var keyboard = false
    internal var announce: (String) -> Unit = {}
    /** New releases can come from a server that only knows the older Add. */
    internal var olderAdd: ((MusicSong, SongPlace) -> Unit)? = null
    internal var olderState: (MusicSong) -> SoundQRowImport = { SoundQRowImport.Idle }
    var surface by mutableStateOf<RadarArtworkRoute?>(null)
        private set
    var menu by mutableStateOf<Pair<MusicSong, SongPlace>?>(null)
        private set
    var choosing by sheet::request
        private set
    private val adds get() = model.graph.musicAdds

    fun setActive(active: Boolean) {
        if (active) { if (surface == null) surface = RadarArtworkRoute(root = root) } else pause()
    }
    private fun pause() {
        surface?.retire(); surface = null
        preparing?.job?.cancel(); preparing = null
        attention = Any()
    }
    /** The listener moved on. Nothing pending may act on the page they left. */
    fun clear() {
        val active = surface != null
        pause(); menu = null; choosing = null; failed = emptyMap()
        if (active) surface = RadarArtworkRoute(root = root)
    }
    /** Another screen takes over. An open Choose source belongs to its page, not to this. */
    fun leave() { pause(); menu = null }
    fun closeMenu() { menu = null }
    fun closeSource(request: SourceRequest) { if (choosing === request) choosing = null }

    @Composable fun row(song: MusicSong): SongRow {
        val all by adds.state.collectAsStateWithLifecycle()
        val playback by model.playback.collectAsStateWithLifecycle()
        val sounding by adds.sounding.collectAsStateWithLifecycle()
        val changes by adds.changes.collectAsStateWithLifecycle()
        val add = all[song.recording]?.takeIf { adds.find(scope, song.recording) === it }
        val track = copy(song, add, changes)
        val adding = when {
            add?.busy == true -> SoundQRowImport.Active
            track != null -> SoundQRowImport.Complete
            add?.phase == AddPhase.Failed -> SoundQRowImport.Failed
            add?.phase == AddPhase.Unknown -> SoundQRowImport.Unknown
            else -> olderState(song)
        }
        val note = if (track != null || add?.busy == true) null else failed[song.key]
            ?: add?.takeIf { it.phase == AddPhase.Failed }?.let { it.usedBy?.let(DiscoverCopy::alreadySaved) ?: DiscoverCopy.COULD_NOT_ADD }
            ?: DiscoverCopy.NEEDS_SOURCE.takeIf { add != null && add.need != SourceNeed.None && add.pick == null }
        val playing = if (playback.source == PlaybackSource.DiscoveryPreview) sounding?.first == song.recording && playback.title == song.facts.title
            else track != null && playback.queue.firstOrNull { it.occurrenceId == playback.selectedOccurrence }?.trackId
                ?.let { it > 0 && changes.newest(TrackId(it)) == track } == true
        return SongRow(track, add?.lengthMs ?: song.facts.lengthMs, adding, preparing?.key === song.key, note, playing)
    }
    fun track(song: MusicSong) = copy(song, adds.find(scope, song.recording), adds.changes.value)
    /** The server's answer is as old as the row. A copy removed since is no copy, one saved since counts, and a replaced one is the new one. */
    private fun copy(song: MusicSong, add: SongAdd?, changes: LibraryChanges) = listOfNotNull(song.trackId, add?.track, add?.copy).firstNotNullOfOrNull(changes::copy)

    private fun active(place: SongPlace) = surface?.current() == true && place.current() && model.graph.session.discoveryCurrent(scope)

    /** Plays the Library copy, or auditions an upload. An audition never saves the song. */
    fun tap(song: MusicSong, place: SongPlace) {
        if (!active(place) || preparing?.key === song.key) return
        begin(song)
        val track = track(song)
        val entry = when {
            track != null -> CatalogEntry(DiscoveryResultType.Song, song.recording.value, song.facts.title, song.facts.artist,
                song.facts.album, song.facts.version, durationMs = song.facts.lengthMs, trackId = track,
                accountCopy = song.entry?.accountCopy != false || song.trackId != track)
            song.entry?.copy != null -> song.entry.withoutTrack()
            else -> null
        }
        if (entry != null) {
            prepare(song, place) { valid ->
                if (!model.controller.startCatalog(scope, CatalogPlay.One(entry), valid) && valid()) {
                    // Looking for the copy can show that it was removed elsewhere. Then it plays like any song not saved.
                    if (track != null && track(song) == null) { preparing = null; tap(song, place) } else fail(song, DiscoverCopy.COULD_NOT_PLAY)
                }
            }
            return
        }
        val add = adds.find(scope, song.recording)
        add?.pick?.let { pick ->
            prepare(song, place) { valid ->
                settle(song, place, commanded(valid) { command -> audition(song.facts, pick.preview, command, valid) }, pick.source, null)
            }
            return
        }
        if (add != null && add.need != SourceNeed.None) { open(SourceRequest(song, SourceIntent.Play, place)); return }
        prepare(song, place) { valid -> match(song, place, valid) }
    }

    /** Any other playback command ends this read, even while no bytes arrive. */
    private suspend fun <T> commanded(valid: () -> Boolean, block: suspend (() -> Boolean) -> T): T = coroutineScope {
        val command = model.controller.captureContextRead(preview = true)
        val reading = coroutineContext.job
        val watcher = launch { while (valid() && command()) delay(50); reading.cancel() }
        try { block(command) } finally { watcher.cancel() }
    }

    private suspend fun match(song: MusicSong, place: SongPlace, valid: () -> Boolean) {
        var page: UploadPage? = null
        var automatic: Upload? = null
        val outcome = commanded(valid) { command ->
            fun wanted() = valid() && command()
            val found = try {
                withContext(Dispatchers.IO) { model.graph.api.musicReads.uploads(scope, song.recording, index = song.facts.index, edition = song.facts.edition, valid = ::wanted) }
            } catch (_: MusicRouteMissing) { return@commanded matchOlder(song, command, valid) }
            page = found
            automatic = found.uploads.firstOrNull { it.automatic }
            automatic?.let { audition(song.facts, it.preview, command, valid) }
        }
        val upload = automatic
        if (!valid()) return
        if (page == null) { if (outcome == Audition.NoAudio || outcome == Audition.Failed) fail(song, DiscoverCopy.COULD_NOT_PLAY) }
        else if (upload == null) needsSource(song, place, SourceIntent.Play, page)
        else {
            if (outcome == Audition.Started) adds.heard(scope, song.facts, upload.preview, upload.source)
            settle(song, place, outcome ?: Audition.Failed, upload.source, page)
        }
    }

    /** A server without uploads for a recording still finds one link, as before. */
    private suspend fun matchOlder(song: MusicSong, command: () -> Boolean, valid: () -> Boolean): Audition {
        val source = withContext(Dispatchers.IO) { model.graph.api.recordingPreviewSource(scope, song.recording) { valid() && command() } }
        return if (source == null) Audition.NoAudio else audition(song.facts, source, command, valid)
    }

    private fun settle(song: MusicSong, place: SongPlace, outcome: Audition, source: ImportSource, page: UploadPage?) {
        when (outcome) {
            Audition.NoAudio -> needsSource(song, place, SourceIntent.Play, page, source)
            Audition.Failed -> fail(song, DiscoverCopy.COULD_NOT_PLAY)
            else -> Unit
        }
    }

    /** Hands audio to the one playback service. The song's own name and cover show while it plays. */
    private suspend fun audition(song: SongFacts, source: ImportSource, command: () -> Boolean, valid: () -> Boolean): Audition {
        fun wanted() = valid() && command()
        if (!wanted()) return Audition.Retired
        return try {
            val started = model.controller.startDiscoveryPreview(scope, source, song.title, song.artist, song.covers.firstOrNull()?.entryUrl,
                wireValid = valid, valid = ::wanted)
            if (started) { adds.heard(scope, song, source); Audition.Started }
            else if (wanted()) Audition.Failed else Audition.Retired
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (error: Exception) {
            if (!wanted()) Audition.Retired
            else if ((error as? SafeFailure)?.reason == SafeFailure.Reason.AudioUnavailable) Audition.NoAudio else Audition.Failed
        }
    }
    /** From Choose source, where the listener picked this exact upload. */
    suspend fun hear(song: SongFacts, upload: Upload, valid: () -> Boolean): Audition =
        commanded(valid) { command -> audition(song, upload.preview, command, valid) }
    fun sounds(song: SongFacts, source: ImportSource) = adds.sounding.value?.let { it.first == song.recording && it.second.url == source.url } == true

    /** Add uses an upload chosen earlier in this session. Otherwise the server matches one. */
    fun add(song: MusicSong, place: SongPlace) {
        if (!active(place) || track(song) != null) return
        val token = begin(song, keepPlaying = true)
        val add = adds.find(scope, song.recording)
        if (add?.busy == true) return
        if (add != null && add.pick == null && add.need != SourceNeed.None) { open(SourceRequest(song, SourceIntent.Add, place)); return }
        send(song, place, token, add?.pick)
    }
    /** The same request again, for the same upload, whether it adds the song or replaces the copy that is there. */
    fun retry(song: MusicSong, place: SongPlace) {
        val add = adds.find(scope, song.recording)
        if (add?.pick == null || track(song) == null) { add(song, place); return }
        if (active(place) && !add.busy) send(song, place, begin(song, keepPlaying = true), add.pick)
    }
    private fun send(song: MusicSong, place: SongPlace, token: Any, upload: Upload?) {
        val replaces = track(song)
        val sent = adds.add(scope, song.facts, upload, replaces)
        announce(DiscoverCopy.adding(song.facts.title))
        work.launch {
            when (val outcome = sent.await()) {
                AddOutcome.NeedsSource -> if (attention === token) offer(SourceRequest(song, SourceIntent.Add, place))
                    else announce(DiscoverCopy.needsSourceSpoken(song.facts.title))
                AddOutcome.Failed -> announce(if (replaces != null) DiscoverCopy.couldNotReplace(song.facts.title) else DiscoverCopy.couldNotAdd(song.facts.title))
                AddOutcome.AlreadyYours -> announce(DiscoverCopy.ALREADY_YOURS)
                is AddOutcome.AlreadySaved -> announce(DiscoverCopy.alreadySaved(outcome.title))
                AddOutcome.Older -> if (attention === token) olderAdd?.invoke(song, place)
                else -> Unit
            }
        }
    }

    fun openMenu(song: MusicSong, place: SongPlace) {
        if (!active(place)) return
        begin(song, keepPlaying = true)
        menu = song to place
    }
    /** For a saved song too: it is how a bad copy is replaced. */
    fun choose(song: MusicSong, place: SongPlace) {
        if (!active(place)) return
        val used = adds.find(scope, song.recording)?.let { add -> add.pick?.let { pick -> add.usedBy?.let { pick.source to DiscoverCopy.alreadySaved(it) } } }
        open(SourceRequest(song, SourceIntent.Add, place, marked = used, automatic = adds.automatic(scope, song.recording)))
    }

    private fun begin(song: MusicSong, keepPlaying: Boolean = false): Any {
        if (!keepPlaying) { preparing?.job?.cancel(); preparing = null }
        failed = failed - song.key
        return Any().also { attention = it }
    }
    private fun prepare(song: MusicSong, place: SongPlace, block: suspend (() -> Boolean) -> Unit) {
        val request = Pending(song.key).also { preparing = it }
        request.job = work.launch(start = CoroutineStart.UNDISPATCHED) {
            val job = currentCoroutineContext().job
            fun valid() = job.isActive && preparing === request && active(place)
            try { block(::valid) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { if (valid()) fail(song, DiscoverCopy.COULD_NOT_PLAY) }
            finally { if (preparing === request) preparing = null }
        }
    }
    private fun fail(song: MusicSong, note: String) {
        failed = failed + (song.key to note)
        announce(DiscoverCopy.couldNotPlay(song.facts.title))
    }
    private fun needsSource(song: MusicSong, place: SongPlace, intent: SourceIntent, page: UploadPage?, unplayable: ImportSource? = null) {
        if (unplayable == null) adds.needsSource(scope, song.facts,
            if (page != null && page.failed.size == SourceProvider.entries.size) SourceNeed.CouldNotSearch else SourceNeed.NotFound)
        else fail(song, DiscoverCopy.COULD_NOT_PLAY)
        offer(SourceRequest(song, intent, place, page, unplayable?.let { it to DiscoverCopy.COULD_NOT_PLAY }))
    }
    /** Opens by itself only over the row that asked, and never over another sheet or the keyboard. */
    private fun offer(request: SourceRequest) {
        if (!active(request.place) || !request.place.onScreen() || menu != null || choosing != null || keyboard) {
            announce(DiscoverCopy.needsSourceSpoken(request.song.title))
            return
        }
        open(request)
    }
    private fun open(request: SourceRequest) { menu = null; choosing = request }
    /** Remembers a played choice, so Add does not ask again. */
    fun keep(request: SourceRequest, upload: Upload) { adds.chose(scope, request.song, upload) }
}

@Composable internal fun rememberMusicSongActions(model: ProductViewModel, scope: AccountScope, owner: Any, root: RadarArtworkRoute,
    shown: Boolean, sheet: SheetSlot? = null): MusicSongActions {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val work = rememberCoroutineScope()
    val view = LocalView.current
    val actions = remember(model, scope, owner, root, sheet) { MusicSongActions(model, scope, work, root, sheet ?: SheetSlot()) }
    actions.keyboard = WindowInsets.ime.getBottom(LocalDensity.current) > 0
    DisposableEffect(actions, view) {
        actions.announce = { text -> @Suppress("DEPRECATION") view.announceForAccessibility(text) }
        onDispose { actions.announce = {} }
    }
    DisposableEffect(actions, lifecycle, shown) {
        fun sync() = actions.setActive(shown && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
        val observer = LifecycleEventObserver { _, _ -> sync() }
        lifecycle.addObserver(observer); sync()
        onDispose { actions.setActive(false); lifecycle.removeObserver(observer) }
    }
    DisposableEffect(actions) { onDispose { actions.leave() } }
    return actions
}
