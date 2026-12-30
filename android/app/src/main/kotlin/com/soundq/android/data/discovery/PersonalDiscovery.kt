package com.soundq.android.data.discovery

import com.soundq.android.data.AccountScope
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.SoundQApi
import com.soundq.android.data.TrackId
import com.soundq.android.data.catalog.canonicalMembershipId
import com.soundq.android.data.taste.TasteSong
import kotlinx.serialization.json.*
import java.time.Instant
import java.time.LocalDate
import java.time.OffsetDateTime

internal class TasteProfile(
    val revision: String, val songCount: Int, val artistCount: Int,
    val samples: List<TasteSong>, val onlineArtistCount: Int, val canMatch: Boolean,
)

internal enum class PicksStatus { NoProfile, NoCatalog, Empty, Pending, Cooldown, Ready }
internal class PersonalPicks(val status: PicksStatus, val online: Boolean,
    val songs: List<CatalogEntry>, val releases: List<CatalogEntry>, val indexAsOf: Instant?) {
    val metadataOnly get() = online || indexAsOf != null
}

private val indexTimestamp = Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:[.][0-9]{1,9})?(?:Z|[+]00:00)""")
private val indexEntryFields = setOf("kind", "mbid", "title", "artist", "artistMbids", "album", "albumMbid",
    "version", "durationMs", "releaseDate", "canSave", "reason")

internal class LibraryStarter(val id: TrackId, val title: String, val artist: String)

internal class PersonalDiscovery(private val api: SoundQApi) {
    private val profilePath = "/me/discovery/taste"

    fun profile(scope: AccountScope, calls: DiscoveryCalls, valid: () -> Boolean) =
        summary(api.tasteExchange(scope, profilePath, null, calls, valid))

    fun starters(scope: AccountScope, calls: DiscoveryCalls, valid: () -> Boolean): List<LibraryStarter> {
        val response = api.tasteExchange(scope, "/me/discovery/starters", null, calls, valid)
        return parse {
            require(response.keys == setOf("tracks"))
            val seen = mutableSetOf<TrackId>()
            response.getValue("tracks").jsonArray.also { require(it.size <= 10) }.map {
                val row = it.jsonObject
                require(row.keys == setOf("id", "title", "artist"))
                val id = TrackId(row.getValue("id").jsonPrimitive.let { value -> require(!value.isString); value.long })
                require(seen.add(id))
                LibraryStarter(id, row.text("title", 2000), row.text("artist", 2000))
            }
        }
    }

    fun replace(scope: AccountScope, before: TasteProfile, songs: List<TasteSong>, calls: DiscoveryCalls,
        valid: () -> Boolean): TasteProfile {
        require(songs.size in 1..2048)
        val body = buildJsonObject {
            put("revision", before.revision)
            putJsonArray("songs") {
                songs.forEach { song -> addJsonObject {
                    put("artist", song.artist)
                    put("title", song.title)
                    put("weight", song.weight)
                } }
            }
        }
        val after = summary(api.tasteExchange(scope, profilePath, body, calls, valid))
        return parse {
            require(after.songCount == songs.size && after.samples.all { it in songs })
            require(after.onlineArtistCount == 0 || after.revision == before.revision && before.onlineArtistCount == after.onlineArtistCount)
            after
        }
    }

    fun remove(scope: AccountScope, before: TasteProfile, calls: DiscoveryCalls, valid: () -> Boolean): TasteProfile {
        require(before.songCount > 0)
        val body = buildJsonObject { put("revision", before.revision); put("remove", true) }
        val after = summary(api.tasteExchange(scope, profilePath, body, calls, valid))
        return parse {
            require(after.songCount == 0 && after.revision != before.revision && after.revision != "none")
            after
        }
    }

    fun match(scope: AccountScope, before: TasteProfile, enabled: Boolean, calls: DiscoveryCalls,
        valid: () -> Boolean): TasteProfile {
        require(before.canMatch || !enabled && before.onlineArtistCount > 0)
        val body = buildJsonObject { put("revision", before.revision); put("enabled", enabled) }
        val after = summary(api.tasteExchange(scope, "$profilePath/match", body, calls, valid))
        return parse {
            require(after.songCount == before.songCount && after.artistCount == before.artistCount && after.samples == before.samples)
            require(enabled || after.onlineArtistCount == 0 && after.revision != before.revision)
            require(after.onlineArtistCount == before.onlineArtistCount || after.revision != before.revision)
            after
        }
    }

    fun picks(scope: AccountScope, calls: DiscoveryCalls, valid: () -> Boolean): PersonalPicks {
        val response = api.tasteExchange(scope, "/me/discovery/picks", null, calls, valid)
        return parse {
            val source = response.text("source")
            val online = source == "musicbrainz"
            require(("indexAsOf" in response) == (source == "index"))
            val indexAsOf = if (source == "index") {
                val stamp = response.text("indexAsOf")
                require(indexTimestamp.matches(stamp))
                OffsetDateTime.parse(stamp).toInstant()
            } else null
            val status = when (response.text("status")) {
                "no_profile" -> PicksStatus.NoProfile
                "no_catalog" -> PicksStatus.NoCatalog
                "empty" -> PicksStatus.Empty
                "pending" -> PicksStatus.Pending
                "cooldown" -> PicksStatus.Cooldown
                "ready" -> PicksStatus.Ready
                else -> error("Unknown picks status")
            }
            response.revision(allowNone = status == PicksStatus.NoProfile)
            when (status) {
                PicksStatus.NoProfile, PicksStatus.NoCatalog -> require(source == "none")
                PicksStatus.Pending, PicksStatus.Cooldown -> require(online)
                PicksStatus.Empty -> require(online || source == "catalog")
                PicksStatus.Ready -> require(online || source == "catalog" || indexAsOf != null)
            }
            val seen = mutableSetOf<String>()
            val refs = response["indexRefs"]?.jsonObject?.also { require(indexAsOf != null) }
            fun shelf(key: String) = response.getValue(key).jsonArray.also { require(it.size <= 20) }.map {
                val row = it.jsonObject
                require("indexRef" !in row)
                if (indexAsOf != null) require(row.keys.all { field -> field in indexEntryFields })
                val entry = MusicCatalogJson.entry(row, refs?.let { IndexRef(it.text(row.text("mbid"), 81)) })
                require(entry.kind == DiscoveryResultType.Song && entry.trackId == null && seen.add(entry.mbid))
                if (source != "catalog") require(entry.sourceId == null && !entry.canSave)
                if (key == "releases") LocalDate.parse(entry.releaseDate)
                entry
            }
            val songs = shelf("songs")
            val releases = shelf("releases")
            if (refs != null) require(refs.keys == seen)
            require((status == PicksStatus.Ready) == seen.isNotEmpty())
            PersonalPicks(status, online, songs, releases, indexAsOf)
        }
    }

    private fun summary(o: JsonObject) = parse {
        val songs = o.number("songCount", 0..2048)
        val artists = o.number("artistCount", (if (songs == 0) 0 else 1)..songs)
        val revision = o.revision(allowNone = songs == 0)
        val samples = o.getValue("samples").jsonArray.also { require(it.size == minOf(3, artists)) }.map {
            val row = it.jsonObject
            TasteSong(row.text("artist", 160), row.text("title", 240), row.number("weight", 1..100))
        }
        val online = o.number("onlineArtistCount", 0..samples.size)
        val canMatch = o.getValue("canMatch").jsonPrimitive.let { require(!it.isString); it.boolean }
        require(!canMatch || songs > 0 && online == 0)
        TasteProfile(revision, songs, artists, samples, online, canMatch)
    }

    private fun JsonObject.revision(allowNone: Boolean) = text("revision").also {
        if (!allowNone || it != "none") canonicalMembershipId(it)
    }
    private fun JsonObject.text(key: String, bytes: Int = 64) = getValue(key).jsonPrimitive.let {
        require(it.isString && it.content.isNotBlank() && it.content.none(Char::isISOControl) &&
            it.content.encodeToByteArray(throwOnInvalidSequence = true).size <= bytes && "://" !in it.content)
        it.content
    }
    private fun JsonObject.number(key: String, range: IntRange) = getValue(key).jsonPrimitive.let {
        require(!it.isString && it.int in range); it.int
    }
    private inline fun <T> parse(block: () -> T): T = try { block() }
        catch (_: Exception) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
}
