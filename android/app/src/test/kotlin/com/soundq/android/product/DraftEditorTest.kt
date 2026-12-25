package com.soundq.android.product

import android.app.Application
import androidx.activity.ComponentActivity
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[34],application=Application::class)
class DraftEditorTest {
    @get:Rule val compose=createAndroidComposeRule<ComponentActivity>()
    /** What the repository holds, and what has reached the screen so far. */
    private var kept="";private var arrived by mutableStateOf("")
    private lateinit var editor:MutableState<TextFieldValue>

    private fun mount() {compose.setContent {editor=rememberDraftEditor(null,arrived) {kept}};compose.waitForIdle()}
    private fun type(text:String) {compose.runOnUiThread {editor.value=TextFieldValue(text,TextRange(text.length));kept=text}}
    private fun arrive(text:String) {compose.runOnUiThread {arrived=text};compose.waitForIdle()}

    @Test fun aDraftThatArrivesLateDoesNotUndoTyping() {
        mount()
        type("n");type("na");type("nat")
        arrive("n")
        assertEquals("nat",editor.value.text)
        type("nats")
        arrive("na");arrive("nats")
        assertEquals("nats",editor.value.text)
        assertEquals("the cursor stays after the last letter",TextRange(4),editor.value.selection)
    }

    @Test fun aDraftFromSomewhereElseReplacesTheText() {
        mount()
        type("natsuiro");arrive("natsuiro")
        kept="earlier search";arrive("earlier search")
        assertEquals("earlier search",editor.value.text)
        kept="";arrive("")
        assertEquals("",editor.value.text)
    }
}
