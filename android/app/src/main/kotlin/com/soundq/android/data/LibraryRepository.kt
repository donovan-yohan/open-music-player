package com.soundq.android.data

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.future.await
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import com.soundq.android.data.playlists.LibraryTrackCapture
import com.soundq.android.playback.QueuePolicy

data class LibraryState(val query: LibraryQuery = LibraryQuery(), val rows: List<Track> = emptyList(), val total: Int? = null, val loading: Boolean = false, val error: SafeFailure.Reason? = null, val mutations: Map<TrackId,MutationOutcome> = emptyMap(), val analysis:Map<TrackId,LibraryAnalysisFacts> = emptyMap(), val nextOffset:Int=0, val endReached:Boolean=false, val pageRevision:Long=0, val failedAppend:Boolean=false, val sortError:Boolean=false, val collectionLoading:Boolean=false, val collectionError:String?=null,val completeProjection:Boolean=false,val projectionError:Boolean=false)
/** One account-bound acknowledgement and mutation owner for rows and system controls. */
class LibraryRepository(val session: AccountSession, private val fetch: (AccountScope,LibraryQuery,Int)->LibraryPage, private val mutate: (AccountScope,TrackId,Boolean)->Unit) {
    private var sortStore:LibrarySortStore?=null
    constructor(session:AccountSession,fetch:(AccountScope,LibraryQuery,Int)->LibraryPage,mutate:(AccountScope,TrackId,Boolean)->Unit,sortStore:LibrarySortStore):this(session,fetch,mutate){this.sortStore=sortStore}
    class RefinementRequest internal constructor(internal val owner:LibraryRepository,internal val scope:AccountScope,internal val query:LibraryQuery,internal val version:Long,internal val restore:Boolean) {internal var entered=false}
    class CollectionRequest internal constructor(internal val owner:LibraryRepository,internal val scope:AccountScope,internal val expected:LibraryState,internal val lifetime:Long,internal val mutation:Long,internal val selected:TrackId?,internal val shuffle:Boolean,internal val current:()->Boolean) {internal var entered=false;internal var started=false;internal var result:List<Track>?=null}
    private var pendingCollection:CollectionRequest?=null
    private var sortScope:AccountScope?=null
    private var acceptedSort=LibrarySortChoice()
    private var sortReadable=false
    private var pendingRefinement:RefinementRequest?=null
    class LikeView internal constructor(val scope:AccountScope,val track:Track,val revision:Long,val outcome:MutationOutcome?)
    class LikeOffer internal constructor(internal val view:LikeView)
    private data class LikeReadback(val mutation:Long,val rows:List<Track>,val target:LikeView)
    class LikeReceipt internal constructor(internal val offer:LikeOffer,internal val lifetime:Long,internal val query:LibraryQuery) {internal var entered=false}
    class PageRequest internal constructor(internal val owner:LibraryRepository,internal val scope:AccountScope,internal val expected:LibraryState,internal val version:Long,internal val loading:LibraryState,internal val current:()->Boolean) {internal var entered=false}
    private val mutable=MutableStateFlow(LibraryState())
    val state: StateFlow<LibraryState> = mutable
    private val likeChanges=MutableStateFlow(0L)
    val likeRevision:StateFlow<Long> = likeChanges
    private val acknowledged=mutableMapOf<TrackId,LikeView>()
    private val mutations=mutableMapOf<TrackId,LikeReceipt>()
    internal var beforeImportPage:((Int)->Unit)?=null
    private var generation=0L
    private var queryLifetime=0L
    private var acceptedScope:AccountScope?=null
    private var mutationRevision=0L
    private var paginationSerial=0L
    private var pendingPage:PageRequest?=null
    private fun pageAnalysis(page:LibraryPage)=page.analysis.filterKeys {id->page.tracks.any {it.id==id}}
    private fun changed(){likeChanges.value++}
    private fun same(a:AccountScope,b:AccountScope)=a.owner===b.owner&&a.epoch==b.epoch&&a.accountId==b.accountId
    /** Capture the acknowledged account and exact row set, never a new account at invocation. */
    fun playAction(expectedRows:List<Track>,index:Int,play:(List<Track>,Int)->Unit):()->Unit {
        val captured=synchronized(this) {acceptedScope to queryLifetime}
        return action@{
            synchronized(this) {
                val scope=captured.first ?: return@action
                val state=mutable.value
                if(!session.remoteCurrent(scope)||queryLifetime!=captured.second||state.rows!==expectedRows||state.loading||state.error!=null||index !in expectedRows.indices)return@action
                play(expectedRows,index)
            }
        }
    }
    class PlaybackCapture internal constructor(
        val scope:AccountScope, val query:LibraryQuery, val selected:Int, internal val prefix:List<Track>,
        internal val lifetime:Long, internal val mutation:Long, internal val source:Any, internal val total:Int,
        internal val validPages:Boolean,
    ) {
        internal val wholeLibrary = query.text.isBlank() && query.genre.isBlank() &&
            !query.liked && query.verified == null && query.collection == null
    }
    // One metadata receipt, never a queue. Only an exact, contiguous browse append can
    // extend the same source. A same-value refresh still retires the previous receipt.
    private var playbackSource=Any()
    private var playbackBytes:Long?=null
    private class Prepared(val rows:List<Track>,val analysis:Map<TrackId,LibraryAnalysisFacts>)
    private var prepared:Prepared?=null
    private fun retirePlayback() {playbackSource=Any();prepared=null}

