package com.soundq.android.product.artwork

import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.Dp
import com.soundq.android.AppGraph
import com.soundq.android.data.TrackId
import com.soundq.android.playback.PlaybackProjection
import java.util.concurrent.atomic.AtomicBoolean

/** Same accepted source adapter for compact and full slots. Progress is not a lease key. */
@Composable internal fun PlayerArtwork(
    graph:AppGraph,
    observed:PlaybackProjection,
    size:Dp,
    current:()->Boolean,
    modifier:Modifier=Modifier,
) {
    if(observed.source==com.soundq.android.playback.PlaybackSource.DiscoveryPreview) {
        // Songs from one album share a cover address. Each play gets its own try after a failed read.
        key(observed.selectedOccurrence) {
            // The playing item carries a car-readable name; this process reads the cover it stands for.
            val cover=remember(observed.previewArtwork) {observed.previewArtwork?.let {graph.autoArtwork.source(android.net.Uri.parse(it))?.toString() ?: it}}
            PreviewArtwork(graph.mediaClient,cover,size,current,modifier)
        }
        return
    }
    val device=observed.queue.singleOrNull {it.occurrenceId==observed.selectedOccurrence}?.ref as? com.soundq.android.playback.PlaybackRef.Device
    if(device!=null){PhoneArtwork(graph,device,size,current,modifier);return}
    val loader=graph.playerArtwork
    val scopeRevision by graph.session.scopeRevision.collectAsState()
    val source=selectedArtworkSource(observed)
    // After a restart the paused song is known before the Library is. Its cover arrives with the rows.
    val library by graph.library.state.collectAsState()
    val artwork=remember(source?.trackId,library,observed) {source?.trackId?.let {graph.track(TrackId(it))?.artwork}}
    val lease=remember(loader,scopeRevision,observed.accountEpoch,observed.connection,observed.source,
        observed.sessionIdentity,observed.sourceQueueIncarnation,observed.selectionIncarnation,
        observed.arrangement?.identity,observed.selectedOccurrence,observed.localOnly,source?.occurrenceId,source?.trackId,artwork) {
        loader.open(observed,current)
    }
    val mounted=remember(lease){AtomicBoolean(true)}
    DisposableEffect(lease){lease.start();onDispose {mounted.set(false);lease.close()}}
    ArtworkPaint(lease.state,lease::bitmap,mounted,size,modifier)
}
