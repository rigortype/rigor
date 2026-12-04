# A constant found behind an open ancestry is refused only where the project holds another constant of that name

- **PR:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Issue:** [#3563](https://github.com/rigortype/rigor/issues/3563)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-04

## Background

Ruby reads a constant in the lexical scopes, then in the ancestors of the innermost one, then at the top level.
Review round 1 of #3662 showed that the lane answered a top-level class as a single location although the
innermost class's ancestry was not a fact: `include(*MODS)`, a hook that mixes a module in, `S = Base; class C <
S`, `class C < Class.new(Base)`, a conditional superclass. In each, Ruby reads the `X` an ancestor owns and the
answer was the top-level `X`. The coordinator ruled that such a binding refuses (`site_unrecoverable`), and left
the choice between a broad rule and a narrower one to this lane, the narrower to be taken only if it is sound for
every repro.

## Options and trade-offs

- **Broad**: refuse every binding found through an ancestor or at the top level wherever the innermost scope's
  chain is open. Sound whatever the unknown ancestor is. It refuses every such read in a class under an order
  mark, which on redmine is most classes.
- **Narrow**: refuse only where the chain is open *and* the project holds another constant under the reference's
  first segment: a class or module some file declares, or a constant the census records a write of. Where no such
  constant exists there is nothing in the project for an unknown ancestor to own, and the binding stands. It is
  ADR-119 A3 for constants: under a mark, the project modules off the chain that record the name are the
  candidates. It is unsound where the unknown ancestor is not the project's (a gem module mixed in by a splat)
  and owns the name, which is the residual A3 already has for methods (`g1`).

## Decision

The narrow rule. Every repro row has a project constant of the name off the chain, so every row refuses; each is
pinned in `spec/rigor/reflection/definition_answer/constants_spec.rb` beside the line Ruby reads. "Open" is an
order mark, a cut, a superclass written as an expression or created by a constant write, or an entry that is a
constant the project binds, or a mark or a cut on the class object's own chain (an `extended` hook, a class
macro of an extended module; review round 2). A gem's class or module with no signature does not open the
chain, and what it declares is not known, so a constant it owns is answered as the project's (`class CLI <
Thor`, `Error`). Counting every such chain as open would refuse nearly every constant read in a Rails class; it
is a stated limit.

One repro stays an answer: an `include` on a block parameter (`[C].each { |k| k.include(A) }`) leaves no mark on
the chain (#3606), so nothing says the chain is open. It is pinned as a known limit.

## To undo

`Reflection::DefinitionAnswer::Constants.behind_ancestors` holds the rule; dropping the `rival?` half gives the
broad one. The answer-rate cost of either is in the PR body.
