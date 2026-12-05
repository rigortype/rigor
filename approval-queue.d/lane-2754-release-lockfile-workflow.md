# The release lockfile is a set of GitHub release assets attached by a workflow on `release: published`

- **PR:** [#3725](https://github.com/rigortype/rigor/pull/3725)
- **Issue:** [#2754](https://github.com/rigortype/rigor/issues/2754)
- **Class:** process
- **Precedent:** [ADR-27](../docs/adr/27-tool-distribution-model.md)
- **Decided:** 2026-12-05

## Background

#2754 asked for a lockfile produced per `rigortype` release, "for example as a GitHub release asset, or in the gem itself as a template", so that the pinned bundle (ADR-27 WD9) and the editor's managed Rigor (WD10) install the same transitive gems everywhere. The maintainer scheduled it for v0.5.0 on 2026-12-05 and left the mechanism to the implementation. Rigor has no release workflow: `rake release` runs on the maintainer's machine, pushes the gem, and `rake release:github` then publishes the GitHub release with `gh release create`.

## Options and trade-offs

- **Where the lockfile lives.** In the gem it cannot exist yet: the lockfile pins the gem's own SHA256, which is known only after the gem is built. A GitHub release asset can be added after `gem push`, and a client fetches it for the exact version.
- **When it is produced.** Producing it inside `rake release` puts more network-dependent steps on the maintainer's machine between `gem push` and the GitHub release. A workflow on `release: published` runs on GitHub's runners after both, and the trigger already fires because `gh release create` runs under the maintainer's token. The cost is that the files reach the release minutes after the gem does, and they never arrive if the run fails and nobody reruns it.
- **Overwriting.** With `--clobber`, a rerun replaces the files, so a second resolution can change what people already installed from. Without it, a rerun fails while the files are there, and a repair means deleting the assets by hand first.
- **Platforms.** Locking only the runner's platform fails a frozen install elsewhere unless `ruby` is locked. Locking `ruby` plus every platform the managed Rigor runs on (`x86_64-linux`, `aarch64-linux`, `x86_64-darwin`, `arm64-darwin`, `x64-mingw-ucrt`) also covers a dependency that later ships precompiled variants.
- **Checking.** Verifying on the resolving runner alone leaves macOS, Windows and Linux arm64 untested. A `verify` matrix on the four OSes costs minutes per release.
- **Dry run.** The issue asked for one on pull requests that touch the workflow or the Gemfile. Running it also when `lib/rigor/version.rb`, `Gemfile.lock` or the gemspec changes means the release PR exercises the workflow before the release does, and so does a dependency bump.

## Decision

GitHub release assets named `rigortype-X.Y.Z.Gemfile`, `rigortype-X.Y.Z.Gemfile.lock` and `rigortype-X.Y.Z.SHA256SUMS`. `.github/workflows/release-lockfile.yml` runs on `release: published`, on `workflow_dispatch` with a version (a rerun, or files for an older release), and on the pull requests above as a dry run that publishes nothing. `lock` resolves once with `ruby` and the five platforms, `verify` installs frozen on `ubuntu-latest`, `ubuntu-24.04-arm`, `macos-latest` and `windows-latest`, and `publish` uploads without `--clobber`. Only the `publish` job holds `contents: write`. The steps live in `tool/release_lockfile.rb`, so the dry run executes the same code. This follows ADR-27 WD9 and WD10, which named a release lockfile as the change that would let reproducibility be claimed. The workflow mechanism itself sets a precedent.

Two conditions the maintainer should know of: GitHub's immutable releases must stay off for this repository (they are off today), since the files are added after publication. A release published with the workflow's own `GITHUB_TOKEN` would not trigger it; `rake release:github` uses the maintainer's token.

## To undo

Delete `.github/workflows/release-lockfile.yml` and `tool/release_lockfile.rb`, drop the release-lockfile path from `editors/vscode/src/runtime.ts` (`stageInstall`) and `releaseLock.ts`, and rerun `gh actions-lock`. The managed install then always resolves as before, which is also what it does for a release without the files. Manual chapter 01's "From the release's own lockfile" section, the pointers in chapters 09 and 11 and `docs/install.md`, and the ADR-27 amendment go with it. Releases that already carry the assets keep them; nothing reads them once the extension no longer does.
