package com.soundq.android.playback.nativeengine

import androidx.media3.common.C
import android.os.ParcelFileDescriptor
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import com.soundq.android.data.DiscoveryPreviewInput
import com.soundq.android.data.discovery.DiscoveryCalls
import com.soundq.android.playback.SignedAudioDataSource
import com.soundq.android.data.cache.TemporaryAudioCache
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest

internal class EncodedReceipt(val sha256: String, val playAlongRevision: String?)

/** Finite and rolling playback use the same size, identity and EOF checks. The
 * hash describes the actual staged bytes, not the track ID or a URL header. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal fun copyEncoded(
    source: DataSource, output: FileOutputStream, expected: Long, maxBytes: Long, checkCurrent: () -> Unit,
    publish: (Long) -> Unit = {},
): EncodedReceipt {
    val digest = MessageDigest.getInstance("SHA-256")
    var total = 0L
    output.use {
        require(maxBytes in 1..GrantedNativeCallbackSource.MAX_BYTES)
        require(expected == C.LENGTH_UNSET.toLong() || expected in 1..maxBytes)
        val buffer = ByteArray(64 * 1024)
        while (true) {
            checkCurrent()
            val limit = minOf(buffer.size.toLong(), maxBytes - total + 1).toInt()
            val count = source.read(buffer, 0, limit)
            checkCurrent()
            if (count == C.RESULT_END_OF_INPUT) break
            check(count in 1..limit) { "Invalid encoded read" }
            total += count
            require(total <= maxBytes && (expected == C.LENGTH_UNSET.toLong() || total <= expected))
            output.write(buffer, 0, count)
            digest.update(buffer, 0, count)
            if (total < expected) publish(total)
        }
        require(total > 0 && (expected == C.LENGTH_UNSET.toLong() || total == expected))
        check(output.channel.size() == total)
    }
    val hash = digest.digest().joinToString("") { "%02x".format(it) }
    return EncodedReceipt(hash, (source as? SignedAudioDataSource)?.playAlongRevision(total))
}

/** One open inode for both the decoder and optional cache. An in-flight
 * clear can retire promotion without replacing the reader or the writer. */
internal class EncodedSpool(
    val output: FileOutputStream, val descriptor: Int,
    private val stage: TemporaryAudioCache.Write?, private val cacheCurrent: () -> Boolean,
    private val closeReader: () -> Unit,
) : AutoCloseable {
    private var pin: AutoCloseable? = null
    private var promotable = true

    fun progress(count: Long) {
        if (stage == null) return
        // A veto is permanent, but closing the stage can wait on bulk verification.
        // Keep accounting for its bytes until the writer's finally block closes it.
        stage.received(count)
        if (promotable) promotable = try { cacheCurrent() } catch (_: Exception) { false }
    }

    fun finish(receipt: EncodedReceipt, active: () -> Boolean) {
        if (promotable) pin = stage?.finishPlayback(receipt.sha256) { cacheCurrent() && active() }
    }

    fun closeWriter() { try { output.close() } finally { stage?.close() } }
    override fun close() {
        try { closeWriter() } finally { try { closeReader() } finally { pin?.close() } }
    }

    companion object {
        /** An unlinked file that lives only as long as its descriptors. Even
         * process death leaves no playback copy. */
        fun anonymous(directory: File): EncodedSpool {
            val file = File.createTempFile("callback-", ".encoded", directory)
            return try { open(file, null) { false } } catch (failure: Throwable) { file.delete(); throw failure }
        }

        fun open(file: File, stage: TemporaryAudioCache.Write?, cacheCurrent: () -> Boolean): EncodedSpool {
            val reader = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
            try {
                val out = FileOutputStream(file, true)
                try {
                    if (stage == null) check(file.delete())
                    return EncodedSpool(out, reader.fd, stage, cacheCurrent, reader::close)
                } catch (failure: Throwable) { out.close(); throw failure }
            } catch (failure: Throwable) { reader.close(); throw failure }
        }
    }
}

/** A Discover song shares the ordinary growing reader, but never the cache. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal fun openPreviewTransfer(input: DiscoveryPreviewInput, directory: File): ServerAudioTransfer {
    var handedOff = false
    try {
        val length = input.open()[0]
        val spool = EncodedSpool.anonymous(directory)
        try {
            val calls = DiscoveryCalls().apply { track(input::cancel) }
            return ServerAudioTransfer(spool, length, PreviewBytes(input), calls, input::checkCurrent)
                .also { it.start(); handedOff = true }
        } finally { if (!handedOff) spool.close() }
    } finally { if (!handedOff) input.close() }
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
private class PreviewBytes(private val input: DiscoveryPreviewInput) : DataSource {
    override fun addTransferListener(transferListener: TransferListener) = Unit
    override fun open(dataSpec: DataSpec): Long = error("A preview body is already open")
    override fun getUri() = null
    override fun read(buffer: ByteArray, offset: Int, length: Int) = input.readEncoded(buffer, offset, length)
    override fun close() = input.close()
}

/** The sole writer owns the open media call until EOF or revocation. Only
 * WorkerDeck waits on this monitor. The callback consumes acknowledged PCM. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class ServerAudioTransfer(
    private val spool: EncodedSpool, length: Long, private val source: DataSource,
    private val calls: DiscoveryCalls, private val checkCurrent: () -> Unit,
) : NativePlaybackSource.Growing(spool.descriptor, length) {
    private val monitor = Object()
    private var available = 0L
    private var requested = 0L
    @Volatile private var retired = false
    @Volatile private var receipt: EncodedReceipt? = null
    @Volatile var failed = false
        private set
    override val contentSha256 get() = receipt?.sha256
    override val playAlongRevision get() = receipt?.playAlongRevision
    private val writer = Thread(::write, "SoundQ-encoded-audio")

    fun start() = writer.start()

    private fun requireCurrent() {
        check(!retired)
        checkCurrent()
    }

    private fun write() {
        try {
            val complete = try {
                copyEncoded(source, spool.output, length, length, ::requireCurrent) { prefix ->
                    spool.progress(prefix)
                    synchronized(monitor) {
                        available = prefix
                        monitor.notifyAll()
                    }
                }
            } finally {
                source.close()
            }
            spool.progress(length)
            requireCurrent()
            synchronized(monitor) {
                if (retired) return
                receipt = complete
                available = length
                monitor.notifyAll()
            }
            // The decoder owns the open inode. Cache promotion is optional and
            // remains on this writer so release still joins it before closing the pin.
            spool.finish(complete) { !retired }
        } catch (_: Exception) {
            if (receipt == null) {
                failed = true
                synchronized(monitor) { monitor.notifyAll() }
            }
        } finally {
            spool.closeWriter()
        }
    }

    override val waitingForFile get() = synchronized(monitor) {
        !failed && !retired && requested > available
    }

    override fun awaitBytes(minimum: Long): Long {
        if (minimum !in 0..length) return -1
        return try {
            requireCurrent()
            val result = synchronized(monitor) {
                // Record the current demand, not a high-water mark: a new Seek can
                // supersede a blocked fill with one already inside the prefix.
                requested = minimum
                if (!failed && !retired && available < minimum) monitor.wait(25)
                available
            }
            requireCurrent()
            if (failed) -1 else result
        } catch (_: Exception) { -1 }
    }

    override fun revoke() {
        synchronized(monitor) {
            retired = true
            monitor.notifyAll()
        }
        calls.cancel()
    }

    override fun release(): Boolean {
        revoke()
        writer.join()
        spool.close()
        return true
    }
}
