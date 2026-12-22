# Macro / DSL Expansion Substrate

The **macro substrate** is the family of plugin-manifest value objects teaching Rigor the call shapes a metaprogramming library exposes (`define_method`, `class_eval`, `const_missing`, enum DSLs) that cannot be seen from static source alone ([ADR-16](../adr/16-macro-expansion.md), [ADR-18](../adr/18-substrate-per-call-site-return-type.md), [ADR-36](../adr/36-mangrove-enum-nested-class-emission.md)).

This document specifies the **plugin-author-facing value-object shapes**: fields, types, validation, and identity/immutability contracts. Engine-side consumption (dispatcher synthetic-method tier and `Environment#synthetic_method_index`) is normative in [`inference-engine.md`](inference-engine.md).

The four call-shape classes live under `Rigor::Plugin::Macro` (`lib/rigor/plugin/macro/`) and are declared via [`Manifest`](plugin.md#rigorpluginmanifest) slots (`block_as_methods:`, `heredoc_templates:`, `trait_registries:`, `nested_class_templates:`). Demand-gated Tier D (**template units**, `#392`) uses `Rigor::Plugin::TemplateUnit` (`lib/rigor/plugin/template_unit.rb`), specified in [Template units](#template-units--templateunit-template_globs--template_units_for_file-392).

## Common value-object contract

Every macro value object MUST satisfy:

- **Frozen at construction:** all fields are dup-frozen in `#initialize`, the instance itself is frozen, and `Ractor.shareable?` MUST be `true` (ADR-15 Phase 1).
- **Validated at construction:** invalid fields MUST raise `ArgumentError` at manifest-build time, never fail silently at scan time. `Manifest` slots re-validate entry classes.
- **Value identity:** `#==` / `#eql?` / `#hash` compare by field value (typically via canonical `#to_h`).
- **`#to_h` cache stability:** every class exposes a string-keyed `#to_h` folded into `Manifest#to_h` for cache keys.

### `receiver_constraint` matching

Every tier carries `receiver_constraint` (a fully-qualified class/module name):

- **Instance / general receivers:** matches when the call's lexical receiver class equals or inherits from `receiver_constraint` via `Environment#class_ordering`.
- **`Singleton[X]` receivers (class-level DSL calls):** also consults `extend` edges in singleton-ancestor search order (`scope.discovered_extends` nearest-first, then discovered superclass chain, including RBS-declared `extend`s surfaced by `Environment#singleton_extended_modules`), firing when the resolving module equals `receiver_constraint` and defines `method_name`.

#### Singleton-def shadowing

The class's own singleton `def`s precede every `extend` edge, but only once executed (`sig { ... }; def self.sig` still binds `T::Sig`):

- `Scope#singleton_def_shadows_call?` consults `discovered_deferred_ranges` (per-file def / block / lambda body ranges).
- A call inside a deferred range is shadowed iff any same-name, same-owner `def` is known (already discovered or recorded by a row the site table missed).
- An eager class-body call is shadowed only by a same-name, same-owner `def` whose byte start offset precedes it (earliest matching `def` decides; rows carry the qualified owner).
- `def`s nested inside deferred ranges install at invocation time and are excluded from ordering; `module_function` rows model the mode toggle and `module_function :x` retro-install at the call site.
- A cross-file `def` and an unseen file both count as shadowed (conservative, avoiding invented diagnostics).

#### Eagerly-evaluated bodies, `cref`, and `self` splits

Eager bodies (`Const = Class.new { ... }`, `class_eval`-family, `instance_eval`-family) are not deferred ranges; their context rules govern all discovery walks:

- **`class_eval` / `module_eval`:** two-context split — `Module.nesting` (`cref`) stays lexical (`class`/`module`/constant writes file under the lexical namespace), while `def`s, visibilities, and extends bind to a nameable receiver. Inside an eval body `self` is the receiver, so nested `self.class_eval`, bare `class_eval`, or `self::X.class_eval` resolves against the enclosing receiver; a constant receiver (`Y.class_eval`) resolves through `Module.nesting` (the first `<rung>::X` declared in the file wins, innermost first; a shadow no rung declares files as written).
- **`class <<` bodies:** `self` is the singleton. `self::X` reads and `self::X` / bare constant writes land on the singleton's constant table and decline. Bare `class D` inside `class <<` opens `#<singleton>::D`, so every discovery walk (methods, singleton defs, visibilities, includes/extends, superclasses, def nestings, ivars, member layouts) files under no class, and declaration/discovery producers (`discovered_classes`, `class_sources`, `declared_types`, `local_constant_names`) register no `C::D` / `C::K` (preventing `ScopeIndexer::ConstantTables.known_namespace?` cross-contamination). Explicit-base paths (`::T`, `C::D`, `Foo::Bar`, `::K =`, `C::K =`) resolve lexically and re-anchor under the compact-header approximation. The `class << expr` expression itself evaluates in the enclosing context; `class << self` inside a singleton opens `#<Class:#<Class:C>>` (unnameable).
- **Eval / meta blocks inside `class <<`:** keep `cref` while rebinding `self`, so a `self::`-anchored eval receiver declines in all consumer walks, and a bare/`self` receiver under `class << <non-self>` names nothing.
- **`instance_eval` / `instance_exec`:** rebinds `self` to the receiver (`extend M`, `include M`), while the default definee becomes the receiver's singleton (`def m`, keyword `alias`/`undef` bind singleton-side via a separate `defs_singleton` flag), leaving `define_method`, `attr_*`, `alias_method`, and visibility on the receiver's instance surface. `define_method` bodies and unnamed `Class.new { ... }` blocks walk ownerless. Inside an already-singleton body, bare/`self` `instance_eval` re-evaluates the same singleton `self` (`define_method`/`include`/`extend` land on the singleton's instance surface), while `def`/`alias` bind on `#<Class:#<Class:S>>` (marked `:unnameable`, leaves declined).
- **Meta-new blocks (`K = Class.new { ... }`):** rebinds `self` to `K` (`def`, `alias`, mixin, and `self::`-anchored facts attribute to `K`; factory receiver/arguments evaluate in the enclosing context). `Module.nesting` stays lexical, so a nested `class`/`module` keeps the enclosing `cref` (and declines under `class <<`).

## Tier A — `BlockAsMethod` (`block_as_methods:`)

Block passed to a class-level DSL call runs with `self` typed per `self_type` (e.g. Sinatra `get '/path' { ... }`). Applies in statement position, assignment values, and unentered value positions (call arguments, keyword arguments, receiver chains) via the scope indexer's unentered-block walk ([`inference-engine.md`](inference-engine.md)). A `:receiver_instance` block in a class body also joins the ADR-58 ivar census as an instance method body (#1768).

| Field | Type | Notes |
| --- | --- | --- |
| `receiver_constraint` | non-empty `String` | FQ class name the call's lexical receiver must be or inherit from. |
| `method_names` | non-empty `Array<Symbol>` | DSL method names (coerced from `Symbol` / non-empty `String`). |
| `self_type` | `Symbol` or `String` | `:receiver_instance` (default) binds `Nominal[receiver class]`. `"Foo::Bar"` binds `Nominal[Foo::Bar]` and additionally matches `Nominal[Y ≤ receiver_constraint]` receivers. `"singleton(Foo::Bar)"` binds `Singleton[Foo::Bar]` and matches `Singleton` receivers only. `:lexical` (#1667) preserves caller's `self` (stays unknown if caller `self` is unknown, #1717) and matches both `Singleton` and `Nominal[Y ≤ receiver_constraint]`. `:receiver_singleton` and `:dsl_recorder` are reserved, not yet accepted. |
| `refinements` | `Array<String>` | Default `[]` (#1667, ADR-121 WD5). FQ module names applied via `Proc#refined`, appended after the block's lexical refinements in declared order (last wins; nested blocks inherit). Only the first matching entry applies to a call. Part of `to_h`, `==`, and `hash`. |

Top-level implicit-self calls match on `Object`; `receiver_constraint: "Object"` matches every receiver (including project classes without an explicit superclass).

## Tier C — `HeredocTemplate` (`heredoc_templates:`)

Class-level call `<receiver_constraint>.<method_name>(name_arg, ...)` emits synthetic methods on the calling class interpolating the literal Symbol at `symbol_arg_position` (e.g. `attribute :name, T`, `has_one_attached :avatar`).

| Field | Type | Notes |
| --- | --- | --- |
| `receiver_constraint` | non-empty `String` | FQ class name (equals-or-inherits). |
| `method_name` | `Symbol` | DSL method (from `Symbol` / non-empty `String`). |
| `symbol_arg_position` | `Integer >= 0` | Default `0`. Argument index of the literal Symbol interpolated as `name`. |
| `emit` | `Array<Emit>` | Instance methods to synthesise (coerced from `Hash`). |
| `class_level_emit` | `Array<Emit>` | Singleton (class-level) methods to synthesise (coerced from `Hash`). |

`NAME_PLACEHOLDER` is the literal `"#{name}"` token interpolated in `Emit#name`.

### `HeredocTemplate::Emit`

| Field | Type | Notes |
| --- | --- | --- |
| `name` | non-empty `String` | Method name template (interpolating `"#{name}"`). |
| `returns` | non-empty `String` or `nil` | Declared return type name, resolved via `Environment#nominal_for_name`. Falls back to `Dynamic[top]` (ADR-16 WD13) when both `returns` and `returns_from_arg` are `nil`. |
| `returns_from_arg` | `ReturnsFromArg` or `nil` | Per-call-site return type (ADR-18), coerced from `Hash`. |

### `HeredocTemplate::ReturnsFromArg` (ADR-18)

Sibling class of `Emit` under `HeredocTemplate` referencing a cross-plugin [`FactStore`](../adr/9-cross-plugin-api.md) channel (`returns_from_arg: { position: 1, lookup_via: { plugin_id: "dry-types", fact: :dry_type_aliases } }`). `.coerce(value)` accepts a `Hash` (requiring `lookup_via:` Hash), `ReturnsFromArg`, or `nil`, raising otherwise.

| Field | Type | Notes |
| --- | --- | --- |
| `position` | `Integer >= 0` | Call-site argument index whose source representation is the lookup key. |
| `plugin_id` | non-empty `String` | Producing plugin (from `lookup_via:`). |
| `fact` | `Symbol` | Fact name in that plugin's `FactStore` bucket (from `lookup_via:`). |

## Tier B — `TraitRegistry` (`trait_registries:`)

Class-level call `<receiver_constraint>.<method_name>(:trait_a, :trait_b, ...)` includes `modules_by_symbol[sym]` plus `always_included` on the calling class (e.g. `devise :database_authenticatable, :recoverable`).

| Field | Type | Notes |
| --- | --- | --- |
| `receiver_constraint` | non-empty `String` | FQ class name (equals-or-inherits). |
| `method_name` | `Symbol` | DSL method (e.g. `:devise`). |
| `symbol_arg_position` | `:rest` or `Integer >= 0` | `:rest` (default, only form honoured by scanner) treats all positional Symbol args as traits; `Integer` is reserved. |
| `modules_by_symbol` | `Hash<Symbol, String>` | Trait symbol to FQ module name. Unrecognised symbols fall through and emit a `macro.tier_b.unknown-trait` `:info` marker. |
| `always_included` | `Array<String>` | FQ module names added at every matching call site. |

`#module_for(symbol)` returns the FQ module name or `nil`. Tier B replays the included modules' authored RBS return types rather than flooring to `Dynamic[T]` (ADR-5).

### Tier B pre-pass environment

Exploding trait modules reads `Runner::ScanEnvironment#rbs_loader` and `#class_ordering` from a separate environment built **without** `synthetic_method_index:`:

- **Lazy & conditional:** built only when a loaded plugin registers a trait registry, and only on the first matching call site (projects without the `method_name` text parse nothing).
- **Fail-soft:** build failures or missing trait-module RBS skip silently (`SyntheticMethodScanner.scan(environment: nil)` returns an empty index for registry-only scans).
- **Divergence caveats:** `source_rbs_synthesizer`s re-run for it; in pool mode, coordinator `#prepare` signatures are absent; in LSP mode, `source_files:` are absent. A module present in one environment and absent in the other yields no emission or falls back to `Dynamic[top]` on `origin_module` lookup.

### Which trait-module methods Tier B synthesises

A method from a trait module's RBS instance definition is kept only when **all** hold:

1. Its `defined_in` owner is the module itself or one of its own `include`/`prepend` ancestors (excluding `ActiveRecord::Base` self-type methods or `Object`/`Kernel` methods).
2. It is public.
3. The project does not declare that name on the class — any reopening writing `def`, `alias`/`alias_method`, `attr_*`, `define_method`, or `delegate`, or any project module the class includes/prepends (followed through its own `include`/`prepend`, matched by name or `::`-suffix, regardless of `include` order relative to the DSL call). Declining delegates to lower dispatch tiers and keeps `SourceArity#project_patched?` (`call.wrong-arity` stand-down) from firing on the class's own `def`.

The index is digested for `--incremental` (`synthetic_surface_digest`, [`cache.md`](cache.md)).

## Nested-class tier — `NestedClassTemplate` (`nested_class_templates:`, ADR-36)

Synthesises nested subclasses declared by an enum-shaped block DSL (e.g. Mangrove's `variants do variant Circle, Float end` → `Shape::Circle < Shape` with `#inner : Float`).

| Field | Type | Notes |
| --- | --- | --- |
| `receiver_constraint` | non-empty `String` | FQ module name the enclosing class must `extend` (e.g. `"Mangrove::Enum"`). |
| `block_method` | `Symbol` | Enclosing DSL block. Default `:variants`. |
| `variant_method` | `Symbol` | Declaration call inside block. Default `:variant`. |
| `symbol_arg_position` | `Integer >= 0` | Default `0`. Argument index whose literal constant names the nested subclass. |
| `inner_arg_position` | `Integer >= 0` | Default `1`. Argument index whose type expression becomes `#inner`'s return type (non-constant degrades to `Dynamic[top]`). |
| `inner_reader` | `Symbol` | Payload reader synthesised on each variant subclass. Default `:inner`. |

`sealed`-parent `is_a?` cross-variant exhaustiveness (ADR-36 WD3) is the deferred ceiling.

## Implementation status

| Tier | Class | Manifest slot | Engine status |
| --- | --- | --- | --- |
| A | `BlockAsMethod` | `block_as_methods:` | Live (`rigor-sinatra`). |
| B | `TraitRegistry` | `trait_registries:` | Live (`rigor-devise`). |
| C | `HeredocTemplate` (+ `Emit` / `ReturnsFromArg`) | `heredoc_templates:` | Live (`rigor-dry-struct` / `rigor-dry-types`); `returns_from_arg` per ADR-18. |
| nested-class | `NestedClassTemplate` | `nested_class_templates:` | Live, Slice A (`rigor-mangrove`); sealed-parent exhaustiveness deferred. |
| D | `TemplateUnit` | `template_globs:` + `#template_units_for_file` | Live (#392, `spec/fixtures/template_units` fixture; ERB in `rigor-actionpack` #393). |

Per [ADR-16 WD13](../adr/16-macro-expansion.md), substrate output ships at a **floor** (clean parse + identifier resolution), with precise return types layered per tier (`Environment#nominal_for_name`, ADR-13 `TypeNodeResolver`).

## Drift-pin status

[`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb) pins runtime instance-method sets for `BlockAsMethod`, `HeredocTemplate`, `HeredocTemplate::Emit`, `HeredocTemplate::ReturnsFromArg` (`PLUGIN_MACRO_HEREDOC_TEMPLATE_RETURNS_FROM_ARG_INSTANCE`), `TraitRegistry`, `NestedClassTemplate` (`PLUGIN_MACRO_NESTED_CLASS_TEMPLATE_INSTANCE`), and `Rigor::Plugin::TemplateUnit` (`PLUGIN_TEMPLATE_UNIT_INSTANCE`). None carry `sig/rigor/*.rbs` signatures yet.

## Template units — `TemplateUnit` (`template_globs:` + `#template_units_for_file`, #392)

Revived [ADR-16](../adr/16-macro-expansion.md) Tier D: a **claim plus a hook** running a source transform with a line map ahead of parsing.

| Surface | Shape | Role |
| --- | --- | --- |
| `Manifest#template_globs` | `Array<String>` | Project-relative globs claimed by the plugin (absolute globs and `..` segments refused at manifest-build time). |
| `Base#template_units_for_file(path:, source:)` | `-> Array<TemplateUnit>` | Transform hook called once per matched file on the parent before analysis; `[]` declines the file. |

- **Path contract:** returned units MUST satisfy `unit.path == path` (refused otherwise).
- **Failure isolation ([ADR-2](../adr/2-extension-api.md)):** transforms that raise, unreadable templates, and wrong-path units each emit one `:plugin_loader` `runtime-error` diagnostic at the template file, contribute no unit, and let the run continue.
- **Collisions:** units sharing `logical_name` across different paths union under one `view:` key; duplicate `path` claims drop later plugins in registration order (first claim wins).

### `TemplateUnit`

`Rigor::Plugin::TemplateUnit.new(logical_name:, path:, ruby_source:, line_map: {}, self_type: nil, locals: {}, ivar_seeds: {}, transform_id: nil, suppressed_rules: [])`

Satisfies the common value-object contract (frozen, validated at construction with `ArgumentError`, value identity, `#to_h` round-trip) and is **`Marshal`-clean** for the fork pool.

| Field | Type | Notes |
| --- | --- | --- |
| `logical_name` | non-empty `String` | Handler-independent name (e.g. `users/show.html`); spells `view:<logical_name>`. |
| `path` | non-empty `String` | Project-relative template path; used in diagnostics and `Runner#effect_sources`. |
| `ruby_source` | `String` | Compiled Ruby parsed as a file (not wrapped in `class ... def`). |
| `line_map` | `Hash<Integer, Integer>` | `{ ruby_source_line => template_line }`, 1-based on both sides (non-positive raises). Empty map = identity. |
| `self_type` | `String?` | FQ class for body `self` and implicit-self resolution. |
| `locals` | `Hash<String, String>` | `{ name => type_name }` render-site parameters. |
| `ivar_seeds` | `Hash<String, String>` | `{ "@name" => type_name }` assigns from rendering action. |
| `transform_id` | `String?` | Compiler identity (e.g. `"erubi-1.13"`); defaults to `<plugin_id>@<version>`. |
| `suppressed_rules` | `Array<String>` | Rule-id prefixes dropped for this unit's diagnostics (#393). |

Unresolvable type names in `self_type`, `locals`, or `ivar_seeds` bind to `Dynamic[top]` (never left unbound, avoiding spurious `call.unresolved-toplevel` noise, [ADR-5](../adr/5-robustness-principle.md)).

### Positions

- `ruby_source` is parsed as-is under a per-file `Scope` seeded via `StatementEvaluator#build_method_entry_scope` (`self_type`, `locals`, `ivar_seeds`).
- `locals:` names are passed to Prism as enclosing `scopes:` so bare local references parse as local reads rather than method calls.
- `Analysis::TemplateUnits#remap` re-points diagnostics through `line_map` (file path is already the template's). When `line_map` is non-empty, column resets to `1` and unmapped lines anchor at the nearest preceding mapped line (or line `1` if none). When `line_map` is empty, positions pass through untouched.

### Rule posture (#393)

`suppressed_rules:` lists dotted rule-family prefixes (`"call."`) or exact rule IDs matched via `String#start_with?` and dropped by `Analysis::TemplateUnits#remap` before leaving the parent (default `[]`). Unlike `disable:`, suppression is scoped to the unit rather than `.rb` files, and rides the unit digest. (`rigor-actionpack` declares `["call.", "flow."]`).

### Effects, cache and the pool

- **Effect unit:** one `view:<logical_name>` unit per file (`Effects::Scanner#scan_template_unit`), traced back to `path` via `Runner#effect_sources` and selected in `effects.envelopes:` via `MethodKey.envelope_owner`.
- **Cache identity:** unit digest is `ruby_source` bytes + `transform_id` + `TemplateUnit::SYNTHESIS_VERSION`. When any plugin claims a glob:
  - ADR-45 run-result key adds a `template-units` `configs:` slot hashing claimed globs, unit digests, and failures (so the ADR-87 boot-slim probe misses rather than serving stale rows).
  - Read templates (successes and failures) join the dependency descriptor as `:stat` file rows.
  - Every claimed `template_globs:` pattern joins as a `:names` glob row (#979, detecting newly appearing templates).
- **Fork pool:** index is built on the parent and inherited by `WorkerSession`, keeping pooled and sequential output identical.
- **`--incremental`:** units do not participate in ADR-46 dependent closures and are always re-analysed (`Runner#target_files` narrows `.rb` files first then appends units; `IncrementalSession` excludes unit paths from `@analyzed`).
- **Editor mode:** single-buffer publish (`buffer:` without closure) analyses only the requested buffer (using `BufferBinding` bytes when the buffer is a template via `--tmp-file` / `--instead-of`); `--incremental --tmp-file` analyses all units.
- **Carrying the index (#1038, #1047):** `Analysis::ProjectScan` carries the compiled index so `LanguageServer::ProjectContext` passes it via `TemplateUnits.collect(previous:)`, re-expanding globs and revalidating surviving templates with `Cache::FileDigest.stat_fresh?` inside `Cache::FileDigest.with_run` (`ProjectPrePasses#build_template_units`). Declined/errored templates are re-offered each pass. Root, glob, or glob-claiming-plugin changes rebuild the whole index; editing, adding, or deleting any claimed template on disk rebuilds that plugin's claim wholesale (because transforms like `rigor-actionpack` may read sibling templates). `Plugin::Base#template_units_pass_started` notifies plugins once per pass. Editor buffer bytes are always recompiled on publish and never enter the shared index; CLI runs pass no `previous:`.
- **Path spellings:** `Analysis::TemplateUnitPaths` normalises absolute, `./`, `../`, and symlinked paths (walking symlinks to nearest existing ancestor) to project-relative `Dir.glob(base:)` keys; paths remaining absolute after reduction are outside the project and declined.
- **Position probes (`rigor type-of`, #1040):** `Analysis::TemplateUnitPositions` maps template positions to compiled nodes via the inverse map:
  - *Lines:* template line maps to the set of compiled lines with that `template_line`.
  - *Columns:* resolves via the unique **longest verbatim run** matching the byte at the template column across those lines, provided the deepest node lies wholly inside the run on one line and no rival placement's node lies inside its own run outside the winning span (repeats inside the winning run are exempt).
  - *Hoisted text:* includes string literals on the nearest non-blank compiled line above the template line's compiled lines (handling ERB leading-text hoisting).
  - Bare `FILE:LINE` filters expressions to those whose exact `FILE:LINE:COL` round-trips; `--trace` falls back to template line; `dump_type` reports via `rigor check`; LSP hover does not route through units yet.
- **Other file sets:** units are analysed files (`RunStats#target_files` counts them), never `source_files:` for `source_rbs_synthesizer`.
- **Consumer patterns (`rigor-actionpack`, #393, #1047, #1048):** rewrites `yield` into a view-context call inside the transform so layouts parse as top-level Ruby; controller `render` attribution `callee:` rules edge directly to `view:<logical_name>`.
