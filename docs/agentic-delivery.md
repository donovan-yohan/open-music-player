# Agentic Delivery Policy

This repo uses the global `agentic-engineering-delivery` workflow adapted from
the Hermes/Ocean and EBI pipeline. The local rule is simple: production work
ships with intent, context, deterministic backpressure, and exact evidence.

## Work Packet

For substantial work, capture this packet in the issue, PR body, or handoff:

- Intent: user/system outcome, current behavior, target behavior, non-goals.
- Context map: domain concepts, files/modules, docs/ADRs, APIs, data, deploy
  path, and similar local patterns.
- Harness / backpressure: tests, lint/type/build checks, architecture
  guardrails, smoke checks, logs/artifacts, and manual evidence only when it
  cannot be automated.
- Risk seams: auth/security, persistence/migrations, async playback/session
  state, public API contracts, UI/device behavior, and deploy/rollback.
- Handoff evidence: head SHA, commands plus exit codes, artifact IDs, device
  IDs when relevant, caveats, and follow-ups.

## Adversarial Review

Use this pass for PRs that change process, agent instructions, CI, scripts,
release flow, or architecture guardrails.

- Doctrine vs harness: separate prose/templates/prompts from executable checks.
  A claim is production backpressure only when a test, lint, CI gate, smoke
  script, schema/eval, log, or artifact contract can fail.
- Review-bypass/direct-to-main check: scripts and workflows must not push to
  `main`, sweep dirty state with `git add -A` before pushing, or mutate release
  state without an explicit human override and evidence trail.
- Intake enforcement: issues and PRs should name intent, context map,
  harness/backpressure, risk seams, exact-head evidence, and Android dogfood
  evidence when relevant.
- Active feedback: unresolved medium/high human or bot comments remain findings
  until triaged with evidence.
- Permission and environment scope: mobile/device/deploy automation must record
  target URLs, device IDs, artifacts, and rollback/cleanup notes.

`scripts/agentic-harness` enforces the local review-bypass guardrails that can
be checked statically. Human review still owns architecture and correctness.

## Exact-Head Gates

Exact-head evidence is the release invariant. Before merge, the QA/review/build
evidence must cite the current PR head SHA.

Use this rerun policy when the head changes:

- Same head: reuse existing QA/review only if it cites the live head SHA.
- Non-semantic delta: docs, comments, formatting, or metadata can reuse prior
  evidence after a brief incremental note.
- Test/harness-only delta: run targeted checks for the affected harness behavior;
  rerun full review only if the test change can hide runtime behavior.
- Behavior/security/protocol/destructive/runtime delta: require fresh targeted
  QA plus review for the new head.
- Mobile/audio/device delta: require physical-device dogfood when unit tests
  cannot prove the central claim.

CI keeps the `Delivery Harness` required on every PR to `main`. Product jobs
are skipped only when `PR CI Scope` verifies that the tested merge differs from
its first parent solely by content edits to the exact documentation and
release-audit paths in `scripts/ci_pr_scope.py`, or by ordinary file additions,
edits and deletions under `android/`, with or without those edits. Android
changes keep their own `Native Clients` checks. The tested base supplies the
selector. Missing history or policy, other files, and path/type/mode changes
run the full suite. A failed scope job also fails `Delivery Harness` and does
not suppress product jobs. Job skips are not product test passes. Pushes to
`main` always run full CI for release qualification; native and release
workflows retain their own triggers.

Do not store stale PR numbers, head SHAs, or one-off gate verdicts in semantic
memory. Keep per-PR/head state in PR comments, board artifacts, or local logs.

## Canonical Commands

CI and humans should prefer the root scripts so local and remote backpressure
exercise the same behavior:

- `scripts/lint delivery`
- `scripts/agentic-cycle --base origin/main`
- `scripts/agentic-cycle --run --base origin/main`
- `scripts/lint backend|client|extension`
- `scripts/test backend|client|extension`
- `scripts/build backend|client|extension`
- `scripts/dev test-infra`
- `scripts/dev isolated`
- `scripts/smoke isolated`
- `scripts/smoke playback-isolated`
- `scripts/dogfood-android build|install|all`
- `scripts/release-audit --pr <number> --issue <number>`

