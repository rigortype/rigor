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
to 298. The coordinator ruled the round-1 fix (a)/(b) below. The round-3 review found the round-2 reader enumerated
what it understood and ignored what it skipped, so a skipped spot beside a read one stood as a name the module did not
answer; the walk became an allowlist.

## Options and trade-offs

- **Place the module on the class the local holds.** Precise where it applies, but the indexer has no flow typing,
  and it covers none of the block-parameter, method-parameter or `send` shapes.
- **Open, on every chain, the names the module's closure defines** (taken). Every chain carries one `:class_mixed`
  mark listing the module. A read declines when the module, or an entry of its instance chain, defines the name (a
  project record, or RBS) or puts it on the class it is mixed into:
  - a name a mixin hook defines on its parameter;
  - a module the hook mixes into its parameter;
  - a name a computed definer spells through a literal array iterator, or a string `class_eval` defines once the
    iterated value is put in each hole and the source is parsed.

  The walk is an allowlist: a spot in a hook, an eval or a computed definer it does not read completely makes that
  module define every name, and so do a module macro that runs a computed `define_method`, a hook the walk does not
  read (a rest parameter, `def Loud.included`, `Tpl.singleton_class.class_eval { def included … }`,
  `define_singleton_method(:included)`), an `extend` of a project module whose instance method is a hook, and a
  `<dynamic>` or open-names mark no read spot explains. Every other name stands. `method_missing` adds no name, and
  neither does an ancestor RBS does not know.
- **Open every name on every chain** for any doubt. This is sound for `k.prepend(mod)`, but it silenced whole
  projects (yard, pycall).

## Decision

The mark is written for an `include` or `prepend` (or its `send` spelling), in a method body or outside one:

- on a receiver that is neither a constant nor lexical `self`;
- on a constant receiver whose write may bind another class: a constant reference, a `const_get`-family call or a
  branch holding one (`K = Page; K.prepend(Loud)`). No resolution places the module on the aliased class.

The listed modules are those the project declares with `module`, or that RBS declares as modules. The mark is not
written for:

- a non-constant argument;
- a parameter of an `included`/`extended`/`prepended`/`inherited` hook written in its singleton context;
- a local whose every write in its local scope is `Module.new`, `Class.new`, `const_set(_, Module.new)` or a
  collection literal.

A library module RBS does not know is not listed; it is a residual commented on #3733. ADR-5 and the false-positive
rule favour declining over guessing, and the per-name discharge keeps the cost to the names the module defines or
installs.

The cost evidence is `tool/typing_census.rb` on the corpora that have the shape; the table is in the PR body. Rigor's
`lib`, Redmine and Mastodon have no such mixin, so they change no row:

- yard keeps every typed call;
- pycall loses `Dict#[]`, through `extend_object`'s `cls.include PyObjectWrapper`;
- tdiary-core loses the 13 pairs its `klass.send(:include, BaseDiary)` loop over every style class reaches.

## To undo

Drop `ResolutionChain::ClassMixed`, `ScopeIndexer::ClassMixinMarks`, `ScopeIndexer::MixinInstalls`, the class-mixed,
constant-receiver and constant-alias marks, the install entry kinds, and the `mark:<class-mixed>` key. The ten definition-witness fixtures whose `known`
turned false return to true. A placing reading can later replace the mark for the shapes it proves.
