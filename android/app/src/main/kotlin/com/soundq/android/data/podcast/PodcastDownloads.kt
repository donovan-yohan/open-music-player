package com.soundq.android.data.podcast

import android.os.Build
import android.provider.MediaStore
import androidx.annotation.RequiresApi
import com.soundq.android.AppGraph
import com.soundq.android.data.AccountScope
import com.soundq.android.data.device.AndroidAudioAccess
import com.soundq.android.data.deviceaudio.DeviceAudio
import com.soundq.android.data.deviceaudio.DomainFile
import com.soundq.android.data.discovery.DiscoveryCalls
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit

internal class EpisodeSave(val scope: AccountScope, val episode: PodcastEpisode) {
    private enum class Phase { Active, Cancelled, Publishing }
    private val phase = AtomicReference(Phase.Active)
    val calls = DiscoveryCalls()
    val active get() = phase.get() == Phase.Active && scope.owner.previewOwnerCurrent(scope)
    val cancelled get() = phase.get() == Phase.Cancelled
    fun cancel() { if (phase.compareAndSet(Phase.Active, Phase.Cancelled)) calls.cancel() }
    fun publish() = synchronized(scope.owner) {
        scope.owner.discoveryCurrent(scope) && phase.compareAndSet(Phase.Active, Phase.Publishing)
    }
}

internal enum class EpisodeFailure { Transfer, LibraryFull }
internal data class EpisodeProgress(val save: EpisodeSave, val percent: Int = 0, val failure: EpisodeFailure? = null) {
    val failed get() = failure != null
}

// The scanner cannot publish an arbitrary prefix; its durable store also counts missing rows.
internal fun canIndexEpisode(stored: Int, visible: Int): Boolean =
    stored in 0 until DomainFile.MAX_RECORDS && visible in 0 until AndroidAudioAccess.MAX_FILES

private class LibraryFull : Exception()

/** User-initiated saves outlive the row but not its account. Publication never touches the queue. */
internal class PodcastDownloads(private val graph: AppGraph) : AutoCloseable {
    val files = PodcastFiles(graph.applicationContext)
    private val active = ConcurrentHashMap<String, EpisodeSave>()
    private val slots = Semaphore(2)
    private val publication = Any()
    private val mutable = MutableStateFlow<Map<String, EpisodeProgress>>(emptyMap())
    val progress = mutable.asStateFlow()
    private val phone = graph.phoneAudio
    // Project only proven copies on IO. A file that went missing or changed must not retain a Play action.
    val saved = files.copies.filterNotNull().combine(phone.state) { copies, state ->
        val indexed = if (copies.isEmpty() || !state.permission) emptyMap() else
            state.snapshot?.files.orEmpty().associateBy { it.objectId.objectId }
        buildMap<String, DeviceAudio> {
            for ((id, copy) in copies) indexed[copy.key]?.takeIf(copy::matches)?.let { put(id, it) }
        }
    }.stateIn(graph.io, SharingStarted.WhileSubscribed(replayExpirationMillis = 0), null)

    // Never let a new save race startup reconciliation of an earlier process's pending rows.
    private val recovery = graph.io.async {
        if (Build.VERSION.SDK_INT >= 29) files.recoverAbandoned(phone.platform)
        files.load()
    }

    init {
        graph.io.launch { graph.session.scopeRevision.combine(graph.session.state) { _, _ -> Unit }.collect {
            active.values.filterNot { graph.session.previewOwnerCurrent(it.scope) }.forEach { it.cancel() }
            mutable.update { rows -> rows.filterValues { graph.session.previewOwnerCurrent(it.save.scope) } }
        } }
    }

    fun save(scope: AccountScope, episode: PodcastEpisode) {
        if (Build.VERSION.SDK_INT < 29 || !graph.session.discoveryCurrent(scope) || !phone.state.value.permission) return
        val id = episode.id
        val ticket = EpisodeSave(scope, episode)
        if (active.putIfAbsent(id, ticket) != null) return
        fun progress(percent: Int) {
            mutable.update { if (ticket.active) it + (id to EpisodeProgress(ticket, percent)) else it }
        }
        progress(0)
        graph.io.launch {
            val job = currentCoroutineContext().job
            val cancel = { job.cancel() }
            var failure: EpisodeFailure? = null
            try {
                // Cancellation also releases a queued save that has not yet acquired a slot.
                if (ticket.calls.track(cancel)) slots.withPermit {
                    recovery.await()
                    if (ticket.active) download(ticket, ::progress)
                }
            } catch (e: CancellationException) { throw e }
            catch (_: LibraryFull) { failure = EpisodeFailure.LibraryFull }
            catch (_: Exception) { failure = EpisodeFailure.Transfer }
            finally {
                ticket.calls.untrack(cancel)
                active.remove(id, ticket)
                mutable.update { rows ->
                    when {
                        rows[id]?.save !== ticket -> rows
                        failure != null && !ticket.cancelled && graph.session.previewOwnerCurrent(scope) ->
                            rows + (id to EpisodeProgress(ticket, failure = failure))
                        else -> rows - id
                    }
                }
            }
        }
    }

