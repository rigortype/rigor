# Effect labels — what your code *does*

Rigor's usual question is what a method **returns**. Effect labels answer what it **does** — whether it opens a socket, reads the clock, or writes to the database.

The command reference is in [CLI reference](02-cli-reference.md#rigor-effects) and configuration keys are in [Configuration § Effect labels](03-configuration.md#effect-labels). This chapter covers the workflow: what a label is, how to read the output, and the order to adopt the three surfaces.

## Three surfaces, one collection pass

Rigor collects effects once per run and exposes them three ways:

| Surface | Command | Answers | Can it fail? |
| --- | --- | --- | --- |
| **The report** | `rigor effects` | "What does every method do, right now?" | Never on what it finds — an unsupported `target_ruby` exits 1 |
| **The snapshot** | `rigor effects update` / `check` / `diff` / `explain` | "What changed since we last agreed?" | `check` exits 1 on **any** drift |
| **Declared bounds** | `effects.envelopes:` in `.rigor.yml`, `%a{pure}` / `%a{rigor:v1:effect …}` in signatures | "Did this method's own code exceed what we said it may do?" | A `rigor check` diagnostic, on **proven** labels only |

The report is for reading, the snapshot is for reviewing (like `db/schema.rb`: a committed file whose diff is the artefact), and declared bounds are contracts enforced by `rigor check`. Adopt them in that order; each is useful without the next.

## The label vocabulary

A label is a dot-path of lowercase segments (`io`, `io.network.http`, `writes-this.memo`). A bound admits everything **under** a named label (`io` covers `io.db.read`, not vice versa) over whole segments (`io` never covers `iota`). Retired v1 spellings (`mutate.*`, `nondet.*`, `global.*`, `io.fs.*`, `io.net.*`) trigger `effect.unknown-label` with their replacement; see [`effect-labels.md` § Vocabulary evolution](../type-specification/effect-labels.md#vocabulary-evolution).

| Root | Labels | Means |
| --- | --- | --- |
| `io` | `io`, `io.db`, `io.db.read`, `io.db.write`, `io.db.transaction`, `io.files`, `io.files.read`, `io.files.write`, `io.network`, `io.network.http`, `io.input`, `io.output`, `io.output.stdout`, `io.output.stderr`, `io.output.buffer`, `io.process.ipc`, `io.process`, `io.process.signal` | Talks to something outside the process |
| `writes-this` | `writes-this`, `writes-this.memo` | Mutates an ivar or attribute writer on `self` (`.memo` is `@x ||= …`) |
| `writes-args` | `writes-args` | Mutates an object passed as an argument |
| `writes-global` | `writes-global`, `writes-global.headers`, `writes-global.cwd`, `writes-global.encoding`, `writes-global.env`, `writes-global.locale`, `writes-global.session`, `writes-global.timezone` | Mutates class-level, process-wide, or request-scoped state |
| `reads-global` | `reads-global`, `reads-global.cwd`, `reads-global.encoding`, `reads-global.env`, `reads-global.locale`, `reads-global.session`, `reads-global.timezone` | Reads that state (`ENV`, `Dir.pwd`, class variables, etc.) |
| `nondeterministic` | `nondeterministic`, `nondeterministic.random`, `nondeterministic.time` | Reads something that differs between identical runs |
| `sleep` | `sleep` | Pauses the thread (`Kernel#sleep`) |
| `exit` | `exit` | Can end the process (`exit`, `abort`) |
| `ffi` | `ffi` | Calls out through an FFI boundary |
| meaning | `telemetry`, `email.send`, `job.enqueue`, `cache.read`, `cache.write` | Application-level meaning rather than transport |
| `failure` | `failure`, `failure.environment`, `failure.input`, `failure.resource` | Compatibility labels for [Steins](https://github.com/rigortype/steins) policies (vacuously satisfied in Rigor) |

Key rules:

- **Frame-owned writes carry no label.** Mutating an object allocated in the same method and never leaked (including `@x = …` inside `initialize` for `Foo.new`) produces no label.
- **Memoizing readers stay pure under an envelope.** `@x ||= expr` (or `@x = expr unless @x`) produces `writes-this.memo`, which every envelope including `%a{pure}` tolerates unless `@x` is mutated elsewhere or is a state flag (`@closed ||= true`). Effects of `expr` itself still count.
- **Plugins and config add roots.** Rails plugins register `rails.*`; projects can add custom roots via [`effects.labels:`](03-configuration.md#effect-labels).

Run `rigor effects --list-labels` to print all registered labels instantly without analysing code. The normative spec is at <https://rigor.typedduck.fail/type-specification/effect-labels/>.

## Turning it on

Since **v0.5.0**, effect collection is on by default (`effects: {}`). Collection is observational and never alters ordinary `rigor check` diagnostics; only bounds you declare produce findings. On a plugin-free project it adds ~8% wall time and ~9% peak memory (Mastodon CI measurement; ADR-103 § WD19). To opt out:

```yaml
effects: false
```

`rigor effects` still runs under an implicit empty block when opted out. The LSP stays effect-free unless `effects: { lsp: true }` is set.

## Proven vs declared (`≤`) lanes

Rigor separates what it **proved** from what a plugin or config **declared**:

- **Proven lane** (left of `≤`): effects Rigor established by reading your code and call graph (`writes-*`, `reads-global`, `io.files.*`, `io.network`, `nondeterministic.*`, `exit`). **Only proven labels can fail a declared bound** (`rigor check` diagnostics).
- **Declared lane** (`≤ [...]`): claims from sources Rigor trusts without reading — bundled plugins (`io.db.*`, `cache.*`, `telemetry`, `email.send`, `job.enqueue`, `rails.*`) and your [`effects.attribution:`](03-configuration.md#effect-labels) table. Both lanes propagate transitively along call edges, but a declared label never fails a bound (so plugin upgrades cannot manufacture build failures).

This split determines where to enforce each kind of policy:

| Policy | Enforce with | Why |
| --- | --- | --- |
| "This method only computes" (`writes-*`, `io.files.*`, `nondeterministic.*`, `exit`) | Declared bound (`effects.envelopes:` / `%a{pure}`) | Proven from your own code, so bounds fire |
| "This layer must not touch DB / cache / mailer / queue" | Committed snapshot + `rigor effects check` | Plugin-declared labels live in the `≤` lane and are enforced as `≤+` snapshot drift |

See [ADR-103](../adr/103-effect-labels.md) § WD17 for the design rationale.

## The report

```sh
rigor effects
```

On a Rails application (such as Redmine with six Rails plugins), most printed rows (~90%) end in ` …?` because dynamic dispatch leaves unresolved calls; that is normal.

```
IssuesController#create: [io, reads-global, writes-args, writes-global, writes-this] ≤ [email.send, io.output.buffer, job.enqueue, rails.flash.write, rails.i18n.translate, rails.response.write, reads-global.locale, writes-global.headers, writes-global.session] …? (21 reasons, --why)
──
2730 of 4683 units printed; 1953 omitted (--full)
2183 carry a proven label · 1555 carry a declared (≤) one · 262 are exhaustive
```

- **Key:** `Owner#instance_method` or `Owner.singleton_method` (sorted).
- **Proven & `≤` declared lanes:** see [Proven vs declared (`≤`) lanes](#proven-vs-declared--lanes).
- **` …?`:** unresolved calls exist; `--why` expands the reasons and plugin attribution rows.
- **Omitted rows:** methods with no labels in either lane are omitted by default (`--full` includes them).

Run `rigor effects --pure` to list methods that prove no labels and carry no `≤` claims — your `%a{pure}` candidates. With an explicit `effects:` block in `.rigor.yml`, `rigor sig-gen` can emit `%a{pure}` (and `--effect-envelopes` labels) on clean exhaustive methods; see [handbook chapter 11](../handbook/11-sig-gen.md#emitting-effect-annotations).

### Filtering the report

- **By label:** `rigor effects --label io.network` selects a label and its children across both lanes.
- **By path:** `rigor effects app/controllers/issues_controller.rb` filters printing after a full-project transitive analysis (printing a note to stderr).
- **By count / JSON:** `--limit N` caps rows; `--format=json` emits structured output.

## Direct and transitive

Snapshots split each method into two views:

```yaml
methods:
  "IssuesController#create":
    effects: []
    declared: ["io.output.buffer", "rails.flash.write", "rails.response.write", "writes-global.headers", "writes-global.session"]
    exhaustive: false

reach:
  "IssuesController#create":
    effects: ["reads-global", "writes-global", "writes-this"]
    declared: ["io.output.buffer", "rails.flash.write", "rails.i18n.translate", "rails.response.write", "reads-global.locale", "writes-global.headers", "writes-global.session"]
    exhaustive: false
```

- `methods:` is the **direct** body summary (including block literals and catalogued calls, excluding callees) — its diff points directly to the PR that changed it.
- `reach:` is the **transitive** footprint (matching `rigor effects`) — showing the blast radius at entry points.

## The snapshot

```sh
rigor effects update
```

Commit `.rigor-effects.yml`. Its header pins `schema`, `rigor`, `vocabulary`, and `config_digest`, so upgrades or policy edits appear as explicit regeneration diffs:

```yaml
# .rigor-effects.yml — generated by `rigor effects update`. Commit it; review its diff.
schema: 2
rigor: "0.3.5"
vocabulary: 2
config_digest: "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a"
methods:
  "Change#init_path":
    effects: ["writes-this"]
```

`unresolved:` records only a count (not causes, which churn on upgrades); run `rigor effects explain` to inspect causes. Pass `--full` to include trivial/synthesised entries.

### `reach:` and entry-point presets

`effects.snapshot.reach:` starts empty so snapshots do not shift implicitly when plugins change. Configure globs or plugin-registered presets:

```yaml
effects:
  snapshot:
    reach: [rails-controllers]
```

| Preset | Registered by | Covers |
| --- | --- | --- |
| `rails` | `rigor-railties` | `app/controllers/**`, `app/jobs/**`, `app/mailers/**`, `app/channels/**` |
| `rails-controllers` | `rigor-actionpack` | `app/controllers/**/*.rb` |
| `rails-jobs` | `rigor-activejob` | `app/jobs/**/*.rb` |
| `rails-mailers` | `rigor-actionmailer` | `app/mailers/**/*.rb` |
| `rails-channels` | `rigor-actioncable` | `app/channels/**/*.rb` |

## The review loop

When a change introduces new effects (e.g. an audit-log write in a model), `rigor effects check` exits `1`:

```
Effect drift against .rigor-effects.yml:

methods:
  Change#init_path  + io.files.write  (app/models/change.rb:41)
  Change#init_path  + nondeterministic.time  (app/models/change.rb:41)
  Change#init_path  exhaustive → not  (app/models/change.rb:41)

Run `rigor effects explain` to see what caused this, and `rigor effects update` to accept it.
```

`+`/`-` mark proven-lane changes, `≤+`/`≤-` mark declared-lane changes, `materialised` means a declared label became proven, `exhaustive → not` means the method now has a call Rigor cannot resolve or did not evaluate, and `+symbol`/`-symbol` mark added/removed methods.

Run `rigor effects explain` (or `--symbol KEY` for reach + direct causes), then `rigor effects update` and commit the updated snapshot alongside the code change. `rigor effects diff` prints the same comparison and never gates on it: it exits `0` whatever it finds, and `1` only for an unsupported `target_ruby`.

## In CI

Add `rigor effects check` after `rigor check` in [the Rigor CI job](11-ci.md):

```yaml
# .github/workflows/rigor.yml
      - run: gem install rigortype -v 0.5.1
      - run: rigor check
      - run: rigor effects check
```

| Situation | `effects check` exit |
| --- | --- |
| Snapshot matches | `0` |
| Any drift under `gate: symmetric` (default) | `1` |
| Growth only, under `gate: additions` | `1` on additions, `0` on removals |
| Difference confined to `effects.tolerated:` | `0` (`1` with `--strict-tolerated`) |
| `.rigor-effects.yml` missing | `1` |

Use `rigor effects diff --baseline <(git show origin/main:.rigor-effects.yml)` to report branch-level drift, and `--no-tolerated-effects` in a scheduled non-gating job to audit tolerated labels.

## Declaring what a method may do

Declared bounds are the only surface that produces `rigor check` diagnostics. Adopt them after reading `rigor effects`.

### Envelopes by convention

Bound a whole layer in `.rigor.yml` using `match:` (file path glob) or `namespace:` (constant glob):

```yaml
effects:
  envelopes:
    - match: "app/helpers/**/*.rb"
      effect: []
```

Nearest wins: per-method annotation > class-level annotation > first matching stanza. Violations report one warning per `(method, label)` pair with the call route. Start with `rigor effects <dir>` to see real effects, use `tolerated:` to discharge whole origins (discharging works per origin, so `tolerated: [telemetry]` also discharges the `io` from `Logger#info` while keeping a separate `File.read`'s `io.files.read`), and narrow stanzas or override specific methods rather than looking for `except:`.

### Annotations on one method

Use `%a{pure}` or `%a{rigor:v1:effect <labels>}` on a method, `class`, or `module` — see [RBS::Extended annotations](16-rbs-extended-annotations.md#effect-envelopes--bounding-what-a-method-does) for full syntax.

- In `.rbs`, annotating a method requires writing its full signature (`def init_path: () -> untyped`); inline-RBS (`#: %a{pure} () -> untyped` or `# @rbs %a{pure}`) avoids that when you only want a bound.
- Misspelling a label triggers `effect.unknown-label` and makes the annotation unbounded so typos never manufacture findings.
- Remember that bounds only check the **proven** lane (see [Proven vs declared (`≤`) lanes](#proven-vs-declared--lanes)).

### `attribution:` for gems without a plugin

```yaml
effects:
  attribution:
    "Acme::Http.get": [io.network.http]
    "Acme::Metrics.count": [telemetry]
```

Keys must be `Owner#instance_method` or `Owner.singleton_method`. Attributed labels land in the `≤` declared lane (enforced via snapshot drift, not bounds), and the call remains unresolved. Prefer bundled plugins where available.

## The diagnostics

Three rules exist (all silent under `effects: false` or `effects.check: false`; `effect.annotations-unchecked` is retired):

| Rule | Fires when | Severity |
| --- | --- | --- |
| [`effect.envelope-exceeded`](04-diagnostics.md#rule-effect-envelope-exceeded) | A method's proven labels exceed its declared envelope | `warning` |
| [`effect.liskov-widened`](04-diagnostics.md#rule-effect-liskov-widened) | An override escapes the envelope on the overridden method | `warning` |
| [`effect.unknown-label`](04-diagnostics.md#rule-effect-unknown-label) | A declaration names an unknown label (making the tag unbounded) | `info` |

All three honour `disable:` and `severity_overrides:` ([Diagnostics](04-diagnostics.md)); for `.rbs` or `.rigor.yml` declaration sites, use `disable:` or the baseline rather than `# rigor:disable`. Unproven (` …?`) and declared (`≤`) labels never fire these rules.
