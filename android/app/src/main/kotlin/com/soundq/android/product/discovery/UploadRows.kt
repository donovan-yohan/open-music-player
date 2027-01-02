package com.soundq.android.product.discovery

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.soundq.android.data.discovery.DiscoveryResultRow
import com.soundq.android.data.discovery.DiscoveryView
import com.soundq.android.data.discovery.SourceProvider
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.data.imports.ImportView
import com.soundq.android.data.imports.rowImport
import com.soundq.android.product.ProductViewModel
import com.soundq.designsystem.*
import okhttp3.OkHttpClient

/** Only an address the app already validated is opened, in the provider's app when it is installed. */
internal fun openUpload(context: Context, source: ImportSource): Boolean {
    val intent = Intent(Intent.ACTION_VIEW, Uri.parse(source.url)).addCategory(Intent.CATEGORY_BROWSABLE)
    val target = if (source.provider == SourceProvider.YouTube.wire) "com.google.android.youtube" else "com.soundcloud.android"
    return runCatching { context.startActivity(Intent(intent).setPackage(target)) }.isSuccess ||
        runCatching { context.startActivity(intent) }.isSuccess
}

internal class UploadFacts(val title: String, val uploader: String, val provider: SourceProvider, val thumbnail: String?,
    val lengthMs: Long?, val difference: String? = null, val spokenDifference: String? = null, val far: Boolean = false)

/**
 * The upload in its provider's own words. Length and difference sit beside the title; the uploader, or one note in its
 * place, has the full width under both. Selecting changes ink and marks only, so the row keeps its height.
 */
@Composable internal fun UploadRow(facts: UploadFacts, client: OkHttpClient, owner: Any, valid: () -> Boolean, onClick: () -> Unit,
    modifier: Modifier = Modifier, selected: Boolean? = null, enabled: Boolean = true, note: String? = null, bad: Boolean = false,
    description: String, cells: @Composable RowScope.(Modifier) -> Unit) {
    val colors = SoundQ.colors
    val large = LocalDensity.current.fontScale >= 1.3f
    val cover = if (large) mediaRowStackedHeight() else SoundQ.sizes.mediaRow
    val length = facts.lengthMs?.let(::formatSongTime)
    val title = SoundQ.typography.title.copy(fontSize = SoundQ.typography.title.fontSize * .96f, lineHeight = SoundQ.typography.title.fontSize * 1.3f)
    Row(modifier.fillMaxWidth().height(IntrinsicSize.Min).heightIn(min = cover)
        .background(if (selected == true) colors.raised else colors.background).mediaRowBottomRule(),
        verticalAlignment = Alignment.CenterVertically) {
        Row(Modifier.weight(1f).fillMaxHeight().semantics(mergeDescendants = true) { contentDescription = description }
            .then(if (selected == null) Modifier.clickable(enabled = enabled, role = Role.Button, onClick = onClick)
                else Modifier.selectable(selected, enabled = enabled, role = Role.RadioButton, onClick = onClick)),
            verticalAlignment = Alignment.CenterVertically) {
            SoundQArtworkSlot(Modifier.testTag("upload-artwork"), cover, artwork = {
                Box(Modifier.fillMaxSize().clearAndSetSemantics {}) {
                    DiscoveryArtwork(client, facts.thumbnail, owner, valid)
                    // Shades the picture, not the provider's mark on it.
                    Box(Modifier.fillMaxWidth().height(30.dp).align(Alignment.BottomCenter)
                        .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = .6f)))))
                    if (selected == true) Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = .55f)), contentAlignment = Alignment.Center) {
                        SoundQIcon(SoundQIcon.Check, null, tint = Color.White)
                    }
                    DiscoveryProviderMark(facts.provider, Modifier.align(Alignment.BottomEnd).padding(4.dp))
                }
            })
            Column(Modifier.weight(1f).padding(horizontal = 8.dp, vertical = 6.dp), verticalArrangement = Arrangement.Center) {
                // Beside two title lines this is the same as the top; beside one it keeps the uploader close.
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(facts.title, Modifier.weight(1f).testTag("upload-title"), style = title, color = colors.text, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    if (!large) Column(Modifier.widthIn(max = 84.dp), horizontalAlignment = Alignment.End) {
                        length?.let { Text(it, style = SoundQ.typography.mono, color = colors.text) }
                        facts.difference?.let { Difference(it, facts.far) }
                    }
                }
                Text(note ?: facts.uploader, Modifier.testTag("upload-note"), style = SoundQ.typography.caption.copy(fontWeight = if (note != null) FontWeight.SemiBold else null),
                    color = if (note == null) colors.muted else if (bad) colors.error else colors.text,
                    maxLines = if (note == null && !large) 1 else 2, overflow = TextOverflow.Ellipsis)
                if (large) joined(length, facts.difference).takeIf(String::isNotEmpty)?.let {
                    Text(it, style = SoundQ.typography.caption.copy(fontWeight = if (facts.far) FontWeight.SemiBold else null),
                        color = if (facts.far) colors.text else colors.muted)
                }
            }
        }
        cells(Modifier.width(48.dp).fillMaxHeight())
    }
}

