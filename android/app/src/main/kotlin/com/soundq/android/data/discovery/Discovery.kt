package com.soundq.android.data.discovery

import com.soundq.android.data.AccountScope
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.data.imports.ImportJobId
import java.time.Instant
import com.soundq.android.data.catalog.*

/** Closed source-only capability; no catalog, research, audio or playback authority. */
enum class SourceProvider(val wire:String,val label:String) { YouTube("youtube","YouTube"), SoundCloud("soundcloud","SoundCloud") }
class SourceCandidate internal constructor(val id:String,val provider:SourceProvider,val source:ImportSource,val title:String,val artist:String,val durationMs:Long,val downloadable:Boolean,val uploader:String="",val album:String="",val sourceId:String="",val thumbnailUrl:String?=null,val playable:Boolean=false,val explicit:Boolean?=null,internal val previewSource:ImportSource?=null) {
    /** The row's own facts under the candidate ID of another session for the same source. */
    internal fun withId(id:String)=SourceCandidate(id,provider,source,title,artist,durationMs,downloadable,uploader,album,sourceId,thumbnailUrl,playable,explicit,previewSource)
    override fun toString()="SourceCandidate([redacted])"
}
class SourceSession internal constructor(val id:String,val expires:Instant)
enum class DiscoveryResultType(val label:String,val section:String,val tabLabel:String) {
    All("All","","All"), Song("Song","sources","Songs"), Artist("Artist","artists","Artists"), Album("Album","albums","Albums");
    internal val catalogKind get()=when(this) {Artist->"artist";Album->"album";else->null}
}
/** Catalog items are read projections, never SourceChoice or playback identities. */
class DiscoveryEntity internal constructor(val type:DiscoveryResultType,val id:String,val title:String,val subtitle:String,val artist:String="",val releaseDate:String="",val artistMbid:String?=null,val score:Int?=null,internal val legacyDetails:Boolean=false,internal val indexed:CatalogEntry?=null) {
    // Grouped MusicBrainz album search returns release groups, never editions.
    val catalogTarget:DiscoveryCatalogTarget? get()=runCatching {
        require(id!="00000000-0000-0000-0000-000000000000")
        when(type) {
            DiscoveryResultType.Artist->DiscoveryCatalogTarget.Artist(ArtistMbid(id))
            DiscoveryResultType.Album->DiscoveryCatalogTarget.Group(ReleaseGroupMbid(id))
            else->null
        }
    }.getOrNull()
}
sealed interface DiscoveryCatalogTarget {
    data class Artist(val id:ArtistMbid):DiscoveryCatalogTarget
    data class Group(val id:ReleaseGroupMbid):DiscoveryCatalogTarget
}
class DiscoveryDetails internal constructor(internal val scope:AccountScope,val entity:DiscoveryEntity,val target:DiscoveryCatalogTarget,val valid:()->Boolean)
enum class DiscoveryProvider(val wire:String,val label:String) { YouTube("youtube","YouTube"),SoundCloud("soundcloud","SoundCloud"),MusicBrainz("musicbrainz","MusicBrainz") }
class SourceResults internal constructor(val query:String,val rows:List<SourceCandidate>,val selection:SourceSession?,val providers:List<ProviderObservation>,val entities:List<DiscoveryEntity> = emptyList())
internal class DiscoveryCatalogPage(val rows:List<DiscoveryEntity>,val hasMore:Boolean,val stale:Boolean=false)
internal class DiscoveryCatalogBusy:Exception()
internal class DiscoveryCatalogRouteMissing:Exception()
sealed interface DiscoveryCatalogStatus {
    data object Loading:DiscoveryCatalogStatus
    class Unavailable internal constructor(val busy:Boolean=false):DiscoveryCatalogStatus
    data class Ready(val hasMore:Boolean,val continuationFailed:Boolean=false,val stale:Boolean=false):DiscoveryCatalogStatus
    data class Legacy(val partial:Boolean):DiscoveryCatalogStatus
}
sealed interface DiscoveryResultRow {
    val key:String
    val type:DiscoveryResultType
    class Source internal constructor(internal val batch:SourceResults,val row:SourceCandidate):DiscoveryResultRow {
        override val key="source:${row.provider.wire}:${row.id}"
        override val type=DiscoveryResultType.Song
    }
    class Entity internal constructor(val entity:DiscoveryEntity):DiscoveryResultRow {
        override val key="catalog:${entity.type.name}:${entity.id}"
        override val type=entity.type
    }
}
/** A page is a projection of wire batches, never a new selection session. */
class DiscoveryResults internal constructor(internal val batches:List<SourceResults>,internal val identity:Any=Any(),
    val query:String=batches.first().query,internal val items:List<DiscoveryResultRow> = batches.flatMap {batch ->
        batch.rows.map {DiscoveryResultRow.Source(batch,it)}+batch.entities.map {DiscoveryResultRow.Entity(it)}
    },private val shortlist:DiscoveryShortlist?=null,internal val mixedItems:List<DiscoveryResultRow> = items,internal val indexed:CatalogPage?=null,
    internal val music:MusicResults?=null) {
    val rows=batches.flatMap {it.rows}
    val providers=batches.flatMap {it.providers}
    val entities=items.filterIsInstance<DiscoveryResultRow.Entity>().map {it.entity}
    internal fun append(batch:SourceResults)=append(batches+batch,batch.rows.map {DiscoveryResultRow.Source(batch,it)})
    internal fun appendCatalog(rows:List<DiscoveryEntity>)=append(batches,rows.map {DiscoveryResultRow.Entity(it)})

    internal fun continueCatalog(page:DiscoveryCatalogPage):DiscoveryResults {
        val keys=items.mapTo(mutableSetOf()) {it.key}
        val arrivals=page.rows.map {DiscoveryResultRow.Entity(it)}.filter {keys.add(it.key)}
        return DiscoveryResults(batches,identity,query,items+arrivals,shortlist,mixedItems)
    }

    // Freeze published positions and reuse the very same row objects in both projections.
    // Each peer ranks only its own new arrivals, so no peer delays or displaces another.
    private fun append(batches:List<SourceResults>,arrivals:List<DiscoveryResultRow>):DiscoveryResults {
        val full=items+arrivals
        val mixed=if(shortlist==null)full else mixedItems+shortlist.from(arrivals)
        return DiscoveryResults(batches,identity,query,full,shortlist,mixed)
    }

    /** A provider asked again replaces only its own failure. Rows already shown keep their places. */
    internal fun withoutFailure(provider:SourceProvider)=DiscoveryResults(batches.filterNot {batch->
        batch.rows.isEmpty()&&batch.providers.all {it.provider.wire==provider.wire&&it.status!="ok"}},identity,query,items,shortlist,mixedItems)

    internal companion object {
        fun unified(query:String)=DiscoveryResults(emptyList(),query=query,shortlist=DiscoveryShortlist(query))
    }
}
data class ProviderObservation(val provider:DiscoveryProvider,val status:String,val resultCount:Int?=null) {
    constructor(provider:SourceProvider,status:String):this(DiscoveryProvider.entries.single {it.wire==provider.wire},status)
}
class DiscoveryView internal constructor(internal val scope:AccountScope)
internal enum class SearchFamily(val indexed: DiscoveryResultType? = null) {
    Song, Grouped, Link, Unified,
    Ranked(DiscoveryResultType.All), Songs(DiscoveryResultType.Song), Artists(DiscoveryResultType.Artist), Albums(DiscoveryResultType.Album)
}
class DiscoverySearchRequest internal constructor(internal val view:DiscoveryView,internal val draft:DiscoveryDraft,internal val family:SearchFamily,
    internal val catalogOnly:DiscoveryResultType?=null,internal val catalogOffset:Int=0,
    /** Asks for music newer than the index. It never replaces the list's own request. */
    internal val live:Boolean=false,internal val provider:SourceProvider?=null) {
    internal val catalogRetry get()=catalogOnly.takeIf {catalogOffset==0}
    internal var dispatched=false
    internal val calls=DiscoveryCalls()
    // Optional observation after decoding, outside the owning publication monitor.
    internal var beforePublication:((Result<SourceResults>)->Unit)?=null
}

