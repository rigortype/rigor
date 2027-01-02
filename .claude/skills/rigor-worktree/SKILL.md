---
name: rigor-worktree
description: >-
  Create an isolated Rigor worktree with its copy-on-write gem bundle, in place of `gw` or a bare
  `git worktree add`, which leave the bundle out. Use for parallel work, a subagent checkout, or a
  dependency-bump branch; not for ordinary branch work that needs no isolation.
metadata:
  internal: true
---

# Create a worktree with its bundle in place

A worktree is the isolation boundary for parallel work: a lib-editing
agent gets its own tree so the `exe/rigor` another agent invokes is not
the code being rewritten under it, and a branch with its own
`Gemfile.lock` can `bundle install` without touching anyone else.

```sh
bin/dev bin/rigor-worktree [--with-references] [--with-tools] <branch> [start-point]
```

- `<branch>` — an existing branch is checked out; a new name is created
  from `<start-point>` (default `origin/master`).
- The worktree lands at `$RIGOR_WT_ROOT/<slug>`, default
  `<main>/../rigor-wt/<slug>` (`~/repo/ruby/rigor-wt/<slug>` in the usual
  layout). `<slug>` is the branch with a leading `codex/` stripped and
  `/` → `-`.

The script runs `git worktree add`, then populates the bundle:

- `vendor/bundle` (~126M, ~9800 files) is **copy-on-write cloned** from
  the main clone — `cp -Rc` / `clonefile(2)` on APFS, a reflink on
  btrfs/xfs, a plain copy elsewhere. A few seconds, near-zero disk until
  blocks diverge, and the copy is **writable and isolated**.
- `.bundle/config` is copied (`BUNDLE_PATH: "vendor/bundle"`, a relative
  path — it only resolves because the real `vendor/bundle` is now
  in-tree).

No `.git/info/exclude` entry is needed: the real `vendor/bundle/`
directory matches the stock `.gitignore` `/vendor/bundle/`, so
`git status` stays clean.

**A detached checkout at a commit**, such as a PR's head SHA for a review, is not something the
script makes: it always checks out or creates a branch. Use the commands in
[`rigor-reviewer`](../rigor-reviewer/SKILL.md) § "Set up", which clone the bundle by hand.

The main clone must have a populated `vendor/bundle` first — the script
refuses otherwise. Run `make setup` there once if needed.

## The worktree-only gotchas the script can't hide

**`references/` is NOT populated in a worktree.** It is git-ignored, so
each checkout has its own. A spec that reads it
(`spec/docs/c_effects_raises_gate_spec.rb` is the clear one) then
**`skip`s — not fails — silently**, and a worker believes its gate ran
when only the fixture arm did; the builtin-catalog extraction fails.
Pass `--with-references`, or run `bin/sync-references` inside the
worktree later: both fetch the pinned CRuby files (seconds, needs the
network) and exit non-zero if one is missing. The checkout is
**read-only**.

Verify a reference-reading gate actually **executed** (not `pending` /
`skipped`) before believing it.

**`.git` is shared across all worktrees.**

- **Never `git stash`** in a worktree — the stash stack is per-repo, so a
  `stash`/`pop` can pop another session's WIP into your tree. Take
  baselines with `git checkout <sha> -- <path>` … `git checkout HEAD --
  <path>`, and **commit before any baseline swap**.

