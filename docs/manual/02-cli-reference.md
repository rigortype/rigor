# CLI command reference

Every Rigor command is a subcommand of `rigor`:

```sh
rigor <command> [options] [arguments]
```

`rigor help` prints the command list; `rigor version` prints the
installed version. Unknown commands or malformed options exit `64`.
Every command that loads configuration accepts `--config=PATH` to
override auto-discovery.

## `rigor check`

Analyse Ruby source for type errors and report diagnostics.

```sh
rigor check [paths...]
```

When `paths` are omitted, Rigor checks `paths:` from `.rigor.yml`. When
explicit paths are given, only those files are reported on, though
declarations in configured `paths:` (and literal `require_relative`
targets) are still read for constant/method resolution.

| Option | Effect |
| --- | --- |
| `--config=PATH` | Use a specific config file (missing path exits `64`). |
| `--format=FORMAT` | `text` (default), `json`, or CI-native `sarif`, `github`, `gitlab`, `checkstyle`, `junit`, `teamcity` ([CI](11-ci.md)). |
| `--no-ci-detect` | Disable CI auto-detection (`RIGOR_CI_DETECT=0` does the same). |
| `--explain` | Surface fail-soft fallback events as `info` diagnostics. |
| `--no-cache` | Skip reading/writing the persistent cache and incremental snapshot. |
| `--incremental` | Re-analyse only changed files and their dependents; serve the rest from the snapshot ([Caching](12-caching.md)). |
| `--clear-cache` | Delete the cache directory before running. |
| `--cache-stats` | Print cache inventory at end of run (stderr under non-`text` formats). |
| `--[no-]stats` | Print run summary (files, classes, memory, wall time) to stderr. Default on. |
| `--coverage` | Add a type-precision coverage block (second pass; off by default). |
| `--workers=N` | Run per-file analysis across `N` parallel worker processes (default `0`). |
| `--baseline=PATH` | Load a baseline file, overriding config. |
| `--no-baseline` | Ignore any configured baseline. |
| `--baseline-strict` | Fail on any baseline drift. |
| `--fail-on=SEVERITY` | Exit `1` when any diagnostic at or above `error` (default), `warning`, or `info` survives baseline filtering. |
| `--treat-all-as-inline-rbs` | Force `rigor-rbs-inline` to read `# @rbs` / `#:` without `# rbs_inline: enabled`. |
| `--bleeding-edge[=ids]` | Adopt queued next-major features (all or comma-separated `ids`; see [`rigor show-bleedingedge`](#rigor-show-bleedingedge)). |
| `--no-bleeding-edge` | Ignore configured `bleeding_edge:` for this run. |
| `--no-tolerated-effects` | Judge effect envelopes as if `effects.tolerated:` were empty. |
| `--tmp-file=PATH --instead-of=PATH` | Editor mode: analyse `PATH` using the buffer in `--tmp-file` (once per run; exit `64` if repeated or paired singly). |

Exit `0` when no diagnostic meets `--fail-on` (default `error`), `1`
when any does, `64` on usage error.

### Editor mode scope

`--tmp-file` / `--instead-of` alone reports diagnostics only for the
buffer's file (even if outside `paths:`). Adding `--incremental`
substitutes the buffer into a whole-project re-check against the
existing snapshot (never writing the snapshot) so callers see unsaved
return-type changes. New/unsaved files are supported. Without a
snapshot, Rigor notes this on stderr and analyses the buffer alone.

## `rigor init`

Write a starter `.rigor.dist.yml`.

```sh
rigor init [--path=PATH] [--force] [--no-plugins]
```

`--path=PATH` chooses another target; `--force` overwrites an existing
file (otherwise exit `1`). Unwritable/missing-parent targets exit `64`
without creating directories. When `Gemfile.lock` is present (unless
`--no-plugins`), matching bundled plugins are suggested commented out
under `plugins: []`; in a Rails app (`config/application.rb`), `app`
and `lib` are suggested as commented `paths:`.

## `rigor annotate`

Reprint `FILE` with trailing `#=> <type>` comments on each evaluated
line (and return types on `def` headers). See
[Inspecting inferred types](05-inspecting-types.md).

```sh
rigor annotate [options] FILE
```

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Override config discovery. |
| `--format=FORMAT` | `text` (default) or `json` (`{ "schema_version": 1, "annotations": { "<line>": "<type>" } }`). |
| `--[no-]color` | Force or disable ANSI color (honours `NO_COLOR`). |
| `--[no-]bat` | Force or disable syntax highlighting via `bat` (default on when color is enabled and `bat` is on `PATH`). |

Re-running replaces existing `#=>` (and legacy `#=> dump_type:`)
comments in-place. Exit `0` on success, `1` on missing file, syntax
error or an unsupported `target_ruby`, `64` on usage error.

## JSON documents

Every `--format=json` object document starts with `"schema_version": 1`
(plus `"mode"` where a command has multiple modes), except `rigor lens`
(`schema` / `revision`), `rigor baseline dump` (`version`), CI formats
(`sarif`, `gitlab`, …), and the legacy shapes of `rigor type-of`,
`rigor explain`, and `rigor trace` (which print a stderr deprecation
notice).

## `rigor type-of`

Print inferred types at one or more source positions.

```sh
rigor type-of [options] FILE:LINE[:COL] [FILE:LINE[:COL] ...]
rigor type-of [options] FILE LINE COL
```

The repeatable colon form omits `COL` to list up to 40 expressions on
that line (outermost first). Accepts `--format=text|json`, `--trace`
(append fail-soft fallbacks), `--config=PATH`, and `--tmp-file` /
`--instead-of`.

- **Cross-file context:** Reads declarations (and `parameter_inference`
  call-site types when no project file has changed) read-only from an
  existing `rigor check --incremental` snapshot; otherwise types the
  file standalone (`Dynamic[top]` for external constants).
- **Templates:** Probes plugin-compiled templates (e.g. ERB under
  `rigor-actionpack`) at template `LINE:COL` when the column maps
  uniquely to verbatim compiled Ruby; otherwise exits `1` (`no
  expression found at …`).
- **Exit codes:** an unsupported `target_ruby` in the configuration also exits `1`.
- **Environment:** Probe commands (`type-of`, `type-scan`, `trace`,
  `annotate`) build their environment fresh without the persistent cache
  (matching `rigor check --no-cache`).

## `rigor lens`

Map file declarations with types and provenance (experimental). See
[Inspecting inferred types](05-inspecting-types.md).

```sh
rigor lens [options] FILE...
```

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Override config discovery. |
| `--format=FORMAT` | `text` (default) or `json` (`lens/v0` document). |
| `--workers=N` | Worker process count for a cold run. |
| `--claims=REQUEST` | Check doc type claims against authored contracts (`--format=json` only; invalid/stale request exits `64`). |

Shares the `.rigor/cache` incremental cache with `rigor check --incremental`.
Text output prints `LINE:HASH` anchors, `[provenance]` tags,
`[contested]` markers for multi-definition methods, and `omitted` lines
for unmodeled constructs. Exit `0` if at least one file has
`status: "ok"`, `1` otherwise, `64` on usage error.

## `rigor definition`

Print the sites that define a symbol or the name at a position (experimental).
See [Finding definitions and references](20-navigating-code.md).

```sh
rigor definition [options] TARGET
rigor definition 'Order#total'
rigor definition app/models/order.rb:12:8
```

`TARGET` is `Foo`, `Foo#bar`, `Foo.baz` or `FILE:LINE:COL` (1-based, the
column counted in bytes as `type-of` counts it). Names are the classes,
modules and constants your `paths:` files declare or assign. A name that matches only
the end of one or more project names lists them and exits `2`.

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Override config discovery. |
| `--format=FORMAT` | `text` (default) or `json` (`navigation/v0` document). |
| `--overrides` | For a method name, add the definitions in project descendants. Only the files in `paths:` are read for them; a test's subclass is not listed, and the answer says when one may exist. |

Each site prints as `path:line:col` with its source line and a caret. Exit
`0` when answered, `1` when refused (the reason is on stderr; a method no
`def` defines, such as an `attr_reader`, is one), `2` for an ambiguous
name, `64` on a usage error.

## `rigor references`

Print every place your project spells a method's name, grouped by what Rigor
can say about it (experimental). See
[Finding definitions and references](20-navigating-code.md).

```sh
rigor references [options] TARGET
rigor references 'Order#total'
rigor references app/models/order.rb:12:8
```

`TARGET` is `Foo#bar`, `Foo.baz` or `FILE:LINE:COL` on a `def` name or a call.
`bound` rows are calls and definitions of this method. Every other row is
`unresolved` with a reason code (for example `site.untyped-receiver`: the
receiver's type is unknown; `mention.symbol`: a symbol spells the name), or
decided to be something else (`foreign`, `inert`, `other_name`). Nothing is
left out without a count.

An answer never proves a method is unused: it does not see names built at run
time (`public_send("export_#{kind}")`), callers outside your project's files
(a gem, the framework), git-ignored files or calls that do not spell the name
(`Foo.new` for `initialize`, `x.()`, interpolation, `for`, `&x`, pattern
matching), and it says so every time. Each row prints as `line:col source`
under its file's path.

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Override config discovery. |
| `--format=FORMAT` | `text` (default) or `json` (`navigation/v0` document). |
| `--limit=N` | Print at most `N` rows (default 200). Headers keep the totals. |
| `--offset=N` | Skip the first `N` listed rows. |
| `--mentions` | List every `mention.*` row, not the first 5 of each group. |
| `--verdict=NAME` | Also list the rows of `foreign`, `inert` or `other_name`. |
| `--deadline=SECONDS` | Stop typing files after `SECONDS`; the rows left out are `world.incomplete`. |

Exit `0` when answered (also with no `bound` row), `1` when refused (the reason
is on stderr), `2` for an ambiguous name, `64` on a usage error.

## `rigor symbols`

List the declarations of your project whose name contains a query (experimental).
See [Finding definitions and references](20-navigating-code.md).

```sh
rigor symbols [options] QUERY
rigor symbols invoice
rigor symbols 'Order#tot'
```

`QUERY` is matched case-insensitively against the full name as printed
(`Foo::Bar`, `Foo#bar`, `Foo.baz`), with `#`, `.` and `::` taken literally,
so a leading `::` is matched as text: it finds only names nested under another,
never a top-level one.
Each row is a class, module, method or constant with `path:line`, and its name
can be passed back to `rigor definition` or `rigor references`. A method no
`def` writes in a file (`attr_reader`, `define_method`, `alias`) is listed
without a line, and says so. No match is not proof that a name does not exist.
Every answer ends with what is not listed: among others, inherited and mixed-in
methods under the receiving name, classes and constants written in `class << self`, names
that `delegate` or `attr` make, and files outside `paths:`.

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Override config discovery. |
| `--format=FORMAT` | `text` (default) or `json` (`navigation/v0` document). |
| `--limit=N` | Print at most `N` rows (default 200). The total is still printed. |
| `--offset=N` | Skip the first `N` rows. |

Exit `0` whether or not anything matches, `1` on an unsupported `target_ruby`, `64`
on a usage error.

## `rigor trace`

Replay type inference step-by-step for `FILE`. See
[Inspecting inferred types](05-inspecting-types.md).

```sh
rigor trace [options] FILE
```

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Override config discovery. |
| `--delay=SECONDS` | Autoplay interval (default: step on key press; `q` quits). |
| `--line=N` | Replay only events starting on line `N`. |
| `--verbose` | Include every `enter` and `result` frame (default: `bind`, `union`, `dispatch` milestones). |
| `--format=FORMAT` | `text` (default, TTY animation) or `json` (raw event array). |

Exit `0` on success, `1` on missing file, syntax error or an unsupported
`target_ruby`, `64` on usage error.

## `rigor type-scan`

Report `Scope#type_of` AST coverage across `PATH...` (diagnostic for
engine fallbacks to `Dynamic[top]`).

```sh
rigor type-scan [options] PATH...
```

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Override config discovery. |
| `--format=FORMAT` | `text` (default) or `json` (`schema_version: 1`). |
| `--limit=N` | Max unrecognized examples in text mode (default `10`). |
| `--show-recognized` | Include node classes with 0 unrecognized visits. |
| `--threshold=RATIO` | Exit `1` if `unrecognized / visited` exceeds `RATIO`. |

Exit `0` within threshold with no parse errors, `1` on threshold
breach, parse errors or an unsupported `target_ruby`, `64` on missing/invalid paths or
flags.

## `rigor effects`

Report transitive method effect labels (`proven` and `≤ [declared]`
lanes) and manage the committed `.rigor-effects.yml` snapshot. See
[Effect labels](19-effect-labels.md) for the workflow and vocabulary.

```sh
rigor effects [PATH...]                       # report (analyses configured paths:; PATH filters output)
rigor effects {update,check,diff,explain}     # snapshot management
```

| Option | Applies to | Effect |
| --- | --- | --- |
| `--config=PATH` | all | Override config discovery. |
| `--format=text\|json` | all | Output format (`json` adds per-origin direct summaries). |
| `--full` | all | Include pure/empty methods omitted by default. |
| `--label=LABEL` | report | Filter to methods carrying `LABEL` or a child label. |
| `--limit=N` | report | Cap printed rows. |
| `--why` | report | Expand unresolved reasons and plugin provenance rows. |
| `--pure` | report | List pure exhaustive methods suitable for `%a{pure}`. |
| `--list-labels` | report | Print the active label vocabulary and exit. |
| `--baseline=PATH` | `check`, `diff`, `explain` | Compare against an alternate snapshot file. |
| `--strict-tolerated` | `check`, `diff`, `explain` | Fail on drift even if confined to `effects.tolerated:`. |
| `--no-tolerated-effects` | all | Judge as if `effects.tolerated:` were empty (report is always undischarged). |
| `--symbol=KEY` | `explain` | Explain one specific symbol instead of changed entries. |

`rigor effects update` writes `effects.snapshot.path:` (exit `64` if
unwritable). `rigor effects check` exits `0` when fresh, `1` on drift
per `effects.snapshot.gate:` (`symmetric` or `additions`); all other
modes exit `0` on success. Every mode but `--list-labels` exits `1` on an unsupported `target_ruby`.

## `rigor explain`

Print the catalogue entry for a rule, family, or `sig-gen` skip
reason (or list all rules when called with no argument).

```sh
rigor explain [--format=text|json] [<rule>|<family>|<skip-reason>]
```

- **No argument:** Lists all rules and `sig.skipped.*` reasons (`json`
  emits the rule array only).
- **`<rule>` / `<family>`:** Prints full entry (severities by profile,
  evidence tier, firing rules, suppression syntax, doc link); `--format=json`
  emits a JSON array.
- **`<skip-reason>`:** Explains a `rigor sig-gen` skip token (e.g.
  `sig.skipped.untyped-return`); `--format=json` emits a single object.

Exit `0` on success, `64` on unknown rule/option.

## `rigor diff`

Compare current diagnostics against a saved `rigor check --format=json`
snapshot (`+ NEW` regressions, `- FIXED` progress).

```sh
rigor diff [--current=PATH] [--config=PATH] [--format=text|json] <rigor-check.json> [paths...]
```

Identity is `(path, line, column, rule, source_family, message)`
(severity changes do not register). `--current=PATH` compares a saved
JSON file instead of running `rigor check` (ignoring `[paths...]`).
`--format=json` emits `{ "schema_version": 1, "baseline",
"baseline_count", "current_count", "new", "fixed" }`.

Exit `0` if `new` is empty, `1` if any new diagnostic appears, `64` on
missing/invalid JSON or usage error.

## `rigor sig-gen`

Emit RBS signatures inferred from Ruby source. See
[handbook chapter 11](../handbook/11-sig-gen.md) for classification,
inline-RBS handling, and `--params` details.

```sh
rigor sig-gen [options] [paths...]
```

| Option | Effect |
| --- | --- |
| `--print` | Write RBS to stdout (default; mutually exclusive with `--diff`, `--write`, `--check`). |
| `--diff` | Write unified diff against existing RBS. |
| `--write` | Write RBS to `sig/<path>.rbs` (repairs bare generic headers; skips user-authored members). |
| `--check` | Dry-run of `--write`; exits `1` if anything would change or be refused (CI gate). |
| `--overwrite` | Allow tighter returns and disagreeing inline declarations to overwrite existing `sig/`. |
| `--include-private` | Emit private and protected methods too. |
| `--params=untyped\|observed\|observed-strict` | Parameter-typing policy (default `untyped`). |
| `--observe=PATH` | Call-site observation path (repeatable; defaults to `test_paths:`). |
| `--new-files` / `--new-methods` / `--tighter-returns` | Filter emitted proposals by classification. |
| `--effect-envelopes` | Emit `%a{rigor:v1:effect …}` for effectful methods (requires an explicit `effects:` block in `.rigor.yml`). |
| `--no-cache` | Skip the effect-collection cache. |
| `--format=text\|json` | Output format (`json` includes `candidates` with `skip_reason` / `refused`). |

`--write` and `--check` validate generated RBS with the RBS parser
before writing and refuse unparseable files (exit `1`). Exit `0` on
success, `1` if no paths are readable, `--check` detects drift,
inline/parse refusals occur, or `target_ruby` is unsupported, `64` on invalid `--config` or unwritable
output path.

## `rigor lsp`

Run the Language Server over stdio. See
[Editor integration](09-editor-integration.md).

```sh
rigor lsp [--transport=stdio] [--log=PATH] [--config=PATH]
```

`stdio` is the only transport. `--log=PATH` appends JSON-RPC wire
messages (`<-` / `->`) and server debug output (exit `64` if `PATH` is
unwritable). Without `--log`, debug output goes to stderr.

## `rigor baseline`

Manage diagnostic baselines. See [Baselines](06-baseline.md).

```sh
rigor baseline <generate|regenerate|dump|drift|prune> [options]
```

| Subcommand | Purpose |
| --- | --- |
| `generate` | Write a fresh baseline (`--force` to overwrite). |
| `regenerate` | Rewrite the baseline unconditionally. |
| `dump` | Print baseline contents (`--rule`, `--file`, `--format=text\|json`). |
| `drift` | Audit bucket drift (`--only=within\|over\|cleared\|reducible`). |
| `prune` | Drop cleared buckets (`--dry-run` previews). |

`generate` / `regenerate` accept `--output=PATH` and
`--match-mode=rule|message`; `dump` / `drift` / `prune` accept
`--baseline=PATH`. Positional path arguments or unwritable targets
exit `64`. Every subcommand but `dump` exits `1`, writing nothing, on
an unsupported `target_ruby`.

## `rigor triage`

Summarise diagnostics by rule distribution, aggregated class/method
`selectors`, per-file hotspots, and heuristic hints. See
[Baselines](06-baseline.md).

```sh
rigor triage [--top=N] [--hints-only|--selectors-only|--no-hints] [--include-info] [--format=text|json] [paths]
```

Counts `error` + `warning` by default (`--include-info` includes
`info`). `--format=json` emits `selectors` with `{receiver, method,
count, files, rules}` (literals folded to class). Advisory: exits `0`
on completion, `64` on usage error.

## `rigor unused`

Report unreachable project classes and modules as a dead-code review
queue. See [Removing dead code](18-removing-dead-code.md) for root
sources, plugin integration, and `cannot decide` handling.

```sh
rigor unused [--entry-point=GLOB...] [--limit=N] [--format=text|json] [--config=PATH] [paths]
```

| Option | Effect |
| --- | --- |
| `--entry-point=GLOB` | Repeatable glob of root files (alongside file-level references and plugin roots). |
| `--limit=N` | Truncate printed lists in text mode. |
| `--format=text\|json` | Output format (`json` emits `schema_version: 1` with reachable, test-only, undecidable, and unused buckets). |
| `--config=PATH` | Override config discovery. |

Refuses `--incremental` (exit non-zero) because reachability requires
a whole-project scan. Exits `0` on completion, `1` on an unsupported `target_ruby`,
`64` on usage error.

## `rigor coverage`

Report type-precision, type-protection, and mutation-effectiveness
coverage. See [Type-protection coverage](15-type-protection-coverage.md)
for tier details and workflows.

```sh
rigor coverage [options] [paths]
```

| Option | Effect |
| --- | --- |
| `--config=PATH` | Override config discovery. |
| `--format=text\|json` | Output format (`json` sets `mode` to `precision`, `protection`, `mutation`, or `protection-fused`). |
| `--threshold=RATIO` | Exit `1` if the active ratio falls below `RATIO` (`0.0`–`1.0`). |
| `--protection` | Report receiver-protection ratio and "add a type here" targets. |
| `--mutation` | (With `--protection`) Mutate dispatch sites to measure real kill rate (defaults to git-changed `.rb` files). |
| `--with-tests` | (With `--protection --mutation`) Run tests on type-survivors (`type-protected` / `test-protected` / `unprotected`). |
| `--test-command=CMD` | Test runner command for `--with-tests` (default `bundle exec rake`; runs without a shell). |
| `--include-dynamic` | Include `Dynamic`-receiver sites under `--with-tests`. |
| `--limit=N` / `--seed=N` | Sample `N` mutations per file deterministically (`--seed` default `1`). |
| `--workers=N` | Parallelize `--protection` / `--mutation` (ignored under `--with-tests`). |
| `--no-cache` | Ignore the per-file mutation measurement cache. |

Exit `0` if within `--threshold` (or unset), `1` on threshold failure,
clean-suite failure under `--with-tests` or an unsupported `target_ruby`, `64` on
usage error.

## `rigor mcp`

Run the pure-Ruby JSON-RPC 2.0 MCP server over stdio, exposing
`rigor_check`, `rigor_type_of`, `rigor_triage`, `rigor_lens`,
`rigor_definition`, `rigor_references`, `rigor_symbols`, `rigor_annotate`,
`rigor_sig_gen`, `rigor_explain`, and `rigor_coverage`.
See [MCP server](10-mcp-server.md).

```sh
rigor mcp [--transport=stdio] [--config=PATH] [--no-skills]
```

## `rigor lsp` vs `rigor mcp`

`lsp` speaks LSP to editors; `mcp` speaks MCP to AI assistants. Both
run over stdio and wrap the same engine.

## `rigor plugins`

Report activation status and resolved load paths of configured
plugins. See [Plugins](07-plugins.md).

```sh
rigor plugins [--format=text|json] [--strict] [--capabilities] [--config=PATH]
```

`--strict` exits `1` if any plugin failed to load (otherwise `0`).
`--capabilities` outputs the extension-protocol map (`node_rule`,
`dynamic_return`, `narrowing_facts`, `produces`/`consumes`,
`per_invocation_classes`, `per_invocation_non_action_macros`).

## `rigor plugin`

Browse bundled plugin and example sources shipped in the gem.

```sh
rigor plugin [<name>] [--path <name>] [--list] [--root]
```

Default / `--list` prints the table; `<name>` inlines the plugin's
main source; `--path <name>` prints its directory; `--root` prints the
gem root. (Legacy verbs `list`, `path`, `print`, `root` were removed
in v0.5.0.)

## `rigor playground`

Start a local browser playground (requires the `rigor-playground` gem).

```sh
rigor playground [--port=PORT] [--no-open]
```

Default port `9393`. Exit `0` on clean shutdown, `1` on server bind
failure, `64` if `rigor-playground` is missing or on usage error.

## `rigor skill`

List or print bundled Agent Skills shipped in the `rigortype` gem. See
[Skills](08-skills.md).

```sh
rigor skill [<name>] [--full <name>] [--path <name>] [--list] [--describe]
rigor skill describe [--deep]
```

- `(none)` / `--list`: Table of bundled skills.
- `<name>` / `--full <name>` / `--path <name>`: Print `SKILL.md` (with
  `references/*.md` inlined for `--full`), or its path.
- `--describe` / `describe`: Presence-only project probe recommending
  the next skill (also [`rigor describe`](#rigor-describe)).
- `describe --deep`: Runs `rigor check` first and routes to
  `rigor-doctor` (broken RBS / config error), `rigor-monkeypatch-resolve`
  (≥ 1/3 project-definition errors), or `rigor-baseline-reduce`
  (remaining errors).

## `rigor describe`

Top-level alias for [`rigor skill describe`](#rigor-skill).

```sh
rigor describe [--deep]
```

Default is read-only and presence-only; `--deep` runs `rigor check`
first to route on analysis health. Exit `0` on completion, `64` on
invalid options.

## `rigor docs`

Print documentation bundled inside the `rigortype` gem offline.

```sh
rigor docs [<name>] [--path <name>] [--list [<category>]]
```

No argument prints `llms.txt`; `<name>` prints a page (e.g.
`02-cli-reference`, `handbook/03-narrowing`, `install`, `upgrade`);
`--path` prints its path; `--list [manual|handbook]` lists bundled
pages.

## `rigor show-bleedingedge`

Print queued next-major features (and any graduated features) and show
which ones `.rigor.yml`'s `bleeding_edge:` adopts.

```sh
rigor show-bleedingedge [--config PATH] [--format text|json]
```

Queued features: `reject-unparseable-signatures`, `use-of-void-value`,
`plugin-api-surface`, `discovery-seeded-mutation-sites`,
`dependent-closure-kill-oracle`. Graduated: `effects-on-by-default`
(v0.5.0). See [`docs/compatibility.md`](../compatibility.md).

## `rigor doctor`

Audit project setup and classify problems vs a clean run with routed
next actions.

```sh
rigor doctor [--config PATH] [--format text|json]
```

Checks:
- **Configuration audit** — unresolved `signature_paths:`, unknown
  `libraries:`, inert `disable:` / `severity_overrides:` tokens.
- **RBS environment health** — ensures the RBS class universe built
  (non-zero classes) and warns on quarantined signatures or dropped
  inline-RBS sources.
- **Plugin load errors** & **Plugin installation skew** — checks that
  configured plugins loaded from the same `rigortype` installation as
  the engine (skew is a warning).
- **Baseline drift** — compares current diagnostics against the saved
  baseline.
- **Plugin gap** — compares `Gemfile.lock` `DEPENDENCIES` against
  `plugins:` (warning per missing bundled plugin; failure if none of
  the gem-modelling plugins are listed; skipped without `.rigor.yml` /
  `.rigor.dist.yml`).
- **Gemfile install** — warns/fails if `rigortype` is resolved from a
  `GEM` remote in `Gemfile.lock` (`PATH` / `GIT` allowed).
- **Bundle layout** — warns if a `Gemfile.lock` bundle cannot be
  located via `bundler.bundle_path:`, `.bundle/config`,
  `vendor/bundle`, or global Bundler config.
- **Surface writes** — informational `[PASS]` lines for unbounded
  dynamic `define_method` / `include` / `class_eval` sites
  (`unbounded_surface_write`, plus `unbounded_surface_write_in_tests`
  summary for `test_paths:`).

Text output prints `[PASS]`, `[FAIL]`, or `[WARN]` with hints; JSON
emits `{ "status": ..., "checks": [{ "id", "status", "message", "hint" }] }`.
Exits `1` when any check fails, `0` when all pass.

## `rigor upgrade`

Placeholder migration command for future major-version breaking
changes. Prints the current version and exits `0`.

## `rigor help`

```sh
rigor help                  # command list
rigor help <command>        # same as `rigor <command> --help`
rigor help --format=json    # machine-readable CLI surface (`schema_version: 1`)
```

Includes every command above plus `help` and `version`. Unknown
commands or extra words exit `64`.

## Environment variables

| Variable | Effect |
| --- | --- |
| `NO_COLOR` | Disable coloured output (`rigor annotate`). |
| `RIGOR_CI_DETECT=0` | Disable CI auto-detection (same as `--no-ci-detect`). |
| `RIGOR_RACTOR_WORKERS=N` | Worker count (`--workers=N` > `RIGOR_RACTOR_WORKERS` > `parallel.workers:` > `0`). |
| `RIGOR_POOL_BACKEND=ractor` | Opt into the Ractor pool instead of fork (only applies under `effects: false` and non-`--incremental`). |
| `RIGOR_LSP_POOL_MIN_BATCH=N` | Minimum `rigor lsp` batch size before dispatching to workers (default `16`). |
| `RIGOR_PLUGIN_ISOLATION=none\|process\|ruby_box` | Override `plugins_isolation:` (`RIGOR_BOX` is a legacy alias for `ruby_box`). |
| `RIGOR_STRICT_VALIDATION=1` | Force `cache.validation: digest` for one run. |
| `RIGOR_DISABLE_YJIT=1` | Disable deferred YJIT enablement. |
| `RIGOR_YJIT_DEADLINE=<seconds>` | Threshold before deferred YJIT enables (default `5.0`). |
| `RIGOR_YJIT_MEM_SIZE=<MiB>` | YJIT's memory limit when Rigor enables it, from `1` to `2048`; any other value is ignored. Unset: `512` for `rigor lsp` and `rigor mcp`, Ruby's default for other commands. No effect when YJIT is already on (`--yjit`, `--yjit-mem-size`, `RUBY_YJIT_ENABLE=1`). |

Developer-facing diagnostic variables (`RIGOR_BUDGET_TRACE`,
`RIGOR_HEAP_PROFILE`, `RIGOR_HEAP_TRACE`) are documented in
[Troubleshooting](13-troubleshooting.md#advanced-diagnostics).

## Exit codes

| Code | Meaning |
| --- | --- |
| `0` | Success (no diagnostic at or above `--fail-on`, or advisory command completed). |
| `1` | Diagnostics at/above threshold, or command failure (parse error, missing file, an unsupported `target_ruby`, `diff` regression, `effects check` drift, `doctor` failure). |
| `64` | Usage error (unknown command, bad flag, invalid `.rigor.yml`, unwritable output path). |
| `70` | Internal fatal error (`SystemStackError` or `NoMemoryError`). |
