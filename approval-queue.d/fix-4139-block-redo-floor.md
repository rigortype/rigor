# A `redo` in a block body marks what it writes and changes no type

- **PR:** [#4338](https://github.com/rigortype/rigor/pull/4338)
- **Issue:** [#4139](https://github.com/rigortype/rigor/issues/4139)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

No block pass follows the back edge of a `redo` in a block or lambda body, so a captured variable the body writes keeps its old type and rules fold on it. The issue did not say whether the engine must follow the edge, give up the type, or only stop reporting on it.

## Options and trade-offs

- Floor: read every captured name the body writes as `untyped`. It removed the stale reports, and over the measured programs it added 70 rows that master does not make, since a test of an unknown value keeps both arms.
- Mark: keep the type and withhold reports on a marked local or instance variable. It adds no row. The type stays wrong where Ruby ran the body again, and a global, class variable or larger expression is still reported.
- Mark, with a block's own value taking the mark only from what the block answers: over the same programs it brought back 52 rows that held when the program ran and 24 false ones.

## Decision

The mark, with the three call rules declining on a plain read of a variable marked for this reason. Adding no row to a program Ruby runs outweighs the precision of the floor, and `redo` is rare enough that the call rules declining costs little.

## To undo

Make `Inference::BlockRedoDoubt.apply` floor the captured names where it now marks them for `:redo`, and take the `redo` row out of `DECLINING_RULES` in `Inference::ReportDoubt`. Only `:redo` takes the floor; other reasons keep the mark. The specs that pin the mark change with it: "changes no type" in `block_redo_doubt_spec.rb` and the examples of `report_doubt_spec.rb` that use `:redo`. The mark of the same table for slot narrowings does not depend on this.
