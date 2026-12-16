# ADR-101 — The branch elision may not rest on an optimistically nil-free carrier

Status: **Accepted, 2026-08-06.**

Tracked in: #3773.

Grounding: the [shape census](../notes/20260805-issue-286-if-unless-truthiness-elision-census.md) that
found the third consumer, and the [provenance census](../notes/20260806-issue-286-optimistic-carrier-provenance-census.md)
that measured it and retired the carrier-shape option. Both for
[issue #286](https://github.com/rigortype/rigor/issues/286).

## Summary

**Follow-up (2026-09-24, [PR #1278](https://github.com/rigortype/rigor/pull/1278)) — literal hashes are no longer the example.** The Context's `MAP = { a: "x", b: "y" }.freeze; MAP[key]` no longer produces an optimistic carrier: a closed, non-empty `HashShape` now answers a computed key itself with the values `| nil` (`docs/internal-spec/inference-engine.md`, shape tier), so the read is honestly nilable. The decision is unchanged and still binds the reads that stay optimistic — a `Hash[K, V]` nominal, an open or empty shape, `Array#first`, a computed-index `Array#[]` — and the guard specs now build their carrier from those.

**Follow-up (2026-09-24, [PR #1295](https://github.com/rigortype/rigor/pull/1295)) — the mark follows a destructure and a safe-navigation call.** Part of the deferred "further chains" row below is taken, on a reproducible false positive rather than corpus demand: `k, v = pairs.first` marks every fixed slot (a miss binds `nil` to each), a literal right-hand side marks slot by element, and `recv&.m` resolves to `recv`'s mark (it is `nil` whenever `recv` is). An element read stays outside — `pairs.first.last`, and `pairs.first&.last.abs`, since `&.` skips only one call — because it raises on a miss rather than producing a value. Measured over 19 survey targets plus Rigor's own tree: the new paths mark 49 distinct sites, diagnostics (7,335) and declined verdicts (285) are unchanged on every target. The binding rules are in `docs/internal-spec/inference-engine.md` (§ "That deferred-to answer…" and § Multi-Target Binder).

## Context

`docs/internal-spec/inference-engine.md` records a deliberate bet: core RBS spells `Hash#[]`'s miss as
an `%a{implicitly-returns-nil}` annotation rather than a `?` return, and `RbsDispatch` reads the return
type only. Honouring the annotation was rejected on false-positive grounds — a `Hash.new(0)` receiver
never returns nil, and a projected `V?` fires `possible nil receiver` on correct code (25 measured
firings on Rigor's own `lib`). The spec draws the consequence itself: such a value is **optimistic, not
proof**, and `MAP[key]` reading as `"x" | "y"` asserts nothing about whether the key was present.

The passage then forbids two consumers from concluding truthiness from it: `flow.always-truthy-condition`
and the `&&`/`||` `constant_value_polarity` gate. **There is a third, and it was never named.**
`Narrowing.predicate_certainty` also drives the `if`/`unless` branch elision, and that consumer is not
`Constant`-gated — it answers `:truthy` for any carrier whose falsey fragment is `Bot`. So the engine
forbids itself a bet in the `&&`/`||` position while making it freely one line away:

```ruby
MAP = { a: "x", b: "y" }.freeze
v = MAP[key]
n = if v then 1 else "none" end   # else arm dropped; n types as 1
n.upcase                          # error: undefined method `upcase' for 1 — the program is correct
```

The asymmetry matters more than it first reads, because the two consumers differ in *what they do with
the verdict*. The gate above only withholds a diagnostic. The elision **deletes a branch the program
really takes when the lookup misses**, and the deletion is silent until the narrowed type meets a method
call — at which point it surfaces as a false positive on working code. That is the wrong side of this
project's top-tier value, so the question is not stylistic: may this consumer make the bet at all?

## Decision

**A certainty judgment may rest on a value's nil-freeness only when that nil-freeness is a property of
the value — its class, its inhabitance, its literal — never when it is a property of our own modelling
choice.** Where the engine deliberately reads past a signature's own statement that a result may be
absent, the value it produces carries that choice, and every consumer that would convert it into a claim
about runtime behaviour must decline.

> **Partially superseded by [ADR-117](117-standard-streams-typed-by-idiom.md) (§ Relationship, WD4).** A `$_`
> narrowed on a core reader's truthy edge may drive the elision. The exception and its re-evaluation
> trigger are recorded there.

This is the criterion, and it generalises past today's single case: any future place where Rigor
knowingly types optimistically inherits the same obligation, without the spec having to enumerate
consumers again. It also states the boundary in the other direction — the value stays fully usable for
dispatch, because "we chose this" is a fact about the *judgment*, not a defect in the *type*.

### WD1 — Mark the value where the choice is made

`Inference::OptimisticOrigin` records the cause at `RbsDispatch.translate_return_type`
(`rbs_dispatch.rb` ~L346-372, immediately after the existing `record_void_recovery` call), which is the
one place that still knows the selected overload spelled its miss as an annotation before
`RbsTypeTranslator` erases the distinction.

Three properties are load-bearing. The judgment is **per selected overload** —
`RBS::Definition::Method::TypeDef#overload_annotations` exposes the annotation per overload and
`OverloadSelector.select` returns one of `method_definition.method_types` verbatim, so identity resolves
it exactly: `Array#first` is marked, `Array#first(3)` is not, and a signature that already spells the
miss as `?` (`String#[]`, `Enumerable#find`) is never marked. It is a **side channel** in the
[ADR-75](75-dynamic-provenance.md) / [ADR-82](82-dynamic-provenance-wiring.md) sense: recorded on the
call node, propagated onto local and instance-variable bindings at assignment, resolved back from a bare
read, excluded from `Scope#==` / `#hash`, and never participating in subtyping, consistency,
normalization or erasure. And it is **not applied to a read the shape tier resolved**, because
`ShapeDispatch` answers from a receiver that proves the read cannot miss — a static key on a declared
shape, `first` on a non-empty `Tuple`.

### WD2 — Decline at the consumers, never by widening the falsey fragment

The decline lives in `StatementEvaluator#live_branch_for_if` / `#live_branch_for_unless` and
`ExpressionTyper#constant_predicate_polarity`. It MUST NOT be implemented by teaching
`Narrowing.falsey_nominal?` / `.narrow_falsey` that these carriers might be falsey: `&&=` / `||=` and the
and/or surviving-left edge (`statement_evaluator.rb` ~L382/L384, `expression_typer.rb` ~L661) read the
same functions, and widening the falsey fragment there re-admits `nil` into a bound local and buys
`possible nil receiver` firings. A soundness fix paid for in false positives is precisely the trade this
project does not make, so the placement is a constraint, not an implementation detail.

### WD3 — Carrier shape is not a proxy for this judgment

The obvious cheap gate — decline for non-`Constant` carriers — was implemented, measured, and rejected.
It is wrong in both directions at once. It **over-declines**: of the 134 non-`Constant` verdicts in the
corpus only 35 are actually optimistic, the rest being nominals whose class genuinely excludes `nil` and
`Tuple`/`HashShape` carriers sound by inhabitance. And it **under-declines**: a `Hash` whose values share
one type yields a lone `Constant` that is exactly as optimistic as the union case, so 12 optimistic
verdicts survive it — eight of them one redmine cluster where the verdict is `:falsey` and the elision
drops the arm that actually runs.

## Rejected / deferred alternatives

| Alternative | Verdict | Reason |
| --- | --- | --- |
| Extend the spec's exclusion to name this consumer and keep the behaviour | Rejected | It blesses a reproducible false positive on correct code, and the measurement shows the fix costs nothing to take instead. |
| Decline for all non-`Constant` carriers | Rejected | Over- and under-declines simultaneously (WD3); the shape a carrier happens to have is not the property the judgment turns on. |
| Tighten `falsey_nominal?` so `Object` / `BasicObject` / `Kernel` read as undecidable (#286 as originally filed) | Rejected | Measured zero firings in 41,836 predicates — Rigor's unknown carrier is `Dynamic`, not `Nominal[Object]`. An untested guard defending an empty set, whose acceptance criterion would be met vacuously. |
| Honour `%a{implicitly-returns-nil}` at the source, typing the read `V?` | Rejected | The original 25-FP measurement stands; this ADR deliberately keeps the optimistic *type* and constrains only what a certainty judgment may conclude from it. |
| Propagate the mark through method returns and further chains | Deferred (partly taken) | Demand-gated. The corpus's optimistic predicates are all direct reads or one binding hop; no evidence yet that a deeper channel pays for its complexity. Destructuring and a safe-navigation call were taken in PR #1295 (see the follow-up above); method returns are issue #1177. Amended 2026-12-06: this row is taken as the default (§ Amendment 2026-12-06). |

## Consequences

- **Positive.** Removes a false-positive class on correct code that reaches ordinary Ruby without any
  dishonest annotation. Closes the asymmetry that let one judgment be read three ways under two rules.
  The criterion is reusable for any future deliberate optimism.
- **Negative.** 47 verdicts across eleven projects stop eliding, so those expressions type as the union
  of both arms. Measured cost: diagnostics byte-identical on all eleven targets in both directions;
  Rigor's own `lib` *gains* 3 `constant` nodes and loses 3 `bot (unreachable)` ones because the
  previously-skipped arm now gets typed; redmine's precision ratio moves 50.93% → 50.92%.
- **Guardrail for future work.** The gate is provenance, so anything that stops recording the mark
  silently restores the old bet. `spec/rigor/inference/optimistic_origin_spec.rb` pairs every decline
  example with a proof-side control that must still elide; both mutants ("always decline", "never
  decline") kill six examples each, so a regression in either direction fails loudly.
- **Acceptance.** `make verify` green, and the corpus A/B reproducible with `--no-cache --no-baseline`
  per the note's method.

## Relationship to other ADRs

- [ADR-78](78-reflexive-overfold-always-truthy.md) — states the WD1 criterion this extends: provable
  truthiness rests only on a genuine constant. Its rejection of a provenance tag does **not** cover this
  case: ADR-78 refused to launder a constant the engine should not have produced, whereas the optimistic
  union is deliberately produced, correct for dispatch, and backed by the 25-FP measurement. The
  question here is not whether the engine may produce the value but whether a judgment may read it as
  proof.
- [ADR-75](75-dynamic-provenance.md) / [ADR-82](82-dynamic-provenance-wiring.md) — the side-channel
  shape this reuses. The difference is what it attaches to: `DynamicOrigin` explains a `Dynamic`, while
  this mark rides ordinary `Union` / `Constant` / `Nominal` carriers.
- [ADR-5](5-robustness-principle.md) — the value that decides the direction: a working program's
  invariant is assumed, so the conservative move is to keep both arms rather than to reason from a bet.
- Issue #152 — the `&&`/`||` widening declined for this same reason; the exclusion this ADR extends is
  what forbids it.

## Amendment 2026-12-06 — the mark propagates fail-closed; the deferred row becomes the default

Maintainer decision, 2026-12-06, recorded on
[#3773](https://github.com/rigortype/rigor/issues/3773#issuecomment-7452533291). Grounding: the measurements
in that issue, taken on `05eb80c7a` and on a prototype of the form layer.

**What changes.** The alternative "Propagate the mark through method returns and further chains" was deferred as
demand-gated. It is now the default, and the burden moves: a form, binding or store drops the mark only with a
stated proof. WD1, WD2 and WD3 are unchanged. The one statement is that a marked value's type holds on a hit only: the carrier, typed `T`, stands for `T | nil`,
and a value derived from it stands for its type or whatever it evaluates to on a miss. It applies at four layers:

1. *Forms.* The resolver gets a default arm: an expression is as doubtful as anything evaluated inside it. Every
   other arm only drops a doubt, with a proof. Landed in #3773 slice S2, which measured the gates the paragraph below leaves
   open: `rigor sig-gen` output unchanged over Rigor's `lib` and three survey targets, the coverage ratchet within
   its pin, and no diagnostic row added or removed over 36 targets, Mastodon and Redmine among them.
2. *Judgment.* One certainty gate: a verdict stands when there is no doubt, or when the miss answer is known and
   gives the same verdict. A reader that types the program (the branch elision and its siblings) is the exception
   while the miss answer is unknown: it declines only where the value may be the carrier itself, a read or a copy
   through control flow, and on a value computed from a carrier it keeps the type's verdict. Declining there is a
   verdict too, the other arm typed into the program, and the review of PR #3817 measured it as 22 false
   `call.possible-nil-receiver` reports on correct programs that the unamended engine did not make. A copy's arm is
   read under the edge it runs on, so a copy its own carrier guards (`w = v ? v : "d"`) is no copy: read after the
   join, where the falsey edge keeps the mark, it kept a dead `nil` arm alive in eleven spellings the review's
   second round measured. A reader that reports declines on every doubt, since withholding a report costs only
   recall. Landed in #3773 slice S3 as `Inference::CertaintyGate`; the miss answer is
   read by the value-position `case` / `when` only, until S8. A total `case` with no `else` stays outside the gate and
   keeps the type's verdict, because the marks are still on values that cannot miss.
3. *Bindings.* A write binds the right-hand side's doubt through one binder with a required keyword. A narrowing
   is not a write: it keeps the mark unless the binding's miss answer is known and fails the same narrowing. The
   narrowing half landed in #3773 slice S5.
4. *Stores.* The inferred-return memo entry carries the doubt and replays it onto the call node, and a callee
   inferred per call site binds its parameters with the argument's doubt. Global, constant and class-variable
   stores are left to a later slice of the same issue.

The binding rules, and which of them the engine implements, are in
[`inference-engine.md`](../internal-spec/inference-engine.md) § "This exclusion binds every reader of the
judgment". That text reverses the sentence it carried until this date, "The derivation MUST stop there".

**Why.** Demand-gating assumed that a lost mark costs nothing until the corpus shows a predicate that needs it.
The corpus still shows none, and the issue tracker does: #3760, #3767, #2922, #1177, #3394 and #1299 are each one
spelling of the same loss, and the fixes before them (#313, #1094, #2617, #3054) each added one arm. The cause is that every layer answers "certain" for what
it does not recognise. `OptimisticOrigin.resolve_node` is a `case` with no `else`, and an unlisted node answers
`nil`, which a consumer reads as proof: 29 of 43 value forms passed a marked value on unmarked. `Scope#with_local`
drops the mark and 6 of its 47 call sites re-stamp it. A user method's inferred return carries none. A lost mark
lets a flow rule fold a predicate `nil` can still reach, which is a false positive on correct code. A default
that declines turns a form nobody listed from a wrong verdict into a withheld one. That holds for a reader that
reports; for one that types the program it does not (layer 2).

**Measured, on a prototype of layer 1.** 29 leaking forms became 5. `tool/engine_diag_diff.rb` showed 0 added
and 0 removed rows over 34 survey targets (839 rows), Redmine (1,855 rows) and 11 targets with their generated
`sig/` removed (352 rows), which agrees with the original row's observation that the corpus's optimistic
predicates are direct reads or one binding hop. 1.5% of 1,440 elision verdicts became conservative, and one of
the changed sites is a live guard the unamended engine elides. Mastodon, `rigor sig-gen` output and the coverage
ratchet were not measured; they gate the slice that changes the resolver.

**What it pays for.** Not corpus rows. It closes the issue stream above, and it is a premise of
[ADR-135](135-mutable-value-floor.md): WD12 and I8 require that a guard fact certifies nothing "directly or
through a derived value", which the unamended resolver does not deliver for a derived value.

**Rejected.**

| Alternative | Reason |
| --- | --- |
| Carry the doubt in the type lattice | WD1 keeps the mark a side channel that never participates in subtyping, consistency, normalization or erasure. |
| A blanket doubtful default at stores (every inferred return is doubtful) | It removes closed-world true positives: `def enabled? = true` and `return :off unless enabled?`. |
| Expire the mark at any call | ADR-135 rejected the same rule for content facts. |

**Unchanged neighbours.** The mark stays separate from [ADR-58](58-ivar-field-typing.md)'s declaration-sourced
mark, because the two need opposite rules at a narrowing. Doubt does not cross a declared return
([ADR-131](131-declarations-are-contracts.md)), `rigor sig-gen` output included, and default-propagated doubt
takes a cause of its own that `rigor sig-gen` does not turn into a `nil`.

**Known limits.** These copies through control flow still take the default arm, so a typing reader keeps the
unamended engine's verdict on them (no regression, and no fix of its copy false positive): a `begin` with a
`rescue` or an `ensure` clause, the `rescue` modifier, `case`/`when`, `case`/`in`, `||=` over a copy, and a copy
carried round a loop. A copy guarded by a predicate the narrowing does not analyse keeps its copied cause and
declines the elision as a carrier does; a guarding call is recognised in an arm only when the arm re-reads it by
source.
