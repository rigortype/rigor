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

Over 1,053 generated and review files, against master with #4338, #4380, #4350, #4354 and #4253: 961 rows go and none is added. Of the constant-condition rows, Ruby takes the other way for 715, only the reported way for 144 (an upper bound on true reports, from one run), and never reaches 11; 22 were not judged. Of the 69 undefined-method rows, one run raises on 2 and the review counted 6 as plainly true.

## Decision

Mark with the reason, read by `call.undefined-method` and `call.argument-type-mismatch`. The mark changes no type, so it adds no report, and it takes nearly as many false reports away as the floor. The type stays the first entry's, a known deviation the type specification records, and #1283 stays open for it.

One kind of type does change. A pass under a retried entry now enters the rescue clauses as the first pass does, past what the body's operand calls may have mutated in a local. Before, the clause of a second pass read the literal the local was bound to (`xs = []; … work(fill!(xs))` then `xs.first.upcase` in the clause reported `upcase` for `nil`). The mark would have brought that report to a `begin` retried only for a global; it goes too where a local forced the second pass, which master reports today. A clause's local then reads what it reads on the first pass, and where that value crosses the edge again the retried types widen with it.

What it gives up:

- A true report where Ruby raises on the first entry and the clause repairs the value: `$conn.query` with `$conn = nil`.
- An ordinary true report on a marked name, whatever the `retry` does: a misspelt call (`$base_url.chmop("/")` in a retried body), and a condition such as `probe if $tries` or `exit unless $n`.

False reports stay where the kept type chooses an arm and the mark does not reach the report: past an `if`, `when` or outer `rescue` arm whose last statement is the retried `begin`; past a conditional write on the stale value (`if $state == :new; $state = :failed; end`); on the value a method returns after the `begin`; and inside a `begin` in an operand position, as for locals (#4252). They stay too after a write through an alias (`alias $m $n`), which marks only the name written, and where a value reaches a name through a chain of copies only on a third pass. Apart from the mark, a global written inside a block keeps its old type past the block, with or without a `retry`, so a report over that type stays as before.

## To undo

To report on such a call again, empty the `retry:` row of `ReportDoubt::DECLINING_RULES` (`Set[]`; every reason a mark carries needs a row). To drop the `:retry` marks, remove the `mark_retry_crossings` call in `StatementEvaluator#with_retry_doubts` and hand `entry` on to the carry. To widen the type instead, name both places: add the `cvar` and `global` rows to `RETRY_KIND_TABLES` and the two `absorb_retry_kind_rebinds` calls for them to `absorb_retry_rebinds`.
