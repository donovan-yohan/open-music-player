package com.soundq.android.data

import com.soundq.android.data.playlists.*
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit

class HarmonicMembershipAdmissionTest {
    @Test fun acknowledgedAddWaitsForMembershipThenRecoversByReadOnly() = HttpsFixture().use { f ->
        val api = SoundQApi(playlistSession(f), f.client)
        val detail = PlaylistDetailRepository(api)
        f.reply(managementDetail()); detail.open(PlaylistId(41))
        val manager = PlaylistManagementRepository(api, detail)
        val actions = PlaylistManagementActions(manager) { it() }
        val work = manager.addHarmonic(actions.capture()!!, TrackId(11)) { true }!!
        val ids = listOf(9L, 7L, 11L)
        f.reply("""{"added":[11],"skipped":[],"playlist":${managementSummary(ids=ids)}}""")
        val pending = FutureTask { work() }
        Thread(pending).start()
        try {
            assertEquals(listOf("GET", "POST", "GET"), List(3) { f.server.takeRequest(5, TimeUnit.SECONDS)?.method })
            assertEquals(MutationOutcome.Pending, manager.state.value.outcome)
            assertNull(actions.capture())
            actions.recover()
            assertEquals(3, f.server.requestCount)
        } finally {
            f.reply("{}", 503)
            pending.get(5, TimeUnit.SECONDS)
        }
        assertEquals(MutationOutcome.ReadbackFailed, manager.state.value.outcome)
        assertEquals(listOf(TrackId(11)), manager.state.value.ack!!.added)
        f.reply(managementDetail(ids=ids)); actions.recover()
        assertTrue(manager.state.value.reconciled)
        assertEquals("GET", f.server.takeRequest(5, TimeUnit.SECONDS)?.method)
        assertEquals(4, f.server.requestCount)
        assertNotNull(actions.capture())
    }

    @Test fun retainedFeatureAdmissionIsRecheckedBeforeSharedMembershipDispatchAndNeverReplayed() {
        HttpsFixture().use {f->
            val api=SoundQApi(playlistSession(f),f.client);val detail=PlaylistDetailRepository(api)
            f.reply(managementDetail());detail.open(PlaylistId(41))
            val manager=PlaylistManagementRepository(api,detail);val actions=PlaylistManagementActions(manager){it()}
            var current=true
            val work=manager.addHarmonic(actions.capture()!!,TrackId(11)){current}!!
            current=false;work()
            assertEquals(MutationOutcome.Refused,manager.state.value.outcome)
            assertEquals(1,f.server.requestCount)
            current=true;work();assertEquals(1,f.server.requestCount)
        }
    }
    @Test fun sharedAdmissionConfirmsOnlyAfterExactAddedOrSkippedAckAndAcceptedMembershipReadback() {
        HttpsFixture().use {f->
            val api=SoundQApi(playlistSession(f),f.client);val detail=PlaylistDetailRepository(api)
            f.reply(managementDetail());detail.open(PlaylistId(41))
            val manager=PlaylistManagementRepository(api,detail);val actions=PlaylistManagementActions(manager){it()}
            val before=detail.state.value.detail
            val work=manager.addHarmonic(actions.capture()!!,TrackId(11)){true}!!
            assertNull(actions.capture());assertEquals(MutationOutcome.Pending,manager.state.value.outcome)
            f.reply("""{"added":[11],"skipped":[],"playlist":${managementSummary(ids=listOf(9,7,11))}}""")
            f.reply(managementDetail(ids=listOf(9,7,11)));work()
            assertEquals(MutationOutcome.Confirmed,manager.state.value.outcome)
            assertEquals(listOf(TrackId(11)),manager.state.value.ack!!.added)
            assertNotSame(before,detail.state.value.detail)
            val target=actions.capture()!!
            f.reply("""{"added":[],"skipped":[11],"playlist":${managementSummary(ids=listOf(9,7,11))}}""")
            f.reply(managementDetail(ids=listOf(9,7,11)));manager.addHarmonic(target,TrackId(11)){true}!!()
            assertEquals(listOf(TrackId(11)),manager.state.value.ack!!.skipped)
        }
    }
    @Test fun uncertaintySurvivesRouteReentryAndOnlyExistingGetRecoveryCanReleaseAdmission() {
        HttpsFixture().use {f->
            val api=SoundQApi(playlistSession(f),f.client);val detail=PlaylistDetailRepository(api)
            f.reply(managementDetail());detail.open(PlaylistId(41))
            val manager=PlaylistManagementRepository(api,detail);val actions=PlaylistManagementActions(manager){it()}
            val target=actions.capture()!!
            f.reply("{}",503);manager.addHarmonic(target,TrackId(11)){true}!!()
            assertEquals(MutationOutcome.Uncertain,manager.state.value.outcome)
            assertNull(manager.addHarmonic(target,TrackId(11)){true});actions.close()
            val reopened=PlaylistManagementActions(manager){it()};assertNull(reopened.capture())
            f.reply(managementDetail(ids=listOf(9,7,11)));reopened.recover()
            assertTrue(manager.state.value.reconciled);assertNotNull(reopened.capture())
            assertEquals(3,f.server.requestCount)
        }
    }
}
