# MethodLookup's boundary: rbs_instance_ancestor_names and the two allow-list constants move, object_surface? goes private

- **PR:** [#3617](https://github.com/rigortype/rigor/pull/3617)
- **Issue:** [#3572](https://github.com/rigortype/rigor/issues/3572)
- **Class:** open-choice
- **Precedent:** [#3363](https://github.com/rigortype/rigor/pull/3363)
- **Decided:** 2026-12-03

## Background

Slice M1 of ADR-116 WD14 moves `RbsDispatch`'s method lookup into `RbsDispatch::MethodLookup` as a pure move. The
amendment names what the module holds (`lookup_method` and its arms, the three lookup memos, the extend bridge,
`def_declaration`), and the design record's module map adds `rbs_instance_ancestor_names` to its public list. Four
details were left to the slice: whether `rbs_instance_ancestor_names` moves now although its third reader
(`project_defines_array_conversion?`) stays until M3; where `ALLOWED_RBS_COMPLETE_ANCESTORS` and
`OBJECT_SURFACE_OWNERS` live; what becomes of `object_surface?`, a public `module_function` that only
`def_declaration` calls; and where the new file is required, which decides the `TypingState` slot order (I9).

## Options and trade-offs

- `rbs_instance_ancestor_names`: leave it on `RbsDispatch` until M3, which makes the moved
  `returns_the_walked_ancestry?` and `project_patched_through_ancestors?` name `RbsDispatch` (against I1); or move it
  with them, so the array-conversion code that stays reads it as `MethodLookup.rbs_instance_ancestor_names` until M3
  moves that code out too.
- The two constants: leave them on `RbsDispatch`, where the nested module would still find them lexically (and name
  the tier, against I1); or move them with their only readers. `ALLOWED_RBS_COMPLETE_ANCESTORS` was public, but
  nothing outside the tier reads it (`git grep` over `lib`, `spec`, `plugins`, `examples`, `tool`).
- `object_surface?`: keep it public, which widens `MethodLookup`'s public list beyond the module map's three; or make
  it private, which shrinks `RbsDispatch`'s list by a name no caller used (I2 allows shrinking).
- The require: at the end of `rbs_dispatch.rb`'s requires, so the three memos are declared at the point they were
  before (after every file `rbs_dispatch.rb` requires, ahead of nothing else that declares a slot), or anywhere else,
  which can reorder `TypingState.slots`.

## Decision

Move `rbs_instance_ancestor_names` and both constants with their readers, make `object_surface?` private, and require
`rbs_dispatch/method_lookup` last among `rbs_dispatch.rb`'s requires. `MethodLookup` then names nothing of
`RbsDispatch`, its public list is the module map's three (`lookup_method`, `def_declaration`,
`rbs_instance_ancestor_names`), and gate C's `--load-paths` reports the same slot names in the same order per load
path at base and head. The file sits at `method_dispatcher/rbs_dispatch/method_lookup.rb`, as the nested modules of
`expression_typer.rb` and `scope_indexer.rb` sit under a directory named after their file.

## To undo

Move the two constants and `rbs_instance_ancestor_names` back onto `RbsDispatch` and requalify their readers; make
`object_surface?` public again. M3 (`Inference::ArrayConversion`) reads `MethodLookup.rbs_instance_ancestor_names`
from this slice on.
