package com.soundq.android.playback.system

import com.soundq.android.data.*
import com.soundq.android.data.playlists.PlaylistId
import com.soundq.android.data.playlists.PlaylistPage
import com.soundq.android.playback.QueuePolicy

/** A browsable list. [cover] is a source URL and must not leave the process as is. */
internal data class AutoFolder(val id:String,val title:String,val subtitle:String="",val cover:String?=null)
/** The list a tapped song came from, positioned on that song. */
internal data class AutoQueue(val tracks:List<Track>,val start:Int,val localOnly:Boolean)

/** Lists for car clients, which browse without paging and send back only the tapped row's ID.
 * That ID names its list as well as its song, so Next continues through what the driver was looking at.
 * Reads only: the service Player remains the sole queue owner. */
internal class AutoLibrary(
    private val session:AccountSession,
    private val library:(AccountScope,LibraryQuery,Int)->LibraryPage,
    private val recent:(AccountScope)->List<Track>,
    private val playlistPage:(AccountScope,Int)->PlaylistPage,
    private val playlistSongs:(AccountScope,PlaylistId)->List<Track>,
    private val downloads:(AccountScope)->List<Track>,
) {
    companion object {
        const val RECENT="soundq:recent"
        const val PLAYLISTS="soundq:playlists"
        const val LIKED="soundq:liked"
        const val LIBRARY="soundq:library"
        const val DOWNLOADS="soundq:device"
        const val MAX_ROWS=200
        private const val PLAYLIST="soundq:playlist:"
        private const val HELD_LISTS=8
        private const val ROWS_BEFORE_START=50
        private val SONG_LISTS=setOf(RECENT,LIKED,LIBRARY,DOWNLOADS)
        private fun playlistId(id:String):PlaylistId? = id.takeIf {it.startsWith(PLAYLIST)}?.removePrefix(PLAYLIST)
            ?.takeIf {it.firstOrNull() in '1'..'9'}?.toLongOrNull()?.let(::PlaylistId)
        fun isSongList(id:String):Boolean = id in SONG_LISTS || playlistId(id)!=null
        fun isList(id:String):Boolean = id==PLAYLISTS || isSongList(id)
        /** The car's Library stops at [MAX_ROWS]; a client that pages past it needs the full catalog. */
        fun holdsPage(list:String,page:Int,size:Int):Boolean = list!=LIBRARY || (page+1L)*size<=MAX_ROWS
        fun songId(list:String,track:TrackId):String = "$list|${track.value}"
        fun parseSong(id:String):Pair<String,TrackId>? {
            val list=id.substringBeforeLast('|',"").takeIf(::isSongList) ?: return null
            val track=id.substringAfterLast('|').takeIf {it.firstOrNull() in '1'..'9'}?.toLongOrNull() ?: return null
            return list to TrackId(track)
        }
    }
    private class Held(val scope:AccountScope,val tracks:List<Track>)
    private val held=object:LinkedHashMap<String,Held>(HELD_LISTS,0.75f,true) {
        override fun removeEldestEntry(eldest:MutableMap.MutableEntry<String,Held>)=size>HELD_LISTS
    }

    private var folders:Pair<AccountScope,List<AutoFolder>>?=null
    private fun same(scope:AccountScope,owner:AccountScope)=owner.owner===scope.owner && owner.epoch==scope.epoch && session.current(scope)

    /** Cars show at most four tabs. Without a server session only downloaded songs can play. */
    fun tabs(scope:AccountScope):List<AutoFolder> {
        session.checkScope(scope)
        val offline=AutoFolder(DOWNLOADS,"Downloads")
        return if(!session.remoteCurrent(scope))listOf(offline)
            else listOf(AutoFolder(RECENT,"Recent"),AutoFolder(PLAYLISTS,"Playlists"),AutoFolder(LIBRARY,"Library"),offline)
    }
    fun playlists(scope:AccountScope):List<AutoFolder> {
        session.checkRemote(scope)
        val rows=mutableListOf(AutoFolder(LIKED,"Liked songs"))
        var offset=0
        do {
            val page=playlistPage(scope,offset)
            session.checkRemote(scope)
            page.rows.mapTo(rows) {AutoFolder(PLAYLIST+it.id.value,it.name,if(it.trackCount==1)"1 song" else "${it.trackCount} songs",it.draft.coverUrl.ifBlank {null})}
            offset+=page.rows.size
        } while(page.rows.isNotEmpty() && offset<page.total && rows.size<MAX_ROWS)
        return rows.distinctBy {it.id}.take(MAX_ROWS).also {accepted->
            synchronized(held) {session.checkRemote(scope);folders=scope to accepted}
        }
    }
    /** A folder or song already shown to a browser, without another read. */
    fun folder(scope:AccountScope,id:String):AutoFolder? = tabs(scope).firstOrNull {it.id==id}
        ?: synchronized(held) {folders?.takeIf {same(scope,it.first) && session.remoteCurrent(scope)}?.second?.firstOrNull {it.id==id}}
    fun song(scope:AccountScope,id:String):SystemTrack? {
        val (list,track)=parseSong(id) ?: return null
        if(list!=DOWNLOADS && !session.remoteCurrent(scope))return null
        val row=synchronized(held) {held[list]?.takeIf {same(scope,it.scope)}?.tracks?.firstOrNull {it.id==track}} ?: return null
        return SystemTrack(row,localOnly(scope,list))
    }
    /** The complete accepted list. Callers bound what they display; playback keeps the rest. */
    fun songs(scope:AccountScope,list:String):List<Track> {
        require(isSongList(list))
        session.checkScope(scope)
        if(list!=DOWNLOADS)session.checkRemote(scope)
        val tracks=when(list) {
            DOWNLOADS->downloads(scope)
            RECENT->recent(scope)
            LIBRARY->newest(scope,LibraryQuery())
            LIKED->newest(scope,LibraryQuery(liked=true))
            else->playlistSongs(scope,requireNotNull(playlistId(list)))
        }
        synchronized(held) {
            // An account replaced during the read must not see or keep the old account's rows.
            session.checkScope(scope)
            held[list]=Held(scope,tracks)
        }
        return tracks
    }
    fun localOnly(scope:AccountScope,list:String):Boolean = list==DOWNLOADS || !session.remoteCurrent(scope)
    fun queue(scope:AccountScope,id:String):AutoQueue {
        val (list,track)=requireNotNull(parseSong(id))
        // Prefer the rows the driver saw. A restarted service has none, so read the list again.
        val seen=synchronized(held) {held[list]?.takeIf {same(scope,it.scope)}?.tracks}
        val tracks=seen?.takeIf {rows->rows.any {it.id==track}} ?: songs(scope,list)
        val index=tracks.indexOfFirst {it.id==track}
        if(index<0)throw SafeFailure(SafeFailure.Reason.AudioUnavailable)
        val from=(index-ROWS_BEFORE_START).coerceIn(0,(tracks.size-QueuePolicy.MAX_CONTEXT_TRACKS).coerceAtLeast(0))
        return AutoQueue(tracks.drop(from).take(QueuePolicy.MAX_CONTEXT_TRACKS),index-from,localOnly(scope,list))
    }
    private fun newest(scope:AccountScope,query:LibraryQuery):List<Track> {
        val rows=mutableListOf<Track>()
        var offset=0
        do {
            val page=library(scope,query,offset)
            session.checkRemote(scope)
            rows+=page.tracks
            offset+=page.scannedIds.size
        } while(page.scannedIds.isNotEmpty() && offset<page.total && rows.size<MAX_ROWS)
        return rows.distinctBy {it.id}.take(MAX_ROWS)
    }
}
