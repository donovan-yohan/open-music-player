package com.soundq.android.product.discovery

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.text.format.Formatter
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.*
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.*
import com.soundq.android.data.connect.FeatureFailure
import com.soundq.android.data.discovery.*
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.playback.CatalogPlay
import com.soundq.android.product.ProductViewModel
import com.soundq.android.product.SongActionRow
import com.soundq.designsystem.*
import kotlinx.coroutines.*

/** A stopped visit cannot come back via a still-mounted sheet or the same query text. */
@Composable internal fun catalogVisit(owner: Any, current: () -> Boolean): EntityBrowseVisit? {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var visit by remember(owner, lifecycle) { mutableStateOf<EntityBrowseVisit?>(null) }
    DisposableEffect(owner, lifecycle) {
        fun stop() { visit?.retire(); visit = null }
        fun sync() {
            if (!lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) stop()
            else if (visit == null) visit = EntityBrowseVisit(current)
        }
        val observer = LifecycleEventObserver { _, _ -> sync() }
        lifecycle.addObserver(observer); sync()
        onDispose { lifecycle.removeObserver(observer); stop() }
    }
    return visit
}

/** Only pending UI work. Accepted playback belongs to SoundQLibraryService after the handoff. */
internal class CatalogRowActions(private val model: ProductViewModel, private val scope: AccountScope,
    private val work: CoroutineScope, val observed: State<CatalogEdit?>) {
    private var job: Job? = null
    private var operation: Any? = null
    var loading by mutableStateOf<Any?>(null)
        private set
    var error by mutableStateOf<String?>(null)
        private set
    var radioUnavailable by mutableStateOf(false)
        private set
    // Never replace an accepted rank or its descriptive metadata. Only the action may change,
    // and only from an acknowledged read of this recording by this signed-in account.
    fun action(row: CatalogEntry, edit: CatalogEdit? = model.graph.catalogEdits.state.value): CatalogEntry =
        edit?.action(scope, row) ?: row
    fun clear() { operation = null; job?.cancel(); job = null; loading = null; error = null }
    fun play(key: Any, play: CatalogPlay, valid: () -> Boolean, accepted: () -> Unit = {}) {
        if (loading === key || (play is CatalogPlay.Radio && radioUnavailable) || !valid() || !model.graph.session.discoveryCurrent(scope)) return
        clear(); loading = key
        val token = Any().also { operation = it }
        job = work.launch(start = CoroutineStart.UNDISPATCHED) {
            val worker = currentCoroutineContext().job
            fun current() = worker.isActive && valid()
            val message = if (play is CatalogPlay.Radio) "No full songs available for radio" else "Song unavailable"
            try {
                if (model.controller.startCatalog(scope, play, ::current)) accepted()
                else if (current()) error = message
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: NoCatalogSnapshot) { if (current()) radioUnavailable = true }
            catch (_: Exception) {
                if (current()) error = if (play is CatalogPlay.Radio) "Couldn’t start radio. Try again." else "Could not load music"
            }
            finally { if (operation === token) { loading = null; operation = null } }
        }
    }
}

@Composable internal fun rememberCatalogRows(model: ProductViewModel, scope: AccountScope): CatalogRowActions {
    val work = rememberCoroutineScope()
    val observed = model.graph.catalogEdits.state.collectAsStateWithLifecycle()
    val rows = remember(model, scope, observed) { CatalogRowActions(model, scope, work, observed) }
    DisposableEffect(rows) { onDispose { rows.clear() } }
    return rows
}

