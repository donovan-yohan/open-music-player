package com.soundq.android.product.discovery

import android.text.format.Formatter
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import com.soundq.android.data.catalog.ReleaseGroupMbid
import com.soundq.android.data.discovery.*
import com.soundq.android.data.imports.ImportView
import com.soundq.android.product.MainPageHeader
import com.soundq.android.product.ProductViewModel
import com.soundq.designsystem.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

private class CatalogShelf {
    val scroll = LazyListState()
    var page by mutableStateOf<CatalogPage?>(null)
    var request by mutableStateOf<Any?>(Any())
    var failed by mutableStateOf(false)
    var restart = false
    fun load() { if (request == null) { failed = false; request = Any() } }
}
private class CatalogShelves {
    val songs = CatalogShelf()
    val albums = CatalogShelf()
}

@Composable private fun CatalogShelf.LoadPage(visit: EntityBrowseVisit?, invalid: Boolean = false,
    typing: Boolean = false, fetch: (Int, DiscoveryCalls, () -> Boolean) -> CatalogPage) {
    val token = request
    LaunchedEffect(visit, token, invalid) {
        if (visit == null || token == null || invalid) return@LaunchedEffect
        val prior = page.takeUnless { restart }
        if (page == null && typing) delay(CATALOG_TYPING_PAUSE_MS)
        try {
            val result = visit.read { calls, current -> fetch(prior?.next ?: 0, calls, current) }
            if (visit.current() && request === token) {
                val merged = if (prior == null) result else prior.append(result)
                if (merged == null) {
                    failed = true
                    restart = true
                } else {
                    if (restart) scroll.requestScrollToItem(0)
                    page = merged
                    restart = false
                }
                request = null
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { if (visit.current() && request === token) { request = null; failed = true } }
    }
}

private fun LazyListScope.shelfFooter(shelf: CatalogShelf, kind: DiscoveryResultType, valid: () -> Boolean,
    invalid: Boolean = false) {
    val page = shelf.page
    when {
        invalid -> item { CatalogNotice("Enter up to 160 characters.") }
        shelf.failed -> item { SoundQFeedback("Could not load ${kind.tabLabel.lowercase()}", FeedbackKind.Error,
            action = "Retry", onAction = { if (valid()) shelf.load() }) }
        shelf.request != null -> items(4) { SoundQMediaRowSkeleton() }
        page?.results.isNullOrEmpty() -> item { CatalogNotice("No ${kind.tabLabel.lowercase()} found") }
        page.next != null -> item { SoundQListActionRow("More ${kind.tabLabel.lowercase()}", { if (valid()) shelf.load() }) }
    }
}

@Composable internal fun RecordingSearch(model: ProductViewModel, view: DiscoveryView, query: String,
    surface: RadarArtworkRoute?, current: () -> Boolean, close: () -> Unit) {
    val shelves = remember { CatalogShelves() }
    var albums by remember { mutableStateOf(false) }
    val offers = shelves.songs.page?.offersEnabled == true
    val shelf = if (albums) shelves.albums else shelves.songs
    val kind = if (albums) DiscoveryResultType.Album else DiscoveryResultType.Song
    val visit = surface?.let { catalogVisit(shelf to it, current) }
    var selected by remember(visit) { mutableStateOf<CatalogSelection?>(null) }
    val valid = { visit?.current() == true && selected == null }
    fun back() { visit?.retire(); close() }
    BackHandler(selected == null) { back() }
    shelf.LoadPage(visit) { offset, calls, active ->
        model.graph.api.music.sourceSearch(view.scope, query, kind, offset, calls, active)
    }
    val page = shelf.page
    Column(Modifier.fillMaxSize()) {
        MainPageHeader(query, navigation = {
            SoundQIconButton(SoundQIcon.Back, "Back to Discover", ::back, Modifier.heightIn(min = 56.dp), outlined = false)
        })
        if (offers) SoundQTabs(listOf("Songs", "Albums"), if (albums) 1 else 0,
            Modifier.fillMaxWidth(), SoundQTabsTreatment.MainPageCells) {
            if (valid()) albums = it == 1
        }
        LazyColumn(Modifier.fillMaxWidth().weight(1f), state = shelf.scroll) {
            if (albums && page?.offersEnabled == true) item { CatalogNotice("Choose an album to send its artist and title to Prowlarr.") }
            if (page != null && (!albums || page.offersEnabled)) items(page.results, key = { it.key }) { entry ->
                val subtitle = listOf(entry.artist, entry.album).filter(String::isNotBlank).joinToString(" · ")
                val facts = listOfNotNull(entry.version.takeIf(String::isNotBlank), entry.releaseDate.takeIf(String::isNotBlank),
                    entry.durationMs?.takeIf { it > 0 }?.let(::formatSongTime)).joinToString(" · ")
                SoundQMediaRow(entry.title, subtitle.ifBlank { kind.label }, false, onMore = null,
                    activateLabel = if (albums) "Find release" else "Sources", supporting = facts.takeIf(String::isNotBlank),
                    supportingMaxLines = if (androidx.compose.ui.platform.LocalDensity.current.fontScale >= 1.3f) 2 else 1,
                    onActivate = {
                        if (valid() && shelf.page === page) {
                            selected = CatalogSelection(entry, page.offersEnabled) {
                                visit?.current() == true && selected?.entry === entry && shelf.page === page
                            }
                        }
                    })
            }
            if (albums && page?.offersEnabled == false) item { CatalogNotice("Release search unavailable") }
            else shelfFooter(shelf, kind, valid)
        }
    }
    selected?.let { target -> key(target) {
        val dismiss = { if (selected === target) selected = null }
        if (albums) OfferSheet(model, view, target.entry, target.current, dismiss)
        else CatalogSourcesSheet(model, view.scope, target, dismiss)
    } }
}

/** A release group has recordings, not an edition's track order. The existing edition and discography
 * pages are reached explicitly; neither Provider nor MusicBrainz requests gate the indexed read. */
@Composable internal fun CatalogFolder(model: ProductViewModel, view: DiscoveryView, selection: CatalogSelection,
    intake: ImportView?, root: RadarArtworkRoute, shown: () -> Boolean, onImports: () -> Unit, exit: () -> Unit) {
    val entry = selection.entry
    val artist = entry.kind == DiscoveryResultType.Artist
    val api = model.graph.api.music
    val rows = rememberCatalogRows(model, view.scope)
    val focus = LocalFocusManager.current
    val overview = remember(selection) { CatalogShelves() }
    var editor by remember(selection) { mutableStateOf(TextFieldValue()) }
    var albums by remember(selection) { mutableStateOf(false) }
    var nested by remember(selection) { mutableStateOf<CatalogSelection?>(null) }
    var legacy by remember(selection) { mutableStateOf<DiscoveryDetails?>(null) }
    var offers by remember(selection) { mutableStateOf(false) }
    val query = editor.text.trim()
    val shelves = if (query.isEmpty()) overview else remember(selection, query) { CatalogShelves() }
    val shelf = if (albums) shelves.albums else shelves.songs
    val kind = if (albums) DiscoveryResultType.Album else DiscoveryResultType.Song
    val secondary = nested
    val details = legacy
    val visible = { selection.current() && root.current() && shown() && model.graph.session.previewOwnerCurrent(view.scope) }
    if (details != null) {
        DiscoverEntityPage(model, view, details, intake, { if (legacy === details) legacy = null }, onImports, root) {
            legacy === details && visible()
        }
        return
    }
    if (secondary != null && secondary.entry.kind == DiscoveryResultType.Album) {
        key(secondary) { CatalogFolder(model, view, secondary, intake, root, shown, onImports) { if (nested === secondary) nested = null } }
        return
    }
    val visit = if (shown()) catalogVisit(shelf to root) { visible() && legacy == null } else null
    val valid = { visit?.current() == true && nested == null && !offers }
    fun back() {
        rows.clear(); focus.clearFocus()
        if (query.isNotEmpty()) editor = TextFieldValue() else { visit?.retire(); exit() }
    }
    BackHandler(secondary == null && !offers) { back() }
    val invalid = query.codePointCount(0, query.length) > 160
    shelf.LoadPage(visit, invalid, query.isNotEmpty()) { offset, calls, current ->
        api.search(view.scope, query, kind, offset, entry, calls, current)
    }
    val page = shelf.page
    Column(Modifier.fillMaxSize()) {
        MainPageHeader(entry.title, navigation = {
            SoundQIconButton(SoundQIcon.Back, "Back", ::back, Modifier.heightIn(min = 56.dp), outlined = false)
        })
        if (artist) {
            SoundQSearchStrip(editor, { next -> if (valid()) { if (editor.text != next.text) rows.clear(); editor = next } },
                "Search this artist", "Search this artist", "Search this artist", "Clear artist search", null,
                { rows.clear(); editor = TextFieldValue(); focus.clearFocus() }, enabled = visit != null)
            SoundQTabs(listOf("Songs", "Albums"), if (albums) 1 else 0, Modifier.fillMaxWidth(), SoundQTabsTreatment.MainPageCells) {
                if (valid()) { rows.clear(); albums = it == 1; focus.clearFocus() }
            }
        }
        LazyColumn(Modifier.fillMaxWidth().weight(1f), state = shelf.scroll) {
            val facts = listOf(entry.artist, entry.version, entry.releaseDate).filter(String::isNotBlank).joinToString(" · ")
            if (facts.isNotBlank()) item { CatalogNotice(facts) }
            item {
                CatalogAction(if (artist) "Discography" else "Editions and tracklist", SoundQIcon.List) {
                    if (valid()) {
                        val entity = entry.entity()
                        val target = entity.catalogTarget ?: return@CatalogAction
                        rows.clear(); focus.clearFocus()
                        legacy = DiscoveryDetails(view.scope, entity, target) { selection.current() }
                    }
                }
            }
            if (!artist && selection.offers) item {
                CatalogAction("Find release", SoundQIcon.Search, "Sends the artist and album title to Prowlarr.") {
                    if (valid()) { rows.clear(); offers = true }
                }
            }
            rows.error?.let { message -> item { CatalogNotice(message) } }
            if (page != null) items(page.results, key = { it.key }) { song ->
                val current = { valid() && shelf.page?.results?.any { it === song } == true }
                val open = {
                    if (current()) {
                        rows.clear(); focus.clearFocus()
                        // The visible shell has its own replaceable lifetime (e.g. opening Player).
                        // The return path outlives that shell, but not the accepted parent row.
                        nested = CatalogSelection(song, page.offersEnabled) {
                            selection.current() && shelf.page?.results?.any { it === song } == true
                        }
                    }
                }
                CatalogRow(song, rows, current, open, open.takeIf { song.kind == DiscoveryResultType.Song })
            }
            shelfFooter(shelf, kind, valid, invalid)
        }
    }
    if (secondary != null && shown()) key(secondary, root) {
        val target = remember(secondary, root) {
            CatalogSelection(secondary.entry, false) { nested === secondary && secondary.current() && visible() }
        }
        CatalogSourcesSheet(model, view.scope, target) { if (nested === secondary) nested = null }
    }
    if (offers) OfferSheet(model, view, entry, { visible() && offers }) { offers = false }
}

@Composable private fun OfferSheet(model: ProductViewModel, view: DiscoveryView, entry: CatalogEntry,
    current: () -> Boolean, close: () -> Unit) {
    val visit = catalogVisit(entry, current)
    var result by remember { mutableStateOf<ReleaseOffers?>(null) }
    var failed by remember { mutableStateOf(false) }
    // The explicit tap authorizes one read, never an automatic repeat on resume.
    var sent by remember { mutableStateOf(false) }
    LaunchedEffect(visit) {
        if (visit == null || sent) return@LaunchedEffect
        sent = true
        try {
            val page = visit.read { calls, valid -> model.graph.api.music.offers(view.scope, ReleaseGroupMbid(entry.mbid), calls, entry.indexRef, valid) }
            if (visit.current()) result = page
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { if (visit.current()) failed = true }
    }
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle) {
        val observer = androidx.lifecycle.LifecycleEventObserver { _, event -> if (event == androidx.lifecycle.Lifecycle.Event.ON_PAUSE) close() }
        lifecycle.addObserver(observer); onDispose { lifecycle.removeObserver(observer) }
    }
    SoundQSheet("Release results", { visit?.retire(); close() }, presentation = SoundQSheetPresentation.Actions) {
        val page = result
        when {
            failed -> CatalogNotice("Release search unavailable")
            page == null -> SoundQMediaRowSkeleton()
            else -> {
                if (page.partial) CatalogNotice("Some results unavailable")
                if (!page.partial && page.offers.isEmpty()) CatalogNotice("No releases found")
                for (offer in page.offers) {
                    Column(Modifier.fillMaxWidth().mediaRowBottomRule().padding(SoundQ.spacing.gutter)) {
                        Text(offer.title, style = SoundQ.typography.body)
                        Text("${offer.indexer} · ${Formatter.formatShortFileSize(LocalContext.current, offer.sizeBytes)}",
                            style = SoundQ.typography.caption)
                    }
                }
            }
        }
    }
}
