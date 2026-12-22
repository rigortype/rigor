# Plugin Trust and I/O Policy

Status: **Normative.** Pins the trust model and analyzer-side I/O surface for plugins. The binding design surface is [ADR-2 § "Plugin Trust and I/O Policy"](../adr/2-extension-api.md); when this document disagrees with the ADR, the ADR binds.

## Trust Model

- **Trusted gems:** Plugins are trusted Ruby gems selected by the user, their `Gemfile`, or `.rigor.yml` (`plugins:`).
- **Network disabled by default:** Network access is `:disabled` during analysis for determinism unless explicitly configured as `:allowlist`.
- **Scoped file reads:** Reads through `Rigor::Plugin::IoBoundary` are scoped to the project root, `signature_paths`, active `Gemfile.lock` / trusted gem `full_gem_path`s, and `plugins_io.allowed_paths`.
- **Documentation over forced isolation:** Plugins that bypass `IoBoundary` with raw `File.read` or `Net::HTTP` are out of scope. Using `IoBoundary` validates reads, enforces network policy, and feeds cache invalidation via `Rigor::Cache::Descriptor`.

## Public namespaces (drift-pinned)

Pinned by [`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb).

### `Rigor::Plugin::TrustPolicy`

Frozen value object describing the per-run trust scope.

| Field | Purpose |
| --- | --- |
| `trusted_gems` | Sorted, deduplicated list of authorised gem names (derived from the gem-name half of every `.rigor.yml` `plugins:` entry). |
| `allowed_read_roots` | Sorted absolute paths plugins may read through `IoBoundary`: project root (CWD), `signature_paths`, each trusted gem's `Gem::Specification#full_gem_path`, and `plugins_io.allowed_paths`. |
| `network_policy` | `:disabled` (default) or `:allowlist`. |
| `allowed_url_hosts` | Sorted, deduplicated, lower-cased hostnames permitted when `network_policy` is `:allowlist` (empty and ignored under `:disabled`). |

**Predicates:** `#allow_read?(path)` (absolute-path containment under any allowed root), `#network_allowed?` (`true` only for `:allowlist`), `#allow_url?(url)` (HTTPS + parsed host in `allowed_url_hosts`), `#gem_trusted?(name)`, and `#to_h` (serialisable Hash for diagnostics and cache descriptors).

### `Rigor::Plugin::IoBoundary`

Per-plugin helper service constructed by `Rigor::Plugin::Services#io_boundary_for`. Holds a frozen `TrustPolicy` and a per-instance accumulator of read entries.

| Method | Purpose |
| --- | --- |
| `#read_file(path)` | Validates absolute path against policy, reads bytes, and records a `:stat` (ADR-87 WD1) `Cache::Descriptor::FileEntry`. Raises `AccessDeniedError` (`reason: :read_outside_scope`) if denied. On `Errno::ENOENT` or `Errno::ENOTDIR` (parent component is a regular file), records `FileEntry.absent` (ADR-45 WD1 / #577) and re-raises. Other errors (`EISDIR`, permission errors) record nothing and propagate. |
| `#file?(path)` / `#directory?(path)` | Existence probe (ADR-45 WD1b / #613). Mirrors `File.file?` / `File.directory?` for any path without raising. Records an `:exists` `FileEntry`: `FileEntry.present` on match, `FileEntry.absent` when nothing exists, and **nothing** if an entry of the wrong kind exists. Policy gates **recording**, not the return value. Prefer over bare `File.file?` / `File.directory?`. |
| `#list_directory(path)` | Directory-listing fingerprint (ADR-45 WD1c / #629). Returns absolute paths directly under `path` (`[]` if not a directory) without raising, and records one `GlobEntry` over `path/*` (stale on any file addition, removal, or content edit under `path`). Policy gates recording, not the return value. Re-listing replaces the row. |
| `#list_directory_kinds(path)` | Kind-aware listing (#1959). Returns a Hash from each absolute path directly under `path` (excluding dots; `{}` if not a directory) to its `File.lstat` kind (`:file`, `:directory`, `:symlink` not followed, `:other`, or `:absent` if vanished before `lstat`). Records one `:kinds` `GlobEntry` over `path/*` (stale on entry appearance, disappearance, or kind change; ignores byte/stat changes and subdirectories). Policy gates recording; re-listing replaces the row. |
| `#glob(root, pattern)` | Glob membership fingerprint (#1652). Returns matching absolute paths (files and directories) under `root` (`**` included) and records one `:names` `GlobEntry` over `(root, pattern)` (stale on match appearance/disappearance, including new subdirectories; ignores byte/stat changes, #979). Policy gates recording; re-globbing the same `(root, pattern)` replaces the row. |
| `#open_url(url)` | Under `:disabled`, raises `AccessDeniedError` (`reason: :network_disabled`). Under `:allowlist`, performs an HTTPS GET if host is in `allowed_url_hosts` (10 s timeout, 10 MB body cap); raises `AccessDeniedError` with `reason:` `:invalid_url_scheme`, `:host_not_allowed`, `:http_error`, `:request_timeout`, or `:body_too_large` on failure. |
| `#cache_descriptor` | Returns a fresh frozen `Cache::Descriptor` with accumulated `FileEntry`, `GlobEntry`, and `ConfigEntry` rows at that moment. |
| `#replay(descriptor)` | Records `files`, `configs`, and `globs` rows from `descriptor` without reading files or consulting policy (#1558), used by `Plugin::Base#cache_for` on cache hits. |

#### `#glob` path safety
- A `..` segment, brace, or backslash in `pattern` raises `AccessDeniedError` (`reason: :read_outside_scope`), because policy is checked against `root` alone.
- `root` is treated as a path, not a pattern (#1959): glob metacharacters in `root` (e.g. `fx[1]`, `{..,zz}`) are escaped before joining to `pattern`.
- A leading `/` in `pattern` is read under `root` (`/lib/*.rb` → `root/lib/*.rb`), matching `#list_directory`.
- Callers whose output depends on a matched file's content MUST `#read_file` each match (to record its `:stat` row).

#### Entry deduplication and `#replay` precedence
- **Per-path reads:** Deduplicated by absolute path; re-reading updates the digest in place. A content row replaces an earlier absence or existence row; an absence row never replaces a content row. Between two existence rows for one path, the first recorded stands.
- **Listings:** Re-listing (`#list_directory`, `#list_directory_kinds`) or re-globbing (`#glob`) replaces the previous row for that slot.
- **`#replay(descriptor)`:** A replayed content row replaces an existence row, never an already-held content row; a replayed glob row never replaces a held row for the same `(root, pattern, mode)` slot. Replaying a descriptor twice is a no-op.

#### What a plugin may read ([ADR-134](../adr/134-read-ledger.md) WD6)
- A plugin reads the project only through `Scope`, `Reflection`, the fact store, `IoBoundary`, and declared `watch:` globs of its producers. Any other read (including environment variables) records no row and makes the plugin opaque to reuse validation; plugin-maintained indexes must revalidate through `IoBoundary` rows.
- File, probe, and listing rows (`#read_file`, `#file?`, `#directory?`, `#list_directory`, `#list_directory_kinds`, `#glob`) are credited to whatever the engine computes during the read (`IoBoundary.attributing`) and filed into open ADR-84 capture windows (#3200; see [`cache.md`](cache.md) § `plugin_reads`). `#open_url` rows reach no per-file attribution. Values memoised in plugin instance state bypass this attribution.

### `Rigor::Plugin::AccessDeniedError`

Public exception for boundary violations, carrying the offending `resource` (path or URL) and `reason`:
- `:read_outside_scope` — `#read_file` outside `allowed_read_roots`, or `#glob` with unsafe `pattern`.
- `:network_disabled` — `#open_url` while `network_policy == :disabled`.
- `:invalid_url_scheme`, `:host_not_allowed`, `:http_error`, `:request_timeout`, `:body_too_large` — `#open_url` failures under `:allowlist`.

### `Rigor::Plugin::Services` (trust + fact-store additions)

| Method | Purpose |
| --- | --- |
| `#trust_policy` | Frozen `TrustPolicy` for the run. |
| `#io_boundary_for(plugin_id)` | Fresh per-plugin `IoBoundary` whose descriptor feeds the cache pipeline. |
| `#fact_store` | Per-run cross-plugin `Rigor::Plugin::FactStore` (ADR-9). |

## `.rigor.yml` `plugins_io` section

```yaml
plugins_io:
  network: disabled              # :disabled (default) or :allowlist
  allowed_url_hosts:             # required hostnames when network: allowlist
    - example.com
  allowed_paths:                 # extra read roots beyond project + sig + trusted gems
    - vendor/generated
    - db/schema.rb
```

`Configuration#plugins_io_network` returns the Symbol; `Configuration#plugins_io_allowed_paths` returns a frozen `Array<String>` (expanded to absolute paths when building the policy); `Configuration#plugins_io_allowed_url_hosts` returns the configured hosts.

## Analyzer wiring

`Rigor::Plugin::TrustPolicy.for_configuration` is the single derivation used by `Analysis::Runner`, pooled `Analysis::WorkerSession`s, and `Analysis::Reachability::PluginRoots` (#2586):

1. `trusted_gems` ← gem-name half of every `Configuration#plugins` entry.
2. `allowed_read_roots` ← `Dir.pwd`, expanded `Configuration#signature_paths`, `Gem.loaded_specs[gem_name]&.full_gem_path` for each loadable trusted gem (silent if absent/project-local), and expanded `Configuration#plugins_io_allowed_paths`.
3. `network_policy` ← `Configuration#plugins_io_network` with `Configuration#plugins_io_allowed_url_hosts`.

## Scope boundaries and cache integration

- **No forced isolation or `realpath`:** Adversarial plugins bypassing `IoBoundary` are out of scope; path normalisation uses `File.expand_path` only (no symlink resolution via `realpath`).
- **Run-result cache:** `Analysis::Runner#run_dependency_descriptor` folds every plugin boundary's `#cache_descriptor` files into the run's dependency descriptor, including files behind served producer entries replayed by `cache_for` (#1558; see [`plugin-cache-producers.md`](plugin-cache-producers.md)).
