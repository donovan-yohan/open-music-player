package com.soundq.android

import android.app.Activity
import android.app.Application
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.os.Bundle
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModelProvider
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.ApiEndpoint
import com.soundq.android.data.SecretTokens
import com.soundq.android.data.SessionStore
import com.soundq.android.playback.PlaybackSource
import com.soundq.android.playback.SoundQLibraryService
import com.soundq.android.product.ProductViewModel
import mockwebserver3.Dispatcher
import org.json.JSONArray
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Discover through the product root, the signed-in client and loopback TLS. The ticket's examples, by number. */
class DiscoverMusicJourneyTest {
    @get:Rule val compose = createAndroidComposeRule<MainActivity>()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as FixtureApplication
    private val model get() = compose.runOnIdle { ViewModelProvider(compose.activity)[ProductViewModel::class.java] }
    private lateinit var fallback: Dispatcher
    private lateinit var server: DiscoverMusicFixture
    private lateinit var covers: CoverFixture
    /** A save reads its own length, the list and every other saved song, once each. */
    private var libraryReads = 12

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
        val busy = routes.filter { (route, count) -> count > if (route.startsWith("GET /downloads")) 40 else if (route == "GET /library") libraryReads else 12 }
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
    private fun painted(tag: String, color: Int?): Float {
        val art = compose.onAllNodesWithTag(tag, useUnmergedTree = true)
        if (art.fetchSemanticsNodes().isEmpty()) return 0f
        if (color == null) return 1f // A real cover placed on the device for a local capture.
        val image = art[0].captureToImage()
        val pixels = IntArray(image.width * image.height).also { image.readPixels(it) }
        return pixels.count { it == color } / pixels.size.toFloat()
    }
    private fun paintedOnScreen(color: Int?): Float {
        // A real cover has no one colour to look for. Frames only move with the test's own clock, so let a few pass.
        if (color == null) { repeat(5) { Thread.sleep(300); compose.waitForIdle() }; return 1f }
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
        // An album's song has no index reference. The open edition says which song it is while MusicBrainz is busy.
        tap(popOffTrack)
        waitFor(sheet)
        waitFor(isSelectable() and hasContentDescription("YouTube", substring = true) and hasContentDescription("Pop Off", substring = true))
        assertEquals(mapOf("editionMbid" to WHY_EDITION), server.uploadReads().single().query)
        compose.onNodeWithContentDescription("Close").performClick()
        until("the sheet closes") { !shown(sheet) }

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

    /** Only a new visit asks for the landing page again. */
    private fun visitDiscover() {
        compose.onAllNodesWithText("Home").filterToOne(hasClickAction()).performClick()
        compose.onAllNodesWithText("Discover").filterToOne(hasClickAction()).performClick()
    }
    /** The visit that is already open asks once too, and has to be over before there is something to show. */
    private fun visitPicks() {
        until("the first visit has asked") { (server.routes["GET /me/discovery/picks"] ?: 0) > 0 }
        server.picks = true
        visitDiscover()
    }
    private val popOffPick get() = hasContentDescription("Pop Off Pop Off, KiiiKiii, WhyKiiiKiii, 2 minutes 21 seconds") and hasClickAction()
    private val nextPick get() = hasContentDescription("Love, Lana Del Rey, Lust for Life, 4 minutes 32 seconds") and hasClickAction()

    private val goOn get() = server.rows("kiiikiii").let { rows -> (0 until rows.length()).map(rows::getJSONObject).first { it.optString("title") == "Go On" } }

    /** The first thing in Discover. Its songs look and act like search results, and nothing moves while one is added. */
    @Test fun theLandingPagesSongsAreAddedWhereTheyStand() {
        server.finishImports = false
        visitPicks()
        waitFor(popOffPick)
        assertTrue(shown(hasText("For you") and isHeading()))
        until("the first song shows its album's cover") { painted("media-artwork", covers.tint(server.rows("nirvana").getJSONObject(0).getString("albumMbid"))) > .3f }
        for (old in listOf("Local index", "Find sources", "2026-08-10")) assertFalse(old, shown(hasText(old, substring = true)))
        val asked = server.sent("/discover/music").map { it.query }
        assertTrue("An unknown server is asked one empty question, and a known one nothing: $asked", asked.size <= 1 && asked.all { it.isEmpty() })
        capture("landing")
        val lists = server.sent("/me/discovery/picks").size
        val place = compose.onNode(nextPick).getUnclippedBoundsInRoot()

        server.automatic = server.uploads().getJSONObject(0).getString("url")
        tap(popOffAdd)
        waitFor(hasContentDescription("Adding to Library: Pop Off Pop Off"))
        assertEquals(setOf("indexRef"), server.adds().single().body!!.keys().asSequence().toSet())
        capture("landing-adding")
        val reads = server.sent("/library").size
        server.finishImports = true
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"))
        until("the Library is read again") { server.sent("/library").size > reads }
        Thread.sleep(2_000)
        assertTrue("The saved song keeps its row", shown(hasContentDescription("In Library: Pop Off Pop Off")))
        assertEquals("Nothing moves under the finger", place, compose.onNode(nextPick).getUnclippedBoundsInRoot())
        assertEquals("The list is read once in a visit", lists, server.sent("/me/discovery/picks").size)
        capture("landing-saved")

        // Removed while it is still on the shelf, it is offered again in the same place, and can be added once more.
        app.graph.api.trackDetailsRemove(app.graph.session.capture()!!, com.soundq.android.data.TrackId(server.saved.getValue(POP_OFF))) { true }
        waitFor(popOffAdd)
        assertEquals(place, compose.onNode(nextPick).getUnclippedBoundsInRoot())
        tap(popOffAdd)
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"))

        scrollTo("discover-list", hasContentDescription("View all recommendations") and hasClickAction()).performClick()
        scrollTo("discover-list", hasContentDescription("Love, Keyshia Cole, The Way It Is, 4 minutes 15 seconds"))
        scrollTo("discover-list", hasText("Release radar") and isHeading())
        until("a row that just came into view shows its cover") { paintedOnScreen(covers.tint(goOn.getString("albumMbid"))) > .005f }
        capture("landing-radar")

        visitDiscover()
        waitFor(nextPick)
        assertFalse("The next visit leaves the saved song out", shown(popOffPick))
        assertEquals("Nothing is added by itself", 2, server.adds().size)
        assertTrue("A server seen once is not asked again", server.sent("/discover/music").size <= 1)
    }

    @Test fun aLandingSongWithoutASourceAsksForOneAndAnAccountChangeForgetsIt() {
        server.finishImports = false
        visitPicks()
        tap(popOffPick)
        waitFor(sheet)
        assertEquals("The index reference finds the song while MusicBrainz is busy", setOf("indexRef"), server.uploadReads().single().query.keys)
        assertTrue("Listening saves nothing", server.adds().isEmpty())
        capture("landing-choose-source")
        compose.onNodeWithContentDescription("Close").performClick()
        until("the sheet closes") { !shown(sheet) }
        waitFor(hasContentDescription("Needs a source", substring = true))

        tap(popOffAdd)
        waitFor(sheet)
        tap(hasContentDescription("KiiiKiii 키키 'Pop Off Pop Off' MV, STARSHIP and KiiiKiii, YouTube", substring = true) and isSelectable())
        compose.onNodeWithContentDescription("Use this source, adds to Library").performClick()
        waitFor(hasContentDescription("Adding to Library: Pop Off Pop Off"))
        until("the sheet closes") { !shown(sheet) }
        assertEquals(setOf("url", "indexRef"), server.adds().single().body!!.keys().asSequence().toSet())

        tap(named("More for Pop Off Pop Off, KiiiKiii"))
        see("Open album")
        val vm = model
        compose.runOnIdle { vm.logout() }
        until("the other account starts with nothing") { app.graph.musicAdds.state.value.isEmpty() && !shown(hasText("Open album")) && !shown(popOffPick) }
    }

    /** The phone remembers a newer server, which has since gone back. */
    @Test fun aServerThatLostItsMusicGetsTheOlderLandingRowsBack() {
        visitPicks()
        waitFor(popOffPick)
        server.older = true
        tap(popOffAdd)
        waitFor(named("Find sources for Pop Off Pop Off"))
        assertFalse(shown(popOffAdd))
        assertEquals("Asked for once, and never replayed", 1, server.sent("/catalog/recordings/04894c82-6127-463c-85d2-e3ef9965c513/add").size)
        assertTrue(app.graph.musicAdds.state.value.values.none { it.busy || it.track != null })
    }

    @Test fun anOlderServerKeepsItsOwnLandingRows() {
        server.older = true
        server.picks = true
        // It says so itself, even to a phone that last saw a newer one.
        search("kiiikiii")
        until("the older search takes over") { !app.graph.discovery.state.value.musicFirst }
        compose.onNodeWithContentDescription("Clear search").performClick()
        visitDiscover()
        waitFor(named("Find sources for Pop Off Pop Off"))
        assertTrue(shown(hasText("Local index · Dec 29, 2026")))
        assertTrue(shown(hasText("2026-08-10 · Find sources", substring = true)))
        assertFalse(shown(popOffAdd))
        capture("landing-older")
        assertTrue(server.uploadReads().isEmpty() && server.adds().isEmpty())
    }

    private fun tab(name: String) = compose.onAllNodesWithText(name).filterToOne(hasClickAction()).performClick()
    /** More offers both ways to get the song again. */
    private fun assertOffered(more: SemanticsMatcher) {
        tap(more)
        see("Add to Library"); assertTrue(shown(hasText("Choose source") and hasClickAction())); assertFalse(shown(hasText("Play next")))
        compose.onNodeWithContentDescription("Close").performClick()
        until("the menu closes") { !shown(hasText("Add to Library") and hasClickAction()) }
    }

    /** MusicBrainz joined two entries for one album. The page opens from the old one and goes on under the new one. */
    @Test fun aMergedAlbumKeepsTheIdItAnsweredWith() {
        val left = "aaa11111-5555-4444-8ccc-000000000077"
        server.merged = mapOf(WHY_KIIIKIII to left)
        openWhyKiiiKiii()
        tap(hasContentDescription("Edition: ", substring = true) and hasClickAction())
        tap(isSelectable() and hasContentDescription("11 Aug 2026", substring = true))
        waitFor(hasContentDescription("Edition: CD · South Korea · 11 Aug 2026"))
        waitFor(hasContentDescription("Pop Off Pop Off", substring = true) and hasClickAction())
        assertEquals(listOf("/discover/releases/$WHY_KIIIKIII" to emptySet<String>(), "/discover/releases/$left" to setOf("edition")),
            server.sent.filter { it.path.startsWith("/discover/releases/") }.map { it.path to it.query.keys })
    }

    /** Looks from the top, in either direction. Scrolling to a node that is above the screen does not always find it. */
    private fun find(tag: String, matcher: SemanticsMatcher): SemanticsNodeInteraction {
        val list = compose.onNodeWithTag(tag)
        var index = 0
        while (runCatching { list.performScrollToIndex(index) }.isSuccess) {
            if (shown(matcher)) {
                // One more step lifts a row that only just came in at the bottom.
                runCatching { list.performScrollToIndex(index + 3) }
                if (!shown(matcher)) list.performScrollToIndex(index)
                return compose.onNode(matcher)
            }
            index += 3
        }
        throw AssertionError("${matcher.description} is not in $tag")
    }

    /** The way to replace bad audio: take the song out of the Library, then add it from another source. */
    @Test fun aSongRemovedFromTheLibraryIsOfferedAgainOnEveryPage() {
        server.savedBefore(POP_OFF, 90)
        server.savedBefore(server.rows("kiiikiii").let { rows -> (0 until rows.length()).map(rows::getJSONObject).first { it.optString("title") == "Hey Hi" } }.getString("mbid"), 91)
        app.graph.library.refine(com.soundq.android.data.LibraryQuery()) // Signing in read it before these were there.
        fun questions() = server.sent.count { it.path.startsWith("/discover/") }
        search("KiiiKiii")
        waitFor(named("KiiiKiii, Artist, South Korean girl group"))
        find("discover-list", hasContentDescription("In Library: Pop Off Pop Off"))
        var asked = questions()

        tab("Library")
        tap(named("More for Pop Off Pop Off"))
        compose.onNodeWithText("Song details").performScrollTo().performClick()
        until("the details are read") { app.graph.trackDetails.state.value.let { it.detail != null && !it.loading } }
        compose.onNodeWithText("Remove from Library").performScrollTo().performClick()
        compose.onNodeWithText("Confirm Library removal").performClick()
        until("the song is removed") { app.graph.trackDetails.state.value.missing }
        compose.onNodeWithContentDescription("Close Song details").performScrollTo().performClick()

        tab("Discover")
        find("discover-list", popOffAdd)
        assertOffered(named("More for Pop Off Pop Off, KiiiKiii"))
        capture("search-removed")
        find("discover-list", hasContentDescription("In Library: Hey Hi"))
        assertEquals("No search ran again", asked, questions())

        // Now playing can open Song details over a page, so a song can also leave while its page is open.
        find("discover-list", named("KiiiKiii, Artist, South Korean girl group")).performClick()
        waitFor(named("WhyKiiiKiii, EP, 2026"))
        find("music-artist", named("WhyKiiiKiii, EP, 2026")).performClick()
        waitFor(named("Play 1 song from WhyKiiiKiii"))
        asked = questions()
        app.graph.api.trackDetailsRemove(app.graph.session.capture()!!, com.soundq.android.data.TrackId(91)) { true }
        val heyHi = named("Add to Library: Hey Hi, KiiiKiii")
        waitFor(heyHi)
        assertFalse("Nothing here is left to play", shown(hasContentDescription("from WhyKiiiKiii", substring = true)))
        assertOffered(named("More for Hey Hi, KiiiKiii"))
        capture("release-removed")
        compose.onNodeWithContentDescription("Back").performClick()
        find("music-artist", hasText("View all songs") and hasClickAction()).performClick()
        find("music-shelf", heyHi)
        compose.onNodeWithContentDescription("Back").performClick()
        compose.onNodeWithContentDescription("Back").performClick()
        find("discover-list", heyHi)
        val later = server.sent.filter { it.path.startsWith("/discover/") }.drop(asked)
        assertTrue("Only the song list went on to its next rows: ${later.map { it.query }}", later.all { it.query["offset"].orEmpty() !in setOf("", "0") })

        find("discover-list", popOffAdd)
        // Another source, saved as the very track that was removed.
        tap(named("More for Pop Off Pop Off, KiiiKiii")); tapText("Choose source")
        waitFor(sheet)
        tap(hasContentDescription("KiiiKiii 키키 'Pop Off Pop Off' MV, STARSHIP and KiiiKiii, YouTube", substring = true) and isSelectable())
        compose.onNodeWithContentDescription("Use this source, adds to Library").performClick()
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"))
        assertEquals(1, server.adds().size)

        // Removed on another device. Nothing has told this phone yet, so a tap finds out and plays it like any unsaved song.
        server.removeTrack(server.saved.getValue(POP_OFF))
        server.automatic = server.uploads().getJSONObject(0).getString("url")
        compose.onNode(hasContentDescription("Pop Off Pop Off, KiiiKiii", substring = true) and hasClickAction() and hasAnyAncestor(hasTestTag("discover-list")) and
            SemanticsMatcher("is the row") { node -> node.config.getOrNull(SemanticsProperties.ContentDescription)?.firstOrNull()?.startsWith("Pop Off") == true }).performClick()
        val vm = model
        until("it is auditioned", 20_000) { vm.playback.value.let { it.source == PlaybackSource.DiscoveryPreview && it.title == "Pop Off Pop Off" } }
        waitFor(popOffAdd)
        assertFalse(shown(hasText("Couldn’t play", substring = true)))
        assertEquals("Listening saves nothing", 1, server.adds().size)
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

    private fun upload(row: org.json.JSONObject) = isSelectable() and hasContentDescription("${row.getString("title")}, ${row.getString("uploader")}, ${if (row.getString("provider") == "youtube") "YouTube" else "SoundCloud"}", substring = true)
    private fun chooseAgain() { tap(named("More for Pop Off Pop Off, KiiiKiii")); tapText("Choose source"); waitFor(sheet) }
    private val replaces get() = named("Use this source, replaces your copy of Pop Off Pop Off")
    private fun strip(text: String) = hasText(text) and hasAnySibling(hasContentDescription("Dismiss import progress"))

    /** Changing your mind is never ignored, whatever finished behind the sheet, and your copy plays until the new one is there. */
    @Test fun aChangedMindReplacesTheCopyYouHave() {
        libraryReads = 16 // Three saves, and a fourth attempt that fails.
        server.finishImports = false
        fun url(index: Int) = server.uploads().getJSONObject(index).getString("url")
        fun picked() = server.adds().mapNotNull { it.body!!.optString("url").ifEmpty { null } }
        openWhyKiiiKiii()
        tap(popOffAdd)
        waitFor(sheet)
        tap(upload(server.uploads().getJSONObject(0)))
        compose.onNodeWithContentDescription("Use this source, adds to Library").performClick()
        until("the sheet closes") { !shown(sheet) }

        chooseAgain()
        waitFor(upload(server.uploads().getJSONObject(2)))
        assertTrue(shown(named("Use this source, adds to Library")))
        server.finishImports = true
        until("the first upload is saved behind the sheet", 20_000) { app.graph.musicAdds.state.value.values.single().track != null }
        val old = server.saved.getValue(POP_OFF)
        waitFor(replaces)
        assertTrue(shown(hasText("Replaces your copy")))
        server.finishImports = false
        tap(upload(server.uploads().getJSONObject(2)))
        capture("choose-source-replaces")
        tap(replaces)
        until("the newest pick is sent") { picked() == listOf(url(0), url(2)) }
        until("the sheet closes") { !shown(sheet) }
        waitFor(hasContentDescription("Adding to Library: Pop Off Pop Off"))
        assertFalse("Nothing is replaced yet", shown(hasText("Replaced", substring = true)))

        // The old copy plays meanwhile, here and further down the queue.
        tap(hasContentDescription("Track 3, Pop Off Pop Off", substring = true) and hasClickAction())
        val vm = model
        fun queue() = vm.playback.value.queue.map { it.trackId }
        until("the copy you have still plays", 20_000) { vm.playback.value.let { it.source == PlaybackSource.Queue && it.isPlaying } && queue() == listOf(old) }
        tap(named("More for Pop Off Pop Off, KiiiKiii"))
        assertTrue(shown(hasText("Choose source") and hasClickAction()))
        capture("song-menu-saved")
        tapText("Play next")
        until("it is queued once more") { queue() == listOf(old, old) }

        server.finishImports = true
        waitFor(strip("Replaced Pop Off Pop Off"), 20)
        val new = server.saved.getValue(POP_OFF)
        assertNotEquals(old, new)
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"))
        assertFalse("The old copy did not leave; it was replaced", shown(popOffAdd))
        until("what comes later in the queue is the new copy") { queue().last() == new }
        assertTrue("The song that is sounding is not cut off", vm.playback.value.isPlaying && queue() == listOf(old, new))
        compose.runOnIdle { vm.controller.toggle() }
        until("a pause is the moment to change it") { queue() == listOf(new, new) }
        compose.runOnIdle { vm.controller.toggle() }
        until("the new copy plays", 20_000) { vm.playback.value.isPlaying }
        assertTrue("Nothing asks for the old one again", server.sent("/playback/urls").takeLastWhile { it.body!!.getJSONArray("trackIds").getLong(0) != old }.isNotEmpty())
        compose.runOnIdle { vm.controller.toggle() }
        capture("release-replaced")

        // The upload you already have changes nothing, and says so.
        chooseAgain()
        tap(upload(server.uploads().getJSONObject(2)))
        tap(replaces)
        see("Already your copy")
        assertTrue("Another upload can still be chosen", shown(sheet))
        assertEquals(new, server.saved.getValue(POP_OFF))
        capture("choose-source-already-yours")

        // A new download that fails leaves the copy alone and offers both ways on.
        server.failImports = true
        tap(upload(server.uploads().getJSONObject(1)))
        tap(replaces)
        until("the sheet closes") { !shown(sheet) }
        waitFor(strip("Couldn’t replace Pop Off Pop Off. Your copy is still here."), 20)
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"))
        capture("replace-failed")
        tap(named("Open Imports"))
        waitFor(named("Retry Pop Off Pop Off")); assertTrue(shown(named("Choose source for Pop Off Pop Off")))
        assertTrue(shown(hasText("Couldn’t replace Pop Off Pop Off. Your copy is still here.")))
        capture("imports-replace-failed")
        server.failImports = false
        tap(named("Retry Pop Off Pop Off"))
        until("the same upload is asked for again") { picked().takeLast(2) == listOf(url(1), url(1)) }
        until("the retry is saved", 20_000) { server.saved.getValue(POP_OFF) !in setOf(old, new) }
        compose.onNodeWithContentDescription("Close Imports").performClick()
        // Back on the album Imports was opened from.
        find("music-release", hasContentDescription("In Library: Pop Off Pop Off"))

        tab("Library")
        until("one song, the new one") { app.graph.library.state.value.rows.map { it.id.value } == listOf(server.saved.getValue(POP_OFF)) }
    }

    /** Nothing in memory, as after a restart. The server's list is what brings the adds back. */
    @Test fun addsFromBeforeARestartKeepTheirNamesAndBothWaysForward() {
        val picked = server.uploads().getJSONObject(1).getString("url")
        server.broken = setOf(picked)
        server.finishImports = false
        server.automatic = server.uploads().getJSONObject(0).getString("url")
        openWhyKiiiKiii()
        tap(named("Add to Library: SWEET SOUR, KiiiKiii"))
        waitFor(hasContentDescription("Adding to Library: SWEET SOUR"))
        chooseAgain()
        tap(upload(server.uploads().getJSONObject(1)))
        compose.onNodeWithContentDescription("Use this source, adds to Library").performClick()
        until("the download failed", 20_000) { app.graph.musicAdds.state.value.values.any { it.phase.name == "Failed" } }
        val vm = model
        compose.runOnIdle { vm.logout() }
        until("nothing is remembered") { app.graph.session.capture() == null && app.graph.musicAdds.state.value.isEmpty() }
        val before = server.sent("/downloads").size
        tab("Library")
        compose.signInThroughSettings("discover-music@example.test", "fixture-only-password") { app.graph.session.capture() != null }

        // What still runs says so before anything is opened. What had failed waits in Imports.
        waitFor(strip("Adding SWEET SOUR"), 20)
        assertEquals("One question for each start", before + 1, server.sent("/downloads").size)
        tap(named("Open Imports"))
        waitFor(named("Retry Pop Off Pop Off")); assertTrue(shown(named("Choose source for Pop Off Pop Off")))
        assertTrue(shown(hasText("Pop Off Pop Off")) && shown(hasText("KiiiKiii · WhyKiiiKiii")) && shown(hasText("Couldn’t add", substring = true)))
        assertTrue(shown(hasText("SWEET SOUR")))
        until("the song shows its cover", 20_000) { painted("media-artwork", covers.tint(WHY_EDITION)) > .3f }
        assertEquals("Only an ordinary link is named after its provider", 1, compose.onAllNodesWithText("YouTube import").fetchSemanticsNodes().size)
        capture("imports-after-restart")

        // Turning the phone leaves the page, the link that is half typed and the sheet over it as they are.
        val asked = server.sent("/downloads").size
        fun scrollTo(row: SemanticsMatcher) { compose.onNode(hasScrollToNodeAction()).performScrollToNode(row) }
        scrollTo(hasContentDescription("Source URL") and hasSetTextAction())
        field("Source URL").performTextReplacement("https://youtu.be/half-")
        androidx.test.espresso.Espresso.closeSoftKeyboard()
        scrollTo(named("Choose source for Pop Off Pop Off"))
        tap(named("Choose source for Pop Off Pop Off"))
        waitFor(sheet)
        turn(ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE)
        waitFor(sheet, 20)
        capture("imports-turned-sheet")
        compose.onNodeWithContentDescription("Close").performClick()
        until("the sheet closes") { !shown(sheet) }
        scrollTo(hasContentDescription("Source URL") and hasSetTextAction())
        field("Source URL").assertTextContains("https://youtu.be/half-")
        capture("imports-turned")
        scrollTo(named("Retry Pop Off Pop Off"))
        turn(ActivityInfo.SCREEN_ORIENTATION_PORTRAIT)
        waitFor(named("Retry Pop Off Pop Off"), 20); assertTrue(shown(named("Choose source for Pop Off Pop Off")))
        assertEquals("The list is not asked for again", asked, server.sent("/downloads").size)

        server.broken = emptySet()
        val sent = server.adds().size
        tap(named("Retry Pop Off Pop Off"))
        until("the same add is sent again") { server.adds().size == sent + 1 }
        assertEquals(picked, server.adds().last().body!!.getString("url")); assertEquals(WHY_EDITION, server.adds().last().body!!.getString("editionMbid"))
        server.finishImports = true
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"), 20)
        waitFor(hasContentDescription("In Library: SWEET SOUR"), 20)
        capture("imports-after-retry")

        // It comes back after Android has closed the app, and once it is closed a turn does not bring it back.
        onceSaved({ app.graph.imports.retire() }) { compose.activityRule.scenario.recreate() }
        waitFor(named("Close Imports"), 20)
        waitFor(hasText("SWEET SOUR"), 20)
        tap(named("Close Imports"))
        val library = hasContentDescription("Library search query") and hasSetTextAction()
        waitFor(library, 20) // Where it was opened.
        turn(ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE); turn(ActivityInfo.SCREEN_ORIENTATION_PORTRAIT)
        waitFor(library, 20)
        assertFalse(shown(named("Close Imports")))
    }

    /** Nothing of the old screen is left but what it saved. [gone] is what else goes with it. */
    private fun onceSaved(gone: () -> Unit, recreate: () -> Unit) {
        val saved = object : Application.ActivityLifecycleCallbacks {
            override fun onActivityCreated(activity: Activity, state: Bundle?) = Unit
            override fun onActivityStarted(activity: Activity) = Unit
            override fun onActivityResumed(activity: Activity) = Unit
            override fun onActivityPaused(activity: Activity) = Unit
            override fun onActivityStopped(activity: Activity) = Unit
            override fun onActivityDestroyed(activity: Activity) = Unit
            override fun onActivitySaveInstanceState(activity: Activity, state: Bundle) = Unit
            override fun onActivityPostSaveInstanceState(activity: Activity, state: Bundle) { (activity as MainActivity).viewModelStore.clear(); gone() }
        }
        app.registerActivityLifecycleCallbacks(saved)
        try { recreate() } finally { app.unregisterActivityLifecycleCallbacks(saved) }
    }
    /**
     * As after Android has killed the process: a new graph from what is on disk, a new playback service, and a new screen from
     * what the old one saved. [meanwhile] happens with nothing of the app alive.
     */
    private fun restart(meanwhile: () -> Unit) {
        val old = app.graph
        val pool = Executors.newSingleThreadExecutor()
        val next = try { pool.submit<AppGraph> { AppGraph(app, old.endpoint, app.fixtureClient, object : SessionStore {
            private var kept: SecretTokens? = SecretTokens("synthetic-fixture-access", "synthetic-fixture-refresh", "fixture-account")
            override fun load(endpoint: ApiEndpoint) = kept
            override fun save(endpoint: ApiEndpoint, tokens: SecretTokens) { kept = tokens }
            override fun clear() { kept = null }
        }, app.fixtureClient) }.get(15, TimeUnit.SECONDS) } finally { pool.shutdown() }
        val scenario = compose.activityRule.scenario
        val service = android.content.Intent(app, SoundQLibraryService::class.java)
        compose.runOnIdle { old.controller.close(); app.stopService(service) }
        @Suppress("DEPRECATION") fun running() = (app.getSystemService(android.content.Context.ACTIVITY_SERVICE) as android.app.ActivityManager)
            .getRunningServices(20).any { it.service.className == SoundQLibraryService::class.java.name }
        // A dead process has no audio output either. The old player closes its own a moment after the service has gone, and a
        // process can have only one, so a new service that comes before that stays silent.
        fun sounding() = Thread.getAllStackTraces().keys.any { it.name == "SoundQ-native-control" && it.isAlive }
        val end = android.os.SystemClock.uptimeMillis() + 15_000
        while (running() || sounding()) { check(android.os.SystemClock.uptimeMillis() < end) { "The old player is still there" }; Thread.sleep(50) }
        // The screen is saved first. Everything else of the old app goes after that.
        onceSaved({ old.close(); meanwhile(); app.graph = next; next.start() }) { scenario.recreate() }
        until("signed in again", 20_000) { next.session.capture() != null }
    }

    /** A pick on another device finishes while this app is dead. What was queued goes on with the copy the Library has now. */
    @Test fun aCopyReplacedWhileTheAppWasDeadStillPlaysFromTheSavedQueue() {
        fun url(index: Int) = server.uploads().getJSONObject(index).getString("url")
        fun recording(title: String) = server.rows("kiiikiii").let { rows -> (0 until rows.length()).map(rows::getJSONObject).first { it.optString("title") == title }.getString("mbid") }
        // Both other songs have a finished download as well, and the one of Hey Hi that came first is still in the Library.
        val before = server.savedElsewhere(recording("Hey Hi"), url(3))
        val old = server.savedElsewhere(POP_OFF, url(0))
        val last = server.savedElsewhere(recording("SWEET SOUR"), url(4))
        server.fill(120)
        libraryReads = 40 // Android's media browser takes seven small pages to walk through this many.
        openWhyKiiiKiii()
        var vm = model
        fun queue() = vm.playback.value.queue.map { it.trackId }
        // Songs another journey put in the queue by hand stay in it when an album starts.
        compose.runOnIdle { vm.controller.clear() }
        until("the queue is empty") { queue().isEmpty() }
        tap(hasText("Play 3 songs") and hasClickAction())
        until("three songs are queued", 20_000) { queue() == listOf(before, old, last) && vm.playback.value.isPlaying }
        compose.runOnIdle { vm.controller.toggle() }
        until("it is paused") { !vm.playback.value.isPlaying }
        fun saved() = app.graph.directory.listFiles().orEmpty().filter { it.name.startsWith("queue-") }.flatMap { it.walk() }.filter { it.isFile }.joinToString { it.readText() }
        until("the queue is on disk") { listOf("Hey Hi", "Pop Off Pop Off", "SWEET SOUR").all { it in saved() } }
        Thread.sleep(1_000) // The pause is saved a moment later.

        var new = 0L
        var libraryBefore = 0; var urlsBefore = 0
        // Tracks asked about one by one. Android's own media browser walks through the Library too, whenever it likes.
        fun lookedUp() = server.sent("/library").drop(libraryBefore).mapNotNull { it.query["track_id"]?.toLong() }
        restart {
            new = server.savedElsewhere(POP_OFF, url(2)); assertNotEquals(old, new)
            server.keepBoth(recording("Hey Hi"), url(5))
            libraryBefore = server.sent("/library").size; urlsBefore = server.sent("/playback/urls").size
        }
        vm = model
        until("the middle song is the new copy, in its own place", 20_000) { queue() == listOf(before, new, last) }
        val state = vm.playback.value
        assertEquals("The song that was paused is still the one", "Hey Hi", state.title); assertFalse(state.isPlaying)
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"), 20)
        assertFalse("It was not removed", shown(popOffAdd))
        assertFalse("Nobody here asked for it", shown(hasText("Replaced", substring = true)) || shown(hasText("Added", substring = true)))
        assertTrue(app.graph.musicAdds.state.value.isEmpty())
        Thread.sleep(1_500)
        // Each is asked about once, or not at all when something else has shown the whole Library already.
        assertTrue("${lookedUp()}", lookedUp().let { it.distinct() == it && (it - listOf(before, old, new)).isEmpty() })
        assertTrue("No other read of the Library is ours", server.sent("/library").drop(libraryBefore).none { "has_metadata_override" in it.query.getValue("fields") && "track_id" !in it.query })
        capture("queue-after-restart")
        compose.runOnIdle { vm.controller.next() }
        until("the middle song is next") { vm.playback.value.title == "Pop Off Pop Off" }
        compose.runOnIdle { if (!vm.playback.value.playRequested) vm.controller.toggle() }
        until("the new copy plays", 20_000) { vm.playback.value.let { it.isPlaying && it.title == "Pop Off Pop Off" } }
        val asked = server.sent("/playback/urls").drop(urlsBefore).map { it.body!!.getJSONArray("trackIds").getLong(0) }
        assertTrue("$asked", new in asked && old !in asked)
        compose.runOnIdle { vm.controller.toggle() }
        until("it is paused") { !vm.playback.value.isPlaying }
        Thread.sleep(1_000)

        // The queue was saved with the new copy, so the next start has nothing to find out.
        restart { libraryBefore = server.sent("/library").size }
        vm = model
        until("the queue is back", 20_000) { queue() == listOf(before, new, last) }
        waitFor(hasContentDescription("In Library: Pop Off Pop Off"), 20)
        Thread.sleep(1_500)
        // Only the song the account has twice is still a question.
        assertTrue("${lookedUp()}", lookedUp() in listOf(emptyList(), listOf(before)))
    }

    private val wordsField get() = hasContentDescription("Search uploads or paste a link") and hasSetTextAction()
    private val sixthTrack get() = hasContentDescription("Track 6, Blue Hour", substring = true) and hasClickAction()
    private fun pages() = server.sent.count { it.path.startsWith("/discover/") }
    private fun turn(way: Int) {
        compose.activityRule.scenario.onActivity { it.requestedOrientation = way }
        val wanted = if (way == ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE) Configuration.ORIENTATION_LANDSCAPE else Configuration.ORIENTATION_PORTRAIT
        until("the phone is turned") { runCatching { compose.activity.resources.configuration.orientation == wanted }.getOrDefault(false) }
        compose.waitForIdle()
        // Android's own turning animation is over when nothing has changed for a moment.
        InstrumentationRegistry.getInstrumentation().uiAutomation.waitForIdle(500, 10_000)
    }
    /** Search, one artist's songs some way down, and an album opened from there, with its sheet open and words typed in it. */
    private fun goDeep(): Pair<String, String> {
        search("KiiiKiii")
        waitFor(named("KiiiKiii, Artist, South Korean girl group"))
        val lastResult = names("discover-list").last { it.endsWith("2026") || it.contains("KiiiKiii, ") }
        tap(named("KiiiKiii, Artist, South Korean girl group"))
        waitFor(named("WhyKiiiKiii, EP, 2026"))
        find("music-artist", hasText("View all songs") and hasClickAction()).performClick()
        val far = "Pop Off Pop Off"
        find("music-shelf", named("More for Pop Off Pop Off, KiiiKiii")).performClick()
        tapText("Open album")
        waitFor(popOffTrack)
        chooseAgain()
        compose.onNode(wordsField).performTextReplacement("pop off live stage")
        until("the typed words are searched") { server.uploadReads().lastOrNull()?.query?.get("q") == "pop off live stage" }
        waitFor(upload(server.uploads().getJSONObject(0)))
        return lastResult to far
    }
    private fun sheetStands() {
        waitFor(sheet, 20)
        compose.onNode(wordsField).assertTextContains("pop off live stage")
        waitFor(upload(server.uploads().getJSONObject(0)))
    }
    private fun backOut(far: String) {
        compose.onNodeWithContentDescription("Close").performClick()
        until("the sheet closes") { !shown(sheet) }
        waitFor(popOffTrack)
        compose.onNodeWithContentDescription("Back").performClick()
        // Further down this artist's songs, where the album was opened.
        waitFor(hasTestTag("music-shelf"))
        waitFor(hasContentDescription("$far, ", substring = true) and hasClickAction() and hasAnyAncestor(hasTestTag("music-shelf")))
    }

    /** Turning the phone, another tab and Imports are not a reason to lose the page, the place on it or what was typed. */
    @Test fun aTurnedPhoneAndOtherTabsKeepEverythingWhereItWas() {
        val (_, far) = goDeep()
        val read = pages(); val searched = server.uploadReads().size
        turn(ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE)
        sheetStands()
        capture("turned-sheet")
        compose.onNodeWithTag("choose-source").performTouchInput { swipeUp() }
        compose.waitForIdle()
        capture("turned-sheet-down")
        fun whole() = server.uploads().let { all -> (0 until all.length()).filter { i -> compose.onAllNodes(upload(all.getJSONObject(i))).fetchSemanticsNodes().any { it.boundsInRoot.height >= it.size.height } } }
        val turned = whole()
        assertTrue("A phone on its side has room for uploads: $turned", turned.size >= 3)
        turn(ActivityInfo.SCREEN_ORIENTATION_PORTRAIT)
        waitFor(sheet, 20)
        until("the same uploads are there: $turned") { whole().contains(turned.first()) }
        compose.onNodeWithTag("choose-source").performScrollToIndex(0)
        sheetStands()
        assertEquals("Nothing is asked for again", read to searched, pages() to server.uploadReads().size)

        // Turned while the server has the pick and has not answered. The sheet says nothing until it does.
        val path = "/catalog/recordings/$POP_OFF/add"
        val answer = CountDownLatch(1).also { server.held[path] = it }
        server.finishImports = false
        tap(upload(server.uploads().getJSONObject(0)))
        compose.onNodeWithContentDescription("Use this source, adds to Library").performClick()
        until("the pick is sent") { server.adds().size == 1 }
        turn(ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE)
        sheetStands()
        assertFalse(shown(hasContentDescription("Use this source, adds to Library") and isEnabled()))
        turn(ActivityInfo.SCREEN_ORIENTATION_PORTRAIT)
        sheetStands()
        server.held.remove(path); answer.countDown()
        until("the answer closes the sheet") { !shown(sheet) }
        assertEquals("It is asked once", 1, server.adds().size)
        waitFor(hasContentDescription("Adding to Library: Pop Off Pop Off", substring = true))

        compose.onNodeWithTag("music-release").performScrollToNode(sixthTrack)
        turn(ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE)
        waitFor(hasText("WhyKiiiKiii") and isHeading() or sixthTrack)
        compose.onNodeWithTag("music-release").performScrollToNode(sixthTrack)
        val low = compose.onNode(sixthTrack).getUnclippedBoundsInRoot()
        for (elsewhere in listOf("Library", "Home")) {
            tab(elsewhere); tab("Discover")
            waitFor(sixthTrack)
            assertEquals("The same place on the same page", low, compose.onNode(sixthTrack).getUnclippedBoundsInRoot())
        }
        capture("turned-album")
        turn(ActivityInfo.SCREEN_ORIENTATION_PORTRAIT)
        waitFor(sixthTrack)
        assertEquals(read, pages())

        // Back goes where it always did, to the same rows at the same place.
        compose.onNodeWithContentDescription("Back").performClick()
        waitFor(hasContentDescription("$far, ", substring = true) and hasClickAction() and hasAnyAncestor(hasTestTag("music-shelf")))
        compose.onNodeWithContentDescription("Back").performClick()
        waitFor(hasContentDescription("Search KiiiKiii’s music") and hasSetTextAction())
        compose.onNodeWithContentDescription("Back").performClick()
        waitFor(hasContentDescription("Search music") and hasSetTextAction())
        field("Search music").assertTextContains("KiiiKiii")
        tapText("Songs")
        until("the tab is open") { shown(hasText("Songs") and isSelectable() and isSelected()) }
        tab("Library"); tab("Discover")
        compose.onNode(hasText("Songs") and isSelectable()).assertIsSelected()
        field("Search music").assertTextContains("KiiiKiii")

        // Another account starts at the beginning.
        tapText("All")
        tap(named("KiiiKiii, Artist, South Korean girl group"))
        waitFor(hasContentDescription("Search KiiiKiii’s music") and hasSetTextAction())
        val vm = model
        compose.runOnIdle { vm.logout() }
        until("signed out") { app.graph.session.capture() == null }
        tab("Library")
        server.account = "another-fixture-account"
        compose.signInThroughSettings("discover-other@example.test", "fixture-only-password") { app.graph.session.capture() != null }
        tab("Discover")
        waitFor(hasContentDescription("Search music") and hasSetTextAction())
        // Nor does the player bar go on with the first account's song.
        val left = compose.onAllNodes(hasText("KiiiKiii")).fetchSemanticsNodes().map { it.config.getOrNull(SemanticsProperties.ContentDescription) }
        assertTrue("Nothing of the first account: $left", left.isEmpty())
    }

    /** Android closes an app it needs the memory of. Only what it saved comes back: no view model, no pages and no results. */
    @Test fun anAppTheSystemClosedComesBackToTheSamePlace() {
        val (_, far) = goDeep()
        val read = pages()
        onceSaved({ app.graph.discovery.retire(); app.graph.musicAdds.retire() }) { compose.activityRule.scenario.recreate() }
        sheetStands()
        capture("restored-sheet")
        until("the album is read again") { server.sent.drop(0).count { it.path == "/discover/releases/$WHY_KIIIKIII" } == 2 }
        backOut(far)
        capture("restored-shelf")
        compose.onNodeWithContentDescription("Back").performClick()
        waitFor(hasContentDescription("Search KiiiKiii’s music") and hasSetTextAction())
        compose.onNodeWithContentDescription("Back").performClick()
        waitFor(named("KiiiKiii, Artist, South Korean girl group"))
        field("Search music").assertTextContains("KiiiKiii")
        assertTrue(pages() > read)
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
