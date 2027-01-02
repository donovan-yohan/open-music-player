package com.soundq.android

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.discovery.CaaArtworkRead
import mockwebserver3.Dispatcher
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.RecordedRequest
import okhttp3.OkHttpClient
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import okio.Buffer
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.InetAddress
import java.net.Socket
import java.net.SocketAddress
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.net.SocketFactory

internal const val KIIIKIII = "bdbc7927-6ff5-4a64-a2dd-9756323008e1"
internal const val WHY_KIIIKIII = "6555cfde-b3c4-45f9-9c9c-3e7dffe3eff6"
internal const val WHY_EDITION = "2025d2a5-4cc6-4f17-aedf-39a8823cb398"
internal const val POP_OFF = "04894c82-6127-463c-85d2-e3ef9965c513"
private const val UPLOAD_JOB = "123e4567-e89b-12d3-a456-426614174050"

/**
 * The server half of Discover in the shapes the interface contract promises. Names, IDs and lengths are public catalog
 * facts. Upload addresses are made up, so no journey can reach a real one; audio and covers are generated.
 */
internal class DiscoverMusicFixture(private val fallback: Dispatcher) : Dispatcher() {
    private val data = JSONObject(InstrumentationRegistry.getInstrumentation().context.assets.open("discover-music.json").bufferedReader().use { it.readText() })
    class Sent(val method: String, val path: String, val query: Map<String, String>, val body: JSONObject?)
    val sent = CopyOnWriteArrayList<Sent>()
    /** Every signed-in request by route, whoever answers it. A journey that loops shows up here. */
    val routes = ConcurrentHashMap<String, Int>()
    /** Replies wait here until the journey lets them go. */
    val held = ConcurrentHashMap<String, CountDownLatch>()
    @Volatile var musicDown = false
    @Volatile var musicBrainzBusy = false
    /** The landing page's songs, as the live index answers them. Off keeps the older fixture's answer. */
    @Volatile var picks = false
    /** A server from before Discover's music answers Go's own 404 for every new route. */
    @Volatile var older = false
    /** Albums MusicBrainz has joined, by the ID that is gone. Both answer, under the one that is left. */
    @Volatile var merged: Map<String, String> = emptyMap()
    /** Release pages the server already holds, so they open while MusicBrainz is busy. */
    @Volatile var cached: Set<String> = emptySet()
    @Volatile var automatic: String? = null
    @Volatile var uploadsFail: Set<String> = emptySet()
    @Volatile var uploadRows: (RecordedRequest) -> JSONArray = { uploads() }
    @Volatile var previewMissing: Set<String> = emptySet()
    @Volatile var account: String? = null
    @Volatile var finishImports = true
    @Volatile var failImports = false
    /** Uploads whose download fails. */
    @Volatile var broken: Set<String> = emptySet()
    /** Uploads this account already saved as another song, with that song's title. */
    @Volatile var used: Map<String, String> = emptyMap()
    /** Recording to Library track. A chosen upload counts, because it is this account's. */
    val saved = ConcurrentHashMap<String, Long>()
    private class Job(val recording: String, val body: JSONObject, /** Jobs are created a minute apart, and finish half a minute later. */
        val minute: Int = 0) { @Volatile var track: Long? = null }
    /** The upload each saved song came from, which decides whether another pick replaces it. */
    private val uploadOf = ConcurrentHashMap<String, String>()
    /** Tracks a newer pick took the place of. Nothing plays them any more. */
    val superseded: MutableSet<Long> = ConcurrentHashMap.newKeySet()
    private val jobs = ConcurrentHashMap<String, Job>()
    private val replaced = ConcurrentHashMap.newKeySet<String>()
    private val library = CopyOnWriteArrayList<JSONObject>()
    /** Once it has held a song, an empty Library is empty. */
    @Volatile private var keeps = false

