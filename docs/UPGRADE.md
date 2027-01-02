# Upgrading Rigor: what to do

For people and AI agents who already use Rigor. This page holds only the current steps and habits;
removed ones stay in Git. To read an earlier edition, open `docs/UPGRADE.md` at that release's tag on
GitHub; the previous one is the [v0.5.1 edition](https://github.com/rigortype/rigor/blob/v0.5.1/docs/UPGRADE.md).

Skipping releases? An edition drops steps that earlier ones carried, so also read each edition after the
version you are on, and the **Upgrade note** entries for those versions. `rigor docs upgrade` prints the
edition of the Rigor you have installed; read a newer one on GitHub.

Agents: ask before you change global configuration, uninstall anything or change which Ruby a project
selects.

## Do this once: refresh what 0.5.2 changes

- **Effect snapshot.** If the project commits one for `rigor effects check`, that command now exits 1 on a
  snapshot an older version wrote, with no change to your code. Run `rigor effects update` through the pinned
  command, review the diff, and commit the new snapshot.
- **`Monitor` signatures, with rbs 4.4 or later only.** There `Monitor` is an alias, and Rigor skips a
  signature file that reopens it with `class Monitor` and names it in a warning. Only if you see that
  warning and every place that runs Rigor is on rbs 4.4 or later, write `class Thread::Monitor` instead. On an older rbs, such as the one Ruby 4.0 bundles, keep
  `class Monitor`: moving it would make correct calls report as undefined.
- **Message-mode baseline.** The text of `rbs.coverage.definition-build-failed` changed. If a
  `--match-mode=message` baseline holds an entry for it, run
  `rigor baseline regenerate --match-mode=message` through the pinned command and review the diff.
- **Non-UTF-8 files.** If an earlier `rigor sig-gen --write` wrote a literal for non-ASCII text from a file
  that is not UTF-8, remove that literal before you run it again.

## Do this once: check how the project gets Rigor

Look in the project's `Gemfile`, `mise.toml`, `.tool-versions`, CI workflows and `.github/rigor/`, and
run `which -a rigor`.

| What you find | What to do |
| --- | --- |
| `rigortype` in the application's `Gemfile` | Run `bundle remove rigortype` under the project's Ruby, so `Gemfile.lock` drops it too, then pin (below). |
| A `gem:rigortype` line, and the project's Ruby is not 4.0 or 4.1 | Delete the line and use a [pinned bundle](manual/01-installation.md#secondary--a-pinned-bundle). |
| Only a global install (`mise use -g`, `gem install` on your machine) | Pin per project, check that the pin works, then remove the global one. |
| `nix run` or `nix profile install` without a release tag | Name it: `nix run github:rigortype/rigor/v0.5.2#rigor -- check`. |
| CI runs `gem install rigortype` or uses an image tag without a version | Name the version: `gem install rigortype -v 0.5.2`. |
| `.github/rigor/Gemfile.lock`, or a pinned `gem:rigortype` in a project on Ruby 4.0 or 4.1 | Nothing to change. |

To pin with mise: on **Ruby 4.0**, `mise use --pin gem:rigortype@0.5.2`. On **Ruby 4.1**, pin rigortype **0.5.2 or later** only (`mise use --pin gem:rigortype@0.5.2`; 0.5.1 and earlier do not run on a 4.1 host). On any other Ruby, create the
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

Rigor's host Ruby is 4.0 with the current release, or 4.1 with rigortype 0.5.2 or later. The fenced commands below use **Ruby 4.0**; on 4.1, use `ruby@4.1` (or the matching `asdf` / `rbenv` version) and a gem pin at 0.5.2+.

With a pinned bundle, from the project root:

```sh
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle exec rigor check
```

On a new machine, or after `mise prune`, install first:

```sh
mise install ruby@4.0
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle install
```

In a project on **Ruby 4.0** pinned with mise, run `rigor check`; where mise is not activated, as in most
agent shells, run `mise exec -- rigor check`. On **Ruby 4.1**, run the same commands under `mise exec ruby@4.1 --` with a rigortype pin at 0.5.2 or later.

With asdf or rbenv on Ruby 4.0, write `ASDF_RUBY_VERSION=<a 4.0.x>` or `RBENV_VERSION=<a 4.0.x>` in place of
`mise exec ruby@4.0 --` in the fenced commands above, and install that Ruby with `asdf install ruby <a 4.0.x>`
or `rbenv install <a 4.0.x>` in place of `mise install ruby@4.0`. On Ruby 4.1, substitute `4.1.x` and `mise exec ruby@4.1 --`.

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

   With a mise pin on **Ruby 4.0**, replace `X.Y.Z` with the new version:

   ```sh
   mise use --pin gem:rigortype@X.Y.Z
   ```

   On **Ruby 4.1**, keep the pin at **0.5.2 or later** when you upgrade (`mise use --pin gem:rigortype@X.Y.Z`).

3. Change any version CI, an image tag or a Nix release tag names to match.
4. Run `rigor check` through the pinned command, and commit the pin with whatever the notes asked for.
