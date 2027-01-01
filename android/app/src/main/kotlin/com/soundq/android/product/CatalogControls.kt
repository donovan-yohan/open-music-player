package com.soundq.android.product

import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.MutationOutcome
import com.soundq.android.data.discovery.CatalogDecision
import com.soundq.android.playback.*
import com.soundq.android.product.discovery.CatalogAction
import com.soundq.android.product.discovery.CatalogNotice
import com.soundq.designsystem.*

internal fun CatalogNow.matches(playback: PlaybackProjection) = playback.source == PlaybackSource.DiscoveryPreview &&
    playback.selectedOccurrence == occurrence && playback.accountEpoch == scope.epoch &&
    playback.connection == PlaybackProjection.Connection.Connected

/** An in-process copy capability is never inferred from the title or sent to external media controllers. */
@Composable internal fun CatalogControls(model: ProductViewModel, item: CatalogNow, full: Boolean = false,
    visible: () -> Boolean) {
    val graph = model.graph
    val lifecycle = rememberTrackRowLifetime(item.occurrence)
    val latest by graph.catalogEdits.state.collectAsStateWithLifecycle()
    val action = latest?.action(item.scope, item.song) ?: item.song
    val change = latest?.takeIf { it.copy == item.song.copy && graph.session.previewOwnerCurrent(it.scope) &&
        it.decision.saves && (it.outcome != MutationOutcome.Confirmed ||
            (it.decision == CatalogDecision.Like && action.trackId != null)) }
    val busy = latest?.let { it.busy && graph.session.previewOwnerCurrent(it.scope) } == true
    val keep = item.song.trackId == null && item.song.canSave && item.song.copy != null && action === item.song
    val active = { lifecycle.current() && visible() && item.matches(model.playback.value) &&
        graph.catalogNow.value === item && graph.session.discoveryCurrent(item.scope) }
    val save = { graph.catalogEdits.keep(item.scope, item.song, active) }
    val leave = { if (active()) graph.catalogListening?.exit(item) }
    val next = { if (active()) graph.catalogListening?.skip(item) }
    val label = if (item.radio) "Radio" else "Catalog"
    val status = change?.message ?: when {
        action.trackId != null -> "In Library"
        item.advancing -> "Loading next…"
        item.exhausted -> "Last song"
        else -> label
    }
    val playback by model.playback.collectAsStateWithLifecycle()
    val canSkip = item.radio && !item.exhausted && !item.advancing && playback.playRequested
    if (full) {
        var open by remember(item.occurrence) { mutableStateOf(false) }
        SoundQIconButton(SoundQIcon.More, "$label actions", { if (active()) open = true }, outlined = false)
        if (open) SoundQSheet(label, { open = false }, presentation = SoundQSheetPresentation.Actions) {
            if (status != label) CatalogNotice(status)
            if (keep && item.radio) CatalogAction("Like and keep", SoundQIcon.Heart, enabled = !busy) {
                graph.catalogEdits.like(item.scope, item.song, active)
            }
            if (keep) CatalogAction("Keep", SoundQIcon.Plus, enabled = !busy, action = save)
            CatalogAction(if (item.radio) "Exit radio" else "Return to your queue", SoundQIcon.Back) { leave(); open = false }
        }
    } else {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(start = SoundQ.spacing.gutter),
            verticalAlignment = Alignment.CenterVertically) {
            Text(status, Modifier.weight(1f).semantics { liveRegion = LiveRegionMode.Polite },
                style = SoundQ.typography.caption, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (keep) TextButton(save, enabled = !busy) { Text("Keep", color = SoundQ.colors.primary) }
            if (item.radio) SoundQIconButton(SoundQIcon.Next, "Skip", { next() }, enabled = canSkip, outlined = false)
            TextButton({ leave() }) { Text("Exit", color = SoundQ.colors.text) }
        }
    }
}
