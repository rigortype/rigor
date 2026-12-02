# A local whose scope calls `binding` or `eval` still answers its Prism declaration in go to definition

- **PR:** [#3608](https://github.com/rigortype/rigor/pull/3608)
- **Issue:** [#3561](https://github.com/rigortype/rigor/issues/3561)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-03

## Background

143-S1 answers `textDocument/definition` for locals. The lane brief listed `binding.local_variable_set` among the
cases to "refuse, don't guess". The internal spec's closed list of refusal reasons has no reflective reason, and the
spec's Targets table says a local answers its declaration.

## Options and trade-offs

- Refuse (`null`) any local whose scope calls a reflective method. Costs every definition answer in a scope that
  calls `binding` (common in ERB-rendering and debugging code), and needs a reason the closed list does not have.
- Answer the Prism declaration, and refuse only names no local declares. `local_variable_set` can change a local's
  value but cannot create a local the parser reads: a name only it, or an `eval` string, assigns stays a method call
  in the source, so its declaration is never a guess.

## Decision

The second. A cursor on a `local_variable_set` symbol, on a name only that call or an `eval` string assigns, or
inside a string answers `no_target`. `LocalBinding#reflective?` still reports the scope so local rename (#3565) can
refuse with `local.reflective`, where a reflective write does matter.

## To undo

Refuse in `DefinitionProvider#answer` when `binding.reflective?`, add a reason to the internal spec's closed list,
and flip the `local_binding_spec.rb` / provider examples.
