package com.soundq.android.data

import com.soundq.android.data.catalog.canonicalMembershipId
import com.soundq.android.data.discovery.CatalogEntry
import com.soundq.android.data.discovery.MusicCatalogJson
import kotlinx.serialization.json.*

/** A ranked server-owned track hint, not a media grant or queue occurrence. */
data class RadioRecommendation(val track: Track, override val reason: RadioReason, override val bpm: Double? = null) : RadioPick

enum class RadioReason(internal val wire: String) {
    HarmonicTempo("harmonic_tempo"), SameArtist("same_artist"), SimilarVibe("similar_vibe"), CloseTempo("close_tempo"),
    YourTaste("your_taste"), NewRelease("new_release"), RelatedSong("related_song");
}

internal sealed interface RadioPick {
    val reason: RadioReason
    val bpm: Double?
    data class Stream(val recording: CatalogEntry, override val reason: RadioReason, override val bpm: Double?) : RadioPick
}

internal data class RadioSourceKey(val playlistId: Long? = null, val library: Boolean = false,
    val seeds: List<TrackId> = emptyList(), val variation: Int = 0, val seedMbid: String? = null) {
    init {
        require(variation >= 0 && seeds.size <= 8)
        when {
            playlistId != null -> require(playlistId > 0 && !library && seeds.isEmpty() && seedMbid == null)
            seedMbid != null -> { require(!library && seeds.isEmpty()); canonicalMembershipId(seedMbid) }
            !library -> require(seeds.isNotEmpty())
        }
    }
    val context get() = if (playlistId != null) "playlist" else if (library) "library" else "song"
}

internal enum class SongRadioMode(val wire: String) { Playlist("playlist"), Mix("mix") }

/** Keep all membership exclusions locally, including those beyond the server's request budget. */
internal class SongRadioQuery(newestFirst: List<TrackId>, upcoming: List<TrackId> = emptyList()) {
    val seeds = newestFirst.distinct().take(8)
    val excluded = (newestFirst + upcoming).toSet()
    init { require(seeds.isNotEmpty()) }
}

internal object RadioRecommendationsJson {
    const val PATH = "/radio/recommendations"
    const val ALGORITHM_VERSION = "context-radio-v3"
    const val MAX_OFFSET = 512
    private val positiveInteger = Regex("[1-9][0-9]{0,18}")
    private val recordingKeys = setOf("kind", "mbid", "title", "artist", "album", "version", "releaseDate",
        "durationMs", "sourceId", "canSave", "reason", "artistMbids", "albumMbid")
    private val requiredTrackKeys = setOf("id", "title", "durationMs")
    private val allowedTrackKeys = requiredTrackKeys + setOf("artist", "album")

    fun request(key: RadioSourceKey, exclusions: List<TrackId>, mbids: List<String>, limit: Int,
        mode: SongRadioMode, sources: String, variation: Int = key.variation, offset: Int = 0): JsonObject {
        require(offset in 0..MAX_OFFSET)
        require(exclusions.size <= 128 && mbids.size <= 32 && limit in 1..10 && variation >= 0)
        require(sources in setOf("all", "library", "catalog"))
        return buildJsonObject {
            put("context", key.context)
            put("mode", mode.wire)
            put("sources", sources)
            key.playlistId?.let { put("playlistId", it) }
            key.seedMbid?.let { put("seedMbid", it) }
            if (key.seeds.isNotEmpty()) putJsonArray("seedTrackIds") { key.seeds.forEach { add(it.value) } }
            putJsonArray("excludeTrackIds") { exclusions.forEach { add(it.value) } }
            if (mbids.isNotEmpty()) putJsonArray("excludeMbids") { mbids.forEach { canonicalMembershipId(it); add(it) } }
            if (variation != 0) put("variation", variation)
            if (offset != 0) put("offset", offset)
            put("limit", limit)
        }.also { require(it.toString().toByteArray().size <= 4096) }
    }

    fun parse(body: JsonObject, excluded: Set<TrackId>, mbids: Set<String>, limit: Int,
        mode: SongRadioMode, sources: String): List<RadioPick> = try {
        require(body.keys == setOf("algorithmVersion", "recommendations"))
        require(body.text("algorithmVersion") == ALGORITHM_VERSION)
        val ranked = body.getValue("recommendations").jsonArray
        require(ranked.size <= limit)
        val seen = HashSet<TrackId>()
        val recordings = HashSet<String>()
        ranked.map { element ->
            val row = element.jsonObject
            val field = if ("track" in row) "track" else "recording"
            val bpm = if (mode == SongRadioMode.Mix) {
                require(row.keys == setOf(field, "reason", "bpm"))
                val value = row.getValue("bpm").jsonPrimitive
                require(!value.isString)
                value.double.also { require(it in 30.0..300.0) }
            } else {
                require(row.keys == setOf(field, "reason"))
                null
            }
            val reason = RadioReason.entries.single { it.wire == row.text("reason") }
            if (field == "recording") {
                require(sources != "library")
                val raw = row.getValue(field).jsonObject
                require(raw.keys.all { it in recordingKeys })
                val song = MusicCatalogJson.entry(raw)
                require(song.copy != null && song.trackId == null && song.mbid !in mbids && recordings.add(song.mbid))
                return@map RadioPick.Stream(song, reason, bpm)
            }
            require(sources != "catalog")
            val track = row.getValue("track").jsonObject
            require(track.keys.containsAll(requiredTrackKeys) && allowedTrackKeys.containsAll(track.keys))
            val id = TrackId(track.positiveLong("id"))
            require(id !in excluded && seen.add(id))
            val title = track.text("title")
            require(title.isNotBlank())
            RadioRecommendation(
                Track(id, title, track.optionalText("artist"), track.optionalText("album"), track.positiveLong("durationMs")),
                reason, bpm,
            )
        }
    } catch (_: IllegalArgumentException) {
        throw SafeFailure(SafeFailure.Reason.InvalidResponse)
    } catch (_: IllegalStateException) {
        throw SafeFailure(SafeFailure.Reason.InvalidResponse)
    } catch (_: NoSuchElementException) {
        throw SafeFailure(SafeFailure.Reason.InvalidResponse)
    }

    private fun JsonObject.text(key: String): String = getValue(key).jsonPrimitive.let { value ->
        require(value.isString)
        value.content
    }

    private fun JsonObject.optionalText(key: String) = if (key in this) text(key) else ""

    private fun JsonObject.positiveLong(key: String): Long = getValue(key).jsonPrimitive.let { value ->
        require(!value.isString && positiveInteger.matches(value.content))
        value.content.toLong()
    }
}
