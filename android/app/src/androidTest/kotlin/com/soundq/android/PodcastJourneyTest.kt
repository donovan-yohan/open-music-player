package com.soundq.android

import android.net.Uri
import android.provider.MediaStore
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.AuthState
import com.soundq.android.data.deviceaudio.DeviceAudio
import com.soundq.android.data.deviceaudio.DeviceFileId
import com.soundq.android.data.deviceaudio.DomainFile
import com.soundq.android.data.deviceaudio.OriginalMetadata
import com.soundq.android.data.deviceaudio.ProviderObjectId
import com.soundq.android.data.podcast.EpisodeCopy
import com.soundq.android.data.podcast.EpisodeFormat
import com.soundq.android.data.podcast.PendingEpisode
import com.soundq.android.data.podcast.PendingWrite
import com.soundq.android.data.podcast.PodcastEpisode
import com.soundq.android.data.podcast.PodcastFiles
import com.soundq.android.playback.PlaybackRef
import com.soundq.android.playback.QueueSnapshotStore
import com.soundq.android.playback.nativeengine.NativeCallbackPlayer
import com.soundq.android.playback.nativeengine.OriginalDescriptorCustody
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockResponseBody
import mockwebserver3.RecordedRequest
import okio.BufferedSink
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TestName
import java.time.Instant
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** IsolatedCallbackFixtureRunner with file access, on a disposable emulator. The HTTPS publisher
 * fixture sends generated MP3 frames; MediaStore, Library, playback and bookmarks are production. */
