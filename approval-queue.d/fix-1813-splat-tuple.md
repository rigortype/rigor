# Overload selection spells out a splat of an array literal only; a local's tuple keeps the open join

- **PR:** [#3734](https://github.com/rigortype/rigor/pull/3734)
- **Issue:** [#1813](https://github.com/rigortype/rigor/issues/1813)
- **Class:** scope
- **Precedent:** [#3190](https://github.com/rigortype/rigor/pull/3190)
- **Decided:** 2026-12-05

## Background

Since #1810, the RBS tier reads a splat (`f(*xs)`) as any number of untyped arguments and joins every overload that
some count reaches. #1813 asks that a splat of a known tuple select as the positional call it spells out, and its gate
is the local case, `xs = [1, 2]; two(*xs)`. The nearest precedent, #3190 (#3157), expands a splat for the user-method
body binding only when the operand is an array literal, because a local's `Tuple` "may be a stale fold of an array
that has since grown or shrunk".

The first push expanded local reads too. Review found two shapes where the local's fold is stale and the engine cannot
see it:

- a lambda made before the assignment mutates or rebinds the local (#1282);
- an alias held in an array or hash element shrinks it (#601).

In both, selection took the two-argument overload, where CRuby passes one argument and runs the code. The result was
`undefined method 'upcase' for Integer` on correct code.

## Options and trade-offs

- **Local reads and array literals.** Closes the issue's gate, but turns those stale folds into errors on correct code
  (the four lines pinned in `splat_arity_overload_selection_spec.rb`).
- **Array literals only, as #3190.** The arity is syntactic, so no fold can be stale. The local case keeps the #1801
  join (`Dynamic[...]`), which is imprecise but raises nothing. The issue's gate is not met, so the PR says
  "Refs #1813" and the issue stays open.
- **Any operand that types as one `Tuple`** (a call, an instance variable, a constant). This has the same stale-fold
  risk. A call operand would also be typed inside the dispatch and write its side tables there: the census saw a second
  optimistic-origin row for `*some_array`, and 3,458 / 568 moved rows on the `inference` corpus.

## Decision

The coordinator ruled array literals only, following #3190, the precedent's own literal rule. Its other rule is kept as
well: every element must be provably not a `Hash`, because a splatted array's last element is passed as keywords when
it is a `ruby2_keywords` hash. The local case waits on the #601 aliasing work (and #1282's closure-capture
invalidation), which would let a local's `Tuple` be trusted where nothing can have changed it.

## To undo

Add `Prism::LocalVariableReadNode` back to `SplatArity.tuple_operand`. The "reports nothing where a local's tuple is
stale" example then fails until #601 and #1282 make those folds sound.
