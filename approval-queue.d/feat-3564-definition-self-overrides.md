# A self call lists what a subclass, includer or extender defines ahead of the def's owner, or refuses where the module's includers are beyond the tables

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** open-choice
- **Precedent:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Decided:** 2026-12-05

## Background

`docs/internal-spec/language-server.md` § "Definition" answered an implicit-self call for the owner of its `def` alone: "a `def` an includer or a subclass overrides is not part of the answer" (the design record's draft, red-team row `mt`, "Stated"). The syntactic lane (#3662) and this PR's typed lane followed it. Falsifier F-11 asked the provider at every call a Redmine test subset made and found the rule gave 37 wrong single locations and 2 lists missing Ruby's method among Redmine's self calls, every one a subclass or includer override: `User#logged?` run on an `AnonymousUser`, the custom field formats' `possible_values_options`, `SafeAttributes#safe_attribute_names` on an `Issue`.

This is the coordinator's decision, made on #3701 on 2026-12-05: the project's rule that a wrong single definition target is worse than a list or a refusal outranks the static-class rule, so the static class is never answered alone where an override may run. This entry records it for the maintainer's ratification.

## Options and trade-offs

- **Keep the static-class rule** and state the wrong singles as a known limit. Rejected: F-11's 37 wrong targets on one application.
- **Refuse every self call whose owner has a subclass or includer.** Never wrong; refuses most self calls in an application's base classes and concerns.
- **List the overrides, refuse where the set is open.** Both lanes widen a self call (in a `def`, a block or a class body) by the definers a project subclass, includer or extender puts ahead of the owner (`DefinitionAnswer.with_descendants`, the mechanism explicit receivers already used). Where the module, or a module holding it, is mixed into no project class's instances and is not its own extender, the set is open and the answer is `unknown_self`: a Rails helper, and a module a class macro includes from its body (the tables put the latter on the extenders' class objects, which is why an extender does not close the set).

## Decision

List the overrides and refuse where open. On the same Redmine run the self calls' wrong single locations and omitting lists go to 0 (the tables are in #3701's body), and the two lanes still agree on every self call in a `def` of the integration fixtures. The binding text is `language-server.md` § "Overrides"; the design record's draft line carries a dated note that it is superseded.

## To undo

`SyntacticLane#self_call` and `TypedLane::Reading#descendants` call `with_descendants` for self calls; dropping the call restores the static-class rule. `Overrides.open_includers?` holds the open test. Pinned by § "a self call a subclass or an includer may override" of `spec/rigor/language_server/definition_provider/syntactic_lane_spec.rb`, the typed lane's subclass examples, and the `subclass_override_implicit` and `unrecorded_includer` witness fixtures.
