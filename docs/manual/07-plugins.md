# Using plugins

A plugin teaches Rigor about a framework, a gem, or an
application DSL that plain inference cannot see — Rails route
helpers, RSpec `let` bindings, dry-rb struct attributes, and
so on. This page is about *activating* plugins. Writing one is
covered by [`examples/`](../../examples/README.md) and the
[`rigor-plugin-author` skill](08-skills.md); reviewing and modernising
an existing plugin is [`rigor-plugin-review`](08-skills.md).

## Activating a plugin

List plugins under the `plugins:` key in your config file:

```yaml
plugins:
  - rigor-activerecord
  - rigor-rspec
  - rigor-rails-routes
```

Each name is a plugin that ships bundled inside the `rigortype`
gem — no separate installation is needed. Listing a plugin under
`plugins:` is enough to activate it. A plugin that needs
configuration takes the object form:

```yaml
plugins:
  - gem: rigor-activerecord
    config:
      schema_file: db/schema.rb
```

### Third-party plugin gems

A plugin gem that is **not** bundled inside `rigortype` must sit in the
same RubyGems/Bundler environment as `rigor`. In particular, `mise`'s
`gem:` backend (`mise use gem:rigortype`) gives each `gem:` tool its own
isolated `GEM_HOME`, so `rigor` cannot load a plugin gem installed
separately with `mise use gem:<plugin>`. Use the
[pinned bundle](01-installation.md#secondary--a-pinned-bundle)
(`.github/rigor/Gemfile`) to pin `rigortype` and your third-party plugin
gems together, and run Rigor with `BUNDLE_GEMFILE=.github/rigor/Gemfile
bundle exec rigor ...` (under `mise exec ruby@4.0 --` if your project
runs another Ruby).

## Available plugins

Rigor ships a catalogue of production plugins under
[`plugins/`](../../plugins/README.md). The set grows between
releases — consult that directory for the current list and
each plugin's options — but the families today are:

- **Rails** — `rigor-railties`, `rigor-activerecord`,
  `rigor-actionpack`, `rigor-rails-routes`, `rigor-rails-i18n`,
  `rigor-actionmailer`, `rigor-activejob`,
  `rigor-activestorage`, `rigor-actioncable`. Enumerate the ones
  you want under `plugins:` — `rigor-rails` is an unwired convenience
  meta-gem that `plugins:` rejects, not an umbrella entry that turns on
  the Rails set as a group
  ([ADR-96](../adr/96-plugin-target-gems.md) WD3 proposes one).
- **Testing** — `rigor-rspec`, `rigor-rspec-rails`,
  `rigor-minitest`, `rigor-shoulda-matchers`,
  `rigor-factorybot`.
- **dry-rb** — `rigor-dry-types`, `rigor-dry-schema`,
  `rigor-dry-struct`, `rigor-dry-validation`, `rigor-dry-monads`.
- **FFI** — `rigor-ffi` and sub-plugins (`rigor-ffi-rzmq`,
  `rigor-rbnacl`, `rigor-sassc`, `rigor-ethon`). For plugin authors,
  `rigor-ffi` provides the `ffi_binding_recognizer` class DSL on
  `Rigor::Plugin::Base` to recognize custom binding definitions.
- **Other ecosystems** — `rigor-sinatra`, `rigor-hanami`, `rigor-grape`,
  `rigor-devise`, `rigor-pundit`, `rigor-alba`,
  `rigor-active-model-serializers`, `rigor-typelizer`, `rigor-sidekiq`,
  `rigor-graphql`, `rigor-statesman`, `rigor-sorbet`, `rigor-mangrove`,
  `rigor-rbs-inline`, `rigor-typescript-utility-types`,
  `rigor-activesupport-core-ext`, `rigor-ac-library-rb`.

## `plugins/` versus `examples/`

[`plugins/`](../../plugins/README.md) holds production plugins
for real gems and frameworks — the ones you activate. The
[`examples/`](../../examples/README.md) tree holds *tutorial*
plugins over deliberately simplified DSLs; they are reading
material for plugin authors, not for activation in a real
project.

## Sandboxing

A plugin may want to read a file (a schema dump) or reach the
network. Those are gated by the `plugins_io:` config keys —
the network is `disabled` by default, and a plugin can read
only the paths you list. See
[Configuration](03-configuration.md). If a plugin's read falls
outside every configured path — a path spelled through a symlink
alias where the read roots hold the real path (macOS' `/tmp` is
one), or a genuinely out-of-tree file — Rigor surfaces a
`plugin_trust.read-refused` `:info` diagnostic naming the plugin,
the refused path and the nearest read root instead of failing
silently. Spell the path the way the diagnostic's read root spells
it, or add it under `plugins_io.allowed_paths:`.

### Isolation strategy

A few plugins call into their target library directly (for
example to ask ActiveSupport's real inflector how to pluralise a
class name). That call runs under an **isolation strategy**, set
with the `plugins_isolation:` configuration key or the
`RIGOR_PLUGIN_ISOLATION` environment variable:

| Value | Behaviour |
| --- | --- |
| `process` (default) | Run the call in a forked, crash-contained worker, so the target library's monkey-patches and any crash never contaminate Rigor. Falls back to `none` where `fork` is unavailable (Windows / JRuby). |
| `none` | Load the library into Rigor's own process and call it directly. |
| `ruby_box` | Run inside an experimental `Ruby::Box` sandbox. This needs the `RUBY_BOX=1` start flag, so the `rigor` launcher re-execs itself with it set when you select this strategy. It also needs a Ruby that fixes [Ruby Bug #22260](https://bugs.ruby-lang.org/issues/22260) (not backported to Ruby 4.0.x). The launcher checks for the fix first, and without it prints a warning and uses the configured strategy instead. The same check runs when `RUBY_BOX=1` is already in your environment: without the fix, the launcher prints a notice and restarts itself without `RUBY_BOX`, so the run completes but plugins are not boxed. The check result is cached per Ruby build under `$XDG_CACHE_HOME/rigor` (or `~/.cache/rigor`) and never expires, so if you rebuild a Ruby in place with the fix, delete `$XDG_CACHE_HOME/rigor/ruby-box-probe` (or `~/.cache/rigor/ruby-box-probe`). A check that times out is not cached, so it costs up to ten seconds on every run. **Environment variable only** — the configuration file is read long after Ruby has booted, so `plugins_isolation: ruby_box` is reported as a configuration error instead. |

The environment variable wins over `plugins_isolation:`, so you can
override a project's committed choice for one invocation. The legacy
`RIGOR_BOX` environment variable is a back-compat alias for
`RIGOR_PLUGIN_ISOLATION=ruby_box`. The default
(`process`) is the right choice for almost everyone; the variable
exists for the rare platform where forking is unavailable or
where you want stronger containment.
