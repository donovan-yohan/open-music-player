package com.soundq.android.playback

import com.soundq.android.data.AccountScope
import kotlinx.serialization.Serializable

internal const val PLAY_ALONG_SOURCE = "soundq.selected.play-along.v1"
private val playAlongSourceRevision = Regex("[a-f0-9]{64}")

/** Opaque backend source token paired with the one native assignment that admitted its bytes. */
@Serializable @ConsistentCopyVisibility data class SelectedPlayAlongSource internal constructor(
    val occurrence: String,
    val trackId: Long,
    internal val accountEpoch: Long,
    internal val assignment: Long,
    internal val boundary: Long,
    val revision: String,
) {
    init { require(occurrence.length in 1..200 && trackId > 0 && accountEpoch >= 0 && assignment > 0 && boundary >= 0 && revision.matches(playAlongSourceRevision)) }
}

/** Rendered scope retained by the action and both request/publication paths. No clock values. */
@ConsistentCopyVisibility internal data class PlayAlongOwner private constructor(
    val source: SelectedPlayAlongSource,
    private val service: String,
    private val session: String,
    private val queue: String,
    private val selection: Long,
    private val ref: PlaybackRef.Server,
) {
    fun matches(p: PlaybackProjection): Boolean = p.connection == PlaybackProjection.Connection.Connected &&
        p.source == PlaybackSource.Queue && !p.localOnly && p.accountEpoch == source.accountEpoch && p.arrangementService == service &&
        p.sessionIdentity == session && p.sourceQueueIncarnation == queue && p.selectionIncarnation == selection &&
        p.selectedOccurrence == source.occurrence && p.playAlongSource == source &&
        p.queue.singleOrNull { it.occurrenceId == source.occurrence }?.let { it.trackId == source.trackId && it.ref == ref } == true

    companion object {
        fun capture(scope: AccountScope, p: PlaybackProjection): PlayAlongOwner? {
            val source = p.playAlongSource ?: return null
            if (!scope.owner.remoteCurrent(scope) || source.accountEpoch != scope.epoch || p.arrangementService.isEmpty() ||
                p.sourceQueueIncarnation.isEmpty() || p.sessionIdentity in setOf("", "redacted")) return null
            val ref = PlaybackRef.Server(scope.owner.endpoint.identity, scope.accountId, source.trackId)
            return PlayAlongOwner(source, p.arrangementService, p.sessionIdentity, p.sourceQueueIncarnation,
                p.selectionIncarnation, ref).takeIf { it.matches(p) }
        }
    }
}
