package com.soundq.android.product

import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.HandlerThread
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.compose.runtime.*
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.viewModelScope
import androidx.media3.session.MediaSession
import com.soundq.android.AppGraph
import com.soundq.android.data.*
import com.soundq.android.data.playlists.PlaylistDetailState
import com.soundq.android.data.playlists.PlaylistId
import com.soundq.android.data.preferences.EndOfQueue
import com.soundq.android.product.playlists.CatalogSuggestions
import com.soundq.android.product.playlists.PlaylistDetailScreen
import com.soundq.designsystem.SoundQTheme
import com.soundq.android.playback.*
import com.soundq.android.playback.nativeengine.NativeCallbackCalls
import com.soundq.android.playback.nativeengine.NativeCallbackPlayer
import com.soundq.android.playback.nativeengine.pumpOwner
import kotlinx.coroutines.cancel
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.RecordedRequest
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.*
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowToast
import java.io.File
import java.time.Duration
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** The product root, authenticated TLS client, MediaController and service. Only the renderer is a test double. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = PreviewHandoffApplication::class, qualifiers = "w412dp-h915dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
class CatalogJourneyTest {
    @get:Rule val ui = createAndroidComposeRule<ComponentActivity>()
    private val packets = 230
    private val routes = CopyOnWriteArrayList<String>()
    private val writes = CopyOnWriteArrayList<String>()
    private val ranks = CopyOnWriteArrayList<JSONObject>()
    private val libraryRanks = CopyOnWriteArrayList<JSONObject>()
    private lateinit var player: NativeCallbackPlayer
    private lateinit var owner: Looper
    private lateinit var app: PreviewHandoffApplication
    private lateinit var model: ProductViewModel
    private val radioId = "eee11111-5555-4444-cccc-100000000011"
    private val radioCopy = "fff11111-5555-4444-cccc-100000000011"
    private val radioSong = ENTRY.replace(SONG, radioId).replace(COPY, radioCopy).replace("Beacon", "Harbor")
    private val thirdId = "eee11111-5555-4444-cccc-100000000012"
    private val thirdCopy = "fff11111-5555-4444-cccc-100000000012"
    private val thirdSong = ENTRY.replace(SONG, thirdId).replace(COPY, thirdCopy).replace("Beacon", "Inlet")
    @Volatile private var threeSongs = false
    @Volatile private var startEmpty = false
    @Volatile private var unpublished = false
    @Volatile private var noPlayableRadio = false
    @Volatile private var personal = false
    @Volatile private var noAlbums = false
    @Volatile private var holdSaveReceipt: CountDownLatch? = null
    @Volatile private var alternative = false
    @Volatile private var rejected = false
    @Volatile private var kept = false
    @Volatile private var added = false
    @Volatile private var harborKept = false
    @Volatile private var harborAdded = false
    @Volatile private var inletRejected = false

    private fun streamRank(song: String) = """{"reason":"same_artist","recording":$song}"""
    private fun radioPage(rows: String) = MockResponse.Builder().addHeader("Content-Type", "application/json")
        .addHeader("Cache-Control", "private, no-store")
        .body("""{"algorithmVersion":"context-radio-v3","recommendations":[$rows]}""").build()

    private val server = object : Dispatcher() {
        override fun dispatch(request: RecordedRequest): MockResponse {
            val path = request.url.encodedPath.removePrefix("/api/v1")
            routes += request.target
            if (request.headers["Authorization"] != "Bearer a") return MockResponse.Builder().code(401).build()
            val query = request.url::queryParameter
            val members = listOfNotNull(9L.takeUnless { startEmpty }, 7L.takeUnless { startEmpty },
                11L.takeIf { added }, 12L.takeIf { harborAdded })
            return when (path) {
                "/library" -> {
                    val limit = query("limit")!!.toInt()
                    val tracks = JSONObject(ownedJson(limit)).getJSONArray("tracks")
                    if (!kept) tracks.remove(0)
                    if (harborKept) tracks.put(JSONObject(ownedJson(limit, radioId)).getJSONArray("tracks").getJSONObject(0)
                        .put("id", 12).put("title", "Saved Harbor"))
                    catalogJSON("""{"tracks":$tracks,"total":${tracks.length()},"offset":0,"limit":$limit}""")
                }
                "/playlists" -> catalogJSON("""{"data":[${managementSummary(name = "Field notes", ids = members)}],"limit":20,"offset":0,"total":1}""")
                "/playlists/41/source-sync" -> catalogJSON("""{"eligible":true,"bindingId":1}""")
                "/playlists/41" -> catalogJSON(managementDetail(name = "Field notes", ids = members))
                "/playlists/41/private-tracks" -> {
                    writes += request.body!!.utf8()
                    harborAdded = true
                    catalogJSON("""{"playlist":${managementSummary(name = "Field notes", ids = members + 12L)},"added":[12],"skipped":[]}""")
                }
                "/catalog/releases" -> catalogJSON(catalogPage(if (noAlbums) "" else ALBUM))
                "/me/discovery/taste/imports" -> MockResponse.Builder().addHeader("Content-Type", "application/json")
                    .addHeader("Cache-Control", "private, no-store")
                    .body("""{"revision":"$COPY","songCount":1,"artistCount":1,"samples":[{"artist":"Ária","title":"Summer","weight":70}],"imports":{"youtube":{"songCount":1,"artistCount":1,"samples":[{"artist":"Ária","title":"Summer","weight":70}]},"spotify":{"songCount":0,"artistCount":0,"samples":[]}},"onlineArtistCount":0,"canMatch":false}""").build()
                "/me/discovery/picks" -> {
                    if (!personal) return MockResponse.Builder().code(404).build()
                    val songs = if (kept) "" else ENTRY
                    val recent = JSONObject(radioSong).put("releaseDate", "2026-09-13")
                    MockResponse.Builder().addHeader("Content-Type", "application/json").addHeader("Cache-Control", "private, no-store")
                        .body("""{"status":"ready","revision":"$COPY","source":"catalog","songs":[$songs],"releases":[$recent]}""").build()
                }
                "/catalog/search" -> {
                    val songs = if (kept) ownedEntry() else ENTRY
                    catalogJSON(catalogPage(when {
                        query("albumMbid") == GROUP -> songs
                        query("kind") == "artist" -> ARTIST
                        query("kind") == "album" -> ALBUM
                        query("kind") == "song" -> songs
                        query("q") == "pair" -> "$songs,$radioSong,$thirdSong"
                        query("q") == "miss" -> ""
                        else -> "$songs,$ALBUM," + ARTIST.dropLast(1) + ""","version":"British band"}"""
                    }))
                }
                "/catalog/recordings/$SONG/sources" -> catalogJSON(when {
                    kept -> {
                        holdSaveReceipt?.await(10, TimeUnit.SECONDS)
                        catalogSources(OWNED, ownedEntry())
                    }
                    alternative -> catalogSources("$SOURCE,${SOURCE.replace(COPY, SECOND)}")
                    rejected -> withHidden(catalogSources())
                    query("lookup") == "providers" -> catalogSources("$SOURCE," + LINK.dropLast(1) +
                        ""","uploadTitle":"Beacon on stage","uploader":"Festival channel","durationMs":130000}""")
                    else -> catalogSources().dropLast(1) + ""","hiddenSources":[]}"""
                })
                "/catalog/recordings/$thirdId/sources" -> catalogJSON(if (inletRejected)
                    catalogSources("", thirdSong.replace(""""sourceId":"$thirdCopy","canSave":true""", """"canSave":false"""))
                    else catalogSources(SOURCE.replace(COPY, thirdCopy), thirdSong))
                "/catalog/recordings/$radioId/sources" -> catalogJSON(if (harborKept)
                    catalogSources(OWNED.replace("trackId\":11", "trackId\":12"), ownedEntry(12).replace(SONG, radioId).replace("Beacon", "Harbor"))
                    else catalogSources(SOURCE.replace(COPY, radioCopy), radioSong))
                "/catalog/recordings/$thirdId/reject" -> {
                    val body = request.body!!.utf8(); writes += body
                    inletRejected = JSONObject(body).getString("sourceId") == thirdCopy
                    catalogJSON("""{"mbid":"$thirdId","sourceId":"$thirdCopy","rejected":true}""")
                }
                "/catalog/recordings/$radioId/save" -> {
                    val body = request.body!!.utf8(); writes += body
                    if (harborKept && JSONObject(body).optLong("trackId") == 12L && JSONObject(body).optLong("playlistId") == 41L) {
                        harborAdded = true
                        return catalogJSON("""{"mbid":"$radioId","trackId":12,"playlistId":41,"saved":false,"added":true}""")
                    }
                    harborKept = JSONObject(body).getString("sourceId") == radioCopy
                    catalogJSON("""{"mbid":"$radioId","trackId":12,"saved":true,"added":false}""")
                }
                "/catalog/release-groups/$GROUP/offers" -> catalogJSON("""{"offers":[{"title":"Beacon archive","indexer":"Local","sizeBytes":2048}],"partial":false}""")
                "/catalog/recordings/$SONG/restore" -> {
                    val body = request.body!!.utf8(); writes += body
                    val key = JSONObject(body)
                    if (!rejected || key.optString("sourceId") != SECOND || key.optString("rejectionId") != CREDIT)
                        return MockResponse.Builder().code(409).build()
                    rejected = false
                    catalogJSON("""{"mbid":"$SONG","sourceId":"$SECOND","rejectionId":"$CREDIT","rejected":false}""")
                }
                "/catalog/recordings/$SONG/reject" -> {
                    val body = request.body!!.utf8(); writes += body
                    rejected = JSONObject(body).getString("sourceId") == SECOND
                    catalogJSON("""{"mbid":"$SONG","sourceId":"$SECOND","rejected":true}""")
                }
                "/catalog/recordings/$SONG/save" -> {
                    val body = request.body!!.utf8(); writes += body
                    kept = JSONObject(body).optString("sourceId") == if (alternative) SECOND else COPY
                    added = kept && JSONObject(body).optInt("playlistId") == 41
                    catalogJSON(if (added) ADDED else """{"mbid":"$SONG","trackId":11,"saved":true,"added":false}""")
                }
                "/radio/recommendations" -> {
                    val body = JSONObject(request.body!!.utf8())
                    check(request.method == "POST" && body.getInt("limit") == 5)
                    val omitted = body.optJSONArray("excludeMbids")?.toString().orEmpty()
                    if (body.getString("sources") == "catalog") {
                        ranks += body
                        if (unpublished) return unpublishedIndex()
                        val songs = listOfNotNull(ENTRY.takeUnless { kept }, radioSong,
                            thirdSong.takeIf { threeSongs }).filterNot { JSONObject(it).getString("mbid") in omitted }
                        return radioPage(if (noPlayableRadio) "" else songs.joinToString(",") { streamRank(it) })
                    }
                    libraryRanks += body
                    check(body.getString("context") == "playlist" && body.getLong("playlistId") == 41L && !body.has("seedTrackIds"))
                    val mix = body.getString("mode") == "mix"
                    val owned = if (mix || unpublished) "Saved Harbor" else "Harbor"
                    val tempo = if (mix) ""","bpm":120.5""" else ""
                    val harbor = """{"track":{"id":12,"title":"$owned","artist":"Ária","durationMs":120000},"reason":"close_tempo"$tempo}"""
                    val rows = buildList {
                        if (!mix && !unpublished && body.getString("sources") == "all") {
                            if (!added && SONG !in omitted) add(streamRank(ENTRY))
                            if (threeSongs && !harborKept && radioId !in omitted) add(streamRank(radioSong))
                        }
                        if ((mix || unpublished || threeSongs) && harborKept && !harborAdded) add(harbor)
                        if (!mix && threeSongs && !unpublished && thirdId !in omitted && body.getString("sources") == "all") add(streamRank(thirdSong))
                    }
                    radioPage(rows.take(2).joinToString(","))
                }
                "/catalog/recordings/$SONG/stream" -> catalogAudio(source = if (alternative) SECOND else COPY, packets = packets).build()
                "/catalog/recordings/$thirdId/stream" -> catalogAudio(thirdId, thirdCopy, packets).build()
                "/catalog/recordings/$radioId/stream" -> catalogAudio(radioId, radioCopy, packets).build()
                // This peer predates Discover's music pages, so the older ones stay in use.
                else -> if (path.startsWith("/discover/")) goRouteMiss() else MockResponse.Builder().code(404).build()
            }
        }
    }

