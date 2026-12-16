import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../audio/audio_file_extension.dart';
import '../audio/local_audio_artifact_resolver.dart';
import '../audio/signed_audio_url_service.dart';
import '../download/download_service.dart'
    show AudioArtifactDownloader, defaultAudioArtifactDownloader;
import '../utils/file_utils.dart';
import 'playback_cache_entry.dart';
import 'playback_cache_store.dart';

// The byte-fetch contract is part of this manager's public constructor surface,
// so callers (and tests) can name it without importing the download package.
export '../download/download_service.dart' show AudioArtifactDownloader;

/// Resolves the on-device directory the playback cache stores artifacts in.
/// Injected so tests can target a temp directory instead of `path_provider`.
typedef PlaybackCacheDirectoryProvider = Future<String> Function();

/// Default cap for the playback cache. Small enough to keep a dogfood device
/// honest and to make eviction observable in tests when overridden lower.
const int defaultPlaybackCacheMaxBytes = 512 * 1024 * 1024;

/// The composite cache identity for a signed audio descriptor: the descriptor
/// metadata that survives signed-URL re-issuance (track id, storage key version,
/// ETag, object location) joined into one string. Stable across many short-lived
/// signed URLs for the same object; different after a backend object
/// replacement.
///
/// The store indexes the current version by track id; leased older versions
/// retain their distinct paths in the manager's retirement registry. Legacy
/// staleness at play time is decided field-by-field via
/// [PlaybackCacheEntry.isStaleAgainstDescriptor] (so an omitted field is no
/// signal, not a key mismatch). This composite is the canonical human/equality
/// view of that identity.
String playbackCacheKey(SignedAudioDescriptor descriptor) {
  final parts = <String>['track:${descriptor.trackId}'];
  final skv = descriptor.storageKeyVersion;
  if (skv != null && skv.isNotEmpty) parts.add('skv:$skv');
  final etag = descriptor.etag;
  if (etag != null && etag.isNotEmpty) parts.add('etag:$etag');
  final obj = audioObjectIdentity(descriptor.url);
  if (obj != null) parts.add('obj:$obj');
  return parts.join('|');
}

/// The stable object location of a (signed) audio URL: scheme, host, and path
/// with the volatile query (signature, expiry) and fragment dropped. Returns
/// null when [url] has no usable location.
String? audioObjectIdentity(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  if (uri.authority.isEmpty && uri.path.isEmpty) return null;
  final scheme = uri.scheme.isEmpty ? '' : '${uri.scheme}://';
  return '$scheme${uri.authority}${uri.path}';
}

/// One independent pin on verified cache-owned bytes. Release only after the
/// decoder/transport has stopped using the path. Release is idempotent.
class PlaybackCacheLease {
  final String localPath;
  final int sizeBytes;
  final Future<void> Function() _onRelease;
  Future<void>? _released;

  PlaybackCacheLease._(this.localPath, this.sizeBytes, this._onRelease);

  Future<void> release() => _released ??= _onRelease();
}

/// Process-local identity of one admitted MP3 cache row. A retained pathname
/// alone cannot survive eviction and a later warm at the same filename.
final class QueueMp3CacheRow {
  const QueueMp3CacheRow._(this.path, this._current, this._acquire);

  final String path;
  final bool Function() _current;
  final Future<PlaybackCacheLease?> Function(bool Function()? stillAuthorized)
      _acquire;

  bool get isCurrent => _current();
  Future<PlaybackCacheLease?> acquire({bool Function()? stillAuthorized}) =>
      _acquire(stillAuthorized);
}

/// Snapshot of clear completion. Pinned files are retired, not deleted, until
/// their last owner releases. Failed deletions are reported, never called done.
class PlaybackCacheClearResult {
  final int deferredFiles;
  final int deferredBytes;
  final int failedFiles;
  final int pendingTransfers;

  const PlaybackCacheClearResult({
    required this.deferredFiles,
    required this.deferredBytes,
    this.failedFiles = 0,
    this.pendingTransfers = 0,
  });

  bool get isComplete =>
      deferredFiles == 0 && failedFiles == 0 && pendingTransfers == 0;
}

/// Bounded, evictable cache of recently/near-future playback artifacts.
///
/// Separate from explicit offline downloads in every dimension — own store, own
/// directory, own model — so eviction and [clear] can never delete a user's
/// downloads. A valid explicit download always wins: [warm] refuses to cache a
/// track that already has one (no duplication), and the resolver consults this
/// cache only for tracks without a download.
///
/// All disk work is best-effort: a cache failure (warm error, missing dir, IO
/// error) must never break playback — it degrades to a normal signed-URL fetch.
class PlaybackCacheManager {
  final PlaybackCacheStore _store;
  final AudioArtifactDownloader _downloader;
  final PlaybackCacheDirectoryProvider _cacheDirectoryProvider;

  /// Explicit-download resolver, consulted so cache warming never duplicates a
  /// user-owned download. Optional: when absent, the resolver's download-first
  /// ordering is the only guard.
  final LocalAudioArtifactResolver? _explicitDownloads;

  /// Hard upper bound on total committed cache bytes.
  final int maxBytes;

  final DateTime Function() _clock;

  /// Transfers share only an identical immutable identity, never just a track.
  final Map<String, Future<void>> _warming = {};
  final Map<int, Future<void>> _trackTails = {};
  final Map<String, CancelToken> _transfers = {};
  int _epoch = 0;
  final Map<int, int> _incoming = {};

  /// Reserves incoming bytes across warm -> verification -> pin acquisition.
  /// Null means unavailable (including insufficient room beside active leases).
  Future<PlaybackCacheLease?> warmAndAcquire(
    int trackId,
    SignedAudioDescriptor descriptor, {
    CancelToken? cancelToken,
  }) async {
    if (trackId != descriptor.trackId || cancelToken?.isCancelled == true) {
      return null;
    }
    final epoch = _epoch;
    _incoming[trackId] = (_incoming[trackId] ?? 0) + 1;
    try {
      final warming = warm(trackId, descriptor);
      if (cancelToken == null) {
        await warming;
      } else {
        await Future.any<void>([
          warming,
          cancelToken.whenCancel.then<void>((_) {}),
        ]);
      }
      return await _commit(() async {
        if (epoch != _epoch || cancelToken?.isCancelled == true) return null;
        return _acquire(trackId, descriptor);
      });
    } finally {
      final remaining = (_incoming[trackId] ?? 1) - 1;
      if (remaining == 0) {
        _incoming.remove(trackId);
      } else {
        _incoming[trackId] = remaining;
      }
    }
  }

