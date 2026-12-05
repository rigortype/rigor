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
- **List the overrides.** The answer holds the static class's sites and every definer a project subclass or includer puts ahead of that class on its chain; where one of them is an external entry that may define the name, an entry a class macro names it on, or an entry that carries the dynamic mark (a computed `define_method`, a `class_eval` string), refuse with that reason. A receiver whose value is of exactly its class (a constant, a literal, `Foo.new` on a constant whose class object has no project `new`) is not widened. Self calls are widened the same way (`feat-3564-definition-self-overrides.md`). Where the receiver's value comes from a call, a block parameter, a global, or an instance variable written out of the typer's sight, it refuses as `opaque_receiver` (`feat-3564-definition-receiver-source.md`).
- **A class macro.** The tables record the macro's name as an opaque envelope with no definer row, which is what the `dynamic_surface` taint reads; the set is tainted, but its first hit is still the only candidate. Refuse (`site_unrecoverable`) where such an entry stands ahead of the first hit: the macro's method is what runs, and only the member reader of a later slice could place it. It is read in both lanes.

## Decision

List the overrides, and refuse on a macro ahead. It follows the ruling that a set the tables may not close answers every plausible candidate, and the counts are in the PR body's F-11 table.

**A module's instance side is open** (the coordinator's decision on #3701's first fix round, 2026-12-05). The earlier round closed a module's set where the tables named a project class that includes it. #3701's review found wrong single locations where they named one and another includer stood outside the tables: a Rails helper a controller includes and the framework mixes into its views, a module a project class and a test class include, a concern a model and a test dummy include, a module a project reopening mixes into a gem's class, and one mixed into `Object`. Every self call in a module's instance method, and every receiver typed as a module's instance, now refuses (`unknown_self`, `opaque_receiver`) but in a module that is its own extender (`extend self`, `module_function`), whose module object is the receiver. Precedent: false positives outrank coverage (ADR-0, ADR-5, `AGENTS.md`). The coordinator recorded it as a decision for the maintainer's ratification.

**Files outside the fold.** A project class may be subclassed where the tables do not look: #3701's review found a test class (`Tag#parse`, `Tag#render`, `Drop#liquid_method_missing` on Liquid) and a vendored library. Before a lane widens an answer it reads the text of every `.rb` file under the configuration file's directory the fold does not read, less `vendor/bundle`, `.bundle` and `node_modules`, and refuses as open where one spells the method's name and the name of the static class or of a project class or module that holds it. The coordinator asked for the configured `test_paths:` read through discovery, or, if that was not cheap, an open set wherever `test_paths:` is configured; a discovery pass over a second file set per request is not cheap, and the second option refuses every widened answer in every project with tests. The text test reads more files than `test_paths:` and is a superset of what discovery would find but for a name built at run time.

## To undo

`Reflection::DefinitionAnswer.with_descendants` and `DefinitionAnswer::Overrides` (`open_includers?` holds the module rule); `TypedLane::Reading#descendants` decides which receivers widen, and `DefinitionProvider::OutsideTexts` holds the text test. Pinned by "the definers ahead of a set's own" in `spec/rigor/reflection/definition_answer_spec.rb`, § "a self call a subclass or an includer may override" of the syntactic lane's spec, the subclass, macro and outside-file examples of the typed lane's spec, `outside_texts_spec.rb`, and the `subclass_override`, `macro_ahead`, `dynamic_subclass` and `dynamic_includer` witness fixtures.
