# Enable background radio enrichment

The Go server can fill radio profiles for existing and newly added Library recordings. It is **off by default**. This option is separate from the [manual snapshot importer](radio-api.md#optional-reccobeats-catalog). It does not change the radio API, edit tracks, or write analysis or beat grids.

## Decide whether to enable it

This is a server-wide opt-in, not consent from individual listeners. Enable it only if you can authorize these lookups for all accounts on this database. The provider can associate public identifiers, timing, and your server IP. A series of lookups can reveal interests even without account identifiers.

- MusicBrainz receives a public recording MBID for an exact ISRC lookup. ReccoBeats receives only the resulting ISRCs as `ids` on `/v1/track` and `/v1/audio-features`. Neither lookup sends audio, filenames, source URLs, titles, artist names, edits, account IDs, playlists, plays, or favorites. Treat outbound HTTP diagnostics and proxy logs as sensitive.
- The job selects current Library members with a nonzero recording MBID, `mb_verified`, no private owner, no global user edit, a storage key, and usable canonical title, artist, and duration. This is the shared catalog's definition of public. It does **not** establish the public visibility of an original media URL or permission to share the audio. Private uploads never qualify. Personal display edits neither qualify a track nor affect matching.
- Review [ReccoBeats terms](https://reccobeats.com/docs/documentation/terms-of-service) and [rate guidance](https://reccobeats.com/docs/documentation/rate-limiting). ReccoBeats says its base metadata comes from Spotify and its analysis is its own. Inform users of that origin and check applicable third-party terms before enabling. No API key is needed. Review [MusicBrainz API conditions](https://musicbrainz.org/doc/MusicBrainz_API) and [rate limits](https://musicbrainz.org/doc/MusicBrainz_API/Rate_Limiting), including commercial-use requirements. Keep this off if permissions or the shared outbound budget are unclear.

## Configure the server

Set this variable in the Go server environment and restart the server:

```sh
RADIO_ENRICHMENT_ENABLED=true
```

No Redis, cron job, catalog file, or extra command is required for enrichment. Startup migration creates `radio_enrichment_cache` and `radio_enrichment_gate` in PostgreSQL. No enrichment job or automatic cache reader starts unless the flag is enabled.

If you also set `RADIO_CATALOG_PATH`, a valid file takes precedence for matching profiles. The worker skips those recording IDs and never modifies the file. An unreadable or invalid file supplies no exclusions. Do not use the file as an egress allowlist. Leave automatic enrichment off for a reviewed-list-only installation.

Use one server process per shared MusicBrainz egress budget unless you coordinate all other traffic separately. The worker uses the server's shared MusicBrainz pacer. PostgreSQL coordinates automatic jobs across processes using the same database, **not** other MusicBrainz clients in different processes, independent databases, or standalone CLI runs. Do not run competing imports on the same IP. Keep snapshot configuration consistent across servers.

## What to expect

- The worker loads the local cache in the background. It waits 5–35 seconds before the first scan, then 60–90 seconds after each pass. Each pass claims at most one recording, preferring unseen MBIDs before due refreshes. New additions and later verification need no enqueue hook. A backlog can delay them. Radio requests use only the in-memory index and never wait for a provider.
- The 45-second provider deadline starts before the worker claims a recording. A paused worker gets no extra time when it resumes. The database has a separate three-second deadline to save the outcome, including any provider hold.
- Each job makes at most one MusicBrainz request, then up to four groups of ten ISRCs each (32 codes maximum). Each group makes at most two ReccoBeats lookups, spaced by at least one second after headers. No redirects or explicit HTTP retries. These are local ceilings, not a published ReccoBeats quota.
- One job covers all eligible copies of a recording MBID. The worker compares up to 64 distinct combinations of canonical title, artist, and duration locally, without repeating provider requests. If there are more, it skips the lookup and leaves the recording reserved for six hours.
- The importer joins releases by ID and ISRC. A release qualifies if its title and artist match an eligible copy and its duration differs by at most two seconds. One copy must match all qualifying releases with features. Those features must pass the release consensus check. The worker rechecks the matching metadata before publication. Success updates one recording and publishes an in-memory catalog without restarting. Each server reads the latest 10,000 successful profiles when the database revision changes. During startup or a cache miss, local evidence and any pinned snapshot remain available.
- The cache and new manual snapshots retain each matched provider release's duration. A Library copy must be within two seconds of **every** contributing release, not just another local copy. Older manual snapshots use the approved list duration. Regenerate them to use provider durations.
- Positive ISRC links persist across restarts and ReccoBeats failures. A MusicBrainz 404 or explicit empty ISRC list is cached without polling MusicBrainz again. ReccoBeats profiles, conflicts, and misses are eligible again after 30 days if a qualifying membership remains. This is a refresh interval, not a deletion deadline.
- Failure or interruption reserves the recording for six hours and holds other automatic jobs for 15 minutes. HTTP 429 or 503 extends the shared hold to at least one hour or a longer `Retry-After` when settlement succeeds. A crash before settlement leaves the original reservation. An empty, conflicting, or failed refresh cannot erase a last good profile. A failed reload leaves the previous in-memory catalog in place. If errors persist, disable enrichment and review provider policy and database health before retrying.

## Check progress or stop

Look for `Background radio enrichment enabled` at startup. The following read-only checks avoid listing recording identifiers. A missing gate row means no job has claimed work yet.

```sql
SELECT count(*) AS attempted, count(entry) AS profiles,
       count(*) FILTER (WHERE cardinality(isrcs) = 0) AS without_codes,
       max(published_at) AS last_publication
FROM radio_enrichment_cache;
SELECT next_at AS earliest_next_job, revision FROM radio_enrichment_gate;
```

Set `RADIO_ENRICHMENT_ENABLED=false` and restart every opted-in server to stop automatic lookups and use only the optional manual file and local evidence. Disabling does not erase the cache. Restrict database and backup access. The cache retains MBIDs, public ISRC links, matching canonical metadata, feature observations, and scheduling state even after Library removal. For an approved purge, stop all workers first and remove only the intended cache rows under your database retention procedure. Preserve the gate and any outstanding provider hold. Removing a cache row allows a future lookup if the recording still qualifies.

## Verify offline

From `backend/`, run `go test -count=1 ./internal/radioenrichment ./internal/reccobeats ./cmd/radio-catalog`. For the PostgreSQL journey, set `OMP_POSTGRES_TEST_DSN` to an explicit disposable loopback `postgres://` URL with a user, port, database, and `CREATEDB` permission. Run `go test -race -count=1 -v ./internal/radioenrichment` and check that `TestRadioEnrichmentPostgres` passes rather than skips. It creates and drops its own database and uses synthetic provider responses, not live catalogs.
