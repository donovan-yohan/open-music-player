package com.soundq.android.playback.nativeengine

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import com.soundq.android.data.*
import com.soundq.android.data.cache.TemporaryAudioCache
import com.soundq.android.data.discovery.DiscoveryCalls
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class ServerAudioTransferTest {
    // These tests drive the real writer and retirement without entering JNI.
    private fun spool(file: File) = EncodedSpool(file.outputStream(), -1, null, { false }) { check(file.delete()) }

    @get:Rule val folder = TemporaryFolder()
    private val audio = ByteArray(137_003) { (it % 251).toByte() }
    private val digest = MessageDigest.getInstance("SHA-256").digest(audio).joinToString("") { "%02x".format(it) }

    private class Input(val bytes: ByteArray) : DataSource {
        var offset = 0
        var beforeRead: () -> Unit = {}
        var beforeClose: () -> Unit = {}
        val closed = CountDownLatch(1)
        override fun addTransferListener(transferListener: TransferListener) = Unit
        override fun open(dataSpec: DataSpec) = bytes.size.toLong()
        override fun getUri(): Uri? = null
        override fun read(buffer: ByteArray, start: Int, length: Int): Int {
            beforeRead()
            if (offset == bytes.size) return C.RESULT_END_OF_INPUT
            val count = minOf(bytes.size - offset, length, 32_000)
            bytes.copyInto(buffer, start, offset, offset + count)
            offset += count
            return count
        }
        override fun close() {
            try { beforeClose() } finally { closed.countDown() }
        }
    }

    private inner class Cached {
        var eligible: () -> Boolean = { true }
        val root = folder.newFolder().canonicalFile
        val session = AccountSession(ApiEndpoint.parse("https://cache.example.test/api/v1"), MemoryStore())
            .also { check(it.accept(it.beginIntent(), SecretTokens("a", "r", "A"))) }
        val scope = session.capture()!!
        val cache = TemporaryAudioCache(root, session)
        val track = TrackId(7)
        val length = audio.size.toLong()
        val input = Input(audio)
        lateinit var reader: FileInputStream
        private val stage = cache.begin(scope, track, length)!!
        private val spool = stage.openPlayback { file ->
            reader = file.inputStream()
            EncodedSpool(file.outputStream(), -1, stage, { eligible() }, reader::close)
        }!!
        val transfer = ServerAudioTransfer(spool, length, input, DiscoveryCalls()) {}

        fun assertSealed() {
            assertTrue(input.closed.await(5, TimeUnit.SECONDS))
            val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(2)
            while (transfer.awaitBytes(length) in 0 until length && System.nanoTime() < until) Unit
            assertEquals(length, transfer.awaitBytes(0))
            assertEquals(digest, transfer.contentSha256)
            assertFalse(transfer.failed)
        }

        fun awaitCacheWriter() {
            val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (cache.status().writingFiles != 0) {
                check(System.nanoTime() < until)
                Thread.yield()
            }
        }
    }

    @Test fun prefixesAdvanceUnderCacheLock() = assertPrefix(true)
    @Test fun disablingCacheDoesNotBlockOrReviveTheStage() = assertPrefix(false)

    private fun assertPrefix(enabled: Boolean) {
        val allowed = AtomicBoolean(enabled)
        with(Cached()) {
            eligible = { allowed.get() }
            val secondRead = CountDownLatch(1); val resume = CountDownLatch(1)
            input.beforeRead = {
                if (input.offset == 32_000) {
                    secondRead.countDown(); check(resume.await(5, TimeUnit.SECONDS))
                }
            }
            try {
                synchronized(cache) {
                    transfer.start()
                    assertTrue("Blocked after first write", secondRead.await(2, TimeUnit.SECONDS))
                    assertEquals(32_000L, transfer.awaitBytes(0))
                    if (enabled) assertEquals(32_000L, cache.status().bytes)
                    assertArrayEquals(audio.copyOf(32_000), reader.readBytes())
                    assertNull(transfer.contentSha256)
                    allowed.set(true)
                    resume.countDown()
                    assertSealed()
                }
                awaitCacheWriter()
                assertEquals(if (enabled) 1 else 0, cache.status().files)
                assertFalse(transfer.failed)
            } finally { resume.countDown(); assertTrue(transfer.release()) }
        }
    }

    @Test fun revokeDuringPromotionRejectsEvenAnOtherwiseCurrentGrant() {
        val checking = CountDownLatch(1); val resume = CountDownLatch(1)
        with(Cached()) {
            eligible = {
                if (Thread.holdsLock(cache)) {
                    checking.countDown(); check(resume.await(5, TimeUnit.SECONDS))
                }
                true
            }
            transfer.start()
            try {
                assertTrue(checking.await(5, TimeUnit.SECONDS))
                transfer.revoke()
                assertEquals(-1L, transfer.awaitBytes(0))
            } finally { resume.countDown(); assertTrue(transfer.release()) }
            assertNull(cache.acquire(scope, track))
            assertEquals(0L, cache.status().bytes)
        }
    }

    @Test fun clearedOrFailedCacheCannotPublishOrFailAudio() {
        for (kind in listOf("clear", "failed preference", "retired grant", "changed index")) {
            with(Cached()) {
                val index = root.resolve("temporary-audio.v1.json")
                val captured = cache.captureClear()
                if (kind == "clear") input.beforeClose = { cache.clear(captured) }
                eligible = {
                    if (kind == "failed preference") throw IOException("Unavailable")
                    // Race the last permission check, after the new index has been staged.
                    val publishing = root.listFiles()!!.any { it.extension == "new" }
                    if (publishing && kind == "changed index") index.writeText("foreign")
                    !(publishing && kind == "retired grant")
                }
                transfer.start()
                try {
                    assertSealed()
                    awaitCacheWriter()
                    assertArrayEquals(audio, reader.readBytes())
                    assertFalse(transfer.failed)
                } finally { assertTrue(transfer.release()) }
                assertEquals(kind, 0, cache.status().files)
                assertTrue(root.listFiles()!!.all { it == index })
                if (kind == "changed index") assertEquals("foreign", index.readText())
            }
        }
    }

    @Test fun sealedEofPrecedesCachePromotionAndClearDefersUntilNativeRelease() {
        with(Cached()) {
            val closing = CountDownLatch(1); val resume = CountDownLatch(1)
            input.beforeClose = { closing.countDown(); check(resume.await(5, TimeUnit.SECONDS)) }
            transfer.start()
            try {
                assertTrue(closing.await(5, TimeUnit.SECONDS))
                val captured = cache.captureClear()
                synchronized(cache) {
                    resume.countDown()
                    assertSealed()
                    assertEquals(0, cache.status().files)
                }
                awaitCacheWriter()
                cache.acquire(scope, track)!!.use { assertEquals(digest, it.contentSha256) }
                assertEquals(1, cache.clear(captured).deferredFiles)
                assertNull(cache.acquire(scope, track))
                transfer.revoke()
                assertEquals(length, cache.status().bytes)
                assertArrayEquals(audio, reader.readBytes())
            } finally { resume.countDown(); assertTrue(transfer.release()) }
            assertFalse(reader.fd.valid())
            assertEquals(0L, cache.status().bytes)
        }
    }

    @Test fun readinessWaitsOnlyForTheRequestedPrefixAndNotForTheRemainingBody() {
        val first = CountDownLatch(1); val next = CountDownLatch(1)
        val second = CountDownLatch(1); val finish = CountDownLatch(1)
        val input = Input(audio)
        input.beforeRead = {
            when (input.offset) {
                32_000 -> { first.countDown(); check(next.await(5, TimeUnit.SECONDS)) }
                64_000 -> { second.countDown(); check(finish.await(5, TimeUnit.SECONDS)) }
            }
        }
        val transfer = ServerAudioTransfer(spool(folder.newFile()), audio.size.toLong(), input, DiscoveryCalls()) {}
        transfer.start()
        try {
            assertTrue(first.await(5, TimeUnit.SECONDS))
            assertFalse(transfer.waitingForFile)
            assertEquals(32_000L, transfer.awaitBytes(48_000))
            assertTrue("The worker needs the next prefix, not EOF", transfer.waitingForFile)
            next.countDown()
            assertTrue(second.await(5, TimeUnit.SECONDS))
            assertFalse(transfer.waitingForFile)
            assertNull(transfer.contentSha256)
            assertEquals(64_000L, transfer.awaitBytes(96_000))
            assertTrue(transfer.waitingForFile)
            assertEquals(64_000L, transfer.awaitBytes(1))
            assertFalse(transfer.waitingForFile)
            transfer.awaitBytes(audio.size.toLong())
            assertTrue(transfer.waitingForFile)
            transfer.revoke()
            assertFalse(transfer.waitingForFile)
        } finally {
            next.countDown(); finish.countDown(); assertTrue(transfer.release())
        }
    }

    /** One 32,000-byte arrival at a time. The test's 8,000 bytes per second make that four seconds of audio. */
    private inner class SlowSong : AutoCloseable {
        private val arrivals = java.util.concurrent.Semaphore(0)
        private val reads = java.util.concurrent.atomic.AtomicInteger()
        private val bytes = ByteArray(1_600_000)
        private val nanos = java.util.concurrent.atomic.AtomicLong()
        val transfer = ServerAudioTransfer(spool(folder.newFile()), bytes.size.toLong(), Input(bytes).apply {
            beforeRead = { reads.incrementAndGet(); arrivals.acquire() }
        }, DiscoveryCalls(), nanos::get) {}.also { it.start() }
        private fun awaitRead(count: Int) {
            val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (reads.get() < count) { check(System.nanoTime() < until); Thread.sleep(1) }
        }
        fun arrive(afterSeconds: Int) {
            awaitRead(reads.get().coerceAtLeast(1))
            val before = reads.get()
            nanos.addAndGet(TimeUnit.SECONDS.toNanos(afterSeconds.toLong()))
            arrivals.release()
            awaitRead(before + 1) // The writer publishes a prefix before it reads again.
        }
        fun deck(ready: Boolean = false, seeking: Boolean = false, playing: Boolean = true) =
            transfer.observeDeck(ready, seeking, playing, 8_000.0)
        override fun close() { transfer.revoke(); arrivals.release(100); assertTrue(transfer.release()) }
    }

    @Test fun runningDryWaitsForACushionThatGrowsAndNeverReportsLess() = SlowSong().use { song ->
        song.arrive(1)
        assertEquals(32_000L, song.transfer.awaitBytes(40_000))
        song.deck()
        song.arrive(10)
        assertEquals("four seconds is not a cushion on this link", 32_000L, song.transfer.awaitBytes(40_000))
        assertTrue(song.transfer.waitingForFile)
        song.arrive(10)
        assertEquals(96_000L, song.transfer.awaitBytes(40_000))
        assertFalse(song.transfer.waitingForFile)

        assertEquals(96_000L, song.transfer.awaitBytes(100_000))
        song.deck(ready = true)
        song.deck()
        repeat(3) { song.arrive(9); assertEquals(96_000L, song.transfer.awaitBytes(100_000)) }
        song.arrive(9)
        assertEquals("the second wait is twice as long", 224_000L, song.transfer.awaitBytes(100_000))
    }

    @Test fun aWaitEndsEarlyOnceTheRestWillArriveInTimeAndNeverLastsAMinute() {
        // The same four seconds of audio, after two, ten and thirty-one seconds of silence.
        for ((seconds, reported) in listOf(2 to 64_000L, 10 to 32_000L, 31 to 64_000L)) SlowSong().use { song ->
            song.arrive(1)
            song.transfer.awaitBytes(40_000)
            song.deck()
            song.arrive(seconds)
            assertEquals("after $seconds seconds", reported, song.transfer.awaitBytes(40_000))
        }
    }

    @Test fun onlyRunningDryWhilePlayingWaitsAndASeekStartsAtOnce() = SlowSong().use { song ->
        song.arrive(1)
        song.deck() // Nothing has waited for the network yet.
        song.transfer.awaitBytes(40_000)
        song.deck(playing = false)
        song.arrive(10)
        assertEquals(64_000L, song.transfer.awaitBytes(40_000))

        song.transfer.awaitBytes(70_000)
        song.deck()
        song.deck(ready = true) // A page finished before the wait began does not cancel it.
        song.arrive(10)
        assertEquals(64_000L, song.transfer.awaitBytes(70_000))
        song.deck(seeking = true)
        assertEquals("a seek takes the first page", 96_000L, song.transfer.awaitBytes(90_000))

        song.transfer.awaitBytes(100_000)
        song.deck()
        song.arrive(10)
        assertEquals(96_000L, song.transfer.awaitBytes(100_000))
        song.transfer.revoke()
        assertFalse(song.transfer.waitingForFile)
        assertEquals(-1L, song.transfer.awaitBytes(100_000))
    }

    @Test fun theEndOfTheFileEndsAWait() {
        val last = CountDownLatch(1)
        val input = Input(audio)
        input.beforeRead = { if (input.offset == 128_000) check(last.await(5, TimeUnit.SECONDS)) }
        val transfer = ServerAudioTransfer(spool(folder.newFile()), audio.size.toLong(), input, DiscoveryCalls()) {}
        transfer.start()
        try {
            val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (transfer.awaitBytes(130_000) < 128_000) check(System.nanoTime() < until)
            transfer.observeDeck(ready = false, seeking = false, playing = true, bytesPerSecond = 16_000.0)
            transfer.awaitBytes(0)
            assertTrue("a wait has begun", transfer.waitingForFile)
            last.countDown()
            while (transfer.awaitBytes(audio.size.toLong()) != audio.size.toLong()) check(System.nanoTime() < until)
        } finally { last.countDown(); assertTrue(transfer.release()) }
    }

    @Test fun fullLengthAndHashWaitForCloseAndRetireBeforeUnlink() {
        val closing = CountDownLatch(1); val finish = CountDownLatch(1)
        val input = Input(audio)
        input.beforeClose = { closing.countDown(); check(finish.await(5, TimeUnit.SECONDS)) }
        val file = folder.newFile()
        val length = audio.size.toLong()
        val transfer = ServerAudioTransfer(spool(file), length, input, DiscoveryCalls()) {}
        transfer.start()
        try {
            assertTrue(closing.await(5, TimeUnit.SECONDS))
            assertEquals(length, file.length())
            assertTrue(transfer.awaitBytes(length) in 1 until length)
            assertNull(transfer.contentSha256)
            finish.countDown()
            val until = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (transfer.awaitBytes(length) != length) check(System.nanoTime() < until)
            assertEquals(digest, transfer.contentSha256)
            assertArrayEquals(audio, file.readBytes())
            assertFalse(transfer.failed)
            transfer.revoke()
            assertEquals(-1L, transfer.awaitBytes(0))
            assertTrue(file.isFile)
        } finally { finish.countDown(); assertTrue(transfer.release()) }
        assertFalse(file.exists())
    }

    @Test fun cancellationReleasesARealBlockedReadAndInvalidatesEarlierBytes() {
        val entered = CountDownLatch(1); val cancel = CountDownLatch(1)
        val calls = DiscoveryCalls()
        assertTrue(calls.track { cancel.countDown() })
        val input = Input(audio)
        input.beforeRead = {
            if (input.offset > 0) {
                entered.countDown()
                check(cancel.await(5, TimeUnit.SECONDS))
                throw IOException("cancelled")
            }
        }
        val file = folder.newFile()
        val transfer = ServerAudioTransfer(spool(file), audio.size.toLong(), input, calls) {}
        transfer.start()
        try {
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            assertEquals(32_000L, transfer.awaitBytes(32_000))
            assertArrayEquals(audio.copyOf(32_000), file.readBytes())
            transfer.revoke()
            assertTrue(input.closed.await(2, TimeUnit.SECONDS))
            assertEquals(-1L, transfer.awaitBytes(1))
            assertNull(transfer.contentSha256)
            assertTrue(file.isFile)
        } finally { assertTrue(transfer.release()) }
        assertFalse(file.exists())
        assertFalse(calls.track {})
    }

    @Test fun partialOverflowFailedCloseOrRetiredGrantNeverSeal() {
        for (kind in listOf("partial", "overflow", "close", "retired")) {
            val file = folder.newFile()
            val current = AtomicBoolean(true)
            val input = Input(when (kind) {
                "partial" -> audio.copyOf(audio.size - 1)
                "overflow" -> audio + 0.toByte()
                else -> audio
            })
            input.beforeClose = {
                if (kind == "close") throw IOException("close")
                if (kind == "retired") current.set(false)
            }
            val transfer = ServerAudioTransfer(spool(file), audio.size.toLong(), input, DiscoveryCalls()) { check(current.get()) }
            transfer.start()
            try {
                assertTrue(kind, input.closed.await(5, TimeUnit.SECONDS))
                assertEquals(kind, -1L, transfer.awaitBytes(audio.size.toLong()))
                assertNull(kind, transfer.contentSha256)
                assertNull(kind, transfer.playAlongRevision)
                assertTrue(file.length() <= audio.size)
            } finally { assertTrue(transfer.release()) }
        }
    }

    @Test fun unknownLengthRemainsBoundedAndDoesNotPublishPrefixes() {
        val file = folder.newFile()
        val receipt = copyEncoded(Input(audio), file.outputStream(), C.LENGTH_UNSET.toLong(), audio.size.toLong(), {}) { fail("Unknown length published early") }
        assertEquals(digest, receipt.sha256)
        val overflow = Input(audio)
        assertThrows(IllegalArgumentException::class.java) { copyEncoded(overflow, file.outputStream(), -1, 4096, {}) }
        assertEquals(4097, overflow.offset)
        assertTrue(file.length() <= 4096)
    }
}
