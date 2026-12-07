# The position index carries the fold its scope was seeded from, with the `Data` member row marked as its siblings are

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** gate-row
- **Precedent:** [#2221](https://github.com/rigortype/rigor/pull/2221)
- **Decided:** 2026-12-05

## Background

The typed lane reaches the typed buffer through `ProjectContext#with_scope_index`, which yields a `PositionIndex` (parse, seeded scope, index). It also reads sites, which come from the fold's per-file bundles, and the specification says a provider must not fold a second time for them. The index held the scope and not the fold it was seeded from, so the lane had no fold to read without folding again; the design record says "ADR-134's WD7 makes the same fold-view change, so whichever lands second reuses the first".

## Options and trade-offs

- **Fold again in the lane.** Two folds per typed request on a cache miss, one on a hit, and a site reader over a fold its scope was not seeded from.
- **Carry the fold on `PositionIndex`.** The cache builds it from `ProjectContext#fold_view_for` (scope and fold from one fold) and keeps both. The member adds one row to the hand-written `PositionIndex` block of the signature file, whose three siblings carry the `# sig-gen gap: #1150` marker (`Data.define` members carry no type); the fold's class has no signature, so the row is `untyped`.

## Decision

Carry the fold, and mark the row as its siblings are: the gap is the same one, and no row of the file becomes unmarked residue.

The precedent is #2221, which declared `OptimisticOrigin::BoundMark`'s `Data.define` members in `sig/` behind
`# sig-gen gap: #1150` markers. The fit is exact: the same gap, the same kind of member row, the same marker.

## To undo

Drop `fold` from `PositionIndex` and its row; `PositionIndexCache.new(fold_view:)` goes back to `seeded_scope:`, and the typed lane folds for its sites.