**Push PR branches with `bin/dev bin/lane-push` (except
workflows that must not auto-rebase onto `origin/master`, such as
`release/**` and `bench-corpus-*` in `rigor-release-prep`); elsewhere,
use an explicit refspec and never `-u`.** For a PR branch, `bin/lane-push`
rebases onto a freshly fetched `origin/master`, runs `bin/verify-changed
</dev/null`, and pushes `HEAD:refs/heads/<branch>` (with
`--force-with-lease` on updates). For manual pushes, a worktree branch
created from `master` can carry `branch.<name>.merge = refs/heads/master`
(autoSetupMerge), and on a host whose `push.default` is `tracking` (or
`upstream`), `git push -u origin <branch>` resolves the destination through the
upstream config and lands the branch's commits on **remote `master`**
directly, bypassing the PR flow. For manual pushes, push as
`git push origin <branch>:refs/heads/<branch>` (which also makes the
`->` mapping visible in the output — read it). If it ever happens, stop
and report it at once with both SHAs. Rewriting `master` is the user's
call; the restore is
`git push --force-with-lease=refs/heads/master:<pushed-sha> origin <prev-sha>:refs/heads/master`.

## `--with-tools`

Also CoW-clones `tool/steep/vendor` and `tool/sorbet/vendor` (each its
own bundle under `tool/*/Gemfile`). Only needed for a branch that runs
`make steep-check` or touches the Sorbet adapter.

If `steep` then dies in `dlopen`, the cloned native extensions were
built against another Ruby in the Nix store. `bundle install` does not
fix it, since the gems are present; `bundle pristine` rebuilds them
from the cached gems (offline, about a minute):
`bin/dev bash -c 'BUNDLE_GEMFILE=tool/steep/Gemfile bundle pristine'`.

## When the branch changes `Gemfile.lock`

Run `bin/dev bundle install` in the worktree. It
re-resolves against the cloned bundle and diverges only the blocks it changes — the main clone and
sibling worktrees are untouched. This is the whole point of cloning
rather than symlinking.

## Staleness

The clone is pinned to the main clone's `vendor/bundle` at creation time.
If `master` later bumps a gem, an existing worktree keeps the old gems
until you run `bin/dev bundle install` in it.

## Running gates in a worktree

The local gate in a worktree is `make verify-changed`, which
`bin/lane-push` runs for you before it pushes; the full suite is
CI's, at `gh pr ready`. When a heavy job must run locally anyway — a
full-suite reproduction, a corpus `rigor check` — run it in the
foreground with a generous timeout, not `run_in_background` (a
backgrounded full run is the known stall, and a detached wait cannot
always be woken) unless it cannot fit, as below, and **one heavy job on the machine at a time**: the
host OOM on record (2026-09-01) struck while a corpus `rigor check` over
eleven survey targets ran alongside four resumed workers. Implementation
parallel, heavy verification serial.

A job longer than the harness's foreground limit (10 minutes for Claude
Code's Bash tool) is split into runs that fit, one after another: spec
directories, or one survey target per run. Only a job that cannot be
split goes to the background, with its output and then its exit status
written to files under the worktree's `tmp/`; delete an older status file
first. Stay in your turn and poll for the status file with short
foreground calls; do not start another heavy job until it is there. Set a
cap on the wait and check on each poll that the job's process is alive.
When it died without a status file, or the cap passes, stop what you
started and report the job as not run.

## Removing a worktree

```sh
git -C <path> status --short    # commit or hand off anything it lists
ls <path>/tmp                   # ignored, so not listed above: copy out what you need
git worktree remove <path>
git worktree prune
```

`git worktree remove` refuses a tree with changes, and one where a
submodule was ever initialised (a worktree from before `references/`
stopped being one). Add `--force` only for the second, or to
discard what `status` listed on purpose; it skips git's own dirty check,
so look first.

The CoW clone's disk is reclaimed with the directory.

## Quick checklist

- `bin/dev bin/rigor-worktree <branch>` — bundle cloned, `.bundle/config` copied,
  `git status` clean.
- Add `--with-references` if any gate this branch runs reads a
  `references/` checkout; otherwise expect silent skips.
- Add `--with-tools` for a Steep / Sorbet branch.
- In the worktree: no `git stash`, commit
  before baseline swaps.
- Gates foreground, split when they outlast its limit; one heavy job at a time.
- `bin/dev bundle install` in the worktree if the branch
  moved `Gemfile.lock`.
