# Go to definition lists every concern-block `def` of a name, not only those of the modules on the receiver's chain

- **PR:** [#0000](https://github.com/rigortype/rigor/pull/0000)
- **Issue:** [#3563](https://github.com/rigortype/rigor/issues/3563)
- **Class:** behaviour-precedent
- **Precedent:** [#3647](https://github.com/rigortype/rigor/pull/3647)
- **Decided:** 2026-12-04

## Background

`docs/internal-spec/language-server.md` § "Definition" listed, as the second kind of candidate of a method, "a
chain entry behind the first hit whose `def` of the name is written in a block of the module body". The syntactic
lane (#3563) is the first reader that lists candidates. The position-level witness asks the five
`concern_block_included_*` fixtures of #3647: a class with its own `def greet` that includes a concern through a
spelling the mixin walk does not record (`[T].each { |k| k.include(M) }`, `Object.const_get(:T).include(M)`, an
`include` on a local, in a helper, through a method object; #3606). Ruby calls the `def` in the concern's
`included do` block. Under the specification's rule the answer was the class's own `def` alone: one location, and
the wrong one.

#3647 met the same gap for `closed?` and ruled that a concern-block `def` withholds it whether or not a chain of
the class holds the concern. Nobody had ruled for a reader that lists.

## Options and trade-offs

- **Keep the specification's rule** (chain entries only). Five witness fixtures become position-level residuals:
  single wrong locations. No extra candidate on real code.
- **Refuse whenever a concern block defines the name anywhere.** No wrong location, and every self call of a name
  that some concern block defines answers nothing, in every class.
- **List every concern-block `def` of the name, in any file.** The answer holds Ruby's location in all five
  fixtures. A self call of a name that an unrelated concern's block also defines answers a list with that `def` in
  it, where the chain alone would have given one location.

## Decision

List every concern-block `def` of the name. The specification ranks a list above a single wrong location and a
refusal above a list that leaves a candidate out, and this option is the only one that leaves no candidate out and
still answers. It is #3647's ruling applied to the reader that lists: "no chain of this class holds the concern"
does not say the `def` is not this class's method. The specification text and `reflection.md` say so, and name
#3606 as what narrows it again.

The same PR reads one more sentence of the specification narrowly: on a `def`'s name the answer is that `def` and
"the other sites of its key when the key's set answers". It lists the other `def`s of the same owner, name and
side where that key's site set is whole, and not the candidates of other owners (a prepended module's `def`). The
wider reading would list definitions of other methods under a cursor that sits on one.

## To undo

Narrow `Reflection::DefinitionAnswer.candidate_sites` to `DefinitionSites#block_definers(class_name, name, scope:)`
once #3606 marks the unrecorded spellings; the five `concern_block_included_*` rows of
`spec/integration/definition_position_witness_spec.rb` then say whether the narrowing holds. Nothing else reads
the wider list. For the `def`-name reading, `SyntacticLane#def_sites` would call `DefinitionAnswer.for_method`
instead of `for_key`.
