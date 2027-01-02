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
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.graphics.PixelMap
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.luminance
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
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import soundq.design.generated.SoundQAppearance

// Slider semantics can extend past the physical track. Drive the painted divider, not a slop offset.
internal fun SemanticsNodeInteraction.songCut(fraction:Float):Float {
    val image=captureToImage().toPixelMap()
    val y=image.height/2
    val around=(image.width*fraction).toInt()
    val spread=image.width/28
    val background=image[around,2]
    val cut=(around-spread..around+spread).filter {image[it,y]==background}
    assertTrue("Missing divider near $fraction",cut.isNotEmpty()&&cut.last()-cut.first()<spread)
    return (cut.first()+cut.last()+1)*.5f
}

/** Compiled native consuming contract. Run only on the integration owner's fixture device. */
class PlayerClockJourneyTest {
    @get:Rule val compose=createAndroidComposeRule<ComponentActivity>()
    private val toasts=ShownToasts()
    @After fun stopWatchingToasts()=toasts.close()
    private fun places()=compose.onRoot(useUnmergedTree=true).fetchSemanticsNode().places()
    private fun captureScrub(name:String) {
        if(InstrumentationRegistry.getArguments().getString("captureScrubPreview")=="true")captureListeningStage(name)
    }

    private val recordPreview get()=InstrumentationRegistry.getArguments().getString("recordScrubPreview")=="true"

    /** Recording only: show the contact actually received by the test window. Never consume it. */
    @Composable private fun contactMarker():Modifier {
        if(!recordPreview)return Modifier
        var finger by remember {mutableStateOf<Offset?>(null)}
        return Modifier.pointerInput(Unit) {
            awaitPointerEventScope {
                while(true)finger=awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull {it.pressed}?.position
            }
        }.drawWithContent {
            drawContent()
            finger?.let {
                drawCircle(Color.White.copy(alpha=.25f),15.dp.toPx(),it)
                drawCircle(Color.White.copy(alpha=.9f),15.dp.toPx(),it,style=Stroke(1.5.dp.toPx()))
            }
        }
    }

    @Composable private fun TestPlayer(
        state:PlaybackProjection,
        onSeek:(ClockDestination)->Unit,
    ) {
        androidx.compose.material3.Surface(modifier=contactMarker(),color=SoundQ.colors.sheet) {
            SoundQFullPlayerContent(state.title.orEmpty(),state.artist,false,true,false,state.positionMs,state.durationMs,
                state.selectedOccurrence,{},{},{},{},clockContent={
                    FullPlayerClock(state) {p,m,pos,valid,_,done->
                        assertTrue(valid());onSeek(checkNotNull(projectPlayerClock(p,m).destination(pos)));done(true)
                    }
                })
        }
    }

    @Test fun songAndQueueRailsHaveAVisibleRemainderInBothThemes() {
        val appearance=mutableStateOf(SoundQAppearance.Light)
        val state=queueProjection()
        compose.setContent {SoundQTheme(appearance=appearance.value) {
            TestPlayer(state) {fail("Viewing a queue cannot seek")}
        }}
        val rail=compose.onNodeWithTag("player-clock-progress")
        val time=compose.onNodeWithTag("player-clock-time")
        for(theme in listOf(SoundQAppearance.Light,SoundQAppearance.Dark)) {
            compose.runOnIdle {appearance.value=theme}
            compose.onNodeWithContentDescription("Current song clock").performClick()
            time.assertTextEquals("0:30 / 1:00")
            val bounds=rail.fetchSemanticsNode().boundsInRoot
            val song=rail.captureToImage().toPixelMap()
            val y=song.height/2
            val played=song[song.width/6,y]
            val unplayed=song[5*song.width/6,y]
            val sheet=song[5*song.width/6,2]
            val contrast=(maxOf(unplayed.luminance(),sheet.luminance())+.05f)/(minOf(unplayed.luminance(),sheet.luminance())+.05f)
            assertTrue("$theme unplayed track contrast: $contrast",contrast>=3f)
            assertNotEquals(played,unplayed)
            assertTrue(time.fetchSemanticsNode().boundsInRoot.bottom<=bounds.top+1)
            captureScrub("song-${theme.name.lowercase()}")
            compose.onNodeWithContentDescription("Whole queue clock").performClick()
            time.assertTextEquals("1:30 / 4:00")
            assertEquals(bounds,rail.fetchSemanticsNode().boundsInRoot)
            val queue=rail.captureToImage().toPixelMap()
            // Three short cuts, in the played as well as the unplayed part of the rail.
            for(i in 1..3) {
                val x=queue.width*i/4
                val side=queue[x-queue.width/18,y]
                assertNotEquals(sheet,side)
                assertEquals(side,queue[x+queue.width/18,y])
                assertTrue("$theme missing start $i",(x-queue.width/40..x+queue.width/40).any {queue[it,y]!=side})
            }
            assertEquals(played,queue[queue.width/6,y])
            assertEquals(unplayed,queue[5*queue.width/6,y])
            captureScrub("queue-${theme.name.lowercase()}")
        }
    }

