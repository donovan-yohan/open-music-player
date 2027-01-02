package com.soundq.android

import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.playback.PlaybackSource
import com.soundq.android.product.ProductViewModel
import mockwebserver3.Dispatcher
import org.json.JSONArray
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.util.concurrent.CountDownLatch

/** Discover through the product root, the signed-in client and loopback TLS. The ticket's examples, by number. */
class DiscoverMusicJourneyTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as FixtureApplication
    private val model get() = compose.runOnIdle { ViewModelProvider(compose.activity)[ProductViewModel::class.java] }
    private lateinit var fallback: Dispatcher
    private lateinit var server: DiscoverMusicFixture
    private lateinit var covers: CoverFixture

    @Before fun start() {
        fallback = ProductTransportFixture.server.dispatcher
        server = DiscoverMusicFixture(fallback)
        ProductTransportFixture.server.dispatcher = server
        covers = CoverFixture(app.fixtureClient)
        compose.signInThroughSettings("discover-music@example.test", "fixture-only-password") { app.graph.session.capture() != null }
        compose.onAllNodesWithText("Discover").filterToOne(hasClickAction()).performClick()
    }
    @After fun stop() {
        server.held.values.forEach { it.countDown() }
        // Downloads are followed on a timer. Everything else is asked for by a tap or one change, never by an answer.
        val routes = server.routes.toSortedMap()
        android.util.Log.i("DiscoverRoutes", routes.toString())
        val busy = routes.filter { (route, count) -> count > if (route.startsWith("GET /downloads")) 40 else 12 }
        ProductTransportFixture.server.dispatcher = fallback
        covers.close()
        val vm = model
        compose.runOnIdle { vm.logout() }
        until("signed out") { app.graph.session.capture() == null }
        assertTrue("One journey asked too often: $busy", busy.isEmpty())
    }

    private fun shown(matcher: SemanticsMatcher) = compose.onAllNodes(matcher).fetchSemanticsNodes().isNotEmpty()
    private fun waitFor(matcher: SemanticsMatcher, seconds: Long = 15) = until(matcher.description, seconds * 1000) { shown(matcher) }
    /** A stuck journey leaves its screen and the last requests behind. */
    private fun until(what: String, millis: Long = 10_000, condition: () -> Boolean) = try { compose.waitUntil(what, millis, condition) }
        catch (stuck: ComposeTimeoutException) {
            captureListeningStage("discover-stuck")
            throw AssertionError("$what\nsent=${server.sent.takeLast(12).map { "${it.method} ${it.path} ${it.query}" }}", stuck)
        }
    private fun see(text: String) = waitFor(hasText(text))
    private fun named(text: String) = hasContentDescription(text) and hasClickAction()
    private fun tap(matcher: SemanticsMatcher) { waitFor(matcher); compose.onNode(matcher).performClick() }
    private fun tapText(text: String) = tap(hasText(text) and hasClickAction())
    private fun field(label: String) = compose.onNode(hasContentDescription(label) and hasSetTextAction())
    private fun search(words: String) {
        waitFor(hasContentDescription("Search music") and hasSetTextAction())
        field("Search music").performTextReplacement(words)
        field("Search music").performImeAction()
    }
    private fun scrollTo(tag: String, matcher: SemanticsMatcher): SemanticsNodeInteraction {
        compose.onNodeWithTag(tag).performScrollToNode(matcher)
        return compose.onNode(matcher)
    }
    private fun openWhyKiiiKiii() {
        search("KiiiKiii")
        tap(named("KiiiKiii, Artist, South Korean girl group"))
        waitFor(named("WhyKiiiKiii, EP, 2026"))
        capture("artist")
        scrollTo("music-artist", named("WhyKiiiKiii, EP, 2026")).performClick()
        waitFor(hasContentDescription("Track 3, Pop Off Pop Off", substring = true))
    }
    private val popOffTrack get() = hasContentDescription("Track 3, Pop Off Pop Off, 2 minutes 21 seconds", substring = true) and hasClickAction()
    private val popOffAdd get() = named("Add to Library: Pop Off Pop Off, KiiiKiii")
    private val sheet get() = SemanticsMatcher.expectValue(SemanticsProperties.PaneTitle, "Choose source for Pop Off Pop Off")
    private fun names(tag: String) = compose.onAllNodes(hasAnyAncestor(hasTestTag(tag)) and hasClickAction()).fetchSemanticsNodes()
        .mapNotNull { it.config.getOrNull(SemanticsProperties.ContentDescription)?.firstOrNull() }
    /** How much of it is this colour. */
    private fun painted(tag: String, color: Int): Float {
        val art = compose.onAllNodesWithTag(tag, useUnmergedTree = true)
        if (art.fetchSemanticsNodes().isEmpty()) return 0f
        val image = art[0].captureToImage()
        val pixels = IntArray(image.width * image.height).also { image.readPixels(it) }
        return pixels.count { it == color } / pixels.size.toFloat()
    }
    private fun paintedOnScreen(color: Int): Float {
        val image = InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot() ?: return 0f
        val pixels = IntArray(image.width * image.height)
        image.copy(android.graphics.Bitmap.Config.ARGB_8888, false).getPixels(pixels, 0, image.width, 0, 0, image.width, image.height)
        return pixels.count { it == color } / pixels.size.toFloat()
    }
    private fun capture(name: String) { compose.waitForIdle(); captureListeningStage("discover-$name") }

    /** A1 */
    @Test fun aPlayedSourceIsKeptForAddAndSavesNothingByItself() {
        openWhyKiiiKiii()
        val tracks = names("music-release").filter { it.startsWith("Track ") }
        assertEquals(listOf("Ever2Late!", "Hey Hi", "Pop Off Pop Off", "SWEET SOUR", "Candy Pink Magic Hole Flip Phone", "Blue Hour"), tracks.map { it.split(", ")[1] })
        assertTrue(shown(hasText("EP · 10 Aug 2026")))
        assertTrue(shown(hasText("6 songs · 15:37")))
        assertTrue(shown(named("Edition: Digital · Worldwide · 10 Aug 2026")))
        // A page full of songs asks no provider anything.
        assertTrue(server.uploadReads().isEmpty() && server.sent("/discovery/search").isEmpty())
        capture("release")

        tap(popOffTrack)
        waitFor(sheet)
        assertTrue(shown(hasContentDescription("Pop Off Pop Off, KiiiKiii, WhyKiiiKiii, track 3, 2 minutes 21 seconds")))
        compose.onNodeWithContentDescription("Use this source, plays now").assertIsNotEnabled()
        val video = hasContentDescription("KiiiKiii 키키 'Pop Off Pop Off' MV, STARSHIP and KiiiKiii, YouTube", substring = true) and isSelectable()
        tap(video)
        compose.onNodeWithContentDescription("Use this source, plays now").assertIsEnabled().performClick()
        val vm = model
        until("the chosen upload plays under the song's own name", 20_000) {
            vm.playback.value.let { it.source == PlaybackSource.DiscoveryPreview && it.title == "Pop Off Pop Off" && it.artist == "KiiiKiii" }
        }
        until("the next step", 5_000) { !shown(sheet) }
        assertTrue("Playing must not save", server.adds().isEmpty())
        assertTrue(shown(popOffAdd))

        tap(popOffAdd)
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"))
        assertFalse(shown(sheet))
        val add = server.adds().single()
        assertEquals("/catalog/recordings/$POP_OFF/add", add.path)
        assertEquals(setOf("url", "editionMbid"), add.body!!.keys().asSequence().toSet())
        assertEquals(server.previews().last().body!!.getString("url"), add.body.getString("url"))
        assertEquals(WHY_EDITION, add.body.getString("editionMbid"))
        // The tapped song now plays the Library copy, whose own length is shown.
        waitFor(hasContentDescription("Track 3, Pop Off Pop Off, 2 minutes 23 seconds"))
        waitFor(named("Play 1 song from WhyKiiiKiii"))
        capture("release-saved")

        val drawn = covers.asked.count { WHY_EDITION in it }
        compose.onAllNodesWithText("Library").filterToOne(hasClickAction()).performClick()
        waitFor(hasText("Pop Off Pop Off"))
        assertFalse(shown(hasText("MV", substring = true)))
        // The saved song's cover is the archive's, which redirects. It follows the song out of Discover.
        val cover = covers.tint(WHY_EDITION)
        val row = hasText("Pop Off Pop Off") and hasClickAction() and hasAnyDescendant(hasContentDescription("More for Pop Off Pop Off"))
        waitFor(row)
        until("the Library row shows the cover", 20_000) { painted("media-artwork", cover) > .3f }
        capture("library-cover")
        val listed = covers.asked.count { WHY_EDITION in it }
        compose.onNode(row).performClick()
        until("the Library copy plays", 20_000) { vm.playback.value.let { it.source == PlaybackSource.Queue && it.title == "Pop Off Pop Off" } }
        until("the small player shows the cover", 20_000) { painted("compact-artwork", cover) > .3f }
        compose.onNodeWithTag("compact-artwork", useUnmergedTree = true).performClick()
        see("Now playing")
        until("the player shows the cover", 20_000) { paintedOnScreen(cover) > .15f }
        capture("player-cover")
        val asked = covers.asked.count { WHY_EDITION in it }
        assertTrue("Once for the row, once for the player, and never on every change: $drawn $listed $asked", listed <= drawn + 2 && asked <= listed + 2)
        compose.onNode(hasContentDescription("Close Now playing")).performClick()
    }

    /** A2 */
    @Test fun choosingForAnAddStartsTheImportAtOnce() {
        server.finishImports = false
        openWhyKiiiKiii()
        tap(popOffAdd)
        waitFor(sheet)
        assertEquals(1, server.adds().size)
        assertFalse(server.adds().single().body!!.has("url"))
        capture("choose-source")
        val dance = hasContentDescription("KiiiKiii 키키 'Pop Off Pop Off' Dance Practice", substring = true) and isSelectable()
        val uploads = compose.onNodeWithTag("choose-source")
        uploads.performScrollToNode(dance)
        // At large text the song and field stay pinned over the list, so bring the row out from under them.
        if (compose.onNode(dance).getUnclippedBoundsInRoot().top < uploads.getUnclippedBoundsInRoot().top + 200.dp)
            uploads.performTouchInput { swipe(center, center + androidx.compose.ui.geometry.Offset(0f, 200.dp.toPx()), 400) }
        val before = compose.onNode(dance).getUnclippedBoundsInRoot()
        compose.onNode(dance).performClick()
        see("May be a different version")
        assertEquals("Selecting moves nothing", before, compose.onNode(dance).getUnclippedBoundsInRoot())
        capture("choose-source-selected")
        compose.onNodeWithContentDescription("Use this source, adds to Library").performClick()
        waitFor(hasContentDescription("Adding to Library: Pop Off Pop Off"))
        until("the next step", 5_000) { !shown(sheet) }
        assertEquals(2, server.adds().size)
        assertEquals("https://www.youtube.com/watch?v=fixture0006".length, server.adds().last().body!!.getString("url").length)
        see("Adding Pop Off Pop Off")
        assertFalse("Accepted is not added", shown(hasText("Added Pop Off Pop Off")))
        assertTrue(model.playback.value.source != PlaybackSource.DiscoveryPreview)
        capture("adding")
        server.finishImports = true
        see("Added Pop Off Pop Off")
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"))
    }

    /** A3, A4 and A5 */
    @Test fun musicOnlyRowsStayApartAndNeverMove() {
        search("love")
        waitFor(hasContentDescription("Love, Artist, folk-rock band"))
        assertTrue(shown(hasContentDescription("Love, Artist, Swiss")))
        assertTrue(shown(hasContentDescription("Love, John Lennon, John Lennon/Plastic Ono Band, 3 minutes 21 seconds")))
        assertTrue(shown(hasContentDescription("Love, Lana Del Rey, Lust for Life, 4 minutes 32 seconds")))
        scrollTo("discover-list", hasContentDescription("Love 38, The Magnetic Fields, 69 Love Songs", substring = true))
        val pages = server.sent("/discover/music").map { it.query["offset"] }
        assertEquals(listOf("0", "20", "40"), pages)
        scrollTo("discover-list", named("Look for newer music. This list is from 29 December 2026"))
        capture("search-end")
        assertTrue("Uploads and podcasts wait for their tabs", server.sent("/discovery/search").isEmpty() && server.sent("/discovery/podcasts").isEmpty())

        search("black sabbath")
        waitFor(hasContentDescription("Black Sabbath, Artist, UK heavy metal band"))
        assertTrue(shown(hasContentDescription("Black Sabbath, Black Sabbath, Black Sabbath, 6 minutes 20 seconds")))
        tap(named("Black Sabbath, Black Sabbath, Release, 1970"))
        waitFor(hasContentDescription("Retry tracklist"))
        compose.onNodeWithContentDescription("Back").performClick()

        search("about a girl nirvana")
        val live = "live, 1993-11-18: MTV Studios, New York, NY, USA"
        waitFor(hasContentDescription("About a Girl, Nirvana, Bleach, 2 minutes 48 seconds"))
        assertTrue(shown(hasContentDescription("About a Girl, Nirvana, MTV Unplugged in New York, 3 minutes 38 seconds, $live")))
        server.automatic = server.uploads().getJSONObject(0).getString("url")
        tap(named("Add to Library: About a Girl, Nirvana, $live"))
        waitFor(hasContentDescription("In Library: About a Girl"))
        val unplugged = server.rows("nirvana").getJSONObject(1)
        val add = server.adds().single()
        assertEquals("/catalog/recordings/${unplugged.getString("mbid")}/add", add.path)
        assertEquals(unplugged.getString("indexRef"), add.body!!.getString("indexRef"))
        assertTrue("The Bleach recording is still not saved", shown(named("Add to Library: About a Girl, Nirvana")))
    }

    /** A loose match offers uploads first. Late rows join at the end. */
    @Test fun aLooseMatchLeadsWithUploadsAndLateRowsLeaveTheRestInPlace() {
        val late = CountDownLatch(1)
        search("pop off remix")
        val offer = named("Search uploads for “pop off remix”")
        waitFor(offer)
        val first = server.rows("weak").getJSONObject(0).getString("title")
        val row = hasText(first) and hasClickAction()
        waitFor(row)
        val before = compose.onAllNodes(row)[0].getUnclippedBoundsInRoot()
        assertTrue(compose.onNode(offer).getUnclippedBoundsInRoot().top < before.top)
        capture("search-weak")
        until("one question for newer music", 10_000) { server.sent("/discover/music").any { it.query["live"] == "1" } }
        late.countDown()
        until("the next step", 10_000) { app.graph.discovery.state.value.newer.name == "Found" }
        assertEquals(before, compose.onAllNodes(row)[0].getUnclippedBoundsInRoot())
        scrollTo("discover-list", hasContentDescription(server.rows("weakLate").getJSONObject(1).getString("title"), substring = true))
        assertEquals(1, server.sent("/discover/music").count { it.query["live"] == "1" })
    }

    /** A6 */
    @Test fun aTitleOutsideTheCatalogCarriesItsWordsToUploadsAndKeepsTheirTitle() {
        search("zzqx marigold static")
        see("No matches")
        capture("search-none")
        assertTrue(server.sent("/discovery/search").isEmpty())
        tap(named("Search uploads for “zzqx marigold static”"))
        val title = "Pop Off Pop Off"
        waitFor(named("Open upload on YouTube: $title"))
        compose.onNode(hasText("Uploads") and isSelectable()).assertIsSelected()
        assertEquals(setOf("zzqx marigold static"), server.sent("/discovery/search").map { it.query["q"] }.toSet())
        assertEquals(2, server.sent("/discovery/search").size)
        capture("uploads")
        compose.onAllNodes(named("Add to Library: $title"))[0].performClick()
        tapText("Import to Library")
        until("the next step", 10_000) { server.sent("/source-selections").isNotEmpty() }
        waitFor(hasContentDescription("Adding to Library: $title"))
        assertTrue("An upload without a song sends no song", server.adds().isEmpty())
    }

    /** A7 */
    @Test fun aBusyMusicBrainzKeepsEverythingTheServerAlreadyHas() {
        server.musicBrainzBusy = true
        search("KiiiKiii")
        tap(named("KiiiKiii, Artist, South Korean girl group"))
        // No type words yet, so a release shows its year alone.
        waitFor(named("WhyKiiiKiii, 2026"))
        capture("artist-busy")
        scrollTo("music-artist", named("WhyKiiiKiii, 2026")).performClick()
        see("Couldn’t load the tracklist")
        assertTrue(shown(hasText("WhyKiiiKiii") and isHeading()))
        assertTrue(shown(named("Open artist: KiiiKiii")))
        for (wrong in listOf("No matches", "No tracks listed")) assertFalse(shown(hasText(wrong)))
        assertFalse("An unordered list is not a tracklist", shown(hasTestTag("track-row")))
        capture("release-busy")
        server.cached = setOf(WHY_KIIIKIII)
        tap(named("Retry tracklist"))
        waitFor(hasContentDescription("Track 3, Pop Off Pop Off", substring = true))

        compose.onNodeWithContentDescription("Back").performClick()
        compose.onNodeWithContentDescription("Back").performClick()
        // The list stays while newer music cannot be looked for, and Retry asks the same question again.
        search("love")
        val newer = named("Look for newer music. This list is from 29 December 2026")
        waitFor(hasContentDescription("Love, Artist, Swiss"))
        scrollTo("discover-list", hasContentDescription("Love 38, The Magnetic Fields, 69 Love Songs", substring = true))
        scrollTo("discover-list", newer).performClick()
        waitFor(named("Retry looking for newer music"))
        assertTrue(shown(hasText("Couldn’t look for newer music")))
        assertTrue(shown(hasContentDescription("Love 38, The Magnetic Fields, 69 Love Songs", substring = true)))
        capture("newer-busy")
        val asked = server.sent("/discover/music").count { it.query["live"] == "1" }
        server.musicBrainzBusy = false
        compose.onNode(named("Retry looking for newer music")).performClick()
        see("Nothing newer found")
        assertEquals(asked + 1, server.sent("/discover/music").count { it.query["live"] == "1" })
        capture("newer-nothing")
        server.musicDown = true
        search("anything else")
        see("Couldn’t search music")
        assertTrue(shown(named("Retry music search")) && shown(named("Search uploads for “anything else”")))
        assertFalse(shown(hasText("No matches")))
        assertTrue("An outage is not permission to show uploads", server.sent("/discovery/search").isEmpty())
        capture("search-down")
    }

    /** A8 */
    @Test fun aMissingCoverKeepsItsPlaceAndIsAskedForOnce() {
        search("KiiiKiii")
        val row = hasContentDescription("UNCUT GEM, KiiiKiii, Release, 2025") and hasClickAction()
        waitFor(row)
        // An earlier journey in this process may have left the covers in the public cache.
        until("covers are drawn", 10_000) { com.soundq.android.product.discovery.CoverArt.rows.resources()[2] > 0 }
        val withCover = compose.onNode(row).getUnclippedBoundsInRoot()
        capture("search-all")
        covers.missing = true
        search("paper boats")
        val song = hasContentDescription("Paper Boats, Fixture Ensemble, Folded, 3 minutes 23 seconds") and hasClickAction()
        waitFor(song)
        val group = server.rows("uncovered").getJSONObject(0).getString("coverGroupMbid")
        until("the archive is asked") { covers.asked.any { group in it } }
        compose.waitForIdle()
        capture("no-cover")
        val without = compose.onNode(song).getUnclippedBoundsInRoot()
        assertEquals((withCover.bottom - withCover.top).value, (without.bottom - without.top).value, .5f)
        // Two rows share the cover, and coming back asks the archive nothing new.
        assertEquals(1, covers.asked.count { group in it })
        search("love"); waitFor(hasContentDescription("Love, Artist, Swiss")); search("paper boats"); waitFor(song)
        compose.waitForIdle()
        assertEquals(1, covers.asked.count { group in it })
        tap(song)
        until("a song without a cover still plays or asks") { server.uploadReads().isNotEmpty() }
    }

    /** A9 */
    @Test fun aLateAnswerNeverOpensASheetOverAnotherPageOrSong() {
        openWhyKiiiKiii()
        val path = "/catalog/recordings/$POP_OFF/uploads"
        val first = CountDownLatch(1).also { server.held[path] = it }
        tap(popOffTrack)
        until("the next step", 10_000) { server.sent(path).size == 1 }
        compose.onNodeWithContentDescription("Back").performClick()
        waitFor(hasContentDescription("Search KiiiKiii’s music") and hasSetTextAction())
        first.countDown()
        Thread.sleep(1_500)
        assertFalse(shown(sheet))

        scrollTo("music-artist", named("WhyKiiiKiii, EP, 2026")).performClick()
        waitFor(popOffTrack)
        val second = CountDownLatch(1).also { server.held[path] = it }
        tap(popOffTrack)
        until("the next step", 10_000) { server.sent(path).size == 2 }
        server.automatic = server.uploads().getJSONObject(0).getString("url")
        tap(hasContentDescription("Track 2, Hey Hi", substring = true) and hasClickAction())
        val vm = model
        until("the song tapped last plays", 20_000) { vm.playback.value.title == "Hey Hi" }
        server.automatic = null
        second.countDown()
        Thread.sleep(1_500)
        assertFalse(shown(sheet))
        assertEquals("Hey Hi", vm.playback.value.title)
    }

    /** Every way Choose source can come up short, in its own words. */
    @Test fun chooseSourceNamesWhatFailedAndKeepsAWayForward() {
        server.uploadsFail = setOf("soundcloud")
        openWhyKiiiKiii()
        tap(named("More for Pop Off Pop Off, KiiiKiii"))
        see("Choose source")
        capture("song-menu")
        tapText("Choose source")
        waitFor(sheet)
        waitFor(hasContentDescription("SoundCloud, couldn’t be searched"))
        compose.onNodeWithTag("choose-source").performScrollToNode(hasText("Couldn’t search SoundCloud"))
        capture("choose-source-one-failed")
        val kept = server.uploadReads().size
        server.uploadsFail = emptySet()
        tap(named("Retry SoundCloud search"))
        until("the next step", 10_000) { server.uploadReads().size == kept + 1 }
        assertEquals("soundcloud", server.uploadReads().last().query["provider"])
        until("the next step", 10_000) { !shown(hasText("Couldn’t search SoundCloud")) }

        server.uploadsFail = setOf("youtube", "soundcloud")
        field("Search uploads or paste a link").performTextReplacement("nobody answers")
        see("Couldn’t search YouTube or SoundCloud")
        assertFalse(shown(hasText("No uploads found")))
        capture("choose-source-all-failed")
        server.uploadsFail = emptySet()
        server.uploadRows = { JSONArray() }
        field("Search uploads or paste a link").performTextReplacement("nothing there")
        see("No uploads found")
        capture("choose-source-nothing")

        tapText("Paste a link")
        field("YouTube or SoundCloud link").performTextReplacement("https://example.test/song")
        see("Only YouTube video or SoundCloud track links work")
        field("YouTube or SoundCloud link").performTextReplacement("https://soundcloud.com/soundq-fixture/protected")
        see("This upload is protected and can’t be added")
        server.uploadRows = { server.uploads() }
        field("YouTube or SoundCloud link").performTextReplacement(server.uploads().getJSONObject(1).getString("url"))
        until("the next step", 10_000) { compose.onAllNodes(isSelectable() and isSelected() and hasContentDescription("Pop Off Pop Off, KiiiKiii", substring = true)).fetchSemanticsNodes().size == 1 }
        compose.onNodeWithContentDescription("Use this source, adds to Library").assertIsEnabled()
        capture("choose-source-link")
    }

    /** What is saved here is checked after any Library change, once for all of it, and the check is not a change itself. */
    @Test fun severalSavedSongsLeaveTheLibraryAlone() {
        server.automatic = server.uploads().getJSONObject(0).getString("url")
        openWhyKiiiKiii()
        for (title in listOf("Hey Hi", "Pop Off Pop Off", "SWEET SOUR")) {
            tap(named("Add to Library: $title, KiiiKiii"))
            waitFor(hasContentDescription("In Library: $title"))
        }
        fun reads() = server.sent("/library").size
        assertTrue("Three saves: ${reads()}", reads() <= 12)
        Thread.sleep(1_500)
        val before = reads()
        val scope = app.graph.session.capture()!!
        assertNotNull(app.graph.api.trackDetailsSnapshot(scope, com.soundq.android.data.TrackId(server.saved.getValue(POP_OFF))) { true })
        Thread.sleep(4_000)
        assertEquals("One readback and one check", before + 2, reads())
        assertEquals(3, server.adds().size)
    }

    /** One upload is never two songs, and the newest pick replaces a download that is still running. */
    @Test fun aSavedUploadIsNamedAndTheNewestPickWins() {
        server.finishImports = false
        val video = server.uploads().getJSONObject(1)
        server.used = mapOf(video.getString("url") to "Ever2Late!")
        fun upload(row: org.json.JSONObject) = isSelectable() and hasContentDescription("${row.getString("title")}, ${row.getString("uploader")}, ${if (row.getString("provider") == "youtube") "YouTube" else "SoundCloud"}", substring = true)
        openWhyKiiiKiii()
        tap(popOffAdd)
        waitFor(sheet)
        tap(upload(video))
        compose.onNodeWithContentDescription("Use this source, adds to Library").performClick()
        see("Already saved as Ever2Late!")
        assertTrue("Another upload can be chosen", shown(sheet))
        assertTrue(shown(hasContentDescription("Already saved as Ever2Late!", substring = true) and isSelectable()))
        capture("choose-source-already-saved")
        tap(upload(server.uploads().getJSONObject(0)))
        assertFalse(shown(hasText("Already saved as Ever2Late!") and hasAnyAncestor(hasTestTag("choose-source"))))
        compose.onNodeWithContentDescription("Use this source, adds to Library").performClick()
        see("Adding Pop Off Pop Off")
        until("the sheet closes") { !shown(sheet) }

        tap(named("More for Pop Off Pop Off, KiiiKiii"))
        tapText("Choose source")
        waitFor(sheet)
        tap(upload(server.uploads().getJSONObject(2)))
        compose.onNodeWithContentDescription("Use this source, adds to Library").performClick()
        until("the sheet closes") { !shown(sheet) }
        val asked = server.adds().mapNotNull { it.body!!.optString("url").ifEmpty { null } }
        assertEquals(listOf(1, 0, 2).map { server.uploads().getJSONObject(it).getString("url") }, asked)
        // The older download has failed on the server by now. Nothing about it may show.
        Thread.sleep(6_000)
        assertTrue(shown(hasText("Adding Pop Off Pop Off")))
        for (old in listOf("Couldn’t add", "failed")) assertFalse(shown(hasText(old, substring = true)))
        server.finishImports = true
        see("Added Pop Off Pop Off")
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"))
    }

    /** A matched upload without audio is marked, and a different one plays without another tap on the song. */
    @Test fun anUploadThatWillNotPlayIsMarkedAndAnAccountChangeClearsEverything() {
        val broken = server.uploads().getJSONObject(0).getString("url")
        server.automatic = broken
        server.previewMissing = setOf(broken)
        openWhyKiiiKiii()
        tap(popOffTrack)
        waitFor(sheet)
        see("Couldn’t play")
        capture("choose-source-would-not-play")
        val second = server.uploads().getJSONObject(1)
        compose.onAllNodes(isSelectable() and hasContentDescription("Pop Off Pop Off, KiiiKiii, ${if (second.getString("provider") == "youtube") "YouTube" else "SoundCloud"}", substring = true))[0].performClick()
        compose.onNodeWithContentDescription("Use this source, plays now").performClick()
        until("the next step", 20_000) { model.playback.value.title == "Pop Off Pop Off" && !shown(sheet) }
        assertEquals(1, app.graph.musicAdds.state.value.size)
        val vm = model
        compose.runOnIdle { vm.logout() }
        until("the choice belonged to that account", 10_000) { app.graph.musicAdds.state.value.isEmpty() }
    }
}
