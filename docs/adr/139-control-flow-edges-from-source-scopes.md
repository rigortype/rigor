# ADR-139 — Control-flow edges are built from their source scopes, not from name lists

Status: **Accepted, 2026-12-06.**

Tracked in: #3789.

Grounding:
- Two blind design consults on the control-flow-edge family (2026-12-06, on `ed5af3224`), summarised on #3789: a
  generated edge × storage matrix judged against Ruby 4.0.10, and a run-time prototype of the raise rule and a
  `while`/`until` floor, measured on Rigor's `lib`, yard, mail, net-ssh and tdiary-core. Their numbers are quoted
  as #3789 states them.
- The maintainer ratified the recommended design on 2026-12-06 (#3789).
- #1397 and #1837: a precise join at the rescue entry, built and withdrawn.
- ADR-49 archetype: deliberative. Stakes: high. A floor that drops too much loses a true positive past a `begin`;
  one that keeps too much is a finding on a correct program.

## Context

A control-flow edge is the scope a clause, a loop or block body, or the code after one is entered with. Every
non-local edge builds that scope the same way: it copies the edge's entry scope and patches the names a syntactic
write scan of the body found. The edges are rescue, rescue modifier, ensure, `retry`, the back edges of
`while`/`until`/`for`/`loop do`, block write-back and the `when` arms. None of them reads the scopes that
evaluating the body produced, and none uses `Scope#join` (`lib/rigor/scope.rb`, `#join` and
`#build_joined_scope`), which already has a rule for every field.

The scans are name lists: `ClauseWidening::WRITE_NODES` (`lib/rigor/inference/clause_widening.rb`), the
raise-point table filter in `StatementEvaluator#clause_fact_scope`, `RETRY_KIND_TABLES`, and the block write-back
walk (`CapturedLocals.writes(…, ivars: true)`). Each lists node classes of some storage kinds, so every storage
kind, write spelling and construct outside a list keeps the entry's answer. The issues #3789 covers are cells of that
one gap: on master 57 of the matrix's 168 cells are stale (`spec/fixtures/oracle_rows/edge_matrix.yml`). Class
variables are stale on 15 of the 19 non-control edges, and `for` and `loop do` are stale even for a plain local.

The scan also reports on correct code. A name the body writes once and the clause does not mention keeps its
entry binding through the clause, so `x = nil; begin; x = "s"; work(s); rescue ArgumentError; end; x.upcase`
reports `call.possible-nil-receiver`, which Ruby never reaches.

## Decision

**The criterion: an edge's target is a function of its source scopes over every `Scope` field.** The entry scope
is one source among them. No edge reads a name list. A refinement of the function is kept only when it covers every
source.

The rules:

- **R1.** An edge target is computed from its sources over every field of `Scope`, the field's class deciding how
  (WD1). The entry is only one source.
- **R2. Raise edges (rescue, rescue modifier, ensure) are identity or floor.** A binding survives only when every
  reached source holds the identical object; otherwise it is `Dynamic[top]`. A fact survives on the same identity
  test; otherwise it is dropped. A mark follows its own join rule (#3773's launder table).
- **R3. Back and exit edges are propose and check.** The existing fixpoints and overlays stay as proposers. One
  `closed?(target, sources)` over every field floors whatever the proposal does not cover. `BodyFixpoint` widens
  before its last pass, which makes that pass the check at the same pass count (#1220).
- **R4. Gates** (§ Gates): a field-row table, a node-class edge table, the generated edge matrix, a spec-mode audit,
  a ratchet that keeps name lists out, and the diagnostic, typing-census and allocation A/B on every slice.

### WD1 — One field-row table, shared with ADR-138 G2

`Scope::FieldPolicy::ROWS` (`lib/rigor/scope/field_policy.rb`) holds one row per `Scope` field: its class and its
fail-closed value. ADR-138 G2 asks for a policy row per flow table at a run point; it adds its columns to these
rows rather than keeping a second table.

| Class | Fields | Fail-closed at an edge |
|---|---|---|
| binding | `locals`, `ivars`, `cvars`, `globals` | `Dynamic[top]` |
| fact | `fact_store`, `indexed_narrowings`, `method_chain_narrowings`, `constant_narrowings`, `bot_guard_classes`, `construction_facts`, `struct_fold_safe_locals` | absent |
| mark | `declaration_sourced`, `published_constant_sourced`, `repeated_or_writes`, `optimistic_locals`, `optimistic_ivars`, `local_origins`, `ivar_origins`, `guard_records` | the field's own `Scope#join` rule, folded over the sources |
| frame | `self_type`, `source_path`, `lexical_nesting`, `singleton_class_body`, `opaque_block_self`, `block_self_unknown`, `match_frame`, `declared_refinements` | the entry's |
| side table | `dynamic_origins`, `void_origins`, `plugin_typed_calls`, `optimistic_origins` | shared by reference |
| environment | `environment`, `discovery` | the entry's |

Folding a mark's own join is what drops a withhold mark the entry holds and a pass exit does not (#3778, #2928):
both edges compare types only today.

### WD2 — A raise edge does not join

A precise join at a raise edge is rejected. #1397 built one: a recorder of raise points and a per-name join into
the rescue entry. After four review rounds it still reported on correct code (an inner `ensure` whose re-raise scope
included the normal exit), and #1837 replaced it with today's `Dynamic[top]` rule. The reason generalises. A raise
source set over-approximates in time: it holds scopes no raise starts from. A join turns each spurious source into a
union member, and a union member is a report. So at a raise edge over-approximation must degrade toward `Dynamic`,
which identity-or-floor does. An acceptance test is no safer: with `x = v ? "s" : nil; begin; x = "s"; work(s);
rescue; x.upcase; end` the entry's `"s"?` accepts the body's `"s"`, would be kept, and would report a `nil` that
cannot reach the clause.

A *cover* rule (keep the widest source when it covers the rest) is a later slice, measured on its own.

### WD3 — Raise sources are pre-scopes

A raise source is the scope a may-raise point *starts* from, not the scope after it. In `r = nil; begin; r =
work(s); rescue; r; end` the raise happens before the write, so the post-scope of `r = work(s)` is a scope no raise
leaves. Recording post-scopes is why #1837 fell back to `Dynamic`. With identity-or-floor, extra sources only lose
precision, so every statement's pre-scope plus the entry is sound before ADR-138's run-point predicate lands; that
predicate later removes sources, as precision.

### WD4 — `Kernel#loop` has a back edge

`loop do … end` runs its block again, so it gets a back edge like any repeating block the engine reads as
immediate. Today a capture it rebinds keeps its call-site binding (`block_call_timing.rb`). A block of unknown timing
stays with ADR-138 WD3 and WD5.

## Gates

| | Invariant | Gate |
|---|---|---|
| EG1 | Every `Scope` field has a row (WD1). | `spec/rigor/scope/field_policy_spec.rb` compares the rows with `Scope#initialize`'s parameters; a field without a row fails. From E1 the check also runs when `scope.rb` loads. |
| EG2 | Every Prism node class is straight-line or names its edges. | `Inference::ControlFlowEdges` (`lib/rigor/inference/control_flow_edges.rb`) and `spec/rigor/inference/control_flow_edges_spec.rb`. ADR-138 G1 classifies the same node classes for run points; one enumeration. |
| EG3 | Every (edge, storage) cell is judged against CRuby. | `spec/integration/edge_matrix_spec.rb`: the cells are the cross product of two lists in `spec/fixtures/oracle_rows/edge_matrix.yml`, so a new storage spelling is a column and a new construct a row. A stale cell is pinned `stale(#N)`; a cell whose state or answer moves fails until it is repinned. The control rows must answer every column precisely. |
| EG4 | The fast path equals the definition. | A spec-mode audit: each edge site recomputes its target by the definitional fold over its sources and compares. |
| EG5 | No name list returns. | A ratchet on the write-scan constants this ADR retires. |
| EG6 | A move changes nothing; a behaviour slice changes what it names. | `tool/engine_diag_diff.rb`, `tool/typing_census.rb` and `tool/engine_alloc_ab.rb` per slice. |

## Slices

One pull request each, all tracked in #3789. E0 to E3 land on today's evidence; E4's pass counts decide how far E5
to E7 go.

| Slice | Content |
|---|---|
| E0 | This ADR; the field-row table (EG1) and the node-class edge table (EG2), with no reader; the edge matrix pinned at today's answers (EG3) |
| E1 | The raise-point recorder: the pre-scope of each may-raise point, operand writes, immediate block bodies |
| E2 | Rescue and rescue modifier under R2; `ClauseWidening` and `clause_fact_scope` deleted |
| E3 | Ensure under R2 |
| E4 | `closed?`; `while`/`until` under R3, with pass counts measured |
| E5 | `for`, `loop do` |
| E6 | `retry`; the retry widening stays as a checked proposer |
| E7 | Block write-back as an identity diff |
| E8 | `when` and `in` arms; the deletions no slice kept as a proposer |

## Rejected alternatives

| Alternative | Why not |
|---|---|
| A precise join at raise edges | #1397 (WD2). |
| Raise sources as post-scopes of may-raise statements | The raise happens before the write (WD3). |
| One more storage kind per scan (add `cvars` and `globals` to each name list) | Storage is one axis of three. The write spelling (`h[:k] += v`) and the construct (`for`, `loop do`) are the others, and each list would need all three. |
| An amendment of ADR-138 | ADR-138 decides when a fact dies at a run point; this decides what an edge carries. They share the two tables (WD1, EG2). |

## Consequences

- Positive: the 57 stale cells converge on one rule instead of one fix per issue, and the write scans, the per-kind
  retry tables and the per-name overlays are deleted as their slices land. The prototype of R2 removed two false
  positives of #2064 and the stale global of #1464, and added no diagnostic row on the five corpora it ran.
- Negative: R2 is less precise inside a rescue clause than today's scan for a local the body only narrows, and past
  a `begin` it can silence a true positive (`r = nil; begin; r = fetch; rescue; warn; end; r.x`). In the prototype
  #2493's `buf` reads `Dynamic[top]` in the clause where master reads `String`; E2 adjudicates it.
- Carry-over: state held outside `Scope` (#2798) is outside this rule. Fixpoint convergence (#1260, #2678) is not
  changed by it.

## Relationship to other ADRs

- ADR-138: shares the field-row table (its G2) and the node-class enumeration (its G1). Its run-point predicate
  later narrows the raise sources of WD3.
- ADR-56 and ADR-135: the content join and the mutable-value floor stay; they are proposers here.
- ADR-4: refines how the statement evaluator threads scope across non-local edges.
