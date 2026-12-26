# `Range#size` keeps `non-negative-int` and takes an optimistic mark unless its elements are `Numeric`

- **PR:** [#4328](https://github.com/rigortype/rigor/pull/4328)
- **Issue:** [#4315](https://github.com/rigortype/rigor/issues/4315)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

The engine typed `Range#size` as `non-negative-int` for every range, but Ruby answers `nil` for a `String` or `Date` range, so a nil test on the size folded. The engine often does not know a range's element type.

## Options and trade-offs

- **`Dynamic[top]` where the range may not count.** Rejected: it changes every calculation with the size. With `page` a `Range[untyped]` holding `1..3`, `bar = "-" * (page.size + 1); first = bar[0]; first.upcase` reported a possible `nil`.
- **`non-negative-int | nil`.** Rejected: the `nil` reaches every use. A `String` range whose size is read as `size.to_i + 1` was still reported.
- **The lookup's mark for an unknown element type too.** Rejected: it keeps a `nil` arm alive that no run reaches. With `page` a `Range[untyped]` holding `1..3`, `n = page.size; y = (1 unless n.nil?); y.succ` reported a possible `nil`.
- **A mark by what the element type says.** Each member but `nil` no `Numeric`: the lookup's mark, so the `nil` arm stays alive and `rigor sig-gen` writes the `nil`. Each a `Numeric`: none. Anything else: `OptimisticOrigin::DERIVED`, so the condition is not reported and the program is typed as before.

## Decision

The fourth option. It follows `Hash#[]` and `Array#first`, which read nil-free and take an `OptimisticOrigin` mark. The type never changes, an arm comes alive only where the range does not count, and a doubt that is not settled removes a report and adds none.

`rigor sig-gen` adds a `nil` with the lookup's mark only: `def span(a, b) = (a..b).size` with `Date` ends is generated as `(Date a, Date b) -> (nil | Integer)`, and with a `Range[untyped]` as `Integer`.

## To undo

In `lib/rigor/inference/method_dispatcher/shape_dispatch.rb`, delete the `RangeSize.mark_uncounted` line in `try_dispatch`, the blank line above it, and the `require_relative "range_size"` line. Delete `range_size.rb` with its class comment, and its line under `discovered_superclasses` in `spec/rigor/declaration_facts/admission_census.yml`. In `shape_dispatch_spec.rb` delete the examples "takes the lookup's mark where every member of the element type but nil is no Numeric" and "takes a derived mark where the element type does not settle it". In `spec/rigor/analysis/range_size_nil_spec.rb` delete "does not fold a nil test on the size of a range that does not count, and still reports a control", "keeps the nil arm for a project class that is no Numeric, folds for a Numeric, and doubts the rest" and "keeps the nil arm dead and reports no condition where the element type does not settle it". In `docs/type-specification/robustness-principle.md` delete the sentence that begins "`Range#size` answers `nil`", in `docs/internal-spec/inference-engine.md` put "never applied by `ShapeDispatch`" back in place of the sentence about `Range#size`, and drop the changelog entry.
