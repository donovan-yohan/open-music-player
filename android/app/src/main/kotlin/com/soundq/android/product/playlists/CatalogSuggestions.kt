package com.soundq.android.product.playlists

import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.MutationOutcome
import com.soundq.android.data.catalog.RecordingMbid
import com.soundq.android.data.connect.FeatureFailure
import com.soundq.android.data.discovery.*
import com.soundq.android.data.playlists.*
import com.soundq.android.product.ProductViewModel
import com.soundq.android.product.discovery.*
import com.soundq.designsystem.*
import kotlinx.coroutines.*

@Composable internal fun CatalogSuggestions(model: ProductViewModel, actions: PlaylistManagementActions,
    target: PlaylistManagementTarget, visible: () -> Boolean, close: () -> Unit) {
    if (target.playlist.draft.isPublic || !target.detail.canManage) return
    val graph = model.graph
    val scope = target.route.scope
    val visit = catalogVisit(target) { visible() && actions.ownsMenu(target) && graph.session.discoveryCurrent(scope) }
    val player = rememberCatalogRows(model, scope)
    val management by model.playlistManagement.collectAsStateWithLifecycle()
    val openingAck = remember(target.route) { model.playlistManagement.value.ack }
    val busy = management.outcome == MutationOutcome.Pending || management.loading
    // Preserve the rank and dismissals during a series of adds, not the old callbacks.
    var generation by remember { mutableIntStateOf(0) }
    var songs by remember { mutableStateOf<List<CatalogEntry>?>(null) }
    var starters by remember { mutableStateOf(emptyList<LibraryStarter>()) }
    var hidden by remember { mutableStateOf(emptyList<RecordingMbid>()) }
    var earlier by remember { mutableStateOf(emptyList<RecordingMbid>()) }
    var submitted by remember { mutableStateOf<RecordingMbid?>(null) }
    var failed by remember { mutableStateOf(false) }
    val starting = remember(target.route) { target.detail.tracks.isEmpty() }
    val seed = remember(target) { CatalogSeed.Playlist(target.playlist.id) }
    val members = remember(target) { target.detail.tracks.mapTo(mutableSetOf()) { it.id } }
    LaunchedEffect(target, management) {
        val recording = submitted ?: return@LaunchedEffect
        if (busy || management.playlist?.id != target.playlist.id) return@LaunchedEffect
        if (management.outcome == MutationOutcome.Confirmed || management.reconciled) {
            if (management.observed != target.detail) return@LaunchedEffect
            if (management.outcome == MutationOutcome.Confirmed && management.ack != null) {
                songs = songs?.filterNot { it.recording == recording || it.trackId in members }
            } else {
                // A read after an uncertain POST is not an Add receipt. Ask the server
                // again, so a newly saved copy cannot return as an unsaved action.
                songs = null; generation++
            }
        }
        submitted = null
    }
    LaunchedEffect(visit, generation) {
        if (visit == null || songs != null || failed) return@LaunchedEffect
        val excluded = earlier + hidden
        try {
            val result = try {
                visit.read { calls, current -> graph.api.music.recommendations(scope, seed, excluded, calls, current) }
            } catch (e: FeatureFailure) {
                if (!starting || e.status != 404) throw e
                emptyList()
            }
            // Don't replace a dismissed batch, or a failed catalog read, with unrelated results.
            val first = if (starting && members.isEmpty() && excluded.isEmpty() && result.isEmpty() && visit.current()) {
                try {
                    visit.read { calls, current -> graph.api.personal.starters(scope, calls, current) }
                } catch (e: FeatureFailure) {
                    if (e.status != 404) throw e
                    emptyList()
                }
            } else emptyList()
            if (visit.current()) {
                starters = first
                songs = result.filterNot { it.trackId in members }
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { if (visit.current()) failed = true }
    }
    fun dismiss() { visit?.retire(); player.clear(); close() }
    val shown = songs
    val options = starters
    val batch = generation
    fun live() = visit?.current() == true && generation == batch && songs === shown && starters === options
    // Library starters are only for the first track. Return to the playlist's Radio
    // action after readback, not on tap or while the write is still uncertain.
    if (options.isNotEmpty() && members.isNotEmpty() && management.outcome == MutationOutcome.Confirmed &&
        management.ack !== openingAck && management.observed === target.detail &&
        options.any { it.id == management.ack?.added?.singleOrNull() && it.id in members }) {
        LaunchedEffect(visit, target) { if (live()) dismiss() }
    }
    SoundQSheet(if (starting) "Recommended songs" else "Similar songs", ::dismiss, presentation = SoundQSheetPresentation.Actions) {
        CatalogNotice(target.playlist.name)
        if (management.playlist?.id == target.playlist.id &&
            (management.outcome != MutationOutcome.Confirmed || management.ack !== openingAck) &&
            (busy || management.kind == PlaylistManagementKind.Add ||
            management.outcome in setOf(MutationOutcome.Uncertain, MutationOutcome.ReadbackFailed, MutationOutcome.Refused))) {
            Column(Modifier.padding(horizontal = SoundQ.spacing.gutter)) { PlaylistManagementFeedback(management, actions) }
        }
        player.error?.let { CatalogNotice(it) }
        val visibleRows = shown.orEmpty().filterNot { it.recording in hidden }
        when {
            failed -> CatalogNotice("Could not load suggestions")
            shown == null -> repeat(3) { SoundQMediaRowSkeleton() }
            options.isNotEmpty() -> if (members.isEmpty()) CatalogNotice("From your Library")
            starting && members.isEmpty() && shown.isEmpty() && earlier.isEmpty() && hidden.isEmpty() ->
                CatalogNotice("No matches yet. Add a song from your Library to start this playlist.")
            visibleRows.isEmpty() -> CatalogNotice("No more suggestions")
        }
        val destination = actions.capture()?.takeIf { it.detail === target.detail && it.route === target.route &&
            it.destinationVersion == target.destinationVersion }
        if (shown != null && members.isEmpty()) options.forEach { track -> key(track.id) {
            Row(Modifier.fillMaxWidth().mediaRowBottomRule().padding(horizontal = SoundQ.spacing.gutter),
                verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f).padding(vertical = 8.dp)) {
                    Text(track.title, style = SoundQ.typography.title)
                    Text(track.artist, style = SoundQ.typography.caption, color = SoundQ.colors.muted)
                }
                SoundQButton("Add", {
                    if (!busy && destination != null && live()) {
                        val work = graph.playlistManagement.addHarmonic(destination, track.id,
                            requirePrivateAtWrite = true, admit = ::live)
                        if (work != null) graph.io.launch { work() }
                    }
                }, Modifier.semantics { contentDescription = "Add to this playlist: ${track.title}" },
                    variant = SoundQButtonVariant.Quiet, enabled = !busy && destination != null)
            }
        } }
        visibleRows.forEach { song -> key(song.key) {
            val current = { live() && song.recording !in hidden && shown?.any { it === song } == true }
            val candidate = player.action(song, player.observed.value)
            SuggestionRow(song, player, current, saved = candidate.trackId != null, busy = busy,
                canAdd = destination != null && (candidate.trackId != null || candidate.canSave),
                dismiss = {
                    if (!busy && current()) { player.clear(); hidden = (hidden + song.recording).takeLast(100) }
                },
                add = {
                    if (!busy && destination != null && current() && player.action(song) === candidate) {
                        val work = graph.playlistManagement.addCatalog(destination, candidate, graph::refreshCatalogLibrary) {
                            current() && player.action(song) === candidate
                        }
                        if (work != null) { submitted = song.recording; player.clear(); graph.io.launch { work() } }
                    }
                })
        } }
        if (failed || shown != null && (options.isEmpty() || members.isEmpty())) {
            if (hidden.isNotEmpty()) CatalogAction("Undo dismissal", SoundQIcon.Back, enabled = !busy) {
                if (live() && hidden.isNotEmpty()) {
                    val restored = hidden.last()
                    hidden = hidden.dropLast(1)
                    // A refresh excluded that recording on the server. Ask again rather than
                    // pretending the old row still has a live copy or Library membership.
                    if (shown?.none { it.recording == restored } != false) {
                        player.clear(); songs = null; failed = false; generation++
                    }
                }
            }
            // Refresh advances past this batch. Starting over forgets earlier
            // results, not songs the listener explicitly dismissed.
            val seen = earlier + visibleRows.map { it.recording }
            val restart = earlier.isNotEmpty() && (visibleRows.isEmpty() || seen.size + hidden.size > 100)
            val label = when { failed -> "Retry"; restart -> "Start over"; else -> "Refresh" }
            CatalogAction(label, SoundQIcon.Retry, enabled = !busy) {
                if (live()) {
                    if (!failed) earlier = if (restart) emptyList() else seen.takeLast(100)
                    player.clear(); songs = null; failed = false; generation++
                }
            }
        }
    }
}

