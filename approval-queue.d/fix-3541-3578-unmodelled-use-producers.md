# `Inference::UnmodelledUse` is recorded in `producers.yml` as a reader of per-object definitions

- **PR:** [#3653](https://github.com/rigortype/rigor/pull/3653)
- **Issue:** [#3541](https://github.com/rigortype/rigor/issues/3541)
- **Class:** gate-row
- **Precedent:** [#2086](https://github.com/rigortype/rigor/pull/2086)
- **Decided:** 2026-12-04

## Background

`spec/rigor/declaration_facts/producers_spec.rb` (ADR-119 WD6) lists every method under `lib/` whose code names
declaration syntax, and fails on one `producers.yml` does not record with a reason. The fix for #3541 floors a
local where a method is put on its object alone: `a.extend(M)`, `a.define_singleton_method`,
`a.singleton_class`, `def a.m` and `class << a`. Naming `:extend` and `Prism::SingletonClassNode` makes the new
module, its `sweep` and its `unmodelled_receiver_call?` three producers by the spec's scan.

## Options and trade-offs

- **Record the three rows with their reason (taken).** The module reads the receiver as a local of the frame and
  floors its type. It records no declaration fact and derives no declaration context, which is what the gate
  exists to find.
- **Go through `DeclarationWalk::Context`.** The context answers which class a declaration belongs to. This code
  asks which local an object-level definition names, a question the context does not hold.
- **Drop the per-object definitions.** Five matrix rows (`i7-singleton-def`, `i7-singleton-class-body`,
  `i7-define-singleton-method`, `i7-extend`, `i7-singleton-class-prepend`) would stay stale under an issue this
  PR closes.
- **Reuse `CheckRules::LexicalMethodSites`.** It finds the same calls for `call.undefined-method`'s decline, but
  per file and by local name, with no scope; the floor needs the statement and the frame's types.

## Decision

Three rows under `lib/rigor/inference/unmodelled_use.rb`, each with the same reason. #2086 recorded
`CheckRules::LexicalMethodSites` the same way and for the same syntax: it "finds the calls that give one local's
object singleton methods ... it derives no declaration context".

A first form of the fix also read `Scope#discovered_refinements` directly, which
`spec/rigor/declaration_facts/admission_census.yml` does not record for this file. That read was replaced by
`InEffectRefinements.refining_modules`, so the census is unchanged.

## To undo

Remove the rows when ADR-135 S3 (#3558) replaces the module with the use classifier, or when the per-object
definitions move behind `Reflection`.
