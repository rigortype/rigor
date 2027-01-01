---
name: rigor-queue-release
description: >-
  Rank and clear merge-worthy Issues before a Rigor cut, one unit per turn,
  in an interactive pi session (/queue-release). USE FOR: 「リリース前に対処」,
  "before vX.Y.Z", release pre-clear, merge blockers before cut, next/skip/stop
  queue, spawn parallel rigor-lane subagents. DO NOT USE FOR: cutting a release,
  /rigor-release-prep, VERSION bump, sealing CHANGELOG, opening release/x.y.z,
  or survey coverage holes (use rigor-queue-survey).
---

# Rigor queue — release pre-clear

Orchestrator-led, multi-turn, **in-session** queue. Primary entry: user runs
`pi` in the Rigor repo (packages in `.pi/settings.json`) then `/queue-release`
or `/skill:rigor-queue-release`. Same project session continues with `pi -c`.

Not a one-shot architect→lane.

See also: [`../../roles/orchestrator.md`](../../roles/orchestrator.md),
[`../../contracts/README.md`](../../contracts/README.md) (QueueTurn),
project agents under `.pi/agents/` (`rigor-lane`, `rigor-reviewer`).

Requires project package `npm:pi-subagents` (listed in `.pi/settings.json`).

## Hard rules (always)

- On an `acp/muse-*` model, run commands with `mcp__pi.bash`: it is the Pi shell and is
  allowed, although Muse reports its own shell as disabled.
- A release **goal** / milestone / `vX.Y.Z` wording is **NOT** authorization to
  cut a release. Never seal changelog, bump `VERSION` / `lib/rigor/version.rb`,
  open `release/x.y.z`, or run `/rigor-release-prep` unless the user
  **explicitly** invoked release-prep.
- When the queue is clear enough, say the cut is one `/rigor-release-prep`
  away — do not start it.
- Lanes: push head SHA and stop; **this parent** owns CI. No parallel host
  `make verify`. Issues = backlog (ADR-98).
- GitHub API: sparse CI polls, ≤1/min/PR: `bin/ci-required <head-sha>` after `gh pr ready`, the light
  run's own jobs on a Draft; never the `statusCheckRollup`, which counts a Draft's SKIPPED
  `CI required` as passing.
- Never mutate release metadata in this queue.
- Managed worktree fanout needs a **clean** source checkout (excluding
  `.pi/subagents/` runtime state). Do not auto-merge worktree patches into
  master without a human.

## Turn protocol (in this same session)

Every turn:

1. **Restate** queue goal + constraints (target version as *context*;
   non-authorization rule).
2. **Show ranked backlog** (open Issues) with evidence (`gh issue list` /
   `gh issue view`). Rank: bugs/blockers > tidy before that cut.
3. Propose **exactly one** next unit of work (unless the user asked for a
   parallel batch — see spawn below).
4. **Wait** for user: `next` / `do #N` / `skip` / `stop`
   (JA: `次` / `やる #N` / `スキップ` / `止めて` / `ストップ`).
   Also accept `spawn` / `spawn N` / `全部やれ` / `parallel` for fanout.
5. **On go — prefer pi-subagents spawn** (do **not** tell the user to open
   another terminal for `run-role.sh` when the package is available):

   **Caveat (docs):** managed `worktree: true` is documented for
   `workflowScript` children (`runs.run` / `runs.all`), not as a reliable
   direct `{ agent, task }` knob. Prefer the workflowScript patterns below.

   **Single lane** (`next` / `do #N`):

   ```text
   subagent({
     async: true,
     worktree: true,
     workflowScript: `
       return runs.run("lane", {
         agent: "rigor-lane",
         task: args.task,
         worktree: true
       })
     `,
     args: { task: "<LaneInput text>" }
   })
   ```

   Optional: pass `model: "opendesign/deepseek-v4.1-flash"` (or another resolved Flash-class id)
   on the outer call / child if the agent frontmatter model does not resolve
   for the user's providers. Pin via `MODEL=` / `subagents.agentOverrides`
   when unsure.

   **Parallel batch** (`spawn N` / `全部やれ` / `parallel`): one top-level
   async workflow that fans out disjoint units:

   ```text
   subagent({
     async: true,
     worktree: true,
     workflowScript: `
       return runs.all([
         { key: "i1", agent: "rigor-lane", task: args.t1, worktree: true },
         { key: "i2", agent: "rigor-lane", task: args.t2, worktree: true }
       ])
     `,
     args: { t1: "<LaneInput #1>", t2: "<LaneInput #2>" }
   })
   ```

   **Fallback** if `pi-subagents` / `subagent` is unavailable: produce
   `LaneInput` and tell the user to run
   `./agents/pi-harness/scripts/run-role.sh lane` (separate terminal).

