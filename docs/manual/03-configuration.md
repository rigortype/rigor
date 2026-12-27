# Configuration

Rigor reads a single YAML configuration file from the project root.
`rigor init` writes a starter file.

## Discovery and precedence

Without `--config=PATH`, Rigor reads the first file found (without
merging):

1. `.rigor.yml` (local override, typically untracked)
2. `.rigor.dist.yml` (shared project config)

Use `includes:` (recursive) to layer configs. Relative paths resolve
against the config file's directory, except `bundler.bundle_path:`,
`bundler.lockfile:`, and `rbs_collection.lockfile:`, which resolve
against the working directory (pass absolute paths when using
`--config` from another directory). Leading `~/` (or `~`) expands to
your home directory for source/RBS/plugin/bundler paths, but not for
`cache.path:`, `baseline:`, or `effects.snapshot.path:`.

## Editor validation

Rigor ships a JSON Schema for editor autocomplete and validation (added
automatically by `rigor init`):

```yaml
# yaml-language-server: $schema=https://github.com/rigortype/rigor/raw/master/schemas/rigor-config.schema.json
```

## A minimal config

```yaml
target_ruby: "4.0"
paths:
  - lib
plugins: []
cache:
  path: .rigor/cache
```

## Key reference

### Sources and target

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `target_ruby` | String | `"4.0"` | Lowest Ruby version your project runs on (`"X.Y"`, `"X.Y.Z"`, or `"latest"`). Selects parsed syntax; explicit `"4.1"+` also enables Ruby-deprecation rules ([`call.deprecated-ruby2-keywords`](04-diagnostics.md#rule-call-deprecated-ruby2-keywords), [`call.deprecated-string-crypt`](04-diagnostics.md#rule-call-deprecated-string-crypt)). Does not affect `RUBY_VERSION` guards, which follow the Ruby running Rigor (so 4.0 and 4.1 hosts can differ); run Rigor on the matching Ruby and pin Rigor's Ruby in CI ([Running Rigor in CI](11-ci.md)) when identical diagnostics are required. |
| `paths` | Array | `["lib"]` | Directories or files to analyse. |
| `exclude` | Array | `[]` | Glob patterns to skip, matched relative to the config file's directory (`*` and `**` cross `/`; `vendor/bundle`, `.bundle`, and `node_modules` are always excluded). |
| `test_paths` | Array | `nil` | Test roots for `rigor sig-gen --params=observed`. Unset auto-detects `spec/` and `test/`; `[]` declares none. Not analysed unless also in `paths:`. |
| `includes` | Array | `[]` | Base config files to layer underneath this one. |
| `fold_platform_specific_paths` | Boolean | `false` | Resolve Ruby-version-conditional load paths during source discovery. |
| `parameter_inference` | Boolean | `false` | Opt-in call-site parameter type inference on the `check` walk (precision-additive only; composes with `--incremental`). |

### Type sources

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `libraries` | Array | `[]` | Standard-library / gem names whose bundled RBS to load. |
| `signature_paths` | Array | `nil` | Extra `.rbs` directories (relative to config directory). |
| `core_root` | String | `nil` | Core `.rbs` directory loaded **instead of** the `rbs` gem's core (e.g. from [rbs-shifter](https://github.com/rigortype/rbs-shifter)). See [Analysing for an older Ruby](#analysing-for-an-older-ruby). |
| `pre_eval` | Array | `[]` | Files or globs walked in list order before per-file analysis to register project monkey-patches and top-level constants (also read by `type-of`, `type-scan`, `trace`, `annotate`, and `sig-gen`). |
| `plugins` | Array | `[]` | Plugins to activate ([Using plugins](07-plugins.md)). `rigor-rbs-inline` is auto-wired when an inline reader is available (`rbs >= 4.1.0` or `rbs-inline`) unless explicitly listed (e.g. `enabled: false`). |

#### Analysing for an older Ruby

Rigor's bundled core signatures describe Ruby 4.0. To check against an
older Ruby's core API, point `core_root:` at a core signature
directory for that version (`target_ruby:` only selects parsed syntax):

```yaml
target_ruby: "3.3"
core_root: vendor/rbs-shifter/3.3/core
```

`core_root:` replaces the core (missing/empty/invalid directories exit
64, and broken core definitions report
`rbs.coverage.definition-build-failed`), while `signature_paths:`,
`libraries:`, and plugins layer on top. Cache keys include `core_root:`
and its file contents.

### Signature generation

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `sig_gen.inline_declared` | String | `"write"` | How `rigor sig-gen` handles methods declared inline (`# @rbs` / `#:`): `"write"` copies them into `sig/` (refusing conflicting `sig/` entries unless `--overwrite`), `"skip"` omits them (`sig.skipped.inline-declared`, e.g. for Steep). See [handbook chapter 11](../handbook/11-sig-gen.md#methods-declared-inline). |

### Language server

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `lsp.inlay_hints.variable_types` | Boolean | `true` | `false` disables local-variable inlay hints across all editors. |
| `lsp.inlay_hints.block_parameter_types` | Boolean | `true` | `false` disables block-parameter inlay hints. |
| `lsp.inlay_hints.return_types` | Boolean | `true` | `false` disables `def` return-type inlay hints. |
| `lsp.inlay_hints.parameter_names` | Boolean | `true` | `false` disables parameter-name inlay hints. |

Only `rigor lsp` reads `lsp:` (and unknown keys or non-booleans under
it are load errors). See [chapter 9](09-editor-integration.md#inlay-hints).

### Config validation warnings

`rigor check` warns on STDERR (and in `--format=json` under
`config_warnings`, LSP `window/showMessage`, and MCP tool results) when
an explicit setting silently resolves to nothing:

- Unrecognised top-level keys (with "did you mean" suggestions;
  `rigor_rs:` is skipped).
- Missing or empty `signature_paths:`, missing `libraries:` or
  `bundler.lockfile:`, or a `signature_paths:` entry pointing at a
  bundled plugin's `sig/` instead of enabling it in `plugins:`.
- `disable:` or `severity_overrides:` entries naming unknown rule IDs,
  legacy aliases, bare plugin rules (must be `plugin.<id>.<rule>`), or
  unconfigured plugins (when all plugin IDs are statically known).
- `disable:` entries naming run-level rows (`plugin_loader.*`,
  `dynamic.dependency-source.*`, `rbs.coverage.*`), which require
  `severity_overrides:` or a baseline.

Unset defaults (auto-detected `sig/` or bundle) and `rbs_extended.*` /
`rbs.*` / `dynamic.*` overrides are not warned about. Typos inside nested
groups (e.g. `cache: { pth: … }`) are caught by the JSON schema.

### Diagnostics

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `disable` | Array | `[]` | Rule IDs or families to suppress project-wide (`all` suppresses all built-in check rules; plugins require `plugin.<id>[.<rule>]`). Does not reach run-level `.rigor.yml` rows. See [Diagnostics](04-diagnostics.md#suppressing-a-diagnostic). |
| `severity_profile` | String | `"balanced"` | `lenient`, `balanced`, or `strict`. See [Diagnostics](04-diagnostics.md). |
| `severity_overrides` | Hash | `{}` | Per-rule, per-family, or `plugin.<id>[.<rule>]` severity (`error`, `warning`, `info`, `"off"`). Also reaches `plugin_loader.load-error` / `plugin_loader.runtime-error` (or bare `load-error` / `runtime-error`). |
| `baseline` | String / `false` | `nil` | Path to `.rigor-baseline.yml`, or `false` to disable an inherited baseline. See [Baselines](06-baseline.md). |
| `bleeding_edge` | Boolean / Array / Hash | `false` | Adopt queued next-major severity or behaviour changes early (`false`, `true`, `[ids]`, or `{ all: true, except: [ids] }`). Unknown IDs are ignored. Override per run with `--bleeding-edge[=ids]` / `--no-bleeding-edge`; inspect with [`rigor show-bleedingedge`](02-cli-reference.md#rigor-show-bleedingedge). |

### Dependency RBS discovery

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `bundler.auto_detect` | Boolean | `true` | Auto-detect Bundler install path (`.bundle/config`, `vendor/bundle/`, `~/.bundle/config`) and `Gemfile.lock`. Does not read `BUNDLE_PATH` or shared `GEM_HOME`; set `bundler.bundle_path:` if `--stats` reports missing gems. |
| `bundler.bundle_path` | String | `nil` | Explicit Bundler install root. |
| `bundler.lockfile` | String | `nil` | Explicit `Gemfile.lock` path. |
| `rbs_collection.auto_detect` | Boolean | `true` | Auto-discover `rbs_collection.lock.yaml` (skips `path:` gems covered by `paths:`). |
| `rbs_collection.lockfile` | String | `nil` | Explicit `rbs_collection.lock.yaml` path. |
| `dependencies.source_inference` | Array | `[]` | Per-gem source-inference modes. |
| `dependencies.budget_per_gem` | Integer | `5000` | Per-gem source-walk cap in `def` count (1250–20000); emits `dynamic.dependency-source.budget-exceeded` when exceeded. |
| `dependencies.budget_overrun_strategy` | String | `"walker_cap"` | `"walker_cap"` falls through to normal resolution past the cap; `"dependency_silence"` degrades unrecorded surface to `Dynamic[top]`. |

#### Running Rigor in a `gem_rbs_collection` `_test/` directory

From the collection root, run `bin/test gems/<name>/<version>` to
generate `_test/rbs_collection.lock.yaml`, add a `.rigor.yml` in `_test/`
with `paths: ["."]` and `signature_paths: ["."]` (or `[".."]` if testing
against a `git` source rather than your local `gems/` tree), and run
`rigor check` in `_test/`.

### Execution

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `cache.path` | String | `.rigor/cache` | Persistent cache directory. See [Caching](12-caching.md). |
| `cache.max_bytes` | Integer or `null` | `268435456` (256 MB) | LRU eviction cap for orphaned cache entries; `null` disables eviction. |
| `cache.validation` | String | `"auto"` | `"auto"` (`digest` in CI, `stat` locally), `"stat"`, or `"digest"`. `RIGOR_STRICT_VALIDATION=1` forces `digest`; `RIGOR_CI_DETECT=0` disables CI detection. |
| `parallel.workers` | Integer | `0` | Parallel worker processes for per-file analysis (`0` is sequential); `--workers` and `RIGOR_RACTOR_WORKERS` take precedence. |
| `plugins_isolation` | String | `null` | Plugin isolation mode: `process` (default) or `none` (`RIGOR_PLUGIN_ISOLATION` overrides; `ruby_box` is env-only). See [Using plugins](07-plugins.md). |
| `plugins_io.network` | String | `"disabled"` | Plugin network policy (`disabled` or `allowlist`). |
| `plugins_io.allowed_paths` | Array | `[]` | Filesystem paths plugins may read. |
| `plugins_io.allowed_url_hosts` | Array | `[]` | URL hosts plugins may fetch when `network: allowlist`. |

### Effect labels

Effect collection and envelope checking are **on by default** (write
`effects: false` to opt out). See [Effect labels](19-effect-labels.md)
for the full workflow, entry-point presets (e.g. `reach: [rails]`), and
envelope-by-convention recipes.

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `effects` | Hash or `false` | `{}` | Enable/configure effect labels (`false` opts out completely; `views` is reserved). Writing an explicit `effects:` block also opts `rigor sig-gen` into `%a{pure}` emission. |
| `effects.check` | Boolean | `true` | Check declared `%a{pure}` / `%a{rigor:v1:effect …}` and `effects.envelopes:` bounds (`effect.envelope-exceeded`, `effect.unknown-label`). |
| `effects.lsp` | Boolean | `false` | Collect and diagnose effects inside `rigor lsp`. |
| `effects.snapshot.path` | String | `.rigor-effects.yml` | Output path for `rigor effects update`. |
| `effects.snapshot.reach` | Array | `[]` | Entry-point globs or plugin presets (e.g. `[rails]` from `rigor-railties`) for the committed snapshot. |
| `effects.snapshot.gate` | String | `symmetric` | `rigor effects check` drift mode: `symmetric` (any diff) or `additions` (growth-only). |
| `effects.labels` | Array | `[]` | Project-registered custom effect labels (e.g. `acme.cache`). |
| `effects.attribution` | Hash | `{}` | Declared effects for unread gem methods (`{"Owner#m": [io.network.http]}`). |
| `effects.envelopes` | Array | `[]` | Convention-based envelopes (`match:` path glob or `namespace:` constant glob, plus `effect: []` or label list; first match wins, per-method RBS overrides). |
| `effects.tolerated` | Array | `[]` | Labels tolerated per-origin during judgment (bypass with `--no-tolerated-effects`). |

### Reserved for other implementations

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `rigor_rs` | Hash | — | Reserved for another Rigor implementation; schema-validated only and skipped here. |

## A worked example

```yaml
target_ruby: "3.4"
paths:
  - lib
  - app
exclude:
  - "**/*_pb.rb"
plugins:
  - rigor-activerecord
  - rigor-rspec
severity_profile: balanced
severity_overrides:
  flow.dead-assignment: warning
baseline: .rigor-baseline.yml
```
