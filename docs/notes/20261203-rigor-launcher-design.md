# The `rigor` launcher — design direction for #3632

Date: 2026-12-03.

Status: **design draft**, taken against Rigor 0.4.9. The maintainer chose the three points under
"Decided"; everything else is a proposal that no ADR has ratified yet. ADR-27 still binds.

Grounding: [ADR-27](../adr/27-tool-distribution-model.md),
[ADR-95](../adr/95-homebrew-tap-deferral.md),
[the install-channel evaluation](20260717-install-channel-evaluation.md), and two independent design
consults run on 2026-12-03 (Claude Opus 5.5 and Claude Fable 5.2).

## Problem

Running Rigor takes three jobs: pin a version beside the project, provide the Ruby that version needs,
and launch it without either side's environment leaking into the other. No command-line channel does all
three for a project on a Ruby other than Rigor's, so the user composes them by hand
([#3632](https://github.com/rigortype/rigor/issues/3632)). ADR-27 WD2 holds only for a project that
already runs Rigor's Ruby.

## Decided (maintainer, 2026-12-03)

1. The launcher is a **single Ruby file behind a POSIX `sh` preamble**, not a native binary.
2. It is placed **both** in the project (committed `bin/rigor`) and per user (trials, and repositories
   where the user may not commit). A project pin always wins.
3. Ruby provisioning is **staged up to download**: stage 1 finds a local Ruby 4.x and otherwise explains
   how to get one; stage 2 downloads a prebuilt Ruby and verifies it.

The alternative, a self-contained archive with Ruby inside (the Fable consult's recommendation), was not
chosen. #926 stays the place to evaluate it, and stage 2 may consume its result.

## Proposed behaviour

| Step | Behaviour |
| --- | --- |
| Preamble | Save `RUBYOPT` / `RUBYLIB`, unset them, pick a bootstrap Ruby, run the Ruby part. |
| Find the pin | Walk up from the working directory to `.github/rigor/Gemfile.lock`. `RIGOR_VERSION` overrides. With no pin, use a per-user default and say so on stderr. |
| Find Ruby | Take the requirement from the pinned `rigortype`, prefer the lock's `RUBY VERSION` minor. Read manager install directories; never run a version manager. |
| Install | `bundle install`, frozen, into a per-user store keyed by the lockfile digest. Nothing is written into the project. |
| Launch | Exec Ruby by absolute path with `GEM_HOME`, `GEM_PATH` and `BUNDLE_*` scrubbed (mirrors and credentials kept). Do not prepend Rigor's Ruby to `PATH`. Keep the original values for child processes. |
| Child processes | Rigor restores the original environment when it runs the project's own commands (`Protection::TestSuiteOracle` is the one such site found). |
| Pinning | Only an explicit `rigor pin [VERSION]` writes the Gemfile and lockfile. |
| Editors | `rigor runtime resolve --json`, answered by the launcher; the VS Code extension gains a kind for it. This moves ADR-27 WD10's `rigor runtime` helper outside the gem. |

The launcher's source ships inside `rigortype`, so its upkeep follows our release cadence (ADR-95's
criterion). A committed copy can still go stale; `rigor doctor` should report that.

## Measured on 2026-12-03 (macOS, arm64)

- `/usr/bin/ruby` is 2.6.10.
- A plain Ruby script run with `RUBYOPT=-rbundler/setup` in a directory with an unsatisfiable `Gemfile`
  fails with `Bundler::GemNotFound` before its first line. Hence the preamble.
- A prototype preamble (`#!/bin/sh`, `unset RUBYOPT RUBYLIB`, `exec ruby --disable-gems -x "$0" "$@"`,
  then `#!ruby`) ran under the same hostile `RUBYOPT`, kept an argument containing a space, and passed
  the saved value through.
- `/usr/bin/ruby file` and `/usr/bin/ruby -x file` ran the Ruby part without running the preamble, so
  `RUBYOPT` protection does not apply on that path. Windows is not measured.
- `Bundler.with_unbundled_env` keeps `GEM_HOME` (checked on Ruby 4.0.5).

## Measured on 2026-12-04: pinning with `mise` alone

mise 2026.10.9, macOS arm64, rigortype 0.4.9, a project on `ruby = "3.3"`. The maintainer ran probe
scripts in three rounds on throwaway mise data, config, state and cache directories, starting from
an empty environment plus `MISE_YES=1`, `MISE_RUBY_COMPILE=false` and, from the second round,
`MISE_FETCH_REMOTE_VERSIONS_TIMEOUT=30s`.

The Rubies mise installs run `mise reshim` after every `gem install`, and `mise` was not on `PATH`
in the first two rounds, so no install on Ruby 4.0 could finish there. The `install_env`, two-Ruby
and task-level rows come from those rounds; each failed earlier, on `required_ruby_version`. Every
other row comes from the third round, with `mise` on `PATH`. In mise's v2026.10.9 source the gem
backend takes its Ruby from the configuration's tool requests, which `install_env` and task-level
tools do not enter.

| Case | Result |
| --- | --- |
| Trial command, no Ruby 4.0 installed (three runs) | Failed: `requires configured install dependency 'ruby@4.0'`. Each run first warned that resolving `ruby@4.0` timed out after 3.00s (mise's settings reference caps lookups by `mise exec` at 3 seconds, without retry); whether that is the cause is not established |
| `mise install ruby@4.0`, then the trial command | Ran; `mise.toml` unchanged |
| Same, then `MISE_RUBY_VERSION=4.0 mise use --pin gem:rigortype@0.4.9` | Wrote only the gem line; the project stayed on 3.3 and `rigor` ran |
| Teammate: `mise install ruby@4.0`, `MISE_RUBY_VERSION=4.0 mise install`, `mise install` | Ran |
| Teammate: `mise install` alone | Failed on `required_ruby_version`; `mise exec -- ruby` then failed too |
| `install_env = { MISE_RUBY_VERSION = "4.0" }` on the tool | Installed with 3.3 and failed |
| `ruby = ["3.3", "4.0"]` | Installed with 3.3 and failed |
| Ruby 4.0 and the gem as task-level `tools` | Installed with 3.3 and failed |
| `mise prune` after the successful pin | Removed Ruby 4.0; `rigor` then ran under 3.3 and failed with `Checked in 'GEM_PATH=…'` |

Not run: repairing the pruned install, deleting the gem line from a broken project, and `mise prune`
against the pinned bundle or the recovery after it. mise's `prune` help says versions installed only
for `mise exec <TOOL>@<VERSION>` or through `MISE_<TOOL>_VERSION` are deleted.

So `mise` alone gives no committed pin for such a project. For the launcher: a Ruby it borrows from a
version manager can disappear, so it has to check for it on every launch.

## Not measured

- The preamble on Linux, under an rbenv or mise shim naming an uninstalled Ruby, and on Windows.
- The lowest bootstrap Ruby the launcher should support (2.6 is the candidate, for macOS).
- Whether a lockfile made on one platform installs frozen on the others, and whether Dependabot updates
  `.github/rigor/` across a Ruby-floor change ([#1693](https://github.com/rigortype/rigor/issues/1693)).
- `coverage --mutation --with-tests` end to end under a leaked environment.
- `mise` on Linux, and any release other than 2026.10.9.

## Stages

0. **Done with #3632:** the documented recipes, version pins in the CI templates, the C compiler
   prerequisite, and the ADR-27 amendment to WD2 and WD6.
1. Launcher that finds a local Ruby and installs the pin; environment restore in Rigor; `doctor`
   reporting; VS Code launcher kind.
2. Release-produced lockfile ([#2754](https://github.com/rigortype/rigor/issues/2754)), then verified
   download of a prebuilt Ruby.

## Open

- Source of the downloaded Ruby: a third-party build pinned by digest, or our own (ADR-31).
- Whether `.github/rigor/` stays the pin path for projects not hosted on GitHub.
- Naming when a per-user `rigor` and a gem binstub are both on `PATH`.
- Whether ADR-27 WD6's limit of global installs to disposable environments changes once the launcher
  exists.
- A new ADR, or an amendment to ADR-27.

## Risks

- Users with neither Ruby 4.x nor a C compiler get nothing better until stage 2.
- The store, locking, mirrors and proxies can grow into a second package manager. The VS Code
  extension's runtime code is about 2,100 lines. Keep a closed feature list.
- Unless older recipes are retired from the headline, the launcher is one more channel.
