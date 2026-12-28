package com.soundq.android.data.podcast

import com.soundq.android.data.AccountScope
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.SoundQApi
import com.soundq.android.data.connect.FeatureFailure
import com.soundq.android.data.deviceaudio.ContentRevision
import com.soundq.android.data.discovery.DiscoveryCalls
import kotlinx.serialization.json.*
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.time.LocalDate

internal const val MAX_EPISODE_BYTES = 2L * 1024 * 1024 * 1024
internal val episodeId = Regex("[0-9a-f]{64}")
private const val PAGE_SIZE = 20

internal enum class EpisodeFormat(val mime: String, val extension: String) {
    Mp3("audio/mpeg", "mp3"), M4a("audio/mp4", "m4a"), Ogg("audio/ogg", "ogg")
}

/** The server owns all publisher URLs. A search result is not a music source or playback grant. */
internal class PodcastEpisode(
    val id: String, val title: String, val show: String, val date: LocalDate?, val format: EpisodeFormat,
    val durationMs: Long?, val sizeBytes: Long?, val summary: String?, val hasArtwork: Boolean,
) {
    init { require(id.matches(episodeId)) }
}

internal class PodcastPage(
    val enabled: Boolean, val partial: Boolean = false, val period: String? = null,
    val episodes: List<PodcastEpisode> = emptyList(), val next: Int? = null, val showMatch: Boolean = false,
) {
    fun append(page: PodcastPage): PodcastPage {
        if (!page.enabled || page.period != period) return page
        return PodcastPage(true, partial || page.partial, period, (episodes + page.episodes).distinctBy { it.id }, page.next, showMatch)
    }
}

private fun JsonObject.string(key: String, max: Int = 1024): String = getValue(key).jsonPrimitive.let {
    require(it.isString && it.content.length <= max && it.content.none(Char::isISOControl))
    it.content
}
private fun JsonObject.flag(key: String) = getValue(key).jsonPrimitive.let { require(!it.isString); it.boolean }
private fun JsonObject.positive(key: String) = get(key)?.jsonPrimitive?.let { require(!it.isString); it.long.also { n -> require(n > 0) } }

internal fun SoundQApi.podcasts(scope: AccountScope, query: String, offset: Int, calls: DiscoveryCalls,
    current: () -> Boolean): PodcastPage {
    val text = query.trim()
    require(offset in 0..100_000 && text.codePointCount(0, text.length) <= 160)
    val args = session.endpoint.base.newBuilder().apply {
        if (text.isNotEmpty()) addQueryParameter("q", text)
        addQueryParameter("offset", offset.toString())
        addQueryParameter("limit", PAGE_SIZE.toString())
    }.build().encodedQuery!!
    val body = try { podcastPageBody(scope, args, calls, current) }
    catch (e: FeatureFailure) {
        if (e.status == 404) return PodcastPage(false) // Older servers have no feed reader.
        throw SafeFailure(SafeFailure.Reason.ServiceUnavailable)
    }
    return try {
        val enabled = body.flag("enabled")
        val more = body.flag("hasMore")
        val rows = body.getValue("results").jsonArray
        require(rows.size <= PAGE_SIZE && (!more || rows.isNotEmpty()) && (enabled || rows.isEmpty()))
        val episodes = rows.map { element ->
            with(element.jsonObject) {
                PodcastEpisode(string("id"), string("title").also { require(it.isNotBlank()) },
                    string("show").also { require(it.isNotBlank()) }, string("date", 10).takeIf { it.isNotEmpty() }?.let(LocalDate::parse),
                    EpisodeFormat.entries.single { it.mime == string("mediaType", 40) }, positive("durationMs"),
                    positive("sizeBytes"), get("summary")?.let { string("summary", 512) }, flag("hasArtwork"))
            }
        }
        require(episodes.map { it.id }.distinct().size == episodes.size)
        PodcastPage(enabled, body.flag("partial"), body["period"]?.let { body.string("period", 32) },
            episodes, if (more) offset + rows.size else null, body["showMatch"]?.let { body.flag("showMatch") } ?: false)
    } catch (_: Exception) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
}

internal fun episodeFileName(title: String, format: EpisodeFormat): String {
    val safe = title.replace(Regex("""[\\/:*?"<>|\p{Cc}\p{Cf}]"""), " ").trim(' ', '.')
    // Leave room for the extension, MediaStore's pending prefix and duplicate suffix.
    val name = buildString {
        var bytes = 0
        for (cp in safe.codePoints().toArray()) {
            bytes += when { cp < 128 -> 1; cp < 2048 -> 2; cp < 65536 -> 3; else -> 4 }
            if (bytes > 188) break
            appendCodePoint(cp)
        }
    }.trimEnd(' ', '.').ifBlank { "Episode" }
    return "$name.${format.extension}"
}

/** A bounded stream into a pending file. A completed HTTP read, not a feed's estimate, proves its extent. */
internal fun copyEpisode(input: InputStream, length: Long, output: OutputStream, current: () -> Boolean,
    progress: (Int) -> Unit): ContentRevision {
    require(length in 1..MAX_EPISODE_BYTES)
    val digest = MessageDigest.getInstance("SHA-256")
    val buffer = ByteArray(64 * 1024)
    var total = 0L
    var last = 0
    while (total < length) {
        check(current())
        val count = input.read(buffer, 0, minOf(buffer.size.toLong(), length - total).toInt())
        check(count > 0 && current())
        output.write(buffer, 0, count)
        digest.update(buffer, 0, count)
        total += count
        val percent = (100 * total / length).toInt()
        if (percent != last && percent < 100) { progress(percent); last = percent }
    }
    check(input.read() == -1 && current())
    output.flush()
    progress(100)
    return ContentRevision(digest.digest().joinToString("") { "%02x".format(it) }, total)
}
