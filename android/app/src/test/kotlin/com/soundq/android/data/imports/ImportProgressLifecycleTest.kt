package com.soundq.android.data.imports

import androidx.compose.runtime.mutableStateOf
import com.soundq.android.data.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import okhttp3.ResponseBody.Companion.asResponseBody
import okio.buffer
import org.junit.Assert.*
import org.junit.Test
import kotlin.coroutines.CoroutineContext

/** Real observation owner, auth, journal and exact HTTPS reads; queued (not Unconfined) workers. */
class ImportProgressLifecycleTest {
    private class Queued:CoroutineDispatcher() {
        private val pending=java.util.ArrayDeque<Runnable>()
        override fun dispatch(context:CoroutineContext,block:Runnable) {synchronized(pending){pending.addLast(block)}}
        fun drain() {repeat(10_000) {val next=synchronized(pending){pending.pollFirst()} ?: return;next.run()};error("worker did not settle")}
    }
    private inner class Harness(signedIn:Boolean=true,store:SessionStore=MemoryStore(),intercept:okhttp3.Interceptor?=null):AutoCloseable {
        val wire=HttpsFixture()
        val session=AccountSession(wire.endpoint,store)
        val api=SoundQApi(session,if(intercept==null)wire.client else wire.client.newBuilder().addInterceptor(intercept).build())
        val progress=ImportProgressObservation(session,api)
        val queue=Queued()
        val scope=CoroutineScope(SupervisorJob()+queue)
        val events=MutableStateFlow(0)
        var now=0L
        var serial=0
        init {if(signedIn)signIn();progress.clock={now}}
        fun signIn() {assertTrue(session.accept(session.beginIntent(),SecretTokens("a","r","A")))}
        fun start() {scope.launch {progress.observe(events.map {Unit})};progress.visible(true);queue.drain()}
        fun addJob():String {
            val id="123e4567-e89b-12d3-a456-${(++serial).toString().padStart(12,'0')}"
            val row=api.intakeReceipts.begin(session.endpoint.identity,"A","download")
            api.intakeReceipts.finish(session.endpoint.identity,"A",row,"accepted",id)
            wire.reply("""{"job_id":"$id","status":"queued","progress":0,"track_id":null,"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}""")
            return id
        }
        fun wake() {events.value++;queue.drain()}
        fun request(id:String) {
            val r=wire.server.takeRequest(3,java.util.concurrent.TimeUnit.SECONDS)
            assertNotNull("exact job read must dispatch",r)
            assertEquals("GET",r!!.method);assertEquals("/api/v1/downloads/$id",r.url.encodedPath)
        }
        override fun close() {progress.visible(false);scope.cancel();queue.drain();wire.close()}
    }

    @Test fun equalCountRenewalReplacesStructuralComposeStateAndKeepsStaleActionsRetired() {
        Harness().use {h ->
            h.progress.visible(true);val lease=h.progress.open()!!
            val id=h.addJob();h.progress.receipts(lease);h.progress.refresh(lease);h.request(id)
            val old=h.progress.state.value!!
            // collectAsStateWithLifecycle's remembered produceState uses this real structural policy.
            val displayed=mutableStateOf<ImportBatchProgress?>(old)
            var opened=0
            val oldOpen={if(h.progress.owns(old))opened++}
            val oldDismiss={h.progress.dismiss(old)}
            h.progress.visible(false);assertFalse(h.progress.owns(old))
            // Collection is stopped: it misses null, retaining the old non-null value until resume.
            h.progress.visible(true);val renewed=h.progress.open()!!
            h.wire.reply("""{"job_id":"$id","status":"queued","progress":0,"track_id":null,"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}""")
            h.progress.refresh(renewed);h.request(id)
            val current=h.progress.state.value!!
            assertEquals(old.identity,current.identity) // lease renewal is not a new batch/budget.
            assertEquals(listOf(old.active,old.complete,old.failed,old.unknown),listOf(current.active,current.complete,current.failed,current.unknown))
            assertNotSame(old,current)
            displayed.value=current
            assertSame("structural state must retain the exact current lease publication",current,displayed.value)
            oldOpen();oldDismiss();assertEquals(0,opened);assertSame(current,h.progress.state.value)
            val captured=displayed.value!!
            assertTrue(h.progress.owns(captured));if(h.progress.owns(captured))opened++
            assertEquals(1,opened)
            h.progress.dismiss(captured);assertNull(h.progress.state.value)
            h.progress.receipts(renewed);h.progress.refresh(renewed);assertNull(h.progress.state.value)
            assertEquals(2,h.wire.server.requestCount)
        }
    }

