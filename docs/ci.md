# CI: PR checks & the merge guard

Schrift has two CI concerns, deliberately kept in **separate workflows**:

| Workflow | Trigger | Purpose | Secrets |
|---|---|---|---|
| [`.github/workflows/pr-checks.yml`](../.github/workflows/pr-checks.yml) | `pull_request` → `main`, `push` → `main`, `workflow_dispatch` | Build + run the full XCTest suite | **None — and it must stay that way** |
| [`.github/workflows/testflight.yml`](../.github/workflows/testflight.yml) | `push` → `main`, `workflow_dispatch` | Signed Release build → TestFlight → tag + GitHub Release, then the Mac (Catalyst) app → TestFlight (`mac` job) | `OP_SERVICE_ACCOUNT_TOKEN` (1Password) |

Never merge the two: `testflight.yml` must never gain a `pull_request` /
`pull_request_target` trigger (it would expose signing secrets to fork PRs), and
`pr-checks.yml` must never gain a secret or a `pull_request_target` trigger (PRs
run on the fork-safe `pull_request` trigger, and its `push` trigger fires only
for `main` — code that has already been reviewed and merged — so it stays safe
by construction). See the Safety section in [`AGENTS.md`](../AGENTS.md).

## What runs on every PR and every push to `main`

Both `pr-checks.yml` and `testflight.yml` run on the `xcode-27` runner image
([GitHub's Xcode 27 image](https://github.blog/changelog/2026-09-10-xcode-27-runner-image-now-runs-on-macos-27/)
on macOS 27, arm64; `setup-xcode` picks its latest stable Xcode; installed
software is listed in the
[image readme](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md)). `macos-latest` only carries Xcode 26, and App Store Connect
requires the iOS 27 SDK for uploads from April 2027 (ITMS-90725). When the next
major Xcode is required, move both workflows to its `xcode-NN` label together.
The image has only iOS 27 simulators, so CI tests on iOS 27; behaviour on the
iOS 26 deployment floor is checked locally or on devices.

`pr-checks.yml` builds once and tests in parallel. It runs on every PR targeting
`main` **and on every push to `main`**: PRs are squash-merged with no "branch
up to date" requirement, so when `main` has moved since the PR's last CI run,
the squash commit's tree was never built (a `pull_request` run builds the
branch merged into `main` *as of run time*, which can be stale by merge) —
the push run is the post-merge verification of the real `main` history
(`testflight.yml` builds Release but runs no tests). Its jobs:

- **Build** (one runner): the formatting gate, the `SchriftCore` watchOS/Catalyst
  build, `xcodegen generate`, an unsigned Mac (Catalyst) build of the app, and one `build-for-testing` for a generic simulator
  (which also builds the embedded watch app). The products directory (the app, both test
  hosts, the test bundles and the `.xctestrun` file) is packed into a tar — an artifact
  upload on its own drops the executable bits — and uploaded as `test-products`.
- **Test (shard)** (five runners in parallel, `fail-fast: false`): each downloads the
  products, boots its own simulator and runs `xcodebuild test-without-building -xctestrun`.
  `unit` runs `SchriftTests`; `native-even` and `native-odd` split `NativeEditorUITests` by
  method in source order (it is one class of about 21 minutes; `native-odd` also takes any
  other class in `SchriftNativeUITests`); `features` runs `SchriftChecklistUITests`; `ipad`
  runs `MainTabViewTests` and the workflow's `WIDE_TESTS` classes on an iPad simulator.
- **Test (mac)** (one runner, beside the Build job): builds and runs the same `WIDE_TESTS`
  classes on the Mac (Catalyst), signed ad hoc without the Mac entitlements (their Keychain
  group needs a profile), with `MACOSX_DEPLOYMENT_TARGET` set below the
  runner's macOS (its default, the SDK's version, can be newer). A class joins `WIDE_TESTS` only when its answer
  depends on the device and it finishes on both: `MacEntitlementsTests`, `ColumnLayoutTests`
  and `NewDocumentToolbarButtonTests` hang past their time allowance on the Mac, so they stay
  iPhone-only. Test files compile for Catalyst, so a `UITextInputDelegate` stand-in leaves out
  `conversationContext(_:didChange:)` there (`UIConversationContext` is unavailable).
- **Test (core)** (one runner, beside the Build job): `swift test` in `Packages/SchriftCore`,
  which runs `SchriftTests/Core` on the runner's macOS in minutes, with no simulator or app
  build. The `unit` shard runs the same tests on iOS.
- **Build & Test** (Ubuntu, seconds): passes only when Build, every shard, Test (mac) and Test (core) passed. It runs
  even when a needed job failed or was cancelled, so the merge guard always reports.

The steps below run in the Build job (1, 2, 3, 6) or in every shard (4, 5, 7, 8):

