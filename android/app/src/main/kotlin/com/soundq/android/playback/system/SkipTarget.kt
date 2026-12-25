package com.soundq.android.playback.system

import kotlin.math.abs

/** Lets quick taps on a skip button add up. The player reports its old position until the output confirms a
 * seek, so a second tap counts from the first tap's target until that lands or another command replaces it. */
internal class SkipTarget(private val now:()->Long) {
    private class Pending(val item:String,val target:Long,val revision:Long,val at:Long)
    private var pending:Pending?=null
    fun from(item:String,position:Long,revision:Long):Long =
        pending?.takeIf {it.item==item && it.revision==revision && now()-it.at<UNCONFIRMED_MS}?.target ?: position
    fun sent(item:String,target:Long,revision:Long) {pending=Pending(item,target,revision,now())}
    fun landed(position:Long) {if(pending?.let {abs(it.target-position)<1_000}==true)pending=null}
    private companion object {const val UNCONFIRMED_MS=3_000L}
}
