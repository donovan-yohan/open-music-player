package com.soundq.android.data

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit.SECONDS
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class RadioAccountRetirementTest {
    private val endpoint = ApiEndpoint.parse("https://fixture.test/api/v1")
    private val tokens = SecretTokens("access-one", "refresh-one", "A")
    private val rotated = SecretTokens("access-two", "refresh-two", "A")
    private fun signedIn(store: SessionStore = MemoryStore()) = AccountSession(endpoint, store).also {
        assertTrue(it.accept(it.beginIntent(), tokens))
    }

    // Stand-in only for the renderer/JNI CAS, not for the AccountSession producer.
    private class FrameGate : AccountSession.RadioFrameAdmission {
        private val state = AtomicInteger(0)
        val withdrawals = AtomicInteger(0)
        fun frameZero() = state.compareAndSet(0, 2)
        override fun revokeExact(): Boolean {
            withdrawals.incrementAndGet()
            return !state.compareAndSet(0, 1) && state.get() == 2
        }
    }

    @Test fun failedRefreshWithdrawsFrameBeforeTheMainObserverRuns() = runTest {
        val session = signedIn()
        val scope = session.capture()!!
        val gate = FrameGate()
        assertTrue(session.registerRadioFrame(scope, gate))
        val observed = mutableListOf<Long>()
        Dispatchers.setMain(StandardTestDispatcher(testScheduler))
        val observer = backgroundScope.observeAccountState(session) { observed.add(it.revision) }
        val io = Executors.newSingleThreadExecutor()
        try {
            testScheduler.runCurrent()
            assertEquals(listOf(scope.epoch), observed)
            val oldThread = Thread.currentThread()
            val invalidation = io.submit<Boolean> {
                session.refresh(scope) {
                    assertNotSame(oldThread, Thread.currentThread())
                    throw SafeFailure(SafeFailure.Reason.Retired)
                }
            }
            assertFalse(invalidation.get(5, SECONDS))
            assertFalse(session.current(scope))
            assertEquals(listOf(scope.epoch), observed)
            assertFalse("Old renderer could output frame zero without an observer turn", gate.frameZero())
            assertEquals(1, gate.withdrawals.get())
            testScheduler.runCurrent()
            assertEquals(listOf(scope.epoch, session.version()), observed)
        } finally {
            observer.cancel()
            Dispatchers.resetMain()
            io.shutdownNow()
        }
    }

    @Test fun localUnlockCannotRegisterOldEpochOrClearTheFreshToken() {
        val session = signedIn()
        val scope = session.capture()!!
        val old = FrameGate()
        assertTrue(session.registerRadioFrame(scope, old))
        assertTrue(session.lockLocal())
        assertFalse(old.frameZero())
        assertTrue(session.completeLocalUnlock(session.localUnlockTicket()!!))
        val freshScope = session.capture()!!
        assertEquals(scope.accountId, freshScope.accountId)
        assertNotEquals(scope.epoch, freshScope.epoch)
        assertFalse(session.registerRadioFrame(scope, FrameGate()))
        val fresh = FrameGate()
        assertTrue(session.registerRadioFrame(freshScope, fresh))
        session.unregisterRadioFrame(old)
        assertEquals(RemoteReadiness.Ready, session.radioFrameReadiness(freshScope, fresh))
        session.revoke()
        assertFalse(fresh.frameZero())
    }

    @Test fun validRotationDuringSecureSaveKeepsAlreadyRegisteredFrameAuthority() {
        val saveEntered = CountDownLatch(1)
        val releaseSave = CountDownLatch(1)
        val store = object : SessionStore {
            override fun load(endpoint: ApiEndpoint): SecretTokens? = null
            override fun save(endpoint: ApiEndpoint, tokens: SecretTokens) {
                if (tokens === rotated) {
                    saveEntered.countDown()
                    check(releaseSave.await(5, SECONDS))
                }
            }
            override fun clear() = Unit
        }
        val session = signedIn(store)
        val scope = session.capture()!!
        val gate = FrameGate()
        assertTrue(session.registerRadioFrame(scope, gate))
        val io = Executors.newSingleThreadExecutor()
        try {
            val save = io.submit<Boolean> { session.refresh(scope) { rotated } }
            assertTrue(saveEntered.await(5, SECONDS))
            assertEquals(scope.epoch, session.version())
            assertFalse(session.remoteCurrent(scope))
            assertEquals(RemoteReadiness.Saving, session.radioFrameReadiness(scope, gate))
            assertTrue(gate.frameZero())
            assertEquals(0, gate.withdrawals.get())
            releaseSave.countDown()
            assertTrue(save.get(5, SECONDS))
            assertEquals(scope.epoch, session.version())
            assertEquals(RemoteReadiness.Ready, session.radioFrameReadiness(scope, gate))
            assertEquals(rotated.access, session.access(scope))
            assertEquals(0, gate.withdrawals.get())
        } finally {
            releaseSave.countDown()
            io.shutdownNow()
        }
    }

    @Test fun failedSecureSaveWithdrawsFrameAndRetryDoesNotReviveIt() {
        val store = MemoryStore()
        val session = signedIn(store)
        val scope = session.capture()!!
        val gate = FrameGate()
        assertTrue(session.registerRadioFrame(scope, gate))
        store.fail = true
        assertFalse(session.refresh(scope) { rotated })
        assertEquals(scope.epoch, session.version())
        assertEquals(RemoteReadiness.Retired, session.radioFrameReadiness(scope, gate))
        assertFalse(gate.frameZero())
        store.fail = false
        assertTrue(session.retrySave())
        assertEquals(RemoteReadiness.Retired, session.radioFrameReadiness(scope, gate))
        assertEquals(1, gate.withdrawals.get())
    }

    @Test fun committedButUnprojectedFrameCannotReviveOnSameEpochSaveRetry() {
        val store = MemoryStore()
        val session = signedIn(store)
        val scope = session.capture()!!
        val committed = FrameGate()
        assertTrue(session.registerRadioFrame(scope, committed))
        assertTrue(committed.frameZero())
        store.fail = true
        assertFalse(session.refresh(scope) { rotated })
        assertEquals(1, committed.withdrawals.get())
        store.fail = false
        assertTrue(session.retrySave())
        assertTrue(session.remoteCurrent(scope))
        val fresh = FrameGate()
        assertTrue(session.registerRadioFrame(scope, fresh))
        assertFalse(session.takeRadioFrameProjection(scope, committed))
        assertTrue(fresh.frameZero())
        assertTrue(session.takeRadioFrameProjection(scope, fresh))
        assertFalse(session.takeRadioFrameProjection(scope, fresh))
    }

    @Test fun replacementIntentRetiresTheActualFrameBeforeDropOfOldScope() {
        val session = signedIn()
        val scope = session.capture()!!
        val gate = FrameGate()
        assertTrue(session.registerRadioFrame(scope, gate))
        assertNotNull(session.beginAuthentication())
        assertFalse(session.current(scope))
        assertFalse(gate.frameZero())
        assertEquals(1, gate.withdrawals.get())
    }
}
