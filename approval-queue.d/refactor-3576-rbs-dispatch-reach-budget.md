# `rbs_dispatch.rb` gets a 1,100-line budget row while `Reach` and `RULES` sit in it, until P1 moves them out

- **PR:** [#3576](https://github.com/rigortype/rigor/issues/3576) (Draft PR link added on push)
- **Issue:** [#3576](https://github.com/rigortype/rigor/issues/3576)
- **Class:** gate-row
- **Precedent:** [#3428](https://github.com/rigortype/rigor/pull/3428)
- **Decided:** 2026-12-04

## Background

S1 extracts `Reach` in place (moving it out of the file is P1, out of S1's scope) and moves `RULES` from
`dispatch_parity_spec.rb` into it, as the design record's module map says. `rbs_dispatch.rb` goes from 866 lines to
1,032, over the 1,000 lines at which `spec/docs/lib_file_budgets_spec.rb` requires a row. The design record's slice
table expected about 1,050 lines after S1; its I10 says the row "drops each slice", which F1 had already met by
leaving no row at all.

## Options and trade-offs

- Trim comments and the `RULES` table's layout until the file is under 1,000: the code would take a shape chosen for
  the gate, which the lane rules forbid, and P1 removes the lines anyway.
- Put `RULES` (or `Reach`) in its own file now: that is P1's move, which the issue puts out of scope.
- A row at the smallest multiple of 100 that holds the file (1,100), for one slice.

## Decision

The row. It is temporary: P1 moves `Reach`, `ReturnTranslation` and `BlockProbe` out (about 400 lines left) and
deletes it, which is where #3487's "no budget row for `rbs_dispatch.rb`" is met.

## To undo

Delete the row once the file is under 1,000 lines (P1).
