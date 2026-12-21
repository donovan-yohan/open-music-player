package com.soundq.android.cacheprobe

import com.soundq.android.data.*
import com.soundq.android.data.discovery.DiscoveryCalls
import com.soundq.android.data.offline.DownloadStatus
import java.io.File
import java.lang.management.ManagementFactory
import java.nio.file.Files
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit.SECONDS
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import mockwebserver3.MockResponse
import okio.Buffer
import org.junit.Assert.*
import org.junit.Test

class SelectedAudioAuthorityTest {
    @Test fun cacheMissDuringSaveUsesRotatedBearerOnce() = duringSave(End.Saved)
    @Test fun cancellationDrainsOpenWithoutCancellingSave() = duringSave(End.Cancel)
    @Test fun sameUriReplacementCannotResumeOpen() = duringSave(End.ReplaceGrant)
    @Test fun retiredSelectionCannotResumeOpen() = duringSave(End.RetireSelection)
    @Test fun revokedAccountCannotResumeOpen() = duringSave(End.Revoke)
    @Test fun failedSaveCannotResumeOpenAfterRetry() = duringSave(End.FailSave)
    @Test fun unownedOpenDoesNotBlockOnSave() = duringSave(End.NoCalls)
    @Test fun submittedDescriptorIsNotReplayedAcrossSave() = duringSave(End.Submitted)

    private enum class End { Saved, Cancel, ReplaceGrant, RetireSelection, Revoke, FailSave, NoCalls, Submitted }

    private fun until(stage: String, ready: () -> Boolean) {
        val deadline = System.nanoTime() + SECONDS.toNanos(3)
        while (!ready()) {
            if (System.nanoTime() >= deadline) fail(stage)
            Thread.sleep(1)
        }
    }

    private fun duringSave(end: End) = HttpsFixture().use { tls ->
        val memory = MemoryStore()
        val saving = CountDownLatch(1)
        val finish = CountDownLatch(1)
        val session = AccountSession(tls.endpoint, object : SessionStore by memory {
            override fun save(endpoint: ApiEndpoint, tokens: SecretTokens) {
                if (tokens.access == "rotated") {
                    saving.countDown()
                    check(finish.await(10, SECONDS))
                }
                memory.save(endpoint, tokens)
            }
        })
        assertTrue(session.accept(session.beginIntent(), SecretTokens("initial", "r", "A")))
        val scope = session.capture()!!
        val dir = Files.createTempDirectory(File(requireNotNull(System.getenv("TMPDIR"))).toPath(), "audio-save").toFile().canonicalFile
        val starts = AtomicInteger()
        val client = tls.client.newBuilder().eventListener(object : okhttp3.EventListener() {
            override fun callStart(call: okhttp3.Call) { starts.incrementAndGet() }
        }).build()
        val graph = CacheGraph(dir, session, client)
        val uri = Uri.parse("soundq://track/7/prepare")
        val grant = MediaGrant(scope, TrackId(7))
        val grants = ConcurrentHashMap<String, MediaGrant>().apply { put(uri.toString(), grant) }
        val calls = if (end == End.NoCalls) null else DiscoveryCalls()
        val selected = AtomicBoolean(true)
        val source = SignedAudioDataSource(graph, grants, calls) { selected.get() && grant.retained(graph) }
        val pool = Executors.newFixedThreadPool(2)
        fun rotate() = CompletableFuture.supplyAsync({
            session.refresh(scope) { SecretTokens("rotated", "r2", "A") }
        }, pool).also { assertTrue(saving.await(3, SECONDS)) }
        fun descriptor(bearer: String) {
            val request = checkNotNull(tls.server.takeRequest(3, SECONDS))
            assertEquals("POST", request.method)
            assertEquals("/api/v1/playback/urls", request.url.encodedPath)
            assertTrue(request.headers["Authorization"] == "Bearer $bearer")
        }
        try {
            val worker = CompletableFuture<Thread>()
            val opening: CompletableFuture<Result<Long>>
            val saved = synchronized(graph.temporaryAudio) {
                opening = CompletableFuture.supplyAsync({
                    worker.complete(Thread.currentThread())
                    runCatching { source.open(DataSpec(uri)) }
                }, pool)
                val id = worker.get(3, SECONDS).threadId()
                val bean = ManagementFactory.getThreadMXBean()
                until("open did not reach the real temporary cache") {
                    val info = bean.getThreadInfo(id)
                    info.threadState == Thread.State.BLOCKED && info.lockOwnerId == Thread.currentThread().threadId() &&
                        info.lockInfo.identityHashCode == System.identityHashCode(graph.temporaryAudio)
                }
                if (end == End.Submitted) null else rotate()
            } ?: run { descriptor("initial"); rotate() }
            val flight = (session.discoveryReadState(scope) as DiscoveryReadState.Saving).completion
            assertFalse(session.remoteCurrent(scope))
            tls.reply("""{"urls":[{"trackId":7,"url":"${tls.server.url("/media/7.wav")}","expiresAt":"2030-01-01T00:00:00Z","contentType":"audio/wav","sizeBytes":1}]}""")
            tls.server.enqueue(MockResponse.Builder().body("x").build())
            fun refusal() = (opening.get(3, SECONDS).exceptionOrNull() as? SafeFailure)?.reason
            if (calls == null) {
                assertEquals(SafeFailure.Reason.AudioUnavailable, refusal())
            } else {
                until("open neither waited for the save nor settled") { flight.numberOfDependents > 0 || opening.isDone }
                if (opening.isDone) throw AssertionError("open settled during save: ${refusal()}", opening.get().exceptionOrNull())
            }
            assertEquals(if (end == End.Submitted) 1 else 0, starts.get())
            assertEquals(starts.get(), tls.server.requestCount)
            when (end) {
                End.Cancel -> { calls!!.cancel(); assertEquals(SafeFailure.Reason.Retired, refusal()) }
                End.ReplaceGrant -> grants[uri.toString()] = MediaGrant(scope, grant.track)
                End.RetireSelection -> selected.set(false)
                End.Revoke -> session.revoke()
                End.FailSave -> memory.fail = true
                else -> Unit
            }
            assertFalse(flight.isDone)
            finish.countDown()
            assertEquals(end != End.Revoke && end != End.FailSave, saved.get(3, SECONDS))
            if (end == End.FailSave) { memory.fail = false; assertTrue(session.retrySave()) }
            if (end == End.Saved || end == End.Submitted) {
                assertEquals(1L, opening.get(3, SECONDS).getOrThrow())
                val bytes = ByteArray(1)
                assertEquals(1, source.read(bytes, 0, 1))
                assertArrayEquals("x".toByteArray(), bytes)
                if (end == End.Saved) descriptor("rotated")
                val media = checkNotNull(tls.server.takeRequest(3, SECONDS))
                assertEquals("GET", media.method)
                assertEquals("/media/7.wav", media.url.encodedPath)
                assertNull(media.headers["Authorization"])
                assertEquals(2, tls.server.requestCount)
            } else {
                if (calls != null) assertEquals(SafeFailure.Reason.Retired, refusal())
                assertEquals(0, tls.server.requestCount)
            }
            assertEquals(tls.server.requestCount, starts.get())
        } finally {
            finish.countDown(); calls?.cancel(); pool.shutdownNow()
            assertTrue(pool.awaitTermination(5, SECONDS))
            source.close(); dir.deleteRecursively()
        }
    }

