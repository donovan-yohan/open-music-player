import '../../core/api/catalog_api.dart';
import 'places.dart';

/// Every word Discover, its artist and release pages and Choose source show or
/// speak. Edit them here and nowhere else.
abstract final class DiscoverCopy {
  // Search
  static const title = 'Discover';
  static const imports = 'Imports';
  static const more = 'More';
  static const moreForDiscover = 'More for Discover';
  static const askAi = 'Ask AI';
  static const searchMusic = 'Search music';
  static const clearSearch = 'Clear search';
  static const all = 'All';
  static const songs = 'Songs';
  static const artists = 'Artists';
  static const albums = 'Albums';
  static const uploads = 'Uploads';
  static const podcasts = 'Podcasts';
  static const searchingMusic = 'Searching music';
  static const searchingUploads = 'Searching uploads';
  static const noMatches = 'No matches';
  static const noSongs = 'No songs found';
  static const noArtists = 'No artists found';
  static const noAlbums = 'No albums found';
  static const noUploads = 'No uploads found';
  static const noPodcasts = 'No podcasts found';
  static const musicFailed = 'Couldn’t search music';
  static const retry = 'Retry';
  static const retryMusic = 'Retry music search';
  static const unreachable = 'Can’t connect to SoundQ';
  static const retryConnection = 'Retry connection';
  static const moreFailed = 'Couldn’t load more';
  static const retryMore = 'Retry loading more';
  static const lookNewer = 'Look for newer music';
  static const lookingNewer = 'Looking for newer music';
  static const nothingNewer = 'Nothing newer found';
  static const newerFailed = 'Couldn’t look for newer music';
  static const retryNewer = 'Retry looking for newer music';

  static String searchUploadsFor(String words) =>
      'Search uploads for “${_cut(words)}”';
  static String searchUploadsForSpoken(String words) =>
      'Search uploads for “$words”';
  static String searchPodcastsFor(String words) =>
      'Search podcasts for “${_cut(words)}”';
  static String searchPodcastsForSpoken(String words) =>
      'Search podcasts for “$words”';
  static String _cut(String words) => words.runes.length <= 40
      ? words
      : '${String.fromCharCodes(words.runes.take(40)).trimRight()}…';
  static String listFrom(DateTime asOf) =>
      'This list is from ${date(_day(asOf))}';
  static String lookNewerSpoken(DateTime? asOf) => asOf == null
      ? lookNewer
      : '$lookNewer. This list is from ${date(_day(asOf), spoken: true)}';
  static String moreResults(int n) =>
      n == 1 ? '1 more result' : '$n more results';

  // Rows
  static const artist = 'Artist';
  static const release = 'Release';

  /// "Other" says nothing on a row that stands alone.
  static String releaseKind(String? type) =>
      type == null || type == 'Other' ? release : type;

  // Songs
  static const addToLibrary = 'Add to Library';
  static String addSpoken(String song, String? artist, String? version) =>
      '$addToLibrary: ${_list([song, artist, version])}';
  static String addingSpoken(String song) => 'Adding to Library: $song';
  static String addedSpoken(String song) => 'In Library: $song';
  static String moreFor(String song, [String? artist, String? version]) =>
      'More for ${_list([song, artist, version])}';
  static const noPicksYet = 'Save a song and picks for you show up here.';
  static const needsSource = 'Needs a source';
  static String needsSourceSpoken(String song) => '$needsSource: $song';
  static const couldNotAdd = 'Couldn’t add';
  static String alreadySaved(String song) => 'Already saved as $song';
  static const couldNotPlay = 'Couldn’t play';
  static String couldNotAddSong(String song) => '$couldNotAdd $song';
  static String couldNotPlaySong(String song) => '$couldNotPlay $song';
  static String adding(String song) => 'Adding $song';
  static String addingMany(int n) => 'Adding $n songs';
  static String added(String song) => 'Added $song';
  static String addedToLibrary(String song) => 'Added to Library: $song';
  static const chooseSource = 'Choose source';
  static const playNext = 'Play next';
  static const addToPlaylist = 'Add to playlist';
  static const openAlbum = 'Open album';
  static const openArtist = 'Open artist';

