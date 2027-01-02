package com.soundq.android.product.imports

import androidx.compose.foundation.layout.*
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.LibraryChanges
import com.soundq.android.data.discovery.AddPhase
import com.soundq.android.data.discovery.SongAdd
import com.soundq.android.data.imports.ImportBatchProgress
import com.soundq.android.product.ProductViewModel
import com.soundq.android.product.discovery.DiscoverCopy
import com.soundq.designsystem.*

/** Root app lifetime, deliberately independent of tabs, ImportView and playback ticks. */
@Composable internal fun ImportProgressLifecycle(model:ProductViewModel) {
    val lifecycle=LocalLifecycleOwner.current.lifecycle
    DisposableEffect(model,lifecycle) {
        fun sync() {model.importProgressForeground(lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))}
        val observer=LifecycleEventObserver {_,_->sync()}
        lifecycle.addObserver(observer);sync()
        onDispose {model.importProgressForeground(false);lifecycle.removeObserver(observer)}
    }
}

@Composable internal fun ImportProgressStrip(model:ProductViewModel,onOpen:()->Unit) {
    val progress by model.importProgress.collectAsStateWithLifecycle()
    val captured=progress?.takeIf(model::ownsImportProgress) ?: return
    // Adds made in Discover are named. Anything else in the batch keeps the counts.
    val adds by model.graph.musicAdds.state.collectAsStateWithLifecycle()
    val changes by model.graph.musicAdds.changes.collectAsStateWithLifecycle()
    val songs=remember(captured,adds,changes) {model.graph.musicAdds.batch(captured)?.let {songProgress(it,changes)}}
    ImportProgressContent(captured,
        {if(model.ownsImportProgress(captured))onOpen()},
        {model.dismissImportProgress(captured)},songs)
}

internal class SongProgress(val text:String,val spoken:String,val busy:Boolean,/** Two sentences, which must not be cut. */ val whole:Boolean=false)
/** Working first, then a failure, then the newest song that is really in the Library. */
internal fun songProgress(songs:List<SongAdd>,changes:LibraryChanges=LibraryChanges()):SongProgress {
    val busy=songs.filter {it.busy}
    val failed=songs.lastOrNull {it.phase==AddPhase.Failed}
    val unsure=songs.lastOrNull {it.phase==AddPhase.Unknown}
    return when {
        busy.size==1->DiscoverCopy.stripAdding(busy.single().song.title).let {SongProgress(it,it,true)}
        busy.isNotEmpty()->DiscoverCopy.stripAdding(busy.size).let {SongProgress(it,it,true)}
        failed?.copy?.let(changes::copy)!=null->DiscoverCopy.couldNotReplace(failed.song.title).let {SongProgress(it,it,false,whole=true)}
        failed!=null->DiscoverCopy.couldNotAdd(failed.song.title).let {SongProgress(it,it,false)}
        unsure!=null->SongProgress("Check Imports","Check Imports",false)
        songs.last().replaces->DiscoverCopy.stripReplaced(songs.last().song.title).let {SongProgress(it,it,false)}
        else->songs.last().song.title.let {SongProgress(DiscoverCopy.stripAdded(it),DiscoverCopy.stripAddedSpoken(it),false)}
    }
}

/** No wrapper, spacer or reserved height is emitted at idle. The player below draws its own top edge. */
@Composable internal fun ImportProgressContent(progress:ImportBatchProgress?,onOpen:()->Unit,onDismiss:()->Unit,songs:SongProgress?=null) {
    if(progress==null)return
    Row(Modifier.fillMaxWidth().heightIn(min=48.dp).padding(start=SoundQ.spacing.gutter),verticalAlignment=Alignment.CenterVertically,
        horizontalArrangement=Arrangement.spacedBy(SoundQ.spacing.small)) {
        if(songs?.busy ?: (progress.active>0))CircularProgressIndicator(Modifier.size(16.dp),color=SoundQ.colors.primary,strokeWidth=2.dp)
        Text(songs?.text ?: importProgressText(progress),Modifier.weight(1f).semantics {
            liveRegion=LiveRegionMode.Polite
            if(songs!=null)contentDescription=songs.spoken
        },style=SoundQ.typography.caption,color=SoundQ.colors.text,maxLines=if(songs==null||songs.whole)Int.MAX_VALUE else 1,overflow=TextOverflow.Ellipsis)
        SoundQIconButton(SoundQIcon.Info,"Open Imports",onOpen,outlined=false)
        SoundQIconButton(SoundQIcon.Close,"Dismiss import progress",onDismiss,outlined=false)
    }
}

internal fun importProgressText(progress:ImportBatchProgress):String {
    val facts=buildList {
        if(progress.active>0)add("${progress.active} active")
        if(progress.complete>0)add("${progress.complete} complete")
        if(progress.failed>0)add("${progress.failed} failed")
        if(progress.unknown>0)add("${progress.unknown} unknown")
        if(progress.needsChecking)add("Check Imports")
    }
    return "This batch · "+facts.joinToString(" · ")
}
