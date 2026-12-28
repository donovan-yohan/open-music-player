package com.soundq.android.product.discovery

import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.podcast.*
import com.soundq.android.product.ProductViewModel
import com.soundq.android.product.localAudioAccessChanged
import com.soundq.android.product.offline.readableStorageSize
import com.soundq.android.product.preferences.rememberFileAccess
import com.soundq.designsystem.*
import java.time.format.DateTimeFormatter
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean

private val episodeDate = DateTimeFormatter.ofPattern("d MMM uuuu", Locale.ENGLISH)

private enum class EpisodeAction(val label: String) {
    Notes("Episode notes"), Options("Download options"), Checking("Updating library…"), Refresh("Update library"),
    Resume("Resume"), Play("Play"), Retry("Retry"), Replace("Save again"), Save("Save to phone"),
}

@Composable internal fun rememberEpisodeFileAccess(model: ProductViewModel): () -> Unit {
    val phone = model.graph.phoneAudio
    return rememberFileAccess(model.graph) {
        if (localAudioAccessChanged(phone.state.value, phone.platform.storageAllowed())) phone.refresh()
    }
}

internal fun LazyListScope.episodeSection(model: ProductViewModel, results: PodcastResults, visit: EntityBrowseVisit,
    expanded: Boolean, allowAccess: () -> Unit, open: () -> Unit) {
    val page = results.page
    val rows = page?.episodes.orEmpty()
    val latest = results.draft.text.isBlank()
    if (!expanded && !latest && rows.isEmpty() && !results.failed && page?.partial != true) return
    val showAll = { if (visit.current()) open() }
    if (!expanded || page?.period != null) item(key = "podcast-heading") {
        SoundQSectionHeading("Podcasts", detail = page?.period, onClick = showAll.takeUnless { expanded })
    }
    if (results.tooLong) {
        item { CatalogNotice("Enter up to 160 characters.") }
        return
    }
    if (results.failed || page?.partial == true) item {
        val partial = !results.failed && rows.isNotEmpty()
        Box(Modifier.padding(horizontal = SoundQ.spacing.gutter)) {
            SoundQFeedback(if (partial) "Some shows couldn’t load" else "Couldn’t load podcasts",
                if (partial) FeedbackKind.Notice else FeedbackKind.Error, action = "Try again",
                onAction = { if (visit.current()) results.request(refresh = !results.failed) })
        }
    } else if (rows.isEmpty()) {
        if (results.waiting) items(3) { SoundQMediaRowSkeleton() }
        else item { CatalogNotice(if (latest) "No episodes yet" else "No episodes found") }
    }
    val limit = if (latest || page?.showMatch == true || page?.period != null) 5 else 3
    items(if (expanded) rows else rows.take(limit), key = { "episode:${it.id}" }) { episode ->
        EpisodeRow(model, results, visit, episode, allowAccess)
    }
    if (!expanded && (rows.size > limit || page?.next != null)) item {
        SoundQListActionRow("View all", showAll, description = "View all podcasts")
    } else if (expanded && page?.next != null && !results.failed) item {
        SoundQListActionRow("More episodes", { if (visit.current() && page === results.page) results.request() },
            enabled = !results.waiting)
    }
}

