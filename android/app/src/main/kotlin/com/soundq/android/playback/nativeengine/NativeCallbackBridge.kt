package com.soundq.android.playback.nativeengine

import com.soundq.android.data.DiscoveryPreviewInput

/** JNI is private to the dedicated control owner. Never call this object from UI/IO workers. */
internal object NativeCallbackBridge {
    init { System.loadLibrary("soundq_callback_android") }

    @JvmStatic external fun open(): Long
    @JvmStatic external fun load(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long): Boolean
    // Same assignment prepared and applied at an ordinary listening speed from its first window.
    @JvmStatic external fun loadSpeed(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean
    @JvmStatic external fun loadReader(handle: Long, deck: Int, reader: NativePcmReader, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean
    @JvmStatic external fun loadVerified(handle: Long, deck: Int, fd: Int, length: Long, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean
    @JvmStatic external fun loadGrowing(handle: Long, deck: Int, fd: Int, length: Long, input: NativePlaybackSource.Growing, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean
    @JvmStatic external fun loadPreview(handle: Long, deck: Int, input: DiscoveryPreviewInput, generation: Long): Boolean
    // Explicit paused recovery, independent of diagnostic state JSON.
    @JvmStatic external fun recoverOutput(handle: Long): Int
    // Operation 10 carries its listening-speed request token in eventNanos (admission only).
    @JvmStatic external fun control(handle: Long, operation: Int, deck: Int, value: Double, eventNanos: Long): Boolean
    @JvmStatic external fun seek(handle: Long, deck: Int, generation: Long, positionMs: Double): Long
    // Six longs/clip: globalStart, sourceIn, sourceOut, fadeIn, fadeOut,
    // full-source catalog duration (sourceOut==sourceDuration only), otherwise zero.
    @JvmStatic external fun prepareSchedule(handle: Long, revision: Long, paths: Array<String>, values: LongArray): Boolean
    // V2 retains six longs/clip and adds eight doubles/clip. Plain clips are
    // all-zero; explicit preserved clips carry the shared absolute BPM law.
    @JvmStatic external fun prepareScheduleV2(handle: Long, revision: Long, paths: Array<String>, values: LongArray, tempo: DoubleArray): Boolean
    @JvmStatic external fun arrangement(handle: Long, operation: Int, value: Long): Boolean
    @JvmStatic external fun state(handle: Long): String
    @JvmStatic external fun scratch(handle: Long, operation: Int, instance: Long, gesture: Long, eventNanos: Long, rate: Double): Boolean
    @JvmStatic external fun sync(handle: Long, incoming: Long, reference: Long, beats: Int, referenceBpm: Double, referenceAnchorMs: Double, referenceOriginMs: Double, incomingBpm: Double, incomingAnchorMs: Double, incomingOriginMs: Double): Boolean
    @JvmStatic external fun liveTempo(handle: Long, revision: Long, instance: Long, tag: Long, sourceBpm: Double, targetBpm: Double, glideFrames: Long, reservation: Long): Boolean
    @JvmStatic external fun reserveTempo(handle: Long, revision: Long, instance: Long, sourceBpm: Double, originBpm: Double): Long
    @JvmStatic external fun restoreTempo(handle: Long, reservation: Long, tag: Long): Boolean
    @JvmStatic external fun releaseTempo(handle: Long, reservation: Long): Boolean
    @JvmStatic external fun close(handle: Long): Boolean
    @JvmStatic external fun crossfade(handle: Long, outgoing: Int, outgoingGeneration: Long, incoming: Int, incomingGeneration: Long, milliseconds: Long): Boolean
    @JvmStatic external fun reserveNaturalHandoff(handle: Long): Long
    @JvmStatic external fun revokeNaturalHandoff(handle: Long, token: Long): Boolean
    @JvmStatic external fun armNaturalHandoff(handle: Long, token: Long, out: Int, og: Long, ot: Long, incoming: Int, ig: Long, it: Long): Boolean
}

internal enum class NativeOutputRecovery(val ready: Boolean) {
    Failed(false), Healthy(true), Reset(true), Unknown(false),
}

/** The only substituted boundary in Player tests, together with encoded source IO. */
internal interface NativeCallbackCalls {
    fun open(): Long
    fun load(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long): Boolean
    fun loadSpeed(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean = false
    fun loadReader(handle: Long, deck: Int, reader: NativePcmReader, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean = false
    fun loadVerified(handle: Long, deck: Int, fd: Int, length: Long, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean = false
    fun loadGrowing(handle: Long, deck: Int, input: NativePlaybackSource.Growing, identity: Long, generation: Long, positionMs: Long, speed: Double): Boolean = false
    fun loadPreview(handle: Long, deck: Int, input: DiscoveryPreviewInput, generation: Long): Boolean = false
    fun recoverOutput(handle: Long): NativeOutputRecovery
    fun control(handle: Long, operation: Int, deck: Int, value: Double, eventNanos: Long): Boolean
    fun seek(handle: Long, deck: Int, generation: Long, positionMs: Double): Long = 0
    fun prepareSchedule(handle: Long, revision: Long, paths: Array<String>, values: LongArray): Boolean = false
    fun prepareScheduleV2(handle: Long, revision: Long, paths: Array<String>, values: LongArray, tempo: DoubleArray): Boolean = false
    fun arrangement(handle: Long, operation: Int, value: Long): Boolean = false
    fun state(handle: Long): String
    fun scratch(handle: Long, operation: Int, instance: Long, gesture: Long, eventNanos: Long, rate: Double): Boolean = false
    fun sync(handle: Long, incoming: Long, reference: Long, beats: Int, referenceBpm: Double, referenceAnchorMs: Double, referenceOriginMs: Double, incomingBpm: Double, incomingAnchorMs: Double, incomingOriginMs: Double): Boolean = false
    fun liveTempo(handle: Long, revision: Long, instance: Long, tag: Long, sourceBpm: Double, targetBpm: Double, glideFrames: Long, reservation: Long): Boolean = false
    fun reserveTempo(handle: Long, revision: Long, instance: Long, sourceBpm: Double, originBpm: Double): Long = 0
    fun restoreTempo(handle: Long, reservation: Long, tag: Long): Boolean = false
    fun releaseTempo(handle: Long, reservation: Long): Boolean = false
    fun close(handle: Long): Boolean
    fun crossfade(handle: Long, outgoing: Int, outgoingGeneration: Long, incoming: Int, incomingGeneration: Long, milliseconds: Long): Boolean = false
    fun reserveNaturalHandoff(handle: Long): Long = 0
    fun revokeNaturalHandoff(handle: Long, token: Long): Boolean = false
    fun armNaturalHandoff(handle: Long, token: Long, out: Int, og: Long, ot: Long, incoming: Int, ig: Long, it: Long): Boolean = false
}

internal object JniNativeCallbackCalls : NativeCallbackCalls {
    override fun open() = NativeCallbackBridge.open()
    override fun load(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long) =
        NativeCallbackBridge.load(handle, deck, path, identity, generation, positionMs)
    override fun loadSpeed(handle: Long, deck: Int, path: String, identity: Long, generation: Long, positionMs: Long, speed: Double) =
        NativeCallbackBridge.loadSpeed(handle, deck, path, identity, generation, positionMs, speed)
    override fun loadReader(handle: Long, deck: Int, reader: NativePcmReader, identity: Long, generation: Long, positionMs: Long, speed: Double) =
        NativeCallbackBridge.loadReader(handle, deck, reader, identity, generation, positionMs, speed)
    override fun loadVerified(handle: Long, deck: Int, fd: Int, length: Long, identity: Long, generation: Long, positionMs: Long, speed: Double) =
        NativeCallbackBridge.loadVerified(handle, deck, fd, length, identity, generation, positionMs, speed)
    override fun loadGrowing(handle: Long, deck: Int, input: NativePlaybackSource.Growing, identity: Long, generation: Long, positionMs: Long, speed: Double) =
        NativeCallbackBridge.loadGrowing(handle, deck, input.descriptor, input.length, input, identity, generation, positionMs, speed)
    override fun loadPreview(handle: Long, deck: Int, input: DiscoveryPreviewInput, generation: Long) =
        NativeCallbackBridge.loadPreview(handle, deck, input, generation)
    override fun recoverOutput(handle: Long) = when (NativeCallbackBridge.recoverOutput(handle)) {
        0 -> NativeOutputRecovery.Failed
        1 -> NativeOutputRecovery.Healthy
        2 -> NativeOutputRecovery.Reset
        else -> NativeOutputRecovery.Unknown
    }
    override fun control(handle: Long, operation: Int, deck: Int, value: Double, eventNanos: Long) =
        NativeCallbackBridge.control(handle, operation, deck, value, eventNanos)
    override fun seek(handle: Long, deck: Int, generation: Long, positionMs: Double) =
        NativeCallbackBridge.seek(handle, deck, generation, positionMs)
    override fun prepareSchedule(handle: Long, revision: Long, paths: Array<String>, values: LongArray) = NativeCallbackBridge.prepareSchedule(handle, revision, paths, values)
    override fun prepareScheduleV2(handle: Long, revision: Long, paths: Array<String>, values: LongArray, tempo: DoubleArray) = NativeCallbackBridge.prepareScheduleV2(handle, revision, paths, values, tempo)
    override fun arrangement(handle: Long, operation: Int, value: Long) = NativeCallbackBridge.arrangement(handle, operation, value)
    override fun state(handle: Long) = NativeCallbackBridge.state(handle)
    override fun scratch(handle: Long, operation: Int, instance: Long, gesture: Long, eventNanos: Long, rate: Double) = NativeCallbackBridge.scratch(handle, operation, instance, gesture, eventNanos, rate)
    override fun sync(handle: Long, incoming: Long, reference: Long, beats: Int, referenceBpm: Double, referenceAnchorMs: Double, referenceOriginMs: Double, incomingBpm: Double, incomingAnchorMs: Double, incomingOriginMs: Double) = NativeCallbackBridge.sync(handle, incoming, reference, beats, referenceBpm, referenceAnchorMs, referenceOriginMs, incomingBpm, incomingAnchorMs, incomingOriginMs)
    override fun liveTempo(handle: Long, revision: Long, instance: Long, tag: Long, sourceBpm: Double, targetBpm: Double, glideFrames: Long, reservation: Long) = NativeCallbackBridge.liveTempo(handle, revision, instance, tag, sourceBpm, targetBpm, glideFrames, reservation)
    override fun reserveTempo(handle: Long, revision: Long, instance: Long, sourceBpm: Double, originBpm: Double) = NativeCallbackBridge.reserveTempo(handle, revision, instance, sourceBpm, originBpm)
    override fun restoreTempo(handle: Long, reservation: Long, tag: Long) = NativeCallbackBridge.restoreTempo(handle, reservation, tag)
    override fun releaseTempo(handle: Long, reservation: Long) = NativeCallbackBridge.releaseTempo(handle, reservation)
    override fun close(handle: Long) = NativeCallbackBridge.close(handle)
    override fun crossfade(handle: Long, outgoing: Int, outgoingGeneration: Long, incoming: Int, incomingGeneration: Long, milliseconds: Long) =
        NativeCallbackBridge.crossfade(handle, outgoing, outgoingGeneration, incoming, incomingGeneration, milliseconds)
    override fun reserveNaturalHandoff(handle: Long) = NativeCallbackBridge.reserveNaturalHandoff(handle)
    override fun revokeNaturalHandoff(handle: Long, token: Long) = NativeCallbackBridge.revokeNaturalHandoff(handle, token)
    override fun armNaturalHandoff(handle: Long, token: Long, out: Int, og: Long, ot: Long, incoming: Int, ig: Long, it: Long) =
        NativeCallbackBridge.armNaturalHandoff(handle, token, out, og, ot, incoming, ig, it)
}
