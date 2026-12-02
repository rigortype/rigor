# A compact header keeps the nested class when the project declares both namespaces

- **PR:** [#3621](https://github.com/rigortype/rigor/pull/3621)
- **Issue:** [#3538](https://github.com/rigortype/rigor/issues/3538)
- **Class:** open-choice
- **Precedent:** [#961](https://github.com/rigortype/rigor/pull/961)
- **Decided:** 2026-12-03

## Background

The coordinator asked this lane to establish what Ruby does with `class Outer::Leaf` inside `module Wrap` when the
files load in either order, and to decide the cold answer that is sound when file order is not load order.
Measured on Ruby 4.0.5 with the issue's files:

- Only `::Outer` is declared: the header reopens `::Outer::Leaf` in every load order that defines `Outer` first,
  and raises `NameError` otherwise. The answer does not depend on the order.
- `::Outer` and `Wrap::Outer` are both declared: `outer, wrap, leaf` defines `Wrap::Outer::Leaf`, and
  `outer, leaf, wrap` defines `::Outer::Leaf`. The leading segment is an ordinary constant lookup, made when the
  header runs.

The fold's rule (#961, for #722) is: re-anchor to `Outer::Leaf` only when the project declares no `Wrap::Outer` and
does declare a top-level `Outer`; otherwise keep `Wrap::Outer::Leaf`. So in the second case Rigor names
`Wrap::Outer::Leaf`, which is wrong for a program that loads the header's file before any file declaring
`Wrap::Outer`.

## Options and trade-offs

- **Keep #961's rule (taken).** `Wrap::Outer::Leaf` is what Ruby defines whenever `Wrap::Outer` is defined before
  the header runs, and under an autoloader always: the lexical lookup of `Outer` in `Wrap` triggers the autoload of
  `Wrap::Outer`. A reader of `Outer::Leaf` gets `Dynamic[top]` there, which reports nothing.
- **Answer with uncertainty when both are declared:** an untyped `self` in the body and the class filed under
  neither name, or under both with a mark. It would stop Rigor naming a class that a hand-ordered `require` list
  does not define. It needs a declaration that belongs to one of two classes, which no project table expresses,
  and it takes the precise answer from every project that nests a namespace whose leading name is also a
  top-level class and loads in the usual order.

## Decision

#961's rule stays, and this PR changes neither half of it. What changes is that the body of a re-anchored header
is evaluated as the class the fold named (`self` is `Singleton[Outer::Leaf]`, not `Singleton[Wrap::Outer::Leaf]`),
which is the first case above and does not depend on load order. The second case's wrong answer needs a load
order in which a file reopening `module Wrap` runs before the file that declares `Wrap::Outer`, and its cost on
that program is a class named after the wrong namespace, not a diagnostic: the readers that would be wrong get
`Dynamic[top]`. The PR lists it as a known limit.

## To undo

Change `ScopeIndexer.compact_header_renames` to publish a third outcome for a header whose two namespaces are both
declared, and give the evaluator and the fold a reading for it. The header anchors this PR publishes are the
table such a change would extend.
