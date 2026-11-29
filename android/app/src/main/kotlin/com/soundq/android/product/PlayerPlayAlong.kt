package com.soundq.android.product

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.key.*
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.soundq.android.data.playalong.*
import com.soundq.android.playback.PlaybackProjection
import com.soundq.android.product.artwork.PlayerArtwork
import com.soundq.designsystem.*

internal class PlayAlongPanel(
    val open: (() -> Unit)?,
    val close: () -> Boolean,
    val content: (@Composable () -> Unit)?,
)

@Composable internal fun rememberPlayerPlayAlong(
    model: ProductViewModel,
    playback: PlaybackProjection,
    playerCurrent: () -> Boolean,
): PlayAlongPanel {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var surface by remember(lifecycle) { mutableStateOf<Any?>(null) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> surface = Any()
                Lifecycle.Event.ON_PAUSE -> surface = null
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose { surface = null; lifecycle.removeObserver(observer) }
    }
    val foreground = surface
    val session = model.graph.session
    val accountVersion = session.version()
    val account = remember(session, accountVersion, foreground) { session.capture() }
    val laneOwner = account?.let { capturePlayAlongLaneOwner(it, playback) }
    var entry by remember(model, accountVersion) { mutableStateOf<Any?>(null) }
    val capturedEntry = entry
    val routeCurrent = {
        capturedEntry != null && entry === capturedEntry && foreground != null && surface === foreground &&
            session.version() == accountVersion && playerCurrent()
    }
    val jobs = rememberCoroutineScope()
    val visit = if (capturedEntry != null && foreground != null && laneOwner != null) remember(capturedEntry, foreground, laneOwner, account) {
        PlayAlongVisit(account, laneOwner, { model.playback.value }, model.graph.api, jobs, routeCurrent = routeCurrent)
    } else null
    DisposableEffect(visit) {
        visit?.start()
        if (visit != null) model.controller.usePlayAlongClock(visit, true)
        onDispose {
            visit?.close()
            if (visit != null) model.controller.usePlayAlongClock(visit, false)
        }
    }
    fun close(): Boolean {
        if (entry == null) return false
        if (entry === capturedEntry) { visit?.close(); entry = null }
        return true
    }
    val open: (() -> Unit)? = if (laneOwner == null || foreground == null || capturedEntry != null) null else {{
        if (entry == null && surface === foreground && playerCurrent() &&
            session.remoteCurrent(account) && laneOwner.matchesLanes(model.playback.value)) entry = Any()
    }}
    val content: (@Composable () -> Unit)? = if (capturedEntry == null) null else {{
        key(visit) {
            PlayAlongScreen(model, playback, visit, { close() }, routeCurrent)
        }
    }}
    return PlayAlongPanel(open, ::close, content)
}

