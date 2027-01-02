package com.soundq.android.product.discovery

import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import com.soundq.android.data.catalog.ReleaseGroupMbid
import com.soundq.android.data.discovery.*
import com.soundq.designsystem.*
import okhttp3.OkHttpClient

/** What a page lends its rows. Covers and taps both stop when [current] does. */
internal class MusicRowHost(val client: OkHttpClient?, val actions: MusicSongActions, val surface: Any?, val onImports: () -> Unit,
    val current: () -> Boolean)

@Composable private fun rowCover() = if (LocalDensity.current.fontScale >= 1.3f) mediaRowStackedHeight() else SoundQ.sizes.mediaRow

@Composable internal fun MusicRowHost.Cover(covers: List<CaaArtworkRef>) = CoverArt(client, covers, rowCover(), surface = surface, valid = current)

internal fun SongRow.actions(song: MusicSong, host: MusicRowHost, place: SongPlace, enabled: Boolean) = SoundQMediaPreviewActions(preparing,
    enabled, adding, host.onImports, spoken = song.spoken) { host.actions.add(song, place) }

/** Cover, song, then artist and album, then length and version. Add and More are the only controls. */
@Composable internal fun MusicSongRow(song: MusicSong, host: MusicRowHost, place: SongPlace, modifier: Modifier = Modifier,
    hideArtist: Boolean = false, fact: String? = null) {
    val row = host.actions.row(song)
    val facts = song.facts
    val live = host.actions.surface != null
    val length = row.lengthMs?.let(::formatSongTime)
    SoundQMediaRow(facts.title, joined(facts.artist.takeUnless { hideArtist }, facts.album), row.playing,
        onActivate = { host.actions.tap(song, place) }, onMore = { host.actions.openMenu(song, place) }, modifier = modifier,
        artwork = { host.Cover(facts.covers) }, supporting = joined(fact, length, facts.version, row.note).ifEmpty { null }, enabled = live,
        supportingMaxLines = if (row.note == null) 1 else 3, stacked = true, activateLabel = DiscoverCopy.PLAY_SONG,
        preview = row.actions(song, host, place, live),
        description = spoken(facts.title, facts.artist, facts.album, fact, row.lengthMs?.let(DiscoverCopy::spokenLength), facts.version, row.note))
}

/** A release opens its page, so it has one chevron and no controls of its own. */
@Composable internal fun ReleaseRow(title: String, artist: String, type: ReleaseType?, date: String, covers: List<CaaArtworkRef>,
    host: MusicRowHost, modifier: Modifier = Modifier, onArtistPage: Boolean = false, open: () -> Unit) {
    val year = DiscoverCopy.year(date)
    // On the artist's own page every row is a release, so only a known type is worth a word.
    val word = if (onArtistPage) type?.takeUnless { it == ReleaseType.Other }?.name else DiscoverCopy.releaseWord(type)
    SoundQMediaRow(title, if (onArtistPage) joined(word, year) else artist, false, open, null, modifier,
        artwork = { host.Cover(covers) }, supporting = joined(word, year).takeIf { !onArtistPage && it.isNotEmpty() },
        stacked = true, opens = true, description = spoken(title, artist.takeUnless { onArtistPage }, word, year))
}

@Composable internal fun ArtistRow(name: String, note: String, modifier: Modifier = Modifier, open: () -> Unit) {
    SoundQMediaRow(name, DiscoverCopy.ARTIST, false, open, null, modifier, artwork = {
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { SoundQIcon(SoundQPlayerIcon.Person, null, tint = SoundQ.colors.muted) }
    }, supporting = note.takeIf(String::isNotBlank), stacked = true, opens = true, description = spoken(name, DiscoverCopy.ARTIST, note))
}

/** An older answer has no cover field, but a release's own address can still be asked. */
internal fun CatalogEntry.covers() = listOfNotNull((cover ?: ReleaseGroupMbid(mbid).takeIf { kind == DiscoveryResultType.Album && !accountCopy })
    ?.let { CaaArtworkRef.Group(it) })
internal fun releaseCovers(group: ReleaseGroupMbid, known: List<CaaArtworkRef> = emptyList()) = (known + CaaArtworkRef.Group(group)).distinct()

/** One statement and, when it can be tried again, one button. Said politely once. */
@Composable internal fun MusicNotice(text: String, retry: String? = null, onRetry: (() -> Unit)? = null, modifier: Modifier = Modifier) {
    SoundQNoticeRow(text, modifier, DiscoverCopy.RETRY.takeIf { onRetry != null }, retry, onRetry)
}
