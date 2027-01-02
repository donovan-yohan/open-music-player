# SoundQ catalog

A catalog result identifies a recording, release group or artist. A source is
one way to reach a particular recording. Your Library is the set you saved.
Publishing metadata grants neither playback nor membership.

For recommendations before your first play, see [Import YouTube Music and Spotify preferences](youtube-music.md).
The import supplies artists and songs for ranking. It does not add sources to the catalog.

| Action | What changes |
| --- | --- |
| Search a published catalog, browse an album, see new releases | Reads the local publication and your own availability. No provider search. |
| [Search music in Discover](metadata-index.md#discover-music-search) | Reads the publication, or the metadata index before one exists. Asks MusicBrainz only if nothing matches or you ask for newer music. Never searches uploads. |
| [Compare sources](recording-sources.md) | Shows saved copies, approved full streams and known links for this recording. |
| Search Soulseek | When enabled for you, sends the selected artist and title to peers. Only reported audio details come back. |
| Find a release | Optionally asks [Prowlarr](catalog-offers.md) about one selected album. No request to acquire it. |
| Find more sources | Requests provider metadata for the selected recording. A possible match is not a verified stream. |
| Wrong version / Undo | Hides one copy for you or reverses that exact choice. Other listeners, saved songs and other copies are unaffected. |
| Play or skip a discovery track | Moves the requested recording ahead of background work. No Library entry or playlist write. |
| Keep | Adds the selected copy to your Library if retention is allowed. |
| Like a discovery track | Keeps that copy and marks it as a favorite for you only. |
| Add / Save and add | Adds an owned copy or saves and adds in one transaction, to your own private playlist only. |

Studio, live and remix recordings can have the same name. SoundQ groups
sources by recording MBID, not by title or uploader. Multiple releases can
point to one recording. The album ID is a release **group**, not a particular
pressing. Unidentified uploads remain separate from catalog identity.

To reverse **Wrong version**, open **Sources** on that recording and use
**Undo** for the hidden copy. This removes a personal preference, even if the
original link has disappeared. It cannot reactivate an expired stream. **Find
more** is still required to search the providers again. An older device cannot
undo a later rejection of the same copy.

## Listening and upgrading

Use **Discover** to look up a song, album or artist. Open **Sources** on a
song to compare copies. A link opens the provider; it does not mean that
SoundQ can play or save the recording. **Other uploads** searches outside
the published catalog. These searches do not populate your Library.

* On a private playlist, **Recommended songs** follows the saved tracks. SoundQ looks for songs like the playlist before turning to your other favorites and listening history. **Add** uses a saved track. **Save and add** keeps an approved copy and adds it to this playlist in one action. Neither starts a download job.
* With radio on, the playlist and Queue use the same suggestions in the same order. Manual requests play before the rest of your selection. Turning radio off stops future continuation, not the song you’re listening to. Dismiss a suggestion or refresh the list without changing your playlist.
* **Song similarity** uses the music you chose and your listening profile. **Mix compatibility** adds a tempo requirement and favors a smoother transition. It doesn’t edit your mix. When you start from the Library, radio can draw on a wider range of familiar artists and recent releases.
* A Library-only choice restricts the same ranking to saved tracks. When both sources are allowed, an unavailable catalog leaves Library matches in place. A discovery station uses only authorized unsaved recordings and stops if none are available. **Keep** is available only for copies you can save.
* Leaving a discovery station returns to your previous queue, paused. If the queue had already finished, Play starts the last song again.

See the [radio API](../backend/docs/radio-api.md) for playlist, song and Library inputs, eligibility and playback checks.

The server can be upgraded before the clients. Existing clients still use
Library search, signed playback, playlists and Library-only radio. A recording
kept by a newer client appears as an ordinary saved song, even if the operator
later withdraws it from discovery. Changing the shared recording identity of
such a copy is refused, including from an old match editor. Personal display
edits are separate. Update the app to get the new catalog and radio controls.

Before the first upgrade, back up the database and stop writers, including
older servers and import jobs. Startup briefly needs both the tracks and
Library tables. If a writer holds either one, startup retries for up to five
seconds. Drain the writer before restarting. A rollback to the preceding
server keeps the database checks that protect previously saved copies.

To recover a **pre-catalog backup**, restore it to a fresh, empty database
and verify Library and playlist counts there before switching over. Do not
restore it in place on a migrated database: even an empty catalog has foreign
keys to users and tracks. The older dump cannot remove those dependencies
with `pg_restore --clean`. Keep the current database intact until you have
verified the recovery.

## Discover without a published catalog

When you check an Android release, start with songs in the Library but no
published catalog or connected household sources. Try **Play beyond Library**. The app should explain that
radio beyond your Library is unavailable and keep the queue and suggestions.
Choose **Play next** on a Library suggestion and turn on **Radio after queue**.
Let the songs finish. Check that the suggestion plays, the playlist resumes,
and two more eligible songs start without a tap.

Check a published catalog without playable copies separately. Only claim
full-song playback after an approved copy plays on the target installation.

With a sealed [metadata index](metadata-index.md), enter a query and choose
**Find recordings**. Open a song to see its copies. The separate **Albums**
tab appears when release search is configured. You can also open a local
recommendation directly. None of these actions automatically searches peers.

Before the first publication, Android releases that don't use Discover music
search look up song sources, artists, and albums separately. A temporary failure of an existing local catalog does
not send your query to an outside service.

The optional [metadata fallback](metadata-index.md) lets the server check
MusicBrainz first, then search a read-only snapshot on failure. It also helps
New releases when there is no usable previous list. A successful search with
no matches stays empty. This file does not provide playable songs.

If MusicBrainz is busy, Android can show earlier matches for the same search.
The server reuses a cached page for 24 hours before requesting an update.
After that, it can reuse a nonempty page less than seven days old if the
provider returns 429 or 503. A failed update never extends that limit.
**Retry artists** and **Retry albums** repeat only the selected search.

In this mode, **New releases** uses your recent listening. The server allows
one refresh attempt per account every 24 hours, even if the attempt fails.
**Try again** checks the server, not necessarily MusicBrainz. If a refresh
fails, Android can show the previous list and its date for up to 72 hours
from the last successful update. The server checks your current Library
before returning any song and omits releases outside the 90-day window.
If the Library check fails, Android offers **Try again** instead of reporting
an empty list.

On web and desktop, **Retry** on the Artist or Album tab asks the server
for results again. The server may use cached results or respect a rate limit
without contacting MusicBrainz. Your songs and source selections stay in
place. If a failed source search left the Song tab empty, **Retry** checks
only the failed sources and keeps the artist and album results.

## Storage and publication

Keep the signed archives and completed exports on bulk storage. Keep the live
PostgreSQL data, indexes and temporary tables on fast local storage. A large
NAS does not make the serving database fit on a small VM. Size the replica,
application DB, indexes, temporary COPY, WAL and rollback space separately.
Use separate databases and credentials for the read-only MusicBrainz source
and the SoundQ publication target. Never point an importer at a listener's
Library as if it were a replica.

1. Start the matching Go backend first. Its startup migration owns the tables.
   Set `CATALOG_TIMEZONE` to a deployment-wide IANA zone such as
   `America/Toronto` or leave it unset for UTC. Catalog endpoints need a
   signed-in account. Before the first publication, search and releases return
   404 (`CATALOG_NOT_PUBLISHED`). Clients can fall back to the existing
   provider flow on that response or a recognized older server. A generic
   404 or temporary failure (503) does not trigger a provider search.
   Retry or choose **Other uploads** explicitly.
2. Select a dated [MusicBrainz export](https://musicbrainz.org/doc/MusicBrainz_Database/Download)
   and the official public signing key. Verify the fingerprint independently:
   `D5E63B4BDCCE195642948684B8FC2375C777580F`. Provide a dedicated binary
   public keyring for `gpgv`. The helper downloads no audio or listening data.
3. For an explicit fetch, prepare a dedicated operator-owned directory with a
   regular `.soundq-catalog` file containing exactly `soundq-catalog-v1` and
   one LF. On Linux, mount the dedicated NFS export at the directory itself
   and pass its exact `findmnt` source as `--nfs-source`. Do not write a
   marker before verifying the mount. Use `--local` **instead** only on a
   local disk. Use Python 3, `curl`, `gpgv`, and `findmnt` for NFS.

   ```sh
   python3 scripts/catalog-seed.py --root "$CATALOG_ROOT" --snapshot "$DATED_SNAPSHOT" \
     --keyring "$PUBLIC_KEYRING" --replica --nfs-source "$EXPECTED_NFS_SOURCE" --fetch
   python3 scripts/catalog-seed.py --root "$CATALOG_ROOT" --snapshot "$DATED_SNAPSHOT" \
     --keyring "$PUBLIC_KEYRING" --replica
   ```

   `DATED_SNAPSHOT` is an explicit `YYYYMMDD-HHMMSS` UTC directory. The second
   command verifies the files offline. `--replica` requires the five archives
   used by the [mirror loader](catalog-replica.md), checks each digest against
   the signed manifest and requires matching dates, schema 31 and replication
   sequence. Only load the set after a successful **whole-set** receipt. Without
   `--replica` this verifies just the core file, useful for metadata experiments
   but not a complete mirror seed. Retry an interrupted transfer in place. For
   a bad digest, quarantine that partial file and verify the date, signer and
   upstream bytes before starting over. Keep the last good snapshot.

   MusicBrainz [names the directory](https://github.com/metabrainz/musicbrainz-server/blob/4ce1fbd44e5c35a605a66fb9063833d5cff817b7/admin/RunExport#L29)
   before the database [records its own UTC timestamp](https://github.com/metabrainz/musicbrainz-server/blob/4ce1fbd44e5c35a605a66fb9063833d5cff817b7/lib/MusicBrainz/Script/MBDump.pm#L90).
   The verifier accepts the named second or the very next second. All archives
   in a replica seed must still have the same signed timestamp.
4. [Prepare the replica and export](catalog-replica.md). Build the operator
   binaries from `backend/` with `go build -o /your/bin/catalog-export
   ./cmd/catalog-export` and `go build -o /your/bin/catalog-admin
   ./cmd/catalog-admin`. Supply `SOUNDQ_CATALOG_DSN` privately as an explicit
   PostgreSQL URL with user, host and database. Use the intended target, not
   implicit libpq defaults. The admin command does not migrate the database.

   ```sh
   # From the verified mirror, with SOUNDQ_MB_REPLICA_URL set for its reader:
   catalog-admin status
   catalog-admin refresh -bootstrap  # only for an empty publication
   catalog-admin status
   ```

   If the two databases cannot be reached from the same machine, use the
   [file workflow](catalog-replica.md#portable-batches) instead. Import an
   absolute, clean, regular file with `catalog-admin import -file "$COMPLETE_EXPORT"`.
   Alternatively, pipe a **previously verified** export into the receiver:

   ```sh
   catalog-admin import -file - -sha256 "$EXPORT_SHA256" < "$COMPLETE_EXPORT"
   ```

   The API image includes `/app/catalog-admin`. Run it as the image user in
   the intended database environment; do not publish a port or put a DSN on
   the command line. Use stdin without a TTY. `EXPORT_SHA256` is the reviewed
   lower-case hash of the entire uncompressed file, including its footer.
   It is **not** the digest inside that footer. A wrong pin or incomplete stream
   aborts the transaction. Streaming saves a local file copy, not PostgreSQL
   staging, index, WAL, rehearsal or backup space. Check all of those before import.

   Compare `sequence`, `asOf` and `digest` with the publication. Verify a known artist,
   song and album using the authenticated API. A partial file, bad footer,
   older timestamp, duplicate identity or sequence conflict leaves the old
   publication in place. Replaying the same bytes is safe. For an ambiguous
   command exit read `status` before retrying.

### Keeping releases current

For a daily or hourly refresh, apply every intervening packet with `mbslave sync`
on the mirror. After a successful sync run `catalog-admin refresh`, then
`catalog-admin status`. The refresh reads only changes since the **published**
sequence, including affected credits, releases and placements. It verifies the
base timestamp and journal before publication. Compare the mirror and application
watermarks with the current time, not the job start time. A successful no-op
(`replay: true`) does not make old data fresh. A packet with no catalog changes
still advances the watermark. Neither command runs a scheduler.

On a gap, leave the last good publication serving. Never use `-bootstrap` to
repair a live index. Follow [strictly forward recovery](catalog-replica.md#handle-gaps-and-recovery)
before considering a replacement. An empty snapshot is refused.

A future release with an exact date becomes eligible at local midnight
without a reimport. A month or year alone never invents a release day. A
release missing upstream still needs an upstream edit and a successful
publication. `/catalog/search` never contacts MusicBrainz. The newer
[Discover music search](metadata-index.md#discover-music-search) asks it only
when the local copy has no match at all, or when the listener asks for newer music.

## Audio and retention

For full playback the operator must have the right to serve the **specific
recording** to the server's signed-in listeners. Do not use this path for
private files, arbitrary provider links or a match inferred from text. No
existing personal upload becomes a catalog source on upgrade.

* Verify the recording, version, duration and rights before publication. Use
  a local stereo MPEG-1 Layer III file, 44.1 or 48 kHz, at most 10,000,000
  bytes and ten minutes, with Xing/Info and LAME or Lavc gapless metadata,
  no ID3 prefix. Its measured duration must agree within both 2% and two
  seconds of the known catalog duration. Review the final file's SHA-256.
* Supply the same private object store used by the backend: `MINIO_ENDPOINT`,
  `MINIO_BUCKET`, `MINIO_ACCESS_KEY`, `MINIO_SECRET_KEY`, `MINIO_USE_SSL`
  and optional `MINIO_REGION`. Keep secrets out of command arguments and
  logs. Use a new random source UUID per approved copy. `RIGHTS_REF` is a
  non-secret operator record reference; `EXPIRES_AT` is RFC 3339.

  ```sh
  catalog-admin publish -file "$APPROVED_MP3" -mbid "$RECORDING_ID" \
    -source-id "$SOURCE_ID" -sha256 "$REVIEWED_SHA256" \
    -rights "$RIGHTS_REF" -expires "$EXPIRES_AT"
  ```

  This grants temporary listening only. Add `-allow-save` at first publication
  **only** if listeners may retain a permanent copy after expiration or
  withdrawal. An uncertain object write is never repeated blindly. Retry the
  identical command to check the reserved object's readback. If an exact
  missing-object response confirms a pending upload never landed, stop other
  attempts and verify no writer is in flight. Revoke the failed reservation,
  confirm the revocation, then approve a new source UUID. For an ambiguous
  error, check storage and retry readback. Never replace a retained asset with
  another recording.
* Inspect the exact source on the recording. Revoke with `catalog-admin revoke
  -mbid "$RECORDING_ID" -source-id "$SOURCE_ID"`. Verify the source has
  disappeared and a new stream request is refused. Revocation cannot recall
  bytes already delivered. Withdrawal of a song retires its grants. It does
  not delete saved copies, custom metadata or playlists. Do not expire the
  object-store prefix as if it were a cache: a retained track may refer to
  the very same object.

### Prepare a reviewed set from disk

Use this for a set of local files you can share with everyone on this server.
No Library is scanned. The input can be a read-only mount; verify the mount
and ownership first. Run as an unprivileged operator with a current FFmpeg
build containing `libmp3lame`. Keep staging on a trusted local disk outside
both the media share and any served directory.

1. Make a UTF-8 list with no header: one recording MBID, a literal tab, the
   relative file path, then LF. Use absolute paths for the three flags below.
   One set covers 1–200 files under the same root, with the same permission,
   expiry and retention policy. Split sets if these differ. The input types are
   MP3, FLAC, WAV, AIFF, Ogg and Opus. Each input is limited to 256 MiB.
2. Run `prepare` with the catalog connection. No object-store credentials
   are needed. The output directory must not exist. SoundQ copies an already
   compatible MP3 unchanged. Other files are converted to a private gapless
   stereo MP3, without artwork, chapters or tags. Originals stay untouched.

   ```sh
   catalog-admin prepare -file "$LIST" -root "$READ_ONLY_AUDIO" -out "$NEW_REVIEW_DIR"
   ```

3. Compare each row in `review.ndjson` with the original, including the
   recording, version, duration and your rights. Listen to the staged files
   named by `sourceId`. Duration alone cannot identify a performance. Review
   the exact file hashes and retain the returned SHA-256 of the whole review.
   A failed preparation may leave private files; it grants nothing. Use a new
   review directory after correcting the list. Never treat a partial directory
   as an approved set.
4. Only after approval, supply the storage credentials. The default permits
   streaming only. Use `-allow-save` only if **every** row permits permanent
   retention. The command rechecks all identities and bytes before the first
   grant, then reserves and reads back each object separately.

   ```sh
   catalog-admin publish-set -file "$NEW_REVIEW_DIR/review.ndjson" \
     -sha256 "$REVIEWED_SET_SHA256" -rights "$RIGHTS_REF" -expires "$EXPIRES_AT"
   ```

The set is not an all-or-nothing transaction. A failure reports the line and
number confirmed. Keep the private review for reconciliation. Retry with
**the same review, source IDs, rights, expiry and flags**, not a new `prepare`.
A prior reservation is checked, not uploaded again. Inspect missing objects
or revoked grants individually as described above. Granting a source never
adds a track to a listener's Library.

## Household radio

Use this on a private server whose signed-in listeners can share one copy
of a recording. Every account has its own Library, favorites and hidden
sources. Connecting a source does not share anyone’s existing Library or
private uploads. The server does not infer households from the network.

Radio can now use the [metadata index](metadata-index.md) before the first
catalog publication. A new recommendation can appear before the file is
ready. The server prepares the first two new recordings in the background.
Selecting a later one gives it priority and starts preparing its successor.
If a source misses, the player can try another recommendation. A match in
Discover or a successful preview alone cannot supply a full recording.

### Connect a source

Run `catalog-admin` with the explicit database and object store settings
above. Use `radio-status` before and after changes. Pick an expiry inside
your permission window and a nonsecret reference for the permission to
play and retain the recordings. Without `-allow-save` the command refuses
to connect. The upgrade enables no new provider by itself.

```sh
catalog-admin radio-status
catalog-admin radio-connect -provider local -rights "$REFERENCE" -expires "$UNTIL" -allow-save
catalog-admin radio-attach -origin "$ORIGIN_ID" -mbid "$RECORDING_ID" \
  -artist-mbid "$ARTIST_ID" -artist "$ARTIST" -title "$TITLE" \
  -sha256 "$REVIEWED_HEX_DIGEST" < approved.mp3
```

Use the origin UUID returned by `radio-connect` and an RFC 3339 expiry.
The file must meet the [audio requirements](#audio-and-retention). A local
file can fill an outstanding request with matching recording, artist, title
and duration. It cannot replace an active upload or a ready copy. Keep your
original file: unsaved attachments are temporary too.

For automatic lookup, enable `DISCOVERY_PREVIEW_ON_DEMAND` and connect
`youtube` (includes YouTube Music) or `soundcloud` separately with the same
`radio-connect` options. Lookup can send the public recording ID to
MusicBrainz and artist and title to Discover’s search providers. The worker
checks the canonical upload, public availability and an explicit public
domain or CC0 declaration before reading the audio. A missing declaration,
ordinary upload license, private link or partial file does not qualify.
The backend image includes the SoundCloud visibility adapter at
`/usr/share/soundq/radio-plugins`. A bare server without that adapter
cannot verify SoundCloud visibility. Manual previews do not use it.
For other recordings use `radio-attach` with your own approved file.

Radio and Discover use the same download processor. When both select the
same eligible upload, a single worker fetches the full rendition, encodes
it using the normal import settings, and checks the stored bytes. Concurrent
requests wait for that file, even across accounts and server processes.
An excerpt or a seekable preview is never promoted. Discover keeps different
uploads distinct even if their tags and rounded lengths are identical.
Each request still needs a checked source,
and Radio also requires an active approval for that recording. A personal
import that does not qualify for sharing stays outside the Radio pool.

`catalog-admin radio-disconnect -origin "$ORIGIN_ID"` stops new access
through that origin. Withdrawing a network source also cancels unresolved
offers because they have no chosen provider yet. Refresh Radio to request
new offers from the remaining sources. Reconnecting never revives an old
offer. A replacement can serve the same recording without touching anyone’s
kept Library file. Disconnect all network origins to stop automatic lookup;
manual Discover search is independent.

### What stays on disk

* Radio schedules one job per recording. The download is shared by exact
  provider upload, not by title or by listener. Listeners
  must each receive a recommendation before playing that copy. An offer
  lasts 24 hours. A failed search cools down for 15 minutes.
* Fresh Discover Weekly and New Releases pages can prepare up to 20
  visible recordings each at low priority. Pages refresh on request.
  Reading an old page does not submit it again.
* Cleanup runs at startup and every ten minutes. It removes unsaved files
  after seven days without use, or sooner near the 10 GB temporary budget.
  Active offers and uploads protect their files. If protected files fill
  the budget, Radio must wait for space. A personal import can still proceed.
  An upload whose completion could not be confirmed remains quarantined
  and counts against the budget; a timeout is not proof the writer stopped.
* Keep and Like reuse the same object. The first save removes it from the
  temporary budget. Another listener saving it adds a membership, not a
  second file. Cache cleanup never removes a promoted file. The first save
  schedules the usual Library analysis (including tempo and key when
  available). Preparing or playing a recommendation does not save it.

## Radio and playlists

Use [`POST /api/v1/radio/recommendations`](../backend/docs/radio-api.md)
for playlist suggestions, Queue, song radio and Library listening. A choice
is either a saved track or an offer for a **full** recording. The server
excludes playlist members, considers related recordings, artists and albums,
and uses tempo and key when available. Automatic playback requires a
verified, authorized file, never a short preview or a search result. Playing a song
does not require permission to save it.

Older clients can still call `POST /api/v1/catalog/recommendations`. On that
route radio returns only unsaved recordings and playlist suggestions require
ownership or permission to save.

For cross-artist matches the operator can run `catalog-admin neighbors -mbid
"$RECORDING_ID"` for a public recording already in the catalog. This explicitly
sends that MBID, not a user ID, playlist or listening history, to
[ListenBrainz Labs](https://labs.api.listenbrainz.org/similar-recordings).
The command pins a model and stores ranked IDs for up to 30 days. It does not
fetch music. Do not submit a whole mirror to the public API. Radio also works
without this optional data.

Clients request an exact recording and source, keep the current song and at
most one pending successor in memory, and recheck the source before a
buffered handoff. The server validates the complete object before issuing a
private `no-store` response. Never persist or hand out a catalog stream as a
Library playback URL. A playlist or Library mutation requires an explicit
user action. For errors after a write, re-read the actual membership and
playlist instead of assuming the write failed.

See the [OpenAPI contract](../backend/api/openapi.yaml) for request bodies,
status codes, source identifiers and stream headers.
