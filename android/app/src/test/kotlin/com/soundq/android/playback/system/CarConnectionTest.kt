package com.soundq.android.playback.system

import android.app.Application
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.database.MatrixCursor
import android.net.Uri
import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.CopyOnWriteArrayList

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],application=Application::class)
class CarConnectionTest {
    class Host:ContentProvider() {
        override fun onCreate()=true
        override fun query(uri:Uri,projection:Array<String>?,selection:String?,args:Array<String>?,sort:String?)=MatrixCursor(arrayOf(CarConnection.COLUMN)).apply {addRow(arrayOf(state))}
        override fun getType(uri:Uri):String?=null
        override fun insert(uri:Uri,values:ContentValues?):Uri?=null
        override fun update(uri:Uri,values:ContentValues?,selection:String?,args:Array<String>?)=0
        override fun delete(uri:Uri,selection:String?,args:Array<String>?)=0
        companion object {@Volatile var state=0}
    }
    private val app:Application get()=RuntimeEnvironment.getApplication()
    private fun observed(block:(List<Boolean>)->Unit) {
        val seen=CopyOnWriteArrayList<Boolean>();val scope=CoroutineScope(Dispatchers.Default)
        scope.launch {CarConnection.observe(app).collect {seen.add(it)}}
        try {block(seen)} finally {scope.cancel()}
    }
    private fun settle(expected:List<Boolean>,seen:List<Boolean>) {
        val until=System.nanoTime()+5_000_000_000
        while(seen!=expected && System.nanoTime()<until) {shadowOf(app.mainLooper).idle();Thread.sleep(5)}
        assertEquals(expected,seen)
    }
    @Test fun followsAndroidAutoConnectingAndDisconnecting() {
        Host.state=0
        Robolectric.setupContentProvider(Host::class.java,CarConnection.AUTHORITY)
        observed {seen->
            settle(listOf(false),seen)
            Host.state=2;app.sendBroadcast(Intent(CarConnection.UPDATED));settle(listOf(false,true),seen)
            Host.state=0;app.sendBroadcast(Intent(CarConnection.UPDATED));settle(listOf(false,true,false),seen)
        }
    }
    @Test fun aPhoneWithoutAndroidAutoIsNotInACar()=observed {settle(listOf(false),it)}
    @Test fun aCarsOwnSystemIsAlwaysACar() {
        shadowOf(app.packageManager).setSystemFeature(PackageManager.FEATURE_AUTOMOTIVE,true)
        observed {settle(listOf(true),it)}
    }
}
