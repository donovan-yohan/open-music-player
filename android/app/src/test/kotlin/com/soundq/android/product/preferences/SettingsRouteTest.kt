package com.soundq.android.product.preferences

import android.content.ComponentName
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.viewModelScope
import com.soundq.android.AppGraph
import com.soundq.android.SoundQApplication
import com.soundq.android.data.*
import com.soundq.android.data.device.PhoneAudioState
import com.soundq.android.data.device.PhoneScanObservation
import com.soundq.android.data.deviceaudio.DeviceListeningSnapshot
import com.soundq.android.data.preferences.*
import com.soundq.android.playback.SoundQLibraryService
import com.soundq.android.product.ProductApp
import com.soundq.android.product.ProductViewModel
import kotlinx.coroutines.cancel
import kotlinx.coroutines.job
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.RecordedRequest
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

class SettingsRouteTest {
    private val root=listOf(SettingsRoute.Root)

    @Test fun backPopsExactlyOneRouteAndEmptyMeansClosed() {
        val stack=root.push(SettingsRoute.Storage).push(SettingsRoute.StorageDetails)
        assertEquals(listOf(SettingsRoute.Root,SettingsRoute.Storage),stack.pop())
        assertEquals(root,stack.pop().pop())
        assertTrue(stack.pop().pop().pop().isEmpty())
    }

    @Test fun saveableNamesRoundTripAndUnknownNamesAreDropped() {
        val stack=root.push(SettingsRoute.MusicTools)
        assertEquals(stack,SettingsRoute.decode(stack.encode()))
        assertEquals(root,SettingsRoute.decode(listOf("Root","RetiredPanel")))
    }

    @Test fun accountEntryOpensTheFormOnlyWhenNoSessionExists() {
        assertEquals(listOf(SettingsRoute.Account,SettingsRoute.SignIn),accountEntry(AuthState.SignedOut()))
        assertEquals(listOf(SettingsRoute.Account),accountEntry(AuthState.SignedIn("account")))
        assertEquals(listOf(SettingsRoute.Account),accountEntry(AuthState.DeviceOnly("account")))
    }

    @Test fun authFormRoutesRetireOnceASessionExists() {
        val form=root.push(SettingsRoute.Account).push(SettingsRoute.SignIn)
        assertEquals(root.push(SettingsRoute.Account),form.settled(AuthState.SignedIn("account")))
        assertEquals(form,form.settled(AuthState.SignedOut()))
        val create=root.push(SettingsRoute.Account).push(SettingsRoute.CreateAccount)
        assertEquals(root.push(SettingsRoute.Account),create.settled(AuthState.DeviceOnly("account")))
    }

    @Test fun accountStatusUsesLiteralStateLabels() {
        assertEquals("Signed in",accountStatus(AuthState.SignedIn("account")))
        assertEquals("Signed out",accountStatus(AuthState.SignedOut()))
        assertEquals("Offline",accountStatus(AuthState.DeviceOnly("account")))
    }

    @Test fun crossfadeChoicesCoverTheSameZeroToTwelveRangeAsTheOldControls() {
        assertEquals((0..12).toList(),crossfadeChoices)
        assertEquals("Off",crossfadeLabel(0))
        assertEquals("1 second",crossfadeLabel(1))
        assertEquals("12 seconds",crossfadeLabel(12))
    }

