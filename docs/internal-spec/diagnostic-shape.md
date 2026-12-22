# `Rigor::Analysis::Diagnostic` shape

## Status

**Descriptive, stabilizing toward the v1.0 freeze.** Documents the current diagnostic carrier shape for triage, baseline, and JSON consumers. Per-rule IDs and structured fields freeze at v1.0 ([ADR-50](../adr/50-release-engineering-and-stability-strategy.md)); additive fields may be added before then, so `Rigor::Analysis::Diagnostic` stays out of [`public-api.md`](public-api.md)'s drift spec. Identifier taxonomy, severity resolution, and suppression semantics are normative in [`diagnostic-policy.md`](../type-specification/diagnostic-policy.md).

## Fields

| Field | Type | Meaning |
| --- | --- | --- |
| `path` | `String` | Analysed file path. |
| `line` | `Integer` | 1-based source line. |
| `column` | `Integer` | **1-based** column (Prism 0-based + 1). |
| `message` | `String` | Human-readable text. |
| `severity` | `Symbol` | Authored severity (`:error` / `:warning` / `:info`) before profile re-stamping ([severity resolution](../type-specification/diagnostic-policy.md#severity-resolution)). |
| `rule` | `String?` | Stable kebab-case rule id (`call.undefined-method`). `nil` for non-`CheckRules` diagnostics (parse/path/internal errors) — `nil`-rule diagnostics are **unsuppressible**. |
| `source_family` | `Symbol` | Rule producer: `:builtin` (default), `"plugin.<id>"`, `:rbs_extended`, `:generated`. |
| `receiver_type` | `String?` | Rendered receiver type for call/def rules with a dispatch subject (`call.undefined-method`, arity/arg, `def.*`); `nil` otherwise (`flow.*`, ivar rules). |
| `method_name` | `String?` | Called/defined method name for call/def rules with a dispatch subject; `nil` otherwise. |
| `project_definition_site` | `String?` | `"path:line"` set by `call.undefined-method` when the project defines the method elsewhere in the analysed set (reopened-class signal for `rigor triage` to recommend `pre_eval:`, [ADR-17](../adr/17-monkey-patch-pre-evaluation.md)); `nil` otherwise. |

`receiver_type` and `method_name` allow `rigor triage` ([ADR-23](../adr/23-diagnostic-triage-command.md)) and agent-statistics workflows ([ADR-61](../adr/61-agent-friendly-diagnostic-statistics.md) WD4) to avoid message parsing (falling back to message parsing when `nil`).

## Per-rule JSON enrichment (`evidence_tier` / `documentation_url`)

Not carried on `Diagnostic`; enriched by `CLI::CheckCommand#enrich_json` onto `rigor check --format json` rows (and `rigor explain` `Entry#to_h`) only when `source_family == :builtin` and `rule` is non-`nil` ([ADR-65](../adr/65-diagnostic-evidence-tier-and-doc-url.md)):

| Field | Type | Meaning |
| --- | --- | --- |
| `evidence_tier` | `String?` | Confidence a firing is a true positive (`"high"` / `"medium"` / `"low"`), **omitted** for informational rules. Orthogonal to `severity`; never gates. |
| `documentation_url` | `String` | `https://rigor.typedduck.fail/manual/04-diagnostics/#rule-<id-with-dots-as-dashes>` (no git ref). |

Every top-level JSON object output except `type-of`, `explain`, and `trace` also carries `schema_version` (integer, first key) stamped by `CLI::JsonDocument.stamp` ([ADR-126](../adr/126-cli-grammar-and-catalogue.md) WD2).

## Construction and position convention

- `Diagnostic.from_node(node, path:, message:, …)` — sets `line = node.location.start_line`, `column = node.location.start_column + 1`.
- `Diagnostic.from_location(location, path:, message:, …)` — same convention for sub-locations (e.g. `message_loc`). `from_node` delegates to `from_location(node.location, …)`.

Plugin authors call `Plugin::Base#diagnostic` and MUST NOT set `source_family` (the runner stamps plugin provenance).

## `qualified_rule` derivation and provenance

Used by baseline buckets, `--format json`, and plugin suppression:
- `nil` when `rule` is `nil`.
- `rule` verbatim when `source_family == :builtin`.
- `"<source_family>.<rule>"` otherwise (`plugin.<id>.<rule>`, `rbs_extended.<rule>`, `generated.<provider>.<rule>`; [ADR-2](../adr/2-extension-api.md) § "Plugin Diagnostic Provenance").

For `plugin.<id>` rows, `disable:` / `# rigor:disable` matches `qualified_rule` or `source_family`, never bare `rule` (`CheckRules.plugin_row_disabled?`). Built-in rows match `rule`; other non-default families (`plugin_loader`, `rbs_extended`, `generated.<provider>`) are governed by [diagnostic-policy.md](../type-specification/diagnostic-policy.md) § "Token resolution".

`#to_s` (`path:line:column: severity: message`) appends `[<qualified_rule>]` only when `source_family` is non-default.
