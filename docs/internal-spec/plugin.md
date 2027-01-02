# Plugin Contract

Status: **Normative.** Pins the plugin-author and host contract for registration, lifecycle hooks, `Manifest`, `Services`, `Registry`, trust/I/O (`TrustPolicy`, `IoBoundary`), and cached producers ([ADR-2](../adr/2-extension-api.md); ADR-2 binds on conflict). Drift-pinned namespaces live in [`public-api.md`](public-api.md).

## Registration — `Rigor::Plugin`

- `register(plugin_class)` — called at gem load time to register a `Rigor::Plugin::Base` subclass. Process-global and mutex-guarded; re-registering the same class is a no-op, while registering a different class under the same `id` raises `Rigor::Plugin::LoadError`.
- `registered_for(id)` / `registered` — lookup by manifest id / frozen `{ id => class }` snapshot.
- `unregister!(id = nil)` — test-only reset (the loader preserves a process-global gem→id memo because `require` runs once per process).

## `Rigor::Plugin::Base`

### Lifecycle & Whole-File Hooks

- Class-level `manifest(**fields)` declares the frozen manifest once; `#manifest` delegates to the class.
- `#initialize(services:, config: {})` stores services and `manifest.config_defaults.merge(user_config)` (frozen).
- `#init(services)` — optional setup hook (default no-op).
- `#prepare(services)` — project-wide pre-pass invoked once per plugin instance before per-file analysis in topological `consumes:` order (default no-op).
- `#diagnostics_for_file(path:, scope:, root:)` — whole-file fallback hook (default `[]`; prefer `node_rule` for node-scoped checks). Returned diagnostics are stamped `source_family: "plugin.<manifest.id>"`.
- `#parse_source(source, path: nil)` — parses Ruby source for `configuration.target_ruby`, returning `Prism::ProgramNode` or `nil` when rejected by `target_ruby` (uses magic-comment encoding or UTF-8; reads no files). Plugins SHOULD use this instead of `Prism.parse`.
- `#template_units_for_file(path:, source:)` / `#template_units_pass_started` — Tier D template transforms; specified in [`macro-substrate.md`](macro-substrate.md#template-units--templateunit).

### Node-Scoped Rules (`node_rule` / `node_file_context`)

- `node_rule(node_type) { |node, scope, path, file_context, context| ... }` — registers a check for `Prism::Node` subclasses. The engine walks each file once (skipping `Prism::DefinedNode` operands) and dispatches in declaration order (`#node_rule_diagnostics` is the single-plugin test entry).
- `node_file_context { |root, scope| ... }` — optional per-file pre-pass returning `file_context` (4th block arg). Cross-file state belongs in `#prepare` + `services.fact_store`.
- `context` (`Rigor::Plugin::NodeContext`) exposes `#ancestors` (outermost first, excluding node), `#enclosing_def`, `#enclosing_module`, `#enclosing_block(name)`. Trailing block parameters are optional.

### Run-Scoped & Positioned Disclosures

- `#disclose_once(key, message:, severity: :info, rule: "load-error")` — emits one run-scoped notice at `1:1` of the loaded config file, deduplicated across workers by `(plugin_id, key)` and sorted by `(registry_position, key)`. Always returns `nil`.
- `#emit_once(key, diagnostics)` — emits a positioned batch of frozen, Marshal-clean `Diagnostic`s once per run (first registration wins; sharing a `key` across `#disclose_once` and `#emit_once` raises `ArgumentError`). Not replayed on zero-file `--incremental` rechecks.

### Author Helpers

| Method | Purpose |
| --- | --- |
| `#diagnostic(node, path:, message:, severity: :error, rule: nil, location: nil)` | Builds a `Diagnostic` with 1-based `line` / `column` (defaulting to `node.location`). Plugins MUST NOT set `source_family`. |
| `#diagnostics_for(violations, path:, node: nil)` | Maps objects responding to `#message` (plus optional `#node`, `#location`, `#severity`, `#rule`) via `#diagnostic`. |
| `Base.suggest(name, candidates)` | Closest-match suggestion via `DidYouMean::SpellChecker` or `nil`. |
| `#read_fact(plugin_id:, name:)` | Reads from `services.fact_store` with a nil-inclusive per-instance memo. |
| `Base.ffi_binding_recognizer(name, &block)` / `.ffi_binding_recognizers` | Class-level DSL hook for `rigor-ffi` recognizers ([ADR-30](../adr/30-rigor-ffi-plugin-shape.md)). |

### Return-Type & Narrowing Hooks

- **`dynamic_return(receivers: nil, methods: nil, file_methods: nil) { |call_node, scope| Type | nil }`** — at least one gate required (arrays or `-> { ... }` callables resolved post-`#prepare`; `receivers:` supports `"Widget"` for instance carriers and `"singleton(Widget)"` for singletons). Rules without static `methods:` also see nameless nodes (`&:sym`, compound writes). First non-`nil` answer wins and replaces any RBS return silently (`overrides_rbs:` documents intentional overrides) while suppressing `call.undefined-method` at that site (`call.wrong-arity` / `call.argument-type-mismatch` still validate against RBS).
  - Returning `optimistic_nil_free(type)` (`Plugin::OptimisticReturn`) marks `OptimisticOrigin::PLUGIN_NIL_FREE` on `Prism::CallNode` sites (like `%a{implicitly-returns-nil}` without making `rigor sig-gen` add `| nil`).
  - `#dynamic_return_admits?` is an engine gate; plugins MUST NOT override it.
- **`narrowing_facts(methods:) { |call_node, scope| facts | nil }`** — supplies post-return narrowing facts gated on `call_node.name` ([ADR-80](../adr/80-narrowing-facts-rename.md)).

### Reachability & Member Enumeration

- **`:reachability_roots`** ([ADR-102](../adr/102-unused-code-reachability-report.md)): published in `#prepare` as `Array<String>` of qualified constant names for framework entry points invoked from outside analysed code. Under-supply rather than guessing dynamic targets.
- **`:reachability_references`**: published in `#prepare` as `Array<{ name: String, role: :production | :test | :task | :config }>` for non-constant class references.
- **`#declared_members`**: optional hook called by `rigor lens` (never `check`) returning `Array<{ name: String, kind: Symbol, type: Rigor::Type | nil }>` (`Type::Combinator.untyped` for intentionally dynamic members; `nil` for no answer).

### Argument Literals — `Rigor::Source::Literals`

Public helper (`module_function`s) extracting literal Symbol/String nodes via `#unescaped` (`nil` on non-literals or invalid encoding):
- `.symbol(node)` / `.symbol_name(node)` — `:sym` only → `Symbol` / `String`.
- `.symbol_or_string(node)` / `.symbol_or_string_name(node)` — `:sym` or `"str"` → `Symbol` / `String`.
- `.symbol_named?(node, name)`, `.symbol_arguments(call_node)`, `.symbol_arg(call_node, index)`.

### Target-Library Invocation ([ADR-39](../adr/39-plugin-target-library-invocation.md))

- `Rigor::Plugin::Inflector`: delegates `underscore`, `camelize`, `singularize`, `pluralize`, `classify`, `tableize` to `ActiveSupport::Inflector` (raises if unreachable).
- `Rigor::Plugin::Isolation.call(feature:, receiver:, method:, args:)`: runs pure target-library methods via `process` (default persistent forked worker), `none` (in-process), or experimental `ruby_box` (gated by `BoxProbe` against Ruby #22260). Configured via `RIGOR_PLUGIN_ISOLATION` (wins) or `.rigor.yml` `plugins_io` / `plugins_isolation:`.

### Capability Catalogue (`rigor plugins --capabilities --format json`)

Emits `schema_version: 1`, `mode: "capabilities"`, `configuration`, and per-loaded-plugin declarative gates (`id`, `gem`, `version`, `node_rule_types`, `dynamic_return_receivers`, `narrowing_facts_methods`, `produces`, `consumes`).

## `Rigor::Plugin::Manifest`

Frozen, deeply `Ractor.shareable?` value object declared via `manifest(...)`. `#validate_config(config)` returns error strings (non-empty → `LoadError`).

**Core fields:** `id` (`/\A[a-z][a-z0-9._-]*\z/`), `version` (non-empty `String`), `description` (`String?`), `config_schema` (`{ String => Symbol | { kind:, default: } }` supporting `:string`, `:boolean`, `:integer`, `:array`, `:hash`, `:any`; `Manifest#config_defaults` validates defaults against `kind:` at construction).

**Extension fields:**

| Field | Purpose |
| --- | --- |
| `target_gems` | `Gemfile.lock` gem names modelled (ADR-96; empty array = models no gem). |
| `produces`, `consumes` | Cross-plugin `FactStore` names / `{ plugin_id:, name:, optional: }` driving topological load order (ADR-9). |
| `signature_paths` | Gem-relative RBS directories merged into the environment (ADR-25). |
| `owns_receivers` | Class hierarchies owned for dispatch routing (vetoes ADR-10 dependency-source inference). |
| `rbs_complete_ancestors`, `rbs_complete_extends` | Classes/modules with complete RBS declarations, bridging subclass/extend calls without marking subclasses RBS-known (ADR-43; shadowed by nearer source `def`s). |
| `open_receivers` | Unbounded receiver classes exempt from `call.undefined-method` (and inherited arity/arg mismatches). |
| `type_node_resolvers` | `Plugin::TypeNodeResolver` instances overriding `#resolve(node, scope) -> Type::Base | nil` (ADR-13). |
| `protocol_contracts` | Path-scoped behavioural contracts (`path_glob`, `method_name`, `singleton`, param/return types, `severity`; ADR-28). |
| `source_rbs_synthesizer` | Pure `#call(path) -> String?` synthesising RBS at env build (unannotated returns MUST use `%a{rigor:v1:inferred-return}`, ADR-93). |
| `block_as_methods`, `heredoc_templates`, `trait_registries`, `nested_class_templates` | ADR-16 / ADR-36 macro-substrate carriers ([`macro-substrate.md`](macro-substrate.md)). |
| `template_globs` | Project-relative globs for `#template_units_for_file` (absolute/`..` rejected). |
| `hkt_registrations`, `hkt_definitions` | Lightweight-HKT registrations (ADR-20). |
| `additional_initializers` | `{ receiver_constraint:, methods:, block_methods: }` seeding ivars for nil-before-write checks (ADR-38). |
| `per_invocation_classes`, `per_invocation_non_action_macros` | Action-scoped ivar-write tolerance ([ADR-125](../adr/125-per-invocation-classes.md)); `per_invocation_non_action_macros` requires non-empty `per_invocation_classes`. |
| `effect_root`, `effect_labels`, `effect_attributions`, `effect_edges`, `effect_entry_points`, `effect_ancestry` | Effect-system contributions ([ADR-103](../adr/103-effect-labels.md); [`effect-summaries.md`](effect-summaries.md)). `effect_root`, `discharge: true`, and `effect_ancestry` are restricted to bundled first-party plugins (`FirstParty.bundled?`); `EffectAttribution` requires non-empty `why:`; `EffectEdge` `target:` is `:activerecord_callbacks`, `:perform_now`, or `:mailer_body`. |

## `Rigor::Plugin::Services`, `Registry`, and `LoadError`

- **`Services`** (frozen DI container): `reflection` (`Rigor::Reflection`), `type` (`Rigor::Type::Combinator`), `configuration`, `cache_store` (`Cache::Store?`), `trust_policy` (`TrustPolicy`), `fact_store` (`Plugin::FactStore`), plus `#io_boundary_for(plugin_id)`.
- **`Registry`** (read-only snapshot from `Loader.load`, exposed as `Runner#plugin_registry`): `#plugins`, `#ids`, `#find(id)`, `#load_errors`, `#empty?`, `#any_load_errors?`.
- **`LoadError`**: public exception carrying `plugin_ref`, `cause_class`, `resolved_path`.

## Trust and I/O Policy (`TrustPolicy` & `IoBoundary`)

Plugins are trusted gems configured by the user; adversarial bypassing via raw `File.read` / `Net::HTTP` is out of scope (`spec/docs/plugin_io_boundary_spec.rb` flags raw I/O in `plugins/*/lib`). Using `IoBoundary` enforces policy and feeds cache invalidation.

### `Rigor::Plugin::TrustPolicy`

Frozen value object derived once per run via `TrustPolicy.for_configuration`:
- `trusted_gems`: sorted gem names from `.rigor.yml` `plugins:`.
- `allowed_read_roots`: project root (CWD), `signature_paths`, loadable trusted gems' `full_gem_path`, and `plugins_io.allowed_paths` (all normalised via `File.expand_path`, no `realpath`).
- `network_policy`: `:disabled` (default) or `:allowlist`.
- `allowed_url_hosts`: sorted lowercase hostnames active when `:allowlist`.
- Predicates: `#allow_read?(path)`, `#network_allowed?`, `#allow_url?(url)` (HTTPS + allowlisted host), `#gem_trusted?(name)`, `#to_h`.

### `Rigor::Plugin::IoBoundary` and `AccessDeniedError`

Every project file a plugin reads, lists, or probes MUST go through `#io_boundary` (or `watch:`):

| Method | Behaviour & Recorded Cache Entry ([`cache.md`](cache.md)) |
| --- | --- |
| `#read_file(path)` | Validates path (`AccessDeniedError :read_outside_scope` if denied), reads bytes, records `:stat` `FileEntry` (or `FileEntry.absent` on `ENOENT`/`ENOTDIR`; other errors propagate unrecorded). |
| `#file?(path)` / `#directory?(path)` | Returns boolean without raising; records `:exists` `FileEntry` (`present`, `absent`, or nothing on kind mismatch) when permitted by policy. |
| `#list_directory(path)` / `#list_directory_kinds(path)` | Returns entries (or `{ path => lstat_kind }`); records `:stat` / `:kinds` `GlobEntry` over `path/*` when permitted. |
| `#glob(root, pattern)` | Escapes metacharacters in `root`; rejects `..`, braces, or backslashes (`:read_outside_scope`); records `:names` `GlobEntry` over `(root, pattern)`. Callers depending on file content MUST also `#read_file` each match. |
| `#open_url(url)` | Raises `AccessDeniedError` (`:network_disabled`, `:invalid_url_scheme`, `:host_not_allowed`, `:http_error`, `:request_timeout` 10 s, `:body_too_large` 10 MB) or performs HTTPS GET and records a never-fresh `ConfigEntry`. |
| `#cache_descriptor` / `#replay(descriptor)` | Snapshots accumulated rows; replays stored rows without disk I/O (content rows supersede existence rows; never overwrite existing content/glob rows). |

Incremental/capture reads via `IoBoundary` (excluding `#open_url`) attribute to the active analysed file (`plugin_reads`).

## Cache Producers (`.producer` / `#cache_for`)

- **`Base.producer(id, watch: nil, serialize: nil, deserialize: nil, generation_cap: :unbounded, &block)`**: registers a cached producer whose stored id is auto-prefixed `plugin.<manifest.id>.<id>` (matching `Cache::Store::VALID_PRODUCER_ID`).
  - Runs via `instance_exec(params)` only on cache miss; MUST return all outputs in its value (hits skip side effects).
  - `watch:` accepts static `[[roots, pattern, ...]]` or a `Proc` (`instance_exec`'d at `cache_for` time), emitting `:stat` `GlobEntry` rows.
  - `generation_cap:` defaults to `Cache::Store::UNBOUNDED_GENERATIONS`; whole-project producers SHOULD pick a small positive integer.
  - `serialize:` / `deserialize:` default to `Marshal.dump` / `Marshal.load`.
- **`#cache_for(producer_id, params: {}, descriptor: nil)`**: returns a callable backed by `Cache::Store#fetch_or_validate` (bypassed when `services.cache_store` is `nil`).
  - **Key descriptor:** `PluginEntry(id, version, config_hash)` + `engine-source` + `project-parse` + optional `descriptor:` extras + `params:` (cross-plugin `read_fact` consumers MUST fold a digest of the consumed fact into `descriptor:`).
  - **Dependency descriptor:** captured post-compute from `#io_boundary` + `watch:` globs and replayed into `#io_boundary` on hit via `on_hit:`.
- **`#producer_value(id, params: {})` / `#producer_error(id)`**: convenience memo (nil-inclusive) rescuing `StandardError` into `#producer_error`.
- **`#incremental_state_fingerprint`** ([ADR-88](../adr/88-incremental-plugin-fact-soundness.md)): optional hook returning a Marshal-clean value digest representing cross-file plugin state not covered by `fact_store` or `.producer` (per-file plugins return a stable sentinel string). Omitting all three makes `--incremental` treat the plugin as opaque.

## Configuration, Resolution, Isolation, and Shareability

- **`.rigor.yml`:** `plugins:` accepts bare gem names or `{ gem:, id:, enabled: true, config: {} }`; `plugins_io:` configures `{ network: disabled|allowlist, allowed_url_hosts: [], allowed_paths: [] }`.
- **Bundled resolution ([ADR-93](../adr/93-default-rbs-inline-ingestion.md)):** when `<engine root>/plugins/<gem>/lib/<gem>.rb` exists, the loader requires it by absolute path and prepends `<engine root>/plugins/*/lib` to `$LOAD_PATH` (trimmed single-binary builds fall back to gem `require`).
- **Failure isolation:** each plugin's `require` / `#manifest` / `#prepare` / rule execution isolates failures as `:plugin_loader` `runtime-error` / `load-error` diagnostics (`1:1` on the loaded config file) and continues the run.
- **Worker shareability ([ADR-15](../adr/15-ractor-concurrency.md)):** `Manifest` and all nested carriers MUST be deeply frozen and `Ractor.shareable?`. Workers materialize fresh plugin instances from `Plugin::Blueprint` (`class_path`, deep-copied shareable `config`) and run `#init` / `#prepare` per worker. (`Environment::Reflection` is frozen but not `Ractor.shareable?`, so workers rebuild it from `Cache::Store`.)
