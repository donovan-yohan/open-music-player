package com.soundq.android.data.taste

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.zip.ZipInputStream

// ZipInputStream alone silently accepts a missing central directory. Keep only
// bounded compressed bytes so library entries can also precede history logically.
internal class TakeoutZip : ByteArrayOutputStream() {
    private data class Member(val name: String, val local: Int, val packed: Int, val size: Int, val crc: Long)

    fun read(input: InputStream, current: () -> Boolean, document: (InputStream, String) -> Boolean) {
        readSelected(input, current, ::musicDocument, { documents, _, _ ->
            // JSON and HTML are alternative exports of the same history.
            if (documents.count { it.endsWith(".csv") } > 1 || documents.count { !it.endsWith(".csv") } > 1) {
                throw ConflictingTakeoutFiles()
            }
        }) { stream, name -> require(document(stream, name)) }
    }

    fun readSelected(
        input: InputStream,
        current: () -> Boolean,
        select: (String) -> String?,
        admit: (documents: List<String>, entries: Int, expanded: Int) -> Unit,
        document: (InputStream, String) -> Unit,
    ) {
        LimitedInput(input, 16 * MIB, current).copyTo(this)
        val members = directory(select)
        val documents = members.mapNotNull { select(it.name) }
        require(documents.isNotEmpty())
        admit(documents, members.size, members.sumOf { it.size })
        val discard = ByteArray(8192)
        for (member in members.sortedBy { !it.name.endsWith(".csv") }) {
            require(current())
            ZipInputStream(ByteArrayInputStream(buf, member.local, count - member.local)).use { zip ->
                val entry = requireNotNull(zip.nextEntry)
                require(entry.name.lowercase() == member.name)
                val bounded = LimitedInput(zip, member.size, current)
                val name = select(member.name)
                if (name != null) document(bounded, name)
                // Never ask closeEntry/nextEntry to drain an untrusted member.
                while (bounded.read(discard) >= 0) { /* discard */ }
                require(bounded.remaining == 0 && entry.crc == member.crc && entry.compressedSize == member.packed.toLong())
            }
        }
    }

    // A full Takeout can also include Drive files with the same names or column headers.
    private fun musicDocument(path: String): String? {
        val relative = path.removePrefix("takeout/")
        val document = when (relative.substringBefore('/')) {
            "youtube and youtube music", "youtube music", "youtube" -> relative.substringAfter('/')
            else -> relative
        }
        val name = document.substringAfterLast('/')
        val folder = document.substringBeforeLast('/', "")
        return when (name) {
            "library.csv", "music-library-songs.csv", "music library songs.csv" ->
                name.takeIf { folder in listOf("", "music-library-songs", "music library songs", "music", "music (library and uploads)") }
            "watch-history.json", "history.json", "watch-history.html" -> name.takeIf { folder == "" || folder == "history" }
            else -> null
        }
    }

    private fun directory(select: (String) -> String?): List<Member> {
        val data = ByteBuffer.wrap(buf, 0, count).order(ByteOrder.LITTLE_ENDIAN)
        fun short(at: Int) = data.getShort(at).toInt() and 0xffff
        fun int(at: Int) = data.getInt(at)
        val end = (count - 22 downTo maxOf(0, count - 22 - 65535)).first {
            int(it) == 0x06054b50 && it + 22 + short(it + 20) == count
        }
        val entries = short(end + 10)
        require(entries in 1..512 && int(end + 4) == 0 && short(end + 8) == entries)
        val start = int(end + 16)
        require(start in 0 until end && int(end + 12) == end - start)
        var cursor = start
        var local = 0
        var expanded = 0L
        val members = List(entries) {
            require(int(cursor) == 0x02014b50 && int(cursor + 42) == local && int(local) == 0x04034b50)
            val flags = short(cursor + 8)
            require(flags == short(local + 6) && short(cursor + 10) == short(local + 8) && short(cursor + 34) == 0)
            val length = short(cursor + 28)
            require(length in 1..1024 && length == short(local + 26))
            val name = buf.decodeToString(cursor + 46, cursor + 46 + length, throwOnInvalidSequence = true)
            require(name == buf.decodeToString(local + 30, local + 30 + length, throwOnInvalidSequence = true))
            require(!name.startsWith('/') && '\\' !in name && ".." !in name.split('/') && !name.any { it.isISOControl() })
            val packed = int(cursor + 20)
            val size = int(cursor + 24)
            expanded += size
            val path = name.lowercase()
            val limit = if (select(path) != null) DOCUMENT_LIMIT else 32 * MIB
            require(packed in 0..count && size in 0..limit && expanded <= 128 * MIB)
            val member = Member(path, local, packed, size, int(cursor + 16).toLong() and 0xffffffffL)
            local += 30 + length + short(local + 28) + packed
            if (flags and 8 != 0) local += if (int(local) == 0x08074b50) 16 else 12
            cursor += 46 + length + short(cursor + 30) + short(cursor + 32)
            member
        }
        require(local == start && cursor == end)
        return members
    }
}
