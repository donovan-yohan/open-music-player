package com.soundq.android.data.taste

import java.io.Reader
import java.time.DateTimeException
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.ResolverStyle
import java.util.Locale

private const val grid = """<div class="mdl-grid">"""
private const val outer = """<div class="outer-cell mdl-cell mdl-cell--12-col mdl-shadow--2dp">"""
private const val close = "</div>"
private const val blockLimit = 64 * 1024

// Read the export envelope in order. Never search arbitrary HTML for a watch link.
internal class HistoryHtml(private val input: Reader) {
    private val buffer = StringBuilder()
    private var remaining = MIB

    private fun next(): Char {
        val c = input.read()
        require(c >= 0)
        // The strict UTF-8 decoder emits a surrogate pair for each four-byte scalar.
        remaining -= when {
            c <= 0x7f -> 1
            c <= 0x7ff || c in 0xd800..0xdfff -> 2
            else -> 3
        }
        require(remaining >= 0)
        buffer.append(c.toChar())
        return c.toChar()
    }

    private fun expect(text: String) = text.forEach { require(next() == it) }

    private fun tag(afterText: Boolean = false): String {
        if (afterText) {
            while (next() != '<') { /* cell text */ }
        } else expect("<")
        val start = buffer.lastIndex
        when (next()) {
            '!' -> {
                expect("--")
                while (!buffer.endsWith("-->")) next()
            }
            '<', '>' -> error("Invalid history tag")
            else -> while (next() != '>') require(buffer.last() != '<')
        }
        return buffer.substring(start)
    }

    fun records(consume: (Map<*, *>?) -> Unit) {
        while (next() != '<') require(buffer.last() in " \t\r\n")
        expect("html><head><title>My Activity History</title>")
        when (tag()) {
            """<style type="text/css">""" -> {
                while (next() != '<') { /* ignore CSS */ }
                expect("/style></head>")
            }
            "</head>" -> Unit
            else -> error("Invalid history header")
        }
        expect("<body>$grid")
        while (true) {
            buffer.clear()
            remaining = blockLimit
            val opening = tag()
            if (opening == close) break
            require(opening == outer)
            expect(grid)
            var depth = 2
            while (depth > 0) {
                val token = tag(afterText = true)
                when {
                    token == close -> depth--
                    token == "<div>" || token.startsWith("<div ") -> depth++
                    token.startsWith("<script", ignoreCase = true) -> {
                        while (!buffer.endsWith("</script>", ignoreCase = true)) next()
                    }
                }
            }
            consume(activity(buffer.toString()))
        }
        expect("</body></html>")
        while (true) {
            val c = input.read()
            if (c == -1) return
            require(c.toChar() in " \t\r\n")
        }
    }
}

private val watchCell = Regex(
    """$outer$grid<div class="header-cell mdl-cell mdl-cell--12-col"><p class="mdl-typography--title">(YouTube(?: Music)?)<br></p></div>""" +
        """<div class="content-cell mdl-cell mdl-cell--6-col mdl-typography--body-1">Watched(?: |\u00a0|&nbsp;)""" +
        """<a href="(https://(?:www|music)\.youtube\.com/watch\?v=[A-Za-z0-9_-]{1,64})">([^<]+)</a><br>""" +
        """<a href="https://www\.youtube\.com/channel/UC[A-Za-z0-9_-]{22}">([^<]+)</a><br>([^<]{1,64})<br></div>""" +
        """<div class="content-cell mdl-cell mdl-cell--6-col mdl-typography--body-1 mdl-typography--text-right"></div>""" +
        """<div class="content-cell mdl-cell mdl-cell--12-col mdl-typography--caption"><b>Products:</b><br>&emsp;(YouTube(?: Music)?)<br>""" +
        """<b>Why is this here\?</b><br>&emsp;This activity was saved to your Google Account because the following settings were on:&nbsp;""" +
        """([^<.]{1,64})\.&nbsp;You can control these settings &nbsp;<a href="https://[^"<>\s]+">here</a>\.</div></div></div>"""
)

private fun activity(block: String): Map<*, *>? {
    val (header, url, title, channel, time, product, control) = watchCell.matchEntire(block)?.destructured ?: return null
    return mapOf(
        "header" to header, "titleUrl" to url, "title" to "Watched ${decode(title) ?: return null}",
        "subtitles" to listOf(mapOf("name" to (decode(channel) ?: return null))),
        "time" to (timestamp(time) ?: return null).toString(),
        "products" to listOf(product), "activityControls" to listOf(control),
    )
}

private val entities = mapOf("amp" to 38, "quot" to 34, "lt" to 60, "gt" to 62, "apos" to 39, "nbsp" to 160)
private val entity = Regex("""&([a-z]+|#[0-9]+|#[xX][0-9a-fA-F]+);""")

private fun decode(text: String): String? = buildString {
    var i = 0
    while (i < text.length) {
        if (text[i] != '&') {
            append(text[i++])
            continue
        }
        val match = entity.matchAt(text, i) ?: return null
        val key = match.groupValues[1]
        val code = when {
            key.startsWith("#x", ignoreCase = true) -> key.substring(2).toIntOrNull(16)
            key.startsWith('#') -> key.substring(1).toIntOrNull()
            else -> entities[key]
        } ?: return null
        if (!Character.isValidCodePoint(code) || code in 0xd800..0xdfff) return null
        appendCodePoint(code)
        i = match.range.last + 1
    }
}

private val clock = DateTimeFormatter.ofPattern("MMM d, uuuu, h:mm:ss a", Locale.US).withResolverStyle(ResolverStyle.STRICT)
private val hours = mapOf(
    "UTC" to 0, "GMT" to 0, "EST" to -5, "EDT" to -4, "CST" to -6, "CDT" to -5,
    "MST" to -7, "MDT" to -6, "PST" to -8, "PDT" to -7, "AKST" to -9, "AKDT" to -8, "HST" to -10,
)
private val timeShape = Regex("""[A-Z][a-z]{2} [0-9]{1,2}, [1-9][0-9]{3}, [0-9]{1,2}:[0-9]{2}:[0-9]{2} [AP]M""")
private val offset = Regex("""GMT[+-][0-9]{2}:[0-9]{2}""")

private fun timestamp(text: String): Instant? {
    val zone = text.substringAfterLast(' ')
    return try {
        val fixed = hours[zone]?.let { ZoneOffset.ofHours(it) }
            ?: if (offset.matches(zone)) ZoneOffset.of(zone.drop(3)) else return null
        val local = text.substringBeforeLast(' ').replace('\u202f', ' ')
        if (!timeShape.matches(local)) return null
        LocalDateTime.parse(local, clock).toInstant(fixed)
    } catch (_: DateTimeException) {
        null
    }
}