  /// Acquire a byte-qualified stored rendition without replacing ordinary
  /// Queue's track-keyed row. A differing rendition lives only as a lease.
  Future<PlaybackCacheLease?> acquireExactStored(
      SignedAudioDescriptor descriptor, CancelToken cancel,
      {bool Function()? stillCurrent}) async {
    final size = descriptor.sizeBytes;
    final digest = descriptor.sourceSha256;
    if (size == null ||
        size <= 0 ||
        size > maxBytes ||
        digest == null ||
        descriptor.isExpired() ||
        cancel.isCancelled) {
      return null;
    }
    final epoch = _epoch;
    bool current() =>
        epoch == _epoch &&
        !cancel.isCancelled &&
        !descriptor.isExpired() &&
        (stillCurrent?.call() ?? true);
    Future<bool> verified(File file) async =>
        current() &&
        await file.exists() &&
        await file.length() == size &&
        'sha256:${await sha256.bind(file.openRead(0, size)).first}' == digest &&
        current();

    final transfer = 'exact:${_nextFileId++}';
    _transfers[transfer] = cancel;
    try {
      final cached = await _commit(() async {
        if (!current()) return null;
        final row = await _readCacheRow(descriptor.trackId);
        if (row == null ||
            _isUninstalledWarm(row) ||
            row.fileSizeBytes != size ||
            row.isStaleAgainstDescriptor(
                etag: descriptor.etag,
                storageKeyVersion: descriptor.storageKeyVersion,
                sizeBytes: size,
                urlIdentity: audioObjectIdentity(descriptor.url))) {
          return null;
        }
        return _pin(row);
      });
      if (cached != null) {
        var retained = false;
        try {
          retained = await verified(File(cached.localPath));
          if (retained) return cached;
        } finally {
          if (!retained) await cached.release();
        }
      }
      // The Downloads owner can remove or replace its file independently.
      // Copy into a private lease, then verify that snapshot against the new
      // signed digest. Never lend the mutable device path to a deck.
      final downloads = _explicitDownloads;
      if (downloads != null && current()) {
        try {
          final path = await downloads.localAudioPath(descriptor.trackId);
          if (path != null && current()) {
            final copy = await _downloadDetached(
                descriptor, size, cancel, current, verified,
                local: File(path));
            if (copy != null) return copy;
          }
        } on Exception {
          // A failed device lookup or concurrent removal is a cache miss.
        }
      }
      if (!current()) return null;
      return await _downloadDetached(
          descriptor, size, cancel, current, verified);
    } catch (_) {
      return null;
    } finally {
      _transfers.remove(transfer);
    }
  }

  /// Caller owns the cancellable transfer. The pin is private and does not
  /// replace or evict an ordinary playback row.
  Future<PlaybackCacheLease?> _downloadDetached(
      SignedAudioDescriptor descriptor,
      int size,
      CancelToken cancel,
      bool Function() current,
      Future<bool> Function(File) verified,
      {File? local}) async {
    if (!current()) return null;
    String? part;
    try {
      final dir = await _cacheDirectoryProvider();
      await Directory(dir).create(recursive: true);
      final extension = audioFileExtension(descriptor);
      final path = p.join(dir, 'exact-${_nextFileId++}.$extension');
      final staged = File(part = '$path.part');
      if (!current()) return null;
      if (local != null) {
        if (await local.length() != size || !current()) return null;
        await local
            .openRead(0, size)
            .takeWhile((_) => current())
            .pipe(staged.openWrite());
      } else {
        await _downloader(descriptor.url, staged.path, cancelToken: cancel,
            onProgress: (received, _) {
          if (received > size && !cancel.isCancelled) cancel.cancel();
        });
      }
      if (!await verified(staged)) return null;
      return await _commit(() async {
        final bytes = await _committedRowBytes() +
            _retired.values.fold<int>(0, (sum, e) => sum + e.fileSizeBytes);
        // Do not evict an ordinary playback row to make this lease fit.
        if (!current() || bytes + size > maxBytes) return null;
        await staged.rename(path);
        final entry = PlaybackCacheEntry(
            trackId: descriptor.trackId,
            localPath: path,
            fileSizeBytes: size,
            lastAccessedAt: _clock().toUtc());
        _retired[path] = entry; // Accounted until the last native lease drains.
        if (!current()) {
          await _deleteRetired(entry);
          return null;
        }
        return _pin(entry);
      });
    } finally {
      if (part != null) await deleteFileQuietly(part);
    }
  }

  /// Waits for transfers already scheduled for this track; starts no download.
  /// Useful to keep bounded worker slots occupied after subscriber cancellation.
  Future<void> waitForPendingWarm(int trackId) =>
      _trackTails[trackId] ?? Future<void>.value();

  /// Serializes commit/eviction critical sections (see [_commit]).
  Future<void> _commitChain = Future<void>.value();

  final Map<String, int> _pins = {};
  // The SQLite surface intentionally retains one current row per track. Older
  // leased versions live here until release; process death also ends all leases.
  final Map<String, PlaybackCacheEntry> _retired = {};
  final _invalidating = <String>{};
  // A delete whose row and inventory readbacks both failed still owns its
  // exact path. Do not treat it as either a hit or free capacity until readback.
  final _unresolvedDeletes = <String, PlaybackCacheEntry>{};
  String? _queueWavePath;
  int _nextFileId = DateTime.now().microsecondsSinceEpoch;

  // One identity per live row observed by Queue resolution, not a tombstone
  // per historical path. Invalidation permanently retires existing captures.
  final _queueMp3Rows =
      <String, ({PlaybackCacheEntry row, Object generation})>{};
  // A failed metadata deletion must not let a later healthy touch grant the
  // same bad row. Match the persisted identity, not just its track or path.
  final _knownCorruptRows = <int, PlaybackCacheEntry>{};
  // A metadata reservation is not a hit. If cleanup cannot settle, this
  // single slot fences that exact row and prevents further warm publications.
  PlaybackCacheEntry? _uninstalledWarm;

