---
name: verify
description: Verify changed Evergreen behavior at the native app or packaged CLI entry point using isolated dev bundles and fixtures; report evidence and distinguish skipped checks.
---

# Verify Evergreen

1. Identify the changed user behavior and acceptance criteria. Record base revision, OS, Xcode and the relevant before/after metric if applicable.
2. For Swift changes run `swift test --package-path app`. For packaging/CLI changes also read [Package Evergreen](../../../plugins/evergreen-maintenance/skills/package-evergreen/SKILL.md) and build the **development** bundle with `./scripts/build-app.sh`. Record the exact executable/bundle path; use its CLI with disposable config and state and an empty environment as documented. Do not replace the installed app.
3. For changed UI, follow [Verify Evergreen UI](../../../plugins/evergreen-macos-qa/skills/verify-evergreen-ui/SKILL.md). Use isolated dev preferences/config/state and disposable fixture apps. Test the actual window/menu action, not only a screenshot. Never confirm an update of an actual app, package or OS; avoid enabling background scheduling or login-item registration on the user's active account.
4. For updater, scheduling and relaunch changes, follow [Verify Evergreen updaters](../../../plugins/evergreen-maintenance/skills/verify-evergreen-updaters/SKILL.md). Choose read-only or explicitly disposable fixture checks; ensure the test ran rather than skipped. Never run live installs, force-quit, bypass trust or enable real telemetry for QA.
5. Commit gate: check `git diff --check`, verify the actual user-facing path, record commands, observed results, artifact identity, and any missing graphical/native coverage. Documentation-only changes require path/link and diff verification only.
