# Provided skills

Rigor bundles a set of **Agent Skills** — structured workflows an AI
coding agent (Claude Code and compatible tools) can run on your behalf.
They live in [`skills/`](../../skills/) and are auto-discovered when an
agent works inside a project that has Rigor available.

Skills are optional. Everything they do, you can do by hand with the
commands in this manual; a skill drives the workflow end to end.

## Start here — three skills to remember

You only ever need to remember three skills; the rest are reached through
them.

- **`rigor-next-steps`** — *"what should we do next?"* The single entry
  point: hand it to an agent and it resolves the `rigor` command
  (installing it if missing), onboards an unconfigured project, then asks
  `rigor skill describe` what to do next and routes to the matching skill
  in the catalogue below. The end-to-end workflow it drives is
  [Driving project improvement with `rigor-next-steps`](17-driving-improvement.md).
- **`rigor-ask`** — *"answer this about Rigor."* Ask anything in plain
  language — why a diagnostic fired or whether it's a false positive, how
  narrowing / refinements / shapes work, what a flag or config key does,
  how Rigor compares to Sorbet / Steep / mypy / PHPStan, whether it
  handles a given gem or framework, how typing works, or who calls a
  method when no edit is planned. Rigor is
  niche and version-specific, so instead of answering from memory the
  agent **investigates**: it reads the bundled handbook and manual
  **offline** via [`rigor docs`](02-cli-reference.md#rigor-docs) (plus
  `rigor explain` for a diagnostic id) *and*, for a question about your
  code, runs `rigor check` / `annotate` / `type-of` — then answers from
  the page or the inferred type. You never have to remember the command,
  just the question. Available at any point.
