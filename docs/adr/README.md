# Architecture Decision Records

This directory contains the Architecture Decision Records (ADRs) for Rigor. Each document captures a significant design decision, its context, the options considered, and the consequences.

## How to Read

- **ADR-0** is the foundation document — start here for the project's core principles and architecture.
- **ADR-1** through **ADR-3** define the type model, extension API, and type representation — the analyzer's conceptual core.
- Higher-numbered ADRs build on the foundation and can be read as needed.
- Each ADR has a **Status** field: `Accepted`, `Proposed`, or `Superseded`. Under [ADR-133](133-adr-status-decision-and-pointers.md) it is the decision word and a date (plus `Superseded by ADR-N` for a whole-document successor), and nothing else. Every new ADR uses this shape. `Accepted` includes a decision to defer behind a trigger. A proposal reads `Proposed` in its Draft PR and never lands that way: the gate fails it on every CI run but a draft's, so a ready PR with a `Proposed` ADR is red (ADR-133 § Amendment 2026-12-02). Progress is a `Tracked in:` line of state-free issue pointers. The body changes by dated `## Amendment` sections, and the history of what landed is in `git log`, the issues and the PRs, not in the ADR. Every ADR has been in this shape since 2026-12-02 (#3505).
- Only ADR-111 carries the whole-document `Superseded` status: it was a Proposed recommendation, and ADR-112 ruled the other way. Every other supersession in the corpus is **partial**: one working decision, slice, or rejected-alternative row overtaken while the rest of the ADR stands. A partial supersession does not change the status word. It is marked in place, on both sides, as `> **Partially superseded by [ADR-N](N-slug.md) (§ X / WDn).** <what changed>` — see [ADR-49](49-adr-authoring-guidelines.md)'s axis-6 note.

## Index

