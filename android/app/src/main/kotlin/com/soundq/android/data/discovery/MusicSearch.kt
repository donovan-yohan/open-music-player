package com.soundq.android.data.discovery

import com.soundq.android.data.AccountScope
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.SoundQApi
import com.soundq.android.data.TrackId
import com.soundq.android.data.catalog.*
import com.soundq.android.data.imports.ImportJobId
import com.soundq.android.data.imports.ImportSource
import kotlinx.serialization.json.*
import java.time.Instant

/** Go's own "404 page not found": this server predates the route. No other failure means that. */
internal class MusicRouteMissing : Exception()

/** The server's declared reason. Its message is never kept or shown. */
internal enum class MusicRefusal(val wire: String) {
    InvalidRequest("INVALID_REQUEST"), Unavailable("MUSIC_UNAVAILABLE"), UnsupportedLink("UNSUPPORTED_LINK"),
    ProtectedLink("PROTECTED_LINK"),
    AlreadyUsed("UPLOAD_ALREADY_USED"), NoSource("NO_SOURCE_FOUND"), SourcesUnavailable("SOURCES_UNAVAILABLE"), Other("")
}
/** [usedBy] is the title of this account's own song that already has the upload. */
internal class MusicRefused(val reason: MusicRefusal, val status: Int, val usedBy: String? = null) : Exception()

internal enum class MusicOrigin { Catalog, Index, MusicBrainz }
internal enum class MusicMatch { Strong, Weak, None }
enum class ReleaseType { Album, EP, Single, Broadcast, Other }

/** One answer from the server's music search. It owns the lookup order; this is only what it found. */
internal class MusicPage(val origin: MusicOrigin, val asOf: Instant?, val match: MusicMatch, val liveAvailable: Boolean,
    val partial: Boolean, val next: Int?, val results: List<CatalogEntry>)

/** The listener's list. Rows only ever join at the end, so nothing already shown moves. */
internal class MusicResults private constructor(private val first: MusicPage, val next: Int?, val results: List<CatalogEntry>,
    private val types: Map<String, ReleaseType>, val newerFrom: Int?) {
    constructor(page: MusicPage) : this(page, page.next, page.results, emptyMap(), null)
    val origin get() = first.origin
    val asOf get() = first.asOf
    val match get() = first.match
    val liveAvailable get() = first.liveAvailable
    val partial get() = first.partial
    /** A type learned later changes its word in place. The accepted row stays the same object. */
    fun type(row: CatalogEntry) = row.releaseType ?: types[row.key]
    fun more(page: MusicPage) = join(page, page.next, newerFrom)
    fun newer(page: MusicPage) = join(page, next, results.size).let { if (it.results.size > results.size) it else join(page, next, null) }

    private fun join(page: MusicPage, next: Int?, newerFrom: Int?): MusicResults {
        val keys = results.mapTo(mutableSetOf()) { it.key }
        val learned = page.results.filter { it.key in keys && it.releaseType != null }.associate { it.key to it.releaseType!! }
        return MusicResults(first, next, results + page.results.filter { keys.add(it.key) }, learned + types, newerFrom)
    }
}

internal class ReleaseEdition(val id: ReleaseMbid, val date: String, val country: String, val formats: List<String>,
    val note: String, val discs: Int, val songs: Int?)
internal class ReleaseTrack(val disc: Int, val position: Int, val number: String, val kind: String, val title: String,
    val artist: String, val recording: RecordingMbid?, val durationMs: Long?, val trackId: TrackId?) {
    /** A data track has no song to match, even if MusicBrainz lists a recording for it. */
    val song get() = recording.takeUnless { kind == "data" }
    /** What the server counts as a song of the edition. Hidden pregap audio and data rows are listed, not counted. */
    val counted get() = kind != "data" && kind != "pregap"
}
internal class ReleasePage(val group: ReleaseGroupMbid, val title: String, val artist: String, val credits: List<DiscoverArtistCredit>,
    val type: ReleaseType?, val date: String, val edition: ReleaseEdition, val editions: List<ReleaseEdition>,
    val truncated: Boolean, val tracks: List<ReleaseTrack>)

