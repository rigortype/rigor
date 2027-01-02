# Configuration — `.rigor.yml` Semantics

Status: **Stable.** Specifies `.rigor.yml` validation tiers, authoritative artifacts, path resolution, and reserved namespaces ([ADR-99](../adr/99-config-schema-authority.md); this document binds on conflict). User reference: [Manual ch. 3](../manual/03-configuration.md); compatibility surface: [`docs/compatibility.md`](../compatibility.md).

## Sources of Truth

- `Configuration::DEFAULTS` and coercers (`lib/rigor/configuration/`) define known keys, defaults, and runtime coercion.
- [`schemas/rigor-config.schema.json`](../../schemas/rigor-config.schema.json) defines the authoritative shape of every key, including reserved namespaces (vendored by `rigor-rs`). `rigor init`'s `$schema` URL and the schema's `$id` MUST match.

## Validation Tiers

| Tier | When | On failure |
| --- | --- | --- |
| **1. Schema** | Edit / CI | Editor warning. **No runtime effect.** |
| **2. Load (`ConfigurationError`)** | Config load | Aborts run with `rigor: <message>` (no backtrace; names offending key/options) and exit `64`. |
| **3. Audit (`ConfigAudit`)** | Check time | STDERR warning + `config_warnings` in JSON / MCP / LSP (`window/showMessage`); **exit code unchanged**. |

- **Tier 2 covers:** unproceedable config shapes (malformed `dependencies.source_inference[]`, out-of-range `budget_per_gem`, invalid `effects.snapshot.gate` / labels / `attribution` / `envelopes[]`), invalid YAML, YAML aliases/tags, unreadable/directory config or `includes:`, NUL bytes at any depth, invalid `effects.snapshot.reach` presets (validated post-plugin load), and `core_root:` readability / non-empty `.rbs` / non-overlap with `signature_paths:` (`CoreRootError`). Lazy definition-build failures solely under `core_root:` emit `rbs.coverage.definition-build-failed` as `:error` (failures also naming a project file stay `:warning`). Both CLI and `rigor mcp` read via libyaml (BOM-tolerant); `rigor mcp` requires regular files for all config, `includes:`, `baseline:`, and `signature_paths:` entries.
- **Tier 3 covers:** well-formed values that resolve to nothing (missing paths, unknown libraries, inert suppressions, unrecognized top-level keys, and `signature_paths:` naming a bundled plugin's `sig/` without enabling the plugin). Excludes `test_paths:` and nested keys (left to Tier 1).

## Path-Valued Keys

`Rigor::ConfigPath.absolute` anchors relative paths at the declaring file's directory (project root for post-load keys) with `File.absolute_path` semantics:
- `~/x` and `~` expand via `Dir.home`; `~name` is treated literally (never `File.expand_path` user lookup).
- Applies to `paths:`, `signature_paths:`, `core_root:`, `test_paths:`, `pre_eval:`, `plugins_io.allowed_paths:`, `includes:`, `bundler.*`, and `rbs_collection.lockfile:`.
- Does NOT apply to `cache.path:`, `baseline:`, `effects.snapshot.path:` (literal cwd-relative), or runtime CLI/template-unit paths.

## Reserved Namespaces and Reserve Pipeline

Top-level keys declared in the schema for sibling implementations (`rigor_rs:`) are validated by Tier 1 only and never read, coerced, or warned on here. New sibling keys follow:

> propose in sibling → **reserve in this repo's schema** → implement in sibling → release here → release sibling
