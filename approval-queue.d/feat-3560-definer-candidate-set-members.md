# The candidate set carries `implicit_tail` and `incomplete`, reads an unsettled fork as an open order, runs in a resolver run scope, and takes no `from:`

- **PR:** [#3595](https://github.com/rigortype/rigor/pull/3595)
- **Issue:** [#3560](https://github.com/rigortype/rigor/issues/3560)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-02

## Background

ADR-119's amendment (A1) lists what `DefinerResolution.candidate_set` returns: the hits, the unnamed mixins, the
object-extended modules, the external entries that may answer, `known`, `tainted` and `declined`. Building it
against the definition spec's refusal table (`language-server.md` § "The candidates of a method") showed four
places where that list or A3 leaves the function's behaviour open.

## Options and trade-offs

1. **Refusals that depend on the set, not on the read.** `declined` is the first cause in `resolve`'s order, and
   `resolve` stops at its first certain hit. The set walks further (past a removal, and through every entry when
   the order is open), so a stray copy, the cut of a truncated chain or a singleton-side hook can lie behind the
   point where `resolve` stopped. A consumer deriving the refusal from `declined` would list an incomplete set.
   The alternative to a member is for each consumer to repeat `SingletonHookDecline` and the truncation test.
2. **The implicit `Object` tail.** It is not a chain entry, so `externals` cannot carry it, and `declined` shows
   it only when no external entry fired first.
3. **A fork.** A3 opens the set under an undischarged mark. A chain with no mark and a fork that `settle` does not
   settle is in the same position: two worlds order the entries differently (`class Base; include M; def greet`,
   `class C < Base; include M`). Taking only the chain's first hit there answers a single owner that load order
   can contradict.
4. **The run scope.** A fold copy on an extender is recognised by the nesting recorded for the `def` node and by
   the node's identity. A `def` served from a seed bundle's handle has both only inside a `DefNodeResolver` run
   scope. The language server's seeded scope serves handles, and outside a run scope `Thumb.shell_quote` named
   `Thumb` as owner and `known` was true. This is the design record's E16, which its probe met for the same reason.
   The alternatives were to require the caller to hold a run scope (silent when forgotten) or to change
   `SingletonHookDecline` to read handles directly (which changes what `resolve` answers outside a run scope for
   every question).

5. **`from:`.** The design record's signature has `from: 0`, for `super` in a class's `def` (S7). No caller in
   this slice passes it, and review found the parameter unpinned in two functions. Keeping it means specs for a
   reader that does not exist; dropping it means S7 adds it back with its own witness.

## Decision

Two members beside A1's list: `incomplete` (`:stray_copy`, `:chain_truncated`, `:singleton_hook`, tested on the
set's own walk and last hit) and `implicit_tail`. An unsettled fork opens the order as an undischarged order mark
does. `candidate_set` installs a run scope when the caller has none, which leaves `resolve` and every existing
question exactly as they were. `from:` is dropped until a caller needs it. Each of the first four follows the amendment's criterion that a listing reader names every candidate
the tables can name or refuses; none changes `known`.

## To undo

Drop the members from `DefinerCandidates::Candidates` and their rows in `docs/internal-spec/inference-engine.md`;
slices S2 and S3 (#3562, #3563) read `incomplete` for the `chain_truncated`, `stray_copy` and `singleton_hook`
refusals once they land. Removing the fork arm of `order_open?` changes the `unsettled_fork` fixture's answer to a
single owner.
