<!--
The session handoff (ADR-98). It answers ONE question: what should the next session do?

- REPLACE this file's content when you take work across the finish line; never append under it.
  Anything that would outlive two sessions does not belong here: backlog → a GitHub issue
  (docs/agents/issue-tracker.md), operational pitfalls → the workflow's skill, decisions → an ADR,
  measurements → docs/notes/, shipped → CHANGELOG.md.
- Hard cap: 120 lines, enforced by spec/docs/agent_index_spec.rb. Compress, do not append.
- Verify a claim before carrying it forward, by the thing that decides rather than a proxy —
  including claims in THIS file. Three sessions running, its own pointers have been wrong.
-->


# Current Work — Session Handoff

Transient; replaced wholesale. Backlog lives in GitHub Issues, release planning in Milestones.
If this file disagrees with an ADR, the CHANGELOG, or an issue, this file is the one that is wrong.

## State at 2026-12-13: v0.5.1, the systemic engine fixes

v0.5.0 shipped on 2026-12-10. Since then only small fixes have landed, with their fragments in
`changelog.d/`. `approval-queue.d/` holds two entries the maintainer has not ratified,
`ci-split-memo-audit.md` and `land-pr-review-report-cap.md`.

**The maintainer set the v0.5.1 milestone on 2026-12-13: 50 issues, four campaigns.** Each campaign has one
root cause, a ratified design, and its first slices on `master`. The slice tables are in the ADRs;
#3773's is in the issue.

| Campaign | Root cause | Landed | Next slice |
|---|---|---|---|
| #3789, [ADR-139](adr/139-control-flow-edges-from-source-scopes.md) | Control-flow edges patch names a write scan found, not the scopes evaluation produced | E0 (#3793), E1 (#3806) | E2: rescue and rescue modifier |
| #3790, [ADR-140](adr/140-overload-selection-by-reach.md) | Overloads are chosen by list position | S0 (#3791), S1 (#3802): the `ParamOverlap` oracle, with no caller | S2: the block probe; fixes the false positive #2823 |
| #3773, [ADR-101](adr/101-optimistic-carrier-branch-elision.md) | The optimistic-read mark is lost, so a flow rule folds a predicate `nil` still reaches | S0 and the matrix (#3780), S2 (#3817) | S3: one certainty gate; #1177 part 2 |
| #3779, [ADR-138](adr/138-run-points-and-deferred-entry.md) | A deferred body is read with the facts of its creation point | R0 (#3781), R1 (#3815) | R2a: lambdas and stored blocks; closes #3751. R3: neutral extraction |

Each remaining behaviour slice changes answers. Whether the release waits for all 50 is not decided; ask the
maintainer before moving an unfinished slice and its issues to v0.5.x.

**Outside v0.5.1:**

- ADR-137 surface writes (#3774): S2 to S8 stay on v0.5.x, and most issues it covers are on v0.6.0.
- Alias and mutation tracking (#601, #2499): it waits for ADR-135's grant work on v0.6.0.
- #3721, #3750 and #3755 belong to these campaigns but stay on v0.6.0. ADR-140 S7 and ADR-138 R6 name
  them, so settle the milestone when one of those slices starts.

## Before starting a slice

- **Claims.** The "Triage" session took over #3773, #3789 and #3790 on 2026-12-13, with #2823 and #1177.
  #3779 and #3751 are still held by session `923bb6ba`, which ended on 2026-12-10 with its
  work landed, so they can be stolen when R2a or R3 starts.
- **Shared files.** E2 and R2a both edit `statement_evaluator.rb`, so run them one after the other.
- **S2 of #3790 is two PRs:** the walk behind specs with no caller, then the wiring, so the answer census
  shows the wiring alone.
- **#3773 has a slice its table omits.** S11 covers the global, constant and constant-path stores; it is in
  the issue's comments. The element-read folds S2 declined are pinned "flip at S8".
- **E4 of #3789 decides how far E5 to E7 go,** from its measured pass counts. Do not plan them earlier.
- **Gates.** The matrices (`edge_matrix`, `run_point_matrix`, `optimistic_doubt_matrix`) pin today's wrong
  answers by issue number; a slice flips the pins it fixes. Each ADR names its corpus measurements.
  - #3829: `dynamic_call_share` sits close to its pin, so a slice that answers `Dynamic` can fail it.
  - #3836: 17 `--incremental` examples raise KeyMismatch under the memo audit, which CI does not run on them.

## Next

1. Three lanes started on 2026-12-13, each ending at a Draft PR for review: E2 (`adr139-e2-rescue-edges`),
   the first PR of S2 (`adr140-s2a-reach-walk`) and S3 (`adr101-s3-certainty-gate`). Check those branches
   before starting any of them again. R3 (#3779) can start beside them; R2a follows E2.
2. Open fix PRs #3972 to #3975 and #3977 to #3980 belong to another session. Check their claims
   before touching them.
3. Only an explicit `/rigor-release-prep` starts the v0.5.1 release.
