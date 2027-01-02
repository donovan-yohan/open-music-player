package com.soundq.android

import android.view.accessibility.AccessibilityEvent
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import java.util.concurrent.CopyOnWriteArrayList

/** The toasts Android really showed for this app, as the system announces them. */
internal class ShownToasts:AutoCloseable {
    private val instrumentation=InstrumentationRegistry.getInstrumentation()
    private val shown=CopyOnWriteArrayList<String>()
    val texts:List<String> get()=shown
    init {
        val app=instrumentation.targetContext.packageName
        instrumentation.uiAutomation.setOnAccessibilityEventListener {event->
            if(event.eventType==AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED&&event.className?.toString()=="android.widget.Toast"&&event.packageName?.toString()==app) {
                val text=event.text.joinToString(" ")
                shown+=text;android.util.Log.i("SoundQShownToasts",text)
            }
        }
    }
    /** For a check that nothing was said: lets a toast already on its way arrive first. */
    fun settled():List<String> {instrumentation.uiAutomation.waitForIdle(300,3_000);return texts}
    override fun close() {instrumentation.uiAutomation.setOnAccessibilityEventListener(null)}
}

/** Where every tagged, labelled or readable part under this node is. Times and their text may change; places may not. */
internal fun SemanticsNode.places():Map<String,Rect> = buildMap {
    fun visit(node:SemanticsNode) {
        val name=node.config.getOrNull(SemanticsProperties.TestTag)
            ?: node.config.getOrNull(SemanticsProperties.ContentDescription)?.joinToString()
            ?: node.config.getOrNull(SemanticsProperties.Text)?.joinToString()
        if(name!=null)put(name,node.boundsInRoot)
        node.children.forEach(::visit)
    }
    visit(this@places)
}

/** A rail without a known length is spoken as one plain node, so its box is the row instead of the track. Its line is the same. */
internal fun samePlaces(why:String,before:Map<String,Rect>,after:Map<String,Rect>) {
    val rail="player-clock-progress"
    assertEquals(why,before-rail,after-rail)
    assertEquals(why,before.getValue(rail).center,after.getValue(rail).center)
}
