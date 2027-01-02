package com.soundq.android.data

import com.soundq.android.data.imports.*
import org.junit.Assert.*
import org.junit.Test

/** Each added song is tracked on its own, whatever its neighbours or the progress strip do. */
class RowImportTrackingTest {
    private fun id(n:Int)="123e4567-e89b-12d3-a456-4266141740%02d".format(n)
    private fun job(n:Int,status:String)="""{"job_id":"${id(n)}","status":"$status","progress":0,"track_id":null,"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}"""
    private inner class Rig(val wire:HttpsFixture) {
        val session=AccountSession(wire.endpoint,MemoryStore()).apply {accept(beginIntent(),SecretTokens("a","r","A"))}
        val api=SoundQApi(session,wire.client)
        val progress=ImportProgressObservation(session,api)
        var now=0L
        init {progress.clock={now};progress.visible(true)}
        var lease=progress.open()!!
        val poll=ImportProgressObservation.POLL_MS
        fun add(vararg jobs:Int) {jobs.forEach {progress.follow(ImportJobId(id(it)))};progress.receipts(lease)}
        fun state(n:Int)=rowImport(RowImportOrigin(ImportSubmission(session.capture()!!,ImportSource.parse("https://youtu.be/x")!!),ImportJobId(id(n))),progress.jobs.value)
        /** One pass whose exact reads must be these jobs, in this order. */
        fun read(vararg answers:Pair<Int,String?>) {
            answers.forEach {(n,status)->if(status==null)wire.reply("{}",503) else wire.reply(job(n,status))}
            progress.refresh(lease)
            answers.forEach {(n,_)->assertEquals("/api/v1/downloads/${id(n)}",wire.server.takeRequest(3,java.util.concurrent.TimeUnit.SECONDS)?.url?.encodedPath)}
            assertNull("no other read",wire.server.takeRequest(0,java.util.concurrent.TimeUnit.MILLISECONDS))
        }
        fun readAll(jobs:IntArray)=read(*jobs.map {it to "downloading"}.toTypedArray())
        fun foreground() {progress.visible(false);progress.visible(true);lease=progress.open()!!;progress.receipts(lease)}
    }
    private fun rig(block:Rig.()->Unit)=HttpsFixture().use {Rig(it).block()}

    @Test fun slowSongsAndADismissedSongKeepTheirOwnReads()=rig {
        add(1);read(1 to "downloading");progress.dismiss(progress.state.value!!)
        add(2,3,4);read(2 to "downloading",3 to "downloading",4 to "downloading")
        // Together these pass the per-job limit several times over.
        repeat(60) {
            now+=poll
            read(2 to "downloading",3 to "downloading",4 to "downloading",1 to "downloading")
            assertEquals(poll,progress.nextDelay(lease))
        }
        for(n in 1..4)assertEquals(RowImport.Active,state(n))
        assertFalse(progress.state.value!!.needsChecking)
        now+=poll;read(2 to "complete",3 to "complete",4 to "complete",1 to "complete")
        for(n in 1..4)assertEquals(RowImport.Complete,state(n))
    }

    @Test fun aReplacedJobLeavesTheBatchAndIsNeverReadAgain()=rig {
        add(1,2);read(1 to "downloading",2 to "downloading")
        progress.unfollow(ImportJobId(id(1)))
        assertEquals(1,progress.state.value!!.active);assertFalse(id(1) in progress.jobs.value)
        now+=poll;read(2 to "complete")
        assertEquals("its failure is nobody's",0,progress.state.value!!.failed);assertEquals(1,progress.state.value!!.complete)
        foreground();read()
    }
    @Test fun replacingTheOnlyJobLeavesNoStrip()=rig {
        add(1);read(1 to "downloading");progress.unfollow(ImportJobId(id(1)))
        assertNull(progress.state.value);assertNull(progress.nextDelay(lease))
        // Accepted but not read yet.
        progress.follow(ImportJobId(id(2)));progress.unfollow(ImportJobId(id(2)));progress.receipts(lease)
        assertNull(progress.state.value)
        add(3);read(3 to "downloading");assertEquals(1,progress.state.value!!.active)
    }

