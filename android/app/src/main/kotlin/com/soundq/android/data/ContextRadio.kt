package com.soundq.android.data

import com.soundq.android.data.discovery.NoCatalogSnapshot
import com.soundq.android.data.playlists.PlaylistDetail
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.UUID
import kotlin.random.Random

// One preview or handoff can scan through excluded ranks. Share the old three-by-three
// request ceiling across all candidate batches, even when a batch can't be played.
internal class RadioReadBudget {
    private var remaining = 9

    fun claim(): Boolean {
        if (remaining == 0) return false
        remaining--
        return true
    }
}

internal data class RadioWindow(val source: RadioSourceKey, val ids: List<TrackId>, val mbids: List<String>, val offset: Int = 0)

internal fun List<RadioPick>.outside(tracks: Set<TrackId>, recordings: Set<String>) = filterNot { row ->
    when (row) {
        is RadioRecommendation -> row.track.id in tracks
        is RadioPick.Stream -> row.recording.mbid in recordings
    }
}

internal data class RadioPageState(val mode: SongRadioMode, val variation: Int,
    val ranked: List<RadioPick>? = null, val failed: Boolean = false, val unpublished: Boolean = false, val request: Any = Any(),
    val sources: String = "all", val hidden: List<RadioPick> = emptyList(), val earlier: List<RadioPick> = emptyList(),
    val window: RadioWindow? = null, val filtered: Boolean = false, val recent: List<TrackId> = emptyList()) {
    val rows = ranked?.filterNot { it in hidden }
    fun reset() = copy(ranked = null, failed = false, unpublished = false, request = Any(), earlier = emptyList(),
        window = null, filtered = false)
}

