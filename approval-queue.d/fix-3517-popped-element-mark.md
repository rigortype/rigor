# A local bound from a core Array#pop takes a fifth ADR-58 establishing transition, the `:popped_element` mark

- **PR:** [#3770](https://github.com/rigortype/rigor/pull/3770)
- **Issue:** [#3517](https://github.com/rigortype/rigor/issues/3517)
- **Class:** open-choice
- **Precedent:** [#2656](https://github.com/rigortype/rigor/issues/2656)
- **Decided:** 2026-12-06

## Background

`xs = [1, 2, 3]; node = xs.pop; node.succ` reported `call.possible-nil-receiver` on correct code. #3744 tried a
nil-free element answer plus a non-empty witness, and four review rounds each found a new false positive in a reader
of nil-freeness, so it was cut. `docs/internal-spec/inference-engine.md` § "Declaration-sourced provenance mark
(ADR-58)" allowed exactly four establishing transitions and named adding a fifth a decision.

## Options and trade-offs

- **Remove the nil** (#3744): every reader of nil-freeness then reads the element as nil-free, which is where the
  false positives came from, and a witness has to be kept honest across aliasing and callbacks.
- **Reuse the `:local` kind** (the consult's prototype): it works, but `:local`'s documented meaning is a copy of a
  declaration seed, and the retry rebind and the global-copy records read it.
- **A new `:popped_element` kind** with `:local`'s lifecycle: the type is unchanged, so every reader sees what master
  saw, and a lost mark falls back to master's report. It withholds a report on a `pop` that does answer `nil` (a third
  `pop` on a two-element literal, an array a callback cleared, a `pop` with no emptiness guard at all), because Rigor
  tracks no length. `spec/rigor/inference/array_pop_non_empty_spec.rb`'s unguarded and stale-fact `Kernel#loop`
  examples are re-pinned to that cost: the type there stays `String?` and the report is withheld.

## Decision

A new kind, stamped by `StatementEvaluator#bind_local_write` for a no-argument, blockless, non-`&.` `pop` on a
`Nominal[Array]` or non-empty tuple receiver whose element type holds no `nil`, and through ternary, `if`/`else` and
single-statement parenthesis values whose other arms are such a `pop` or nil-free. A project that defines or
`pre_eval:`-reopens `Array#pop` gets no stamp, and a block or `retry` that writes the local drops it. `#2656`'s `:gradual_narrowing` is the precedent for a new kind in the
same set with `:local`'s lifecycle. The ADR-58 WD4 zero-new-firing check is `tool/engine_diag_diff.rb`: added = 0
under every rule on `lib` and the survey targets in the PR body.

## To undo

Delete `Scope#with_popped_element_mark`, its drop in `drop_local_declaration_marks`, the stamp in `bind_local_write`
with its helpers, and the `:popped_element` read in `DeclarationSourcedGuard.marked?`; restore the spec section's
"exactly four". Nothing else reads the kind.
