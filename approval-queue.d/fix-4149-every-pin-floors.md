# Every pinned value in an `in` or `=>` pattern leaves the match globals `Dynamic[top]`, whatever its type

- **PR:** [#4322](https://github.com/rigortype/rigor/pull/4322)
- **Issue:** [#4149](https://github.com/rigortype/rigor/issues/4149)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-25

## Background

A pinned value is matched with `===`, which rebinds `$~` when the value is a Regexp. A pin of unknown type kept what an
earlier match had bound, and on the no-match edge that reported correct code. The issue left open which pins count and
what the globals read afterwards.

## Options and trade-offs

- Keep the narrowing when the pin's inferred type cannot be a Regexp. It keeps the dead-code warning on
  `case n in ^id then ... if $1` with an Integer `id`, and rests the judgement on an inferred type that can be wrong.
- Read every pin as `Dynamic[top]`. That warning is lost; `when id` already behaves this way.
- Read `String?` instead of `Dynamic[top]`. It reports `possible nil receiver` on a copy of `$1` in correct code.

## Decision

Every pin floors, to `Dynamic[top]`. The cost is one lost warning on a shape where the match was already dead code, and
a wrong judgement about a pin can then never report a correct program.

## To undo

Judge the pin's type before the floor in `Narrowing.in_pattern_regex_scopes` and
`PatternBindings.match_pattern_regex_globals`, and move the fixture rows in `in_pattern_match_globals.rb` and
`case_regex_match_globals.rb`.
