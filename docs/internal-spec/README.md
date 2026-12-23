# Rigor Internal Specification

## Status

Draft. This directory is the authoritative specification of Rigor's analyzer-internal contracts: the engine-surface that downstream features depend on and the public type-object model that plugins, rules, and CLI components consume.

The documents under `docs/internal-spec/` describe what the analyzer **is** internally — the immutable shapes, public method surfaces, identity rules, normalization routing, and stability guarantees that engine and plugin code MUST follow. Type-language *semantics* (RBS interop, value lattice, narrowing rules, normalization rules, erasure rules, diagnostic identifiers) live in [`docs/type-specification/`](../type-specification/README.md) and bind whenever a description here would conflict with type-language behavior.

Design rationale, the decision history, options that were rejected or deferred, and open questions live in `docs/adr/` (in particular `docs/adr/3-type-representation.md` for the type-object model). When the specification and an ADR appear to disagree on what the analyzer does, **the specification binds** and the ADR should be amended.

## Conventions

The keywords MUST, MUST NOT, SHOULD, SHOULD NOT, and MAY in this specification are to be interpreted as described in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119) and [RFC 8174](https://www.rfc-editor.org/rfc/rfc8174).

Ruby identifiers (`Rigor::Type`, `Rigor::Trinary`, `Rigor::Type::Combinator`, …) are placeholder names used in this specification. They MAY be renamed during implementation as long as the contract they describe is preserved. Type expressions in examples follow the conventions of [`docs/type-specification/`](../type-specification/README.md).

## Relationship to other documents

- [`docs/type-specification/`](../type-specification/README.md) defines what the type language **means**. This directory defines what the analyzer **exposes** to satisfy that meaning.
- [`docs/adr/1-types.md`](../adr/1-types.md) records the rationale behind the type model. The type spec binds the resulting behavior; this directory binds the resulting internal contracts.
- [`docs/adr/2-extension-api.md`](../adr/2-extension-api.md) records the extension-API decisions. A subset of those contracts (Type queries, Scope queries, capability-role conformance) is normative here; the ADR remains the rationale.
- [`docs/adr/3-type-representation.md`](../adr/3-type-representation.md) records the rationale and open questions for the internal type representation. The decisions that have stabilized are normative in [`internal-type-api.md`](internal-type-api.md).
- [`docs/adr/4-type-inference-engine.md`](../adr/4-type-inference-engine.md) records the rationale, slice roadmap, and tentative answers to ADR-3's open questions for the type-inference engine. The decisions that have stabilized are normative in [`inference-engine.md`](inference-engine.md).

## Reading order

| Document | Scope |
| --- | --- |
| [implementation-expectations.md](implementation-expectations.md) | Engine surface — `Scope`, fact store, effect model, capability-role inference, normalization, RBS-erasure routing, public stability rules. |
| [internal-type-api.md](internal-type-api.md) | Type-object public contract — method surface, identity and equality, immutability, normalization routing through factories, diagnostics-display routing. |
| [inference-engine.md](inference-engine.md) | `Rigor::Scope#type_of(node)` query — purity, immutable Scope discipline, fail-soft `Dynamic[top]` policy, environment-loading boundaries. |
| [reflection.md](reflection.md) | `Rigor::Reflection` read-side facade — unified read shape over `ClassRegistry` + `RbsLoader` + `Scope` discovered facts. Public read shape for v0.1.0 plugin-API readiness. |
| [cache.md](cache.md) | `Rigor::Cache` layer — descriptor schema, filesystem-backed Store, first cached producer (`RbsConstantTable`), CLI observability, diagnostic provenance. |
| [config.md](config.md) | `.rigor.yml` semantics — the two co-equal sources of truth (`Configuration::DEFAULTS` + the JSON schema), the three validation tiers and their failure modes, reserved namespaces (schema-checked, never evaluated), and the reserve pipeline for a sibling implementation's keys (ADR-99). |
| [flow-contribution.md](flow-contribution.md) | `Rigor::FlowContribution` bundle — the public packaging plugins, `RBS::Extended` annotations, and built-in narrowing rules use to hand the analyzer facts and effects at a single call edge. |
| [flow-contribution-merger.md](flow-contribution-merger.md) | `Rigor::FlowContribution::Merger` — the deterministic merge policy that folds multiple contributions at one call edge into a single tagged element list, with authority tiers and conflict detection. |
| [plugin.md](plugin.md) | Plugin contract — `Rigor::Plugin::Base`, `Manifest` (all extension fields), `Loader` / `Registry` registration + topological ordering, and `Services` injection. |
| [plugin-trust.md](plugin-trust.md) | Plugin trust & I/O policy — `TrustPolicy` (`trusted_gems`, `allowed_read_roots`, `network_policy`), the `IoBoundary` mediated file/network surface, and the `Services` additions. |
| [plugin-cache-producers.md](plugin-cache-producers.md) | Plugin-side cache producers — the `Plugin::Base.producer` DSL (incl. `watch:`), the record-and-validate `#cache_for` callable, descriptor auto-prefixing, and the `producer_value` / `producer_error` helpers. |
| [macro-substrate.md](macro-substrate.md) | Macro / DSL expansion substrate — the `Plugin::Macro::*` value-object shapes (Tiers A/B/C/D + nested-class emission) a plugin declares to teach Rigor a metaprogramming library's call shapes (ADR-16 / ADR-18 / ADR-36). |
| [public-api.md](public-api.md) | Public-API stability boundary — which namespaces (`Rigor::Scope`, `Type`, `Environment`, `Reflection`, `FlowContribution`, `Diagnostic`) the plugin contract is designed against, and which surfaces stay internal. |
| [diagnostic-shape.md](diagnostic-shape.md) | `Rigor::Analysis::Diagnostic` field shape — fields, the `from_node` / `from_location` position convention, `qualified_rule` derivation + provenance. Descriptive, not yet locked (see `public-api.md`). |
| [mcp.md](mcp.md) | `rigor mcp` — the stdio transport, per-request protocol-era selection (legacy `initialize` and revision 2026-07-28), the method table and error codes, the tool catalogue and each tool's CLI argv, the `isError` rule and the extra content blocks, and the reserved extensions seam (ADR-33). |
| [language-server.md](language-server.md) | `rigor lsp` — the editor settings a client sends in `initializationOptions` and `workspace/didChangeConfiguration`: the presentation-only scope, the accepted keys, what is ignored and logged, and the precedence of the project over the editor (#2726). |
| [lens.md](lens.md) | `rigor lens` output — `lens/v0` revision 1: the check-equivalent computation, invocation and exit status, serialization conventions, sites and members, tagged slots, and anchors (ADR-113). Experimental. |
| [lens-claims.md](lens-claims.md) | `rigor lens --claims` — documentation claim checking, revision 1: the request, integrity errors, verdicts and reasons, the claim grammar, the directional `documentation_coverage` relation and its trusted proof fragment (ADR-113, amended 2026-11-04). Implemented, released in v0.4.8. |
| [navigation.md](navigation.md) | Navigation commands for agents (`rigor definition`, `rigor references`) — the targets, symbol resolution, the `navigation/v0` document and the exit codes (ADR-142). Experimental. |
| [baseline.md](baseline.md) | Baseline bucket-key derivation — the `[file, rule, message_regex]` tuple, path relativization, and the `:rule` / `:message` match modes (ADR-22). |
| [worker-session.md](worker-session.md) | Worker-session protocol — `WorkerSession`'s shareable inputs, per-worker ownership boundary, and the sequential-equivalence contract behind parallel analysis (ADR-15). |
| [effect-summaries.md](effect-summaries.md) | Effect-label collection and propagation (ADR-103) — the `effects:` activation switch and its cost when off, unit identity, what a scan may observe, per-file shape and merging, the post-pool fixpoint, and the fail-soft levels. |
| [dependency-source-inference.md](dependency-source-inference.md) | Opt-in dependency-source inference (ADR-10) — `dependencies.source_inference:` configuration, walker / dispatcher tier, `DependencyEntry` cache slice, `dynamic.dependency-source.*` diagnostic family. |

This list grows as further internal contracts stabilize.
