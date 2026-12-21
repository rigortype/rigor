# max_by/min_by with a non-Integer argument and a block reads Dynamic[top] under rbs 4.3

- **PR:** [#4109](https://github.com/rigortype/rigor/pull/4109)
- **Issue:** [#4102](https://github.com/rigortype/rigor/issues/4102)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-22

## Background

ruby/rbs#3367 gives `Enumerable#max_by`/`min_by` a `(?nil) { } -> E?` arm. For `max_by(2.0) { }`, #2429's block
fallback now finds two admitted block overloads that disagree, and answers none. The call therefore lost its
`Array[E]` answer. Ruby converts `2.0` with `to_int`.

## Options and trade-offs

- Teach the fallback to reject a nil-only parameter for an argument that cannot be nil. That touches both selection
  paths, which the dispatch-parity gate holds together, so it is more than a dependency bump should carry.
- Accept `Dynamic[top]`, which reports nothing wrong on correct code, and track the precision loss.

## Decision

Accept `Dynamic[top]` for now. [#4112](https://github.com/rigortype/rigor/issues/4112) tracks the fix, and
`block_aware_fallback_overload_spec.rb` pins the reading with a `flip this when #4112` note.

## To undo

Fix #4112 and flip the pin back to `Array[1 | 2 | 3]`.
