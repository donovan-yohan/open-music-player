package com.soundq.android.data.taste

import java.io.BufferedReader
import java.io.IOException
import java.io.InputStream
import java.io.InputStreamReader
import java.text.Normalizer
import java.time.Instant

internal data class TasteSong(val artist: String, val title: String, val weight: Int)
internal data class TasteDraft(val songs: List<TasteSong>, val skipped: Int, val omitted: Int)
internal class ConflictingTakeoutFiles : IOException("Cannot read Takeout data")

internal object TakeoutReader {
    fun read(input: InputStream, now: Instant = Instant.now(), current: () -> Boolean = { true }): TasteDraft {
        try {
            require(current())
            val records = Records(now, current)
            val stream = LimitedInput(input, DOCUMENT_LIMIT, current).buffered()
            stream.mark(2)
            val archive = stream.read() == 'P'.code && stream.read() == 'K'.code
            stream.reset()
            if (archive) TakeoutZip().read(stream, current, records::document)
            else require(records.document(stream))
            return records.finish().also { require(current()) }
        } catch (_: ConflictingTakeoutFiles) {
            throw ConflictingTakeoutFiles()
        } catch (_: Exception) {
            // Decoder, ZIP and provider errors can contain private names or text.
            throw IOException("Cannot read Takeout data")
        }
    }
}

internal const val MIB = 1024 * 1024
internal const val DOCUMENT_LIMIT = 96 * MIB
private const val MAX_SONGS = 2048
private val videoId = Regex("[A-Za-z0-9_-]{1,64}")
// Keep dotted and colon names (will.i.am, NieR:Automata) and the joiners used in Persian and emoji.
private val unsafe = Regex(
    """(?![\u200C\u200D])[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]|//|www\.|https?:|\b[\w-]+\.(?:com|net|org)\b|\bspotify:[a-z]+:\S""",
    RegexOption.IGNORE_CASE,
)
private val spaces = Regex("\\p{Zs}+")
private val missing = setOf("unknown", "unknown artist", "unknown title", "unknown song", "unknown track", "n/a", "null", "deleted video", "private video",
    "ad", "an ad", "advertisement", "an advertisement", "ads", "a video", "unavailable video", "various artists")

internal fun clean(raw: String, bytes: Int): String? {
    if (raw.length > 1024 || '\uFFFD' in raw || unsafe.containsMatchIn(raw)) return null
    val text = spaces.replace(Normalizer.normalize(raw, Normalizer.Form.NFC).trim(), " ")
    return text.takeIf { it.isNotEmpty() && it.toByteArray().size <= bytes && it.lowercase().trim('<', '>', '[', ']', '(', ')', ' ') !in missing }
}

internal class LimitedInput(val source: InputStream, var remaining: Int, val current: () -> Boolean) : InputStream() {
    override fun read(): Int {
        val one = ByteArray(1)
        return if (read(one, 0, 1) < 0) -1 else one[0].toInt() and 255
    }

    override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        require(current())
        val count = source.read(bytes, offset, minOf(length, remaining + 1))
        require(count == -1 || count in 1..remaining)
        if (count > 0) remaining -= count
        return count
    }
}

// Go's taste.Key uses simple per-code-point mappings, not contextual string lowercasing.
internal fun tasteKey(artist: String, title: String) = buildString {
    fun simpleLower(text: String) {
        var at = 0
        while (at < text.length) {
            val code = text.codePointAt(at)
            appendCodePoint(Character.toLowerCase(code))
            at += Character.charCount(code)
        }
    }
    simpleLower(artist)
    append('\u0000')
    simpleLower(title)
}

internal fun rankedDraft(songs: List<TasteSong>, skipped: Int): TasteDraft {
    val ranked = songs.sortedWith(compareByDescending<TasteSong> { it.weight }.thenBy { it.artist }.thenBy { it.title })
    return TasteDraft(ranked.take(MAX_SONGS), skipped, (ranked.size - MAX_SONGS).coerceAtLeast(0))
}

private class Records(val now: Instant, val current: () -> Boolean) {
    private class Song(val artist: String, val title: String, val saved: Boolean) {
        var plays = 0
        var recent = false
        fun weighted(): TasteSong {
            val base = if (saved) 60 else 20
            val weight = base + plays * 4 + if (recent) 4 else 0
            return TasteSong(artist, title, weight.coerceAtMost(100))
        }
    }

    private val songs = mutableMapOf<String, Song>()
    private val library = mutableMapOf<String, Song>()
    private var rows = 0
    private var skipped = 0

    private fun row() = require(++rows <= 100_000 && current())

    private fun song(artist: String, title: String, saved: Boolean): Song {
        val key = tasteKey(artist, title)
        return songs.getOrPut(key) {
            require(songs.size < 25_000)
            Song(artist, title, saved)
        }
    }

    fun finish() = rankedDraft(songs.values.map { it.weighted() }, skipped)

    private val watched = sortedSetOf(compareBy<Pair<String, Instant>> { it.first }.thenBy { it.second })
    private val watchUrl = Regex("""https://((?:www\.|m\.|music\.)?youtube\.com)/watch\?v=([A-Za-z0-9_-]{1,64})(?:&[^\s#]+)?""")
    private val sources = setOf("YouTube", "YouTube Music")

