package com.soundq.android.playback

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.datasource.*
import androidx.media3.datasource.okhttp.OkHttpDataSource
import com.soundq.android.AppGraph
import com.soundq.android.data.*
import java.util.concurrent.ConcurrentHashMap

internal class MediaGrant private constructor(private val serverScope:AccountScope?,private val serverTrack:TrackId?,val localOnly:Boolean,val device:PlaybackRef.Device?,val version:Long,val audioRevision:Long,val originalOnly:Boolean) {
    constructor(scope:AccountScope,track:TrackId,localOnly:Boolean=false,originalOnly:Boolean=false):this(scope,track,localOnly,null,scope.owner.version(),0,originalOnly)
    constructor(device:PlaybackRef.Device,version:Long,audioRevision:Long):this(null,null,true,device,version,audioRevision,false)
    @Volatile var phoneAdmission:com.soundq.android.data.device.PhoneSourceAdmission?=null
    val scope:AccountScope get()=requireNotNull(serverScope) { "Phone audio has no server scope" }
    val track:TrackId get()=requireNotNull(serverTrack) { "Phone audio has no server TrackId" }
    fun current(graph:AppGraph):Boolean=if(device==null)graph.session.current(scope) else graph.phoneAudio.current(version)&&graph.phoneAudio.sourceAuthority(device)==audioRevision&&graph.phoneAudio.observed(device)!=null
    // Saving temporarily withdraws the bearer, not custody of an already admitted
    // server assignment. This predicate never authorizes a new HTTP request.
    fun saving(graph: AppGraph) = device == null && !localOnly && !originalOnly && phoneAdmission == null &&
        graph.session.discoveryReadState(scope) is DiscoveryReadState.Saving

