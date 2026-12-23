# Public API Stability Boundary

Status: **Active — under `v0.2.0` evaluation trial** ([`docs/compatibility.md`](../compatibility.md): trial from `v0.2.0`, binding at `v1.0.0`). Pins the plugin-author namespaces via [`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb) so signature changes are deliberate and reviewable. For the full project-wide compatibility commitment (CLI, `.rigor.yml`, diagnostics, cache/baseline, `RBS::Extended`), see [`docs/compatibility.md`](../compatibility.md) and [ADR-50](../adr/50-release-engineering-and-stability-strategy.md).

## Criterion and surface

Per [ADR-128](../adr/128-plugin-hook-surface-interfaces.md), a method is **public plugin API if and only if** it is declared on `Rigor::Plugin::Base`, on a plugin-facing interface in [`sig/rigor/plugin/interfaces.rbs`](../../sig/rigor/plugin/interfaces.rbs), or in a namespace listed as public below. Runtime reachability or an internal drift pin does not make a method public. Backing engine classes (`Rigor::Scope`, `Rigor::Environment`, `Rigor::Plugin::Services`, `Rigor::Plugin::FactStore`, `Rigor::Configuration`) are internal; methods enter an interface only when a plugin needs them and their contract requires no internal types or hidden uncertainty direction (otherwise Rigor exposes a facade on a public namespace such as `Rigor::Reflection`).

Plugin-facing interfaces (`PLUGIN_INTERFACE_MEMBERS`):
- `_Scope`: `type_of`, `self_type`, `local`, `source_path`, `with_local`, non-nil `environment`.
- `_Environment`: `nominal_for_name`, `rbs_module?`.
- `_Services`: `fact_store`, `configuration`, `reflection` (`Rigor::Reflection`), `type` (`Rigor::Type::Combinator`).
- `_FactStore`: `publish`, `read`.
- `_Configuration`: `paths`.

Every hook position in `Plugin::Base` is typed against these interfaces, `Prism` nodes, `Rigor::Type::t`, and core types; scope-taking hooks always receive a non-nil `Scope`.

## Drift-pinned namespaces

Any signature change to these namespaces MUST update `PublicApiDriftSnapshots::*` in [`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb) in the same commit.

