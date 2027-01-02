# Parallel lanes

Read this before fanning a batch of issues out to subagents: a **lane** is one issue implemented by
one subagent in its own worktree, landed through [`contribution-flow.md`](contribution-flow.md)
§ "Landing a pull request". This file holds what that section leaves to the coordinator: how to
plan the batch, what the coordinator does itself, what every lane and reviewer brief carries, and the
order things land in. A subagent cannot be relied on to follow `AGENTS.md`, so a lane brief tells it to
load the [`rigor-lane`](../../.claude/skills/rigor-lane/SKILL.md) skill first, and a reviewer brief
tells it to load the [`rigor-reviewer`](../../.claude/skills/rigor-reviewer/SKILL.md) skill.

The rules below come from the 27-PR batch of the v0.4.3 milestone (October 2026). Its rework
clustered in five places: specs that passed with the fix removed, Ruby-semantics edge cases found
only in review, claims in docs and changelog fragments wider than the change, gates satisfied by
reshaping code, and lanes that collided or started on a premise master had already fixed.

## What stays in the main loop

The v0.4.6 window (October 2026; one coordinator's share was about 40 of the window's 76 PRs)
measured what a subagent buys. Independent review found a severe defect the implementer had missed in
five PRs (#2286, #2288, #2290, #2295, #2301), and lanes on
disjoint issues ran in parallel; both earn their own context. Everything else lost fidelity in the
hand-off: lanes started on premises master had already fixed, the coordinator's rewrite of a finding
into a fix brief carried its own mistakes, a fresh fixer agent lost the implementer's context, and
full reports from every lane filled the coordinator's context until it was compacted. So the
coordinator keeps these in its own loop and spawns an agent only for implementation and review:

- **Premise checks** (step 1), before any lane starts. A batch of independent issues can be swept by
  one read-only agent that reports a table, which is cheaper than a lane that starts and stops.
- **Small edits after review**: wording in docs and a PR body. Make them yourself on the lane's
  branch by step 7's procedure, only while the lane is idle and has pushed everything, rather than
  resuming the lane for one line. That procedure's temporary worktree has no bundle and runs no
  `verify-changed`, so a code or comment edit in a checked file (a `# sig-gen gap:` marker
  included) goes back to the lane; once the lane has ended, make it in the
  lane's own worktree and push with `bin/lane-push`. Never rewrite a lane's pushed history: a squash
  or rebase makes the lane's next `bin/lane-push` refuse.
- **Rulings, issues and landing**: decide open choices, route scope expansion (step 9), run `bin/land-pr`. Once
  the merge lands, triage each line of the lane's final `Known limits` per [`triage-labels.md`](triage-labels.md)
  § "Known limitations" (file it, or label the issue already tracking it): one issue per limit,
  whichever report line or ruling of yours names it.

Keep what comes back short. Lanes and reviewers report in the shapes their skills give; the detail
lives in the PR body and the issues, which the coordinator reads only when a decision needs it.

## Claim the numbers before spending anything on them

Several coordinator sessions run in sibling worktrees of one clone, and nothing showed one that
another was already on a ticket. `ListAgents` answers which *subagents* this session spawned. The
desktop session list records one bound PR per session and lags behind, so a sibling mid-batch looks
idle. On 2026-11-15 one session reviewed, fixed and landed PRs #3253, #3254 and #3256 while another
ran a reviewer subagent on each of the same three PRs and filed overlapping issues. The whole review
round was duplicate spend, and one of those reviewers read a pre-rebase head of #3254 — the patches
were identical, but its base was eight hours old.

So a number is claimed before anything is spent on it:

```sh
bin/rigor-claim check --pr 3253        # the PR and the issues it closes
bin/rigor-claim take --pr 3253 --note 'review round'
bin/rigor-claim check 3219 3080        # read-only: free, mine, or HELD by whom
bin/rigor-claim drop --pr 3253         # at the merge; bin/land-pr does this itself
bin/rigor-claim drop --mine            # release everything this session holds
```

The claim is a `refs/rigor/claim/<number>` ref in the shared `.git`, taken by compare-and-swap, so
two sessions racing for one number cannot both win. `check` exits 10 when another session holds a
number. The script's header has the design and its limits, including why claims do not expire.

- **A PR and its issues are one claim set, not one key.** GitHub numbers them together, but the PR
  number is born at `gh pr create`, so holding issue #3219 does not hold PR #3253 — and a session
  that claimed only the PR does not hold the issue a sibling is reading. `--pr <n>` expands to both
  through `gh`; pass it rather than typing numbers, and the lane that opens the PR claims its number
  at `gh pr create`.
- **Claim before the spend, not after the decision.** Take the batch's numbers before step 1's
  premise checks, every number a reviewer brief will name before the brief goes out, and the PR
  before a fix round. A refused `take` is the cheapest outcome this file can offer.
- **`take` is all-or-nothing per run.** A refusal releases what that run took and leaves what the
  session already held, so a partly claimed batch never starts.
- **Confirm the claim is still `mine` before `gh pr ready` and `bin/land-pr`.** A `steal` tells the
  thief, not the holder: a session that was merely slow would otherwise land over whoever took the
  work over.
- **Take the number you will land, at `gh pr create`.** `bin/land-pr` drops the PR it landed and that
  PR's closing issues, so a claim on any other number is not the one it releases. Usually they are the
  same set and `take --pr <n>` covers it. They come apart when the work is ABOUT one number and lands
  under another: a PR that corrects an earlier PR's changelog fragment or `approval-queue.d/` record, a
  follow-up that fixes what a merged PR left, a split of one issue across two PRs. Take both, or the
  landing leaves a claim behind — which reads as HELD to the next session and stops work that could
  have started (2026-11-17: #3296 landed the record fixes for merged #3256, only #3256 was held, and
  `land-pr` printed `free already`).
- **Drop at the merge.** `bin/land-pr` drops on a successful merge, which is the one moment that needs
  no memory, since the claim outlives the turn that took it. Drop by number when work moves to another
  session or the user stops the loop; `drop --mine` only when nothing else is in flight, because in a
  batch it releases every lane at once.
- **A `HELD` number is a conversation, not a wall.** `check` prints the holder's session id, its pid
  and whether that pid is alive. Look the session up, and either send it what you found — a review
  report it has not seen is worth more there than re-run here — or, if it is gone, `steal` the claim
  with the blob sha `check` printed. A dead pid is evidence, not a licence: a resumed session holds
  its claim legitimately under a new process.
- **An unattended harness has no session id.** takt worktrees share this `.git`, but a lane on
  another provider has no `CLAUDE_CODE_SESSION_ID`; it must pass `RIGOR_CLAIM_SESSION` with an id a
  human can trace back to a run, or not claim at all. A claim nobody can look up is worse than none.
- **A Muse Code lane is one process per worktree.** `bin/muse-lane <branch> <brief-file>` takes the
  claims (`--issue`, `--pr`) under a `muse-<slug>-<epoch>-<pid>` id, creates the worktree with
  `bin/rigor-worktree`, and opens a Rex tab running `muse` there with the lane preamble and the brief.
  Muse Code's own subagents share the parent's checkout unless they ask for a managed worktree, and a
  session cannot use a working directory outside the workspace it started in, so a worktree is never
  handed to a subagent. Two things the script leaves to the user: the workspace-trust prompt of each
  new worktree path, and the sandbox. A sandboxed Muse Code shell cannot reach the Nix daemon socket
  (`nix develop` fails) or the network (an SSH push or `git ls-remote` fails on DNS), so a lane there
  needs approved unsandboxed runs or a deliberately loosened sandbox. Measured 2026-12-10 against Muse
  Code 1.4.28. `bin/muse-lane --review <pr>` starts the reviewer the same way, on the model of its
  [review tier](#reviewer-contract): a
  detached worktree at the PR's head SHA with its bundle cloned and the
  [reviewer contract](#reviewer-contract)'s floor as the prompt (read from `origin/master` when the PR
  edits the contract). It takes no claim of its own: the coordinator claims the PR for the round first,
  and the script refuses with exit 10 when another session holds it, so run it from the coordinator's
  session or export `RIGOR_CLAIM_SESSION=<its id>`. A Muse lane holds its numbers, and the PR it opens,
  under its own `muse-…` id, not the coordinator's: once the lane has handed back, take the PR and
  every issue it closes over, one `bin/rigor-claim steal <n> --from <blob shown by bin/rigor-claim list>`
  per number. Stealing the PR alone leaves `--review` refused and `bin/land-pr` unable to drop anything,
  because the lane still holds the closing issues. It writes its report to
  `tmp/review-report.md` in that worktree, which the coordinator reads; the worktree is the
  coordinator's to remove.
- **Re-read the head before briefing a reviewer**, claim or no claim. A claim stops a second session
  from starting; it does not freeze a branch the holder is still rebasing.

## Coordinator steps

1. **Check each premise before it enters the batch.** Reproduce the issue on current `origin/master`
   and search for an existing implementation by concept. An issue whose premise is gone leaves the
   batch with a comment pointing at where the behaviour lives. A status comment is not a ledger: for
   a multi-item issue read `gh pr list --state merged --search '#N'` and what each PR says it closes.
   A repro that no longer fires does not make the defect unreachable; probe the other exits of the
   mechanism (a fixpoint's pass cap, guards, jumps) before calling a backstop dead. Done when every
   issue in the batch has a reproduction or a cited code path that shows the defect.
2. **Design first where the answer is semantic.** For a change to Ruby semantics, path or symlink
   handling, cache keys, or anything that makes Rigor answer a new type, the coordinator writes the
   edge-case table into the brief before a lane starts: each input shape, what Ruby does (a
   `bin/dev ruby -e` witness), and the answer Rigor must give. Shapes that recur:
   symlinked and logical-vs-physical paths, `Complex`/`Rational`/`BigDecimal` numerics, a
   user-defined or refined method of the same name, `send`/`public_send`, nested blocks and loops,
   pool mode (`--workers N`), warm and `--incremental` reruns, and a multi-file project for any change
   to the discovery fold (`scope_indexer.rb`, `scope.rb`), whose cross-file merge a single-file
   fixture never runs. Three more drew a severe review round in October 2026 (#2003, #2016): a block
   that changes `self` (`Class.new`, `Struct.new`, `Data.define`, `Module.new`, `*_eval`,
   `class << self`), where a body-level reading must not count what the block says; a sibling file
   that defines the same name, where file order is not load order; and a statement that may not run
   (inside an `if`, a loop or a block), which must leave the answer uncertain rather than flip it to
   the opposite certain one. Two more did in the v0.4.5 batch: a check that declines must answer the
   narrowest sound type, not fall through to a wider one (a declined `**` reached RBS `Numeric`,
   #2122); and a rule about "another object" must probe a receiver that may be `self` (#2077, four
   rounds). Done when every shape the review would probe has a row.

   The table decides quality more than the implementer does. In November 2026 four outside
   implementer models each took one easy and one hard issue (#2586, #3056) from the same plan, with
   a blind review of each result. On the hard one all four shipped severe false positives, three of
   them the same two. Rerun with an addendum that named those two false-positive classes and required
   both fixes to fail open, every model met every addendum bullet, no two shipped the same remaining
   defect, and two shipped none severe. Naming the failure modes in the brief bought more than
   changing the model, at a cost: each rerun took two to four times as long and touched more files.
   The per-model figures are in
   [`20261113-outsourced-implementer-eval.md`](../notes/20261113-outsourced-implementer-eval.md).
3. **Map overlap, then batch.** List the modules each issue will touch, and include open PRs from
   other sessions (`gh pr list --state open`, then their files): an issue whose mechanism one of
   them changes waits for it to land or for its owner to hand over the lane. Two issues that change
   the same mechanism (one inference pass, one cache key, one diagnostic channel) run one after the
   other; disjoint ones run up to three at a time, with one heavy job (a corpus `rigor check`) on the
   machine at a time. PRs that regenerate a shared gate file
   (`spec/rigor/declaration_facts/admission_census.yml`, `producers.yml`, ADR-119's errata) also land
   one after another, each regenerating it at its rebase.
4. **Route by difficulty.** Ruby semantics, cache and incremental soundness, and anything from step 2
   go to the strongest model. A contained lane (a crash guard, a marker re-point, a CLI field, a
   config or plugin change, a spec- or doc-only change) goes to the small model; the middle tier
   only when a lane needs more than that, with the reason in the brief. Review follows the same line
   (see [Reviewer contract](#reviewer-contract), "Review tiers"), not "always the strongest model".
   Two batches measured why (ADR-119 PR C, about 20 PRs; v0.4.3, 27 PRs): severe
   review rounds cluster in Ruby-semantics logic whichever model wrote it, so semantics goes to the
   strongest model with Ruby-run witnesses; the small model's misses are posture, not logic (dropping
   an assertion, raising a pin, shaping code for a gate, scope creep), which the `rigor-lane` skill
   names, and its fix-round count matched the middle tier's. Lane wall time is Nix and RSpec, not the
   model.

   A comment-only sweep is contained work but does not check itself. In
   [#2338](https://github.com/rigortype/rigor/pull/2338) (October 2026) 37 small-model lanes trimmed the
   comments of 289 files in the merged diff; every lane reported a clean parse and a comment-only diff. An
   independent review of three shards still found two severe and four moderate errors, all new comments
   asserting something false about the code (a fold boundary one bit off, a regex note a probe disproved, a
   constant name "fixed" into a self-reference), and fourteen minor ones. A delta round then caught a
   severe error in the fix written for the first round's severe finding. A corrected comment is a claim
   about the code, so the reviewer tests it by running the expression (`2 ** 13_606`, the pattern on the
   input) rather than by reading. Have a lane change a comment only where the code confirms the new
   text, and brief it to keep rationale, ADR and issue references and engine notation, and to leave a
   comment it cannot check unchanged.
5. **Brief the lane** with the issue, its worktree (`bin/rigor-worktree <branch> origin/master`, plus
   `--with-references` when a gate the lane runs reads `references/`; see the
   [`rigor-worktree`](../../.claude/skills/rigor-worktree/SKILL.md) skill), any decision the
   coordinator settled, the related issues and any approach already withdrawn (a withdrawn approach
   comes back unless the brief says so), the reporter's name, email and handle for a fix of an
   external report, and a first line telling it to load the
   [`rigor-lane`](../../.claude/skills/rigor-lane/SKILL.md) skill. Do not paste the contract; the
   skill is the one copy. Every brief still carries this floor inline, because a lane that cannot load
   the skill falls back on `AGENTS.md`, which ends a change at its landing: every command through
   `bin/dev` (`nix develop --command` in a tree without it); never `make verify`, `make check` or
   the whole suite; `references/` read-only; push only with `bin/lane-push`; never `gh pr ready`, a merge or `bin/land-pr`; no version
   bump, `CHANGELOG.md` edit or `rake release`; commit with the configured identity, never `--author=`
   or `GIT_*`; and "if the skill does not load, read it with
   `git show origin/master:.claude/skills/rigor-lane/SKILL.md`; if that fails, stop and report".
   Settle the decisions you can foresee before the lane starts, per contribution-flow.md § "Decisions
   and the approval queue". One of them is a gate the fix is expected to move: when the issue says a
   provenance pin, residue count, `gap_issues.yml` row or `# sig-gen gap:` / `# authored:` marker
   will move (ADR-107), the brief authorises that move and names it, so the lane lists it in its PR
   instead of stopping to ask. In the
   v0.5.0 window five lanes stopped at that gate on a move their brief could have authorised (#3912).
6. **Review when the Draft PR lands**, with the [reviewer contract](#reviewer-contract), and triage
   per contribution-flow.md step 3. The Draft's CI is the light gate (contribution-flow.md step 1),
   so the specs, self-check, the "Engine allocations (advisory)" and "Mastodon diagnostics
   (advisory)" summaries and the acceptance gates
   first run at `gh pr ready`. A failure there goes back to the lane like a review finding. Read the
   advisory summaries on the full run before `bin/land-pr`; `land-when-green.sh` does so and stops
   (exit 6) when one warns or has no verdict, naming the run: read the summary, and land by hand if accepted. A PR
   whose allocation delta is above `pr_allocations_pct` (`bench/thresholds.yml`) does not land until
   you have its attribution and either the lane cuts the cost or an approval-queue entry accepts it.
   Accepting one when the release gate's measurement (`make bench-perf` against
   `bench/baseline.json`) would then exceed its band is on contribution-flow.md's serious list.
   #2295's +31% passed as an advisory warning and surfaced only at the v0.4.6 release gate, where
   #2329 had to win it back. Send each fix back to the lane that wrote the change with SendMessage,
   so it keeps its context; do not start a fresh fixer, which re-derives what the lane knew. A lane
   that can no longer be resumed is taken over per
   [When a lane has ended or died](#when-a-lane-has-ended-or-died). Route a severe fix in intricate
   logic to the strongest model by resuming the lane on it only when the lane already runs that model.
   Delta rounds go to the same reviewer with SendMessage and follow
   contribution-flow.md steps 4–5: three rounds at most, and four reports (each counted in a
   `Review report k` PR comment). At four reports, or before step 5 would hold the PR for the user,
   one fresh strongest-model review judges convergence and names the conservative cut; after round 3, a narrow severe finding with
   a conservative fix lands only through one fix-only delta check that finds nothing severe, and a
   non-converging design goes to the user. When a lane stops at a gate or an open choice, decide it
   per contribution-flow.md § "Decisions and the approval queue" and send the lane the decision with
   its approval-queue entry to commit; only a serious decision goes to the user.
7. **Land through the merge queue**: after the last reviewed fix-up push, run `gh pr ready` only
   once that push's run has started (contribution-flow.md § "GitHub and git traps", "A cancelled
   full run reads FAILURE"); it starts the full CI. Once its `CI required` passes, run
   `bin/land-pr N <reviewed-head-sha>` in the background
   (contribution-flow.md step 6 and § "GitHub and git traps"; `land-when-green.sh` does all three,
   and holds on an advisory warning per step 6). The PR stays ready after a failure or a hold, so
   each fix push then costs a full run.
   `bin/land-pr` refuses
   when `master` has no queue, and a PR behind `master` then waits for the user. It is the PR's
   watcher, so start no other. The queue runs CI on the PR merged onto `master` and the PRs ahead of
   it, which is the check of how changes in different files interact (an engine fix on one side
   flipping a pinned answer on the other). So a PR is not re-pushed because `master` moved. Check
   `mergeable` first: a `CONFLICTING` PR starts no CI and cannot enter the queue, so send it back to
   its lane to run `bin/lane-push` and resolve the rebase it stops on; when the lane has ended, run
   `bin/lane-push` in its worktree yourself. A PR the queue drops goes back to its lane like a
   review finding. After the batch, watch the resulting master CI run.
   Watching is bounded by GitHub's API budgets (REST and GraphQL are separate 5000-an-hour budgets
   per user; `gh pr view` spends GraphQL), which a batch of watchers exhausts, and every watcher then
   dies with HTTP 403. Read the verdict per contribution-flow.md § "GitHub and git traps", at most
   once a minute, one watcher per PR, never `gh pr checks` in a loop, and check `gh api rate_limit`
   when watchers fail oddly. To add a commit to a lane's branch yourself, never in the lane's
   worktree or the main clone: `git worktree add --detach <tmp> origin/<branch>`, make the edit,
   commit, `git push origin HEAD:refs/heads/<branch>` (a fast-forward), then `git worktree remove
   --force <tmp>`, and tell the lane with SendMessage to `git fetch && git merge --ff-only
   origin/<branch>` before its next commit. Do it only while the lane has pushed everything;
   otherwise the push rejects or the branches diverge. Rebasing first makes the push
   non-fast-forward.
8. **Run a restructuring campaign as a chain of slices.** This is how ADR-116 WD12 (#3345, seven PRs
   in two days) ran, and it is the brief for WD9/WD10 (#3346):
   - Design in two independent passes before any code. First the strongest model consults and returns
     the interface. Then a second model critiques it blind: give it the code, not the consult's
     conclusion. WD12's critique overturned four calls: an adapter phase of thin delegators, rung
     reads that added `untyped` call sites, slice order, and two slices that recreated a rejected
     shape. Land the synthesis as an ADR amendment with an approval-queue entry, as its own PR.
   - A redesign asked for because review and implementation rounds keep circling wants one mechanism
     that removes those failure modes, not a rebuild from zero, which tends to move the same failures
     elsewhere. Brief the consult with the recurring failure modes as its target, ask for the smallest
     mechanism that removes most of them (a code-derived list gated by a spec, divergences found
     mechanically, a per-table policy, a landing criterion) and which failure each part removes.
   - Order the slices so that stateless pure moves come first. They carry no design risk, and the
     budget they free makes the seam slices small: WD12's dispatcher moves took `method_dispatcher.rb`
     from 1,880 to 603 lines before the first seam slice.
   - Start the next slice's lane while the previous PR is in CI. Branch it from that PR's head, and
     have the lane rebase onto `origin/master` after the merge and before its first push, never as a
     stacked PR.
   - Fold a review's nits into the next slice's brief instead of spending a full CI run on them.
   - Ask each lane to end its hand-back with what the next slice needs from it. Settle its open
     points in the next brief.
   - Each slice that claims no behaviour change reports the same gates: body identity, byte-identical
     output at two worker counts, `TypingState.slots` under every load path, the allocation A/B, the
     ratchet delta, the sig provenance pins, the path-listing gate files and a mutation table. Both
     the gates and the order are in #3346's comment of 2026-11-20.
9. **Route the review's scope expansion** outside the milestone, but only what was reproduced: a
   finding the reviewer ran (a command and its output, or a mutation that left the specs green). One
   the reviewer only read off the code, or marked unverified, stays a comment on the PR until someone
   reproduces it, and the report's `Not reproduced` line goes in the same comment. Six reviews on
   2026-11-12 produced five issues for six fixes, several of them unreproduced, so the backlog grew
   as fast as the lanes closed it. When a merged commit carried a `Fixes #N` for an issue the PR only
   partly fixed, reopen #N with what remains.

   A reproduced finding goes to the open issue that already tracks its mechanism, as a comment with
   the repro, and becomes a new issue only when none does. Check the issue the reviewer named, then
   search by mechanism rather than by spelling: a missed way of writing the same code is one more
   row of the existing issue, not a new one. Route only to an issue that tracks the behaviour: a
   refactor issue whose contract is "every diagnostic unchanged" closes without fixing what it was
   told. A finding that is severe, or that a lane could fix on its own without waiting for the
   umbrella's decision (a `ready-for-human` umbrella waits for one), still becomes its own issue, with
   a comment on the umbrella linking it. The umbrella that collects the most is #601 (a mutation or
   escape the floors do not see): on 2026-12-01 one open issue mentioned it, though a hand
   classification of the backlog put about 80 in its mechanism.

## Workflow runs

A Claude Code `Workflow` resume replays a finished `agent()` call by a hash of its `(prompt, opts)`.
Adding `model:` or `effort:` to a stage's call changes that key for every agent in the stage, so the
resume re-runs the ones that succeeded too; the journal records only the opaque hash, so failed
entries cannot be re-targeted alone. In a September 2026 ADR audit a spend limit killed 168 of 436
agents, and switching the verify stage's model on resume re-ran all 391 verifiers instead of the 167
outstanding. Choose each stage's model before the first run; after a limit kill, resume unchanged
first, and change a stage's options only when the whole stage is worth re-running. A stage whose
verifiers all failed leaves its findings CONFIRMED with zero votes (`refutations: []` reads the same
as verified clean), so check the failure list against the verdicts before trusting them.

## Lane contract

The lane contract is the [`rigor-lane`](../../.claude/skills/rigor-lane/SKILL.md) skill: scope,
environment, gate, mutation table, honest gates, engine cost, reach, claims, decisions, closing
keywords and the hand-back report. Change it there; a second copy here drifts.

## Reviewer contract

The reviewer contract is the [`rigor-reviewer`](../../.claude/skills/rigor-reviewer/SKILL.md) skill:
the read-only review worktree, probes against Ruby, the precision half, proving the specs, naming the
class, severity, delta rounds and the fixed report. Change it there; a second copy here drifts.

**Review tiers** (maintainer's ruling, 2026-12-11: the strongest model is not a gate on every merge).
This section is the one place the boundary is defined; other files point here. The reviewer's model
follows the same line as step 4's lane routing:

- **Strong tier**, the strongest model the harness offers at high effort (the current Claude Opus or
  Claude Fable under Claude Code; `muse-wonder-1.0` under Muse Code), for:
  - a PR that changes Ruby semantics, cache or incremental soundness, or anything step 4 routes to the
    strongest model;
  - a PR that edits the reviewer contract, a gate, or agent guidance whose misreading leads an agent into
    a wrong irreversible or gate-skipping action. A *gate* is a script, workflow or spec that decides
    whether a change lands or a release ships (`bin/land-pr`, `bin/ci-required`,
    `agents/pi-harness/scripts/land-when-green.sh`, `land-approved.sh` and `check-approvals.rb` beside it,
    `.github/workflows/`, the gate specs, and the spec
    selection behind `make verify-quick` and `make verify-changed`). *Guidance of that kind* is anything in
    the self-check scope of contribution-flow.md step 1 (`AGENTS.md`, `CLAUDE.md`, `docs/agents/`, ADRs,
    skills, `.takt/` and `.github/workflows/` workflows, scripts a gate runs) where it governs landing,
    merging, claims, release or these tiers, including this section;
  - the fresh convergence review at four reports.
- **Standard tier**, a capable mid-tier model at high effort (the current Claude Sonnet under Claude Code;
  `muse-spark-1.3` under Muse Code): every other PR, including documentation, skill and script changes
  that touch none of the above. The review is no lighter in shape (the same skill, brief, floor and fixed
  report) and is still never skipped.

When unsure which tier a PR belongs to, take the strong one. A consult on a hard problem before or during
a lane belongs to the strong tier too; it is not a review. Under Muse Code, `bin/muse-lane --review <pr>`
picks the standard tier by itself only when every changed path is in `docs/manual/`, `docs/handbook/`,
`docs/notes/` or `changelog.d/`, is `docs/types.md` or a root `README*.md`, or is Markdown under `editors/`
(agent guidance files excepted), and the strong tier otherwise; the coordinator says `--tier standard` or
`--tier strong` when they judge it differently. `bin/muse-lane --consult <question-file>` puts a question to `muse-wonder-1.0` with workspace
writes and the shell disabled.

If a standard-tier review reports a severe defect in a class the strong tier owns, the lane fixes it
first, and then one fresh strong-tier review runs on the fixed head as a new review, not a delta round
of the earlier one. Its brief carries contribution-flow.md step 5's list of the findings so far, and it
confirms each earlier finding is fixed. It counts as one more report toward the four, and the delta rounds that follow go to
it. The earlier reviewer does not review the same head again.

The reviewer is a fresh agent that did not write the change. Its brief gives
the base commit, the PR and its issue, any edge-case table from coordinator step 2, and a first line
telling it to load the skill. It also carries this floor inline, for a reviewer that cannot load the
skill: every command through `bin/dev` (`nix develop --command` in a tree without it); no commits,
pushes or comments on the PR, and no edit to a tracked file except a temporary one in the review
worktree that removes part of the fix and is undone; never `make verify`, `make check` or the whole suite; `references/` read-only; and "if the skill does not
load, read it with `git show origin/master:.claude/skills/rigor-reviewer/SKILL.md`; if that fails,
stop and report". **When the PR edits the reviewer contract itself** — that skill, or the Pi harness
and takt files that point at its § Report — the brief says to read the contract from `origin/master`
instead of loading it, because a harness loads a skill from the tree it runs in, and that tree is the
head under review: the change would otherwise set the rules for its own review. The reviewer says in
its verdict line which copy it followed. The v0.4.7 window (2026-10-24 to 11-03) is why the contract moved: while it lived
only in this file, reviewers stopped opening with the fixed `Severe N | …` line after about 11-01
and returned prose (#2333).

## When a lane has ended or died

A fix round or a ruling goes to the lane that wrote the PR, even after it has handed back: resume it
with SendMessage. A bare rebase of an ended lane stays step 7's: run `bin/lane-push` in its worktree
yourself. Only when a resume fails (its session ended, an API error killed it, or it died before any
handback) does a new agent take the lane over, and it takes it over rather than starting fresh.
First confirm the old lane is gone (`ListAgents`, or the session list): a failed SendMessage can be
the coordinator's own API error while the lane still runs, and two writers in one worktree race.

The takeover brief is a lane brief (step 5) with these overrides and additions:

- It skips the `rigor-lane` skill's "Before you write code": the PR and the worktree exist, and the
  premise was checked when the lane started. It works in the old lane's worktree; when that is gone,
  `bin/dev bin/rigor-worktree <branch> origin/<branch>` checks the pushed branch out
  again (the start point is ignored when the local branch still exists).
- It runs `git fetch`, then reads `git status` and `git log --oneline origin/<branch>...HEAD` before
  changing anything. With the old lane's leftovers still uncommitted, `git merge --ff-only
  origin/<branch>` picks up a coordinator fix-up that step 7's procedure pushed to the remote only.
  When the fast-forward fails (local and remote diverge, or a leftover overlaps the fix-up), it stops
  and reports; it never resets. Then the leftovers are deliberately committed or discarded (never
  `git stash`), and the report's `Open` line says which.
- It carries what has landed so far (the PR body, the last report, `git log origin/master..`), every
  open review finding and ruling, quoted, and the approaches already withdrawn.

It pushes with `bin/lane-push` and reports in the `rigor-lane` shape like any lane; its `PR:` line is
the existing PR. The v0.4.7 window
measured why: four fresh fixers started on PRs whose lane had finished (#2454, #2584, #2594, #2587),
against one in v0.4.6, and lanes #2503 and #2505, killed in an API outage, were redone by agents that
re-derived the work (#2333).

A takt PR has no lane to resume, so its fix round always takes this path
([maintainer's ruling](https://github.com/rigortype/rigor/issues/2890#issuecomment-6897951109),
2026-11-15). Make the brief a takeover brief, with the PR, its issue and the review report quoted,
and with these changes:

- Before spawning, confirm that no takt task is still running for that issue. Check with
  `agents/pi-harness/scripts/takt-status.sh` or `takt-ledger.sh`, as the old lane's check above
  does.
- The fixer works in the takt worktree. When that is gone, it uses a `bin/rigor-worktree` checkout
  of the branch.
- From a takt worktree it pushes with `agents/pi-harness/scripts/takt-lane-push.sh <worktree>`
  after committing, not `bin/lane-push`. A takt worktree marks `.takt/` files skip-worktree, so
  `bin/lane-push` stops mid-rebase once `master` has changed one (`takt-lane-push.sh`'s header).
- Route its model by step 4, with the findings as the lane's work.

In the v0.4.8 window all five fresh fixers were for takt PRs (#3075, #3079, #3119, #3132, #3140).
The 24 takt PRs drew one severe finding between them, so most of these fixes are contained work.
