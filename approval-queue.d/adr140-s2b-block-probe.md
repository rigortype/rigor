# A block on a call with an argument member no overload takes loses its parameter, and eight corpus sites are accepted for it

- **PR:** [#3994](https://github.com/rigortype/rigor/pull/3994)
- **Issue:** [#2823](https://github.com/rigortype/rigor/issues/2823)
- **Class:** open-choice
- **Precedent:** [ADR-140](../docs/adr/140-overload-selection-by-reach.md)
- **Decided:** 2026-12-13

## Background

The block-parameter probe now reads a call's overloads through ADR-140's walk, so an `untyped` argument no longer binds the first overload's block parameter. ADR-140 limits each change of this kind: in any corpus, at most 0.2% of the calls on overloaded core methods with precise arguments may lose a precise return type.

One corpus passes that limit. In tdiary-core it is 1 call of 342 (0.29%). Over all the corpora measured it is 1 of 36,760 (the figure measured before the 2026-12 rebases).

The call is `File::open(conf_path, 'w') do |o| … end` with `conf_path` a `String | nil`. No overload takes the `nil`, and the ADR's amendment says no block parameter binds there. The old engine bound `File` because it reads the `path` type as one that accepts anything, `nil` included. The block returns `o.print(conf) if conf`, so the call's own return type goes with the parameter.

## Options and trade-offs

- **Accept the sites, each with its reason.** It costs the type of `o` in those blocks. A wrong call on `o` there is not reported. It adds no finding to a correct program.
- **Leave out a member every overload refuses.** Ruby raises before it yields for that `nil`, so the parameter would be right on every run that reaches the block. It reverses the rule of [#3531](https://github.com/rigortype/rigor/issues/3531), which binds nothing where no overload is proven to take the call, for every such call and not only for `nil`.
- **Raise the limit, or leave the cell out of the count.** Either would hide the next loss in the same cell.

A second pin moved for a related reason. `box.same(other)`, with `box` a `Box[Integer]`, `other` a `Box[String]` and overloads `(self)` and `(untyped)`, bound the second overload's parameter and now binds none. Type arguments never exclude an overload in ADR-140, because a class may pass one `Box` off as another, so both overloads are reached and they disagree.

## Decision

The sites are accepted and the limit stays at 0.2%. Seven of the accepted sites have a `nil` member that no overload takes:

- tdiary-core, `lib/tdiary/plugin/90migrate.rb:63`: the block parameter of `File::open`, and the return type of the same call.
- tdiary-core, `lib/tdiary/plugin/90migrate.rb:64` and `:65`: `o.puts` and `o.print`, whose receiver is that parameter.
- dependabot-core, `bun/lib/dependabot/bun/file_fetcher.rb:56` and `npm_and_yarn/lib/dependabot/npm_and_yarn/file_fetcher.rb:59`: `Dir.chdir` with a `T.nilable(String)`. Neither block names the parameter.
- rubocop-ast, `lib/rubocop/ast/processed_source.rb:91`: `Class.new(base)`, where one caller passes a union of parser classes and `nil`. The block takes no parameter.

The eighth is a SHIFT in Rigor's own `lib/rigor/inference/expression_typer.rb` (`names.reduce(block_scope) { |acc, name| }`, `names` untyped). Since a method's own type variable no longer takes the receiver class's variable of the same name, the probe answers `Dynamic[top]` for both parameters of `reduce`'s `[A]` overload, where it answered nothing. The binder reads either answer as `Dynamic[top]`, so both block parameters type as before.

`box.same(other)` is accepted too. No corpus lost a binding for that reason.

The same rules lose ordinary reports, which are accepted with them. A block parameter no longer types, so a wrong call
on it is not reported, after `zip` or `product` with an untyped argument, after `max(nil)`, `min(nil)` or
`StringIO.open(nil)` (Ruby takes the `nil`; the signatures do not declare it), after `scan` or `File.open` where an
`untyped` or `nil`-able argument splits the overloads, and wherever an overload names a standard
library, gem or project class (`Logger`, `StringIO`, `Pathname`), which the class row calls apart from no other: only
two classes Ruby has before it loads a file are (amendment 2026-12-31 of ADR-140).

The precedent fits closely: the ADR's amendment already states both rules. What is new is accepting their measured cost where one corpus passes the limit.

## To undo

Make the walk leave out a member that every overload refuses (`complete` in `lib/rigor/inference/method_dispatcher/overload_reach/reached.rb`), and change the first row of ADR-140's 2026-12-13 amendment. The `box.same` pin is the row `selector_self_other` of `spec/rigor/inference/method_dispatcher/dispatch_parity_spec.rb`; undoing it means letting type arguments exclude an overload.
