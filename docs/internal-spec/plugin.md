# Plugin Registration and Loading

Status: **Normative.** Pins the public surface plugin authors use to *register* a plugin, declare its *manifest*, be *loaded* by `Analysis::Runner`, and contribute through the ADR-37 narrow protocols.

The binding design surface is [ADR-2](../adr/2-extension-api.md); the v0.1.0 readiness map is at [`docs/design/20260505-v0.1.0-readiness.md`](../design/20260505-v0.1.0-readiness.md). When this spec disagrees with ADR-2, the ADR binds.

## Public namespaces (drift-pinned)

- **Drift-pinned** in [`spec/rigor/public_api_drift_spec.rb`](../../spec/rigor/public_api_drift_spec.rb): `Rigor::Plugin`, `Rigor::Plugin::Base`, `Rigor::Plugin::Manifest`, `Rigor::Plugin::TypeNodeResolver`, `Rigor::Plugin::Services`, and `Rigor::Plugin::Registry`. Signature changes must update the matching `PublicApiDriftSnapshots::*` constant in the same commit.
- **Not drift-pinned:** `Plugin::Inflector`, `Plugin::Isolation`, `Plugin::Box`, `Plugin::BoxProbe`, `LoadError`, `NodeContext`, `ProtocolContract`, `AdditionalInitializer`, `FirstParty`, `BundledCatalog`, and the `Effect*` value objects.

### `Rigor::Plugin`

Module-level entry for plugin registration.

| Method | Purpose |
| --- | --- |
| `Rigor::Plugin.register(plugin_class)` | Plugin gem calls this at load time to advertise its `Rigor::Plugin::Base` subclass. |
| `Rigor::Plugin.registered_for(id)` | Loader-side lookup by manifest id. |
| `Rigor::Plugin.registered` | Frozen `{ id => class }` snapshot. |
| `Rigor::Plugin.unregister!(id = nil)` | Test-only reset. Empties the registry but keeps the loader's gem→id memo (cannot undo `require`). |

