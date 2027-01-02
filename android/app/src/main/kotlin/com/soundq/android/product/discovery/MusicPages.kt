package com.soundq.android.product.discovery

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.Track
import com.soundq.android.data.catalog.*
import com.soundq.android.data.discovery.*
import com.soundq.android.product.ProductViewModel
import com.soundq.designsystem.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private const val OVERVIEW_ROWS = 5
private const val ARTIST_TYPING_PAUSE_MS = 350L

/** One of an artist's two lists, or a search inside it. Accepted rows survive leaving the page and coming back. */
internal class MusicList(val kind: DiscoveryResultType, val query: String = "") {
    var music by mutableStateOf<MusicResults?>(null)
        private set
    var problem by mutableStateOf<String?>(null)
        private set
    private var demand by mutableStateOf<Any?>(Any())
    val waiting get() = demand != null
    fun load() { if (demand == null && (music == null || music?.next != null)) { problem = null; demand = Any() } }

    @Composable fun Read(model: ProductViewModel, scope: com.soundq.android.data.AccountScope, artist: ArtistMbid, visit: EntityBrowseVisit?, missing: () -> Unit) {
        val request = demand
        LaunchedEffect(visit, request) {
            if (visit == null || request == null) return@LaunchedEffect
            val prior = music
            if (query.isNotEmpty() && prior == null) delay(ARTIST_TYPING_PAUSE_MS)
            try {
                val page = visit.read { calls, valid ->
                    model.graph.api.musicReads.search(scope, query, kind, prior?.next ?: 0, artist, calls = calls, valid = valid)
                }
                if (visit.current() && demand === request) { music = prior?.more(page) ?: MusicResults(page); demand = null }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: MusicRouteMissing) { if (visit.current()) missing() }
            catch (error: Exception) {
                if (visit.current() && demand === request) {
                    demand = null
                    problem = if ((error as? SafeFailure)?.reason == SafeFailure.Reason.Network) DiscoverCopy.OFFLINE else ""
                }
            }
        }
    }
}

internal class MusicArtist(override val artist: ArtistMbid, val name: String, val note: String, val overview: ListPlace = ListPlace(),
    val foundList: ListPlace = ListPlace()) : EntityDestination(DiscoverCopy.ARTIST), ArtistDestination {
    val releases = MusicList(DiscoveryResultType.Album)
    val songs = MusicList(DiscoveryResultType.Song)
    override val lists get() = listOf(overview, foundList)
    var editor by mutableStateOf(TextFieldValue())
        private set
    var found by mutableStateOf<Pair<MusicList, MusicList>?>(null)
        private set
    val list get() = if (found == null) overview else foundList
    override val searching get() = found != null
    override fun endSearch() { edit(TextFieldValue()) }
    /** [moved] is false when a page comes back with the words it had. */
    fun edit(value: TextFieldValue, moved: Boolean = true) {
        val before = editor.text.trim()
        editor = value
        val words = value.text.trim()
        if (words == before) return
        if (moved) foundList.top()
        found = if (words.isEmpty() || words.codePointCount(0, words.length) > MusicReads.MAX_QUERY) null
            else MusicList(DiscoveryResultType.Song, words) to MusicList(DiscoveryResultType.Album, words)
    }
}
internal class MusicShelf(val owner: MusicArtist, val kind: DiscoveryResultType, val list: ListPlace = ListPlace()) : EntityDestination(DiscoverCopy.RELEASES) {
    override val lists get() = listOf(list)
    var filter by mutableStateOf(DiscoverCopy.FILTERS.first())
}
internal class MusicRelease(group: ReleaseGroupMbid, val title: String, val artist: String, val date: String, val type: ReleaseType?,
    val covers: List<CaaArtworkRef>, val credits: List<DiscoverArtistCredit>, wanted: ReleaseMbid? = null, val list: ListPlace = ListPlace()) :
    EntityDestination(DiscoverCopy.RELEASE) {
    override val lists get() = listOf(list)
    /** The row's ID until the server answers, and then the one it answered with. */
    var group by mutableStateOf(group)
        private set
    var page by mutableStateOf<ReleasePage?>(null)
        private set
    /** The edition asked for. Null is the server's default. */
    var wanted by mutableStateOf(wanted)
        private set
    var problem by mutableStateOf<String?>(null)
        private set
    private var demand by mutableStateOf<Any?>(Any())
    val waiting get() = demand != null
    fun choose(edition: ReleaseMbid) { if (edition != page?.edition?.id || waiting || problem != null) { wanted = edition; load() } }
    fun load() { problem = null; demand = Any() }

    @Composable fun Read(model: ProductViewModel, scope: com.soundq.android.data.AccountScope, visit: EntityBrowseVisit?, missing: () -> Unit) {
        val request = demand
        LaunchedEffect(visit, request) {
            if (visit == null || request == null) return@LaunchedEffect
            val edition = wanted
            try {
                val found = visit.read { calls, valid -> model.graph.api.musicReads.release(scope, group, edition, calls, valid) }
                if (visit.current() && demand === request) { page = found; group = found.group; demand = null }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: MusicRouteMissing) { if (visit.current()) missing() }
            catch (error: Exception) {
                if (visit.current() && demand === request) {
                    demand = null
                    problem = if ((error as? SafeFailure)?.reason == SafeFailure.Reason.Network) DiscoverCopy.OFFLINE else ""
                }
            }
        }
    }
}