    /** Saved in an earlier session, as the server would hold it. */
    fun savedBefore(recording: String, track: Long) { saved[recording] = track; keep(Job(recording, JSONObject().put("editionMbid", WHY_EDITION)), track) }
    /** A finished pick from another device, or from before this app started. Returns its track. */
    fun savedElsewhere(recording: String, url: String): Long = state(begin(recording, JSONObject().put("url", url).put("editionMbid", WHY_EDITION))).getLong("track_id")
    /** A second finished download of a song whose first copy the account has put back. The Library has both. */
    fun keepBoth(recording: String, url: String) {
        val first = saved.getValue(recording)
        val row = library.first { it.getLong("id") == first }
        savedElsewhere(recording, url)
        superseded -= first; library += row
    }
    /** Older songs, so that no single page is the whole Library. */
    fun fill(songs: Int) = repeat(songs) { n ->
        library += JSONObject().put("id", 1000L + n).put("title", "Older song $n").put("artist", "Synthetic ensemble").put("album", "Shelf").put("duration_ms", 12_000L)
            .put("is_liked", false).put("has_metadata_override", false).put("mb_verified", false)
    }
    /** Gone from the Library, here or on another device. */
    fun removeTrack(track: Long) { library.removeAll { it.getLong("id") == track }; saved.values.removeAll { it == track } }

    fun rows(name: String): JSONArray = data.getJSONArray(name)
    fun uploads(): JSONArray = JSONArray(data.getJSONArray("uploads").toString())
    fun sent(path: String) = sent.filter { it.path == path }
    fun adds() = sent.filter { it.method == "POST" && it.path.endsWith("/add") }
    fun uploadReads() = sent.filter { it.path.endsWith("/uploads") }
    fun previews() = sent.filter { it.path == "/discovery/preview" }

    private fun json(body: Any, code: Int = 200) = MockResponse.Builder().code(code).addHeader("Content-Type", "application/json").body(body.toString()).build()
    private fun refusal(code: String, status: Int) = json(JSONObject().put("code", code).put("message", "never shown"), status)
    private fun List<JSONObject>.json() = JSONArray(this)
    private fun JSONArray.objects() = (0 until length()).map { getJSONObject(it) }
    private fun owned(rows: List<JSONObject>, key: String) = rows.map { row ->
        JSONObject(row.toString()).also { copy -> saved[copy.optString(key)]?.let { copy.put("trackId", it) } }
    }

    override fun dispatch(request: RecordedRequest): MockResponse {
        val path = request.url.encodedPath.removePrefix("/api/v1")
        // Otherwise everyone who signs in is the same account.
        account?.takeIf { path == "/auth/login" }?.let { id -> return json(JSONObject().put("accessToken", "synthetic-fixture-access")
            .put("refreshToken", "synthetic-fixture-refresh").put("user", JSONObject().put("id", id))) }
        if (request.headers["Authorization"] != "Bearer synthetic-fixture-access") return fallback.dispatch(request)
        routes.merge("${request.method} ${path.replace(Regex("[0-9a-f]{8}-[0-9a-f-]{27}|(?<=/)[0-9]+"), "{id}")}", 1, Int::plus)
        val query = request.url.queryParameterNames.associateWith { request.url.queryParameter(it).orEmpty() }
        val reads = Regex("/catalog/recordings/([0-9a-f-]{36})/(uploads|add)").matchEntire(path)
        val mine = path == "/me/discovery/picks" && picks || path == "/discover/music" || path.startsWith("/discover/releases/") || reads != null || path == "/discovery/preview" ||
            path == "/discovery/search" || path == "/source-selections" || path == "/queue/items" && request.method == "POST" || path == "/discovery/podcasts" || path.startsWith("/downloads/") && path.removePrefix("/downloads/").let { jobs.containsKey(it) || it == UPLOAD_JOB } || path == "/library" ||
            request.method == "DELETE" && path.startsWith("/library/tracks/") || path == "/playback/urls" || path == "/downloads" && request.method == "GET"
        if (!mine) return fallback.dispatch(request)
        val body = request.body?.takeIf { it.size > 0 }?.let { JSONObject(it.utf8()) }
        sent += Sent(request.method, path, query, body)
        held[path]?.await(20, TimeUnit.SECONDS)
        if (older && (path.startsWith("/discover/") || reads != null)) return fallback.dispatch(request)
        return when {
            path == "/me/discovery/picks" -> landing()
            // Refused before anything is looked up. It only shows that the route is there.
            path == "/discover/music" && query.isEmpty() -> refusal("INVALID_REQUEST", 400)
            path == "/discover/music" -> music(query)
            path.startsWith("/discover/releases/") -> release(path.substringAfterLast('/'), query["edition"])
            reads != null && reads.groupValues[2] == "uploads" -> uploads(request, reads.groupValues[1], query)
            reads != null -> add(reads.groupValues[1], checkNotNull(body))
            path == "/discovery/preview" -> if (body!!.getString("url") in previewMissing) json("{}", 404)
                else previewFixtureResponse(previewFixtureBytes())
            path == "/discovery/search" -> providers(query)
            path == "/source-selections" -> select(checkNotNull(body))
            path == "/queue/items" -> json("""{"queue":{"items":[]},"downloadJobId":"$UPLOAD_JOB","idempotent":false}""", 202)
            path == "/downloads" -> json(JSONObject().put("jobs", (jobs.keys.filter { it !in replaced }.map(::state) + link).json()))
            path == "/playback/urls" -> if (checkNotNull(body).getJSONArray("trackIds").getLong(0) in superseded) refusal("TRACK_NOT_FOUND", 404) else fallback.dispatch(request)
            path == "/discovery/podcasts" -> json("""{"results":[],"partial":false}""")
            request.method == "DELETE" -> { removeTrack(path.substringAfterLast('/').toLong()); MockResponse.Builder().code(204).build() }
            path == "/library" -> if (!keeps) fallback.dispatch(request) else library(query)
            else -> job(path.removePrefix("/downloads/"))
        }
    }

