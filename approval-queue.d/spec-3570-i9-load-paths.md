# The I9 load-path spec compares the slot names each load path declares, and the order only between a base and a head engine

- **PR:** [#3590](https://github.com/rigortype/rigor/pull/3590)
- **Issue:** [#3570](https://github.com/rigortype/rigor/issues/3570)
- **Class:** open-choice
- **Precedent:** [#3360](https://github.com/rigortype/rigor/pull/3360)
- **Decided:** 2026-12-02

## Background

ADR-116's WD14 amendment states I9 as "`TypingState.slots` has the same names in the same order under every load
path", gated by "a spec comparing the five load paths with one another, so CI checks the merge-queue head". On
`master` (`806972290`) the premise does not hold: `require "rigor"`, a `rigor check` run and `require
"rigor/language_server"` each declare the same 92 slot names, but in three different orders (a check run declares the
resolution-chain slots before the tier's lookup slots, `require "rigor"` after them). A spec asserting one order
across the paths would fail on `master` before any WD14 code moves.

## Options and trade-offs

- Assert one order across the paths: red on `master`; making it green means reordering `require`s engine-wide, which
  is not G0's scope and touches files WD14 does not.
- Pin each path's literal list in a file: CI-checkable, but every new slot anywhere in the engine edits it, and the
  design record's red team (C3) already narrowed I9 away from a literal list.
- Split the invariant: a CI spec that the three whole-engine paths declare the same names, each once, and the two
  partial paths a subset; and the order compared per path between a base and a head engine, the way WD12's slices
  reported it (#3360's "same 92 names in the same order at base and head" per load path), by the census tool, which
  a move slice runs as part of gate N.

## Decision

The split. `spec/rigor/typing_state_load_paths_spec.rb` checks the names across the five paths in CI;
`tool/dispatch_answer_census.rb --base REV --head REV --load-paths` compares each path's order between the engines.
It keeps what the merge-queue head can check and moves the order check to where a moved `require` actually shows,
which is WD12's precedent. The PR's review confirmed that nothing indexes a slot by position across processes or load
paths (slot constants are per process, nothing marshals them, and the fork pool inherits them), so the three orders
on `master` are harmless. The coordinator ruled to amend I9 accordingly, in ADR-116's invariant table and the design
note, in the same PR. A slot reorder is then caught only by gate C, which is not in CI; every move slice runs it.

## To undo

Add an order assertion to the spec once the engine's whole-engine paths agree, drop `--load-paths` from the tool, and
restore I9's "same order under every load path" wording in ADR-116 and the design note.