@Composable internal fun CatalogRow(song: CatalogEntry, play: CatalogRowActions, valid: () -> Boolean,
    open: (() -> Unit)? = null, more: (() -> Unit)? = null, reason: Boolean = false,
    modifier: Modifier = Modifier, compactFacts: Boolean = false, reasonLabel: String? = null, artwork: (@Composable () -> Unit)? = null,
    admit: () -> Boolean = { true }) {
    val kind = song.kind
    val preparing = play.loading === song
    val action = play.action(song, play.observed.value)
    val subtitle = listOf(song.artist, song.album).filter(String::isNotBlank).joinToString(" · ").ifBlank { kind.label }
    val why = reasonLabel ?: when {
        !reason -> kind.label.takeUnless { it == subtitle }
        song.reason == "More by ${song.artist}" -> "Same artist"
        song.reason == "Also on ${song.album}" -> "Same album"
        else -> song.reason.takeIf(String::isNotBlank)
    }
    val details = if (compactFacts) emptyList() else listOfNotNull(song.releaseDate.takeIf(String::isNotBlank),
        song.durationMs?.takeIf { it > 0 }?.let(::formatSongTime), "In Library".takeIf { action.trackId != null })
    val facts = (listOfNotNull(song.version.takeIf(String::isNotBlank), why) + details).joinToString(" · ")
    val playable = kind == DiscoveryResultType.Song && (action.copy != null || action.trackId != null)
    SoundQMediaRow(song.title, subtitle, false, modifier = modifier, artwork = artwork, onActivate = {
        if (valid() && play.action(song) === action && admit()) {
            if (playable) play.play(song, CatalogPlay.One(action), { valid() && play.action(song) === action })
            else open?.invoke()
        }
    }, onMore = more?.let { { if (valid()) it() } }, enabled = !preparing && (open != null || playable),
        supportingMaxLines = if (LocalDensity.current.fontScale >= 1.3f) 2 else 1,
        supporting = if (preparing) "Loading song…" else facts.takeIf(String::isNotBlank))
}

@Composable internal fun CatalogAction(label: String, icon: SoundQIcon, value: String? = null, enabled: Boolean = true,
    action: () -> Unit) {
    SongActionRow(label, action, icon, value = value, enabled = enabled,
        modifier = Modifier.mediaRowBottomRule(), horizontalPadding = SoundQ.spacing.gutter)
}

@Composable internal fun CatalogNotice(message: String) {
    Text(message, Modifier.fillMaxWidth().padding(horizontal = SoundQ.spacing.gutter, vertical = SoundQ.spacing.small)
        .semantics { liveRegion = LiveRegionMode.Polite }, style = SoundQ.typography.body)
}

@Composable internal fun CatalogRadioAction(rows: CatalogRowActions, seed: CatalogSeed, current: () -> Boolean,
    accepted: () -> Unit) {
    if (rows.radioUnavailable) {
        CatalogNotice("Radio beyond your Library isn’t available")
        return
    }
    val key = remember(seed) { Any() }
    val pending = rows.loading === key
    CatalogAction(if (pending) "Starting radio…" else "Play beyond Library", SoundQIcon.Note,
        enabled = !pending) { rows.play(key, CatalogPlay.Radio(seed), current, accepted) }
}

/** Only previously validated canonical source links can be opened. Never dispatch an import or preview. */
private fun openOriginal(context: Context, source: ImportSource): Boolean {
    val intent = Intent(Intent.ACTION_VIEW, Uri.parse(source.url)).addCategory(Intent.CATEGORY_BROWSABLE)
    val target = if (source.provider == "youtube") "com.google.android.youtube" else "com.soundcloud.android"
    return runCatching { context.startActivity(Intent(intent).setPackage(target)) }.isSuccess ||
        runCatching { context.startActivity(intent) }.isSuccess
}

internal class CatalogSelection(val entry: CatalogEntry, val offers: Boolean, val current: () -> Boolean)

private class SourceLookup(val providers: Boolean)

