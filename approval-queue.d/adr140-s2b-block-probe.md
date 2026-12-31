# A block on a call with an argument member no overload takes loses its parameter, and the corpus sites are accepted for it

- **PR:** [#3994](https://github.com/rigortype/rigor/pull/3994)
- **Issue:** [#2823](https://github.com/rigortype/rigor/issues/2823)
- **Class:** open-choice
- **Precedent:** [ADR-140](../docs/adr/140-overload-selection-by-reach.md)
- **Decided:** 2026-12-13

## Background

The block-parameter probe now reads a call's overloads through ADR-140's walk, so an `untyped` argument no longer binds the first overload's block parameter. ADR-140 limits each change of this kind: in any corpus, at most 0.2% of the calls on overloaded core methods with precise arguments may lose a precise return type.

When this was decided, one corpus passed that limit: in tdiary-core, `File::open(conf_path, 'w') do |o| … end` with
`conf_path` a `String | nil` was 1 call of 342 (0.29%). No overload takes the `nil`, and the ADR's amendment says no
block parameter binds there, so the call's own return type went with the parameter. Measured again on 2026-12-31
against `master` at `853623248`, that call no longer differs between the two engines, and no cell of any corpus measured
loses a precise return type on an overloaded method.

## Options and trade-offs

- **Accept the sites, each with its reason.** It costs the type of `o` in those blocks. A wrong call on `o` there is not reported. It adds no finding to a correct program.
- **Leave out a member every overload refuses.** Ruby raises before it yields for that `nil`, so the parameter would be right on every run that reaches the block. It reverses the rule of [#3531](https://github.com/rigortype/rigor/issues/3531), which binds nothing where no overload is proven to take the call, for every such call and not only for `nil`.
- **Raise the limit, or leave the cell out of the count.** Either would hide the next loss in the same cell.

A second pin moved for a related reason. `box.same(other)`, with `box` a `Box[Integer]`, `other` a `Box[String]` and overloads `(self)` and `(untyped)`, bound the second overload's parameter and now binds none. Type arguments never exclude an overload in ADR-140, because a class may pass one `Box` off as another, so both overloads are reached and they disagree.

## Decision

The block parameters lost are accepted and the limit stays at 0.2%. Measured on 2026-12-31:

- Three have a `nil` member that no overload takes: `Dir.chdir` with a `T.nilable(String)` in dependabot-core
  (`bun/lib/dependabot/bun/file_fetcher.rb:56`, `npm_and_yarn/lib/dependabot/npm_and_yarn/file_fetcher.rb:59`), and
  `Class.new(base)` in rubocop-ast (`lib/rubocop/ast/processed_source.rb:91`). None of the three blocks names the
  parameter.
- Nine are `scan` with an untyped pattern, six in dependabot-core and three in Rigor's own `lib/rigor/inference`. Two
  `to_sym` calls inside those blocks lose their receiver with them.

`box.same(other)` is accepted too. No corpus lost a binding for that reason.

The same rules lose ordinary reports, which are accepted with them. A block parameter no longer types, so a wrong call
on it is not reported, after `zip` or `product` with an untyped argument, after `max(nil)`, `min(nil)` or
`StringIO.open(nil)` (Ruby takes the `nil`; the signatures do not declare it), after `scan` or `File.open` where an
`untyped` or `nil`-able argument splits the overloads, and wherever an overload names a standard
library, gem or project class (`Logger`, `StringIO`, `Pathname`), which the class row calls apart from no other: only
two classes Ruby has before it loads a file are (amendment 2026-12-31 of ADR-140). Likewise only a core interface can
refuse an argument for a method it lacks, and only a core class.

The precedent fits closely: the ADR's amendment already states both rules. What is new is accepting their measured cost where one corpus passes the limit.

## To undo

Make the walk leave out a member that every overload refuses (`complete` in `lib/rigor/inference/method_dispatcher/overload_reach/reached.rb`), and change the first row of ADR-140's 2026-12-13 amendment. The `box.same` pin is the row `selector_self_other` of `spec/rigor/inference/method_dispatcher/dispatch_parity_spec.rb`; undoing it means letting type arguments exclude an overload.
