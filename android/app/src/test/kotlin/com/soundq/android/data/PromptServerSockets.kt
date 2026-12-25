package com.soundq.android.data

import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import javax.net.ServerSocketFactory

/**
 * MockWebServer sends headers and body separately. Linux holds the second write until the first is
 * acknowledged, which adds about 40 ms to each reply on a reused connection.
 */
internal object PromptServerSockets : ServerSocketFactory() {
    private class Prompt : ServerSocket() {
        override fun accept():Socket=super.accept().apply {tcpNoDelay=true}
    }
    override fun createServerSocket():ServerSocket=Prompt()
    override fun createServerSocket(port:Int):ServerSocket=createServerSocket(port,50)
    override fun createServerSocket(port:Int,backlog:Int):ServerSocket=createServerSocket(port,backlog,null)
    override fun createServerSocket(port:Int,backlog:Int,address:InetAddress?):ServerSocket=
        Prompt().apply {bind(java.net.InetSocketAddress(address,port),backlog)}
}
