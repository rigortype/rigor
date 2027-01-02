# Effect Summaries — Collection and Propagation

Status: **Draft.** Specifies how Rigor collects, propagates, checks, snapshots, and caches effect summaries ([ADR-103](../adr/103-effect-labels.md)). Label grammar, subsumption, shared registry, lanes, and taint causes are normative in [`effect-labels.md`](../type-specification/effect-labels.md).

## Observational Collection & Activation

- **Observational invariant:** During file analysis, collection MUST NOT trigger on-demand method walks, resolve declined calls, mutate a `Scope`, or affect inferred types/diagnostics (gated by a byte-identical diagnostic stream vs collection off).
- **Deferred operands:** Unentered operands (`return` values, `yield`/`super` args, interpolations, splat operands) are typed after file diagnostics exist inside the dependency recorder with run-wide reporters detached and no return-memo writes.
- **Activation:** Active unless `.rigor.yml` writes `effects: false` (presence, not truthiness; `effects: {}` enables it). `rigor lsp` defaults off unless `effects.lsp: true`; `rigor effects` forces collection on. `%a{rigor:v1:effect …}` / `%a{pure}` annotations never activate collection under `effects: false`. When off, recording guards reduce to a single integer read.

## Unit Identity & Placement

- **Units:** `Class#method` (instance), `Class.method` (singleton), `<toplevel>#method`, `define_method(:literal)` (`Class#literal` / `Class.literal`), `attr_*` readers (`∅`) / writers (`writes-this`, or + `writes-global` on singleton), and `view:<logical_name>` (template units). Reopenings union.
- **Placement:** Receiver-less `def` binds to the lexical default definee (`class << self` switches to singleton); `define_method` / `attr_*` bind to `self`. Nested `def` / literal `define_method` start a new unit; block literals join the enclosing unit. Unplaced definitions (`Class.new` blocks, non-`self`/`singleton_class` `*_eval`, non-constant `def obj.x`, `class << expr`) and class bodies are not units.

## Unit Scan & Catalogue

- **Origins (line-free):** `(what, source)` with `:catalogue` / `:construct` in the **proven** lane and `:attribution` / `:envelope` in the **declared** lane. Scans record `xstring` (`io.process`), `gvar`/`cvar` reads/writes (except frame-local `$~`/`$_` outside `define_method` writes, `$!`, `$@` reads), `@ivar` writes (`writes-this.memo` when every write matches memo shape; `writes-global` on class side), `alias`/`undef`/`define_method` (`writes-global`), mutating calls, `super` edges, receiver class projections (unions project iff all non-`nil` arms agree), taints (`dynamic-receiver`, `dynamic-send`, `opaque-callable`, `unresolved-self-call`, `unresolved-super`, `unevaluated-call`, `unknown-ownership`, `collector-error`, `plugin-attribution`, `template-not-analysed`), and the `unclaimed` bit (for `rigor sig-gen` only; never affects `exhaustive` or diagnostics).
- **Ownership of mutating calls:** `self`/`@ivar`/implicit → `writes-this` (`writes-global` on singleton); `@@cvar` → `writes-global`; parameter (or exposed `*rest`/`**opts`) → `writes-args`; provably frame-owned local/allocation or unexposed `*rest`/`**opts` → no label; otherwise `unknown-ownership` taint. Unprovable ownership MUST taint rather than fabricate a proven label.
- **Catalogue (`data/effects/core.yml`):** Rows are upper bounds with `why:` (may be `∅`). Listed classes fall back to `defaults:` postures (`value` → `∅`, world postures → posture labels; unlisted classes emit nothing and do not taint). Postures MUST NOT answer for implicit-self/`self.` calls, unnamed `Dynamic` receivers, or `send`/`call`. Argument-literal narrowing handlers (`kernel_open`, `file_open`, `pathname_open`, `time_new`, `random_new`, `uri_open`, `sql_verb`, `path_resolution`) degrade to the row's upper bound.
- **`purity:` prohibition:** `data/builtins/` `purity:` MUST NOT be read as an effect source.

## Merging and Propagation

- **Per-file collections:** `FileCollection` merges associatively and commutatively in one pass (`O(files + methods)`).
- **Edge resolution:**
  1. Walk receiver class, instance `includes`, and superclasses (step 1 settles `unclaimed`), then join project subclass overrides (step 2, closed-world). Unresolved ordinary edges are dropped (not tainted).
  2. Singleton `new` resolves to `#initialize` (preferring `def self.new`; declining `OPAQUE_ANCESTOR`; dropping subclass join on constant receivers; localising `writes-this` unless `foreign_self`). Closed-project classes with no `#initialize` up to `Object`/`BasicObject` are claimed with empty effects.
  3. `super` edges start above the enclosing class, never join subclasses, and taint `unresolved-super` on miss.
- **Fixpoint:** Monotone sorted worklist over finite sets (`proven`, `undischarged`, `declared`, `causes`, and conjunctions `exhaustive`, `unclaimed`). Rendering strips `declared` labels already in `proven`.

## Envelopes, Liskov, and Plugins

- **Project vs external envelopes:** Project `.rbs` and `virtual_rbs` are parsed directly for checking (`EnvelopeCheck`: per-method > class-level > `effects.envelopes:` first-match config) so cached `<cached>` locations and gem RBS never bound project methods. `LiskovCheck` emits `effect.liskov-widened` over raw per-method annotations and resolved superclasses. `EnvelopeIndex` reads built-env method annotations for call-site `declared` imports and `dynamic-receiver`/`unresolved-self-call` discharge. `effect.unknown-label` rides `EnvelopePass` under `effects.check`; `effect.annotations-unchecked` is retired (kept in `ALL_RULES` for compatibility).
- **Policy discharge (`effects.tolerated:`):** Discharges origins where any label is tolerated (`EnvelopeCheck` reads `undischarged` unless `--no-tolerated-effects`).
- **Plugins & config attribution:** [`Manifest`](plugin.md#rigorpluginmanifest) effect fields compile once per process into `PluginFacts` (lazy when `effects: false`; no plugin code executes during effect scans). First-party bundled plugins with `discharge: true` bound `dynamic-receiver`, `unresolved-self-call`, and ownership; third-party claims and `effects.attribution:` add `declared` bundles + `plugin-attribution` taint. `EffectEnvelopePass` runs outside `analysis.run-diagnostics`.

## Snapshot, Failure Isolation, and Caching

- **Snapshot document:** Hand-written JSON-compatible YAML with `schema`, `rigor`, `vocabulary`, `config_digest` (excluding `effects.lsp`), `methods:` (direct), and `reach:` (transitive closure from globs or `EntryPoints` presets). Omitted by default when trivial, taint-only, or `attr-writer`-only (`--full` keeps all rows).
- **Judgment & explain:** `SnapshotDiff` checks `symmetric` (any event) or `additions` (`symbol-added`, `label-added`, `declared-added`, `exhaustive-lost`, `regeneration`, `missing-snapshot`), applying per-origin tolerance unless `--strict-tolerated` / `--no-tolerated-effects`. `rigor effects explain` runs shortest-path BFS; drift positions parse lines lazily.
- **Failure isolation:** Unit scan error → non-exhaustive unit + `collector-error`; file error → empty `failed?` file collection; propagation error → empty table.
- **Caching & parallelism:** `Effects::Identity` keys `analysis.run-effects-table`, `analysis.run-effects`, and `IncrementalSnapshot#effect_collections` independently of diagnostic cache keys (`effects:` omitted from `Configuration#to_h`). Collecting runs pin to the `fork` pool when available and degrade to sequential otherwise.
