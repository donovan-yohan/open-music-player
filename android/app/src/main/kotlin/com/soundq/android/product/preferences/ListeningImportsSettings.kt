package com.soundq.android.product.preferences

import android.content.ContentResolver
import android.net.Uri
import androidx.compose.foundation.ScrollState
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.TextFieldValue
import com.soundq.android.AppGraph
import com.soundq.android.data.AccountScope
import com.soundq.android.data.connect.FeatureFailure
import com.soundq.android.data.discovery.DiscoveryCalls
import com.soundq.android.data.discovery.TasteProfile
import com.soundq.android.data.discovery.TasteSource
import com.soundq.android.data.taste.ConflictingTakeoutFiles
import com.soundq.android.data.taste.SpotifyReader
import com.soundq.android.data.taste.TakeoutReader
import com.soundq.android.data.taste.TasteDraft
import com.soundq.android.data.taste.TasteSong
import com.soundq.android.product.discovery.catalogVisit
import com.soundq.designsystem.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.io.FilterInputStream
import java.io.InputStream

// Nothing from a document or a pending confirmation belongs in saved instance state.
private sealed interface ImportStep {
    data object Loading : ImportStep
    class Ready(val profile: TasteProfile, val notice: String? = null) : ImportStep
    class Picking(val profile: TasteProfile, val source: TasteSource) : ImportStep
    class Reading(val profile: TasteProfile, val source: TasteSource, val files: List<Uri>) : ImportStep
    class Review(val profile: TasteProfile, val source: TasteSource, val draft: TasteDraft) : ImportStep
    class Confirm(val profile: TasteProfile, val action: ProfileAction) : ImportStep
    class Writing(val matching: TasteProfile? = null) : ImportStep {
        var job: kotlinx.coroutines.Job? = null
    }
    class Check(val message: String) : ImportStep
}

private sealed interface ProfileAction {
    data object Link : ProfileAction
    data object Disconnect : ProfileAction
    class Remove(val source: TasteSource) : ProfileAction
}

private fun ContentResolver.openExport(uri: Uri, calls: DiscoveryCalls): InputStream {
    val stream = requireNotNull(openInputStream(uri))
    val cancel: () -> Unit = { runCatching { stream.close() }; Unit }
    if (!calls.track(cancel)) {
        stream.close()
        throw CancellationException()
    }
    return object : FilterInputStream(stream) {
        override fun close() {
            calls.untrack(cancel)
            super.close()
        }
    }
}

