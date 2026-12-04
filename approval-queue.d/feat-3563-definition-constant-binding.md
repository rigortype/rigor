# `Reflection::ConstantBinding.resolve` names a constant by walking the lookup's spellings, held to the ladder's type

- **PR:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Issue:** [#3563](https://github.com/rigortype/rigor/issues/3563)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-04

## Background

The issue names `Reflection.resolve_constant_binding` as the read behind a constant's definition, and gates it on
agreeing with `Reflection.resolve_constant_type` on every constant read of the integration fixtures. No such
function existed. `resolve_constant_type` answers a type; a type does not say which constant it was found under
(`K = Foo` and `Foo` both type as `singleton(Foo)`, and their declarations are in different places).

## Options and trade-offs

- **Note the answering candidate inside the one ladder.** `constant_type_at` is the single function every rung
  asks, so a note there names the candidate exactly. The first version did this with a fiber-local list. It is
  per-thread typing state outside a `TypingState` slot, which ADR-129's gates reject, and it put a call on the
  ladder's hot path.
- **Thread the note through the ladder's arguments.** No thread state, and a new parameter on a dozen functions
  of the engine's constant resolution and on the `Reflection` facade.
- **Walk the spellings beside the ladder and hold the result to the ladder's type.** The read lists the names
  Ruby's lookup spells (under each `Module.nesting` entry, under each project ancestor of the innermost one, then
  alone), takes the first some source knows, and answers it only where `resolve_constant_type`, asked for that
  name rooted, gives the type it gave for the reference. It repeats the order of three rungs. Where the two would
  differ (a path's tail under an ancestor, a chain that did not settle, a stop behind an RBS-only mixin) the types
  differ and the answer is `:undecided`, which a reader that lists refuses on.

## Decision

Walk the spellings and hold the result to the ladder's type. The engine's ladder is unchanged, nothing is stored
per thread, and a class's type carries its name, so for the bindings the lane answers (classes and modules) the
check is exact. The agreement example over the integration fixtures holds the read to the typed ladder on every
constant read there.

The read is `Reflection::ConstantBinding.resolve`, a function of the value it answers, and not the
`Reflection.resolve_constant_binding` the issue spells: it needs nothing of the facade's private ladder.

## To undo

Delete `lib/rigor/reflection/constant_binding.rb`; `Reflection::DefinitionAnswer.for_constant` is the only
reader.
