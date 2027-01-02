package com.soundq.android.product.discovery

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.TrackId
import com.soundq.android.data.discovery.*
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.playback.PlaybackSource
import com.soundq.android.product.ProductViewModel
import com.soundq.designsystem.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private const val TYPING_PAUSE_MS = 500L
private const val MAX_WORDS = 300

internal enum class LinkProblem { Unsupported, Protected, Empty, Failed }
/** One question to the providers: words or a link, and only one provider when it is asked again after failing. */
internal class UploadSearch(val text: String?, val provider: SourceProvider? = null, val typed: Boolean = false)

/** What came of using [upload], on its row. [bad] when it did not work. */
internal class Answer(val upload: Upload, val note: String, val bad: Boolean = true)

private fun isLink(text: String) = text.trim().let { it.startsWith("https://", true) || it.startsWith("http://", true) }

/** An upload on its way to the Library, until the server has answered. [copy] is what this account had of the song. */
internal class SentPick(val upload: Upload, val copy: TrackId?, val answer: Deferred<AddOutcome>)

/** What the sheet has found so far. Rows keep their order; a provider asked again adds its rows at the end. */
internal class SourceSearch(request: SourceRequest) {
    var sent by mutableStateOf<SentPick?>(null)
    var list = ListPlace()
        private set
    var editor by mutableStateOf(TextFieldValue(request.first?.query?.ifBlank { null } ?: listOf(request.song.artist, request.song.title)
        .filter(String::isNotBlank).joinToString(" ")))
    var edited = false
    var linking by mutableStateOf(false)
    var page by mutableStateOf(request.first)
    var pending by mutableStateOf<UploadSearch?>(if (request.first == null) UploadSearch(null) else null)
    var offline by mutableStateOf(false)
    var failed by mutableStateOf(false)
    var link by mutableStateOf<LinkProblem?>(null)
    var filter by mutableStateOf<SourceProvider?>(null)
    var selected by mutableStateOf<Upload?>(null)
    var refused by mutableStateOf<Answer?>(null)
    var last: UploadSearch = UploadSearch(null)

    /** After a restart only the words are left, and they are looked for again. */
    fun resume(words: String?, link: Boolean, from: SourceProvider?, place: ListPlace) {
        if (link) paste()
        if (words != null && words != editor.text) { edited = true; editor = TextFieldValue(words); ask(words.trim(), typed = false) }
        filter = from; list = place
    }
    fun edit(value: TextFieldValue) {
        val changed = value.text != editor.text
        editor = if (value.text.length <= MAX_WORDS) value else return
        if (!changed) return
        edited = true; selected = null; refused = null
        ask(value.text.trim(), typed = true)
    }
    private fun ask(text: String, typed: Boolean) {
        page = null; offline = false; failed = false; link = null
        pending = null
        if (text.isEmpty()) return
        if (isLink(text) && ImportSource.parse(text) == null) { link = LinkProblem.Unsupported; return }
        pending = UploadSearch(text, typed = typed)
    }
    fun paste() { linking = true; edited = true; selected = null; refused = null; filter = null; editor = TextFieldValue(); ask("", false) }
    fun retry(provider: SourceProvider? = null) {
        if (pending != null) return
        if (provider == null) { page = null; offline = false; failed = false; link = null }
        pending = UploadSearch(last.text, provider)
    }
    fun accept(search: UploadSearch, found: UploadPage) {
        val prior = page
        if (search.text == null && !edited && found.query.isNotBlank()) editor = TextFieldValue(found.query)
        if (search.text != null && isLink(search.text)) {
            val upload = found.uploads.firstOrNull()
            page = found
            selected = upload
            link = if (upload != null) null else if (found.failed.isEmpty()) LinkProblem.Empty else LinkProblem.Failed
        } else if (search.provider != null && prior != null) {
            val known = prior.uploads.mapTo(mutableSetOf()) { it.source.url }
            val retry = search.provider
            page = UploadPage(prior.query, if (retry in found.failed) prior.failed else prior.failed - retry,
                prior.uploads + found.uploads.filter { known.add(it.source.url) })
        } else page = found
    }
}

