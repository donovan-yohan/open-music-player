package com.soundq.designsystem

import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.*
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.dp
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[34])
class SharedSeekRepairTest {
    @get:Rule val compose=createComposeRule()

    @Test fun heldKeyboardSeekPreviewsTheTimeBeforeRelease() {
        val seeks=mutableListOf<Long>()
        compose.setContent {SoundQTheme {Column {SoundQSeek(12_345,25_000,"current"){seeks+=it}}}}
        val rail=compose.onNodeWithContentDescription("Playback position")
        compose.onNodeWithText("0:12 / 0:25").assertIsDisplayed()
        rail.performSemanticsAction(SemanticsActions.RequestFocus){assertTrue(it())}
        rail.assertIsFocused().performKeyInput {keyDown(Key.MoveHome)}
        compose.onNodeWithText("0:00 / 0:25").assertIsDisplayed()
        compose.onNodeWithTag("playback-scrub-tooltip",useUnmergedTree=true).assertDoesNotExist()
        compose.runOnIdle {assertTrue(seeks.isEmpty())}
        rail.performKeyInput {keyUp(Key.MoveHome)}
        compose.onNodeWithText("0:12 / 0:25").assertIsDisplayed()
        compose.runOnIdle {assertEquals(listOf(0L),seeks)}
    }

    @Test fun verticalDragFromOffThumbRailScrollsWithoutSeekingAndFreshTapWorks() {
        val scroll = ScrollState(0)
        val seeks = mutableListOf<Long>()
        compose.setContent {
            SoundQTheme {
                Column(Modifier.height(240.dp).verticalScroll(scroll)) {
                    Spacer(Modifier.height(96.dp))
                    SoundQSeek(12_345L, 25_000L, "current", { seeks.add(it) })
                    Spacer(Modifier.height(360.dp))
                }
            }
        }
        val rail = compose.onNodeWithContentDescription("Playback position").assertIsDisplayed()
        compose.runOnIdle {
            assertEquals(0, scroll.value)
            assertTrue(scroll.maxValue > 0)
        }
        rail.performTouchInput {
            down(Offset(width * 0.25f, center.y))
            moveBy(Offset(0f, -72.dp.toPx()))
        }
        compose.runOnIdle {
            assertTrue("The parent must scroll while the rail contact is held", scroll.value > 0)
            assertTrue(seeks.isEmpty())
        }
        rail.performTouchInput {
            moveBy(Offset(40.dp.toPx(), 0f), delayMillis = 100L)
            advanceEventTime(100L)
            up()
        }
        compose.runOnIdle { assertTrue(seeks.isEmpty()) }
        rail.assertIsDisplayed().performTouchInput { click(center) }
        compose.runOnIdle { assertEquals(listOf(12_500L), seeks) }
    }

    @Test fun unknownDurationRetainsRealElapsedAndDoesNotClaimZeroTotalOrProgress() {
        val duration=mutableLongStateOf(0L);val position=mutableLongStateOf(65000L)
        val seeks=mutableListOf<Long>()
        compose.setContent {SoundQTheme {Column {SoundQSeek(position.longValue,duration.longValue,"same",{seeks.add(it)})}}}
        compose.onNodeWithText("1:05 / —").assertIsDisplayed()
        val slider=compose.onNodeWithContentDescription("Playback position")
        slider.assertIsNotEnabled().assert(SemanticsMatcher.expectValue(SemanticsProperties.StateDescription,"Duration unavailable"))
        slider.assert(SemanticsMatcher.expectValue(SemanticsProperties.ProgressBarRangeInfo,ProgressBarRangeInfo.Indeterminate))
        slider.performTouchInput {click()}
        compose.runOnIdle {assertTrue(seeks.isEmpty());duration.longValue=-1;position.longValue=66000}
        compose.onNodeWithText("1:06 / —").assertIsDisplayed()
        compose.runOnIdle {duration.longValue=120000}
        slider.assertIsEnabled().performSemanticsAction(SemanticsActions.SetProgress) {it(0.5f)}
        compose.runOnIdle {assertEquals(listOf(60000L),seeks)}
    }

    @Test fun losingDurationDuringHeldSeekRetiresDraftWithoutCommittingAZeroSeek() {
        val duration=mutableLongStateOf(100000L);val seeks=mutableListOf<Long>()
        compose.setContent {SoundQTheme {Column {SoundQSeek(12000,duration.longValue,"same",{seeks.add(it)})}}}
        val slider=compose.onNodeWithContentDescription("Playback position")
        slider.performTouchInput {down(center);moveTo(androidx.compose.ui.geometry.Offset(width*0.75f,center.y))}
        compose.runOnIdle {duration.longValue=0}
        slider.performTouchInput {up()}
        compose.onNodeWithText("0:12 / —").assertIsDisplayed()
        compose.runOnIdle {assertTrue(seeks.isEmpty());duration.longValue=100000}
        compose.onNodeWithText("0:12 / 1:40").assertIsDisplayed()
    }

    @Test fun canceledAndSecondFingerScrubsCannotCommitAndFreshTapWorks() {
        val seeks=mutableListOf<Long>()
        compose.setContent {SoundQTheme(reducedMotion=true) {Column {
            Spacer(Modifier.height(180.dp))
            SoundQSeek(12_345L,25_000L,"current",{seeks.add(it)})
        }}}
        val rail=compose.onNodeWithContentDescription("Playback position")
        val tooltip=compose.onNodeWithTag("playback-scrub-tooltip",useUnmergedTree=true)
        val lens=compose.onNodeWithTag("playback-scrub-lens",useUnmergedTree=true)
        lens.assertDoesNotExist()
        rail.performTouchInput {down(center);moveBy(Offset(0f,-155.dp.toPx()));moveBy(Offset(5.dp.toPx(),0f))}
        tooltip.assertIsDisplayed().assertTextEquals("0:12.350 / 0:25")
        lens.assertIsDisplayed()
        rail.performTouchInput {cancel()}
        tooltip.assertDoesNotExist()
        lens.assertDoesNotExist()
        compose.runOnIdle {assertTrue(seeks.isEmpty())}
        rail.performTouchInput {down(0,center);moveBy(Offset(0f,-155.dp.toPx()));moveBy(Offset(5.dp.toPx(),0f))}
        tooltip.assertIsDisplayed()
        rail.performTouchInput {down(1,Offset(width*.25f,center.y));up(1);up(0)}
        tooltip.assertDoesNotExist()
        lens.assertDoesNotExist()
        compose.runOnIdle {assertTrue(seeks.isEmpty())}
        rail.performTouchInput {click(center)}
        compose.runOnIdle {assertEquals(listOf(12_500L),seeks)}
    }
}
