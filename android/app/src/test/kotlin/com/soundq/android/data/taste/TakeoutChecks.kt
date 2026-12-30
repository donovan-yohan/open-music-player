package com.soundq.android.data.taste

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.time.Instant
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** Real spellings that resemble a domain, a link or hidden formatting. */
internal val ordinaryNames = listOf("will.i.am", "Mr.Kitty", "A.CHAL", "re:member", "Music:Response", "NieR:Automata", "Spotify: Live Session",
    "\u0645\u06CC\u200C\u062E\u0648\u0627\u0647\u0645", "\uD83D\uDC68\u200D\uD83D\uDC69\u200D\uD83D\uDC67")

object TakeoutChecks {
    @JvmStatic fun main(args: Array<String>) {
        libraryNormalizesQuotedFieldsAndMergesEquivalentNames()
        numberedArtistColumns()
        historyRejectsNoise()
        historyWeights()
        htmlWeights()
        htmlTextAndTimes()
        htmlNoise()
        htmlBounds()
        damagedText()
        strongestSurvive()
        mixedArchive()
        longHistory()
        hostileArchive()
        additionalNoiseAndCompanionExports()
        boundedInput()
    }

    private fun assertEquals(expected: Any, actual: Any) = check(expected == actual) { "Expected $expected but got $actual" }

    private val now = Instant.parse("2026-12-29T00:00:00Z")
    private val header = "\uFEFFVideo ID,Song Title,Album Title,Artist Name\r\n"
    private val library = header + "abcdefghijk,\"A, \"\"Song\"\"\",\"multi\nline\",  Cafe\u0301   Duo \r\n"
    private fun read(text: String) = TakeoutReader.read(text.byteInputStream(), now)

    fun libraryNormalizesQuotedFieldsAndMergesEquivalentNames() {
        val draft = read(library + "secondVideo,\"a, \"\"song\"\"\",,café duo\n")
        assertEquals(TasteDraft(listOf(TasteSong("Café Duo", "A, \"Song\"", 60)), 0, 0), draft)
        val names = read(header + "vid1,ΟΣ,,İpek\nvid2,οσ,,ipek\n")
        assertEquals(listOf(TasteSong("İpek", "ΟΣ", 60)), names.songs)
    }

    private val watch = """{"header":"YouTube Music","title":"Watched Silver","titleUrl":"https://www.youtube.com/watch?v=abcdefghijk","subtitles":[{"name":"Blue - Topic"}],"time":"2026-12-28T00:00:00Z","products":["YouTube"]}"""
    private val generic = watch.replace("YouTube Music", "YouTube")

    fun numberedArtistColumns() {
        val csv = "Video ID,Song Title,Album Title,Artist Name 2,Artist Name 1,Artist Name 3,Duration\r\n" +
            "abcdefghijk,Silver,,Foam,Blue,,120000\r\n" +
            "ttttttttttt,Dawn,,,Amber,,180000\r\n" +
            "qqqqqqqqqqq,Unsure,,Red,https://private.invalid,,2000\r\n"
        val expected = TasteDraft(listOf(TasteSong("Amber", "Dawn", 60), TasteSong("Blue & Foam", "Silver", 60)), 1, 0)
        assertEquals(expected, read(csv))
        val folder = "music (library and uploads)/music library songs.csv"
        for (root in listOf("Takeout/YouTube and YouTube Music/", "Takeout/", "")) {
            val archive = zip("${root}history/watch-history.json" to "[$generic]", root + folder to csv)
            assertEquals(TasteDraft(listOf(TasteSong("Blue & Foam", "Silver", 68), TasteSong("Amber", "Dawn", 60)), 1, 0),
                TakeoutReader.read(archive.inputStream(), now))
        }
        reject { read(csv.replace("Artist Name 2", "Artist Name")) }
        reject { read(csv.replace("Artist Name 2", "Artist Name 4")) }
    }

