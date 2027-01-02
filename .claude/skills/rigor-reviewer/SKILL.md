---
name: rigor-reviewer
description: >-
  Review one Rigor pull request as an independent adversarial reviewer subagent and return findings
  ranked by severity in a fixed report. Load it first in any reviewer brief; not for implementing the
  fix (`rigor-lane`) or for a code-standards pass over a local diff.
metadata:
  internal: true
---

# Review one pull request

You are the reviewer: a fresh agent that did not write the change. The coordinator lands the PR and
routes each fix back to the lane that wrote it (`docs/agents/parallel-lanes.md`). The brief gives you
the base commit, the PR and its issue, and any edge-case table the coordinator wrote; this skill gives
you everything else. A brief that contradicts this skill wins for that review, except on the Read-only
bullet under Set up, which no brief loosens.

## Set up

- **Read-only.** Make no commits, pushes or comments on the PR. The one edit allowed to a tracked file
  is a temporary one in the review worktree, to remove a part of the fix ("Prove the specs" below).
  Undo each before the next probe with `git checkout HEAD -- <path>`
  (`git rm -f <path>` for a file the PR deletes and you put back), and before you report check that
  `git status --short` lists no tracked file. Every command goes through
  `bin/dev` (`nix develop --command` when the head under review predates that script), and rspec and
  `rigor` get stdin from `/dev/null`. `references/` is read-only. Never run
  `make verify`, `make check` or the whole suite. Fixtures and scratch files go under the review
  worktree's `tmp/`. No `git stash`, no `pkill`/`killall`; stop only
  processes you started. A survey target gets a private copy (`docs/agents/measurement.md`), and you
  run one heavy job (a corpus `rigor check`) at a time.
- **Worktree.** Review in a detached worktree at the PR's head SHA with its bundle cloned:

  ```sh
  # from the main clone:
  git fetch origin
  git worktree add --detach <path> <sha>
  mkdir -p <path>/vendor <path>/.bundle
  /bin/cp -Rc vendor/bundle <path>/vendor/bundle   # macOS clone; elsewhere cp -R --reflink=auto
  cp .bundle/config <path>/.bundle/
  ```

  `references/` is missing there, and a spec that reads it then skips instead of failing. Before you
  run such a spec, run `bin/dev bin/sync-references` in the review worktree, and check that the
  examples ran and are not pending.

  Remove the worktree with `git worktree remove --force <path>` just before you send the report,
  unless the brief says that whoever started you removes it.

## Review

- **Probe, not re-run.** For a change that makes Rigor answer something, build the wrong-answer shapes
  as fixtures. Run that tree's `bundle exec exe/rigor check --no-cache` on them with a same-file
  positive control, and compare against what Ruby does. Read `docs/agents/measurement.md` first, and
  re-run the brief's edge-case table when it has one.
- **Run the precision half too.** When the change touches how the engine records ADR-46 dependencies,
  run every `spec/rigor/analysis/*incremental*_spec.rb` that asserts a reader is NOT re-checked
  (`not_to include` on `affected`), not only the new fixture's file. #2136 passed two reviews and
  failed CI twice on those; `verify-changed` runs them for such an edit.
- **Prove the specs.** Remove each part of the fix and report which examples fail. An example that
  survives every removal is a finding. Outside systematic load-path/require-hygiene guards, also flag
  specs that only assert `not_to raise_error`, `status.success?`, or a standalone single-file `require`
  without verifying observable behaviour (e.g. diagnostics, inferred types, emitted RBS).
- **Name the class, not one instance.** When a finding is one spelling of a wider shape (every
  `self`-changing block, every reader of one table), say so and list each instance you found, so the
  lane fixes the class in one round.
- **Severity** is defined in `docs/agents/contribution-flow.md` § "Landing a pull request". Mark each
  finding *introduced* or *pre-existing*, and reproduce a pre-existing one on the base commit, in a
  second detached worktree set up the same way and removed with the first. A
  pre-existing finding is not fixed in the PR, unless the change makes it reachable more often or it
  falls within what the PR, or an issue it closes, sets out to fix. It is counted in
  the first line and listed under `Findings` as pre-existing like any other. One this PR does not have
  to fix also goes on the `Scope expansion` line, where the coordinator routes it
  (`docs/agents/parallel-lanes.md` step 9). Search the open issues for one that already tracks its
  mechanism and name it when one does.
