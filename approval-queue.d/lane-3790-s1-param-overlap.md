# ADR-140's overlap oracle narrows its table's proofs to `:unknown` wherever Ruby refutes them, recorded as an amendment

- **PR:** [#3802](https://github.com/rigortype/rigor/pull/3802)
- **Issue:** [#3790](https://github.com/rigortype/rigor/issues/3790)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-07

## Background

Slice S1 of ADR-140 implements WD1's pair oracle, `ParamOverlap`, to the letter of the ADR's table. The ADR calls
that table "their only durable record". The S1 plan was read against the code and against Ruby values, and the PR's
first review round added more cases. In each, the table as written proves something Ruby refutes, or leaves a case
without a row:

- An interface parameter is `:none` for `Object` at `_ToStr`, though a `String` is an `Object`.
- It is `:none` for `SimpleDelegator` at `_ToInt`, though Ruby gives `[10, 20][SimpleDelegator.new(1)] == 20`.
- It is `:none` for `Class` at `_Exception`, though `raise klass` takes it.
- It is `:all` for `Complex` at `Comparable::_CompareToZero`, though Ruby undefines `Complex#<`.
- `C[args]` is `:all` wherever Acceptance answers `yes`, and Acceptance answers `yes` for any `Dynamic`, for
  `Array[int]` against `Array[String]`, and for `Array[self]` under a gradual receiver.
- `singleton(Comparable)` is `:all` for `Integer`, read through instance ancestry; a singleton ancestry holds no
  included module.
- A source-only module object reads as an instance of `Class`, and so does a module object.
- `0` at `IntegerRange[1..10]` is `:part`, which keeps a wrong arm reachable.
- An unbound class type variable is `:all`, though its class-level bound is not read.
- The `class` node has no row.

The coordinator ruled that the plan's items (§4–6) land in S1 with an ADR amendment, and that every review finding
is fixed by answering `:unknown`, never by moving an answer toward `:all` or `:none`.

## Options and trade-offs

- **Implement the table as written.** Then each refuted proof becomes a false positive once S2 and S3 read the
  oracle, because a wrong `:none` drops the arm Ruby takes and a wrong `:all` stops the walk early.
- **Narrow each row toward `:unknown`.** Taken. An `:unknown` widens the answer and never adds a diagnostic (ADR-5).
  The costs:
  - `nil` at `Nominal[NilClass]` and `true` at `Nominal[TrueClass]` are `:part`, though Ruby takes every value.
  - An interface parameter against a wide, project, `Class`-like or `Complex` argument stays `:unknown`.
  - A non-`Constant` argument is never `:none` at an interface until S2 supplies the source reader.
  - An unbound class type variable, and a parameter holding `self`, `instance` or `class`, are `:unknown`.

  None of these is measured until S3's census, and the plan names the rows to measure if the LOSS rate rises.

## Decision

Every row of ADR-140's 2026-12-07 amendment, in short:

- **Interface.** `:none` needs a class that is no module, not `Class`-like and no dynamic responder; a source reader
  answering no for every RBS ancestor (the reader answers whether the source could make instances respond to the
  member by any means); and either a `Constant`, or a present reader plus at most 16 declared descendants, none
  carrying the member. `:all` is withheld when a member's every overload returns `bot`.
- **`C[args]`, tuple and record `:all`.** Nothing unprovable inside the parameter (an interface, an intersection, a
  proc, `self`, `instance`, `class`, a bounded method variable, an unbound or gradual class variable) and nothing
  gradual inside the argument.
- **Exactness.** Only a `Constant` is exact. A `Tuple` or `HashShape` at a strict subclass of `Array` or `Hash` is
  `:unknown`, not `:part`.
- **Literal rows.** At a refinement argument the answer is `:unknown`, not `:part`.
- **`class`.** It is a declared `:unknown` row.
- **Class objects.** A class object reads as an instance of `Class` only when its name is a declared class.
- **`singleton(C)`.** Between class objects it is decided by singleton ancestry: with a module or an undeclared
  name on either side, only equal names.
- **Substitutions.** A substitution with anything gradual inside is `:unknown`, except a class variable bound to
  `untyped` itself. An unbound class variable is `:unknown`. `carrier_verdict` proves nothing through a gradual
  parameter.

Each one is pinned by a proof row in `spec/rigor/inference/method_dispatcher/param_overlap_spec.rb`, by a mutant in
`param_overlap/mutants_spec.rb`, or by both; removing any guard fails a spec.

## To undo

Revert the amendment's row and the matching guard in `param_overlap.rb`, then update the proof row that pins it.
Nothing outside the specs reads the oracle until S2. Once S2 and S3 land, removing a guard turns its `:unknown` into
a proof. The G-R spec (`param_overlap/ruby_truth_spec.rb`) shows whether Ruby agrees with that proof.
