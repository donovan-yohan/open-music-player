package com.soundq.android.data.discovery

import com.soundq.android.data.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.time.Instant

/** The server this phone last saw answer Discover's music. Its own address, and nothing about the listener. */
private class MusicServer(private val file:java.io.File?,private val endpoint:String) {
    private var seen:Boolean?=null
    @Synchronized fun seen():Boolean=seen ?: (runCatching {file?.readText()}.getOrNull()==endpoint).also {seen=it}
    @Synchronized fun saw(music:Boolean) {
        if(seen==music)return
        seen=music
        // Losing this costs one question, never a wrong answer.
        runCatching {if(music)file?.writeText(endpoint) else file?.delete()}
    }
}

/** Owns source reads and disposable inspection capabilities, never an intake/player. */
class DiscoveryRepository(private val session:AccountSession,private val api:SoundQApi,historyDirectory:java.io.File?=null,private val now:()->Instant={Instant.now()},private val radarAdmitted:Boolean=false,private val unifiedSearch:Boolean=false,private val indexedSearch:Boolean=false,private val musicSearch:Boolean=false) {
    // Learned from Go's own 404 for this Discover visit, so an older server is asked only once.
    private var musicMissing=false
    private val musicServer=MusicServer(historyDirectory?.resolveSibling("discover-music-server.v1"),session.endpoint.identity)
    private val radarMutable=MutableStateFlow(RadarState(if(radarAdmitted)RadarPhase.Idle else RadarPhase.Held))
    val radar:StateFlow<RadarState> = radarMutable
    private val radarInvalidationMutable=MutableStateFlow(0L)
    val radarInvalidation:StateFlow<Long> = radarInvalidationMutable
    private val personalInvalidationMutable = MutableStateFlow(0L)
    internal val personalInvalidation: StateFlow<Long> = personalInvalidationMutable
    private var radarRead:RadarRead?=null
    private var radarLanding:RadarLanding?=null
    private var radarVisitRead:DiscoveryView?=null
    private var radarAction:Any?=null
    private fun cancelRadar() {
        radarRead?.let { request ->
            // A retired GET cannot publish. An unfinished first landing may ask again
            // under a fresh owner; durable provider admission still belongs to the server.
            request.calls.cancel()
            if(radarVisitRead===request.view&&radarMutable.value.page==null&&radarMutable.value.releases==null)radarVisitRead=null
            abandonRadar(request)
        }
        radarRead=null;radarAction=null;radarMutable.value=radarMutable.value.copy(finding=false,phase=if(!radarAdmitted)RadarPhase.Held else if(radarMutable.value.phase==RadarPhase.Failed)RadarPhase.Failed else if(radarMutable.value.page!=null||radarMutable.value.releases!=null)RadarPhase.Ready else RadarPhase.Idle)
    }
    private val defaultType=if(unifiedSearch)DiscoveryResultType.All else DiscoveryResultType.Song
    private val catalogTypes=listOf(DiscoveryResultType.Artist,DiscoveryResultType.Album)
    private val mutable=MutableStateFlow(DiscoveryState(resultType=defaultType))
    val state:StateFlow<DiscoveryState> = mutable
    private var view:DiscoveryView?=null
    private var owner:AccountScope?=null
    // A unified draft owns one admission with four peer reads, or one URL resolution.
    // Legacy source/grouped callers can still exercise their explicit wire contract.
    private data class SearchLane(
        val request:DiscoverySearchRequest?=null,
        val phase:DiscoveryPhase=DiscoveryPhase.Idle,
        val results:DiscoveryResults?=null,
        val error:SafeFailure.Reason?=null,
        val pendingProviders:Boolean=false,
        val providerFailure:SafeFailure.Reason?=null,
        val restartIndex: Boolean = false,
        val catalog:Map<DiscoveryResultType,DiscoveryCatalogStatus> = emptyMap(),
        val catalogOffsets:Map<DiscoveryResultType,Int> = emptyMap(),
        val catalogRetries:Map<DiscoveryResultType,DiscoverySearchRequest> = emptyMap(),
        val newerRequest:DiscoverySearchRequest?=null,
        val newer:NewerMusic=NewerMusic.Idle,
        val newerAsked:Boolean=false
    ) {
        val active get()=request!=null||catalogRetries.isNotEmpty()
        fun cancelReads() {request?.calls?.cancel();newerRequest?.calls?.cancel();catalogRetries.values.forEach {it.calls.cancel()}}
        fun hasPrimaryCatalogWork(statuses:Map<DiscoveryResultType,DiscoveryCatalogStatus> = catalog)=
            statuses.any {(type,status)->status==DiscoveryCatalogStatus.Loading&&type !in catalogRetries}
        fun afterCancellation(keepRetries:Boolean=false):SearchLane {
            if(catalog.isEmpty())return if(phase!=DiscoveryPhase.Ready)SearchLane() else if(keepRetries)copy(request=null,pendingProviders=false)
                else copy(request=null,pendingProviders=false,newerRequest=null,newer=if(newer==NewerMusic.Looking)NewerMusic.Idle else newer)
            if(!active)return this
            val retainedRetries=if(keepRetries)catalogRetries else emptyMap()
            if(results==null&&retainedRetries.isEmpty())return SearchLane()
            val sourceAvailable=results?.providers?.any {it.status=="ok"}==true
            return copy(request=null,phase=if(sourceAvailable)DiscoveryPhase.Ready else DiscoveryPhase.Failed,
                error=if(sourceAvailable)null else SafeFailure.Reason.ServiceUnavailable,pendingProviders=false,
                catalog=catalog.mapValues {(type,status)->if(status==DiscoveryCatalogStatus.Loading&&type !in retainedRetries)DiscoveryCatalogStatus.Unavailable() else status},
                catalogRetries=retainedRetries)
        }
    }
    private class PriorSearch(val state:DiscoveryState,val lanes:Map<SearchFamily,SearchLane>)
    private val lanes=mutableMapOf<SearchFamily,SearchLane>()
    private var detailsIncarnation=Any()
    private val history=mutableListOf<PriorSearch>()
    private val recentHistory=DiscoveryHistory(historyDirectory)
    private fun selected(state: DiscoveryState = mutable.value) = when {
        state.musicFirst && state.draft.source != null -> SearchFamily.Link
        state.uploadsOnly -> SearchFamily.Song
        state.catalogFirst -> SearchFamily.entries.single { it.indexed == state.resultType }
        else -> state.draft.family(state.resultType, unifiedSearch)
    }
    private fun project(state:DiscoveryState=mutable.value) {
        val lane=lanes[selected(state)] ?: SearchLane()
        val next=state.copy(phase=lane.phase,results=lane.results,error=lane.error,pendingProviders=lane.pendingProviders,catalog=lane.catalog,searchActive=lane.active,
            newer=lane.newer,newerAsked=lane.newerAsked)
        mutable.value=if(lane.catalog.isEmpty()||state.resultType==DiscoveryResultType.Song)next else {
            val all=state.resultType==DiscoveryResultType.All
            val families=if(all)lane.catalog.values else listOfNotNull(lane.catalog[state.resultType])
            val pending=families.any {it==DiscoveryCatalogStatus.Loading}||all&&lane.pendingProviders
            val available=families.any {it is DiscoveryCatalogStatus.Ready||it is DiscoveryCatalogStatus.Legacy}||all&&lane.phase==DiscoveryPhase.Ready
            val phase=when {
                next.items.isNotEmpty()->DiscoveryPhase.Ready
                pending->DiscoveryPhase.Loading
                available->DiscoveryPhase.Ready
                else->DiscoveryPhase.Failed
            }
            next.copy(phase=phase,error=if(phase==DiscoveryPhase.Failed)SafeFailure.Reason.ServiceUnavailable else null,pendingProviders=pending)
        }
    }
    private fun put(family:SearchFamily,lane:SearchLane) {
        lanes[family]=lane
        if(family==selected())project()
    }
    private fun cancelSearches() {lanes.values.forEach {it.cancelReads()};lanes.clear()}
    private fun suspendSearches() {
        val retained=lanes.mapValues {(_,lane)->lane.afterCancellation()}.filterValues {it.phase!=DiscoveryPhase.Idle}
        cancelSearches();lanes.putAll(retained)
        project(mutable.value.copy(inspected=null))
    }
    @Synchronized fun open():DiscoveryView? {
        val scope=session.capture() ?: run {retire();return null}
        if(owner?.let(session::discoveryCurrent)!=true)retire()
        owner=scope;detailsIncarnation=Any();musicMissing=false;cancelRadar();radarLanding=null;radarVisitRead=null
        radarMutable.value=radarMutable.value.copy(visibleCount=5)
        suspendSearches()
        mutable.value=mutable.value.copy(recent=recentHistory.load(session.endpoint.identity,scope.accountId))
        return DiscoveryView(scope).also {view=it}
    }
    @Synchronized fun current(candidate:DiscoveryView)=view===candidate&&session.discoveryCurrent(candidate.scope)
    @Synchronized fun close(candidate:DiscoveryView) {if(view===candidate){view=null;detailsIncarnation=Any();cancelRadar();radarLanding=null;suspendSearches()}}
    @Synchronized fun retire() {view=null;owner=null;cancelSearches();detailsIncarnation=Any();history.clear();mutable.value=DiscoveryState(resultType=defaultType);radarRead=null;radarLanding=null;radarVisitRead=null;radarAction=null;radarMutable.value=RadarState(if(radarAdmitted)RadarPhase.Idle else RadarPhase.Held)}
    private fun ownsSearch(request:DiscoverySearchRequest)=
        view===request.view&&mutable.value.draft===request.draft&&lanes[request.family]?.let {lane->
            val retry=request.catalogRetry
            (if(request.live)lane.newerRequest else if(retry==null)lane.request else lane.catalogRetries[retry])===request
        }==true
    @Synchronized internal fun abandonSearch(request:DiscoverySearchRequest) {
        if(!ownsSearch(request))return
        request.calls.cancel()
        val lane=lanes.getValue(request.family)
        if(request.live) {
            put(request.family,lane.copy(newerRequest=null,newer=NewerMusic.Idle,newerAsked=false))
            return
        }
        val retry=request.catalogRetry
        if(retry!=null) {
            put(request.family,lane.copy(catalog=lane.catalog+(retry to DiscoveryCatalogStatus.Unavailable()),catalogRetries=lane.catalogRetries-retry))
            return
        }
        val retained=lane.afterCancellation(keepRetries=true)
        if(request.family==selected()) {
            lanes[request.family]=retained
            project(mutable.value.copy(inspected=null))
        } else lanes[request.family]=retained
    }
    @Synchronized fun edit(candidate:DiscoveryView,text:String) {
        if(!current(candidate))return
        if(unifiedSearch&&mutable.value.draft.text==text)return
        cancelRadar(); cancelSearches(); detailsIncarnation = Any()
        val draft = DiscoveryDraft(text)
        val prior = mutable.value
        val music = musicSearch && !musicMissing
        // The listener picked that tab, so new words stay in it. An empty field starts over.
        val keepsTab = music && prior.musicFirst && text.isNotBlank()
        mutable.value = DiscoveryState(draft = draft,
            resultType = if (keepsTab) prior.resultType else if (unifiedSearch) defaultType else prior.resultType,
            canBack = history.isNotEmpty(), recent = prior.recent, catalogFirst = (indexedSearch || music) && draft.source == null,
            musicFirst = music, uploadsOnly = music && (draft.source != null || keepsTab && prior.uploadsOnly))
    }
    @Synchronized fun claimSearch(candidate:DiscoveryView,expected:DiscoveryDraft,retry:Boolean=false):DiscoverySearchRequest? {
        val state=mutable.value
        if(!current(candidate)||state.draft!==expected)return null
        val unavailable=state.catalog[state.resultType] as? DiscoveryCatalogStatus.Unavailable
        if(retry&&unavailable!=null)return claimCatalogRetry(candidate,expected,state.resultType,unavailable)
        if(state.phase==DiscoveryPhase.Loading||unifiedSearch&&lanes[selected()]?.let {it.active||!retry&&it.phase!=DiscoveryPhase.Idle}==true)return null
        val q=expected.text.trim()
        val historyEligible = q.toByteArray().size <= 512
        if (q.isEmpty() || (if (state.catalogFirst && !state.uploadsOnly) q.codePointCount(0, q.length) > 160 else !historyEligible)) {
            mutable.value = state.copy(invalidQuery = true); return null
        }
        val recent = if (historyEligible) recentHistory.add(session.endpoint.identity, candidate.scope.accountId, q) else state.recent
        return startSearch(candidate,state.copy(recent=recent))
    }
    private fun startSearch(candidate:DiscoveryView,state:DiscoveryState):DiscoverySearchRequest {
        val family=selected(state)
        val request=DiscoverySearchRequest(candidate,state.draft,family)
        lanes[family]?.cancelReads()
        lanes[family]=SearchLane(request,DiscoveryPhase.Loading,pendingProviders=family==SearchFamily.Song||family==SearchFamily.Unified,
            catalog=if(family==SearchFamily.Unified)catalogTypes.associateWith {DiscoveryCatalogStatus.Loading} else emptyMap())
        detailsIncarnation=Any()
        project(state.copy(inspected=null,expired=false,invalidQuery=false))
        return request
    }
    suspend fun search(candidate:DiscoveryView,expected:DiscoveryDraft) {claimSearch(candidate,expected)?.let {search(it)}}
    @Synchronized internal fun claimCatalogRetry(candidate:DiscoveryView,draft:DiscoveryDraft,type:DiscoveryResultType,expected:DiscoveryCatalogStatus.Unavailable):DiscoverySearchRequest? {
        val state=mutable.value
        if(!unifiedSearch||!current(candidate)||state.draft!==draft||type.catalogKind==null||
            state.resultType!=DiscoveryResultType.All&&state.resultType!=type)return null
        val lane=lanes[SearchFamily.Unified] ?: return null
        if(lane.catalog[type]!==expected)return null
        val request=DiscoverySearchRequest(candidate,draft,SearchFamily.Unified,type)
        // Only this unavailable family gets new work. Keep the accepted query and action incarnation.
        put(SearchFamily.Unified,lane.copy(catalog=lane.catalog+(type to DiscoveryCatalogStatus.Loading),catalogRetries=lane.catalogRetries+(type to request)))
        return request
    }
    @Synchronized fun claimCatalogContinuation(candidate:DiscoveryView,draft:DiscoveryDraft,type:DiscoveryResultType,expected:DiscoveryCatalogStatus.Ready):DiscoverySearchRequest? {
        val state=mutable.value
        if(!unifiedSearch||!current(candidate)||state.draft!==draft||state.resultType!=type||!expected.hasMore||type.catalogKind==null)return null
        val lane=lanes[SearchFamily.Unified] ?: return null
        if(lane.active||lane.catalog[type]!==expected)return null
        val offset=lane.catalogOffsets[type]?.takeIf {it in 1..1000} ?: return null
        val request=DiscoverySearchRequest(candidate,draft,SearchFamily.Unified,type,offset)
        put(SearchFamily.Unified,lane.copy(request=request))
        return request
    }
    @Synchronized internal fun moreMusic(view: DiscoveryView, state: DiscoveryState): DiscoverySearchRequest? {
        val offset = state.music?.next ?: return null
        if (!current(view) || state !== mutable.value || state.searchActive) return null
        val family = selected(state)
        val lane = lanes[family] ?: return null
        val request = DiscoverySearchRequest(view, state.draft, family, catalogOffset = offset)
        put(family, lane.copy(request = request, error = null))
        return request
    }

