package com.soundq.android.data.discovery

import com.soundq.android.data.*
import com.soundq.android.data.catalog.*
import com.soundq.android.data.imports.ImportBatchProgress
import com.soundq.android.data.imports.ImportJob
import com.soundq.android.data.imports.ImportJobId
import com.soundq.android.data.imports.ImportedRecording
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.data.imports.ImportStatus
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import java.util.concurrent.atomic.AtomicBoolean

/** The server keeps every job it ever had, in no order. The last one for a song is the one that counts. */
internal fun List<ImportJob>.newestBySong() = filter { it.song != null }.groupBy { it.song!!.mbid }.map { (_, jobs) -> jobs.maxBy { it.created } }

private val finished = compareBy<ImportJob, java.time.Instant?>(nullsFirst()) { it.completed }.thenBy { it.created }
/** Tracks of downloads that finished before another one of the same song, and the track of the last. */
internal fun List<ImportJob>.earlierCopies(): Map<TrackId, TrackId> {
    val songs = filter { it.song != null && it.track != null && it.status == ImportStatus.Complete }.groupBy { it.song!!.mbid }
    // A track under two songs could be either of them.
    val shared = songs.values.flatMap { jobs -> jobs.map { it.track }.distinct() }.groupingBy { it }.eachCount().filterValues { it > 1 }.keys
    return songs.values.flatMap { jobs -> jobs.maxWith(finished).track!!.let { last -> jobs.map { it.track!! }.filter { it != last && it !in shared }.map { it to last } } }.toMap()
}

internal fun ImportedRecording.covers(): List<CaaArtworkRef> =
    listOfNotNull(cover?.let(CaaArtworkRef::of) ?: edition?.let { id -> runCatching { CaaArtworkRef.Edition(ReleaseMbid(id)) }.getOrNull() })

/** The song as the listener saw it. Shown while it is added or given a source, and never sent to the server. */
internal class SongFacts(val recording: RecordingMbid, val title: String, val artist: String, val album: String = "",
    val version: String = "", val lengthMs: Long? = null, val covers: List<CaaArtworkRef> = emptyList(),
    val index: IndexRef? = null, val edition: ReleaseMbid? = null, val track: String = "", val disc: Int? = null) {
    override fun toString() = "SongFacts([redacted])"
}

internal enum class AddPhase { Idle, Sending, Working, Saved, Failed, Unknown }
/** What the last Add, or the last try at playing, found out about a source for this song. */
internal enum class SourceNeed { None, NotFound, CouldNotSearch }

internal data class SongAdd(val song: SongFacts, val phase: AddPhase = AddPhase.Idle, val need: SourceNeed = SourceNeed.None,
    /** An upload this listener chose, here or for playing. Add uses it without asking again. */
    val pick: Upload? = null, val job: ImportJobId? = null, val track: TrackId? = null, val lengthMs: Long? = null,
    /** The title this account already saved [pick] under. */
    val usedBy: String? = null,
    /** What the server was last asked for. Null means its own match. */
    val sent: ImportSource? = null,
    /** The copy this account had when it picked another upload. It stays, and plays, until the new one takes its place. */
    val copy: TrackId? = null,
    /** Downloads that a newer choice took over. */
    val replaced: Set<ImportJobId> = emptySet(),
    /** This song's downloads that had already ended, well or badly, when it was asked for again. */
    val earlier: Set<ImportJobId> = emptySet(),
    /** It had failed before this app started, so nothing watches it any more. */
    internal val past: Boolean = false,
    /** The add still running while a newer choice waits for the server's answer. */
    internal val before: SongAdd? = null, internal val order: Long = 0) {
    val busy get() = phase == AddPhase.Sending || phase == AddPhase.Working
    val replaces get() = copy != null
    /** This add, then any it is replacing. */
    internal val chain get() = generateSequence(this) { it.before }
    internal fun with(order: Long, change: (SongAdd) -> SongAdd): SongAdd? =
        if (this.order == order) change(this) else before?.with(order, change)?.let { copy(before = it) }
    override fun toString() = "SongAdd($phase)"
}

