---
name: release
description: Prepare and verify Evergreen package and assess exact push-triggered release impact without publishing outside authorized scope.
---

# Release Evergreen

Read [Package Evergreen](../../../plugins/evergreen-maintenance/skills/package-evergreen/SKILL.md) and the actual [release workflow](../../../.github/workflows/release.yml). A main push touching app, examples, scripts, VERSION or workflows triggers the distribution workflow; do not assume all test-only changes are exempt. Check current path filters rather than relying on this summary. Documentation/agent guidance outside those paths does not trigger the current workflow. On a publishing run, [release-version](../../../scripts/release-version) chooses the next version from commits since the latest stable tag: conventional breaking-change markers (a typed subject with `!:`, or a `BREAKING CHANGE:` / `BREAKING-CHANGE:` line) bump major, `feat:` or `feat(scope):` bump minor, otherwise patch. The initial release uses VERSION; an already released HEAD returns no version. The workflow creates the tag rather than taking a manually pushed tag as a publish trigger.

1. Pin the intended commit and review its diff and status. Run applicable verification before pushing; no hook bypass, force push, manual version/tag edits, or unrelated changes.
2. For local QA build only the dev artifact; verify bundled CLI, signature and architecture. Verify release ZIP and stapled notarization only for an authorized distribution operation with existing configured signing credentials.
3. Obtain explicit authorization for a public release or release-triggering changes outside the already authorized release scope. Until then leave the verified candidate local. Never change the installed production app as a verification step.
4. After an authorized push/publish, check the remote exact SHA and associated workflow/artifact status. Report separately: build, signing, notarization, and actual published asset. Never claim a release succeeded from a passing build alone.
