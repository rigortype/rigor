# The same-definer discharge requires an inert closure, trusts only core and stdlib RBS, and skips singleton-side definers

- **PR:** [#3769](https://github.com/rigortype/rigor/pull/3769)
- **Issue:** [#3762](https://github.com/rigortype/rigor/issues/3762)
- **Class:** open-choice
- **Precedent:** [#3732](https://github.com/rigortype/rigor/pull/3732)
- **Decided:** 2026-12-06

## Background

#3762 lets a read on a chain with the `:class_mixed` mark stand when its first definer `D` is the only entry, over
every listed module's closure, that records the name. The issue fixed the rule. The first review round found that the
tables miss many ways a closure's names can change: computed visibility calls, definers in method bodies, and code that
holds a closure module as a value (`l = L`, `[L].each`, `const_get(:L)`). The coordinator ruled the fix: discharge
only over an inert closure, decided by a closed syntactic test, with the value-use check filed as a class mark. Some
details were left to the lane:

- how external entries count;
- whether a definer on a singleton side may be discharged;
- whether the class-side typing read (`ClassMixed.open?`, which takes no definer) gets the discharge too.

## Options and trade-offs

- **External entries.** An RBS module in a closure (`include ::ERB::Util`) cannot be read for inertness. Reading it
  as inert when RBS lacks the name recovers more, but RBS says nothing about hooks.
- **Value-use mark placement.** Resolving each constant through its lexical nesting would mark fewer modules. Marking
  the name as written, and asking every trailing part of a module's name, needs no resolution. It is wider: a use of
  any `L` refuses every module named `L`.
- **Singleton side.** A module's own `def self.greet`, read on its singleton chain, is a first definer whose owner name
  is the listed module. Prepending the module to its own singleton class puts the instance `greet` ahead.
- **Class-side typing read.** Threading a definer into `ProjectSingleton` would need a second definer source, which the
  issue ruled out.

## Decision

The value-use mark goes on the name as written. The discharge applies only to an instance-side first candidate.
`ClassMixed.open?` is unchanged. Each choice declines rather than guesses (ADR-5, the false-positive rule).

Round 1's strict rule kept none of the +29 typed calls the first cut recovered on tdiary-core. Every recovered pair's
closure holds a module with a bare `private` / `public` toggle (`CommentManager`, `RefererManager`), an
`attr_reader` (`BaseSection`) or `include ::ERB::Util` (`BaseDiary`). The coordinator ruled in round 2 that a strict rule
with no measured gain is engine complexity, and admitted three shapes, each because it cannot change what `(C, n)`
dispatches to:

- **An argument-less `private` / `public` / `protected` / `module_function`.** It moves only the visibility of the
  literal `def`s after it, which the indexer attributes, and adds or removes no name. A toggle with arguments,
  `private_class_method`, and any computed argument stay not inert.
- **An `attr_reader` / `attr_writer` / `attr_accessor` of literal Symbol or String names.** The indexer records the
  names it generates (`foo`, `foo=`), so they count as answerers like a `def`. Any other argument stays not inert; the
  indexer also marks such a call `<open-instance-names>`.
- **A core or stdlib RBS module** (`RbsLoader#core_or_stdlib_class?`) that no part of the program uses as a value. It
  is an answerer when its RBS declares the name and adds nothing otherwise. A gem signature from a collection, or a
  project `sig/` one, is refused: it may be incomplete, and false positives outrank precision.

Measured with the three admitted: tdiary-core recovers all 29 (494 → 523 typed calls over 7 pairs), with no diagnostic added on Rigor's own `lib` or on tdiary-core.

**Round 3.** The round-2 review found three ways a module escapes the test, and each now refuses:

- the module's own `self` in a constant's value or in a singleton method (`def self.…`, or any `def` after an
  argument-less `module_function`);
- a rebind (any constant write, `const_set`, `remove_const`, the `send` spellings included) or a qualified spelling
  (`Object::L`; every trailing part of a written path is filed);
- a mixin hook defined on `Module`'s instance side, or a module mixed into `Module`, which refuses the discharge
  project-wide.

The cuts cost none of the 29 on tdiary-core.

**Closing cuts.** The round-3 review found two more spellings, and both now refuse. In a singleton method, a
receiverless call counts as `self` (`attr(:greet)`, `itself`, `tap { … }`, `method(:private)`), while
`def self.helper(x) = x + 1` still passes. And the discharge refuses project-wide when the project redefines a mixin
method (`include`, `prepend`, `extend`, `append_features`, `prepend_features`, `extend_object`) anywhere but a plain
class's instance side, or names one in a literal `define_method`, `define_singleton_method` or `alias_method`.

The inert-module test is enumerative. It lists the shapes that can change a module's names, and each of the three
review rounds found shapes the list missed; it did not converge. It lands as the coordinator's decision, on the
strength of its pins, with no further review round. The structural replacement is [ADR-137](../docs/adr/137-surface-writes.md)
([#3774](https://github.com/rigortype/rigor/issues/3774), surface writes): the discharge should migrate to reading the
writes that set a module's surface, instead of proving the module free of them.

Left as known limits, by the coordinator's decision:

- reflective handles that reach a module without naming it: `ObjectSpace`, `ancestors`, `constants` and
  `Module.nesting`. That last one is also the only way a nested class or module body reaches its enclosing module, so
  nested bodies stay admitted without a test;
- a `const_get` with a computed name;
- trust in core and stdlib RBS against a run-time patch the signature does not show.

## To undo

Drop `ClassMixed.same_definer?`, `.answerers`, `.inert?` and their helpers (`resolution_chain/class_mixed/same_definer.rb`), `ScopeIndexer::InertModules`, the
`<not-inert>` mark and the `<value-used>` bucket, `settle`'s `definer:` keyword, and `DefinerResolution`'s argument for it.
