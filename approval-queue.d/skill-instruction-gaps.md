# `Severe remaining` leaves out a pre-existing severe finding the PR does not have to fix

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
pre-existing severe finding and answered `no`. Two answered `yes` for pre-existing findings alone:
[#4213](https://github.com/rigortype/rigor/pull/4213), where the finding was another spelling of the
defect the PR set out to fix, and [#4526](https://github.com/rigortype/rigor/pull/4526), where the PR
made one reachable through one more shape.

## Options and trade-offs

- **Every severe finding makes it `yes`.** Simple, but a finding the PR is told not to fix would then
  hold the PR for good.
- **Only a severe finding this PR has to fix makes it `yes`.** The line then answers whether the PR can
  land. The cost is that it rests on the reviewer's judgment of what the PR has to fix.

## Decision

The second, which fits most of the reports above. The PR has to fix a finding it introduced, a
pre-existing one it makes reachable more often, and one within what it or an issue it closes sets out
to fix, another spelling of the same defect included. A reviewer who cannot tell answers `yes`.

This is stricter than one accepted case. [#4270](https://github.com/rigortype/rigor/pull/4270) said
`Fixes #4163`, left part of that defect for #4281, and its reviewer answered `no`; the rule now gives
`yes`. Such a PR says `Refs #N` and names what it leaves, as the closing-keyword rule already asks. The severe
finding stays in the first line's count, so a check that reads the count, such as
`agents/pi-harness/scripts/check-approvals.rb`, still refuses the head.

## To undo

Remove the `Severe remaining` bullet from `.claude/skills/rigor-reviewer/SKILL.md`, and the clause
"or it falls within what the PR, or an issue it closes, sets out to fix" from the Severity bullet above
it. Nothing else depends on them.
