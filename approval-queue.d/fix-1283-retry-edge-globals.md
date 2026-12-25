# A class variable or global only a retrying rescue clause introduces stays unbound

- **PR:** [#4296](https://github.com/rigortype/rigor/pull/4296)
- **Issue:** [#1283](https://github.com/rigortype/rigor/issues/1283)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

The issue suggested deciding the first-entry value of a class variable or global that a retrying clause introduces the way an instance variable's is decided, which binds the clause's rebind alone on the re-entry. A probe showed that rule reporting `flow.always-truthy-condition` on `puts "y" if @y` when only the rescue clause writes `@y ||= 1`, so applying it to globals would add that report where none is made today.

## Options and trade-offs

- **The rebind alone, as for an instance variable.** Matches the issue's wording and states a type, but claims the variable already holds that value on the first entry.
- **Leave the name unbound.** It reads `Dynamic[top]`, as before the change. No type is stated for it.

## Decision

The name stays unbound. What the rest of the program left in it is not known on the first entry, and a wrong claim there is a false positive on correct code. Instance variables keep their rule.

## To undo

`retry_leaves_unbound?` in `lib/rigor/inference/statement_evaluator.rb` and the two "only the retrying arm introduces unbound" examples.
