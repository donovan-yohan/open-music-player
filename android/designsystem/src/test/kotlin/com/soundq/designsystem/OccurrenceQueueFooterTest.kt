package com.soundq.designsystem

import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.dp
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test

@org.junit.runner.RunWith(org.robolectric.RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk=[34],qualifiers="w400dp-h800dp")
@org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
class OccurrenceQueueFooterTest {
    @get:Rule val compose = createComposeRule()

    @Test fun heldDragStopsAtLastOccurrenceButListenersCanScrollThroughSuggestions() {
        var rows by mutableStateOf(List(6) { QueueRowVisual("id-$it", "Entry $it", "Artist", it == 0) })
        val moves = mutableListOf<QueueMoveIntent>()
        compose.setContent {
            SoundQTheme {
                Box(Modifier.size(320.dp, 260.dp)) {
                    SoundQOccurrenceQueue(rows, {}, { _, _ -> }, {}, Modifier.testTag("queue"), bounded = true,
                        onReorder = { move ->
                            moves.add(move)
                            rows = move.insertedOrder().map { id -> rows.single { it.occurrence == id } }
                            true
                        }, footer = { items(20) { Text("Suggestion $it", Modifier.height(64.dp)) } })
                }
            }
        }
        val queue = compose.onNodeWithTag("queue")
        val grip = compose.onNodeWithContentDescription("Reorder Entry 0")
        val distance = queue.fetchSemanticsNode().boundsInRoot.bottom - grip.fetchSemanticsNode().boundsInRoot.center.y
        compose.mainClock.autoAdvance = false
        grip.performTouchInput { down(center); moveBy(Offset(0f, distance - 1f)) }
        compose.mainClock.advanceTimeBy(1800)
        compose.onNodeWithContentDescription("Reorder Entry 5").assertIsDisplayed()
        assertTrue(moves.isEmpty())
        grip.performTouchInput { up() }
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()
        assertEquals("id-0", moves.single().occurrence)
        assertEquals(5, moves.single().to)
        assertEquals("id-0", rows.last().occurrence)
        queue.performScrollToIndex(rows.size + 19)
        compose.onNodeWithText("Suggestion 19").assertIsDisplayed()
    }
}
