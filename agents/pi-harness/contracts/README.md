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

As each report returns, before any fix or landing, the orchestrator posts it as a PR comment of its
own. A pass that did not run gets none. `scripts/check-approvals.rb` reads these comments before a
Muse Spark landing:

```text
This comment was written by an AI agent (<model>).

Review report <k> (head <the 40-character SHA the report names>)
Reviewer: <the model id the pass ran on: xai/grok-4.6 | acp/muse-wonder | acp/muse-spark | …>

<the fixed report, verbatim: its counts, `Verdict (head <sha>)` and `Severe remaining` lines included>

Verdict: Approved | Needs fix
```

- Every line in the comment that looks like one of these fields has to parse and agree with the
  others. A comment that looks like a report and is not a clear record stops the landing, so quote
  no other report's counts or verdict in it.
- In any other PR comment, start no line with `Review report` and put in no counts, `Severe remaining`
  or verdict line.
- Correct a record's form when the check cannot read it, and only to match the report it carries.
- The comment is public. Before posting it, or a reviewer's PR body or comment draft, search the text
  for your home directory's path and for this machine's user name, links, commands and output included.
  Shorten a repository file to its path from the repository root, start any other path under the home
  directory with `~`, and write `USER` for a user name left in a path. That is the one change a verbatim
  report may get. Say so on the disclosure line: `This comment was written by an AI agent (<model>);
  local paths were shortened.`
- `<k>` counts every report on the PR (`docs/agents/contribution-flow.md` § "Landing a pull request"
  step 5), so a co-primary round posts two.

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
