# ADR-138 — Where project code may run: one run-point predicate and one deferred-body entry rule

Status: **Accepted, 2026-12-06.**

Tracked in: #3779, #3755, #3752, #3751, #3759, #1282, #3351.

Grounding:
- The design consult recorded on #3779 (2026-12-06, on `05eb80c7a`): a prototype of the mechanism behind
  switchable arms, measured over eleven survey targets and `lib`, and an adversarial fixture set. Its numbers
  are quoted below as the issue states them.
- The maintainer adopted the consult's three recommendations on 2026-12-06 (#3779, the decision comment): this
  ADR rather than an amendment of ADR-135 alone (§ Decision), the interim sole proof (WD4), and the unknown-timing
  slice before the immediate-block catalogue is complete (WD5).
- ADR-49 archetype: deliberative. Stakes: high. Every restore this ADR adds removes a fact a correct program
  relied on, and every restore it omits is a finding on a correct program.

## Context

A flow fact is certain only until code the analysis did not read runs. The engine decides "may such code run
here" in several places that do not agree:

- `GuardRebinding` (`lib/rigor/inference/guard_rebinding.rb`) holds the fullest answer, a scan over a statement's
  calls and the method each resolves to. Only three fact classes subscribe: a narrowed global, a narrowed
  constant, and a class-guarded instance variable. Its module comment declares implicit conversion an accepted
  gap.
- ADR-135 WD12 names the same moment for a content fact with no sole grant, as a list of call kinds: a rowless or
  unresolved call, a call on a callable, a `yield`, a row that runs element code. The list has no conversions
  and no code an operand runs.
- A closure body is entered by three routes with three views: `MatchRebinding.block_entry`, `GuardRebinding`'s
  own entry (which restores guard records only), and `eval_lambda`, which enters a lambda body from the scope
  where the lambda is written.

The open issues in this family are the gaps between those answers, not separate defects:

- #3755 reports four spellings (`*o`, `**o`, `&o`, `"#{o}"`) that run project code and keep an emptiness
  witness. Twelve more fire the same finding: `a, b = o`, `[o].include?(1)`, `case 1 when o`, `"a" + o`,
  `puts o`, `for _x in o`, `[o, o].sort`, `{ o => 1 }`, `case o; in []`, `1 + o`, a call on an unrelated receiver,
  and a holder two hops away. A narrowed global has the same gap at `puts o` and `"#{o}"`.
- #3751 and #3759: a lambda or proc body folds a predicate, or reads a `nil`, from the facts at the point the
  closure was made. #1282: a called closure that rebinds a captured local is not seen by the frame.
- #3752: `Enumerator::Lazy` sits in the non-escaping catalogue (`closure_escape_analyzer.rb`), so a lazy block
  is read as having run before the next statement.

A fix per spelling or per method does not converge: sixteen spellings share one row, and whether project code
runs at `[o].include?(1)` is a property of `o`'s type, not of `include?`.

## Decision

**No new event layer.** The decision "project code may run here" is `GuardRebinding`'s predicate, made total and
conversion-aware, and every fact class that such code can invalidate subscribes to it through one record table.
A body that runs later is entered by one rule.

**The criterion.** A fact survives a program point only if the point is classified, and the classification says
no code that can reach the fact's target runs there. A point nothing classifies is a run point. A restore gives
up certainty and never invents a precise type in its place.

This partially supersedes ADR-135: WD1 below extends WD12's trigger list, WD3 adds the body side to WD2's
captures rule, and slices R6 and R9 take over the local half of its slice S8 without waiting for S4a (WD4).
ADR-135's floor (WD6), its split of a guard fact into a size half and an element half (WD12), and its proofs
stand. So does every trigger WD12 names: a rowless call still ends a content fact with no grant when WD1 reads
the call as `:core`, because a rowless core method may itself write an alias of the binding.

### WD1 — The run-point predicate, closed over operands

`RunPoint.level(node, scope)` answers one of three levels:

