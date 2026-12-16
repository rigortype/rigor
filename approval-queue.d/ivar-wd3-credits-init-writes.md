# WD3's same-class-call proof credits the read-before-write gate, at parity with a direct constructor write

- **PR:** [#4019](https://github.com/rigortype/rigor/pull/4019)
- **Issue:** [#4011](https://github.com/rigortype/rigor/issues/4011)
- **Class:** open-choice
- **Precedent:** [#2199](https://github.com/rigortype/rigor/pull/2199)
- **Decided:** 2026-12-17

## Background

Issue #4011 asked for a census of whether per-construction-path ivar typing (after the Truffle object storage model) would remove a declaration-sourced `nil` on correct code, and allowed no new finding. The census found no class on the ADR-58 corpora, Redmine or Rigor's own `lib` that builds instances outside `initialize`, so the per-path axis is recorded as a null result. It found a WD3 gap instead: `def initialize = reset` beside `def reset = @n = 0` read `0?`, while `def initialize = @n = 0` read `0`.

## Options and trade-offs

- **Record the null result and close.** No behaviour change; the 79 entries that carry a `nil` the constructor rules out keep it, and so do the two uri/ldap return-type false positives.
- **Credit WD3's proof in the read-before-write gate (taken).** Removes those `nil`s and the two false positives, adding no row on the corpora. Dropping a seed `nil` also takes away what silenced `call.undefined-method` and `flow.always-truthy-condition` on a narrowed read, so the issue's "never a new finding" cannot hold for any credit: the call-side class now reports where the direct-write class already does.
- **Credit only where no new row is possible.** No such rule exists short of keeping the `nil`, since any non-nil field can feed those two rules.

## Decision

The credit, held to parity with a direct constructor write. The precedent is #2199 (ADR-58's 2026-10-21 "parity with a literal write" amendment, ratified): a credited write is held to what `@x = v` in `initialize` already gets, and no further. It fits closely; the one difference is that a credited callee can be overridden by a subclass where `initialize`'s own body cannot, which WD3 already accepts for the transient-nil elision.

## To undo

Remove `credit_ctor_definite_assigns!` and its call in `initializer_evidence` (`lib/rigor/inference/scope_indexer/class_ivar_index.rb`), the paragraph in `docs/internal-spec/inference-engine.md`, and the amendment's decision paragraphs in ADR-58; flip the specs in `class_ivar_index_spec.rb` and `spec/integration/ctor_call_definite_assignment_spec.rb`. The census tool and note stand on their own.
