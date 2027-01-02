package com.soundq.android.product.discovery

import com.soundq.android.data.discovery.DiscoveryResultType
import com.soundq.android.data.discovery.ReleaseType
import com.soundq.android.data.discovery.SourceProvider
import com.soundq.designsystem.formatSongTime
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset
import java.time.format.TextStyle
import java.util.Locale

/** Every word Discover's music pages show or speak. Accepted copy: change it here and nowhere else. */
internal object DiscoverCopy {
    const val TITLE = "Discover"
    const val IMPORTS = "Imports"
    const val MORE_DISCOVER = "More for Discover"
    const val SEARCH_FIELD = "Search music"
    const val CLEAR_SEARCH = "Clear search"
    const val UPLOADS = "Uploads"
    const val PODCASTS = "Podcasts"
    const val SEARCHING_MUSIC = "Searching music"
    const val SEARCHING_UPLOADS = "Searching uploads"

    const val NO_MATCHES = "No matches"
    const val NO_UPLOADS = "No uploads found"
    const val MUSIC_FAILED = "Couldn’t search music"
    const val MUSIC_RETRY = "Retry music search"
    const val OFFLINE = "Can’t connect to SoundQ"
    const val OFFLINE_RETRY = "Retry connection"
    const val MORE_FAILED = "Couldn’t load more"
    const val MORE_RETRY = "Retry loading more"
    const val RETRY = "Retry"
    fun none(type: DiscoveryResultType) = if (type == DiscoveryResultType.All) NO_MATCHES else "No ${type.tabLabel.lowercase(Locale.ROOT)} found"

    private fun short(words: String): String = words.trim().let { text ->
        if (text.codePointCount(0, text.length) <= 40) text else text.substring(0, text.offsetByCodePoints(0, 40)).trimEnd() + "…"
    }
    fun offer(words: String) = "Search uploads for “${short(words)}”"
    fun offerSpoken(words: String) = "Search uploads for “${words.trim()}”"
    fun offerPodcasts(words: String) = "Search podcasts for “${short(words)}”"
    fun offerPodcastsSpoken(words: String) = "Search podcasts for “${words.trim()}”"

    const val NEWER = "Look for newer music"
    fun listDate(asOf: Instant) = "This list is from ${day(asOf.atZone(ZoneOffset.UTC).toLocalDate(), TextStyle.SHORT)}"
    fun newerSpoken(asOf: Instant?) = if (asOf == null) NEWER else
        "$NEWER. This list is from ${day(asOf.atZone(ZoneOffset.UTC).toLocalDate(), TextStyle.FULL)}"
    const val NEWER_LOOKING = "Looking for newer music"
    const val NEWER_NOTHING = "Nothing newer found"
    const val NEWER_FAILED = "Couldn’t look for newer music"
    const val NEWER_RETRY = "Retry looking for newer music"
    fun arrived(count: Int) = if (count == 1) "1 more result" else "$count more results"

    const val ARTIST = "Artist"
    const val RELEASE = "Release"
    fun releaseWord(type: ReleaseType?) = type?.takeUnless { it == ReleaseType.Other }?.name ?: RELEASE
    const val PLAY_SONG = "Play"
    fun moreFor(song: String) = "More for $song"
    fun loading(song: String) = "Loading $song"
    fun adding(song: String) = "Adding to Library: $song"
    fun inLibrary(song: String) = "In Library: $song"
    const val NEEDS_SOURCE = "Needs a source"
    fun needsSourceSpoken(song: String) = "Needs a source: $song"
    const val COULD_NOT_PLAY = "Couldn’t play"
    fun couldNotPlay(song: String) = "Couldn’t play $song"
    const val COULD_NOT_ADD = "Couldn’t add"
    fun alreadySaved(title: String) = "Already saved as $title"
    fun couldNotAdd(song: String) = "Couldn’t add $song"
    fun couldNotReplace(song: String) = "Couldn’t replace $song. Your copy is still here."
    const val ALREADY_YOURS = "Already your copy"
    fun openUpload(provider: SourceProvider, title: String) = "Open upload on ${provider.label}: $title"

