package com.soundq.android.product.discovery

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.input.TextFieldValue
import com.soundq.android.data.SafeFailure
import com.soundq.android.data.discovery.*
import com.soundq.designsystem.*
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filter

/** Placeholder rows on the real grid. Only the first speaks, and only once. */
internal fun LazyListScope.musicSkeletons(count: Int, key: String, label: String? = null) {
    items(count, key = { "waiting:$key:$it" }) { index ->
        SoundQMediaRowSkeleton(if (index == 0 && label != null) Modifier.semantics {
            contentDescription = label
            liveRegion = LiveRegionMode.Polite
            progressBarRangeInfo = ProgressBarRangeInfo.Indeterminate
        } else Modifier)
    }
}

/** Asks for the next page while the last rows are still ahead of the listener. */
@Composable internal fun LoadOnApproach(scroll: LazyListState, page: Any?, enabled: Boolean, load: () -> Unit) {
    val latest by rememberUpdatedState(load)
    LaunchedEffect(scroll, page, enabled) {
        if (!enabled) return@LaunchedEffect
        snapshotFlow { scroll.layoutInfo.let { info -> info.totalItemsCount > 0 && (info.visibleItemsInfo.lastOrNull()?.index ?: 0) >= info.totalItemsCount - 6 } }
            .distinctUntilChanged().filter { it }.collect { latest() }
    }
}

internal fun LazyListState.shows(key: Any) = layoutInfo.let { info ->
    info.visibleItemsInfo.any { it.key == key && it.offset + it.size > info.viewportStartOffset && it.offset < info.viewportEndOffset }
}

/** What the search page can do for its list. Every action names a whole step; none of them touches a provider by itself. */
internal class MusicSearchActions(val open: (CatalogEntry) -> Unit, val uploads: () -> Unit, val podcasts: (() -> Unit)?,
    val retry: () -> Unit, val more: () -> Unit, val newer: () -> Unit)

private fun LazyListScope.offer(words: String, actions: MusicSearchActions, podcasts: Boolean = false) {
    item("offer-uploads") {
        SoundQListActionRow(DiscoverCopy.offer(words), actions.uploads, description = DiscoverCopy.offerSpoken(words), icon = SoundQIcon.Search, maxLines = 3)
    }
    val search = actions.podcasts
    if (podcasts && search != null) item("offer-podcasts") {
        SoundQListActionRow(DiscoverCopy.offerPodcasts(words), search, description = DiscoverCopy.offerPodcastsSpoken(words), icon = SoundQIcon.Search, maxLines = 3)
    }
}

/** Music only. Uploads are offered by name and podcasts by theirs, each in its own tab. */
internal fun LazyListScope.musicSearch(state: DiscoveryState, starting: Boolean, actions: MusicSearchActions, song: @Composable (CatalogEntry) -> Unit,
    host: MusicRowHost) {
    val words = state.draft.text
    val music = state.music
    if (state.invalidQuery) { item("too-long") { MusicNotice("Enter up to 160 characters.") }; return }
    if (starting || music == null && state.phase == DiscoveryPhase.Loading) { musicSkeletons(8, "music", DiscoverCopy.SEARCHING_MUSIC); return }
    if (music == null) {
        if (state.phase != DiscoveryPhase.Failed) return
        if (state.error == SafeFailure.Reason.Network) item("offline") { MusicNotice(DiscoverCopy.OFFLINE, DiscoverCopy.OFFLINE_RETRY, actions.retry) }
        else { item("failed") { MusicNotice(DiscoverCopy.MUSIC_FAILED, DiscoverCopy.MUSIC_RETRY, actions.retry) }; offer(words, actions) }
        return
    }
    if (music.results.isEmpty()) {
        // An incomplete answer is not evidence that nothing matches.
        if (music.partial) item("failed") { MusicNotice(DiscoverCopy.MUSIC_FAILED, DiscoverCopy.MUSIC_RETRY, actions.retry) }
        else item("none") { MusicNotice(DiscoverCopy.none(state.resultType)) }
        offer(words, actions, podcasts = !music.partial)
        return
    }
    if (music.match != MusicMatch.Strong) offer(words, actions)
    val split = music.newerFrom ?: music.results.size
    fun LazyListScope.rows(rows: List<CatalogEntry>) = itemsIndexed(rows, key = { _, row -> row.key }) { _, row ->
        when (row.kind) {
            DiscoveryResultType.Artist -> ArtistRow(row.title, row.version) { actions.open(row) }
            DiscoveryResultType.Album -> ReleaseRow(row.title, row.artist, music.type(row), row.releaseDate, row.covers(), host) { actions.open(row) }
            else -> song(row)
        }
    }
    rows(music.results.subList(0, split))
    if (state.newerAsked && state.newer == NewerMusic.Failed && music.newerFrom != null)
        item("newer") { MusicNotice(DiscoverCopy.NEWER_FAILED, DiscoverCopy.NEWER_RETRY, actions.newer) }
    rows(music.results.subList(split, music.results.size))
    if (state.searchActive) musicSkeletons(2, "more")
    else if (state.error != null) item("more-failed") { MusicNotice(DiscoverCopy.MORE_FAILED, DiscoverCopy.MORE_RETRY, actions.more) }
    newer(state, music, actions)
}