internal sealed interface AddOutcome {
    data object Accepted : AddOutcome
    data object NeedsSource : AddOutcome
    data object Failed : AddOutcome
    /** One upload is never two songs. [title] is the song this account saved it as. */
    data class AlreadySaved(val title: String) : AddOutcome
    /** The upload picked is the one this account's copy came from. */
    data object AlreadyYours : AddOutcome
    /** Already in hand, or the listener chose something newer. */
    data object Ignored : AddOutcome
    /** This server has no such request. */
    data object Older : AddOutcome
}

/**
 * Discover's adds and chosen uploads for the signed-in account, in memory. An accepted Add outlives the page it was
 * tapped on. Signing out, or into another account, forgets all of it.
 */
internal class MusicAdds(private val api: SoundQApi, private val io: CoroutineScope, /** Watches a job. Returns where it stands when it was already known, because asking twice can return the same job. */
    private val follow: (AccountScope, ImportJobId) -> ImportStatus?,
    /** Stops watching a job a newer choice replaced. */
    private val drop: (ImportJobId) -> Unit,
    /** The Library changed: the new copy, when the server described it, and the one whose place it took. */
    private val saved: (AccountScope, Track?, TrackId?) -> Unit) {
    private val mutable = MutableStateFlow<Map<RecordingMbid, SongAdd>>(emptyMap())
    val state: StateFlow<Map<RecordingMbid, SongAdd>> = mutable
    private var owner: AccountScope? = null
    private var orders = 0L
    private val batches = mutableMapOf<String, Long>()
    private val matched = mutableMapOf<RecordingMbid, ImportSource>()
    private val sending = mutableMapOf<RecordingMbid, Deferred<AddOutcome>>()
    private var checking = false
    private var resumed: AccountScope? = null
    /** Library news that arrived while a check was open. Any amount of it is one more look. */
    private var owed: AccountScope? = null
    /** The song and upload last sent to the player as a preview. The player itself says whether it still sounds. */
    val sounding = MutableStateFlow<Pair<RecordingMbid, ImportSource>?>(null)
    /** Tracks that left the Library or were replaced, here or on another device. Every row asks it for the copy to play. */
    val changes get() = api.presence.changes
    init { api.presence.onGone = ::forget }

    @Synchronized fun retire() { api.presence.retire(); owner = null; mutable.value = emptyMap(); batches.clear(); matched.clear(); sending.clear(); owed = null; resumed = null; sounding.value = null }
    @Synchronized fun retireObsolete() { if (owner?.let(api.session::previewOwnerCurrent) == false) retire() }
    @Synchronized private fun enter(scope: AccountScope): Boolean {
        retireObsolete()
        if (!api.session.previewOwnerCurrent(scope)) return false
        owner = scope
        return true
    }
    /** Every page captures the account for itself, so the same sign-in is the same owner. */
    @Synchronized private fun owns(scope: AccountScope) = owner?.let { it.owner === scope.owner && it.epoch == scope.epoch && it.accountId == scope.accountId } == true &&
        api.session.previewOwnerCurrent(scope)
    /** An answer changes only the add it belongs to. It is false once that add was replaced. */
    @Synchronized private fun put(scope: AccountScope, recording: RecordingMbid, order: Long, change: (SongAdd) -> SongAdd): Boolean {
        val now = mutable.value[recording]?.takeIf { owns(scope) } ?: return false
        mutable.value += recording to (now.with(order, change) ?: return false)
        return true
    }
    @Synchronized private fun newest(scope: AccountScope, recording: RecordingMbid, order: Long) =
        owns(scope) && mutable.value[recording]?.order == order
    @Synchronized fun find(scope: AccountScope, recording: RecordingMbid) = mutable.value[recording]?.takeIf { owns(scope) }

    @Synchronized fun chose(scope: AccountScope, song: SongFacts, upload: Upload) {
        if (!enter(scope)) return
        val prior = mutable.value[song.recording] ?: SongAdd(song)
        mutable.value += song.recording to prior.copy(song = song, pick = upload, need = SourceNeed.None, usedBy = null)
    }
    /** Playing an upload says nothing about the Library. Automatic matching's own pick is remembered so the sheet can name it. */
    @Synchronized fun heard(scope: AccountScope, song: SongFacts, source: ImportSource, automatic: ImportSource? = null) {
        if (!enter(scope)) return
        sounding.value = song.recording to source
        automatic?.let { matched[song.recording] = it }
    }
    @Synchronized fun automatic(scope: AccountScope, recording: RecordingMbid) = matched[recording]?.takeIf { owns(scope) }
    @Synchronized fun needsSource(scope: AccountScope, song: SongFacts, need: SourceNeed) {
        if (!enter(scope)) return
        val prior = mutable.value[song.recording] ?: SongAdd(song)
        mutable.value += song.recording to prior.copy(song = song, need = need)
    }

    /**
     * The tap is the account's, not the page's. A lost reply is never sent again; the listener may tap Add again. An
     * upload the listener picks is always sent, whatever was saved or started before it, and after any earlier request has
     * its answer. [copy] is what the account has of this song at the moment of the tap.
     */
    @Synchronized fun add(scope: AccountScope, song: SongFacts, upload: Upload?, copy: TrackId? = null): Deferred<AddOutcome> {
        val recording = song.recording
        if (!enter(scope)) return CompletableDeferred(AddOutcome.Ignored)
        val prior = mutable.value[recording]
        val earlier = sending[recording]
        if (upload == null && (prior?.phase == AddPhase.Saved || prior?.busy == true)) return CompletableDeferred(AddOutcome.Ignored)
        // The very same request is still waiting for its answer.
        if (upload != null && prior?.phase == AddPhase.Sending && prior.sent?.url == upload.source.url && earlier != null) return earlier
        val order = ++orders
        mutable.value += recording to SongAdd(song, AddPhase.Sending, pick = upload, sent = upload?.source,
            copy = copy ?: (prior?.track ?: prior?.copy)?.let(changes.value::copy),
            lengthMs = prior?.lengthMs,
            replaced = prior?.replaced.orEmpty(), earlier = prior?.earlier.orEmpty() + listOfNotNull(prior?.job?.takeIf { !prior.busy }), before = prior?.takeIf { it.busy || it.phase == AddPhase.Saved }, order = order)
        return io.async { earlier?.join(); send(scope, song, upload, order) }.also { sending[recording] = it }
    }

    private fun send(scope: AccountScope, song: SongFacts, upload: Upload?, order: Long): AddOutcome {
        val recording = song.recording
        val sent = AtomicBoolean()
        fun waiting() = synchronized(this) { mutable.value[recording]?.chain?.firstOrNull { it.order == order }?.before?.takeIf { it.phase != AddPhase.Saved }?.job }
        val outcome = try {
            val receipt = api.musicReads.add(scope, recording, upload?.source, song.edition, song.index,
                dispatch = { newest(scope, recording, order) && sent.compareAndSet(false, true) }, valid = { owns(scope) })
            when (receipt) {
                is AddReceipt.Owned -> {
                    // Going back to the copy you have takes back a newer pick.
                    if (upload != null) waiting()?.let { old -> put(scope, recording, order) { it.copy(replaced = it.replaced + old) }; drop(old) }
                    finish(scope, recording, order, receipt.track, picked = upload == null)
                    if (upload != null) AddOutcome.AlreadyYours else AddOutcome.Accepted
                }
                is AddReceipt.Job -> {
                    val old = waiting()?.takeIf { it != receipt.id }
                    put(scope, recording, order) { it.copy(phase = AddPhase.Working, job = receipt.id, before = null, replaced = it.replaced + listOfNotNull(old)) }
                    old?.let(drop)
                    follow(scope, receipt.id)?.let { settle(scope, recording, order, receipt.id, it) }
                    AddOutcome.Accepted
                }
            }
        } catch (refused: MusicRefused) {
            // A source the listener chose cannot be "not found" by matching; it simply could not be added.
            val need = when (refused.reason.takeIf { upload == null }) {
                MusicRefusal.NoSource -> SourceNeed.NotFound
                MusicRefusal.SourcesUnavailable -> SourceNeed.CouldNotSearch
                else -> SourceNeed.None
            }
            put(scope, recording, order) { add ->
                // The server changed nothing, so a download it already accepted goes on.
                add.before?.takeIf { it.phase in setOf(AddPhase.Working, AddPhase.Unknown, AddPhase.Saved) }
                    ?: add.copy(phase = if (need != SourceNeed.None) AddPhase.Idle else AddPhase.Failed, need = need, usedBy = refused.usedBy, before = null)
            }
            if (need != SourceNeed.None) AddOutcome.NeedsSource else refused.usedBy?.let(AddOutcome::AlreadySaved) ?: AddOutcome.Failed
        } catch (_: MusicRouteMissing) {
            synchronized(this) { if (newest(scope, recording, order)) mutable.value -= recording }
            AddOutcome.Older
        } catch (_: Exception) {
            // The server may have taken the newer choice, so what the older download does next says nothing.
            waiting()?.let(drop)
            put(scope, recording, order) { it.copy(phase = AddPhase.Failed, before = null) }
            AddOutcome.Failed
        }
        // Only the newest choice has anything to tell the listener.
        return synchronized(this) { val now = mutable.value[recording]?.order; if (now != null && now > order) AddOutcome.Ignored else outcome }
    }

    /** [picked] is false when the server only named the copy that was already there. */
    private fun finish(scope: AccountScope, recording: RecordingMbid, order: Long, track: TrackId, picked: Boolean = true) {
        // The job's own answer and the import observer can both report the same finished download.
        val mine = synchronized(this) { mutable.value[recording]?.chain?.firstOrNull { it.order == order } }
        if (mine?.phase == AddPhase.Saved && mine.track == track) return
        // The real audio may be longer or shorter than the song MusicBrainz lists.
        val found = runCatching { api.music.accountCopy(scope, track) { owns(scope) } }.getOrNull()
        // The same upload can be saved again as the track that was removed earlier.
        if (owns(scope)) api.presence.saved(scope, api.presence.now(), listOf(track))
        val old = mine?.copy
        // Rows and the player must know where the song went before anything can say that the old copy is missing.
        if (old != null && old != track && owns(scope)) api.presence.replaced(scope, old, track)
        val done = put(scope, recording, order) { it.before?.takeIf { kept -> !picked && kept.phase == AddPhase.Saved && kept.track == track } ?: it.copy(phase = AddPhase.Saved, track = track, copy = old?.takeIf { old -> picked && old != track },
            lengthMs = found?.durationMs?.takeIf { ms -> ms > 0 }, before = null) }
        if (done && old != track) saved(scope, found, old)
    }

    /** Follows accepted jobs through the one import observer. Only a job with a track is in the Library. */
    suspend fun observe(jobs: Flow<Map<String, ImportStatus?>>) {
        jobs.collect { facts ->
            val scope = synchronized(this) { owner } ?: return@collect
            for ((recording, newest) in state.value) for (add in newest.chain) {
                val id = add.job ?: continue
                if (add.phase != AddPhase.Working && add.phase != AddPhase.Unknown || id.value !in facts) continue
                withContext(Dispatchers.IO) { settle(scope, recording, add.order, id, facts[id.value]) }
            }
        }
    }
    private fun settle(scope: AccountScope, recording: RecordingMbid, order: Long, id: ImportJobId, status: ImportStatus?) {
        fun show(phase: AddPhase) = put(scope, recording, order) { if (it.job == id && it.phase != phase) it.copy(phase = phase) else it }
        when (status) {
            ImportStatus.Complete -> {
                val track = runCatching { api.importJob(scope, id) { owns(scope) } }.getOrNull()?.track
                if (track != null) finish(scope, recording, order, track) else show(AddPhase.Unknown)
            }
            ImportStatus.Failed -> show(AddPhase.Failed)
            null -> show(AddPhase.Unknown)
            else -> show(AddPhase.Working)
        }
    }

    /**
     * Adds from before this app started, once for each sign-in. The server finishes what it accepted without us, and its
     * list is the only record of it.
     */
    fun resume(scope: AccountScope) {
        synchronized(this) { if (!enter(scope) || resumed != null) return; resumed = scope }
        runCatching { api.recentImports(scope) { owns(scope) } }.onSuccess { take(scope, it) }
            .onFailure { synchronized(this) { if (resumed === scope) resumed = null } }
    }
    /** What the server's list says about songs this app is not already following. Anything newer here is left alone. */
    fun take(scope: AccountScope, jobs: List<ImportJob>) {
        if (synchronized(this) { !enter(scope) }) return
        jobs.newestBySong().sortedBy { it.created }.forEach { job ->
            // An earlier one that was saved is the copy this one is to replace.
            val copy = jobs.filter { it.song?.mbid == job.song?.mbid && it.id != job.id && it.status == ImportStatus.Complete }.maxWithOrNull(finished)?.track
            adopt(scope, job, checkNotNull(job.song), copy)
        }
    }
    private fun adopt(scope: AccountScope, job: ImportJob, song: ImportedRecording, copy: TrackId?) {
        val recording = RecordingMbid(song.mbid)
        val order = synchronized(this) {
            if (!owns(scope)) return
            val prior = mutable.value[recording]
            val known = prior != null && (prior.busy || prior.phase == AddPhase.Saved || prior.chain.any { it.job == job.id } || job.id in prior.replaced + prior.earlier)
            // A finished one is news only when it is the answer that was lost.
            if (known || job.status == ImportStatus.Complete && (job.track == null || prior?.phase != AddPhase.Failed || prior.job != null || job.track == prior.copy)) return
            val facts = prior?.song ?: SongFacts(recording, song.title, song.artist, song.album, lengthMs = song.durationMs,
                covers = song.covers(),
                edition = song.edition?.let { id -> runCatching { ReleaseMbid(id) }.getOrNull() })
            val ended = job.status == ImportStatus.Failed
            (++orders).also { order ->
                mutable.value += recording to SongAdd(facts, if (ended) AddPhase.Failed else AddPhase.Working, pick = prior?.pick ?: song.picked?.let(Upload::again),
                    job = job.id, sent = song.picked, copy = prior?.copy ?: copy, earlier = prior?.earlier.orEmpty() + listOfNotNull(prior?.job), past = ended, order = order)
            }
        }
        if (job.status == ImportStatus.Complete) finish(scope, recording, order, checkNotNull(job.track))
        else if (job.status != ImportStatus.Failed) follow(scope, job.id)?.let { settle(scope, recording, order, job.id, it) }
    }

    private fun kept(scope: AccountScope) = mutable.value.takeIf { owns(scope) }.orEmpty().filterValues { it.phase == AddPhase.Saved && it.track != null }
    /** These left the Library. Their songs can be added again, with any source. Nothing is read here. */
    @Synchronized private fun forget(scope: AccountScope, tracks: Set<TrackId>) { mutable.value -= kept(scope).filterValues { it.track in tracks }.keys }
    /**
     * The Library may have changed, perhaps on another device. One read covers every song saved here, one check runs at a
     * time, and it announces nothing, because this is itself the answer to an announcement. What is missing comes back
     * through [forget].
     */
    @Synchronized fun recheck(scope: AccountScope) {
        if (kept(scope).isEmpty()) return
        owed = scope
        if (checking) return
        checking = true
        io.launch { while (true) check(next() ?: break) }
    }
    @Synchronized private fun next() = owed.also { owed = null; checking = it != null }
    private fun check(scope: AccountScope) {
        val kept = synchronized(this) { kept(scope) }
        runCatching { api.music.accountCopies(scope, kept.values.mapNotNull { it.track }.distinct()) { owns(scope) } }
    }

    /** The songs behind a batch, newest last, when Discover started all of it. */
    @Synchronized fun batch(progress: ImportBatchProgress): List<SongAdd>? {
        val mine = mutable.value.values.mapNotNull { add -> add.chain.firstOrNull { it.job != null && !it.past } }
            .filter { batches.getOrPut(it.job!!.value) { progress.identity } == progress.identity }.sortedBy { it.order }
        val jobs = mine.sumOf { add -> 1 + (add.earlier - setOfNotNull(add.job)).count { batches[it.value] == progress.identity } }
        return mine.takeIf { it.isNotEmpty() && jobs == progress.active + progress.complete + progress.failed + progress.unknown }
    }
    /** Songs with an import, newest first. Imports names them instead of their provider. */
    fun started(scope: AccountScope, all: Map<RecordingMbid, SongAdd>) =
        if (owns(scope)) all.values.filter { add -> add.chain.any { it.job != null } }.sortedByDescending { it.order } else emptyList()
}
