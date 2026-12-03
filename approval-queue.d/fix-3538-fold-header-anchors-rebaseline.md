# A moved header anchor re-analyses the whole project, not a closure

- **PR:** [#3621](https://github.com/rigortype/rigor/pull/3621)
- **Issue:** [#3538](https://github.com/rigortype/rigor/issues/3538)
- **Class:** open-choice
- **Precedent:** [#2286](https://github.com/rigortype/rigor/pull/2286)
- **Decided:** 2026-12-03

## Background

`class Outer::Leaf` written inside `module Wrap` reopens `::Outer::Leaf` unless a `Wrap::Outer` exists. The
cross-file fold decides which from every declared name of the project, and #3538 is the warm `--incremental` run
that kept the old answer when another file started declaring `Wrap::Outer`. The fold now publishes what it settled
(the header anchors) and the snapshot stores them, so a recheck can see that a row moved. The coordinator settled
that the fix fails toward re-checking and that the header's file and its readers must be re-checked. Neither the
issue nor ADR-134 slice F4 says how the readers are found.

## Options and trade-offs

- **Re-analyse the project when the anchors differ (taken).** One comparison of two small tables after the
  narrowed run, and a full baseline when they differ. It cannot miss a reader. It costs a full run for an edit
  that moves a row, after the narrowed run that discovered it.
- **A closure: the header's file, its file-level and ancestry dependents, and the name-keyed readers of every
  class and constant it declares.** Cheaper when a row moves. A moved row re-keys one class in every project table
  at once (defs, ancestry, visibilities, constants, class marks, member layouts, and every class nested under
  it), and each of those tables has its own reader edge with its own key (`class:`, `constant:`, `method:`,
  `mark:`, `mixin:`, the defined-name and visibility kinds). The diffs that fire those keys compare each file's
  tables by the names the file's walk recorded, which a re-anchoring does not change, so each kind would need a
  second, rename-aware producer. A kind left out is a stale answer of the kind this issue fixes.
- **Predict the move before the run** from the class-declaration diff. It would save the narrowed run, and needs
  the new world's declared names before the fold has run.

## Decision

The project is re-analysed. A row moves when the declaration of the namespace a compact header resolves through
appears in or vanishes from the project while a top-level class of the same leading name is declared, and when a
re-anchored compact header is itself added to or removed from the project, so writing or deleting such a header
also costs a full re-analysis. Both are rare:
3,355 files of the Mastodon survey checkout hold one re-anchored header, Rigor's own `lib` none, and five other
survey projects none. The coarse answer is therefore paid rarely, and the precise one would add a producer per
edge kind to code ADR-134 slice S5b replaces. #2286 is the same shape: a surface built inside the run (the
synthetic-method index) is compared after the narrowed run and a move re-baselines.

## To undo

Replace `IncrementalSession#run_surfaces_moved?`'s use of `HeaderAnchors#moved?` with a closure producer, keeping
the stored table. `spec/rigor/analysis/header_anchor_incremental_spec.rb` holds the battery a closure must still
answer as a cold run does; its "re-analyses nothing on an unchanged tree" and guard examples do not depend on the
choice.
