package com.soundq.designsystem

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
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
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.input.pointer.PointerEvent
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerId
import androidx.compose.ui.input.pointer.changedToUpIgnoreConsumed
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

// Callback suppression covers the whole contact, independently of drag ownership.
private class ScrubContactGate(var blocksMaterial: Boolean = false)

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
    seekPending: Boolean = false,
    seekLoading: Boolean = false,
) {
    val direction = LocalLayoutDirection.current
    val duration = durationMs?.takeIf { it > 0 }
    val available = enabled && duration != null && !seekPending && !seekLoading
    val lease = remember(gestureOwner, durationMs, available, direction) {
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
    val loading = seekLoading && duration != null
    val paintEnabled = !loading && (available || (seekPending && duration != null))
    val trackColors = if (loading) {
        val gray = lerp(SoundQ.colors.surface, colors.disabledThumbColor, 0.72f)
        colors.copy(disabledActiveTrackColor = gray, disabledInactiveTrackColor = gray)
    } else colors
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
                if (contactGate.blocksMaterial || !mayDeliver(lease, guard)) return@Slider
                if (target.isFinite() && duration != null) {
                    lease.nativeGuard = guard
                    lease.preview(nativePlaybackScrubPosition(target, duration), null, currentPreview)
                }
            },
            modifier = modifier,
            enabled = available,
            onValueChangeFinished = {
                val guard = lease.nativeGuard
                val target = lease.draft?.positionMs
                if (!contactGate.blocksMaterial && guard != null) {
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
                    enabled = paintEnabled,
                )
            },
            track = { state ->
                SliderDefaults.Track(
                    sliderState = state,
                    modifier = if (loading) playbackSeekShimmerModifier() else Modifier,
                    colors = trackColors,
                    enabled = paintEnabled,
                )
            },
        )
        Text(clockLabel, clockModifier, style = SoundQ.typography.mono, textAlign = TextAlign.Center)
        // Material's tap detector consumes DOWN even with callbacks gated. A rail-sized sibling
        // owns pointer hit testing instead, leaving Material's focus and semantics on the Slider.
        Box(Modifier.onGloballyPositioned { topInRootPx = it.positionInRoot().y.roundToInt() }
            .pointerInput(Unit) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                    val owner = currentLease
                    val capturedGuard = currentGuard
                    val capturedPreview = currentPreview
                    var refused = currentEvent.refusesScrub(down.id)
                    contactGate.blocksMaterial = true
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
                        refused = awaitPointerEvent(PointerEventPass.Final).refusesScrub(down.id) || refused
                        while (true) {
                            val event = awaitPointerEvent(PointerEventPass.Initial)
                            val change = event.changes.firstOrNull { it.id == down.id }
                            // Android CANCEL can arrive as an already-consumed synthetic UP.
                            if (!refused && motion != null && change != null &&
                                !event.refusesScrub(down.id) && mayDeliver(owner, capturedGuard)
                            ) {
                                if (change.pressed) {
                                    motion.moveTo(change.position.x / density.toDouble(), change.position.y / density.toDouble())
                                    if (motion.ownsDrag) {
                                        event.changes.forEach { it.consume() }
                                        owner.preview(motion.positionMs, motion.fractionalDigits, capturedPreview, motion.zoom)
                                    }
                                } else if (change.changedToUpIgnoreConsumed()) {
                                    // Never integrate UP coordinates. A tap uses DOWN; a drag uses the held target.
                                    val target = motion.releasePositionMs
                                    if (motion.ownsDrag || target != null) change.consume()
                                    if (target != null && mayDeliver(owner, capturedGuard)) currentSeek(target)
                                }
                            } else {
                                refused = true
                                owner.clearPreview()
                                if (motion?.ownsDrag == true) event.changes.forEach { it.consume() }
                            }
                            val final = awaitPointerEvent(PointerEventPass.Final)
                            if (final.changes.none { it.pressed }) break
                            if (motion?.ownsDrag != true && final.refusesScrub(down.id)) refused = true
                        }
                    } finally {
                        contactGate.blocksMaterial = false
                        owner.clearPreview()
                    }
                }
            })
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
        val railConstraints = Constraints.fixed(slider.width, slider.height)
        val touchSurface = measurables[2].measure(railConstraints)
        val tooltip = if (tooltipDigits != null && duration != null) measurables[3].measure(labelConstraints) else null
        val lens = if (zoom != null && duration != null) {
            measurables.last().measure(railConstraints)
        } else null
        layout(slider.width, slider.height + label.height) {
            slider.place(0, 0)
            lens?.place(0, 0)
            touchSurface.place(0, 0)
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

@Composable
private fun playbackSeekShimmerModifier(): Modifier {
    val taggedTrack = Modifier.testTag("playback-seek-shimmer")
    if (SoundQ.motion.reduced) return taggedTrack

    val phase by rememberInfiniteTransition(label = "Playback seek shimmer").animateFloat(
        initialValue = 0f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(tween(durationMillis = 1400, easing = LinearEasing)),
        label = "Sweep phase",
    )
    val highlight = SoundQ.colors.muted.copy(alpha = 0.26f)
    val gradient = remember(highlight) {
        val edge = highlight.copy(alpha = 0f)
        listOf(edge, highlight, edge)
    }
    // Isolate the native track so its painted corners and thumb gap mask the sweep.
    return taggedTrack.graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }
        .drawWithContent {
            drawContent()
            val bandWidth = minOf(size.width * 0.36f, 120.dp.toPx())
            if (bandWidth > 0f) {
                val travel = if (layoutDirection == LayoutDirection.Rtl) 1f - phase else phase
                val left = (size.width + bandWidth) * travel - bandWidth
                drawRect(
                    brush = Brush.horizontalGradient(gradient, startX = left, endX = left + bandWidth),
                    topLeft = Offset(left, 0f),
                    size = Size(bandWidth, size.height),
                    blendMode = BlendMode.SrcAtop,
                )
            }
        }
}

private fun PointerEvent.refusesScrub(primary: PointerId): Boolean =
    changes.any { it.isConsumed || (it.id != primary && (it.pressed || it.previousPressed)) } ||
        // Contacts hit-tested to a sibling can be absent from this node's Compose changes.
        (motionEvent?.pointerCount ?: 0) > 1
