package com.soundq.android.data.discovery

import com.soundq.android.data.SafeFailure
import com.soundq.android.data.TrackId
import com.soundq.android.data.catalog.*
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.data.playlists.PlaylistId
import kotlinx.serialization.json.*
import java.time.Instant

internal object MusicCatalogJson {
    private inline fun <T> parse(block: () -> T) = try { block() }
        catch (_: Exception) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
    private fun JsonElement.text() = jsonPrimitive.let { value ->
        require(value.isString && value.content.length <= 4096 && value.content.none { it.isISOControl() })
        value.content
    }
    private fun JsonElement.number() = jsonPrimitive.let { require(!it.isString); it.long.also { n -> require(n >= 0) } }
    private fun JsonElement.flag() = jsonPrimitive.let { require(!it.isString); it.boolean }
    private fun JsonObject.text(key: String) = getValue(key).text()
    private fun JsonObject.flag(key: String) = getValue(key).flag()
    private fun JsonObject.track() = get("trackId")?.let { TrackId(it.number()) }
    internal fun entry(o: JsonObject, reference: IndexRef? = null): CatalogEntry = with(o) {
        val kind = DiscoveryResultType.entries.single { it.name.lowercase() == text("kind") }
        val ref = reference ?: get("indexRef")?.let { IndexRef(it.text()) }
        if (ref != null) require("sourceId" !in o)
        CatalogEntry(kind, text("mbid"), text("title"), get("artist")?.text().orEmpty(), get("album")?.text().orEmpty(),
            get("version")?.text().orEmpty(), get("releaseDate")?.text().orEmpty(), get("durationMs")?.number(),
            track(), get("sourceId")?.text(), flag("canSave"), get("reason")?.text().orEmpty(),
            get("artistMbids")?.jsonArray?.map { ArtistMbid(it.text().also(::canonicalMembershipId)) }.orEmpty(),
            get("albumMbid")?.let { ReleaseGroupMbid(it.text().also(::canonicalMembershipId)) },
            indexRef = ref)
    }

    fun page(o: JsonObject, kind: DiscoveryResultType, offset: Int, limit: Int, snapshot: Boolean = false): CatalogPage = parse {
        val asOf = Instant.parse(o.text("asOf"))
        val rows = o.getValue("results").jsonArray
        require(rows.size <= limit && (rows.isNotEmpty() || !o.flag("hasMore")))
        val results = rows.map { entry(it.jsonObject) }
        require(results.all { (it.indexRef != null) == snapshot && (!snapshot || it.trackId == null) })
        require(kind == DiscoveryResultType.All || results.all { it.kind == kind })
        val next = (offset + rows.size).takeIf { o.flag("hasMore") && it <= 200 }
        CatalogPage(o.getValue("sequence").number(), asOf, results.distinctBy { it.key }, next, o["offersEnabled"]?.flag() == true)
    }

    private fun link(provider: String, raw: String): ImportSource {
        val type = SourceProvider.entries.single { it.wire == provider }
        // Open only a user-facing canonical track, never a provider API endpoint.
        require(!raw.startsWith("https://api.soundcloud.com/"))
        return requireNotNull(DiscoveryJson.canonicalSource(raw, type))
    }

