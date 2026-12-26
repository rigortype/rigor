# A slice from 0 with a length of unknown type keeps its type and takes the `popped_element` mark

- **PR:** [#4370](https://github.com/rigortype/rigor/pull/4370)
- **Issue:** [#4367](https://github.com/rigortype/rigor/issues/4367)
- **Class:** open-choice
- **Precedent:** [#3770](https://github.com/rigortype/rigor/pull/3770)
- **Decided:** 2026-12-26

## Background

`cols[0, rows.size]` with an untyped `rows` reads as `Array[E]?`, so using it was reported. The slice is `nil` only for a negative length. The issue asks for no report on such a slice and none on a guard of it, and does not say how. It also asks for no return mismatch on the slice, and that half is not met here: a declared return is still reported.

## Options and trade-offs

- **Answer `Dynamic[top]`.** A program that guards the slice and then tests it again is reported: after `return 0 unless y`, `k = 1 if y; k + 1` reads a possible `nil`, and `y.no_such_method if y.is_a?(String)` reports a method on a branch that never runs. `master` reports neither.
- **Answer `Dynamic` over the receiver's type.** Most of the same programs report, and a slice of the slice reports too.
- **Answer the receiver's type without `nil`.** With a negative length the slice is `nil`, so a guard the program needs would fold.
- **Keep the type and withhold the report on the local.** No type changes, so no guard reads differently and no report is added. Only a local is covered: a declared return is still reported.

## Decision

The mark. A local written from `recv[0, n]` or `recv.slice(0, n)` on a core `Array`, a Tuple or a String, where `n` is `Dynamic` or a union of `Dynamic` with non-negative Integers, takes `Scope#with_popped_element_mark`. This follows #3770, ratified, which withholds the report on `v = xs.pop` and keeps its type.

## To undo

1. In `lib/rigor/inference/popped_element.rb`, remove `require_relative "unknown_length_slice"`, the `UnknownLengthSlice.answers?` term and the `UnknownLengthSlice.shaped?` term.
2. Delete `lib/rigor/inference/unknown_length_slice.rb`, `spec/rigor/inference/unknown_length_slice_spec.rb` and `spec/integration/unknown_length_slice_spec.rb`.
3. Delete the `rigor/inference/unknown_length_slice.rb#shaped?` row and its `SLICE_READ` reason from `spec/support/object_effects_ratchet_rows.rb`.
4. Take the #4367 sentences out of the `:popped_element` bullet in `docs/internal-spec/inference-engine.md`, and delete the changelog fragment.
