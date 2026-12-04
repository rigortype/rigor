# The constant ladder notes which candidate answered, and `Reflection::ConstantBinding.resolve` reads it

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

- **A second ladder that returns names.** It would repeat the nesting, ancestor and path rungs, the #1290 stop
  and the #1698 stop, and could drift from the first.
- **Rebuild the candidates after the fact** and keep the one whose type equals the answer. It needs the same
  rungs to enumerate candidates, and two constants of one type are indistinguishable.
- **Note the answering candidate inside the one ladder.** `constant_type_at` is the single function every rung
  asks. It now passes each answer through `ConstantBinding.note`, which appends `[candidate, kind, type]` to a
  fiber-local list while a `ConstantBinding.resolve` call is in progress and does nothing otherwise. The cost
  outside such a call is one fiber-local read per candidate that some source answers; a candidate no source
  answers pays nothing.

## Decision

Note the candidate inside the ladder. ADR-119's amendment took the same shape for methods: `candidate_set` and
`resolve` "run one computation", so the value a listing reader gets cannot disagree with the verdict a typing
reader gets. The binding is the one name noted; several names, or a stop behind an RBS-only mixin's ancestry,
answer `:undecided`, on which a reader that lists refuses.

The read is `Reflection::ConstantBinding.resolve`, a function of the value it answers, and not the
`Reflection.resolve_constant_binding` the issue spells. A public function of the `Reflection` facade must have a
row in `sig/rigor/reflection.rbs` (the RBS sig drift example of `spec/rigor/public_api_drift_spec.rb`), and this
change was told to stop before any `sig/` row or provenance pin moved. Nothing but the spelling differs; moving it
onto the facade is one delegating function and the signature row.

## To undo

Delete `lib/rigor/reflection/constant_binding.rb` and the six `ConstantBinding.note` calls in `lib/rigor/reflection.rb`
(each wraps a value the function returned before). `Reflection::DefinitionAnswer.for_constant` is the only
reader.