    fun sources(o: JsonObject, id: RecordingMbid, indexRef: IndexRef? = null): CatalogSources = parse {
        val song = entry(o.getValue("recording").jsonObject)
        require(song.recording == id && song.indexRef == indexRef)
        val rows = o.getValue("sources").jsonArray
        require(rows.size <= 200)
        val sources = rows.map { row -> with(row.jsonObject) {
            val provider = text("provider")
            val match = CatalogMatch.entries.single { it.name.lowercase() == text("match") }
            val track = track()
            val url = get("url")?.let { link(provider, it.text()) }
            val canSave = flag("canSave")
            when (match) {
                CatalogMatch.Owned -> require(provider == "library" && track != null && !canSave && url == null)
                CatalogMatch.Authorized -> require(indexRef == null && provider == "catalog" && track == null && url == null)
                CatalogMatch.Linked, CatalogMatch.Candidate -> require(url != null && track == null && !canSave)
            }
            fun label(key: String) = get(key)?.text()?.also {
                require(url != null && it.isNotBlank() && it.codePointCount(0, it.length) <= 256)
            }
            val duration = get("durationMs")?.number()?.also { require(url != null && it in 1..2147483647L) }
            CatalogSource(CatalogCopy(id, text("sourceId")), match, track, url, canSave,
                label("uploadTitle"), label("uploader"), duration,
                if (url == null) (get("audio") as? JsonObject)?.let(::audio) else null)
        } }
        val copies = sources.mapTo(mutableSetOf()) { it.copy }
        require(copies.size == sources.size)
        val hidden = o["hiddenSources"]?.jsonArray?.also { require(it.size <= 128) }?.map { item ->
            with(item.jsonObject) {
                val copy = CatalogCopy(id, text("sourceId"))
                require(copy != song.copy && copies.add(copy))
                HiddenSource(copy, text("rejectionId"), text("label"))
            }
        }
        CatalogSources(song, sources, o.flag("partial"), hidden,
            o["soulseekSearchId"]?.text()?.also(::canonicalMembershipId))
    }

    private fun audio(o: JsonObject): AudioFacts = with(o) {
        fun positive(key: String) = (get(key) as? JsonPrimitive)?.takeUnless { it.isString }?.longOrNull?.takeIf { it > 0 }
        val format = (get("format") as? JsonPrimitive)?.content?.takeIf {
            it in setOf("mp3", "flac", "opus", "vorbis", "aac", "alac", "wav", "aiff")
        }
        val origin = (get("origin") as? JsonPrimitive)?.content?.takeIf { it in setOf("youtube", "soundcloud", "catalog") }
        AudioFacts(format, positive("sizeBytes"), positive("durationMs"), positive("bitrateKbps"), positive("sampleRateHz"), origin)
    }

    fun listings(o: JsonObject, id: RecordingMbid, search: String): PeerListings = parse {
        require(o.text("recordingMbid") == id.value && o.text("searchId") == search)
        val rows = o.getValue("listings").jsonArray
        require(rows.size <= 24)
        val facts = rows.map { item -> with(item.jsonObject) {
            fun bounded(key: String, max: Long) = get(key)?.let {
                require(!it.jsonPrimitive.isString)
                it.jsonPrimitive.content.toLong().also { n -> require(n in 1..max) }
            }
            val format = text("format")
            require(format in setOf("flac", "mp3", "opus", "ogg", "wav", "m4a", "aac", "alac", "aiff"))
            AudioFacts(format, requireNotNull(bounded("sizeBytes", 1_099_511_627_776)), bounded("durationMs", 86_400_000),
                bounded("bitrateKbps", 20_000), bounded("sampleRateHz", 768_000), bitDepth = bounded("bitDepth", 64))
        } }
        require(facts.distinct().size == facts.size)
        PeerListings(facts, o.flag("partial"))
    }

    fun offers(o: JsonObject) = parse {
        val rows = o.getValue("offers").jsonArray
        require(rows.size <= 200)
        ReleaseOffers(rows.map { item -> with(item.jsonObject) {
            ReleaseOffer(text("title"), text("indexer"), getValue("sizeBytes").number())
        } }, o.flag("partial"))
    }

    fun rejection(o: JsonObject, copy: CatalogCopy) = parse {
        require(o.text("mbid") == copy.recording.value && o.text("sourceId") == copy.sourceId && o.flag("rejected"))
    }

    fun restoration(o: JsonObject, hidden: HiddenSource) = parse {
        require(o.text("mbid") == hidden.copy.recording.value && o.text("sourceId") == hidden.copy.sourceId &&
            o.text("rejectionId") == hidden.rejectionId && !o.flag("rejected"))
    }

    fun saved(o: JsonObject, song: CatalogEntry, playlist: PlaylistId?, like: Boolean) = parse {
        val track = requireNotNull(o.track())
        require(o.text("mbid") == song.recording.value && (song.trackId == null || song.trackId == track))
        require(o["playlistId"]?.number() == playlist?.value && (playlist != null || !o.flag("added")))
        if (like) require(o.flag("liked"))
        CatalogSave(song.recording, track, o.flag("saved"), o.flag("added"))
    }
}
