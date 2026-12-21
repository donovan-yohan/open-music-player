package com.soundq.android.cacheprobe

import com.soundq.android.data.*
import com.soundq.android.data.offline.DownloadStatus
import java.io.File
import java.nio.file.Files
import java.util.concurrent.ConcurrentHashMap
import jdk.jfr.Recording
import jdk.jfr.consumer.RecordingFile
import mockwebserver3.MockResponse
import okio.Buffer
import org.junit.Assert.*
import org.junit.Test

/** Count actual host file reads during the extracted production open, before the first playback read. */
class SelectedAudioLookupTest {
    private fun audioReads(dir: File, action: () -> Unit): Map<Long, Long> {
        val trace = dir.resolve("lookup.jfr").toPath()
        Recording().use { recording ->
            recording.enable("jdk.FileRead").withoutThreshold().withoutStackTrace()
            recording.start()
            action()
            recording.stop()
            recording.dump(trace)
        }
        // Each test artifact has a distinct size. Ignore the bounded index/receipts and non-fixture IO.
        return RecordingFile.readAllEvents(trace).filter { it.eventType.name == "jdk.FileRead" }
            .mapNotNull { event ->
                val path = event.getString("path") ?: return@mapNotNull null
                if (!path.startsWith(dir.path + File.separator) || !path.endsWith(".audio")) return@mapNotNull null
                val count = event.getLong("bytesRead")
                if (count > 0) File(path).length() to count else null
            }.groupBy({ it.first }, { it.second }).mapValues { it.value.sum() }
    }

    @Test fun playbackOpensReadOnlySelectedAudioOnColdAndLoadedStores() {
        HttpsFixture().use { tls ->
            val dir = Files.createTempDirectory(File(requireNotNull(System.getenv("TMPDIR"))).toPath(), "selected-audio").toFile().canonicalFile
            try {
                val session = AccountSession(tls.endpoint, MemoryStore())
                assertTrue(session.accept(session.beginIntent(), SecretTokens("a", "r", "A")))
                val scope = session.capture()!!
                fun graph() = CacheGraph(dir, session, tls.client)
                val loaded = graph()
                val selected = ByteArray(65539) { it.toByte() }
                val unrelated = ByteArray(1048579) { (it + 1).toByte() }
                val cached = ByteArray(32771) { (it + 2).toByte() }
                val otherCache = ByteArray(524291) { (it + 3).toByte() }
                fun enqueue(id: Long, data: ByteArray) {
                    tls.reply("""{"urls":[{"trackId":$id,"url":"${tls.server.url("/media/$id.wav")}","expiresAt":"2030-01-01T00:00:00Z","contentType":"audio/wav","sizeBytes":${data.size}}]}""")
                    tls.server.enqueue(MockResponse.Builder().body(Buffer().write(data)).build())
                }
                loaded.downloads.load(scope)
                for ((id, data) in listOf(7L to selected, 8L to unrelated)) {
                    enqueue(id, data)
                    loaded.downloads.transfer(loaded.downloads.claim(scope, Track(TrackId(id), "Track $id")) { true }!!)
                    assertEquals(DownloadStatus.Complete, loaded.downloads.state.value.rows.last().status)
                }
                for ((id, data) in listOf(9L to cached, 7L to otherCache)) {
                    loaded.temporaryAudio.begin(scope, TrackId(id), data.size.toLong())!!.use {
                        it.append(data, 0, data.size)
                        assertTrue(it.finish())
                    }
                }
                fun open(g: CacheGraph, id: Long, data: ByteArray): Map<Long, Long> {
                    val uri = Uri.parse("soundq://track/$id/example")
                    val grants = ConcurrentHashMap<String, MediaGrant>()
                    grants[uri.toString()] = MediaGrant(scope, TrackId(id))
                    val source = SignedAudioDataSource(g, grants)
                    try {
                        val reads = audioReads(dir) { assertEquals(data.size.toLong(), source.open(DataSpec(uri))) }
                        val sample = ByteArray(13)
                        var offset = 0
                        while (offset < sample.size) {
                            val n = source.read(sample, offset, sample.size - offset)
                            assertTrue(n > 0)
                            offset += n
                        }
                        assertArrayEquals(data.copyOf(sample.size), sample)
                        return reads
                    } finally { source.close() }
                }
                fun once(vararg audio: ByteArray) = audio.associate { it.size.toLong() to it.size.toLong() }
                // Positive control for the recorder, including the unrelated file.
                assertEquals(once(selected, unrelated), audioReads(dir) { loaded.downloads.load(scope) })
                assertEquals(once(cached, otherCache), audioReads(dir) { loaded.temporaryAudio.status() })
                val reads = linkedMapOf(
                    "cold download" to open(graph(), 7, selected), "loaded download" to open(loaded, 7, selected),
                    "cold cache" to open(graph(), 9, cached), "loaded cache" to open(loaded, 9, cached),
                )
                assertEquals(4, tls.server.requestCount)
                val remote = ByteArray(512) { 42 }
                enqueue(10, remote)
                reads["cold miss"] = open(graph(), 10, remote)
                enqueue(10, remote)
                reads["loaded miss"] = open(loaded, 10, remote)
                assertEquals(8, tls.server.requestCount)
                assertEquals(mapOf(
                    "cold download" to once(selected), "loaded download" to once(selected),
                    "cold cache" to once(cached), "loaded cache" to once(cached),
                    "cold miss" to emptyMap(), "loaded miss" to emptyMap(),
                ), reads)
            } finally { dir.deleteRecursively() }
        }
    }
}
