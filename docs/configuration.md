# Configuration

JSON, stored outside the repository. Unknown updater families are never treated as APIs.

```json
{
  "timezone": "America/Los_Angeles",
  "hour": 8,
  "minute": 0,
  "schedule_cadence": "daily",
  "schedule_weekday": 2,
  "automatic_runs": false,
  "catch_up_missed_runs": true,
  "schedule_scope": "apps",
  "quit_timeout_seconds": 60,
  "restart_current": true,
  "restart_unmanaged": false,
  "direct_app_store_updates": false,
  "whitelist": ["com.example.DoNotInterrupt", "com.jetbrains.*"],
  "sparkle_cli": "/absolute/path/to/sparkle.app/Contents/MacOS/sparkle",
  "apps": {
    "com.docker.docker": {
      "backend": "docker",
      "allow_workload_interruption": false
    },
    "com.example.StoreApp": {
      "backend": "app-store",
      "app_id": "123456789"
    },
    "com.example.SparkleApp": {
      "backend": "sparkle"
    }
  }
}
```

## Whitelist

`whitelist` is a list of apps Evergreen always skips: never checked, updated, quit or relaunched, and never probed for a backend (preview or update). Each entry is an exact bundle ID or a case-sensitive shell-style glob (`fnmatch`), e.g. `com.jetbrains.*`. Matching apps report status `excluded` with detail `Whitelisted by configuration`. Entries must be non-empty strings.

`exclude` is a legacy alias and still works; the effective skip list is the union of `whitelist` and `exclude`. The whitelist can only add skips: built-in protected apps keep their protection.

`run --skip BUNDLE_ID_OR_PATTERN` (repeatable) adds entries for that run only and is not persisted. The whitelist wins over `--only`. With `--config`, `inventory` adds boolean `whitelisted` and `protected` fields to each app.

Only set Docker's flag true after accepting container/VM/Kubernetes interruption. No Docker restart occurs otherwise, even through restart-only fallback.

Sparkle CLI is optional and not installed by Evergreen. Build it from the official Sparkle project per its documentation using a distinct bundle identifier. Merely containing Sparkle does not mean a host's custom updater delegates/feed can be reproduced externally. Evergreen uses the bundle’s public feed when available. For ChatGPT, which selects its feed in code, Evergreen uses the published feed for the installed architecture for both checking and installation.

Apps registered with the user-scope Google Updater under `~/Library/Application Support/Google/GoogleUpdater/Current/` are discovered automatically from their registration tickets. Only one helper is selected; product and existence-checker path must match. You may configure an absolute `executable` for a supported user-scope helper; the corresponding updater must already exist. Do not point this at a system-scope helper.

Explicit backend names: `sparkle`, `homebrew`, `app-store`, `docker`, `google`, `command`, `restart-only`. Homebrew's optional `cask` must match the already-managed path; it cannot adopt an unmanaged app.

## Update schedule

The due gate uses the configured wall-clock `hour`, `minute`, and `timezone`. `schedule_cadence` accepts `daily`, `weekdays` (Monday through Friday), or `weekly`. For `weekly`, `schedule_weekday` uses 1 for Sunday through 7 for Saturday and defaults to Monday.

`automatic_runs` opts in to scheduled updates. `schedule_scope` accepts `apps` (the default), `packages` (also written `brew`, its earlier name), or `both`. Apps covers eligible running apps and verified releases for installed apps. Evergreen can also update a closed app through Sparkle without launching it. Upgrades that require confirmation stay manual. Packages covers eligible installations from the managers listed below. Evergreen shows this scope when it detects a supported manager.

In **Settings → Schedule**, enable **Run in background when Evergreen is closed** to register a macOS login-session agent. macOS may ask for approval in Login Items. The agent runs while the user is signed in, even after quitting Evergreen. Automatic runs start within 30 minutes of the scheduled time. A run missed because the Mac was asleep, off, signed out or locked is caught up once: with `catch_up_missed_runs` (the default), it starts as soon as the display is awake and the session is unlocked. Evergreen checks at login, on wake and unlock, and at least once a minute while Evergreen or its background agent is running. Missed runs are combined into one, and none starts when the next scheduled run is less than two hours away or the schedule was changed after the missed time. When the network is unavailable or the desktop inventory can’t be read at login, Evergreen leaves the run pending. The open app retries on reconnection. Both the app and the background agent use the same lock and scheduled date to avoid duplicate updates. Before a scheduled run starts, a release build with automatic installation on checks for a new version of Evergreen and installs it first. The run starts after Evergreen reopens on that version. When Evergreen is closed, the background agent installs it and leaves Evergreen closed. If Evergreen can’t check for or install the new version within 10 minutes, the run starts on the current version. With `catch_up_missed_runs` set to `false`, Evergreen instead checks for pending updates in the selected scope and offers **Run Updates Now** if it can apply any. Enable missed-run notifications to get the same action in Notification Center.

CLI invocations using `--due` use the same scope and cadence regardless of the desktop opt-in. A late CLI invocation can run on the same eligible date. Use the same state directory so the CLI, app and background agent share the date gate.

## Electron update feeds

