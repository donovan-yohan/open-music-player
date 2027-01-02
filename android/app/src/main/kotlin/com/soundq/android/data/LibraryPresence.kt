package com.soundq.android.data

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** What the app has learned about tracks the server once called saved. Rows keep the answer they arrived with and look here. */
internal class LibraryChanges(val gone: Set<TrackId> = emptySet(), /** A copy that was replaced, and the one in its place now. */
    private val replaced: Map<TrackId, TrackId> = emptyMap()) {
    val none get() = replaced.isEmpty()
    fun newest(track: TrackId): TrackId = generateSequence(track) { replaced[it] }.last()
    /** The copy this account has now, if it still has one. */
    fun copy(track: TrackId): TrackId? = newest(track).takeIf { it !in gone }
}

/**
 * Tracks that left this account's Library after the server had called them saved. Discover's rows keep the answer they
 * arrived with, so this is what lets them offer Add again without asking anything.
 *
 * It only listens to answers the app already has. It never reads, so nothing it learns can start another read. Every
 * answer counts from when it was asked for, and the later one wins, whether it says saved or gone.
 */
internal class LibraryPresence(private val session: AccountSession) {
    private class Scan(val order: Any, val asked: Long, val total: Int) { val tracks = mutableSetOf<TrackId>() }
    private val mutable = MutableStateFlow(LibraryChanges())
    val changes: StateFlow<LibraryChanges> = mutable
    /** Called without this object's lock, after [changes] holds them. */
    @Volatile internal var onGone: (AccountScope, Set<TrackId>) -> Unit = { _, _ -> }
    private var owner: AccountScope? = null
    private var clock = 0L
    private val claimed = mutableMapOf<TrackId, Long>()
    private val left = mutableMapOf<TrackId, Long>()
    private val replaced = mutableMapOf<TrackId, TrackId>()
    private var scan: Scan? = null

    /** Take this before a request leaves. */
    @Synchronized fun now() = ++clock
    @Synchronized fun retire() { owner = null; claimed.clear(); left.clear(); replaced.clear(); scan = null; publish() }
    private fun enter(scope: AccountScope): Boolean {
        if (!session.previewOwnerCurrent(scope)) return false
        if (owner?.let { it.owner === scope.owner && it.epoch == scope.epoch && it.accountId == scope.accountId } != true) { retire(); owner = scope }
        return true
    }
    private fun here(track: TrackId, asked: Long) { if ((left[track] ?: return) < asked) left -= track }
    private fun publish(always: Boolean = true) { if (always || mutable.value.gone != left.keys) mutable.value = LibraryChanges(left.keys.toSet(), replaced.toMap()) }

    /** The server named these as the account's own copies. */
    @Synchronized fun saved(scope: AccountScope, asked: Long, tracks: Collection<TrackId>) {
        if (!enter(scope)) return
        tracks.forEach { claimed[it] = maxOf(asked, claimed[it] ?: 0); here(it, asked) }
        publish(always = false)
    }
    /** A newer pick took [old]'s place in the Library, playlists and likes. That is not a removal, whoever notices first. */
    @Synchronized fun replaced(scope: AccountScope, old: TrackId, new: TrackId) {
        if (!enter(scope) || old == new) return
        claimed -= old; left -= old
        // The same upload can come back later as the track that was replaced before.
        replaced -= new; replaced[old] = new
        publish()
    }
    /** The server took it out because this listener asked. */
    fun removed(scope: AccountScope, track: TrackId) = gone(scope) { left[track] = ++clock; setOf(track) }

    /**
     * Rows of the Library. [whole] means nothing was left out, so a track the server called saved before this was asked
     * for, and that is not here, has gone.
     */
    fun read(scope: AccountScope, asked: Long, tracks: Set<TrackId>, whole: Boolean) = gone(scope) { take(asked, tracks, whole) }
    /** One page of an unfiltered list. Pages that follow on from each other in one order make up a whole read. */
    fun page(scope: AccountScope, asked: Long, order: Any, offset: Int, total: Int, tracks: List<TrackId>) = gone(scope) {
        val pages = if (offset == 0) Scan(order, asked, total) else scan?.takeIf { it.order == order && it.total == total && it.tracks.size == offset }
        scan = pages?.takeIf { it.tracks.addAll(tracks) && it.tracks.size == offset + tracks.size && it.tracks.size < total }
        // A list that changed between pages proves nothing about what is missing.
        if (pages != null && pages.tracks.size == total) take(pages.asked, pages.tracks, whole = true) + take(asked, tracks.toSet(), whole = false)
        else take(asked, tracks.toSet(), whole = false)
    }
    private fun take(asked: Long, tracks: Set<TrackId>, whole: Boolean): Set<TrackId> {
        tracks.forEach { here(it, asked) }
        val missing = if (whole) claimed.filter { (track, at) -> at < asked && track !in tracks && track !in left }.keys.toSet() else emptySet()
        missing.forEach { left[it] = asked }
        return missing
    }
    private fun gone(scope: AccountScope, learn: () -> Set<TrackId>) {
        val news = synchronized(this) { if (!enter(scope)) return; learn().also { publish(always = false) } }
        if (news.isNotEmpty()) onGone(scope, news)
    }
}
