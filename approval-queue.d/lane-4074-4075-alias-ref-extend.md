# rigor unused reads a declaration found only through `extend` beside the lookup's other answer, not in place of it

- **PR:** [#4078](https://github.com/rigortype/rigor/pull/4078)
- **Issue:** [#4075](https://github.com/rigortype/rigor/issues/4075)
- **Class:** open-choice
- **Precedent:** [#1767](https://github.com/rigortype/rigor/pull/1767)
- **Decided:** 2026-12-21

## Background

The reachability graph's ancestor walk counts a module the declaration body `extend`s. Ruby's constant lookup in a method or a class body never searches that module. A `class << self` body's lookup does, because the module is an ancestor of the singleton class. A declaration found only through `extend` therefore ended the lookup and left the top-level constant Ruby reads a false candidate. Issue #4075 left two options open and asked for the false-positive-first one.

## Options and trade-offs

- **Leave `extend` out of the constant-lookup ancestor step.** This matches Ruby in a method or a class body. The walk records no scope for `class << self`, though, so a constant read only from such a body (`class << self; def r = Foo; end` with `Mix::Foo`) would become a false candidate.
- **Read the extend-only declaration beside the rest of the lookup.** The lookup goes on to the top level and the peeled member, and the extend-only declaration is kept as a second reference, the answer only when nothing else is. This never removes an edge the walk drew before. The cost is precision: an extend-only declaration stays reachable from a method body where Ruby never reads it.

## Decision

The second option. It only adds edges, so it cannot make a used constant a candidate. On this repository's `rigor unused lib plugins`, it added 23 unique edge pairs, removed none, and moved no candidate or undecidable row. It follows #1767, whose `literal_targets` keeps the top-level reading beside every ancestor for the same reason: the walk counts `extend`, which `const_get` on the extender does not search.

## To undo

Drop `extras` from `ConstantLookup#resolve` and `#resolve_ref`, and stop reading `beside` holders in `AliasLookup#nearest_alias`. A later change that records `class << self` as a singleton scope could then apply the extend-only step to that scope alone. The specs under `a declaration reached only through extend (#4075)` in `spec/rigor/analysis/reachability_spec.rb` pin the current reading.
