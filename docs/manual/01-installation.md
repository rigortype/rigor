# Installing Rigor

Rigor is a tool, not a library. Like a linter or a compiler, it
analyses your project but is not part of its runtime. **Do not add
it to your application's `Gemfile`.** A `Gemfile` entry would tie
your whole project to Rigor's Ruby version and pull Rigor's
dependencies into your application's dependency resolution. Install
Rigor on its own and point it at your project.

Rigor runs on Ruby 4.0. That is independent of the Ruby your own
code targets: the `target_ruby:` config key tells Rigor which Ruby
*your* project runs, and the two need not match. Rigor reads your
project — its source, its `Gemfile.lock`, its gems' `.rbs` files —
as data; it never loads your project's gems into its own process,
so nothing is lost by installing it separately.

Already using Rigor? [Upgrading Rigor](../UPGRADE.md) lists what to do
and which habits to change.

> **Using an AI coding agent?** It can install Rigor and configure
> the project for you — hand it this prompt:
>
> ```
> Install Rigor in this project by following the instructions at
> https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
> ```
>
> The agent detects your environment (mise / asdf / plain Ruby),
> installs the right tools, and hands off to the
> `rigor-project-init` skill (see Path A of the
> [Rails quickstart](14-rails-quickstart.md)). The channels below
> are the manual route.

> **Only trying Rigor in VS Code?** When the
> [Rigor extension](../../editors/vscode/README.md) finds no `rigor`,
> it offers to install one into its own storage, using a Ruby 4.0
> already on the machine (or one `mise install ruby@4.0` provides).
> That install serves the editor only and is never used for a project
> that pins `rigortype`; for the command line and CI, use a channel
> below.

### Set up in your language

The prompt above is plain natural language — your agent follows the
same linked instructions regardless of the language you ask in, so
the whole setup conversation can happen in your mother tongue. Each
ready-made prompt below explicitly asks the agent to work through the
setup interactively with you in that language:

<details data-lang-details>
<summary>Set up in your language</summary>

<details lang="ja"><summary>[ja] 日本語</summary>

```
日本語で対話しながら、このプロジェクトに Rigor をインストールする作業を一緒に進めてください。次の手順に従ってください:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="zh-Hans"><summary>[zh-Hans] 简体中文</summary>

```
请用简体中文与我互动，在此项目中安装 Rigor。请按照以下地址的说明操作:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="zh-Hant"><summary>[zh-Hant] 繁體中文</summary>

```
請用繁體中文與我互動，在此專案中安裝 Rigor。請依照以下網址的說明操作:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="ko"><summary>[ko] 한국어</summary>

```
한국어로 대화하면서 이 프로젝트에 Rigor를 설치하는 작업을 함께 진행해 주세요. 다음 주소의 안내를 따라 주세요:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="pt-BR"><summary>[pt-BR] Português (Brasil)</summary>

```
Vamos trabalhar juntos de forma interativa, em português brasileiro, para instalar o Rigor neste projeto. Siga as instruções em:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="pt"><summary>[pt] Português</summary>

```
Vamos trabalhar juntos de forma interativa, em português de Portugal, para instalar o Rigor neste projeto. Segue as instruções em:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="es"><summary>[es] Español</summary>

```
Trabajemos juntos de forma interactiva, en español, para instalar Rigor en este proyecto. Sigue las instrucciones en:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="vi"><summary>[vi] Tiếng Việt</summary>

```
Hãy trao đổi với tôi bằng tiếng Việt và cùng nhau cài đặt Rigor vào dự án này. Làm theo hướng dẫn tại:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="fr"><summary>[fr] Français</summary>

```
Travaillons ensemble de manière interactive, en français, pour installer Rigor dans ce projet. Suivez les instructions à l'adresse :
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="de"><summary>[de] Deutsch</summary>

```
Lassen Sie uns interaktiv auf Deutsch zusammenarbeiten, um Rigor in diesem Projekt zu installieren. Folgen Sie den Anweisungen unter diesem Link:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="it"><summary>[it] Italiano</summary>

