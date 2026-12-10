import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../storage/secure_storage.dart' show AuthSessionScope;

/// Validated encoded stem descriptors. This is not the UI/energy DTO and does
/// not establish decoder readiness: PCM alignment is claimed metadata until a
/// real Opus decoder has applied preskip/end trimming.
class PreparedStemManifest {
  PreparedStemManifest._({
    required this.trackId,
    required this.channelSet,
    required this.stemModelVersion,
    required this.sourceFileHash,
    required this.sourceStorageKey,
    required this.generation,
    required this.durationMs,
    required this.channels,
    required this.members,
    required this.readSession,
    required this.publicationSourceRevision,
    required this.hasMeasuredReconstruction,
    required this.pinnedProducer,
    required CancelToken? slotIntent,
  }) : _slotIntent = slotIntent;

  static const schemaVersion = 1;
  static const hybridChannelSet = 'stems5-hybrid-v1';
  static const fourChannelSet = 'stems4-demucs-v1';
  static const _models = {
    hybridChannelSet: 'audio-separator-htdemucs-ft-4s-v1+lr4-180',
    fourChannelSet: 'audio-separator-htdemucs-ft-4s-v1',
  };
  static const _channels = {
    hybridChannelSet: ['vocals', 'melody', 'bass', 'kick', 'perc'],
    fourChannelSet: ['vocals', 'drums', 'bass', 'other'],
  };

  final int trackId;
  final String channelSet;
  final String stemModelVersion;
  final String sourceFileHash;
  final String sourceStorageKey;
  final int generation;
  final int durationMs;
  final List<String> channels;

  /// Local revocation fence captured by the authenticated reader. Not stored
  /// in publication identity and never a signed source/slot grant. Null is
  /// for offline descriptor parsing; it proves no authenticated read.
  final AuthSessionScope? readSession;

  /// Commit-time source provenance only; not a slot or alignment grant.
  final String? publicationSourceRevision;

  /// Producer evidence of the five-role sum on this exact publication. Not
  /// per-role separation quality, decoder authority, or a live mixing grant.
  final bool hasMeasuredReconstruction;
  final bool pinnedProducer;
  final CancelToken? _slotIntent;

  bool get isReadRetired =>
      readSession?.isCurrent == false || _slotIntent?.isCancelled == true;

  /// Offline descriptors carry no session and prove no account authority.
  void rejectRetiredRead() {
    if (isReadRetired) throw StateError('Prepared stem read retired');
  }

  /// Wake entered work so it can cancel/drain. Callers still check retirement
  /// synchronously at each readiness/read boundary, including before observing.
  void Function() observeReadRetirement(void Function() onRetire) {
    void changed() {
      if (isReadRetired) onRetire();
    }

    readSession?.changes.addListener(changed);
    final intent = _slotIntent;
    final cancellation = intent == null
        ? null
        : Stream.fromFuture(intent.whenCancel).listen((_) => changed());
    return () {
      readSession?.changes.removeListener(changed);
      unawaited(cancellation?.cancel());
    };
  }

  /// Hybrid manifests include the drums null-sum reference in addition to the
  /// five disjoint DJ channels; never sum drums together with kick/perc.
  final Map<String, PreparedStemMember> members;
  int get sampleFrames => members.values.first.sampleFrames;
  int get sampleRateHz => members.values.first.sampleRateHz;
  int get audioChannels => members.values.first.audioChannels;
  int get totalBytes =>
      members.values.fold(0, (sum, member) => sum + member.bytes);

  /// Immutable publication identity, deliberately independent of URL/query/TTL.
  String get identity => '$trackId/$channelSet/$stemModelVersion/'
      '$sourceFileHash/g$generation/'
      '${publicationSourceRevision == null ? '' : '$publicationSourceRevision/'}'
      '${members.values.map((member) => '${member.channel}:${member.sha256}:${member.bytes}').join('/')}';

