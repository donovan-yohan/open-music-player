package com.soundq.android.playback.nativeengine

import java.io.File
import java.nio.ByteBuffer

/** Worker-owned decoder peer. Neither an audible player nor a second clock. */
@androidx.annotation.Keep
internal interface NativePcmReader {
    fun open(): Int
    fun read(first: Long, count: Int, destination: ByteBuffer): Int
    /** Zero is unknown. Positive is a same-source, decoded-EOS exact endpoint. */
    fun endFrames(): Long
    /** Real decoded sample strictly beyond 600 seconds, not a duration estimate. */
    fun longFormConfirmed(): Boolean = false
    fun revoke()
    /** Must complete codec, extractor AND original descriptor release. */
    fun closeReader(): Boolean
}

/** Lifetime authority is explicit. Automatic release never unlinks an original. */
internal sealed interface NativePlaybackSource {
    fun release(): Boolean
    data class OwnedTemporary(val file: File, val playAlongRevision: String? = null, val contentSha256: String? = null) : NativePlaybackSource {
        override fun release() = !file.exists() || file.delete()
    }
    /** Revoke wakes readers before unassign. Release follows the worker join. */
    sealed interface Windowed : NativePlaybackSource {
        fun revoke()
    }
    /** A verified, read-only cache/download handle, never a user-supplied path.
     * The native worker duplicates it under this lease; release follows decoder drain. */
    class VerifiedFile(val descriptor: Int, val length: Long, val contentSha256: String,
        private val close: () -> Unit) : Windowed {
        override fun revoke() = Unit // No network or blocking byte wait to wake.
        override fun release(): Boolean { close(); return true }
    }
    @androidx.annotation.Keep
    abstract class Growing(val descriptor: Int, val length: Long) : Windowed {
        /** A full length is published only after clean EOF and close. Negative means retired or failed. */
        abstract fun awaitBytes(minimum: Long): Long
        /** True only while the decoder has requested the complete body before readiness. */
        open val waitingForFile: Boolean get() = false
        abstract val contentSha256: String?
        abstract val playAlongRevision: String?
    }
    class BorrowedOriginal(
        val reader: NativePcmReader,
        val resumeMs: Long,
        /** Presentation/journal eligibility hint, never an exact PCM endpoint. */
        val durationHintMs: Long?,
        /** Physical catalog identity for target-scoped destructive drain checks. */
        val physicalFileId: String? = null,
        val versionCurrent: () -> Boolean,
    ) : Windowed {
        override fun revoke() = reader.revoke()
        override fun release() = reader.closeReader()
    }
}
