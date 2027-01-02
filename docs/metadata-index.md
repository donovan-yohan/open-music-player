# Keep Discover available when MusicBrainz fails

Use this optional index if you prefer live MusicBrainz results but want a
local answer when the service is busy or offline. It is a single read-only
file on the **server**. The builder and its MusicBrainz mirror can be offline
while SoundQ is running. No phone download or extra search service is needed.

This is separate from [publishing a SoundQ catalog](catalog.md). Publication
makes supported clients use the local catalog first. Attaching this file does
not publish a catalog, replace ordinary provider search, or create any audio
or Library entries. Before publication,
[Discover music search](#discover-music-search),
[Find recordings](recording-sources.md) and local [personal picks](../backend/docs/taste-api.md) can use the snapshot
directly, even while online search works. These are separate local reads,
not continuations of a MusicBrainz page. Both use the same mounted file.

## Discover music search

`GET /api/v1/discover/music` reads this file **first**. It lists songs, albums
and artists together, or one kind, and never lists uploads. The server picks
the source, in this order:

1. The published catalog. If it can't be read, the search fails with 503.
   It doesn't fall through to this file.
2. This file, only when nothing has ever been published.
3. MusicBrainz, only when the local answer is empty or the client sends
   `live=1` to ask for music newer than the file. A local match makes no
   MusicBrainz request, so typing doesn't use up the shared request rate.

If MusicBrainz is busy, local rows stay and the answer is marked `partial`.
The search fails with 503 only when there is nothing to show from either.
`source` and `asOf` say where the rows came from and how old they are.

Searching works while a word is still being typed and corrects one slipped
key. An exact artist is followed by their own songs and albums. Otherwise
popular releases come before one-off copies with the same name. "Popular"
means how often MusicBrainz says a recording was issued, not how often people
play it. `match` is `strong` when the first result fits the words typed,
`weak` for scattered words, a corrected typo or a guess, and `none` for no
results.

If nothing that fits all the words was issued at least three times, the search
also looks for an artist and one of their titles, in either order. An obscure
song may only share its words with what was meant: "beonce" finds a song by Dave
Toon, and then Beyoncé.

- **Another name.** Any name MusicBrainz lists for the artist works with a
  title, such as 아이유 밤편지 for a song credited to IU.
- **One wrong letter.** In a name's word of four or more Latin letters, one
  letter can be missing, extra, different or swapped with the next. The name
  can be typed alone or with a complete title. The artist must be well known,
  and their work issued at least twice as often as that of anyone else the
  name could mean. If another artist has exactly the name typed, the guess needs
  a song issued 20 times. Otherwise nothing is guessed. A guess comes after every
  row that has the words typed, and `match` is `weak` if it comes first.

A title that has all the words comes before a title that needs part of an
artist's name to have them, so "plastic love" isn't a song called Love by the
Plastic Ono Band.

With `artistMbid`, the same route lists or searches one artist's songs or
albums by their MusicBrainz ID. An artist of the same name is never mixed in.

An album row carries its `releaseType` when the file was built with tracklists.

## Release pages

Opening an album uses `GET /api/v1/discover/releases/{release group}`. A file
[built with tracklists](#build-a-generation-offline) answers the whole page:
editions, release type, and every disc and track in order, with printed
numbers, hidden and data tracks, and each track's own title, artist and length.
No MusicBrainz request is made for a release group the file has.

Both sources mean the same thing. The file keeps MusicBrainz's own field names
and the same code reads both, so the default edition and the track order can't
differ because of where they came from. They can differ because of when: an
edit made after the file's date shows up with the next file.

| Case | Answer |
| --- | --- |
| The group isn't in the file, perhaps because it's newer | MusicBrainz, asked again while it is busy |
| `edition` isn't in the file | The file's list of editions, and MusicBrainz for that edition |
| `edition` belongs to another group | 404, from the file alone if it has that edition |
| MusicBrainz merged the group or edition into another | The surviving one, under its own ID |
| The group is known but no edition has a disc | 404, without asking MusicBrainz |
| More than 25 editions | The 25 that MusicBrainz lists first and `editionsTruncated`. Any other edition opens by its ID |
| Only some discs are known, or a box set is larger than a web reply may be | It opens, with the discs' own numbers. Without the file it can't: a short reply looks the same as one that was cut off |
| A damaged or unreadable row | MusicBrainz, and 503 if it can't answer either. Never an empty album |
| A file without tracklists, or none mounted | MusicBrainz, as before |

The server warns `Stored release page unreadable` at most once a minute if the
file is damaged. Verify it and switch back to a good one.

A list is never shown in an order the server isn't sure of. If neither source
has the tracklist, the route answers 503.

## What answers a request

The rest of this page describes the other routes, which ask MusicBrainz first.

- On the MusicBrainz search paths, a fresh validated cache hit still wins.
  Direct and grouped searches also recheck nonempty matches in the ordinary
  search cache until their original expiry. An empty entry there cannot prove
  the provider sent a results list. Typed Discover pages stay separate.
  Otherwise SoundQ asks MusicBrainz first, respecting the shared request rate
  and `Retry-After`. A successful **empty** result stays empty. A busy reply
  can reuse eligible earlier results for that exact query and page.
- After a timeout, network error, overload, server error or unusable response,
  the server can search the file. It does not retry a rejected query locally,
  recover a canceled request or treat an index miss as proof there are no
  matches. A local answer carries the export's `indexAsOf` timestamp. It never
  replaces a provider cache entry or resets its age.
- The fallback returns a **first page only**. An offset into MusicBrainz cannot
  identify the next row in a differently ordered snapshot. Local results do not
  advertise another provider page. Full words, title matches, artist credits,
  aliases, kana readings and a limited prefix and typo search are supported.
  Results may differ from MusicBrainz search. Later pages, provider-specific
  search expressions and explicit cache bypass keep their provider behavior.

This covers Discover artist and album search, the public metadata sections
of grouped search, ordinary MusicBrainz artist, album and recording searches,
and title searches scoped to a specific artist. The source-based **Songs**
tab still needs real source results. A release group does not identify a
specific edition. Discography lists, artwork, exact source resolution,
private-file enrichment and streaming are not supplied by this file. Its
editions and tracklists serve [release pages](#release-pages), not the older
album routes, which still ask MusicBrainz. Grouped search keeps recovered matches but marks the affected
MusicBrainz sections unavailable. The agent research tool stays on the
provider-only path because it cannot report the age of snapshot evidence.

**New releases** keeps its normal daily limit and last good list. If a
MusicBrainz retrieval failed and no eligible previous songs remain, a client
using `recording-radar-v2` can receive a partial list from a snapshot less
than seven days old. SoundQ records the failed attempt, not a new successful
refresh. The server checks current artist credits, recording release dates
and Library membership, including after a service restart. No eligible
results, uncertain membership or a missing snapshot leaves the outage visible.
An older snapshot can still answer ordinary searches, with its original date.

**For you** and **Release radar** can use this file directly for a
[reviewed YouTube Music or Spotify import](youtube-music.md) when there is no published
catalog and no online artist link. This does not require a failed request,
a play or permission to contact MusicBrainz. SoundQ skips ambiguous
artist names. Only snapshots less than seven days old
can supply Release radar. These results have no audio or save permissions.

## Build a generation offline

Start with a verified [MusicBrainz snapshot export](catalog-replica.md#portable-batches),
not a delta, an audio archive or the raw database dump. Verify the signed
source, its sequence and timestamp, and the expected entity counts. Record
the SHA-256 of the **entire** exported NDJSON including its footer at the
trusted exporter. Keep the digest separate from the file during transfer.

To serve [release pages](#release-pages) from the file, also export the editions
and tracks. Do it from the same mirror **without a sync in between**: the build
refuses two exports with a different sequence or timestamp.

```sh
./catalog-export -tracklists -out tracklists.ndjson
```

This export is only for this file. `catalog-admin import` refuses it.

From `backend/`, use absolute paths in a private, operator-controlled directory.
Set `TMPDIR` and `SQLITE_TMPDIR` to private, disk-backed scratch space.
Allow room for sorting, the staging database and the temporary copy and
journal used to compact it. Do not build in the live mount. The output must
not exist.

```sh
go build -o catalog-admin ./cmd/catalog-admin
./catalog-admin build-index -file "$SNAPSHOT" -sha256 "$EXPORT_SHA256" \
  -tracklists "$TRACKLISTS" -tracklists-sha256 "$TRACKLISTS_SHA256" \
  -out "$NEW_INDEX" > "$BUILD_RECEIPT"
```

Leave out both `-tracklists` options for a smaller file that only searches.

Only accept a successful exit. The build checks the export footer, input pin,
entity uniqueness and text index. It packs the private file before computing
its digest and linking the complete generation into place.
Check the receipt's sequence, UTC `asOf`, artist, album and song counts and
byte size, and the `editions` and `tracks` counts if you added them.
`feedSha256` and `tracklistsSha256` are the exports' internal checksums before
the footer.
**`sha256` is the SQLite file digest.** Neither offline command opens the
application database. The file contains public metadata, not audio files,
source URLs or listening history.

### How tracklists are stored

They are in the same file, so there is still one file to check, mount and
replace. Each release group is one compressed row that describes its editions,
and each edition is one compressed row of tracks. A row is found by the first
63 bits of its MusicBrainz ID, so there is no index to keep. It ends with a
checksum, because SQLite doesn't notice a changed byte inside a row.

Nothing searches tracklists, so they have no row or index entry per track.

## Reads at the same time

Two searches run at once. Others wait in order of arrival, for no longer than
their own time limit. Opening a release, or reading one recording by its key,
has a connection of its own and never waits behind a search. Each connection
keeps at most 8 MiB of the file in memory. The operating system caches the rest
and gives it back when something else needs it.

If a listener leaves or the time limit passes, the search stops reading and the
next one starts.

## Activate, update and remove

**Update the server before the file.** A server with this feature works with an
older file and keeps asking MusicBrainz for release pages. A server without it
can also open the new file: it searches as before, ignores the tracklists and
never misreads them. But its `catalog-admin verify-index` prints a receipt
without the edition counts, so compare receipts with the newer binary. To roll
back, put back either one in any order.

Both files must fit on the disk during a switch, and again at the next update.

1. Transfer the regular file without modifying a live generation. On the
   receiving machine, use the trusted build receipt's `sha256` and the
   receiving release's binary. Compare the complete returned receipt.

   ```sh
   ./catalog-admin verify-index -file "$NEW_INDEX" -sha256 "$INDEX_SHA256"
   ```

2. Grant the service identity read access only. Set `SOUNDQ_METADATA_INDEX`
   to the absolute **in-process** path. For Docker, bind just this file
   read-only, set that variable on the backend service to the container path
   and recreate the backend. A host shell variable alone is not passed to an
   existing container. Keep the old generation until rollback is no longer
   needed.
3. Verify startup reports `Metadata fallback enabled` with the expected
   sequence, date and count. Startup checks the manifest, not every byte.
   An absent or rejected file lets the normal service start without the
   fallback, so readiness alone does not establish that it is active.
4. To update, build another full snapshot and switch to a separately verified,
   newer file. Never rewrite an immutable SQLite file under an open reader.
   The server does not refresh it on a timer. To disable, remove the variable
   and mount and recreate the backend. Do not restore the application database.
