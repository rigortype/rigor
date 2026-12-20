# CLI command reference

Every Rigor command is a subcommand of the single `rigor`
executable:

```sh
rigor <command> [options] [arguments]
```

`rigor help` prints the command list; `rigor version` prints
the installed version. An unknown command, or a malformed
option, exits `64` — the conventional "usage error" code.
See [`rigor help`](#rigor-help) for a single command's help and
the machine-readable list of commands and flags.

Every command that loads your project configuration also
accepts `--config=PATH` to point at a specific config file
instead of auto-discovery (it is called out below only where it
has an additional effect).

## `rigor check`

Analyse Ruby source for type errors and report diagnostics.
This is the command you run day to day and in CI.

```sh
rigor check [paths...]
```

`paths` are files or directories; when omitted, Rigor checks
the `paths:` list from the configuration file.

Only the files you name are reported on, but Rigor reads the
declarations in the configured `paths:` too, so a file resolves a
class or constant that another file declares. A file outside
`paths:` also reads the files it loads with a literal
`require_relative "..."`, and the files those load in turn. Their
classes, modules and constants resolve and their methods count as
defined, but Rigor does not infer what those methods return or
check their arity, since another file may redefine them.

| Option | Effect |
| --- | --- |
| `--config=PATH` | Use a specific config file instead of auto-discovery. A path that does not exist is an error (exit 64), not a run with the defaults. |
| `--format=FORMAT` | Output format. Default `text`. Also `json` (structured stream), plus the CI-native renderings `sarif`, `github`, `gitlab`, `checkstyle`, `junit`, and `teamcity` — see [Running Rigor in CI](11-ci.md). |
| `--no-ci-detect` | Disable CI auto-detection — by default `text` output also emits the running CI's native annotations / hint (`RIGOR_CI_DETECT=0` does the same). See [Running Rigor in CI § auto-detection](11-ci.md). |
| `--explain` | Surface fail-soft fallback events as `info` diagnostics. |
| `--no-cache` | Skip the persistent cache for this run. With `--incremental` it is a cold full analysis: the incremental snapshot and the run-result cache are neither read nor written, so the next plain `--incremental` run still uses the snapshot it had before. |
| `--incremental` | Re-analyse only the files changed since the last run plus the files that depend on them, serving the rest from a cross-process disk snapshot (ADR-46). Diagnostics are identical to a full run; a config / gem / version change (or a file added or removed) transparently forces a full re-analysis. A run with nothing changed is answered from the cache without starting the analyzer. See [Caching](12-caching.md). |
| `--verify-incremental` | Acceptance gate: run the incremental analyzer against a full `--no-cache` run and assert the diagnostics agree as a set and in the same order, then exit (0 on match, 1 on mismatch: the differing diagnostics for a set mismatch, or the first index where the order diverges for a same-set, different-order mismatch). It re-analyses half of an unchanged tree and serves the other half from cache, so it checks the cache-merge path but not that an edit re-checks every file it affects; `--verify-incremental-edits` adds that. |
| `--verify-incremental-edits=N` | With `--verify-incremental` (and implying it): after the check above, replay edits on each of `N` files spread over the analysed list, through an editor buffer, never on disk: the file emptied; the file reduced to its `class` / `module` declarations with every body dropped (skipped when that is the file itself, or holds no declaration); and up to two copies of the file each missing one statement of a `class` / `module` body, with everything else kept, so a finer dependency edge is the only thing that re-checks a reader (visibility calls such as `private` and `module_function` are dropped first, then other statements spread over the file). After each edit, the warm recheck of the baseline must equal a full analysis of the edited tree, or the run fails naming the edit and the file. Each replay costs a recheck and a full analysis. A replay the recheck declines (it would have been a full analysis) is counted in the OK line, and the run fails if every replay declined. Only removals are replayed, never an addition. Default 0. |
| `--clear-cache` | Delete the cache directory before running. |
| `--cache-stats` | Print the on-disk cache inventory when finished — on stdout under `--format text`, on stderr under every other format, so machine-readable output stays a parseable document. `--clear-cache`'s and `--verify-incremental`'s notes follow the same rule. |
| `--[no-]stats` | Print a run summary (files, classes, memory, wall time) to stderr. Default on. |
| `--coverage` | Add a type-precision coverage block to the output (`coverage` object under `--format json`; a one-line summary in text mode). Off by default — it is a second precision pass over the analyzed files, the same scan [`rigor coverage`](#rigor-coverage) runs, so it is opt-in. |
| `--workers=N` | Dispatch analysis across `N` parallel worker processes (fork-based pool today; ADR-15). Default `0` (sequential). Applies to `--incremental` re-checks as well as full runs. |
| `--baseline=PATH` | Load a baseline file, overriding config. |
| `--no-baseline` | Ignore any configured baseline. |
| `--baseline-strict` | Fail the run on any baseline drift — a CI gate. |
| `--fail-on=SEVERITY` | Exit non-zero when a diagnostic at or above `SEVERITY` (`error`, the default; `warning`; or `info`) survives baseline filtering — raises the exit-status bar above the default `:error`-only reading for CI gates that want it, without changing `--format json`'s `success` / `error_count` fields. |
| `--treat-all-as-inline-rbs` | Override any explicit `plugins:` setting for `rigor-rbs-inline` (`require_magic_comment: true` or `enabled: false`) so files with `# @rbs` / `#:` annotations are read without `# rbs_inline: enabled` (ADR-32). Since v0.5.0, `rigor-rbs-inline` is already auto-wired with `require_magic_comment: false` by default when an inline reader is available. |
| `--bleeding-edge[=ids]` | Adopt the bleeding-edge overlay for this run, overriding the configured [`bleeding_edge:`](03-configuration.md) selection (ADR-50 § WD2). Bare adopts every queued feature; `--bleeding-edge=a,b` adopts only the named feature ids. Inspect it with [`rigor show-bleedingedge`](#rigor-show-bleedingedge). |
| `--no-bleeding-edge` | Ignore any configured `bleeding_edge:` selection for this run (adopt none). |
| `--no-tolerated-effects` | Check effect envelopes as if [`effects.tolerated:`](03-configuration.md) were empty — the audit switch for your discharge policy (ADR-103). Judgment only: the run, what it collects and its cache entry are identical either way, so this never costs a re-analysis. |
| `--tmp-file=PATH --instead-of=PATH` | Editor mode: analyse `PATH` using the buffer in `--tmp-file`. Both required together, once per run (a repeat is a usage error). Alone, only the buffer's own file produces diagnostics; add `--incremental` for whole-project scope (see below). |

Exit `0` when no error-severity diagnostics remain, `1` when
any are reported, `64` on a usage error. `--fail-on` raises that
bar to `warning` or `info` for callers (CI gates, `make check`)
that want the stricter reading.

### Editor mode scope

`--tmp-file` / `--instead-of` on their own analyse **only** the
buffer's file. The `--instead-of` logical path is analysed even when it
lies outside `paths:`, as it always has been. It still reads the rest of the
project's declarations (the classes and methods other files define), as `rigor check FILE`
does, but it reports nothing about what the unsaved edit does to the
rest of the project.

Adding `--incremental` analyses the **whole project with the buffer
substituted** — the edited file and the files that depend on it are
re-analysed, everything else is served from the incremental snapshot.
A buffer for a claimed template is analysed as its template unit, once.
An unsaved change to a method's return type therefore surfaces in its
callers, not just in the file being edited.

Two things to know:

- It needs a snapshot to reuse. Run `rigor check --incremental` once
  (it is also what a normal terminal check should use) and every later
  editor invocation gets whole-project scope. Without one, Rigor says
  so on stderr and analyses the buffer alone.
- An editor-mode run never writes the snapshot — the buffer's bytes
  exist only in your editor, and recording them would make the next
  ordinary run believe it had already analysed a file in a state it
  was never in.
- The buffer's file need not exist on disk yet: a new file is analysed
  as an added file, with or without path arguments.
- Editor mode binds one buffer per run. Repeating `--tmp-file` or
  `--instead-of` is a usage error (exit `64`), not a silent replacement
  of the earlier pair.

`--verify-incremental` refuses a buffer: it compares against a full
analysis of the files on disk, which a buffer contradicts by
construction.

## `rigor init`

Write a starter configuration file.

```sh
rigor init [--path=PATH] [--force] [--no-plugins]
```

Writes `.rigor.dist.yml` by default. `--path` chooses a
different target; `--force` overwrites an existing file.
Exit `1` if the file exists and `--force` was not given. A `--path` whose
directory does not exist, or that cannot be written, is a usage error: one
`rigor init: cannot write PATH: REASON` line on stderr and exit `64`. The
directory is not created.

When the project has a `Gemfile.lock` in the working directory,
`rigor init` suggests the bundled plugins whose gems the lockfile
declares (the same read as [`rigor doctor`](#rigor-doctor)'s
plugin-gap check). The suggestions are commented out under
`plugins: []`, so nothing loads until you enable one: delete the
`[]` on the `plugins:` line, uncomment the entries you want, then
run `rigor plugins --strict`. A Rails project's `rails` also brings
in the Rails family, so the list can be long. Without a lockfile,
or when no locked gem has a bundled plugin, the template has no
suggestions.

Suggesting rather than enabling follows ADR-96 Criterion 2: a
lockfile's presence does not by itself opt a project into a
plugin's code.

In a Rails application (a `config/application.rb` in the working
directory), `rigor init` also suggests the source directories that
exist, `app` and `lib`. The active `paths:` stays `lib`; the
suggestion is a commented `paths:` line under it, which names what
was detected. A bare `rigor check` analyses only `lib` until you
delete the `paths:` list above and uncomment the line below. Other
layouts get no directory suggestion.

`--no-plugins` writes the template with no plugin suggestions, even
when a lockfile is present.

## `rigor annotate`

Reprint a source file with every line tagged by the inferred type of the expression it evaluates to, as a trailing `#=>` comment (following the xmpfilter / seeing_is_believing convention). See [Inspecting inferred types](05-inspecting-types.md).

```sh
rigor annotate [options] FILE
```

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Path to `.rigor.yml`. Overrides auto-discovery. |
| `--format=FORMAT` | Output format (`text` or `json`). Default: `text`. |
| `--[no-]color` | Force or disable ANSI color (default: auto-detected for a tty; honors `NO_COLOR`). |
| `--[no-]bat` | Force or disable syntax highlighting through [`bat`](https://github.com/sharkdp/bat) (default: enabled when color is on and `bat` is found on `PATH`). |

The positional `FILE` argument is required. For each line, the command locates the last expression evaluated on that line (e.g. the last statement in `1; 2; 3` reports `3`, and a conditional header `if nil` reports its condition) and annotates it with `#=> <type>`. On method definition headers (`def`), the line is annotated with the method's inferred return type rather than the header expression.

Annotations are idempotent: re-running `rigor annotate` matches existing `#=>` comments (as well as legacy `#=> dump_type:` comments) and replaces them in-place instead of stacking comments.

When color is enabled and `bat` is installed, output is syntax-highlighted via `bat --language=ruby --style=plain --paging=never`. Passing `--no-bat` disables `bat` integration in favor of Rigor's built-in Prism colorizer. `--bat` warns on stderr and falls back to the built-in colorizer if `bat` is not found on `PATH`.

In `--format=json`, the command emits a JSON object mapping line numbers to type strings conforming to schema version 1:

```json
{
  "schema_version": 1,
  "annotations": {
    "1": "Integer",
    "2": "String | nil"
  }
}
```

Exit `0` on success, `1` if the file does not exist or contains a Prism syntax error, and `64` on usage errors (such as a missing `FILE` argument).

## JSON documents

Every `--format=json` document Rigor defines whose top level is an object, except the three named below, starts with an integer `schema_version` (currently `1`). Where a flag selects which document is printed, `mode` follows it: `rigor coverage` prints `precision`, `protection`, `mutation` or `protection-fused`, and `rigor plugins` prints `status` or `capabilities`. The key set is contract from v1.0.0: a minor release may add a key, and removing or renaming one needs a major.

`rigor lens` (its own `schema` / `revision`), `rigor baseline dump` (`version`) and `rigor check`'s CI formats (`sarif`, `gitlab`, ...) keep their own markers. `rigor type-of`, `rigor explain` and `rigor trace` are the exceptions and still print their current top-level shape (an array; for `type-of` a flat object or `{ results }`; for `explain <skip-reason>` a flat object); the next minor release switches them to `{ "schema_version": 1, "results" | "rules" | "skip_reasons" | "events": [...] }`. Until then each prints a note on stderr, and the matching MCP tools append the same note as an extra text block.

## `rigor type-of`

Print inferred types at one or more source positions.

```sh
rigor type-of [options] FILE:LINE[:COL] [FILE:LINE[:COL] ...]
rigor type-of [options] FILE LINE COL
```

The colon form is repeatable and keeps argument order while
parsing and scope-indexing each file once. Omit `COL` to print a
table of up to 40 expressions that start on that line, outermost
first at each 1-based column; the table marks when further
expressions were omitted. The legacy three-argument form accepts
one exact position.

`--format=json` keeps one result as the original flat object and
wraps several results in a `results` array. Line queries add a
`line_enumerations` array whose `shown` and `total` counts make
truncation explicit. `--trace` records fail-soft fallbacks,
after the rows of a line table in text output. The editor-mode
`--tmp-file` / `--instead-of` pair is accepted as on `check`, and a repeated flag is a usage error
(exit `64`) there too.

A class or constant that another project file declares reads as
`rigor check` types it (`singleton(User)`) when a bare
`rigor check --incremental` has left a snapshot for the project:
`type-of` folds the cross-file declarations from that snapshot's
per-file bundles, re-reading any file whose bytes changed since,
and never writes it. With no reusable snapshot (none yet, or one a
change made unusable, for example a changed configuration, lockfile, `sig/`, `pre_eval:`
file or required feature, an engine upgrade, or a snapshot written
for other roots) the probe types the one file on its own, so such a name reads
`Dynamic[top]`, and it prints nothing about it. With
`parameter_inference: true`, the types `check` infers for an
unannotated parameter come from the same snapshot (its recorded
call-site table), so `@v = v` reads as `check` types it, but only
while no project file has changed since the snapshot (an editor
buffer whose bytes differ from the snapshot counts as a change); once any file differs, or with the setting off
or no snapshot, those types are not shared.

A template a plugin compiles into Ruby (an ERB view under
`rigor-actionpack`) is probed the way `rigor check` analyses
it: the compiled Ruby is typed under the view's declared
`self`, locals and instance variables, and `LINE:COL` are the
template's own. A column answers only when it lies in Ruby the
compiler copied verbatim — the `@user.name` in
`<%= @user.name %>` — and denotes exactly one compiled
expression. A column in HTML text, in code the plugin rewrote
(a layout's `<%= yield %>`), or in bytes copied to more than
one place prints `no expression found at …` with the reason
and exits `1`; the command never answers about a nearby
node instead. Two tags that name the same thing (`<%= v %>`
beside `<% if "a" <= v %>`, or `<%= v %> <%= v.to_s %>`)
decline for that reason as well; a name repeated inside ONE
tag still answers. A bare `FILE:LINE` lists only the expressions
that map back to a template column. `--trace` fallbacks are
reported at the template line, and a JSON fallback carries a
`column` only when its position maps back to one. A template
the plugin declined to compile prints
`plugin declined the template; probing its bytes as Ruby`
and is probed as plain Ruby, parse error included.

The four probe commands — `type-of`, `type-scan`, `trace` and
`annotate` — build their environment fresh on every invocation
and never read or write the persistent cache (apart from the
read-only snapshot lookup `type-of` makes for the project's
declarations, above). That is why none
of them takes `--no-cache`: the flag would have nothing to skip.
A probe therefore types against the environment `rigor check
--no-cache` analyses with. The environment a cached (default)
`rigor check` builds is meant to be identical, and Rigor gates
the two builds against each other — but if you are chasing a
disagreement between a probe and a `check` run, comparing
against `rigor check --no-cache` removes that variable.

## `rigor lens`

Map the declarations of one or more files with their types and type provenance (experimental). See [Inspecting inferred types](05-inspecting-types.md).

```sh
rigor lens [options] FILE...
```

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Path to `.rigor.yml`. Overrides auto-discovery. |
| `--format=FORMAT` | Output format (`text` or `json`). Default: `text`. |
| `--workers=N` | Worker process count for a cold run. |
| `--claims=REQUEST` | Check documentation type claims against authored contracts. Requires `--format=json`. |

`rigor lens` performs the same incremental analysis as `rigor check --incremental` and shares its cache (`.rigor/cache`). The first execution on a file costs a full check, while subsequent runs reuse the recorded cache.

`--claims=REQUEST` checks documentation type claims against authored contracts in the same run. It requires `--format=json` and a UTF-8 JSON request following the [claims contract](../internal-spec/lens-claims.md). The `claims` section reports each claim's verdict; a conflict does not change the exit status. An invalid or stale request exits `64` without a document. Claims do not alter analysis, diagnostics or cached types.

### Text representation

Text output lists each declaration preceded by an anchor identifier:

```text
lib/shop.rb  xxh3-64:845f7426b6acfe12  (2 omitted)
  4:7c90  class Shop
  8:e37e  Shop#label: (::Integer n) -> ::String  [contract inline]
  14:ce93  Shop#total: () -> Integer  [single_site inferred]
  16:182b  Shop#fetch  [contested; also lib/legacy_shop.rb:2]
  omitted constant Shop::LIMIT (line 5)
```

- **`LINE:HASH`**: Stable anchor hash identifying the declaration. It changes when the declaration signature or preceding type comments change, but remains unchanged across prose comment edits.
- **`provenance`**: The origin of the type in square brackets (e.g. `[contract sig]`, `[contract inline]`, `[single_site inferred]`, `[plugin <name>]`).
- **`contested`**: Denotes methods where multiple definitions exist in the project (e.g. reopened classes across files); Rigor prints no signature rather than guessing runtime dispatch.
- **`omitted`**: Constructs not yet modeled by the lens (constants, `alias`, `define_method`) are explicitly recorded as omitted rather than discarded.

In `--format=json`, the command outputs a `lens/v0` JSON document (specified in [the lens output contract](../internal-spec/lens.md)).

Exit `0` when at least one input file is successfully analysed (`status: "ok"`), `1` when no target achieves `status: "ok"` (the JSON document is still written to stdout), and `64` on usage errors (such as missing `FILE` arguments or an unreadable `--config` path). Diagnostics present in the analysed files do not affect the exit code.

## `rigor trace`

Replay how the engine typed a file step-by-step as an interactive terminal animation. It is a teaching and debugging probe operating over the inference engine. See [Inspecting inferred types](05-inspecting-types.md).

```sh
rigor trace [options] FILE
```

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Path to `.rigor.yml`. Overrides auto-discovery. |
| `--delay=SECONDS` | Autoplay frames with `SECONDS` delay between steps (default: step manually on key press). |
| `--line=N` | Replay only inference events whose source range starts on line `N`. |
| `--verbose` | Include every expression `enter` and `result` frame (default: only teachable inference milestones). |
| `--format=FORMAT` | Output format: `text` (interactive terminal animation) or `json` (raw event stream). Default: `text`. |

### Inference events

By default, the replay highlights the AST expression being evaluated alongside the current local variable environment, presenting three core inference event kinds:
- **`bind`**: A local variable binding enters the active scope.
- **`union`**: Types from distinct control-flow branches merge into a union type.
- **`dispatch`**: A method call resolves against its receiver or falls back to `Dynamic[top]`.

With `--verbose`, every AST node entry and evaluated type result is captured as a frame.

### Interactive navigation

On a terminal TTY, the animation advances one frame per key press. Press `q` to exit playback early. Specifying `--delay=SECONDS` enables hands-free autoplay.

In `--format=json`, the raw stream of event objects is emitted as a top-level JSON array for external tooling or courseware integration. Like `rigor explain`, it prints a deprecation notice on stderr noting the upcoming `schema_version: 1` envelope migration (see [JSON documents](#json-documents)).

Exit `0` on successful playback or stream emission, `1` if the file does not exist or contains syntax errors (Prism parse errors), and `64` on usage errors (such as missing `FILE`, passing multiple files, or invalid flags).

## `rigor type-scan`

Report `Scope#type_of` inference coverage across paths — an engine diagnostic measuring how much of the target source is directly typed without falling back to `Dynamic[top]`.

```sh
rigor type-scan [options] PATH...
```

| Flag | Purpose |
| --- | --- |
| `--config=PATH` | Path to `.rigor.yml`. Overrides auto-discovery. |
| `--format=FORMAT` | Output format (`text` or `json`). Default: `text`. |
| `--limit=N` | Maximum unrecognized example events to display in text mode. Default: `10`. |
| `--show-recognized` | Include AST node classes with 0 unrecognized visits in the summary table. |
| `--threshold=RATIO` | Exit non-zero (`1`) when the ratio of unrecognized nodes (`unrecognized / visits`) exceeds `RATIO` (float). |

At least one `PATH` argument is required. The command traverses every Prism node across the specified paths and queries `Scope#type_of` against a discovery-seeded project environment (matching `rigor coverage`).

### Output format

In text mode, `rigor type-scan` prints a summary block, class breakdown, and unrecognized examples:

```text
Type-of scan: 1 file
  - lib/user.rb

Summary:
  files processed:   1
  parse errors:      0
  AST nodes visited: 165
  unrecognized:      14 ( 8.5%)

Coverage by node class (unrecognized/visits):
  Prism::CallNode              12/120 ( 10.0%)
  Prism::ConstantReadNode       2/ 45 (  4.4%)

Unrecognized examples (showing 10 of 14):
  Prism::CallNode  @  lib/user.rb:14:5
```

Passing `--show-recognized` includes node classes with 0 unrecognized visits in the class breakdown. `--limit=N` caps the total number of examples shown in the unrecognized events section.

In `--format=json`, the command emits a JSON document conforming to schema version 1:

```json
{
  "schema_version": 1,
  "files": [ "lib/user.rb" ],
  "summary": {
    "files_processed": 1,
    "parse_errors": 0,
    "visited": 165,
    "unrecognized": 14,
    "unrecognized_ratio": 0.0848
  },
  "by_class": {
    "Prism::CallNode": { "visits": 120, "unrecognized": 12 }
  },
  "events": [
    { "file": "lib/user.rb", "node_class": "Prism::CallNode", "family": "call", "line": 14, "column": 5 }
  ],
  "parse_errors": []
}
```

Exit `0` if the unrecognized ratio is within `--threshold` (or when no threshold is set) and no parse errors occurred. Exit `1` if the ratio exceeds `--threshold` or if any scanned file contains parse errors. Exit `64` if no paths are provided, a specified path does not exist, or flags are invalid.

## `rigor effects`

Report what each method *does* — its effect labels — rather
than what it returns, and manage the committed **effect
snapshot** that gates drift. Opt-in and observational: nothing
here emits a diagnostic or changes `rigor check`'s output, and
only `rigor effects check` ever exits non-zero. The workflow
around these verbs — the label vocabulary, how to read the
report at scale, the review loop and the CI step — is
[Effect labels](19-effect-labels.md).

```sh
rigor effects [PATH...]                       # the report
rigor effects {update,check,diff,explain}     # the snapshot
```

With no paths the report analyses the configured `paths:`.
Collection is on by default since v0.5.0, and the report runs with
it on even when your `.rigor.yml` writes `effects: false`; such an
ad-hoc run shares no cache with `rigor check`, because a run served
from that cache would have collected nothing.

Passing paths filters which methods are printed, not which files are
analysed — `rigor effects` always analyses your configured `paths:` so
transitive labels stay complete (see the path-filter note below).

Each line is one method, sorted by key:

```
Tracer::Reporter#report: [io.output.stdout, nondeterministic.time]
Tracer::Gateway#fetch: [] …?
    dynamic-receiver (external_gem_without_rbs)
```

The labels are the **transitive** footprint — the method's own
plus every project method it reaches. A ` …?` suffix means the
list is not exhaustive: some call could not be resolved, so the
reading is "these effects, and possibly more". The indented
lines say why. A taint is never a finding.

A ` ≤ [...]` clause after the labels is the **declared** lane:
what a source Rigor trusts but did not verify *claims* the
method does. Two sources feed it — the plugins you activated,
which on a framework application contribute most of it
(`rails.session.write` and the rest of `rails.*` are Action
Pack's rows, not yours), and the `effects.attribution:` table
you wrote for gem methods nothing models. It is printed apart
from the proven labels and never folded in among them, because
the two answer different questions. It follows call edges exactly as
the proven labels do, so a controller two hops above an
attributed gem call carries the claim rather than only a
"possibly more"; a declared label the proven list already
covers is not printed twice.

```
Gateways::Client#fetch: [] ≤ [io.network.http] …?
    plugin-attribution (Acme::Http.get)
```

Two kinds of method are omitted: one that proves no label
and claims nothing — mutation of objects its own frame
allocated and never let out carries no label — and one with no label in either lane,
which exists only to record that something below it was
unresolved. `--full` lists both. `--pure` asks for the first
group by name, which is the set worth annotating `%a{pure}`.

`--label=LABEL` prints only the methods carrying `LABEL` or a
label under it, in either lane. `--limit=N` caps the rows.
`--why` expands each row's unresolved reasons and the plugin
row behind each declared label, which are collapsed to a count
by default. The report closes with a footer counting the two
lanes apart, because they have different powers: a proven label
can fail a build and a declared one cannot
([ADR-103](../adr/103-effect-labels.md) § WD17).

A `PATH` argument selects which methods are **printed**, never
which are analysed: Rigor analyses your configured `paths:`
either way, so a selected row carries exactly the labels the
whole-project run gives it, and a note on stderr says how many
of how many you are looking at. A path outside `paths:` is
analysed as well as them, so pointing the command at a tree
your configuration does not cover still works.

`--format=text|json` selects the output format; the JSON
payload additionally carries each method's *direct* summary
broken down per origin. `--config=PATH` picks a config file.
`--no-tolerated-effects` is accepted for symmetry with the
subcommands and does nothing here: the report is an
observation, and observations are undischarged.

What is collected and how it propagates is
[the effect-summaries internal spec](../internal-spec/effect-summaries.md).
`--list-labels` prints the vocabulary this project can name —
every shipped label with its root's meaning, plus whatever your
plugins and your `effects.labels:` opened — and exits without
analysing anything. The same table is in
[Effect labels § The label vocabulary](19-effect-labels.md), and
the grammar is specified normatively in the effect-labels
specification, which the gem does not ship:
<https://rigor.typedduck.fail/type-specification/effect-labels/>.

### The effect snapshot

Four subcommands manage a committed record of the effects
Rigor observed — `.rigor-effects.yml`, the effect equivalent
of `db/schema.rb`:

```sh
rigor effects update    # write the snapshot; commit it
rigor effects check     # 0 fresh, 1 drift — the CI gate
rigor effects diff      # the same comparison, never gating
rigor effects explain   # why an entry point reaches a label
```

Unlike the report, the subcommands take no paths: a snapshot
records the whole project, and one written over a subset would
read as a project where every other method vanished. They all
accept `--config=PATH`, `--format=text|json` and `--full`;
`check`, `diff` and `explain` additionally accept
`--baseline=PATH` (compare against a file other than the
configured one — `--baseline <(git show
origin/main:.rigor-effects.yml)` in a bot),
`--strict-tolerated` and `--no-tolerated-effects`.
`explain` additionally accepts `--symbol=KEY` to explain one
specific unit instead of the changed ones.

`update` writes `effects.snapshot.path:` (default
`.rigor-effects.yml`). A path whose directory does not exist, or
that cannot be written, is a usage error: one
`rigor effects: cannot write PATH: REASON` line on stderr and
exit `64`. The directory is not created.

The file records two tables. `methods:` holds each method's
**direct** summary — what its own body does, block literals
and catalogued callees included, but not what the project
methods it calls do. That is deliberate: an entry moves only
when its own lines changed, so the diff stays attributable to
the pull request that caused it. `reach:` holds the
**transitive** footprint at the entry points
`effects.snapshot.reach:` names, where a leaf change is
supposed to fan out — the fan-out is the blast radius.

```yaml
# .rigor-effects.yml — generated by `rigor effects update`. Commit it; review its diff.
schema: 2
rigor: "0.3.5"
vocabulary: 2
config_digest: "9ec82bfc…"
methods:
  "PaymentGateway#charge":
    effects: ["io.network.http", "telemetry"]
  "Reports::Nightly#perform":
    effects: ["io.db.read"]
    exhaustive: false
    unresolved: 1
reach:
  "OrdersController#create":
    effects: ["io.db.read", "io.network.http", "job.enqueue"]
```

A method is left out when it is exhaustive and proves no
label, when its summary is a synthesised
accessor's, and when it carries no label in either lane — a
row that would say only "not exhaustive, and here is why" is
something `rigor effects` and `rigor effects explain` answer
better than a committed record. `--full` records everything.
The header carries
the Rigor and vocabulary versions and a digest of your
`effects:` block, so an upgrade or a policy edit shows up as a
*regeneration event* rather than as silent reinterpretation.

Under `methods:` the declared lane is what that method's own
body claims; under `reach:` it is the transitive claim, like
the proven labels beside it.

`check` prints one line per difference: `+ label` / `- label`
for the proven lane, `≤+` / `≤-` for the declared one,
`materialised` when a declared label became proven,
`exhaustive → not` when someone introduced a call Rigor cannot
follow, and `+symbol` / `-symbol` for methods that appeared or
vanished (a rename is one of each, counted in the footer). A
removal read off a summary that is no longer exhaustive is
printed hedged — "possibly more" cannot prove an absence.

`effects.snapshot.gate:` decides what fails. `symmetric` (the
default) fails on any drift: a job that stopped enqueueing is
news too. `additions` is the ratchet — only growth fails.
`effects.tolerated:` is applied at judgment time, never while
writing: a difference confined to tolerated labels is printed
under a `tolerated:` heading and does not fail the gate unless
you pass `--strict-tolerated`. `--no-tolerated-effects` judges
as if the list were empty; on `update` it changes nothing,
because the record itself is undischarged.

Discharge works **per origin**, not per label. `Logger#info`
carries `io` and `telemetry` together, so `tolerated:
[telemetry]` frees the `io` that came with the logging — and
leaves an `io.files.read` from a `File.read` two lines down
exactly where it was. An added label is discharged only when
every origin that introduces it is discharged.

### Reviewing effect drift

Day one, run `rigor effects update` and commit the result. The
diff you are committing is the team's first map: which
controllers reach the network, which jobs write, which
presenters query.

Add `rigor effects check` to CI. From then on a pull request
that changes what the code *does* fails it with the reason
spelled out:

```
Effect drift against .rigor-effects.yml:

methods:
  PaymentGateway#charge  + io.network.http  (app/services/payment_gateway.rb:18)

reach:
  OrdersController#create  + io.network.http  (app/controllers/orders_controller.rb:7)

Run `rigor effects explain` to see what caused this, and `rigor effects update` to accept it.
```

Each row names where the method is defined, so the reviewer reads the report
rather than searching for the method.

The author runs `rigor effects explain` to see the route —

```
reach:
  OrdersController#create → OrderService#place → PaymentGateway#charge → Net::HTTP.get [io.network.http]
```

— then runs `rigor effects update` and commits the regenerated
file. **Intent is expressed by committing the regenerated
snapshot**, not by annotating the code; the reviewer reads the
two-line diff alongside the code change and either nods or
pushes back. A bundle update that moves effects with no code
diff of its own works the same way, and is exactly the case
worth seeing.

None of this is a diagnostic. `rigor check`'s output and exit
code are identical whether or not you use the snapshot, and
drift is never a finding: whether it *matters* is the
reviewer's judgment, which is what makes it a review artefact.

## `rigor explain`

Print the catalogue entry for a diagnostic rule, or list every rule when called with no argument.

```sh
rigor explain [options] [<rule>]
```

| Flag | Purpose |
| --- | --- |
| `--format=FORMAT` | Output format (`text` or `json`). Default: `text`. |

### Invocation modes

| Form | Purpose |
| --- | --- |
| (none) | Print the complete rule catalogue index (rule ID and one-line summary) followed by every `rigor sig-gen` skip reason. |
| `<rule>` | Print the full catalogue entry for a canonical rule ID (e.g. `call.undefined-method`) or a legacy alias (e.g. `undefined-method`). |
| `<family>` | Family wildcard (`call`, `flow`, `def`, `assert`, `dump`, `global`, `suppression`, `static`, `effect`). Prints every rule under that prefix. |
| `<skip-reason>` | Print the explanation and recommended next action for an exact `rigor sig-gen` skip reason token (e.g. `sig.skipped.untyped-return`). Does not accept wildcards. |

A rule entry includes its summary, legacy aliases, authored severity, severity mapped across configuration profiles (`lenient`, `balanced`, `strict`), evidence tier, `Fires when:` conditions, `Does not fire when:` exceptions, inline suppression syntax (`# rigor:disable <rule>`), documentation link, and the Rigor release where the rule was introduced.

A `<skip-reason>` token explains why `rigor sig-gen` declined to write a signature (such as dynamic returns or unbounded blocks) and suggests what to address instead. Because skip reasons report signatures that were not written rather than code findings, they carry no severity and nothing to suppress.

In `--format=json`, diagnostic rules (whether requested by a single rule ID, legacy alias, family wildcard, or with no arguments) always emit a JSON array of catalogue entry objects. In contrast, querying an individual `<skip-reason>` emits a single JSON object. In the index mode with no arguments, `--format=json` outputs only the diagnostic rule array; individual skip reasons must be queried by token. Top-level JSON shapes currently print a stderr deprecation notice regarding the future envelope migration (see [JSON documents](#json-documents)).

Exit `0` on success, `64` on an unknown rule name or invalid options.

## `rigor diff`

Compare current diagnostics against a saved `rigor check --format=json` result and report the delta.

```sh
rigor diff [options] <rigor-check.json> [paths...]
```

| Flag | Purpose |
| --- | --- |
| `--current=PATH` | Compare against a saved diagnostics JSON file instead of executing a fresh `rigor check` run. |
| `--config=PATH` | Custom `.rigor.yml` configuration forwarded to the implicit `rigor check` run. Ignored when `--current` is supplied. |
| `--format=FORMAT` | Output format (`text` or `json`). Default: `text`. |

The positional `<rigor-check.json>` file is required. Per ADR-126 § WD1, this file is a saved `rigor check --format=json` result or JSON snapshot, distinct from the rule-bucket `.rigor-baseline.yml` managed by `rigor baseline`.

When `[paths...]` are given, only those source paths are evaluated by the implicit check. Note that if `<rigor-check.json>` covers the entire repository, restricting the implicit check to a subset of paths causes all diagnostics in omitted files to be reported as `- FIXED`. When `--current=PATH` is provided, `[paths...]` are ignored.

### Identity matching

Diagnostic identity is determined by the 6-element tuple:

```
(path, line, column, rule, source_family, message)
```

Diagnostics matching a saved tuple are considered pre-existing. Current diagnostics missing from the saved snapshot are classified as `+ NEW` (regressions). Saved diagnostics missing from the current run are classified as `- FIXED` (progress). Moving code to another line or changing a message produces one fixed and one new entry. Severity is not part of the identity tuple; changing a diagnostic's severity without moving its location does not register as a diff.

### Output format

Text output reports the diff header, line-by-line additions and removals, and summary counts:

```text
# diff against rigor-check.json (10 baseline / 9 current)
+ NEW   lib/user.rb:14:5 [call.undefined-method] Method `full_name` does not exist on `User`
- FIXED lib/auth.rb:22:9 [call.argument-type-mismatch] Expected `String`, got `Integer`

1 new, 1 fixed
```

With `--format=json`, the output conforms to schema version 1:

```json
{
  "schema_version": 1,
  "baseline": "rigor-check.json",
  "baseline_count": 10,
  "current_count": 9,
  "new": [ ... ],
  "fixed": [ ... ]
}
```

### CI integration

`rigor diff` enables regression gating in repositories adopting Rigor incrementally by catching newly introduced diagnostics without requiring all legacy diagnostics to be fixed first.

In standard CI workflows, commit a saved snapshot in-tree (e.g. `rigor-check.json`) generated by `rigor check --format=json > rigor-check.json`. In CI, run:

```sh
rigor diff rigor-check.json
```

When comparing against a dynamic base branch in a multi-step job (where `rigor check` on the base branch may exit non-zero due to pre-existing diagnostics), guard the exit code under `set -e`:

```sh
# On base branch (or via git show / artifact)
rigor check --format=json > /tmp/base-check.json || true

# On PR branch
rigor diff /tmp/base-check.json
```

Exit `0` when no new diagnostics appear (`new` is empty, even if `fixed` contains entries). Exit `1` when any new diagnostic of any severity (`error`, `warning`, or `info`) appears. Exit `64` if either JSON file is missing, contains invalid JSON, or command usage is incorrect.

## `rigor sig-gen`

Emit RBS signatures inferred from your Ruby source. See
[handbook chapter 11](../handbook/11-sig-gen.md) for the
classification model and the `--params` policy.

```sh
rigor sig-gen [paths]
```

| Option | Effect |
| --- | --- |
| `--print` | Write RBS to stdout. Default. |
| `--diff` | Write a unified diff against existing RBS. |
| `--write` | Write RBS to `sig/<path>.rbs` files. |
| `--check` | Write nothing; print what `--write` with the same options would change, and exit `1` if anything would. The CI freshness gate. |
| `--overwrite` | Allow tighter-return updates, and inline declarations that disagree with `sig/`, to replace user-authored RBS. |
| `--include-private` | Emit private and protected methods too. |
| `--params=untyped\|observed\|observed-strict` | Parameter-typing policy. Default `untyped`. |
| `--observe=PATH` | Scan `PATH` for call-site observations. Repeatable. Default: the configured `test_paths:` (unset: whichever of `spec/` and `test/` exist). |
| `--new-files` / `--new-methods` / `--tighter-returns` | Emit only that classification. |
| `--effect-envelopes` | Also emit `%a{rigor:v1:effect …}` for effectful methods. Needs an `effects:` block written in `.rigor.yml`. |
| `--no-cache` | Do not read or write the analysis cache. Only effect collection uses it. |
| `--format=text\|json` | Output format. |

A `paths` argument that does not exist, or is neither a directory nor a `.rb` file, is reported the way
`rigor check` reports it: on stderr as `path:1:1: error: …`, or under `diagnostics` in `--print` and `--diff`
JSON output. When no argument is readable this exits `1`, under every mode, `--write` and `--check` included.
The configured default `paths:` count too, so `paths: [lib]` with no `lib/` directory exits `1`. A `--config`
that names no file, is a directory, or is empty is a usage error and exits `64`.

`--print`, `--diff`, `--write` and `--check` are mutually exclusive.
`--check` fails exactly when `--write` would create, change or
refuse a file, so a tighter return `--write` declines without
`--overwrite` does not fail it; `--check --overwrite` counts one.
See [handbook chapter 11](../handbook/11-sig-gen.md#keeping-sig-current-in-ci).

`--write` also repairs a header in any file under the signature directory it writes to (the directory
under the project root named like the last path component of the first `signature_paths:` entry, `sig/` by
default, vendored or generated `.rbs` under it included) that opens a generic class such as
`class Array` or `class Hash` without its type parameters (an earlier release wrote them), reporting
`repaired N generic header(s)`, and `--check` fails until it is written. In `--format=json` the row of a file
no method of the run maps to has `"source": null`. A class is repaired in all of its bare headers or in none:
when the body of any of them names a type spelt like one of the parameters (`def old: () -> E`), which the
parameter would capture, or one of them is in another `signature_paths:` entry, which `--write` never
rewrites, none is repaired. A `generic header left bare` line (`left_bare` in `--format=json`) names the files
and the reason, and `--check` does not fail on it. Write the name as `::E`, or fix the other file, to let the
repair through.

`--write` names each proposal it skipped (a member `sig/` already declares, an `alias` included, or one that
routes to a signature path it does not write to, because it is declared there or its class lives there) on its own `skipped Class#method (reason)` line; the exit status is
unchanged. See [handbook chapter 11](../handbook/11-sig-gen.md#safety-what---write-will-and-will-not-do).

A `sig/` target `--write` cannot write — a permission denial, a directory sitting where the `.rbs`
belongs, or a parent path that is a regular file — is a usage error: one `rigor sig-gen: cannot
write PATH: REASON` line on stderr and exit `64`. A missing parent directory is created as before.
The run stops at the first failure; targets already written stay written.

A method declared inline with `# @rbs` / `#:` is written as that
declaration, not as what its body infers; a parameter-only
annotation keeps its parameters and takes the return from the body,
and `initialize` is always `-> void`. When `sig/` already declares
the method (a `def` or an `attr_*`) and the two disagree as types —
parameter names and union spelling do not count, overload order
does — sig-gen changes neither: the method is refused
(`sig.skipped.inline-differs`, listed under `refused` in `--format=json`),
and `--write` / `--check` exit `1` until you make them agree or pass
`--overwrite`, which replaces the whole `sig/` member with the inline
declaration. For a parameter-only annotation only the parameters are
compared; the return follows the ordinary proposal rules. A class
made generic inline is not written unless `sig/` declares it with the
same type parameters. A project whose Steep reads the same
annotations sets `sig_gen.inline_declared: skip` in `.rigor.yml` to
keep those methods out of `sig/`. See
[handbook chapter 11](../handbook/11-sig-gen.md#methods-declared-inline).

When `.rigor.yml` carries an `effects:` block, sig-gen also writes
`%a{pure}` above a method whose effect summary is **exhaustive**
(every call it reaches was resolved), **undischarged** (nothing in
its footprint is only invisible because `effects.tolerated:` says
so), **claimed** (every callee is described by a catalogue row, a
plugin, an envelope or a project definition), carries no authored
bound of its own, and is free of surviving labels in the `≤` lane. Nothing else is annotated, and
`--effect-envelopes` adds Rigor's own labelled spelling for methods
that do have a footprint. With no `effects:` block written the output
is byte-for-byte what it was before, although
[collection is on by default](03-configuration.md#effect-labels):
sig-gen annotates only when `.rigor.yml` writes the block itself. See
[handbook chapter 11](../handbook/11-sig-gen.md#emitting-effect-annotations).

Every signature is parsed before it is emitted. A method whose
generated RBS does not parse is **skipped** (`sig.skipped.unrenderable-rbs`)
and reported on stderr rather than written — an unparseable
`.rbs` is quarantined *whole* by `rigor check`, so one bad line
would take every other type in the file down with it. Under
`--write`, a file whose assembled content does not parse is
**refused** (the existing file is left untouched) and the command
exits `1`: you asked for a write and did not get one. Such a skip
is a bug in Rigor's RBS rendering, not in your code — please
report it. An existing target that does not parse as RBS in the
first place, and that sig-gen would write into, is refused the same
way, named on stdout as `REFUSED` with the parse location (the JSON
action is `skipped_unparseable`); `--check` fails on it too, so such a
target is never reported as up to date. An unparseable `sig/` file that
no emittable candidate maps to is not refused and still passes
`--check`. Fix its syntax error and re-run.

A method the generator declined for any other reason (a body
that proves only `untyped`, a user-authored declaration it will
not overwrite) is never a silent absence: under `--format=json`
it is a `skipped` row of the `candidates` array with its
`sig.skipped.*` identifier in `skip_reason`, and in text mode a
one-line stderr summary counts the skipped methods per reason.
`rigor explain sig.skipped.untyped-return` (or any of the other skip
identifiers) explains what the reason means and what to do about it.

## `rigor lsp`

Run the Language Server over stdio. See
[Editor integration](09-editor-integration.md).

```sh
rigor lsp [--transport=stdio] [--log=PATH] [--config=PATH]
```

`stdio` is the only transport in v1. `--log=PATH` appends the LSP
wire log to PATH: each JSON-RPC message the client sends (`<-`) and
each one the server writes (`->`), one line per message with a
timestamp, plus the server's debug output from the start of the
server loop to its end. The file is opened for appending before the
server starts, so an unwritable PATH exits with a usage error. An
exception that escapes the loop is written to the file with its
backtrace. Output written before the loop starts (configuration
loading and server setup) and any crash outside the loop still go to
stderr, as does the server's output when the file becomes unwritable
mid-session. A message the JSON encoder rejects (raw invalid UTF-8) is
logged in a scrubbed form. Without `--log`, no wire log is written and
the server's debug output goes to stderr; stdout carries only the
protocol.

## `rigor baseline`

Manage diagnostic baselines. See [Baselines](06-baseline.md)
for the file format and workflow.

```sh
rigor baseline <generate|regenerate|dump|drift|prune> [options]
```

| Subcommand | Purpose |
| --- | --- |
| `generate` | Write a fresh baseline from the current diagnostics. Refuses to overwrite without `--force`. |
| `regenerate` | Rewrite the baseline unconditionally — use after a quality pass. |
| `dump` | Print the baseline contents, filterable by `--rule` and `--file`. |
| `drift` | Audit how each bucket has drifted; filter with `--only=within\|over\|cleared\|reducible`. |
| `prune` | Drop buckets that no longer match any diagnostic. `--dry-run` previews. |

`generate` and `regenerate` accept `--output=PATH` and
`--match-mode=rule|message`; `dump`, `drift`, and `prune` accept
`--baseline=PATH` to read a non-default baseline file. `dump`
also accepts `--format=text|json` for machine-readable output.

A write target — `generate` and `regenerate`'s `--output`, or the
`--baseline` file `prune` rewrites — whose directory does not exist,
or that cannot be written, is a usage error: one
`rigor baseline: cannot write PATH: REASON` line on stderr and exit
`64`. The directory is not created.

No subcommand takes a positional path: `generate` and `regenerate`
analyse the configured `paths:`, `drift` and `prune` audit them, and
`dump` reads the baseline file and filters with `--rule`/`--file`. A path argument is a usage error
(exit `64`). Narrow the scope with `paths:` in the configuration, not on
the command line.

## `rigor triage`

Summarise a diagnostic stream — rule distribution, **class/method
selectors**, per-file hotspots, and heuristic "why" hints — instead
of dumping the raw list. See [Baselines](06-baseline.md).

```sh
rigor triage [paths]
```

`--top=N` sets the hotspot count (default 10); `--hints-only`,
`--selectors-only`, and `--no-hints` select which sections print.
`triage` is advisory and exits `0` once it runs — it never gates a build; a usage error exits `64`.

By default the distribution, selectors, and hotspots sections count
only the **actionable** diagnostics (`error` + `warning`). `info`
diagnostics are excluded from these volume views — on a Rails project
they are dominated by plugin *recognition trace* (`Account.find
resolves to Account`, `users_path → GET /users`), positive "Rigor
resolved this" records that would otherwise bury the genuine signal
and skew the hotspot ranking toward the files with the most *working*
code. The summary line still reports the full `info` count, and
heuristic hints still see every diagnostic (so the `gem-without-rbs`
notice survives). Pass `--include-info` to route `info` into the
volume views as well.

The **`selectors`** section is the by-(class, method) axis: it
aggregates the structured `receiver_type` / `method_name` fields the
diagnostics carry into `{receiver, method, count, files, rules}`
rows, so you can ask "which method concentrates the diagnostics?"
without parsing message text. Under `--format json` the full list is
emitted, keyed on a normalised receiver class (literals fold to their
class), ready for a `jq` query:

```sh
# methods with diagnostics spread across ≥ 3 files (systemic clusters)
rigor triage --format json | jq '.selectors[] | select(.files >= 3)'
# everything Rigor flagged on String receivers, by method
rigor triage --format json | jq '[.selectors[] | select(.receiver == "String")]'
```

The same `receiver_type` / `method_name` fields ride on each
diagnostic of `rigor check --format json`, for per-site (rather than
aggregated) grouping.
## `rigor unused`

Report project constants that nothing reachable references — a
starting point for dead-code removal.

```sh
rigor unused [paths] --entry-point='lib/cli.rb'
```

**Read the output as a review queue, not a defect list.** On a
hand-adjudicated corpus target only **7% of the rows were genuinely
unused**; the rest were reachable by means static analysis cannot
see. That is why this is a separate command and never a `rigor check`
diagnostic — see
[ADR-102](../adr/102-unused-code-reachability-report.md).

`rigor unused` refuses `--incremental` and exits non-zero rather
than quietly running a full pass. Reachability is only sound over a
whole-project run: with files served from the incremental cache a
constant would be reported as unused merely because the file that
references it was not re-scanned. Re-run without the flag.

Reachability is computed from **roots**, not by counting references,
so a cluster of classes that only reference each other is still
reported. Roots are the declarations in files matching
`--entry-point=GLOB` (repeatable), anything referenced at file level
by non-test code, and anything the project's **plugins** contribute.

Plugin-supplied roots are where framework knowledge enters. A Rails
controller is reached by name at request time, so nothing in the
project references it and a reference index cannot tell a live
controller from a dead one. `rigor-rails-routes` closes that by
reading `config/routes.rb` statically and naming every controller it
dispatches to — no Rails boot, and a route written under a
conditional (`get "/beta", to: "beta#index" if ENV["BETA"]`) is
visible where a booted app's route table would not show it. On two
Rails corpus targets this removed 56 % and 84 % of the candidate list.

`rigor unused` loads the same `plugins:` your `rigor check` run uses,
and prints how many roots came from them:

```
  roots:                    404 (288 from plugins, 0 matched no declaration)
```

`matched no declaration` is the number a plugin claimed that this
project does not declare — normally framework classes such as
`Rails::HealthController`. A number climbing away from zero means a
root source has drifted out of step with the code, which matters
because an over-claiming root source silently *hides* dead code. A
framework Rigor has no plugin for supplies no roots, so its
controllers still read as candidates.

`rigor-pundit` supplies the second kind of root: a policy class is
reached as `PostPolicy` from `authorize @post`, a name that appears
nowhere in the source. It publishes the policies your authorization
calls actually name — not every class under `app/policies`, because a
file's location is not evidence that anything authorizes against it.

`rigor-sidekiq` shows how narrow a root source has to be to be worth
having. A worker named as `class: "NightlyReportWorker"` in a cron
schedule is enqueued from YAML, so its name appears nowhere in the
code and it reads as dead — that name becomes a root. The queue list
in the same `sidekiq.yml` does not: a queue name is not a class name,
and inflecting one into a worker name would root a class on a naming
coincidence.

A plugin can also contribute a **reference** rather than a root, and
`rigor-factorybot` is why the distinction exists. `factory :user,
class: "Admin::User"` names a class as a string the scan cannot see,
so it is real evidence of use — but a factory lives in the test tree.
Supplied as a reference carrying the `test` role, the class leaves
the candidate list and appears under *Reachable only from test code*;
supplied as a root it would have been promoted to
production-reachable, and the more interesting finding would have
disappeared.

Most bundled plugins deliberately contribute nothing.
`MyJob.perform_later`, `MyMailer.welcome`, `MyWorker.perform_async`
and `RSpec.describe User` all write the class name as an ordinary
constant, which the report already records — and for the spec case,
records with the `test` role that makes the section above possible.
Each plugin's page says which choice it made and why.

Three things the report separates rather than merges:

- **Reachable only from test code** gets its own section — a class
  used solely by its own spec is dead production code with a live
  test, which is a more actionable finding than either bucket alone.
- **Constants something can name at runtime** are demoted to a
  `cannot decide` section with the reason, never claimed as unused.
  `"Foo".constantize` names `Foo` exactly, so it counts as an ordinary
  reference; `"Foo::#{key}".constantize` instead marks everything
  under `Foo` undecidable. A class name appearing as a string in a
  `.yml`, `.json`, or template file demotes it the same way — that is
  weaker evidence than a constant reference, so it is neither proof of
  use nor grounds to call it dead.
- **Namespace modules** wrapping live code are excluded and counted,
  because nothing references an intermediate namespace by itself. A
  namespace whose contents are *all* unreachable is still reported.

Only class and module constants are reported at all; value constants
are omitted because they do not resolve across files.

References are harvested from a wider file set than the analysed
paths — `.rake` tasks, `config/`, specs and the project's own `sig/`
all count as references — because a constant used only from a Rake
task or a `bin/` script is not dead. The Ruby files are those the
references corpus reads as Ruby: the extensions `.rb`, `.rake`, `.ru`,
`.gemspec`, `.thor`, `.jbuilder`, `.builder`, `.rabl` and `.rbi`; the
file names `Rakefile`, `Gemfile` and the other `*file` DSLs
(`Guardfile`, `Capfile`, `Vagrantfile`, `Podfile`, …); and any other
file, dotfiles aside, whose first line is a Ruby shebang
(`#!/usr/bin/env ruby`), whatever its extension. A shell script that
names the constant is not a reference.

The extension and file-name kinds count by design: a class named only
in a `.rbi`, `.builder`, `.jbuilder`, `.gemspec` or `*file` DSL is kept
reachable. That errs toward a missed dead class (a false negative) rather
than a wrong candidate, as the project's own `sig/` does.

`--format json` emits the same data; `--limit=N` truncates the
printed lists. `--incremental` is refused: reachability is only sound
over a whole-project run.

## `rigor coverage`

> For the value proposition and a workflow guide to the
> `--protection` tiers, see
> [Type-protection coverage](15-type-protection-coverage.md). This
> section is the flag reference.

Report type-precision coverage — the ratio of call sites that
resolve to a precise type versus those that fall back to
`Dynamic`. A quality gate for "how much is Rigor actually
inferring".

```sh
rigor coverage [paths]
```

`paths` are files or directories; when omitted, Rigor uses the
`paths:` list from the configuration file (default `lib`), the same
as [`rigor check`](#rigor-check).

`--format=text|json` selects the output format and
`--config=PATH` overrides config discovery. `--threshold=RATIO`
exits `1` when the precision ratio falls below `RATIO`
(`0.0`–`1.0`), making it a CI gate.

The precision report also counts **call sites**: every method call
node (`recv.m(...)`, `m(...)`, operators, index reads and attribute
writes; compound writes such as `a.b += 1` or `a[i] ||= x`, `super`
and `yield` are not counted), and of those the ones whose result is
`Dynamic`, either the whole type or the worst member of a union. Text output prints both counts
in the summary. `--format=json` carries `call_sites`,
`dynamic_call_count` and `dynamic_call_ratio` in `summary`, and
`call_sites` and `dynamic_call_count` in each `by_file` row.
`--threshold` does not read them.

`--protection` switches to **type-protection coverage**: it
reports "if I introduce a bug, would Rigor catch it" rather than
"how precise are my types". Each dispatch site (a call with an
explicit receiver) is *protected* when the receiver types to a
concrete class (a site where Rigor's call rules can catch a
wrong method or argument) and *unprotected* when the receiver is
`Dynamic`. The report leads with the protected ratio, then a
ranked "add a type here" list (the methods most often called on
an untyped receiver), then the least-protected files;
`--threshold` and `--format=json` work the same. It is a sound
upper bound on real protection — a concrete receiver is necessary
but not sufficient for a diagnostic to fire. `--workers=N`
fork-parallelizes the protection scan (both the parameter-inference
pre-pass and the per-file scan) with output byte-identical to a
sequential run; it resolves the worker count the same way `check`
does — `--workers` › `RIGOR_RACTOR_WORKERS` ›
[`parallel.workers:`](03-configuration.md) › `0` (sequential
default).

Adding `--mutation` (with `--protection`) switches to the
**effectiveness** tier: it measures whether Rigor *does* catch a
bug, rather than whether it *could*. It introduces
type-visible breakages at each dispatch site — dropping a
call-argument to `nil`, swapping its type, renaming a call to a
missing method — re-analyses the mutated source against a clean
baseline, and reports the kill rate (caught breakages). It
defaults to the git-changed `.rb` files (whole-project is
minutes; pass explicit paths to widen), and leads with the
effectiveness ratio, then the breakages Rigor missed ("add a type
here"), then the least-effective files. `--threshold` gates on
the effectiveness ratio and `--format=json` carries `mode`,
`killed`, `survived`, `effectiveness_ratio`, per-file rows, and
`add_a_type_here`. It is the truth tier behind the static
`--protection` proxy, at the cost of many analyses — an opt-in CI
deep-dive, not an interactive check. `--workers=N` fork-parallelizes
this tier too (the whole-project pre-pass is paid once on the parent
and the per-file measurement is spread across workers), with the
same precedence chain and the same byte-identical output.

```sh
rigor coverage --protection --mutation [paths]
```

Adding `--with-tests` (with `--protection --mutation`) turns
that into the **fused static∪dynamic** view: for each breakage
the type checker does *not* catch, it runs your test suite to see
whether a **test** catches it. Each site is then classified
`type-protected` (the type checker caught it), `test-protected`
(a test caught what the type checker missed), or `unprotected`
(neither — the actionable "add a type **or** a test here" list),
and the report names the cheaper missing axis. A type-killed
mutant never reaches the suite (a gradual short-circuit), so the
cost is proportional to the protection hole. `--format=json`
carries `mode` (`protection-fused`), `type_killed`,
`test_killed`, `unprotected`, `protected_ratio`, per-file rows,
and `add_protection_here`; `--threshold` gates on the fused
ratio. This tier is always sequential — the suite hook shells out
to your test runner, and concurrent runs would race over one
working tree — so `--workers` does not apply and an explicit one
is reported as ignored on stderr.

`--test-command=CMD` is the runner hook (default
`bundle exec rake`). The suite must pass on clean code first, or
the run aborts — point it at a plain pass/fail runner (a coverage
floor that exits non-zero on a passing suite trips this). It runs
with Bundler's environment stripped, so a `bundle exec` command
resolves your project's bundle even when Rigor itself was
launched under its own, with no env wrapper needed. The command
runs **without a shell** (it is split into an argv and executed
directly), so shell constructs are not interpreted — including an
inline `BUNDLE_GEMFILE=… ` prefix. For a non-default Gemfile, set
it with `bundle config set --local gemfile PATH` (it persists in
`.bundle/config`) or wrap the command in `bash -c '…'`.

`--include-dynamic` extends the overlay to `Dynamic`-receiver
(untyped) sites, where a test is the only possible protection —
completing the map to *every* dispatch site rather than only the
ones Rigor can type-check. Every such site is a type-survivor, so
it runs the suite far more; it is an explicit opt-in.

`--limit=N` (with `--seed=N`, default `1`) caps the measurement
to a deterministic sample of `N` mutations per file, bounding the
cost on large files. Per-file ratios then become estimates, noted
on stderr so `--format=json` stdout stays clean.

A re-run is served from a per-file measurement cache while
nothing that could change a file's number has moved: the file
itself, any file it was recorded as reading from, the resolved
configuration, `sig/`, the gem set, the engine version, `--limit`
/ `--seed`, and the adopted bleeding-edge features. It reads the
cross-file edges a `rigor check --incremental` run records, so
warm one once per project; without a usable snapshot every file
is measured, never silently served. `--no-cache` measures
everything from scratch. A one-line stderr report says which of
those happened — see
[Type-protection coverage](15-type-protection-coverage.md).

```sh
rigor coverage --protection --mutation --with-tests \
  --test-command "bundle exec rspec" --include-dynamic [paths]
```

## `rigor mcp`

Run the Rigor MCP (Model Context Protocol) server over stdio,
so AI coding assistants can call Rigor tools directly. See
[MCP server](10-mcp-server.md).

```sh
rigor mcp [--transport=stdio] [--config=PATH] [--no-skills]
```

`stdio` is the only transport. The server is a pure-Ruby
JSON-RPC 2.0 implementation exposing eight read-only tools:
`rigor_check`, `rigor_type_of`, `rigor_triage`, `rigor_lens`,
`rigor_annotate`, `rigor_sig_gen`, `rigor_explain`,
`rigor_coverage`. `rigor_lens` writes only the incremental
cache `rigor check --incremental` writes.

## `rigor lsp` vs `rigor mcp`

`lsp` speaks the Language Server Protocol to editors; `mcp`
speaks the Model Context Protocol to AI assistants. Both run
over stdio and wrap the same analysis engine.

## `rigor plugins`

Report the activation status of every plugin configured in
`.rigor.yml` — loaded, load-error (with reason), and each
plugin's declared extension surfaces. See [Plugins](07-plugins.md).

Each loaded plugin's row also reports the resolved file it
loaded from (a `path:` line in text, a `"path"` key in JSON), so
if a stale installed gem is shadowing a newer checkout's bundled
plugin copy the mismatch is visible at a glance.

A plugin that declares `per_invocation_classes:` or
`per_invocation_non_action_macros:` ([ADR-125](../adr/125-per-invocation-classes.md))
also gets a line for each in text, and a key in JSON (an empty
array when it declares none).

```sh
rigor plugins [--format=text|json] [--strict] [--capabilities] [--config=PATH]
```

Without `--strict` the command always exits `0`; with
`--strict` it exits `1` when any plugin failed to load (a CI
gate).

`--capabilities` switches to the **extension-protocol
catalogue** ([ADR-37](../adr/37-plugin-interface-segregation.md)):
a focused, machine-readable map of what each loaded plugin
contributes — the AST node types its `node_rule`s match, the
receiver classes its `dynamic_return`s gate on, the methods its
`narrowing_facts` hooks narrow, and the facts it `produces` /
`consumes`. Combine with `--format=json` for tooling (an AI
agent can enumerate every plugin's behaviour without reading a
line of plugin source). The same narrow surfaces also appear in
the default full report. Not to be confused with the singular
`rigor plugin`.

## `rigor plugin`

Browse the on-disk source of the plugins bundled in the
toolchain, so you can read a real, working plugin as a worked
example when authoring your own.

```sh
rigor plugin [<name>] [--path <name>] [--list] [--root]
```

The positional slot is a plugin *name*; alternative outputs are
flags, the same grammar as `rigor skill` and `rigor docs`.

| Form | Purpose |
| --- | --- |
| `rigor plugin`, `--list` | Table of every bundled plugin and example, name + absolute directory path (the default). |
| `<name>` | A header (dir / lib / sig / README paths) followed by the plugin's main source body inlined. |
| `--path <name>` | One-line absolute path to the plugin's directory. |
| `--root` | The `rigortype` gem root and its key subdirectories. |

The earlier verbs `list`, `path <name>`, `print <name>` and `root`
were removed in v0.5.0. Each is now read as a plugin name, so
`rigor plugin list` reports an unknown plugin; use `--list`,
`--path <name>`, `<name>` and `--root` instead.

Paths resolve at runtime from the gem location (a documented
caveat for container / cross-filesystem setups).

## `rigor playground`

Start a local browser playground (a CodeMirror editor with real-time Rigor diagnostics and type inspection).

```sh
rigor playground [options]
```

| Flag | Purpose |
| --- | --- |
| `--port=PORT` | Port to bind the playground HTTP server to (default: `9393`). |
| `--no-open` | Do not automatically open the playground URL in the default browser on launch. |

The playground requires the separate `rigor-playground` companion gem. When the gem is not installed in the active Ruby environment, the command prints an installation hint on stderr and exits `64` (`CLI::EXIT_USAGE`):

```text
rigor playground requires the rigor-playground gem.
Install it with: gem install rigor-playground
```

When installed, the command boots the local web server and opens an interactive browser playground where Ruby code can be written, edited, and analyzed with immediate feedback.

Exit `0` on clean shutdown, `1` if server startup fails (e.g. port already in use), and `64` if `rigor-playground` is missing or on usage errors.

## `rigor skill`

List or print the bundled Agent Skills shipped inside the
`rigortype` gem, so an AI coding agent installed alongside
Rigor can discover and follow them without a project-side
source checkout. See [Skills](08-skills.md).

The positional slot is a skill *name*; alternative outputs are flags,
so a skill can never be shadowed by a verb.

```sh
rigor skill [<name>] [--full <name>] [--path <name>] [--list] [--describe]
rigor skill describe [--deep]
```

| Form | Purpose |
| --- | --- |
| (none) / `--list` | Table of every bundled skill (name + absolute path). |
| `<name>` | Print the `SKILL.md` body to stdout, with a header pointing at the skill's `references/` directory. |
| `--full <name>` | Print the `SKILL.md` body **followed by every `references/*.md` inline** — the complete, version-current procedure in one call. This is what a skill's "First: load the version-current copy" directive points at, so a copy vendored into a project (e.g. via `npx skills add`) re-fetches its current steps from the installed gem instead of following a frozen copy. |
| `--path <name>` | Print the single-line absolute `SKILL.md` path, suitable as input to a file-reading tool. |
| `--describe` | Probe the project's state (config / baseline / `sig/` / CI — presence only, never runs `rigor check`) and recommend the next skill to run. Also spelled `describe`; surfaced top-level as [`rigor describe`](#rigor-describe) below. |
| `describe --deep` | The same report, except it **runs `rigor check` first** and routes the headline recommendation on the result. Opt-in, because it costs a full analysis and writes `.rigor/cache` — the un-flagged form stays presence-only and side-effect-free. |

### `describe --deep`

By default the recommendation comes from a presence-only probe, so it can
tell that a project *has* a config but not whether the analysis is
healthy. `--deep` runs the check for you and lets the result pick the
headline, using the same routing the `## For the agent` section already
teaches:

| Deep check result | Headline becomes |
| --- | --- |
| RBS environment built to 0 classes, or a `configuration-error` diagnostic | `rigor-doctor` — the analysis is hollow until the setup is fixed. |
| Call sites resolving to the project's own definitions (reopened core / gem classes), as at least a third of the errors | `rigor-monkeypatch-resolve` — list them in `pre_eval:` and they clear wholesale. |
| Any remaining error diagnostics | `rigor-baseline-reduce`. Proven monkey-patch sites below that share are still reported here, so the finding survives even when the headline stays on the larger problem. |
| Clean, or the project has no config yet | Unchanged — the presence-only recommendation stands. |

If the check **cannot run at all** (no config, an unloadable plugin, a
malformed config) `--deep` does not fail and does not pretend the project
is clean: it reports what went wrong, falls back to the presence-only
recommendation, and points you at `rigor doctor`. It deliberately does
*not* route on weaker signals — "framework calls typing as `Dynamic`" is
still a judgement call left to you and your agent.

```sh
rigor skill describe --deep   # also: rigor describe --deep
```

The verb spellings `rigor skill list` / `print <name>` / `path <name>`
were **removed in v0.3.0** — the positional slot is a skill name, so
they now read as an unknown skill. Use the forms above.
`describe` / `--describe` stay first-class.

## `rigor describe`

Top-level alias for [`rigor skill describe`](#rigor-skill) — the onboarding entry point that assesses the project's state and recommends the next skill to run ([ADR-73](../adr/73-skill-driven-user-experience.md) § WD2).

```sh
rigor describe [--deep]
```

| Flag | Purpose |
| --- | --- |
| `--deep` | Run `rigor check` first and route the headline recommendation on the diagnostic results. |

### Audit modes

By default, `rigor describe` performs a presence-only probe checking for the existence of `.rigor.yml`, `.rigor-baseline.yml`, a `sig/` directory, and CI configurations. This default mode is read-only, fast, and side-effect-free — it never executes `rigor check` and never reads or writes `.rigor/cache`.

Passing `--deep` opts into running `rigor check` before generating recommendations, routing based on analysis health:
- **`rigor-doctor`**: Selected if the RBS environment builds with 0 classes or any `configuration-error` diagnostic is raised.
- **`rigor-monkeypatch-resolve`**: Selected if at least one third of remaining error diagnostics stem from calls resolving to project-side reopened core or gem definitions (addressable via `pre_eval:`).
- **`rigor-baseline-reduce`**: Selected when remaining error diagnostics exist.
- **Presence-only recommendation**: Retained when the analysis is completely clean or when no configuration exists yet.

Output is identical to `rigor skill describe`. Exit `0` on completion, or `64` on invalid options.

## `rigor docs`

Print the documentation bundled inside the `rigortype` gem
**offline**, so once Rigor is installed an AI coding agent (or you) can
read the drive-Rigor guidance the SKILL-driven UX routes to without the
network ([ADR-74](../adr/74-offline-doc-access-and-llms-txt.md)). It is
the doc twin of [`rigor skill`](#rigor-skill): the gem ships
`docs/install.md`, `docs/UPGRADE.md`, `docs/llms.txt`, and the full user-facing
[manual](README.md) and [handbook](../handbook/README.md); the
contributor-facing ADR / spec / notes corpus stays web-only on the site.

The positional slot is a doc *name*; alternative outputs are flags.

```sh
rigor docs [<name>] [--path <name>] [--list [<category>]]
```

| Form | Purpose |
| --- | --- |
| (none) | Print the bundled `llms.txt` offline doc index — the map of what `rigor docs <name>` can serve. |
| `<name>` | Print a doc page to stdout, prefixed with a provenance comment. Accepts a category-qualified path (`handbook/03-narrowing`), the chapter's prefixed name (`02-cli-reference`), its short name (`cli-reference`, when unique), `install`, or `upgrade`; a `docs/` prefix or `.md` suffix is accepted where the name without them is one page. |
| `--path <name>` | Print the single-line absolute path of a doc, suitable as input to a file-reading tool. |
| `--list [<category>]` | Table of every bundled doc (name + absolute path); pass `manual` or `handbook` to filter. |

The verb spellings `rigor docs list` / `path <name>` were **removed in
v0.3.0** — the positional slot is a doc name, so they now read as an
unknown doc. Use `--list` / `--path`.

The canonical web copy of the index is
<https://rigor.typedduck.fail/llms.txt>; `rigor docs` serves the same
pages from the installed gem with no HTTP request.

## `rigor show-bleedingedge`

Print the **bleeding-edge overlay** — the Rigor-maintained set of
the next major's queued changes ([ADR-50](../adr/50-release-engineering-and-stability-strategy.md)
§ WD2) — and report which of them the project's
[`bleeding_edge:`](03-configuration.md) configuration adopts. Read-only:
it loads `.rigor.yml` to resolve the active selection but runs no
analysis.

```sh
rigor show-bleedingedge [--config PATH] [--format text|json]
```

| Flag | Purpose |
| --- | --- |
| `--config PATH` | Use this `.rigor.yml` instead of auto-discovery. |
| `--format text\|json` | Output format. Default `text`. |

Each queued feature appears with its stable id, its **kind** — `severity`
or `behaviour` — and whether your configuration adopts it. A `severity`
feature also prints the rule → severity diff it imposes; a `behaviour`
feature changes a measurement, an algorithm, or a default without moving
any rule's severity, so it has no such diff and its summary is the whole
description. See [`docs/compatibility.md`](../compatibility.md) for how
bleeding-edge fits the stability model.

Queued today:

| Feature id | Kind | What it changes |
| --- | --- | --- |
| `reject-unparseable-signatures` | severity | A broken RBS set **fails the run** instead of degrading it silently: an unparseable `.rbs` under `signature_paths:` (`rbs.coverage.quarantined-signature` → `error`), a declaration that collides on resolve and collapses the whole environment (`rbs.coverage.environment-build-failed` → `error`), and a duplicate method definition that collapses one class's method surface (`rbs.coverage.definition-build-failed` → `error`). |
| `use-of-void-value` | severity | Using a value recovered from an author-declared `-> void` return in value context is reported as `static.value-use.void` (`warning`). |
| `plugin-api-surface` | severity | In plugin source (a class that inherits `Rigor::Plugin::Base`), a call on a `Rigor::Plugin` interface value (a hook's `scope`, `scope.environment`, ...) to a member the interface does not declare is reported as `plugin.api-surface` (`warning`). |
| `discovery-seeded-mutation-sites` | behaviour | [`rigor coverage --protection --mutation`](15-type-protection-coverage.md) measures against the same cross-file project discovery Tier 1 already uses — both when picking the sites and when deciding whether a breakage was caught — so a call on a project class declared in a *sibling* file is measured instead of dropped, and a breakage there can actually be caught. **Adds sites to the denominator, so the reported effectiveness ratio moves** — check it against any `--threshold` you pin in CI before adopting. |
| `dependent-closure-kill-oracle` | behaviour | [`rigor coverage --protection --mutation`](15-type-protection-coverage.md) counts a breakage as caught when the diagnostic appears anywhere in the mutated file **or the files that depend on it**, instead of in the mutated file alone — so changing what a method returns counts as caught when the error lands in its callers. Can only **add** kills, so the ratio moves up or not at all; it costs about a third more wall time per mutant, and a ratio measured under it is not comparable with one measured without it. |

Once a feature **graduates** — it becomes the default at a major
([ADR-50](../adr/50-release-engineering-and-stability-strategy.md) § WD7)
— it leaves the queued list and appears under `Graduated`, an
acknowledgement that naming it in `bleeding_edge:` no longer does
anything: the behaviour is on for everyone. The section is absent while
nothing has graduated. Graduated so far: `effects-on-by-default`, at
v0.5.0 — a config with no [`effects:`](03-configuration.md#effect-labels)
key collects effects ([ADR-103](../adr/103-effect-labels.md) § WD15,
moved from v0.4.0 by § WD18). In `--format json` the same information is the
`graduated` array, alongside `overlay` (every queued feature, each with
its `kind`), `active`, and `unknown_selected`.

## `rigor doctor`

Classify setup problems vs a clean run with routed next actions
([ADR-77](../adr/77-doctor-and-upgrade-commands.md) WD1).

```sh
rigor doctor [--config PATH] [--format text|json]
```

| Flag | Purpose |
| --- | --- |
| `--config PATH` | Use this `.rigor.yml` instead of auto-discovery. |
| `--format text\|json` | Output format. Default `text`. |

Runs a scoped analysis and audits:

- **Configuration audit** — unresolved `signature_paths:`, unknown
  `libraries:`, inert `disable:` / `severity_overrides:` tokens.
- **RBS environment health** — whether the RBS class universe built
  successfully (`0` classes means a broken setup).
- **Plugin load errors** — whether every configured plugin loaded.
- **Baseline drift** — whether the current diagnostics have drifted
  from the saved baseline.
- **Plugin gap** — whether the project's direct dependencies (the
  `DEPENDENCIES` section of `Gemfile.lock`, plus the Rails components
  a direct `rails` stands for) include gems a bundled plugin models —
  Rails, Devise, Pundit, Sidekiq, ... — while `plugins:` does not list
  that plugin ([ADR-96](../adr/96-plugin-target-gems.md)). An entry
  with `enabled: false` counts as listed. Each missing plugin is a
  warning, since leaving one out can be deliberate; it is a failure
  only when `plugins:` lists none of the bundled plugins that model
  gems (those declaring `target_gems:`).
  Skipped when no `.rigor.yml` or `.rigor.dist.yml` is discovered in
  the current directory.
- **Gemfile install** — whether Rigor itself resolves as one of the
  project's dependencies, which
  [Installing Rigor](01-installation.md) tells you not to do. Only a
  `rigortype` resolved from a **GEM** remote counts: a `PATH` or `GIT`
  source means you are developing or vendoring Rigor deliberately,
  and Rigor's own repository looks exactly like that.
- **Plugin installation skew** — whether a plugin Rigor bundles
  loaded from a different `rigortype` installation than the engine,
  naming both paths. The engine and its bundled plugins are
  versioned together, so a copy from another installation can run
  the engine with a mismatched plugin. A warning, not a failure;
  third-party plugins from your own bundle are never flagged.
- **Bundle layout** — whether Rigor can locate the bundle a
  `Gemfile.lock` in the current directory was installed into; when it
  cannot (typically gems in the active Ruby's default gem home), no
  gem-shipped `sig/` is discovered. Rigor finds a bundle only where the
  project records it. A `bundler.bundle_path:` in `.rigor.yml` is used
  alone and must exist. Without one — and unless
  `bundler.auto_detect: false` — Rigor reads `.bundle/config`'s
  `BUNDLE_PATH`, then an in-tree `vendor/bundle`, then the global
  Bundler config. A warning, not a failure: the default layout is
  correct, and most gems ship no `sig/`.
- **Surface writes** — one `[PASS]` line per site in the analysed
  files that may change which method a call reaches, on a receiver
  nothing in the file bounds, where no literal fixes what it writes:
  a method defined, removed, aliased or made private under a computed
  name (`def install(t, n) = t.define_method(n) { }`), a module mixed
  in that is not a constant (`t.include(n)`), or code evaluated from a
  string or a passed block (`t.class_eval(src)`, `t.class_exec(&blk)`).
  Each line gives the site's `path:line` (id `unbounded_surface_write`,
  [ADR-137](../adr/137-surface-writes.md) WD6). Files under
  `test_paths:` are left out, and one line with its own id
  (`unbounded_surface_write_in_tests`) counts the sites left out. It is
  informational: nothing acts on such a site yet, it never fails the
  run, and a project with none prints no line.

Text output prints `[PASS]`, `[FAIL]`, or `[WARN]` per check plus a
routed hint (e.g. "Run `rigor baseline regenerate`"). JSON output
is a stable contract:

```json
{
  "status": "issues_found",
  "checks": [
    { "id": "config_audit", "status": "fail", "message": "...", "hint": "..." }
  ]
}
```

Exits `1` when any check fails, `0` when all pass.

## `rigor upgrade`

Migration command skeleton for major version transitions and breaking changes ([ADR-50](../adr/50-release-engineering-and-stability-strategy.md) § WD7).

```sh
rigor upgrade
```

### Design and future role

The upgrade command is designed to automate project migrations when major version transitions or breaking changes occur:
- **Baseline regeneration**: Re-running `rigor baseline regenerate` against strengthened default rules or profiles.
- **Suppression updates**: Surfacing and updating renamed or deprecated inline `# rigor:disable` rules.
- **Bleeding-edge consolidation**: Reporting and removing graduated features from `bleeding_edge:` configurations.

### Current status

Until a backward-incompatible release provides an active migration target, the command serves as a placeholder. It prints the current Rigor version and reports that migrations are queued:

```text
rigor upgrade: No migration target available yet (ADR-50 WD7, queued).
Current version: <version>
```

Exit `0` on completion.

## `rigor help`

```sh
rigor help                  # the command list
rigor help <command>        # the same as `rigor <command> --help`
rigor help --format=json    # every command, its flags and formats
```

`rigor help --format=json` prints the whole CLI surface as one JSON
document, for tools and agents that would otherwise parse the help
text:

```json
{ "schema_version": 1, "version": "…", "commands": [ … ] }
```

Each entry of `commands` has:

| Key | Value |
| --- | --- |
| `name` | The command name. |
| `summary` | The one-line description `rigor help` prints. |
| `usage` | The usage line (`Usage: rigor …`). |
| `flags` | The command's own switches, each `{ "name", "arg", "optional", "desc" }`. `arg` is the argument's name, `null` for a switch that takes none, and `optional` is `true` when the argument may be left out (`--bleeding-edge[=LIST]`). `--[no-]x` is listed as the two flags `--x` and `--no-x`. |
| `formats` | The values the command's own `--format` accepts, empty when it has none. A command that only has subcommands with the flag (`baseline`) lists none here. |
| `subcommands` | One `{ "name", "usage", "flags", "formats" }` object per subcommand (`baseline dump`, `effects check`, `skill describe`), with the same meaning as above and empty arrays where the subcommand has nothing to list. |
| `mcp_tool` | The [MCP](10-mcp-server.md) tool that mirrors the command, or `null`. |

The list covers every command above plus `help` and `version`. The
text help is rendered from the same list.

`rigor help <command>` takes one command: a second word
(`rigor help baseline drift`) is refused with exit `64`, and an
unknown command exits `64` too. Flags after the command name are
ignored rather than parsed.

## Environment variables

Most behaviour is driven by flags and `.rigor.yml`; a few
operational knobs read the environment instead.

| Variable | Effect |
| --- | --- |
| `NO_COLOR` | Disable coloured output (honoured by `rigor annotate`; `--no-color` does the same). |
| `RIGOR_CI_DETECT=0` | Turn off CI auto-detection — the same as `--no-ci-detect`. See [Running Rigor in CI § auto-detection](11-ci.md). |
| `RIGOR_RACTOR_WORKERS=N` | Worker count for parallel analysis. Sits between the CLI flag and the config key in precedence: `--workers=N` > `RIGOR_RACTOR_WORKERS` > `parallel.workers:` > `0` (sequential). |
| `RIGOR_POOL_BACKEND=ractor` | Opt back into the (off-by-default) Ractor worker pool instead of the active fork-based pool ([ADR-15](../adr/15-ractor-concurrency.md)). Only relevant with a non-zero worker count, and only for a run that collects no effects and is not `--incremental`: those record per file and always use the fork pool, so since v0.5.0, when effects are on by default, the variable applies only under `effects: false`. The fork pool is the supported backend. |
| `RIGOR_LSP_POOL_MIN_BATCH=N` | Fewest buffers an [`rigor lsp`](#rigor-lsp) batch must carry before analysis is dispatched across the worker pool rather than run in-process (default `16`). Lower it if your project's per-file analysis is expensive enough that pooling pays off sooner. |
| `RIGOR_PLUGIN_ISOLATION=none\|process\|ruby_box` | How a plugin's direct calls into its target library are isolated. Overrides the `plugins_isolation:` configuration key. Default `process`. See [Using plugins § Isolation strategy](07-plugins.md). `RIGOR_BOX` is a legacy alias for `ruby_box`. |
| `RIGOR_STRICT_VALIDATION=1` | Force full-content cache validation for one run (the same as `cache.validation: digest`, and winning over it) — re-hash every file's content instead of trusting its stat metadata. Use it if a filesystem's timestamps or inode numbers cannot be trusted. See [Caching § How a file is checked for changes](12-caching.md#how-a-file-is-checked-for-changes). |
| `RIGOR_DISABLE_YJIT=1` | Opt out of Rigor's deferred YJIT enablement. Rigor turns YJIT on partway through any long run so short runs never pay the JIT warm-up; this variable leaves it off entirely. Diagnostics and allocations are identical either way — the effect is wall-time only. |
| `RIGOR_YJIT_DEADLINE=<seconds>` | Advanced: tune how long a run must last before deferred YJIT enables (default `5.0`). Lower it if your runs are long and you want the JIT sooner; raise it to protect short runs. Ignored when `RIGOR_DISABLE_YJIT=1` is set or YJIT is unavailable. |

Three further variables (`RIGOR_BUDGET_TRACE`,
`RIGOR_HEAP_PROFILE`, `RIGOR_HEAP_TRACE`) enable developer-facing
diagnostics about Rigor's own inference cutoffs and memory — see
[Troubleshooting § Advanced diagnostics](13-troubleshooting.md#advanced-diagnostics).

## Exit codes

| Code | Meaning |
| --- | --- |
| `0` | Success — no diagnostic at or above the exit threshold (`error` by default; `rigor check --fail-on=SEVERITY` lowers it to `warning` or `info`). |
| `1` | Diagnostics found at or above the threshold, or a per-command failure (parse error, missing file, new diagnostics on `diff`, effect drift on `effects check`). |
| `64` | Usage error — unknown command, bad flag, malformed argument, or a value in `.rigor.yml` the loader cannot proceed on. |
| `70` | Internal fatal error — `SystemStackError` or `NoMemoryError` inside the analysis; Rigor could not finish the run, so its report on disk is empty rather than clean. |

`rigor triage` is the exception: it is advisory and exits `0`
whenever it runs to completion. A usage error, such as a
`--config` that names no file, still exits `64`.

A configuration mistake prints one `rigor:` line naming the key
and nothing else — no backtrace, on every command:

```
$ rigor effects update
rigor: effects.attribution key is not a method key (`Owner#method` / `Owner.method`): "Net::HTTP get"
```
