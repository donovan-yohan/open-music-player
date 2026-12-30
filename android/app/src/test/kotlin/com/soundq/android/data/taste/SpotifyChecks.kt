package com.soundq.android.data.taste

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.time.Instant
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

object SpotifyChecks {
    private val now = Instant.parse("2026-12-15T12:00:00Z")
    private const val uri = "spotify:track:1234567890ABCDEFGHIJKL"
    private const val save = """{"artist":"İpek","track":"Café Duo","uri":"$uri"}"""
    private const val library = """{"tracks":[$save]}"""
    private const val standard = """{"artistName":"ipek","trackName":"Café Duo","endTime":"2026-12-15 12:00","msPlayed":30000}"""
    private const val recent = "2026-12-15T12:00:00Z"

    private fun play(title: String, time: String = recent, extra: String = "") =
        """{"ts":"$time","master_metadata_album_artist_name":"ipek","master_metadata_track_name":"$title","ms_played":30000,"spotify_track_uri":"$uri"$extra}"""

    private fun read(vararg docs: String) = SpotifyReader.read(docs.map { { it.byteInputStream() } }, now)
    private fun readBytes(vararg docs: ByteArray) = SpotifyReader.read(docs.map { { it.inputStream() } }, now)
    private fun zip(vararg entries: Pair<String, String>): ByteArray {
        val output = ByteArrayOutputStream()
        ZipOutputStream(output).use { zip ->
            for ((name, text) in entries) {
                zip.putNextEntry(ZipEntry(name))
                zip.write(text.toByteArray())
                zip.closeEntry()
            }
        }
        return output.toByteArray()
    }

    private fun rejects(conflict: Boolean = false, operation: () -> Unit) {
        try {
            operation()
            error("Accepted invalid selection")
        } catch (e: IOException) {
            check((e is ConflictingTakeoutFiles) == conflict)
            check(e.message == "Cannot read Takeout data" && e.cause == null && e.suppressed.isEmpty())
        }
    }

    @JvmStatic fun main(args: Array<String>) {
        projectionAndPrecedence()
        strictEvidence()
        documentsAndAccounts()
        archivePaths()
        limitsAndCancellation()
        ranking()
    }

