# Inference Engine

This document specifies the normative contract for Rigor's type-inference engine: `Rigor::Scope#type_of(node)`, the immutable-`Scope` discipline, fail-soft `Dynamic[top]`, dispatch, narrowing, and environment-loading boundaries. It is the engine-side counterpart of [`docs/type-specification/`](../type-specification/) and [`internal-type-api.md`](internal-type-api.md). When [`docs/adr/4-type-inference-engine.md`](../adr/4-type-inference-engine.md) disagrees with this document on observable Ruby behaviour, this document binds.

## Scope

This document binds:

- The shape, purity, and stability of `Rigor::Scope#type_of(node)`.
- The immutable-`Scope` discipline and `DiscoveryIndex` contracts.
- The fail-soft policy for unrecognised AST and virtual nodes.
- Environment-loading boundaries (what surface MUST be available vs what MAY change).
- The optimistic-read mark (`OptimisticOrigin`) and the forms, bindings, and stores that carry it.

This document does **not** bind:

- Internal data structures of `Rigor::Scope` (provided the public surface and observable immutability hold).
- The visitor or pattern-match strategy inside `Rigor::Inference::ExpressionTyper`.
- The full catalogue of Prism nodes recognised (informational, tracked in [ADR-4](../adr/4-type-inference-engine.md)), except for `OptimisticOrigin`'s total resolver.

## The `Scope#type_of(node)` Contract

`Rigor::Scope#type_of(node)` MUST be a pure query:

- It MUST NOT mutate any flow-state field of the receiver scope (`locals`, `ivars`, `cvars`, `globals`, `fact_store`, `self_type`, narrowing maps) or any object reachable through them, and MUST NOT cause persistent state changes elsewhere in the analyzer.
- The same `(scope, node)` pair MUST produce structurally equal `Rigor::Type` results across calls within a single run under the same ambient inputs (per thread unless noted):
  - the user-method recursion guard, its [ADR-55](../adr/55-recursive-return-precision.md) fixpoint summaries, unroll fuel, and transient-event log;
  - installed `return`, provisional-return, `next`, `break`, `break`-value, and `retry` sinks;
  - call-site yield-value and forwarded-argument frames;
  - the threaded-block-body flag and reflective-ivar repeating depth;
  - an active key-presence guard walk;
  - `optimistic_origins` (reached through `Scope`, read back into types);
  - the typer's own threaded `@operand_types` table (instance state).
