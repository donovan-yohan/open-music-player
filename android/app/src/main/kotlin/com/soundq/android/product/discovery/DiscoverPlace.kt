package com.soundq.android.product.discovery

import androidx.compose.foundation.interaction.DragInteraction
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.Saver
import androidx.compose.ui.text.input.TextFieldValue
import com.soundq.android.data.AccountScope
import com.soundq.android.data.TrackId
import com.soundq.android.data.catalog.*
import com.soundq.android.data.discovery.*
import com.soundq.android.product.ProductViewModel
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.takeWhile
import kotlinx.serialization.json.*

/**
 * How far down a list the listener is. The list's own state belongs to the screen that draws it, so a screen that goes
 * away leaves only numbers here.
 */
internal class ListPlace(index: Int = 0, offset: Int = 0, private val make: (Int, Int) -> LazyListState = { at, by -> LazyListState(at, by) }) {
    var state by mutableStateOf(make(index, offset))
        private set
    /** Rows that stand above the list itself on this screen. A place is counted without them. */
    private var above = 0
    /** Where to go back to once the rows are there. */
    private var goal: Pair<Int, Int>? = (index to offset).takeIf { it != START }
    val at get() = goal ?: (state.firstVisibleItemIndex - above).let { if (it < 0) START else it to state.firstVisibleItemScrollOffset }

    fun rest() { val now = at; state = make(now.first, now.second); goal = now.takeIf { it != START } }
    fun top() { goal = null; state.requestScrollToItem(0) }

    /** Goes back as the rows arrive. [more] is true while longer lists can still come. A finger on the list ends it. */
    @Composable fun Settle(loaded: Boolean, more: Boolean = false, above: Int = 0) {
        val list = state
        SideEffect { this.above = above }
        LaunchedEffect(list) { list.interactionSource.interactions.collect { if (it is DragInteraction.Start) goal = null } }
        LaunchedEffect(list, loaded, more, above) {
            if (!loaded) return@LaunchedEffect
            snapshotFlow { list.layoutInfo.totalItemsCount }.takeWhile { goal != null }.collect { count ->
                val (row, offset) = goal ?: return@collect
                val index = row + above
                if (count == 0) return@collect
                val reached = count > index
                // Standing at the end of what there is asks the list for its next page.
                if (!reached || list.firstVisibleItemIndex != index || list.firstVisibleItemScrollOffset != offset)
                    list.scrollToItem(minOf(index, count - 1), if (reached) offset else 0)
                if (reached || !more) goal = null
            }
        }
    }
    private companion object { val START = 0 to 0 }
}

/** The Choose source sheet that is open over one page, if any. */
internal class SheetSlot {
    var request by mutableStateOf<SourceRequest?>(null)
    /** The screen under it is going away. */
    fun rest() { request?.search?.list?.rest() }
}

/** Artist and release pages over one search. They close when that search is replaced. */
internal class MusicPageEntry(val draft: DiscoveryDraft, pages: List<EntityDestination>, /** What an older server opens instead, when it turns out to have no music pages. */
    val older: () -> Unit = {}) {
    private var origin: () -> Boolean = { false }
    val nav = EntityBrowseNavigation(pages) { origin() }
    fun shownBy(current: () -> Boolean) { origin = current }
}

/**
 * Where the listener is in Discover: the pages that are open, how far down each one is, the tab and the open sheet. It
 * outlives the screen, so turning the phone, another tab or Imports change nothing. When the system closes the app, only
 * names, IDs and words are saved, and the pages are read again.
 */