/** One row of the Uploads tab: hear it, add it under its own title, or open it where it lives. */
@Composable internal fun UploadResult(model: ProductViewModel, view: DiscoveryView, intake: ImportView?, rows: DiscoveryRowActions,
    item: DiscoveryResultRow.Source, onImports: () -> Unit) {
    val repository = model.graph.discovery
    val row = item.row
    val imports by model.imports.collectAsStateWithLifecycle()
    val origins by model.graph.imports.rows.collectAsStateWithLifecycle()
    val jobs by model.graph.imports.jobs.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val surface = rows.surface
    val exact = remember(view, item, surface) { repository.sourceRowGuard(view, item.batch, row) }
    val audible = remember(view, item, surface) { repository.sourceRowGuard(view, item.batch, row, preview = true) }
    val by = row.uploader.ifBlank { row.artist }
    val length = row.durationMs.takeIf { it > 0 }
    val adding = rows.importing(row, rowImport(origins[row.source.url], jobs))
    val note = rows.notes[row] ?: DiscoverCopy.COULD_NOT_ADD.takeIf { adding == SoundQRowImport.Failed }
    val facts = UploadFacts(row.title, by, row.provider, row.thumbnailUrl, length, DiscoverCopy.LENGTH_UNKNOWN.takeIf { length == null })
    UploadRow(facts, model.graph.mediaClient, view to item.batch, { repository.current(view) }, {
        rows.preview(view, row, row.title, by, row.thumbnailUrl, { surface?.current() == true && audible() }) { row.previewSource }
    }, enabled = surface != null && !rows.pending(row), note = note, bad = note != null,
        description = spoken(row.title, by, row.provider.label, length?.let(DiscoverCopy::spokenLength) ?: DiscoverCopy.LENGTH_UNKNOWN, note)) { cell ->
        SoundQMediaRowActions(row.title, SoundQMediaPreviewActions(rows.pending(row),
            surface != null && intake != null && row.downloadable && !imports.pending && !rows.adding, adding, onImports,
            onOpen = { openUpload(context, row.source) }, openLabel = DiscoverCopy.openUpload(row.provider, row.title)) {
            if (intake != null) rows.addSource(view, intake, item.batch, row) { surface?.current() == true && exact() }
        }, null, modifier = cell)
    }
}

@Composable private fun Difference(text: String, far: Boolean) = Text(text, style = SoundQ.typography.caption.copy(
    fontWeight = if (far) FontWeight.SemiBold else null, lineHeight = SoundQ.typography.caption.fontSize * 1.35f),
    color = if (far) SoundQ.colors.text else SoundQ.colors.muted, textAlign = TextAlign.End, maxLines = 2)
