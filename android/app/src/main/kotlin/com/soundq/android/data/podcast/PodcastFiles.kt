package com.soundq.android.data.podcast

import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.system.Os
import androidx.annotation.RequiresApi
import com.soundq.android.data.device.AndroidAudioAccess
import com.soundq.android.data.deviceaudio.ContentRevision
import com.soundq.android.data.deviceaudio.DeviceAudio
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.InputStream

/** A public phone original, not an account download. Neither title nor matching bytes alone establish identity. */
@Serializable
internal class EpisodeCopy(val key: String, val uri: String, val title: String, val show: String,
    val sha256: String, val length: Long) {
    val revision get() = ContentRevision(sha256, length)
    fun matches(row: DeviceAudio) = row.objectId.provider == "android-content" && row.objectId.objectId == key &&
        row.revision == revision && row.available
}

@RequiresApi(29)
internal fun episodeUri(raw: String): Uri? {
    val uri = Uri.parse(raw)
    val collection = MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    val id = uri.lastPathSegment?.toLongOrNull() ?: return null
    return uri.takeIf { id > 0 && it == ContentUris.withAppendedId(collection, id) }
}

// Persisted before the first byte, not inferred from a filename or a directory listing.
@Serializable
internal data class PendingWrite(val uri: String, val key: String, val generation: Long?, val added: Long, val name: String) {
    @RequiresApi(29)
    private fun ifOwned(context: Context, platform: AndroidAudioAccess,
        mutate: (Uri, String, Array<String>) -> Int): Boolean {
        val target = checkNotNull(episodeUri(uri))
        if (observe(context, platform, target) != this) return false
        val where = "${MediaStore.MediaColumns.IS_PENDING}=1 AND ${MediaStore.MediaColumns.OWNER_PACKAGE_NAME}=?" +
            " AND ${MediaStore.MediaColumns.RELATIVE_PATH}=? AND ${MediaStore.MediaColumns.DATE_ADDED}=?" +
            " AND ${MediaStore.MediaColumns.DISPLAY_NAME}=?" +
            if (Build.VERSION.SDK_INT >= 30) " AND ${MediaStore.MediaColumns.GENERATION_ADDED}=?" else ""
        val args = listOfNotNull(context.packageName, directory, added.toString(), name, generation?.toString())
        check(mutate(target, where, args.toTypedArray()) == 1)
        return true
    }

    @RequiresApi(29)
    fun discard(context: Context, platform: AndroidAudioAccess) = ifOwned(context, platform) { target, where, args ->
        context.contentResolver.delete(target, where, args)
    }

    @RequiresApi(29)
    fun publish(context: Context, platform: AndroidAudioAccess, admit: () -> Boolean) {
        check(ifOwned(context, platform) { target, where, args ->
            val values = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
            check(admit())
            context.contentResolver.update(target, values, where, args)
        })
    }

    companion object {
        const val directory = "Podcasts/SoundQ/"

        @RequiresApi(29)
        fun observe(context: Context, platform: AndroidAudioAccess, uri: Uri): PendingWrite? {
            val columns = arrayOf(MediaStore.MediaColumns.IS_PENDING, MediaStore.MediaColumns.OWNER_PACKAGE_NAME,
                MediaStore.MediaColumns.RELATIVE_PATH, MediaStore.MediaColumns.DATE_ADDED, MediaStore.MediaColumns.DISPLAY_NAME)
            return checkNotNull(context.contentResolver.query(uri, columns, null, null, null)).use { row ->
                if (!row.moveToFirst() || row.getInt(0) != 1 || row.getString(1) != context.packageName ||
                    row.getString(2) != directory) return@use null
                val (key, generation) = platform.insertedAudio(uri)
                PendingWrite(uri.toString(), key, generation, row.getLong(3), row.getString(4))
            }
        }
    }
}

/** Small, app-private receipts for public files. Load and commit on IO, never from a lazy row. */
internal class PodcastFiles(private val context: Context) {
    private val records by lazy { context.getSharedPreferences("podcast-files-v1", Context.MODE_PRIVATE) }
    private val mutable = MutableStateFlow<Map<String, EpisodeCopy>?>(null)
    val copies = mutable.asStateFlow()