Heavy mobile build checks can stay targeted, but the handoff must say whether
the build was local, CI artifact, emulator, or physical device.

## Dev-Cycle Runner

Use `scripts/agentic-cycle --base origin/main` before PR handoff to classify the
current branch by changed files, risk tier, required gates, and Android dogfood
need. Use `scripts/agentic-cycle --run --base origin/main` when the local
machine should execute the planned lint/test gates and write JSON evidence under
`/tmp/open-music-player-agentic-cycle-*.json`.

Pass `--evidence /path/to/evidence.json` when a PR or handoff needs a stable
artifact path. The runner writes evidence before the first gate and after each
gate; failed or interrupted runs are still useful evidence because they record
the exact head, planned gates, completed results, and status.
When uncommitted worktree changes are included, the JSON records
`worktree_dirty` and `worktree_status`; use `--committed-only` or rerun after
commit for merge-ready exact-head evidence.

The runner is advisory for expensive gates: it lists Android dogfood by default
instead of running it. Pass `--include-device` only when an authorized physical
device is reachable and the central claim depends on Android/audio behavior.
The plan and JSON evidence also carry the adversarial review checklist so PR
handoffs keep doctrine-vs-harness, review-bypass, and unresolved-comment checks
visible next to the risk tier.

Use `scripts/dev test-infra` before backend tests that need PostgreSQL, Redis,
or MinIO but should not race a running backend worker. Use
`scripts/dev test-infra-isolated` from parallel worktrees or CI-like local runs
when the default dogfood stack might already own the normal ports.

## Closeout Audit

For PR status, use `scripts/release-audit --pr <number>` (optionally `--issue
<number>`). For source closeout use `--strict`: zero means this PR is merged into
the verified target branch, not that the feature shipped.

For end-to-end delivery, the parent owns the integrated user path across all
affected surfaces, including native Android when it consumes the change. Verify
the intended merges and adoption at the requested live target for changed
deployables. A backend-first merge, draft, green CI or signed release advances
that outcome; it does not close it. Take the next authorized gate as soon as it
is runnable. If blocked, name the exact dependency and owner and continue
independent work. Preserve exact-head, device installation and production
access boundaries.

Use the PR verdict literally:

- `shipped to main`: merged and verified in `origin/main`.
- `candidate ready`: PR is open, non-draft, mergeable, and checks are green.
- `implementation exists, not shipped`: work exists but still needs merge,
  pending checks, or default-branch verification.
- `blocked`: failing checks, requested changes, closed PR, or merge conflict.

## Mobile And Audio Dogfood

For Android/audio/playback claims, unit tests are necessary but not sufficient
when the bug depends on device media controls, physical gestures, audio focus,
notification controls, stream timing, or installed APK configuration.

Record:

- `OMP_API_BASE_URL`, `OMP_SOURCE_REF`, and `OMP_BUILD_ID`;
- APK path or CI artifact name;
- APK SHA256 when handed off outside CI;
- install target from `adb devices -l`;
- backend URL and health check used by the device;
- relevant log tail path under `/tmp`, not pasted raw into the PR.

`scripts/dogfood-android build` signs the private Compose release. `install`/`all`
require a separately authorized exact target/artifact, explicit `ANDROID_SERIAL`,
`OMP_ANDROID_USER`, `OMP_ALLOW_ANDROID_INSTALL=1` and compatible signer. They
verify installed bytes and never uninstall or clear data. See `android/README.md` and
`docs/ANDROID_PR_ARTIFACTS.md`. Flutter Android is deprecated. Shared Flutter
changes retain their required tests and need supported web/desktop runtime
proof; installing native Android cannot certify Flutter behavior.

## Resource Closeout

Before final handoff, name any resources created or reused:

- dev servers and ports;
- Docker containers or Compose projects;
- emulator/physical device state;
- APK hosts or temporary artifact directories;
- Android dogfood evidence directories from `scripts/dogfood-android`;
- background processes, logs, and temporary worktrees.

Stop temporary resources unless the user explicitly wants them left running.