    fun historyRejectsNoise() {
        val noise = listOf(generic, watch.replace("Watched", "Searched for"), watch.replace("Silver", "https://private.invalid"),
            watch.replace("Silver", "Unknown"), watch.replace("Blue", ""), watch.replace("Blue - Topic", "Unknown Artist"),
            watch.replace("www.youtube.com", "music.youtube.com.fake"), watch.replace("YouTube Music", "Ads"),
            watch.replace("2026-12-28", "invalid"), watch.replace("watch?v=", "results?search_query="),
            watch.replace("[\"YouTube\"]", "[\"YouTube Music\",\"Ads\"]"),
            watch.dropLast(1) + ""","details":[{"name":"From Google Ads"}]}""",
            watch.replace("Silver", "www.private.invalid"), watch.replace("Silver", "A\\u0000B"),
            watch.replace("Blue - Topic", "Blue\"},{\"name\":\"Other"))
        assertEquals(TasteDraft(emptyList(), noise.size, 0), read(noise.joinToString(",", "[", "]")))
        assertEquals(TasteDraft(emptyList(), 0, 0), read("[]"))
    }

    private val htmlStart = """<html><head><title>My Activity History</title><style type="text/css">CSS</style></head><body><div class="mdl-grid">"""
    private val htmlEnd = "</div></body></html>"
    private val activity = """<div class="outer-cell mdl-cell mdl-cell--12-col mdl-shadow--2dp"><div class="mdl-grid">""" +
        """<div class="header-cell mdl-cell mdl-cell--12-col"><p class="mdl-typography--title">YouTube Music<br></p></div>""" +
        """<div class="content-cell mdl-cell mdl-cell--6-col mdl-typography--body-1">Watched <a href="https://music.youtube.com/watch?v=demo">Sea &amp; Sky</a><br>""" +
        """<a href="https://www.youtube.com/channel/UC1234567890123456789012">Blue - Topic</a><br>Dec 21, 2026, 4:12:37 PM EST<br></div>""" +
        """<div class="content-cell mdl-cell mdl-cell--6-col mdl-typography--body-1 mdl-typography--text-right"></div>""" +
        """<div class="content-cell mdl-cell mdl-cell--12-col mdl-typography--caption"><b>Products:</b><br>&emsp;YouTube<br>""" +
        """<b>Why is this here?</b><br>&emsp;This activity was saved to your Google Account because the following settings were on:&nbsp;""" +
        """YouTube watch history.&nbsp;You can control these settings &nbsp;<a href="https://example.org/">here</a>.</div></div></div>"""

    fun htmlWeights() {
        val ordinary = activity.replace("YouTube Music", "YouTube").replace("music.youtube", "www.youtube")
        val history = "Takeout/YouTube and YouTube Music/history/watch-history.html" to
            (htmlStart + ordinary + ordinary.replace("12:37", "12:38") + htmlEnd)
        val csv = "library.csv" to (header + "demo,Saved,,Group\nother,Other,,Group")
        val expected = TasteDraft(listOf(TasteSong("Group", "Saved", 72), TasteSong("Group", "Other", 60)), 0, 0)
        assertEquals(expected, TakeoutReader.read(zip(history, csv).inputStream(), now))
        assertEquals(TasteDraft(emptyList(), 2, 0), read(history.second))
        val same = activity.replace("4:12:37 PM EST", "9:12:37 PM UTC")
        assertEquals(TasteDraft(listOf(TasteSong("Blue", "Sea & Sky", 28)), 0, 0), read(htmlStart + activity + same + htmlEnd))
        val drive = "Takeout/Drive/history/watch-history.html" to (htmlStart + activity + htmlEnd)
        assertEquals(expected, TakeoutReader.read(zip(csv, drive, history).inputStream(), now))
        reject { TakeoutReader.read(zip(drive, "history.html" to history.second).inputStream(), now) }
        reject { TakeoutReader.read(zip("watch-history.json" to history.second).inputStream(), now) }
        reject { TakeoutReader.read(zip("watch-history.html" to "[$watch]").inputStream(), now) }
        for (other in listOf("watch-history.json" to "[]", "history.json" to "[]", "watch-history.html" to history.second)) {
            reject(conflict = true) { TakeoutReader.read(zip(history, other).inputStream(), now) }
        }
    }