    private val historyFields = setOf("header", "title", "titleUrl", "subtitles", "time", "products", "activityControls", "details")
    private val controls = setOf("YouTube watch history", "YouTube History", "YouTube history")

    private fun watch(record: Map<*, *>): Boolean {
        val header = record["header"] ?: "YouTube"
        val products = (record["products"] ?: emptyList<String>()) as? List<*> ?: return false
        if (header !in sources || products.any { it !in sources }) return false
        if (record.keys.any { it !in historyFields }) return false
        val activityControls = (record["activityControls"] ?: emptyList<String>()) as? List<*> ?: return false
        if (activityControls.any { it !in controls }) return false
        if (record.containsKey("details") && record["details"] != emptyList<Any>()) return false
        val url = record["titleUrl"] as? String ?: return false
        val (host, id) = watchUrl.matchEntire(url)?.destructured ?: return false
        if ("&v=" in url) return false
        val saved = library[id]
        if (saved == null && header != "YouTube Music" && "YouTube Music" !in products && host != "music.youtube.com") return false
        val activity = record["title"] as? String ?: return false
        if (!activity.startsWith("Watched ")) return false
        val title = clean(activity.removePrefix("Watched "), 240) ?: return false
        val subtitle = (record["subtitles"] as? List<*>)?.singleOrNull() as? Map<*, *> ?: return false
        val channel = subtitle["name"] as? String ?: return false
        if (channel.any { it.isISOControl() }) return false
        val artist = clean(channel.trimEnd(' ').removeSuffix(" - Topic"), 160) ?: return false
        val time = record["time"] as? String ?: return false
        if (time.length > 64) return false
        val instant = try { Instant.parse(time) } catch (_: java.time.format.DateTimeParseException) { return false }
        if (instant > now) return false
        if (watched.add(id to instant)) {
            val track = saved ?: song(artist, title, false)
            track.plays++
            if (now.epochSecond - instant.epochSecond <= 90L * 86400) track.recent = true
        }
        return true
    }

    private fun historyRow(record: Map<*, *>?) {
        row()
        if (record == null || !watch(record)) skipped++
    }

    fun document(input: InputStream, name: String? = null): Boolean {
        val reader = InputStreamReader(input, Charsets.UTF_8.newDecoder()).buffered()
        reader.mark(1)
        if (reader.read() != 0xfeff) reader.reset()
        if (name == null || !name.endsWith(".csv")) {
            reader.mark(4098)
            var first = reader.read()
            var padding = 0
            while (first >= 0 && first.toChar() in " \t\r\n") {
                require(++padding <= 4096)
                first = reader.read()
            }
            reader.reset()
            if (first == '<'.code && (name == null || name.endsWith(".html"))) {
                HistoryHtml(reader).records(::historyRow)
                return true
            }
            if (first == '['.code && (name == null || name.endsWith(".json"))) {
                HistoryJson(reader).records(::historyRow)
                return true
            }
            require(name == null)
        }
        val header = reader.csvRow()?.map { it.trim().lowercase() } ?: return false
        val id = header.indexOf("video id")
        val title = header.indexOf("song title")
        if (minOf(id, title, header.indexOf("album title")) < 0) return false
        require(header.distinct().size == header.size)
        val artists = header.indices.filter { header[it].startsWith("artist name ") }
        val columns = if (artists.isEmpty()) listOf(header.indexOf("artist name").also { require(it >= 0) })
        else {
            require("artist name" !in header)
            (1..artists.size).map { number -> header.indexOf("artist name $number").also { require(it >= 0) } }
        }
        while (true) {
            val fields = reader.csvRow() ?: break
            row()
            if (fields.size != header.size) {
                skipped++
                continue
            }
            val key = fields[id].trim()
            val performer = artistCredit(fields, columns)
            val track = clean(fields[title], 240)
            if (!videoId.matches(key) || performer == null || track == null) {
                skipped++
                continue
            }
            val saved = song(performer, track, true)
            val previous = library.put(key, saved)
            require(previous == null || previous === saved)
        }
        return true
    }
}

// Keep a collaboration as one credit. Never turn a guest into another saved song.
private fun artistCredit(fields: List<String>, columns: List<Int>): String? {
    val names = columns.map { fields[it] }.filterNot { it.isBlank() }.map { clean(it, 160) ?: return null }
    return clean(names.joinToString(" & "), 160)
}

private fun BufferedReader.csvRow(): List<String>? {
    var c = read()
    if (c == -1) return null
    val fields = mutableListOf<String>()
    var size = 0
    while (true) {
        val quoted = c == '"'.code
        if (quoted) c = read()
        val field = StringBuilder()
        while (true) {
            if (quoted) {
                require(c >= 0)
                if (c == '"'.code) {
                    c = read()
                    if (c != '"'.code) break
                }
            } else {
                if (c == -1 || c.toChar() in ",\r\n") break
                require(c != '"'.code)
            }
            require(field.length < 4096 && ++size <= 16384)
            field.append(c.toChar())
            c = read()
        }
        require(fields.size < 64)
        fields.add(field.toString())
        when (c) {
            -1, '\n'.code -> return fields
            '\r'.code -> {
                mark(1)
                if (read() != '\n'.code) reset()
                return fields
            }
            ','.code -> c = read()
            else -> throw IOException()
        }
    }
}
