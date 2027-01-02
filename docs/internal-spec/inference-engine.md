# Inference Engine

Normative contract for Rigor's type-inference engine ([ADR-4](../adr/4-type-inference-engine.md)): `Rigor::Scope#type_of` and `#evaluate`, `TypingState`, immutable `Scope` / `DiscoveryIndex`, virtual AST nodes, `MethodDispatcher` / `CallLadder`, `OptimisticOrigin` / `CertaintyGate`, and `Environment`. Type-language semantics live in [`docs/type-specification/`](../type-specification/README.md); this document binds the Ruby engine surface.

## Scope

Binds: `Scope#type_of` and `Scope#evaluate` purity/determinism, `TypingState` slot rules, immutable `Scope` / `FactStore` / `DiscoveryIndex` contracts, fail-soft `Dynamic[top]` and `FallbackTracer`, `Rigor::AST::Node`, dispatch/call-ladder boundaries, `OptimisticOrigin` / `CertaintyGate` architectural split, and `Environment` boundaries.

Does **not** bind: internal `Scope` or `DiscoveryIndex` representation, `ExpressionTyper` / `StatementEvaluator` visitor strategies, internal AST heuristics, or the Prism node catalogue.

## `Scope#type_of` and `Scope#evaluate`

- `Rigor::Scope#type_of(node, tracer: nil) -> Rigor::Type` MUST be a pure query:
  - MUST NOT mutate any flow-state field of the receiver scope or objects reachable through it, and MUST NOT cause persistent side effects.
  - Same `(scope, node)` pair MUST return structurally equal `Rigor::Type` under identical `TypingState` ambient inputs.
  - MUST return a `Rigor::Type` per [`internal-type-api.md`](internal-type-api.md) — never `nil`, never raise on unsupported nodes, and never expose Prism objects.
  - Receiver MUST be a `Rigor::Scope`; `node` MUST be a `Prism::Node` or `Rigor::AST::Node`.
- `Rigor::Scope#evaluate(node, tracer: nil) -> [Rigor::Type, Rigor::Scope]` is the pure, scope-threading counterpart. It MUST NOT mutate the receiver scope and falls back to `[type_of(node, tracer:), self]` on unrecognised nodes.

### Fail-soft and `FallbackTracer`

- Unrecognised `Prism::Node` or `Rigor::AST::Node` values MUST return `Type::Combinator.dynamic(Type::Combinator.top)` (`Dynamic[top]`), preserving [`value-lattice.md`](../type-specification/value-lattice.md) algebra and emitting a `FallbackTracer` event if `tracer:` is non-`nil`.
- `tracer:` MUST NOT alter `type_of` or `evaluate` return values and MUST NOT be exposed on `Scope`. When `tracer:` is non-`nil`, any result memo MUST stay off.
- `Rigor::Inference::FallbackTracer` includes `Enumerable` and exposes `record_fallback(event)`, `events` (frozen snapshot), `empty?`, `size`, and `each` with `Rigor::Inference::Fallback` (`node_class`, `location`, `family` `:prism` | `:virtual`, `inner_type`, `origin`).

### `TypingState` Ambient Slots ([ADR-129](../adr/129-type-of-result-memo.md))

All ambient inputs read or modified during `type_of` MUST be declared as `Rigor::TypingState` slots in one of four kinds:

| Kind | Contract |
| --- | --- |
| **Frame** | Installed for a dynamic extent via `State#with`, restored on exit, frozen while installed. Declares `contents: :resource` or `:table` when its container mutates in place, and exactly one of `witness:`, `typing_unreachable: true`, `typing_never_reads: true`, or `memo_shut_while_installed: true`. |
| **Table** | Keyed store whose reads and writes are journaled while a capture is open (`bound` tables key by `equal?` on `[store, key]`). |
| **Resource** | Consumed, rewritten in place, or read as a delta; touching one refuses every open capture. |
| **Memo** | Extensional cache; misses run through `State#memo_miss` / `MemoAudit.key_audit` and refuse open captures if they write any `Table` entry. |

- Per-thread slots holding run-scoped objects MUST be declared `run_scoped: true` and released by `RunScopedSlots.release` in `Runner` / `SigGen` `ensure` blocks (`ObjectSpace::WeakKeyMap` MUST NOT be used as a substitute).

### Advisory Side-Tables and Cause-Taking Constructors

- Advisory side-tables (`dynamic_origins`, `void_origins`, `plugin_typed_calls`, `sequence_doubts`) are identity-keyed on AST nodes, excluded from `Scope#==` and `#hash`, and MUST NOT change inferred types.
- `optimistic_origins` is non-advisory (read back by `OptimisticOrigin` / `CertaintyGate` / `DefReturnTyper`).
- Engine code constructing `Dynamic` MUST use `DynamicOrigin.untyped(cause, scope:, node:)` or `.dynamic(facet, cause, scope:, node:)` (raising `ArgumentError` for causes outside `DynamicOrigin::CAUSES`).