```
Lavoriamo insieme in modo interattivo, in italiano, per installare Rigor in questo progetto. Segui le istruzioni a questo link:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="th"><summary>[th] ภาษาไทย</summary>

```
มาทำงานร่วมกันแบบโต้ตอบเป็นภาษาไทย เพื่อติดตั้ง Rigor ในโปรเจกต์นี้ โปรดทำตามคำแนะนำที่ลิงก์ต่อไปนี้:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="id"><summary>[id] Bahasa Indonesia</summary>

```
Mari bekerja sama secara interaktif dalam bahasa Indonesia untuk memasang Rigor pada proyek ini. Ikuti instruksi pada tautan berikut:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="pl"><summary>[pl] Polski</summary>

```
Pracujmy razem po polsku, w trybie interaktywnym, aby zainstalować Rigor w tym projekcie. Postępuj zgodnie z instrukcjami pod adresem:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="uk"><summary>[uk] Українська</summary>

```
Працюймо разом українською мовою в інтерактивному режимі, щоб встановити Rigor у цьому проєкті. Дотримуйтеся інструкцій за посиланням:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="ru"><summary>[ru] Русский</summary>

```
Давайте работать вместе в интерактивном режиме на русском языке, чтобы установить Rigor в этом проекте. Следуйте инструкциям по ссылке:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="ro"><summary>[ro] Română</summary>

```
Haideți să lucrăm împreună în mod interactiv, în limba română, pentru a instala Rigor în acest proiect. Urmați instrucțiunile de la adresa:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="tr"><summary>[tr] Türkçe</summary>

```
Türkçe iletişim kurarak bu projeye Rigor'u birlikte kuralım. Şu adresteki talimatları izleyin:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="ar" dir="rtl"><summary>[ar] العربية</summary>

