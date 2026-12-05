# A mixin on a receiver no table names opens its module's names on every chain instead of placing the module

- **PR:** [#3732](https://github.com/rigortype/rigor/pull/3732)
- **Issue:** [#3581](https://github.com/rigortype/rigor/issues/3581)
- **Class:** open-choice
- **Precedent:** [ADR-5](../docs/adr/5-robustness-principle.md)
- **Decided:** 2026-12-05

## Background

`k = Page; k.prepend(Loud)` left no mark, so `Page#greet` was answered where Ruby answers `Loud#greet`, and
`flow.always-truthy-condition` fired on a correct program. The issue allowed either marking the classes the local
may hold as open or placing the module when the local provably holds one class, and left the shapes to cover
(locals only, or also block parameters, method parameters, calls) and the arguments to read open.

## Options and trade-offs

- **Place the module on the class the local holds.** Precise where it applies, but the indexer has no flow
  typing: proving `k` holds exactly `Page` needs a single-write analysis per local scope, and it covers none of
  the block-parameter, method-parameter or `send` shapes.
- **Open the names of the mixed-in module on every chain** (taken). Every chain carries one `:class_mixed` mark
  listing the module; a read of a name the module's closure may answer declines, any other name stands. It covers
  every receiver shape at once, outside and inside method bodies.
- **Open every name on every chain** (`"?"`, for any argument that is not a constant). Sound for
  `k.prepend(mod)`, but Redmine's `target_root.prepend(MenuItem.new(...))` and every `String#prepend` /
  `Array#prepend` on a local would silence the whole project.

## Decision

Open per name, for constant arguments (and `self`) that the project declares as modules, on any receiver that is
no constant and no lexical `self`, in or outside a method body; a call on an `included` / `extended` /
`prepended` / `inherited` hook's parameter is left to the hook reading that already places it. A non-constant
argument marks nothing. ADR-5 and the false-positive rule favour declining over guessing; the per-name relevance
discharge (ADR-119 WD2) keeps the cost to the module's own names. Redmine, Mastodon and Rigor's `lib` change no
row.

## To undo

Drop `ResolutionChain::ClassMixed`, the `ENVELOPE_CLASS_MIXED_MARK` writes in `ObjectExtensionMarks` and the
`mark:<class-mixed>` key; the ten definition-witness fixtures whose `known` turned false return to true. A placing
reading can later replace the mark for the shapes it proves.