    @Test fun songAddedLongAfterAFailureIsStillRead()=rig {
        add(1);read(1 to "failed");assertEquals(RowImport.Failed,state(1))
        now+=ImportProgressObservation.EXPIRY_MS+60_000
        add(2);assertEquals(RowImport.Active,state(2))
        read(2 to "downloading");assertEquals(RowImport.Active,state(2));assertEquals(poll,progress.nextDelay(lease))
        assertEquals(RowImport.Failed,state(1))
    }

    @Test fun oneSongOverItsLimitStopsWithoutBusyWaitingOrEndingAnother()=rig {
        add(1);read(1 to "downloading");progress.dismiss(progress.state.value!!)
        now+=ImportProgressObservation.EXPIRY_MS-poll;add(2);read(2 to "downloading",1 to "downloading")
        now+=poll;read(2 to "downloading")
        assertEquals(RowImport.Unknown,state(1));assertEquals(RowImport.Active,state(2))
        assertEquals(poll,progress.nextDelay(lease))
        now+=poll;read(2 to "complete");assertEquals(RowImport.Complete,state(2))
        now+=ImportProgressObservation.DWELL_MS;progress.advance(lease)
        assertNull("nothing left to read",progress.nextDelay(lease))
    }

    @Test fun failedReadsAreRetriedAFewTimesAndThenUnknown()=rig {
        add(1);read(1 to null)
        assertEquals("a dropped first read has no outcome",RowImport.Active,state(1))
        now+=progress.nextDelay(lease)!!;read(1 to "downloading")
        repeat(ImportProgressObservation.MAX_MISSES) {
            now+=progress.nextDelay(lease)!!;read(1 to null)
            assertEquals(RowImport.Active,state(1));assertTrue(progress.nextDelay(lease)!!>poll)
        }
        now+=progress.nextDelay(lease)!!;read(1 to null)
        assertEquals(RowImport.Unknown,state(1));assertNull(progress.nextDelay(lease))
    }

    @Test fun unknownSongIsCheckedAgainOnReturnAfterItsStripWasDismissed()=rig {
        add(1);read(1 to "downloading")
        now+=ImportProgressObservation.EXPIRY_MS;progress.refresh(lease)
        assertEquals(RowImport.Unknown,state(1));assertTrue(progress.state.value!!.needsChecking)
        progress.dismiss(progress.state.value!!);assertNull(progress.nextDelay(lease))
        foreground();read(1 to "complete")
        assertEquals(RowImport.Complete,state(1));assertNull(progress.state.value);assertNull(progress.nextDelay(lease))
    }

    @Test fun timeInTheBackgroundDoesNotEndTracking()=rig {
        add(1);read(1 to "downloading");progress.visible(false)
        now+=3*ImportProgressObservation.EXPIRY_MS
        progress.visible(true);lease=progress.open()!!;progress.receipts(lease)
        read(1 to "downloading");assertEquals(RowImport.Active,state(1));assertEquals(poll,progress.nextDelay(lease))
    }

    @Test fun checkInImportsSettlesOrResumesItsRow()=rig {
        fun seen(n:Int,status:ImportStatus)=progress.observed(session.capture()!!,listOf(ImportJob(ImportJobId(id(n)),status,0,null,"youtube")))
        add(1);read(1 to "downloading")
        now+=ImportProgressObservation.EXPIRY_MS;progress.refresh(lease);assertEquals(RowImport.Unknown,state(1))
        seen(1,ImportStatus.Downloading)
        assertEquals(RowImport.Active,state(1));assertEquals(poll,progress.nextDelay(lease));assertFalse(progress.state.value!!.needsChecking)
        seen(1,ImportStatus.Complete);assertEquals(RowImport.Complete,state(1))
        now+=ImportProgressObservation.DWELL_MS;progress.advance(lease);assertNull(progress.state.value)
        seen(9,ImportStatus.Complete);assertFalse("only rows this session added",id(9) in progress.jobs.value)
        val old=session.capture()!!
        session.accept(session.beginIntent(),SecretTokens("b","r","B"));progress.open()
        progress.observed(old,listOf(ImportJob(ImportJobId(id(1)),ImportStatus.Failed,0,null,"youtube")))
        assertTrue(progress.jobs.value.isEmpty())
    }

