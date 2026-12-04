# The must-not-break corpus is rebuilt from the design records, one directory and one sidecar per fixture

- **PR:** [#3687](https://github.com/rigortype/rigor/pull/3687)
- **Issue:** [#3670](https://github.com/rigortype/rigor/issues/3670)
- **Class:** open-choice
- **Precedent:** [#3595](https://github.com/rigortype/rigor/pull/3595)
- **Decided:** 2026-12-04

## Background

ADR-136 WD9 names the fixtures of the must-not-break corpus at R0 but not their bytes. The red teams' fixtures were
scratch and were not preserved (`docs/notes/20261202-v050-design-rename.md`, "How this was produced"). The rename
red team's rows are described in one line each in the note's appendix; the definition red team's are carried
over in `spec/support/definition_witness_fixtures.rb` (#3595); v1's eight witnesses are known only by their names.
R2 (#3659) committed one fixture, A4, as a directory with no expectation file. The ADR does not say how a fixture
states what a run must find, refuse or label, how the edit gate 1(a) runs is written down, or how A6's five
protocol names count.

## Options and trade-offs

- **Form.** A `before/` and `after/` tree per fixture, as the red team ran them, doubles every file and lets the
  two drift apart. A sidecar that lists the edited lines keeps one tree and lets the spec apply the edit, at the
  cost of a line-based edit that renames every match on a listed line. The sidecar must sit beside the fixture
  root, not in it: the occurrence scan reads every text file under the root and would count its own
  expectations.
- **Tier-1 rows.** Recorded from the current `OccurrenceScan` and reviewed row by row, or hand-written. Recording
  pins today's output, so each row was read against `ShapeWalk`'s documented arms before it was kept.
- **Counting.** A6 as one fixture with five names, or five fixtures; `ty2` as one fixture or one per shape.
- **v1's witnesses.** Leave them out until someone finds the originals, or rebuild each from its name.

## Decision

One directory per fixture holding the program, and `<id>.yml` beside it with `source`, `shape`, `name`, `target`,
`run`, `stdout`, `edit` (`to` and the edited lines), `tier1` (every row, as `[line, shape, verdict, reason]`) and
`tier2` (`rename` disposition, `reasons`, the decisive `rows`, a `note`). A6 is five fixtures, which makes the
red team's 24 the ADR counts; `ty2` is two, one per shape, as `definition_witness_fixtures.rb` splits it. The
definition fixtures follow #3595's sources shape for shape, with each gem stand-in under `vendor/` so the scan
never reads it. v1's eight are rebuilt from their names, each a program that breaks under the edit, and the
sidecar marks them `v1 witness`. A4 stays `complete_edit`, the ADR's reading, with a note that the mentions R2
added (README, template, task symbol) make the full predicate refuse it instead; `es` and the singleton-extender
shape name no reason code, because the ADR names none. The fixtures are excluded from RuboCop, as the ADR-129
witness programs are. #3595 is the precedent for carrying red-team fixtures over shape for shape.

## To undo

Replace a sidecar's `edit` or `tier2` and its spec example follows. Rebuilding v1's witnesses from originals
replaces the eight `v1_*` directories. R3 (#3567) reads `tier2.rows` and `tier2.reasons`; R5b (#3568) reads
`tier2.rename` for gate 1(b).
