# Refine ADR-139 R2: a fact a raise edge cannot place reads `Dynamic[top]`, not dropped, and slice E3 lands in a patch release

- **PR:** [#4350](https://github.com/rigortype/rigor/pull/4350)
- **Issue:** [#3106](https://github.com/rigortype/rigor/issues/3106)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-26

## Background

**This refines an accepted rule, [ADR-139](../docs/adr/139-control-flow-edges-from-source-scopes.md) R2, and the maintainer decides it before the landing.** The pull request stays a Draft until then. `Class` holds `open-choice` because the entry format has no value for an ADR amendment. The ADR's text is unchanged by the pull request; accepting this entry means amending R2, the fact row of its field table and the scope of WD3's interim rule.

Issue #3106 is a false positive: a statement-level `ensure` clause was checked under the scope the `begin` leaves when it finishes, so `h[:k] ||= 0; begin; may_raise; h[:k] += 1; ensure; puts "zero" if h[:k] == 0; end` reported `flow.always-falsey-condition` on a branch Ruby takes whenever `may_raise` raises. The fix leaves four questions the ADR does not answer, or answers another way.

1. **The vehicle.** The fix is the ADR's slice E3 (the clause enters from `Scope#at_raise_edge` over the scopes the body, each rescue clause and the `else` moved through), which the ADR plans as one slice of a sequence and does not schedule into a patch release.
2. **What a failed fact reads.** R2 says a fact that fails the identity test "is dropped", and the field table gives the fact class the fail-closed value "absent". Built that way, E3 reported on correct programs: with `h` declared `Hash[Symbol, String?]`, `h[:k] ||= "d"; begin; c.call; h[:k] ||= "e"; ensure; v = h[:k]; v.upcase; end` reported `call.possible-nil-receiver` on a slot that is never `nil`, because the dropped narrowing handed the read back to the declared `String?`. The same programs with `rescue` in place of `ensure` already reported on `master`.
3. **A write no source shows.** The evaluator never enters some writes: an arm its single pass over a `for` body folds away, a lambda's body or parameter default, the value of `CONST ||= (x = 1)`. Every recorded source then holds the entry's value, R2 keeps it, and `puts "loaded #{count}" if count > 0` in the clause reported a condition Ruby takes. The name list E3 removes had caught these for `ensure`; the `rescue` twins reported on `master`. WD3 has an interim rule for a written name the sources do not show, but exempts it from R1 only until slice E1.
4. **A variable that is only mutated.** `xs << 1` moves the binding from `[]` to `Array[Dynamic[top] | Integer]`, so R2 floors `xs`. That lost the report on `xs.sise` in the clause, and `pad = 2 if xs; pad + 1` then reported a `nil` that cannot be there.

## Options and trade-offs

- **Keep R2 as written and ship E3.** New error-level reports on the correct programs of 2, 3 and 4. A new report on a correct program is what this project weighs heaviest.
- **Floor facts at the `ensure` edge only.** No new report, but one rule would read two ways: the same program reports under `rescue` and is silent under `ensure`.
- **Floor facts at every raise edge** (taken for 2). A slot narrowing, a method-chain fact or a guard's narrowing of a constant that some source does not hold identically stays on its key and reads `Dynamic[top]`; a fact every source holds is kept; a fact the starting scope does not hold is not created. It closes the `rescue` twins too. The cost is reports that were true: where the body cleared the value (`h[:k] = nil` before the raise, an attribute writer storing `nil`), a rescue clause that dereferences it is silent now, and so is `$g = "a"; begin; $g = nil; Integer("x"); ensure; $g.length; end`.
- **Floor every name and fact the code before the clause writes by syntax** (taken for 3, at both edges). It is a write scan, which the ADR wants gone, but it only floors. The alternative, floors for only the writes the evaluator did not enter, still reports on `x = 0; y = x; for i in [1, 2]; x = y; y = 1; end`: the one pass made stores the identical `0`.
- **Keep the exit type of a variable that is only mutated** (taken for 4, at the `ensure` edge). It needs three things: no write of the name by syntax, a type at the `begin`'s exit that claims nothing about contents (a plain `String`, or an `Array` or `Hash` whose every type argument holds `Dynamic[top]`), and the same one of those classes at every source. ADR-139 leaves a general cover rule to a later slice; this is the narrow case the previous answer already gave.
- **Wait for the ADR's own schedule.** The issue's false positives stay in the next patch release.

## Decision

Slice E3 lands now with the three rules marked as taken above. The trade is the one the project's false-positive discipline names: a withheld report on a program that raises costs less than a report on a program that runs. The coordinator of the batch ruled for the fact floor after the first build stopped on five correct programs, and for the other two after an independent review of the pull request; the rules bind only once the maintainer accepts them. The nearest earlier decision is [#4138](https://github.com/rigortype/rigor/pull/4138), which floors a slot narrowing a call may have made stale for the same reason and whose floor this one reuses; it is not ratified yet, so it is not cited as the precedent.

What the floor still costs on correct programs: a value the edge withholds is an unknown one, so `v.is_a?(Super)` narrows it to a superclass that lacks the method the clause calls, and a test on it leaves the other arm open. The pull request's "Known limits" lists those programs.

The three fact kinds with no type of their own (a `FactStore` fact, a `bot` guard's classes, a struct-fold mark) are still dropped: nothing reads the first, the second is read only for a receiver whose binding floors anyway, and the third only widens what folds.

## To undo

Each part comes out alone. The first three were followed on a scratch copy, one at a time, over the pins named, `ensure_edge_entry_spec.rb` standing for `spec/rigor/inference/statement_evaluator/ensure_edge_entry_spec.rb` and so on; no other example of those files failed.

**The fact floor (2).** In `lib/rigor/scope/raise_edge.rb`:

- `#keep_raised_indexed` takes back the body it had before this pull request, which is no plain removal: where every source holds a narrowing for the slot and either this scope's or one source's is the floor, the slot reads the floor (issue #4094 needs that), and otherwise the narrowing goes. The early exit for a floored `type` goes with it. The `UnshownWrites` test in front of `fact_identical?` stays unless (3) goes too.
- `#keep_raised_chains` ends in `without_method_chain_narrowing`, `#keep_raised_constants` in `without_constant_narrowing`, and `#floor_raised_constant` goes.

`ClauseContentFloor.enter` returns `floored`, and `.floor_facts` goes. `RetrySlotWidening.absorb`'s test for a floored `retry` slot can go too. These pins move:

- `ensure_edge_entry_spec.rb`: the two examples of "a slot the body writes after a call that may raise" that fold a condition or read two writes; every "is withheld" example of "a fact on a declared receiver"; the three of "a guard's narrowing of a constant" that expect `Dynamic[top]`; the constant and slot examples of "a write the evaluator does not enter"; and the slot and chain examples of "what the floor withholds";
- `raise_edge_entry_spec.rb`: the `is_a?` chain fact the body writes, and the constant held under another guard's record;
- `raise_sources_spec.rb`: A, P1, B1 to B5 and W2 to W6;
- `edge_matrix.yml`: the `slot_op` row of `rescue`, `rescue_exiting_branch`, `rescue_modifier`, `after_rescue`, `after_rescue_returning_body`, `ensure_raised` and `ensure_raised_before_write`;
- `spec/integration/fixtures/rescue_arm_begin_writes.rb` (two chain assertions) with its precision snapshot, read by `type_construction_spec.rb` and `precision_snapshot_spec.rb`.

**The syntactic floor (3).** `Collector#written` returns `UnshownWrites.of([])`, or `unshown_writes.rb`, the `written` arguments and `#floor_unshown_bindings` go. The examples of "a write the evaluator does not enter" move, and so does "withholds a local the begin also writes" of "a variable the begin only mutates".

**The kept variable (4).** `RaiseSources.ensure_entry` stops passing `keep_mutated: true`, and `#only_mutated?`, `#one_class` and `#open_contents_class` go. The seven "keeps" examples of "a variable the begin only mutates" move, and the `slot` rows of `ensure_raised` and `ensure_raised_before_write` in the edge matrix read `Dynamic[top]`.

**Slice E3 (1).** Revert this pull request: the `ensure` clause then enters under the name list again (`#ensure_writes`, `#clause_writes`, `#widen_clause_entry`), the eight `ensure_raised` and `ensure_raised_before_write` rows of the edge matrix return to their earlier pins, and #3106 reopens. Nothing else reads the clause's entry yet; ADR-139's later slices (E4 onwards) are planned on top of E3.