- **`rigor-type-oracle`** — *"before you write a type, ask Rigor."* The
  one to remember while **writing** rather than while planning. Any time
  a type is about to be written or asserted — RBS under `sig/`, an inline
  `#:` / `# @rbs` annotation, a Sorbet `sig`, a YARD `@param` /
  `@return`, a type named in a doc sentence or a review comment, a nil
  check justified by "this should be an `X`" — the type comes from
  [`rigor type-of`](02-cli-reference.md#rigor-type-of) /
  [`annotate`](02-cli-reference.md#rigor-annotate) /
  [`sig-gen`](02-cli-reference.md#rigor-sig-gen), not from reading the
  code. A type nobody obtained from Rigor is a guess, and where Rigor has
  no answer (`Dynamic[top]`, `untyped`, a skipped method) the gap is
  reported rather than filled in. It also ships the paragraph to keep in
  your `AGENTS.md` / `CLAUDE.md`, so the rule holds in every agent
  session and not only when the skill triggers.

If you do not know which skill you need, start with `rigor-next-steps`.

## The catalogue

Every skill below is a destination `rigor-next-steps` (via
`rigor skill describe`) can route you to. (`rigor-ask`, above, is the
always-available question skill rather than a routed destination, so it
is not repeated here.)

### Onboarding and foundation

- **`rigor-project-init`** — onboards a project from a cold start. It
  detects the stack (Rails, RSpec, dry-rb, …), proposes the matching
  [plugins](07-plugins.md), picks an adoption mode — a
  [baseline](06-baseline.md) snapshot by default, new projects
  included, or an opt-in zero-diagnostic gate for users fluent in type
  theory and RBS — writes a `.rigor.dist.yml`, and generates the first
  baseline. Reach for it when setting Rigor up for
  the first time.
- **`rigor-rbs-setup`** — installs community RBS for your gems
  (`rbs collection install`) so RBS-less dependencies stop typing as
  `Dynamic`. Rigor auto-detects the resulting `rbs_collection.lock.yaml`.
- **`rigor-plugin-tune`** — re-matches `Gemfile.lock` to the bundled
  plugin catalogue and enables the plugins for your current stack
  (verifying with `rigor plugins --strict`). Reach for it after adding a
  gem, or for a Rails app whose Rails plugins are not yet enabled.

### Improving and reducing

- **`rigor-protection-uplift`** — closes the type-protection holes
  `rigor coverage --protection` surfaces: sig-gen first, then the
  minimal hand-RBS residual, under a double gate (the site becomes
  protected *and* `rigor check` gains no new diagnostic). See
  [Type-protection coverage](15-type-protection-coverage.md).
- **`rigor-rbs-contract`** — audits, repairs, and extends RBS
  declarations as *contracts*: a gem's own `sig/`, an application's
  `sig/`, or an entry contributed to `ruby/gem_rbs_collection`. It finds
  where a declaration and the code disagree (`rigor check`'s
  `def.return-type-mismatch`, `rigor sig-gen --diff`, use-site checks,
  the library's documentation), changes a declaration only on cited
  evidence, keeps a declared `void` unless the library documents a
  value, and proves each change with a use-site test. On your own code
  it asks you the contract questions the evidence leaves open; on a gem
  you do not own, the gem's documentation decides. See
  [ADR-131](../adr/131-declarations-are-contracts.md).
- **`rigor-baseline-reduce`** — works an existing `.rigor-baseline.yml`
  down rule by rule. It prioritises with `rigor triage`, classifies each
  site as a real bug / safe stylistic finding / false positive, and
  regenerates the baseline. Reach for it to chip away at the backlog.
- **`rigor-monkeypatch-resolve`** — resolves an `undefined-method`
  cluster that is really your project's own monkey-patches by wiring the
  defining files into `pre_eval:`.
- **`rigor-unused-adjudicate`** — adjudicates a `rigor unused` report
  safely before proposing dead-code removals, checking framework roots
  and false-positive shapes. See
  [Removing dead code with `rigor unused`](18-removing-dead-code.md).
- **`rigor-type-oracle`** — sources every type an agent writes from
  Rigor (`type-of` / `annotate` / `sig-gen`) instead of from reading the
  code, and reports the gaps rather than filling them. It is triggered by
  the *event* of a type being about to be written, so `rigor skill
  describe` lists it but never routes to it — reach for it (or install
  its `AGENTS.md` paragraph) whenever an agent documents or annotates
  your code. Introduced above under "Start here".
- **`rigor-navigate`** — has an agent look up what defines and what
  spells a method's or class's name
  ([`rigor definition` / `references` / `symbols`](20-navigating-code.md),
  experimental) before it renames, removes or re-signs it, and never
  delete on an empty answer. Like `rigor-type-oracle` it is triggered by
  an event, so `rigor skill describe` lists it but never routes to it.

### Integration and operations

- **`rigor-ci-setup`** — wires Rigor into CI with inline PR/MR
  diagnostics (SARIF / GitHub Actions / GitLab Code Quality / reviewdog).
  See [Running Rigor in CI](11-ci.md).
- **`rigor-editor-setup`** — wires the bundled `rigor lsp` language
  server into your editor (Neovim, VS Code, Helix, Emacs). See
  [Editor integration](09-editor-integration.md).
- **`rigor-mcp-setup`** — wires the bundled `rigor mcp` server into an
  AI coding agent (Claude Code, Cursor, Cline, …). See
  [MCP server](10-mcp-server.md).

### Maintenance and authoring

- **`rigor-upgrade`** — adopts a new Rigor version cleanly: diff against
  the baseline, sort genuine new catches from sig-quality false
  positives, regenerate.
- **`rigor-doctor`** — validates that the setup is healthy (config
  resolves, plugins load, the baseline is fresh, the RBS environment is
  not broken). See [Troubleshooting](13-troubleshooting.md).
- **`rigor-plugin-author`** — scaffolds a new Rigor plugin in your own
  repository to teach Rigor an application DSL or metaprogramming
  pattern it cannot infer. Reach for it when no bundled plugin covers a
  framework or DSL your project depends on.
- **`rigor-plugin-review`** — audits an existing Rigor plugin against
  the current authoring contract and produces a prioritized upgrade
  path. The review/upgrade counterpart to `rigor-plugin-author`.

## Discovering skills from the CLI

The skills ship inside the `rigortype` gem, so they are reachable even
when Rigor is installed via `mise` / `gem install` with no project-side
source checkout. The `rigor skill` command surfaces them:

```sh
rigor skill describe        # probe the project + recommend the next skill (alias: rigor describe)
rigor skill describe --deep # same, but run `rigor check` first and route on its result
rigor skill --list          # name + absolute path for each bundled skill
rigor skill <name>          # print the SKILL.md body (with a references/ header)
rigor skill --full <name>   # the body + every references/*.md inline (complete procedure)
rigor skill --path <name>   # one-line absolute SKILL.md path, for a file-reading tool
```

`rigor skill describe` is the recommendation engine driven by
`rigor-next-steps`. It is a presence-only probe by default — cheap and
side-effect-free; add `--deep` when you want the recommendation to come
from a real analysis instead
([CLI reference](02-cli-reference.md#rigor-skill)).
`rigor skill rigor-project-init` is the
canonical way to hand an agent the onboarding workflow without pointing
it at the repository. The `list` / `print` / `path` verb spellings are
deprecated (removed in v0.3.0). See [CLI reference](02-cli-reference.md#rigor-skill).

## Installing skills into a project

In addition to the gem, the user-facing skills are installable via
[vercel-labs/skills](https://github.com/vercel-labs/skills) — useful for
dropping the entry point into a project *before* Rigor is installed:

```sh
# Just the entry point (recommended):
npx skills add https://github.com/rigortype/rigor/tree/master/skills/rigor-next-steps
# Or the whole user-facing set:
npx skills add rigortype/rigor
```

(The contributor-only skills under `.claude/skills/` are marked internal
and are not installed by a bulk `npx skills add`.)

### Keeping installed skills current

A skill copied into your project this way is **frozen at install time**,
while Rigor keeps evolving — flags, config keys, and rule ids move release
to release. To keep that from going stale (陳腐化), every skill opens with
a **"First: load the version-current copy"** directive: before following
its steps, an agent re-fetches the authoritative body from the *installed*
Rigor with

```sh
rigor skill --full <name>   # the current body + all its references/, in one call
```

Because the vendored copy is fixed at install time but `rigor skill` always
reads the gem, the two diverge as you upgrade, and the directive makes the
agent prefer the gem's current version. You therefore do **not** need to
re-install the skills after upgrading Rigor — only the thin entry point
(`rigor-next-steps`) needs to work before Rigor exists; everything
version-specific is served live by the installed binary.

## Running a skill

In an agent that supports Agent Skills, invoke the skill by name (in
Claude Code, `/rigor-next-steps`). The agent reads the skill definition
(from `skills/` in a source checkout, or via `rigor skill <name>`
otherwise) and follows it. If your tool does not support skills, each
skill's `SKILL.md` still reads as a plain checklist you can follow
yourself.
