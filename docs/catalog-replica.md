# Refresh the SoundQ catalog from a MusicBrainz mirror

`catalog-admin refresh` streams public metadata from a local mirror into the SoundQ catalog in one run. For separate systems, `catalog-export` writes the same `soundq-catalog-v1` NDJSON batch to a file without connecting to SoundQ. Neither tool migrates a database, fetches audio, contacts a tracker or installs a scheduler.

**Use an operator-owned MusicBrainz database.** A read-only copy with a valid replication point supports snapshots. Deltas require a journal on the writable mirror that applies the packets. Never run the setup SQL against SoundQ, a public server, or a physical standby.

## Prepare a verified mirror

1. Check the data rights and feed entitlement for your use. MetaBrainz publishes PostgreSQL snapshots twice weekly and offers hourly packets with an access token.[1][2] Core data is CC0. Supplementary data and replication packets have separate CC BY-NC-SA 3.0 terms.[3] Keep feed credentials with the replication operator, outside the exporter, command arguments and logs.
2. Start with a fresh, isolated PostgreSQL 15 or newer database. Use the stock `musicbrainz` namespace, schema **31**, primary keys, unique GID indexes and mirror indexes.[5][6][7]
   The supported replayer is `acoustid/mbslave` at `be873443eb50ad07ce66089932f38a47fe5c7431`, with no ignored source tables or schema remapping.[8][9]
