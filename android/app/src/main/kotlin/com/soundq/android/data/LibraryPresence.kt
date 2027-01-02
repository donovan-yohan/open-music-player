package com.soundq.android.data

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** What the app has learned about tracks the server once called saved. Rows keep the answer they arrived with and look here. */
internal data class LibraryChanges(val gone: Set<TrackId> = emptySet(), /** A copy that was replaced, and the one in its place now. */
    private val replaced: Map<TrackId, TrackId> = emptyMap(), /** Copies that may have been replaced. The Library has not said yet. */
    private val unsure: Map<TrackId, TrackId> = emptyMap()) {
    val none get() = replaced.isEmpty() && unsure.isEmpty()
    fun newest(track: TrackId): TrackId = generateSequence(track) { replaced[it] }.last()
    /** The copy this account has now, if it still has one. */
    fun copy(track: TrackId): TrackId? = newest(track).takeIf { it !in gone }
    /** What took the place of [track], if the Library turns out to have let go of it. */
    fun unsure(track: TrackId): TrackId? = unsure[track]?.let(::newest)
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
    private class Copy(val track: TrackId, val asked: Long)
    private val mutable = MutableStateFlow(LibraryChanges())
    val changes: StateFlow<LibraryChanges> = mutable
    /** Called without this object's lock, after [changes] holds them. */
    @Volatile internal var onGone: (AccountScope, Set<TrackId>) -> Unit = { _, _ -> }
    private var owner: AccountScope? = null
    private var clock = 0L
    private val claimed = mutableMapOf<TrackId, Long>()
    private val left = mutableMapOf<TrackId, Long>()
    private val replaced = mutableMapOf<TrackId, Copy>()
    private val unsure = mutableMapOf<TrackId, Copy>()
    private val answered = mutableSetOf<Pair<TrackId, TrackId>>()
    /** When each track was last named as the account's own, and the last time the whole Library was. */
    private val seen = mutableMapOf<TrackId, Long>()
    private val absent = mutableMapOf<TrackId, Long>()
    private var library: Set<TrackId>? = null
    private var libraryAsked = 0L
    private var scan: Scan? = null

    /** Take this before a request leaves. */
    @Synchronized fun now() = ++clock
    @Synchronized fun retire() {
        owner = null; claimed.clear(); left.clear(); replaced.clear(); unsure.clear(); answered.clear(); seen.clear(); absent.clear(); library = null; libraryAsked = 0; scan = null
        publish()
    }
    private fun enter(scope: AccountScope): Boolean {
        if (!session.previewOwnerCurrent(scope)) return false
        if (owner?.let { it.owner === scope.owner && it.epoch == scope.epoch && it.accountId == scope.accountId } != true) { retire(); owner = scope }
        return true
    }
    private fun here(track: TrackId, asked: Long) {
        seen[track] = maxOf(asked, seen[track] ?: 0)
        if ((left[track] ?: asked) < asked) left -= track
        if ((replaced[track]?.asked ?: asked) < asked) replaced -= track
    }
    private fun publish() { mutable.value = LibraryChanges(left.keys.toSet(), replaced.mapValues { it.value.track }, unsure.mapValues { it.value.track }) }

    /** The server named these as the account's own copies. */
    @Synchronized fun saved(scope: AccountScope, asked: Long, tracks: Collection<TrackId>) {
        if (!enter(scope)) return
        tracks.forEach { claimed[it] = maxOf(asked, claimed[it] ?: 0); here(it, asked) }
        settle(); publish()
    }
    /** A newer pick took [old]'s place in the Library, playlists and likes. That is not a removal, whoever notices first. */
    @Synchronized fun replaced(scope: AccountScope, old: TrackId, new: TrackId) {
        if (!enter(scope) || old == new) return
        replace(old, new, ++clock); publish()
    }
    private fun replace(old: TrackId, new: TrackId, asked: Long) {
        claimed -= old; left -= old; unsure -= old
        // The same upload can come back later as the track that was replaced before.
        replaced -= new; replaced[old] = Copy(new, asked)
    }
    /**
     * Finished downloads of one song, and the last one to finish. A newer pick took the place of the earlier copy, perhaps
     * while this app was closed, unless the account has put that copy back. So this waits for the Library to say that it
     * is gone.
     */
    @Synchronized fun earlier(scope: AccountScope, asked: Long, copies: Map<TrackId, TrackId>) {
        if (!enter(scope)) return
        copies.forEach { (old, new) -> if (old !in replaced && old to new !in answered) unsure[old] = Copy(new, asked) }
        settle(); publish()
    }
    /** When the Library last answered without [track], or 0. */
    private fun missed(track: TrackId) = maxOf(absent[track] ?: 0, if (library?.contains(track) == false) libraryAsked else 0)
    private fun settle() {
        for ((old, copy) in unsure.toMap()) {
            val named = seen[old] ?: 0; val gone = missed(old)
            val new = copy.track; val there = seen[new] ?: 0
            when {
                named > copy.asked -> Unit
                gone <= named -> continue
                there > missed(new) -> { replace(old, new, gone); claimed[new] = maxOf(there, claimed[new] ?: 0) }
                // Neither is there. An older answer may only have been too early for the new one.
                missed(new) < copy.asked -> continue
            }
            unsure -= old; answered += old to new
        }
    }
    /** The answer about one track, asked for by its ID. */
    fun track(scope: AccountScope, asked: Long, track: TrackId, there: Boolean) = gone(scope) {
        if (there) here(track, asked) else absent[track] = maxOf(asked, absent[track] ?: 0)
        settle()
        // One that may have been replaced is not called gone before that is known.
        absent.filter { (it, at) -> it in claimed && (seen[it] ?: 0) < at && it !in left && it !in unsure }.onEach { (it, at) -> left[it] = at }.keys.toSet()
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
        if (whole && asked > libraryAsked) { library = tracks.toSet(); libraryAsked = asked }
        settle()
        val missing = if (whole) claimed.filter { (track, at) -> at < asked && track !in tracks && track !in left && track !in unsure }.keys.toSet() else emptySet()
        missing.forEach { left[it] = asked }
        return missing
    }
    private fun gone(scope: AccountScope, learn: () -> Set<TrackId>) {
        val news = synchronized(this) { if (!enter(scope)) return; learn().also { publish() } }
        if (news.isNotEmpty()) onGone(scope, news)
    }
}
