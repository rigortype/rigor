# The total optimistic-origin resolver reads five launder rows more narrowly or widely than their text, gives up three true reports until slice S8, and lets a typing reader keep the type's verdict on a derived value

- **PR:** [#3817](https://github.com/rigortype/rigor/pull/3817)
- **Issue:** [#3773](https://github.com/rigortype/rigor/issues/3773)
- **Class:** open-choice
- **Precedent:** [ADR-101](../docs/adr/101-optimistic-carrier-branch-elision.md)
- **Decided:** 2026-12-07

## Background

Slice S2 of #3773 makes `OptimisticOrigin.resolve` total: a form no rule names is as doubtful as anything
evaluated inside it, and the launder table in `docs/internal-spec/inference-engine.md` lists the only forms that
drop a doubt. Implementing the table against the engine met six readings the table's text did not settle. The
slice's plan (the "S2 implementation plan" comment on #3773) made them; the coordinator accepted the plan's open
items. Each is recorded here because it reads the amendment more narrowly or more widely than its text.

## Options and trade-offs

- **D2, row L2 and `case`.** Apply L2 to `case` as the table lists it, or only to `if`, `unless` and a ternary.
  The row's premise is that both arms are in the type, which fails for `case` while the value-position
  `case`/`when` consults no mark (slice S3). Applying it now would let a marked subject drop an arm and certify it.
- **D4, rule O1.** A compound index or attribute write (`h[k] ||= v`) records its implicit read's mark on its own
  node. Reading that mark wherever the default arm meets the write added a false positive:
  `pool = {}; f = %w[a b].find { |s| (pool[s] ||= s) == "b" }; puts f.upcase` reported
  `call.possible-nil-receiver` (`spec/rigor/inference/block_return_scope_threading_spec.rb:982` and neighbours).
  Reading the write's parts instead is sound: a miss of the implicit read is falsey, so the value is the
  right-hand side's. Applying the same to the write read as a whole predicate would report
  `if (seen[x] ||= true)` as always truthy, a new diagnostic; that stays declined as before.
- **D5, arm K.** A `class` / `module` / `class << self` body is typed under a fresh scope whose marks cannot be
  read from outside. Treat it as a sequence (L3, as the table's L4 text said), which reads no mark and so
  certifies; or fail closed unless its last statement is a `def`, `self` or nothing. Failing closed makes the
  form blind to the certainty consumers, proof bodies included.
- **D6, argument position.** The table passes an argument's doubt on whatever the callee. A sixth launder row for
  an argument of a call answered by one declared, non-generic signature (ADR-131's reading of a declared return)
  would keep `Integer(ARGV.first)` precise. Without it three existing examples lose a true report until miss
  agreement (S8): `spec/rigor/analysis/runner_check_rules_spec.rb:2330` (the `when Integer` after `when Numeric`) and `:2371`
  (the `else` after `when Integer`), and `spec/rigor/inference/method_dispatcher/block_folding_spec.rb:270`
  (`[Integer(ARGV.first), 2].any? { false }`).
  Their subjects now read `Integer("1")`, since they test clause coverage and block folding, not the mark; the
  matrix spec pins the declined `Integer(ARGV.first)` verdict to flip at S8. The same recall cost (literal_comparison p→o until S8) reaches
  seven `# GENUINE-FALSEY` folds of `spec/integration/type_construction_spec.rb`'s block-content fixtures, each an
  element read compared with a literal: `spec/integration/fixtures/block_content_self_read.rb:150` and `:164`,
  `spec/integration/fixtures/block_content_rebound_capture/demo.rb:204`, `:212`, `:223` and `:237`, and
  `spec/integration/fixtures/block_content_ivar_capture/demo.rb:219`. Those fixtures test block-content capture,
  so they read the element through `fetch` now, and the matrix spec pins the declined `xs.last == 6` shape to flip
  at S8.
  Full CI at `5542584b2` found eleven more examples of the same class, which `make verify-changed` had not
  selected. The loss arrives with the default arm in `40d9163cd` (a bisect over `lib` and `data`: 0 failures at
  the base and at `9f0772fc1`, 11 from `40d9163cd` on). Each compares an optimistic element read with a literal,
  and a miss agrees with every verdict: `spec/rigor/inference/mixed_collection_content_join_spec.rb`'s "still
  reports the Array member's element" and "joins an append" examples under the block and the loop seam (4),
  `spec/integration/precise_carrier_regrow_spec.rb`'s "keeps the carrier and its fold under a store of the same
  literal", `spec/rigor/inference/hash_lookup_mutation_spec.rb`'s three "reopens …" content-join controls,
  `spec/rigor/inference/unknown_store_mutator_widening_spec.rb`'s "still folds one after `sort!`",
  `spec/rigor/inference/mutated_constant_census_spec.rb`'s value-pinned nominal seed, and
  `spec/rigor/inference/self_return_type_args_spec.rb`'s positive control. The Array reads go through `fetch` (and
  the control's subject through `fetch(rand(2))`), and each original program stays beside it pinned silent with a
  `# flip at S8 (#3773 D6)` comment. The three `Hash#[]` controls test a default, which `fetch` would bypass, so
  their programs are pinned silent the same way and each example's claim moves to the read types (`dump_type`),
  which the mark does not touch.
- **D7, row L1 and visibility.** Count an RBS method of `NilClass` whatever its visibility, or only when it is not
  private. A private `Kernel` function (`select`, `format`, `open`) raises `NoMethodError` on an explicit
  receiver, which is L1's proof. A source definer counts at any visibility: reading it would only drop more doubt.
- **D9, a destructure's cause.** One cause for every slot, or each slot its own. Review round 1 showed that the
  weakest cause across a literal's slots dropped a lookup slot's `nil` from `rigor sig-gen`
  (`a, b = map[k], map[k].to_s`), so a literal records each slot's element's cause, at the offsets the binder
  reads; a non-literal right-hand side's one cause stands for every slot.
- **D10, which readers decline on a derived doubt.** Every reader declines on every doubt, as the amendment's
  layer 2 read until S8; or a reader that types the program (the `if`/`unless` elision, the `&&`/`||` dead
  operand, an arm's edges, the predicate-fold widening, `InferredParamGuard`) declines only where the value may be
  the carrier itself, a precise cause or a copy through control flow, and keeps the type's verdict on a value
  computed from a carrier, while a reader that reports declines on every doubt. Review round 1 of #3817
  (finding 1) measured the first: 22 new `call.possible-nil-receiver` reports on correct programs, each a redundant
  test over a computed value (`name = h[k].to_s; y = name ? name.size : nil; y + 1`) whose dead `nil` arm the
  elision kept alive. Declining at a typing reader is not a withheld verdict: it types the other arm into the
  program, and for a derived value the miss answer is unknown, so it is a guess. The second keeps every reviewer
  repro silent, keeps #3760 and #3767 fixed (their reports come from the reporting rules), and keeps the fix of the
  base's copy false positive (`v = c ? xs.first : xs.last; n = if v then 1 else "none" end; n.upcase` reported
  ``undefined method `upcase' for 1``) through a copied cause, `OptimisticOrigin::COPIED`.
  **This reverses the earlier ruling** that the S2 plan's typing precision loss (25 `p`→`o` cells in the typing
  columns) "suppresses findings": at a typing reader the loss added findings, false ones, and the ruling was made
  without a measurement of that direction. A computed value whose miss is `nil` (a slot read back, `dup`,
  `itself`, a block's value) keeps the elision it had before S2, so its typing cells read `L` again until S8.
- **D11, the scope an arm is read under.** The scope after the conditional, or the edge each arm runs on. Review
  round 2 of #3817 showed that the first keeps a dead `nil` arm: the falsey edge keeps the carrier's mark, so in
  `w = v ? v : "d"` the arm `v`, read after the join, answered `COPIED`, `w` was marked, and a later redundant test
  (`t = w ? w.size : nil; t + 1`) reported `call.possible-nil-receiver` on a correct program the base left silent.
  Eleven spellings reported (a ternary, `if`/`else`, `unless`/`else`, `elsif`, `(v = e) ? v : d`,
  `(m = h[k]) ? m : d`, `m[k] ? m[k] : d` and its `if`/`else` form, `!v ? d : v`, `(v && c) ? v : d`, a sequence
  arm), plus a true `nil?` fold over such a copy becoming a false report one line down. Each arm is now read under
  its edge (`Narrowing.predicate_scopes`), where the truthy edge has dropped the mark of a carrier the predicate
  proves non-nil; a call's mark is recorded on its node, so an arm that re-reads, by source, a call the predicate
  proves truthy on that edge (`m[k] ? m[k] : d`, `!m[k] ? d : m[k]`, `(c && m[k]) ? m[k] : d`) holds no doubt.
  The statement form of the same program (`if v then w = v else w = "d" end`) already wrote under the narrowed
  scope and was silent on both engines.

## Decision

D2 to D9 as the plan wrote them, D10 as review round 1 measured it, and D11 as review round 2 measured it: L2 for `if`, `unless` and a ternary only; rule O1 for a write read as a part of a
derived form; arm K failing closed; no sixth launder row; L1 counting an RBS method only when it is not private;
a per-slot cause for a literal destructure; a typing reader declining only on a precise or copied cause; an arm read
under the edge it runs on. Each
declines a verdict where the text is unclear, except D4 and D7, which drop a doubt only with the proof the row
states, and D10, which keeps the type's verdict where declining would itself be a verdict. The coordinator accepted
the 18 matrix cells in the two rule columns that go from proof to over-declined until S8, the three lost reports of
D6, the seven fixture folds and the eleven examples beside them, as the recall cost of failing closed. The 29 typing cells the plan also
moved from proof to over-declined (25 in the four consulting columns, four in `case`/`when`) are proof again under
D10, and 319 typing cells of 32 computed rows read `L` again, as at S1, pinned against S8; the five copy rows keep
their typing `h`. D11 reads each arm under its edge; the copy rows are unchanged by it.

Known limits, each a form the resolver still derives, so it keeps the base's copy false positive rather than gaining
the fix, and none a regression: a `begin` with a `rescue` clause, a `begin` with an `ensure` clause (whose value is
never the result, so it is a pure copy), the `rescue` modifier, `case`/`when`, `case`/`in`, `||=` over a copy, and a
copy carried round a loop. A copy guarded by a predicate the narrowing does not analyse (a call the predicate proves
truthy under another spelling than the arm's, a predicate behind a method of the user's) keeps `COPIED`, which
declines the elision as a carrier does. A call re-read by source is taken as the value the predicate proved, so a
call whose second answer differs (`xs.shift ? xs.shift : d`) keeps the type's verdict, as before S2.

## To undo

- D2: S3 brings `case` under L2 once the gate consults the mark.
- D4: removing `OptimisticOrigin.operand`'s compound-write arms brings the false positive back; the
  "an index or-write compared (O1)" example in `spec/integration/optimistic_doubt_matrix_spec.rb` pins it.
- D5: `OptimisticOrigin.resolve_class_body`; S11 decides the constant store the body's value reaches.
- D6: S8's miss agreement restores the three reports; a launder row would restore them earlier.
- D7: `OptimisticOrigin.nil_answers?`.
- D9: `OptimisticOrigin.destructuring_cause`; S6's binder takes over the per-slot cause.
- D10: `OptimisticOrigin.typing_cause` and its five callers; S8's miss agreement lets a typing reader decline on a
  derived value whose miss answer it knows, and S3's single gate takes the reader's kind.
- D11: `OptimisticOrigin.resolve_conditional` reading every arm under the conditional's scope, and
  `OptimisticOrigin.edge_reread?`; the "a copy its own carrier guards (no false positive)" group in
  `spec/integration/optimistic_doubt_matrix_spec.rb` pins the false positives that brings back.