    fun htmlTextAndTimes() {
        val plain = htmlStart.replace("""<style type="text/css">CSS</style>""", "")
        val encoded = activity.replace("Watched ", "Watched&nbsp;").replace("Blue", "Bl&#117;&#x65;")
            .replace("Sea &amp; Sky", "&lt;Sea&gt;&nbsp;&quot;Sky&quot; &apos;&amp;lt;")
        assertEquals(TasteDraft(listOf(TasteSong("Blue", "<Sea> \"Sky\" '&lt;", 28)), 0, 0), read(plain + encoded + htmlEnd))
        val zones = listOf("UTC", "GMT", "GMT+00:00", "EST", "GMT-05:00", "EDT", "CST", "CDT", "MST", "MDT", "PST", "PDT", "AKST", "AKDT", "HST")
        val cells = zones.joinToString("") { activity.replace("Watched ", "Watched ").replace("EST", it) }
        // Same wall time at eight distinct offsets, including UTC.
        assertEquals(TasteDraft(listOf(TasteSong("Blue", "Sea & Sky", 56)), 0, 0), read(htmlStart + cells + htmlEnd))
        val old = activity.replace("2026", "2020")
        assertEquals(TasteDraft(listOf(TasteSong("Blue", "Sea & Sky", 24)), 0, 0), read(htmlStart.replace("CSS", "x".repeat(800_000)) + old + htmlEnd))
    }

    fun htmlNoise() {
        val noise = listOf(
            "Watched" to "Searched for", "Watched" to "<b>Watched</b>", "Watched" to "<!--$activity-->Watched",
            "Watched" to "<script>$activity</script>Watched", "Watched" to "Watched an ad",
            "Products:" to "Details:</b><br>From Google Ads<br><b>Products:", "&emsp;YouTube" to "&emsp;Ads",
            "YouTube watch history" to "YouTube search history", "Blue - Topic" to "", "Blue" to "&#xD800;",
            "Blue" to "A&#0;B", "Blue" to "Unknown Artist", "Sea" to "&external;", "Sea" to "<i>Sea</i>",
            "music.youtube.com" to "music.youtube.com.invalid", "www.youtube.com" to "www.youtube.com.invalid",
            "v=demo" to "v=demo&amp;v=other", "Blue" to "Blue</a><br><a href=\"https://example.org/\">Other",
            "EST" to "XYZ", "EST" to "GMT+25:00", "Dec 21" to "Feb 30", "2026" to "2027", "4:12" to "13:12",
        ).map { (old, new) -> activity.replace(old, new) }
        val text = htmlStart + noise.joinToString("") + activity + htmlEnd
        assertEquals(TasteDraft(listOf(TasteSong("Blue", "Sea & Sky", 28)), noise.size, 0), read(text))
    }

    fun htmlBounds() {
        val full = htmlStart + activity + htmlEnd
        for (bad in listOf(full.dropLast(1), full + "extra", full.replace("My Activity History", "Other"),
            htmlStart + activity.dropLast(6) + htmlEnd, htmlStart + "<script>$activity</script>" + htmlEnd,
            htmlStart + "<!--$activity-->" + htmlEnd, full.replace("CSS", "é".repeat(MIB / 2)),
            full.replace("Sea", "é".repeat(32 * 1024)))) reject { read(bad) }
        reject { TakeoutReader.read(zip("library.csv" to library, "watch-history.html" to full.dropLast(1)).inputStream()) }
        val archive = zip {
            putNextEntry(ZipEntry("history/watch-history.html"))
            write(htmlStart.toByteArray())
            val ignored = activity.replace("Watched", "Visited" + "x".repeat(4096)).toByteArray()
            check(ignored.size * 7000 > 32 * MIB)
            repeat(7000) { write(ignored) }
            write((activity + htmlEnd).toByteArray())
        }
        assertEquals(TasteDraft(listOf(TasteSong("Blue", "Sea & Sky", 28)), 7000, 0),
            TakeoutReader.read(archive.inputStream(), now))
        var checks = 0
        val stream = (htmlStart + activity.repeat(1000) + htmlEnd).byteInputStream()
        reject { TakeoutReader.read(stream, now) { ++checks < 20 } }
        check(checks == 20 && stream.available() > 0)
    }

