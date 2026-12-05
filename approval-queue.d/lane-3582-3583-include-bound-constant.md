# Read a mixin argument as the modules a constant of the same body binds it to, only where the binding is a fact at the call

- **PR:** [#3698](https://github.com/rigortype/rigor/pull/3698)
- **Issue:** [#3583](https://github.com/rigortype/rigor/issues/3583)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-05

## Background

The same decision covers [#3582](https://github.com/rigortype/rigor/issues/3582) (the splat of a frozen array); the
`Issue` field names one issue because the format takes one. No earlier decision fits as a precedent: #3304, which
asked the same for a refine key that is a constant alias, was closed as not planned on a measured-zero payoff, and
this PR's survey finds no occurrence of either shape in redmine, mastodon, gitlab, spree, rails or dependabot-core
either.

`include HELPER` with `HELPER = Polite`, and `include(*MODS)` with `MODS = [Loud].freeze`, placed a mixin no name
spells, so every read past the include answered `Dynamic[top]`. Both issues asked to follow the constant when the
census binds it by a single literal write, and to keep the decline for a rebound, conditional or `const_set` one. A
new precise answer can become a new diagnostic, so the open choice was how strict "the binding is a fact" must be,
and where the check lives: the per-file mixin walk, which sees one file, or the cross-file constant census, which
sees every file but not statement order or conditions.

## Options and trade-offs

- Follow any constant the cross-file census sees written once with a constant reference. Covers a binding in another
  file or a reopened body, but the census does not see conditions (`X = A if c`), statement order, or whether the
  write runs before the include, which is #3688's failure family.
- Follow only a binding written in the include's own body, ahead of it, both as direct statements, checked in the
  per-file mixin walk (taken). The rewrite is then the source's own meaning: a bare `NAME` read at the include finds
  that body's constant first, and Ruby evaluates the argument at the call, so a write after it cannot change what
  was mixed in. It misses a binding in a parent class, another file or a reopened body: those keep today's decline.

## Decision

The second. The walk rewrites the argument only when: the write is a plain `NAME = …` that is an earlier statement
of the same body, and the include is a statement of that body; the rvalue is a constant reference (a plain
argument) or `[A, B].freeze` of constant references (a splat); the file writes no other constant of that last
segment in any form and passes that name, or a name no literal spells, to no `const_set` / `remove_const`; and no
statement between declares or writes the reference's first segment.

The review of #3698 found that the rewritten reference goes through the mixin-name resolver, which drops a leading
`::` (#2483) and does not search the include's own class (#3177). So the walk also declines a `::`-rooted
reference, and one whose first segment a declaration enclosing the include binds anywhere in its body in the file.
Each rewrite also lists those first segments on the owner's `:bound` side of `unpositioned_mixins`. After the
project fold, an owner whose segment any file declares as a class, a module or a written constant below the top
level (`…::Segment`) is marked unnamed, as before the rewrite. The second review round chose this cut over walking
the owner's ancestors: Ruby's lookup searches the ancestors of the include's class (a superclass's module, a module
an included module holds) before the top level, and the cheapest sound decline is any nested declaration of the
name. The rewrite is limited to a receiverless or `self.` call, whose lexical
scopes are its owner's. The one residual is another file rebinding the
constant between the two statements, which needs a `require`, `load` or `const_set` call in the class body between
them; the walk does not look for that. Only the instance side (`include` / `prepend`) is rewritten; `extend` keeps
its reading.

## To undo

Delete `lib/rigor/inference/scope_indexer/mixin_constant_arguments.rb` and the `bound_arguments` call in
`MixinTables.instance_mixin_recorded?`; the walk then reads both shapes as an unnamed mixin again. The fixture
`spec/integration/fixtures/include_bound_constant.rb` and its golden snapshot pin the answers and would flip back to
`Dynamic[top]`.
