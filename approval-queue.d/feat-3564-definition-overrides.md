# A receiver that may be a subclass's instance lists the subclass's overrides, and a class macro ahead of the hit refuses

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** open-choice
- **Precedent:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Decided:** 2026-12-05

## Background

`docs/internal-spec/language-server.md` said "A method answer is for the receiver's static class", written for the implicit-self call, whose class is its `def`'s owner. The issue's falsifier F-11 ran a Redmine test subset under `TracePoint(:call)` and asked the provider at every explicit receiver Ruby called through; any single location that was not the method Ruby entered is a wrong answer, and the lane must refuse more until there are none. Two shapes gave wrong single locations at explicit receivers: a receiver typed as a base class whose value was a subclass's instance (`query.build_from_params` typed `Query`, run on an `IssueQuery`; `self.available_display_types` in `Query`, run on a `ProjectQuery`), and a class macro that defines the method on the receiver's class ahead of the superclass's `def` (`alias_attribute :name, :lastname` in `Group`, ahead of `Principal#name`).

## Options and trade-offs

- **Refuse any receiver whose class has a project subclass or includer.** Never wrong, and refuses every call on an STI base class or a mixin, the bulk of a Rails application's model calls.
- **List the overrides.** The answer holds the static class's sites and every definer a project subclass or includer puts ahead of that class on its chain; where one of them is an external entry that may define the name, or an entry a class macro names it on, refuse with that reason. A receiver whose value is of exactly its class (a constant, a literal, `Foo.new` on a constant) is not widened. Self calls are widened the same way (`feat-3564-definition-self-overrides.md`). A receiver read from a call or an instance variable such a class may override refuses as `opaque_receiver` (#3697's review, shape f2).
- **A class macro.** The tables record the macro's name as an opaque envelope with no definer row, which is what the `dynamic_surface` taint reads; the set is tainted, but its first hit is still the only candidate. Refuse (`site_unrecoverable`) where such an entry stands ahead of the first hit: the macro's method is what runs, and only the member reader of a later slice could place it. It is read in both lanes.

## Decision

List the overrides, and refuse on a macro ahead. It follows the ruling that a set the tables may not close answers every plausible candidate, and the counts are in the PR body's F-11 table.

## To undo

`Reflection::DefinitionAnswer.with_descendants` and `DefinitionAnswer::Overrides`; `TypedLane::Reading#descendants` decides which receivers widen. Pinned by "the definers ahead of a set's own" in `spec/rigor/reflection/definition_answer_spec.rb`, the subclass and macro examples of the typed lane's spec, and the `subclass_override` and `macro_ahead` witness fixtures.
