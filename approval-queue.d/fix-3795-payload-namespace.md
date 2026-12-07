# A `rigor:v1:` payload class name resolves in the engine through the member's declaration context, and degrades when it resolves to no class or to two

- **PR:** [#3809](https://github.com/rigortype/rigor/pull/3809)
- **Issue:** [#3795](https://github.com/rigortype/rigor/issues/3795)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-07

## Background

A class name inside a `rigor:v1:` payload was used as written, so it named a top-level class: inside
`module Outer; class User`, `non-empty-array[Inner]` named `::Inner`, and correct code reported
`call.undefined-method`. The issue fixes the goal (resolve as RBS resolves the neighbouring signature,
degrade to `dynamic.rbs-extended.unresolved` otherwise) but leaves open where the fix lives, what counts
as "cannot be resolved", and what happens to the plugin's interim guard.

## Options and trade-offs

1. Resolve in the plugin at synthesis, rewriting relative names to absolute ones in the emitted
   annotation. Synthesis cannot see other files or `sig/`, so a class declared elsewhere would stay
   relative or be refused; a hand-written `.rbs` `%a{…}` would keep the defect.
2. Resolve in the engine at use, through `RBS::Resolver::TypeNameResolver` with the lexical context
   of the RBS declaration that holds the annotated member (found by member identity, then by
   equality). Every source of the annotation (gem reader, built-in reader, hand-written `.rbs`)
   gets the same answer RBS gives its own types.
3. Within option 2, what a name with no single reading does: use it as written (the old behaviour,
   which can name a different class), or drop the directive and report it.

## Decision

Option 2, as the issue's design note asked. A name that resolves to no class, a bare name that is a
type parameter of the method or of the declaration (RBS reads it as a variable, and a class of the same
name would otherwise be named), a member whose declaration Rigor cannot find, and a member whose
declarations read the name differently all drop the directive with `dynamic.rbs-extended.unresolved`:
false positives and wrong types outrank applying a guess (ADR-5, AGENTS.md). A reader with no RBS
environment or no RBS method definition (`rigor lens` claims, the member-consistency comparator, parser
unit callers) keeps the names as written, as before.

The plugin's interim guard, which refused to attach an engine-only `@extrbs` payload naming a class by
a relative name "because the annotation would resolve it from the top level", is removed: its premise
no longer holds. The guard that withholds a refinement's RBS erasure when synthesis cannot resolve its
class names stays, with its reason restated (an unresolvable class name fails the class's definition
build).

## To undo

Revert `RbsExtended::PayloadNames`, the loader's `payload_names_state`, and the `class_names:` keyword threaded through
`Builtins::ImportedRefinements.parse` and the `RbsExtended` readers, and restore the plugin's
`NameScope#relative_class?` guard in `SlotRules#apply_unknown`. A project that wrote `Outer::Inner`
to work around #3795 keeps working either way.
