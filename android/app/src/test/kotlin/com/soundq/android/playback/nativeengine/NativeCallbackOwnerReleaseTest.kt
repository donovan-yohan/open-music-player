package com.soundq.android.playback.nativeengine

import android.app.Application
import android.os.HandlerThread
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** Real owner and IO dispatch. Only the JNI replies and descriptor callbacks are synthetic. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, sdk = [28], application = Application::class)
class NativeCallbackOwnerReleaseTest {
    private val calls = Calls()
    private val owner = NativeCallbackOwner(calls, {})

    // A failed production close intentionally retains its owner. Stop only this fixture's thread.
    @After fun stopThread() {
        calls.thread.quitSafely()
        calls.thread.join(5_000)
        assertFalse(calls.thread.isAlive)
    }

    @Test fun throwingVerifiedUnloadDoesNotCreditItsSlotOrSucceedOnRetry() = runBlocking {
        val healthy = Growing()
        val closes = AtomicInteger()
        val failing = NativePlaybackSource.VerifiedFile(12, 42, "verified") {
            // A descriptor can mark itself closed before throwing. The next close would be a no-op.
            if (closes.incrementAndGet() == 1) throw IOException("descriptor close")
        }
        assertTrue(owner.loadDeck(0, healthy, 1, 1, 0, { true }))
        assertTrue(owner.loadDeck(1, failing, 2, 2, 0, { true }))
        assertEquals(NativeCallbackOwner.UnloadReceipt(false, setOf(0)), owner.unload())
        assertEquals(1, healthy.closes)
        assertEquals(1, closes.get())
        assertFalse(owner.unloadDeck(1))
        assertEquals(NativeCallbackOwner.UnloadReceipt(false, emptySet()), owner.unload())
        assertRetained(42)
        owner.close()
        assertFailedClose(42)
        assertEquals(1, closes.get())
    }

    @Test fun throwingGrowingReleaseDuringCloseCompletesFalseAndRetainsSource() = runBlocking {
        val input = Growing(failFirst = true)
        assertTrue(owner.load(input, 1, 1, 0, { true }))
        val result = runCatching { owner.close() }
        assertTrue("release not completed, close returned $result", owner.released.isDone)
        result.getOrThrow()
        assertFailedClose(input.length)
        owner.close()
        assertFailedClose(input.length)
        assertEquals(1, input.closes)
    }

    @Test fun preTransferThrowCannotTurnIntoSuccessInDeleteBorrowed() = runBlocking {
        val input = Growing(failFirst = true)
        assertFalse(owner.releaseUnborrowed(input))
        assertRetained(input.length)
        owner.close()
        assertFailedClose(input.length)
        assertEquals(1, input.closes)
    }

    @Test fun cancelledUnloadRetainsTheThrowingAttempt() = cancelDuringRelease(closeOwner = false)
    @Test fun cancelledCloseStillCompletesFalseOnReleaseFailure() = cancelDuringRelease(closeOwner = true)

    private fun cancelDuringRelease(closeOwner: Boolean) = runBlocking {
        val entered = CountDownLatch(1)
        val resume = CountDownLatch(1)
        val closes = AtomicInteger()
        val input = NativePlaybackSource.VerifiedFile(12, 42, "verified") {
            if (closes.incrementAndGet() == 1) {
                entered.countDown()
                check(resume.await(5, TimeUnit.SECONDS))
                throw IOException("descriptor close")
            }
        }
        assertTrue(owner.load(input, 1, 1, 0, { true }))
        val retirement = async(Dispatchers.Default) {
            if (closeOwner) owner.close() else owner.unloadDeck(0)
        }
        try {
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            retirement.cancel()
        } finally { resume.countDown() }
        retirement.join()
        assertTrue(retirement.isCancelled)
        if (closeOwner) assertFailedClose(input.length)
        owner.close()
        assertFailedClose(input.length)
        assertEquals(1, closes.get())
    }

