package com.soundq.android.data.playalong

import com.soundq.android.data.TrackId
import kotlinx.serialization.json.*
import kotlin.math.abs

private val revisionPattern = Regex("[a-f0-9]{64}")
internal fun sourceRevision(value: JsonElement?): String? =
    (value as? JsonPrimitive)?.takeIf { it.isString && revisionPattern.matches(it.content) }?.content

internal data class LyricSpan(val start: Long, val end: Long, val text: String)
internal data class LyricLine(val start: Long, val end: Long, val text: String, val spans: List<LyricSpan>)
internal sealed interface LyricLane {
    data class Ready(val revision: String, val lines: List<LyricLine>) : LyricLane
    enum class State : LyricLane { NotRequested, Loading, Unavailable, NotFound, Instrumental, Retryable, Invalid }
}
internal data class ChordSegment(val start: Long, val end: Long, val symbol: String)
internal sealed interface ChordLane {
    data class Ready(val duration: Long, val segments: List<ChordSegment>) : ChordLane
    data class Busy(val seconds: Int) : ChordLane
    data object Pending : ChordLane
    enum class State : ChordLane { Loading, NotRequested, Failed, Unavailable, ReadFailed, Invalid }
}
internal data class PlayAlongDocument(val lyricsRevision: String?, val lyrics: LyricLane, val chords: ChordLane)
internal class PlayAlongRefusal(val retiredSource: Boolean) : java.io.IOException("Play Along unavailable")

internal object PlayAlongJson {
    private const val MAX_LYRIC_MS = 3_600_000L
    private const val MAX_CHORD_MS = 900_000L
    private val analyzerVersion = Regex("[A-Za-z0-9][A-Za-z0-9._+\\-]{0,63}")
    private val symbol = Regex("N|[A-G][#b]?(m7b5|maj7|m[67]?|[67]|dim|aug)?(/[A-G][#b]?)?")

    fun read(root: JsonObject, track: TrackId, revision: String): PlayAlongDocument {
        require(root.number("track_id", 1, Long.MAX_VALUE) == track.value)
        if (requireNotNull(sourceRevision(root["source_revision"])) != revision) throw PlayAlongRefusal(retiredSource = true)
        // A source with no duration can still report unavailable lanes.
        val duration = root.number("duration_ms", 0, Int.MAX_VALUE.toLong())
        val lyricRevision = sourceRevision(root["lyric_revision"])
        val lyrics = try {
            require(root["lyric_revision"] == null || lyricRevision != null)
            lyrics(root.obj("lyrics"), duration, lyricRevision)
        } catch (_: IllegalArgumentException) { LyricLane.State.Invalid }
        val chords = try { chords(root.obj("chords"), duration) }
            catch (_: IllegalArgumentException) { ChordLane.State.Invalid }
        return PlayAlongDocument(lyricRevision, lyrics, chords)
    }

    /** POST acknowledges admission only. A chart is displayed only from a subsequent bound GET. */
    fun acknowledge(root: JsonObject, code: Int): ChordLane {
        return when (root.text("status", 20)) {
            "pending" -> { require(code == 202 && "chart" !in root); ChordLane.Pending }
            "unavailable" -> { require(code == 200 && "chart" !in root); ChordLane.State.Unavailable }
            "ready" -> { require(code == 200 && chords(root, null) is ChordLane.Ready); ChordLane.State.Loading }
            "failed" -> { require(code == 200 && "chart" !in root); ChordLane.State.Failed }
            "not_requested" -> { require(code == 200 && "chart" !in root); ChordLane.State.ReadFailed }
            else -> throw IllegalArgumentException()
        }
    }

    private fun lyrics(root: JsonObject, duration: Long, revision: String?): LyricLane {
        val state = when (root.text("status", 20)) {
            "not_requested" -> LyricLane.State.NotRequested
            "unavailable" -> LyricLane.State.Unavailable
            "not_found" -> LyricLane.State.NotFound
            "instrumental" -> LyricLane.State.Instrumental
            "retryable" -> LyricLane.State.Retryable
            "ready" -> null
            else -> throw IllegalArgumentException()
        }
        if (state != null) { require("cues" !in root); return state }
        require(revision != null && duration in 1..MAX_LYRIC_MS)
        val cues = root.obj("cues")
        val provider = cues.text("provider", 20)
        val match = cues.text("match", 20)
        require(provider == "amll" && match == "isrc" || provider == "lrclib" && match == "metadata")
        require(cues.text("provider_id", 19).toLongOrNull()?.let { it > 0 } == true)
        require(cues["instrumental"] == null || cues["instrumental"] == JsonPrimitive(false))
        val timed = when(cues.text("timing", 8)) { "word" -> true; "line" -> false; else -> throw IllegalArgumentException() }
        var count = 0
        var priorStart = 0L
        val lines = cues.rows("lines", 512).map { row ->
            val start = row.number("start_ms", priorStart, duration - 1).also { priorStart = it }
            val end = row.number("end_ms", start + 1, duration)
            val text = row.text("text", 2048, lyric = true)
            require(text.isNotBlank())
            var priorSpan = start
            val spans = if (timed) row.rows("words", 160).map { part ->
                require(++count <= 4096)
                val from = part.number("start_ms", priorSpan, end - 1).also { priorSpan = it }
                LyricSpan(from, part.number("end_ms", from + 1, end), part.text("text", 2048, lyric = true))
            }.also { parts ->
                // Current producers preserve segmented text, including meaningful spaces. Leading/
                // trailing untimed whitespace in TTML is retained by the line fallback if present.
                require(parts.joinToString("") { it.text }.trim() == text.trim())
            } else {
                require("words" !in row)
                emptyList()
            }
            LyricLine(start, end, text, spans)
        }
        return LyricLane.Ready(revision, lines)
    }