/** Facts about one upload, as the server compared it with the song. Order and [differs] are the server's. */
internal class Upload(val source: ImportSource, val provider: SourceProvider, val title: String, val uploader: String,
    val durationMs: Long?, val thumbnailUrl: String?, val preview: ImportSource, val lengthDeltaMs: Long?,
    val versionWord: String?, val differs: Boolean, val automatic: Boolean) {
    override fun toString() = "Upload([redacted])"
    companion object {
        /** An upload the listener picked before a restart. Its address is all that is left of it. */
        fun again(source: ImportSource) = Upload(source, SourceProvider.entries.single { it.wire == source.provider }, "", "", null, null, source, null, null, false, false)
    }
}
internal class UploadPage(val query: String, val failed: Set<SourceProvider>, val uploads: List<Upload>)

internal sealed interface AddReceipt {
    class Job(val id: ImportJobId) : AddReceipt
    class Owned(val track: TrackId) : AddReceipt
}

/** Requests are made only by SoundQApi, under the submitting account. No client metadata is ever sent. */
internal class MusicReads(private val api: SoundQApi) {
    private fun path(path: String, vararg args: Pair<String, String?>): String {
        val url = api.session.endpoint.base.newBuilder().query(null)
        args.forEach { (key, value) -> value?.let { url.addQueryParameter(key, it) } }
        return url.build().encodedQuery?.let { "$path?$it" } ?: path
    }

    fun search(scope: AccountScope, query: String, kind: DiscoveryResultType, offset: Int = 0, artist: ArtistMbid? = null,
        live: Boolean = false, calls: DiscoveryCalls? = null, valid: () -> Boolean): MusicPage {
        require(offset in 0..MAX_OFFSET && query.codePointCount(0, query.length) <= MAX_QUERY && (query.isNotBlank() || artist != null))
        require(!live || offset == 0)
        require(artist == null || kind == DiscoveryResultType.Song || kind == DiscoveryResultType.Album)
        val asked = api.presence.now()
        val reply = api.musicExchange(scope, path("/discover/music", "q" to query.takeIf(String::isNotBlank),
            "kind" to kind.name.lowercase(), "artistMbid" to artist?.value, "limit" to "$PAGE", "offset" to "$offset",
            "live" to "1".takeIf { live }), calls = calls, valid = valid)
        return MusicJson.page(reply, kind, offset, live).also { page -> api.presence.saved(scope, asked, page.results.mapNotNull { it.trackId }) }
    }

    fun release(scope: AccountScope, group: ReleaseGroupMbid, edition: ReleaseMbid?, calls: DiscoveryCalls,
        valid: () -> Boolean): ReleasePage {
        canonicalMembershipId(group.value)
        val asked = api.presence.now()
        val reply = api.musicExchange(scope, path("/discover/releases/${group.value}", "edition" to edition?.value), calls = calls, valid = valid)
        return MusicJson.release(reply, edition).also { page -> api.presence.saved(scope, asked, page.tracks.mapNotNull { it.trackId }) }
    }

    /**
     * Reads both providers for one recording. Order, fit and differences are the server's answer. [index] and [edition] say
     * which song it is when MusicBrainz is busy.
     */
    fun uploads(scope: AccountScope, recording: RecordingMbid, query: String? = null, index: IndexRef? = null,
        provider: SourceProvider? = null, edition: ReleaseMbid? = null, calls: DiscoveryCalls? = null, valid: () -> Boolean): UploadPage {
        canonicalMembershipId(recording.value)
        val reply = api.musicExchange(scope, path("/catalog/recordings/${recording.value}/uploads",
            "q" to query?.takeIf(String::isNotBlank), "provider" to provider?.wire, "editionMbid" to edition?.value, "indexRef" to index?.value), calls = calls, valid = valid)
        return MusicJson.uploads(reply, recording)
    }

    /** Whether this server has Discover's music at all. It refuses an empty question before looking anything up. */
    fun served(scope: AccountScope, calls: DiscoveryCalls, valid: () -> Boolean): Boolean =
        try { api.musicExchange(scope, "/discover/music", calls = calls, valid = valid); true }
        catch (_: MusicRefused) { true }
        catch (_: MusicRouteMissing) { false }

