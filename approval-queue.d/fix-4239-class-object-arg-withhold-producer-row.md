# `ClassObjectFlow#opened_body` is recorded in producers.yml as a local-scope gate that derives no declaration context

- **PR:** [#4330](https://github.com/rigortype/rigor/pull/4330)
- **Issue:** [#4239](https://github.com/rigortype/rigor/issues/4239)
- **Class:** gate-row
- **Precedent:** [#3697](https://github.com/rigortype/rigor/pull/3697)
- **Decided:** 2026-12-25

## Background

`call.argument-type-mismatch` now asks, for a class-object argument the parameter refuses only in part, whether the
argument is the only read of its local. `Analysis::CheckRules::ClassObjectFlow` answers by counting each local's reads
and writes per local scope, and a local scope ends at a `def`, a class or module body, or a `class <<` body. Because
`opened_body` names `Prism::ClassNode`, `Prism::ModuleNode` and `Prism::SingletonClassNode` to find those ends,
`producers_spec.rb`'s ADR-119 tripwire lists it as a declaration producer. The gate asks for either a `producers.yml`
row with a reason, or a move onto `DeclarationWalk::Context`.

## Options and trade-offs

- **Record a row in `producers.yml`.** The census records no declaration fact: it names no class and reads no nesting or
  visibility. The node types say only where one set of locals ends and another begins.
- **Move it onto `DeclarationWalk::Context`.** That context carries class nesting, visibility and module_function state,
  none of which a count of local reads needs. Threading it through would couple a check rule's per-file helper to the
  declaration walk.
- **Count locals per file, not per scope.** Two methods that each use a local named `c` would then read as one local
  with two reads, and the report would be withheld on a direct flow the rule is meant to keep.

## Decision

Record the row. #3697 recorded `References::LocalSources`, which lists the writes of each local of one local scope with
the same four node types as its scope gate and derives no declaration context, as such a row. This is the same kind of
reason in the same gate file.

## To undo

Delete the `lib/rigor/analysis/check_rules/class_object_flow.rb` entry from
`spec/rigor/declaration_facts/producers.yml`, and either move the scope boundaries onto `DeclarationWalk::Context` or
revert the rule the census serves. Nothing else depends on the row.