3. [Verify the complete dated export](catalog.md#storage-and-publication) with `scripts/catalog-seed.py --replica` for both fetch and offline verification.[4] Set `SEED` to the verified dated directory. A core-only receipt is not enough. Require all five archive entries including the same schema, sequence and timestamp. Do not mix exports or seed from an archive without a replication point.
4. With the operator's private `mbslave` configuration, initialize the empty mirror and import the verified local files. The pinned importer supports local paths and skips populated tables. Never resume a partial bulk load over an existing mirror.[8] The replication role needs `musicbrainz, public` as its `search_path` for unqualified mirror triggers. For a role not named `musicbrainz`, set this explicitly on the mirror database and verify `SHOW search_path` in a new connection before sync.

```sh
mbslave init --empty
mbslave import "$SEED/mbdump.tar.bz2" "$SEED/mbdump-derived.tar.bz2" \
	"$SEED/mbdump-cover-art-archive.tar.bz2" "$SEED/mbdump-event-art-archive.tar.bz2" \
	"$SEED/mbdump-stats.tar.bz2"
```

Review the load for skipped tables or errors. Run `ANALYZE` on the mirror. Compare this row with the verified seed. Require exactly one row, `id=1`, schema 31, a positive sequence and a known timestamp. MusicBrainz updates sequence and time together.[10][11]

```sql
SELECT id, current_schema_sequence, current_replication_sequence, last_replication_date
FROM musicbrainz.replication_control;
```

## Install change capture once

Skip this section for snapshots only. Pause replication after the bulk load. Use the **mirror table owner** that runs `mbslave sync`. From the repository root, point a private PostgreSQL service named `mb_mirror_owner` at that mirror and run:

```sh
psql -X -v ON_ERROR_STOP=1 'service=mb_mirror_owner' -f backend/internal/mbexport/journal.sql
```

[The setup transaction](../backend/internal/mbexport/journal.sql) creates `soundq_mb`, records the initial sequence, installs row and truncate triggers, and indexes `l_recording_url(link)`. The reverse lookup complements the standard indexes.[12][13] Allow time, disk and a write lock for this index build. The script refuses to overwrite an existing journal.

Confirm `SELECT ok FROM soundq_mb.coverage` returns `true`. Check that `SELECT seq, as_of, key_count FROM soundq_mb.packet` shows only the seed, with zero keys. Give a separate, non-owner login only `CONNECT` and these reads. Omit the `soundq_mb` grants for snapshot-only mirrors.

```sql
GRANT USAGE ON SCHEMA musicbrainz TO catalog_reader;
GRANT SELECT ON musicbrainz.replication_control, musicbrainz.artist,
  musicbrainz.artist_alias, musicbrainz.artist_credit, musicbrainz.artist_credit_name,
  musicbrainz.release_group, musicbrainz.release_group_alias, musicbrainz.release,
  musicbrainz.release_country, musicbrainz.release_unknown_country, musicbrainz.medium,
  musicbrainz.track, musicbrainz.recording, musicbrainz.recording_alias,
  musicbrainz.l_recording_url, musicbrainz.url, musicbrainz.link,
  musicbrainz.link_type, musicbrainz.link_attribute TO catalog_reader;
-- Only for catalog-export -tracklists:
GRANT SELECT ON musicbrainz.area, musicbrainz.country_area, musicbrainz.iso_3166_1,
  musicbrainz.medium_format, musicbrainz.release_status, musicbrainz.release_group_primary_type,
  musicbrainz.release_gid_redirect, musicbrainz.release_group_gid_redirect TO catalog_reader;
GRANT USAGE ON SCHEMA soundq_mb TO catalog_reader;
GRANT SELECT ON soundq_mb.coverage, soundq_mb.packet, soundq_mb.touched TO catalog_reader;
```

## Publish directly

Start the matching SoundQ server once to migrate its own database. Build `go build -o catalog-admin ./cmd/catalog-admin` from `backend/`. Set the read-only `SOUNDQ_MB_REPLICA_URL` and the separate `SOUNDQ_CATALOG_DSN` privately. Use explicit PostgreSQL URLs with host, port, user and database. Do not give SoundQ the sync operator’s login or feed token.

```sh
./catalog-admin status
./catalog-admin refresh -bootstrap
./catalog-admin status
```

Use `-bootstrap` once, only for an empty catalog. This does not install the journal. Check the returned **sequence**, **asOf** and **digest** against `status` and compare the sequence and UTC time with the mirror. Verify search and releases from a signed-in client. For subsequent daily or hourly runs:

1. On the mirror, as the replication operator, run `mbslave sync`. Stop on failure. Check the last applied upstream packet and age.
2. With only the reader and publication credentials, run `./catalog-admin refresh` without `-bootstrap`. This streams the batch without an intermediate file. It accepts only a contiguous journal anchored at the published sequence **and** timestamp. A failure cannot trigger a full replacement.
3. Check `./catalog-admin status` again. A successful `replay: true` means no new publication. Alert on the age of `asOf`, even when sync exits successfully. A fresh run against a stale mirror is still stale. After an uncertain exit, check the actual target before retrying. Run only one publisher at a time.

## Portable batches

Build from `backend/`. Supply `SOUNDQ_MB_REPLICA_URL` through the reader's private environment. Specify the PostgreSQL host, port, user and database explicitly. The CLI defaults to `sslmode=verify-full` and read-only transactions. It does not fall back to `DATABASE_URL`.

```sh
go build -o catalog-export ./cmd/catalog-export
./catalog-export -snapshot -out seed.ndjson
```

If you want a [MusicBrainz-first fallback](metadata-index.md), stop here
and use the snapshot with `catalog-admin build-index`. The following steps
publish a separate local-first catalog instead.

1. Pass the successful batch to `catalog-admin import -file "$ABSOLUTE_FILE"` on the SoundQ side. Verify publication and record the sequence **visible in SoundQ**, not just the latest export. Keep the last good snapshot and the batches needed for recovery.
2. Hourly or daily, run one `mbslave sync` as the replication operator. It requests consecutive packets and commits each packet in one transaction.[8] If replication fails, investigate before advancing. Check replica age separately from publication age.
3. Read `PUBLISHED_SEQUENCE` from the last successful publication in the same catalog. As the reader, run `./catalog-export -from "$PUBLISHED_SEQUENCE" -out next.ndjson`. This covers every packet after that sequence through the current read snapshot. Import only on exit **0**. Verify publication before moving the checkpoint. Do not overlap publishers.
4. On exit **3** the mirror has no newer packet. No new file is published. Exit **2** means invalid configuration or usage. Other failures invalidate the run. Never import an old file left at the same path after a failed run. A new packet with no affected records still produces a valid zero-row delta.

Omit `-out` to stream to stdout. Check both pipeline exits and the complete footer before publishing. The footer counts data rows and hashes the exact UTF-8 header and data bytes including each LF, not the footer. The hash detects truncation or corruption, not authenticity. File output uses a private temporary file in the same directory, sync, close and rename. Set `-timeout` for the database read, default `12h`. Budget for PostgreSQL temporary disk and delayed vacuum during long snapshots.

## Handle gaps and recovery

The exporter reads `replication_control`, the journal and the projected rows in one `REPEATABLE READ READ ONLY` transaction. `asOf` is `last_replication_date` in UTC. It is not the time the command ran.

- Each watched change records old and new keys under the packet's local transaction ID. A deferred foreign key prevents orphan changes. One control update must advance exactly one sequence. A deferred trigger records the key count at commit, even when the control row changes first.
- Deltas require the base packet, every subsequent packet, matching counts, active triggers and an exact final sequence and timestamp. [Affected keys](../backend/internal/mbexport/affected.sql) include former owners, credit dependents, release dates, media, tracks and recording links. The exporter reads keys in pages of 512. It emits one final upsert or tombstone per affected identity. Some dependents may project to unchanged values. There is no full-catalog hash pass.
- Retry a transient connection or permission failure from the **published** sequence after fixing the reader. If the feed lacks a required packet, schema changes, the journal loses coverage, or the mirror is restored or manually edited, stop. Preserve the last publication. Never edit the sequence to skip a gap. The journal cannot verify packet provenance, detect an omitted upstream operation or undo privileged tampering.
- To replace a damaged mirror, seed a fresh compatible database, install its journal, then sync **strictly past** the current SoundQ sequence. Its timestamp must not be older either. If sync cannot get there, wait for a newer verified dump. Equal sequence is reserved for replay of byte-identical batches. A snapshot cannot replay a delta with the same end sequence.
- Export a new complete snapshot to a new file. Review withdrawals: a removed recording retires its streams, including when MusicBrainz merges the ID. Saved copies survive. Confirm `CURRENT` from `catalog-admin status`, then run `catalog-admin import -file "$ABSOLUTE_FILE" -replace-at "$CURRENT"`. Verify the new status, selected recordings and the next incremental run. Do not reuse `-bootstrap` or force a watermark.
- Retain at least the oldest base still needed by any consumer, including that packet and its keys. Only the operator may retire **strictly earlier** `soundq_mb.packet` rows. Their keys cascade. Keep retention separate from export. Never truncate or reload watched tables in place.

## Interpret the rows

Artists, release groups and non-video recordings keep their distinct MBIDs. `version` is the entity's disambiguation comment. Artist credits retain display text, ordered artist IDs, credited names and canonical names. Aliases include alternate and sort names, edition titles for albums and non-data track titles for songs. A single and a later album can share one song. A live recording keeps its own ID. No track placement is required for a standalone recording.

`weight` is a tie-breaker, not a play count. Artists use the number of credit entries naming them. Release groups use their official release count. Recordings use official releases across their retained placements, counting a release once even if it has multiple territories or track positions. A catalog edit to those credits or placements can change the order of future searches without changing any Library entry.

The exporter derives dates from country and unknown-country release events, ignoring status 6 for dating, as in the upstream date functions.[14] Songs use their own placements, not the first release of the entire group. The earliest dated group is primary, with MBID as the tie-breaker. Dates retain year, month or day precision. Future dates stay in the export so the consumer can reevaluate release eligibility without another edit. This is not a market-specific feed.

`sourceUrls` contains only exact HTTPS YouTube Music watch links and SoundCloud track permalinks. The relation must point directly from an audio recording to a URL, be active, carry no attributes and have the recording-specific free streaming or streaming type.[15][16] Links are for deliberate external opening, not playback permission. The exporter never contacts the linked site.

Text collapses whitespace and control characters and stops at a UTF-8 boundary within 2,048 bytes. The bounded projection keeps at most 128 aliases, 128 artist IDs, 128 credit names, 512 release groups and 32 links. Candidate limits apply before final cleanup and deduplication. For a required name that consists only of legal non-ASCII whitespace, retain the MBID and use `[untitled]` or `[unnamed artist]`. These substitutions count toward `limited` on `catalog-export` stderr. Use the reported kind and MBID to check a projection failure on the mirror. Invalid identities, missing required titles or credits, oversized lines above 1 MiB and empty snapshots fail the export. Measure initial load cost, packet overhead, large credit fan-out and end-to-end lag on your own mirror before activation.

## Check offline

From `backend/`, run `go test -count=1 -v ./internal/mbexport/...`. The PostgreSQL cases need an explicitly disposable loopback `OMP_POSTGRES_TEST_DSN` with `CREATEDB`. Check that they ran rather than skipped. The tests use synthetic metadata, create and drop private test databases, and exercise the built CLI without a live feed.

## Sources

[1] https://metabrainz.org/datasets/postgres-dumps  MetaBrainz PostgreSQL exports

[2] https://musicbrainz.org/doc/Live_Data_Feed  MusicBrainz Live Data Feed

[3] https://musicbrainz.org/doc/About/Data_License  MusicBrainz data licenses

[4] https://musicbrainz.org/doc/MusicBrainz_Database/Download  MusicBrainz dump integrity and files

[5] https://raw.githubusercontent.com/metabrainz/musicbrainz-server/4ce1fbd44e5c35a605a66fb9063833d5cff817b7/lib/DBDefs/Default.pm  MusicBrainz Server active schema

[6] https://raw.githubusercontent.com/metabrainz/musicbrainz-server/4ce1fbd44e5c35a605a66fb9063833d5cff817b7/admin/sql/CreateTables.sql  Public table definitions

[7] https://raw.githubusercontent.com/acoustid/mbslave/be873443eb50ad07ce66089932f38a47fe5c7431/mbslave/sql/CreateTables.sql  mbslave table definitions

[8] https://raw.githubusercontent.com/acoustid/mbslave/be873443eb50ad07ce66089932f38a47fe5c7431/mbslave/replication.py  mbslave importer and packet transaction

[9] https://raw.githubusercontent.com/acoustid/mbslave/be873443eb50ad07ce66089932f38a47fe5c7431/README.rst  mbslave operator commands

[10] https://raw.githubusercontent.com/metabrainz/musicbrainz-server/4ce1fbd44e5c35a605a66fb9063833d5cff817b7/admin/sql/CreateReplicationTriggers2.sql  Replicated tables and events

[11] https://raw.githubusercontent.com/metabrainz/musicbrainz-server/4ce1fbd44e5c35a605a66fb9063833d5cff817b7/admin/ExportAllTables  MusicBrainz sequence and timestamp update

[12] https://raw.githubusercontent.com/acoustid/mbslave/be873443eb50ad07ce66089932f38a47fe5c7431/mbslave/sql/CreateIndexes.sql  Base indexes

[13] https://raw.githubusercontent.com/acoustid/mbslave/be873443eb50ad07ce66089932f38a47fe5c7431/mbslave/sql/CreateMirrorIndexes.sql  Mirror indexes

[14] https://raw.githubusercontent.com/metabrainz/musicbrainz-server/4ce1fbd44e5c35a605a66fb9063833d5cff817b7/admin/sql/CreateFunctions.sql  Release date functions

[15] https://musicbrainz.org/relationship/7e41ef12-a124-4324-afdb-fdbae687a89c  Recording to URL: free streaming

[16] https://musicbrainz.org/relationship/b5f3058a-666c-406f-aafb-f9249fc7b122  Recording to URL: streaming