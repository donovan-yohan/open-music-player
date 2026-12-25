package com.soundq.android.product.discovery

import android.app.Application
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import com.soundq.android.data.imports.ImportSource
import com.soundq.android.data.discovery.*
import com.soundq.designsystem.SoundQMediaRow
import com.soundq.designsystem.SoundQTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[34],application=Application::class,qualifiers="w412dp-h915dp")
class SearchResultMotionTest {
    @get:Rule val compose=createAndroidComposeRule<ComponentActivity>()
    private val draft=DiscoveryDraft("song")
    private var state by mutableStateOf(DiscoveryState(draft))

    private fun batch(provider:SourceProvider,vararg titles:String)=SourceResults("song",titles.map {
        SourceCandidate(it,provider,checkNotNull(ImportSource.parse("https://www.youtube.com/watch?v=fixture0001")),it,"Artist",60_000,true)
    },null,listOf(ProviderObservation(provider,"ok")))
    private fun results(vararg batches:SourceResults)=batches.fold(DiscoveryResults.unified("song")) {all,next->all.append(next)}
    private fun searching(results:DiscoveryResults?=null,pending:Boolean=true,catalog:DiscoveryCatalogStatus=DiscoveryCatalogStatus.Loading)=DiscoveryState(draft,
        if(results?.items.isNullOrEmpty()&&pending)DiscoveryPhase.Loading else DiscoveryPhase.Ready,results,resultType=DiscoveryResultType.All,
        pendingProviders=pending,catalog=mapOf(DiscoveryResultType.Artist to catalog,DiscoveryResultType.Album to catalog))
    private val ready=DiscoveryCatalogStatus.Ready(false)

    /** Published after composition and before layout, as when a response lands in the middle of a frame. */
    private var midFrame:DiscoveryState?=null

    private fun mount(first:DiscoveryState,reduced:Boolean=false,footer:Boolean=false) {
        state=first
        compose.mainClock.autoAdvance=false
        compose.setContent {SoundQTheme(reducedMotion=reduced) {
            val scroll=rememberLazyListState()
            val shown=state
            val arrivals=rememberSearchArrivals(null,shown,scroll)
            val loading=rememberSearchLoading(shown,rememberSearchStarting(null,shown))
            SideEffect {midFrame?.let {midFrame=null;state=it}}
            LazyColumn(Modifier.fillMaxSize(),state=scroll) {
                items(shown.items,key={it.key}) {item->Box(Modifier.testTag(item.key).then(arrivals.modifier(item.key))) {
                    SoundQMediaRow((item as DiscoveryResultRow.Source).row.title,"Artist",false,{},null)
                }}
                searchLoadingRows(loading,shown)
                if(footer)items(2) {Box(Modifier.height(500.dp))}
            }
        }}
        settle()
    }
    private fun settle()=compose.mainClock.advanceTimeBy(1_000)
    private fun publish(next:DiscoveryState) {
        compose.runOnUiThread {state=next;Snapshot.sendApplyNotifications()}
        compose.mainClock.advanceTimeByFrame()
    }
    private fun row(provider:String,title:String)=compose.onNodeWithTag("source:$provider:$title",useUnmergedTree=true)
    private fun heightOf(node:SemanticsNodeInteraction)=node.getUnclippedBoundsInRoot().let {it.bottom-it.top}

    @Test fun eachUnansweredReaderKeepsItsOwnRows() {
        assertEquals(SearchWaiting(3,3,2),searchWaiting(searching()))
        val youTube=results(batch(SourceProvider.YouTube,"Song A"))
        assertEquals(SearchWaiting(0,3,2),searchWaiting(searching(youTube)))
        assertEquals(SearchWaiting(0,3,0),searchWaiting(searching(youTube,catalog=ready)))
        assertEquals(SearchWaiting(),searchWaiting(searching(youTube,pending=false,catalog=ready)))
        assertEquals(SearchWaiting(),searchWaiting(DiscoveryState(draft)))
        assertEquals(SearchWaiting(),searchWaiting(searching().copy(phase=DiscoveryPhase.Failed)))
        assertEquals(SearchWaiting(other=6),searchWaiting(searching().copy(resultType=DiscoveryResultType.Artist)))
        assertEquals(SearchWaiting(3,3,0),searchWaiting(searching().copy(resultType=DiscoveryResultType.Song)))
    }

    @Test fun aSlowSourceGrowsInBelowRowsThatStayPut() {
        mount(searching())
        compose.onNodeWithContentDescription("Loading search results").assertExists()
        val youTube=results(batch(SourceProvider.YouTube,"Song A","Song B"))
        publish(searching(youTube,catalog=ready))
        compose.mainClock.advanceTimeBy(120)
        val growing=heightOf(row("youtube","Song A"))
        assertTrue("part way: $growing",growing>0.dp&&growing<72.dp)
        settle()
        row("youtube","Song A").assertHeightIsAtLeast(72.dp).assertTopPositionInRootIsEqualTo(0.dp)
        compose.onNodeWithContentDescription("Loading SoundCloud results").assertExists()
        val before=row("youtube","Song B").getUnclippedBoundsInRoot()

        publish(searching(youTube.append(batch(SourceProvider.SoundCloud,"Song C")),pending=false,catalog=ready))
        repeat(12) {
            compose.mainClock.advanceTimeByFrame()
            assertEquals("frame $it",before,row("youtube","Song B").getUnclippedBoundsInRoot())
        }
        val late=heightOf(row("soundcloud","Song C"))
        assertTrue("part way: $late",late>0.dp&&late<72.dp)
        settle()
        row("soundcloud","Song C").assertHeightIsAtLeast(72.dp)
        compose.onAllNodes(hasContentDescription("Loading",substring=true)).assertCountEquals(0)
    }

