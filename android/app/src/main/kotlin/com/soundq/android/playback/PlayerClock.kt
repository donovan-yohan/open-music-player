package com.soundq.android.playback

import kotlinx.serialization.Serializable

/** View choice only. It never changes the transport's selection or play intent. */
enum class PlayerClockMode { Song, Queue }
internal const val CLOCK_SEEK="soundq.clock.seek.v1"
internal const val PLAY_ALONG_SEEK="soundq.play-along.seek.v1"
internal const val PLAY_ALONG_SEEK_ADMITTED="cueSeekAdmitted"
@Serializable data class ClockOwner(val service:String,val account:Long,val queue:String,val revision:Long,val selected:String)
@Serializable data class ClockSpan(val occurrence:String,val durationMs:Long?)
/** The complete service-accepted finite traversal. Null is not a loaded-page total. */
@Serializable data class PlaybackClockAuthority(val owner:ClockOwner,val spans:List<ClockSpan>?)
@Serializable data class ClockDestination(val occurrence:String,val positionMs:Long)
@Serializable data class ClockSeek(val authority:PlaybackClockAuthority,val mode:PlayerClockMode,val positionMs:Long,val destination:ClockDestination)

/** Pending/result custody only. Draft and command admission still require the original
 * authority and selection. Media3 may conflate an append and a selection change,
 * but neither is evidence for the other. */
internal class ClockSeekCustody(origin:PlaybackProjection,private val destination:ClockDestination,private val appendRequest:String?) {
    private val account=origin.accountEpoch
    private val service=origin.arrangementService
    private val source=origin.source
    private val localOnly=origin.localOnly
    private val queue=origin.sourceQueueIncarnation
    private val session=origin.sessionIdentity
    private val scopeRevision=origin.clockScopeRevision
    private val occurrence=origin.selectedOccurrence
    private val occurrenceRevision=origin.clockOccurrenceRevision

    fun accepts(now:PlaybackProjection):Boolean {
        if(now.connection!=PlaybackProjection.Connection.Connected||now.accountEpoch!=account||
            now.arrangementService!=service||now.source!=source||now.localOnly!=localOnly)return false
        val promoted=if(now.sourceQueueIncarnation==queue&&now.sessionIdentity==session) {
            if(now.clockScopeRevision!=scopeRevision)return false
            null
        } else {
            val edge=now.clockSeekAppend ?: return false
            if(now.clockScopeRevision!=scopeRevision+1||!edge.matches(appendRequest,queue,session,now))return false
            edge.promotedOccurrence?.takeIf {it!=occurrence&&it!=destination.occurrence&&destination.occurrence!=occurrence}
        }
        if(now.selectedOccurrence==occurrence)return now.clockOccurrenceRevision==occurrenceRevision
        // The request's exact committed promotion may be visible before the seek replay,
        // or Media3 may conflate it. A second counted transition must come from that row.
        if(now.selectedOccurrence==destination.occurrence)return now.clockOccurrenceRevision==occurrenceRevision+1||
            promoted!=null&&now.clockOccurrenceRevision==occurrenceRevision+2&&now.clockPreviousOccurrence==promoted
        return promoted!=null&&now.selectedOccurrence==promoted&&now.clockOccurrenceRevision==occurrenceRevision+1
    }
}

/** Immutable presentation and inverse map. A null clock is deliberately not zero. */
class PlayerClock internal constructor(
    val elapsedMs:Long?,val totalMs:Long?,val authority:PlaybackClockAuthority?,
    val songStartsMs:List<Long> = emptyList(),
    private val inverse:(Long)->ClockDestination?={null},
) {
    val fraction:Float? get()=totalMs?.takeIf {it>0}?.let {total->elapsedMs?.let {(it.toDouble()/total).coerceIn(0.0,1.0).toFloat()}}
    fun destination(positionMs:Long):ClockDestination?=totalMs?.takeIf {it>0&&positionMs in 0..it}?.let {inverse(positionMs)}
}

fun projectPlayerClock(p:PlaybackProjection,mode:PlayerClockMode):PlayerClock {
    fun missing()=PlayerClock(null,null,null)
    if(p.connection!=PlaybackProjection.Connection.Connected||p.selectedOccurrence==null||p.source!=PlaybackSource.Queue)return missing()
    // Arrangement/tempo/overlap clocks are separate owners. This ordinary queue
    // projection cannot manufacture a single-source clock from their artwork or clips.
    val authority=p.clockAuthority?.takeIf {it.owner.service==p.arrangementService&&it.owner.account==p.accountEpoch&&
        it.owner.queue==p.sourceQueueIncarnation&&it.owner.selected==p.selectedOccurrence}
    if(mode==PlayerClockMode.Song) {
        val total=p.durationMs.takeIf {it>0}
        return PlayerClock(p.positionMs.coerceAtLeast(0).let {if(total==null)it else minOf(it,total)},total,authority) {target->authority?.let {ClockDestination(it.owner.selected,target)}}
    }
    val spans=authority?.spans ?: return missing()
    // One set of half-open intervals drives both the visible cuts and the eventual seek.
    val seen=HashSet<String>()
    val starts=ArrayList<Long>(spans.size)
    var offset:Long?=0L
    var elapsed:Long?=null
    for(span in spans) {
        if(!seen.add(span.occurrence))return missing()
        val start=offset ?: continue
        val duration=span.durationMs?.takeIf {it>0}
        if(span.occurrence==p.selectedOccurrence) {
            val local=p.positionMs.coerceAtLeast(0).let {if(duration==null)it else minOf(it,duration)}
            if(local<=Long.MAX_VALUE-start)elapsed=start+local
        }
        starts+=start
        offset=duration?.takeIf {it<=Long.MAX_VALUE-start}?.let {start+it}
    }
    if(p.selectedOccurrence !in seen)return missing()
    val total=offset ?: return PlayerClock(elapsed,null,authority)
    return PlayerClock(elapsed,total,authority,starts) {target->
        val hit=starts.binarySearch(target)
        val index=if(hit>=0)hit else -hit-2
        ClockDestination(spans[index].occurrence,target-starts[index])
    }
}