@Composable internal fun ListeningImportsSettings(graph: AppGraph, scope: AccountScope, current: () -> Boolean,
    scroll: ScrollState, openDiscover: () -> Unit) {
    val visit = catalogVisit(scope, current)
    val resolver = LocalContext.current.contentResolver
    val api = graph.api.personal
    val work = rememberCoroutineScope()
    var step by remember(scope) { mutableStateOf<ImportStep>(ImportStep.Loading) }
    val shown = step
    val active = { visit?.current() == true && step === shown }
    LaunchedEffect(shown) { scroll.scrollTo(0) }
    // Bind the picker callback to this request even across the pause for DocumentsUI.
    if (shown is ImportStep.Picking) key(shown) {
        fun receive(files: List<Uri>) {
            if (current() && step === shown) step = when {
                files.isEmpty() -> ImportStep.Ready(shown.profile)
                files.size > 64 -> ImportStep.Ready(shown.profile, "Choose up to 64 Spotify files together.")
                files.any { it.scheme != "content" } -> ImportStep.Ready(shown.profile, "Choose files from the document picker.")
                else -> ImportStep.Reading(shown.profile, shown.source, files)
            }
        }
        val single = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { receive(listOfNotNull(it)) }
        val multiple = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { receive(it) }
        LaunchedEffect(shown) {
            if (step === shown && current()) try {
                when (shown.source) {
                    TasteSource.YouTube -> single.launch(arrayOf("*/*"))
                    TasteSource.Spotify -> multiple.launch(arrayOf("*/*"))
                }
            } catch (_: Exception) { step = ImportStep.Ready(shown.profile, "Couldn’t open the file picker.") }
        }
    }
    LaunchedEffect(shown, visit) {
        if (visit == null) return@LaunchedEffect
        when (shown) {
            ImportStep.Loading -> try {
                val profile = visit.read { calls, valid -> api.profile(scope, calls, valid) }
                if (active()) step = ImportStep.Ready(profile)
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                if (active()) step = ImportStep.Check(if ((e as? FeatureFailure)?.status == 404)
                    "Update your SoundQ server to manage listening imports." else "Couldn’t load your imports.")
            }
            is ImportStep.Reading -> try {
                val draft = visit.read { calls, valid ->
                    when (shown.source) {
                        TasteSource.YouTube -> resolver.openExport(shown.files.single(), calls).use {
                            TakeoutReader.read(it, current = valid)
                        }
                        TasteSource.Spotify -> SpotifyReader.read(
                            shown.files.map { uri -> { resolver.openExport(uri, calls) } }, current = valid)
                    }
                }
                if (active()) step = if (draft.songs.isEmpty()) ImportStep.Ready(shown.profile,
                    when (shown.source) {
                        TasteSource.YouTube -> "No music found. Try your music library CSV or include it in a Takeout ZIP."
                        TasteSource.Spotify -> "No eligible songs. Choose saved tracks or Spotify music history with plays of at least 30 seconds."
                    }) else ImportStep.Review(shown.profile, shown.source, draft)
            } catch (e: CancellationException) { throw e }
            catch (_: ConflictingTakeoutFiles) {
                if (active()) step = ImportStep.Ready(shown.profile, when (shown.source) {
                    TasteSource.YouTube -> "Choose one account’s library CSV or a single watch history file."
                    TasteSource.Spotify -> "Choose one Spotify account’s history and just one saved tracks file."
                })
            }
            catch (_: Exception) {
                if (active()) step = ImportStep.Ready(shown.profile, when (shown.source) {
                    TasteSource.YouTube -> "Couldn’t read this file. Try a smaller ZIP, a music library CSV or watch history in JSON or English HTML."
                    TasteSource.Spotify -> "Couldn’t read this Spotify export. Select the music history and saved tracks JSON files together or try the ZIP on Mac."
                })
            }
            else -> Unit
        }
    }

    // Only a tap may start a write. A lost response, including a pause mid-write,
    // needs a fresh GET, never a replay of the previous confirmation.
    fun submit(send: (DiscoveryCalls, () -> Boolean) -> TasteProfile, notice: (TasteProfile) -> String) {
        if (visit == null || !active()) return
        val writing = ImportStep.Writing((shown as? ImportStep.Confirm)?.takeIf { it.action == ProfileAction.Link }?.profile)
        step = writing
        writing.job = work.launch {
            val outcome = try {
                val receipt = visit.read(send)
                ImportStep.Ready(receipt, notice(receipt))
            } catch (e: Exception) {
                ImportStep.Check(when ((e as? FeatureFailure)?.status) {
                    409 -> "Your import changed. Check it before trying again."
                    400 -> "Your server couldn’t use these songs. Check your import and try another file."
                    else -> "Couldn’t confirm the change. Check what’s saved on your server."
                })
            }
            if (current() && step === writing) step = outcome
        }
    }

    when (shown) {
        is ImportStep.Ready -> {
            val profile = shown.profile
            ProfileDetails(profile, shown.notice, choose = { source ->
                if (active()) step = ImportStep.Picking(profile, source)
            }, openDiscover = { if (active()) openDiscover() },
                confirm = { if (active()) step = ImportStep.Confirm(profile, it) })
        }
        is ImportStep.Review -> ReviewImport(shown, cancel = {
            if (active()) step = ImportStep.Ready(shown.profile)
        }) { songs ->
            submit({ calls, valid -> api.replace(scope, shown.profile, shown.source, songs, calls, valid) }) {
                if (it.revision == shown.profile.revision) "These songs are already in use."
                else "${shown.source.label} preferences saved."
            }
        }
        is ImportStep.Confirm -> {
            val profile = shown.profile
            ConfirmChange(shown, cancel = { if (active()) step = ImportStep.Ready(profile) }) {
                submit({ calls, valid -> when (shown.action) {
                    is ProfileAction.Remove -> api.remove(scope, profile, shown.action.source, calls, valid)
                    ProfileAction.Link -> api.match(scope, profile, true, calls, valid)
                    ProfileAction.Disconnect -> api.match(scope, profile, false, calls, valid)
                } }) { after -> when (shown.action) {
                    is ProfileAction.Remove -> "${shown.action.source.label} import removed."
                    ProfileAction.Disconnect -> "MusicBrainz matching is off."
                    ProfileAction.Link -> if (after.onlineArtistCount == 0) "No exact artist matches. Your import is still in use."
                        else "Artists matched."
                } }
            }
        }
        else -> {
            Spacer(Modifier.height(SoundQSettingsMetrics.firstSectionTop))
            SoundQSettingsBlock {
                if (shown is ImportStep.Check) SoundQFeedback(shown.message, FeedbackKind.Error,
                    action = "Check status", onAction = { if (active()) step = ImportStep.Loading })
                else SoundQFeedback(when (shown) {
                    is ImportStep.Picking -> "Choose your ${shown.source.label} export"
                    is ImportStep.Reading -> "Reading music on this device…"
                    is ImportStep.Writing -> if (shown.matching != null) "Matching artists…" else "Saving changes…"
                    else -> "Checking your import…"
                }, FeedbackKind.Loading)
                if (shown is ImportStep.Reading) {
                    SoundQButton("Cancel", { if (active()) step = ImportStep.Ready(shown.profile) },
                        Modifier.fillMaxWidth(), SoundQButtonVariant.Secondary)
                }
                if (shown is ImportStep.Writing && shown.matching != null) {
                    SoundQButton("Stop matching", {
                        if (active()) {
                            submit({ calls, valid -> api.match(scope, shown.matching, false, calls, valid) }) {
                                "MusicBrainz matching is off."
                            }
                            shown.job?.cancel()
                        }
                    }, Modifier.fillMaxWidth(), SoundQButtonVariant.Secondary)
                }
            }
        }
    }
}

