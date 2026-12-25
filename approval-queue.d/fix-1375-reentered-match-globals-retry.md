# A `begin` body that a `retry` re-enters keeps the match globals from before it; #1375 closes without that half

- **PR:** [#4346](https://github.com/rigortype/rigor/pull/4346)
- **Issue:** [#1375](https://github.com/rigortype/rigor/issues/1375)
- **Class:** scope
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

Issue #1375 covers every region control can return to: a loop's predicate and body, a `for` body, and a `begin` body its `rescue` clause re-enters with `retry`. This PR settles the loop forms. The retried body is entered through `StatementEvaluator#widen_entry_for_retry`, which the open pull request [#4296](https://github.com/rigortype/rigor/pull/4296) rewrites; a change to the same functions here would conflict with it whichever lands first.

## Options and trade-offs

- **Fix the retried body here too.** One PR closes the whole issue, at the price of a conflict with #4296 in the functions it is rewriting, and a second review of them.
- **Leave it and keep #1375 open** with `Refs`. Accurate, but the issue's own title and acceptance are the loop case, and it would stay open for one remaining shape.
- **Leave it, close #1375, and track the remainder in a follow-up issue** (taken). The limit is stated in the PR body and the binding spec.

## Decision

The retried body is left as it is: after `return if s =~ /(\d+)/`, a `begin` body that reads `$1.upcase` on its second attempt, past a match in the first, still reads `nil` and reports. The loop paragraph of `docs/type-specification/control-flow-analysis.md` § "Regexp match-predicate narrowing" says so. The follow-up issue carries the two programs (a body that matches before it raises, and a `rescue` clause that matches before its `retry`) and waits on #4296.

## To undo

Settle the retried body's entry through `Rigor::Inference::ReenteredSpecials` once #4296 has landed, and delete the last sentence of that spec paragraph.