    private fun projectionAndPrecedence() {
        val saveOnly = TasteDraft(listOf(TasteSong("İpek", "Café Duo", 60)), 0, 0)
        check(read(library) == saveOnly)
        val unrelated = List(1200) { save }.joinToString(",")
        check(read("""{"albums":[$unrelated],"tracks":[$save,$save],"episodes":[$unrelated]}""") == saveOnly.copy(skipped = 1))
        check(read("[$standard]", library).songs.single() == TasteSong("İpek", "Café Duo", 68))
        val private = play("Hidden", extra = """, "incognito_mode": true""")
        val ordinary = "[$standard,${standard.replace("Café Duo", "Hidden")}]"
        val first = "[${play("Cafe\\u0301   Duo")},$private,${play("Old", "2025-01-01T12:00:00Z")}]"
        val duplicate = play("café duo", "2026-12-15T12:00:00.000+00:00")
        val newPlay = play("New", extra = """, "skipped": null, "episode_name":null, "platform":"ignored"""")
        val second = "[$duplicate,$newPlay]"
        val expected = TasteDraft(listOf(TasteSong("İpek", "Café Duo", 68), TasteSong("ipek", "New", 28), TasteSong("ipek", "Old", 24)), 4, 0)
        check(read(ordinary, first, library, second) == expected)
        check(read(second, library, first, ordinary) == expected)
        check(read(ordinary, "[$private]") == TasteDraft(emptyList(), 3, 0))
        val boundary = play("B", "2026-09-16T12:00:00Z")
        val earlier = play("A", "2026-09-16T11:59:59.999999999Z")
        check(read("[$boundary,$earlier]").songs == listOf(TasteSong("ipek", "B", 28), TasteSong("ipek", "A", 24)))
        check(read("[${play("ΟΣ")},${play("οσ", "2026-12-15T11:59:59.999999999Z")}]").songs.single() == TasteSong("ipek", "ΟΣ", 32))
    }

    private fun strictEvidence() {
        val invalid = mutableListOf("null", "42", "{}")
        for (extra in listOf(
            "\"isSkipped\":true", "\"is_skipped\":\"false\"", "\"privateMode\":true", "\"showName\":\"Show\"",
            "\"media_type\":\"episode\"", "\"isLocal\":true", "\"spotify_audiobook_chapter_uri\":\"chapter\"",
            "\"skipped\":true", "\"skipped\":0", "\"skipped\":\"false\"", "\"incognito_mode\":null",
            "\"incognito_mode\":true", "\"incognito_mode\":{}", "\"privateSession\":true", "\"episode_show_name\":\"Show\"",
            "\"spotify_episode_uri\":\"episode\"", "\"audiobook_chapter_uri\":\"chapter\"", "\"endTime\":null", "\"is_ad\":true",
        )) invalid += play("Hidden", extra = ",$extra")
        for (duration in listOf("29999", "-1", "true", "null", "30000.0", "3e4", "\"30000\"", "9223372036854775808")) {
            invalid += play("Short").replace("30000", duration)
        }
        for (time in listOf("2026-02-29T00:00:00Z", "2026-12-14T24:00:00Z", "2026-12-15T12:00:00.1Z", "2026-12-14T12:00:00-03:00", "2026-12-15 12:00")) {
            invalid += play("Wrong time", time)
        }
        for (bad in listOf("spotify:ad:x", "spotify:episode:x", "spotify:local:test", uri + "X", uri.dropLast(1) + "_")) {
            invalid += play("Not music").replace(uri, bad)
        }
        for (name in listOf("Unknown Artist", "[null]", "spotify:track:123", "Hear SPOTIFY:album:123", "https://fixture.invalid", "Get it at fixture.com", "A\\nB", "A\\u200eB", "x".repeat(241))) {
            invalid += play(name)
        }
        val valid = play("Song (Live)", extra = """, "incognito_mode":false,"skipped":false,"device":{"private":[1,false]}""")
        check(read((invalid + valid).joinToString(",", "[", "]")) == TasteDraft(listOf(TasteSong("ipek", "Song (Live)", 28)), invalid.size, 0))
        for (name in ordinaryNames) {
            check(read("[${play(name)}]").songs.single().title == name)
            check(read("[${play("Song").replace("ipek", name)}]").songs.single().artist == name)
        }
        val standardBad = listOf("2026-12-15 12:01", "2026-02-29 12:00", "2026-2-02 12:00", recent).map { standard.replace("2026-12-15 12:00", it) } +
            standard.replace("30000", "true") + standard.replace("}", ",\"skipped\":true}")
        check(read(standardBad.joinToString(",", "[", "]")) == TasteDraft(emptyList(), standardBad.size, 0))
        check(read(library.replace(uri, "spotify:local:not-music")) == TasteDraft(emptyList(), 1, 0))
    }

    private fun documentsAndAccounts() {
        val good = play("Good")
        for (bad in listOf(
            "", "[]", "{}", "[{\"artist\":\"A\",\"title\":\"T\"}]", "[{\"ts\":123}]", "[$good,]", "[$good]x", "[$good", "[$good,$standard]",
            "[${play("A", extra = """, "skipped":true, "skipp\u0065d":false""")}]", "[${play("\\uD800")} ]", "{\"tracks\":[],\"tracks\":[$save]}",
            "[${play("A", extra = ",\"x\":" + "[".repeat(17) + "0" + "]".repeat(17))}]", "[${play("x".repeat(4097))}]",
        )) rejects { read("[$standard]", bad) }
        rejects { readBytes("[$good]".toByteArray() + 0xff.toByte()) }
        rejects { read("[$standard]", "[${good.replace("30000", "true")}]") }
        rejects { read("[$standard]", "[${play("Bad", "2026-12-16T00:00:00Z")}]") }
        rejects { read("[$standard]", "[${good.replace("30000", "-1")}]") }
        rejects { read("[$standard]", "[${play("Blank", extra = """, "username":" """")}]") }
        rejects(true) { read(library, library) }
        val a = play("A", extra = """, "username":"alpha"""")
        val b = play("B", extra = """, "username":"beta", "skipped":true""")
        rejects(true) { read("[$a]", "[$b]") }
        rejects(true) { read("[$a,$b]") }
        rejects(true) { read("[$a,{\"username\":\"beta\",\"ts\":null}]") }
        rejects { SpotifyReader.read(listOf({ throw IOException("private path") })) }
    }

    private fun archivePaths() {
        val ordinary = "[$standard]"
        val extended = "[${play("Selected")}]"
        check(readBytes(zip("YourLibrary.json" to """{"tracks":[]}""", "StreamingHistory0.json" to ordinary,
            "endsong_1.json" to "[]")) == read(ordinary))
        rejects { readBytes(zip("YourLibrary.json" to "[]", "StreamingHistory0.json" to ordinary)) }
        rejects { readBytes(zip("endsong_1.json" to "[{}]", "StreamingHistory0.json" to ordinary)) }
        val entries = listOf(
            "Spotify Account Data/StreamingHistory_music_0.json" to ordinary,
            "StreamingHistory12.json" to ordinary,
            "MyData/ENDSONG_0.JSON" to extended,
            "Spotify Extended Streaming History/Streaming_History_Audio_2020-2026_1.json" to extended,
            "Streaming_History_Audio_2026.json" to extended,
            "Streaming_History_Audio_3.json" to extended,
            "MyData/YourLibrary.json" to library,
            "other/YourLibrary.json" to library,
            "MyData/inner/YourLibrary.json" to library,
            "Spotify Account Data/StreamingHistory_podcast_0.json" to "invalid",
            "Spotify Account Data/Playlist1.json" to "invalid",
            "Streaming_History_Video_2025.json" to extended,
            "endsong_0xjson" to extended,
        )
        val archive = zip(*entries.toTypedArray())
        check(readBytes(archive) == TasteDraft(listOf(TasteSong("İpek", "Café Duo", 60), TasteSong("ipek", "Selected", 28)), 5, 0))
        rejects { readBytes(archive.copyOf(archive.size - 1)) }
        rejects { readBytes(zip("endsong_0.json" to ordinary), ordinary.toByteArray()) }
        rejects { readBytes(zip("StreamingHistory0.json" to extended)) }
        rejects { readBytes(zip("other/endsong_0.json" to extended)) }
        for (bad in listOf("../YourLibrary.json", "/YourLibrary.json", "MyData\\YourLibrary.json")) {
            rejects { readBytes(zip(bad to library, "endsong_0.json" to extended)) }
        }
        rejects(true) { readBytes(zip("YourLibrary.json" to library), library.toByteArray()) }
    }

    private fun limitsAndCancellation() {
        rejects { read() }
        check(read(*Array(64) { "[$standard]" }).skipped == 63)
        rejects { read(*Array(65) { "[$standard]" }) }
        val many = zip("StreamingHistory0.json" to "[$standard]", *Array(256) { "ignore$it" to "" })
        rejects { readBytes(many, many) }
        val tooManyRows = "[$standard," + "0,".repeat(125_000) + "0]"
        rejects { read(tooManyRows, tooManyRows) }
        val distinct = (1..25_001).joinToString(",", "[", "]") { save.replace("Café Duo", "Track $it") }
        rejects { read("{\"tracks\":$distinct}") }
        var open = false
        var closed = 0
        fun tracked(text: String): InputStream {
            check(!open)
            open = true
            return object : ByteArrayInputStream(text.toByteArray()) {
                override fun close() { check(open); open = false; closed++ }
            }
        }
        SpotifyReader.read(listOf({ tracked(library) }, { tracked("[$standard]") }), now)
        check(closed == 2 && !open)
        var ticks = 0
        rejects { SpotifyReader.read(listOf({ tracked(tooManyRows) }, { error("late open") }), now) { ++ticks < 40 } }
        check(ticks == 40 && !open && closed == 3)
        rejects { SpotifyReader.read(listOf({ tracked("[") }, { error("late open") }), now) }
        check(!open && closed == 4)
        rejects { SpotifyReader.read(listOf({ error("early open") }), now) { false } }
    }

    private fun ranking() {
        val tail = (1..2049).joinToString(",", "[", "]") { standard.replace("Café Duo", "Track ${it.toString().padStart(4, '0')}") }
        val strong = (1..25).joinToString(",", "[", "]") { standard.replace("Café Duo", "Winner").replace("12:00", "11:${it.toString().padStart(2, '0')}") }
        val draft = read(tail, strong)
        check(draft.songs.size == 2048 && draft.omitted == 2 && draft.skipped == 0)
        check(draft.songs.first() == TasteSong("ipek", "Winner", 100))
        check(draft.songs.last() == TasteSong("ipek", "Track 2047", 28))
    }
}
