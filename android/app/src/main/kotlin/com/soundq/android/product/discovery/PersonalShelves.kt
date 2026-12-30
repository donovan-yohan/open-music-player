package com.soundq.android.product.discovery

import android.widget.Toast
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.AuthState
import com.soundq.android.data.MutationOutcome
import com.soundq.android.data.connect.FeatureFailure
import com.soundq.android.data.discovery.*
import com.soundq.android.product.ProductViewModel
import com.soundq.designsystem.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.first
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.Locale

private val snapshotDate = DateTimeFormatter.ofPattern("MMM d, yyyy", Locale.ENGLISH).withZone(ZoneOffset.UTC)
internal val PersonalPicks.indexNotice get() = indexAsOf?.let { "Local index · ${snapshotDate.format(it)}" }

internal class PersonalRead(val stamp: Long) {
    var result by mutableStateOf<PersonalPicks?>(null)
    var failed by mutableStateOf(false)
    var retry by mutableIntStateOf(0)
}

/** Row actions belong to the exact draft even when the read survives typing. */
internal class PersonalShelves(val visit: EntityBrowseVisit, private val read: PersonalRead,
    val keep: (CatalogEntry, () -> Boolean) -> Unit) {
    val result get() = read.result
    val failed get() = read.failed
    var allSongs by mutableStateOf(false)
    var allReleases by mutableStateOf(false)
    fun refresh() {
        if (!visit.current()) return
        read.failed = false; read.result = null; read.retry++
    }
}