| # | Title | Status |
| --- | --- | --- |
| ADR-0 | [Foundation and Core Architecture of Rigor](0-concept.md) | Accepted, 2026-04-26 |
| ADR-1 | [Type Model and RBS Superset Strategy](1-types.md) | Accepted, 2026-05-29 |
| ADR-2 | [Extension API Strategy](2-extension-api.md) | Accepted, 2026-05-29; partially supersedes ADR-11 |
| ADR-3 | [Type Representation](3-type-representation.md) | Accepted, 2026-05-29 |
| ADR-4 | [Type Inference Engine](4-type-inference-engine.md) | Accepted, 2026-05-29 |
| ADR-5 | [Robustness Principle](5-robustness-principle.md) | Accepted, 2026-05-29 |
| ADR-6 | [Cache Persistence Backend](6-cache-persistence-backend.md) | Accepted, 2026-05-23; partially superseded by ADR-54 |
| ADR-7 | [v0.1.0 Slice Decisions](7-v0.1.0-slice-decisions.md) | Accepted, 2026-05-06; partially superseded by ADR-54 |
| ADR-8 | [Steep-Inspired Improvements](8-steep-inspired-improvements.md) | Accepted, 2026-05-06 |
| ADR-9 | [Cross-Plugin API](9-cross-plugin-api.md) | Accepted, 2026-05-29 |
| ADR-10 | [Dependency Source Inference](10-dependency-source-inference.md) | Accepted, 2026-05-23 |
| ADR-11 | [Sorbet Input Adapter](11-sorbet-input-adapter.md) | Accepted, 2026-05-23; partially superseded by ADR-2 and ADR-52 |
| ADR-12 | [dry-rb Packaging](12-dry-rb-packaging.md) | Accepted, 2026-05-16; partially superseded by ADR-31 |
| ADR-13 | [TypeNode Resolver Plugin](13-typenode-resolver-plugin.md) | Accepted, 2026-05-23 |
| ADR-14 | [RBS Sig Generation](14-rbs-sig-generation.md) | Accepted, 2026-05-23 |
| ADR-15 | [Ractor Concurrency](15-ractor-concurrency.md) | Accepted, 2026-05-23 |
| ADR-16 | [Macro Expansion](16-macro-expansion.md) | Accepted, 2026-05-15 |
| ADR-17 | [Monkey Patch Pre-Evaluation](17-monkey-patch-pre-evaluation.md) | Accepted, 2026-05-29 |
| ADR-18 | [Substrate Per-Call-Site Return Type](18-substrate-per-call-site-return-type.md) | Accepted, 2026-05-29 |
| ADR-19 | [Language Server Packaging](19-language-server-packaging.md) | Accepted, 2026-05-17 |
| ADR-20 | [Lightweight HKT](20-lightweight-hkt.md) | Accepted, 2026-05-18 |
| ADR-21 | [Rubydex Evaluation](21-rubydex-evaluation.md) | Accepted, 2026-12-02; partially superseded by ADR-102 |
| ADR-22 | [Baseline and Project Onboarding](22-baseline-and-project-onboarding.md) | Accepted, 2026-05-23 |
| ADR-23 | [Diagnostic Triage Command](23-diagnostic-triage-command.md) | Accepted, 2026-05-23 |
| ADR-24 | [Self Method Call Resolution](24-self-method-call-resolution.md) | Accepted, 2026-05-23 |
| ADR-25 | [Plugin Contributed RBS](25-plugin-contributed-rbs.md) | Accepted, 2026-05-21 |
| ADR-26 | [ActiveRecord Relation Typing](26-activerecord-relation-typing.md) | Accepted, 2026-05-22 |
| ADR-27 | [Tool Distribution and Installation Model](27-tool-distribution-model.md) | Accepted, 2026-05-29 |
| ADR-28 | [Path-scoped Method-Protocol Contracts](28-path-scoped-protocol-contracts.md) | Accepted, 2026-05-23 |
| ADR-29 | [Browser Playground](29-browser-playground.md) | Accepted, 2026-05-29 |
| ADR-30 | [`rigor-ffi` Plugin Shape](30-rigor-ffi-plugin-shape.md) | Accepted, 2026-09-03 |
| ADR-31 | [Contribution and Supply-chain Policy](31-contribution-and-supply-chain-policy.md) | Accepted, 2026-05-29; partially supersedes ADR-12 |
| ADR-32 | [Inline-RBS Comment Ingestion](32-rbs-inline-comment-ingestion.md) | Accepted, 2026-05-29; partially superseded by ADR-93, ADR-112 and ADR-141; partially supersedes ADR-94 |
| ADR-33 | [MCP Server Packaging](33-mcp-server.md) | Accepted, 2026-05-29 |
| ADR-34 | [Toplevel Unresolved Implicit-self Calls Warn by Default](34-toplevel-unresolved-self-call-default.md) | Accepted, 2026-05-29; partially superseded by ADR-52 |
| ADR-35 | [Override Signature Compatibility (Liskov signature rule)](35-override-signature-compatibility.md) | Accepted, 2026-05-29 |
| ADR-36 | [Macro-substrate Nested-class Emission Tier (Mangrove `Enum`)](36-mangrove-enum-nested-class-emission.md) | Accepted, 2026-05-30 |
| ADR-37 | [Plugin Interface Segregation (narrow extension protocols)](37-plugin-interface-segregation.md) | Accepted, 2026-06-02; partially superseded by ADR-52 |
| ADR-38 | [Plugin-declared Additional Initializers](38-additional-initializers.md) | Accepted, 2026-06-02 |
| ADR-39 | [Plugins may invoke their target library's safe methods directly](39-plugin-target-library-invocation.md) | Accepted, 2026-06-02 |
| ADR-40 | [`config_schema` declared defaults (`{kind:, default:}`)](40-config-schema-defaults.md) | Accepted, 2026-06-02 |
| ADR-41 | [Inference budget design (wiring, on-hit policy, measurement-gated defaults)](41-inference-budget-design.md) | Accepted, 2026-12-02; partially superseded by ADR-55 |
| ADR-42 | [Plugin-contributed binary-operator return types (coerce-direction)](42-plugin-binary-operator-return-types.md) | Accepted, 2026-12-02 |
| ADR-43 | [RBS-complete ancestor resolution (allow-list inherited-method dispatch)](43-rbs-complete-ancestor-resolution.md) | Accepted, 2026-06-03; partially superseded by ADR-114 |
| ADR-44 | [Per-dispatch / per-narrow allocation churn (Scope, CallContext)](44-dispatch-allocation-churn.md) | Accepted, 2026-06-04 |
| ADR-45 | [Unchanged-project fast path (run-result cache)](45-unchanged-project-fast-path.md) | Accepted, 2026-06-04 |
| ADR-46 | [Incremental analysis via a cross-file dependency graph](46-incremental-dependency-graph.md) | Accepted, 2026-06-05; partially superseded by ADR-134 |
| ADR-47 | [Narrowing-driven clause reachability (`flow.unreachable-clause`)](47-narrowing-driven-clause-reachability.md) | Accepted, 2026-06-05; partially superseded by ADR-117 |
| ADR-48 | [Struct / Data value folding (member-shape carriers)](48-data-struct-value-folding.md) | Accepted, 2026-06-05 |
| ADR-49 | [ADR authoring guidelines (a rubric for necessary-and-sufficient ADRs)](49-adr-authoring-guidelines.md) | Accepted, 2026-06-05; partially superseded by ADR-133 |
| ADR-50 | [Release engineering and stability strategy (v0.2.0 → v1.0.0)](50-release-engineering-and-stability-strategy.md) | Accepted, 2026-12-02 |
| ADR-51 | [CI-native diagnostic output formats](51-ci-diagnostic-output-formats.md) | Accepted, 2026-06-06 |
| ADR-52 | [Compiled plugin contribution dispatch](52-compiled-plugin-contribution-dispatch.md) | Accepted, 2026-06-10; partially supersedes ADR-11, ADR-34 and ADR-37 |
| ADR-53 | [Scope discovery-index separation + check-rule walk consolidation](53-scope-discovery-index-separation.md) | Accepted, 2026-06-11; partially superseded by ADR-116 |
| ADR-54 | [Cache slimming: definitions-blob retirement, payload compression, default eviction](54-cache-slimming.md) | Accepted, 2026-06-10; partially supersedes ADR-6 and ADR-7 |
| ADR-55 | [Recursive-method return-type precision](55-recursive-return-precision.md) | Accepted, 2026-06-11; partially supersedes ADR-41 |
| ADR-56 | [Block-captured local write-back and loop-body fixpoint](56-block-captured-local-mutation.md) | Accepted, 2026-06-11; partially superseded by [`docs/internal-spec/inference-engine.md`](../internal-spec/inference-engine.md) |
| ADR-57 | [Opening the implicit-self call return-adoption gate](57-self-call-return-adoption.md) | Accepted, 2026-06-12 |
| ADR-58 | [Instance-variable field typing](58-ivar-field-typing.md) | Accepted, 2026-06-12; partially superseded by [`docs/internal-spec/inference-engine.md`](../internal-spec/inference-engine.md) |
| ADR-59 | [Spec assertions are not implementation signatures](59-spec-assertions-are-not-signatures.md) | Accepted, 2026-06-12 |
| ADR-60 | [Pre-freeze plugin contract consolidation](60-pre-freeze-plugin-contract-consolidation.md) | Accepted, 2026-06-13 |
| ADR-61 | [Agent-friendly diagnostic statistics (structured selector axis)](61-agent-friendly-diagnostic-statistics.md) | Accepted, 2026-06-13 |
| ADR-62 | [Mutation-testing the analyzer (false-negative / teeth measurement)](62-mutation-testing-teeth-measurement.md) | Accepted, 2026-06-13 |
| ADR-63 | [User-facing type-protection coverage](63-type-protection-coverage.md) | Accepted, 2026-06-14 |
| ADR-64 | [Non-nil argument-type-mismatch and the coerce barrier](64-non-nil-argument-type-mismatch.md) | Accepted, 2026-06-14 |
| ADR-65 | [Diagnostic evidence tier and documentation URL](65-diagnostic-evidence-tier-and-doc-url.md) | Accepted, 2026-06-15 |
| ADR-66 | [Discriminated-union member typing (tag-keyed narrowing)](66-discriminated-union-member-typing.md) | Accepted, 2026-12-02 |
| ADR-67 | [Parameter type inference (the M3 frontier)](67-parameter-type-inference.md) | Accepted, 2026-06-16 |
| ADR-68 | [Plugin-declarable class-builder folding](68-class-builder-folding.md) | Accepted, 2026-12-02 |
| ADR-69 | [Pluggable mutation substrate (kill-oracle + operator seam)](69-pluggable-mutation-substrate.md) | Accepted, 2026-06-17 |
| ADR-70 | [Fused static∪dynamic protection coverage](70-fused-protection-coverage.md) | Accepted, 2026-06-17 |
| ADR-71 | [Type-guided external incremental mutation testing](71-type-guided-external-mutation-testing.md) | Accepted, 2026-12-02 |
| ADR-72 | [Gemfile.lock-gated bundled RBS overlays](72-gemfile-lock-gated-rbs-overlays.md) | Accepted, 2026-06-17 |
| ADR-73 | [SKILL-driven Rigor user experience](73-skill-driven-user-experience.md) | Accepted, 2026-06-20 |
| ADR-74 | [Offline doc access (`rigor docs`) + `llms.txt` linkage](74-offline-doc-access-and-llms-txt.md) | Accepted, 2026-06-20 |
| ADR-75 | [`Dynamic[T]` provenance and explanation](75-dynamic-provenance.md) | Accepted, 2026-06-24 |
| ADR-76 | [Effect modeling for `freeze` / `dup` / `clone` and shape-carrier preservation](76-effect-modeling-freeze-dup-shape-preservation.md) | Accepted, 2026-06-24 |
| ADR-77 | [`rigor doctor` and `rigor upgrade` evidence-routing commands](77-doctor-and-upgrade-commands.md) | Accepted, 2026-06-24 |
| ADR-78 | [Reflexive over-fold and the `flow.always-truthy-condition` envelope](78-reflexive-overfold-always-truthy.md) | Accepted, 2026-06-26 |
| ADR-79 | [RBS version-range fidelity over checker-pinned determinism](79-rbs-version-range-over-pinned-determinism.md) | Accepted, 2026-06-26 |
| ADR-80 | [Rename the `type_specifier` plugin hook to `narrowing_facts`](80-narrowing-facts-rename.md) | Accepted, 2026-06-26 |
| ADR-81 | [Skill-set optimization: per-skill freshness + the `waza` evaluation stance](81-skill-set-optimization.md) | Accepted, 2026-07-05 |
| ADR-82 | [`Dynamic[T]` provenance wiring: breaking the catch-all on real apps](82-dynamic-provenance-wiring.md) | Accepted, 2026-07-06 |
| ADR-83 | [Dynamic-origin algebra: keep union arms over absorbing into `Dynamic`](83-dynamic-origin-algebra.md) | Accepted, 2026-07-11 |
| ADR-84 | [Cross-file return-memo scoping and the taint-precise store gate](84-cross-file-return-memo-scoping.md) | Accepted, 2026-07-13 |
| ADR-85 | [Per-file seed bundles and lazy def-node handles (pre-pass incrementalization)](85-seed-bundles-and-lazy-def-node-handles.md) | Accepted, 2026-07-13 |
| ADR-86 | [Partial native extensions for residual hot paths (rejected; rigor-rs owns native speed)](86-partial-native-extensions.md) | Accepted, 2026-07-14; partially superseded by ADR-87 |
| ADR-87 | [The null-build floor: stat-then-digest validation, zero-change snapshot skip, hit-path boot slimming](87-null-build-floor.md) | Accepted, 2026-07-13; partially supersedes ADR-86 |
| ADR-88 | [Incremental plugin-fact soundness](88-incremental-plugin-fact-soundness.md) | Accepted, 2026-07-14 |
| ADR-89 | [Semantic propagation gates: declaration-shape and observed-key return summaries](89-semantic-propagation-gates.md) | Accepted, 2026-07-14 |
| ADR-90 | [Target-library resolution from the analyzed project's bundle](90-target-library-resolution-from-project-bundle.md) | Accepted, 2026-07-16 |
| ADR-91 | [Kernel intrinsic fold ownership gate + spelling-parity invariant](91-kernel-intrinsic-fold-ownership-gate.md) | Accepted, 2026-07-16 |
| ADR-92 | [Normative status fidelity: the founding-era stratum and the declare-or-mark gate](92-normative-status-fidelity.md) | Accepted, 2026-07-16 |
| ADR-93 | [Default rbs-inline ingestion: reconciling ADR-32's opt-in with the always-parse spec](93-default-rbs-inline-ingestion.md) | Accepted, 2026-07-18; partially supersedes ADR-32 |
| ADR-94 | [The inline-RBS reader: `RBS::InlineParser` and the rbs 3.x floor](94-rbs-inline-reader-and-the-rbs-3x-floor.md) | Accepted, 2026-07-16; partially superseded by ADR-32 and ADR-141 |
| ADR-95 | [Homebrew distribution: deferred behind the single binary](95-homebrew-tap-deferral.md) | Accepted, 2026-12-02 |
| ADR-96 | [Plugin target-gem declaration, the plugin-gap advisory, and presence-gated umbrella expansion](96-plugin-target-gems.md) | Accepted, 2026-07-17 |
| ADR-97 | [Index entries are not summaries: the ADR-index budgets and their gate](97-adr-index-budgets.md) | Accepted, 2026-07-17; partially superseded by ADR-133 |
| ADR-98 | [Development-flow document roles: handoff, issues, changelog](98-development-flow-document-roles.md) | Accepted, 2026-07-17 |
| ADR-99 | [The config schema is a source of truth: `.rigor.yml` tiers and the reserve pipeline](99-config-schema-authority.md) | Accepted, 2026-07-17 |
| ADR-100 | [The `static.*` diagnostic family shape and the `void_origins` side-table](100-static-diagnostic-family-and-void-origins.md) | Accepted, 2026-07-18 |
| ADR-101 | [The branch elision may not rest on an optimistically nil-free carrier](101-optimistic-carrier-branch-elision.md) | Accepted, 2026-08-06; partially superseded by ADR-117 |
| ADR-102 | [The unused-code reachability report is a report, not a diagnostic](102-unused-code-reachability-report.md) | Accepted, 2026-09-10; partially supersedes ADR-21 |
| ADR-103 | [Effect labels: an opt-in, snapshot-first effect system](103-effect-labels.md) | Accepted, 2026-09-10 |
| ADR-104 | [Boot-slim probe for the effects surfaces](104-effects-boot-slim-probe.md) | Accepted, 2026-08-26 |
| ADR-105 | [PR landing flow: sequential merges and changelog fragments](105-pr-landing-flow.md) | Accepted, 2026-09-01; partially superseded by `AGENTS.md` § "Commit and PR Etiquette" |
| ADR-106 | [Migrating the spec suite to minitest](106-minitest-migration.md) | Accepted, 2026-09-02 |
| ADR-107 | [Checked types and typeless comments in Rigor's own tree](107-checked-types-and-typeless-comments.md) | Accepted, 2026-09-08 |
| ADR-108 | [Type provenance for agents: the `rigor-type-oracle` skill and the adopting project's contract](108-type-provenance-for-agents.md) | Accepted, 2026-09-08 |
| ADR-109 | [Ruby range literals as the notation and the semantics of numeric range refinements](109-ruby-native-range-notation.md) | Accepted, 2026-09-08 |
| ADR-110 | [An inherited declaration does not outrank the receiver's own `def`](110-inherited-declaration-precedence.md) | Accepted, 2026-09-09 |
| ADR-111 | [Where a refinement is written in a `.rb` file: one carrier, no Rigor-only comment dialect](111-inline-refinement-carrier.md) | Superseded, 2026-09-19; superseded by ADR-112 |
| ADR-112 | [`@extrbs`: a Rigor-read comment channel for what RBS cannot say](112-extrbs-comment-channel.md) | Accepted, 2026-09-19; partially supersedes ADR-32 |
| ADR-113 | [`rigor lens`: a declaration map with type provenance, for agents and tools](113-rigor-lens.md) | Accepted, 2026-09-19 |
| ADR-114 | [Inherited dispatch into core and stdlib RBS](114-core-stdlib-ancestor-dispatch.md) | Accepted, 2026-09-20; partially supersedes ADR-43 |
| ADR-115 | [Multi-model agent harness via pi (own-software first)](115-pi-multi-model-harness.md) | Accepted, 2026-12-02 |
| ADR-116 | [Restructuring the engine's hot files: declare each growing kind once, walk each traversal once](116-hot-file-restructuring.md) | Accepted, 2026-09-23; partially superseded by ADR-140; partially supersedes ADR-53 |
| ADR-117 | [Standard streams: typed by idiom, checked by runtime contract](117-standard-streams-typed-by-idiom.md) | Accepted, 2026-09-26; partially supersedes ADR-47 and ADR-101 |
| ADR-119 | [Certainty on discovery facts, candidate-set reads over the resolution chain](119-discovery-fact-certainty.md) | Accepted, 2026-10-01; partially superseded by ADR-137 |
| ADR-120 | [`--incremental` as the default local `check` route](120-incremental-by-default.md) | Accepted, 2026-12-02 |
| ADR-121 | [Typing calls through Ruby refinements, and `Proc#refined`](121-ruby-refinement-typing.md) | Accepted, 2026-10-09 |
| ADR-122 | [Precision-monotonic RBS refinement and layout-stable code emission](122-precision-monotonic-rbs-refinement.md) | Accepted, 2026-12-02 |
| ADR-123 | [Merge-queue landing and post-hoc approval](123-merge-queue-and-post-hoc-approval.md) | Accepted, 2026-10-19 |
| ADR-124 | [The editor publish seeds cross-file discovery](124-editor-publish-cross-file-discovery.md) | Accepted, 2026-10-20 |
| ADR-125 | [Plugin-declared per-invocation classes](125-per-invocation-classes.md) | Accepted, 2026-10-22 |
| ADR-126 | [One CLI grammar, versioned JSON documents, and a gated command catalogue](126-cli-grammar-and-catalogue.md) | Accepted, 2026-10-30 |
| ADR-127 | [The callee mutation floor answers a graph property, not a walk](127-callee-floor-graph-budget.md) | Accepted, 2026-11-01 |
| ADR-128 | [The plugin hook surface as structural interfaces, and how its breaking changes ship](128-plugin-hook-surface-interfaces.md) | Accepted, 2026-11-03 |
| ADR-129 | [Remember `type_of` results under a closed typing state](129-type-of-result-memo.md) | Accepted, 2026-11-04 |
| ADR-130 | [Plugin-interface values: member dispatch, and `untyped` everywhere else](130-interface-typed-values-dispatch-under-untyped-parity.md) | Accepted, 2026-11-04 |
| ADR-131 | [Declarations are contracts: documented intent as an RBS authoring source](131-declarations-are-contracts.md) | Accepted, 2026-11-11 |
| ADR-132 | [One reflective-call view for every analysis](132-reflective-call-view.md) | Accepted, 2026-11-12 |
| ADR-133 | [Present tense belongs to the state's owner: an ADR's status is its decision and its pointers](133-adr-status-decision-and-pointers.md) | Accepted, 2026-12-02; partially supersedes ADR-49 and ADR-97 |
| ADR-134 | [One read ledger: fact rows, a world diff, and reuse decided from what was read](134-read-ledger.md) | Accepted, 2026-12-02; partially supersedes ADR-46 |
| ADR-135 | [Positive proof for content facts: the mutable-value floor](135-mutable-value-floor.md) | Accepted, 2026-12-04; partially superseded by ADR-138 |
| ADR-136 | [References and rename read one name ledger, and rename refuses unless the ledger is closed](136-references-and-rename.md) | Accepted, 2026-12-02 |
| ADR-137 | [A definition channel is a surface write, read by one positional rule](137-surface-writes.md) | Accepted, 2026-12-06; partially supersedes ADR-119 |
| ADR-138 | [Where project code may run: one run-point predicate and one deferred-body entry rule](138-run-points-and-deferred-entry.md) | Accepted, 2026-12-06; partially supersedes ADR-135 |
| ADR-139 | [Control-flow edges are built from their source scopes, not from name lists](139-control-flow-edges-from-source-scopes.md) | Accepted, 2026-12-06 |
| ADR-140 | [Overload selection by reach: one overlap oracle, one walk, and no position](140-overload-selection-by-reach.md) | Accepted, 2026-12-06; partially supersedes ADR-116 |
| ADR-141 | [The built-in `RBS::InlineParser` is the default inline-RBS reader; the `rbs-inline` gem is the explicit fallback](141-builtin-inline-rbs-reader-default.md) | Accepted, 2026-12-06; partially supersedes ADR-32 and ADR-94 |
| ADR-142 | [Navigation commands for agents print the whole ledger, labelled](142-agent-navigation-commands.md) | Accepted, 2026-12-23 |

## Withdrawn numbers

A number here was used for an ADR that never landed or was deleted, and stays reserved, so a citation of it still resolves (ADR-133 § Amendment 2026-12-02).

- **ADR-118** — a draft traversal-contract ADR, withdrawn under #1531 before it reached `master`; its text is on the `walk-statement-sequences-prototype` branch.

## Adding a New ADR

When making a significant architectural decision:

1. Find the next available number in this directory.
2. Copy the template from an existing ADR or create a new file following the same structure: Status, Context, Decisions, Consequences.
3. Add an entry to the index table above, then run `nix develop --command ruby tool/adr_status.rb index` to write its status cell ([ADR-133](133-adr-status-decision-and-pointers.md) WD4).
4. Reference the ADR from relevant code comments, other ADRs, or `AGENTS.md` where appropriate.

## Relationship to Other Documents

- **`docs/type-specification/`** — Normative type specification, split into topical documents (index: `docs/type-specification/README.md`). When an ADR and a specification document discuss the same area, the specification is authoritative for *what the analyzer does*; the ADR is authoritative for *why*.
- **`docs/types.md`** — Informational quick guide to the type model; it binds nothing.
- **`docs/internal-spec/`** — Analyzer-internal contracts (engine surface, type-object public API).
- **`docs/handbook/`** — End-user handbook, written for Ruby programmers without prior static-typing background.
- **`AGENTS.md`** — Development contract for agents working in this repository.