| Namespace | Role & pinned surface | Status |
| --- | --- | --- |
| `PLUGIN_INTERFACE_MEMBERS` | Member sets of `_Scope`, `_Environment`, `_Services`, `_FactStore`, `_Configuration` (read from RBS). | Public plugin API |
| `Rigor::Scope`, `Rigor::Environment` | Instance methods + `Scope.empty(environment:)`, `Environment.default`, `Environment.for_project(root:, libraries:, signature_paths:, cache_store:)`. | **Internal change detector** (not plugin API) |
| `Rigor::Type::Combinator` | Normalized type factories (`top`, `bot`, `untyped`, `nominal_of`, `singleton_of`, `constant_of`, `integer_range`, `positive_int`, `non_empty_string`, `lowercase_string`, `literal_string`, `union`, `intersection`, `difference`, `refined`, `key_of`, `value_of`, `indexed_access`, …). | Public plugin API |
| `Rigor::Reflection` | Read-side facade ([`reflection.md`](reflection.md)): `class_declarations_in`, `class_known?`, `class_ordering`, `class_type_param_names`, `constant_type_for`, `ancestry_reaches`, `discovered_class?`, `discovered_method?`, `rbs_method_defined`, `instance_definition`, `instance_method_definition`, `nominal_for_name`, `project_method_defined`, `rbs_class_known?`, `singleton_definition`, `singleton_for_name`, `singleton_method_definition`. `method_definers` ([#3560](https://github.com/rigortype/rigor/issues/3560)) is also pinned as an **engine-facing change detector** (not plugin API). | Public plugin API (except `method_definers`) |
| `Rigor::Trinary` | Three-valued logic: `yes?`, `no?`, `maybe?`, `and`, `or`, `negate`, `value`, `==`, `Trinary.yes`/`.no`/`.maybe`/`.from_symbol`. | Public plugin API |
| `Rigor::Plugin` | `register`, `registered`, `registered_for`, `unregister!` (test helper). | Public plugin API |
| `Rigor::Plugin::Base` | Class DSLs: `manifest`, `producer`, `node_rule`, `node_file_context`, `ffi_binding_recognizer`, `ffi_binding_recognizers`. Instance readers/hooks: `services`, `config`, `manifest`, `#init`, `#prepare`, `#diagnostics_for_file`, `#template_units_for_file`, `#template_units_pass_started`. Helpers: `#node_rule_diagnostics`, `#diagnostic`, `#disclose_once`, `#run_disclosure_records`, `#emit_once`, `#parse_source`, `#optimistic_nil_free`, `#dynamic_return_answer`, `#dynamic_return_type` ([`plugin.md`](plugin.md)), `#dynamic_return_admits?` (engine gate, MUST NOT be overridden). | Public plugin API |
| `Rigor::Plugin::OptimisticReturn` | `type`, `OptimisticReturn.unwrap(answer)` (returned from `dynamic_return` only). | Public plugin API |
| `Rigor::Plugin::Manifest` | `id`, `version`, `description`, `protocol_contracts`, `config_schema`, `validate_config(config)`, `template_globs`. | Public plugin API |
| `Rigor::Plugin::TemplateUnit` | `logical_name`, `path`, `ruby_source`, `line_map`, `self_type`, `locals`, `ivar_seeds`, `transform_id`, `suppressed_rules`, `unit_key`, `digest`, `template_line`, `==`/`eql?`/`hash`/`to_h` ([`macro-substrate.md`](macro-substrate.md)). | Public plugin API |
| `Rigor::Plugin::Services` | `reflection`, `type`, `configuration`, `fact_store`, `cache_store`, `trust_policy`, `io_boundary_for`. Only `_Services` members (`fact_store`, `configuration`, `reflection`, `type`) are plugin API; the rest are change detectors. | Mixed |
| `Rigor::Plugin::Registry` | `plugins`, `ids`, `find(id)`, `load_errors`, `empty?`, `any_load_errors?`. | Public plugin API |
| `Rigor::Plugin::TrustPolicy` | `trusted_gems`, `allowed_read_roots`, `network_policy`, `allow_read?`, `network_allowed?`, `gem_trusted?`, `to_h`. | Public plugin API |
| `Rigor::Plugin::IoBoundary` | `policy`, `plugin_id`, `read_file`, `open_url`, `cache_descriptor`. | Public plugin API |
| `Rigor::Source::Literals` | `symbol`, `symbol_name`, `symbol_or_string`, `symbol_or_string_name`, `symbol_arguments`, `symbol_arg` (only public member of `Rigor::Source::*`). | Public plugin API |
| `Rigor::FlowContribution` (+ `Element`, `MergeResult`, `Conflict`, `Merger`) | Bundle and merger surfaces ([`flow-contribution.md`](flow-contribution.md), [`flow-contribution-merger.md`](flow-contribution-merger.md)). | Public read / normative merge surface |

**The boundary gate:** `spec/support/plugin_boundary.rb` (ADR-128 WD4) runs a `TracePoint` recorder during `make test-integration-plugins`, failing if any frame under `plugins/` or `examples/` calls a non-interface method on an interface's backing class or under `Rigor::Inference` (excluding `Object`/`Kernel`/`BasicObject` and its allow-list; forked worker calls are not recorded).

## Intentionally unlocked surfaces

- **Per-slot flow/effect value carriers** (`PredicateEffect`, `AssertEffect`, `ParamOverride`): unpinned; plugins use `FlowContribution` / `RbsExtended` reader methods (`read_predicate_effects`, `read_assert_effects`, `read_return_type_override`, `read_param_type_overrides`, `read_flow_contribution`) via `to_h` or public readers.
- **`Rigor::Analysis::Diagnostic`**: `source_family` and `qualified_rule` are documented in [`diagnostic-shape.md`](diagnostic-shape.md); per-rule IDs freeze at `v1.0.0` (ADR-50), keeping it out of the drift spec.
- **`Rigor::Cache::*`**: `Store#fetch_or_compute(producer_id:, params:, descriptor:, serialize:, deserialize:)` is the producer API ([`plugin-cache-producers.md`](plugin-cache-producers.md)); add `PluginEntry` rows rather than new descriptor slot kinds.

## Internal surfaces (NOT public)

Plugin authors MUST NOT rely on:
- `Rigor::Inference::*` (`ScopeIndexer`, `ExpressionTyper`, `StatementEvaluator`, `MethodDispatcher`, `MethodParameterBinder`, `ClosureEscapeAnalyzer`, `CoverageScanner`, `DeclarationWalk` — use `Reflection.class_declarations_in`).
- Any method of `Rigor::Scope`, `Rigor::Environment`, `Rigor::Plugin::Services`, `Rigor::Plugin::FactStore`, or `Rigor::Configuration` outside its interface, or `Rigor::Plugin::TypeNodeResolver`'s `NameScope`.
- `Rigor::Analysis::FactStore`, `Analysis::Result`, `Analysis::CheckRules`, `Analysis::Runner` (emit diagnostics via `Plugin::Base#diagnostic`).
- `Rigor::AST::*` virtual nodes.
- `Rigor::Source::*` (except `Rigor::Source::Literals`), `Rigor::CLI::*`, `Rigor::Configuration` helpers.

## Promotion path

To promote an internal surface to public:
1. Amend the relevant ADR (ADR-2 for extension API, ADR-3/4 for types/inference).
2. Snapshot the class/module in [`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb).
3. Document it in this file.

## Reading order for plugin authors

1. [`docs/adr/2-extension-api.md`](../adr/2-extension-api.md) — plugin contract.
2. [`docs/internal-spec/internal-type-api.md`](internal-type-api.md) — `Rigor::Type::*` carrier contract.
3. [`docs/internal-spec/inference-engine.md`](inference-engine.md) — `Scope#type_of` purity, fact store, environment loading.
4. [`docs/internal-spec/reflection.md`](reflection.md) — `Rigor::Reflection` facade.
5. [`docs/internal-spec/flow-contribution.md`](flow-contribution.md) — `Rigor::FlowContribution` bundle.
6. [`docs/internal-spec/cache.md`](cache.md) — cache read shape and producer API.
