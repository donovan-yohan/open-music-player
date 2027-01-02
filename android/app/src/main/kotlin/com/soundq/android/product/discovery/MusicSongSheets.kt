package com.soundq.android.product.discovery

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.soundq.android.data.Track
import com.soundq.android.data.catalog.ReleaseGroupMbid
import com.soundq.android.data.discovery.DiscoverArtistCredit
import com.soundq.android.data.discovery.SongFacts
import com.soundq.android.product.ProductViewModel
import com.soundq.designsystem.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** The song a sheet is about. It stays in place and keeps its own name whatever upload is chosen. */
@Composable internal fun PinnedSong(song: SongFacts, host: MusicRowHost, modifier: Modifier = Modifier, length: Boolean = false,
    trailing: @Composable () -> Unit = { Spacer(Modifier.width(48.dp)) }) {
    val large = LocalDensity.current.fontScale >= 1.3f
    val album = DiscoverCopy.track(song.album, song.disc, song.track)
    val time = song.lengthMs?.takeIf { length }?.let(::formatSongTime)
    val named = spoken(song.title, song.artist, song.album, song.track.takeIf(String::isNotEmpty)?.let {
        if (song.disc != null) "disc ${song.disc}, track $it" else "track $it"
    }, song.lengthMs?.let(DiscoverCopy::spokenLength))
    Row(modifier.fillMaxWidth().height(IntrinsicSize.Min).background(SoundQ.colors.surface).mediaRowBottomRule(), verticalAlignment = Alignment.CenterVertically) {
        Row(Modifier.weight(1f).semantics(mergeDescendants = true) { contentDescription = named }, verticalAlignment = Alignment.CenterVertically) {
            host.Cover(song.covers)
            Column(Modifier.weight(1f).padding(horizontal = 8.dp)) {
                @Composable fun line(text: String, title: Boolean = false) = Text(text, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    style = if (title) SoundQ.typography.title else SoundQ.typography.caption, color = if (title) SoundQ.colors.text else SoundQ.colors.muted)
                line(song.title, title = true)
                if (song.artist.isNotEmpty()) line(song.artist)
                val last = if (large) joined(album, time) else album
                if (last.isNotEmpty()) line(last)
            }
            if (time != null && !large) Text(time, Modifier.padding(end = 8.dp), style = SoundQ.typography.mono, color = SoundQ.colors.text)
        }
        trailing()
    }
}

/** More, and Choose source when it opens. One pair for a page, over whichever song asked. */
@Composable internal fun MusicSongSheets(model: ProductViewModel, host: MusicRowHost, openAlbum: ((ReleaseGroupMbid, SongFacts) -> Unit)?,
    openArtist: ((DiscoverArtistCredit) -> Unit)?, addToPlaylist: (Track, () -> Boolean) -> Unit) {
    val actions = host.actions
    val request = actions.choosing
    if (request != null) key(request) { ChooseSource(model, host, request) }
    val (song, place) = actions.menu ?: return
    val work = rememberCoroutineScope()
    val track = actions.row(song).trackId
    val inLibrary = { model.graph.session.discoveryCurrent(actions.scope) && place.current() }
    fun owned(use: (Track) -> Unit) {
        val id = track ?: return
        actions.closeMenu()
        work.launch {
            val found = withContext(Dispatchers.IO) { runCatching { model.graph.api.music.accountCopy(actions.scope, id, inLibrary) }.getOrNull() }
            if (found != null && inLibrary()) { model.graph.rememberCatalogTrack(actions.scope, found); use(found) }
        }
    }
    SoundQSheet(DiscoverCopy.moreFor(song.facts.title), actions::closeMenu, presentation = SoundQSheetPresentation.Actions, header = { close ->
        PinnedSong(song.facts, host) { SoundQIconButton(SoundQIcon.Close, DiscoverCopy.CLOSE, close, outlined = false, container = SoundQ.colors.surface) }
    }) {
        if (track != null) {
            MenuRow(DiscoverCopy.MENU_NEXT, SoundQIcon.AddQueue) { owned { model.controller.enqueue(it, next = true) } }
            MenuRow(DiscoverCopy.MENU_PLAYLIST, SoundQIcon.List) { owned { addToPlaylist(it, inLibrary) } }
        } else {
            MenuRow(DiscoverCopy.MENU_ADD, SoundQIcon.Plus) { actions.closeMenu(); actions.add(song, place) }
            MenuRow(DiscoverCopy.MENU_CHOOSE, SoundQIcon.Search) { actions.closeMenu(); actions.choose(song, place) }
        }
        val album = song.album
        if (openAlbum != null && album != null) MenuRow(DiscoverCopy.MENU_ALBUM, SoundQIcon.Note) { actions.closeMenu(); openAlbum(album, song.facts) }
        if (openArtist != null) song.artists.firstOrNull()?.let { artist ->
            MenuRow(DiscoverCopy.MENU_ARTIST, null) { actions.closeMenu(); openArtist(artist) }
        }
        Spacer(Modifier.navigationBarsPadding())
    }
}

/** Icons share the cover's column, and labels share its title line. No icon means a person. */
@Composable private fun MenuRow(label: String, icon: SoundQIcon?, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).mediaRowBottomRule().clickable(role = Role.Button, onClick = onClick),
        verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.width(SoundQ.sizes.mediaRow), contentAlignment = Alignment.Center) {
            if (icon != null) SoundQIcon(icon, null) else SoundQIcon(SoundQPlayerIcon.Person, null)
        }
        Text(label, Modifier.weight(1f).padding(horizontal = 8.dp, vertical = 12.dp), style = SoundQ.typography.body, color = SoundQ.colors.text)
    }
}