private fun Upload.facts(): UploadFacts {
    val delta = lengthDeltaMs
    val off = delta?.takeIf { kotlin.math.abs(it) > 3_000 }
    val word = versionWord?.replaceFirstChar(Char::titlecase)
    return UploadFacts(title, uploader, provider, thumbnailUrl, durationMs,
        if (durationMs == null) DiscoverCopy.LENGTH_UNKNOWN else off?.let(DiscoverCopy::difference) ?: word,
        if (durationMs == null) DiscoverCopy.LENGTH_UNKNOWN else off?.let(DiscoverCopy::differenceSpoken) ?: word, far = differs)
}

/** Picks the audio for one song. Its title, artist, album and cover stay MusicBrainz's whatever is chosen. */
@OptIn(ExperimentalFoundationApi::class)
@Composable internal fun ChooseSource(model: ProductViewModel, page: MusicRowHost, request: SourceRequest) {
    val actions = page.actions
    val scope = actions.scope
    val song = request.song
    val state = request.search
    val visit = catalogVisit(request) { actions.choosing === request && model.graph.session.previewOwnerCurrent(scope) }
    val host = remember(page, visit) { MusicRowHost(page.client, actions, visit, page.onImports) { visit?.current() == true } }
    val playback by model.playback.collectAsStateWithLifecycle()
    val work = rememberCoroutineScope()
    val context = LocalContext.current
    val focus = LocalFocusManager.current
    val field = remember { FocusRequester() }
    var hearing by remember(request) { mutableStateOf<Upload?>(null) }
    var starting by remember(request) { mutableStateOf(false) }
    val using = starting || state.sent != null
    val large = LocalDensity.current.fontScale >= 1.3f
    // A phone on its side has no height to spare: everything but the actions scrolls.
    val short = LocalConfiguration.current.screenHeightDp < 480
    fun close() { visit?.retire(); actions.closeSource(request) }

    val pending = state.pending
    LaunchedEffect(visit, pending) {
        if (visit == null || pending == null) return@LaunchedEffect
        if (pending.typed) delay(TYPING_PAUSE_MS)
        state.last = pending
        try {
            val found = visit.read { calls, valid ->
                model.graph.api.musicReads.uploads(scope, song.recording, pending.text, song.index, pending.provider, song.edition, calls, valid)
            }
            if (visit.current() && state.pending === pending) { state.accept(pending, found); state.pending = null }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (error: Exception) {
            if (!visit.current() || state.pending !== pending) return@LaunchedEffect
            state.pending = null
            if (pending.provider != null) return@LaunchedEffect // Its failure is still shown.
            val offline = (error as? SafeFailure)?.reason == SafeFailure.Reason.Network
            if (offline) state.offline = true
            else if ((error as? MusicRefused)?.reason == MusicRefusal.UnsupportedLink) state.link = LinkProblem.Unsupported
            else if ((error as? MusicRefused)?.reason == MusicRefusal.ProtectedLink) state.link = LinkProblem.Protected
            else if (pending.text != null && isLink(pending.text)) state.link = LinkProblem.Failed
            else state.failed = true
        }
    }

    fun refuse(upload: Upload, note: String, bad: Boolean = true) { state.refused = Answer(upload, note, bad); actions.announce(spoken(upload.title, note)) }
    fun sounds(upload: Upload) = playback.source == PlaybackSource.DiscoveryPreview && actions.sounds(song, upload.preview)
    fun hear(upload: Upload) {
        if (visit?.current() != true || using) return
        state.selected = upload
        state.refused = null
        if (sounds(upload)) { model.controller.toggle(); return }
        hearing = upload
        work.launch {
            try {
                val heard = actions.hear(song, upload) { visit.current() && hearing === upload }
                if (hearing === upload && heard in setOf(Audition.NoAudio, Audition.Failed)) refuse(upload, DiscoverCopy.COULD_NOT_PLAY)
            } finally { if (hearing === upload) hearing = null }
        }
    }
    fun use() {
        val upload = state.selected ?: return
        if (visit?.current() != true || using) return
        hearing = null
        state.refused = null
        if (request.intent == SourceIntent.Add) {
            // What this account has now, not when the sheet opened: a download may have finished behind it.
            val copy = actions.track(request.row)
            state.sent = SentPick(upload, copy, model.graph.musicAdds.add(scope, song, upload, copy))
            return
        }
        starting = true
        work.launch {
            try {
                when (actions.hear(song, upload) { visit.current() && starting }) {
                    // Playing is not saving. Add later uses this upload without asking.
                    Audition.Started -> { actions.keep(request, upload); close() }
                    Audition.Retired -> Unit
                    else -> refuse(upload, DiscoverCopy.COULD_NOT_PLAY)
                }
            } finally { starting = false }
        }
    }
    // The request is the account's, so its answer finds the sheet even if the phone was turned meanwhile.
    val sent = state.sent
    LaunchedEffect(visit, sent) {
        if (visit == null || sent == null) return@LaunchedEffect
        val outcome = sent.answer.await()
        state.sent = null
        when (outcome) {
            AddOutcome.Accepted -> { actions.announce(DiscoverCopy.adding(song.title)); close() }
            // A newer pick or another account has taken over, and this sheet with it.
            AddOutcome.Ignored -> Unit
            // The sheet stays, so another upload can be chosen.
            AddOutcome.AlreadyYours -> refuse(sent.upload, DiscoverCopy.ALREADY_YOURS, bad = false)
            is AddOutcome.AlreadySaved -> refuse(sent.upload, DiscoverCopy.alreadySaved(outcome.title))
            else -> refuse(sent.upload, if (sent.copy != null) DiscoverCopy.couldNotReplace(song.title) else DiscoverCopy.COULD_NOT_ADD)
        }
    }

    val found = state.page
    val rows = found?.uploads.orEmpty().filter { state.filter == null || it.provider == state.filter }
    val selected = state.selected?.takeIf { chosen -> rows.any { it === chosen } }
    val list = state.list.state
    state.list.Settle(loaded = state.pending?.let { it.provider != null } ?: true, above = if (large || short) 2 else 0)
    @Composable fun Top() {
        PinnedSong(song, host, length = true)
        SoundQSearchStrip(state.editor, state::edit, if (state.linking) DiscoverCopy.LINK_FIELD else DiscoverCopy.SOURCE_FIELD,
            if (state.linking) DiscoverCopy.LINK_FIELD else DiscoverCopy.SOURCE_FIELD_SPOKEN, DiscoverCopy.SOURCE_FIELD_SPOKEN,
            DiscoverCopy.CLEAR_SEARCH, null, { state.edit(TextFieldValue()); field.requestFocus() },
            editorModifier = Modifier.focusRequester(field), compact = true, clearWhenEmpty = false)
        val failed = found?.failed.orEmpty()
        SoundQTabs(listOf("All") + SourceProvider.entries.map { it.label }, state.filter?.let { it.ordinal + 1 } ?: 0, Modifier.fillMaxWidth(),
            SoundQTabsTreatment.MainPageCells, alerts = failed.associate { it.ordinal + 1 to DiscoverCopy.providerFailed(it) }) { index ->
            state.filter = if (index == 0) null else SourceProvider.entries[index - 1]
        }
    }
    SoundQWorkspaceSheet(DiscoverCopy.CHOOSE, ::close, description = DiscoverCopy.chooseFor(song.title), closeLabel = DiscoverCopy.CLOSE,
        titleStyle = SoundQ.typography.pageTitle, fixedTitle = !large && !short, container = SoundQ.colors.background) {
        if (!large && !short) Top()
        LazyColumn(Modifier.weight(1f).fillMaxWidth().testTag("choose-source").selectableGroup(), state = list) {
            if (large || short) {
                // Large text needs the height more than the title does.
                item("title") { SoundQWorkspaceTitle(DiscoverCopy.CHOOSE, ::close, DiscoverCopy.CLOSE, SoundQ.typography.pageTitle) }
                if (short) item("top") { Column { Top() } } else stickyHeader("top") { Column(Modifier.background(SoundQ.colors.background)) { Top() } }
            }
            val asking = state.pending
            val paste: () -> Unit = { state.paste(); field.requestFocus() }
            if (asking != null && asking.provider == null) { musicSkeletons(7, "source", DiscoverCopy.SEARCHING_UPLOADS); return@LazyColumn }
            when {
                state.offline -> item("offline") { MusicNotice(DiscoverCopy.OFFLINE, DiscoverCopy.OFFLINE_RETRY, { state.retry() }) }
                state.link == LinkProblem.Unsupported -> item("link") { MusicNotice(DiscoverCopy.LINK_UNSUPPORTED) }
                state.link == LinkProblem.Protected -> item("link") { MusicNotice(DiscoverCopy.LINK_PROTECTED) }
                state.link == LinkProblem.Empty -> item("link") { MusicNotice(DiscoverCopy.LINK_EMPTY) }
                state.link == LinkProblem.Failed -> item("link") { MusicNotice(DiscoverCopy.LINK_FAILED, DiscoverCopy.LINK_RETRY, { state.retry() }) }
                state.failed || found != null && found.failed.size == SourceProvider.entries.size ->
                    item("failed") { MusicNotice(DiscoverCopy.NONE_SEARCHED, DiscoverCopy.RETRY_SEARCH, { state.retry() }) }
                found != null -> {
                    items(rows, key = { it.source.url }) { upload ->
                        val chosen = upload === selected
                        val answer = state.refused?.takeIf { it.upload === upload }
                        val refused = answer?.note
                            ?: request.marked?.takeIf { it.first.url == upload.source.url && state.refused == null }?.second
                        val automatic = DiscoverCopy.AUTOMATIC.takeIf { request.automatic?.url == upload.source.url }
                        val note = refused ?: DiscoverCopy.OTHER_VERSION.takeIf { chosen && upload.differs } ?: automatic
                        val facts = upload.facts()
                        UploadRow(facts, model.graph.mediaClient, visit ?: request, { visit?.current() == true }, {
                            if (!using) { state.selected = upload; if (!chosen) state.refused = null }
                        }, selected = chosen, enabled = visit != null, note = note, bad = refused != null && answer?.bad != false,
                            description = spoken(upload.title, upload.uploader, upload.provider.label, upload.durationMs?.let(DiscoverCopy::spokenLength),
                                facts.spokenDifference, refused ?: DiscoverCopy.OTHER_VERSION.takeIf { upload.differs } ?: automatic)) { cell ->
                            val busy = hearing === upload || using && chosen
                            val on = sounds(upload) && playback.isPlaying
                            if (busy) Box(cell, contentAlignment = Alignment.Center) {
                                CircularProgressIndicator(Modifier.size(20.dp).semantics { contentDescription = DiscoverCopy.loading(upload.title) },
                                    color = SoundQ.colors.primary, strokeWidth = 2.dp)
                            } else Box(cell.semantics { contentDescription = if (on) DiscoverCopy.pause(upload.title) else DiscoverCopy.preview(upload.title) }
                                .clickable(enabled = visit != null, role = Role.Button) { hear(upload) }, contentAlignment = Alignment.Center) {
                                SoundQIcon(if (on) SoundQIcon.Pause else SoundQIcon.Play, null, tint = SoundQ.colors.text)
                            }
                        }
                    }
                    val failed = found.failed.filter { state.filter == null || it == state.filter }
                    if (asking != null) musicSkeletons(2, "retry", DiscoverCopy.SEARCHING_UPLOADS)
                    else failed.forEach { provider -> item("failed-${provider.wire}") {
                        MusicNotice(DiscoverCopy.notSearched(provider), DiscoverCopy.retrySearch(provider), { state.retry(provider) })
                    } }
                    if (rows.isEmpty() && failed.isEmpty() && asking == null) item("none") { MusicNotice(DiscoverCopy.noUploads(state.filter)) }
                }
            }
            if (found != null || state.link != null || state.failed || state.offline) item("paste") {
                SoundQListActionRow(DiscoverCopy.PASTE, paste, vector = SoundQPlayerIcon.Link)
            }
        }
        if (rows.isNotEmpty() && (state.link == null)) SourceBar(request.intent, song.title.takeIf { actions.row(request.row).trackId != null }, selected, using, large && !short, {
            selected?.let { openUpload(context, it.source) }
        }) { focus.clearFocus(); use() }
    }
}

/** There from the first results and disabled until something is selected, so the list never moves. */
@Composable private fun SourceBar(intent: SourceIntent, /** The song, when this account already has a copy of it. */ owned: String?, upload: Upload?, using: Boolean, stacked: Boolean, open: () -> Unit, use: () -> Unit) {
    val colors = SoundQ.colors
    val style = SoundQ.typography.title.copy(fontSize = SoundQ.typography.title.fontSize * .93f)
    val enabled = upload != null && !using
    @Composable fun Open(modifier: Modifier) = Row(modifier.heightIn(min = if (stacked) 56.dp else 64.dp)
        .clickable(enabled = upload != null, role = Role.Button, onClick = open)
        .semantics(mergeDescendants = true) { contentDescription = upload?.let { DiscoverCopy.openUpload(it.provider, it.title) } ?: DiscoverCopy.OPEN_UPLOAD }
        .padding(horizontal = 14.dp), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally), verticalAlignment = Alignment.CenterVertically) {
        val ink = if (upload != null) colors.text else colors.disabled
        SoundQIcon(SoundQPlayerIcon.Open, null, tint = ink)
        Text(DiscoverCopy.OPEN_UPLOAD, style = style, color = ink)
    }
    @Composable fun Use(modifier: Modifier) = Column(modifier.heightIn(min = if (stacked) 56.dp else 64.dp)
        .background(if (enabled) colors.primary else colors.raised)
        .clickable(enabled = enabled, role = Role.Button, onClick = use)
        .semantics(mergeDescendants = true) { contentDescription = if (intent == SourceIntent.Play) DiscoverCopy.USE_PLAY_SPOKEN
            else owned?.let(DiscoverCopy::useReplaceSpoken) ?: DiscoverCopy.USE_ADD_SPOKEN }
        .padding(horizontal = 14.dp, vertical = 6.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
        val ink = if (enabled) colors.onPrimary else colors.disabled
        Text(DiscoverCopy.USE, style = style, color = ink, textAlign = TextAlign.Center)
        Text(if (intent == SourceIntent.Play) DiscoverCopy.USE_PLAY else if (owned != null) DiscoverCopy.USE_REPLACE else DiscoverCopy.USE_ADD,
            style = SoundQ.typography.caption.copy(fontWeight = FontWeight.Normal), color = ink, textAlign = TextAlign.Center)
    }
    SoundQDivider()
    if (stacked) Column(Modifier.fillMaxWidth().testTag("source-bar").navigationBarsPadding()) { Open(Modifier.fillMaxWidth()); Use(Modifier.fillMaxWidth()) }
    else Row(Modifier.fillMaxWidth().testTag("source-bar").navigationBarsPadding(), verticalAlignment = Alignment.CenterVertically) { Open(Modifier); Use(Modifier.weight(1f)) }
}
