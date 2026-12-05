# A MatchData group read whose pattern the engine cannot read keeps core RBS's `String`

- **PR:** [#3741](https://github.com/rigortype/rigor/pull/3741)
- **Issue:** [#3735](https://github.com/rigortype/rigor/issues/3735)
- **Class:** open-choice
- **Precedent:** [#1381](https://github.com/rigortype/rigor/issues/1381)
- **Decided:** 2026-12-05

## Background

Issue #3735 asks `MatchData#[]` with a constant index or name to read `String` only for a group the pattern sets on
every match. It also says an unknown name or index "falls back to the RBS answer (`String?`)". But core RBS declares
`(capture backref, ?nil) -> String` under `%a{implicitly-returns-nil}`, and the inference-engine spec has the engine
read past that annotation, so the RBS answer is `String`. The change therefore had to decide what a read gets when
the engine cannot read the match's pattern.

## Options and trade-offs

- Read every group `String?` where the pattern is unknown, as `$N` already reads. This matches the issue's wording.
  On Redmine it added a `call.possible-nil-receiver` at `application_helper.rb:1371`: a `$~[:leading]` read inside
  `gsub!(LINKS_RE)`, which the code guards through `tag_content` in a way the engine cannot see.
- Keep RBS's `String` wherever the pattern is unknown. The change then only adds precision where the engine reads the
  pattern. To widen that reach, the group walker learns to read extended (`x`) patterns, which it declined before.

## Decision

The second option, on the coordinator's ruling on PR #3741 that false positives outrank. A read answers from the
pattern's groups only where the match edge read the pattern. The edge binds a `$~()` slot to say so. Anywhere else,
`$~[...]`, `Regexp.last_match(:name)` and a local's `m[...]` keep the RBS answer.

## To undo

To read unknown-pattern reads as `String?`, drop the `RegexpFolding.pattern_read?` gate in
`MatchDataFolding#group_set_reader` and `RegexpFolding.fold_last_match_group`. The Redmine row above comes back.
