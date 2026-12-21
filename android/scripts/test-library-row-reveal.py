#!/usr/bin/env python3
"""Run the Library binding and its lifecycle collectors in host Compose.
Row registration and the controller are facades, not device or Media3 acceptance.
"""
from pathlib import Path
import argparse
p=argparse.ArgumentParser();p.add_argument('--generate',type=Path,required=True);p.add_argument('--source-root',type=Path);a=p.parse_args()
r=a.source_root or Path(__file__).resolve().parents[1]
s=(r/'app/src/main/kotlin/com/soundq/android/product/ProductApp.kt').read_text()
start=s.index('                            val mutation=library.mutations[track.id]')
end=s.index('\n                        }',start)
binding=s[start:end].replace('com.soundq.android.product.artwork.PhoneArtwork(', 'PhoneArtworkBoundary(')
observations='\n'.join(line for line in s.splitlines() if ' by model.library.collectAsStateWithLifecycle()' in line
                       or ' by model.graph.library.likeRevision.collectAsStateWithLifecycle()' in line
                       or ' by model.graph.session.credentialSaveRevision.collectAsStateWithLifecycle()' in line)
vm=(r/'app/src/main/kotlin/com/soundq/android/product/ProductViewModel.kt').read_text()
def block(text,needle):
 start=text.index(needle);opening=text.index('{',start);depth=1;end=opening+1
 while depth:
  if text[end]=='{':depth+=1
  elif text[end]=='}':depth-=1
  end+=1
 return text[start:end]
effects=''
if '    fun likeLibrary(' in vm:
 effects=block(vm,'    fun likeLibrary(')+'\n'+block(vm,'    fun enqueueLibrary(')
 if '    fun quickQueueLibrary(' in vm:
  begin=vm.index('    fun quickQueueLibrary(');end=vm.index('    fun quickQueuePlaylist(',begin);effects+='\n'+vm[begin:end]
