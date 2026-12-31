package com.soundq.android.product

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.*
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.*
import com.soundq.android.data.offline.DownloadStatus
import com.soundq.android.data.playlists.*
import com.soundq.android.data.trackdetails.PlayerDetailsCapture
import com.soundq.android.playback.*
import com.soundq.android.product.artwork.TrackArtwork
import com.soundq.android.product.discovery.CatalogRowActions
import com.soundq.android.product.discovery.rememberCatalogRows
import com.soundq.android.product.playlists.PlaylistManagementFeedback
import com.soundq.android.product.playlists.PlaylistMembershipSheet
import com.soundq.designsystem.*
import kotlinx.coroutines.*
import java.util.concurrent.atomic.AtomicBoolean

private class RadioSource(val scope: AccountScope, val title: String, val query: SongRadioQuery,
    val playlist: PlaylistDetail? = null, val playing: TrackId? = null, val current: () -> Boolean)

@Composable internal fun PlaylistRadioEntry(model: ProductViewModel, capture: PlaylistPlaybackCapture,
    management: PlaylistManagementActions?, admit: () -> Boolean, visible: () -> Boolean) {
    val detail = capture.detail
    if (detail.tracks.isEmpty()) return
    val source = remember(RowIdentity(detail), capture.version, capture.playbackVersion) {
        RadioSource(capture.scope, detail.tracks.last().title,
            SongRadioQuery(detail.tracks.asReversed().map { it.id }), detail) {
            visible() && model.graph.playlistDetail.ownsPlayback(capture)
        }
    }
    val open = key(detail.playlist.id) { rememberSongRadio(model, source, management, null, admit) }
    if (LocalDensity.current.fontScale >= 1.3f) SoundQIconButton(SoundQIcon.Note, "Song radio", open, outlined = false)
    else TextButton(open, Modifier.heightIn(min = 48.dp).semantics { contentDescription = "Song radio" }) {
        Text("Radio", color = SoundQ.colors.primary, style = SoundQ.typography.body)
    }
}

@Composable internal fun rememberQueueRadio(model: ProductViewModel, playback: PlaybackProjection,
    capture: PlayerDetailsCapture, libraryActions: LibraryPlaylistActions?, visible: () -> Boolean,
    onStation: () -> Unit): (() -> Unit)? {
    // Reuse the player's accepted server occurrence, not its ticking clock or a cached Library row.
    val source = remember(capture.scope.epoch, playback.sessionIdentity, playback.sourceQueueIncarnation,
        playback.selectionIncarnation, playback.selectedOccurrence, playback.queueRevision) {
        val index = playback.queue.indexOfFirst { it.occurrenceId == playback.selectedOccurrence }
        val row = playback.queue.getOrNull(index) ?: return@remember null
        fun serverId(item: QueueOccurrence): TrackId? {
            val ref = item.ref as? PlaybackRef.Server ?: return null
            return ref.trackId.takeIf { ref.endpoint == model.graph.endpoint.identity &&
                ref.account == capture.scope.accountId && ref.id == item.trackId }
        }
        if (serverId(row) != capture.trackId) return@remember null
        // Starting in the full Library doesn't mean the listener picked every song in it.
        // Keep the playing song, explicit requests and other listening contexts.
        fun contextId(item: QueueOccurrence) = if (item.wholeLibrary && item.occurrenceId != row.occurrenceId) null else serverId(item)
        val history = playback.queue.take(index + 1).asReversed().mapNotNull(::contextId)
        val upcoming = playback.queue.drop(index + 1).mapNotNull(::contextId)
        RadioSource(capture.scope, row.title, SongRadioQuery(history, upcoming), playing = capture.trackId) {
            visible() && capture.valid() && model.playback.value.queueRevision == playback.queueRevision
        }
    } ?: return null
    return rememberSongRadio(model, source, null, libraryActions, { true }, onStation)
}

