# Installing Rigor

Rigor is a tool, not a library. Like a linter or a compiler, it analyses your project without joining its runtime. **Do not add it to your application's `Gemfile`** — doing so ties your project to Rigor's Ruby version and pulls Rigor's dependencies into your app's bundle. Install Rigor separately and point it at your project.

Rigor runs on Ruby 4.0, and from version 0.5.2 on Ruby 4.1 too, independent of the Ruby your code targets (`target_ruby:` in `.rigor.yml`). Rigor reads your source, `Gemfile.lock`, and gems' `.rbs` files as data and never loads your gems into its own process.

Already using Rigor? See [Upgrading Rigor](../UPGRADE.md).

> **Using an AI coding agent?** Hand it this prompt to install and configure Rigor for you:
>
> ```
> Install Rigor in this project by following the instructions at
> https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
> ```
>
> The agent detects your environment (`mise` / `asdf` / plain Ruby), installs the right tools, and hands off to `rigor-project-init` (see Path A of the [Rails quickstart](14-rails-quickstart.md)). The prompt is plain natural language and works in any language — ask your agent to walk through setup in your preferred language.

> **Only trying Rigor in VS Code?** When the [Rigor extension](../../editors/vscode/README.md) finds no `rigor`, it offers to install a managed copy into its own storage using a Ruby 4.0 on the machine (or `mise install ruby@4.0`). That install serves the editor only and is never used for a project that pins `rigortype`.

## Try it first

