# S1's `Reach` answers a candidate Array, a `Distributed`, the probe's one `RBS::MethodType`, `OVER_LIMIT` or `UNMATCHED`, and `RULES` leaves the parity spec for the engine

- **PR:** [#3576](https://github.com/rigortype/rigor/issues/3576) (Draft PR link added on push)
- **Issue:** [#3576](https://github.com/rigortype/rigor/issues/3576)
- **Class:** open-choice
- **Precedent:** [#3642](https://github.com/rigortype/rigor/pull/3642)
- **Decided:** 2026-12-04

## Background

Slice 3487-S1 separates the RBS tier's selection from its translation: `RbsDispatch::Reach.return_reach` and
`.block_reach` answer the overloads a call reaches, and `translate_return_type` and `extract_block_param_types`
translate them. The design record (`docs/notes/20261202-v050-design-rbs-dispatch.md` § "`Reach` and `RULES`") names the
answers loosely ("the selector's candidate Array | the distributed lists with their overloads | `OVER_LIMIT` |
`UNMATCHED`") and does not say how a caller tells the two distributions apart, how the probe's one selected overload
differs from the matches it agrees on, or where `NOT_DISTRIBUTED` lives. The S1 rule asks that "the parity spec
passes in both configurations unedited", while the spec's own header said `RULES` stays there "until slice S1 or P1′
gives it a home in the engine".

## Options and trade-offs

- Return a bare Array for every overload set and a flag beside it: a two-value return allocates an Array on every
  dispatch, the hot path.
- Return the candidate Array as the selector gives it (no allocation), a small frozen `Reach::Distributed` for the two
  distributions (one object, only on a distributed call) with `keyword?` telling the keyword join (#1746) from the
  positional one (#2379), the probe's one selected overload as the `RBS::MethodType` itself (it alone binds
  `singleton(T)` from the arguments), and the two sentinels.
- `RULES` copied into the engine and kept in the spec too: two tables to keep equal. Or moved, with the spec reading
  `Reach::RULES`: the spec's `ROWS` table, its examples and the fixture stay unedited; only the `RULES` constant becomes
  a reference.

## Decision

The second option for the answers, and `RULES` moves. `NOT_DISTRIBUTED` becomes `Reach`'s private sentinel (only the
reach functions read it now); `OVER_LIMIT` covers a distributed list no overload genuinely takes as well as a
distribution past its limit, since both answered `Dynamic[top]` before. The layering spec attributes a sentinel to
the innermost module it is written in, so its owner reads `Reach` while `Reach` is still nested in `rbs_dispatch.rb`.
"Unedited" is read as: no `ROWS` entry, example or fixture line changes. The precedent is F1 (#3642), which chose
positional builders to keep the hot path allocation-free.

## To undo

Merge `Reach` back into the two paths' helpers (the pre-S1 `rbs_dispatch.rb`), move `RULES` back into
`dispatch_parity_spec.rb`, restore the three re-anchored mutants (A, C, J) and the `extract_block_param_types`
coverage allow-list entry, and drop `rbs_dispatch_reach_spec.rb`. P1 builds on `Reach` as it is.
