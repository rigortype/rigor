# Overload selection spells out a splat of a local that types as a Tuple, not only of a literal array

- **PR:** [#3734](https://github.com/rigortype/rigor/pull/3734)
- **Issue:** [#1813](https://github.com/rigortype/rigor/issues/1813)
- **Class:** open-choice
- **Precedent:** [#3190](https://github.com/rigortype/rigor/pull/3190)
- **Decided:** 2026-12-05

## Background

Since #1810 the RBS tier reads a splat (`f(*xs)`) as any number of untyped arguments and joins every overload some
count reaches. #1813 asks that a splat of a known tuple select as the positional call it spells out, with
`xs = [1, 2]; two(*xs)` as the gate. The issue did not say which operands count as "known". The nearest precedent,
#3190 (#3157), expands a splat for the user-method body binding only when the operand is an array literal: a `Tuple`
read from a local "may be a stale fold of an array that has since grown or shrunk", and inside a re-typed body a rest
parameter's growing element type walked every combination of a call chain.

## Options and trade-offs

- **Literal arrays only, as #3190.** Safe by syntax, but misses the issue's own gate (`xs = [1, 2]; two(*xs)`), so it
  would not close #1813.
- **A local read or an array literal the engine types as one `Tuple`.** Closes the gate. It trusts the same `Tuple` read that already folds
  `xs.size`, `xs[0]` and `xs.first`; the engine widens a local's tuple on every observed mutation, alias or escape
  (`<<`, `push`, `pop`, `concat`, `[]=`, `send(:push)`, passing it to a method, a block that appends). The body-chain
  growth #3190 guarded against does not arise: this tier re-types no body.
- **Any operand that types as one `Tuple`** (a call, an instance variable, a constant). A call operand is not
  typed by the splat entry (`Dynamic[top]`), so it would be typed inside the dispatch and write its side tables there
  (the dispatch census saw a second optimistic-origin row for `*some_array` in `recursive_argument_join.rb`); an
  instance variable or constant may hold an array another method grew.
- **Also a union of tuples, per member.** More precision, more code; nothing asked for it.

## Decision

A local read or an array literal (parenthesised or not) typed as one `Tuple`, keeping #3190's other rule: every element must be provably not a `Hash`, because a
splatted array's last element is passed as keywords when it is a `ruby2_keywords` hash. An `Array[E]`, a union of
tuples, an anonymous `*`, any other operand and an interface member (ADR-130 WD3) keep the call as given. The precedent fits on the Hash
rule; it departs on the operand because the stale-fold risk it named is the engine's general tuple discipline, which
every other tuple read already relies on.

## To undo

Make `SplatArity.tuple_operand` answer only a `Prism::ArrayNode`; the
`ts = [1, 2]` row of `splat_arity_overload_selection_spec.rb` then moves back to the join.