    // Every installed row has a UUID, even before title/artist add any bytes.
    private val occurrenceTemplate="00000000-0000-0000-0000-000000000000"
    private val minimumBytes=QueuePolicy.metadataBytes(occurrenceTemplate,"","")
    private fun metadataBytes(rows:List<Track>,initial:Long=0):Long? {
        var bytes=initial
        for(track in rows) {
            val row=QueuePolicy.metadataBytes(occurrenceTemplate,track.title,track.artist)
            if(row>500_000 || track.durationMs !in 0..604800000L)return null
            bytes+=row
            if(bytes>QueuePolicy.MAX_METADATA_BYTES)return null
        }
        return bytes
    }

    /** Browse may hide raw duplicates or omissions. Neither endReached nor a displayed
     * count alone certifies that every raw member was admitted in the original order. */
    private fun publishPage(next:LibraryState,page:LibraryPage,offset:Int=0,extendsBrowse:Boolean=offset>0) {
        val prior=mutable.value
        val valid=QueuePolicy.acceptsContext(page.total) && page.total*minimumBytes<=QueuePolicy.MAX_METADATA_BYTES && page.offset==offset &&
            (offset==0 || prior.rows.size==offset && prior.total==page.total && playbackBytes!=null) &&
            (next.completeProjection || page.limit in 1..500 && page.tracks.size<=page.limit) &&
            page.scannedIds==page.tracks.map {it.id.value} && page.scannedIds.toSet().size==page.tracks.size &&
            next.rows.size==offset+page.tracks.size && next.rows.size<=page.total &&
            (!next.endReached || next.rows.size==page.total)
        playbackBytes=if(valid)metadataBytes(page.tracks,if(offset==0)0 else checkNotNull(playbackBytes)) else null
        val priorRows=prepared?.rows
        if(!extendsBrowse || playbackBytes==null || priorRows!=null && priorRows.subList(offset,next.rows.size)!=page.tracks)retirePlayback()
        if(playbackBytes!=null && next.rows.size==page.total)prepared=Prepared(next.rows,next.analysis)
        mutable.value=next
    }

    /** An append fetch does not withdraw the acknowledged prefix. This is a
     * playback-only right. Edits and collection actions still need settled rows. */
    private fun rowPlaybackAllowed(state:LibraryState):Boolean {
        if(state.error!=null && !state.failedAppend)return false
        if(!state.loading)return true
        val append=pendingPage ?: return false
        return ownsPage(append) && append.expected.rows===state.rows && append.expected.query==state.query
    }
    @Synchronized fun capturePlayback(rows:List<Track>,index:Int):PlaybackCapture? {
        val scope=acceptedScope ?: return null
        val state=mutable.value
        if(!session.remoteCurrent(scope)||!rowPlaybackAllowed(state)||state.rows!==rows||index !in rows.indices||
            mutations.values.any {same(it.offer.view.scope,scope)})return null
        return PlaybackCapture(scope,state.query,index,rows,queryLifetime,mutationRevision,playbackSource,state.total ?: return null,playbackBytes!=null)
    }
    @Synchronized fun ownsPlayback(c:PlaybackCapture)=playbackSource===c.source && session.remoteCurrent(c.scope) &&
        queryLifetime==c.lifetime && mutationRevision==c.mutation && rowPlaybackAllowed(mutable.value)

    @Synchronized internal fun preparedPlayback(c:PlaybackCapture):List<Track>? =
        if(ownsPlayback(c) && c.validPages)prepared?.rows ?: c.prefix.takeIf {it.size==c.total} else null

    fun playback(c:PlaybackCapture,current:()->Boolean={true}):Pair<List<Track>,Int>? =
        playbackRows(c,{scope,query,offset,_->fetch(scope,query,offset)},current)?.let {it to c.selected}