    @Test fun resultsAreNotHiddenAboveTheRowsThatWereLoading() {
        val nothing=results(batch(SourceProvider.YouTube))
        mount(searching(nothing).copy(resultType=DiscoveryResultType.Song))
        // Enough rows to fill the screen. Fewer would be pulled back into view by the end of the list.
        publish(searching(nothing.append(batch(SourceProvider.SoundCloud,*Array(24) {"C$it"}))).copy(resultType=DiscoveryResultType.Song))
        settle()
        row("soundcloud","C0").assertIsDisplayed().assertTopPositionInRootIsEqualTo(0.dp)
    }

    @Test fun aFullPageOfFirstResultsOpensAtItsTop() {
        mount(searching().copy(resultType=DiscoveryResultType.Song))
        publish(searching(results(batch(SourceProvider.YouTube,*Array(24) {"Song $it"}))).copy(resultType=DiscoveryResultType.Song))
        settle()
        row("youtube","Song 0").assertIsDisplayed().assertTopPositionInRootIsEqualTo(0.dp)
    }

    @Test fun firstResultsOpenAtTheTopWheneverTheyArrive() {
        // An empty source can answer first, so results may land on any frame of its rows leaving.
        val nothing=results(batch(SourceProvider.SoundCloud))
        val problems=mutableListOf<String>()
        mount(searching(),footer=true)
        for(frames in 0..24) {
            publish(DiscoveryState(DiscoveryDraft("between $frames")))
            settle()
            publish(searching())
            settle()
            publish(searching(nothing))
            repeat(frames) {compose.mainClock.advanceTimeByFrame()}
            publish(searching(nothing.append(batch(SourceProvider.YouTube,"Song A","Song B")),pending=false))
            settle()
            val found=compose.onAllNodesWithTag("source:youtube:Song A",useUnmergedTree=true).fetchSemanticsNodes()
            val top=found.singleOrNull()?.positionInRoot?.y
            if(top!=0f)problems+="after $frames frames: top=$top"
        }
        assertEquals(emptyList<String>(),problems)
    }

    @Test fun resultsLandingMidFrameOpenAtTheTop() {
        val nothing=results(batch(SourceProvider.SoundCloud))
        mount(searching(),footer=true)
        midFrame=searching(nothing.append(batch(SourceProvider.YouTube,"Song A","Song B")),pending=false,catalog=ready)
        publish(searching(nothing,catalog=ready))
        settle()
        row("youtube","Song A").assertIsDisplayed().assertTopPositionInRootIsEqualTo(0.dp)
    }

    @Test fun aNewSearchShowsItsLoadingRowsAtOnce() {
        mount(DiscoveryState(DiscoveryDraft("")),footer=true)
        publish(searching())
        val row=compose.onNodeWithContentDescription("Loading search results")
        row.assertHeightIsAtLeast(72.dp).assertTopPositionInRootIsEqualTo(0.dp)
    }

    @Test fun loadingRowsStayWhileTyping() {
        fun typed(text:String)=DiscoveryState(DiscoveryDraft(text),resultType=DiscoveryResultType.All)
        fun shows(rows:Int)=compose.onAllNodesWithContentDescription("Loading search results").assertCountEquals(rows)
        mount(typed(""),footer=true)
        shows(0)
        for(text in listOf("s","so","son")) {
            publish(typed(text))
            repeat(24) {compose.mainClock.advanceTimeByFrame();shows(1)}
            publish(typed(text).copy(phase=DiscoveryPhase.Loading));shows(1)
        }
        publish(typed(""));settle();shows(0)
    }

    @Test fun aStoppedSearchDoesNotLoadForever() {
        mount(searching())
        publish(DiscoveryState(draft,resultType=DiscoveryResultType.All))
        settle()
        compose.onAllNodes(hasContentDescription("Loading",substring=true)).assertCountEquals(0)
    }

    @Test fun reopenedResultsAreAlreadyInPlace() {
        mount(searching(results(batch(SourceProvider.YouTube,"Song A")),pending=false,catalog=ready))
        val earlier=DiscoveryState(DiscoveryDraft("earlier"),DiscoveryPhase.Ready,results(batch(SourceProvider.YouTube,"Z")),resultType=DiscoveryResultType.All)
        publish(earlier)
        row("youtube","Z").assertHeightIsAtLeast(72.dp)
        publish(earlier.copy(resultType=DiscoveryResultType.Song))
        row("youtube","Z").assertHeightIsAtLeast(72.dp)
    }

    @Test fun reducedMotionPutsRowsStraightIn() {
        mount(searching(),reduced=true)
        publish(searching(results(batch(SourceProvider.YouTube,"Song A"))))
        row("youtube","Song A").assertHeightIsAtLeast(72.dp)
    }
}
