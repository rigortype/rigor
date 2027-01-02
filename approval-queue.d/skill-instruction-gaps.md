# `Severe remaining` leaves out a severe finding that is pre-existing and no more reachable

- **PR:** [#4580](https://github.com/rigortype/rigor/pull/4580)
- **Issue:** none
- **Class:** process
- **Precedent:** none — sets one
- **Decided:** 2027-01-02

## Background

The reviewer's report opens with a count of findings by severity and then answers
`Severe remaining: yes | no`, which the landing steps read. The skill said that a pre-existing finding
is counted in the first line and not fixed in the PR, and did not say which answer it gives on the
second line. Reviewers differed: 17 posted reports on 13 PRs between 2026-11-20 and 2027-01-02 counted a
pre-existing severe finding and answered `no`, and one on
[#4213](https://github.com/rigortype/rigor/pull/4213) answered `yes` for pre-existing residue alone.

## Options and trade-offs

- **Every severe finding makes it `yes`.** Simple, but a finding the PR is told not to fix would then
  hold the PR for good.
- **Only a severe finding this PR has to fix makes it `yes`.** The line then answers whether the PR can
  land. The cost is that it rests on the reviewer's judgment of introduced against pre-existing.

## Decision

The second, which is what most reports already did. A pre-existing finding the change makes reachable
more often counts as one the PR has to fix, and a reviewer who cannot tell answers `yes`. The severe
finding stays in the first line's count, so a check that reads the count, such as
`agents/pi-harness/scripts/check-approvals.rb`, still refuses the head.

## To undo

Remove the `Severe remaining` bullet from `.claude/skills/rigor-reviewer/SKILL.md`. Nothing else
depends on it.
