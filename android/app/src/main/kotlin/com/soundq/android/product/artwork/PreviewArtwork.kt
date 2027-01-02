package com.soundq.android.product.artwork

import android.graphics.Bitmap
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.Dp
import com.soundq.android.data.discovery.CaaArtworkRead
import com.soundq.android.data.discovery.CaaArtworkRef
import com.soundq.android.data.discovery.SourceArtworkRead
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/** The last cover, so opening the full player does not fetch the same public image again. */
private val lastCover=AtomicReference<Pair<String,Bitmap>?>(null)

private class CoverRead(client:OkHttpClient,private val url:String):AutoCloseable {
    private val archived=CaaArtworkRef.of(url)
    private val archive=archived?.let {CaaArtworkRead.open(client)}
    private val source=if(archived==null)SourceArtworkRead(client) else null
    fun load(valid:()->Boolean):Bitmap? {
        val data=if(archived!=null)archive?.load(archived,valid) else source?.load(url,valid)
        return data?.let(::decodePlayerArtwork)?.also {lastCover.set(url to it)}
    }
    override fun close() {archive?.close();source?.close()}
}

/** A Discover song has no Library track, so its cover travels with the playing item. */
@Composable internal fun PreviewArtwork(client:OkHttpClient,url:String?,size:Dp,current:()->Boolean,modifier:Modifier=Modifier) {
    val pixels=remember(client,url){MutableStateFlow(lastCover.get()?.takeIf {it.first==url}?.second)}
    val mounted=remember(pixels){AtomicBoolean(true)}
    val reader=remember(pixels){if(url!=null&&pixels.value==null)CoverRead(client,url) else null}
    DisposableEffect(pixels){onDispose {mounted.set(false);reader?.close()}}
    LaunchedEffect(pixels) {
        if(reader!=null)withContext(Dispatchers.IO){reader.load(mounted::get)}?.let {pixels.value=it}
    }
    ArtworkPaint(pixels,{if(current())pixels.value else null},mounted,size,modifier)
}
