# The line budget of `lib/rigor/analysis/incremental_session.rb` rises from 2100 to 2200

- **PR:** [#3600](https://github.com/rigortype/rigor/pull/3600)
- **Issue:** [#3537](https://github.com/rigortype/rigor/issues/3537)
- **Class:** gate-row
- **Precedent:** [#3428](https://github.com/rigortype/rigor/pull/3428)
- **Decided:** 2026-12-03

## Background

`spec/docs/lib_file_budgets_spec.rb` (ADR-116 WD0) holds every `lib/` file of 1,000 lines or more to a budget in
`spec/docs/lib_file_budgets.yml`. After #3592 landed, `incremental_session.rb` on `master` was 2100 lines, exactly
its budget. #3537 adds three lines to it: the recheck's scan passes each file's parse context to the def
fingerprint, as the seed bundle and the runner do. The rebased branch is 2103 lines and the gate failed. The lane's
brief authorised no gate row, and the review asked for one push with nothing beyond its findings.

## Options and trade-offs

- **Raise the row to 2200 (taken).** What the gate's message asks for when a file outgrows its budget: the smallest
  multiple of 100 that holds the file, with the reason in the PR body. It leaves 97 lines of slack in a file
  ADR-116 wants smaller.
- **Trim three lines elsewhere in the change.** Possible only by dropping the comment that says why the scan takes
  the context and folding a call onto a 144-column line, which is code shaped by the gate.
- **Move the fingerprint fold out of the session.** `IncrementalSession#fold_symbol_fingerprints` and
  `Runner#collect_symbol_fingerprints` walk the same two tables, and one shared function would shrink both files.
  It is the right direction under ADR-116 C3 and a refactor of two hot files, well outside a review-round push.

## Decision

The row is 2200. #3428 raised `scope_indexer/class_ivar_index.rb` from 2000 to 2100 in the same way, inside the fix
that outgrew it, and fits exactly. The file was at its limit before this change; any addition to it needed this row
or a split.

## To undo

Lower the row to 2100 once the file is back under it. Merging the two fingerprint folds (the third option above) is
the split that would do it.