@Composable private fun rememberSongRadio(model: ProductViewModel, source: RadioSource,
    management: PlaylistManagementActions?, libraryActions: LibraryPlaylistActions?, admit: () -> Boolean,
    onStation: () -> Unit = {}): () -> Unit {
    val session = model.graph.session
    val revision by session.scopeRevision.collectAsStateWithLifecycle()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var visit by remember(revision, source.scope.epoch) { mutableStateOf<AtomicBoolean?>(null) }
    fun close() { visit?.set(false); visit = null }
    DisposableEffect(lifecycle, revision, source.scope.epoch) {
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_PAUSE) close() }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); close() }
    }
    fun available() = session.remoteCurrent(source.scope) && source.current()
    val open: () -> Unit = {
        if (visit == null && available() && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && admit())
            visit = AtomicBoolean(true)
    }
    val active = visit ?: return open
    if (!available()) return open
    key(active) {
        val openingAck = remember { model.playlistManagement.value.ack }
        val catalogRows = rememberCatalogRows(model, source.scope)
        var mode by remember { mutableStateOf(SongRadioMode.Playlist) }
        var hidden by remember { mutableStateOf(listOf<TrackId>()) }
        var retry by remember { mutableIntStateOf(0) }
        val request = remember(source, mode, retry) { LibraryRowLifetime { active.get() && available() } }
        DisposableEffect(request) { onDispose { request.close() } }
        key(request) {
            RadioPage(model, source, mode, request, management, libraryActions, hidden, openingAck, catalogRows,
                onHidden = { hidden = it }, reload = { request.close(); mode = it; retry++ },
                stationStarted = { if (active === visit) { close(); onStation() } },
                close = { if (active === visit) close() })
        }
    }
    return open
}

