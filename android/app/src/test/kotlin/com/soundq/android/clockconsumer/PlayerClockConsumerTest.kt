package com.soundq.android.clockconsumer

import androidx.compose.runtime.*
import androidx.compose.runtime.snapshots.Snapshot
import com.soundq.android.playback.*
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.*
import org.junit.Test

/** Actual Compose slot/state/effect lifetime, exact production consuming body and clock model.
 * Recording UI primitives only: does not establish Android mounting, Material or gestures. */
@OptIn(ExperimentalComposeApi::class,InternalComposeApi::class)
class PlayerClockConsumerTest {
    private class NoNodes:AbstractApplier<Unit>(Unit) {
        override fun insertTopDown(index:Int,instance:Unit){}
        override fun insertBottomUp(index:Int,instance:Unit){}
        override fun remove(index:Int,count:Int){}
        override fun move(from:Int,to:Int,count:Int){}
        override fun onClear(){}
    }
    private class Harness(private val songOnly:Boolean=false):AutoCloseable {
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),listOf(ClockSpan("a1",10000),ClockSpan("b",20000),ClockSpan("a2",10000)))
        val state=mutableStateOf(PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",selectionIncarnation=10,positionMs=5000,durationMs=20000,accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority))
        val mounted=mutableStateOf(true)
        val r=Recording()
        val recomposer=Recomposer(Dispatchers.Unconfined)
        val composition=ControlledComposition(NoNodes(),recomposer)
        var completion:((Boolean)->Unit)?=null
        var valid:(()->Boolean)?=null
        var commands=0
        var request:String?=null
        var destination:ClockDestination?=null
        var sourceTime:Long?=null
        var cueSeek:((Long)->Unit)?=null
        var routeCurrent=true
        init {
            composition.setContent {CompositionLocalProvider(LocalRecording provides r) {
                if(mounted.value) {
                    val seek:(PlaybackProjection,PlayerClockMode,Long,()->Boolean,String?,(Boolean)->Unit)->Unit={p,m,pos,v,id,done->
                        assertTrue(v());commands++;destination=projectPlayerClock(p,m).destination(pos);valid=v;request=id;completion=done
                    }
                    if(songOnly)FullPlayerClock(state.value,{p,m,pos,v,done->seek(p,m,pos,v,null,done)},routeCurrent={routeCurrent},songContent={time,cue->
                        SideEffect {sourceTime=time;cueSeek=cue}
                    }) else FullPlayerClock(state.value,seek=seek)
                }
            }}
        }
        fun render() {
            r.texts.clear();r.choices.clear()
            Snapshot.sendApplyNotifications()
            composition.invalidateAll()
            composition.recompose();composition.applyChanges();composition.applyLateChanges()
        }
        fun start() {
            r.choices[1]();render()
            r.change(.8125f);render();r.finish();render()
            assertEquals(ClockDestination("a2",2500),destination)
            assertEquals(1,commands);assertTrue(valid!!())
            assertTrue("initial Seeking",r.texts.contains("Seeking"));assertFalse(r.enabled)
        }
        fun expected(selection:Long=12,occurrenceRevision:Long=1) {
            state.value=state.value.copy(selectedOccurrence="a2",selectionIncarnation=selection,clockOccurrenceRevision=occurrenceRevision,durationMs=10000,positionMs=2500,
                clockAuthority=state.value.clockAuthority!!.let {it.copy(owner=it.owner.copy(selected="a2",revision=3))})
            render()
        }
        fun append(id:String=checkNotNull(request),render:Boolean=true) {
            state.value=state.value.copy(sourceQueueIncarnation="appended",selectionIncarnation=state.value.selectionIncarnation+1,clockScopeRevision=state.value.clockScopeRevision+1,
                sessionIdentity="after-session",clockSeekAppend=ClockSeekAppend(id,"queue","appended","redacted","after-session","hidden-successor"),
                clockAuthority=authority.copy(owner=authority.owner.copy(queue="appended",revision=3),
                    spans=authority.spans.orEmpty()+ClockSpan("hidden-successor",10000)))
            if(render) render()
        }
        override fun close(){composition.dispose();recomposer.cancel()}
    }
    @Test fun songSlotSharesScrubAndCueCommitWithTheAcceptedCursor()=Harness(songOnly=true).use {h->
        assertTrue(h.r.choices.isEmpty());assertEquals(5000L,h.sourceTime)
        h.r.change(.625f);h.render();assertEquals(12500L,h.sourceTime);assertEquals(0,h.commands)
        h.r.finish();h.render();assertEquals(1,h.commands);assertEquals(ClockDestination("b",12500),h.destination)
        assertEquals(5000L,h.sourceTime);assertNull(h.cueSeek)
        h.r.finish();assertEquals(1,h.commands)
        h.state.value=h.state.value.copy(positionMs=12300);h.completion!!(true);h.render()
        assertEquals(12300L,h.sourceTime)
        val oldCue=checkNotNull(h.cueSeek)
        oldCue(3000);h.render();assertEquals(2,h.commands);assertEquals(ClockDestination("b",3000),h.destination)
        h.completion!!(false);h.render();assertEquals(12300L,h.sourceTime)
        h.routeCurrent=false
        oldCue(4000);assertEquals(2,h.commands)
    }
    @Test fun expectedDestinationKeepsPendingUntilFalseReceipt()=Harness().use {h->
        h.start();h.expected()
        assertTrue("own destination must retain Seeking before receipt",h.r.texts.contains("Seeking"))
        assertFalse("unconfirmed seek must disable slider",h.r.enabled);assertTrue(h.valid!!())
        h.completion!!(false);h.render()
        assertTrue(h.r.texts.contains("Seek not confirmed. Try again."));assertFalse(h.r.texts.contains("Seeking"));assertTrue(h.r.enabled)
    }
    @Test fun expectedDestinationTrueReceiptSettles()=Harness().use {h->
        h.start();h.expected();assertTrue(h.r.texts.contains("Seeking"));assertFalse(h.r.enabled)
        h.completion!!(true);h.render()
        assertFalse(h.r.texts.contains("Seeking"));assertFalse(h.r.texts.contains("Seek not confirmed. Try again."));assertTrue(h.r.enabled)
    }
    @Test fun exactAppendAndDifferentDestinationCanArriveInOneProjection()=Harness().use {h->
        h.start()
        h.append(render=false)
        h.expected(selection=13)
        assertTrue("coalesced exact append and admitted destination dropped Seeking",h.r.texts.contains("Seeking"))
        assertFalse(h.r.enabled);assertTrue(h.valid!!())
        h.completion!!(true);h.render()
        assertFalse(h.r.texts.contains("Seeking"));assertFalse(h.r.texts.contains("Seek not confirmed. Try again."));assertTrue(h.r.enabled)
    }
    @Test fun exactAppendAndDestinationStillOwnedWithResultFirst()=Harness().use {h->
        h.start();h.completion!!(true)
        h.append(render=false);h.expected(selection=13)
        assertTrue(h.valid!!());assertTrue(h.r.enabled)
        assertFalse(h.r.texts.contains("Seeking"));assertFalse(h.r.texts.contains("Seek not confirmed. Try again."))
    }
    @Test fun separateAppendThenDestinationAreBothOwned()=Harness().use {h->
        h.start();h.append();assertTrue(h.valid!!())
        h.expected(selection=13);assertTrue(h.valid!!());assertTrue(h.r.texts.contains("Seeking"))
        h.completion!!(true);h.render();assertTrue(h.r.enabled);assertFalse(h.r.texts.contains("Seeking"))
    }
    @Test fun exactPromotionBeforeDifferentDestinationKeepsTheSeekOwned() {
        for(observePromotion in listOf(false,true)) Harness().use {h->
            h.start();h.append(render=false)
            h.state.value=h.state.value.copy(selectedOccurrence="hidden-successor",clockOccurrenceRevision=1,
                clockPreviousOccurrence="b",clockAuthority=h.state.value.clockAuthority!!.let {it.copy(owner=it.owner.copy(selected="hidden-successor"))})
            if(observePromotion){h.render();assertTrue(h.valid!!());assertTrue(h.r.texts.contains("Seeking"));assertFalse(h.r.enabled)}
            h.state.value=h.state.value.copy(clockPreviousOccurrence="hidden-successor")
            h.expected(selection=13,occurrenceRevision=2)
            assertTrue(h.valid!!());assertTrue(h.r.texts.contains("Seeking"))
            h.completion!!(true);h.render()
            assertFalse(h.r.texts.contains("Seeking"));assertTrue(h.r.enabled)
        }
    }
    @Test fun anotherInterveningOccurrenceCannotBorrowThePromotedStep()=Harness().use {h->
        h.start();h.append(render=false)
        h.state.value=h.state.value.copy(clockPreviousOccurrence="a1")
        h.expected(selection=13,occurrenceRevision=2)
        assertFalse(h.valid!!());assertFalse(h.r.texts.contains("Seeking"))
    }
    @Test fun sameDestinationAbaCannotBorrowTheExactAppendEvenIfCoalesced() {
        for(observeDestination in listOf(false,true)) Harness().use {h->
            h.start();h.append(render=false)
            if(observeDestination)h.expected(selection=13)
            // The producer observed the real target, then Y, then the same X again.
            // Only the final X projection reaches Compose after the two extra transitions.
            h.state.value=h.state.value.copy(selectedOccurrence="a2",clockOccurrenceRevision=1)
            h.state.value=h.state.value.copy(selectedOccurrence="a1",clockOccurrenceRevision=2)
            h.expected(selection=17,occurrenceRevision=3)
            assertFalse(h.valid!!());assertFalse(h.r.texts.contains("Seeking"))
            h.completion!!(false);h.render();assertFalse(h.r.texts.contains("Seek not confirmed. Try again."))
        }
    }
    @Test fun sameScopeAbaCannotBeHiddenBehindTheExactAppend()=Harness().use {h->
        h.start();h.append(render=false)
        // An intervening scope transition cannot be attributed to the single append.
        h.state.value=h.state.value.copy(clockScopeRevision=3)
        h.expected(selection=15);assertFalse(h.valid!!());assertFalse(h.r.texts.contains("Seeking"))
    }
    @Test fun exactAppendStaysPendingUntilTheResultAndAllowsFreshSeek()=Harness().use {h->
        h.start();val first=h.request
        h.append();assertTrue(h.valid!!());assertTrue(h.r.texts.contains("Seeking"));assertFalse(h.r.enabled)
        h.completion!!(true);h.render();assertFalse(h.r.texts.contains("Seeking"));assertTrue(h.r.enabled)
        h.r.change(.8125f);h.render();h.r.finish();h.render()
        assertEquals(2,h.commands);assertNotEquals(first,h.request);assertTrue(h.r.texts.contains("Seeking"))
    }
    @Test fun exactAppendRemainsOwnedWhenResultPrecedesComposition()=Harness().use {h->
        h.start();h.completion!!(true);h.append()
        assertTrue(h.valid!!());assertTrue(h.r.enabled);assertFalse(h.r.texts.contains("Seeking"))
    }
    @Test fun failureWithoutAcceptedEdgeRemainsOnTheOriginalQueue()=Harness().use {h->
        h.start();h.completion!!(false);h.render()
        assertTrue(h.r.texts.contains("Seek not confirmed. Try again."));assertTrue(h.r.enabled)
    }
    @Test fun unrelatedAppendWithSameOwnerCannotBorrowPendingSeek()=Harness().use {h->
        h.start();h.append("another-request");assertFalse(h.valid!!())
        h.completion!!(false);h.render()
        assertFalse(h.r.texts.contains("Seeking"));assertFalse(h.r.texts.contains("Seek not confirmed. Try again."))
    }
    @Test fun secondQueueRotationRetiresHeldReceiptDespiteSameOccurrence()=Harness().use {h->
        h.start();h.append();assertTrue(h.valid!!())
        h.state.value=h.state.value.copy(sourceQueueIncarnation="same-rows-new-queue",selectionIncarnation=12)
        h.render();assertFalse(h.valid!!())
        h.append();h.completion!!(false);h.render() // Even the original proof cannot revive it.
        assertFalse(h.r.texts.contains("Seeking"));assertFalse(h.r.texts.contains("Seek not confirmed. Try again."))
    }
    @Test fun exactAppendDoesNotExcuseSameIdSelectionAba()=Harness().use {h->
        h.start();h.state.value=h.state.value.copy(selectionIncarnation=12,clockOccurrenceRevision=2);h.append()
        assertFalse(h.valid!!());assertFalse(h.r.texts.contains("Seeking"))
    }
    @Test fun realUnobservedNativeDeadlineShowsFailureAtDestination()=Harness().use {h->
        h.start();h.expected()
        // Wait the unchanged production 8-second receipt deadline, not a synthetic false.
        val (ok,dispatches)=kotlinx.coroutines.runBlocking {com.soundq.android.clockprobe.unobservedClockDeadline()}
        assertEquals(1,dispatches);assertFalse(ok)
        assertTrue("deadline must not drop pending before settlement",h.r.texts.contains("Seeking"));assertFalse(h.r.enabled)
        h.completion!!(ok);h.render();assertTrue(h.r.texts.contains("Seek not confirmed. Try again."));assertTrue(h.r.enabled)
    }
    @Test fun conflatedUnrelatedTransitionsCannotBorrowDestination()=Harness().use {h->
        h.start();h.state.value=h.state.value.copy(selectedOccurrence="a2",selectionIncarnation=14,clockOccurrenceRevision=3);h.render()
        assertFalse(h.valid!!());h.completion!!(false);h.render();assertFalse(h.r.texts.contains("Seek not confirmed. Try again."))
    }
    @Test fun staleDraftFinishCannotDispatchAfterSelectionAba()=Harness().use {h->
        h.r.choices[1]();h.render();h.r.change(.8125f);h.render();val finish=h.r.finish
        h.state.value=h.state.value.copy(selectionIncarnation=12);h.render();finish();h.render();assertEquals(0,h.commands)
    }
    @Test fun heldDraftIsRetiredByTwoModeIntentsBeforeAFrame()=Harness().use {h->
        h.r.change(.625f)
        h.r.choices[1]();h.r.choices[0]();h.r.finish();h.render()
        assertEquals(0,h.commands);assertTrue(h.r.texts.contains("0:05 / 0:20"))
        h.r.change(.625f);h.render();h.r.finish();h.render()
        assertEquals(1,h.commands);assertEquals(ClockDestination("b",12500),h.destination)
    }
    @Test fun sameSelectionRevisionKeepsPending()=Harness().use {h->
        h.start();h.state.value=h.state.value.copy(clockAuthority=h.authority.copy(owner=h.authority.owner.copy(revision=3)));h.render()
        assertTrue(h.r.texts.contains("Seeking"));h.completion!!(false);h.render();assertTrue(h.r.texts.contains("Seek not confirmed. Try again."))
    }
    @Test fun unrelatedSelectionPermanentlyRetiresRequest()=Harness().use {h->
        h.start();h.state.value=h.state.value.copy(selectedOccurrence="a1",selectionIncarnation=11,clockOccurrenceRevision=1);h.render()
        assertFalse(h.valid!!());h.expected();assertFalse(h.valid!!());h.completion!!(false);h.render()
        assertFalse(h.r.texts.contains("Seeking"));assertFalse(h.r.texts.contains("Seek not confirmed. Try again."))
    }
    @Test fun sameIdAbaCannotBecomeExpectedTransition()=Harness().use {h->
        h.start();h.state.value=h.state.value.copy(selectionIncarnation=12,clockOccurrenceRevision=2);h.render()
        assertFalse(h.valid!!());h.expected();assertFalse(h.valid!!())
    }
    @Test fun destinationAbaRetiresAfterExpectedTransition()=Harness().use {h->
        h.start();h.expected();h.state.value=h.state.value.copy(selectionIncarnation=16,clockOccurrenceRevision=3);h.render()
        assertFalse(h.valid!!());h.completion!!(false);h.render();assertFalse(h.r.texts.contains("Seek not confirmed. Try again."))
    }
    @Test fun accountReplacementRetires()=retire {it.copy(accountEpoch=2)}
    @Test fun serviceReplacementRetires()=retire {it.copy(arrangementService="other")}
    @Test fun unrelatedSessionRotationRetires()=retire {it.copy(sessionIdentity="other")}
    @Test fun queueReplacementRetires()=retire {it.copy(sourceQueueIncarnation="other")}
    @Test fun sourceReplacementRetires()=retire {it.copy(source=PlaybackSource.SavedMix)}
    @Test fun disconnectRetires()=retire {it.copy(connection=PlaybackProjection.Connection.Disconnected)}
    private fun retire(change:(PlaybackProjection)->PlaybackProjection)=Harness().use {h->
        h.start();h.state.value=change(h.state.value);h.render();assertFalse(h.valid!!())
        h.state.value=h.state.value.copy(accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",sessionIdentity="redacted",source=PlaybackSource.Queue,connection=PlaybackProjection.Connection.Connected)
        h.expected();assertFalse(h.valid!!());h.completion!!(false);h.render();assertFalse(h.r.texts.contains("Seek not confirmed. Try again."))
    }
    @Test fun modeRoundTripBeforeNextFramePermanentlyRetires()=Harness().use {h->
        h.start();val song=h.r.choices[0];val queue=h.r.choices[1]
        song();queue();h.render()
        assertFalse("two mode intents cannot revive the old receipt",h.valid!!())
        h.completion!!(false);h.render();assertFalse(h.r.texts.contains("Seeking"));assertFalse(h.r.texts.contains("Seek not confirmed. Try again."));assertEquals(1,h.commands)
    }
    @Test fun modeRoundTripRetires()=Harness().use {h->
        h.start();h.r.choices[0]();h.render();assertFalse(h.valid!!());h.r.choices[1]();h.render();assertFalse(h.valid!!())
        h.completion!!(false);h.render();assertFalse(h.r.texts.contains("Seek not confirmed. Try again."));assertEquals(1,h.commands)
    }
    @Test fun disposalAndRemountDoNotReviveCompletion()=Harness().use {h->
        h.start();h.mounted.value=false;h.render();assertFalse(h.valid!!())
        h.mounted.value=true;h.render();assertFalse(h.valid!!());h.completion!!(false);h.render();assertFalse(h.r.texts.contains("Seek not confirmed. Try again."))
    }
}
