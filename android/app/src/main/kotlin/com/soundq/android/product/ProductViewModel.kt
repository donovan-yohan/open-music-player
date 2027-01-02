package com.soundq.android.product

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.soundq.android.*
import com.soundq.android.data.*
import com.soundq.android.data.imports.*
import com.soundq.android.playback.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.merge
import com.soundq.android.data.timeline.*

/** Reserve on the action thread; even a coroutine cancelled before entry must release its own claim. */
internal fun scheduleOnlineRestore(session:AccountSession,api:SoundQApi,scope:AccountScope?,work:CoroutineScope,
    busy:kotlinx.coroutines.flow.MutableStateFlow<AccountSession.OnlineRestoreTicket?>,dispatcher:CoroutineDispatcher=Dispatchers.IO):Job? {
    val ticket=(if(scope==null)session.claimSavedRestore() else session.claimOnlineRestore(scope)) ?: return null
    busy.value=ticket
    return work.launch(dispatcher) {api.restoreOnline(ticket)}.also {job ->
        job.invokeOnCompletion {
            session.abandonOnlineRestore(ticket)
            busy.compareAndSet(ticket,null)
        }
    }
}

class ProductViewModel internal constructor(app:Application,
    private val playbackPage:(AccountScope,LibraryQuery,Int,()->Boolean)->LibraryPage,
):AndroidViewModel(app) {
    constructor(app:Application):this(app,{scope,query,offset,valid->
        (app as SoundQApplication).graph.api.ownedLibraryPage(scope,query,offset,100,valid)
    })
    val graph=(app as SoundQApplication).graph
    val auth=graph.session.state
    internal val mixExchange=com.soundq.android.product.mix.MixExchangeRetained(graph.api)
    val library=graph.library.state
    val trackDetails=graph.trackDetails.state
    fun loadTrackDetails(route:com.soundq.android.data.trackdetails.DetailsRoute) {viewModelScope.launch(Dispatchers.IO){graph.trackDetails.load(route)}}
    fun changeTrackDetails(route:com.soundq.android.data.trackdetails.DetailsRoute,observed:com.soundq.android.data.trackdetails.TrackDetails,action:com.soundq.android.data.trackdetails.DetailsAction) {
        val ticket=graph.trackDetails.claim(route,observed,action) ?: return
        viewModelScope.launch(Dispatchers.IO){graph.trackDetails.execute(ticket)}
    }
    val downloads=graph.downloads.state
    internal fun deletePhoneFile(target:com.soundq.android.data.device.PhoneFileTarget,valid:()->Boolean,done:(com.soundq.android.data.device.FileDeleteOutcome)->Unit) {
        viewModelScope.launch {
            val outcome=try {graph.phoneFiles.delete(target,valid) {controller.retirePhoneFile(target.ref,target.version,valid)}}
                catch(_:Exception){com.soundq.android.data.device.FileDeleteOutcome.Refused}
            done(outcome)
        }
    }
    fun loadDownloads(scope:AccountScope,valid:()->Boolean) {viewModelScope.launch(Dispatchers.IO){if(valid())graph.downloads.load(scope)}}
    fun downloadLibrary(capture:com.soundq.android.data.playlists.LibraryTrackCapture,valid:()->Boolean) {
        viewModelScope.launch(Dispatchers.IO) {
            if(!valid()||!graph.library.owns(capture))return@launch
            graph.downloads.load(capture.scope)
            val ticket=graph.downloads.claim(capture.scope,capture.track){valid()&&graph.library.owns(capture)} ?: return@launch
            graph.downloads.transfer(ticket)
        }
    }
    fun retryDownload(scope:AccountScope,row:com.soundq.android.data.offline.DeviceDownload,valid:()->Boolean) {
        viewModelScope.launch(Dispatchers.IO) {
            if(!valid()||graph.downloads.state.value.rows.none {it===row})return@launch
            val ticket=graph.downloads.claim(scope,row.track,valid) ?: return@launch
            graph.downloads.transfer(ticket)
        }
    }
    fun cancelDownload(scope:AccountScope,row:com.soundq.android.data.offline.DeviceDownload,valid:()->Boolean) {
        viewModelScope.launch(Dispatchers.IO){if(valid())graph.downloads.cancel(scope,row)}
    }
    fun removeDownloads(scope:AccountScope,rows:List<com.soundq.android.data.offline.DeviceDownload>,valid:()->Boolean) {
        viewModelScope.launch(Dispatchers.IO){if(valid())graph.downloads.remove(scope,rows)}
    }
    fun playDownload(scope:AccountScope,row:com.soundq.android.data.offline.DeviceDownload,valid:()->Boolean) {
        if(!valid()||!graph.session.current(scope)||row.status!=com.soundq.android.data.offline.DownloadStatus.Complete||downloads.value.rows.none {it===row})return
        graph.rememberTracks(listOf(row.track));controller.playContext(listOf(row.track),0,localOnly=true)
    }
    /** Admission/pending only, never an ACK from the asynchronous MediaController command. */
    fun enqueueDownload(scope:AccountScope,row:com.soundq.android.data.offline.DeviceDownload,valid:()->Boolean,next:Boolean=false):Boolean {
        if(!valid()||!graph.downloads.ownsComplete(scope,row))return false
        viewModelScope.launch {
            val admitted=withContext(Dispatchers.IO) {valid()&&graph.downloads.validateComplete(scope,row)}
            if(!admitted||!valid()||!graph.downloads.ownsComplete(scope,row))return@launch
            graph.rememberTracks(listOf(row.track))
            controller.enqueue(row.track,next,localOnly=true)
        }
        return true
    }
    fun quickQueueDownload(scope:AccountScope,row:com.soundq.android.data.offline.DeviceDownload,valid:()->Boolean):Boolean =
        enqueueDownload(scope,row,valid,graph.swipeQueuePreferences.state.value.mode==com.soundq.android.data.preferences.SwipeQueue.PlayNext)
    val queueSettings=graph.queueSettings.state
    fun keepQueued(capture:QueueSettingsCapture,value:Boolean,valid:()->Boolean) {
        viewModelScope.launch(Dispatchers.IO) {graph.queueSettings.setKeepQueued(capture,value,valid)}
    }
    fun reloadQueueSettings(valid:()->Boolean) {viewModelScope.launch(Dispatchers.IO) {if(valid())graph.queueSettings.load()}}
    internal val discoverPlace=com.soundq.android.product.discovery.DiscoverPlace()
    val home=graph.home
    fun acquire(work:(() -> Unit)?) {graph.acquisition.schedule(viewModelScope,work)}
    val imports=graph.imports.state
    val importProgress=graph.imports.progress
    /** Immediate lifecycle retirement also fences a blocking read before coroutine cancellation. */
    internal fun importProgressForeground(value:Boolean) {
        graph.imports.progressObservation.visible(value)
    }
    internal fun dismissImportProgress(expected:ImportBatchProgress) {graph.imports.progressObservation.dismiss(expected)}
    internal fun ownsImportProgress(expected:ImportBatchProgress)=graph.imports.progressObservation.owns(expected)
    init {
        viewModelScope.launch(Dispatchers.IO) {
            graph.imports.progressObservation.observe(merge(imports.map {Unit},graph.acquisition.state.map {Unit}))
        }
    }
    val playlists=graph.playlists.state
    fun catalogActions() = com.soundq.android.data.catalog.CatalogActions(graph.catalog) {work -> viewModelScope.launch(Dispatchers.IO) {work()}}
    fun playlistActions() = com.soundq.android.data.playlists.PlaylistActions(graph.playlists) { work -> viewModelScope.launch(Dispatchers.IO) { work() } }
    val playlistMembership=graph.playlistMembership.state
    fun libraryPlaylistActions() = com.soundq.android.data.playlists.LibraryPlaylistActions(graph.playlistMembership) { work -> viewModelScope.launch(Dispatchers.IO) { work() } }
    val playlistManagement=graph.playlistManagement.state
    fun playlistManagementActions() = com.soundq.android.data.playlists.PlaylistManagementActions(graph.playlistManagement) { work -> viewModelScope.launch(Dispatchers.IO) { work() } }
    val playlistOrder=graph.playlistOrder.state
    val queuePlaylist=graph.queuePlaylist.state
    fun playlistOrderActions() = com.soundq.android.data.playlists.PlaylistOrderActions(graph.playlistOrder) { work -> viewModelScope.launch(Dispatchers.IO) { work() } }
    fun queuePlaylistActions() = com.soundq.android.data.playlists.QueuePlaylistActions(graph.queuePlaylist, { work -> viewModelScope.launch(Dispatchers.IO) { work() } }, { playback.value })
    val playlistSourceSync=graph.playlistSync.state
    val playlistBlend=graph.playlistBlend.state
    fun generatePlaylistBlend(capture:com.soundq.android.data.playlists.BlendCapture) {
        val work=graph.playlistBlend.generate(capture) ?: return
        graph.playlistBlend.schedule(viewModelScope,work,Dispatchers.IO)
    }
    fun recoverPlaylistBlend(capture:com.soundq.android.data.playlists.BlendCapture) {
        val work=graph.playlistBlend.recover(capture) ?: return
        graph.playlistBlend.schedule(viewModelScope,work,Dispatchers.IO)
    }
    val playlistDetail=graph.playlistDetail.state

    fun openPlaylist(capture:com.soundq.android.data.playlists.PlaylistListCapture,row:com.soundq.android.data.playlists.PlaylistSummary){
        val current=graph.playlists.captureList() ?: return
        if(!graph.session.current(capture.scope)||current.lifetime!=capture.lifetime||playlists.value.rows.none {it===row})return
        val request=graph.playlistDetail.select(row.id) ?: return
        viewModelScope.launch(Dispatchers.IO){graph.playlistDetail.load(request)}
    }
    fun harmonicWork(work:(()->Unit)?) {if(work!=null)viewModelScope.launch(Dispatchers.IO){work()}}
    fun harmonicQueue(capture:com.soundq.android.data.harmonic.HarmonicResultCapture,selected:()->Boolean):Boolean {
        if(playback.value.connection!=com.soundq.android.playback.PlaybackProjection.Connection.Connected||!com.soundq.android.playback.QueuePolicy.acceptsAppend(playback.value.queue.size,1))return false
        val action=graph.harmonic.queueAction(capture,selected){track->graph.rememberTracks(listOf(track));controller.enqueue(track,false)}?:return false
        return action()
    }
    fun closePlaylistDetail(){graph.harmonic.retire();graph.playlistBlend.leave();graph.playlistDetail.retire()}
    fun retryPlaylistDetail(){
        val id=playlistDetail.value.id ?: return
        val request=graph.playlistDetail.select(id) ?: return
        viewModelScope.launch(Dispatchers.IO){graph.playlistDetail.load(request)}
    }
    fun playPlaylist(capture:com.soundq.android.data.playlists.PlaylistPlaybackCapture,id:TrackId,index:Int=capture.detail.tracks.indices.filter {capture.detail.tracks[it].id==id}.singleOrNull() ?: -1){
        if(capture.detail.tracks.getOrNull(index)?.id!=id)return
        when(val launch=graph.playlistBlend.launchAt(capture,index)) {
            is com.soundq.android.data.playlists.PlaylistLaunch.Plain->{graph.rememberTracks(launch.tracks);controller.playContext(launch.tracks,launch.index,valid={graph.playlistDetail.ownsPlayback(capture)},
                expectedEpoch=capture.scope.epoch, radioToken=graph.radios.playlist(capture.scope,capture.detail)?.token)}
            is com.soundq.android.data.playlists.PlaylistLaunch.Mixed->{
                val token=graph.playlistBlend.reserveStart(launch) ?: return
                controller.playMix(launch.plan,launch.occurrence,token) {accepted->
                    graph.playlistBlend.cancelStart(token)
                    if(!accepted)graph.playlistBlend.playbackRefused(launch)
                }
            }
            com.soundq.android.data.playlists.PlaylistLaunch.Refused->Unit
        }
    }

    fun shufflePlaylist(capture:com.soundq.android.data.playlists.PlaylistPlaybackCapture,id:TrackId) {
        val launch=graph.playlistBlend.launch(capture,id,shuffle=true) as? com.soundq.android.data.playlists.PlaylistLaunch.Plain ?: return
        graph.rememberTracks(launch.tracks);controller.playContext(launch.tracks,launch.index,valid={graph.playlistDetail.ownsPlayback(capture)},
                expectedEpoch=capture.scope.epoch, radioToken=graph.radios.playlist(capture.scope,capture.detail)?.token)
    }
    internal val controller=graph.controller
    val playback=controller.state
    // Keep only the signed-out session revision, never account or file details.
    private val failedLogoutClear=kotlinx.coroutines.flow.MutableStateFlow<Long?>(null)
    internal val logoutClearFailure:kotlinx.coroutines.flow.StateFlow<Long?> = failedLogoutClear
    internal fun dismissLogoutClearFailure(revision:Long) {failedLogoutClear.compareAndSet(revision,null)}
    private var loadedAccount:Pair<String,Long>?=null
    private val mainObserverDispatcher:CoroutineDispatcher=Dispatchers.Main
    private var submitting=false
    val timeline=graph.timeline.state
    init {
        viewModelScope.launch(mainObserverDispatcher) {
            combine(playback,auth) {p,_ -> Triple(graph.session.version(),p.accountEpoch to p.connection,p.timelineSources())}.distinctUntilChanged().collect {(_,admission,sources) ->
                val scope=graph.session.capture()
                if(scope!=null&&scope.epoch==admission.first&&admission.second==PlaybackProjection.Connection.Connected&&sources!=null)withContext(Dispatchers.IO) {
                    graph.timeline.observe(scope,sources)
                }
            }
        }
        viewModelScope.observeAccountState(graph.session) {observation ->
                val state=observation.state
                if(observation.revision!=failedLogoutClear.value)failedLogoutClear.value=null
                mixExchange.retireObsolete()
                if(state is AuthState.SignedIn) {
                    val owner=state.accountId to observation.revision
                    if(loadedAccount!=owner) {loadedAccount=owner;refine(LibraryQuery(),restore=true)}
                } else if(state is AuthState.DeviceOnly) {loadedAccount=null}
                else {loadedAccount=null;graph.retireCatalog()}
        }
    }
    fun submit(email:String,password:String,username:String?) {
        if(submitting)return
        submitting=true
        viewModelScope.launch {
            try {withContext(Dispatchers.IO){graph.api.authenticate(email,password,username)}} finally {submitting=false}
        }
    }
    fun cancelAuth(){graph.session.retire()}
    fun retrySave(){viewModelScope.launch(Dispatchers.IO){graph.session.retrySave()}}
    fun restore(){viewModelScope.launch(Dispatchers.IO){graph.api.restore()}}
    private val onlineRestoreBusy=kotlinx.coroutines.flow.MutableStateFlow<AccountSession.OnlineRestoreTicket?>(null)
    val onlineRestore:kotlinx.coroutines.flow.StateFlow<AccountSession.OnlineRestoreTicket?> = onlineRestoreBusy
    fun goOnline(scope:AccountScope){scheduleOnlineRestore(graph.session,graph.api,scope,viewModelScope,onlineRestoreBusy)}
    fun reconnectSaved(){scheduleOnlineRestore(graph.session,graph.api,null,viewModelScope,onlineRestoreBusy)}
    fun useDeviceDownloads(){
        val intent=graph.session.claimDeviceDownloads() ?: return
        viewModelScope.launch(Dispatchers.IO){graph.session.loadDeviceDownloads(intent)}
    }
    fun discardStore(){viewModelScope.launch(Dispatchers.IO){graph.session.discardRejectedStore()}}
    fun logout(clearTemporary:Boolean=false){
        val cacheClear=if(clearTemporary)graph.temporaryAudio.captureClear() else null
        mixExchange.retire()
        val retired=graph.api.revokeLogout()
        graph.presence.retire();graph.jam.retire()
        graph.localUnlock.retire(graph.session.version())
        controller.pause()
        viewModelScope.launch(Dispatchers.IO){graph.api.finishLogout(retired)}
        if(cacheClear!=null) {
            val revision=retired.intent
            viewModelScope.launch {
                val result=withContext(Dispatchers.IO){graph.temporaryAudio.clear(cacheClear)}
                if(result.failedFiles>0&&graph.session.owns(revision))failedLogoutClear.value=revision
            }
        }
    }
    fun submitImport(view:ImportView,draft:ImportDraft) {
        val receipt=graph.imports.claim(view,draft) ?: return
        viewModelScope.launch(Dispatchers.IO){graph.imports.submit(receipt)}
    }
    internal fun addDiscoveryLink(view:ImportView,source:ImportSource,row:String=source.url,valid:()->Boolean):Boolean =
        submitDiscoveryImport(graph.imports.claimDiscoveryLink(view,source,row,valid))
    private fun submitDiscoveryImport(receipt:ImportSubmission?):Boolean {
        if(receipt==null)return false
        viewModelScope.launch(Dispatchers.IO){graph.imports.submit(receipt)}
            .invokeOnCompletion {graph.imports.abandonDiscoverySubmission(receipt)}
        return true
    }
    fun searchSources(view:com.soundq.android.data.discovery.DiscoveryView,draft:com.soundq.android.data.discovery.DiscoveryDraft,retry:Boolean=false) {
        val request=graph.discovery.claimSearch(view,draft,retry) ?: return
        viewModelScope.launch(Dispatchers.IO){graph.discovery.search(request)}.invokeOnCompletion {graph.discovery.abandonSearch(request)}
    }
    fun selectDiscoveryType(view:com.soundq.android.data.discovery.DiscoveryView,type:com.soundq.android.data.discovery.DiscoveryResultType) {
        val request=graph.discovery.selectType(view,type) ?: return
        viewModelScope.launch(Dispatchers.IO){graph.discovery.search(request)}.invokeOnCompletion {graph.discovery.abandonSearch(request)}
    }
    internal fun retryDiscoveryCatalog(view:com.soundq.android.data.discovery.DiscoveryView,draft:com.soundq.android.data.discovery.DiscoveryDraft,
        type:com.soundq.android.data.discovery.DiscoveryResultType,expected:com.soundq.android.data.discovery.DiscoveryCatalogStatus.Unavailable) {
        val request=graph.discovery.claimCatalogRetry(view,draft,type,expected) ?: return
        viewModelScope.launch(Dispatchers.IO){graph.discovery.search(request)}.invokeOnCompletion {graph.discovery.abandonSearch(request)}
    }
    internal fun continueDiscoveryCatalog(view:com.soundq.android.data.discovery.DiscoveryView,draft:com.soundq.android.data.discovery.DiscoveryDraft,
        type:com.soundq.android.data.discovery.DiscoveryResultType,expected:com.soundq.android.data.discovery.DiscoveryCatalogStatus.Ready) {
        val request=graph.discovery.claimCatalogContinuation(view,draft,type,expected) ?: return
        viewModelScope.launch(Dispatchers.IO){graph.discovery.search(request)}.invokeOnCompletion {graph.discovery.abandonSearch(request)}
    }
    internal fun catalogSearch(request: com.soundq.android.data.discovery.DiscoverySearchRequest?) {
        request ?: return
        viewModelScope.launch(Dispatchers.IO) { graph.discovery.search(request) }
            .invokeOnCompletion { graph.discovery.abandonSearch(request) }
    }
    fun loadReleaseRadar(view:com.soundq.android.data.discovery.DiscoveryView,refresh:Boolean=false,automatic:Boolean=false) {
        loadReleases(graph.discovery.claimRadar(view, refresh, automatic))
    }
    internal fun loadReleases(request: com.soundq.android.data.discovery.RadarRead?) {
        request ?: return
        viewModelScope.launch(Dispatchers.IO){
            try {graph.discovery.loadRadar(request)}finally {graph.discovery.abandonRadar(request)}
        }.invokeOnCompletion {graph.discovery.abandonRadar(request)}
    }
    fun findReleaseSources(view:com.soundq.android.data.discovery.DiscoveryView,page:com.soundq.android.data.discovery.RadarPage,song:com.soundq.android.data.discovery.RadarSong,draft:com.soundq.android.data.discovery.DiscoveryDraft) {
        val request=graph.discovery.claimFindSources(view,page,song,draft)?:return
        viewModelScope.launch(Dispatchers.IO){graph.discovery.findSources(request)?.let {graph.discovery.search(it)}}
    }
    fun submitSourceImport(view:ImportView,choice:com.soundq.android.data.discovery.SourceChoice) {
        graph.imports.prepareSource(view,choice)
    }
    fun confirmSourceImport(view:ImportView,plan:com.soundq.android.data.imports.ImportSourcePlan) {
        submitDiscoveryImport(graph.imports.claimPlannedSource(view,plan))
    }
    fun recoverSourceImport(view:ImportView,receipt:com.soundq.android.data.discovery.SourceImportReceipt) {viewModelScope.launch(Dispatchers.IO){graph.imports.recoverSource(view,receipt)}}
    fun retrySourceImport(view:ImportView,receipt:com.soundq.android.data.discovery.SourceImportReceipt) {viewModelScope.launch(Dispatchers.IO){graph.imports.retrySource(view,receipt)}}
    fun recoverDurableImport(view:ImportView,receipt:com.soundq.android.data.acquisition.IntakeReceipt){viewModelScope.launch(Dispatchers.IO){graph.imports.recoverDurable(view,receipt)}}
    fun retryDurablePublication(view:ImportView,receipt:com.soundq.android.data.acquisition.IntakeReceipt){viewModelScope.launch(Dispatchers.IO){graph.imports.retryDurablePublication(view,receipt)}}
    fun checkImport(view:ImportView){viewModelScope.launch(Dispatchers.IO){graph.imports.check(view)}}
    fun arriveAtImports(view:ImportView){viewModelScope.launch(Dispatchers.IO){graph.imports.arrive(view)}}
    fun recentImports(view:ImportView){viewModelScope.launch(Dispatchers.IO){graph.imports.recent(view)}}
    fun openImportLibrary(view:ImportView,onOpened:(TrackId)->Unit) {
        val selected=imports.value.selected ?: return
        val track=selected.track ?: return
        viewModelScope.launch {
            val accepted=withContext(Dispatchers.IO){graph.imports.openLibrary(view,selected)}
            if(accepted && graph.imports.current(view) && imports.value.selected===selected)onOpened(track)
        }
    }
    fun refine(query:LibraryQuery,restore:Boolean=false){
        val request=graph.library.claimRefinement(query,restore) ?: return
        viewModelScope.launch(Dispatchers.IO){graph.library.executeRefinement(request)}
    }
    fun playLibraryCollection(expected:LibraryState,shuffle:Boolean=false,selected:TrackId?=null,current:()->Boolean) {
        val request=graph.library.claimCollectionPlay(expected,selected,shuffle,current) ?: return
        val intent=controller.captureContextRead()
        viewModelScope.launch {
            try {
                withContext(Dispatchers.IO){graph.library.readCollection(request)}
                if(!intent())return@launch
                val consumer=coroutineContext.job
                var delivery:CompletableDeferred<Unit>?=null
                graph.library.startCollection(request,holdForDelivery=true) {tracks,index->
                    when {
                        !com.soundq.android.playback.QueuePolicy.acceptsContext(tracks.size)->"This collection exceeds the current playback capacity. Nothing was started."
                        playback.value.connection!=PlaybackProjection.Connection.Connected->"Player is not connected. Try again."
                        else->{
                            val settled=CompletableDeferred<Unit>().also {delivery=it}
                            graph.rememberTracks(tracks)
                            controller.playContext(tracks,index,valid={consumer.isActive&&graph.library.collectionPlaybackCurrent(request)},delivery=settled,selection=intent.selection)
                            null
                        }
                    }
                }
                // The large-context adapter returns before the service consumes its source guard.
                delivery?.await()
            }finally {graph.library.abandonCollection(request)}
        }.invokeOnCompletion {graph.library.abandonCollection(request)}
    }
    fun loadMore(){viewModelScope.launch(Dispatchers.IO){graph.library.loadMore()}}
    fun loadMore(expected:LibraryState,current:()->Boolean) {
        val request=graph.library.claimNextPage(expected,current) ?: return
        viewModelScope.launch(Dispatchers.IO) {
            try {graph.library.executeNextPage(request)}
            finally {graph.library.abandonNextPage(request)}
        }.invokeOnCompletion {graph.library.abandonNextPage(request)}
    }
    fun retryLibraryPage(expected:LibraryState,current:()->Boolean) {
        val request=graph.library.claimPageRetry(expected,current) ?: return
        viewModelScope.launch(Dispatchers.IO) {
            try {graph.library.executeNextPage(request)}finally {graph.library.abandonNextPage(request)}
        }.invokeOnCompletion {graph.library.abandonNextPage(request)}
    }
    fun like(track:Track){viewModelScope.launch(Dispatchers.IO){graph.library.like(track)}}
    internal suspend fun completeLibraryProjection(expected:LibraryState) {
        if(library.value!==expected || expected.loading || expected.error!=null || expected.completeProjection || expected.projectionError)return
        val shared=if(expected.query.liked || expected.query.collection!=null)null else
            graph.library.capturePlayback(expected.rows,0)?.takeIf {it.validPages}
        if(shared!=null && graph.library.preparedPlayback(shared)==null) {
            val scan=viewModelScope.scanLibrary(shared,null,projection=true)
            try {scan.result.await()} finally {scan.leaveProjection()}
        }
        withContext(Dispatchers.IO){graph.library.completeProjection(expected,shared)}
    }
    // Main owns the in-flight read only. The repository owns the verified metadata;
    // neither a warm read nor a completed Deferred is permission to start playback.
    private class LibraryScan(val source:Any, private var command:(()->Boolean)?,projection:Boolean) {
        val result=CompletableDeferred<List<Track>?>()
        // Pause retires a tap, not a mixed browse waiting for the same metadata.
        private var projections=if(projection)1 else 0
        @Synchronized fun current()=!result.isCompleted && (projections>0 || command?.invoke()!=false)
        @Synchronized fun join(projection:Boolean):Boolean {
            if(!current())return false
            if(projection)projections++
            return true
        }
        @Synchronized fun leaveProjection(){projections--}
        // captureContextRead retires the previous command. IO must see either the
        // old live command or its replacement, never the gap between the two.
        @Synchronized fun select(controller:ControllerProjection):ControllerProjection.ContextRead {
            val join=current()
            val next=controller.captureContextRead()
            if(join && next())command=next // A rejected tap cannot cancel passive browsing.
            return next
        }
    }
    private var libraryScan:LibraryScan?=null
    private class RowStart(val source:Any,val index:Int,var current:()->Boolean)
    private var rowStart:RowStart?=null

    init {
        viewModelScope.launch(Dispatchers.Main) {
            var attempted:Any?=null
            library.collect {shown->
                if(shown.loading || shown.error!=null || shown.query.liked || shown.query.collection!=null)return@collect
                val capture=graph.library.capturePlayback(shown.rows,0) ?: return@collect
                if(!capture.validPages)return@collect
                val ready=graph.library.preparedPlayback(capture)
                if(ready!=null) {
                    // Pagination can finish before a speculative GET. Wake the tap only
                    // for this same, now fully validated contiguous source.
                    libraryScan?.takeIf {it.source===capture.source}?.result?.complete(ready)
                } else if(attempted!==capture.source) {
                    attempted=capture.source
                    scanLibrary(capture,null)
                }
            }
        }
    }

    private fun CoroutineScope.scanLibrary(capture:LibraryRepository.PlaybackCapture,command:(()->Boolean)?,projection:Boolean=false):LibraryScan {
        val pending=libraryScan
        if(pending!=null && pending.source===capture.source && pending.join(projection))return pending
        val scan=LibraryScan(capture.source,command,projection)
        libraryScan=scan
        launch(start=CoroutineStart.UNDISPATCHED) {
            var rows:List<Track>?=null
            try {
                rows=withContext(Dispatchers.IO) {
                    graph.library.playbackRows(capture,playbackPage) {isActive && scan.current()}
                }
            } catch(failure:CancellationException) {throw failure}
            catch(_:Exception) { /* Speculation is silent. Only a current tap reports a refusal. */ }
            finally {
                if(libraryScan===scan)libraryScan=null
                scan.result.complete(rows ?: graph.library.preparedPlayback(capture))
            }
        }
        return scan
    }

    fun play(index:Int, expectedRows:List<Track> = library.value.rows){
        if(!viewModelScope.isActive)return
        val capture=graph.library.capturePlayback(expectedRows,index) ?: return
        rowStart?.let {if(it.source===capture.source && it.index==index && it.current())return}
        val intent=libraryScan?.takeIf {it.source===capture.source}?.select(controller) ?: controller.captureContextRead()
        if(!intent())return
        val end = graph.listeningPreferences.state.value
        // Only an unfiltered Library tap starts instant song radio. A filter is
        // an explicit listening context, including its not-yet-visible pages.
        if (capture.wholeLibrary && end.ready && !end.error && end.mode.radioSources != null &&
            graph.session.remoteCurrent(capture.scope) && graph.library.ownsPlayback(capture)) {
            val track = expectedRows[index]
            if (controller.keepPlayingLibraryContext(capture, listOf(track), radio = true)) return
            val page = graph.radios.library(capture.scope, track.id)
            graph.rememberTracks(listOf(track))
            controller.playContext(listOf(track), 0, valid = { graph.library.ownsPlayback(capture) &&
                graph.listeningPreferences.state.value === end }, expectedEpoch = capture.scope.epoch, radioToken = page.token)
            return
        }
        val request=RowStart(capture.source,index,intent)
        rowStart=request
        viewModelScope.launch {
            try {
                val rows=if(!capture.validPages)null else graph.library.preparedPlayback(capture) ?: scanLibrary(capture,intent).result.await()
                if(!intent()||!graph.library.ownsPlayback(capture))return@launch
                if(rows==null){controller.contextReadRefused {intent()&&graph.library.ownsPlayback(capture)};return@launch}
                if(controller.keepPlayingLibraryContext(capture,rows))return@launch
                val consumer=coroutineContext.job
                val delivery=CompletableDeferred<Unit>()
                synchronized(graph.session) {
                    if(!graph.session.remoteCurrent(capture.scope))return@launch
                    graph.rememberTracks(rows)
                }
                if(!intent())return@launch
                controller.playContext(rows,index,valid={consumer.isActive&&graph.library.ownsPlayback(capture)},
                    delivery=delivery,expectedEpoch=capture.scope.epoch,selection=intent.selection,
                    wholeLibrary=capture.wholeLibrary)
                if(!delivery.isCompleted) {
                    request.current=graph.contextStarts.captureDelivery()
                    delivery.await()
                }
            } finally {if(rowStart===request)rowStart=null}
        }
    }
    /** Library row intent uses its original acknowledged account/query, never a fresh session. */
    fun likeLibrary(capture:com.soundq.android.data.playlists.LibraryTrackCapture,valid:()->Boolean):Boolean {
        if(!valid()||!graph.library.owns(capture))return false
        val offer=graph.library.offerLike(capture.scope,capture.track.id) ?: return false
        val receipt=graph.library.claimLike(offer) ?: return false
        viewModelScope.launch(Dispatchers.IO) {
            try {if(valid()&&graph.library.owns(capture))graph.library.executeLike(receipt)}
            finally {graph.library.abandonLike(receipt)}
        }.invokeOnCompletion {graph.library.abandonLike(receipt)}
        return true
    }
    /** True means admitted, not an acknowledged queue effect. MediaController remains sole writer. */
    fun enqueueLibrary(capture:com.soundq.android.data.playlists.LibraryTrackCapture,valid:()->Boolean,next:Boolean=false):Boolean {
        if(!valid()||!graph.library.owns(capture))return false
        graph.rememberTracks(listOf(capture.track))
        if(!valid()||!graph.library.owns(capture))return false
        controller.enqueue(capture.track,next)
        return true
    }
    fun quickQueueLibrary(capture:com.soundq.android.data.playlists.LibraryTrackCapture,valid:()->Boolean):Boolean =
        enqueueLibrary(capture,valid,graph.swipeQueuePreferences.state.value.mode==com.soundq.android.data.preferences.SwipeQueue.PlayNext)
    fun quickQueuePlaylist(capture:com.soundq.android.data.playlists.PlaylistPlaybackCapture,index:Int,track:Track,valid:()->Boolean):Boolean {
        if(!valid())return false
        return graph.playlistDetail.queue(capture,index,track) {original->
            if(valid()) {graph.rememberTracks(listOf(original));controller.enqueue(original,graph.swipeQueuePreferences.state.value.mode==com.soundq.android.data.preferences.SwipeQueue.PlayNext)}
        }
    }
    fun homeQueue(route:com.soundq.android.data.home.HomeRoute,section:com.soundq.android.data.home.HomeSection,rows:Any,entry:com.soundq.android.data.home.HomeEntry,eventId:Long?=null):()->Unit =
        home.queueAction(route,section,rows,entry,eventId) {original->graph.rememberTracks(listOf(original));controller.enqueue(original,graph.swipeQueuePreferences.state.value.mode==com.soundq.android.data.preferences.SwipeQueue.PlayNext)}
    fun enqueue(track:Track,next:Boolean){if(graph.session.capture()==null||library.value.rows.none {it===track})return;graph.rememberTracks(listOf(track));controller.enqueue(track,next)}
    fun loadHome(route:com.soundq.android.data.home.HomeRoute,section:com.soundq.android.data.home.HomeSection,expected:Any?=null,append:Boolean=false,query:com.soundq.android.data.home.HistoryQuery?=null) {
        if(section==com.soundq.android.data.home.HomeSection.History) {
            val request=home.claimHistory(route,expected as? com.soundq.android.data.home.HistoryReadState,append,query) ?: return
            viewModelScope.launch(Dispatchers.IO) {
                try {home.executeHistory(request)}finally {home.abandonHistory(request)}
            }.invokeOnCompletion {home.abandonHistory(request)}
        } else if(section==com.soundq.android.data.home.HomeSection.Recent) {
            val request=home.claimRecent(route,expected as? com.soundq.android.data.home.HomeReadState,append) ?: return
            viewModelScope.launch(Dispatchers.IO) {
                try {home.executeRecent(request)}finally {home.abandonRecent(request)}
            }.invokeOnCompletion {home.abandonRecent(request)}
        } else viewModelScope.launch(Dispatchers.IO){home.load(route,section,expected,append)}
    }
    fun homePlay(route:com.soundq.android.data.home.HomeRoute,section:com.soundq.android.data.home.HomeSection,rows:Any,entry:com.soundq.android.data.home.HomeEntry,eventId:Long?=null):()->Unit =
        home.playActionWithSource(route,section,rows,entry,eventId) {tracks,index,valid -> graph.rememberTracks(tracks);controller.playContext(tracks,index,valid=valid)}
    override fun onCleared(){graph.imports.progressObservation.visible(false);mixExchange.retire();super.onCleared()}
}