  static void validateRequest(int trackId, String channelSet,
      String expectedSourceFileHash, int? expectedGeneration,
      {String? sourceRevision}) {
    _require(trackId > 0 && trackId <= _maxInteger, 'invalid track identity');
    _require(_models.containsKey(channelSet), 'unknown channel set');
    _require(
        _sourceHash.hasMatch(expectedSourceFileHash), 'invalid source hash');
    _require(
        expectedGeneration == null ||
            (expectedGeneration > 0 && expectedGeneration <= _maxInteger),
        'invalid expected generation');
    _require(
        sourceRevision == null ||
            (sourceRevision.length == 64 &&
                _digest.hasMatch(sourceRevision) &&
                expectedGeneration != null),
        'invalid stored playback revision or missing expected generation');
  }

  factory PreparedStemManifest.fromStatusJson(
    Map<String, dynamic> status, {
    required int expectedTrackId,
    required String channelSet,
    required String expectedSourceFileHash,
    int? expectedGeneration,
    DateTime? now,
    bool allowLoopbackHttp = false,
    AuthSessionScope? readSession,
    String? expectedSourceRevision,
    CancelToken? slotIntent,
  }) {
    validateRequest(
        expectedTrackId, channelSet, expectedSourceFileHash, expectedGeneration,
        sourceRevision: expectedSourceRevision);
    _require(
        expectedSourceRevision == null
            ? slotIntent == null
            : status['publicationSourceRevision'] == expectedSourceRevision &&
                readSession?.isCurrent == true &&
                slotIntent?.isCancelled == false,
        'unproven playback revision or retired read');
    final manifest = _map(status['publishedManifest'], 'publishedManifest');
    final model = _models[channelSet]!;
    final generation = _integer(status['generation'], 'generation');
    _integer(status['schemaVersion'], 'schemaVersion');
    _integer(status['trackId'], 'trackId');
    _integer(manifest['schema_version'], 'schema_version');
    _integer(manifest['track_id'], 'track_id');
    _integer(manifest['generation'], 'manifest generation');
    _require(
        status['status'] == 'ready' &&
            status['schemaVersion'] == schemaVersion &&
            status['trackId'] == expectedTrackId &&
            status['channelSet'] == channelSet &&
            status['stemModelVersion'] == model &&
            status['sourceFileHash'] == expectedSourceFileHash &&
            (expectedGeneration == null || generation == expectedGeneration) &&
            manifest['schema_version'] == schemaVersion &&
            manifest['track_id'] == expectedTrackId &&
            manifest['channel_set'] == channelSet &&
            manifest['stem_model_version'] == model &&
            manifest['source_file_hash'] == expectedSourceFileHash &&
            manifest['generation'] == generation,
        'publication identity mismatch');
    final provenance = _map(manifest['provenance'], 'provenance');
    _require(
        provenance['worker'] == 'stemsep-worker' &&
            provenance['worker_version'] == '2026-08-30-1',
        'unsupported worker');
    final artifacts = _map(manifest['artifacts'], 'artifacts');
    final codec = _map(artifacts['codec'], 'codec');
    _require(
        codec['name'] == 'libopus' &&
            _integer(codec['sample_rate_hz'], 'codec rate') == 48000 &&
            _integer(codec['channels'], 'codec channels') == 2,
        'unsupported codec');
    if (channelSet == hybridChannelSet) {
      final nullSum = _map(artifacts['null_sum'], 'null_sum');
      final residual = nullSum['residual_db'];
      final pair = _list(nullSum['pair'], 'null_sum pair');
      _require(
          nullSum['passed'] == true &&
              residual is num &&
              residual.isFinite &&
              residual <= -80 &&
              nullSum['threshold_db'] == -80 &&
              pair.length == 2 &&
              pair[0] == 'kick' &&
              pair[1] == 'perc' &&
              nullSum['against'] == 'drums',
          'invalid crossover null sum');
    }
    final roles = [
      ..._channels[channelSet]!,
      if (channelSet == hybridChannelSet) 'drums'
    ];
    final objects = _list(artifacts['objects'], 'objects');
    final downloads = _list(status['memberDownloads'], 'memberDownloads');
    _require(objects.length == roles.length && downloads.length == roles.length,
        'incomplete member set');
    final downloadsByChannel = <String, Map<String, dynamic>>{};
    for (final value in downloads) {
      final download = _map(value, 'download');
      final channel = _string(download['channel'], 'download channel');
      _require(
          roles.contains(channel) && !downloadsByChannel.containsKey(channel),
          'unknown or duplicate download');
      downloadsByChannel[channel] = download;
    }
    final members = <String, PreparedStemMember>{};
    for (final value in objects) {
      final object = _map(value, 'member');
      final channel = _string(object['channel'], 'channel');
      _require(roles.contains(channel) && !members.containsKey(channel),
          'unknown or duplicate member');
      final download = downloadsByChannel[channel]!;
      final digest = _string(object['sha256'], 'sha256');
      final key = _string(object['key'], 'key');
      final size = _integer(object['bytes'], 'bytes');
      final baseChannel = channel == 'melody' ? 'other' : channel;
      final expectedKey = 'stems/$expectedTrackId/$model/'
          '${expectedSourceFileHash.substring(7)}/g$generation/$baseChannel/$digest.opus';
      _require(
          _digest.hasMatch(digest) &&
              key == expectedKey &&
              (object['path'] == null || object['path'] == '') &&
              object['derivation'] ==
                  (channel == 'kick' || channel == 'perc'
                      ? 'dsp-crossover-lr4-180'
                      : 'separator'),
          'invalid member identity');
      _require(
          download['key'] == key &&
              download['sha256'] == digest &&
              _integer(download['bytes'], 'download bytes') == size,
          'download identity mismatch');
      final url = Uri.tryParse(_string(download['url'], 'url'));
      _require(
          url != null &&
              url.isAbsolute &&
              url.hasAuthority &&
              url.host.isNotEmpty &&
              url.userInfo.isEmpty &&
              !url.hasFragment &&
              (url.scheme == 'https' ||
                  (allowLoopbackHttp &&
                      url.scheme == 'http' &&
                      ['127.0.0.1', '::1', 'localhost'].contains(url.host))),
          'unsafe download URL');
      final expires =
          DateTime.tryParse(_string(download['expiresAt'], 'expiresAt'));
      _require(expires != null && expires.isAfter(now ?? DateTime.now()),
          'expired download URL');
      final member = PreparedStemMember._(
        channel: channel,
        key: key,
        sha256: digest,
        bytes: size,
        sampleFrames: _integer(object['sample_frames'], 'sample_frames'),
        sampleRateHz: _integer(object['sample_rate_hz'], 'sample_rate_hz'),
        audioChannels: _integer(object['channels'], 'channels'),
        durationMs: _integer(object['duration_ms'], 'duration_ms'),
        originFrame:
            _integer(object['origin_frame'], 'origin_frame', minimum: 0),
        delayFrames:
            _integer(object['delay_frames'], 'delay_frames', minimum: 0),
        encoderDelayFrames: _integer(
            object['encoder_delay_frames'], 'encoder_delay_frames',
            minimum: 0),
        url: url!,
        expiresAt: expires!,
      );
      _require(
          member.sampleRateHz == 48000 &&
              member.audioChannels == 2 &&
              member.originFrame == 0 &&
              member.delayFrames == 0 &&
              object['delay_provenance'] ==
                  'ffmpeg-ogg-opus-preskip-end-trim-v1' &&
              (member.durationMs - member.sampleFrames * 1000 / 48000).abs() <=
                  1,
          'invalid member PCM timeline');
      if (members.isNotEmpty) {
        final first = members.values.first;
        _require(
            member.sampleFrames == first.sampleFrames &&
                member.encoderDelayFrames == first.encoderDelayFrames,
            'unaligned stem members');
      }
      members[channel] = member;
    }
    // Validate the independent 80 Hz visualization grid without projecting it
    // onto PCM frame count or retaining decoded energy buffers.
    final energy = _map(artifacts['energy'], 'energy');
    final energyChannels = _map(energy['channels'], 'energy channels');
    final energyFrames =
        _integer(energy['frame_count'], 'energy frame_count', minimum: 0);
    _require(
        _integer(energy['frame_hz'], 'energy frame_hz') == 80 &&
            energy['encoding'] == 'uint8-linear' &&
            energyFrames ==
                (members.values.first.sampleFrames * 80 / 48000).round() &&
            energyChannels.length == roles.length,
        'invalid energy grid');
    for (final role in roles) {
      final encoded = energyChannels[role];
      _require(
          encoded is String && encoded.length == ((energyFrames + 2) ~/ 3) * 4,
          'invalid energy member');
      _require(base64.decode(encoded as String).length == energyFrames,
          'invalid energy bytes');
    }
    final durationMs = _integer(manifest['duration_ms'], 'duration_ms');
    _require(
        (durationMs - members.values.first.sampleFrames * 1000 / 48000).abs() <=
            1,
        'manifest duration mismatch');
    // Snapshot declaration order into canonical member order, independently of
    // JSON/download ordering. Identity additionally records every byte digest.
    return PreparedStemManifest._(
        trackId: expectedTrackId,
        channelSet: channelSet,
        stemModelVersion: model,
        sourceFileHash: expectedSourceFileHash,
        sourceStorageKey:
            _string(manifest['source_storage_key'], 'source_storage_key'),
        generation: generation,
        durationMs: _integer(manifest['duration_ms'], 'duration_ms'),
        readSession: readSession,
        publicationSourceRevision: expectedSourceRevision,
        pinnedProducer: _pinnedEstimateProducer(manifest, provenance),
        hasMeasuredReconstruction: expectedSourceRevision != null &&
            channelSet == hybridChannelSet &&
            _matchesReconstruction(
                provenance['reconstruction_landmarks'],
                {for (final m in members.values) m.channel: m.sha256},
                members.values.first.sampleFrames,
                expectedSourceFileHash),
        slotIntent: slotIntent,
        channels: List.unmodifiable(_channels[channelSet]!),
        members:
            Map.unmodifiable({for (final role in roles) role: members[role]!}));
  }
}

