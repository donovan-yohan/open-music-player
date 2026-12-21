package com.soundq.android.playback.nativeengine

import com.soundq.android.data.deviceaudio.*
import java.io.File
import java.nio.file.Files
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test

class NativeStreamingListeningTest {
    private fun fixture(block:(DeviceListeningStore,AccessCapture,SourceCapture)->Unit) {
        val root=Files.createTempDirectory("streaming-journal-").toFile()
        try {DeviceListeningStore(File(root,"journal.json")).use {store->
            val access=store.unlock()
            val grant=ScanGrant(ScanGrantId(UUID.randomUUID()),GrantKind.INDEXED,"Synthetic",ProviderLocator("fixture","original"),true)
            store.putGrant(access,grant)
            store.publishScan(store.beginScan(access,grant.id)!!,listOf(DiscoveredAudio(ProviderObjectId("fixture","original"),grant.locator,ContentRevision("a".repeat(64),64),OriginalMetadata("podcast.mp3"),12600000)))
            val row=store.snapshot(access)!!.files.single()
            block(store,access,store.captureSource(access,row.id)!!)
        }} finally {root.deleteRecursively()}
    }
    private fun deck(position:Long,playing:Boolean=true,revision:Long=1,end:Long=0,duration:Long=0)=
        NativeCallbackDeck(51,51,position,duration,48000,duration*48,true,false,playing,end,0,rate=1.0,traversalRevision=revision,naturalEnd=if(end==0L)null else NativeNaturalEndReceipt(end,51,51,revision))
    @Test fun unsealedServerHistoryUsesRealAdvancementAndKeepsTheSamePlayAcrossSeekAndSeal() {
        val root = Files.createTempDirectory("server-prefix-").toFile()
        val account = ServerAccount("fixture", "user")
        val key = HistoryKey.Server(account, ServerAudioId(1))
        val file = File(root, "journal.json")
        try {
            DeviceListeningStore(file).use { store ->
                val access = store.unlock(account)
                var revision: ContentRevision? = null
                val pending = NativeListeningBinding.PendingServer(access,key) { revision }
                val binding = NativeListeningBinding(store,null,UUID.randomUUID(),51,0,0,0,pending=pending) { true }
                binding.observe(deck(0),1); binding.observe(deck(0),2)
                assertTrue(store.snapshot(access)!!.history.isEmpty())
                binding.observe(deck(100),3)
                assertEquals(3L,store.snapshot(access)!!.history.single().playedAtEpochMs)
                assertNull(store.snapshot(access)!!.history.single().bookmark)
                binding.fenceSeek(); assertTrue(binding.beginSeek(2,0))
                binding.observe(deck(12000,false,1,1,12000),4)
                assertEquals(0L,binding.consumedCount())
                binding.acknowledgeSeek(2,7000)
                binding.observe(deck(7000,revision=2),5); binding.observe(deck(7050,revision=2),6)
                revision=ContentRevision("b".repeat(64),150_000)
                binding.observe(deck(7100,revision=2,duration=12000),7)
                binding.observe(deck(12000,false,2,1,12000),8)
                assertEquals(1L,binding.consumedCount())
                binding.finish(null)
            }
            DeviceListeningStore(file).use { store ->
                val row=store.snapshot(store.unlock(account))!!.history.single()
                assertEquals(key,row.key);assertEquals(3L,row.playedAtEpochMs);assertNull(row.bookmark)
            }
        } finally { root.deleteRecursively() }
    }

    @Test fun revokedOrUnverifiedServerPrefixNeverCompletesOrMovesAStoredBookmark() {
        val root = Files.createTempDirectory("server-prefix-").toFile()
        try { DeviceListeningStore(File(root,"journal.json")).use { store ->
            val account=ServerAccount("fixture","user");val access=store.unlock(account)
            val key=HistoryKey.Server(account,ServerAudioId(7))
            val saved=store.bindServerContent(access,key,ContentRevision("a".repeat(64),400_000),601000)!!
            val old=NativeListeningBinding(store,saved,UUID.randomUUID(),20,0,0,601000){true}
            old.observe(deck(0,duration=601000).copy(identity=20,generation=20),1)
            old.observe(deck(9000,duration=601000).copy(identity=20,generation=20),2)
            old.finish(null)
            val pending=NativeListeningBinding.PendingServer(access,key) { null }
            val binding=NativeListeningBinding(store,null,UUID.randomUUID(),51,0,0,0,pending=pending){true}
            binding.observe(deck(0),3); binding.observe(deck(300),4)
            binding.observe(deck(12000,false,1,1,12000),5)
            binding.fenceRetirement()
            binding.observe(deck(13000),6); binding.finish(null)
            assertEquals(0L,binding.consumedCount())
            assertEquals(9000L,store.bookmark(saved)!!.positionMs)
            assertEquals(4L,store.snapshot(access)!!.history.single().playedAtEpochMs)
        }} finally { root.deleteRecursively() }
    }
    @Test fun unknownEndKeepsEarlyLongFormCheckpointDeepResumeSeekAndSameTraversalCompletion()=fixture {store,access,source->
        val binding=NativeListeningBinding(store,source,UUID.randomUUID(),51,0,0,0,true){true}
        binding.observe(deck(0),1);binding.observe(deck(100),2)
        assertEquals(100L,store.bookmark(source)!!.positionMs)
        binding.fenceSeek();assertTrue(binding.beginSeek(2,0));binding.acknowledgeSeek(2,10800000)
        assertEquals(10800000L,store.bookmark(source)!!.positionMs)
        binding.observe(deck(10800000,revision=2),3)
        binding.observe(deck(10800100,revision=2),4)
        binding.observe(deck(12600000,false,2,1,12600000),5)
        assertNull(store.bookmark(source))
        assertEquals(2L,store.snapshot(access)!!.history.single().playedAtEpochMs)
        binding.finish(deck(12000000,false,2))
        assertNull(store.bookmark(source))
    }
    @Test fun estimateCannotQualifyShortSourceAndChangedOriginalCannotReceiveLateEofOrCursor()=fixture {store,access,source->
        val short=NativeListeningBinding(store,source,UUID.randomUUID(),51,0,0,0,false){true}
        short.observe(deck(0),1);short.observe(deck(100),2)
        assertNull(store.bookmark(source)) // catalog's 3.5h estimate is not eligibility
        short.fenceRetirement();short.finish(null)
        val id=(source.owner.key as HistoryKey.Device).id
        val fresh=store.captureSource(access,id)!!
        val long=NativeListeningBinding(store,fresh,UUID.randomUUID(),51,0,0,0,true){true}
        long.observe(deck(0),3);long.observe(deck(100),4)
        assertEquals(100L,store.bookmark(fresh)!!.positionMs)
        assertEquals(Mutation.APPLIED,store.retireChangedOriginal(fresh))
        long.observe(deck(12600000,false,1,1,12600000),5)
        long.finish(deck(800000,false))
        assertNull(store.bookmark(store.captureSource(access,id)!!))
        assertNull(store.snapshot(access)!!.history.single().bookmark)
    }
}
