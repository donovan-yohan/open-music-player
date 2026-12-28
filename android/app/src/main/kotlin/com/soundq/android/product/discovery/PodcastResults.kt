package com.soundq.android.product.discovery

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import com.soundq.android.data.SoundQApi
import com.soundq.android.data.discovery.*
import com.soundq.android.data.podcast.*
import com.soundq.android.product.ProductViewModel
import com.soundq.android.product.artwork.decodeArtwork
import com.soundq.designsystem.SoundQArtworkSlot
import java.io.DataInputStream
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.withPermit

/** A separate result set: music shortlisting would discard matches on show, date or notes. */
internal class PodcastResults(val view: DiscoveryView, val draft: DiscoveryDraft) {
    var page by mutableStateOf<PodcastPage?>(null)
        private set
    var failed by mutableStateOf(false)
        private set
    var waiting by mutableStateOf(true)
        private set
    var revision by mutableIntStateOf(0)
        private set
    private var reader: Any? = null
    val tooLong = draft.text.trim().let { it.codePointCount(0, it.length) > 160 }

    fun request(refresh: Boolean = false) {
        if (waiting) return
        if (refresh) page = null
        failed = false
        waiting = true
        revision++
    }

    suspend fun load(visit: EntityBrowseVisit, api: SoundQApi, enabled: (Boolean) -> Unit) {
        if (!waiting || tooLong || !visit.current()) return
        val owner = Any().also { reader = it }
        val prior = page
        val offset = prior?.next ?: 0
        try {
            if (revision == 0 && draft.text.isNotBlank()) delay(if (draft.text.length == 1) 150 else CATALOG_TYPING_PAUSE_MS)
            val next = visit.read { calls, current -> api.podcasts(view.scope, draft.text, offset, calls, current) }
            if (reader !== owner || !visit.current()) return
            page = if (offset == 0 || prior == null) next else prior.append(next)
            waiting = false
            enabled(next.enabled)
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {
            if (reader === owner && visit.current()) { failed = true; waiting = false }
        } finally { if (reader === owner) reader = null }
    }
}

@Composable internal fun rememberPodcastRead(model: ProductViewModel, results: PodcastResults, root: RadarArtworkRoute,
    visible: () -> Boolean, enabled: (Boolean) -> Unit): EntityBrowseVisit? {
    val repository = model.graph.discovery
    val visit = catalogVisit(remember(results, root) { Any() }) {
        root.current() && visible() && repository.current(results.view) && repository.state.value.draft === results.draft
    }
    LaunchedEffect(results, visit, results.revision) {
        if (visit != null) results.load(visit, model.graph.api, enabled)
    }
    return visit
}

@Composable internal fun PodcastArtwork(api: SoundQApi, view: DiscoveryView, visit: EntityBrowseVisit,
    episode: PodcastEpisode, current: () -> Boolean) {
    val calls = remember(episode, visit) { DiscoveryCalls() }
    var image by remember(calls) { mutableStateOf<Bitmap?>(null) }
    DisposableEffect(calls) { onDispose { calls.cancel() } }
    LaunchedEffect(calls) {
        if (!episode.hasArtwork) return@LaunchedEffect
        val job = currentCoroutineContext().job
        val valid = { job.isActive && current() }
        try {
            val bitmap = withContext(Dispatchers.IO) {
                discoveryArtworkWorkers.withPermit {
                    api.podcastMedia(view.scope, episode, true, calls, valid) { input, length ->
                        val bytes = ByteArray(length.toInt())
                        DataInputStream(input).readFully(bytes)
                        if (input.read() == -1 && valid()) decodeArtwork(bytes, 192) else null
                    }
                }
            }
            if (valid()) image = bitmap
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { /* Artwork is optional. Keep the normal media slot. */ }
    }
    val shown = image.takeIf { current() }
    if (shown == null) SoundQArtworkSlot()
    else Image(shown.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
}
