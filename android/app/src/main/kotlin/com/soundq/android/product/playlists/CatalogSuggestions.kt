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
import com.soundq.android.data.RadioPick
import com.soundq.android.data.RadioRecommendation
import com.soundq.android.product.RadioModes
import com.soundq.android.product.label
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
    val page = remember(target) { graph.radios.playlist(scope, target.detail) } ?: return
    val snapshot by page.state.collectAsStateWithLifecycle()
    val preference by graph.listeningPreferences.state.collectAsStateWithLifecycle()
    val sources = preference.mode.radioSources ?: "all"
    val batch = snapshot
    val starting = remember(target.route) { target.detail.tracks.isEmpty() }
    val members = target.detail.tracks
    fun dismiss() { visit?.retire(); player.clear(); close() }
    fun live() = visit?.current() == true && page.current(batch) && batch.sources == sources
    LaunchedEffect(visit, batch, sources) {
        if (visit == null || !visit.current() || page.restrict(sources) !== batch) return@LaunchedEffect
        val job = currentCoroutineContext().job
        page.load(batch, emptySet()) { job.isActive && visit.current() }
    }
    val shown = batch.rows
    val options = shown.orEmpty().filterIsInstance<RadioRecommendation>()
    var submitted by remember { mutableStateOf<com.soundq.android.data.TrackId?>(null) }
    val added = management.ack?.added?.singleOrNull()
    if (starting && members.isNotEmpty() && management.outcome == MutationOutcome.Confirmed &&
        management.ack !== openingAck && management.observed === target.detail && submitted != null && added == submitted) {
        // Membership confirmation retires the ranking snapshot. Close against the accepted
        // destination and receipt, not the invalidated starter page.
        LaunchedEffect(visit, target, added) { if (visit?.current() == true) dismiss() }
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
        RadioModes(page) { !busy && live() }
        when {
            batch.failed -> CatalogNotice("Could not load suggestions")
            shown == null -> repeat(3) { SoundQMediaRowSkeleton() }
            starting && members.isEmpty() && options.isNotEmpty() && options.size == shown.size -> CatalogNotice("From your Library")
            starting && members.isEmpty() && shown.isEmpty() && !batch.filtered && batch.earlier.isEmpty() && batch.hidden.isEmpty() ->
                CatalogNotice("No matches yet. Add a song from your Library to start this playlist.")
            shown.isEmpty() && !batch.filtered -> CatalogNotice("No more suggestions")
        }
        val destination = actions.capture()?.takeIf { it.detail === target.detail && it.route === target.route &&
            it.destinationVersion == target.destinationVersion }
        shown.orEmpty().forEach { pick -> key(pick) {
            if (pick is RadioRecommendation) {
                val track = pick.track
                Row(Modifier.fillMaxWidth().mediaRowBottomRule().padding(horizontal = SoundQ.spacing.gutter),
                    verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f).padding(vertical = 8.dp)) {
                        Text(track.title, style = SoundQ.typography.title)
                        Text(listOf(track.artist, pick.reason.label).filter(String::isNotBlank).joinToString(" · "),
                            style = SoundQ.typography.caption, color = SoundQ.colors.muted)
                    }
                    SoundQButton("Add", {
                        if (!busy && destination != null && live()) {
                            val work = graph.playlistManagement.addHarmonic(destination, track.id,
                                requirePrivateAtWrite = true, admit = ::live)
                            if (work != null) { submitted = track.id; graph.io.launch { work() } }
                        }
                    }, Modifier.semantics { contentDescription = "Add to this playlist: ${track.title}" },
                        variant = SoundQButtonVariant.Quiet, enabled = !busy && destination != null)
                    SoundQIconButton(SoundQIcon.Close, "Dismiss ${track.title}", {
                        if (!busy && live()) page.dismiss(batch, pick)
                    }, enabled = !busy, outlined = false)
                }
            } else if (pick is RadioPick.Stream) {
                val song = pick.recording
                val current = { live() }
                val candidate = player.action(song, player.observed.value)
                SuggestionRow(song, player, current, pick.reason.label, saved = candidate.trackId != null, busy = busy,
                    canAdd = destination != null && (candidate.trackId != null || candidate.canSave),
                    dismiss = {
                        if (!busy && current()) { player.clear(); page.dismiss(batch, pick) }
                    },
                    add = {
                        if (!busy && destination != null && current() && player.action(song) === candidate) {
                            val work = graph.playlistManagement.addCatalog(destination, candidate, graph::refreshCatalogLibrary) {
                                current() && player.action(song) === candidate
                            }
                            if (work != null) { submitted = null; player.clear(); graph.io.launch { work() } }
                        }
                    })
            }
        } }
        if (batch.hidden.isNotEmpty()) CatalogAction("Undo dismissal", SoundQIcon.Back, enabled = !busy) {
            if (live()) page.undo(batch)
        }
        if (batch.failed || shown != null) {
            val restart = !batch.filtered && batch.earlier.isNotEmpty() && shown.isNullOrEmpty()
            val label = when { batch.failed -> "Retry"; batch.filtered -> "Load more"; restart -> "Start over"; else -> "Refresh" }
            CatalogAction(label, SoundQIcon.Retry, enabled = !busy) {
                if (live()) { player.clear(); page.change(batch, advance = !restart && !batch.failed) }
            }
        }
    }
}

@Composable private fun SuggestionRow(song: CatalogEntry, player: CatalogRowActions, current: () -> Boolean,
    reason: String, saved: Boolean, busy: Boolean, canAdd: Boolean, dismiss: () -> Unit, add: () -> Unit) {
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
                CatalogRow(song, player, current, reason = true, reasonLabel = reason, compactFacts = true)
                Row(Modifier.fillMaxWidth().mediaRowBottomRule(), horizontalArrangement = Arrangement.End,
                    verticalAlignment = Alignment.CenterVertically) { controls() }
            }
        } else {
            Row(Modifier.fillMaxWidth().mediaRowBottomRule(), verticalAlignment = Alignment.CenterVertically) {
                CatalogRow(song, player, current, reason = true, reasonLabel = reason, modifier = Modifier.weight(1f), compactFacts = true)
                controls()
            }
        }
    }
}
