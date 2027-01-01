# Contribution and release flow

Read this only when a task commits, pushes, opens or lands a PR, changes release metadata, or writes
a changelog entry. It is the conditional detail pointed to by `AGENTS.md`.

## Commits and GitHub Markdown

- Use an imperative sentence-case commit subject without Conventional-Commits prefixes. Wrap the
  commit body at about 72 columns and explain why, not the diff.
- Do not wrap paragraphs or list items in GitHub-rendered Markdown: GitHub turns single newlines into
  `<br>`. Tables, headings, and fenced code keep their own lines.
- Version-bump commits use `Bump up version to x.y.z`.
- An issue, PR body or comment an agent writes opens with a one-line note that an AI agent wrote it.
- A PR or issue body says what the change does and why, as a commit message would. It does not
  narrate how the PR was assembled (one PR or a stack, which tool, why a rebase).

## Branches and pull requests

- **Small, uncontroversial docs** — a typo, a one-line fix, a `docs/CURRENT_WORK.md` update — commit
  straight to `master` (a skill takes this path only for a typo-class fix; see
  [`skill-authoring.md`](skill-authoring.md) § "The `waza` review"); CI skips a push whose every file is
  `.md` or another path the Ruby suite never reads (the list is `paths-ignore` in `ci.yml`), so a
  PR here buys nothing but a redundant run.
  **Anything larger** — a multi-point revision, a new document, a reorganization — is a change worth
  reviewing like any other: branch + PR. Touching even one file the suite reads (anything outside `.md` and
  that list) makes it code regardless of size: branch + PR. When unsure which side a change is on, default to a branch — the direct-push
  path is the one that's expensive to undo.
- Name a branch for the change it makes, not the tool that made it: no `claude/`, `codex/`, or other
  tool-identifying prefix. Renaming a branch that already has an open PR is not safe — it can close
  the PR outright — so get the name right at creation instead of fixing it after (recovery:
  § "GitHub and git traps").
- Push a PR branch with `bin/lane-push`: it rebases onto a freshly fetched `origin/master`, reruns
  `verify-changed` on the result, and pushes with an explicit refspec and a lease. By hand, push with
  an explicit refspec, `git push origin HEAD:refs/heads/<branch>`, never `-u`; the
  [`rigor-worktree`](../../.claude/skills/rigor-worktree/SKILL.md) skill says why and how to recover.
  The `master merge queue` ruleset lets the admin repository role bypass it (`bypass_mode: always`),
  so for an admin's account nothing on GitHub stops a push that lands on `master`. The refspec
  fixes the destination, not the source: `git push origin HEAD:refs/heads/master` pushes whatever
  `HEAD` is, and in the shared main clone `HEAD` is whichever branch another session switched to
  last. Check the current branch right before any push whose destination is `master`.
- PRs start Draft and land through § "Landing a pull request" below. A stop instruction from the
  user means `gh pr ready --undo` and no merge. Never wait for an author approval on the author's
  own PR.
- Land each PR opened in the current session as soon as it may land; if the merge is denied, report
  it immediately. Batch or stack only when the user must adjudicate the set.
- Another session's open PR or uncommitted tree is in-flight: do not commit, rebase, push, merge, or
  build on it until its owner hands over the lane. A green gate is not a handoff. In September 2026 a
  second session committed another session's uncommitted tree and merged its PR while that session's
  review was still running. Under Claude Code, find the owner before touching a PR or tree you did not
  create: `ListAgents`, `git worktree list`, and a grep of the session transcripts
  (`~/.claude/projects/**/*.jsonl`) for the branch name; the transcript search tool does not index
  tool inputs. Each project directory there is the session's absolute path with `/` turned into
  `-`, so an app-created worktree's sessions are under
  `~/.claude/projects/*--claude-worktrees-<name>/`.
- A bug-report fix credits the reporter with `Co-Authored-By: Name <email>` on every fix commit,
  including fragments, and `thank you @handle!` in the changelog. Ask for a missing email; never guess.
  Give the credit when committing. A plan, brief or handoff may say that a fix traces to a report and
  pass the trailer on, but never lists the credit as a task, checklist item or "must": that reads as
  discourteous to the reporter. Trace an AI-filed issue back to the human report it came from.