    /** Songs this account does not have, without covers of their own: only the album names one. */
    private fun landing(): MockResponse {
        fun song(list: String, title: String, artist: String) = rows(list).objects().first { it.getString("kind") == "song" && it.getString("title") == title && it.getString("artist") == artist }
        val refs = JSONObject()
        fun shelf(rows: List<JSONObject>) = rows.filterNot { saved.containsKey(it.getString("mbid")) }.map { row ->
            refs.put(row.getString("mbid"), row.getString("indexRef"))
            JSONObject().also { pick -> listOf("kind", "mbid", "title", "artist", "artistMbids", "album", "albumMbid", "version", "durationMs", "releaseDate").forEach { pick.put(it, row.get(it)) } }
                .put("canSave", false).put("reason", "similar_artist")
        }.json()
        val songs = shelf(listOf(song("nirvana", "About a Girl", "Nirvana"), song("kiiikiii", "Pop Off Pop Off", "KiiiKiii"), song("love", "Love", "Lana Del Rey"),
            song("love", "Love", "John Lennon"), song("sabbath", "Black Sabbath", "Black Sabbath"), song("love", "Love Story", "Taylor Swift"), song("love", "Love", "Keyshia Cole")))
        val releases = shelf(listOf("Hey Hi", "SWEET SOUR", "Go On", "Ever2Late!", "Blue Hour", "Dizzy").map { song("kiiikiii", it, "KiiiKiii") })
        return json(JSONObject().put("revision", "123e4567-e89b-12d3-a456-426614174060").put("status", "ready").put("source", "index").put("indexAsOf", "2026-12-29T00:25:59Z")
            .put("songs", songs).put("releases", releases).put("indexRefs", refs)).newBuilder().addHeader("Cache-Control", "private, no-store").build()
    }

