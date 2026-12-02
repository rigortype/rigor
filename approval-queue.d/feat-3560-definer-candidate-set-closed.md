# `Reflection.method_definers` answers `closed?` from slice S0, with an unowned-`def` test that reads the range rows by name

- **PR:** [#3595](https://github.com/rigortype/rigor/pull/3595)
- **Issue:** [#3560](https://github.com/rigortype/rigor/issues/3560)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-02

## Background

ADR-119's amendment (A6) defines `closed?` as `known`, no taint, and no block or unattributed `def` of the name,
computed in `Reflection.method_definers`. Its slice table gives `method_definers` to S0 (#3560) and `closed?` to S2
(#3562), because telling a block `def` from an unattributed one needs the def handles of each file's bundle, which
the fold view of S2 exposes. The lane brief for S0 asked for `closed?` now, since the references ledger (ADR-136,
R3) reads it. S0 has no fold view, so the third condition had to be answered from the tables or left out.

## Options and trade-offs

- **Leave `closed?` to S2.** Follows the slice table. R3 would have nothing to read until S2 lands, and a reader
  written against `known?` in the meantime is the mistake A6 exists to prevent.
- **Answer `closed?` as `known?` with no taint.** Wrong on the red team's `h1` and `h3` (a `def` in a helper's
  `class_eval`, a `def` in `included do`): both are `Known` with no taint and Ruby calls the block's `def`.
- **Answer the third condition from the range rows, by name.** A row with a name and no side is a `def` or a
  literal `define_method` written in a block. If any file holds one for the name, `closed?` is false. This
  over-withholds: it counts a block `def` that a handle attributes to a class (75 of mastodon's 76 such rows, in
  the design record's count), every literal `define_method` of that name, and a same-named `def` in an unrelated
  `Class.new` block. It never answers `closed?` where A6 would not.

## Decision

The third option. `closed?` is what an editing or binding reader reads, so the error it may make is withholding;
S2 replaces the name test with the handle-aware one and can only add closed sets. The member is `unowned_def?`,
so the reason a set is not closed is visible. `known?` and `closed?` stay separate members, as A6 requires. The
precedent is the amendment itself, which fixes the meaning of `closed?`; this entry only fixes when it first
answers and how conservatively.

## To undo

Remove `closed?` and `unowned_def?` from `Reflection::MethodDefiners` (`lib/rigor/reflection/method_definers.rb`),
their rows in `docs/internal-spec/reflection.md`, and the `closed:` expectations in
`spec/support/definition_witness_fixtures.rb`. Nothing in `lib/` reads either yet.