    fun retained(graph: AppGraph): Boolean = if (device != null) current(graph) else synchronized(graph.session) {
        current(graph) || saving(graph)
    }
}
/** Runs on a loader or the native player's IO worker. Internal URIs never reach the network. */
@androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
internal class SignedAudioDataSource @JvmOverloads constructor(
    private val graph:AppGraph, private val grants:ConcurrentHashMap<String,MediaGrant>,
    private val calls:com.soundq.android.data.discovery.DiscoveryCalls?=null,
    private val current:()->Boolean={true},
) : DataSource {
    private var upstream:DataSource?=null
    private var local:com.soundq.android.data.offline.LocalAudioLease?=null
    private var writing:com.soundq.android.data.cache.TemporaryAudioCache.Write?=null
    private var expectedCacheBytes=0L
    private var readCacheBytes=0L
    private var remaining=0L
    private var grant:MediaGrant?=null
    private var internalUri:Uri?=null
    private var playAlongReceipt:Pair<String,Long>?=null
    private var remote:AudioDescriptor?=null
    private var cancelMedia:(()->Unit)?=null
    private val listeners=mutableListOf<TransferListener>()
    /** Transfer the empty cache stage to the sole streaming writer, before any body read. */
    internal fun takeCacheWrite() = writing?.also { check(readCacheBytes == 0L); writing = null }
    internal fun completeLocal() = local?.takeIf { it.size == remaining && it.contentSha256 != null }
    /** Only an exact, identity-encoded full object may publish a growing prefix. */
    internal fun progressiveMp3(opened:Long):Boolean {
        val descriptor=remote ?: return false
        val body=upstream as? OkHttpDataSource ?: return false
        val headers=body.responseHeaders
        return descriptor.sizeBytes==opened && opened>0 && body.responseCode==200 &&
            (descriptor.contentType?.substringBefore(';')?.equals("audio/mpeg",true)==true || descriptor.codec.equals("mp3",true)) &&
            headers.entries.none {it.key.equals("Content-Range",true) || it.key.equals("Transfer-Encoding",true) ||
                it.key.equals("Content-Encoding",true) && !it.value.singleOrNull().equals("identity",true)}
    }
    private fun cancellable(client:okhttp3.OkHttpClient):okhttp3.OkHttpClient {
        val owner=calls ?: return client
        return client.newBuilder().addInterceptor {chain ->
            val cancel=chain.call()::cancel
            if(!current() || !owner.track(cancel))throw SafeFailure(SafeFailure.Reason.Retired)
            cancelMedia=cancel
            chain.proceed(chain.request())
        }.addNetworkInterceptor { chain ->
            // OkHttp otherwise follows up a 503 with Retry-After: 0 on its own,
            // outside the one shared descriptor/media retry budget below.
            val response = chain.proceed(chain.request())
            if (response.code == 503 && response.headers("Retry-After") == listOf("0"))
                response.newBuilder().removeHeader("Retry-After").build()
            else response
        }.build()
    }
    /** Only the full network read can lend its actual admitted descriptor's opaque token. */
    internal fun playAlongRevision(encodedLength:Long):String? = playAlongReceipt?.takeIf {it.second==encodedLength}?.first
    internal fun checkCurrent(permit: MediaGrant, uri: String = internalUri.toString()) {
        fun valid() = grants[uri] === permit && current() && graph.session.current(permit.scope)
        val accepted = if (calls != null && !permit.localOnly) calls.awaitPlaybackRead(permit.scope, ::valid) else valid()
        if (!accepted) throw SafeFailure(SafeFailure.Reason.Retired)
    }
    override fun addTransferListener(listener:TransferListener) {listeners.add(listener)}
    override fun open(dataSpec:DataSpec):Long {
        val uri=dataSpec.uri
        require(uri.scheme=="soundq" && dataSpec.httpRequestHeaders.keys.none {it.equals("Authorization",true)})
        val permit=grants[uri.toString()] ?: throw SafeFailure(SafeFailure.Reason.Retired)
        if(permit.originalOnly)throw SafeFailure(SafeFailure.Reason.AudioUnavailable)
        grant=permit;internalUri=uri
        // Remember which opens may fall back, not permission to dispatch after local IO.
        val online = synchronized(graph.session) {
            graph.session.checkScope(permit.scope)
            !permit.localOnly && graph.session.remoteCurrent(permit.scope)
        }
        graph.downloads.acquireForPlayback(permit.scope,permit.track)?.let {lease ->
            try {
                if(grants[uri.toString()]!==permit)throw SafeFailure(SafeFailure.Reason.Retired)
                lease.seek(dataSpec.position)
                remaining=if(dataSpec.length==C.LENGTH_UNSET.toLong())lease.size-dataSpec.position else minOf(dataSpec.length,lease.size-dataSpec.position)
                local=lease
                return remaining
            } catch(error:Exception){lease.close();throw SafeFailure(SafeFailure.Reason.AudioUnavailable)}
        }
        // Explicit device copies retain precedence. Temporary bytes never satisfy explicit local-only intent.
        if(online&&graph.session.remoteCurrent(permit.scope)&&graph.storagePreferences.state.value.temporaryAudioEnabled)graph.temporaryAudio.acquire(permit.scope,permit.track)?.let {lease ->
            try {lease.seek(dataSpec.position);remaining=if(dataSpec.length==C.LENGTH_UNSET.toLong())lease.size-dataSpec.position else minOf(dataSpec.length,lease.size-dataSpec.position);local=lease;return remaining}
            catch(_:Exception){lease.close()}
        }
        // Only a cancellable playback open can wait for credentials after a miss.
        if (!online || (calls == null && !graph.session.remoteCurrent(permit.scope)))
            throw SafeFailure(SafeFailure.Reason.AudioUnavailable)
        val started = System.nanoTime()
        fun active() = current() && grants[uri.toString()] === permit && graph.session.remoteCurrent(permit.scope)
        // Renew at most once, and only before receiving a body. Never double a
        // slow timeout, retry a denied descriptor, or splice two renditions.
        fun retryable() = calls != null && System.nanoTime() - started < 2_000_000_000L && active()
        for(attempt in 0..1) {
            if (attempt != 0 && !active()) throw SafeFailure(SafeFailure.Reason.Retired)
            val descriptor = try { graph.api.descriptor(permit.scope, permit.track, calls, ::active) }
            catch (e: SafeFailure) {
                if (attempt == 0 && e.reason in listOf(SafeFailure.Reason.ServiceUnavailable, SafeFailure.Reason.Network) && retryable()) continue
                // A playback request owns its entire retry budget here. Do not
                // reopen a failed or slow descriptor on the natural-advance path.
                if (calls != null && e.reason == SafeFailure.Reason.Network) throw SafeFailure(SafeFailure.Reason.AudioUnavailable)
                throw e
            }
            if (!active()) throw SafeFailure(SafeFailure.Reason.Retired)
            val scopedMedia=graph.mediaClient.newBuilder().addNetworkInterceptor {chain ->
                graph.session.checkRemote(permit.scope)
                if(!current() || grants[uri.toString()]!==permit)throw SafeFailure(SafeFailure.Reason.Retired)
                require(chain.request().header("Authorization")==null)
                chain.proceed(chain.request())
            }.build()
            val source=OkHttpDataSource.Factory(cancellable(scopedMedia)).createDataSource()
            listeners.forEach(source::addTransferListener)
            upstream=source
            try {
                // withUri preserves position/length/flags => native Range and seek offset remain intact.
                val opened=source.open(dataSpec.withUri(Uri.parse(descriptor.url)).withRequestHeaders(emptyMap()))
                remote=descriptor
                val size=descriptor.sizeBytes
                if(dataSpec.position==0L&&dataSpec.length==C.LENGTH_UNSET.toLong()&&size!=null&&opened==size&&graph.storagePreferences.state.value.temporaryAudioEnabled) {
                    writing=graph.temporaryAudio.begin(permit.scope,permit.track,size);expectedCacheBytes=size;readCacheBytes=0
                }
                if(dataSpec.position==0L&&dataSpec.length==C.LENGTH_UNSET.toLong()&&size!=null&&size>0)
                    descriptor.sourceRevision?.let {playAlongReceipt=it to size}
                return opened
            } catch(e:Exception) {
                source.close();upstream=null
                cancelMedia?.let {calls?.untrack(it)};cancelMedia=null
                if (attempt == 0 && active()) {
                    if (e is HttpDataSource.InvalidResponseCodeException) {
                        if (e.responseCode == 401 || e.responseCode == 403) continue
                        if (e.responseCode in listOf(502, 503, 504) && retryable() &&
                            e.headerFields.keys.none { it.equals("Retry-After", true) }) continue
                    } else if (retryable() && (e.cause is java.io.EOFException || e.cause is java.net.SocketException)) continue
                }
                throw SafeFailure(SafeFailure.Reason.AudioUnavailable)
            }
        }
        throw SafeFailure(SafeFailure.Reason.AudioUnavailable)
    }
    override fun read(buffer:ByteArray,offset:Int,length:Int):Int {
        val permit=grant ?: throw SafeFailure(SafeFailure.Reason.Retired)
        checkCurrent(permit)
        if(length==0)return 0
        local?.let {lease ->
            if(remaining==0L)return C.RESULT_END_OF_INPUT
            return try {lease.read(buffer,offset,minOf(length.toLong(),remaining).toInt()).also {checkCurrent(permit);if(it>0)remaining-=it}}
            catch(error:SafeFailure){throw error}
            catch(_:Exception){throw SafeFailure(SafeFailure.Reason.AudioUnavailable)}
        }
        return try {
            val n=upstream?.read(buffer,offset,length) ?: C.RESULT_END_OF_INPUT
            checkCurrent(permit)
            writing?.let {stage ->
                try {
                    check(graph.storagePreferences.state.value.temporaryAudioEnabled)
                    if(n>0){stage.append(buffer,offset,n);readCacheBytes+=n}
                    if(n==C.RESULT_END_OF_INPUT||readCacheBytes==expectedCacheBytes){if(readCacheBytes==expectedCacheBytes)stage.finish() else stage.close();writing=null}
                }catch(_:Exception){stage.close();writing=null} // Cache failure must not fail listening.
            }
            n
        } catch(error:SafeFailure) {writing?.close();writing=null;throw error}
        catch(_:Exception) {writing?.close();writing=null;throw SafeFailure(SafeFailure.Reason.AudioUnavailable)}
    }
    override fun getUri():Uri?=internalUri // never publish signed URL to analytics/controllers
    override fun close() {
        try {upstream?.close()} finally {
            try {local?.close();writing?.close()} finally {
                cancelMedia?.let {calls?.untrack(it)};cancelMedia=null;remote=null
                writing=null;local=null;upstream=null;grant=null;internalUri=null;playAlongReceipt=null
                remaining=0;expectedCacheBytes=0;readCacheBytes=0
            }
        }
    }
}
