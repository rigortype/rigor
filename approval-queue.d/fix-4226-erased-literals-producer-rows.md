# `ErasedKeyLookup::Census` is recorded in producers.yml as a local-scope walk that derives no declaration context

- **PR:** [#4271](https://github.com/rigortype/rigor/pull/4271)
- **Issue:** [#4226](https://github.com/rigortype/rigor/issues/4226)
- **Class:** gate-row
- **Precedent:** [#3697](https://github.com/rigortype/rigor/pull/3697)
- **Decided:** 2027-01-01

## Background

`call.possible-nil-receiver` now asks whether anything in the file can have changed the array whose elements a block
iterates. `Inference::ErasedKeyLookup::Census` answers with every mention of each local in the frame that declares it,
which it finds by the depth Prism records on the mention. The frames are a `def`, a class, module or `class <<` body, a
block, a lambda and the program. Because it names `Prism::ClassNode`, `Prism::ModuleNode` and
`Prism::SingletonClassNode`, `producers_spec.rb`'s ADR-119 tripwire lists it as a declaration producer.

## Options and trade-offs

- **Record three rows in `producers.yml`,** for the class body's constants, for `visit` and for `open_name?`. The census
  names no class and reads no nesting or visibility; the node types say only which frame a local belongs to, and whether
  an interpolated string stands in a class body, where a macro may take it as a name.
- **Move it onto `DeclarationWalk::Context`.** That context carries class nesting, visibility and module_function
  state, none of which the frame of a local needs, and it has no blocks or lambdas.
- **Count locals by name in the whole body.** Two blocks that each write a local `l`, as in the issue's program, would
  read as one local with two writes, and the false report would stay.

## Decision

Record the rows. #3697 recorded `References::LocalSources`, which lists the writes of each local of one local scope
with the same node types as its scope gate, as such a row. This is the same kind of reason in the same gate file.

## To undo

Delete the `lib/rigor/inference/erased_key_lookup/census.rb` entry from
`spec/rigor/declaration_facts/producers.yml`, and remove the census with the rule it serves. Nothing else depends on
the rows.
