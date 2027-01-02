package com.soundq.android.product.discovery

import android.content.Context
import android.widget.Toast
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.soundq.android.data.catalog.RecordingMbid
import com.soundq.android.data.discovery.*
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.data.imports.ImportView
import com.soundq.android.data.imports.RowImport
import com.soundq.designsystem.SoundQRowImport
import com.soundq.android.product.ProductViewModel
import kotlinx.coroutines.*

/** Metadata rows have no source link until one is found, so their import is keyed by recording. */
internal fun recordingImportRow(recording:RecordingMbid)="recording:${recording.value}"

@Composable internal fun rememberDiscoveryRowActions(model:ProductViewModel,view:DiscoveryView?,root:RadarArtworkRoute,shown:Boolean):DiscoveryRowActions {
    val lifecycle=LocalLifecycleOwner.current.lifecycle
    val context=LocalContext.current.applicationContext
    val work=rememberCoroutineScope()
    val actions=remember(model,view,root,shown,lifecycle) {DiscoveryRowActions(model,context,work,root)}
    DisposableEffect(actions) {
        fun sync()=actions.setActive(shown&&view!=null&&lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED))
        val observer=LifecycleEventObserver {_,_->sync()}
        lifecycle.addObserver(observer);sync()
        onDispose {actions.setActive(false);lifecycle.removeObserver(observer)}
    }
    return actions
}

/** Main-owned row intents. Retiring a pending read never stops accepted playback or an entered import. */
internal class DiscoveryRowActions(private val model:ProductViewModel,private val applicationContext:Context,
    private val work:CoroutineScope,private val root:RadarArtworkRoute) {
    private class Pending(val row:Any) {var job:Job?=null}
    private var preview by mutableStateOf<Pending?>(null)
    private var resolvingAdd by mutableStateOf<Pending?>(null)
    var surface by mutableStateOf<RadarArtworkRoute?>(null)
        private set

    fun setActive(active:Boolean) {
        if(active) {if(surface==null)surface=RadarArtworkRoute(root=root)}
        else retire()
    }
    fun renew() {if(surface!=null){retire();surface=RadarArtworkRoute(root=root)}}
    private fun retire() {
        surface?.retire();surface=null
        preview?.job?.cancel();preview=null
        resolvingAdd?.job?.cancel();resolvingAdd=null
        notes=emptyMap()
    }
    fun pending(row:Any)=preview?.row===row
    val adding get()=resolvingAdd!=null
    /** Resolving is local to this visit; everything later belongs to the import itself. */
    fun importing(row:Any,import:RowImport)=if(resolvingAdd?.row===row)SoundQRowImport.Active else when(import) {
        RowImport.Idle->SoundQRowImport.Idle
        RowImport.Active->SoundQRowImport.Active
        RowImport.Complete->SoundQRowImport.Complete
        RowImport.Failed->SoundQRowImport.Failed
        RowImport.Unknown->SoundQRowImport.Unknown
    }
    /** What went wrong on a row, shown there in place of its uploader until it is tried again. */
    var notes by mutableStateOf<Map<Any,String>>(emptyMap())
        private set
    var notesOnRows=false
    private fun fail(row:Any,message:String) {if(notesOnRows)notes=notes+(row to message) else feedback(message)}
    private fun feedback(message:String) {Toast.makeText(applicationContext,message,Toast.LENGTH_SHORT).show()}

    fun preview(view:DiscoveryView,row:Any,title:String,artist:String,artwork:String?,current:()->Boolean,source:(()->Boolean)->ImportSource?) {
        if(!current()||!model.graph.session.remoteCurrent(view.scope)||pending(row))return
        val command=model.controller.captureContextRead(preview=true)
        if(!command()){fail(row,DiscoverCopy.COULD_NOT_PLAY);return}
        preview?.job?.cancel()
        notes=notes-row
        val request=Pending(row).also {preview=it}
        // Start on Main immediately so even a cancelled parent runs matching cleanup.
        request.job=work.launch(start=CoroutineStart.UNDISPATCHED) {
            val active=coroutineContext.job
            fun valid()=active.isActive&&current()
            val watcher=launch {
                // Playback commands and repository changes may happen while no bytes arrive.
                while(valid()&&command())delay(50)
                active.cancel()
            }
            try {
                val exact=withContext(Dispatchers.IO) {
                    fun lookupCurrent()=valid()&&command()
                    if (lookupCurrent()) source(::lookupCurrent) else null
                }
                if(preview!==request||!valid()||!command())return@launch
                if (exact==null) fail(row,DiscoverCopy.COULD_NOT_PLAY)
                else if (!model.controller.startDiscoveryPreview(view.scope,exact,title,artist,artwork,wireValid=::valid) {valid()&&command()} && valid() && command())
                    fail(row,DiscoverCopy.COULD_NOT_PLAY)
            }catch(e:CancellationException){throw e}
            catch(_:Exception){if(preview===request&&valid()&&command())fail(row,DiscoverCopy.COULD_NOT_PLAY)}
            finally {
                watcher.cancel()
                if(preview===request)preview=null
            }
        }
    }

    fun addSource(view:DiscoveryView,intake:ImportView,results:SourceResults,row:SourceCandidate,current:()->Boolean) {
        if(!current())return
        notes=notes-row
        val choice=if(model.graph.discovery.expired(results))null else model.graph.discovery.sourceRowChoice(view,results,row,current) ?: return
        if(choice==null||model.graph.imports.sourceSessionConsumed(choice))resolveAdd(row,current) {valid->
            val fresh=withContext(Dispatchers.IO) {model.graph.discovery.freshRowChoice(view,results,row,current)}
            if(!valid())return@resolveAdd
            // The confirmation outlives this read, so it keeps the row's own guard.
            if(fresh==null||!model.graph.imports.prepareDiscoverySource(intake,fresh))fail(row,DiscoverCopy.COULD_NOT_ADD)
        } else if(!model.graph.imports.prepareDiscoverySource(intake,choice))fail(row,DiscoverCopy.COULD_NOT_ADD)
    }

    fun addRecording(view:DiscoveryView,intake:ImportView,song:RadarSong,current:()->Boolean) =
        addRecording(view,intake,song,song.recording,current)

    fun addRecording(view:DiscoveryView,intake:ImportView,row:Any,recording:RecordingMbid,current:()->Boolean) {
        if(model.imports.value.pending)return
        resolveAdd(row,current) {valid->
            val source=withContext(Dispatchers.IO) {if(valid())model.graph.api.recordingSource(view.scope,recording,valid) else null}
            if(!valid())return@resolveAdd
            if(source==null)fail(row,DiscoverCopy.COULD_NOT_ADD)
            // The independent route guard survives this read's successful completion.
            else if(!model.addDiscoveryLink(intake,source,recordingImportRow(recording),current))fail(row,DiscoverCopy.COULD_NOT_ADD)
        }
    }

    private fun resolveAdd(row:Any,current:()->Boolean,resolve:suspend (()->Boolean)->Unit) {
        if(!current()||adding)return
        val request=Pending(row).also {resolvingAdd=it}
        request.job=work.launch(start=CoroutineStart.UNDISPATCHED) {
            val active=coroutineContext.job
            fun valid()=active.isActive&&resolvingAdd===request&&current()
            try {resolve(::valid)}
            catch(e:CancellationException){throw e}
            catch(_:Exception){if(valid())fail(row,DiscoverCopy.COULD_NOT_ADD)}
            finally {if(resolvingAdd===request)resolvingAdd=null}
        }
    }
}
