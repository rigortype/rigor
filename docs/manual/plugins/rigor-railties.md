# rigor-railties

User-facing reference for the Rails framework core plugin.
`rigor-railties` emits no diagnostics of its own and ships bundled in
`rigortype` — no separate install. It covers the part of Rails that
belongs to no single component gem: `Rails.logger`, `Rails.cache`,
`Rails.configuration`, `Rails.application`, `Rails.env`, `Rails.root`,
and credentials.

It does two things:

1. Types the four `Rails.` singleton readers (`Rails.logger`,
   `Rails.cache`, `Rails.configuration`, `Rails.application`).
2. Declares the Rails core effect vocabulary and the `rails`
   entry-point preset adopted by `effects.snapshot.reach:`.

Note that `rigor-railties` is distinct from
[`rigor-rails`](rigor-rails.md) — `rigor-rails` is a historical
convenience grouping name that `plugins:` does not activate, whereas
`rigor-railties` is a real plugin you list under `plugins:`.

## Activation

```yaml
plugins:
  - rigor-railties
  - rigor-activerecord
  - rigor-activejob
  - rigor-actionmailer
  - rigor-actionpack

effects: {}
```

Listing `rigor-railties` activates it with no `Gemfile.lock` gate.
The `Rails.` reader typing requires no extra configuration. The effect
contributions are active whenever `effects:` is enabled (they are
inert only when the project sets `effects: false`). See
[ADR-103](../../adr/103-effect-labels.md) for the effect model and
[plugin.md](../../internal-spec/plugin.md) § `Rigor::Plugin::Manifest` for
the manifest surface.

## The `Rails.` singleton readers

`Rails.logger`, `Rails.cache`, `Rails.configuration`, and
`Rails.application` each type to a **lenient nominal** — a real Rails
class name that Rigor ships no RBS for:

| Reader | Type |
| --- | --- |
| `Rails.logger` | `ActiveSupport::BroadcastLogger` |
| `Rails.cache` | `ActiveSupport::Cache::Store` |
| `Rails.configuration` | `Rails::Application::Configuration` |
| `Rails.application` | `Rails::Application` |

Making these nominals turns sites like `Rails.cache.fetch(...)` and
`Rails.application.config...` into concrete receivers (counted by
`rigor coverage --protection`) instead of `Dynamic[top]`.

Because Rigor ships no RBS for those four classes, `undefined-method`
and arity checks stay quiet on them — so `Rails.logger.tagged { }`,
`Rails.cache.delete_matched(/x/)`, and custom
`Rails.configuration.x.your_own_key` entries produce no false
positives. For the same reason, `Rails.logger` is intentionally not
typed as stdlib `::Logger`, whose RBS would flag `tagged`, `silence`,
`broadcast_to`, and `local_level=`.

The gate matches the literal `Rails` constant (bare or `::Rails`),
with no arguments and no block:

- Nested `Foo::Rails.logger`, a project's own `logger` method, and
  `Rails.logger("extra")` are left alone.
- If your project defines that specific reader (e.g. `def self.logger`
  on the `Rails` constant the call resolves to), your definition's
  type wins for that reader. Reopening `module Rails` without defining
  the reader, or defining `class Rails::HealthController`, does not
  disable the framework typing.

## Effects

Each row below keys on the receiver expression as written, because
`Rails.cache` and `Rails.logger` return whatever the app configured
and have no single fixed class:

| Call | Transport | Meaning |
| --- | --- | --- |
| `Rails.cache.read` / `fetch` / `exist?` / `read_multi` | `io` | `cache.read` |
| `Rails.cache.write` / `delete` / `increment` / `clear` / … | `io` | `cache.write` |
| `Rails.logger.*`, receiver-less `logger` inside a Rails class | `io` | `telemetry` |
| `Rails.error.report` / `handle` / `record` | `io` | `telemetry` |
| `Rails.env`, `Rails.root`, `Rails.configuration.*`, `Rails.application.config.*` | `reads-global` | `rails.config.read` |
| `Rails.application.credentials.*`, `secrets` | `io.files.read` + `reads-global` | `rails.credentials.read` |
| `Rails.application.reload_routes!`, `Rails.autoloaders.main.reload`, `establish_connection` | `writes-global` | — |

`Rails.env` is labelled `reads-global` because `Rails.env = "test"` is
mutated in real code and memoising it before boot finishes is a real
bug. Projects that want quiet judgments while keeping the record
accurate can tolerate the meaning labels:

```yaml
effects:
  tolerated: [telemetry, rails.config.read]
```

A block passed to `Rails.cache.fetch` joins the enclosing method's
effect summary by containment ([ADR-103](../../adr/103-effect-labels.md)
WD4), so effects inside the cache-miss path are reported on the caller.

## The `rails` entry-point preset

```yaml
effects:
  snapshot:
    reach: [rails]
```

`rails` expands to:

- `app/controllers/**/*.rb`
- `app/jobs/**/*.rb`
- `app/mailers/**/*.rb`
- `app/channels/**/*.rb`

Each component plugin also ships its own slice (`rails-controllers`,
`rails-jobs`, `rails-mailers`, `rails-channels`) if you want a single
layer's footprint rather than all four.

For an illustrative (non-default) layer-convention `effects.envelopes:`
stanza, see the plugin's in-tree
[README.md](../../../plugins/rigor-railties/README.md#illustrative-layer-conventions--documentation-never-enforced).

## Limitations

- **No diagnostics.** `rigor-railties` emits no findings of its own;
  `effect.envelope-exceeded` comes from the engine based on bounds
  your project writes under `effects.envelopes:`.
- **No ActiveSupport purity or clock.** `%a{pure}` annotations for
  `blank?` / `present?` / `try` and the rest of `core_ext`, as well as
  the clock, notification bus, and `ActiveSupport::CurrentAttributes`,
  belong to
  [`rigor-activesupport-core-ext`](rigor-activesupport-core-ext.md).
- **No view templates.** `render` keeps a `template-not-analysed` taint
  until templates become effect units.
