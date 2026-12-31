# A pattern value that may be a Regexp marks the match globals instead of reading them as untyped

- **PR:** [#4322](https://github.com/rigortype/rigor/pull/4322)
- **Issue:** [#4149](https://github.com/rigortype/rigor/issues/4149)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-26

## Background

A value in an `in` or `=>` pattern is matched with `===`, which rebinds `$~` when the value is a Regexp. The issue left
open what the match globals read afterwards.

## Options and trade-offs

- Read them as `Dynamic[top]`. A test on the unknown value then narrows it, so a guard that cannot hold on the matched
  text reads as one that can, and both arms of a test reach the values assigned under it. Over the review programs this
  added 493 `possible nil receiver` and 441 `undefined method` rows.
- Keep the types and mark the globals, so that no report rests on a read of one. Over the same programs it added no row.
  It keeps the earlier type on display, and it does not follow a value through a branch (`x = 1 unless $1; x + 1`), a
  block parameter or a literal that holds it (`{ a: $1 }`). `def.return-type-mismatch` and `call.raise-non-exception`
  do not ask the mark and still report over a marked read, as before. A `when` whose test reassigns the subject takes
  the mark whatever its other conditions are, so a true report is lost there even with no possible Regexp.

## Decision

The mark. It added no row, and in the trial (both built on `3a2f4606a`) it lost 775 of the reports that running the
programs bore out where the other option lost 1,073. Which values count as a possible Regexp is the same under both.

## To undo

Revert the pull request.
