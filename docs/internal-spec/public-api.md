# Public API Stability Boundary

Status: **Active — `v0.2.0+` evaluation trial** ([`docs/compatibility.md`](../compatibility.md), binding at `v1.0.0`; [ADR-50](../adr/50-release-engineering-and-stability-strategy.md)).

## Criterion and Plugin Interfaces ([ADR-128](../adr/128-plugin-hook-surface-interfaces.md))

A method is **public plugin API iff** it is declared on `Rigor::Plugin::Base`, on a plugin-facing interface in [`sig/rigor/plugin/interfaces.rbs`](../../sig/rigor/plugin/interfaces.rbs), or in a public namespace listed below. Backing engine classes (`Scope`, `Environment`, `Services`, `FactStore`, `Configuration`) are internal; methods enter an interface only when a plugin needs them without leaking internal types or uncertainty directions.

`PLUGIN_INTERFACE_MEMBERS`:
- `_Scope`: `type_of`, `self_type`, `local`, `source_path`, `with_local`, non-nil `environment`.
- `_Environment`: `nominal_for_name`, `rbs_module?`.
- `_Services`: `fact_store`, `configuration`, `reflection` (`Rigor::Reflection`), `type` (`Rigor::Type::Combinator`).
- `_FactStore`: `publish`, `read`.
- `_Configuration`: `paths`.

Scope-taking plugin hooks always receive a non-nil `Scope`.

## Drift-pinned Surfaces

Signature changes to these namespaces MUST update `PublicApiDriftSnapshots::*` in [`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb) in the same commit:

| Surface | Contract doc | Classification |
| --- | --- | --- |
| `PLUGIN_INTERFACE_MEMBERS` | [`sig/rigor/plugin/interfaces.rbs`](../../sig/rigor/plugin/interfaces.rbs) | Public plugin API |
| `Rigor::Type::Combinator`, `Rigor::Trinary` | [`internal-type-api.md`](internal-type-api.md) | Public plugin API |
| `Rigor::Reflection` (except `method_definers`) | [`reflection.md`](reflection.md) | Public plugin API (`method_definers` is an internal change detector) |
| `Rigor::Plugin`, `Base` (except engine gate `#dynamic_return_admits?`), `OptimisticReturn`, `Manifest`, `Registry`, `TrustPolicy`, `IoBoundary` | [`plugin.md`](plugin.md) | Public plugin API |
| `Rigor::Plugin::Macro::*`, `Rigor::Plugin::TemplateUnit` | [`macro-substrate.md`](macro-substrate.md) | Public plugin API |
| `Rigor::Source::Literals` | [`plugin.md`](plugin.md) | Public plugin API (only public member of `Source::*`) |
| `Rigor::FlowContribution` (+ `Element`, `MergeResult`, `Conflict`, `Merger`) | [`flow-contribution.md`](flow-contribution.md) | Public read / merge contract |
| `Rigor::Plugin::Services` (non-`_Services` members), `Rigor::Scope`, `Rigor::Environment` | [`inference-engine.md`](inference-engine.md) | **Internal change detector** (not plugin API) |

**Boundary gate:** `make test-integration-plugins` runs `spec/support/plugin_boundary.rb` (ADR-128 WD4) and fails if any code under `plugins/` or `examples/` calls a non-interface method on an interface's backing class or under `Rigor::Inference`.

## Intentionally Unlocked Surfaces

- **Per-slot flow/effect value carriers** (`PredicateEffect`, `AssertEffect`, `ParamOverride`): unpinned; plugins use `RbsExtended` readers or `FlowContribution`.
- **`Rigor::Analysis::Diagnostic`**: documented in [`diagnostic-shape.md`](diagnostic-shape.md); per-rule IDs freeze at `v1.0.0` (ADR-50).
- **`Rigor::Cache::*`**: `Store#fetch_or_compute` / `fetch_or_validate` via [`plugin.md`](plugin.md) § "Cache Producers" (add `PluginEntry` rows rather than new descriptor slot kinds).

## Internal Surfaces (NOT Public)

Plugin authors MUST NOT rely on:
- `Rigor::Inference::*` (`ScopeIndexer`, `ExpressionTyper`, `StatementEvaluator`, `MethodDispatcher`, `DeclarationWalk`, …)
- Methods of `Scope`, `Environment`, `Services`, `FactStore`, `Configuration` outside `PLUGIN_INTERFACE_MEMBERS`, or `TypeNodeResolver::NameScope`
- `Rigor::Analysis::FactStore`, `Result`, `CheckRules`, `Runner`
- `Rigor::AST::*`, `Rigor::Source::*` (except `Literals`), `Rigor::CLI::*`

## Promotion Path

1. Amend the governing ADR (ADR-2 for plugins; ADR-3/4 for types/inference).
2. Snapshot the surface in [`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb).
3. Document it in the relevant `docs/internal-spec/` file and this table.