    @Test fun refusedUnassignRetainsLeaseUntilWorkerDrainAndSuccessfulClose() = runBlocking {
        val input = Growing()
        var verifiedCloses = 0
        val verified = NativePlaybackSource.VerifiedFile(12, 42, "verified") { verifiedCloses++ }
        assertTrue(owner.loadDeck(0, input, 1, 1, 0, { true }))
        calls.acceptUnassign = false
        assertFalse(owner.unloadDeck(0))
        assertTrue(input.revoked)
        assertEquals(0, input.closes)
        assertRetained(input.length)
        calls.acceptUnassign = true
        calls.decoderOpen = true
        val held = async(start = CoroutineStart.UNDISPATCHED) { owner.unloadDeck(0) }
        try {
            assertTrue(calls.vacantButBusy.await(5, TimeUnit.SECONDS))
            assertRetained(input.length)
            assertEquals(0, input.closes)
        } finally { held.cancel(); held.join() }
        calls.decoderOpen = false
        assertEquals(NativeCallbackOwner.UnloadReceipt(true, setOf(0)), owner.unload())
        assertEquals(1, input.closes)
        assertTrue(owner.sourcesDrained())
        assertTrue(owner.loadDeck(0, verified, 2, 2, 0, { true }))
        owner.close()
        assertTrue(owner.released.getNow(false))
        assertEquals(1, calls.closed)
        assertEquals(1, verifiedCloses)
        assertEquals(1, input.closes)
    }

    private suspend fun assertRetained(length: Long) {
        assertFalse(owner.sourcesDrained())
        assertEquals(length, owner.retainedBytes())
    }

    private suspend fun assertFailedClose(length: Long) {
        assertEquals(1, calls.closed)
        assertTrue("missing close receipt", owner.released.isDone)
        assertFalse("uncertain close certified", owner.released.getNow(true))
        assertRetained(length)
    }

    private class Growing(private val failFirst: Boolean = false) : NativePlaybackSource.Growing(11, 73) {
        override val contentSha256: String? = null
        override val playAlongRevision: String? = null
        override fun awaitBytes(minimum: Long) = error("no decoder")
        var revoked = false
        var closes = 0
        override fun revoke() { revoked = true }
        override fun release(): Boolean {
            revoke()
            if (++closes == 1 && failFirst) throw IOException("spool close")
            return true
        }
    }

    private class Calls : NativeCallbackCalls {
        lateinit var thread: HandlerThread
        @Volatile var acceptUnassign = true
        @Volatile var decoderOpen = false
        val vacantButBusy = CountDownLatch(1)
        var closed = 0
        private val identities = LongArray(2)
        override fun open(): Long { thread = Thread.currentThread() as HandlerThread; return 1 }
        override fun load(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long) = error("not a file")
        override fun recoverOutput(handle: Long) = error("no output")
        override fun loadGrowing(handle: Long, deck: Int, input: NativePlaybackSource.Growing, identity: Long,
            generation: Long, positionMs: Long, speed: Double): Boolean { identities[deck] = identity; return true }
        override fun loadVerified(handle: Long, deck: Int, fd: Int, length: Long, identity: Long,
            generation: Long, positionMs: Long, speed: Double): Boolean { identities[deck] = identity; return true }
        override fun control(handle: Long, operation: Int, deck: Int, value: Double, eventNanos: Long): Boolean {
            if (operation != 8 || !acceptUnassign) return false
            identities[deck] = 0
            return true
        }
        override fun state(handle: Long): String = identities.joinToString(prefix = """{"error":0,"decks":[""", postfix = "]}") { id ->
            val busy = decoderOpen
            if (busy && identities[0] == 0L) vacantButBusy.countDown()
            """{"identity":$id,"generation":$id,"ready":${id != 0L},"preparing":false,"openDecoders":${if (id == 0L && !busy) 0 else 1},
                "positionMs":0,"durationMs":1000,"sourceRate":44100,"sourceFrames":44100,"playing":false,"eofCount":0,"error":0}"""
        }
        override fun close(handle: Long): Boolean { closed++; return true }
    }
}