## Immutable `Scope`, `FactStore`, and `DiscoveryIndex`

`Rigor::Scope` instances MUST be `freeze`d on construction. State changes return new scopes:

- `Scope.empty(environment:)`, `#with_local(name, type)` (invalidates facts targeting `name`), `#local(name)` (`Type | nil`), `#fact_store`, `#local_facts(name, bucket: nil)`, `#facts_for(target:, bucket: nil)`, `#with_fact(fact)`, `#environment`.
- `Scope#join(other)`: requires identical `Environment`; keeps locals bound in **both** scopes via `Type::Combinator.union`, drops half-bound locals (`Constant[nil]` injection belongs to `StatementEvaluator`), and intersects `FactStore` facts.
- `Rigor::Analysis::FactStore`: immutable frozen bundle (`FactStore.empty`, `#with_fact` deduplicating structurally equal facts, `#invalidate_target(target, buckets: nil)`, `#join(other)`). `Fact` carries `bucket` (`local_binding`, `captured_local`, `object_content`, `global_storage`, `dynamic_origin`, `relational`), `target`, `predicate`, `payload`, `polarity`, `stability`.

### `DiscoveryIndex` ([ADR-53](../adr/53-scope-discovery-index-separation.md), [ADR-119](../adr/119-discovery-fact-certainty.md), [ADR-137](../adr/137-surface-writes.md))

- Every `Scope` carries a frozen `Rigor::Scope::DiscoveryIndex` populated at seed time via `Scope#with_discovery(index)`. A field belongs in `DiscoveryIndex` **iff no flow transition changes it from its seed**. Excluded from `Scope#==`; inherited whole by nested body scopes.
- Per-table readers on `Scope` (`user_def_for`, `superclass_of`, `includes_of`, `discovered_method?`, `class_ivars_for`, `parameter_envelopes_of`, …) carry ADR-46 dependency instrumentation and MUST remain the only read path.
- Sibling certainty pairs (`DiscoveryIndex::SIBLINGS`) MUST be updated together via `DiscoveryIndex#with` (`ArgumentError` otherwise).
- Order-dependent ancestry readers MUST decline when the owner or walked chain carries `unpositioned_mixins` entries (`"*"` / `"?"` / `:extend_hook`); envelope readers MUST require `ENVELOPE_PROJECT_WIDE`.
- `discovered_surface_writes` fails closed (`[:top]` receiver, `[:every]` name/module, `UNCLASSIFIED` on exception).

## Virtual Nodes (`Rigor::AST`)

Synthetic AST nodes MUST include `Rigor::AST::Node`, be `freeze`d at construction, implement structural `==` / `eql?` / `hash`, compose with `Prism::Node` children, and carry no analyzer state.

- `Rigor::AST::TypeNode.new(type)` accepts a non-`nil` `Rigor::Type`; `Scope#type_of(TypeNode.new(t))` MUST return a `Rigor::Type` structurally equal to `t` with no modification, normalization, or `Dynamic` wrapping.

## Method Dispatch and Call Ladder

Method dispatch MUST NOT live on `Rigor::Type` instances. `Rigor::Inference::MethodDispatcher` is the dispatch boundary:

```ruby
Rigor::Inference::MethodDispatcher.dispatch(
  receiver_type:, method_name:, arg_types:,
  block_type: nil, environment: nil, call_node: nil, scope: nil
) #=> Rigor::Type or nil
```

