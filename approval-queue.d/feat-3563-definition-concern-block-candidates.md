# Go to definition lists every concern-block `def` of a name, not only those of the modules on the receiver's chain

- **PR:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Issue:** [#3563](https://github.com/rigortype/rigor/issues/3563)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-04

## Background

`docs/internal-spec/language-server.md` § "Definition" listed, as the second kind of candidate of a method, "a
chain entry behind the first hit whose `def` of the name is written in a block of the module body". The syntactic
lane (#3563) is the first reader that lists candidates. The position-level witness asks the five
`concern_block_included_*` fixtures: a class with its own `def greet` that includes a concern through a spelling
the mixin walk does not record (`[T].each { |k| k.include(M) }`, `Object.const_get(:T).include(M)`, an `include`
on a local, in a helper, through a method object; #3606). Ruby calls the `def` in the concern's `included do`
block. Under the specification's rule the answer was the class's own `def` alone: one location, and the wrong one.

`Reflection.method_definers` already withholds `closed?` for such a `def` whether or not a chain of the class
holds the concern (#3647). Nobody had ruled for a reader that lists.

## Options and trade-offs

- **Keep the specification's rule** (chain entries only). Five witness fixtures become position-level residuals:
  single wrong locations. No extra candidate on real code.
- **Refuse whenever a concern block defines the name anywhere.** No wrong location, and every self call of a name
  that some concern block defines answers nothing, in every class.
- **List every concern-block `def` of the name, in any file, on the side it lands on.** A `def` of
  `class_methods do`, and a `def self.x` of `included do`, lands on the includer's class object and joins a
  singleton-side answer only; any other joins an instance-side one. The answer holds Ruby's location in all five
  fixtures. A self call of a name that an unrelated concern's block also defines answers a list with that `def` in
  it, where the chain alone would have given one location.

## Decision

List every concern-block `def` of the name. ADR-119's amendment sets the criterion for a reader that shows
definitions: it may answer "if every candidate the tables or the declaring files can name is in the answer". The
declaring files name the block's `def`, and no table says which classes include the concern, so it is a candidate
of every class. The specification ranks a list above a single wrong location and a refusal above a list that
leaves a candidate out; this option leaves none out and still answers. The specification text and
`reflection.md` say so, and name #3606 as what narrows it again. This sets a precedent for how a listing reader
treats a definer whose owner the tables cannot place.

## To undo

Narrow `Reflection::DefinitionAnswer.candidate_sites` to `DefinitionSites#block_definers(class_name, name, scope:)`
once #3606 marks the unrecorded spellings; the five `concern_block_included_*` rows of
`spec/integration/definition_position_witness_spec.rb` then say whether the narrowing holds. Nothing else reads
the wider list.
