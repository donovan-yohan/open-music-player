package com.soundq.android.product.artwork

import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import com.soundq.android.data.*
import com.soundq.android.data.discovery.CaaArtworkRead
import com.soundq.android.playback.PreviewHandoffApplication
import com.soundq.android.playback.ScopedArtworkLoader
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.RecordedRequest
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okio.Buffer
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.ByteArrayOutputStream
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

private const val EDITION = "2025d2a5-4cc6-4f17-aedf-39a8823cb398"
private const val GROUP = "6555cfde-b3c4-45f9-9c9c-3e7dffe3eff6"
private const val EDITION_COVER = "https://coverartarchive.org/release/$EDITION/front-250"
private const val GROUP_COVER = "https://coverartarchive.org/release-group/$GROUP/front-250"
private const val STORED = "https://archive.org/download/mbid-$EDITION/thumb250.jpg"

/** A song saved from Discover has its cover at the Cover Art Archive, which always answers with a redirect. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = PreviewHandoffApplication::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ArchiveCoverTest {
    private val archive = CaaTlsFixture()
    private val production = CaaArtworkRead.open
    private val asked = CopyOnWriteArrayList<String>()
    private val headers = CopyOnWriteArrayList<String>()
    @Volatile private var reply: (String) -> MockResponse = ::normally
    private val app get() = RuntimeEnvironment.getApplication() as PreviewHandoffApplication
    private val session = AccountSession(ApiEndpoint.parse("https://fixture.test/api/v1"), MemoryStore())
    /** What a careless client would carry along. None of it may reach an image host. */
    private val careless: OkHttpClient = archive.client.newBuilder()
        .addInterceptor { it.proceed(it.request().newBuilder().header("Authorization", "Bearer must-not-leak").header("Cookie", "secret=1").header("Referer", "https://fixture.test/").build()) }
        .cookieJar(object : CookieJar {
            override fun loadForRequest(url: HttpUrl) = listOf(Cookie.Builder().name("secret").value("1").domain(url.host).build())
            override fun saveFromResponse(url: HttpUrl, cookies: List<Cookie>) = Unit
        }).followRedirects(true).followSslRedirects(true).build()

    private val png = Bitmap.createBitmap(250, 250, Bitmap.Config.ARGB_8888).run {
        eraseColor(Color.MAGENTA); ByteArrayOutputStream().also { compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
    }
    private fun image() = MockResponse.Builder().addHeader("Content-Type", "image/png").body(Buffer().write(png)).build()
    private fun to(location: String) = MockResponse.Builder().code(307).addHeader("Location", location).addHeader("Set-Cookie", "session=1").build()
    private fun normally(url: String) = when {
        url.startsWith("https://coverartarchive.org/") -> to(STORED)
        url == STORED -> MockResponse.Builder().code(302).addHeader("Location", "https://dn711103.ca.archive.org/0/items/thumb250.jpg").build()
        else -> image()
    }

    @Before fun start() {
        session.accept(session.beginIntent(), SecretTokens("a", "r", "A"))
        CaaArtworkRead.open = { CaaArtworkRead(it.newBuilder().sslSocketFactory(archive.client.sslSocketFactory, checkNotNull(archive.client.x509TrustManager))
            .socketFactory(archive.client.socketFactory).dns(archive.client.dns).build(), addressAllowed = { address -> address.isLoopbackAddress }) }
        archive.server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                // Not the Host header: HTTP/2 has none, and CI negotiates it where a Mac does not.
                val url = request.url.toString()
                asked += url
                for (name in listOf("Authorization", "Proxy-Authorization", "Cookie", "Referer")) request.headers[name]?.let { headers += "$name: $it" }
                return reply(url)
            }
        }
    }
    @After fun stop() {
        CaaArtworkRead.open = production
        archive.close(); app.graph.close(); app.fixture.close(); app.hardware.closeWorkers()
    }

    private fun track(cover: String) = Track(TrackId(71), "Pop Off Pop Off", "KiiiKiii", artwork = cover)
    private fun settled(loader: LibraryArtwork) { repeat(800) { if (loader.pendingWorkCount() == 0) return; Thread.sleep(10) }; fail("The cover never settled") }
    /** One mounted row, or the player. Null is the note tile. */
    private fun LibraryArtwork.show(cover: String, player: Boolean = false, current: () -> Boolean = { true }): Bitmap? {
        val scope = session.capture()
        return (if (player) openPlayer(scope, track(cover), current) else open(scope, track(cover), current)).use { it.start(); settled(this); it.bitmap() }
    }

    @Test fun aCoverBehindTheArchivesRedirectsIsDrawnInRowsAndInThePlayer() = LibraryArtwork(session, careless).use { loader ->
        for (cover in listOf(EDITION_COVER, GROUP_COVER)) for (player in listOf(false, true)) {
            asked.clear()
            val pixels = loader.show(cover, player)
            assertNotNull("$cover player=$player asked=$asked", pixels)
            val side = if (player) 250 else 125
            assertEquals(side, pixels!!.width); assertEquals(Color.MAGENTA, pixels.getPixel(side / 2, side / 2))
            assertEquals(listOf(cover, STORED, "https://dn711103.ca.archive.org/0/items/thumb250.jpg"), asked.toList())
            // The next row with this cover uses what is already held.
            assertNotNull(loader.show(cover, player)); assertEquals(3, asked.size)
        }
        assertEquals("Nothing that names the listener", emptyList<String>(), headers.toList())
    }

    @Test fun onlyTheArchiveMayRedirectAndOnlyToItself() = LibraryArtwork(session, careless).use { loader ->
        for (elsewhere in listOf("https://images.example.test/cover.jpg", "https://i.ytimg.com/vi/a/hq720.jpg", "http://archive.org/cover.jpg")) {
            asked.clear(); reply = { url -> if (url == EDITION_COVER) to(elsewhere) else image() }
            assertNull(elsewhere, loader.show(EDITION_COVER)); assertEquals(listOf(EDITION_COVER), asked.toList())
        }
        // An ordinary cover is refused even when it points at the archive, and so is any other address on the archive's host.
        for (ordinary in listOf("https://i.ytimg.com/vi/a/hq720.jpg", "https://coverartarchive.org/release/$EDITION/back", "https://archive.org/download/a.jpg")) {
            asked.clear(); reply = { url -> if (url == ordinary) to("https://archive.org/download/b.jpg") else image() }
            assertNull(ordinary, loader.show(ordinary)); assertEquals(listOf(ordinary), asked.toList())
            asked.clear(); reply = { image() }
            assertNotNull("It still loads directly", loader.show(ordinary)); assertEquals(listOf(ordinary), asked.toList())
        }
        assertEquals(emptyList<String>(), headers.toList())
    }

    @Test fun aCoverTheArchiveDoesNotHaveIsATileAndIsAskedForOnce() = LibraryArtwork(session, careless).use { loader ->
        reply = { MockResponse.Builder().code(404).build() }
        repeat(5) { assertNull(loader.show(EDITION_COVER)); assertNull(loader.show(EDITION_COVER, player = true)) }
        assertEquals(listOf(EDITION_COVER), asked.toList())
        // A busy archive has not said that there is no cover, so the next time the row appears may try again.
        asked.clear(); reply = { MockResponse.Builder().code(503).addHeader("Retry-After", "0").build() }
        assertNull(loader.show(GROUP_COVER)); assertEquals(1, asked.size)
        reply = ::normally
        assertNotNull(loader.show(GROUP_COVER))
    }

    @Test fun signingIntoAnotherAccountStopsACoverThatIsStillRedirecting() = LibraryArtwork(session, careless).use { loader ->
        val arrived = CountDownLatch(1); val release = CountDownLatch(1)
        reply = { url -> if (url == STORED) { arrived.countDown(); release.await(5, TimeUnit.SECONDS) }; normally(url) }
        try {
            val row = loader.open(session.capture(), track(EDITION_COVER)) { true }
            row.start(); assertTrue(arrived.await(5, TimeUnit.SECONDS))
            session.accept(session.beginIntent(), SecretTokens("b", "r", "B"))
            assertFalse(row.current()); release.countDown(); settled(loader)
            assertNull(row.bitmap()); assertEquals(listOf(EDITION_COVER, STORED), asked.toList())
            assertEquals(0, loader.resources().cacheEntries)
        } finally { release.countDown() }
    }

    /** The notification and the lock screen ask Media3's loader. A car asks for the same cover by a private name. */
    @Test fun theNotificationAndACarFollowTheSameRedirects() {
        val graph = app.graph; val scope = graph.session.capture()!!
        ScopedArtworkLoader(graph).use { loader ->
            val car = checkNotNull(graph.autoArtwork.uri(scope, EDITION_COVER))
            for (uri in listOf(Uri.parse(EDITION_COVER), car)) assertEquals(250, loader.loadBitmap(uri).get(10, TimeUnit.SECONDS).width)
            asked.clear()
            // The phone's media controls open the playing song's cover again on every change.
            val first = graph.autoArtwork.jpeg(car.lastPathSegment!!)
            assertNotNull(first); repeat(5) { assertSame(first, graph.autoArtwork.jpeg(car.lastPathSegment!!)) }
            assertEquals(3, asked.size)
            reply = { url -> if (url == GROUP_COVER) to("https://images.example.test/cover.jpg") else image() }
            assertNull(graph.autoArtwork.jpeg(graph.autoArtwork.uri(scope, GROUP_COVER)!!.lastPathSegment!!))
            graph.session.accept(graph.session.beginIntent(), SecretTokens("c", "r", "other"))
            assertNull("A cover kept for one account is not another's", graph.autoArtwork.jpeg(car.lastPathSegment!!))
        }
        assertEquals(emptyList<String>(), headers.toList()); assertTrue(asked.none { "example.test" in it })
    }

    @Test fun theNotificationAsksOnceForACoverTheArchiveLacks() {
        ScopedArtworkLoader(app.graph).use { loader ->
            fun load(cover: String) = runCatching { loader.loadBitmap(Uri.parse(cover)).get(10, TimeUnit.SECONDS) }.getOrNull()
            reply = { MockResponse.Builder().code(404).build() }
            repeat(4) { assertNull(load(GROUP_COVER)) }
            assertEquals(listOf(GROUP_COVER), asked.toList())
            asked.clear(); reply = { MockResponse.Builder().code(500).build() }
            repeat(2) { assertNull(load(EDITION_COVER)) }
            assertEquals("A failure may be tried again", 2, asked.size)
            reply = ::normally
            assertNotNull(load(EDITION_COVER))
        }
    }
}