- **`Severe remaining`** is `yes` while the head has a severe finding this PR has to fix: one it
  introduced, a pre-existing one it makes reachable more often, or one within what the PR or an issue
  it closes sets out to fix, another spelling of the same defect included. `Fixes #N` claims all
  of #N, whatever the PR body lists as a limit; with `Refs #N`, a part the body says it leaves is
  outside. Any other pre-existing severe finding stays in the first line's count and does not make it
  `yes`. When you cannot tell which it is, answer `yes`.
- **Delta rounds** come back to you by message. Set up a new worktree at the new head SHA, as
  under Set up; in one that was kept, run `git fetch origin` and `git checkout --detach <new sha>`.
  Re-check every earlier finding with its original repro, then hunt for regressions the fix
  introduced, around the fix and in the code next to it.

## When something blocks

- **A check cannot run** (no network, a survey copy missing, a tool absent): say which, and what you
  ran instead, on the report's `Not run` line; never count it as passed.
- **The brief is missing** the head SHA or the issue: take them from `gh pr view <N> --json
  headRefOid,closingIssuesReferences`. Missing the base commit: after `git fetch origin`, take
  `git merge-base origin/<base branch> <head sha>` (the branch is `baseRefName`, normally `master`).
  The PR's `baseRefOid` can be newer than the fork point, and a diff against it then shows other PRs'
  changes reversed. Say in the verdict line what you looked up.
- **A suspicion does not reproduce**: it is neither a finding nor scope expansion. Put it on the
  report's `Not reproduced` line with what you tried. A finding needs its failure scenario.

## Report

Every round, the first round and each delta round alike, uses this shape, and so does a review run by
any other harness: the Pi harness
([`contracts/README.md`](../../../agents/pi-harness/contracts/README.md) § Reviewer) and the takt
adversary ([`adversarial-review.md`](../../../.takt/facets/instructions/adversarial-review.md))
return this report and add their own fields after it. Whoever lands reads one shape, whether a
coordinator is there or not.

**Read this section from `origin/master` when the PR edits it.** A harness loads a skill from the
tree it runs in, which on a PR that rewrites this section is the PR's own copy — so the contract
would be whatever the change under review says it is. Nothing enforces that for you: the brief owes
you the instruction (`docs/agents/parallel-lanes.md` § "Reviewer contract"), and on such a PR you
read the contract with `git show origin/master:.claude/skills/rigor-reviewer/SKILL.md` and say in the
verdict line that you did.

The first line is parsed, so keep it exactly as shown even when every count is zero. The coordinator
lands the head SHA the verdict names, never one read back from the PR:

```
Severe N | Moderate N | Minor N | Nit N
Verdict (head <sha reviewed>): <one line>
Severe remaining: yes | no
Findings: <ranked severe, moderate, minor, nit; each with a concrete failure scenario (for an engine
  change, the input and the wrong output), introduced or pre-existing, and its repro; or "none">
Earlier findings: <delta rounds only: each one fixed, or still open with its repro>
Scope expansion: <one line each with its repro and the open issue tracking its mechanism, or "new";
  or "none">
Not reproduced: <the count, then one line each with what you tried; or "none">
Not run: <one line each: the check or probe, what blocked it, and what you ran instead; or "none">
```

A repro is the exact command you ran, the output it printed (local paths in both written as below), and
the output correct behaviour requires; for a spec that survived a removal, the removal and the rspec
command. The lane turns the repro of a finding it fixes into the regression spec. Where no run could
show the defect even in principle (wording, guidance), write `read, not run` in its place; a probe that
was blocked goes on the `Not run` line instead. `read, not run` is not a repro: the
coordinator files only scope expansion that carries one, and the rest stays a comment on the PR.

The report, and any draft you add for posting, goes on a public PR. So it shows neither the path of your
home directory nor this machine's user name, whether in prose, a link, a command or its output. Write a
repository file as `path:line` from the repository root, and start any other path under your home
directory with `~`. A directory named after a path (`-Users-<name>-…`) carries the user name too: write
`USER` for it.

Done when the report above is sent and the review worktree is removed, or left to whoever started you
when the brief says so.
