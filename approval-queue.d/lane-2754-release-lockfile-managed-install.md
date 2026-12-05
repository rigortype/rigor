# The managed Rigor verifies the release lockfile, fails closed only on a checksum mismatch, and keeps the Bundler it found

- **PR:** [#3725](https://github.com/rigortype/rigor/pull/3725)
- **Issue:** [#2754](https://github.com/rigortype/rigor/issues/2754)
- **Class:** open-choice
- **Precedent:** [#2745](https://github.com/rigortype/rigor/pull/2745)
- **Decided:** 2026-12-05

## Background

Each release now carries a lockfile (see the companion entry). The VS Code extension's managed install therefore has to decide how far to trust a downloaded `Gemfile` and lockfile. It also has to decide what to do when a release has none, has bad ones, or has ones that pass every check but still fail to install frozen. The maintainer's direction for the lane was never to fail closed in a way that breaks users on older versions. No release before v0.5.0 has a lockfile.

## Options and trade-offs

- **The Gemfile is Ruby, and Bundler evaluates it.**
  - Option one: write the extension's own Gemfile and fetch only the lockfile. Bundler's frozen check then needs that Gemfile to match the release's exactly, `ruby` line included, which ties the extension to every release's `required_ruby_version`.
  - Option two: take the release's Gemfile once every line matches a fixed grammar: comments, `source "https://rubygems.org"`, one `ruby` line of quoted requirements, and `gem "rigortype", "= X.Y.Z"`. Then nothing else in it runs.
- **Checks.** The minimum is that the lockfile pins the requested version. The fuller set costs a few lines and catches a mis-published or truncated file:
  - that version as the only dependency;
  - `https://rubygems.org/` as the only source;
  - a SHA256 for every locked gem;
  - a matching `SHA256SUMS`.

  `SHA256SUMS` comes from the same release, so it does not authenticate the files.
- **A release with no lockfile, or GitHub unreachable.** Failing would break every current release and every offline install. Falling back to today's resolve-at-install-time keeps them working, and a log line can say the install is not reproducible.
- **Files that exist but fail a check.** Failing closed protects nothing that an attacker couldn't also get by deleting the files, and it strands every user of a mis-published release. Falling back loses reproducibility for that version, and a warning makes it visible.
- **A frozen install that fails, though the files pass every check.** This happens when a locked gem is yanked or removed from rubygems.org, or when the user's Ruby, platform or Bundler refuses the lockfile.
  - Failing strands that rigortype version for every user, permanently. Review round 1 found this in the first version of this PR.
  - Falling back for every failure would undo Bundler's checksum refusal. That refusal (`Bundler found mismatched checksums`) is the one frozen failure that is a security signal.
  - Falling back for every failure except that one keeps the signal and strands nothing. A failure that the unlocked install would hit too, such as a network, TLS or compiler error, costs one more attempt before it is reported.
- **Bundler's version.** A lockfile's `BUNDLED WITH` makes Bundler download that version and restart with it whenever the running one differs; this was measured. `BUNDLE_VERSION=system` keeps the Bundler that the Ruby probe found, which is the one the manifest records, and downloads nothing outside the lockfile's checksums.

## Decision

The extension runs the release's Gemfile through the fixed grammar. It checks the lockfile for the version, the single source and a SHA256 per gem, and checks both files against `SHA256SUMS`. When everything passes, it installs with `BUNDLE_FROZEN=true`.

- **Missing** (a 404, or GitHub unreachable): today's install, with a log line saying it is not reproducible.
- **Mismatch** (present but failing a check): the same fallback, plus a warning asking for a report.
- **A frozen install that fails with Bundler's checksum refusal**: the install fails with a hint that names it, and there is no fallback.
- **A frozen install that fails any other way**: a warning, the lockfile and the attempt's gems are removed, and the install starts again from the one-line Gemfile.
- `BUNDLE_VERSION=system` is set for every managed install and server. It changes nothing for an install made before this change, whose lockfile was written by the Bundler that runs it.

This follows #2745's isolation rules: explicit Bundler settings, the clean environment, and no install without the user's click. The fallbacks follow the lane's direction.

## To undo

- **To fail closed on a mismatch:** have `stageInstall` stop the install on the `mismatch` kind that `fetchReleaseLock` already returns, instead of falling back.
- **To fail closed on every frozen failure:** drop the `unfreeze` retry in `buildInto`. That brings back the stranding described above.
- **To drop the grammar:** replace `gemfileProblems` and write the extension's own Gemfile, matching the release template with its `ruby` line.
- **To let Bundler switch versions:** remove `BUNDLE_VERSION` from `bundleEnv`.

None of these changes what is stored for installs made so far.
