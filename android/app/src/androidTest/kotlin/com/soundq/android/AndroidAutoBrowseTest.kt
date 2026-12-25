package com.soundq.android

import android.content.ComponentName
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.media.MediaMetadata
import android.media.browse.MediaBrowser
import android.media.session.MediaController
import android.media.session.PlaybackState
import androidx.media3.session.legacy.MediaBrowserCompat
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.playback.SoundQLibraryService
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/** Android Auto is a platform MediaBrowser client: it subscribes without paging options,
 * which Media3 forwards as page 0 of Int.MAX_VALUE rows. A Media3 MediaBrowser cannot reproduce that. */
class AndroidAutoBrowseTest {
    private val instrumentation=InstrumentationRegistry.getInstrumentation()
    private val context get()=instrumentation.targetContext
    private val graph get()=(context.applicationContext as SoundQApplication).graph

    private fun connect():MediaBrowser {
        val connected=CountDownLatch(1);val failed=AtomicReference(false)
        lateinit var browser:MediaBrowser
        instrumentation.runOnMainSync {
            browser=MediaBrowser(context,ComponentName(context,SoundQLibraryService::class.java),object:MediaBrowser.ConnectionCallback() {
                override fun onConnected() {connected.countDown()}
                override fun onConnectionFailed() {failed.set(true);connected.countDown()}
            },null)
            browser.connect()
        }
        assertTrue("Car client connection timed out",connected.await(10,TimeUnit.SECONDS))
        assertFalse("Car client was refused",failed.get())
        return browser
    }
    private fun children(browser:MediaBrowser,parent:String):List<MediaBrowser.MediaItem> {
        val done=CountDownLatch(1);val rows=AtomicReference<List<MediaBrowser.MediaItem>?>()
        val callback=object:MediaBrowser.SubscriptionCallback() {
            override fun onChildrenLoaded(parentId:String,children:MutableList<MediaBrowser.MediaItem>) {rows.set(children.toList());done.countDown()}
            override fun onError(parentId:String) {done.countDown()}
        }
        instrumentation.runOnMainSync {browser.subscribe(parent,callback)}
        assertTrue("No reply for $parent",done.await(10,TimeUnit.SECONDS))
        instrumentation.runOnMainSync {browser.unsubscribe(parent,callback)}
        return requireNotNull(rows.get()) {"Car client got an error for $parent"}
    }

    @Test fun carClientLoadsTheRootMenuAndLibraryWithoutPaging() {
        assertTrue(graph.api.authenticate("synthetic@example.test","test-only-password"))
        val browser=connect()
        try {
            val tabs=children(browser,browser.root)
            assertTrue("Car shows at most four tabs",tabs.size in 1..4)
            assertTrue(tabs.all {it.isBrowsable && !it.isPlayable})
            val library=children(browser,SoundQLibraryService.LIBRARY).filter {it.isPlayable}
            assertEquals(listOf("Fixture 1","Fixture 2","Fixture 3"),library.map {it.description.title.toString()})
        } finally {instrumentation.runOnMainSync {browser.disconnect()};graph.session.retire()}
    }

    private fun titles(rows:List<MediaBrowser.MediaItem>)=rows.map {it.description.title.toString()}
    private fun await(message:String,actual:()->Any?={null},condition:()->Boolean) {
        val until=System.nanoTime()+TimeUnit.SECONDS.toNanos(20)
        while(System.nanoTime()<until) {if(condition())return;Thread.sleep(50)}
        fail("$message; last saw ${actual()}")
    }