```
لنعمل معًا بشكل تفاعلي وباللغة العربية لتثبيت Rigor في هذا المشروع. اتبع التعليمات الموجودة في:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

<details lang="fa" dir="rtl"><summary>[fa] فارسی</summary>

```
بیایید به‌صورت تعاملی و به زبان فارسی با هم کار کنیم تا Rigor را در این پروژه نصب کنیم. دستورالعمل‌های موجود در این آدرس را دنبال کنید:
https://raw.githubusercontent.com/rigortype/rigor/refs/heads/master/docs/install.md
```

</details>

</details>

## Try it first

With [mise](https://mise.jdx.dev/) installed, run this in your project:

```sh
mise install ruby@4.0
MISE_RUBY_VERSION=4.0 mise x ruby@4.0 gem:rigortype@0.4.9 -- rigor check
```

Neither command changes your project's Ruby or any mise config file; `rigor check` creates its cache under `.rigor/`. `mise install ruby@4.0` puts Ruby 4.0 in mise's own store: skip it if mise already has one, because without any the second command can fail with `requires configured install dependency 'ruby@4.0'`. `MISE_RUBY_VERSION=4.0` matters on the first run: without it, mise installs the gem with the project's own Ruby, and the install fails on Rigor's Ruby requirement. Without mise, use [Nix](#nix) or the [container image](11-ci.md#container-image).

## Which setup to keep

| Your project | Pin Rigor with |
| --- | --- |
| Already runs Ruby 4.0 (or you are choosing 4.0 for it) | [a runtime version manager](#recommended--a-runtime-version-manager) |
| Runs any other Ruby | [a pinned bundle](#secondary--a-pinned-bundle) |
| A CI job or a container | [a pinned `gem install`](#simple-alternative--gem-install) or [the image](11-ci.md#container-image) |

Installing from RubyGems can compile the native extensions of `prism` and `rbs`, so the machine needs a C compiler and `make`.

## Recommended — a runtime version manager

This setup is for a project that already runs Ruby 4.0, or one you are choosing Ruby 4.0 for. A project with no version file still runs on some Ruby, so check what its contributors and CI use first. A version manager keeps one Ruby selection per directory, so on any other project the commands below would replace your application's Ruby; use [a pinned bundle](#secondary--a-pinned-bundle) there.

Committing only the `gem:rigortype` line there is not a way around that. `MISE_RUBY_VERSION=4.0 mise use --pin gem:rigortype` does write it and leaves the project's Ruby alone, but the pin records no Ruby: a teammate's plain `mise install` tries to install Rigor with the project's Ruby and fails, a `mise exec -- ruby` in that directory then fails too, and `mise prune` removes the Ruby 4.0 that Rigor runs on. If a project already has such a line, see [Troubleshooting](13-troubleshooting.md#a-gemrigortype-pin-in-a-project-on-another-ruby).

[`mise`](https://mise.jdx.dev/) is a runtime / tool version manager
(think `rbenv` + `nvm` plus a package runner in one). It installs
Ruby 4.0 and Rigor together and pins them per project, with no
`Gemfile` involvement.

### New to mise?

After [installing mise itself](https://mise.jdx.dev/getting-started.html),
two commands set Rigor up:

```sh
mise use ruby@4.0               # sets this directory's Ruby; skip if it already selects a 4.0
mise use --pin gem:rigortype
```

A few things worth knowing if you have not used mise before:

- **`mise use` is project-level.** It writes a `mise.toml` in the
  *current directory* recording the chosen versions, and installs
  the tools as part of the same command — there is no separate
  install step. (mise also reads the asdf-style `.tool-versions`.)
- **Commit the config to share versions.** Check the generated
  `mise.toml` into Git so every contributor, and every CI run,
  resolves the same versions. `--pin` is what makes that true for
  Rigor: `mise use ruby@4.0` preserves the precision you asked for
  and writes `ruby = "4.0"` (any 4.0.x), but a bare `mise use
  gem:rigortype` has no requested version to preserve and writes
  `"gem:rigortype" = "latest"`, which resolves to whatever is newest
  *on each machine, whenever that machine first installs it*. With
  `--pin` it records an exact version. Then read
  [Keeping Rigor up to date](#keeping-rigor-up-to-date): a pin is a
  version that will not move until you move it.
- **Keep `-g` for disposable environments.** `mise use -g` writes
  mise's global config, records nothing beside the project, so
  contributors and CI can end up on different Rigor versions, and
  `-g ruby@4.0` also changes your default Ruby.

The gem is `rigortype`; the executable it installs (and the only
command you run) is `rigor`.

If the project's bundle lists `rbs`, the `rbs` that `gem:rigortype` puts on `PATH` can shadow the project's own; see the [install guide's note on `rbs` shadowing](../install.md#case-a--mise-is-available-recommended).

### Putting `rigor` on your PATH

Installing the tool is not enough on its own — `rigor` reaches your
`PATH` only once mise is wired into your environment. mise's
[shims guide](https://mise.jdx.dev/dev-tools/shims.html) explains
the two mechanisms:

- **`mise activate`** — add `eval "$(mise activate zsh)"` to your
  shell rc (`~/.zshrc`; bash and fish equivalents are in
  [mise's docs](https://mise.jdx.dev/getting-started.html)).
  `cd`-ing into the project then puts `rigor` on `PATH`. Best for
  interactive shells.
- **shims** — fixed executables under `~/.local/share/mise/shims`.
  Add that directory to `PATH`:

  ```sh
  export PATH="$HOME/.local/share/mise/shims:$PATH"
  ```

  or run `mise activate <shell> --shims`. Shims work where the `cd`
  hook never fires — editors launching `rigor lsp`, scripts, some
  CI. mise creates the `rigor` shim automatically on install.

Until mise is wired in either way, you can still run Rigor
explicitly with `mise exec gem:rigortype -- rigor`. See
[Editor integration](09-editor-integration.md) for the editor
side.

### Keeping Rigor up to date

Rigor ships often. How you upgrade depends on what your config
records — and in one case, on knowing that mise will not tell you an
upgrade exists.

- **`"gem:rigortype" = "latest"`** — what a plain `mise use
  gem:rigortype` writes. `mise upgrade gem:rigortype` moves you to the
  newest release.
- **An exact pin** — `"gem:rigortype" = "X.Y.Z"`, from `--pin` or from
  `mise use gem:rigortype@X.Y.Z`. Here `mise upgrade` **will not move
  it, and `mise outdated` will not report it.** Both compare the
  installed version against the range the config asks for, and an
  exact pin is a range containing only itself, so a pinned Rigor
  reports itself up to date forever, however far behind it has fallen.
  Use `--bump`, which installs the newest release *and* rewrites the
  pin:

  ```sh
  mise upgrade --bump gem:rigortype
  ```

Neither is a bug to work around — a pin doing nothing is a pin working.
But it does mean a pinned setup has no passive signal that a new Rigor
exists: `--bump` is both how you look and how you move.

**After a Ruby change.** mise's `gem:` backend installs each tool
against the Ruby that was active at install time, and its
[gem backend docs](https://mise.jdx.dev/dev-tools/backends/gem.html)
note that "if the ruby version used by a gem package changes, (by mise
or system ruby), you may need to reinstall the gem". Rigor's pinned
`ruby@4.0` makes this rare — patch upgrades within 4.0.x are followed
automatically — but if you remove or replace that Ruby, reinstall:

```sh
mise install -f gem:rigortype     # or, for every gem-backend tool:
mise install -f "gem:*"
```

On a plain `gem install` (below), the equivalent is `gem update
rigortype`.

## asdf

`asdf` has no general-purpose gem backend, so it can provide Ruby 4.0
but cannot record a Rigor version beside the project. Pin Rigor with
[a pinned bundle](#secondary--a-pinned-bundle) and select the Ruby
per command, which leaves the project's selection alone:

```sh
asdf plugin add ruby        # once, if the ruby plugin isn't added yet
asdf install ruby latest:4.0
ASDF_RUBY_VERSION=<that version> BUNDLE_GEMFILE=.github/rigor/Gemfile bundle install
ASDF_RUBY_VERSION=<that version> BUNDLE_GEMFILE=.github/rigor/Gemfile bundle exec rigor check
```

## Secondary — a pinned bundle

This is the setup for a project that runs a Ruby other than 4.0: it
pins Rigor beside the project and leaves the project's Ruby
selection alone.

The rule at the top of this chapter is about your *application's*
`Gemfile` — the one Bundler resolves against your app's gems, and whose
entries `Bundler.require` loads at boot. It is not a rule against
Bundler. A `Gemfile` holding nothing but Rigor, resolved separately and
selected with `BUNDLE_GEMFILE`, keeps every property the prohibition
exists to protect: your application's dependency graph never meets
Rigor's, and your application's Ruby is never constrained by Rigor's.

Commit it, with its `Gemfile.lock`, at `.github/rigor/`, the path Rigor's
CI template uses. The VS Code extension runs it (discovery kind
`pinned-bundle`, under a Ruby it finds the way it does for its managed
Rigor, preferring one that matches the lockfile's `RUBY VERSION` or
the Gemfile's `ruby` line; `rigor.server.bundleGemfile` names another
location), and never a different Rigor while it pins one.
`rigor doctor` does not recognise it yet
([#2751](https://github.com/rigortype/rigor/issues/2751)):

```ruby
# .github/rigor/Gemfile
source "https://rubygems.org"
ruby ">= 4.0.0", "< 4.1"
gem "rigortype", "~> 0.4"
```

Each command has to run under a Ruby 4.0, which is usually not your
project's Ruby, so select it on the command line:

```sh
# with mise
mise install ruby@4.0
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle install
BUNDLE_GEMFILE=.github/rigor/Gemfile mise exec ruby@4.0 -- bundle exec rigor check
# with rbenv
BUNDLE_GEMFILE=.github/rigor/Gemfile RBENV_VERSION=4.0.5 bundle exec rigor check
```

With mise, no config file selects that Ruby 4.0, so `mise prune` can remove it and the gems installed into it; run `mise install ruby@4.0` and `bundle install` again afterwards.

A `.ruby-version` inside `.github/rigor/` does not select it, because
Rigor runs from the project root, and neither does a Bundler binstub,
whose `#!/usr/bin/env ruby` runs the project's Ruby.

