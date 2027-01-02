package com.soundq.android

import android.graphics.Bitmap
import android.os.SystemClock
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.ViewModelProvider
import androidx.media3.common.Player
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.AuthState
import com.soundq.android.playback.*
import com.soundq.android.product.ProductViewModel
import mockwebserver3.*
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Owned callback fixture only: real service, MediaController, TLS MP3 and JNI.
 * Held network data is the controlled boundary; native receipt and UI are not replaced. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class PlayerClockNativeRecoveryJourneyTest {
    @get:Rule val compose=createAndroidComposeRule<MainActivity>()
    private val toasts=ShownToasts()
    @After fun stopWatchingToasts()=toasts.close()
    private fun places()=compose.onNodeWithTag("player-body",useUnmergedTree=true).fetchSemanticsNode().places()

    @Test fun heldRealDecoderFailureKeepsDestinationFeedback()=heldDestination(false)
    @Test fun heldRealDecoderExpiryKeepsDestinationFeedback()=heldDestination(true)

    private fun start(rows:List<SavedOccurrence>,selected:Int):Pair<CallbackFrontendFixtureApplication,ProductViewModel> {
        val app=InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as CallbackFrontendFixtureApplication
        check(BuildConfig.APPLICATION_ID.startsWith("com.soundq.android.dev.goal"))
        val graph=app.graph
        compose.runOnIdle {graph.session.retire()}
        compose.waitUntil(5000){graph.crossfadePreferences.state.value.ready}
        compose.runOnIdle {assertTrue(graph.crossfadePreferences.setSeconds(requireNotNull(graph.crossfadePreferences.capture()),0){true})}
        val hash=java.security.MessageDigest.getInstance("SHA-256").digest((graph.endpoint.identity+"\u0000fixture-account").toByteArray()).joinToString(""){"%02x".format(it)}
        QueueSnapshotStore(graph.directory.resolve("queue-$hash.json")).write(QueueSnapshot(graph.endpoint.identity,"fixture-account",rows,selected,3000))
        compose.signInThroughSettings("clock@example.test","test-only-password") {graph.session.state.value is AuthState.SignedIn}
        val model=compose.runOnIdle {ViewModelProvider(compose.activity)[ProductViewModel::class.java]}
        compose.waitUntil(15000){model.playback.value.clockAuthority?.owner?.selected==rows[selected].occurrence}
        compose.onNode(hasContentDescription("Fixture 2, Synthetic ensemble") and SemanticsMatcher.expectValue(SemanticsProperties.StateDescription,"Paused")).performClick()
        return app to model
    }

    private fun row(occurrence:String,id:Long)=SavedOccurrence(occurrence,id,"Fixture $id","Synthetic ensemble",false,false,12000,QueueOrigin.Context)
    private fun screenshot(label:String) {
        val instrumentation=InstrumentationRegistry.getInstrumentation()
        val directory=instrumentation.targetContext.filesDir.resolve("listening-20261105").apply {mkdirs()}
        val image=requireNotNull(instrumentation.uiAutomation.takeScreenshot())
        try {directory.resolve("$label.png").outputStream().use {check(image.compress(Bitmap.CompressFormat.PNG,100,it))}}finally {image.recycle()}
    }
    private fun observation(label:String,app:CallbackFrontendFixtureApplication,model:ProductViewModel,extra:JSONObject=JSONObject()) {
        val result=compose.runOnUiThread {
            val native=app.callbackPlayer;val p=model.playback.value
            extra.put("selectedOccurrence",p.selectedOccurrence).put("projectedCount",p.queue.size)
                .put("playerCount",native.mediaItemCount).put("playerIndex",native.currentMediaItemIndex)
                .put("playerPositionMs",native.currentPosition).put("playWhenReady",native.playWhenReady)
                .put("isPlaying",native.isPlaying).put("queueTimingAvailable",projectPlayerClock(p,PlayerClockMode.Queue).totalMs!=null)
        }
        InstrumentationRegistry.getInstrumentation().targetContext.filesDir.resolve("listening-20261105/$label.json").writeText(result.toString(2))
    }

    private fun heldDestination(expire:Boolean) {
        // Each hold uses a source not used by another case, avoiding a cache hit
        // without clearing data or changing the production cache implementation.
        val id=if(expire)72L else 71L
        val (app,model)=start(listOf(row("clock-a1",id),row("clock-b",2),row("clock-a2",id)),1)
        val native=app.callbackPlayer
        val fallback=ProductTransportFixture.server.dispatcher
        val entered=CountDownLatch(1);val release=CountDownLatch(1);val destination=CountDownLatch(1)
        val label=if(expire)"clock-native-expiry" else "clock-native-failure"
        val listener=object:Player.Listener {
            override fun onMediaItemTransition(item:androidx.media3.common.MediaItem?,reason:Int) {if(item?.mediaId=="clock-a2")destination.countDown()}
        }
        ProductTransportFixture.server.dispatcher=object:Dispatcher() {
            override fun dispatch(request:RecordedRequest):MockResponse {
                if(request.url.encodedPath=="/media/$id.mp3") {
                    entered.countDown()
                    check(release.await(25,TimeUnit.SECONDS)){"Owned native media hold exceeded its deadline"}
                    if(!expire)return MockResponse.Builder().code(503).build()
                }
                return fallback.dispatch(request)
            }
        }
        // Arm actual source/selection observation first, without a recurring
        // main-looper sampler. Observe mounted semantics after actuation returns.
        compose.runOnIdle {native.addListener(listener);assertFalse(native.playWhenReady)}
        try {
            compose.onNodeWithContentDescription("Whole queue clock").performClick()
            val before=places()
            screenshot("$label-before")
            val rail=compose.onNodeWithTag("player-clock-progress",useUnmergedTree=true).fetchSemanticsNode()
            val setProgress=checkNotNull(rail.config[SemanticsActions.SetProgress].action)
            val root=compose.runOnUiThread {generateSequence(rail){it.parent}.last()}
            // A normal semantics query waits for Espresso idle. The native seek polls
            // every 10 ms until settlement, so read the live tree on Main instead.
            fun assertPending(loading:Boolean)=compose.runOnUiThread {
                // The queue is on another song now; only what both frames show can be compared.
                val during=checkNotNull(generateSequence(listOf(root)) {level->level.flatMap {it.children}.takeIf {it.isNotEmpty()}}.flatten()
                    .firstOrNull {it.config.getOrNull(SemanticsProperties.TestTag)=="player-body"}).places()
                assertEquals(before.filterKeys(during::containsKey),during.filterKeys(before::containsKey))
                fun SemanticsNode.tagged(tag:String):SemanticsNode? =
                    if(config.getOrNull(SemanticsProperties.TestTag)==tag)this else children.firstNotNullOfOrNull {it.tagged(tag)}
                val bar=checkNotNull(root.tagged("player-clock-progress")).config
                assertTrue(SemanticsProperties.Disabled in bar)
                assertEquals(.75f,bar[SemanticsProperties.ProgressBarRangeInfo].current,0f)
                assertEquals("0:27 / 0:36",checkNotNull(root.tagged("player-clock-time")).config[SemanticsProperties.Text].single().text)
                assertEquals(loading,bar.getOrNull(SemanticsProperties.StateDescription)=="Seeking")
                val shimmer=root.tagged("playback-seek-shimmer")
                if(loading)assertFalse(checkNotNull(shimmer).boundsInRoot.isEmpty) else assertNull(shimmer)
            }
            compose.mainClock.autoAdvance=false
            val started=SystemClock.elapsedRealtime()
            assertTrue("Mounted Queue rail did not accept the gesture",compose.runOnUiThread {setProgress(.75f)})
            assertTrue("Real target source was not requested",entered.await(5,TimeUnit.SECONDS))
            val remaining=(started+5_000-SystemClock.elapsedRealtime()).coerceAtLeast(0)
            assertTrue("Native destination was not selected",destination.await(remaining,TimeUnit.MILLISECONDS))
            compose.mainClock.advanceTimeBy(64)
            assertPending(false)
            compose.mainClock.advanceTimeBy(3_200)
            assertPending(true)
            screenshot("$label-pending")
            observation("$label-pending",app,model,JSONObject().put("heldSourceEntered",true).put("pendingRendered",true).put("nativeReceiptSuccessClaimed",false))
            assertTrue("Missed the native receipt window",SystemClock.elapsedRealtime()-started<8_000)
            if(!expire)release.countDown()
            compose.mainClock.autoAdvance=true
            compose.waitUntil(15000){toasts.texts.isNotEmpty()}
            SystemClock.sleep(600) // For the picture only: let Android finish fading the toast in.
            screenshot("$label-failed")
            assertSettled(model)
            val after=places()
            assertTrue(after.keys.containsAll(listOf("player-artwork","player-clock-progress","player-clock-time","player-clock-choice")))
            assertEquals(before.filterKeys(after::containsKey),after.filterKeys(before::containsKey))
            val elapsed=SystemClock.elapsedRealtime()-started
            if(expire)assertTrue("Native expiry settled before its actual deadline",elapsed>=8000)
            compose.runOnIdle {assertEquals("clock-a2",native.currentMediaItem!!.mediaId);assertFalse(native.playWhenReady);assertFalse(native.isPlaying)}
            // One failure, one toast, also when the decoder reports the same thing by itself.
            assertEquals(listOf("Couldn't seek"),toasts.settled())
            observation(label,app,model,JSONObject().put("elapsedMs",elapsed).put("heldSourceEntered",true).put("pendingAndFailedRendered",true).put("nativeReceiptSuccessClaimed",false))
        }finally {
            release.countDown()
            compose.mainClock.autoAdvance=true
            ProductTransportFixture.server.dispatcher=fallback
            compose.runOnIdle {native.removeListener(listener)}
        }
    }

    private fun assertSettled(model:ProductViewModel) {
        val rail=compose.onNodeWithTag("player-clock-progress")
        compose.waitUntil(5000){SemanticsProperties.Disabled !in rail.fetchSemanticsNode().config}
        rail.assert(!SemanticsMatcher.expectValue(SemanticsProperties.StateDescription,"Seeking"))
        compose.onNodeWithTag("playback-seek-shimmer",useUnmergedTree=true).assertDoesNotExist()
        val accepted=projectPlayerClock(model.playback.value,PlayerClockMode.Queue)
        assertEquals(checkNotNull(accepted.fraction),rail.fetchSemanticsNode().config[SemanticsProperties.ProgressBarRangeInfo].current,0f)
    }

    @Test fun logical1001NativeQueueKeepsWholeClockInverseAndPlannedFadeSongFallback() {
        val rows=(0 until 1001).map {row("logical-clock-$it",if(it==1000)2 else 1)}
        val (app,model)=start(rows,1000)
        val native=app.callbackPlayer
        compose.runOnIdle {assertEquals(rows.size,native.mediaItemCount);assertEquals(rows.size,model.playback.value.queue.size);assertFalse(native.playWhenReady)}
        compose.onNodeWithContentDescription("Whole queue clock").performClick()
        val total=rows.size*12000L
        compose.runOnIdle {assertEquals(total,projectPlayerClock(model.playback.value,PlayerClockMode.Queue).totalMs)}
        val target=750*12000L+3500
        compose.onNodeWithTag("player-clock-progress").performSemanticsAction(SemanticsActions.SetProgress){it(target.toFloat()/total)}
        compose.waitUntil(20000){compose.runOnIdle {native.currentMediaItem?.mediaId==rows[750].occurrence&&kotlin.math.abs(native.currentPosition-3500)<=250&&!model.playback.value.preparing}}
        assertSettled(model)
        assertEquals(emptyList<String>(),toasts.settled())
        val known=places()
        screenshot("clock-native-logical1001");observation("clock-native-logical1001",app,model,JSONObject().put("nativeCursorReceiptSettled",true))
        val preferences=app.graph.crossfadePreferences
        try {
            compose.runOnIdle {assertTrue(preferences.setSeconds(requireNotNull(preferences.capture()),3){true})}
            compose.waitUntil(5000){model.playback.value.clockAuthority?.spans==null}
            compose.onNodeWithTag("player-clock-time").assertTextEquals("— / —")
            samePlaces("An unknown time is a dash, not another line",known,places())
            compose.onNodeWithContentDescription("Current song clock").performClick()
            compose.onNodeWithTag("player-clock-time").assertTextEquals("0:03 / 0:12")
            compose.runOnIdle {assertFalse(native.playWhenReady);assertFalse(native.isPlaying);assertEquals(rows[750].occurrence,native.currentMediaItem!!.mediaId)}
            screenshot("clock-native-planned-fade-song");observation("clock-native-planned-fade-song",app,model)
        }finally {compose.runOnIdle {assertTrue(preferences.setSeconds(requireNotNull(preferences.capture()),0){true})}}
    }
}
