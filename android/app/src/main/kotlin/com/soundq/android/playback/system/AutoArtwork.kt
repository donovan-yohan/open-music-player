package com.soundq.android.playback.system

import android.content.ContentProvider
import android.content.ContentValues
import android.graphics.Bitmap
import android.net.Uri
import android.os.ParcelFileDescriptor
import com.soundq.android.SoundQApplication
import com.soundq.android.data.*
import java.io.ByteArrayOutputStream
import java.io.FileNotFoundException
import java.util.UUID
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit

/** Cars load covers, in lists and while playing, only from content URIs. Each one is an unguessable, process-lifetime name for a
 * single cover that was already listed to an admitted client; it never carries the signed source URL. */
internal class AutoArtwork(private val session:AccountSession,private val authority:String,private val load:(AccountScope,Uri)->Bitmap) {
    companion object {
        const val MAX_SIDE=320
        private const val MAX_COVERS=2_000
        private const val MAX_READS=3
        private const val MAX_RECENT=8
    }
    private class Cover(val scope:AccountScope,val url:String)
    private val covers=object:LinkedHashMap<String,Cover>(64,0.75f,true) {
        override fun removeEldestEntry(eldest:MutableMap.MutableEntry<String,Cover>)=(size>MAX_COVERS).also {if(it)names.remove(eldest.value.url,eldest.key)}
    }
    private val names=HashMap<String,String>()
    private val reads=Semaphore(MAX_READS)
    /** Small finished covers. The phone's own media controls open the playing song's cover again on every change. */
    private val recent=object:LinkedHashMap<String,ByteArray>(MAX_RECENT,0.75f,true) {
        override fun removeEldestEntry(eldest:MutableMap.MutableEntry<String,ByteArray>)=size>MAX_RECENT
    }
    fun uri(scope:AccountScope,url:String?):Uri? {
        if(url==null || !SoundQApi.safeMediaUrl(url) || !session.remoteCurrent(scope))return null
        // One name per cover, so a queue rebuilt with the same songs keeps the same metadata.
        val name=synchronized(covers) {
            names[url]?.takeIf {covers[it]?.scope?.let {held->held.owner===scope.owner && held.epoch==scope.epoch}==true}
                ?: UUID.randomUUID().toString().also {covers[it]=Cover(scope,url);names[url]=it}
        }
        return Uri.Builder().scheme("content").authority(authority).appendPath(name).build()
    }
    /** The source behind one of these names, for this process's own loader. */
    fun source(uri:Uri):Uri? = if(uri.scheme!="content" || uri.authority!=authority)null
        else uri.lastPathSegment?.let {synchronized(covers) {covers[it]}}?.let {Uri.parse(it.url)}
    /** Blocking. Null for an unknown, retired or unreadable cover. */
    fun jpeg(name:String):ByteArray? {
        val cover=synchronized(covers) {covers[name]} ?: return null
        if(!session.remoteCurrent(cover.scope)) {synchronized(covers) {covers.remove(name);recent.remove(name)};return null}
        // Everyone asking for one cover at once shares one read.
        return synchronized(cover) {synchronized(covers) {recent[name]} ?: read(cover)?.also {bytes->synchronized(covers) {
            recent.keys.removeAll {covers[it]?.scope?.let(session::remoteCurrent)!=true};recent[name]=bytes
        }}}
    }
    private fun read(cover:Cover):ByteArray? {
        if(!reads.tryAcquire(15,TimeUnit.SECONDS))return null
        try {
            val image=load(cover.scope,Uri.parse(cover.url))
            val side=maxOf(image.width,image.height)
            val scaled=if(side<=MAX_SIDE)image else Bitmap.createScaledBitmap(image,
                (image.width*MAX_SIDE/side).coerceAtLeast(1),(image.height*MAX_SIDE/side).coerceAtLeast(1),true)
            val bytes=ByteArrayOutputStream().also {scaled.compress(Bitmap.CompressFormat.JPEG,85,it)}.toByteArray()
            return bytes.takeIf {session.remoteCurrent(cover.scope)}
        } catch(_:Exception) {return null} finally {reads.release()}
    }
}

/** Read-only and cover-only. Exported because the car host runs in another process. */
class AutoArtworkProvider:ContentProvider() {
    override fun onCreate()=true
    override fun openFile(uri:Uri,mode:String):ParcelFileDescriptor {
        if(mode!="r")throw SecurityException("Covers are read-only")
        // Providers are published before Application.onCreate; no cover has been listed by then.
        val covers=runCatching {(requireNotNull(context).applicationContext as SoundQApplication).graph.autoArtwork}.getOrNull()
        val bytes=uri.pathSegments.singleOrNull()?.let {covers?.jpeg(it)} ?: throw FileNotFoundException()
        return openPipeHelper(uri,"image/jpeg",null,bytes) {output,_,_,_,data->
            // The car may close its end before reading everything.
            try {ParcelFileDescriptor.AutoCloseOutputStream(output).use {it.write(data)}}catch(_:java.io.IOException){}
        }
    }
    override fun getType(uri:Uri)="image/jpeg"
    override fun query(uri:Uri,projection:Array<String>?,selection:String?,selectionArgs:Array<String>?,sortOrder:String?)=null
    override fun insert(uri:Uri,values:ContentValues?)=null
    override fun update(uri:Uri,values:ContentValues?,selection:String?,selectionArgs:Array<String>?)=0
    override fun delete(uri:Uri,selection:String?,selectionArgs:Array<String>?)=0
}
