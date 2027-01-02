import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart';

import '../../models/mix_plan.dart';
import '../../models/stem_edits.dart';
import '../../models/timeline_clip.dart';
import '../../models/track_analysis.dart';
import '../engine/gain_envelope.dart';
import '../engine/tempo_automation.dart';
import '../engine/timeline_model.dart';
import 'playback_media_item_source.dart';

const int mixSessionSchemaVersion = 2;
const int _wholeSecondDurationToleranceMs = 999;

/// Versioned canonical clip/session state for queue, playlist, and timeline
/// playback. Signed URLs stay on [MediaItem]; this carries durable edit data.
class MixSession {
  const MixSession({
    required this.sessionId,
    required this.clips,
    this.schemaVersion = mixSessionSchemaVersion,
    this.continuationAllowed = true,
    this.nextClipOrdinal = 0,
    this.transitionSnapMode = BeatSnapMode.downbeat,
    this.defaultCrossfadeMs = 0,
    bool adoptLegacyDefaultCrossfade = false,
    Set<String> deferredDefaultTransitionClipIds = const {},
    Set<String> explicitPlacementClipIds = const {},
  })  : _adoptLegacyDefaultCrossfade = adoptLegacyDefaultCrossfade,
        _deferredDefaultTransitionClipIds = deferredDefaultTransitionClipIds,
        _explicitPlacementClipIds = explicitPlacementClipIds;

  factory MixSession.empty({
    String sessionId = 'session_0',
    BeatSnapMode transitionSnapMode = BeatSnapMode.downbeat,
    int defaultCrossfadeMs = 0,
  }) =>
      MixSession(
        sessionId: sessionId,
        clips: const [],
        transitionSnapMode: transitionSnapMode,
        defaultCrossfadeMs: math.max(0, defaultCrossfadeMs),
      );

  factory MixSession.fromQueue({
    required String sessionId,
    required List<MediaItem> queue,
    BeatSnapMode transitionSnapMode = BeatSnapMode.downbeat,
    int defaultCrossfadeMs = 0,
  }) {
    final normalizedDefaultCrossfadeMs = math.max(0, defaultCrossfadeMs);
    final clips = <MixSessionClip>[];
    for (var i = 0; i < queue.length; i++) {
      final previous = clips.isEmpty ? null : clips.last;
      final clip = MixSessionClip.fromMediaItem(
        sessionId: sessionId,
        ordinal: i,
        item: queue[i],
        timelineStartMs: 0,
        // Only the existing opt-in analyzed snap path requests a runtime lock.
        // Plain queue conversion and missing saved intent remain volume-only.
        tempoPolicy: normalizedDefaultCrossfadeMs > 0 &&
                transitionSnapMode != BeatSnapMode.free &&
                hasConstantTempoLockGrid(_tempoForMediaItem(queue[i]))
            ? TempoPolicy.constantTempoLock
            : TempoPolicy.volumeOnly,
      );
      clips.add(_reflowClipAfter(
          previous, clip, transitionSnapMode, normalizedDefaultCrossfadeMs));
    }
    return MixSession(
      sessionId: sessionId,
      clips: List.unmodifiable(clips),
      nextClipOrdinal: clips.length,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: normalizedDefaultCrossfadeMs,
    );
  }

  /// Projects a persisted plan into the canonical queue session used by
  /// [QueueTimelineController]. The queue must already be ordered by plan clip,
  /// which keeps duplicate track occurrences unambiguous.
  factory MixSession.fromMixPlan({
    required MixPlan plan,
    required List<MediaItem> queue,
  }) {
    if (plan.clips.length != queue.length) {
      throw FormatException(
        'Mix plan clip count (${plan.clips.length}) does not match the resolved '
        'queue (${queue.length}).',
      );
    }

    final clips = <MixSessionClip>[];
    final clipIds = <String>{};
    final queueItemIds = <String>{};
    for (var index = 0; index < plan.clips.length; index++) {
      final planClip = plan.clips[index];
      final item = queue[index];
      if (planClip.trackId != item.id) {
        throw FormatException(
          'Mix plan clip ${planClip.clipId} targets track '
          '${planClip.trackId}, but queue item $index is ${item.id}.',
        );
      }
      if (!clipIds.add(planClip.clipId) ||
          !queueItemIds.add(planClip.queueItemId)) {
        throw const FormatException(
          'Mix plan clip and queue-item IDs must be unique.',
        );
      }
      if (planClip.sourceStartMs < 0 ||
          planClip.sourceEndMs <= planClip.sourceStartMs ||
          planClip.timelineStartMs < 0 ||
          !planClip.gainDb.isFinite ||
          (planClip.fadeInMs ?? 0) < 0 ||
          (planClip.fadeOutMs ?? 0) < 0) {
        throw FormatException('Mix plan clip ${planClip.clipId} is invalid.');
      }
      final itemDurationMs = item.duration?.inMilliseconds ?? 0;
      // Playback payloads carry whole-second duration, while plans retain
      // millisecond precision. Anything beyond that rounding window is stale.
      if (itemDurationMs > 0 &&
          planClip.sourceEndMs >
              itemDurationMs + _wholeSecondDurationToleranceMs) {
        throw FormatException(
          'Mix plan clip ${planClip.clipId} exceeds track ${item.id}.',
        );
      }
      final sourceDurationMs = math.max(
        itemDurationMs,
        planClip.sourceEndMs,
      );
      final placement = TimelineClip.clamped(
        id: planClip.clipId,
        trackId: item.id,
        sourceDurationMs: sourceDurationMs,
        sourceStartMs: planClip.sourceStartMs,
        sourceEndMs: planClip.sourceEndMs,
        timelineStartMs: planClip.timelineStartMs,
      );
      clips.add(
        MixSessionClip(
          clipId: placement.id,
          queueItemId: planClip.queueItemId,
          trackId: placement.trackId,
          sourceDurationMs: placement.sourceDurationMs,
          sourceStartMs: placement.sourceStartMs,
          sourceEndMs: placement.sourceEndMs,
          timelineStartMs: placement.timelineStartMs,
          gainDb: planClip.gainDb,
          fadeInMs: planClip.fadeInMs,
          fadeOutMs: planClip.fadeOutMs,
          pitchMode: planClip.pitchMode,
          tempoPolicy: planClip.tempoPolicy,
          stemEdits: planClip.stemEdits,
          tempo: _tempoForMediaItem(item),
          analysisRef: _analysisRefForMediaItem(item),
          analysisVersion: _analysisVersionForMediaItem(item),
        ),
      );
    }

    return MixSession(
      sessionId: 'mix_plan_${plan.id}_v${plan.version}',
      continuationAllowed: false,
      clips: List.unmodifiable(clips),
      nextClipOrdinal: clips.length,
      transitionSnapMode: BeatSnapMode.free,
      explicitPlacementClipIds: {for (final clip in clips) clip.clipId},
    );
  }

  factory MixSession.fromJson(Map<String, dynamic> json) {
    final rawSessionId = (json['sessionId'] as String?)?.trim();
    final schemaVersion =
        (json['schemaVersion'] as num?)?.toInt() ?? mixSessionSchemaVersion;
    final rawClips = json['clips'];
    final clips = <MixSessionClip>[];
    if (rawClips is List) {
      for (final rawClip in rawClips) {
        if (rawClip is Map) {
          final clip = MixSessionClip.tryFromJson(
            Map<String, dynamic>.from(rawClip),
            readExplicitFades: schemaVersion >= 2,
          );
          if (clip != null) clips.add(clip);
        }
      }
    }
    final clipIds = {for (final clip in clips) clip.clipId};
    final rawExplicitPlacementClipIds = json['explicitPlacementClipIds'];
    final explicitPlacementClipIds =
        schemaVersion >= 2 && rawExplicitPlacementClipIds is List
            ? {
                for (final value in rawExplicitPlacementClipIds)
                  if (value is String && clipIds.contains(value)) value,
              }
            : const <String>{};

    return MixSession(
      sessionId: rawSessionId?.isNotEmpty == true ? rawSessionId! : 'session_0',
      continuationAllowed: json['continuationAllowed'] as bool? ??
          !(rawSessionId?.startsWith('mix_plan_') ?? false),
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(clips),
      nextClipOrdinal: math.max(
        (json['nextClipOrdinal'] as num?)?.toInt() ?? clips.length,
        _nextOrdinalAfter(clips),
      ),
      transitionSnapMode: parseBeatSnapMode(json['transitionSnapMode']),
      defaultCrossfadeMs: math.max(
        0,
        (json['defaultCrossfadeMs'] as num?)?.toInt() ?? 0,
      ),
      adoptLegacyDefaultCrossfade:
          schemaVersion == 1 && !json.containsKey('defaultCrossfadeMs'),
      explicitPlacementClipIds: explicitPlacementClipIds,
    );
  }

  final bool continuationAllowed;
  final int schemaVersion;
  final String sessionId;
  final List<MixSessionClip> clips;
  final int nextClipOrdinal;
  final BeatSnapMode transitionSnapMode;
  final int defaultCrossfadeMs;
  final bool _adoptLegacyDefaultCrossfade;
  final Set<String> _deferredDefaultTransitionClipIds;
  final Set<String> _explicitPlacementClipIds;

  bool get isEmpty => clips.isEmpty;
  bool get hasExplicitPlacements => _explicitPlacementClipIds.isNotEmpty;
  bool get hasProvisionalQueueGeometry =>
      clips.any((clip) => clip.hasProvisionalGeometry);
  bool get hasPendingLegacyDefaultCrossfadeAdoption =>
      _adoptLegacyDefaultCrossfade;