  // Servers with a published catalog keep these two as they were.
  static const radio = 'Start discovery radio';
  static const noRadio = 'No radio songs available';

  // Artist page
  static const back = 'Back';
  static const searchArtist = 'Search this artist';
  static String searchArtistSpoken(String artist) => 'Search $artist’s music';
  static const releases = 'Releases';
  static String releasesBy(String artist) => 'Releases by $artist';
  static String songsBy(String artist) => 'Songs by $artist';
  static const allReleases = 'View all releases';
  static const allSongs = 'View all songs';
  static const singlesAndEps = 'Singles & EPs';
  static const other = 'Other';
  static const releasesFailed = 'Couldn’t load releases';
  static const songsFailed = 'Couldn’t load songs';
  static const retryReleases = 'Retry releases';
  static const retrySongs = 'Retry songs';

  // Release page
  static String openArtistSpoken(String artist) => '$openArtist: $artist';
  static String songCount(int n) => n == 1 ? '1 song' : '$n songs';
  static const play = 'Play';
  static String playSongs(int n) => n == 1 ? 'Play 1 song' : 'Play $n songs';
  static String playSpoken(String album) => 'Play $album';
  static String playSongsSpoken(int n, String album) =>
      '${playSongs(n)} from $album';
  static const edition = 'Edition';
  static const someEditions = 'Some editions aren’t shown';
  static String disc(int n) => 'Disc $n';
  static String trackSpoken(String number, String title, int? ms) =>
      'Track ${_list([number, title, spokenLength(ms)])}';
  static const cannotAdd = 'Can’t be added';
  static String cannotAddSpoken(String title) => '$cannotAdd: $title';
  static const loadingTracks = 'Loading tracklist';
  static const tracksFailed = 'Couldn’t load the tracklist';
  static const retryTracks = 'Retry tracklist';
  static const noTracks = 'No tracks listed';

  // Choose source
  static const close = 'Close';
  static String chooseSourceFor(String song) => '$chooseSource for $song';
  static String track(int n) => 'Track $n';
  static String discTrack(int disc, int track) => 'Disc $disc, track $track';
  static const searchOrPaste = 'Search or paste a link';
  static const searchOrPasteSpoken = 'Search uploads or paste a link';
  static const linkOnly = 'YouTube or SoundCloud link';
  static String provider(UploadProvider provider) => switch (provider) {
        UploadProvider.youtube => 'YouTube',
        UploadProvider.soundcloud => 'SoundCloud',
      };
  static String providerNotSearched(UploadProvider p) =>
      '${provider(p)}, couldn’t be searched';
  static String difference(int ms) =>
      '${length(ms.abs())} ${ms > 0 ? 'longer' : 'shorter'}';
  static String differenceSpoken(int ms) =>
      '${spokenLength(ms.abs())} ${ms > 0 ? 'longer' : 'shorter'} than the song';
  static const lengthUnknown = 'Length unknown';
  static const maybeDifferent = 'May be a different version';
  static const automaticChoice = 'Automatic choice';
  static const openUpload = 'Open upload';
  static String openUploadSpoken(UploadProvider p, String title) =>
      '$openUpload on ${provider(p)}: $title, new tab';
  static const useSource = 'Use this source';
  static const addsToLibrary = 'Adds to Library';
  static const useSourceSpoken = '$useSource, adds to Library';
  static const replacesCopy = 'Replaces your copy';
  static String replaceSpoken(String song) =>
      '$useSource, replaces your copy of $song';
  static const alreadyYours = 'Already your copy';
  static String replaced(String song) => 'Replaced $song';
  static const couldNotReplace = 'Couldn’t replace';
  static String couldNotReplaceSong(String song) =>
      '$couldNotReplace $song. Your copy is still here.';
  static String providerFailed(UploadProvider p) =>
      'Couldn’t search ${provider(p)}';
  static const bothFailed = 'Couldn’t search YouTube or SoundCloud';
  static String retryProvider(UploadProvider p) =>
      'Retry ${provider(p)} search';
  static const retrySearch = 'Retry search';
  static String noUploadsFrom(UploadProvider p) =>
      'No ${provider(p)} uploads found';
  static const pasteLink = 'Paste a link';
  static const linkUnsupported =
      'Only YouTube video or SoundCloud track links work';
  static const linkProtected = 'This upload is protected and can’t be added';
  static const linkEmpty = 'No upload found at this link';
  static const linkFailed = 'Couldn’t check this link';
  static const retryLink = 'Retry link';

