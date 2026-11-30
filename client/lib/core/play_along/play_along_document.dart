import 'dart:convert';

import '../audio/signed_audio_url_service.dart' show parsePlaybackRevision;

enum PlayAlongFailure {
  retired,
  sourceChanged,
  unavailable,
  disabled,
  invalidResponse,
  service
}

final class PlayAlongException implements Exception {
  const PlayAlongException(this.failure);
  final PlayAlongFailure failure;
  @override
  String toString() => 'PlayAlongException(${failure.name})';
}

enum PlayAlongLyricStatus {
  notRequested,
  unavailable,
  retryable,
  notFound,
  instrumental,
  ready,
  invalid
}

enum PlayAlongChordStatus {
  notRequested,
  pending,
  ready,
  failed,
  unavailable,
  invalid
}

enum PlayAlongLyricProvider { amll, lrclib }

enum PlayAlongLyricTiming { line, word }

final class LyricWord {
  const LyricWord._(this.startMs, this.endMs, this.text);
  final int startMs, endMs;
  final String text;
}

final class LyricLine {
  const LyricLine._(this.startMs, this.endMs, this.text, this.words);
  final int startMs, endMs;
  final String text;
  final List<LyricWord> words;
}

final class PlayAlongLyrics {
  const PlayAlongLyrics._(
      this.provider, this.providerId, this.timing, this.lines);
  final PlayAlongLyricProvider provider;
  final String providerId;
  final PlayAlongLyricTiming timing;
  final List<LyricLine> lines;
}

final class PlayAlongLyricLane {
  const PlayAlongLyricLane._(this.status, [this.cues]);
  final PlayAlongLyricStatus status;
  final PlayAlongLyrics? cues;
}

final class ChordSegment {
  const ChordSegment._(this.startMs, this.endMs, this.symbol);
  final int startMs, endMs;
  final String symbol;
}

final class PlayAlongChordChart {
  const PlayAlongChordChart._(
      this.analyzerVersion, this.durationMs, this.segments);
  String get analyzer => 'chordino';
  final String analyzerVersion;
  final int durationMs;
  final List<ChordSegment> segments;
}

final class PlayAlongChordLane {
  const PlayAlongChordLane._(this.status, [this.chart]);
  final PlayAlongChordStatus status;
  final PlayAlongChordChart? chart;
}

final class PlayAlongDocument {
  const PlayAlongDocument._(
      {required this.trackId,
      required this.sourceRevision,
      required this.lyricRevision,
      required this.durationMs,
      required this.lyrics,
      required this.chords});

  final int trackId, durationMs;
  final String sourceRevision;
  final String? lyricRevision;
  final PlayAlongLyricLane lyrics;
  final PlayAlongChordLane chords;

  factory PlayAlongDocument.fromJson(
    Map<String, dynamic> root, {
    required int trackId,
    required String expectedSourceRevision,
  }) {
    if (root['track_id'] is! int ||
        root['track_id'] != trackId ||
        trackId <= 0) {
      throw const PlayAlongException(PlayAlongFailure.invalidResponse);
    }
    final revision = parsePlaybackRevision(root['source_revision']);
    // Go uses the empty string for an unqualified legacy source. It still
    // cannot attach to this already qualified playback occurrence.
    if (revision != expectedSourceRevision || revision == null) {
      throw const PlayAlongException(PlayAlongFailure.sourceChanged);
    }
    final duration = root['duration_ms'];
    if (duration is! int || duration < 0 || duration > 0x7fffffff) {
      throw const PlayAlongException(PlayAlongFailure.invalidResponse);
    }
    final wireLyricRevision = root['lyric_revision'];
    final lyricRevision = parsePlaybackRevision(wireLyricRevision);
    PlayAlongLyricLane lyrics;
    try {
      if (wireLyricRevision != null &&
          wireLyricRevision != '' &&
          lyricRevision == null) {
        throw const FormatException();
      }
      lyrics = _lyrics(_object(root['lyrics']), duration, lyricRevision);
    } on FormatException {
      lyrics = const PlayAlongLyricLane._(PlayAlongLyricStatus.invalid);
    }
    PlayAlongChordLane chords;
    try {
      chords = _chords(_object(root['chords']), duration);
    } on FormatException {
      chords = const PlayAlongChordLane._(PlayAlongChordStatus.invalid);
    }
    return PlayAlongDocument._(
        trackId: trackId,
        sourceRevision: revision,
        lyricRevision: lyricRevision,
        durationMs: duration,
        lyrics: lyrics,
        chords: chords);
  }