    private fun chords(root: JsonObject, sourceDuration: Long?): ChordLane {
        val state = when (root.text("status", 20)) {
            "not_requested" -> ChordLane.State.NotRequested
            "pending" -> ChordLane.Pending
            "failed" -> ChordLane.State.Failed
            "unavailable" -> ChordLane.State.Unavailable
            "ready" -> null
            else -> throw IllegalArgumentException()
        }
        if (state != null) { require("chart" !in root); return state }
        val chart = root.obj("chart")
        val duration = chart.number("duration_ms", 1, MAX_CHORD_MS)
        require(sourceDuration == null || sourceDuration in 1..MAX_CHORD_MS && abs(sourceDuration - duration) <= 1000)
        require(chart.text("analyzer", 16) == "chordino" && analyzerVersion.matches(chart.text("analyzer_version", 64)))
        // PublicJSON intentionally omits the worker's internal source digest.
        // The enclosing GET source_revision is the client attachment authority.
        var priorEnd = 0L
        val segments = chart.rows("segments", 3500).map { row ->
            val start = row.number("start_ms", priorEnd, duration - 1)
            val end = row.number("end_ms", start + 1, duration).also { priorEnd = it }
            val name = row.text("symbol", 20).also { require(symbol.matches(it)) }
            ChordSegment(start, end, name)
        }
        return ChordLane.Ready(duration, segments)
    }

    private fun JsonObject.obj(key: String): JsonObject = requireNotNull(this[key] as? JsonObject)
    private fun JsonObject.rows(key: String, max: Int): List<JsonObject> =
        requireNotNull(this[key] as? JsonArray).also { require(it.size in 1..max) }.map { requireNotNull(it as? JsonObject) }
    private fun JsonObject.number(key: String, min: Long, max: Long): Long {
        val value = requireNotNull(this[key] as? JsonPrimitive)
        val number = value.content.toLongOrNull()
        require(!value.isString && number != null && number in min..max && number.toString() == value.content)
        return number
    }
    private fun JsonObject.text(key: String, max: Int, lyric: Boolean = false): String {
        val value = requireNotNull(this[key] as? JsonPrimitive)
        val text = value.content
        require(value.isString && text.length in 1..max && text.encodeToByteArray().size <= max)
        require(text.none { it.isISOControl() && (!lyric || it != '\n' && it != '\t') })
        return text
    }
}

/** Passive GETs never supply lyrics. Retention requires the exact independent lyric revision. */
internal fun retainLyrics(accepted: LyricLane, observed: PlayAlongDocument): LyricLane = when {
    observed.lyrics == LyricLane.State.Unavailable -> LyricLane.State.Unavailable
    accepted == LyricLane.State.Unavailable && observed.lyrics == LyricLane.State.NotRequested && observed.lyricsRevision != null ->
        LyricLane.State.Retryable
    accepted !is LyricLane.Ready -> accepted
    observed.lyrics == LyricLane.State.NotRequested && observed.lyricsRevision == accepted.revision -> accepted
    else -> LyricLane.State.Retryable
}

internal fun activeLyric(lines: List<LyricLine>, at: Long): Int = lines.indexOfLast { at >= it.start && at < it.end }
internal data class ChordNowNext(val now: String?, val next: String?)
internal fun ChordLane.Ready.at(position: Long): ChordNowNext {
    if (position >= duration) return ChordNowNext(null, null)
    // Binary search the end of the current/gap interval and show the next genuine chord.
    val index = segments.binarySearchBy(position + 1) { it.end }.let { if (it >= 0) it else -it - 1 }
    val now = segments.getOrNull(index)?.takeIf { position >= it.start }
    val next = segments.asSequence().drop(if (now == null) index else index + 1).firstOrNull { it.symbol != "N" }
    return ChordNowNext(now?.symbol?.takeUnless { it == "N" }, next?.symbol)
}
