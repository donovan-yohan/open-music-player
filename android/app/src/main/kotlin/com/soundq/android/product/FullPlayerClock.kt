package com.soundq.android.product

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import com.soundq.android.playback.*
import com.soundq.designsystem.*
import kotlinx.coroutines.delay

/** The captured target is visual only; transport and cue timing still use accepted playback. */
private class ClockSeekReceipt(origin:PlaybackProjection,private val mode:PlayerClockMode,destination:ClockDestination,appendRequest:String?,
    val positionMs:Long,val totalMs:Long,val songStartsMs:List<Long>) {
    private val custody=ClockSeekCustody(origin,destination,appendRequest)
    private var active=true
    var pending by mutableStateOf(true)
    var loading by mutableStateOf(false)
    var failure by mutableStateOf(false)
    fun accepts(p:PlaybackProjection,currentMode:PlayerClockMode):Boolean {
        active=active&&currentMode==mode&&custody.accepts(p)
        return active
    }
}
@Composable internal fun FullPlayerClock(p:PlaybackProjection,routeCurrent:()->Boolean={true},
    seek:(PlaybackProjection,PlayerClockMode,Long,()->Boolean,String,(Boolean)->Unit)->Unit) =
    PlayerClockContent(p,seek,routeCurrent,songContent=null)

@Composable internal fun FullPlayerClock(
    p:PlaybackProjection,
    seek:(PlaybackProjection,PlayerClockMode,Long,()->Boolean,(Boolean)->Unit)->Unit,
    routeCurrent:()->Boolean,
    songContent:(@Composable (Long?, ((Long)->Unit)?)->Unit)?,
) = PlayerClockContent(p,{captured,mode,position,valid,_,done->seek(captured,mode,position,valid,done)},routeCurrent,songContent)

