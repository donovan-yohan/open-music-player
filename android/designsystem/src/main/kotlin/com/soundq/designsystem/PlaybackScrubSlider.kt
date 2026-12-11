package com.soundq.designsystem

import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerEvent
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerId
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt

private data class ScrubDraft(val positionMs: Long, val tooltipDigits: Int?, val zoom: PlaybackScrubZoom?)

private class ScrubLease(val duration: Long?, val enabled: Boolean, val reversed: Boolean) {
    var retired = false
        private set
    var draft by mutableStateOf<ScrubDraft?>(null)
        private set
    private var previewSink: ((Long?) -> Unit)? = null
    var nativeGuard: (() -> Boolean)? = null

    fun preview(position: Long, tooltipDigits: Int?, sink: (Long?) -> Unit, zoom: PlaybackScrubZoom? = null) {
        val changed = draft?.positionMs != position
        draft = ScrubDraft(position, tooltipDigits, zoom)
        val capturedSink = previewSink ?: sink.also { previewSink = it }
        if (changed) capturedSink(position)
    }

    fun clearPreview() {
        val capturedSink = previewSink
        previewSink = null
        draft = null
        nativeGuard = null
        capturedSink?.invoke(null)
    }

    fun retire() {
        retired = true
        clearPreview()
    }
}

