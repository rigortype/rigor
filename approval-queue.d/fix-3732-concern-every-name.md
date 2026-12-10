# Read a listed ActiveSupport::Concern's calls by an inert allowlist, so a callback or validation macro does not make it answer every name

- **PR:** [#3895](https://github.com/rigortype/rigor/pull/3895)
- **Issue:** [#3581](https://github.com/rigortype/rigor/issues/3581)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-10

## Background

#3732 (for #3581) lists every module a non-constant `include` or `prepend` mixes in on every resolution chain, and a listed module that has any body call or hook-block call "answers every name", which makes every read decline. In GitLab one listed module, `RecordsUploads::Concern`, calls `after :store, …` and `before :remove, …` in its `included` block, so every chain declined every name: the `app/controllers` typing census fell from 14,254 typed sites (before #3732) to 461. #3895 narrowed the read for concerns. Its first round used a denylist of definer calls, which the review showed missed `attr`, `undef_method`, `delegate`, associations, `enum`, `serialize`, project macros and more, and which excused a body call by name when the `included` block called the same name.

## Options and trade-offs

- Keep #3732's read: sound for any concern, but GitLab typing collapses (461).
- A definer denylist: keeps GitLab, but every Rails or gem macro that generates methods (and overrides a superclass's method on the includer) has to be listed, and a miss folds a condition Ruby does not fold.
- An inert allowlist: a concern's body or hook-block call stops answering every name only when it is the concern's own `class_methods` / `included` / `prepended` statement, or matches the callback / validation pattern (`before*`, `after*`, `around*`, `validate`, `validates*`) or is `raise` / `fail`, and the project defines no method of that name that a class body's call can reach (a singleton method anywhere, an instance method of a module or of `Class` / `Module` / `Object` / `Kernel` / `BasicObject`, a `refine` block's method). No call is inert while a `method_missing` may answer a class body's call (a class's singleton one, or an instance one of those five). The residual boundary: a gem macro whose name matches the pattern and that defines an instance method on the includer, or a module's instance `method_missing` that a class object reaches through `extend`, is read as defining nothing.
- The allowlist with "the project defines the name on any owner" as the exclusion: GitLab defines instance methods `before` / `after` on unrelated classes (`Packages::BuildInfosFinder`, the migration observers), so `RecordsUploads::Concern` answered every name again and the census stayed at 461.

The narrow read is off when the project defines a concern DSL method (`class_methods`, `included`, `prepended`, `append_features`, `prepend_features`) on `ActiveSupport::Concern` itself, or includes or prepends into it a module whose definition of one calls a definer (`define_method`, `attr_*`, `alias_method`, `undef_method`, a string eval, an eval or `*_exec` of a block value other than the kept DSL block, a `send` or method object of a computed or definer name, a nested `def`) or is not a readable `def`. GitLab's `Gitlab::Patch::Prependable` keeps the narrow read: its methods call `super`, a `bind_call`, `singleton_class.prepend`, `extend` and a block-pass `class_eval`.

## Decision

The inert allowlist, with the reachable-macro exclusion. GitLab's `app/controllers` census is 13,969 typed sites (against 14,254 before #3732 and 461 on the release candidate). The guard reads GitLab's Prependable patch as benign, so the narrow read applies there. The allowlist errs toward declining, which keeps false positives out; the gem-macro boundary is the remaining way a fold can be wrong.

The reachable-macro name set (`ClassMixed.macro_names`) reads `discovered_methods`, `discovered_def_nodes`, `discovered_singleton_def_nodes` and `discovered_refinements` whole, so `lib/rigor/scope/resolution_chain/class_mixed/concern.rb` is recorded in `spec/rigor/declaration_facts/admission_census.yml` for those four members, justified as `existence` where the gate asks (a name's presence is all it reads), as `class_mixed.rb` already is for `discovered_parameter_envelopes`. Putting it on `Scope` beside `project_method_names` instead would have pushed `lib/rigor/scope.rb` past its file-size budget and added a hand-authored `sig/` row.

## To undo

Make `ClassMixed.concern?` (`lib/rigor/scope/resolution_chain/class_mixed/concern.rb`) return false, or delete that file and call `EVERY_KINDS.include?(key.first)` directly in `read_every` again, and drop its four admission-census rows. The fold rows in `spec/integration/class_mixed_mark_spec.rb` (the `after :store`, `validates`, `raise`, unrelated-class `after` and Prependable-shaped patch examples) then fail, and GitLab's census returns to 461. Nothing else depends on it.
