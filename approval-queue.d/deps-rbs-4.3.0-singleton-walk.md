# On rbs 4.3, the singleton-side missing-type check mirrors what rbs 4.2's eager builder rejected

- **PR:** [#4109](https://github.com/rigortype/rigor/pull/4109)
- **Issue:** [#4102](https://github.com/rigortype/rigor/issues/4102)
- **Class:** open-choice
- **Precedent:** [#3955](https://github.com/rigortype/rigor/pull/3955)
- **Decided:** 2026-12-22

## Background

rbs 4.3's `DefinitionBuilder` resolves method types lazily and no longer raises `NoTypeFoundError` for a dangling
member type. #3955 added a post-build walk to restore the eager line's degradation. Its singleton walk took the
singleton members (`def self.x:`), a side the eager builder never validated. Under rbs 4.3 this produced warnings
rbs 4.2 never gave: Rigor's own `WorldRegistry`, and a project whose `def self.make: () -> Holder` named a class only
an inline `@rbs!` declares. Each warning degraded the whole class to `Dynamic[top]`. #4102 asked whether the walk
should mirror the eager line, or whether the missing types should be declared.

## Options and trade-offs

- Keep the singleton-member walk and declare `WorldRegistry::Part`/`Input` in `sig/`. This fixes Rigor's own
  warning only. Users keep a 4.3-only warning and a `Dynamic[top]` class on correct code, and the declarations move a
  provenance residue pin from 0 to 14.
- Mirror the eager builder: run the instance-side walk for both sides. Probes against rbs 4.2.0 show that
  `build_singleton` raised for a dangling instance-side member type (the class-level `validate_type_params`), and never
  for a `def self.x:` type. rbs 4.3 still raises eagerly for an `extend` argument.

## Decision

Mirror the eager builder. This revises #3955's choice for the lazy line, which walked the singleton members; it does
not follow it. A program that builds on rbs 4.2 builds the same on 4.3, and nothing new degrades correct
code (ADR-5). The error also keeps the name as the type spells it (`::Nope::Entry`), as the eager raise did.
`Part`/`Input` stay undeclared, as they were on rbs 4.2.

## To undo

Restore the `singleton:` keyword of `RbsLoader.first_unresolved_reference` and its singleton-member filter, and the
4.3 branch of `rbs_loader_spec.rb`'s "reports nothing for the positions the builder does not validate".
