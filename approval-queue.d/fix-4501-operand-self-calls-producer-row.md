# The search for what an operand's self-call writes takes a row in `producers.yml`

- **PR:** [#4507](https://github.com/rigortype/rigor/pull/4507)
- **Issue:** [#4501](https://github.com/rigortype/rigor/issues/4501)
- **Class:** gate-row
- **Precedent:** [#4503](https://github.com/rigortype/rigor/pull/4503)
- **Decided:** 2027-01-02

## Background

`spec/rigor/declaration_facts/producers_spec.rb` lists every method and module body under `lib/` that names the nodes of a class or module, in case it decides what a declaration is. `OperandIvarRewrites` searches the body of a called method for assignments to instance variables. An `@x` inside a nested `def` or class body does not run there, or belongs to another object, so the search stops at those nodes.

## Options and trade-offs

- **Add the entry.** The search names no class and derives no declaration context, so the gate has nothing to protect here.
- **Search through those bodies too.** A write that never runs would count, and a true `nil` report would be lost for it.
- **Share `DirectIvarWrites`' walk, which has an entry already.** That walk answers another question (which writes may be `nil`) and its module is at the length limit.

## Decision

The first, as #4503 did for `TypedOperandDoubt`, which also names these nodes only to find where one set of variables ends. The file's entry has two keys, `Rigor::Inference::OperandIvarRewrites` for the set of nodes and `#read_writes` for the method that reads it.

## To undo

Remove the entry together with `NON_RUNNING_NODES` and `read_writes` in `lib/rigor/inference/operand_ivar_rewrites.rb`.