- `dispatch_site(context)` and `dispatch` MUST produce identical return types and side-table records. External callers MUST leave `CallContext#self_type_override` (`nil`) and `CallContext#public_only` (`false`) at defaults.
- Every dispatch tier conforms to `_DispatchTier` (`try_dispatch(context) -> Rigor::Type | nil` in [`sig/rigor/inference.rbs`](../../sig/rigor/inference.rbs)), where `context` is an immutable `CallContext`. Pure tiers read only `receiver`, `method_name`, and `args`. A `nil` return defers to the next tier; callers (`ExpressionTyper`) own the final fail-soft fallback.
- **Tier precedence (first non-`nil` wins):**
  1. `Type::BoundMethod` backward fold
  2. Precise tiers (constant folding, `ShapeDispatch` on `Tuple`/`HashShape`, file/kernel/block folds, `MetaIntrospection.meta_new`)
  3. Plugin `dynamic_return` contribution ([ADR-2](../adr/2-extension-api.md))
  4. Built-in HKT ([ADR-20](../adr/20-lightweight-hkt.md)) and static-refinement tiers
  5. RBS-backed dispatch (`RbsDispatch`, including inherited allow-listed [ADR-43](../adr/43-rbs-complete-ancestor-resolution.md), core/stdlib [ADR-114](../adr/114-core-stdlib-ancestor-dispatch.md), and included-module ancestors; top-level `include` silences diagnostics without typing calls)
  6. Synthetic-method tier ([ADR-16](../adr/16-macro-expansion.md) Tiers B/C)
  7. Project-patched (`pre_eval:`) tier ([ADR-17](../adr/17-monkey-patch-pre-evaluation.md))
  8. Dependency-source inference tier ([ADR-10](../adr/10-dependency-source-inference.md))
  9. Discovered-method tier ([ADR-24](../adr/24-self-method-call-resolution.md), [ADR-57](../adr/57-self-call-return-adoption.md))
  10. Project-patched ancestor walk (`through_ancestors: true`, stopping before project-defined overrides)
  11. Synthesized-stub-type tier ([ADR-5](../adr/5-robustness-principle.md))
  12. User-class ancestor fallback (`Object` / `Class` retry, declining core/stdlib overrides and uncontested singleton project defs)
  13. Composite-receiver projection retry (`Union` requiring all members; `Difference[base, nil]` stripping `nil`)

### `CallLadder` Boundary ([ADR-116](../adr/116-hot-file-restructuring.md))

- Rung modules (`CallLadder::RUNGS`) expose `try_call(site, typer)`, read call inputs from `site` and scope from `typer.scope` (invariant: `site.scope == typer.scope`), MUST NOT name `ExpressionTyper` or `StatementEvaluator`, MUST NOT capture `TypingState` frames, and MAY invoke `typer` only through `CallLadder::PORT`.
- `DefinerResolution.resolve` returns `Known`, `UNKNOWN`, or `ABSENT` (callers MUST handle all three). `MethodParameterBinder` returns ordered `Hash{Symbol => Type}` (`Dynamic[top]` on missing RBS); `BlockParameterBinder` isolates block effects from post-call scope.

## `OptimisticOrigin`, `CertaintyGate`, and Doubt Marks

Core RBS marks `Hash#[]` / `Array#[]` with `%a{implicitly-returns-nil}` (`OptimisticOrigin`); plugins may return `optimistic_nil_free(type)`. Check rules do not report `nil` on these calls while `rigor sig-gen` restores `nil` for lookup marks.

Every certainty reader (except total `case`) MUST consult `Rigor::Inference::CertaintyGate` with `declines_on:`:

- **Reporting readers** (`flow.always-truthy-condition`, `flow.unreachable-clause`): pass `declines_on: :report` (decline on precise, copied, `DERIVED`, `REPORT_ONLY`, or `ReportDoubt` marks).
- **Typing readers** (`if`/`unless` elision [ADR-101](../adr/101-optimistic-carrier-branch-elision.md), `Narrowing`, value `case`/`when`, `InferredParamGuard`): pass `declines_on: :carrier` (decline only on precise or `COPIED` causes; keep type verdict on `DERIVED`).
- **Withhold-only marks (`ReportDoubt`, `SequenceDoubt`, `DeclarationSourced`, `FalseyEdge`):** These marks track stale/optimistic values ([ADR-58](../adr/58-ivar-field-typing.md), `ReportDoubt`, `SequenceDoubt`, `GuardDoubt`, `TypedOperandDoubt`) and MUST ONLY withhold diagnostics through `CertaintyGate` / `ReportDoubt.declines?` / `DeclarationSourcedGuard`. They MUST NOT alter inferred types (`:inferred_param` is the shared sticky set for [ADR-67](../adr/67-parameter-type-inference.md)). Type-level narrowing and doubt rules are normative in [`control-flow-analysis.md`](../type-specification/control-flow-analysis.md) and [`global-variables.md`](../type-specification/global-variables.md).

### Launder Table (`OptimisticOrigin.resolve`)

Unlisted sub-expressions propagate `DERIVED`; control-flow copies propagate `COPIED`. Only these five forms drop a doubt:

| Row | Form | Doubt dropped | Notes |
| --- | --- | --- | --- |
| L1 | Plain call (not `&.`) on `nil`-miss receiver where `NilClass` + ancestors do not answer | Receiver's | Raises `NoMethodError` on miss. |
| L2 | Conditional predicate (`if`, `unless`, ternary, `case`) | Predicate's | `case` requires precise/copied, `else`, and decided miss arm. |
| L3 | Sequence (statements, parens, `begin`) | All but last | Subject to binder guard. |
| L4 | `def` and `-> { ... }` literal | Body's | Not call blocks or `class`/`module` bodies. |
| L5 | `a \|\| b` where `a` misses to `nil`/`false` | `a`'s | Index/attribute `\|\|=` via Rule O1 (`h[k] \|\|= v`, `o.x \|\|= v`). |