/// URL-free result of the scoped metadata route. This describes the producer's
/// aggregate measurement, not independent identification of the named roles.
final class MeasuredStemPublication {
  MeasuredStemPublication._(
      this.trackId,
      this.revision,
      this.sourceHash,
      this.generation,
      this.frames,
      this.memberHashes,
      this.publicationMarker,
      this.observations,
      this.pinnedProducer);
  final bool pinnedProducer;
  final int trackId, generation, frames;
  final String revision, sourceHash, publicationMarker;
  final Map<String, String> memberHashes;
  final List<({int start, int channel, double correlation, double margin})>
      observations;

  static MeasuredStemPublication? fromScopedMetadata(
    Object? data, {
    required int track,
    required String revision,
    required String sourceHash,
    required int frames,
  }) {
    const channelSet = PreparedStemManifest.hybridChannelSet;
    final model = PreparedStemManifest._models[channelSet]!;
    if (data is! Map ||
        data['publishedManifest'] is! Map ||
        data['publicationSourceRevision'] != revision ||
        data['status'] != 'ready') {
      return null;
    }
    final m = data['publishedManifest'] as Map, gen = data['generation'];
    final marker = data['publicationMarker'];
    if (marker is! String ||
        marker.length != 64 ||
        !_digest.hasMatch(marker) ||
        gen is! int ||
        gen <= 0 ||
        gen > _maxInteger ||
        track <= 0 ||
        track > _maxInteger ||
        revision.length != 64 ||
        !_digest.hasMatch(revision) ||
        sourceHash.length != 71 ||
        !_sourceHash.hasMatch(sourceHash) ||
        data['trackId'] is! int ||
        data['trackId'] != track ||
        m['track_id'] is! int ||
        m['track_id'] != track ||
        data['schemaVersion'] is! int ||
        data['schemaVersion'] != 1 ||
        m['schema_version'] is! int ||
        m['schema_version'] != 1 ||
        data['sourceFileHash'] != sourceHash ||
        m['source_file_hash'] != sourceHash ||
        data['stemModelVersion'] != model ||
        m['stem_model_version'] != model ||
        data['channelSet'] != channelSet ||
        m['channel_set'] != channelSet ||
        m['generation'] is! int ||
        m['generation'] != gen) {
      return null;
    }
    final provenance = m['provenance'], artifacts = m['artifacts'];
    if (provenance is! Map ||
        provenance['worker'] != 'stemsep-worker' ||
        provenance['worker_version'] != '2026-08-30-1' ||
        artifacts is! Map) {
      return null;
    }
    final objects = artifacts['objects'];
    final roles = {...PreparedStemManifest._channels[channelSet]!, 'drums'};
    if (objects is! List || objects.length != roles.length) return null;
    final hashes = <String, String>{};
    for (final row in objects) {
      if (row is! Map) return null;
      final role = row['channel'], digest = row['sha256'];
      if (role is! String ||
          !roles.remove(role) ||
          digest is! String ||
          digest.length != 64 ||
          !_digest.hasMatch(digest) ||
          row['sample_frames'] is! int ||
          row['sample_frames'] != frames ||
          row['sample_rate_hz'] is! int ||
          row['sample_rate_hz'] != 48000 ||
          row['channels'] is! int ||
          row['channels'] != 2 ||
          row['key'] !=
              'stems/$track/$model/${sourceHash.substring(7)}/g$gen/${role == 'melody' ? 'other' : role}/$digest.opus') {
        return null;
      }
      hashes[role] = digest;
    }
    final proof = provenance['reconstruction_landmarks'];
    if (!_matchesReconstruction(proof, hashes, frames, sourceHash)) return null;
    return MeasuredStemPublication._(
        track,
        revision,
        sourceHash,
        gen,
        frames,
        Map.unmodifiable(hashes),
        marker,
        List.unmodifiable([
          for (final row in proof['observations'])
            (
              start: row['start_frame'] as int,
              channel: row['channel'] as int,
              correlation: (row['correlation'] as num).toDouble(),
              margin: (row['peak_margin'] as num).toDouble()
            )
        ]),
        _pinnedEstimateProducer(m, provenance));
  }
}

