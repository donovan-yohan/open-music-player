package com.soundq.android.product.discovery

import androidx.compose.foundation.layout.size
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.Dp
import com.soundq.android.data.discovery.CaaArtworkRead
import com.soundq.android.data.discovery.CaaArtworkRef
import com.soundq.android.product.artwork.ArtworkPaint
import com.soundq.android.product.artwork.decodeArtwork
import com.soundq.designsystem.SoundQ
import com.soundq.designsystem.SoundQArtworkSlot
import kotlinx.coroutines.flow.first
import okhttp3.OkHttpClient
import java.util.concurrent.atomic.AtomicBoolean

/** Covers for search, artist and release pages. Lists here are longer than New releases, so more is kept. */
internal object CoverArt {
    const val PAGE_SIDE = 250
    /** Fixture seam for the archive's transport. Production keeps the strict public reader. */
    @Volatile internal var reader: (OkHttpClient) -> CaaArtworkRead = { CaaArtworkRead(it) }
    val rows = RadarArtworkPool(reader = { reader(it) }, maxEntries = 64, maxBytes = 10 * 1024 * 1024)
    val pages = RadarArtworkPool(decode = { decodeArtwork(it, PAGE_SIDE) }, reader = { reader(it) }, maxEntries = 8,
        maxBytes = 8 * PAGE_SIDE * PAGE_SIDE * 4, side = PAGE_SIDE)
}

/** Draws the tile at once and the cover over it. Tries each address once, then keeps the tile. */
@Composable internal fun CoverArt(client: OkHttpClient?, covers: List<CaaArtworkRef>, size: Dp, pool: RadarArtworkPool = CoverArt.rows,
    surface: Any? = null, modifier: Modifier = Modifier, valid: () -> Boolean) {
    var index by remember(covers, surface) { mutableIntStateOf(0) }
    val ref = covers.getOrNull(index)
    if (client == null || ref == null || !valid()) {
        SoundQArtworkSlot(modifier.clearAndSetSemantics {}, size)
        return
    }
    val lease = remember(client, ref, surface, pool) {
        val accepted = pool.open(client, ref, valid)
        object : RememberObserver {
            val value = accepted
            override fun onRemembered() = Unit
            override fun onForgotten() = accepted.close()
            override fun onAbandoned() = accepted.close()
        }
    }.value
    val mounted = remember(lease) { AtomicBoolean(true) }
    DisposableEffect(lease) {
        lease.start()
        onDispose { mounted.set(false); lease.close() }
    }
    LaunchedEffect(lease) {
        lease.finished.first { it }
        if (lease.state.value == null && lease.current() && index < covers.lastIndex) index++
    }
    ArtworkPaint(lease.state, lease::bitmap, mounted, size, modifier)
}