    private fun music(query: Map<String, String>): MockResponse {
        if (musicDown) return refusal("MUSIC_UNAVAILABLE", 503)
        val live = query["live"] == "1"
        if (live && musicBrainzBusy) return refusal("MUSIC_UNAVAILABLE", 503)
        val words = query["q"].orEmpty().lowercase()
        val kind = query["kind"] ?: "all"
        val offset = query["offset"]?.toInt() ?: 0
        val limit = query["limit"]?.toInt() ?: 20
        val artist = query["artistMbid"]
        var match = "strong"
        val all = when {
            artist == KIIIKIII -> rows(if (kind == "album") "artistReleases" else "artistSongs").objects()
                .filter { words.isEmpty() || words in it.getString("title").lowercase() }
                .map { row -> JSONObject(row.toString()).also { if (musicBrainzBusy) it.remove("releaseType") } }
            artist != null -> emptyList()
            words == "kiiikiii" -> if (live) emptyList() else rows("kiiikiii").objects()
            words == "pop off remix" -> { match = "weak"; rows(if (live) "weakLate" else "weak").objects() }
            words == "love" -> rows("love").objects()
            words == "black sabbath" -> rows("sabbath").objects()
            words == "paper boats" -> rows("uncovered").objects()
            words == "about a girl nirvana" -> rows("nirvana").objects()
            words == "nf june" -> { match = "weak"; rows("love").objects() }
            else -> { match = "none"; emptyList() }
        }.filter { kind == "all" || it.getString("kind") == kind }
        val page = all.drop(offset).take(limit)
        return json(JSONObject().put("source", if (live) "musicbrainz" else "index").put("asOf", "2026-12-29T00:25:59Z").put("match", if (all.isEmpty()) "none" else match)
            .put("liveAvailable", !live).put("partial", false).put("hasMore", offset + page.size < all.size).put("results", owned(page, "mbid").json()))
    }

    private fun release(group: String, wanted: String?): MockResponse {
        if (musicBrainzBusy && group !in cached) return refusal("MUSIC_UNAVAILABLE", 503)
        val page = data.getJSONObject("pages").optJSONObject(merged.entries.firstOrNull { it.value == group }?.key ?: group) ?: return refusal("MUSIC_UNAVAILABLE", 503)
        val editions = page.getJSONArray("editions").objects()
        val edition = editions.firstOrNull { it.getString("releaseMbid") == (wanted ?: editions.first().getString("releaseMbid")) } ?: return json("{}", 404)
        val reply = JSONObject(page.toString()).put("releaseGroupMbid", merged[group] ?: group).put("edition", edition).put("editionsTruncated", false)
        return json(reply.put("tracks", owned(page.getJSONObject("tracks").getJSONArray(edition.getString("releaseMbid")).objects(), "recordingMbid").json()))
    }

    private fun uploads(request: RecordedRequest, recording: String, query: Map<String, String>): MockResponse {
        // Something has to say which song this is when MusicBrainz cannot.
        if (musicBrainzBusy && "indexRef" !in query && "editionMbid" !in query) return refusal("MUSIC_UNAVAILABLE", 503)
        val words = query["q"]
        if (words != null && words.startsWith("https://") && "youtube.com/watch" !in words && "soundcloud.com/" !in words) return refusal("UNSUPPORTED_LINK", 400)
        if (words != null && "protected" in words) return refusal("PROTECTED_LINK", 400)
        val asked = query["provider"]?.let(::listOf) ?: listOf("youtube", "soundcloud")
        val rows = uploadRows(request).objects().filter { it.getString("provider") in asked && it.getString("provider") !in uploadsFail }
            .filter { words == null || !words.startsWith("https://") || it.getString("url") == words }
            .onEach { it.put("automatic", it.getString("url") == automatic) }
        return json(JSONObject().put("recording", JSONObject().put("mbid", recording).put("title", "Pop Off Pop Off").put("artist", "KiiiKiii").put("durationMs", 141285))
            .put("query", words ?: "KiiiKiii Pop Off Pop Off").put("uploads", rows.json())
            .put("providers", asked.map { JSONObject().put("provider", it).put("status", if (it in uploadsFail) "failed" else "ok") }.json()))
    }

