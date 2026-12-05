# Go to definition refuses where the dynamic mark stands up to the first hit or on a holder ahead of the class

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** open-choice
- **Precedent:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Decided:** 2026-12-05

## Background

#3662 answered a set the `dynamic_surface` taint marks with every project entry of the chain that records the name and every off-chain module that does (the maintainer's ruling of 2026-12-04). The position witness pinned what that misses as residuals: a computed `define_method`, `alias_method` or `attr_reader(*names)`, or a `class_eval` string defines the name at a site no table holds (`define_method_in_an_iterator` answered `Base#greet` alone where Ruby runs the block). #3701's review found the same in the typed lane (`def greet` then `%i[greet].each { define_method(it) { 2 } }` in one class, a4d) and in a subclass or includer that defines the name under no literal name (a4b, a4e, a4f), which the coordinator asked to refuse as the macro rule does.

## Options and trade-offs

- **Refuse wherever the set carries `dynamic_surface`.** On the last Redmine run 1,082 of the 1,546 answered calls carried it, mostly from a mark behind the hit or on a constant no class stands for.
- **Refuse where a project entry of the chain up to the first hit, that entry included, carries the dynamic mark for its side** (`Inference::DefinerCandidates.dynamic?`, now public), **and where a holder's entry ahead of the static class does.** A mark behind the first hit cannot place a method ahead of it, and the list still answers there.

## Decision

The second, read in both lanes (`Overrides.dynamic_through?` in `DefinitionAnswer.chain_answer`, `Overrides.descendants` for holders). Sixteen position-witness fixtures move to `site_unrecoverable`: eight residuals that answered wrong (`g1`, `define_method_in_an_iterator`, `attr_reader_splat`, `computed_alias_method`, `def_delegators_splat`, the two singleton forms and `string_class_eval`) and eight whose lists held: the six removals (`removal_by_send` and its siblings), since the mark does not tell a removal from a definition, and `g1_project` and `C_splat_prepend`, whose `include(*MODS)` and `prepend(*MODS)` leave the same mark.

## To undo

`Reflection::DefinitionAnswer::Overrides.dynamic_through?` and `.dynamic?`, and the `dynamic_through_the_hit` list of `spec/integration/definition_position_witness_spec.rb`. Pinned there and by "refuses where an entry up to the first hit carries the dynamic mark" and "refuses where a holder ahead of the class carries the dynamic mark" in `spec/rigor/reflection/definition_answer_spec.rb`, and the `dynamic_redefinition`, `dynamic_subclass`, `dynamic_subclass_ivar` and `dynamic_includer` witness fixtures.
