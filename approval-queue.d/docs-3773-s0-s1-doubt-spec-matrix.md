# The optimistic-read doubt matrix keeps in-spec "flip these when" pins and five computed states, and pins the leaks no listed issue covers to #3773

- **PR:** [#3780](https://github.com/rigortype/rigor/pull/3780)
- **Issue:** [#3773](https://github.com/rigortype/rigor/issues/3773)
- **Class:** open-choice
- **Precedent:** [#3586](https://github.com/rigortype/rigor/pull/3586)
- **Decided:** 2026-12-06

## Background

Slice S1 of #3773 asks for a carrier × form × consumer matrix at today's answers, each leaking cell pinned to its
issue, with the form list held to Prism's node classes. The issue does not say how a cell is decided or where the
pins live. Two things forced a choice. A silent cell is ambiguous: the mark may have held, or the consumer may be
unable to conclude through the form at all. And the matrix ended up running each program under CRuby as well as
under the engine, which is the shape H-F0 (#3554, PR #3586) gives a convention for: rows in
`spec/fixtures/oracle_rows/<harness>.yml` in three states, `sound`, `stale(#N)` and `withheld(rule)`.

## Options and trade-offs

- **How a cell is decided.** (a) Hand-written expectations per cell: 2,289 judgments nobody can re-derive. (b)
  Compute each cell from three runs: the engine on the carrier, the engine on a declared control of the same type,
  and CRuby on a real miss. Taken. It costs six engine runs and three Ruby runs (about 10 s), and it gives five
  states: held, leak, proof (concludes, and the miss agrees or raises), over-declined, and blind (the control
  concludes nothing either).
- **Where the pins live.** (a) An H-F0 oracle-row file. Its three states have no place for blind, and it would hold
  one row per cell or lose the per-consumer letters; the leaks would be pinned through `registry.yml` instead of
  through `tool/pin_examples.rb`, which is what runs a pin for every engine change. (b) In the spec, one row per
  form as three six-letter words, grouped under "flip these when #N is fixed" comments. Taken: it is the style the
  lane brief asked for, and each of S2 to S8 flips whole groups. The cost is a second CRuby-oracle harness outside
  `tool/oracle_rows.rb`'s published count.
- **Leaks no listed issue covers.** The matrix found leaks through a global, a constant, a loop's `break` value, a
  `class << self` body, a `Range` end and a `Struct` member, plus the calls `nil` answers and the value predicates
  the issue names. (a) File an issue per group. (b) Pin them to #3773, whose default arm (S2) covers all but the
  global and constant stores. Taken, and the PR reports the two stores as having no slice.
- **The `case`/`when` column.** Its leak appears on every row that otherwise holds, the bare carrier included. It is
  pinned to #1177 as a column rule in the spec's table check, not row by row.

## Decision

The options marked "Taken". H-F0's precedent fits in what it shares (a program run under CRuby and the engine, a
computed state compared with a pin, every wrong answer tied to an open issue) and is departed from in the file
format and the state names; the mapping is leak to `stale(#N)`, over-declined to `withheld`, held and proof to
`sound`.

## To undo

Move the rows into `spec/fixtures/oracle_rows/optimistic_doubt_matrix.yml`, register the seven issues in
`registry.yml`, and drop the "flip these when" groups; `bin/verify-changed`'s `doubt_matrix_spec` entry would then
need the engine-change trigger the pins give it today. Later #3773 slices flip these pins, so undo before S2 lands
or carry the flips over.
