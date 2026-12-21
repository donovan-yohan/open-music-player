package com.soundq.android.playback.nativeengine

import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.datasource.DataSpec
import com.soundq.android.AppGraph
import com.soundq.android.data.discovery.DiscoveryCalls
import com.soundq.android.playback.MediaGrant
import com.soundq.android.playback.SignedAudioDataSource
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext

internal class NativeSourceRequest(val progressive: Boolean) {
    val calls = DiscoveryCalls()
}

/** Ordinary listening acquires typed custody. [prepare] retains the owned-file
 * compatibility seam for exact finite consumers and existing server fixtures. */
internal fun interface NativeCallbackSource {
    fun prepare(item: MediaItem, current: () -> Boolean): File
    fun acquire(item:MediaItem,current:()->Boolean):NativePlaybackSource = NativePlaybackSource.OwnedTemporary(prepare(item,current))
    fun acquire(item: MediaItem, request: NativeSourceRequest, current: () -> Boolean): NativePlaybackSource = acquire(item, current)
}

/** Cancel the actual wire calls, but still join the IO turn and collect even a
 * late lease in the caller's finally block before admitting another selection. */
internal suspend fun NativeCallbackSource.receive(
    item: MediaItem, progressive: Boolean, current: () -> Boolean, publish: (NativePlaybackSource) -> Unit,
) = withContext(Dispatchers.IO) {
    suspendCancellableCoroutine<Unit> { waiter ->
        val request = NativeSourceRequest(progressive)
        waiter.invokeOnCancellation { request.calls.cancel() }
        waiter.resumeWith(runCatching {
            if (!waiter.isActive || !current()) throw CancellationException("Source retired")
            publish(acquire(item, request, current))
        })
    }
}