    @Test fun deviceIntentRequiresTheExactExplicitCopyEvenWhenAnOnlineCacheHitExists() {
        HttpsFixture().use { tls ->
            val dir = Files.createTempDirectory(File(requireNotNull(System.getenv("TMPDIR"))).toPath(), "local-intent").toFile().canonicalFile
            try {
                val session = AccountSession(tls.endpoint, MemoryStore())
                assertTrue(session.accept(session.beginIntent(), SecretTokens("a", "r", "A")))
                val online = session.capture()!!
                val track = Track(TrackId(7), "Selected")
                val uri = Uri.parse("soundq://track/7/local")
                val graph = CacheGraph(dir, session, tls.client)
                val grants = ConcurrentHashMap<String, MediaGrant>()
                fun sample(grant: MediaGrant, calls: DiscoveryCalls? = null): ByteArray {
                    grants[uri.toString()] = grant
                    val source = SignedAudioDataSource(graph, grants, calls)
                    try {
                        assertEquals(2L, source.open(DataSpec(uri, position = 1, length = 2)))
                        val bytes = ByteArray(2)
                        assertEquals(2, source.read(bytes, 0, 2))
                        assertEquals(C.RESULT_END_OF_INPUT, source.read(bytes, 0, 2))
                        return bytes
                    } finally { source.close() }
                }
                fun refused(grant: MediaGrant, reason: SafeFailure.Reason = SafeFailure.Reason.AudioUnavailable) {
                    for (calls in listOf(null, DiscoveryCalls())) {
                        assertEquals(reason, (runCatching { sample(grant, calls) }.exceptionOrNull() as? SafeFailure)?.reason)
                    }
                }
                graph.temporaryAudio.begin(online, track.id, 4)!!.use {
                    it.append(byteArrayOf(9,8,7,6), 0, 4); assertTrue(it.finish())
                }
                graph.downloads.load(online)
                tls.reply("""{"urls":[{"trackId":7,"url":"${tls.server.url("/media/7.wav")}","expiresAt":"2030-01-01T00:00:00Z","contentType":"audio/wav","sizeBytes":4}]}""")
                tls.server.enqueue(MockResponse.Builder().body(Buffer().write(byteArrayOf(1,2,3,4))).build())
                graph.downloads.transfer(graph.downloads.claim(online, track) { true }!!)
                assertEquals(DownloadStatus.Complete, graph.downloads.state.value.rows.single().status)
                tls.reply("{}", 403) // Unexpected descriptor dispatch must fail promptly.
                val explicit = MediaGrant(online, track.id, localOnly = true)
                assertArrayEquals(byteArrayOf(2,3), sample(explicit))
                refused(MediaGrant(online, track.id, originalOnly = true))
                val audio = dir.resolve("device-downloads").walkTopDown().single { it.extension == "audio" }
                val corrupt = byteArrayOf(4,3,2,1)
                audio.writeBytes(corrupt)
                refused(explicit)
                assertEquals(DownloadStatus.Failed, graph.downloads.state.value.rows.single().status)
                assertArrayEquals(byteArrayOf(8,7), sample(MediaGrant(online, track.id)))
                session.failure(session.beginIntent(), SafeFailure.Reason.Network)
                assertTrue(session.useDeviceDownloads())
                val offline = session.capture()!!
                refused(explicit, SafeFailure.Reason.Retired)
                refused(MediaGrant(offline, track.id))
                assertArrayEquals(corrupt, audio.readBytes())
                audio.writeBytes(byteArrayOf(1,2,3,4))
                assertArrayEquals(byteArrayOf(2,3), sample(MediaGrant(offline, track.id, localOnly = true)))
                assertEquals(2, tls.server.requestCount)
            } finally { dir.deleteRecursively() }
        }
    }
}
