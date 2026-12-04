# Where a name has no definer and nothing can define it out of the tables' sight, go to definition answers `method_missing`, and a union member contributes nothing

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-05

## Background

`docs/internal-spec/language-server.md` § "Targets" says a union receiver answers the union of its members' answers, "a member on which the name is closed-absent contributes its closed `method_missing`, or nothing when it has none; a member that refuses refuses the request", and the candidate table answers "a closed `method_missing` on the same chain" for a set with no hit, no external that may answer and no mark. Neither defines "closed-absent", and the syntactic lane read no `method_missing` (#3662). The typed lane needs both: `x.greet` on `C | nil` is the commonest union there is.

## Options and trade-offs

- **Any `no_definer` is an absence.** `C | D` where `D` may carry the name by a mixin the tables do not record answers `C#greet` alone, while Ruby calls the mixin's for a `D`: a wrong single location.
- **Closed only (`known?` and no taint).** Redmine's every candidate set carries the `object_extension` taint (a method body extends an object with a module of unrecorded methods), so `C | nil` would refuse everywhere, although no object extension can reach `nil`.
- **Closed absence.** `no_definer` with no taint, no `def` of the name discovery files under no owner, and no external entry that may answer; the `object_extension` taint does not count for `NilClass`, `TrueClass`, `FalseClass`, `Integer`, `Float` and `Symbol`, whose instances have no singleton class (`extend` raises on them). On a closed absence the side answers its `method_missing`'s sites, or keeps the absence where only `BasicObject`'s answers and nothing out of the tables' sight may define one (the same taint and ownerless-`def` tests, read on the `method_missing` set). A class RBS knows reads its own declaration first (`rbs_site_unavailable` where it holds the name), and a class neither the project nor RBS knows refuses as `external_unknown`, since the chain reads a receiver's class as a project entry whatever it is.

## Decision

The third, in `Reflection::DefinitionAnswer` so both lanes read it: a self call in a `def` of a class with a project `method_missing` now answers that `method_missing` where it answered `no_definer` (the BasicObject proxy example of the syntactic lane's spec). A non-closed `no_definer` member refuses the union.

## To undo

`Reflection::DefinitionAnswer::Absence.no_hit` computes `closed`; `DefinitionAnswer.for_method` reads `method_missing` and `DefinitionAnswer.union` drops closed absences. Pinned by "a closed absence" and ".union" in `spec/rigor/reflection/definition_answer_spec.rb` and the `ty` witness fixture.