    /** One MusicBrainz question for this list. Its rows join after the last one. */
    @Synchronized internal fun newerMusic(view: DiscoveryView, state: DiscoveryState, asked: Boolean): DiscoverySearchRequest? {
        if (!current(view) || state !== mutable.value || state.music?.liveAvailable != true ||
            (if (asked) state.newer !in setOf(NewerMusic.Idle, NewerMusic.Failed) else !state.asksNewer)) return null
        val family = selected(state)
        val lane = lanes[family] ?: return null
        val request = DiscoverySearchRequest(view, state.draft, family, live = true)
        put(family, lane.copy(newerRequest = request, newer = NewerMusic.Looking, newerAsked = asked))
        return request
    }

    /** False once this server showed it has no music pages of its own. */
    @get:Synchronized internal val musicAvailable get() = musicSearch && !musicMissing
    @Synchronized internal fun missingMusic(view: DiscoveryView) { if (current(view)) { musicMissing = true; musicServer.saw(false) } }

    /**
     * Whether songs from this server can be played and added the new way, before any search has shown it. A server seen once
     * is remembered between launches. Otherwise one empty question settles it, and only Go's own 404 means an older server.
     */
    internal fun servesMusic(view: DiscoveryView, calls: DiscoveryCalls, valid: () -> Boolean): Boolean {
        if (!musicAvailable) return false
        if (musicServer.seen()) return true
        val served = try { api.musicReads.served(view.scope, calls, valid) }
            // No answer says nothing about the server. A tap still finds out, so nothing is remembered.
            catch (failure: SafeFailure) { if (!valid()) throw failure; return true }
        if (served) musicServer.saw(true) else missingMusic(view)
        return served
    }

