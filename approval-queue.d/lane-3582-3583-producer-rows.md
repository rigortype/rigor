# `ScopeIndexer::MixinConstantArguments` is recorded in `producers.yml` as a reader of a body's constant bindings

- **PR:** [#3698](https://github.com/rigortype/rigor/pull/3698)
- **Issue:** [#3583](https://github.com/rigortype/rigor/issues/3583)
- **Class:** gate-row
- **Precedent:** [#3415](https://github.com/rigortype/rigor/pull/3415)
- **Decided:** 2026-12-05

## Background

`spec/rigor/declaration_facts/producers_spec.rb` (ADR-119 WD6) fails on a method under `lib/` that names declaration
syntax and is not recorded in `producers.yml` with a reason. The new reader of a mixin argument a body binds to
modules names `Prism::ClassNode` and `Prism::ModuleNode` in its `DECLARATIONS` and `BINDERS` lists, so the class body,
`binder?`, `declared_segment` and `index_declarations` are producers by the spec's scan. Its `guard`, the project-wide
decline the review of #3698 asked for, names the `:include` side and is a fifth.

## Options and trade-offs

- **Record the five rows with their reason (taken).** The lists tell a scan which nodes may rebind a reference's
  first segment, `index_declarations` records which declarations enclose a body, and `guard` adds the unnamed marker
  to a table side; nothing derives an owner, a cref or a declaration context.
- **Go through `DeclarationWalk::Context`.** The context answers which class a declaration belongs to; this code
  asks whether any node between two statements binds a given name, a question the context does not hold.

## Decision

Five rows under `lib/rigor/inference/scope_indexer/mixin_constant_arguments.rb`. #3653 recorded
`Inference::UnmodelledUse` the same way, for a module that names declaration syntax to answer a question and derives
no declaration context; its entries are still in the queue, so it is not the precedent. The ratified precedent is
#3415, which recorded `ScopeIndexer::MixinEffects`'s module body for a node-class list that bounds a scan and
derives no declaration context. The fit is close for the class body's `DECLARATIONS` and `BINDERS` lists; the
function rows and `guard` are recorded on the same terms.

The same PR bumps `Cache::IncrementalSnapshot::SCHEMA` from 56 to 57, as
[#3621](https://github.com/rigortype/rigor/pull/3621) (56, a new payload slot) and
[#3600](https://github.com/rigortype/rigor/pull/3600) (55, a new seed-bundle slot) did. A seed bundle now holds the
rewritten include names and the `:bound` side of `unpositioned_mixins`, and a pre-57 bundle for an unchanged file
would fold as the old walk read it.

## To undo

Remove the rows if the reader moves onto the shared declaration walk or is deleted (see the open-choice entry of the
same PR).