  static String retrySong(String song) => '$retry $song';

  // Facts
  static String length(int ms) {
    final seconds = ms ~/ 1000;
    String two(int n) => n.toString().padLeft(2, '0');
    return seconds >= 3600
        ? '${seconds ~/ 3600}:${two(seconds ~/ 60 % 60)}:${two(seconds % 60)}'
        : '${seconds ~/ 60}:${two(seconds % 60)}';
  }

  static String? spokenLength(int? ms) {
    if (ms == null) return null;
    final seconds = ms ~/ 1000;
    String part(int n, String unit) => '$n $unit${n == 1 ? '' : 's'}';
    final parts = [
      if (seconds >= 3600) part(seconds ~/ 3600, 'hour'),
      if (seconds ~/ 60 % 60 > 0) part(seconds ~/ 60 % 60, 'minute'),
      if (seconds % 60 > 0 || seconds < 60) part(seconds % 60, 'second'),
    ];
    return parts.join(' ');
  }

  static String? year(String? date) =>
      date == null || date.length < 4 ? null : date.substring(0, 4);

  static String _day(DateTime time) => time.toIso8601String().split('T').first;
  static const _months = [
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December'
  ];

  /// Release dates can be a year, a year and month, or a full day.
  static String date(String value, {bool spoken = false}) {
    final parts = value.split('-').map(int.tryParse).toList();
    if (parts.contains(null)) return value;
    final month =
        parts.length > 1 && parts[1]! >= 1 && parts[1]! <= 12 ? parts[1]! : 0;
    final name = month == 0
        ? null
        : spoken
            ? _months[month - 1]
            : _months[month - 1].substring(0, 3);
    return [
      if (name != null && parts.length > 2) '${parts[2]}',
      if (name != null) name,
      '${parts[0]}'
    ].join(' ');
  }

  static String? format(List<String> formats) {
    final names = <String>{
      for (final format in formats)
        format.contains('Vinyl')
            ? 'Vinyl'
            : format == 'Digital Media'
                ? 'Digital'
                : format
    };
    return names.isEmpty ? null : names.join(' + ');
  }

  static String shortCode(EditionId id) => 'ID ${id.value.substring(0, 8)}';

  static String editionName(ReleaseEdition edition) =>
      dots([format(edition.formats), placeName(edition.country)]);
  static String editionFacts(ReleaseEdition edition) => dots([
        if (edition.date != null) date(edition.date!),
        if ((edition.trackCount ?? 0) > 0) songCount(edition.trackCount!),
        if (edition.discCount > 1) '${edition.discCount} discs',
        edition.note,
      ]);
  static String editionSummary(ReleaseEdition edition) => dots([
        editionName(edition),
        if (edition.date != null) date(edition.date!),
      ]);
  static String editionSpoken(ReleaseEdition edition) => _list([
        format(edition.formats),
        placeName(edition.country),
        if (edition.date != null) date(edition.date!, spoken: true),
        if ((edition.trackCount ?? 0) > 0) songCount(edition.trackCount!),
        if (edition.discCount > 1) '${edition.discCount} discs',
        edition.note,
      ]);

  /// An unknown part leaves with its separator.
  static String dots(Iterable<String?> parts) =>
      parts.where((part) => part != null && part.isNotEmpty).join(' · ');
  static String spoken(Iterable<String?> parts) => _list(parts);
  static String _list(Iterable<String?> parts) =>
      parts.where((part) => part != null && part.isNotEmpty).join(', ');
}
