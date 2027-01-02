package com.soundq.android.product

import android.content.Context
import android.widget.Toast

/** Root-owned delivery receipt only: never changes the canonical error or transport.
 * Revisions come from accepted controller error events, not cursor/preparation polling.
 * Consume ineligible failures too, so foreground/panel return cannot replay them.
 * One toast at a time: a newer failure takes the place of the one on screen. */
internal class PlayerFailureFeedback(private val context:Context):AutoCloseable {
    private var observedRevision:Long?=null
    private var owner:Any?=null
    private var eligible=false
    private var toast:Toast?=null
    /** The toast repeats an error the player still holds, so it goes when that error clears. */
    private var retained=false
    private var seek:Any?=null
    private var held:String?=null
    private var closed=false

    fun observe(currentOwner:Any?,revision:Long,message:String?,eligible:Boolean) {
        if(closed)return
        if(owner!=currentOwner||!eligible||message==null) {
            held=null
            if(owner!=currentOwner||!eligible||retained)cancel()
        }
        owner=currentOwner
        this.eligible=eligible&&currentOwner!=null
        val previous=observedRevision
        if(previous==null||revision>previous)observedRevision=revision
        // First read is a baseline, not a new user failure; reopening must stay silent.
        if(previous==null||revision<=previous||!this.eligible||message==null)return
        if(seek!=null)held=message else show(message,Toast.LENGTH_LONG,true)
    }

    /** A running seek answers for the playback error it runs into, so one failure is not said twice.
     * Call the result once: true when the seek failed, false when it landed or no longer matters. */
    fun seekStarted():(Boolean)->Unit {
        val running=Any()
        seek=running
        return {failed->if(seek===running) {
            val playback=held
            seek=null;held=null
            if(failed&&eligible)show("Couldn't seek",Toast.LENGTH_SHORT,false)
            else if(!failed&&playback!=null)show(playback,Toast.LENGTH_LONG,true)
        }}
    }

    private fun show(message:String,length:Int,retained:Boolean) {
        cancel()
        this.retained=retained
        toast=Toast.makeText(context,message,length).also {it.show()}
    }
    private fun cancel() {toast?.cancel();toast=null}
    override fun close() {closed=true;cancel();seek=null;held=null;owner=null}
}
