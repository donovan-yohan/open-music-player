package com.soundq.android.clockconsumer

import androidx.compose.runtime.*
import com.soundq.designsystem.PlaybackScrubTrack

// UI collaborator recorders, NOT Material, semantics/layout or Android-node implementations.
internal open class Modifier(val choice:(()->Unit)?=null) {companion object:Modifier()}
internal fun Modifier.selectableGroup()=this
internal fun Modifier.testTag(s:String)=this
internal fun Modifier.widthIn(min:Int)=this
internal fun Modifier.heightIn(min:Int)=this
internal fun Modifier.fillMaxWidth()=this
internal fun Modifier.then(m:Modifier)=this
internal fun Modifier.selectable(selected:Boolean,role:Role,onClick:()->Unit)=Modifier(onClick)
internal fun Modifier.semantics(block:Semantics.()->Unit)=this.also {Semantics().block()}
internal fun Modifier.clearAndSetSemantics(block:Semantics.()->Unit)=semantics(block)
internal class Semantics {var contentDescription="";var stateDescription="";var progressBarRangeInfo=ProgressBarRangeInfo.Indeterminate;var liveRegion=LiveRegionMode.Polite;fun disabled(){} }
internal object ProgressBarRangeInfo {val Indeterminate=this}
internal enum class Role {RadioButton}
internal enum class LiveRegionMode {Polite}
internal object Alignment {val CenterVertically=0;val Center=0}
internal val Int.dp:Int get()=this
internal object SoundQ {object colors {val focus=0;val muted=1;val error=2};object typography {val caption=0;val mono=1}}
internal class Recording {
    val texts=mutableListOf<String>()
    val choices=mutableListOf<()->Unit>()
    var change:(Float)->Unit={error("No slider")}
    var finish:()->Unit={error("No slider")}
    var enabled=false
    var positionMs:Long?=null
    var seekPending=false
    var seekLoading=false
    var songStartsMs:List<Long> = emptyList()
    var previewTrack:PlaybackScrubTrack?=null
    val failures=FailureToasts()
}
/** What the clock tells the app's toast owner. PlayerFailureFeedbackTest proves the toast itself. */
internal class FailureToasts {
    var started=0;var ended=0;var failed=0
    fun seekStarted():(Boolean)->Unit {started++;return {if(it)failed++;ended++}}
}
@Composable internal fun failureToasts()=LocalRecording.current.failures
internal val LocalRecording=staticCompositionLocalOf<Recording>{error("No recording")}
@Composable @NonRestartableComposable internal fun Row(modifier:Modifier,verticalAlignment:Int,content:@Composable ()->Unit)=content()
@Composable @NonRestartableComposable internal fun Box(modifier:Modifier,contentAlignment:Int,content:@Composable ()->Unit) {
    val r=LocalRecording.current
    modifier.choice?.let {click->SideEffect {r.choices+=click}}
    content()
}
@Composable @NonRestartableComposable internal fun Text(text:String,modifier:Modifier=Modifier,color:Int=0,style:Int=0,textAlign:androidx.compose.ui.text.style.TextAlign?=null) {
    val r=LocalRecording.current
    SideEffect {r.texts+=text}
}
@Composable @NonRestartableComposable internal fun SoundQScrubSlider(positionMs:Long?,durationMs:Long?,enabled:Boolean,gestureOwner:Any?,
    onPreview:(Long?)->Unit,onSeek:(Long)->Unit,clockLabel:String,modifier:Modifier,clockModifier:Modifier,canScrub:()->Boolean,
    seekPending:Boolean=false,seekLoading:Boolean=false,previewTrack:PlaybackScrubTrack?=null,songStartsMs:List<Long> = emptyList()) {
    val r=LocalRecording.current
    var draft by remember(gestureOwner) {mutableStateOf<Long?>(null)}
    SideEffect {
        r.change={fraction->if(canScrub()) {draft=durationMs?.let {(it*fraction.toDouble()).toLong()};onPreview(draft)}}
        r.finish={val target=draft;draft=null;onPreview(null);if(target!=null&&canScrub())onSeek(target)}
        r.enabled=enabled&&!seekPending
        r.positionMs=positionMs
        r.seekPending=seekPending
        r.seekLoading=seekLoading
        r.songStartsMs=songStartsMs
        r.previewTrack=previewTrack
        r.texts+=clockLabel
    }
}