    /** Opening this tab is what first sends the words to YouTube and SoundCloud. */
    @Synchronized internal fun openUploads(view: DiscoveryView): DiscoverySearchRequest? {
        val state = mutable.value
        if (!current(view) || !state.musicFirst || state.uploadsOnly) return null
        detailsIncarnation = Any()
        val query = state.draft.text.trim()
        val tooLong = query.toByteArray().size > 512
        val next = state.copy(uploadsOnly = true, inspected = null, expired = false, invalidQuery = tooLong)
        if (query.isNotEmpty() && !tooLong && selected(next) !in lanes) return startSearch(view, next)
        project(next)
        return null
    }

    @Synchronized internal fun retryUploads(view: DiscoveryView, state: DiscoveryState, provider: SourceProvider): DiscoverySearchRequest? {
        if (!current(view) || state !== mutable.value || !state.uploadsOnly || state.searchActive ||
            state.results?.providers?.any { it.provider.wire == provider.wire && it.status != "ok" } != true) return null
        val family = selected(state)
        val lane = lanes[family]?.takeIf { family == SearchFamily.Song } ?: return null
        val request = DiscoverySearchRequest(view, state.draft, family, provider = provider)
        put(family, lane.copy(request = request, pendingProviders = true, error = null, providerFailure = null))
        return request
    }

