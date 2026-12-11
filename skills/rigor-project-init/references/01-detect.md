# 01 — Detect the project shape & select plugins

Covers **Phase 1** (detect) and **Phase 3** (plugin selection). Run
Phase 2 — the mode choice — from `SKILL.md` between them.

## Phase 1 — Detect

Read two files at the project root. Do not run code; just parse them.

### `Gemfile` — framework family

Scan the `gem "…"` lines for the markers below. A project can match
more than one row (a Rails app with RSpec and Sidekiq matches three).

| Marker gems | Family |
| --- | --- |
| `rails`, `railties`, `actionpack`, `activerecord` | Rails |
| `sinatra` | Sinatra |
| `dry-types`, `dry-struct`, `dry-schema`, `dry-validation` | dry-rb |
| `rspec`, `rspec-core` | RSpec test suite |
| `sorbet`, `sorbet-runtime` | Sorbet-typed |
| none of the above | plain Ruby |

Also note per-gem markers that have their own plugin: `devise`,
`pundit`, `sidekiq`.

### `Gemfile.lock` — versions & RBS state

- Read the **locked versions** of the framework gems — a plugin
  recommendation can depend on a major version.
- Check for `rbs_collection.lock.yaml` at the project root AND whether
  `.gem_rbs_collection/` exists alongside it.
  - **Lockfile present, `.gem_rbs_collection/` present** → the collection
    is installed; Rigor will auto-detect and consume it via
    `rbs_collection.auto_detect: true` (the default).
  - **Lockfile present, `.gem_rbs_collection/` absent** → the lockfile
    was generated but the gems were never downloaded. Rigor loads the
    lockfile but finds no RBS files. **Act now — see below.**
  - **Both absent** → note it; Phase 6's triage may recommend
    `rbs collection install` if `gem-without-rbs` hints appear.

### RBS collection — install if absent

When `rbs_collection.lock.yaml` is present **and** `.gem_rbs_collection/`
is absent, the collection was configured (e.g. by Steep or `rbs_rails`)
but never installed. Installing it now — before writing the config or
running triage — gives Rigor community RBS for dozens of gems and avoids
a triage → config-fix → re-triage cycle.

Offer to run:

```sh
bundle exec rbs collection install
```