If a dropped part in L2/L3 is a plain local/ivar write, its doubt transfers to that name for resolving the kept part; other doubtful binders fail closed (`DERIVED`).

## Control-Flow, Special Variables, and `StatementEvaluator` Invariants

- **Control-flow edges ([ADR-139](../adr/139-control-flow-edges-from-source-scopes.md), [ADR-138](../adr/138-run-points-and-deferred-entry.md)):** `Scope::FieldPolicy::ROWS` defines per-field fallback/run-point policies; `Inference::ControlFlowEdges` classifies every Prism node kind; `Inference::RaiseSources` supplies `at_raise_edge` scopes to `rescue` clauses and `rescue` modifiers.
- **Scoping & isolation:** `class`, `module`, and `def` bodies evaluate in fresh scopes without mutating outer locals (`LambdaNode` / `lambda` / `define_method` suspend `return` sinks and apply escaping-closure effects). Terminating branches do not join; half-bound locals receive `Constant[nil]`. Loops cap body fixpoints (`BodyFixpoint`, cap 3) with `Dynamic[top]` floors on unfollowed `break`s.
- **Special variables:** `$~` / `$_` (method frame), `$!` / `$@` (rescue frame), `$?` (thread), and core/project globals live in `Scope#globals` with reset/forgetting rules specified in [`global-variables.md`](../type-specification/global-variables.md).
- **Globals across a class body ([#4508](https://github.com/rigortype/rigor/issues/4508)):** A class-like body's fresh scope binds no outer global. `ClassBodyGlobals.past` rebinds the outer scope for each global the body assigns (the body's binding, guard record and `ReportDoubt` marks) or may otherwise change (`Dynamic[top]`, `WITHHELD_MUTATION_FLOOR`). Every other global MUST keep its binding, records and marks.
- **`StatementEvaluator#initialize(on_enter:)`:** invokes `on_enter.(node, scope)` at every `evaluate` entry (threaded across recursive `sub_eval`s).

## `Environment` Boundary

`Rigor::Environment` exposes `class_registry`, `rbs_loader`, `project_patched_methods`, `dependency_source_index`, `synthetic_method_index`, `plugin_registry`, and `hkt_registry`:

- **`ClassRegistry`:** MUST register `Integer`, `Float`, `String`, `Symbol`, `NilClass`, `TrueClass`, `FalseClass`, `Object`, `BasicObject`.
- **`RbsLoader`:** exposes `class_known?`, `class_ordering` (`:equal`, `:subclass`, `:superclass`, `:disjoint`, `:unknown`), `instance_method`, `singleton_method`, `libraries`, `signature_paths`. Unknown libraries and missing paths fail soft.
- **Guarded RBS definition builds (`GuardedDefinitionBuilder`):** tracks active `(side, alias-normalised class)` builds per fiber. Cyclic `singleton(...)` self-type chains raise `RecursiveDefinitionError` (`RBS::DefinitionError`), degrade the class to `Dynamic[top]`, emit `rbs.coverage.definition-build-failed` (never advising `rbs validate`), and continue. Non-cycle `SystemStackError`s remain fatal.
- **`ProjectPatchedMethods` ([ADR-17](../adr/17-monkey-patch-pre-evaluation.md)):** tracks `pre_eval:` defs, aliases, visibilities, `module_function` copies, and mixins, enforcing `#callable?` visibility.
- **`HktRegistry` ([ADR-20](../adr/20-lightweight-hkt.md)):** merges built-in, plugin, and user `.rbs` HKT overlays, draining scan failures across workers as `rbs.coverage.hkt-scan-failed`.

## Determinism, Caching, and Stability

- Caches MUST key on `Scope` **identity** (`equal?`) + `TypingState` ambient inputs, NEVER on `Scope#==` (which excludes `source_path`, `discovery_index`, `lexical_nesting`, block-self/singleton marks, `match_frame`, `declared_refinements`, `construction_facts`, and optimistic marks).
- **Stable within a major version:** `Scope#type_of` / `#evaluate` signatures and purity, `Scope.empty` / `Scope#join` semantics, fail-soft `Dynamic[top]`, `FallbackTracer` / `Fallback` protocol, minimum `ClassRegistry`, `Rigor::AST::Node` / `TypeNode`, and `MethodDispatcher` boundary.
- **Out of stability contract:** exact Prism node coverage, internal `Scope` / `DiscoveryIndex` / `FactStore` layouts, internal dispatch helpers, and `TypingState` slot internals.
