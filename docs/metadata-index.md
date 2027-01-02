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
`weak` for scattered words or a corrected typo, and `none` for no results.

With `artistMbid`, the same route lists or searches one artist's songs or
albums by their MusicBrainz ID. An artist of the same name is never mixed in.

Opening an album uses `GET /api/v1/discover/releases/{release group}`. This
file has no editions, track order or release types, so the page comes from
MusicBrainz or its cache. If the tracklist can't be read, the route answers 503
rather than a list in no particular order.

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
specific edition. Discography lists, editions, tracklists, artwork, exact
source resolution, private-file enrichment and streaming are not supplied by
this file. Grouped search keeps recovered matches but marks the affected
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
a play or permission to contact MusicBrainz. SoundQ shows the snapshot date
and skips ambiguous artist names. Only snapshots less than seven days old
can supply Release radar. These results have no audio or save permissions.

## Build a generation offline

Start with a verified [MusicBrainz snapshot export](catalog-replica.md#portable-batches),
not a delta, an audio archive or the raw database dump. Verify the signed
source, its sequence and timestamp, and the expected entity counts. Record
the SHA-256 of the **entire** exported NDJSON including its footer at the
trusted exporter. Keep the digest separate from the file during transfer.

From `backend/`, use absolute paths in a private, operator-controlled directory.
Set `TMPDIR` and `SQLITE_TMPDIR` to private, disk-backed scratch space.
Allow room for sorting, the staging database and the temporary copy and
journal used to compact it. Do not build in the live mount. The output must
not exist.

```sh
go build -o catalog-admin ./cmd/catalog-admin
./catalog-admin build-index -file "$SNAPSHOT" -sha256 "$EXPORT_SHA256" \
  -out "$NEW_INDEX" > "$BUILD_RECEIPT"
```

Only accept a successful exit. The build checks the export footer, input pin,
entity uniqueness and text index. It packs the private file before computing
its digest and linking the complete generation into place.
Check the receipt's sequence, UTC `asOf`, artist, album and song counts and
byte size. `feedSha256` is the export's internal checksum before the footer.
**`sha256` is the SQLite file digest.** Neither offline command opens the
application database. The file contains public metadata, not audio files,
source URLs or listening history.

## Activate, update and remove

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