@Composable private fun RadioPage(model: ProductViewModel, source: RadioSource, mode: SongRadioMode,
    request: LibraryRowLifetime, management: PlaylistManagementActions?, libraryActions: LibraryPlaylistActions?,
    hidden: List<TrackId>, openingAck: PlaylistAddAck?, catalogRows: CatalogRowActions, onHidden: (List<TrackId>) -> Unit,
    reload: (SongRadioMode) -> Unit, stationStarted: () -> Unit, close: () -> Unit) {
    val graph = model.graph
    var results by remember { mutableStateOf<List<RadioRecommendation>?>(null) }
    var failed by remember { mutableStateOf(false) }
    var selected by remember { mutableStateOf<RadioRecommendation?>(null) }
    var notice by remember { mutableStateOf<String?>(null) }
    var picker by remember { mutableStateOf<MembershipPickerActions?>(null) }
    val managementState by model.playlistManagement.collectAsStateWithLifecycle()
    val pending = management != null && managementState.kind == PlaylistManagementKind.Add && managementState.outcome == MutationOutcome.Pending
    val library by model.library.collectAsStateWithLifecycle()
    val playback by model.playback.collectAsStateWithLifecycle()
    val downloads by model.downloads.collectAsStateWithLifecycle()
    val listScroll = rememberScrollState()
    val actionScroll = rememberScrollState()
    LaunchedEffect(request) {
        val job = currentCoroutineContext().job
        try {
            val rows = withContext(Dispatchers.IO) {
                graph.api.songRadio(source.scope, source.query, mode) { job.isActive && request.current() }
            }
            if (request.current()) results = rows
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { if (request.current()) failed = true }
    }
    val pickerRoute = if (source.playlist != null) null else libraryActions ?: remember { model.libraryPlaylistActions() }
    DisposableEffect(pickerRoute) { onDispose { if (libraryActions == null) pickerRoute?.close() } }
    picker?.let { actions ->
        val state by model.playlistMembership.collectAsStateWithLifecycle()
        DisposableEffect(actions) { onDispose { actions.close() } }
        PlaylistMembershipSheet(state, actions) { actions.close(); picker = null }
        return
    }
    val selection = selected
    fun back() { if (selection == null) close() else selected = null }
    SoundQSheet("Song radio", close, scrollState = if (selection == null) listScroll else actionScroll,
        onEscape = ::back, presentation = SoundQSheetPresentation.Actions) {
        BackHandler(onBack = ::back)
        val inset = Modifier.padding(horizontal = SoundQ.spacing.gutter, vertical = SoundQ.spacing.small)
        if (selection == null) {
            SoundQTabs(listOf("Playlist", "Mix"), mode.ordinal) { index ->
                if (!pending && index != mode.ordinal && request.current()) reload(SongRadioMode.entries[index])
            }
            Text("Based on ${source.title}", inset, style = SoundQ.typography.body, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (mode == SongRadioMode.Mix) Text("Within 5% of the tempo. Similar energy and genre come before key.",
                inset, style = SoundQ.typography.caption, color = SoundQ.colors.muted)
            DisposableEffect(catalogRows) { onDispose { catalogRows.clear() } }
            // The explicit catalog action means this song, not its queue history.
            val seed = remember(request) {
                com.soundq.android.data.discovery.CatalogSeed.Library(source.playing?.let(::listOf) ?: source.query.seeds)
            }
            com.soundq.android.product.discovery.CatalogRadioAction(catalogRows, seed,
                { request.current() && selected == null && picker == null }, stationStarted)
            catalogRows.error?.let { com.soundq.android.product.discovery.CatalogNotice(it) }
            if (hidden.isNotEmpty()) SongActionRow("Undo dismissal", {
                if (request.current()) onHidden(hidden.dropLast(1))
            }, SoundQIcon.Retry, horizontalPadding = SoundQ.spacing.gutter)
            notice?.let { Text(it, inset.semantics { liveRegion = LiveRegionMode.Polite }, style = SoundQ.typography.caption) }
            if (management != null && managementState.kind == PlaylistManagementKind.Add &&
                managementState.playlist?.id == source.playlist?.playlist?.id &&
                (managementState.outcome != MutationOutcome.Confirmed || managementState.ack !== openingAck)) {
                Column(inset) { PlaylistManagementFeedback(managementState, management) }
            }
            val rows = results?.filterNot { it.track.id in hidden }
            when {
                failed -> Column(inset) { SoundQFeedback("Could not load suggestions", FeedbackKind.Error,
                    action = "Retry", onAction = { if (request.current()) reload(mode) }) }
                rows == null -> repeat(3) { SoundQMediaRowSkeleton() }
                rows.isEmpty() -> Text(when {
                    !results.isNullOrEmpty() -> "All suggestions dismissed."
                    mode == SongRadioMode.Mix -> "No tempo matches for this song."
                    else -> "No new matches in your Library."
                }, inset, style = SoundQ.typography.body)
            }
        } else SongActionRow("Back to suggestions", ::back, SoundQIcon.Back, horizontalPadding = SoundQ.spacing.gutter)
        results.orEmpty().filter { it.track.id !in hidden && (selection == null || it === selection) }.forEach { row ->
            key(row.track.id) {
                val track = row.track
                val known = remember(library, track) { graph.track(track.id) }
                val bpm = row.bpm ?: library.analysis[track.id]?.bpm?.takeIf {
                    graph.library.projectionScope(library)?.epoch == source.scope.epoch && it.isFinite() && it > 0
                }
                val tempo = bpm?.let { "${java.math.BigDecimal.valueOf(it).setScale(1, java.math.RoundingMode.HALF_UP).stripTrailingZeros().toPlainString()} BPM" }
                val artist = track.artist.ifBlank { "Unknown artist" }
                val subtitle = if (selection == null && track.album.isNotBlank()) "$artist · ${track.album}" else artist
                val facts = listOfNotNull(tempo, row.reason.label).joinToString(" · ")
                fun select() { if (request.current() && !pending) { selected = if (selection == null) row else null; notice = null } }
                val target = management?.capture()?.takeIf { it.detail === source.playlist && !it.playlist.draft.isPublic }
                fun add(to: PlaylistManagementTarget) {
                    val work = graph.playlistManagement.addHarmonic(to, track.id,
                        requirePrivateAtWrite = true, admit = request::current)
                    if (work != null) model.viewModelScope.launch(Dispatchers.IO) { work() }
                    else notice = "Could not add this song. Check the playlist."
                }
                Row(Modifier.fillMaxWidth().mediaRowBottomRule(), verticalAlignment = Alignment.CenterVertically) {
                    SoundQMediaRow(track.title, subtitle, false, ::select, if (selection == null) ::select else null,
                        modifier = Modifier.weight(1f),
                        artwork = { TrackArtwork(graph, source.scope, known ?: track, request::current, sourceOwner = request) },
                        supporting = facts, supportingMaxLines = if (LocalDensity.current.fontScale >= 1.3f) 3 else 1)
                    if (selection == null && target != null) {
                        SoundQIconButton(SoundQIcon.Plus, "Add to this playlist: ${track.title}", {
                            if (request.current() && selected == null && picker == null && !pending && track.id !in hidden) add(target)
                        }, enabled = !pending, outlined = false)
                    }
                }
                if (selection === row) {
                    if (track.album.isNotBlank()) Text("Album: ${track.album}", inset, style = SoundQ.typography.caption)
                    fun active() = request.current() && selected === row && picker == null
                    val canQueue = playback.allowsRadioNext(source.scope)
                    SongActionRow("Play next", {
                        if (active() && model.playback.value.allowsRadioNext(source.scope)) {
                            synchronized(graph.session) {
                                if (graph.session.remoteCurrent(source.scope)) graph.rememberTracks(listOf(track))
                            }
                            if (active()) {
                                model.controller.enqueue(track, next = true, expectedEpoch = source.scope.epoch)
                                selected = null; notice = "Play next requested for ${track.title}"
                            }
                        }
                    }, SoundQIcon.Next, enabled = canQueue, horizontalPadding = SoundQ.spacing.gutter)
                    SoundQDivider()
                    SongActionRow(if (source.playlist == null) "Add to playlist" else "Add to this playlist", {
                        if (active()) {
                            if (target != null) {
                                add(target)
                            } else {
                                picker = pickerRoute?.openRadio(source.scope, row, request::current)
                                if (picker == null) notice = "Could not open playlists." else if (model.playlistMembership.value.outcome == null) picker?.reload()
                            }
                            selected = null
                        }
                    }, SoundQIcon.Plus, value = source.playlist?.playlist?.name,
                        enabled = target != null || pickerRoute != null, horizontalPadding = SoundQ.spacing.gutter)
                    SoundQDivider()
                    val status = downloads.rows.firstOrNull { it.track.id == track.id }?.status
                    val download = when (status) {
                        DownloadStatus.Complete -> "Downloaded"
                        DownloadStatus.Downloading -> "Downloading"
                        else -> "Download"
                    }
                    SongActionRow(download, {
                        if (active()) {
                            selected = null
                            notice = "Download requested for ${track.title}"
                            model.viewModelScope.launch {
                                withContext(Dispatchers.IO) {
                                    if (!request.current()) return@withContext
                                    graph.downloads.load(source.scope)
                                    graph.downloads.claim(source.scope, track, request::current)?.let(graph.downloads::transfer)
                                }
                                if (request.current()) {
                                    val done = model.downloads.value.rows.any { it.track.id == track.id && it.status == DownloadStatus.Complete }
                                    notice = if (done) "Downloaded ${track.title}" else "Could not download ${track.title}"
                                }
                            }
                        }
                    }, SoundQIcon.Download, enabled = status != DownloadStatus.Complete && status != DownloadStatus.Downloading,
                        horizontalPadding = SoundQ.spacing.gutter)
                    SoundQDivider()
                    SongActionRow("Dismiss for this session", {
                        if (active()) { onHidden(hidden + track.id); selected = null }
                    }, SoundQIcon.Close, horizontalPadding = SoundQ.spacing.gutter)
                }
            }
        }
    }
}

private fun PlaybackProjection.allowsRadioNext(scope: AccountScope) =
    connection == PlaybackProjection.Connection.Connected && source == PlaybackSource.Queue &&
        (queue.isEmpty() || accountEpoch == scope.epoch) && QueuePolicy.acceptsAppend(queue.size, 1)
