package com.soundq.android.data

import com.soundq.android.data.discovery.*
import com.soundq.android.data.imports.*
import org.junit.Assert.*
import org.junit.Test

/** One search session records one choice, but its other rows must stay addable and each row must own its outcome. */
class DiscoverRowImportTest {
    private val second="""{"candidateId":"candidate-2","provider":"youtube","sourceId":"second","sourceUrl":"https://youtu.be/second","title":"Second fixture","artist":"Artist","durationMs":9000,"downloadable":true,"playable":false}"""
    private val firstSession="123e4567-e89b-12d3-a456-426614174010"
    private val freshSession="123e4567-e89b-12d3-a456-426614174099"
    private val firstJob="123e4567-e89b-12d3-a456-426614174071"
    private val secondJob="123e4567-e89b-12d3-a456-426614174072"
    private fun accepted(job:String)="""{"queue":{"items":[]},"downloadJobId":"$job","idempotent":false}"""
    private fun job(id:String,status:String)="""{"job_id":"$id","status":"$status","progress":0,"track_id":null,"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}"""

    private inner class Harness(f:HttpsFixture) {
        val fixture=f
        val session=AccountSession(f.endpoint,MemoryStore()).apply {accept(beginIntent(),SecretTokens("a","r","A"))}
        val api=SoundQApi(session,f.client)
        val imports=ImportRepository(session,api,LibraryRepository(session,api::library,api::like))
        val discovery=DiscoveryRepository(session,api)
        val route=discovery.open()!!
        val view=imports.open()!!
        init {
            discovery.edit(route,"海 & music")
            f.replySong(DiscoveryBoundaryTest.search().replace(DiscoveryBoundaryTest.candidate(),DiscoveryBoundaryTest.candidate()+","+second).replace("\"resultCount\":1","\"resultCount\":2"))
            discovery.searchBlocking(route,discovery.state.value.draft)
        }
        val batch=discovery.state.value.results!!.batches.first {it.rows.isNotEmpty()}
        val rows=batch.rows
        fun state(row:SourceCandidate)=rowImport(imports.rows.value[row.source.url],imports.jobs.value)
        fun confirm(choice:SourceChoice):ImportSubmission {
            assertTrue(imports.prepareDiscoverySource(view,choice))
            return imports.claimPlannedSource(view,imports.state.value.sourcePlan!!)!!
        }
        fun addFirst() {
            fixture.reply(DiscoveryOwnershipTest.decision(),201);fixture.reply(accepted(firstJob),202)
            imports.submit(confirm(discovery.sourceRowChoice(route,batch,rows[0]) {true}!!))
        }
        fun fresh(url:String="https://youtu.be/second"):SourceChoice? {
            fixture.reply("""{"candidate":{"candidateId":"resolved-2","provider":"youtube","sourceId":"second","sourceUrl":"$url","title":"$url","downloadable":true,"playable":false},"selectionRequired":true,"selectionSessionId":"$freshSession","selectionExpiresAt":"2030-01-01T00:00:00Z"}""")
            return discovery.freshRowChoice(route,batch,rows[1]) {true}
        }
    }

    @Test fun secondRowFromOneSearchImportsThroughItsOwnSession() {
        HttpsFixture().use {f->Harness(f).run {
            assertEquals(2,rows.size);assertEquals(RowImport.Idle,state(rows[0]))
            addFirst()
            assertEquals(RowImport.Active,state(rows[0]));assertEquals(RowImport.Idle,state(rows[1]))
            val spent=discovery.sourceRowChoice(route,batch,rows[1]) {true}!!
            assertTrue(imports.sourceSessionConsumed(spent));assertFalse(imports.prepareDiscoverySource(view,spent))
            val choice=fresh()!!
            assertEquals("the sheet keeps the row's facts","Second fixture",choice.candidate.title)
            assertEquals("resolved-2",choice.candidate.id);assertEquals(freshSession,choice.selection.id)
            val submission=confirm(choice)
            assertEquals(RowImport.Active,state(rows[1]))
            f.reply(DiscoveryOwnershipTest.decision().replace(firstSession,freshSession).replace("candidate-1","resolved-2"),201)
            f.reply(accepted(secondJob),202)
            imports.submit(submission)
            assertEquals(SourceImportPhase.Accepted,imports.state.value.sourceReceipt?.phase)
            assertEquals(firstJob,imports.rows.value[rows[0].source.url]?.job?.value)
            assertEquals(secondJob,imports.rows.value[rows[1].source.url]?.job?.value)
        }}
    }

