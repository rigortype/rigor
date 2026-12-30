# A class variable or global a `retry` can change keeps its type, and reports over it are withheld

- **PR:** [#4296](https://github.com/rigortype/rigor/pull/4296)
- **Issue:** [#1283](https://github.com/rigortype/rigor/issues/1283)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-26

## Background

`$tries = 0; begin; $tries += 1; raise "boom" if $tries < 3; rescue; retry; end` reports `$tries < 3` as always truthy, and Ruby takes it both ways. The issue asks for a class variable's and global's rebinds to cross the `retry` edge as a local's do, so that the binding widens. Code the engine does not see can also write either one between two statements, which a local's rule does not allow for.

## Options and trade-offs

Counted over 1044 generated and review programs, against the base: rows gone, rows added, and true call reports lost.

- **Bind the joined value** (`Integer` for a counter), as the issue suggests. A guard then narrows what the clause left, and unseen code that writes the name makes the narrowing wrong. A proof that a clause writes no global was built and each review broke it.
- **Join `Dynamic[top]` to the value at the edge.** 953 gone, 68 added, 4 lost. It opens the other arm of each test, so a `case` arm that cannot run is typed and reported, and a search by an unknown value reports a possible `nil`.
- **Mark, and join `Dynamic[top]` only where the value's class is new.** 902 gone, 16 added, 3 lost.
- **Keep the entry's type and mark the name.** Only the constant-condition rules read the mark: 866 gone, 0 added, 0 lost. The undefined-method reports over the first value stay, such as `$conn.q` where the clause sets `$conn`.
- **Mark with a reason the undefined-method, argument-type and possible-nil rules read too.** 943 gone, 0 added, 3 lost, and two pinned true reports of #1429 (`copy = $sep; copy.length` in a retried body).
- **The same, without the possible-nil rule.** The possible-nil rows the third rule took away, all false, are reported as before; the two pinned reports stay.

## Decision

Mark with the reason, read by `call.undefined-method` and `call.argument-type-mismatch`. It adds no report, since no type changes, and it takes nearly as many false reports away as the floor. It loses a true report where Ruby raises on the first entry and the clause repairs the value (`$conn.query` with `$conn = nil`). The type stays the first entry's, a known deviation the type specification records, and #1283 stays open for it.

## To undo

To report on such a call again, empty the `retry:` row of `ReportDoubt::DECLINING_RULES` (`Set[]`; every reason a mark carries needs a row). To drop the marks, remove the `mark_retry_crossings` call in `StatementEvaluator#with_retry_doubts` and hand `entry` on to the carry. To widen the type instead, add `cvar` and `global` to the kinds that method absorbs.
