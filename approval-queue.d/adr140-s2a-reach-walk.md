# ADR-140's walk reads eleven cases the decision text left open, recorded as an amendment

- **PR:** [#3984](https://github.com/rigortype/rigor/pull/3984)
- **Issue:** [#3790](https://github.com/rigortype/rigor/issues/3790)
- **Class:** open-choice
- **Precedent:** [#3802](https://github.com/rigortype/rigor/pull/3802)
- **Decided:** 2026-12-13

## Background

ADR-140 replaces overload selection by list position with one walk. The walk reaches every overload the arguments may take, and both the return and the block parameters read what it reached. This PR lands the walk with no caller, so no answer changes yet. Writing it met cases that the ADR's WD2 to WD4 do not decide. The lane's brief said to answer those toward `:unknown` (a wider, `Dynamic` answer) and to list them here.

## Options and trade-offs

For each case the choice was between the narrower answer, which can be wrong on a correct program, and the wider one, which costs precision. The cases where the choice is visible:

- **`x + y` where `y` is `Integer | MyNum` and no overload takes `MyNum`.** Plain `Integer` is wrong when `coerce` answers a `MyNum`. Taken: `Dynamic[Integer]`, and no block parameter binds. The doubt lasts one call: where that result is itself an argument, it reads as exactly `Integer` (the single-type case below), so `z + (x + y)` is plain `Integer` although `x + y` may be a `MyNum`.
- **`rand(n)`.** The ADR's table gives the plain `Float | Integer`, and its "Consequences" section gives `Dynamic[Float | Integer]`. The coordinator ruled for the second when S1 was planned. Taken: an argument that fits a parameter only by its value counts as undecided.
- **Keyword and splat calls.** Slice S7 decides them. Taken: an overload is dropped only when its arity or a known set of keys refutes the call, and nothing is proven.
- **A block given to overloads that declare none.** Dropping them all would lose the return of every such call. Taken: the block is ignored when no overload of fitting arity declares one, as Ruby does.
- **A `Dynamic` whose known part is a single type.** Reading it as a bare `Dynamic` is wider. Taken: it is read as that type, because `Dynamic[Integer | nil]` already reads so once its `nil` is dropped, and `Dynamic[Integer]` should not be read as less. The ADR's WD1 speaks only of union facets; the amendment extends it to this one. Its cost is the `Integer | MyNum` example above.
- **More than 8 combinations of union members.** The arguments are then read as one list. Taken: that reading never answers less than the separate lists would, so the priors drop nothing there, and the return stays `Dynamic` unless every combination is proven to take an overload. The cost is a `Dynamic` on some wide calls where every combination is in fact taken.
- **Ties written with different type variable names** (`[T] (T)` and `[S] (S)`). Taken: they tie, so position does not pick the first.

## Decision

The eleven rows of ADR-140's 2026-12-13 amendment, which is the durable record. The precedent is #3802, where S1 settled the open cases of the ADR's table the same way: toward `:unknown`, by an amendment. It fits except for three readings that narrow: the single-type `Dynamic`, the tie's variable names, and leaving out the overloads without a block where another declares one.

Each row has an example in `spec/rigor/inference/method_dispatcher/overload_reach_spec.rb`, or in `overload_reach/cap_spec.rb` beside it for the calls past the cap.

## To undo

Change the row in the amendment, the matching code under `lib/rigor/inference/method_dispatcher/overload_reach/` and the example that pins it. Nothing in `lib/` calls the walk until the second half of S2, so until then an undo changes no answer.
