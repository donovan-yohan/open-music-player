package com.soundq.android.playback.system

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import androidx.core.content.ContextCompat
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.*

/** Whether a car screen is showing this device's media: Android Auto while connected, always on a car's own system.
 * Uses the public androidx.car.app connection contract, as Media3 does internally. */
internal object CarConnection {
    const val AUTHORITY="androidx.car.app.connection"
    const val UPDATED="androidx.car.app.connection.action.CAR_CONNECTION_UPDATED"
    const val COLUMN="CarConnectionState"
    fun observe(context:Context):Flow<Boolean> {
        if(context.packageManager.hasSystemFeature(PackageManager.FEATURE_AUTOMOTIVE))return flowOf(true)
        return callbackFlow {
            val receiver=object:BroadcastReceiver() {override fun onReceive(context:Context,intent:Intent) {trySend(Unit)}}
            ContextCompat.registerReceiver(context,receiver,IntentFilter(UPDATED),ContextCompat.RECEIVER_EXPORTED)
            trySend(Unit)
            awaitClose {context.unregisterReceiver(receiver)}
        // The broadcast can come from anyone, so it only prompts a fresh read of the provider.
        }.conflate().map {query(context)}.flowOn(Dispatchers.IO).distinctUntilChanged()
    }
    private fun query(context:Context):Boolean = try {
        context.contentResolver.query(Uri.parse("content://$AUTHORITY"),arrayOf(COLUMN),null,null,null)?.use {
            val column=it.getColumnIndex(COLUMN)
            column>=0 && it.moveToNext() && it.getInt(column)!=0
        } ?: false
    } catch(_:Exception) {false} // No Android Auto on this phone.
}
