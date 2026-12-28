package com.soundq.android.data.discovery

import com.soundq.android.data.*
import com.soundq.android.data.catalog.*
import com.soundq.android.data.connect.FeatureFailure
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.data.playlists.PlaylistId
import kotlinx.serialization.json.*
import java.time.Instant

/** A recording and a copy are independent identities. Neither is a Library track. */
internal data class CatalogCopy(val recording: RecordingMbid, val sourceId: String) {
    init { canonicalMembershipId(recording.value); canonicalMembershipId(sourceId) }
}

class CatalogEntry internal constructor(
    val kind: DiscoveryResultType, val mbid: String, val title: String, val artist: String = "",
    val album: String = "", val version: String = "", val releaseDate: String = "", val durationMs: Long? = null,
    val trackId: TrackId? = null, val sourceId: String? = null, val canSave: Boolean = false,
    val reason: String = "", val artists: List<ArtistMbid> = emptyList(), val group: ReleaseGroupMbid? = null,
    internal val observedAt: Long = observations.incrementAndGet(),
) {
    // Public sequence numbers do not version personal Library membership or source decisions.
    private companion object { val observations = java.util.concurrent.atomic.AtomicLong() }
    init {
        canonicalMembershipId(mbid)
        require(kind != DiscoveryResultType.All && title.isNotBlank())
        require(kind == DiscoveryResultType.Song || trackId == null && sourceId == null)
        require(!canSave || sourceId != null)
    }
    val recording get() = RecordingMbid(mbid).also { check(kind == DiscoveryResultType.Song) }
    internal val copy = sourceId?.let { CatalogCopy(recording, it) }
    internal val key = "${kind.name}:$mbid"
    internal fun entity() = DiscoveryEntity(kind, mbid, title, version, artist, releaseDate, indexed = this)
    internal fun withoutPlayback() = CatalogEntry(kind, mbid, title, artist, album, version, releaseDate,
        durationMs, reason = reason, artists = artists, group = group, observedAt = observedAt)
    internal fun withSource(source: CatalogSource) = CatalogEntry(kind, mbid, title, artist, album, version, releaseDate,
        durationMs, source.trackId, source.copy.sourceId, source.canSave, reason, artists, group, observedAt).also {
        require(source.copy.recording == recording && source.link == null)
    }
}

class CatalogPage internal constructor(
    val sequence: Long, val asOf: Instant, val results: List<CatalogEntry>, val next: Int?, val offersEnabled: Boolean,
) {
    // A changed publication invalidates the offset, not the rows still on screen.
    internal fun append(page: CatalogPage): CatalogPage? {
        require(next != null)
        if (sequence != page.sequence || asOf != page.asOf) return null
        return CatalogPage(sequence, asOf, (results + page.results).distinctBy { it.key }, page.next, page.offersEnabled)
    }
}

internal enum class CatalogMatch { Owned, Authorized, Linked, Candidate }
internal class CatalogSource(val copy: CatalogCopy, val match: CatalogMatch, val trackId: TrackId?,
    val link: ImportSource?, val canSave: Boolean, val uploadTitle: String? = null,
    val uploader: String? = null, val durationMs: Long? = null)
internal class HiddenSource(val copy: CatalogCopy, val rejectionId: String, val label: String) {
    init {
        canonicalMembershipId(rejectionId)
        require(label.isNotBlank() && label.toByteArray().size <= 192)
    }
}
internal class CatalogSources(val recording: CatalogEntry, val sources: List<CatalogSource>, val partial: Boolean,
    val hidden: List<HiddenSource>? = null)
internal class ReleaseOffer(val title: String, val indexer: String, val sizeBytes: Long)
internal class ReleaseOffers(val offers: List<ReleaseOffer>, val partial: Boolean)
internal sealed interface CatalogSeed {
    class Playlist(val id: PlaylistId) : CatalogSeed
    class Song(val id: RecordingMbid) : CatalogSeed { init { canonicalMembershipId(id.value) } }
    class Library(tracks: List<TrackId>) : CatalogSeed {
        val ids = tracks.distinct().take(8).also { require(it.isNotEmpty()) }
    }
}
internal class CatalogSave(val recording: RecordingMbid, val track: TrackId, val saved: Boolean, val added: Boolean)
internal class NoCatalogSnapshot : Exception()

/** Network requests are made only by SoundQApi, under the submitting account. */
internal class MusicCatalog(private val api: SoundQApi) {
    fun search(scope: AccountScope, query: String, kind: DiscoveryResultType, offset: Int = 0,
        within: CatalogEntry? = null, calls: DiscoveryCalls? = null, valid: () -> Boolean): CatalogPage {
        require(offset in 0..200 && (query.isNotBlank() || within != null) && query.codePointCount(0, query.length) <= 160)
        val args = api.session.endpoint.base.newBuilder().apply {
            if (query.isNotBlank()) addQueryParameter("q", query)
            if (within != null) {
                require(within.kind == DiscoveryResultType.Artist || within.kind == DiscoveryResultType.Album)
                addQueryParameter("${within.kind.name.lowercase()}Mbid", within.mbid)
            }
            addQueryParameter("kind", kind.name.lowercase())
            addQueryParameter("limit", "20"); addQueryParameter("offset", offset.toString())
        }.build().encodedQuery
        return page(scope, "/catalog/search?$args", kind, offset, calls, valid)
    }