1. Formatting gate — runs Apple's `swift-format` (bundled with the Xcode
   toolchain; config in [`.swift-format`](../.swift-format)) over `Schrift/`,
   `SchriftTests/`, `SchriftUITests/` and `Packages/` and fails on any resulting diff. Fix
   locally with `swift format --recursive --in-place Schrift SchriftTests SchriftUITests Packages`.
2. Build `SchriftCore` for watchOS Simulator and Mac Catalyst — `xcodebuild build
   -scheme SchriftCore` in `Packages/SchriftCore` for both destinations, so a
   UIKit/WebKit-only API in the package fails here.
3. `xcodegen generate` — the `.xcodeproj` is generated from `project.yml` and
   not committed, so CI must regenerate it before any `xcodebuild` call. The watch
   app is embedded in the iOS app, so the iOS build below builds it too. Then an
   unsigned Mac (Catalyst) build of the `Schrift` scheme, the app the TestFlight
   workflow's `mac` job ships.
4. Pick a simulator — the `ipad` shard prefers **iPad Air 11-inch (M4)**, every other
   shard the documented **iPhone 17**; each falls back to the first available device of
   its family on the runner image (image lineups change),
   and resolves that name to the device on the newest iOS runtime.
5. Start booting that simulator (`xcrun simctl boot`), without waiting.
6. `xcodebuild build-for-testing` into `$RUNNER_TEMP/DerivedData`, with
   `-enableCodeCoverage NO` and `COMPILER_INDEX_STORE_ENABLE=NO`. Nothing in
   CI reads coverage or the index, and both slow the build; coverage also
   slows the run. The scheme keeps `gatherCoverageData` for local runs. Each
   shard's simulator boot (about two minutes on a hosted runner) overlaps its
   own setup instead of queueing behind it.
7. `xcrun simctl bootstatus <udid> -b`, which blocks until the boot finishes,
   so no test lands on a half-booted device. The UI shards then turn the simulator's accessibility on and
   launch and quit Settings: on a cold simulator the UI test runner can otherwise time out
   waiting for the accessibility server and fail the whole shard before a test runs. They also
   install, launch and quit each test host app once, because on the iOS 27 simulator a host's first
   launch can outlast XCUITest's launch timeout (best-effort, never fails the shard).