With [mise](https://mise.jdx.dev/) installed, run this in your project:

```sh
mise install ruby@4.0
MISE_RUBY_VERSION=4.0 mise x ruby@4.0 gem:rigortype@0.5.1 -- rigor check
```

Neither command alters your project's Ruby or mise config; `rigor check` writes its cache under `.rigor/`. `MISE_RUBY_VERSION=4.0` is needed on the first run so mise installs `rigortype` with Ruby 4.0 instead of the project's Ruby. Without mise, use [Nix](#nix) or the [container image](11-ci.md#container-image).

## Which setup to keep

| Your project | Pin Rigor with |
| --- | --- |
| Already runs Ruby 4.0, or 4.1 with Rigor 0.5.2 or later (or you are choosing one of them for it) | [a runtime version manager](#recommended--a-runtime-version-manager) |
| Runs any other Ruby | [a pinned bundle](#secondary--a-pinned-bundle) |
| A CI job or a container | [a pinned `gem install`](#simple-alternative--gem-install) or [the image](11-ci.md#container-image) |

Installing from RubyGems may compile native extensions for `prism` and `rbs`, so a C compiler and `make` are required.

## Recommended — a runtime version manager

Use this when your project already runs Ruby 4.0 (check what contributors and CI use first). Because a version manager keeps one Ruby selection per directory, on a Ruby 3.x project these commands would replace your app's Ruby — use [a pinned bundle](#secondary--a-pinned-bundle) there instead.

Do not commit a bare `gem:rigortype` line in `mise.toml` for a non-4.0 project: without Ruby 4.0 recorded alongside it, `mise install` fails for teammates and `mise prune` removes the Ruby 4.0 Rigor needs (see [Troubleshooting](13-troubleshooting.md#a-gemrigortype-pin-in-a-project-on-another-ruby)).

[`mise`](https://mise.jdx.dev/) installs Ruby 4.0 and Rigor together and pins them per project without touching `Gemfile`.

### New to mise?

After [installing mise](https://mise.jdx.dev/getting-started.html), run:

```sh
mise use ruby@4.0               # sets this directory's Ruby; skip if already 4.0
mise use --pin gem:rigortype
```

- **`mise use` is project-level.** It writes `mise.toml` in the current directory and installs the tools immediately.
- **Commit `mise.toml`.** `--pin` records an exact `rigortype` version (`"gem:rigortype" = "X.Y.Z"`) so contributors and CI resolve the same version; without `--pin`, mise writes `"latest"`.
- **Inline RBS comments need a newer `rbs`.** If your code has any (`# @rbs`, `#:`, `# @extrbs`), also run `mise exec ruby@4.0 -- gem install rbs`; see [the note below](#simple-alternative--gem-install).
- **Avoid `-g` for project tools.** `mise use -g` writes global config, records nothing in the repo, and `-g ruby@4.0` changes your default Ruby.

The gem is `rigortype`; the executable it installs is `rigor`. If your project's bundle lists `rbs`, `gem:rigortype`'s `rbs` on `PATH` can shadow it; see the [install guide's note on `rbs` shadowing](../install.md#case-a--mise-is-available-recommended).

### Putting `rigor` on your PATH

Wire mise into your environment using one of [mise's mechanisms](https://mise.jdx.dev/dev-tools/shims.html):

- **`mise activate`** — add `eval "$(mise activate zsh)"` (or bash/fish equivalent) to your shell rc so `cd` puts `rigor` on `PATH`. Best for interactive shells.
- **Shims** — add `~/.local/share/mise/shims` to `PATH` (or run `mise activate <shell> --shims`):

  ```sh
  export PATH="$HOME/.local/share/mise/shims:$PATH"
  ```

  Shims work where the `cd` hook never fires (GUI editors launching `rigor lsp`, scripts, some CI).

Until wired, run `mise exec gem:rigortype -- rigor`. See [Editor integration](09-editor-integration.md) for editor setup.

### Keeping Rigor up to date

- **`"gem:rigortype" = "latest"`**: run `mise upgrade gem:rigortype`.
- **An exact pin (`"X.Y.Z"`)**: `mise upgrade` and `mise outdated` will **not** move or report an exact pin. Use `--bump` to install the newest release and update `mise.toml`:

  ```sh
  mise upgrade --bump gem:rigortype
  ```

If you remove or replace the Ruby 4.0 that `gem:rigortype` was installed against, reinstall it:

```sh
mise install -f gem:rigortype
```

On a plain `gem install`, use `gem update rigortype`.

## asdf

`asdf` has no general-purpose gem backend, so use it to provide Ruby 4.0 alongside [a pinned bundle](#secondary--a-pinned-bundle):

```sh
asdf plugin add ruby        # once, if needed
asdf install ruby latest:4.0
ASDF_RUBY_VERSION=<version> BUNDLE_GEMFILE=.github/rigor/Gemfile bundle install
ASDF_RUBY_VERSION=<version> BUNDLE_GEMFILE=.github/rigor/Gemfile bundle exec rigor check
```

## Secondary — a pinned bundle

For projects running a Ruby other than 4.0, keep Rigor in a separate `Gemfile` at `.github/rigor/` (with its `Gemfile.lock`), selected via `BUNDLE_GEMFILE`. This keeps your application's dependency graph and Ruby version completely isolated from Rigor.

The VS Code extension discovers this setup (`pinned-bundle`, or `rigor.server.bundleGemfile` for another path) and never falls back to another Rigor while it is present. (`rigor doctor` does not recognise it yet: [#2751](https://github.com/rigortype/rigor/issues/2751).)

```ruby
# .github/rigor/Gemfile
source "https://rubygems.org"
ruby ">= 4.0.0", "< 4.2"
gem "rigortype", "~> 0.5"
```

Run each command under Ruby 4.0:

```sh
# with mise
mise install ruby@4.0
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle install
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle exec rigor check
# with rbenv
BUNDLE_GEMFILE=.github/rigor/Gemfile RBENV_VERSION=4.0.5 bundle exec rigor check
```

With mise, since no config file selects that Ruby 4.0, `mise prune` can remove it; re-run `mise install ruby@4.0` and `bundle install` if that happens. A `.ruby-version` inside `.github/rigor/` or a Bundler binstub will not select Ruby 4.0 because Rigor runs from the project root.

This pin serves both local runs and CI, works with Dependabot (see [Pinning Rigor's version](11-ci.md#pinning-rigors-version)), and is where third-party Rigor plugin gems go. Upgrade with `bundle update rigortype` under `BUNDLE_GEMFILE` and Ruby 4.0, then commit the lockfile.

### From the release's own lockfile

Each release from v0.5.0 on attaches a `Gemfile`, `Gemfile.lock` (with `CHECKSUMS`), and `SHA256SUMS` to its [GitHub release](https://github.com/rigortype/rigor/releases) for reproducible, checksum-verified installs:

```sh
v=X.Y.Z
base="https://github.com/rigortype/rigor/releases/download/v$v"
mkdir -p .github/rigor && cd .github/rigor
for f in Gemfile Gemfile.lock SHA256SUMS; do curl -fsSLO "$base/rigortype-$v.$f"; done
shasum -a 256 -c "rigortype-$v.SHA256SUMS"   # or sha256sum -c
mv "rigortype-$v.Gemfile" Gemfile
mv "rigortype-$v.Gemfile.lock" Gemfile.lock
rm "rigortype-$v.SHA256SUMS"
cd -
BUNDLE_GEMFILE=.github/rigor/Gemfile BUNDLE_FROZEN=true mise exec ruby@4.0 -- bundle install
```

Commit both files. Because this `Gemfile` pins `= X.Y.Z`, upgrade by repeating the steps with the next version (or let Dependabot update the pin).

## Simple alternative — gem install

In a disposable environment already on Ruby 4.0 (a CI job or container):

```sh
gem install rigortype -v 0.5.1
```

If your code has inline RBS comments (`# @rbs`, `#:`, `# @extrbs`), also run `gem install rbs`. Rigor reads them with the parser in `rbs` 4.1 or newer, and a Ruby that already bundles an older `rbs` keeps using it.

The gem is `rigortype`; the executable is `rigor`. Avoid this on development machines: it records nothing per project, and its `#!/usr/bin/env ruby` shebang fails in any directory whose `PATH` resolves a Ruby older than 4.0 (unlike mise's `gem:` backend, which binds each tool to its install-time Ruby).

## Nix

Rigor's flake exposes the executable with Ruby 4.0 in its closure:

```sh
# Run without installing:
nix run github:rigortype/rigor/v0.5.1#rigor -- check

# Or install into your profile:
nix profile install github:rigortype/rigor/v0.5.1
```

## Developing inside a container

Install Rigor on the **host OS** rather than inside a dev container to avoid filesystem and process boundary overhead. On Windows, where host-side Ruby 4.0 is harder to provide, installing inside the container is the better choice.

## Continuous integration

See [Running Rigor in CI](11-ci.md).