Evergreen reads public GitHub, generic HTTPS, and S3-compatible HTTPS feeds from Electron apps’ bundled `app-update.yml`, as well as VS Code-compatible `Contents/Resources/app/product.json` manifests. It can install ZIPs, disk images, and compressed tar archives when the feed identifies a compatible release and supplies a checksum. For stable GitHub releases without a Mac manifest, Evergreen looks for a compatible archive with a published SHA-256 digest. When a bundled manifest is unavailable, Evergreen falls back to public catalog matching unless the app’s channel explicitly opts out.

For an app that configures its updater at runtime, map its bundle ID to the exact HTTPS manifest URL in `electron_update_feeds`. This supports electron-builder YAML, including custom channel manifests, and Squirrel.Mac JSON entries that provide a release version and SHA-256 digest.

```json
{
  "electron_update_feeds": {
    "com.example.desktop": "https://updates.example.com/desktop/latest-mac.yml"
  }
}
```

Feeds that require app-specific authentication or a staged rollout remain available through the app’s own updater.

## Catalog releases

Evergreen matches a manually installed app by bundle identifier and filename. A unique match can confirm the installed version is current. If an automatically detected stable feed announces a newer version without a usable download, Evergreen checks other stable feeds and the catalog for a checksummed archive of that exact version. Explicit feed settings and custom channels retain their own download rules. For catalog releases that vary by macOS version, Evergreen checks the macOS and processor match and requires separate checksums for different releases. The previous Cursor filename is recognized only for a matching bundle identifier and a checksum-pinned production download.

Evergreen can identify a ZIP, disk image, or compressed tar archive even when a catalog download URL has no file extension. It verifies the checksum before inspecting the file. A standalone app can be installed when the staged app matches the installed publisher and bundle identifier, runs on this Mac, passes Gatekeeper, and contains the offered update. Evergreen checks the archive digest when supplied. For catalog entries that explicitly declare a rolling download, Evergreen requires HTTPS with no redirects and verifies the signed app before replacing the installed copy. Packages that require installation scripts or additional components use their own updater. If macOS denies a replacement, allow Evergreen in **System Settings → Privacy & Security → App Management** and try again.

For Android Studio, Evergreen matches the installed build to its stable release or patch and verifies the exact build in the downloaded Mac disk image. This lets it distinguish patches that share a macOS bundle version.

## Mac App Store

The Apps pane checks the public App Store catalog directly. It shows the newest version the catalog can identify for the installed Mac app. What the App Store offers can also depend on the signed-in account and rollout.

`direct_app_store_updates` is off by default. Choose **Update…** on an eligible app and confirm **Enable and Update** to enable direct updates and update that app. **Enable In-App Updates** in the section header enables the setting and refreshes the list. It enables individually initiated updates in the Apps pane for eligible signed copies in `/Applications`. Evergreen uses the system's private commerce interfaces for downloads. If local installation is required, macOS can authorize a one-shot helper that verifies the replacement and its App Store receipt before installing it. Use the App Store for macOS versions or packages that the direct path cannot handle.

## Supported command adapter

For an app that has its own documented update CLI:

```json
{
  "apps": {
    "com.example.Editor": {
      "backend": "command",
      "check": ["/absolute/path/to/adapter", "check", "{app_path}"],
      "apply": ["/absolute/path/to/adapter", "apply", "{app_path}"]
    }
  }
}
```

- `check` must emit a JSON object with `state`: `available`, `current`, or `unknown`.
- An `available` response must include `target_version` matching the expected bundle short version or build exactly.
- `apply` runs with the application already gracefully closed and must synchronously complete installation. Exit nonzero on failure. It must not return while an installer continues asynchronously.
- Only literal `{app_path}` and `{bundle_id}` substitution occurs. There is no shell, eval, remote script loading, or environment-secret expansion.
- Adapters are trusted local code and can do what their executables can do. Review them; do not accept adapter configuration from feeds or untrusted documents.
- Preserve the signing team and bundle ID. New permissions, new terms, account login, major upgrades and privileged installers need their own handling. Evergreen does not automatically approve them.

App-specific updaters that require the host to remain running do not fit this command adapter. Implement a reviewed backend with explicit lifecycle semantics instead.

## Package scope

The Packages pane, Update All and scheduled runs use the same managers. Evergreen checks the installed version again before applying an update and verifies the result. It leaves project dependencies, temporary runner caches and linked local checkouts alone.

- **Homebrew, npm, pnpm, Yarn Classic, Bun, uv, pipx, Cargo, Go and Composer** cover global packages, tools and Homebrew casks.
- **Volta** checks default packages through npm. Project pins and Node runtimes are excluded.
- **pip** prefers `pip3`, falls back to `pip` and requires `pip inspect` support. Only explicitly requested, index-installed user packages are eligible. Editable, URL, Git, dependency and system installs are excluded. Evergreen never overrides Python’s externally managed environment protection.
- **RubyGems** uses the active Ruby’s user directory and excludes default gems. **LuaRocks** uses the local `~/.luarocks` tree and excludes namespaced rocks.
- **mise** checks single active global tools from user configuration with `--global`. It respects version requests and keeps the previous installation. Use a mise version supporting global checks and `--no-prune`.
- **.NET** uses an SDK with `dotnet package search` to match global tool IDs. To keep private package names off other feeds, checks require a single enabled NuGet source. **GitHub CLI** uses the extension manager’s dry run and updates individual repository-backed extensions.
- **MacPorts** compares active ports against the local ports index. Refresh the index and install updates in Terminal. Evergreen never elevates privileges to upgrade ports.