    @Test fun summariesShowAcceptedStateOrAPlaceholderNeverADefault() {
        assertEquals("Loading…",summary(false,endOfQueueLabel(EndOfQueue.Off)))
        assertEquals("Shuffle library",summary(true,endOfQueueLabel(EndOfQueue.ShuffleLibrary)))
        assertEquals(listOf("Off","Shuffle library","Similar-track radio","Discovery radio","Song recommendations"),EndOfQueue.entries.map(::endOfQueueLabel))
        assertEquals("Similar-track radio",summary(true,endOfQueueLabel(EndOfQueue.SimilarTrackRadio)))
        assertEquals("Discovery radio",summary(true,endOfQueueLabel(EndOfQueue.DiscoveryRadio)))
        assertEquals("Play next",swipeQueueLabel(SwipeQueue.PlayNext))
        assertEquals("Add to queue",swipeQueueLabel(SwipeQueue.AddToQueue))
        assertEquals("Camelot",keyNotationLabel(KeyNotation.Camelot))
        assertEquals("Musical key",keyNotationLabel(KeyNotation.Musical))
        assertEquals(listOf("System","Light","Dark"),Appearance.entries.map(::appearanceLabel))
    }

    @Test fun localAudioSummaryReflectsOwnerStateWithoutReportingUnknownAsZero() {
        val empty=DeviceListeningSnapshot(1,emptyList(),emptyList(),emptyList())
        val finished=PhoneScanObservation(indexed=true,complete=true,storage=true)
        assertEquals("Loading…",localAudioSummary(PhoneAudioState()))
        assertEquals("Access off",localAudioSummary(PhoneAudioState(ready=true,snapshot=empty,permission=false,scan=finished)))
        assertEquals("Scanning…",localAudioSummary(PhoneAudioState(ready=true,snapshot=empty,refreshing=true,permission=true)))
        // An empty catalog before any finished scan is unknown, not "No audio found".
        assertNull(localAudioSummary(PhoneAudioState(ready=true,snapshot=empty,permission=true)))
        assertEquals("No audio found",localAudioSummary(PhoneAudioState(ready=true,snapshot=empty,permission=true,scan=finished)))
        assertNull("A failed scan is not zero songs",localAudioSummary(PhoneAudioState(ready=true,snapshot=empty,permission=true,scan=PhoneScanObservation(false,true,true))))
    }

    @Test fun localAudioStatusIsThePlainAccessScanResultSet() {
        val empty=DeviceListeningSnapshot(1,emptyList(),emptyList(),emptyList())
        assertNull(localAudioStatus(PhoneAudioState()))
        assertNull(localAudioStatus(PhoneAudioState(message="Storage could not be opened")))
        val unpublished=PhoneAudioState(permission=true,message="Storage is unavailable")
        assertEquals(LocalAudioStatus.Failed,localAudioStatus(unpublished))
        assertNull("An unpublished catalog does not have a song count",localAudioSummary(unpublished))
        assertEquals(LocalAudioStatus.Scanning,localAudioStatus(unpublished.copy(refreshing=true,message=null)))
        assertEquals(LocalAudioStatus.Failed,localAudioStatus(unpublished.copy(message=null)))
        assertEquals(LocalAudioStatus.Off,localAudioStatus(PhoneAudioState(ready=true,snapshot=empty,permission=false)))
        assertEquals(LocalAudioStatus.Scanning,localAudioStatus(PhoneAudioState(ready=true,snapshot=empty,refreshing=true,permission=true)))
        assertEquals(LocalAudioStatus.Failed,localAudioStatus(PhoneAudioState(ready=true,snapshot=empty,permission=true,scan=PhoneScanObservation(false,true,true))))
        assertEquals(LocalAudioStatus.Empty,localAudioStatus(PhoneAudioState(ready=true,snapshot=empty,permission=true,scan=PhoneScanObservation(true,true,true))))
        assertEquals(0,localAudioSongs(PhoneAudioState(ready=true,snapshot=empty,permission=true)))
    }

    @Test fun musicToolsKeepTheOldAccountHubOrder() {
        assertEquals(listOf("Catalog","Mixes","Connected devices","Jam","Imports","Server import jobs and research"),MusicTool.entries.map {it.label})
    }

