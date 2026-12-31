package com.soundq.android.product

import com.soundq.android.data.RadioReason
import com.soundq.android.data.timeline.QueueSegment
import com.soundq.android.data.timeline.TimelineClip
import com.soundq.android.data.timeline.globalEndMs
import com.soundq.android.playback.AcceptedArrangement
import com.soundq.android.playback.QueueOccurrence
import com.soundq.android.playback.QueueOrigin

internal fun QueueOccurrence.queueCaption(): String? = when (origin) {
    QueueOrigin.Manual -> if (manual) "Queued by you" else null
    QueueOrigin.Context -> null
    QueueOrigin.Continuation -> if (manual) null else radioCaption() ?: "Autoplay"
}

internal val RadioReason.label: String get() = when (this) {
    RadioReason.HarmonicTempo -> "Similar tempo and key"
    RadioReason.SameArtist -> "Same artist"
    RadioReason.SimilarVibe -> "Similar vibe"
    RadioReason.CloseTempo -> "Close tempo"
    RadioReason.YourTaste -> "Based on your listening"
    RadioReason.NewRelease -> "New release"
    RadioReason.RelatedSong -> "Related song"
}

internal fun QueueOccurrence.radioCaption(): String? {
    if (origin != QueueOrigin.Continuation || manual) return null
    val reason = RadioReason.entries.firstOrNull { it.wire == radioReason } ?: return null
    return "Radio continuation · ${reason.label}"
}

/** Draft display timing is independent from accepted audible intervals and seek authority. */
internal data class ArrangementQueueRow(
    val occurrence:String,val track:Long,val title:String,val artist:String,
    val startMs:Long,val endMs:Long,val current:Boolean,val seekMs:Long?=null,val radioCaption:String?=null,
)
internal fun arrangementQueueRows(accepted:AcceptedArrangement,positionMs:Long):List<ArrangementQueueRow> {
    return arrangementQueueRows(chronologicalTimeline(accepted.document),accepted,positionMs)
}
internal fun arrangementQueueRows(presentation:ChronologicalTimeline,accepted:AcceptedArrangement?,positionMs:Long,sourceRows:List<QueueOccurrence> = accepted?.sources.orEmpty(),ordinaryQueue:Boolean=false):List<ArrangementQueueRow> {
    val sources=sourceRows.associateBy {it.occurrenceId}
    val installed=accepted?.document?.clips?.associateBy {it.occurrence}.orEmpty()
    val canSeek=accepted?.document==presentation.shown
    return presentation.clips.map {clip->
        val source=sources[clip.occurrence]
        val audible=installed[clip.occurrence]?.takeIf {it.track==clip.track}
        // The arrangement list is chronological even for ordinary playback. Only its unedited view of
        // the exact live occurrence can reuse the caption, never a draft edit or an audition.
        val caption=if(ordinaryQueue && accepted==null && presentation.shown===presentation.base && source!=null) {
            source.radioCaption()?.takeIf {
                clip==TimelineClip(source.occurrenceId,source.trackId,clip.title,source.durationMs,0,source.durationMs,clip.globalStartMs,QueueSegment.Continuation)
            }
        } else null
        ArrangementQueueRow(clip.occurrence,clip.track,source?.title?.takeIf {it.isNotBlank()} ?: clip.title,
            source?.artist.orEmpty(),clip.globalStartMs,clip.globalEndMs,
            audible!=null&&positionMs>=audible.globalStartMs&&positionMs<audible.globalEndMs,
            audible?.globalStartMs?.takeIf {canSeek},caption)
    }
}