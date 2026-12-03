# The four soundness-matrix rows #3534 pinned stale are withheld under a new `unique-borrow-floor` rule

- **PR:** [#3628](https://github.com/rigortype/rigor/pull/3628)
- **Issue:** [#3534](https://github.com/rigortype/rigor/issues/3534)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-03

## Background

`spec/fixtures/oracle_rows/mut_soundness_matrix.yml` pinned four cells `stale(#3534)`: A4, G1, G2 and the inline
G3, each a callee body that read an argument's literal shape after another slot of the same call had written to
the object. The fix binds such an argument at its gradual floor, so the body no longer reports and the cells are
silent. A silent cell needs a state, and the matrix's `withheld(<rule>)` state names the rule that keeps the
engine quiet, from the list in `spec/fixtures/oracle_rows/registry.yml`. No listed rule described this floor.

## Options and trade-offs

- **A new rule, `unique-borrow-floor` (taken).** One registry row, and the four cells say which mechanism
  withholds them. The registry grows by a rule only this fix uses.
- **Reuse an existing rule.** The nearest is the alias floor's, but that rule floors the caller's binding after
  a write; this one floors the callee's parameter at entry and fires with no write in the caller. A reader of the
  matrix would look for the wrong mechanism.
- **Mark the cells precise.** Wrong: the body reads `Dynamic` there, not the value Ruby answers.

## Decision

`unique-borrow-floor` is added to `withheld_rules` and removes #3534 from `open_issues`; the four cells read
`withheld(unique-borrow-floor)` and no other cell moves. #3586 introduced the row states and the registry, and
each rule there names one mechanism in the same way; its entry is still in this queue, so this one names no
precedent.

**Not part of this decision, and already approved.** The same PR carries one sig-gen marker, which the maintainer
approved in the session before it was written; it is recorded here only so the record of the PR is complete:
`AliasMutationFloor.floor_shared_arguments` is declared `-> Array[Type::t]` in `sig/rigor/inference.rbs` with an
`# authored:` marker. `ExpressionTyper#positional_correspondence` rebinds its `arg_types` to that answer, and
without a declaration the local read untyped and the method's own declared return stopped matching what sig-gen
infers. sig-gen skips the function (`sig.skipped.untyped-return`) because the chain behind `borrow_floor`
(`gradual_callee_floor`, `Memos.callee_floor`) has no signature. The residue pin of the file is unchanged at 68.

## To undo

Reverting the fix returns the four cells to `stale(#3534)` and removes the rule. The marker goes when the floor
chain down to `UnknownStoreWidening.callee_block_floor` is declared and sig-gen renders the return.
