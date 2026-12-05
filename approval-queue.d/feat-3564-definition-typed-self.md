# The typed lane reads `self` only where no block the typer cannot prove keeps it stands around the call or its `def`

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** open-choice
- **Precedent:** [#2861](https://github.com/rigortype/rigor/issues/2861)
- **Decided:** 2026-12-05

## Background

The typed lane answers an implicit-self call in a block, a class body or a `def` discovery files under no owner, and a `self.` receiver, from the `self` type the typer built at the call. `docs/internal-spec/language-server.md` says "A block whose `self` is unknown: `unknown_self`" and does not say which blocks those are. The typer keeps the enclosing `self_type` inside every block and marks the ones it cannot model (`Scope#block_self_unknown?`, issue #316), so the type alone is not the answer. It also types the body of a `def` written in an `included do` block with the module as `self`, while Ruby runs it on the includer.

## Options and trade-offs

- **Trust `self_type` wherever it is set.** Answers every block. A block a DSL runs with `instance_exec` (RSpec, a Rails `included do`, a project helper) answers the enclosing class's method while Ruby calls another object's: a wrong single location, the worst answer the section names.
- **Refuse every block.** Never wrong, and refuses `rows.each { helper }`, the commonest block in application code.
- **Trust `self` where the typer proves it.** No mark, or the mark of a block `Inference::SelfPreservingBlock` proves runs under its caller's `self` (a catalogued iterator: `each`, `map`, `times`, `tap`), read at the call and at every `def` around it, so a `def` in a block of unknown `self` refuses too. A receiver read from `self` (`self`, an instance variable, an implicit-self call, `super`) refuses with it.

## Decision

The third. It reads the typer's own proof (#2861) instead of a second list, and it refuses exactly where the typer refuses to report `call.undefined-method` on an explicit `self`. The typed witness carries a `rebinding_block` fixture (a block run on another object) and an `included_block_def` fixture (a `def` in a concern's `included` block), where Ruby calls a method the lexical `self` does not name.

## To undo

`TypedLane::Reading#self_known?` and `#modelled_self?` hold the rule; the "a refusal" examples of `spec/rigor/language_server/definition_provider/typed_lane_spec.rb` and the two witness fixtures pin it.
