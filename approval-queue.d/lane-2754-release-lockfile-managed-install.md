# The managed Rigor verifies the release lockfile, falls back when it is missing or does not verify, and keeps the Ruby's own Bundler

- **PR:** [#3725](https://github.com/rigortype/rigor/pull/3725)
- **Issue:** [#2754](https://github.com/rigortype/rigor/issues/2754)
- **Class:** open-choice
- **Precedent:** [#2745](https://github.com/rigortype/rigor/pull/2745)
- **Decided:** 2026-12-05

## Background

With a lockfile on each release (the companion entry), the VS Code extension's managed install has to decide how much to trust a downloaded `Gemfile` and lockfile, and what to do when a release has none or has bad ones. The maintainer's direction for the lane was to never fail closed in a way that breaks users on older versions. Every release before v0.5.0 has no lockfile.

## Options and trade-offs

- **The Gemfile is Ruby**, and Bundler evaluates it. One option is to write the extension's own Gemfile and fetch only the lockfile. Bundler's frozen check then needs that Gemfile to match the release's exactly, `ruby` line included, which couples the extension to every release's `required_ruby_version`. The other is to take the release's Gemfile once every line matches a fixed grammar: comments, `source "https://rubygems.org"`, one `ruby` line of quoted requirements, and `gem "rigortype", "= X.Y.Z"`. Then nothing else in it runs.
- **Checks.** At minimum, the lockfile must pin the requested version. Also requiring that version as the only dependency, `https://rubygems.org/` as the only source, a SHA256 for every locked gem, and a matching `SHA256SUMS` costs a few lines and catches a mis-published or truncated file. `SHA256SUMS` comes from the same release, so it does not authenticate the files.
- **A release with no lockfile, or GitHub unreachable.** Failing would break every current release and every offline install. Falling back to today's resolve-at-install-time keeps them working, and a log line can say the install is not reproducible.
- **Files that exist but fail a check.** Failing closed protects nothing an attacker could not also get by deleting the files, and it would strand every user of a mis-published release. Falling back loses reproducibility for that version, and a warning makes it visible.
- **A frozen install that fails.** Falling back again would undo Bundler's checksum refusal, the one failure that is a security signal. Reporting the failure like any other keeps that refusal, with a hint naming it.
- **Bundler's version.** A lockfile's `BUNDLED WITH` makes Bundler download that version and restart with it whenever the running one differs; this was measured. `BUNDLE_VERSION=system` keeps the Ruby's own Bundler, which is the one the manifest records, and downloads nothing outside the lockfile's checksums.

## Decision

The extension takes the release's Gemfile through the fixed grammar and checks the lockfile, the version, the single source, a SHA256 per gem and the `SHA256SUMS`. When everything passes, it installs with `BUNDLE_FROZEN=true`.

- **Missing** (a 404, or GitHub unreachable): today's install, with a log line saying it is not reproducible.
- **Mismatch** (present but failing a check): the same fallback, plus a warning asking for a report.
- **A failing frozen install**: reported with no fallback, and Bundler's checksum refusal gets its own hint.
- `BUNDLE_VERSION=system` is set for every managed install and server. It changes nothing for an install made before this change, whose lockfile was written by the Bundler that runs it.

This follows #2745's isolation rules: explicit Bundler settings, the clean environment, and no install without the user's click. The fallback follows the lane's direction.

## To undo

To fail closed on a mismatch, have `stageInstall` stop the install on the `mismatch` kind `fetchReleaseLock` already returns, instead of falling back. To drop the grammar and write the extension's own Gemfile, replace `gemfileProblems` and write a Gemfile matching the release template, `ruby` line included. To let Bundler switch versions, remove `BUNDLE_VERSION` from `bundleEnv`. None of these changes what is stored for installs made so far.
