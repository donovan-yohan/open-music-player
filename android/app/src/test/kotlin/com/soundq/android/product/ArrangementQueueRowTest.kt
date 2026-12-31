package com.soundq.android.product

import com.soundq.android.data.timeline.*
import com.soundq.android.playback.*
import org.junit.Assert.*
import org.junit.Test

class ArrangementQueueRowTest {
    private fun accepted():AcceptedArrangement {
        val clips=listOf(
            TimelineClip("second",7,"Draft title",6000,0,4000,2000,QueueSegment.Context),
            TimelineClip("first",7,"Draft title",6000,0,2000,0,QueueSegment.Context),
        )
        return AcceptedArrangement(ArrangementIdentity("service",1,"queue",4,"install"),TimelineDocument(4,clips),
            listOf(QueueOccurrence("first",7,"First occurrence","Original artist",false,6000),QueueOccurrence("second",7,"Second occurrence","Other artist",false,6000)))
    }
    @Test fun duplicateRecordingKeepsOccurrenceNamesInStartOrderWithoutRewritingNativeOrdinals() {
        val rows=arrangementQueueRows(accepted(),1000)
        assertEquals(listOf("first","second"),rows.map {it.occurrence})
        assertEquals(listOf("First occurrence","Second occurrence"),rows.map {it.title})
        assertEquals(listOf("Original artist","Other artist"),rows.map {it.artist})
        assertEquals(listOf(true,false),rows.map {it.current})
        assertEquals(listOf("second","first"),accepted().document.clips.map {it.occurrence})
    }
    @Test fun halfOpenBoundarySelectsOnlyTheSuccessorAndNoInventedEndRow() {
        val rows=arrangementQueueRows(accepted(),2000)
        assertEquals(listOf(false,true),rows.map {it.current})
        assertTrue(arrangementQueueRows(accepted(),6000).none {it.current})
    }
    @Test fun ordinaryChronologyShowsReasonOnlyOnTheExactUneditedPublishedRow() {
        val sameRecording = QueueOccurrence("context",7,"Context","Artist",false,6000)
        val appended = QueueOccurrence("radio",7,"Radio choice","Artist",false,6000,QueueOrigin.Continuation,radioReason="harmonic_tempo")
        val projection = PlaybackProjection(PlaybackProjection.Connection.Connected,queue=listOf(sameRecording,appended),selectedOccurrence="radio")
        val document = TimelineDocument(4,sequentialTimeline(projection.timelineSources()!!))
        fun captions(shown: TimelineDocument = document, rows: List<QueueOccurrence> = projection.queue) =
            arrangementQueueRows(chronologicalTimeline(shown),null,0,rows,ordinaryQueue=true).map {it.radioCaption}
        assertEquals(listOf(null,"Radio continuation · Similar tempo and key"),captions())
        assertEquals("Radio continuation · Similar tempo and key",appended.radioCaption())
        assertEquals(listOf(null,null),captions(document.copy(clips=document.clips.map {
            if(it.occurrence=="radio")it.copy(sourceInMs=1000) else it
        })))
        assertEquals(listOf(null,null),captions(rows=listOf(sameRecording,appended.copy(trackId=8))))
        val preview = chronologicalTimeline(document,document.copy())
        assertTrue(arrangementQueueRows(preview,null,0,projection.queue,ordinaryQueue=true).all {it.radioCaption==null})
        val arrangement=AcceptedArrangement(ArrangementIdentity("service",1,"queue",4,"install"),document,projection.queue)
        assertTrue(arrangementQueueRows(arrangement,0).all {it.radioCaption==null})
    }

    @Test fun listeningQueueLabelsTheOccurrenceRatherThanEveryCopyOfTheSong() {
        val original = QueueOccurrence("list",7,"Track","Artist",false,6000)
        val manual = original.copy(occurrenceId="request",manual=true,origin=QueueOrigin.Manual)
        val automatic = original.copy(occurrenceId="automatic",origin=QueueOrigin.Continuation)
        assertEquals(listOf(null,"Queued by you","Autoplay","Radio continuation · Same artist"),
            listOf(original,manual,automatic,automatic.copy(occurrenceId="next",radioReason="same_artist")).map {it.queueCaption()})
        assertNull(original.copy(radioReason="same_artist").queueCaption())
        assertNull(automatic.copy(manual=true).queueCaption())
    }

    @Test fun sourceQueueCaptionRequiresContinuationAndKnownReasonNotShuffleOrManual() {
        val row = QueueOccurrence("occ",7,"Track","Artist",false,6000,QueueOrigin.Continuation,radioReason="same_artist")
        assertEquals("Radio continuation · Same artist",row.radioCaption())
        assertEquals("Radio continuation · Close tempo",row.copy(radioReason="close_tempo").radioCaption())
        assertEquals("Radio continuation · Similar vibe",row.copy(radioReason="similar_vibe").radioCaption())
        assertNull(row.copy(radioReason=null).radioCaption())
        assertNull(row.copy(radioReason="unknown").radioCaption())
        assertNull(row.copy(origin=QueueOrigin.Context).radioCaption())
        assertNull(row.copy(manual=true,origin=QueueOrigin.Manual).radioCaption())
    }

    @Test fun overlapExposesBothCurrentSourcesRatherThanSyntheticSelection() {
        val original=accepted()
        val shifted=original.copy(document=original.document.copy(clips=original.document.clips.map {if(it.occurrence=="second")it.copy(globalStartMs=1000)else it}))
        assertEquals(listOf(true,true),arrangementQueueRows(shifted,1500).map {it.current})
        assertEquals(listOf(0L,1000L),arrangementQueueRows(shifted,1500).map {it.startMs})
    }
}