internal fun CatalogEntry.destination(): EntityDestination? = when (kind) {
    DiscoveryResultType.Artist -> MusicArtist(ArtistMbid(mbid), title, version)
    DiscoveryResultType.Album -> MusicRelease(ReleaseGroupMbid(mbid), title, artist, releaseDate, releaseType, covers(), artists.map { DiscoverArtistCredit(it, artist) })
    else -> null
}

/** Artist and release pages, kept as one stack so Back returns to the same rows and place. */
@Composable internal fun MusicPages(model: ProductViewModel, scope: com.soundq.android.data.AccountScope, entry: MusicPageEntry,
    root: RadarArtworkRoute, onImports: () -> Unit, addToPlaylist: (Track, () -> Boolean) -> Unit, onExit: () -> Unit, older: () -> Unit, origin: () -> Boolean) {
    val current by rememberUpdatedState(origin)
    val nav = remember(entry, scope) { entry.shownBy { model.graph.session.previewOwnerCurrent(scope) && current() }; entry.nav }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val shown = origin()
    DisposableEffect(nav, lifecycle, shown, root) {
        fun sync() = nav.setResumed(shown && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) { root.current() }
        val observer = LifecycleEventObserver { _, _ -> sync() }
        lifecycle.addObserver(observer); sync()
        onDispose { nav.setResumed(false); lifecycle.removeObserver(observer) }
    }
    val visit = nav.visit
    val destination = nav.destination
    val actions = rememberMusicSongActions(model, scope, nav to destination, root, shown && visit != null, destination.sheet)
    val host = remember(actions, visit) { MusicRowHost(model.graph.mediaClient, actions, visit, onImports) { visit?.current() == true } }
    val focus = LocalFocusManager.current
    fun back() { focus.clearFocus(); actions.clear(); nav.back(onExit) }
    fun push(next: EntityDestination) { if (visit?.current() == true) { focus.clearFocus(); actions.clear(); nav.push(next) } }
    fun artist(credit: DiscoverArtistCredit) { if (visit?.current() == true) { focus.clearFocus(); actions.clear(); nav.openArtist(credit) } }
    BackHandler(shown) { back() }
    Column(Modifier.fillMaxSize()) {
        when (destination) {
            is MusicArtist -> ArtistPage(model, destination, host, visit, scope, older, ::back, ::push)
            is MusicShelf -> ShelfPage(model, destination, host, visit, scope, older, ::back, ::push)
            is MusicRelease -> ReleasePageContent(model, destination, host, visit, scope, older, ::back, ::artist)
            else -> Unit
        }
    }
    MusicSongSheets(model, host, if (destination is MusicRelease) null else { group, song ->
        push(MusicRelease(group, song.album, song.artist, "", null, song.covers, emptyList()))
    }, ::artist, addToPlaylist)
}