| Level | Meaning |
|---|---|
| `:none` | Running the node runs no method: a literal, a read, a local write of such a value. |
| `:core` | Only Ruby core or standard-library code runs, on operands that are all closed. |
| `:foreign` | Project, gem or unresolved code may run. |

It is `GuardRebinding`'s predicate extracted, with three changes:

1. **Total over nodes.** A table classifies every Prism node class: inert leaf, composite whose children
   decide, call, implicit call, definition (runs nothing where it is written), or foreign. A class the table does
   not hold fails the gate (G1) and answers `:foreign` at run time.
2. **Implicit calls desugar.** A node that calls a method its syntax does not spell is read as a selector and an
   operand: interpolation in a String, Symbol, Regexp or xstring (`to_s`), an xstring itself (``Kernel#` ``), a
   splat (`to_a`), a double splat (`to_hash`), a block-pass (`to_proc`), a multiple assignment and a destructuring
   parameter (`|a, b|`, `|(a, b)|`, `->(a, (b, c))`: `to_ary`), a `when` clause (`===`), an `in` pattern
   (`deconstruct`, `deconstruct_keys`, `===`), a range literal (`<=>`), a hash literal key (`hash`, `eql?`), a
   `rescue` match (`===`), `defined?(recv.m)` (`respond_to?`, `respond_to_missing?`), and the compound writes
   and `for` loop `GuardRebinding` reads already. Ruby probes `respond_to?` before `to_a`, `to_hash`, `to_ary`,
   `deconstruct` and `deconstruct_keys`, so each of those desugars to the probe as well.
3. **Operand closure.** `GuardRebinding`'s reading of a call's receiver stands. A core or standard-library
   method on a core or standard-library receiver that the project neither subclasses nor redefines is not foreign
   by its receiver: `$sep.strip`, `$stdout.rewind`, `File.read(path)`, and a call on a core class object such as
   `Array.new` or `File.open`. What this ADR adds is the operands. Such a call is `:core` only when every
   argument, and every element of a container among the receiver and the arguments, is *closed*; any other
   operand makes it `:foreign`. The closed list below bounds the operands whose methods core code may call back.
   It does not bound the receivers a core call may have, so `return unless $out; $out.rewind; $out.puts "x"`
   keeps `$out` narrowed.

   A type is closed when it is:
   - a literal of a core value class; or
   - a nominal of a core value class the project neither subclasses nor redefines; or
   - a container of closed types; or
   - the class object of a core or standard-library class the project does not redefine (`x.is_a?(String)`,
     `Array.new(3, Integer)`).

   A *core value class* is one of `Integer`, `Float`, `Rational`, `Complex`, `String`, `Symbol`, `Regexp`,
   `NilClass`, `TrueClass`, `FalseClass`, and the containers `Array`, `Hash`, `Set` and `Range`. The list is a
   constant of the predicate (R3). A class whose instances hold code is never closed: `Proc`, `Method`,
   `Enumerator` and the rest of `GuardRebinding::CODE_OBJECT_CLASSES`.

   The project *redefines* a class when, by any definer route `UnmodelledUse.project_definer?` reads
   (`lib/rigor/inference/unmodelled_use.rb`), it defines on the class or anywhere in its ancestry (an included or
   prepended module, `Comparable`, `Enumerable`, `Object`, `Kernel` and `BasicObject` included):
   - any method that core already defines there; or
   - a conversion or hook selector that core calls when it is present: `to_str`, `to_ary`, `to_a`, `to_hash`,
     `to_proc`, `coerce`, `deconstruct`, `deconstruct_keys`, `respond_to_missing?`, `method_missing`.

   The first clause is what makes the rule independent of which selector core code calls back. That set cannot
   be listed: `%w[a b].sum("")` calls `String#+`, `3.times {}` calls `Integer#<` and `succ`, `[1].dup` calls
   `initialize_dup`, `{ 1 => 1 }[1.0]` calls `Hash#default`. Every one of them is a method core defines, so a
   project definition of it opens the class. A project `Object#==` or `Kernel#===` opens every class, and
   `a, b = 1`, `[*1]`, `puts 1` and `case 1 when nil` are `:foreign` in that project. A project method under a
   name core does not define and does not call (`Object#try`) redefines nothing.

   A value the frame saw receive a singleton method or an `extend` (`def xs.==`, `xs.extend(M)`) is not closed,
   by the per-object routes of ADR-135 I7. One that received it out of the frame's sight is a limit (§ Limits).

A `runs:` facet on an object-effects row (ADR-135 WD3's "runs element code") may later prove a call on an open
operand `:core`. It adds precision only, and a tripwire oracle checks each row against CRuby.

### WD2 — Exposure is a record kind, and a restore is gradual

A fact that code at a run point can invalidate is *exposed*. Exposure is recorded in `Scope#guard_records`,
beside the three kinds it holds, and restored by the one generalised `Scope#forget_guard_narrowings`:

| Kind | Recorded when | Restored at | Restores to |
|---|---|---|---|
| global, constant, class-guarded ivar | a guard narrows it | `:foreign` | the union with its pre-guard binding, as before |
| `:local` content | a guard puts a content fact on a local with no sole-possession proof | `:foreign`, and a rowless call (ADR-135 WD12) | ADR-135 WD6's floor |
| `:captured` | the frame binds a local that a closure not proven immediate writes | any level but `:none` | `Dynamic[top]` |
| ivar content | a guard puts an emptiness or shape fact on an instance variable | `:foreign` | ADR-135 WD6's floor |

**The gradual-restore rule.** A restore added by this ADR is the gradual floor or `Dynamic[top]`. It is never a
bare nominal and never a `nil | T` union. A precise join is a claim the engine cannot support, and it reports:
`nil | String` reports a possible-`nil` receiver on #3759's own example, and a bare-nominal restore caused the
regression of #3744.

`:captured` restores at `:core` too because a stored block can run from core code: a Hash default proc runs at
`h[1]`. The prototype's arm that revoked closure-written locals at every statement holding any call changed no
row against the classified arm (yard and Redmine), so this kind needs no finer classifier.

The eight existing `GuardRebinding` hook sites and block entry call the generalised restore. One statement-level
backstop sits at the evaluator's after-statement seam for a statement no hook site covers. A local the statement
itself writes keeps the written value: its run points come before the write completes.

### WD3 — One deferred-body entry rule

A *deferred body* is a lambda literal, a stored block, or the block of a call not classified non-escaping. It is
entered through `MatchRebinding.block_entry`, the seam the statement pass and the block-return typing pass
share, and `eval_lambda` stops entering from the scope where the lambda is written. The body's entry scope is:

1. the scope after the closure's own continuation effects (what the body's earlier runs wrote);
2. with every captured local that the frame can write after the closure is made widened to `Dynamic[top]`;
3. with a content fact on a captured local floored (ADR-135 WD6), unless ADR-135 WD11 proves the value frozen;
4. with guard records restored (WD2).

A captured local with no later write keeps its binding fact, so `handler = nil; hook = proc { handler.upcase }`
still reports.

ADR-135 WD2's captures rule says what a capture does to the outer binding's grant, and that stands. It did not
say what the body may read. Item 3 is that half: a read-only capture keeps the outer fact in the frame, and the
body still enters at the floor.

### WD4 — The sole proof for `:local` records is interim and sits behind one seam

A `:local` content record is skipped for a local proven solely possessed. Until ADR-135 S4a's grant exists, the
proof is the existing `ConstructionEscape` scan, asked through one function that S4a's grant replaces. The scan
is flow-insensitive, so it can only fail to prove; a local it does not prove takes the record, which is the
floor ADR-135 WD12 already prescribes.

### WD5 — Unknown-timing blocks enter deferred before the immediate catalogue is complete

A block whose call no catalogue row classifies enters by WD3. Waiting for a complete immediate-block catalogue
would leave #3759 half fixed for no measured gain: on `lib`, 78,686 deferred block entries produced 398
later-write widenings and 3,341 content floors, and no diagnostic changed. Immediate-block rows are precision,
added by the `runs:` slice.

## Gates

| | Invariant | Gate |
|---|---|---|
| G1 | Every node class is classified. | A spec enumerates `Prism::Node`'s subclasses against WD1's table; an unlisted class fails. Amended 2026-12-06: WD1's classification is a column of ADR-139's node table (`Inference::ControlFlowEdges`), one enumeration (§ Amendment 2026-12-06). |
| G2 | Every flow table has a policy. | Each of `Scope`'s flow tables carries a row: keep, restore, floor or reset at a run point and at a deferred entry, with a reason. A table without a row fails. Amended 2026-12-06: the rows are ADR-139's `Scope::FieldPolicy::ROWS`, to which this gate adds its columns (§ Amendment 2026-12-06). |
| G3 | A non-escaping row survives CRuby. | A timing oracle runs each catalogue row under CRuby and asserts its block ran before the call returned. It would have caught #3752 and #1311. |
| G4 | The family's answers are pinned before they move. | The run-point matrix (`spec/integration/run_point_matrix_spec.rb`): fact class by spelling, closure shapes and positive controls, each run under CRuby and the engine; a wrong answer is `stale(#N)`, a control must report. |
| G5 | A move changes nothing; a behaviour slice changes only what it names. | `tool/engine_diag_diff.rb` over the survey corpus and `lib`, and the allocation A/B, per slice (ADR-135 I10). |

## Limits

These are axioms of the model. Each is stated, none is checked, and none is a deviation with an issue:

- an instance variable's binding narrowing across a call on a foreign receiver. A union restore there added 3
  false positives on Redmine over 2,180 resets and removed none;
- method-chain and indexed narrowings;
- a closure invoked before the later write: WD3 item 2 withholds a true positive there;
- a Hash default proc, for every record kind except `:captured`;
- a core-typed value that is really an instance of a gem subclass, or that received a singleton method or an
  `extend` where the frame did not see it;
- threads, signals, finalizers, `TracePoint`, autoload, `const_missing` and definition hooks;
- operand order within one statement (#3683), and the kept key set (#3646, ADR-135 WD6).

## Slices

One pull request per slice; all are tracked in #3779.

| Slice | Content | Closes | Depends on |
|---|---|---|---|
| R0 | This ADR; the run-point matrix (G4) at the answers of the day it is pinned | | |
| R1 | `Enumerator::Lazy` rows; the timing oracle (G3) | #3752 | |
| R2a | WD3 for lambda literals and stored blocks; `eval_lambda` enters after its effects; the frame capture index | #3751, #3759 | R0 |
| R2b | WD3 for unknown-timing blocks (WD5) | the rest of #3759 | R2a |
| R2c | Instance-variable reset on deferred entry, with its own diff | | R2a |
| R3 | Neutral extraction of the predicate; G1; G2 | | R0 |
| R4 | Operand closure and implicit-call desugaring for the existing subscribers. Also reclassifies the node classes R3's column files as running nothing although they run a method: `XStringNode` (filed `inert`), `GlobalVariableOperatorWriteNode`, `ConstantOperatorWriteNode`, `ConstantPathOperatorWriteNode`, `CallTargetNode`, `IndexTargetNode`, a `DefNode` with a receiver, `MatchPredicateNode` and `MatchRequiredNode` (review of #4030) | the implicit-conversion gap | R3 |
| R5 | `:captured` records | #1282 | R2a |
| R6 | `:local` content records, with WD4's seam | #3755, the local half of #3351 | R4 |
| R7 | ivar content records | | R6 |
| R8 | The `runs:` facet with its tripwire oracle; immediate-block rows | precision only | R4 |
| R9 | Seam deletions: `DEFERRED_BLOCK_CALLS`, the local half of `DeferredMutation` (ADR-135 I13) | | R6 |

## Rejected alternatives

| Alternative | Why not |
|---|---|
| A new event layer between the evaluator and the facts | The predicate and its eight hook sites exist. The family is missing subscribers and operand closure, not a mechanism. |
| A per-method facet for "runs project code" as the primary rule (#3744's per-mutator facet, #3755's suggested fix) | It asks the question per method, and the answer is a property of the operand's type. Sixteen spellings fire #3755's row. The facet survives as precision only (WD1). |
| A precise restore (`nil \| T`, or the bare nominal) | It reports possible-`nil` on #3759's own example, and a bare nominal regressed #3744. |
| Resetting an instance variable's binding narrowing at every foreign call | 3 false positives added on Redmine, 0 rows removed, 2,180 resets. Recorded as a limit. |
| A statement-level hook as the only restore site | The strongest arm set removed 8 rows over the eleven targets, all from statement granularity (6 in yard on another family's false positives, 2 in Redmine, one a plausible true positive). The hook sites keep expression granularity; the statement hook is a backstop. |
| Amending ADR-135 in place | The predicate, the entry rule and the non-content record kinds are not content-fact decisions. ADR-135 keeps its floor and proofs; this ADR owns where they are asked. |
| Holding R6 until ADR-135 S4a's grant | The interim proof errs only toward the present behaviour (WD4). |
| Holding R2b until the immediate-block catalogue is complete | 0 rows changed over 78,686 entries on `lib` (WD5). |

## Consequences

Measured on the prototype, with baselines removed (11 survey targets, 4,881 diagnostics):

- 0 rows added, by the strongest arm set and by the recommended one. Under the recommended set: `lib` 1 to 1, Redmine 1,855 to 1,855, yard 101 to 96.
  The yard rows are statement-granularity artefacts and are not counted as wins.
- Redmine typing census: 4,499 pairs, 0 lost, 0 gained.
- Wall time, single runs at load 8 to 11: 187.8 s to 193.2 s over the eleven targets. Each slice repeats this
  under the A/B protocol (G5).

Positive: the implicit-conversion gap in the binding spec closes for every subscriber at once; a new fact class
subscribes by adding a record kind and a G2 row; R9 deletes `DEFERRED_BLOCK_CALLS`, a third block-timing table,
and the local half of `DeferredMutation`.

Negative: a true positive is withheld where a closure runs before the later write (§ Limits); a content fact on
a captured local is floored inside every deferred body, read-only captures included; the predicate is asked at
more statements, at the wall-time cost above.

Binding-spec text moves with each behaviour slice, not with this ADR: `control-flow-analysis.md` § "Fact
stability and mutation" (the run point, the record kinds, the restore rule), § "Guards on globals and constants"
(operand closure; the implicit-conversion gap is deleted), § "Mutations a call site does not spell" (WD12's
clause), § "Closure captures" (WD3) and § "Block call timing" (`Enumerator::Lazy`, G3);
`inference-engine.md` (the `LambdaNode` handler and the predicate's contract); `effect-summaries.md` (the Lazy
rows).

## Relationship to other ADRs

- **[ADR-135](135-mutable-value-floor.md)** — this ADR partially supersedes ADR-135: WD12's list of statements
  that can run unmodelled code is extended by WD1's `:foreign` level and loses no trigger, WD2's captures rule
  gains WD3's body side, and the local half of slice S8 is R6 and R9 here. #3124 is a slot, not a local, and
  stays with ADR-135 S6.
- **[ADR-101](101-optimistic-carrier-branch-elision.md)** — the element half of a restored content fact keeps
  ADR-101's optimistic mark, as ADR-135 WD12 says.
- **[ADR-56](56-block-captured-local-mutation.md)** — its floor of a capture in the frame stands; WD3 item 3
  applies a floor inside the body as well.

## Amendment 2026-12-06 — G1 and G2 share ADR-139's tables

ADR-139 landed its node table and field-row table first (its slice E0, #3789). G1's run-point classification is a
column of `Inference::ControlFlowEdges` (`lib/rigor/inference/control_flow_edges.rb`), and G2's keep, restore, floor
and reset columns are added to `Scope::FieldPolicy::ROWS` (`lib/rigor/scope/field_policy.rb`), rather than each ADR
keeping a table of its own. R3 adds the columns and extends the two specs that check the tables are total.