# Keep Compose observation, remember slots and disposal live across row replacement.
pre='''package com.soundq.android.rowmetadatafixture
import androidx.compose.runtime.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.*
import com.soundq.android.data.deviceaudio.DeviceAudio
import com.soundq.android.data.originalimport.OriginalAssociation
import com.soundq.android.data.playlists.*
import com.soundq.android.product.LibraryRowLifetime
import com.soundq.android.product.LibrarySource
import com.soundq.android.product.RowIdentity
import com.soundq.android.product.LibraryMetadataField
import com.soundq.android.product.libraryRowMetadata
import com.soundq.designsystem.*
import kotlinx.coroutines.*
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit.SECONDS
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
class Playback(val queue:List<Entry> = emptyList(),val selectedOccurrence:String?=null)
class Entry(val occurrenceId:String,val trackId:Long)
class Graph(val library:LibraryRepository) {
 internal val originalImports=OriginalImportBoundary()
 internal val phoneAudio=PhoneAudioBoundary()
 val swipeQueuePreferences=com.soundq.android.data.preferences.SwipeQueuePreferences(java.io.File(System.getProperty("java.io.tmpdir"),"unused-row-fixture"))
 val libraryArtwork=Unit
 val session get()=library.session
 fun rememberTracks(tracks:List<Track>){}
}
internal class OriginalImportBoundary {fun canPlay(scope:AccountScope,binding:OriginalAssociation):Boolean=error("Verified originals outside this ordinary-row fixture")}
internal class PhoneAudioBoundary {fun reference(row:DeviceAudio):com.soundq.android.playback.PlaybackRef.Device=error("Phone reference outside this ordinary-row fixture")}
private fun PhoneArtworkBoundary(graph:Graph,ref:com.soundq.android.playback.PlaybackRef.Device,size:Dp,current:()->Boolean):Unit=error("Phone artwork outside this ordinary-row fixture")
class Controller {
 var queued=0;fun enqueue(track:Track,next:Boolean){queued++}
 internal fun enqueueOriginal(binding:OriginalAssociation,next:Boolean,current:()->Boolean):Unit=error("Verified originals outside this ordinary-row fixture")
 internal fun playOriginal(binding:OriginalAssociation,current:()->Boolean):Unit=error("Verified originals outside this ordinary-row fixture")
}
class Model(val graph:Graph) {
 val library=graph.library.state
 val played=mutableListOf<TrackId>()
 val plays get()=played.size
 val controller=Controller()
 val viewModelScope=CoroutineScope(SupervisorJob()+Dispatchers.Unconfined)
 fun play(index:Int,rows:List<Track>){played+=rows[index].id}
 fun playLibraryCollection(expected:LibraryState,selected:TrackId?=null,current:()->Boolean){error("Collection path is outside this ordinary-row fixture")}
EFFECTS
}
// This callback fixture has no Compose list or viewport. Forward only the slot.
private class FixtureMixedRow(val stable:Long)
private fun SoundQThumbnailItem(state:Unit,key:Any,content:()->Unit)=content()
class Driver {
 var title="";var enabled=false
 var activate:()->Unit={};var like:()->Unit={};var queue:()->Unit={}
 var state:RowRevealState?=null
 fun swipeLeft(){state?.let {it.begin(0f);it.follow(-112f,112f);it.end(112f,0.5f,0f,0.3f);it.complete(it.revision,112f)}}
 fun quickSwipe(){state?.let {it.begin(0f);it.follow(-170f,184f);if(it.end(112f,0.5f,0f,0.3f))quick();it.complete(it.revision,112f)}}
 var quick:()->Unit={}
 var artwork:(()->Unit)?=null
 internal var metadata:List<LibraryMetadataField> = emptyList()
}
internal fun LibraryMetadataContent(fields:List<LibraryMetadataField>){driver.metadata=fields}
fun SoundQMediaRow(title:String,artist:String,current:Boolean,onActivate:()->Unit,onMore:()->Unit,supporting:String?=null){driver.activate=onActivate}
fun SoundQRevealMediaRow(title:String,subtitle:String,current:Boolean,state:RowRevealState,enabled:Boolean,liked:Boolean?,likeEnabled:Boolean,onLike:()->Unit,onQueue:()->Unit,onActivate:()->Unit,onMore:()->Unit,supporting:String?=null,onQuickQueue:()->Unit=onQueue,artwork:(()->Unit)?=null,metadata:(()->Unit)?=null,activationEnabled:Boolean=enabled) {
 driver.title=title;driver.enabled=activationEnabled;driver.artwork=artwork
 metadata?.invoke()
 driver.state=state
 driver.quick=onQuickQueue
 driver.activate={if(activationEnabled&&state.frontTap())onActivate()}
 val ticket=state.revision
 driver.like={if(enabled&&likeEnabled&&state.admit(ticket))onLike()}
 driver.queue={if(enabled&&state.admit(ticket))onQueue()}
}
private lateinit var driver:Driver
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],application=android.app.Application::class)
class LibraryRowBindingExtractedTest {
 @get:Rule val compose=createComposeRule()
 private fun mount(model:Model) {
  driver=Driver()
  compose.setContent {
OBSERVATIONS
  val keyNotation=com.soundq.android.data.preferences.KeyNotationState(ready=true)
  val track=library.rows.singleOrNull() ?: return@setContent;val index=0;val playback=Playback()
  val libraryScroll=Unit;val mixedRow=FixtureMixedRow(track.id.value)
  val original:OriginalAssociation?=null;val originalPhone:DeviceAudio?=null;val librarySource=LibrarySource.All
  val libraryActions:LibraryPlaylistActions?=null
  val rowLifetime=remember(library.query,library.loading,library.error){LibraryRowLifetime {true}};val revealOwner=remember {RowRevealOwner()}
  var trackCapture:LibraryTrackCapture?=null;var trackPlaylistActions:LibraryPlaylistActions?=null
  var selected:Track?=null;var panel:String?=null
  val collectionCurrent={true}
BINDING
  }
  compose.waitForIdle()
 }
 @Test fun libraryRowRefinedDuringLikeReadbackReactivatesWithoutAnotherPageOrTap()=refinedLike(false)
 @Test fun libraryRowLikeSettlingDuringCredentialSaveWaitsForSameScopeAccess()=refinedLike(true)
 private fun refinedLike(rotate:Boolean) {
  val saving=CountDownLatch(1);val saved=CountDownLatch(1)
  val session=AccountSession(ApiEndpoint.parse("https://fixture.test/api/v1"),object:SessionStore by MemoryStore() {
   override fun save(endpoint:ApiEndpoint,tokens:SecretTokens) {
    if(tokens.access=="rotated"){saving.countDown();check(saved.await(10,SECONDS))}
   }
  })
  session.accept(session.beginIntent(),SecretTokens("a","r","fixture"))
  val scope=checkNotNull(session.capture())
  val a=Track(TrackId(1),"A",liked=false);val b=Track(TrackId(2),"B",liked=false)
  val entered=CountDownLatch(1);val release=CountDownLatch(1)
  var writes=0;val reads=mutableListOf<String>()
  val repository=LibraryRepository(session,{_,q,offset->
   reads+=q.text
   val row=when {
    q.text=="B"->b
    writes==0->a
    else->{entered.countDown();check(release.await(10,SECONDS));a.copy(liked=true)}
   }
   LibraryPage(listOf(row),1,20,offset)
  },{_,id,liked->assertEquals(a.id,id);assertTrue(liked);writes++})
  repository.refine(LibraryQuery())
  val model=Model(Graph(repository));mount(model)
  assertTrue(driver.enabled);val stale=driver.activate
  try {
   assertTrue(model.likeLibrary(checkNotNull(repository.captureTrack(a))){true})
   assertTrue(entered.await(5,SECONDS))
   val like=model.viewModelScope.coroutineContext.job.children.single()
   repository.refine(LibraryQuery(text="B"));compose.waitForIdle()
   val shown=repository.state.value
   assertSame(b,shown.rows.single());assertEquals("B",driver.title)
   assertNull(repository.capturePlayback(shown.rows,0));assertFalse(driver.enabled)
   val blocked=driver.activate
   blocked();assertEquals(0,model.plays)
   val refresh=if(rotate)model.viewModelScope.async(Dispatchers.IO) {
    session.refresh(scope){SecretTokens("rotated","refresh","fixture")}
   }.also {assertTrue(saving.await(5,SECONDS))} else null
   release.countDown()
   runBlocking {withTimeout(5000){like.join()}}
   if(refresh!=null) {
    compose.waitForIdle()
    assertFalse(session.remoteCurrent(scope));assertFalse(driver.enabled)
    saved.countDown();assertTrue(runBlocking {withTimeout(5000){refresh.await()}})
    assertTrue(session.remoteCurrent(scope))
   }
   assertNotNull("Repository guard reopened",repository.capturePlayback(shown.rows,0))
   compose.waitForIdle()
   assertEquals("B",driver.title);assertTrue("Rendered activation stayed disabled after Like settlement",driver.enabled)
   stale();blocked();assertEquals(0,model.plays)
   driver.activate();assertEquals(listOf(b.id),model.played)
   assertEquals(listOf("","","B"),reads);assertEquals(1,writes)
  } finally {release.countDown();saved.countDown();model.viewModelScope.cancel()}
 }
 @Test fun libraryRowHeldTapCannotBorrowFreshAdmissionAfterAnAbandonedLike() {
  val session=AccountSession(ApiEndpoint.parse("https://fixture.test/api/v1"),MemoryStore())
  session.accept(session.beginIntent(),SecretTokens("a","r","fixture"))
  val row=Track(TrackId(1),"A",liked=false)
  val repository=LibraryRepository(session,{_,_,_->LibraryPage(listOf(row),1,20,0)},{_,_,_->error("No write expected")})
  repository.refine(LibraryQuery())
  val model=Model(Graph(repository));mount(model)
  val old=driver.activate;assertTrue(driver.enabled)
  val offer=checkNotNull(repository.offerLike(checkNotNull(session.capture()),row.id))
  val receipt=checkNotNull(repository.claimLike(offer))
  old();assertEquals(0,model.plays)
  repository.abandonLike(receipt);compose.waitForIdle()
  assertTrue(driver.enabled)
  old();assertEquals("A retired tap borrowed fresh admission",0,model.plays)
  driver.activate();assertEquals(listOf(row.id),model.played)
  session.retire();driver.activate();assertEquals(1,model.plays)
 }
 @Test fun openFrontTapClosesInsteadOfPlayingThroughActualLibraryBinding() {
  val session=AccountSession(ApiEndpoint.parse("https://fixture.test/api/v1"),MemoryStore())
  session.accept(session.beginIntent(),SecretTokens("a","r","fixture"))
  val repository=LibraryRepository(session,{_,_,_->LibraryPage(listOf(Track(TrackId(1),"Fixture",durationMs=222000,liked=false)),1,20,0,analysis=mapOf(TrackId(1) to LibraryAnalysisFacts("analyzed",128.0,"A minor","8A")))},{_,_,_->})
  repository.refine(LibraryQuery())
  val model=Model(Graph(repository));mount(model)
  assertNotNull("Actual Library binding must provide the existing artwork slot",driver.artwork)
  assertEquals("Actual Library binding must render accepted page metadata",listOf("3:42","128 BPM","8A"),driver.metadata.map {it.display})
  driver.quickSwipe()
  assertEquals("Full threshold must consume the real Library queue callback",1,model.controller.queued)
  assertEquals(0,model.plays)
  driver.swipeLeft();driver.activate()
  assertEquals("An open Library front must close, not play",0,model.plays)
 }
}
'''
a.generate.mkdir(parents=True,exist_ok=True)
(a.generate/'LibraryRowBindingExtractedTest.kt').write_text(pre.replace('OBSERVATIONS',observations).replace('BINDING',binding).replace('EFFECTS',effects))
if effects:
 (a.generate/'LibraryRowEffectsExtractedTest.kt').write_text('''package com.soundq.android.rowmetadatafixture
import com.soundq.android.data.*
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
class LibraryRowEffectsExtractedTest {
 private class Harness {
  val session=AccountSession(ApiEndpoint.parse("https://fixture.test/api/v1"),MemoryStore())
  var liked=false;var writes=0;var observedBeforeWrite:Boolean?=null
  val row=Track(TrackId(1),"Fixture",liked=false)
  val repository:LibraryRepository=LibraryRepository(session,{_,_,_->LibraryPage(listOf(if(liked)row.copy(liked=true)else row),1,20,0)},{_,_,value->observedBeforeWrite=repository.state.value.rows.single().liked;writes++;liked=value})
  val model=Model(Graph(repository))
  init {session.accept(session.beginIntent(),SecretTokens("a","r","A"));repository.refine(LibraryQuery())}
 }
 @Test fun queueUsesOriginalAcknowledgedAccountBeforeOldRowsCollectorClears() {
  val h=Harness();val captured=h.repository.captureTrack(h.row)!!
  assertTrue(h.model.enqueueLibrary(captured,{true}));assertEquals(1,h.model.controller.queued)
  h.session.accept(h.session.beginIntent(),SecretTokens("b","r","B"))
  assertFalse(h.model.enqueueLibrary(captured,{true}));assertFalse(h.model.likeLibrary(captured,{true}))
  assertEquals(1,h.model.controller.queued);assertEquals(0,h.writes)
 }
 @Test fun queryAndRouteRetirementNeverReviveSameObjectCapture() {
  val h=Harness();val captured=h.repository.captureTrack(h.row)!!
  h.repository.refine(LibraryQuery(text="new"));h.repository.refine(LibraryQuery())
  assertFalse(h.model.enqueueLibrary(captured,{true}));assertFalse(h.model.likeLibrary(captured,{true}))
  val fresh=h.repository.captureTrack(h.row)!!
  assertFalse(h.model.enqueueLibrary(fresh,{false}));assertFalse(h.model.likeLibrary(fresh,{false}))
  assertEquals(0,h.model.controller.queued);assertEquals(0,h.writes)
 }
 @Test fun explicitLikeClaimsBeforeIoThenAcknowledgesWithoutOptimisticHeart()=runBlocking {
  val h=Harness();val capture=h.repository.captureTrack(h.row)!!
  assertTrue(h.model.likeLibrary(capture,{true}))
  withTimeout(5000){while(h.model.viewModelScope.coroutineContext[Job]!!.children.any {it.isActive})delay(5)}
  assertEquals(1,h.writes);assertEquals(false,h.observedBeforeWrite)
  assertEquals(true,h.repository.state.value.rows.single().liked)
  assertEquals(MutationOutcome.Confirmed,h.repository.state.value.mutations[h.row.id])
 }
    @Test fun neverEnteredCancelledScopeAbandonsOnlyItsOwnClaim()=runBlocking {
  val h=Harness();val capture=h.repository.captureTrack(h.row)!!
  h.model.viewModelScope.cancel();assertTrue(h.model.likeLibrary(capture,{true}))
  withTimeout(5000){while(h.repository.offerLike(capture.scope,capture.track.id)==null)delay(5)}
  assertEquals(0,h.writes);assertNotNull(h.repository.offerLike(capture.scope,capture.track.id))
 }
}
''')