  /// Records the configured default without moving legacy placements.
  ///
  /// Active restore callers use this to defer schema-v1 butt-joint adoption
  /// until playback is idle.
  MixSession deferLegacyDefaultCrossfadeMs(int value) {
    if (!_adoptLegacyDefaultCrossfade) {
      return withDefaultCrossfadeMs(value);
    }
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: clips,
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: math.max(0, value),
      adoptLegacyDefaultCrossfade: true,
      deferredDefaultTransitionClipIds: _deferredDefaultTransitionClipIds,
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  MixSession adoptDeferredLegacyDefaultCrossfade() {
    if (!_adoptLegacyDefaultCrossfade) return this;
    final reflowed = _reflowDefaultTransitions(
      clips,
      startIndex: 0,
      snapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      preserveEditedPlacements: true,
      wasAutoManagedPlacement: (index) =>
          !_explicitPlacementClipIds.contains(clips[index].clipId) &&
          (_deferredDefaultTransitionClipIds.contains(clips[index].clipId) ||
              _isButtJointPlacement(clips, index) ||
              _wasAutoManagedPlacement(
                clips,
                index,
                snapMode: transitionSnapMode,
                defaultCrossfadeMs: defaultCrossfadeMs,
              )),
    );
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(reflowed),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      deferredDefaultTransitionClipIds: _deferredDefaultTransitionClipIds,
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  /// A marked extent lost on fresh source resolution is not legacy rounding.
  /// Only a plain saved layout can shrink and shift its sequential suffix
  /// without guessing authored geometry or selecting a different occurrence.
  MixSession? restorePlaylistDurationDowngrade(
    List<MediaItem> items,
    Map<int, int> priorDurations, {
    required int selectedIndex,
    required int localPositionMs,
  }) {
    if (!continuationAllowed ||
        defaultCrossfadeMs != 0 ||
        _adoptLegacyDefaultCrossfade ||
        _explicitPlacementClipIds.isNotEmpty ||
        _deferredDefaultTransitionClipIds.isNotEmpty ||
        items.length != clips.length ||
        selectedIndex < 0 ||
        selectedIndex >= clips.length) {
      return null;
    }
    if (localPositionMs < 0 ||
        localPositionMs >= clips[selectedIndex].selectedDurationMs) {
      return null;
    }
    final next = <MixSessionClip>[];
    final clipIds = <String>{}, occurrenceIds = <String>{};
    var oldStart = 0, newStart = 0;
    for (final (index, clip) in clips.indexed) {
      final priorMs = priorDurations[index];
      final nextMs = priorMs == null
          ? clip.sourceDurationMs
          : items[index].duration?.inMilliseconds ?? 0;
      if (clip.trackId != items[index].id ||
          !clipIds.add(clip.clipId) ||
          !occurrenceIds.add(clip.queueItemId) ||
          clip.timelineStartMs != oldStart ||
          clip.sourceStartMs != 0 ||
          clip.sourceEndMs != clip.sourceDurationMs ||
          clip.gainDb != 0 ||
          clip.fadeInMs != null ||
          clip.fadeOutMs != null ||
          clip.playbackRate != 1 ||
          clip.pitchMode != pitchModePreserve ||
          clip.tempoPolicy != TempoPolicy.volumeOnly ||
          clip.stemEdits != null ||
          nextMs <= 0 ||
          (priorMs != null &&
              (clip.sourceDurationMs != priorMs || nextMs >= priorMs)) ||
          (index == selectedIndex && localPositionMs >= nextMs)) {
        return null;
      }
      next.add(clip.withPlacement(TimelineClip.clamped(
        id: clip.clipId,
        trackId: clip.trackId,
        sourceDurationMs: nextMs,
        sourceStartMs: 0,
        sourceEndMs: nextMs,
        timelineStartMs: newStart,
      )));
      oldStart = clip.timelineEndMs;
      newStart += nextMs;
    }
    return MixSession(
      sessionId: sessionId,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(next),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
    );
  }

  /// Called only after the compiled model and canonical order prove plain
  /// full-source placements. The corrected row keeps both occurrence IDs;
  /// later rows inherit only the change in its length.
  MixSession withMeasuredPlainExtent(int index, int durationMs) {
    final clip = clips[index];
    final delta = durationMs - clip.sourceDurationMs;
    return MixSession(
      sessionId: sessionId,
      schemaVersion: schemaVersion,
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      clips: List.unmodifiable([
        ...clips.take(index),
        clip.withPlacement(
            TimelineClip.clamped(
              id: clip.clipId,
              trackId: clip.trackId,
              sourceDurationMs: durationMs,
              sourceStartMs: 0,
              sourceEndMs: durationMs,
              timelineStartMs: clip.timelineStartMs,
            ),
            provisionalSourceExtent: true),
        for (final later in clips.skip(index + 1))
          later.withPlacement(
              later.placement
                  .withTimelineStartMs(later.timelineStartMs + delta),
              provisionalTimelineStart: true),
      ]),
    );
  }

  MixSession normalizedForQueue(List<MediaItem> queue,
      {int? replacedSourceIndex,
      Set<int> replacedSourceIndices = const {},
      bool newCopies = false,
      bool reflowTempoChanges = true}) {
    var cursorMs = 0;
    var nextOrdinal = nextClipOrdinal;
    final normalized = <MixSessionClip>[];
    int? firstNewIndex;
    int? firstTempoChangedIndex;

    for (var i = 0; i < queue.length; i++) {
      final existing = i < clips.length ? clips[i] : null;
      final item = queue[i];
      final sourceReplaced =
          i == replacedSourceIndex || replacedSourceIndices.contains(i);
      final clip = existing == null
          ? MixSessionClip.fromMediaItem(
              sessionId: sessionId,
              ordinal: nextOrdinal++,
              item: item,
              timelineStartMs: cursorMs,
            )
          : existing.reconciledWithMediaItem(item,
              retainPreviousAnalysis: !sourceReplaced,
              newCopy: newCopies && sourceReplaced);
      if (existing == null) firstNewIndex ??= i;
      // A descriptor replacement invalidates derived knowledge only. It is
      // not a new tempo edit and must not reflow the Queue's placements.
      if (!sourceReplaced && existing != null && clip.tempo != existing.tempo) {
        firstTempoChangedIndex ??= i;
      }
      normalized.add(clip);
      cursorMs = clip.timelineEndMs;
    }

    final reflowedIndices = <int>{};
    final reflowed = firstNewIndex != null
        ? _reflowDefaultTransitions(
            normalized,
            startIndex: firstNewIndex,
            snapMode: transitionSnapMode,
            defaultCrossfadeMs: defaultCrossfadeMs,
            onReflowed: reflowedIndices.add,
          )
        : !reflowTempoChanges || firstTempoChangedIndex == null
            ? normalized
            : _reflowDefaultTransitions(
                normalized,
                startIndex: firstTempoChangedIndex,
                snapMode: transitionSnapMode,
                defaultCrossfadeMs: defaultCrossfadeMs,
                preserveEditedPlacements: true,
                wasAutoManagedPlacement: (index) =>
                    !_explicitPlacementClipIds.contains(clips[index].clipId) &&
                    (_deferredDefaultTransitionClipIds
                            .contains(clips[index].clipId) ||
                        _wasAutoManagedPlacement(
                          clips,
                          index,
                          snapMode: transitionSnapMode,
                          defaultCrossfadeMs: defaultCrossfadeMs,
                        )),
                onReflowed: reflowedIndices.add,
              );
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(reflowed),
      nextClipOrdinal: math.max(nextOrdinal, _nextOrdinalAfter(reflowed)),
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: {
        for (var index = 0; index < normalized.length; index++)
          if ((firstNewIndex == null || index < firstNewIndex) &&
              !reflowedIndices.contains(index) &&
              _deferredDefaultTransitionClipIds
                  .contains(normalized[index].clipId))
            normalized[index].clipId,
      },
      explicitPlacementClipIds: {
        for (final clip in normalized)
          if (_explicitPlacementClipIds.contains(clip.clipId)) clip.clipId,
      },
    );
  }

  /// This session with only the [rows] that [items] are for, and with another
  /// copy of the same song in the items [copies]. Rows keep their identity, and
  /// the ones that simply follow a change close up to it. [playOrder] is the
  /// order of the items, where that is not their own.
  MixSession withPlayable(List<MediaItem> items, List<int> rows,
      {required Set<int> copies, List<int>? playOrder}) {
    final kept = rows.toSet();
    if (kept.length < clips.length) {
      var left = this;
      for (var row = clips.length - 1; row >= 0; row--) {
        if (!kept.contains(row)) left = left.removeAt(row);
      }
      if (playOrder != null) left = left.reflowedByOrder(playOrder);
      return left.withPlayable(
          items, [for (var i = 0; i < items.length; i++) i],
          copies: copies, playOrder: playOrder);
    }
    if (copies.isEmpty) return this;
    return normalizedForQueue(items,
            replacedSourceIndices: copies, newCopies: true)
        .reflowDefaultTransitionsFrom(
            playOrder?.indexWhere(copies.contains) ??
                copies.reduce((a, b) => a < b ? a : b),
            playOrder: playOrder,
            placementBaseline: this);
  }

  /// Reflow from a position in [playOrder] without changing the physical clip
  /// indices that bind the session to the Queue. When metadata changed, use
  /// the prior session to distinguish its defaults from authored placements.
  MixSession reflowDefaultTransitionsFrom(
    int startIndex, {
    List<int>? playOrder,
    MixSession? placementBaseline,
    MixSession? Function()? realizePriorDefaults,
    void Function(int queueIndex)? onReflowed,
    Set<int> retainedQueueIndices = const {},
  }) {
    if (clips.isEmpty) return this;
    final order = playOrder ?? [for (var i = 0; i < clips.length; i++) i];
    final ordered = [for (final index in order) clips[index]];
    final prior = placementBaseline == null
        ? ordered
        : [for (final index in order) placementBaseline.clips[index]];
    bool matchesRealizedDefault(int index) {
      if (index == 0) return false;
      final realized = realizePriorDefaults?.call();
      // A match must be the realized transition, not just a similar start:
      // a different outgoing placement does not establish its ownership.
      return realized != null &&
          realized.clipAt(order[index - 1])?.placement ==
              prior[index - 1].placement &&
          realized.clipAt(order[index])?.placement == prior[index].placement;
    }

    final reflowedIds = <String>{};
    final orderedResult = _reflowDefaultTransitions(
      ordered,
      startIndex: startIndex,
      snapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      preserveEditedPlacements: true,
      retainPlacementAt: (index) => retainedQueueIndices.contains(order[index]),
      wasAutoManagedPlacement: (index) =>
          !_explicitPlacementClipIds.contains(ordered[index].clipId) &&
          (_deferredDefaultTransitionClipIds.contains(ordered[index].clipId) ||
              _wasAutoManagedPlacement(
                prior,
                index,
                snapMode: transitionSnapMode,
                defaultCrossfadeMs: defaultCrossfadeMs,
              ) ||
              matchesRealizedDefault(index)),
      onReflowed: (index) {
        reflowedIds.add(ordered[index].clipId);
        onReflowed?.call(order[index]);
      },
    );
    final reflowed = List<MixSessionClip>.of(clips);
    for (var index = 0; index < order.length; index++) {
      reflowed[order[index]] = orderedResult[index];
    }
    final retainedDeferredClipIds =
        _deferredDefaultTransitionClipIds.difference(reflowedIds);
    if (_sameClipPlacements(clips, reflowed) &&
        retainedDeferredClipIds.length ==
            _deferredDefaultTransitionClipIds.length) {
      return this;
    }
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(reflowed),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: retainedDeferredClipIds,
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  /// Insert queue rows while deriving placements in the controller's play order.
  /// History before the insertion and authored placements remain untouched.
  /// [minimumStartMs] fences an exhausted timeline: crossfade may join future
  /// items, but must not rewind into audio that has already finished.
  MixSession insertAllInPlayOrder(
    int index,
    List<MediaItem> items,
    List<int> playOrder, {
    int minimumStartMs = 0,
    bool provisionalMinimumStart = false,
  }) {
    if (items.isEmpty) return this;
    final next = List<MixSessionClip>.from(clips);
    final inserted = [
      for (var offset = 0; offset < items.length; offset++)
        MixSessionClip.fromMediaItem(
          sessionId: sessionId,
          ordinal: nextClipOrdinal + offset,
          item: items[offset],
          timelineStartMs: 0,
        ),
    ];
    next.insertAll(index, inserted);
    final insertedIds = inserted.map((clip) => clip.clipId).toSet();
    final reflowedIds = <String>{};
    var reflow = false;
    MixSessionClip? previous;
    for (final queueIndex in playOrder) {
      var clip = next[queueIndex];
      if (insertedIds.contains(clip.clipId)) reflow = true;
      if (reflow && !_explicitPlacementClipIds.contains(clip.clipId)) {
        clip = _reflowClipAfter(
            previous, clip, transitionSnapMode, defaultCrossfadeMs,
            minimumStartMs: minimumStartMs,
            provisionalMinimumStart: provisionalMinimumStart);
        next[queueIndex] = clip;
        reflowedIds.add(clip.clipId);
      }
      previous = clip;
    }
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(next),
      nextClipOrdinal: nextClipOrdinal + items.length,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds:
          _deferredDefaultTransitionClipIds.difference(reflowedIds),
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  MixSession insertAt(int index, MediaItem item) {
    final insertIndex = index.clamp(0, clips.length).toInt();
    final nextClips = <MixSessionClip>[];
    final previous = insertIndex > 0 ? clips[insertIndex - 1] : null;
    final next = insertIndex < clips.length ? clips[insertIndex] : null;
    final timelineStartMs =
        previous?.timelineEndMs ?? next?.timelineStartMs ?? 0;
    final inserted = MixSessionClip.fromMediaItem(
      sessionId: sessionId,
      ordinal: nextClipOrdinal,
      item: item,
      timelineStartMs: timelineStartMs,
    );
    for (var i = 0; i < clips.length; i++) {
      if (i == insertIndex) nextClips.add(inserted);
      final clip = clips[i];
      nextClips.add(clip);
    }
    if (insertIndex == clips.length) nextClips.add(inserted);
    final reflowed = _reflowDefaultTransitions(
      nextClips,
      startIndex: insertIndex,
      snapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
    );
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(reflowed),
      nextClipOrdinal: nextClipOrdinal + 1,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: {
        for (var clipIndex = 0; clipIndex < insertIndex; clipIndex++)
          if (_deferredDefaultTransitionClipIds
              .contains(clips[clipIndex].clipId))
            clips[clipIndex].clipId,
      },
      explicitPlacementClipIds: {
        for (var clipIndex = 0; clipIndex < insertIndex; clipIndex++)
          if (_explicitPlacementClipIds.contains(clips[clipIndex].clipId))
            clips[clipIndex].clipId,
      },
    );
  }

  MixSession removeAt(int index) {
    if (index < 0 || index >= clips.length) return this;
    final nextClips = <MixSessionClip>[
      for (var i = 0; i < clips.length; i++)
        if (i != index) clips[i],
    ];
    final reflowed = _reflowDefaultTransitions(
      nextClips,
      startIndex: index,
      snapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
    );
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(reflowed),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: {
        for (var clipIndex = 0; clipIndex < index; clipIndex++)
          if (_deferredDefaultTransitionClipIds
              .contains(clips[clipIndex].clipId))
            clips[clipIndex].clipId,
      },
      explicitPlacementClipIds: {
        for (var clipIndex = 0; clipIndex < index; clipIndex++)
          if (_explicitPlacementClipIds.contains(clips[clipIndex].clipId))
            clips[clipIndex].clipId,
      },
    );
  }

  MixSession reorder(int oldIndex, int newIndex) {
    if (oldIndex == newIndex) return this;
    if (oldIndex < 0 || oldIndex >= clips.length) return this;
    if (newIndex < 0 || newIndex >= clips.length) return this;
    final nextClips = List<MixSessionClip>.from(clips);
    final clip = nextClips.removeAt(oldIndex);
    nextClips.insert(newIndex, clip);
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(nextClips),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: _deferredDefaultTransitionClipIds,
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  MixSession reflowedByOrder(List<int> playOrder) {
    if (clips.isEmpty) return this;
    final nextClips = List<MixSessionClip>.from(clips);
    final seen = <int>{};
    MixSessionClip? previous;

    for (final index in playOrder) {
      if (index < 0 || index >= nextClips.length || seen.contains(index)) {
        continue;
      }
      final clip = nextClips[index];
      nextClips[index] = _reflowClipAfter(
          previous, clip, transitionSnapMode, defaultCrossfadeMs);
      seen.add(index);
      previous = nextClips[index];
    }

    for (var index = 0; index < nextClips.length; index++) {
      if (seen.contains(index)) continue;
      final clip = nextClips[index];
      nextClips[index] = _reflowClipAfter(
          previous, clip, transitionSnapMode, defaultCrossfadeMs);
      seen.add(index);
      previous = nextClips[index];
    }

    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(nextClips),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
    );
  }

  MixSession withPlacementAt(
    int index,
    TimelineClip placement, {
    bool markExplicit = true,
    // Null preserves prior provenance (for example, a trim-only edit).
    bool? provisionalTimelineStart,
  }) {
    if (index < 0 || index >= clips.length) return this;
    final nextClips = List<MixSessionClip>.from(clips)
      ..[index] = clips[index].withPlacement(placement,
          provisionalTimelineStart: provisionalTimelineStart);
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(nextClips),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: markExplicit
          ? {
              for (var clipIndex = 0; clipIndex < clips.length; clipIndex++)
                if (clipIndex != index &&
                    _deferredDefaultTransitionClipIds
                        .contains(clips[clipIndex].clipId))
                  clips[clipIndex].clipId,
            }
          : _deferredDefaultTransitionClipIds,
      explicitPlacementClipIds: markExplicit
          ? {
              ..._explicitPlacementClipIds,
              clips[index].clipId,
            }
          : _explicitPlacementClipIds,
    );
  }