@Composable private fun PageBar(title: String, back: () -> Unit, spokenTitle: String = title, note: String = "", trailing: @Composable RowScope.() -> Unit = {}) {
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp), verticalAlignment = Alignment.CenterVertically) {
        SoundQIconButton(SoundQIcon.Back, DiscoverCopy.BACK, back, Modifier.heightIn(min = 56.dp), outlined = false)
        Column(Modifier.weight(1f).padding(horizontal = SoundQ.spacing.gutter)) {
            if (title.isNotEmpty()) Text(title, Modifier.semantics { heading(); contentDescription = spokenTitle }, style = SoundQ.typography.title, color = SoundQ.colors.text,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (note.isNotBlank()) Text(note, style = SoundQ.typography.caption, color = SoundQ.colors.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        trailing()
    }
    SoundQDivider()
}

private fun LazyListScope.releases(rows: List<CatalogEntry>, music: MusicResults, artist: String, host: MusicRowHost, open: (EntityDestination) -> Unit) {
    items(rows, key = { it.key }) { row ->
        ReleaseRow(row.title, row.artist.ifBlank { artist }, music.type(row), row.releaseDate, row.covers(), host, onArtistPage = true) {
            row.destination()?.let(open)
        }
    }
}
private fun LazyListScope.songs(rows: List<CatalogEntry>, host: MusicRowHost, scroll: LazyListState) {
    items(rows, key = { it.key }) { row ->
        MusicSongRow(remember(row) { row.song() }, host, remember(row, host) { SongPlace(host.current) { scroll.shows(row.key) } }, hideArtist = true)
    }
}
/** The list's own failure, never an empty answer. */
private fun LazyListScope.problem(list: MusicList, words: String, retry: String) {
    val problem = list.problem ?: return
    item("failed-${list.kind.name}") {
        if (list.music != null) MusicNotice(DiscoverCopy.MORE_FAILED, DiscoverCopy.MORE_RETRY, list::load)
        else if (problem == DiscoverCopy.OFFLINE) MusicNotice(problem, DiscoverCopy.OFFLINE_RETRY, list::load)
        else MusicNotice(words, retry, list::load)
    }
}

@Composable private fun ArtistPage(model: ProductViewModel, page: MusicArtist, host: MusicRowHost, visit: EntityBrowseVisit?,
    scope: com.soundq.android.data.AccountScope, older: () -> Unit, back: () -> Unit, push: (EntityDestination) -> Unit) {
    val found = page.found
    val focus = LocalFocusManager.current
    if (found == null) {
        page.releases.Read(model, scope, page.artist, visit, older)
        page.songs.Read(model, scope, page.artist, visit, older)
    } else key(found) {
        found.first.Read(model, scope, page.artist, visit, older)
        found.second.Read(model, scope, page.artist, visit, older)
    }
    PageBar(page.name, back, note = page.note)
    SoundQSearchStrip(page.editor, { host.actions.clear(); page.edit(it) }, DiscoverCopy.ARTIST_FIELD, DiscoverCopy.artistField(page.name),
        DiscoverCopy.artistField(page.name), DiscoverCopy.CLEAR_SEARCH, null, { host.actions.clear(); page.edit(TextFieldValue()); focus.clearFocus() },
        clearWhenEmpty = false)
    val scroll = page.list.state
    page.list.Settle(loaded = if (found == null) !page.releases.waiting && !page.songs.waiting else !found.first.waiting && !found.second.waiting)
    LazyColumn(Modifier.fillMaxSize().testTag("music-artist"), state = scroll) {
        if (found == null) {
            val releases = page.releases.music
            if (releases == null || releases.results.isNotEmpty()) item("releases") { SoundQSectionHeading(DiscoverCopy.RELEASES) }
            if (releases != null) releases(releases.results.take(OVERVIEW_ROWS), releases, page.name, host, push)
            else if (page.releases.waiting) musicSkeletons(OVERVIEW_ROWS, "releases")
            else problem(page.releases, DiscoverCopy.RELEASES_FAILED, DiscoverCopy.RELEASES_RETRY)
            if (releases != null && (releases.results.size > OVERVIEW_ROWS || releases.next != null)) item("all-releases") {
                SoundQListActionRow(DiscoverCopy.ALL_RELEASES, { push(MusicShelf(page, DiscoveryResultType.Album)) })
            }
            val songs = page.songs.music
            if (songs == null || songs.results.isNotEmpty()) item("songs") { SoundQSectionHeading(DiscoverCopy.SONGS) }
            if (songs != null) songs(songs.results.take(OVERVIEW_ROWS), host, scroll)
            else if (page.songs.waiting) musicSkeletons(OVERVIEW_ROWS, "songs")
            else problem(page.songs, DiscoverCopy.SONGS_FAILED, DiscoverCopy.SONGS_RETRY)
            if (songs != null && (songs.results.size > OVERVIEW_ROWS || songs.next != null)) item("all-songs") {
                SoundQListActionRow(DiscoverCopy.ALL_SONGS, { push(MusicShelf(page, DiscoveryResultType.Song)) })
            }
            if (releases?.results?.isEmpty() == true && songs?.results?.isEmpty() == true) item("none") { MusicNotice(DiscoverCopy.NO_MATCHES) }
        } else {
            val (songs, releases) = found
            val both = listOf(songs, releases)
            if (both.any { it.waiting && it.music == null }) { musicSkeletons(6, "inside", DiscoverCopy.SEARCHING_MUSIC); return@LazyColumn }
            songs.music?.results?.takeIf { it.isNotEmpty() }?.let { rows ->
                item("found-songs") { SoundQSectionHeading(DiscoverCopy.SONGS) }
                songs(rows, host, scroll)
            }
            releases.music?.takeIf { it.results.isNotEmpty() }?.let { music ->
                item("found-releases") { SoundQSectionHeading(DiscoverCopy.RELEASES) }
                releases(music.results, music, page.name, host, push)
            }
            val lost = both.filter { it.music == null || it.music?.partial == true && it.music?.results?.isEmpty() == true }
            if (lost.isNotEmpty()) item("inside-failed") {
                val offline = lost.any { it.problem == DiscoverCopy.OFFLINE }
                MusicNotice(if (offline) DiscoverCopy.OFFLINE else DiscoverCopy.MUSIC_FAILED, if (offline) DiscoverCopy.OFFLINE_RETRY else DiscoverCopy.MUSIC_RETRY,
                    { lost.forEach { it.load() } })
            } else if (both.all { it.music?.results?.isEmpty() == true }) item("inside-none") { MusicNotice(DiscoverCopy.NO_MATCHES) }
        }
    }
}

private fun filterOf(type: ReleaseType?) = when (type) {
    null -> null
    ReleaseType.Album -> DiscoverCopy.FILTERS[1]
    ReleaseType.EP, ReleaseType.Single -> DiscoverCopy.FILTERS[2]
    else -> DiscoverCopy.FILTERS[3]
}

@Composable private fun ShelfPage(model: ProductViewModel, page: MusicShelf, host: MusicRowHost, visit: EntityBrowseVisit?,
    scope: com.soundq.android.data.AccountScope, older: () -> Unit, back: () -> Unit, push: (EntityDestination) -> Unit) {
    val artist = page.owner
    val release = page.kind == DiscoveryResultType.Album
    val list = if (release) artist.releases else artist.songs
    list.Read(model, scope, artist.artist, visit, older)
    val music = list.music
    PageBar(if (release) DiscoverCopy.RELEASES else DiscoverCopy.SONGS, back, if (release) DiscoverCopy.releasesBy(artist.name) else DiscoverCopy.songsBy(artist.name))
    // Only the kinds this artist is known to have. They join after All, so nothing already there moves.
    val kinds = if (release && music != null) music.results.mapNotNullTo(mutableSetOf()) { filterOf(music.type(it)) } else emptySet()
    val filters = DiscoverCopy.FILTERS.filterIndexed { index, name -> index == 0 || name in kinds }
    if (filters.size > 1) SoundQTabs(filters, filters.indexOf(page.filter).coerceAtLeast(0), Modifier.fillMaxWidth(), SoundQTabsTreatment.MainPageCells) {
        page.filter = filters[it]
    }
    val scroll = page.list.state
    page.list.Settle(loaded = music != null, more = music?.next != null && list.problem == null)
    LoadOnApproach(scroll, music, visit != null && music?.next != null && !list.waiting && list.problem == null, list::load)
    LazyColumn(Modifier.fillMaxSize().testTag("music-shelf"), state = scroll) {
        if (music != null) {
            if (release) releases(music.results.filter { page.filter == DiscoverCopy.FILTERS[0] || filterOf(music.type(it)) == page.filter }, music, artist.name, host, push)
            else songs(music.results, host, scroll)
        }
        if (list.waiting) musicSkeletons(if (music == null) 8 else 2, "shelf")
        problem(list, if (release) DiscoverCopy.RELEASES_FAILED else DiscoverCopy.SONGS_FAILED, if (release) DiscoverCopy.RELEASES_RETRY else DiscoverCopy.SONGS_RETRY)
    }
}

/** What tells two editions apart. Only real differences are shown, then a short code when nothing else differs. */
private fun editionFacts(edition: ReleaseEdition) = joined(DiscoverCopy.formats(edition.formats), DiscoverCopy.place(edition.country), DiscoverCopy.date(edition.date))
private fun editionLabels(editions: List<ReleaseEdition>): Map<ReleaseMbid, Pair<String, String>> {
    val lines = editions.associate { edition ->
        edition.id to (joined(DiscoverCopy.formats(edition.formats), DiscoverCopy.place(edition.country)) to
            joined(DiscoverCopy.date(edition.date), edition.songs?.takeIf { it > 0 }?.let { DiscoverCopy.songCount(it, null) },
                edition.discs.takeIf { it > 1 }?.let(DiscoverCopy::discs), edition.note))
    }
    val repeated = lines.values.groupingBy { it }.eachCount()
    return lines.mapValues { (id, line) -> if (repeated.getValue(line) > 1) line.first to joined(line.second, DiscoverCopy.editionId(id.value.take(8))) else line }
}

@Composable private fun ReleasePageContent(model: ProductViewModel, page: MusicRelease, host: MusicRowHost, visit: EntityBrowseVisit?,
    scope: com.soundq.android.data.AccountScope, older: () -> Unit, back: () -> Unit, openArtist: (DiscoverArtistCredit) -> Unit) {
    page.Read(model, scope, visit, older)
    val found = page.page
    val work = rememberCoroutineScope()
    var choosing by remember(page) { mutableStateOf(false) }
    val edition = found?.edition
    val covers = listOfNotNull(edition?.let { CaaArtworkRef.Edition(it.id) }) + releaseCovers(page.group, page.covers)
    val tracks = remember(found) { found?.tracks.orEmpty().map { track ->
        track to track.song?.let { recording ->
            MusicSong(track, SongFacts(recording, track.title, track.artist.ifBlank { found!!.artist }, found!!.title, "", track.durationMs,
                listOf(CaaArtworkRef.Edition(found.edition.id), CaaArtworkRef.Group(found.group)), edition = found.edition.id, track = track.number,
                disc = track.disc.takeIf { found.edition.discs > 1 }), track.trackId, artists = found.credits, album = found.group)
        }
    } }
    val playable = tracks.mapNotNull { (_, song) -> song }
    val owned = playable.mapNotNull { song -> host.actions.row(song).trackId }.distinct()
    var starting by remember(page) { mutableStateOf(false) }
    fun play() {
        if (starting || visit?.current() != true) return
        starting = true
        work.launch {
            try {
                val songs = withContext(Dispatchers.IO) { model.graph.api.music.accountCopies(scope, owned) { visit.current() } }
                if (visit.current() && songs.isNotEmpty()) {
                    songs.forEach { model.graph.rememberCatalogTrack(scope, it) }
                    model.controller.playContext(songs, 0, valid = { model.graph.session.remoteCurrent(scope) }, expectedEpoch = scope.epoch)
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { host.actions.announce(DiscoverCopy.couldNotPlay(page.title)) }
            finally { starting = false }
        }
    }
    PageBar("", back) {
        if (owned.isNotEmpty()) PlayButton(DiscoverCopy.play(owned.size, playable.size), DiscoverCopy.playSpoken(owned.size, playable.size, page.title), ::play)
    }
    val scroll = page.list.state
    page.list.Settle(loaded = !page.waiting)
    LazyColumn(Modifier.fillMaxSize().testTag("music-release"), state = scroll) {
        item("intro") { ReleaseIntro(page, found, tracks, covers, host, openArtist) }
        if (found != null && found.editions.size > 1) item("edition") {
            EditionRow(editionFacts(found.edition)) { if (visit?.current() == true) choosing = true }
        }
        when {
            page.waiting -> musicSkeletons(6, "tracks", DiscoverCopy.TRACKS_LOADING)
            page.problem != null -> item("failed") {
                if (page.problem == DiscoverCopy.OFFLINE) MusicNotice(DiscoverCopy.OFFLINE, DiscoverCopy.OFFLINE_RETRY, page::load)
                else MusicNotice(DiscoverCopy.TRACKS_FAILED, DiscoverCopy.TRACKS_RETRY, page::load)
            }
            tracks.isEmpty() -> item("none") { MusicNotice(DiscoverCopy.TRACKS_NONE) }
            else -> items(tracks.size, key = { "track:$it" }) { index ->
                val (track, song) = tracks[index]
                if (found!!.edition.discs > 1 && (index == 0 || tracks[index - 1].first.disc != track.disc)) SoundQSectionHeading(DiscoverCopy.disc(track.disc))
                TrackRow(track, song, host) { scroll.shows("track:$index") }
            }
        }
    }
    if (choosing && found != null) EditionSheet(found, { choosing = false }) { chosen -> choosing = false; host.actions.clear(); page.choose(chosen) }
}

@Composable private fun PlayButton(label: String, description: String, play: () -> Unit) {
    Row(Modifier.heightIn(min = 56.dp).background(SoundQ.colors.primary).semantics(mergeDescendants = true) { contentDescription = description }
        .clickable(role = Role.Button, onClick = play).padding(start = 14.dp, end = 18.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        SoundQIcon(SoundQIcon.Play, null, tint = SoundQ.colors.onPrimary)
        Text(label, style = SoundQ.typography.title, color = SoundQ.colors.onPrimary, maxLines = 1)
    }
}

@Composable private fun ReleaseIntro(page: MusicRelease, found: ReleasePage?, tracks: List<Pair<ReleaseTrack, MusicSong?>>, covers: List<CaaArtworkRef>,
    host: MusicRowHost, openArtist: (DiscoverArtistCredit) -> Unit) {
    val type = (found?.type ?: page.type)?.takeUnless { it == ReleaseType.Other }?.name
    val credits = found?.credits?.ifEmpty { null } ?: page.credits.take(1)
    val lengths = tracks.filter { (track, _) -> track.counted }.map { (track, song) -> song?.let { host.actions.row(it).lengthMs } ?: track.durationMs }
    val songs = found?.edition?.songs ?: lengths.size
    Row(Modifier.fillMaxWidth().heightIn(min = 144.dp).mediaRowBottomRule(), verticalAlignment = Alignment.CenterVertically) {
        CoverArt(host.client, covers, 144.dp, CoverArt.pages, host.surface, Modifier.align(Alignment.Top).testTag("release-cover"), host.current)
        Column(Modifier.weight(1f).padding(horizontal = 12.dp, vertical = 8.dp)) {
            Text(found?.title ?: page.title, Modifier.semantics { heading() }, style = SoundQ.typography.pageTitle, color = SoundQ.colors.text)
            if (credits.isEmpty()) Text(found?.artist ?: page.artist, style = SoundQ.typography.title, color = SoundQ.colors.muted)
            credits.forEach { credit ->
                val name = credit.name.ifBlank { found?.artist ?: page.artist }
                Row(Modifier.heightIn(min = 48.dp).semantics(mergeDescendants = true) { contentDescription = DiscoverCopy.openArtist(name) }
                    .clickable(role = Role.Button) { openArtist(DiscoverArtistCredit(credit.id, name)) }, verticalAlignment = Alignment.CenterVertically) {
                    Text(name, Modifier.weight(1f, fill = false), style = SoundQ.typography.title, color = SoundQ.colors.primary)
                    SoundQIcon(SoundQIcon.Arrow, null, Modifier.size(18.dp), tint = SoundQ.colors.primary)
                }
            }
            joined(type, DiscoverCopy.date(found?.edition?.date?.ifBlank { null } ?: found?.date?.ifBlank { null } ?: page.date)).takeIf(String::isNotEmpty)?.let {
                Text(it, style = SoundQ.typography.caption, color = SoundQ.colors.muted)
            }
            if (songs > 0) Text(DiscoverCopy.songCount(songs, if (lengths.size != songs || lengths.any { it == null }) null else lengths.sumOf { it ?: 0L }),
                style = SoundQ.typography.caption, color = SoundQ.colors.muted)
        }
    }
}

@Composable private fun EditionRow(facts: String, open: () -> Unit) {
    val large = LocalDensity.current.fontScale >= 1.3f
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).mediaRowBottomRule().semantics(mergeDescendants = true) { contentDescription = DiscoverCopy.edition(facts) }
        .clickable(role = Role.Button, onClick = open), verticalAlignment = Alignment.CenterVertically) {
        Text(DiscoverCopy.EDITION, if (large) Modifier.padding(start = 20.dp, end = 4.dp) else Modifier.width(SoundQ.sizes.mediaRow).padding(start = 12.dp),
            style = SoundQ.typography.caption, color = SoundQ.colors.muted)
        Text(facts, Modifier.weight(1f).padding(horizontal = 8.dp, vertical = 8.dp), style = SoundQ.typography.body, color = SoundQ.colors.text)
        Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) { SoundQIcon(SoundQIcon.Down, null, tint = SoundQ.colors.text) }
    }
}

/** Number, title, length, Add and More on the song grid, in the edition's own order. */
@Composable private fun TrackRow(track: ReleaseTrack, song: MusicSong?, host: MusicRowHost, onScreen: () -> Boolean) {
    val row = song?.let { host.actions.row(it) }
    val place = remember(track, host) { SongPlace(host.current, onScreen) }
    val live = host.actions.surface != null
    val large = LocalDensity.current.fontScale >= 1.3f
    val length = (row?.lengthMs ?: track.durationMs)
    val note = if (song == null) DiscoverCopy.NOT_ADDABLE else row?.note
    Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min).heightIn(min = 56.dp).background(mediaRowBackground(row?.playing == true)).mediaRowBottomRule()
        .testTag("track-row"), verticalAlignment = Alignment.CenterVertically) {
        Row(Modifier.weight(1f).fillMaxHeight().semantics(mergeDescendants = true) {
            contentDescription = spoken(DiscoverCopy.trackSpoken(track.number, track.title, length),
                if (song == null) DiscoverCopy.notAddable(track.title) else note)
        }.then(if (song == null) Modifier else Modifier.clickable(enabled = live && row?.preparing != true, role = Role.Button, onClickLabel = DiscoverCopy.PLAY_SONG) {
            host.actions.tap(song, place)
        }), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.widthIn(min = SoundQ.sizes.mediaRow), contentAlignment = Alignment.Center) {
                Text(track.number, style = SoundQ.typography.mono, color = SoundQ.colors.muted, maxLines = 1)
            }
            Column(Modifier.weight(1f).padding(horizontal = 8.dp, vertical = 8.dp)) {
                Text(track.title, style = SoundQ.typography.title, color = if (row?.playing == true) SoundQ.colors.primary else SoundQ.colors.text, maxLines = 2, overflow = TextOverflow.Ellipsis)
                val lower = joined(length?.takeIf { large }?.let(::formatSongTime), note)
                if (lower.isNotEmpty()) Text(lower, style = SoundQ.typography.caption, color = SoundQ.colors.muted)
            }
            if (!large && length != null) Text(formatSongTime(length), Modifier.padding(end = 8.dp), style = SoundQ.typography.mono, color = SoundQ.colors.text)
        }
        if (song != null && row != null) SoundQMediaRowActions(track.title, row.actions(song, host, place, live), { host.actions.openMenu(song, place) },
            live, Modifier.width(48.dp).fillMaxHeight())
    }
}

