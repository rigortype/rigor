# Configuration — `.rigor.yml` semantics

Status: **Stable.** This document specifies how `.rigor.yml` is validated: the three independent
tiers, which artifact is authoritative for what, and the rule for a namespace this implementation
reserves but never reads. The rationale lives in
[ADR-99](../adr/99-config-schema-authority.md); this document binds when the two disagree.

The user-facing key reference is [Manual ch. 3 — Configuration](../manual/03-configuration.md);
the frozen-surface commitment is [`docs/compatibility.md`](../compatibility.md) (the
[ADR-50](../adr/50-release-engineering-and-stability-strategy.md) WD1 surface document).

## Sources of truth

`.rigor.yml`'s surface has **two** co-equal sources of truth, and a change to one is incomplete
without the other:

| Artifact | Owns |
| --- | --- |
| [`lib/rigor/configuration/defaults.rb`](../../lib/rigor/configuration/defaults.rb), [`lib/rigor/configuration/coercion.rb`](../../lib/rigor/configuration/coercion.rb) | `DEFAULTS` — which keys exist, their defaults — and the coercers that give each value its runtime meaning (`coerce_effects`, `coerce_effects_snapshot` and `coerce_effects_policy` stay in `lib/rigor/configuration.rb`). |
| [`schemas/rigor-config.schema.json`](../../schemas/rigor-config.schema.json) | The declared shape of every key, including keys this implementation never reads (§ Reserved namespaces). |

The schema is **not documentation of the loader** — it is authoritative in its own right, and it is
the config schema for the `rigor-rs` port too, which carries this repo as a submodule and vendors the
file verbatim rather than maintaining its own. A key's shape is therefore settled here before any
implementation reads it (§ The reserve pipeline).

The schema reaches an editor through the `# yaml-language-server: $schema=` comment: `.rigor.dist.yml`
carries a relative path; `rigor init` writes an absolute URL. That URL and the schema's `$id` MUST
name the same location and MUST resolve — a schema that fails to load is indistinguishable from a
schema with no complaints, so silent rot here disables validation without any symptom.

## The three validation tiers

`.rigor.yml` is validated at three independent tiers. **Which tier a key answers to is part of its
design, not an implementation detail** — a key may sit in one tier, or all three.

| Tier | Checker | When | On failure |
| --- | --- | --- | --- |
| **1. Schema** | editor / CI | edit time | An editor squiggle. **No runtime effect whatsoever.** |
| **2. `Configuration` load** | this implementation | load time | `Rigor::ConfigurationError` (an `ArgumentError`) — the run stops. |
| **3. Config audit** | this implementation | check time | A STDERR warning, and a tagged entry under `config_warnings` in the `--format=json` payload. **The exit code is unchanged.** The language server shows each as a `window/showMessage` warning once per changed warning set, and the MCP tools that take a `config` argument carry them as `config_warnings` in their result ([`mcp.md`](mcp.md) § Additional content blocks). |

Tier 2 is for a value the loader cannot proceed on (a malformed `dependencies.source_inference[]`
entry, an out-of-range `budget_per_gem`, an `effects.snapshot.gate` outside the enum, an
`effects.snapshot.reach` entry naming no registered entry-point preset, a member of `effects.tolerated`
/ `effects.labels` / `effects.attribution` / `effects.envelopes[].effect` that is not a well-formed
effect label, an `effects.attribution` key that is not a method key, an `effects.envelopes[]` entry
naming both or neither of `match:` / `namespace:`, or one carrying no `effect:` bound at all). Tier 2
answers *shape*, not *meaning*: a label the effect registry has never heard of loads fine wherever it
appears, because an unknown label fails open and is `effect.unknown-label`'s business.

