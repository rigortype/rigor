# `DeclarationSignature#append_parse_context_signature` is listed as a declaration producer

- **PR:** [#3600](https://github.com/rigortype/rigor/pull/3600)
- **Issue:** [#3537](https://github.com/rigortype/rigor/issues/3537)
- **Class:** gate-row
- **Precedent:** [#1584](https://github.com/rigortype/rigor/pull/1584)
- **Decided:** 2026-12-02

## Background

#3537 adds the file's parse context to the ADR-89 declaration signature. `DeclarationSignature` renders each surface
in a method of its own that appends to the `parts` list, and the declaration-producer tripwire
(`spec/rigor/declaration_facts/producers_spec.rb`, rule v) reads any method that writes a table in a listed file as a
producer. The new renderer, `append_parse_context_signature`, therefore failed the gate until
`spec/rigor/declaration_facts/producers.yml` had a row for it. The lane's brief authorised no gate row.

## Options and trade-offs

- **Add the row (taken).** One line with its reason. The method derives no declaration context: it appends a digest
  that `ParseContext.of` computed from the parse result.
- **Inline the append into `declaration_signature`.** No new method and no row, but the code would take a shape it
  has only because of the gate, and `declaration_signature` is itself a listed producer, so the tripwire would
  learn nothing more.
- **Stop and ask.** The row has an exact precedent in the same module, so it is not on the serious list.

## Decision

The row reads "issue #3537, renders the file's parse-context digest (ScopeIndexer::ParseContext) into the declaration
signature; it derives no declaration context". #1584 added the row for `append_mixin_signature` in the same module
with the same reason (a renderer of an existing table into the signature), and it fits exactly.

## To undo

Delete the row together with the method; the spec's regeneration check says so if only one of the two goes.
