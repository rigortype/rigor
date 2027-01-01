# The marks on a write in a typed operand take a row in `producers.yml`

- **PR:** [#4503](https://github.com/rigortype/rigor/pull/4503)
- **Issue:** [#4303](https://github.com/rigortype/rigor/issues/4303)
- **Class:** gate-row
- **Precedent:** [#3697](https://github.com/rigortype/rigor/pull/3697)
- **Decided:** 2027-01-01

## Background

`spec/rigor/declaration_facts/producers_spec.rb` lists every method and module body under `lib/` that names the nodes of a class or module, in case it decides what a declaration is. `TypedOperandDoubt` marks a variable that a write in an operand may have changed. A local, instance variable or class variable of a class body is another variable than one of that name outside, so the walk has to tell such a body from its header.

## Options and trade-offs

- **Add the entry.** It names no class and derives no declaration context, so the gate has nothing to protect here.
- **Leave class bodies to the walk as they were.** A true report is lost on a variable that only shares its name with one in the body.
- **Leave class bodies out of the walk.** The marks on slots that `master` sets there go too, and that added a report.

## Decision

The first, as #3697 did for `References::LocalSources`, which also names these nodes only to find where one set of locals ends. The file's entry has two keys, `Rigor::Inference::TypedOperandDoubt` for the set of nodes and `#each_part` for the method that reads it.

## To undo

Remove the entry together with `OWN_BODY` and the `inner` argument in `lib/rigor/inference/typed_operand_doubt.rb`.
