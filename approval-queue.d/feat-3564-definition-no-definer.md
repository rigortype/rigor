# A name with no definer refuses: go to definition answers no `method_missing`, and a union drops no member

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** open-choice
- **Precedent:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Decided:** 2026-12-05

## Background

`docs/internal-spec/language-server.md` said a union receiver answers the union of its members' answers, "a member on which the name is closed-absent contributes its closed `method_missing`, or nothing when it has none", and the candidate table answered "a closed `method_missing` on the same chain" for a set with no hit, no external that may answer and no mark. An earlier round of #3701 read "closed absence" as no taint, no ownerless `def` and no external entry, and answered the class's `method_missing` there. #3701's review found wrong single locations against CRuby's `TracePoint` in every form of it: a subclass's `method_missing` (`SubGhost`) over the class's, an includer's `method_missing` over a module's absence, a gem's `Object#to_param` or `Hash#to_query` the project's paths do not hold, and a private method called on another receiver.

This is the coordinator's decision on #3701's first fix round (2026-12-05): the closed-absence answer is gone. A call with no definer refuses as #3662 did (`no_definer`, `unsettled_no_definer`, or `rbs_site_unavailable` / `external_unknown` for a class RBS knows or no source knows), it never answers `method_missing`, and a union never drops a member whose answer is absent. This entry records it for the maintainer's ratification.

## Options and trade-offs

- **Keep a closed absence with a wider closing test** (subclasses' and includers' `method_missing`, the gems' reopenings). The review's shapes show the test has no end: what may stand ahead of a class's absence is anything outside the tables.
- **Refuse.** Never wrong; `C | nil` without safe navigation refuses where it answered `C#greet`, and a `def` of a class with a project `method_missing` answers nothing where the name is missing.

## Decision

Refuse. `x&.greet` still leaves `nil` out, which is Ruby's own rule rather than an absence, and a union with no member left is `no_definer`. The typed lane also refuses (`no_definer`) a call on a receiver other than `self` where the method may be private or protected, or where only a top-level `def` (a private method of `Object`) would answer it.

## To undo

`Reflection::DefinitionAnswer.for_method` and `.union`, and `DefinitionAnswer::Absence.no_hit`; `TypedLane::Reading#hidden?` for the visibility rule. Pinned by "a name with no definer" and ".union" in `spec/rigor/reflection/definition_answer_spec.rb`, the typed lane's union, safe-navigation and private examples, the BasicObject proxy example of the syntactic lane's spec, and the `ty` and `private_explicit` witness fixtures.
