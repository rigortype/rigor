# Issue #4086 is closed at the `Dynamic[top]` floor, without its `String?` reading or a group count for constants

- **PR:** [#4322](https://github.com/rigortype/rigor/pull/4322)
- **Issue:** [#4086](https://github.com/rigortype/rigor/issues/4086)
- **Class:** scope
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

Issue #4086 asks a match group read in a clause whose Regexp is not a literal to read `String?`. The shapes it reported
already read `Dynamic[top]`, except `in ^pat`, which this PR covers.

## Options and trade-offs

- Read `String?`. It reports `possible nil receiver` on `when WRE then w = $1; w.upcase`, which Ruby runs.
- Read a resolved Regexp constant's groups as a literal's. That is new precision rather than a fix.
- Close at the floor. A group the pattern does not set reads `Dynamic[top]`, so a use of it is not reported.

## Decision

Close at the floor and decline both asks. The floor itself can report a correct program: a value assigned under `if $1`
after a floored clause may be `nil` to the analysis. The group count can be filed on its own.

## To undo

Reopen #4086, or file the group count as a precision issue: it would bind a value-pinned Regexp constant's `when` and
`in` clause as a literal's, from `Narrowing.apply_when_regex_globals` and `Narrowing.in_pattern_regex_scopes`.