    @Test fun queuedForegroundABAImmediatelyRetiresThenRestartsExactObservation() {
        Harness().use {h ->
            h.start();val first=h.addJob();h.wake();h.request(first)
            val old=h.progress.state.value!!;assertEquals(1,old.active)
            h.progress.visible(false);assertNull(h.progress.state.value);assertFalse(h.progress.owns(old))
            h.progress.visible(true) // no dispatch between false and true
            h.wire.reply("""{"job_id":"$first","status":"queued","progress":0,"track_id":null,"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}""")
            h.queue.drain()
            assertEquals("foreground re-entry must publish a renewed lease",1,h.progress.state.value?.active)
            h.request(first);assertFalse(h.progress.owns(old))
            val second=h.addJob();h.wake();h.request(second)
            assertEquals(2,h.progress.state.value!!.active)
            assertEquals(3,h.wire.server.requestCount)
        }
    }

    @Test fun acceptedSignInAfterInitialNoAuthorityObservationStartsWithoutVisibilityChange() {
        Harness(false).use {h ->
            val intent=h.session.beginIntent()
            h.start();assertNull(h.progress.state.value);assertNull(h.session.capture())
            val revision=h.session.scopeRevision.value
            assertTrue(h.session.accept(intent,SecretTokens("a","r","A")))
            assertEquals(revision,h.session.scopeRevision.value)
            h.queue.drain() // acceptance, not a lifecycle transition, must open the new journal boundary.
            val id=h.addJob();h.wake()
            assertEquals("accepted auth must restart observation after open returned",1,h.progress.state.value?.active)
            h.request(id);assertEquals(1,h.wire.server.requestCount)
        }
    }

    @Test fun duplicateVisibleAndIdleSignalsDoNotRenewLeaseOrReadHistory() {
        Harness().use {h ->
            h.start();repeat(30){h.progress.visible(true);h.wake()}
            assertNull(h.progress.state.value);assertEquals(0,h.wire.server.requestCount)
            val id=h.addJob();h.wake();h.request(id)
            val accepted=h.progress.state.value!!
            repeat(30){h.progress.visible(true);h.wake()}
            assertSame(accepted,h.progress.state.value);assertTrue(h.progress.owns(accepted))
            assertEquals(1,h.wire.server.requestCount)
            h.progress.visible(false);h.wake();assertNull(h.progress.state.value)
            assertEquals(1,h.wire.server.requestCount)
        }
    }

    @Test fun trackingResumesAfterACredentialSaveInterruptsIt() {
        val entered=java.util.concurrent.CountDownLatch(1);val release=java.util.concurrent.CountDownLatch(1)
        val saved=MemoryStore();var hold=false
        val store=object:SessionStore by saved {
            override fun save(endpoint:ApiEndpoint,tokens:SecretTokens) {
                if(hold){entered.countDown();check(release.await(5,java.util.concurrent.TimeUnit.SECONDS))}
                saved.save(endpoint,tokens)
            }
        }
        Harness(store=store).use {h ->
            h.start();val id=h.addJob();h.wake();h.request(id);assertEquals(1,h.progress.state.value?.active)
            hold=true
            val scope=h.session.capture()!!
            val save=Thread {h.session.refresh(scope,"a"){SecretTokens("a2","r2","A")}}.apply {start()}
            try {
                assertTrue(entered.await(3,java.util.concurrent.TimeUnit.SECONDS))
                assertFalse(h.session.remoteCurrent(scope));h.wake() // The checker looks while the save withholds the scope.
                assertNull(h.progress.state.value)
            } finally {release.countDown();save.join(3_000)}
            h.wire.reply("""{"job_id":"$id","status":"downloading","progress":0,"track_id":null,"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}""")
            h.now+=ImportProgressObservation.POLL_MS // The save does not buy an early read.
            h.queue.drain();h.request(id)
            assertEquals(1,h.progress.state.value?.active)
        }
    }

    @Test fun repeatedRejectionsAfterEachTokenSaveKeepTheirBackoff() {
        Harness().use {h ->
            val reads=java.util.concurrent.atomic.AtomicInteger();val saves=java.util.concurrent.atomic.AtomicInteger()
            h.start();h.addJob()
            h.wire.server.dispatcher=object:mockwebserver3.Dispatcher() {
                override fun dispatch(request:mockwebserver3.RecordedRequest):mockwebserver3.MockResponse {
                    if(request.url.encodedPath.endsWith("/auth/refresh"))
                        return mockwebserver3.MockResponse.Builder().body(h.wire.auth("A","a${saves.incrementAndGet()}")).build()
                    // Bounded, so a failure ends instead of spinning.
                    return mockwebserver3.MockResponse.Builder().code(if(reads.incrementAndGet()<60)401 else 503).body("{}").build()
                }
            }
            h.wake()
            assertEquals("one exact read and its one retry",2,reads.get());assertEquals(1,saves.get())
        }
    }

