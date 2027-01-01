#!/usr/bin/env python3
"""Generate JVM tests from the actual service listener, command, resolver and radio adapter.

Usage: python3 extract-radio-tail-host.py --out "$scratch"
Compile "$scratch/RadioTailExtractedTest.kt" and RadioTailDriverTest.kt with kotlinc,
coroutines and JUnit 4. The native staging boundary is a spy, not a renderer.
"""
import argparse
import subprocess
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--out', type=Path, required=True)
args = parser.parse_args()
android = next(p for p in Path(__file__).resolve().parents if (p / 'scripts/test-library-continuation.py').is_file())
playback = android / 'app/src/main/kotlin/com/soundq/android/playback'
service = (playback / 'SoundQLibraryService.kt').read_text()
subprocess.run(['python3', str(android / 'scripts/test-library-continuation.py'), '--generate', str(args.out / 'legacy')], check=True)
legacy = (args.out / 'legacy/LibraryContinuationExtractedTest.kt').read_text()
prelude = legacy[legacy.index('private class Bundle'):legacy.index('/** Literal Flutter selector')]


def facade(before, after):
    global prelude
    assert prelude.count(before) == 1, before
    prelude = prelude.replace(before, after)


# Extend only fixture declarations; the original service callback bodies remain intact.
facade('val autoArtwork=ArtworkNames()', 'val radios=ContextRadios(api);val autoArtwork=ArtworkNames()')
facade('interface Listener {', 'interface Listener {fun onPlayWhenReadyChanged(playWhenReady:Boolean,reason:Int){};')
facade('const val STATE_READY=3;', 'const val STATE_BUFFERING=2;const val STATE_READY=3;')
facade('var currentPosition=0L;', 'var clockReads=0; var currentPosition=0L\n get(){clockReads++;return field};')
facade('private class MediaGrant(val scope:AccountScope,val id:TrackId,val localOnly:Boolean)',
       'private class MediaGrant(val scope:AccountScope,val track:TrackId,val localOnly:Boolean) {val device:Any?=null;val originalOnly=false}')
facade('private open class NativeCallbackPlayer:Player() {fun takeClockAppendPublication():Any?=null;open fun retainsNaturalSourceGrant(uri:String, grant:MediaGrant)=false}', '')
facade('private class Transport {', 'private class Transport {val resolving=false;')
facade('val player=Player();val transport=Transport()', 'val player=NativeCallbackPlayer();val transport=Transport()')
facade('fun retireArrangement():Unit=error("Arrangement retirement outside continuation fixture")', 'fun retireArrangement(){}')
# Type name only: the Android/native boundary here is the spy declared below.
assert prelude.count('com.soundq.android.playback.nativeengine.NativeCallbackPlayer') == 2
prelude = prelude.replace('com.soundq.android.playback.nativeengine.NativeCallbackPlayer', 'NativeCallbackPlayer')

start = service.index('    private fun bindRecommendationTail(')
end = service.index('    private fun own(', start)
radio_adapter = service[service.index('    private fun radioRecommendations()'):end]
port = service[service.index('    private interface RadioRecommendations'):service.index('    private fun radioRecommendations()')]
extra_service = '''
    private var radio: RadioTailDriver<AccountScope, NativeCallbackPlayer.NaturalSuccessorOwner, RadioRecommendation>? = null
    private val catalogListening:CatalogListening?=null
    fun previewQueueTransient() = false
    fun bindRadio(fetch: (AccountScope, RadioRequest, () -> Boolean) -> List<Track>) {
        bind()
        graph.api.radio = fetch
        player.removeStagedGrant = { item -> grants.remove(item.localConfiguration!!.uri.toString()) }
        player.grantAt = grants::get
        bindRecommendationTail(player, radioRecommendations())
    }
'''
prelude = prelude.rstrip()
assert prelude.endswith('}')
prelude = prelude[:-1] + port + radio_adapter + extra_service + '}'
helper = '\n'.join(line for line in (playback / 'ServiceLibraryContinuation.kt').read_text().splitlines()
                   if not line.startswith(('package ', 'import ', '@androidx.')))
