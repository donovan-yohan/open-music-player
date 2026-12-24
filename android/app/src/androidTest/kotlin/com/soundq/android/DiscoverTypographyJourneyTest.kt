package com.soundq.android

import androidx.activity.compose.setContent
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.test.platform.app.InstrumentationRegistry
import com.soundq.android.data.preferences.Appearance
import com.soundq.android.product.ProductApp
import mockwebserver3.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test

/** Section headings must not read as the tappable rows beneath them, at any theme or text size. */
class DiscoverTypographyJourneyTest {
    @get:Rule val compose=createAndroidComposeRule<MainActivity>()

    @Test fun light()=journey("light",Appearance.Light,1f)
    @Test fun dark()=journey("dark",Appearance.Dark,1f)
    @Test fun largeText()=journey("large",Appearance.Light,2f)

    private fun journey(name:String,appearance:Appearance,scale:Float) {
        val app=InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as SoundQApplication
        val server=ProductTransportFixture.server;val fallback=server.dispatcher
        server.dispatcher=object:Dispatcher() {
            override fun dispatch(request:RecordedRequest):MockResponse {
                if(request.url.encodedPath!="/api/v1/discovery/search")return fallback.dispatch(request)
                return MockResponse.Builder().code(200).body(emptyDiscoveryProvider(checkNotNull(request.url.queryParameter("q")),
                    checkNotNull(request.url.queryParameter("providers")))).build()
            }
        }
        // Enlarged text also has to survive a search that cannot fit on one line.
        val queries=listOf("Harbour lights",if(scale==1f)"late night drive mix" else "late night drive mix from the harbour radio show")
        try {
            compose.signInThroughSettings("typography@example.test","fixture-only-password"){app.graph.session.capture()!=null}
            compose.waitUntil(10000){app.graph.appearancePreferences.state.value.ready}
            compose.runOnUiThread {
                val owner=app.graph.appearancePreferences
                assertTrue(owner.setChoice(checkNotNull(owner.capture()),appearance){true})
                if(scale!=1f)compose.activity.setContent {
                    CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density,scale)) {ProductApp()}
                }
            }
            compose.onAllNodesWithText("Discover").filterToOne(hasClickAction()).performClick()
            compose.waitUntil(10000){app.graph.discovery.radar.value.page!=null}
            compose.waitUntil(10000){compose.onAllNodesWithText("Radar fixture 01").fetchSemanticsNodes().isNotEmpty()}
            captureListeningStage("discover-$name-releases")
            val editor=compose.onNodeWithContentDescription("Music search query")
            queries.forEach {query->
                editor.performTextReplacement(query);editor.performImeAction()
                // Newest first. An earlier test may have left the same query further down.
                compose.waitUntil(10000){app.graph.discovery.state.value.let {it.recent.firstOrNull()==query&&!it.pendingProviders}}
            }
            editor.performClick();editor.performTextClearance()
            compose.waitUntil(10000){compose.onAllNodesWithText("Recent searches").fetchSemanticsNodes().isNotEmpty()}
            // The field, tabs and list settle over separate frames; judge only the settled screen.
            compose.waitUntil(10000){compose.onAllNodesWithText("Albums").fetchSemanticsNodes().isEmpty()&&
                compose.onAllNodesWithTag("search-placeholder:Music search query",useUnmergedTree=true).fetchSemanticsNodes().isNotEmpty()}
            compose.waitForIdle();android.os.SystemClock.sleep(300)
            captureListeningStage("discover-$name-recent")

            fun text(value:String)=compose.onNode(hasText(value) and SemanticsMatcher.keyIsDefined(SemanticsActions.GetTextLayoutResult) and
                !hasSetTextAction(),useUnmergedTree=true)
            fun layout(value:String):TextLayoutResult {
                val values=mutableListOf<TextLayoutResult>()
                text(value).performSemanticsAction(SemanticsActions.GetTextLayoutResult){it(values)}
                return values.single()
            }
            /** Every line must fit the box that paints it. hasVisualOverflow is not used: it also trips on sub-pixel width rounding. */
            fun assertUnclipped(value:String) {
                val measured=layout(value);val painted=text(value).fetchSemanticsNode()
                android.util.Log.i("DiscoverType","$value overflowW=${measured.didOverflowWidth} overflowH=${measured.didOverflowHeight} lines=${measured.lineCount} " +
                    "text=${measured.getLineRight(0)}x${measured.getLineBottom(measured.lineCount-1)} node=${painted.size} visible=${painted.boundsInRoot}")
                assertTrue("$value lines fit its height",measured.getLineBottom(measured.lineCount-1)<=painted.size.height+1f)
                repeat(measured.lineCount) {line->
                    assertTrue("$value line $line fits its width",measured.getLineRight(line)<=painted.size.width+1f)
                    assertFalse("$value is not shortened",measured.isLineEllipsized(line))
                }
                assertEquals("$value is not covered",painted.size.height.toFloat(),painted.boundsInRoot.height,1f)
            }
            fun left(value:String)=text(value).fetchSemanticsNode().boundsInRoot.left
            val gutter=with(compose.density){20.dp.toPx()}
            val target=with(compose.density){48.dp.toPx()}
            val heading=layout("Recent searches")
            assertEquals("heading starts at the page gutter",gutter,left("Recent searches"),1f)
            queries.forEach {query->
                val item=layout(query)
                assertEquals("$query shares the heading edge",gutter,left(query),1f)
                assertTrue("$query is larger than its heading",item.layoutInput.style.fontSize.value>heading.layoutInput.style.fontSize.value)
                assertNotEquals("weight",heading.layoutInput.style.fontWeight,item.layoutInput.style.fontWeight)
                assertNotEquals("ink",heading.layoutInput.style.color,item.layoutInput.style.color)
                assertUnclipped(query)
            }
            assertUnclipped("Recent searches")
            // Newest first, touching, each closed by a painted rule.
            val rows=queries.reversed().map {compose.onNode(hasText(it) and hasClickAction() and !hasSetTextAction())}
            val bounds=rows.map {it.fetchSemanticsNode().boundsInRoot}
            assertEquals("no gap between searches",bounds[0].bottom,bounds[1].top,1f)
            bounds.forEach {assertTrue("48dp target",it.height>=target-1f)}
            if(scale==1f)rows.forEach {row->
                val pixels=row.captureToImage().toPixelMap()
                assertNotEquals("rule under search",pixels[pixels.width-4,pixels.height/2],pixels[pixels.width-4,pixels.height-1])
            }
            val clear=compose.onNodeWithContentDescription("Clear search history").fetchSemanticsNode().boundsInRoot
            val field=compose.onNodeWithContentDescription("Clear search").fetchSemanticsNode().boundsInRoot
            assertEquals("both X buttons share a column",field.center.x,clear.center.x,1f)

            compose.onNodeWithTag("discover-list").performScrollToNode(hasText("New releases"))
            compose.onNodeWithTag("discover-list").performScrollToNode(hasText("Radar fixture 01"))
            assertEquals("New releases shares the heading edge",gutter,left("New releases"),1f)
            assertUnclipped("New releases")
            captureListeningStage("discover-$name-both")
            compose.onNode(hasText("New releases") and isHeading()).assert(hasClickAction()).performClick()
            compose.onNodeWithContentDescription("Back to Discover").assertIsDisplayed()
        } finally {
            server.dispatcher=fallback
            compose.runOnIdle {app.graph.appearancePreferences.let {owner->owner.capture()?.let {owner.setChoice(it,Appearance.System){true}}}}
            app.graph.session.retire()
        }
    }
}
