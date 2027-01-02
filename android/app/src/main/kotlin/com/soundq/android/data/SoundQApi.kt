package com.soundq.android.data

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.*
import com.soundq.android.data.device.LOCAL_ENRICHMENT_PATH
import com.soundq.android.data.device.LocalEnrichmentReply
import com.soundq.android.data.device.LocalEnrichmentTerms
import com.soundq.android.data.discovery.DiscoveryCalls
import com.soundq.android.data.discovery.DiscoveryCatalogBusy
import com.soundq.android.data.discovery.DiscoveryCatalogRouteMissing
import com.soundq.android.data.discovery.NoCatalogSnapshot
import com.soundq.android.data.discovery.DiscoveryProvider
import com.soundq.android.data.discovery.DiscoveryResultType
import com.soundq.android.data.discovery.SourceProvider
import com.soundq.android.data.discovery.earlierCopies
import com.soundq.android.data.discovery.isDiscoverBrowsePath
import com.soundq.android.data.catalog.RecordingMbid
import com.soundq.android.data.imports.*
import com.soundq.android.data.originalimport.OriginalImportRepository
import com.soundq.android.data.originalimport.OriginalImportTransport
import com.soundq.android.data.originalimport.OriginalUploadNotAdmitted
import com.soundq.android.data.originalimport.WireOriginalImportTransport
import com.soundq.android.data.playalong.*
import okhttp3.*
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import java.time.Instant
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** A response or an already open body can outlive the brief withdrawal of the
 * bearer during rotation. Wait off Main, without authorizing a new dispatch.
 * Retiring this selection cancels only its waiter, never the shared save. */
internal fun DiscoveryCalls.awaitPlaybackRead(scope: AccountScope, current: () -> Boolean): Boolean {
    while (true) {
        // A row guard can enter a repository which itself takes the session lock.
        // Sample again after the guard, never run its callback under that lock.
        var state = scope.owner.discoveryReadState(scope)
        if (state == DiscoveryReadState.Current) {
            val accepted = current()
            state = scope.owner.discoveryReadState(scope)
            if (state == DiscoveryReadState.Current) return accepted
        }
        if (state !is DiscoveryReadState.Saving) return false
        val waiter = state.completion.thenApply { it }
        val cancel = { waiter.cancel(false); Unit }
        if (!track(cancel)) return false
        try {
            if (!waiter.get()) return false
        } catch (_: java.util.concurrent.CancellationException) { return false }
        finally { untrack(cancel) }
    }
}

// A chunked publisher has to finish before the server can send the episode length.
private const val EPISODE_TRANSFER_MINUTES = 30
// 45s of shared preparation and 20s for validation and transfer on the server.
internal const val CATALOG_HEADER_SECONDS = 70
internal const val CATALOG_CALL_SECONDS = 75L
internal const val UPLOAD_SEARCH_SECONDS = 30