- **Registry invariants:** Process-global and mutex-guarded. Registering the same class twice is a no-op; registering a different class under the same id raises `Rigor::Plugin::LoadError`.
- **Gem→id memo (#3639):** Because `require` executes a gem once per process, the loader keeps a process-global memo of classes registered per gem (or classes defined under the gem's `lib/` if required directly) and restores them if `unregister!` dropped them. `record_gem_registration`, `ids_for_gem`, and `restore_gem_registration` are loader internals, not plugin API.

### `Rigor::Plugin::Base`

Base class every plugin subclasses.

```ruby
class MyPlugin < Rigor::Plugin::Base
  manifest(
    id: "my-plugin",
    version: "0.1.0",
    description: "...",
    config_schema: { "flag" => :boolean }
  )

  def init(services)
    @reflection = services.reflection
  end
end
```

- **Lifecycle & config:** Class-level `manifest(**fields)` declares the manifest once (with no arguments, returns the cached `Manifest`; instance `#manifest` delegates to the class). `#initialize(services:, config: {})` stores injected services and a frozen copy of user config with manifest defaults merged under it. `#init(services)` is an optional override hook (default no-op).
- **RBS & conformance gates:** The `Base` surface in [`sig/rigor/plugin/base.rbs`](../../sig/rigor/plugin/base.rbs) is self-checked via `make check-plugins` (`rigor check` + ADR-43 RBS-complete-ancestor resolution). [`spec/integration/plugin_contract_conformance_spec.rb`](../../spec/integration/plugin_contract_conformance_spec.rb) verifies parameter/arity Liskov-compatibility (ADR-5) for `init`, `prepare`, and `diagnostics_for_file`.
- **Whole-file diagnostics (`#diagnostics_for_file(path:, scope:, root:)`):** Default returns `[]`. Prefer `node_rule` for node-scoped checks; reserve `#diagnostics_for_file` for file-wide checks or load-error rows. Returned diagnostics are stamped `source_family: "plugin.<manifest.id>"`; exceptions isolate as `:plugin_loader` `runtime-error` diagnostics.

#### Parsing a project file — `#parse_source` ([#4143](https://github.com/rigortype/rigor/issues/4143))

`#parse_source(source, path: nil)` parses project Ruby source for the project's configured `target_ruby` and returns the `Prism::ProgramNode`, or `nil` when that Ruby rejects the source. A plugin SHOULD use it for every project file it parses itself; the per-file `root` the engine hands a hook is already parsed.

- **Rejected** is [`Analysis::ParseErrorFilter`](../../lib/rigor/analysis/parse_error_filter.rb)'s answer, not `Prism::ParseResult#errors`: a source whose only errors the target Ruby does not raise (`def m; X ||= 1; end` under prism 2.x and a target below 4.1) is returned.
- **The node, not a `ParseResult`:** errors, warnings and comments are not part of the answer.
- **Target:** `services.configuration.target_ruby`, whatever thread or phase calls. A target the loaded Prism does not support does not raise: the source is parsed with Prism's default version, and the run reports the configuration error.
- **Input:** `source` is the file's contents. The encoding is the one the source's magic comment names, or UTF-8; the String's own encoding is not read. Bytes invalid in it are a syntax error (`nil`) in code, as in the engine's own parse of the file. In a comment or after `__END__` they are not, as Ruby accepts such a file, so a node does not mean the text is valid in its encoding. A `nil` source raises `TypeError`. `path` (a `String`, a `Pathname` or `nil`) becomes Prism's `filepath`.
- **Reading:** the helper reads no file. Read through `#io_boundary`, so a producer records the dependency; a producer's cache key names the parser version and the configured target.

#### Project-global disclosures — `#disclose_once` ([#1051](https://github.com/rigortype/rigor/issues/1051))

`#disclose_once(key, message:, severity: :info, rule: "load-error")` is the **run-scoped** emission channel for notices about run inputs (e.g. missing `db/schema.rb`).

- **Call sites & return:** Callable from `#prepare`, `#diagnostics_for_file`, or `node_rule`; always returns `nil`. `key` must have a stable `#to_s` with no per-instance variance. Rows are stamped `source_family: "plugin.<manifest.id>"`.
- **Exactly once per run:** Parent de-duplicates by `(plugin id, key)` across coordinator registrations (including `#prepare`), fork child `disclosures:` payloads, and Ractor `:done` messages, yielding identical multisets under `--workers 0` and `--workers N`.
  - *Ractor backend exception (#1055):* If a Ractor worker dies, `PoolCoordinator#reanalyze_degraded_in_process` re-runs its slice without a `WorkerSession`, so `#prepare`-registered disclosures from that worker are lost while `#diagnostics_for_file` disclosures survive. The fork backend has no such gap.
- **Positioned at config `1:1`:** Emitted at the loaded config file's `1:1` (`.rigor.yml` when none loaded, `.rigor.dist.yml` or `--config` when loaded, #2742), never on an analysed file or synthesised template unit (#393). Moving an existing `@emitted` disclosure here is **baseline-visible** (`rigor baseline regenerate` migrates it).
- **Emission order:** Ordered deterministically by `(registry position, key)` (topological load order, then key string).

#### Project-wide positioned batches — `#emit_once` ([#1060](https://github.com/rigortype/rigor/issues/1060))

`#emit_once(key, diagnostics)` registers a batch of `Rigor::Analysis::Diagnostic`s under `key` to emit once per run, keeping each row's `path` / `line` / `column` (for project-wide scans naming files not owned by a single analysed file, e.g. `rigor-rails-i18n` view scans).

- **Shared table & key kind:** Shares the `#disclose_once` table, call sites, `nil` return, de-duplication sources, Ractor caveat, and `(registry position, key)` ordering. A key keeps its first-registered kind; repeating on the same channel is a no-op, while reusing a key across `#disclose_once` and `#emit_once` raises `ArgumentError` (isolated as `runtime-error`).
- **Position & baseline:** Engine stamps only `source_family: "plugin.<manifest.id>"`. Migrating from `@emitted` is **baseline-neutral**. Rows bypass template-unit line remapping and MUST name the user-editable source position.
- **First registration wins:** Subsequent batches under the same key (from any worker) are dropped whole, never merged row-wise.
- **Stream placement & cache:** Stamped into the file-positioned stream after per-file rows and before disclosures, in `(registry position, key)` then batch row order. Not stored in per-file incremental caches (narrowed `--incremental` runs that analyse no files do not replay batches).
- **Shareability:** Each row is copied and frozen on registration (Marshal- and Ractor-clean); non-`Diagnostic` elements raise `ArgumentError` (isolated as `runtime-error`).

#### Template units — `template_globs:` / `#template_units_for_file` ([#392](https://github.com/rigortype/rigor/issues/392))

`#template_units_for_file(path:, source:)` transforms files matched by `template_globs:` into `Array<Rigor::Plugin::TemplateUnit>` (default `[]`).

- **Path & error isolation:** Every returned unit MUST satisfy `unit.path == path`. A transform raise, unreadable template, or wrong `unit.path` emits one `:plugin_loader` `runtime-error` diagnostic at the template file, drops the file's unit, and continues the run.
- **Execution & safety:** Runs once on the parent before analysis (no plugin code in workers or effect scans, ADR-103 WD13); costs nothing when no loaded plugin declares `template_globs:`.
- **Per-unit rule suppression (`suppressed_rules:`):** Rule-id prefixes dropped for that unit's diagnostics (#393).
- **`#template_units_pass_started` (#1047):** Called once at the start of every collection pass over the plugin's claim (even if all units are carried). Default is a no-op; raises are swallowed. Any edit, addition, or deletion in a plugin's claimed templates invalidates its whole carried claim.
- **Normative unit spec:** Value-object fields, position mapping, `view:<logical_name>` effect key, rule posture, cache identity, and `--incremental` bounds are in [`macro-substrate.md`](macro-substrate.md#template-units--templateunit-template_globs--template_units_for_file-392).

#### Node-scoped rules — `node_rule` / `#node_rule_diagnostics` (ADR-37)

- **`node_rule(node_type) { |node, scope, path, file_context, context| … }`:** Class-level DSL declaring a node-scoped rule (`node_type` MUST be a `Prism::Node` subclass). Engine walks each file's AST once (without descending into `Prism::DefinedNode` operands, #318) and dispatches matching nodes in declaration order via `instance_exec`, returning `Array<Diagnostic>`.
- **Plugin self-check type binding (#2686):** Literal class or union of class objects binds `node` to that type (`untyped` if dynamic); remaining params bind from `sig/rigor/plugin/base.rbs` overloads (`MethodDispatcher::ClassKeyedBlockParams`).
- **Shared walk:** Engine dispatches all plugins in one per-file traversal via `Plugin::Registry#node_rule_walk` ([`NodeRuleWalk`](../../lib/rigor/plugin/node_rule_walk.rb), ADR-52 WD4), merging with `#diagnostics_for_file` under `plugin.<id>` stamping and per-plugin isolation. `#node_rule_diagnostics(path:, scope:, root:)` remains as the single-plugin entry point for specs.
- **`context` (`Rigor::Plugin::NodeContext`):** Carries lexical ancestors (`#ancestors` outermost first excluding node, `#enclosing_def`, `#enclosing_module`, `#enclosing_block(name)`). Trailing block params are optional.
- **`node_file_context { |root, scope| … }`:** Runs once per file via `instance_exec` before node rules; return value is passed as `file_context` (4th arg) for same-file two-pass collect-then-validate patterns. Cross-file collects belong in `#prepare` + `services.fact_store`.

#### Author helpers

| Method | Purpose |
| --- | --- |
| `#diagnostic(node, path:, message:, severity: :error, rule: nil, location: nil)` | Builds a `Diagnostic` using 1-based `line` / `start_column + 1` (falling back to `node.location` when `location:` is `nil`). Authors MUST NOT set `source_family`. Core equivalents: `Diagnostic.from_node`, `Diagnostic.from_location`. |
| `#diagnostics_for(violations, path:, node: nil)` | Maps violation objects (`#message` required; optional `#node`, `#location`, `#severity` default `:error`, `#rule`) via `#diagnostic` (ADR-60 WD4). |
| `Base.suggest(name, candidates)` | Class method returning closest candidate via `DidYouMean::SpellChecker` or `nil` (suggestion text only). |
| `Base.ffi_binding_recognizer(name, &block)` / `.ffi_binding_recognizers` | Class-level DSL contributed by `rigor-ffi` for FFI binding recognizer plugins (ADR-30 / #727). |
| `#read_fact(plugin_id:, name:)` | Reads a cross-plugin fact (ADR-9), memoised per `(plugin_id, name)` on the instance including `nil` (ADR-60 WD4). |
| `#prepare(services)` | Project-wide pre-pass hook invoked once per plugin instance before per-file analysis (topologically ordered by `consumes:`). Default is a no-op. |

#### Contributing reachability roots — `:reachability_roots` ([ADR-102](../adr/102-unused-code-reachability-report.md) WD3)

Reserved fact name read by `rigor unused`. A plugin declares `produces: [:reachability_roots]` and publishes an `Array<String>` of fully-qualified constant names from `#prepare`:

```ruby
manifest(id: "rails-routes", version: "0.29.0",
         produces: %i[helper_table reachability_roots])

def prepare(services)
  services.fact_store.publish(plugin_id: manifest.id, name: :reachability_roots,
                              value: ["Admin::UsersController", "HomeController"])
end
```

- Leading `::` is stripped; non-constant-shaped entries are dropped. Omitting the fact contributes no roots.
- **Under-supply beats over-supply:** Do not publish guesses for dynamic targets (e.g. `to: redirect(...)`, interpolated names).
- **Data only:** Keep values to `String`s (rebuilt per worker).
- **Entry points only:** Only for things invoked from outside analysed code (routes, DI wiring, registration DSLs).

#### Contributing reachability references — `:reachability_references` (WD3 / WD8)

Second reserved fact name, for targets named by code in non-constant forms (e.g. `factory :user, class: "Admin::User"`). A plugin declares `produces: [:reachability_references]` and publishes `Array<Hash>` of `{name:, role:}` from `#prepare`:

```ruby
manifest(id: "factorybot", version: "0.3.0",
         produces: [:reachability_references])

def prepare(services)
  services.fact_store.publish(plugin_id: manifest.id, name: :reachability_references,
                              value: [{ name: "Admin::User", role: :test }])
end
```

- `name` is validated like a root; `role` MUST be `:production`, `:test`, `:task`, or `:config` (unrecognised roles drop the entry; String keys/roles accepted).
- **Roots vs references:** Framework calls from outside → `:reachability_roots`; code naming a class without a constant node → `:reachability_references`. Both fail soft on `#prepare` errors or invalid payloads.

#### Extracting argument literals — `Source::Literals`

`Rigor::Source::Literals` (`module_function`s, drift-pinned via `SOURCE_LITERALS_SINGLETON`, exempt from the "`Rigor::Source::*` is internal" rule in [`public-api.md`](public-api.md)) extracts literal `:sym` / `"str"` arguments using `#unescaped` (returning `nil` for other/nil nodes, and for a literal with bytes invalid in its encoding). A name keeps the encoding of its file, so it equals the `call_node.name` that spells it there; `Diagnostic` converts a message to UTF-8, but a plugin that joins names from several files or adds non-ASCII text of its own must convert them first:

| Accepts | → `Symbol` | → `String` |
| --- | --- | --- |
| `:sym` only | `.symbol(node)` | `.symbol_name(node)` |
| `:sym` or `"str"` | `.symbol_or_string(node)` | `.symbol_or_string_name(node)` |

- `.symbol_named?(node, name)` — `true` iff `node` is a `SymbolNode` whose `#unescaped == name` (does not match `"str"`).
- `.symbol_arguments(call_node)` → `Array[Symbol]` — all literal Symbol/String positional args in order (`[]` if none).
- `.symbol_arg(call_node, index)` → `Symbol?` — literal at positional `index` or `nil`.

#### Return-type and narrowing contributions — `dynamic_return` / `narrowing_facts` (ADR-37 Slice 2)

Replaces the removed `#flow_contribution_for` hook (removed in ADR-52 WD3; defining it raises `ArgumentError` at load).

##### `dynamic_return(receivers:, methods:, file_methods:) { |call_node, scope| Type | nil }`
- **Gates (at least one required; ungated rules are rejected at load):**
  - `receivers:` — non-empty `Array` of class names, or a `-> { … }` callable resolved once per run after `#prepare` (ADR-52 slice 3). Matches via `Environment#class_ordering` and receiver **kind** (#701): `"Widget"` matches instance receivers (`Type::Nominal[Widget]`, `Type::Result`, `Type::Maybe`); `"singleton(Widget)"` matches `Type::Singleton[Widget]`. Unclosed `singleton(` is rejected at load.
  - `methods:` — `Array` of Symbol/String names or run-time callable (ADR-52 slice 4), gating on `call_node.name`.
  - `file_methods:` — callable receiving `path`, memoised per `(rule, path)` (ADR-52 slice 5a); replaces `methods:`.
- **Dispatch & nameless nodes:** Rules without static `methods:` also receive nameless nodes (`&:sym`, compound writes, #2717); `methods:`/`file_methods:` rules decline them so later rules still run (#2764). First non-`nil` answer wins. Engine invokes `#dynamic_return_answer(call_node:, scope:, receiver_type:)` (`#dynamic_return_type` unwraps to a type).
- **Gate-only query (#3597):** `#dynamic_return_admits?(call_node:, scope:, receiver_type:)` checks whether any rule's gate admits a call without running the block (a raising gate admits). Used by `call.argument-type-mismatch` for interface-required methods; plugins MUST NOT override it.
- **Optimistic nil-free answers (#3322):** Returning `optimistic_nil_free(type)` (`Plugin::OptimisticReturn`) types a `Prism::CallNode` site as `type` and marks `OptimisticOrigin::PLUGIN_NIL_FREE` so certainty consumers decline constant-folding (same as `%a{implicitly-returns-nil}`), without causing `rigor sig-gen` to add `| nil`. Wrapping `nil` declines; non-`CallNode` sites receive bare `type`.
- **Binary operators:** `a + b` parses as a `Prism::CallNode` (`:+`) and dispatches here; note Ruby dispatches `1 + money` on `Integer`, so a `["Money"]` rule does not fire there (ADR-42).
- **Precedence & `call.undefined-method` suppression (#700, #653):** `MethodDispatcher#resolve_site` consults `PluginContribution.try_dispatch` (intersected via `FlowContribution::Merger.merge`) ahead of `RbsDispatch`; a non-`nil` answer replaces the RBS return silently (`overrides_rbs: "<reason>"` documents intentional overrides, #1413) and records the call site in `Scope#plugin_typed_calls` so `CheckRules` suppresses `call.undefined-method` per call site. `call.wrong-arity` and `call.argument-type-mismatch` still validate against any coexisting RBS signature.

##### `narrowing_facts(methods:) { |call_node, scope| facts | nil }`
- Post-return narrowing facts gated on `call_node.name` in `methods:`, invoked via `#narrowing_facts_for(call_node:, scope:)`. (Renamed from `type_specifier` in ADR-80; old verb/readers removed in 0.3.0.)

#### Enumerating synthesized members — `#declared_members` (ADR-113 WD4, [#1082](https://github.com/rigortype/rigor/issues/1082))

Per-class enumeration hook called by `rigor lens` (never on the `check` hot path; default `[]`). Returns `Array<{ name: String, kind: Symbol, type: Rigor::Type | nil }>`. Report `Rigor::Type::Combinator.untyped` (`Dynamic[top]`) for intentionally dynamic members (distinct from `nil` "no answer"). May read `#prepare` state.

#### Machine-readable capability catalogue — `rigor plugins --capabilities` (ADR-37 Slice 3)

Emits declarative gates for **loaded** plugins. With `--format json`:

```json
{
  "schema_version": 1,
  "mode": "capabilities",
  "configuration": "<path to .rigor.yml, or null>",
  "capabilities": [
    {
      "id": "<plugin id>",
      "gem": "<gem name>",
      "version": "<plugin version>",
      "node_rule_types": ["<Prism node class name>", "..."],
      "dynamic_return_receivers": ["<receiver class name>", "..."],
      "narrowing_facts_methods": ["<method name>", "..."],
      "produces": ["<fact id>", "..."],
      "consumes": ["<plugin_id/fact_name>", "..."]
    }
  ]
}
```

### Target-library invocation — `Plugin::Inflector` / `Plugin::Isolation` / `Plugin::Box` (ADR-39)

Allows plugins to invoke pure, allow-listed methods of their trusted target library rather than reimplementing them (without relaxing ADR-2's ban on executing analysed application code).

- **`Rigor::Plugin::Inflector`:** Delegates `underscore`, `camelize`, `singularize`, `pluralize`, `classify` (`ALLOWED_METHODS`) to `ActiveSupport::Inflector`. `tableize` composes `underscore`/`pluralize` with `::` → `_` (callers like `rigor-activerecord` demodulize first). Raises when unreachable (no approximation).
- **`Rigor::Plugin::Isolation`:** `call(feature:, receiver:, method:, args:)` over three backends, selected by `RIGOR_PLUGIN_ISOLATION` env var (wins) or `.rigor.yml` `plugins_isolation:` (`plugins_isolation: ruby_box` raises `ConfigurationError`, #911):
  - `process` (default): single persistent forked worker per process (`owner_pid`-tracked, serialized by a per-pid `Mutex`) over Marshal pipes; forked children close inherited pipe ends and spawn their own worker, and worker crashes are contained, reaped, and respawned. Falls back to `none` where `fork` is unavailable.
  - `none`: direct in-process call.
  - `ruby_box`: runs inside `Ruby::Box` (`Rigor::Plugin::Box`, `exe/rigor` re-execs with `RUBY_BOX=1`). Experimental.
- **`Rigor::Plugin::BoxProbe`:** Before `ruby_box` re-exec (or if `RUBY_BOX` is already active), runs the Ruby Bug #22260 reproducer in a child Ruby (`RUBY_BOX=1`, empty `RUBYOPT`, `DEADLINE_SECONDS` = 10 s). On signal crash or failure, writes a stderr notice (`$stderr.puts`), strips `ruby_box`/`RUBY_BOX`, and falls back/re-execs (using `RIGOR_BOX_PROBED` to prevent loops). Caches pass/crash-signal/inactive verdicts under `$XDG_CACHE_HOME/rigor/ruby-box-probe/` (or `$HOME/.cache/rigor/ruby-box-probe/`, disabled if relative/empty) keyed on Ruby version/patchlevel/revision/description, executable path, and probe script.
- **`Rigor::Plugin::Box`:** `Ruby::Box` wrapper (`enabled?` / `require_feature` / `eval`).

### `Rigor::Plugin::Manifest`

Frozen value object describing one plugin's identity.

**Core fields:**

| Field | Type | Purpose |
| --- | --- | --- |
| `id` | `String` matching `/\A[a-z][a-z0-9._-]*\z/` | Stable identifier; used as `PluginEntry#id` and `plugin.<id>.<rule>` prefix. |
| `version` | non-empty `String` | Plugin version; lands in `PluginEntry#version` for cache invalidation. |
| `description` | `String?` | Human-readable summary. |
| `config_schema` | `{ String => Symbol \| { kind:, default: } }` | Accepted config keys mapped to kind (`:string`, `:boolean`, `:integer`, `:array`, `:hash`, `:any`) and optional default (ADR-40). |

**Optional extension fields:**

| Field | Type | Purpose |
| --- | --- | --- |
| `target_gems` | `Array<String>` | `Gemfile.lock` gem names modelled (ADR-96 WD1). Read by `Plugin::BundledCatalog` (one entry per id, `plugins/` wins, #982) for `rigor doctor` / `rigor skill describe` advisories against lockfile `DEPENDENCIES` + `UMBRELLA_GEMS`. Empty array = models no gem. |
| `produces` | `Array<Symbol>` | Cross-plugin facts published (ADR-9). |
| `consumes` | `Array<Consumption>` | Cross-plugin facts read (`{ plugin_id:, name:, optional: }`); drives topological load order (ADR-9). |
| `signature_paths` | `Array<String>` | RBS directories relative to plugin gem root merged into the environment (ADR-25). Parameter lists must admit overrides of any subclass typed as a class declared here. |
| `owns_receivers` | `Array<String>` | Receiver class names owned for dispatch routing. |
| `rbs_complete_extends` | `Array<String>` | Modules whose RBS *instance* surface is declared completely (#1097); resolves `extend M` singleton calls and `Environment#singleton_extended_modules` superclasses. Shadowed by nearer source `def self.x` (`Scope#singleton_def_shadows_call?` + `discovered_deferred_ranges`). |
| `rbs_complete_ancestors` | `Array<String>` | Classes whose RBS surface is declared completely (ADR-43 WD4); bridges Ruby-source subclass calls and non-`initialize` override params (#2681) without marking the subclass RBS-known (`call.undefined-method`/`wrong-arity`/`argument-type-mismatch` stay off on the subclass). Shadowed by nearer source `def`. |
| `open_receivers` | `Array<String>` | Unbounded-surface receiver classes (ADR-26); exempt from `call.undefined-method`, and from `call.wrong-arity`/`argument-type-mismatch` for inherited methods. Also fed by `RbsLoader#synthesized_type_names` and `CheckRules::ReceiverPredicates::GEM_OVERLAY_OPEN_RECEIVERS` (when `gem_overlay_loaded?` confirms the activesupport overlay or twin `sig/` loaded, #632, #672, #2857). |
| `type_node_resolvers` | `Array` | `Plugin::TypeNodeResolver` instances (ADR-13). |
| `protocol_contracts` | `Array<ProtocolContract>` | Path-scoped behavioural contracts (`path_glob`, `method_name`, `singleton`, param/return types, `severity`; ADR-28). |
| `source_rbs_synthesizer` | `#call(path) -> String?` | Synthesises RBS from source files at env-build time (ADR-32). Unannotated returns MUST use `%a{rigor:v1:inferred-return}` (ADR-93 WD6). Must be a pure function of file bytes, plugin config, and engine, declared on the manifest without `#prepare` (#1536). |
| `block_as_methods`, `heredoc_templates`, `trait_registries` | `Array<Plugin::Macro::*>` | ADR-16 macro/DSL expansion tiers (A / C / B); see [`macro-substrate.md`](macro-substrate.md). |
| `template_globs` | `Array<String>` | Project-relative globs for `#template_units_for_file` (#392). Absolute globs and `..` raise at manifest build. |
| `nested_class_templates` | `Array<Plugin::Macro::NestedClassTemplate>` | Enum-shaped nested-subclass emission (`variant <Const>, <Type>`, ADR-36); see [`macro-substrate.md`](macro-substrate.md). |
| `hkt_registrations`, `hkt_definitions` | `Array` | Lightweight-HKT type-function registrations (ADR-20). |
| `additional_initializers` | `Array<AdditionalInitializer>` | `{ receiver_constraint:, methods:, block_methods: }` (at least one non-empty) seeding ivar state for `ScopeIndexer`'s nil gate (ADR-38). |
| `per_invocation_classes` | `Array<String>` | Classes whose instances serve one action per invocation (ADR-125); leading `::` dropped. |
| `per_invocation_non_action_macros` | `Array<Symbol>` | Class-body macros naming non-action public methods for this manifest's `per_invocation_classes` (refused if `per_invocation_classes` is empty). |
| `effect_root` | `String?` (`/\A[a-z][a-z0-9]*(?:-[a-z0-9]+)*\z/`) | Effect-label root (ADR-103 WD2); first-party bundled plugins only. |
| `effect_labels` | `Array<String>` | Effect labels registered into the run's vocabulary (ADR-103 WD2). |
| `effect_attributions` | `Array<EffectAttribution>` | Framework call effect bounds (ADR-103 WD6 / WD10). |
| `effect_edges` | `Array<EffectEdge>` | Synthetic framework call-graph edges (ADR-103 WD10). |
| `effect_entry_points` | `Array<EffectEntryPoints>` | Named `effects.snapshot.reach:` presets (ADR-103 WD14). |
| `effect_ancestry` | `Array<EffectAncestry>` | Implicit framework ancestry edges (ADR-103 WD17); first-party bundled plugins only. |

`#validate_config(config)` returns an array of error strings (non-empty becomes `LoadError`).

#### Per-invocation classes — `per_invocation_classes` / `per_invocation_non_action_macros` ([ADR-125](../adr/125-per-invocation-classes.md), #575)

- A class is *per-invocation* if its instance `Scope::ResolutionChain` includes a declared `per_invocation_classes` name (project ancestor by name; external superclass via first known environment spelling or literal name if no project class shares it; truncated/ambiguous chains excluded).
- An *action* is a public method (excluding `initialize` and unsettled visibility) not named by any `per_invocation_non_action_macros:` literal Symbol/String or inline `def` argument on a receiverless/`self.` call in the same class body and file.
- `def.ivar-write-mismatch` withholds a divergent write `W` in an action when all conflicting non-nil concrete-class writes of that ivar in the class sit in differently named actions.

#### Effect contributions — `effect_root` / `effect_labels` / `effect_attributions` / `effect_edges` / `effect_entry_points` / `effect_ancestry` ([ADR-103](../adr/103-effect-labels.md), #387)

All six fields hold deeply frozen, Marshal-clean value objects compiled once per process into `Rigor::Effects::PluginFacts` (no plugin code runs in the effect scan, WD13).

- **Cost when off:** `Plugin::Registry#effect_contributions` is lazy and never called under `effects: false`.
- **Channel selection:**
  - Use `%a{rigor:v1:effect …}` / `%a{pure}` in `signature_paths:` when the plugin ships an RBS signature (or can declare `-> untyped` on an `open_receivers:` class).
  - Use `effect_attributions:` for dynamic/per-app methods (`find_by_*`, scopes, association readers) or un-signed classes. Never put one method in both channels.
  - Bounds and param lists must cover every runtime subclass typed as the declaring class (e.g. `ActiveRecord::Relation` covering `CollectionProxy#build`'s `writes-this` and `delete_all(dependent = nil)`).
  - Bounds name every direct `io.db.read`/`io.db.write` on any path (excluding schema reflection and model callbacks/validators); `io.db.transaction` is not required on implicit transactions yet.
- **`EffectAttribution`:** `Rigor::Plugin::EffectAttribution.new(receiver:, method:, labels:, why:, singleton: false, narrow: nil, discharge: false, within: nil, on_result: false, taint: nil, callee: nil, callee_fallbacks: nil, responds: false)`.
  - `why:` is required and non-empty. `labels:` describes the call (`writes-this` for implicit-self/caller-owned state; `writes-global.*` for request/process state; empty only on unit rules).
  - `receiver:` matches by class name (via `discovered_superclasses`, not RBS), receiver expression path (`"Rails.cache"`), or self path (`"self.session"`, requires `within:`). `on_result: true` matches calls on the return value of a call to that class.
  - `narrow:` names a `Rigor::Effects::Narrowing` handler. `taint:` is restricted to `template-not-analysed` or `opaque-callable`.
  - `callee:` names a `Rigor::Effects::CalleeRule` (`rails_render`, `rails_render_partial`, `rails_implicit_render`) reading only call literals, owner class, and unit key; unresolved targets seed `taint_if_unresolved` on the propagator.
  - `callee_fallbacks:` (#1065) maps selector → ordered fallback selectors (consulted by `rails_render_partial` only for inherited formats; stops at `Analysis::TemplateUnits#declined_unit_keys`).
  - `responds: true` marks response-terminating calls so implicit-render unit rules stand down at top level (ignoring branches, rescue clauses, blocks/lambdas except `respond_to`/`respond_with`, `private`/`protected` via `Effects::Visibility`, nested `def`, and singleton methods).
- **Discharge & first-party standing:** `FirstParty.bundled?(id)` (derived from `plugins/rigor-<id>`) grants `effect_root:`, `discharge: true`, and `effect_ancestry:` (`EffectAncestry.new(child:, parent:, why:)`). Third-party plugins have `effect_root:`/`discharge:`/`effect_ancestry:` demoted with warnings on `PluginFacts#warnings` (`Registry::OwnershipError` drops undeclared roots). All plugin labels land in the **declared** lane, never `proven`.
- **`EffectEdge`:** `Rigor::Plugin::EffectEdge.new(receiver:, target:, why:, method: nil, singleton: false)` with closed `target:` enum (`:activerecord_callbacks`, `:perform_now`, `:mailer_body`), materialised as `Rigor::Effects::FrameworkUnits`. (`perform_later` → `perform` is only emitted when `queue_adapter = :inline`).
- **`EffectEntryPoints`:** `Rigor::Plugin::EffectEntryPoints.new(name:, globs:, why: "")`, registered into `Rigor::Effects::EntryPoints` for `effects.snapshot.reach:`.
- **Cache identity:** `PluginFacts#digest` joins `Effects::Identity`. `--incremental` effect snapshots are plugin-blind across load boundaries (see [`effect-summaries.md`](effect-summaries.md)).

#### Declared config defaults — `config_schema` `{ kind:, default: }` (ADR-40)

- `config_schema` accepts bare kind (`:string`) or `{ kind:, default: }`.
- `Manifest#config_schema` remains `{ String => Symbol }`; `Manifest#config_defaults` exposes frozen `{ String => value }` for keys with defaults.
- Declared defaults are validated against `kind:` at manifest construction (`ArgumentError` on mismatch).
- `Plugin::Base#initialize` merges `manifest.config_defaults.merge(user_config)` (frozen), so user config wins. `config_defaults` participates in `Manifest#to_h`/`#==`/`#hash`, not cache keys.

### `Rigor::Plugin::TypeNodeResolver` (ADR-13)

Base class for custom RBS::Extended `%a{rigor:v1:…}` type vocabulary resolvers (`type_node_resolvers:` on `Manifest`).

- Override `#resolve(node, scope) -> Rigor::Type::Base | nil` (`node` is `TypeNode::Identifier` or `TypeNode::Generic`; `scope` is `TypeNode::NameScope`; return `nil` to fall through).
- Engine aggregates resolvers in registration order (`Registry#type_node_resolvers`) into `Rigor::TypeNode::ResolverChain` (short-circuits when empty). Resolvers SHOULD be stateless and re-entrant.

### `Rigor::Plugin::Services`

Frozen DI container passed to `#initialize`, `#init`, and `#prepare`:

| Service | Type |
| --- | --- |
| `reflection` | `Rigor::Reflection` (module). |
| `type` | `Rigor::Type::Combinator` (module). |
| `configuration` | `Rigor::Configuration` (read-only project config). |
| `cache_store` | `Rigor::Cache::Store` or `nil`. |
| `trust_policy` | `Rigor::Plugin::TrustPolicy` ([`plugin-trust.md`](plugin-trust.md)). |
| `fact_store` | `Rigor::Plugin::FactStore` (per-run cross-plugin fact store, ADR-9). |

### `Rigor::Plugin::Registry`

Read-only snapshot returned by `Loader.load` and exposed as `Analysis::Runner#plugin_registry` (`Registry::EMPTY` is the frozen empty singleton).

| Method | Returns |
| --- | --- |
| `#plugins` | Loaded `Rigor::Plugin::Base` instances in deterministic order. |
| `#ids` | `Array<String>` of manifest ids, parallel to `#plugins`. |
| `#find(id)` | Lookup by id; `nil` when absent. |
| `#load_errors` | `Array<Rigor::Plugin::LoadError>` from loading and registry construction. |
| `#empty?` / `#any_load_errors?` | Predicates. |

### `Rigor::Plugin::LoadError`

Public exception for loader failures, carrying `plugin_ref`, `cause_class`, and `resolved_path` (`nil` if `require` failed outright).

## Internal surfaces (NOT public)

- `Rigor::Plugin::Loader` — internal infrastructure; entry point is `Loader.load(configuration:, services:, requirer:, feature_resolver:)`.

## `.rigor.yml` plugin entries

```yaml
plugins:
  - rigor-activerecord                  # bare gem name
  - gem: rigor-rspec
    id: rspec                           # required only when gem registers > 1 plugin
    config:
      include_specs: true
  - gem: rigor-rbs-inline
    enabled: false                      # opts entry out without requiring gem (ADR-93 WD3)
```

`Configuration#plugins` normalises all entries; `enabled:` defaults to `true`.

## Load order

Entries load in `.rigor.yml` order. Gems registering multiple classes require `id:` (otherwise `LoadError`); duplicate ids across entries raise `LoadError`.

## Bundled-plugin resolution ([ADR-93](../adr/93-default-rbs-inline-ingestion.md) WD5)

When `<engine root>/plugins/<gem>/lib/<gem>.rb` exists, the loader `require`s it by **absolute path** and prepends `<engine root>/plugins/*/lib` to `$LOAD_PATH` so bundled copies win over stale installed gems (#194). Trimmed single-binary packagings (ADR-27) fall back to bare gem-name `require`. `rigor doctor` flags any bundled plugin resolved outside the engine tree.

## Failure isolation (per ADR-2 § "Plugin Trust and I/O Policy")

Each plugin loads independently; registry construction reads each `#manifest` under the same isolation (a raising `#manifest` contributes nothing to construction-time aggregates and appends a `LoadError` naming the plugin class). `Analysis::Runner#run` surfaces each `LoadError` as an `:error` `Diagnostic` (`path:` loaded config file or `.rigor.yml` #2742, `line: 1`, `column: 1`, `source_family: :plugin_loader`, `rule: "load-error"`, `message:` suffixed with ` (loaded from <path>)` when `resolved_path` is present) and continues the run with remaining plugins.

## Concurrency and value-object shareability (ADR-15)

Although the shipped worker pool uses forked persistent workers (Ractor pool deferred), the plugin contract targets the stricter Ractor boundary:

- **Deeply frozen & `Ractor.shareable?` manifests:** `Manifest` and all nested carriers (`Macro::*`, `ProtocolContract`, `AdditionalInitializer`, `Consumption`, `TypeNodeResolver`, `source_rbs_synthesizer`) MUST be deeply frozen and `Ractor.shareable?` at construction.
- **Per-worker plugin instances via `Blueprint`:** `Rigor::Plugin::Blueprint` (frozen, `Ractor.shareable?`) carries the plugin class constant path `String` and deep-copied shareable `config`. Each worker calls `Blueprint#materialize(services:)` (`const_get` → `new` → `#init`) and runs `#prepare(services)` on its own instances at `WorkerSession` startup, rebuilding `fact_store` per worker. Mutable plugin state never crosses worker boundaries.
- **Documented exception:** `Environment::Reflection` (internal carrier behind `Rigor::Reflection`) is frozen but not `Ractor.shareable?` (holds `RBS::Location` objects, ADR-15 WD6), so it is rebuilt per worker from `Cache::Store`.