    @Synchronized private fun olderServer(request: DiscoverySearchRequest): DiscoverySearchRequest? {
        if (!ownsSearch(request) || !current(request.view) || request.family != selected() ||
            lanes.values.any { it.results?.music != null }) return null
        musicMissing = true; musicServer.saw(false)
        cancelSearches()
        return startSearch(request.view, mutable.value.copy(musicFirst = false, catalogFirst = indexedSearch))
    }

    private suspend fun searchMusic(request: DiscoverySearchRequest, job: Job, valid: () -> Boolean) {
        val query = request.draft.text.trim()
        val response = searchResult { searchCall(request) {
            api.musicReads.search(request.view.scope, query, requireNotNull(request.family.indexed), request.catalogOffset,
                live = request.live, calls = request.calls, valid = valid)
        } }
        if (response.isSuccess) musicServer.saw(true)
        // Only a missing route leads to the older path. An outage must never turn uploads into music.
        if (response.exceptionOrNull() is MusicRouteMissing && !request.live && valid()) {
            olderServer(request)?.let { search(it); return }
        }
        settleSearch(request, job) { lane ->
            val page = response.getOrNull()
            val prior = lane.results?.music
            fun show(music: MusicResults, lane: SearchLane) = lane.copy(results = DiscoveryResults(emptyList(),
                lane.results?.identity ?: Any(), query, emptyList(), music = music))
            when {
                request.live && page != null && prior != null -> {
                    val joined = prior.newer(page)
                    show(joined, lane.copy(newerRequest = null,
                        newer = if (joined.results.size > prior.results.size) NewerMusic.Found else NewerMusic.Nothing))
                }
                request.live -> lane.copy(newerRequest = null, newer = NewerMusic.Failed)
                page == null -> lane.copy(request = null, phase = if (prior == null) DiscoveryPhase.Failed else DiscoveryPhase.Ready,
                    error = response.exceptionOrNull()?.let(::searchFailure) ?: SafeFailure.Reason.ServiceUnavailable)
                request.catalogOffset > 0 && prior != null -> show(prior.more(page), lane.copy(request = null))
                else -> show(MusicResults(page), SearchLane(phase = DiscoveryPhase.Ready))
            }
        }
    }

    @Synchronized internal fun moreIndexed(view: DiscoveryView, state: DiscoveryState): DiscoverySearchRequest? {
        val page = state.results?.indexed ?: return null
        val offset = page.next ?: return null
        if (!current(view) || state !== mutable.value || state.searchActive) return null
        val family = selected(state)
        val lane = lanes[family] ?: return null
        val request = DiscoverySearchRequest(view, state.draft, family, catalogOffset = if (lane.restartIndex) 0 else offset)
        put(family, lane.copy(request = request, error = null))
        return request
    }

    @Synchronized internal fun otherUploads(view: DiscoveryView, state: DiscoveryState): DiscoverySearchRequest? {
        if (!current(view) || state !== mutable.value || !state.catalogFirst || state.draft.text.isBlank() ||
            state.draft.text.trim().toByteArray().size > 512) return null
        rememberSearch()
        cancelSearches()
        return startSearch(view, state.copy(resultType = DiscoveryResultType.Song, catalogFirst = false,
            uploadsOnly = true, canBack = true))
    }

    @Synchronized private fun fallback(request: DiscoverySearchRequest): DiscoverySearchRequest? {
        if (!ownsSearch(request) || !current(request.view) || request.family != selected() ||
            lanes.values.any { it.results?.indexed != null }) return null
        cancelSearches()
        return startSearch(request.view, mutable.value.copy(catalogFirst = false))
    }

    private suspend fun searchIndex(request: DiscoverySearchRequest, job: Job, valid: () -> Boolean) {
        val query = request.draft.text.trim()
        val response = searchResult { searchCall(request) {
            api.music.search(request.view.scope, query, requireNotNull(request.family.indexed), request.catalogOffset,
                calls = request.calls, valid = valid)
        } }
        if (response.exceptionOrNull() is NoCatalogSnapshot && valid()) {
            // A fast local miss must not send each partial draft to external providers.
            delay(PROVIDER_TYPING_PAUSE_MS - request.draft.editedAt.elapsedNow().inWholeMilliseconds)
            if (valid()) fallback(request)?.let { search(it); return }
        }
        settleSearch(request, job) { lane ->
            val page = response.getOrNull()
            val prior = lane.results.takeIf { request.catalogOffset > 0 }
            val previous = prior?.indexed
            val merged = if (previous == null || page == null) page else previous.append(page)
            if (merged == null) {
                lane.copy(request = null, phase = if (lane.results == null) DiscoveryPhase.Failed else DiscoveryPhase.Ready,
                    restartIndex = lane.restartIndex || page != null,
                    error = response.exceptionOrNull()?.let(::searchFailure) ?: SafeFailure.Reason.ServiceUnavailable)
            } else {
                val rows = prior?.items.orEmpty() + merged.results.drop(previous?.results?.size ?: 0)
                    .map { DiscoveryResultRow.Entity(it.entity()) }
                SearchLane(phase = DiscoveryPhase.Ready, results = DiscoveryResults(emptyList(), prior?.identity ?: Any(),
                    query = query, items = rows, indexed = merged))
            }
        }
    }

