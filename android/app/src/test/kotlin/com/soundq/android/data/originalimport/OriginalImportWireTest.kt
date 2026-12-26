package com.soundq.android.data.originalimport

import com.soundq.android.data.*
import com.soundq.android.data.deviceaudio.*
import com.soundq.android.data.trackdetails.DetailsAction
import com.soundq.android.data.trackdetails.RemovalIssue
import com.soundq.android.data.trackdetails.TrackDetailsRepository
import java.io.File
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import kotlinx.serialization.json.*
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import mockwebserver3.SocketEffect
import okhttp3.OkHttpClient
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Real SoundQApi/OkHttp/TLS. Only the producer/fault and platform file descriptor are host fixtures. */
class OriginalImportWireTest {
    @get:Rule val temp = TemporaryFolder()

    @Test fun uploadRetiredAfterDurableWriteDoesNotBlockFreshExplicitChoice() = notSentUpload(atWire = false)

    @Test fun uploadRefusedByActualWireGuardDoesNotBlockFreshExplicitChoice() = notSentUpload(atWire = true)

    private fun notSentUpload(atWire: Boolean) = fixture().use { f ->
        var pendingChecks = 0
        val old = requireNotNull(f.repository.choose(f.scope, f.owner, f.display) {
            if (f.repository.entries(f.scope).none { it.phase == OriginalImportPhase.Unconfirmed }) true
            else ++pendingChecks == 1 && atWire
        })
        val disposition = f.repository.confirm(old)
        assertEquals(if (atWire) 2 else 1, pendingChecks)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
        f.reconstruct(writes = true)
        val fresh = f.added()
        assertNotEquals(old.intent.operation, fresh.intent.operation)
        assertEquals(OriginalImportRepository.Action.Retired, disposition)
        assertTrue(f.repository.entries(f.scope).none { it.intent.operation == old.intent.operation && it.phase in activeImportPhases })
    }

    @Test fun tcpConnectionRefusalBeforeWireDoesNotStrandThePendingUpload() = preGuardUploadFailure(tls = false)

    @Test fun untrustedTlsHandshakeBeforeWireDoesNotStrandThePendingUpload() = preGuardUploadFailure(tls = true)

    private fun preGuardUploadFailure(tls: Boolean) {
        val initialCall = AtomicReference<okhttp3.Call>()
        val terminal = AtomicReference<java.io.IOException>()
        val headers = java.util.concurrent.atomic.AtomicInteger()
        val listener = object : okhttp3.EventListener() {
            override fun callStart(call: okhttp3.Call) {
                if (call.request().method == "POST") initialCall.compareAndSet(null, call)
            }
            override fun callFailed(call: okhttp3.Call, ioe: java.io.IOException) {
                if (call.request().method == "POST") check(terminal.compareAndSet(null, ioe))
            }
            override fun requestHeadersStart(call: okhttp3.Call) {
                if (call.request().method == "POST") headers.incrementAndGet()
            }
        }
        fixture(listener, untrustedServer = tls).use { f ->
            val port = f.server.port
            if (!tls) f.server.close()
            val old = f.choice()
            val action = f.repository.confirm(old)
            val failed = requireNotNull(terminal.get())
            assertEquals(old.intent.operation.toString(), requireNotNull(initialCall.get()).request().header("Idempotency-Key"))
            assertTrue(if (tls) failed is javax.net.ssl.SSLHandshakeException else failed is java.net.ConnectException)
            assertEquals(0, headers.get())
            assertEquals(0, f.server.requestCount)
            f.restartTlsServer(port)
            f.reconstruct(writes = true)
            val fresh = f.added()
            assertNotEquals(old.intent.operation, fresh.intent.operation)
            assertEquals(OriginalImportRepository.Action.Retired, action)
            assertEquals(1, headers.get())
            assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
        }
    }

    @Test fun acceptedUploadHasRoomForMaximumTrackReceiptInNearFullJournal() = receiptCapacity(reclaimable = true)

    @Test fun uploadWithoutReceiptRoomOrReclaimableRowsNeverEnters() = receiptCapacity(reclaimable = false)

    private fun receiptCapacity(reclaimable: Boolean) = fixture().use { f ->
        val pending = OriginalImportEntry(f.choice().intent, OriginalImportPhase.Unconfirmed)
        val journal = OriginalImportJournal(f.file)
        journal.put(pending, null) { true }
        val sample = Json.parseToJsonElement(f.file.readText()).jsonObject.getValue("rows").jsonArray.single().jsonObject
        val phase = if (reclaimable) "Refused" else "Closed"
        val text = "x".repeat(500)
        val template = sample + mapOf("phase" to JsonPrimitive(phase), "title" to JsonPrimitive(text),
            "artist" to JsonPrimitive(text), "album" to JsonPrimitive(text))
        fun row(n: Int, values: Map<String, JsonElement>) = JsonObject(values + mapOf(
            "operation" to JsonPrimitive(UUID(0, n.toLong()).toString()), "sha256" to JsonPrimitive("1".repeat(64))))
        val sampleBytes = sample.toString().encodeToByteArray().size
        val rowBytes = row(1, template).toString().encodeToByteArray().size + 1
        val target = 2_000_000 - sampleBytes - 1 - 4
        fun disk(rows: List<JsonObject>) = buildJsonObject { put("version", 1); put("rows", JsonArray(rows)) }
        val count = (target - disk(emptyList()).toString().encodeToByteArray().size + 1) / rowBytes
        val rows = (1..count).map { row(it, template) }.toMutableList()
        // Leave four bytes after the actual intent would be written, not enough for a track ID.
        // Use legal two-byte characters to fill the remainder without raising the field's code point count.
        var pad = target - disk(rows).toString().encodeToByteArray().size
        for (i in 0..1) {
            val fields = listOf("title", "artist", "album").associateWith {
                val extra = minOf(pad, 500)
                pad -= extra
                JsonPrimitive("é".repeat(extra) + "x".repeat(500 - extra))
            }
            rows[i] = row(i + 1, rows[i] + fields)
        }
        assertEquals(0, pad)
        f.file.writeText(disk(rows).toString())
        assertEquals(target.toLong(), f.file.length())
        f.reconstruct(true)
        val choice = f.choice()
        val track = Long.MAX_VALUE
        f.server.enqueue(f.reply(201, f.receipt(choice.intent.operation, track = track)))
        f.server.enqueue(f.reply(200, f.membership(track = track)))
        if (reclaimable) {
            assertEquals(OriginalImportRepository.Action.Added, f.repository.confirm(choice))
            assertEquals("POST", f.next("/api/v1/library/uploads").method)
            assertEquals("GET", f.next("/api/v1/library/tracks/$track").method)
            val restored = OriginalImportJournal(f.file).apply { load() }.state.value.entry(choice.intent.operation)
            assertEquals(OriginalImportPhase.Added, restored?.phase)
            assertEquals(TrackId(track), restored?.commit?.track)
        } else {
            val before = f.file.readBytes()
            assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.confirm(choice))
            assertArrayEquals(before, f.file.readBytes())
            assertNull(f.repository.state.value.entry(choice.intent.operation))
        }
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun preRequestRetirementDuringRealCredentialSaveSettlesOnlyThatUnsentOperation() = fixture().use { f ->
        val saveStarted = java.util.concurrent.CountDownLatch(1)
        val releaseSave = java.util.concurrent.CountDownLatch(1)
        val finished = AtomicReference<Boolean>()
        val worker = Thread {
            finished.set(f.auth.refresh(f.scope) {
                SecretTokens("fixture-access", "fixture-refresh", f.account)
            })
        }
        f.beforeSave = { saveStarted.countDown(); check(releaseSave.await(5, TimeUnit.SECONDS)) }
        f.reconstruct(true, beforeUpload = { worker.start(); check(saveStarted.await(5, TimeUnit.SECONDS)) })
        val choice = f.choice()
        try {
            assertEquals(OriginalImportRepository.Action.Retired, f.repository.confirm(choice))
            assertEquals(0, f.server.requestCount)
            assertEquals(OriginalImportPhase.Unconfirmed, f.repository.state.value.entry(choice.intent.operation)?.phase)
        } finally {
            releaseSave.countDown()
            worker.join(5000)
            f.beforeSave = {}
        }
        assertEquals(true, finished.get())
        assertEquals(OriginalImportRepository.Action.Refused, f.repository.check(f.scope, choice.intent.operation) { true })
        assertEquals(OriginalImportPhase.Refused, OriginalImportJournal(f.file).apply { load() }.state.value.entry(choice.intent.operation)?.phase)
        assertEquals(0, f.server.requestCount)
        var attempted = false
        f.beforeUpload = { attempted = true }
        f.added()
        assertTrue(attempted)
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.confirm(choice))
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun exactUploadMiddleware401SettlesWithoutRefreshOrReplay() = fixture().use { f ->
        val choice = f.choice()
        f.server.enqueue(authRefusal())
        assertEquals(OriginalImportRepository.Action.Refused, f.repository.confirm(choice))
        assertEquals(choice.intent.operation.toString(), f.next("/api/v1/library/uploads").headers["Idempotency-Key"])
        assertEquals(OriginalImportPhase.Refused, OriginalImportJournal(f.file).apply { load() }.state.value.entry(choice.intent.operation)?.phase)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
        assertNotEquals(choice.intent.operation, f.added().intent.operation)
    }