- The typer's `tracer:` is **not** an input: it records events and MUST NOT change the result (§ [Fallback Tracer](#fallback-tracer)), so any cache skipping computation MUST stay off while a tracer is attached.
- A cache keyed on scope identity and node MUST account for every ambient input. `LoopValueRecord` and the inject-accumulator record key on ADR-55 summary generation ([#2767](https://github.com/rigortype/rigor/issues/2767)) but not installed frames ([#2842](https://github.com/rigortype/rigor/issues/2842)).
- The query MUST return a `Rigor::Type` per [`internal-type-api.md`](internal-type-api.md) — never `nil`, never raise on unsupported nodes, and never expose Prism objects.
- The receiver MUST be a `Rigor::Scope` instance (no raw Hash/Array). `node` MUST be a `Prism::Node` or `Rigor::AST::Node` (§ [Virtual Nodes](#virtual-nodes)); unrecognised concrete classes MUST follow the fail-soft policy.

### `TypingState` Slots and Memo Audit ([ADR-129](../adr/129-type-of-result-memo.md))

ADR-129 WD1 declares ambient inputs as slots of `Rigor::TypingState` in one of four kinds:

| Kind | Semantics | Examples & Notes |
| --- | --- | --- |
| **Frame** | Installed for a dynamic extent via `State#with`, restored on exit, frozen while installed. | Declares `contents: :resource` when its container is mutated in place (jump sinks, retry frames, key-presence walk; each mutation is a Resource touch), or `contents: :table` when its container is a bound Table store (self-call recorder). May hold extensional `memos:` (no touch). |
| **Table** | Keyed store whose reads and writes are journaled while a capture is open. `bound` tables key on `[store, key]` compared by `equal?`. | The four `Scope` side-tables (reads/writes go through `Scope` only; handing a store to a new body scope is not an entry read), `effects_calls`, `self_call_misses`, `dependency_reads`, `LoopValueRecord` (`WeakKeyMapEntries`), return memo (`computed:`). |
| **Resource** | Consumed, rewritten in place, or read as a delta. Touching one refuses every open capture. | Effects per-file root, `dependency_reads` suspension count, capture stack (id-determined Resource), `Plugin::IoBoundary.attribute` / `Analysis::RunDisclosureCredit.attribute` ([#2814](https://github.com/rigortype/rigor/issues/2814): touches both calling and installing fibers). |
| **Memo** | Extensional cache; each slot declares its `MemoAudit.check` labels (`audit:`). | Pinned by `spec/rigor/typing_state_memo_audit_spec.rb`. Misses run through `State#memo_miss` / `MemoAudit.key_audit`. |

Additional `TypingState` contracts:

- **G1′ Frame declarations (ADR-129 WD5):** Every Frame MUST declare exactly one of: `witness:` (fixture under `spec/fixtures/typing_state_witnesses/`), `typing_unreachable: true`, `typing_never_reads: true`, or `memo_shut_while_installed: true`. With `RIGOR_MEMO_AUDIT` on, `ExpressionTyper#type_of` asserts the last three as `MemoAudit::Mismatch` on `TypingState::FrameAudit` (off: one `MemoAudit.enabled?` call per `type_of`).
- **Capture & Replay:** Each Table declares an entry protocol (`entries:`, default `TypingState::StoreEntries`). `State#slices` splits records into a read slice (reads before the computation's write; read-through `ABSENT` carries the written value) and a write slice; `State#stale_read` finds the first read whose table no longer holds what it observed by identity; `State#open_priors` records each entry's first replaced value; `State#replay` journals writes. `Scope#with_isolated_side_tables` copies all four stores without logging (used only by `KeyPresenceGuard` behind a Memo outside captures).
- **Miss & Carry audits:** `State#memo_miss` refuses every open capture if the miss wrote any Table entry (`LoopValueRecord.miss` refuses only if it filled its own table and wrote another). Under `MemoAudit.key_audit`, a Frame read during a miss that is not carried by its key (`State#key_frame` / `#key_state_id`), not self-installed, not forced at entry, and not a named known gap records `MemoAudit::KeyMismatch`. Under ADR-46 recording, `MemoAudit.check` records `MemoAudit::CarryMismatch` if recomputation files a dependency read omitted on hit ([`cache.md`](cache.md) § "Carrying caches").
- **State IDs:** Every install takes a fresh per-thread state id restored on exit (unless an id-determined Resource was rewritten). `TypingState::ElideId#elide_id` (enabled by `RIGOR_TYPE_OF_SHADOW_ELIDE=1`) leaves the id unchanged when re-installing an `equal?` value.
- **Closure, Shadow, Fault, and Reachability Gates:**
  - `spec/rigor/typing_state_closure_spec.rb` (G3): deny-by-default for non-`TypingState` per-thread/module/weak-map state (allow-lists `TypingState`, process counters/switches, pure process-wide memos, and declared Resource output sinks).
  - `Rigor::TypeOfMemo`: `RIGOR_TYPE_OF_SHADOW=1` shadows non-leaf `ExpressionTyper#type_of` (without `@tracer` or `@operand_types`), compares production output, live tables, and Resource touches; `TypeOfMemo.enable!(serve: true)` serves hits in specs/audits (never in CLI), pinned by `spec/rigor/type_of_memo_faults_spec.rb` (G1′).
  - `spec/rigor/typing_state_reachability_spec.rb` (G4): any unfrozen object reachable from `Scope`, `Environment`, or slot values during `ExpressionTyper#type_of` MUST be a `TypingState.store_field` Table container, held by a Memo/Resource (`TypingState.memo_field` or `memos:`), or in the shrinking ratchet.

### Side-Tables and Cause-Taking Constructors

- **Advisory side-tables** (`dynamic_origins` per [ADR-75](../adr/75-dynamic-provenance.md)/[ADR-82](../adr/82-dynamic-provenance-wiring.md), `void_origins` per [ADR-100](../adr/100-static-diagnostic-family-and-void-origins.md), `plugin_typed_calls` per [#653](https://github.com/rigortype/rigor/issues/653)): identity-keyed on AST nodes, written in place by `ExpressionTyper` and `MethodDispatcher` (`dynamic_origins`/`void_origins` last-write-wins; `plugin_typed_calls` set-only), excluded from `Scope#==` and `Scope#hash`, and never read back into a type (`dynamic_origins` is copied onto derived nodes via `inherit_receiver_origin` / `rhs_origin` and read by `Effects::Collector.record_call`, without deciding types). Only `dynamic_origins` is handed to `def`/class/callee body scopes; `ScopeIndexer::CensusScope.census_body_scope` shares all four tables.
- **`optimistic_origins`** (`OptimisticOrigin` marks): threaded identically within a body, but **not** advisory — read back by `ExpressionTyper#widen_optimistic_predicate_constant`, `OptimisticOrigin.resolve` / `.miss_answer`, branch elision, `&&`/`||`, and `DefReturnTyper`.
- **Cause-taking constructors** ([#3553](https://github.com/rigortype/rigor/issues/3553)): new engine code building a `Dynamic` MUST use `DynamicOrigin.untyped(cause, scope:, node:)` or `.dynamic(facet, cause, scope:, node:)` (raising `ArgumentError` on causes outside `DynamicOrigin::CAUSES`). `spec/rigor/inference/uncaused_dynamic_constructors_spec.rb` pins remaining direct combinator calls to the shrinking `spec/fixtures/uncaused_dynamic_constructors.yml`. `withheld_mutation_floor` (`withheld` tractability), `untracked_loop_exit` (`engine_gap`, the floor past a loop whose `break` scope does not say what a name holds) and `rigor coverage --protection`'s `unattributed` fields remain experimental.

## Immutable Scope Discipline

`Rigor::Scope` instances MUST be immutable (`freeze`d on construction). State changes MUST return new scopes via explicit transitions:

- `Rigor::Scope.empty(environment:)` — empty locals and `FactStore`, attached to `Rigor::Environment`.
- `Rigor::Scope#with_local(name, type)` — rebinds `name`, invalidating facts targeting `name`.
- `Rigor::Scope#local(name)` — returns bound `Rigor::Type` or `nil`.
- `Rigor::Scope#fact_store` — returns immutable `Rigor::Analysis::FactStore`.
- `Rigor::Scope#local_facts(name, bucket: nil)` / `#facts_for(target:, bucket: nil)` — query facts without exposing bucket storage.
- `Rigor::Scope#with_fact(fact)` — returns new scope with `fact` added.
- `Rigor::Scope#join(other)` — requires same `Environment`; keeps names bound in **both** scopes with `Type::Combinator.union(self.local(name), other.local(name))`; drops half-bound names (nil-injection is `StatementEvaluator`'s job); intersects `FactStore` facts.
- `Rigor::Scope#environment` — returns the same `Rigor::Environment` instance.

### `FactStore`

`Rigor::Analysis::FactStore` is the immutable fact bundle carried by each `Scope`:

- `FactStore.empty` returns an empty frozen store; `FactStore::Target.local(name)` identifies a local target.
- `FactStore::Fact` carries `bucket`, `target`, `predicate`, `payload`, `polarity`, and `stability`. Recognised buckets: `local_binding`, `captured_local`, `object_content`, `global_storage`, `dynamic_origin`, `relational`.
- `FactStore#with_fact(fact)` deduplicates structurally equal facts; `#invalidate_target(target, buckets: nil)` removes facts mentioning `target` (optionally scoped to `buckets:`); `#join(other)` retains structurally equal facts present in both.

### `DiscoveryIndex` (ADR-53 Track A)

Every `Scope` carries a single immutable `Rigor::Scope::DiscoveryIndex` (frozen `Data`), populated at seed time. A field belongs in `DiscoveryIndex` **iff no flow transition ever changes it from its seed** ([ADR-53](../adr/53-scope-discovery-index-separation.md)).

- **Immutability & Propagation:** Derived via `DiscoveryIndex#with`; every flow transition (`with_local`, `with_fact`, `join`, ...) carries it by reference; excluded from `Scope#==`. `Scope` exposes per-table readers (`user_def_for`, `superclass_of`, `includes_of`, `discovered_method?`, `data_member_layout`, `class_ivars_for`, ...) carrying ADR-46 dependency instrumentation, which MUST remain the only read path. `Scope#with_discovery(index)` is the sole seeding transition; nested body scopes inherit the parent's index whole.
- **Seed Paths** ([#1614](https://github.com/rigortype/rigor/issues/1614)): `Runner#project_scope_seed_tables` is the reference seed. `Protection::DiscoverySeed` and `ParameterInferenceCollector` MUST build through `Inference::ProjectSeedTables`. Runner-only tables (`run_generation`, `constant_sources`, `param_inferred_types`) MUST be listed in `ProjectSeedTables::NOT_SEEDED` with reasons. `spec/rigor/inference/project_seed_tables_spec.rb` pins parity. `rigor sig-gen` ([#2300](https://github.com/rigortype/rigor/issues/2300)) indexes every file over `ProjectSeedTables` (`SigGen::Generator#project_tables`), keeping `data_member_layouts` and `struct_member_layouts` per-file (`Generator::PER_FILE_TABLES`).
- **Return-Memo Generation & Frame** ([ADR-84](../adr/84-cross-file-return-memo-scoping.md) WD2, [#720](https://github.com/rigortype/rigor/issues/720), [#1125](https://github.com/rigortype/rigor/issues/1125), [#2773](https://github.com/rigortype/rigor/pull/2773)):
  - Multi-file runs (`Runner#run_analysis`, `SigGen::Generator#run`) mint one `run_generation` token per run, seed it on every file's base scope, and release the bucket at run end.
  - `SigGen::Generator` also sets `signed_returns` ([#4247](https://github.com/rigortype/rigor/issues/4247)). A call of a callee the run signs then types as the callee's return with every parameter unknown, when the fold of the call's own arguments does not accept that return: `rigor check` reads the written declaration there. A callee that gets no signature (top-level, private by default, `untyped`) still folds, and so does one a project class overrides, for the overridable-method gate to decline. No other run sets it.
  - The user-method return memo keys on receiver, argument types, `:self` fold grant, and yield type (or ADR-84 WD3 store gate). `ExpressionTyper.with_call_site_frame` installs yield value and forwarded arguments (even when `nil`), resets reflective-ivar repeat depth to 0, and restores all three on exit. Exception: block-body threading suppression is neither keyed nor reset ([#2782](https://github.com/rigortype/rigor/issues/2782)) so folds stop one level down without exponential re-walks.
- **Run-Scoped Thread Slots** ([#2412](https://github.com/rigortype/rigor/issues/2412), [#2399](https://github.com/rigortype/rigor/issues/2399)): per-thread memos holding run-scoped objects MUST be `TypingState` slots declared `run_scoped: true` and released by `RunScopedSlots.release` in `ensure` of `Runner#run`, `Runner#evaluate_return_types`, and `SigGen::Generator#run`. `spec/rigor/run_scoped_slots_spec.rb` pins all non-`TypingState` per-thread keys. `ObjectSpace::WeakKeyMap` MUST NOT be used as a substitute (it retains values strongly).

#### Core `DiscoveryIndex` Tables

| Table(s) | Purpose & Key Notes |
| --- | --- |
| `declared_types` | Identity-keyed `Hash[Prism::Node, Type]` for declaration-position overrides. |
| `class_ivars`, `class_cvars` | Class-wide ivar/cvar seeds (Slice 7 phases 2 & 6). |
| `program_globals`, `program_global_seeds` | File-wide global writes and built-in-joined seeds ([#1362](https://github.com/rigortype/rigor/issues/1362)). |
| `discovered_classes`, `discovered_class_sources` | Discovered classes/modules and their declaring files (seeded on every run). |
| `in_source_constants`, `constant_sources`, `published_constant_names`, `local_constant_names` | Cross-file constant values, `#644` attribution (ADR-46 recording runs only), and truthiness withholding sets. |
| `discovered_methods`, `discovered_def_nodes`, `discovered_singleton_def_nodes`, `discovered_def_sources`, `discovered_singleton_def_sources`, `discovered_def_nestings` | Instance/singleton method existence, AST def nodes, source locations, and recorded `Module.nesting` chains. |
| `discovered_method_visibilities`, `discovered_deferred_ranges` | Instance and `[:singleton, name]` visibilities; deferred-range rows. |
| `discovered_parameter_envelopes` | Positional arity envelopes and surface marks ([#992](https://github.com/rigortype/rigor/issues/992)). |
| `discovered_superclasses`, `discovered_includes`, `discovered_prepends`, `discovered_extends`, `unpositioned_mixins` | Ancestry edges (`includes_of` in search order [#1173](https://github.com/rigortype/rigor/issues/1173); `prepends` [#1123](https://github.com/rigortype/rigor/issues/1123); `extends` [#898](https://github.com/rigortype/rigor/issues/898)/[#915](https://github.com/rigortype/rigor/issues/915)) and unpositioned mixin flags (ADR-119 WD7). |
| `discovered_global_write_census` | `Inference::GlobalWriteCensus` ([#1367](https://github.com/rigortype/rigor/issues/1367)): `alias` globals, `write`/`to_str`/`to_int`/`method_missing`/`respond_to_missing?`/`respond_to?`/computed definitions (apart in `refine`), top-level mixins; fail-closed on unreadable nodes. |
| `discovered_surface_writes` | ADR-137 S1 `{file => [Scope::SurfaceWrite]}` rows. |
| `data_member_layouts`, `struct_member_layouts` | `Data.define` / `Struct.new` member layouts. |
| `param_inferred_types`, `run_generation`, `signed_returns` | ADR-67 parameter inference table; ADR-84 run token; which callees a `sig-gen` run signs. |

#### Siblings and Certainty (ADR-119 WD1, WD3; [#1562](https://github.com/rigortype/rigor/pull/1562))

- Six sibling members (`possible_discovered_methods`, `possible_discovered_deferred_ranges`, `contested_discovered_def_nodes`, `contested_discovered_singleton_def_nodes`, `contested_discovered_method_visibilities`, `contested_discovered_parameter_envelopes`) pair with their base members in `DiscoveryIndex::SIBLINGS`.
- `DiscoveryIndex#with` MUST accept a pair only together (`ArgumentError` otherwise). `DiscoveryIndex.compact_pairs` drops a pair only when both halves are empty. `spec/rigor/scope/discovery_sibling_pairing_spec.rb` pins all copy paths.
- Fold rules: `possible_discovered_methods` folds per name/side as `P' = (P − C_f) ∪ (P_f − C)` (`C = member − P`); def-node, singleton def-node, and visibility contests follow the winning file; envelopes and deferred ranges union.
- **`ScopeIndexer::Certainty.possible_nodes`**:
  - *Certain:* top-level statements; bodies of certain `class`/`module`/`class << self`, certain meta-new constant writes/factory calls; `begin` without `rescue` (body + `ensure`); receiver/arguments of a certain call (`private def x`).
  - *Possible:* `if`/`unless`/`case` branches/modifiers, loops, RHS of `&&`/`||`, other blocks/lambdas, `BEGIN`/`END`, rescue modifiers, whole `begin` with `rescue`.
  - A later non-`def` definer (`attr_*`, literal `define_method`, `alias_method`, `alias`, or singleton `remove_method`/`undef_method`/`class_eval`/`send`/`define_singleton_method`) contests the slot (`contested_discovered_def_nodes` / `contested_discovered_singleton_def_nodes`) while keeping the `def` ([#1989](https://github.com/rigortype/rigor/issues/1989), [#1936](https://github.com/rigortype/rigor/issues/1936), [#2006](https://github.com/rigortype/rigor/issues/2006)).
  - Visibility slots contest on possible writers, `define_method`/`alias` replacements (`[:replaced, x]` mark prevents later-file clearing, [#2013](https://github.com/rigortype/rigor/issues/2013)), or uncertain bare toggles (`begin private end`, `(private)`, conditional/block toggle).
  - Files reached only via `require_relative` outside configured `paths:` ([#2021](https://github.com/rigortype/rigor/issues/2021)) use `Certainty.every_contribution`, fold last, and skip already-written slots (`without_written_slots`).

#### `unpositioned_mixins` (ADR-119 WD7)

`{class_or_module => {include: [names], extend: [names], bound: [segments]}}` flags mixin edges whose order the tables cannot vouch for:

- **Listed when:** mixin written anywhere except as a direct statement of the class's body or `class << self` body in a direct declaration (inside `def`, block, conditional, receiver form `Base.include(M)` / `Base.prepend(M)` / `Base.send(:include, M)` [#1722](https://github.com/rigortype/rigor/issues/1722), or named alongside an unnameable arg). `self.include`/`prepend`/`extend` and receiverless/`self.` `send`/`public_send`/`__send__` with `:include`/`:prepend`/`:extend` map to the bare call ([#2995](https://github.com/rigortype/rigor/issues/2995)).
- **Wildcard `"*"` (unknown order) and `"?"` (unknown module):**
  - Unrecordable calls (`include helper`, `include(*MODS)`, `singleton_class.include M`, hook-parameter `base.extend M` / `base.include M`, `*_eval`/`*_exec` blocks with mixin calls) list `"*"` on the reshaped side; non-constant args and hook-parameter instance mixins list `"?"` beside `"*"` ([#2991](https://github.com/rigortype/rigor/issues/2991), [#2994](https://github.com/rigortype/rigor/issues/2994)).
  - Computed `send`/`public_send`/`__send__` with >= 1 further arg in class/module/`class << self`/`def self.` bodies lists `"*"` and `"?"` on reachable sides, unless a scope-local or single-assigned literal Array (`[:before_save].each` / `KINDS = ...`, [#3006](https://github.com/rigortype/rigor/issues/3006), [#3024](https://github.com/rigortype/rigor/issues/3024)) or non-mixin interpolation rules out mixin names.
  - Constant-bound `include HELPER` / `include(*MODS)` ([#3582](https://github.com/rigortype/rigor/issues/3582), [#3583](https://github.com/rigortype/rigor/issues/3583)) resolves in-body single-write non-rooted constant bindings, recording first segments on `:bound`; project fold promotes any `:bound` segment declared below top level to `"*"` + `"?"` on `:include`.
- **Consumer obligations:**
  - Order-dependent readers decline when the owner or any walked ancestor lists anything on the read side. Listed `ActiveSupport::Concern`s taint includers transitively.
  - `ResolutionChain::Builder` adds `:extend_hook` (`"*"`, plus `"?"` if module's `:include` has `"?"`) on the instance chain when an extended project module lists `"*"` on `:include` and defines `self.extended`/`extend_object` or instance `included`/`append_features`/`prepended`/`prepend_features`/`inherited` ([#1730](https://github.com/rigortype/rigor/issues/1730)). `:extend_hook` makes `settle(unknown_for:)` return `:unknown` and `wildcard_mixin?` true, without falling back to master order. Singleton hook edges stay untainted ([#1592](https://github.com/rigortype/rigor/issues/1592)).
  - Extends walk descends only into provably once-per-`self` literal iterator blocks (`tap`/`then` on literals, non-empty literal Array/Hash/Range iterators, positive Integer `times`/`upto`/`downto`).
  - Deliberately unlisted: computed `send(m, B)`, calls on other objects (`obj.extend`), and top-level `include Foo` (consumers MUST NOT trust order past `Object`).

#### `attr_*`, `Forwardable`, Visibility, and `module_function`

- **`attr_*` (`ScopeIndexer#attr_macro`, [#2097](https://github.com/rigortype/rigor/issues/2097)):** Receiverless, `self.`, or `send`/`public_send`/`__send__` with literal Symbol/String names records members in `discovered_methods`, `discovered_method_visibilities`, def-node supersession, and (for writers) `class_ivars` ([#541](https://github.com/rigortype/rigor/issues/541)).
- **`Forwardable` (`Source::ForwardableDelegators`, [#2793](https://github.com/rigortype/rigor/issues/2793)):** `def_instance_delegator(s)`, `instance_delegate`, `def_single_*`, `single_delegate`, and `def_delegator(s)` / `delegate` (single-hash form without `to:`; singleton if preceded by `extend SingleForwardable` without `extend Forwardable`, or in `class << self`) record `OPAQUE` envelopes; computed names or splats hiding the accessor record `ENVELOPE_OPEN_NAMES_MARK`. Instance-side literal names supersede earlier `def`s.
- **Method Visibility (`discovered_method_visibilities`, [#1911](https://github.com/rigortype/rigor/issues/1911), [#1819](https://github.com/rigortype/rigor/issues/1819), [#1633](https://github.com/rigortype/rigor/issues/1633), [#1984](https://github.com/rigortype/rigor/issues/1984)):**
  - Starts `public` per class body per file; bare `private`/`protected`/`public`/`module_function` (receiverless, `self.`, or literal `send`/`__send__`) sets running default; inline `private def x` / `private attr_accessor :x` and literal symbol/array forms set only named slots; splats contest prior slots and make the default uncertain.
  - Singleton side (`[:singleton, name]`): `def self.x` and `def K.x` (in `K`) are always `public`; `class << self` and `singleton_class.*_eval`/`*_exec` walk like instance bodies; `private_class_method` / `public_class_method` set no default; `K.public_class_method(:x)` records on `constant_receiver_candidates`; non-literal args or `K.singleton_class` calls contest `[:singleton, :*]`. Singleton slots contest on cross-file disagreement and never clear across files (`fold_visibility_contests`).
  - `DefinerResolution` `:visibility` reads singleton slots on singleton calls (falling back to instance visibility for `extend self` copies unless a `module_function` deferred row exists or instance slot is contested, [#2209](https://github.com/rigortype/rigor/issues/2209)). `def.override-visibility-reduced` skips `Scope#module_function_def?`; `SourceArity` reads instance visibility only on instance calls and declines on singleton `Known(:private)` ([#1569](https://github.com/rigortype/rigor/issues/1569), [#2059](https://github.com/rigortype/rigor/issues/2059)).
- **`module_function` (`ModuleFunctionState`, [#1550](https://github.com/rigortype/rigor/issues/1550), [#1968](https://github.com/rigortype/rigor/issues/1968)):**
  - Named `module_function :x` copies the last preceding direct `def x` into `discovered_singleton_def_nodes` unless intervened by a nested/non-literal rebinding or `alias`/`undef`.
  - Bare `module_function` enables mode until a bare `public`/`private`/`protected` resets it (uncertain if conditional/in block/in `rescue`/`else`: singleton slot is written `possible:`, `sig-gen` emits `sig.skipped.uncertain-module-function`). Self-extend edge is not reset ([#526](https://github.com/rigortype/rigor/issues/526)).
  - `sig-gen` uses `ScopeIndexer.def_side` ([#2950](https://github.com/rigortype/rigor/issues/2950)), reads `class << M` in `module M` as `class << self` ([#3155](https://github.com/rigortype/rigor/issues/3155)), and skips non-lexical-self receiver `def`s and replaced singleton `def`s (`ReplacedSingletonDefs`).

#### `discovered_parameter_envelopes` ([#992](https://github.com/rigortype/rigor/issues/992))

- Maps `{class => {[kind, method] => Source::ParameterEnvelope | OPAQUE}}`. Non-`def` method definers (`alias`, `attr_*`, `define_method`, `Struct`/`Data` members) record `OPAQUE`. Merges via `Source::ParameterEnvelope.merge` (`OPAQUE` absorbs).
- **Marks:** `ENVELOPE_MODULE_MARK`, `ENVELOPE_DYNAMIC_MARK` (computed definers, `class_eval`, `send`, non-constant mixins), `ENVELOPE_REFINED_MARK` (`refine Const`; read by `DiscoveryIndex.rewritten_surface?`, ignored by `SourceArity` [#1797](https://github.com/rigortype/rigor/issues/1797)), `ENVELOPE_OBJECT_EXTENDED_MARK` (in-method `extend`, non-`self` `singleton_class.prepend` [#1820](https://github.com/rigortype/rigor/pull/1820), non-constant-receiver mixins [#3567](https://github.com/rigortype/rigor/issues/3567)), `ENVELOPE_CLASS_MIXED_MARK` / `class_mixed_on_mark` / `ENVELOPE_CLASS_MIXED_VIA_KIND` ([#3581](https://github.com/rigortype/rigor/issues/3581)), `ENVELOPE_CLASS_REACHED_MARK` / `hook_mixes_mark` / `hook_extends_mark` / `escaped_mark` (`ScopeIndexer::HookParameters` & `HookEscapes`, [#3761](https://github.com/rigortype/rigor/issues/3761)). Fresh locals (`Module.new` / `Class.new` / `const_set` / literal Array/Hash, not `Class.new(Page)`) mark nothing.
- **Project-wide guard:** `ScopeIndexer#finalize_def_index` adds `ENVELOPE_PROJECT_WIDE`; consumers MUST NOT read envelopes without it. `Scope#parameter_envelopes_of` records class edge + `mark:<last segment>`; `SourceArity` asks `DefinerResolution` (`question: :arity`) on both sides ([#1570](https://github.com/rigortype/rigor/issues/1570), [#1607](https://github.com/rigortype/rigor/issues/1607)).

#### `discovered_surface_writes` ([ADR-137](../adr/137-surface-writes.md) S1, [#3774](https://github.com/rigortype/rigor/issues/3774))

- `{file_path => [[start_offset, line, verb, side, kind, target, payload]]}` (`Scope::SurfaceWrite`), collected once per file by `ScopeIndexer::SurfaceWrites.rows`.
- Fails closed (WD2): unrecognised receiver → `[:top]`; unrecognised name/module → `[:every]`; exception → `Scope::SurfaceWrite::UNCLASSIFIED`.
- Unwraps `Source::ReflectiveCall`; tracks plain-assigned locals and hook parameters when no `binding`/`eval`/`local_variable_set` is present; omits lexical class-body `def`/`alias`/`undef`, bare visibility, `refine`/`using`, `eval`, `private_constant`, and non-module mixins (WD6). Rides seed bundle (`Cache::Descriptor::SCHEMA_VERSION` 23, `IncrementalSnapshot::SCHEMA` 58); `rigor doctor` reports `[:top] × [:every]` rows.

#### Declaration-Fact Gates ([#1507](https://github.com/rigortype/rigor/issues/1507))

Four specs under `spec/rigor/declaration_facts/` (plus `spec/support/declaration_witness.rb`) guard `DiscoveryIndex`:

1. **Member classes** (`spec/rigor/declaration_facts/member_classes_spec.rb`): every `DiscoveryIndex` member MUST be classified in `DiscoveryIndex::MEMBER_CLASSES` (`:set_valued`, `:single_valued`, `:typed`, `:syntactic`, `:run_state`, `:sibling`).
2. **Producers** (`producers_spec.rb`): pins declaration-node/keyword/table writers under `lib/` and `plugins/*/lib/` in `producers.yml` (`RIGOR_REGENERATE_GATES=1` adds `TODO`).
3. **Admission census** (`admission_census_spec.rb`): pins raw table reads/copies outside table owners in `admission_census.yml`.
4. **Witness** (`spec/support/declaration_witness.rb`): executes `spec/integration/fixtures/declaration_witness/` under Ruby and asserts `certain ⊆ runtime ⊆ certain ∪ possible` and `Module.nesting` / visibility / cvar agreement.

## Fail-Soft Policy

When `Scope#type_of(node)` encounters an unrecognised `Prism::Node` or `Rigor::AST::Node`, it MUST NOT raise and MUST return `Type::Combinator.dynamic(Type::Combinator.top)` (`Dynamic[top]`), preserving the dynamic-origin algebra in [`value-lattice.md`](../type-specification/value-lattice.md) and emitting a `FallbackTracer` event if `tracer:` is non-`nil`. When a slice adds support for a node kind, its fail-soft fallback MUST be removed.

### Fallback Tracer

- `Scope#type_of(node, tracer: nil)` accepts an optional `tracer:`. When `nil`, no events are recorded and no extra allocations occur beyond the return type and `dynamic_origins`.
- When non-`nil`, every fallback calls `tracer.record_fallback(event)` with a `Rigor::Inference::Fallback` value object (`node_class`, `location`, `family` `:prism` | `:virtual`, `inner_type`, `origin`).
- `Rigor::Inference::FallbackTracer` MUST `include Enumerable` and expose `record_fallback(event)`, `events` (frozen ordered snapshot), `empty?`, `size`, and `each`.
- The tracer MUST NOT change `type_of`'s return value and MUST NOT be exposed on `Scope`.

## Virtual Nodes

Synthetic AST nodes MUST include `Rigor::AST::Node`, be `freeze`d at construction, implement structural `==` / `eql?` / `hash`, be composable with `Prism::Node` children, and carry no analyzer state.

### `Rigor::AST::TypeNode`

- Constructible from a single non-`nil` `Rigor::Type`.
- `Scope#type_of(Rigor::AST::TypeNode.new(t))` MUST return a `Rigor::Type` structurally equal to `t` with no modification, normalisation, or `Dynamic` wrapping.

## Method Dispatch Boundary

Method dispatch MUST NOT live on `Rigor::Type` instances. `Rigor::Inference::MethodDispatcher` is the separate dispatch surface:

```ruby
Rigor::Inference::MethodDispatcher.dispatch(
  receiver_type:, method_name:, arg_types:,
  block_type: nil, environment: nil, call_node: nil, scope: nil
) #=> Rigor::Type or nil
```

- `dispatch_site(context)` is the `CallContext`-taking entry point (`dispatch` delegates to `dispatch_site(CallContext.build(...))`); both MUST produce identical results and records (`void_origins`, `rigor trace`).
- Callers outside `lib/rigor/inference/method_dispatcher/` MUST leave `CallContext#self_type_override` (`nil`) and `CallContext#public_only` (`false`) at their defaults.
- A `nil` return means "no rule matched"; callers (`ExpressionTyper`) own the fail-soft fallback and `FallbackTracer` event.
- **Tier precedence (first non-`nil` wins):**
  1. `Type::BoundMethod` backward fold (`MethodFolding.try_backward`)
  2. Precise tiers: constant-folding, shape-aware (`ShapeDispatch`), file-fold, kernel-fold, block-fold (`BlockFolding`, `HashTransformKeysFolding`), `MetaIntrospection.meta_new`
  3. Plugin return-type contribution ([ADR-2](../adr/2-extension-api.md))
  4. HKT-builtin-return ([ADR-20](../adr/20-lightweight-hkt.md)) and Rigor static-refinement tier (e.g. zero-start slices [#3326](https://github.com/rigortype/rigor/issues/3326))
  5. RBS-backed dispatch (`RbsDispatch`, including inherited resolution arms (a)–(c))
  6. [ADR-16](../adr/16-macro-expansion.md) synthetic-method tier (Tier B/C emit tables)
  7. [ADR-17](../adr/17-monkey-patch-pre-evaluation.md) project-patched-methods tier (receiver's own class, then alias re-entry)
  8. [ADR-10](../adr/10-dependency-source-inference.md) dependency-source inference tier (`Dynamic[top]` + dynamic-origin mark)
  9. Discovered-method tier ([ADR-24](../adr/24-self-method-call-resolution.md), [ADR-57](../adr/57-self-call-return-adoption.md): returns `Dynamic[top]` for body-less discovered methods; declines `nil` when `user_def_for` / `singleton_def_for` has a re-typable body so `CallLadder::UserMethod` runs)
  10. Project-patched-methods ancestor walk ([#1708](https://github.com/rigortype/rigor/issues/1708); `through_ancestors: true`, requires `scope:`, stops before an owner/mixin where project source defines the method)
  11. [ADR-5](../adr/5-robustness-principle.md) synthesized-stub-type tier (`Dynamic[top]`)
  12. User-class ancestor fallback (`Object` / `Class` retry; MUST decline instance names declared on a core/stdlib ancestor before `Object` [#2196](https://github.com/rigortype/rigor/issues/2196), and MUST decline on `Singleton` receivers whose singleton chain holds a project `def` unless contested/hooked [#2284](https://github.com/rigortype/rigor/issues/2284), [#3373](https://github.com/rigortype/rigor/issues/3373), [#3450](https://github.com/rigortype/rigor/issues/3450), [#3451](https://github.com/rigortype/rigor/issues/3451))
  13. Composite-receiver projection retry (`Union` / `Difference[base, nil]`, [#1101](https://github.com/rigortype/rigor/issues/1101))

### The call ladder

`ExpressionTyper` types calls by asking ordered rungs declared in `Rigor::Inference::CallLadder::RUNGS` (`lib/rigor/inference/call_ladder.rb`, [ADR-116](../adr/116-hot-file-restructuring.md) WD12). `CallLadder::ENTRIES` names the entry methods (`call`, `index_read`, `send_target`).

- **Ahead of the ladder:** entries may answer only from `ahead` (indexed/chain narrowing for `call`; receiver's own `send` for `send_target`).
- **Departures (`CallLadder::EXCEPTIONS`):** *Drift* rows MUST name an issue; *Design* rows (`index_read` under splat index checking `overriding_own_def?`) have no issue.
- **Rung modules** (`lib/rigor/inference/call_ladder/`: `Refined`, `LiteralSend`, `TopLevelDef`, `OverridingDef`, `UserMethod`, `ProjectSingleton`):
  - Entry is `try_call(site, typer)`. MUST read method name/receiver/block_type from `site`, and scope from `typer.scope`.
  - MUST call on `typer` only names in `CallLadder::PORT` (`scope`, `CallLadder::PUBLIC_CALLBACKS`, `CallLadder::REENTRY` — at most 4 re-entries per rung).
  - MUST NOT name `ExpressionTyper` or `StatementEvaluator`, call `Scope` typing entries, or call `const_get`.
  - Invariants: `site.scope` MUST equal `typer.scope`, and `TypingState` frames MUST NOT be captured into a `site` or held by a rung module.
  - Second entries (`CallLadder::SECOND_ENTRIES`: `UserMethod.infer`, `UserMethod.user_inference_receiver?`, `OverridingDef.overriding_own_def?`) and `CallLadder::DISPATCHER_INTERIOR` (`resolve`, `resolve_site`) are pinned by `spec/rigor/inference/call_ladder_spec.rb`, `port_spec.rb`, and `reentry_spec.rb`.
  - `TopLevelDef` also handles explicit-receiver `send` / `__send__` targets where the receiver provably answers nowhere ahead of `::Object` ([#3970](https://github.com/rigortype/rigor/issues/3970)).

### Dispatch tier contract

Every tier conforms to `interface _DispatchTier` in [`sig/rigor/inference.rbs`](../../sig/rigor/inference.rbs):

```ruby
try_dispatch(context) #=> Rigor::Type or nil to defer
```

- `context` is an immutable, frozen `MethodDispatcher::CallContext` (`receiver`, `method_name`, `args`, `block_type`, `environment`, `call_node`, `scope`, `self_type_override`, `public_only`).
- `MethodDispatcher.resolve_site(context, plugin_typed_sink:, skip_project_patched:)` owns the nil-receiver guard, optional-count split ([#1393](https://github.com/rigortype/rigor/issues/1393)), and tier order. `MethodDispatcher.resolve` delegates to `resolve_site` without recording `dispatch_site` side-tables.
- Pure tiers MUST read only `receiver`, `method_name`, and `args`. Tiers needing a modified context MUST use `CallContext#with` or build a new one. `ProjectPatched.try_dispatch(context, through_ancestors: true)` is the one permitted extra keyword.

### RBS-Backed Tier, Type Translation, and Shape Dispatch

- **Descriptor mapping:** `Constant[v]` → `(v.class.name, :instance)`; `Nominal[name]` → `(name, :instance)`; `Singleton[name]` → `(name, :singleton)`; `FloatRange` → `("Float", :instance)`; `IntegerRange` → `("Integer", :instance)`; `Dynamic[T]` → recurses on `T`; `Top`/`Bot` → `nil`; `Refined`/`Difference` → base's descriptor ([#533](https://github.com/rigortype/rigor/issues/533)); `Union` → dispatches each member (all must resolve; key-pinned `[]`/`fetch`/`dig`/`first`/`last` offer `ShapeDispatch` first [#3320](https://github.com/rigortype/rigor/issues/3320)).
- **Literal `send` ([#533](https://github.com/rigortype/rigor/issues/533), [#3080](https://github.com/rigortype/rigor/issues/3080)):** `recv.send(:m, *args)` / `__send__` / `public_send` with a literal Symbol selector, no block, and no splat types as `recv.m(*args)` (for `send`, only when `Inference::GenuineSend` confirms `Kernel`/`BasicObject`'s `send`).
- **Zero-start slices ([#3326](https://github.com/rigortype/rigor/issues/3326)):** `Array#[]`/`slice` and `String#[]`/`slice` with start `0`/`nil` (or `(0, non_neg_int)`) strip `nil` from the return when not raw/refined/subclass/`pre_eval:`-patched.
- **`.new` on `Singleton[X]` (`MetaIntrospection.meta_new`, [#2884](https://github.com/rigortype/rigor/issues/2884)):** Consults explicit non-core/non-stdlib singleton `new` declarations (along `X`'s RBS or singleton `ResolutionChain`), substituting `Nominal[X]` for `instance` or the declaring class when `RbsLoader#answers_instance_for_subclass?` is false; falls back to `Nominal[X]` on unmatched arity, `%a{rigor:v1:inferred-return}`, or `Dynamic`/`top`/`bot` return.
- **Composite receivers ([#1101](https://github.com/rigortype/rigor/issues/1101)):** Last-resort retry per projected member (capped at 8 members, 1 level deep): `Union` requires all members to resolve; `Difference[base, nil]` strips `nil` from `base`; any other `Difference` declines. `plugin_typed_calls` is buffered and committed only on a hit.
- **Inherited RBS resolution ([ADR-43](../adr/43-rbs-complete-ancestor-resolution.md), [ADR-114](../adr/114-core-stdlib-ancestor-dispatch.md)):** For Ruby-source classes unknown to RBS (with `scope:` present):
  - *(a) Allow-listed RBS-complete ancestors* (`ALLOWED_RBS_COMPLETE_ANCESTORS`, plugin `rbs_complete_ancestors:`): resolves against the ancestor's RBS unless a nearer project/RBS-known external entry on `ResolutionChain` defines the name or the chain is unsettled ([#1572](https://github.com/rigortype/rigor/issues/1572)). Negative call rules still decline on the subclass receiver ([#3246](https://github.com/rigortype/rigor/issues/3246)).
  - *(b) Core/stdlib ancestors (ADR-114):* `:instance` superclass chain reaching a `core/`/`stdlib/` class (not `Object`/`Kernel`/`BasicObject`), declining if return type names the walked owner or its RBS ancestors anywhere, if open receiver / `ENVELOPE_DYNAMIC_MARK` / `pre_eval:` patch / nearer source definer exists.
  - *(c) Included-module ancestors ([#1173](https://github.com/rigortype/rigor/issues/1173)):* `:instance` `include`/`prepend` reaching an RBS-known module (`ExternalAncestorResolution.resolve` with `mixins: true`, respecting Ruby's re-include no-op and same shadow guards as (b)).
  - *(d) `Object` mixins (`ObjectMixins`, [#1697](https://github.com/rigortype/rigor/issues/1697)):* top-level `include M` records under `ObjectMixins::TOPLEVEL_INCLUDE_KEY` (silences `call.unresolved-toplevel` / `call.undefined-method`; never types calls [#1715](https://github.com/rigortype/rigor/issues/1715)).
- **`OverloadSelector` (via `RbsDispatch::Reach`):**
  - Note: [ADR-140](../adr/140-overload-selection-by-reach.md) (#3790) is replacing this selection; `spec/integration/overload_reach_pins_spec.rb` pins current behaviour.
  - Filters by positional arity (handling `*splats` via `SplatArity` [#1801](https://github.com/rigortype/rigor/issues/1801), literal `Tuple` splats [#1813](https://github.com/rigortype/rigor/issues/1813), `Prism::KeywordHashNode` [#1727](https://github.com/rigortype/rigor/issues/1727)/[#1800](https://github.com/rigortype/rigor/issues/1800), and trailing `**` splats [#3651](https://github.com/rigortype/rigor/issues/3651)), then checks `param_type.accepts(arg_type, mode: :gradual)` (respecting `RBS_ONLY_ANCESTORS` [#3321](https://github.com/rigortype/rigor/issues/3321) and `StructClass`/`DataClass`).
  - Reorders by `ReceiverAffinity.reorder`, then runs 4 passes: (0) **proven** ([#1344](https://github.com/rigortype/rigor/issues/1344)), (1) **strict**, (2) **alias-resolved**, (3) **gradual** (`FacetDistribution` for 1–2 sealed members on provable overloads [#1350](https://github.com/rigortype/rigor/issues/1350); imprecise actuals [#1675](https://github.com/rigortype/rigor/issues/1675) join all matches).
  - Unmatched calls fall back to the first non-block-requiring overload (or block-arity-matching overload for block calls [#2429](https://github.com/rigortype/rigor/issues/2429), leaving out one with a bare-`nil` positional that receives an argument whose type refuses `nil`, unless that type names anything RBS does not declare as a class [#4112](https://github.com/rigortype/rigor/issues/4112); block-param probe never uses fallbacks [#3531](https://github.com/rigortype/rigor/issues/3531)). Precise `Union` arguments and contested `Nominal` arguments split per combination (`contested_matches`, [#2379](https://github.com/rigortype/rigor/issues/2379), [#3749](https://github.com/rigortype/rigor/issues/3749)).
- **`RbsTypeTranslator.translate(rbs_type, self_type:, instance_type:, type_vars:)`:**
  - `Bases::Self` → `self_type:` (`SelfSubstitute` preserves/widens `Nominal` type args for non-mutating methods [#1092](https://github.com/rigortype/rigor/issues/1092), [#1130](https://github.com/rigortype/rigor/issues/1130)); `Bases::Instance` → `instance_type:`; `Variable` → `type_vars:` (degrading unbound to `Dynamic[top]`); `ClassInstance` / `Tuple` / `Record` recurse.
  - Class-level `type_vars` zip `class_type_param_names` against `type_args` (partial application allowed [#1121](https://github.com/rigortype/rigor/issues/1121); surplus `type_args` yield `{}`).
  - Method-level `type_params` shadow class-level `type_vars` ([#4027](https://github.com/rigortype/rigor/issues/4027), [#4080](https://github.com/rigortype/rigor/issues/4080); `Environment::AncestorCapture` prevents variable capture across inheritance [#4081](https://github.com/rigortype/rigor/issues/4081)) and bind from:
    1. **Block return** (`block_type:`, stripping falsey arms on `filter_map`-shaped returns [#2322](https://github.com/rigortype/rigor/issues/2322); when also in a parameter with arguments present, binds to shared value class if all 5 conditions hold, else `Dynamic[top]`).
    2. **Argument position** (via `SlotLanding.fixed(..., strict: true)` [#3532](https://github.com/rigortype/rigor/issues/3532); widens upper-bounded variables [#1347](https://github.com/rigortype/rigor/issues/1347); `Enumerable#sum` promotes at class level; `Range[A]` [#834](https://github.com/rigortype/rigor/issues/834)/[#862](https://github.com/rigortype/rigor/issues/862) and `singleton(T)` [#2828](https://github.com/rigortype/rigor/issues/2828) admitted; gated on `scope` + `call_node` + no shadowing user `def`).
    3. **Nested position** (`RbsDispatch::NestedTypeVars`, [#1795](https://github.com/rigortype/rigor/issues/1795)): a variable nested inside a positional's type (`[T] (Array[T])`, `[U] (array[U])`) is read by matching that type structurally against the argument that lands there. A variable that any parameter naming it leaves unread (rest, keyword, or a declined nested position) MUST stay unbound.
       - *Match:* descends class/module applications (through the RBS ancestor when the argument is another class), same-size tuples, optionals, aliases, and a union with exactly one non-interface arm naming a variable, when that arm names every variable the union names. The argument states its type arguments as an applied `Nominal`, a non-empty `Tuple`, a non-empty closed `HashShape`, or a refinement/difference over one. An untyped/`bot`/`top` element, an empty literal, an open shape, an interface, a proc, a record or a contravariant position declines. An invariant position admits one type.
       - *One class:* readings are joined and widened by `widen_value_pinned`. The variable MUST stay unbound unless the result is one class (not a union, `nil` or `false`) and every union the return type spells it in consists of variables bound to that same class; a return-type alias naming it fails this. An optional the signature itself writes (`T?`) is not such a union, so its `nil` stays in the answer beside the bound class. Rules read each union member, so `strs + [maybe_nil]` would report a possible `nil` after `compact!`, and `defaults.reverse_merge(size: 1)[:name]` an argument mismatch.
       - *Stores:* the binding MUST keep a `Dynamic[top]` arm unless the bound type is a `Nominal` without type arguments and the return type names the variable only as the returned value or as an element of a returned `Array`/`Set` (through a union, optional or tuple slot), the only containers a store re-grows (#2361, [#4159](https://github.com/rigortype/rigor/issues/4159)).
       - *Blocks:* when the call passes a block, a variable the block names inside a larger type (parameter, return or `self`) MUST NOT be bound from arguments, on the argument position either.
  - Special return rules: `HashTransformKeysFolding` (ahead of `RbsDispatch` for mapping argument), `Kernel#<=>` inherited on non-`Kernel`/`Object`/`BasicObject` → `Integer?` ([#661](https://github.com/rigortype/rigor/issues/661)), `LazyEnumeratorResult` on `Enumerator::Lazy` ([#3800](https://github.com/rigortype/rigor/issues/3800)).
- **`Acceptance` & Shape Dispatch (Slice 5):**
  - `Nominal` vs `Constant[v]` checks value class (ignoring `type_args`, except `Range` checks endpoints against single `T` [#833](https://github.com/rigortype/rigor/issues/833)). `Constant[true|false|nil]` accepts `TrueClass|FalseClass|NilClass`. `Singleton[X]` rejects `Class`/`Module` nominals (`call.argument-type-mismatch` strips them [#2855](https://github.com/rigortype/rigor/issues/2855)).
  - `Tuple` and `HashShape` project to `Array[...]` / `Hash[...]` in `RbsDispatch::ReceiverProjection`. `Constant[Range]` projects to raw `Range` ([#1712](https://github.com/rigortype/rigor/issues/1712)).
  - `Tuple` `Acceptance`: equal arity covariant; `Array` nominal answers `maybe` unless element-disjoint ([#2428](https://github.com/rigortype/rigor/issues/2428); ignored by strict/1.5 overload passes).
  - `HashShape` `Acceptance`: required/optional key depth-covariant; closed rejects extra keys; open/gradual `Hash` answers `maybe` unless key/value-disjoint (ignored by overload strict pass).
  - `ExpressionTyper` upgrades non-empty splat-free arrays to `Tuple`, scalar-keyed splat-free hashes to `HashShape` (`**splat` hashes project to `Hash[... | Dynamic[top], ... | Dynamic[top]]`), and integer-endpoint ranges to `Constant[Range]`.
  - `ShapeDispatch` (between constant-folding and RBS): handles `Tuple` (`first`, `last`, `size`/`length`/`count`, `[]`, `fetch`, `dig`) and `HashShape` (`size`/`length` closed+required, `[]`, `fetch`, `dig`, `values_at`; open-shape missing key → `untyped`; closed-shape computed key → `values | nil`; empty-shape computed key → defers). Pure, never touches RBS or tracer.

### RBS Definition Builds

Rigor builds every RBS definition through `Environment::GuardedDefinitionBuilder` ([#4148](https://github.com/rigortype/rigor/issues/4148)), which records which `(side, class name)` builds are in progress, per fiber and under the alias-normalised name, in an env where a module declares a `singleton(…)` self type (no other build can ask for itself, and the record's push refuses open `type_of` captures). A build requested while the same `(side, name)` is in progress cannot terminate (rbs caches a definition only when its build completes), so it raises `Environment::RecursiveDefinitionError`, an `RBS::DefinitionError` naming the chain. A module's `singleton(…)` self type that leads back to the module produces one. The error is a definition build failure like any other: the class Rigor asked for reads `Dynamic[top]`, one `rbs.coverage.definition-build-failed` row lists it, and every command and the language server continue. Its advice MUST NOT send the user to `rbs validate`, which builds without the guard. For a link into `singleton(T)` the message also names each module found with that self type among those the build reads. The error names no source, so an incremental recheck that analyses again builds such a failure again instead of replaying it; a run answered whole from the stored result keeps the row. No `SystemStackError` is rescued: an overflow from any other cause stays fatal and is not memoised.

### Optimistic Nil-Free Lookup & `OptimisticOrigin`

Core RBS spells `Hash#[]` / `Array#[]` without `?` (`%a{implicitly-returns-nil}`). `RbsDispatch` ignores that annotation to avoid `call.possible-nil-receiver` false positives on `Hash.new(0)` / `default_proc`, marking the result `OptimisticOrigin` instead (`PLUGIN_NIL_FREE` for plugins [#3322](https://github.com/rigortype/rigor/issues/3322)). `ShapeDispatch` marks one call, `Range#size` ([#4315](https://github.com/rigortype/rigor/issues/4315)), with `OptimisticOrigin::REPORT_ONLY` unless every member of the element type but `nil` is `Integer`, `Float`, `Rational`, `Complex` or `Numeric` itself; a subclass of `Numeric` and a raw `Range` are marked. A mark read (`Scope#optimistic_origin` / `#optimistic_local` / `#optimistic_ivar`) answers nothing for that cause unless the reader passes `report: true`, which reads `DERIVED`, so no type and no live arm depends on it. `rigor sig-gen` (`DefReturnTyper.call(..., keep_lookup_nil: true)`) restores `nil` for lookup marks (ranked over plugin/derived causes [#2197](https://github.com/rigortype/rigor/issues/2197)).

Every certainty reader (except total `case`, `Narrowing.exhausted_when_case?` [#3445](https://github.com/rigortype/rigor/issues/3445)) MUST consult `Rigor::Inference::CertaintyGate` (`truthiness`, `doubtful?`, `old_value_proven?`) with `declines_on:`:

- **Reporting readers** (`flow.always-truthy-condition`, `flow.unreachable-clause`): pass `declines_on: :report` (decline on precise, copied, or derived doubt, and on a `REPORT_ONLY` mark that reaches the node: the marked call, a local or instance variable holding it, a write of one, parentheses, a nil question over one, or an operand of `&&` / `||`). Only a reporting reader may ask it.
- **Typing readers** (`if`/`unless` branch elision [ADR-101](../adr/101-optimistic-carrier-branch-elision.md), `Narrowing` `settled_edges`, value-position `case`/`when`, `widen_optimistic_predicate_constant`, `InferredParamGuard`): pass `declines_on: :carrier` (decline only on precise or `COPIED` cause; keep type verdict on `DERIVED`). Exception: `StatementEvaluator#dead_operand_side` declines on any doubt, bare non-`Constant` reads, and non-proof-carrying chains ([#3856](https://github.com/rigortype/rigor/issues/3856)).
- **Value-position `case`/`when` over marked subject:** walks clauses for the miss answer (`nil` or predicate miss); stops undecided on non-literal/non-core/project-`===` tests.
- **`OptimisticOrigin.resolve` is total:** any unlisted form evaluated over a doubtful sub-expression returns `OptimisticOrigin::DERIVED`; control-flow copies (`if`/`unless`/`else`/sequence/`begin` without `rescue`/`else`/`ensure`, resolved on narrowed edges) return `COPIED`.
- **Launder table (the ONLY forms that drop a doubt):**

| Row | Form | Doubt Dropped | Notes |
| --- | --- | --- | --- |
| L1 | Plain call (not `&.`) on a receiver with miss answer `nil` for a method `NilClass` + ancestors (`Object`/`Kernel`/`BasicObject`, source, patches, `ObjectMixins`, in-effect refinements) do not answer | Receiver's | Raises `NoMethodError` on miss. |
| L2 | Conditional predicate (`if`, `unless`, ternary, `case`) | Predicate's | `case`/`when` only when precise/copied, has `else`, and miss arm is decided. |
| L3 | Sequence (statements, parens, `begin`) | All but last | Subject to binder guard below. |
| L4 | `def` and `-> { ... }` literal | Body's | Not call blocks; not `class`/`module`/`class << self` (Arm K fails closed unless last stmt is `def`/`self`/empty). |
| L5 | `a \|\| b` where `a` misses to `nil`/`false` | `a`'s | Index/attribute `\|\|=` via Rule O1; `a \|\| b` awaits #3773 S8. |

- **Binder guard:** if a dropped part in L2/L3 is a plain local/ivar write, its doubt transfers to that name for resolving the kept part; any other doubtful binder fails closed (`DERIVED`).
- **Rule O1:** `h[k] ||= v` / `o.x ||= v` (and `op=` when `nil` does not answer `op`) read receiver, args, and RHS when used as a part.
- **Precise rules:** `nil?`, `!`, `==`/`!=`/`eql?`/`equal?`/`=== nil` ([#1094](https://github.com/rigortype/rigor/issues/1094)), `present?`/`blank?` (when `NilClass` declares them [#3322](https://github.com/rigortype/rigor/issues/3322)), `&&`/`||`, parens, `v&.m`, value-position writes (`=`, `&&=`, `||=` when old may be falsey [#2617](https://github.com/rigortype/rigor/issues/2617), [#3054](https://github.com/rigortype/rigor/issues/3054)), and multi-assign slots keep precise causes.
- **Narrowing & predicate fold widening:** `OptimisticOrigin.keep_narrowed_marks` keeps a mark on narrowing edges where the recorded miss answer (`nil`/`true`/`false`) passes the predicate (`Narrowing::CaseMissVerdict` for `case`/`===`). `ExpressionTyper` widens derived-doubt folded booleans to `bool` when `OptimisticOrigin.miss_answer` answers the opposite boolean or is unknown ([#1172](https://github.com/rigortype/rigor/issues/1172), [#1302](https://github.com/rigortype/rigor/issues/1302)).

## Local Variables & Statement-Level Evaluation

- `LocalVariableReadNode` looks up in `Scope#local`, failing soft to `Dynamic[top]`. `LocalVariableWriteNode` types as its rvalue; binding into `Scope` is `StatementEvaluator`'s responsibility.
- `Rigor::Scope#evaluate(node, tracer: nil) #=> [Rigor::Type, Rigor::Scope]` is the pure, scope-threading counterpart. It MUST NOT mutate the receiver scope, threads `tracer:`, and falls back to `[type_of(node, tracer:), self]` on unrecognised nodes.

### StatementEvaluator Catalogue

- **`ProgramNode` / `StatementsNode`:** sequential threading; empty body → `[Constant[nil], scope]`.
- **`LocalVariableWriteNode`:** evaluates rvalue, binds via `Scope#with_local`.
- **`MultiWriteNode`:** evaluates RHS once, binds locals/ivars/cvars/globals via `MultiTargetBinder`, widens `IndexTargetNode` via `IndexWriteWidening.widen` + `IndexedNarrowing.invalidate_indexed_write` after bindings ([#560](https://github.com/rigortype/rigor/issues/560), [#1110](https://github.com/rigortype/rigor/issues/1110), [#3122](https://github.com/rigortype/rigor/issues/3122)).
- **`IfNode` / `UnlessNode`:** evaluates predicate, forks branches under `Narrowing.predicate_scopes`, unions branch types, merges via join-with-nil-injection. Terminating branches (`branch_terminates?`) and certainly-exiting `then` branches beside `else`/`elsif` (`branch_certainly_exits?`, [#1230](https://github.com/rigortype/rigor/issues/1230)) do not join; locals bound only in the exiting branch bind to `Constant[nil]` (or `T | nil` if not certainly exiting) in straight-line code (`ReentrantBranches.straight?`, [#3118](https://github.com/rigortype/rigor/issues/3118)). Value-position conditionals delegate to `StatementEvaluator#evaluate` ([#1003](https://github.com/rigortype/rigor/issues/1003)).
- **`ElseNode` / `WhenNode` / `InNode`:** evaluate statements; empty → `[Constant[nil], scope]`.
- **`CaseNode` / `CaseMatchNode`:** evaluates predicate, evaluates clauses independently (or chains condition edges when predicate-less [#1495](https://github.com/rigortype/rigor/issues/1495)), merges with nil-injection (skipping terminating clauses). `CaseMatchNode` without `else` omits the fall-through `nil` arm, and in value position `ExpressionTyper` delegates it to `evaluate`, as it does the predicate-less `case` ([#4376](https://github.com/rigortype/rigor/issues/4376)).
- **`BeginNode`:** primary body then optional `else` (replaces value, keeps body effects). Each `RescueNode` enters from `Scope#at_raise_edge` ([ADR-139](../adr/139-control-flow-edges-from-source-scopes.md) R2) after `ClauseContentFloor.enter` with `$_` forgotten if body may set it ([#1359](https://github.com/rigortype/rigor/issues/1359)); `widen_clauses: true` (check path) widens bindings written in body and flows them out ([#1839](https://github.com/rigortype/rigor/issues/1839)). `EnsureNode` widens via `ClauseWidening` ([#1231](https://github.com/rigortype/rigor/issues/1231)).
- **`WhileNode` / `UntilNode`:** evaluates predicate (widening predicate-written variables that it or the body reads), enters body on loop-entry edge (`begin ... end while` joins pre-predicate scope [#1497](https://github.com/rigortype/rigor/issues/1497)) with `LoopJumps` `redo` edges ([#4089](https://github.com/rigortype/rigor/issues/4089)), `loop_content_mutations` ([#1412](https://github.com/rigortype/rigor/issues/1412)), and `$_` forgotten if set. Runs capped `BodyFixpoint` (cap 3, final widen, `Dynamic[top]` floor) over rebound locals and ivars ([#1930](https://github.com/rigortype/rigor/issues/1930)), joining `next` paths per iteration and `break` paths at exit ([#2031](https://github.com/rigortype/rigor/issues/2031); endless predicates replace continuation with `break` arms and `Inference::EndlessLoopExit.apply` drops `nil` from body-first locals when every `break` arm binds non-`nil` [#1458](https://github.com/rigortype/rigor/issues/1458), [#4090](https://github.com/rigortype/rigor/issues/4090); when a `break` of the loop sits in an `ensure`, one in a nested `while` / `until` predicate or a `for` collection included [#4158](https://github.com/rigortype/rigor/issues/4158), or records no scope (folded dead, typed without evaluation, or in a `for` collection or `class <<` operand) [#4163](https://github.com/rigortype/rigor/issues/4163), every local, instance, class and global variable the loop writes reads `Dynamic[top]` past it; a `break` under a block, a lambda or a nested loop's body is that construct's own and counts for neither, while a nested `while` / `until` predicate's counts for both because the engine does not follow it ([#4287](https://github.com/rigortype/rigor/issues/4287)); a loop that writes only class or global variables is floored the same way, from the single pass's scopes). Value position delegates to `evaluate` (`LoopValueRecord`).
- **`ForNode`:** evaluates collection, binds index via `ForYieldSlots` / `MultiTargetBinder` ([#3205](https://github.com/rigortype/rigor/issues/3205), [#3265](https://github.com/rigortype/rigor/issues/3265), [#3485](https://github.com/rigortype/rigor/issues/3485)), evaluates body once (with `loop_content_mutations` and `$_` forgotten), joins with nil-injection + `next`/`break`, returns collection's `each` type (with `DeepErasure.widen` if body mutates elements) joined with `break` values ([#1216](https://github.com/rigortype/rigor/issues/1216)).
- **`AndNode` / `OrNode`:** evaluates LHS, then RHS under narrowed LHS edge (`truthy` for `&&`, `falsey` for `||`), joins post-scopes (unless RHS terminates). When RHS has `OperandEffects`, builds predicate edges from operand exit scopes (`ran_edge`). Value position delegates to `evaluate` ([#1016](https://github.com/rigortype/rigor/issues/1016)).
- **`ParenthesesNode`:** threads scope through inner expression.
- **`CallNode` operands ([#1223](https://github.com/rigortype/rigor/issues/1223)):** threads receiver, arguments, and block-pass holding `OperandEffects` (depth-reaching writes, jumps, outliving mutations) in Ruby order (`safe_navigation_scope` narrows non-nil on `&.` [#1468](https://github.com/rigortype/rigor/issues/1468)). `OperandChainEffects.after` invalidates overwritten attribute chain facts ([#3799](https://github.com/rigortype/rigor/issues/3799)). `OperandWalk` records later-operand scopes and types ([#1256](https://github.com/rigortype/rigor/issues/1256)). Threaded operand calls (`in_operand`) skip post-return narrowing, ivar resets, and own regex resets. Write receivers `(x = e).nil?` narrow via `Narrowing.write_receiver_as_read`; `(buf ||= []) << x` widens via `ReceiverAlias.candidates`.
- **`IndexOrWriteNode` / `IndexAndWriteNode` / `IndexOperatorWriteNode` operands ([#1272](https://github.com/rigortype/rigor/issues/1272)):** threads receiver then index arguments before evaluating rvalue and widening receiver.
- **Container literals & `RescueModifierNode`:** thread children when holding writes/jumps (not regexp interpolations). `RescueModifierNode` enters fallback from `expr`'s raise sources (ADR-139 R2) with `$!` / `$@` bound.
- **`$!`, `$@`, `$?` ([#1360](https://github.com/rigortype/rigor/issues/1360)):** `ErrorInfo.rescue_entry` binds `$!` (non-`Exception` members → `Dynamic[top]`) and `$@` (`Array[String]?`) and forgets `$?`; restored after `begin`/`rescue` modifier.
- **`ClassNode` / `ModuleNode` / `SingletonClassNode` / `LambdaNode` / `DefNode`:** class/module/def bodies evaluate in fresh scopes (returning `Constant[:name]` for `def`, unchanged outer scope for all three). `LambdaNode` and `lambda`/`define_method`/`define_singleton_method` blocks suspend the enclosing `return` sink and apply escaping-closure effects to the outer scope ([#878](https://github.com/rigortype/rigor/issues/878)).

### Control-Flow Edges ([ADR-139](../adr/139-control-flow-edges-from-source-scopes.md), [ADR-138](../adr/138-run-points-and-deferred-entry.md))

- **`Scope::FieldPolicy::ROWS`:** classifies every `Scope` field with its fallback policy and `run_point` / `deferred_entry` columns (pinned by `spec/rigor/scope/field_policy_spec.rb` and `FieldPolicy.check!`).
- **`Inference::ControlFlowEdges`:** classifies every Prism node class by edge ownership and `RUN_POINTS` kind (`inert`, `composite`, `call`, `implicit_call`, `definition`, `foreign`; pinned by `spec/rigor/inference/control_flow_edges_spec.rb`).
- **`Inference::RunPoint.level(node, scope)` / `.scan`:** returns `:none`, `:core`, or `:foreign` (used by `GuardRebinding.may_rebind?`).
- **`Inference::RaiseSources`:** collects source scopes at raise points inside `begin` bodies and `rescue` modifiers.
- **Edge Matrix:** `spec/integration/edge_matrix_spec.rb` (`spec/fixtures/oracle_rows/edge_matrix.yml`) pins `(edge, storage spelling)` pairs against CRuby.

### Self Typing & Anonymous Classes

- `Scope#self_type` is `nil` at top level, `Singleton[<name>]` in `ClassNode`/`ModuleNode`/`class << self` and singleton `DefNode`s, `Nominal[<name>]` in instance `DefNode`s. Included in `Scope#==` and `Scope#hash`; `Scope#join` resets to `nil` on disagreement.
- **Class-creating meta calls** (`Class.new`, `Module.new`, `Struct.new`, `Data.define` with block): enter block with `Singleton[<name>]` (retaining outer locals). At constant-write position (`Const = ...`, `Holder::Const = ...`, `||=`, or unwrapped `.freeze` / `Const = Const || ...`, [#590](https://github.com/rigortype/rigor/issues/590), [#703](https://github.com/rigortype/rigor/issues/703), [#963](https://github.com/rigortype/rigor/issues/963)), uses the constant's qualified name; elsewhere uses `AnonymousMetaClass.name_for` (`#<Label:path:line:col>` or `Struct::Named` [#2968](https://github.com/rigortype/rigor/issues/2968)). `K = Struct.new("Named", ...)` links both names via `ENVELOPE_SAME_CLASS_KIND` ([#2979](https://github.com/rigortype/rigor/issues/2979)).
- `Prism::SelfNode` types as `scope.self_type || Dynamic[top]` (no fallback event); implicit-self `CallNode`s adopt `scope.self_type`.

### Instance-, Class-, and Global-Variable Bindings

- `Scope` carries frozen `ivars`, `cvars`, `globals` (`Hash[Symbol, Type]`), included in `Scope#==` and `Scope#hash`, intersected by `Scope#join`. Unbound reads return `Dynamic[top]` without fallback events.
- **Class-ivar pre-pass (`class_ivars`):** collects instance `def` writes (seeded at instance method entry, never singleton `def`s).
  - *Empty seeds ([#2499](https://github.com/rigortype/rigor/issues/2499)):* empty `""`/`[]`/`{}` literals seed `String`/`Array[untyped]`/`Hash[untyped, untyped]` (`EmptySeed`). (`OutBufferMutation` widens `read`/`readpartial`/`sysread`/`read_nonblock`/`StringIO.new` string buffers similarly.)
  - *Constant writes ([#2291](https://github.com/rigortype/rigor/issues/2291)):* `@x = LIT` types under the file's constant table (`ConstantIvarValue`).
  - *Declared parameter writes ([#1154](https://github.com/rigortype/rigor/issues/1154), [#2321](https://github.com/rigortype/rigor/issues/2321)):* `@x = expr(param)` credits the parameter's declared type when the expression reads only non-`untyped` parameters, the owner is a project-declared single-overload non-generic class method, the body does not rebind the param or call `binding`/`eval`, and `UnseenIvarWriters` / `IvarWriterCensus` finds no unseen writer.
  - *`attr_writer` / `attr_accessor` ([#541](https://github.com/rigortype/rigor/issues/541), [#2488](https://github.com/rigortype/rigor/issues/2488)), `define_method` blocks and literal callable arguments ([#1768](https://github.com/rigortype/rigor/issues/1768), [#2169](https://github.com/rigortype/rigor/issues/2169)), `block_as_methods:` `:receiver_instance` blocks, `MultiWriteNode` ivar targets (`soften_slots: false`, [#1110](https://github.com/rigortype/rigor/issues/1110)), and `self` `instance_variable_set` ([#1931](https://github.com/rigortype/rigor/issues/1931)):* all contribute to `class_ivars`.
  - *Element stores ([#2426](https://github.com/rigortype/rigor/issues/2426)):* a typed `Array[E]` / `Set[E]` seed (`@a = ARGV.dup`) MUST read `Array[Dynamic[top]]` / `Set[Dynamic[top]]` when a method of the class makes a call on the ivar that can store an element (`ElementStoreFloor`), unless every such call stores scalar literals `E` admits (`@a << "b"`). A call that only removes or reorders keeps `E`. An `E` that lists values or refines a class (`:add | :sub`, `true | false`, `non-empty-string`, a tuple or a nested array holding one) is kept: it can prove a lookup keyed by the element non-nil, and over an untyped key that `nil` would report ([#4218](https://github.com/rigortype/rigor/issues/4218)). A floored `non-empty-array[E]` keeps its witness only when no observed mutator can empty it. A typed `Hash` seed is not floored ([#4159](https://github.com/rigortype/rigor/issues/4159)).
  - *Declared ivar types ([#1406](https://github.com/rigortype/rigor/issues/1406)):* RBS `@x: T` / `attr_* x: T` overrides the census join during checking (not in `rigor sig-gen`).
  - *Cross-file & ancestor joins (`IvarContributions`, [#2079](https://github.com/rigortype/rigor/issues/2079), [#2170](https://github.com/rigortype/rigor/issues/2170), [#2983](https://github.com/rigortype/rigor/issues/2983)):* joins writes from reopenings and `ResolutionChain` ancestors (`CensusForeignBlock` excludes provably foreign receivers [#2490](https://github.com/rigortype/rigor/issues/2490)).
- **Read-before-write nil gate ([ADR-38](../adr/38-additional-initializers.md)):** adds `Constant[nil]` for ivars read before written, unless definitely assigned in `initialize` (including `CtorCallCredit` same-class helper calls [#4011](https://github.com/rigortype/rigor/issues/4011)), in an `additional_initializers:` plugin method, or when opening `@x = nil` is overwritten on all non-returning paths (`dead_transient_nil_writes`, [#3419](https://github.com/rigortype/rigor/issues/3419)). Module bodies with `extend self` / `module_function` join their body writes ([#3635](https://github.com/rigortype/rigor/issues/3635)).
- **Class-cvar & program-global pre-passes:** `class_cvars` seeds both instance and singleton `def`s (joining class-body writes [#3204](https://github.com/rigortype/rigor/issues/3204) and in-file superclass trees [#3219](https://github.com/rigortype/rigor/issues/3219)). `program_globals` / `program_global_seeds` exclude `$_`, `$~`, `$!`, `$@`, `$?`, and join non-`nil` core/stdlib RBS globals with file writes ([#1362](https://github.com/rigortype/rigor/issues/1362); separators `$/`, `$,`, `$;`, `$\`, `$-0`, `$-F`, `$-i` stay unjoined).
- **Compound writes (`||=`, `&&=`, `op=`):** evaluate rvalue (`&&=` narrows target truthy [#2214](https://github.com/rigortype/rigor/issues/2214)), combine via `union(narrow_truthy(curr), rhs)` / `union(narrow_falsey(curr), rhs)` / `curr.send(op, rhs)` (short-circuiting only on proven `Constant` local/ivar without marks or unwritten constant [#3856](https://github.com/rigortype/rigor/issues/3856)), and rebind.

#### Declaration-sourced provenance mark (ADR-58)

[ADR-58](../adr/58-ivar-field-typing.md) separates flow-live `nil` from declaration-sourced `nil` (real type information, but never diagnostic fuel on its own).

- **Carrier:** `Scope` holds a frozen `Set` of `(kind, name)` / `[:global_copy, local, global]` refs (`Scope#declaration_sourced?`), included in `Scope#==` (not `#hash`), obeying ADR-75/ADR-82 (withholds only; never fires).
- **Five establishing transitions:**
  1. `:ivar` — stamped at method entry on ivars seeded from `class_ivars` (dropped on `with_ivar`, intersected by `join`).
  2. `:local` — stamped by `l = @x` (bare read, parens, or `c ? @x : @y` of marked ivars) when `@x` is `:ivar`-marked (dropped on `with_local`, intersected by `join`).
  3. `:global` / `:global_copy` — stamped on `program_global_seeds` ([#1362](https://github.com/rigortype/rigor/issues/1362)) and bare/conditional copies of them.
  4. `:popped_element` ([#3517](https://github.com/rigortype/rigor/issues/3517)) — stamped on `v = xs.pop`, and ([#4207](https://github.com/rigortype/rigor/issues/4207), `UnmatchedCase`) on a local whose only `nil` is the one a `case`/`when` without `else` answers past its last clause when only an untyped part of the subject is left there: the local the `case` value is written to, bare or in parentheses, and one every continuing clause leaves nil-free. Two pseudo-locals carry a mark of this kind and name no binding: `:"case value"` for the value of the `case` just evaluated, dropped by the next `case` or `if`, and `:"elsif chain"` for an `elsif` whose earlier predicates all test its variable. An `if`/`elsif` chain without `else` whose every predicate tests one variable's value or class is read as such a `case`; a lone `if` is not (dropped on `with_local`, `retry`, and writing blocks; intersected by `join`). It is also stamped ([#4367](https://github.com/rigortype/rigor/issues/4367), `UnknownLengthSlice`) on a local written from `recv[0, n]` or `recv.slice(0, n)`, bare or through the arms a `pop` is read through, where `recv` is a core `Array`, a Tuple or a String (literal and refined included), `n` is `Dynamic` or a union of `Dynamic` with non-negative Integers, and no `pre_eval:` or project definer of the method is seen. A slice from 0 is `nil` only for a negative length. The value keeps its `nil`, so only the diagnostic is withheld.
  5. `:gradual_narrowing` ([#2656](https://github.com/rigortype/rigor/issues/2656)) — stamped on locals narrowed by a class guard from `Dynamic` (widens value-pinned parameter members in `call.argument-type-mismatch`, and, where the guard is `Object` or `BasicObject`, withholds the call rules' reports [#4373](https://github.com/rigortype/rigor/issues/4373)). A later predicate keeps it on both edges. An exact test against `Object` or `BasicObject` (`instance_of?`) records `:exact_surface` beside it (`Scope#with_exact_surface`), which makes the call rules judge the receiver again where the test held; a later predicate keeps both, and a join drops the record unless both sides carry it.
- **Shared Set (opposite policy):** [ADR-67](../adr/67-parameter-type-inference.md) `:inferred_param` lives in the same `Set` (`Scope#inferred_param?`), **unions** on `join`, and is **sticky** across `with_local` (cleared only by `without_inferred_param_mark`). `InferredParamGuard.rooted?` traces local/ivar reads, receivers, `Array(x)`, literals, conditionals, and `rescue`/`&&`/`||`.
- **Consumers (`CheckRules::DeclarationSourcedGuard`):** MUST be queried through `DeclarationSourcedGuard` (never `Scope#declaration_sourced?` directly, [#324](https://github.com/rigortype/rigor/issues/324)):

| Rule | Gate | Criterion |
| --- | --- | --- |
| `call.undefined-method` | `UndefinedMethod.finding_for` / `union_undefined_method_diagnostic` (`open_guard_narrowed?`) | Declines on a marked local typed `Object` / `BasicObject`; such a union arm does not count as lacking the method. |
| `call.wrong-arity` | `WrongArity.diagnostic` (`open_guard_narrowed?`) | Declines on a marked receiver typed `Object` / `BasicObject`. |
| `call.argument-type-mismatch` | `ArgumentType.diagnostic` (`open_guard_narrowed?`) | Declines on a marked receiver typed `Object` / `BasicObject`. |
| `call.possible-nil-receiver` | `NilReceiver.diagnostic` (`withholds_nil?`) | Declines on marked `:local` / `:popped_element` (for `:global_copy`, only when file writes to that global carry no `nil`). |
| `call.argument-type-mismatch` | `single_argument_mismatch` / `nil_arg_overload_mismatch` | Declines on marked argument whose type is `nil`. |
| `call.argument-type-mismatch` | `declaration_sourced_nil_only_mismatch?` | Declines when marked **and** rejection is caused solely by `nil` ([#2863](https://github.com/rigortype/rigor/issues/2863)). |
| `call.argument-type-mismatch` | `single_argument_mismatch` / `overload_argument_mismatch` (`written_type`) | Global seed / copy judged by union of file's writes to those globals. |
| `call.argument-type-mismatch` | `single_argument_mismatch` (`declared_only_rejection?`) | Withholds when every rejected member is a declared-only member of a joined global. |
| `def.return-type-mismatch` | `return_type_mismatch_diagnostic` | Global seed / copy judged by file writes; otherwise withheld on `declared_only_rejection?`. |

### Constant Lookup and Cross-File Value Constants

- **Lexical constant lookup (`ExpressionTyper#type_of_constant_read` / `#type_of_constant_path`):**
  0. Leading `::` (`Source::ConstantPath.rooted?`): skips steps 1–3, tries top-level bare name only (same marker governs `Narrowing` [#614](https://github.com/rigortype/rigor/issues/614), [#655](https://github.com/rigortype/rigor/issues/655)).
  1–2. `Module.nesting` from `Reflection.lexical_nesting_chain` (`Scope#lexical_nesting` recorded at declaration entry — compact vs nested [#652](https://github.com/rigortype/rigor/issues/652), rooted header reset [#708](https://github.com/rigortype/rigor/issues/708); `def`/`class <<`/`Class.new` inherit; `discovered_def_nestings` + `DefHandle` rehydration for callee bodies [#681](https://github.com/rigortype/rigor/issues/681), [#707](https://github.com/rigortype/rigor/issues/707); empty `[]` top-level `def` tries top level before caller rungs [#716](https://github.com/rigortype/rigor/issues/716); unrecorded scopes fall back to peeling `self_type`). Census scopes thread the same chain; `ConstantPathWriteNode` keys under resolved leading segments, `self::` under rebound `self` (`Object` bare; dynamic `self` declined [#705](https://github.com/rigortype/rigor/issues/705), [#690](https://github.com/rigortype/rigor/issues/690), [#703](https://github.com/rigortype/rigor/issues/703)).
  3. Ancestors of innermost cresting scope (`ResolutionChain` `:constants` order [#1571](https://github.com/rigortype/rigor/issues/1571); external `include`/`prepend` modules stand for own constants [#1698](https://github.com/rigortype/rigor/issues/1698); stops if RBS ancestry owns name).
  4–6. Bare `<name>`, consulting `Environment#singleton_for_name` then `Environment#constant_for_name`, then `fallback_for`.
- **Cross-file value constants ([#644](https://github.com/rigortype/rigor/issues/644)):**
  - *Publication census:* records every assignment per file (expanded path [#1556](https://github.com/rigortype/rigor/issues/1556), [#1576](https://github.com/rigortype/rigor/issues/1576)) as literal, *memo* (`||=` only), or *unpublishable* ([#3407](https://github.com/rigortype/rigor/issues/3407)); dynamic-base writes file under segment wildcard ([#668](https://github.com/rigortype/rigor/issues/668)). Publishes `Type::Constant[v]` iff written in one file as a frozen scalar (Symbol, Integer, Float, `true`, `false`). Overrides `pre_eval:` on literals; `pre_eval:` retracts if any non-listed file writes the name ([#663](https://github.com/rigortype/rigor/issues/663)).
  - *Written candidate stops the ladder ([#1290](https://github.com/rigortype/rigor/issues/1290)):* any candidate (except the final bare rung) present in `Scope#shadowing_constant_names` (non-`||=` writes) stops the walk and yields `Dynamic[top]` if a lower rung would have answered (else `nil`).
  - *Truthiness withholding (`PublishedConstantGuard.rooted?`):* `Scope#published_constant?` is true when project published the last segment and the file does not assign any name the reference resolves to ([#3437](https://github.com/rigortype/rigor/issues/3437)). Guard walks 1 interprocedural hop under callee's nesting/owner. Copy provenance (`Scope#published_constant_sourced`, union on `join`, [#667](https://github.com/rigortype/rigor/issues/667), [#3443](https://github.com/rigortype/rigor/issues/3443), [#3456](https://github.com/rigortype/rigor/issues/3456)) and same-file aliases (`published_constant_alias_names`) withhold `flow.always-truthy-condition`.
  - *ADR-46 edges:* `constant:<last segment>` recorded before ladder runs; file edge on `in_source_constants` hit; `Incremental.changed_constant_publications` compares descriptors with `eql?`.
- **`Environment#constant_for_name` & `PredefinedConstantRefinements`:** Closed source-enumerated table (no `const_get` on user-spelled names [#680](https://github.com/rigortype/rigor/issues/680); `Acceptance#resolve_class` checks `autoload?` and rescues `StandardError`/`ScriptError`/`SystemExit`).
- **Multi-segment narrowing (`Narrowing#resolve_class_name_lexically`):** applies `Module.nesting` ladder to path class-guards too ([#635](https://github.com/rigortype/rigor/issues/635)).

### Reachability Report Tiers ([ADR-102](../adr/102-unused-code-reachability-report.md))

`rigor unused` (`Analysis::Reachability::Scan` & `Graph`) classifies project-owned declarations into: (1) `candidates` (unreachable; mark-and-sweep), (2) `undecidable` (dynamic `const_get` / `constantize` with literal head/anchored receiver bounds [#1734](https://github.com/rigortype/rigor/issues/1734), [#1761](https://github.com/rigortype/rigor/issues/1761), [#4067](https://github.com/rigortype/rigor/issues/4067)), (3) `test_only` (reachable only from `:test` files), and (4) `namespaces` (unreached parents of reachable declarations). Constant resolution mirrors `Reflection.resolve_constant_type` + trailing segment peel ([#625](https://github.com/rigortype/rigor/issues/625), [#4075](https://github.com/rigortype/rigor/issues/4075)).

### Declaration-Position Overrides, Join, and Scope Index

- **Declaration overrides (`declared_types`):** `ExpressionTyper#type_of` checks `scope.declared_types[node]` first. `ScopeIndexer.index` maps outermost `ClassNode`/`ModuleNode#constant_path` to `Singleton[<qualified-path>]`. Compact headers inside namespaces re-anchor via `DiscoveryIndex#header_anchors` when project source declares the top-level root and not the nested one ([#3538](https://github.com/rigortype/rigor/issues/3538), [#986](https://github.com/rigortype/rigor/issues/986)).
- **Join with nil-injection:** `StatementEvaluator` injects `Constant[nil]` for half-bound names before `Scope#join`. `Inference::UntypedRejoin` ([#1840](https://github.com/rigortype/rigor/issues/1840)) restores an unwritten `Dynamic[top]` local after `if`/`case`/`&&`/`||`/loop merges when the joined type is a union still holding `Dynamic`.
- **Per-Node Scope Index (`ScopeIndexer.index`):** returns identity-keyed `Hash{Prism::Node => Scope}` with seeded `default_scope` as `Hash#default`. Unentered `&&`/`||`/`if`/`unless`/`while`/`until`/`case`/`&&=` and value-position call blocks are evaluated (`NodePropagation`); unentered closures/bodies rebind shadowed locals and captured written locals to `Dynamic[top]` ([#1246](https://github.com/rigortype/rigor/issues/1246), [#1696](https://github.com/rigortype/rigor/issues/1696)). `StatementEvaluator` runs with `tracer: nil`. `skipped_defs:` (an identity set of `DefNode`s, default `nil`) keeps the evaluation from entering those `def`s: the file's tables are still built from them, every other node MUST keep the scope a full index gives it, except that a method return inferred inside a recursion cycle may read `Dynamic[top]` in one and a type in the other, because the return memo depends on which method of the cycle is asked first ([ADR-84](../adr/84-cross-file-return-memo-scoping.md) WD6). A node the index left out answers `nil` (`Hash#default` is `nil`). Only the references ledger passes it.
- **Key-presence re-walk (`KeyPresenceGuard`, [#1703](https://github.com/rigortype/rigor/issues/1703)):** `call.possible-nil-receiver` triggers at most one isolated re-walk per guard-holding file, withholding only when the re-walk strips `nil`.

### Cross-File Method Discovery (ADR-24)

- **`Scope` queries:** `user_def_for`, `user_def_site_for`, `top_level_def_for` (suppression surface), `bindable_top_level_def_for` (declines only in cross-file `opaque_block_self?` blocks; `CallLadder::TopLevelDef` answers `Dynamic[top]` on decline [#2861](https://github.com/rigortype/rigor/issues/2861)), `superclass_of`, `ancestor_name_candidates` (from `discovered_header_nestings` [#682](https://github.com/rigortype/rigor/issues/682), [#728](https://github.com/rigortype/rigor/issues/728)), `includes_of` (search order [#1173](https://github.com/rigortype/rigor/issues/1173)), `discovered_method_visibility`.
- **`Scope::ResolutionChain.for(scope, class_name, side, flavor)`:** CRuby linearisation (`prepend` before class, `include` after, `extend` + concern `ClassMethods` / hook-extended modules on `:singleton`, [#1567](https://github.com/rigortype/rigor/issues/1567), [#1592](https://github.com/rigortype/rigor/issues/1592), [#2992](https://github.com/rigortype/rigor/issues/2992), [#2998](https://github.com/rigortype/rigor/issues/2998), [#3020](https://github.com/rigortype/rigor/issues/3020)). `settle(unknown_for:)` discharges marks via `Relevance.discharged?` (ADR-119 WD2). `spec/rigor/scope/ancestry_walker_detection_spec.rb` pins all walkers.
- **`Inference::DefinerResolution`:** `resolve(scope, class_name, method_name, side, question:, from: 0)` returns `Known`, `UNKNOWN`, or `ABSENT` (call sites MUST be `case/in` with 3 arms, pinned by `definer_resolution_case_in_spec.rb`). Consumed by `OverrideVisibility`/`OverrideSupport`, `VisibilityMismatch`, `SourceArity`, `CallLadder::UserMethod` (instance `:definer`), and `SingletonHookDecline` (singleton). `DefinerResolution.candidate_set` serves definition listing/editing ([ADR-119](../adr/119-discovery-fact-certainty.md) A1–A6, [#3560](https://github.com/rigortype/rigor/issues/3560)).
- **Top-level `def` veto:** `ExpressionTyper` declines binding a top-level `def` when `self_type` answers the name via project ancestors, `Struct`/`Data` members, pre-`::Object` RBS methods, open-names/unnamed-mixin chains ([#2968](https://github.com/rigortype/rigor/issues/2968), [#2994](https://github.com/rigortype/rigor/issues/2994)), or plugin `dynamic_return` / ADR-16 synthetic members ([#963](https://github.com/rigortype/rigor/issues/963)).
- **`class << Const` & block `self` marks:** `class << Const` (or `class << Const = expr`) registers `:singleton` defs under `Const`; `opaque_block_self?` (skipped for `SelfPreservingBlock` [#2861](https://github.com/rigortype/rigor/issues/2861), [#2909](https://github.com/rigortype/rigor/issues/2909)) and `block_self_unknown?` ([#1717](https://github.com/rigortype/rigor/issues/1717)) suppress `self.m` `call.undefined-method` without changing types. `define_method` on `self` narrows the body `self` to `Nominal[X]`, for a literal block and for a literal callable argument ([#2169](https://github.com/rigortype/rigor/issues/2169)) (unless `singleton_class_body?` holds) and drops inherited ivars ([#1695](https://github.com/rigortype/rigor/issues/1695)). `Scope#toplevel?` gates `call.unresolved-toplevel` (declining in `RebindingBlockCallees` [#1817](https://github.com/rigortype/rigor/issues/1817), [#2186](https://github.com/rigortype/rigor/issues/2186)).

### Ruby Refinements (`Module#refine` / `using`) and Local Singleton Defs ([ADR-121](../adr/121-ruby-refinement-typing.md), [#1120](https://github.com/rigortype/rigor/issues/1120))

- **Recording (`Scope::DiscoveryIndex#discovered_refinements`):** records `{refined_class => {method => [modules]}}` (skipping `class_body_refine?` [#1689](https://github.com/rigortype/rigor/issues/1689)), plus `REFINEMENT_WILDCARD` (`"*"`) rows for unread bodies (`RefineCensus`), non-constant targets, and `:refine` literals (`RefineSelf`, [#1796](https://github.com/rigortype/rigor/issues/1796), [#2203](https://github.com/rigortype/rigor/issues/2203)).
- **In-effect tracking (`Inference::InEffectRefinements`):** orders lexical `using`s (expanded via `ResolutionChain` [#1671](https://github.com/rigortype/rigor/issues/1671)), `refine` blocks, `Proc#refined` literals ([#1666](https://github.com/rigortype/rigor/issues/1666)), and plugin `block_as_methods:` `refinements:` ([#1667](https://github.com/rigortype/rigor/issues/1667)). `UNKNOWN` marks unresolvable activations.
- **Diagnostics & Typing:**
  - Visibility rules decline when an in-effect module defines the method or is `opaque_module?` (non-core/non-stdlib undeclared module or targets-wildcard). `call.wrong-arity` / `call.argument-type-mismatch` decline via `refined_redefinition_in_effect?` unless a proven definer (`DefinerResolution` `Known` or `CRubyDefiners` [#1663](https://github.com/rigortype/rigor/issues/1663)) answers ahead of the refinement.
  - `CallLadder::Refined` (`RefinedDispatch.winner`) walks receiver levels, re-types winning project refine bodies (and declines `def.return-type-mismatch` on refine defs), answers `Dynamic[top]` on `UNKNOWN`/opaque/wildcard/`Singleton` hits, and records `refinement:<name>` + `refinement:*`.
  - `sig-gen` skips `refine` bodies ([#1763](https://github.com/rigortype/rigor/issues/1763)).
- **Local singleton `def` (`def o.m`):** `call.undefined-method` declines `o.m` when `def o.m` sits in the same local scope.

### `StatementEvaluator#initialize(on_enter:)`

`on_enter:` (default `nil`) is invoked once at the start of every `evaluate(node)` call with `(node, scope)` and threaded through every recursive `sub_eval`.

## Parameter, Target, Pattern, and Block Binders

- **`MethodParameterBinder.new(environment:, class_path:, singleton:, source_path: nil, scope: nil)`:**
  - Returns ordered `Hash{Symbol => Type}` (anonymous `*`/`**` skipped; missing RBS → `Dynamic[top]`).
  - Unions matching overloads where parameter shapes align (`SlotLanding`, [#2681](https://github.com/rigortype/rigor/issues/2681)); any `(?)` overload forces `Dynamic[top]` ([#1430](https://github.com/rigortype/rigor/issues/1430)); `*rest` → `Array[T]`, `**kw_rest` → `Hash[Symbol, V]`.
  - Overrides on allow-listed RBS-complete ancestors bind via ADR-43 WD8 (except `initialize` and `BasicObject`..`Class`).
  - Path-scoped `Plugin::ProtocolContract`s (ADR-28) override contracted positional slots lazily.
- **Call-Site Argument Shapes (`#call_arg_types` / `#bind_params_from_call_types`, [#1125](https://github.com/rigortype/rigor/issues/1125)):**
  - `f(**h)` with a closed Symbol-keyed `HashShape` passes that shape for keyword binding (literal `**{}` dropped [#3099](https://github.com/rigortype/rigor/issues/3099); open/mixed/dynamic `**` binds with no positional correspondence [#3191](https://github.com/rigortype/rigor/issues/3191)). `**rest` binds leftover closed-shape pairs.
  - Positional splats bind without positional correspondence ([#1237](https://github.com/rigortype/rigor/issues/1237)) unless every splat is a non-`Hash`-element array literal (`*[1, 2]`, [#3157](https://github.com/rigortype/rigor/issues/3157)).
  - `def m(...)` forwards caller `arg_types` (minus named params) across calls.
- **`MultiTargetBinder`:** decomposes `Tuple` element-wise, `Array[T]` to `T` + `Array[T]` rest (marking fixed slots optimistic unless `soften_slots: false`), non-`to_ary` values as `[rhs]` ([#1094](https://github.com/rigortype/rigor/issues/1094)), unions member-wise (softening bare `nil` against non-nil arms), and recurses into `MultiTargetNode`s. Reports `ivars`, `index_targets`, and `non_locals` (`@@c`/`$g` unsoftened [#3122](https://github.com/rigortype/rigor/issues/3122)).
- **Pattern Binding (`case/in`, `expr in pat`, `expr => pat`, [#1122](https://github.com/rigortype/rigor/issues/1122)):** `PatternBindings.apply_in_pattern_bindings` decomposes via `MultiTargetBinder.decompose_slots` (no `[rhs]` wrap, no optimistic marks), reads `deconstruct`/`deconstruct_keys` on `DataInstance`/materialised `StructInstance`/RBS/user defs, narrows opaque subjects to class constraints, distributes unions (omitting provably non-matching members), and omits `nil` fall-through when `CaseMatchNode` lacks `else`.
- **`BlockParameterBinder` & `MethodDispatcher.expected_block_param_types`:**
  - `expected_block_param_types` selects block overload (`block_required: true`), handles `VaryingBlockSupply` (`SlotLanding.range`, keyword-hash tail [#3485](https://github.com/rigortype/rigor/issues/3485)), preserves `self` type args without widening (`SelfSubstitute` [#1130](https://github.com/rigortype/rigor/issues/1130)), and requires `Union` agreement (returns `[]` on miss).
  - `BlockParameterBinder` binds via `SlotLanding.fixed(..., strict: false)`, delegates single-value auto-splat to `BlockAutoSplat` ([#1093](https://github.com/rigortype/rigor/issues/1093), [#1116](https://github.com/rigortype/rigor/issues/1116)), and supports `NumberedParametersNode` (`_1`, `_2`, ...; `_2+` auto-splats [#1108](https://github.com/rigortype/rigor/issues/1108)) and `ItParametersNode` (`it`).
  - `StatementEvaluator` isolates block effects from post-call scope; `ExpressionTyper#call_type_for` types block bodies to pass `block_type:` into `MethodDispatcher`.

## Narrowing

`Rigor::Inference::Narrowing` is a pure module consumed by `StatementEvaluator`:

- **Type-level primitives:** `narrow_truthy`, `narrow_falsey`, `narrow_nil` (`Dynamic`/`Top` → `Constant[nil]`), `narrow_non_nil`, `narrow_equal` / `narrow_not_equal` (trusted literals only, not Float), `narrow_class` / `narrow_not_class` (handles `:unknown` → `Dynamic[top]`, `Singleton` `extend` ancestors [#898](https://github.com/rigortype/rigor/issues/898), `disjoint_nominal_guard?` for `UnreachableClauseCollector` [#1429](https://github.com/rigortype/rigor/issues/1429)).
- **Predicate-level `Narrowing.predicate_scopes(node, scope)` → `[truthy_scope, falsey_scope]`:**
  - `ParenthesesNode`, `StatementsNode` (last stmt), `LocalVariableReadNode`, `GlobalVariableReadNode`, `ConstantReadNode`, `ConstantPathNode` (records `guard_records` for globals/constants).
  - `CallNode` (blockless, non-nil receiver):
    - `recv.nil?` / `recv&.m.nil?`, `!recv` (swaps edges).
    - `is_a?` / `kind_of?` / `instance_of?` (local, ivar, global, constant).
    - `local == literal` / `!=` (attaches `local_binding` or `relational` fact).
    - `empty?` / `any?` / `none?` on `Array` local → `non-empty-array[T]` (`ShapeDispatch` `pop` returns `T` [#3338](https://github.com/rigortype/rigor/issues/3338)).
    - Numeric `<`/`<=`/`>`/`>=`/`between?`/`positive?`/`negative?`/`zero?`/`nonzero?` and `nan?`/`finite?` (ADR-109 WD5).
    - `respond_to?(:sym)` (truthy strips `nil` unless `NilClass` defines `:sym`, and drops `lacks_method?` members).
    - `=~` / `!~` (`RegexGroups.analyze` [#3735](https://github.com/rigortype/rigor/issues/3735), `gated_regex_match_edges` [#1494](https://github.com/rigortype/rigor/issues/1494), `MatchRebinding` frame-slot tracking [#1358](https://github.com/rigortype/rigor/issues/1358)/[#1364](https://github.com/rigortype/rigor/issues/1364)/[#1365](https://github.com/rigortype/rigor/issues/1365), `MatchDataFolding` slices/groups [#1381](https://github.com/rigortype/rigor/issues/1381)/[#4102](https://github.com/rigortype/rigor/issues/4102)).
    - `gets` / `readline` (`LastLine.predicate_scopes` / `ImplicitSelf.reader?` [#1359](https://github.com/rigortype/rigor/issues/1359), [#1415](https://github.com/rigortype/rigor/issues/1415)).
    - `RBS::Extended` `%a{rigor:v1:predicate-if-true|false <target> is <Class>}` (parameter locals and `self` receivers).
    - `recv === target` (Class/Module, Range, Regexp literals [#1955](https://github.com/rigortype/rigor/issues/1955)).
  - `AndNode`, `OrNode`, `IfNode`/`UnlessNode` (capped at `CONDITIONAL_GUARD_DEPTH = 2`, [#1017](https://github.com/rigortype/rigor/issues/1017)).
- **`StatementEvaluator` integration:** `VersionGuard.verdict(predicate)` takes precedence over `Narrowing.predicate_certainty` and ADR-101 (`DeadVersionGuardArms` and `RubyDeprecations` [#1692](https://github.com/rigortype/rigor/issues/1692)).

### Closures, Captures, Mutation Widening, and Narrowing Stores

- **`ClosureEscapeAnalyzer.classify`:** returns `:non_escaping`, `:escaping`, or `:unknown` (projected from object-effects table, plus project `Enumerable` ancestry [#1234](https://github.com/rigortype/rigor/issues/1234)). `:escaping`/`:unknown` attaches `:closure_escape` fact and drops rebound captured locals/ivars/cvars to `Dynamic[top]`; `:non_escaping` (and `Kernel#loop` inside its block [#2925](https://github.com/rigortype/rigor/issues/2925)) runs capped `BodyFixpoint` write-back ([ADR-56](../adr/56-block-captured-local-mutation.md); separate convergence for locals vs ivars/cvars, re-running jointly if coupled).
- **`BlockCallTiming`:** `EXACTLY_ONCE_IMMEDIATE` (`tap`/`then`/`yield_self` on `Kernel` [#1095](https://github.com/rigortype/rigor/issues/1095)) drops normal return when body is `bot` and `never_completes_normally?`; `loop_may_complete?` widens `Kernel#loop` `bot` to `Dynamic[top]` ([#1107](https://github.com/rigortype/rigor/issues/1107)).
- **Repeating blocks & folds ([#587](https://github.com/rigortype/rigor/issues/587), [#617](https://github.com/rigortype/rigor/issues/617), [#1412](https://github.com/rigortype/rigor/issues/1412), [#2123](https://github.com/rigortype/rigor/issues/2123), [#1889](https://github.com/rigortype/rigor/issues/1889)):**
  - `threaded_block_body_type` counts in-place mutations (`SHAPE_MUTATORS`, `CONTENT_WRITE_NODE_CLASSES`).
  - Per-element `Tuple` fold, per-pair `HashShape` fold (`ReceiverBlindBlock`, `transform_keys!` CRuby order), `inject`/`reduce` fold, and generic repeating-block pass (`BlockRepetition.may_repeat?`, `BlockRunCount` [#2301](https://github.com/rigortype/rigor/issues/2301)) lay `BodyFixpoint` + `UnknownStoreWidening` + `UnthreadedRebinds` floors (preserving `OptimisticOrigin` marks; `JumpTargets` joins `next`s).
  - Statement pass on repeating blocks enters with `UnknownStoreWidening` on mutated captures and joins `Dynamic[top]` onto `nil`/`false` sentinel rebinds; `collect_repeated_block_returns` collects later-iteration `return`s.
  - `each_with_object_value` ([#2411](https://github.com/rigortype/rigor/issues/2411)) joins memo stores in value position when `memo_escapes_scan?` is false.
- **Instance-variable & content-mutation widening:**
  - `ReflectiveIvarWrite` ([#1889](https://github.com/rigortype/rigor/issues/1889)), `SelfCallIvarWrites` ([#1596](https://github.com/rigortype/rigor/issues/1596)), `InterveningIvarReset` ([#1963](https://github.com/rigortype/rigor/issues/1963), [#1402](https://github.com/rigortype/rigor/issues/1402)), and `DirectIvarWrites` ([#2039](https://github.com/rigortype/rigor/issues/2039), [#2482](https://github.com/rigortype/rigor/issues/2482)) govern ivar invalidation and ADR-58 mark preservation across calls and conditions.
  - `MutationWidening` / `ContentJoin` / `RewriteMutation` / `SetMutation` / `StringMutation` / `HashLookupMutation`: member-wise union widening ([#645](https://github.com/rigortype/rigor/issues/645)), `:mixed` `Array | Hash` partition ([#631](https://github.com/rigortype/rigor/issues/631)), empty-witness `Difference` preservation ([#936](https://github.com/rigortype/rigor/issues/936)), splice `[]=` ([#1140](https://github.com/rigortype/rigor/issues/1140)), `ElementReadWidening` ([#643](https://github.com/rigortype/rigor/issues/643), [#2363](https://github.com/rigortype/rigor/issues/2363)), gradual/precise `Array`/`Set` re-grow ([#580](https://github.com/rigortype/rigor/issues/580), [#2361](https://github.com/rigortype/rigor/issues/2361)), typed counterpart rewrites `map!`/`collect!`/`flatten!` ([#2427](https://github.com/rigortype/rigor/issues/2427)), `DeepErasure.widen` after mutating blocks ([#2262](https://github.com/rigortype/rigor/issues/2262), [#2287](https://github.com/rigortype/rigor/issues/2287)), `#540` constant/cvar mutation census (`MutatedElementCensus` [#3243](https://github.com/rigortype/rigor/issues/3243)), and `LoopStoreSites` ([#3337](https://github.com/rigortype/rigor/issues/3337)).
  - **Callee, alias, and construction floors:** `CalleeWriteCensus` + `CalleeMutationChain` (64-node cap, [#2104](https://github.com/rigortype/rigor/issues/2104), [#2336](https://github.com/rigortype/rigor/issues/2336), [#2595](https://github.com/rigortype/rigor/issues/2595)), `AliasMutationFloor` ([#2335](https://github.com/rigortype/rigor/issues/2335), [#3534](https://github.com/rigortype/rigor/issues/3534) unique-borrow floor), `OpaqueMutation` + `DeferredMutation` ([#3340](https://github.com/rigortype/rigor/issues/3340)), `:synthesised`/`:grown` construction facts ([#2555](https://github.com/rigortype/rigor/issues/2555)), and `RemoverNarrowing` ([#2608](https://github.com/rigortype/rigor/issues/2608)).
  - **Compound expression & index `||=` rules:** `ExpressionTyper` types variable and index compound writes (`h[k] op= v`) identically to `StatementEvaluator`, withholding unbound `||=` memo optimism for `bot`/falsey rvalues, bound constants, repeating-block sites (`RepeatedOrWrites.sites`), and straight-line previously-filled sites ([#1885](https://github.com/rigortype/rigor/issues/1885)).
- **Scope-carried narrowing stores:**
  - `indexed_narrowing` (`h[k] ||= default` for single literal key on `Hash`/`Array`; invalidated per key or receiver-wide by `IndexedNarrowing.invalidate_indexed_write` [#1218](https://github.com/rigortype/rigor/issues/1218)).
  - `method_chain_narrowing` (single-hop no-arg chains; kept across `ChainReadStability.stable_read?` calls [#3807](https://github.com/rigortype/rigor/issues/3807), invalidated on writes/non-repeatable calls [#2693](https://github.com/rigortype/rigor/issues/2693)).
  - `constant_narrowing`, `guard_records`, and `bot_guard_classes` ([#1429](https://github.com/rigortype/rigor/issues/1429), [#1446](https://github.com/rigortype/rigor/issues/1446)): reverted by `Scope#forget_guard_narrowings` wherever `GuardRebinding.may_rebind?` holds.

## Special variables

[`global-variables.md`](../type-specification/global-variables.md) binds the observable contract. Every special variable is a key of `Scope#globals`:

| Variable(s) | Slot | Seed | Bound by | Forgotten by |
| --- | --- | --- | --- | --- |
| `$~`, `$&`, `` $` ``, `$'`, `$+`, `$1..$N` | Method frame (`MatchRebinding::Frame`) | None (`$N`/back-refs read `String \| nil`) | `Narrowing::RegexMatch` (`=~`, `!~`, `when /re/`, `MatchWriteNode`), `$~` write | `Scope#forget_match_globals` (before match, `MatchRebinding.block_entry`, statement/operand rebinds) |
| `$_` | Method frame (`Frame`) | None | `LastLine.predicate_scopes` (`gets`/`readline`), `$_` write | `Scope#forget_last_line` (`LastLine.may_set?` / `block_entry`), `Scope#join` on disagreement |
| `$!`, `$@` | Rescue frame | None | `ErrorInfo.rescue_entry` / `.modifier_entry` (unless `ErrorInfo.guarded?`) | `ErrorInfo.restore`, `EnsureNode`, definer/root/closure entries |
| `$?` | Thread | None (`Process.last_status` falls back to `process.rbs`) | `LastStatus.after` (unless `clears_last_status`) | `ErrorInfo.rescue_entry`, retried body, `EnsureNode` restore, `Scope#join` with unbound, thread/ractor root & closure entries (kept in fiber root) |
| Core/stdlib declared globals (non-separators) | Process | `program_global_seeds` (non-`nil` RBS + file writes, ADR-58 `:global` mark) | Write (`Scope#with_global`), guard (`with_guarded_global`) | `Scope#forget_guard_narrowings` (reverts guard only; `$stdout`/`$>` cross-invalidate) |
| Separators (`$/`, `$,`, `$;`, `$\`, `$-0`, `$-F`, `$-i`) & project/user globals | Process | File writes only (no mark) | Write, guard | `Scope#forget_guard_narrowings` |

Every block entry runs `MatchRebinding.block_entry` (`GuardRebinding.block_entry` → `FreshFrameBlocks.entry` or `closure_entry` + `LastLine.block_entry` + match-global rule). `CheckRules::SpecialGlobalWrite` checks writes using `SpecialGlobalSetters` and `GlobalWriteCensus`.

## Environment Surface

`Rigor::Environment` exposes `class_registry`, `rbs_loader`, `project_patched_methods`, `dependency_source_index`, `synthetic_method_index`, `plugin_registry`, and `hkt_registry`:

- **`ClassRegistry`:** MUST always register `Integer`, `Float`, `String`, `Symbol`, `NilClass`, `TrueClass`, `FalseClass`, `Object`, `BasicObject`.
- **`RbsLoader`:** exposes `class_known?`, `class_ordering` (`:equal`, `:subclass`, `:superclass`, `:disjoint`, `:unknown`), `instance_method`, `singleton_method`, `libraries`, `signature_paths`. Unknown libraries and missing paths fail soft.
  - *Loader hygiene & overlays:* shadowed-library elision (`bigdecimal-math`), `UNSOUND_CORE_SHIMS` unloading (`rbs` `enumerable.rbs` [#1109](https://github.com/rigortype/rigor/issues/1109)), `LIBRARY_SUPPLEMENT_*` gating, `RBS_LINE_CORE_OVERLAYS` (`hash_rbs3.rbs`, `enumerable_minmax_by.rbs`; the Ruby 4.1 additions rbs 4.4.0 declares itself, below 4.4 only [#4177](https://github.com/rigortype/rigor/issues/4177); `json_fragment.rbs`, from 4.3 only, where `JSON::Fragment` is declared [#4347](https://github.com/rigortype/rigor/issues/4347)), `CoreContinuationOverlays` (`range_percent.rbs`, `io_buffer_rbs44.rbs`, `io_buffer_offsets.rbs`, `proc_rbs44.rbs`, `ruby_vm_to_binary.rbs`, `ruby_vm_runtime_stats.rbs`, `ractor_port_timeout.rbs`, `enumerator_lazy_tap_each.rbs` / `enumerator_lazy_tap_each_rbs35.rbs`: each of these `| ...` continuation or parameter-default-matched overlays, and no other, loads only where the core being loaded, `core_root:` included, declares every method it continues or matches its `Enumerator::Lazy` parameter default [#4189](https://github.com/rigortype/rigor/issues/4189), [#4198](https://github.com/rigortype/rigor/issues/4198), [#4200](https://github.com/rigortype/rigor/issues/4200), [#4399](https://github.com/rigortype/rigor/issues/4399)), `PRISM_LINE_VENDORED_DIRS` (`prism/`), `RequiredFeatures::VENDORED_DIRS` (`prime` + `GatedSignaturePlan` [#1700](https://github.com/rigortype/rigor/issues/1700), [#1713](https://github.com/rigortype/rigor/issues/1713)), `AnalyzerGemLines` mismatch opening ([#4110](https://github.com/rigortype/rigor/issues/4110)), `RbsCollectionDiscovery` (skipping `DEFAULT_LIBRARIES`, ungated vendored dirs, `ProjectPathGems` [#2441](https://github.com/rigortype/rigor/issues/2441), `_`-prefixed dirs [#3030](https://github.com/rigortype/rigor/issues/3030), `signature_paths:` copies; loading `stdlib` entries [#2946](https://github.com/rigortype/rigor/issues/2946); subordinate `BundleSigDiscovery` copies [#2978](https://github.com/rigortype/rigor/issues/2978)), `VendoredSignaturePlan` ([#2470](https://github.com/rigortype/rigor/issues/2470)), `gem_overlay` deferred stand-down ([#2974](https://github.com/rigortype/rigor/issues/2974), `addressable` [#2857](https://github.com/rigortype/rigor/issues/2857)), `InlineGenericParams` ([#3812](https://github.com/rigortype/rigor/issues/3812)), and `enumerable.rbs` / `proc.rbs` core overlays.
- **Queries & Factories:** `nominal_for_name`, `singleton_for_name`, `class_known?`, `Environment.default` (RBS core), `Environment.new` (RBS-blind), `Environment.for_project` (merges `DEFAULT_LIBRARIES`, fresh per call).
- **`ProjectPatchedMethods` ([ADR-17](../adr/17-monkey-patch-pre-evaluation.md)):** tracks `pre_eval:` defs, aliases ([#1702](https://github.com/rigortype/rigor/issues/1702)), visibilities, `module_function` copies ([#3056](https://github.com/rigortype/rigor/issues/3056), [#2108](https://github.com/rigortype/rigor/issues/2108)), and `include`/`prepend` mixins ([#1708](https://github.com/rigortype/rigor/issues/1708)), enforcing `#callable?` visibility.
- **`Plugin::Registry` & Open Receivers:** `GEM_OVERLAY_OPEN_RECEIVERS` (gated on `activesupport` overlay [#632](https://github.com/rigortype/rigor/issues/632)), `CORE_OVERLAY_OPEN_RECEIVERS` (`OpenStruct` [#1456](https://github.com/rigortype/rigor/issues/1456)), `ruby_library_reopen?` ([#2174](https://github.com/rigortype/rigor/issues/2174)), `skeleton_receiver?` / `skeleton_ancestor?` for the classes of `data/builtins/skeleton_classes.yml` and the classes whose RBS superclass chain holds one ([#4310](https://github.com/rigortype/rigor/issues/4310); both the RBS return and block-parameter lookups ask `Environment::SkeletonClasses.unreachable_inherited?` and refuse a private method such a class only inherits, keeping a `Kernel` signature with a `bot` overload on an implicit or `self` receiver; see [`rbs-compatible-types.md`](../type-specification/rbs-compatible-types.md) § "Skeleton declarations").
- **`Environment#hkt_registry` ([ADR-20](../adr/20-lightweight-hkt.md)):** merges `HktBuiltins` < plugin overlay < user `.rbs` overlay + recursive `type`-alias scan. Rescues overlay/scan failures (`hkt_scan_failure`) and drains across workers (`rbs.coverage.hkt-scan-failed`, [#784](https://github.com/rigortype/rigor/issues/784), [#791](https://github.com/rigortype/rigor/issues/791), [#798](https://github.com/rigortype/rigor/issues/798)); every run demands it over the whole project's file list.
- **Plugin inputs:** `source_rbs_synthesizer:` (ADR-32, memoised by content SHA + `PluginEntry`, drops empty `use Foo::*` [#2542](https://github.com/rigortype/rigor/issues/2542)) and `block_as_methods:` (ADR-16 Tier A `self_type` narrowing).

## Determinism and Caching

- `Scope#type_of` MUST be deterministic for `(scope, node)` under the same ambient inputs.
- Caches MUST key on scope **identity** (`equal?`) + ambient inputs, NEVER on `Scope#==` (which ignores `source_path`, `discovery_index`, `lexical_nesting`, block-self/singleton-body marks, `match_frame`, `declared_refinements`, `construction_facts`, and optimistic marks).

## Stability and Versioning

**Stable within a major version:** `Scope#type_of` shape, `Scope.empty(environment:)`, `Scope#join` semantics, fail-soft `Dynamic[top]`, `FallbackTracer` / `Fallback` protocol, minimum `ClassRegistry` classes, `Rigor::AST::Node` / `TypeNode`, and the method-dispatch boundary.

**Out of stability contract:** exact Prism node catalogue, internal `Scope` layout/caching, `FactStore` / `RbsLoader` cache schemas, and capability/projection surfaces pending ADR-3.

## Related Documents

- [`docs/internal-spec/internal-type-api.md`](internal-type-api.md) — type-object public contract.
- [`docs/internal-spec/implementation-expectations.md`](implementation-expectations.md) — engine-surface contract.
- [`docs/adr/4-type-inference-engine.md`](../adr/4-type-inference-engine.md) — design rationale and slice roadmap.
- [`docs/adr/3-type-representation.md`](../adr/3-type-representation.md) — type-object representation.
- [`docs/adr/43-rbs-complete-ancestor-resolution.md`](../adr/43-rbs-complete-ancestor-resolution.md) — allow-listed inherited-method resolution.
- [`docs/type-specification/relations-and-certainty.md`](../type-specification/relations-and-certainty.md) — subtyping, consistency, trinary semantics.
- [`docs/type-specification/value-lattice.md`](../type-specification/value-lattice.md) — `Dynamic[T]` algebra.
- [`docs/type-specification/control-flow-analysis.md`](../type-specification/control-flow-analysis.md) — narrowing specification.
