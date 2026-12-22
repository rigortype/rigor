# Configuration — `.rigor.yml` semantics

Status: **Stable.** Specifies `.rigor.yml` validation tiers, authoritative artifacts, path resolution, and reserved namespaces ([ADR-99](../adr/99-config-schema-authority.md); this document binds on conflict). User key reference: [Manual ch. 3](../manual/03-configuration.md); compatibility surface: [`docs/compatibility.md`](../compatibility.md).

## Sources of truth

| Artifact | Owns |
| --- | --- |
| [`lib/rigor/configuration/defaults.rb`](../../lib/rigor/configuration/defaults.rb), [`lib/rigor/configuration/coercion.rb`](../../lib/rigor/configuration/coercion.rb) | `DEFAULTS` (keys and defaults) and coercers (`coerce_effects`, `coerce_effects_snapshot`, `coerce_effects_policy` live in `lib/rigor/configuration.rb`). |
| [`schemas/rigor-config.schema.json`](../../schemas/rigor-config.schema.json) | Authoritative declared shape of every key, including § Reserved namespaces (also vendored verbatim by `rigor-rs`). |

`rigor init`'s `# yaml-language-server: $schema=` URL and the schema's `$id` MUST match and resolve (a broken URL silently disables editor validation).

## The three validation tiers

| Tier | Checker | When | On failure |
| --- | --- | --- | --- |
| **1. Schema** | editor / CI | edit time | Editor squiggle. **No runtime effect.** |
| **2. `Configuration` load** | this implementation | load time | `Rigor::ConfigurationError` (an `ArgumentError`) — run stops (`rigor: <message>`, exit `64`). |
| **3. Config audit** | this implementation | check time | STDERR warning + `config_warnings` in `--format=json` (**exit code unchanged**). LSP shows `window/showMessage` once per changed set; `config`-taking MCP tools attach `config_warnings` ([`mcp.md`](mcp.md#additional-content-blocks)). |

**Tier 2 details:**
- Covers unproceedable shapes: malformed `dependencies.source_inference[]`, out-of-range `budget_per_gem`, invalid `effects.snapshot.gate`, malformed effect labels in `effects.*`, non-method `effects.attribution` keys, `effects.envelopes[]` with both/neither `match:`/`namespace:` or no `effect:`. Unknown *meaning* (e.g., an unknown effect label) loads open for `effect.unknown-label`.
- Covers unreadable configs ([#3432](https://github.com/rigortype/rigor/issues/3432)): invalid YAML (rendered `path:line:column`), YAML aliases/refused tags (`!ruby/object:…`, `:symbol`; file-only), missing/directory/unreadable `includes:`, directory `.rigor.yml`/`.rigor.dist.yml`, and NUL bytes in any key/value at any depth (names dotted key path + file, [#3471](https://github.com/rigortype/rigor/issues/3471)).
- Both CLI and `rigor mcp` read via libyaml (UTF-8/UTF-16 BOMs load identically, [#3473](https://github.com/rigortype/rigor/issues/3473)). CLI opens blocking (FIFOs/devices work); `rigor mcp` requires all config, `includes:`, `baseline:`, and `signature_paths:` files to be regular files ([`mcp.md`](mcp.md#configuration), [#3472](https://github.com/rigortype/rigor/issues/3472)).
- `Rigor::CLI#run` rescues `ConfigurationError` and prints `rigor: <message>` (never a backtrace; MUST name offending key and list valid options when knowable) with exit `64`.
- `effects.snapshot.reach` preset names are validated at snapshot expansion (`Rigor::Effects::EntryPoints.resolve!`) after plugins load, rendering the same Tier-2 error.
- `core_root:` ([#2517](https://github.com/rigortype/rigor/issues/2517)) checks string shape at load, then validates directory readability, non-empty `.rbs` presence, non-overlap with `signature_paths:` (by resolved paths; symlinked `sig/` to core loads once), and environment build (`Environment::CoreRoot.validate!`, `.reject_overlap!`, `RbsLoader#verify_core_root!`), raising `Rigor::Environment::CoreRootError` (`ConfigurationError`, exit `64`). Lazy definition-build failures under `core_root:` emit `rbs.coverage.definition-build-failed` as `:error` (unless a project file is also named, which stays `:warning`).

**Tier 3 details:**
- Covers well-formed values that resolve to nothing (missing signature path, unknown library, inert suppression, unrecognized top-level key). Never errors, never fires on unset defaults, and excludes `test_paths:` (which `rigor sig-gen --params=observed` reports on stderr).
- Warns (without repairing) when `signature_paths:` names a bundled plugin's `sig/` without enabling that plugin in `plugins:` (missing `open_receivers:` protection, [#660](https://github.com/rigortype/rigor/issues/660)).
- **Top-level keys only:** `Configuration::KNOWN_KEYS` (`DEFAULTS` + `includes:` + reserved namespaces) populates `Configuration#unknown_keys`. Nested unknown keys are Tier 1's job (`additionalProperties: false`, except open maps like `severity_overrides:` and `DEFAULTS`-omitted keys like `dependencies.budget_overrun_strategy`).

## Path-valued keys

`Rigor::ConfigPath.absolute` anchors relative paths at the declaring file's directory (project root for post-load keys) with `File.absolute_path` semantics (`.` and `..` resolved).
- `~/x` and `~` expand via `Dir.home`; `~name` is treated as a literal directory name (never `File.expand_path`'s user lookup, preventing `ArgumentError` crashes on directories like `~drafts`, [#1510](https://github.com/rigortype/rigor/issues/1510)).
- Covers `paths:`, `signature_paths:`, `core_root:`, `test_paths:`, `pre_eval:`, `plugins_io.allowed_paths:`, `includes:`, `bundler.bundle_path:`, `bundler.lockfile:`, `rbs_collection.lockfile:`, and `.bundle/config` `BUNDLE_PATH`. Does NOT cover `cache.path:`, `baseline:`, `effects.snapshot.path:` (literal cwd-relative), or runtime CLI/template-unit paths (`File.absolute_path`).
- Lockfile resolvers (`LockfileResolver.configured_lockfile_path`, `RbsCollectionDiscovery.configured_lockfile_path`) and `ConfigAudit` share this helper.

## Reserved namespaces

Top-level keys declared in the schema for sibling implementations (`rigor_rs:` today), never read, validated, coerced, or warned on by this implementation (Tier 1 only).

## The reserve pipeline

> propose in sibling → **reserve in this repo's schema** → implement in sibling → release here → release sibling

Reserving first prevents editors from flagging keys required by a newly released sibling (ADR-99).

## Gates

- `DEFAULTS` → schema (`spec/rigor/config_schema_spec.rb`): every key at every depth matches schema shape; enums match `VALID_*` constants.
- Reserved namespaces → schema: every reserved namespace has a schema entry and vice versa.
- `$id` ↔ `rigor init` URL: read from a single constant.
- All manual config examples validate against the schema.
