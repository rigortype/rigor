# A mixin into a class no table names declines, on every chain, only the names the mixed-in module defines

- **PR:** [#3732](https://github.com/rigortype/rigor/pull/3732)
- **Issue:** [#3581](https://github.com/rigortype/rigor/issues/3581)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-05

## Background

`k = Page; k.prepend(Loud)` left no mark, so `Page#greet` was answered where Ruby answers `Loud#greet`, and
`flow.always-truthy-condition` fired on a correct program. The issue allowed two fixes: mark the classes the local
may hold as open, or place the module when the local provably holds one class. It also left open which receivers
and arguments count. The first cut opened every name on every chain whenever the module's closure held a hook, a
`method_missing`, a dynamic surface or an unknown ancestor. That dropped yard's typed user-method calls from 25,803
to 298. The coordinator ruled the round-1 fix (a)/(b) below. Rounds 2 and 3 read which names a listed module's hooks,
computed definers and string evals put on the class, first by enumeration and then as an allowlist; each round's
review found new spellings the reading missed (`n << "t"`, destructuring or optional-parameter inner blocks), and the
round-3 walk crashed on `define_method(_1)` in a project with no mixin at all. Per contribution-flow step 5 the
escalated reviewer's conservative cut replaced the per-name reading.

Round 4 removed `ScopeIndexer::MixinInstalls` beyond the reviewer's cut, and the `singleton_def_for` test, after a
mutation sweep found them redundant. The delta check found that wrong. A hook defined on the module's singleton
from outside its body (`def Tpl.included`, `def Tpl.prepended`, `Tpl.singleton_class.class_eval { def included … }`,
`Tpl.singleton_class.define_method(:included)`) then reported on correct code. The existing rows missed it because
each had a `def self.included` beside it. The reviewer's fix reads the bucket's `[:singleton, hook]` and
object-singleton entries, and four cold rows and three `--incremental` rows now pin those shapes alone.

The second delta check found that a constant-receiver entry counted as a declaring key, so `Other.include(Comparable)`
made `Comparable` a project module that defines nothing (`call.wrong-arity` on `Page.new(1).clamp(a, b)`). The entry
kind no longer declares.

## Options and trade-offs

- **Place the module on the class the local holds.** Precise where it applies, but the indexer has no flow typing,
  and it covers none of the block-parameter, method-parameter or `send` shapes.
- **Open, on every chain, the names the module's closure defines** (taken). Every chain carries one `:class_mixed`
  mark listing the module. A read declines when the module, or an entry of its instance chain, defines the name (a
  project record, or RBS). A module of the closure that may put names on the class beyond its own methods defines
  every name: any mixin hook (however it is defined, `extend Installer` included), a definer under a name no literal
  spells or a string `class_eval`, a module macro or a body call, or a rewritten or open surface. So does an ancestor
  RBS does not know, unless the project declares it as a module, which is then read the same way. Every other name
  stands. `method_missing` adds no name.
- **Read which names a hook or a string eval installs** (rounds 2 and 3). More precise, but it did not converge:
  each allowlist fix opened a new spelling it misread as installing nothing.
- **Open every name on every chain** for any doubt. This is sound for `k.prepend(mod)`, but it silenced whole
  projects (yard, pycall).

## Decision

The mark is written for an `include` or `prepend` (or its `send` spelling), in a method body or outside one:

- on a receiver that is neither a constant nor lexical `self`;
- on the singleton class of a local whose every write is `C.new(...)` (`x = Object.new;
  x.singleton_class.prepend(Comparable)`), for `C`'s instance chain only: it reaches one `C` object (#1740's arity
  fixture keeps reporting on `Baz` and `Repo`). When `C` carries the constant-alias mark (`K = Page; x = K.new`), the
  spelling names no chain, so the module is listed on every chain.
- on a constant receiver whose write may bind another class: a constant reference, a `const_get`-family call or a
  branch holding one (`K = Page; K.prepend(Loud)`). No resolution places the module on the aliased class.

The listed modules are those the project declares with `module`, or that RBS declares as modules. The mark is not
written for:

- a non-constant argument;
- a parameter of an `included`/`extended`/`prepended`/`inherited` hook written in its singleton context;
- a local whose every write in its local scope is `Module.new`, `Class.new`, `const_set(_, Module.new)` or a
  collection literal.

A library module RBS does not know is not listed; it is a residual commented on #3733. ADR-5 and the false-positive
rule favour declining over guessing. The per-name discharge keeps the cost to the names the module defines when no
module of its closure can install names on the class, and to every name of the classes such a module reaches
otherwise.

The cost evidence is `tool/typing_census.rb` on the corpora that have the shape; the table is in the PR body. Rigor's
`lib`, Redmine and Mastodon have no such mixin, so they change no row:

- yard keeps every typed call (0 lost);
- pycall loses 102 typed calls over 20 pairs, every typed user-method call: `extend_object`'s
  `cls.include PyObjectWrapper` lists `PyObjectWrapper`, whose closure holds mixin hooks and string `class_eval`s;
- `extended_hook_instance_taint_spec`'s `def self.setup(base) = base.include(Y)` row now declines `K.new.greet("bob")`:
  a mixin on a method parameter outside a hook is the `def wire(k)` shape, and Ruby answers `Y#greet` once
  `ClassMethods.setup(K)` runs;
- tdiary-core loses 52 typed calls over 13 pairs, those its `klass.send(:include, BaseDiary)` loop over every style
  class reaches.

## To undo

Drop `ResolutionChain::ClassMixed`, `ScopeIndexer::ClassMixinMarks`, the class-mixed, constant-receiver and
constant-alias marks, `DiscoveryIndex::MIXIN_HOOK_NAMES`, and the `mark:<class-mixed>` key. The ten
definition-witness fixtures whose `known` turned false return to true. A placing reading can later replace the mark
for the shapes it proves.
