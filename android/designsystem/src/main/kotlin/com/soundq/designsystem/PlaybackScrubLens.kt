package com.soundq.designsystem

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.util.lerp

@Composable
internal fun PlaybackScrubPreview(
    track: PlaybackScrubTrack?,
    time: String,
    zoom: PlaybackScrubZoom?,
    positionMs: Long,
    durationMs: Long,
    reversed: Boolean,
    snapped: Boolean,
    songStartsMs: List<Long>,
) {
    val colors = SoundQ.colors
    val shape = RoundedCornerShape(8.dp)
    val scale = LocalDensity.current.fontScale.coerceAtLeast(1f)
    val accent = if (snapped) colors.focus else colors.inputBorder
    Column(
        Modifier.testTag("playback-scrub-preview").width(228.dp * scale)
            .shadow(6.dp, shape).background(colors.surface, shape).border(1.dp, accent, shape)
            .padding(horizontal = 12.dp, vertical = 8.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (track != null) {
            SoundQMediaIdentityText(
                track.title, selected = true, identity = track.occurrence,
                style = SoundQ.typography.title.copy(textAlign = TextAlign.Center), color = colors.text,
                modifier = Modifier.fillMaxWidth().testTag("playback-scrub-title"),
            )
            if (track.artist.isNotBlank()) SoundQMediaIdentityText(
                track.artist, selected = true, identity = track.occurrence,
                style = SoundQ.typography.caption.copy(textAlign = TextAlign.Center), color = colors.muted,
                modifier = Modifier.fillMaxWidth().testTag("playback-scrub-artist"),
            )
        }
        if (zoom != null) PlaybackScrubLens(zoom, positionMs, durationMs, reversed, songStartsMs)
        Text(
            time, Modifier.testTag("playback-scrub-tooltip").padding(top = 4.dp),
            color = if (snapped) colors.focus else colors.text,
            style = SoundQ.typography.mono, textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun PlaybackScrubLens(
    zoom: PlaybackScrubZoom,
    positionMs: Long,
    durationMs: Long,
    reversed: Boolean,
    songStartsMs: List<Long>,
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
    Canvas(Modifier.fillMaxWidth().height(24.dp).testTag("playback-scrub-lens")) {
        // The lens shows local time. Its center is the draft even when the card is clamped at an edge.
        val progress = expansion.coerceIn(0f, 1f)
        val halfWidth = lerp(minOf(16.dp.toPx(), center.x), center.x, progress)
        val left = Offset(center.x - halfWidth, center.y)
        val right = Offset(center.x + halfWidth, center.y)
        drawLine(colors.border, left, right, 1.dp.toPx())
        val direction = if (reversed) -1f else 1f
        val reach = halfWidth / density.toDouble()
        zoom.forEachTick(positionMs, durationMs, -reach, reach) { offsetDp, major ->
            val x = center.x + (offsetDp * density * direction).toFloat()
            val half = if (major) 7.dp.toPx() else 4.dp.toPx()
            drawLine(colors.muted, Offset(x, center.y - half), Offset(x, center.y + half), 1.dp.toPx())
        }
        // Separately mark song boundaries that can fall on the same pixel at whole-queue scale.
        if (songStartsMs.size > 1) {
            val firstMs = (positionMs - (reach * zoom.msPerDp).toLong()).coerceAtLeast(0L)
            val hit = songStartsMs.binarySearch(firstMs)
            var previous = Float.NEGATIVE_INFINITY
            for (index in (if (hit < 0) -hit - 1 else hit)..songStartsMs.lastIndex) {
                val offset = (songStartsMs[index] - positionMs) / zoom.msPerDp
                if (offset > reach) break
                val distance = (offset * density).toFloat()
                if (distance - previous < 4.dp.toPx()) continue
                val x = center.x + distance * direction
                drawLine(colors.focus, Offset(x, 2.dp.toPx()), Offset(x, size.height - 2.dp.toPx()), 1.5.dp.toPx())
                previous = distance
            }
        }
        drawLine(colors.primary, Offset(center.x, 2.dp.toPx()), Offset(center.x, size.height - 2.dp.toPx()),
            2.dp.toPx(), cap = StrokeCap.Round)
    }
}