@Composable internal fun rememberPersonalShelves(model: ProductViewModel, view: DiscoveryView,
    draft: DiscoveryDraft, root: RadarArtworkRoute, visible: () -> Boolean): PersonalShelves? {
    val graph = model.graph
    val repository = graph.discovery
    val auth by graph.session.state.collectAsStateWithLifecycle()
    if (auth !is AuthState.SignedIn) return null
    fun onScreen() = root.current() && visible() && repository.current(view)
    fun onLanding() = onScreen() && repository.state.value.draft === draft && draft.text.isBlank()
    // A successful save removes the row during Library readback. Keep the receipt
    // across that refresh, but never replay it on a second visit or a later save.
    var saving by remember(view, draft, root) { mutableStateOf<Any?>(null) }
    val edits = graph.catalogEdits
    val edit by edits.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    DisposableEffect(saving, edit) {
        val confirmed = edit?.takeIf { it.operation === saving && it.outcome == MutationOutcome.Confirmed }
        val toast = if (confirmed != null && onLanding()) Toast.makeText(context, "Added to Library", Toast.LENGTH_SHORT).also { it.show() } else null
        onDispose { toast?.cancel() }
    }
    val revision by repository.personalInvalidation.collectAsStateWithLifecycle()
    val visit = catalogVisit(remember(view, root) { Any() }, ::onScreen) ?: return null
    val read = remember(visit, revision) { PersonalRead(revision) }
    val latest by rememberUpdatedState(read)
    LaunchedEffect(visit) {
        // A Library read retires the rows, not the daily lookup. Collect sequentially
        // so changes during a request collapse into one read of the latest exclusions.
        snapshotFlow { latest to latest.retry }.collect { (target, _) ->
            repository.state.first { it.draft.text.isBlank() }
            fun current() = visit.current() && repository.personalInvalidation.value == target.stamp
            if (!current()) return@collect
            try {
                val response = visit.read { calls, valid -> graph.api.personal.picks(view.scope, calls, valid) }
                if (current()) target.result = response
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (e: Exception) {
                // An older host has no such feature. Its ordinary Discover experience is unchanged.
                if (current() && (e as? FeatureFailure)?.status != 404) target.failed = true
            }
        }
    }
    if (draft.text.isNotBlank()) return null
    val landing = catalogVisit(remember(read, draft) { Any() }) {
        visit.current() && repository.personalInvalidation.value == read.stamp && onLanding()
    } ?: return null
    return remember(landing) { PersonalShelves(landing, read) { song, valid ->
        val before = edits.state.value
        edits.keep(view.scope, song, valid)
        val after = edits.state.value
        if (after !== before && after?.copy == song.copy && after?.decision == CatalogDecision.Keep) saving = after.operation
    } }
}

internal fun LazyListScope.personalShelves(shelves: PersonalShelves, rows: CatalogRowActions,
    active: () -> Boolean, settings: () -> Unit, sources: (CatalogEntry, () -> Boolean) -> Unit,
    find: (CatalogEntry) -> Unit) {
    val response = shelves.result
    fun current() = shelves.visit.current() && shelves.result === response
    fun action(label: String, click: () -> Unit) {
        item { SoundQListActionRow(label, { if (current() && active()) click() }) }
    }
    if (shelves.failed) {
        action("Retry recommendations", shelves::refresh)
        return
    }
    if (response == null) return
    when (response.status) {
        PicksStatus.NoProfile -> return
        PicksStatus.NoCatalog -> {
            item { CatalogNotice("Song radio uses your import. Match artists with MusicBrainz to find new releases.") }
            action("Review artist matching", settings)
        }
        PicksStatus.Pending -> action("Check for recommendations", shelves::refresh)
        PicksStatus.Cooldown -> item { CatalogNotice("No recommendations available yet. Check again tomorrow.") }
        PicksStatus.Empty -> item { CatalogNotice("No new matches for your imported music.") }
        PicksStatus.Ready -> {
            response.indexNotice?.let { notice -> item { CatalogNotice(notice) } }
            val preview = 5
            var explainedAdd = false
            fun shelf(heading: String, list: List<CatalogEntry>, expanded: Boolean, toggle: () -> Unit) {
                if (list.isEmpty()) return
                val visible = if (expanded) list else list.take(preview)
                val toggleSafe = { if (current() && active()) toggle() }
                item(key = "taste:$heading") { SoundQSectionHeading(heading, onClick = toggleSafe.takeIf { list.size > preview }) }
                if (!explainedAdd && visible.any { it.canSave && it.trackId == null }) {
                    item { CatalogNotice("Tap + to add a song to your Library.") }
                    explainedAdd = true
                }
                items(visible, key = { "taste:$heading:${it.mbid}" }) { song ->
                    val owned = { current() && (list.indexOf(song) < preview ||
                        if (list === response.songs) shelves.allSongs else shelves.allReleases) }
                    val enabled = { owned() && active() }
                    val edit = if (response.metadataOnly) null else rows.observed.value
                    Row(Modifier.fillMaxWidth().mediaRowBottomRule(), verticalAlignment = Alignment.CenterVertically) {
                        if (response.metadataOnly) {
                            val search = {
                                if (enabled()) {
                                    if (song.indexRef != null) sources(song, owned) else find(song)
                                }
                            }
                            SoundQMediaRow(song.title, song.artist, false, search, null, Modifier.weight(1f),
                                supporting = listOf(song.version, song.releaseDate, "Find sources").filter(String::isNotBlank).joinToString(" · "),
                                activateLabel = "Find sources for ${song.title}")
                            SoundQIconButton(SoundQIcon.Search, "Find sources for ${song.title}", search, outlined = false)
                        } else {
                            val open = { if (enabled()) sources(song, owned) }
                            val candidate = rows.action(song, edit)
                            CatalogRow(song, rows, enabled, open, open, reason = true, modifier = Modifier.weight(1f))
                            if (candidate.canSave && candidate.trackId == null) {
                                SoundQIconButton(SoundQIcon.Plus, "Add ${song.title} to Library", {
                                    if (enabled() && rows.action(song) === candidate) shelves.keep(candidate, enabled)
                                }, enabled = edit?.busy != true, outlined = false)
                            }
                        }
                    }
                    edit?.takeIf { it.copy.recording == song.recording }?.let { CatalogNotice(it.message) }
                }
                val label = if (list === response.songs) "recommendations" else "releases"
                if (list.size > preview) item {
                    val title = if (expanded) "Show fewer" else "View all"
                    SoundQListActionRow(title, toggleSafe, description = "$title $label")
                }
            }
            shelf("For you", response.songs, shelves.allSongs) { shelves.allSongs = !shelves.allSongs }
            shelf("Release radar", response.releases, shelves.allReleases) { shelves.allReleases = !shelves.allReleases }
        }
    }
}
