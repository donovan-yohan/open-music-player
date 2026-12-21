package com.soundq.android.playback.nativeengine

import androidx.media3.common.MediaItem
import com.soundq.android.AppGraph
import com.soundq.android.playback.MediaGrant
import com.soundq.android.data.deviceaudio.*
import kotlinx.coroutines.*
import java.security.MessageDigest
import java.util.UUID

/** Adapter owned by the canonical callback Player, never by a composable or another player.
 * Store work is serialized on repository IO; queued polls carry the independently current
 * assignment and synchronous seek stamp. Both ordinary decks are observed during overlap.
 */
internal class NativeListeningJournal(private val graph:AppGraph,private val jobs:CoroutineScope) {
    private data class Bound(val binding:NativeListeningBinding,val owner:ContentOwner?,val current:()->Boolean)
    private val bindings=mutableMapOf<Int,Bound>()
    private var tail:Job?=null
    private var lastPublication=0L
    /** Decide before decoder priming. A concurrently prepared duplicate is a replay,
     * never an immediate jump to the outgoing occurrence's saved checkpoint. */
    fun initialResume(lease:NativePlaybackSource,grant:MediaGrant,slot:Int):Long {
        val original=lease as? NativePlaybackSource.BorrowedOriginal ?: return 0
        val owner=grant.phoneAdmission?.source?.owner ?: return 0
        return if(bindings.any {(peer,b)->peer!=slot && b.current() && b.owner==owner})0 else original.resumeMs
    }
    suspend fun bind(item:MediaItem,grant:MediaGrant,lease:NativePlaybackSource,deck:NativeCallbackDeck,slot:Int,current:()->Boolean):Long {
        val original=lease as? NativePlaybackSource.BorrowedOriginal
        val file=lease as? NativePlaybackSource.OwnedTemporary
        val growing=lease as? NativePlaybackSource.Growing
        val phoneSource=if(original!=null||grant.device!=null)requireNotNull(grant.phoneAdmission).source else null
        val revision=if(phoneSource!=null || growing!=null)null
        else if(lease is NativePlaybackSource.VerifiedFile)ContentRevision(lease.contentSha256,lease.length)
        else file?.contentSha256?.let {
            ContentRevision(it, file.file.length())
        } ?: withContext(Dispatchers.IO) {
            val digest=MessageDigest.getInstance("SHA-256")
            requireNotNull(file).file.inputStream().use {input->val buffer=ByteArray(65536);while(true){check(current());val n=input.read(buffer);if(n<0)break;digest.update(buffer,0,n)}}
            ContentRevision(digest.digest().joinToString(""){"%02x".format(it)},file.file.length())
        }
        check(current())
        val peers=bindings.filterKeys {it!=slot}.values.filter {it.current()}.map {it.owner}
        val bound=graph.phoneAudio.journal {store,access->
            check(current())
            fun serverKey() = HistoryKey.Server(ServerAccount(graph.endpoint.identity,grant.scope.accountId),ServerAudioId(grant.track.value))
            fun received() = growing?.contentSha256?.let { ContentRevision(it, growing.length) }
            if (growing != null && deck.sourceFrames == 0L) {
                val pending = NativeListeningBinding.PendingServer(access, serverKey(), ::received)
                return@journal Bound(NativeListeningBinding(store, null, UUID.fromString(item.mediaId), deck.generation,
                    slot, 0, 0, pending = pending) { grant.current(graph) }, null, current)
            }
            val source=phoneSource ?: requireNotNull(store.bindServerContent(access,serverKey(),requireNotNull(revision ?: received()),deck.durationMs))
            // A simultaneous duplicate is a replay, not a paused-source restoration. Never cache
            // the outgoing cursor in a prepared deck: its completion may reset the source meanwhile.
            val saved=if((deck.durationMs>600000 || original?.reader?.longFormConfirmed()==true)&&source.owner !in peers)store.bookmark(source)?.positionMs ?: 0 else 0
            Bound(NativeListeningBinding(store,source,UUID.fromString(item.mediaId),deck.generation,slot,saved,deck.durationMs,original?.reader?.longFormConfirmed()) {grant.current(graph) && (original?.versionCurrent?.invoke()!=false)},source.owner,{current() && original?.versionCurrent?.invoke()!=false})
        } ?: error("Listening journal unavailable")
        check(current());bindings[slot]=bound
        return bound.binding.resumeMs
    }
    fun observe(snapshot:NativeCallbackSnapshot,allowNatural:Boolean=true) {
        if(snapshot.scheduleRevision!=0L||snapshot.error!=0)return
        val captured=bindings.toMap().filterValues {it.current()}.mapNotNull {(slot,b)->snapshot.decks.getOrNull(slot)?.let {Triple(b,it,b.binding.stamp() to b.binding.intentStamp())}}
        val at=System.currentTimeMillis();val before=tail
        val publish=at-lastPublication>=1000;if(publish)lastPublication=at
        tail=jobs.launch {before?.join();graph.phoneAudio.journal(publish) {_,_->captured.forEach {(b,d,stamp)->
            val natural=allowNatural&&stamp.second==b.binding.intentStamp()
            // A revoked terminal cannot become an endpoint checkpoint instead of completion.
            // Nonterminal native advancement still belongs to the retained cursor traversal.
            if(d.naturalEnd==null||natural)b.binding.observe(d,at,stamp.first,natural)
        }}}
    }
    fun transportIntent(playing:Boolean) {
        val captured=bindings.values.map {it to it.binding.fenceIntent()};val before=tail
        tail=jobs.launch {before?.join();graph.phoneAudio.journal {_,_->captured.forEach {(b,stamp)->b.binding.adoptIntent(stamp,playing)}}}
    }
    /** Automatic repeat is a successor traversal, not newer user seek intent. Drain
     * the already qualified outgoing crossing before fencing/minting its successor.
     * A user seek/replacement while IO is held still wins through the independent stamp.
     */
    suspend fun fenceNaturalRepeat(slot:Int,expectedStamp:Long,current:()->Boolean):Boolean {
        val b=bindings[slot] ?: return current()
        val stamp=expectedStamp;val before=tail
        before?.join()
        if(!current()||bindings[slot]!==b||b.binding.intentStamp()!=stamp)return false
        b.binding.fenceSeek();return true
    }
    fun stamp(slot:Int)=bindings[slot]?.binding?.intentStamp() ?: -1L
    fun fenceSeek(slot:Int) {bindings[slot]?.binding?.fenceSeek()}
    suspend fun beginSeek(slot:Int,identity:Long,baseline:Long):Boolean {
        val b=bindings[slot] ?: return true
        return graph.phoneAudio.journal {_,_->b.current()&&b.binding.beginSeek(identity,b.binding.consumedCount())}==true
    }
    suspend fun stageCueSeek(slot:Int):Boolean {
        val b=bindings[slot] ?: return true
        return graph.phoneAudio.journal {_,_->b.current()}==true && bindings[slot]===b
    }
    /** Only a positively admitted cue fences old journal evidence. Order its
     * traversal before the matching renderer ACK and all later observations. */
    fun beginAdmittedCueSeek(slot:Int,identity:Long) {
        val b=bindings[slot]?.takeIf {it.current()} ?: return
        val stamp=b.binding.fenceSeek();val before=tail
        tail=jobs.launch {before?.join();graph.phoneAudio.journal {_,_->
            if(b.binding.stamp()==stamp)b.binding.beginSeek(identity,b.binding.consumedCount())
        }}
    }
    fun acknowledgeSeek(slot:Int,revision:Long,position:Long) {
        // Capture assignment authority before a same-sample natural end advances
        // the selection. IO still checks the binding's seek/retirement stamp and
        // live source authority; only natural retirement drains admitted evidence.
        val b=bindings[slot]?.takeIf {it.current()} ?: return
        val stamp=b.binding.stamp();val before=tail
        tail=jobs.launch {before?.join();graph.phoneAudio.journal {_,_->
            if(b.binding.stamp()==stamp)b.binding.acknowledgeSeek(revision,position)
        }}
    }
    fun retire(slot:Int?=null,drain:Boolean=false) {
        val removed=if(slot==null)bindings.values.toList().also {bindings.clear()}else listOfNotNull(bindings.remove(slot))
        if(!drain)removed.forEach {it.binding.fenceRetirement()}
        val before=tail
        tail=jobs.launch {before?.join();graph.phoneAudio.journal {_,_->removed.forEach {it.binding.fenceRetirement();it.binding.finish(null)}}}
    }
    fun freeze() {bindings.values.forEach {it.binding.fenceRetirement()}}
    suspend fun finalCursor(snapshot:NativeCallbackSnapshot?) {
        val removed=bindings.values.toList();bindings.clear()
        tail?.join();removed.forEach {it.binding.fenceRetirement()}
        graph.phoneAudio.journal {_,_->removed.forEach {it.binding.finish(snapshot?.decks?.getOrNull(it.binding.deck))}}
    }
}
