# Imported preferences and personal discovery

The [Mac and Android listening imports](../../docs/youtube-music.md) run locally and share a single profile per SoundQ account. The server accepts a reviewed song list for one service, never an archive or streaming history. All paths below are relative to `/api/v1/me/discovery`. They authenticate the current account and return `Cache-Control: private, no-store`. No account field or query parameter is accepted.

| Method and path | Purpose | Handler budget |
| --- | --- | --- |
| `GET /taste/imports` | Read combined and per-service counts and samples | 4 s |
| `POST /taste/imports` | Replace or remove one service | 7 s |
| `POST /taste/imports/match` | Enable or stop the optional artist lookup | 15 s |
| `GET /picks` | Read personal songs and releases | 15 s |
| `GET /starters` | Find a first song in the caller’s Library | 4 s |

## Import

Read `/taste/imports` first. For an account with no previous import it returns:

```json
{"revision":"none","songCount":0,"artistCount":0,"onlineArtistCount":0,"samples":[],"canMatch":false,"imports":{"youtube":{"songCount":0,"artistCount":0,"samples":[]},"spotify":{"songCount":0,"artistCount":0,"samples":[]}}}
```

To replace only the named service, send `Content-Type: application/json` to `POST /taste/imports`. For example:

```json
{"revision":"none","source":"spotify","songs":[{"artist":"Glass Piers","title":"Paper","weight":72}]}
```

Set `source` to `youtube` for YouTube Music or `spotify` for Spotify. Supply the current account revision even if you're adding a second service for the first time. After a change the revision is a canonical lowercase, nonzero UUID, even after removal. To remove one service, send `revision`, `source` and `remove: true` without `songs`. A write returns the same summary shape as GET.

`imports` always includes both services. Top-level counts describe their union, with at most 4,096 distinct songs. An overlapping artist and title use the stronger score once, never a sum. Removing that service restores the other score. The server derives this union for personal picks, playlist starters and radio. Each summary samples the strongest song for each of its top three artist credits, or fewer for a smaller selection. Never use samples to reconstruct the full import. Compare the write result against the submitted **service** and the unchanged other summary, not against the combined count.

The replacement body is at most 2 MiB. Supply 1 to 2,048 unique artist/title pairs per service. UTF-8 artist and title fields are nonempty, trimmed, at most 160 and 240 bytes respectively, and contain no control characters, replacement characters, `://` or a Spotify URI such as `spotify:track:…`. Placeholder artists are invalid. The integer `weight` is 1–100. Keys for comparison collapse whitespace, normalize to NFC and lowercase; they preserve accents and version punctuation. Unknown, duplicated, mis-cased and null fields are invalid, including inside song objects. Raw history, URLs, watch timestamps, play counts and provider IDs are not part of the contract.

The server sorts the selection before comparing it. An unchanged snapshot at its current revision keeps its revision and matches. Any changed import clears the online links. The transaction locks the caller’s account before comparing revisions, including the first write. Removal clears the named selection and shared links and keeps a revision marker so a delayed write cannot recreate the profile. The same transaction retires pending results and deletes old candidate data without resetting daily admission. Deleting an account cascades to its profile. No operation here writes events, ratings, explicit artist preferences, Library copies, queue items, jobs or playlist tracks.

### Compatibility

Upgrade the Go server before updating the apps. Startup preserves the original `taste_profiles.songs` as YouTube Music, including its revision and any existing matches, and adds nullable `spotify_songs`. The previous `GET /taste`, `POST /taste` and `POST /taste/match` routes retain their original YouTube-only shape while Spotify is absent. With Spotify present those routes return `409 SELECTION_CHANGED`: an old client cannot review both sources or consent to the combined samples. A new client that sees `404` on `/taste/imports` must ask for a server update, not retry a legacy write. Do not run a mix of old and new server writers once Spotify imports are enabled.

After a rollback the previous server keeps serving the YouTube Music selection and ignores the stored Spotify one. An account that has only Spotify with artist matching on reads as empty there, and that server cannot turn its matching off. Removing an import while rolled back does not delete the stored Spotify songs. They return when the server is upgraded again.

## Optional MusicBrainz matching

`canMatch` is true when the profile has songs, no linked artists, the server has the lookup service and no catalog is published. Show the **current top-level samples** before asking the listener to enable it. `POST /taste/imports/match` takes `revision` and a Boolean `enabled` (8 KiB maximum). On enable, it uses the server's samples for that revision, not client-supplied IDs or search terms. Disable with `enabled: false` even if a catalog has since been published. The response is the updated summary. A successful search can find zero artists.

Matching makes up to three paced, uncached recording searches for the displayed title and artist pairs. Only exact, unambiguous single-artist matches can establish a link. These IDs are recommendation hints, not verified track identities. When linked and no publication exists, `/picks` can fetch two pages of at most 80 recordings by artist ID: recent releases and a broader selection. Searches share the MusicBrainz request budget. The server checks the account revision and absence of a publication again after waiting for the provider slot. Disabling cannot recall an already sent request; it prevents later dispatches and publication of obsolete results.

Disabling advances the revision even if the first search has not saved a link yet. A client holding the earlier revision must read the new summary before it can enable matching again.

The daily store uses a separate `taste-musicbrainz-v1` source per account. A durable claim precedes network access. Failed attempts, cache loss, replacement, unlinking and concurrent clients do not grant another fetch within 24 hours. Explicit artist matching is a separate reviewed action, not a daily fetch. A published catalog always takes precedence. A failed catalog read is not permission to contact a provider.

## One listening profile