    private fun waitFor(label: String, predicate: () -> Boolean) {
        ui.waitUntil(conditionDescription = label, timeoutMillis = 8000) {
            player.pumpOwner(owner, Duration.ofMillis(25))
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            predicate()
        }
    }
    private fun see(text: String) {
        waitFor(text) { ui.onAllNodesWithText(text).fetchSemanticsNodes().isNotEmpty() }
        ui.onNode(front(hasText(text))).assertIsDisplayed()
    }
    private fun front(matcher: SemanticsMatcher): SemanticsMatcher {
        val dialog = matcher and hasAnyAncestor(isDialog())
        return if (ui.onAllNodes(dialog).fetchSemanticsNodes().isNotEmpty()) dialog else matcher
    }
    private fun tap(text: String) = ui.onNode(front(hasText(text) and hasClickAction())).assertIsDisplayed().performClick()
    private fun icon(name: String) = ui.onNode(front(hasContentDescription(name))).assertIsDisplayed().performClick()
    private fun openListeningQueue() {
        val player = hasAnyAncestor(hasTestTag("player-window"))
        ui.onNode(hasContentDescription("Song radio") and player).assertDoesNotExist()
        ui.onNode(hasContentDescription("Open listening queue") and player).assertIsDisplayed().performClick()
        see("Listening queue")
    }
    private fun browseQueueRadio() {
        openListeningQueue()
        icon("Queue actions"); tap("Browse similar songs")
    }
    private fun search(text: String) { ui.onNodeWithContentDescription("Search music").performTextReplacement(text) }
    private fun capture(name: String, dialog: Boolean = false) {
        val dir = System.getenv("SOUNDQ_CATALOG_CAPTURE") ?: return
        ui.waitForIdle()
        ui.runOnIdle {
            val root = if (dialog) android.view.inspector.WindowInspector.getGlobalWindowViews()
                .last { it.isShown && it.width > 0 && it.height > 0 } else ui.activity.window.decorView
            val bitmap = Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888)
            root.draw(Canvas(bitmap))
            File(dir, "$name.png").outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it)) }
        }
    }

    private fun withApp(content: (@Composable () -> Unit)? = null, cut: Boolean = false, run: () -> Unit) {
        app = RuntimeEnvironment.getApplication() as PreviewHandoffApplication
        app.fixture.server.dispatcher = server
        if (cut) app.renderer = HeldCut(app.hardware)
        app.hardware.publishNaturalEnd = true; app.hardware.previewExtent = 1152L * packets
        val lifecycle = ui.runOnIdle { Robolectric.buildService(SoundQLibraryService::class.java).create() }
        val service = lifecycle.get()
        fun field(name: String, host: Any): Any = checkNotNull(host.javaClass.getDeclaredField(name).apply { isAccessible = true }.get(host))
        player = field("player", service) as NativeCallbackPlayer
        owner = (field("thread", field("owner", player)) as HandlerThread).looper
        val session = field("session", service) as MediaSession
        AppGraph::class.java.getDeclaredField("controllerOwner").apply { isAccessible = true }
            .set(app.graph, lazy { ControllerProjection(app, session.token) })
        model = ui.runOnIdle { ProductViewModel(app) }
        try {
            ui.setContent { if (content == null) ProductApp(model) else content() }
            if (content == null) waitFor("attached owner") { model.playback.value.connection == PlaybackProjection.Connection.Connected && !model.library.value.loading }
            run()
        } finally {
            ui.runOnIdle { model.viewModelScope.cancel(); model.controller.close(); lifecycle.destroy() }
            try { waitFor("native player release") { player.nativeReleased.isDone } }
            finally { app.graph.close(); app.fixture.close(); app.hardware.closeWorkers() }
        }
    }

    @Test fun onlyExplicitOpenDiscoverClearsRetainedSearchAndLoadsPicks() = withApp {
        personal = true
        tap("Discover"); see("For you")
        search("bea"); see("Beacon Hill")
        tap("Home"); tap("Discover"); see("Beacon")
        assertEquals("bea", app.graph.discovery.state.value.draft.text)
        icon("More for Discover"); tap("Settings")
        ui.onNodeWithText("Listening imports").performScrollTo().performClick()
        see("Open Discover")
        val before = routes.count { it.endsWith("/me/discovery/picks") }
        tap("Open Discover"); ui.waitForIdle()
        assertEquals("", app.graph.discovery.state.value.draft.text)
        see("For you")
        assertEquals(before + 1, routes.count { it.endsWith("/me/discovery/picks") })
    }

    @Test fun libraryReadsCoalesceBehindAdmittedPicks() = withApp {
        personal = true
        val first = CountDownLatch(1)
        val second = CountDownLatch(1)
        val invalidations = app.graph.discovery.personalInvalidation
        fun requests() = routes.count { it.endsWith("/picks") }
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val response = server.dispatch(request)
                if (request.target.endsWith("/picks")) {
                    val gate = if (requests() == 1) first else second
                    check(gate.await(20, TimeUnit.SECONDS))
                }
                return response
            }
        }
        try {
            tap("Discover")
            waitFor("daily picks") { requests() == 1 }
            kept = true
            repeat(2) {
                val before = invalidations.value
                ui.runOnIdle { model.refine(LibraryQuery()) }
                waitFor("accepted Library read") { !model.library.value.loading && invalidations.value > before }
            }
            search("bea"); see("Beacon Hill"); search("")
            ui.waitForIdle()
            assertEquals(1, requests())
            first.countDown()
            waitFor("current exclusions") { requests() == 2 }
            ui.onNodeWithText("Beacon").assertDoesNotExist()
            ui.onNodeWithText("For you").assertDoesNotExist()
        } finally {
            first.countDown(); second.countDown()
        }
        see("Harbor")
        ui.onNodeWithText("Beacon").assertDoesNotExist()
        assertEquals(2, requests())
    }

    @Test fun typingDoesNotDiscardTheDailyPicksRequest() = withApp {
        personal = true
        val release = CountDownLatch(1)
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val response = server.dispatch(request)
                if (request.target.endsWith("/picks")) check(release.await(15, TimeUnit.SECONDS))
                return response
            }
        }
        try {
            tap("Discover")
            waitFor("daily picks") { routes.any { it.endsWith("/picks") } }
            search("bea"); see("Beacon")
            ui.onNodeWithText("For you").assertDoesNotExist()
        } finally { release.countDown() }
        search(""); see("For you")
        assertEquals(1, routes.count { it.endsWith("/picks") })
    }

    @Test fun withdrawWhileFirstMatchIsPendingRetiresItsRevision() = withApp {
        val release = CountDownLatch(1)
        val changes = CopyOnWriteArrayList<JSONObject>()
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val path = request.url.encodedPath
                if (!path.contains("/discovery/taste")) return server.dispatch(request)
                val enable = if (path.endsWith("/match")) {
                    val body = JSONObject(request.body!!.utf8())
                    changes += body
                    body.getBoolean("enabled")
                } else null
                if (enable == true) check(release.await(15, TimeUnit.SECONDS))
                val revision = when (enable) { true -> SONG; false -> GROUP; null -> COPY }
                val count = if (enable == true) 1 else 0
                return MockResponse.Builder().addHeader("Content-Type", "application/json").addHeader("Cache-Control", "private, no-store")
                    .body("""{"revision":"$revision","songCount":1,"artistCount":1,"samples":[{"artist":"Ária","title":"Summer","weight":70}],"imports":{"youtube":{"songCount":1,"artistCount":1,"samples":[{"artist":"Ária","title":"Summer","weight":70}]},"spotify":{"songCount":0,"artistCount":0,"samples":[]}},"onlineArtistCount":$count,"canMatch":${count == 0}}""").build()
            }
        }
        try {
            icon("Settings")
            ui.onNodeWithText("Listening imports").performScrollTo().performClick()
            see("Open Discover"); ui.onNodeWithText("Match artists").performScrollTo().performClick(); tap("Match artists")
            waitFor("first lookup") { changes.isNotEmpty() }
            tap("Stop matching"); see("MusicBrainz matching is off.")
        } finally { release.countDown() }
        assertEquals(listOf(true, false), changes.map { it.getBoolean("enabled") })
        assertEquals(listOf(COPY, COPY), changes.map { it.getString("revision") })
        ui.onNodeWithText("Artists matched.").assertDoesNotExist()
    }

    @Test fun savedTasteOpensDiscoverWithoutOnlineMatching() = withApp {
        personal = true
        noAlbums = true
        icon("Settings")
        ui.onNodeWithText("Listening imports").performScrollTo().performClick()
        see("Open Discover"); tap("Open Discover"); see("For you")
        see("Tap + to add a song to your Library.")
        see("Release radar"); see("Harbor"); see("No new albums")
        ui.onNodeWithText("New releases").assertHasNoClickAction()
        assertTrue(routes.none { it.endsWith("/taste/imports/match") })
        assertTrue(writes.isEmpty())
    }

    @Test fun personalDiscoverAddsOnlyTheChosenCopyWithoutPlaying() = withApp {
        personal = true
        tap("Discover"); see("For you"); see("Beacon"); see("Release radar"); see("Harbor")
        assertTrue(writes.isEmpty())
        val receipt = CountDownLatch(1)
        holdSaveReceipt = receipt
        try {
            icon("Add Beacon to Library")
            waitFor("Library refresh before save confirmation") {
                routes.count { it.endsWith("/me/discovery/picks") } >= 2 &&
                    ui.onAllNodesWithText("Beacon").fetchSemanticsNodes().isEmpty()
            }
            assertNotEquals("Added to Library", ShadowToast.getTextOfLatestToast())
        } finally { receipt.countDown() }
        waitFor("confirmed Library save") { app.graph.catalogEdits.state.value?.outcome == MutationOutcome.Confirmed }
        waitFor("confirmed Library receipt outlives the row") { ShadowToast.getTextOfLatestToast() == "Added to Library" }
        see("Harbor")
        val count = ShadowToast.shownToastCount()
        tap("Home"); tap("Discover"); see("Harbor")
        assertEquals(count, ShadowToast.shownToastCount())
        assertEquals(listOf("""{"sourceId":"$COPY"}"""), writes.toList())
        assertTrue(model.playback.value.queue.isEmpty()); assertTrue(app.hardware.played.isEmpty())
        assertTrue(routes.none { "/stream" in it })
    }

    @Test fun catalogFirstDiscoverScopedBrowseSourcesAndExplicitOffer() = withApp {
        fun discoveryReads() = routes.filter { "/discovery/" in it }
        val personalRead = listOf("/api/v1/me/discovery/picks")
        tap("Discover"); see("Beacon Hill"); capture("releases")
        waitFor("private recommendations on an empty search") { discoveryReads().isNotEmpty() }
        assertEquals(personalRead, discoveryReads())
        search("bea"); see("Beacon"); see("Beacon Hill"); ui.onNodeWithContentDescription("Ária, Artist, British band").assertIsDisplayed()
        ui.onAllNodesWithText("Beacon").assertCountEquals(1)
        capture("results")
        assertEquals(1, routes.count { "/catalog/search?" in it })
        assertEquals(personalRead, discoveryReads())
        assertTrue(routes.none { "/sources" in it || "/offers" in it })
        tap("Artists"); see("Ária"); tap("Ária"); see("Discography"); see("Beacon")
        assertTrue(routes.any { "artistMbid=$CREDIT" in it })
        tap("Albums"); see("Beacon Hill"); tap("Beacon Hill"); see("Editions and tracklist"); see("Beacon")
        assertTrue(routes.any { "albumMbid=$GROUP" in it }); assertTrue(routes.none { "/offers" in it })
        tap("Find release"); see("Beacon archive"); icon("Close Release results")
        assertEquals(1, routes.count { "/offers" in it })
        icon("Back"); see("Discography"); icon("Back"); ui.onNodeWithText("Artists").assertIsSelected()
        tap("All"); see("Beacon"); icon("More for Beacon"); see("Play full song")
        assertTrue(routes.none { "lookup=providers" in it }); assertTrue(writes.isEmpty())
        tap("Find more"); see("Open SoundCloud"); capture("sources", dialog = true)
        ui.onNodeWithText("Possible match", substring = true).assertIsDisplayed()
        ui.onNodeWithText("Beacon on stage · Festival channel · 2:10", substring = true).assertIsDisplayed()
        val wrong = ui.onAllNodesWithText("Wrong version")
        wrong.assertCountEquals(2); wrong[1].performScrollTo().performClick()
        see("Source removed"); ui.onNodeWithText("Open SoundCloud").assertDoesNotExist()
        assertEquals(listOf("""{"sourceId":"$SECOND"}"""), writes.toList())
        icon("Close Sources"); icon("More for Beacon"); see("Play full song")
        capture("hidden", dialog = true)
        ui.onNodeWithText("SoundCloud · synthetic/beacon").performScrollTo().assertIsDisplayed()
        ui.onNodeWithText("Undo").performScrollTo().performClick(); see("Wrong version undone")
        assertFalse(rejected); ui.onNodeWithText("Undo").assertDoesNotExist()
        ui.onNodeWithText("Open SoundCloud").assertDoesNotExist()
        assertEquals("""{"sourceId":"$SECOND","rejectionId":"$CREDIT"}""", writes.last())
        assertEquals(2, writes.size)
        icon("Close Sources"); search("miss"); see("No matches"); see("Other uploads")
        assertEquals(1, routes.count { "lookup=providers" in it }); assertTrue(routes.none { "/stream?" in it })
        assertEquals(personalRead, discoveryReads())
    }

    @Test fun explicitSecondCopyKeepsThatCopyAndTheSameRowThenOpensTheVerifiedLibrarySong() = withApp {
        alternative = true
        tap("Discover"); see("Beacon Hill"); search("bea"); see("Beacon")
        icon("More for Beacon"); see("Play copy 1"); tap("Play copy 2")
        waitFor("selected second full song") { model.playback.value.isPlaying && app.graph.catalogNow.value?.song?.sourceId == SECOND }
        assertEquals("/api/v1/catalog/recordings/$SONG/stream?sourceId=$SECOND", routes.single { "/stream?" in it })
        assertTrue(writes.isEmpty()); assertTrue(model.playback.value.queue.isEmpty())
        tap("Keep"); see("In Library")
        assertEquals(listOf("""{"sourceId":"$SECOND"}"""), writes.toList())
        tap("Exit"); waitFor("temporary decks released") { app.hardware.empty() && model.playback.value.source == PlaybackSource.Queue }
        tap("Beacon")
        waitFor("owned song used its verified Library metadata") {
            model.playback.value.let { it.title == "Saved Beacon" && it.isPlaying && it.queue.singleOrNull()?.trackId == 11L }
        }
        assertNull(app.graph.catalogNow.value)
        assertEquals(1, routes.count { "/stream?" in it }); assertEquals(1, routes.count { "/catalog/search?" in it })
        assertTrue(routes.none { "lookup=providers" in it })
    }

    private fun keepFromSources(title: String) {
        icon("More for $title"); see("Play full song"); tap("Keep")
        see("Play from Library"); icon("Close Sources")
    }

    @Test fun keepingTwoSongsRetainsBothRowsAndThePlayingSongsKeepState() = withApp {
        tap("Discover"); see("Beacon Hill"); search("pair"); see("Harbor")
        tap("Beacon"); see("Keep"); tap("Keep"); see("In Library")
        keepFromSources("Harbor")
        ui.onAllNodesWithText("Keep").assertCountEquals(0)
        ui.onAllNodesWithText("In Library", substring = true).assertCountEquals(3)
        tap("Exit"); waitFor("temporary song closed") { app.graph.catalogNow.value == null }
        tap("Beacon")
        waitFor("row plays verified Library track") { model.playback.value.queue.singleOrNull()?.trackId == 11L }
        assertEquals(1, routes.count { "/stream?" in it })
        assertEquals(listOf("""{"sourceId":"$COPY"}""", """{"sourceId":"$radioCopy"}"""), writes.toList())
    }

    @Test fun unrelatedKeepCannotBringBackARejectedCopy() = withApp {
        tap("Discover"); see("Beacon Hill"); search("pair"); see("Inlet")
        icon("More for Inlet"); see("Play full song"); tap("Wrong version"); see("Source removed"); icon("Close Sources")
        keepFromSources("Beacon")
        tap("Inlet")
        waitFor("row opens sources instead of playing rejected copy") {
            ui.onAllNodesWithText("No sources found").fetchSemanticsNodes().isNotEmpty() || routes.any { "/stream?" in it }
        }
        assertTrue(routes.none { "/stream?" in it }); see("No sources found")
        icon("Close Sources"); search("miss"); see("No matches")
        // Even a rank read that repeats the old source ID cannot undo Wrong version.
        search("pair"); see("Inlet"); tap("Inlet")
        waitFor("repeated copy opens sources") {
            ui.onAllNodesWithText("No sources found").fetchSemanticsNodes().isNotEmpty() || routes.any { "/stream?" in it }
        }
        assertTrue(routes.none { "/stream?" in it }); see("No sources found")
        assertEquals(listOf("""{"sourceId":"$thirdCopy"}""", """{"sourceId":"$COPY"}"""), writes.toList())
    }

    @Test fun logoutClearsCompletedCatalogObservations() = withApp {
        tap("Discover"); see("Beacon Hill"); search("bea"); see("Beacon")
        keepFromSources("Beacon")
        val changes = app.graph.catalogEdits.state
        assertEquals(MutationOutcome.Confirmed, changes.value?.outcome)
        ui.runOnIdle { app.graph.session.retire() }
        waitFor("completed catalog edits cleared") { changes.value == null }
        assertEquals(1, writes.size)
    }

    @Test fun newUnownedRankDoesNotBorrowAnEarlierKeep() = withApp {
        tap("Discover"); see("Beacon Hill"); search("bea"); see("Beacon")
        keepFromSources("Beacon")
        kept = false
        search("fresh")
        waitFor("new search settled") { app.graph.discovery.state.value.results?.query == "fresh" }
        see("Beacon"); ui.onAllNodesWithText("In Library", substring = true).assertCountEquals(0)
        tap("Beacon"); see("Keep"); assertEquals(1, routes.count { "/stream?" in it })
    }

    @Test fun localRecommendationOpensTheExactRecordingWithoutSearchingByName() = withApp {
        val requests = CopyOnWriteArrayList<String>()
        val song = JSONObject(snapshotSong).apply { remove("indexRef") }
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                requests += request.target
                return when (request.url.encodedPath.removePrefix("/api/v1")) {
                    "/catalog/releases" -> unpublishedIndex()
                    "/me/discovery/picks" -> MockResponse.Builder().addHeader("Content-Type", "application/json")
                        .addHeader("Cache-Control", "private, no-store")
                        .body("""{"status":"ready","revision":"$COPY","source":"index","songs":[$song],"releases":[],"indexAsOf":"2026-12-20T00:00:00Z","indexRefs":{"$SONG":"$snapshotRef"}}""").build()
                    "/catalog/recordings/$SONG/sources" -> catalogJSON(eligible("", snapshotSong))
                    "/catalog/recordings/$SONG/soulseek" -> {
                        writes += request.body!!.utf8()
                        catalogJSON(peerPage())
                    }
                    else -> server.dispatch(request)
                }
            }
        }
        tap("Discover"); see("Beacon"); tap("Beacon"); see("Search Soulseek")
        ui.onNodeWithText("Play beyond Library").assertDoesNotExist()
        assertTrue(writes.isEmpty())
        assertEquals("/api/v1/catalog/recordings/$SONG/sources?indexRef=$snapshotRef", requests.single { "/sources" in it })
        tap("Search Soulseek"); see("Soulseek · Reported by peers, not verified")
        assertEquals(listOf("""{"searchId":"$CREDIT","indexRef":"$snapshotRef"}"""), writes.toList())
        assertTrue(requests.none { "/search?" in it || "/source-search" in it || "/offers" in it })
        assertFalse(model.playback.value.isPlaying)
    }

    @Test fun snapshotSearchWorksThroughAnOutageAndOnlyTheChosenCopyPlays() = withApp {
        val sources = "/api/v1/catalog/recordings/$SONG/sources?indexRef=$snapshotRef"
        val albumRef = "01" + snapshotRef.drop(2)
        val album = JSONObject(ALBUM).put("indexRef", albumRef).toString()
        val copies = OWNED.dropLast(1) + ""","audio":{"format":"mp3","origin":"youtube","durationMs":121000,"bitrateKbps":192}}""" +
            "," + OWNED.replace(SECOND, COPY).replace(":11,", ":12,").dropLast(1) + ""","audio":{"format":"opus","durationMs":133000}}"""
        val requests = CopyOnWriteArrayList<String>()
        val bodies = CopyOnWriteArrayList<String>()
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                requests += request.target
                return when (request.url.encodedPath.removePrefix("/api/v1")) {
                    "/catalog/search" -> unpublishedIndex()
                    "/discovery/catalog", "/discovery/search" -> MockResponse.Builder().code(503).build()
                    "/catalog/source-search" -> catalogJSON(catalogPage(if (request.url.queryParameter("kind") == "song") snapshotSong else album))
                    "/catalog/recordings/$SONG/sources" -> catalogJSON(eligible(copies, snapshotSong))
                    "/catalog/recordings/$SONG/soulseek" -> {
                        bodies += request.body!!.utf8()
                        catalogJSON(peerPage())
                    }
                    else -> server.dispatch(request)
                }
            }
        }
        kept = true
        tap("Discover"); see("Beacon Hill"); search("bea")
        waitFor("live fallback attempted") { requests.any { "/discovery/search?" in it } }
        see("Find recordings")
        assertTrue(requests.none { "source-search" in it })
        tap("Find recordings"); see("Beacon")
        assertTrue(requests.none { "/sources" in it || "/offers" in it })
        tap("Albums"); see("Beacon Hill"); see("Choose an album to send its artist and title to Prowlarr.")
        assertTrue(requests.none { "/offers" in it })
        tap("Beacon Hill"); see("Beacon archive")
        assertEquals("/api/v1/catalog/release-groups/$GROUP/offers?indexRef=$albumRef", requests.single { "/offers" in it })
        icon("Close Release results"); tap("Songs"); see("Beacon"); tap("Beacon")
        see("Find more"); assertEquals(listOf(sources), requests.filter { "/sources" in it })
        for (label in listOf("Play beyond Library", "Keep", "Wrong version", "Undo")) ui.onNodeWithText(label).assertDoesNotExist()
        ui.onNodeWithText("YouTube · MP3 · 2:01 · 192 kbps").assertIsDisplayed()
        ui.onNodeWithText("OPUS · 2:13").assertIsDisplayed()
        tap("Find more"); see("Search Soulseek")
        waitFor("explicit provider lookup") { requests.contains("$sources&lookup=providers") }
        waitFor("enabled peer action") { ui.onAllNodes(hasText("Search Soulseek") and isEnabled()).fetchSemanticsNodes().isNotEmpty() }
        see("Sends the artist and title to peers."); assertTrue(bodies.isEmpty())
        tap("Search Soulseek"); see("Soulseek · Reported by peers, not verified")
        ui.onNodeWithText("FLAC · 3:03 · 44100 Hz · 16-bit", substring = true).performScrollTo().assertIsDisplayed().assertHasNoClickAction()
        assertEquals(listOf("""{"searchId":"$CREDIT","indexRef":"$snapshotRef"}"""), bodies.toList())
        assertTrue(writes.isEmpty()); assertFalse(model.playback.value.isPlaying)
        capture("recording-sources", dialog = true)
        ui.onNodeWithText("YouTube · MP3 · 2:01 · 192 kbps").performScrollTo().performClick()
        waitFor("selected Library copy") { model.playback.value.let { it.isPlaying && it.queue.singleOrNull()?.trackId == 11L } }
        assertEquals(2, requests.count { "/catalog/source-search?" in it })
        assertTrue(requests.none { "/stream?" in it }); assertEquals(1, bodies.size)
    }

    @Test fun publishedPeerSearchExpiresWithoutRetryAndNeverOutlivesItsVisit() = withApp {
        val requests = CopyOnWriteArrayList<String>()
        val held = CountDownLatch(1)
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                return when (request.url.encodedPath.removePrefix("/api/v1")) {
                    "/catalog/recordings/$SONG/sources" -> {
                        requests += request.target
                        catalogJSON(eligible(SOURCE, ENTRY))
                    }
                    "/catalog/recordings/$SONG/soulseek" -> {
                        writes += request.body!!.utf8()
                        when (writes.size) {
                            1 -> MockResponse.Builder().code(409).build()
                            2 -> MockResponse.Builder().code(503).build()
                            3 -> { held.await(10, TimeUnit.SECONDS); catalogJSON(peerPage()) }
                            4 -> catalogJSON(peerPage("").replace("false", "true"))
                            else -> catalogJSON(peerPage(""))
                        }
                    }
                    else -> server.dispatch(request)
                }
            }
        }
        tap("Discover"); see("Beacon Hill"); search("bea"); see("Beacon")
        ui.onNodeWithText("Find recordings").assertDoesNotExist()
        fun open() { icon("More for Beacon"); see("Search Soulseek"); see("Play full song") }
        open(); see("Keep"); assertTrue(writes.isEmpty())
        tap("Search Soulseek"); see("Refresh sources"); assertEquals(1, writes.size)
        tap("Refresh sources"); see("Search Soulseek"); assertEquals(1, writes.size)
        tap("Search Soulseek"); see("Soulseek unavailable"); see("Play full song")
        ui.onNodeWithText("No matches on Soulseek").assertDoesNotExist()
        try {
            tap("Search Soulseek"); see("Searching Soulseek…"); waitFor("held peer search") { writes.size == 3 }
            ui.onNodeWithText("Play full song").assertIsEnabled()
            icon("Close Sources"); open()
        } finally { held.countDown() }
        tap("Search Soulseek"); see("Soulseek results are incomplete")
        ui.onNodeWithText("No matches on Soulseek").assertDoesNotExist()
        ui.activityRule.scenario.moveToState(Lifecycle.State.CREATED)
        ui.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
        see("Search Soulseek"); assertEquals(4, writes.size)
        ui.onNodeWithText("Soulseek results are incomplete").assertDoesNotExist()
        tap("Search Soulseek"); see("No matches on Soulseek")
        ui.onNodeWithText("FLAC", substring = true).assertDoesNotExist()
        assertEquals(List(5) { """{"searchId":"$CREDIT"}""" }, writes.toList())
        assertEquals(List(4) { "/api/v1/catalog/recordings/$SONG/sources" }, requests.toList())
        ui.runOnIdle { app.graph.session.retire() }
        waitFor("account retired") { ui.onAllNodesWithText("No matches on Soulseek").fetchSemanticsNodes().isEmpty() }
    }

    @Test fun recordingSearchWithoutOffersReturnsToTheSameDraft() = withApp {
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                return when (request.url.encodedPath.removePrefix("/api/v1")) {
                    "/catalog/search", "/catalog/releases" -> unpublishedIndex()
                    "/catalog/source-search" -> {
                        routes += request.target
                        catalogJSON(JSONObject(catalogPage(snapshotSong)).put("offersEnabled", false).toString())
                    }
                    "/catalog/recordings/$SONG/sources" -> catalogJSON(catalogSources("", snapshotSong))
                    else -> server.dispatch(request)
                }
            }
        }
        tap("Discover"); search("beacon")
        see("Find recordings"); tap("Find recordings"); see("Beacon")
        ui.onNodeWithText("Albums").assertDoesNotExist()
        tap("Beacon"); see("No sources found")
        ui.onNodeWithText("Search Soulseek").assertDoesNotExist()
        icon("Close Sources"); icon("Back to Discover"); see("Find recordings")
        ui.onNodeWithContentDescription("Search music").assert(hasText("beacon"))
        icon("Clear search"); ui.onNodeWithText("Find recordings").assertDoesNotExist()
        assertEquals(1, routes.count { "source-search" in it })
        assertTrue(routes.none { "/soulseek" in it || "/offers" in it })
    }

    @Test fun retryInitialSourceFailureDoesNotContactProviders() = withApp {
        val path = "/api/v1/catalog/recordings/$SONG/sources"
        val reads = CopyOnWriteArrayList<String>()
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.url.encodedPath != path) return server.dispatch(request)
                reads += request.target
                return if (reads.size == 1) MockResponse.Builder().code(503).build() else server.dispatch(request)
            }
        }
        tap("Discover"); see("Beacon Hill"); tap("Beacon Hill"); see("Beacon")
        icon("More for Beacon"); see("Sources unavailable"); tap("Retry sources"); see("Play full song")
        assertEquals(listOf(path, path), reads.toList())
    }

    @Test fun retrySourcesRepeatsOnlyTheExplicitProviderLookup() = retryProviders(resume = false)
    @Test fun resumingSourcesAfterProviderFailureReadsCacheUntilExplicitRetry() = retryProviders(resume = true)

    private fun retryProviders(resume: Boolean) = withApp {
        val path = "/api/v1/catalog/recordings/$SONG/sources"
        val providers = "$path?lookup=providers"
        val reads = CopyOnWriteArrayList<String>()
        val song = JSONObject(ENTRY).apply { remove("sourceId"); put("canSave", false) }.toString()
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.url.encodedPath != path) return server.dispatch(request)
                reads += request.target
                return when {
                    request.target == path -> catalogJSON(catalogSources("", song))
                    reads.size == 2 -> MockResponse.Builder().code(503).build()
                    else -> catalogJSON(catalogSources(LINK, song))
                }
            }
        }
        tap("Discover"); see("Beacon Hill"); tap("Beacon Hill"); see("Beacon")
        icon("More for Beacon"); see("No sources found")
        assertEquals(listOf(path), reads.toList())
        tap("Find more"); see("Sources unavailable"); see("Retry sources")
        assertEquals(listOf(path, providers), reads.toList())
        val expected = mutableListOf(path, providers)
        if (resume) {
            ui.activityRule.scenario.moveToState(Lifecycle.State.CREATED)
            ui.activityRule.scenario.moveToState(Lifecycle.State.RESUMED)
            waitFor("resumed Sources read") { reads.size >= 3 }
            expected += path
            assertEquals(expected, reads.toList())
            see("Retry sources")
        }
        tap("Retry sources"); see("Open SoundCloud")
        assertEquals(expected + providers, reads.toList())
    }

    @Test fun artistShelfRetryRestartsAtZeroWithoutMixingSequences() = withApp {
        tap("Discover"); see("Beacon Hill"); search("bea"); see("Beacon"); tap("Artists"); see("Ária")
        val offsets = CopyOnWriteArrayList<String>()
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.url.queryParameter("artistMbid") != CREDIT) return server.dispatch(request)
                check(request.headers["Authorization"] == "Bearer a" && request.url.queryParameter("kind") == "song")
                offsets += checkNotNull(request.url.queryParameter("offset"))
                return when (offsets.size) {
                    1 -> catalogJSON(catalogPage(ENTRY, more = true))
                    2 -> catalogJSON(catalogPage(thirdSong, sequence = 23))
                    3 -> catalogJSON(catalogPage(radioSong, more = true, sequence = 23))
                    else -> catalogJSON(catalogPage(thirdSong, sequence = 23))
                }
            }
        }
        tap("Ária"); see("More songs"); tap("More songs"); see("Retry")
        see("Beacon"); ui.onNodeWithText("Inlet").assertDoesNotExist()
        tap("Retry"); waitFor("retried the visible songs shelf") { offsets.size >= 3 }
        assertEquals(listOf("0", "1", "0"), offsets.toList())
        see("Harbor"); ui.onNodeWithText("Beacon").assertDoesNotExist(); ui.onNodeWithText("Inlet").assertDoesNotExist()
        tap("More songs"); see("Inlet"); see("Harbor")
        assertEquals(listOf("0", "1", "0", "1"), offsets.toList())
    }

    @Test fun privatePlaylistRefreshMovesPastCurrentSongsWithoutDismissingThem() = withApp {
        threeSongs = true
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 9")
        icon("Playlist actions"); tap("Similar songs"); see("Beacon"); see("Harbor")
        icon("Dismiss Harbor"); see("Undo dismissal")
        // A finger already on Add must not commit either the old or the replacement row.
        ui.onNode(hasContentDescription("Save and add: Beacon") and hasAnyAncestor(isDialog())).assertIsDisplayed().performTouchInput { down(center) }
        ui.onNode(hasText("Refresh") and hasAnyAncestor(isDialog())).performSemanticsAction(SemanticsActions.OnClick)
        waitFor("next suggestions requested") { libraryRanks.size == 2 }
        val excluded = libraryRanks.last().getJSONArray("excludeMbids")
        assertEquals(setOf(SONG, radioId), (0 until excluded.length()).map { excluded.getString(it) }.toSet())
        see("Inlet"); ui.onNodeWithText("Beacon").assertDoesNotExist()
        ui.onNode(isDialog()).performTouchInput { up() }
        assertTrue(writes.isEmpty())
        tap("Refresh"); see("No more suggestions"); tap("Start over"); see("Beacon"); see("Inlet")
        ui.onNodeWithText("Harbor").assertDoesNotExist()
        assertEquals("[\"$radioId\"]", libraryRanks.last().getJSONArray("excludeMbids").toString())
        tap("Undo dismissal"); see("Harbor")
        assertFalse(libraryRanks.last().has("excludeMbids"))
        assertTrue(writes.isEmpty()); assertTrue(routes.none { "/stream?" in it })
        assertTrue(model.playback.value.queue.isEmpty()); assertTrue(app.hardware.played.isEmpty())
    }

    @Test fun nextAddSurvivesManagementReceiptBeforeNewDetailPaints() {
        // Separate collectors can publish the acknowledgement before the new member list.
        val painted = mutableStateOf(PlaylistDetailState())
        withApp(content = {
            val actions = remember { model.playlistManagementActions() }
            DisposableEffect(actions) { onDispose { actions.close() } }
            val management = model.playlistManagement.collectAsState().value
            SoundQTheme {
                PlaylistDetailScreen(painted.value, null, {}, {}, { _, _ -> }, management, actions,
                    suggestions = { target, current, close -> CatalogSuggestions(model, actions, target, current, close) })
            }
        }) {
            threeSongs = true
            harborKept = true
            ui.runOnIdle { app.graph.playlistDetail.select(PlaylistId(41)); model.retryPlaylistDetail() }
            waitFor("original playlist") { model.playlistDetail.value.detail?.tracks?.size == 2 }
            ui.runOnIdle { painted.value = model.playlistDetail.value }
            see("Member 9"); icon("Playlist actions"); tap("Similar songs"); see("Beacon")
            icon("Save and add: Beacon")
            waitFor("first receipt and new target before parent repaint") {
                model.playlistManagement.value.outcome == MutationOutcome.Confirmed &&
                    ui.onAllNodesWithContentDescription("Save and add: Beacon").fetchSemanticsNodes().isEmpty()
            }
            assertEquals(2, painted.value.detail?.tracks?.size)
            ui.runOnIdle { painted.value = model.playlistDetail.value }
            ui.waitForIdle()
            icon("Add to this playlist: Harbor")
            waitFor("confirmed second addition from the same sheet") {
                model.playlistDetail.value.detail?.tracks?.lastOrNull()?.id == TrackId(12)
            }
            assertEquals(listOf("""{"sourceId":"$COPY","playlistId":41}""", """{"trackIds":[12]}"""), writes.toList())
            assertEquals(2, libraryRanks.size)
        }
    }

    @Test fun unpublishedCatalogStartsPrivatePlaylistFromLibrary() = withApp {
        startEmpty = true
        harborKept = true
        unpublished = true
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("No tracks yet")
        tap("Recommended songs"); see("From your Library"); see("Saved Harbor")
        assertTrue(writes.isEmpty())
        icon("Add to this playlist: Saved Harbor")
        waitFor("first track published") { model.playlistDetail.value.detail?.tracks?.singleOrNull()?.id == TrackId(12) }
        waitFor("return to playlist after a confirmed Library starter") {
            ui.onAllNodesWithContentDescription("Close Recommended songs").fetchSemanticsNodes().isEmpty()
        }
        see("Added to Field notes")
        icon("Song radio"); ui.onNode(hasText("Mix compatibility") and hasAnyAncestor(isDialog())).assertIsDisplayed().performClick()
        waitFor("mix uses the selected Library starter") {
            libraryRanks.lastOrNull()?.let { it.optString("mode") == "mix" &&
                it.getLong("playlistId") == 41L && !it.has("seedTrackIds") } == true
        }
        assertEquals(listOf("""{"trackIds":[12]}"""), writes.toList())
        assertEquals(MutationOutcome.Confirmed, model.playlistManagement.value.outcome)
        assertTrue(model.playback.value.queue.isEmpty()); assertTrue(app.hardware.played.isEmpty())
        assertEquals(0, routes.count { it.endsWith("/me/discovery/starters") })
        assertTrue(routes.none { it.endsWith("/me/discovery/picks") || it.contains("/stream") })
    }

    @Test fun emptyPrivatePlaylistCanStartWithOneRecommendation() = withApp {
        startEmpty = true
        harborKept = true
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("No tracks yet")
        tap("Recommended songs"); see("Beacon")
        assertTrue(routes.none { it.endsWith("/me/discovery/starters") })
        assertEquals(41L, libraryRanks.single().getLong("playlistId"))
        assertEquals("playlist", libraryRanks.single().getString("mode"))
        assertTrue(writes.isEmpty())
        icon("Save and add: Beacon")
        waitFor("first track published") { model.playlistDetail.value.detail?.tracks?.singleOrNull()?.id == TrackId(11) }
        assertEquals(listOf("""{"sourceId":"$COPY","playlistId":41}"""), writes.toList())
        assertEquals(MutationOutcome.Confirmed, model.playlistManagement.value.outcome)
        icon("Close Recommended songs")
        icon("Song radio"); ui.onNode(hasText("Mix compatibility") and hasAnyAncestor(isDialog())).assertIsDisplayed().performClick()
        waitFor("saved suggestion in Song radio") { ui.onAllNodes(hasText("Saved Harbor") and hasAnyAncestor(isDialog())).fetchSemanticsNodes().size == 1 }
        val oldReceipt = hasText("Added to Field notes") and hasAnyAncestor(isDialog())
        ui.onNode(oldReceipt).assertDoesNotExist()
        ui.onNode(hasContentDescription("Add to this playlist: Saved Harbor") and hasAnyAncestor(isDialog())).performClick()
        waitFor("Mix continues from the chosen song") {
            libraryRanks.count { it.optLong("playlistId") == 41L && it.optString("mode") == "mix" } == 2
        }
        assertEquals("mix", libraryRanks.last().getString("mode"))
        assertEquals(listOf(TrackId(11), TrackId(12)), model.playlistDetail.value.detail?.tracks?.map { it.id })
        assertEquals(listOf("""{"sourceId":"$COPY","playlistId":41}""", """{"trackIds":[12]}"""), writes.toList())
        ui.onNode(oldReceipt).assertIsDisplayed()
        icon("Close Song radio"); icon("Playlist actions"); tap("Similar songs"); see("Similar songs")
        ui.onNode(oldReceipt).assertDoesNotExist()
        assertTrue(model.playback.value.queue.isEmpty()); assertTrue(app.hardware.played.isEmpty())
    }

    @Test fun privatePlaylistSuggestionsDismissRefreshAndAddOnlyToThatPlaylist() = withApp {
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 9")
        icon("Playlist actions"); tap("Similar songs"); see("Beacon"); capture("suggestions", dialog = true)
        assertEquals(41L, libraryRanks.single().getLong("playlistId")); assertEquals("playlist", libraryRanks.single().getString("mode"))
        ui.onNode(hasContentDescription("Beacon, Ária, Live · Same artist") and hasAnyAncestor(isDialog())).assertIsDisplayed()
        ui.onNode(hasContentDescription("Save and add: Beacon") and hasText("Save and add")).assertIsDisplayed()
        assertTrue(writes.isEmpty())
        icon("Dismiss Beacon"); see("No more suggestions")
        tap("Refresh"); waitFor("refreshed once") { libraryRanks.size == 2 }
        assertEquals(SONG, libraryRanks.last().getJSONArray("excludeMbids").getString(0))
        assertTrue(writes.isEmpty()); assertTrue(routes.none { "/stream?" in it })
        see("Undo dismissal"); tap("Undo dismissal"); see("Beacon")
        assertEquals(3, libraryRanks.size); assertFalse(libraryRanks.last().has("excludeMbids"))
        icon("Save and add: Beacon")
        waitFor("playlist membership published") { model.playlistDetail.value.detail?.tracks?.lastOrNull()?.id == TrackId(11) }
        assertEquals(listOf("""{"sourceId":"$COPY","playlistId":41}"""), writes.toList())
        assertEquals(MutationOutcome.Confirmed, model.playlistManagement.value.outcome)
        assertTrue(model.playback.value.queue.isEmpty()); assertTrue(app.hardware.played.isEmpty())
    }

    @Test fun unavailableStationKeepsLibrarySuccessorUntilExplicitRetryPlays() = failedStation(stream = false)
    @Test fun unrelated404KeepsLibrarySuccessorAndAllowsRetry() = failedStation(stream = false, status = 404)
    @Test fun unavailableStationStreamKeepsLibrarySuccessorUntilExplicitRetryPlays() = failedStation(stream = true)

    @Test fun queueRadioSetsTheSameEndOfQueueChoiceWithoutChangingPlayback() = withApp {
        val preferences = app.graph.listeningPreferences
        preferences.load()
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 9"); tap("Member 9")
        waitFor("ordinary playback with a successor") {
            model.playback.value.let { it.isPlaying && it.title == "Member 9" && it.queue.size == 2 }
        }
        val original = model.playback.value
        val choice = preferences.state.value
        ui.onNode(hasClickAction() and hasAnyDescendant(hasTestTag("compact-title")), useUnmergedTree = true).performClick()
        see("Now playing"); openListeningQueue()
        val radio = ui.onNode(hasText("Radio after queue") and isToggleable())
        radio.assertIsDisplayed().assertIsOff()
        assertEquals(choice, preferences.state.value)
        val heading = ui.onNodeWithText("Up next from radio")
        heading.assertDoesNotExist()
        radio.performClick()
        waitFor("accepted contextual radio") { preferences.state.value.mode == EndOfQueue.ContextRadio }
        radio.assertIsOn()
        val page = ui.runOnIdle { checkNotNull(queueRadioPage(model, original, app.graph.session.capture()!!)) }
        waitFor("accepted first page while ordinary playback continues") { page.state.value.ranked != null }
        val first = (page.state.value.rows!!.single() as RadioPick.Stream).recording
        assertEquals("Beacon", first.title)
        heading.assertIsDisplayed()
        val suggestion = ui.onNode(hasText(first.title) and hasAnyAncestor(isDialog()))
        suggestion.assertIsDisplayed()
        val last = ui.onNode(hasContentDescription("Reorder ${original.queue.last().title}") and hasAnyAncestor(isDialog()))
        assertTrue(last.fetchSemanticsNode().boundsInRoot.bottom <= heading.fetchSemanticsNode().boundsInRoot.top)
        assertTrue(heading.fetchSemanticsNode().boundsInRoot.bottom <= suggestion.fetchSemanticsNode().boundsInRoot.top)
        ui.onNodeWithContentDescription("Reorder ${first.title}").assertDoesNotExist()
        assertEquals(original.selectedOccurrence, model.playback.value.selectedOccurrence)
        icon("Close Queue"); see("Now playing"); openListeningQueue()
        heading.assertIsDisplayed(); suggestion.assertIsDisplayed()
        radio.assertIsOn().performClick()
        waitFor("radio turned off") { preferences.state.value.mode == EndOfQueue.Off }
        radio.assertIsOff()
        heading.assertDoesNotExist(); suggestion.assertDoesNotExist()
        preferences.load()
        assertEquals(EndOfQueue.Off, preferences.state.value.mode)
        assertEquals(original.queue, model.playback.value.queue)
        assertEquals(original.selectedOccurrence, model.playback.value.selectedOccurrence)
        assertTrue(model.playback.value.isPlaying)
        assertEquals(1, libraryRanks.size)
        assertEquals(41L, libraryRanks.single().getLong("playlistId"))
        assertTrue(ranks.isEmpty()); assertTrue(writes.isEmpty())
    }

    @Test fun publishedCatalogWithoutPlayableSongsKeepsRadioRetryable() = withApp {
        noPlayableRadio = true
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 9")
        icon("Song radio"); tap("Play beyond Library")
        see("No full songs available for radio")
        assertEquals("catalog", ranks.single().getString("sources"))
        assertTrue(routes.none { it.substringBefore('?').endsWith("/stream") })
        assertTrue(writes.isEmpty()); assertTrue(model.playback.value.queue.isEmpty())
        noPlayableRadio = false
        tap("Play beyond Library")
        waitFor("explicit retry plays the available copy") { model.playback.value.let { it.isPlaying && it.title == "Beacon · Live" } }
        assertTrue(writes.isEmpty())
    }

    @Test fun unpublishedRadioLeavesTheQueueAndLibrarySuggestionsAlone() = withApp {
        unpublished = true
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 7"); tap("Member 7")
        waitFor("playing the selected song") { model.playback.value.let { it.isPlaying && it.title == "Member 7" } }
        val before = model.playback.value
        ui.onNode(hasClickAction() and hasAnyDescendant(hasTestTag("compact-title")), useUnmergedTree = true).performClick()
        see("Now playing")
        browseQueueRadio()
        see("Based on this playlist"); tap("Play beyond Library")
        waitFor("catalog result") { ui.onAllNodes(hasText("Could not load music") or hasText("Couldn’t start radio. Try again.") or
            hasText("Radio beyond your Library isn’t available")).fetchSemanticsNodes().isNotEmpty() }
        ui.onNodeWithText("Could not load music").assertDoesNotExist()
        ui.onNodeWithText("Couldn’t start radio. Try again.").assertDoesNotExist()
        see("Radio beyond your Library isn’t available")
        ui.onNodeWithText("Play beyond Library").assertDoesNotExist()
        ui.onNode(hasText("Song similarity") and hasAnyAncestor(isDialog())).assertIsDisplayed().performClick()
        waitFor("Library suggestions still work") { libraryRanks.any { it.optString("mode") == "playlist" } }
        see("Radio beyond your Library isn’t available")
        ui.onNodeWithText("Play beyond Library").assertDoesNotExist()
        assertEquals(1, ranks.count { it.optString("sources") == "catalog" })
        assertTrue(writes.isEmpty())
        assertEquals(before.queue, model.playback.value.queue)
        assertEquals(before.selectedOccurrence, model.playback.value.selectedOccurrence)
        assertTrue(model.playback.value.isPlaying)
    }

    private class HeldCut(private val hw: ProjectionPreviewHardware) : NativeCallbackCalls by hw {
        private var from = 0L
        private var to = 0L
        private var committed = false
        @Volatile var armed = false
        @Volatile var sawCommit = false
        @Volatile var publish = false
        @Volatile var wrongAssignment = false
        @Volatile var mismatches = 0
        override fun reserveNaturalHandoff(handle: Long) = if (committed) 0L else 73L
        @Synchronized override fun armNaturalHandoff(handle: Long, token: Long, out: Int, og: Long, ot: Long,
            incoming: Int, ig: Long, it: Long): Boolean {
            check(token == 73L && out == 0 && incoming == 1 && hw.isPlaying(out) && !hw.isPlaying(incoming))
            check(hw.identity(out) == og && hw.identity(incoming) == ig && hw.traversal(out) == ot && hw.traversal(incoming) == it)
            from = og; to = ig; armed = true
            return true
        }
        @Synchronized override fun control(handle: Long, operation: Int, deck: Int, value: Double, eventNanos: Long): Boolean {
            val ok = hw.control(handle, operation, deck, value, eventNanos)
            if (ok && operation == 7 && deck == 2 && armed) {
                check(hw.identity(0) == from && hw.identity(1) == to && hw.isPlaying(0))
                hw.cursor(0, hw.ordinaryDuration); hw.eof(0)
                check(hw.control(handle, 1, 1, 0.0, 0L)); hw.cursor(1, 137L)
                armed = false; committed = true
            }
            return ok
        }
        @Synchronized override fun revokeNaturalHandoff(handle: Long, token: Long): Boolean {
            check(token == 73L); armed = false
            sawCommit = committed
            return committed
        }
        @Synchronized override fun state(handle: Long): String {
            val snapshot = hw.state(handle)
            if (!committed) return snapshot
            val root = JSONObject(snapshot)
            if (!publish) return root.put("naturalHandoffPending", 73L).toString()
            val mismatch = wrongAssignment
            if (mismatch) mismatches++
            return root.put("naturalHandoffToken", 73L).put("naturalHandoffFrom", from)
                .put("naturalHandoffTo", if (mismatch) to + 1 else to)
                .put("naturalHandoffEndCount", 1).put("naturalHandoffFirstFrame", 264600L).toString()
        }
    }

    private fun libraryStandby(stream: Boolean? = null, status: Int = 503): Pair<NativeCallbackPlayer.NaturalSuccessorOwner, NativeCallbackPlayer.NaturalSuccessorReady> {
        val preferences = app.graph.listeningPreferences
        preferences.load()
        assertTrue(preferences.setMode(preferences.capture()!!, EndOfQueue.SimilarTrackRadio) { true })
        app.fixture.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (request.target == "/api/v1/radio/recommendations" &&
                    JSONObject(request.body!!.utf8()).getString("sources") == "library" &&
                    libraryRanks.none { it.optString("sources") == "library" }) {
                    val body = JSONObject(request.body!!.utf8()); libraryRanks += body
                    val version = "context-radio-v3"
                    val row = """{"track":{"id":3,"title":"Next","artist":"Fixture","durationMs":6000},"reason":"same_artist"}"""
                    return MockResponse.Builder().addHeader("Content-Type", "application/json").addHeader("Cache-Control", "private, no-store")
                        .body("""{"algorithmVersion":"$version","recommendations":[$row]}""").build()
                }
                if (stream == null && request.target == "/api/v1/radio/recommendations" && JSONObject(request.body!!.utf8()).getString("sources") == "catalog") {
                    ranks += JSONObject(request.body!!.utf8())
                    return radioPage(if (ranks.size == 1) listOf(radioSong, thirdSong).joinToString(",") { streamRank(it) } else "")
                }
                if (stream != null && request.target == "/api/v1/radio/recommendations" && JSONObject(request.body!!.utf8()).getString("sources") == "catalog" && ranks.isEmpty()) {
                    ranks += JSONObject(request.body!!.utf8())
                    return if (stream) radioPage(streamRank(ENTRY)) else MockResponse.Builder().code(status)
                        .addHeader("Content-Type", "application/json").body("""{"code":"NOT_FOUND"}""").build()
                }
                if (stream == true && request.url.encodedPath == "/api/v1/catalog/recordings/$SONG/stream" && ranks.size == 1)
                    return MockResponse.Builder().code(503).build()
                return server.dispatch(request)
            }
        }
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 7"); tap("Member 7")
        waitFor("playing last Library song") { model.playback.value.isPlaying && player.captureNaturalSuccessorOwner() != null }
        val tail = checkNotNull(player.captureNaturalSuccessorOwner())
        waitFor("prepared Library successor") {
            app.hardware.cursor(0, (player.currentPosition + 100).coerceAtMost(5000L))
            player.preparedNaturalSuccessor(tail) != null
        }
        val standby = checkNotNull(player.preparedNaturalSuccessor(tail))
        assertEquals(3L, standby.item.mediaMetadata.extras!!.getLong("trackId"))
        assertEquals("playlist", libraryRanks.single { it.getString("sources") == "library" }.optString("mode"))
        return tail to standby
    }

    private fun heldStation(): NativeCallbackPlayer.NaturalSuccessorReady {
        val (_, standby) = libraryStandby()
        val cut = app.renderer as HeldCut
        waitFor("armed Library cut") { cut.armed }
        tap("Discover"); see("Beacon Hill"); tap("Beacon Hill"); see("Beacon")
        icon("More for Beacon"); see("Play beyond Library"); tap("Play beyond Library")
        waitFor("commit before preview acceptance") { cut.sawCommit }
        assertTrue(app.hardware.isPlaying(standby.deck))
        assertEquals("Member 7", model.playback.value.title)
        return standby
    }

    @Test fun dismissalRevokesAnArmedRecommendationBeforeTheNextClockObservation() = withApp(cut = true) {
        libraryStandby()
        val cut = app.renderer as HeldCut
        waitFor("armed Library cut") { cut.armed }
        ui.runOnIdle {
            val scope = requireNotNull(app.graph.session.capture())
            val page = checkNotNull(queueRadioPage(model, model.playback.value, scope))
            val snapshot = page.state.value
            val first = snapshot.rows!!.single() as RadioRecommendation
            assertEquals(3L, first.track.id.value)
            val other = app.graph.radios.library(scope, TrackId(12))
            other.change(other.state.value)
            assertTrue(cut.armed)
            page.dismiss(snapshot, first)
            assertFalse(cut.armed)
        }
        assertEquals("Member 7", model.playback.value.title)
        assertFalse(cut.sawCommit)
    }

    @Test fun temporaryQueueShowsAcceptedRequestsBeforeRadioAndKeepsThemAfterOff() = withApp {
        threeSongs = true
        harborKept = true
        ui.runOnIdle { model.refine(LibraryQuery()) }
        waitFor("saved song in the Library") {
            !model.library.value.loading && model.library.value.rows.any { it.id == TrackId(12) }
        }
        val preferences = app.graph.listeningPreferences
        preferences.load()
        assertTrue(preferences.setMode(preferences.capture()!!, EndOfQueue.ContextRadio) { true })
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 7"); tap("Member 7")
        waitFor("playing the final playlist song") { model.playback.value.isPlaying && app.hardware.isPlaying(0) }
        tap("Library")
        ui.onNode(hasClickAction() and hasAnyDescendant(hasTestTag("compact-title")), useUnmergedTree = true).performClick()
        see("Now playing"); openListeningQueue()
        see("Up next from radio"); see("Beacon"); see("Harbor")
        app.hardware.cursor(0, app.hardware.ordinaryDuration); app.hardware.eof(0)
        waitFor("first displayed song playing") {
            app.graph.catalogNow.value?.automaticPage != null && model.playback.value.let { it.title == "Beacon · Live" && it.isPlaying }
        }
        val stream = app.graph.catalogNow.value!!
        fun row(title: String) = ui.onNode(hasText(title) and hasAnyAncestor(isDialog())).assertIsDisplayed()
        row("Harbor")
        model.controller.enqueue(Track(TrackId(9), "Member 9"), next = false)
        model.controller.enqueue(Track(TrackId(7), "Member 7"), next = true)
        waitFor("both manual requests visible") {
            ui.onAllNodes(hasText("Queued by you") and hasAnyAncestor(isDialog())).fetchSemanticsNodes().size == 2
        }
        val next = row("Member 7").fetchSemanticsNode().boundsInRoot
        val added = row("Member 9").fetchSemanticsNode().boundsInRoot
        assertTrue(next.bottom <= added.top)
        assertTrue(added.bottom <= row("Up next from radio").fetchSemanticsNode().boundsInRoot.top)
        row("Harbor")
        ui.runOnIdle { model.enqueue(model.library.value.rows.single { it.id == TrackId(12) }, next = false) }
        waitFor("explicit request replaces the suggested copy") {
            ui.onAllNodes(hasText("Saved Harbor") and hasAnyAncestor(isDialog())).fetchSemanticsNodes().size == 1 &&
                ui.onAllNodes(hasText("Harbor") and hasAnyAncestor(isDialog())).fetchSemanticsNodes().isEmpty()
        }
        row("Saved Harbor")
        ui.onNodeWithText("Up next from radio").assertDoesNotExist()
        assertSame(stream, app.graph.catalogNow.value)
        assertTrue(model.playback.value.isPlaying)
        ui.onNode(hasText("Radio after queue") and isToggleable()).assertIsOn().performClick()
        waitFor("radio off") { preferences.state.value.mode == EndOfQueue.Off }
        ui.onNodeWithText("Up next from radio").assertDoesNotExist()
        row("Member 7"); row("Member 9"); row("Saved Harbor")
        assertEquals(stream.occurrence, model.playback.value.selectedOccurrence)
        assertTrue(model.playback.value.isPlaying)
        assertEquals(1, libraryRanks.size); assertTrue(writes.isEmpty())
    }

    @Test fun pausedTemporaryQueueReloadsTheSameRadioPageWhenSwitchingToMix() = withApp {
        threeSongs = true
        harborKept = true
        val preferences = app.graph.listeningPreferences
        preferences.load()
        assertTrue(preferences.setMode(preferences.capture()!!, EndOfQueue.ContextRadio) { true })
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 7"); tap("Member 7")
        waitFor("playing the final playlist song") { model.playback.value.isPlaying && app.hardware.isPlaying(0) }
        tap("Library")
        ui.onNode(hasClickAction() and hasAnyDescendant(hasTestTag("compact-title")), useUnmergedTree = true).performClick()
        see("Now playing"); openListeningQueue()
        app.hardware.cursor(0, app.hardware.ordinaryDuration); app.hardware.eof(0)
        waitFor("first suggested stream") { app.graph.catalogNow.value?.automaticPage != null && model.playback.value.isPlaying }
        model.controller.pause()
        waitFor("paused") { !model.playback.value.playRequested }
        val initial = app.graph.catalogNow.value!!
        see("Up next from radio")
        tap("Mix compatibility")
        waitFor("replacement Mix preview while still paused") {
            libraryRanks.lastOrNull()?.optString("mode") == "mix" && initial.automaticPage!!.state.value.rows?.isNotEmpty() == true
        }
        see("Up next from radio"); see("Saved Harbor")
        assertSame(initial.automaticPage, app.graph.catalogNow.value?.automaticPage)
        assertEquals(initial.occurrence, app.graph.catalogNow.value?.occurrence)
        assertFalse(model.playback.value.playRequested)
    }

    @Test fun committedLibraryCutParksExactSuccessorBeforePlayingPreparedStation() = withApp(cut = true) {
        val standby = heldStation()
        val cut = app.renderer as HeldCut
        cut.wrongAssignment = true; cut.publish = true
        waitFor("mismatched receipt observed") { cut.mismatches >= 3 }
        assertEquals("Member 7", model.playback.value.title)
        assertFalse(app.hardware.isPlaying(2))
        cut.wrongAssignment = false
        waitFor("station or refusal") { model.playback.value.title == "Harbor · Live" ||
            ui.onAllNodesWithText("No full songs available for radio").fetchSemanticsNodes().isNotEmpty() }
        assertEquals("Harbor · Live", model.playback.value.title)
        waitFor("prepared song plays") { model.playback.value.isPlaying && app.hardware.isPlaying(2) }
        val parked = checkNotNull(player.parkedQueue)
        assertEquals(standby.item.mediaId, parked.items[parked.index].mediaId)
        assertEquals(137L, parked.position)
        // With a retained page the second choice is a genuine paused spare, not a second ranking call.
        waitFor("same-page spare is ready") { app.hardware.previewLoads.size == 2 }
        assertFalse(app.hardware.isPlaying(3))
        assertEquals(SONG, ranks.single().getString("seedMbid"))
        assertEquals(listOf("/api/v1/catalog/recordings/$radioId/stream?sourceId=$radioCopy",
            "/api/v1/catalog/recordings/$thirdId/stream?sourceId=$thirdCopy"), routes.filter { "/stream?" in it })
        model.controller.endPreview()
        waitFor("restore committed song") { model.playback.value.selectedOccurrence == standby.item.mediaId }
        assertFalse(model.playback.value.isPlaying)
    }

    @Test fun committedLibraryCutTimeoutRefusesOnlyThePreviewAndNeverTriesAnotherRank() = withApp(cut = true) {
        val standby = heldStation()
        // The preview waits on the Compose caller's clock. Drive its two-second
        // handoff deadline directly instead of relying on one frame per assertion poll.
        ui.mainClock.advanceTimeBy(2_000)
        see("Couldn’t start radio. Try again.")
        assertEquals(0L, app.hardware.identity(2))
        assertTrue(app.hardware.isPlaying(standby.deck))
        (app.renderer as HeldCut).publish = true
        waitFor("late receipt still publishes") { model.playback.value.selectedOccurrence == standby.item.mediaId }
        assertNull(player.parkedQueue)
        assertEquals(1, routes.count { "/stream?" in it })
        assertEquals(1, app.hardware.previewLoads.size)
        assertFalse(2 in app.hardware.played)
    }

    @Test fun committedLibraryCutReopeningSameSourcesCannotReviveOldStation() = withApp(cut = true) {
        val standby = heldStation()
        icon("Close Sources"); icon("More for Beacon"); see("Play beyond Library")
        waitFor("retired source releases preview") { app.hardware.identity(2) == 0L }
        (app.renderer as HeldCut).publish = true
        waitFor("committed Library song survives source ABA") {
            model.playback.value.let { it.selectedOccurrence == standby.item.mediaId && it.isPlaying }
        }
        assertEquals(1, app.hardware.previewLoads.size)
        assertFalse(2 in app.hardware.played)
        assertNull(player.parkedQueue)
        see("Play beyond Library")
    }

    @Test fun committedLibraryCutPauseAndPlayCannotReviveOldStation() = withApp(cut = true) {
        val standby = heldStation()
        model.controller.pause()
        waitFor("later Pause silences the exact cut and releases preview") {
            !app.hardware.isPlaying(standby.deck) && app.hardware.identity(2) == 0L
        }
        (app.renderer as HeldCut).publish = true
        waitFor("paused successor published") {
            model.playback.value.let { it.selectedOccurrence == standby.item.mediaId && !it.isPlaying }
        }
        model.controller.toggle()
        waitFor("Play resumes only the committed successor") {
            model.playback.value.isPlaying && app.hardware.isPlaying(standby.deck)
        }
        assertEquals(standby.item.mediaId, model.playback.value.selectedOccurrence)
        assertNull(player.parkedQueue)
        assertEquals(1, routes.count { "/stream?" in it })
        assertFalse(2 in app.hardware.played)
    }

    private fun failedStation(stream: Boolean, status: Int = 503) = withApp {
        val (tail, standby) = libraryStandby(stream, status)
        val original = model.playback.value
        ui.onNode(hasClickAction() and hasAnyDescendant(hasTestTag("compact-title")), useUnmergedTree = true).assertIsDisplayed().performClick()
        see("Now playing")
        browseQueueRadio()
        see("Based on this playlist"); tap("Play beyond Library")
        see(if (stream) "No full songs available for radio" else "Couldn’t start radio. Try again.")
        assertEquals("[7]", ranks.single().getJSONArray("seedTrackIds").toString())
        assertEquals(original.selectedOccurrence, model.playback.value.selectedOccurrence)
        assertEquals(standby, player.preparedNaturalSuccessor(tail))
        tap("Play beyond Library")
        waitFor("accepted station replaces the Library standby") {
            model.playback.value.let { it.title == "Beacon · Live" && it.isPlaying } && app.hardware.identity(standby.deck) == 0L
        }
        assertNull(player.preparedNaturalSuccessor(tail))
    }

    @Test fun nowPlayingSeedsOnlyTheSelectedSavedSongAndPreservesEndOfQueueRadio() = withApp {
        threeSongs = true
        val preferences = app.graph.listeningPreferences
        preferences.load()
        assertTrue(preferences.setMode(preferences.capture()!!, EndOfQueue.SimilarTrackRadio) { true })
        val choice = preferences.state.value
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 7"); tap("Member 7")
        waitFor("playing a saved song with its real queue context") {
            model.playback.value.let { it.title == "Member 7" && it.isPlaying && it.queue.size == 2 }
        }
        val original = model.playback.value
        assertEquals(listOf(9L, 7L), original.queue.map { it.trackId })
        ui.onNode(hasClickAction() and hasAnyDescendant(hasTestTag("compact-title")), useUnmergedTree = true).assertIsDisplayed().performClick()
        see("Now playing")
        browseQueueRadio()
        see("Based on this playlist"); see("Play beyond Library"); capture("saved-seed", dialog = true)
        waitFor("browsing uses the complete private playlist") { libraryRanks.any { it.optLong("playlistId") == 41L } }
        assertEquals("playlist", libraryRanks.single { it.optLong("playlistId") == 41L && !it.has("seedTrackIds") }.optString("mode"))
        assertTrue(ranks.isEmpty()); assertTrue(writes.isEmpty()); assertEquals(choice, preferences.state.value)
        tap("Play beyond Library")
        waitFor("unsaved radio now owns playback") { model.playback.value.title == "Beacon · Live" && app.hardware.previewLoads.size == 2 }
        assertEquals("[7]", ranks.first().getJSONArray("seedTrackIds").toString()); assertTrue(writes.isEmpty())
        icon("Radio actions"); see("Exit radio"); capture("radio-actions", dialog = true)
        ui.onNode(hasText("Keep") and hasAnyAncestor(hasAnyDescendant(hasText("Exit radio")))).assertIsDisplayed().performClick()
        waitFor("the selected copy is saved by explicit action") { app.graph.catalogEdits.state.value?.outcome == MutationOutcome.Confirmed }
        assertEquals(listOf("""{"sourceId":"$COPY"}"""), writes.toList())
        icon("Close Radio"); capture("radio-player", dialog = true); icon("Next track")
        waitFor("full player Next") {
            model.playback.value.let { it.title == "Harbor · Live" && it.isPlaying } &&
                app.hardware.isPlaying(3) && app.hardware.previewLoads.size == 3
        }
        assertEquals(listOf(2, 3), app.hardware.played.filter { it >= 2 })
        app.hardware.eof(3)
        waitFor("radio advances at natural end") { model.playback.value.title == "Inlet · Live" && model.playback.value.isPlaying }
        assertEquals(listOf(2, 3, 2), app.hardware.played.filter { it >= 2 })
        icon("Radio actions"); tap("Exit radio")
        waitFor("the selected Library occurrence is back, paused") {
            model.playback.value.let { it.selectedOccurrence == original.selectedOccurrence && !it.playRequested && it.queue == original.queue }
        }
        assertTrue(ranks.all { it.getJSONArray("seedTrackIds").toString() == "[7]" })
        assertEquals(choice, preferences.state.value); assertEquals(1, writes.size)
        preferences.load(); assertEquals(EndOfQueue.SimilarTrackRadio, preferences.state.value.mode)
    }

    @Test fun optInFromLibraryRadioKeepsOnlyOnTapAndExits() = withApp {
        tap("Playlists"); see("Field notes"); tap("Field notes"); see("Member 9")
        icon("Song radio"); tap("Play beyond Library")
        waitFor("first radio song and a single spare") { model.playback.value.isPlaying && app.hardware.previewLoads.size == 2 }
        see("Keep"); capture("radio")
        assertEquals(41L, ranks.first().getLong("playlistId"))
        assertFalse(ranks.first().has("seedTrackIds"))
        assertTrue(writes.isEmpty()); assertTrue(model.playback.value.queue.isEmpty())
        tap("Keep"); see("In Library")
        assertEquals(listOf("""{"sourceId":"$COPY"}"""), writes.toList())
        assertFalse(added); assertEquals(listOf(2), app.hardware.played.filter { it >= 2 })
        icon("Skip"); waitFor("skip") { model.playback.value.title == "Harbor · Live" && model.playback.value.isPlaying }
        assertEquals(listOf(2, 3), app.hardware.played.filter { it >= 2 })
        tap("Exit"); waitFor("exit") { app.hardware.empty() && model.playback.value.source == PlaybackSource.Queue }
        assertFalse(model.playback.value.playRequested); assertEquals(1, writes.size)
    }
}