6. **After children return:** collect head SHAs and handoff manifests
   (`artifactPaths` / handoff JSON). Parent owns CI via sparse polls — do
   **not** let children CI-watch or sleep-loop. Refresh queue, print
   `Queue: N remaining | Next candidate: … | say next/stop`.
7. Stay in this session — do not require a wrapper restart. Resume later with
   `pi -c` in the same project.


## Shared lane traps (feed into LaneInput / spawn)

From `docs/notes/20260921-queue-release-lane-experience.md`:

- Pin Flash registry id on spawn (`opendesign/deepseek-v4.1-flash`, else
  `opencode-go/deepseek-v4.1-flash` or current).
- Child ~30m is enough for code, **not** for dual-project corpus `check` twice —
  tell lanes to skip full corpus; collect counts in PR body / residual, or run
  measurement out-of-band.
- Remind `--body-file` for any `gh pr/issue create` (parent and children).
- Worktree bundle: main `vendor/bundle` via untracked `.bundle/config`.
- Prefer change-named PR branches; changelog after PR number.

## Approved gate

After the light CI on a draft PR is green (change detection plus `lint` or
`docs-check`; the full run comes at `gh pr ready`, after review):

1. **Default:** spawn co-primaries `rigor-reviewer-grok` (`thinking: xhigh`) and
   `rigor-reviewer-muse` (`acp/muse-wonder`; pass `model: "acp/muse-spark"` on a standard-tier PR,
   [`parallel-lanes.md`](../../../../docs/agents/parallel-lanes.md) § "Reviewer contract").
   Both must `Approved`. Any `Needs fix` goes back to the lane, within the
   round and report limits of `docs/agents/contribution-flow.md` § "Landing a pull request" steps 3–5
   (post each report's counts as a PR comment there); when a pass could not run, follow
   [`roles/reviewer.md`](../../roles/reviewer.md) § "Selection rule".
2. **Complex implementation:** also spawn `rigor-reviewer-opus` (`thinking: high`);
   all three must `Approved`.
3. **Complex design:** also spawn `rigor-reviewer` (Fable:medium), never in place of the co-primaries — reserve for
   architecture / API / inference-shape; do not use on routine tidies.
4. On `Approved`, require `pr_body_draft` + `pr_comment_drafts` from each
   reviewer. Merge them, checked against the diff, and apply / post them (or hand to human) before treating the
   PR as merge-ready — Approved without matching PR text is incomplete.

The reviewer never merges. The orchestrator that owns the PR lands it after
`Approved`, under `docs/agents/contribution-flow.md` § "Landing a pull
request", step 6 (`gh pr ready`, then `bin/land-pr N <reviewed-head-sha>`);
anything that section holds as Draft waits for a human.

On `acp/muse-spark` this parent lands as well (the maintainer's decision of 2027-01-01,
[ADR-115](../../../../docs/adr/115-pi-multi-model-harness.md)), only with
`agents/pi-harness/scripts/land-when-green.sh <pr> <reviewed-head-sha>`, when every condition that
step 3 of that section sets for an unattended loop holds. Otherwise, or when the script stops without
landing, hand the PR to a human.

## When to call architect / lane vs stay here

| Stay in this session | Hand off |
| --- | --- |
| Ranking, triage, evidence, proposing next unit | Architect: only if a unit needs a fresh LaneInput |
| Waiting on next/skip/stop / spawn | Lane: prefer `subagent` → `rigor-lane` + managed worktree; fallback `run-role.sh lane` |
| Sparse CI verdict after a lane push | — |
| Light CI green on a draft PR | Co-primary `rigor-reviewer-grok` + `rigor-reviewer-muse`; +Opus if complex; Fable only for complex design |

## Finish phrases

- After proposing: wait (no terminal finish until stop or empty).
- Queue clear / stop with cut appropriate:
  `Queue clear for context cut — one /rigor-release-prep away`
- Blocked: `Blocked — need human`
- User stop: `Queue paused — resume with pi -c then /queue-release`

## Non-goals

- Not a release cut; not `/rigor-release-prep`
- Not sealing changelog or bumping version files
- Not opening `release/x.y.z`
- Not parallel host `make verify` or long CI sleep loops
- Not a second backlog outside Issues (ADR-98)
- Not auto-merging managed worktree patches without a human