    private fun add(recording: String, body: JSONObject): MockResponse {
        saved[recording]?.takeIf { !body.has("url") || uploadOf[recording] == body.getString("url") }?.let {
            // Taking the copy you have takes back a newer pick.
            if (body.has("url")) jobs.filterValues { job -> job.recording == recording && job.track == null }.keys.forEach { id -> replaced += id }
            return json(JSONObject().put("trackId", it).put("recordingMbid", recording))
        }
        if (!body.has("url") && uploadsFail.size == 2) return refusal("SOURCES_UNAVAILABLE", 503)
        if (!body.has("url") && automatic == null) return refusal("NO_SOURCE_FOUND", 409)
        used[body.optString("url")]?.let { title ->
            return json(JSONObject().put("code", "UPLOAD_ALREADY_USED").put("message", "never shown").put("usedBy", JSONObject().put("recordingMbid", WHY_EDITION).put("title", title)), 409)
        }
        val id = begin(recording, body)
        return json(JSONObject().put("jobId", id).put("status", "queued").put("recordingMbid", recording)
            .put("chosen", if (body.has("url")) "listener" else "automatic").put("missing", JSONArray().put("trackPosition")), 201)
    }

    /** The newest pick wins, and an older download that still runs stops. A finished one stays in the list. */
    private fun begin(recording: String, body: JSONObject): String {
        jobs.filterValues { it.recording == recording && it.track == null && it.body.optString("url") != body.optString("url") }.keys.forEach { replaced += it }
        return java.util.UUID.nameUUIDFromBytes("$recording${body.optString("url")}".toByteArray()).toString().also { jobs[it] = Job(recording, body, jobs.size) }
    }

    private fun candidate(provider: String, index: Int, row: JSONObject) = JSONObject().put("candidateId", "$provider-$index").put("provider", provider)
        .put("sourceUrl", row.getString("url")).put("title", row.getString("title")).put("uploader", row.getString("uploader"))
        .put("durationMs", row.getLong("durationMs")).put("downloadable", true).put("playable", false)
    private fun select(body: JSONObject): MockResponse {
        val (provider, index) = body.getString("candidateId").split('-')
        val row = uploads().objects().filter { it.getString("provider") == provider }[index.toInt()]
        return json(JSONObject().put("id", "123e4567-e89b-12d3-a456-426614174040").put("sessionId", body.getString("sessionId"))
            .put("selectedCandidateId", body.getString("candidateId")).put("action", "selected").put("selectedCandidate", candidate(provider, index.toInt(), row)), 201)
    }

    /** An ordinary link, which names no song. */
    private val link get() = JSONObject("""{"job_id":"123e4567-e89b-12d3-a456-426614174051","status":"failed","progress":5,"track_id":null,"source_type":"youtube","created_at":"2026-12-28T12:00:00Z"}""")
    private fun job(id: String): MockResponse {
        if (id == UPLOAD_JOB) return json("""{"job_id":"$id","status":"downloading","progress":40,"track_id":null,"source_type":"youtube","created_at":"2026-12-29T12:00:00Z"}""")
        return json(state(id))
    }
    private fun state(id: String): JSONObject {
        val job = jobs.getValue(id)
        if (id in replaced) return JSONObject().put("job_id", id).put("status", "failed").put("progress", 40).put("track_id", JSONObject.NULL)
            .put("source_type", "youtube").put("created_at", "2026-12-29T12:00:00Z")
        val failed = failImports || job.body.optString("url") in broken
        val done = job.track != null || finishImports && !failed
        if (done) synchronized(this) { if (job.track == null) {
            val old = saved[job.recording]
            val track = generateSequence(90L) { it + 1 }.first { next -> next != old && next !in superseded && library.none { it.getLong("id") == next } }
            old?.let { superseded += it; library.removeAll { row -> row.getLong("id") == it } }
            keep(job, track); saved[job.recording] = track; uploadOf[job.recording] = job.body.optString("url"); job.track = track
        } }
        val status = if (done) "complete" else if (failed) "failed" else "downloading"
        val song = listOf("kiiikiii", "love", "sabbath", "nirvana", "weak").flatMap { rows(it).objects() }.first { it.optString("mbid") == job.recording }
        return JSONObject().put("job_id", id).put("status", status).put("progress", if (done) 100 else 40)
            .put("track_id", if (done) job.track else JSONObject.NULL).put("source_type", "youtube").put("created_at", "2026-12-29T12:%02d:00Z".format(job.minute))
            .put("completed_at", if (done) "2026-12-29T12:%02d:30Z".format(job.minute) else JSONObject.NULL)
            .put("url", job.body.optString("url").ifEmpty { automatic ?: uploads().getJSONObject(0).getString("url") })
            .put("recording", JSONObject().put("mbid", job.recording).put("title", song.getString("title")).put("artist", song.getString("artist")).put("album", song.getString("album"))
                .put("editionMbid", job.body.optString("editionMbid").ifEmpty { null }).put("durationMs", song.getLong("durationMs")).put("chosen", if (job.body.has("url")) "listener" else "automatic")
                .also { facts -> facts.optString("editionMbid").ifEmpty { null }?.let { facts.put("coverArtUrl", "https://coverartarchive.org/release/$it/front-250") } })
    }

