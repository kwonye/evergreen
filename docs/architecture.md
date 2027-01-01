# Architecture

The SwiftUI app and bundled CLI both use the native engine in `EvergreenKit`.

- `MacApplications.swift` uses AppKit to enumerate processes and request normal termination. It also reads bundle metadata, verifies developer signatures, and checks that a fresh primary process launched.
- `UpdateBackends.swift` selects a supported updater and runs scoped commands. Optional adapters still require their own vendor tools.
- `UpdateCoordinator.swift` performs each check, installation, relaunch and verification, and isolates failures per app.
- `EngineConfiguration.swift` validates the existing JSON configuration. `NativeState.swift` preserves the existing report files, atomic writes, overlap lock and timezone-aware daily gate.
- `NativeEngine.swift` runs the engine and exposes the CLI contract. The GUI calls the same engine in a Swift actor and the CLI is packaged at `Evergreen.app/Contents/Helpers/evergreen`.

## Boundaries

Updater families do not have interchangeable CLIs. Sparkle probe exit 0 means update available, exit 4 means no update, and exit 1 is failure. Probe cannot be combined with `--check-immediately`; installation uses that flag separately. Google `--update-apps` is deliberately not used because it affects every registered product. After validating the exact user-scope registration, Evergreen uses `ksadmin --list --productid … --user-store` to check availability without installing; it rechecks the offered version before the scoped install and queries again afterward. Docker uses `desktop update --check-only` before applying an update, including scheduled runs. Docker's CLI plugin version is not the Desktop app version. Unrecognized or conflicting native output falls back to a manual check, never an automatic installer call or assumed success.

Updater processes may fail, time out or require interaction. A timeout during installation leaves an uncertain result, so the coordinator avoids concurrent recovery/retry. Native updaters may relaunch the app themselves; the coordinator checks PIDs first to avoid duplicate launches. An existing original PID prevents success, including an original helper PID. Fresh same-bundle auxiliaries do not need to impersonate the primary binary or provide a launch timestamp. Primary identity comes from valid bundle metadata, or a unique confined executable observed by AppKit when that metadata is absent. The fallback path is captured before the update and reused during verification. Ambiguous, missing, non-executable, traversal, and bundle-escaping paths fail closed.

Signature checks are defense in depth, not a universal package trust system. The supported updater remains responsible for its feed/download authenticity and signature verification. There is no custom downloader or package extraction/install engine.

Engine configuration, inventory and reports stay local. The optional macOS login-session agent and foreground scheduler use the same local configuration, run lock and scheduled date marker. The CLI does not infer or bypass missing privileges.

Only the app bundle links PostHog. The release build embeds the public project token and regional ingestion host in the signed app. The app checks the local `telemetryEnabled` preference before starting the SDK. Sharing defaults to on and can be disabled in Settings → General → Privacy. The CLI, snapshots and unconfigured builds send no events. The background agent uses the same preference and only reports update problems.

`TelemetryClient` filters events and properties before queueing. It sends a random identifier, Evergreen version, build variant, launches, pane selections, setup completion and outcomes of checks, installs and foreground scheduled runs. Counts are grouped into 0, 1, 2–5, 6–20 and 21+. Person profiles, IP geolocation, automatic screen capture, session replay and crash reporting are disabled.

### Update problems

`UpdateProblems` collects distinct problems during a live check, install batch or scheduled run, including missed runs. Cached rows, successful checks, excluded items, user cancellations and intentional deferrals do not generate events. An unavailable package listing or failed offers request produces one manager event without naming any package. Check, missing update information, manual-only updates, install, verification and uncertain outcomes are distinguished. A missing offer alone is not proof of a defect.

`UpdateProblemReporter` sends a best-effort [PostHog batch](https://posthog.com/docs/api/capture) to the configured regional host. Each `update_problem` has a fresh random distinct ID, no person profile or geolocation, and only the Evergreen version, problem type, updater family and an optional target code. The code is the first 16 hexadecimal digits of SHA-256 over UTF-8 `evergreen:v1:` plus the lowercased bundle ID or managed package ID. It allows matching known software and is **not** a guarantee of anonymity. App and package names, raw identifiers, installed versions, URLs, commands, paths and error text stay local. Both the app and background agent check the sharing preference before collection and submission. There is no local diagnostics backlog. The [maintenance workflow](AGENT_WORKFLOW.md#update-problem-triage) consumes aggregates only.

## Known limitations

- Mac GUI session required. A sandbox can hide process inventory; this is an error, not an empty successful run.
- Unsaved data and browser/meeting/session restoration are app-dependent. Graceful termination cannot universally preserve them.
- Exact latest-version or in-memory version measurement is not universal. Reports name what was actually verified.
- Homebrew catalog freshness and auto-updating cask behavior are Homebrew-controlled. Legacy metadata and nonstandard app directories are not automatically mapped.
- `mas` can require login/permissions or change behavior by release; it is an optional third-party backend.
- Evergreen does not wake the Mac. The app and optional background agent check for the latest missed slot after wake or login. A missing network path or unavailable desktop inventory leaves that slot pending. Once an update can start, the date is recorded before any install to prevent duplicate attempts.
- No automatic rollback or downgrade. Updater/publisher changes require review.
- No preconfigured fully unattended Sparkle/mas dependencies or app-specific Electron feeds. Those need setup before download/install coverage expands beyond available backends.

## Installation outcomes

Sparkle install exit 4 is a normal `no_update` outcome, not a failed installer. It still passes the same signature and primary-process verification before reporting a checked/relaunched app. Exit codes for network failures, permissions, interaction, or major-upgrade restrictions remain failures requiring attention. Reports include before/after build numbers so an unchanged marketing version does not hide a build change. Historic reports are not rewritten when verification code is improved.
