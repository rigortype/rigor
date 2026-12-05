# A MatchData group read the engine cannot tie to a pattern keeps core RBS's `String`, except on the frame's proven match

- **PR:** [#3741](https://github.com/rigortype/rigor/pull/3741)
- **Issue:** [#3735](https://github.com/rigortype/rigor/issues/3735)
- **Class:** open-choice
- **Precedent:** [#1381](https://github.com/rigortype/rigor/issues/1381)
- **Decided:** 2026-12-05

## Background

Issue #3735 asks `MatchData#[]` with a constant index or name to read `String` only for a group the pattern sets on
every match, and says an unknown name or index "falls back to the RBS answer (`String?`)". Core RBS does not answer
`String?`: it declares `(capture backref, ?nil) -> String` under `%a{implicitly-returns-nil}`, and
`docs/internal-spec/inference-engine.md` requires `RbsDispatch` to read past that annotation. So "keep the RBS answer"
and "answer `String?`" disagree for every read whose pattern the engine does not know, and the change had to pick.

## Options and trade-offs

- Answer `String?` for every unknown read. Matches the issue's wording, but turns every `m[1]` on a MatchData the
  engine did not see made (a parameter, a method's return, a copy, an interpolated or `x`-flagged pattern) into a
  nilable read, which reports `call.possible-nil-receiver` on correct code that matches a required group. This is the
  same trade the inference-engine spec rejected for `Hash#[]` and `Array#[]`.
- Keep RBS's `String` for every unknown read. Leaves the issue's Redmine sample (`$~[:esc]` inside `gsub!(LINKS_RE)`,
  an `x`-flagged pattern) reading `String`.
- Split by what the engine knows about the frame. On the frame's proven match (`$~[...]`, `Regexp.last_match`), the
  engine already answers `$N` as `String?` for any group it did not vouch for, so `$~[n]` and `$~[:name]` read the
  same way: `String?` unless the match edge vouched for the group. A local MatchData the engine did not see made keeps
  RBS's `String`.

## Decision

The split. `$~[n]` is `$n` in Ruby, and `$n` already reads `String?` wherever the pattern is unknown, so the frame's
reads stay consistent with each other and the issue's Redmine sample reads `String?` (the code there tests the value).
A local's read has no such precedent and the spec's false-positive rule applies to it, so it keeps the RBS answer.

## To undo

To make local reads `String?` too, have `MatchDataFolding#group_set_reader` answer a never-true reader for a
`Nominal[MatchData]` local with no `MATCH_GROUPS_KNOWN` fact. To make frame reads keep RBS's `String` when the
pattern was not read, record a pattern-known slot on the match edge and decline without it.