/** Admission and retirement also cover the gap between building and executing a call. */
internal class DiscoveryCalls {
    private val active=mutableSetOf<()->Unit>()
    private var retired=false
    @Synchronized fun track(cancel:()->Unit):Boolean= !retired && active.add(cancel)
    @Synchronized fun untrack(cancel:()->Unit) {active.remove(cancel)}
    fun cancel() {
        val calls=synchronized(this) {retired=true;active.toList().also {active.clear()}}
        calls.forEach {it()}
    }
}
internal const val PROVIDER_TYPING_PAUSE_MS = 350L

class DiscoveryDraft internal constructor(val text:String) {
    internal val editedAt = kotlin.time.TimeSource.Monotonic.markNow()
    internal val source=ImportSource.parse(text)
    internal fun family(type:DiscoveryResultType,unified:Boolean)=when {
        source!=null->SearchFamily.Link
        unified->SearchFamily.Unified
        type==DiscoveryResultType.Song->SearchFamily.Song
        else->SearchFamily.Grouped
    }
    override fun toString()="DiscoveryDraft([redacted])"
}
class SourceChoice internal constructor(internal val scope:AccountScope,val candidate:SourceCandidate,val selection:SourceSession,internal val row:String=candidate.source.url,internal val valid:()->Boolean) {
    internal var consumed=false
    override fun toString()="SourceChoice([redacted])"
}
class SourceDecision internal constructor(val id:String,val sessionId:String,val candidateId:String,val job:ImportJobId?)
enum class SourceImportPhase { SavingDecision, Queueing, DecisionUncertain, DecisionRefused, QueueUncertain, QueueRefused, ReadbackFailed, Accepted }
class SourceImportReceipt internal constructor(val choice:SourceChoice,val decision:SourceDecision?=null,val phase:SourceImportPhase=SourceImportPhase.SavingDecision) {
    internal fun copy(decision:SourceDecision?=this.decision,phase:SourceImportPhase=this.phase)=SourceImportReceipt(choice,decision,phase)
    override fun toString()="SourceImportReceipt([redacted])"
}
enum class DiscoveryPhase { Idle, Loading, Ready, Failed }
/** Where the one request for music newer than the index stands. */
enum class NewerMusic { Idle, Looking, Nothing, Found, Failed }
data class DiscoveryState(val draft:DiscoveryDraft=DiscoveryDraft(""),val phase:DiscoveryPhase=DiscoveryPhase.Idle,val results:DiscoveryResults?=null,val inspected:SourceChoice?=null,val error:SafeFailure.Reason?=null,val expired:Boolean=false,val invalidQuery:Boolean=false,val resultType:DiscoveryResultType=DiscoveryResultType.Song,val canBack:Boolean=false,val recent:List<String> = emptyList(),internal val pendingProviders:Boolean=false,val catalog:Map<DiscoveryResultType,DiscoveryCatalogStatus> = emptyMap(),internal val searchActive:Boolean=false,
    internal val catalogFirst:Boolean=false, internal val uploadsOnly:Boolean=false,
    /** The server answers music search itself. Uploads and podcasts are then separate tabs, never rows in All. */
    internal val musicFirst:Boolean=false, internal val newer:NewerMusic=NewerMusic.Idle, internal val newerAsked:Boolean=false) {
    internal val music get()=results?.music.takeIf {musicFirst&&!uploadsOnly}
    /** A loose match asks MusicBrainz once by itself. A strong one waits for the listener. */
    internal val asksNewer get()=music?.let {it.match==MusicMatch.Weak&&it.liveAvailable}==true&&newer==NewerMusic.Idle
    internal val confirmedEmpty: Boolean get() {
        val page = results ?: return false
        if (phase != DiscoveryPhase.Ready || items.isNotEmpty()) return false
        val songsComplete = !pendingProviders && page.providers.all { it.status == "ok" }
        fun complete(status: DiscoveryCatalogStatus) = status is DiscoveryCatalogStatus.Ready ||
            status is DiscoveryCatalogStatus.Legacy && !status.partial
        return when (resultType) {
            DiscoveryResultType.All -> songsComplete && catalog.values.all(::complete)
            DiscoveryResultType.Song -> songsComplete
            else -> catalog[resultType]?.let(::complete) ?: page.providers.all { it.status == "ok" }
        }
    }
    val items:List<DiscoveryResultRow> get()=when {
        resultType==DiscoveryResultType.All->results?.mixedItems.orEmpty()
        draft.source!=null->results?.items.orEmpty()
        else->results?.items.orEmpty().filter {it.type==resultType}
    }
}
