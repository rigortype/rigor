# `Rigor::Analysis::Diagnostic` Shape

Status: **Descriptive, stabilizing toward v1.0** ([ADR-50](../adr/50-release-engineering-and-stability-strategy.md)). Per-rule IDs and structured fields freeze at `v1.0.0`, so `Diagnostic` stays outside [`public-api.md`](public-api.md)'s drift spec. Taxonomy, severity resolution, and suppression semantics live in [`diagnostic-policy.md`](../type-specification/diagnostic-policy.md).

## Fields

| Field | Type | Meaning |
| --- | --- | --- |
| `path`, `line`, `column` | `String`, `Integer`, `Integer` | Analysed path, 1-based line, **1-based** column (`start_column + 1`). |
| `message`, `severity` | `String`, `Symbol` | Text and authored severity (`:error` / `:warning` / `:info`) before profile resolution. |
| `rule` | `String?` | Kebab-case rule ID (`call.undefined-method`); `nil` for unsuppressible parse/path/internal errors. |
| `source_family` | `Symbol \| String` | Producer: `:builtin` (default), `"plugin.<id>"`, `:rbs_extended`, `:generated`, `:contribution_merge`, `:plugin_loader`. |
| `receiver_type`, `method_name` | `String?` | Dispatch subject metadata for call/def rules; `nil` otherwise. |
| `project_definition_site` | `String?` | `"path:line"` hint set by `call.undefined-method` when project defines the method elsewhere. |

## JSON Enrichment & Construction

- `rigor check --format json` and `rigor explain` enrich `:builtin` rows with non-`nil` `rule` via `evidence_tier` (`"high"` / `"medium"` / `"low"`, omitted for informational rules) and `documentation_url` (`https://rigor.typedduck.fail/manual/04-diagnostics/#rule-<id-with-dots-as-dashes>`, no git ref; [ADR-65](../adr/65-diagnostic-evidence-tier-and-doc-url.md)).
- Top-level JSON document outputs (except `type-of`, `explain`, `trace`) carry `schema_version` as an integer key ([ADR-126](../adr/126-cli-grammar-and-catalogue.md)).
- `Diagnostic.from_node` delegates to `Diagnostic.from_location(node.location, ...)` using 1-based columns. Plugins MUST use `Plugin::Base#diagnostic` without setting `source_family`.

## `qualified_rule` and Provenance

- `nil` when `rule` is `nil`; `rule` verbatim when `source_family == :builtin`; `"<source_family>.<rule>"` otherwise.
- `disable:` / `# rigor:disable` matches `qualified_rule` or `source_family` for `plugin.<id>` rows (never bare `rule`), and bare `rule` for `:builtin` rows.
- `#to_s` (`path:line:column: severity: message`) appends `[<qualified_rule>]` only for non-default `source_family`.
