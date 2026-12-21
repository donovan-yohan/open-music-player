package com.soundq.designsystem

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.height
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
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
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt

data class PlaybackScrubTrack(val occurrence: String?, val title: String, val artist: String)

internal class ScrubHost(val viewport: Rect, val track: PlaybackScrubTrack)
internal val LocalScrubHost = compositionLocalOf<ScrubHost?> { null }

private data class ScrubDraft(
    val positionMs: Long,
    val tooltipDigits: Int = 0,
    val contact: Offset? = null,
    val zoom: PlaybackScrubZoom? = null,
    val snapped: Boolean = false,
)

private class ScrubLease(val duration: Long?, val enabled: Boolean, val reversed: Boolean, val starts: List<Long>) {
    var retired = false
        private set
    var draft by mutableStateOf<ScrubDraft?>(null)
        private set
    private var previewSink: ((Long?) -> Unit)? = null
    var nativeGuard: (() -> Boolean)? = null

    fun preview(next: ScrubDraft, sink: (Long?) -> Unit) {
        val changed = draft?.positionMs != next.positionMs
        draft = next
        val capturedSink = previewSink ?: sink.also { previewSink = it }
        if (changed) capturedSink(next.positionMs)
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
    songStartsMs: List<Long> = emptyList(),
    previewTrack: PlaybackScrubTrack? = null,
) {
    val host = LocalScrubHost.current
    val view = LocalView.current
    val direction = LocalLayoutDirection.current
    val duration = durationMs?.takeIf { it > 0 }
    val available = enabled && duration != null && !seekPending && !seekLoading
    val lease = remember(gestureOwner, durationMs, available, direction, songStartsMs) {
        ScrubLease(duration, available, direction == LayoutDirection.Rtl, songStartsMs)
    }
    val contactGate = remember { ScrubContactGate() }
    val currentLease by rememberUpdatedState(lease)
    val currentPosition by rememberUpdatedState(positionMs)
    val currentGuard by rememberUpdatedState(canScrub)
    val currentPreview by rememberUpdatedState(onPreview)
    val currentSeek by rememberUpdatedState(onSeek)
    DisposableEffect(lease) { onDispose { lease.retire() } }

    val interactions = remember { MutableInteractionSource() }
    val cut = SoundQ.colors.sheet
    // Cache visible divider positions, not a second queue. Dense starts still remain seekable.
    val dividers = remember(songStartsMs, duration, cut, direction) {
        if (duration == null || songStartsMs.size < 2) Modifier else Modifier.drawWithCache {
            val gap = (size.width / songStartsMs.size / 4).coerceIn(1f, 2.dp.toPx())
            val marks = mutableListOf<Float>()
            var last = Float.NEGATIVE_INFINITY
            for (start in songStartsMs) {
                val along = (size.width * (start.toDouble() / duration)).toFloat()
                if (along < gap || along - last < maxOf(gap * 3, 2.dp.toPx()) || along > size.width - gap) continue
                marks += if (direction == LayoutDirection.Rtl) size.width - along else along
                last = along
            }
            onDrawWithContent {
                drawContent()
                for (x in marks) drawLine(cut, Offset(x, 0f), Offset(x, size.height), gap)
            }
        }
    }
    val colors = SliderDefaults.colors(
        inactiveTrackColor = SoundQ.colors.inputBorder,
        disabledInactiveTrackColor = SoundQ.colors.disabled,
    )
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
                    lease.preview(ScrubDraft(nativePlaybackScrubPosition(target, duration)), currentPreview)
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
                    modifier = Modifier.height(26.dp).onSizeChanged { thumbWidthPx = it.width },
                    colors = colors,
                    enabled = paintEnabled,
                )
            },
            track = { state ->
                SliderDefaults.Track(
                    sliderState = state,
                    modifier = Modifier.height(10.dp)
                        .then(if (loading) playbackSeekShimmerModifier() else Modifier)
                        .then(dividers),
                    drawStopIndicator = null,
                    colors = trackColors,
                    enabled = paintEnabled,
                )
            },
        )
        Text(clockLabel, clockModifier, color = SoundQ.colors.text, style = SoundQ.typography.mono, textAlign = TextAlign.Center)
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
                                (topInRootPx + size.height / 2.0) / density, owner.starts,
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
                                        owner.preview(
                                            ScrubDraft(motion.positionMs, motion.fractionalDigits, change.position,
                                                motion.zoom, motion.snappedStartMs != null), capturedPreview,
                                        )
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
        if (draft?.contact != null && duration != null) {
            PlaybackScrubPreview(
                track = previewTrack ?: host?.track?.takeIf { songStartsMs.isEmpty() },
                time = playbackScrubTooltip(shown, duration, draft.tooltipDigits),
                zoom = draft.zoom,
                positionMs = shown,
                durationMs = duration,
                reversed = lease.reversed,
                snapped = draft.snapped,
                songStartsMs = songStartsMs,
            )
        }
    }) { measurables, constraints ->
        val slider = measurables[0].measure(constraints)
        val label = measurables[1].measure(constraints.copy(minWidth = 0, maxWidth = slider.width, minHeight = 0))
        val touchSurface = measurables[2].measure(Constraints.fixed(slider.width, slider.height))
        // The preview paints outside the fixed clock slot and has no hit target of its own.
        val preview = measurables.getOrNull(3)?.measure(Constraints(maxWidth = slider.width))
        layout(slider.width, slider.height + label.height) {
            slider.place(0, label.height)
            touchSurface.place(0, label.height)
            val contact = draft?.contact
            if (preview == null || contact == null) {
                label.place((slider.width - label.width) / 2, 0)
            } else {
                val travel = slider.width - preview.width
                val margin = minOf(travel / 2, 4.dp.roundToPx())
                val x = (contact.x.roundToInt() - preview.width / 2).coerceIn(margin, travel - margin)
                val bounds = host?.viewport?.takeUnless { it.isEmpty }
                val top = (bounds?.top?.roundToInt() ?: 0) + 6.dp.roundToPx() - topInRootPx
                val bottom = (bounds?.bottom?.roundToInt() ?: view.height) - 6.dp.roundToPx() - topInRootPx
                val finger = contact.y.roundToInt()
                val clearance = 36.dp.roundToPx()
                val above = maxOf(top, finger - 52.dp.roundToPx() - preview.height)
                // At the very top there may be no room left above the contact.
                val below = minOf(finger + 52.dp.roundToPx(), bottom - preview.height)
                val y = if (above + preview.height > finger - clearance && below >= finger + clearance) below else above
                preview.place(x, label.height + y)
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