    @Test fun rowFollowsItsJobAndKeepsTheResultAfterTheBatchStripLeaves() {
        HttpsFixture().use {f->Harness(f).run {
            val progress=imports.progressObservation;var now=0L;progress.clock={now}
            progress.visible(true);val lease=progress.open()!!
            addFirst();progress.receipts(lease)
            f.reply(job(firstJob,"downloading"));progress.refresh(lease)
            assertEquals(RowImport.Active,state(rows[0]))
            now+=ImportProgressObservation.POLL_MS;f.reply(job(firstJob,"complete").replace("\"track_id\":null","\"track_id\":7").replace("\"progress\":0","\"progress\":100"));progress.refresh(lease)
            assertEquals(RowImport.Complete,state(rows[0]))
            now+=ImportProgressObservation.DWELL_MS;progress.advance(lease)
            assertNull(progress.state.value);assertEquals(RowImport.Complete,state(rows[0]))
            imports.retire();assertEquals(RowImport.Idle,state(rows[0]))
        }}
    }

    /** The checker can wake between a source choice being accepted and its download being queued. */
    @Test fun jobIsFollowedWhenTheJournalIsReadBetweenItsDecisionAndItsQueueReceipt() {
        HttpsFixture().use {f->Harness(f).run {
            val progress=imports.progressObservation;progress.clock={0L}
            progress.visible(true);val lease=progress.open()!!
            val receipt=api.intakeReceipts.begin(session.endpoint.identity,"A","source")
            api.intakeReceipts.finish(session.endpoint.identity,"A",receipt,"accepted",decisionId="123e4567-e89b-12d3-a456-426614174020")
            progress.receipts(lease);assertNull(progress.state.value)
            api.intakeReceipts.finish(session.endpoint.identity,"A",receipt,"accepted",firstJob,"123e4567-e89b-12d3-a456-426614174020")
            progress.follow(ImportJobId(firstJob));progress.receipts(lease)
            f.reply(job(firstJob,"downloading"));progress.refresh(lease)
            assertEquals(1,progress.state.value!!.active)
            assertEquals(ImportStatus.Downloading,imports.jobs.value[firstJob])
        }}
    }

    @Test fun dismissingTheStripStillDeliversTheRowOutcome() {
        HttpsFixture().use {f->Harness(f).run {
            val progress=imports.progressObservation;var now=0L;progress.clock={now}
            progress.visible(true);val lease=progress.open()!!
            addFirst();progress.receipts(lease)
            f.reply(job(firstJob,"downloading"));progress.refresh(lease)
            progress.dismiss(progress.state.value!!);assertNull(progress.state.value)
            assertEquals(RowImport.Active,state(rows[0]))
            assertEquals(ImportProgressObservation.POLL_MS,progress.nextDelay(lease))
            now+=ImportProgressObservation.POLL_MS
            f.reply(job(firstJob,"complete").replace("\"track_id\":null","\"track_id\":7").replace("\"progress\":0","\"progress\":100"));progress.refresh(lease)
            assertNull("the strip stays dismissed",progress.state.value)
            assertEquals(RowImport.Complete,state(rows[0]));assertNull(progress.nextDelay(lease))
        }}
    }

    @Test fun refusedAndUncertainRowsDoNotClaimProgress() {
        for((code,expected) in listOf(400 to RowImport.Failed,503 to RowImport.Unknown))HttpsFixture().use {f->Harness(f).run {
            f.reply("""{"message":"fixture"}""",code)
            imports.submit(confirm(discovery.sourceRowChoice(route,batch,rows[0]) {true}!!))
            assertEquals(expected,state(rows[0]));assertEquals(RowImport.Idle,state(rows[1]))
        }}
    }

    @Test fun freshSessionForAnotherSourceIsRefused() {
        HttpsFixture().use {f->Harness(f).run {
            addFirst()
            f.reply("""{"candidate":{"candidateId":"x","provider":"youtube","sourceId":"other","sourceUrl":"https://youtu.be/other","title":"x","downloadable":true,"playable":false},"selectionRequired":true,"selectionSessionId":"$freshSession","selectionExpiresAt":"2030-01-01T00:00:00Z"}""")
            assertNull(discovery.freshRowChoice(route,batch,rows[1]) {true})
            assertEquals(RowImport.Idle,state(rows[1]))
        }}
    }
}