    @Test fun tappingAPlaylistSongPlaysItAndNextFollowsThatPlaylist() {
        val cover=Bitmap.createBitmap(800,400,Bitmap.Config.ARGB_8888).apply {eraseColor(Color.RED)}
        ProductTransportFixture.playlistCover=ByteArrayOutputStream().also {cover.compress(Bitmap.CompressFormat.PNG,100,it)}.toByteArray()
        assertTrue(graph.api.authenticate("synthetic@example.test","test-only-password"))
        val browser=connect()
        try {
            assertEquals(listOf("Recent","Playlists","Library","Downloads"),titles(children(browser,browser.root)))
            val lists=children(browser,"soundq:playlists")
            assertEquals(listOf("Liked songs","Road trip"),titles(lists))
            assertEquals("3 songs",lists[1].description.subtitle.toString())

            val art=requireNotNull(lists[1].description.iconUri)
            assertEquals("content",art.scheme)
            val pixels=context.contentResolver.openInputStream(art)!!.use {BitmapFactory.decodeStream(it)}
            assertEquals(320 to 160,pixels.width to pixels.height)
            assertTrue("Cover pixels",Color.red(pixels.getPixel(160,80))>200 && Color.blue(pixels.getPixel(160,80))<60)

            val songs=children(browser,requireNotNull(lists[1].mediaId))
            assertEquals(listOf("Fixture 2","Fixture 3","Fixture 1"),titles(songs))
            for(song in songs) {
                val songArt=requireNotNull(song.description.iconUri) {"No cover for ${song.description.title}"}
                assertEquals("content",songArt.scheme)
                assertNotNull(context.contentResolver.openInputStream(songArt)!!.use {BitmapFactory.decodeStream(it)})
            }
            val car=MediaController(context,browser.sessionToken)
            fun title()=car.metadata?.getString(MediaMetadata.METADATA_KEY_TITLE)
            car.transportControls.playFromMediaId(songs[1].mediaId,null)
            await("Tapped song did not play") {title()=="Fixture 3" && car.playbackState?.state==PlaybackState.STATE_PLAYING}
            car.transportControls.skipToNext()
            // The Library ends at Fixture 3, so only the playlist's own order can lead here.
            await("Next left the playlist") {title()=="Fixture 1" && car.playbackState?.state==PlaybackState.STATE_PLAYING}
            car.transportControls.pause()

            graph.session.revoke()
            assertThrows(java.io.FileNotFoundException::class.java) {context.contentResolver.openInputStream(art)!!.close()}
        } finally {ProductTransportFixture.playlistCover=null;instrumentation.runOnMainSync {browser.disconnect()};graph.session.retire()}
    }