@Composable private fun SuggestionRow(song: CatalogEntry, player: CatalogRowActions, current: () -> Boolean,
    saved: Boolean, busy: Boolean, canAdd: Boolean, dismiss: () -> Unit, add: () -> Unit) {
    val controls: @Composable () -> Unit = {
        val label = if (saved) "Add to this playlist" else "Save and add"
        SoundQButton(if (saved) "Add" else label, add,
            modifier = Modifier.semantics { contentDescription = "$label: ${song.title}" },
            variant = SoundQButtonVariant.Quiet, enabled = !busy && canAdd)
        SoundQIconButton(SoundQIcon.Close, "Dismiss ${song.title}", dismiss, enabled = !busy, outlined = false)
    }
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        if (maxWidth < 360.dp || LocalDensity.current.fontScale >= 1.2f) {
            Column {
                CatalogRow(song, player, current, reason = true, compactFacts = true)
                Row(Modifier.fillMaxWidth().mediaRowBottomRule(), horizontalArrangement = Arrangement.End,
                    verticalAlignment = Alignment.CenterVertically) { controls() }
            }
        } else {
            Row(Modifier.fillMaxWidth().mediaRowBottomRule(), verticalAlignment = Alignment.CenterVertically) {
                CatalogRow(song, player, current, reason = true, modifier = Modifier.weight(1f), compactFacts = true)
                controls()
            }
        }
    }
}
