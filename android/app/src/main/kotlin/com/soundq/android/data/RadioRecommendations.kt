package com.soundq.android.data

import kotlinx.serialization.json.*

/** A ranked server-owned track hint, not a media grant or queue occurrence. */
data class RadioRecommendation(val track: Track, val reason: RadioReason)

enum class RadioReason(internal val wire: String) {
    HarmonicTempo("harmonic_tempo"), SameArtist("same_artist"),
}

internal object RadioRecommendationsJson {
    const val PATH = "/radio/recommendations"
    const val ALGORITHM_VERSION = "owned-radio-v1"
    private val positiveInteger = Regex("[1-9][0-9]{0,18}")
    private val requiredTrackKeys = setOf("id", "title", "durationMs")
    private val allowedTrackKeys = requiredTrackKeys + setOf("artist", "album")

    fun request(seeds: List<TrackId>, exclusions: List<TrackId>, limit: Int): JsonObject {
        require(seeds.size in 1..8 && exclusions.size <= 128 && limit in 1..10)
        return buildJsonObject {
            put("seedTrackIds", buildJsonArray { seeds.forEach { add(it.value) } })
            put("excludeTrackIds", buildJsonArray { exclusions.forEach { add(it.value) } })
            put("limit", limit)
        }
    }

    fun parse(body: JsonObject, excluded: Set<TrackId>, limit: Int): List<RadioRecommendation> = try {
        require(body.keys == setOf("algorithmVersion", "recommendations"))
        require(body.text("algorithmVersion") == ALGORITHM_VERSION)
        val ranked = body.getValue("recommendations").jsonArray
        require(ranked.size <= limit)
        val seen = HashSet<TrackId>()
        ranked.map { element ->
            val row = element.jsonObject
            require(row.keys == setOf("track", "reason"))
            val wireReason = row.text("reason")
            val reason = RadioReason.entries.single { it.wire == wireReason }
            val track = row.getValue("track").jsonObject
            require(track.keys.containsAll(requiredTrackKeys) && allowedTrackKeys.containsAll(track.keys))
            val id = TrackId(track.positiveLong("id"))
            require(id !in excluded && seen.add(id))
            RadioRecommendation(
                Track(id, track.text("title"), track.optionalText("artist"), track.optionalText("album"), track.positiveLong("durationMs")),
                reason,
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