    /** Every control from the old Account hub and Settings sheet has a mapped destination (INVENTORY.md). */
    @Test fun everyInventoryItemHasADestination() {
        val routes=SettingsRoute.entries.map {it.title}.toSet()
        for(page in listOf("Account","Sign in","Create account","Local audio","Storage","Storage details","Theme","End of queue","Swipe to queue","Crossfade","Key notation","Music tools","About","Open-source notices"))
            assertTrue("Missing route $page",page in routes)
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[34],application=SettingsLogoutCleanupTest.TestApp::class,qualifiers="w412dp-h915dp")
class SettingsLogoutCleanupTest {
    class TestApp:SoundQApplication() { override fun onCreate() = Unit }
    @get:Rule val compose=createAndroidComposeRule<ComponentActivity>()
    private val failure get()=compose.onNodeWithText("Couldn’t clear some temporary audio")

    @Test fun discoveryRadioIsAnIndependentEndOfQueueChoice() = withSettings { model ->
        val graph = model.graph
        graph.listeningPreferences.load()
        val row = compose.onNode(hasText("End of queue") and hasClickAction())
        row.performScrollTo().assert(hasText("Shuffle library")).performClick()
        compose.onNode(hasText("Similar-track radio") and isSelectable()).assertIsNotSelected().assert(hasText("Library only"))
        compose.onNode(hasText("Song recommendations") and isSelectable()).performScrollTo().assertIsNotSelected()
            .assert(hasText("Library and available streams"))
        val discovery = compose.onNode(hasText("Discovery radio") and isSelectable())
        discovery.performScrollTo().assertIsNotSelected().assert(hasText("Available streams only")).performClick()
        compose.waitUntil(5000) { graph.listeningPreferences.state.value.mode == EndOfQueue.DiscoveryRadio }
        discovery.assertIsSelected()
        compose.onNodeWithContentDescription("Back").performClick()
        row.performScrollTo().assert(hasText("Discovery radio"))
        val saved = EndOfQueuePreferences(graph.directory.resolve("end-of-queue.v1.json"))
        saved.load()
        assertEquals(EndOfQueue.DiscoveryRadio, saved.state.value.mode)
    }

    @Test fun requestedFailureIsDismissibleOnTheSignedOutSettingsPage() = withSettings {model ->
        val file=seed(model);file.writeText("oops")
        val cache=model.graph.temporaryAudio
        cache.begin(model.graph.session.capture()!!,TrackId(8),4)!!.use {
            failure.assertDoesNotExist()
            confirmLogout(model,clear=true)
            assertEquals(0,cache.status().writingFiles)
            assertEquals("oops",file.readText())
            failure.assertIsDisplayed()
            compose.onNodeWithText("Dismiss").performClick()
            failure.assertDoesNotExist()
        }
    }

    @Test fun optingOutAndDeferringAnIntactLeaseDoNotReportFailure() = withSettings {model ->
        val file=seed(model)
        confirmLogout(model,clear=false)
        assertTrue(file.exists());failure.assertDoesNotExist()
        val session=model.graph.session
        assertTrue(session.accept(session.beginIntent(),SecretTokens("a2","r2","A")))
        val cache=model.graph.temporaryAudio
        cache.acquire(session.capture()!!,TrackId(7))!!.use {
            confirmLogout(model,clear=true)
            assertTrue(file.exists());assertEquals(1,cache.status().deferredFiles)
            failure.assertDoesNotExist()
        }
        assertFalse(file.exists())
    }

    @Test fun undismissedFailureRetiresOnAccountChangeAndDoesNotReplay() = withSettings {model ->
        seed(model).writeText("oops")
        confirmLogout(model,clear=true)
        failure.assertIsDisplayed()
        val session=model.graph.session
        assertTrue(session.accept(session.beginIntent(),SecretTokens("b","br","B")))
        compose.onNode(hasText("Account") and hasText("Signed in")).assertIsDisplayed()
        failure.assertDoesNotExist()
        confirmLogout(model,clear=false)
        failure.assertDoesNotExist()
    }