@androidx.test.filters.SdkSuppress(minSdkVersion = 29)
class PodcastJourneyTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()
    @get:Rule val test = TestName()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private val app get() = instrumentation.targetContext.applicationContext as IsolatedCallbackFixtureApplication
    private val graph get() = app.graph
    private val phone get() = graph.phoneAudio
    private val playback get() = graph.controller.state.value
    private val server get() = ProductTransportFixture.server
    private lateinit var prior: Dispatcher
    private lateinit var covers: CoverFixture
    /** One journey stays with a server from before /discover/music, where one field searches music and podcasts. */
    private val older get() = test.methodName == "rejectedAudioLeavesNoFileAndRetryTracksOnlyTheExactPublishedCopy"
    private val id = UUID.randomUUID().toString().replace("-", "").repeat(2)
    private val title = "NF42: Night Drive"
    private val show = "Night Frequencies"
    private val gets = AtomicInteger()
    private val release = CountDownLatch(1)
    private val queries = java.util.concurrent.CopyOnWriteArrayList<String>()
    private val frame by lazy { instrumentation.context.assets.open("streaming-codecs/repeatable-mp3-frame.bin").use { it.readBytes() } }
    private val frames = 12600 * 32000 / 1152
    private val length get() = frame.size.toLong() * frames
    private val files get() = graph.podcasts.files
    private val receipt get() = files.copies.value?.get(id)
    private val player get() = app.callbackPlayer as NativeCallbackPlayer
    @Volatile private var holdFirst = false
    @Volatile private var rejectFirst = false
    @Volatile private var shortEpisode = false

    private fun json(body: String) = MockResponse.Builder().addHeader("Content-Type", "application/json").body(body).build()
    private fun audio(hold: Boolean): MockResponse = MockResponse.Builder()
        .addHeader("Content-Type", "audio/mpeg").addHeader("X-SoundQ-Episode-Id", id)
        .body(object : MockResponseBody {
            override val contentLength = length
            override fun writeTo(sink: BufferedSink) {
                val packet = ByteArray(100 * frame.size) { frame[it % frame.size] }
                repeat(frames / 100) { n ->
                    sink.write(packet)
                    if (hold && n == 50) {
                        sink.flush()
                        check(release.await(45, TimeUnit.SECONDS))
                    }
                }
            }
        }).build()

    @Before fun openDiscover() {
        assertTrue("Allow file access on the fixture package first", phone.platform.storageAllowed())
        assertTrue(length > 128L * 1024 * 1024)
        prior = server.dispatcher
        covers = CoverFixture(app.fixtureClient)
        val music = DiscoverMusicFixture(prior).also { it.older = older }
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.url.encodedPath
                if (path in listOf("/api/v1/catalog/search", "/api/v1/catalog/releases"))
                    return MockResponse.Builder().addHeader("Content-Type", "application/json").addHeader("X-SoundQ-Sources", "rss")
                        .body("""{"sequence":22,"asOf":"${Instant.now()}","results":[],"hasMore":false,"offersEnabled":true}""").build()
                if (path == "/api/v1/discover/music") return music.dispatch(request)
                if (!path.startsWith("/api/v1/discovery/podcasts")) return prior.dispatch(request)
                check(request.method == "GET" && !request.headers["Authorization"].isNullOrEmpty())
                if (path == "/api/v1/discovery/podcasts/$id/audio") {
                    val count = gets.incrementAndGet()
                    if (!rejectFirst && !shortEpisode) return audio(count == 1 && holdFirst)
                    val data = if (rejectFirst && count == 1) ByteArray(8192) else ByteArray(frame.size * 300) { frame[it % frame.size] }
                    return MockResponse.Builder().addHeader("Content-Type", "audio/mpeg").addHeader("X-SoundQ-Episode-Id", id)
                        .body(okio.Buffer().write(data)).build()
                }
                check(path == "/api/v1/discovery/podcasts")
                val query = request.url.queryParameter("q").orEmpty()
                queries.add(query)
                if (query != "NF june") return json("""{"enabled":true,"partial":false,"hasMore":false,"results":[]}""")
                return json("""{"enabled":true,"partial":false,"period":"June 2026","showMatch":true,"hasMore":false,
                    "results":[{"id":"$id","showId":"nf","show":"$show","title":"$title","date":"2026-06-03",
                    "durationMs":12600000,"sizeBytes":$length,"mediaType":"audio/mpeg","hasArtwork":false,
                    "summary":"A long drive through the mountains."}]}""")
            }
        }
        compose.signInThroughSettings("podcast@example.test", "fixture-only-password") { graph.session.state.value is AuthState.SignedIn }
        compose.waitUntil(15_000) { phone.state.value.let { it.ready && it.permission && !it.refreshing } }
        assertNull(receipt)
        compose.onAllNodesWithText("Discover").filterToOne(hasClickAction()).performClick()
        if (older) {
            // Only its first answer says that a server is an older one. The words stay, and the field is for both from then on.
            field("Search music").performTextReplacement("NF")
            field("Music and podcast search query").assertTextContains("NF").performTextReplacement("NF june")
            assertEquals("Asked once", 1, music.sent("/discover/music").size)
        } else {
            field("Search music").performTextReplacement("NF june")
            openPodcasts(music)
        }
        episode("Save to phone")
        assertTrue("Actual query missing", queries.contains("NF june"))
        assertEquals(0, gets.get())
        assertTrue(playback.queue.isEmpty())
    }

    private fun field(label: String): SemanticsNodeInteraction {
        val field = hasContentDescription(label) and hasSetTextAction()
        compose.waitUntil(15_000) { compose.onAllNodes(field).fetchSemanticsNodes().isNotEmpty() }
        return compose.onNode(field)
    }

    /** All is music alone. The episode is under its own tab, with the words that are already typed. */
    private fun openPodcasts(music: DiscoverMusicFixture) {
        val song = music.rows("love").let { rows -> (0 until rows.length()).map(rows::getJSONObject).first { it.getString("kind") == "song" } }
        val row = hasContentDescription(song.getString("title"), substring = true) and hasClickAction()
        compose.waitUntil(15_000) { compose.onAllNodes(row).fetchSemanticsNodes().isNotEmpty() }
        compose.waitUntil(15_000) { !graph.discovery.state.value.searchActive }
        fun podcasts() = listOf(title, show).sumOf { words ->
            compose.onAllNodes(hasText(words, substring = true) or hasContentDescription(words, substring = true), useUnmergedTree = true).fetchSemanticsNodes().size
        }
        val list = compose.onNodeWithTag("discover-list")
        var index = 0
        do { assertEquals("All shows music alone", 0, podcasts()) } while (runCatching { list.performScrollToIndex(index++) }.isSuccess)
        assertFalse("Podcasts are asked about in their own tab", queries.contains("NF june"))
        list.performScrollToIndex(0)
        captureListeningStage("podcast-all-is-music")
        compose.onNode(hasText("Podcasts") and SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Tab)).performScrollTo().performClick()
        field("Podcast search query").assertTextContains("NF june")
    }

    private fun episode(status: String): SemanticsNodeInteraction {
        val matcher = hasContentDescription("$title, $show · 3 Jun 2026, $status", substring = true) and hasClickAction()
        compose.waitUntil(15_000) { compose.onAllNodes(matcher).fetchSemanticsNodes().size == 1 }
        return compose.onNode(matcher).performScrollTo().assertIsDisplayed()
    }

    private fun indexed(copy: EpisodeCopy): DeviceAudio? = phone.state.value.snapshot?.files?.singleOrNull(copy::matches)

    private fun awaitOutput(ref: PlaybackRef.Device, afterMs: Long, started: Long) {
        compose.waitUntil(25_000) {
            val p = playback
            if (p.error != null) fail("Playback refused: ${p.error}")
            if (!p.isPlaying || p.selectedDeviceOwner?.ref != ref || p.queue.singleOrNull()?.ref != ref) return@waitUntil false
            val native = JSONObject(player.nativeDiagnostics())
            val decks = native.getJSONArray("decks")
            native.optBoolean("coherent") && (0 until decks.length()).any {
                val deck = decks.getJSONObject(it)
                deck.getBoolean("playing") && deck.getBoolean("ready") && deck.getLong("positionMs") > afterMs &&
                    deck.getLong("firstNonSilentRenderNanos") > started
            }
        }
        assertEquals(title, playback.title)
        assertEquals(show, playback.artist)
        assertTrue(playback.durationMs > 10_800_000L)
    }

    private fun drain() {
        // The service also writes a paused checkpoint asynchronously. Revoking the fixture login
        // before Clear reaches disk would restore this episode at the next test's sign-in.
        val hadQueue = playback.queue.isNotEmpty()
        val owner = graph.session.capture()?.accountId ?: "guest"
        val endpoint = graph.endpoint.identity
        val hash = java.security.MessageDigest.getInstance("SHA-256").digest("$endpoint\u0000$owner".toByteArray())
            .joinToString("") { "%02x".format(it) }
        val store = QueueSnapshotStore(graph.directory.resolve(if (owner == "guest") "phone-queue-guest.json" else "queue-$hash.json"))
        compose.runOnIdle { graph.controller.pause() }
        compose.waitUntil(15_000) {
            compose.runOnUiThread { !player.playWhenReady && !player.isPlaying } && !playback.isPlaying
        }
        compose.runOnIdle { graph.controller.clear() }
        try {
            compose.waitUntil(15_000) {
                compose.runOnUiThread { player.mediaItemCount == 0 && player.preparationSettled } &&
                    playback.queue.isEmpty() && phone.originalDescriptorsDrained(null)
            }
        } catch (failure: ComposeTimeoutException) {
            val native = compose.runOnUiThread { "items=${player.mediaItemCount} settled=${player.preparationSettled}" }
            throw AssertionError("Clear not acknowledged: $native projected=${playback.queue.size} " +
                "drained=${phone.originalDescriptorsDrained(null)}", failure)
        }
        if (hadQueue) compose.waitUntil(10_000) { store.read(endpoint, owner)?.items?.isEmpty() == true }
    }

    @Test fun longEpisodeSavesOnceSeeksAndResumesSignedOutFromLibrary() {
        episode("Save to phone").performClick()
        compose.waitUntil(90_000) {
            check(graph.podcasts.progress.value[id]?.failed != true) { "Podcast save failed" }
            receipt?.let { indexed(it) } != null
        }
        val copy = requireNotNull(receipt)
        val row = requireNotNull(indexed(copy))
        assertEquals(length, row.revision.byteLength)
        assertEquals(title, row.metadata.title)
        assertEquals(show, row.metadata.artist)
        assertEquals(1, gets.get())
        assertTrue(playback.queue.isEmpty() && !playback.isPlaying)
        val ref = phone.reference(row)
        val play = episode("Play")
        captureListeningStage("podcast-saved")
        val tapped = System.nanoTime()
        play.performClick()
        awaitOutput(ref, 200, tapped)
        val target = 10_800_000L
        compose.runOnIdle { graph.controller.seek(target) }
        awaitOutput(ref, target + 300, tapped)
        compose.runOnIdle { graph.controller.pause() }
        fun bookmark() = phone.state.value.snapshot?.history?.singleOrNull { it.bookmark?.owner == row.owner }?.bookmark?.positionMs
        compose.waitUntil(25_000) { !playback.isPlaying && (bookmark() ?: 0) >= target }
        episode("Resume")
        captureListeningStage("podcast-bookmarked")
        val position = requireNotNull(bookmark())
        drain()
        compose.retireOrdinarySession(app)
        compose.waitUntil(30_000) { phone.current(graph.session.version()) && indexed(copy) != null &&
            compose.onAllNodesWithContentDescription("Library search query").fetchSemanticsNodes().isNotEmpty() }
        val before = ProductTransportFixture.requests.toList()
        compose.onNodeWithContentDescription("Library search query").performTextReplacement("NF42")
        compose.onNodeWithContentDescription("Search library").performClick()
        val library = hasContentDescription("$title, $show, Phone file · Resume at", substring = true) and hasClickAction()
        compose.waitUntil(15_000) { compose.onAllNodes(library).fetchSemanticsNodes().size == 1 }
        val resume = compose.onNode(library).performScrollTo().assertIsDisplayed()
        val restarted = System.nanoTime()
        resume.performClick()
        awaitOutput(ref, position + 250, restarted)
        compose.runOnIdle { graph.controller.pause() }
        assertNull(graph.session.capture())
        assertEquals(1, gets.get())
        assertEquals(before, ProductTransportFixture.requests.toList())
        captureListeningStage("podcast-offline")
        val scanning = !OriginalDescriptorCustody.drained(setOf(copy.uri))
        val resumed = playback.positionMs
        android.util.Log.i("SoundQPodcastTest", "Saved $length bytes, bookmark $position ms, resumed at $resumed ms, ${gets.get()} GET, guest hash in flight at resume=$scanning")
    }

    // An ordinary collection query hides pending rows even from the writer. Include them so
    // there is a positive observation of *this* row before testing that cancellation removes it.
    @Suppress("DEPRECATION")
    private fun publications(): Map<Long, Int> {
        val audio = MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val columns = arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.IS_PENDING)
        val where = "${MediaStore.MediaColumns.OWNER_PACKAGE_NAME}=? AND ${MediaStore.MediaColumns.RELATIVE_PATH}=?"
        val args = arrayOf(app.packageName, "Podcasts/SoundQ/")
        return app.contentResolver.query(MediaStore.setIncludePending(audio), columns, where, args, null)!!.use { rows ->
            buildMap { while (rows.moveToNext()) put(rows.getLong(0), rows.getInt(1)) }
        }
    }

    @Test fun cancelWhileTransferringRetiresThePendingRow() = interrupt(signOut = false)
    @Test fun accountRetirementWhileTransferringCannotSaveOrPlay() = interrupt(signOut = true)

    private fun interrupt(signOut: Boolean) {
        holdFirst = true
        val before = publications()
        episode("Save to phone").performClick()
        compose.waitUntil(15_000) { graph.podcasts.progress.value[id]?.percent == 1 }
        val inFlight = publications() - before.keys
        assertEquals("No new pending row", listOf(1), inFlight.values.toList())
        assertNull(receipt)
        if (signOut) {
            compose.retireOrdinarySession(app)
        } else {
            episode("Downloading").performClick()
            compose.onNodeWithText("Cancel download").performScrollTo().performClick()
        }
        // Don't release the server tail until the actual pending row is gone.
        compose.waitUntil(15_000) { publications() == before && graph.podcasts.progress.value[id] == null }
        release.countDown()
        if (!signOut) episode("Save to phone")
        assertNull(receipt)
        assertEquals(1, gets.get())
        assertTrue(playback.queue.isEmpty())
    }

    @Test fun startupRecoveryReclaimsOnlyItsUnfinishedFile() {
        val before = publications()
        val episode = PodcastEpisode(id, title, show, null, EpisodeFormat.Mp3, null, null, null, false)
        val pending = PendingEpisode(app, phone.platform, episode, files)
        val data = ByteArray(frame.size * 300) { frame[it % frame.size] }
        try {
            val copy = pending.write(data.inputStream(), data.size.toLong(), { true }) {}
            val original = checkNotNull(PendingWrite.observe(app, phone.platform, Uri.parse(copy.uri)))
            val restart = PodcastFiles(app)
            // Even a correctly named pending row is not ours if its incarnation changed.
            files.begin(id, original.copy(key = "other"))
            restart.recoverAbandoned(phone.platform)
            assertEquals(listOf(1), (publications() - before.keys).values.toList())
            files.begin(id, original)
            restart.recoverAbandoned(phone.platform)
            assertEquals(before, publications())
            restart.recoverAbandoned(phone.platform)
            assertEquals(before, publications())
        } finally { pending.discard() }

        val complete = PendingEpisode(app, phone.platform, episode, files)
        try {
            val copy = complete.write(data.inputStream(), data.size.toLong(), { true }) {}
            val marker = checkNotNull(PendingWrite.observe(app, phone.platform, Uri.parse(copy.uri)))
            files.record(id, copy)
            // A second save sees the same retained rows until the scan publishes. The pending
            // copy fits, but the moment it is published it consumes the last durable slot.
            val retained = List(DomainFile.MAX_RECORDS - 1) { n ->
                DeviceAudio(DeviceFileId(UUID(0, n.toLong())), ProviderObjectId("android-content", "missing-$n"),
                    copy.revision, 1, OriginalMetadata("missing-$n.mp3"), null, emptyList())
            }
            assertTrue(graph.podcasts.hasLibraryRoom(retained))
            complete.publish { true }
            assertFalse("a published copy is waiting for its scan", graph.podcasts.hasLibraryRoom(retained))
            assertTrue(graph.podcasts.hasLibraryRoom(retained.dropLast(1)))
            val scanned = retained.last().copy(objectId = ProviderObjectId("android-content", copy.key))
            assertTrue(graph.podcasts.hasLibraryRoom(retained.dropLast(1) + scanned))
            // Process death between clearing IS_PENDING and removing the write-ahead marker.
            files.begin(id, marker)
            val restarted = PodcastFiles(app)
            restarted.recoverAbandoned(phone.platform)
            assertEquals(listOf(0), (publications() - before.keys).values.toList())
            assertEquals(copy.key, restarted.load()[id]?.key)
            assertEquals(0, gets.get())
        } finally { complete.discard() }
    }

    @Test fun aPublishedEpisodeWaitingForTheScanIsNotMissing() {
        val entered = CountDownLatch(1)
        val resume = CountDownLatch(1)
        shortEpisode = true
        try {
            // Hold admission on the scanner worker, before it has published a loading state.
            phone.refresh {
                entered.countDown()
                resume.await(45, TimeUnit.SECONDS)
            }
            assertTrue(entered.await(10, TimeUnit.SECONDS))
            episode("Save to phone").performClick()
            compose.waitUntil(15_000) { receipt != null && graph.podcasts.progress.value[id] == null }
            val copy = requireNotNull(receipt)
            assertNull(indexed(copy))
            assertEquals(0, publications()[android.content.ContentUris.parseId(Uri.parse(copy.uri))])
            compose.onAllNodesWithContentDescription("File not found", substring = true).assertCountEquals(0)
            episode("Saved to phone · Update library").performClick()
            assertEquals(1, gets.get())
        } finally { resume.countDown() }
        episode("Play")
        assertEquals(1, gets.get())
        assertTrue(playback.queue.isEmpty())
    }

    @Test fun rejectedAudioLeavesNoFileAndRetryTracksOnlyTheExactPublishedCopy() {
        val before = publications()
        rejectFirst = true
        episode("Save to phone").performClick()
        val retry = episode("Download failed · Retry")
        assertEquals(before, publications())
        assertNull(receipt)
        retry.performClick()
        episode("Play")
        val saved = requireNotNull(receipt)
        assertEquals(2, gets.get())
        assertEquals(listOf(0), (publications() - before.keys).values.toList())
        assertEquals(300L * frame.size, saved.length)
        // An unrelated scan can't turn a missing file into a playable or duplicate item.
        val uri = Uri.parse(saved.uri)
        check(phone.platform.identity(uri).key == saved.key)
        assertEquals(1, app.contentResolver.delete(uri, null, null))
        phone.refresh()
        episode("File not found · Save again").performClick()
        episode("Play")
        assertNotEquals(saved.key, requireNotNull(receipt).key)
        assertEquals(listOf(0), (publications() - before.keys).values.toList())
        assertEquals(3, gets.get())
        assertTrue(playback.queue.isEmpty())
    }

    @After fun cleanup() {
        graph.podcasts.progress.value[id]?.let { graph.podcasts.cancel(it.save) }
        release.countDown()
        if (::covers.isInitialized) covers.close()
        if (::prior.isInitialized) server.dispatcher = prior
        // Guest unlock can start another full hash scan even after the queue has cleared.
        // As in phone Delete, reserve this exact original before draining and removing it.
        val saved = receipt
        val fence = saved?.let(::indexed)?.let { checkNotNull(phone.beginFileMutation(phone.reference(it))) }
        try {
            drain()
            if (saved != null) {
                val uri = Uri.parse(saved.uri)
                if (android.content.ContentUris.parseId(uri) in publications()) {
                    check(phone.platform.identity(uri).key == saved.key)
                    assertEquals(1, app.contentResolver.delete(uri, null, null))
                }
                files.record(id, null)
                phone.refresh()
            }
        } finally { fence?.let(phone::endFileMutation) }
        if (graph.session.capture() != null) compose.retireOrdinarySession(app)
    }
}