@Composable internal fun CatalogSourcesSheet(model: ProductViewModel, scope: AccountScope, selected: CatalogSelection,
    close: () -> Unit) {
    val song = selected.entry
    val api = model.graph.api
    val rows = rememberCatalogRows(model, scope)
    val edits = model.graph.catalogEdits
    val latest by rows.observed
    val published = song.indexRef == null
    val change = latest?.takeIf { published && model.graph.session.previewOwnerCurrent(it.scope) && it.copy.recording == song.recording }
    val context = LocalContext.current
    var retryProviders by remember(selected) { mutableStateOf(false) }
    var loading by remember(selected) { mutableStateOf(true) }
    var error by remember(selected) { mutableStateOf<String?>(null) }
    val visit = catalogVisit(selected to scope) { selected.current() && model.graph.session.previewOwnerCurrent(scope) }
    var page by remember(visit) { mutableStateOf<CatalogSources?>(null) }
    // A new visit may refresh the cache, but never inherits a provider command.
    var lookup by remember(visit) { mutableStateOf(SourceLookup(providers = false)) }
    fun dismiss() { visit?.retire(); rows.clear(); close() }
    val prior = remember(selected) { change }
    val readback = change?.takeUnless { it === prior }?.observed
    LaunchedEffect(readback) {
        if (readback != null && visit?.current() == true) { page = readback; error = null; retryProviders = false }
    }
    val request = lookup
    LaunchedEffect(visit, request) {
        if (visit == null) return@LaunchedEffect
        val providers = request.providers
        loading = true; error = null
        try {
            val sources = visit.read { calls, valid -> api.music.sources(scope, song.recording, providers, calls, song.indexRef, valid) }
            if (visit.current()) {
                page = sources
                if (providers) retryProviders = false
                if (retryProviders) error = "Sources unavailable"
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {
            if (visit.current()) {
                if (providers) retryProviders = true
                error = "Sources unavailable"
            }
        }
        finally { if (visit.current()) loading = false }
    }
    val shown = page
    val sources = shown?.sources?.filterNot { published && latest?.rejected(scope, it.copy) == true }
    val recordingCurrent = { visit?.current() == true && model.graph.session.discoveryCurrent(scope) }
    val active = { recordingCurrent() && page === shown }
    val busy = published && latest?.let { it.busy && model.graph.session.previewOwnerCurrent(it.scope) } == true
    SoundQSheet("Sources", ::dismiss, presentation = SoundQSheetPresentation.Actions) {
        BackHandler { dismiss() }
        CatalogNotice(listOf(song.title, song.artist, song.version).filter(String::isNotBlank).joinToString(" · "))
        if (published) {
            val seed = remember(selected) { CatalogSeed.Song(song.recording) }
            CatalogRadioAction(rows, seed, recordingCurrent, ::dismiss)
        }
        rows.error?.let { CatalogNotice(it) }
        change?.takeIf { it !== prior || it.busy }?.let { CatalogNotice(it.message) }
        if (loading) SoundQMediaRowSkeleton()
        if (shown?.partial == true) CatalogNotice("Some sources unavailable")
        val hidden = shown?.hidden.takeIf { published }.orEmpty()
        if (!loading && shown?.partial == false && sources.isNullOrEmpty() && hidden.isEmpty()) CatalogNotice("No sources found")
        if (shown != null && sources != null) sources.forEachIndexed { index, source -> key(source.copy) {
            val link = source.link
            val label = when (source.match) {
                CatalogMatch.Owned -> "Play from Library"
                CatalogMatch.Authorized -> if (sources.count { it.match == CatalogMatch.Authorized } > 1) "Play copy ${index + 1}" else "Play full song"
                else -> if (link?.provider == "youtube") "Open YouTube" else "Open SoundCloud"
            }
            val detail = link?.let {
                val match = if (source.match == CatalogMatch.Candidate) "Possible match" else "Linked recording"
                val address = if (it.provider == "youtube") it.url.substringAfter("?v=")
                    else it.url.removePrefix("https://soundcloud.com/")
                listOfNotNull(match, source.uploadTitle, source.uploader, source.durationMs?.let(::formatSongTime), address)
                    .joinToString(" · ")
            } ?: source.audio?.description(context)
            val current = { active() && !loading && shown.sources.any { it === source } &&
                (!published || edits.state.value?.rejected(scope, source.copy) != true) }
            val preparing = rows.loading === source
            CatalogAction(if (preparing) "Loading song…" else label, if (link == null) SoundQIcon.Play else SoundQIcon.Arrow,
                detail, !preparing && !loading && !busy) {
                if (current()) {
                    if (link == null) rows.play(source, CatalogPlay.One(shown.recording.withSource(source)), current, ::dismiss)
                    else if (!openOriginal(context, link)) error = "Could not open source"
                }
            }
            if (published && source.canSave && shown.recording.trackId == null && source.match == CatalogMatch.Authorized)
                CatalogAction("Keep", SoundQIcon.Plus, enabled = !busy && !loading) {
                    edits.keep(scope, shown.recording.withSource(source), current)
                }
            if (published && source.match != CatalogMatch.Owned) CatalogAction("Wrong version", SoundQIcon.Close, enabled = !busy && !loading) {
                if (current()) { rows.clear(); retryProviders = false; edits.reject(scope, source, current) }
            }
        } }
        if (hidden.isNotEmpty()) CatalogNotice("Hidden sources")
        hidden.forEach { item -> key(item.copy) {
            CatalogAction("Undo", SoundQIcon.Back, item.label, enabled = !busy && !loading) {
                if (active() && !loading) {
                    rows.clear(); retryProviders = false
                    edits.restore(scope, item) { active() && !loading }
                }
            }
        } }
        error?.let { CatalogNotice(it) }
        CatalogAction(if (error != null) "Retry sources" else "Find more", SoundQIcon.Search, enabled = !busy && !loading) {
            if (active() && !loading) {
                rows.clear()
                loading = true
                lookup = SourceLookup(providers = error == null || retryProviders)
            }
        }
        if (visit != null && shown?.soulseekSearchId != null) key(visit, shown) {
            PeerSearch(api.music, scope, visit, shown, !loading && !busy, active) {
                loading = true
                retryProviders = false
                page = null
                lookup = SourceLookup(providers = false)
            }
        }
    }
}

private fun AudioFacts.description(context: Context): String? = listOfNotNull(
    when (origin) { "youtube" -> "YouTube"; "soundcloud" -> "SoundCloud"; "catalog" -> "Catalog"; else -> null },
    format?.uppercase(), durationMs?.let(::formatSongTime), bitrateKbps?.let { "$it kbps" },
    sampleRateHz?.let { "$it Hz" }, bitDepth?.let { "$it-bit" },
    sizeBytes?.let { Formatter.formatShortFileSize(context, it) },
).joinToString(" · ").takeIf(String::isNotBlank)

private sealed interface PeerResult {
    data object Searching : PeerResult
    data object Stale : PeerResult
    data object Unavailable : PeerResult
    class Found(val page: PeerListings) : PeerResult
}

@Composable private fun PeerSearch(music: MusicCatalog, scope: AccountScope, visit: EntityBrowseVisit,
    sources: CatalogSources, enabled: Boolean, active: () -> Boolean, refresh: () -> Unit) {
    val work = rememberCoroutineScope()
    var result by remember { mutableStateOf<PeerResult?>(null) }
    when (val state = result) {
        PeerResult.Searching -> CatalogNotice("Searching Soulseek…")
        PeerResult.Stale -> CatalogAction("Refresh sources", SoundQIcon.Search, "This search expired.", enabled) {
            if (active() && result === state) refresh()
        }
        is PeerResult.Found -> {
            val page = state.page
            if (page.partial) CatalogNotice("Soulseek results are incomplete")
            if (page.listings.isNotEmpty()) {
                CatalogNotice("Soulseek · Reported by peers, not verified")
                for (listing in page.listings) {
                    Text(requireNotNull(listing.description(LocalContext.current)),
                        Modifier.fillMaxWidth().mediaRowBottomRule().padding(SoundQ.spacing.gutter),
                        style = SoundQ.typography.body)
                }
            } else if (!page.partial) CatalogNotice("No matches on Soulseek")
        }
        null, PeerResult.Unavailable -> {
            if (state != null) CatalogNotice("Soulseek unavailable")
            CatalogAction("Search Soulseek", SoundQIcon.Search, "Sends the artist and title to peers.", enabled) {
                if (active() && result === state) {
                    result = PeerResult.Searching
                    work.launch {
                        val next = try {
                            PeerResult.Found(visit.read { calls, valid ->
                                music.soulseek(scope, sources, calls) { valid() && active() }
                            })
                        } catch (cancelled: CancellationException) { throw cancelled }
                        catch (failure: FeatureFailure) {
                            if (failure.status == 409) PeerResult.Stale else PeerResult.Unavailable
                        } catch (_: Exception) { PeerResult.Unavailable }
                        if (active()) result = next
                    }
                }
            }
        }
    }
}