helper = helper.replace('internal class ServiceLibraryContinuation', 'private class ServiceLibraryContinuation')
helper = helper.replace('ServiceTransportPlayer', 'Transport').replace('AppGraph', 'Graph')
radio = (playback.parent / 'data/ContextRadio.kt').read_text()
start = radio.index('internal class RadioReadBudget {')
helper += '\n' + radio[start:radio.index('\n}', start) + 2] + '\n'

imports = '''package com.soundq.android.playback
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import java.util.UUID
import java.util.concurrent.*
import java.util.concurrent.atomic.*
import org.junit.Test
import org.junit.Assert.*
'''
facades = '''
private data class TrackId(val value:Long)
private data class Track(val id:TrackId,val title:String="Track",val artist:String="",val album:String="",val durationMs:Long=90_000,val artwork:String?=null)
private class AccountScope(val accountId:String="one", val epoch:Long=1)
private enum class RemoteReadiness {Ready, Saving, Retired}
private class AccountSession {
    @Volatile var scope:AccountScope?=AccountScope()
    @Volatile var saving=false
    val endpoint=Endpoint()
    fun capture()=scope
    fun current(owner:AccountScope)=scope===owner
    fun remoteCurrent(owner:AccountScope)=current(owner) && !saving
    fun radioRealmReadiness(owner:AccountScope)=when {
        !current(owner) -> RemoteReadiness.Retired
        saving -> RemoteReadiness.Saving
        else -> RemoteReadiness.Ready
    }
    fun checkScope(owner:AccountScope)=check(current(owner))
    fun version()=1L
}
private interface CatalogListening {fun onEndModeChanged();fun contextTailEnabled():Boolean}
private class JamAdmissionPort(session:AccountSession) {
    var incarnation:String?=null
    fun replaceOwner()=UUID.randomUUID().toString().also {incarnation=it}
}
private class Endpoint {val identity="fixture"}
private class SafeFailure(reason:Reason):Exception(reason.name) {enum class Reason {Retired,AudioUnavailable}}
private object PlaybackRef {class Server(e:String,a:String,t:Long) {fun wire()="test"}}
private enum class EndOfQueue(val radioSources:String?=null) {Off,ShuffleLibrary,SimilarTrackRadio("library"),ContextRadio("all")}
private data class Mode(val mode:EndOfQueue=EndOfQueue.SimilarTrackRadio,val revision:Long=1,val ready:Boolean=true,val error:Boolean=false)
private class EndOfQueuePreferences {
    val state=MutableStateFlow(Mode())
    MODE_CHANGE_METHOD
}
private enum class SongRadioMode {Playlist,Mix}
private enum class RadioReason(val wire:String) {HarmonicTempo("harmonic_tempo"),SameArtist("same_artist")}
private class RadioRecommendation(val track:Track,val reason:RadioReason)
private class ContextRadios(private val api:SoundQApi) {
    private val pages = mutableMapOf<String,ContextRadio>()
    fun queue(scope:AccountScope, anchor:String, token:String?, seeds:List<TrackId>):ContextRadio? =
        pages.getOrPut(anchor) { ContextRadio(api,scope) }
}
private class ContextRadio(private val api:SoundQApi,val scope:AccountScope) {
    var withdrawStandby:(()->Unit)?=null
    class Page(val rows:List<RadioRecommendation> = emptyList()) {val sources="library"}
    val state=MutableStateFlow(Page())
    val revision=0L
    fun restrict(source:String) {check(source=="library")}
    fun continuation() = state.value
    fun acceptStandby(snapshot:Page, row:RadioRecommendation) {}
    fun load(snapshot:Page, excluded:Set<TrackId>, heard:List<TrackId>, budget:RadioReadBudget, valid:()->Boolean):Page? =
        if (!budget.claim()) Page() else Page(api.radioRecommendations(scope,heard,excluded.take(128),5,SongRadioMode.Playlist,valid))
}
private class SoundQApi {
    val shuffleReads=AtomicInteger()
    lateinit var radio: (AccountScope, RadioRequest, () -> Boolean) -> List<Track>
    fun radioRecommendations(scope:AccountScope, seedTrackIds:List<TrackId>, excludeTrackIds:List<TrackId>,
        limit:Int, mode:SongRadioMode, valid:()->Boolean): List<RadioRecommendation> {
        check(mode==SongRadioMode.Playlist)
        return radio(scope, RadioRequest(seedTrackIds.map {it.value}, excludeTrackIds.map {it.value}, limit), valid).map {track ->
            RadioRecommendation(track,if(track.id.value==500L)RadioReason.SameArtist else RadioReason.HarmonicTempo)
        }
    }
}
private class LibraryShuffleContinuationSource(val api:SoundQApi) {
    fun fetch(scope:AccountScope,excluded:Set<Long>,recent:List<Long>,limit:Int,deadline:Long,valid:()->Boolean):List<Track> {
        api.shuffleReads.incrementAndGet(); error("Radio must not fall back to shuffle")
    }
}
private class NativeCallbackPlayer: Player() {
    fun takeClockAppendPublication():Any?=null
    fun withdrawRecommendationFrame() {}
    data class NaturalSuccessorOwner(val occurrence:String,val topology:List<String>)
    data class AcceptedNaturalSuccessor(val outgoing:MediaItem,val incoming:MediaItem)
    var onNaturalSuccessorAccepted:((AcceptedNaturalSuccessor)->Unit)?=null
    var onNaturalGrantRetired:((String,MediaGrant)->Unit)?=null
    var grantAt:(String)->MediaGrant?={null}
    private var exactStagedPair=emptyMap<String,MediaGrant>()
    fun retainsNaturalSourceGrant(uri:String,grant:MediaGrant)=nativeStageLive && exactStagedPair[uri]===grant
    var removeStagedGrant:(MediaItem)->Unit={error("Unbound grant map")}
    var stagedOutgoing:MediaItem?=null
    var nativeStageLive=false
    var committed=false
    var onRevoke:()->Unit={}
    val duration=90_000L
    val queueShuffleEnabled=false
    var takeStage=true
    var stageCalls=0
    var stagedItem:MediaItem?=null
    var stageCurrent:(()->Boolean)?=null
    fun captureNaturalSuccessorOwner()=currentMediaItem?.takeIf {
        playbackState==STATE_READY && playWhenReady && isPlaying && !hasNextMediaItem() && repeatMode==REPEAT_MODE_OFF
    }?.let {NaturalSuccessorOwner(it.mediaId, items.map(MediaItem::mediaId))}
    fun stageNaturalSuccessor(capture:NaturalSuccessorOwner,item:MediaItem,unavailable:CompletableDeferred<Boolean>,current:()->Boolean):Boolean {
        unavailable.complete(false)
        check(capture==captureNaturalSuccessorOwner() && current())
        stageCalls++
        if (takeStage) {
            stagedOutgoing=currentMediaItem;stagedItem=item;stageCurrent=current;nativeStageLive=true
            exactStagedPair=listOf(stagedOutgoing!!,item).associate { row ->
                val uri=row.localConfiguration!!.uri.toString();uri to checkNotNull(grantAt(uri))
            }
        }
        return takeStage
    }
    fun revokeNaturalSuccessor():Boolean {
        if(!nativeStageLive)return false
        onRevoke()
        if(committed)return true
        nativeStageLive=false
        removeStagedGrant(stagedItem!!)
        return false
    }
    fun retirePerformanceTransport(){}
    fun revokePerformance(){}
    fun event(state:Int)=listeners.toList().forEach {it.onPlaybackStateChanged(state)}
    fun playlist()=listeners.toList().forEach {it.onTimelineChanged(Timeline(),TIMELINE_CHANGE_REASON_PLAYLIST_CHANGED)}
    fun publishStandby():AcceptedNaturalSuccessor {
        check(committed || stageCurrent!!())
        nativeStageLive=false
        val incoming=stagedItem!!
        items=items+incoming;currentMediaItemIndex=items.lastIndex
        currentPosition=0;playlist()
        listeners.toList().forEach {it.onMediaItemTransition(currentMediaItem,0)}
        return AcceptedNaturalSuccessor(stagedOutgoing!!,incoming)
    }
}
'''
cases = '''
class RadioTailExtractedTest {
    private class Harness(fetch: (RadioRequest, () -> Boolean) -> List<Track>) : AutoCloseable {
        private val main=Executors.newSingleThreadExecutor().asCoroutineDispatcher()
        private val owner=SupervisorJob()
        val graph=Graph(AccountSession(),SoundQApi(),EndOfQueuePreferences())
        val service=ExtractedService(graph,CoroutineScope(owner+main))
        val player=service.player
        val attempts=CopyOnWriteArrayList<RadioRequest>()
        private val observers: Set<Job>
        init {observers=runBlocking {onMain {
            val rows=(1L..140L).map {Track(TrackId(it))}
            graph.rememberTracks(rows)
            player.items=service.resolve(rows.map {MediaItem.Builder().setMediaId(it.id.value.toString()).build()})
            service.bindRadio { _, request, current -> attempts+=request; fetch(request,current) }
            player.currentMediaItemIndex=138
            player.prepare();player.play()
            owner.children.toSet()
        }}}
        suspend fun <T> onMain(action:suspend ()->T)=withContext(main){action()}
        suspend fun until(predicate:()->Boolean) { withTimeout(4_000) {while(!onMain(predicate))delay(10)} }
        suspend fun position(position:Long) {
            val before=onMain{player.currentPosition=position;player.clockReads}
            until{player.clockReads>before}
        }
        suspend fun tail() {
            position(1_000)
            onMain {player.seekTo(139,59_000)}
            position(60_000)
            position(61_000)
            assertEquals(0, attempts.size)
            position(70_000)
        }
        suspend fun drain() {
            val active=onMain {owner.children.filter {it !in observers}.toList()}
            withTimeout(4_000) {active.joinAll()}
        }
        override fun close() {runBlocking {owner.cancelAndJoin()}; main.close()}
    }

    @Test fun manualTailStillBindsTheSamePageAsQueue()=runBlocking {
        Harness({_,_->listOf(Track(TrackId(500)))}).use {h->
            val page=h.onMain {
                h.player.items.forEach {it.mediaMetadata.extras!!.putString("origin", "Manual")}
                val first=h.player.getMediaItemAt(0)
                h.graph.radios.queue(h.graph.session.capture()!!,first.mediaId,null,listOf(TrackId(140L)))!!
            }
            h.tail();h.until {h.player.stageCalls==1}
            h.onMain {
                assertNotEquals(h.player.currentMediaItem!!.mediaId,h.player.getMediaItemAt(0).mediaId)
                assertNotNull(page.withdrawStandby)
            }
        }
    }

    @Test fun stagesRankedEligibleResultWithoutPublishingAndNormalEofReleasesGrant()=runBlocking {
        Harness({_,_->listOf(Track(TrackId(138)),Track(TrackId(500)),Track(TrackId(501)))}).use {h->
            h.tail();h.until {h.player.stageCalls==1}
            h.onMain {
                assertEquals(listOf(140L,139L),h.attempts.single().seedTrackIds)
                assertFalse(138L in h.attempts.single().excludeTrackIds)
                assertEquals(500L,h.player.stagedItem!!.mediaMetadata.extras!!.getLong("trackId"))
                assertEquals("same_artist",h.player.stagedItem!!.mediaMetadata.extras!!.getString("radioReason"))
                assertEquals("Context",h.player.stagedItem!!.mediaMetadata.extras!!.getString("origin"))
                assertEquals(140,h.player.mediaItemCount)
                assertFalse(h.player.hasNextMediaItem())
                val uri=h.player.stagedItem!!.localConfiguration!!.uri.toString()
                assertTrue(h.service.grants.containsKey(uri))
                h.player.listeners.forEach {it.onTimelineChanged(Timeline(),0)} // source-only publication/prune
                h.player.event(Player.STATE_ENDED) // stale listener argument, canonical READY
                assertTrue(h.service.grants.containsKey(uri))
                assertTrue(h.player.stageCurrent!!())
                h.player.naturalEnd()
                assertFalse(h.service.grants.containsKey(uri))
                assertFalse(h.player.stageCurrent!!())
            }
            h.drain()
            assertEquals(0,h.graph.api.shuffleReads.get())
            assertEquals(1,h.player.plays)
            assertEquals(140,h.player.mediaItemCount)
        }
    }

    @Test fun heldSameRealmSaveDoesNotRevokeAlreadyStagedFrame()=runBlocking {
        Harness({_,_->listOf(Track(TrackId(500)))}).use {h->
            h.tail();h.until {h.player.stageCalls==1}
            val uri=h.onMain {h.player.stagedItem!!.localConfiguration!!.uri.toString()}
            h.graph.session.saving=true
            h.position(72_000)
            h.onMain {
                assertTrue(h.player.stageCurrent!!())
                assertTrue(h.service.grants.containsKey(uri))
                assertEquals(1,h.attempts.size)
            }
            h.graph.session.saving=false
            h.onMain {h.player.naturalEnd();assertFalse(h.service.grants.containsKey(uri))}
        }
    }

    @Test fun passiveBufferingStopsClockWithoutRevokingStandbyButPauseRevokesIt()=runBlocking {
        Harness({_,_->listOf(Track(TrackId(500)))}).use {h->
            h.tail();h.until {h.player.stageCalls==1}
            val uri=h.onMain {h.player.stagedItem!!.localConfiguration!!.uri.toString()}
            fun NativeCallbackPlayer.publishState(state:Int, playing:Boolean) {
                playbackState=state;isPlaying=playing
                event(state);listeners.toList().forEach {it.onIsPlayingChanged(playing)}
            }
            h.onMain {
                h.player.publishState(Player.STATE_BUFFERING,false)
                assertTrue("a buffering observation cannot revoke the live standby",h.player.stageCurrent!!())
                assertTrue(h.player.nativeStageLive)
                assertTrue(h.service.grants.containsKey(uri))
            }
            val reads=h.onMain {h.player.clockReads}
            delay(450) // More than two clock periods; no native position reads while buffering.
            assertEquals(reads,h.onMain {h.player.clockReads})
            h.onMain {h.player.publishState(Player.STATE_READY,true)}
            h.position(72_000)
            h.onMain {
                assertTrue(h.player.nativeStageLive)
                assertEquals(1,h.player.stageCalls)
                assertEquals(1,h.attempts.size)
                h.player.publishState(Player.STATE_BUFFERING,false)
                // Already not playing: Pause is observable as a playWhenReady change.
                h.player.playWhenReady=false
                h.player.listeners.toList().forEach {it.onPlayWhenReadyChanged(false,0)}
                assertFalse(h.player.stageCurrent!!())
                assertFalse(h.player.nativeStageLive)
                assertFalse(h.service.grants.containsKey(uri))
            }
        }
    }

    @Test fun actualCommandAdmissionRevokesPreparedCandidateBeforeManualEdit()=runBlocking {
        Harness({_,_->listOf(Track(TrackId(500)))}).use {h->
            h.tail();h.until {h.player.stageCalls==1}
            h.onMain {
                assertTrue(h.player.stageCurrent!!())
                val commandEpoch=h.service.selectionEpoch
                var revoked=false
                h.player.onRevoke={
                    assertEquals(commandEpoch,h.service.selectionEpoch)
                    assertTrue(h.player.stageCurrent!!())
                    revoked=true
                }
                assertEquals(SessionResult.RESULT_SUCCESS,h.service.onPlayerCommandRequest(MediaSession(),MediaSession.ControllerInfo(),Player.COMMAND_CHANGE_MEDIA_ITEMS))
                assertTrue(revoked)
                assertFalse(h.player.stageCurrent!!())
                assertEquals(140,h.service.grants.size)
                val manual=h.service.resolve(listOf(MediaItem.Builder().setMediaId("501").build()),remoteTrack=Track(TrackId(501))).single()
                h.player.addMediaItems(listOf(manual));h.player.playlist()
                assertTrue(h.player.hasNextMediaItem())
                assertEquals(501L,h.player.getMediaItemAt(140).mediaMetadata.extras!!.getLong("trackId"))
                h.player.naturalEnd()
            }
            h.drain()
            assertEquals(1,h.attempts.size)
            assertEquals(1,h.player.plays)
        }
    }

    @Test fun heldResponseAfterModeOffReachesNoResolverOrAutoplay()=runBlocking {
        val captured=CompletableFuture<()->Boolean>()
        val release=CountDownLatch(1)
        Harness({_,current->
            captured.complete(current)
            release.await(4,TimeUnit.SECONDS)
            listOf(Track(TrackId(500)))
        }).use {h->
            try {
                h.tail()
                val current=withContext(Dispatchers.IO){captured.get(4,TimeUnit.SECONDS)}
                h.onMain {
                    assertTrue(current())
                    h.graph.listeningPreferences.state.value=Mode(EndOfQueue.Off,2)
                    assertFalse(current())
                    h.player.naturalEnd()
                }
            } finally {release.countDown()}
            h.drain()
            assertEquals(1,h.attempts.size)
            assertEquals(0,h.player.stageCalls)
            assertEquals(140,h.service.grants.size)
            assertEquals(1,h.player.plays)
        }
    }

    @Test fun heldNativeCommitSurvivesSynchronousPreModeRevocationAndExactReceipt()=runBlocking {
        Harness({_,_->listOf(Track(TrackId(500)))}).use {h->
            h.tail();h.until {h.player.stageCalls==1}
            h.onMain {
                val prefs=h.graph.listeningPreferences
                val incoming=h.player.stagedItem!!
                val outgoing=h.player.stagedOutgoing!!
                val uri=incoming.localConfiguration!!.uri.toString()
                h.player.committed=true
                var revoked=false
                h.player.onRevoke={
                    assertEquals(EndOfQueue.SimilarTrackRadio,prefs.state.value.mode)
                    assertFalse(prefs.modeChangeInProgress)
                    assertTrue(h.player.stageCurrent!!())
                    revoked=true
                }
                prefs.duringModeChange {
                    assertTrue(revoked)
                    assertTrue(prefs.modeChangeInProgress)
                    assertFalse(h.player.stageCurrent!!())
                    assertEquals(140,h.player.mediaItemCount)
                    h.player.listeners.forEach {it.onTimelineChanged(Timeline(),0)}
                    assertTrue(h.service.grants.containsKey(uri))
                    prefs.state.value=Mode(EndOfQueue.Off,2)
                }
                // Native is the publisher here. The wrong-old URI must not settle its custody.
                h.player.items=h.player.items+incoming;h.player.currentMediaItemIndex=h.player.items.lastIndex
                h.player.playlist()
                val wrongOld=MediaItem.Builder().setMediaId(outgoing.mediaId).setUri(Uri.parse("soundq://wrong")).build()
                val wrongNew=MediaItem.Builder().setMediaId(incoming.mediaId).setUri(Uri.parse("soundq://wrong")).build()
                val receipt=h.player.onNaturalSuccessorAccepted!!
                receipt(NativeCallbackPlayer.AcceptedNaturalSuccessor(wrongOld,incoming))
                receipt(NativeCallbackPlayer.AcceptedNaturalSuccessor(outgoing,wrongNew))
                assertEquals(uri,h.service.continuation.privateGrantUri())
                receipt(NativeCallbackPlayer.AcceptedNaturalSuccessor(outgoing,incoming))
                assertNull(h.service.continuation.privateGrantUri())
                assertTrue(h.service.grants.containsKey(uri))
                h.player.naturalEnd()
                assertEquals(1,h.player.plays)
            }
            h.drain()
            assertEquals(1,h.attempts.size)
        }
    }

    @Test fun nativeRefusalDoesNotLeaveGrantOrStartFallback()=runBlocking {
        Harness({_,_->listOf(Track(TrackId(500)))}).use {h->
            h.onMain {h.player.takeStage=false}
            h.tail();h.until {h.player.stageCalls==1}
            h.onMain {assertEquals(140,h.service.grants.size);h.player.naturalEnd()}
            h.drain()
            assertEquals(1,h.attempts.size)
            assertEquals(0,h.graph.api.shuffleReads.get())
            assertEquals(1,h.player.plays)
        }
    }

    @Test fun eachHeardNativePromotionSeedsOneMorePrivateSuccessor()=runBlocking {
        Harness({_,_->listOf(500L,501L,502L).map {Track(TrackId(it))}}).use {h->
            h.tail();h.until {h.player.stageCalls==1}
            for ((index,id) in (500L..501L).withIndex()) {
                val receipt=h.onMain {
                    val incoming=h.player.stagedItem!!
                    val uri=incoming.localConfiguration!!.uri.toString()
                    val grant=h.service.grants.getValue(uri)
                    assertEquals(id,incoming.mediaMetadata.extras!!.getLong("trackId"))
                    val receipt=h.player.publishStandby()
                    assertSame(incoming,h.player.currentMediaItem)
                    assertSame(grant,h.service.grants[uri])
                    h.player.onNaturalSuccessorAccepted!!(receipt.copy(outgoing=incoming))
                    assertEquals(uri,h.service.continuation.privateGrantUri())
                    receipt
                }
                h.position(70_000);h.position(71_000)
                h.drain()
                assertEquals(index+1,h.attempts.size)
                h.onMain {
                    h.player.onNaturalSuccessorAccepted!!(receipt)
                    assertNull(h.service.continuation.privateGrantUri())
                }
                h.position(72_000);h.position(73_000)
                h.drain()
                val seeds=(id downTo 500L).toList()+listOf(140L,139L)
                assertEquals(seeds,h.attempts.last().seedTrackIds)
                assertTrue(h.attempts.last().excludeTrackIds.containsAll(seeds))
                assertEquals(index+2,h.attempts.size)
                assertEquals(h.attempts.size,h.player.stageCalls)
                assertEquals(id+1,h.player.stagedItem!!.mediaMetadata.extras!!.getLong("trackId"))
                assertNotSame(h.player.stagedItem,h.player.currentMediaItem)
            }
            h.onMain {h.player.naturalEnd()}
            h.drain()
            assertEquals(3,h.attempts.size)
            assertEquals(0,h.graph.api.shuffleReads.get())
        }
    }
}
'''
prefs = (playback.parent / 'data/preferences/EndOfQueuePreferences.kt').read_text()
mode_change = prefs[prefs.index('    internal var beforeModeChange:'):prefs.index('    private fun bytes(')]
(args.out / 'RadioTailExtractedTest.kt').write_text(imports + prelude + '\n' + helper + facades.replace('MODE_CHANGE_METHOD', mode_change) + cases)