@Composable private fun PlayerClockContent(
    p:PlaybackProjection,
    seek:(PlaybackProjection,PlayerClockMode,Long,()->Boolean,String,(Boolean)->Unit)->Unit,
    routeCurrent:()->Boolean,
    songContent:(@Composable (Long?, ((Long)->Unit)?)->Unit)?,
) {
    var chosenMode by rememberSaveable(p.accountEpoch,p.arrangementService) {mutableStateOf(PlayerClockMode.Song)}
    val mode=if(songContent==null)chosenMode else PlayerClockMode.Song
    val latestMode by rememberUpdatedState(mode)
    val live=remember {java.util.concurrent.atomic.AtomicBoolean(true)}
    DisposableEffect(live){onDispose {live.set(false)}}
    val clock=remember(p,mode) {projectPlayerClock(p,mode)}
    // Source/choice changes retire an in-progress gesture. Harmless clock ticks do not.
    val seekSource=p.playAlongSource.takeIf {songContent!=null}
    val identity=listOf(mode,p.accountEpoch,p.arrangementService,p.sourceQueueIncarnation,p.selectionIncarnation,p.selectedOccurrence,p.sessionIdentity,p.source,p.connection,p.localOnly,seekSource)
    var scrubGeneration by remember {mutableLongStateOf(0L)}
    val capturedGeneration=scrubGeneration
    val owner=remember(identity,p.clockAuthority,clock.totalMs,capturedGeneration) {Any()}
    // Draft ownership is stricter than an admitted request's expected destination.
    var draft by remember(owner){mutableStateOf<Long?>(null)}
    // The lanes stay mounted across repeat; the old boundary's pending seek must not.
    var receipt by remember(seekSource) {mutableStateOf<ClockSeekReceipt?>(null)}
    val currentIdentity by rememberUpdatedState(identity)
    val currentOwner by rememberUpdatedState(owner)
    val currentProjection by rememberUpdatedState(p)
    val currentRoute by rememberUpdatedState {routeCurrent()}
    if(receipt!=null&&(!routeCurrent()||receipt?.accepts(p,mode)==false))receipt=null
    val pendingReceipt=receipt?.takeIf {it.pending}
    val pending=pendingReceipt!=null
    val loading=pendingReceipt?.loading==true
    LaunchedEffect(pendingReceipt) {
        if(pendingReceipt!=null) {
            delay(3_000)
            if(receipt===pendingReceipt&&pendingReceipt.pending&&currentRoute())pendingReceipt.loading=true
        }
    }
    val failure=receipt?.failure==true
    // A queue append or duration correction must not move the pending thumb.
    val total=pendingReceipt?.totalMs ?: clock.totalMs
    val seekable=clock.destination(0)!=null
    val scrubEnabled=seekable&&!pending
    val canScrub={scrubEnabled&&routeCurrent()&&live.get()&&currentOwner===owner&&scrubGeneration==capturedGeneration&&receipt?.pending!=true}
    fun commit(position:Long,fromCue:Boolean=false) {
        if(!canScrub())return
        val destination=clock.destination(position) ?: return
        draft=null
        if(fromCue)scrubGeneration++
        val request=java.util.UUID.randomUUID().toString()
        val admitted=ClockSeekReceipt(p,mode,destination,request.takeIf {songContent==null},position,checkNotNull(clock.totalMs),clock.songStartsMs)
        receipt=admitted
        val valid={live.get()&&routeCurrent()&&(songContent==null||currentIdentity==identity)&&receipt===admitted&&admitted.accepts(currentProjection,latestMode)}
        // The controller publishes the acknowledged position before delivering success.
        seek(p,mode,position,valid,request) {ok->if(valid()){admitted.pending=false;admitted.failure=!ok}}
    }
    if(songContent==null)Row(Modifier.selectableGroup().testTag("player-clock-choice"),verticalAlignment=Alignment.CenterVertically) {
        PlayerClockMode.entries.forEach {choice->
            Box(Modifier.widthIn(min=88.dp).heightIn(min=48.dp)
                .semantics {contentDescription=if(choice==PlayerClockMode.Song)"Current song clock" else "Whole queue clock"}
                .selectable(mode==choice,role=Role.RadioButton,onClick={if(chosenMode!=choice){draft=null;scrubGeneration++;receipt=null;chosenMode=choice}}),contentAlignment=Alignment.Center) {
                Text(if(choice==PlayerClockMode.Song)"Song" else "Queue",color=if(mode==choice)SoundQ.colors.focus else SoundQ.colors.muted,style=SoundQ.typography.caption)
            }
        }
    }
    val progressLabel=if(mode==PlayerClockMode.Song)"Playback position" else "Queue playback position"
    val progressSemantics=if(total!=null)Modifier.semantics {
        contentDescription=progressLabel
        if(loading){stateDescription="Seeking";liveRegion=LiveRegionMode.Polite}
    }
        else Modifier.clearAndSetSemantics {contentDescription=progressLabel;stateDescription="Duration unavailable";disabled();progressBarRangeInfo=ProgressBarRangeInfo.Indeterminate}
    songContent?.invoke(draft ?: clock.elapsedMs,if(scrubEnabled){{position->commit(position,fromCue=true)}} else null)
    val elapsed=pendingReceipt?.positionMs ?: draft ?: clock.elapsedMs
    val preview=draft?.let {position->
        val occurrence=clock.destination(position)?.occurrence ?: return@let null
        val rows=remember(p.queue) {p.queue.associateBy {it.occurrenceId}}
        val row=rows[occurrence]
        when {
            row!=null->PlaybackScrubTrack(occurrence,row.title,row.artist)
            occurrence==p.selectedOccurrence&&p.title!=null->PlaybackScrubTrack(occurrence,p.title,p.artist)
            else->null
        }
    }
    val slider=Modifier.fillMaxWidth().heightIn(min=48.dp).testTag("player-clock-progress").then(progressSemantics)
    SoundQScrubSlider(pendingReceipt?.positionMs ?: clock.elapsedMs,total,seekable||pending,owner,
        onPreview={if(it==null||canScrub())draft=it},onSeek={commit(it)},
        clockLabel="${elapsed?.let(::formatSongTime) ?: "—"} / ${total?.let(::formatSongTime) ?: "—"}",
        modifier=slider,clockModifier=Modifier.fillMaxWidth().testTag("player-clock-time"),canScrub=canScrub,
        seekPending=pending,seekLoading=loading,previewTrack=preview,
        songStartsMs=pendingReceipt?.songStartsMs ?: clock.songStartsMs)
    val status=when {pending->null;failure->"Seek not confirmed. Try again.";clock.elapsedMs==null->if(mode==PlayerClockMode.Queue)"Queue clock unavailable" else "Song clock unavailable";total==null->"Duration unavailable";else->null}
    if(status!=null)Text(status,Modifier.semantics {liveRegion=LiveRegionMode.Polite},style=SoundQ.typography.caption,color=if(failure)SoundQ.colors.error else SoundQ.colors.muted)
}