- Commit with the repository's configured identity. Never pass `--author=` or set `GIT_AUTHOR_*` /
  `GIT_COMMITTER_*`: in September 2026 subagent commits carried the maintainer's private address and
  had to be rewritten (#628). Lane briefs repeat this.
- Put each `Fixes #N` on its own line. GitHub parses only the first reference in a comma-separated
  `Fixes #a, #b, #c`, silently leaving the rest open, and a later session reads them as backlog.
- A spec that pins behaviour you believe is wrong carries an in-place `flip this when #N is fixed`
  comment. Without it the next reader has to re-derive whether the assertion or the engine is the
  bug — and a batch of PRs touching disjoint files can still turn `master` red when one of them
  fixes what another pinned, which no single PR's CI can see.

## GitHub and git traps

Each of these fails silently: the command succeeds and reports something plausible and wrong.
General shell traps are in [`measurement.md`](measurement.md) § "Shell commands that answer wrong
silently".

- **An empty PR body.** `gh pr edit N --body "$var"` with an empty `$var` blanks the body. Pass
  `--body-file`, or guard `[ -n "$var" ]`.
- **CI verdict.** `gh pr checks --watch` exits 1 with "no checks reported" when a push cancels the
  earlier run, and it watches only the check set present when it started. A run's `conclusion` is
  not the verdict either: a Draft PR's light run concludes success with `CI required` SKIPPED, and
  after `gh pr ready` two runs share the head SHA. Read the newest `CI required` check run on the
  head with `bin/ci-required <full-head-sha>` (SUCCESS, FAILURE, SKIPPED, NULL while pending), the
  rule `bin/land-pr` applies; GitHub's rollup and merge box count a SKIPPED required check as
  passing, so a draft head can look green there. To read a run's jobs, find its id in `gh run list
  --branch <branch>` by matching `headSha` (`gh run list --commit` needs the full SHA; a short one
  returns `[]`). `gh run watch <id> --exit-status` can return while jobs are still running, so poll
  `gh run view <id> --json status` until it reads `completed`. On the master run after a merge,
  the run's `conclusion` and `headSha` are the verdict. It reuses the queue's result when the queue
  attested that commit, and its "Detect code changes" job then says so (ADR-123, amended
  2026-11-15 and 2026-12-31); that job can wait up to 45 minutes for the attestation. The daily `schedule` run is the full check of `master`. `gh pr view --json merged` is not a field; read `state`, `mergedAt` or `mergeCommit`.
- **A cancelled full run reads FAILURE.** `CI required` runs under `if: always()`, so a full run
  that is cancelled still concludes it, as FAILURE ("A required job did not succeed (result:
  cancelled)"). A draft run that is cancelled concludes it CANCELLED instead. A newer push
  superseding the head makes this harmless. The trap is a push followed within seconds by
  `gh pr ready` on a non-release PR: both runs start in the same second, and the push's draft run
  can cancel the full one. `bin/ci-required` then prints FAILURE, and once the light run finishes
  SKIPPED, so the head never gets a full result (#3267, 2026-11-15). A `release/**` PR is exempt,
  because `cancel-in-progress` is off for it. To recover, re-run the run whose `CI required` job
  concluded FAILURE. List the head's `CI required` checks with their suites (`gh api
  "repos/rigortype/rigor/commits/<full-head-sha>/check-runs?check_name=CI%20required&filter=all"
  --jq '.check_runs[]|[.conclusion,.check_suite.id]'`), then map the FAILURE one's suite to its
  run (`gh api "repos/rigortype/rigor/actions/runs?check_suite_id=<id>" --jq
  '.workflow_runs[].id'`) and `gh run rerun` it. Do not re-run a cancelled draft run: a re-run keeps its draft payload, adds a
  newer SKIPPED `CI required`, and that newest check becomes the verdict. To avoid the race, mark
  a PR ready only once its last push's run has started.
- **Stacked PRs.** Delete a parent branch only after the parent reads `MERGED` and its merge commit is
  an ancestor of `origin/master`: a queued parent is not merged yet, and deleting a queued PR's branch
  closes it. That applies to both kinds below. Two kinds of stack. A GitHub-native stack (`gh stack`)
  needs no retargeting: GitHub retargets the next PR to `master` when the bottom one merges (observed
  on #2200 after #2194). Run `bin/land-pr` on the next PR only after the one below has merged and
  GitHub has retargeted it to `master`; it refuses a PR whose base is not `master`. Never use
  `gh stack merge`: it queues without the reviewed-SHA and `CI required` checks. Queue each stacked PR
  with `bin/land-pr`.
  For a hand-made base chain: a child merged while its base is still the parent branch reports MERGED,
  but its commits land on that branch, never reach `master`, and its `Fixes` never fires. Deleting a
  parent branch closes its stacked child instead of retargeting it. So land the parent (`bin/land-pr`
  deletes no branch), retarget each child yourself (`gh pr edit <child> --base master`), delete the
  parent branch under the rule above, then merge the child. Prove each landing against `origin/master`
  (see "Cleanup after a merge" below), not by the PR state.
- **A head ref that vanished.** When an open PR's head branch was renamed or deleted, the PR closes
  and `gh pr reopen` fails until the ref exists again: push the old SHA back to the old name, reopen,
  and retarget a stacked child with `gh pr edit --base master`.
- **Squashing.** Never `git reset --soft origin/master`: other sessions' fetches move that ref, and
  the commit then reverts every PR merged in between while CI stays green. Reset to `git merge-base
  HEAD origin/master`, and before pushing check that `git diff --stat origin/master...HEAD` lists
  only your files.
- **Re-applying a reverted change.** On a branch that already contains the commit as an ancestor, a
  rebase replays nothing and fast-forwards onto the revert; cherry-pick it instead.
- **Cleanup after a merge.** Remove a worktree or local branch only once the PR's content is on
  `origin/master`: `gh pr view N --json state,baseRefName,mergeCommit` must read `MERGED` with base
  `master`, and `git merge-base --is-ancestor <mergeCommit.oid> origin/master` must exit 0. This holds
  for merge-commit, `--rebase` and `--squash` landings alike; after a rebase or squash the head SHA
  itself is never an ancestor, and a child merged into its parent branch fails on `baseRefName`.
  Chain the removal after `bin/land-pr` only with `&&`, never `;` (a refused merge still runs the
  rest of the line), and never after `--no-wait`, which exits 0 while the PR is still queued.
- **The merge queue.** Queue a PR with `bin/land-pr N <reviewed-head-sha>`, not `gh pr merge`: gh
  enqueues through the auto-merge API, which this repository keeps off, and fails with "Auto merge
  is not allowed". `bin/land-pr` queues only the head that was reviewed (a commit pushed since is
  refused; pass the SHA the reviewer reported on, never one read back from the PR), checks that
  head's newest `CI required` check run passed (after `gh pr ready` the head also carries the draft
  run's SKIPPED one, so it refuses until the full run succeeds), and refuses when `master` has no
  merge queue (nothing would then test the merged result; stop and tell the user). It then polls
  once a minute until the PR merges (exit 0, merge commit printed) or leaves the queue (exit 1), and
  it is that PR's one watcher. For a PR in a native stack it falls back to the asynchronous merge
  REST API, and `--no-wait` can return while that request is still pending. A wait outlasts a
  foreground command (the queue batches for up to five minutes and CI takes about twelve), so run it
  in the background; run again on a queued PR, it only waits. When the merged tree is one a
  `pull_request` run into `master` passed `CI required` on (its signed `Tested tree` attestation,
  from a branch of this repository; usually because the head already contained `master`), the queue
  run reuses that result and finishes in about a minute
  ([ADR-123](../adr/123-merge-queue-and-post-hoc-approval.md), amended 2026-10-19); otherwise it
  runs the full CI. A dropped PR stays `OPEN` exactly as a queued one does: read the failed run in
  `gh run list --event merge_group` (each group starts two workflows, `CI` and `verify-lockfile`, so
  check both), or the new push or manual removal that took it out, and fix it on the branch. Never
  `gh pr merge --admin`: it skips the queue and its check.
- **Mergeability lags a push.** When `git merge-base --is-ancestor origin/master origin/<branch>`
  confirms the branch contains master, a "Head branch is out of date" refusal clears on its own;
  retry with backoff rather than merging `master` in again.
- **Editing workflow `uses:` lines.** Whenever you add, remove, or change a `uses:` reference in
  `.github/workflows/`, re-run `gh actions-lock` and commit the updated `.github/workflows/actions.lock`
  together with any workflow file `gh actions-lock` narrowed (e.g. `@v7` → `@v7.0.1`);
  `verify-lockfile` is a required check on `master` and fails PRs and merge-queue runs when
  `actions.lock` is out of sync.
- **The main clone is shared.** Uncommitted edits in it follow every branch switch and are swept in
  by the next `git add -A`. Each parallel worker gets its own worktree.
- **An app-created worktree is not a Rigor worktree.** A folder the Claude desktop app creates under
  `.claude/worktrees/<name>` is a bare `git worktree add`: it usually has no `vendor/bundle` and no
  `.bundle/config`, so every Flake `bundle exec` there fails with `Bundler::GemNotFound`. It has also
  been removed mid-session (2026-09-24, and during the v0.4.5 cut); the shell then reports that its
  working directory is gone, and `gh` needs `--repo rigortype/rigor`. A Bash `cd` does not move
  the session's working directory out of it. For anything longer than a probe, work in a
  `bin/rigor-worktree <branch>` tree under `rigor-wt/` through absolute paths, and commit early.

## Landing a pull request

Before a review round, a fix round or a landing run: `bin/rigor-claim check --pr <number>` and, if it
is free, `take --pr <number>`, which covers the PR and the issues it closes. Several sessions share
this clone, and a sibling session's work on a PR is invisible to `ListAgents` and shows as one stale
bound PR in the session list. Without that check, one session spent a reviewer subagent on each of
three PRs another was landing at the time (2026-11-15). `bin/land-pr` drops the claim on a successful
merge. [`parallel-lanes.md`](parallel-lanes.md) § "Claim the numbers before spending anything on
them" has the rules, including what to do with a `HELD` number.

Once the change is implemented and `make verify-changed` passes (`bin/lane-push` runs it, so a push
through that script needs no separate run):

1. **Push and open the Draft PR.** CI on a Draft PR is a light gate: change detection plus `lint` on
   a code PR, or `docs-check` on a no-code PR. Every heavy job is skipped and `CI required`
   concludes SKIPPED, so a draft head never reads green to `bin/land-pr` (GitHub's merge box counts
   the SKIPPED check as passing, but nothing lands through it: the queue always runs in full). The
   full CI runs at `gh pr ready` (step 6),
   on every later push to the ready PR, and in the merge queue. It tests Ruby 4.0 alone unless the
   diff touches the version, the gemspec, the Gemfile, the lock or `ci.yml`; the daily `schedule` run
   tests every supported Ruby. When a change depends on the Ruby it runs on, also dispatch the suite on
   4.1: `gh workflow run ruby-next.yml --ref <branch> -f ruby=4.1`. Read the result for the head commit,
   not the branch (how: § "GitHub and git traps"). The changelog fragment needs the PR link, so it
   is a second push.

   **A PR that changes agent guidance or a gate checks its own claims before review**
   ([maintainer's ruling](https://github.com/rigortype/rigor/issues/2890#issuecomment-6897951109),
   2026-11-15). It covers any PR, code PRs included, that edits `AGENTS.md`, `CLAUDE.md`,
   `docs/agents/`, an ADR, a skill, a `.github/workflows/` or `.takt/` workflow, or a script a gate
   runs. An edit to `docs/type-specification/` or `docs/internal-spec/` that records an engine change
   is not in scope. The check has three parts, and the PR body records each claim's result.

   - Run every read-only command the change documents, with its placeholders filled in, and record
     what it printed.
   - Re-derive every number by the method the text states.
   - Open every rule the change quotes or paraphrases from another file, and compare.

   Never run a command that pushes, merges, marks a PR ready, re-runs CI, publishes or posts just to
   check it. Check its syntax and preconditions instead (`--help`, a `gh api` read, a dry run) and
   record it as `not run: <reason>`. A claim blocked by missing data or network is recorded as
   `not checked: <what blocked it>`. `read, not run` stays the reviewer contract's label for a claim
   no run could show. In the v0.4.8 window, PRs that changed docs, skills, gates or ADRs made up 10
   of the 58 PRs with a severe finding. On 2026-11-15 the reviews of #3267, #3270 and #3271 found
   figures that did not reproduce (#3271), a snippet whose placeholders collided (#3267), a
   recovery step without the lookup it needed (#3270), and a `CLAUDE.md` rule quoted as its
   opposite (#3267). Each one would have surfaced under one of the three parts.
2. **Start the adversarial review at the same time**, not after CI: the two are independent. The
   review reads the light run plus the local `make verify-changed`; the full run at `gh pr ready`
   and the merge queue's run on the merged result check what lands. The
   reviewer is a fresh agent that did not write the change, on the tier
   [`parallel-lanes.md`](parallel-lanes.md) § "Reviewer contract" (Review tiers) assigns: the strongest
   model the harness offers for the PRs that section lists (Ruby semantics, cache and incremental
   soundness among them), and a capable mid-tier model for the rest, both at high effort. That section is the one definition of the boundary; read it there (the Pi
   harness's co-primary pair is in [ADR-115](../adr/115-pi-multi-model-harness.md)). A harness without a
   model for the tier uses its best one at its highest effort; one that cannot start a separate agent
   says so in the PR and leaves it Draft — the review is never skipped silently. Give the reviewer the base commit, the PR and its
   issue, and this repository's rules (the Flake, read-only `references/`, no local full gates, the
   release gate — a subagent does not inherit them). Ask for findings ranked by severity, each with
   a concrete failure scenario, and scope expansion labelled separately. Every reviewer brief, for
   one PR or a batch, tells the agent to load the
   [`rigor-reviewer`](../../.claude/skills/rigor-reviewer/SKILL.md) skill, which holds that contract.
   Its § Report is the one report shape, whichever harness reviews: the Pi harness
   ([`contracts/README.md`](../../agents/pi-harness/contracts/README.md) § Reviewer) and the takt
   adversary ([`adversarial-review.md`](../../.takt/facets/instructions/adversarial-review.md))
   return it and add their own fields after it, so a review satisfies this step wherever it ran, and
   whoever lands reads the same fields. A review that
   comes back without that shape — no severity, no repro per finding — has not been triaged by anyone
   yet, and step 3 cannot be applied to it: ask for the report, rather than reviewing the PR again.
   A PR that changes a skill also runs the `waza` review in [`skill-authoring.md`](skill-authoring.md)
   at the same time; its findings join this triage.
3. **Triage.** For a PR that changes the engine, read the "Engine allocations (advisory)" job's
   summary too, the "Acceptance gates (cold analysis)" job's type_of shadow section (ADR-129
   stage 3), and the "Mastodon diagnostics (advisory)" job's list of the rows the PR adds and removes
   there, on the full run that `gh pr ready` starts (the Draft's light run skips all three): they stay
   green when they warn, so `gh pr checks` does not show them. A shadow FAIL is a finding like a
   failing spec. An added Mastodon row on correct code is a false positive, and a removed one that was
   right is a lost report. A warning is a
   finding, fixed or answered with the reason in a PR comment like any other; a delta above
   `pr_allocations_pct` (`bench/thresholds.yml`) holds the PR until it is cut or the session landing
   it accepts it in an approval-queue entry; accepting one past the release gate's band is serious
   (§ "Decisions and the approval queue"). Fix correctness defects and test gaps. Fix text and nits
   without calling for another round. Route scope expansion to the issue already tracking its
   mechanism, or file it when none does or when it is severe or lane-fixable
   ([`parallel-lanes.md`](parallel-lanes.md) step 9), rather than
   growing the PR.
   Answer a finding you reject with the reason in a PR comment; rejecting a *severe* finding is a
   serious decision (§ "Decisions and the approval queue"), so the PR stays Draft. Severity is the
   reviewer's ranking, not the implementer's. Severe means what AGENTS.md's false-positive rule
   weighs: a diagnostic on correct code, a wrong inferred type, a crash, a gate that passes without
   checking, or guidance that would lead an agent into a wrong irreversible or gate-skipping action
   (a merge, a push, a publish, a skipped gate). Imprecise or unclear wording is not severe.

   **When nobody is coordinating.** An unattended loop — takt, the Pi harness, a scripted heartbeat —
   may land a PR by itself only where every condition in step 6 holds (the `waza` comment on a skill
   PR included) and this step asks it for no judgment: every review step 2 requires reported
   `Severe remaining: no` on the head being landed and left no verdict outstanding — for the Pi
   harness, each of the co-primary pair ADR-115 WD6 names, and a harness whose report ends in
   `Approved` / `Needs fix` has to have returned `Approved` — the round's fixes changed wording or
   specs rather than behaviour, and no advisory job warned. A report can carry no severe finding and
   still return `Needs fix`, which the harness contracts leave to the reviewer's judgment; an
   outstanding `Needs fix` is a review that has not stopped, so the loop parks rather than landing
   over it.
   Everything else stops at Draft with the review report posted as a PR comment, which is the
   handover: a severe finding, a finding the loop would reject, an allocation hold, or any decision
   § "Decisions and the approval queue" covers — the serious ones, and a non-serious one with no
   entry written yet. Parking costs a wait; the alternatives cost a wrong landing, or a review nobody
   can act on. Three things the loop never does: mark a PR ready that no review has read (CI runners
   bound the throughput, so a ready PR that fails costs a full run —
   [`.takt/README.md`](../../.takt/README.md)), decide by itself that a finding is not severe, and
   review an unchanged head again to get a cleaner answer. A severe finding is cleared by a fix and a
   delta review that confirms it, never by another review of the same head: reviewers differ run to
   run, which is why step 2 can ask for a pair, and a loop that re-rolls until one report comes back
   clean has skipped the gate rather than passed it.
4. **Another round only if this round's fixes addressed a severe defect or changed behaviour.** Make it a
   delta review of the fix commits: re-check each prior finding and hunt for regressions the fix
   introduced. In the September 2026 review logs (167 PRs), 63% of the severe defects found in
   rounds 2 and later had been introduced by the previous round's fixes, and a round after a severe
   finding found another half the time, against 16% after a round without one. A fix for a
   non-severe finding that changes behaviour rather than wording or specs gets the same delta
   review; it counts toward the three rounds. In the v0.4.3 batch each of these (#1884, #1890,
   #1894) found a further gap worth fixing before merge.
5. **Stop at three rounds.** When round 3 still finds a severe defect, first ask whether the design is
   converging. If any severe finding is another spelling of a gap an earlier round fixed, or has no
   conservative fix, hold the PR as Draft: the user chooses whether to take a conservative reading,
   split the PR, or file the rest. Otherwise every severe finding is narrow and has a conservative fix,
   one that only moves toward saying less or checking more (in the engine, drops a diagnostic or widens
   an inferred type toward `Dynamic`; in a gate, checks more; in guidance, holds or asks more) and
   changes nothing beyond it and its own specs and spec text. Apply those fixes and run one delta
   review limited to the fix commits, asking the reviewer to confirm each fix is conservative. If it
   finds nothing severe and confirms every fix as conservative, merge per step 6; otherwise the PR
   stays Draft for the user. A non-severe finding from that check is fixed only in wording or specs;
   anything that would change behaviour is filed as an issue. Other fixes made after round 3 land
   without another round.

   **Four reports also stop the delta loop** (maintainer's decision, 2026-11-15, #2890). Every
   reviewer report on the PR counts: the first review, each delta re-ask, each confirmation pass,
   and each member of a reviewer pair. A run of non-severe re-asks therefore cannot run past four
   reports the way it ran past the round rule. The three-round rule did not stop #2993 (18 reports from one reviewer) or #2980
   (8 rounds, 5 of them with a severe finding), and in the v0.4.8 window 16 PRs reached a fourth
   report. The coordinator keeps the count where a compaction cannot lose it: it posts each report's
   `Severe N | Moderate N | Minor N | Nit N` and `Severe remaining:` lines in a PR comment of its
   own, whose line after the AI-disclosure line reads `Review report k (head <sha>)`, and
   `Review report k (escalated, head <sha>)` for the escalated review below. The reviewer posts
   nothing. `bin/land-pr` counts these comments, taking the highest `k` when earlier reports were
   not posted, and refuses a PR past four reports with no escalated one among them (decision 2 of
   the v0.5.0 post-mortem, #3912). In the v0.5.0 window one of three PRs past four reports landed
   with no escalated review.

   The round that brings the count to four needs no successor when every report in it reads
   `Severe remaining: no` and its fixes change only wording or specs: triage it as step 3 says and
   land. Otherwise ask for no fifth delta. Use
   the same escalation wherever this step would hold the PR as Draft for the user. Spawn one fresh
   reviewer on the strongest model under the full step 2 brief, rules and `rigor-reviewer` skill
   included. Add one list of the findings so far, each as its one-line failure scenario, its
   severity and whether it was fixed. Leave out the earlier reviewers' verdicts and their reading
   of the design. It returns the fixed report. Its Verdict says whether the design is converging,
   and a line added after the report names the conservative cut: the change minus every part a
   severe finding touched, with every remaining fix conservative in the sense above.

   If it names such a cut, apply the cut. That same reviewer then runs this step's delta check
   limited to the fix commits, once, and the PR lands per step 6 only when that check passes as
   above. If it names no cut, or the check fails, the PR stays Draft for the user, as above and as
   § "Decisions and the approval queue" requires of a design still not converging. The escalated
   review is the PR's last full review.
6. **Merge through the queue** (`gh pr ready`, then `bin/land-pr N <reviewed-head-sha>` once the
   full run's `CI required` passes; see § "GitHub and git traps") once the light run is green on the
   head commit and the review has stopped, and when the landing point is settled: a
   `ready-for-agent` issue, a user request that states the expected outcome, or every decision the
   PR embodies made under § "Decisions and the approval queue" below. A PR need not contain the
   latest `master` to be queued; the queue tests the merged result. Run `gh pr ready` only after the
   last reviewed fix-up push: it starts the full CI, and that run is the first to run the specs in
   CI, so a full-CI failure after it costs a fix push and another full run; a PR once ready stays
   ready, and `gh pr ready --undo` does not cancel a full run already going.
   `agents/pi-harness/scripts/land-when-green.sh` marks the PR ready, waits for that run, and runs
   `bin/land-pr` only when step 3's advisory jobs finished on it without a warning; when one warned
   or has no verdict, it stops (exit 6) with the run's link: read the summary, and land by hand once the warning is answered or
   accepted. A Muse Spark orchestrator lands only through `land-approved.sh` beside it, which first checks both
   co-primary approvals ([ADR-115](../adr/115-pi-multi-model-harness.md)). Re-push it (`bin/lane-push`) only when it is `CONFLICTING`, which starts no CI
   and cannot enter the queue, or when the queue drops it. A PR held by step 3's allocation rule
   (read on the full run, so after `gh pr ready`) is not queued until that hold is resolved. A PR
   that changes a skill also needs its `waza` review comment; until one is posted it stays Draft. A
   PR carrying a serious decision stays Draft until the user makes it. A skill with its own landing
   rule (`rigor-release-prep`, `rigor-dependency-update`) keeps that rule: it marks its PR ready right
   after creating it, so the CI it waits on is the full run, and the user's explicit go-ahead gates
   the queueing (`bin/land-pr` refuses a `release/**` PR without `RIGOR_RELEASE_APPROVED=1`). The review in steps 2–5 still runs.

## Decisions and the approval queue

Work regularly needs a decision nobody has made yet: a gate row, a reading the issue left open, a
part of an issue to defer. Make the ones below the line yourself, following precedent, land them,
and record each for the user to ratify, at release time or earlier in batches when a long release
window lets the queue grow ([`approval-queue.d/`](../../approval-queue.d/README.md)); stop and ask
before landing only the serious ones. The reasoning is [ADR-123](../adr/123-merge-queue-and-post-hoc-approval.md).

**Serious — ask the user first; the PR stays Draft until they answer:**

- a release, a version bump, publishing, or anything `rake release` does;
- a default users see change behaviour under: a rule on or off by default, a default severity, a
  default flag or config value (#120);
- a breaking change to a public contract: a CLI option, exit code or output format, a
  configuration key, the plugin API;
- a new cache format, native code, or a new runtime dependency (ADR-31);
- a new ADR decision, or an amendment that reverses an Accepted one;
- accepting a per-PR allocation delta above `pr_allocations_pct` (`bench/thresholds.yml`) when the
  release gate's measurement (`make bench-perf` against `bench/baseline.json`) would then exceed its
  band;
- a gate that checks less: deleting or loosening a check, skipping the review, `--no-verify`
  without a pre-existing issue, or an allow-list row or a residue pin moving up where no precedent
  of the same kind exists (the same gate file, for the same kind of reason);
- this section itself, the approval-queue gate (`spec/docs/approval_queue_spec.rb` and its CI
  step), or the ratification step in `rigor-release-prep`;
- repository, organisation or CI settings: required checks, rulesets, secrets, permissions;
- rejecting a severe review finding, or a design still not converging after round 3 (§ "Landing a
  pull request" steps 3 and 5);
- a `ready-for-human` issue, or anything the user said to bring back to them.

**Everything else — decide, land, record.** Follow the closest precedent: a ratified decision (the
merged PR an entry came from, once a `Ratify approval queue entries` PR or release commit deleted
it), a merged PR whose decision the user approved, or an ADR. An entry still waiting in the queue is not
a precedent. Where none fits and the decision is not serious, take your own recommendation and say
it sets a precedent; a `gate-row` never sets one, because a gate row without a precedent is
serious. Then add an entry under
[`approval-queue.d/`](../../approval-queue.d/README.md) in the same PR: why a decision was needed,
the options and their trade-offs, the precedent, and how to undo it. Write it for a reader who was
not there. Tell the user about the decision in your report as well; the entry is what remains
when the session is gone. A decision that gives up soundness or precision, and is meant to be
lifted later, also gets a `known-limitation` issue
([`triage-labels.md`](triage-labels.md) § "Known limitations"): the entry is deleted at
ratification, and the issue is what carries the revisit. For a lane, the coordinator files or labels it from
the lane's `Known limits` ([`parallel-lanes.md`](parallel-lanes.md)), once per limit.

No entry is needed for a decision that only tightens (a residue pin moving down, a check that now
checks more) or that writes down an outcome a `ready-for-agent` issue already stated.

**A decision that landed when it should have waited** is repaired in the record rather than by a
revert in two cases and no others: a non-serious decision with no entry, or a decision whose entry
named a precedent that was not yet ratified. The change stays, its entry states what the process
missed and what was verified, and the maintainer decides it at ratification. Nothing already published
or otherwise outside this repository's history is held that way, and landing one deliberately is not
covered at all: a serious decision waits, as above, and step 3's unattended loop parks it. The rule,
its bounds and why the criterion for waiting up front is unchanged are the 2026-11-14 amendment to
[ADR-123](../adr/123-merge-queue-and-post-hoc-approval.md).

## Release Cadence

- The only release path is the user's explicit `/rigor-release-prep` invocation. A date or release
  goal is context only; otherwise leave versioned metadata and `[Unreleased]` untouched, and end by
  saying the cut is one `/rigor-release-prep` away. The gate exists for rhythm: when every landed
  batch was followed by a version bump (v0.0.5 to v0.0.8), releases came too close together to each
  carry user-visible value. A release cut without being asked (0.3.8, read from "release by 11
  o'clock") is a trust failure, not a process slip.
- Never run `bundle exec rake release` without explicit authorization: it tags, pushes, and publishes.
- A release ships only ratified decisions: `/rigor-release-prep` reports
  [`approval-queue.d/`](../../approval-queue.d/README.md) first, and the release waits until it holds
  nothing but its README.
- Release prep alone changes `Rigor::VERSION`, released `CHANGELOG.md` sections, `Gemfile.lock`, and
  the README status line. Version components are single-digit and carry recursively (`0.0.9` → `0.1.0`).
- At landing, put one user-facing sentence and its full PR link in
  `changelog.d/<section>/<branch-slug>.md`, with `<section>` in `added changed deprecated removed fixed
  security`. Release prep consolidates fragments into `[Unreleased]`; ordinary work does not edit that
  section directly. The fragment gate is `spec/docs/changelog_fragments_spec.rb`.