private fun LazyListScope.newer(state: DiscoveryState, music: MusicResults, actions: MusicSearchActions) {
    if (!music.liveAvailable || music.newerFrom != null) return
    val weak = music.match == MusicMatch.Weak
    when {
        weak && state.asksNewer -> musicSkeletons(2, "newer")
        state.newer == NewerMusic.Looking -> musicSkeletons(if (state.newerAsked) 1 else 2, "newer", DiscoverCopy.NEWER_LOOKING.takeIf { state.newerAsked })
        state.newer == NewerMusic.Failed -> item("newer") { MusicNotice(DiscoverCopy.NEWER_FAILED, DiscoverCopy.NEWER_RETRY, actions.newer) }
        // The listener did not ask for a weak list's check, so an empty answer needs no words.
        state.newer == NewerMusic.Nothing -> if (state.newerAsked) item("newer") { MusicNotice(DiscoverCopy.NEWER_NOTHING) }
        !weak && music.next == null && !state.searchActive && state.newer == NewerMusic.Idle -> item("newer") {
            val asOf = music.asOf?.takeIf { music.origin == MusicOrigin.Index }
            SoundQListActionRow(DiscoverCopy.NEWER, actions.newer, description = DiscoverCopy.newerSpoken(asOf), icon = SoundQIcon.Retry,
                supporting = asOf?.let(DiscoverCopy::listDate))
        }
    }
}

/** Uploads in the providers' own words. Adding one here keeps its own title. */
internal fun LazyListScope.uploadSearch(state: DiscoveryState, starting: Boolean, retry: (SourceProvider?) -> Unit,
    row: @Composable (DiscoveryResultRow.Source) -> Unit) {
    val link = state.draft.source != null
    val results = state.results
    if (state.invalidQuery) { item("too-long") { MusicNotice("Enter a query up to 512 UTF-8 bytes.") }; return }
    if (starting || results == null && state.phase == DiscoveryPhase.Loading || state.phase == DiscoveryPhase.Loading && results?.rows.isNullOrEmpty()) {
        musicSkeletons(8, "uploads", DiscoverCopy.SEARCHING_UPLOADS); return
    }
    if (state.phase == DiscoveryPhase.Failed) {
        item("failed") { when {
            state.error == SafeFailure.Reason.Network -> MusicNotice(DiscoverCopy.OFFLINE, DiscoverCopy.OFFLINE_RETRY, { retry(null) })
            link && state.error == SafeFailure.Reason.Refused -> MusicNotice(DiscoverCopy.LINK_UNSUPPORTED)
            link -> MusicNotice(DiscoverCopy.LINK_FAILED, DiscoverCopy.LINK_RETRY, { retry(null) })
            else -> MusicNotice(DiscoverCopy.NONE_SEARCHED, DiscoverCopy.RETRY_SEARCH, { retry(null) })
        } }
        return
    }
    if (results == null) return
    val rows = state.items.filterIsInstance<DiscoveryResultRow.Source>()
    itemsIndexed(rows, key = { _, item -> item.key }) { _, item -> Box { row(item) } }
    if (state.pendingProviders) { musicSkeletons(2, "uploads", DiscoverCopy.SEARCHING_UPLOADS); return }
    val failed = results.providers.filter { it.status != "ok" }
    failed.forEach { item -> SourceProvider.entries.firstOrNull { it.wire == item.provider.wire }?.let { provider ->
        item("failed-${provider.wire}") { MusicNotice(DiscoverCopy.notSearched(provider), DiscoverCopy.retrySearch(provider), { retry(provider) }) }
    } }
    if (rows.isEmpty() && failed.isEmpty()) item("none") { MusicNotice(if (link) DiscoverCopy.LINK_EMPTY else DiscoverCopy.NO_UPLOADS) }
}