    const val MENU_ADD = "Add to Library"
    const val MENU_CHOOSE = "Choose source"
    const val MENU_NEXT = "Play next"
    const val MENU_PLAYLIST = "Add to playlist"
    const val MENU_ALBUM = "Open album"
    const val MENU_ARTIST = "Open artist"

    const val BACK = "Back"
    const val CLOSE = "Close"
    const val ARTIST_FIELD = "Search this artist"
    fun artistField(artist: String) = "Search $artist’s music"
    const val RELEASES = "Releases"
    const val SONGS = "Songs"
    fun releasesBy(artist: String) = "Releases by $artist"
    fun songsBy(artist: String) = "Songs by $artist"
    const val ALL_RELEASES = "View all releases"
    const val ALL_SONGS = "View all songs"
    val FILTERS = listOf("All", "Albums", "Singles & EPs", "Other")
    const val RELEASES_FAILED = "Couldn’t load releases"
    const val RELEASES_RETRY = "Retry releases"
    const val SONGS_FAILED = "Couldn’t load songs"
    const val SONGS_RETRY = "Retry songs"

    fun openArtist(artist: String) = "Open artist: $artist"
    fun songCount(songs: Int, total: Long?): String {
        val count = if (songs == 1) "1 song" else "$songs songs"
        return if (total == null) count else "$count · ${formatSongTime(total)}"
    }
    fun play(owned: Int, all: Int) = if (owned == all) "Play" else if (owned == 1) "Play 1 song" else "Play $owned songs"
    fun playSpoken(owned: Int, all: Int, album: String) =
        if (owned == all) "Play $album" else if (owned == 1) "Play 1 song from $album" else "Play $owned songs from $album"
    const val EDITION = "Edition"
    fun edition(facts: String) = "Edition: $facts"
    fun discs(count: Int) = "$count discs"
    fun editionId(code: String) = "ID $code"
    const val EDITIONS_CUT = "Some editions aren’t shown"
    fun disc(number: Int) = "Disc $number"
    fun trackSpoken(number: String, title: String, length: Long?) =
        listOfNotNull("Track $number", title, length?.let(::spokenLength)).joinToString(", ")
    const val NOT_ADDABLE = "Can’t be added"
    fun notAddable(title: String) = "Can’t be added: $title"
    const val TRACKS_LOADING = "Loading tracklist"
    const val TRACKS_FAILED = "Couldn’t load the tracklist"
    const val TRACKS_RETRY = "Retry tracklist"
    const val TRACKS_NONE = "No tracks listed"

