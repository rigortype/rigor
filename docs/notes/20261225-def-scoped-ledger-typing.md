# Typing only the defs that hold an open call: cost and equivalence

Status: measured 2026-12-25 against `d73b7c6d6` (prototype) and on the change this note lands with (§ "The shipped
code"). Bears on the demand-typing half of M9 in [ADR-136](../adr/136-references-and-rename.md); the save-round half
is not measured here.

## Question

A references request types every file that spells the name, whole
([the cost note of 2026-12-23](20261223-agent-navigation-cost-and-yield.md)). A verdict reads only the row's call and
the local scope that holds it. How much of the typing goes to `def`s that hold no open call of the name, and does
leaving them out change any answer?

## Where a held-world call spends its time

`rigor mcp` keeps the project world between calls. Phases of the second and third call for one name, as a share of
the call's CPU time:

| Phase | Rigor (`Scope#type_of`, 138 files) | `redmine` (`User#allowed_to?`, `Issue#visible?`) |
| --- | --- | --- |
| Typing (`ScopeIndexer.index`) | 88–93% | 86–88% |
| Mixin scan of every Ruby file | 2–3% | 3–4% |
| Corpus scan for the name | 1–2% | 3–5% |
| World freshness check | under 1% | 1.5–3% |

## Method

Private copies of the trees (a fresh `git init`, the RBS collection excluded from the corpus). Each method was asked
twice in one process: once with every `def` entered, and once with the `def`s that hold no open call-shaped row
skipped. The ledger rows (path, range, shape, verdict, targets, reason) were compared. Cost is objects allocated in
`ScopeIndexer.index`. The host was loaded (load average 45–230), so no wall time is given; CPU ratios agreed in
direction.

## Cost

Allocations with the `def`s skipped, as a ratio of a full index (prototype):

| Project | Method | Files (tests) | All | Code | Tests |
| --- | --- | --- | --- | --- | --- |
| `redmine` | `Mailer.deliver_issue_add` | 3 (2) | 0.25 | 0.24 | 0.29 |
| `redmine` | `Attachment#diskfile` | 10 (7) | 0.24 | 0.54 | 0.17 |
| `redmine` | `Project#archived?` | 5 (1) | 0.29 | 0.21 | 0.56 |
| `redmine` | `Issue#notified_users` | 11 (2) | 0.35 | 0.30 | 0.52 |
| `redmine` | `Issue#closed?` | 13 (6) | 0.23 | 0.33 | 0.15 |
| `redmine` | `User#allowed_to?` | 51 (6) | 0.33 | 0.41 | 0.13 |
| `redmine` | `Issue#visible?` | 66 (21) | 0.24 | 0.28 | 0.19 |
| `redmine` | `User.current` | 138 (24) | 0.41 | 0.49 | 0.23 |
| Rigor | `Cache::Store#fetch_or_compute` | 4 (2) | 0.96 | 0.60 | 0.98 |
| Rigor | `Reflection.method_definers` | 12 (8) | 0.76 | 0.25 | 1.02 |
| Rigor | `Scope#user_def_for` | 46 (6) | 0.33 | 0.28 | 0.96 |
| Rigor | `Scope#with_local` | 65 (42) | 0.52 | 0.35 | 0.98 |
| Rigor | `Scope#type_of` | 138 (42) | 0.57 | 0.47 | 0.98 |

Test files gain where a test is a `def` (Minitest, `redmine`) and not where it is a block (RSpec, Rigor).

What is left in code files is mostly the per-file tables, which read every `def`. In `Scope#user_def_for` one file,
`statement_evaluator.rb`, is 6.6 M of the 10.3 M allocations left, and 6.5 M of those are its instance-variable
pre-pass.

## The shipped code

The same comparison on the implementation:

| Project | Methods | Rows compared | `bound` call rows | Rows that differ |
| --- | --- | --- | --- | --- |
| `faraday` | 285 (every `def` under `lib` the sweep could name and the ledger did not refuse) | 20,146 | 203 | 0 |
| `redmine` | 4 | 3,581 | 0 | 0 |
| Rigor | 1 | 146 | 0 | 0 |

The ratios repeated the prototype's: 0.22, 0.33, 0.24 and 0.41 for the last four `redmine` methods in the table, and
0.33 for `Scope#user_def_for`.

## Where the answer does change

The review of the change found a case these sweeps did not hit. In a cycle of mutually recursive methods, the return
memo stores a `Dynamic[top]` computed part-way round ([ADR-84](../adr/84-cross-file-return-memo-scoping.md) WD6), so what it holds depends on which method
of the cycle is asked first. A full index asks in source order; a skipped `def` asks nothing. A row whose receiver's
type depends on such a return, through a condition included, can move between resolved (`bound`, `foreign`) and
unresolved, in either direction, or between two unresolved reasons. A full index
has the same dependence: deleting an unrelated caller of the cycle moves the row too.

The review indexed 458 files of this repository with a random 60% of the `def`s skipped: 108 of 162,479 nodes outside
them got a different scope or receiver type. How often a ledger row moves is not known: the sweeps above found none,
and `faraday` may hold few such cycles.

## Not taken

- **Deciding a top-level `self` call before typing.** No `redmine` row is one; on Rigor it saved one to three points.
- **Skipping typing for a family whose verdicts are all blocked.** One method of 13 was, and it would change the
  reason codes and targets shown.
- **Entering only some RSpec blocks.** Not examined. A block may write its enclosing locals, so it does not have a
  `def`'s independence.

## Limits

Three trees, one process per run. The cost table is 13 hand-picked methods. The equality is over rows of the names
asked, not a proof. A `def` binds nothing outside itself and the file's tables are built before any body is entered, but the
return memo is shared between bodies (§ "Where the answer does change").
