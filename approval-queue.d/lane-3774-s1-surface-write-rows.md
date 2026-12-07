# Surface-write rows (ADR-137 S1) read the plan's open shapes as below, and the gates list the classifier's spellings

- **PR:** [#3814](https://github.com/rigortype/rigor/pull/3814)
- **Issue:** [#3774](https://github.com/rigortype/rigor/issues/3774)
- **Class:** open-choice
- **Precedent:** [#3771](https://github.com/rigortype/rigor/pull/3771)
- **Decided:** 2026-12-07

## Background

Slice S1 of ADR-137 adds a per-file classifier that files one row for each site that can write a method
table or an ancestor list (`lib/rigor/inference/scope_indexer/surface_writes.rb`), carries the rows
through discovery, the seed bundle and the runner, and lists the unbounded ones in `rigor doctor`. No
reader consumes the rows yet, so no answer changes. The S1 plan on #3774 pins 37 programs. Several
shapes it did not pin, and one where two of its pins disagree, needed a reading. The classifier's new
spellings also needed rows in the reflective-spelling and object-effects ratchets, `producers.yml`, the
admission census and the spelling matrix.

## Options and trade-offs

For each shape the choice was between filing a row and filing none. A row that is not needed costs a
later reader some precision. A missing row leaves a write that no reader sees.

1. A `def` directly in a `class << expr` body whose target is not a constant.
2. `def self.x` in a dynamic body (a method or a rebinding block).
3. A `Struct.new` / `Data.define` value used as a receiver: `[:fresh, nil]`, or `[:inst, Struct]`.
4. A `refine X do` block's frame: `[:fresh, nil]`, or X.
5. Pin 21: a reflective call whose name is a local whose writes are all literals naming no rebinder.
   Pin 21 needs this call read as a non-rebinder. A general rule that a nil-named reflective call is
   a rebinder would contradict it.
6. `module_function` and the `*_class_method` setters: read their arguments like the other visibility
   verbs (a `def` argument or a nested naming call), or read only literal names.
7. A local declared in a block: use the block's write set (by Prism depth), or the method's.

## Decision

1. Files a row (`object_singleton`, or a singleton `table` row).
2. Files a row.
3. `[:fresh, nil]`.
4. `[:fresh, nil]`. Parity with the census over the witness fixtures needs it.
5. Read as a non-rebinder, as pin 21 requires.
6. Read like the other visibility verbs.
7. The block's write set.

Each choice files the row, or the wider target, wherever the plan left it open. That is the fail-closed
side ADR-137 WD2 asks for. The gate rows follow #3771, which added rows of the same kind to the same
ratchet files for its hook-escape spellings. They add the classifier's verb constants and its yielder
and closure tables as reasons, and they lift no existing pin.

## To undo

Each reading is a branch in `surface_writes/verbs.rb`, `operands.rb` or `locals.rb`, and an example in
`spec/rigor/inference/scope_indexer/surface_writes_spec.rb` pins it. Nothing reads the rows yet, so a
reversal changes only the rows and `rigor doctor`'s listing. S2, the first reader, depends on these
readings.