    private fun queueProjection():PlaybackProjection {
        val first=QueueOccurrence("a1",1,"Low Tide","Seabird",false,60000)
        val now=QueueOccurrence("b",2,"Afterglow","North Window",false,60000)
        val next=QueueOccurrence("c",3,"Last Train Across the Harbor at Midnight","Signal Fires",false,60000)
        val again=first.copy(occurrenceId="a2")
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),
            listOf(first,now,next,again).map {ClockSpan(it.occurrenceId,it.durationMs)})
        return PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",title=now.title,
            artist=now.artist,queue=listOf(again,next,first,now),positionMs=30000,durationMs=60000,accountEpoch=1,
            arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority,shuffle=true)
    }

    @Test fun queuePreviewFollowsContactAndLiftingEscapesTheExactStart() {
        val state=queueProjection()
        val requests=mutableListOf<ClockDestination>()
        compose.setContent {SoundQTheme(appearance=SoundQAppearance.Dark) {
            TestPlayer(state) {requests+=it}
        }}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        val rail=compose.onNodeWithTag("player-clock-progress")
        val card=compose.onNodeWithTag("playback-scrub-preview",useUnmergedTree=true)
        val title=compose.onNodeWithTag("playback-scrub-title",useUnmergedTree=true)
        val artist=compose.onNodeWithTag("playback-scrub-artist",useUnmergedTree=true)
        val time=compose.onNodeWithTag("playback-scrub-tooltip",useUnmergedTree=true)
        val bounds=rail.fetchSemanticsNode().boundsInRoot
        val density=compose.density.density
        val middle=rail.songCut(.5f)
        val reprise=rail.songCut(.75f)
        if(recordPreview)SystemClock.sleep(800)
        rail.performTouchInput {down(Offset(width*.375f,center.y))}
        if(recordPreview) {
            // Slow, independent recording pass. The assertions below also run without the overlay.
            compose.mainClock.autoAdvance=false
            fun travel(start:Float,end:Float,frames:Int) {
                repeat(frames) {i->
                    rail.performTouchInput {moveTo(Offset(start+(end-start)*(i+1)/frames,center.y))}
                    compose.mainClock.advanceTimeBy(32);compose.waitForIdle();SystemClock.sleep(25)
                }
            }
            val down=bounds.width*.375f
            travel(down,bounds.width*.15f,15)
            travel(bounds.width*.15f,reprise,40)
            travel(reprise,middle+2*density,18)
            repeat(42) {compose.mainClock.advanceTimeBy(80);compose.waitForIdle();SystemClock.sleep(65)}
            compose.mainClock.autoAdvance=true
        } else rail.performTouchInput {moveTo(Offset(middle+2.dp.toPx(),center.y))}
        time.assertIsDisplayed().assertTextEquals("2:00 / 4:00")
        title.assertIsDisplayed().assertTextEquals("Last Train Across the Harbor at Midnight")
        artist.assertIsDisplayed().assertTextEquals("Signal Fires")
        assertTrue(title.fetchSemanticsNode().boundsInRoot.bottom<=artist.fetchSemanticsNode().boundsInRoot.top+1)
        assertTrue(artist.fetchSemanticsNode().boundsInRoot.bottom<=time.fetchSemanticsNode().boundsInRoot.top+1)
        val snapped=card.fetchSemanticsNode().boundsInRoot
        assertTrue(snapped.bottom<=bounds.center.y-32*density)
        captureScrub("queue-snapped")
        if(recordPreview)repeat(22) {
            rail.performTouchInput {moveBy(Offset(0f,-7.5.dp.toPx()))}
            compose.mainClock.advanceTimeBy(32);SystemClock.sleep(32)
        } else rail.performTouchInput {moveBy(Offset(0f,-165.dp.toPx()))}
        time.assertTextEquals("2:00.000 / 4:00")
        rail.performTouchInput {moveBy(Offset(1.dp.toPx(),0f))}
        time.assertTextEquals("2:00.001 / 4:00")
        val lifted=card.fetchSemanticsNode().boundsInRoot
        assertEquals(165*density,snapped.bottom-lifted.bottom,2f)
        assertEquals(density,lifted.center.x-snapped.center.x,2f)
        captureScrub("queue-lifted")
        if(recordPreview) {
            repeat(18) {rail.performTouchInput {moveBy(Offset(-3.dp.toPx(),0f))};SystemClock.sleep(35)}
            title.assertTextEquals("Afterglow")
            repeat(18) {rail.performTouchInput {moveBy(Offset(3.dp.toPx(),0f))};SystemClock.sleep(35)}
            time.assertTextEquals("2:00.001 / 4:00")
            SystemClock.sleep(450)
        }
        compose.runOnIdle {assertTrue(requests.isEmpty())}
        rail.performTouchInput {up()}
        card.assertDoesNotExist()
        compose.runOnIdle {assertEquals(listOf(ClockDestination("c",1)),requests)}
        rail.performTouchInput {click(Offset(reprise-1.dp.toPx(),center.y))}
        compose.runOnIdle {assertEquals(listOf(ClockDestination("c",1),ClockDestination("a2",0)),requests)}
        if(recordPreview)SystemClock.sleep(800)
    }

    @Test fun previewOnlyCoversThePartOfTheTitleAndClockChoicesUnderIt() {
        val state=queueProjection()
        compose.setContent {SoundQTheme(reducedMotion=true,appearance=SoundQAppearance.Light) {
            TestPlayer(state) {fail("A cancelled drag must not seek")}
        }}
        // Select without a touch ripple in the reference image. The drag itself uses real pointer events.
        val queue=compose.onNodeWithContentDescription("Whole queue clock")
        queue.performSemanticsAction(SemanticsActions.OnClick) {assertTrue(it())}
        queue.assertIsSelected()
        val rail=compose.onNodeWithTag("player-clock-progress")
        val card=compose.onNodeWithTag("playback-scrub-preview",true)
        val labels=listOf("Afterglow","North Window","Song","Queue").associateWith {
            compose.onNodeWithText(it,useUnmergedTree=true).fetchSemanticsNode().boundsInRoot
        }
        val resting=compose.onRoot().captureToImage().toPixelMap()
        captureScrub("overlay-rest")
        val exposed=mutableSetOf<String>()
        val missing=mutableSetOf<String>()
        fun checkFrame(stage:String) {
            // A skipped draw still has layout bounds and semantics. Compare the actual exposed glyphs.
            val covered=card.assertIsDisplayed().fetchSemanticsNode().boundsInRoot.inflate(12*compose.density.density)
            val held=compose.onRoot().captureToImage().toPixelMap()
            for((name,box) in labels) {
                for(y in box.top.toInt() until box.bottom.toInt())for(x in box.left.toInt() until box.right.toInt()) {
                    if(covered.contains(Offset(x.toFloat(),y.toFloat()))||resting[x,y].luminance()>.25f)continue
                    exposed+=name
                    if(resting[x,y]!=held[x,y])missing+=name
                }
            }
            captureScrub(stage)
        }
        rail.performTouchInput {down(center);moveTo(Offset(1f,center.y))}
        checkFrame("overlay-left")
        rail.performTouchInput {moveTo(Offset(width-1f,center.y))}
        checkFrame("overlay-right")
        rail.performTouchInput {moveBy(Offset(0f,-165.dp.toPx()))}
        checkFrame("overlay-up")
        rail.performTouchInput {cancel()}
        card.assertDoesNotExist()
        queue.assertIsSelected()
        captureScrub("overlay-cancel")
        assertEquals("Held frames must expose ink from every label",labels.keys,exposed)
        assertTrue("Exposed player labels disappeared: $missing",missing.isEmpty())
    }

    @Test fun previewTracksEachQueueEntryAtBothEdgesAndRetiresOnOwnerChange() {
        val value=mutableStateOf(queueProjection())
        val requests=mutableListOf<ClockDestination>()
        compose.setContent { SoundQTheme(reducedMotion=true,appearance=SoundQAppearance.Light) {
            TestPlayer(value.value) {requests+=it}
        }}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        val rail=compose.onNodeWithTag("player-clock-progress")
        val card=compose.onNodeWithTag("playback-scrub-preview",true)
        val title=compose.onNodeWithTag("playback-scrub-title",true)
        val time=compose.onNodeWithTag("playback-scrub-tooltip",true)
        val artist=compose.onNodeWithTag("playback-scrub-artist",true)
        val middle=rail.songCut(.5f)
        val reprise=rail.songCut(.75f)
        val window=compose.onNodeWithTag("player-body").fetchSemanticsNode().boundsInRoot
        val before=rail.fetchSemanticsNode().boundsInRoot
        rail.performTouchInput {down(center);moveTo(Offset(1f,center.y))}
        title.assertTextEquals("Low Tide");artist.assertTextEquals("Seabird");time.assertTextEquals("0:00 / 4:00")
        val left=card.fetchSemanticsNode().boundsInRoot
        assertTrue(left.left>=window.left&&left.top>=window.top)
        captureScrub("queue-left")
        rail.performTouchInput {moveTo(Offset(middle,center.y))}
        title.assertTextContains("Last Train",substring=true);artist.assertTextEquals("Signal Fires")
        rail.performTouchInput {moveTo(Offset(reprise,center.y))}
        time.assertTextEquals("3:00 / 4:00");title.assertTextEquals("Low Tide")
        rail.performTouchInput {moveTo(Offset(width-1f,center.y))}
        time.assertTextEquals("4:00 / 4:00")
        val right=card.fetchSemanticsNode().boundsInRoot
        assertTrue(right.right<=window.right&&right.left>left.left)
        captureScrub("queue-right")
        rail.performTouchInput {cancel()}
        card.assertDoesNotExist();assertEquals(before,rail.fetchSemanticsNode().boundsInRoot)
        rail.performTouchInput {down(center);moveTo(Offset(reprise,center.y))}
        time.assertTextEquals("3:00 / 4:00")
        compose.runOnIdle {
            val previous=value.value
            val clock=checkNotNull(previous.clockAuthority)
            value.value=previous.copy(clockAuthority=clock.copy(owner=clock.owner.copy(revision=clock.owner.revision+1)))
        }
        card.assertDoesNotExist()
        rail.performTouchInput {up()}
        compose.runOnIdle {assertTrue(requests.isEmpty())}
        rail.performTouchInput {click(Offset(reprise,center.y))}
        compose.runOnIdle {assertEquals(listOf(ClockDestination("a2",0)),requests)}
    }

    @Test fun heldOverflowScrollsOnlyTheLongTitleWhileTheExactTimeStaysStill() {
        val state=queueProjection()
        compose.setContent {SoundQTheme(appearance=SoundQAppearance.Dark) {
            TestPlayer(state) {fail("A cancelled preview cannot seek")}
        }}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        val rail=compose.onNodeWithTag("player-clock-progress")
        val title=compose.onNodeWithTag("playback-scrub-title",true)
        val artist=compose.onNodeWithTag("playback-scrub-artist",true)
        val time=compose.onNodeWithTag("playback-scrub-tooltip",true)
        compose.onNodeWithTag("player-clock-time").assertTextEquals("1:30 / 4:00")
        // The Compose test rule cancels infinite animations while it advances automatically.
        compose.mainClock.autoAdvance=false
        try {
            rail.performTouchInput {down(Offset(width*.3f,center.y));moveTo(center)}
            repeat(5) {compose.mainClock.advanceTimeByFrame();compose.waitForIdle()}
            captureScrub("marquee-rest")
            time.assertTextEquals("2:00 / 4:00")
            fun picture(node:SemanticsNodeInteraction):PixelMap {
                val bounds=node.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
                assertFalse("Empty marquee bounds: $bounds",bounds.isEmpty)
                // Read the real sheet, not the marquee's unbounded text layout.
                val screen=compose.onRoot().captureToImage()
                val bitmap=android.graphics.Bitmap.createBitmap(screen.asAndroidBitmap(),bounds.left.toInt(),bounds.top.toInt(),
                    bounds.width.toInt(),bounds.height.toInt())
                return bitmap.asImageBitmap().toPixelMap()
            }
            val start=picture(title)
            val fit=picture(artist)
            val stamp=picture(time)
            compose.mainClock.advanceTimeBy(2800);compose.waitForIdle()
            captureScrub("marquee-running")
            assertTrue("The long preview title did not move",changedRailWidth(start,picture(title))>start.width/2)
            assertEquals(0,changedRailWidth(fit,picture(artist)))
            assertEquals(0,changedRailWidth(stamp,picture(time)))
            time.assertTextEquals("2:00 / 4:00")
            rail.performTouchInput {cancel()}
        } finally {compose.mainClock.autoAdvance=true}
        time.assertDoesNotExist()
    }

    @Test fun mirroredQueueUsesPhysicalContactSideAndReversedTiming() {
        val base=queueProjection()
        val queue=checkNotNull(base.clockAuthority)
        val p=base.copy(clockAuthority=queue.copy(spans=listOf(ClockSpan("a1",30000),ClockSpan("b",60000),
            ClockSpan("c",120000),ClockSpan("a2",30000))))
        val requests=mutableListOf<ClockDestination>()
        compose.setContent {SoundQTheme(reducedMotion=true,appearance=SoundQAppearance.Light) {
            CompositionLocalProvider(androidx.compose.ui.platform.LocalLayoutDirection provides androidx.compose.ui.unit.LayoutDirection.Rtl) {
                TestPlayer(p) {requests+=it}
            }
        }}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        val rail=compose.onNodeWithTag("player-clock-progress")
        val time=compose.onNodeWithTag("playback-scrub-tooltip",true)
        val x=rail.songCut(.625f)
        rail.performTouchInput {down(Offset(width*.3f,center.y));moveTo(Offset(x,center.y))}
        time.assertTextEquals("1:30 / 4:00")
        val card=compose.onNodeWithTag("playback-scrub-preview",true).fetchSemanticsNode().boundsInRoot
        assertTrue(card.center.x>rail.fetchSemanticsNode().boundsInRoot.center.x)
        rail.performTouchInput {moveBy(Offset(0f,-165.dp.toPx()));moveBy(Offset(-1.dp.toPx(),0f))}
        time.assertTextEquals("1:30.001 / 4:00")
        captureScrub("queue-rtl")
        rail.performTouchInput {up()}
        compose.runOnIdle {assertEquals(listOf(ClockDestination("c",1)),requests)}
    }

    @Test fun largeTextHoldNearTopKeepsTheTimeClearEvenOnAShortScreen() {
        val state=queueProjection()
        compose.setContent { SoundQTheme(appearance=SoundQAppearance.Light) {
            val screen=androidx.compose.ui.platform.LocalDensity.current
            CompositionLocalProvider(androidx.compose.ui.platform.LocalDensity provides androidx.compose.ui.unit.Density(screen.density,1.5f)) {
                Box(Modifier.height(410.dp)) {TestPlayer(state) {fail("cancelled")}}
            }
        }}
        val rail=compose.onNodeWithTag("player-clock-progress").performScrollTo().assertIsDisplayed()
        val initial=rail.fetchSemanticsNode().boundsInRoot
        val window=compose.onNodeWithTag("player-body").fetchSemanticsNode().boundsInRoot
        val contact=window.top+54*compose.density.density
        rail.performTouchInput {down(center);moveBy(Offset(0f,contact-initial.center.y))}
        val card=compose.onNodeWithTag("playback-scrub-preview",true).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val time=compose.onNodeWithTag("playback-scrub-tooltip",true).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        captureScrub("short-text")
        assertTrue("$card outside $window",card.top>=window.top&&card.bottom<=window.bottom&&card.left>=window.left&&card.right<=window.right)
        val clearance=32*compose.density.density
        assertTrue("Covered preview at $contact: $card with $time",card.bottom<=contact-clearance||card.top>=contact+clearance)
        assertEquals(initial,rail.fetchSemanticsNode().boundsInRoot)
        rail.performTouchInput {cancel()}
    }

    @Test fun lensResolvesASongStartInsideOnePixelOfTheWholeQueue() {
        val p=queueProjection()
        val rows=List(1000) {QueueOccurrence("song-$it",it+1L,"Track ${it+1}","Ensemble",false,120000)}
        val authority=checkNotNull(p.clockAuthority)
        val source=p.copy(selectedOccurrence=rows[500].occurrenceId,queue=rows,title=rows[500].title,artist=rows[500].artist,
            durationMs=120000,positionMs=24,clockAuthority=authority.copy(owner=authority.owner.copy(selected=rows[500].occurrenceId),
                spans=rows.map {ClockSpan(it.occurrenceId,it.durationMs)}))
        val requests=mutableListOf<ClockDestination>()
        compose.setContent {SoundQTheme(reducedMotion=true,appearance=SoundQAppearance.Dark) {
            TestPlayer(source) {requests+=it}
        }}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        val rail=compose.onNodeWithTag("player-clock-progress")
        val title=compose.onNodeWithTag("playback-scrub-title",true)
        rail.performTouchInput {down(center);moveBy(Offset(0f,-165.dp.toPx()))}
        title.assertTextEquals("Track 501")
        val pixels=compose.onNodeWithTag("playback-scrub-lens",true).captureToImage().toPixelMap()
        val x=(pixels.width/2-24*compose.density.density).toInt()
        val y=pixels.height/2
        assertEquals(appearanceColors(SoundQAppearance.Dark,false).focus,pixels[x,y])
        captureScrub("dense-boundary")
        rail.performTouchInput {moveBy(Offset(-25.dp.toPx(),0f))}
        title.assertTextEquals("Track 500")
        compose.runOnIdle {assertTrue(requests.isEmpty())}
        rail.performTouchInput {up()}
        compose.runOnIdle {assertEquals(listOf(ClockDestination("song-499",119999)),requests)}
    }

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
        val choice=compose.onNodeWithTag("player-clock-choice")
        val modes=choice.fetchSemanticsNode().boundsInRoot
        val card=compose.onNodeWithTag("playback-scrub-preview",useUnmergedTree=true)
        assertTrue(timeLane.top>=modes.bottom-1&&timeLane.bottom<=before.top+1)
        val record=InstrumentationRegistry.getArguments().getString("recordPrecisionZoom")=="true"
        if(record)android.os.SystemClock.sleep(600)
        rail.performTouchInput {down(center);moveBy(Offset(0f,-45.dp.toPx()))}
        lens.assertIsDisplayed()
        fun paintedWidth():Int {
            val pixels=lens.captureToImage().toPixelMap()
            val base=pixels[0,0]
            val changed=(0 until pixels.width).filter {x->(0 until pixels.height).any {y->pixels[x,y]!=base}}
            return if(changed.isEmpty())0 else changed.last()-changed.first()+1
        }
        val partial=paintedWidth()
        assertTrue("partial zoom must paint a ruler",partial>0)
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
        val centered=card.fetchSemanticsNode().boundsInRoot
        rail.performTouchInput {moveBy(Offset(17.dp.toPx(),0f))}
        tooltip.assertIsDisplayed().assertTextEquals("01:00:00.140 / 02:00:00")
        val bubble=card.fetchSemanticsNode().boundsInRoot
        val density=compose.density.density
        assertTrue(bubble.bottom<=before.center.y-(165+32)*density&&bubble.left>=before.left&&bubble.right<=before.right)
        assertEquals(17*density,bubble.center.x-centered.center.x,2f)
        assertEquals(modes,choice.fetchSemanticsNode().boundsInRoot)
        compose.onNodeWithTag("playback-scrub-title",useUnmergedTree=true).assertIsDisplayed().assertTextEquals("Long recording")
        compose.onNodeWithTag("playback-scrub-artist",useUnmergedTree=true).assertIsDisplayed().assertTextEquals("Artist")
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
        val before=places()
        compose.onNodeWithTag("player-clock-progress").performSemanticsAction(SemanticsActions.SetProgress){it(.5f)}
        assertQuietPending("0:10 / 0:20")
        compose.runOnIdle {state.value=state.value.copy(clockAuthority=authority.copy(owner=authority.owner.copy(revision=3)))}
        assertQuietPending("0:10 / 0:20")
        compose.runOnIdle {completion!!(false)}
        compose.waitUntil(5_000) {toasts.texts==listOf("Couldn't seek")}
        assertSettled(.25f)
        compose.onNodeWithTag("player-clock-time").assertTextEquals("0:05 / 0:20")
        assertEquals(before,places())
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
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        val rail=compose.onNodeWithTag("player-clock-progress")
        rail.performSemanticsAction(SemanticsActions.SetProgress){it(.5f)}
        assertQuietPending("0:10 / 0:20")
        compose.runOnIdle {
            assertTrue(request.isNotEmpty())
            state.value=state.value.copy(selectionIncarnation=11,sourceQueueIncarnation="appended",sessionIdentity="after-session",clockScopeRevision=1,
                clockSeekAppend=ClockSeekAppend(request,"queue","appended","redacted","after-session"),
                clockAuthority=authority.copy(owner=authority.owner.copy(queue="appended",revision=3),
                    spans=listOf(ClockSpan("b",20000),ClockSpan("c",20000))))
        }
        assertQuietPending("0:10 / 0:20")
        assertEquals(.5f,rail.fetchSemanticsNode().config[SemanticsProperties.ProgressBarRangeInfo].current,0f)
        compose.runOnIdle {state.value=state.value.copy(positionMs=10000);completion!!(true)}
        assertSettled(.25f)
        compose.onNodeWithTag("player-clock-time").assertTextEquals("0:10 / 0:40")
        assertEquals(emptyList<String>(),toasts.settled())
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
        val before=places()
        compose.onNodeWithTag("player-clock-progress").performSemanticsAction(SemanticsActions.SetProgress){it(.8125f)}
        assertQuietPending("0:32 / 0:40")
        compose.runOnIdle {
            // onMediaItemTransition and publish can both retire the old controller selection.
            state.value=state.value.copy(selectedOccurrence="a2",selectionIncarnation=12,clockOccurrenceRevision=1,durationMs=10000,positionMs=2500,
                clockAuthority=authority.copy(owner=authority.owner.copy(selected="a2",revision=3)))
        }
        assertQuietPending("0:32 / 0:40")
        compose.runOnIdle {assertTrue(validity!!());assertEquals(1,requests);completion!!(ok)}
        assertSettled(.8125f)
        if(ok)assertEquals(emptyList<String>(),toasts.settled())
        else compose.waitUntil(5_000) {toasts.texts==listOf("Couldn't seek")}
        assertEquals(before,places())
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
        assertQuietPending("0:32 / 0:40")
        compose.runOnIdle {state.value=state.value.copy(selectionIncarnation=14,clockOccurrenceRevision=3,positionMs=0)}
        assertSettled(.75f)
        compose.runOnIdle {assertFalse(validity!!());completion!!(false)}
        assertSettled(.75f)
        assertEquals(emptyList<String>(),toasts.settled())
    }
    private fun assertSettled(fraction:Float) {
        val rail=compose.onNodeWithTag("player-clock-progress").assertIsEnabled()
        rail.assert(!SemanticsMatcher.expectValue(SemanticsProperties.StateDescription,"Seeking"))
        assertEquals(fraction,rail.fetchSemanticsNode().config[SemanticsProperties.ProgressBarRangeInfo].current,0f)
        compose.onNodeWithTag("playback-seek-shimmer",useUnmergedTree=true).assertDoesNotExist()
    }
    private fun assertQuietPending(clock:String) {
        compose.onNodeWithTag("player-clock-time").assertTextEquals(clock)
        compose.onNodeWithTag("player-clock-progress").assertIsNotEnabled()
        compose.onNodeWithTag("playback-seek-shimmer",useUnmergedTree=true).assertDoesNotExist()
        compose.onNodeWithTag("player-clock-progress").assert(!SemanticsMatcher.expectValue(SemanticsProperties.StateDescription,"Seeking"))
    }

    @Test fun seekKeepsTheTargetWithoutGrayUntilThreeSecondsThenShimmersAtTheSamePosition() {
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),listOf(ClockSpan("b",20_000)))
        val state=mutableStateOf(PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",
            positionMs=15_000,durationMs=20_000,accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority))
        var complete:((Boolean)->Unit)?=null
        compose.setContent {SoundQTheme {SoundQFullPlayerContent("Long recording","Artist",false,true,false,15_000,20_000,"b",
            {},{},{},{},clockContent={FullPlayerClock(state.value) {_,_,_,valid,_,finish->
            assertTrue(valid());complete=finish
        }})}}
        val rail=compose.onNodeWithTag("player-clock-progress")
        val shimmer=compose.onNodeWithTag("playback-seek-shimmer",useUnmergedTree=true)
        val settled=rail.captureToImage().toPixelMap()
        val bounds=rail.fetchSemanticsNode().boundsInRoot
        compose.runOnIdle {state.value=state.value.copy(positionMs=5_000)}
        rail.assertIsEnabled().performSemanticsAction(SemanticsActions.SetProgress){it(.75f)}
        compose.runOnIdle {state.value=state.value.copy(preparing=true,positionMs=5_100)}
        assertQuietPending("0:15 / 0:20")
        assertEquals("quiet pending must paint exactly like the settled rail at the same target",0,
            changedRailWidth(settled,rail.captureToImage().toPixelMap()))
        compose.mainClock.autoAdvance=false
        try {
            compose.mainClock.advanceTimeBy(2_850)
            compose.waitForIdle()
            assertQuietPending("0:15 / 0:20")
            compose.mainClock.advanceTimeBy(250)
            compose.waitForIdle()
            shimmer.assertIsDisplayed()
            rail.assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription,"Seeking"))
            compose.onNodeWithTag("player-clock-time").assertTextEquals("0:15 / 0:20")
            assertEquals(bounds,rail.fetchSemanticsNode().boundsInRoot)
            val slow=rail.captureToImage().toPixelMap()
            assertTrue("slow rail must visibly change",changedRailWidth(settled,slow)>0)
            compose.mainClock.advanceTimeBy(320)
            compose.waitForIdle()
            assertTrue("shimmer must move across the native rail",changedRailWidth(slow,rail.captureToImage().toPixelMap())>0)
        } finally {compose.mainClock.autoAdvance=true}
        compose.runOnIdle {state.value=state.value.copy(preparing=false,positionMs=15_125);complete!!(true)}
        shimmer.assertDoesNotExist()
        rail.assertIsEnabled()
        compose.onNodeWithTag("player-clock-time").assertTextEquals("0:15 / 0:20")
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
        val known=places()
        compose.runOnIdle {state.value=state.value.copy(clockAuthority=null)}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        compose.onNodeWithTag("player-clock-time").assertTextEquals("— / —")
        compose.onNodeWithTag("player-clock-progress").assertIsNotEnabled()
            .assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription,"Duration unavailable"))
        samePlaces("An unknown time is a dash, not another line",known,places())
        compose.onNodeWithContentDescription("Current song clock").performClick()
        compose.runOnIdle {state.value=state.value.copy(durationMs=0)}
        compose.onNodeWithTag("player-clock-time").assertTextEquals("0:05 / —")
        samePlaces("only the length is unknown",known,places())
        assertEquals(emptyList<String>(),toasts.settled())
    }

    /** The whole player, so a line anywhere in it that pushes something else is caught. */
    @Test fun failedSeekIsOneToastAndMovesNothingInThePlayer() {
        val authority=PlaybackClockAuthority(ClockOwner("service",1,"queue",2,"b"),listOf(ClockSpan("b",20_000),ClockSpan("c",10_000)))
        val state=mutableStateOf(PlaybackProjection(connection=PlaybackProjection.Connection.Connected,selectedOccurrence="b",
            positionMs=5_000,durationMs=20_000,accountEpoch=1,arrangementService="service",sourceQueueIncarnation="queue",clockAuthority=authority))
        var complete:((Boolean)->Unit)?=null
        compose.setContent {SoundQTheme {SoundQFullPlayerContent("A song","Artist",false,true,false,5_000,20_000,"b",
            {},{},{},{},onPrevious={},onNext={},canNext=true,onShuffle={},onRepeat={},clockContent={FullPlayerClock(state.value) {_,_,_,valid,_,finish->
            assertTrue(valid());complete=finish
        }})}}
        for(clock in listOf("Current song clock" to "0:05 / 0:20","Whole queue clock" to "0:05 / 0:30")) {
            compose.onNodeWithContentDescription(clock.first).performClick()
            val before=places()
            val said=toasts.texts.size
            assertTrue("The player is not mounted: ${before.keys}",before.keys.containsAll(listOf("player-artwork","A song","player-clock-progress","Play","Open listening queue")))
            compose.mainClock.autoAdvance=false
            try {
                compose.onNodeWithTag("player-clock-progress").performSemanticsAction(SemanticsActions.SetProgress){it(.5f)}
                compose.mainClock.advanceTimeBy(64);compose.waitForIdle()
                assertEquals("while it seeks",before,places())
                compose.mainClock.advanceTimeBy(3_200);compose.waitForIdle()
                assertEquals("while it seeks for long",before,places()-"playback-seek-shimmer")
            } finally {compose.mainClock.autoAdvance=true}
            compose.runOnIdle {complete!!(false)}
            compose.waitUntil(5_000) {toasts.texts.size>said}
            assertEquals("after it failed",before,places())
            compose.onNodeWithTag("player-clock-time").assertTextEquals(clock.second)
            assertEquals("Couldn't seek",toasts.settled().drop(said).single())
        }
    }
}
