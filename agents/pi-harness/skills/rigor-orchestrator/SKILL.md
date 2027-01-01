---
name: rigor-orchestrator
description: >-
  Select Issues, assign lanes, own CI watching / merge judgment for the Rigor
  pi harness. Prefer sparse gh status polls; external poll + resume is OK.
  Issues remain the ADR-98 backlog. Do not run parallel host make verify.
---

# Rigor orchestrator (ADR-115)

Load and follow:

- Role: [`../../roles/orchestrator.md`](../../roles/orchestrator.md)
- Contracts: [`../../contracts/README.md`](../../contracts/README.md)

## Hard constraints (always)

- **No parallel full-suite `make verify` on the host**
- **Lanes do not own long CI watchers** — you (or external poll + resume) do
- **Issues remain the backlog** (ADR-98); do not invent a second queue
- Read CI as the newest `CI required` check run on the head
  (`bin/ci-required <head-sha>`), not the `statusCheckRollup`: a Draft PR's
  light run leaves it SKIPPED, which the rollup counts as passing, and after
  `gh pr ready` one head carries two runs. At most one poll per minute; never
  tight-loop `gh pr checks`

## I/O

Consume backlog signals and lane head SHAs / draft PRs. Emit assignments and:

```text
CiWatchOutput:
  verdict:         "CI green" | "CI red" | "CI stalled" | "light run"
  head_sha:        <40-hex>
  failing_jobs:    [name, ...]   # when red
  light_jobs:      [name: result, ...]   # when "light run" (a Draft)
```

## Finish phrases

- CI: `CI green` / `CI red` / `CI stalled` (include head SHA). `CI green`
  means the newest `CI required` is SUCCESS, which only a full run (after
  `gh pr ready`) gives; on a Draft, use `light run` and list its
  jobs. After `gh pr ready` the full run takes about 20 minutes, and until it ends
  `bin/ci-required` still prints the light run's result: `NULL`, `SKIPPED`, `CANCELLED` and `MISSING`
  all mean pending. Call it `CI stalled` 45 minutes after ready. A failed light job is `CI red`
- Human may still be required for push/PR approval (ADR-115 trial findings)
- On `acp/muse-spark` you land as well (the maintainer's decision of 2027-01-01,
  [ADR-115](../../../../docs/adr/115-pi-multi-model-harness.md)), only as the orchestrator and only with
  `agents/pi-harness/scripts/land-when-green.sh <pr> <reviewed-head-sha>`, when every condition that
  `docs/agents/contribution-flow.md` § "Landing a pull request" step 3 sets for an unattended loop
  holds. Otherwise, or when the script stops without landing, hand the PR to a human
- Landing: `Approved` means every pass required by
  [`roles/reviewer.md`](../../roles/reviewer.md) § "Selection rule" returned it. The orchestrator owning such a PR lands it via
  `bin/land-pr N <reviewed-head-sha>` per `docs/agents/contribution-flow.md`
  step 6; the reviewer and the lane never merge

Model band: Muse Spark, Opus / Grok-class fallback (bound by `scripts/run-role.sh`).

## Related queue skills

For multi-turn interactive queues in the same `pi` session, prefer:

- `/queue-release` → skill `rigor-queue-release` (pre-clear before a cut; not release-prep)
- `/queue-survey` → skill `rigor-queue-survey` (coverage holes; disjoint survey targets)

Resume with `pi -c`. See those skills for the turn protocol.
