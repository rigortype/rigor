# A construction reader whose blockless form holds its receiver reads as one only with a literal block or a Symbol block argument

- **PR:** [#3744](https://github.com/rigortype/rigor/pull/3744)
- **Issue:** [#3719](https://github.com/rigortype/rigor/issues/3719)
- **Class:** open-choice
- **Precedent:** [ADR-135](../docs/adr/135-mutable-value-floor.md)
- **Decided:** 2026-12-05

## Background

`ConstructionEscape::READERS` lists the calls on a local that answer another value, keep no reference to the receiver
and change nothing in it, so the local keeps its `:synthesised` construction fact across them. 135-S1 recorded seven
names whose blockless form answers an Enumerator that holds the receiver (`index`, `find_index`, `map`, `select`,
`filter`, `reject`, `sort_by`), against its own contract. CRuby: each blockless form holds the receiver; each block
form answers an Integer or a new Array.

## Options and trade-offs

- Drop the seven names: every `xs.map { }` would then escape the local, a wide precision loss on the commonest
  reader.
- Keep them only in their block form. The form must be sure: a literal block, or a Symbol block argument. Any other
  block argument may be `nil` at run time (`xs.map(&blk)`), which is the blockless form.

## Decision

The second, as `ConstructionEscape::BLOCK_READERS`, a curated projection whose names the table holds to
`result: holds_self, block: immediate`. No store can reach the receiver through such an Enumerator in CRuby, so
the change only withholds the fact: `xs.map.with_index { }` and `xs.map(&blk)` now drop it.

## To undo

Move the seven names back into `construction_readers`' `names:` with their `violations:`, delete
`construction_block_readers` and `BLOCK_READERS`, and drop both corrections from
`spec/fixtures/object_effects/corrections.yml`.