// These byte identities and the four-way producer mapping are pinned by
// backend/cmd/stems-worker/stems_dsp.py. The authenticated revision route
// supplies the publication; a matching timing measurement alone is not enough.
bool _pinnedEstimateProducer(Map manifest, Map provenance) {
  final model = provenance['model'],
      provider = provenance['inference_provider'];
  final separator = provenance['separator'],
      crossover = provenance['crossover'];
  const weights = {
    '04573f0d-f3cf25b2.th':
        'f3cf25b222c4eed7cd49dd8b2c9597d50c18bd154090f7b919cfa5f93cf22c49',
    '92cfc3b6-ef3bcb9c.th':
        'ef3bcb9c8b40d14ae5d51b6db2587339cc12c6b77c0be151ce6d69002e087bf2',
    'd12395a8-e57c48e6.th':
        'e57c48e6b0e38af4f7118d7bd08c49f0a0c0edf7d09143bdd902ea0d237303e6',
    'f7e0c4bc-ba3fe64a.th':
        'ba3fe64ae8ef66ac9a4857222ce48efbdc5eb3ad375cb79dd13debee5aaa4066',
  };
  bool sameMap(Object? value, Map<String, Object> expected) =>
      value is Map &&
      value.length == expected.length &&
      expected.entries.every((e) => value[e.key] == e.value);
  return provider is Map &&
      provider['name'] == 'audio-separator' &&
      provider['version'] == '0.47.0' &&
      provider['wheel_sha256'] ==
          '756f3b620d78e581a117c6b6d96fe4f0eafc3432ab2824cb11532b4868bfd9a8' &&
      model is Map &&
      model['family'] == 'demucs' &&
      model['name'] == 'htdemucs_ft' &&
      sameMap(model['config'], const {
        'file': 'htdemucs_ft.yaml',
        'sha256':
            '69470b8c1bbd674437b51bc9fb491327a10ab0396b702c93389b9cf750016346'
      }) &&
      sameMap(model['download_checks'], const {
        'file': 'download_checks.json',
        'sha256':
            'd3622e1fa19c161d3cf704927711b453d593a3f1eb0f2e0838c3136907935151'
      }) &&
      sameMap(model['weights'], weights) &&
      separator is Map &&
      separator['model'] == 'htdemucs_ft' &&
      separator['shifts'] == 0 &&
      separator['overlap'] == .25 &&
      separator['output_boundary'] is Map &&
      separator['output_boundary']['format'] == 'wav' &&
      separator['output_boundary']['normalization_threshold'] == 1 &&
      separator['output_boundary']['amplification_threshold'] == 0 &&
      separator['sample_rate_hz'] == 44100 &&
      manifest['sample_rate_hz'] == 44100 &&
      sameMap(separator['output_mapping'], const {
        'vocals': 'omp-vocals.wav',
        'bass': 'omp-bass.wav',
        'drums': 'omp-drums.wav',
        'other': 'omp-other.wav'
      }) &&
      sameMap(crossover, const {
        'cutoff_hz': 180,
        'order': 2,
        'type': 'lr4',
        'zero_phase': true,
        'design': 'butterworth-filtfilt'
      }) &&
      provenance['source'] is Map &&
      manifest['source_storage_key'] is String &&
      provenance['source']['file_hash'] == manifest['source_file_hash'] &&
      provenance['source']['storage_key'] == manifest['source_storage_key'];
}

