# The line budget of `lib/rigor/inference/expression_typer.rb` rises from 5700 to 5800

- **PR:** [#3628](https://github.com/rigortype/rigor/pull/3628)
- **Issue:** [#3534](https://github.com/rigortype/rigor/issues/3534)
- **Class:** gate-row
- **Precedent:** [#3428](https://github.com/rigortype/rigor/pull/3428)
- **Decided:** 2026-12-03

## Background

`spec/docs/lib_file_budgets_spec.rb` (ADR-116 WD0) holds every `lib/` file of 1,000 lines or more to a budget in
`spec/docs/lib_file_budgets.yml`. `expression_typer.rb` on `master` was 5700 lines, exactly its budget. The
unique-borrow fix changes `positional_correspondence` in that file, and its first form added 99 lines there.

## Options and trade-offs

- **Move the new code out and raise the row for what remains (taken).** The gate that decides whether a call
  could have a shared argument, and the floor of the argument types, read only the call, the types and the scope.
  They moved to `alias_mutation_floor/borrowed_arguments.rb` behind `AliasMutationFloor.shared_arguments` and
  `.floor_shared_arguments`. The typer keeps the two calls, a three-line comment and the element floor of a
  literal splat: 5708 lines, so the row is 5800, the smallest multiple of 100 that holds it.
- **Raise the row and leave the code in the typer.** 5799 lines against 5800, one line of slack, in a file
  ADR-116 wants smaller.
- **Trim eight lines elsewhere in the typer.** Nothing in the change can give them up: dropping the comment and
  joining lines would still leave it over, and trimming unrelated code is outside the issue.

## Decision

The row is 5800. #3428 raised `scope_indexer/class_ivar_index.rb` from 2000 to 2100 inside the fix that outgrew
it, and #3600 (980ccd8de) did the same for `incremental_session.rb`, a file that was also exactly at its budget;
that entry is still in this queue, so #3428 is the precedent named. The file was at its limit before this
change, and any addition needed this row or a split.

## To undo

Lower the row to 5700 once the file is back under it; any ADR-116 extraction from the typer of eight lines or
more does it.
