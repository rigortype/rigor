# The class-mixed mark's writer and reader take rows in producers.yml and admission_census.yml

- **PR:** [#3732](https://github.com/rigortype/rigor/pull/3732)
- **Issue:** [#3581](https://github.com/rigortype/rigor/issues/3581)
- **Class:** gate-row
- **Precedent:** [#3542](https://github.com/rigortype/rigor/pull/3542)
- **Decided:** 2026-12-05

## Background

`ObjectExtensionMarks` now names `:include` / `:prepend` to pick the calls that write the class-mixed mark, which
makes it and `record_class_mixins` declaration producers by `producers_spec.rb`'s test, and
`ResolutionChain::ClassMixed.listed_modules` reads `discovered_parameter_envelopes`, which the admission census
records per file.

## Options and trade-offs

- **Record the rows with reasons** (taken): the producer computes no declaration context (the receiver names no
  class; the argument's candidates come from `ScopeIndexer.constant_receiver_candidates`), and the census read
  asks only whether two class marks are present on a bucket.
- **Move the writer onto `DeclarationWalk::Context`.** The mark is filed from the surface walk and the method-body
  scan, which already pass the prefix they computed; nothing about the context changes.

## Decision

Two `producers.yml` rows under `lib/rigor/inference/scope_indexer/object_extension_marks.rb`, and
`lib/rigor/scope/resolution_chain/class_mixed.rb` under `discovered_parameter_envelopes` reads, justified
`existence`, as `definer_candidates.rb`'s object-extended scan of the same table is.

## To undo

Delete the rows with the mark (see `fix-3581-class-mixed-decline.md`).