    suspend fun search(request:DiscoverySearchRequest) {
        val job=currentCoroutineContext()[Job]!!
        val candidate=request.view;val scope=candidate.scope
        // Route/request custody does not depend on a bearer being momentarily
        // withdrawn. The API independently guards actual network admission.
        fun valid()=synchronized(this){job.isActive&&ownsSearch(request)}
        synchronized(this){
            if(!ownsSearch(request)||request.dispatched)return
            if(!job.isActive){abandonSearch(request);return}
            request.dispatched=true
        }
        try {
            val query=request.draft.text.trim()
            fun emptyResults()=if(request.family==SearchFamily.Unified)DiscoveryResults.unified(query) else DiscoveryResults(emptyList(),query=query)
            when(request.family) {
                SearchFamily.Ranked, SearchFamily.Songs, SearchFamily.Albums, SearchFamily.Artists ->
                    if (synchronized(this) { mutable.value.musicFirst }) searchMusic(request, job, ::valid) else searchIndex(request, job, ::valid)
                SearchFamily.Link,SearchFamily.Grouped -> {
                    val response=searchResult {
                        searchCall(request) {
                            val source=request.draft.source
                            if(source!=null)api.resolveSource(scope,source,calls=request.calls,valid=::valid)
                            else api.discoverySearch(scope,query,::valid,grouped=true,calls=request.calls)
                        }
                    }
                    settleSearch(request,job,response) {
                        response.fold(
                            onSuccess={SearchLane(phase=DiscoveryPhase.Ready,results=DiscoveryResults(listOf(it)))},
                            onFailure={SearchLane(phase=DiscoveryPhase.Failed,error=searchFailure(it))}
                        )
                    }
                }
                SearchFamily.Song,SearchFamily.Unified -> coroutineScope {
                    // Share the grouped metadata read only within this exact request. No
                    // capability cache, duplicate source search, or fallback on a transient failure.
                    val legacyLock=Mutex()
                    var legacyRead:Result<SourceResults>?=null
                    suspend fun legacyCatalog()=legacyLock.withLock {
                        legacyRead ?: searchResult {
                            searchCall(request) {api.legacyDiscoveryCatalog(scope,query,request.calls,::valid)}
                        }.also {legacyRead=it}
                    }
                    if(request.catalogOnly==null)for(provider in request.provider?.let(::listOf) ?: SourceProvider.entries)launch(Dispatchers.IO) {
                        val worker=currentCoroutineContext()[Job]!!
                        val response=searchResult {
                            searchCall(request) {api.discoverySearch(scope,query,::valid,provider=provider,calls=request.calls)}
                        }
                        settleSearch(request,worker,response) {lane->
                            val previous=if(request.provider==null)lane.results else lane.results?.withoutFailure(provider)
                            val received=response.getOrNull()
                            val duplicateSession=received?.selection?.id?.let {id->previous?.batches?.any {it.selection?.id==id}}==true
                            val batch=if(received!=null&&!duplicateSession)received else
                                SourceResults(query,emptyList(),null,listOf(ProviderObservation(provider,"failed")))
                            val results=(previous ?: emptyResults()).append(batch)
                            val pending=results.batches.size<SourceProvider.entries.size
                            val unavailable=!pending&&results.providers.none {it.status=="ok"}
                            val failure=lane.providerFailure ?: response.exceptionOrNull()?.let(::searchFailure)
                                ?: if(duplicateSession)SafeFailure.Reason.InvalidResponse else null
                            lane.copy(request=if(pending||lane.hasPrimaryCatalogWork())request else null,phase=when {
                                unavailable->DiscoveryPhase.Failed
                                !pending||results.rows.isNotEmpty()->DiscoveryPhase.Ready
                                else->DiscoveryPhase.Loading
                            },results=results,error=if(unavailable)failure ?: SafeFailure.Reason.ServiceUnavailable else null,
                                pendingProviders=pending,providerFailure=failure)
                        }
                    }
                    if(request.family==SearchFamily.Unified)for(type in request.catalogOnly?.let(::listOf) ?: catalogTypes)launch(Dispatchers.IO) {
                        val worker=currentCoroutineContext()[Job]!!
                        val offset=request.catalogOffset
                        val response=searchResult {searchCall(request) {api.discoveryCatalog(scope,query,type,request.calls,::valid,offset)}}
                        val legacy=if(offset==0&&response.exceptionOrNull() is DiscoveryCatalogRouteMissing)legacyCatalog().getOrNull() else null
                        val legacyRows=legacy?.entities.orEmpty().filter {it.type==type}.distinctBy {it.id}
                        val legacyOk=legacy?.providers?.single()?.status=="ok"
                        settleSearch(request,worker) {lane->
                            val page=response.getOrNull()
                            val next=offset+(page?.rows?.size ?: 0)
                            val prior = lane.catalog[type] as? DiscoveryCatalogStatus.Ready
                            val status=when {
                                page!=null->DiscoveryCatalogStatus.Ready(page.hasMore&&next in 1..1000,
                                    stale=page.stale || offset>0 && prior?.stale==true)
                                offset>0->checkNotNull(prior).copy(continuationFailed=true)
                                legacyOk||legacyRows.isNotEmpty()->DiscoveryCatalogStatus.Legacy(partial=!legacyOk)
                                else->DiscoveryCatalogStatus.Unavailable(busy=response.exceptionOrNull() is DiscoveryCatalogBusy)
                            }
                            val catalog=lane.catalog+(type to status)
                            val results=when {
                                page!=null&&offset>0->lane.results?.continueCatalog(page)
                                page!=null||legacyOk||legacyRows.isNotEmpty()->(lane.results ?: emptyResults()).appendCatalog(page?.rows ?: legacyRows)
                                else->lane.results
                            }
                            val retry=request.catalogRetry
                            val primary=when {
                                retry!=null->lane.request
                                lane.pendingProviders||lane.hasPrimaryCatalogWork(catalog)->request
                                else->null
                            }
                            lane.copy(request=primary,results=results,catalog=catalog,
                                catalogOffsets=if(page==null)lane.catalogOffsets else lane.catalogOffsets+(type to next),
                                catalogRetries=if(retry==null)lane.catalogRetries else lane.catalogRetries-retry)
                        }
                    }
                }
            }
        } finally {abandonSearch(request)}
    }
    private inline fun <T> searchResult(load:()->T):Result<T> = try {Result.success(load())}
        catch(e:CancellationException){throw e}
        catch(e:Exception){Result.failure(e)}
    private fun searchFailure(error:Throwable)=(error as? SafeFailure)?.reason
        ?: if(error is MusicRefused||error is MusicRouteMissing)SafeFailure.Reason.ServiceUnavailable else SafeFailure.Reason.Network

