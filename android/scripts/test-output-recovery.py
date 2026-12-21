#!/usr/bin/env python3
"""Execute exact production recovery/dispatch/observation bodies with boundary facades.
No Android/Media3 runtime claim. Parent owns the mounted instrumentation journey.
--source-root replays the same fixture on preserved production. Pre-recovery API
snapshots retain the original observer-only behavioral probe, not a compile RED.
"""
import argparse
from pathlib import Path
import re
import subprocess

p = argparse.ArgumentParser()
p.add_argument('--build', type=Path, required=True)
p.add_argument('--source-root', type=Path, help='preserved Android production root')
a = p.parse_args()
root = a.source_root if a.source_root else Path(__file__).resolve().parents[1]
source = (root / 'app/src/main/kotlin/com/soundq/android/playback/nativeengine/NativeCallbackPlayer.kt').read_text()
owner = (root / 'app/src/main/kotlin/com/soundq/android/playback/nativeengine/NativeCallbackOwner.kt').read_text()


def method(text, marker):
    start = text.index(marker)
    # Find the body after the complete parameter list; defaults can be lambdas.
    end = text.index('(', start) + 1
    depth = 1
    while depth:
        depth += (text[end] == '(') - (text[end] == ')')
        end += 1
    brace = text.index('{', end)
    depth = 1
    at = brace + 1
    while depth:
        if text[at] == '{':
            depth += 1
        if text[at] == '}':
            depth -= 1
        at += 1
    return text[start:at]


has_recovery = '    suspend fun recoverOutput(' in owner
typed = 'onAttempt: (NativeOutputRecovery)' in owner
legacy_claim = '    private data class OrdinaryPlay(' in source
engine = root / 'app/src/main/kotlin/com/soundq/android/playback/nativeengine'
outcome = ''
owner_state = ''
player_state = ' var outputRecoveryRevision:Long?=null\n var pendingOutputRecoveries=0'
player_recovery = ''
replace_marker = 'outputRecoveryRevision = revision'
recover_once = 'owner.recoverOutput(current)'
if typed:
    outcome = (engine / 'NativeCallbackBridge.kt').read_text().split('internal enum class NativeOutputRecovery', 1)[1].split('}', 1)[0]
    outcome = 'enum class NativeOutputRecovery' + outcome + '}'
    owner_state = owner[owner.index('    private data class OrdinaryPlay('):owner.index('    /** One queued runnable')]
    player_state = source[source.index('    private class OutputRecoveryBatch('):source.index('    private var arrangement:')]
    player_state += '\n val outputRecoveryRevision get()=outputRecovery?.revision'
    player_recovery = source[source.index('    private fun recoveryCurrent('):source.index('    private fun dispatchIntent(')]
    replace_marker = 'outputRecovery = OutputRecoveryBatch(epoch, revision, error).also { it.pending = 1 }'
    recover_once = 'owner.recoverOutput(current = current)'
elif legacy_claim:
    player_state += '\n' + '\n'.join(line for line in source.splitlines()
                                      if line.startswith(('    private data class OrdinaryPlay(', '    private var submittedOrdinaryPlay:')))
fail_old = method(source, '    private fun fail(message: String)')
fail = (method(source, '    private fun failOutput(') if '    private fun failOutput(' in source else
        fail_old.replace('private fun fail(message: String)', 'private fun failOutput(message: String = "Audio output is unavailable")'))
dispatch = method(source, '    private fun dispatchIntent(')
recover = owner_state if typed else method(owner, '    suspend fun recoverOutput(') if has_recovery else ''
radio_replay = '    private fun applySetPlayWhenReady(' in source
entry = (method(source, '    private fun applySetPlayWhenReady(') +
         '\n fun handleSetPlayWhenReady(playWhenReady:Boolean)=applySetPlayWhenReady(playWhenReady,null)' if radio_replay else
         method(source, '    override fun handleSetPlayWhenReady(').replace('override fun', 'fun'))
observe = method(source, '    private fun observe(').replace('private fun', 'fun')
if '    private fun observePlayback(' in source:
    observe += '\n' + method(source, '    private fun observePlayback(')
