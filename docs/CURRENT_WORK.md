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

## State at 2026-12-08: stabilising for v0.5.0

v0.4.9 shipped on 2026-12-01; `changelog.d/` holds 70 fragments for v0.5.0. The approval queue is
empty (`approval-queue.d/` holds only its README; the last batch was ratified on 2026-12-08).

- **The v0.5.0 design programme (#3547) has landed.** Every wave slice is closed, including #409
  (effects on by default, the last engine landing), definition (143-S0 to S4) and references R0 to R3
  (#3567). What is left on the milestone from it is bookkeeping and release prep:
  - #2730 can close (its v0.5.0 part, R0 to R3, is done; the rest moved to #3568).
  - #1651: the maintainer accepted the loss on 2026-12-05. It closes at release prep after the re-run
    its last comment names.
  - #3726: `docs/UPGRADE.md` and `skills/rigor-upgrade` for a pinned bundle, written at release prep.
  - #2732 and #376 are umbrellas; move what is left of them to v0.6.0 at release prep.
- **Four campaigns opened after the plan are part-landed.** None is on a milestone, and each slice
  changes answers:
  - ADR-101 fail-closed doubt (#3773): S0 (#3780) and S2 (#3817) landed. S3, S5 to S8 and S10 are left.
    Eleven element-read folds S2 declined are pinned `[]` with "flip at S8".
  - ADR-137 surface writes (#3774): S0 (#3782) and S1 (#3814) landed; S2 to S8 are left. #3829 holds the
    `dynamic_call_share` margin S1 left.
  - ADR-139 edges from source scopes (#3789, on v0.5.0): E1 landed (#3806); E2 is left.
  - ADR-140 overloads by reach (#3790, on v0.5.0): S0 (#3791) and S1 (#3802, the oracle with no
    caller) landed; the slices that give it a caller are left.
- **ADR-141 makes the built-in `RBS::InlineParser` reader the default in v0.5.0** (#2542, #3834 requires
  `rbs` in the rbs-inline plugin). Its open follow-ups are the release's main stability risk:
  - #3828: `use Nope::*` in `sig/` takes the RBS environment down.
  - #3811: an inline buffer that fails to load is dropped silently.
  - #3812 and #3827: the generic mismatch, and member consistency without `@rbs use`.
  - #3796: synthesis drops post-required parameters, so correct calls get an arity report.
  - #3819 and #3820: sig-gen and reader gaps.
- **Open v0.5.0 engine bugs:** #3807, #3800, #3799 and #3794. The two class-mixed precision items,
  #3761 and #3763, are enhancements.
- **Gates.** The memo audit runs in about 15 minutes and has a 40-minute timeout (#3835). Open
  problems:
  - #3836: 17 `--incremental` examples raise KeyMismatch under the audit.
  - #3816: `engine_diag_diff` runs with the target's baseline, so it hides rows.
  - #3787: verify-changed selects no dispatcher specs for `contested_overloads.rb`.

## Next

1. **Fix the v0.5.0 cut before starting more lanes.** For stabilisation, the proposed rule is:
   - Land the open v0.5.0 bugs and the ADR-141 follow-ups that crash, drop input silently or report on
     correct code (#3828, #3811, #3796, #3827, #3812).
   - Leave the four campaigns' remaining behaviour slices for v0.5.x or v0.6.0, unless a slice closes a
     false positive on its own.
   - Milestone what is kept. Read `docs/agents/parallel-lanes.md` before fanning out.
2. Only an explicit `/rigor-release-prep` starts the release. Its owed items: the #1651 re-run, #3726,
   and withholding `definitionProvider` per #3547 if a definition lane regressed.