bool _matchesReconstruction(
    Object? data, Map<String, String> members, int frames, String sourceHash) {
  if (data is! Map ||
      data['method'] != 'pcm16-wave48-stereo-five-opus-ncc-v1' ||
      data['source_file_hash'] != sourceHash) {
    return false;
  }
  const width = 3584, radius = 4096;
  final span = frames - width - 2 * radius;
  if (frames < 4 * (width + 2 * radius) ||
      frames * 4 + 44 > 128 * 1024 * 1024 ||
      data['sample_frames'] is! int ||
      data['sample_frames'] != frames) {
    return false;
  }
  final hashes = data['member_sha256'], observations = data['observations'];
  if (hashes is! Map ||
      hashes.length != members.length ||
      !members.entries.every((entry) => hashes[entry.key] == entry.value) ||
      observations is! List ||
      observations.length != 8) {
    return false;
  }
  for (var i = 0; i < observations.length; i++) {
    final row = observations[i];
    if (row is! Map ||
        row['start_frame'] is! int ||
        row['start_frame'] != radius + span * (i ~/ 2) ~/ 3 ||
        row['channel'] is! int ||
        row['channel'] != i % 2 ||
        row['lag_frames'] is! int ||
        row['lag_frames'] != 0) {
      return false;
    }
    final score = row['correlation'], margin = row['peak_margin'];
    if (score is! num ||
        !score.isFinite ||
        score < .70 ||
        score > 1 + 1e-12 ||
        margin is! num ||
        !margin.isFinite ||
        margin < .07 ||
        margin > score) {
      return false;
    }
  }
  return true;
}