A file that is not parseable YAML at all fails the same way, one step earlier, with the position
re-rendered as `path:line:column` rather than in Psych's own prefix form. So does a file Rigor cannot
read as a configuration at all ([#3432](https://github.com/rigortype/rigor/issues/3432)): a YAML alias,
or a tag or value `YAML.safe_load` refuses (`!ruby/object:…`, a `:symbol`), names the file only,
because Psych gives no position for either; an `includes:` entry that names no file, a directory or an
unreadable file names the include and the directory of the file that references it; and an
auto-discovered `.rigor.yml` or `.rigor.dist.yml` that is a directory is an error, as an explicit
`--config=<dir>` is, rather than a skip to the next candidate. A NUL byte in any string of a configuration
file, a key or a value at any depth, is refused the same way: the message names the dotted key path (`plugins[0]`,
`effects.snapshot.path`) and the file, because a NUL has no legitimate use in a configuration and a key-by-key
list would miss the next key that a file-system or gem-name call reads ([#3471](https://github.com/rigortype/rigor/issues/3471)).
Both routes read a file as libyaml reads it, so a byte order mark (UTF-8 or UTF-16) loads the same under the CLI
and `rigor mcp` ([#3473](https://github.com/rigortype/rigor/issues/3473)). The CLI opens a file blocking, so a named
FIFO waits for its writer; it reads a configuration file that is not a regular file (`--config=<(…)`,
`--config=/dev/null`) as asked. Under `rigor mcp` every
configuration file a tool call reads MUST be a regular file ([`mcp.md`](mcp.md) § Configuration), and so MUST the `baseline:` and `signature_paths:` files a configuration names ([#3472](https://github.com/rigortype/rigor/issues/3472)).

**A tier-2 failure MUST reach the user as a `rigor:` line, never as a backtrace.** `Rigor::CLI#run`
rescues `Rigor::ConfigurationError` for every command, prints `rigor: <message>` and exits `64` — the
same shape a bad flag takes, because a mistake in `.rigor.yml` is the same kind of event. This is why
the class is narrower than `ArgumentError`: it separates *the user got the file wrong* from *Rigor got
itself wrong*, and only the first is presentable. It stays an `ArgumentError` subclass so the
long-standing tier-2 contract, and every caller outside the CLI that rescues by that name, are
unaffected. The message is the whole diagnostic — it MUST name the offending key, and where the answer
is knowable it MUST carry it (`effects.snapshot.reach`'s unregistered-preset error enumerates the
presets this project's plugins did register).

`core_root:` ([#2517](https://github.com/rigortype/rigor/issues/2517)) is tier 2 on both halves, and only its
shape is checked at load (a non-empty String). The directory itself is checked where the environment is built:
it must exist, be a readable directory, hold at least one `.rbs`, and neither sit inside nor contain one of the
project's signature roots, which would load its files twice (`Environment::CoreRoot.validate!` and
`.reject_overlap!`). The environment built from it is checked there too (`RbsLoader#verify_core_root!`). This
is not done at load, because a command that only reads a configuration, such as the language server's reload,
must not fail on a core that is not generated yet. A class of the selected core that builds an environment
but not a definition is not raised (definitions build lazily, mid-analysis); its
`rbs.coverage.definition-build-failed` row is authored `:error` instead of `:warning` when every signature file a
failure names is under the selected core. A failure that also names a project file, such as a `sig/` collision,
keeps its warning, so selecting a core does not turn an already tolerated collision into a failing build. The
overlap test compares resolved paths: the project-signature walk does not follow a symlinked directory, so a
`sig/` link to a core kept elsewhere loads once and is accepted. Both raise
`Rigor::Environment::CoreRootError`, a `ConfigurationError`, so the run stops with a `rigor:` line and exit `64`.
Unlike a `signature_paths:` entry, an unusable selected core is never tier 3: the run has no fallback that is not
wrong. The default core would accept the APIs the selection removes, and the empty environment a failed build
otherwise degrades to would accept every call.

One tier-2 check does not run at load: an `effects.snapshot.reach` **preset name** is validated where
the snapshot expands it, because presets are registered by plugins and the plugins load *from* the
configuration being validated. Load time checks the entry's shape; the registry is only complete once
analysis begins. The two halves are `Configuration::Coercion.coerce_effects_reach` and
`Rigor::Effects::EntryPoints.resolve!`, and the CLI renders both the same way. Tier 3 is for a
value that is well-formed but **does not do what it appears to do** — the class of mistake whose only
symptom is confusing and downstream. Usually it resolves to nothing: a missing signature path, an
unknown library name, an inert suppression, an unrecognised top-level key.
Tier 3 warns and never errors, because a partial or forward-looking config is a valid setup, and it
never fires on an unset default.

Tier 3 audits only what an analysis reads. `test_paths:` is outside it: `rigor check` never reads the
test roots, and a checkout that legitimately lacks them (a sparse checkout, a container image without
`spec/`) would otherwise warn on every run and fail `rigor doctor` over a correct config. Their one
reader, `rigor sig-gen --params=observed`, names a declared root that does not exist on its own stderr.

One tier-3 finding widens "resolves to nothing" by a step, to a value that resolves to *part* of what
it looks like: a `signature_paths:` entry naming a **bundled plugin's own `sig/`** while `plugins:`
does not name that plugin. The RBS loads and the manifest does not, so the ADR-26 `open_receivers:`
membership that manifest carries never applies, and the plugin's deliberately partial declarations are
read as complete. The symptom is tier 3's usual one — a cluster of high-confidence
`call.undefined-method` on code that runs — which is why it is reported the same way. It is reported
and **not repaired**: teaching the check rules to recognise this route would add a fourth path to
open-receiver protection, which is the question
[#660](https://github.com/rigortype/rigor/issues/660) is open to settle. The finding names the plugin
and the one edit that fixes it; the diagnostics it explains keep firing until then.

Tiers 1 and 3 overlap on unrecognised **top-level** keys, and both are needed: tier 1 catches the
mistake as it is typed but only for a user whose editor loads the schema, while tier 3 always runs.
`Configuration::KNOWN_KEYS` is the complete set a conforming file may carry (the `DEFAULTS` keys +
`includes:` + the reserved namespaces); anything else is recorded on `Configuration#unknown_keys` —
the loader fetches each key it owns and never enumerates the rest, so without that record the keys
are gone before the audit sees a Configuration.

**Tier 3 covers top-level keys only.** A nested check would need each group's known key set, and
`DEFAULTS` cannot supply it: `DEFAULTS["dependencies"]` omits `budget_overrun_strategy`, which is
real, documented, and schema-declared — a `DEFAULTS`-keyed nested check would flag a working config.
`severity_overrides:` is an open map of rule ids besides. Nested unknown keys are tier 1's job: every
nested object in the schema is `additionalProperties: false`, and the gate below keeps it complete.

## Path-valued keys

A path-valued setting names a file or directory in `.rigor.yml` (or, for `BUNDLE_PATH`, in Bundler's own
config). It is resolved by `Rigor::ConfigPath.absolute`, which anchors a relative value at the directory of the
file that names it (the project root for the keys resolved after load) and normalises with `File.absolute_path`
semantics: `.` and `..` are resolved, and nothing else is.

Home-directory spelling follows `File.expand_path` for exactly two forms:

- `~/x` expands to `<home>/x`, and a bare `~` to `<home>`, where `<home>` is `Dir.home`. This is what Bundler does
  with `BUNDLE_PATH: "~/gems"`, and what a `.rigor.yml` author writing `~/projects/app` means.
- `~name` is a literal directory name. `~name/x` resolves to `<config dir>/~name/x`. The loader does not use
  `File.expand_path` here, because it reads `~name` as the home of a user called `name` and raises `ArgumentError`
  when that user does not exist, which crashed `rigor check` on a project directory named `~drafts` (#1510).
  Resolution never raises on a `~`.

The rule covers `paths:`, `signature_paths:`, `core_root:`, `test_paths:`, `pre_eval:`, the nested `plugins_io.allowed_paths:`,
each `includes:` entry, `bundler.bundle_path:`, `bundler.lockfile:`, and `rbs_collection.lockfile:`, plus the
`BUNDLE_PATH` value read from `.bundle/config` (project or user-global). It does not cover `cache.path:`,
`baseline:`, or `effects.snapshot.path:`, which stay literal and relative to the working directory.

Bundler itself expands `~user/` in `BUNDLE_PATH`; Rigor keeps `~name` literal, so `BUNDLE_PATH: "~deploy/gems"` is
not followed.

The run and the incremental write guard expand the lockfile settings through the same helper per resolver
(`LockfileResolver.configured_lockfile_path`, `RbsCollectionDiscovery.configured_lockfile_path`), so the guard
watches the lockfile the run reads. `ConfigAudit` calls `ConfigPath.absolute` directly, with the same result.

It does not cover a path Rigor is asked to *analyse* at run time: a CLI path argument, a template-unit path, or
the runner's file sets. The shell has already expanded a `~` in an argument by the time Rigor sees it, so a `~`
that survives is a directory name, and those sites use `File.absolute_path` directly. The template-unit path
arithmetic (`Analysis::TemplateUnitPaths.relative`) follows that rule.

## Reserved namespaces

A **reserved namespace** is a top-level key this implementation declares in the schema and never
reads. It exists so a sibling implementation can carry keys for concepts this one does not have,
while a single `.rigor.yml` still feeds both.

A reserved namespace answers to **tier 1 only**:

- It is declared in the schema, with its shape constrained — an undeclared key inside it is an error,
  because the reservation is authoritative rather than a mirror of whatever the other implementation
  happens to ship (ADR-99 WD2).
- This implementation **never reads, validates, or coerces it**, and **never errors on it** however
  invalid its value. It does not reach `Configuration`, and the config audit produces no finding for
  it. A value the schema itself would reject still loads and checks clean.

Reserved namespaces are enumerated in `Rigor::Configuration`. `rigor_rs:` (the `rigor-rs` port) is
the only one today.

## The reserve pipeline

A key belonging to a sibling implementation follows a fixed order:

> propose in the sibling → **reserve in this repo's schema** → implement in the sibling → release here
> → release the sibling

Reserving *before* implementing is what keeps a user's editor from flagging a key their newly-updated
sibling just started requiring. A sibling key therefore cannot ship faster than this repo's release
cadence; that cost is the ordering's price and is accepted deliberately (ADR-99).

## Gates

Both sources of truth are pinned, and the two axes are separate because one cannot reach the other:

- **`DEFAULTS` → schema, nested.** Every key in `Configuration::DEFAULTS`, at every depth, has a
  schema entry with a matching shape (`spec/rigor/config_schema_spec.rb`). Enum-valued keys are
  pinned against the runtime `VALID_*` constants.
- **Reserved namespace → schema.** A separate axis: a reserved namespace is **by definition not a
  `DEFAULTS` key**, so the axis above can never reach it. Every reserved namespace has a schema
  entry, and every schema-declared reservation is in the reserved list.
- **`$id` ↔ the init-written URL.** Read from one constant so they cannot disagree.

Every config appearing in the manual validates against the schema.
