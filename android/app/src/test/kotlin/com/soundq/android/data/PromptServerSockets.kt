package com.soundq.android.data

import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import javax.net.ServerSocketFactory
import javax.net.SocketFactory

/**
 * MockWebServer sends headers and body separately. Linux holds the second write until the first is
 * acknowledged, which adds about 40 ms to each reply on a reused connection.
 */
internal object PromptServerSockets : ServerSocketFactory() {
    private class Prompt : ServerSocket() {
        override fun accept():Socket=super.accept().apply {tcpNoDelay=true}
        // MockWebServer turns this off for a new port. Closed connections would then block a restart on it.
        override fun setReuseAddress(on:Boolean)=super.setReuseAddress(true)
    }
    override fun createServerSocket():ServerSocket=Prompt()
    override fun createServerSocket(port:Int):ServerSocket=createServerSocket(port,50)
    override fun createServerSocket(port:Int,backlog:Int):ServerSocket=createServerSocket(port,backlog,null)
    override fun createServerSocket(port:Int,backlog:Int,address:InetAddress?):ServerSocket=
        Prompt().apply {bind(java.net.InetSocketAddress(address,port),backlog)}
}

/** The client half: a small request frame must not wait for the previous one to be acknowledged. */
internal object PromptSockets : SocketFactory() {
    private fun prompt(socket:Socket)=socket.apply {tcpNoDelay=true}
    override fun createSocket():Socket=prompt(Socket())
    override fun createSocket(host:String,port:Int):Socket=prompt(Socket(host,port))
    override fun createSocket(host:String,port:Int,local:InetAddress,localPort:Int):Socket=prompt(Socket(host,port,local,localPort))
    override fun createSocket(host:InetAddress,port:Int):Socket=prompt(Socket(host,port))
    override fun createSocket(host:InetAddress,port:Int,local:InetAddress,localPort:Int):Socket=prompt(Socket(host,port,local,localPort))
}