@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal open class GrantedNativeCallbackSource(
    private val graph: AppGraph,
    private val grants: ConcurrentHashMap<String, MediaGrant>,
) : NativeCallbackSource {
    override fun acquire(item: MediaItem, current: () -> Boolean): NativePlaybackSource =
        acquire(item, NativeSourceRequest(false), current)

    override fun acquire(item: MediaItem, request: NativeSourceRequest, current: () -> Boolean): NativePlaybackSource {
        val uri=item.localConfiguration?.uri.toString()
        val permit=grants[uri] ?: error("Source grant required")
        val device=permit.device ?: return acquireServer(item, MAX_BYTES, request, current)
        return kotlinx.coroutines.runBlocking {
            check(current() && permit.current(graph))
            val row=graph.phoneAudio.observed(device) ?: error("Phone audio unavailable")
            val admission=graph.phoneAudio.admit(row) ?: error("Phone source retired")
            val (source,accepted)=graph.phoneAudio.openOriginal(admission) {current() && grants[uri]===permit && permit.current(graph)}
            permit.phoneAdmission=accepted
            source
        }
    }
    override fun prepare(item: MediaItem, current: () -> Boolean): File {
        val permit=grants[item.localConfiguration?.uri.toString()] ?: error("Source grant required")
        val device=permit.device ?: return prepareBounded(item, MAX_BYTES, current)
        return kotlinx.coroutines.runBlocking {
            check(current()&&permit.current(graph))
            val row=graph.phoneAudio.observed(device) ?: error("Phone audio unavailable")
            val admission=graph.phoneAudio.admit(row) ?: error("Phone source retired")
            try {graph.phoneAudio.prepare(admission) {current()&&grants[item.localConfiguration?.uri.toString()]===permit&&permit.current(graph)}.also {permit.phoneAdmission=admission}}
            catch(failure:Exception){if(current()&&permit.current(graph))graph.phoneAudio.reportFailure(admission,failure);throw failure}
        }
    }
    internal fun prepareBounded(item: MediaItem, maxBytes: Long, current: () -> Boolean): File =
        (acquireServer(item, maxBytes, null, current) as NativePlaybackSource.OwnedTemporary).file

    private fun acquireServer(item: MediaItem, maxBytes: Long, request: NativeSourceRequest?, current: () -> Boolean): NativePlaybackSource {
        require(maxBytes in 1..MAX_BYTES)
        // Finite consumers are not authorized to replace a borrowed-original action with a copy.
        require(item.mediaMetadata.extras?.getString("originalImportOperation")==null)
        val uri = requireNotNull(item.localConfiguration).uri
        val grant = requireNotNull(grants[uri.toString()])
        require(uri.scheme == "soundq")
        fun checkCurrent() {
            if (!current() || grants[uri.toString()] !== grant) throw CancellationException("Source retired")
            graph.session.checkScope(grant.scope)
        }
        checkCurrent()
        val source = SignedAudioDataSource(graph, grants, request?.calls, current)
        var file: File? = null
        var handedOff = false
        var closed = false
        try {
            checkCurrent()
            val expected = source.open(DataSpec.Builder().setUri(uri).build())
            require(expected == C.LENGTH_UNSET.toLong() || expected in 1..maxBytes)
            val key = uri.toString()
            fun checkRead() = source.checkCurrent(grant, key)
            checkRead()
            // Keep the actual verified artifact pinned. Never stage, hard-link or
            // reopen a pathname for ordinary playback of an app-owned local copy.
            if (request != null) source.completeLocal()?.let { lease ->
                val borrowed = android.os.ParcelFileDescriptor.dup(lease.verifiedDescriptor())
                try {
                    val verified = NativePlaybackSource.VerifiedFile(borrowed.fd, expected, requireNotNull(lease.contentSha256)) {
                        try { borrowed.close() } finally { source.close() }
                    }
                    checkRead()
                    handedOff = true
                    return verified
                } finally { if (!handedOff) borrowed.close() }
            }
            val metadata = item.mediaMetadata.extras
            if (request?.progressive == true && metadata?.getString("soundqJam") == null &&
                (metadata?.getLong("durationMs") ?: 0L) <= 600_000L && source.progressiveMp3(expected)) {
                val spool = openSpool(source) {
                    graph.storagePreferences.state.value.temporaryAudioEnabled && grants[key] === grant && current()
                }
                try {
                    val transfer = ServerAudioTransfer(spool, expected, source, request.calls, ::checkRead)
                    transfer.start()
                    handedOff = true
                    return transfer
                } finally { if (!handedOff) spool.close() }
            }
            file = File.createTempFile("callback-", ".encoded", graph.directory)
            val receipt = copyEncoded(source, file.outputStream(), expected, maxBytes, ::checkRead)
            closed = true
            source.close()
            checkRead()
            handedOff = true
            return NativePlaybackSource.OwnedTemporary(file, receipt.playAlongRevision, receipt.sha256)
        } finally {
            if (!handedOff) try { if (!closed) source.close() } finally { file?.delete() }
        }
    }

    private fun openSpool(source: SignedAudioDataSource, cacheCurrent: () -> Boolean): EncodedSpool {
        val stage = source.takeCacheWrite()
        fun open(file: File, cache: Boolean): EncodedSpool {
            val reader = android.os.ParcelFileDescriptor.open(file, android.os.ParcelFileDescriptor.MODE_READ_ONLY)
            try {
                val out = java.io.FileOutputStream(file, true)
                try {
                    // With caching disabled the inode lives only as long as these
                    // descriptors. Even process death leaves no playback copy.
                    if (!cache) check(file.delete())
                    return EncodedSpool(out, reader.fd, if (cache) stage else null, cacheCurrent, reader::close)
                } catch (failure: Throwable) { out.close(); throw failure }
            } catch (failure: Throwable) { reader.close(); throw failure }
        }
        if (stage != null) {
            try { stage.openPlayback { open(it, true) }?.let { return it } }
            catch (_: java.io.IOException) { /* Fall back to an anonymous spool. */ }
            stage.close()
        }
        val file = File.createTempFile("callback-", ".encoded", graph.directory)
        return try { open(file, false) } catch (failure: Throwable) { file.delete(); throw failure }
    }

    companion object { const val MAX_BYTES = 128L * 1024 * 1024 }
}
