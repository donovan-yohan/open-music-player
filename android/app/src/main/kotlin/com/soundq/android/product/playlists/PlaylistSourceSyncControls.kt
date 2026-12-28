package com.soundq.android.product.playlists
import androidx.compose.runtime.Composable
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Text
import com.soundq.android.data.playlists.PlaylistId
import com.soundq.android.data.playlists.PlaylistSourceSyncState
import com.soundq.android.data.playlists.SourceSyncSaveFailure
import com.soundq.designsystem.*

class PlaylistSourceSyncUi(
    val state: PlaylistSourceSyncState,
    val writeReady: Boolean,
    val onSync: () -> Unit,
    val onRead: () -> Unit,
) {
    fun offersSync(id: PlaylistId) = state.playlist==id && state.observation?.eligible==true && !state.uncertain
}

@Composable fun PlaylistSourceSyncControls(state:PlaylistSourceSyncState,onSync:()->Unit,onRead:()->Unit,writeReady:Boolean=false) {
 val source=state.observation
 if(source==null){if(state.error){Text("Could not read source status.",style=SoundQ.typography.caption);SoundQButton("Read sync status",onRead,enabled=!state.busy,variant=SoundQButtonVariant.Secondary)};return}
 val plain = !source.eligible && source.binding == 0L && source.reason == null
 if((plain || (source.eligible && writeReady)) && source.operation==null && !state.error && !state.uncertain && !state.readbackFailed)return
 Column {
  if(!source.eligible)Text("Source unavailable—relink required",style=SoundQ.typography.caption)
  else if(state.uncertain)SoundQButton("Retry sync request",onSync,enabled=writeReady&&!state.busy&&source.operation?.let {it.active&&!it.accepted}!=true,variant=SoundQButtonVariant.Secondary)
  source.operation?.let {op->
   val text=when {
    op.status=="superseded"->"A newer manual sync replaced this operation. Read current source status."
    !op.accepted&&op.status=="failed"->"Source could not be synchronized. This operation did not change playlist membership."
    !op.accepted->"Reading source…"
    state.readbackFailed->"Source sync accepted."
    op.active->"Source membership updated: ${op.added} added, ${op.removed} removed. ${op.pending} acquisitions pending."
    op.failed>0->"Source membership updated: ${op.added} added, ${op.removed} removed; ${op.failed} entries unavailable or failed."
    else->"Source membership synchronized: ${op.added} added, ${op.removed} removed"+(if(op.reordered)"; order updated."else ".")
   }
   Text(text,style=SoundQ.typography.caption)
  }
  if(!writeReady||state.error||state.readbackFailed||state.uncertain||source.operation?.status=="superseded"){
   if(state.readbackFailed)Text("Could not refresh the playlist. Read sync status to try again.",style=SoundQ.typography.caption)
   val notice=when(state.saveFailure){
    SourceSyncSaveFailure.Request->"Could not save sync request. No new request was sent."
    SourceSyncSaveFailure.Receipt->"Could not save sync status. Read sync status to try again."
    null->when {
     state.readbackFailed->null
     state.uncertain->"Sync acknowledgement is unknown. Read its status or retry the same request."
     state.error->"Could not read sync status."
     else->null
    }
   }
   if(notice!=null)Text(notice,style=SoundQ.typography.caption)
   SoundQButton("Read sync status",onRead,enabled=!state.busy,variant=SoundQButtonVariant.Secondary)
  }
 }
}
