---
name: simplify
description: Remove unnecessary complexity in a bounded Evergreen change without compromising updater safety, existing contracts or UI clarity.
---

# Simplify Evergreen

Identify a concrete user or maintenance cost, measure it, and look first for existing shared EvergreenKit behavior, repeated view logic, and obsolete paths proven unused. Keep native UI and bundled CLI on the same engine. Retain platform availability guards, config/report compatibility, updater signatures, security gates, and fixture coverage. Do not delete safety checks, skip tests, or broaden permissions for speed. Measure on the same fixture and machine; use [verify](../verify/SKILL.md) and obtain an independent [review](../review/SKILL.md) before integrating. Stop when the acceptance metric is achieved or when evidence no longer supports the cleanup.