    /** Like the server: the song's own facts and its real audio length. The upload's words never reach the Library. */
    private fun keep(job: Job, track: Long) {
        val edition = job.body.optString("editionMbid")
        val pages = data.getJSONObject("pages")
        val found = pages.keys().asSequence().flatMap { group -> pages.getJSONObject(group).let { page -> page.getJSONObject("tracks").let { tracks ->
            tracks.keys().asSequence().filter { edition.isEmpty() || it == edition }.flatMap { id -> tracks.getJSONArray(id).objects().map { Triple(group, page, it) } } } } }
            .firstOrNull { it.third.optString("recordingMbid") == job.recording }
        val row = listOf("kiiikiii", "love", "sabbath", "nirvana", "weak").flatMap { rows(it).objects() }.firstOrNull { it.getString("mbid") == job.recording }
        val length = uploads().objects().firstOrNull { it.getString("url") == job.body.optString("url") }?.getLong("durationMs")
        keeps = true
        library += JSONObject().put("id", track).put("title", found?.third?.getString("title") ?: row!!.getString("title"))
            .put("artist", found?.second?.getString("artist") ?: row!!.getString("artist")).put("album", found?.second?.getString("title") ?: row!!.getString("album"))
            .put("duration_ms", length ?: row?.optLong("durationMs") ?: 1000L).put("is_liked", false).put("has_metadata_override", false)
            .put("mb_verified", false).put("recording_mbid", job.recording)
            .put("release_group_mbid", found?.first ?: JSONObject.NULL).put("release_mbid", edition.ifEmpty { null } ?: JSONObject.NULL)
            // The server keeps the archive's address, which always redirects.
            .put("cover_art_url", if (edition.isNotEmpty()) "https://coverartarchive.org/release/$edition/front-250"
                else row?.optString("coverGroupMbid").orEmpty().ifEmpty { null }?.let { "https://coverartarchive.org/release-group/$it/front-250" } ?: JSONObject.NULL)
            .put("disc_number", found?.third?.getInt("disc") ?: JSONObject.NULL).put("track_number", found?.third?.getInt("position") ?: JSONObject.NULL)
    }
    private fun library(query: Map<String, String>): MockResponse {
        val words = query["q"].orEmpty()
        val rows = library.filter { (words.isEmpty() || it.getString("title").contains(words, true)) && query["track_id"].let { id -> id == null || it.getLong("id") == id.toLong() } }
        val offset = query["offset"]?.toInt() ?: 0; val limit = query["limit"]?.toInt() ?: 20
        return json(JSONObject().put("tracks", rows.drop(offset).take(limit).json()).put("total", rows.size).put("limit", limit).put("offset", offset))
    }

    /** The Uploads tab's existing search. Each provider answers for itself. */
    private fun providers(query: Map<String, String>): MockResponse {
        val provider = query.getValue("providers")
        val failed = provider in uploadsFail
        val rows = if (failed) emptyList() else uploads().objects().filter { it.getString("provider") == provider }.take(4).mapIndexed { index, row -> candidate(provider, index, row) }
        val reply = JSONObject().put("query", query.getValue("q")).put("results", rows.json()).put("selectionRequired", rows.isNotEmpty())
            .put("providers", JSONArray().put(JSONObject().put("provider", provider).put("status", if (failed) "error" else "ok").put("resultCount", rows.size)))
        if (rows.isNotEmpty()) reply.put("selectionSessionId", if (provider == "youtube") "123e4567-e89b-12d3-a456-426614174030" else "123e4567-e89b-12d3-a456-426614174031")
            .put("selectionExpiresAt", "2030-01-01T00:00:00Z")
        return json(reply)
    }
}