    fun cancel(save: EpisodeSave) {
        if (active[save.episode.id] === save) save.cancel()
    }

    @RequiresApi(29)
    private fun requireLibraryRoom() {
        if (!hasLibraryRoom(checkNotNull(phone.state.value.snapshot).files)) throw LibraryFull()
    }

    @RequiresApi(29)
    internal fun hasLibraryRoom(stored: List<DeviceAudio>): Boolean {
        val visible = checkNotNull(graph.applicationContext.contentResolver.query(
            MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL), arrayOf(MediaStore.MediaColumns._ID),
            "${MediaStore.MediaColumns.IS_PENDING}=0", null, null)).use { it.count }
        if (!canIndexEpisode(stored.size, visible)) return false
        // Publication is serialized, scanning is not. The durable receipt and the published
        // provider row together reserve a slot until that object appears in the phone index.
        val free = DomainFile.MAX_RECORDS - stored.size
        val copies = files.load().values
        if (copies.size < free) return true
        val indexed = stored.mapNotNullTo(hashSetOf()) { row ->
            row.objectId.objectId.takeIf { row.objectId.provider == "android-content" }
        }
        val unscanned = copies.asSequence().filterNot { it.key in indexed }
            .distinctBy { it.key }.filter(::published).take(free).count()
        return unscanned < free
    }

    @RequiresApi(29)
    private fun download(ticket: EpisodeSave, progress: (Int) -> Unit) {
        val episode = ticket.episode
        val stamp = checkNotNull(phone.platform.storageAccessStamp())
        files.recover(phone.platform, episode.id)
        val previous = files.load()[episode.id]
        // There is a gap between publishing a MediaStore row and the next whole phone scan.
        // Retry the scan, not the download, during this interval or after an interrupted acknowledgement.
        if (previous != null && exists(previous)) {
            phone.refresh()
            return
        }
        requireLibraryRoom()
        var pending: PendingEpisode? = null
        var recorded = false
        var published = false
        try {
            val copy = graph.api.podcastMedia(ticket.scope, episode, false, ticket.calls, { ticket.active }) { input, length ->
                check(phone.platform.storageAccessStamp() == stamp && ticket.active)
                PendingEpisode(graph.applicationContext, phone.platform, episode, files).also { pending = it }
                    .write(input, length, { ticket.active }, progress)
            }
            check(ticket.active)
            // Persist the receipt before publishing: a process death after the MediaStore update
            // must not prompt a second download. Only roll back a confirmed pending-row deletion.
            files.record(episode.id, copy)
            recorded = true
            // A second transfer may have published the last available row during this download.
            synchronized(publication) {
                requireLibraryRoom()
                checkNotNull(pending).publish { phone.platform.storageAccessStamp() == stamp && ticket.publish() }
                published = true
            }
        } finally {
            if (!published) {
                val discarded = runCatching { pending?.discard() == true }.getOrDefault(false)
                if (recorded && discarded) files.record(episode.id, previous)
                if (recorded && !discarded) phone.refresh()
            }
        }
        phone.refresh()
    }

    // A missing index entry can mean a scan is still queued. Only an actual provider
    // observation under the same storage grant can offer a replacement download.
    @RequiresApi(29)
    suspend fun needsReplacement(copy: EpisodeCopy): Boolean = withContext(Dispatchers.IO) {
        val stamp = phone.platform.storageAccessStamp() ?: return@withContext false
        try { !exists(copy) && phone.platform.storageAccessStamp() == stamp }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { false }
    }

    @RequiresApi(29)
    private fun published(copy: EpisodeCopy): Boolean {
        val uri = episodeUri(copy.uri) ?: return false
        val resolver = graph.applicationContext.contentResolver
        val present = checkNotNull(resolver.query(uri, arrayOf(MediaStore.MediaColumns.IS_PENDING), null, null, null))
            .use { it.moveToFirst() && it.getInt(0) == 0 }
        return present && phone.platform.identity(uri).key == copy.key
    }

    @RequiresApi(29)
    private fun exists(copy: EpisodeCopy): Boolean {
        if (!published(copy)) return false
        val indexed = phone.state.value.snapshot?.files?.singleOrNull { it.objectId.objectId == copy.key && it.available }
        return indexed == null || copy.matches(indexed)
    }

    override fun close() { active.values.forEach { it.cancel() } }
}