    /** Sends only identity and, when the listener chose one, the upload. [dispatch] admits exactly one send. */
    fun add(scope: AccountScope, recording: RecordingMbid, upload: ImportSource?, edition: ReleaseMbid?, index: IndexRef?,
        dispatch: () -> Boolean, valid: () -> Boolean): AddReceipt {
        canonicalMembershipId(recording.value)
        val body = buildJsonObject {
            upload?.let { put("url", it.url) }
            edition?.let { put("editionMbid", it.value) }
            index?.let { put("indexRef", it.value) }
        }
        return MusicJson.receipt(api.musicExchange(scope, "/catalog/recordings/${recording.value}/add", body, dispatch = dispatch,
            valid = valid), recording)
    }

    companion object { const val PAGE = 20; const val MAX_OFFSET = 200; const val MAX_QUERY = 160 }
}

internal object MusicJson {
    private inline fun <T> parse(block: () -> T) = try { block() }
        catch (_: Exception) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
    private fun JsonElement.text() = jsonPrimitive.let { value ->
        require(value.isString && value.content.length <= 4096 && value.content.none { it.isISOControl() })
        value.content
    }
    private fun JsonObject.value(key: String) = get(key).takeUnless { it == JsonNull }
    private fun JsonObject.text(key: String) = getValue(key).text()
    private fun JsonObject.optional(key: String) = value(key)?.text().orEmpty()
    private fun JsonObject.flag(key: String) = value(key)?.jsonPrimitive?.let { require(!it.isString); it.boolean } ?: false
    private fun JsonObject.number(key: String) = value(key)?.jsonPrimitive?.let { require(!it.isString); it.long }
    private fun JsonObject.length(key: String = "durationMs") = number(key)?.also { require(it >= 0) }?.takeIf { it > 0 }
    private fun JsonObject.track() = number("trackId")?.let(::TrackId)
    private fun JsonObject.id(key: String) = text(key).also(::canonicalMembershipId)
    private fun type(raw: String?) = raw?.let { ReleaseType.entries.singleOrNull { type -> type.name == it } ?: ReleaseType.Other }

    fun page(o: JsonObject, kind: DiscoveryResultType, offset: Int, live: Boolean = false): MusicPage = parse {
        val origin = MusicOrigin.entries.single { it.name.lowercase() == o.text("source") }
        val match = MusicMatch.entries.single { it.name.lowercase() == o.text("match") }
        val rows = o.getValue("results").jsonArray
        require(rows.size <= MusicReads.PAGE)
        val results = rows.map { entry(it.jsonObject, origin) }.distinctBy { it.key }
        require(kind == DiscoveryResultType.All || results.all { it.kind == kind })
        val next = (offset + rows.size).takeIf { o.flag("hasMore") && !live && rows.isNotEmpty() && it <= MusicReads.MAX_OFFSET }
        MusicPage(origin, o.value("asOf")?.let { Instant.parse(it.text()) }, match, o.flag("liveAvailable"), o.flag("partial"), next, results)
    }

    private fun entry(o: JsonObject, origin: MusicOrigin): CatalogEntry {
        val kind = DiscoveryResultType.entries.single { it != DiscoveryResultType.All && it.name.lowercase() == o.text("kind") }
        val group = o.value("albumMbid")?.let { ReleaseGroupMbid(o.id("albumMbid")) }
        val source = o.value("sourceId")?.text()
        return CatalogEntry(kind, o.id("mbid"), o.text("title"), o.optional("artist"), o.optional("album"), o.optional("version"),
            o.optional("releaseDate"), o.length(), o.track(), source, o.flag("canSave"),
            artists = o.value("artistMbids")?.jsonArray?.map { ArtistMbid(it.text().also(::canonicalMembershipId)) }.orEmpty(),
            group = group, indexRef = o.value("indexRef")?.let { IndexRef(it.text()) },
            cover = o.value("coverGroupMbid")?.let { ReleaseGroupMbid(o.id("coverGroupMbid")) },
            releaseType = type(o.value("releaseType")?.text()), accountCopy = true, published = origin == MusicOrigin.Catalog)
    }

