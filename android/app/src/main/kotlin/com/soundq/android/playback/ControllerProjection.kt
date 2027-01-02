package com.soundq.android.playback

import android.content.ComponentName
import android.content.Context
import android.os.*
import androidx.media3.common.*
import androidx.media3.session.*
import com.soundq.android.data.*
import com.soundq.android.data.timeline.globalAt
import com.soundq.android.data.timeline.globalEndMs

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.launch
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.util.concurrent.Executor

@kotlinx.serialization.Serializable data class QueueOccurrence(val occurrenceId:String,val trackId:Long,val title:String,val artist:String,val manual:Boolean,val durationMs:Long=0,val origin:QueueOrigin=if(manual)QueueOrigin.Manual else QueueOrigin.Context,val ref:PlaybackRef?=null,
    val radioReason:String?=null,val wholeLibrary:Boolean=false,val radioToken:String?=null)
enum class PlaybackSource {Queue,Arrangement,SavedMix,DiscoveryPreview}
internal const val CLOCK_APPEND_REQUEST="clockAppendRequest"
internal const val CLOCK_APPEND_PUBLICATION="clockAppendPublication"
@kotlinx.serialization.Serializable
data class ClockSeekAppend(val request:String,val before:String,val after:String,val beforeSession:String,val afterSession:String,
    val promotedOccurrence:String?=null) {
    internal fun matches(id:String?,from:String,fromSession:String,to:PlaybackProjection)=
        request==id&&before==from&&beforeSession==fromSession&&after==to.sourceQueueIncarnation&&afterSession==to.sessionIdentity&&before!=after&&beforeSession!=afterSession
}
data class PlaybackProjection(val connection:Connection=Connection.Connecting,val title:String?=null,val isPlaying:Boolean=false,val canPlay:Boolean=false,
    val artist:String="",val queue:List<QueueOccurrence> = emptyList(),val selectedOccurrence:String?=null,val positionMs:Long=0,val durationMs:Long=0,
    val canNext:Boolean=false,val canPrevious:Boolean=false,val shuffle:Boolean=false,val repeat:Int=Player.REPEAT_MODE_OFF,val error:String?=null,val preparing:Boolean=false,val canUndo:Boolean=false,val queueRevision:Long=0,val localOnly:Boolean=false,val sessionIdentity:String="redacted",internal val accountEpoch:Long=-1,val source:PlaybackSource=PlaybackSource.Queue,val arrangement:AcceptedArrangement?=null,val arrangementService:String="",val sourceQueueIncarnation:String="",val selectionIncarnation:Long=0,
    val canPlayMix:Boolean=false,val canAuditionArrangement:Boolean=false,
    val performanceDecks:Map<String,PerformanceDeck> = emptyMap(),val canPerformArrangement:Boolean=false,val tempoPreview:TempoPreviewState?=null,val clockAuthority:PlaybackClockAuthority?=null,
    /** Accepted ordinary listening speed of [selectedOccurrence]; null when the playback owner has no speed capability. */
    val listeningSpeed:ListeningSpeedState?=null,
    /** Accepted error-event revision for one-shot product feedback; cursor polls never advance it. */
    val failureRevision:Long=0,
    /** Selected phone grant version/source, independent of accountEpoch's guest sentinel. */
    val selectedDeviceOwner:SelectedDevicePlaybackOwner?=null,
    val playAlongSource:SelectedPlayAlongSource?=null,internal val clockSeekAppend:ClockSeekAppend?=null,
    internal val clockOccurrenceRevision:Long=0,internal val clockScopeRevision:Long=0,internal val clockPreviousOccurrence:String?=null,
    /** Public cover of a Discover song, which has no Library track to look one up from. */
    val previewArtwork:String?=null,
    /** The user asked for sound, which may still be waiting for its download. */
    val playRequested:Boolean=true) {
    /** Preparing with Pause as the next action. A song paused while it waits for audio offers Play instead. */
    val waitingToPlay:Boolean get()=preparing&&(playRequested||source!=PlaybackSource.Queue&&source!=PlaybackSource.DiscoveryPreview)
    enum class Connection {Connecting,Connected,Disconnected,Unavailable}
}
/** Disposable immutable projection and standard controller-command adapter; no playlist ownership. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class ControllerProjection(context:Context,private val sessionToken:SessionToken?=null):AutoCloseable {
    private val mutable=MutableStateFlow(PlaybackProjection())
    val state:StateFlow<PlaybackProjection> = mutable.asStateFlow()
    private val handler=Handler(Looper.getMainLooper())
    private var controller:MediaController?=null
    private var closed=false
    private var queueRevision=0L
    private val failureEvents=PlaybackFailureEvents()
    @Volatile
    private var selectionIncarnation=0L
    private var observedSelection:List<Any?>?=null
    private var observedSelectionMediaId:String?=null
    private var observedSelectionOccurrenceRevision=0L
    private var observedSelectionPreviousMediaId:String?=null
    private fun observeClockOccurrence(mediaId:String?):Boolean {
        if(observedSelectionMediaId==mediaId)return false
        observedSelectionPreviousMediaId=observedSelectionMediaId
        observedSelectionMediaId=mediaId
        observedSelectionOccurrenceRevision++
        return true
    }
    private var observedSelectionScopeRevision=0L
    private var observedSelectionClockScope:List<Any?>?=null
    /** Synchronous publication prevents StateFlow conflation from reviving A-B-A captures. */
    private fun retireSelection() {retireScratch(observedSelection=true);selectionIncarnation++;mutable.value=mutable.value.copy(selectionIncarnation=selectionIncarnation,playAlongSource=null)}

    private var projectedQueue:List<QueueOccurrence> = emptyList()
    private var projectedRevision=-1L
    private var retries=0
    private fun reorderSnapshot():ReorderSnapshot<MediaController>? {
        if(state.value.source!=PlaybackSource.Queue || state.value.connection!=PlaybackProjection.Connection.Connected)return null
        val c=controller ?: return null
        if(closed||!connection.accepts(c)||!c.isCommandAvailable(Player.COMMAND_CHANGE_MEDIA_ITEMS))return null
        val order=(0 until c.mediaItemCount).map {c.getMediaItemAt(it).mediaId}
        return ReorderSnapshot(c,queueRevision,order)
    }
    private val reorder=QueueReorderCommands(::reorderSnapshot) {c,from,to->c.moveMediaItem(from,to)}
    fun captureReorder(authority:()->Boolean)=reorder.capture(authority)
    private val appContext=context.applicationContext
    private val listener=object:Player.Listener {
        override fun onPlayerErrorChanged(error:PlaybackException?) {
            failureEvents.audio(error?.errorCode,error?.message)
        }
        override fun onMediaItemTransition(mediaItem:MediaItem?,reason:Int) {
            if(observeClockOccurrence(mediaItem?.mediaId))retireSelection()
        }
        override fun onTimelineChanged(timeline:Timeline,reason:Int){queueRevision++}
        override fun onEvents(player:Player,events:Player.Events){publish()}
    }
    private var fineClockLease:Any?=null
    private var fineClockTicks=0
    /** The existing Media3 sampler, at a finer cadence only for the visible lyric reader. */
    fun usePlayAlongClock(lease:Any,active:Boolean) {
        if(closed || !active && fineClockLease!==lease)return
        fineClockLease=lease.takeIf {active}
        fineClockTicks=0
        if(controller!=null) {handler.removeCallbacks(tick);handler.post(tick)}
    }
    private val tick=object:Runnable {
        override fun run(){if(!closed){
            val c=controller
            val p=state.value
            if(fineClockLease!=null && fineClockTicks++%10!=0 && c!=null && p.playAlongSource!=null &&
                p.connection==PlaybackProjection.Connection.Connected && p.selectedOccurrence==c.currentMediaItem?.mediaId) {
                if(p.isPlaying && !p.preparing)mutable.value=p.copy(positionMs=c.currentPosition.coerceAtLeast(0))
            } else publish()
            handler.postDelayed(this,if(fineClockLease!=null)50 else 500)
        }}
    }
    private lateinit var connection:ControllerConnection<MediaController>
    private val reconnect=Runnable {if(!closed){connection.close();connect()}}
    init {connect()}
    private fun connect() {
        if(closed)return
        var attempt:ControllerConnection<MediaController>?=null
        var earlyDisconnect:MediaController?=null
        val future=MediaController.Builder(appContext,sessionToken ?: SessionToken(appContext,ComponentName(appContext,SoundQLibraryService::class.java)))
            .setListener(object:MediaController.Listener {override fun onDisconnected(controller:MediaController){
                earlyDisconnect=controller;attempt?.disconnected(controller)
            }
            override fun onExtrasChanged(controller:MediaController,extras:Bundle){performancePublication++;publish()}
            override fun onAvailableSessionCommandsChanged(controller:MediaController,commands:SessionCommands){publish()}
            }).buildAsync()
        val next=ControllerConnection(future,Executor {handler.post(it)},{it.isConnected},
            {c -> controller=c;c.addListener(listener);handler.post(tick);retries=0;projectedRevision=-1},
            {c -> contextIntent++;retireSelection();observedSelection=null;observedSelectionMediaId=null;observedSelectionPreviousMediaId=null;observedSelectionClockScope=null;observedSelectionScopeRevision++;failureEvents.audio(null,null);c.removeListener(listener);controller=null;handler.removeCallbacks(tick)},
            {MediaController.releaseFuture(future)},
            {status -> if(status==PlaybackProjection.Connection.Connected)publish() else {
                mutable.value=PlaybackProjection(status)
                retireSyncAdmissions()
                if(!closed && retries<5){handler.removeCallbacks(reconnect);handler.postDelayed(reconnect,1000L shl retries);retries++}
            }})
        attempt=next;connection=next
        earlyDisconnect?.let(next::disconnected)
    }
    @Volatile private var contextIntent=0L
    private var contextError:String?=null
    private fun refuseContext(message:String) {contextError=message;failureEvents.contextRefused();mutable.value=mutable.value.copy(error=message,failureRevision=failureEvents.revision)}
    internal class ContextRead(val selection: () -> Boolean, private val current: () -> Boolean) : () -> Boolean {
        override fun invoke() = current()
    }
    internal fun captureContextRead(preview: Boolean = false):ContextRead {
        contextError=null
        val revision=++contextIntent
        val c=controller ?: return ContextRead({false}, {false})
        val owner=connection
        val graph=(appContext as com.soundq.android.SoundQApplication).graph
        val scope=graph.session.capture() ?: return ContextRead({false}, {false})
        val selection=graph.contextStarts.observeProjection { selectionIncarnation }
        val command=graph.contextStarts.captureRead()
        return ContextRead(selection) { !closed&&contextIntent==revision&&connection===owner&&owner.accepts(c)&&command()&&
            (if(preview) graph.session.previewOwnerCurrent(scope) else selection()&&graph.session.current(scope))}
    }
    internal fun contextReadRefused(current:()->Boolean) {if(current())refuseContext("Playback context could not be loaded. The existing queue is unchanged.")}
    /** A track ID alone is not an occurrence. Another order, a manual selection,
     * or the same song in a different context must still accept a fresh start. */
    internal fun keepPlayingLibraryContext(capture:LibraryRepository.PlaybackCapture,tracks:List<Track>,radio:Boolean=false):Boolean {
        val selected=if(radio)0 else capture.selected
        val wholeLibrary=!radio && capture.wholeLibrary
        val c=controller ?: return false
        val p=state.value
        if(!connection.accepts(c) || !c.playWhenReady || c.playerError!=null || c.playbackState==Player.STATE_ENDED ||
            p.accountEpoch!=capture.scope.epoch || c.currentMediaItemIndex!=selected)return false
        val graph=(appContext as com.soundq.android.SoundQApplication).graph
        fun matches(token:String?) = if (radio) graph.radios.find(capture.scope, token)?.key?.let {
            it.library && it.seeds.singleOrNull() == tracks.single().id
        } == true else token == null
        // Before the service ACK, Media3 masks the timeline with our numeric request IDs.
        // Coalesce only the exact eager request. Never treat it as an installed occurrence.
        if(c.currentMediaItem?.mediaId==tracks[selected].id.value.toString()) {
            val epoch=capture.scope.epoch.toString()
            val same=c.mediaItemCount==tracks.size && tracks.indices.all {i->
                val item=c.getMediaItemAt(i)
                val extras=item.requestMetadata.extras
                item.mediaId==tracks[i].id.value.toString() && extras?.getString("expectedEpoch")==epoch &&
                    !extras.getBoolean("manual") && !extras.getBoolean("localOnly") &&
                    extras.getBoolean("wholeLibrary")==wholeLibrary && matches(extras.getString("radioToken"))
            }
            if(same)graph.catalogListening?.keepMaskedLibrarySelection(selected,tracks)
            return same
        }
        if(p.source!=PlaybackSource.Queue || p.localOnly || p.selectedOccurrence!=c.currentMediaItem?.mediaId)return false
        var index=0
        for(row in p.queue) {
            if(row.manual) {
                if(index!=selected+1)return false
                continue
            }
            val track=tracks.getOrNull(index++) ?: return false
            if(row.origin!=QueueOrigin.Context || !matches(row.radioToken) || row.wholeLibrary!=wholeLibrary ||
                row.trackId!=track.id.value || row.title!=track.title ||
                row.artist!=track.artist || row.durationMs!=track.durationMs)return false
        }
        if(index!=tracks.size || p.queue[selected].occurrenceId!=p.selectedOccurrence)return false
        graph.catalogListening?.keepLibrarySelection(p.queue[selected].occurrenceId)
        return true
    }
    /** Capture the submitting connection and command before any owned-track or recommendation read. */
    @androidx.annotation.MainThread
    internal suspend fun startCatalog(scope: AccountScope, request: CatalogPlay, valid: () -> Boolean): Boolean {
        check(Looper.myLooper() == Looper.getMainLooper())
        val graph = (appContext as com.soundq.android.SoundQApplication).graph
        if (!valid() || !graph.session.discoveryCurrent(scope) || !graph.session.remoteCurrent(scope)) return false
        val command = captureContextRead(preview = true)
        if (!command()) return false
        val revision = contextIntent
        val service = graph.contextStarts.observeIntent()
        val job = kotlinx.coroutines.currentCoroutineContext()[kotlinx.coroutines.Job]!!
        fun wire() = job.isActive && contextIntent == revision && service() && valid() && graph.session.previewOwnerCurrent(scope)
        fun current() = wire() && command()
        val song = (request as? CatalogPlay.One)?.song
        val trackId = song?.trackId
        if (trackId != null) {
            val track = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                // The server already decided this account may play it. A chosen upload proves nothing about the recording.
                if (song.accountCopy) graph.api.music.accountCopy(scope, trackId, ::wire)
                else graph.api.music.owned(scope, trackId, song.recording, ::wire)
            } ?: return false
            if (!current() || !graph.session.remoteCurrent(scope)) return false
            graph.rememberCatalogTrack(scope, track)
            playContext(listOf(track), 0, valid = { valid() && service() && graph.session.remoteCurrent(scope) }, expectedEpoch = scope.epoch)
            return true
        }
        return graph.catalogListening?.start(scope, request, PreviewLifetime(::current, ::wire)) == true
    }

    /** Main only. Waits for acknowledged native window admission, not just an HTTP response. */
    @androidx.annotation.MainThread
    internal suspend fun startDiscoveryPreview(scope:com.soundq.android.data.AccountScope,
        source:com.soundq.android.data.imports.ImportSource,title:String,artist:String,artwork:String?=null,wireValid:()->Boolean={true},valid:()->Boolean):Boolean {
        check(Looper.myLooper()==Looper.getMainLooper())
        val c=controller ?: return false
        val graph=(appContext as com.soundq.android.SoundQApplication).graph
        if (!graph.session.remoteCurrent(scope)) return false
        // Local Pause/seek revokes the pending wire lease synchronously, even
        // if MediaSession cannot admit ordinary transport during secure save.
        val revision = contextIntent
        return graph.contextStarts.startDiscoveryPreview(scope,source,title,artist, valid = {
            !closed && connection.accepts(c) && graph.session.previewOwnerCurrent(scope) && valid()
        }, wireValid = { contextIntent == revision && wireValid() }, artwork = artwork)
    }
    fun playContext(tracks:List<Track>,index:Int,localOnly:Boolean=false,valid:(()->Boolean)?=null,
                    delivery:CompletableDeferred<Unit>?=null,expectedEpoch:Long?=null,selection:(()->Boolean)?=null,
                    wholeLibrary:Boolean=false,radioToken:String?=null) {
        var asynchronous=false
        try {
            contextIntent++;contextError=null
            val c=controller ?: return
            if(valid?.invoke()==false)return
            if(index !in tracks.indices || !QueuePolicy.acceptsContext(tracks.size)){refuseContext(QueuePolicy.CONTEXT_LIMIT_MESSAGE);return}
            if(tracks.size>QueuePolicy.MAX_CONTEXT_TRACKS){asynchronous=startLargeContext(tracks,index,localOnly,valid ?: {true},delivery,selection,wholeLibrary,radioToken);return}
            val extras=Bundle().apply {
                putBoolean("localOnly",localOnly)
                if(wholeLibrary)putBoolean("wholeLibrary",true)
                radioToken?.let {putString("radioToken",it)}
                expectedEpoch?.let {putString("expectedEpoch",it.toString())}
            }
            c.setMediaItems(tracks.map {MediaItem.Builder().setMediaId(it.id.value.toString()).setRequestMetadata(MediaItem.RequestMetadata.Builder().setExtras(extras).build()).build()},index,0)
            c.prepare();c.play()
        }finally {if(!asynchronous)delivery?.complete(Unit)}
    }
    private fun startLargeContext(tracks:List<Track>,index:Int,localOnly:Boolean,valid:()->Boolean,
                                  delivery:CompletableDeferred<Unit>?,readSelection:(()->Boolean)?,wholeLibrary:Boolean,radioToken:String?):Boolean {
        val c=controller ?: return false
        val graph=(appContext as com.soundq.android.SoundQApplication).graph
        val scope=graph.session.capture() ?: return false
        val intent=contextIntent
        // The ticket replaces the read command, but the same parked return may still be in transit.
        val selection=readSelection ?: graph.contextStarts.observeProjection { selectionIncarnation }
        fun currentIntent() = !closed && contextIntent==intent && selection() && connection.accepts(c)
        val command=SessionCommand(SoundQLibraryService.START_CONTEXT,Bundle.EMPTY)
        if(!connection.accepts(c)||!c.isSessionCommandAvailable(command)){refuseContext("Playback context is unavailable. The existing queue is unchanged.");return false}
        val capture=graph.contextStarts.capture(graph.endpoint.identity,scope.accountId) {
            currentIntent() && graph.session.current(scope) && valid()
        }
        fun reportable()=graph.contextStarts.ownsResult(capture) && currentIntent() && valid()
        val frozen=tracks.toList()
        graph.io.launch {
            try {
                check(graph.contextStarts.current(capture))
                val saved=QueueSnapshot(graph.endpoint.identity,scope.accountId,frozen.map {track->
                    SavedOccurrence(java.util.UUID.randomUUID().toString(),track.id.value,track.title,track.artist,false,localOnly,track.durationMs,wholeLibrary=wholeLibrary)
                },index,0)
                graph.contextStarts.stage(capture,saved)
                if(!handler.post {
                    try {
                        if(!graph.contextStarts.current(capture)||!connection.accepts(c)) {
                            graph.io.launch {graph.contextStarts.finish(capture)}
                            delivery?.complete(Unit)
                            return@post
                        }
                        val result=c.sendCustomCommand(command,Bundle().apply {putString("ticket",capture.ticket);radioToken?.let {putString("radioToken",it)}})
                        result.addListener({
                            try {
                                if(runCatching {result.get().resultCode==SessionResult.RESULT_SUCCESS}.getOrDefault(false))return@addListener
                                if(reportable())refuseContext("Playback context was refused. The existing queue is unchanged.")
                                graph.io.launch {graph.contextStarts.finish(capture)}
                            }finally {delivery?.complete(Unit)}
                        },Executor {if(!handler.post(it))delivery?.complete(Unit)})
                    }catch(_:Exception) {
                        graph.io.launch {graph.contextStarts.finish(capture)}
                        if(reportable())refuseContext("Playback context was refused. The existing queue is unchanged.")
                        delivery?.complete(Unit)
                    }
                }) {
                    graph.contextStarts.finish(capture)
                    delivery?.complete(Unit)
                }
            }catch(_:Exception){
                graph.contextStarts.finish(capture)
                if(!handler.post {
                    try {if(reportable())refuseContext(QueuePolicy.CONTEXT_LIMIT_MESSAGE)}
                    finally {delivery?.complete(Unit)}
                })delivery?.complete(Unit)
            }
        }.invokeOnCompletion {if(it!=null)delivery?.complete(Unit)}
        return true
    }
    fun playDevice(ref:PlaybackRef.Device,valid:()->Boolean) {
        contextIntent++;contextError=null
        val c=controller ?: return
        if(!valid()||!connection.accepts(c))return
        c.setMediaItems(listOf(deviceRequest(ref,false)),0,0);c.prepare();c.play()
    }
    fun enqueueDevice(ref:PlaybackRef.Device,next:Boolean,valid:()->Boolean) {
        contextIntent++;val c=controller ?: return
        if(!valid()||!connection.accepts(c)||!QueuePolicy.acceptsAppend(c.mediaItemCount,1))return
        val origins=(0 until c.mediaItemCount).map {c.getMediaItemAt(it).mediaMetadata.extras?.getBoolean("manual")==true}
        val index=if(next)(c.currentMediaItemIndex+1).coerceIn(0,c.mediaItemCount)else QueuePolicy.manualInsert(origins,c.currentMediaItemIndex)
        c.addMediaItem(index,deviceRequest(ref,true,next))
    }
    private fun deviceRequest(ref:PlaybackRef.Device,manual:Boolean,next:Boolean=false)=MediaItem.Builder().setMediaId("device:${ref.id}").setRequestMetadata(MediaItem.RequestMetadata.Builder().setExtras(Bundle().apply {putString("playbackRef",ref.wire());putBoolean("playNext",next);putBoolean("manual",manual);putBoolean("localOnly",true)}).build()).build()
    internal fun playOriginal(binding:com.soundq.android.data.originalimport.OriginalAssociation,valid:()->Boolean) {
        contextIntent++;contextError=null
        val c=controller ?: return
        if(!valid()||!connection.accepts(c))return
        c.setMediaItems(listOf(originalRequest(binding,false)),0,0);c.prepare();c.play()
    }
    internal fun enqueueOriginal(binding:com.soundq.android.data.originalimport.OriginalAssociation,next:Boolean,valid:()->Boolean) {
        contextIntent++;val c=controller ?: return
        if(!valid()||!connection.accepts(c)||!QueuePolicy.acceptsAppend(c.mediaItemCount,1))return
        val origins=(0 until c.mediaItemCount).map {c.getMediaItemAt(it).mediaMetadata.extras?.getBoolean("manual")==true}
        val index=if(next)(c.currentMediaItemIndex+1).coerceIn(0,c.mediaItemCount)else QueuePolicy.manualInsert(origins,c.currentMediaItemIndex)
        c.addMediaItem(index,originalRequest(binding,true,next))
    }
    private fun originalRequest(binding:com.soundq.android.data.originalimport.OriginalAssociation,manual:Boolean,next:Boolean=false)=MediaItem.Builder()
        .setMediaId(binding.track.value.toString()).setRequestMetadata(MediaItem.RequestMetadata.Builder().setExtras(Bundle().apply {
            putString("originalImportOperation",binding.intent.operation.toString());putBoolean("playNext",next);putBoolean("manual",manual);putBoolean("localOnly",true)
        }).build()).build()
    fun enqueue(track:Track,next:Boolean,localOnly:Boolean=false,expectedEpoch:Long?=null) {
        contextIntent++
        val c=controller ?: return
        if(!QueuePolicy.acceptsAppend(c.mediaItemCount,1))return
        val extras=Bundle().apply {
            putBoolean("manual",true);putBoolean("playNext",next);putBoolean("localOnly",localOnly)
            expectedEpoch?.let {putString("expectedEpoch",it.toString())}
        }
        val item=MediaItem.Builder().setMediaId(track.id.value.toString()).setRequestMetadata(MediaItem.RequestMetadata.Builder().setExtras(extras).build()).build()
        val origins=(0 until c.mediaItemCount).map {c.getMediaItemAt(it).mediaMetadata.extras?.getBoolean("manual")==true}
        val index=if(next) (c.currentMediaItemIndex+1).coerceIn(0,c.mediaItemCount) else QueuePolicy.manualInsert(origins,c.currentMediaItemIndex)
        c.addMediaItem(index,item)
    }
    fun sendJamAdmission(ticket:String,onRefused:()->Unit) {
        contextIntent++;handler.post {
        val c=controller
        if(c==null||!connection.accepts(c)||!c.isSessionCommandAvailable(SessionCommand(SoundQLibraryService.JAM_ADMIT,Bundle.EMPTY))) {onRefused();return@post}
        val result=c.sendCustomCommand(SessionCommand(SoundQLibraryService.JAM_ADMIT,Bundle.EMPTY),Bundle().apply {putString("ticket",ticket)})
        result.addListener({try {if(result.get().resultCode!=SessionResult.RESULT_SUCCESS)onRefused()}catch(_:Exception){onRefused()}},Executor {handler.post(it)})
    }}
    fun toggle(){contextIntent++;retireScratch();controller?.let {
        // Media3 retains playWhenReady at natural end. The visible Play action is
        // replay, not Pause, and play() alone can be a no-op for that retained intent.
        if(it.playbackState==Player.STATE_ENDED){it.seekTo(0);it.play()}
        else if(it.isPlaying || it.playWhenReady)it.pause()
        else {if(it.playbackState==Player.STATE_IDLE || it.playerError!=null)it.prepare();it.play()}
    }}
    fun pause(){contextIntent++;retireScratch();controller?.pause()}
    /** The parked queue comes back paused where it was. */
    fun endPreview(){contextIntent++;retireScratch();controller?.stop()}
    fun seek(position:Long){contextIntent++;retireScratch();controller?.let {it.seekTo(position.coerceIn(0,it.duration.coerceAtLeast(0)))}}
    private var clockRequest=0L
    fun seekClock(captured:PlaybackProjection,mode:PlayerClockMode,positionMs:Long,valid:()->Boolean,
        appendRequest:String=java.util.UUID.randomUUID().toString(),done:(Boolean)->Unit) {
        submitClockSeek(captured,mode,positionMs,null,valid,appendRequest,done)
    }
    fun seekPlayAlongClock(owner:PlayAlongOwner,captured:PlaybackProjection,mode:PlayerClockMode,positionMs:Long,valid:()->Boolean,done:(Boolean)->Unit) {
        if(mode!=PlayerClockMode.Song||!owner.matches(captured))return done(false)
        submitClockSeek(captured,mode,positionMs,owner.source,{valid()&&owner.matches(state.value)},null,done)
    }
    private fun submitClockSeek(captured:PlaybackProjection,mode:PlayerClockMode,positionMs:Long,playAlongSource:SelectedPlayAlongSource?,valid:()->Boolean,appendRequest:String?,done:(Boolean)->Unit) {
        val c=controller ?: return done(false)
        val authority=captured.clockAuthority ?: return done(false)
        val selected=captured.selectionIncarnation
        val command=SessionCommand(if(playAlongSource==null)CLOCK_SEEK else PLAY_ALONG_SEEK,Bundle.EMPTY)
        if(closed||!connection.accepts(c)||!valid()||state.value.clockAuthority!=authority||state.value.selectionIncarnation!=selected||
            state.value.sourceQueueIncarnation!=captured.sourceQueueIncarnation||
            !c.isSessionCommandAvailable(command))return done(false)
        val destination=projectPlayerClock(captured,mode).destination(positionMs) ?: return done(false)
        val custody=ClockSeekCustody(captured,destination,appendRequest)
        val intent=contextIntent
        val scratch=scratchRequest
        val request=if(playAlongSource==null){retireScratch();++clockRequest}else clockRequest
        val future=c.sendCustomCommand(command,Bundle().apply {
            putString("clockSeek",Json.encodeToString(ClockSeek(authority,mode,positionMs,destination)))
            playAlongSource?.let {putString(PLAY_ALONG_SOURCE,Json.encodeToString(it))}
            appendRequest?.let {putString(CLOCK_APPEND_REQUEST,it)}
        })
        future.addListener({
            publish()
            val current=state.value
            val result=runCatching {future.get()}.getOrNull()
            val acknowledged=result?.resultCode==SessionResult.RESULT_SUCCESS
            val sameOwner=!closed&&connection.accepts(c)&&custody.accepts(current)
            if(playAlongSource!=null&&(acknowledged||result?.extras?.getBoolean(PLAY_ALONG_SEEK_ADMITTED)==true)&&
                sameOwner&&current.selectionIncarnation==selected) {
                // Receipt of an older cue cannot revoke a subsequently captured context or gesture.
                if(contextIntent==intent)contextIntent++
                if(scratchRequest==scratch)retireScratch(observedSelection=true)
            }
            done(sameOwner&&valid()&&request==clockRequest&&acknowledged)
        },Executor {handler.post(it)})
    }
    private var speedRequest=0L
    /** One receipted request for the captured occurrence. Success means the service observed
     * the native applied rate; a later request or selection change makes this result stale. */
    fun setListeningSpeed(captured:PlaybackProjection,speed:Double,valid:()->Boolean,done:(Boolean)->Unit) {
        val c=controller ?: return done(false)
        val state=captured.listeningSpeed ?: return done(false)
        val command=SessionCommand(SET_LISTENING_SPEED,Bundle.EMPTY)
        if(closed||!connection.accepts(c)||!valid()||state.occurrence!=captured.selectedOccurrence||
            this.state.value.selectionIncarnation!=captured.selectionIncarnation||!c.isSessionCommandAvailable(command))return done(false)
        val request=++speedRequest
        val future=c.sendCustomCommand(command,Bundle().apply {putString("occurrence",state.occurrence);putDouble("speed",speed)})
        future.addListener({
            publish()
            done(!closed&&connection.accepts(c)&&valid()&&request==speedRequest&&this.state.value.selectionIncarnation==captured.selectionIncarnation&&
                runCatching {future.get().resultCode==SessionResult.RESULT_SUCCESS}.getOrDefault(false))
        },Executor {handler.post(it)})
    }
    /** Read/save one captured song. No queue or selection mutation for another song. */
    fun songSpeed(ref:PlaybackRef,version:Long,speed:Double?,valid:()->Boolean,done:(SongSpeedState?)->Unit) {
        val c=controller ?: return done(null)
        val command=SessionCommand(SONG_SPEED,Bundle.EMPTY)
        if(closed||!connection.accepts(c)||!valid()||!c.isSessionCommandAvailable(command))return done(null)
        val future=c.sendCustomCommand(command,Bundle().apply {
            putString("target",ref.wire());putLong("version",version);speed?.let {putDouble("speed",it)}
        })
        future.addListener({
            publish()
            val result=if(!closed&&connection.accepts(c)&&valid())runCatching {
                val reply=future.get().takeIf {it.resultCode==SessionResult.RESULT_SUCCESS} ?: return@runCatching null
                reply.extras.getString("songSpeed")?.let {Json.decodeFromString<SongSpeedState>(it)}
            }.getOrNull() else null
            done(result)
        },Executor {handler.post(it)})
    }
    suspend fun retirePhoneFile(ref:PlaybackRef.Device,version:Long,valid:()->Boolean):Boolean = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Main.immediate) { kotlinx.coroutines.suspendCancellableCoroutine { continuation ->
        val c=controller
        val command=SessionCommand(RETIRE_PHONE_FILE,Bundle.EMPTY)
        if(c==null||closed||!connection.accepts(c)||!valid()||!c.isSessionCommandAvailable(command)) {continuation.resumeWith(Result.success(false));return@suspendCancellableCoroutine}
        val future=c.sendCustomCommand(command,Bundle().apply {putString("target",ref.wire());putLong("version",version)})
        future.addListener({if(continuation.isActive)continuation.resumeWith(Result.success(!closed&&connection.accepts(c)&&valid()&&runCatching {future.get().resultCode==SessionResult.RESULT_SUCCESS}.getOrDefault(false)))},Executor {handler.post(it)})
    } }
    private fun canSkipRadio(occurrence: String) = (appContext as? com.soundq.android.SoundQApplication)
        ?.graph?.catalogListening?.canSkipLibrary(occurrence) == true

    fun next() {
        val c = controller ?: return
        if (closed || !connection.accepts(c)) return
        contextIntent++
        if (c.hasNextMediaItem()) c.seekToNextMediaItem()
        else {
            val occurrence = c.currentMediaItem?.mediaId ?: return
            if (state.value.selectedOccurrence != occurrence) return
            (appContext as? com.soundq.android.SoundQApplication)?.graph?.catalogListening?.skipLibrary(occurrence)
        }
    }
    fun previous(){contextIntent++;controller?.seekToPrevious()}
    fun shuffle(){contextIntent++;controller?.let {it.shuffleModeEnabled=!it.shuffleModeEnabled}}
    fun repeat(){contextIntent++;controller?.let {it.repeatMode=when(it.repeatMode){Player.REPEAT_MODE_OFF->Player.REPEAT_MODE_ALL;Player.REPEAT_MODE_ALL->Player.REPEAT_MODE_ONE;else->Player.REPEAT_MODE_OFF}}}
    fun select(occurrence:String){contextIntent++;controller?.let {c -> val i=(0 until c.mediaItemCount).firstOrNull {c.getMediaItemAt(it).mediaId==occurrence} ?: return; c.pause();c.seekTo(i,0)}}
    fun seekOccurrence(occurrence:String,sourceMs:Long){contextIntent++;controller?.let {c -> val i=(0 until c.mediaItemCount).firstOrNull {c.getMediaItemAt(it).mediaId==occurrence} ?: return;c.pause();c.seekTo(i,sourceMs.coerceAtLeast(0))}}
    fun move(occurrence:String,delta:Int){contextIntent++;controller?.let {c -> val i=(0 until c.mediaItemCount).firstOrNull {c.getMediaItemAt(it).mediaId==occurrence} ?: return;val to=i+delta;if(to in 0 until c.mediaItemCount)c.moveMediaItem(i,to)}}
    fun moveTo(occurrence:String,to:Int){contextIntent++;controller?.let {c -> val i=(0 until c.mediaItemCount).firstOrNull {c.getMediaItemAt(it).mediaId==occurrence} ?: return;if(to in 0 until c.mediaItemCount)c.moveMediaItem(i,to)}}
    fun remove(occurrence:String){contextIntent++;controller?.let {c -> val i=(0 until c.mediaItemCount).firstOrNull {c.getMediaItemAt(it).mediaId==occurrence} ?: return;c.removeMediaItem(i)}}
    fun clear(){contextIntent++;retireScratch();controller?.clearMediaItems()}
    fun playMix(plan:com.soundq.android.data.mix.SavedMix,startOccurrence:String?=null,playlistStart:String?=null,done:(Boolean)->Unit) {
        contextIntent++
        val c=controller ?: return done(false)
        if(!c.isSessionCommandAvailable(SessionCommand(SoundQLibraryService.PLAY_MIX,Bundle.EMPTY)))return done(false)
        val f=c.sendCustomCommand(SessionCommand(SoundQLibraryService.PLAY_MIX,Bundle.EMPTY),Bundle().apply {putString("planId",plan.id);putLong("version",plan.version);startOccurrence?.let {putString("startOccurrence",it)};playlistStart?.let {putString("playlistStart",it)}})
        f.addListener({done(!closed && connection.accepts(c) && runCatching {f.get().resultCode==SessionResult.RESULT_SUCCESS}.getOrDefault(false))},Executor {handler.post(it)})
    }
    fun applyArrangement(document:com.soundq.android.data.timeline.TimelineDocument,request:String,valid:()->Boolean,done:(ArrangementIdentity?)->Unit) {
        contextIntent++
        val c=controller ?: return done(null)
        if(!c.isSessionCommandAvailable(SessionCommand(SoundQLibraryService.APPLY_ARRANGEMENT,Bundle.EMPTY)))return done(null)
        val captured=state.value
        val raw=runCatching {document.nativeArrangementPayload();Json.encodeToString(document)}.getOrNull() ?: return done(null)
        if(!valid() || raw.toByteArray().size>192*1024)return done(null)
        // Read MediaController's current (including masked seek) cursor, not the
        // 500ms projection tick. Ordinary rows use source time; installed mixes
        // already use global time. Placement changes must not choose zero for us.
        val position=if(captured.arrangement?.identity?.install==c.currentMediaItem?.mediaId)c.currentPosition
            else document.clips.firstOrNull {it.occurrence==c.currentMediaItem?.mediaId}?.let {
                it.globalAt(c.currentPosition.coerceIn(it.sourceInMs,it.sourceOutMs))
            } ?: return done(null)
        val startPosition=position.coerceIn(0,document.clips.maxOf {it.globalEndMs})
        val f=c.sendCustomCommand(SessionCommand(SoundQLibraryService.APPLY_ARRANGEMENT,Bundle.EMPTY),Bundle().apply {
            putLong("positionMs",startPosition);putString("document",raw);putString("request",request);putString("service",captured.arrangementService);putString("queue",captured.sourceQueueIncarnation);putLong("accountEpoch",captured.accountEpoch)
        })
        f.addListener({
            publish()
            val accepted=runCatching {f.get().takeIf {it.resultCode==SessionResult.RESULT_SUCCESS}?.extras?.getString("acceptedArrangement")?.let {Json.decodeFromString<AcceptedArrangement>(it).withProjectedDocument()}}.getOrNull()
            done(accepted?.takeIf {!closed && connection.accepts(c) && valid() && it.document==document && it.identity==state.value.arrangement?.identity}?.identity)
        },Executor {handler.post(it)})
    }
    private var tempoRequest = 0L
    private var tempoLease: TempoPreviewLease? = null
    private var tempoRevision = 0L
    private var tempoClosed = false
    private data class TempoMotion(val lease: TempoPreviewLease, val revision: Long, val bpm: Double, val glideMs: Long)
    private var tempoLatest: TempoMotion? = null
    private var tempoInFlight = false
    fun beginTempo(identity: ArrangementIdentity, occurrence: String, source: com.soundq.android.data.timeline.TempoSourceIdentity,
        done: (TempoPreviewLease?, String?) -> Unit) {
        if (tempoLease != null) return done(null, "A BPM preview is already open. Save or Cancel it first.")
        val c = performanceController(identity) ?: return done(null, "Not playing this arrangement. Changes will be saved for the next Play.")
        val request = ++tempoRequest
        sendPerformance(c, PerformanceCommands.TEMPO_BEGIN, PerformanceCommands.target(PerformanceTarget(identity, occurrence)).apply {
            putString("source", Json.encodeToString(source))
        }) { result ->
            val lease = result?.takeIf { it.resultCode == SessionResult.RESULT_SUCCESS }?.let { PerformanceCommands.read<TempoPreviewLease>(it.extras, "lease") }
            if (request != tempoRequest || performanceController(identity) !== c) {
                if (lease != null) sendPerformance(c, PerformanceCommands.TEMPO_CANCEL, tempoArgs(lease))
                done(null, "Preview was retired.")
            } else {
                tempoLease = lease; tempoRevision = 0; tempoClosed = false
                done(lease, result?.extras?.getString("message") ?: if (lease == null) "Live preview refused. No BPM was saved. Cancel or disable the shared transition and apply it before retrying." else null)
            }
        }
    }
    private fun tempoArgs(lease: TempoPreviewLease) = PerformanceCommands.target(lease.target).apply { putString("lease", Json.encodeToString(lease)) }
    fun previewTempo(lease: TempoPreviewLease, bpm: Double, glideMs: Long = 0) {
        if (tempoLease != lease || tempoClosed) return
        tempoLatest = TempoMotion(lease, ++tempoRevision, bpm, glideMs)
        drainTempo()
    }
    private fun drainTempo() {
        if (tempoInFlight) return
        val motion = tempoLatest ?: return
        tempoLatest = null
        if (tempoLease != motion.lease || tempoClosed) return
        val c = performanceController(motion.lease.target.identity) ?: return
        tempoInFlight = true
        sendPerformance(c, PerformanceCommands.TEMPO_PREVIEW, tempoArgs(motion.lease).apply {
            putLong("revision", motion.revision); putDouble("bpm", motion.bpm); putLong("glideMs", motion.glideMs)
        }) { tempoInFlight = false; drainTempo() }
    }
    fun saveTempo(lease: TempoPreviewLease, done: (Boolean, String?) -> Unit) {
        if (tempoLease != lease || tempoClosed) return done(false, "Preview changed.")
        val c = performanceController(lease.target.identity) ?: return done(false, "Playback owner changed.")
        // MediaSession FIFO orders this one remaining motion ahead of Close.
        tempoLatest?.let { motion ->
            tempoLatest = null
            sendPerformance(c, PerformanceCommands.TEMPO_PREVIEW, tempoArgs(lease).apply {
                putLong("revision", motion.revision); putDouble("bpm", motion.bpm); putLong("glideMs", motion.glideMs)
            })
        }
        tempoClosed = true
        sendPerformance(c, PerformanceCommands.TEMPO_SAVE, tempoArgs(lease).apply { putLong("revision", tempoRevision) }) { result ->
            val ok = result?.resultCode == SessionResult.RESULT_SUCCESS
            if (tempoLease == lease) { if (ok) tempoLease = null else tempoClosed = false }
            publish(); done(ok, result?.extras?.getString("message") ?: if (!ok) "Save did not complete. Prior saved BPM is unchanged." else null)
        }
    }
    fun cancelTempo(lease: TempoPreviewLease?, done: (Boolean, String?) -> Unit = { _, _ -> }) {
        tempoRequest++
        if (lease == null) { done(true, null); return }
        if (tempoLease == lease) { tempoClosed = true; tempoLatest = null; tempoLease = null }
        val c = controller ?: return done(false, "Playback connection ended. Saved BPM is unchanged.")
        sendPerformance(c, PerformanceCommands.TEMPO_CANCEL, tempoArgs(lease)) { result ->
            publish(); done(result?.resultCode == SessionResult.RESULT_SUCCESS, result?.extras?.getString("message") ?: "Restore did not complete. Saved BPM is unchanged.")
        }
    }
    private var scratchRequest=0L
    private var lastScratchInput=0L
    private var scratchLease:ScratchLease?=null
    private data class ScratchMove(val lease:ScratchLease,val rate:Double,val event:Long)
    private var latestScratchMove:ScratchMove?=null
    private var moveInFlight=false
    private fun performanceController(identity:ArrangementIdentity):MediaController? {
        val c=controller ?: return null
        return c.takeIf {!closed&&connection.accepts(c)&&state.value.arrangement?.identity==identity&&
            c.currentMediaItem?.mediaId==identity.install&&c.sessionExtras.getLong("accountEpoch",-1)==identity.accountEpoch}
    }
    private fun sendPerformance(c:MediaController,action:String,args:Bundle,done:(SessionResult?)->Unit={}) {
        if(!c.isSessionCommandAvailable(SessionCommand(action,Bundle.EMPTY)))return done(null)
        val future=c.sendCustomCommand(SessionCommand(action,Bundle.EMPTY),args)
        future.addListener({done(runCatching {future.get()}.getOrNull())},Executor {handler.post(it)})
    }
    fun beginScratch(identity:ArrangementIdentity,occurrence:String,eventNanos:Long,done:(ScratchLease?)->Unit) {
        val c=performanceController(identity) ?: return done(null)
        if(!state.value.canPerformArrangement||scratchLease!=null)return done(null)
        val request=++scratchRequest
        lastScratchInput=eventNanos
        val target=PerformanceTarget(identity,occurrence)
        sendPerformance(c,PerformanceCommands.BEGIN,PerformanceCommands.target(target).apply {putLong("eventNanos",eventNanos)}) {result->
            val lease=result?.takeIf {it.resultCode==SessionResult.RESULT_SUCCESS}?.let {PerformanceCommands.read<ScratchLease>(it.extras,"lease")}
            if(lease==null)return@sendPerformance done(null)
            if(request!=scratchRequest || performanceController(identity)!==c || lease.target!=target) {
                sendPerformance(c,PerformanceCommands.CANCEL,PerformanceCommands.lease(lease,maxOf(android.os.SystemClock.uptimeMillis()*1_000_000L,eventNanos+1)))
                done(null)
            } else {scratchLease=lease;done(lease)}
        }
    }
    fun moveScratch(lease:ScratchLease,rate:Double,eventNanos:Long) {
        if(scratchLease!=lease||!rate.isFinite()||rate !in -8.0..8.0||eventNanos<=lastScratchInput)return
        lastScratchInput=eventNanos
        latestScratchMove=ScratchMove(lease,rate,eventNanos)
        drainScratchMove()
    }
    private fun drainScratchMove() {
        if(moveInFlight)return
        val move=latestScratchMove ?: return
        latestScratchMove=null
        if(scratchLease!=move.lease)return
        val c=performanceController(move.lease.target.identity) ?: return retireScratch()
        moveInFlight=true
        sendPerformance(c,PerformanceCommands.MOVE,PerformanceCommands.lease(move.lease,move.event).apply {putDouble("rate",move.rate)}) {
            moveInFlight=false
            if(it?.resultCode!=SessionResult.RESULT_SUCCESS&&scratchLease==move.lease)retireScratch()
            drainScratchMove()
        }
    }
    fun endScratch(lease:ScratchLease,eventNanos:Long)=finishScratch(lease,eventNanos,false)
    fun cancelScratch(lease:ScratchLease,eventNanos:Long)=finishScratch(lease,eventNanos,true)
    private fun finishScratch(lease:ScratchLease,eventNanos:Long,cancel:Boolean) {
        if(scratchLease!=lease)return
        val terminalEvent=maxOf(eventNanos,lastScratchInput+1)
        scratchRequest++;scratchLease=null;latestScratchMove=null
        val c=controller ?: return
        if(connection.accepts(c))sendPerformance(c,if(cancel)PerformanceCommands.CANCEL else PerformanceCommands.END,PerformanceCommands.lease(lease,terminalEvent))
    }
    private fun retireScratch(observedSelection:Boolean=false) {
        // A's natural EOF restores the ordinary timeline while B may have
        // a newer preview read. Observing that restore is not a user command.
        if(!observedSelection)contextIntent++
        scratchRequest++;latestScratchMove=null
        val lease=scratchLease ?: return
        finishScratch(lease,maxOf(android.os.SystemClock.uptimeMillis()*1_000_000L,lastScratchInput+1),true)
    }
    private class SyncAdmission(val identity:ArrangementIdentity) {
        var unlinkPublication:Long?=null
        var unlinkDone:((Boolean)->Unit)?=null
        fun completeUnlink(accepted:Boolean) {val done=unlinkDone;unlinkDone=null;done?.invoke(accepted)}
    }
    private val syncAdmissions=mutableMapOf<String,SyncAdmission>()
    private fun retireSyncAdmissions() {
        val retired=syncAdmissions.values.toList();syncAdmissions.clear()
        retired.forEach {it.completeUnlink(false)}
    }
    private var performancePublication=0L
    fun syncIncoming(identity:ArrangementIdentity,referenceOccurrence:String,incomingOccurrence:String,beats:Int,referenceGrid:QualifiedLiveGrid,incomingGrid:QualifiedLiveGrid,done:(Boolean)->Unit) {
        val c=performanceController(identity) ?: return done(false)
        if(incomingOccurrence in syncAdmissions)return done(false)
        val admission=SyncAdmission(identity)
        syncAdmissions[incomingOccurrence]=admission
        sendPerformance(c,PerformanceCommands.SYNC,PerformanceCommands.target(PerformanceTarget(identity,incomingOccurrence)).apply {
            putString("reference",referenceOccurrence);putInt("beats",beats)
            putString("referenceGrid",Json.encodeToString(referenceGrid));putString("incomingGrid",Json.encodeToString(incomingGrid))
        }) {result->
            // Null completion is uncertain, not permission to replay a grid.
            if(result!=null&&result.resultCode!=SessionResult.RESULT_SUCCESS&&syncAdmissions[incomingOccurrence]===admission) {
                syncAdmissions.remove(incomingOccurrence);admission.completeUnlink(false)
            }
            done(performanceController(identity)===c&&result?.resultCode==SessionResult.RESULT_SUCCESS)
        }
    }
    /** Success means this exact admission was cleared by a newer observed Off, not RPC admission. */
    fun unlinkIncoming(identity:ArrangementIdentity,incomingOccurrence:String,done:(Boolean)->Unit={}) {
        val c=performanceController(identity) ?: return done(false)
        val admission=syncAdmissions[incomingOccurrence] ?: SyncAdmission(identity).also {syncAdmissions[incomingOccurrence]=it}
        if(admission.identity!=identity||admission.unlinkDone!=null)return done(false)
        admission.unlinkDone=done
        sendPerformance(c,PerformanceCommands.UNLINK,PerformanceCommands.target(PerformanceTarget(identity,incomingOccurrence))) {result->
            if(syncAdmissions[incomingOccurrence]!==admission||admission.unlinkDone!==done)return@sendPerformance
            if(performanceController(identity)!==c) {
                syncAdmissions.remove(incomingOccurrence);admission.completeUnlink(false)
            } else if(result?.resultCode==SessionResult.RESULT_SUCCESS)admission.unlinkPublication=performancePublication
            else admission.completeUnlink(false) // Refusal/uncertainty never releases the canonical Sync latch.
        }
    }

    fun returnToSources(){retireScratch();controller?.sendCustomCommand(SessionCommand(SoundQLibraryService.RETURN_SOURCES,Bundle.EMPTY),Bundle.EMPTY)}
    fun seekArrangement(identity:ArrangementIdentity,globalMs:Long){
        val c=controller ?: return
        val accepted=state.value.arrangement ?: return
        if(accepted.identity!=identity || c.currentMediaItem?.mediaId!=identity.install || c.sessionExtras.getLong("accountEpoch",-1)!=identity.accountEpoch)return
        c.pause();c.seekTo(globalMs.coerceIn(0,c.duration.coerceAtLeast(0)))
    }
    fun undo(){contextIntent++;controller?.sendCustomCommand(SessionCommand(SoundQLibraryService.UNDO,Bundle.EMPTY),Bundle.EMPTY)}
    private fun publish() {
        if(closed)return
        val c=controller ?: return
        if(!connection.accepts(c)) return
        if(projectedRevision!=queueRevision) {
            projectedQueue=(0 until c.mediaItemCount).mapNotNull {i -> val m=c.getMediaItemAt(i)
                if(m.mediaId.startsWith(DISCOVERY_PREVIEW_PREFIX))return@mapNotNull null
                val extras=m.mediaMetadata.extras
                val manual=extras?.getBoolean("manual")==true
                val origin=QueueOrigin.read(extras?.getString("origin"),manual)
                val reason=extras?.getString("radioReason").takeIf {origin==QueueOrigin.Continuation && !manual}
                QueueOccurrence(m.mediaId,extras?.getLong("trackId") ?: 0,m.mediaMetadata.title?.toString().orEmpty(),m.mediaMetadata.artist?.toString().orEmpty(),
                    manual,extras?.getLong("durationMs") ?: 0,origin,PlaybackRef.read(extras?.getString("playbackRef")),
                    RadioReason.entries.firstOrNull {it.wire==reason}?.wire,
                    radioToken=extras?.getString("radioToken"),
                    wholeLibrary=origin==QueueOrigin.Context && !manual && extras?.getBoolean("wholeLibrary")==true)
            }
            projectedRevision=queueRevision
        }
        val accepted=c.sessionExtras.getString("acceptedArrangement")?.let {runCatching {Json.decodeFromString<AcceptedArrangement>(it).withProjectedDocument()}.getOrNull()}?.takeIf {
            it.identity.install==c.currentMediaItem?.mediaId && it.identity.accountEpoch==c.sessionExtras.getLong("accountEpoch",-1)
        }
        val source=when {
            c.currentMediaItem?.mediaId?.startsWith(DISCOVERY_PREVIEW_PREFIX)==true -> PlaybackSource.DiscoveryPreview
            accepted!=null -> PlaybackSource.Arrangement
            c.currentMediaItem?.mediaId?.startsWith("mix:")==true || c.currentMediaItem?.localConfiguration?.uri?.scheme=="soundqmix" -> PlaybackSource.SavedMix
            else -> PlaybackSource.Queue
        }
        val queue=accepted?.sources ?: if(source==PlaybackSource.Queue)projectedQueue else emptyList()
        val deviceOwner=c.sessionExtras.getString("selectedDeviceOwner")?.takeIf {it.length<=4096}
            ?.let {runCatching {Json.decodeFromString<SelectedDevicePlaybackOwner>(it)}.getOrNull()}?.takeIf {
                source==PlaybackSource.Queue&&c.currentMediaItem?.mediaMetadata?.extras?.getBoolean("localOnly")==true&&
                    it.occurrence==c.currentMediaItem?.mediaId&&queue.singleOrNull {row->row.occurrenceId==it.occurrence}?.ref==it.ref
            }
        val selected=c.currentMediaItem?.mediaId
        val localOnly=c.currentMediaItem?.mediaMetadata?.extras?.getBoolean("localOnly")==true
        val clockScope=listOf(c.sessionExtras.getString("incarnation"),c.sessionExtras.getLong("accountEpoch",-1),
            c.sessionExtras.getString("sourceQueueIncarnation"),source,localOnly,c.sessionExtras.getString("arrangementService"))
        val previous=mutable.value
        if(observedSelectionClockScope!=clockScope){observedSelectionClockScope=clockScope;observedSelectionScopeRevision++}
        if(previous.selectedOccurrence==selected&&previous.selectedDeviceOwner!=deviceOwner)observedSelectionScopeRevision++
        // Extras/publication can see the new item before its transition callback. Count
        // it once either way; keep the legacy synchronous draft/startup fence intact.
        observeClockOccurrence(selected)
        val selection=listOf(c.sessionExtras.getString("incarnation"),c.sessionExtras.getLong("accountEpoch",-1),c.sessionExtras.getString("sourceQueueIncarnation"),source,selected,localOnly,deviceOwner)
        if(observedSelection!=selection){contextError=null;observedSelection=selection;retireSelection()}
        val playAlong=c.sessionExtras.getString(PLAY_ALONG_SOURCE)?.takeIf {it.length<=1024}
            ?.let {runCatching {Json.decodeFromString<SelectedPlayAlongSource>(it)}.getOrNull()}
            ?.takeIf {source==PlaybackSource.Queue && it.accountEpoch==c.sessionExtras.getLong("accountEpoch",-1) &&
                it.occurrence==c.currentMediaItem?.mediaId && queue.singleOrNull {row->row.occurrenceId==it.occurrence}?.trackId==it.trackId}
        val decks=PerformanceCommands.read<Map<String,PerformanceDeck>>(c.sessionExtras,PerformanceCommands.DECKS).orEmpty().filter {(id,deck)->id==deck.target.occurrence&&deck.target.identity==accepted?.identity}.entries.take(4).associate {it.toPair()}
        val completedUnlinks=syncAdmissions.entries.toList().mapNotNull {(occurrence,admission)->
            val retired=admission.identity!=accepted?.identity
            val observed=admission.unlinkPublication?.let {performancePublication>it&&decks[occurrence]?.syncState==LiveSyncState.Off}==true
            if((retired||observed)&&syncAdmissions.remove(occurrence,admission))admission to !retired else null
        }
        mutable.value=PlaybackProjection(PlaybackProjection.Connection.Connected,c.mediaMetadata.title?.toString(),c.isPlaying,c.isCommandAvailable(Player.COMMAND_PLAY_PAUSE)&&c.mediaItemCount>0,
            c.mediaMetadata.artist?.toString().orEmpty(),queue,c.currentMediaItem?.mediaId,c.currentPosition.coerceAtLeast(0),c.duration.coerceAtLeast(0),
            c.hasNextMediaItem() || (source == PlaybackSource.Queue && selected != null && c.isPlaying && canSkipRadio(selected)),
            source!=PlaybackSource.DiscoveryPreview&&(c.hasPreviousMediaItem()||c.currentPosition>0),c.shuffleModeEnabled,c.repeatMode,
            if(c.playerError!=null) "Audio could not be played. Retry playback." else contextError,c.playbackState==Player.STATE_BUFFERING,c.sessionExtras.getBoolean("canUndo"),queueRevision,c.currentMediaItem?.mediaMetadata?.extras?.getBoolean("localOnly")==true,c.sessionExtras.getString("incarnation") ?: "redacted",c.sessionExtras.getLong("accountEpoch",-1),source,accepted,c.sessionExtras.getString("arrangementService").orEmpty(),c.sessionExtras.getString("sourceQueueIncarnation").orEmpty(),selectionIncarnation,
            canPlayMix=c.isSessionCommandAvailable(SessionCommand(SoundQLibraryService.PLAY_MIX,Bundle.EMPTY)),
            canAuditionArrangement=source!=PlaybackSource.DiscoveryPreview&&c.isSessionCommandAvailable(SessionCommand(SoundQLibraryService.APPLY_ARRANGEMENT,Bundle.EMPTY)),
            tempoPreview=PerformanceCommands.read<TempoPreviewState>(c.sessionExtras,PerformanceCommands.TEMPO_STATE),
            clockAuthority=c.sessionExtras.getString("playbackClock")?.takeIf {it.length<=96*1024}?.let {runCatching {Json.decodeFromString<PlaybackClockAuthority>(it)}.getOrNull()},
            performanceDecks=decks,
            listeningSpeed=c.sessionExtras.getString(LISTENING_SPEED_STATE)?.takeIf {it.length<=4096&&c.isSessionCommandAvailable(SessionCommand(SET_LISTENING_SPEED,Bundle.EMPTY))}
                ?.let {runCatching {Json.decodeFromString<ListeningSpeedState>(it)}.getOrNull()}?.takeIf {it.occurrence==c.currentMediaItem?.mediaId},
            canPerformArrangement=accepted!=null&&c.sessionExtras.getBoolean("canPerformArrangement")&&c.isSessionCommandAvailable(SessionCommand(PerformanceCommands.BEGIN,Bundle.EMPTY)),
            playRequested=c.playWhenReady,
            failureRevision=failureEvents.revision,selectedDeviceOwner=deviceOwner,playAlongSource=playAlong,
            clockSeekAppend=c.sessionExtras.getString(CLOCK_APPEND_PUBLICATION)?.takeIf {it.length<=512}
                ?.let {runCatching {Json.decodeFromString<ClockSeekAppend>(it)}.getOrNull()},
            clockOccurrenceRevision=observedSelectionOccurrenceRevision,clockScopeRevision=observedSelectionScopeRevision,
            clockPreviousOccurrence=observedSelectionPreviousMediaId,
            previewArtwork=if(source==PlaybackSource.DiscoveryPreview)c.currentMediaItem?.mediaMetadata?.artworkUri?.toString() else null)
        completedUnlinks.forEach {(admission,observed)->admission.completeUnlink(observed)}
    }
    override fun close(){if(closed)return;cancelTempo(tempoLease);retireScratch();closed=true;handler.removeCallbacks(reconnect);handler.removeCallbacks(tick);connection.close();controller=null;retireSyncAdmissions();projectedQueue=emptyList()}
}
