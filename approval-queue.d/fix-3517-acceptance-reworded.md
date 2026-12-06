# #3517's acceptance is reworded from "pop does not add nil" to "pop's nil is not reported"

- **PR:** [#3770](https://github.com/rigortype/rigor/pull/3770)
- **Issue:** [#3517](https://github.com/rigortype/rigor/issues/3517)
- **Class:** scope
- **Precedent:** [#3744](https://github.com/rigortype/rigor/pull/3744)
- **Decided:** 2026-12-06

## Background

#3517's acceptance asked that `pop` and `shift` on a provably non-empty, unescaped local array not add `nil`, with
the non-empty fact following the element count. #3744 implemented that and was cut after four review rounds: each
reader of nil-freeness (nil tests, `when NilClass`, a literal-clause `else`, value forms) found a new false positive
once the element read as nil-free.

## Options and trade-offs

- **Keep the acceptance**: needs the optimistic mark carried through every value form and clause reader first, and a
  witness rule designed against aliasing, which #3744's review showed is not near.
- **Reword to "do not report"**: the repro is silent, `dump_type` still shows `nil`, and head's diagnostics are a
  subset of master's. The element type and the count-following witness are not delivered. `shift` and `delete_at`
  already answer an optimistic element on master, so the issue's shape that still reported was `v = xs.pop; v.m`.

## Decision

Reword. The issue's coordinator chose this design on 2026-12-06 after a design consult, and the PR closes #3517 on the
reworded acceptance.

## To undo

Reopen #3517 with the original acceptance; this PR's mark can stay as the report-withholding half.