@Composable private fun PlayAlongScreen(
    model: ProductViewModel,
    playback: PlaybackProjection,
    visit: PlayAlongVisit?,
    close: () -> Unit,
    routeCurrent: () -> Boolean,
) {
    val current = { visit?.current() == true }
    val state = visit?.state?.collectAsState()?.value
    Column(Modifier.fillMaxSize().testTag("play-along-screen").onPreviewKeyEvent {
        if (it.key == Key.Escape && it.type == KeyEventType.KeyUp) { close(); true } else false
    }) {
        Row(Modifier.fillMaxWidth().heightIn(min = 64.dp).padding(end = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            SoundQIconButton(SoundQIcon.Back, "Back to Now playing", close, outlined = false)
            SoundQArtworkSlot(Modifier, 42.dp, artwork = { PlayerArtwork(model.graph, playback, 42.dp, current) })
            Column(Modifier.weight(1f).padding(start = 12.dp)) {
                Text(playback.title.orEmpty(), style = SoundQ.typography.title, color = SoundQ.colors.text, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text(playback.artist, style = SoundQ.typography.caption, color = SoundQ.colors.muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        SoundQDivider()
        Column(Modifier.weight(1f).fillMaxWidth().padding(horizontal = 16.dp)) {
            Text("Play Along", Modifier.padding(top = 12.dp, bottom = 4.dp).semantics { heading() }, style = SoundQ.typography.heading, color = SoundQ.colors.text)
            FullPlayerClock(playback, { captured, mode, position, valid, done ->
                val owner = visit?.seekOwner(captured)
                if (owner == null) done(false)
                else model.controller.seekPlayAlongClock(owner, captured, mode, position, valid, done)
            }, routeCurrent = current, songContent = { time, seek ->
                val canShow = state != null && current()
                if (canShow) {
                    LyricsPane(state.lyrics, time, seek, Modifier.weight(1f), { lane -> if (current()) visit.retryLyrics(lane) })
                    SoundQDivider()
                    ChordsPane(state.chords, time, action = { lane -> if (current()) visit.chordAction(lane) })
                    if (state.sourceChanged) Status("The server audio changed. Choose the song again to reload it.")
                } else {
                    Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.CenterStart) {
                        Status(if (playback.preparing) "Waiting for the song" else "Play Along is unavailable for this audio.")
                    }
                }
            })
        }
        SoundQTransport(playback.isPlaying, playback.canPlay && routeCurrent(), playback.preparing,
            { if (routeCurrent() && model.playback.value.canPlay) model.controller.toggle() },
            { if (routeCurrent() && model.playback.value.let { it.canPlay && it.canPrevious }) model.controller.previous() },
            { if (routeCurrent() && model.playback.value.let { it.canPlay && it.canNext }) model.controller.next() },
            playback.canPrevious, playback.canNext, basicOnly = true)
    }
}

@Composable private fun LyricsPane(lyrics: LyricLane, time: Long?, seek: ((Long) -> Unit)?, modifier: Modifier, retry: (LyricLane) -> Unit) {
    Column(modifier.fillMaxWidth().testTag("play-along-lyrics")) {
        if (lyrics is LyricLane.Ready) {
            key(lyrics.revision) { TimedLyrics(lyrics.lines, time, seek) }
        } else {
            Spacer(Modifier.height(16.dp))
            Status(when (lyrics) {
                LyricLane.State.NotRequested, LyricLane.State.Loading -> "Finding timed lyrics…"
                LyricLane.State.Instrumental -> "Instrumental track"
                LyricLane.State.NotFound -> "No matching timed lyrics"
                LyricLane.State.Retryable, LyricLane.State.Invalid -> "Couldn't load timed lyrics"
                else -> "Timed lyrics unavailable"
            })
            if (lyrics == LyricLane.State.Retryable || lyrics == LyricLane.State.Invalid) {
                SoundQButton("Retry lyrics", { retry(lyrics) }, variant = SoundQButtonVariant.Quiet)
            }
        }
    }
}

@Composable private fun ColumnScope.TimedLyrics(lines: List<LyricLine>, time: Long?, seek: ((Long) -> Unit)?) {
    val list = rememberLazyListState()
    var follow by remember { mutableStateOf(true) }
    val active = time?.let { activeLyric(lines, it) } ?: -1
    val scrollObserver = remember {
        object : NestedScrollConnection {
            override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
                if (source == NestedScrollSource.UserInput && available.y != 0f) follow = false
                return Offset.Zero
            }
        }
    }
    LaunchedEffect(follow, active) {
        if (follow && active >= 0) list.scrollToItem(active, -list.layoutInfo.viewportSize.height / 3)
    }
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween) {
        Status("Timed lyrics · timing may vary")
        if (!follow) SoundQButton("Follow playback", { follow = true }, variant = SoundQButtonVariant.Quiet)
    }
    LazyColumn(Modifier.weight(1f).fillMaxWidth().nestedScroll(scrollObserver).testTag("play-along-lyric-lines"), state = list, contentPadding = PaddingValues(bottom = 12.dp)) {
        itemsIndexed(lines) { index, line ->
            val selected = active == index
            val foreground = SoundQ.colors.text
            val subdued = SoundQ.colors.muted
            val focus = SoundQ.colors.focus
            val highlights = if (!selected || line.spans.isEmpty() || time == null) null else buildAnnotatedString {
                val segmented = line.spans.joinToString("") { it.text }
                // Preserve provider whitespace and segmentation; don't synthesize timing for spaces.
                val offset = line.text.indexOf(segmented)
                if (offset < 0) append(line.text) else {
                    append(line.text.substring(0, offset))
                    line.spans.forEach { span ->
                        val activeSpan = time >= span.start && time < span.end
                        withStyle(SpanStyle(color = if (time >= span.start) focus else foreground,
                            textDecoration = if (activeSpan) TextDecoration.Underline else TextDecoration.None)) {
                            append(span.text)
                        }
                    }
                    append(line.text.substring(offset + segmented.length))
                }
            }
            Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("play-along-lyric-$index")
                .semantics { this.selected = selected; if (selected) stateDescription = "Current lyric" }
                .clickable(enabled = seek != null, role = Role.Button, onClickLabel = "Seek to lyric") { seek?.invoke(line.start) }
                .padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.width(3.dp).height(24.dp).background(if (selected) focus else androidx.compose.ui.graphics.Color.Transparent))
                Text(highlights ?: buildAnnotatedString { append(line.text) }, Modifier.padding(start = 12.dp),
                    style = SoundQ.typography.heading, color = if (selected) foreground else subdued)
            }
        }
    }
}