/** Only authenticated HTTP path. Response bodies/credentials/signed URLs never enter errors or logs. */
class SoundQApi internal constructor(
    val session: AccountSession,
    client: OkHttpClient,
    val intakeReceipts: com.soundq.android.data.acquisition.IntakeReceipts,
    private val libraryOwnershipReadback: (AccountScope) -> Unit,
    private val originalImports: () -> OriginalImportRepository?,
) {
    constructor(session: AccountSession, client: OkHttpClient = OkHttpClient(),
        intakeReceipts: com.soundq.android.data.acquisition.IntakeReceipts = com.soundq.android.data.acquisition.IntakeReceipts(),
        libraryOwnershipReadback: (AccountScope) -> Unit = {},
    ) : this(session, client, intakeReceipts, libraryOwnershipReadback, { null })
    private class WireGuard(val originalImport: Boolean = false, private val singleExchange: Boolean = false,
        val originalUpload: Boolean = false, val preparesRecording: Boolean = false, val searchesUploads: Boolean = false,
        val valid: () -> Boolean) {
        private val entered=AtomicBoolean(false)
        val uploadEntered get() = entered.get()
        fun check(isCanceled: () -> Boolean) {
            val admitted = if (valid is LibraryMutationAdmission) valid.admit(isCanceled) else valid()
            if(!admitted)throw SafeFailure(SafeFailure.Reason.Retired)
            // OkHttp can otherwise replay an HTTP 503 with Retry-After: 0.
            if(singleExchange&&!entered.compareAndSet(false,true))throw SafeFailure(SafeFailure.Reason.ServiceUnavailable)
            if(originalUpload)entered.set(true)
        }
    }
    // Carried by the existing dispatch slot, but only the network chain may admit it.
    private class LibraryMutationAdmission(val admit: (() -> Boolean) -> Boolean) : () -> Boolean {
        override fun invoke(): Boolean = false
    }
    internal val presence = LibraryPresence(session)
    internal val music = com.soundq.android.data.discovery.MusicCatalog(this)
    internal val musicReads = com.soundq.android.data.discovery.MusicReads(this)
    internal val personal = com.soundq.android.data.discovery.PersonalDiscovery(this)
    private val tasteReads = setOf("/me/discovery/taste/imports", "/me/discovery/picks", "/me/discovery/starters")
    private val tasteWrites = setOf("/me/discovery/taste/imports", "/me/discovery/taste/imports/match")
    private val tastePaths = tasteReads + tasteWrites
    private val recordings = MutableStateFlow<AccountScope?>(null)
    internal val recordingsAvailable = recordings.asStateFlow()
    private val rss = MutableStateFlow(false)
    internal val podcastsConfigured = rss.asStateFlow()
    private val devicePath = Regex("/me/devices/[0-9a-f-]{36}")
    private val indexRead = Regex("/catalog/(search|source-search|releases|recordings/[0-9a-f-]{36}/sources|release-groups/[0-9a-f-]{36}/offers)")
    private val indexWrite = Regex("/catalog/recordings/[0-9a-f-]{36}/(save|reject|restore|soulseek)")
    private val musicRead = Regex("/discover/(music|releases/[0-9a-f-]{36})|/catalog/recordings/[0-9a-f-]{36}/uploads")
    private val musicAdd = Regex("/catalog/recordings/[0-9a-f-]{36}/add")
    private val http = client.newBuilder().followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
        .callTimeout(20, TimeUnit.SECONDS)
        .addInterceptor { chain ->
            val r=chain.request()
            // Discovery can wait on an upstream source before sending response headers.
            // Keep total calls bounded and leave ordinary request deadlines alone.
            val discoveryRead = r.method == "GET" && (r.url.encodedPath == "/api/v1/discovery/search" ||
                r.url.encodedPath == "/api/v1/me/discovery/releases")
            val previewRead=r.method=="POST"&&r.url.encodedPath=="/api/v1/discovery/preview"
            val readChain=when {
                r.tag(WireGuard::class.java)?.preparesRecording == true ->
                    chain.withReadTimeout(CATALOG_HEADER_SECONDS, TimeUnit.SECONDS)
                r.tag(WireGuard::class.java)?.originalImport==true -> if(r.method=="POST")
                    chain.withReadTimeout(95,TimeUnit.SECONDS).withWriteTimeout(66,TimeUnit.SECONDS)
                    else chain.withReadTimeout(30,TimeUnit.SECONDS)
                r.method == "GET" && r.url.encodedPath.startsWith("/api/v1/discovery/podcasts/") && r.url.encodedPath.endsWith("/audio") ->
                    chain.withReadTimeout(EPISODE_TRANSFER_MINUTES, TimeUnit.MINUTES)
                r.tag(WireGuard::class.java)?.searchesUploads == true -> chain.withReadTimeout(UPLOAD_SEARCH_SECONDS, TimeUnit.SECONDS)
                discoveryRead || previewRead || musicRead.matches(r.url.encodedPath.removePrefix("/api/v1")) || r.url.encodedPath.removePrefix("/api/v1") in tastePaths ->
                    chain.withReadTimeout(20,TimeUnit.SECONDS)
                else -> chain
            }
            readChain.proceed(r)
        }
        .addNetworkInterceptor { chain ->
            val r = chain.request()
            val base = session.endpoint.base
            if (r.url.scheme != base.scheme || r.url.host != base.host || r.url.port != base.port || !r.url.encodedPath.startsWith("/api/v1/")) throw SafeFailure(SafeFailure.Reason.Endpoint)
            val guard = r.tag(WireGuard::class.java) ?: throw SafeFailure(SafeFailure.Reason.Retired)
            val submitted = chain.call().request()
            val submittedGuard = submitted.tag(WireGuard::class.java)
            if (submittedGuard?.originalUpload == true && (guard !== submittedGuard || r.url != submitted.url ||
                    r.method != submitted.method || r.body !== submitted.body)) throw SafeFailure(SafeFailure.Reason.Endpoint)
            guard.check(chain.call()::isCanceled)
            val reply = chain.proceed(r)
            // Preserve the first response: OkHttp can otherwise repeat a 503 with Retry-After: 0.
            if (reply.code == 503 && (r.url.encodedPath.removePrefix("/api/v1").let { it in tastePaths || musicRead.matches(it) || musicAdd.matches(it) } ||
                    r.url.encodedPath in setOf("/api/v1/catalog/search", "/api/v1/catalog/releases",
                    "/api/v1/me/discovery/releases", "/api/v1/discovery/catalog")))
                reply.newBuilder().removeHeader("Retry-After").build() else reply
        }.build()
    private val json = Json { ignoreUnknownKeys = true }
    private fun payload(vararg fields: Pair<String, String>) = buildJsonObject { fields.forEach { put(it.first,it.second) } }
    private fun tokens(body: JsonObject): SecretTokens = try {
        SecretTokens(body.getValue("accessToken").jsonPrimitive.content,body.getValue("refreshToken").jsonPrimitive.content,body.getValue("user").jsonObject.getValue("id").jsonPrimitive.content)
    } catch (_: Exception) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
    private class Reply(val code: Int, val body: JsonObject, val text: String = "", val missingDiscoverCatalogRoute:Boolean=false, val unpublishedIndex: Boolean = false,
        val sourceSearch: Boolean = false, val libraryAuthRefusal:Boolean=false, val retryAfterSeconds:Int?=null, val catalogBusy:Boolean=false, val presenceExpired:Boolean=false,
        val musicRouteMissing: Boolean = false, val musicRefusal: com.soundq.android.data.discovery.MusicRefused? = null)

    /** Go's ServeMux answered, so the route is not on this server. Anything else is a refusal or an outage. */
    private fun routeMissing(response: Response): Boolean {
        val type = response.body.contentType() ?: return false
        if (response.code != 404 || type.type != "text" || type.subtype != "plain") return false
        val source = response.body.source()
        return !source.request(65) && !response.header("X-Request-ID").isNullOrBlank() && source.readUtf8() == "404 page not found\n"
    }

    /**
     * Only a declared reason survives, and the title of the listener's own song when it already has the upload. The
     * message, and any code this app does not know, are dropped.
     */
    private fun musicRefusal(response: Response): com.soundq.android.data.discovery.MusicRefused {
        val other = com.soundq.android.data.discovery.MusicRefusal.Other
        val status = response.code
        return try {
            val type = response.body.contentType()
            val source = response.body.source()
            require(type?.type == "application" && type.subtype == "json" && !source.request(8193))
            val text = source.readByteArray().decodeToString(throwOnInvalidSequence = true)
            requireBoundedJsonDepth(text)
            val body = json.parseToJsonElement(text).jsonObject
            fun JsonElement?.text() = this?.jsonPrimitive?.takeIf { it.isString }?.content
            val code = body["code"].text()
            val reason = com.soundq.android.data.discovery.MusicRefusal.entries.firstOrNull { it != other && it.wire == code } ?: other
            val usedBy = if (reason != com.soundq.android.data.discovery.MusicRefusal.AlreadyUsed) null
                else (body["usedBy"] as? JsonObject)?.get("title").text()?.takeIf { it.isNotBlank() && it.none(Char::isISOControl) }
            com.soundq.android.data.discovery.MusicRefused(reason, status, usedBy)
        } catch (_: Exception) { com.soundq.android.data.discovery.MusicRefused(other, status) }
    }

    // Only collection reads accept a legacy route miss. Radio requires the
    // server's explicit code and never grants permission to search providers.
    private fun indexAbsent(response: Response, allowLegacyRoute: Boolean): Boolean {
        val type = response.body.contentType() ?: return false
        val source = response.body.source()
        if (source.request(513)) return false
        if (allowLegacyRoute && type.type == "text" && type.subtype == "plain") {
            return !response.header("X-Request-ID").isNullOrBlank() && source.readUtf8() == "404 page not found\n"
        }
        if (type.type != "application" || type.subtype != "json") return false
        return try {
            val text = source.readByteArray().decodeToString(throwOnInvalidSequence = true)
            requireBoundedJsonDepth(text)
            json.parseToJsonElement(text).jsonObject["code"] == JsonPrimitive("CATALOG_NOT_PUBLISHED")
        } catch (_: IllegalArgumentException) { false }
    }

    private val expiredAccess = "{\"code\":\"TOKEN_EXPIRED\",\"message\":\"access token has expired\"}\n"

    // withConnect preserves http.Error's body and nosniff but sets JSON and no-store.
    private fun isPresenceExpiry(response: Response): Boolean {
        if (!response.cacheControl.noStore || response.header("X-Content-Type-Options") != "nosniff" ||
            response.header("Content-Type") != "application/json") return false
        val source = response.body.source()
        return !source.request(expiredAccess.length + 1L) && source.readUtf8() == expiredAccess
    }

    /** Exact pre-handler error emitted by Go auth.Middleware, not arbitrary HTTP 401 text. */
    private fun isLibraryAuthRefusal(response: Response): Boolean {
        val content = response.body.contentType()
        if (content?.type != "text" || content.subtype != "plain" || content.charset() != Charsets.UTF_8 ||
            response.header("X-Content-Type-Options") != "nosniff") return false
        val source = response.body.source()
        if (source.request(161)) return false
        return when (source.readUtf8()) {
            expiredAccess,
            "{\"code\":\"UNAUTHORIZED\",\"message\":\"invalid access token\"}\n",
            "{\"code\":\"UNAUTHORIZED\",\"message\":\"invalid user ID in token\"}\n",
            "{\"code\":\"UNAUTHORIZED\",\"message\":\"missing authorization header\"}\n",
            "{\"code\":\"UNAUTHORIZED\",\"message\":\"invalid authorization header format\"}\n" -> true
            else -> false
        }
    }
    private fun wire(path: String, method: String = "GET", body: JsonObject? = null, access: String? = null, dispatchValid: (() -> Boolean)? = null, headers:Map<String,String> = emptyMap(), emptyBody:Boolean=false, rawJson:String?=null, calls:DiscoveryCalls?=null, responseValid:(()->Boolean)?=null, originalImport:Boolean=false, originalBody:RequestBody?=null, libraryRemovalAccepted:(()->Unit)?=null, presenceRotation:Boolean=false, valid: () -> Boolean): Reply {
        if (!valid()) {
            if (originalBody != null) throw OriginalUploadNotAdmitted()
            throw SafeFailure(SafeFailure.Reason.Retired)
        }
        val pathOnly=path.substringBefore('?')
        require(path.startsWith("/") && !path.startsWith("//") && '#' !in path && '\\' !in pathOnly)
        require(pathOnly.split('/').none {part->
            val segment=part.lowercase().replace("%2e",".")
            segment in setOf(".","..") || "%2f" in segment || "%5c" in segment
        })
        val url = (session.endpoint.identity + path).toHttpUrlOrNull() ?: throw SafeFailure(SafeFailure.Reason.Endpoint)
        val discoverBrowse=method=="GET"&&isDiscoverBrowsePath(pathOnly)
        val playAlong=PLAY_ALONG_PATH.matches(pathOnly)
        val radio=method=="POST"&&path==RadioRecommendationsJson.PATH
        val playbackOpen = calls != null && method == "POST" && path == "/playback/urls"
        val personalReadOrWrite = pathOnly in tastePaths
        val music = method == "GET" && musicRead.matches(pathOnly) || method == "POST" && musicAdd.matches(path)
        // Both wait on YouTube and SoundCloud before the first byte.
        val searchesUploads = music && (method == "POST" || pathOnly.endsWith("/uploads"))
        val indexed = music || personalReadOrWrite || indexRead.matches(pathOnly) || indexWrite.matches(pathOnly) ||
            method == "GET" && pathOnly == "/discovery/podcasts"
        val presenceWrite = method == "POST" && path == "/me/devices" ||
            method == "PUT" && devicePath.matches(path)
        val singleExchange=presenceWrite||presenceRotation||indexed||playbackOpen||discoverBrowse||playAlong||radio||method=="GET"&&(pathOnly=="/discovery/search"||pathOnly=="/discovery/catalog"||pathOnly=="/me/discovery/releases")
        val guard: () -> Boolean = if (dispatchValid is LibraryMutationAdmission) {
            LibraryMutationAdmission { isCanceled -> valid() && dispatchValid.admit(isCanceled) }
        } else {
            { valid() && (dispatchValid?.invoke() ?: true) }
        }
        val sourceSave = method == "POST" && indexWrite.matches(pathOnly) && pathOnly.endsWith("/save") && body?.get("sourceId") != null
        val requestGuard = WireGuard(originalImport, singleExchange, originalUpload = originalBody != null,
            preparesRecording = sourceSave, searchesUploads = searchesUploads, valid = guard)
        val request = Request.Builder().url(url).tag(WireGuard::class.java,requestGuard).header("Accept","application/json")
        val enrichment = method == "POST" && path == LOCAL_ENRICHMENT_PATH
        if (indexed) request.cacheControl(CacheControl.Builder().noCache().noStore().build())
        if (enrichment) request.header("Cache-Control", "no-store")
        if (access != null) request.header("Authorization","Bearer $access")
        headers.forEach {(name,value)->
            require(name=="Idempotency-Key" || name=="X-SoundQ-Radar-Policy"&&value=="recording-radar-v2"&&path=="/me/discovery/releases"&&method=="GET")
            request.header(name,value)
        }
        require(rawJson==null || path=="/mix-plans/import" && method=="POST" && body==null && !emptyBody)
        require(originalBody==null || originalImport && path=="/library/uploads" && method=="POST" && body==null && rawJson==null && !emptyBody)
        val content = if (method in listOf("GET","HEAD")) null else originalBody ?: (rawJson ?: if(emptyBody)"" else body?.toString() ?: "{}").toRequestBody("application/json".toMediaType())
        // OkHttp can follow up a 503 Retry-After: 0 even with connection retries disabled.
        // A reviewed Enrich lookup authorizes one request body, including under that response.
        request.method(method, if (presenceWrite || presenceRotation || playbackOpen || enrichment || (indexed || playAlong) && method=="POST") object : RequestBody() {
            private val delegate = requireNotNull(content)
            override fun contentType() = delegate.contentType()
            override fun contentLength() = delegate.contentLength()
            override fun isOneShot() = true
            override fun writeTo(sink: okio.BufferedSink) = delegate.writeTo(sink)
        } else content)
        val call=http.newCall(request.build())
        // A terminal synchronous Call can fail at connect/TLS before reaching the sole header gate.
        // Only this bound original upload may turn that absence into a no-entry certificate.
        fun uploadNotEntered() = requestGuard.originalUpload && call.isExecuted() &&
            call.request().tag(WireGuard::class.java) === requestGuard && !requestGuard.uploadEntered
        fun ownsNetworkReply(response: Response): Boolean {
            val sent = response.networkResponse?.takeIf { it.code == response.code }?.request ?: return false
            val submitted = call.request()
            return response.cacheResponse == null && sent.tag(WireGuard::class.java) === requestGuard &&
                sent.url == submitted.url && sent.method == submitted.method &&
                sent.header("Authorization") == submitted.header("Authorization") &&
                sent.header("Idempotency-Key") == submitted.header("Idempotency-Key")
        }
        if(originalImport)call.timeout().timeout(if(method=="POST")100 else 32,TimeUnit.SECONDS)
        if(sourceSave)call.timeout().timeout(CATALOG_CALL_SECONDS, TimeUnit.SECONDS)
        if(searchesUploads)call.timeout().timeout(UPLOAD_SEARCH_SECONDS + 5L, TimeUnit.SECONDS)
        val cancel=call::cancel
        if(calls!=null&&!calls.track(cancel))throw SafeFailure(SafeFailure.Reason.Retired)
        try {
            call.execute().use { response ->
                if (uploadNotEntered() || indexed && !ownsNetworkReply(response)) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                // Take custody of narrow producer evidence before checking the old presentation scope.
                if (response.code == 204 && libraryRemovalAccepted != null) {
                    if (!ownsNetworkReply(response)) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                    libraryRemovalAccepted()
                }
                if (response.code == 401 && requestGuard.originalUpload && ownsNetworkReply(response) &&
                    response.cacheControl.isPrivate && response.cacheControl.noStore && response.header("ETag") == null &&
                    isLibraryAuthRefusal(response))
                    return Reply(401, buildJsonObject {}, libraryAuthRefusal = true)
                if (!(responseValid?.invoke() ?: valid())) throw SafeFailure(SafeFailure.Reason.Retired)
                if (response.code == 204 && libraryRemovalAccepted != null) return Reply(204, buildJsonObject {})
                if (response.code in 300..399) throw SafeFailure(SafeFailure.Reason.Endpoint)
                // Only an authenticated, current response from this server can enable the optional
                // source. The header is also present on a not-yet-published music catalog.
                if (method == "GET" && access != null && (pathOnly == "/catalog/releases" || pathOnly == "/catalog/search" ||
                        pathOnly == "/discover/music" && response.headers("X-SoundQ-Sources").isNotEmpty()) &&
                    response.code != 401 && response.code != 403 && ownsNetworkReply(response)) {
                    val sources = response.headers("X-SoundQ-Sources")
                    if (sources.isNotEmpty() || response.code == 200 || response.code == 404)
                        rss.value = sources.any { value -> value.split(',').any { it.trim() == "rss" } }
                }
                if (response.code == 401 && presenceWrite)
                    return Reply(401, buildJsonObject {}, presenceExpired = ownsNetworkReply(response) && isPresenceExpiry(response))
                if (response.code == 401 && method == "DELETE" && dispatchValid is LibraryMutationAdmission)
                    return Reply(401, buildJsonObject {}, libraryAuthRefusal = isLibraryAuthRefusal(response))
                if(playAlong && response.code!=401) {
                    val status=response.code
                    val success=status in 200..299
                    val jsonType=response.body.contentType()?.let {it.type=="application"&&it.subtype=="json"}==true
                    if(success && (!jsonType||!response.cacheControl.isPrivate||!response.cacheControl.noStore))
                        throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                    val source=response.body.source()
                    val limit=if(success)2_000_000L else 1024L
                    val parsed=if(jsonType && !source.request(limit+1)) {
                        val text=source.readByteArray().decodeToString(throwOnInvalidSequence=true)
                        // Producer schema has a fixed, shallow shape. Bound parser nesting too.
                        requireBoundedJsonDepth(text)
                        json.parseToJsonElement(text).jsonObject
                    } else if(success) throw SafeFailure(SafeFailure.Reason.InvalidResponse) else buildJsonObject {}
                    if(!valid())throw SafeFailure(SafeFailure.Reason.Retired)
                    val error=(parsed["code"] as? JsonPrimitive)?.takeIf {it.isString}?.content
                        ?.takeIf {status==409&&it=="SOURCE_CHANGED"||status==404&&it=="PLAY_ALONG_DISABLED"||status==503&&it=="CHORD_WORKER_BUSY"}
                    val retry=if(error=="CHORD_WORKER_BUSY")response.header("Retry-After")?.toIntOrNull()?.takeIf {it in 1..120} else null
                    return Reply(status,if(success)parsed else buildJsonObject {error?.let {put("code",it)}},retryAfterSeconds=retry)
                }
                if(originalImport && response.code!=401) {
                    if(!response.cacheControl.isPrivate||!response.cacheControl.noStore||response.header("ETag")!=null||
                        response.body.contentType()?.let {it.type=="application"&&it.subtype=="json"}!=true)throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                    val source=response.body.source()
                    if(source.request(8193))throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                    val parsed=json.parseToJsonElement(source.readByteArray().decodeToString(throwOnInvalidSequence=true)).jsonObject
                    if(!valid())throw SafeFailure(SafeFailure.Reason.Retired)
                    if(response.code in 200..299)return Reply(response.code,parsed)
                    // Do not retain server messages or any other error fields.
                    val code=(parsed["code"] as? JsonPrimitive)?.takeIf {it.isString}?.content
                        ?.takeIf {it in setOf("NOT_FOUND","INVALID_UPLOAD","UPLOAD_TOO_LARGE","UPLOAD_MEDIA")}
                    return Reply(response.code,buildJsonObject {code?.let {put("code",it)}})
                }
                // Never parse/display server error text, which can echo sensitive input.
                if (response.code !in 200..299) {
                    if (music) {
                        // An authenticated reply decides both. 401 stays with the shared refresh below.
                        val missing = routeMissing(response)
                        return Reply(response.code, buildJsonObject {}, musicRouteMissing = missing,
                            musicRefusal = if (missing || response.code == 401) null else musicRefusal(response))
                    }
                    if (playbackOpen && response.code in listOf(502, 503, 504) &&
                        (response.headers("Retry-After").isEmpty() || response.headers("Retry-After") == listOf("0")))
                        throw SafeFailure(SafeFailure.Reason.ServiceUnavailable)
                    val collection = method == "GET" && (pathOnly == "/catalog/search" || pathOnly == "/catalog/releases")
                    val catalogRadio = radio && body?.get("sources") == JsonPrimitive("catalog")
                    if (response.code == 404 && (collection || catalogRadio)) {
                        val absent = indexAbsent(response, allowLegacyRoute = collection)
                        val available = collection && absent && response.body.contentType()?.type == "application" &&
                            response.headers("X-SoundQ-Sources").any { it.split(',').any { name -> name.trim() == "recordings" } }
                        return Reply(404, buildJsonObject {}, unpublishedIndex = absent, sourceSearch = available)
                    }
                    if (method == "GET" && pathOnly == "/discovery/catalog" && response.code == 503) {
                        val busy = try {
                            val type = response.body.contentType()
                            val source = response.body.source()
                            if (type?.type != "application" || type.subtype != "json" || source.request(513)) false else {
                                val text = source.readByteArray().decodeToString(throwOnInvalidSequence = true)
                                requireBoundedJsonDepth(text)
                                val error = json.parseToJsonElement(text).jsonObject
                                error["code"] == JsonPrimitive("CATALOG_UNAVAILABLE") && error["busy"] == JsonPrimitive(true)
                            }
                        } catch (_: Exception) { false }
                        return Reply(503, buildJsonObject {}, catalogBusy = busy)
                    }
                    // Only this collection GET recognizes the bounded Go ServeMux route-miss
                    // marker. Entity 404s and other error bodies never grant fallback.
                    if(method=="GET"&&pathOnly=="/discovery/catalog"&&response.code==404) {
                        val marker="404 page not found\n"
                        val missing=response.body.contentType()?.let {it.type=="text"&&it.subtype=="plain"}==true&&
                            response.body.source().let {!it.request(marker.length+1L)&&it.readUtf8()==marker}
                        return Reply(404,buildJsonObject {},missingDiscoverCatalogRoute=missing)
                    }
                    // Only exchange admits a bounded declared code. No message/hash/body survives.
                    val membership=method=="POST" && Regex("^/catalog/recordings/[0-9a-f-]{36}/membership$").matches(path)
                    if(membership) {
                        val safe=try {val source=response.body.source();if(source.request(8193))null else com.soundq.android.data.catalog.CatalogMembershipJson.refusal(response.code,json.parseToJsonElement(source.readUtf8()).jsonObject)}catch(_:Exception){null}
                        return Reply(response.code,if(safe==null)buildJsonObject {} else buildJsonObject {put("membershipCode",safe.name)})
                    }
                    val exchange=path=="/mix-plans/import" || Regex("^/mix-plans/[0-9a-f-]{36}/export$").matches(path)
                    val code=if(exchange && response.code in setOf(400,403,404,409,413,422)) try {
                        val source=response.body.source()
                        if(source.request(8193))null else {
                            val declared=json.parseToJsonElement(source.readUtf8()).jsonObject["code"]?.jsonPrimitive?.takeIf {v->v.isString}?.content
                            com.soundq.android.data.mix.ExchangeRefusal.Code.entries.firstOrNull {it.name==declared}
                        }
                    } catch(_:Exception){null} else null
                    return Reply(response.code,if(code==null)buildJsonObject {} else buildJsonObject {put("code",code.name)})
                }
                val source = response.body.source()
                // Enrichment, canonical analysis and typed edition tracklists have their own byte caps.
                // Auth, endpoint and retirement fences apply regardless of response size.
                val responseLimit = when {
                    // 40 entries, each with four 2,048-byte labels escaped up to sixfold,
                    // 128 quoted artist UUIDs and room for IDs, date, reason and JSON framing.
                    pathOnly == "/me/discovery/picks" -> 2304L * 1024
                    // Ten pairs of 2,000-byte labels can expand sixfold in Go JSON.
                    pathOnly == "/me/discovery/starters" -> 256L * 1024
                    // Up to nine 400-byte samples across both imports and the combined profile.
                    // Go JSON escapes some single-byte characters to six bytes.
                    personalReadOrWrite -> 32L * 1024
                    enrichment->32768L
                    method=="GET"&&path=="/me/discovery/releases"->262144L
                    discoverBrowse&&pathOnly.endsWith("/tracklist") || pathOnly.startsWith("/discover/releases/")->4L * 1024 * 1024
                    method=="GET"&&Regex("^/tracks/[1-9][0-9]*/analysis$").matches(path)->16L * 1024 * 1024
                    else->2_000_000L
                }
                if (source.request(responseLimit + 1)) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                val text = if (radio || indexed) {
                    val jsonType = response.body.contentType()?.let { it.type == "application" && it.subtype == "json" } == true
                    if (!jsonType || (radio || personalReadOrWrite) && (!response.cacheControl.isPrivate || !response.cacheControl.noStore))
                        throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                    val bytes = source.readByteArray()
                    try { bytes.decodeToString(throwOnInvalidSequence = true).also(::requireBoundedJsonDepth) }
                    catch (_: java.nio.charset.CharacterCodingException) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
                } else source.readUtf8()
                val parsed = if (text.isBlank()) buildJsonObject {} else json.parseToJsonElement(text).jsonObject
                if (!(responseValid?.invoke() ?: valid())) throw SafeFailure(SafeFailure.Reason.Retired)
                return Reply(response.code, parsed, text)
            }
        } catch (e: java.io.IOException) {
            if (uploadNotEntered()) throw OriginalUploadNotAdmitted()
            if (e is SafeFailure || e is ImportRefreshRead.NotSent) throw e
            if (playbackOpen && !call.isCanceled() && (e is java.io.EOFException || e is java.net.SocketException))
                throw SafeFailure(SafeFailure.Reason.Network)
            throw SafeFailure(if (method == "GET" || radio || e is java.net.UnknownHostException) SafeFailure.Reason.Network else SafeFailure.Reason.Uncertain)
        } catch (_: Exception) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
        finally {calls?.untrack(cancel)}
    }
    fun authenticate(email: String, password: String, username: String? = null): Boolean {
        if (session.state.value is AuthState.SaveRequired) return session.retrySave()
        val intent = session.beginAuthentication() ?: return false
        return try {
            val body = buildJsonObject { put("email",email.trim()); put("password",password); if (username != null) put("username",username) }
            val result = wire(if (username == null) "/auth/login" else "/auth/register", "POST", body, valid = {session.owns(intent)})
            if (result.code !in 200..299) { session.failure(intent,SafeFailure.Reason.Refused); false }
            else session.accept(intent,tokens(result.body))
        } catch (e: SafeFailure) { session.failure(intent,e.reason, e.reason in listOf(SafeFailure.Reason.Uncertain,SafeFailure.Reason.InvalidResponse)); false }
    }
    fun restore(): Boolean = session.restore { refresh(it) }
    fun restoreOnline(ticket:AccountSession.OnlineRestoreTicket):Boolean = session.restoreOnline(ticket) {refresh(it)}
    private fun refresh(scope: AccountScope, access: String? = null, routeValid: () -> Boolean = { true }, joinDiscoverySave:Boolean=false, presenceRotation:Boolean=false): Boolean = session.refreshExchange(scope,access,joinDiscoverySave) { token ->
        var dispatched = false
        var refused = false
        try {
            val result = wire("/auth/refresh", "POST", payload("refreshToken" to token), presenceRotation = presenceRotation,
                dispatchValid = {
                    // The route can reopen before the refusal reaches the caller.
                    val allowed = routeValid() && session.remoteCurrent(scope)
                    if (allowed) dispatched = true else refused = true
                    allowed
                },
                valid = { session.rotationCurrent(scope) })
            if (result.code !in 200..299) throw SafeFailure(SafeFailure.Reason.Refused)
            RefreshExchange.Rotated(tokens(result.body))
        } catch (error: SafeFailure) {
            if (refused && !dispatched && error.reason == SafeFailure.Reason.Retired && session.rotationCurrent(scope))
                RefreshExchange.Undispatched
            else throw error
        }
    }
    private fun authorized(scope: AccountScope, path: String, method: String = "GET", body: JsonObject? = null, readOnly: Boolean = method == "GET", valid: () -> Boolean = { true }, expectedStatus: Int? = null, acceptedStatuses:Set<Int>? = null, dispatchValid: (() -> Boolean)? = null, allowMissing: Boolean = false, headers:Map<String,String> = emptyMap(), emptyBody:Boolean=false, privateFeature: Boolean = false, rawJson:String?=null, calls:DiscoveryCalls?=null, received:((String)->Unit)?=null, previewRecording:String?=null, importRead:ImportRefreshRead?=null, playAlongReply:((Reply)->Unit)?=null): JsonObject {
        if (!valid()) throw SafeFailure(SafeFailure.Reason.Retired)
        val access = importRead?.access(session,scope) ?: session.access(scope)
        val discoveryRead=method=="GET"&&(path in tasteReads||indexRead.matches(path.substringBefore('?'))||musicRead.matches(path.substringBefore('?'))||path.startsWith("/discovery/podcasts?")||path.startsWith("/discovery/search?")||path.startsWith("/discovery/catalog?")||isDiscoverBrowsePath(path.substringBefore('?'))||
            (previewRecording!=null&&path=="/catalog/recordings/$previewRecording/source"))
        val playback = calls?.takeIf { method == "POST" && path == "/playback/urls" }
        fun exchange(bearer:String, admit:(()->Boolean)?):Reply = if(discoveryRead) {
            // Search and typed browse GETs, plus the pending Radar preview's exact
            // recording GET, may finish after a sibling saves its rotated bearer.
            // Ordinary Add lookup and resolve POST do not borrow this custody.
            wire(path,access=bearer,calls=calls,dispatchValid={session.discoveryDispatchCurrent(scope,bearer)},
                responseValid={valid()&&session.awaitDiscoveryRead(scope)&&valid()},valid=valid)
        } else if (method == "POST" && (path in tasteWrites || path == RadioRecommendationsJson.PATH || indexWrite.matches(path) || musicAdd.matches(path))) {
            wire(path, method, body, bearer, calls = calls,
                dispatchValid = { session.discoveryDispatchCurrent(scope, bearer) && (admit?.invoke() ?: true) },
                valid = { session.remoteCurrent(scope) && valid() })
        } else if (playback != null) {
            wire(path,method,body,bearer,calls=playback,dispatchValid={session.discoveryDispatchCurrent(scope,bearer)},
                responseValid={playback.awaitPlaybackRead(scope,valid)},valid=valid)
        } else if(importRead!=null) {
            // Only this GET can retain proof of a credential refusal before the first
            // network-chain admission. Response retirement never supplies that proof.
            wire(path,access=bearer,dispatchValid={importRead.enter(session,scope)},
                responseValid={session.remoteCurrent(scope)&&valid()},valid=valid)
        } else wire(path,method,body,bearer,admit,headers,emptyBody,rawJson,calls) {session.remoteCurrent(scope) && valid()}
        var result = exchange(access,dispatchValid)
        if (!valid()) throw SafeFailure(SafeFailure.Reason.Retired)
        // Leave the failed write rejected. The next scheduled tick builds a fresh report.
        if (result.presenceExpired) {
            refresh(scope, access, valid, presenceRotation = true)
        } else if (result.code == 401 && (readOnly || musicAdd.matches(path)) && refresh(scope,access,valid,joinDiscoverySave=discoveryRead)) {
            if (!valid()) throw SafeFailure(SafeFailure.Reason.Retired)
            // The auth check refused before any handler ran, so sending an Add again is not a replay.
            result = exchange(session.access(scope),null)
        }
        if (!valid()) throw SafeFailure(SafeFailure.Reason.Retired)
        if(discoveryRead) {
            if(!session.awaitDiscoveryRead(scope)||!valid())throw SafeFailure(SafeFailure.Reason.Retired)
        } else session.checkScope(scope)
        if(playAlongReply!=null) {
            check(PLAY_ALONG_PATH.matches(path.substringBefore('?')))
            playAlongReply(result)
            return result.body
        }
        if (discoveryRead && (result.code == 200 || result.code == 404)) {
            when (path.substringBefore('?')) {
                "/catalog/search", "/catalog/releases" -> recordings.value = scope.takeIf { result.sourceSearch }
            }
        }
        if (result.unpublishedIndex) throw NoCatalogSnapshot()
        if (result.musicRouteMissing) throw com.soundq.android.data.discovery.MusicRouteMissing()
        result.musicRefusal?.let { refusal ->
            if (method == "POST" && refusal.reason == com.soundq.android.data.discovery.MusicRefusal.Other && result.code >= 500)
                throw SafeFailure(SafeFailure.Reason.Uncertain)
            throw refusal
        }
        if(result.missingDiscoverCatalogRoute)throw DiscoveryCatalogRouteMissing()
        if (result.catalogBusy) throw DiscoveryCatalogBusy()
        if (privateFeature && result.code !in 200..299) throw com.soundq.android.data.connect.FeatureFailure(result.code)
        if (allowMissing && result.code == 404) throw PlaylistMissing()
        if (result.code !in 200..299) {
            if (method == "POST" && path == RadioRecommendationsJson.PATH && (result.code == 404 || result.code >= 500))
                throw SafeFailure(SafeFailure.Reason.ServiceUnavailable)
            if(method=="GET" && path.startsWith("/me/plays/recent?continuation=true&") && result.code==409)
                throw com.soundq.android.data.home.RecentChanged()
            if(method=="POST" && Regex("^/catalog/recordings/[0-9a-f-]{36}/membership$").matches(path)) {
                val code=result.body["membershipCode"]?.jsonPrimitive?.content?.let {com.soundq.android.data.catalog.CatalogMembershipRefusal.Code.valueOf(it)}
                if(code!=null)throw com.soundq.android.data.catalog.CatalogMembershipRefusal(code)
                if(result.code in setOf(404,503))throw com.soundq.android.data.catalog.CatalogMembershipRefusal(com.soundq.android.data.catalog.CatalogMembershipRefusal.Code.UNAVAILABLE)
            }
            result.body["code"]?.jsonPrimitive?.content?.let {code ->
                throw com.soundq.android.data.mix.ExchangeRefusal(com.soundq.android.data.mix.ExchangeRefusal.Code.valueOf(code))
            }
            if(path=="/mix-plans/import" && result.code in setOf(400,413,422))throw com.soundq.android.data.mix.ExchangeAdmissionRefused()
            val acquisition=path.startsWith("/research-jobs")||path.startsWith("/playlist-imports")||path=="/queue"
            throw SafeFailure(when {acquisition&&result.code==429->SafeFailure.Reason.Capacity;acquisition&&result.code==503->SafeFailure.Reason.ServiceUnavailable;result.code>=500&&!readOnly->SafeFailure.Reason.Uncertain;else->SafeFailure.Reason.Refused})
        }
        if(acceptedStatuses!=null&&result.code !in acceptedStatuses)throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        if (expectedStatus != null && result.code != expectedStatus) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        received?.invoke(result.text)
        return result.body
    }
    internal fun tasteExchange(scope: AccountScope, path: String, body: JsonObject?, calls: DiscoveryCalls,
        valid: () -> Boolean): JsonObject {
        require(path in if (body == null) tasteReads else tasteWrites)
        return authorized(scope, path, if (body == null) "GET" else "POST", body, valid = valid,
            calls = calls, expectedStatus = 200, privateFeature = true)
    }

    internal fun indexExchange(scope: AccountScope, path: String, body: JsonObject? = null, calls: DiscoveryCalls? = null,
        dispatch: (() -> Boolean)? = null, valid: () -> Boolean): JsonObject {
        val read = body == null
        require(if (body == null) indexRead.matches(path.substringBefore('?'))
            else indexWrite.matches(path) && dispatch != null)
        return authorized(scope, path, if (body == null) "GET" else "POST", body, readOnly = read, valid = valid,
            calls = calls, expectedStatus = 200, privateFeature = read || path.endsWith("/soulseek"), dispatchValid = dispatch)
    }

    /** Discover's music reads, and Add. An Add is sent once; an unknown outcome is the caller's to show, never to repeat. */
    internal fun musicExchange(scope: AccountScope, path: String, body: JsonObject? = null, calls: DiscoveryCalls? = null,
        dispatch: (() -> Boolean)? = null, valid: () -> Boolean): JsonObject {
        val read = body == null
        require(if (read) musicRead.matches(path.substringBefore('?')) else musicAdd.matches(path) && dispatch != null)
        return authorized(scope, path, if (read) "GET" else "POST", body, readOnly = read, valid = valid, calls = calls,
            acceptedStatuses = if (read) setOf(200) else setOf(200, 201), dispatchValid = dispatch)
    }

    /** Feature-local transport through the canonical auth/refresh and dispatch fence. */
    internal fun privateExchange(scope:AccountScope,path:String,method:String="GET",body:JsonObject?=null,status:Int=200,valid:()->Boolean):JsonObject {
        require(path=="/me/devices" || devicePath.matches(path) || path=="/jams" || Regex("^/jams/[0-9a-f-]{36}(/(host|invites)|/requests/[0-9a-f-]{36}(/approval)?)?$").matches(path))
        return authorized(scope,path,method,body,valid=valid,expectedStatus=status,privateFeature=true)
    }
    /** Released original import routes, admitted only for a disposable loopback fixture. */
    internal fun originalImportTransport(writes:Boolean):OriginalImportTransport {
        require(session.endpoint.base.host=="127.0.0.1")
        return WireOriginalImportTransport(session.endpoint.identity) {scope,path,body,operation,current->
            val upload=body!=null
            require(when {
                upload -> writes && path == "/library/uploads" && operation != null && current != null
                current != null -> operation == null && Regex("^/library/uploads/[0-9a-f-]{36}$").matches(path)
                else -> operation == null && Regex("^/library/tracks/[1-9][0-9]*$").matches(path)
            })
            var entered = false
            fun exchange(access:String):Reply = wire(path,if(upload)"POST"else "GET",access=access,
                headers=operation?.let {mapOf("Idempotency-Key" to it.toString())}.orEmpty(),
                originalImport=true,originalBody=body,
                dispatchValid=if(current!=null) LibraryMutationAdmission { isCanceled ->
                    if (entered) false
                    else if (!requireNotNull(current).invoke() || isCanceled()) false
                    else { entered = true; true }
                } else null) {session.remoteCurrent(scope)}
            val access = try { session.access(scope) } catch (failure: SafeFailure) {
                if (upload && failure.reason == SafeFailure.Reason.Retired) throw OriginalUploadNotAdmitted()
                throw failure
            }
            val first=exchange(access)
            // Only ordinary exact membership is read-only. Never replay a commit-capable status GET.
            val result=if(current==null&&first.code==401&&refresh(scope,access))exchange(session.access(scope))else first
            if (!result.libraryAuthRefusal) session.checkRemote(scope)
            WireOriginalImportTransport.Reply(result.code, result.body, result.libraryAuthRefusal)
        }
    }
    /** One disclosed lookup, without a 401 refresh/replay or transport follow-up. */
    internal fun localEnrichment(scope: AccountScope, terms: LocalEnrichmentTerms, calls: DiscoveryCalls, valid: () -> Boolean): LocalEnrichmentReply {
        val dispatched = java.util.concurrent.atomic.AtomicBoolean(false)
        return try {
            val body = authorized(scope, LOCAL_ENRICHMENT_PATH, "POST", terms.json(), readOnly = false,
                expectedStatus = 200, privateFeature = true, calls = calls, valid = valid,
                dispatchValid = { dispatched.compareAndSet(false, true) })
            LocalEnrichmentReply.decode(body)
        } catch (error: com.soundq.android.data.connect.FeatureFailure) {
            when (error.status) {
                404 -> LocalEnrichmentReply.Disabled
                401, 403 -> LocalEnrichmentReply.SignIn
                400, 413, 415 -> LocalEnrichmentReply.InvalidTerms
                429 -> LocalEnrichmentReply.Busy
                else -> LocalEnrichmentReply.Unavailable
            }
        } catch (error: SafeFailure) {
            if (error.reason == SafeFailure.Reason.Retired) throw error
            LocalEnrichmentReply.Unavailable
        }
    }
    /** Narrow nearby metadata read through the sole authenticated client. */
    fun nearbyTracks(scope:AccountScope,query:com.soundq.android.data.harmonic.HarmonicQuery,valid:()->Boolean):com.soundq.android.data.harmonic.NearbyResult {
        require(query.bpm.isFinite()&&query.bpm>0&&query.bpm<=300&&query.tolerance.isFinite()&&query.tolerance in 0.0..50.0&&com.soundq.android.data.harmonic.normalizeHarmonicKey(query.camelot)==query.camelot)
        val url=session.endpoint.base.newBuilder().addQueryParameter("bpm",query.bpm.toString()).addQueryParameter("camelot",query.camelot).addQueryParameter("tolerance",query.tolerance.toString()).apply {if(query.history)addQueryParameter("order","history")}.build()
        val body=try {authorized(scope,"/tracks/nearby?"+url.encodedQuery,valid=valid,expectedStatus=200,allowMissing=true)}
            catch(_:PlaylistMissing){throw com.soundq.android.data.harmonic.NearbyDisabled()}
        return com.soundq.android.data.harmonic.NearbyJson.parse(body)
    }
    /** One network entry, including response-driven OkHttp follow-ups. Never refresh/replay this POST. */
    fun catalogMembership(scope:AccountScope,recording:com.soundq.android.data.catalog.RecordingMbid,track:Long,valid:()->Boolean,dispatchValid:()->Boolean) {
        com.soundq.android.data.catalog.canonicalMembershipId(recording.value);com.soundq.android.data.catalog.canonicalMembershipId(scope.accountId);require(track>0)
        val entered=java.util.concurrent.atomic.AtomicBoolean(false)
        val body=authorized(scope,"/catalog/recordings/${recording.value}/membership","POST",buildJsonObject {put("trackId",track)},readOnly=false,valid=valid,expectedStatus=200,
            dispatchValid={valid()&&entered.compareAndSet(false,true)&&dispatchValid()})
        com.soundq.android.data.catalog.CatalogMembershipJson.ack(body,recording,scope.accountId,track)
    }
    /**
     * One track by its ID, or null when this account does not have it. It costs one row however long the Library is, and
     * tells nobody either. A server from before the filter answers with other songs, which says nothing.
     */
    internal fun libraryTrack(scope:AccountScope,id:TrackId,valid:()->Boolean):Track? {
        val asked=presence.now()
        val body=authorized(scope,"/library?track_id=${id.value}&limit=100&offset=0&fields=id,title,artist,album,duration_ms,is_liked,cover_art_url,artwork_url,has_metadata_override,mb_verified",valid=valid,expectedStatus=200)
        val (rows,total)=com.soundq.android.data.trackdetails.TrackDetailsJson.page(body,0)
        if(rows.size!=total||rows.any {it.track.id!=id}||!valid())throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        presence.track(scope,asked,id,rows.isNotEmpty())
        return rows.singleOrNull()?.track
    }
    fun trackDetailsSnapshot(scope:AccountScope,id:TrackId,valid:()->Boolean):com.soundq.android.data.trackdetails.TrackDetails? {
        val found=libraryRows(scope,setOf(id),valid)[id] ?: return null
        // A parsed account Library row is ownership evidence, unlike a job/POST ACK.
        // Publish before optional playlist confirmation; never infer source/recording equivalence.
        if(!valid())throw SafeFailure(SafeFailure.Reason.Retired)
        session.checkRemote(scope)
        libraryOwnershipReadback(scope)
        return found
    }
    /**
     * Reads the Library for these tracks and tells nobody. Whatever reacts to a Library change must read through here:
     * reading through [trackDetailsSnapshot] would announce another change, and never end.
     */
    internal fun libraryRows(scope:AccountScope,ids:Set<TrackId>,valid:()->Boolean):Map<TrackId,com.soundq.android.data.trackdetails.TrackDetails> {
        if(ids.isEmpty())return emptyMap()
        val asked=presence.now()
        var offset=0
        var size:Int?=null
        val seen=mutableSetOf<TrackId>()
        val found=mutableMapOf<TrackId,com.soundq.android.data.trackdetails.TrackDetails>()
        repeat(1000) {
            val body=authorized(scope,"/library?limit=100&offset=$offset&sort=added_at&order=desc&fields=id,title,artist,album,duration_ms,is_liked,cover_art_url,artwork_url,mb_verified,has_metadata_override,mb_recording_id,mb_suggestions,codec,bitrate_kbps,sample_rate_hz,channels,source_url",valid=valid,expectedStatus=200)
            val (rows,total)=com.soundq.android.data.trackdetails.TrackDetailsJson.page(body,offset)
            rows.forEach {row->if(!seen.add(row.track.id))throw SafeFailure(SafeFailure.Reason.InvalidResponse);if(row.track.id in ids)found[row.track.id]=row}
            offset+=rows.size
            size=total.takeIf {size==null||size==it} ?: -1
            if(found.size==ids.size||offset>=total) {
                if(valid())presence.read(scope,asked,seen,whole=seen.size==size)
                return found
            }
            if(rows.isEmpty())throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        }
        throw SafeFailure(SafeFailure.Reason.InvalidResponse)
    }
    fun trackDetailsAnalysis(scope:AccountScope,id:TrackId,valid:()->Boolean):com.soundq.android.data.trackdetails.AnalysisDetail? = try {
        com.soundq.android.data.trackdetails.AnalysisJson.parse(authorized(scope,"/tracks/${id.value}/analysis",valid=valid,expectedStatus=200,allowMissing=true),id)
    } catch(_:PlaylistMissing){null}
    fun trackDetailsCorrectAnalysis(scope:AccountScope,id:TrackId,base:com.soundq.android.data.trackdetails.AnalysisDetail,correction:com.soundq.android.data.trackdetails.AnalysisCorrection,valid:()->Boolean) {
        val body=authorized(scope,"/tracks/${id.value}/analysis/overrides","PATCH",com.soundq.android.data.trackdetails.AnalysisJson.request(base,correction),valid=valid,expectedStatus=200)
        val accepted=com.soundq.android.data.trackdetails.AnalysisJson.parse(body,id)
        com.soundq.android.data.trackdetails.AnalysisJson.acknowledgement(accepted,base,correction)
    }
    fun trackDetailsVerify(scope:AccountScope,id:TrackId,action:com.soundq.android.data.trackdetails.VerificationAction,valid:()->Boolean):List<com.soundq.android.data.trackdetails.MatchSuggestion> {
        val (path,payload)=com.soundq.android.data.trackdetails.TrackDetailsJson.verificationRequest(action)
        val body=authorized(scope,"/tracks/${id.value}/$path","POST",payload,readOnly=false,valid=valid,expectedStatus=200)
        return com.soundq.android.data.trackdetails.TrackDetailsJson.verificationAck(body,id,action)
    }
    internal fun libraryRemovalFenceStatus(scope: AccountScope, id: TrackId) =
        observeLibraryRemovalFence(scope, id) { it?.status }
    internal fun <T> observeLibraryRemovalFence(scope: AccountScope, id: TrackId, publish: (LibraryRemovalFence?) -> T): T {
        val imports = originalImports() ?: return publish(null)
        return imports.observeRemovalFence(scope, id, publish)
    }
    internal fun retryUnenteredLibraryRemoval(scope: AccountScope, id: TrackId, valid: () -> Boolean) =
        originalImports()?.retryRemovalSettlement(scope, id, valid, retractionOnly = true) != null

    internal fun retryLibraryRemovalSettlement(scope: AccountScope, id: TrackId, valid: () -> Boolean) =
        originalImports()?.retryRemovalSettlement(scope, id, valid)

    fun trackDetailsRemove(scope: AccountScope, id: TrackId, valid: () -> Boolean): LibraryRemovalReceipt =
        removeLibraryTrack(scope, id, valid = valid).receipt

    internal fun removeLibraryTrack(scope: AccountScope, id: TrackId, commitInVisit: ((() -> Boolean) -> Boolean)? = null,
        valid: () -> Boolean): LibraryRemovalResult {
        if (!valid()) throw SafeFailure(SafeFailure.Reason.Retired)
        val imports = originalImports()
        var fence: OriginalImportRepository.RemovalFence? = null
        var entered = false
        var canceledBeforeEntry = false
        val response = try {
            // Admission belongs to the route; the one entered exchange belongs to the account.
            wire("/library/tracks/${id.value}", "DELETE", access = session.access(scope),
                dispatchValid = LibraryMutationAdmission { isCanceled ->
                    if (entered || !valid() || !session.remoteCurrent(scope)) return@LibraryMutationAdmission false
                    fun live(): Boolean {
                        if (!valid() || !session.remoteCurrent(scope)) return false
                        if (!isCanceled()) return true
                        canceledBeforeEntry = true
                        return false
                    }
                    fence = imports?.prepareRemoval(scope, id, commitInVisit, valid)
                    if (!live()) return@LibraryMutationAdmission false
                    fence?.takeIf { it.durable }?.let {
                        try { checkNotNull(imports).enterRemoval(it) }
                        catch (_: Exception) {
                            throw SafeFailure(if (session.remoteCurrent(scope)) SafeFailure.Reason.RemovalNotSent else SafeFailure.Reason.Retired)
                        }
                        if (!live()) return@LibraryMutationAdmission false
                    }
                    fence?.wireEntered = true
                    entered = true
                    true
                }, libraryRemovalAccepted = {
                    if (entered) fence?.let { checkNotNull(imports).receiveRemovalAcknowledgement(it) }
                }) { session.remoteCurrent(scope) }.also { session.checkRemote(scope) }
        } catch (failure: Exception) {
            fence?.let {
                if (!entered) {
                    if (!checkNotNull(imports).retractUnenteredRemoval(it) && session.remoteCurrent(scope)) throw it.observe().failure()
                } else checkNotNull(imports).unconfirmedRemoval(it)?.let { pending -> throw pending.failure() }
            }
            // OkHttp can wrap an interceptor's refusal in a timeout IOException.
            if (canceledBeforeEntry && session.remoteCurrent(scope)) throw SafeFailure(SafeFailure.Reason.RemovalNotSent)
            throw failure
        }
        if (!entered) throw SafeFailure(SafeFailure.Reason.RemovalNotSent)
        val admitted = fence
        if (response.code == 204) presence.removed(scope, id)
        if (response.libraryAuthRefusal) {
            if (admitted != null && !checkNotNull(imports).retractUnenteredRemoval(admitted) && session.remoteCurrent(scope))
                throw admitted.observe().failure()
            throw SafeFailure(SafeFailure.Reason.Refused)
        }
        if (response.code != 204) {
            admitted?.let { checkNotNull(imports).unconfirmedRemoval(it) }?.let { throw it.failure() }
            throw SafeFailure(if (response.code >= 500) SafeFailure.Reason.Uncertain else
                if (response.code in 200..299) SafeFailure.Reason.InvalidResponse else SafeFailure.Reason.Refused)
        }
        val result = if (admitted == null || checkNotNull(imports).confirmRemoval(admitted)) LibraryRemovalResult(LibraryRemovalReceipt.Confirmed)
            else LibraryRemovalResult(LibraryRemovalReceipt.ConfirmedLocalSettleFailed, admitted.observe())
        session.checkRemote(scope)
        return result
    }
    fun trackDetailsMetadata(scope:AccountScope,id:TrackId,draft:com.soundq.android.data.trackdetails.MetadataDraft,valid:()->Boolean) {
        val body=authorized(scope,"/tracks/${id.value}/metadata-override","PUT",com.soundq.android.data.trackdetails.TrackDetailsJson.metadata(draft),valid=valid,expectedStatus=200)
        com.soundq.android.data.trackdetails.TrackDetailsJson.metadataAck(body,id,draft)
    }
    private fun catalogBody(scope:AccountScope,path:String,valid:()->Boolean):JsonObject = try {
        authorized(scope,path,valid=valid,expectedStatus=200,allowMissing=true)
    } catch(_:PlaylistMissing) {throw com.soundq.android.data.catalog.CatalogMissing()}
    fun catalogSearch(scope: AccountScope, query:String, offset:Int, valid:()->Boolean): com.soundq.android.data.catalog.CatalogSearch {
        require(query.isNotBlank() && query.toByteArray(Charsets.UTF_8).size<=512 && offset>=0)
        val url=session.endpoint.base.newBuilder().addQueryParameter("q",query).addQueryParameter("limit","20").addQueryParameter("offset",offset.toString()).build()
        return com.soundq.android.data.catalog.CatalogJson.search(catalogBody(scope,"/musicbrainz/search/artists?"+url.encodedQuery,valid),offset)
    }
    fun catalogReleases(scope:AccountScope,query:String,offset:Int,valid:()->Boolean):com.soundq.android.data.catalog.CatalogAlbums {
        require(query.isNotBlank() && query.toByteArray(Charsets.UTF_8).size<=512 && offset>=0)
        val url=session.endpoint.base.newBuilder().addQueryParameter("q",query).addQueryParameter("limit","20").addQueryParameter("offset",offset.toString()).build()
        return com.soundq.android.data.catalog.CatalogJson.releases(catalogBody(scope,"/search/releases?"+url.encodedQuery,valid),offset)
    }
    fun catalogArtist(scope: AccountScope, id:com.soundq.android.data.catalog.ArtistMbid, valid:()->Boolean): com.soundq.android.data.catalog.CatalogArtist =
        com.soundq.android.data.catalog.CatalogJson.artist(catalogBody(scope,"/artists/${id.value}",valid),id)
    fun catalogAlbum(scope: AccountScope, id:com.soundq.android.data.catalog.ReleaseMbid, valid:()->Boolean): com.soundq.android.data.catalog.CatalogAlbum =
        com.soundq.android.data.catalog.CatalogJson.album(catalogBody(scope,"/albums/${id.value}",valid),id)
    fun catalogResolution(scope:AccountScope,id:com.soundq.android.data.catalog.RecordingMbid,valid:()->Boolean):com.soundq.android.data.catalog.CatalogResolution {
        require(id.value!="00000000-0000-0000-0000-000000000000")
        val body=try {authorized(scope,"/catalog/recordings/${id.value}/resolution",valid=valid,expectedStatus=200,privateFeature=true)}
            catch(error:com.soundq.android.data.connect.FeatureFailure) {if(error.status in setOf(404,503))throw com.soundq.android.data.catalog.CatalogResolutionUnavailable() else throw SafeFailure(SafeFailure.Reason.Refused)}
        return com.soundq.android.data.catalog.CatalogJson.resolution(body,id,scope.accountId)
    }
    fun mixStemStatus(scope:AccountScope,track:Long,channelSet:String,valid:()->Boolean):JsonObject {
        require(track>0 && channelSet in setOf("stems4-demucs-v1","stems5-hybrid-v1"))
        return authorized(scope,"/tracks/$track/stems?channelSet=$channelSet&includeUrls=1",valid=valid,expectedStatus=200)
    }
    /** Metadata-only endpoint allowlist. Uses the sole credential/refresh/dispatch policy. */
    internal fun mixExchange(scope:AccountScope,id:String?=null,rawImport:String?=null,valid:()->Boolean):com.soundq.android.data.mix.ExchangeDocument {
        require((id==null)!=(rawImport==null))
        if(id!=null)require(java.util.UUID.fromString(id).toString()==id)
        var text=""
        val body=if(rawImport!=null) {
            com.soundq.android.data.mix.validateExchangeInput(rawImport)
            authorized(scope,"/mix-plans/import","POST",readOnly=false,valid=valid,expectedStatus=201,rawJson=rawImport,received={text=it})
        } else authorized(scope,"/mix-plans/$id/export",valid=valid,expectedStatus=200,received={text=it})
        return com.soundq.android.data.mix.ExchangeDocument(body,text)
    }
    internal fun mixExchangeReadback(scope:AccountScope,id:String,valid:()->Boolean):JsonObject {
        require(java.util.UUID.fromString(id).toString()==id)
        return authorized(scope,"/mix-plans/$id",valid=valid,expectedStatus=200)
    }
    fun mixPlans(scope:AccountScope,offset:Int,valid:()->Boolean):com.soundq.android.data.mix.MixPage {
        require(offset>=0)
        return com.soundq.android.data.mix.MixJson.page(authorized(scope,"/mix-plans?limit=20&offset=$offset",valid=valid,expectedStatus=200),offset)
    }
    fun mixPlanDocument(scope:AccountScope,id:String,valid:()->Boolean):com.soundq.android.data.playlists.MixPlanDocument {
        require(java.util.UUID.fromString(id).toString()==id)
        return com.soundq.android.data.playlists.PlaylistBlendJson.document(authorized(scope,"/mix-plans/$id",valid=valid,expectedStatus=200)).also {require(it.plan.id==id)}
    }
    fun playlistBlend(scope:AccountScope,detail:com.soundq.android.data.playlists.PlaylistDetail,dispatch:()->Boolean,valid:()->Boolean):com.soundq.android.data.playlists.PlaylistBlendAck {
        require(!detail.playlist.draft.isPublic && detail.tracks.size in 2..500)
        val raw=authorized(scope,"/playlists/${detail.playlist.id.value}/auto-mix","POST",buildJsonObject {},readOnly=false,valid=valid,dispatchValid=dispatch,expectedStatus=200)
        return com.soundq.android.data.playlists.PlaylistBlendJson.ack(raw,detail)
    }
    fun mixPlan(scope:AccountScope,id:String,valid:()->Boolean):com.soundq.android.data.mix.SavedMix {
        require(java.util.UUID.fromString(id).toString()==id)
        return com.soundq.android.data.mix.MixJson.saved(authorized(scope,"/mix-plans/$id",valid=valid,expectedStatus=200)).also {require(it.id==id)}
    }
    fun saveMix(scope:AccountScope,prior:com.soundq.android.data.mix.SavedMix?,name:String,clips:List<com.soundq.android.data.mix.MixClip>,valid:()->Boolean):com.soundq.android.data.mix.SavedMix {
        val draft=com.soundq.android.data.mix.MixJson.draft(name,clips)
        val payload=if(prior==null)draft else JsonObject(draft+ ("version" to JsonPrimitive(prior.version)))
        val acknowledged=com.soundq.android.data.mix.MixJson.saved(authorized(scope,if(prior==null)"/mix-plans" else "/mix-plans/${prior.id}",if(prior==null)"POST" else "PUT",payload,readOnly=false,valid=valid,expectedStatus=if(prior==null)201 else 200))
        if(acknowledged.draft()!=draft || prior!=null && (acknowledged.id!=prior.id || acknowledged.version!=prior.version+1))throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        // Never repeat a write to recover an uncertain response. GET is the only verification.
        return mixPlan(scope,acknowledged.id,valid).also {if(it!=acknowledged)throw SafeFailure(SafeFailure.Reason.InvalidResponse)}
    }
    fun playlists(scope: AccountScope, offset: Int, valid: () -> Boolean = { true }): com.soundq.android.data.playlists.PlaylistPage {
        require(offset >= 0)
        val body = authorized(scope, "/playlists?limit=20&offset=$offset", valid = valid)
        return com.soundq.android.data.playlists.PlaylistJson.page(body, offset)
    }
    fun browsePlaylists(scope: AccountScope, offset: Int, query: String, sort: String, order: String, valid: () -> Boolean): com.soundq.android.data.playlists.PlaylistPage {
        require(offset >= 0 && sort in setOf("updated_at", "name", "track_count") && order in setOf("asc", "desc"))
        val url = session.endpoint.base.newBuilder().addQueryParameter("limit", "20").addQueryParameter("offset", offset.toString())
            .addQueryParameter("q", query).addQueryParameter("sort", sort).addQueryParameter("order", order).build()
        return com.soundq.android.data.playlists.PlaylistJson.page(authorized(scope, "/playlists?" + url.encodedQuery, valid = valid, expectedStatus = 200), offset)
    }
    fun createPlaylist(scope: AccountScope, draft: com.soundq.android.data.playlists.PlaylistDraft, valid: () -> Boolean = { true }): com.soundq.android.data.playlists.PlaylistSummary {
        require(!draft.isPublic)
        val body = authorized(scope, "/playlists", "POST", com.soundq.android.data.playlists.PlaylistJson.draft(draft), valid = valid, expectedStatus = 201)
        return com.soundq.android.data.playlists.PlaylistJson.summary(body).also {
            if (it.draft != draft || it.trackCount != 0 || it.durationMs != 0L) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        }
    }
    private class PlaylistMissing : Exception()
    fun playlistManagementSnapshot(scope: AccountScope, id: com.soundq.android.data.playlists.PlaylistId, valid: () -> Boolean): com.soundq.android.data.playlists.PlaylistDetail? = try {
        com.soundq.android.data.playlists.PlaylistJson.detail(authorized(scope,"/playlists/${id.value}",valid=valid,expectedStatus=200,allowMissing=true),id)
    } catch (_: PlaylistMissing) { null }
    fun deletePrivatePlaylist(scope: AccountScope, id: com.soundq.android.data.playlists.PlaylistId, valid: () -> Boolean) {
        authorized(scope,"/playlists/${id.value}","DELETE",readOnly=false,valid=valid,expectedStatus=204)
    }
    fun renamePlaylist(scope: AccountScope, id: com.soundq.android.data.playlists.PlaylistId, draft: com.soundq.android.data.playlists.PlaylistDraft, valid: () -> Boolean): com.soundq.android.data.playlists.PlaylistSummary {
        val body = authorized(scope, "/playlists/${id.value}", "PUT", com.soundq.android.data.playlists.PlaylistJson.draft(draft), readOnly = false, valid = valid, expectedStatus = 200)
        return com.soundq.android.data.playlists.PlaylistJson.summary(body).also {
            if (it.id != id || it.draft != draft) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        }
    }
    fun removePlaylistMembers(scope: AccountScope, id: com.soundq.android.data.playlists.PlaylistId, tracks: List<TrackId>, valid: () -> Boolean): com.soundq.android.data.playlists.PlaylistDetail {
        require(tracks.size in 1..100 && tracks.distinct().size == tracks.size)
        val body = authorized(scope, "/playlists/${id.value}/tracks/batch-remove", "POST", buildJsonObject { put("trackIds", buildJsonArray { tracks.forEach { add(it.value) } }) }, readOnly = false, valid = valid, expectedStatus = 200)
        return com.soundq.android.data.playlists.PlaylistJson.detail(body, id).also {
            if (!it.canManage || it.tracks.any { row -> row.id in tracks }) throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        }
    }
    fun removePlaylistMember(scope: AccountScope, id: com.soundq.android.data.playlists.PlaylistId, track: TrackId, valid: () -> Boolean): com.soundq.android.data.playlists.PlaylistDetail =
        removePlaylistMembers(scope, id, listOf(track), valid)
    fun restorePlaylistPosition(scope: AccountScope, id: com.soundq.android.data.playlists.PlaylistId, track: TrackId, position: Int, valid: () -> Boolean): com.soundq.android.data.playlists.PlaylistDetail {
        require(position >= 0)
        val body = authorized(scope, "/playlists/${id.value}/tracks/reorder", "PUT", buildJsonObject { put("trackId", track.value); put("newPosition", position) }, readOnly = false, valid = valid, expectedStatus = 200)
        return com.soundq.android.data.playlists.PlaylistJson.detail(body, id)
    }
    /** Queue-save uses the same Go endpoints, with account-owned response and route-owned dispatch. */
    fun createQueuePlaylist(scope: AccountScope, draft: com.soundq.android.data.playlists.PlaylistDraft, valid: () -> Boolean, admit: () -> Boolean): com.soundq.android.data.playlists.PlaylistSummary {
        require(!draft.isPublic)
        val body=authorized(scope,"/playlists","POST",com.soundq.android.data.playlists.PlaylistJson.draft(draft),readOnly=false,valid=valid,expectedStatus=201,dispatchValid=admit)
        return com.soundq.android.data.playlists.PlaylistJson.summary(body).also {
            if(it.draft!=draft || it.trackCount!=0 || it.durationMs!=0L)throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        }
    }
    fun addQueuePlaylistTracks(scope: AccountScope, id: com.soundq.android.data.playlists.PlaylistId, tracks: List<TrackId>, valid: () -> Boolean, admit: () -> Boolean, requirePrivate: Boolean = false): com.soundq.android.data.playlists.PlaylistAddAck {
        require(tracks.isNotEmpty())
        // Older servers must refuse a private-only write, not ignore an unknown JSON field.
        val resource = if (requirePrivate) "private-tracks" else "tracks"
        val body=authorized(scope,"/playlists/${id.value}/$resource","POST",buildJsonObject {put("trackIds",buildJsonArray {tracks.forEach {add(it.value)}})},readOnly=false,valid=valid,expectedStatus=200,dispatchValid=admit)
        return com.soundq.android.data.playlists.QueuePlaylistJson.add(body,id,tracks)
    }
    fun addPlaylistTrack(scope: AccountScope, id: com.soundq.android.data.playlists.PlaylistId, track: TrackId, valid: () -> Boolean = { true }): com.soundq.android.data.playlists.PlaylistAddAck {
        val body = authorized(scope, "/playlists/${id.value}/tracks", "POST", buildJsonObject { put("trackIds", buildJsonArray { add(track.value) }) }, readOnly = false, valid = valid, expectedStatus = 200)
        return com.soundq.android.data.playlists.PlaylistJson.singleAdd(body, id, track)
    }
    fun playlistDetail(scope: AccountScope, id: com.soundq.android.data.playlists.PlaylistId, valid: () -> Boolean = { true }): com.soundq.android.data.playlists.PlaylistDetail {
        val body = authorized(scope, "/playlists/${id.value}", valid = valid)
        return com.soundq.android.data.playlists.PlaylistJson.detail(body, id)
    }
    private fun receiptImport(scope:AccountScope,kind:String,send:()->ImportAcknowledgement):ImportAcknowledgement {
        session.checkRemote(scope)
        val receipt=try {intakeReceipts.begin(session.endpoint.identity,scope.accountId,kind)} catch(_:Exception){throw SafeFailure(SafeFailure.Reason.StoreRejected)}
        try {
            val ack=send()
            intakeReceipts.finish(session.endpoint.identity,scope.accountId,receipt,"accepted",ack.id.value)
            return ack
        }catch(e:Exception){
            val reason=(e as? SafeFailure)?.reason
            runCatching {intakeReceipts.finish(session.endpoint.identity,scope.accountId,receipt,if(reason in setOf(SafeFailure.Reason.Refused,SafeFailure.Reason.Retired))"refused" else "uncertain")}
            if(e is SafeFailure)throw e
            throw SafeFailure(SafeFailure.Reason.Uncertain)
        }
    }
    fun createImport(scope: AccountScope, source: ImportSource, admit: () -> Boolean = {true}, current: () -> Boolean = {true}): ImportAcknowledgement = receiptImport(scope,"download") {
        ImportJson.acknowledgement(authorized(scope,"/downloads","POST",payload("url" to source.url,"source_type" to source.provider),readOnly=false,valid=current,expectedStatus=201,dispatchValid=admit))
    }
    fun importJob(scope: AccountScope, id: ImportJobId, current: () -> Boolean = {true}): ImportJob =
        ImportJson.job(authorized(scope,"/downloads/${id.value}",valid=current,expectedStatus=200),id)
    fun recentImports(scope: AccountScope, current: () -> Boolean = {true}): List<ImportJob> {
        val asked=presence.now()
        return ImportJson.recent(authorized(scope,"/downloads",valid=current,expectedStatus=200)).also {presence.earlier(scope,asked,it.earlierCopies())}
    }
    internal fun recordingSource(scope:AccountScope,recording:RecordingMbid,valid:()->Boolean):ImportSource? =
        recordingSource(scope,recording,null,valid)

    internal fun recordingPreviewSource(scope:AccountScope,recording:RecordingMbid,valid:()->Boolean):ImportSource? =
        recordingSource(scope,recording,recording,valid)

    private fun recordingSource(scope:AccountScope,recording:RecordingMbid,previewRecording:RecordingMbid?,valid:()->Boolean):ImportSource? {
        val reply=authorized(scope,"/catalog/recordings/${recording.value}/source",valid=valid,expectedStatus=200,previewRecording=previewRecording?.value)
        val returned=reply["recordingMbid"] as? JsonPrimitive
        if(returned?.isString!=true||returned.content!=recording.value)throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        val raw=reply["sourceUrl"]
        if(raw===JsonNull)return null
        val value=(raw as? JsonPrimitive)?.takeIf {it.isString}?.content ?: throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        return ImportSource.parse(value)?.takeIf {it.url==value} ?: throw SafeFailure(SafeFailure.Reason.InvalidResponse)
    }

    internal fun podcastPageBody(scope: AccountScope, args: String, calls: DiscoveryCalls, current: () -> Boolean) =
        authorized(scope, "/discovery/podcasts?$args", valid = current, calls = calls, expectedStatus = 200, privateFeature = true)

    /** Only the configured SoundQ origin receives the bearer. No publisher URL or redirect is admitted. */
    internal fun <T> podcastMedia(scope: AccountScope, episode: com.soundq.android.data.podcast.PodcastEpisode,
        artwork: Boolean, calls: DiscoveryCalls, current: () -> Boolean, consume: (java.io.InputStream, Long) -> T): T {
        val resource = if (artwork) "artwork" else "audio"
        val limit = if (artwork) 4L * 1024 * 1024 else com.soundq.android.data.podcast.MAX_EPISODE_BYTES
        fun checkOwner() {
            if (!current() || !calls.awaitPlaybackRead(scope, current)) throw SafeFailure(SafeFailure.Reason.Retired)
        }
        repeat(2) { attempt ->
            checkOwner()
            val access = session.access(scope)
            val guard = WireGuard(singleExchange = true) { current() && session.discoveryDispatchCurrent(scope, access) }
            val request = Request.Builder().url("${session.endpoint.identity}/discovery/podcasts/${episode.id}/$resource")
                .tag(WireGuard::class.java, guard).header("Authorization", "Bearer $access")
                .header("Accept-Encoding", "identity").header("Accept", if (artwork) "image/*" else episode.format.mime)
                .cacheControl(CacheControl.Builder().noCache().noStore().build()).build()
            val call = http.newCall(request)
            if (!artwork) call.timeout().timeout(EPISODE_TRANSFER_MINUTES.toLong(), TimeUnit.MINUTES)
            val cancel = call::cancel
            if (!calls.track(cancel)) throw SafeFailure(SafeFailure.Reason.Retired)
            try {
                call.execute().use { response ->
                    checkOwner()
                    val sent = response.networkResponse?.request
                    if (sent?.url != request.url || sent.tag(WireGuard::class.java) !== guard || response.cacheResponse != null ||
                        sent.header("Authorization") != request.header("Authorization")) throw SafeFailure(SafeFailure.Reason.Endpoint)
                    if (response.code == 401 && attempt == 0) return@use
                    val length = response.body.contentLength()
                    val type = response.body.contentType()?.let { "${it.type}/${it.subtype}" }
                    val matches = if (artwork) type in setOf("image/png", "image/webp", "image/gif", "image/jpeg") else type == episode.format.mime
                    if (response.code != 200 || !matches || length !in 1..limit || response.header("Content-Range") != null ||
                        response.headers("X-SoundQ-Episode-Id").singleOrNull() != episode.id ||
                        (response.header("Content-Encoding") ?: "identity") != "identity") throw SafeFailure(SafeFailure.Reason.InvalidResponse)
                    val result = consume(response.body.byteStream(), length)
                    checkOwner()
                    return result
                }
            } finally { calls.untrack(cancel) }
            if (!refresh(scope, access, current, joinDiscoverySave = true)) throw SafeFailure(SafeFailure.Reason.Refused)
        }
        throw SafeFailure(SafeFailure.Reason.Refused)
    }

    /** Builds but does not dispatch the exact-source read. The service owns its cancellation. */
    internal fun discoveryPreview(scope: AccountScope, source: ImportSource, pendingCurrent: () -> Boolean = { true }): DiscoveryPreviewInput {
        return temporaryAudio(scope, pendingCurrent, null) {
            url("${session.endpoint.identity}/discovery/preview")
            header("X-SoundQ-Preview-Length", "full")
            post(payload("url" to source.url).toString().toRequestBody("application/json".toMediaType()))
        }
    }

    internal fun catalogStream(scope: AccountScope, copy: com.soundq.android.data.discovery.CatalogCopy,
        pendingCurrent: () -> Boolean) = temporaryAudio(scope, pendingCurrent, copy) {
        url("${session.endpoint.identity}/catalog/recordings/${copy.recording.value}/stream?sourceId=${copy.sourceId}")
        get()
    }

    private fun temporaryAudio(scope: AccountScope, pendingCurrent: () -> Boolean,
        expected: com.soundq.android.data.discovery.CatalogCopy?, configure: Request.Builder.() -> Unit): DiscoveryPreviewInput {
        fun current() = session.previewOwnerCurrent(scope)
        session.checkRemote(scope)
        var attemptedAccess: String? = null // decoder worker only
        return DiscoveryPreviewInput(createCall={
            if (!pendingCurrent()) throw SafeFailure(SafeFailure.Reason.Retired)
            val access=session.access(scope)
            attemptedAccess=access
            val sent = java.util.concurrent.atomic.AtomicBoolean()
            val request = Request.Builder().apply(configure)
                .tag(WireGuard::class.java, WireGuard(preparesRecording = expected != null) {
                    pendingCurrent() && session.discoveryDispatchCurrent(scope,access) && sent.compareAndSet(false,true)
                })
                .header("Authorization", "Bearer $access")
                .cacheControl(CacheControl.Builder().noCache().noStore().build())
                .header("Accept", "audio/mpeg").header("Accept-Encoding", "identity")
                .build()
            http.newCall(request)
        },refresh={valid->
            fun reopenCurrent() = pendingCurrent() && valid()
            reopenCurrent() && refresh(scope,attemptedAccess,routeValid=::reopenCurrent,joinDiscoverySave=true)
        },current=::current, expected = expected)
    }

    internal fun resolveSource(scope:AccountScope,source:ImportSource,calls:DiscoveryCalls?=null,valid:()->Boolean):com.soundq.android.data.discovery.SourceResults {
        val body=authorized(scope,"/discovery/resolve-url","POST",payload("url" to source.url),readOnly=false,valid=valid,expectedStatus=200,calls=calls)
        return com.soundq.android.data.discovery.DiscoveryJson.resolved(body,source.url)
    }
    fun releaseRadar(scope:AccountScope,valid:()->Boolean):com.soundq.android.data.discovery.RadarPage =
        com.soundq.android.data.discovery.RadarJson.page(authorized(scope,"/me/discovery/releases",valid=valid,expectedStatus=200,headers=mapOf("X-SoundQ-Radar-Policy" to "recording-radar-v2")))
    fun radarMembership(scope:AccountScope,recording:com.soundq.android.data.catalog.RecordingMbid,valid:()->Boolean):Boolean =
        com.soundq.android.data.discovery.RadarJson.membership(authorized(scope,"/me/discovery/releases/${recording.value}/membership",valid=valid,expectedStatus=200),recording)
    internal fun discoverySearch(scope: AccountScope, query:String, valid:()->Boolean = {true},grouped:Boolean=false,provider:SourceProvider?=null,calls:DiscoveryCalls?=null): com.soundq.android.data.discovery.SourceResults {
        require(provider==null||!grouped)
        val providers=provider?.wire ?: if(grouped)"youtube,soundcloud,musicbrainz" else "youtube,soundcloud"
        return com.soundq.android.data.discovery.DiscoveryJson.search(discoverySearchBody(scope,query,providers,calls,valid),query,provider)
    }
    private fun discoverySearchBody(scope:AccountScope,query:String,providers:String,calls:DiscoveryCalls?,valid:()->Boolean):JsonObject {
        require(query.isNotBlank() && query.toByteArray(Charsets.UTF_8).size<=512)
        val url=session.endpoint.base.newBuilder().addQueryParameter("q",query).addQueryParameter("limit",com.soundq.android.data.discovery.DiscoveryJson.SEARCH_SURFACE_LIMIT.toString()).addQueryParameter("providers",providers).build()
        return authorized(scope,"/discovery/search?"+url.encodedQuery,valid=valid,expectedStatus=200,calls=calls)
    }
    internal fun legacyDiscoveryCatalog(scope:AccountScope,query:String,calls:DiscoveryCalls,valid:()->Boolean):com.soundq.android.data.discovery.SourceResults =
        com.soundq.android.data.discovery.DiscoveryJson.legacyCatalog(discoverySearchBody(scope,query,DiscoveryProvider.MusicBrainz.wire,calls,valid),query)
    internal fun discoveryCatalog(scope:AccountScope,query:String,type:DiscoveryResultType,calls:DiscoveryCalls,valid:()->Boolean,offset:Int=0):com.soundq.android.data.discovery.DiscoveryCatalogPage {
        require(query.isNotBlank()&&query.toByteArray(Charsets.UTF_8).size<=512&&offset in 0..1000)
        val kind=requireNotNull(type.catalogKind)
        val url=session.endpoint.base.newBuilder().addQueryParameter("q",query).addQueryParameter("kind",kind).addQueryParameter("offset",offset.toString()).build()
        return com.soundq.android.data.discovery.DiscoveryJson.catalog(authorized(scope,"/discovery/catalog?"+url.encodedQuery,valid=valid,expectedStatus=200,calls=calls),type)
    }
    internal fun discoverBrowseBody(scope:AccountScope,route:com.soundq.android.data.discovery.DiscoverBrowseRoute,calls:DiscoveryCalls,valid:()->Boolean):JsonObject =
        authorized(scope,route.path(session.endpoint.base),valid=valid,expectedStatus=200,calls=calls)
    fun createSourceDecision(scope:AccountScope,choice:com.soundq.android.data.discovery.SourceChoice,valid:()->Boolean,admit:()->Boolean,playlistId:com.soundq.android.data.playlists.PlaylistId?=null):com.soundq.android.data.discovery.SourceDecision {
        val receipt=try {intakeReceipts.begin(session.endpoint.identity,scope.accountId,"source",choice.selection.id,choice.candidate.id,playlistId=playlistId?.value)}catch(_:Exception){throw SafeFailure(SafeFailure.Reason.StoreRejected)}
        try {
            val decision=com.soundq.android.data.discovery.DiscoveryJson.decision(authorized(scope,"/source-selections","POST",payload("sessionId" to choice.selection.id,"candidateId" to choice.candidate.id,"action" to "selected"),readOnly=false,valid=valid,expectedStatus=201,dispatchValid=admit),choice.selection.id,choice.candidate.id)
            intakeReceipts.finish(session.endpoint.identity,scope.accountId,receipt,"accepted",decisionId=decision.id)
            return decision
        }catch(e:Exception){runCatching {intakeReceipts.finish(session.endpoint.identity,scope.accountId,receipt,"uncertain")};throw e}
    }
    fun queueSourceDecision(scope:AccountScope,decision:com.soundq.android.data.discovery.SourceDecision,valid:()->Boolean,admit:()->Boolean={true}):ImportAcknowledgement {
        // Target authority belongs to the original durable source operation, never the current picker.
        val saved=try {intakeReceipts.entries(session.endpoint.identity,scope.accountId).lastOrNull {it.kind=="source"&&it.decisionId==decision.id}}catch(_:Exception){throw SafeFailure(SafeFailure.Reason.StoreRejected)}
        val body=buildJsonObject {put("sourceDecisionId",decision.id);put("position","last");saved?.playlistId?.let {put("playlistId",it)}}
        val ack=com.soundq.android.data.discovery.DiscoveryJson.queued(authorized(scope,"/queue/items","POST",body,readOnly=false,valid=valid,acceptedStatuses=setOf(200,202),dispatchValid=admit))
        intakeReceipts.entries(session.endpoint.identity,scope.accountId).lastOrNull {it.decisionId==decision.id}?.let {r->intakeReceipts.finish(session.endpoint.identity,scope.accountId,r,"accepted",ack.id.value,decision.id)}
        return ack
    }
    fun sourceDecision(scope:AccountScope,decision:com.soundq.android.data.discovery.SourceDecision,valid:()->Boolean):com.soundq.android.data.discovery.SourceDecision =
        com.soundq.android.data.discovery.DiscoveryJson.decision(authorized(scope,"/source-selections/${decision.id}",valid=valid,expectedStatus=200),decision.sessionId,decision.candidateId,knownId=decision.id)
    fun findSourceDecision(scope:AccountScope,choice:com.soundq.android.data.discovery.SourceChoice,valid:()->Boolean):com.soundq.android.data.discovery.SourceDecision? {
        var offset=0
        repeat(100) {
            val (matches,count)=com.soundq.android.data.discovery.DiscoveryJson.decisions(authorized(scope,"/source-selections?limit=100&offset=$offset",valid=valid,expectedStatus=200),choice.selection.id,choice.candidate.id,offset)
            if(matches.size>1)throw SafeFailure(SafeFailure.Reason.InvalidResponse)
            if(matches.isNotEmpty())return matches.single()
            if(count<100)return null
            offset+=count
        }
        throw SafeFailure(SafeFailure.Reason.InvalidResponse)
    }
    fun recoverDurableSource(scope:AccountScope,receipt:com.soundq.android.data.acquisition.IntakeReceipt,valid:()->Boolean):com.soundq.android.data.discovery.SourceDecision? {
        val sessionId=receipt.sessionId ?: throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        val candidate=receipt.candidateId ?: throw SafeFailure(SafeFailure.Reason.InvalidResponse)
        receipt.decisionId?.let {id->return com.soundq.android.data.discovery.DiscoveryJson.decision(authorized(scope,"/source-selections/$id",valid=valid,expectedStatus=200),sessionId,candidate,id)}
        var offset=0
        repeat(100){
            val (matches,count)=com.soundq.android.data.discovery.DiscoveryJson.decisions(authorized(scope,"/source-selections?limit=100&offset=$offset",valid=valid,expectedStatus=200),sessionId,candidate,offset)
            if(matches.size>1)throw SafeFailure(SafeFailure.Reason.InvalidResponse)
            if(matches.isNotEmpty())return matches.single()
            if(count<100)return null
            offset+=count
        }
        throw SafeFailure(SafeFailure.Reason.InvalidResponse)
    }
    fun serverImports(scope:AccountScope,valid:()->Boolean)=com.soundq.android.data.acquisition.AcquisitionJson.queue(authorized(scope,"/queue",valid=valid,expectedStatus=200))
    fun manageServerImport(scope:AccountScope,operation:String,id:String?,position:Int?,valid:()->Boolean,admit:()->Boolean):com.soundq.android.data.acquisition.ServerImportQueue {
        require(operation in setOf("retry","remove","reorder","clear"))
        require(operation=="clear" || id?.let {Regex("[A-Za-z0-9_-]{1,128}").matches(it)}==true)
        val path=when(operation){"clear"->"/queue";"reorder"->"/queue/reorder";"retry"->"/queue/items/$id/retry";else->"/queue/items/$id"}
        val method=when(operation){"retry"->"POST";"reorder"->"PUT";else->"DELETE"}
        val body=if(operation=="reorder")buildJsonObject {put("queueItemId",id!!);put("toPosition",position!!.also {require(it>=0)})} else null
        return com.soundq.android.data.acquisition.AcquisitionJson.queue(authorized(scope,path,method,body,readOnly=false,valid=valid,expectedStatus=200,dispatchValid=admit))
    }
    fun playlistSourceSync(scope:AccountScope,id:com.soundq.android.data.playlists.PlaylistId,operation:String?,valid:()->Boolean):com.soundq.android.data.playlists.SourceSyncObservation {
        operation?.let {require(java.util.UUID.fromString(it).toString()==it)}
        val path="/playlists/${id.value}/source-sync"+(operation?.let {"?operationId=$it"} ?: "")
        return com.soundq.android.data.playlists.SourceSyncJson.observation(authorized(scope,path,valid=valid,expectedStatus=200),id)
    }
    fun startPlaylistSourceSync(scope:AccountScope,id:com.soundq.android.data.playlists.PlaylistId,operation:String,binding:Long,admit:()->Boolean,valid:()->Boolean):com.soundq.android.data.playlists.SourceSyncOperation {
        require(java.util.UUID.fromString(operation).toString()==operation&&binding>=0)
        val body=buildJsonObject {put("operationId",operation);put("bindingId",binding)}
        // Connection retry policy does not forbid response-driven follow-ups.
        // This allowance belongs to this explicit attempt, not its durable UUID.
        val dispatched=java.util.concurrent.atomic.AtomicBoolean(false)
        return com.soundq.android.data.playlists.SourceSyncJson.operation(authorized(scope,"/playlists/${id.value}/source-sync","POST",body,readOnly=false,valid=valid,expectedStatus=202,dispatchValid={admit()&&dispatched.compareAndSet(false,true)}),id)
    }
    fun playlistImport(scope:AccountScope,id:ImportJobId,valid:()->Boolean)=com.soundq.android.data.acquisition.AcquisitionJson.playlist(authorized(scope,"/playlist-imports/${id.value}",valid=valid,expectedStatus=200),id)
    fun createPlaylistImport(scope:AccountScope,source:ImportSource,name:String,maxItems:Int,valid:()->Boolean,admit:()->Boolean,description:String=""):com.soundq.android.data.acquisition.PlaylistImportProgress {
        require(source.provider=="youtube"&&maxItems in 1..1000&&name.length<=200&&description.length<=5000)
        val body=buildJsonObject {put("url",source.url);put("maxItems",maxItems);if(name.isNotBlank())put("name",name);if(description.isNotBlank())put("description",description)}
        return com.soundq.android.data.acquisition.AcquisitionJson.playlist(authorized(scope,"/playlist-imports","POST",body,readOnly=false,valid=valid,expectedStatus=202,dispatchValid=admit))
    }
    fun research(scope:AccountScope,id:ImportJobId,valid:()->Boolean)=com.soundq.android.data.acquisition.AcquisitionJson.research(authorized(scope,"/research-jobs/${id.value}",valid=valid,expectedStatus=200),id)
    fun researchEvents(scope:AccountScope,id:ImportJobId,after:Long,valid:()->Boolean)=com.soundq.android.data.acquisition.researchEvents(authorized(scope,"/research-jobs/${id.value}/events?afterSequence=$after&limit=50",valid=valid,expectedStatus=200),id,after)
    fun startResearch(scope:AccountScope,query:String,key:String,valid:()->Boolean,admit:()->Boolean):com.soundq.android.data.acquisition.ResearchProgress {
        require(query.isNotBlank()&&query.toByteArray().size<=512);ImportJobId(key)
        val body=buildJsonObject {put("query",query);put("providers",buildJsonArray {add("youtube");add("soundcloud")});put("limit",12)}
        return com.soundq.android.data.acquisition.AcquisitionJson.research(authorized(scope,"/research-jobs","POST",body,readOnly=false,valid=valid,expectedStatus=201,headers=mapOf("Idempotency-Key" to key),dispatchValid=admit))
    }
    fun mutateResearch(scope:AccountScope,id:ImportJobId,operation:String,valid:()->Boolean,admit:()->Boolean):com.soundq.android.data.acquisition.ResearchProgress {
        require(operation in setOf("cancel","retry"))
        return com.soundq.android.data.acquisition.AcquisitionJson.research(authorized(scope,"/research-jobs/${id.value}/$operation","POST",readOnly=false,valid=valid,expectedStatus=200,emptyBody=true,dispatchValid=admit),id)
    }
    fun queueResearchReview(scope:AccountScope,decision:String,valid:()->Boolean,admit:()->Boolean):ImportAcknowledgement {
        ImportJobId(decision)
        return com.soundq.android.data.discovery.DiscoveryJson.queued(authorized(scope,"/queue/items","POST",payload("sourceDecisionId" to decision,"position" to "last"),readOnly=false,valid=valid,acceptedStatuses=setOf(200,202),dispatchValid=admit))
    }
    fun reviewResearch(scope:AccountScope,id:ImportJobId,candidate:com.soundq.android.data.discovery.SourceCandidate,action:String,key:String,reason:String,valid:()->Boolean,admit:()->Boolean):com.soundq.android.data.acquisition.ResearchReview {
        require(action in setOf("accepted","overridden"));ImportJobId(key)
        return com.soundq.android.data.acquisition.AcquisitionJson.review(authorized(scope,"/research-jobs/${id.value}/reviews","POST",payload("candidateId" to candidate.id,"action" to action,"reason" to reason),readOnly=false,valid=valid,expectedStatus=201,headers=mapOf("Idempotency-Key" to key),dispatchValid=admit),candidate,action)
    }
    fun revokeLogout(): AccountSession.Retirement = session.revoke()
    fun finishLogout(retired: AccountSession.Retirement) {
        session.clearRetired(retired)
        val access = retired.access
        if (access != null) try { wire("/auth/logout","POST",access=access,valid={session.owns(retired.intent)}) } catch (_: SafeFailure) { /* Local retirement remains authoritative. */ }
    }
    fun logout() = finishLogout(revokeLogout())
    fun library(scope:AccountScope,query:LibraryQuery,offset:Int):LibraryPage=ownedLibraryPage(scope,query,offset){true}
    internal fun libraryImportRefresh(scope:AccountScope,query:LibraryQuery,offset:Int,read:ImportRefreshRead):LibraryPage =
        ownedLibraryPage(scope,query,offset,20,read,read.current)
    internal fun ownedLibraryPage(scope: AccountScope, query: LibraryQuery, offset: Int, valid: () -> Boolean): LibraryPage = ownedLibraryPage(scope,query,offset,20,valid)
    internal fun ownedLibraryPage(scope: AccountScope, query: LibraryQuery, offset: Int, limit:Int, valid: () -> Boolean): LibraryPage =
        ownedLibraryPage(scope,query,offset,limit,null,valid)
    private fun ownedLibraryPage(scope:AccountScope,query:LibraryQuery,offset:Int,limit:Int,importRead:ImportRefreshRead?,valid:()->Boolean):LibraryPage {
        require(offset >= 0 && limit in 1..100)
        val url = session.endpoint.base.newBuilder().encodedPath("/api/v1/library").query(null)
            .addQueryParameter("limit",limit.toString()).addQueryParameter("offset",offset.toString())
            .addQueryParameter("sort",query.sort.wire).addQueryParameter("order",if(query.ascending) "asc" else "desc")
            .addQueryParameter("fields","id,title,artist,album,duration_ms,is_liked,cover_art_url,artwork_url,artwork_kind,analysis_status,analysis_summary")
        if(query.text.isNotBlank()) url.addQueryParameter("q",query.text.trim())
        if(query.liked) url.addQueryParameter("liked","true")
        query.verified?.let { url.addQueryParameter("mb_verified",it.toString()) }
        if(query.genre.isNotBlank()) url.addQueryParameter("genre",query.genre)
        val asked=presence.now()
        val body = authorized(scope,"/library?"+url.build().encodedQuery,valid=valid,importRead=importRead)
        return try {
            val rows=body.getValue("tracks").jsonArray
            val scannedIds=rows.map {it.jsonObject.getValue("id").jsonPrimitive.long}
            val tracks = rows.mapNotNull { e ->
                val t=e.jsonObject
                // The continuation selector filters positive IDs. Keep ordinary browse's
                // strict typed rows and its default limit unchanged.
                if(limit==100 && t.getValue("id").jsonPrimitive.long<=0)return@mapNotNull null
                Track(TrackId(t.getValue("id").jsonPrimitive.long),t.getValue("title").jsonPrimitive.content,
                    t["artist"]?.jsonPrimitive?.contentOrNull.orEmpty(),t["album"]?.jsonPrimitive?.contentOrNull.orEmpty(),
                    t["duration_ms"]?.jsonPrimitive?.longOrNull ?: 0,t["is_liked"]?.jsonPrimitive?.booleanOrNull,
                    libraryArtworkUrl(t))
            }
            val trackIds=tracks.map {it.id}.toSet()
            val analysis=rows.mapNotNull {e->
                val row=e.jsonObject;val id=row.getValue("id").jsonPrimitive.long
                if(id<=0||TrackId(id) !in trackIds)null else libraryAnalysisFacts(row)?.let {TrackId(id) to it}
            }.toMap()
            val page = LibraryPage(tracks,body.getValue("total").jsonPrimitive.int,body.getValue("limit").jsonPrimitive.int,body.getValue("offset").jsonPrimitive.int,scannedIds,analysis)
            require(page.total>=0 && page.limit in 1..500 && page.offset==offset && rows.size<=page.limit)
            val held=scannedIds.filter {it>0}.map(::TrackId)
            if(query.text.isBlank()&&query.genre.isBlank()&&!query.liked&&query.verified==null)
                presence.page(scope,asked,query.sort to query.ascending,offset,page.total,held)
            else presence.read(scope,asked,held.toSet(),whole=false)
            page
        } catch (_: Exception) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
    }
    /** No retry after a possibly dispatched write. The backend has no idempotency key. */
    fun recordPlay(scope:AccountScope,track:TrackId,valid:()->Boolean={true}) {
        val response=authorized(scope,"/me/plays","POST",buildJsonObject {put("trackId",track.value)},readOnly=false,valid=valid,expectedStatus=201)
        val accepted=try {response.keys==setOf("trackId","played") && response["trackId"]?.jsonPrimitive?.isString==false && response["played"]?.jsonPrimitive?.isString==false && response["trackId"]?.jsonPrimitive?.longOrNull==track.value && response["played"]?.jsonPrimitive?.booleanOrNull==true}catch(_:Exception){false}
        if(!accepted)throw SafeFailure(SafeFailure.Reason.InvalidResponse)
    }
    fun recent(scope: AccountScope, valid: () -> Boolean = { true }): List<com.soundq.android.data.home.HomeEntry> {
        val body = authorized(scope, "/me/plays/recent?limit=20", valid = valid)
        return parseHomeRows(body)
    }
    fun recentPage(scope:AccountScope,offset:Int=0,revision:String?=null,valid:()->Boolean={true}):com.soundq.android.data.home.RecentPage {
        require(offset>=0 && (offset==0 || revision!=null))
        require(revision==null || Regex("[a-f0-9]{64}").matches(revision))
        val body=authorized(scope,"/me/plays/recent?continuation=true&limit=20&offset=$offset"+(revision?.let {"&revision=$it"} ?: ""),valid=valid,expectedStatus=200)
        return try {
            require(homeLong(body.getValue("limit"))==20L && homeLong(body.getValue("offset"))==offset.toLong())
            val acceptedRevision=homeString(body.getValue("revision")).also {require(Regex("[a-f0-9]{64}").matches(it))}
            require(revision==null || revision==acceptedRevision)
            val more=body.getValue("hasMore").jsonPrimitive.let {require(!it.isString);it.boolean}
            val rows=parseHomeRows(body)
            require(rows.map {it.track.id}.distinct().size==rows.size && (!more || rows.size==20))
            com.soundq.android.data.home.RecentPage(rows,acceptedRevision,more)
        } catch(_:Exception) {throw SafeFailure(SafeFailure.Reason.InvalidResponse)}
    }
    fun top(scope: AccountScope, valid: () -> Boolean = { true }): List<com.soundq.android.data.home.HomeEntry> {
        val body=authorized(scope,"/me/plays/top?days=30&limit=25&owned=true",valid=valid)
        return try {
            val rows=parseHomeRows(body,25)
            require(rows.map {it.track.id}.distinct().size==rows.size)
            body["ownedOnly"]?.let {value->
                require(!value.jsonPrimitive.isString&&value.jsonPrimitive.boolean&&rows.all {it.eligible})
            }
            rows
        } catch(_:Exception) {throw SafeFailure(SafeFailure.Reason.InvalidResponse)}
    }
    fun history(scope: AccountScope, offset: Int, valid: () -> Boolean = { true }): List<com.soundq.android.data.home.HistoryEntry> {
        require(offset >= 0)
        val body = authorized(scope, "/me/plays/history?limit=50&offset=$offset", valid = valid)
        return try {
            require(homeLong(body.getValue("limit")) == 50L && homeLong(body.getValue("offset")) == offset.toLong())
            val rows = body.getValue("plays").jsonArray.map { element ->
                val event = element.jsonObject
                val id = homeLong(event.getValue("id")).also { require(it > 0) }
                com.soundq.android.data.home.HistoryEntry(id, parseHomeEntry(event.getValue("track").jsonObject),
                    Instant.parse(homeString(event.getValue("playedAt"))),
                    event["contextType"]?.let { homeString(it) }, event["contextId"]?.let { homeString(it) },
                    event.getValue("skipped").jsonPrimitive.let { require(!it.isString); it.boolean })
            }
            require(rows.size <= 50 && rows.map { it.id }.distinct().size == rows.size)
            rows
        } catch (_: Exception) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
    }
    private fun parseHomeRows(body: JsonObject,maxRows:Int=20): List<com.soundq.android.data.home.HomeEntry> = try {
        body.getValue("tracks").jsonArray.map { parseHomeEntry(it.jsonObject) }.also { require(it.size <= maxRows) }
    } catch (_: Exception) { throw SafeFailure(SafeFailure.Reason.InvalidResponse) }
    // Home/history Go scalars: omitted optionals default, present malformed values never coerce.
    private fun homeString(value: JsonElement): String = value.jsonPrimitive.let { require(it.isString); it.content }
    private fun homeLong(value: JsonElement): Long = value.jsonPrimitive.let { require(!it.isString); it.long }
    private fun parseHomeEntry(track: JsonObject): com.soundq.android.data.home.HomeEntry {
        val artwork = track["artworkUrl"]?.let { homeString(it) }
        val cover = track["coverArtUrl"]?.let { homeString(it) }
        return com.soundq.android.data.home.HomeEntry(
            Track(TrackId(homeLong(track.getValue("id"))), homeString(track.getValue("title")),
                track["artist"]?.let { homeString(it) }.orEmpty(), track["album"]?.let { homeString(it) }.orEmpty(),
                track["durationMs"]?.let { homeLong(it).also { value -> require(value >= 0) } } ?: 0,
                artwork = (artwork ?: cover)?.takeIf { safeMediaUrl(it) }),
            !track.containsKey("inLibrary") || (track["inLibrary"] as? JsonPrimitive)?.let { !it.isString && it.booleanOrNull == true } == true,
        )
    }
    fun like(scope: AccountScope, track: TrackId, liked: Boolean) {
        authorized(scope,"/library/tracks/${track.value}/like",if(liked) "POST" else "DELETE",readOnly=false)
    }
    fun analysisWaveform(scope:AccountScope,track:TrackId,durationMs:Long,valid:()->Boolean={true}): com.soundq.android.data.timeline.TrackWaveform =
        try {com.soundq.android.data.timeline.AnalysisWaveformJson.parse(authorized(scope,"/tracks/${track.value}/analysis",valid=valid,expectedStatus=200),track,durationMs)}
        catch(e:SafeFailure){throw e}catch(_:Exception){throw SafeFailure(SafeFailure.Reason.InvalidResponse)}
    internal fun playAlong(scope:AccountScope,track:TrackId,revision:String,resolveLyrics:Boolean,valid:()->Boolean):PlayAlongDocument {
        require(sourceRevision(JsonPrimitive(revision))==revision)
        val path="/tracks/${track.value}/play-along"+if(resolveLyrics)"?lyrics=resolve&source_revision=$revision" else ""
        val reply=authorized(scope,path,valid=valid,playAlongReply={checkedPlayAlong(it,200)})
        return try {PlayAlongJson.read(reply,track,revision).also {if(!valid())throw SafeFailure(SafeFailure.Reason.Retired)}}
        catch(_:IllegalArgumentException){throw SafeFailure(SafeFailure.Reason.InvalidResponse)}
    }
    internal fun requestPlayAlongChords(scope:AccountScope,track:TrackId,revision:String,valid:()->Boolean):ChordLane {
        require(sourceRevision(JsonPrimitive(revision))==revision)
        var status=0
        var retry:Int?=null
        val reply=authorized(scope,"/tracks/${track.value}/play-along/chords","POST",payload("source_revision" to revision),
            readOnly=false,valid=valid,playAlongReply={
                status=it.code;retry=it.retryAfterSeconds
                if(retry==null)checkedPlayAlong(it,200,202)
            })
        if(!valid())throw SafeFailure(SafeFailure.Reason.Retired)
        retry?.let {return ChordLane.Busy(it)}
        return try {PlayAlongJson.acknowledge(reply,status)}
        catch(_:IllegalArgumentException){throw SafeFailure(SafeFailure.Reason.InvalidResponse)}
    }
    private fun checkedPlayAlong(reply:Reply,vararg statuses:Int) {
        if(reply.code in statuses)return
        val error=(reply.body["code"] as? JsonPrimitive)?.content
        if(reply.code==409&&error=="SOURCE_CHANGED")throw PlayAlongRefusal(retiredSource=true)
        if(reply.code==404)throw PlayAlongRefusal(retiredSource=false)
        throw SafeFailure(if(reply.code in 200..299)SafeFailure.Reason.InvalidResponse else SafeFailure.Reason.ServiceUnavailable)
    }
    /**
     * Ranked candidate hints only. Send the final track first, then earlier heard tracks newest first.
     * Exclusions are a capped request snapshot, not authority over the complete live queue. Playback
     * must re-check that queue and acquire ordinary source authority before preparing any candidate.
     * Empty means a valid no-match; unavailable, invalid and retired responses throw [SafeFailure].
     */
    internal fun contextRadio(scope: AccountScope, key: RadioSourceKey, exclusions: List<TrackId>, mbids: List<String>,
        mode: SongRadioMode, sources: String, limit: Int = 5, variation: Int = key.variation,
        calls: DiscoveryCalls? = null, offset: Int = 0, valid: () -> Boolean): List<RadioPick> {
        val request = RadioRecommendationsJson.request(key, exclusions, mbids, limit, mode, sources, variation, offset)
        val body = authorized(scope, RadioRecommendationsJson.PATH, "POST", request,
            calls = calls, readOnly = false, valid = valid, expectedStatus = 200)
        val ranked = RadioRecommendationsJson.parse(body, (key.seeds + exclusions).toSet(),
            (mbids + listOfNotNull(key.seedMbid)).toSet(), limit, mode, sources)
        session.checkRemote(scope)
        if (!valid()) throw SafeFailure(SafeFailure.Reason.Retired)
        return ranked
    }

    fun descriptor(scope: AccountScope, track: TrackId, valid: () -> Boolean = { true }): AudioDescriptor =
        descriptor(scope, track, null, valid)

    internal fun descriptor(scope: AccountScope, track: TrackId, calls: DiscoveryCalls?, valid: () -> Boolean): AudioDescriptor {
        // A sibling rotation may have withdrawn the bearer during local lookup.
        // Join its save before selecting credentials, never retry an entered call here.
        if (calls != null && !calls.awaitPlaybackRead(scope, valid)) throw SafeFailure(SafeFailure.Reason.Retired)
        val body = authorized(scope,"/playback/urls","POST",buildJsonObject { put("trackIds",buildJsonArray { add(track.value) }); put("ttlSeconds",900) },readOnly=true,calls=calls,valid=valid)
        session.checkScope(scope)
        return try {
            val rows=body.getValue("urls").jsonArray.map {it.jsonObject}
            val ids=rows.map {it.getValue("trackId").jsonPrimitive.let {id -> require(!id.isString);id.long.also {value -> require(value>0)}}}
            require(ids.distinct().size==ids.size)
            val entry = rows.singleOrNull {it.getValue("trackId").jsonPrimitive.long == track.value}
                ?: throw SafeFailure(SafeFailure.Reason.AudioUnavailable)
            fun text(key:String):String? = entry[key]?.let {value -> value.jsonPrimitive.let { require(it.isString && it.content.length<=1024 && it.content.none { c -> c.code<32 });it.content } }
            fun number(key:String):Long? = entry[key]?.let {value -> value.jsonPrimitive.let { require(!it.isString);it.long.also { n -> require(n>=0) } } }
            val url = text("url")!!
            val expires = Instant.parse(text("expiresAt")!!)
            require(safeMediaUrl(url) && expires.isAfter(Instant.now().plusSeconds(5)))
            listOf("bitrateKbps","sampleRateHz","channels").forEach {number(it)}
            AudioDescriptor(url,expires,text("contentType"),number("sizeBytes"),text("codec"),text("etag"),text("storageKeyVersion"),sourceRevision(entry["sourceRevision"]))
        } catch(e: SafeFailure) {throw e} catch(_: Exception) {throw SafeFailure(SafeFailure.Reason.InvalidResponse)}
    }
    companion object {
        private val PLAY_ALONG_PATH=Regex("^/tracks/[1-9][0-9]*/play-along(?:/chords)?$")
        private fun requireBoundedJsonDepth(text:String) {
            var depth=0;var quoted=false;var escaped=false
            for(c in text) {
                if(quoted) {
                    if(escaped)escaped=false else if(c=='\\')escaped=true else if(c=='"')quoted=false
                } else when(c) {
                    '"'->quoted=true
                    '{','['->require(++depth<=12)
                    '}',']'->require(--depth>=0)
                }
            }
            require(depth==0&&!quoted)
        }
        /** Go's canonical field wins. Legacy aliases cannot replace a refused canonical URL. */
        internal fun libraryArtworkUrl(row:JsonObject):String? {
            val value=(row["cover_art_url"]?.takeUnless {it is JsonNull} ?: row["artwork_url"]?.takeUnless {it is JsonNull}) as? JsonPrimitive ?: return null
            return value.takeIf {it.isString}?.content?.takeIf(::safeMediaUrl)
        }
        fun safeMediaUrl(value: String): Boolean {
            val u=value.toHttpUrlOrNull() ?: return false
            return u.scheme=="https" && u.username.isEmpty() && u.password.isEmpty() && u.fragment==null && value.none {it.isWhitespace() || it.code<32}
        }
    }
}
class AudioDescriptor(val url: String, val expires: Instant, val contentType:String?=null, val sizeBytes:Long?=null, val codec:String?=null, val etag:String?=null, val storageKeyVersion:String?=null, val sourceRevision:String?=null) { override fun toString()="AudioDescriptor([redacted])" }
