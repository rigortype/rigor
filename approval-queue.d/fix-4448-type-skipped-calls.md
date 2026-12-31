# Effect collection may type operands the typer skips, once a file's diagnostics exist

- **PR:** [#4469](https://github.com/rigortype/rigor/pull/4469)
- **Issue:** [#4448](https://github.com/rigortype/rigor/issues/4448)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-31

## Background

ADR-103 WD13 says effect collection records what the typer already decided and never asks it to decide more. The typer skips the value of a `return`, the arguments of `yield` and `super`, later interpolations and splats, so `rigor effects` missed the calls in them. The maintainer asked for those calls to be typed. How to do it without breaking the promise that collection never changes `rigor check` was left open.

## Options and trade-offs

- **Type them after the file's diagnostics, for collection only.** No rule can read the result, and `effects: false` pays nothing. WD13 needs an amendment, and the typer needs a hook at each skipped position.
- **Type them in the main pass.** No second step. A diagnostic could then change with a position that has nothing to do with it, and every run pays.
- **Leave them untyped.** WD13 stands as written, and 1,198 of 8,862 Mastodon methods keep saying that a call was not evaluated.

## Decision

The first, as ADR-103 WD23. CPU time was level on five projects and allocations rose by at most 0.39 %. On Mastodon the methods with that cause fell to 278. No diagnostic changed.

## To undo

Remove `Effects::DeferredOperands`, `Collector.defer`, the `defer_operands` hooks and WD23. The calls then lose their records and their methods carry `unevaluated-call` again. Committed effect snapshots need `rigor effects update`.
