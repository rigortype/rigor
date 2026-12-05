# ADR-135 I3's ratchet counts every symbol list and when clause in lib/ naming two or more of the table's selectors, and pins 22 still outside the table

- **PR:** [#3717](https://github.com/rigortype/rigor/pull/3717)
- **Issue:** [#3559](https://github.com/rigortype/rigor/issues/3559)
- **Class:** scope
- **Precedent:** [ADR-132](../docs/adr/132-reflective-call-view.md)
- **Decided:** 2026-12-05

## Background

Slice 135-S1 lands I3's source ratchet "at today's count of selector literals outside the table (30 lists in 15
files)". The figure is tagged [S] in the horizon note: a consult's count, never verified, and with no definition
of a list. What a list is decides both today's count and what the ratchet will catch.

## Options and trade-offs

- A list of named constants to watch: cheap, but blind to the next list anyone writes.
- A scan, in ADR-132 WD5's form, of every literal list in `lib/` (an Array literal, `Set[...]`'s arguments, a Hash
  literal's keys) whose Symbols name two or more selectors the table rows, keyed by site, with a reason on each
  row that is another vocabulary sharing the spellings. It catches any new list, at the cost of rows for unrelated
  lists (folding tables, eval and mixin lists, `$~` setters) that each carry a reason.
- Mutator names only as the vocabulary: 60 lists in 33 files on master, but blind to reader and self-returner
  lists, which I3 names too.

## Decision

The scan, over the table's selectors but the capitalised ones (`Kernel#Array` shares its spelling with the
class); a `when` clause counts as a list (the review of #3717 found 24 that name two or more of the table's
selectors). On origin/master `0b7f6f277` the scan without `when` clauses read 254 lists in 99 files; 101 lists in 42
files are object-effects lists. 135-S1 makes 81 legacy constants projections, which removes 86 of those lists from 34
files. The ratchet pins every list left, 215 at 195 sites on the head rebased onto `6af66a9a1`: the 24 `when` lists,
two lists master added to `references/mixin_scan.rb` meanwhile, and the definer lists the table's new
`Kernel#define_singleton_method` row makes visible, each with a reason. 22 lists in 20 files carry no reason:
selector lists still outside the table, mostly mixed with reflective names (`KEEPING_CALLS`,
`CalleeWriteCensus::OPAQUE`, `RemoverHolderScan::REFLECTIVE_CALLS`), class-level (`FOREIGN_PRESERVING`, the
constructors of `StoredBlockCall` and `FreshFrameBlocks`), inline in a method (`removes_nil?`, `non_empty_end?`) or a
`when` clause of a mutation seam (`ContentJoin`, `HashLookupMutation`, `SetMutation`, `RemoverNarrowing`,
`MutatedElementCensus`). Their total only goes down. The issue's "30 lists in 15 files" figure, tagged [S] in the
horizon note, is reproduced by no definition tried; the coordinator accepted this measured definition on 2026-12-05.

## To undo

Delete `spec/rigor/effects/object_effects_ratchet_spec.rb` and its two support files, or narrow the vocabulary in
`ObjectEffectsRatchetScan.vocabulary` and regenerate the rows; nothing else reads them.