    /** The album can answer under another ID than it was asked for, because MusicBrainz merged two entries. The answer's is its own. */
    fun release(o: JsonObject, wanted: ReleaseMbid?): ReleasePage = parse {
        val group = ReleaseGroupMbid(o.id("releaseGroupMbid"))
        fun edition(e: JsonObject) = ReleaseEdition(ReleaseMbid(e.id("releaseMbid")), e.optional("date"), e.optional("country"),
            e.value("formats")?.jsonArray?.also { require(it.size <= 256) }?.map { it.text() }.orEmpty(), e.optional("disambiguation"),
            (e.number("discCount") ?: 1L).also { require(it in 0..256) }.toInt(),
            e.number("trackCount")?.also { require(it in 0..4096) }?.toInt())
        val edition = edition(o.getValue("edition").jsonObject)
        require(wanted == null || edition.id == wanted)
        val tracks = o.getValue("tracks").jsonArray.also { require(it.size <= 4096) }.map { item ->
            val t = item.jsonObject
            val position = requireNotNull(t.number("position")).also { require(it in 0..4096) }.toInt()
            ReleaseTrack(requireNotNull(t.number("disc")).also { require(it in 1..256) }.toInt(), position,
                t.optional("number").ifBlank { "$position" }, t.optional("kind"), t.text("title"), t.optional("artist"),
                t.value("recordingMbid")?.let { RecordingMbid(t.id("recordingMbid")) }, t.length(), t.track())
        }
        // The server promises disc and track order. An unordered list must never pass for a tracklist.
        require(tracks.zipWithNext().all { (a, b) -> a.disc < b.disc || a.disc == b.disc && a.position <= b.position })
        val editions = o.value("editions")?.jsonArray?.also { require(it.size <= 1000) }?.map { edition(it.jsonObject) }.orEmpty().distinctBy { it.id }
        ReleasePage(group, o.text("title"), o.optional("artist"),
            o.value("artistCredits")?.jsonArray?.map { DiscoverArtistCredit(ArtistMbid(it.jsonObject.id("mbid")), it.jsonObject.text("name")) }.orEmpty(),
            type(o.value("releaseType")?.text()), o.optional("releaseDate"), edition, editions, o.flag("editionsTruncated"), tracks)
    }

    fun uploads(o: JsonObject, recording: RecordingMbid): UploadPage = parse {
        require(o.getValue("recording").jsonObject.text("mbid") == recording.value)
        val providers = o.getValue("providers").jsonArray.map { it.jsonObject }
        val failed = providers.filter { entry -> entry.text("status").also { require(it == "ok" || it == "failed") } == "failed" }
            .mapNotNull { entry -> SourceProvider.entries.singleOrNull { it.wire == entry.text("provider") } }.toSet()
        val rows = o.getValue("uploads").jsonArray.also { require(it.size <= 200) }.mapNotNull { item ->
            val u = item.jsonObject
            val provider = SourceProvider.entries.singleOrNull { it.wire == u.text("provider") } ?: return@mapNotNull null
            val source = ImportSource.parse(u.text("url"))?.takeIf { it.provider == provider.wire } ?: return@mapNotNull null
            val preview = u.value("previewUrl")?.let { ImportSource.parse(it.text()) }?.takeIf { it.provider == provider.wire }
            Upload(source, provider, u.text("title"), u.optional("uploader"), u.length(), u.value("thumbnailUrl")?.text(),
                preview ?: source, u.number("lengthDeltaMs"), u.value("versionWord")?.text()?.takeIf(String::isNotBlank),
                u.flag("differs"), u.flag("automatic"))
        }.distinctBy { it.source.url }
        UploadPage(o.optional("query"), failed, rows)
    }

    fun receipt(o: JsonObject, recording: RecordingMbid): AddReceipt = parse {
        o.value("recordingMbid")?.let { require(it.text() == recording.value) }
        o.track()?.let { AddReceipt.Owned(it) } ?: AddReceipt.Job(ImportJobId(o.text("jobId")))
    }
}
