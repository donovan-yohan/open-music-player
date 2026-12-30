package com.soundq.android.data.taste

import java.io.IOException
import java.io.InputStream
import java.io.InputStreamReader
import java.time.DateTimeException
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.ResolverStyle
import java.util.Locale

internal object SpotifyReader {
    fun read(
        files: List<() -> InputStream>,
        now: Instant = Instant.now(),
        current: () -> Boolean = { true },
    ): TasteDraft {
        try {
            require(files.size in 1..64)
            val selection = SpotifySelection(now, current)
            for (open in files) {
                require(current())
                open().use { selection.read(it) }
            }
            return selection.finish().also { require(current()) }
        } catch (_: ConflictingTakeoutFiles) {
            throw ConflictingTakeoutFiles()
        } catch (_: Exception) {
            // Even open/close and decoding failures may contain private data.
            throw IOException("Cannot read Takeout data")
        }
    }
}

private enum class Export(val artist: String, val title: String, val fields: Set<String>) {
    LIBRARY("artist", "track", setOf("artist", "track", "uri")),
    STANDARD("artistName", "trackName", setOf("endTime", "artistName", "trackName", "msPlayed")),
    EXTENDED("master_metadata_album_artist_name", "master_metadata_track_name", setOf(
        "ts", "master_metadata_album_artist_name", "master_metadata_track_name", "ms_played", "spotify_track_uri",
    )),
}

private val folderNames = setOf("spotify account data", "spotify extended streaming history", "mydata")
private val standardName = Regex("""streaminghistory(?:_music_)?[0-9]+\.json""")
private val extendedName = Regex("""(?:endsong_[0-9]+|streaming_history_audio_(?:[0-9]+|[0-9]{4}(?:-[0-9]{4})?(?:_[0-9]+)?))\.json""")

private fun export(path: String): Export? {
    if ('/' in path && path.substringBefore('/') !in folderNames) return null
    val name = path.substringAfter('/')
    return when {
        name == "yourlibrary.json" -> Export.LIBRARY
        standardName.matches(name) -> Export.STANDARD
        extendedName.matches(name) -> Export.EXTENDED
        else -> null
    }
}

