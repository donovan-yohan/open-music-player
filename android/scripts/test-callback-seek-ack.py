#!/usr/bin/env python3
"""Execute the player's exact seek/EOF reconciliation with declared deck facades."""
import argparse
from pathlib import Path
import subprocess

p = argparse.ArgumentParser()
p.add_argument('--build', type=Path, required=True)
a = p.parse_args()
root = Path(__file__).resolve().parents[1]
source = (root/'app/src/main/kotlin/com/soundq/android/playback/nativeengine/NativeCallbackPlayer.kt').read_text()
start = source.index('        val seekTarget = desiredSeek')
end = source.index('\n        if (eof) {', start)
body = source[start:end]
apply_start = source.index('    private fun observeAppliedSeek(')
apply_seek = source[apply_start:source.index('\n    }', apply_start) + len('\n    }')]
apply_seek = apply_seek.replace('NativeCallbackDeck', 'Deck')
a.build.mkdir(parents=True, exist_ok=True)
fixture = '''
package callbackseek
object Player { const val STATE_ENDED=4;const val STATE_READY=3;const val STATE_BUFFERING=2 }
data class Deck(val positionMs:Long,val durationMs:Long,val eofCount:Long,val ready:Boolean=true,
 val traversalRevision:Long=0,val appliedSeekSequence:Long=4,val initialSeekSequence:Long=0,
 val naturalEnd:Any?=null,val endpointEofSeekSequence:Long?=null,val sourceFrames:Long=durationMs,
 val sourceFrame:Double=positionMs.toDouble(),val playing:Boolean=false)
class Journal {
 fun acknowledgeSeek(deck:Int,revision:Long,position:Long){}
 fun observe(snapshot:Any,allowNatural:Boolean){}
}
class Probe(var desiredSeek:Long?,var submittedSeek:Long?,var eofCount:Long) {
 var position=0L;var playback=Player.STATE_READY;var acknowledgedSeekPosition:Long?=null
 var submittedSeekSequence=4L;val journal=Journal();val ordinaryDeck=0;val intent=false
 class ClockSeek(val loadedAtTarget:Boolean=false,var acknowledged:Boolean=false)
 fun pendingClockSeek():ClockSeek?=null
 fun acknowledgeClockSeek(target:Long):ClockSeek?=null
 fun seekAwaitingObservation()=desiredSeek!=null // this probe has no Play Along cue
 APPLY_SEEK
 fun dispatchIntent(){error("Unexpected Play")}
 fun seekNative(target:Long) { check(submittedSeek==target) { "Unexpected new seek $target" } }
 fun observe(deck:Deck):Boolean {
 var resumeAfterSeek=false;var seekEnd=false;val journalOrdinary=false;val seekPending=seekAwaitingObservation();val snapshot=Any()
 BODY
 return eof
 }
}
fun main() {
 check(Probe(3000,3000,0).observe(Deck(3000,3000,1))) { "Endpoint seek ACK swallowed new completion" }
 val split=Probe(3000,3000,0)
 check(!split.observe(Deck(3000,3000,1,appliedSeekSequence=0,endpointEofSeekSequence=4))) { "Event stamp must not substitute for structural ACK" }
 check(split.observe(Deck(3000,3000,1,endpointEofSeekSequence=4))) { "Qualified endpoint completion must survive the early count" }
 check(!Probe(3000,3000,0).observe(Deck(3000,3000,1,endpointEofSeekSequence=3))) { "An older untagged end cannot complete a newer exact seek" }
 check(!Probe(3000,3000,0).observe(Deck(3000,3000,1,endpointEofSeekSequence=4,sourceFrame=2999.5))) { "Rounded cursor must not forge the decoded endpoint" }
 check(!Probe(0,0,0).observe(Deck(0,3000,1))) { "Backward seek must fence earlier EOF" }
 check(Probe(2990,2990,0).observe(Deck(3000,3000,1,naturalEnd=Unit))) { "Below-end seek ACK swallowed a qualified natural end" }
 check(Probe(2990,2990,1).observe(Deck(3000,3000,1,naturalEnd=Unit))) { "An earlier unacknowledged poll swallowed the later exact receipt" }
 check(Probe(null,null,0).observe(Deck(3000,3000,1))) { "Natural EOF must complete" }
 check(!Probe(null,null,1).observe(Deck(3000,3000,1))) { "EOF must not duplicate" }
 println("PASS exact player seek/EOF reconciliation")
}
'''.replace('BODY', body).replace('APPLY_SEEK', apply_seek)
kt = a.build/'CallbackSeekAck.kt'
kt.write_text(fixture)
jar = a.build/'probe.jar'
subprocess.run(['kotlinc','-J-Xmx512m','-J-XX:ActiveProcessorCount=1',str(kt),'-include-runtime','-d',str(jar)], check=True)
subprocess.run(['java','-XX:ActiveProcessorCount=1','-jar',str(jar)], check=True)
