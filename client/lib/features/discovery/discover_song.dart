import '../../core/api/catalog_api.dart';
import '../../models/playback_payload.dart';
import 'discover_widgets.dart';

/// One recording as a listener sees it, whichever page shows it. These facts
/// are for reading. Only the recording's ID and the edition are ever sent.
class DiscoverSong {
  const DiscoverSong(
      {required this.api,
      required this.mbid,
      required this.title,
      this.artist,
      this.artistMbid,
      this.album,
      this.release,
      this.edition,
      this.disc,
      this.track,
      this.manyDiscs = false,
      this.version,
      this.durationMs,
      this.indexRef,
      this.covers = const [],
      this.trackId,
      this.entry});

  factory DiscoverSong.row(MusicEntry row) =>
      DiscoverSong._of(row.entry, row.coverGroup);

  /// A recommended song. Its cover is the one of the release it names.
  factory DiscoverSong.pick(CatalogEntry entry) =>
      DiscoverSong._of(entry, ReleaseGroupId.tryParse(entry.albumMbid));

  /// A song known only from its download.
  factory DiscoverSong.download(CatalogApi api, RecordingDownload job) =>
      DiscoverSong(
          api: api,
          mbid: job.mbid,
          title: job.title,
          artist: job.artist,
          album: job.album,
          edition: job.edition,
          durationMs: job.durationMs,
          covers: [if (job.coverUrl != null) job.coverUrl!]);

  factory DiscoverSong._of(CatalogEntry entry, ReleaseGroupId? coverGroup) =>
      DiscoverSong(
          api: entry.catalog,
          mbid: entry.mbid,
          title: entry.title,
          artist: entry.artist,
          artistMbid: entry.artistMbids.firstOrNull,
          album: entry.album,
          release: ReleaseGroupId.tryParse(entry.albumMbid),
          version: entry.version,
          durationMs: entry.durationMs,
          indexRef: entry.indexRef,
          covers: DiscoverCover.forRelease(coverGroup),
          trackId: entry.trackId,
          entry: entry);

  final CatalogApi api;
  final String mbid, title;
  final String? artist, artistMbid, album, version, indexRef;
  final ReleaseGroupId? release;
  final EditionId? edition;
  final int? disc, track, durationMs, trackId;
  final bool manyDiscs;
  final List<String> covers;

  /// Set on a server with a published catalog, whose own copy plays in full.
  final CatalogEntry? entry;
  bool get catalogCopy => entry?.sourceId != null;

  /// What the player needs. It stops at the length it is given, so that must
  /// be the copy's own wherever it is known.
  Map<String, dynamic> payload(int trackId, {int? lengthMs}) =>
      buildPlaybackPayload(
          id: trackId,
          title: title,
          artist: artist,
          album: album,
          duration: Duration(milliseconds: lengthMs ?? durationMs ?? 0),
          artworkUrl: covers.firstOrNull,
          artworkKind: covers.isEmpty ? null : 'release_cover');
}
