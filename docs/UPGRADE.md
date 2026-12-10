# Upgrading Rigor: what to do

For people and AI agents who already use Rigor. This page holds only the current steps and habits;
removed ones stay in Git. To read an earlier edition, open `docs/UPGRADE.md` at that release's tag on
GitHub. This is the first edition.

Skipping releases? An edition drops steps that earlier ones carried, so also read each edition after the
version you are on, and the **Upgrade note** entries for those versions. `rigor docs upgrade` prints the
edition of the Rigor you have installed; read a newer one on GitHub.

Agents: ask before you change global configuration, uninstall anything or change which Ruby a project
selects.

## Do this once: check how the project gets Rigor

Look in the project's `Gemfile`, `mise.toml`, `.tool-versions`, CI workflows and `.github/rigor/`, and
run `which -a rigor`.

| What you find | What to do |
| --- | --- |
| `rigortype` in the application's `Gemfile` | Run `bundle remove rigortype` under the project's Ruby, so `Gemfile.lock` drops it too, then pin (below). |
| A `gem:rigortype` line, and the project's Ruby is not 4.0 | Delete the line and use a [pinned bundle](manual/01-installation.md#secondary--a-pinned-bundle). |
| Only a global install (`mise use -g`, `gem install` on your machine) | Pin per project, check that the pin works, then remove the global one. |
| `nix run` or `nix profile install` without a release tag | Name it: `nix run github:rigortype/rigor/v0.5.0#rigor -- check`. |
| CI runs `gem install rigortype` or uses an image tag without a version | Name the version: `gem install rigortype -v 0.5.0`. |
| `.github/rigor/Gemfile.lock`, or a pinned `gem:rigortype` in a project on Ruby 4.0 | Nothing to change. |

To pin: in a project on Ruby 4.0 with mise, `mise use --pin gem:rigortype@0.5.0`; otherwise, create the
[pinned bundle](manual/01-installation.md#secondary--a-pinned-bundle).

## Change these habits

| Instead of | Do |
| --- | --- |
| Installing Rigor once for every project | Commit the version beside each project. Global installs are for CI jobs and containers. |
| `mise use ruby@4.0` in a project on another Ruby | Leave the project's Ruby alone and use the pinned bundle. |
| Typing `rigor` in a project with a pinned bundle | Run the command below from the project root. |
| Pointing an editor, MCP client, hook or script at a bare `rigor` | Point it at the project's pinned command. |
| Leaving the version unnamed (`latest`, a bare `gem install`) | Look up the version you want, record it, and move it in a commit. |

## Run Rigor

With a pinned bundle, from the project root:

```sh
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle exec rigor check
```

On a new machine, or after `mise prune`, install first:

```sh
mise install ruby@4.0
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle install
```

In a project on Ruby 4.0 pinned with mise, run `rigor check`; where mise is not activated, as in most
agent shells, run `mise exec -- rigor check`.

With asdf or rbenv, write `ASDF_RUBY_VERSION=<a 4.0.x>` or `RBENV_VERSION=<a 4.0.x>` in place of
`mise exec ruby@4.0 --` in the commands on this page, and install that Ruby with `asdf install ruby <a 4.0.x>`
or `rbenv install <a 4.0.x>` in place of `mise install ruby@4.0`.

## Upgrade the pinned version

1. Read the **Upgrade note** entries in the [changelog](../CHANGELOG.md)
   for every version you pass.
2. Move the pin. With a pinned bundle whose `Gemfile` you wrote yourself:

   ```sh
   BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle update rigortype
   ```

   With a pinned bundle installed
   [from a release's own lockfile](manual/01-installation.md#from-the-releases-own-lockfile)
   (its `Gemfile` pins `rigortype` with `= X.Y.Z`), `bundle update rigortype` does not move it.
   Repeat that section's commands with the new version instead: fetch the new release's `Gemfile`,
   `Gemfile.lock` and `SHA256SUMS`, check them, replace the two files and run `bundle install` with
   `BUNDLE_FROZEN=true`.

   With a mise pin in a project on Ruby 4.0, replace `X.Y.Z` with the new version:

   ```sh
   mise use --pin gem:rigortype@X.Y.Z
   ```

3. Change any version CI, an image tag or a Nix release tag names to match.
4. Run `rigor check` through the pinned command, and commit the pin with whatever the notes asked for.

## Moving to 0.5.0

After the pin moves, check the project for these:

| If the project has | Do |
| --- | --- |
| `%a{pure}` or `%a{rigor:v1:effect …}` in its signatures and no `effects:` block | Effects are now on by default, so those bounds are checked. Fix what `rigor check` reports, or write `effects: false` in `.rigor.yml` to keep them as documentation. |
| An effect label spelled the 0.4 way (`mutate.*`, `global.*`, `nondet*`, `io.fs*`, `io.net*`, …) in `.rigor.yml` or a signature | Rewrite each one as the `effect.unknown-label` diagnostic names it, including envelopes `rigor sig-gen --effect-envelopes` wrote (often `…, mutate.local`: drop `mutate.local`). Then run `rigor effects update` once if the project commits `.rigor-effects.yml`. |
| Inline RBS read by `rigor-rbs-inline`, with grammar only the `rbs-inline` gem reads (`@rbs generic`, `@rbs!`, `@rbs inherits`, …) | Look for `source-rbs-annotation-not-honoured` notices, and to keep the gem's reading, keep the gem in the bundle and set `reader: rbs-inline` (`plugins: [{ gem: rigor-rbs-inline, config: { reader: rbs-inline } }]`). |
| `rigor plugin list`, `path`, `print` or `root` in a script | Use `rigor plugin --list`, `--path <name>`, `rigor plugin <name>` and `--root`. |
| A `# rigor:disable` on a value taken from `Array#pop` | Remove it when `rigor check` reports it as `suppression.unused`. |