  /// Call only after comparing the captured playback lifetimes. A passive
  /// poll may retain ready lyrics from exactly the same independent revision.
  PlayAlongDocument retainLyricsFrom(PlayAlongDocument previous) =>
      lyrics.status == PlayAlongLyricStatus.notRequested &&
              previous.lyrics.status == PlayAlongLyricStatus.ready &&
              trackId == previous.trackId &&
              sourceRevision == previous.sourceRevision &&
              durationMs == previous.durationMs &&
              lyricRevision != null &&
              lyricRevision == previous.lyricRevision
          ? PlayAlongDocument._(
              trackId: trackId,
              sourceRevision: sourceRevision,
              lyricRevision: lyricRevision,
              durationMs: durationMs,
              lyrics: previous.lyrics,
              chords: chords)
          : this;
}

enum ChordRequestStatus {
  pending,
  alreadyReady,
  unavailable,
  failed,
  notRequested,
  busy
}

/// A POST receipt never publishes a chart. Read the qualified GET to display one.
final class ChordRequestReceipt {
  const ChordRequestReceipt._(this.status, [this.retryAfter]);
  const ChordRequestReceipt.busy(Duration retryAfter)
      : this._(ChordRequestStatus.busy, retryAfter);

  final ChordRequestStatus status;
  final Duration? retryAfter;

  factory ChordRequestReceipt.fromJson(int code, Map<String, dynamic> root) {
    try {
      final lane = _chords(root, null);
      final status = switch ((code, lane.status)) {
        (202, PlayAlongChordStatus.pending) => ChordRequestStatus.pending,
        (200, PlayAlongChordStatus.ready) => ChordRequestStatus.alreadyReady,
        (200, PlayAlongChordStatus.unavailable) =>
          ChordRequestStatus.unavailable,
        (200, PlayAlongChordStatus.failed) => ChordRequestStatus.failed,
        (200, PlayAlongChordStatus.notRequested) =>
          ChordRequestStatus.notRequested,
        _ => throw const FormatException(),
      };
      return ChordRequestReceipt._(status);
    } on FormatException {
      throw const PlayAlongException(PlayAlongFailure.invalidResponse);
    }
  }
}

const _maxLyricMs = 3600000;
const _maxChordMs = 900000;
final _providerId = RegExp(r'^[1-9][0-9]{0,18}$');
final _analyzerVersion = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._+\-]{0,63}$');
final _chordSymbol =
    RegExp(r'^(N|[A-G][#b]?(m7b5|maj7|m[67]?|[67]|dim|aug)?(/[A-G][#b]?)?)$');

