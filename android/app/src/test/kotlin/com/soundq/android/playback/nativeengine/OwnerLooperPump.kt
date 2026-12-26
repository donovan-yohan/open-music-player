package com.soundq.android.playback.nativeengine

import android.os.Looper
import java.time.Duration
import org.robolectric.Shadows.shadowOf

/**
 * Advances the owner thread. The owner reports its release and then quits its looper, on its own
 * thread, so a closing test can reach a looper that has just quit. Any other quit is a failure.
 */
internal fun NativeCallbackPlayer.pumpOwner(looper: Looper?, duration: Duration) {
    if (looper == null || nativeReleased.isDone) return
    try { shadowOf(looper).idleFor(duration) } catch (quit: IllegalStateException) {
        if (!nativeReleased.isDone) throw quit
    }
}