The listener’s current Library is the primary source for local ranking. SoundQ reads the latest 512 saves by membership time, 512 play events and 256 favorites in separate windows. An unplayed save counts less than a play. A play or favorite can bring in a song outside the save window. Only currently accessible Library tracks with usable credits, duration and storage information contribute local evidence. Skips alone do not seed a song, even if saved. Repeated skips dampen positive listening evidence without erasing a reviewed preference.

Reviewed YouTube Music and Spotify imports supplement this profile for For you, Release radar and [contextual radio](radio-api.md). Bounded artist lookups start with a Library artist and alternate with import-only artists while both are available. For a shared credit, the strongest Library title represents the artist even if an imported title has a higher weight. Only reviewed imports supply samples for optional online matching. The combined profile is never sent to a matcher or written back to the imports. Removing one service leaves the other, saves and genuine listening intact.

## Reading picks

`GET /picks` returns `revision`, `source`, `status`, `songs` and `releases`. Both arrays are present even when empty. Before the first import, local listening can produce a page with a response-only UUID for older clients. Always read the write revision from `/taste/imports`, never from a picks page.

| `source` | `status` | Client behavior |
| --- | --- | --- |
| `none` | `no_profile` | Offer import without replacing public releases. |
| `none` | `no_catalog` | Keep Library radio available. Check `/taste/imports` before offering matching. |
| `index` | `ready` | Show each song as in music search, with its cover, Add and Choose source. Send its entry in `indexRefs` along, so the server can identify the song while MusicBrainz is busy. `indexAsOf` needs no label. |
| `catalog` or `musicbrainz` | `ready` | Show only nonempty shelves. |
| `catalog` or `musicbrainz` | `empty` | No suitable songs. Do not substitute popularity results. |
| `musicbrainz` | `pending` | Another request is preparing results. Read again later. |
| `musicbrainz` | `cooldown` | No current snapshot. A later visit can refresh after the daily window. |

Each shelf has at most 20 distinct [catalog entries](../../docs/catalog.md). The two shelves do not overlap. Release radar needs a complete first-release day from today or the previous 89 calendar days in the server's location. It orders days newest first before applying the cap. Older, partial or unknown dates can appear under For you. Future dates are excluded. Imported artist/title pairs, known Library recordings, negative recording feedback and blocked artists are filtered. The account's current feedback and membership apply even to a cached online snapshot. These picks do not assert that a listener has never heard a recording.

For you takes the best remaining song from each artist before repeating an artist. Library-backed matches lead import-only matches within each artist pass and within each Release radar day. An artist's strongest song sets its weight, plus a quarter of its other weights capped at 35 extra points.

With a published catalog, SoundQ looks up one representative song per credit for up to 32 artists. If an edition is ambiguous but the artist is clear, the server can use that artist alone. It skips conflicting artists. The server expands eligible seeds through the existing catalog relationships and ranks a shortlist of at most 512 recordings. Only a published catalog can supply authorized copy actions.

Without a publication or online artist links, an attached [metadata index](../../docs/metadata-index.md) can supply local picks. SoundQ checks up to 128 names in preference order, stopping at 32 unique canonical matches. It requires a single matching artist credit and skips ambiguous names, including collisions after accent folding. It checks up to 32 recordings and 10 recent recordings per match. The server rechecks revision, publication, membership and feedback after the lookup. It makes no provider request, stores no links and consumes no daily attempt.

Only `index` responses carry `indexAsOf`, the snapshot's original UTC timestamp (RFC 3339, possibly fractional seconds). A snapshot at least seven days old cannot supply Release radar. A future snapshot or failed read returns 503. No eligible results without a publication or online links returns `none` / `no_catalog`. Both snapshot and online entries are metadata only. Never infer a grant from the recording identifier.

An index page can include `indexRefs`, a map keyed by every recording MBID visible in `songs` and `releases` and no others. The values are opaque [snapshot references](../../docs/recording-sources.md#discover-and-sources). The separate map preserves the strict entry shape on older clients. Pass the matching value as `indexRef` only when the listener opens Sources. Reject an incomplete or malformed map. Without the map, retain the older explicit text search. Do not send either the profile or this map to a provider.

The same preference index can suggest a first track for an empty private playlist and fill gaps after stronger playlist or song matches. The independent [weekly discovery](weekly-api.md) and play-history release policies retain their own inputs and permissions. Their resets do not erase this import.

## Starting a private playlist from the Library

Android and Flutter clients that support `context-radio-v3` request the same [playlist recommendations](radio-api.md#context-requests) for empty and populated private playlists. The server uses the listening profile when there are no playlist tracks to match.

Older clients can still request `GET /starters` without a body or query parameters. This route deliberately uses `ActiveIndex`: reviewed imports, plays and favorites, without passive saves. A save alone cannot nominate a legacy starter. This read does not require a catalog, online matching, a playlist ID or previous plays. It returns up to ten owned songs, for example:

```json
{"tracks":[{"id":12,"title":"Saved Harbor","artist":"Ária"}]}
```

No profile or no match returns `{"tracks":[]}`. SoundQ considers up to 256 eligible tracks from the caller's 1,024 highest track IDs. It respects display overrides, blocked artists and negative recording feedback. It ranks by listening preference before checking storage for up to 32 candidates. It rechecks membership, source and profile revisions before returning results. The handler shares Library radio’s four execution slots. Only an explicit **Add** submits a track ID to the existing private-playlist writer.

## Errors and retry

`400 INVALID_REQUEST` rejects invalid input; `401` requires sign-in. `409 SELECTION_CHANGED` means the revision or selection is no longer current. Re-read `/taste/imports` and let the listener review again. `503 CATALOG_UNAVAILABLE` covers unavailable storage, provider or write capacity. Four concurrent import and matching writes share a limit; body intake has a three-second deadline. On an uncertain write, read the summary rather than automatically replaying the request. A server without these endpoints may return 404; do not fall back to sending the file elsewhere.
