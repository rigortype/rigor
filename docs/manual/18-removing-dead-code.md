# Removing dead code with `rigor unused`

`rigor unused` turns "which of these classes is dead?" into a finite review
queue. For flags and output details see
[CLI reference](02-cli-reference.md#rigor-unused); for AI agents, the bundled
[`rigor-unused-adjudicate`](08-skills.md) skill walks through this workflow.

**Prerequisites:** a working `rigor check` setup with `paths:` and framework
plugins enabled ([Configuration](03-configuration.md),
[Using plugins](07-plugins.md)). Framework plugins are essential — without
`rigor-rails-routes`, for example, most controllers appear dead.

## What it can and cannot tell you

`rigor unused` answers one question: **which project classes and modules does no
reachable code name?** Because live code is often reached dynamically (routes,
views, naming conventions), most candidates will still be live. The output is a
**review queue**, not a deletion list ([ADR-102][adr-102]).

Three limits to keep in mind:

- **Naming is not calling.** A class named once whose methods are all dead
  counts as reachable; unused *methods* are not reported.
- **It under-reports.** Over-claiming root sources hide dead code silently (see
  [Running it as a campaign](#running-it-as-a-campaign)).
- **Value constants and reopened core/gem classes are omitted.** `TIMEOUT = 30`
  does not resolve across files, and reopening `String` is not a project-owned
  declaration.

## The first run

```sh
rigor unused
```

It analyses the whole project every time (there is no incremental mode, because
partial reachability is unsound). Budget roughly the time of a full `rigor check`.

```
Reachability
  declared (project-owned): 1497
  roots:                    428 (312 from plugins, 3 matched no declaration)
  reachable:                1417
  candidates:               45
  reachable only from tests: 164
  cannot decide:            25
  namespace-only (excluded): 10
```

`reachable`, `candidates`, `cannot decide`, and `namespace-only` partition
`declared` (summing to 1497). **`reachable only from tests` is a subset of
`reachable`**, not a fifth bucket.

Read `roots` first. Roots are declarations reached from outside your code
(entry points, routes, framework conventions). If `(… from plugins, …)` is
missing on a framework app, plugins are not supplying roots and everything below
is inflated.

## Getting the number down

### Roots are the lever

- **Framework plugins** supply most roots (`rigor-rails-routes` reads
  `config/routes.rb` and `draw(:admin)` files; `rigor-pundit` publishes
  authorized policies). Mounted engines and Devise/Doorkeeper controller
  remappings are not covered and still appear as candidates.
- **Explicit entry points** cover anything plugins miss:

  ```sh
  rigor unused --entry-point='lib/cli.rb' --entry-point='lib/workers/**/*.rb'
  ```

  Repeatable; globs match declaration paths relative to the project root and
  working directory.
- **File-level references** outside `paths:` (initializers, `.rake` tasks,
  `Rakefile`, `config.ru`, shebang scripts) automatically root what they name,
  because references are harvested from the whole project while declarations
  come only from `paths:`.

### Widening `paths:` is not the lever

Because references are already harvested project-wide, adding directories like
`config/` to `paths:` adds declarations to explain without adding references,
barely moving the candidate count. Type-check `config/` if you want it checked,
not to shrink this list.

## Working the list

Work the four sections in this order:

| Section | What it means | What to do |
| --- | --- | --- |
| **Reachable only from test code** | Live test, no visible production caller | Work these first |
| **Candidates** | Nothing reachable names it | Adjudicate — most are still live |
| **Cannot decide** | Something can name it at runtime | Read the reason; do not delete |
| **Namespace-only** | Module wrapping production-reachable code | Excluded; count only |

### Test-only rows first

A class with passing specs and no production caller is either dead or reached
by a mechanism worth documenting, and the spec file settles which.

"Test code" is decided by path relative to the `.rigor.yml` directory (or
working directory): `spec/`, `test/`, `*_spec.rb`, `*_test.rb`, and root `qa/`,
`e2e/`, `features/`. Tooling directories (`rubocop/`, `keeps/`, `tooling/`,
`scripts/`) count as production so classes they use stay rooted.

### Candidates: sort by how conventional the class is

```
Candidates — nothing reachable references these (45)
    1  Api::V1::Timelines::TopicController   app/controllers/api/v1/timelines/topic_controller.rb:3
```

Subclasses keep their base class reachable (`class Sub < Base`), so a base and
its unused subclasses appear together; if a subclass moves to **Cannot decide**,
its base moves too. References from outside `paths:` (`config/application.rb`,
initializers, `spec/support`) or reopened gem classes keep named targets live,
whereas local stubs (like a migration's `class LegacyThing < ActiveRecord::Base`)
only name themselves.

Most candidate false positives fall into six recurring shapes:

- **Framework naming conventions** — controller helpers (`include_all_helpers`
  defaults to true, keeping all `app/helpers/*Helper` live), `ActiveSupport::Concern`
  `ClassMethods`, decorators (`app/decorators`), join models, custom validators
  (`DateValidator`), or Rails generators.
- **String names in configuration** — recurring-job schedules (`config/recurring.yml`,
  `config/schedule.yml`, `sidekiq.yml`) or YAML settings. Confirm the schedule
  file is actually loaded (e.g. via `Procfile`).
- **Called from a view** — `app/views/**/*.erb` is not analysed for constant
  references; grep views before trusting any helper row.
- **Self-registering classes** — classes calling a registration DSL (`register :thing`)
  in their body.
- **Published extension points** — base classes subclassed outside the repo.
- **Unused scaffolding** — `rails new` files like `ApplicationCable::Channel`
  when the feature is unused. Decide about the feature itself.

### Cannot decide: read the reason, do not delete

Rows here were demoted from `candidates` or `reachable only from test code`
because runtime dispatch or data files can name them:

```
  1  Handlers::Alpha                     lib/handlers.rb:2
       constantize on an interpolated string (lib/dispatch.rb:14)
```

Rows demoted from test-only (e.g. a class referenced in specs and named in
`config/recurring.yml`) stay here because configuration may drive them in
production.

How Rigor resolves dynamic constant lookups:

- **Literal names** (`"Foo".constantize`, `const_get("Handler")`) count as
  ordinary references.
- **Prefixed or namespaced interpolation** (`"Foo::#{key}".constantize`,
  `"V#{version}"`, including via a local variable) demotes matching names under
  that prefix/namespace. `const_get` searches the receiver, its superclasses/mixins,
  and top level (unless passed `false`).
- **Implicit/`self` receivers** inside methods or class-body blocks also search
  known subclasses and includers/extenders/prependers (`class D < Base`,
  `K = Class.new(Base)`, `include`/`prepend`/`extend`, `K.class_eval`, etc.), as
  do `Other.instance_eval` / `class_eval` / `module_eval` blocks. Unnameable
  receivers (`k.class_eval`, `[Foo].each { |k| k.include(...) }`) fall back to
  keeping the name wherever declared without widening module lookups.
- **Unprefixed computed `const_get`** (`Exporters.const_get(name)`, or via
  `send`/`public_send`/`__send__`) demotes everything under the receiver and its
  ancestors/descendants, but **not** top-level classes (and nothing on `Object`
  or computed `constantize`). Constant aliases (`E = Exporters`) are followed;
  `.method(:const_get).call` is not.
- **Data/template files** (`.yml`, `.json`, templates) naming a class as a
  string demote the same way — neither proof of use nor grounds to delete.

## Before you delete

Confirm each step for a candidate:

1. **Search for unmatched spellings** — grep the snake_cased autoload path
   (`admin/reports_controller`), demodulized leaf, interpolated fragments, and
   views (not the FQN, which is already absent).
2. **Rule out conventions** (the six shapes above).
3. **Check external callers** for gems, libraries, or public APIs.
4. **Check real git history** — newly added classes may be unwired work; ignore
   shallow clones or bot dependency-bump dates.
5. **Delete its tests with it.**

Distinguish **empty** modules (e.g. generator residue included everywhere with
no methods) from dead code when presenting a deletion.

### Making the case to someone else

Include the candidate row and declaration site, your unmatched-spelling search
results, and the last substantive commit date. State openly that the report
mostly surfaces false positives and also under-reports.

## Running it as a campaign

**Re-run after configuring, not after deleting.** Adding root sources moves the
list far more than deleting classes.

**Watch `matched no declaration`:**

```
  roots:  428 (312 from plugins, 3 matched no declaration)
```

A few (like `Rails::HealthController`) are normal. Watch the trend: **an
over-claiming root source silently hides dead code**, whereas under-supply only
adds review rows.

**Expect drift in one direction.** If candidates climb over months without new
dead code, suspect a plugin stopped loading. Track trends by saving
`--format json` or the summary line (there is no baseline file).

### If your project ships generated RBS

`sig/` files both declare and reference; only references count (`class Talk <
ApplicationRecord` references `ApplicationRecord`, not `Talk`). On older
releases where `sig/` self-rooted declarations, clearing `signature_paths:`
revealed the hidden rows.

## Automating it

**Do not gate builds on `rigor unused`.** It exits `0` whatever it finds (and non-zero
only on a usage error like `--incremental` or an invalid configuration such as an
unsupported `target_ruby`), because count spikes usually mean a plugin stopped
loading. Run it as a scheduled **reporting** job and review the JSON trend.

[adr-102]: ../adr/102-unused-code-reachability-report.md