8. `xcodebuild test-without-building -xctestrun` on that simulator (by UDID, so it is the
   device step 5 booted) with the step 6 products and the shard's selection — together the
   shards run the same suite as the documented local test command, including
   unit/rendering tests and `SchriftChecklistUITests`. The UI bundle launches
   `SchriftChecklistTestHost`, a test-only app compiling the actual production
   rows with a separate entry point and isolated stores; no login, network
   document, or test-mode branch in the shipping application is required.
   The same isolated host also runs `OfflineControlsTests`: disposable Home,
   pushed Search, iPad inline Search, editor and Options fixtures use local
   URLProtocol responses and a driven path monitor, with screenshots attached.
   Run this class on both iPhone and iPad for offline/reconnect UI verification.
   Checklist remote-projection and filtered-scroll fixtures establish and verify
   filtering before the action under test: switch enabled, expected hidden count,
   reveal available and completed rows absent. This avoids attributing an ignored
   synthesized switch tap to a later projection or scroll-restoration failure.
   Mixed/all-completed flows still exercise real toggle/reveal interactions;
   configured prerequisites do not replace that coverage. They use one 200ms stationary press
   on the native switch and require its off-to-on value transition before testing
   projection or mode changes. A hosted result captured a correctly targeted 50ms
   tap that left the native switch off. The tests neither retry the gesture nor bypass
   the interaction with preset state.
   When the switch does not turn on, the filter-enable step attaches the switch frame,
   hittability, a screenshot and the hierarchy so a failure is diagnosable from the `.xcresult`.
   **Known pattern, mechanism confirmed:** every hosted failure of that press (runs 37349646189,
   37733961599, 37806233826) was in `testAllCompletedHasAccessibleRevealAtAccessibilitySize`,
   alphabetically the first test of the UI bundle and so the first app launch on the
   shard's freshly booted simulator. The CI simulator's system logs (exported from the xcresult with `xcrun
   xcresulttool export diagnostics`, `system.logarchive`) show `apsd` stuck reconnecting
   and starving the simulator. That delays three things: (a) `backboardd` attaches the
   session's first XCUITest virtual digitizer 210-440ms late, flushing a 200ms press as a
   10-49ms burst, and the iOS 26 switch (a `UILongPressGestureRecognizer` on
   `_UILiquidLensView`) ignores presses of 0.01s or less; (b) Accessibility lazily loads
   PDFKit on the app's main thread (~0.8s) mid-tap, and a row's `.onTapGesture` gives up on
   holds of ~0.9s or more; (c) the app can stay non-idle ~9s after a correct Edit/Done swap.
   Mitigations: `XCUIApplication.absorbFirstTouch(on:)` (in
   `SchriftUITests/Features/ElementSettling.swift`) spends the first touch on inert text
   (not a retry); `setEditing`'s waiter is 15s; and the "Stop simulator push daemon" step
   boots out `apsd` (Schrift has no push entitlement; best-effort, never fails the job).
   A few minutes after boot the simulator also runs its post-install background tasks;
   the wallpaper pre-render (`com.apple.springboard.posterboardupdate.prewarm`: PosterBoard,
   every poster extension, `MTLCompilerService`) takes about two minutes of a hosted runner's
   CPU, during which XCUI queries take seconds and a test's own waits run out before it
   reads anything. "Warm the simulator for UI tests" waits until SpringBoard logs
   `PosterBoardUpdate completed` (capped at 7 minutes; never fails the job).
   The Edit/Done press and `ChecklistHitTests` still wait for the target's frame to hold
   still across two reads (`waitForStableFrame`) as a precondition, but the frame was stable
   in every captured failure.
   Checklist mode swaps likewise use one 200ms stationary press and require
   the old toolbar action to disappear and the new action to appear before
   checking content or restored scroll position. Offline editor toolbar tests
   drag across the visible toolbar interior to reveal the Attach button (the row's last)
   and await its hittability; a swipe confined to the leftmost 44pt button can leave
   the toolbar unmoved. Content, accessibility, and geometry checks remain intact.
   Simulator builds **ad-hoc sign** (no certificates, Team ID, or secrets involved);
   don't disable code signing — the Keychain tests need the test host's
   ad-hoc entitlements and fail with `errSecMissingEntitlement (-34018)` in a
   fully unsigned host.

The UI shards run with `-retry-tests-on-failure -test-iterations 2`; the unit shard does not.
Only UI tests are retried: they fail on a starved
hosted simulator for reasons the app does not control (a late touch digitizer, a keyboard that
rises late, an accessibility audit that runs out of time), while a unit test that fails once is a
real bug. xcodebuild reruns just the tests that failed; one that passes on the second attempt does
not fail the shard, and one that fails both attempts does. Every shard runs to the end, so a
unit failure never hides UI results. A retried test is still visible in the result bundle, so a
test that keeps needing its retry is a flake to fix, not a pass to ignore.

On a test failure the shard's `TestResults-<shard>.xcresult` bundle is uploaded as the
`test-results-<shard>` artifact (7-day retention) for debugging.

Runs are per-PR concurrency-cancelled: a new push cancels the in-flight run
for that PR, so a "cancelled" Build & Test run right after a push is normal —
the new run supersedes it. Push runs on `main` share one concurrency group
the same way: two quick merges cancel the first squash commit's run, so only
the newest `main` state gets verified — the post-merge check is cumulative,
not per-commit. It is also observe-only: a red push run does **not** gate
`testflight.yml`, which ships the same commit independently (coupling the two
would tie the secret-free workflow to the secret-bearing one). Build and each
shard have a 45-minute timeout to convert hangs into failures; a healthy run
takes the build (12-20 minutes) plus the slowest shard (about 13), and a
hang in one shard no longer eats the others' time.

### Where the time goes

Measured on hosted `macos-latest` runners (before the `xcode-27` move): the build takes 12-20 minutes (it compiles the
production sources for the app and for both UI test hosts); the ~5,100 unit tests take about
7-9 minutes; the UI tests take about 34 minutes in a row — `NativeEditorUITests` about 21
(several relaunch or scroll a large document), `ChecklistFilterTests` 5, `ThemeFlowTests` 4,
`OfflineControlsTests` 3. Runner speed varies by a factor of two between runs. When a shard
grows past the others, rebalance the matrix rather than raising the timeout.
Xcode's compilation cache (`COMPILATION_CACHE_ENABLE_CACHING`, persisted with
`actions/cache`) was tried and dropped: a warm restore made the build slower,
not faster. Unit tests are not worth trimming for speed; the UI suite is where
time would come from.

### Toolchain drift

The formatting gate uses whatever swift-format ships with the runner's
`latest-stable` Xcode, and **CI's toolchain is the canonical formatter** — the
tree was last formatted with swift-format 6.3.3. swift-format output can
change between toolchain releases, so a runner-image Xcode bump can make the
gate fail on files a PR never touched. The remedy is a standalone tree-wide
reformat commit (`ci: reformat for swift-format X.Y`): run
`swift format --recursive --in-place Schrift SchriftTests SchriftUITests Packages` with the same
toolchain CI uses (the gate logs `swift format --version` at the top of the
step) and land it on its own. Local formatting with a different toolchain
version may disagree with CI — trust the gate's diff output.