    @Test fun lateCanonicalUploadRefusalCannotShadowSameAccountReplacementStatusCheck() = fixture().use { f ->
        val choice = f.choice()
        val id = choice.intent.operation
        val entered = CountDownLatch(1)
        val reply = CountDownLatch(1)
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.method to request.url.encodedPath) {
                "POST" to "/api/v1/library/uploads" -> {
                    entered.countDown(); check(reply.await(8, TimeUnit.SECONDS)); authRefusal()
                }
                "GET" to "/api/v1/library/uploads/$id" -> f.reply(200, f.receipt(id, "closed"))
                else -> f.reply(500, "{}")
            }
        }
        val submit = java.util.concurrent.FutureTask { f.repository.confirm(choice) }
        Thread(submit, "held-original-post").start()
        try {
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            assertEquals(id.toString(), f.next("/api/v1/library/uploads").headers["Idempotency-Key"])
            f.signIn(f.account)
        } finally { reply.countDown() }
        assertEquals(OriginalImportRepository.Action.Retired, submit.get(6, TimeUnit.SECONDS))
        assertEquals(OriginalImportPhase.Unconfirmed, f.repository.state.value.entry(id)?.phase)
        assertNull(f.repository.localRefusalCheck(f.scope))
        val localOnly = OriginalImportRepository.LocalRefusalCheck(f.scope, choice.intent.destination, id)
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.checkLocalRefusal(localOnly) { true })
        assertEquals(1, f.server.requestCount)
        assertEquals(OriginalImportRepository.Action.Closed, f.repository.check(f.scope, id) { true })
        assertEquals("GET", f.next("/api/v1/library/uploads/$id").method)
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.confirm(choice))
        assertEquals(2, f.server.requestCount)
    }

    @Test fun checkForcesExactRenamedRefusalAndAllowsOnlyAFreshExplicitUpload() = fixture().use { f ->
        val added = f.added()
        val unrelated = f.repository.state.value.entry(added.intent.operation)
        val failed = failRefusalSync(f, f.differentChoice())
        var failedForces = 0
        f.beforeDirectorySync = { failedForces++; throw java.io.IOException("refusal retry force unavailable") }
        assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.check(f.scope, failed.operation) { true })
        assertTrue(f.repository.state.value.rejected)
        assertArrayEquals(failed.candidate, f.file.readBytes())
        assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.check(f.scope, added.intent.operation) { true })
        assertEquals(3, f.server.requestCount)
        var forced = 0
        f.beforeDirectorySync = {
            assertTrue(f.repository.state.value.rejected)
            assertArrayEquals(failed.candidate, f.file.readBytes())
            forced++
        }
        assertEquals(OriginalImportRepository.Action.Refused, f.repository.check(f.scope, failed.operation) { true })
        assertEquals(1, failedForces)
        assertEquals(1, forced)
        assertArrayEquals(failed.candidate, f.file.readBytes())
        assertEquals(unrelated, f.repository.state.value.entry(added.intent.operation))
        assertEquals(OriginalImportPhase.Refused, f.repository.state.value.entry(failed.operation)?.phase)
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.confirm(failed.choice))
        assertEquals(3, f.server.requestCount)
        f.beforeDirectorySync = {}
        val fresh = f.differentChoice()
        assertNotEquals(failed.operation, fresh.intent.operation)
        f.server.enqueue(authRefusal())
        assertEquals(OriginalImportRepository.Action.Refused, f.repository.confirm(fresh))
        f.next("/api/v1/library/uploads").also {
            assertEquals("POST", it.method)
            assertEquals(fresh.intent.operation.toString(), it.headers["Idempotency-Key"])
        }
        assertEquals(4, f.server.requestCount)
    }

    @Test fun checkRewritesExactPredecessorWithoutPublishingPendingOrSendingStatus() = fixture().use { f ->
        val failed = failRefusalSync(f, f.choice())
        f.file.writeBytes(failed.predecessor)
        var forced = 0
        f.beforeDirectorySync = {
            assertArrayEquals(failed.candidate, f.file.readBytes())
            assertTrue(f.repository.state.value.rejected)
            if (++forced == 1) throw java.io.IOException("restored predecessor force unavailable")
        }
        assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.check(f.scope, failed.operation) { true })
        assertArrayEquals(failed.candidate, f.file.readBytes())
        assertTrue(f.repository.state.value.rejected)
        assertEquals(OriginalImportRepository.Action.Refused, f.repository.check(f.scope, failed.operation) { true })
        assertEquals(2, forced)
        assertEquals(OriginalImportPhase.Refused, OriginalImportJournal(f.file).apply { load() }.state.value.entry(failed.operation)?.phase)
        assertEquals(1, f.server.requestCount)
    }

    @Test fun explicitLibraryRemoveAfterRefusalFailureUsesItsOwnOrdinaryFenceAndOneDelete() = fixture().use { f ->
        val added = f.added()
        val failed = failRefusalSync(f, f.differentChoice())
        val track = TrackId(77)
        f.beforeDirectorySync = { throw java.io.IOException("refusal retry force unavailable") }
        assertEquals(SafeFailure.Reason.RemovalNotSent, assertThrows(SafeFailure::class.java) {
            f.api.removeLibraryTrack(f.scope, track) { true }
        }.reason)
        assertEquals(3, f.server.requestCount)
        assertArrayEquals(failed.candidate, f.file.readBytes())
        f.beforeDirectorySync = {}
        f.server.enqueue(MockResponse.Builder().code(204).build())
        assertEquals(LibraryRemovalReceipt.Confirmed, f.api.removeLibraryTrack(f.scope, track) { true }.receipt)
        assertEquals("DELETE", f.next("/api/v1/library/tracks/77").method)
        val reopened = OriginalImportJournal(f.file).apply { load() }.state.value
        assertEquals(OriginalImportPhase.Removed, reopened.entry(added.intent.operation)?.phase)
        assertNotNull(reopened.entry(added.intent.operation)?.removal)
        assertEquals(OriginalImportPhase.Refused, reopened.entry(failed.operation)?.phase)
        assertEquals(4, f.server.requestCount)
    }

    @Test fun replacementLoginCanRemoveAfterVerifiedRefusalLostItsPublisher() = verifiedRefusalAfterLoginChange(tamper = false)

    @Test fun replacementLoginCannotReloadChangedVerifiedRefusalBytes() = verifiedRefusalAfterLoginChange(tamper = true)

    private fun verifiedRefusalAfterLoginChange(tamper: Boolean) = fixture().use { f ->
        val choice = f.choice()
        val oldScope = f.scope
        lateinit var candidate: ByteArray
        f.afterRefusalReadback = {
            assertEquals(OriginalImportPhase.Unconfirmed, f.repository.state.value.entry(choice.intent.operation)?.phase)
            candidate = f.file.readBytes()
            assertEquals(OriginalImportPhase.Refused,
                OriginalImportJournal(f.file).apply { load() }.state.value.entry(choice.intent.operation)?.phase)
            f.signIn(f.account) // Same account, different epoch.
        }
        f.server.enqueue(authRefusal())
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.confirm(choice))
        assertEquals("POST", f.next("/api/v1/library/uploads").method)
        assertArrayEquals(candidate, f.file.readBytes())
        assertTrue(f.repository.state.value.rejected)
        assertTrue(f.repository.entries(oldScope).isEmpty())
        assertNull(f.repository.localRefusalCheck(f.scope))
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.confirm(choice))
        if (tamper) f.file.appendText(" ") // Still parseable, but not the verified replacement.
        val persisted = f.file.readBytes()
        f.beforeDirectorySync = { throw AssertionError("a reload of verified bytes is not a second force or write") }
        if (tamper) {
            assertEquals(SafeFailure.Reason.RemovalNotSent, assertThrows(SafeFailure::class.java) {
                f.api.removeLibraryTrack(f.scope, TrackId(91)) { true }
            }.reason)
            assertTrue(f.repository.state.value.rejected)
            assertEquals(1, f.server.requestCount)
        } else {
            f.server.enqueue(MockResponse.Builder().code(204).build())
            assertEquals(LibraryRemovalReceipt.Confirmed, f.api.removeLibraryTrack(f.scope, TrackId(91)) { true }.receipt)
            assertEquals("DELETE", f.next("/api/v1/library/tracks/91").method)
            assertEquals(2, f.server.requestCount)
            assertEquals(OriginalImportPhase.Refused, f.repository.state.value.entry(choice.intent.operation)?.phase)
            assertTrue(f.repository.entries(oldScope).isEmpty())
            assertNull(f.repository.localRefusalCheck(f.scope))
            assertTrue(f.repository.associations(f.scope).isEmpty())
        }
        assertArrayEquals(persisted, f.file.readBytes())
    }

    @Test fun detailsCloseWhileRefusalPublisherWaitsForSessionCannotPublishOrSendDelete() = fixture().use { f ->
        val failed = failRefusalSync(f, f.choice())
        val track = TrackId(77)
        val details = TrackDetailsRepository(f.api, f.library)
        f.server.enqueue(f.reply(200, f.page(added = true)))
        f.library.restore()
        assertEquals("GET", f.next("/api/v1/library").method)
        fun openDetails(): com.soundq.android.data.trackdetails.DetailsTicket {
            val route = checkNotNull(details.open(checkNotNull(f.library.captureTrack(f.library.state.value.rows.single()))))
            val detailRow = JsonObject(Json.parseToJsonElement(f.membership()).jsonObject + mapOf(
                "has_metadata_override" to JsonPrimitive(false), "mb_verified" to JsonPrimitive(false)))
            f.server.enqueue(f.reply(200, """{"tracks":[$detailRow],"total":1,"offset":0,"limit":100}"""))
            f.server.enqueue(f.reply(404, ""))
            details.load(route)
            assertEquals("GET", f.next("/api/v1/library").method)
            assertEquals("GET", f.next("/api/v1/tracks/77/analysis").method)
            return checkNotNull(details.claim(route, checkNotNull(details.state.value.detail), DetailsAction.Remove))
        }
        val command = openDetails()
        val verified = CountDownLatch(1)
        val proceed = CountDownLatch(1)
        f.afterRefusalReadback = { verified.countDown(); check(proceed.await(5, TimeUnit.SECONDS)) }
        val task = java.util.concurrent.FutureTask { details.execute(command) }
        val worker = Thread(task, "test-remove-refusal-publication").also { it.start() }
        try {
            assertTrue(verified.await(4, TimeUnit.SECONDS))
            synchronized(f.auth) {
                proceed.countDown()
                val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
                while (worker.state != Thread.State.BLOCKED && System.nanoTime() < deadline) Thread.yield()
                assertEquals(Thread.State.BLOCKED, worker.state)
                val blocked = java.lang.management.ManagementFactory.getThreadMXBean().getThreadInfo(worker.id)
                assertEquals(System.identityHashCode(f.auth), blocked.lockInfo.identityHashCode)
                assertEquals(Thread.currentThread().id, blocked.lockOwnerId)
                details.close(command.route)
            }
            task.get(4, TimeUnit.SECONDS)
            assertFalse(details.current(command.route))
            assertEquals(4, f.server.requestCount)
            assertTrue("the retired Details route must not publish the verified refusal", f.repository.state.value.rejected)
            assertArrayEquals(failed.candidate, f.file.readBytes())
        } finally { proceed.countDown(); worker.join(5_000) }

        f.afterRefusalReadback = {}
        val fresh = openDetails()
        f.server.enqueue(MockResponse.Builder().code(204).build())
        f.server.enqueue(f.reply(200, """{"tracks":[],"total":0,"offset":0,"limit":100}"""))
        f.server.enqueue(f.reply(200, f.page(added = false)))
        details.execute(fresh)
        assertEquals("DELETE", f.next("/api/v1/library/tracks/${track.value}").method)
        assertEquals("GET", f.next("/api/v1/library").method)
        assertEquals("GET", f.next("/api/v1/library").method)
        assertTrue(details.state.value.missing)
        assertEquals(OriginalImportPhase.Refused, f.repository.state.value.entry(failed.operation)?.phase)
        assertArrayEquals(failed.candidate, f.file.readBytes())
        assertEquals(9, f.server.requestCount)
    }

    @Test fun refusalRetryRejectsSupersedingValidCorruptAndAbsentBytesWithoutForcing() = fixture().use { f ->
        val failed = failRefusalSync(f, f.choice())
        var forced = 0
        f.beforeDirectorySync = { forced++ }
        val other = UUID.randomUUID()
        val valid = failed.candidate.decodeToString().replace(failed.operation.toString(), other.toString()).encodeToByteArray()
        for (bytes in listOf(valid, "not a journal".encodeToByteArray(), null)) {
            if (bytes == null) assertTrue(f.file.delete()) else f.file.writeBytes(bytes)
            if (bytes === valid) assertEquals(OriginalImportPhase.Refused,
                OriginalImportJournal(f.file).apply { load() }.state.value.entry(other)?.phase)
            assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.check(f.scope, failed.operation) { true })
            assertTrue(f.repository.state.value.rejected)
            if (bytes == null) assertFalse(f.file.exists()) else assertArrayEquals(bytes, f.file.readBytes())
        }
        assertEquals(0, forced)
        f.file.writeBytes(failed.candidate)
        assertEquals(OriginalImportRepository.Action.Refused, f.repository.check(f.scope, failed.operation) { true })
        assertEquals(1, forced)
        assertEquals(1, f.server.requestCount)
    }

    @Test fun refusalRetryRechecksBytesAndMountedAuthorityAfterDirectoryForce() = fixture().use { f ->
        val failed = failRefusalSync(f, f.choice())
        var mounted = true
        f.beforeDirectorySync = { mounted = false }
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.check(f.scope, failed.operation) { mounted })
        assertTrue(f.repository.state.value.rejected)
        mounted = true
        f.beforeDirectorySync = { f.file.writeBytes(failed.predecessor) }
        assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.check(f.scope, failed.operation) { mounted })
        assertTrue(f.repository.state.value.rejected)
        assertArrayEquals(failed.predecessor, f.file.readBytes())
        f.beforeDirectorySync = {}
        assertEquals(OriginalImportRepository.Action.Refused, f.repository.check(f.scope, failed.operation) { mounted })
        assertEquals(1, f.server.requestCount)
    }

    @Test fun foreignAccountAndReplacementLoginCannotSpendLiveRefusalWitness() = fixture().use { f ->
        val failed = failRefusalSync(f, f.choice())
        val originalScope = f.scope
        var forced = 0
        f.beforeDirectorySync = { forced++ }
        val foreign = AccountSession(ApiEndpoint.parse("https://127.0.0.1:1/api/v1"), MemoryStore())
        check(foreign.accept(foreign.beginIntent(), SecretTokens("fixture-access", "fixture-refresh", f.account)))
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.check(requireNotNull(foreign.capture()), failed.operation) { true })
        f.signIn(UUID.randomUUID().toString())
        assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.check(f.scope, failed.operation) { true })
        f.signIn(f.account)
        assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.check(f.scope, failed.operation) { true })
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.check(originalScope, failed.operation) { true })
        assertEquals(0, forced)
        assertTrue(f.repository.state.value.rejected)
        assertArrayEquals(failed.candidate, f.file.readBytes())
        assertEquals(1, f.server.requestCount)
    }

    @Test fun refusalRetryDoesNotPublishAfterReplacementLoginDuringForce() = fixture().use { f ->
        val failed = failRefusalSync(f, f.choice())
        val originalScope = f.scope
        var forced = 0
        f.beforeDirectorySync = { forced++; f.signIn(f.account) }
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.check(originalScope, failed.operation) { true })
        assertEquals(1, forced)
        assertTrue(f.repository.state.value.rejected)
        assertArrayEquals(failed.candidate, f.file.readBytes())
        assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.check(f.scope, failed.operation) { true })
        assertEquals(1, forced)
        assertEquals(1, f.server.requestCount)
    }

    @Test fun refusalRetryCanUseExplicitlyResumedOwnerAfterLocalUnlock() = fixture().use { f ->
        val failed = failRefusalSync(f, f.choice())
        val originalScope = f.scope
        assertTrue(f.auth.lockLocal())
        assertEquals(OriginalImportRepository.Action.Retired, f.repository.check(originalScope, failed.operation) { true })
        f.unlock()
        assertEquals(OriginalImportRepository.Action.Refused, f.repository.check(f.scope, failed.operation) { true })
        assertEquals(1, f.server.requestCount)
    }

    @Test fun restartedJournalWithOnlyPredecessorHasStrictPendingReceiptNotLocalRefusal() = fixture().use { f ->
        val failed = failRefusalSync(f, f.choice())
        f.file.writeBytes(failed.predecessor)
        f.reconstruct(true)
        assertEquals(OriginalImportPhase.Unconfirmed, f.repository.state.value.entry(failed.operation)?.phase)
        assertEquals(OriginalImportRepository.Action.AlreadyInProgress, f.repository.confirm(f.choice()))
        assertEquals(1, f.server.requestCount)
        f.server.enqueue(authRefusal())
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.check(f.scope, failed.operation) { true })
        assertEquals("GET", f.next("/api/v1/library/uploads/${failed.operation}").method)
        assertArrayEquals(failed.predecessor, f.file.readBytes())
        assertEquals(2, f.server.requestCount)
    }

    private class FailedRefusal(val choice: OriginalImportRepository.Choice, val predecessor: ByteArray, val candidate: ByteArray) {
        val operation get() = choice.intent.operation
    }

    private fun failRefusalSync(f: Fixture, choice: OriginalImportRepository.Choice): FailedRefusal {
        var predecessor: ByteArray? = null
        var candidate: ByteArray? = null
        f.beforeUpload = { predecessor = f.file.readBytes() }
        f.beforeDirectorySync = {
            val op = choice.intent.operation
            val renamed = OriginalImportJournal(f.file).apply { load() }.state.value.entry(op)
            if (renamed?.phase == OriginalImportPhase.Refused) {
                assertEquals(OriginalImportPhase.Unconfirmed, f.repository.state.value.entry(op)?.phase)
                candidate = f.file.readBytes()
                throw java.io.IOException("directory force after refusal rename unavailable")
            } else assertEquals(OriginalImportPhase.Unconfirmed, renamed?.phase)
        }
        try {
            f.server.enqueue(authRefusal())
            assertEquals(OriginalImportRepository.Action.StorageUnavailable, f.repository.confirm(choice))
            f.next("/api/v1/library/uploads").also {
                assertEquals("POST", it.method)
                assertEquals(choice.intent.operation.toString(), it.headers["Idempotency-Key"])
            }
            assertTrue(f.repository.state.value.rejected)
            assertNull(f.repository.state.value.entry(choice.intent.operation))
            assertEquals(OriginalImportRepository.Action.Retired, f.repository.confirm(choice))
            return FailedRefusal(choice, requireNotNull(predecessor), requireNotNull(candidate)).also {
                assertFalse(it.predecessor.contentEquals(it.candidate))
                assertArrayEquals(it.candidate, f.file.readBytes())
            }
        } finally {
            f.beforeUpload = null
            f.beforeDirectorySync = {}
        }
    }

    @Test fun upload401WithExactTextButNoMiddlewareHeadersRemainsUnknown() = fixture().use { f ->
        val choice = f.choice()
        f.server.enqueue(f.reply(401, authBody))
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.confirm(choice))
        assertEquals("POST", f.next("/api/v1/library/uploads").method)
        f.server.enqueue(authRefusal()) // The same reply to status is not POST's no-write certificate.
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.check(f.scope, choice.intent.operation) { true })
        assertEquals("GET", f.next("/api/v1/library/uploads/${choice.intent.operation}").method)
        assertEquals(OriginalImportRepository.Action.AlreadyInProgress, f.repository.confirm(f.choice()))
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    private val authBody = """{"code":"UNAUTHORIZED","message":"invalid access token"}""" + "\n"
    private fun authRefusal() = MockResponse.Builder().code(401).body(authBody)
        .setHeader("Content-Type", "text/plain; charset=utf-8").setHeader("X-Content-Type-Options", "nosniff")
        .setHeader("Cache-Control", "private, no-store").build()

    @Test fun entered204DuringRotatedCredentialSaveSettlesOnOrdinaryDetailsReload() = deleteAcrossCredentialSave()

    @Test fun entered202DuringRotatedCredentialSaveDoesNotAuthorizeLocalSettlement() = deleteAcrossCredentialSave(code = 202)

    @Test fun replacementLoginWithSameIdCannotSettle204FromRotatedCredentialSave() = deleteAcrossCredentialSave(replace = true)

    @Test fun rotatedCredentialSave204CannotSettleCorruptOrSupersedingFence() = deleteAcrossCredentialSave(replaceJournal = true)

    private fun deleteAcrossCredentialSave(code: Int = 204, replace: Boolean = false, replaceJournal: Boolean = false) = fixture().use { f ->
        val choice = f.added()
        val track = TrackId(77)
        val old = f.scope
        f.server.enqueue(f.reply(200, f.page(added = true)))
        f.library.restore()
        assertEquals("GET", f.next("/api/v1/library").method)
        fun capture() = requireNotNull(f.library.captureTrack(f.library.state.value.rows.single()))
        val details = TrackDetailsRepository(f.api, f.library)
        val oldRoute = requireNotNull(details.open(capture()))
        val detailRow = JsonObject(Json.parseToJsonElement(f.membership()).jsonObject + mapOf(
            "has_metadata_override" to JsonPrimitive(false), "mb_verified" to JsonPrimitive(false)))
        val detailPage = """{"tracks":[$detailRow],"total":1,"offset":0,"limit":100}"""
        val emptyPage = """{"tracks":[],"total":0,"offset":0,"limit":100}"""
        f.server.enqueue(f.reply(200, detailPage))
        f.server.enqueue(f.reply(404, ""))
        details.load(oldRoute)
        assertEquals("GET", f.next("/api/v1/library").method)
        assertEquals("GET", f.next("/api/v1/tracks/77/analysis").method)
        val command = requireNotNull(details.claim(oldRoute, requireNotNull(details.state.value.detail), DetailsAction.Remove))

        val entered = CountDownLatch(1)
        val reply = CountDownLatch(1)
        val saving = CountDownLatch(1)
        val save = CountDownLatch(1)
        f.beforeSave = { saving.countDown(); check(save.await(10, TimeUnit.SECONDS)) }
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.method to request.url.encodedPath) {
                "DELETE" to "/api/v1/library/tracks/77" -> {
                    entered.countDown()
                    check(reply.await(10, TimeUnit.SECONDS))
                    MockResponse.Builder().code(code).build()
                }
                "POST" to "/api/v1/auth/refresh" -> {
                    check(request.body?.utf8() == """{"refreshToken":"fixture-refresh"}""")
                    f.reply(200, """{"accessToken":"rotated-access","refreshToken":"rotated-refresh","user":{"id":"${f.account}"}}""")
                }
                "GET" to "/api/v1/library" -> when (request.headers["Authorization"]) {
                    "Bearer fixture-access" -> f.reply(401, "")
                    "Bearer rotated-access" -> f.reply(200, emptyPage)
                    else -> error("unexpected fixture credential")
                }
                else -> error("unexpected fixture request")
            }
        }
        val removal = FutureTask { details.execute(command) }
        val rotation = FutureTask { f.api.trackDetailsSnapshot(old, track) { true } }
        val removalWorker = Thread(removal)
        val rotationWorker = Thread(rotation)
        removalWorker.start()
        val witness: LibraryRemovalWitness
        val pending = try {
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            val disk = OriginalImportJournal(f.file).apply { load() }
            val operation = requireNotNull(disk.pendingRemoval(choice.intent.destination, track))
            assertNull(disk.preparedRemoval(choice.intent.destination, track))
            val observed = requireNotNull(f.api.observeLibraryRemovalFence(old, track) { it })
            witness = requireNotNull(observed.witness)
            assertEquals(operation, observed.operation)
            assertEquals(LibraryRemovalFenceStatus.Unconfirmed, observed.status)
            assertNull(f.api.retryLibraryRemovalSettlement(old, track) { true })
            rotationWorker.start() // Ordinary GET 401 -> SoundQApi.refresh -> real rotation and SessionStore.save.
            assertTrue(saving.await(5, TimeUnit.SECONDS))
            assertEquals(old.epoch, f.auth.version())
            assertFalse(f.auth.remoteCurrent(old))
            assertNull(f.auth.capture())
            val bytes = f.file.readBytes()
            details.close(oldRoute)
            val retired = details.state.value
            reply.countDown()
            removal.get(5, TimeUnit.SECONDS) // The 204 callback and command must finish while save is still held.
            assertFalse(rotation.isDone)
            assertFalse(f.auth.remoteCurrent(old))
            assertSame(retired, details.state.value)
            assertFalse(witness.settled)
            assertArrayEquals(bytes, f.file.readBytes())
            operation to bytes
        } finally {
            reply.countDown()
            save.countDown()
            removalWorker.join(5000)
            rotationWorker.join(5000)
            f.beforeSave = {}
        }
        assertNull(rotation.get(5, TimeUnit.SECONDS))
        assertEquals(old.epoch, f.auth.version())
        assertTrue(f.auth.remoteCurrent(old))
        assertEquals(f.account, f.auth.capture()?.accountId)
        val received = listOf("DELETE", "GET", "POST", "GET").map { method ->
            requireNotNull(f.server.takeRequest(2, TimeUnit.SECONDS)).also { assertEquals(method, it.method) }
        }
        assertEquals(listOf("/api/v1/library/tracks/77", "/api/v1/library", "/api/v1/auth/refresh", "/api/v1/library"),
            received.map { it.url.encodedPath })
        assertTrue(received.last().headers["Authorization"] == "Bearer rotated-access")
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS)) // Authority restoration sends no mutation or settlement.
        assertArrayEquals(pending.second, f.file.readBytes())
        if (replace) {
            f.signIn(f.account)
            assertNotEquals(old.epoch, f.scope.epoch)
            assertEquals(LibraryRemovalFenceStatus.Unconfirmed, f.api.libraryRemovalFenceStatus(f.scope, track))
            assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
        } else {
            val current = requireNotNull(f.auth.capture())
            assertNull(f.api.retryLibraryRemovalSettlement(current, track) { false })
            assertFalse(f.api.retryUnenteredLibraryRemoval(current, track) { true })
            if (replaceJournal) {
                val superseding = UUID.randomUUID()
                val replacements = listOf("{", pending.second.decodeToString().replace(pending.first.toString(), superseding.toString()))
                replacements.forEachIndexed { i, foreign ->
                    f.file.writeText(foreign)
                    val changed = OriginalImportJournal(f.file).apply { load() }
                    if (i == 0) assertTrue(changed.state.value.rejected)
                    else assertEquals(superseding, changed.pendingRemoval(choice.intent.destination, track))
                    assertNull(f.api.retryLibraryRemovalSettlement(current, track) { true })
                    assertEquals(foreign, f.file.readText())
                    assertFalse(witness.settled)
                }
                f.file.writeBytes(pending.second)
                assertEquals(pending.first, f.api.retryLibraryRemovalSettlement(current, track) { true })
            } else {
                val route = requireNotNull(details.open(capture()))
                details.load(route)
                val read = requireNotNull(f.server.takeRequest(2, TimeUnit.SECONDS))
                assertEquals("GET", read.method)
                assertEquals("/api/v1/library", read.url.encodedPath)
                assertTrue(details.state.value.missing)
                assertTrue(details.state.value.reconciled)
                assertNull(details.state.value.outcome)
                assertEquals(code != 204, details.state.value.removalBlocked)
                assertEquals(if (code == 204) null else RemovalIssue.Unconfirmed, details.state.value.removalIssue)
            }
        }
        val settled = !replace && code == 204
        assertEquals(settled, witness.settled)
        val reopened = OriginalImportJournal(f.file).apply { load() }
        assertEquals(if (settled) OriginalImportPhase.Removed else OriginalImportPhase.RemovalPending,
            reopened.state.value.entry(choice.intent.operation)?.phase)
        assertEquals(pending.first, reopened.state.value.entry(choice.intent.operation)?.removal)
        if (!settled) assertArrayEquals(pending.second, f.file.readBytes())
        assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun preparedButUnenteredFenceCannotInheritADeleteAcknowledgement() = fixture().use { f ->
        val choice = f.added()
        val track = TrackId(77)
        val prior = f.file.readBytes()
        val prepared = f.repository.prepareRemoval(f.scope, track) { true }
        val disk = OriginalImportJournal(f.file).apply { load() }
        assertEquals(prepared.operation, disk.preparedRemoval(choice.intent.destination, track))
        f.repository.receiveRemovalAcknowledgement(prepared)
        assertFalse(f.repository.confirmRemoval(prepared))
        assertEquals(LibraryRemovalFenceStatus.Unconfirmed, f.api.libraryRemovalFenceStatus(f.scope, track))
        assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
        assertTrue(f.repository.retractUnenteredRemoval(prepared))
        assertArrayEquals(prior, f.file.readBytes())
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun lockBetweenDeleteEntryAnd204RetainsOnlyExactLocalSettlement() = deleteAcrossLock(204)

    @Test fun observingNewScopeAfterUnlockBefore204DoesNotLoseItsCustody() = deleteAcrossLock(204, unlockBeforeReply = true)

    @Test fun lockedDeleteWithout204RemainsUnconfirmed() = deleteAcrossLock(202)

    @Test fun lockThenAccountReplacementCannotAdoptOld204() = deleteAcrossLock(204, replace = true)

    @Test fun locked204CannotSettleAgainstReplacedJournal() = deleteAcrossLock(204, corrupt = true)

    private fun deleteAcrossLock(code: Int, replace: Boolean = false, corrupt: Boolean = false, unlockBeforeReply: Boolean = false) = fixture().use { f ->
        val choice = f.added()
        val track = TrackId(77)
        val old = f.scope
        val held = java.util.concurrent.CountDownLatch(1)
        val release = java.util.concurrent.CountDownLatch(1)
        val error = AtomicReference<Throwable>()
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                check(request.method == "DELETE" && request.url.encodedPath == "/api/v1/library/tracks/77")
                held.countDown()
                check(release.await(5, TimeUnit.SECONDS))
                return MockResponse.Builder().code(code).build()
            }
        }
        val worker = Thread { runCatching { f.api.trackDetailsRemove(old, track) { true } }.exceptionOrNull()?.let(error::set) }
        worker.start()
        val fence = try {
            assertTrue(held.await(5, TimeUnit.SECONDS))
            val entered = OriginalImportJournal(f.file).apply { load() }
            val operation = requireNotNull(entered.pendingRemoval(choice.intent.destination, track))
            assertNull(entered.preparedRemoval(choice.intent.destination, track))
            assertTrue(f.auth.lockLocal())
            if (unlockBeforeReply) {
                f.unlock()
                assertEquals(LibraryRemovalFenceStatus.Unconfirmed, f.api.libraryRemovalFenceStatus(f.scope, track))
                assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
            }
            operation
        } finally { release.countDown(); worker.join(5000) }
        assertFalse(worker.isAlive)
        assertEquals(SafeFailure.Reason.Retired, (error.get() as? SafeFailure)?.reason)
        if (replace) {
            f.signIn("2dc91581-2795-4d0a-b87d-25dbc35c8fc0")
            assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
            f.signIn(f.account) // Equal identity does not confer continuation of a retired login.
        } else if (!unlockBeforeReply) f.unlock()
        val bytes = f.file.readBytes()
        if (corrupt) f.file.appendText(" ") // Even another parseable snapshot is not our custody.
        if (code == 204 && !replace) {
            assertEquals(LibraryRemovalFenceStatus.ConfirmedLocalSettleFailed, f.api.libraryRemovalFenceStatus(f.scope, track))
            assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { false })
            if (corrupt) {
                val foreign = f.file.readBytes()
                assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
                assertArrayEquals(foreign, f.file.readBytes())
                val superseding = UUID.randomUUID()
                f.file.writeText(bytes.decodeToString().replace(fence.toString(), superseding.toString()))
                assertEquals(superseding, OriginalImportJournal(f.file).apply { load() }.pendingRemoval(choice.intent.destination, track))
                val newer = f.file.readBytes()
                assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
                assertArrayEquals(newer, f.file.readBytes())
                f.file.writeBytes(bytes)
            }
            assertEquals(fence, f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
            assertEquals(OriginalImportPhase.Removed, OriginalImportJournal(f.file).apply { load() }.state.value.entry(choice.intent.operation)?.phase)
        } else {
            assertEquals(LibraryRemovalFenceStatus.Unconfirmed, f.api.libraryRemovalFenceStatus(f.scope, track))
            assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
            assertArrayEquals(bytes, f.file.readBytes())
        }
        assertNull(f.api.retryLibraryRemovalSettlement(f.scope, track) { true })
        assertEquals("DELETE", f.next("/api/v1/library/tracks/77").method)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun canonicalDelete401RetractsOnlyExactFenceWithoutRefreshOrReplay() = deleteRefusal(401, canonical = true)

    @Test fun noncanonicalDelete401KeepsFence() = deleteRefusal(401, canonical = false)

    @Test fun delete503KeepsFenceAndDoesNotReplayDespiteRetryAfter() = deleteRefusal(503, canonical = false)

    private fun deleteRefusal(code: Int, canonical: Boolean) = fixture().use { f ->
        val choice = f.added()
        val track = TrackId(77)
        val before = f.repository.entries(f.scope).single()
        f.server.enqueue(MockResponse.Builder().code(code)
            .setHeader("Content-Type", "text/plain; charset=utf-8").setHeader("X-Content-Type-Options", "nosniff")
            .setHeader("Retry-After", "0")
            .body(if (canonical) """{"code":"TOKEN_EXPIRED","message":"access token has expired"}""" + "\n" else "other").build())
        val error = assertThrows(SafeFailure::class.java) { f.api.trackDetailsRemove(f.scope, track) { true } }
        assertEquals("DELETE", f.next("/api/v1/library/tracks/77").method)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
        assertTrue(f.repository.admitExplicitOriginal(f.scope, track, choice.intent.operation.toString()).isEmpty())
        if (canonical) {
            assertEquals(SafeFailure.Reason.Refused, error.reason)
            assertEquals(before, f.repository.entries(f.scope).single())
            f.server.enqueue(f.reply(200, f.membership()))
            assertEquals(choice.intent, f.repository.admitOnlinePlayback(f.scope, track).single().intent)
            assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
            f.server.enqueue(MockResponse.Builder().code(204).build())
            assertEquals(LibraryRemovalReceipt.Confirmed, f.api.trackDetailsRemove(f.scope, track) { true })
            assertEquals("DELETE", f.next("/api/v1/library/tracks/77").method)
        } else {
            assertEquals(SafeFailure.Reason.RemovalUnconfirmed, error.reason)
            assertEquals(OriginalImportPhase.RemovalPending, f.repository.entries(f.scope).single().phase)
        }
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun deleteWhileUploadTargetUnknownFencesLateDedupeAckAndStalePositive() = fixture().use { f ->
        val choice = f.choice()
        val uploadHeld = java.util.concurrent.CountDownLatch(1)
        val uploadRelease = java.util.concurrent.CountDownLatch(1)
        val deleteHeld = java.util.concurrent.CountDownLatch(1)
        val deleteRelease = java.util.concurrent.CountDownLatch(1)
        val uploadSettledOrReadHeld = java.util.concurrent.CountDownLatch(1)
        val readRelease = java.util.concurrent.CountDownLatch(1)
        val track = TrackId(77)
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.method to request.url.encodedPath) {
                "POST" to "/api/v1/library/uploads" -> {
                    uploadHeld.countDown(); check(uploadRelease.await(10, TimeUnit.SECONDS))
                    f.reply(200, f.receipt(choice.intent.operation))
                }
                "DELETE" to "/api/v1/library/tracks/77" -> {
                    deleteHeld.countDown(); check(deleteRelease.await(10, TimeUnit.SECONDS))
                    MockResponse.Builder().code(204).build()
                }
                "GET" to "/api/v1/library/tracks/77" -> {
                    val stale = f.membership()
                    uploadSettledOrReadHeld.countDown(); check(readRelease.await(10, TimeUnit.SECONDS))
                    f.reply(200, stale)
                }
                else -> f.reply(500, "{}")
            }
        }
        val pool = java.util.concurrent.Executors.newFixedThreadPool(2)
        try {
            val upload = pool.submit<OriginalImportRepository.Action> {
                try { f.repository.confirm(choice) } finally { uploadSettledOrReadHeld.countDown() }
            }
            assertTrue(uploadHeld.await(5, TimeUnit.SECONDS))
            assertEquals(OriginalImportPhase.Unconfirmed, f.repository.entries(f.scope).single().phase)
            val remove = pool.submit<LibraryRemovalReceipt> { f.api.trackDetailsRemove(f.scope, track) { true } }
            assertTrue(deleteHeld.await(5, TimeUnit.SECONDS))
            uploadRelease.countDown()
            assertTrue(uploadSettledOrReadHeld.await(5, TimeUnit.SECONDS))
            deleteRelease.countDown()
            assertEquals(LibraryRemovalReceipt.Confirmed, remove.get(5, TimeUnit.SECONDS))
            readRelease.countDown()
            assertNotEquals(OriginalImportRepository.Action.Added, upload.get(5, TimeUnit.SECONDS))
            assertEquals(OriginalImportPhase.Removed, f.repository.entries(f.scope).single().phase)
            assertTrue(f.repository.admitExplicitOriginal(f.scope, track, choice.intent.operation.toString()).isEmpty())
            f.reconstruct(writes = true)
            assertTrue(f.repository.admitOnlinePlayback(f.scope, track).isEmpty())
            val posted = f.next("/api/v1/library/uploads")
            assertEquals(choice.intent.operation.toString(), posted.headers["Idempotency-Key"])
            assertEquals("DELETE", f.next("/api/v1/library/tracks/77").method)
            assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
        } finally {
            uploadRelease.countDown(); deleteRelease.countDown(); readRelease.countDown()
            pool.shutdownNow(); pool.awaitTermination(10, TimeUnit.SECONDS)
        }
    }

    @Test fun coldStatusAfterDelete204CannotAdoptItsSameIdReadd() = fixture().use { f ->
        val choice = f.choice()
        val track = TrackId(77)
        val op = choice.intent.operation
        f.server.enqueue(MockResponse.Builder().onResponseStart(SocketEffect.CloseSocket()).build())
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.confirm(choice))
        assertEquals("POST", f.next("/api/v1/library/uploads").method)
        f.server.enqueue(MockResponse.Builder().code(204).build())
        assertEquals(LibraryRemovalReceipt.Confirmed, f.api.trackDetailsRemove(f.scope, track) { true })
        assertEquals("DELETE", f.next("/api/v1/library/tracks/77").method)
        f.reconstruct(writes = true)
        assertEquals(OriginalImportPhase.Unconfirmed, f.repository.entries(f.scope).single().phase)
        f.server.enqueue(f.reply(200, f.receipt(op)))
        f.server.enqueue(f.reply(200, f.membership())) // identical authoritative member would be returned after external re-add
        assertEquals(OriginalImportRepository.Action.Absent, f.repository.check(f.scope, op) { true })
        assertEquals("GET", f.next("/api/v1/library/uploads/$op").method)
        assertEquals(OriginalImportPhase.Removed, f.repository.entries(f.scope).single().phase)
        assertTrue(f.repository.admitOnlinePlayback(f.scope, track).isEmpty())
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun freshImportReclaimsOnlyNoCommitRowsAtJournalRowLimit() = capacity(dense = false)

    @Test fun freshImportReclaimsOnlyNoCommitRowsAtJournalByteLimit() = capacity(dense = true)

    private fun capacity(dense: Boolean) = fixture().use { f ->
        val keep = f.seedCapacity(dense)
        f.reconstruct(writes = true)
        val new = f.added()
        assertNotEquals(keep.intent.operation, new.intent.operation)
        assertEquals(keep, OriginalImportJournal(f.file).apply { load() }.state.value.entry(keep.intent.operation))
        assertEquals(2, f.repository.entries(f.scope).size)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun unresolvedDurableRemovalBlocksDifferentUploadInLiveReopenedAndReenteredOwner() = fixture().use { f ->
        f.added()
        val entered = java.util.concurrent.CountDownLatch(1)
        val release = java.util.concurrent.CountDownLatch(1)
        val uploadAttempts = java.util.concurrent.atomic.AtomicInteger()
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.method to request.url.encodedPath) {
                "DELETE" to "/api/v1/library/tracks/77" -> {
                    entered.countDown(); check(release.await(6, TimeUnit.SECONDS))
                    MockResponse.Builder().onResponseStart(SocketEffect.CloseSocket()).build()
                }
                "POST" to "/api/v1/library/uploads" -> {
                    uploadAttempts.incrementAndGet()
                    f.reply(400, """{"code":"INVALID_UPLOAD"}""")
                }
                else -> f.reply(500, "{}")
            }
        }
        val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
        try {
            val removed = pool.submit<SafeFailure> { assertThrows(SafeFailure::class.java) { f.api.trackDetailsRemove(f.scope, TrackId(77)) { true } } }
            assertTrue(entered.await(4, TimeUnit.SECONDS))
            assertEquals(OriginalImportRepository.Action.AlreadyInProgress, f.repository.confirm(f.differentChoice()))
            release.countDown()
            assertEquals(SafeFailure.Reason.RemovalUnconfirmed, removed.get(5, TimeUnit.SECONDS).reason)
            assertEquals("DELETE", f.next("/api/v1/library/tracks/77").method)
            val pending = f.file.readBytes()
            val afterLoss = f.repository.confirm(f.differentChoice())
            f.reconstruct(writes = true)
            val afterReopen = f.repository.confirm(f.differentChoice())
            f.signIn("852115de-5f05-4072-b69f-391b1fce7914")
            // Different authenticated owner proceeds through the actual upload wire on the same endpoint.
            assertEquals(OriginalImportRepository.Action.Refused, f.repository.confirm(f.differentChoice()))
            f.signIn(f.account)
            val afterReentry = f.repository.confirm(f.differentChoice())
            assertEquals(listOf(OriginalImportRepository.Action.AlreadyInProgress, OriginalImportRepository.Action.AlreadyInProgress,
                OriginalImportRepository.Action.AlreadyInProgress), listOf(afterLoss, afterReopen, afterReentry))
            assertEquals(1, uploadAttempts.get())
            assertEquals("POST", f.next("/api/v1/library/uploads").method)
            val beforeEntry = OriginalImportJournal(f.file).apply { load() }.state.value.rows.first { it.intent.destination.account == f.account }
            val pendingRow = Json.parseToJsonElement(pending.decodeToString()).jsonObject.getValue("rows").jsonArray.single().jsonObject
            assertEquals(pendingRow.getValue("removal").jsonPrimitive.content, beforeEntry.removal.toString())
            assertEquals(OriginalImportPhase.RemovalPending, beforeEntry.phase)
            assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
        } finally { release.countDown(); pool.shutdownNow(); pool.awaitTermination(6, TimeUnit.SECONDS) }
    }

    @Test fun deliberateUploadCanEnterAfterOnlyTheExactPreparedFenceIsCleanedUp() = fixture().use { f ->
        f.added()
        val dir = requireNotNull(f.file.parentFile).toPath()
        val writable = java.nio.file.Files.getPosixFilePermissions(dir)
        try {
            val error = assertThrows(SafeFailure::class.java) {
                f.api.trackDetailsRemove(f.scope, TrackId(77)) {
                    if (f.repository.entries(f.scope).single().phase == OriginalImportPhase.RemovalPending) {
                        java.nio.file.Files.setPosixFilePermissions(dir, java.nio.file.attribute.PosixFilePermissions.fromString("r-x------"))
                        false
                    } else true
                }
            }
            assertEquals(SafeFailure.Reason.RemovalNotSentLocalCleanupFailed, error.reason)
            assertEquals(OriginalImportRepository.Action.AlreadyInProgress, f.repository.confirm(f.differentChoice()))
            assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
        } finally { java.nio.file.Files.setPosixFilePermissions(dir, writable) }
        f.reconstruct(writes = true)
        assertNotNull(f.api.retryLibraryRemovalSettlement(f.scope, TrackId(77)) { true })
        assertEquals(OriginalImportPhase.Added, f.repository.entries(f.scope).single().phase)
        val after = f.differentChoice()
        f.server.enqueue(f.reply(400, """{"code":"INVALID_UPLOAD"}"""))
        assertEquals(OriginalImportRepository.Action.Refused, f.repository.confirm(after))
        val post = f.next("/api/v1/library/uploads")
        assertEquals("POST", post.method)
        assertEquals(after.intent.operation.toString(), post.headers["Idempotency-Key"])
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun alreadyEnteredRecoveryOfDifferentTrackDoesNotReleaseDetachedUncertainDeleteFence() = fixture().use { f ->
        val uploadB = f.choice()
        val statusPath = "/api/v1/library/uploads/${uploadB.intent.operation}"
        val statusEntered = java.util.concurrent.CountDownLatch(1)
        val releaseStatus = java.util.concurrent.CountDownLatch(1)
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.method to request.url.encodedPath) {
                "POST" to "/api/v1/library/uploads", "DELETE" to "/api/v1/library/tracks/77" ->
                    MockResponse.Builder().onResponseStart(SocketEffect.CloseSocket()).build()
                "GET" to statusPath -> {
                    statusEntered.countDown(); check(releaseStatus.await(8, TimeUnit.SECONDS))
                    f.reply(200, JsonObject(Json.parseToJsonElement(f.receipt(uploadB.intent.operation)).jsonObject +
                        ("track_id" to JsonPrimitive(88))).toString())
                }
                "GET" to "/api/v1/library/tracks/88" -> f.reply(200, f.membership(track = 88))
                else -> f.reply(500, "{}")
            }
        }
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.confirm(uploadB))
        assertEquals("POST", f.next("/api/v1/library/uploads").method)
        f.reconstruct(writes = true)
        val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
        try {
            val recovery = pool.submit<OriginalImportRepository.Action> { f.repository.check(f.scope, uploadB.intent.operation) { true } }
            assertTrue(statusEntered.await(4, TimeUnit.SECONDS))
            assertEquals("GET", f.next(statusPath).method)
            assertEquals(SafeFailure.Reason.RemovalUnconfirmed, assertThrows(SafeFailure::class.java) {
                f.api.trackDetailsRemove(f.scope, TrackId(77)) { true }
            }.reason)
            assertEquals("DELETE", f.next("/api/v1/library/tracks/77").method)
            releaseStatus.countDown()
            assertEquals(OriginalImportRepository.Action.Added, recovery.get(5, TimeUnit.SECONDS))
            assertEquals("GET", f.next("/api/v1/library/tracks/88").method)
            f.reconstruct(writes = true)
            assertEquals(TrackId(88), f.repository.entries(f.scope).single().commit?.track)
            assertEquals(LibraryRemovalFenceStatus.Unconfirmed, f.api.libraryRemovalFenceStatus(f.scope, TrackId(77)))
            val fenced = f.file.readBytes()
            assertEquals(OriginalImportRepository.Action.AlreadyInProgress, f.repository.confirm(f.differentChoice()))
            assertArrayEquals(fenced, f.file.readBytes())
            assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
        } finally { releaseStatus.countDown(); pool.shutdownNow(); pool.awaitTermination(8, TimeUnit.SECONDS) }
    }

    @Test fun mutatingStatusIsWithheldAfterAnOverlappingUncertainDelete() = statusRemoveOverlap(atGuard = false)

    @Test fun mutatingStatusRechecksAtActualGuardAfterAnOverlappingUncertainDelete() = statusRemoveOverlap(atGuard = true)

    private fun statusRemoveOverlap(atGuard: Boolean) {
        val holdCall = java.util.concurrent.atomic.AtomicBoolean(false)
        val started = java.util.concurrent.CountDownLatch(1)
        val release = java.util.concurrent.CountDownLatch(1)
        fun isStatus(call: okhttp3.Call) = call.request().method == "GET" && call.request().url.encodedPath.startsWith("/api/v1/library/uploads/")
        val headers = java.util.concurrent.atomic.AtomicInteger()
        val listener = object : okhttp3.EventListener() {
            override fun callStart(call: okhttp3.Call) {
                if (isStatus(call) && holdCall.get()) { started.countDown(); check(release.await(8, TimeUnit.SECONDS)) }
            }
            override fun requestHeadersStart(call: okhttp3.Call) { if (isStatus(call)) headers.incrementAndGet() }
        }
        fixture(listener).use { f ->
            val choice = f.choice()
            val statusPath = "/api/v1/library/uploads/${choice.intent.operation}"
            f.server.dispatcher = object : Dispatcher() {
                override fun dispatch(request: RecordedRequest): MockResponse = when (request.method to request.url.encodedPath) {
                    "POST" to "/api/v1/library/uploads", "DELETE" to "/api/v1/library/tracks/77" ->
                        MockResponse.Builder().onResponseStart(SocketEffect.CloseSocket()).build()
                    "GET" to statusPath -> f.reply(200, f.receipt(choice.intent.operation, status = "pending"))
                    else -> f.reply(500, "{}")
                }
            }
            assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.confirm(choice))
            assertEquals("POST", f.next("/api/v1/library/uploads").method)
            fun checkStatus() = f.repository.check(f.scope, choice.intent.operation) { true }
            assertEquals(OriginalImportRepository.Action.Unconfirmed, checkStatus())
            assertEquals("GET", f.next(statusPath).method)
            assertEquals(1, headers.get())
            fun loseDelete() {
                assertEquals(SafeFailure.Reason.RemovalUnconfirmed, assertThrows(SafeFailure::class.java) {
                    f.api.trackDetailsRemove(f.scope, TrackId(77)) { true }
                }.reason)
                assertEquals("DELETE", f.next("/api/v1/library/tracks/77").method)
            }
            val pool = java.util.concurrent.Executors.newSingleThreadExecutor()
            try {
                if (atGuard) {
                    holdCall.set(true)
                    val check = pool.submit<OriginalImportRepository.Action> { checkStatus() }
                    assertTrue(started.await(4, TimeUnit.SECONDS))
                    loseDelete()
                    release.countDown()
                    assertEquals(OriginalImportRepository.Action.Unconfirmed, check.get(5, TimeUnit.SECONDS))
                } else {
                    loseDelete()
                    f.reconstruct(writes = true)
                    assertEquals(OriginalImportRepository.Action.RemovalUnconfirmed, checkStatus())
                }
                assertEquals(1, headers.get())
                assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
                assertEquals(OriginalImportPhase.Unconfirmed, f.repository.entries(f.scope).single().phase)
            } finally { release.countDown(); pool.shutdownNow(); pool.awaitTermination(8, TimeUnit.SECONDS) }
        }
    }

    @Test fun effectiveTextChangesWithoutRetiringExactOriginalProof() = fixture().use { f ->
        val choice = f.choice()
        val track = TrackId(77)
        val op = choice.intent.operation
        val edited = f.membership().replace("Accepted title", "Edited title")
        f.server.enqueue(f.reply(201, f.receipt(op)))
        f.server.enqueue(f.reply(200, edited))
        assertEquals(OriginalImportRepository.Action.Added, f.repository.confirm(choice))
        assertEquals("POST", f.next("/api/v1/library/uploads").method)
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        val binding = f.repository.admitExplicitOriginal(f.scope, track, op.toString()).single()
        assertEquals("Edited title", binding.membership.display.title)
        f.server.enqueue(f.reply(200, edited.replace("Edited title", "Edited again")))
        assertEquals("Edited again", f.repository.admitOnlinePlayback(f.scope, track).single().membership.display.title)
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        assertTrue("the continuously verified decoder lease must still own the same audio", f.repository.owns(f.scope, binding))
        f.reconstruct(writes = true)
        assertEquals(f.display, f.repository.entries(f.scope).single().intent.display)
        assertTrue(f.repository.admitExplicitOriginal(f.scope, track, op.toString()).isEmpty())
        f.server.enqueue(f.reply(200, edited))
        assertEquals("Edited title", f.repository.admitOnlinePlayback(f.scope, track).single().membership.display.title)
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun responseLostAfterBodyRecoversSameUuidAndCurrentLibraryWithoutReplay() = fixture().use { f ->
        val committed = AtomicReference<UUID>()
        f.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse = when (request.method to request.url.encodedPath) {
                "POST" to "/api/v1/library/uploads" -> {
                    val id = UUID.fromString(request.headers["Idempotency-Key"]!!)
                    check(committed.compareAndSet(null, id))
                    MockResponse.Builder().onResponseStart(SocketEffect.CloseSocket()).build()
                }
                "GET" to "/api/v1/library/uploads/${committed.get()}" -> f.reply(200, f.receipt(requireNotNull(committed.get())))
                "GET" to "/api/v1/library/tracks/77" -> f.reply(200, f.membership())
                "GET" to "/api/v1/library" -> f.reply(200, f.page(committed.get() != null))
                else -> f.reply(500, "{}")
            }
        }
        f.library.refine(LibraryQuery(text = "Accepted", liked = true))
        assertEquals("GET", f.next("/api/v1/library").method)
        assertTrue(f.library.state.value.rows.isEmpty())
        val choice = f.choice()
        assertEquals(0, f.repository.entries(f.scope).size)
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.confirm(choice))
        assertEquals(choice.intent.operation, committed.get())
        assertTrue(f.repository.associations(f.scope).isEmpty())
        f.reconstruct(writes = false)
        assertNull(f.repository.choose(f.scope, f.owner, f.display) { true })
        assertEquals(OriginalImportRepository.Action.Added, f.repository.check(f.scope, choice.intent.operation) { true })
        val upload = f.next("/api/v1/library/uploads")
        assertEquals("POST", upload.method)
        assertEquals(listOf(choice.intent.operation.toString()), upload.headers.values("Idempotency-Key"))
        f.assertAllowedMultipart(upload)
        assertEquals("GET", f.next("/api/v1/library/uploads/${choice.intent.operation}").method)
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        val ordinary = f.next("/api/v1/library")
        assertEquals("GET", ordinary.method)
        assertEquals("Accepted", ordinary.url.queryParameter("q"))
        assertEquals("true", ordinary.url.queryParameter("liked"))
        assertEquals("Accepted", f.library.state.value.query.text)
        assertEquals(TrackId(77), f.library.state.value.rows.single().id)
        assertEquals(f.display, f.repository.associations(f.scope).single().membership.display)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun definitiveAckCannotMakeAnAliasWithoutExactAccountTrackHashAndLength() = fixture().use { f ->
        val choice = f.choice()
        f.server.enqueue(f.reply(201, f.receipt(choice.intent.operation)))
        f.server.enqueue(f.reply(200, f.membership(account = "852115de-5f05-4072-b69f-391b1fce7914")))
        assertEquals(OriginalImportRepository.Action.ReadbackRequired, f.repository.confirm(choice))
        assertEquals("POST", f.next("/api/v1/library/uploads").method)
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        for (mismatch in listOf(f.membership(track = 78), f.membership(hash = "5".repeat(64)), f.membership(length = f.bytes.size + 1))) {
            f.server.enqueue(f.reply(200, mismatch))
            assertEquals(OriginalImportRepository.Action.ReadbackRequired, f.repository.check(f.scope, choice.intent.operation) { true })
            assertTrue(f.repository.associations(f.scope).isEmpty())
            assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        }
        f.server.enqueue(f.reply(200, f.membership()))
        assertEquals(OriginalImportRepository.Action.Added, f.repository.check(f.scope, choice.intent.operation) { true })
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        assertEquals(1, f.repository.associations(f.scope).size)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun uploadNeverFollowsRedirectOrRefreshesAfter401AndGenericFailureStaysUnknown() {
        for (status in listOf(401, 503, 307, 408)) fixture().use { f ->
            val choice = f.choice()
            f.server.enqueue(f.reply(status, "{\"code\":\"UPLOAD_UNAVAILABLE\"}", location = f.endpoint.identity + "/redirect-trap"))
            assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.confirm(choice))
            val request = f.next("/api/v1/library/uploads")
            assertEquals("POST", request.method)
            assertEquals(choice.intent.operation.toString(), request.headers["Idempotency-Key"])
            assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
            assertEquals(OriginalImportRepository.Action.AlreadyInProgress, f.repository.confirm(f.choice()))
        }
    }

    @Test fun statusNotFoundAndClosedNeverMintAnotherPost() = fixture().use { f ->
        val choice = f.choice()
        f.server.enqueue(f.reply(202, f.receipt(choice.intent.operation, status = "pending")))
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.confirm(choice))
        assertEquals("POST", f.next("/api/v1/library/uploads").method)
        f.server.enqueue(f.reply(404, "{\"code\":\"NOT_FOUND\",\"message\":\"Not found\"}"))
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.check(f.scope, choice.intent.operation) { true })
        assertEquals("GET", f.next("/api/v1/library/uploads/${choice.intent.operation}").method)
        assertEquals(OriginalImportRepository.Action.AlreadyInProgress, f.repository.confirm(f.choice()))
        f.server.enqueue(f.reply(200, f.receipt(choice.intent.operation, status = "closed")))
        assertEquals(OriginalImportRepository.Action.Closed, f.repository.check(f.scope, choice.intent.operation) { true })
        assertEquals("GET", f.next("/api/v1/library/uploads/${choice.intent.operation}").method)
        f.reconstruct(writes = true)
        assertEquals(OriginalImportRepository.Action.Closed, f.repository.confirm(f.choice()))
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun historicalCommitAndConfirmedAbsentMembershipCannotResurrectAnUpload() = fixture().use { f ->
        val choice = f.choice()
        f.server.enqueue(f.reply(200, f.receipt(choice.intent.operation)))
        f.server.enqueue(f.reply(404, "{\"code\":\"NOT_FOUND\",\"message\":\"Not found\"}"))
        assertEquals(OriginalImportRepository.Action.Absent, f.repository.confirm(choice))
        assertEquals("POST", f.next("/api/v1/library/uploads").method)
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        f.reconstruct(writes = true)
        assertTrue(f.repository.associations(f.scope).isEmpty())
        assertEquals(OriginalImportRepository.Action.Absent, f.repository.confirm(f.choice()))
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun overBudgetEncodedManifestNeverCreatesAnOperationOrARequest() = fixture().use { f ->
        val escaped = "a" + "\u0001".repeat(498) + "z"
        assertNull(f.repository.choose(f.scope, f.owner, ImportDisplay(escaped, escaped, escaped)) { true })
        assertTrue(f.repository.entries(f.scope).isEmpty())
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
        assertNotNull(f.choice())
    }

    @Test fun historicalReceiptCannotAuthorizeUntilFreshExactMembershipAndAbsenceStaysRetired() = fixture().use { f ->
        val choice = f.added()
        val op = choice.intent.operation
        f.reconstruct(writes = true)
        assertTrue("journal restore must not grant membership", f.repository.associations(f.scope).isEmpty())
        f.server.enqueue(f.reply(503, "{\"code\":\"UPLOAD_UNAVAILABLE\"}"))
        assertEquals(OriginalImportRepository.Action.ReadbackRequired, f.repository.check(f.scope, op) { true })
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        assertEquals(OriginalImportPhase.Added, f.repository.entries(f.scope).single().phase)
        f.server.enqueue(f.reply(200, f.membership()))
        assertEquals(OriginalImportRepository.Action.Added, f.repository.check(f.scope, op) { true })
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        assertNotNull(f.repository.playbackTrack(f.scope, TrackId(77), op.toString()))
        f.server.enqueue(f.reply(404, "{\"code\":\"NOT_FOUND\"}"))
        assertEquals(OriginalImportRepository.Action.Absent, f.repository.check(f.scope, op) { true })
        assertEquals("GET", f.next("/api/v1/library/tracks/77").method)
        f.reconstruct(writes = true)
        assertEquals(OriginalImportPhase.Removed, f.repository.entries(f.scope).single().phase)
        assertEquals(choice.intent, f.repository.entries(f.scope).single().intent)
        assertNull(f.repository.playbackTrack(f.scope, TrackId(77), op.toString()))
        assertEquals(OriginalImportRepository.Action.Absent, f.repository.confirm(f.choice()))
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun fixtureToDefaultKeepsReceiptButDisablesProjectionAndExplicitBorrowing() = fixture().use { f ->
        val choice = f.added()
        val op = choice.intent.operation.toString()
        f.reconstruct(writes = null)
        assertEquals(choice.intent, f.repository.entries(f.scope).single().intent)
        assertFalse(f.repository.ready(f.scope))
        assertTrue(f.repository.associations(f.scope).isEmpty())
        assertNull(f.repository.playbackTrack(f.scope, TrackId(77), op))
        var alternate = 0
        fun acquire(explicit: String?) = originalPlayback(choice.intent.destination, TrackId(77), explicit, false,
            { f.repository.associations(f.scope) }, { true }, { "borrowed" }, { alternate++; "ordinary" })
        assertTrue(runCatching { acquire(op) }.exceptionOrNull() is SafeFailure)
        assertEquals(0, alternate)
        assertEquals("ordinary", acquire(null))
        assertEquals(1, alternate)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    @Test fun acknowledgedClickSnapshotSurvivesNewApplyAndLostAckWithoutReplaying() = fixture().use { f ->
        val original = DeviceAudio((f.owner.key as HistoryKey.Device).id, ProviderObjectId("media", "synthetic"),
            f.owner.revision, f.owner.incarnation, OriginalMetadata("Owned.mp3", "Original", "Tag artist", "Tag album"),
            13000L, emptyList())
        val accepted = original.copy(displayOverride = LocalDisplayOverride(4, LocalDisplayText(f.display.title, f.display.artist, f.display.album)))
        val capture = requireNotNull(com.soundq.android.product.captureOriginalImportDisplay(f.owner, accepted))
        val choice = requireNotNull(f.repository.choose(f.scope, capture.source, capture.text, capture.overrideRevision) { true })
        val later = requireNotNull(com.soundq.android.product.captureOriginalImportDisplay(f.owner, accepted.copy(
            displayOverride = LocalDisplayOverride(5, LocalDisplayText("Later title", "Later artist", "Later album")))))
        assertEquals(capture.source, later.source)
        assertEquals(5L, later.overrideRevision)
        assertNotEquals(capture.text, later.text)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))

        val op = choice.intent.operation
        f.server.enqueue(MockResponse.Builder().onResponseStart(mockwebserver3.SocketEffect.CloseSocket()).build())
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.confirm(choice))
        val post = f.next("/api/v1/library/uploads")
        assertEquals("POST", post.method)
        assertEquals(op.toString(), post.headers["Idempotency-Key"])
        f.assertAllowedMultipart(post)

        f.reconstruct(writes = true)
        assertEquals(choice.intent, f.repository.entries(f.scope).single().intent)
        assertEquals(4L, f.repository.entries(f.scope).single().intent.overrideRevision)
        val path = "/api/v1/library/uploads/$op"
        f.server.enqueue(f.reply(404, "{\"code\":\"NOT_FOUND\"}"))
        assertEquals(OriginalImportRepository.Action.Unconfirmed, f.repository.check(f.scope, op) { true })
        assertEquals("GET", f.next(path).method)
        fun laterChoice() = requireNotNull(f.repository.choose(f.scope, later.source, later.text, later.overrideRevision) { true })
        assertEquals(OriginalImportRepository.Action.AlreadyInProgress, f.repository.confirm(laterChoice()))
        f.server.enqueue(f.reply(200, f.receipt(op, "closed")))
        assertEquals(OriginalImportRepository.Action.Closed, f.repository.check(f.scope, op) { true })
        assertEquals("GET", f.next(path).method)
        f.reconstruct(writes = true)
        assertEquals(OriginalImportRepository.Action.Closed, f.repository.confirm(laterChoice()))
        assertEquals(choice.intent, f.repository.entries(f.scope).single().intent)
        assertNull(f.server.takeRequest(150, TimeUnit.MILLISECONDS))
    }

    private fun fixture(listener: okhttp3.EventListener = okhttp3.EventListener.NONE, untrustedServer: Boolean = false) =
        Fixture(temp.newFolder(), listener, untrustedServer)
    private class Fixture(dir: File, listener: okhttp3.EventListener, untrustedServer: Boolean) : AutoCloseable {
        val account = "a85209c6-2c36-42ac-88b5-a3440838f66c"
        var server = MockWebServer().apply { serverSocketFactory = com.soundq.android.data.PromptServerSockets }
            private set
        val bytes = System.getenv("SOUNDQ_ORIGINAL_IMPORT_QA")?.let { File(it, "original.mp3").readBytes() }
            ?: byteArrayOf(0, 0xff.toByte(), 10, 13, 22, 19, 8)
        val sha = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val owner = ContentOwner(HistoryKey.Device(DeviceFileId(UUID.randomUUID())), ContentRevision(sha, bytes.size.toLong()), 1)
        private val otherBytes = bytes + 13.toByte()
        private val otherOwner = owner.copy(key = HistoryKey.Device(DeviceFileId(UUID.randomUUID())), revision = ContentRevision(
            MessageDigest.getInstance("SHA-256").digest(otherBytes).joinToString("") { "%02x".format(it) }, otherBytes.size.toLong()))
        val display = ImportDisplay("Accepted title", "Accepted artist", "Accepted album")
        val file = File(dir, "journal.json")
        private val cert = HeldCertificate.Builder().addSubjectAlternativeName("127.0.0.1").build()
        private val trust = HandshakeCertificates.Builder().addTrustedCertificate(cert.certificate).build()
        private fun startTls(port: Int, serverCert: HeldCertificate) {
            server.useHttps(HandshakeCertificates.Builder().heldCertificate(serverCert).build().sslSocketFactory())
            server.start(java.net.InetAddress.getByName("127.0.0.1"), port)
        }
        init {
            val serverCert = if (untrustedServer) HeldCertificate.Builder().addSubjectAlternativeName("127.0.0.1").build() else cert
            startTls(0, serverCert)
        }
        fun restartTlsServer(port: Int) {
            server.close()
            // The endpoint keeps its port, and another test process can borrow it while it is closed.
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (true) {
                server = MockWebServer().apply { serverSocketFactory = com.soundq.android.data.PromptServerSockets }
                try { return startTls(port, cert) } catch (busy: java.net.BindException) {
                    server.close()
                    if (System.nanoTime() >= deadline) throw busy
                    Thread.sleep(50)
                }
            }
        }
        val endpoint = ApiEndpoint.parse(server.url("/api/v1").newBuilder().host("127.0.0.1").build().toString())
        var beforeSave: () -> Unit = {}
        var beforeUpload: (() -> Unit)? = null
        var beforeDirectorySync: () -> Unit = {}
        private val store = MemoryStore()
        val auth = AccountSession(endpoint, object : SessionStore by store {
            override fun save(endpoint: ApiEndpoint, tokens: SecretTokens) { beforeSave(); store.save(endpoint, tokens) }
        }).also { check(it.accept(it.beginIntent(), SecretTokens("fixture-access", "fixture-refresh", account))) }
        var scope = auth.capture()!!
            private set
        fun signIn(account: String) {
            check(auth.accept(auth.beginIntent(), SecretTokens("fixture-access", "fixture-refresh", account)))
            scope = requireNotNull(auth.capture())
        }
        fun unlock() {
            check(auth.completeLocalUnlock(requireNotNull(auth.localUnlockTicket())))
            scope = requireNotNull(auth.capture())
        }
        val api = SoundQApi(auth, OkHttpClient.Builder().sslSocketFactory(trust.sslSocketFactory(), trust.trustManager).eventListener(listener).build(),
            com.soundq.android.data.acquisition.IntakeReceipts(), {}, { repository })
        val library = LibraryRepository(auth, api::library, api::like)
        var repository: OriginalImportRepository = build(true)
        fun reconstruct(writes: Boolean?, beforeUpload: (() -> Unit)? = null) {
            this.beforeUpload = beforeUpload
            repository = build(writes)
        }
        fun choice() = requireNotNull(repository.choose(scope, owner, display) { true })
        fun differentChoice() = requireNotNull(repository.choose(scope, otherOwner, display) { true })
        fun seedCapacity(dense: Boolean): OriginalImportEntry {
            val source = choice().intent
            val keep = OriginalImportEntry(source.copy(original = source.original.copy(
                revision = source.original.revision.copy(sha256 = "1".repeat(64)))), OriginalImportPhase.Closed)
            val text = if (dense) "a".repeat(350) else "a"
            val template = OriginalImportEntry(source.copy(operation = UUID(0, 1), display = ImportDisplay(text, text, text)),
                OriginalImportPhase.Refused)
            OriginalImportJournal(file).apply { put(keep, null) { true }; put(template, null) { true } }
            val sample = Json.parseToJsonElement(file.readText()).jsonObject.getValue("rows").jsonArray
            val row = sample.last().jsonObject
            fun bytes(n: Int) = buildJsonObject {
                put("version", 1)
                put("rows", buildJsonArray {
                    add(sample.first())
                    repeat(n) { i -> add(JsonObject(row + ("operation" to JsonPrimitive(UUID(0, i.toLong() + 1).toString())))) }
                })
            }.toString().encodeToByteArray()
            val encodedRowBytes = row.toString().encodeToByteArray().size + 1
            val count = if (dense) (2_000_000 - bytes(0).size) / encodedRowBytes else 4095
            var full = bytes(count)
            if (dense && 2_000_000 - full.size > 40) {
                var pad = 2_000_000 - full.size - 40
                val accepted = Json.parseToJsonElement(full.decodeToString()).jsonObject
                val rows = accepted.getValue("rows").jsonArray
                val first = rows.first().jsonObject.toMutableMap()
                for (field in listOf("title", "artist", "album")) {
                    val textBefore = first.getValue(field).jsonPrimitive.content
                    val extra = minOf(pad, 500 - textBefore.length)
                    first[field] = JsonPrimitive(textBefore + "a".repeat(extra))
                    pad -= extra
                }
                full = JsonObject(accepted + ("rows" to JsonArray(listOf(JsonObject(first)) + rows.drop(1)))).toString().encodeToByteArray()
            }
            assertTrue(full.size <= 2_000_000)
            if (dense) assertTrue(full.size >= 1_999_960 && count < 4095)
            file.writeBytes(full)
            return requireNotNull(OriginalImportJournal(file).apply { load() }.state.value.entry(keep.intent.operation))
        }
        fun added(): OriginalImportRepository.Choice = choice().also {
            server.enqueue(reply(201, receipt(it.intent.operation)))
            server.enqueue(reply(200, membership()))
            assertEquals(OriginalImportRepository.Action.Added, repository.confirm(it))
            assertEquals("POST", next("/api/v1/library/uploads").method)
            assertEquals("GET", next("/api/v1/library/tracks/77").method)
        }
        var afterRefusalReadback: () -> Unit = {}
        private fun build(writes: Boolean?) = OriginalImportRepository(auth, OriginalImportJournal(file,
            beforeRefusalCommit = { afterRefusalReadback() }, beforeDirectorySync = { beforeDirectorySync() }), { original, current ->
            val audio = when (original) { owner -> bytes; otherOwner -> otherBytes; else -> error("unknown source") }
            object : ImportOriginalRead {
                override val length = audio.size.toLong()
                override fun checkCurrent() { check(current()) }
                override fun readAt(position: Long, bytes: ByteArray, count: Int): Int {
                    audio.copyInto(bytes, 0, position.toInt(), position.toInt() + count); return count
                }
                override fun close() {}
            }
        }, { it == owner || it == otherOwner }, onAdded = { captured, _ ->
            val observed = library.state.value
            if (library.projectionScope(observed)?.epoch == captured.epoch) library.refreshObserved(captured, observed)
        }).also {
            if (writes != null) {
                val wire = api.originalImportTransport(writes)
                it.installTransport(object : OriginalImportTransport by wire {
                    override fun upload(scope: AccountScope, intent: OriginalImportIntent, body: VerifiedOriginalBody,
                        current: () -> Boolean): OriginalImportReceipt {
                        beforeUpload?.invoke()
                        return wire.upload(scope, intent, body, current)
                    }
                }, writes)
            }
            it.load()
        }
        fun reply(code: Int, json: String, location: String? = null): MockResponse = MockResponse.Builder().code(code).body(json)
            .setHeader("Cache-Control", "private, no-store").setHeader("Content-Type", "application/json")
            .apply { if (location != null) setHeader("Location", location) }.build()
        fun receipt(op: UUID, status: String = "committed", track: Long = 77): String = buildJsonObject {
            put("account_id",account);put("operation_id",op.toString());put("status",status)
            if(status=="committed"){put("track_id",track);put("sha256","sha256:$sha");put("byte_length",bytes.size)}
        }.toString()
        fun membership(account: String = this.account, track: Long = 77, hash: String = sha, length: Int = bytes.size) = buildJsonObject {
            put("account_id",account);put("id",track);put("sha256","sha256:$hash");put("byte_length",length)
            put("title",display.title);put("artist",display.artist);put("album",display.album);put("duration_ms",13000);put("added_at","2026-11-20T19:00:00Z")
        }.toString()
        fun page(added: Boolean) = if (!added) """{"tracks":[],"total":0,"limit":20,"offset":0}""" else
            """{"tracks":[{"id":77,"title":"Accepted title","artist":"Accepted artist","album":"Accepted album","is_liked":true,"duration_ms":13000}],"total":1,"limit":20,"offset":0}"""
        fun next(path: String): RecordedRequest = requireNotNull(server.takeRequest(2, TimeUnit.SECONDS)).also {
            assertEquals(path, it.url.encodedPath)
            assertEquals("Bearer fixture-access", it.headers["Authorization"])
        }
        fun assertAllowedMultipart(request: RecordedRequest) {
            val contentType = requireNotNull(request.headers["Content-Type"])
            assertTrue(contentType.startsWith("multipart/form-data; boundary="))
            val boundary = contentType.substringAfter("boundary=")
            assertTrue(boundary.length in 1..70)
            assertNull(request.headers["Content-Encoding"])
            val raw = request.body!!.toByteArray().toString(Charsets.ISO_8859_1)
            val parts = raw.split("--$boundary")
            assertEquals(4, parts.size);assertEquals("",parts.first());assertEquals("--\r\n",parts.last())
            val manifest = parts[1].substringAfter("\r\n\r\n").removeSuffix("\r\n").toByteArray(Charsets.ISO_8859_1).decodeToString()
            assertTrue(parts[1].startsWith("\r\nContent-Disposition: form-data; name=\"manifest\"\r\nContent-Type: application/json\r\n"))
            assertTrue(parts[2].startsWith("\r\nContent-Disposition: form-data; name=\"audio\"\r\nContent-Type: audio/mpeg\r\n"))
            assertFalse(parts[1].contains("filename="));assertFalse(parts[2].substringBefore("\r\n\r\n").contains("filename="))
            val objectValue = Json.parseToJsonElement(manifest).jsonObject
            assertEquals(setOf("sha256","byte_length","title","artist","album"), objectValue.keys)
            assertEquals("sha256:$sha", objectValue.getValue("sha256").jsonPrimitive.content)
            assertEquals(bytes.size, objectValue.getValue("byte_length").jsonPrimitive.int)
            assertEquals(display.title, objectValue.getValue("title").jsonPrimitive.content)
            assertEquals(display.artist, objectValue.getValue("artist").jsonPrimitive.content)
            assertEquals(display.album, objectValue.getValue("album").jsonPrimitive.content)
            assertArrayEquals(bytes, parts[2].substringAfter("\r\n\r\n").removeSuffix("\r\n").toByteArray(Charsets.ISO_8859_1))
        }
        override fun close() = server.close()
    }
}