PlayAlongLyricLane _lyrics(
    Map<String, dynamic> root, int duration, String? revision) {
  final status = switch (root['status']) {
    'not_requested' => PlayAlongLyricStatus.notRequested,
    'unavailable' => PlayAlongLyricStatus.unavailable,
    'retryable' => PlayAlongLyricStatus.retryable,
    'not_found' => PlayAlongLyricStatus.notFound,
    'instrumental' => PlayAlongLyricStatus.instrumental,
    'ready' => PlayAlongLyricStatus.ready,
    _ => throw const FormatException(),
  };
  if (status != PlayAlongLyricStatus.ready) {
    if (root.containsKey('cues')) throw const FormatException();
    return PlayAlongLyricLane._(status);
  }
  if (revision == null || duration < 1 || duration > _maxLyricMs) {
    throw const FormatException();
  }
  final cues = _object(root['cues']);
  final provider = switch ((cues['provider'], cues['match'])) {
    ('amll', 'isrc') => PlayAlongLyricProvider.amll,
    ('lrclib', 'metadata') => PlayAlongLyricProvider.lrclib,
    _ => throw const FormatException(),
  };
  final providerId = _text(cues, 'provider_id', 19);
  if (!_providerId.hasMatch(providerId) ||
      int.tryParse(providerId) == null ||
      (cues.containsKey('instrumental') && cues['instrumental'] != false)) {
    throw const FormatException();
  }
  final timing = switch (cues['timing']) {
    'line' => PlayAlongLyricTiming.line,
    'word' => PlayAlongLyricTiming.word,
    _ => throw const FormatException(),
  };
  var previous = 0;
  var wordCount = 0;
  final lines = <LyricLine>[];
  for (final value in _rows(cues, 'lines', 512)) {
    final row = _object(value);
    final start = _number(row, 'start_ms', previous, duration - 1);
    previous = start;
    final end = _number(row, 'end_ms', start + 1, duration);
    final text = _text(row, 'text', 2048, lyric: true);
    if (text.trim().isEmpty) throw const FormatException();
    final words = <LyricWord>[];
    if (timing == PlayAlongLyricTiming.word) {
      var previousWord = start;
      for (final value in _rows(row, 'words', 160)) {
        if (++wordCount > 4096) throw const FormatException();
        final word = _object(value);
        final from = _number(word, 'start_ms', previousWord, end - 1);
        previousWord = from;
        words.add(LyricWord._(from, _number(word, 'end_ms', from + 1, end),
            _text(word, 'text', 2048, lyric: true)));
      }
      if (words.map((w) => w.text).join().trim() != text.trim()) {
        throw const FormatException();
      }
    } else if (row.containsKey('words')) {
      throw const FormatException();
    }
    lines.add(LyricLine._(start, end, text, List.unmodifiable(words)));
  }
  return PlayAlongLyricLane._(
      status,
      PlayAlongLyrics._(
          provider, providerId, timing, List.unmodifiable(lines)));
}

PlayAlongChordLane _chords(Map<String, dynamic> root, int? sourceDuration) {
  final status = switch (root['status']) {
    'not_requested' => PlayAlongChordStatus.notRequested,
    'pending' => PlayAlongChordStatus.pending,
    'ready' => PlayAlongChordStatus.ready,
    'failed' => PlayAlongChordStatus.failed,
    'unavailable' => PlayAlongChordStatus.unavailable,
    _ => throw const FormatException(),
  };
  if (status != PlayAlongChordStatus.ready) {
    if (root.containsKey('chart')) throw const FormatException();
    return PlayAlongChordLane._(status);
  }
  final chart = _object(root['chart']);
  final duration = _number(chart, 'duration_ms', 1, _maxChordMs);
  final version = _text(chart, 'analyzer_version', 64);
  if (chart['analyzer'] != 'chordino' ||
      !_analyzerVersion.hasMatch(version) ||
      (sourceDuration != null &&
          (sourceDuration < 1 ||
              sourceDuration > _maxChordMs ||
              (duration - sourceDuration).abs() > 1000))) {
    throw const FormatException();
  }
  var priorEnd = 0;
  final segments = <ChordSegment>[];
  for (final value in _rows(chart, 'segments', 3500)) {
    final row = _object(value);
    final start = _number(row, 'start_ms', priorEnd, duration - 1);
    final end = _number(row, 'end_ms', start + 1, duration);
    priorEnd = end;
    final symbol = _text(row, 'symbol', 20);
    if (!_chordSymbol.hasMatch(symbol)) throw const FormatException();
    segments.add(ChordSegment._(start, end, symbol));
  }
  return PlayAlongChordLane._(status,
      PlayAlongChordChart._(version, duration, List.unmodifiable(segments)));
}

Map<String, dynamic> _object(Object? value) =>
    value is Map<String, dynamic> ? value : throw const FormatException();

List<dynamic> _rows(Map<String, dynamic> row, String key, int max) {
  final value = row[key];
  if (value is! List || value.isEmpty || value.length > max) {
    throw const FormatException();
  }
  return value;
}

int _number(Map<String, dynamic> row, String key, int min, int max) {
  final value = row[key];
  if (value is! int || value < min || value > max) {
    throw const FormatException();
  }
  return value;
}

String _text(Map<String, dynamic> row, String key, int max,
    {bool lyric = false}) {
  final value = row[key];
  if (value is! String ||
      value.isEmpty ||
      value.length > max ||
      utf8.encode(value).length > max) {
    throw const FormatException();
  }
  for (final c in value.codeUnits) {
    if ((c < 32 || c >= 127 && c < 160) && !(lyric && (c == 9 || c == 10))) {
      throw const FormatException();
    }
  }
  return value;
}
