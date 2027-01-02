# Rigor Internal Specification

## Status

Draft. Authoritative specification of Rigor's analyzer-internal contracts: engine boundaries, plugin/API surfaces, persistence schemas, and editor/tool protocols.

These documents specify what the analyzer **exposes and guarantees internally**. Type-language semantics (RBS interop, lattice, narrowing, erasure, diagnostic policy) live in [`docs/type-specification/`](../type-specification/README.md) and bind whenever a description here would conflict with type-language behaviour.

Design rationale and rejected alternatives live in [`docs/adr/`](../adr/README.md). When a specification and an ADR disagree on observable behaviour, **the specification binds** and the ADR should be amended.

## Conventions

MUST, MUST NOT, SHOULD, SHOULD NOT, and MAY follow [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119) and [RFC 8174](https://www.rfc-editor.org/rfc/rfc8174). Type expressions in examples follow [`docs/type-specification/`](../type-specification/README.md).

## Document map

| Document | Scope |
| --- | --- |
| [internal-type-api.md](internal-type-api.md) | Type-object contract — immutability, structural equality, `Trinary`, `AcceptsResult`, `Combinator`, routing. |
| [inference-engine.md](inference-engine.md) | Engine contracts — `Scope#type_of`/`#evaluate` purity, `TypingState`, `DiscoveryIndex`, dispatch/call-ladder boundaries, `OptimisticOrigin`, `Environment`. |
| [reflection.md](reflection.md) | `Rigor::Reflection` — read-side facade over class registry, RBS, and discovered facts, plus engine-facing definition-site queries. |
| [public-api.md](public-api.md) | Public plugin API boundary — `PLUGIN_INTERFACE_MEMBERS`, drift-pinned namespaces, internal surfaces, promotion path. |
| [plugin.md](plugin.md) | Plugin contract — `Base`, `Manifest`, `Services`, `Registry`, `TrustPolicy`/`IoBoundary`, cache producers (`producer`/`cache_for`). |
| [macro-substrate.md](macro-substrate.md) | Macro/DSL expansion — `Plugin::Macro::*` (Tiers A/B/C, `NestedClassTemplate`) and `TemplateUnit` (Tier D). |
| [flow-contribution.md](flow-contribution.md) | `Rigor::FlowContribution` bundle, `Element`/`Conflict`/`MergeResult`/`Fact`, authority tiers, and merge policy. |
| [dependency-source-inference.md](dependency-source-inference.md) | Opt-in dependency-source inference (ADR-10) — configuration, walker exclusions, dispatcher tier, budgets, cache slice, diagnostics. |
| [cache.md](cache.md) | `Rigor::Cache` — `Descriptor`, `Store`, keying invariants, `IncrementalSnapshot`, bundled RBS producers, CLI observability. |
| [effect-summaries.md](effect-summaries.md) | Effect summaries (ADR-103) — observational collection, unit placement, catalogue posture, propagation lattice, envelopes, snapshots, caching. |
| [config.md](config.md) | `.rigor.yml` semantics — sources of truth, validation tiers, path resolution, reserved namespaces, reserve pipeline (ADR-99). |
| [diagnostic-shape.md](diagnostic-shape.md) | `Rigor::Analysis::Diagnostic` — fields, JSON enrichment, position convention, `qualified_rule` provenance. |
| [baseline.md](baseline.md) | `Rigor::Analysis::Baseline` — `[file, rule, message_regex]` bucket-key derivation and match modes (ADR-22). |
| [worker-session.md](worker-session.md) | `WorkerSession` — shareable inputs, per-worker ownership, drain and sequential-equivalence contract (ADR-15). |
| [language-server.md](language-server.md) | `rigor lsp` — UTF-16 positions, request ordering/cancellation, framing, request scope/cache, editor settings, providers. |
| [navigation.md](navigation.md) | `rigor definition` / `references` / `symbols` — targets, symbol resolution, `navigation/v0` JSON schema, exit codes (ADR-142). |
| [mcp.md](mcp.md) | `rigor mcp` — stdio JSON-RPC, protocol eras, methods, skills extension, tool catalogue, held world, result envelope (ADR-33). |
| [lens.md](lens.md) | `rigor lens` — `lens/v0` computation, JSON schema, sites, omissions, members, slots, anchors (ADR-113; experimental). |
| [lens-claims.md](lens-claims.md) | `rigor lens --claims` — `lens-claims/v0` request/response, verdicts, grammar, `documentation_coverage` relation (ADR-113). |