if '    private fun observeAppliedSeek(' in source:
    observe += '\n' + method(source, '    private fun observeAppliedSeek(')
if '    private class CueApplication(' in source:
    player_state += '\n' + source[source.index('    private class CueApplication('):source.index('    private var acknowledgedSeekPosition:')]
pause_ack = method(source, '    private fun acknowledgePausePosition(') if '    private fun acknowledgePausePosition(' in source else ''
clock_receipt = source[source.index('    private class ClockSeekReceipt'):source.index('    /** One indexed seek,')] if '    private class ClockSeekReceipt' in source else ''
pause_ack += '\n'+clock_receipt
assignment = source[
    source.index('    private fun assignmentCurrent()'):source.index('    private fun selected()')]
if has_recovery:
    preparation = method(source, '    internal suspend fun prepareArrangement(')
    prepare_recovery = preparation[preparation.index('        val beforeRecovery ='):preparation.index('        val budget =')]
    assert 'owner.recoverOutput(::current)' in method(source, '    private fun applyPrepare(' if radio_replay else '    override fun handlePrepare(')
else:
    prepare_recovery = '        error("not executed in predecessor observer probe")'
fixture = '''
import kotlinx.coroutines.*
object Player {const val STATE_IDLE=1;const val STATE_BUFFERING=2;const val STATE_READY=3;const val STATE_ENDED=4;const val COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM=5}
class PlaybackException(s:String,c:Throwable?,v:Int):Exception(s){companion object{const val ERROR_CODE_IO_UNSPECIFIED=1}}
class ListenableFuture<T>
val String.mediaId:String get()=this
// This output-recovery fixture has a server grant and no pending Discover preview/save.
class ServerAudioTransfer {val failed=false;val playAlongRevision:String?=null}
class Grant(val scope:Int) { val device:Any?=null;val localOnly=false;val originalOnly=false;fun current(graph:Graph)=graph.session.current(scope);fun saving(graph:Graph)=false }
sealed interface DiscoveryReadState { object Saving:DiscoveryReadState }
enum class RemoteReadiness { Retired, Saving }
interface RadioFrame
interface NaturalProjection { val grant:Grant;val reservation:RadioFrame;fun matches(item:String):Boolean }
class Session {
 fun radioFrameReadiness(scope:Int,frame:RadioFrame):RemoteReadiness=error("unexpected radio frame")
 fun radioRealmReadiness(scope:Int):RemoteReadiness=error("unexpected detached radio Stop")
 var scope=1;fun current(s:Int)=s==scope;fun previewOwnerCurrent(s:Int)=current(s)
 fun discoveryReadState(s:Int):DiscoveryReadState=error("unexpected pending preview")
}
class Graph {val session=Session()}
class Preview(val scope:Int) {val input get()=this;fun cancel()=Unit}
class Journal {
 fun transportIntent(playing:Boolean) {}
 fun observe(snapshot:NativeCallbackSnapshot,allowNatural:Boolean) {}
 fun acknowledgeSeek(deck:Int,traversal:Long,position:Long) {error("unexpected seek ACK")}
}
class NativeCallbackDeck(val identity:Long=3,val generation:Long=3,val positionMs:Long=1200,val durationMs:Long=5000,
 val sourceRate:Int=48000,val sourceFrames:Long=240000,val ready:Boolean=true,val playing:Boolean=false,
 val eofCount:Long=0,val error:Int=0,val scratching:Boolean=false,val syncState:Int=0,val traversalRevision:Long=0,
 val appliedSeekSequence:Long=0,val initialSeekSequence:Long=0,val naturalEnd:Any?=null,
 val endpointEofSeekSequence:Long?=null,val sourceFrame:Double=positionMs.toDouble())
class NativeCallbackSnapshot(val error:Int,val deck:NativeCallbackDeck=NativeCallbackDeck(),
 val decks:List<NativeCallbackDeck> = listOf(deck),val scheduleRevision:Long=0,val globalPositionMs:Long=1200,
 val scheduleDurationMs:Long=5000,val scheduleEnded:Boolean=false,val scheduleReady:Boolean=true,val schedulePlaying:Boolean=false,
 val speedMin:Double=1.0,val speedMax:Double=1.0)
class NativeCallbackArrangement(val revision:Long=7)
object NativeCallbackTraversal {fun next(o:List<Int>,i:Int,r:Int,e:Boolean):Int?=error("unexpected EOF")}
// Legacy bool-recovery owners can read the op9 stamp after a genuine reset.
class JSONObject(private val receipt:Long) {fun optLong(key:String):Long {check(key=="outputRecoveryReceipt");return receipt}}
OUTPUT_OUTCOME
class Calls {
 var error=-899;val operations=mutableListOf<Int>();var entered:CompletableDeferred<Unit>?=null;var hold:CompletableDeferred<Unit>?=null
 var failRecovery=false;var throwRecovery=false;var playing=false
 private var receipt=0L
 fun state(h:Long)=receipt
 TYPED_CALL
 suspend fun control(h:Long,op:Int,d:Int,v:Double,n:Long):Boolean {
  if(op==9)return reopen(n)
  operations.add(op)
  if(op==1)playing=true
  if(op==2)playing=false
  return true
 }
 private suspend fun reopen(stamp:Long):Boolean {
  operations.add(9)
  if(error==0)return true
  entered?.complete(Unit);hold?.await()
  playing=false
  if(throwRecovery)throw IllegalStateException("native recovery failed")
  if(failRecovery)return false
  error=0;receipt=stamp
  return true
 }
 fun snapshot()=NativeCallbackSnapshot(error,NativeCallbackDeck(playing=playing),schedulePlaying=playing)
}
class Owner(val calls:Calls) {
 val dispatcher=Dispatchers.Unconfined;var closing=false;var handle=1L;var observationRevision=0L
 RECOVER
 suspend fun controlDeck(deck:Int,operation:Int,current:()->Boolean):Boolean {if(closing||!current())return false;return calls.control(1,operation,deck,0.0,0)}
 suspend fun control(op:Int,current:()->Boolean)=controlDeck(0,op,current)
 suspend fun arrangement(op:Int,current:()->Boolean)=control(op,current)
 suspend fun snapshot(current:()->Boolean):NativeCallbackSnapshot?=if(!closing&&current())calls.snapshot()else null
}
class Probe(val owner:Owner,val lifetime:CoroutineScope) {
 // The route probe keeps its selected decoder; no replacement load is pending.
 val pending:Job?=null;val ordinaryRetirementDrained=true;val ordinaryRetirementRefused=false
 var released=false;var epoch=3L;var transportRevision=4L;var selectedLoaded=true;var arrangement:NativeCallbackArrangement?=null
 var desiredSeek:Long?=null;var submittedSeek:Long?=100;var acknowledgedSeekPosition:Long?=null
 var submittedSeekSequence=0L
 var pausePosition:Long?=null;var acknowledgedPausePosition:Long?=null
 var performanceTransportHeld=false;var performanceDecks=emptyMap<String,String>()
 var intent=true;var acknowledgedPlaying=true;var playback=Player.STATE_READY;var outputUnavailable=false;var error:PlaybackException?=null
 PLAYER_STATE
 PLAYER_RECOVERY
 fun installNewerRecoveryMarker(revision:Long) { REPLACE_MARKER }
 val ordinaryDeck=0;val ordinaryIdentity=3L;val seekRevision=0L
 var playAlongBoundary=0L
 fun publishPlayAlongSource() {} // no descriptor token in the output-route fixture
 val preview:Preview?=null;val previewPreparation:Preview?=null;val previewStartFence:CompletableDeferred<Boolean>?=null
 var previewQueueTransient=false;val journal=Journal()
 var speedBounds=1.0 to 1.0;var reconcileSpeed=false;val onSpeedChanged:(()->Unit)?=null
 fun speedPreferenceChanged():Unit=error("unexpected speed bounds")
 fun observeSpeed(deck:NativeCallbackDeck) {}
 fun observeSuccessor(snapshot:NativeCallbackSnapshot)=false
 fun prepareSuccessor() {} // no spare deck in this recovery fixture
 fun takeQueuedAtEnd(nextIndex:Int,snapshot:NativeCallbackSnapshot)=false
 fun finishDiscoveryPreview(message:String?=null,keepPending:Boolean=false):Unit=error("unexpected preview")
 var index=0;val items=listOf("a","b");var position=1200L;var retired=0;var performanceRevoked=0
 var growingSource:ServerAudioTransfer?=null;var ordinaryPlayAlongRevision:String?=null
 val graph=Graph();var queueScope:Int?=1;var activeUri:String?="source";var activeGrant:Grant?=Grant(1)
 val grants=mutableMapOf("source" to activeGrant!!);var arrangementGrants=grants.toMap()
 val durations=mutableMapOf<String,Long>();var eofCount=0L;var repeat=0;val completions=mutableListOf<(String)->Unit>()
 fun currentScope()=queueScope?.let(graph.session::current)==true
 ASSIGNMENT
 fun selected()=items.getOrNull(index)
 fun activeOrder()=items.indices.toList()
 fun observeTempo(snapshot:NativeCallbackSnapshot) {} // no tempo lease in this ordinary recovery fixture
 val onPerformanceChanged:(()->Unit)?=null
 fun publishPerformance(s:NativeCallbackSnapshot,a:NativeCallbackArrangement,notify:Boolean=true){}
 fun handlePrepare(){error("unexpected source preparation")}
 fun revokePerformance(){performanceRevoked++}
 fun invalidateState(){}
 fun seekNative(t:Long,naturalRepeat:Boolean=false){submittedSeek=t}
 // This route fixture never admits radio, so it cannot supply a replay permit.
 // No radio successor is installed: production drainRetiredNaturalCut returns false before reading the snapshot.
 val pendingNaturalProjection:NaturalProjection?=null
 fun discardUnprojectedNatural():Unit=error("unexpected radio projection")
 fun drainRetiredNaturalCut(snapshot:NativeCallbackSnapshot?)=false
 class NaturalTransport(val startsPlayback:Boolean)
 class NaturalCommands(val generation:Long,val transport:NaturalTransport?) {
  val unprojectedDrain:Job? get()=error("unexpected detached radio drain")
  val pendingStops:Set<java.util.concurrent.Future<*>> get()=error("unexpected pending radio Stops")
 }
 fun ownsNaturalCommands(batch:NaturalCommands):Boolean=error("unexpected radio command owner")
 val naturalCommands:NaturalCommands?=null
 fun cancelNaturalSuccessor() {}
 fun revokeNaturalSuccessor()=false
 fun observeNaturalReceipt(snapshot:NativeCallbackSnapshot?)=false
 fun applyPrepare(replay:NaturalCommands?,naturalAdvance:Boolean=false){check(replay==null);handlePrepare()}
 fun applySeek(i:Int,p:Long,c:Int,replay:NaturalCommands?){check(replay==null);handleSeek(i,p,c)}
 fun handleSeek(i:Int,p:Long,c:Int){error("unexpected seek")}
 fun done()=ListenableFuture<Unit>()
 suspend fun prepareRecovery() {
  fun valid()=!released&&assignmentCurrent()
 PREPARE_RECOVERY
 }
 fun retireSelection(natural:Boolean=false){selectedLoaded=false;retired++;epoch++;transportRevision++}
 FAIL_OLD
 FAIL
 DISPATCH
 ENTRY
 PAUSE_ACK
 OBSERVE
}
suspend fun CoroutineScope.settle() {
 val admitted=coroutineContext[Job]!!.children.toList()
 withTimeout(5000) {admitted.joinAll()}
}
suspend fun CoroutineScope.retentionAndExplicitPlay() {
 val calls=Calls();val owner=Owner(calls);val p=Probe(owner,this)
 p.observe(NativeCallbackSnapshot(-899))
 check(p.selectedLoaded && p.position==1200L && p.retired==0 && !p.intent && p.outputUnavailable)
 p.observe(NativeCallbackSnapshot(0));check(calls.operations.isEmpty())
 p.handleSetPlayWhenReady(true);p.observe(NativeCallbackSnapshot(-899));settle()
 check(calls.operations==listOf(9,1));check(p.intent && !p.outputUnavailable && p.retired==0)
 println("PASS retained cursor, no observer replay, queued route error fenced, explicit recovery/Play")
}
suspend fun CoroutineScope.pauseCompletion(schedule:Boolean) {
 val calls=Calls();val owner=Owner(calls);val p=Probe(owner,this)
 if(schedule)p.arrangement=NativeCallbackArrangement()
 p.observe(NativeCallbackSnapshot(-899))
 calls.entered=CompletableDeferred();calls.hold=CompletableDeferred()
 p.handleSetPlayWhenReady(true);withTimeout(5000){calls.entered!!.await()}
 p.handleSetPlayWhenReady(false);calls.hold!!.complete(Unit);settle()
 check(1 !in calls.operations && !p.intent && p.retired==0)
 check(!p.outputUnavailable && p.error==null && p.outputRecoveryRevision==null) {"Pause stranded recovered output: unavailable=${p.outputUnavailable}, error=${p.error?.message}, recovery=${p.outputRecoveryRevision}"}
 p.observe(if(schedule)NativeCallbackSnapshot(0,scheduleRevision=7)else calls.snapshot())
 check(p.playback==Player.STATE_READY && !p.acknowledgedPlaying && !p.intent && p.position==1200L)
 calls.entered=null;calls.hold=null;calls.operations.clear()
 p.handleSetPlayWhenReady(true);settle()
 check(calls.operations==listOf(9,1) && calls.playing && p.intent && p.error==null)
 println("PASS held recovery + Pause settles READY paused, then fresh Play (schedule=$schedule)")
}
suspend fun CoroutineScope.failedRecovery(throwing:Boolean) {
 val calls=Calls();val owner=Owner(calls);val p=Probe(owner,this)
 p.observe(NativeCallbackSnapshot(-899));val message=p.error!!.message
 calls.entered=CompletableDeferred();calls.hold=CompletableDeferred();calls.failRecovery=!throwing;calls.throwRecovery=throwing
 p.handleSetPlayWhenReady(true);withTimeout(5000){calls.entered!!.await()}
 p.handleSetPlayWhenReady(false);calls.hold!!.complete(Unit);settle()
 check(p.outputUnavailable && p.error?.message==message && !p.intent && p.outputRecoveryRevision==null && 1 !in calls.operations)
 calls.entered=null;calls.hold=null;calls.failRecovery=false;calls.throwRecovery=false
 p.handleSetPlayWhenReady(true);settle()
 check(calls.operations.count{it==9}==2 && calls.playing && !p.outputUnavailable && p.error==null)
 println("PASS failed recovery preserves route error and allows explicit retry (throwing=$throwing)")
}
suspend fun CoroutineScope.lateSuccess(ownerChange:String,schedule:Boolean,replaceError:Boolean) {
 val calls=Calls();val owner=Owner(calls);val p=Probe(owner,this)
 if(schedule)p.arrangement=NativeCallbackArrangement()
 p.observe(NativeCallbackSnapshot(-899));calls.entered=CompletableDeferred();calls.hold=CompletableDeferred()
 p.handleSetPlayWhenReady(true);withTimeout(5000){calls.entered!!.await()}
 when(ownerChange) {
  "account" -> p.graph.session.scope=2
  "source" -> p.grants["source"]=Grant(1)
  "queue" -> {p.epoch++;p.transportRevision++}
  "release" -> {p.released=true;p.epoch++}
  "selection" -> p.selectedLoaded=false
  "source-aba" -> {p.retireSelection();p.selectedLoaded=true}
 }
 if(replaceError)p.error=PlaybackException("replacement $ownerChange error",null,1)
 val replacement=p.error
 calls.hold!!.complete(Unit);settle()
 check(p.error===replacement && p.outputUnavailable && p.outputRecoveryRevision==null && 1 !in calls.operations) {"late recovery cleared $ownerChange owner error"}
 println("PASS late success cannot clear $ownerChange error or submit Play (schedule=$schedule,replaceError=$replaceError)")
}
suspend fun CoroutineScope.newerRecoveryMarker() {
 val calls=Calls();val owner=Owner(calls);val p=Probe(owner,this)
 p.observe(NativeCallbackSnapshot(-899));calls.entered=CompletableDeferred();calls.hold=CompletableDeferred()
 p.handleSetPlayWhenReady(true);withTimeout(5000){calls.entered!!.await()}
 val successor=p.transportRevision+1;p.transportRevision=successor
 p.error=PlaybackException("successor recovery error",null,1);val replacement=p.error
 p.installNewerRecoveryMarker(successor)
 calls.hold!!.complete(Unit);settle()
 check(p.outputRecoveryRevision==successor && p.error===replacement && p.outputUnavailable && 1 !in calls.operations)
 println("PASS obsolete recovery cannot clear newer recovery token/error")
}
fun main()=runBlocking {
 retentionAndExplicitPlay()
 pauseCompletion(false)
 pauseCompletion(true)
 failedRecovery(false)
 failedRecovery(true)
 for(schedule in listOf(false,true)) {
  for(change in listOf("account","source","queue","release","selection","source-aba")) {
   lateSuccess(change,schedule,false)
   lateSuccess(change,schedule,true)
  }
  lateSuccess("new-error",schedule,true)
 }
 newerRecoveryMarker()
 val calls=Calls();val owner=Owner(calls);val applying=Probe(owner,this)
 applying.prepareRecovery()
 check(!applying.intent && applying.selectedLoaded && applying.retired==0 && calls.operations==listOf(9))
 calls.operations.clear();owner.closing=true
 val recover: suspend (() -> Boolean) -> Boolean = { current -> RECOVER_ONCE }
 check(!recover {true});check(calls.operations.isEmpty())
 owner.closing=false;check(!recover {false});check(calls.operations.isEmpty())
 println("PASS arrangement prepare-recovery, closing and revoked owner refusal")
}
'''
typed_call = '''suspend fun recoverOutput(h:Long):NativeOutputRecovery {
  val resetting=error!=0
  return if(!reopen(0)) NativeOutputRecovery.Failed
         else if(resetting) NativeOutputRecovery.Reset else NativeOutputRecovery.Healthy
 }''' if typed else ''
