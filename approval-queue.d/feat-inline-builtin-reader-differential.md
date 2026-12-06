# The ADR-141 differential gate adds an `absent` row class and compares facts with four stated folds

- **PR:** [#3804](https://github.com/rigortype/rigor/pull/3804)
- **Issue:** [#2542](https://github.com/rigortype/rigor/issues/2542)
- **Class:** gate-row
- **Precedent:** [ADR-141](../docs/adr/141-builtin-inline-rbs-reader-default.md)
- **Decided:** 2026-12-07

## Background

WD6 names three row classes (`equal`, `builtin_notice`, `gem_defect`) and forbids an empty `equal`
comparison. The required `# rbs_inline: disabled` and magic-comment rows contribute nothing on either
reader, so none of the three fits them. The readers also differ by design in places that are not
facts: a bare `def` renders `(untyped x) -> untyped` on the gem and `(?) -> untyped` on the built-in reader.

## Options and trade-offs

1. Force those rows into `equal` with an empty comparison allowed. The gate would then pass when it
   reads nothing.
2. Add an `absent` class. Both readers must return nil, and a control must contribute on both: the
   file without its first line, or without the magic-comment requirement.

On normalisation:

- The parameter list of a `rigor:v1:inferred-signature` member is folded away, because the engine reads
  that member's arity from the `def` (`Source::ParameterEnvelope`).
- `builtin_notice`'s subset admits a skeleton where the gem has a type, only at the same visibility and
  with every provenance marker the gem carries.
- It admits fewer member annotations (`%a{pure}`, an `@extrbs` refinement), never a missing
  `rigor:v1:inferred-return` or `rigor:v1:inferred-signature`: a member without one would claim a type
  the gem says was defaulted.
- It admits a module without the self-types the gem read (`@rbs module-self Foo`), which is fewer
  constraints. A class gets no superclass fold: a superclass left out is `Object`, a different claim,
  so a file using `@rbs inherits` stands down instead.

## Decision

Option 2, plus the four folds. Each fold is written in the spec header, and none lets a different
type or kind through.

## To undo

Drop the `absent` class and the folds in `spec/integration/plugins/rbs_inline_reader_differential_spec.rb`.
