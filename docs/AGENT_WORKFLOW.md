# Agent workflow and maintenance

Use one accountable lead for a scoped outcome; independent reviewers may inspect the exact diff and evidence. Use isolated worktrees from current main, cap parallel coding tasks across projects at 3–5 based on memory, and serialize expensive macOS builds. Do not let multiple agents integrate the same branch. Re-fetch and re-review the combined diff before an authorized fast-forward push.

## Maintenance recipes

Run as separately scheduled, bounded tasks or invoke on demand. Start read-only; use a clean isolated candidate for justified edits. Limit a run to one concrete improvement and a defined time/test budget. No schedule authorizes a distribution release, live updater action, external communication or security change.

| Routine | Evidence and acceptance criterion |
|---|---|
| Weekly dependency and CI health | Inspect existing Dependabot and CI results; identify actual failing or vulnerable versions and compare exact checks. GitHub Actions Dependabot updates to release.yml can trigger a release on main; use only the existing reviewed merge guard for eligible workflow updates. Treat Swift dependencies separately. Never dispatch publishing or override a blocked guard. |
| Weekly flaky tests | Identify repeated historical failures; reproduce the affected suite multiple times using the same command, OS and fixture. Fix only a reproduced cause and compare failure counts without retries hiding errors. |
| Weekly robustness | Exercise malformed config/state, edge-case updater results and scheduling race cases using existing disposable fixtures. Add deterministic regression tests for a demonstrated issue. |
| Monthly simplification and docs drift | Compare current CLI/GUI contracts and actual source; remove proven dead code or duplication while preserving behavior. Validate referenced paths and examples. |
| Monthly performance baseline | Compare median and tail time to actionable results or fixture lifecycle, or CI duration and artifact size, over comparable runs. Keep measurements and scope; don't change release/security semantics to meet a target. |

Use the [verify](../.agents/skills/verify/SKILL.md), [review](../.agents/skills/review/SKILL.md), [simplify](../.agents/skills/simplify/SKILL.md), and [release](../.agents/skills/release/SKILL.md) skills. Record exact commit, commands, results, artifact path/identity and skipped checks. Only report material improvement, actionable failure or needed decision; avoid unchanged routine notifications.
