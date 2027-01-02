package com.soundq.android.product.discovery

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*

import androidx.compose.material3.Text
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag

import androidx.compose.ui.text.input.*
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.ui.semantics.*
import com.soundq.android.data.discovery.*
import com.soundq.android.data.imports.rowImport
import com.soundq.android.product.ProductViewModel
import com.soundq.android.product.MainPageHeader
import com.soundq.designsystem.*
import kotlinx.coroutines.delay

private fun LazyListScope.discoverHeader(compact:Boolean=false, content:@Composable ()->Unit) {
    item {
        val padding = if (compact) SoundQ.spacing.small / 2 else SoundQ.spacing.small
        Column(Modifier.fillMaxWidth().padding(horizontal=SoundQ.spacing.gutter,vertical=padding)) {content()}
    }
}
private fun withImport(fact:String,importing:SoundQRowImport)=importing.label?.let {"$fact · $it"} ?: fact
private fun duration(ms:Long):String=if(ms<=0)"Duration unavailable" else formatSongTime(ms)
// The indexed path issues one local rank read, not the legacy provider batch.
internal const val CATALOG_TYPING_PAUSE_MS = 50L
internal const val NEWER_TYPING_PAUSE_MS = 1_000L

@Composable internal fun DiscoverScreen(model:ProductViewModel,view:DiscoveryView?,intake:com.soundq.android.data.imports.ImportView?,onImports:()->Unit,onAccount:()->Unit,onAcquisition:()->Unit,onTaste:()->Unit,radarArtworkRoot:RadarArtworkRoute,radarVisible:()->Boolean,
    saved:DiscoverPlace,addToPlaylist:(com.soundq.android.data.Track,()->Boolean)->Unit={_,_->}) {
    val repository=model.graph.discovery
    // Entered before anything is drawn, so no frame shows where another account was. Doing it twice changes nothing.
    val place=remember(saved,view) {saved.also {if(view!=null)it.enter(model,view)}}
    DisposableEffect(place,view) {onDispose {place.rest()}}
    DisposableEffect(view,intake){onDispose {view?.let(repository::close);intake?.let(model.graph.imports::close)}}
    val state by repository.state.collectAsStateWithLifecycle()
    val radar by repository.radar.collectAsStateWithLifecycle()
    val visibleRadarPage=radar.page?.takeIf {view?.let(repository::current)==true}
    val imports by model.imports.collectAsStateWithLifecycle()
    val importRows by model.graph.imports.rows.collectAsStateWithLifecycle()
    val importJobs by model.graph.imports.jobs.collectAsStateWithLifecycle()
    var editor by com.soundq.android.product.rememberDraftEditor(view,state.draft.text) {repository.state.value.draft.text}
    val focus=LocalFocusManager.current
    val queryFocus=remember {FocusRequester()}
    var options by remember(view) {mutableStateOf(false)}
    var queryFocused by remember(view) {mutableStateOf(false)}
    var radarCollection by place::newReleases
    val advertised by model.graph.api.podcastsConfigured.collectAsStateWithLifecycle()
    var podcastEnabled by remember(view, advertised) { mutableStateOf(advertised) }
    var podcastsOnly by place::podcastsOnly
    var keyboardWasVisible by remember(view) {mutableStateOf(false)}
    val keyboardVisible=WindowInsets.ime.getBottom(LocalDensity.current)>0
    LaunchedEffect(view,keyboardVisible,queryFocused) {
        if(queryFocused&&keyboardWasVisible&&!keyboardVisible)focus.clearFocus()
        keyboardWasVisible=keyboardVisible
    }
    val showRadarCollection=radarCollection&&state.draft.text.isBlank()
    var entityDetails by remember(view) {mutableStateOf<DiscoveryEntity?>(null)}
    var catalogDetails by remember(view) {mutableStateOf<DiscoveryDetails?>(null)}
    var selection by remember(view) { mutableStateOf<CatalogSelection?>(null) }
    val indexRows = if (view != null) rememberCatalogRows(model, view.scope) else null
    // Keep the same accepted query and native list state while details are open.
    val pageIdentity=state.results?.identity
    val searchList=remember(view,pageIdentity,state.resultType) {place.results(pageIdentity,state.resultType)}
    val searchScroll=searchList.state
    // Artist and release pages over the same accepted search.
    var musicPage by place::entry
    val landingList=remember(view,radar.page) {place.list("landing" to radar.page)}
    val radarScroll=landingList.state
    val fullRadarScroll=remember(view,radar.page) {place.list("new" to radar.page,::radarFullListState)}.state
    val podcastScroll=remember(view,state.draft) {place.list("podcasts" to state.draft)}.state
    val scroll=if(podcastsOnly)podcastScroll else if(showRadarCollection)fullRadarScroll else if(state.draft.text.isBlank())radarScroll else searchScroll
    // A normal route visit, not query edits or playback ticks, asks the server's daily policy.
    // The observer retires synchronously through STOP/RESUME even without recomposition.
    val radarLifecycle=LocalLifecycleOwner.current
    val radarShown=radarVisible()
    val rows=rememberDiscoveryRowActions(model,view,radarArtworkRoot,radarShown&&catalogDetails==null&&musicPage==null)
    rows.notesOnRows=state.musicFirst
    val songs=if(view!=null)rememberMusicSongActions(model,view.scope,view,radarArtworkRoot,radarShown&&catalogDetails==null&&musicPage==null&&selection==null,place.sheet) else null
    songs?.olderState={target->(target.key as? RadarSong)?.let {rows.importing(it,rowImport(importRows[recordingImportRow(it.recording)],importJobs))} ?: SoundQRowImport.Idle}
    /** Everything a tap may have left pending belongs to the page being left. */
    fun renewRows() {rows.renew();songs?.clear()}
    val rowSurface=rows.surface
    var radarActive by remember(view,radarLifecycle) {mutableStateOf(false)}
    var radarSurfaceVisit by remember(view,radarLifecycle) {mutableStateOf<RadarArtworkRoute?>(null)}
    fun renewRadarArtwork() {
        // Retire before layout/coverage changes, not when the retained lazy slots are disposed.
        radarSurfaceVisit?.let {old->old.retire();radarSurfaceVisit=RadarArtworkRoute()}
    }
    fun changeRadarCollection(full:Boolean) {
        if(radarCollection==full)return
        renewRows()
        renewRadarArtwork()
        radarCollection=full
    }
    LaunchedEffect(view,state.draft.text) {if(state.draft.text.isNotBlank())changeRadarCollection(false)}
    val radarInvalidation by repository.radarInvalidation.collectAsStateWithLifecycle()
    DisposableEffect(view,radarLifecycle,catalogDetails,radarShown) {
        var landing:RadarLanding?=null
        var active=false
        fun sync() {
            active=radarShown&&catalogDetails==null&&radarLifecycle.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)
            if(active&&landing==null) {
                landing=view?.let {repository.showRadar(it){active&&radarVisible()&&radarLifecycle.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)}}
                radarSurfaceVisit=if(landing!=null)RadarArtworkRoute()else null
                if(landing!=null)view?.let {model.loadReleaseRadar(it,automatic=true)}
            } else if(!active) {
                radarSurfaceVisit?.retire();radarSurfaceVisit=null
                landing?.let(repository::hideRadar);landing=null
            }
            radarActive=active
        }
        val observer=LifecycleEventObserver {_,_->sync()}
        radarLifecycle.lifecycle.addObserver(observer);sync()
        onDispose {radarSurfaceVisit?.retire();radarSurfaceVisit=null;active=false;landing?.let(repository::hideRadar);radarActive=false;radarLifecycle.lifecycle.removeObserver(observer)}
    }
    // Retry invalidated reads only at eligible transitions, never on playback ticks.
    // The revision also witnesses repeated invalidations if Loading is conflated away.
    LaunchedEffect(view,radarInvalidation,radar.stale,radar.phase,state.draft.text.isBlank(),radarActive,radarShown,catalogDetails) {
        if(radarActive&&radarShown&&catalogDetails==null&&state.draft.text.isBlank()) {
            if(radar.stale&&radar.phase==RadarPhase.Ready)view?.let {model.loadReleaseRadar(it)}
            // Cancellation can retire the first GET without replacing this live landing.
            if(radar.page==null&&radar.phase==RadarPhase.Idle)view?.let {model.loadReleaseRadar(it,automatic=true)}
        }
    }
    fun search() {
        val route=view ?: return
        renewRows()
        // Capture and claim before IME/focus can deliver a composition-ending callback.
        val submitted=editor.text
        if(repository.state.value.draft.text!=submitted)repository.edit(route,submitted)
        val draft=repository.state.value.draft
        model.searchSources(route,draft,retry=true)
        editor=editor.copy(composition=null)
        focus.clearFocus()
    }
    // IMEs can retain a composing word indefinitely. Debounce text, not composition;
    // composition-only updates neither restart the timer nor issue another read.
    if (!podcastsOnly) {
        LaunchedEffect(view,state.draft) {
            val route=view ?: return@LaunchedEffect
            val draft=state.draft
            if(draft.text.isNotBlank()&&state.phase==DiscoveryPhase.Idle) {
                delay(when {
                    !state.catalogFirst || state.musicFirst -> PROVIDER_TYPING_PAUSE_MS
                    draft.text.length == 1 -> 150L
                    else -> CATALOG_TYPING_PAUSE_MS
                })
                val latest=repository.state.value
                if(latest.draft===draft&&latest.phase==DiscoveryPhase.Idle)model.searchSources(route,draft)
            }
        }
    }
    // A loose match asks MusicBrainz once, after the listener has clearly stopped typing.
    LaunchedEffect(view,state.draft,state.resultType,state.asksNewer) {
        if(view==null||!state.asksNewer||podcastsOnly)return@LaunchedEffect
        delay(NEWER_TYPING_PAUSE_MS-state.draft.editedAt.elapsedNow().inWholeMilliseconds)
        repository.state.value.takeIf {it.draft===state.draft&&it.asksNewer}?.let {model.catalogSearch(repository.newerMusic(view,it,asked=false))}
    }
    val arrived=state.music?.let {it.newerFrom?.let {from->it.results.size-from}} ?: 0
    LaunchedEffect(songs,pageIdentity,state.newer) {if(state.newer==NewerMusic.Found&&arrived>0)songs?.announce?.invoke(DiscoverCopy.arrived(arrived))}
    LaunchedEffect(view) {if(view!=null&&place.takeUploads())model.catalogSearch(repository.openUploads(view))}
    searchList.Settle(loaded=state.music!=null||state.results!=null,more=state.music?.next!=null||state.searchActive)
    val editingSearch = queryFocused && keyboardVisible && !showRadarCollection
    val personal = if (view != null && radarShown && radarActive &&
        !showRadarCollection && !podcastsOnly && catalogDetails == null && entityDetails == null) {
        rememberPersonalShelves(model, view, state.draft, radarArtworkRoot) {
            radarVisible() && !radarCollection && !podcastsOnly && entityDetails == null && catalogDetails == null
        }
    } else null
    // The shelves are read again on every visit.
    if(state.draft.text.isBlank())landingList.Settle(loaded=(personal==null||personal.result!=null||personal.failed)&&radar.phase!=RadarPhase.Loading)
    val page = musicPage
    if (view != null && page != null) {
        LaunchedEffect(page, state.draft) { if (page.draft !== repository.state.value.draft && musicPage === page) musicPage = null }
        MusicPages(model, view.scope, page, radarArtworkRoot, onImports, addToPlaylist, { if (musicPage === page) musicPage = null },
            older = { if (musicPage === page) { musicPage = null; repository.missingMusic(view); page.older() } }) {
                musicPage === page && page.draft === repository.state.value.draft && repository.current(view) && radarVisible()
            }
        return
    }
    val picked = selection
    if (view != null && picked != null) {
        fun dismiss() { if (selection === picked) selection = null }
        LaunchedEffect(picked, state.draft, radar.releases, personal) { if (!picked.current()) dismiss() }
        if (picked.entry.kind == DiscoveryResultType.Song) {
            key(picked, radarArtworkRoot) {
                val target = remember(picked, radarArtworkRoot) {
                    CatalogSelection(picked.entry, false) {
                        selection === picked && picked.current() && radarArtworkRoot.current() && radarVisible()
                    }
                }
                if (radarShown) CatalogSourcesSheet(model, view.scope, target, ::dismiss)
            }
        } else {
            key(picked) { CatalogFolder(model, view, picked, intake, radarArtworkRoot, radarVisible, onImports, ::dismiss) }
            return
        }
    }
    val openedCatalog=catalogDetails
    if(view!=null&&openedCatalog!=null) {
        fun exit() {if(catalogDetails===openedCatalog)catalogDetails=null}
        LaunchedEffect(openedCatalog,state,view) {if(!openedCatalog.valid())exit()}
        if(openedCatalog.entity.legacyDetails) {
            val actions=remember(view,openedCatalog) {model.catalogActions()}
            DisposableEffect(actions,openedCatalog) {
                if(!actions.discover(openedCatalog))exit()
                onDispose {actions.close()}
            }
            val catalog by model.graph.catalog.state.collectAsStateWithLifecycle()
            com.soundq.android.product.catalog.CatalogScreen(catalog,actions,::exit) {model.graph.catalog.state.value.draft}
        } else {
            DiscoverEntityPage(model,view,openedCatalog,intake,::exit,onImports,radarArtworkRoot) {
                radarVisible()&&catalogDetails===openedCatalog
            }
        }
        return
    }
    // The slot binds the exact root and layout captures, not a predicate that looks up their successors.
    val radarSurfaceOwner=if(radarActive&&radarShown&&state.draft.text.isBlank()) {
        radarSurfaceVisit?.let {visit->
            remember(view,visibleRadarPage,state.draft,showRadarCollection,visit,radarArtworkRoot) {
                RadarArtworkRoute(visit,radarArtworkRoot)
            }
        }
    } else null
    @Composable fun result(entry: CatalogEntry, page: CatalogPage) {
        if (indexRows == null || view == null) return
        val check = remember(view, entry, rowSurface) { repository.indexedGuard(view, entry) }
        val current = { check() && rowSurface?.current() == true && selection == null && radarVisible() }
        val open = {
            if (current()) {
                indexRows.clear(); renewRows(); focus.clearFocus()
                val older = { selection = CatalogSelection(entry, page.offersEnabled, check) }
                // New releases lead straight to the release. Search results here come from a server without its page.
                if (state.draft.text.isBlank() && entry.kind != DiscoveryResultType.Song && repository.musicAvailable)
                    musicPage = MusicPageEntry(repository.state.value.draft, listOf(requireNotNull(entry.destination())), older)
                else older()
            }
        }
        if (songs != null && state.draft.text.isBlank() && entry.kind == DiscoveryResultType.Album)
            ReleaseRow(entry.title, entry.artist, entry.releaseType, entry.releaseDate, entry.covers(), MusicRowHost(model.graph.mediaClient, songs, songs.surface, onImports, current)) { open() }
        else CatalogRow(entry, indexRows, current, open, open.takeIf { entry.kind == DiscoveryResultType.Song })
    }
    val podcastQuery = (state.musicFirst || !state.uploadsOnly) && state.draft.source == null && !showRadarCollection
    val recordingOwner by model.graph.api.recordingsAvailable.collectAsStateWithLifecycle()
    val draft = state.draft
    val query = draft.text.trim()
    val canFind = !state.musicFirst && podcastQuery && !podcastsOnly && query.isNotEmpty() && query.codePointCount(0, query.length) <= 160 &&
        state.results?.indexed == null && recordingOwner?.let(model.graph.session::discoveryCurrent) == true
    var finding by remember(view, draft, canFind) { mutableStateOf(false) }
    if (view != null && finding) {
        key(view, draft) {
            RecordingSearch(model, view, query, radarArtworkRoot.takeIf { radarShown }, {
                finding && radarVisible() && radarArtworkRoot.current() && repository.current(view) &&
                    repository.state.value.draft === draft &&
                    model.graph.api.recordingsAvailable.value?.let(model.graph.session::discoveryCurrent) == true
            }) { finding = false }
        }
        return
    }
    val podcasts = if (view != null && podcastEnabled && podcastQuery) {
        remember(view, state.draft) { PodcastResults(view, state.draft) }
    } else null
    val visit = if (podcasts != null && radarShown && selection == null && entityDetails == null &&
        (podcastsOnly || !state.musicFirst && state.resultType == DiscoveryResultType.All || state.draft.text.isBlank())) {
        rememberPodcastRead(model, podcasts, radarArtworkRoot, {
            radarVisible() && selection == null && entityDetails == null && !radarCollection
        }) { podcastEnabled = it }
    } else null
    fun filterPodcasts(only: Boolean) {
        if (podcastsOnly == only) return
        indexRows?.clear(); renewRows(); focus.clearFocus()
        podcastsOnly = only
    }
    LaunchedEffect(podcastQuery, podcastEnabled) {
        if (!podcastQuery || !podcastEnabled) filterPodcasts(false)
    }
    fun openUploads() {
        val route = view ?: return
        filterPodcasts(false)
        indexRows?.clear(); renewRows(); focus.clearFocus()
        model.catalogSearch(repository.openUploads(route))
    }
    val musicHost = if (view != null && songs != null) {
        val surface = songs.surface
        remember(view, songs, surface) { MusicRowHost(model.graph.mediaClient, songs, surface, onImports) { surface?.current() == true && repository.current(view) } }
    } else null
    val musicQuery = state.musicFirst && state.draft.text.isNotBlank() && !podcastsOnly && !showRadarCollection
    val moreMusic = { if (view != null) model.catalogSearch(repository.moreMusic(view, repository.state.value)) }
    LoadOnApproach(searchScroll, state.music, musicQuery && state.music?.next != null && !state.searchActive && state.error == null, moreMusic)
    fun back() {indexRows?.clear();renewRows();view?.let(repository::back)}
    BackHandler(state.canBack&&entityDetails==null) {back()}
    BackHandler(showRadarCollection) {changeRadarCollection(false)}
    BackHandler(podcastsOnly) {filterPodcasts(false)}
    BackHandler(queryFocused&&entityDetails==null) {focus.clearFocus()}
    Column(Modifier.fillMaxSize()) {
        // The editor replaces the page title while typing. Leave playback, filters
        // and navigation mounted; dismissing the IME returns the page actions.
        if (!editingSearch) MainPageHeader(if(showRadarCollection)"New releases" else if (state.uploadsOnly && !state.musicFirst) "Other uploads" else DiscoverCopy.TITLE,navigation=if(showRadarCollection) ({
            SoundQIconButton(SoundQIcon.Back,"Back to Discover",{changeRadarCollection(false)},Modifier.heightIn(min=56.dp),outlined=false)
        }) else if (podcastsOnly) ({
            SoundQIconButton(SoundQIcon.Back,"Back to Discover",{filterPodcasts(false)},Modifier.heightIn(min=56.dp),outlined=false)
        }) else if(state.canBack) ({
            SoundQIconButton(SoundQIcon.Back,"Back to previous search",{back()},Modifier.heightIn(min=56.dp),outlined=false)
        }) else null) {
            SoundQIconButton(SoundQIcon.Download,DiscoverCopy.IMPORTS,onImports,Modifier.heightIn(min=56.dp),outlined=false)
            Box {
                SoundQIconButton(SoundQIcon.More,DiscoverCopy.MORE_DISCOVER,{options=true},Modifier.heightIn(min=56.dp),outlined=false)
                DropdownMenu(options,{options=false}) {
                    DropdownMenuItem(text={Text("Server tools",style=SoundQ.typography.body)},leadingIcon={SoundQIcon(SoundQIcon.List,null)},onClick={options=false;onAcquisition()})
                    DropdownMenuItem(text={Text("Settings",style=SoundQ.typography.body)},leadingIcon={SoundQIcon(SoundQIcon.Settings,null)},onClick={options=false;onAccount()})
                }
            }
        }
        val starting=rememberSearchStarting(view,state)
        val mixedPodcasts=podcastEnabled&&!repository.musicAvailable
        if(!showRadarCollection) {
        SoundQSearchStrip(editor,{next->val changed=next.text!=editor.text;editor=next;if(changed){indexRows?.clear();renewRows();view?.let {repository.edit(it,next.text)}}},
            when { podcastsOnly -> "Search podcasts"; mixedPodcasts -> "Search music and podcasts"; else -> DiscoverCopy.SEARCH_FIELD },
            when { podcastsOnly -> "Podcast search query"; mixedPodcasts -> "Music and podcast search query"; else -> DiscoverCopy.SEARCH_FIELD },
            DiscoverCopy.SEARCH_FIELD,DiscoverCopy.CLEAR_SEARCH,onSubmit=null,
            onClear={indexRows?.clear();renewRows();editor=TextFieldValue("");view?.let {repository.edit(it,"")};queryFocus.requestFocus()},
            editorModifier=Modifier.focusRequester(queryFocus).onFocusChanged {queryFocused=it.hasFocus},
            clearEnabled=view!=null&&editor.text.isNotEmpty(), compact=editingSearch)
        val uploadsTab = state.musicFirst && state.draft.text.isNotBlank()
        if ((podcastQuery || uploadsTab && !showRadarCollection) && (podcastEnabled || starting || uploadsTab || state.phase != DiscoveryPhase.Idle)) {
            val music = if (state.draft.text.isBlank()) listOf("All") else DiscoveryResultType.entries.map {it.tabLabel} +
                if (uploadsTab) listOf(DiscoverCopy.UPLOADS) else emptyList()
            val labels = if (podcastEnabled && podcastQuery) music + DiscoverCopy.PODCASTS else music
            val selected = if (podcastsOnly && podcastEnabled) music.size else if (music.size == 1) 0
                else if (uploadsTab && state.uploadsOnly) DiscoveryResultType.entries.size else state.resultType.ordinal
            SoundQTabs(labels, selected, Modifier.fillMaxWidth(), SoundQTabsTreatment.MainPageCells) { index ->
                filterPodcasts(index == music.size)
                if (uploadsTab && index == DiscoveryResultType.entries.size) openUploads()
                else if (index < music.size && music.size > 1 && view != null) {
                    val type = DiscoveryResultType.entries[index]
                    if (repository.state.value.let { it.resultType != type || it.musicFirst && it.uploadsOnly }) {
                        indexRows?.clear(); renewRows(); model.selectDiscoveryType(view, type); focus.clearFocus()
                    }
                }
            }
        }
        }
        // Composed once per frame. Reading the live state in the list would let results move its top row before arrivals sees them.
        val shown=state
        val arrivals=rememberSearchArrivals(view,shown,searchScroll)
        val loading=rememberSearchLoading(shown,starting)
        val podcastRows = podcasts?.takeIf { visit != null && podcastEnabled }
        val allowFileAccess = if (podcastRows != null) rememberEpisodeFileAccess(model) else null
        val showFirst = podcastRows?.page?.let { it.showMatch || it.period != null } == true
        fun LazyListScope.episodes() {
            if (podcastRows != null && visit != null && allowFileAccess != null) episodeSection(model, podcastRows, visit, podcastsOnly, allowFileAccess) {
                filterPodcasts(true)
            }
        }
        LazyColumn(Modifier.fillMaxWidth().weight(1f).testTag("discover-list"),state=scroll) {
        if (podcastsOnly && podcastRows != null) { episodes(); return@LazyColumn }
        if (musicQuery && musicHost != null && view != null) {
            if (shown.uploadsOnly) uploadSearch(shown, starting, { provider ->
                if (provider == null) search() else { focus.clearFocus(); model.catalogSearch(repository.retryUploads(view, shown, provider)) }
            }) { UploadResult(model, view, intake, rows, it, onImports) }
            else musicSearch(shown, starting, MusicSearchActions({ row ->
                val check = repository.indexedGuard(view, row)
                if (check() && radarVisible()) {
                    renewRows(); focus.clearFocus()
                    musicPage = MusicPageEntry(repository.state.value.draft, listOf(requireNotNull(row.destination())))
                }
            }, ::openUploads, if (podcastEnabled) ({ filterPodcasts(true) }) else null, { search() }, moreMusic,
                { model.catalogSearch(repository.newerMusic(view, repository.state.value, asked = true)) }), { row ->
                val check = remember(view, row, rowSurface) { repository.indexedGuard(view, row) }
                if (row.copy != null && indexRows != null) {
                    // A published catalog streams its own full songs, and keeps its own Sources and Keep.
                    val current = { check() && rowSurface?.current() == true && selection == null && radarVisible() }
                    CatalogRow(row, indexRows, current, null, { if (current()) { indexRows.clear(); renewRows(); focus.clearFocus(); selection = CatalogSelection(row, false, check) } },
                        artwork = { musicHost.Cover(row.covers()) })
                } else MusicSongRow(remember(row) { row.song() }, musicHost, remember(row, check) { SongPlace(check) { searchScroll.shows(row.key) } })
            }, musicHost)
            indexRows?.error?.let { message -> item { CatalogNotice(message) } }
            return@LazyColumn
        }
        if (canFind && view != null) item(key = "find-recordings") {
            SoundQListActionRow("Find recordings", {
                if (repository.current(view) && repository.state.value.draft === draft && radarVisible() &&
                    radarArtworkRoot.current() && selection == null && entityDetails == null) {
                    indexRows?.clear(); renewRows(); focus.clearFocus(); finding = true
                }
            })
        }
        if (showFirst) episodes()
        if(shown.invalidQuery)discoverHeader {SoundQFeedback(if (shown.catalogFirst) "Enter up to 160 characters." else "Enter a query up to 512 UTF-8 bytes.",FeedbackKind.Error)}
        indexRows?.error?.let { message -> item { CatalogNotice(message) } }
        val earlier = shown.catalog.filter { (type, status) ->
            (shown.resultType == DiscoveryResultType.All || type == shown.resultType) &&
                status is DiscoveryCatalogStatus.Ready && status.stale
        }.keys
        if (earlier.isNotEmpty()) discoverHeader(compact=editingSearch) {
            val family = earlier.singleOrNull()?.label?.lowercase()
            Text(if (family == null) "Showing earlier results" else "Showing earlier $family results",
                style = SoundQ.typography.caption, color = SoundQ.colors.muted)
        }
        if(!showRadarCollection&&queryFocused&&editor.text.isBlank()&&shown.recent.isNotEmpty()) {
            item {SoundQSectionHeading("Recent searches",trailing={
                SoundQIconButton(SoundQIcon.Close,"Clear search history",{view?.let(repository::clearRecent)},outlined=false,container=SoundQ.colors.surface)
            })}
            items(shown.recent,key={"recent:$it"}) {query->SoundQTextRow(query,{
                view?.let {route->repository.recent(route,query)?.let {draft->renewRows();editor=TextFieldValue(draft.text);model.searchSources(route,draft);focus.clearFocus()}}
            })}
        }

        if(shown.draft.text.isBlank()) {
            if (personal != null && indexRows != null && view != null) {
                personalShelves(personal, indexRows, active = { selection == null && radarVisible() }, settings = onTaste,
                    sources = { song, valid ->
                        indexRows.clear(); renewRows(); focus.clearFocus()
                        selection = CatalogSelection(song, false, valid)
                    }, find = { song ->
                        indexRows.clear()
                        val query = listOf(song.artist, song.title, song.version).filter(String::isNotBlank).joinToString(" ")
                        editor = TextFieldValue(query)
                        search()
                    }) { song, key, current ->
                        // Only its album names a cover here. The reference finds the song while MusicBrainz is busy.
                        if (musicHost != null) MusicSongRow(remember(song) { song.song(song.group) }, musicHost, SongPlace(current) { scroll.shows(key) })
                    }
            }
            if(!showRadarCollection)item {
                val openAll={changeRadarCollection(true);focus.clearFocus()}
                val canBrowse = visibleRadarPage != null || !radar.releases?.results.isNullOrEmpty()
                SoundQSectionHeading("New releases", onClick = openAll.takeIf { canBrowse && !radar.stale && radar.phase == RadarPhase.Ready })
            }
            when(radar.phase) {
                RadarPhase.Held->discoverHeader {Text("Search music",style=SoundQ.typography.body)}
                RadarPhase.Loading->if (radar.releases == null) items(3) { SoundQMediaRowSkeleton() }
                RadarPhase.Failed->discoverHeader {SoundQFeedback("New releases unavailable",FeedbackKind.Error,action="Try again",onAction={view?.let {model.loadReleaseRadar(it,true)}})}
                else->Unit
            }
            if(radar.stale)discoverHeader {SoundQFeedback("Releases need refreshing",FeedbackKind.Notice,action="Refresh",onAction={view?.let {model.loadReleaseRadar(it,true)}})}
            radar.releases?.takeIf { view?.let(repository::current) == true }?.let { page ->
                if (page.results.isEmpty() && radar.phase == RadarPhase.Ready) item { CatalogNotice("No new albums") }
                items(if (showRadarCollection) page.results else page.results.take(5), key = { it.key }) { result(it, page) }
                if (!showRadarCollection && page.results.isNotEmpty()) item {
                    SoundQListActionRow("View all", { changeRadarCollection(true); focus.clearFocus() },
                        enabled = radar.phase == RadarPhase.Ready, description = "View all New releases")
                } else if (showRadarCollection && page.next != null && view != null) item {
                    SoundQListActionRow(if (radar.error == null) "More releases" else "Retry more releases",
                        { model.loadReleases(repository.moreReleases(view, page)) },
                        enabled = radar.phase != RadarPhase.Loading)
                }
            }
            visibleRadarPage?.let {page->
                val draft=shown.draft
                if (page.previousList) discoverHeader {
                    SoundQFeedback("Showing the previous release list", FeedbackKind.Notice,
                        "Last updated ${page.generatedAt.toString().substringBefore('T')} UTC")
                } else if(page.coverage.providerStatus in setOf("unavailable","timeout"))discoverHeader {SoundQFeedback("Could not update new releases",FeedbackKind.Error)}
                if(page.songs.isEmpty()&&radar.phase==RadarPhase.Ready)discoverHeader {SoundQFeedback(radarEmptyMessage(page.coverage),FeedbackKind.Empty)}
                items(page.songs.take(if(showRadarCollection)20 else 5),key={"radar:${it.recording.value}"}) {song->
                    val enabled=view!=null&&rowSurface!=null&&!radar.stale&&radar.phase==RadarPhase.Ready
                    val target=remember(song) {song.song()}
                    val place=SongPlace({rowSurface?.current()==true&&radarSurfaceOwner?.current()==true&&view!=null&&
                        repository.radarCurrent(view,page,song,draft,preview=true)}) {scroll.shows("radar:${song.recording.value}")}
                    if(songs!=null&&musicHost!=null) {
                        val row=songs.row(target)
                        SoundQMediaRow(song.title,song.artist,row.playing,onActivate={songs.tap(target,place)},onMore={songs.openMenu(target,place)},
                            artwork={if(view!=null&&radarSurfaceOwner!=null)RadarArtwork(model.graph.mediaClient,repository,view,page,song,draft,radarSurfaceOwner,fullList=fullRadarScroll.takeIf {showRadarCollection})},
                            supporting=joined("First released · ${song.firstRelease.raw}",row.note),enabled=enabled,supportingMaxLines=if(row.note==null)1 else 2,
                            activateLabel=DiscoverCopy.PLAY_SONG,preview=row.actions(target,musicHost,place,enabled&&!imports.pending&&!rows.adding))
                    }
                }
                if(!showRadarCollection&&page.songs.isNotEmpty())item {
                    SoundQListActionRow("View all",{changeRadarCollection(true);focus.clearFocus()},enabled=view!=null&&!radar.stale&&radar.phase==RadarPhase.Ready,description="View all New releases")
                }
            }
            if (personal?.result?.status == PicksStatus.NoProfile) item {
                SoundQListActionRow("Import preferences", {
                    if (personal.visit.current() && radarVisible() && selection == null) onTaste()
                })
            }
        }
        shown.results?.let {results->
            items(shown.items,key={it.key}) {item->Box(arrivals.modifier(item.key)) {when(item) {
                is DiscoveryResultRow.Source -> {
                    val row=item.row
                    val batch=item.batch
                    val exact=view?.let {repository.sourceRowGuard(it,batch,row)}
                    val previewExact=view?.let {repository.sourceRowGuard(it,batch,row,preview=true)}
                    val current={rowSurface?.current()==true&&exact?.invoke()==true}
                    val importing=rows.importing(row,rowImport(importRows[row.source.url],importJobs))
                    SoundQMediaRow(title=row.title,subtitle=row.artist.ifBlank {row.uploader},current=false,
                        onActivate={if(view!=null)rows.preview(view,row,row.title,row.artist.ifBlank {row.uploader},row.thumbnailUrl,
                            {rowSurface?.current()==true&&previewExact?.invoke()==true}) {row.previewSource}},onMore=null,
                        artwork={Box(Modifier.fillMaxSize()) {
                            DiscoveryArtwork(model.graph.mediaClient,row.thumbnailUrl,results.identity to view) {view?.let(repository::current)==true&&repository.state.value.results?.identity===results.identity}
                            DiscoveryProviderMark(row.provider,Modifier.align(Alignment.BottomEnd).padding(3.dp))
                        }},
                        supporting=withImport(duration(row.durationMs)+(if(row.downloadable)"" else " · Import unavailable"),importing),enabled=rowSurface!=null,
                        preview=SoundQMediaPreviewActions(rows.pending(row),rowSurface!=null&&intake!=null&&batch.selection!=null&&row.downloadable&&!imports.pending&&!rows.adding,importing,onImports) {
                            if(view!=null&&intake!=null)rows.addSource(view,intake,batch,row,current)
                        })
                }
                is DiscoveryResultRow.Entity -> {
                    val entity=item.entity
                    if (entity.indexed != null) {
                        result(entity.indexed, requireNotNull(results.indexed))
                        return@Box
                    }
                    val refine:()->Unit={view?.let {route->repository.refine(route,entity)?.let {model.searchSources(route,it)}}}
                    SoundQMediaRow(entity.title,entity.subtitle.ifBlank {entity.artist},false,onActivate={
                        if(entity.legacyDetails&&entity.title!=shown.draft.text.trim())refine()
                        else view?.let {route->repository.details(route,entity)?.let {details->
                            renewRows();focus.clearFocus();catalogDetails=details
                        }}
                    },onMore={entityDetails=entity},supporting=entity.type.label,enabled=view!=null&&(entity.legacyDetails||entity.catalogTarget!=null))
                }
            }}}
        }
        if (!showFirst) episodes()
        searchLoadingRows(loading,shown)
        shown.results?.let {results->
            if (shown.confirmedEmpty &&
                (podcastRows == null || !podcastRows.waiting && !podcastRows.failed && podcastRows.page?.partial == false &&
                    podcastRows.page?.episodes.isNullOrEmpty()))discoverHeader {
                val message=when(shown.resultType) {
                    DiscoveryResultType.All->"No matches"
                    DiscoveryResultType.Song->if (shown.catalogFirst) "No songs found" else "No song sources"
                    else->"No ${shown.resultType.label.lowercase()} matches"
                }
                SoundQFeedback(message,FeedbackKind.Empty)
            }
            val page = results.indexed
            if (page?.next != null && view != null) item {
                SoundQListActionRow(if (shown.error == null) "More results" else "Retry more results", {
                    focus.clearFocus(); model.catalogSearch(repository.moreIndexed(view, shown))
                }, enabled = !shown.searchActive)
            }
            val next=shown.catalog[shown.resultType] as? DiscoveryCatalogStatus.Ready
            if(view!=null&&next?.hasMore==true)item {
                SoundQListActionRow(if(next.continuationFailed)"Try again" else "More ${shown.resultType.tabLabel.lowercase()}",{
                    focus.clearFocus();model.continueDiscoveryCatalog(view,shown.draft,shown.resultType,next)
                },enabled=!shown.searchActive)
            }
            val showsSources=shown.resultType in setOf(DiscoveryResultType.All,DiscoveryResultType.Song)
            val failedSources=results.providers.filter {showsSources&&it.status!="ok"}
            if(!shown.pendingProviders&&shown.error==null)failedSources.forEach {provider->discoverHeader {
                val status=when(provider.status){"timeout"->"Taking too long";"disabled","unsupported"->"Unavailable";else->"Could not search"}
                Text("${provider.provider.label}: $status",style=SoundQ.typography.caption)
            }}
            if(!shown.searchActive&&shown.phase==DiscoveryPhase.Ready&&!shown.expired&&failedSources.isNotEmpty())discoverHeader {
                SoundQButton("Search again",{search()},variant=SoundQButtonVariant.Secondary)
            }
        }
        if (view != null && shown.catalogFirst && shown.phase in setOf(DiscoveryPhase.Ready, DiscoveryPhase.Failed) &&
            shown.draft.text.trim().toByteArray().size <= 512) item {
            SoundQListActionRow("Other uploads", {
                if (rowSurface?.current() == true && selection == null) {
                    indexRows?.clear(); renewRows(); focus.clearFocus(); model.catalogSearch(repository.otherUploads(view, shown))
                }
            })
        }
        shown.catalog.forEach { (type,status)->
            if(shown.resultType==DiscoveryResultType.All||shown.resultType==type) {
                if(status is DiscoveryCatalogStatus.Unavailable)discoverHeader {
                    val title = if (status.busy) "${type.label} search is busy" else "${type.tabLabel} unavailable"
                    SoundQFeedback(title, if (status.busy) FeedbackKind.Notice else FeedbackKind.Error,
                        action="Retry ${type.tabLabel.lowercase()}".takeIf {view!=null},
                        onAction={view?.let {model.retryDiscoveryCatalog(it,shown.draft,type,status)}})
                }
                if(status is DiscoveryCatalogStatus.Legacy&&status.partial)discoverHeader {
                    SoundQFeedback("${type.tabLabel} results may be incomplete",FeedbackKind.Notice,
                        action="Search again".takeUnless {shown.searchActive},onAction={search()})
                }
            }
        }
        shown.error?.takeUnless {shown.catalog[shown.resultType] is DiscoveryCatalogStatus.Unavailable}?.let {reason->discoverHeader {
            val title=when(shown.resultType) {
                DiscoveryResultType.Artist,DiscoveryResultType.Album->"${shown.resultType.tabLabel} unavailable"
                else->"Search unavailable"
            }
            SoundQFeedback(title,FeedbackKind.Error,reason.message,action="Search again".takeUnless {shown.searchActive},onAction={search()})
        }}
        if(shown.expired)discoverHeader {
            SoundQFeedback("Source choice expired",FeedbackKind.Notice,"Search again to import.",action="Search again".takeUnless {shown.searchActive},onAction={search()})
        }
        }
    }

    if (songs != null && musicHost != null) {
        songs.olderAdd = { target, place -> when (val song = target.key) {
            is RadarSong -> if (view != null && intake != null) rows.addRecording(view, intake, song, place.current)
            is CatalogEntry -> if (view != null) { repository.missingMusic(view); personal?.older(repository.personalInvalidation.value) }
        } }
        // New releases also come from older servers, which keep their own artist and album pages.
        fun openPage(older: DiscoveryEntity, page: () -> EntityDestination) {
            val route = view ?: return
            val open = { older.catalogTarget?.let { catalogDetails = DiscoveryDetails(route.scope, older, it) { repository.current(route) } }; Unit }
            renewRows(); focus.clearFocus()
            if (repository.musicAvailable) musicPage = MusicPageEntry(repository.state.value.draft, listOf(page()), open) else open()
        }
        MusicSongSheets(model, musicHost, { group, song ->
            openPage(DiscoveryEntity(DiscoveryResultType.Album, group.value, song.album.ifBlank { song.title }, "", song.artist)) {
                MusicRelease(group, song.album, song.artist, "", null, song.covers, emptyList())
            }
        }, { artist ->
            openPage(DiscoveryEntity(DiscoveryResultType.Artist, artist.id.value, artist.name, "")) { MusicArtist(artist.id, artist.name, "") }
        }, addToPlaylist)
    }
    entityDetails?.let {entity->SoundQSheet("${entity.type.label} details",{entityDetails=null}) {
        Text(entity.title,style=SoundQ.typography.title)
        if(entity.subtitle.isNotBlank())Text(entity.subtitle)
        if(entity.id.isNotBlank())Text("${if(entity.type==DiscoveryResultType.Album)"Release-group" else "Artist"} MusicBrainz ID: ${entity.id}",style=SoundQ.typography.mono)
        if(entity.legacyDetails&&entity.catalogTarget!=null)SoundQButton("Details",{view?.let {route->repository.details(route,entity)?.let {
            renewRows();focus.clearFocus();catalogDetails=it;entityDetails=null
        }}},variant=SoundQButtonVariant.Secondary)
        if(entity.title!=state.draft.text.trim())SoundQButton("Refine search",{view?.let {route->repository.refine(route,entity)?.let {draft->entityDetails=null;model.searchSources(route,draft)}}},variant=SoundQButtonVariant.Secondary)
    }}
}
