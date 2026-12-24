---
name: review
description: Independently review Evergreen changes and test evidence for regressions, privacy, updater safety, and release impact.
---

# Review Evergreen

Review the diff against the exact base revision, user goal, [product principles](../../../docs/PRODUCT.md), [security boundaries](../../../docs/SECURITY.md), and [architecture](../../../docs/architecture.md). Check UI/CLI consistency, scheduling and concurrency, updater scope, signatures, primary-process verification, failure reporting, OS compatibility, and real test evidence. Prioritize reproducible defects over stylistic preferences. Verify whether any changed path triggers release according to the [release workflow](../../../.github/workflows/release.yml). Report file/line, severity, impact and reproduction; distinguish speculation from a failure. Do not edit, approve or publish as part of the review role.
