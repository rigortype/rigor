# A slice from 0 with a length of unknown type answers `Dynamic[top]`

- **PR:** [#4370](https://github.com/rigortype/rigor/pull/4370)
- **Issue:** [#4367](https://github.com/rigortype/rigor/issues/4367)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

`cols[0, rows.size]` with an untyped `rows` read as `Array[E]?`, so using it was reported. The issue asks for no report on such a slice and none on a guard of it, and does not say what type it answers, nor what a union with a `Dynamic` member does.

## Options and trade-offs

- **The receiver's type, without `nil`.** With a negative length the slice is `nil`, so a guard on it would fold.
- **`Dynamic` over the receiver's type.** Keeps wrong-method reports. A slice of the slice reads the facet and reports `possible-nil-receiver`, and a missing method on an element reports, neither of which `master` does.
- **`Dynamic[top]`.** Adds no report `master` lacks. A misspelt method on the slice is silent.
- **A union such as `3 | Dynamic[top]` (`[rows.size, 3].min`):** keep the declared answer, or treat it as unknown when no member may be negative.

## Decision

`Dynamic[top]`, for a `Dynamic` length and for a union of `Dynamic` with non-negative Integers: no member of either says the length is negative. A literal String receiver is included, since the issue names a String.

## To undo

The rule is in `ZeroStartSlice` in `lib/rigor/builtins/static_return_refinements.rb`. Removing the `when Type::Union` branch of `unknown_length?` keeps the declared answer for unions. Replacing `untyped_answer` with `Type::Combinator.dynamic(non_nil_answer(receiver))` gives the facet answer. Change the zero-start slice sentence in `docs/internal-spec/inference-engine.md` with either.