    /** An offset API has no snapshot token. A partial browse needs an independent
     * complete scan, including the overlap proving that the chosen prefix still agrees. */
    internal fun playbackRows(c:PlaybackCapture,read:(AccountScope,LibraryQuery,Int,()->Boolean)->LibraryPage,
        current:()->Boolean):List<Track>? {
        fun live()=current() && ownsPlayback(c)
        if(!live())return null
        require(c.validPages && QueuePolicy.acceptsContext(c.total))
        preparedPlayback(c)?.let {return it}
        val tracks=ArrayList<Track>()
        val facts=mutableMapOf<TrackId,LibraryAnalysisFacts>()
        val scanned=HashSet<Long>()
        var bytes=0L
        while(tracks.size<c.total) {
            if(!live())return null
            val offset=tracks.size
            val page=read(c.scope,c.query,offset,::live)
            if(!live())return null
            require(page.offset==offset && page.total==c.total && page.limit in 1..500)
            require(page.tracks.size in 1..minOf(page.limit,c.total-offset))
            require(page.scannedIds==page.tracks.map {it.id.value} && page.scannedIds.all {scanned.add(it)})
            bytes=requireNotNull(metadataBytes(page.tracks,bytes))
            page.tracks.forEach {track->page.analysis[track.id]?.let {facts[track.id]=it}}
            tracks.addAll(page.tracks)
        }
        require(tracks.subList(0,c.prefix.size)==c.prefix)
        return synchronized(this) {
            if(!live())return null
            val shown=mutable.value.rows
            if(tracks.subList(0,shown.size)!=shown)return null // conflicting append during this scan
            prepared?.rows ?: tracks.toList().also {prepared=Prepared(it,facts)}
        }
    }
    /** Read-only presentation ownership. A new account must not relabel a retired row set. */
    @Synchronized fun projectionScope(expected:LibraryState):AccountScope? = acceptedScope?.takeIf {mutable.value===expected&&session.current(it)}
    /** Complete bounded acknowledged corpus for mixed client-side ordering; never bless a prefix. */
    fun completeProjection(expected:LibraryState,shared:PlaybackCapture?=null) {
        val capture=synchronized(this) {
            val scope=acceptedScope ?: return
            if(mutable.value!==expected||expected.loading||expected.error!=null||expected.completeProjection||expected.projectionError||!session.remoteCurrent(scope))return
            Triple(scope,queryLifetime,mutationRevision)
        }
        fun valid()=synchronized(this){mutable.value===expected&&queryLifetime==capture.second&&mutationRevision==capture.third&&session.remoteCurrent(capture.first)&&
            (shared==null || ownsPlayback(shared))}
        try {
            // Ordinary mixed browsing joins the validated read. A failed read is not
            // permission to replay the whole query through the smaller browse pages.
            val page=if(shared==null)readBoundedLibraryCorpus(capture.first,expected.query,fetch,::valid) else synchronized(this) {
                if(!valid() || expected.query.liked || expected.query.collection!=null)return
                val rows=checkNotNull(preparedPlayback(shared))
                LibraryPage(rows,rows.size,rows.size,0,analysis=prepared?.analysis ?: expected.analysis)
            }
            synchronized(this) {if(valid()) {
                // A complete mixed projection may finish ahead of the playback scan.
                // Keep the original row objects only when it proves the entire prefix.
                val extendsBrowse=playbackBytes!=null && !expected.query.liked && expected.query.collection==null &&
                    page.total==expected.total && page.tracks.subList(0,expected.rows.size)==expected.rows
                val rows=if(extendsBrowse)expected.rows+page.tracks.subList(expected.rows.size,page.total) else page.tracks
                observe(capture.first,rows,true)
                publishPage(expected.copy(rows=rows,total=page.total,analysis=page.analysis,nextOffset=page.total,endReached=true,
                    completeProjection=true,pageRevision=++paginationSerial),page,extendsBrowse=extendsBrowse)
            }}
        }catch(_:Exception){synchronized(this){if(valid())mutable.value=expected.copy(projectionError=true)}}
    }
    @Synchronized fun captureTrack(track: Track): LibraryTrackCapture? {
        val s=mutable.value;val scope=acceptedScope ?: return null
        if(!session.current(scope)||s.loading||s.error!=null||s.rows.none {it===track})return null
        return LibraryTrackCapture(scope,track,queryLifetime)
    }
    @Synchronized fun owns(capture:LibraryTrackCapture):Boolean=session.current(capture.scope)&&queryLifetime==capture.lifetime&&
        !mutable.value.loading&&mutable.value.error==null&&mutable.value.rows.any {it===capture.track}
    @Synchronized fun likeView(scope:AccountScope,id:TrackId):LikeView? = acknowledged[id]?.takeIf {session.remoteCurrent(scope)&&same(it.scope,scope)}
    @Synchronized fun offerLike(scope:AccountScope,id:TrackId):LikeOffer? {
        val view=likeView(scope,id) ?: return null
        if(view.track.liked==null||view.outcome in setOf(MutationOutcome.Pending,MutationOutcome.Uncertain,MutationOutcome.ReadbackFailed)||mutations[id]?.let {session.current(it.offer.view.scope)}==true)return null
        return LikeOffer(view)
    }
    /** Consume immutable intent before the caller schedules IO. Query refinement cannot release this lock. */
    @Synchronized fun claimLike(offer:LikeOffer):LikeReceipt? {
        val v=offer.view;val id=v.track.id
        if(!session.remoteCurrent(v.scope)||acknowledged[id]!==v||v.track.liked==null||v.outcome in setOf(MutationOutcome.Pending,MutationOutcome.Uncertain,MutationOutcome.ReadbackFailed)||mutations[id]?.let {session.current(it.offer.view.scope)}==true)return null
        val receipt=LikeReceipt(offer,queryLifetime,mutable.value.query)
        mutations[id]=receipt;generation++;retirePlayback()
        acknowledged[id]=LikeView(v.scope,v.track,++likeChanges.value,MutationOutcome.Pending)
        mutable.value=mutable.value.copy(loading=false,mutations=mutable.value.mutations+(id to MutationOutcome.Pending))
        return receipt
    }
    /** Completion can release only this never-entered claim, never a possibly dispatched write. */
    @Synchronized fun abandonLike(receipt:LikeReceipt) {
        val v=receipt.offer.view;val id=v.track.id
        if(mutations[id]!==receipt||receipt.entered)return
        mutations.remove(id)
        if(session.remoteCurrent(v.scope)) {
            acknowledged[id]?.takeIf {same(it.scope,v.scope)}?.let {acknowledged[id]=LikeView(v.scope,it.track,likeChanges.value+1,v.outcome)}
            mutable.value=mutable.value.copy(mutations=mutable.value.mutations-id)
            changed()
        }
    }
    private fun accepts(receipt:LikeReceipt)=session.remoteCurrent(receipt.offer.view.scope)&&mutations[receipt.offer.view.track.id]===receipt
    private fun observe(scope:AccountScope,rows:List<Track>,explicit:Boolean=false) {
        rows.forEach {track ->
            val old=acknowledged[track.id]?.takeIf {same(it.scope,scope)}
            val pending=mutations[track.id]?.takeIf {accepts(it)}
            val outcome=if(pending!=null)MutationOutcome.Pending else if(explicit)null else old?.outcome
            acknowledged[track.id]=LikeView(scope,track,likeChanges.value+1,outcome)
        }
        changed()
    }
    fun refine(query:LibraryQuery) {claimRefinement(query)?.let(::executeRefinement)}
    fun restore(){claimRefinement(LibraryQuery(),restore=true)?.let(::executeRefinement)}
    /** Claim before dispatch so an old scheduled refinement cannot capture a replacement account. */
    @Synchronized fun claimRefinement(query:LibraryQuery,restore:Boolean=false):RefinementRequest? {
        val scope=session.capture() ?: run {retire();return null}
        generation++;queryLifetime++;pendingPage=null;pendingCollection=null;retirePlayback()
        mutable.value=LibraryState(query=mutable.value.query,loading=true)
        return RefinementRequest(this,scope,query,generation,restore).also {pendingRefinement=it}
    }
    fun executeRefinement(request:RefinementRequest) {
        val query=synchronized(this) {
            if(request.owner!==this||request.entered||pendingRefinement!==request||generation!=request.version||!session.remoteCurrent(request.scope))return
            request.entered=true
            val scope=request.scope
            var error=false
            if(sortScope?.let {same(it,scope)}!=true) {
                acceptedSort=LibrarySortChoice();sortReadable=false;sortScope=scope
                try {acceptedSort=sortStore?.load(session.endpoint.identity,scope.accountId) ?: acceptedSort;sortReadable=true}
                catch(_:Exception){error=true}
            }
            var requested=if(request.restore)request.query.copy(sort=acceptedSort.sort,ascending=acceptedSort.ascending)else request.query
            val choice=LibrarySortChoice(requested.sort,requested.ascending)
            if(choice!=acceptedSort) {
                try {
                    check(sortReadable)
                    sortStore?.save(session.endpoint.identity,scope.accountId,choice) {session.remoteCurrent(scope)&&generation==request.version}
                    acceptedSort=choice
                }catch(_:Exception){error=true;requested=requested.copy(sort=acceptedSort.sort,ascending=acceptedSort.ascending)}
            }
            if(!session.remoteCurrent(scope)||generation!=request.version)return
            mutable.value=LibraryState(query=requested,loading=true,sortError=error||!sortReadable)
            requested
        }
        read(request.scope,query,0,request.version)
    }
    /** Exact collection reads materialize all eligible members before exposing rows or totals. */
    private fun fetchPage(scope:AccountScope,query:LibraryQuery,offset:Int,pageFetch:((AccountScope,LibraryQuery,Int)->LibraryPage)?=null,
        current:()->Boolean={true}):LibraryPage =
        if(query.collection==null)(pageFetch ?: fetch)(scope,query,offset) else {
            check(offset==0)
            readLibraryCorpus(scope,query,pageFetch ?: fetch) {(pageFetch!=null||session.remoteCurrent(scope))&&current()}
        }
    @Synchronized fun claimCollectionPlay(expected:LibraryState,selected:TrackId?=null,shuffle:Boolean=false,current:()->Boolean):CollectionRequest? {
        val scope=acceptedScope ?: return null
        if(mutable.value!==expected||expected.loading||expected.error!=null||expected.collectionLoading||!current()||!session.remoteCurrent(scope)||
            (selected!=null&&expected.rows.none {it.id==selected})||mutations.isNotEmpty())return null
        return CollectionRequest(this,scope,expected,queryLifetime,mutationRevision,selected,shuffle,current).also {
            pendingCollection=it;mutable.value=expected.copy(collectionLoading=true,collectionError=null)
        }
    }
    private fun ownsCollection(request:CollectionRequest)=request.owner===this&&pendingCollection===request&&session.remoteCurrent(request.scope)&&
        queryLifetime==request.lifetime&&mutationRevision==request.mutation&&mutable.value.rows===request.expected.rows&&!mutable.value.loading&&mutations.isEmpty()&&request.current()
    /** Source validity survives successful pending-request consumption. It never owns transport intent. */
    @Synchronized fun collectionPlaybackCurrent(request:CollectionRequest):Boolean =
        request.owner===this && request.entered && request.result!=null && session.remoteCurrent(request.scope) &&
        queryLifetime==request.lifetime && mutationRevision==request.mutation && mutable.value.rows===request.expected.rows &&
        !mutable.value.loading && mutations.isEmpty() && request.current()
    fun readCollection(request:CollectionRequest) {
        synchronized(this){if(request.entered||!ownsCollection(request))return;request.entered=true}
        try {
            val rows=readLibraryCorpus(request.scope,request.expected.query,fetch) {synchronized(this){ownsCollection(request)}}.tracks
            synchronized(this){if(ownsCollection(request))request.result=if(request.shuffle)rows.shuffled()else rows}
        }catch(e:Exception){synchronized(this){if(ownsCollection(request)){
            pendingCollection=null
            mutable.value=mutable.value.copy(collectionLoading=false,collectionError=(e as? SafeFailure)?.reason?.message ?: "Could not load collection")
        }}}
    }
    /** Main-thread consumer invokes the existing canonical start, never partial rows. */
    @Synchronized fun startCollection(request:CollectionRequest,holdForDelivery:Boolean=false,start:(List<Track>,Int)->String?) {
        if(request.started||!ownsCollection(request))return
        val rows=request.result ?: return
        val index=if(request.selected==null)0 else rows.indexOfFirst {it.id==request.selected}
        request.started=true
        val error=if(rows.isEmpty())"No matching tracks" else if(index<0)"Selected track is no longer in this collection" else start(rows,index)
        if(pendingCollection===request&&(!holdForDelivery||error!=null)) {
            pendingCollection=null;mutable.value=mutable.value.copy(collectionLoading=false,collectionError=error)
        }
    }
    @Synchronized fun abandonCollection(request:CollectionRequest) {
        if(pendingCollection!==request)return
        pendingCollection=null;mutable.value=mutable.value.copy(collectionLoading=false)
    }
    fun revealImported(track:TrackId,current:()->Boolean):Boolean {
        val scope=session.capture() ?: return false
        val query=LibraryQuery()
        val version=synchronized(this){if(!current())return false;generation++;queryLifetime++;retirePlayback();pendingPage=null;mutable.value=LibraryState(query=query,loading=true);generation}
        try {
            var offset=0;beforeImportPage?.invoke(offset)
            while(current()&&session.current(scope)) {
                if(synchronized(this){generation!=version})return false
                read(scope,query,offset,version)
                synchronized(this) {
                    if(!current()||!session.current(scope)||generation!=version)return false
                    val accepted=mutable.value
                    if(accepted.loading||accepted.error!=null)return false
                    if(accepted.rows.any {it.id==track})return true
                    if(accepted.endReached||accepted.nextOffset<=offset)return false
                    offset=accepted.nextOffset;mutable.value=accepted.copy(loading=true)
                }
                beforeImportPage?.invoke(offset)
            }
            return false
        } finally {synchronized(this){if(generation==version)mutable.value=mutable.value.copy(loading=false)}}
    }
    fun loadMore() {
        if(session.capture()==null)return retire()
        val expected=state.value
        // Compatibility for an explicitly cancelled import reveal before its first fetch.
        if(expected.total==null&&!expected.loading&&expected.error==null)return refine(expected.query)
        claimNextPage(expected){true}?.let(::executeNextPage)
    }

