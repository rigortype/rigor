# pi-harness contracts

Stub I/O shapes for ADR-115 roles. Keep shapes small; expand only when
a real architect→lane run proves a field is load-bearing.

## Architect → lane

```text
LaneInput:
  issue:           #<n> | URL
  acceptance:      [checkable bullet, ...]
  touch:           [path glob / file, ...]   # likely bounds
  must_not:        [constraint, ...]
  worktree:        path | branch name
  model_band:      flash-class   # opendesign/deepseek-v4.1-flash
```

```text
LaneOutput:
  head_sha:        <40-hex>
  status:          "lane done" | "blocked"
  notes:           optional short blocker / deferral
```

Lane stops after push. It does **not** return CI status.

## Orchestrator ↔ CI

```text
CiWatchInput:
  pr:              #<n> | URL
  head_sha:        <40-hex>   # expected tip
  poll:            external | in-session   # prefer external until approved waits work
```

```text
CiWatchOutput:
  verdict:         "CI green" | "CI red" | "CI stalled" | "light run"   # a Draft whose light jobs passed
  head_sha:        <40-hex>
  failing_jobs:    [name, ...]   # when red, a Draft's light job included
  light_jobs:      [name: result, ...]   # when "light run"
```

## Reviewer

The report shape is [`rigor-reviewer`](../../../.claude/skills/rigor-reviewer/SKILL.md) § Report,
read from `origin/master`.

```text
ReviewInput:
  pr:              #<n> | URL
  acceptance:      [checkable bullet, ...]
```

```text
ReviewOutput:
  report:          <the fixed report of `.claude/skills/rigor-reviewer/SKILL.md` § Report, verbatim:
                    the parsed `Severe N | Moderate N | Minor N | Nit N` line, the verdict line with
                    the head SHA, `Severe remaining`, and each finding with its severity, its failure
                    scenario, introduced-or-pre-existing, and its repro>
  verdict:         "Approved" | "Needs fix"   # Approved only with `Severe remaining: no`;
                                              # a non-severe finding may still be `Needs fix`
                   | "Blocked — need human"   # alone, with the reason and no report: the pass
                                              # could not run commands, so nothing was reviewed
  pr_body_draft:   |                # required with `Approved`
    …
  pr_comment_drafts:                # required with `Approved` (may be [])
    - where: "PR conversation" | "file:path:line"
      body:  "…"
```

`checklist` is gone: a finding's severity and its repro are what the next step needs, and a flat
checklist carried neither. One report shape means a review run here can be landed by a coordinator
reading the same fields, and a review run under Claude Code can be landed by this harness.

### Review record

The orchestrator posts each report as a PR comment of its own, `report` included, and never posts
one for a pass that did not run. These lines open it, each exactly once in the comment and in this
form, since `scripts/check-approvals.rb` parses them:

```text
This comment was written by an AI agent (<model>).

Review report <k> (head <the 40-character SHA the report names>)
Reviewer: <the model id the pass ran on: xai/grok-4.6 | acp/muse-wonder | acp/muse-spark | …>
Severe N | Moderate N | Minor N | Nit N
Severe remaining: yes | no
Verdict: Approved | Needs fix
```

Copy the head, the counts and the verdict from the report, and do not repeat the counts or
`Severe remaining` lines in the findings below them. `<k>` counts every report on the PR
(`docs/agents/contribution-flow.md` § "Landing a pull request" step 5), so a co-primary round posts two.

## Interactive queues (QueueTurn)

Used by `/queue-release` and `/queue-survey` (skills `rigor-queue-release`,
`rigor-queue-survey`). Multi-turn; one unit per user go.

```text
QueueTurnInput:
  mode:            release | survey
  goal:            restated goal + constraints
  target_version:  vX.Y.Z?          # release context only — NOT release auth
  survey_root:     path?            # survey mode; default ~/repo/ruby/rigor-survey
  backlog:         [QueueItem, ...] # ranked; with gh / survey evidence
  user_command:    next | do #<n> | skip | stop | (JA equivalents)
```

```text
QueueItem:
  id:              #<issue> | survey-hole:<path> | …
  rank:            int
  evidence:        gh URL | survey path | short note
  why_now:         one-line merge / coverage value
```

```text
QueueTurnOutput:
  proposed_unit:   exactly one QueueItem (or none if empty/stopped)
  lane_input:      LaneInput?       # when handing off to run-role.sh lane
  status_line:     "Queue: N remaining | Next candidate: … | say next/stop"
  finish:          optional — "Queue clear for context cut — one /rigor-release-prep away"
                   | "Survey holes cleared for now"
                   | "Queue paused — resume with pi -c then /queue-…"
                   | "Blocked — need human"
```

### Queue hard rules (encode in skills)

- Release goal / `target_version` is **not** authorization to cut a release
  (no changelog seal, VERSION bump, `release/x.y.z`, or `/rigor-release-prep`
  unless explicitly invoked).
- Survey measuring targets need **disjoint** checkouts across agents.
- Shared non-goals above still apply.

## Shared non-goals (encode in every lane/orchestrator prompt)

- No full-suite `make verify` / `make check` on the host (`make verify-changed` only; AGENTS.md § Validation)
- Lanes do not own long CI watchers
- Issues are the backlog (ADR-98)
