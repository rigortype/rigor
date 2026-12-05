# Typed and widened definition answers refuse where a project file mixes a module into an object no constant names, or a module no source declares

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** open-choice
- **Precedent:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Decided:** 2026-12-05

## Background

The discovery tables place a mixin whose target is a literal constant or `self`, and whose argument names a module they hold or RBS knows. #3701's second review found wrong single locations where neither holds: a class prepended through a parameter (`def setup(k) = k.prepend(Loud)`, then `A.new.greet`), an instance extended through `send(:extend, Loud)` or `singleton_class.include(Loud)` elsewhere, and a module named through a constant alias (`L = Loud; extend(L)`, #3702's a7 and a7c). Any of these may put a method ahead of any class's.

This is the coordinator's decision on #3701's second fix round (2026-12-05), applying the R3 lane's rule to go to definition. This entry records it for the maintainer's ratification.

## Options and trade-offs

- **Trace each target.** The target of `base.include(M)` is whatever calls the hook; of `k.prepend(M)`, whatever the caller passes. No table holds either.
- **Refuse project-wide.** Where any of the project's Ruby files (the fold's and every other one under the configuration file's directory, `DefinitionProvider::Corpus#wild?`) mixes a module into a local, a parameter or a call's value (`send` naming a mixin with a literal included, `singleton_class.include`, an `extend_object` of one, a mixin in `class << x`), or mixes into a project class or at the top level a module no project file declares and RBS does not know, every answer of the typed lane and every widened answer of the syntactic lane refuses. A call that passes only literals is no mixin (`rdoc_files.include("README")`).
- **Scope a mixin whose target a constant or `self` names.** The first kind has no known target and stays project-wide, and so does a top-level mixin (into `Object`). A mixin of an undeclared module into a named class or module reaches only the objects whose chain holds that target: the answers that refuse are those whose class's chain, or a holder of it, names it.

## Decision

The second, which the coordinator accepted in #3701's third round (2026-12-05) as their decision: a mixin into a named class or module reaches only the objects whose chain holds it, so the answers whose chain or holders do not name it stand. The coordinator first asked for the first. Measured on this branch: Redmine has 31 mixins of the first kind in 20 files (28 of them `base.extend(ClassMethods)` / `base.send(:include, …)` in a module's `self.included(base)` hook, one `target_root.prepend(MenuItem.new(…))` on a tree, two other calls of the name), so before the third round every typed and widened answer there refused either way. Liquid has none of the first kind and one of the second, `include(filter)` in `Liquid::StrainerTemplate#add_filter`; project-wide, it refuses every Liquid answer; scoped, Liquid answers 316 of its 2,581 traced call sites, 0 of them wrong. The F-11 tables in #3701's body give both counts.

**Hooks** (the coordinator's decision in #3701's third round). A mixin on a hook's parameter (`def self.included(base) = base.extend(ClassMethods)`, `base.send(:include, M)`, an `include` in `base.class_eval { }`, in `included`, `extended`, `prepended` or `inherited`) is no mixin into an unknown object: it lands on the owner's includers, extenders or subclasses. The coordinator's condition is that set being closed: known from the project and the outside closure, with no wild or undeclared mixin of the owner. A mixin with no known target already refuses everything; a mixin of an undeclared module into a named target `T` may be the owner under another name, so `T` joins the set, which stays known. On each member, the mixed-in module refuses the answers it reaches where it may define the name (one no source declares always may); listing the module's method instead is left to a later slice. After the final review (h10c, the coordinator's ruling), the hook's owner is a member too: a subclass a test file declares gets the hook's module, and no table names it, so an answer that reaches the owner refuses wherever the module may define the name.

**What is no mixin** (this branch's reading, by the precedent that a call Ruby would reject is not the call it names). A call that passes only literals (`rdoc_files.include("README")`), an `extend_object` with other than one argument (Redmine's `Import#extend_object(row, item, object)`), and a call on an unnamed object whose every argument is `Const.new` of a project class with no project definer of a singleton `new` (h8c: a `self.new` may return a module) and no undeclared superclass (Redmine's `target_root.prepend(MenuItem.new(…))`, a tree's own `prepend`) put no module on any chain. The corpus parses each file for the configured `target_ruby` (h11), and its cache keys by that version. A file on disk that does not parse (Redmine's ERB generator templates under `.rb` names) is read as empty, since Ruby cannot load it; an open document that does not parse refuses everything.

**Reflective spellings** (ADR-132 WD5, #3701's CI round). `CorpusFacts` and `ReceiverSource` read a `send` through `Source::ReflectiveCall`, so a `method(:extend).call(M)` handle, a nested `send(:public_send, :include, M)` and `instance_method(:include).bind_call(k, M)` read as the `send` does, and a splat that hides the object or the arguments (`bind_call(*a)`) makes the mixin wild. Neither Redmine nor Liquid spells one, so their answers do not move.

With hooks placed and those three readings, Redmine's corpus has no mixin of unknown target left; its answers come back with 0 wrong and 0 omitting (the F-11 table in #3701's body).

## To undo

`DefinitionProvider::Corpus#wild?` and `CorpusFacts` (the `wild` count, the mixin arguments and the hook mixins); `DefinitionAnswer.reached_names` scopes a named target, and `Corpus#hook_members` / `#hook_defines?` place a hook's mixin; the lanes ask `wild?` in `SyntacticLane#unplaced?` and `TypedLane::Reading#answer`. Making the second kind project-wide is one line in `Corpus#compute_targets`. Pinned by `corpus_spec.rb` § "#wild?", `corpus_facts_spec.rb`, the position witness's `wild_corpus` list, and the `prepend_through_a_parameter`, `extend_by_send_elsewhere`, `singleton_class_include_elsewhere`, `constant_alias_extend_self`, `constant_alias_extend_local`, `hook_class_methods`, `hook_class_methods_other_name`, `hook_outside_includer` and `hook_send_include` witness fixtures.
