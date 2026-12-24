# Rigor Agent Skills

These are the **user-facing** Agent Skills Rigor ships — step-by-step
workflows that walk an AI coding agent (Claude Code and any tool that
reads the [Agent Skills](https://agentskills.io/) shape) through adopting
and operating Rigor on *your* project.

Each skill is a directory with a `SKILL.md` carrying YAML `name:` +
`description:` frontmatter, plus optional `references/` detail loaded on
demand. They reference only the public `rigor` CLI surface.

> Looking for the skills that work *on the Rigor repository itself*
> (release prep, ADR authoring, builtin imports)? Those are **contributor**
> workflows under [`.claude/skills/`](../.claude/skills/), marked
> `metadata.internal: true` so they are not installed for end users.

## Three skills to remember

You only ever need to remember three; the rest are reached through them.

- **`rigor-next-steps`** — *"what should we do next?"* The entry point: it
  resolves the `rigor` command (installing it if missing), onboards the
  project if it has no config, then asks the live binary what to do next
  and routes to the right skill below.
- **`rigor-ask`** — *"answer this about Rigor."* Ask anything in plain
  language — why a diagnostic fired or whether it's a false positive, how
  the type model works, what a flag or config key does, how Rigor compares
  to Sorbet / Steep / mypy, whether it handles your gem or framework, how
  typing works, or who calls a method. `rigor-ask` owns a question and
  `rigor-navigate` an act: a lookup with no edit planned is `rigor-ask`'s,
  and a request to write a type is `rigor-type-oracle`'s. Rigor is niche and version-specific, so rather
  than answer from memory it **investigates**: it reads Rigor's own
  handbook and manual **offline** via `rigor docs` *and* runs Rigor over
  your code (`rigor check` / `annotate` / `type-of`), then answers from
  the page or the inferred type. You only have to remember the question.
- **`rigor-type-oracle`** — *"before you write a type, ask Rigor."* The
  one to remember while **writing**, not while planning: any time a type
  is about to be written or asserted — RBS in `sig/`, an inline `#:` /
  `# @rbs`, a Sorbet `sig`, a YARD tag, a type named in a doc sentence or
  a review comment, a nil check justified by "this should be an X" — the
  type comes from `rigor type-of` / `annotate` / `sig-gen`, not from
  reading the code. A type you did not obtain from Rigor is a guess, and
  where Rigor has no answer the gap is reported rather than filled in.

`rigor-next-steps` runs `rigor skill describe`:

```sh
rigor skill describe
```

`rigor skill describe` (also `rigor skill --describe`) probes the
project's current state (config / baseline / `sig/` / CI), recommends the
next skill with a reason, and lists every skill's current description.
The recommendation logic ships **with the gem**, so it stays current to
your installed version rather than being frozen into a SKILL file — see
[ADR-73](../docs/adr/73-skill-driven-user-experience.md).

## The catalogue

| Skill | Use it to |
| --- | --- |
| [`rigor-next-steps`](rigor-next-steps/SKILL.md) | **Start here.** Figure out the next step on this project and route to the right skill below. |
| [`rigor-ask`](rigor-ask/SKILL.md) | **Ask anything about Rigor**, any time — a diagnostic, the type model, a flag, a comparison to another checker, whether it handles your stack, how typing works, who calls a method with no edit planned. It investigates from the bundled docs (`rigor docs`) *and* your actual code (`rigor check` / `annotate` / `type-of`) rather than answering from memory. |
| [`rigor-project-init`](rigor-project-init/SKILL.md) | Onboard a project from scratch — detect the stack, choose an adoption mode, write `.rigor.dist.yml`, snapshot a baseline. |
| [`rigor-rbs-setup`](rigor-rbs-setup/SKILL.md) | Install community RBS for the project's gems (`rbs collection install`) so Rigor stops typing RBS-less dependencies as `Dynamic`. |
| [`rigor-ci-setup`](rigor-ci-setup/SKILL.md) | Wire Rigor into CI and surface diagnostics inline on the PR / MR (SARIF, GitHub Actions, GitLab Code Quality, reviewdog, …). |
| [`rigor-baseline-reduce`](rigor-baseline-reduce/SKILL.md) | Work an existing `.rigor-baseline.yml` down rule by rule — classify, fix or suppress, regenerate. |
| [`rigor-unused-adjudicate`](rigor-unused-adjudicate/SKILL.md) | Find dead code with `rigor unused` — establish what the report can see on this project, then adjudicate every row before proposing a deletion. |
| [`rigor-monkeypatch-resolve`](rigor-monkeypatch-resolve/SKILL.md) | Resolve `undefined-method` clusters from the project's own monkey-patches by wiring the defining files into `pre_eval:`. |
| [`rigor-editor-setup`](rigor-editor-setup/SKILL.md) | Wire `rigor lsp` into the editor (Neovim, VS Code, Helix, Emacs) for live diagnostics, hover types, and completion. |
| [`rigor-mcp-setup`](rigor-mcp-setup/SKILL.md) | Wire `rigor mcp` into an AI agent (Claude Code, Cursor, Cline, …) so it can call Rigor's read-only analysis tools. |
| [`rigor-protection-uplift`](rigor-protection-uplift/SKILL.md) | Close the type-protection holes `rigor coverage --protection` surfaces, under a double gate that keeps `rigor check` clean. |
| [`rigor-rbs-contract`](rigor-rbs-contract/SKILL.md) | Audit, repair, or extend RBS declarations as contracts — a gem's own `sig/`, an application's `sig/`, or a gem_rbs_collection entry. Changes rest on Rigor's proof or the library's documented behaviour, cited; a declared `void` stays unless the library documents a value. |
| [`rigor-plugin-tune`](rigor-plugin-tune/SKILL.md) | Re-match `Gemfile.lock` against the bundled plugin catalogue and enable the plugins for the project's current stack; verify with `rigor plugins --strict`. |
| [`rigor-plugin-author`](rigor-plugin-author/SKILL.md) | Author a Rigor plugin (in your own repo) to teach Rigor an application DSL, framework, or metaprogramming pattern. |
| [`rigor-plugin-review`](rigor-plugin-review/SKILL.md) | Review an existing plugin against the current authoring contract and produce a prioritized upgrade path — config defaults (ADR-40), the ADR-60 WD4 helpers, `node_rule` vs a hand-rolled walk, `dynamic_return` / `narrowing_facts`, doc freshness. |
| [`rigor-upgrade`](rigor-upgrade/SKILL.md) | Adopt a new Rigor version cleanly — diff diagnostics against the baseline, sort genuine new catches from sig-quality FPs, regenerate. |
| [`rigor-doctor`](rigor-doctor/SKILL.md) | Validate the setup is healthy — config resolves, plugins load, baseline is fresh, the analysis sees your code. |
| [`rigor-navigate`](rigor-navigate/SKILL.md) | **Before renaming, removing or re-signing a method or class**, read what defines it and what spells its name (`rigor definition` / `references` / `symbols`, experimental), and search past what the answer cannot see. No count licenses a deletion. |
| [`rigor-type-oracle`](rigor-type-oracle/SKILL.md) | **Before writing a type, ask Rigor.** Source every type from `rigor type-of` / `annotate` / `sig-gen` instead of from reading the code — RBS, inline `#:` / `# @rbs`, a Sorbet `sig`, a YARD tag, a doc sentence, a review comment. A gap (`Dynamic[top]`, `untyped`, a skipped method) is reported, never filled in. |

## Installing the skills

There are two channels, both reading this same `skills/` tree.

### A. Via the `rigortype` gem (once Rigor is installed)

The skills are bundled inside the gem. Browse and load them with the
`rigor skill` command:

```sh
rigor skill describe                   # recommend the next step for this project
rigor skill --list                     # name + absolute path of every bundled skill
rigor skill rigor-project-init         # print a skill's body to follow
rigor skill --full rigor-baseline-reduce  # body + all its references/, inline (complete)
rigor skill --path rigor-ci-setup      # just the SKILL.md path (for a Read tool)
```

### Why the skills don't go stale (陳腐化) — the thin-shell / live-core split

The routing brain lives in the gem (`rigor skill describe`, ADR-73). The
same principle is now applied to **each** skill's *body*: every skill
carries a **"First: load the version-current copy"** directive that points
the reader at the copy shipped with the **installed** Rigor —

```sh
rigor skill --full <name>   # this body + all its references/, current to your version
```

— rather than trusting a copy that may have been vendored into the repo
months ago (e.g. via `npx skills add`). Because a vendored SKILL.md is
frozen at install time but `rigor skill --full` always reads the gem, the
two diverge across upgrades and the directive makes an agent re-fetch the
current one. Version-coupled step detail (exact flags, config keys, rule
ids) lives in each skill's `references/` — served fresh by `--full` — so
the frozen shell stays stable while the practices stay current. The only
skill that must work *before* Rigor is installed is the entry point
`rigor-next-steps`, which therefore carries only the install bootstrap.

### B. Via [vercel-labs/skills](https://github.com/vercel-labs/skills) (works before Rigor is installed)

`npx skills` installs a skill straight from this repo into your project —
useful for dropping the entry point into a project that has not adopted
Rigor yet:

```sh
# Just the entry point (recommended):
npx skills add https://github.com/rigortype/rigor/tree/master/skills/rigor-next-steps

# Or the whole user-facing set (contributor skills under .claude/skills are
# hidden via metadata.internal, so this installs only the skills above):
npx skills add rigortype/rigor

# Try one without installing it:
npx skills use rigortype/rigor@rigor-next-steps | claude
```

Once installed, the entry-point skill takes over: it installs `rigor`
(following [`docs/install.md`](../docs/install.md)) and routes the rest
through `rigor skill describe`.

## Authoring / changing a skill

Keep each skill's `description:` accurate — `rigor skill describe` reads
it live for the catalogue, so a stale description shows up immediately.
Skills are packaged by the gemspec's `skills/*/SKILL.md` +
`skills/*/references/*.md` globs; a new skill directory is picked up
automatically. The authoring conventions for the contributor-side skills
are in [`.claude/skills/`](../.claude/skills/).

**New skills must carry the "First: load the version-current copy"
directive** (the thin-shell / live-core split above), so a vendored copy
re-fetches the current body via `rigor skill --full <name>`. Put
version-coupled step detail (exact flags, config keys, rule ids) in
`references/`, not the SKILL.md body, and keep the body to the stable
scaffold (goal, when-to-use, phase names, decision points). The exception
is `rigor-next-steps`, which must run before Rigor exists and so stays a
pure install bootstrap.