    /** Claim the displayed acknowledgement before scheduling IO. Never capture a later account/query. */
    @Synchronized fun claimNextPage(expected:LibraryState,current:()->Boolean):PageRequest? = claimPage(expected,current,false)
    /** Explicit recovery only. Automatic near-bottom reads still stop on failure. */
    @Synchronized fun claimPageRetry(expected:LibraryState,current:()->Boolean):PageRequest? = claimPage(expected,current,true)
    private fun claimPage(expected:LibraryState,current:()->Boolean,retry:Boolean):PageRequest? {
        val scope=acceptedScope ?: return null
        val eligibleError=if(retry)expected.error!=null&&expected.failedAppend else expected.error==null
        if(!current()||!session.remoteCurrent(scope)||mutable.value!==expected||expected.loading||!eligibleError||expected.endReached||expected.total==null||expected.nextOffset>=expected.total)return null
        val loading=expected.copy(loading=true,error=null,failedAppend=false)
        return PageRequest(this,scope,expected,++generation,loading,current).also {pendingPage=it;mutable.value=loading}
    }
    private fun ownsPage(request:PageRequest)=request.owner===this&&pendingPage===request&&generation==request.version&&session.remoteCurrent(request.scope)
    fun executeNextPage(request:PageRequest) {
        val admitted=synchronized(this) {
            if(request.entered)return
            if(!ownsPage(request)||!request.current())false else {request.entered=true;true}
        }
        if(!admitted){abandonNextPage(request);return}
        try {
            read(request.scope,request.expected.query,request.expected.nextOffset,request.version) {ownsPage(request)&&request.current()}
        } finally {abandonNextPage(request)}
    }
    /** Only this claim's loading paint can settle; completion cannot clear a replacement read. */
    @Synchronized fun abandonNextPage(request:PageRequest) {
        if(request.owner!==this||pendingPage!==request)return
        pendingPage=null
        val current=mutable.value
        if(generation!=request.version||!current.loading)return
        // Restore the exact acknowledgement unless collection settlement has copied the loading state.
        mutable.value=if(current===request.loading)request.expected else current.copy(
            loading=request.expected.loading,error=request.expected.error,failedAppend=request.expected.failedAppend)
    }
    private fun read(scope:AccountScope,query:LibraryQuery,offset:Int,version:Long,current:()->Boolean={true}) {
        val revision=synchronized(this){mutationRevision}
        try {
            synchronized(this){if(generation!=version||!current())return}
            session.checkScope(scope);val page=fetchPage(scope,query,offset) {synchronized(this){generation==version&&current()}}
            synchronized(this) {
                if(!session.current(scope)||generation!=version||mutationRevision!=revision||!current())return
                val prior=if(offset==0)emptyList()else mutable.value.rows
                val seen=prior.mapTo(mutableSetOf()) {it.id}
                val added=page.tracks.filter {seen.add(it.id)}
                acceptedScope=scope;observe(scope,added,explicit=true)
                val next=(offset.toLong()+page.scannedIds.size).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
                val analysis=pageAnalysis(page).filterKeys {id->added.any {it.id==id}}
                publishPage(mutable.value.copy(completeProjection=false,projectionError=false,rows=if(added.isEmpty()&&offset>0)prior else prior+added,total=page.total,loading=false,error=null,nextOffset=next,endReached=added.isEmpty()||next<=offset||next>=page.total,pageRevision=++paginationSerial,
                    analysis=if(offset==0)analysis else mutable.value.analysis+analysis),page,offset)
            }
        } catch(e:Exception) {synchronized(this){if(session.current(scope)&&generation==version&&current()) {
            if(offset==0)retirePlayback()
            mutable.value=mutable.value.copy(loading=false,error=(e as? SafeFailure)?.reason?:SafeFailure.Reason.Network,failedAppend=offset>0)
        }}}
    }
    fun like(track:Track) {
        val offer=synchronized(this) {
            val scope=acceptedScope ?: return
            if(!session.remoteCurrent(scope)||mutable.value.rows.none {it===track})return
            offerLike(scope,track.id) ?: return
        }
        val receipt=claimLike(offer) ?: return
        executeLike(receipt)
    }
    /** No player or collection-selection dependency survives admission. */
    fun executeLike(receipt:LikeReceipt):MutationOutcome {
        val v=receipt.offer.view;val scope=v.scope;val id=v.track.id
        synchronized(this){if(!accepts(receipt)||receipt.entered)return MutationOutcome.Refused;receipt.entered=true}
        var outcome=MutationOutcome.Confirmed
        try {session.checkRemote(scope);mutate(scope,id,!v.track.liked!!)}
        catch(e:Exception){outcome=if((e as? SafeFailure)?.reason in setOf(SafeFailure.Reason.Refused,SafeFailure.Reason.Retired))MutationOutcome.Refused else MutationOutcome.Uncertain}
        val version=synchronized(this) {
            if(!accepts(receipt)){if(mutations[id]===receipt)mutations.remove(id);return outcome}
            if(outcome!=MutationOutcome.Refused){generation++;mutationRevision++}
            acknowledged[id]=LikeView(scope,v.track,likeChanges.value+1,outcome);changed()
            if(queryLifetime==receipt.lifetime)mutable.value=mutable.value.copy(mutations=mutable.value.mutations+(id to outcome))
            LikeReadback(mutationRevision,mutable.value.rows,acknowledged[id]!!)
        }
        if(outcome!=MutationOutcome.Refused) {
            try {
                session.checkRemote(scope);val page=fetchPage(scope,receipt.query,0) {synchronized(this){accepts(receipt)}}
                val row=page.tracks.singleOrNull {it.id==id}
                // An off-page or filtered-out current song uses the same owned-library contract.
                val target=if(row!=null)row else readOwned(scope,id)
                synchronized(this) {
                    if(accepts(receipt)) {
                        val targetCurrent=acknowledged[id]===version.target
                        val pageCurrent=mutationRevision==version.mutation&&queryLifetime==receipt.lifetime&&mutable.value.rows===version.rows
                        if(pageCurrent)observe(scope,page.tracks.filter {it.id!=id})
                        // A sibling may invalidate the page, not this still-owned target read.
                        if(targetCurrent) {
                            if(target!=null)acknowledged[id]=LikeView(scope,target,likeChanges.value+1,outcome) else acknowledged.remove(id)
                        }
                        if(pageCurrent) {
                            val acceptedTarget=acknowledged[id]?.track
                            val rows=page.tracks.map {if(it.id==id&&acceptedTarget!=null)it.copy(liked=acceptedTarget.liked) else it}
                            publishPage(mutable.value.copy(completeProjection=false,projectionError=false,rows=rows,total=page.total,error=null,loading=false,analysis=pageAnalysis(page),nextOffset=page.scannedIds.size,endReached=page.tracks.isEmpty()||page.scannedIds.size>=page.total,pageRevision=++paginationSerial),page)
                        } else if(targetCurrent&&target!=null) {
                            val rows=mutable.value.rows
                            if(rows.any {it.id==id&&it.liked!=target.liked}) {
                                retirePlayback()
                                mutable.value=mutable.value.copy(completeProjection=false,projectionError=false,rows=rows.map {if(it.id==id)it.copy(liked=target.liked) else it})
                            }
                        }
                        changed()
                    }
                }
            } catch(_:Exception) {
                synchronized(this) {
                    if(accepts(receipt)) {
                        if(outcome==MutationOutcome.Confirmed)outcome=MutationOutcome.ReadbackFailed
                        val observed=acknowledged[id]
                        if(observed===version.target)acknowledged[id]=LikeView(scope,observed.track,likeChanges.value+1,outcome)
                        changed()
                        if(queryLifetime==receipt.lifetime)mutable.value=mutable.value.copy(error=if(mutationRevision==version.mutation)SafeFailure.Reason.Network else mutable.value.error,mutations=mutable.value.mutations+(id to outcome))
                    }
                }
            }
        }
        synchronized(this){if(mutations[id]===receipt){mutations.remove(id);acknowledged[id]?.let {if(same(it.scope,scope))acknowledged[id]=LikeView(scope,it.track,likeChanges.value+1,outcome)};changed()}}
        return outcome
    }
    private fun readOwned(scope:AccountScope,id:TrackId):Track? {
        var offset=0
        repeat(1000) {
            session.checkRemote(scope);val page=fetch(scope,LibraryQuery(),offset)
            page.tracks.singleOrNull {it.id==id}?.let {return it}
            offset+=page.tracks.size
            if(offset>=page.total)return null
            if(page.tracks.isEmpty())throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        }
        throw SafeFailure(SafeFailure.Reason.InvalidResponse)
    }
    /** Explicit GET-only reconciliation, never a retry of an uncertain write or a visible query reset. */
    fun reconcileLike(scope:AccountScope,id:TrackId) {
        val revision=synchronized(this){if(!session.remoteCurrent(scope)||mutations[id]?.let {accepts(it)}==true)return;mutationRevision}
        val track=readOwned(scope,id)
        synchronized(this) {
            if(!session.remoteCurrent(scope)||mutationRevision!=revision||mutations[id]?.let {accepts(it)}==true)return
            if(track==null)acknowledged.remove(id) else observe(scope,listOf(track),explicit=true)
            val shown=mutable.value
            val updated=shown.rows.map {if(it.id==id&&track!=null)it.copy(liked=track.liked) else it}
            if(updated!=shown.rows)retirePlayback()
            mutable.value=shown.copy(completeProjection=false,projectionError=false,rows=updated,mutations=shown.mutations-id)
            changed()
        }
    }
    /** An import owes this query an observation, even if a local update retires its first page. */
    internal fun scheduleImportRefresh(scope:AccountScope,jobs:CoroutineScope,
        fetchImportRefresh:((AccountScope,LibraryQuery,Int,ImportRefreshRead)->LibraryPage)?=null) {
        val lifetime=synchronized(this){if(!session.remoteCurrent(scope))return;queryLifetime}
        jobs.launch {
            fun ownsQuery()=isActive&&synchronized(this@LibraryRepository){queryLifetime==lifetime}
            fun current()=ownsQuery()&&(fetchImportRefresh!=null||session.remoteCurrent(scope))
            suspend fun awaitSave(refusal:ImportRefreshRead.NotSent):Boolean {
                val settled=flow<Boolean?> {
                    emit(null)
                    // Cancel only the observer's dependent future, never the shared refresh flight.
                    emit(refusal.save.thenApply {it}.await())
                }
                val saved=combine(state,session.scopeRevision,session.state,settled){_,_,_,value->value}.first {
                    it!=null||!ownsQuery()||session.remoteReadiness(scope)==RemoteReadiness.Retired
                }
                return saved==true&&ownsQuery()&&session.remoteReadiness(scope)!=RemoteReadiness.Retired
            }
            var deferredUnsent=false
            // One fresh attempt after supersession, never a retry of a failed GET or an import command.
            repeat(2) {
                var expected:Pair<LibraryState,Long>?=null
                combine(state,likeRevision,session.scopeRevision,session.credentialSaveRevision,session.state){_,_,_,_,_->Unit}.first {
                    synchronized(this@LibraryRepository) {
                        if(!isActive||queryLifetime!=lifetime)return@synchronized true
                        when(session.remoteReadiness(scope)) {
                            RemoteReadiness.Retired->true
                            RemoteReadiness.Saving->false
                            RemoteReadiness.Ready->when {
                                // Collection Play retains its rows through delivery; Like can
                                // own its readback even after loading becomes false.
                                mutable.value.loading||pendingCollection?.let {it.lifetime==lifetime&&same(it.scope,scope)}==true||
                                    mutations.values.any {same(it.offer.view.scope,scope)}->false
                                else->{if(acceptedScope?.let {same(it,scope)}==true)expected=mutable.value to generation;true}
                            }
                        }
                    }
                }
                val (observed,version)=expected ?: return@launch
                val observation=fetchImportRefresh?.let { readPage ->
                    val read=ImportRefreshRead(::current)
                    val fetchSnapshot:(AccountScope,LibraryQuery,Int)->LibraryPage={s,q,offset->readPage(s,q,offset,read)}
                    fetchSnapshot
                }
                while(true) {
                    try {
                        if(tryRefreshObserved(scope,observed,::current,version,observation))return@launch
                        break // Only snapshot supersession consumes the existing replacement allowance.
                    } catch(cancelled:CancellationException) {throw cancelled}
                    catch(refusal:ImportRefreshRead.NotSent) {
                        if(deferredUnsent||!awaitSave(refusal))return@launch
                        deferredUnsent=true // Resume the same snapshot once; no headers were admitted.
                    } catch(_:Exception) {return@launch}
                }
            }
        }
    }
    fun refreshObserved(scope:AccountScope,expected:LibraryState,valid:()->Boolean={true}) {
        tryRefreshObserved(scope,expected,valid)
    }
    private class ImportRefreshSuperseded : RuntimeException()
    /** False means the observed snapshot lost authority, not that its transport failed. */
    private fun tryRefreshObserved(scope:AccountScope,expected:LibraryState,valid:()->Boolean,
        expectedGeneration:Long?=null,observation:((AccountScope,LibraryQuery,Int)->LibraryPage)?=null):Boolean {
        // The guarded fetch must see a temporary credential withdrawal itself, including
        // before the first collection page. Local checks still fence the exact snapshot.
        val version=synchronized(this) {
            if(!valid()||(observation==null&&!session.current(scope))||mutable.value!==expected||expected.loading||
                (expectedGeneration!=null&&generation!=expectedGeneration))return false
            generation
        }
        fun snapshotCurrent()=generation==version&&mutable.value===expected
        val page=try {
            fetchPage(scope,expected.query,0,observation) {valid()&&synchronized(this){
                if(expectedGeneration!=null&&!snapshotCurrent())throw ImportRefreshSuperseded()
                generation==version&&(observation!=null||session.remoteCurrent(scope))
            }}
        } catch(_:ImportRefreshSuperseded) {
            // The collection reader stops between pages on supersession, rather than returning a stale page.
            return false
        }
        return synchronized(this) {
            // A completed exchange losing account authority is terminal, not superseded.
            if(!valid()||!session.current(scope))return true
            if(!snapshotCurrent())return false
            generation++
            observe(scope,page.tracks,true)
            publishPage(expected.copy(completeProjection=false,projectionError=false,rows=page.tracks,total=page.total,error=null,analysis=pageAnalysis(page),nextOffset=page.scannedIds.size,endReached=page.tracks.isEmpty()||page.scannedIds.size>=page.total,pageRevision=++paginationSerial),page)
            true
        }
    }
    /** Playback cleanup may trail a newer account's read; preserve only that current owner. */
    @Synchronized internal fun retireObsolete() {
        if(acceptedScope?.let(session::remoteCurrent)==true || pendingRefinement?.let {it.version==generation&&session.remoteCurrent(it.scope)}==true) {
            val retiredMutations=mutations.entries.removeAll {!session.remoteCurrent(it.value.offer.view.scope)}
            val retiredAcknowledgements=acknowledged.entries.removeAll {!session.remoteCurrent(it.value.scope)}
            if(retiredMutations||retiredAcknowledgements)changed()
            return
        }
        retire()
    }
    @Synchronized fun retire(){generation++;queryLifetime++;retirePlayback();pendingPage=null;pendingCollection=null;mutations.clear();acknowledged.clear();acceptedScope=null;mutable.value=LibraryState();changed()}
}
