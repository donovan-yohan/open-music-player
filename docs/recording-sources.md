# Recording sources

One MusicBrainz recording can have several copies. Open **Sources** for the recording to compare them. Choose a Library copy to play that specific file. A different take with the same title stays a different recording. A link opens the provider; it is not streaming permission. An album listing says nothing about which version of a song is inside.

| Item | Identity and lifetime | Available actions |
| --- | --- | --- |
| Recording | MusicBrainz recording ID | Inspect sources |
| Library copy | Account membership and track ID | Play that copy |
| Authorized catalog copy | Active grant and source ID | Play, save if permitted |
| YouTube or SoundCloud result | Validated link for this recording | Open original |
| Soulseek listing | Peer-reported audio details for this search | Compare only |
| Prowlarr release | Indexer result for a release group | Compare only |

The [recording](https://musicbrainz.org/doc/Recording) identifies the audio, not an album pressing or a composition. The [release group](https://musicbrainz.org/doc/Release_Group) groups editions. A source lookup never joins songs by title. SoundQ lists up to 32 verified, non-private Library copies for the current listener and, with a publication, up to 32 authorized copies. Unknown or unverified tracks remain in the Library without a guessed match.

Stored audio details describe the individual copy. Opening Sources does not change a playlist, replace the file in a queue or move timing, analysis or mix decisions to another copy. The existing URL import path, including yt-dlp where configured, remains separate. Neither a peer listing nor a release listing is an input to it.

## What goes online

* Open a local pick in **For you** or **Release radar** to check the exact recording. The server returns a reference for each displayed recording, not for the other candidates it considered. Older clients can ignore the [reference map](../backend/docs/taste-api.md). Online suggestions and servers without references retain explicit search by name.
* On a server with `GET /discover/music`, the web and desktop app lists music by its metadata and has no **Find recordings** page. Uploads have their own tab, asked only when opened. Adding a song with no match opens **Choose source**, which sends that song's ID and your words, or your link, to the configured web providers.
* On older servers, ordinary Discover can still query existing search providers. **Find recordings** reads the server's snapshot, even if external search is unavailable. Opening **Sources** reads existing copies and links. **Find more** asks the configured web providers for matches. It does not search Soulseek.
* **Search Soulseek** broadcasts the selected public artist and title using the operator's account. The network can see the search and the connection. SoundQ sends no private history, account ID, playlist, filename or listening weight. Search is optional and separate from [online artist matching](youtube-music.md).
* Under **Albums**, **Find release** (selecting the album on Android's snapshot screen) sends the public artist and album title to [Prowlarr](catalog-offers.md). Results say which approved indexer supplied the listing. [Search can return an empty list after an upstream failure](https://github.com/Prowlarr/Prowlarr/blob/0a845e4edd175c71394b5385938980824be17121/src/Prowlarr.Api.V1/Search/SearchController.cs#L153-L194). No results is not proof that a release does not exist.

SoundQ already owns the Library and recommendation profile. [Lidarr](https://github.com/Lidarr/Lidarr) manages a music collection and [Soularr](https://github.com/mrusse/soularr) connects its wanted list to slskd. Neither is required to compare a selected recording. Running a second importer against the same storage would add a writer without verifying recording identity.

## Discover and Sources

Use the existing authenticated API under `/api/v1`. Keep normal Discover, uploads, podcasts and the published catalog intact. Never treat an error or a missing publication as permission to send text to a peer network.

* When a sealed metadata index is mounted but no catalog is published, the existing `CATALOG_NOT_PUBLISHED` response to catalog search or releases advertises `recordings` in `X-SoundQ-Sources` (comma-separated, independent of `rss`). For a nonempty query, **Find recordings** opens `GET /catalog/source-search?kind=song&q=…&limit=20&offset=0`. The response has the usual catalog page shape. When `offersEnabled` is true, **Albums** uses the same endpoint with `kind=album`. This search stays local. Do not infer availability by probing a server without the capability.
* Each snapshot entry includes `indexRef`, an opaque string matching `^[0-9a-f]{64}\.[0-9a-f]{16}$`. Carry it with the selected kind and `mbid`, never as a numeric ID. `GET /catalog/recordings/{mbid}/sources?indexRef=…` returns a Sources response with the same `recording.indexRef`. **Find more** adds `lookup=providers` only on request. Snapshot rows have no radio, save, reject, or add-to-playlist controls. Exact Library copies can still play. Open an album's existing release listings only on demand with `GET /catalog/release-groups/{mbid}/offers?indexRef=…`. These are release groups, not individual song files. Published catalog requests omit `indexRef` and retain their existing behavior.
* A playable source may contain `audio` with optional `format` (`mp3`, `flac`, `opus`, `vorbis`, `aac`, `alac`, `wav`, `aiff`), `origin` (`youtube`, `soundcloud`, `catalog`), `sizeBytes`, `durationMs`, `bitrateKbps`, `sampleRateHz`. Unknown facts are omitted. Keep the source playable when optional details are absent. A link cannot acquire playback or save rights through this field.
* Only eligible Sources responses include a top-level `soulseekSearchId` (canonical UUID). Before **Search Soulseek**, explain that the artist and title go to peers. No peer request on typing, opening, restoring or retrying other providers. On this action only, `POST /catalog/recordings/{mbid}/soulseek` with JSON `{"searchId":"…"}` plus `indexRef` for a snapshot recording. No query parameters, private library labels, usernames, URLs or free text. Do not replay the POST automatically.
* The response is `{"recordingMbid":"…","searchId":"…","partial":false,"listings":[{"format":"flac","sizeBytes":23177123,"durationMs":183000,"sampleRateHz":44100,"bitDepth":16}]}`. Require both echoed IDs to match the request. At most 24 distinct listings. Formats: `flac`, `mp3`, `opus`, `ogg`, `wav`, `m4a`, `aac`, `alac`, `aiff`. Size is required (1–1099511627776 bytes). Optional positive integers: duration in ms up to 86400000, bitrate in kbps up to 20000, sample rate in Hz up to 768000, bit depth up to 64. These details are **reported by peers**, not verified. Listings have no play, save, open, download, reject or import action. They are never a `Source`.
* A completed empty result is different from a partial response or a provider outage. Keep other sources usable while the peer search runs or fails. Drop results on a different account, selection, visit or closed sheet. A stale selection (`409`) needs a fresh local read, not another automatic outbound search. An unavailable provider (`503`) does not mean no matches.

## Add a song from an upload

A listener who knows the song but has no copy can let SoundQ pick an upload or choose one. Both routes are under `/api/v1`, need a signed-in account and work without a published catalog.

`GET /catalog/recordings/{mbid}/uploads?q=&provider=&editionMbid=&indexRef=` searches YouTube and SoundCloud and compares each upload with the song.

* `q` defaults to the first credited artist and the title. It can also be one YouTube or SoundCloud link, which returns just that upload. Another link is `400 UNSUPPORTED_LINK`. The server never logs `q`.
* `fit` is `likely` when automatic matching accepts the upload, `possible` when it names the song or the artist and its length is plausible, and `other` for the rest. Poor matches stay in the list, last.
* `lengthDeltaMs` is the upload minus the song. `versionWord` is a word such as *live* or *sped up* that only the upload's title has. `differs` is true if the length is off by more than ten seconds or a tenth of the song, or if only one of the two names a version. `automatic` marks the upload the server would pick itself.
* Copy-protected uploads are left out, which covers most official SoundCloud ones. SoundCloud's search does not show this, so the server reads each `likely` or `possible` SoundCloud result once. A result whose read fails or takes over three seconds stays in the list but is never `automatic`. A pasted link to a protected upload is `400 PROTECTED_LINK`.
* `providers` says `ok` or `failed` for each. One failure does not hide the other. If both fail, the answer is still `200` with no uploads. A provider that takes the server for a bot has failed, even if part of its search came back.

`POST /catalog/recordings/{mbid}/add` takes `{"url":"…","editionMbid":"…","indexRef":"…"}`, all optional.

* Without `url` the server matches. No match is `409 NO_SOURCE_FOUND`; no provider answering is `503 SOURCES_UNAVAILABLE`. With `url` it uses that upload even if the length or title differs. The link rules are those of `POST /downloads`, and a protected upload is `400 PROTECTED_LINK`. A download that turns out to be protected fails at once, without retries.
* Success is `201` with a `jobId` for the usual download routes. Asking again returns the same job. If the account already has the song, the answer is `200` with its `trackId`, unless `url` names another upload.
* Another upload for a saved song is `201` like a new one, and it replaces the copy. The old one stays until the new one is saved, and for good if that fails. The new one has its own `trackId` and keeps the old one's date, like, edited names and places in the account's playlists. In a playlist that follows one on YouTube or SoundCloud the choice stays through later syncs. A copy that one of their saved mixes uses also stays in the Library, as a plain upload, because a mix is cut to that file's exact sound. Choosing the saved upload again takes back a choice that is still downloading.
* An add finishes even if the app closes before the answer. Ask again to get its `jobId`.
* The listener's newest choice wins. It ends their older downloads of that song, which then read as failed with the reason. An automatic add never replaces a choice; it returns the download already under way.
* One upload is one song in a Library. If the account saved it as another song, the answer is `409 UPLOAD_ALREADY_USED` with that song in `usedBy`, and nothing is queued. If two such adds race, the later download fails and names the song that has it.
* The title, artist, album, cover, disc and track number come from MusicBrainz, never from the client or the upload. `editionMbid` must hold the recording, in MusicBrainz or in the metadata index, or the answer is `400 EDITION_MISMATCH`. Without it the server takes the edition the album opens with. If `indexRef` names an album that MusicBrainz's answer does not list, the song keeps that album and its cover, and `missing` names the track number.
* When MusicBrainz is busy, `editionMbid` or `indexRef` identifies the song from the [metadata index](metadata-index.md), for both routes. An index without [tracklists](metadata-index.md#release-pages) has no editions or track numbers, so those stay empty and `missing` names them. With neither, the answer is `503 MUSIC_UNAVAILABLE`.

The facts are saved with the download job, so a retry or a restart keeps them. `GET /downloads` and `GET /downloads/{id}` return them as `recording`, so a client that has restarted can name the song, retry it or offer another upload. Downloads of a plain link have no `recording`. What the upload called itself stays in `metadata_provenance.raw_provider`.

### Whose choice it is

One upload is one stored track, shared by every account that saves it. A listener's pick is saved for that account only, in `track_metadata_overrides.recording`. Their Library shows the song's name, cover and number, and the song counts as theirs. The shared track keeps the upload's own title and stays unverified. Another account that saves the same upload sees the upload, and the pick gives nobody else a verified copy, a radio identity or a source.

Only the server's own match can verify a track, and only when the transferred audio is within three seconds of the recording. It names a new track. It never renames one that already exists.

`GET /library` adds `recording_mbid`, `release_group_mbid`, `release_mbid`, `disc_number` and `track_number` for a song added this way. `mb_recording_id` and `mb_verified` still describe the shared track. Resetting an edited title returns to the song's title, not the upload's. Words the listener had already typed for an upload stay when they add it as a song.

Removing a song does not forget which song the upload was. If the same account later adds that upload as a plain link, it still shows the song's name.

## Private services

Start with the [published catalog](catalog.md) or a [sealed metadata snapshot](metadata-index.md). The two optional integrations are off by default. They need neither a schema migration nor a rebuilt index. The server resolves the MBID, kind and snapshot generation again before using a selection. A publication supersedes the snapshot. A broken publication never authorizes fallback. Route a Sources read and its peer search to the same API process: the selection ID changes across restarts.

1. Test offline first. From `backend/`, run `go test -race -count=1 ./internal/slskd ./internal/prowlarr`. From the repository root, run `scripts/test-slskd-offline` with Docker and the pinned slskd image already cached. The script never pulls. It runs the real daemon with a loopback-only simulated server and peer, temporary storage, generated credentials and no audio. It checks both normal and late replies, filters locked files and a different take, and verifies that the search list is empty afterward.
2. On a private service host, use a dedicated slskd instance and a separate account authorized for the network. Do not mount your Library, NAS, download directory or host socket. Disable shares, automatic actions, port forwarding, disk logging and configuration changes. Restrict egress to the approved network path. Keep the operator UI and daemon API inaccessible from the player and from the internet. Do not put the daemon on the network without accepting the disclosure above.
3. Give the SoundQ backend a private HTTPS gateway, not the daemon address. Use a dedicated `ReadOnly` role and allow only the calls below. The role name alone is insufficient: the pinned [transfer controller](https://github.com/slskd/slskd/blob/e472ecd706050332c8615dc3b908c92afaed592c/src/slskd/Transfers/API/Controllers/TransfersController.cs#L223-L235) admits an authenticated transfer request under `AuthPolicy.Any`. Deny listings of all searches, transfers, browse, shares, login, configuration and other routes. Reject extra queries and method overrides. Do not log credentials, bodies or responses. Only the API host should reach the gateway.

   | Method | Exact gateway target | Purpose |
   | --- | --- | --- |
   | POST | `/api/v0/searches` | Start one bounded search |
   | GET | `/api/v0/searches/{uuid}?includeResponses=true` | Check that search |
   | PUT | `/api/v0/searches/{uuid}` | Stop that search |
   | DELETE | `/api/v0/searches/{uuid}` | Remove it from history |

4. Configure the **backend only**. The base Compose file does not forward these settings. Keep secrets out of Compose files, command lines, client builds and URLs. For either service, use one credential source: a mounted file or its inline alternative, not both. File paths must be absolute and clean. Use a regular file, not a symlink, within a private directory. Mount read-only, mode `0600` or `0640`, with one key and at most one trailing LF. The backend sends it in `X-API-Key` and follows no redirects.

   | Setting | Meaning |
   | --- | --- |
   | `SOUNDQ_SLSKD_ENABLED` | `true` to opt in. Unset or `false` disables it. |
   | `SOUNDQ_SLSKD_URL` | HTTPS base URL without `/api/v0/searches`. HTTP is accepted only on `127.0.0.1` or `[::1]` in the backend's network namespace. |
   | `SOUNDQ_SLSKD_API_KEY_FILE` | Mounted key for the dedicated gateway. Use a random 64-character hex key. |
   | `SOUNDQ_SLSKD_API_KEY` | Inline alternative. The adapter accepts 16–255 ASCII letters, digits, dots, underscores or hyphens. |
   | `SOUNDQ_SLSKD_ACCOUNT_IDS` | Comma-separated list of 1–32 distinct canonical SoundQ user UUIDs. No wildcard. |

5. Enable [release search](catalog-offers.md) independently. Prefer a separate gateway that accepts only the Audio search and approved numeric indexer IDs. Keep the Prowlarr admin key there. Give SoundQ a distinct key to that gateway. Do not expose grab, download or administration routes.
6. Restart the backend. Misconfiguration disables only the affected integration. Check the visible actions with an allowed and an excluded user. No Soulseek request should occur before the explicit action. Verify that files cannot be transferred, and that closing a busy search leaves existing copies usable. To roll back, turn off the affected flag, restart, revoke access and remove that gateway. If cleanup failed, inspect and clear only this instance's temporary search history. Peers may retain queries independently.

### Why the timeout looks large

The slskd 0.26.2 [request comment](https://github.com/slskd/slskd/blob/e472ecd706050332c8615dc3b908c92afaed592c/src/slskd/Search/API/DTO/SearchRequest.cs#L90-L115) says seconds. The [underlying timer](https://github.com/jpdillingham/Soulseek.NET/blob/94fba7d4056796af067e6d7b2a8628099723cd26/src/SearchInternal.cs#L56-L63) takes milliseconds and [resets on a response](https://github.com/jpdillingham/Soulseek.NET/blob/94fba7d4056796af067e6d7b2a8628099723cd26/src/SearchInternal.cs#L265-L266). SoundQ sends `5000`, requests at most 50 responses and 200 files and allows one in-flight search per backend. At six seconds it stops a busy search and marks the results partial. The read budget is eight seconds. Wait for both completion and [the final response write](https://github.com/slskd/slskd/blob/e472ecd706050332c8615dc3b908c92afaed592c/src/slskd/Search/SearchService.cs#L350-L362).

If the start reply is lost, the daemon may still save the search. A stop can return `404` before that write lands. SoundQ retries only the stop for its own search ID over three seconds, then requests removal. Each cleanup call has a separate half-second deadline. SoundQ never repeats the start request. Cleanup is best effort if the gateway is unreachable or the write arrives after this window.

Peer filenames, paths and usernames never become client fields. Only eligible recordings with clear credits and no separate version qualifier can initiate this search. The adapter compares artist and title, excludes conflicting version labels and, when both lengths are present, allows a two-second difference. Matching is conservative, not proof of content. Identical reported facts collapse to one row.

## Later work

Keep acquisition separate. A future import would need an explicit authorized source, isolated staging, validation of the actual media and version, a content hash, and a deliberate choice to attach the new copy. A filename or claimed bitrate cannot replace an existing file. Moving object storage to a NAS is another operation: verify the mount, independent backup, restored bytes and rollback path before changing storage. Neither step is part of source search.
