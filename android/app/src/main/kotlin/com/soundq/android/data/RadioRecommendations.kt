package com.soundq.android.data

import kotlinx.serialization.json.*

/** A ranked server-owned track hint, not a media grant or queue occurrence. */
data class RadioRecommendation(val track: Track, val reason: RadioReason, val bpm: Double? = null)

enum class RadioReason(internal val wire: String) {
    HarmonicTempo("harmonic_tempo"), SameArtist("same_artist"), SimilarVibe("similar_vibe"), CloseTempo("close_tempo");

    internal fun supports(mode: SongRadioMode?) = when (this) {
        HarmonicTempo -> true
        SameArtist -> mode != SongRadioMode.Mix
        SimilarVibe, CloseTempo -> mode != null
    }
}

internal enum class SongRadioMode(val wire: String) { Playlist("playlist"), Mix("mix") }

/** Keep all membership exclusions locally, including those beyond the server's request budget. */
internal class SongRadioQuery(newestFirst: List<TrackId>, upcoming: List<TrackId> = emptyList()) {
    val seeds = newestFirst.distinct().take(8)
    val excluded = (newestFirst + upcoming).toSet()
    val wireExclusions = excluded.take(128)
    init { require(seeds.isNotEmpty()) }
}

internal object RadioRecommendationsJson {
    const val PATH = "/radio/recommendations"
    const val ALGORITHM_VERSION = "owned-radio-v1"
    private val positiveInteger = Regex("[1-9][0-9]{0,18}")
    private val requiredTrackKeys = setOf("id", "title", "durationMs")
    private val allowedTrackKeys = requiredTrackKeys + setOf("artist", "album")

    fun request(seeds: List<TrackId>, exclusions: List<TrackId>, limit: Int, mode: SongRadioMode? = null): JsonObject {
        require(seeds.size in 1..8 && exclusions.size <= 128 && limit in 1..10)
        return buildJsonObject {
            if (mode != null) put("mode", mode.wire)
            put("seedTrackIds", buildJsonArray { seeds.forEach { add(it.value) } })
            put("excludeTrackIds", buildJsonArray { exclusions.forEach { add(it.value) } })
            put("limit", limit)
        }
    }

    fun parse(body: JsonObject, excluded: Set<TrackId>, limit: Int, mode: SongRadioMode? = null): List<RadioRecommendation> = try {
        require(body.keys == setOf("algorithmVersion", "recommendations"))
        val expected = if (mode == null) ALGORITHM_VERSION else "owned-radio-${mode.wire}-v2"
        require(body.text("algorithmVersion") == expected)
        val ranked = body.getValue("recommendations").jsonArray
        require(ranked.size <= limit)
        val seen = HashSet<TrackId>()
        ranked.map { element ->
            val row = element.jsonObject
            val bpm = if (mode == SongRadioMode.Mix) {
                require(row.keys == setOf("track", "reason", "bpm"))
                val value = row.getValue("bpm").jsonPrimitive
                require(!value.isString)
                value.double.also { require(it in 30.0..300.0) }
            } else {
                require(row.keys == setOf("track", "reason"))
                null
            }
            val wireReason = row.text("reason")
            val reason = RadioReason.entries.single { it.wire == wireReason && it.supports(mode) }
            val track = row.getValue("track").jsonObject
            require(track.keys.containsAll(requiredTrackKeys) && allowedTrackKeys.containsAll(track.keys))
            val id = TrackId(track.positiveLong("id"))
            require(id !in excluded && seen.add(id))
            val title = track.text("title")
            require(mode == null || title.isNotBlank())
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
