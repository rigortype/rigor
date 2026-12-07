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

Option 2, as the issue's design note asked. The lookup mirrors RBS: the declaration file's `use`
clauses, then the lexical nesting of the declaration holding the member (an `alias` member included),
innermost first. A candidate holds when RBS declares it or, where a scope is in reach, when the project's
Ruby source declares it (review round 1 found that requiring an RBS declaration dropped payloads naming
source-only classes, a regression). The nearest candidate that holds wins. Each candidate asked of the
source files its `class:` name edge, held or absent, so `--incremental` re-checks the reader when a
candidate class appears or vanishes (review round 2). Only the RBS side is memoised on the loader; the
source side is asked per call, so no per-file class table is retained.

A name no candidate holds, and a bare name that is a type parameter of the method or of the declaration
(RBS reads it as a variable, and a class of the same name would otherwise be named), drop the directive
with `dynamic.rbs-extended.unresolved`: false positives and wrong types outrank applying a guess (ADR-5,
AGENTS.md). Two readings of a member that disagree also take neither. With real RBS that cannot happen,
since a member belongs to one declaration, so it is a defensive guard.

Where no scope is in reach, a name no signature declares keeps its spelling, as before. That covers
overload selection reading a `param:` override, `rigor lens` claims and the member-consistency comparator.
Threading a scope through overload selection was judged wider than this fix.

The plugin's interim guard, which refused to attach an engine-only `@extrbs` payload naming a class by
a relative name "because the annotation would resolve it from the top level", is removed: its premise
no longer holds. The guard that withholds a refinement's RBS erasure when synthesis cannot resolve its
class names stays, with its reason restated (an unresolvable class name fails the class's definition
build).

## To undo

Revert `RbsExtended::PayloadNames`, the loader's `payload_names_state`, the `class_names:` keyword threaded through
`Builtins::ImportedRefinements.parse`, and the `scope:` keyword on the `RbsExtended` readers and their callers, and restore the plugin's
`NameScope#relative_class?` guard in `SlotRules#apply_unknown`. A project that wrote `Outer::Inner`
to work around #3795 keeps working either way.
