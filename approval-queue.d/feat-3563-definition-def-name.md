# On a `def`'s name, go to definition lists the other `def`s of the same key, not the candidates of other owners

- **PR:** [#0000](https://github.com/rigortype/rigor/pull/0000)
- **Issue:** [#3563](https://github.com/rigortype/rigor/issues/3563)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-04

## Background

`docs/internal-spec/language-server.md` § "Definition" said a `def`'s name answers "that `def`, always, and the
other sites of its key when the key's set answers". "The key's set" can be read two ways: the site set of the key
(the owner, name and side the `def` is filed under), or the candidate set a call of that name on the owner would
have. They differ wherever another owner is a candidate: a module prepended to the class, a module mixed in under
a mark, a `def` discovery files under no owner.

## Options and trade-offs

- **The candidate set.** A cursor on `def greet` in `C` also lists `P#greet` for a prepended `P`, and every
  ownerless `def greet` of the project. It is the answer a call would get, and it lists definitions of other
  methods under a cursor that sits on one.
- **The key's site set.** It lists the `def`s that define this same method: the reopening in another file, the
  other branch of a conditional redefinition. Where the set is not whole (an `attr_*` or a `define_method` of the
  key stands in a file, which no slice reads yet) it answers the `def` under the cursor alone.

## Decision

The key's site set. Every location it lists is a definition of the method the cursor is on, so no answer can be a
wrong target, which is the property the section ranks first. The amendment's A8 defines "a file's `def` sites for
a key" as exactly this set. The specification row now reads "the other `def`s of its key (its owner, name and
side, in every file) where the key's site set is whole".

## To undo

`LanguageServer::DefinitionProvider::SyntacticLane#def_sites` would call
`Reflection::DefinitionAnswer.for_method` on the key's owner and sides instead of `for_key`; the "a def's name"
examples of `spec/rigor/language_server/definition_provider/syntactic_lane_spec.rb` pin the current reading.
