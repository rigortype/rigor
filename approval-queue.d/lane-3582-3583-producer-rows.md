# `ScopeIndexer::MixinConstantArguments` is recorded in `producers.yml` as a reader of a body's constant bindings

- **PR:** [#3698](https://github.com/rigortype/rigor/pull/3698)
- **Issue:** [#3583](https://github.com/rigortype/rigor/issues/3583)
- **Class:** gate-row
- **Precedent:** [#3653](https://github.com/rigortype/rigor/pull/3653)
- **Decided:** 2026-12-05

## Background

`spec/rigor/declaration_facts/producers_spec.rb` (ADR-119 WD6) fails on a method under `lib/` that names declaration
syntax and is not recorded in `producers.yml` with a reason. The new reader of a mixin argument a body binds to
modules names `Prism::ClassNode` and `Prism::ModuleNode` in its `DECLARATIONS` and `BINDERS` lists, so the class body,
`binder?` and `declared_segment` are three producers by the spec's scan.

## Options and trade-offs

- **Record the three rows with their reason (taken).** The lists tell a scan which nodes may rebind a reference's
  first segment between a constant write and an include; nothing derives an owner, a cref or a declaration context.
- **Go through `DeclarationWalk::Context`.** The context answers which class a declaration belongs to; this code
  asks whether any node between two statements binds a given name, a question the context does not hold.

## Decision

Three rows under `lib/rigor/inference/scope_indexer/mixin_constant_arguments.rb`. #3653 recorded
`Inference::UnmodelledUse` the same way, for a module that names declaration syntax to answer a question and derives
no declaration context.

## To undo

Remove the rows if the reader moves onto the shared declaration walk or is deleted (see the open-choice entry of the
same PR).