    fun releases(scope: AccountScope, offset: Int, calls: DiscoveryCalls, valid: () -> Boolean): CatalogPage {
        require(offset in 0..200)
        return page(scope, "/catalog/releases?limit=20&offset=$offset", DiscoveryResultType.Album, offset, calls, valid)
    }

    private fun page(scope: AccountScope, path: String, kind: DiscoveryResultType, offset: Int,
        calls: DiscoveryCalls?, valid: () -> Boolean): CatalogPage = try {
        MusicCatalogJson.page(api.indexExchange(scope, path, calls = calls, valid = valid), kind, offset, 20)
    } catch (error: FeatureFailure) {
        if (error.status == 404) throw NoCatalogSnapshot()
        throw SafeFailure(SafeFailure.Reason.Refused)
    }

    fun sources(scope: AccountScope, id: RecordingMbid, providers: Boolean = false,
        calls: DiscoveryCalls? = null, valid: () -> Boolean): CatalogSources {
        canonicalMembershipId(id.value)
        val path = "/catalog/recordings/${id.value}/sources" + if (providers) "?lookup=providers" else ""
        return MusicCatalogJson.sources(api.indexExchange(scope, path, calls = calls, valid = valid), id)
    }

    fun offers(scope: AccountScope, album: ReleaseGroupMbid, calls: DiscoveryCalls, valid: () -> Boolean): ReleaseOffers {
        canonicalMembershipId(album.value)
        return MusicCatalogJson.offers(api.indexExchange(scope, "/catalog/release-groups/${album.value}/offers",
            calls = calls, valid = valid))
    }

    fun recommendations(scope: AccountScope, seed: CatalogSeed, excluded: List<RecordingMbid>,
        calls: DiscoveryCalls, valid: () -> Boolean): List<CatalogEntry> {
        val omit = excluded.distinct().takeLast(100)
        val limit = if (seed is CatalogSeed.Playlist) 8 else 4
        val body = buildJsonObject {
            put("mode", if (seed is CatalogSeed.Playlist) "playlist" else "radio")
            when (seed) {
                is CatalogSeed.Playlist -> put("playlistId", seed.id.value)
                is CatalogSeed.Song -> put("seedMbid", seed.id.value)
                is CatalogSeed.Library -> putJsonArray("seedTrackIds") { seed.ids.forEach { add(it.value) } }
            }
            if (omit.isNotEmpty()) putJsonArray("excludeMbids") { omit.forEach { canonicalMembershipId(it.value); add(it.value) } }
            put("limit", limit)
        }
        val reply = api.indexExchange(scope, "/catalog/recommendations", body, calls, valid = valid)
        return MusicCatalogJson.page(reply, DiscoveryResultType.Song, 0, limit).results.filter { song ->
            song.recording !in excluded && when (seed) {
                is CatalogSeed.Playlist -> song.trackId != null || song.copy != null && song.canSave
                else -> song.trackId == null && song.copy != null && (seed !is CatalogSeed.Song || song.recording != seed.id)
            }
        }
    }

    fun reject(scope: AccountScope, source: CatalogSource, dispatch: () -> Boolean, valid: () -> Boolean) {
        require(source.match != CatalogMatch.Owned)
        val id = source.copy
        val reply = api.indexExchange(scope, "/catalog/recordings/${id.recording.value}/reject",
            buildJsonObject { put("sourceId", id.sourceId) }, dispatch = dispatch, valid = valid)
        MusicCatalogJson.rejection(reply, id)
    }

    fun restore(scope: AccountScope, hidden: HiddenSource, dispatch: () -> Boolean, valid: () -> Boolean) {
        val id = hidden.copy
        val reply = api.indexExchange(scope, "/catalog/recordings/${id.recording.value}/restore",
            buildJsonObject { put("sourceId", id.sourceId); put("rejectionId", hidden.rejectionId) },
            dispatch = dispatch, valid = valid)
        MusicCatalogJson.restoration(reply, hidden)
    }

    fun save(scope: AccountScope, song: CatalogEntry, playlist: PlaylistId?, dispatch: () -> Boolean,
        valid: () -> Boolean): CatalogSave {
        val body = buildJsonObject {
            if (song.trackId != null) {
                require(playlist != null); put("trackId", song.trackId.value)
            } else {
                require(song.canSave); put("sourceId", requireNotNull(song.copy).sourceId)
            }
            playlist?.let { put("playlistId", it.value) }
        }
        val reply = api.indexExchange(scope, "/catalog/recordings/${song.recording.value}/save", body,
            dispatch = dispatch, valid = valid)
        return MusicCatalogJson.saved(reply, song, playlist)
    }

    fun owned(scope: AccountScope, id: TrackId, recording: RecordingMbid, valid: () -> Boolean): Track? =
        api.trackDetailsSnapshot(scope, id, valid)?.takeIf { it.verified && it.recording?.value == recording.value }?.track
}
