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

internal data class IndexRef(val value: String) {
    init { require(value.matches(Regex("[0-9a-f]{64}\\.[0-9a-f]{16}"))) }
}

class CatalogEntry internal constructor(
    val kind: DiscoveryResultType, val mbid: String, val title: String, val artist: String = "",
    val album: String = "", val version: String = "", val releaseDate: String = "", val durationMs: Long? = null,
    val trackId: TrackId? = null, val sourceId: String? = null, val canSave: Boolean = false,
    val reason: String = "", val artists: List<ArtistMbid> = emptyList(), val group: ReleaseGroupMbid? = null,
    internal val observedAt: Long = observations.incrementAndGet(),
    internal val indexRef: IndexRef? = null,
    internal val cover: ReleaseGroupMbid? = null, internal val releaseType: ReleaseType? = null,
    /** The server says this account can play [trackId], which may be an upload the listener chose. */
    internal val accountCopy: Boolean = false, internal val published: Boolean = true,
) {
    // Public sequence numbers do not version personal Library membership or source decisions.
    private companion object { val observations = java.util.concurrent.atomic.AtomicLong() }
    init {
        canonicalMembershipId(mbid)
        require(kind != DiscoveryResultType.All && title.isNotBlank())
        require(kind == DiscoveryResultType.Song || trackId == null && sourceId == null)
        require(!canSave || sourceId != null)
        if (indexRef != null) {
            require(kind == DiscoveryResultType.Song || kind == DiscoveryResultType.Album)
            require(!canSave)
        }
    }
    val recording get() = RecordingMbid(mbid).also { check(kind == DiscoveryResultType.Song) }
    internal val copy = sourceId?.let { CatalogCopy(recording, it) }
    internal val key = "${kind.name}:$mbid"
    internal fun entity() = DiscoveryEntity(kind, mbid, title, version, artist, releaseDate, indexed = this)
    internal fun withoutPlayback() = CatalogEntry(kind, mbid, title, artist, album, version, releaseDate,
        durationMs, reason = reason, artists = artists, group = group, observedAt = observedAt, indexRef = indexRef,
        cover = cover, releaseType = releaseType, accountCopy = accountCopy, published = published)
    /** The same song after its copy left the Library. A published source can still play it in full. */
    internal fun withoutTrack() = CatalogEntry(kind, mbid, title, artist, album, version, releaseDate, durationMs, null, sourceId, canSave,
        reason, artists, group, observedAt, indexRef, cover, releaseType, accountCopy, published)
    internal fun withSource(source: CatalogSource) = CatalogEntry(kind, mbid, title, artist, album, version, releaseDate,
        durationMs, source.trackId, source.copy.sourceId, source.canSave, reason, artists, group, observedAt, indexRef,
        cover, releaseType, published = published).also {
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
internal data class AudioFacts(val format: String?, val sizeBytes: Long?, val durationMs: Long?,
    val bitrateKbps: Long?, val sampleRateHz: Long?, val origin: String? = null, val bitDepth: Long? = null)
internal class PeerListings(val listings: List<AudioFacts>, val partial: Boolean)
internal class CatalogSource(val copy: CatalogCopy, val match: CatalogMatch, val trackId: TrackId?,
    val link: ImportSource?, val canSave: Boolean, val uploadTitle: String? = null,
    val uploader: String? = null, val durationMs: Long? = null, val audio: AudioFacts? = null)
internal class HiddenSource(val copy: CatalogCopy, val rejectionId: String, val label: String) {
    init {
        canonicalMembershipId(rejectionId)
        require(label.isNotBlank() && label.toByteArray().size <= 192)
    }
}
internal class CatalogSources(val recording: CatalogEntry, val sources: List<CatalogSource>, val partial: Boolean,
    val hidden: List<HiddenSource>? = null, val soulseekSearchId: String? = null)
internal class ReleaseOffer(val title: String, val indexer: String, val sizeBytes: Long)
internal class ReleaseOffers(val offers: List<ReleaseOffer>, val partial: Boolean)
internal sealed interface CatalogSeed {
    class Page(val cursor: com.soundq.android.data.ContextRadio) : CatalogSeed
    class Song(val id: RecordingMbid) : CatalogSeed { init { canonicalMembershipId(id.value) } }
    class Library(val track: TrackId, val mode: com.soundq.android.data.SongRadioMode) : CatalogSeed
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

    fun sourceSearch(scope: AccountScope, query: String, kind: DiscoveryResultType, offset: Int,
        calls: DiscoveryCalls, valid: () -> Boolean): CatalogPage {
        require(kind == DiscoveryResultType.Song || kind == DiscoveryResultType.Album)
        require(api.recordingsAvailable.value?.let(api.session::discoveryCurrent) == true)
        require(offset in 0..200 && query.isNotBlank() && query.codePointCount(0, query.length) <= 160)
        val args = api.session.endpoint.base.newBuilder().addQueryParameter("kind", kind.name.lowercase())
            .addQueryParameter("q", query).addQueryParameter("limit", "20").addQueryParameter("offset", offset.toString())
            .build().encodedQuery
        val reply = api.indexExchange(scope, "/catalog/source-search?$args", calls = calls, valid = valid)
        return MusicCatalogJson.page(reply, kind, offset, 20, snapshot = true)
    }

    fun releases(scope: AccountScope, offset: Int, calls: DiscoveryCalls, valid: () -> Boolean): CatalogPage {
        require(offset in 0..200)
        return page(scope, "/catalog/releases?limit=20&offset=$offset", DiscoveryResultType.Album, offset, calls, valid)
    }

    private fun page(scope: AccountScope, path: String, kind: DiscoveryResultType, offset: Int,
        calls: DiscoveryCalls?, valid: () -> Boolean): CatalogPage = try {
        MusicCatalogJson.page(api.indexExchange(scope, path, calls = calls, valid = valid), kind, offset, 20)
    } catch (_: FeatureFailure) {
        throw SafeFailure(SafeFailure.Reason.Refused)
    }

    fun sources(scope: AccountScope, id: RecordingMbid, providers: Boolean = false,
        calls: DiscoveryCalls? = null, ref: IndexRef? = null, valid: () -> Boolean): CatalogSources {
        canonicalMembershipId(id.value)
        val query = listOfNotNull(ref?.let { "indexRef=${it.value}" }, "lookup=providers".takeIf { providers })
        val path = "/catalog/recordings/${id.value}/sources" + if (query.isEmpty()) "" else "?" + query.joinToString("&")
        return MusicCatalogJson.sources(api.indexExchange(scope, path, calls = calls, valid = valid), id, ref)
    }

    fun soulseek(scope: AccountScope, page: CatalogSources, calls: DiscoveryCalls, valid: () -> Boolean): PeerListings {
        val id = page.recording.recording
        val search = requireNotNull(page.soulseekSearchId)
        val body = buildJsonObject {
            put("searchId", search)
            page.recording.indexRef?.let { put("indexRef", it.value) }
        }
        val reply = api.indexExchange(scope, "/catalog/recordings/${id.value}/soulseek", body, calls, dispatch = valid, valid = valid)
        return MusicCatalogJson.listings(reply, id, search)
    }

    fun offers(scope: AccountScope, album: ReleaseGroupMbid, calls: DiscoveryCalls, ref: IndexRef? = null,
        valid: () -> Boolean): ReleaseOffers {
        canonicalMembershipId(album.value)
        val query = ref?.let { "?indexRef=${it.value}" }.orEmpty()
        return MusicCatalogJson.offers(api.indexExchange(scope, "/catalog/release-groups/${album.value}/offers$query",
            calls = calls, valid = valid))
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

    fun save(scope: AccountScope, song: CatalogEntry, playlist: PlaylistId?, like: Boolean = false, dispatch: () -> Boolean,
        valid: () -> Boolean): CatalogSave {
        require(!like || (playlist == null && song.trackId == null))
        val body = buildJsonObject {
            if (song.trackId != null) {
                require(playlist != null); put("trackId", song.trackId.value)
            } else {
                require(song.canSave); put("sourceId", requireNotNull(song.copy).sourceId)
                if (like) put("like", true)
            }
            playlist?.let { put("playlistId", it.value) }
        }
        val reply = api.indexExchange(scope, "/catalog/recordings/${song.recording.value}/save", body,
            dispatch = dispatch, valid = valid)
        return MusicCatalogJson.saved(reply, song, playlist, like)
    }

    fun owned(scope: AccountScope, id: TrackId, recording: RecordingMbid, valid: () -> Boolean): Track? =
        api.trackDetailsSnapshot(scope, id, valid)?.takeIf { it.verified && it.recording?.value == recording.value }?.track

    /** An upload this listener chose is theirs to play without being proof of the recording for anyone else. */
    fun accountCopy(scope: AccountScope, id: TrackId, valid: () -> Boolean): Track? = accountCopies(scope, listOf(id), valid).singleOrNull()
    /** One read for all of them, in the order asked. Looking is not news, so it announces no Library change. */
    fun accountCopies(scope: AccountScope, ids: List<TrackId>, valid: () -> Boolean): List<Track> {
        val rows = api.libraryRows(scope, ids.toSet(), valid)
        if (!valid()) throw SafeFailure(SafeFailure.Reason.Retired)
        api.session.checkRemote(scope)
        return ids.mapNotNull { rows[it]?.track }
    }
}