    fun historyWeights() {
        val old = watch.replace("2026-12-28", "2020-01-01")
        val second = generic.replace("www.youtube", "music.youtube").replace("Silver", "Other").replace("abcdefghijk", "newvideo123")
        val third = generic.replace("[\"YouTube\"]", "[\"YouTube Music\"]").replace("Silver", "Third").replace("abcdefghijk", "third123456").replace("2026-12-28", "2020-01-01")
        assertEquals(listOf(TasteSong("Blue", "Silver", 32), TasteSong("Blue", "Other", 28), TasteSong("Blue", "Third", 24)),
            read("\uFEFF \n[$watch,$old,$watch,$second,$third]").songs)
    }

    private fun reject(conflict: Boolean = false, block: () -> Unit) {
        val failure = runCatching(block).exceptionOrNull()
        check(failure is IOException && failure.cause == null && failure.message == "Cannot read Takeout data")
        check((failure is ConflictingTakeoutFiles) == conflict)
    }

    fun damagedText() {
        listOf("", "not takeout", "{}", "[$watch,]", "[$watch]private", "[$watch", "[{\"x\":invalid}]", "[{\"title\":1,\"title\":2}]",
            "[{\"x\":" + "[".repeat(100) + "]".repeat(100) + "}]", watch.replace("Silver", "x".repeat(4097)).let { "[$it]" },
            library + "id,\"unterminated", header + "id,${"a".repeat(4097)},,x", header + "\n".repeat(100001)).forEach { reject { read(it) } }
        reject { TakeoutReader.read((library.toByteArray() + 0xff.toByte()).inputStream()) }
        reject { TakeoutReader.read(library.byteInputStream(), now) { false } }
        val rows = listOf("x,Unknown,,A", "y,Hi,,<unknown>", "z,Hi,,${"é".repeat(81)}", "a,${"é".repeat(121)},,B", "b,Hi,,A\t", "c,go https://private.invalid,,A")
        assertEquals(TasteDraft(emptyList(), rows.size, 0), read(header + rows.joinToString("\n")))
        assertEquals(TasteDraft(emptyList(), 1, 0), read(header + "broken,Silver,,Be\uFFFDll"))
        for (name in ordinaryNames) {
            val song = read(header + "id,$name,,$name").songs.single()
            assertEquals(name to name, song.artist to song.title)
        }
    }

    private fun zip(vararg entries: Pair<String, String>, extra: ZipOutputStream.() -> Unit = {}): ByteArray {
        val out = ByteArrayOutputStream()
        ZipOutputStream(out).use { zip ->
            entries.forEach { (name, text) ->
                zip.putNextEntry(ZipEntry(name))
                zip.write(text.toByteArray())
                zip.closeEntry()
            }
            zip.extra()
        }
        return out.toByteArray()
    }

    fun strongestSurvive() {
        val many = header + (0..2049).joinToString("\n") { "id$it,T$it,,A" }
        val result = read(many)
        assertEquals(2048, result.songs.size)
        assertEquals(2, result.omitted)
        assertEquals(result.songs.map { it.title }.sorted(), result.songs.map { it.title })
        val plays = (1..50).joinToString(",", "[", "]") { generic.replace("abcdefghijk", "id999").replace("00:00:00", "00:00:${it.toString().padStart(2, '0')}") }
        val draft = TakeoutReader.read(zip("watch-history.json" to plays, "library.csv" to many).inputStream(), now)
        assertEquals(TasteSong("A", "T999", 100), draft.songs.first())
        assertEquals(2, draft.omitted)

        val repeats = (10..20).joinToString(",", "[", "]") {
            watch.replace("2026", "2020").replace("00:00:00", "00:00:$it")
        }
        val history = TakeoutReader.read(zip("watch-history.json" to repeats, "library.csv" to many).inputStream(), now)
        assertEquals(TasteSong("Blue", "Silver", 64), history.songs.first())
        assertEquals(2048, history.songs.size)
        assertEquals(3, history.omitted)
    }