    @Test fun anOlderAnswerCannotUndoACheckInImports()=rig {
        add(1);read(1 to "downloading");now+=poll
        val sent=java.util.concurrent.CountDownLatch(1);val answer=java.util.concurrent.CountDownLatch(1)
        wire.server.dispatcher=object:mockwebserver3.Dispatcher() {
            override fun dispatch(request:mockwebserver3.RecordedRequest):mockwebserver3.MockResponse {
                sent.countDown();answer.await(3,java.util.concurrent.TimeUnit.SECONDS)
                return mockwebserver3.MockResponse.Builder().body(job(1,"downloading")).build()
            }
        }
        val poller=Thread {progress.refresh(lease)}.apply {start()}
        assertTrue(sent.await(3,java.util.concurrent.TimeUnit.SECONDS))
        progress.observed(session.capture()!!,listOf(ImportJob(ImportJobId(id(1)),ImportStatus.Complete,100,TrackId(7),"youtube")))
        answer.countDown();poller.join(3_000);assertFalse(poller.isAlive)
        assertEquals(RowImport.Complete,state(1));assertEquals(1,progress.state.value!!.complete)
    }

    @Test fun aSongResumedByACheckIsReadOnce()=rig {
        add(1);read(1 to "failed");progress.dismiss(progress.state.value!!);foreground()
        progress.observed(session.capture()!!,listOf(ImportJob(ImportJobId(id(1)),ImportStatus.Downloading,0,null,"youtube")))
        add(1);now+=poll;read(1 to "complete");assertEquals(RowImport.Complete,state(1))
    }

    @Test fun dismissedSongsAreBoundedAndTheRestReadUnknown()=rig {
        val old=IntArray(ImportProgressObservation.MAX_JOBS){it};val recent=IntArray(ImportProgressObservation.MAX_JOBS){it+old.size}
        for(batch in listOf(old,recent)) {
            add(*batch);readAll(batch);progress.dismiss(progress.state.value!!)
        }
        assertTrue(old.all {state(it)==RowImport.Unknown});assertTrue(recent.all {state(it)==RowImport.Active})
        now+=poll;readAll(recent);assertEquals(poll,progress.nextDelay(lease))
    }

    @Test fun anUnreachableServerIsRetried()=rig {
        add(1);read(1 to "downloading");wire.server.close()
        now+=poll;progress.refresh(lease)
        assertEquals(RowImport.Active,state(1));assertEquals(2*poll,progress.nextDelay(lease))
    }

    @Test fun aRunningSongIsFollowedForItsFullTime()=rig {
        add(1);read(1 to "downloading")
        repeat((ImportProgressObservation.EXPIRY_MS/poll).toInt()-1) {now+=poll;read(1 to "downloading")}
        assertEquals(RowImport.Active,state(1))
        now+=poll;progress.refresh(lease);assertEquals(RowImport.Unknown,state(1))
    }

    @Test fun waitingBehindASlowNeighbourDoesNotUseUpASongsTime()=rig {
        wire.server.dispatcher=object:mockwebserver3.Dispatcher() {
            override fun dispatch(request:mockwebserver3.RecordedRequest):mockwebserver3.MockResponse {
                val n=request.url.encodedPath.takeLast(2).toInt()
                if(n==1)now+=ImportProgressObservation.EXPIRY_MS
                return mockwebserver3.MockResponse.Builder().body(job(n,"downloading")).build()
            }
        }
        add(1,2);progress.refresh(lease)
        assertEquals(RowImport.Unknown,state(1));assertEquals(RowImport.Active,state(2))
    }
}