/** One in-memory cursor. A read never consumes a row or confers playback authority. */
internal class ContextRadio(val scope: AccountScope, val key: RadioSourceKey, private val api: SoundQApi,
    members: List<TrackId> = emptyList()) {
    @Volatile private var members = members
    @Synchronized fun membership(ids: List<TrackId>) {
        if (members == ids) return
        revision++
        members = ids
        val page = mutable.value
        mutable.value = page.reset()
    }
    val token = UUID.randomUUID().toString()
    private val loading = Mutex()
    private val mutable = MutableStateFlow(RadioPageState(SongRadioMode.Playlist, key.variation))
    val state: StateFlow<RadioPageState> = mutable
    private val tracks = linkedSetOf<TrackId>()
    private val recordings = linkedSetOf<String>()
    @Volatile private var retired = false
    @set:Synchronized @Volatile internal var withdrawStandby: (() -> Unit)? = null
    @Volatile var revision = 0L
        private set(value) {
            field = value
            withdrawStandby?.invoke()
        }
    fun captureMode(): () -> Boolean {
        val expected = revision
        return { !retired && revision == expected && api.session.remoteCurrent(scope) }
    }

    fun current(page: RadioPageState) = !retired && mutable.value === page && api.session.remoteCurrent(scope)
    @Synchronized fun retire() { retired = true; revision++ }

    @Synchronized fun restrict(sources: String): RadioPageState {
        val page = mutable.value
        if (!retired && page.sources != sources) {
            revision++
            mutable.value = page.reset().copy(sources = sources)
        }
        return mutable.value
    }

    // Explicit Play beyond Library must not change the queue's persisted source restriction.
    @Synchronized fun catalogStation(): ContextRadio {
        val page = mutable.value
        if (page.sources == "catalog" && page.rows != null) return this
        return ContextRadio(scope, key, api, members).also {
            it.mutable.value = page.reset().copy(sources = "catalog", earlier = page.earlier)
            it.recordings.addAll(recordings)
        }
    }

    @Synchronized fun dismiss(page: RadioPageState, row: RadioPick) {
        if (mutable.value !== page || retired || page.rows?.none { it === row } != false) return
        revision++
        mutable.value = page.copy(hidden = (page.hidden + row).takeLast(100), request = Any())
    }

    @Synchronized fun undo(page: RadioPageState) {
        if (mutable.value !== page || retired || page.hidden.isEmpty()) return
        revision++
        val restored = page.hidden.last()
        val next = if (page.ranked?.contains(restored) == true) page else page.reset()
        mutable.value = next.copy(hidden = page.hidden.dropLast(1), request = Any())
    }

    @Synchronized fun change(page: RadioPageState, mode: SongRadioMode = page.mode, advance: Boolean = false) {
        if (mutable.value !== page || retired) return
        if (advance && page.filtered && mode == page.mode) {
            continuation()
            return
        }
        revision++
        mutable.value = page.reset().copy(mode = mode,
            variation = if (mode == page.mode) Random.nextInt(Int.MAX_VALUE) else page.variation,
            earlier = if (advance) (page.earlier + page.rows.orEmpty()).takeLast(100) else emptyList())
    }

    @Synchronized fun consume(page: RadioPageState, row: RadioPick, recent: List<TrackId> = page.recent) {
        if (mutable.value === page && page.rows?.firstOrNull() === row) acceptStandby(page, row, recent)
    }

    @Synchronized fun acceptStandby(staged: RadioPageState, row: RadioPick, recent: List<TrackId> = staged.recent) {
        val page = mutable.value
        // A dismissal can lose to frame zero but reach Main before its receipt. Only visibility
        // edits retain the ranked list; a reset, refill or consumption replaces that generation.
        if (retired || page.ranked !== staged.ranked || page.sources != staged.sources ||
            staged.rows?.none { it === row } != false || page.rows?.none { it === row } != false) return
        // Don't consume an earlier candidate restored by Undo after standby was staged.
        val consumed = staged.rows.takeWhile { it !== row }.filterNot { it in page.hidden } + row
        consumed.forEach { pick -> when (pick) {
            is RadioRecommendation -> tracks.add(pick.track.id)
            is RadioPick.Stream -> recordings.add(pick.recording.mbid)
        } }
        val remaining = page.ranked.orEmpty() - consumed.toSet()
        // Publish the accepted song and the remaining ranks together. Queue may refill before
        // the controller publishes its new selection or the incoming clock advances.
        mutable.value = page.copy(ranked = remaining.takeIf { rows -> rows.any { it !in page.hidden } },
            recent = recent, request = Any())
    }

    /** Playback retries failed reads and fully dismissed previews. A real empty reply stays terminal. */
    @Synchronized fun continuation(): RadioPageState {
        val page = mutable.value
        if (!retired && (page.failed || page.filtered || !page.ranked.isNullOrEmpty() && page.rows.isNullOrEmpty()))
            mutable.value = page.copy(ranked = null, failed = false, filtered = false, request = Any())
        return mutable.value
    }

    suspend fun load(page: RadioPageState, queued: Set<TrackId>,
        calls: com.soundq.android.data.discovery.DiscoveryCalls? = null, heard: List<TrackId> = emptyList(),
        budget: RadioReadBudget = RadioReadBudget(), valid: () -> Boolean): RadioPageState? = loading.withLock {
        if (!valid() || retired) return@withLock null
        if (!current(page)) {
            // A preview and EOF can have waited on the same request, not on a new mode or cursor.
            return@withLock mutable.value.takeIf { it.request === page.request && current(it) }
        }
        if (calls != null && page.unpublished) throw NoCatalogSnapshot()
        if (page.rows != null || page.failed) return@withLock page
        val history = if (key.context == "song") heard.ifEmpty { page.recent } else emptyList()
        val excluded = page.earlier + page.hidden
        val (ids, mbids) = synchronized(this) {
            (tracks + queued + history + excluded.mapNotNull { (it as? RadioRecommendation)?.track?.id }) to
                (recordings + excluded.mapNotNull { (it as? RadioPick.Stream)?.recording?.mbid })
        }
        val next = try {
            val source = if (history.isNotEmpty()) key.copy(seeds = history.take(8)) else key
            runInterruptible(Dispatchers.IO) {
                readWindow(page, source, ids, mbids, calls, budget) { current(page) && valid() }
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
        catch (failure: Exception) {
            if (failure is SafeFailure && failure.reason == SafeFailure.Reason.Retired && !current(page)) return@withLock null
            if (calls != null) throw failure // Explicit stations distinguish unpublished and retryable failures.
            if (failure is NoCatalogSnapshot && page.sources == "catalog")
                page.copy(ranked = emptyList(), unpublished = true)
            else page.copy(failed = true)
        }
        if (valid() && current(page) && mutable.compareAndSet(page, next)) next else null
    }

    private fun readWindow(page: RadioPageState, source: RadioSourceKey, ids: Set<TrackId>, mbids: Set<String>,
        calls: com.soundq.android.data.discovery.DiscoveryCalls?, budget: RadioReadBudget, valid: () -> Boolean): RadioPageState {
        // New listening history can change the seeds between handoffs. An offset is valid only
        // against the original ranking, including its seeds and bounded exclusion lists.
        var window = page.window ?: RadioWindow(source, ids.take(if (mbids.isEmpty()) 128 else 116), mbids.take(32))
        val blocked = ids + members
        while (budget.claim()) {
            val raw = api.contextRadio(scope, window.source, window.ids, window.mbids, page.mode, page.sources,
                variation = page.variation, calls = calls, offset = window.offset, valid = valid)
            if (raw.isEmpty()) return page.copy(ranked = emptyList(), filtered = false)
            val rows = raw.outside(blocked, mbids)
            val advance = page.window != null || ids.size > window.ids.size || mbids.size > window.mbids.size || rows.size < raw.size
            if (!advance) return page.copy(ranked = rows)
            window = window.copy(offset = (window.offset + raw.size).coerceAtMost(RadioRecommendationsJson.MAX_OFFSET))
            if (rows.isNotEmpty()) return page.copy(ranked = rows, window = window)
        }
        return page.copy(ranked = emptyList(), window = window, filtered = true)
    }
}

/** Only a random handle crosses MediaSession. Never trust caller-provided playlist IDs or grants. */
internal class ContextRadios(private val api: SoundQApi) {
    // Only allocate on entry. Requests, offsets and mode changes use the accepted page.
    private fun freshVariation() = Random.nextInt(1, Int.MAX_VALUE)

    private val pages = linkedMapOf<String, ContextRadio>()
    private var playingAnchor: String? = null
    private var playingToken: String? = null

    // Only the service can pin a page. Browsing or preparing a replacement is not acceptance.
    @Synchronized fun playing(anchor: String?, token: String?) {
        playingAnchor = anchor
        playingToken = token
    }

    @Synchronized fun find(scope: AccountScope, token: String?): ContextRadio? = pages[token]?.takeIf {
        it.scope.epoch == scope.epoch && it.scope.accountId == scope.accountId
    }
    // Only an accepted repository write can replace membership, never a retained UI capture.
    @Synchronized fun accept(scope: AccountScope, id: Long, detail: PlaylistDetail?, newVisit: Boolean = false) {
        val page = pages.values.firstOrNull { it.scope.epoch == scope.epoch && it.key.playlistId == id } ?: return
        // Reopening a playing playlist must show the very same remaining radio ranks.
        if (detail == null || detail.playlist.draft.isPublic || !detail.canManage || newVisit && page.token != playingToken) {
            pages.remove(page.token)?.retire()
        } else page.membership(detail.tracks.map { it.id })
    }
    @Synchronized fun playlist(scope: AccountScope, detail: PlaylistDetail): ContextRadio? {
        if (detail.playlist.draft.isPublic || !detail.canManage) return null
        val id = detail.playlist.id.value
        return pages.values.firstOrNull { it.scope.epoch == scope.epoch && it.key.playlistId == id }
            ?: register(ContextRadio(scope, RadioSourceKey(playlistId = id, variation = freshVariation()),
                api, detail.tracks.map { it.id }))
    }
    @Synchronized fun library(scope: AccountScope, id: TrackId) = register(ContextRadio(scope,
        RadioSourceKey(library = true, seeds = listOf(id), variation = freshVariation()), api))

    private val queues = mutableMapOf<String, String>()
    @Synchronized fun queue(scope: AccountScope, anchor: String, token: String?, seeds: List<TrackId>): ContextRadio? {
        if (token != null) return find(scope, token)
        find(scope, queues[anchor])?.let { return it }
        if (seeds.isEmpty()) return null
        return register(ContextRadio(scope, RadioSourceKey(seeds = seeds.distinct().take(8), variation = freshVariation()), api)).also {
            queues[anchor] = it.token
        }
    }

    private fun register(page: ContextRadio): ContextRadio {
        if (pages.size >= 24) {
            val active = playingToken ?: queues[playingAnchor]
            val token = pages.keys.first { it != active }
            pages.remove(token)?.retire()
            queues.values.remove(token)
        }
        pages[page.token] = page
        return page
    }
}