Use `bundle exec` when `rbs` appears in `Gemfile` or `Gemfile.lock`
(the common case — Steep / rbs_rails workflows put it there). If `rbs`
is not in the Gemfile, use the bare `rbs collection install` instead.
If `bundle exec rbs` runs an `rbs` that `gem:rigortype` put on `PATH` instead of the project's, see the [install guide's note on `rbs` shadowing](https://github.com/rigortype/rigor/blob/master/docs/install.md#case-a--mise-is-available-recommended).

Ask the user for permission before running, since this installs files
into `.gem_rbs_collection/` (a generated directory that belongs in
`.gitignore`). Only proceed with their confirmation.

After installation, verify with:

```sh
ls .gem_rbs_collection/
```

The directory should contain RBS gem subdirectories. Continue to
Phase 2 — the collection will be auto-detected by Rigor at analysis
time.

**Note: RBS collision after install.** Rigor skips collection entries
for gems it already loads from its bundled RBS — including gems
extracted from Ruby's stdlib, such as `cgi` and `logger` — so the
collection does not double-declare them. If `rigor triage` still prints
an `RBS::DuplicatedDeclarationError`, note it and continue, and report
it at <https://github.com/rigortype/rigor/issues> with the gem names the
error mentions.

### Path scope

Note the conventional source roots so Phase 4 can set `paths:`:

- Rails → `app`, `lib`.
- gem / library → `lib`.
- plain app → `lib`, or the directory holding the code.

`spec/` and `test/` are normally **excluded** from `paths:` — they
are checked differently and inflate the diagnostic count. `vendor/`
and `tmp/` are always excluded.

#### Path-sourced local gems (monorepo `gems/*`)

Check `Gemfile` (`path:`) and `Gemfile.lock`'s `PATH` section (`remote:`)
for local gems inside the repository outside `vendor/` (e.g. under
`gems/`). `paths:` requires concrete directory paths (it does not
expand globs such as `gems/*/lib`), so expand each detected gem's `lib/`
into a literal entry (e.g. `gems/my_gem/lib`). **Do not add them to
`paths:` by default**; offer them to the user as optional `paths:`
entries with the trade-off stated:

- **Benefit:** Rigor resolves classes and modules defined in those local
  gems instead of leaving callers unresolved.
- **Cost:** Widening `paths:` brings those files' own diagnostics into
  the report (or into the initial baseline).
- **Local `sig/` and RBS collection:** When `gems/<name>/lib` is in
  `paths:` (and in root `Gemfile.lock` `PATH`), Rigor skips
  `rbs_collection` for that gem automatically, and does **not**
  auto-load `gems/<name>/sig/`. If the user wants that `sig/` loaded,
  add it to `signature_paths:` **alongside** root `sig` (declaring
  `signature_paths:` replaces auto-detected `sig/`; see
  [`02-configure.md`](02-configure.md) § "Existing `sig/` directory").
  Do not add `gems/<name>/sig` to `signature_paths:` without
  `gems/<name>/lib` in `paths:` if the gem is also in `rbs_collection`,
  as both will load and collide.

Note the **test roots** too — every directory holding the project's
tests, not only the conventional one (`spec/`, `test/`, and any
extra suite such as `test/system` kept elsewhere or an
`integration/` tree). Phase 4 writes them to `test_paths:`.

## Phase 3 — Plugin selection

Propose a plugin set from the detected families. Present it to the
user as a list they can trim — do not silently enable everything.

| Family | Recommended plugins |
| --- | --- |
| Rails | `rigor-actionpack`, `rigor-activerecord`, `rigor-actionmailer`, `rigor-rails-routes`, `rigor-rails-i18n`, plus `rigor-activesupport-core-ext` (almost always needed — see below) |
| dry-rb | `rigor-dry-types`, `rigor-dry-struct`, and `rigor-dry-schema` / `rigor-dry-validation` when those gems are present |
| Sinatra | `rigor-sinatra` |
| RSpec | `rigor-rspec` — **only if `paths:` will include `spec/`**. The conventional scope (see "Path scope" above) excludes `spec/`, and a plugin whose rules only fire on spec files contributes nothing outside it. Skip it under the default scope; add it later if the project opts spec files into analysis. |
| Devise / Pundit / Sidekiq present | `rigor-devise` / `rigor-pundit` / `rigor-sidekiq` |
| Sorbet present | `rigor-sorbet` (ingests existing `sig` blocks / RBI as type sources) |
| plain Ruby | none required — the core analyzer covers it |

The current production-plugin catalogue is the authority for which
plugins exist and how each is named / installed:
<https://github.com/rigortype/rigor/blob/master/plugins/README.md>.
The set drifts as new plugins land — consult that page rather than
treating the table above as exhaustive.

### `rigor-activesupport-core-ext` — the common Rails gap

ActiveSupport monkey-patches the core classes (`3.days`,
`5.minutes`, `"x".squish`, `Time.current`, …). Without the
`rigor-activesupport-core-ext` bundle, every such call reports
`call.undefined-method` — on a real Rails app this is the single
largest diagnostic cluster (a measured Mastodon run: ~365 of 489
diagnostics were exactly this). Phase 6's `rigor triage` flags it as
hint `activesupport-core-ext`.

`rigor-activesupport-core-ext` is a **plugin** (an RBS-bundle plugin
— it contributes signatures, not diagnostics). Activate it like any
other: list it under `plugins:`. No `signature_paths:` wiring is
needed — the plugin ships its own `sig/`. Include it for any
Rails-family project.

## Output of this module

- A framework-family list.
- A proposed, user-trimmed plugin set.
- The `paths:` / `exclude:` scope for Phase 4.
- Whether an RBS collection already exists.

Carry these into Phase 4 ([`02-configure.md`](02-configure.md)).