    @Test fun thePlayingSongKeepsItsCover() {
        val cover=Bitmap.createBitmap(400,400,Bitmap.Config.ARGB_8888).apply {eraseColor(Color.RED)}
        ProductTransportFixture.playlistCover=ByteArrayOutputStream().also {cover.compress(Bitmap.CompressFormat.PNG,100,it)}.toByteArray()
        assertTrue(graph.api.authenticate("synthetic@example.test","test-only-password"))
        val browser=connect()
        try {
            val car=MediaController(context,browser.sessionToken)
            car.transportControls.playFromMediaId(children(browser,SoundQLibraryService.LIBRARY)[1].mediaId,null)
            await("Song did not play") {car.metadata?.getString(MediaMetadata.METADATA_KEY_TITLE)=="Fixture 2" && car.playbackState?.state==PlaybackState.STATE_PLAYING}
            // Cars prefer the URI over the bitmap and cannot load HTTPS, so both must work.
            for(key in listOf(MediaMetadata.METADATA_KEY_ART_URI,MediaMetadata.METADATA_KEY_ALBUM_ART_URI,MediaMetadata.METADATA_KEY_DISPLAY_ICON_URI)) {
                val uri=android.net.Uri.parse(requireNotNull(car.metadata?.getString(key)) {key})
                assertEquals(key,"content",uri.scheme)
                val pixels=context.contentResolver.openInputStream(uri)!!.use {BitmapFactory.decodeStream(it)}
                assertTrue(key,Color.red(pixels.getPixel(10,10))>200 && Color.blue(pixels.getPixel(10,10))<60)
            }
            await("Session bitmap missing") {car.metadata?.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART)!=null}
        } finally {ProductTransportFixture.playlistCover=null;instrumentation.runOnMainSync {browser.disconnect()};graph.session.retire()}
    }

    @Test fun skipButtonsMoveFifteenSecondsAndShowOnlyInACar() {
        val app=context.applicationContext as FixtureApplication
        // Same song, longer audio: earlier journeys may have cached the short copy.
        ProductTransportFixture.audioDurationMs=120_000;graph.temporaryAudio.clear()
        assertTrue(graph.api.authenticate("synthetic@example.test","test-only-password"))
        val browser=connect()
        try {
            val car=MediaController(context,browser.sessionToken)
            fun labels()=car.playbackState?.customActions.orEmpty().map {it.name.toString()}
            fun press(label:String)=car.transportControls.sendCustomAction(car.playbackState!!.customActions.first {it.name.toString()==label},null)
            fun position()=car.playbackState!!.position
            car.transportControls.playFromMediaId(children(browser,SoundQLibraryService.LIBRARY)[1].mediaId,null)
            await("Song did not play") {car.playbackState?.state==PlaybackState.STATE_PLAYING && "Like" in labels()}
            assertEquals("Phone controls keep their own buttons",listOf("Like"),labels())

            app.carFixture.value=true
            await("No skip buttons in the car",::labels) {labels()==listOf("Back 15 seconds","Forward 15 seconds")}
            assertTrue(car.playbackState!!.customActions.all {it.icon!=0})
            car.transportControls.pause()
            await("Did not pause") {car.playbackState?.state==PlaybackState.STATE_PAUSED}
            car.transportControls.seekTo(40_000)
            await("Seek",{car.playbackState}) {position()==40_000L}
            press("Forward 15 seconds");press("Forward 15 seconds")
            await("Two quick taps forward",{car.playbackState}) {position()==70_000L}
            press("Back 15 seconds")
            await("Back",{car.playbackState}) {position()==55_000L}
            car.transportControls.seekTo(6_000)
            await("Seek",{car.playbackState}) {position()==6_000L}
            press("Back 15 seconds")
            await("Back stops at the start",{car.playbackState}) {position()==0L}
            // Nothing here waits for the output, so each skip must count from the seek before it.
            car.transportControls.seekTo(40_000);press("Forward 15 seconds");car.transportControls.pause();press("Forward 15 seconds")
            await("Skips undid the drag",{car.playbackState}) {position()==70_000L}
            assertEquals("Fixture 2",car.metadata?.getString(MediaMetadata.METADATA_KEY_TITLE))
            assertEquals("A skip must not start playback",PlaybackState.STATE_PAUSED,car.playbackState?.state)

            app.carFixture.value=false
            await("Skip buttons stayed on the phone",::labels) {labels()==listOf("Like")}
        } finally {app.carFixture.value=false;instrumentation.runOnMainSync {browser.disconnect()};graph.session.retire();ProductTransportFixture.audioDurationMs=12_000;graph.temporaryAudio.clear()}
    }

    @Test fun aVoiceRequestPlaysTheMatchAndAFailedOneDoesNotResumeTheOldSong() {
        assertTrue(graph.api.authenticate("synthetic@example.test","test-only-password"))
        val browser=connect()
        try {
            val car=MediaController(context,browser.sessionToken)
            fun title()=car.metadata?.getString(MediaMetadata.METADATA_KEY_TITLE)
            car.transportControls.playFromSearch("Fixture 2",null)
            await("Voice request did not play") {title()=="Fixture 2" && car.playbackState?.state==PlaybackState.STATE_PLAYING}
            car.transportControls.playFromSearch("No such song",null)
            await("Failed request kept playing") {car.playbackState?.state!=PlaybackState.STATE_PLAYING}
            Thread.sleep(1_500)
            assertNotEquals(PlaybackState.STATE_PLAYING,car.playbackState?.state)
        } finally {instrumentation.runOnMainSync {browser.disconnect()};graph.session.retire()}
    }

    /** Media3 announces menu changes only to the support-library browser, which is what cars use. */
    @android.annotation.SuppressLint("RestrictedApi")
    private fun watchMenu(block:(java.util.concurrent.CopyOnWriteArrayList<List<String>>)->Unit) {
        val menus=java.util.concurrent.CopyOnWriteArrayList<List<String>>()
        lateinit var browser:MediaBrowserCompat
        val rows=object:MediaBrowserCompat.SubscriptionCallback() {
            override fun onChildrenLoaded(parentId:String?,children:MutableList<MediaBrowserCompat.MediaItem>?,options:android.os.Bundle?) {
                menus.add(children.orEmpty().map {it.description.title.toString()})
            }
        }
        instrumentation.runOnMainSync {
            browser=MediaBrowserCompat(context,ComponentName(context,SoundQLibraryService::class.java),object:MediaBrowserCompat.ConnectionCallback() {
                override fun onConnected() {browser.subscribe(browser.root,android.os.Bundle.EMPTY,rows)}
            },null)
            browser.connect()
        }
        try {block(menus)} finally {instrumentation.runOnMainSync {browser.disconnect()};graph.session.retire()}
    }

    @android.annotation.SuppressLint("RestrictedApi")
    @Test fun carSearchReturnsMatches() {
        assertTrue(graph.api.authenticate("synthetic@example.test","test-only-password"))
        val done=CountDownLatch(1);val found=AtomicReference<List<String>?>()
        lateinit var browser:MediaBrowserCompat
        instrumentation.runOnMainSync {
            browser=MediaBrowserCompat(context,ComponentName(context,SoundQLibraryService::class.java),object:MediaBrowserCompat.ConnectionCallback() {
                override fun onConnected() {
                    browser.search("Fixture 2",null,object:MediaBrowserCompat.SearchCallback() {
                        override fun onSearchResult(query:String,extras:android.os.Bundle?,items:MutableList<MediaBrowserCompat.MediaItem>) {found.set(items.map {it.description.title.toString()});done.countDown()}
                        override fun onError(query:String,extras:android.os.Bundle?) {done.countDown()}
                    })
                }
            },null)
            browser.connect()
        }
        try {
            assertTrue("No search reply",done.await(10,TimeUnit.SECONDS))
            assertEquals(listOf("Fixture 2"),found.get())
        } finally {instrumentation.runOnMainSync {browser.disconnect()};graph.session.retire()}
    }

    @Test fun shownPlaylistsAndSongsCanBeLookedUpAgain() {
        ProductTransportFixture.playlistCover=ByteArrayOutputStream().also {Bitmap.createBitmap(8,8,Bitmap.Config.ARGB_8888).compress(Bitmap.CompressFormat.PNG,100,it)}.toByteArray()
        assertTrue(graph.api.authenticate("synthetic@example.test","test-only-password"))
        val browser=connect()
        try {
            val list=children(browser,"soundq:playlists")[1];val song=children(browser,list.mediaId!!)[0]
            for(shown in listOf(list,song)) {
                val done=CountDownLatch(1);val found=AtomicReference<MediaBrowser.MediaItem?>()
                instrumentation.runOnMainSync {browser.getItem(shown.mediaId!!,object:MediaBrowser.ItemCallback() {
                    override fun onItemLoaded(item:MediaBrowser.MediaItem?) {found.set(item);done.countDown()}
                    override fun onError(itemId:String) {done.countDown()}
                })}
                assertTrue(done.await(10,TimeUnit.SECONDS))
                assertEquals(shown.description.title.toString(),found.get()?.description?.title?.toString())
            }
        } finally {ProductTransportFixture.playlistCover=null;instrumentation.runOnMainSync {browser.disconnect()};graph.session.retire()}
    }

    @Test fun signingInWhileConnectedRefreshesTheEmptyMenu() {
        graph.session.retire()
        watchMenu {menus->
            await("No signed-out menu") {menus.isNotEmpty()}
            assertEquals(emptyList<String>(),menus.last())
            assertTrue(graph.api.authenticate("synthetic@example.test","test-only-password"))
            await("Menu stayed empty after sign-in") {menus.last().size==4}
        }
    }

    @Test fun aMenuRequestedDuringSignInWaitsInsteadOfAnsweringEmpty() {
        val held=CountDownLatch(1);val entered=CountDownLatch(1)
        (context.applicationContext as FixtureApplication).beforeFixtureSessionSave={entered.countDown();held.await(8,TimeUnit.SECONDS)}
        val signIn=Thread {graph.api.authenticate("synthetic@example.test","test-only-password")}.apply {start()}
        try {
            assertTrue(entered.await(10,TimeUnit.SECONDS))
            watchMenu {menus->
                Thread.sleep(1_500)
                assertEquals("Answered before the session was ready",0,menus.size)
                held.countDown()
                await("No menu after the session was ready") {menus.isNotEmpty()}
                assertEquals(4,menus.first().size)
            }
        } finally {held.countDown();signIn.join(10_000);(context.applicationContext as FixtureApplication).beforeFixtureSessionSave=null}
    }
}