    private fun settleSearch(request:DiscoverySearchRequest,job:Job,response:Result<SourceResults>?=null,prepare:(SearchLane)->SearchLane) {
        val scope=request.view.scope
        job.ensureActive()
        if(response!=null)request.beforePublication?.invoke(response)
        while(true) {
            val saving=synchronized(this) {
                job.ensureActive()
                if(!ownsSearch(request))return
                // Preparation is local: even a hidden lane can later be projected or saved by Back.
                val lane=prepare(lanes.getValue(request.family))
                val account=synchronized(session) {
                    // Repository -> session. Order the lane AND its visible projection
                    // against revocation and bearer withdrawal, not just the scope read.
                    val authority=session.discoveryReadState(scope)
                    job.ensureActive()
                    if(authority==DiscoveryReadState.Current) {
                        // DiscoverScreen's lifecycle collector only writes Compose state;
                        // actions/effects don't run in the StateFlow setter.
                        put(request.family,lane)
                        return
                    }
                    authority
                }
                // A resolve POST cannot borrow GET custody. Call cancellation and
                // retirement feedback stay outside the account monitor.
                if(account !is DiscoveryReadState.Saving||request.family==SearchFamily.Link) {
                    failRetiredSearch(request,job)
                    return
                }
                account.completion
            }
            // Never wait for secure persistence under either monitor.
            if(!saving.get()) {
                synchronized(this) {
                    if(ownsSearch(request))failRetiredSearch(request,job)
                }
                return
            }
        }
    }
    private fun failRetiredSearch(request:DiscoverySearchRequest,job:Job) {
        job.ensureActive()
        lanes.getValue(request.family).cancelReads()
        job.ensureActive()
        lanes[request.family]=SearchLane(phase=DiscoveryPhase.Failed,error=SafeFailure.Reason.Retired)
        if(request.family==selected())project(mutable.value.copy(inspected=null,expired=false))
    }
    // Blocking wire/refresh code stays on IO; cancellation closes the registered Call rather than
    // merely discarding its reply. An already-entered auth rotation keeps its existing custody.
    private suspend fun <T> searchCall(request:DiscoverySearchRequest,load:()->T):T = suspendCancellableCoroutine {continuation->
        continuation.invokeOnCancellation {request.calls.cancel()}
        if(continuation.isActive)continuation.resumeWith(runCatching(load))
    }
    @Synchronized fun selectType(candidate:DiscoveryView,type:DiscoveryResultType):DiscoverySearchRequest? {
        val state=mutable.value
        if(!current(candidate)||type==state.resultType&&!(state.musicFirst&&state.uploadsOnly)||!state.musicFirst&&state.uploadsOnly||
            unifiedSearch&&state.draft.source!=null)return null
        val next=state.copy(resultType=type,uploadsOnly=false,inspected=null,expired=false)
        detailsIncarnation=Any()
        // A tab change neither re-records the query nor replaces another lane's work.
        if ((!unifiedSearch || next.catalogFirst) && lanes.isNotEmpty() && selected(next) !in lanes) return startSearch(candidate,next)
        project(next)
        return null
    }
    @Synchronized fun clearRecent(candidate:DiscoveryView) {
        if(current(candidate))mutable.value=mutable.value.copy(recent=recentHistory.clear(session.endpoint.identity,candidate.scope.accountId))
    }
    @Synchronized fun recent(candidate:DiscoveryView,query:String):DiscoveryDraft? {
        if(!current(candidate)||query !in mutable.value.recent)return null
        edit(candidate,query);return mutable.value.draft
    }
    @Synchronized fun details(candidate:DiscoveryView,entity:DiscoveryEntity):DiscoveryDetails? {
        val results=mutable.value.results ?: return null
        if(!current(candidate)||mutable.value.phase!=DiscoveryPhase.Ready||!visibleEntity(entity))return null
        val target=entity.catalogTarget ?: return null
        val incarnation=detailsIncarnation
        // Preserve entered browse reads during an in-flight bearer save, without granting
        // new wire dispatch or making a failed save/replacement the same account lifetime.
        return DiscoveryDetails(candidate.scope,entity,target) {synchronized(this){
            (if(unifiedSearch)view===candidate&&session.discoveryReadState(candidate.scope)!=DiscoveryReadState.Retired else current(candidate))&&detailsIncarnation===incarnation&&
            (if(unifiedSearch)mutable.value.results?.identity===results.identity&&visibleEntity(entity) else mutable.value.results===results)}}
    }
    private fun visibleEntity(entity:DiscoveryEntity)=mutable.value.let {state->
        (!unifiedSearch||state.resultType==DiscoveryResultType.All||state.resultType==entity.type)&&state.results?.entities?.any {it===entity}==true
    }
    @Synchronized fun refine(candidate:DiscoveryView,entity:DiscoveryEntity):DiscoveryDraft? {
        if(!current(candidate)||!visibleEntity(entity)||unifiedSearch&&mutable.value.draft.text.trim()==entity.title)return null
        val type=mutable.value.resultType
        rememberSearch()
        edit(candidate,entity.title)
        if(unifiedSearch)mutable.value=mutable.value.copy(resultType=type)
        return mutable.value.draft
    }
    private fun rememberSearch() {
        history+=PriorSearch(mutable.value.copy(inspected=null),lanes.mapValues {(_,lane)->
            if(lane.active)lane.afterCancellation() else lane
        })
    }
    @Synchronized fun back(candidate:DiscoveryView):Boolean {
        if(!current(candidate)||history.isEmpty())return false
        cancelRadar();cancelSearches();detailsIncarnation=Any()
        val prior=history.removeAt(history.lastIndex)
        lanes.putAll(prior.lanes)
        project(prior.state.copy(canBack=history.isNotEmpty(),recent=mutable.value.recent))
        return true
    }
    @Synchronized fun showRadar(candidate:DiscoveryView,visible:()->Boolean):RadarLanding? {
        if(!radarAdmitted||!current(candidate)||!session.remoteCurrent(candidate.scope)||session.state.value !is AuthState.SignedIn||!visible())return null
        return radarLanding?.takeIf {it.view===candidate} ?: RadarLanding(candidate,visible).also {radarLanding=it}
    }
    @Synchronized fun hideRadar(landing:RadarLanding) {if(radarLanding===landing){cancelRadar();radarLanding=null}}
    private fun radarVisible(candidate:DiscoveryView)=radarLanding?.let {it.view===candidate&&it.visible()}==true&&current(candidate)&&session.remoteCurrent(candidate.scope)&&session.state.value is AuthState.SignedIn
    @Synchronized fun radarCurrent(candidate:DiscoveryView,page:RadarPage,song:RadarSong,draft:DiscoveryDraft,preview:Boolean=false):Boolean =
        radarAdmitted&&(if(preview) view===candidate&&session.previewOwnerCurrent(candidate.scope)&&
            radarLanding?.let {it.view===candidate&&it.visible()}==true else radarVisible(candidate))&&
            mutable.value.draft===draft&&draft.text.isBlank()&&radarMutable.value.page===page&&!radarMutable.value.stale&&radarMutable.value.phase==RadarPhase.Ready&&page.songs.any {it===song}
    @Synchronized internal fun sourceRowGuard(candidate:DiscoveryView,results:SourceResults,row:SourceCandidate,preview:Boolean=false):()->Boolean {
        val incarnation=detailsIncarnation
        return {synchronized(this) {
            view===candidate&&(if(preview)session.previewOwnerCurrent(candidate.scope) else session.discoveryCurrent(candidate.scope))&&detailsIncarnation===incarnation&&
                mutable.value.let {it.phase==DiscoveryPhase.Ready&&(it.uploadsOnly||it.resultType in setOf(DiscoveryResultType.All,DiscoveryResultType.Song))&&it.results?.batches?.any {batch->batch===results}==true}&&
                results.rows.any {it===row}
        }}
    }
    @Synchronized internal fun sourceRowChoice(candidate:DiscoveryView,results:SourceResults,row:SourceCandidate,valid:()->Boolean):SourceChoice? {
        val exact=sourceRowGuard(candidate,results,row)
        if(!exact()||!valid()||!row.downloadable)return null
        val selection=results.selection ?: return null
        if(!selection.expires.isAfter(now())) {mutable.value=mutable.value.copy(expired=true);return null}
        return SourceChoice(candidate.scope,row,selection) {exact()&&valid()&&selection.expires.isAfter(now())}
    }
    // The resolver canonicalizes hosts and tracking parameters, so match the row's exact link, preview key or provider ID.
    private fun sameSource(row:SourceCandidate,resolved:SourceCandidate)=resolved.source.url==row.source.url||
        resolved.source.url==row.previewSource?.url||row.sourceId.isNotBlank()&&resolved.sourceId==row.sourceId
    /** A link session that ran out is renewed by the row's own exact address, without searching again. */
    internal fun expired(results:SourceResults)=results.selection?.expires?.isAfter(now())==false
    /** A search session records one choice. Another row from that search needs its own exact-link session. */
    internal fun freshRowChoice(candidate:DiscoveryView,results:SourceResults,row:SourceCandidate,valid:()->Boolean):SourceChoice? {
        val exact=sourceRowGuard(candidate,results,row)
        fun current()=exact()&&valid()
        if(!current()||!row.downloadable)return null
        val fresh=api.resolveSource(candidate.scope,row.source,valid=::current)
        val resolved=fresh.rows.single();val selection=fresh.selection ?: return null
        if(!current()||resolved.provider!=row.provider||!sameSource(row,resolved)||!resolved.downloadable||!selection.expires.isAfter(now()))return null
        return SourceChoice(candidate.scope,row.withId(resolved.id),selection,row.source.url) {current()&&selection.expires.isAfter(now())}
    }
    /** Only display grows. Canonical page/song identity remains the action context. */
    @Synchronized fun moreRadar(candidate:DiscoveryView,page:RadarPage,draft:DiscoveryDraft) {
        if(page.songs.firstOrNull()?.let {radarCurrent(candidate,page,it,draft)}!=true)return
        radarMutable.value=radarMutable.value.copy(visibleCount=(radarMutable.value.visibleCount+5).coerceAtMost(page.songs.size.coerceAtMost(20)))
    }
    @Synchronized fun claimRadar(candidate:DiscoveryView,refresh:Boolean=false,automatic:Boolean=false):RadarRead? {
        if(!radarAdmitted||!radarVisible(candidate)||mutable.value.draft.text.isNotBlank()||radarRead!=null||radarAction!=null)return null
        if(automatic&&radarVisitRead===candidate)return null
        if(!automatic&&!refresh&&radarMutable.value.page!=null&&!radarMutable.value.stale)return null
        val request=RadarRead(candidate,mutable.value.draft,Any(),radarLanding!!,radarMutable.value,automatic)
        radarRead=request
        if(automatic)radarVisitRead=candidate
        radarMutable.value=radarMutable.value.copy(phase=RadarPhase.Loading,error=null)
        return request
    }
    /** Also called by Job completion when cancellation precedes coroutine entry. */
    @Synchronized fun abandonRadar(request:RadarRead) {
        if(radarRead!==request||request.dispatched)return
        radarRead=null;request.dispatched=true
        if(request.automatic&&radarVisitRead===request.view)radarVisitRead=null
        radarMutable.value=request.prior
    }
    @Synchronized internal fun moreReleases(candidate: DiscoveryView, page: CatalogPage): RadarRead? {
        val offset = page.next ?: return null
        val state = radarMutable.value
        if (!radarVisible(candidate) || state.releases !== page || mutable.value.draft.text.isNotBlank() || radarRead != null) return null
        val request = RadarRead(candidate, mutable.value.draft, Any(), radarLanding!!, state, false,
            if (state.restartReleases) 0 else offset)
        radarRead = request
        radarMutable.value = state.copy(phase = RadarPhase.Loading, error = null)
        return request
    }

