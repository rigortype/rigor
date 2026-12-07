# On the built-in inline-RBS reader, an endless `def`'s unread trailing `#:` counts as the neighbour an `@extrbs` return line stands beside

- **PR:** [#3805](https://github.com/rigortype/rigor/pull/3805)
- **Issue:** [#2542](https://github.com/rigortype/rigor/issues/2542)
- **Class:** open-choice
- **Precedent:** [#3792](https://github.com/rigortype/rigor/pull/3792)
- **Decided:** 2026-12-07

## Background

ADR-141 WD6 asks the built-in reader to read `@extrbs` with the gem reader's rulings (#3792). One of them is the
same-slot ruling: beside an `@rbs` / `#:` line that states the slot, a plain `@extrbs` type is not read (the
neighbour binds) and a refinement is attached without declaring its erasure. The gem reads a trailing `#: T` on an
endless `def` (`def name = :a #: Symbol`) as that neighbour. The built-in parser does not read that trailing line at
all (ADR-141 WD3 guard 4: the member is declared without it, with a notice). So on the built-in reader the slot is
stated by a line the author wrote and the reader cannot see, and the ruling had to say which of the two wins.

## Options and trade-offs

- **Treat the unread trailing `#:` as the neighbour.** A plain `@extrbs` return is reported and not read; a
  refinement is attached and no return is declared, so the return stays defaulted (`inferred-return`). Nothing the
  author did not write is declared, and the line the author did write is dropped with guard 4's notice. Costs
  precision: `# @extrbs return: non-empty-string` beside `def name = "x" #: String` keeps the annotation but leaves the
  return to inference, where the gem declares `String`.
- **Ignore the trailing line, since the reader cannot read it.** The `@extrbs` line would declare the return. When the
  two disagree (`# @extrbs return: String` beside `#: Integer`), the built-in reader would declare `String` where the gem
  declares `Integer` — a different fact, which ADR-141 WD3 rules out.

## Decision

The first. ADR-141's rule is that what a reader cannot read correctly is dropped with a notice, never declared
differently; the first option drops, the second can declare a fact the gem reader contradicts. It follows #3792's
same-slot ruling, with the trailing line in the position the gem reader reads it in.

## To undo

Pass `neighbour_return: false` from `Converter#def_member` to `ExtrbsLines#apply`
(`plugins/rigor-rbs-inline/lib/rigor/plugin/rbs_inline/readers/builtin_reader/converter.rb`), and change the
built-in-reader example "attaches a refinement beside an endless `def`'s trailing `#:`" in
`spec/integration/plugins/rbs_inline_extrbs_plugin_spec.rb` and the manual's `reader` bullet. If the built-in parser
starts reading the trailing line, guard 4 goes and this ruling goes with it.
