# Open Music Player Context Map

This map is for agents and maintainers. Keep it compact and update it when a
domain concept moves or a new production harness becomes canonical.

## Components

| Component | Path | Runtime role | Primary checks |
| --- | --- | --- | --- |
| Backend API | `backend/` | Go REST API, auth, library, queue, downloads, storage, analysis persistence | `scripts/test backend`, `scripts/lint backend`, `scripts/build backend` |
| Audio analyzer | `backend/cmd/audio-analyzer/`, `backend/Dockerfile` target `analyzer-runtime` | Beat/downbeat, BPM, key/Camelot, waveform, and spectral analysis | `scripts/lint analyzer`, `scripts/test analyzer`, `scripts/build analyzer` |
| Stem separation | `backend/cmd/stems-worker/`, `backend/internal/stems/` (incl. `worker.go`, the `stems:queue` consumer), `backend/Dockerfile` targets `stems-test`/`stems-runtime`, `docker-compose.local-low-memory.yml` service `stems` (profile `stems`), `docs/adr/0007-stems5-hybrid-v1-channel-set.md`, `docs/stems5-spec.md` | Opt-in coherent `htdemucs_ft` four-stem separation through pinned `audio-separator==0.47.0`, plus deterministic LR4-180 Hz kick/perc crossover (`stems5-hybrid-v1`). The image bakes and hashes the provider wheel, local config, four weights, and UVR registry; runtime fails closed rather than downloading. `htdemucs_ft` is still a Demucs-family model, not a modern specialist route. Own Redis queue class, own `track_stems` table, never writes `track_analysis`. Off unless `STEMS_ENABLED=true` + the `stems` profile + Redis. | `scripts/lint stems`, `scripts/test stems`, `go -C backend test ./cmd/stems-worker/... ./internal/stems/...`, `scripts/local-low-memory.sh start-stems` |
| Audio MIR evals | `evals/audio_mir/`, `docs/AUDIO_MIR_EVALS.md`, `docs/evidence/audio-mir/`, `scripts/eval` | Local-only versioned benchmarks for tempo, beats/downbeats, and key; external catalog labels remain a separate reference class | `scripts/lint audio-mir`, `scripts/test audio-mir`, `scripts/eval audio-mir --help` |
| AcousticBrainz import | `backend/cmd/acousticbrainz-import/`, `scripts/acousticbrainz-import.sh`, `backend/internal/db/acousticbrainz_repository.go`, `backend/internal/discovery/acousticbrainz_hints.go`, `mb_acousticbrainz` table, `docs/ACOUSTICBRAINZ_IMPORT.md` (incl. "Running against a target", disk/time budget, verification queries, rollback) | One-time CC0 dump loader keyed by recording MBID; read-time backfill fills only bpm/camelot fields the analyzer and user overrides left empty, provenance-tagged, never ground truth; discovery candidates carry hint-only `ab_*` metadata on cache hit. The published dump layout does NOT match the loader's input: it must be projected to `mbid,bpm` / `mbid,key,scale` first. `scripts/acousticbrainz-import.sh` wraps fetch/project/shard/load/verify and enforces the pinned dump sha256s. The only table the *import* writes is `mb_acousticbrainz` (rollback `TRUNCATE mb_acousticbrainz;`), but the loader's startup `database.Migrate()` additionally normalizes existing `research_*` rows, which neither that rollback nor the before/after census covers. Budget from measured numbers: 7,564,449 projected rows, ~309 upserts/s, ~7 h for a full 16-shard load | `go -C backend test ./cmd/acousticbrainz-import/... ./internal/db -run AcousticBrainz`, `go -C backend test ./internal/discovery -run AcousticBrainz` |
| AI assist evals | `backend/internal/aiassist/eval/`, `backend/cmd/aiassist-eval/`, `docs/AI_EVALS.md`, `scripts/eval` | Versioned, deterministic intent-evaluation corpus; replay and opt-in OpenAI-compatible live artifacts | `go test ./internal/aiassist/eval ./cmd/aiassist-eval`, `scripts/eval ai-assist --mode replay` |
| Agent search evals | `agents/candidate_assembly/`, `backend/cmd/sourcequality-rank/`, `docs/AI_EVALS.md`, `scripts/eval` | Bounded, evals-first candidate-assembly orchestrator prototype (issue #265); network-free replay gate + opt-in live model arms | `scripts/eval agent-search --mode replay`, `cd agents/candidate_assembly && uv run pytest`, `go -C backend test ./cmd/sourcequality-rank/...` |
| Bounded async research rollout | `backend/cmd/server/`, `backend/internal/config/`, `backend/internal/research/`, `backend/internal/api/research.go`, `docs/adr/0003-bounded-async-research-rollout.md` | Default-off durable baseline plus persisted deterministic/direct/dark variant assignment and bounded child-worker projection | `GOFLAGS=-buildvcs=false go -C backend test ./internal/config ./internal/research ./internal/api ./cmd/server` |
| Harmonic DJ lineup block | `backend/internal/api/dj_lineup_harmonic.go`, `backend/internal/api/dj_lineup_handlers.go`, `backend/internal/db/nearby_tracks_repository.go`, `docs/adr/0008-harmonic-lineup-candidate-composition.md` | Default-off `ENABLE_HARMONIC_LINEUP` block that leads the DJ lineup with tracks mixing cleanly out of the client-supplied queue-tail anchor; reuses the shipped nearby+affinity read, adds no SQL, and is byte-identical to the themed lineup while off | `go -C backend test ./internal/api -run Lineup` |
| Android Compose product | `android/`, `scripts/android-product`, `android/README.md`, ADR 0014 | Active platform-native Android application and independent design system. One service/controller playback authority; Go API/schema authority. Distinct from retired `native/android/` and supported Flutter. | `scripts/test android-product`, `scripts/lint android-product`, `scripts/build android-product`; `python3 scripts/android-product check` combines them. Native Clients CI uploads test and lint reports. Android Package builds debug/test APKs when native code or the build changes, and `nightly-apk.yml` runs everything on main. None of them install. |
| Flutter client | `client/` | Supported web/desktop/shared playback, queue and settings. Android is deprecated recovery source, not the default product. | `scripts/test client`, `scripts/lint client`, `scripts/build client-web`, `scripts/build client-macos`; explicit Android recovery `scripts/build client-flutter-android-legacy` |
| Discover on web and desktop | `client/lib/features/discovery/` (`discover_visit.dart` search, `artist_screen.dart`, `release_screen.dart`, `choose_source.dart`, `discover_adds.dart`), `client/lib/core/api/discover_api.dart`, strings in `discover_copy.dart` | Music by its metadata. Go owns lookup order, matching, `differs` and every saved fact; the client sends IDs and a chosen link, never a title. Only Go's plain 404 for a missing route opens the older Discover in `search_screen.dart`. | `flutter test test/discover_music_test.dart test/choose_source_test.dart` from `client/`; `scripts/test client` |
| Native playback and desktop | `client/native/`, `client/lib/core/engine/native_playback_backend.dart`, `client/lib/features/desktop/`, `client/macos/`, `docs/DESKTOP_DELIVERY.md` | Canonical four-occurrence mixer with bounded decoding/preparation and bundled macOS host, spacious desktop navigation and transport. Local ad-hoc build, not notarized distribution. | `scripts/test client`; `scripts/test-native-mixer --scratch "$TMPDIR" --sanitize`; `scripts/build client-macos` |
| Connected devices and Jams | `backend/internal/connect/`, `backend/internal/jam/`, `client/lib/core/connect/`, `client/lib/core/jam/` | Private expiring account-device reports and bounded guest capabilities with host-approved canonical queue admission. Public guest ingress remains undeployed. | `scripts/test backend`; `scripts/test client`; `docs/DESKTOP_DELIVERY.md` |
| Retained native client experiment (CI: `native-preview.yml`) | `native/core/`, `native/macos/`, `native/android/`, `backend/cmd/native-fixture/`, `docs/adr/0013-native-client-application-core.md` | Embedded Rust application state/API/cache, native AppKit/AVPlayer and Kotlin/MediaPlayer preview. Separate development namespace; not full parity or a production migration. Go retains server/schema authority. | `scripts/test native`, `scripts/build native-macos`, `scripts/build native-android`; explicit fixture platform journeys, no automatic device installation |
| Browser extension | `extension/` | Share/import surface for YouTube/SoundCloud style sources | `scripts/test extension`, `scripts/lint extension`, `scripts/build extension` |
| Private VM preparation | `docs/PRIVATE_VM_MIGRATION.md`, `extension/config/endpoints.cjs`, `client/lib/core/api/api_endpoint.dart`, `scripts/private-vm-preflight`, `scripts/private-vm-build` | Immutable explicit endpoint inputs, scoped credentials, offline Anko acknowledgment gates bound to artifact-only builds; cutover/distribution HELD, no deployment or selected production endpoint | `scripts/test private-vm`, `scripts/test extension`, Flutter endpoint/storage tests |
| Local stack | `docker-compose*.yml`, `scripts/local-low-memory.sh` | Postgres, Redis, MinIO, backend/analyzer dogfood services, worker-free backend test dependencies | `scripts/dev`, `scripts/dev test-infra`, `scripts/smoke`, `scripts/smoke e2e` |
| Protected dogfood database | `backend/internal/db/environment.go`, `backend/internal/db/testguard.go`, `scripts/local-low-memory.sh`, `scripts/dogfood-backup.sh`, `scripts/tests/`, `deploy/README.md` | Single-row `omp_environment` marker plus the refusals it drives: truncating integration-test helpers stop on a protected DSN port or marker, `clean` refuses `down -v` on a protected compose project, and `dogfood-backup.sh` handles `pg_dump -Fc` retention and guarded restore. Escape hatches are `OMP_ALLOW_PROTECTED_DB_TESTS`, `OMP_ALLOW_PROTECTED_STACK_TEARDOWN`, `OMP_ALLOW_PROTECTED_DB_RESTORE` | `go -C backend test ./internal/db -run Protected`, `scripts/lint delivery` |
| Android dogfood | `scripts/dogfood-android`, `docs/ANDROID_PR_ARTIFACTS.md` | Signed release and compatible in-place update evidence | `scripts/dogfood-android build`, `scripts/dogfood-android install` |
| Android live check | `scripts/android-live`, `docs/ANDROID_LIVE.md` | The real app on an emulator the tool creates, against a throwaway low-memory backend over private Tailscale HTTPS; scripted taps, video and frame sheets | `scripts/android-live up`, `scripts/android-live app`, `python3 scripts/test-android-live.py` |
| Delivery harness | `AGENTS.md`, `docs/context-map.md`, `docs/agentic-delivery.md`, `docs/adr/0002-agentic-delivery-harness.md`, `.github/`, `scripts/agentic-harness`, `scripts/agentic-cycle`, `scripts/release-audit` | Agent handoff map, CI wiring, PR evidence, adversarial doctrine-vs-harness review, exact-head gates, release audits, scaffold drift checks | `scripts/agentic-harness`, `scripts/agentic-cycle`, `scripts/release-audit`, `scripts/lint delivery` |
| Architecture decisions | `docs/adr/` | Durable decisions and consequences for hard-to-reverse seams | `scripts/agentic-harness` |

## Domain Concepts

### Playback Session And Queue Timeline

- Source files: `client/lib/core/audio/`, `client/lib/core/engine/`.
- Key contracts: `PlaybackState`, `QueueTimelineController`,
  `PlaybackSnapshot`, `MixSession`, `CueTimeline`, `TimelineModel`,
  `BeatSnapMode`.
- Architecture decision:
  `docs/adr/0001-playback-timeline-source-of-truth.md`, and
  `docs/adr/0012-import-queue-is-not-the-playback-queue.md` for why
  `QueueProvider` is the import queue rather than a second controller.
- Queue-shaped UI reads of `PlaybackSnapshot` go through one adapter:
  `client/lib/core/audio/playback_queue_projection.dart`. It exposes
  `currentTrackFor(snapshot)` as a function, not a getter, so the harness
  can tell an adapter from an authority.
- UI surfaces: `client/lib/screens/queue_screen.dart`,
  `client/lib/widgets/stacked_waveform_timeline.dart`,
  `client/lib/widgets/timeline_clip_widget.dart`.
- Guardrail: one playback source of truth. Do not add parallel UI-owned current
  track, scrub position, or queue state when a snapshot/controller seam exists.
- Guardrail: transition snap mode belongs to `MixSession`; timeline controls
  may preview it locally, but 1/4/16-beat defaults must flow through the
  controller before playback timing changes.
- Guardrail: default crossfade lives on `MixSession` beside
  `transitionSnapMode`; settings reach the engine only through
  `PlaybackState.applyAudioDefaults`. Never add a second fade channel.
- Guardrail: raw source-marker snapping is only the first pass. Locked layouts
  use `beatAlignmentCorrectionMs` against the rate-adjusted `TimelineModel`;
  explicit freeform placements bypass that refinement.

### Analysis Correction Click Audition

- Engine integration and projection:
  `client/lib/core/engine/click_auditioner.dart`,
  `client/lib/core/engine/click_audition_projection.dart`, and
  `client/lib/core/engine/procedural_click_audio_source.dart`.
- Editor and device-local route settings:
  `client/lib/widgets/analysis_correction_sheet.dart`,
  `client/lib/screens/queue_screen.dart`,
  `client/lib/core/audio/audition_output_route_monitor.dart`,
  `client/lib/core/models/settings_model.dart`, and
  `client/lib/core/providers/settings_provider.dart`.
- Focused tests: `client/test/click_auditioner_test.dart`,
  `client/test/click_audition_projection_test.dart`,
  `client/test/procedural_click_audio_source_test.dart`,
  `client/test/audition_output_route_monitor_test.dart`,
  `client/test/analysis_correction_sheet_test.dart`,
  `client/test/queue_screen_test.dart`, and
  `client/test/settings_model_test.dart`.
- Guardrail: audition is an engine-owned auxiliary consumer of the canonical
  timeline and exact `queueItemId`, not another transport or audio-focus owner.
  Route-specific signed offsets and volume stay local and must never mutate or
  enter track-analysis payloads.
- Guardrail: Android output categories are inferred from connected outputs;
  active-route confirmation and physical speaker, wired, and Bluetooth
  behavior require device dogfood.

### Command Layer

- Vocabulary and dispatch:
  `client/lib/core/commands/`, mounted from `client/lib/app/app.dart` above the
  routed navigator with Flutter `Shortcuts` and `Actions`.
- Runtime bus: commands sit above `PlaybackState`; `MixAudioHandler` remains an
  OS-media client of `PlaybackState`, not a second command bus.
- UI surfaces: registry-enumerated library overflow/right-click actions,
  playback-queue row right-click actions, and the shortcut-help dialog.
- Tests: `client/test/command_registry_test.dart`,
  `client/test/library_track_row_layout_test.dart`, and the stable occurrence
  coverage in `client/test/queue_timeline_controller_test.dart`.
- Guardrail: command availability is derived from existing playback snapshots
  and authorities. Never persist a second enabled/disabled state.
- Guardrail: queue mutations cross the command boundary by `queueItemId` only,
  never by a captured list index.
- Guardrail: menus, sheets, tooltips, and shortcut help enumerate
  `CommandRegistry`; do not create a second per-surface action list for registry
  commands.
- Guardrail: `client/lib/core/commands/` receives app dependencies through
  `CommandContext`; it must not import Riverpod or read providers directly.

### Library, Downloads, And Queue API

- Backend handlers: `backend/internal/api/`, `backend/internal/queue/`,
  `backend/internal/download/`.
- Persistence: `backend/internal/db/`, `backend/internal/processor/`.
- Client state: `client/lib/providers/queue_provider.dart`,
  `client/lib/core/api/api_client.dart`.
- Guardrail: authenticated client calls should use the unified API client path
  unless a feature explicitly crosses into offline/local storage.

### Liked State And Collections

- Persistence authority: backend `track_favorites`; library projections expose
  the per-user value as `is_liked`.
- Client authority: `client/lib/core/services/liked_tracks_state.dart`.
  Library and Liked Songs fetches plus playback payload metadata seed
  `LikedTracksState`; hearts on player and collection rows read and toggle it.
- Playlist membership authority:
  `client/lib/core/services/playlist_service.dart` via
  `PlaylistService.addTracks(int, List<int>)`.
- Architecture decision:
  `docs/adr/0004-liked-state-and-surface-honesty.md`.
- Guardrail: never copy interactive liked state into widget fields,
  `PlaybackState`, queue/timeline controllers, or `MixSession`.
- Guardrail: Liked Songs is a filtered Library view backed by favorites, never
  a materialized playlist. Unliked rows stay in the current fetched view until
  refresh so a toggle does not remove content mid-scroll.
- Guardrail: visible controls must act, be honestly disabled with a reason, or
  be absent; enabled no-op handlers are not acceptable shipped behavior.

### Source-Quality Discovery Judge

- Configuration and server wiring: `backend/internal/config/config.go`,
  `backend/cmd/server/main.go`, `docker-compose*.yml`, `.env.example`.
- Discovery seam and contract tests: `backend/internal/discovery/source_quality*`.
- Guardrail: the optional Ollama judge is disabled by default. Any disabled or
  adapter-error path must retain deterministic source-quality ranking.
- Runtime URL: native backend defaults to `http://localhost:11434`; Compose
  defaults to `http://host.docker.internal:11434` and maps that name to the
  Linux host gateway. Set `SOURCE_QUALITY_LLM_BASE_URL` explicitly for a
  tailnet or other remote provider; never commit a remote endpoint or secret.

### Search Title Cleanup

- Title splitting shared with imports: `backend/internal/matcher/titlesides.go`.
- Search cleanup, optional model and ordering:
  `backend/internal/discovery/title_cleanup.go`, `title_judge.go`,
  `query_rank.go`.
- Romaji searches on SoundCloud: `japanese_title.go` reads the Japanese title
  from YouTube results and searches SoundCloud for it too. It must not return
  more than `limit` results, because the Android client rejects a larger page.
- Guardrail: the provider's title stays in `metadata.originalTitle`. A title
  that nothing can settle is shown as uploaded.
- Guardrail: the model is off by default and only sees titles the uploader name
  and the rest of the page cannot settle. Failures and timeouts never fail a
  search. Do not put several titles in one model request; accuracy drops.

### Private Agent Research Gateway

- Handler and bounded capability state: `backend/internal/discovery/agent_tools.go`.
- Provider/catalog reuse: `backend/internal/discovery/discovery.go` via
  `SearchSources` (raw fanout, no ranking) and `SearchCatalog`.
- Server/config wiring: `backend/cmd/server/main.go`,
  `backend/internal/config/config.go`, `.env.example`, and Compose files.
- Guardrail: `/internal/agent-tools/v1` is registered only when
  `OMP_AGENT_SERVICE_TOKEN` is nonempty. The service token and
  `FIRECRAWL_API_KEY` are never logged or returned. Tool callers receive
  short-lived opaque capability, candidate, and evidence references only;
  original provider URLs remain server-side.
- Guardrail: `extract-web` resolves only capability-issued evidence references,
  requires HTTPS and an exact YouTube/YouTube Music/youtu.be/SoundCloud host,
  then calls Firecrawl with bounded, sanitized markdown. Missing Firecrawl
  configuration returns `FIRECRAWL_DISABLED` without affecting discovery.

### AI Assist Eval Harness

- Client boundary: `backend/internal/aiassist/aiassist.go`; keep the eval
  harness separate so it scores the production client without changing its
  request/response contract.
- Corpus and deterministic graders: `backend/internal/aiassist/eval/`.
- Runner and artifact contract: `backend/cmd/aiassist-eval/`,
  `scripts/eval ai-assist`, and `docs/AI_EVALS.md`.
- Guardrail: replay mode is network-free and fixture-backed. Live mode is
  explicit, requires endpoint/key/model configuration, uses `aiassist.NewClient`,
  and writes redacted JSONL with schema/run/prompt metadata and per-case grades.
- Guardrail: model-originated URLs and unsafe provider hints are eval failures;
  a configured API key must never be recorded in artifacts.

### Agent Search Candidate Assembly (Prototype)

- Package: `agents/candidate_assembly/` (self-contained uv package; the repo's
  only Python outside the analyzer). Additive Go: `backend/cmd/sourcequality-rank/`.
- Contract and arms: `schemas.py` is the single source of truth; three arms
  (`deterministic`, `direct_judge`, `deep_agent`) implement one
  `CandidateAssembler` interface in `orchestrator.py`.
- Tools and budgets: read-only `search_sources` / `search_catalog` /
  `inspect_source_metadata` with deterministic retrieval in `fixture_tools.py`;
  budgets enforced in the tool layer (`budgets.py`).
- Verifier and graders: `validate.py` guards every arm's output; the eval runner
  and six graders live under `evalrunner/`.
- Runner and artifact contract: `scripts/eval agent-search` and `docs/AI_EVALS.md`.
  Run JSONL `v3` carries runner-owned, redacted latency telemetry plus a
  validated deterministic baseline and ordered `progress.v2` baseline/lifecycle/
  tool/validated-result metadata. Deterministic replay recordings remain
  assembly-schema `v1` and contain no wall-clock data.
- Guardrail: replay mode is network-free and is the CI gate. The deterministic
  arm ranks with the real `discovery.EvaluateSourceQuality` via the
  `sourcequality-rank` CLI (not a Python re-implementation) and is diffed against
  its recording; scorer drift is a failure.
- Guardrail: the agent is a candidate-assembly orchestrator only. Tools are
  read-only; it never creates source decisions, enqueues downloads, writes track
  rows, or calls arbitrary URLs. This prototype does not modify the shipped
  deterministic + optional-Ollama discovery path.
- Guardrail: model-originated URLs, hallucinated candidate ids, ungrounded
  action claims, and unsafe provider hints are eval failures; a configured API
  key must never be recorded in artifacts.

### Bounded Async Research Rollout

- Server composition and startup validation: `backend/cmd/server/main.go`,
  `backend/internal/config/config.go`.
- Durable variants, worker request selection, and API/review projection:
  `backend/internal/research/rollout.go`, `command_runner.go`,
  `postgres_repository.go`, `backend/internal/api/research.go`.
- Decision record: `docs/adr/0003-bounded-async-research-rollout.md`.
- Guardrail: baseline revision 1 is deterministic and immediately available.
  The deep agent is default-off, async-only, and selected by a persisted BPS
  assignment. A worker must run only that assignment's single stage.
- Guardrail: while deep revisions are not surfaced, API snapshots/events and
  review/source selection resolve the baseline; durable safe telemetry remains
  available for internal evaluation. Web/gateway credential forwarding is
  eval-only, not a production worker path.

### Audio Analysis And DJ Waveforms

- Analyzer service: `backend/cmd/audio-analyzer/`,
  `backend/internal/analyzer/`.
- Stem separation, canonical edit events, pre-render/native playback ladder,
  and platform/license boundaries: `docs/stem-architecture.md`; decision record:
  `docs/adr/0006-stem-edit-events-and-playback-ladder.md`.
- Beat/downbeat and key engine: `backend/cmd/audio-analyzer/audio_mir.py`;
  Beat This supplies tracked markers and librosa CQT supplies tonal chroma.
- Stored summaries: `backend/internal/db/audio_analysis_repository.go`,
  `backend/internal/api/analysis.go`.
- Client models/rendering: `client/lib/models/track_analysis.dart`,
  `client/lib/models/waveform.dart`,
  `client/lib/widgets/timeline_waveform_painter.dart`.
- Guardrail: waveform UI degrades honestly and never fabricates peaks, spectral
  channels, or beat markers. Missing detail renders as a flat accent lane with
  a pending marker; analyzed detail reads versioned named channels first and
  uses legacy `spectral_bands` only during the compatibility release.
- Guardrail: timeline columns use the zoom-appropriate artifact tier's signed
  minimum and maximum bins directly. Decimation may min/max reduce source bins,
  but rendering must not interpolate or smooth between columns.
- Guardrail: generated BPM/key metadata must come from the MIR helper. Do not
  reintroduce transient-bucket tempo or zero-crossing pitch-class proxies as a
  silent fallback; analyzer failures must remain visible and retryable.

### Song Analysis Metadata

- Backend list projections: `backend/internal/db/track_repository.go`,
  `backend/internal/db/playlist_repository.go`,
  `backend/internal/db/play_event_repository.go`.
- Client normalization: `trackAnalysisFromTrackJson` in
  `client/lib/models/track_analysis.dart`; this is the casing and manual
  override boundary for track-list payloads.
- Shared presentation: `client/lib/shared/widgets/song_metadata_chips.dart`;
  key notation is persisted through `SettingsModel` and `settingsProvider`.
- Surface coverage: home, search, library/local browse, playlists, history,
  queue list, and timeline lane headers.
- Tests: `client/test/song_metadata_chips_test.dart`,
  `client/test/song_metadata_surface_wiring_test.dart`,
  `client/test/queue_provider_timeline_editing_test.dart`,
  `client/test/offline_database_analysis_test.dart`,
  `backend/internal/db/analysis_compact_test.go`, and
  `backend/internal/db/track_analysis_projection_integration_test.go`.
- Guardrail: list surfaces must preserve analysis when converting a track into
  a playback/queue payload. Do not format BPM or musical/Camelot keys in each
  surface; use the shared formatter and chip component.
- Guardrail: collection responses carry compact tempo/key/downbeat summaries,
  never multi-resolution waveform arrays. `analysis_compact.go` is the typed
  projection boundary: it deep-merges overrides, rejects malformed nested
  values, and caps beat/downbeat arrays before a collection payload is emitted.
  Timeline detail hydrates through the per-track analysis endpoint.
- Guardrail: detailed waveform caches apply each compact snapshot once, deep
  merge current musical facts, reject stale GET completions by generation, cap
  hydration at three requests, and own their cooldown retry timers. Playback
  position rebuilds reuse enriched timeline tracks instead of rehashing the
  queue.
- Offline storage: schema v5 persists compact analysis fields on local track
  rows and migrates existing completed downloads into local Library membership.
  New downloads enforce membership immediately; remote Library pages publish
  first and batch-backfill matching rows asynchronously so BPM/key chips remain
  available after the device goes offline.

### Schema And Storage

- Schema authority: `backend/internal/db/db.go`.
- Reference SQL notes: `backend/internal/db/migrations/`.
- Object storage: `backend/internal/storage/`, MinIO in Compose.
- Guardrail: do not introduce another schema/migration authority.
- Guardrail: the `omp_*` SQL functions in `backend/internal/db/db.go` are a
  frozen interface. `track_analysis.effective_bpm` and
  `track_analysis.effective_camelot` are `GENERATED ALWAYS ... STORED` over them,
  and `CREATE OR REPLACE` does not recompute already-stored values, so an
  in-place semantic edit strands every deployed row on the old projection. A
  semantic change needs a new versioned function plus either a generated-column
  drop/re-add or a base-column rewrite of every row.
- Backpressure: `checkGeneratedProjectionDrift` in `backend/internal/db/db.go`
  runs on every `Migrate()` and logs loudly when stored projections disagree with
  a fresh evaluation. Tests:
  `TestGeneratedProjectionProbeCoversEveryGeneratedColumn`,
  `TestGeneratedProjectionDriftProbeDetectsInPlaceFunctionEdit`,
  `TestStoredProjectionStaysStaleUntilBaseColumnRewrite`.

### Dogfood And Deployment

- Low-memory local stack: `scripts/local-low-memory.sh`,
  `docs/LOW_MEMORY_LOCAL_DEV.md`.
- Tailnet staging: `scripts/tailnet-staging.sh`, `docs/TAILNET_STAGING.md`.
- Android dogfood: Flutter APK build with `OMP_API_BASE_URL`,
  `OMP_SOURCE_REF`, and `OMP_BUILD_ID`, then install through ADB using
  `scripts/dogfood-android`.
- Guardrail: phone builds must use a phone-reachable backend URL, not
  `localhost`, unless the target is an emulator.

### Agentic Delivery And Release Gates

- Local policy: `docs/agentic-delivery.md`.
- PR evidence template: `.github/pull_request_template.md`.
- Delivery harness ADR: `docs/adr/0002-agentic-delivery-harness.md`.
- Enforcement: `scripts/agentic-harness`, `scripts/agentic-cycle`,
  `scripts/release-audit`,
  `scripts/lint delivery`, CI `Delivery Harness`.
- Guardrail: exact-head evidence is required for PR release decisions; mobile
  and audio claims need physical-device dogfood when tests cannot prove the
  central behavior.
- Guardrail: agentic-delivery claims must survive adversarial doctrine-vs-harness
  review. Process changes need executable backpressure, and scripts/workflows
  must not bypass review by pushing directly to `main`.

### Flutter CI

- `python3 -I -B scripts/ci_flutter.py plan` partitions tracked `client/test/**/*_test.dart`
  by whole file into four VM shards. Timings only balance the work; new and
  renamed VM suites are automatically included. The explicitly listed
  `@TestOn('browser')` suites cannot run in the VM. Adding a browser-only
  exclusion requires explicit review. The contracts job runs that same list
  in Chrome with `python3 -I -B scripts/ci_flutter.py browser`. A web build
  alone does not exercise streaming, playback or authentication.
- `scripts/test client` remains the ordinary local full VM gate.
  `scripts/test client-shard INDEX OUTPUT` expects dependencies already resolved
  and creates fresh host audio fixtures in the runner's temporary directory.
- `Client (Flutter)` remains the required check. It requires all VM shards,
  analyze/format and fixture contracts, and the independent release web build.
  It verifies the four same-run/same-SHA artifacts and merges line coverage
  before the best-effort Codecov upload. `python3 -B scripts/test_ci_flutter.py`
  exercises the planner and the required-check evidence rules.

## Harness Matrix

| Need | Command | Notes |
| --- | --- | --- |
| Fast backend check | `scripts/test backend` | Runs `go test ./...` from `backend/`. |
| AI assist replay eval | `scripts/eval ai-assist --mode replay` | Runs the embedded 10-15 case corpus without network access and writes JSONL evidence under `/tmp` by default. |
| AI assist focused tests | `cd backend && go test ./internal/aiassist/eval ./cmd/aiassist-eval` | Validates corpus/replay behavior, graders, live config gates, and artifact key redaction. |
| Agent search replay eval | `scripts/eval agent-search --mode replay` | Network-free candidate-assembly replay gate; grades the deterministic arm against the real Go scorer and skips model arms with missing recordings. Independent CI job `Agent Search Evals`. |
| Agent search unit tests | `cd agents/candidate_assembly && uv run pytest` | Schemas, retrieval, graders, validator, corpus, budgets, drift, and the full replay run. |
| Source-quality rank CLI test | `go -C backend test ./cmd/sourcequality-rank/...` | Validates the additive scorer CLI the deterministic eval arm shells out to. |
| Analyzer post-processing | `scripts/test analyzer` | Builds the lightweight synthetic MIR unit-test target. |
| Audio MIR harness checks | `scripts/lint audio-mir`, `scripts/test audio-mir` | Ruff plus unit/contract tests for manifests, resumable analyzer artifacts, and scoring semantics; runs in CI. |
| Audio MIR benchmark commands | `scripts/eval audio-mir --help` | Lists the local prepare/run/score subcommands; follow `docs/AUDIO_MIR_EVALS.md` for the artifact-producing workflow. |
| Full analyzer image | `scripts/build analyzer` | Builds pinned CPU PyTorch, Beat This, librosa, and checksum-verified model layers. |
| Delivery scaffold check | `scripts/agentic-harness` | Validates required agent docs, root scripts, CI wiring, JSON/Python/Bash syntax, and secret-like values. |
| Adversarial delivery check | `scripts/agentic-harness` | Fails scaffold drift, missing doctrine-vs-harness policy text, and direct-to-main script/workflow bypass patterns. |
| Exact-head dev-cycle plan | `scripts/agentic-cycle --base origin/main` | Classifies changed files, assigns a gate risk tier, lists required component checks, and names Android dogfood when needed. |
| Exact-head dev-cycle run | `scripts/agentic-cycle --run --base origin/main` | Runs the planned local lint/test gates and writes JSON evidence under `/tmp/open-music-player-agentic-cycle-*.json`, including failed/interrupted gate progress and dirty-worktree markers. |
| Deterministic evidence artifact | `scripts/agentic-cycle --run --evidence /tmp/omp-cycle.json` | Uses a stable evidence path for PR comments, issue handoff, or agent-to-agent transfer. |
| PR status and source closeout | `scripts/release-audit --pr <number>` (strict: add `--strict`) | Status reports PR and optional issue facts. Strict requires verified merge ancestry; it does not verify whole-feature scope or live adoption. |
| Exact-head/release policy check | `scripts/lint delivery` | Ensures OMP delivery docs, PR template, and CI script wiring stay present. |
| CI pull-request scope | `python3 -I -B scripts/test_ci_pr_scope.py` | Exercises first-parent classification in real Git checkouts; only exact delivery-file edits and changes confined to `android/` can skip the backend, Flutter and extension jobs, never a `main` push. |
| Backend static/build | `scripts/lint backend`, `scripts/build backend` | `go vet` plus server/analyzer/local smoke binaries. |
| Native Android setup | `python3 scripts/android-product preflight` | Explicit private Gradle home, canonical TMPDIR, SDK/NDK/CMake, full host JDK, fixture tools and API/build identity; see `android/README.md`. |
| Native Android product | `scripts/test android-product`, `scripts/lint android-product`, `scripts/build android-product` | Compose source tests with real host JNI fixtures, Android lint and APK assembly. Not Flutter dogfood or retired framework preview. |
| Native public payload | `python3 scripts/check-native-payload.py`, `python3 scripts/test-native-publication.py` | Path/category-only privacy findings, portable probe guards, fixture/provenance/source-pin checks. No ignored credentials read. |
| Flutter check | `scripts/lint client`, `scripts/test client` | Runs `flutter pub get`, analyze, and tests. |
| Extension check | `scripts/lint extension`, `scripts/test extension` | Runs `npm ci` when needed and TypeScript/regression tests. |
| Local API smoke | `scripts/smoke` | Uses low-memory backend stack. |
| Parallel-worktree smoke | `scripts/dev isolated`, `scripts/smoke isolated` | Uses worktree-derived high host ports to avoid the long-lived local OMP stack. |
| Worker-free backend deps | `scripts/dev test-infra` | Starts PostgreSQL, Redis, and MinIO without backend workers so tests own queue state. |
| Download/worker smoke | `scripts/smoke e2e` | Enables Redis/worker path and writes evidence under `/tmp`. |
| Android APK evidence | `scripts/dogfood-android build` | Builds the private signed APK with `android/version.txt`, explicit API/source/build markers and pinned signer; see `docs/ANDROID_PR_ARTIFACTS.md`. |
| Android device dogfood | `scripts/dogfood-android install` | Separately authorized APK digest, explicit target and compatible signer, private installed-byte receipt. Never automatic qualification or Flutter migration. |
| Android live check | `scripts/android-live do --record NAME STEP...` | Drives and records the signed-in app against real YouTube and SoundCloud. Never selects a phone. |
| Full local confidence | `scripts/lint && scripts/test && scripts/build` | Heavy because Flutter build can invoke Gradle. |

## Updating This Map

Update this file when:

- a concept moves to a new module;
- a new script becomes the canonical harness;
- a doc/ADR supersedes an architecture decision;
- a repeated agent mistake should become a guardrail.