// This survives lease changes to keep draining an old physical contact through its final up.
private class ScrubContactGate(var capturing: Boolean = false)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SoundQScrubSlider(
    positionMs: Long?,
    durationMs: Long?,
    enabled: Boolean,
    gestureOwner: Any?,
    onPreview: (Long?) -> Unit,
    onSeek: (Long) -> Unit,
    clockLabel: String,
    modifier: Modifier = Modifier,
    clockModifier: Modifier = Modifier,
    canScrub: () -> Boolean = { true },
) {
    val direction = LocalLayoutDirection.current
    val duration = durationMs?.takeIf { it > 0 }
    val available = enabled && duration != null
    val lease = remember(gestureOwner, durationMs, enabled, direction) {
        ScrubLease(duration, available, direction == LayoutDirection.Rtl)
    }
    val contactGate = remember { ScrubContactGate() }
    val currentLease by rememberUpdatedState(lease)
    val currentPosition by rememberUpdatedState(positionMs)
    val currentGuard by rememberUpdatedState(canScrub)
    val currentPreview by rememberUpdatedState(onPreview)
    val currentSeek by rememberUpdatedState(onSeek)
    DisposableEffect(lease) { onDispose { lease.retire() } }

    val interactions = remember { MutableInteractionSource() }
    val colors = SliderDefaults.colors()
    var thumbWidthPx by remember { mutableIntStateOf(0) }
    var topInRootPx by remember { mutableIntStateOf(0) }
    val draft = lease.draft
    val shown = draft?.positionMs ?: positionMs ?: 0L
    val fraction = duration?.let { (shown.coerceIn(0, it).toDouble() / it).toFloat() } ?: 0f
    val tooltipDigits = draft?.tooltipDigits
    val zoom = draft?.zoom

    fun mayDeliver(owner: ScrubLease, capturedGuard: () -> Boolean): Boolean =
        owner === currentLease && !owner.retired && owner.enabled && capturedGuard() && currentGuard()

    Layout(content = {
        Slider(
            value = fraction,
            onValueChange = { target ->
                val guard = lease.nativeGuard ?: currentGuard
                if (contactGate.capturing || !mayDeliver(lease, guard)) return@Slider
                if (target.isFinite() && duration != null) {
                    lease.nativeGuard = guard
                    lease.preview(nativePlaybackScrubPosition(target, duration), null, currentPreview)
                }
            },
            modifier = modifier.onGloballyPositioned { topInRootPx = it.positionInRoot().y.roundToInt() }
                .pointerInput(Unit) {
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                        val owner = currentLease
                        if (!owner.enabled) return@awaitEachGesture
                        if (down.isConsumed) {
                            // Material's draggable can track a consumed down. Do not claim it or
                            // let its callbacks turn the ancestor's contact into a keyboard seek.
                            contactGate.capturing = true
                            try {
                                owner.clearPreview()
                                while (currentEvent.changes.any { it.pressed }) awaitPointerEvent(PointerEventPass.Final)
                            } finally {
                                contactGate.capturing = false
                            }
                            return@awaitEachGesture
                        }
                        val capturedGuard = currentGuard
                        val capturedPreview = currentPreview
                        var refused = currentEvent.refusesScrub(down.id)
                        contactGate.capturing = true
                        currentEvent.changes.forEach { it.consume() }
                        try {
                            owner.clearPreview()
                            val railWidth = size.width / density.toDouble()
                            val thumbWidth = thumbWidthPx / density.toDouble()
                            val total = owner.duration
                            val motion = if (!refused && total != null && thumbWidth > 0 &&
                                railWidth > thumbWidth && mayDeliver(owner, capturedGuard)
                            ) {
                                val rail = PlaybackScrubRail(railWidth, thumbWidth, owner.reversed, total)
                                PlaybackScrubMotion(
                                    rail, down.position.x / density.toDouble(), down.position.y / density.toDouble(),
                                    (currentPosition ?: 0L).coerceIn(0L, total), viewConfiguration.touchSlop / density.toDouble(),
                                    (topInRootPx + size.height / 2.0) / density,
                                )
                            } else null
                            while (true) {
                                val event = awaitPointerEvent(PointerEventPass.Initial)
                                val change = event.changes.firstOrNull { it.id == down.id }
                                // Android CANCEL can arrive as an already-consumed synthetic UP.
                                refused = refused || event.refusesScrub(down.id)
                                event.changes.forEach { it.consume() }
                                if (motion != null && !refused && change != null && mayDeliver(owner, capturedGuard)) {
                                    if (change.pressed) {
                                        motion.moveTo(change.position.x / density.toDouble(), change.position.y / density.toDouble())
                                        if (motion.showsPreview) {
                                            owner.preview(motion.positionMs, motion.fractionalDigits, capturedPreview, motion.zoom)
                                        }
                                    } else {
                                        // Release commits the held target, not the coordinates of a rolling fingertip.
                                        val target = motion.releasePositionMs
                                        if (target != null && mayDeliver(owner, capturedGuard)) currentSeek(target)
                                    }
                                } else {
                                    refused = true
                                    owner.clearPreview()
                                }
                                if (event.changes.none { it.pressed }) break
                            }
                        } finally {
                            contactGate.capturing = false
                            owner.clearPreview()
                        }
                    }
                },
            enabled = available,
            onValueChangeFinished = {
                val guard = lease.nativeGuard
                val target = lease.draft?.positionMs
                if (!contactGate.capturing && guard != null) {
                    try {
                        if (target != null && mayDeliver(lease, guard)) currentSeek(target)
                    } finally {
                        lease.clearPreview()
                    }
                }
            },
            colors = colors,
            interactionSource = interactions,
            thumb = {
                SliderDefaults.Thumb(
                    interactionSource = interactions,
                    modifier = Modifier.onSizeChanged { thumbWidthPx = it.width },
                    colors = colors,
                    enabled = available,
                )
            },
        )
        Text(clockLabel, clockModifier, style = SoundQ.typography.mono, textAlign = TextAlign.Center)
        if (tooltipDigits != null && duration != null) {
            Text(
                playbackScrubTooltip(shown, duration, tooltipDigits),
                Modifier.testTag("playback-scrub-tooltip")
                    .background(SoundQ.colors.raised, RoundedCornerShape(6.dp))
                    .padding(horizontal = 8.dp),
                color = SoundQ.colors.text,
                style = SoundQ.typography.mono,
                textAlign = TextAlign.Center,
            )
        }
        if (zoom != null && duration != null) {
            PlaybackScrubLens(zoom, shown, duration, fraction, thumbWidthPx, lease.reversed)
        }
    }) { measurables, constraints ->
        val slider = measurables[0].measure(constraints)
        val labelConstraints = constraints.copy(minWidth = 0, maxWidth = slider.width, minHeight = 0)
        val label = measurables[1].measure(labelConstraints)
        val tooltip = if (tooltipDigits != null && duration != null) measurables[2].measure(labelConstraints) else null
        val lens = if (zoom != null && duration != null) {
            measurables.last().measure(Constraints.fixed(slider.width, slider.height))
        } else null
        layout(slider.width, slider.height + label.height) {
            slider.place(0, 0)
            lens?.place(0, 0)
            if (tooltip == null) {
                label.place((slider.width - label.width) / 2, slider.height)
            } else {
                val x = playbackScrubPlayheadX(slider.width, thumbWidthPx, fraction, lease.reversed)
                // Reuse the passive time lane so the bubble cannot cover the mode controls.
                val y = slider.height + (label.height - tooltip.height) / 2
                tooltip.place(
                    (x - tooltip.width / 2).coerceIn(0, slider.width - tooltip.width),
                    y,
                )
            }
        }
    }
}

private fun PointerEvent.refusesScrub(primary: PointerId): Boolean =
    changes.any { it.isConsumed || (it.id != primary && (it.pressed || it.previousPressed)) } ||
        // Contacts hit-tested to a sibling can be absent from this node's Compose changes.
        (motionEvent?.pointerCount ?: 0) > 1