    fun mixedArchive() {
        val history = "Takeout/YouTube and YouTube Music/history/watch-history.json" to "[$generic,$watch,${generic.replace("abcdefghijk", "other")}]"
        val csv = "Takeout/YouTube and YouTube Music/music-library-songs.csv" to library
        val noise = "search-history.json" to "[${watch.replace("Silver", "Private")}]"
        val expected = TasteDraft(listOf(TasteSong("Café Duo", "A, \"Song\"", 68)), 1, 0)
        val unrelated = "Takeout/Drive/music-library-songs.csv" to (header + "notmusic,Private note,,Not a song")
        val otherHistory = "Takeout/Other/history.json" to "[${watch.replace("abcdefghijk", "other").replace("Silver", "Secret")}]"
        listOf(zip(history, noise, csv), zip(csv, "subscriptions.csv" to "unrelated", history),
            zip(unrelated, otherHistory, csv, history),
            zip("history/watch-history.json" to history.second, "music-library-songs/music-library-songs.csv" to library)).forEach {
            assertEquals(expected, TakeoutReader.read(it.inputStream(), now))
        }
        reject { TakeoutReader.read(zip(unrelated, otherHistory).inputStream(), now) }
        reject(conflict = true) { TakeoutReader.read(zip(csv, "library.csv" to (header + "other,Private,,Other")).inputStream(), now) }
        reject(conflict = true) { TakeoutReader.read(zip(history, "history.json" to "[$watch]").inputStream(), now) }
    }

    fun longHistory() {
        // A long mixed export can exceed 32 MiB even when very few rows are music.
        val other = (generic.replace("Silver", "x".repeat(1800)) + ",").toByteArray()
        val archive = zip {
            putNextEntry(ZipEntry("history/watch-history.json"))
            write('['.code)
            repeat(18_000) { write(other) }
            write("$watch]".toByteArray())
        }
        check(other.size * 18_000 > 32 * MIB)
        assertEquals(TasteDraft(listOf(TasteSong("Blue", "Silver", 28)), 18_000, 0),
            TakeoutReader.read(archive.inputStream(), now))
    }

    fun hostileArchive() {
        val valid = zip("library.csv" to library)
        val damaged = valid.clone().apply { this[45] = (this[45].toInt() xor 1).toByte() }
        listOf(valid.copyOf(valid.size - 1), valid + 0, damaged, zip("../library.csv" to library),
            zip("misc.bin" to "ignored"), zip("library.csv" to library, "watch-history.json" to "["),
            zip("library.csv" to library) { repeat(512) { putNextEntry(ZipEntry("$it.bin")); closeEntry() } },
            zip("library.csv" to library) {
                putNextEntry(ZipEntry("ignored.bin"))
                val zeros = ByteArray(8192)
                repeat(4097) { write(zeros) }
            }).forEach { reject { TakeoutReader.read(it.inputStream()) } }
        var checks = 0
        reject { TakeoutReader.read(valid.inputStream(), now) { ++checks < 4 } }
        assertEquals(4, checks)
    }

    fun additionalNoiseAndCompanionExports() {
        val noise = listOf(watch.replace("Silver", "an ad"), watch.replace("Silver", "an advertisement"),
            watch.replace("Silver", "[Deleted video]"), watch.replace("Silver", "//127.0.0.1/path"),
            watch.replace("Silver", "(unknown)"), watch.replace("Blue - Topic", "Unknown Artist - Topic  "),
            watch.dropLast(1) + ""","activityControls":["YouTube search history"]}""")
        assertEquals(TasteDraft(emptyList(), noise.size, 0), read(noise.joinToString(",", "[", "]")))
        val archive = zip("music-library-albums.csv" to "Album Title,Artist Name\nAlbum,Not A Song", "music-library-songs.csv" to library)
        assertEquals(read(library), TakeoutReader.read(archive.inputStream(), now))
    }

    fun boundedInput() {
        var count = 0
        val infinite = object : java.io.InputStream() {
            override fun read(): Int = error("bulk reads only")
            override fun read(b: ByteArray, off: Int, len: Int): Int {
                check(count <= 17 * 1024 * 1024)
                if (count == 0) { b[off] = 80; b[off + 1] = 75 }
                count += len
                return len
            }
        }
        reject { TakeoutReader.read(infinite) }
        check(count in 16 * 1024 * 1024..17 * 1024 * 1024)
        val falseSize = zip("library.csv" to library, "ignored.bin" to "x".repeat(100000))
        val central = falseSize.size - 22 - 46 - "ignored.bin".length
        java.nio.ByteBuffer.wrap(falseSize).order(java.nio.ByteOrder.LITTLE_ENDIAN).putInt(central + 24, 1)
        reject { TakeoutReader.read(falseSize.inputStream()) }
    }
}
