package com.soundq.android.cacheprobe

import com.soundq.android.data.*
import com.soundq.android.data.offline.DownloadStatus
import java.io.File
import java.nio.file.Files
import java.util.concurrent.ConcurrentHashMap
import mockwebserver3.MockResponse
import okio.Buffer
import org.junit.Assert.*
import org.junit.Test

class SelectedAudioAuthorityTest {
    @Test fun deviceIntentRequiresTheExactExplicitCopyEvenWhenAnOnlineCacheHitExists() {
        HttpsFixture().use { tls ->
            val dir = Files.createTempDirectory(File(requireNotNull(System.getenv("TMPDIR"))).toPath(), "local-intent").toFile().canonicalFile
            try {
                val session = AccountSession(tls.endpoint, MemoryStore())
                assertTrue(session.accept(session.beginIntent(), SecretTokens("a", "r", "A")))
                val online = session.capture()!!
                val track = Track(TrackId(7), "Selected")
                val uri = Uri.parse("soundq://track/7/local")
                val graph = CacheGraph(dir, session, tls.client)
                val grants = ConcurrentHashMap<String, MediaGrant>()
                fun sample(grant: MediaGrant): ByteArray {
                    grants[uri.toString()] = grant
                    val source = SignedAudioDataSource(graph, grants)
                    try {
                        assertEquals(2L, source.open(DataSpec(uri, position = 1, length = 2)))
                        val bytes = ByteArray(2)
                        assertEquals(2, source.read(bytes, 0, 2))
                        assertEquals(C.RESULT_END_OF_INPUT, source.read(bytes, 0, 2))
                        return bytes
                    } finally { source.close() }
                }
                fun refused(grant: MediaGrant, reason: SafeFailure.Reason = SafeFailure.Reason.AudioUnavailable) {
                    assertEquals(reason, (runCatching { sample(grant) }.exceptionOrNull() as? SafeFailure)?.reason)
                }
                graph.temporaryAudio.begin(online, track.id, 4)!!.use {
                    it.append(byteArrayOf(9,8,7,6), 0, 4); assertTrue(it.finish())
                }
                graph.downloads.load(online)
                tls.reply("""{"urls":[{"trackId":7,"url":"${tls.server.url("/media/7.wav")}","expiresAt":"2030-01-01T00:00:00Z","contentType":"audio/wav","sizeBytes":4}]}""")
                tls.server.enqueue(MockResponse.Builder().body(Buffer().write(byteArrayOf(1,2,3,4))).build())
                graph.downloads.transfer(graph.downloads.claim(online, track) { true }!!)
                assertEquals(DownloadStatus.Complete, graph.downloads.state.value.rows.single().status)
                tls.reply("{}", 403) // Unexpected descriptor dispatch must fail promptly.
                val explicit = MediaGrant(online, track.id, localOnly = true)
                assertArrayEquals(byteArrayOf(2,3), sample(explicit))
                refused(MediaGrant(online, track.id, originalOnly = true))
                val audio = dir.resolve("device-downloads").walkTopDown().single { it.extension == "audio" }
                val corrupt = byteArrayOf(4,3,2,1)
                audio.writeBytes(corrupt)
                refused(explicit)
                assertEquals(DownloadStatus.Failed, graph.downloads.state.value.rows.single().status)
                assertArrayEquals(byteArrayOf(8,7), sample(MediaGrant(online, track.id)))
                session.failure(session.beginIntent(), SafeFailure.Reason.Network)
                assertTrue(session.useDeviceDownloads())
                val offline = session.capture()!!
                refused(explicit, SafeFailure.Reason.Retired)
                refused(MediaGrant(offline, track.id))
                assertArrayEquals(corrupt, audio.readBytes())
                audio.writeBytes(byteArrayOf(1,2,3,4))
                assertArrayEquals(byteArrayOf(2,3), sample(MediaGrant(offline, track.id, localOnly = true)))
                assertEquals(2, tls.server.requestCount)
            } finally { dir.deleteRecursively() }
        }
    }
}