@Composable private fun ProfileDetails(profile: TasteProfile, notice: String?, choose: (TasteSource) -> Unit,
    openDiscover: () -> Unit, confirm: (ProfileAction) -> Unit) {
    val saved = profile.songCount > 0
    SoundQSettingsSectionLabel("Recommendations", first = true)
    SoundQSettingsBlock {
        if (notice != null) SoundQFeedback(notice, FeedbackKind.Notice)
        if (saved) {
            Text("${count(profile.songCount, "song")} · ${count(profile.artistCount, "artist")}", style = SoundQ.typography.title)
            val more = profile.artistCount - profile.samples.size
            val names = profile.samples.joinToString(", ") { it.artist }
            Text(if (more > 0) "$names and $more more" else names, style = SoundQ.typography.body)
            SoundQButton("Open Discover", openDiscover, Modifier.fillMaxWidth())
        }
        Text(if (saved) "Shared songs count once across your imports."
            else "Use either service or both to tune Discover and Song radio across your account. Review songs before saving.",
            style = SoundQ.typography.body)
    }
    for (source in TasteSource.entries) {
        val songs = profile.selection(source).songCount
        SoundQSettingsSectionLabel(source.label)
        if (songs > 0) {
            SoundQSettingsRow("Replace ${source.label}", supporting = "${count(songs, "song")} imported", onClick = { choose(source) })
            SoundQSettingsRow("Remove ${source.label}", onClick = { confirm(ProfileAction.Remove(source)) })
        } else {
            SoundQSettingsRow("Import ${source.label}", supporting = when (source) {
                TasteSource.YouTube -> "Google Takeout ZIP, music library CSV or watch history in JSON or English HTML"
                TasteSource.Spotify -> "Spotify ZIP or saved tracks and music history JSON files selected together"
            }, onClick = { choose(source) })
        }
    }
    if (profile.onlineArtistCount > 0 || profile.canMatch) {
        SoundQSettingsSectionLabel("MusicBrainz")
        if (profile.onlineArtistCount > 0) SoundQSettingsRow("Turn off matching",
            supporting = "${count(profile.onlineArtistCount, "artist")} matched", onClick = { confirm(ProfileAction.Disconnect) })
        else SoundQSettingsRow("Match artists", supporting = "Find releases without a local catalog. Review the searches first.",
            onClick = { confirm(ProfileAction.Link) })
    }
}

private const val REVIEW_PAGE_SIZE = 8