The job surfaces as the status check **`Build & Test`**. That exact name is
what the merge guard requires — renaming the job in `pr-checks.yml` breaks the
guard until the ruleset below is updated to match.

Xcode Cloud (optional, via [`ci_scripts/ci_post_clone.sh`](../ci_scripts/ci_post_clone.sh))
is an alternative build/test runner and is unaffected by this workflow; if
enabled, keep it build/test-only per `docs/testflight-setup.md`.

### Action pinning

Every `uses:` in both workflows is pinned to a **full commit SHA**, not a
mutable tag, with the human-readable version in a trailing comment
(`actions/checkout@<sha> # v7.0.1`). A tag can be moved to point at new code; a
SHA cannot, so a compromised or retargeted upstream tag can't silently change
what runs — this matters most in `testflight.yml`, which holds the signing
secrets, so its third-party actions (`maxim-lobanov/setup-xcode`, `1password/install-cli-action`,
`ruby/setup-ruby`) are the highest-value pins.

[`.github/dependabot.yml`](../.github/dependabot.yml) opens a monthly PR when a
pinned action has a newer release, updating both the SHA and the comment; the
PR still has to pass **`Build & Test`** before it can land, so a bump is never
unverified. To bump a pin by hand, resolve the tag to its **commit** SHA and
update the `# vX.Y.Z` comment to match:
`gh api repos/<owner>/<repo>/git/ref/tags/<tag>` — if `.object.type` is
`"commit"` (a lightweight tag, as all four current pins are), `.object.sha` is
the commit; if it is `"tag"` (annotated), follow `.object.url` (or
`git/tags/<that-sha>`) and read *that* response's `.object.sha`, since the
tag object's own SHA is not a commit `uses:` can resolve. Dependabot is
**actions-only**: the app keeps its zero-third-party-runtime-dependency posture,
and Ruby/fastlane are bumped intentionally with `bundle update`, never
automatically.

## Context budget

`context-budget.yml` runs `node --test scripts/context-budget.test.mjs` and
`node scripts/context-budget.mjs` on `ubuntu-latest` for every PR and every push
to `main`, as the `Context budget` check. It fails when `AGENTS.md` grows past
its byte ceiling in [`context-budget.json`](../context-budget.json) (a ceiling
only comes down: when the file shrinks, run the script with `--update`), when
a line a PR adds to `AGENTS.md` or a guide it links to carries a PR number, a
phase number or "since <date>", or when `AGENTS.md` links to a guide or anchor
that doesn't exist. A line moved from another file in the same PR does not count
as added. It also prints the median and the three largest amounts a line of
`AGENTS.md` makes a reader open; those figures are reported, not enforced. It needs no secrets and
takes seconds, so it is not part of the `Build & Test` guard.

## Making the check required (the guard)

Enforcement is repository configuration, not code — a repo **admin** must turn
it on once. Use a **ruleset** (Settings → Rules → Rulesets; rulesets apply to
admins by default and are inspectable by anyone with read access, unlike
classic branch protection).

**UI path:** Settings → Rules → Rulesets → *New branch ruleset* →
- Name: `main: require PR checks`; Enforcement: **Active**
- Target branches: *Include default branch*
- Enable **Require status checks to pass** → *Add checks* → `Build & Test`
  (source: GitHub Actions). Leave "Require branches to be up to date" **off**
  so the merge → auto-TestFlight flow stays low-friction.

**CLI equivalent** (repo admin, with `gh` authenticated):

```sh
gh api repos/llun/schrift/rulesets -X POST --input - <<'JSON'
{
  "name": "main: require PR checks",
  "target": "branch",
  "enforcement": "active",
  "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
  "rules": [
    {
      "type": "required_status_checks",
      "parameters": {
        "strict_required_status_checks_policy": false,
        "required_status_checks": [
          { "context": "Build & Test", "integration_id": 15368 }
        ]
      }
    }
  ]
}
JSON
```

Notes:

- `integration_id` 15368 is the GitHub Actions app — it pins the required
  check to Actions so nothing else can satisfy it.
- `strict_required_status_checks_policy: false` = no "branch up to date"
  requirement (matching the UI advice above).
- The **UI** check picker only lists check names it has already seen, so use
  the UI path **after** the first `Build & Test` run has completed on a PR.
  The `gh api` call above accepts an arbitrary context string and works
  before any run.
- The required check effectively blocks **direct pushes to `main` too**: a
  ruleset `required_status_checks` rule rejects any ref update unless the
  check has passed on the pushed commit *before* the push — and a freshly
  authored commit never carries one (the workflow's `push` trigger only fires
  *after* a push is accepted, so it can't satisfy the rule). All changes must
  land via a PR (worth knowing before hotfixing `main`).
