# Native Discover — Hotate R3

## Personal recommendations

In **Settings → Listening imports**, signed-in listeners can [import YouTube Music or Spotify](../../docs/youtube-music.md) for the whole account. The two selections share a revision. Replace or remove one without changing the other. The strongest score for a shared song counts once.

For Spotify, select the original ZIPs or the saved tracks and all music history JSON files together. The reader opens one stream at a time. Extended history takes precedence over standard history. Explicit skips, marked private sessions and plays under 30 seconds don't count. A selection can include up to 64 files, 192 MiB of input, 192 MiB expanded, 250,000 rows and 25,000 distinct songs. The ZIP limit is 16 MiB per archive. Use loose JSON or import on Mac for larger archives.

For YouTube Music, Android reads a library CSV, watch history in JSON or English HTML, or a Takeout ZIP on the device.
A ZIP can contain one library and one history. Android reads the library first so an ordinary
YouTube watch counts only for a saved video ID. It reads `watch-history.html` as text, never
renders it or follows links, and skips unrecognized activity. A malformed envelope, a header
over 1 MiB or an activity over 64 KiB stops the import. Only a confirmed selection goes to the
[personal discovery API](../../backend/docs/taste-api.md). The app does not keep the document grant
or a copy of the file. Leaving the review discards the draft. **Open Discover** on a saved
import opens the landing page without enabling online artist matching.

With an empty search, **For you** and **Release radar** show personal picks separately from
**New releases**. A catalog song can offer **+** to save a permitted copy. For a metadata-only
result, **Find sources** opens the exact [recording](../../docs/recording-sources.md) when the
server supplies a local reference. Online picks and older servers still use a text search.
Opening Sources does not grant playback or contact peers. The first
song in an empty private playlist can come from **Recommended songs**. If the catalog is absent
or returns no usable suggestions, the sheet can offer matches from the current account's Library.
**Add** uses the same private-playlist write and readback as Song radio. A confirmed first track
from the Library returns you to the playlist. Open **Similar songs** for catalog suggestions or
**Radio → Mix** for tempo-compatible Library tracks.

## Source search and acquisition

Authority: source-only GET /discovery/search (q, limit=12, providers=youtube,soundcloud), neutral POST /source-selections (sessionId,candidateId,action=selected), POST /queue/items (sourceDecisionId,position=last), GET decision/list and existing download/job/Library reads. Backend queue here is intake, never the Media3 listening queue. No assist/research/audio preview request.

Ownership options: a separate Discover importer duplicates pending/receipt/recovery and job authority; passing a raw URL into link intake loses the server-owned selection/decision contract. Chosen: Discover owns only draft, explicit query generation and mounted inspection capability. Existing ImportRepository consumes that captured capability, owns both HTTP mutation stages and retained account receipt, and reuses its accepted job/Library read paths. One SoundQApi, no player calls. Source receipt uncertainty blocks starting another intake until authoritative decision recovery; this intentionally conservative single-outstanding flow does not promise R3 multi-uncertain parallel intake or process persistence.

Draft editing retires old results and tickets, never dispatches. Close invalidates mounted choices and pending search. Claimed but unentered source submissions are refused on route retirement. Entered mutations retain account-owned evidence across route exit. Decision save is never automatically replayed; unknown save recovers only by paged authoritative matching session/candidate reads. Known-decision queue recovery uses GET first or an explicit idempotent same-decision queue retry, never another decision. A SQL downloadJobId attachment alone is not publication: recovery verifies the existing Redis-backed job endpoint before acknowledging acceptance; a missing/unavailable job keeps the decision and Retry saved import available. No job correlation from a recent-jobs guess.

Ordinary search limit12 applies independently to ytsearch, YouTube Music and SoundCloud. Native decoding accepts their full disjoint36-row fanout within the backend50-candidate session ceiling; duplicates, malformed scalars and excess rows still fail. Query text (including literal ellipsis, Unicode and ampersands) is data, not a URL path traversal. Component traversal, foreign origin, credentials and redirects remain fenced.

Exact previously acknowledged decisions may outlive purged selection-session links. Known-ID readback accepts an omitted/null session only with the exact ID/candidate/selected action and preserves the captured local session. Create and unknown-list correlation still require the original server session; a conflicting present link fails.

The root owns the mounted Discover view/intake incarnation. Navigation and opening Imports close those exact capabilities synchronously, before destination publication and replacement intake creation. Child onDispose remains terminal idempotent cleanup. Claimed unentered decision POSTs and new second-stage queue POSTs are refused after exit; already entered decision responses retain account-owned evidence for explicit continuation. No automatic mutation replay is introduced.

Host regressions exercise real TLS/parser/repository boundaries and exact extracted ProductApp root action bodies. DiscoveryRootAdmissionTest compiles native mounted root OnClick witnesses held before child disposal; compilation is not native execution. Enlarged Discover and link-import journeys now use their lazy parent scroll actions to compose the status item/header before locating the target. All original mutation/job/Library/listening assertions remain; predecessor enlarged failures remain historical and successor native execution is pending.

R3 source: primary design/mobile-2026-10-28/hotate/exports/explore-r3-0db98d8d4efab816, components/HOME_HISTORY.md, ACQUISITION_STATE.md, EXPLORE_ACQUISITION.md. Uses released native fields/rows/feedback/sheet/icons/48dp targets and existing sheet motion; source inspection is not preview playback. Native runtime acceptance is parent-owned and pending; instrumented compilation is separate.
