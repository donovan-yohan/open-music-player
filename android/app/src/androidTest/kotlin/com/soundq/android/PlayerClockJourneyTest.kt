package com.soundq.android

import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.PixelMap
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.playback.*
import com.soundq.android.product.FullPlayerClock
import com.soundq.designsystem.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test

/** Compiled native consuming contract. Run only on the integration owner's fixture device. */
class PlayerClockJourneyTest {
    @get:Rule val compose=createAndroidComposeRule<ComponentActivity>()
    @Test fun liftedScrubInNowPlayingShowsAndCommitsTheExactMillisecondOnce() {
        val total=7_200_000L
        val start=3_600_123L
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),listOf(ClockSpan("b",total)))
        val state=mutableStateOf(PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",
            positionMs=start,durationMs=total,accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority))
        val requests=mutableListOf<ClockDestination>()
        compose.setContent {SoundQTheme {SoundQFullPlayerContent("Long recording","Artist",false,true,false,start,total,"b",{},{},{},{},clockContent={
            FullPlayerClock(state.value) {p,m,position,valid,_,done->
                assertTrue(valid());requests+=checkNotNull(projectPlayerClock(p,m).destination(position));done(true)
            }
        })}}
        val rail=compose.onNodeWithTag("player-clock-progress").assertIsDisplayed()
        val tooltip=compose.onNodeWithTag("playback-scrub-tooltip",useUnmergedTree=true)
        val lens=compose.onNodeWithTag("playback-scrub-lens",useUnmergedTree=true)
        tooltip.assertDoesNotExist()
        lens.assertDoesNotExist()
        val before=rail.fetchSemanticsNode().boundsInRoot
        val clockTime=compose.onNodeWithTag("player-clock-time")
        val timeLane=clockTime.fetchSemanticsNode().boundsInRoot
        val modes=compose.onNodeWithTag("player-clock-choice").fetchSemanticsNode().boundsInRoot
        val baseline=rail.captureToImage().toPixelMap()
        val record=InstrumentationRegistry.getArguments().getString("recordPrecisionZoom")=="true"
        if(record)android.os.SystemClock.sleep(600)
        rail.performTouchInput {down(center);moveBy(Offset(0f,-45.dp.toPx()))}
        lens.assertIsDisplayed()
        fun paintedWidth()=changedRailWidth(baseline,rail.captureToImage().toPixelMap())
        val partial=paintedWidth()
        assertTrue("partial zoom must change the painted rail",partial>0)
        if(record)android.os.SystemClock.sleep(550)
        compose.mainClock.autoAdvance=false
        try {
            rail.performTouchInput {moveBy(Offset(0f,-120.dp.toPx()))}
            compose.mainClock.advanceTimeBy(64)
            compose.waitForIdle()
            val growing=paintedWidth()
            compose.mainClock.advanceTimeBy(350)
            compose.waitForIdle()
            val full=paintedWidth()
            assertTrue("painted expansion must include an intermediate width: $partial / $growing / $full",partial<growing&&growing<full)
        } finally {
            compose.mainClock.autoAdvance=true
        }
        tooltip.assertIsDisplayed().assertTextEquals("01:00:00.123 / 02:00:00")
        val full=paintedWidth()
        rail.performTouchInput {moveBy(Offset(0f,120.dp.toPx()))}
        assertTrue("lowering the finger must shrink the ruler",paintedWidth()<full)
        compose.runOnIdle {assertTrue(requests.isEmpty())}
        if(record) {
            repeat(8) {
                rail.performTouchInput {moveBy(Offset(0f,-15.dp.toPx()))}
                android.os.SystemClock.sleep(75)
            }
        } else rail.performTouchInput {moveBy(Offset(0f,-120.dp.toPx()))}
        rail.performTouchInput {moveBy(Offset(17.dp.toPx(),0f))}
        tooltip.assertIsDisplayed().assertTextEquals("01:00:00.140 / 02:00:00")
        val bubble=tooltip.fetchSemanticsNode().boundsInRoot
        assertTrue(bubble.top>=modes.bottom&&bubble.left>=before.left&&bubble.right<=before.right)
        assertEquals(timeLane.top,bubble.top)
        assertEquals(timeLane.bottom,bubble.bottom)
        clockTime.assertIsNotDisplayed()
        assertEquals(before,rail.fetchSemanticsNode().boundsInRoot)
        compose.runOnIdle {assertTrue(requests.isEmpty());state.value=state.value.copy(positionMs=start+500)}
        tooltip.assertTextEquals("01:00:00.140 / 02:00:00")
        if(InstrumentationRegistry.getArguments().getString("capturePrecisionScrub")=="true")captureListeningStage("precision-scrub")
        rail.performTouchInput {up()}
        tooltip.assertDoesNotExist()
        lens.assertDoesNotExist()
        clockTime.assertIsDisplayed().assertTextEquals("01:00:00 / 02:00:00")
        if(record)android.os.SystemClock.sleep(650)
        compose.runOnIdle {assertEquals(listOf(ClockDestination("b",3_600_140)),requests)}
    }

    private fun changedRailWidth(before:PixelMap,current:PixelMap):Int {
        assertEquals(before.width,current.width)
        assertEquals(before.height,current.height)
        val changed=(0 until before.width).filter {x->(0 until before.height).any {y->before[x,y]!=current[x,y]}}
        return if(changed.isEmpty())0 else changed.last()-changed.first()+1
    }

    @Test fun liftOffDriftCommitsOnlyTheLastHeldTarget() {
        val requests=mutableListOf<Long>()
        compose.setContent {SoundQTheme(reducedMotion=true) {
            Column {
                Spacer(Modifier.height(180.dp))
                SoundQSeek(3_600_123,7_200_000,"recording") {requests+=it}
            }
        }}
        val rail=compose.onNodeWithContentDescription("Playback position").assertIsDisplayed()
        val node=rail.fetchSemanticsNode()
        val view=(node.root as ViewRootForTest).view
        val center=node.boundsInRoot.center
        val density=view.resources.displayMetrics.density
        val lifted=center-Offset(0f,165*density)
        val nudge=lifted+Offset(1*density,0f)
        val tooltip=compose.onNodeWithTag("playback-scrub-tooltip",useUnmergedTree=true)
        var downTime=0L
        fun send(action:Int,at:Offset) {
            compose.runOnIdle {
                val now=SystemClock.uptimeMillis()
                if(action==MotionEvent.ACTION_DOWN)downTime=now
                val finger=MotionEvent.PointerProperties().apply {id=0;toolType=MotionEvent.TOOL_TYPE_FINGER}
                val coords=MotionEvent.PointerCoords().apply {x=at.x;y=at.y;pressure=if(action==MotionEvent.ACTION_UP)0f else 1f;size=1f}
                val event=MotionEvent.obtain(downTime,now,action,1,arrayOf(finger),arrayOf(coords),0,0,1f,1f,0,0,InputDevice.SOURCE_TOUCHSCREEN,0)
                try {assertTrue(view.dispatchTouchEvent(event))} finally {event.recycle()}
            }
        }

        send(MotionEvent.ACTION_DOWN,center)
        send(MotionEvent.ACTION_MOVE,lifted)
        send(MotionEvent.ACTION_MOVE,nudge)
        tooltip.assertTextEquals("01:00:00.124 / 02:00:00")
        compose.runOnIdle {assertTrue(requests.isEmpty())}
        send(MotionEvent.ACTION_UP,nudge+Offset(8*density,-6*density))
        tooltip.assertDoesNotExist()
        compose.onNodeWithText("01:00:00 / 02:00:00").assertIsDisplayed()
        compose.runOnIdle {assertEquals(listOf(3_600_124L),requests)}

        send(MotionEvent.ACTION_DOWN,center)
        send(MotionEvent.ACTION_MOVE,lifted)
        tooltip.assertTextEquals("01:00:00.123 / 02:00:00")
        send(MotionEvent.ACTION_UP,lifted+Offset(8*density,-6*density))
        tooltip.assertDoesNotExist()
        compose.runOnIdle {assertEquals(listOf(3_600_124L),requests)}

        send(MotionEvent.ACTION_DOWN,center)
        send(MotionEvent.ACTION_UP,center)
        compose.runOnIdle {
            assertEquals(2,requests.size)
            assertTrue(requests.last() in 3_590_000L..3_610_000L)
        }
    }

    @Test fun verticalDragFromTheRailStillScrollsShortNowPlayingWithoutSeeking() {
        val requests=mutableListOf<Long>()
        compose.setContent {SoundQTheme(reducedMotion=true) {
            Box(Modifier.height(350.dp)) {
                SoundQFullPlayerContent("Long recording","Artist",false,true,false,12_000,25_000,"recording",
                    {},{},{requests+=it},{})
            }
        }}
        val scroll=compose.onNode(hasScrollAction() and hasAnyAncestor(hasTestTag("player-body")),useUnmergedTree=true)
        fun scrollPosition():Float {
            val range=scroll.fetchSemanticsNode().config[SemanticsProperties.VerticalScrollAxisRange]
            assertTrue("short fixture must overflow",range.maxValue()>0f)
            return range.value()
        }
        val rail=compose.onNodeWithContentDescription("Playback position").assertIsDisplayed()
        val baseline=scrollPosition()
        rail.performTouchInput {
            val offThumb=Offset(width*.20f,center.y)
            swipe(offThumb,offThumb-Offset(0f,60.dp.toPx()),400)
        }
        val scrolled=scrollPosition()
        assertTrue("vertical swipe starting on the rail must scroll Now playing",scrolled>baseline)
        rail.performTouchInput {
            val offThumb=Offset(width*.20f,center.y)
            swipe(offThumb,offThumb+Offset(0f,60.dp.toPx()),400)
        }
        assertTrue("downward swipe must return toward the start",scrollPosition()<scrolled)
        compose.onNodeWithTag("playback-scrub-tooltip",useUnmergedTree=true).assertDoesNotExist()
        compose.runOnIdle {assertTrue(requests.isEmpty())}
        rail.performTouchInput {click(center)}
        compose.runOnIdle {assertEquals(1,requests.size)}
    }

    @Test fun seekReceiptSurvivesItsOwnRevisionButModeChangeCannotReplay() {
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),listOf(ClockSpan("b",20000)))
        val state=mutableStateOf(PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",positionMs=5000,durationMs=20000,accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority))
        var completion:((Boolean)->Unit)?=null
        var commands=0
        compose.setContent {SoundQTheme {androidx.compose.foundation.layout.Column {FullPlayerClock(state.value) {_,_,_,valid,_,done->assertTrue(valid());commands++;completion=done}}}}
        compose.onNodeWithTag("player-clock-progress").performSemanticsAction(SemanticsActions.SetProgress){it(.5f)}
        compose.onNodeWithText("Seeking").assertIsDisplayed()
        compose.runOnIdle {state.value=state.value.copy(clockAuthority=authority.copy(owner=authority.owner.copy(revision=3)))}
        compose.onNodeWithText("Seeking").assertIsDisplayed()
        compose.runOnIdle {completion!!(false)}
        compose.onNodeWithText("Seek not confirmed. Try again.").assertIsDisplayed()
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        compose.onNodeWithContentDescription("Current song clock").performClick()
        compose.runOnIdle {assertEquals(1,commands)}
    }
    @Test fun admittedAppendKeepsTheMountedSliderPendingUntilSuccess() {
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),listOf(ClockSpan("b",20000)))
        val state=mutableStateOf(PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",selectionIncarnation=10,
            positionMs=5000,durationMs=20000,accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority))
        var request=""
        var completion:((Boolean)->Unit)?=null
        compose.setContent {SoundQTheme {androidx.compose.foundation.layout.Column {
            FullPlayerClock(state.value) {_,_,_,valid,id,done->assertTrue(valid());request=id;completion=done}
        }}}
        compose.onNodeWithTag("player-clock-progress").performSemanticsAction(SemanticsActions.SetProgress){it(.5f)}
        compose.onNodeWithText("Seeking").assertIsDisplayed()
        compose.runOnIdle {
            assertTrue(request.isNotEmpty())
            state.value=state.value.copy(selectionIncarnation=11,sourceQueueIncarnation="appended",sessionIdentity="after-session",clockScopeRevision=1,
                clockSeekAppend=ClockSeekAppend(request,"queue","appended","redacted","after-session"),
                clockAuthority=authority.copy(owner=authority.owner.copy(queue="appended",revision=3)))
        }
        compose.onNodeWithText("Seeking").assertIsDisplayed()
        compose.onNodeWithTag("player-clock-progress").assertIsNotEnabled()
        compose.runOnIdle {completion!!(true)}
        compose.onNodeWithText("Seeking").assertDoesNotExist()
        compose.onNodeWithText("Seek not confirmed. Try again.").assertDoesNotExist()
        compose.onNodeWithTag("player-clock-progress").assertIsEnabled()
    }
    @Test fun expectedDestinationStaysSeekingUntilFailedReceipt()=destinationReceipt(false)
    @Test fun expectedDestinationStaysSeekingUntilSuccessfulReceipt()=destinationReceipt(true)
    private fun destinationReceipt(ok:Boolean) {
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),listOf(ClockSpan("a1",10000),ClockSpan("b",20000),ClockSpan("a2",10000)))
        val state=mutableStateOf(PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",selectionIncarnation=10,positionMs=5000,durationMs=20000,accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority))
        var completion:((Boolean)->Unit)?=null
        var validity:(()->Boolean)?=null
        var requests=0
        compose.setContent {SoundQTheme {androidx.compose.foundation.layout.Column {
            FullPlayerClock(state.value) {p,m,pos,valid,_,done->
                assertTrue(valid());assertEquals(ClockDestination("a2",2500),projectPlayerClock(p,m).destination(pos))
                requests++;completion=done;validity=valid
            }
        }}}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        compose.onNodeWithTag("player-clock-progress").performSemanticsAction(SemanticsActions.SetProgress){it(.8125f)}
        compose.onNodeWithText("Seeking").assertIsDisplayed()
        compose.runOnIdle {
            // onMediaItemTransition and publish can both retire the old controller selection.
            state.value=state.value.copy(selectedOccurrence="a2",selectionIncarnation=12,clockOccurrenceRevision=1,durationMs=10000,positionMs=2500,
                clockAuthority=authority.copy(owner=authority.owner.copy(selected="a2",revision=3)))
        }
        compose.onNodeWithText("Seeking").assertIsDisplayed()
        compose.onNodeWithTag("player-clock-progress").assertIsNotEnabled()
        compose.runOnIdle {assertTrue(validity!!());assertEquals(1,requests);completion!!(ok)}
        compose.onNodeWithText("Seeking").assertDoesNotExist()
        compose.onNodeWithTag("player-clock-progress").assertIsEnabled()
        if(ok)compose.onNodeWithText("Seek not confirmed. Try again.").assertDoesNotExist()
        else compose.onNodeWithText("Seek not confirmed. Try again.").assertIsDisplayed()
    }
    @Test fun expectedDestinationThenSameIdAbaRetiresHeldReceipt() {
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),listOf(ClockSpan("a1",10000),ClockSpan("b",20000),ClockSpan("a2",10000)))
        val state=mutableStateOf(PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",selectionIncarnation=10,positionMs=5000,durationMs=20000,accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority))
        var completion:((Boolean)->Unit)?=null
        var validity:(()->Boolean)?=null
        compose.setContent {SoundQTheme {androidx.compose.foundation.layout.Column {FullPlayerClock(state.value) {_,_,_,v,_,d->validity=v;completion=d}}}}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        compose.onNodeWithTag("player-clock-progress").performSemanticsAction(SemanticsActions.SetProgress){it(.8125f)}
        compose.runOnIdle {state.value=state.value.copy(selectedOccurrence="a2",selectionIncarnation=12,clockOccurrenceRevision=1,durationMs=10000,clockAuthority=authority.copy(owner=authority.owner.copy(selected="a2",revision=3)))}
        compose.onNodeWithText("Seeking").assertIsDisplayed()
        compose.runOnIdle {state.value=state.value.copy(selectionIncarnation=14,clockOccurrenceRevision=3)}
        compose.onNodeWithText("Seeking").assertDoesNotExist()
        compose.runOnIdle {assertFalse(validity!!());completion!!(false)}
        compose.onNodeWithText("Seek not confirmed. Try again.").assertDoesNotExist()
    }
    @Test fun modeChangesOnlyPresentationAndQueueSeekUsesExactSecondA() {
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),listOf(ClockSpan("a1",10000),ClockSpan("b",20000),ClockSpan("a2",10000)))
        val state=mutableStateOf(PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",positionMs=5000,durationMs=20000,accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority))
        val requests=mutableListOf<ClockDestination>()
        var transport=0
        compose.setContent {SoundQTheme {SoundQFullPlayerContent("B","Artist",false,true,false,5000,20000,"b",{},{transport++},{transport++},{},clockContent={
            FullPlayerClock(state.value) {p,m,position,valid,_,done->assertTrue(valid());requests+=checkNotNull(projectPlayerClock(p,m).destination(position));done(true)}
        })}}
        compose.onNodeWithTag("player-clock-time").assertTextEquals("0:05 / 0:20")
        compose.onNodeWithContentDescription("Whole queue clock").performClick().assertIsSelected()
        compose.onNodeWithTag("player-clock-time").assertTextEquals("0:15 / 0:40")
        compose.runOnIdle {assertEquals(0,transport);assertTrue(requests.isEmpty());assertEquals(5000L,state.value.positionMs)}
        compose.onNodeWithTag("player-clock-progress").performSemanticsAction(SemanticsActions.SetProgress){it(0.8125f)}
        compose.runOnIdle {assertEquals(listOf(ClockDestination("a2",2500)),requests);assertEquals(0,transport)}
        compose.onNodeWithContentDescription("Current song clock").performClick()
        compose.onNodeWithTag("player-clock-time").assertTextEquals("0:05 / 0:20")
        compose.runOnIdle {state.value=state.value.copy(clockAuthority=null)}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        compose.onNodeWithTag("player-clock-time").assertTextEquals("— / —")
        compose.onNodeWithTag("player-clock-progress").assertIsNotEnabled()
        compose.onNodeWithText("Queue clock unavailable").assertIsDisplayed()
    }
}