    @Synchronized fun load(): Map<String, EpisodeCopy> {
        mutable.value?.let { return it }
        val saved = buildMap {
            for ((id, value) in records.all) {
                if (!id.matches(episodeId) || value !is String || value.length > 16_384) continue
                val receipt = runCatching { Json.decodeFromString<EpisodeCopy>(value) }.getOrNull() ?: continue
                if (!receipt.sha256.matches(episodeId) || receipt.length !in 1..MAX_EPISODE_BYTES ||
                    receipt.title.length !in 1..1024 || receipt.show.length !in 1..1024) continue
                put(id, receipt)
            }
        }
        mutable.value = saved
        return saved
    }

    @Synchronized fun record(id: String, copy: EpisodeCopy?) {
        val saved = load()
        val encoded = copy?.let { Json.encodeToString(it) }
        check(records.edit().putString(id, encoded).commit())
        mutable.value = if (copy == null) saved - id else saved + (id to copy)
    }

    fun begin(id: String, write: PendingWrite) {
        check(records.edit().putString("pending:$id", Json.encodeToString(write)).commit())
    }

    fun finish(id: String) {
        // The row itself is authoritative. A missed cleanup is safe to retry on startup.
        records.edit().remove("pending:$id").apply()
    }

    @RequiresApi(29)
    fun recover(platform: AndroidAudioAccess, id: String) {
        val raw = records.getString("pending:$id", null) ?: return
        val write = Json.decodeFromString<PendingWrite>(raw)
        if (write.discard(context, platform) && load()[id]?.key == write.key) record(id, null)
        finish(id)
    }

    @RequiresApi(29)
    fun recoverAbandoned(platform: AndroidAudioAccess) {
        for (key in records.all.keys) {
            val id = key.removePrefix("pending:")
            if (key != id && id.matches(episodeId)) {
                // An unavailable volume must neither erase the marker nor block other shows.
                try { recover(platform, id) } catch (_: Exception) { /* Retry before the next save. */ }
            }
        }
    }

    // A broken optional metadata receipt must not prevent a normal phone scan.
    fun byObject() = try { load().values.associateBy { it.key } } catch (_: RuntimeException) { emptyMap() }
}

/** Only the newly inserted pending row may be published or discarded. Never overwrite a named file. */
@RequiresApi(29)
internal class PendingEpisode(private val context: Context, private val platform: AndroidAudioAccess,
    private val episode: PodcastEpisode, private val files: PodcastFiles) {
    private val resolver = context.contentResolver
    private val uri = checkNotNull(resolver.insert(MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY),
        ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, episodeFileName(episode.title, episode.format))
            put(MediaStore.MediaColumns.MIME_TYPE, episode.format.mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, PendingWrite.directory)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }))
    private var staged: PendingWrite? = null

    fun write(input: InputStream, bytes: Long, current: () -> Boolean, progress: (Int) -> Unit): EpisodeCopy {
        val write = checkNotNull(PendingWrite.observe(context, platform, uri))
        staged = write
        files.begin(episode.id, write)
        check(current())
        val descriptor = checkNotNull(resolver.openFileDescriptor(uri, "w"))
        val revision = ParcelFileDescriptor.AutoCloseOutputStream(descriptor).use { out ->
            val disk = Os.fstatvfs(out.fd)
            require(disk.f_bavail * disk.f_frsize >= bytes + AndroidAudioAccess.DISK_RESERVE_BYTES)
            copyEpisode(input, bytes, out, current, progress).also { out.fd.sync() }
        }
        check(current())
        checkNotNull(resolver.openFileDescriptor(uri, "r")).use { file ->
            check(file.statSize == bytes)
            val extractor = MediaExtractor()
            try {
                extractor.setDataSource(file.fileDescriptor)
                check((0 until extractor.trackCount).any {
                    extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
                })
            } finally { extractor.release() }
        }
        return EpisodeCopy(write.key, uri.toString(), episode.title, episode.show, revision.sha256, revision.byteLength)
    }

    fun publish(admit: () -> Boolean) {
        checkNotNull(staged).publish(context, platform, admit)
        files.finish(episode.id)
    }

    fun discard(): Boolean {
        val write = staged ?: PendingWrite.observe(context, platform, uri) ?: return false
        val discarded = write.discard(context, platform)
        if (discarded) files.finish(episode.id)
        return discarded
    }
}