@Composable private fun ChordsPane(chords: ChordLane, time: Long?, action: (ChordLane) -> Unit) {
    Column(Modifier.fillMaxWidth().testTag("play-along-chords").padding(vertical = 6.dp)) {
        if (chords is ChordLane.Ready) {
            Status("Estimated chords")
            val cue = time?.let(chords::at)
            Row(Modifier.fillMaxWidth().padding(top = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Status("Now")
                    Text(cue?.now ?: "—", Modifier.testTag("play-along-chord-now").semantics { if (cue?.now == null) stateDescription = "No chord" }, color = SoundQ.colors.text, style = SoundQ.typography.mono)
                }
                Text("→", Modifier.padding(horizontal = 12.dp), color = SoundQ.colors.muted)
                Column(Modifier.weight(1f)) {
                    Status("Next")
                    Text(cue?.next ?: "—", Modifier.testTag("play-along-chord-next").semantics { if (cue?.next == null) stateDescription = "No next chord" }, color = SoundQ.colors.text, style = SoundQ.typography.mono)
                }
            }
        } else {
            Status(when (chords) {
                ChordLane.Pending -> "Preparing chords…"
                is ChordLane.Busy -> "Chord analysis is busy. Try again shortly."
                ChordLane.State.Loading -> "Checking chords…"
                ChordLane.State.Failed -> "Chord analysis didn't finish"
                ChordLane.State.ReadFailed, ChordLane.State.Invalid -> "Couldn't check chords"
                ChordLane.State.NotRequested -> "Chord estimates"
                else -> "Chords unavailable"
            })
            val label = when (chords) {
                ChordLane.State.NotRequested -> "Generate chords"
                ChordLane.State.Failed -> "Retry chord analysis"
                ChordLane.State.ReadFailed, ChordLane.State.Invalid -> "Check chords"
                else -> null
            }
            if (label != null) SoundQButton(label, { action(chords) }, variant = SoundQButtonVariant.Secondary)
        }
    }
}

@Composable private fun Status(text: String) = Text(text, style = SoundQ.typography.caption, color = SoundQ.colors.muted)

internal class SongScrubContact { var canceled = false }

/** Leave ordinary Slider drag/tap/semantics intact. Observe cancellation before its finish callback. */
internal fun Modifier.observeSongScrubContact(contact: SongScrubContact, rollback: () -> Unit): Modifier = pointerInput(contact) {
    awaitEachGesture {
        awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
        contact.canceled = false
        var completed = false
        try {
            do {
                val event = awaitPointerEvent(PointerEventPass.Initial)
                if (event.changes.any { it.isConsumed } || event.changes.count { it.pressed || it.previousPressed } > 1) {
                    contact.canceled = true
                    rollback()
                }
            } while (event.changes.any { it.pressed })
            completed = true
        } finally {
            if (!completed) { contact.canceled = true; rollback() }
        }
    }
}