private val trackUri = Regex("spotify:track:[A-Za-z0-9]{22}")
private val scheme = Regex("""(?i)spotify:|(?:^|\s)[a-z][a-z0-9+.\-]*:[^\s]""")
private val standardTime = DateTimeFormatter.ofPattern("uuuu-MM-dd HH:mm", Locale.ROOT).withResolverStyle(ResolverStyle.STRICT)
private val extendedTime = Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|\+00:00)""")

private fun endInstant(value: Any?, extended: Boolean): Instant? {
    if (value !is String || value.startsWith("0000")) return null
    return try {
        val time = if (extended) {
            if (!extendedTime.matches(value)) return null
            LocalDateTime.parse(value.substringBefore('Z').substringBefore('+'))
        } else {
            if (value.length != 16) return null
            LocalDateTime.parse(value, standardTime)
        }
        time.toInstant(ZoneOffset.UTC)
    } catch (_: DateTimeException) {
        null
    }
}

private fun credit(value: Any?, bytes: Int): String? {
    val text = clean(value as? String ?: return null, bytes) ?: return null
    return text.takeUnless { scheme.containsMatchIn(it) }
}

private val privacy = setOf(
    "incognito_mode", "incognitoMode", "incognito", "private_session", "privateSession", "private", "isPrivate",
    "is_private", "isPrivateSession", "is_private_session", "private_mode", "privateMode",
)
private val nonMusic = setOf(
    "episode_name", "episode_show_name", "spotify_episode_uri", "episodeName", "showName", "episodeUri",
    "audiobook_title", "audiobook_uri", "audiobook_chapter_uri", "audiobook_chapter_title", "spotify_audiobook_uri",
    "audiobookTitle", "chapterName", "spotify_ad_uri", "ad_id", "videoName", "episode", "podcastName",
    "spotify_audiobook_chapter_uri", "audiobook_chapter_name", "spotify_video_uri",
)

private fun musicOnly(row: Map<*, *>): Boolean {
    for ((key, value) in row) {
        when (key) {
            "skipped", "isSkipped", "is_skipped" -> if (value != false && value !== HistoryJson.JsonNull) return false
            in privacy -> if (value != false) return false
            in nonMusic -> if (value !== HistoryJson.JsonNull) return false
            "isLocal", "is_local", "isAd", "is_ad", "isEpisode", "isPodcast", "isAudiobook" -> if (value != false) return false
            "type", "media_type", "mediaType" -> if (value != "track" && value != "music") return false
        }
    }
    return true
}

private class SpotifySelection(private val now: Instant, private val current: () -> Boolean) {
    private class Plays {
        var spelling: String? = null
        var count = 0
        var recent = false
    }

    private class Song {
        var saved: String? = null
        val standard = Plays()
        val extended = Plays()
    }

    private val songs = HashMap<String, Song>()
    private val seen = HashSet<Pair<Plays, Instant>>()
    private val recentSince = now.minusSeconds(90L * 86400)
    private var hasLibrary = false
    private var hasExtended = false
    private var hasStandard = false
    private var extendedEvidence = false
    private var username: String? = null
    private var rows = 0
    private var members = 0
    private var sourceLeft = 192 * MIB
    private var expandedLeft = 192 * MIB

    fun read(input: InputStream) {
        val source = LimitedInput(input, sourceLeft, current)
        val stream = source.buffered()
        stream.mark(2)
        val archive = stream.read() == 'P'.code && stream.read() == 'K'.code
        stream.reset()
        if (archive) {
            TakeoutZip().readSelected(stream, current, { path -> path.takeIf { export(it) != null } }, { _, count, bytes ->
                members += count
                expandedLeft -= bytes
                require(members <= 512 && expandedLeft >= 0)
            }) { member, path -> document(member, requireNotNull(export(path))) }
        } else {
            val loose = LimitedInput(stream, expandedLeft, current)
            document(loose, null)
            expandedLeft = loose.remaining
        }
        sourceLeft = source.remaining
    }

    private fun document(input: InputStream, expected: Export?) {
        val reader = InputStreamReader(input, Charsets.UTF_8.newDecoder()).buffered()
        reader.mark(1)
        if (reader.read() != 0xfeff) reader.reset()
        var shape: Export? = null
        val initialRows = rows
        val isLibrary = HistoryJson(reader, typed = true).musicRows { library, row ->
            require(++rows <= 250_000 && current())
            if (row == null) return@musicRows
            if (!library && "username" in row && row["username"] !== HistoryJson.JsonNull &&
                Export.EXTENDED.fields.any { row.containsKey(it) }) {
                val account = row["username"]
                require(account is String && account.isNotBlank())
                if (username != null && username != account) throw ConflictingTakeoutFiles()
                username = account
            }
            val kind = Export.entries.singleOrNull { candidate ->
                candidate.fields.all { row.containsKey(it) }
            } ?: return@musicRows
            if (Export.entries.any { other -> other != kind && other.fields.any { row.containsKey(it) } }) return@musicRows
            require(library == (kind == Export.LIBRARY) && (expected == null || expected == kind))
            require(shape == null || shape == kind)
            shape = kind
            if (kind == Export.EXTENDED && !extendedEvidence) {
                // Private and skipped rows still establish provenance. Arbitrary values
                // under the right keys cannot displace an entire standard collection.
                extendedEvidence = (row["ms_played"] as? Long)?.let { it >= 0 } == true &&
                    endInstant(row["ts"], true)?.let { it <= now } == true &&
                    (row["spotify_track_uri"] is String || row["spotify_track_uri"] === HistoryJson.JsonNull)
            }
            accept(kind, row)
        }
        // Empty named parts must match their archive path. An empty extended
        // part is not a reason to discard a nonempty standard history.
        if (rows == initialRows && expected != null) {
            require(isLibrary == (expected == Export.LIBRARY))
            if (!isLibrary) return
            shape = Export.LIBRARY
        }
        when (requireNotNull(shape)) {
            Export.LIBRARY -> {
                if (hasLibrary) throw ConflictingTakeoutFiles()
                hasLibrary = true
            }
            Export.STANDARD -> hasStandard = true
            Export.EXTENDED -> hasExtended = true
        }
    }

    private fun accept(kind: Export, row: Map<*, *>) {
        if (!musicOnly(row)) return
        val extended = kind == Export.EXTENDED
        if (kind != Export.STANDARD) {
            val uri = row[if (extended) "spotify_track_uri" else "uri"] as? String ?: return
            if (!trackUri.matches(uri)) return
        }
        val time = if (kind == Export.LIBRARY) null else {
            val duration = row[if (extended) "ms_played" else "msPlayed"] as? Long ?: return
            if (duration < 30_000) return
            val end = endInstant(row[if (extended) "ts" else "endTime"], extended) ?: return
            if (end > now) return
            end
        }
        val artist = credit(row[kind.artist], 160) ?: return
        val title = credit(row[kind.title], 240) ?: return
        val song = songs.getOrPut(tasteKey(artist, title)) {
            require(songs.size < 25_000)
            Song()
        }
        // Neither duplicate order nor an excluded standard row may choose the display credit.
        val spelling = "$artist\u0000$title"
        if (time == null) {
            song.saved = minOf(song.saved ?: spelling, spelling)
        } else {
            val plays = if (extended) song.extended else song.standard
            plays.spelling = minOf(plays.spelling ?: spelling, spelling)
            if (seen.add(plays to time)) {
                plays.count++
                if (time >= recentSince) plays.recent = true
            }
        }
    }

    fun finish(): TasteDraft {
        require(!hasStandard || !hasExtended || extendedEvidence)
        var skipped = rows
        val projected = songs.values.mapNotNull { song ->
            val plays = if (hasExtended) song.extended else song.standard
            val spelling = song.saved ?: plays.spelling ?: return@mapNotNull null
            val base = if (song.saved == null) 20 else 60
            skipped -= plays.count + if (song.saved == null) 0 else 1
            val weight = base + 4 * plays.count + if (plays.recent) 4 else 0
            TasteSong(spelling.substringBefore('\u0000'), spelling.substringAfter('\u0000'), weight.coerceAtMost(100))
        }
        return rankedDraft(projected, skipped)
    }
}
