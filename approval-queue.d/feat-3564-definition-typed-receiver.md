# The typed lane maps a receiver's type as `call.undefined-method` does, widens no local, answers `Foo.new` only with a receiver, and refuses a plugin's member

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** open-choice
- **Precedent:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Decided:** 2026-12-05

## Background

`docs/internal-spec/language-server.md` § "Targets" left four readings to the typed lane: how a type maps to a class ("as hover maps them", while hover renders a type and maps none), which local is "widened", which calls are `Foo.new`, and when a candidate is "plugin-generated".

## Options and trade-offs

- **The class of a type.** Hover has no mapping; `CheckRules::ReceiverPredicates.concrete_class_name` is the one `call.undefined-method` and the argument rules read (a literal to its class, a tuple to `Array`, a refinement to its base). Every other carrier (`Dynamic`, `top`, an intersection, an interface, a struct carrier) names no class Rigor can stand behind and is `opaque_receiver`.
- **A widened local.** The specification names `extend`, `class << x` and `def x.name`. `define_singleton_method`, `singleton_class` (a later `include` or `define_method` on it) and `instance_eval` / `instance_exec` (a `def` in the block) widen the same way, and the typer widens none of them. Fix round 1 added `include` and `prepend` (a local holding a class), a `send` naming any of them or a name no literal spells, and `extend_object` with the local as its argument (`feat-3564-definition-receiver-source.md`); a call chain on any receiver now refuses on its own.
- **`Foo.new`.** Read for a call with a receiver typed as a class object (`Foo.new`, `self.new` in a class method). A receiverless `new` keeps the ordinary candidate set, as the syntactic lane answers it, so the two lanes agree on every self call. The fall-through from `self.new` to `initialize` to the class's sites happens only on `no_definer` or `rbs_site_unavailable` (no project definer); any other refusal stands.
- **A plugin's member.** `MethodDispatcher.plugin_member_answers?` is the typer's own test for a member a plugin tier answers (a column reader, an association, a synthetic method). Where it answers, the tables hold no such member, and a project `def` of the name further up the chain is not what Ruby calls: `generated`. An error in the test refuses as `generated` too.

## Decision

As listed. Each picks the reading that cannot turn into a single wrong location, and the first and the last reuse a test the engine already relies on.

## To undo

`TypedLane::Reading#class_of`, `ReceiverSource::WIDENING_CALLS`, `#constructor?` with `#new_answer`, and `#generated?`; each has a "typed lane" example in `spec/rigor/language_server/definition_provider/typed_lane_spec.rb`.
