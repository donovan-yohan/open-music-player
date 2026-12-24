package com.soundq.android

import androidx.test.platform.app.InstrumentationRegistry
import mockwebserver3.MockResponse
import mockwebserver3.MockResponseBody
import okio.BufferedSink
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Reuses the packaged generated 3s/44.1k stereo fixture. The wire profile starts at Info. */
internal fun previewFixtureBytes(): ByteArray = InstrumentationRegistry.getInstrumentation().context.assets
    .open("listening-mp3/stereo.mp3").use { stream ->
        val asset = stream.readBytes()
        check(asset.copyOfRange(0,3).decodeToString() == "ID3" && asset.size == 73_394)
        asset.copyOfRange(44,asset.size)
    }

/** A generated 128 s/48 kHz song in the 128 kbps layout the server streams. */
internal fun songFixtureBytes(): ByteArray = InstrumentationRegistry.getInstrumentation().context.assets
    .open("performance/track-1.mp3").use { it.readBytes() }.let { check(it.size == 2_049_068); it.copyOfRange(44,it.size) }

internal fun previewFixtureResponse(bytes: ByteArray, held: HeldPreviewTail? = null, rate: Int = 44_100, frames: Int = 132_300): MockResponse =
    MockResponse.Builder().addHeader("Content-Type","audio/mpeg").addHeader("Content-Encoding","identity")
        .addHeader("X-SoundQ-Preview-Sample-Rate",rate).addHeader("X-SoundQ-Preview-Frames",frames)
        .body(object : MockResponseBody {
            override val contentLength = bytes.size.toLong()
            override fun writeTo(sink: BufferedSink) {
                if (held == null) { sink.write(bytes); return }
                sink.write(bytes,0,held.prefixBytes).flush()
                held.prefixSent.countDown()
                check(held.release.await(15,TimeUnit.SECONDS))
                sink.write(bytes,held.prefixBytes,bytes.size-held.prefixBytes).flush()
                held.tailSent.countDown()
            }
        }).build()

/** The default prefix holds just over the first one-second page. */
internal class HeldPreviewTail(val prefixBytes: Int = 32_768) {
    val prefixSent = CountDownLatch(1)
    val release = CountDownLatch(1)
    val tailSent = CountDownLatch(1)
}
