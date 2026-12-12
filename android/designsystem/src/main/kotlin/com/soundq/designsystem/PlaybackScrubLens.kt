package com.soundq.designsystem

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Canvas
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt

@Composable
internal fun PlaybackScrubLens(
    zoom: PlaybackScrubZoom,
    positionMs: Long,
    durationMs: Long,
    fraction: Float,
    thumbWidthPx: Int,
    reversed: Boolean,
) {
    val motion = SoundQ.motion
    val expansion = if (motion.reduced) zoom.liftFraction else {
        var entered by remember { mutableStateOf(false) }
        val animated by animateFloatAsState(
            targetValue = if (entered) zoom.liftFraction else 0f,
            animationSpec = motion.selection,
            label = "Playback scrub lens expansion",
        )
        SideEffect { entered = true }
        animated
    }
    val colors = SoundQ.colors
    Canvas(Modifier.testTag("playback-scrub-lens")) {
        val progress = expansion.coerceIn(0f, 1f)
        val maxWidth = minOf(156.dp.toPx(), size.width * 0.54f)
        val minWidth = minOf(32.dp.toPx(), maxWidth)
        val width = minWidth + (maxWidth - minWidth) * progress
        val height = minOf((12f + 14f * progress).dp.toPx(), size.height)
        val border = 1.dp.toPx()
        if (width <= 2 * border || height <= 2 * border) return@Canvas
        val playhead = playbackScrubPlayheadX(size.width.roundToInt(), thumbWidthPx, fraction, reversed).toFloat()
        val left = (playhead - width / 2).coerceIn(0f, size.width - width)
        val top = (size.height - height) / 2
        val centerY = size.height / 2
        val radius = minOf(7.dp.toPx(), height / 2)
        val opacity = 0.45f + 0.55f * progress
        drawRoundRect(colors.raised.copy(alpha = opacity), Offset(left, top), Size(width, height), CornerRadius(radius))
        drawRoundRect(
            colors.inputBorder.copy(alpha = opacity), Offset(left + border / 2, top + border / 2),
            Size(width - border, height - border), CornerRadius(radius - border / 2), style = Stroke(border),
        )

        // Shift only the lens shell at an edge. The time axis stays attached to the thumb.
        val direction = if (reversed) -1f else 1f
        val from = (left + 3.dp.toPx() - playhead) * direction / density.toDouble()
        val to = (left + width - 3.dp.toPx() - playhead) * direction / density.toDouble()
        zoom.forEachTick(positionMs, durationMs, minOf(from, to), maxOf(from, to)) { offsetDp, major ->
            val x = playhead + (offsetDp * density * direction).toFloat()
            val half = height * if (major) 0.30f else 0.16f
            drawLine(colors.muted.copy(alpha = opacity), Offset(x, centerY - half), Offset(x, centerY + half), border)
        }
        val markHalf = height * 0.34f
        drawLine(
            colors.primary, Offset(playhead, centerY - markHalf), Offset(playhead, centerY + markHalf),
            2.dp.toPx(), cap = StrokeCap.Round,
        )
    }
}