  MixSession withPitchModeAt(int index, String pitchMode) {
    if (index < 0 || index >= clips.length) return this;
    final nextClip = clips[index].withPitchMode(pitchMode);
    if (nextClip.pitchMode == clips[index].pitchMode) return this;
    final nextClips = List<MixSessionClip>.from(clips)..[index] = nextClip;
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(nextClips),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: _deferredDefaultTransitionClipIds,
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  /// Replaces one occurrence's saved document; null explicitly clears it.
  MixSession withStemEditsAt(int index, StemEdits? edits) {
    if (index < 0 || index >= clips.length) return this;
    if (edits != null) {
      _stemEditsFromSessionJson({'stemEdits': edits.toJson()});
    }
    if (clips[index].stemEdits == edits) return this;
    final nextClips = List<MixSessionClip>.from(clips)
      ..[index] = clips[index].withStemEdits(edits);
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(nextClips),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: _deferredDefaultTransitionClipIds,
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  MixSession withTransitionSnapMode(BeatSnapMode mode) {
    if (mode == transitionSnapMode) return this;
    final autoManagedModes = transitionSnapMode == BeatSnapMode.free
        ? BeatSnapMode.values.where(
            (candidate) => candidate != BeatSnapMode.free,
          )
        : <BeatSnapMode>[transitionSnapMode];
    final reflowedIndices = <int>{};
    final reflowed = mode == BeatSnapMode.free
        ? clips
        : _reflowDefaultTransitions(
            clips,
            startIndex: 0,
            snapMode: mode,
            defaultCrossfadeMs: defaultCrossfadeMs,
            preserveEditedPlacements: true,
            wasAutoManagedPlacement: (index) =>
                !_explicitPlacementClipIds.contains(clips[index].clipId) &&
                (_deferredDefaultTransitionClipIds
                        .contains(clips[index].clipId) ||
                    autoManagedModes.any(
                      (candidate) => _wasAutoManagedPlacement(
                        clips,
                        index,
                        snapMode: candidate,
                        defaultCrossfadeMs: defaultCrossfadeMs,
                      ),
                    )),
            onReflowed: reflowedIndices.add,
          );
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(reflowed),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: mode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: {
        for (var index = 0; index < clips.length; index++)
          if (!reflowedIndices.contains(index) &&
              _deferredDefaultTransitionClipIds.contains(clips[index].clipId))
            clips[index].clipId,
      },
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  /// Applies the app's default overlap to the contiguous auto-managed prefix
  /// after [startIndex].
  ///
  /// Placements are classified against both the stored and requested defaults
  /// before they are re-derived with [value]. This lets a deferred placement
  /// self-heal when it matches either derivation. Clip-scoped provenance keeps
  /// a playhead-deferred placement eligible across repeated updates until it is
  /// reflowed, edited, structurally rebuilt, or passed. Explicit timeline edits
  /// remain boundaries. A schema-v1 snapshot without a stored crossfade field
  /// explicitly adopts butt-jointed legacy placements once, including a no-op
  /// zero-default application. Callers can start after the active clip so a
  /// live settings change never moves the transition that is currently
  /// sounding.
  ///
  /// Re-applying an unchanged zero default still re-derives the contiguous
  /// auto-managed prefix, so a restored session written before the zero default
  /// was end-to-start heals its analysis-derived overlaps instead of keeping
  /// them. [startIndex] bounds that heal the same way it bounds a change.
  MixSession withDefaultCrossfadeMs(int value, {int startIndex = 0}) {
    final normalized = math.max(0, value);
    if (normalized == defaultCrossfadeMs) {
      if (_adoptLegacyDefaultCrossfade) {
        return MixSession(
          sessionId: sessionId,
          continuationAllowed: continuationAllowed,
          schemaVersion: schemaVersion,
          clips: clips,
          nextClipOrdinal: nextClipOrdinal,
          transitionSnapMode: transitionSnapMode,
          defaultCrossfadeMs: defaultCrossfadeMs,
          deferredDefaultTransitionClipIds: _deferredDefaultTransitionClipIds,
          explicitPlacementClipIds: _explicitPlacementClipIds,
        );
      }
      if (normalized != 0) return this;
    }
    final autoManagedDefaults = <int>{
      defaultCrossfadeMs,
      normalized,
    };
    final reflowedIndices = <int>{};
    final reflowed = _reflowDefaultTransitions(
      clips,
      startIndex: startIndex,
      snapMode: transitionSnapMode,
      defaultCrossfadeMs: normalized,
      preserveEditedPlacements: true,
      wasAutoManagedPlacement: (index) =>
          !_explicitPlacementClipIds.contains(clips[index].clipId) &&
          (_deferredDefaultTransitionClipIds.contains(clips[index].clipId) ||
              (_adoptLegacyDefaultCrossfade &&
                  _isButtJointPlacement(clips, index)) ||
              autoManagedDefaults.any(
                (candidate) => _wasAutoManagedPlacement(
                  clips,
                  index,
                  snapMode: transitionSnapMode,
                  defaultCrossfadeMs: candidate,
                ),
              )),
      onReflowed: reflowedIndices.add,
    );
    final retainedDeferredClipIds = {
      for (var index = 0; index < clips.length; index++)
        if (!reflowedIndices.contains(index) &&
            _deferredDefaultTransitionClipIds.contains(clips[index].clipId))
          clips[index].clipId,
    };
    if (normalized == defaultCrossfadeMs &&
        _sameClipPlacements(clips, reflowed) &&
        !clips.indexed.any((entry) =>
            entry.$2.provisionalTimelineStart !=
            reflowed[entry.$1].provisionalTimelineStart) &&
        retainedDeferredClipIds.length ==
            _deferredDefaultTransitionClipIds.length) {
      return this;
    }
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: List.unmodifiable(reflowed),
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: normalized,
      deferredDefaultTransitionClipIds: retainedDeferredClipIds,
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  MixSession withDeferredDefaultTransitionAt(int index) {
    if (index <= 0 || index >= clips.length) return this;
    final clipId = clips[index].clipId;
    if (_deferredDefaultTransitionClipIds.contains(clipId)) return this;
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: clips,
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: {
        ..._deferredDefaultTransitionClipIds,
        clipId,
      },
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  MixSession withoutDeferredDefaultTransitionsBefore(int index) {
    if (_deferredDefaultTransitionClipIds.isEmpty || index <= 0) return this;
    final retained = {
      for (var clipIndex = index; clipIndex < clips.length; clipIndex++)
        if (_deferredDefaultTransitionClipIds.contains(clips[clipIndex].clipId))
          clips[clipIndex].clipId,
    };
    if (retained.length == _deferredDefaultTransitionClipIds.length) {
      return this;
    }
    return MixSession(
      sessionId: sessionId,
      continuationAllowed: continuationAllowed,
      schemaVersion: schemaVersion,
      clips: clips,
      nextClipOrdinal: nextClipOrdinal,
      transitionSnapMode: transitionSnapMode,
      defaultCrossfadeMs: defaultCrossfadeMs,
      adoptLegacyDefaultCrossfade: _adoptLegacyDefaultCrossfade,
      deferredDefaultTransitionClipIds: retained,
      explicitPlacementClipIds: _explicitPlacementClipIds,
    );
  }

  /// Whether [other] carries this session's clip placements.
  ///
  /// Placement provenance may differ; the timeline does not.
  bool hasSameClipPlacementsAs(MixSession other) =>
      _sameClipPlacements(clips, other.clips);

  MixSessionClip? clipAt(int index) {
    if (index < 0 || index >= clips.length) return null;
    return clips[index];
  }

  Map<String, dynamic> toJson() => {
        'schemaVersion': schemaVersion,
        'continuationAllowed': continuationAllowed,
        'sessionId': sessionId,
        'nextClipOrdinal': nextClipOrdinal,
        'transitionSnapMode': transitionSnapMode.name,
        'defaultCrossfadeMs': defaultCrossfadeMs,
        if (schemaVersion >= 2)
          'explicitPlacementClipIds': [
            for (final clip in clips)
              if (_explicitPlacementClipIds.contains(clip.clipId)) clip.clipId,
          ],
        'clips': [for (final clip in clips) clip.toJson()],
      };
}

class MixSessionClip {
  const MixSessionClip({
    required this.clipId,
    required this.queueItemId,
    required this.trackId,
    required this.sourceDurationMs,
    required this.sourceStartMs,
    required this.sourceEndMs,
    required this.timelineStartMs,
    this.gainDb = 0,
    this.fadeInMs,
    this.fadeOutMs,
    this.playbackRate = 1,
    this.pitchMode = pitchModePreserve,
    this.tempoPolicy = TempoPolicy.constantTempoLock,
    this.tempo = ClipTempoMetadata.empty,
    this.analysisRef,
    this.analysisVersion,
    this.stemEdits,
    this.provisionalSourceExtent = false,
    this.provisionalTimelineStart = false,
  });

  factory MixSessionClip.fromMediaItem({
    required String sessionId,
    required int ordinal,
    required MediaItem item,
    required int timelineStartMs,
    TempoPolicy tempoPolicy = TempoPolicy.volumeOnly,
  }) {
    final durationMs = item.duration?.inMilliseconds ?? 0;
    return MixSessionClip(
      tempoPolicy: tempoPolicy,
      provisionalSourceExtent: measuredQueueRendition(item) != null,
      clipId: '${sessionId}_clip_$ordinal',
      queueItemId: '${sessionId}_item_$ordinal',
      trackId: item.id,
      sourceDurationMs: durationMs,
      sourceStartMs: 0,
      sourceEndMs: durationMs,
      timelineStartMs: timelineStartMs,
      tempo: _tempoForMediaItem(item),
      analysisRef: _analysisRefForMediaItem(item),
      analysisVersion: _analysisVersionForMediaItem(item),
    );
  }

  static MixSessionClip? tryFromJson(
    Map<String, dynamic> json, {
    bool readExplicitFades = true,
  }) {
    // Authored documents must not disappear behind legacy clip sanitization.
    final stemEdits = _stemEditsFromSessionJson(json);
    final tempoPolicy = tempoPolicyFromJson(json);
    final clipId = (json['clipId'] as String?)?.trim();
    final queueItemId = (json['queueItemId'] as String?)?.trim();
    final trackId = json['trackId']?.toString().trim();
    if (clipId == null ||
        clipId.isEmpty ||
        queueItemId == null ||
        queueItemId.isEmpty ||
        trackId == null ||
        trackId.isEmpty) {
      return null;
    }

    final sourceDurationMs = math.max(
      0,
      (json['sourceDurationMs'] as num?)?.toInt() ?? 0,
    );
    final placement = TimelineClip.clamped(
      id: clipId,
      trackId: trackId,
      sourceDurationMs: sourceDurationMs,
      sourceStartMs: (json['sourceStartMs'] as num?)?.toInt() ?? 0,
      sourceEndMs: (json['sourceEndMs'] as num?)?.toInt() ?? sourceDurationMs,
      timelineStartMs: (json['timelineStartMs'] as num?)?.toInt() ?? 0,
    );
    int? nonNegativeFade(String key) {
      final raw = json[key];
      return raw is num ? math.max(0, raw.toInt()) : null;
    }

    return MixSessionClip(
      clipId: clipId,
      queueItemId: queueItemId,
      trackId: trackId,
      sourceDurationMs: placement.sourceDurationMs,
      sourceStartMs: placement.sourceStartMs,
      sourceEndMs: placement.sourceEndMs,
      timelineStartMs: placement.timelineStartMs,
      gainDb: (json['gainDb'] as num?)?.toDouble() ?? 0,
      fadeInMs: readExplicitFades ? nonNegativeFade('fadeInMs') : null,
      fadeOutMs: readExplicitFades ? nonNegativeFade('fadeOutMs') : null,
      playbackRate: (json['playbackRate'] as num?)?.toDouble() ?? 1,
      pitchMode: normalizePitchMode(
        (json['pitchMode'] as String?) ?? pitchModePreserve,
      ),
      tempo: ClipTempoMetadata.fromSessionJson(json),
      tempoPolicy: tempoPolicy,
      analysisRef: json['analysisRef'] as String?,
      analysisVersion: json['analysisVersion'] as String?,
      stemEdits: stemEdits,
    );
  }

  final String clipId;
  final String queueItemId;
  final String trackId;
  final int sourceDurationMs;
  final int sourceStartMs;
  final int sourceEndMs;
  final int timelineStartMs;
  final double gainDb;
  final int? fadeInMs;
  final int? fadeOutMs;
  final double playbackRate;
  final String pitchMode;
  final TempoPolicy tempoPolicy;
  final ClipTempoMetadata tempo;
  final String? analysisRef;
  final String? analysisVersion;

  /// Saved source-ms metadata, not evidence of audible stem replay.
  final StemEdits? stemEdits;

  // Process-only provenance. Neither may be inferred from numeric placement
  // equality, shuffle state, a same-track sibling or an authored trim.
  final bool provisionalSourceExtent;
  final bool provisionalTimelineStart;
  bool get hasProvisionalGeometry =>
      provisionalSourceExtent || provisionalTimelineStart;

  int get selectedDurationMs => sourceEndMs - sourceStartMs;
  int get timelineEndMs => timelineStartMs + selectedDurationMs;

  TimelineClip get placement => TimelineClip.clamped(
        id: clipId,
        trackId: trackId,
        sourceDurationMs: sourceDurationMs,
        sourceStartMs: sourceStartMs,
        sourceEndMs: sourceEndMs,
        timelineStartMs: timelineStartMs,
      );

  /// A [newCopy] is another recording file. Where the old one played to its
  /// end, so does this one, however long it is.
  MixSessionClip reconciledWithMediaItem(MediaItem item,
      {bool retainPreviousAnalysis = true, bool newCopy = false}) {
    final itemDurationMs = item.duration?.inMilliseconds ?? 0;
    final toTheEnd =
        newCopy && itemDurationMs > 0 && sourceEndMs >= sourceDurationMs;
    final durationMs = switch (itemDurationMs) {
      <= 0 => sourceDurationMs,
      _ when toTheEnd => itemDurationMs,
      _
          when sourceEndMs > itemDurationMs &&
              sourceEndMs - itemDurationMs <= _wholeSecondDurationToleranceMs =>
        sourceEndMs,
      _ => itemDurationMs,
    };
    final placement = TimelineClip.clamped(
      id: clipId,
      trackId: item.id,
      sourceDurationMs: durationMs,
      sourceStartMs: sourceStartMs,
      sourceEndMs: toTheEnd ? durationMs : math.min(sourceEndMs, durationMs),
      timelineStartMs: timelineStartMs,
    );
    final refreshedTempo = _tempoForMediaItem(item);
    return MixSessionClip(
      clipId: clipId,
      queueItemId: queueItemId,
      trackId: placement.trackId,
      sourceDurationMs: placement.sourceDurationMs,
      sourceStartMs: placement.sourceStartMs,
      sourceEndMs: placement.sourceEndMs,
      timelineStartMs: placement.timelineStartMs,
      gainDb: gainDb,
      fadeInMs: fadeInMs,
      fadeOutMs: fadeOutMs,
      playbackRate: playbackRate,
      pitchMode: pitchMode,
      tempoPolicy: tempoPolicy,
      tempo: refreshedTempo.isEmpty && retainPreviousAnalysis
          ? tempo
          : refreshedTempo,
      analysisRef: _analysisRefForMediaItem(item) ??
          (retainPreviousAnalysis ? analysisRef : null),
      analysisVersion: _analysisVersionForMediaItem(item) ??
          (retainPreviousAnalysis ? analysisVersion : null),
      stemEdits: stemEdits,
      provisionalSourceExtent:
          provisionalSourceExtent || measuredQueueRendition(item) != null,
      provisionalTimelineStart: provisionalTimelineStart,
    );
  }

  MixSessionClip withPlacement(
    TimelineClip placement, {
    bool? provisionalSourceExtent,
    bool? provisionalTimelineStart,
  }) =>
      MixSessionClip(
        clipId: clipId,
        queueItemId: queueItemId,
        trackId: placement.trackId,
        sourceDurationMs: placement.sourceDurationMs,
        sourceStartMs: placement.sourceStartMs,
        sourceEndMs: placement.sourceEndMs,
        timelineStartMs: placement.timelineStartMs,
        provisionalSourceExtent:
            provisionalSourceExtent ?? this.provisionalSourceExtent,
        provisionalTimelineStart:
            provisionalTimelineStart ?? this.provisionalTimelineStart,
        gainDb: gainDb,
        fadeInMs: fadeInMs,
        fadeOutMs: fadeOutMs,
        playbackRate: playbackRate,
        pitchMode: pitchMode,
        tempoPolicy: tempoPolicy,
        tempo: tempo,
        analysisRef: analysisRef,
        analysisVersion: analysisVersion,
        stemEdits: stemEdits,
      );

  MixSessionClip shiftedBy(int deltaMs) {
    if (deltaMs == 0) return this;
    return withPlacement(
      placement.withTimelineStartMs(timelineStartMs + deltaMs),
    );
  }

  MixSessionClip withPitchMode(String pitchMode) => MixSessionClip(
        clipId: clipId,
        queueItemId: queueItemId,
        trackId: trackId,
        sourceDurationMs: sourceDurationMs,
        sourceStartMs: sourceStartMs,
        sourceEndMs: sourceEndMs,
        timelineStartMs: timelineStartMs,
        provisionalSourceExtent: provisionalSourceExtent,
        provisionalTimelineStart: provisionalTimelineStart,
        gainDb: gainDb,
        fadeInMs: fadeInMs,
        fadeOutMs: fadeOutMs,
        playbackRate: playbackRate,
        pitchMode: normalizePitchMode(pitchMode),
        tempoPolicy: tempoPolicy,
        tempo: tempo,
        analysisRef: analysisRef,
        analysisVersion: analysisVersion,
        stemEdits: stemEdits,
      );

  MixSessionClip withStemEdits(StemEdits? edits) => MixSessionClip(
        clipId: clipId,
        queueItemId: queueItemId,
        trackId: trackId,
        sourceDurationMs: sourceDurationMs,
        sourceStartMs: sourceStartMs,
        sourceEndMs: sourceEndMs,
        timelineStartMs: timelineStartMs,
        provisionalSourceExtent: provisionalSourceExtent,
        provisionalTimelineStart: provisionalTimelineStart,
        gainDb: gainDb,
        fadeInMs: fadeInMs,
        fadeOutMs: fadeOutMs,
        playbackRate: playbackRate,
        pitchMode: pitchMode,
        tempoPolicy: tempoPolicy,
        tempo: tempo,
        analysisRef: analysisRef,
        analysisVersion: analysisVersion,
        stemEdits: edits,
      );

  @override
  bool operator ==(Object other) =>
      other is MixSessionClip &&
      other.clipId == clipId &&
      other.queueItemId == queueItemId &&
      other.placement == placement &&
      other.gainDb == gainDb &&
      other.fadeInMs == fadeInMs &&
      other.fadeOutMs == fadeOutMs &&
      other.playbackRate == playbackRate &&
      other.pitchMode == pitchMode &&
      other.tempoPolicy == tempoPolicy &&
      other.tempo == tempo &&
      other.analysisRef == analysisRef &&
      other.analysisVersion == analysisVersion &&
      other.stemEdits == stemEdits;

  @override
  int get hashCode => Object.hash(
        clipId,
        queueItemId,
        placement,
        gainDb,
        fadeInMs,
        fadeOutMs,
        playbackRate,
        pitchMode,
        tempoPolicy,
        tempo,
        analysisRef,
        analysisVersion,
        stemEdits,
      );

  Map<String, dynamic> toJson() => {
        'clipId': clipId,
        'queueItemId': queueItemId,
        'trackId': trackId,
        'sourceDurationMs': sourceDurationMs,
        'sourceStartMs': sourceStartMs,
        'sourceEndMs': sourceEndMs,
        'timelineStartMs': timelineStartMs,
        'gainDb': gainDb,
        if (fadeInMs != null) 'fadeInMs': fadeInMs,
        if (fadeOutMs != null) 'fadeOutMs': fadeOutMs,
        'playbackRate': playbackRate,
        'pitchMode': pitchMode,
        'tempoPolicy': tempoPolicy.name,
        ...tempo.toJson(),
        if (analysisRef != null) 'analysisRef': analysisRef,
        if (analysisVersion != null) 'analysisVersion': analysisVersion,
        if (stemEdits != null) 'stemEdits': stemEdits!.toJson(),
      };
}

StemEdits? _stemEditsFromSessionJson(Map<String, dynamic> json) {
  if (!json.containsKey('stemEdits')) return null;
  final raw = json['stemEdits'];
  if (raw is! Map) {
    throw const StemEditsFormatException('stemEdits must be an object');
  }
  Never invalid() => throw const StemEditsFormatException(
      'Malformed saved stemEdits; refusing to coerce source-time edits.');
  bool integer(Object? value) => value is int;
  if (raw['schemaVersion'] != stemEditsSchemaVersion ||
      !integer(raw['schemaVersion']) ||
      raw['channelSet'] is! String ||
      raw['stemModelVersion'] is! String ||
      (raw['stemModelVersion'] as String).isEmpty ||
      raw['sourceFileHash'] is! String ||
      !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(raw['sourceFileHash']) ||
      raw['events'] is! List) {
    invalid();
  }
  final grid = raw['beatGridRef'];
  if (raw.containsKey('beatGridRef') &&
      (grid is! Map ||
          grid['analysisRef'] is! String ||
          grid['analysisVersion'] is! String)) {
    invalid();
  }
  int? previousMs;
  String? previousChannel;
  for (final event in raw['events'] as List) {
    if (event is! Map ||
        event['channel'] is! String ||
        !integer(event['atMs']) ||
        (event['atMs'] as int) < 0 ||
        event['gain'] is! num ||
        !(event['gain'] as num).isFinite ||
        (event['gain'] as num) < 0 ||
        (event['gain'] as num) > 1 ||
        !integer(event['rampMs']) ||
        (event['rampMs'] as int) < stemRampMinMs ||
        (event['rampMs'] as int) > stemRampMaxMs ||
        (event.containsKey('beatIndex') &&
            (!integer(event['beatIndex']) ||
                (event['beatIndex'] as int) < 0))) {
      invalid();
    }
    final atMs = event['atMs'] as int;
    final channel = event['channel'] as String;
    if (previousMs != null &&
        (atMs < previousMs ||
            (atMs == previousMs && channel.compareTo(previousChannel!) <= 0))) {
      invalid();
    }
    previousMs = atMs;
    previousChannel = channel;
  }
  return StemEdits.fromJson(Map<String, dynamic>.from(raw));
}

ClipTempoMetadata _tempoForMediaItem(MediaItem item) {
  final extras = item.extras ?? const <String, dynamic>{};
  final analysisSummary =
      extras['analysisSummary'] ?? extras['analysis_summary'];
  final analysisOverrides =
      extras['analysisOverrides'] ?? extras['analysis_overrides'];
  return ClipTempoMetadata.fromTrackAnalysis(
    TrackAnalysis.fromJson(
      status: extras['analysisStatus'] ?? extras['analysis_status'],
      summary: analysisSummary,
      overrides: analysisOverrides,
      overridesPresent: analysisOverrides != null,
      updatedAt: extras['analysisUpdatedAt'] ?? extras['analysis_updated_at'],
      overrideRevision: extras['analysisOverrideRevision'] ??
          extras['analysis_override_revision'],
      overrideUpdatedAt: extras['analysisOverrideUpdatedAt'] ??
          extras['analysis_override_updated_at'],
    ),
  );
}

String? _analysisRefForMediaItem(MediaItem item) {
  final extras = item.extras ?? const <String, dynamic>{};
  return extras['analysisRef'] as String? ?? item.id;
}

String? _analysisVersionForMediaItem(MediaItem item) {
  final extras = item.extras ?? const <String, dynamic>{};
  return (extras['analysisVersion'] ??
          extras['analysisOverrideRevision'] ??
          extras['analysisUpdatedAt'] ??
          extras['analysis_updated_at'])
      ?.toString();
}

class PlaybackCue {
  const PlaybackCue({
    required this.cueId,
    required this.queueItemId,
    required this.queueIndex,
    required this.trackId,
    required this.mediaItem,
    required this.audioUri,
    required this.sourceDuration,
    required this.sourceStart,
    required this.sourceEnd,
    required this.timelineStart,
    this.gainDb = 0,
    this.fadeInMs,
    this.fadeOutMs,
    this.playbackRate = 1,
    this.pitchMode = pitchModePreserve,
    this.tempoPolicy = TempoPolicy.constantTempoLock,
    this.tempo = ClipTempoMetadata.empty,
    this.stemEdits,
  });

  final String cueId;
  final String queueItemId;
  final int queueIndex;
  final String trackId;
  final MediaItem mediaItem;
  final Uri audioUri;
  final Duration sourceDuration;
  final Duration sourceStart;
  final Duration sourceEnd;
  final Duration timelineStart;
  final double gainDb;
  final int? fadeInMs;
  final int? fadeOutMs;
  final double playbackRate;
  final String pitchMode;
  final TempoPolicy tempoPolicy;
  final ClipTempoMetadata tempo;

  final StemEdits? stemEdits;

  Duration get selectedDuration {
    final selected = sourceEnd - sourceStart;
    return selected.isNegative ? Duration.zero : selected;
  }

  Duration get timelineEnd => timelineStart + selectedDuration;

  TimelineClip get placement => TimelineClip.clamped(
        id: cueId,
        trackId: trackId,
        sourceDurationMs: sourceDuration.inMilliseconds,
        sourceStartMs: sourceStart.inMilliseconds,
        sourceEndMs: sourceEnd.inMilliseconds,
        timelineStartMs: timelineStart.inMilliseconds,
      );

  DateTime? get _audioSourceExpiresAt {
    final raw = mediaItem.extras?['expiresAt'];
    return raw is String ? DateTime.tryParse(raw) : null;
  }

  ({String? etag, int? size, String? version}) get _authoredObjectIdentity {
    final etag = mediaItem.extras?['etag'];
    final size = mediaItem.extras?['sizeBytes'];
    final version = mediaItem.extras?['storageKeyVersion'];
    return (
      etag: etag is String ? etag : null,
      size: size is int ? size : null,
      version: version is String ? version : null,
    );
  }

  bool get audioUnavailable => mediaItem.extras?['audioUnavailable'] == true;

  MixClip toMixClip({
    GainEnvelope envelope = const GainEnvelope.flat(),
    bool authored = false,
  }) =>
      MixClip(
        placement: placement,
        envelope: envelope,
        audioSourceRef: audioUri.toString(),
        signedSource: signedSourceBindingForItem(mediaItem),
        borrowedSourceAuthority: playbackSourceAuthorityForItem(mediaItem),
        catalogAudio: catalogAudioForItem(mediaItem),
        cachedQueueMp3Source: issuedCachedQueueMp3Source(mediaItem),
        authoredArrangement: authored,
        authoredAuthScope:
            authored ? authoredPlaybackScopeForItem(mediaItem) : null,
        audioSourceExpiresAt: authored ? _audioSourceExpiresAt : null,
        authoredObjectIdentity: authored ? _authoredObjectIdentity : null,
        audioUnavailable: authored && audioUnavailable,
        queueItemId: queueItemId,
        playbackRate: playbackRate,
        pitchMode: pitchMode,
        tempoPolicy: tempoPolicy,
        tempo: tempo,
        stemEdits: stemEdits,
      );

  @override
  bool operator ==(Object other) =>
      other is PlaybackCue &&
      other.cueId == cueId &&
      other.queueItemId == queueItemId &&
      other.queueIndex == queueIndex &&
      other.trackId == trackId &&
      other.mediaItem == mediaItem &&
      other.audioUri == audioUri &&
      other.sourceDuration == sourceDuration &&
      other.sourceStart == sourceStart &&
      other.sourceEnd == sourceEnd &&
      other.timelineStart == timelineStart &&
      other.gainDb == gainDb &&
      other.fadeInMs == fadeInMs &&
      other.fadeOutMs == fadeOutMs &&
      other.playbackRate == playbackRate &&
      other.pitchMode == pitchMode &&
      other.tempoPolicy == tempoPolicy &&
      other.tempo == tempo &&
      other.stemEdits == stemEdits;

  @override
  int get hashCode => Object.hash(
        cueId,
        queueItemId,
        queueIndex,
        trackId,
        mediaItem,
        audioUri,
        sourceDuration,
        sourceStart,
        sourceEnd,
        timelineStart,
        gainDb,
        fadeInMs,
        fadeOutMs,
        playbackRate,
        pitchMode,
        tempoPolicy,
        tempo,
        stemEdits,
      );
}

class CueTimeline {
  const CueTimeline._(
    this.cues, {
    bool fromUneditedListeningQueue = false,
    bool authored = false,
  })  : _fromUneditedListeningQueue = fromUneditedListeningQueue,
        _authored = authored;

  final bool _authored;

  factory CueTimeline({Iterable<PlaybackCue> cues = const []}) =>
      CueTimeline._(List.unmodifiable(cues));

  factory CueTimeline.contiguousQueue({
    required String sessionId,
    required List<MediaItem> queue,
    required List<int> playOrder,
  }) =>
      CueTimeline.editedQueue(
        sessionId: sessionId,
        queue: queue,
        playOrder: playOrder,
      );

  factory CueTimeline.editedQueue({
    required String sessionId,
    required List<MediaItem> queue,
    required List<int> playOrder,
    Map<int, TimelineClip> placements = const {},
  }) {
    var session = MixSession.fromQueue(sessionId: sessionId, queue: queue);
    for (final entry in placements.entries) {
      session = session.withPlacementAt(entry.key, entry.value);
    }
    return CueTimeline.fromSession(
      session: session,
      queue: queue,
      playOrder: playOrder,
    );
  }

  factory CueTimeline.fromSession({
    required MixSession session,
    required List<MediaItem> queue,
    required List<int> playOrder,
  }) {
    var cursor = Duration.zero;
    final cues = <PlaybackCue>[];
    final normalizedSession = session.normalizedForQueue(queue);
    for (final queueIndex in playOrder) {
      if (queueIndex < 0 || queueIndex >= queue.length) continue;
      final item = queue[queueIndex];
      final sessionClip = normalizedSession.clipAt(queueIndex) ??
          MixSessionClip.fromMediaItem(
            sessionId: normalizedSession.sessionId,
            ordinal: normalizedSession.nextClipOrdinal + cues.length,
            item: item,
            timelineStartMs: cursor.inMilliseconds,
          );
      final placement = sessionClip.placement;
      final cue = PlaybackCue(
        cueId: placement.id,
        queueItemId: sessionClip.queueItemId,
        queueIndex: queueIndex,
        trackId: placement.trackId,
        mediaItem: item,
        audioUri: audioSourceUriForItem(item,
            authored: !normalizedSession.continuationAllowed),
        sourceDuration: Duration(milliseconds: placement.sourceDurationMs),
        sourceStart: Duration(milliseconds: placement.sourceStartMs),
        sourceEnd: Duration(milliseconds: placement.sourceEndMs),
        timelineStart: Duration(milliseconds: placement.timelineStartMs),
        gainDb: sessionClip.gainDb,
        fadeInMs: sessionClip.fadeInMs,
        fadeOutMs: sessionClip.fadeOutMs,
        playbackRate: sessionClip.playbackRate,
        pitchMode: sessionClip.pitchMode,
        tempoPolicy: sessionClip.tempoPolicy,
        tempo: sessionClip.tempo,
        stemEdits: sessionClip.stemEdits,
      );
      cues.add(cue);
      cursor = cue.timelineEnd;
    }
    return CueTimeline._(
      List.unmodifiable(cues),
      authored: !normalizedSession.continuationAllowed,
      // Saved mixes disable continuation. Explicitly placed queue clips also
      // stay synced, even when their compiled timing looks like a plain queue.
      fromUneditedListeningQueue: normalizedSession.continuationAllowed &&
          normalizedSession._explicitPlacementClipIds.isEmpty,
    );
  }

  static const empty = CueTimeline._([]);

  final List<PlaybackCue> cues;
  final bool _fromUneditedListeningQueue;

  Duration get duration => cues.fold<Duration>(
        Duration.zero,
        (maxEnd, cue) => cue.timelineEnd > maxEnd ? cue.timelineEnd : maxEnd,
      );

  TimelineModel toTimelineModel() {
    // Validate the actual, rate-adjusted voices before any envelope work. This
    // retains every cue (including unknown/empty sources) and reuses the engine's
    // duplicate-ID and capacity rules without applying tempo transitions twice.
    final validated = TimelineModel(
      clips: cues.map((cue) => cue.toMixClip(authored: _authored)),
      autoTempoTransitions: false,
    );
    final envelopes = _envelopesFor();
    return TimelineModel(
      fromUneditedListeningQueue: _fromUneditedListeningQueue,
      clips: [
        for (final clip in validated.clips)
          clip.withEnvelope(envelopes[clip.id]!),
      ],
    );
  }

  Map<String, GainEnvelope> _envelopesFor() {
    final count = cues.length;
    final starts = [for (final cue in cues) cue.timelineStart];
    final startMs = [for (final start in starts) start.inMilliseconds];
    final endMs = [for (final cue in cues) cue.timelineEnd.inMilliseconds];
    final ordered = List<int>.generate(count, (index) => index)
      ..sort((a, b) {
        final byStart = starts[a].compareTo(starts[b]);
        return byStart != 0
            ? byStart
            : cues[a].queueIndex.compareTo(cues[b].queueIndex);
      });
    final fadeIns = List<int>.filled(count, 0);
    final fadeOuts = List<int>.filled(count, 0);
    final groups = <(int, int)>[];
    int? previousMaxEnd;
    for (var first = 0; first < count;) {
      var limit = first + 1;
      final index = ordered[first];
      var largestIndex = index;
      var largestEnd = endMs[index];
      int? secondLargestEnd;
      while (limit < count &&
          starts[ordered[limit]] == starts[index] &&
          cues[ordered[limit]].queueIndex == cues[index].queueIndex) {
        final next = ordered[limit++];
        if (endMs[next] > largestEnd) {
          secondLargestEnd = largestEnd;
          largestIndex = next;
          largestEnd = endMs[next];
        } else {
          secondLargestEnd = secondLargestEnd == null
              ? endMs[next]
              : math.max(secondLargestEnd, endMs[next]);
        }
      }
      groups.add((first, limit));
      for (var position = first; position < limit; position++) {
        final current = ordered[position];
        if (previousMaxEnd != null) {
          fadeIns[current] = math.max(
              0, math.min(endMs[current], previousMaxEnd) - startMs[current]);
        }
        // Equal starts AND equal queue indices fade out in both directions;
        // exclude self rather than imposing a new tie-break on cue IDs.
        final peerEnd = current == largestIndex ? secondLargestEnd : largestEnd;
        if (peerEnd != null) {
          fadeOuts[current] =
              math.max(0, math.min(endMs[current], peerEnd) - startMs[current]);
        }
      }
      previousMaxEnd = previousMaxEnd == null
          ? largestEnd
          : math.max(previousMaxEnd, largestEnd);
      first = limit;
    }

    // Sweep later starts in reverse. Raw cue intervals own fade semantics, not
    // rate-adjusted MixClip ends: their active set can legitimately exceed four.
    // An endpoint range index therefore avoids even that case becoming all-pairs.
    // For a later cue B, overlap with A is either B's duration (B.end <= A.end)
    // or A.end - B.start. Prefix max-duration / suffix min-start queries cover
    // both, including contained intervals, in O(log N) per cue.
    final ends = endMs.toSet().toList()..sort();
    final endIndices = {
      for (var index = 0; index < ends.length; index++) ends[index]: index,
    };
    var size = 1;
    while (size < ends.length) {
      size *= 2;
    }
    final maxDurations = List<int>.filled(size * 2, 0);
    final minStarts = List<int?>.filled(size * 2, null);
    int? minStart(int? a, int? b) => a == null
        ? b
        : b == null
            ? a
            : math.min(a, b);
    (int, int?) query(int left, int right) {
      var maxDuration = 0;
      int? earliestStart;
      left += size;
      right += size;
      for (; left < right; left ~/= 2, right ~/= 2) {
        if (left.isOdd) {
          maxDuration = math.max(maxDuration, maxDurations[left]);
          earliestStart = minStart(earliestStart, minStarts[left++]);
        }
        if (right.isOdd) {
          --right;
          maxDuration = math.max(maxDuration, maxDurations[right]);
          earliestStart = minStart(earliestStart, minStarts[right]);
        }
      }
      return (maxDuration, earliestStart);
    }

    for (final (first, limit) in groups.reversed) {
      for (var position = first; position < limit; position++) {
        final current = ordered[position];
        if (endMs[current] <= startMs[current]) continue;
        final split = endIndices[endMs[current]]! + 1;
        final containedDuration = query(0, split).$1;
        final extendingStart = query(split, ends.length).$2;
        fadeOuts[current] = math.max(fadeOuts[current], containedDuration);
        if (extendingStart != null) {
          fadeOuts[current] =
              math.max(fadeOuts[current], endMs[current] - extendingStart);
        }
      }
      for (var position = first; position < limit; position++) {
        final current = ordered[position];
        final duration = endMs[current] - startMs[current];
        if (duration <= 0) continue;
        var node = size + endIndices[endMs[current]]!;
        maxDurations[node] = math.max(maxDurations[node], duration);
        minStarts[node] = minStart(minStarts[node], startMs[current]);
        while ((node ~/= 2) > 0) {
          maxDurations[node] =
              math.max(maxDurations[node * 2], maxDurations[node * 2 + 1]);
          minStarts[node] =
              minStart(minStarts[node * 2], minStarts[node * 2 + 1]);
        }
      }
    }
    return {
      for (var index = 0; index < count; index++)
        cues[index].cueId: GainEnvelope(
          baseGainDb: cues[index].gainDb,
          fadeInMs: cues[index].fadeInMs ?? fadeIns[index],
          fadeOutMs: cues[index].fadeOutMs ?? fadeOuts[index],
        ),
    };
  }

  PlaybackCue? cueForQueueIndex(int queueIndex) {
    for (final cue in cues) {
      if (cue.queueIndex == queueIndex) return cue;
    }
    return null;
  }

  PlaybackCue? cueForQueueItemId(String queueItemId) {
    for (final cue in cues) {
      if (cue.queueItemId == queueItemId) return cue;
    }
    return null;
  }

  PlaybackCue? currentCueAt(Duration globalPosition) {
    if (cues.isEmpty) return null;
    for (final cue in cues) {
      if (globalPosition >= cue.timelineStart &&
          globalPosition < cue.timelineEnd) {
        return cue;
      }
    }
    if (globalPosition >= duration) return cues.last;
    return cues.first;
  }

  Duration globalFor(PlaybackCue cue, Duration localPosition) {
    final clamped = _clampDuration(
      localPosition,
      Duration.zero,
      cue.selectedDuration,
    );
    return cue.timelineStart + clamped;
  }

  Duration localFor(PlaybackCue cue, Duration globalPosition) {
    final local = globalPosition - cue.timelineStart;
    return _clampDuration(local, Duration.zero, cue.selectedDuration);
  }
}

/// Radio lifecycle, independent of actual transport playing state.
enum ContinuationDisposition { none, waiting, completed }

class PlaybackSnapshot {
  const PlaybackSnapshot({
    required this.sessionId,
    required this.cues,
    required this.currentCueId,
    required this.currentQueueIndex,
    required this.currentMediaItem,
    required this.localPosition,
    required this.localDuration,
    required this.globalPosition,
    required this.globalDuration,
    required this.playing,
    required this.processingState,
    required this.activeVoiceCount,
    this.currentCueStartRefused = false,
    this.continuationDisposition = ContinuationDisposition.none,
    this.playbackSpeed = 1,
    this.pitchPreservationFallback = false,
    this.pitchFallbackClipIds = const {},
    this.clipTempoStates = const {},
  });

  factory PlaybackSnapshot.empty({String sessionId = 'session_0'}) =>
      PlaybackSnapshot(
        sessionId: sessionId,
        cues: const [],
        currentCueId: null,
        currentQueueIndex: null,
        currentMediaItem: null,
        localPosition: Duration.zero,
        localDuration: Duration.zero,
        globalPosition: Duration.zero,
        globalDuration: Duration.zero,
        playing: false,
        processingState: ProcessingState.idle,
        activeVoiceCount: 0,
      );

  final String sessionId;
  final List<PlaybackCue> cues;
  final String? currentCueId;
  final int? currentQueueIndex;
  final MediaItem? currentMediaItem;
  final Duration localPosition;
  final Duration localDuration;
  final Duration globalPosition;
  final Duration globalDuration;
  final ContinuationDisposition continuationDisposition;
  final bool playing;
  final ProcessingState processingState;
  final int activeVoiceCount;

  /// Transport can be Ready on a peer while the selected cue cannot start.
  final bool currentCueStartRefused;
  final double playbackSpeed;
  final bool pitchPreservationFallback;
  final Set<String> pitchFallbackClipIds;
  final Map<String, ClipTempoRuntimeState> clipTempoStates;
}

Duration _clampDuration(Duration value, Duration min, Duration max) {
  final clampedMs = value.inMilliseconds.clamp(
    min.inMilliseconds,
    math.max(min.inMilliseconds, max.inMilliseconds),
  );
  return Duration(milliseconds: clampedMs.toInt());
}

int _nextOrdinalAfter(List<MixSessionClip> clips) {
  var maxOrdinal = -1;
  for (final clip in clips) {
    final marker = RegExp(r'_(?:clip|item)_(\d+)$').firstMatch(clip.clipId);
    final parsed = marker == null ? null : int.tryParse(marker.group(1)!);
    if (parsed != null && parsed > maxOrdinal) maxOrdinal = parsed;
  }
  return maxOrdinal + 1;
}

List<MixSessionClip> _reflowDefaultTransitions(
  List<MixSessionClip> clips, {
  required int startIndex,
  required BeatSnapMode snapMode,
  required int defaultCrossfadeMs,
  bool preserveEditedPlacements = false,
  bool Function(int index)? wasAutoManagedPlacement,
  void Function(int index)? onReflowed,
  bool Function(int index)? retainPlacementAt,
}) {
  if (clips.isEmpty) return clips;
  final next = List<MixSessionClip>.from(clips);
  if (startIndex >= next.length) return next;
  final first = startIndex.clamp(0, next.length - 1).toInt();
  var reflowingContiguousDefaults = true;

  for (var index = first; index < next.length; index++) {
    final clip = next[index];
    if (preserveEditedPlacements &&
        (!reflowingContiguousDefaults ||
            !(wasAutoManagedPlacement?.call(index) ??
                _wasAutoManagedPlacement(
                  clips,
                  index,
                  snapMode: snapMode,
                  defaultCrossfadeMs: defaultCrossfadeMs,
                )))) {
      reflowingContiguousDefaults = false;
      continue;
    }
    // This automatic placement was not admitted for this reflow. Keep it as
    // the predecessor for the remaining suffix, without consuming deferral.
    if (retainPlacementAt?.call(index) ?? false) continue;

    final previous = index == 0 ? null : next[index - 1];
    onReflowed?.call(index);
    next[index] =
        _reflowClipAfter(previous, clip, snapMode, defaultCrossfadeMs);
  }

  return next;
}

MixSessionClip _reflowClipAfter(
  MixSessionClip? previous,
  MixSessionClip clip,
  BeatSnapMode snapMode,
  int defaultCrossfadeMs, {
  int minimumStartMs = 0,
  bool provisionalMinimumStart = false,
}) {
  final start = _defaultTimelineStartAfter(previous, clip,
      previous?.timelineEndMs ?? 0, snapMode, defaultCrossfadeMs);
  // At a butt joint only the outgoing end contributes. A nonzero overlap
  // can also read the incoming source extent. An exhausted-cursor floor is
  // itself a placement input, rather than proof of fresh geometry.
  final dependentStart = (start >= minimumStartMs &&
          previous != null &&
          (previous.hasProvisionalGeometry ||
              defaultCrossfadeMs > 0 && clip.provisionalSourceExtent)) ||
      (minimumStartMs >= start && provisionalMinimumStart);
  return clip.withPlacement(
      clip.placement.withTimelineStartMs(math.max(start, minimumStartMs)),
      provisionalTimelineStart: dependentStart);
}

bool _wasAutoManagedPlacement(
  List<MixSessionClip> clips,
  int index, {
  required BeatSnapMode snapMode,
  required int defaultCrossfadeMs,
}) {
  if (index < 0 || index >= clips.length) return true;
  final clip = clips[index];
  final previous = index == 0 ? null : clips[index - 1];
  final fallbackStartMs = previous?.timelineEndMs ?? 0;
  if (clip.timelineStartMs == fallbackStartMs &&
      (previous == null || defaultCrossfadeMs == 0)) {
    return true;
  }
  if (clip.timelineStartMs ==
      _defaultTimelineStartAfter(
        previous,
        clip,
        fallbackStartMs,
        snapMode,
        defaultCrossfadeMs,
      )) {
    return true;
  }
  // Phrase overlaps written while the zero default still followed analysis
  // metadata are auto-managed placements, not listener edits. Recognizing the
  // legacy derivation lets a restore re-derive them as butt joints instead of
  // reading them as an explicit timeline edit.
  return defaultCrossfadeMs == 0 &&
      clip.timelineStartMs ==
          _analyzedPhraseTransitionStartMs(
            previous,
            clip,
            fallbackStartMs,
            snapMode,
          );
}

bool _isButtJointPlacement(List<MixSessionClip> clips, int index) {
  if (index <= 0 || index >= clips.length) return false;
  return clips[index].timelineStartMs == clips[index - 1].timelineEndMs;
}

bool _sameClipPlacements(
  List<MixSessionClip> first,
  List<MixSessionClip> second,
) {
  if (first.length != second.length) return false;
  for (var i = 0; i < first.length; i++) {
    if (first[i].placement != second[i].placement) return false;
  }
  return true;
}

int _defaultTimelineStartAfter(
  MixSessionClip? previous,
  MixSessionClip incoming,
  int fallbackStartMs,
  BeatSnapMode snapMode,
  int defaultCrossfadeMs,
) {
  if (previous == null) return math.max(0, fallbackStartMs);
  final safeOverlapMs = math.min(
    math.max(0, defaultCrossfadeMs),
    math.min(
      math.max(0, previous.selectedDurationMs) ~/ 2,
      math.max(0, incoming.selectedDurationMs) ~/ 2,
    ),
  );
  // The configured crossfade is the listener's opt-in. At zero every default
  // transition is a butt joint: the outgoing clip reaches its authored end and
  // the incoming clip starts there, whatever the analyzer knows about tempo.
  if (safeOverlapMs == 0) {
    return math.max(previous.timelineStartMs, fallbackStartMs);
  }
  // Precedence above zero: a phrase/downbeat-locked placement owns analyzed
  // pairs, and the configured crossfade fills the untempo'd case.
  final analyzedStartMs = _analyzedPhraseTransitionStartMs(
    previous,
    incoming,
    fallbackStartMs,
    snapMode,
  );
  if (analyzedStartMs != null) return analyzedStartMs;
  return math.max(
    previous.timelineStartMs,
    fallbackStartMs - safeOverlapMs,
  );
}

/// The analysis-derived default for a reliable analyzed pair: a phrase-length
/// overlap snapped to the outgoing downbeat grid, or null when the pair has no
/// usable tempo overlap.
///
/// Only the nonzero-crossfade default transition may use this. It stays a
/// separate derivation because placement provenance still has to recognize
/// sessions written by builds that applied it while the crossfade was zero.
int? _analyzedPhraseTransitionStartMs(
  MixSessionClip? previous,
  MixSessionClip incoming,
  int fallbackStartMs,
  BeatSnapMode snapMode,
) {
  if (previous == null) return null;
  final tempoOverlapMs = defaultTransitionOverlapMsForTempo(
    outgoingSelectedDurationMs: previous.selectedDurationMs,
    outgoingTempo: previous.tempo,
    incomingSelectedDurationMs: incoming.selectedDurationMs,
    incomingTempo: incoming.tempo,
  );
  if (tempoOverlapMs == 0) return null;
  return defaultDownbeatLockedTransitionStartMs(
    outgoingTimelineStartMs: previous.timelineStartMs,
    outgoingTimelineEndMs: previous.timelineEndMs,
    outgoingSourceStartMs: previous.sourceStartMs,
    outgoingSelectedDurationMs: previous.selectedDurationMs,
    outgoingTempo: previous.tempo,
    outgoingBaseRate: previous.playbackRate,
    incomingSourceStartMs: incoming.sourceStartMs,
    incomingSelectedDurationMs: incoming.selectedDurationMs,
    incomingTempo: incoming.tempo,
    incomingBaseRate: incoming.playbackRate,
    snapMode: snapMode,
    fallbackStartMs: fallbackStartMs,
  );
}