    const val CHOOSE = "Choose source"
    fun chooseFor(song: String) = "Choose source for $song"
    const val SOURCE_FIELD = "Search or paste a link"
    const val SOURCE_FIELD_SPOKEN = "Search uploads or paste a link"
    const val LINK_FIELD = "YouTube or SoundCloud link"
    fun providerFailed(provider: SourceProvider) = "${provider.label}, couldn’t be searched"
    fun track(album: String, disc: Int?, number: String) = when {
        number.isEmpty() -> album
        disc != null -> joined(album, "Disc $disc, track $number")
        else -> joined(album, "Track $number")
    }
    fun difference(ms: Long) = "${formatSongTime(kotlin.math.abs(ms))} ${if (ms > 0) "longer" else "shorter"}"
    fun differenceSpoken(ms: Long) = "${spokenLength(kotlin.math.abs(ms))} ${if (ms > 0) "longer" else "shorter"} than the song"
    const val LENGTH_UNKNOWN = "Length unknown"
    const val OTHER_VERSION = "May be a different version"
    const val AUTOMATIC = "Automatic choice"
    fun preview(upload: String) = "Preview: $upload"
    fun pause(upload: String) = "Pause: $upload"
    const val OPEN_UPLOAD = "Open upload"
    const val USE = "Use this source"
    const val USE_ADD = "Adds to Library"
    const val USE_PLAY = "Plays now"
    const val USE_ADD_SPOKEN = "Use this source, adds to Library"
    const val USE_PLAY_SPOKEN = "Use this source, plays now"
    const val USE_REPLACE = "Replaces your copy"
    fun useReplaceSpoken(song: String) = "Use this source, replaces your copy of $song"
    fun notSearched(provider: SourceProvider) = "Couldn’t search ${provider.label}"
    const val NONE_SEARCHED = "Couldn’t search YouTube or SoundCloud"
    fun retrySearch(provider: SourceProvider) = "Retry ${provider.label} search"
    const val RETRY_SEARCH = "Retry search"
    fun noUploads(provider: SourceProvider?) = if (provider == null) NO_UPLOADS else "No ${provider.label} uploads found"
    const val PASTE = "Paste a link"
    const val LINK_UNSUPPORTED = "Only YouTube video or SoundCloud track links work"
    const val LINK_PROTECTED = "This upload is protected and can’t be added"
    const val LINK_EMPTY = "No upload found at this link"
    const val LINK_FAILED = "Couldn’t check this link"
    const val LINK_RETRY = "Retry link"

    fun stripAdding(song: String) = "Adding $song"
    fun stripAdding(songs: Int) = "Adding $songs songs"
    fun stripAdded(song: String) = "Added $song"
    fun stripAddedSpoken(song: String) = "Added to Library: $song"
    fun stripReplaced(song: String) = "Replaced $song"
    fun retry(song: String) = "Retry $song"
    const val IMPORTS_FAILED = "Couldn’t load recent imports"
    const val IMPORTS_RETRY = "Retry recent imports"

    private fun day(date: LocalDate, month: TextStyle) =
        "${date.dayOfMonth} ${date.month.getDisplayName(month, Locale.UK).let { if (month == TextStyle.SHORT) it.take(3) else it }} ${date.year}"
    /** MusicBrainz dates may be a year or a month. Only what is known is shown. */
    fun date(raw: String): String {
        val parts = raw.split('-').map { it.toIntOrNull() ?: return raw }
        return runCatching { when (parts.size) {
            3 -> day(LocalDate.of(parts[0], parts[1], parts[2]), TextStyle.SHORT)
            2 -> day(LocalDate.of(parts[0], parts[1], 1), TextStyle.SHORT).substringAfter(' ')
            else -> raw
        } }.getOrDefault(raw)
    }
    fun year(raw: String) = raw.substringBefore('-').takeIf { it.length == 4 }.orEmpty()
    fun spokenLength(ms: Long): String {
        val seconds = ms / 1000
        fun part(count: Long, unit: String) = if (count == 0L) null else if (count == 1L) "1 $unit" else "$count ${unit}s"
        return listOfNotNull(part(seconds / 3600, "hour"), part(seconds / 60 % 60, "minute"), part(seconds % 60, "second"))
            .joinToString(" ").ifEmpty { "0 seconds" }
    }
    fun place(country: String): String = when {
        country == "XW" -> "Worldwide"
        country == "XE" -> "Europe"
        country.length != 2 -> country
        else -> runCatching { Locale.Builder().setRegion(country).build().getDisplayCountry(Locale.UK) }.getOrDefault("").ifBlank { country }
    }
    fun formats(formats: List<String>) = formats.map { raw ->
        when {
            raw == "Digital Media" -> "Digital"
            raw.endsWith("Vinyl") -> "Vinyl"
            else -> raw
        }
    }.distinct().joinToString(" + ")
}

internal fun joined(vararg facts: String?) = facts.filterNot { it.isNullOrBlank() }.joinToString(" · ")
internal fun spoken(vararg facts: String?) = facts.filterNot { it.isNullOrBlank() }.joinToString(", ")
