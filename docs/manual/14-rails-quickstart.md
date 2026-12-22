# Rigor for Rails — step-by-step setup with mise

This walkthrough takes a Rails project from zero to a first `rigor check` run
using [`mise`](https://mise.jdx.dev/) to install Rigor alongside Ruby 4.0 without
touching your project's `Gemfile`.

| | Approach | Best for |
| --- | --- | --- |
| **A** | [The `rigor-project-init` skill](#path-a--the-rigor-project-init-skill-recommended) | Most projects — detects your stack, proposes plugins, and writes the config. |
| **B** | [Manual step-by-step](#path-b--manual-step-by-step) | Explicit control over each decision. |

**If you are unsure, follow Path A.**

---

## Before you start

You need an existing Rails project and `mise` installed and activated in your
shell (`eval "$(mise activate zsh)"`). For `asdf`, plain `gem install`, or
putting `rigor` on your `PATH`, see [Installing Rigor](01-installation.md).

---

## Step 1 — Install Ruby 4.0 and Rigor (common to both paths)

> **Using an AI agent?** Point it at the machine-readable install guide:
>
> ```
> Install Rigor in this project by following the instructions at
> https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
> ```
>
> For ready-made prompts in 16 languages, see
> [Installing Rigor § Set up in your language](01-installation.md#set-up-in-your-language).

Check which Ruby your app selects (`.ruby-version`, `.tool-versions`,
`mise.toml`, or `Gemfile`). Most Rails apps run Ruby 3.x; do **not** run
`mise use ruby@4.0` there, as it would replace the app's Ruby. Instead, commit
[a pinned bundle](01-installation.md#secondary--a-pinned-bundle) and prefix
every `rigor` command below with
`BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle exec rigor`.

To try Rigor before committing anything:

```sh
mise install ruby@4.0
MISE_RUBY_VERSION=4.0 mise x ruby@4.0 gem:rigortype@0.5.1 -- rigor check
```

If your app already runs Ruby 4.0, run in the project root:

```sh
mise use ruby@4.0               # skip if the project already selects 4.0
mise use --pin gem:rigortype
rigor --version
```

If your Rails project uses Steep or `rbs_rails`, see the
[install guide's note on `rbs` shadowing](../install.md#case-a--mise-is-available-recommended)
before running `bundle exec rbs`.

All plugins ship **bundled inside `rigortype`** and are inactive until enabled
in `.rigor.dist.yml`.

---

## Path A — the rigor-project-init skill (recommended)

The `rigor-project-init` skill works in any AI coding agent that can read files
and run shell commands. It detects your stack from `Gemfile.lock`, helps choose
an adoption mode and plugins, writes `.rigor.dist.yml`, runs `rigor sig-gen --write`
and `rigor triage`, generates `.rigor-baseline.yml` (in acknowledge mode), and
surfaces likely bugs.

Ask your agent:

> "Set up Rigor in this project." (or explicitly: "Run `rigor skill rigor-project-init` and follow the instructions it prints.")

For how bundled skills work and other skill commands (`rigor skill --list`,
`rigor skill --path`), see [Provided skills](08-skills.md).

---

## Path B — manual step-by-step

### Step 2 — Choose an adoption mode

| Mode | When | What happens |
| --- | --- | --- |
| **Acknowledge** | Recommended for every project, new ones included | Record today's diagnostics in a baseline; surface only new ones on each PR. |
| **Strict** | Opt-in, for users fluent in type theory and RBS | Zero outstanding diagnostics; no baseline. |

Start with **acknowledge** even on a new project: Rigor's inference still has
gaps, so clearing to zero means fixing signatures rather than code. In
`.rigor.dist.yml`, acknowledge mode uses the default `balanced` profile (omit
`severity_profile:`) or `lenient` when initial diagnostics exceed ~100; strict
mode uses `severity_profile: strict`.

### Step 3 — Write .rigor.dist.yml

Commit `.rigor.dist.yml` for shared config and gitignore `.rigor.yml` for local
overrides (`.rigor.yml` takes precedence):

```yaml
# .rigor.dist.yml — Rigor configuration (committed; shared).

target_ruby: "3.3"   # the Ruby version your Rails app targets

paths:
  - app
  - lib

exclude:
  - "vendor/**"
  - "tmp/**"

plugins:
  # Rails core
  - rigor-activerecord
  - rigor-actionpack
  - rigor-rails-routes
  - rigor-rails-i18n
  - rigor-actionmailer
  - rigor-activejob
  # Optional — ActiveSupport core_ext RBS is auto-applied when activesupport
  # is in Gemfile.lock (ADR-72); add this only for the fuller surface.
  - rigor-activesupport-core-ext
  # Testing — keep the ones that match your project
  - rigor-rspec
  - rigor-factorybot

# severity_profile: lenient   # only for >100 initial diagnostics; "strict" for strict mode

# baseline: .rigor-baseline.yml   # uncomment after Step 6 (acknowledge mode only)
```

Adjust `target_ruby:` to match your app and trim `plugins:` to what you use.

> **ActiveSupport core_ext is covered automatically.** When `activesupport` is
> in `Gemfile.lock` without shipped RBS, Rigor auto-loads a bundled core-ext RBS
> overlay ([ADR-72](../adr/72-gemfile-lock-gated-rbs-overlays.md)) so calls like
> `3.days`, `"x".squish`, and `Time.current` resolve with zero config. Add
> `rigor-activesupport-core-ext` only if you want the fuller opt-in surface.

Other stack plugins to consider:

| Plugin | When |
| --- | --- |
| `rigor-activestorage` | `has_one_attached` / `has_many_attached` |
| `rigor-actioncable` | ActionCable channels |
| `rigor-devise` | Devise authentication |
| `rigor-pundit` | Pundit policies |
| `rigor-sidekiq` | Sidekiq workers |
| `rigor-rspec-rails` | RSpec HTTP status matchers |
| `rigor-shoulda-matchers` | shoulda-matchers |
| `rigor-minitest` | Minitest / Test::Unit |

See [`plugins/README.md`](../../plugins/README.md) for the full catalogue. Add
`.rigor/` to `.gitignore`.

### Step 4 — First run and triage

```sh
rigor check
rigor triage
```

A large initial diagnostic count is normal. `rigor triage` groups findings by
rule ID, highlights per-file hotspots, and explains common clusters (such as
gems lacking RBS where `rbs collection install` helps). Address genuine bugs
first, then baseline remaining clusters.

> **Rails route diagnostics.** `rigor-rails-routes` does not execute Ruby, so
> routes inside `concern :name do ... end` blocks or generated by macros like
> `devise_for :users` can produce `unknown-helper` false positives. In
> acknowledge mode, record them in the baseline.

### Step 5 — Generate a baseline (acknowledge mode)

*Skip this step in strict mode.* Settle `severity_profile:` first, then run:

```sh
rigor baseline generate
```

Uncomment `baseline: .rigor-baseline.yml` in `.rigor.dist.yml`. Subsequent
`rigor check` runs will exit clean on existing code and surface only new
diagnostics. See [Baselines](06-baseline.md).

### Step 6 — Commit

```sh
git add mise.toml .rigor.dist.yml .gitignore
git add .rigor-baseline.yml   # if generated in Step 5
git commit -m "Add Rigor type checker"
```

`mise.toml` pins Ruby 4.0 and Rigor's version for contributors without
modifying your project's `Gemfile`.

---

## What's next

- **CI** — [Running Rigor in CI](11-ci.md)
- **Editor** — [Editor integration](09-editor-integration.md)
- **Reducing the baseline** — [Baselines](06-baseline.md) (`rigor-baseline-reduce` skill)
- **Plugins** — [Using plugins](07-plugins.md) and [`plugins/`](../../plugins/README.md)
