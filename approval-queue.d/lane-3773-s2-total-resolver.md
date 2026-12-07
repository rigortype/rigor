# The total optimistic-origin resolver reads five launder rows more narrowly or widely than their text, and gives up three true reports until slice S8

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
- **D7, row L1 and visibility.** Count an RBS method of `NilClass` whatever its visibility, or only when it is not
  private. A private `Kernel` function (`select`, `format`, `open`) raises `NoMethodError` on an explicit
  receiver, which is L1's proof. A source definer counts at any visibility: reading it would only drop more doubt.
- **D9, a destructure's cause.** One cause for every slot, or each slot its own. Review round 1 showed that the
  weakest cause across a literal's slots dropped a lookup slot's `nil` from `rigor sig-gen`
  (`a, b = map[k], map[k].to_s`), so a literal records each slot's element's cause, at the offsets the binder
  reads; a non-literal right-hand side's one cause stands for every slot.

## Decision

All six as the plan wrote them: L2 for `if`, `unless` and a ternary only; rule O1 for a write read as a part of a
derived form; arm K failing closed; no sixth launder row; L1 counting an RBS method only when it is not private;
a per-slot cause for a literal destructure. Each declines a verdict where the text is unclear, except D4 and D7, which drop
a doubt only with the proof the row states. The coordinator accepted the 47 matrix cells that go from proof to
over-declined until S8, the three lost reports of D6 and the seven fixture folds beside them, as the recall cost
of failing closed.

## To undo

- D2: S3 brings `case` under L2 once the gate consults the mark.
- D4: removing `OptimisticOrigin.operand`'s compound-write arms brings the false positive back; the
  "an index or-write compared (O1)" example in `spec/integration/optimistic_doubt_matrix_spec.rb` pins it.
- D5: `OptimisticOrigin.resolve_class_body`; S11 decides the constant store the body's value reaches.
- D6: S8's miss agreement restores the three reports; a launder row would restore them earlier.
- D7: `OptimisticOrigin.nil_answers?`.
- D9: `OptimisticOrigin.destructuring_cause`; S6's binder takes over the per-slot cause.
