# The class-mixed mark's writer and reader take rows in producers.yml and admission_census.yml

- **PR:** [#3732](https://github.com/rigortype/rigor/pull/3732)
- **Issue:** [#3581](https://github.com/rigortype/rigor/issues/3581)
- **Class:** gate-row
- **Precedent:** [#3542](https://github.com/rigortype/rigor/pull/3542)
- **Decided:** 2026-12-05

## Background

`ScopeIndexer::ClassMixinMarks` names `:include` / `:prepend` to pick the calls that write the class-mixed marks, and
finds the local scope that holds a call and the writes of its receiver local, which makes its module, `record`,
`record_def_body`, `enclosing_scope` and `each_write` declaration producers by `producers_spec.rb`'s test, and
`ResolutionChain::ClassMixed.listed_modules` reads `discovered_parameter_envelopes`, which the admission census
records per file.

## Options and trade-offs

- **Record the rows with reasons** (taken): the producers compute no declaration context. The receiver names no
  class, the argument's candidates come from `ScopeIndexer.constant_receiver_candidates`, and the local scope is
  only where a local is visible. The census read asks only whether class marks and constant-receiver entries are
  present on a bucket.
- **Move the writer onto `DeclarationWalk::Context`.** The mark is filed from the surface walk and the method-body
  scan, which already pass the prefix they computed; nothing about the context changes.

## Decision

Five `producers.yml` rows under `lib/rigor/inference/scope_indexer/class_mixin_marks.rb`, five under
`lib/rigor/inference/scope_indexer/mixin_installs/scan.rb` (the allowlist walk of round 3, which resolves each
constant a hook mixes in against the prefix its caller passes), a
reflective-spelling ratchet row for `class_mixed.rb#records?` with the `DEPENDENCY_KIND` reason (its `:method`
dependency edge kind, as `relevance.rb#project_clean?` has), and
`lib/rigor/scope/resolution_chain/class_mixed.rb` under `discovered_parameter_envelopes` reads, justified
`existence`, as `definer_candidates.rb`'s object-extended scan of the same table is.

## To undo

Delete the rows with the mark (see `fix-3581-class-mixed-decline.md`).