@Composable private fun EditionSheet(page: ReleasePage, close: () -> Unit, choose: (ReleaseMbid) -> Unit) {
    val labels = remember(page) { editionLabels(page.editions) }
    SoundQSheet(DiscoverCopy.EDITION, close, presentation = SoundQSheetPresentation.Actions, header = { dismiss ->
        Column { SoundQWorkspaceTitle(DiscoverCopy.EDITION, dismiss, DiscoverCopy.CLOSE, SoundQ.typography.pageTitle) }
    }) {
        Column(Modifier.selectableGroup()) {
            page.editions.forEach { edition ->
                val (first, second) = labels.getValue(edition.id)
                val selected = edition.id == page.edition.id
                Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).mediaRowBottomRule()
                    .selectable(selected, role = Role.RadioButton) { choose(edition.id) }
                    .semantics(mergeDescendants = true) { contentDescription = spoken(*first.split(" · ").toTypedArray(), *second.split(" · ").toTypedArray()) },
                    verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.width(SoundQ.sizes.mediaRow), contentAlignment = Alignment.Center) {
                        if (selected) SoundQIcon(SoundQIcon.Check, null, tint = SoundQ.colors.primary)
                    }
                    Column(Modifier.weight(1f).padding(horizontal = 8.dp, vertical = 8.dp)) {
                        Text(first.ifEmpty { second }, style = if (selected) SoundQ.typography.title else SoundQ.typography.body, color = SoundQ.colors.text)
                        if (first.isNotEmpty() && second.isNotEmpty()) Text(second, style = SoundQ.typography.caption, color = SoundQ.colors.muted)
                    }
                }
            }
        }
        if (page.truncated) MusicNotice(DiscoverCopy.EDITIONS_CUT)
        Spacer(Modifier.navigationBarsPadding())
    }
}
