package com.soundq.android

import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.dp
import androidx.test.platform.app.InstrumentationRegistry
import mockwebserver3.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean

/** Two rows from one search: each imports through its own session and shows its own outcome. */
class DiscoverRowImportJourneyTest {
    @get:Rule val compose=createAndroidComposeRule<MainActivity>()
    private val sessions=mapOf("alpha" to "123e4567-e89b-12d3-a456-426614174010","bravo" to "123e4567-e89b-12d3-a456-426614174011")
    private val decisions=mapOf("alpha" to "123e4567-e89b-12d3-a456-426614174020","bravo" to "123e4567-e89b-12d3-a456-426614174021")
    private val jobs=mapOf("alpha" to "123e4567-e89b-12d3-a456-426614174071","bravo" to "123e4567-e89b-12d3-a456-426614174072")
    private fun candidate(name:String)="""{"candidateId":"$name","provider":"youtube","sourceUrl":"https://youtu.be/$name","title":"Row $name","artist":"Synthetic artist","durationMs":180000,"downloadable":true,"playable":false}"""
    private fun reply(body:String,code:Int=200)=MockResponse.Builder().code(code).body(body).build()

    @Test fun eachRowFromOneSearchAddsAndKeepsItsOwnOutcomeWhileHeadingsShareTheRowEdge() {
        val app=InstrumentationRegistry.getInstrumentation().targetContext.applicationContext as SoundQApplication
        val server=ProductTransportFixture.server;val fallback=server.dispatcher
        val query="Row import fixture";val finished=AtomicBoolean();val chosen=CopyOnWriteArrayList<String>();val seen=CopyOnWriteArrayList<String>()
        server.dispatcher=object:Dispatcher() {
            override fun dispatch(request:RecordedRequest):MockResponse {
                val path=request.url.encodedPath
                seen.add("${request.method} $path")
                if(path=="/api/v1/discovery/search") {
                    val provider=checkNotNull(request.url.queryParameter("providers"))
                    if(provider!="youtube")return reply(emptyDiscoveryProvider(query,provider))
                    return reply("""{"query":"$query","results":[${candidate("alpha")},${candidate("bravo")}],"providers":[{"provider":"youtube","status":"ok"}],"selectionRequired":true,"selectionSessionId":"${sessions["alpha"]}","selectionExpiresAt":"2030-01-01T00:00:00Z"}""")
                }
                if(path=="/api/v1/discovery/resolve-url")return reply("""{"candidate":${candidate("bravo")},"selectionRequired":true,"selectionSessionId":"${sessions["bravo"]}","selectionExpiresAt":"2030-01-01T00:00:00Z"}""")
                if(path=="/api/v1/source-selections"&&request.method=="POST") {
                    val body=request.body!!.utf8()
                    val name=sessions.entries.single {it.value in body}.key
                    chosen.add(name)
                    return reply("""{"id":"${decisions[name]}","sessionId":"${sessions[name]}","selectedCandidateId":"$name","action":"selected","selectedCandidate":${candidate(name)}}""",201)
                }
                if(path=="/api/v1/queue/items"&&request.method=="POST") {
                    val body=request.body!!.utf8()
                    val name=decisions.entries.single {it.value in body}.key
                    return reply("""{"queue":{"items":[]},"downloadJobId":"${jobs[name]}","idempotent":false}""",202)
                }
                jobs.entries.firstOrNull {path=="/api/v1/downloads/${it.value}"}?.let {(name,id)->
                    val done=name=="alpha"&&finished.get()
                    return reply("""{"job_id":"$id","status":"${if(done)"complete" else "downloading"}","progress":${if(done)100 else 40},"track_id":${if(done)71 else null},"source_type":"youtube","created_at":"2026-11-14T12:00:00Z"}""")
                }
                return fallback.dispatch(request)
            }
        }
        fun shown(label:String)=compose.onAllNodesWithContentDescription(label,useUnmergedTree=true).fetchSemanticsNodes().isNotEmpty()
        fun add(name:String) {
            compose.onNodeWithContentDescription("Add to Library: Row $name").assertIsEnabled().performClick()
            compose.waitUntil(10000){compose.onAllNodesWithText("Import to Library").fetchSemanticsNodes().isNotEmpty()}
            compose.onNodeWithText("Import to Library").performScrollTo().performClick()
        }
        try {
            compose.signInThroughSettings("row-import@example.test","fixture-only-password"){app.graph.session.capture()!=null}
            compose.onAllNodesWithText("Discover").filterToOne(hasClickAction()).performClick()
            val editor=compose.onNodeWithContentDescription("Music search query")
            editor.performTextInput(query);editor.performImeAction()
            compose.waitUntil(10000){compose.onAllNodesWithText("Row bravo").fetchSemanticsNodes().isNotEmpty()}
            add("alpha")
            compose.waitUntil(10000){shown("Adding to Library: Row alpha")}
            captureListeningStage("row-import-active")
            compose.waitUntil(10000){compose.onAllNodes(hasContentDescription("Add to Library: Row bravo") and isEnabled()).fetchSemanticsNodes().isNotEmpty()}
            add("bravo")
            compose.waitUntil(10000){shown("Adding to Library: Row bravo")}
            assertEquals(listOf("alpha","bravo"),chosen.toList())
            finished.set(true)
            try {compose.waitUntil(20000){shown("Added to Library: Row alpha")}}
            catch(failure:ComposeTimeoutException) {
                captureListeningStage("row-import-stuck")
                throw AssertionError("rows=${app.graph.imports.rows.value} jobs=${app.graph.imports.jobs.value} batch=${app.graph.imports.progress.value} " +
                    "requests=${seen.takeLast(14)}",failure)
            }
            assertTrue(shown("Adding to Library: Row bravo"))
            captureListeningStage("row-import-complete")

            editor.performClick();editor.performTextClearance()
            compose.waitUntil(10000){compose.onAllNodesWithText("Recent searches").fetchSemanticsNodes().isNotEmpty()}
            captureListeningStage("row-import-headings")
            val root=compose.onRoot().fetchSemanticsNode().boundsInRoot
            fun text(value:String)=compose.onNode(hasText(value) and !hasSetTextAction() and
                SemanticsMatcher.keyIsDefined(SemanticsActions.GetTextLayoutResult),useUnmergedTree=true).fetchSemanticsNode().boundsInRoot
            val heading=text("Recent searches");val recent=text(query);val releases=text("New releases")
            val clear=compose.onNodeWithContentDescription("Clear search history").fetchSemanticsNode().boundsInRoot
            val field=compose.onNodeWithContentDescription("Clear search").fetchSemanticsNode().boundsInRoot
            assertEquals("text starts at the page gutter",with(compose.density){20.dp.toPx()},heading.left-root.left,1f)
            assertEquals("heading and recent row",recent.left,heading.left,1f)
            assertEquals("both headings",heading.left,releases.left,1f)
            assertEquals("clear reaches the edge",root.right,clear.right,1f)
            assertEquals("both X buttons share a column",field.center.x,clear.center.x,1f)
        } finally {server.dispatcher=fallback;app.graph.session.retire()}
    }
}
