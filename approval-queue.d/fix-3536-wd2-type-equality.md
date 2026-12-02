# The WD2 return summary stores a SHA-256 of an exact encoding of the type, not the type

- **PR:** [#3585](https://github.com/rigortype/rigor/pull/3585)
- **Issue:** [#3536](https://github.com/rigortype/rigor/issues/3536)
- **Class:** open-choice
- **Precedent:** [#1577](https://github.com/rigortype/rigor/pull/1577)
- **Decided:** 2026-12-02

## Background

#3536: the ADR-89 WD2 gate compared a stored return with the re-evaluated one through `describe(:short)`, and two
unequal types can print alike. [ADR-134](../docs/adr/134-read-ledger.md) WD8 rules that the persisted summary is "the
type or a key shown injective", and names the type first: its Consequences say a digest takes the type's place "if
the size is a problem". The brief left the choice between the two to the lane.

Reading the carriers showed that storing the type and comparing with `==` would not meet the rule either.
`Type::Constant#==` compares the pinned values with Ruby's `==`, which folds values a program tells apart: `"a"` and
`"a".b` (`x.encoding`), `1..2` and `1.0..2.0`, `Complex(1, 0)` and `Complex(1.0, 0)`, `Set["a"]` and `Set["a".b]`,
and two `Time`s at one instant in different zones (`x.hour`). `Type::HashShape#==` ignores key order and
`Type::FloatRange#==` the spelling of an end.

## Options and trade-offs

- Store the type, compare with `==`. What ADR-134 names first. It fixes the two fixtures of #3536 and leaves the
  folds above: a gate that says "equal" for `"a"` and `"a".b`. It also grows the snapshot by a Marshal copy of
  every return type.
- Tighten `==` on the carriers. Closes the folds for every consumer, but `==` is on the inference hot path and
  decides union deduplication and memo keys; that is an engine change far beyond this issue.
- A structural key written for types alone. Exact, but a second canonical encoder beside `Cache::ValueDigest`, with
  a per-carrier field list that a new carrier or field has to remember to extend.
- `Cache::ValueDigest` with one stricter switch (taken). #1577's encoder already writes a value as a tree with every
  class distinction, Float sign, Hash and Set order, and an object as its class name and instance variables, so a
  new carrier or a new field is covered without a list. Its one fold was an ASCII-only String's encoding;
  `exact_digest` writes that too. The stored key is the SHA-256 of the encoding (32 bytes), so "injective" holds up
  to a SHA-256 collision, as it does for every file digest and the ADR-88 fact fingerprint in the same snapshot.
  The key is finer than `==`, so the gate re-checks a reader in the cases above where `==` would have skipped it.

## Decision

`return_summaries[...][:returns]` holds `Cache::ValueDigest.exact_digest(return type)`, nil for a type with no key,
and nil equals nothing. Snapshot SCHEMA 53 drops what an older Rigor wrote. The precedent is #1577, which replaced a
comparison of Marshal bytes in the same snapshot with this encoder for the same reason (a comparison has to be a
function of the value). It fits closely; the difference is that #1577 kept `==`'s fold of ASCII-only encodings on
purpose and this use cannot.

Measured over Rigor's `lib` (one `--incremental` baseline, 4000 summaries, 7344 stored returns): the keys take
235,008 bytes where the `describe(:short)` strings took 471,357, and computing them costs 0.18 s of 168 s and 0.52%
of the run's allocations. A run without `--incremental` computes none.

## To undo

Replace `Runner#return_type_key` with whatever the summary should hold and bump `SCHEMA`; nothing else reads the
stored returns. `ValueDigest.exact_digest` has no other caller. The property spec
(`spec/rigor/cache/value_digest_exact_digest_spec.rb`) is written against a `key` helper and would carry over to
another key.
