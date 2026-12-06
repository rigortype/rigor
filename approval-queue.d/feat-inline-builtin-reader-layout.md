# Built-in reader layout, notice wording and smaller conversion calls

- **PR:** [#3804](https://github.com/rigortype/rigor/pull/3804)
- **Issue:** [#2542](https://github.com/rigortype/rigor/issues/2542)
- **Class:** open-choice
- **Precedent:** [ADR-141](../docs/adr/141-builtin-inline-rbs-reader-default.md)
- **Decided:** 2026-12-07

## Background

The lane brief delegated the file layout, the class split and the notice wording. Converting
`RBS::InlineParser` output raised a few smaller calls with no written rule.

## Options and trade-offs

- **Layout.** One file, or a reader with a converter and a scope index. Also, whether the invalid-byte
  comment repair is shared or copied.
- **`protected`.** RBS has no `protected`. Rendering it public matches the gem and RBS's own convention.
  Dropping the member would lose a declared type.
- **A single overload's `%a{…}`** (`#: %a{pure} () -> T`). Upstream keeps it on the overload, and Rigor
  reads member annotations. Hoisting it matches the gem path (#998).
- **`Data.define` / `Struct.new` constants.** Upstream types them `untyped` and guard 2 drops them.
  A notice tells the user the gem would synthesize them.
- **The `@extrbs` presence check without the gem.** `ExtrbsComments.present?` needs the gem's parser.
  Without the gem, any normative `# @extrbs` line counts.
- **`.rubocop.yml`.** Autocorrect rewrites `#:` to `# :`, which changes what the fixtures mean.
- **Blocks that rebind `self`** (review round 1). Upstream declares a `def` inside `instance_eval`,
  `class_methods` or `refine` on the enclosing class. Placing it (on the singleton, on `ClassMethods`, on a
  refinement) needs the engine's receiver resolution; dropping it with a notice declares nothing wrong. The
  call list follows the engine's `DeclarationWalk::Rules` and `AnonymousMetaClass::META_NEW_SELECTORS`, plus
  `refine` and `class_methods`.
- **`@rbs inherits`** (review round 1). Dropping the tag left `class Names < Array` without type
  arguments, which fails the class build. Standing the file down as guard 5 does costs the file's other
  annotations; keeping the code's superclass would declare a superclass the author overrode.
- **A block's visibility.** Ruby shares a body's visibility with a block that runs at once (`each`) but
  not with one that runs later (`included do`). Each block starts public and its sections end with it,
  the reading that never makes a public method private.

## Decision

- **Layout:** `readers/builtin_reader.rb`, plus `builtin_reader/converter.rb` and
  `builtin_reader/scope_index.rb`. The repair moves to `readers/stray_comment_bytes.rb`, shared by both
  readers as WD2 anticipates.
- **Conversion calls:** `protected` renders public, a single overload's annotation is hoisted, the
  `Data.define` notice is added, and any `# @extrbs` line counts when the gem is absent.
- **`.rubocop.yml`:** the differential fixtures are excluded, like the existing fixture trees.
- **Rebinding blocks:** their `def`, `attr_*` and mixins are dropped with a notice; a nested `class` or
  constant there keeps its lexical owner. **`@rbs inherits`:** stands the file down. **Blocks:** start
  public.
- **Wording:** each notice names the line and the construct, and says to set `reader: rbs-inline`.

## To undo

Each call is local to `readers/builtin_reader*` and has its own spec example. Revert that line and its example.
