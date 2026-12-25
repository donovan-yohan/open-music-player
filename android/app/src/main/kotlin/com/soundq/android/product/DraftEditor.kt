package com.soundq.android.product

import androidx.compose.runtime.*
import androidx.compose.ui.text.input.TextFieldValue

/**
 * Text field state for a draft that a repository also keeps.
 *
 * Typing reaches the repository at once, but [draft] comes back through a flow and can be several letters
 * behind. Only a draft that still matches [current] came from somewhere else, such as Back or a recent search.
 */
@Composable internal fun rememberDraftEditor(owner:Any?,draft:String,current:()->String):MutableState<TextFieldValue> {
    val editor=remember(owner) {mutableStateOf(TextFieldValue(draft))}
    val latest by rememberUpdatedState(current)
    LaunchedEffect(editor,draft) {
        val text=latest()
        if(editor.value.text!=text)editor.value=TextFieldValue(text)
    }
    return editor
}
