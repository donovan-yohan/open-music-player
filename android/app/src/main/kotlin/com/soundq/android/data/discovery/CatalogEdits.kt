package com.soundq.android.data.discovery

import com.soundq.android.data.*
import com.soundq.android.data.catalog.RecordingMbid
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import java.util.concurrent.atomic.AtomicBoolean

internal enum class CatalogDecision(val progress: String, val success: String, val failure: String) {
    Keep("Saving…", "In Library", "Could not save this song"),
    Like("Liking…", "Liked and saved", "Could not like this song"),
    Reject("Removing source…", "Source removed", "Could not remove this source"),
    Restore("Undoing…", "Wrong version undone", "Could not undo this change");

    val saves get() = this == Keep || this == Like
}

/** One explicit decision on an exact copy. A lost reply is reconciled by reads only. */
internal class CatalogEdit(val scope: AccountScope, val copy: CatalogCopy, val decision: CatalogDecision,
    val outcome: MutationOutcome = MutationOutcome.Pending, val observed: CatalogSources? = null,
    private val confirmed: Map<RecordingMbid, CatalogEntry> = emptyMap(),
    private val removed: Map<CatalogCopy, CatalogEntry> = emptyMap(), val operation: Any = Any()) {
    // Carry only the action readbacks, not prior sheets, links, pending work or feedback.
    fun begin(owner: AccountScope, target: CatalogCopy, next: CatalogDecision) =
        CatalogEdit(owner, target, next, confirmed = confirmed, removed = removed)

    fun finish(result: MutationOutcome, sources: CatalogSources? = null): CatalogEdit {
        val id = copy.recording
        val row = sources?.recording?.takeIf { result == MutationOutcome.Confirmed }
        val blocked = when {
            row == null -> removed
            decision == CatalogDecision.Reject -> removed + (copy to row.withoutPlayback())
            decision == CatalogDecision.Restore -> removed - copy
            else -> removed
        }
        val actions = when {
            result == MutationOutcome.Uncertain -> confirmed - id
            row == null -> confirmed
            decision.saves -> confirmed + (id to row) // Verified against Library.
            row.trackId != null -> if (confirmed[id]?.trackId == row.trackId) confirmed else confirmed - id
            decision == CatalogDecision.Restore && row.copy == null -> confirmed + (id to row.withoutPlayback())
            row.copy !in blocked && sources.sources.any { it.match == CatalogMatch.Authorized && it.copy == row.copy } ->
                confirmed + (id to row)
            else -> confirmed - id
        }
        return CatalogEdit(scope, copy, decision, result, sources, actions, blocked, operation)
    }

    private fun current(caller: AccountScope) = synchronized(scope.owner) {
        scope.owner.previewOwnerCurrent(scope) && scope.owner.previewOwnerCurrent(caller)
    }
    fun rejected(caller: AccountScope, target: CatalogCopy) = target in removed && current(caller)

    fun action(caller: AccountScope, row: CatalogEntry): CatalogEntry {
        if (row.kind != DiscoveryResultType.Song || row.trackId != null) return row
        val blocked = removed[row.copy]
        val readback = confirmed[row.recording]
        if ((blocked == null && readback == null) || !current(caller)) return row
        // Fresh rows outrank earlier positive evidence. A repeated rejected copy still cannot play.
        return readback?.takeIf { it.observedAt > row.observedAt &&
            (it.trackId != null || blocked != null || it.copy != row.copy) } ?: blocked ?: row
    }

    val busy get() = outcome == MutationOutcome.Pending
    val message get() = when (outcome) {
        MutationOutcome.Pending -> decision.progress
        MutationOutcome.Confirmed -> decision.success
        MutationOutcome.Refused -> decision.failure
        else -> "Change not confirmed. Check sources."
    }
}