internal class DiscoverPlace {
    private var owner: AccountScope? = null
    private var waiting: JsonObject? = null
    private var uploads = false
    private var resumedList: Pair<Int, Int>? = null
    private val lists = object : LinkedHashMap<Any, ListPlace>() {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Any, ListPlace>) = size > 24
    }
    var entry by mutableStateOf<MusicPageEntry?>(null)
    var podcastsOnly by mutableStateOf(false)
    var newReleases by mutableStateOf(false)
    val sheet = SheetSlot()
    /** The sheet over Imports. It lasts as long as that page is open. */
    val imports = SheetSlot()

    fun list(key: Any, make: (Int, Int) -> LazyListState = { at, by -> LazyListState(at, by) }) = lists.getOrPut(key) { ListPlace(make = make) }
    /** The list under one answer. The first one after a restart goes on where the last one was. */
    fun results(identity: Any?, type: DiscoveryResultType) = lists.getOrPut(identity to type) {
        val at = resumedList?.takeIf { identity != null }?.also { resumedList = null }
        ListPlace(at?.first ?: 0, at?.second ?: 0)
    }
    /** The screen is going away. */
    fun rest() { lists.values.forEach(ListPlace::rest); entry?.nav?.trail?.forEach { page -> page.lists.forEach(ListPlace::rest) }; sheets().forEach(SheetSlot::rest) }
    private fun sheets() = listOf(sheet, imports) + entry?.nav?.trail.orEmpty().map { it.sheet }
    /** The listener asked for Discover while looking at it. */
    fun top() { entry = null; podcastsOnly = false; newReleases = false; sheet.request = null; lists.clear(); resumedList = null }
    private fun clear() { top(); uploads = false; imports.request = null }

    /** Everything here belongs to one sign-in. */
    fun enter(model: ProductViewModel, view: DiscoveryView) {
        val repository = model.graph.discovery
        if (owner?.let { it.accountId == view.scope.accountId && model.graph.session.previewOwnerCurrent(it) } != true) { clear(); owner = view.scope }
        val back = waiting ?: return
        waiting = null
        if (back.text("account") == view.scope.accountId && repository.state.value.draft.text.isBlank()) runCatching { resume(back, repository, view) }.onFailure { clear() }
    }
    /** The Uploads tab was open when the app was closed. Only the listener's tab asks the providers anything. */
    fun takeUploads() = uploads.also { uploads = false }

    fun save(model: ProductViewModel): String? {
        val scope = owner?.takeIf(model.graph.session::previewOwnerCurrent) ?: return waiting?.toString()
        val state = model.graph.discovery.state.value
        val list = lists[state.results?.identity to state.resultType]?.at ?: resumedList
        val pages = entry?.takeIf { it.draft === state.draft }?.nav?.trail.orEmpty().takeLast(KEPT_PAGES)
        return buildJsonObject {
            put("account", scope.accountId); put("words", state.draft.text.take(KEPT_TEXT)); put("type", state.resultType.name)
            put("uploads", state.musicFirst && state.uploadsOnly); put("podcasts", podcastsOnly); put("new", newReleases)
            list?.let { put("list", it.json()) }
            put("pages", JsonArray(pages.mapNotNull { it.json() }))
            sheet.request?.takeIf { pages.isEmpty() }?.let { put("sheet", it.json()) }
        }.toString()
    }
    private fun restore(text: String) { if (owner == null && waiting == null) waiting = runCatching { Json.parseToJsonElement(text).jsonObject }.getOrNull() }

    private fun resume(back: JsonObject, repository: DiscoveryRepository, view: DiscoveryView) {
        val words = back.text("words")
        if (words.isNotBlank()) repository.edit(view, words)
        DiscoveryResultType.entries.firstOrNull { it.name == back.text("type") }?.let { repository.selectType(view, it) }
        uploads = back.flag("uploads"); podcastsOnly = back.flag("podcasts"); newReleases = back.flag("new")
        resumedList = (back["list"] as? JsonArray)?.place()
        val pages = mutableListOf<EntityDestination>()
        for (page in (back["pages"] as? JsonArray).orEmpty()) page(page.jsonObject, pages)?.let(pages::add) ?: break
        if (pages.isNotEmpty()) entry = MusicPageEntry(repository.state.value.draft, pages)
        (back["sheet"] as? JsonObject)?.let { sheet.request = it.request() }
    }

    companion object {
        private const val KEPT_PAGES = 10
        private const val KEPT_TEXT = 300
        fun saver(model: ProductViewModel) = Saver<DiscoverPlace, String>(save = { it.save(model) }, restore = { text -> model.discoverPlace.also { it.restore(text) } })

        private fun JsonObject.text(key: String) = (this[key] as? JsonPrimitive)?.contentOrNull.orEmpty()
        private fun JsonObject.flag(key: String) = (this[key] as? JsonPrimitive)?.booleanOrNull == true
        private fun JsonObject.long(key: String) = (this[key] as? JsonPrimitive)?.longOrNull
        private fun Pair<Int, Int>.json() = JsonArray(listOf(JsonPrimitive(first), JsonPrimitive(second)))
        private fun JsonArray.place() = (this[0].jsonPrimitive.int.coerceAtLeast(0) to this[1].jsonPrimitive.int).takeIf { it != 0 to 0 }
        private fun JsonObject.list(key: String) = (this[key] as? JsonArray)?.place().let { ListPlace(it?.first ?: 0, it?.second ?: 0) }
        private fun JsonObjectBuilder.words(key: String, text: String) { if (text.isNotEmpty()) put(key, text.take(KEPT_TEXT)) }
        private fun JsonObjectBuilder.covers(covers: List<CaaArtworkRef>) { if (covers.isNotEmpty()) put("covers", JsonArray(covers.take(3).map { JsonPrimitive(it.entryUrl) })) }
        private fun JsonObject.covers() = (this["covers"] as? JsonArray).orEmpty().mapNotNull { CaaArtworkRef.of(it.jsonPrimitive.content) }

        private fun EntityDestination.json(): JsonObject? = buildJsonObject {
            when (val page = this@json) {
                is MusicArtist -> {
                    put("kind", "artist"); put("id", page.artist.value); words("name", page.name); words("note", page.note); words("words", page.editor.text)
                    put("list", page.overview.at.json()); put("found", page.foundList.at.json())
                }
                is MusicShelf -> { put("kind", "shelf"); put("of", page.kind.name); put("filter", page.filter); put("list", page.list.at.json()) }
                is MusicRelease -> {
                    put("kind", "release"); put("id", page.group.value); words("name", page.title); words("artist", page.artist); words("date", page.date)
                    page.type?.let { put("type", it.name) }; page.wanted?.let { put("edition", it.value) }; covers(page.covers); put("list", page.list.at.json())
                    put("credits", JsonArray(page.credits.take(5).map { JsonArray(listOf(JsonPrimitive(it.id.value), JsonPrimitive(it.name.take(KEPT_TEXT)))) }))
                }
                else -> return null
            }
            sheet.request?.let { put("sheet", it.json()) }
        }
        private fun page(from: JsonObject, before: List<EntityDestination>): EntityDestination? = when (from.text("kind")) {
            "artist" -> MusicArtist(ArtistMbid(from.text("id")), from.text("name"), from.text("note"), from.list("list"), from.list("found"))
                .also { page -> from.text("words").ifEmpty { null }?.let { page.edit(TextFieldValue(it), moved = false) } }
            "shelf" -> before.filterIsInstance<MusicArtist>().lastOrNull()?.let { artist ->
                MusicShelf(artist, DiscoveryResultType.valueOf(from.text("of")), from.list("list")).also { it.filter = from.text("filter") }
            }
            "release" -> MusicRelease(ReleaseGroupMbid(from.text("id")), from.text("name"), from.text("artist"), from.text("date"),
                ReleaseType.entries.firstOrNull { it.name == from.text("type") }, from.covers(),
                (from["credits"] as? JsonArray).orEmpty().map { it.jsonArray }.map { DiscoverArtistCredit(ArtistMbid(it[0].jsonPrimitive.content), it[1].jsonPrimitive.content) },
                from.text("edition").ifEmpty { null }?.let(::ReleaseMbid), from.list("list"))
            else -> null
        }?.also { page -> (from["sheet"] as? JsonObject)?.let { page.sheet.request = it.request() } }

        private fun SourceRequest.json() = buildJsonObject {
            put("id", song.recording.value); words("title", song.title); words("artist", song.artist); words("album", song.album); words("version", song.version)
            song.lengthMs?.let { put("length", it) }; covers(song.covers); song.index?.let { put("index", it.value) }; song.edition?.let { put("edition", it.value) }
            words("track", song.track); song.disc?.let { put("disc", it) }; row.trackId?.let { put("copy", it.value) }; put("intent", intent.name)
            if (search.edited) put("words", search.editor.text.take(KEPT_TEXT))
            put("link", search.linking); search.filter?.let { put("from", it.name) }; put("list", search.list.at.json())
        }
        private fun JsonObject.request(): SourceRequest {
            val facts = SongFacts(RecordingMbid(text("id")), text("title"), text("artist"), text("album"), text("version"), long("length"), covers(),
                text("index").ifEmpty { null }?.let(::IndexRef), text("edition").ifEmpty { null }?.let(::ReleaseMbid), text("track"), long("disc")?.toInt())
            val row = MusicSong(facts.recording, facts, long("copy")?.let(::TrackId))
            return SourceRequest(row, SourceIntent.valueOf(text("intent")), SongPlace({ true })).also { request ->
                request.search.resume((this["words"] as? JsonPrimitive)?.contentOrNull, flag("link"), SourceProvider.entries.firstOrNull { it.name == text("from") }, list("list"))
            }
        }
    }
}
