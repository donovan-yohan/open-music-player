package com.soundq.android.product.discovery

import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.Track
import com.soundq.android.data.discovery.AddPhase
import com.soundq.android.data.discovery.covers
import com.soundq.android.data.discovery.SongAdd
import com.soundq.android.data.imports.ImportJob
import com.soundq.android.product.ProductViewModel
import com.soundq.android.product.imports.importStatus
import com.soundq.designsystem.*

/** Songs Discover is adding, on the Imports page. A failed one keeps its own name and both ways forward. */
internal class ImportedSongs(private val model: ProductViewModel, private val host: MusicRowHost?, val songs: List<SongAdd>,
    private val addToPlaylist: (Track, () -> Boolean) -> Unit) {
    @Composable fun Row(add: SongAdd) {
        val host = host ?: return
        val song = remember(add.song) { MusicSong(add.song.recording, add.song) }
        val place = remember(host, song) { SongPlace(host.current) }
        Column {
            MusicSongRow(song, host, place)
            val kept = add.phase == AddPhase.Failed && host.actions.row(song).trackId != null
            if (kept) Text(DiscoverCopy.couldNotReplace(add.song.title), Modifier.padding(start = SoundQ.spacing.gutter, end = SoundQ.spacing.gutter, top = SoundQ.spacing.small),
                style = SoundQ.typography.caption, color = SoundQ.colors.error)
            if (add.phase == AddPhase.Failed) Row(Modifier.fillMaxWidth().padding(horizontal = SoundQ.spacing.gutter, vertical = SoundQ.spacing.small),
                horizontalArrangement = Arrangement.spacedBy(SoundQ.spacing.small)) {
                SoundQButton(DiscoverCopy.RETRY, { host.actions.retry(song, place) }, Modifier.semantics { contentDescription = DiscoverCopy.retry(add.song.title) },
                    SoundQButtonVariant.Secondary)
                SoundQButton(DiscoverCopy.CHOOSE, { host.actions.choose(song, place) },
                    Modifier.semantics { contentDescription = DiscoverCopy.chooseFor(add.song.title) }, SoundQButtonVariant.Secondary)
            }
        }
    }
    /** A song from an earlier session that needs nothing more. [select] shows its import above, like any other. */
    @Composable fun Named(job: ImportJob, select: () -> Unit) {
        val song = job.song ?: return
        val covers = remember(job) { song.covers() }
        SoundQMediaRow(song.title, joined(song.artist, song.album), false, select, null, artwork = { host?.Cover(covers) },
            supporting = importStatus(job.status), stacked = true)
    }
    @Composable fun Sheets() { host?.let { MusicSongSheets(model, it, null, null, addToPlaylist) } }
}

@Composable internal fun rememberImportedSongs(model: ProductViewModel, view: Any, root: RadarArtworkRoute, shown: Boolean, sheet: SheetSlot,
    addToPlaylist: (Track, () -> Boolean) -> Unit): ImportedSongs {
    val all by model.graph.musicAdds.state.collectAsStateWithLifecycle()
    val scope = remember(view, model.graph.session.version()) { model.graph.session.capture() } ?: return ImportedSongs(model, null, emptyList(), addToPlaylist)
    val actions = rememberMusicSongActions(model, scope, view, root, shown, sheet)
    DisposableEffect(sheet) { onDispose(sheet::rest) }
    val surface = actions.surface
    val host = remember(actions, surface) { MusicRowHost(model.graph.mediaClient, actions, surface, {}) { surface?.current() == true } }
    return ImportedSongs(model, host, model.graph.musicAdds.started(scope, all), addToPlaylist)
}