@Composable private fun ReviewImport(review: ImportStep.Review, cancel: () -> Unit, save: (List<TasteSong>) -> Unit) {
    val draft = review.draft
    val source = review.source
    val replacing = review.profile.selection(source).songCount > 0
    val excluded = remember(review) { mutableStateMapOf<Int, Boolean>() }
    var page by remember(review) { mutableIntStateOf(0) }
    var query by remember(review) { mutableStateOf(TextFieldValue()) }
    val visible = remember(review, query.text) {
        val term = query.text.trim()
        draft.songs.indices.filter { index ->
            val song = draft.songs[index]
            song.title.contains(term, ignoreCase = true) || song.artist.contains(term, ignoreCase = true)
        }
    }
    val size = draft.songs.size - excluded.size
    val start = page * REVIEW_PAGE_SIZE
    val end = minOf(start + REVIEW_PAGE_SIZE, visible.size)
    SoundQSettingsSectionLabel("Review ${source.label} songs", first = true)
    SoundQSettingsBlock {
        Text("${count(size, "song")} selected", style = SoundQ.typography.title)
        Text("Turn off songs you want to leave out. Your server gets artist names, song titles and preference scores. The file stays on this device. Your Library and listening history won’t change.", style = SoundQ.typography.body)
        if (replacing) Text("This replaces your ${source.label} import.", style = SoundQ.typography.body)
        if (review.profile.selection(source.other).songCount > 0)
            Text("Your ${source.other.label} import will stay. Shared songs count once.", style = SoundQ.typography.body)
        if (review.profile.onlineArtistCount > 0)
            Text("Changing your imports turns off artist matching.", style = SoundQ.typography.body)
        if (draft.skipped > 0) Text("Skipped ${count(draft.skipped, "record")}.", style = SoundQ.typography.body)
        if (draft.omitted > 0) Text("Showing the strongest 2,048 songs. ${count(draft.omitted, "song")} left out.", style = SoundQ.typography.body)
        SoundQButton(if (replacing) "Replace ${source.label}" else "Save preferences for ${count(size, "song")}", {
            save(draft.songs.filterIndexed { index, _ -> index !in excluded })
        }, Modifier.fillMaxWidth(), enabled = size > 0)
        SoundQButton("Cancel", cancel, Modifier.fillMaxWidth(), SoundQButtonVariant.Secondary)
    }
    if (draft.songs.size > REVIEW_PAGE_SIZE) {
        SoundQSearchStrip(query, { query = it; page = 0 }, "Filter songs or artists", "Filter songs or artists",
            "Search", "Clear filter", onSubmit = null, onClear = { query = TextFieldValue(); page = 0 }, compact = true)
        if (visible.isNotEmpty()) {
            val deselect = visible.all { it !in excluded }
            val label = if (deselect) "Deselect" else "Select"
            val group = if (query.text.isBlank()) "all" else "matches"
            SoundQSettingsRow("$label $group", onClick = {
                for (index in visible) {
                    if (deselect) excluded[index] = true else excluded.remove(index)
                }
            })
        }
    }
    SoundQSettingsSectionLabel(when {
        visible.isEmpty() -> "No matching songs"
        visible.size <= REVIEW_PAGE_SIZE -> if (query.text.isBlank()) "Songs" else "Matching songs"
        else -> "Songs ${start + 1}–$end of ${visible.size}"
    })
    for (position in start until end) {
        val index = visible[position]
        key(index) {
            val song = draft.songs[index]
            SoundQSettingsSwitchRow(song.title, index !in excluded, { selected ->
                if (selected) excluded.remove(index) else excluded[index] = true
            }, supporting = song.artist)
        }
    }
    if (page > 0) SoundQSettingsRow("Previous songs", onClick = { if (page > 0) page-- })
    if (end < visible.size) SoundQSettingsRow("Next songs", onClick = { if ((page + 1) * REVIEW_PAGE_SIZE < visible.size) page++ })
}

@Composable private fun ConfirmChange(step: ImportStep.Confirm, cancel: () -> Unit, confirm: () -> Unit) {
    val label = when (step.action) {
        is ProfileAction.Remove -> "Remove ${step.action.source.label}"
        ProfileAction.Link -> "Match artists"
        ProfileAction.Disconnect -> "Turn off matching"
    }
    SoundQSettingsSectionLabel(label, first = true)
    SoundQSettingsBlock {
        when (step.action) {
            is ProfileAction.Remove -> {
                val source = step.action.source
                val songs = step.profile.selection(source).songCount
                Text("Remove ${count(songs, "song")} from your ${source.label} preferences? Your Library, playlists and listening history won’t change.", style = SoundQ.typography.body)
                if (step.profile.selection(source.other).songCount > 0)
                    Text("Your ${source.other.label} import will stay.", style = SoundQ.typography.body)
                if (step.profile.onlineArtistCount > 0) Text("Artist matching will turn off.", style = SoundQ.typography.body)
            }
            ProfileAction.Disconnect -> Text("Remove these artist matches and stop looking up their songs? Your import stays in use for Song radio.", style = SoundQ.typography.body)
            ProfileAction.Link -> {
                Text("Your server will search MusicBrainz for these songs:", style = SoundQ.typography.body)
                step.profile.samples.forEach { Text("${it.artist} · ${it.title}", style = SoundQ.typography.title) }
                Text("When you open Discover, your server can look up songs by matched artist ID once a day. You can turn this off here.", style = SoundQ.typography.body)
            }
        }
        SoundQButton(label, confirm, Modifier.fillMaxWidth())
        SoundQButton("Cancel", cancel, Modifier.fillMaxWidth(), SoundQButtonVariant.Secondary)
    }
}

private fun count(value: Int, noun: String) = if (value == 1) "1 $noun" else "$value ${noun}s"
