# Worker Session Protocol

`Rigor::Analysis::WorkerSession` is the per-worker substrate for parallel analysis ([ADR-15](../adr/15-ractor-concurrency.md)). While the shipped backend is a **forked persistent worker pool**, `WorkerSession` maintains Ractor-shareable input boundaries so both models share one contract.

## Shareable Inputs and Ractor Rules

- **Shareable (`Ractor.shareable?`):** `configuration`, `cache_store` (or `nil`), `plugin_blueprints` ([`plugin.md`](plugin.md)), `explain`, `record_dependencies`, and `locked_gems` (optional frozen map; Ractor coordinators MUST supply it).
- **Pre-fork only (omitted in Ractor mode):** `synthetic_method_index`, `project_patched_methods`, `project_scope_seed`, `source_files` (carry Prism nodes; threaded to fork workers so cross-file resolution matches sequential runs).
- Any omitted fallback or constant reached during worker construction/analysis MUST be `Ractor.shareable?` and pre-warmed on the main thread/Ractor.

## Ownership, Drain, and Equivalence

- Each session **owns and never shares** its `Plugin::Services`, materialized `Plugin::Registry`, `RbsExtended::Reporter`, `BoundaryCrossReporter`, and `Environment` / `RbsLoader`.
- `#prepare` runs once per session (errors capture into `#prepare_diagnostics`); `#drain_reporters`, `#drain_dependencies`, and `#drain_trust_refusals` emit Marshal-clean, `Ractor.shareable?` primitives (`(path, line, column)`, never `RBS::Location`) unified by `Runner::RunLevelFacts` and re-assembled in original file order.
- **Sequential equivalence:** Given identical `(configuration, cache_store, plugin_blueprints)`, the multiset and file order of diagnostics, `#prepare_diagnostics`, and drained reporter entries MUST equal the corresponding subset of `Rigor::Analysis::Runner#run`.
