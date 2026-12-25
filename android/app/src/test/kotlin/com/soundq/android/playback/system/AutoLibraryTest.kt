package com.soundq.android.playback.system

import com.soundq.android.data.*
import com.soundq.android.data.playlists.*
import com.soundq.android.playback.QueuePolicy
import org.junit.Assert.*
import org.junit.Test

class AutoLibraryTest {
    private class Store:SessionStore {var tokens:SecretTokens?=SecretTokens("a","r","A");override fun load(endpoint:ApiEndpoint)=tokens;override fun save(endpoint:ApiEndpoint,tokens:SecretTokens){this.tokens=tokens};override fun clear(){tokens=null}}
    private fun signedIn()=AccountSession(ApiEndpoint.parse("https://fixture.invalid/api/v1"),Store()).also {it.accept(it.beginIntent(),SecretTokens("a","r","A"))}
    private fun tracks(ids:LongRange)=ids.map {Track(TrackId(it),"Track $it")}
    private fun auto(session:AccountSession,library:List<Track> = emptyList(),songs:()->List<Track> = {emptyList()},downloads:List<Track> = emptyList())=AutoLibrary(session,
        {_,query,offset->val rows=library.filter {!query.liked||it.liked==true};LibraryPage(rows.drop(offset).take(100),rows.size,100,offset)},
        {emptyList()},
        {_,offset->PlaylistPage((1L..25L).drop(offset).take(20).map {PlaylistSummary(PlaylistId(it),PlaylistDraft("List $it"),it.toInt(),0)},25,20,offset)},
        {_,_->songs()},{downloads})

    @Test fun songIdsRoundTripAndForeignIdsAreRefused() {
        for(list in listOf(AutoLibrary.RECENT,AutoLibrary.LIKED,AutoLibrary.LIBRARY,AutoLibrary.DOWNLOADS,"soundq:playlist:12"))
            assertEquals(list to TrackId(34),AutoLibrary.parseSong(AutoLibrary.songId(list,TrackId(34))))
        for(id in listOf("library:34","34","soundq:playlists|34","soundq:playlist:0|34","soundq:playlist:x|34","soundq:playlist:-1|34",
            "soundq:library|0","soundq:library|-1","soundq:library|","soundq:library|99999999999999999999","https://evil.invalid|1"))assertNull(id,AutoLibrary.parseSong(id))
    }
    @Test fun libraryAndLikedListsAreBoundedAndPlaylistsPageToTheEnd() {
        val session=signedIn();val scope=session.capture()!!
        val auto=auto(session,library=(1L..950L).map {Track(TrackId(it),"Track $it",liked=it%10==0L)})
        assertEquals((1L..200L).toList(),auto.songs(scope,AutoLibrary.LIBRARY).map {it.id.value})
        assertEquals((10L..950L step 10).toList(),auto.songs(scope,AutoLibrary.LIKED).map {it.id.value})
        val lists=auto.playlists(scope)
        assertEquals(AutoLibrary.LIKED,lists.first().id);assertEquals(26,lists.size)
        assertEquals("1 song",lists[1].subtitle);assertEquals("25 songs",lists.last().subtitle)
    }
    @Test fun aTapQueuesTheListTheDriverSawEvenIfThePlaylistChangedSince() {
        val session=signedIn();val scope=session.capture()!!
        var songs=tracks(1L..5L);var reads=0
        val auto=auto(session,songs={reads++;songs})
        auto.songs(scope,"soundq:playlist:7");songs=tracks(9L..12L)
        val seen=auto.queue(scope,"soundq:playlist:7|4")
        assertEquals((1L..5L).toList(),seen.tracks.map {it.id.value});assertEquals(3,seen.start);assertEquals(1,reads)
        // A restarted service has no remembered rows and an unknown song needs a fresh read.
        assertEquals(1,auto.queue(scope,"soundq:playlist:7|10").start);assertEquals(2,reads)
        assertThrows(SafeFailure::class.java) {auto.queue(scope,"soundq:playlist:7|77")}
    }
    @Test fun aLongPlaylistKeepsTheTappedSongInsideTheQueueLimit() {
        val session=signedIn();val scope=session.capture()!!
        val auto=auto(session,songs={tracks(1L..1200L)})
        for(id in listOf(1L,51L,700L,1200L)) {
            val queue=auto.queue(scope,"soundq:playlist:7|$id")
            assertEquals(QueuePolicy.MAX_CONTEXT_TRACKS,queue.tracks.size);assertEquals(id,queue.tracks[queue.start].id.value)
        }
    }
    @Test fun aReplacedAccountNeverReceivesOrKeepsTheOldRows() {
        val session=signedIn();val old=session.capture()!!
        var replace=false
        val auto=auto(session,songs={if(replace)session.accept(session.beginIntent(),SecretTokens("b","br","B"));tracks(1L..3L)})
        auto.songs(old,"soundq:playlist:7");replace=true
        assertThrows(SafeFailure::class.java) {auto.songs(old,"soundq:playlist:7")}
        replace=false
        assertThrows(SafeFailure::class.java) {auto.queue(old,"soundq:playlist:7|1")}
        val next=session.capture()!!;val before=auto.queue(next,"soundq:playlist:7|1")
        assertEquals(0,before.start);assertFalse(before.localOnly)
    }
    @Test fun onlyShownRowsCanBeLookedUpAndNotAcrossAccounts() {
        val session=signedIn();val scope=session.capture()!!;val auto=auto(session,songs={tracks(1L..3L)})
        assertNull(auto.folder(scope,"soundq:playlist:7"));assertNull(auto.song(scope,"soundq:playlist:7|2"))
        auto.playlists(scope);auto.songs(scope,"soundq:playlist:7")
        assertEquals("List 7",auto.folder(scope,"soundq:playlist:7")!!.title);assertEquals("Library",auto.folder(scope,AutoLibrary.LIBRARY)!!.title)
        val row=auto.song(scope,"soundq:playlist:7|2")!!
        assertEquals("Track 2",row.track.title);assertFalse(row.localOnly);assertNull(auto.song(scope,"soundq:playlist:7|9"))
        session.accept(session.beginIntent(),SecretTokens("b","br","B"));val next=session.capture()!!
        assertNull(auto.folder(next,"soundq:playlist:7"));assertNull(auto.song(next,"soundq:playlist:7|2"))
    }
    @Test fun pagesPastTheCarLibraryUseTheFullCatalog() {
        assertTrue(AutoLibrary.holdsPage(AutoLibrary.LIBRARY,1,100));assertFalse(AutoLibrary.holdsPage(AutoLibrary.LIBRARY,2,100))
        assertFalse(AutoLibrary.holdsPage(AutoLibrary.LIBRARY,3,60));assertTrue(AutoLibrary.holdsPage(AutoLibrary.DOWNLOADS,9,100))
    }
    @Test fun withoutAServerSessionOnlyDownloadsAreOffered() {
        val session=AccountSession(ApiEndpoint.parse("https://fixture.invalid/api/v1"),Store());assertTrue(session.useDeviceDownloads())
        val scope=session.capture()!!;val auto=auto(session,downloads=tracks(7L..8L))
        assertEquals(listOf("Downloads"),auto.tabs(scope).map {it.title})
        val queue=auto.queue(scope,"soundq:device|8")
        assertTrue(queue.localOnly);assertEquals(1,queue.start)
        assertThrows(SafeFailure::class.java) {auto.songs(scope,AutoLibrary.LIBRARY)}
        assertThrows(SafeFailure::class.java) {auto.playlists(scope)}
    }
}
