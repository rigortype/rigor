# ADR-140's overlap oracle narrows six of its table's proofs to `:unknown`, recorded as an amendment

- **PR:** [#3802](https://github.com/rigortype/rigor/pull/3802)
- **Issue:** [#3790](https://github.com/rigortype/rigor/issues/3790)
- **Class:** open-choice
- **Precedent:** [ADR-5](https://github.com/rigortype/rigor/blob/master/docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-07

## Background

Slice S1 of ADR-140 implements WD1's pair oracle, `ParamOverlap`, to the letter of the ADR's table. The ADR calls
that table "their only durable record". The S1 plan was read against the code and against Ruby values, and in four
places the table as written proves something Ruby refutes, or leaves a node class without a row:

- An interface parameter is `:none` for `Object` at `_ToStr`, though a `String` is an `Object`.
- An interface parameter is `:none` for `SimpleDelegator` at `_ToInt`, though Ruby gives
  `[10, 20][SimpleDelegator.new(1)] == 20`.
- `C[args]` is `:all` wherever Acceptance answers `yes`, and Acceptance answers `yes` for any `Dynamic` and for
  `Array[int]` against `Array[String]`.
- The `class` node has no row.

The coordinator ruled that these four plan items (§4–6) land in S1, each with an ADR amendment. While
implementing them, the lane found two more of the same kind:

- A module object read as an instance of `Class` proves `:all` at `(Class)`.
- A `Dynamic` substitution for `self`, `instance` or a class variable is read by its facet's class.

## Options and trade-offs

- **Implement the table as written.** Then each refuted proof becomes a false positive once S2 and S3 read the
  oracle, because a wrong `:none` drops the arm Ruby takes.
- **Narrow each row toward `:unknown`.** Taken. An `:unknown` widens the answer and never adds a diagnostic (ADR-5).
  The costs:
  - `Nominal[NilClass]` at `nil` is `:part`.
  - An interface parameter against a wide or project class stays `:unknown`.
  - A raw `Nominal[Array]` at `Array[untyped]` is `:unknown`.

  None of these is measured until S3's census, and the plan names the rows to measure if the LOSS rate rises.

## Decision

These rows change:

- **Interface `:none`.** It also needs all of the following:
  - the argument's class is not a module;
  - no class except the root of the class's RBS ancestry defines `method_missing` or `respond_to_missing?`;
  - no source reopen of a missing member;
  - the argument is a `Constant`, or the class has at most 16 declared descendants and none of them carries the
    member.
- **`C[args]`, tuple and record `:all`.** These also need nothing unprovable inside the parameter (an interface, an
  intersection, a proc or a bounded variable) and nothing gradual inside the argument.
- **Exactness.** Only a `Constant` is exact, so the oracle holds no list of sealed core classes.
- **`class`.** It is a declared `:unknown` row.
- **Module objects.** A module object at an instance parameter is `:unknown`. A class object still reads as an exact
  instance of `Class`.
- **Substitutions.** A `Dynamic` substitution other than `untyped` is `:unknown`.

All six are written into ADR-140's 2026-12-07 amendment. Each one is pinned by a proof row in
`spec/rigor/inference/method_dispatcher/param_overlap_spec.rb`, by a mutant in `param_overlap/mutants_spec.rb`,
or by both.

## To undo

Revert the amendment and the matching guard in `param_overlap.rb`, then update the proof row that pins it. Nothing
outside the specs reads the oracle until S2. Once S2 and S3 land, removing a guard turns its `:unknown` into a
proof. The G-R spec (`param_overlap/ruby_truth_spec.rb`) shows whether Ruby agrees with that proof.