    @Synchronized internal fun indexedGuard(candidate: DiscoveryView, row: CatalogEntry): () -> Boolean {
        val incarnation = detailsIncarnation
        val draft = mutable.value.draft
        val identity = mutable.value.results?.identity
        return { synchronized(this) {
            view === candidate && session.previewOwnerCurrent(candidate.scope) && detailsIncarnation === incarnation &&
                mutable.value.draft === draft && if (draft.text.isBlank()) {
                    radarMutable.value.releases?.results?.any { it === row } == true && radarMutable.value.phase != RadarPhase.Failed
                } else mutable.value.results?.identity === identity &&
                    mutable.value.results?.let { it.music?.results ?: it.indexed?.results }?.any { it === row } == true
        } }
    }

    fun loadRadar(request:RadarRead) {
        fun valid()=synchronized(this){radarVisible(request.view)&&radarLanding===request.landing&&radarRead===request&&mutable.value.draft===request.draft&&request.draft.text.isBlank()}
        synchronized(this){if(!valid()||request.dispatched)return;request.dispatched=true}
        try {
            val indexed = if (indexedSearch) try {
                api.music.releases(request.view.scope, request.offset, request.calls, ::valid)
            } catch (e: NoCatalogSnapshot) {
                if (request.offset != 0 || request.prior.restartReleases) throw e else null
            } else null
            val next = if (indexed == null) {
                val page = api.releaseRadar(request.view.scope, ::valid)
                // An unknown Library match is not evidence that there are no releases.
                val unavailable = page.coverage.reasons.any { it == "membership_unavailable" || it == "seeds_unavailable" } ||
                    page.coverage.providerStatus in setOf("unavailable", "timeout")
                if (page.songs.isEmpty() && unavailable)
                    RadarState(RadarPhase.Failed, error = SafeFailure.Reason.ServiceUnavailable)
                else RadarState(RadarPhase.Ready, page)
            } else {
                val merged = if (request.offset == 0) indexed else requireNotNull(request.prior.releases).append(indexed)
                if (merged == null) request.prior.copy(error = SafeFailure.Reason.ServiceUnavailable, restartReleases = true)
                else RadarState(RadarPhase.Ready, releases = merged)
            }
            synchronized(this) { if (valid()) { radarRead = null; radarMutable.value = next } }
        }
        catch (error: Exception) { synchronized(this) {
            if (valid()) {
                radarRead = null
                val reason = (error as? SafeFailure)?.reason ?: SafeFailure.Reason.Network
                radarMutable.value = if (request.offset > 0 || request.prior.restartReleases) request.prior.copy(error = reason)
                    else radarMutable.value.copy(phase = RadarPhase.Failed, error = reason, stale = radarMutable.value.page != null)
            }
        } }
    }
    /** Unknown revisions are deliberately re-read on every explicit action. */
    @Synchronized fun claimFindSources(candidate:DiscoveryView,page:RadarPage,song:RadarSong,draft:DiscoveryDraft):RadarFind? {
        if(!radarCurrent(candidate,page,song,draft)||radarAction!=null||radarRead!=null)return null
        val token=Any();radarAction=token;radarMutable.value=radarMutable.value.copy(finding=true,error=null)
        return RadarFind(candidate,mutable.value.draft,page,song,token)
    }
    fun findSources(request:RadarFind):DiscoverySearchRequest? {
        fun valid()=synchronized(this){radarAction===request.token&&radarCurrent(request.view,request.page,request.song,request.draft)}
        synchronized(this){if(!valid()||request.dispatched)return null;request.dispatched=true}
        try {
            val owned=api.radarMembership(request.view.scope,request.song.recording,::valid)
            synchronized(this){
                if(!valid())return null
                radarAction=null;radarMutable.value=radarMutable.value.copy(finding=false)
                if(owned){libraryChanged();return null}
                rememberSearch()
                edit(request.view,request.song.title+" "+request.song.artist)
                mutable.value=mutable.value.copy(resultType=DiscoveryResultType.Song)
                return claimSearch(request.view,mutable.value.draft)
            }
        }catch(e:Exception){synchronized(this){if(valid()){radarAction=null;radarMutable.value=radarMutable.value.copy(finding=false,error=(e as? SafeFailure)?.reason?:SafeFailure.Reason.Network)}};return null}
    }
    /** Actual library readback invalidates the private exclusion snapshot. */
    @Synchronized fun libraryChanged(scope:AccountScope) {
        // Both capabilities must belong to this live account incarnation, not merely an equal ID.
        if(!session.current(scope)||owner?.let(session::current)!=true)return
        libraryChanged()
    }
    @Synchronized fun libraryChanged() {
        personalInvalidationMutable.value++
        // Public album releases are independent of personal membership.
        if (radarMutable.value.releases != null) return
        cancelRadar()
        if(radarMutable.value.page!=null)radarMutable.value=radarMutable.value.copy(stale=true)
        // Also witness cancellation before the first page. Loading may be conflated
        // back to Idle while the same landing/effect remains mounted.
        radarInvalidationMutable.value++
    }
    /** Preview has no decision/import/player authority; even retained callbacks revalidate the choice. */
    @Synchronized fun preview(candidate:DiscoveryView,choice:SourceChoice,launch:(String)->Unit):Boolean {
        if(!current(candidate)||mutable.value.inspected!==choice||!choice.valid())return false
        val uri=runCatching {java.net.URI(choice.candidate.source.url)}.getOrNull() ?: return false
        val source=com.soundq.android.data.imports.ImportSource.parse(choice.candidate.source.url) ?: return false
        if(uri.scheme!="https"||uri.port !in setOf(-1,443)||uri.rawUserInfo!=null||source.provider!=choice.candidate.provider.wire)return false
        return runCatching {launch(choice.candidate.source.url)}.isSuccess
    }
    @Synchronized fun inspect(candidate:DiscoveryView,row:SourceCandidate):SourceChoice? {
        if(!current(candidate)||mutable.value.phase!=DiscoveryPhase.Ready)return null
        if(unifiedSearch&&mutable.value.resultType !in setOf(DiscoveryResultType.All,DiscoveryResultType.Song))return null
        val batch=mutable.value.results?.batches?.firstOrNull {batch->batch.rows.any {it===row}} ?: return null
        val selection=batch.selection ?: return null
        if(!selection.expires.isAfter(now())) {mutable.value=mutable.value.copy(expired=true);return null}
        lateinit var choice:SourceChoice
        choice=SourceChoice(candidate.scope,row,selection) {synchronized(this){current(candidate)&&mutable.value.results?.batches?.any {it===batch}==true&&mutable.value.inspected===choice&&selection.expires.isAfter(now())}}
        mutable.value=mutable.value.copy(inspected=choice,expired=false)
        return choice
    }
    @Synchronized fun reportExpired(candidate:DiscoveryView,expected:SourceChoice) {
        if(current(candidate)&&mutable.value.inspected===expected&&!expected.selection.expires.isAfter(now()))mutable.value=mutable.value.copy(inspected=null,expired=true)
    }
    @Synchronized fun dismiss(candidate:DiscoveryView,expected:SourceChoice?) {if(current(candidate)&&mutable.value.inspected===expected)mutable.value=mutable.value.copy(inspected=null)}
}