internal class CatalogEdits(private val api: SoundQApi, private val io: CoroutineScope,
    private val refresh: (AccountScope) -> Unit, private val rejected: (AccountScope, CatalogCopy) -> Unit) {
    private val mutable = MutableStateFlow<CatalogEdit?>(null)
    val state: StateFlow<CatalogEdit?> = mutable
    fun retire() { mutable.value = null }
    fun retireObsolete() {
        val prior = mutable.value ?: return
        if (!api.session.previewOwnerCurrent(prior.scope)) mutable.compareAndSet(prior, null)
    }

    fun unchanged(scope: AccountScope, song: CatalogEntry) = (state.value?.action(scope, song) ?: song) === song

    fun keep(scope: AccountScope, song: CatalogEntry, current: () -> Boolean) =
        save(scope, song, CatalogDecision.Keep, current)

    fun like(scope: AccountScope, song: CatalogEntry, current: () -> Boolean) =
        save(scope, song, CatalogDecision.Like, current)

    private fun save(scope: AccountScope, song: CatalogEntry, decision: CatalogDecision, current: () -> Boolean) {
        if (song.trackId != null || !song.canSave) return
        val copy = song.copy ?: return
        claim(scope, copy, decision, { current() && unchanged(scope, song) }) { send, owns ->
            api.music.save(scope, song, null, decision == CatalogDecision.Like, send, owns)
        }
    }

    fun reject(scope: AccountScope, source: CatalogSource, current: () -> Boolean) {
        if (source.match == CatalogMatch.Owned) return
        claim(scope, source.copy, CatalogDecision.Reject, current) { send, owns ->
            api.music.reject(scope, source, send, owns); null
        }
    }

    fun restore(scope: AccountScope, hidden: HiddenSource, current: () -> Boolean) {
        claim(scope, hidden.copy, CatalogDecision.Restore, current) { send, owns ->
            api.music.restore(scope, hidden, send, owns); null
        }
    }

    private fun claim(scope: AccountScope, copy: CatalogCopy, decision: CatalogDecision, current: () -> Boolean,
        write: (dispatch: () -> Boolean, owns: () -> Boolean) -> CatalogSave?) {
        if (!current()) return
        val change = synchronized(api.session) {
            if (!api.session.discoveryCurrent(scope)) return
            val before = mutable.value
            val prior = before?.takeIf { api.session.previewOwnerCurrent(it.scope) }
            if (prior?.busy == true) return
            val pending = prior?.begin(scope, copy, decision) ?: CatalogEdit(scope, copy, decision)
            if (!mutable.compareAndSet(before, pending)) return
            pending
        }
        val entered = AtomicBoolean()
        fun owns() = mutable.value === change && api.session.discoveryCurrent(scope)
        fun retained() = mutable.value === change && api.session.previewOwnerCurrent(scope)
        fun ready() = retained() && api.session.awaitDiscoveryRead(scope) && owns()
        // The accepted tap belongs to this account, not a still-mounted sheet or playing occurrence.
        fun send() = owns() && entered.compareAndSet(false, true)
        fun settle(outcome: MutationOutcome, observed: CatalogSources? = null) = synchronized(api.session) {
            if (owns()) mutable.compareAndSet(change, change.finish(outcome, observed)) else false
        }
        io.launch {
            val reply = runCatching { write(::send, ::owns) }
            // An entered write may have lost its reply during a different read's secure
            // token save. Join that save for reconciliation; never replay the write.
            if (!isActive || !ready()) return@launch
            val refused = (reply.exceptionOrNull() as? SafeFailure)?.reason == SafeFailure.Reason.Refused
            if (!entered.get() || (refused && decision != CatalogDecision.Restore)) {
                settle(MutationOutcome.Refused); return@launch
            }
            if (decision.saves) refresh(scope)
            if (!ready()) return@launch
            val observed = runCatching { api.music.sources(scope, copy.recording, valid = ::retained) }.getOrNull()
            if (refused) { settle(MutationOutcome.Refused, observed); return@launch }
            val confirmed = when {
                observed == null -> false
                decision == CatalogDecision.Restore -> !observed.partial && observed.hidden?.none { it.copy == copy } == true
                decision == CatalogDecision.Reject -> observed.recording.copy != copy &&
                    observed.sources.none { it.copy == copy } && (observed.hidden?.any { it.copy == copy } ?: reply.isSuccess)
                else -> {
                    val saved = reply.getOrNull()
                    val track = observed.recording.trackId
                    track != null && (saved == null || saved.track == track) &&
                        runCatching { api.music.owned(scope, track, copy.recording, ::owns) }.getOrNull()?.let {
                            decision != CatalogDecision.Like || it.liked == true
                        } == true
                }
            }
            if (settle(if (confirmed) MutationOutcome.Confirmed else MutationOutcome.Uncertain, observed) &&
                decision == CatalogDecision.Reject && (reply.isSuccess || confirmed)) {
                withContext(Dispatchers.Main) { if (api.session.discoveryCurrent(scope)) rejected(scope, copy) }
            }
        }.invokeOnCompletion {
            synchronized(api.session) {
                if (mutable.value === change) {
                    val result = if (entered.get()) MutationOutcome.Uncertain else MutationOutcome.Refused
                    mutable.compareAndSet(change, if (retained()) change.finish(result) else null)
                }
            }
        }
    }
}
