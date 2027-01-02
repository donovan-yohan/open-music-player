package com.soundq.android.data.imports

import com.soundq.android.data.*
import kotlinx.serialization.json.*

internal object ImportJson {
    private fun string(body:JsonObject,key:String):String {
        val scalar=body[key] as? JsonPrimitive ?: error("scalar")
        require(scalar.isString)
        return scalar.content
    }
    private inline fun <T> decode(block:()->T):T = try {block()}catch(_:Exception){throw SafeFailure(SafeFailure.Reason.InvalidResponse)}
    private fun status(body:JsonObject)=ImportStatus.entries.single {it.wire==string(body,"status")}
    fun acknowledgement(body:JsonObject):ImportAcknowledgement=decode {
        ImportAcknowledgement(ImportJobId(string(body,"job_id")),status(body))
    }
    fun job(body:JsonObject,expected:ImportJobId?=null):ImportJob=decode {
        val id=ImportJobId(string(body,"job_id"));require(expected==null || id==expected)
        val progress=body.getValue("progress") as JsonPrimitive
        require(!progress.isString && progress.intOrNull in 0..100)
        val rawTrack=body["track_id"]
        val track=if(rawTrack==null || rawTrack==JsonNull)null else {
            val n=rawTrack as JsonPrimitive;require(!n.isString);TrackId(n.long)
        }
        val provider=string(body,"source_type");require(provider in listOf("youtube","soundcloud"))
        val created=java.time.Instant.parse(string(body,"created_at"))
        val (_,completed)=listOf("started_at","completed_at").map {key->if(body[key]!=null && body[key]!=JsonNull)java.time.Instant.parse(string(body,key)) else null}
        // Source URL and server error deliberately never enter presentation or diagnostic models. A picked upload's
        // address is kept only to ask for the same one again.
        ImportJob(id,status(body),progress.int,track,provider,created,(body["recording"] as? JsonObject)?.let {recording(it,body)},completed)
    }
    /** A song that cannot be read is no song. The job itself still counts. */
    private fun recording(song:JsonObject,job:JsonObject):ImportedRecording? {
        fun text(from:JsonObject,key:String)=(from[key] as? JsonPrimitive)?.takeIf {it.isString}?.content?.takeIf {it.isNotBlank()&&it.length<=4096}
        val mbid=text(song,"mbid")?.takeIf {runCatching {com.soundq.android.data.catalog.RecordingMbid(it)}.isSuccess} ?: return null
        return ImportedRecording(mbid,text(song,"title") ?: return null,text(song,"artist").orEmpty(),text(song,"album").orEmpty(),text(song,"editionMbid"),text(song,"coverArtUrl"),
            (song["durationMs"] as? JsonPrimitive)?.takeIf {!it.isString}?.longOrNull?.takeIf {it>0},
            text(job,"url")?.takeIf {text(song,"chosen")=="listener"}?.let(ImportSource::parse))
    }
    fun recent(body:JsonObject):List<ImportJob> = decode {
        val jobs=body.getValue("jobs").jsonArray.map {job(it.jsonObject)}
        require(jobs.map {it.id}.distinct().size==jobs.size)
        jobs
    }
}
