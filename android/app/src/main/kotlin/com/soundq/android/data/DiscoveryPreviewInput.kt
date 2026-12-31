package com.soundq.android.data

import okhttp3.Call
import okhttp3.Response
import okio.AsyncTimeout
import java.io.InputStream
import java.util.concurrent.TimeUnit

/** Single-use HTTP body, opened, read and closed by one thread at a time. Only cancel crosses threads. */
internal class DiscoveryPreviewInput(private val createCall: () -> Call, private val refresh: (() -> Boolean)->Boolean, private val current: () -> Boolean,
    internal val expected: com.soundq.android.data.discovery.CatalogCopy? = null) {
    private val ownership = Any()
    private var activeCall: Call? = null
    private var opened = false // worker only
    @Volatile private var retired = false
    @Volatile var failure: SafeFailure.Reason? = null
        private set
    private var response: Response? = null
    private var input: InputStream? = null
    private var remaining = 0
    /** The declared song length, known before the audio arrives. */
    @Volatile var durationMs = 0L
        private set

    fun checkCurrent() {
        if (retired || !current()) throw SafeFailure(SafeFailure.Reason.Retired)
    }
    private inline fun <T> guarded(block: () -> T): T = try {
        checkCurrent()
        block().also { checkCurrent() }
    } catch (e: Exception) {
        val reason = if (retired || !current()) SafeFailure.Reason.Retired
            else (e as? SafeFailure)?.reason ?: SafeFailure.Reason.Network
        failure = reason
        throw SafeFailure(reason)
    }

    private fun execute(): Response {
        checkCurrent()
        val call=createCall()
        // Discover streams a preview; Radio can wait to prepare a complete
        // recording before the first byte. The call cap includes body reads.
        val headerSeconds = if (expected == null) 20L else CATALOG_HEADER_SECONDS.toLong()
        call.timeout().timeout(if (expected == null) 320L else CATALOG_CALL_SECONDS, TimeUnit.SECONDS)
        synchronized(ownership) {
            if(retired)throw SafeFailure(SafeFailure.Reason.Retired)
            check(activeCall==null)
            activeCall=call
        }
        // A trickling peer must not extend the header deadline.
        val headers = object : AsyncTimeout() {
            override fun timedOut() = call.cancel()
        }.apply { timeout(headerSeconds, TimeUnit.SECONDS) }
        return headers.withTimeout { call.execute().also { response = it } }
    }

    fun open(): LongArray = guarded {
        check(!opened)
        opened=true
        var reply=execute()
        if(reply.code==401) {
            closeResponse()
            checkCurrent()
            // The shared rotation owns an entered exchange. Retirement denies a
            // not-yet-entered rotation and permanently denies preview reopen.
            if(!refresh { !retired && current() })throw SafeFailure(SafeFailure.Reason.Refused)
            checkCurrent()
            reply=execute()
        }
        when (reply.code) {
            200 -> Unit
            401 -> throw SafeFailure(SafeFailure.Reason.Refused)
            404 -> throw SafeFailure(SafeFailure.Reason.AudioUnavailable)
            in 300..399 -> throw SafeFailure(SafeFailure.Reason.Endpoint)
            429, 503 -> throw SafeFailure(SafeFailure.Reason.ServiceUnavailable)
            else -> throw SafeFailure(SafeFailure.Reason.Network)
        }
        fun number(name: String): Long? = reply.headers.values(name).singleOrNull()
            ?.takeIf { it.isNotEmpty() && it.all { c -> c in '0'..'9' } }?.toLongOrNull()
        val type = reply.body.contentType()
        val length = number("Content-Length") ?: 0
        val rate = number("X-SoundQ-Preview-Sample-Rate") ?: 0
        val frames = number("X-SoundQ-Preview-Frames") ?: 0
        val encodings = reply.headers.values("Content-Encoding")
        if (type?.type != "audio" || type.subtype != "mpeg" || reply.headers.values("Content-Type").size != 1 ||
            length !in 1L..MAX_BYTES || reply.body.contentLength() != length ||
            (rate != 44_100L && rate != 48_000L) || frames !in 1L..(MAX_SECONDS * rate) ||
            (encodings.isNotEmpty() && !encodings.singleOrNull().equals("identity", ignoreCase = true)) ||
            reply.header("Transfer-Encoding") != null || reply.header("Content-Range") != null
        ) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        expected?.let { copy ->
            val request = activeCall?.request()
            val sent = reply.networkResponse?.request
            if (request == null || sent == null || request.url != sent.url || sent.method != "GET" ||
                request.header("Authorization") != sent.header("Authorization") || reply.cacheResponse != null ||
                !reply.cacheControl.noStore || reply.headers.values("X-SoundQ-Preview-Length") != listOf("full") ||
                reply.headers.values("X-SoundQ-Recording-Id") != listOf(copy.recording.value) ||
                reply.headers.values("X-SoundQ-Source-Id") != listOf(copy.sourceId))
                throw SafeFailure(SafeFailure.Reason.InvalidResponse)
            // The native player accepts other formats and downmixes mono. The catalog never does.
            val prefix = reply.body.source().peek()
            if (prefix.rangeEquals(0, okio.ByteString.of(73, 68, 51))) {
                prefix.skip(5)
                val flags = prefix.readByte().toInt()
                var tag = 0L
                repeat(4) {
                    val n = prefix.readByte().toInt()
                    if (n < 0) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                    tag = tag * 128 + n
                }
                if (tag > length - 14) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                prefix.skip(tag + if (flags and 16 != 0) 10 else 0)
            }
            val header = prefix.readInt()
            if (header ushr 17 != 0x7ffd || (header ushr 12 and 15) !in 1..14 ||
                (header ushr 10 and 3) != (if (rate == 44_100L) 0 else 1) || (header ushr 6 and 3) == 3)
                throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        }
        sampleRate = rate
        this.frames = frames
        input = reply.body.byteStream()
        remaining = length.toInt()
        durationMs = frames * 1000 / rate
        longArrayOf(length, rate, frames)
    }

    fun readEncoded(bytes: ByteArray, offset: Int = 0, count: Int = bytes.size): Int = guarded {
        val stream = checkNotNull(input)
        if (remaining == 0) {
            if (stream.read() != -1) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
            -1
        } else {
            val read = stream.read(bytes, offset, minOf(remaining, count))
            if (read <= 0) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
            remaining -= read
            read
        }
    }

    internal var sampleRate = 0L
        private set
    internal var frames = 0L
        private set
    val canceled get() = retired
    internal val requestActive get() = synchronized(ownership) { activeCall != null && !retired }
    // A sealed standby has closed HTTP already. Retiring its slot must still wake the
    // waiter and interrupt any in-flight source revalidation before another load.
    @Volatile internal var onStandbyCancelled: (() -> Unit)? = null
    fun cancel() {
        val call=synchronized(ownership) { retired=true;activeCall }
        call?.cancel()
        onStandbyCancelled?.invoke()
    }

    fun close() { closeResponse() }

    private fun closeResponse() {
        val retiring = response
        response = null
        input = null
        try {retiring?.close()} finally {synchronized(ownership) {activeCall=null}}
    }

    private companion object {
        const val MAX_SECONDS = 600L // The early-start limit of the native MP3 reader.
        const val MAX_BYTES = 10_000_000L // Ten minutes at the server's 128 kbps, with headroom.
    }
}