  bool _isUninstalledWarm(PlaybackCacheEntry row) {
    final reserved = _uninstalledWarm;
    return reserved != null && _rowIdentity(row) == _rowIdentity(reserved);
  }

  Future<int> _committedRowBytes() async {
    if (_uninstalledWarm == null && _unresolvedDeletes.isEmpty) {
      return _store.totalSizeBytes();
    }
    return (await _readCacheRows()).fold<int>(0,
        (sum, row) => sum + (_isUninstalledWarm(row) ? 0 : row.fileSizeBytes));
  }

  Future<QueueMp3CacheRow?> lookupQueueMp3(
          int trackId, SignedAudioDescriptor descriptor) =>
      _commit(() async {
        final epochCurrent = captureQueueSourceEpoch();
        final path = await _get(trackId, descriptor);
        if (path == null || !epochCurrent()) return null;
        try {
          final row = await _store.getEntry(trackId);
          if (row == null ||
              row.localPath != path ||
              _isKnownCorrupt(row) ||
              !epochCurrent() ||
              !_queueMp3RowCurrent(path)) {
            return null;
          }
          final prior = _queueMp3Rows[path];
          final generation =
              prior != null && _rowIdentity(prior.row) == _rowIdentity(row)
                  ? prior.generation
                  : Object();
          _queueMp3Rows[path] = (row: row, generation: generation);
          bool current() =>
              epochCurrent() &&
              identical(_queueMp3Rows[path]?.generation, generation) &&
              _queueMp3RowCurrent(path);
          void retire() {
            if (current()) _queueMp3Rows.remove(path);
          }

          return QueueMp3CacheRow._(
              path,
              current,
              (stillAuthorized) => _acquireObservedQueueRow(
                  row,
                  descriptor,
                  () => current() && (stillAuthorized?.call() ?? true),
                  retire));
        } catch (_) {
          return null;
        }
      });

