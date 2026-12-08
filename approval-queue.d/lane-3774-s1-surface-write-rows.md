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

1. A `def`, `alias` or `undef` directly in a `class << expr` body whose target is not a constant,
   including `class << self` inside `def self.setup`, or in a `class << Const` body opened in a method
   body or a rebinding block.
2. `def self.x` in a dynamic body (a method or a rebinding block).
3. A `Struct.new` / `Data.define` value used as a receiver: `[:fresh, nil]`, or `[:inst, Struct]`.
4. A `refine X do` block's frame: `[:fresh, nil]`, or X.
5. Pin 21: a reflective call whose name is a local whose writes are all literals naming no rebinder.
   Pin 21 needs this call read as a non-rebinder. A general rule that a nil-named reflective call is
   a rebinder would contradict it.
6. `module_function` and the `*_class_method` setters: read their arguments like the other visibility
   verbs (a `def` argument or a nested naming call), or read only literal names.
7. A local declared in a block: use the block's write set (by Prism depth), or the method's.
8. A block passed to an evaluator (`X.class_eval(&blk)`, `class_exec`, `module_eval`, `module_exec`,
   `instance_eval`, `instance_exec`) or to a class factory (`K = Class.new(&blk)`, `Module.new`,
   `Struct.new`, `Data.define`). ADR-137 does not name this shape. The block's body is not at the
   site, so nothing can be read from it: file one row with `[:every]`, or none.
9. `self` in a definer's block: `define_method`'s block, or `define_singleton_method`'s.
10. `self` at the top level, when a verb writes its singleton (`extend`, `singleton_class.include`,
    `define_singleton_method`, `instance_eval`): Object, which the program frame uses for a `def`, or
    `main`, an instance of it.
11. Which files `rigor doctor` lists. With specs in `paths:`, mastodon's listing was dominated by
    RSpec's `include(matcher)`, which no syntax rule tells apart from a module mix-in. A file-name rule
    (`*_spec.rb`, `test_*.rb`) would also drop shipped code such as rails'
    `action_view/test_case.rb`.

## Decision

1. Files a row (`object_singleton`, or a singleton `table` row), for `alias` and `undef` as for `def`.
2. Files a row.
3. `[:fresh, nil]`.
4. `[:fresh, nil]`. Parity with the census over the witness fixtures needs it.
5. Read as a non-rebinder, as pin 21 requires.
6. Read like the other visibility verbs.
7. The block's write set.
8. A `table` row with `[:every]` on the receiver, singleton side for the `instance_*` verbs, `[:top]`
   when no bound reaches the receiver. A factory's row lands on the constant its write names, or on
   `[:top]`. `rigor doctor` describes it as an evaluation.
9. `define_method`'s block runs on an instance of the definee when receiverless, and of a constant
   receiver otherwise, and on the module or a subclass of it when it writes a singleton side
   (`singleton_class.define_method`, a `class << self` body). `define_singleton_method`'s runs on its
   receiver: `self` when receiverless
   (a constant read as itself or a subclass), a constant receiver or a subclass of it. Any other
   receiver, and a receiverless one at the top level, is `[:top]`.
10. `main`: `[:inst, Object]`, an `object_singleton` row. Any singleton-side write on an instance or
    on `[:top]` is an `object_singleton` row, a `def` in `instance_eval { }` included.
11. Leave out files under `test_paths:` only, with one line under its own check id
    (`unbounded_surface_write_in_tests`) counting the sites left out. The rows are still filed for those files; only the listing
    changes.

Each choice files the row, or the wider target, wherever the plan left it open. That is the fail-closed
side ADR-137 WD2 asks for. The gate rows follow #3771, which added rows of the same kind to the same
ratchet files for its hook-escape spellings. They add the classifier's verb constants and its yielder
and closure tables as reasons, and they lift no existing pin.

One question stays open, for S5/S6. S1 files a row for `include(some_call)`, `extend(some_call)` and `prepend(some_call)` whose argument
is a call result: `[:every]`, and `[:top]` too when the receiver is unbounded. On mastodon with specs
in `paths:`, about 405 of the listed rows had this shape. In specs they are RSpec matchers, and
elsewhere a module builder (`include Builder.new(:x)`) is a real idiom. Whether a call argument can be
bounded (by the callee's return type, or by a plugin) is left to S5/S6. S1 keeps filing the rows,
because a missing row is the dangerous direction.

## To undo

Each reading is a branch in `surface_writes/verbs.rb`, `operands.rb` or `locals.rb`, and an example in
`spec/rigor/inference/scope_indexer/surface_writes_spec.rb` pins it. Nothing reads the rows yet, so a
reversal changes only the rows and `rigor doctor`'s listing. S2, the first reader, depends on these
readings.