@Composable private fun EpisodeRow(model: ProductViewModel, results: PodcastResults, visit: EntityBrowseVisit,
    episode: PodcastEpisode, allowAccess: () -> Unit) {
    val graph = model.graph
    val view = results.view
    val downloads = graph.podcasts
    val files by downloads.saved.collectAsStateWithLifecycle()
    val copies by downloads.files.copies.collectAsStateWithLifecycle()
    val progress by downloads.progress.collectAsStateWithLifecycle()
    val phone by graph.phoneAudio.state.collectAsStateWithLifecycle()
    val transfer = progress[episode.id]?.takeIf { it.save.scope.epoch == view.scope.epoch }
    val copy = copies?.get(episode.id)
    // The IO projection may still belong to the preceding phone scan. Resolve against the
    // current published snapshot as well, so a deleted or replaced file never advertises Play.
    val saved = files?.get(episode.id)?.let { phone.snapshot?.resolve(it.owner) }
        ?.takeIf { phone.permission && copy?.matches(it) == true }
    val ref = saved?.let(graph.phoneAudio::reference)
    val bookmark = saved?.let { row -> phone.snapshot?.history?.firstOrNull { it.bookmark?.owner == row.owner }?.bookmark }
    val moving = transfer != null && !transfer.failed
    val supported = Build.VERSION.SDK_INT >= 29
    val unresolved = copy != null && saved == null && phone.permission
    val replacement = if (Build.VERSION.SDK_INT >= 29 && unresolved && !moving &&
        phone.ready && !phone.refreshing && files != null) {
        val missing = remember(copy, phone.scan) { mutableStateOf<Boolean?>(null) }
        LaunchedEffect(missing) { missing.value = downloads.needsReplacement(copy) }
        missing.value
    } else null
    val checking = !phone.ready || copies == null || unresolved && replacement == null
    val facts = listOfNotNull(episode.durationMs?.let(::formatSongTime),
        (saved?.revision?.byteLength ?: episode.sizeBytes)?.let(::readableStorageSize)).joinToString(" · ")
    val subtitle = listOfNotNull(episode.show, episode.date?.format(episodeDate)).joinToString(" · ")
    val action = when {
        !supported -> EpisodeAction.Notes
        moving -> EpisodeAction.Options
        bookmark != null -> EpisodeAction.Resume
        saved != null -> EpisodeAction.Play
        checking -> EpisodeAction.Checking
        transfer?.failed == true -> EpisodeAction.Retry
        replacement == true -> EpisodeAction.Replace
        unresolved -> EpisodeAction.Refresh
        else -> EpisodeAction.Save
    }
    val status = when {
        moving -> when (transfer.percent) {
            0 -> "Downloading…"
            100 -> "Checking download…"
            else -> "Downloading · ${transfer.percent}%"
        }
        transfer?.failure == EpisodeFailure.LibraryFull -> "Phone library full · Try again"
        action == EpisodeAction.Refresh -> "Saved to phone · Update library"
        action == EpisodeAction.Retry -> "Download failed · Retry"
        action == EpisodeAction.Replace -> "File not found · Save again"
        bookmark != null -> "Resume at ${formatSongTime(bookmark.positionMs)}"
        else -> listOf(action.label, facts).filter(String::isNotEmpty).joinToString(" · ")
    }
    val alive = remember(episode, visit) { AtomicBoolean(true) }
    DisposableEffect(alive) { onDispose { alive.set(false) } }
    val current = { alive.get() && visit.current() }
    val playable = { current() && ref != null && graph.phoneAudio.current(view.scope.epoch) &&
        graph.phoneAudio.observed(ref)?.let { copy?.matches(it) } == true }
    var details by remember(alive) { mutableStateOf(false) }
    var access by remember(alive) { mutableStateOf(false) }
    fun activate() {
        if (!current()) return
        when (action) {
            EpisodeAction.Notes, EpisodeAction.Options, EpisodeAction.Checking -> details = true
            EpisodeAction.Refresh -> graph.phoneAudio.refresh()
            EpisodeAction.Resume, EpisodeAction.Play -> if (ref != null && playable()) model.controller.playDevice(ref, playable)
            EpisodeAction.Save, EpisodeAction.Replace, EpisodeAction.Retry ->
                if (!phone.permission) access = true else downloads.save(view.scope, episode)
        }
    }
    SoundQMediaRow(episode.title, subtitle, false, ::activate, { if (current()) details = true },
        supporting = status, activateLabel = action.label, supportingMaxLines = if (LocalDensity.current.fontScale >= 1.3f) 2 else 1,
        artwork = { PodcastArtwork(graph.api, view, visit, episode, current) })
    if (access) {
        SoundQSheet("All files access", { access = false }, presentation = SoundQSheetPresentation.Actions) {
            BackHandler { access = false }
            CatalogNotice("SoundQ needs access to play episodes saved in Podcasts/SoundQ.")
            CatalogAction("Open settings", SoundQIcon.Settings) { access = false; if (current()) allowAccess() }
            CatalogAction("Not now", SoundQIcon.Close) { access = false }
        }
    } else if (details) {
        SoundQSheet("Episode", { details = false }, presentation = SoundQSheetPresentation.Actions) {
            BackHandler { details = false }
            CatalogNotice(episode.title)
            CatalogNotice(listOf(subtitle, facts).filter(String::isNotEmpty).joinToString(" · "))
            if (transfer?.failure == EpisodeFailure.LibraryFull) {
                CatalogNotice("SoundQ can index up to 20,000 phone files. This episode wasn’t saved.")
            } else if (action == EpisodeAction.Refresh) {
                CatalogNotice("The file is in Podcasts/SoundQ. Update the library to look for it again.")
            }
            when {
                !supported -> CatalogNotice("Saving episodes requires Android 10 or later.")
                moving -> CatalogAction("Cancel download", SoundQIcon.Close,
                    enabled = transfer.percent < 100) { if (current()) downloads.cancel(transfer.save); details = false }
                action == EpisodeAction.Refresh -> CatalogAction(action.label, SoundQIcon.Retry) { details = false; activate() }
                else -> CatalogAction(action.label, if (saved == null) SoundQIcon.Download else SoundQIcon.Play,
                    value = bookmark?.let { formatSongTime(it.positionMs) }, enabled = !checking) { details = false; activate() }
            }
            if (ref != null) {
                CatalogAction("Play next", SoundQIcon.Next) {
                    if (playable()) model.controller.enqueueDevice(ref, true, playable)
                    details = false
                }
                CatalogAction("Queue", SoundQIcon.AddQueue) {
                    if (playable()) model.controller.enqueueDevice(ref, false, playable)
                    details = false
                }
            }
            episode.summary?.let {
                SoundQSectionHeading("Episode notes")
                CatalogNotice(it)
            }
        }
    }
}