  Future<PlaybackCacheLease?> _acquireObservedQueueRow(
          PlaybackCacheEntry observed,
          SignedAudioDescriptor descriptor,
          bool Function() current,
          void Function() retire) =>
      _commit(() async {
        Future<PlaybackCacheEntry?> sameRow() async {
          final row = await _store.getEntry(observed.trackId);
          if (!current()) return null;
          if (row == null || _rowIdentity(row) != _rowIdentity(observed)) {
            // Retire the capture only, not a same-path successor's metadata
            // or any bytes no longer attached to the observed row.
            retire();
            return null;
          }
          return row;
        }

        if (!current()) return null;
        try {
          final row = await sameRow();
          // Keep ordinary lookup policy for sparse legacy metadata. Unlike
          // native qualification, this proves the *same observed row*, not
          // that sparse metadata is strong enough to certify decoded extent.
          if (row == null || !await _hasQueueMp3File(row) || !current()) {
            return null;
          }
          try {
            await _store.touchEntry(row.trackId, _clock().toUtc());
          } catch (_) {
            // Recency is advisory, but a failed write is not proof that only
            // recency changed. Re-read the row and verify the descriptor's
            // bytes inside the same eviction/replacement critical section.
            if (!current()) return null;
            final retained = await sameRow();
            if (retained == null) return null;
            final check =
                await _checkQueueMp3Bytes(retained, descriptor, current);
            if (check == null || !current()) return null;
            // Revalidate the persisted identity after byte I/O, even for a
            // mismatch. Clear/issuer retirement can run during the read.
            final verified = await sameRow();
            if (verified == null || !current()) return null;
            final file = File(verified.localPath);
            // This final cheap stat is synchronous so no other continuation
            // can run between the persisted-row read and invalidation.
            if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
                    FileSystemEntityType.file ||
                !_sameQueueMp3File(check.stat, file.statSync())) return null;
            if (!check.matches) {
              _knownCorruptRows[verified.trackId] = verified;
              await _invalidate(verified);
              return null;
            }
          }
          return current() ? _pin(row) : null;
        } catch (_) {
          return null;
        }
      });

  Future<bool> _hasQueueMp3File(PlaybackCacheEntry row) async =>
      row.fileSizeBytes > 0 &&
      await FileSystemEntity.type(row.localPath, followLinks: false) ==
          FileSystemEntityType.file &&
      await File(row.localPath).length() == row.fileSizeBytes;

  // Null is unproven, not corruption (including partial reads, missing
  // checksum, or authority retired during I/O). Only a complete mismatch
  // on the same stored bytes may evict.
  Future<({bool matches, FileStat stat})?> _checkQueueMp3Bytes(
      PlaybackCacheEntry row,
      SignedAudioDescriptor descriptor,
      bool Function() current) async {
    final size = row.fileSizeBytes;
    final sourceSha256 = descriptor.sourceSha256;
    final etag = descriptor.etag;
    if (size != descriptor.sizeBytes ||
        size > maxBytes ||
        (sourceSha256 == null && (etag == null || !_md5Tag.hasMatch(etag))) ||
        !await _hasQueueMp3File(row) ||
        !current()) {
      return null;
    }
    final file = File(row.localPath);
    final before = await file.stat();
    if (before.type != FileSystemEntityType.file ||
        before.size != size ||
        !current()) {
      return null;
    }
    var received = 0;
    final input = file.openRead(0, size).map((bytes) {
      received += bytes.length;
      return bytes;
    });
    final matches = sourceSha256 != null
        ? 'sha256:${await sha256.bind(input).first}' == sourceSha256
        : (await md5.bind(input).first).toString() == etag;
    if (received != size || !current() || !await _hasQueueMp3File(row)) {
      return null;
    }
    final after = await file.stat();
    if (!current() || !_sameQueueMp3File(before, after)) return null;
    return (matches: matches, stat: after);
  }

  static bool _sameQueueMp3File(FileStat before, FileStat after) =>
      after.type == before.type &&
      after.size == before.size &&
      after.modified == before.modified &&
      after.changed == before.changed;

  static final _md5Tag = RegExp(r'^[a-f0-9]{32}$');

  bool _isKnownCorrupt(PlaybackCacheEntry row) {
    final known = _knownCorruptRows[row.trackId];
    return known != null && _rowIdentity(known) == _rowIdentity(row);
  }

  static (int, String, int, String?, String?, int?, String?) _rowIdentity(
          PlaybackCacheEntry row) =>
      (
        row.trackId,
        row.localPath,
        row.fileSizeBytes,
        row.etag,
        row.storageKeyVersion,
        row.expectedSizeBytes,
        row.urlIdentity
      );

  bool Function() captureQueueSourceEpoch() {
    final epoch = _epoch;
    return () => epoch == _epoch;
  }

  /// Use the Library signer's exact-source lease, not an ordinary Queue grant.
  /// The same bounded worker and two-pin lifetime apply to both routes.
  Future<({PlaybackCacheLease pin, bool Function() current})?>
      prepareExactLibraryMp3(
    SignedAudioDescriptor descriptor,
    CancelToken cancel,
    bool Function() stillCurrent,
    Future<int?> Function(String input, String output, int limit) derive,
  ) async {
    final uri = Uri.parse(descriptor.url);
    if (descriptor.librarySourceRevision == null ||
        audioFileExtension(descriptor) != 'mp3' ||
        !_md5Tag.hasMatch(descriptor.etag ?? '') ||
        (descriptor.sizeBytes ?? 0) > 32 * 1024 * 1024 ||
        !(uri.isScheme('https') ||
            uri.isScheme('http') &&
                const {'127.0.0.1', 'localhost', '::1'}.contains(uri.host))) {
      return null;
    }
    final epochCurrent = captureQueueSourceEpoch();
    bool current() =>
        epochCurrent() &&
        !cancel.isCancelled &&
        !descriptor.isExpired() &&
        stillCurrent();
    final input =
        await acquireExactStored(descriptor, cancel, stillCurrent: current);
    return input == null
        ? null
        : _preparePinnedQueueMp3(descriptor.trackId, input, current, derive);
  }

  /// Qualify the exact installed cache row without fetching or replacing it.
  Future<({PlaybackCacheLease pin, bool Function() current})?>
      prepareCachedQueueMp3(
    String path,
    SignedAudioDescriptor descriptor,
    bool Function() stillCurrent,
    Future<int?> Function(String input, String output, int limit) derive,
  ) async {
    bool current() =>
        stillCurrent() &&
        hasIssuedCachedMp3Grant(descriptor) &&
        _queueMp3RowCurrent(path);
    if (!current()) return null;
    final input = await _pinQueueMp3Row(descriptor, current, path: path);
    return input == null
        ? null
        : _preparePinnedQueueMp3(descriptor.trackId, input, current, derive);
  }

  /// Join the existing ordinary warm, or fetch one detached exact-size input
  /// if it produced no matching row. Only the derived, checksum-qualified WAV
  /// can be submitted to the mixer. Neither lease changes the installed URL.
  Future<({PlaybackCacheLease pin, bool Function() current})?>
      prepareColdQueueMp3(
    SignedAudioDescriptor descriptor,
    bool Function() stillCurrent,
    Future<int?> Function(String input, String output, int limit) derive,
  ) async {
    final epochCurrent = captureQueueSourceEpoch();
    final size = descriptor.sizeBytes;
    bool current() =>
        epochCurrent() &&
        stillCurrent() &&
        hasIssuedColdQueueMp3Grant(descriptor);
    if (size == null || size > maxBytes || !current()) return null;
    final cancel = CancelToken();
    bool fetching() => !cancel.isCancelled && current();
    final transfer = 'dj-mp3:${_nextFileId++}';
    _transfers[transfer] = cancel;
    final deadline = Timer(const Duration(seconds: 20), cancel.cancel);
    // Route/selection retirement does not own the shared speculative download.
    // Cancel only this subscriber or its detached transfer.
    final watch = Timer.periodic(const Duration(milliseconds: 75), (_) {
      if (!cancel.isCancelled && !current()) cancel.cancel();
    });
    PlaybackCacheLease? input;
    String? warmPath;
    try {
      await Future.any<void>([
        waitForPendingWarm(descriptor.trackId),
        cancel.whenCancel.then<void>((_) {}),
      ]);
      if (!fetching()) return null;
      input = await _pinQueueMp3Row(descriptor, fetching);
      warmPath = input?.localPath;
      input ??= await _downloadDetached(descriptor, size, cancel, fetching,
          (file) async => await file.length() == size);
    } catch (_) {
      return null;
    } finally {
      watch.cancel();
      deadline.cancel();
      _transfers.remove(transfer);
    }
    if (input == null) return null;
    return _preparePinnedQueueMp3(
        descriptor.trackId,
        input,
        () => fetching() && (warmPath == null || _queueMp3RowCurrent(warmPath)),
        derive);
  }

  bool _queueMp3RowCurrent(String path) =>
      !_retired.containsKey(path) &&
      !_invalidating.contains(path) &&
      !_unresolvedDeletes.containsKey(path);

  Future<PlaybackCacheLease?> _pinQueueMp3Row(
    SignedAudioDescriptor descriptor,
    bool Function() current, {
    String? path,
  }) =>
      _commit(() async {
        try {
          final row = await _readCacheRow(descriptor.trackId);
          if (!current() ||
              row == null ||
              _isUninstalledWarm(row) ||
              path != null && row.localPath != path ||
              !_queueMp3RowCurrent(row.localPath) ||
              _isKnownCorrupt(row) ||
              row.fileSizeBytes != descriptor.sizeBytes ||
              row.etag != descriptor.etag ||
              row.isStaleAgainstDescriptor(
                  etag: descriptor.etag,
                  storageKeyVersion: descriptor.storageKeyVersion,
                  sizeBytes: descriptor.sizeBytes,
                  urlIdentity: audioObjectIdentity(descriptor.url))) {
            return null;
          }
          return _pin(row);
        } catch (_) {
          return null;
        }
      });

  /// The decoder closes its private WAV before acknowledging it. Both pins
  /// then belong to the same native admission/drain lifetime.
  Future<({PlaybackCacheLease pin, bool Function() current})?>
      _preparePinnedQueueMp3(
    int trackId,
    PlaybackCacheLease encoded,
    bool Function() current,
    Future<int?> Function(String input, String output, int limit) derive,
  ) async {
    if (_queueWavePath != null || !current()) {
      await encoded.release();
      return null;
    }
    final path = encoded.localPath;
    final directory = p.dirname(path);
    final output =
        _queueWavePath = p.join(directory, 'dj-pcm-${_nextFileId++}.wav');
    var made = false, retained = false;
    try {
      if (await _cacheDirectoryProvider() != directory ||
          await Directory(directory).resolveSymbolicLinks() != directory ||
          await FileSystemEntity.type(output, followLinks: false) !=
              FileSystemEntityType.notFound) {
        return null;
      }
      final limit =
          (maxBytes - await currentSizeBytes()).clamp(0, 128 * 1024 * 1024);
      if (!current() || limit <= 44) return null;
      final bytes = await derive(path, output, limit);
      made = bytes != null;
      if (bytes == null || bytes <= 44 || bytes > limit || !current()) {
        return null;
      }
      return await _commit(() async {
        if (await FileSystemEntity.type(output, followLinks: false) !=
                FileSystemEntityType.file ||
            await File(output).length() != bytes ||
            await _committedRowBytes() +
                    _retired.values
                        .fold<int>(0, (sum, e) => sum + e.fileSizeBytes) +
                    bytes >
                maxBytes ||
            !current()) {
          return null;
        }
        final row = PlaybackCacheEntry(
            trackId: trackId,
            localPath: output,
            fileSizeBytes: bytes,
            lastAccessedAt: _clock().toUtc());
        _retired[output] = row; // Private lease, never a playback-cache hit.
        final wave = _pin(row);
        retained = true;
        return (
          pin: PlaybackCacheLease._(output, bytes, () async {
            try {
              await wave.release();
            } finally {
              await encoded.release();
            }
          }),
          current: current
        );
      });
    } catch (_) {
      return null;
    } finally {
      try {
        if (!retained) {
          if (made) await deleteFileQuietly(output);
          await encoded.release();
        }
      } finally {
        _queueWavePath = null;
      }
    }
  }

  Future<PlaybackCacheLease?> acquire(
    int trackId,
    SignedAudioDescriptor descriptor,
  ) =>
      _commit(() => _acquire(trackId, descriptor));

  Future<PlaybackCacheLease?> _acquire(
    int trackId,
    SignedAudioDescriptor descriptor,
  ) async {
    if (trackId != descriptor.trackId) return null;
    final path = await _get(trackId, descriptor);
    if (path == null) return null;
    final entry = (await _store.getEntry(trackId))!;
    return _pin(entry);
  }

  /// Pins an already-resolved path only if it exactly names a verified current
  /// cache row. No basename/track-id inference and no external-file ownership.
  /// Failed verification leaves both the row and bytes untouched.
  Future<PlaybackCacheLease?> acquirePath(String path, {int? trackId}) =>
      _commit(() async {
        try {
          final entries = trackId == null
              ? await _readCacheRows()
              : [if (await _readCacheRow(trackId) case final row?) row];
          for (final entry in entries) {
            if (entry.localPath != path) continue;
            if (_isKnownCorrupt(entry) || _isUninstalledWarm(entry)) {
              return null;
            }
            final file = File(path);
            if (!await file.exists()) return null;
            final size = await file.length();
            if (size <= 0 ||
                size != entry.fileSizeBytes ||
                (entry.expectedSizeBytes != null &&
                    entry.expectedSizeBytes! > 0 &&
                    size != entry.expectedSizeBytes)) {
              return null;
            }
            await _store.touchEntry(entry.trackId, _clock().toUtc());
            return _pin(entry);
          }
        } catch (_) {
          // Like descriptor acquisition, store/IO failure cannot claim a pin.
        }
        return null;
      });

  PlaybackCacheLease _pin(PlaybackCacheEntry entry) {
    final path = entry.localPath;
    _pins[path] = (_pins[path] ?? 0) + 1;
    return PlaybackCacheLease._(
        path,
        entry.fileSizeBytes,
        () => _commit(() async {
              final remaining = (_pins[path] ?? 1) - 1;
              if (remaining > 0) {
                _pins[path] = remaining;
              } else {
                _pins.remove(path);
                final retired = _retired[path];
                if (retired != null) {
                  await _deleteRetired(retired);
                } else if (_unresolvedDeletes.containsKey(path)) {
                  try {
                    await _readCacheRows();
                  } catch (_) {
                    // Keep custody for the next successful inventory read.
                  }
                }
              }
            }));
  }

  PlaybackCacheManager({
    required PlaybackCacheStore store,
    this.maxBytes = defaultPlaybackCacheMaxBytes,
    AudioArtifactDownloader? downloader,
    PlaybackCacheDirectoryProvider? cacheDirectoryProvider,
    LocalAudioArtifactResolver? explicitDownloads,
    DateTime Function()? clock,
  })  : _store = store,
        _downloader = downloader ?? defaultAudioArtifactDownloader(),
        _cacheDirectoryProvider =
            cacheDirectoryProvider ?? _defaultCacheDirectoryProvider,
        _explicitDownloads = explicitDownloads,
        _clock = clock ?? DateTime.now;

  static Future<String> _defaultCacheDirectoryProvider() async {
    final base = await getApplicationCacheDirectory();
    final dir = Directory(p.join(base.path, 'playback_cache'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir.path;
  }

  /// Returns the path to valid cached bytes for [trackId] when they still match
  /// [descriptor], else null. A metadata mismatch, a missing file, or a
  /// size mismatch invalidates (removes) the entry so the caller falls back to
  /// the signed URL instead of playing stale bytes. A hit bumps the entry's
  /// recency so it survives eviction longer. This legacy lookup does NOT pin
  /// the file; transports must use [acquire] or [warmAndAcquire] instead.
  Future<String?> get(int trackId, SignedAudioDescriptor descriptor) =>
      _commit(() => _get(trackId, descriptor));

  Future<String?> _get(int trackId, SignedAudioDescriptor descriptor) async {
    try {
      if (trackId != descriptor.trackId) return null;
      final entry = await _readCacheRow(trackId);
      if (entry == null) return null;

      // A failed owner deletion doesn't make the exact quarantined row
      // discoverable or give a speculative get/warm permission to retry it.
      // Check quarantine before the descriptor can classify it as stale.
      if (_isKnownCorrupt(entry) || _isUninstalledWarm(entry)) return null;
      if (entry.isStaleAgainstDescriptor(
        etag: descriptor.etag,
        storageKeyVersion: descriptor.storageKeyVersion,
        sizeBytes: descriptor.sizeBytes,
        urlIdentity: audioObjectIdentity(descriptor.url),
      )) {
        await _invalidate(entry);
        return null;
      }

      final file = File(entry.localPath);
      if (!await file.exists()) {
        await _invalidate(entry);
        return null;
      }
      final actualSize = await file.length();
      if (actualSize <= 0 ||
          actualSize != entry.fileSizeBytes ||
          (descriptor.sizeBytes != null &&
              descriptor.sizeBytes! > 0 &&
              actualSize != descriptor.sizeBytes)) {
        await _invalidate(entry);
        return null;
      }

      // Upgrade only verified legacy rows. Never rename bytes beneath a native
      // decoder's exact-path lease: fall back to HTTP until the last release.
      final extension = audioFileExtension(descriptor);
      if (p.extension(entry.localPath) == '.audio' && extension != 'audio') {
        if (_pins.containsKey(entry.localPath)) return null;
        return await _migrateLegacy(entry, extension);
      }

      await _store.touchEntry(trackId, _clock().toUtc());
      return entry.localPath;
    } catch (error) {
      // Cache hits are an optimization. If disk or store access fails, degrade
      // to normal signed-URL playback rather than crashing resolution.
      if (kDebugMode) {
        debugPrint('Playback cache get failed for track $trackId: $error');
      }
      return null;
    }
  }

  // Runs inside _get's commit lane. Rename costs no extra cache bytes and is
  // reversible if publication fails. Preserve sparse legacy identity exactly;
  // a newer descriptor does not retroactively authenticate missing metadata.
  Future<String?> _migrateLegacy(
      PlaybackCacheEntry entry, String extension) async {
    final dir = await _cacheDirectoryProvider();
    if (!p.equals(p.absolute(p.dirname(entry.localPath)), p.absolute(dir))) {
      return null;
    }
    final target = p.join(dir, '${entry.trackId}-${_nextFileId++}.$extension');
    if (await File(target).exists()) return null;
    final file = await File(entry.localPath).rename(target);
    try {
      await _store.upsertEntry(PlaybackCacheEntry(
        trackId: entry.trackId,
        localPath: target,
        fileSizeBytes: entry.fileSizeBytes,
        etag: entry.etag,
        storageKeyVersion: entry.storageKeyVersion,
        expectedSizeBytes: entry.expectedSizeBytes,
        urlIdentity: entry.urlIdentity,
        lastAccessedAt: _clock().toUtc(),
      ));
    } catch (_) {
      await file.rename(entry.localPath);
      rethrow;
    }
    _queueMp3Rows.remove(entry.localPath);
    return target;
  }

  /// Populates the cache for [trackId] from [descriptor] for a future play.
  /// Best-effort and deduplicated: concurrent calls share one transfer, an
  /// already-valid entry is skipped, and a track with a valid explicit download
  /// is never cached (it already wins playback). Makes room before installing
  /// newly warmed bytes. Never throws.
  ///
  /// [protect] is the set of track ids currently in use (served from cache this
  /// resolve) that cap enforcement must not evict — so speculatively warming
  /// later tracks can never delete the artifact a track is playing right now.
  Future<void> warm(
    int trackId,
    SignedAudioDescriptor descriptor, {
    Set<int> protect = const {},
  }) {
    if (trackId != descriptor.trackId) return Future<void>.value();
    final epoch = _epoch;
    final key =
        '$epoch:${playbackCacheKey(descriptor)}:${descriptor.sizeBytes}';
    final existing = _warming[key];
    if (existing != null) return existing;
    final token = CancelToken();
    _transfers[key] = token;
    // Order replacements of the same track while other tracks transfer in
    // parallel. A later version cannot finish before and be replaced by an old one.
    final prior = _trackTails[trackId] ?? Future<void>.value();
    late final Future<void> future;
    future = prior
        .then((_) => _warm(trackId, descriptor, protect, epoch, token))
        .whenComplete(() {
      _warming.remove(key);
      _transfers.remove(key);
      if (identical(_trackTails[trackId], future)) _trackTails.remove(trackId);
    });
    _warming[key] = future;
    _trackTails[trackId] = future;
    return future;
  }

  Future<void> _warm(
    int trackId,
    SignedAudioDescriptor descriptor,
    Set<int> protect,
    int epoch,
    CancelToken token,
  ) async {
    String? partPath;
    bool current() => epoch == _epoch && !token.isCancelled;
    try {
      if (!current()) return;
      // Explicit download wins: never duplicate user-owned bytes into the cache.
      if (await _explicitDownloads?.localAudioPath(trackId) != null) return;
      // Already cached and still valid? `get` revalidates and, if stale, evicts
      // the old entry so the fresh transfer below replaces it.
      if (await get(trackId, descriptor) != null) return;
      // A retained row could not be migrated safely (for example it is pinned).
      // Re-downloading those same bytes cannot fix that; keep ownership intact.
      if (await _commit(() async =>
          !await _discardUninstalledWarm() ||
          await _readCacheRow(trackId) != null)) {
        return;
      }

      final dir = await _cacheDirectoryProvider();
      await Directory(dir).create(recursive: true);
      final extension = audioFileExtension(descriptor);
      final localPath = p.join(dir, '$trackId.$extension');
      partPath = '$localPath-${_nextFileId++}.part';

      // Stage into `.part` so an aborted transfer never lands at the final path
      // where `get` could mistake it for a complete artifact.
      await deleteFileQuietly(partPath);
      await _downloader(descriptor.url, partPath, cancelToken: token);
      if (!current()) {
        await deleteFileQuietly(partPath);
        return;
      }

      final partFile = File(partPath);
      final actualSize = await partFile.exists() ? await partFile.length() : 0;
      if (actualSize <= 0) {
        await deleteFileQuietly(partPath);
        return;
      }
      // A truncated transfer must not be cached: it would only ever serve short
      // bytes. Drop it and let the next play re-fetch.
      final expected = descriptor.sizeBytes;
      if (expected != null && expected > 0 && actualSize != expected) {
        await deleteFileQuietly(partPath);
        return;
      }
      // A single artifact larger than the whole cap can never fit; caching it
      // would evict everything else and still overflow. Skip it.
      if (actualSize > maxBytes) {
        await deleteFileQuietly(partPath);
        return;
      }

      await _commit(() async {
        if (!current() || !await _discardUninstalledWarm()) return;
        final entries = await _readCacheRows();
        final retainedBytes =
            _retired.values.fold<int>(0, (sum, row) => sum + row.fileSizeBytes);
        final fixedBytes = entries.fold<int>(
            retainedBytes,
            (sum, row) =>
                sum + (_isFixedForWarm(row, protect) ? row.fileSizeBytes : 0));
        if (entries.any((entry) => entry.trackId == trackId) ||
            fixedBytes + actualSize > maxBytes ||
            !current()) {
          return;
        }
        // A row owns its persisted path, even if it is not the canonical
        // filename for that track. Never overwrite a retained row or lease.
        bool ownsPath(String path) =>
            _pins.containsKey(path) ||
            _retired.containsKey(path) ||
            entries.any((entry) => entry.localPath == path);
        var finalPath = localPath;
        while (ownsPath(finalPath) ||
            await FileSystemEntity.type(finalPath, followLinks: false) !=
                FileSystemEntityType.notFound) {
          finalPath = p.join(dir, '$trackId-${_nextFileId++}.$extension');
        }
        final entry = PlaybackCacheEntry(
          trackId: trackId,
          localPath: finalPath,
          fileSizeBytes: actualSize,
          etag: descriptor.etag,
          storageKeyVersion: descriptor.storageKeyVersion,
          expectedSizeBytes: descriptor.sizeBytes,
          urlIdentity: audioObjectIdentity(descriptor.url),
          lastAccessedAt: _clock().toUtc(),
        );
        if (!current()) return;

        // Publish metadata provisionally, while the bytes are still a part.
        // The entire reservation is in the commit lane: no cache consumer
        // can see the row as a hit until it has both a file and capacity.
        _uninstalledWarm = entry;
        try {
          bool canInstall() =>
              current() &&
              FileSystemEntity.typeSync(partFile.path, followLinks: false) ==
                  FileSystemEntityType.file &&
              partFile.lengthSync() == actualSize &&
              FileSystemEntity.typeSync(finalPath, followLinks: false) ==
                  FileSystemEntityType.notFound;
          if (!await _writeWarmRow(entry) ||
              !canInstall() ||
              !await _makeRoomForWarm(
                  entries, actualSize, protect, canInstall) ||
              !canInstall()) {
            return;
          }
          partFile.renameSync(finalPath);
          _uninstalledWarm = null;
          _knownCorruptRows
              .remove(trackId); // These bytes are freshly installed.
        } finally {
          await _discardUninstalledWarm();
        }
      });
    } catch (error) {
      // Cache warming must never break playback.
      if (kDebugMode) {
        debugPrint('Playback cache warm failed for track $trackId: $error');
      }
    } finally {
      if (partPath != null) await deleteFileQuietly(partPath);
    }
  }

  Future<bool> _writeWarmRow(PlaybackCacheEntry entry) async {
    try {
      await _store.upsertEntry(entry);
    } catch (_) {
      // Losing an acknowledgement is not proof the row was never written.
    }
    try {
      final row = await _store.getEntry(entry.trackId);
      return row != null && _rowIdentity(row) == _rowIdentity(entry);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _discardUninstalledWarm() async {
    final entry = _uninstalledWarm;
    if (entry == null) return true;
    Future<bool> reservationExists() async => (await _store.getAllEntries())
        .any((row) => _rowIdentity(row) == _rowIdentity(entry));
    try {
      // Failed point readback cannot authorize eviction. Use an inventory
      // read only to clean up our exact reservation, never a successor or
      // a file that appeared independently at the uninstalled destination.
      if (await reservationExists()) {
        try {
          await _store.deleteEntry(entry.trackId);
        } catch (_) {
          // The deletion might have committed before throwing.
        }
        if (await reservationExists()) return false;
      }
      _uninstalledWarm = null;
      return true;
    } catch (_) {
      return false;
    }
  }

  bool _isFixedForWarm(PlaybackCacheEntry entry, Set<int> protect) =>
      _isKnownCorrupt(entry) ||
      _pins.containsKey(entry.localPath) ||
      _incoming.containsKey(entry.trackId) ||
      protect.contains(entry.trackId);

  /// Called in the commit lane. Quarantined rows still own bytes, but only
  /// explicit Clear may retry their failed deletion. Do not purge healthy
  /// rows if the incoming bytes cannot fit even after all eligible evictions.
  Future<bool> _makeRoomForWarm(List<PlaybackCacheEntry> entries, int bytes,
      Set<int> protect, bool Function() canInstall) async {
    var fixed = _retired.values.fold<int>(0, (sum, e) => sum + e.fileSizeBytes);
    var total = fixed;
    for (final entry in entries) {
      total += entry.fileSizeBytes;
      if (_isFixedForWarm(entry, protect)) fixed += entry.fileSizeBytes;
    }
    if (fixed + bytes > maxBytes || !canInstall()) return false;
    if (total + bytes <= maxBytes) return true;

    entries.sort((a, b) => a.lastAccessedAt.compareTo(b.lastAccessedAt));
    for (final entry in entries) {
      if (_isFixedForWarm(entry, protect)) continue;
      final row = await _store.getEntry(entry.trackId);
      if (!canInstall() ||
          row == null ||
          _rowIdentity(row) != _rowIdentity(entry)) {
        return false;
      }
      if (_isFixedForWarm(row, protect)) continue;
      if (!await _invalidate(row)) return false;
      if (!_retired.containsKey(entry.localPath)) total -= entry.fileSizeBytes;
      if (total + bytes <= maxBytes) return true;
    }
    return false;
  }

  /// Retires current rows, fences/cancels pending warms, and sweeps unpinned
  /// cache files including orphan parts. Pinned versions survive until final
  /// release. Reports deferred bytes, pending transfers and deletion failures;
  /// callers must inspect [PlaybackCacheClearResult.isComplete]. Explicit
  /// downloads live outside this cache and are never deleted here.
  Future<PlaybackCacheClearResult> clear() {
    _epoch++;
    _queueMp3Rows.clear();
    for (final token in _transfers.values) {
      token.cancel('cache cleared');
    }
    return _commit(() async {
      await _discardUninstalledWarm();
      final retainedPaths = <String>{};
      var failedFiles = 0;
      for (final entry in await _readCacheRows()) {
        if (_isUninstalledWarm(entry) || !await _invalidate(entry)) {
          retainedPaths.add(entry.localPath);
          failedFiles++;
        }
      }
      for (final entry in _retired.values.toList()) {
        if (!_pins.containsKey(entry.localPath)) await _deleteRetired(entry);
      }
      failedFiles +=
          _retired.keys.where((path) => !_pins.containsKey(path)).length;
      try {
        final directory = Directory(await _cacheDirectoryProvider());
        if (await directory.exists()) {
          await for (final entity in directory.list(followLinks: false)) {
            if (entity is File &&
                entity.path != _queueWavePath &&
                !_pins.containsKey(entity.path) &&
                !_retired.containsKey(entity.path) &&
                !retainedPaths.contains(entity.path)) {
              try {
                await entity.delete();
              } catch (_) {
                failedFiles++;
              }
            }
          }
        }
      } catch (_) {
        failedFiles++;
      }
      final deferred =
          _retired.values.where((e) => _pins.containsKey(e.localPath));
      return PlaybackCacheClearResult(
        deferredFiles: deferred.length,
        deferredBytes: deferred.fold(0, (sum, e) => sum + e.fileSizeBytes),
        failedFiles: failedFiles,
        pendingTransfers: _transfers.length + (_queueWavePath == null ? 0 : 1),
      );
    });
  }

  Future<int> currentSizeBytes() => _commit(() async =>
      await _committedRowBytes() +
      _retired.values.fold<int>(0, (sum, e) => sum + e.fileSizeBytes));

  void _retireQueueCapture(PlaybackCacheEntry entry) {
    final observed = _queueMp3Rows[entry.localPath];
    if (observed != null && _rowIdentity(observed.row) == _rowIdentity(entry)) {
      _queueMp3Rows.remove(entry.localPath);
    }
  }

  // Manager reads run in the commit lane. A point read can confirm which row
  // owns the same path; an inventory is needed before reclaiming a path no
  // longer named by that track, so a different owner is never unlinked.
  Future<PlaybackCacheEntry?> _readCacheRow(int trackId) async {
    final row = await _store.getEntry(trackId);
    if (_unresolvedDeletes.isEmpty) return row;
    final pending = _unresolvedDeletes.values
        .where((entry) => entry.trackId == trackId)
        .firstOrNull;
    if (pending == null) return row;
    if (row?.localPath == pending.localPath) {
      await _settleDelete(pending, row);
      return row;
    }
    return (await _readCacheRows())
        .where((entry) => entry.trackId == trackId)
        .firstOrNull;
  }

  Future<List<PlaybackCacheEntry>> _readCacheRows() async {
    final rows = await _store.getAllEntries();
    if (_unresolvedDeletes.isNotEmpty) {
      final owners = {for (final row in rows) row.localPath: row};
      for (final entry in _unresolvedDeletes.values.toList()) {
        await _settleDelete(entry, owners[entry.localPath]);
      }
    }
    return rows;
  }

  Future<void> _settleDelete(
      PlaybackCacheEntry entry, PlaybackCacheEntry? pathOwner) async {
    _unresolvedDeletes.remove(entry.localPath);
    if (pathOwner != null && _rowIdentity(pathOwner) == _rowIdentity(entry)) {
      return; // The exact row survived; leave its capture and accounting intact.
    }
    _retireQueueCapture(entry);
    if (_isKnownCorrupt(entry)) _knownCorruptRows.remove(entry.trackId);
    if (pathOwner == null) {
      final path = entry.localPath;
      _retired[path] = entry;
      if (!_pins.containsKey(path)) await _deleteRetired(entry);
    }
  }

  Future<bool> _invalidate(PlaybackCacheEntry entry) async {
    final path = entry.localPath;
    if (_isKnownCorrupt(entry)) _retireQueueCapture(entry);
    _invalidating.add(path);
    try {
      try {
        await _store.deleteEntry(entry.trackId);
      } catch (_) {
        // Readback distinguishes a failed deletion from a lost ack.
      }
      PlaybackCacheEntry? retained;
      try {
        retained = await _store.getEntry(entry.trackId);
      } catch (_) {
        try {
          retained = (await _store.getAllEntries())
              .where((row) => row.trackId == entry.trackId)
              .firstOrNull;
        } catch (_) {
          _unresolvedDeletes[path] = entry;
          return false;
        }
      }
      if (retained != null) return false;
      await _settleDelete(entry, null);
      return true;
    } finally {
      _invalidating.remove(path);
    }
  }

  Future<void> _deleteRetired(PlaybackCacheEntry entry) async {
    try {
      final file = File(entry.localPath);
      if (await file.exists()) await file.delete();
      _retired.remove(entry.localPath);
    } catch (_) {/* Retain the bytes in accounting; clear can retry. */}
  }

  /// Serializes store-mutating critical sections (warm commit, clear) so their
  /// read-modify-write cycles never interleave. Errors are isolated so one
  /// failed action does not wedge the chain.
  Future<T> _commit<T>(Future<T> Function() action) {
    final next = _commitChain.then((_) => action());
    _commitChain = next.then((_) {}, onError: (_) {});
    return next;
  }
}