    @Test fun aReceiptWrittenBeforeATokenSaveStillReachesTheStrip() {
        Harness().use {h ->
            h.start()
            val row=h.api.intakeReceipts.begin(h.session.endpoint.identity,"A","queue")
            assertTrue(h.session.refresh(h.session.capture()!!,"a"){SecretTokens("a2","r2","A")});h.queue.drain()
            val id="123e4567-e89b-12d3-a456-000000000077"
            h.api.intakeReceipts.finish(h.session.endpoint.identity,"A",row,"accepted",id)
            h.wire.reply("""{"job_id":"$id","status":"queued","progress":0,"track_id":null,"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}""")
            h.wake();h.request(id);assertEquals(1,h.progress.state.value?.active)
        }
    }

    @Test fun aCheckThatFindsAStoppedJobRunningWakesTheChecker() {
        Harness().use {h ->
            h.start();val id=h.addJob();h.wake();h.request(id)
            h.now+=ImportProgressObservation.EXPIRY_MS;h.wake()
            assertEquals("over its limit, so nothing is scheduled",1,h.progress.state.value?.unknown)
            h.progress.observed(h.session.capture()!!,listOf(ImportJob(ImportJobId(id),ImportStatus.Downloading,0,null,"youtube")))
            h.queue.drain()
            h.wire.reply("""{"job_id":"$id","status":"downloading","progress":0,"track_id":null,"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}""")
            h.now+=ImportProgressObservation.POLL_MS
            Thread.sleep(ImportProgressObservation.POLL_MS+500) // The worker's own delay uses real time.
            h.queue.drain();h.request(id)
        }
    }

    @Test fun aTokenSaveOverlappingTheFirstReadDoesNotStrandTheJob()=saveOverlappingARead(running=false)
    @Test fun aTokenSaveOverlappingALaterReadDoesNotStrandTheJob()=saveOverlappingARead(running=true)

    /** The save starts before the answer is checked and finishes while its response closes. */
    private fun saveOverlappingARead(running:Boolean) {
        val entered=java.util.concurrent.CountDownLatch(1);val release=java.util.concurrent.CountDownLatch(1)
        val saved=MemoryStore();var armed=false;var hold=false
        lateinit var harness:Harness
        val store=object:SessionStore by saved {
            override fun save(endpoint:ApiEndpoint,tokens:SecretTokens) {
                if(hold){entered.countDown();check(release.await(5,java.util.concurrent.TimeUnit.SECONDS))}
                saved.save(endpoint,tokens)
            }
        }
        val overlap=okhttp3.Interceptor {chain->
            val answer=chain.proceed(chain.request())
            if(!armed)answer else {
                armed=false;hold=true
                val save=Thread {harness.session.refresh(harness.session.capture()!!,"a"){SecretTokens("a2","r2","A")}}.apply {start()}
                check(entered.await(3,java.util.concurrent.TimeUnit.SECONDS))
                val body=answer.body
                val source=object:okio.ForwardingSource(body.source()) {
                    override fun close() {super.close();release.countDown();save.join(3_000)}
                }
                answer.newBuilder().body(source.buffer().asResponseBody(body.contentType(),body.contentLength())).build()
            }
        }
        Harness(store=store,intercept=overlap).use {h ->
            harness=h;h.start();val id=h.addJob()
            repeat(3) {h.wire.reply("""{"job_id":"$id","status":"downloading","progress":0,"track_id":null,"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}""")}
            if(running){h.wake();h.request(id);h.now+=ImportProgressObservation.POLL_MS}
            armed=true;h.wake();h.request(id)
            assertFalse("the overlap must happen",armed);assertTrue(h.session.remoteCurrent(h.session.capture()!!))
            h.now+=60_000;h.wake();h.request(id)
            assertEquals(1,h.progress.state.value?.active);assertEquals(0,h.progress.state.value?.unknown)
        }
    }

    @Test fun aDismissedStripStaysAwayAfterATokenSave() {
        Harness().use {h ->
            h.start();val id=h.addJob();h.wake();h.request(id)
            h.progress.dismiss(h.progress.state.value!!)
            assertTrue(h.session.refresh(h.session.capture()!!,"a"){SecretTokens("a2","r2","A")});h.queue.drain();h.wake()
            assertNull(h.progress.state.value)
        }
    }
}
