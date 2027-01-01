# Install Rigor — instructions for an AI agent

These instructions are written for an AI coding agent. Follow each
step in order. Run the shell commands exactly as shown. If a step
fails, stop and report the error before continuing.

The goal is to install Rigor and hand off to `rigor skill describe`,
which reports the project's state and routes to the right next-step
skill (`rigor-project-init` for a project that has never run Rigor).
**Do not add Rigor to the project's `Gemfile`** — Rigor is a
standalone tool, not a library.

If the project or the machine already uses Rigor, read
[UPGRADE.md](https://github.com/rigortype/rigor/blob/master/docs/UPGRADE.md)
first: it lists what to change in an existing setup.

**Install the latest release, not whatever is already on the
machine.** A `rigor` already on PATH, or a version manager that
resolves to an older release, is not a reason to stop early: Rigor
changes quickly, and the skills this guide hands off to are written
for the current release. Step 1 looks up the latest version; Step 2
installs it and Step 3 checks it.

---

## Step 1 — Detect the environment

First find the Ruby **the project** uses: read `.ruby-version`,
`.tool-versions`, `mise.toml` (or `.mise.toml`), the `Gemfile`'s
`ruby` line and any `ruby-version:` in `.github/workflows/`. This
decides how Rigor is pinned:

- **The project already uses Ruby 4.0** → Case A, B or C below. The
  same goes for Ruby 4.1 when the Rigor you install is 0.5.2 or later;
  write `4.1` for `4.0` in those cases.
- **The project uses any other Ruby** → Case P. Do not run `mise use
  ruby@4.0` or anything else that changes the project's Ruby
  selection. If the user wants that anyway, tell them first which
  version it replaces.
- **None of those files names a Ruby** → ask the user which Ruby the
  project runs on. Recording `ruby = "4.0"` would move everyone who
  works on it to 4.0, so use Case A only when they agree; otherwise
  Case P.

If `.github/rigor/Gemfile.lock` already exists, Rigor is already
pinned: skip to Case P's "Already pinned" paragraph.

Then run these checks and note which tools are available:

```sh
which mise    # preferred — see Step 2A
which asdf    # fallback — see Step 2B
ruby --version 2>/dev/null | head -1   # is Ruby 4.0 already on PATH?
which docker  # last resort — see "Last resort — Docker"
rigor --version 2>/dev/null            # an existing install, if any
```

Then look up the latest Rigor release on RubyGems:

```sh
curl -fsS https://rubygems.org/api/v1/versions/rigortype/latest.json
```

It prints `{"version":"X.Y.Z"}`. Below, `<LATEST>` stands for that
`X.Y.Z`: replace it with the version you got, never type `<LATEST>`
literally. Without `curl`, `gem search --remote --exact rigortype`
gives the same answer once Ruby is available. If neither works, tell
the user you could not determine the latest version instead of
guessing one.

An existing `rigor` older than `<LATEST>` still goes through Step 2;
tell the user which version they have and which you are installing.
Then proceed to Case P if the first check sent you there, and
otherwise to the **first** matching case below.

---

## Step 2 — Install Ruby 4.0 and Rigor

### Case P — pin Rigor in its own bundle

**Already pinned** (`.github/rigor/Gemfile.lock` exists): do not
recreate the files. Run the commands below and continue at Step 3
with the version the lockfile names; offer an upgrade (`bundle update
rigortype` under the same prefix) when it is older than `<LATEST>`. A
`Gemfile` that pins an exact version (`gem "rigortype", "= X.Y.Z"`)
came from a release; upgrade it by fetching `<LATEST>`'s files as
below instead.

Otherwise pin Rigor in a bundle of its own at `.github/rigor/`. It never enters
the application's `Gemfile` and leaves its Ruby alone.

**When the `<LATEST>` release carries its own lockfile** (releases from
v0.5.0 on), install from it, so every machine gets the dependency
versions that release was installed with. This exits 0 when it does:

```sh
curl -fsIL -o /dev/null https://github.com/rigortype/rigor/releases/download/v<LATEST>/rigortype-<LATEST>.Gemfile.lock
```

Then fetch the release's `Gemfile`, lockfile and checksums, check
them, and put the first two at `.github/rigor/`. If the check reports
anything but `OK`, stop and report it.

```sh
mkdir -p .github/rigor && cd .github/rigor
base=https://github.com/rigortype/rigor/releases/download/v<LATEST>
for f in Gemfile Gemfile.lock SHA256SUMS; do curl -fsSLO "$base/rigortype-<LATEST>.$f"; done
shasum -a 256 -c rigortype-<LATEST>.SHA256SUMS   # or sha256sum -c
mv rigortype-<LATEST>.Gemfile Gemfile
mv rigortype-<LATEST>.Gemfile.lock Gemfile.lock
rm rigortype-<LATEST>.SHA256SUMS
cd -
```

Install it with the commands below, with `BUNDLE_FROZEN=true` added in
front of the `bundle install` line.

Otherwise create `.github/rigor/Gemfile`; write `<LATEST>`'s first
two components in the constraint (the lockfile records the exact
version):

```ruby
source "https://rubygems.org"
ruby ">= 4.0.0", "< 4.2"
gem "rigortype", "~> 0.5"
```

Install it under Ruby 4.0, selected on the command line:

```sh
mise install ruby@4.0
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle install
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle exec rigor --version
```

With asdf, install a 4.0.x (`asdf install ruby latest:4.0`) in place of
the first line, and prefix the other two with
`ASDF_RUBY_VERSION=<that version>` instead of `mise exec ruby@4.0 --`;
with rbenv, install a 4.0.x from `rbenv install -l` in place of the
first line and use `RBENV_VERSION=<that version>` as the prefix.
With neither, follow Case D to install mise. Commit the `Gemfile` and
`Gemfile.lock`.

Do not pin with a `gem:rigortype` line in the project's mise config
instead: the line records no Ruby, so a teammate's `mise install`
fails on it. If the project already has one, tell the user, and offer
to delete it once this bundle works. With mise, `mise prune` can
remove the Ruby 4.0 this bundle uses, since no config file selects it;
the first two commands above bring it back.

**Wherever the rest of this guide, or a Rigor skill, says `rigor`, run
`BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle exec rigor`**
(or the asdf / rbenv form). Tell the user that this is the command.
Continue at Step 3.

---

### Case A — mise is available (recommended)

**What is mise?**
[mise](https://mise.jdx.dev/) is a runtime and tool version manager
— think `rbenv` + `nvm` combined, plus a task runner. It installs
and pins language runtimes (Ruby, Node, Python, …) and tool gems
(like `rigortype`) per project, recording versions in a `mise.toml`
that can be committed alongside the code. Other contributors — and CI
— run `mise install` to restore those versions with no `Gemfile`
involvement.

First ask mise which Rigor version it would pick:

```sh
mise latest gem:rigortype
```

If that is older than `<LATEST>`, mise is holding the newer release
back — usually its `minimum_release_age` quarantine, which hides
releases for a while after they are published (`mise ls-remote
gem:rigortype` then warns `1 newer gem:rigortype release hidden by
minimum_release_age` on stderr). A bare `mise use gem:rigortype`
would install the older version with no error, so this is the step where agents
silently end up on a stale Rigor. The quarantine is a supply-chain
safeguard, so do not bypass it on your own: tell the user both
versions and ask which to install. `mise settings get
minimum_release_age` tells you whose choice it is: an error ("not
set") means mise's built-in default is in effect and you can recommend
`<LATEST>`; a value means the user configured it, so recommend
respecting it.

Then run in the project root, with the version the user agreed to
(skip the first command if the project already selects a Ruby 4.0):

```sh
mise use ruby@4.0
mise use --pin gem:rigortype@<LATEST>
```

If the project has inline RBS comments (`# @rbs`, `#:`, `# @extrbs`),
also run `mise exec ruby@4.0 -- gem install rbs`: they need `rbs` 4.1
or newer, and installing Rigor does not replace an older `rbs` bundled
with Ruby.

`mise use` installs the tools and writes their versions to `mise.toml`
in one step. Commit `mise.toml` so the version is shared. Name the
version explicitly, as above: an explicit version is installed even
while the quarantine hides it from `mise latest`.

`--pin` records the exact Rigor version (`"gem:rigortype" = "X.Y.Z"`).
Without it mise writes `"gem:rigortype" = "latest"`, which every
machine re-resolves to whatever is newest when it first installs — so
a committed `latest` does not give the team one shared version. The
trade-off: a pin will not move on its own, and `mise outdated` cannot
report a pinned tool as behind. Upgrade by running `mise use --pin
gem:rigortype@<version>` again with the newer version; `mise upgrade
--bump gem:rigortype` goes through the same quarantine as a bare
`mise use`.

A user-wide `~/.config/mise/config.toml` entry for `gem:rigortype`
keeps applying outside this project. Mention it if it names an older
version, but do not edit global config without the user's consent.

`gem:rigortype` also puts an `rbs` on `PATH`: mise wraps every
executable the gem's dependencies install, and that wrapper runs with
rigortype's private `GEM_HOME`. When `rbs` is in the project's bundle
(`Gemfile.lock` lists it, directly or through Steep or `rbs_rails`)
and the bundle uses the default path, `bundle exec rbs` runs the
wrapper instead of the project's `rbs`. A git-sourced gem then fails
with `is not yet checked out` under rigortype's `GEM_HOME`. A bundle
installed under a configured path such as `vendor/bundle` is not
affected, because `bundle exec` puts that path's `bin` first. Only
when `Gemfile.lock` lists `rbs`, run `mise exec -- bundle exec which
rbs` (the shell you are in has not picked up the new tool yet, so a
bare `bundle exec which rbs` can miss it). If it prints a path under
`installs/gem-rigortype/`, tell the user, and tell them the fix is
local to this checkout: `bundle config set --local path vendor/bundle`
followed by `bundle install` writes an untracked `.bundle/config`
(teammates and CI keep the default path), puts the bundle in
`vendor/`, and makes Rigor read each bundled gem's shipped `sig/`
(ADR-27). Offer it; do not change the bundle path without their
consent.

Then verify:

```sh
rigor --version
```

If `rigor` is not found, mise may not be wired into your shell yet.
Run one of:

```sh
# Interactive shells (add to ~/.zshrc / ~/.bashrc permanently):
eval "$(mise activate zsh)"   # or bash / fish

# Or use the shims directory directly:
export PATH="$HOME/.local/share/mise/shims:$PATH"
```

Then re-run `rigor --version`. If it still fails, run
`mise exec gem:rigortype -- rigor --version` as a one-off check.

---

### Case B — asdf is available

asdf has no gem backend, so it cannot record a Rigor version beside
the project. Pin with the bundle from Case P, using its asdf form.

---

### Case C — Ruby 4.0 is already on PATH, with no version manager

On a development machine, pin Rigor with the bundle from Case P,
without `mise install` and the `mise exec ruby@4.0 --` prefix: `rigor` below is then
`BUNDLE_GEMFILE=.github/rigor/Gemfile bundle exec rigor`.

In a disposable environment (a CI job, a throwaway container), install
the gem with its version:

```sh
gem install rigortype -v <LATEST>
rigor --version
```

If the project has inline RBS comments (`# @rbs`, `#:`, `# @extrbs`),
also run `gem install rbs`: they need `rbs` 4.1 or newer, and an older
`rbs` bundled with Ruby is not replaced by installing Rigor.

---

### Case D — mise is not installed yet (no ruby, no asdf)

Install mise first by following the official getting-started guide:
<https://mise.jdx.dev/getting-started.html>

The one-line script from that page is:

```sh
curl https://mise.run | sh
```

After mise is installed and activated in your shell, come back and
follow **Case A**, or **Case P** if the project selects another
Ruby.

---

### Last resort — Docker

If none of the above is workable in your environment, you can run
Rigor inside a Docker container:

```sh
docker run --rm -v "$(pwd):/app" -w /app ghcr.io/rigortype/rigor:latest check
```

This approach adds overhead from the container filesystem boundary
and does not integrate well with editor LSP. Use it only when a
host-side Ruby 4.0 is genuinely unavailable (for example, Windows
without WSL). For all other environments, prefer Case A–D above.

With Docker there is no `rigor` on the host PATH, so Step 3 checks the
image instead: `docker run --rm ghcr.io/rigortype/rigor:latest
--version`. The image can trail RubyGems by a release; report its
version to the user rather than treating a mismatch as a failure.

---

## Step 3 — Verify the installation

```sh
rigor --version
```

The reported version should be the one you installed in Step 2
(normally `<LATEST>`). If it is older, you are running a different
`rigor` than the one just installed. With mise, first check what the
project resolves to:

```sh
mise exec -- rigor --version
mise which rigor
```

If `mise exec` reports the new version, the shell's PATH is stale (a
non-interactive shell does not re-run mise's activation after `mise
use`); run `eval "$(mise hook-env)"`, or use `mise exec -- rigor` for
the remaining steps. Otherwise run `which -a rigor` to find the older
install. Do not uninstall anything to fix this without asking, and do
not continue on the older version without telling the user. If the
command is not found, revisit Step 2 for your case.

---

## Step 4 — Ask Rigor what to do next

Now that `rigor` is on your PATH, let it pick the next step for this
project:

```sh
rigor skill describe
```

This reports the project's current state (config / baseline / `sig/` /
CI), recommends the next skill to run with a reason, and lists every
skill with its current description. Follow the `## Recommended next
step` it prints — for a project with no `.rigor.yml` yet that is
`rigor-project-init`:

```sh
rigor skill rigor-project-init
```

`rigor skill <name>` prints the SKILL definition — a header with
file paths followed by the skill body. Follow it from top to bottom.
The project-init skill detects your project's stack, proposes plugins,
writes `.rigor.dist.yml`, and snapshots a baseline if needed; once the
project is set up, re-run `rigor skill describe` for the step after
that.

If `rigor skill describe` is not recognised, your Rigor version predates
it: you are not on the version Step 1 found. Go back to Step 3. If
you are staying on an older version with the user's agreement, run
`rigor skill rigor-project-init` directly.