extracts = {
    'PREPARE_RECOVERY': prepare_recovery, 'FAIL_OLD': fail_old, 'RECOVER_ONCE': recover_once,
    'RECOVER': recover, 'FAIL': fail, 'DISPATCH': dispatch, 'ENTRY': entry, 'OBSERVE': observe,
    'PAUSE_ACK': pause_ack, 'ASSIGNMENT': assignment, 'OUTPUT_OUTCOME': outcome,
    'TYPED_CALL': typed_call, 'PLAYER_STATE': player_state, 'PLAYER_RECOVERY': player_recovery,
    'REPLACE_MARKER': replace_marker,
}
fixture = re.sub(r'\b(?:' + '|'.join(extracts) + r')\b', lambda match: extracts[match[0]], fixture)
if not has_recovery:
    # Preserve the original pre-recovery observer selection/cursor RED. No absent
    # recovery API is compiled/called and no downstream recovery assertions run.
    fixture = fixture[:fixture.index('suspend fun CoroutineScope.retentionAndExplicitPlay()')] + '''
fun main()=runBlocking {
 val calls=Calls();val p=Probe(Owner(calls),this)
 p.observe(NativeCallbackSnapshot(-899))
 check(p.selectedLoaded && p.position==1200L && p.retired==0 && !p.intent && p.outputUnavailable)
}
'''
a.build.mkdir(parents=True, exist_ok=True)
kt = a.build / 'Recovery.kt'
kt.write_text(fixture)
compiler = Path(subprocess.check_output(['which', 'kotlinc'], text=True).strip()).resolve()
coroutines = compiler.parents[1] / 'lib/kotlinx-coroutines-core-jvm.jar'
if not coroutines.exists():
    candidates = list(compiler.parents[2].rglob('kotlinx-coroutines-core-jvm.jar'))
    assert candidates, 'kotlin compiler coroutines missing'
    coroutines = candidates[0]
jar = a.build / 'recovery.jar'
subprocess.run(['kotlinc', '-J-Xmx512m', '-J-XX:ActiveProcessorCount=1', str(kt), '-cp', str(coroutines), '-include-runtime', '-d', str(jar)], check=True)
subprocess.run(['java', '-XX:ActiveProcessorCount=1', '-cp', f'{jar}:{coroutines}', 'RecoveryKt'], check=True)
