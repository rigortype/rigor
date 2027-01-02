# Macro / DSL Expansion Substrate

Specifies the plugin-author value objects for metaprogramming expansion (`Rigor::Plugin::Macro::*`, Tiers A/B/C + `NestedClassTemplate`; [ADR-16](../adr/16-macro-expansion.md), [ADR-18](../adr/18-substrate-per-call-site-return-type.md), [ADR-36](../adr/36-mangrove-enum-nested-class-emission.md)) and demand-gated template transforms (`Rigor::Plugin::TemplateUnit`, Tier D).

## Common Value-Object Contract

Every `Plugin::Macro::*` class and `Plugin::TemplateUnit` MUST:
- **Freeze at construction:** dup-freeze all fields, freeze `self`, and satisfy `Ractor.shareable? == true` (with `TemplateUnit` also `Marshal`-clean).
- **Validate at construction:** raise `ArgumentError` on invalid fields at manifest/unit build time.
- **Implement value identity:** structural `==`, `eql?`, `hash`, and string-keyed `#to_h` (folded into `Manifest#to_h` for cache keys).

### `receiver_constraint` and Lexical/Singleton Rules

- **Instance receivers:** match when call's receiver class equals or inherits from `receiver_constraint` (`Environment#class_ordering`).
- **`Singleton[X]` receivers:** also walk `extend` edges in singleton search order (`discovered_extends`, then superclasses including RBS `extend`s).
- **Singleton-def shadowing:** a class's own singleton `def` precedes `extend` edges once executed (eager class-body calls are shadowed by earlier-offset same-name `def`s; deferred-range calls are shadowed if any same-name `def` exists).
- **Eager bodies (`class_eval`, `instance_eval`, `class <<`, `Class.new`):** `class_eval` keeps lexical `Module.nesting` (`cref`) while rebinding `self`/definee to the receiver; `instance_eval` sets `self` to receiver and default definee to its singleton (`define_method`/`attr_*`/`visibility` stay on instance surface); `class << obj` opens an unnameable singleton where nested bare declarations register under no project class.

## Tiers A, B, C, and Nested-Class

| Tier | Class & Manifest Slot | Purpose & Key Fields |
| --- | --- | --- |
| **A** | `BlockAsMethod` (`block_as_methods:`) | Binds `self` inside a DSL block (`receiver_constraint`, non-empty `method_names`, `self_type`: `:receiver_instance` \| `"Foo::Bar"` \| `"singleton(Foo::Bar)"` \| `:lexical`, optional `refinements: Array<String>` via `Proc#refined`). `:receiver_instance` blocks join ADR-58 ivar census. |
| **C** | `HeredocTemplate` (`heredoc_templates:`) | Emits methods interpolating `"#{name}"` (`NAME_PLACEHOLDER`) from the Symbol at `symbol_arg_position` (default `0`) into `emit:` (instance) / `class_level_emit:` (singleton) `Emit(name:, returns:, returns_from_arg:)` objects. `ReturnsFromArg(position:, plugin_id:, fact:)` reads cross-plugin `FactStore` channels (ADR-18); nil `returns` and `returns_from_arg` degrade to `Dynamic[top]`. |
| **B** | `TraitRegistry` (`trait_registries:`) | Includes `modules_by_symbol[sym]` + `always_included` for positional Symbol arguments (`symbol_arg_position: :rest`). Replays authored RBS returns from a lazy environment built without `synthetic_method_index`; skips public methods overridden by project `def`/`alias`/`attr_*`/`define_method`/`delegate`/mixins; unrecognised symbols emit `macro.tier_b.unknown-trait` (`:info`). |
| **Nested** | `NestedClassTemplate` (`nested_class_templates:`) | Emits nested variant subclasses under `extend`-ed `receiver_constraint` (`block_method: :variants`, `variant_method: :variant`, `symbol_arg_position: 0`, `inner_arg_position: 1`, `inner_reader: :inner`). `sealed`-parent `is_a?` exhaustiveness is deferred. |

Per [ADR-16](../adr/16-macro-expansion.md) WD13, substrate outputs ship at a fail-soft floor (`Dynamic[top]` on unresolvable return/inner types) and layer precise types via `Environment#nominal_for_name` and `TypeNodeResolver`.

## Template Units — `TemplateUnit`

Demand-gated Tier D runs pre-parse source transforms via [`Manifest#template_globs`](plugin.md#rigorpluginmanifest) (project-relative globs; absolute/`..` rejected) and [`Base#template_units_for_file(path:, source:)`](plugin.md#lifecycle--whole-file-hooks).

- **Path & collision contract:** returned units MUST satisfy `unit.path == path`. Transform raises, unreadable templates, and wrong-path units isolate as `:plugin_loader` `runtime-error` diagnostics and drop the unit. Units sharing `logical_name` across paths union under one `view:<logical_name>` effect unit; duplicate `path` claims drop later plugins (first claim wins).

### `Rigor::Plugin::TemplateUnit`

`TemplateUnit.new(logical_name:, path:, ruby_source:, line_map: {}, self_type: nil, locals: {}, ivar_seeds: {}, transform_id: nil, suppressed_rules: [])`

| Field | Type | Meaning |
| --- | --- | --- |
| `logical_name` | non-empty `String` | Handler-independent name (`view:<logical_name>`). |
| `path` | non-empty `String` | Project-relative template path for diagnostics and effect attribution. |
| `ruby_source` | `String` | Compiled Ruby parsed as a file. |
| `line_map` | `Hash<Integer, Integer>` | `{ ruby_source_line => template_line }` (1-based positive integers; empty = identity). |
| `self_type`, `locals`, `ivar_seeds` | `String?`, `Hash<String, String>` | Entry-scope `self`, render-site locals, and `@ivar` seeds (unresolvable names bind to `Dynamic[top]`). |
| `transform_id` | `String?` | Compiler identity (defaults to `<plugin_id>@<version>`). |
| `suppressed_rules` | `Array<String>` | Rule prefixes/IDs dropped for this unit before leaving the parent. |

### Remapping, Probes, Caching, and Incrementality

- **Diagnostics remapping:** `line_map` maps compiled lines back to `path` (resetting column to `1`; unmapped lines anchor to nearest preceding mapped line or `1`).
- **Position probes (`rigor type-of`):** template line maps to compiled lines matching it; column resolves via unique longest verbatim match (supporting hoisted leading string literals).
- **Cache & pool:** unit digest combines `ruby_source` bytes, `transform_id`, and `TemplateUnit::SYNTHESIS_VERSION`. Claimed templates enter the ADR-45 run key (`template-units`), `:stat` file rows, and `:names` glob rows. Units build once on the parent before fork workers start.
- **Incremental & editor mode:** units are excluded from ADR-46 dependent closures and always re-analysed on `--incremental`; `Base#template_units_pass_started` fires once per collection pass (any disk edit/add/delete in a plugin's claimed templates rebuilds that plugin's claim). Units never become `source_files:` for `source_rbs_synthesizer`.