/** A loopback stand-in for the cover archive, read by the app's own strict reader under the archive's names. Like the real
 * one it never answers with a picture itself: it redirects to where the picture is stored. */
internal class CoverFixture(client: OkHttpClient) : AutoCloseable {
    private val certificate = HeldCertificate.Builder().addSubjectAlternativeName("coverartarchive.org")
        .addSubjectAlternativeName("archive.org").build()
    private val server = MockWebServer()
    /** Covers asked for by their own address, not the redirects that follow. */
    val asked = CopyOnWriteArrayList<String>()
    @Volatile var missing = false
    private val production = CaaArtworkRead.open

    init {
        server.useHttps(HandshakeCertificates.Builder().heldCertificate(certificate).build().sslSocketFactory())
        server.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                check(listOf("Authorization", "Cookie", "Referer").all { request.headers[it] == null })
                if (request.headers["Host"] == "coverartarchive.org") {
                    asked += request.url.encodedPath
                    return if (missing) MockResponse.Builder().code(404).build()
                        else MockResponse.Builder().code(307).addHeader("Location", "https://archive.org/download/mbid-${request.url.pathSegments[1]}/thumb250.jpg").build()
                }
                val id = request.url.pathSegments[1].removePrefix("mbid-")
                return MockResponse.Builder().addHeader("Content-Type", if (local(id).isFile) "image/jpeg" else "image/png").body(Buffer().write(art(id))).build()
            }
        }
        server.start(InetAddress.getByAddress("localhost", byteArrayOf(127, 0, 0, 1)), 0)
        val bound = server.socketAddress
        val trust = HandshakeCertificates.Builder().addTrustedCertificate(certificate.certificate).build()
        val sockets = object : SocketFactory() {
            override fun createSocket() = object : Socket() { override fun connect(endpoint: SocketAddress, timeout: Int) = super.connect(bound, timeout) }
            override fun createSocket(h: String, p: Int) = error("unexpected overload")
            override fun createSocket(h: String, p: Int, l: InetAddress, lp: Int) = error("unexpected overload")
            override fun createSocket(h: InetAddress, p: Int) = error("unexpected overload")
            override fun createSocket(h: InetAddress, p: Int, l: InetAddress, lp: Int) = error("unexpected overload")
        }
        val public = client.newBuilder().sslSocketFactory(trust.sslSocketFactory(), trust.trustManager).socketFactory(sockets).dns { listOf(bound.address) }.build()
        CaaArtworkRead.open = { CaaArtworkRead(public, addressAllowed = { it.isLoopbackAddress }) }
    }

    private fun local(id: String) = File(InstrumentationRegistry.getInstrumentation().targetContext.getExternalFilesDir(null), "covers/$id.jpg")
    private fun hue(id: String) = (java.security.MessageDigest.getInstance("SHA-256").digest(id.toByteArray())[0].toInt() and 255) * 360f / 256
    /** The generated cover's own colour, to tell its pixels from every other. */
    fun tint(id: String): Int? = if (local(id).isFile) null else flat(id)
    private fun flat(id: String): Int = Color.HSVToColor(floatArrayOf(hue(id), .45f, .75f))
    /** A flat generated cover, or a file placed on the device for a local capture. Neither is in the repository. */
    private fun art(id: String): ByteArray {
        local(id).takeIf { it.isFile }?.let { return it.readBytes() }
        val hue = hue(id)
        val bitmap = Bitmap.createBitmap(250, 250, Bitmap.Config.ARGB_8888)
        Canvas(bitmap).apply {
            drawColor(flat(id))
            drawCircle(125f, 125f, 70f, Paint().apply { color = Color.HSVToColor(floatArrayOf((hue + 150) % 360, .6f, .5f)) })
        }
        return ByteArrayOutputStream().also { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it); bitmap.recycle() }.toByteArray()
    }
    override fun close() { CaaArtworkRead.open = production; server.close() }
}