The same pin then serves local runs and CI, Dependabot can keep it
current (see [Pinning Rigor's version](11-ci.md#pinning-rigors-version)
in the CI chapter), and it is where a third-party Rigor plugin gem
goes. What it does **not** do is provide Ruby: every `bundle exec`
must already run under a Ruby 4.0, which the `ruby` line checks. With
the `Gemfile` above, the lockfile records the dependency versions
Bundler resolved when you installed, so another machine that resolves
it anew can get others; the release's own lockfile, below, fixes them.

On a project that already runs Ruby 4.0 it is more moving parts than
`mise use --pin gem:rigortype`, which needs no `bundle exec`; reach
for it there when your team runs everything through Bundler, or needs
a plugin gem. Upgrade with `bundle update rigortype` under the same
`BUNDLE_GEMFILE` and Ruby 4.0, and commit the new lockfile.

### From the release's own lockfile

Each release from v0.5.0 on attaches to its
[GitHub release](https://github.com/rigortype/rigor/releases) the
`Gemfile` and `Gemfile.lock` it was resolved and installed with, and a
`SHA256SUMS` over both. Installed frozen, they give every machine the
same dependency versions, and Bundler checks each gem it downloads
against the checksums in the lockfile's `CHECKSUMS` section. They
replace the `Gemfile` above; set `v` to the version, whose release
must carry them:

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

Commit both files. This `Gemfile` pins `rigortype` exactly
(`= X.Y.Z`), so `bundle update rigortype` does not move it: upgrade by
repeating the commands with the next version. A Dependabot update
changes the pin and resolves the lockfile itself, which keeps you
current but not on the release's lockfile. The VS Code extension's
managed Rigor installs from these files on its own (see
[Editor integration](09-editor-integration.md)).

## Simple alternative — gem install

In a disposable environment that already runs Ruby 4.0, such as a CI
job or a container, install the gem with its version:

```sh
gem install rigortype -v 0.4.9
```

The gem is named `rigortype` — `rigor` was already taken on
RubyGems — and the executable it installs is `rigor`. On a
development machine, prefer one of the setups above: this records
nothing per project, so local runs and CI can drift apart.

It also leaves Rigor sharing a Ruby with your work, which is the
deeper reason the version managers are listed first. The executable
RubyGems installs begins with `#!/usr/bin/env ruby`, so it runs under
whatever `ruby` is first on `PATH` *at the moment you invoke it* — and
because Rigor requires Ruby 4.0 while your projects pin their own,
running `rigor` inside a project on Ruby 3.x fails before it starts.
Once installed, a tool from mise's `gem:` backend does not have this
failure mode: it has a private gem directory, and its executable runs
on the Ruby it was installed with.

## Nix

If you use Nix, Rigor's flake exposes the executable as a package,
with Ruby 4.0 in its closure — nothing else need be on the host:

```sh
# Run without installing:
nix run github:rigortype/rigor/v0.4.9#rigor -- check

# Or install it into your profile:
nix profile install github:rigortype/rigor/v0.4.9
```

## Developing inside a container

If you develop inside a dev container, install Rigor on the **host
OS** rather than inside the container — running the analyser across
the container's filesystem and process boundary adds overhead. On
Windows, where a host-side Ruby 4.0 is harder to provide, installing
Rigor inside the container is the better choice.

## Continuous integration

Wiring Rigor into CI has its own chapter — see
[Running Rigor in CI](11-ci.md).