    @Test fun heldCleanupCannotWarnAReplacementOrItsLaterSignedOutSession() = withSettings {model ->
        seed(model).writeText("oops")
        val cache=model.graph.temporaryAudio
        val session=model.graph.session
        cache.begin(session.capture()!!,TrackId(8),4)!!.use {
            settle(model) {
                compose.runOnIdle {
                    // Capture is reentrant; the IO clear cannot start until this turn releases the cache.
                    synchronized(cache) {
                        model.logout(clearTemporary=true)
                        assertTrue(model.auth.value is AuthState.SignedOut)
                        assertEquals(1,cache.status().writingFiles)
                        assertTrue(session.accept(session.beginIntent(),SecretTokens("b","br","B")))
                    }
                }
            }
            assertEquals(0,cache.status().writingFiles)
            assertEquals("B",session.capture()!!.accountId)
            failure.assertDoesNotExist()
            confirmLogout(model,clear=false)
            failure.assertDoesNotExist()
        }
    }

    private fun seed(model:ProductViewModel):java.io.File {
        val graph=model.graph
        val stage=graph.temporaryAudio.begin(graph.session.capture()!!,TrackId(7),4)!!
        stage.append(byteArrayOf(1,2,3,4),0,4);assertTrue(stage.finish())
        return graph.directory.resolve("temporary-audio").listFiles()!!.single {it.extension=="audio"}
    }

    private fun confirmLogout(model:ProductViewModel,clear:Boolean) {
        compose.onNode(hasText("Account") and hasText("Signed in")).performClick()
        compose.onNodeWithText("Sign out").performClick()
        val dialog=hasAnyAncestor(isDialog())
        val checkbox=compose.onNode(isToggleable() and dialog).assertIsOff()
        if(clear)checkbox.performClick().assertIsOn()
        settle(model) {compose.onNode(hasText("Sign out") and dialog).performClick()}
        assertTrue(model.auth.value is AuthState.SignedOut);assertNull(model.graph.session.capture())
        compose.onNode(hasText("Account") and hasText("Signed out")).assertIsDisplayed()
    }

    private fun settle(model:ProductViewModel,action:()->Unit) {
        val parent=model.viewModelScope.coroutineContext.job
        val previous=parent.children.toSet()
        action()
        compose.waitUntil(5_000) {
            // IO completion can post the ViewModel continuation back to Android Main.
            shadowOf(Looper.getMainLooper()).idle()
            parent.children.none {it !in previous}
        }
        compose.waitForIdle()
    }

    private fun withSettings(test:(ProductViewModel)->Unit) = HttpsFixture().use {peer ->
        val app=RuntimeEnvironment.getApplication() as TestApp
        shadowOf(app).declareComponentUnbindable(ComponentName(app,SoundQLibraryService::class.java))
        peer.server.dispatcher=object:Dispatcher() {
            override fun dispatch(request:RecordedRequest)=when(request.url.encodedPath) {
                "/api/v1/library"->MockResponse.Builder().body("""{"tracks":[],"total":0,"limit":${request.url.queryParameter("limit")},"offset":0}""").build()
                "/api/v1/auth/logout"->MockResponse.Builder().code(204).build()
                else->MockResponse.Builder().code(404).build()
            }
        }
        AppGraph(app,peer.endpoint,peer.client,MemoryStore()).use {graph ->
            app.graph=graph
            assertTrue(graph.session.accept(graph.session.beginIntent(),SecretTokens("a","r","A")))
            val model=compose.runOnIdle {ProductViewModel(app)}
            val mounted=mutableStateOf(true)
            try {
                compose.setContent {if(mounted.value)ProductApp(model)}
                compose.onNodeWithContentDescription("Settings").performClick()
                test(model)
            } finally {
                compose.runOnIdle {mounted.value=false};compose.waitForIdle();model.viewModelScope.cancel()
            }
        }
    }
}