class PreparedStemMember {
  const PreparedStemMember._(
      {required this.channel,
      required this.key,
      required this.sha256,
      required this.bytes,
      required this.sampleFrames,
      required this.sampleRateHz,
      required this.audioChannels,
      required this.durationMs,
      required this.originFrame,
      required this.delayFrames,
      required this.encoderDelayFrames,
      required this.url,
      required this.expiresAt});
  final String channel;
  final String key;
  final String sha256;
  final int bytes;
  final int sampleFrames;
  final int sampleRateHz;
  final int audioChannels;
  final int durationMs;
  final int originFrame;
  final int delayFrames;
  final int encoderDelayFrames;
  final Uri url;
  final DateTime expiresAt;
}

const _maxInteger = 9007199254740991; // Exact on Dart native and JS.
final _sourceHash = RegExp(r'^sha256:[0-9a-f]{64}$');
final _digest = RegExp(r'^[0-9a-f]{64}$');
void _require(bool condition, String message) {
  if (!condition) throw FormatException(message);
}

Map<String, dynamic> _map(Object? value, String name) {
  if (value is! Map<String, dynamic>) throw FormatException('invalid $name');
  return value;
}

List<dynamic> _list(Object? value, String name) {
  if (value is! List) throw FormatException('invalid $name');
  return value;
}

String _string(Object? value, String name) {
  if (value is! String || value.isEmpty || value.trim() != value) {
    throw FormatException('invalid $name');
  }
  return value;
}

int _integer(Object? value, String name, {int minimum = 1}) {
  if (value is! int || value < minimum || value > _maxInteger) {
    throw FormatException('invalid $name');
  }
  return value;
}
