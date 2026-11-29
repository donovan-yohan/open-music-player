package com.soundq.android.data.playalong

import com.soundq.android.data.AccountScope
import com.soundq.android.data.SoundQApi
import com.soundq.android.data.TrackId
import com.soundq.android.playback.PlayAlongOwner
import com.soundq.android.playback.PlaybackProjection
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.concurrent.atomic.AtomicBoolean

internal data class PlayAlongState(
    val lyrics: LyricLane = LyricLane.State.Loading,
    val chords: ChordLane = ChordLane.State.Loading,
    val sourceChanged: Boolean = false,
)

// Repeat One changes seek authority, not the identity of either attached lane.
// Reuse every existing owner check, masking only the boundary for lane comparisons.
private fun PlaybackProjection.withLaneBoundary(boundary: Long): PlaybackProjection {
    val source = playAlongSource ?: return this
    return if (source.boundary == boundary) this else copy(playAlongSource = source.copy(boundary = boundary))
}

internal fun capturePlayAlongLaneOwner(scope: AccountScope, p: PlaybackProjection): PlayAlongOwner? =
    PlayAlongOwner.capture(scope, p.withLaneBoundary(0))

internal fun PlayAlongOwner.matchesLanes(p: PlaybackProjection): Boolean = matches(p.withLaneBoundary(source.boundary))

/** The mounted visit owns reads, not playback. Each lane settles independently on Main. */
internal class PlayAlongVisit(
    private val scope: AccountScope,
    private val owner: PlayAlongOwner,
    private val latest: () -> PlaybackProjection,
    private val api: SoundQApi,
    private val jobs: CoroutineScope,
    private val pollDelayMs: Long = 2_500,
    private val routeCurrent: () -> Boolean = { true },
) {
    private val active = AtomicBoolean(true)
    private val usable = AtomicBoolean(true)
    private val track = TrackId(owner.source.trackId)
    private val revision = owner.source.revision
    private val mutable = MutableStateFlow(PlayAlongState())
    val state = mutable.asStateFlow()
    // Capture the observation, not the presentation state: Loading carries no revision.
    private class LyricObservation(val revision: String?, val permitsResolve: Boolean)
    private var lyricObservation: LyricObservation? = null
    private var lyricJob: Job? = null
    private var chordJob: Job? = null
    private var started = false

    fun current() = active.get() && routeCurrent() && scope.owner.remoteCurrent(scope) && owner.matchesLanes(latest())

    /** Never use the visit's lane identity as a seek token. Capture the exact rendered boundary. */
    fun seekOwner(captured: PlaybackProjection): PlayAlongOwner? =
        if (owner.matchesLanes(captured)) PlayAlongOwner.capture(scope, captured) else null

    private fun valid() = current() && usable.get()
    fun start() {
        if (started || !valid()) return
        started = true
        loadLyrics()
        loadChords()
    }
    fun close() { active.set(false); lyricJob?.cancel(); chordJob?.cancel() }

    fun retryLyrics(observed: LyricLane) {
        if (observed !== mutable.value.lyrics || observed !in setOf(LyricLane.State.Retryable, LyricLane.State.Invalid)) return
        loadLyrics()
    }
    private fun loadLyrics() {
        if (!valid() || lyricJob?.isActive == true) return
        val observedAtDispatch = lyricObservation
        mutable.value = mutable.value.copy(lyrics = LyricLane.State.Loading)
        lyricJob = jobs.launch {
            try {
                val doc = withContext(Dispatchers.IO) { api.playAlong(scope, track, revision, resolveLyrics = true, ::valid) }
                if (!valid()) return@launch
                val observed = lyricObservation
                if (observed !== observedAtDispatch && (observed?.permitsResolve != true || observed.revision != doc.lyricsRevision)) {
                    if (mutable.value.lyrics == LyricLane.State.Loading) {
                        mutable.value = mutable.value.copy(lyrics = LyricLane.State.Retryable)
                    }
                    return@launch
                }
                lyricObservation = LyricObservation(doc.lyricsRevision, doc.lyrics != LyricLane.State.Unavailable)
                mutable.value = mutable.value.copy(lyrics = when(doc.lyrics) {
                    LyricLane.State.NotRequested -> LyricLane.State.Retryable
                    else -> doc.lyrics
                })
            } catch (e: CancellationException) { throw e }
            catch (e: PlayAlongRefusal) { refuse(e) }
            catch (_: Exception) {
                if (valid() && mutable.value.lyrics == LyricLane.State.Loading) {
                    mutable.value = mutable.value.copy(lyrics = LyricLane.State.Retryable)
                }
            }
        }
    }

    fun chordAction(observed: ChordLane) {
        if (observed !== mutable.value.chords) return
        when(observed) {
            ChordLane.State.NotRequested, ChordLane.State.Failed -> loadChords(generate = true)
            ChordLane.State.ReadFailed, ChordLane.State.Invalid -> loadChords()
            else -> Unit
        }
    }
    private fun loadChords(generate: Boolean = false) {
        if (!valid() || chordJob?.isActive == true) return
        mutable.value = mutable.value.copy(chords = ChordLane.State.Loading)
        chordJob = jobs.launch {
            try {
                if (generate) {
                    val receipt = withContext(Dispatchers.IO) { api.requestPlayAlongChords(scope, track, revision, ::valid) }
                    if (!valid()) return@launch
                    mutable.value = mutable.value.copy(chords = receipt)
                    if (receipt is ChordLane.Busy) {
                        // A busy response never schedules another write. Honor the cooldown and let the user retry.
                        delay(receipt.seconds * 1000L)
                        if (valid()) mutable.value = mutable.value.copy(chords = ChordLane.State.NotRequested)
                        return@launch
                    }
                    if (receipt != ChordLane.Pending && receipt != ChordLane.State.Loading) return@launch
                }
                val settled = withTimeoutOrNull(125_000L) {
                    if (generate && mutable.value.chords == ChordLane.Pending) delay(pollDelayMs)
                    while (valid()) {
                        val observedAtDispatch = lyricObservation
                        val doc = withContext(Dispatchers.IO) { api.playAlong(scope, track, revision, resolveLyrics = false, ::valid) }
                        if (!valid()) break
                        val current = mutable.value
                        // An older passive read may not roll back a resolve accepted while it was in flight.
                        val lyrics = if (lyricObservation === observedAtDispatch) {
                            val eligible = doc.lyrics == LyricLane.State.NotRequested && doc.lyricsRevision != null
                            lyricObservation = LyricObservation(doc.lyricsRevision, eligible)
                            retainLyrics(current.lyrics, doc)
                        } else current.lyrics
                        mutable.value = current.copy(lyrics = lyrics, chords = doc.chords)
                        if (doc.chords != ChordLane.Pending) break
                        delay(pollDelayMs)
                    }
                    true
                }
                if (settled == null && valid()) mutable.value = mutable.value.copy(chords = ChordLane.State.ReadFailed)
            } catch (e: CancellationException) { throw e }
            catch (e: PlayAlongRefusal) { refuse(e) }
            catch (_: Exception) {
                if (valid()) {
                    // A failed/unacknowledged read says nothing new about lyric authority. A
                    // subsequent valid passive document must still prove any retained revision.
                    mutable.value = mutable.value.copy(chords = ChordLane.State.ReadFailed)
                }
            }
        }
    }
    private fun refuse(e: PlayAlongRefusal) {
        if (valid() && usable.compareAndSet(true, false)) {
            mutable.value = PlayAlongState(LyricLane.State.Unavailable, ChordLane.State.Unavailable, e.retiredSource)
        }
    }
}
