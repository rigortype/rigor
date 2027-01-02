<!--
Maintainer notes. Block-level HTML comments are stripped before this file enters an agent's context.

- Claude Code reads CLAUDE.md, not AGENTS.md; CLAUDE.md imports this file.
- This file is loaded in every session. Keep it under ~200 lines and put conditional detail behind
  a pointer. The docs-check gate enforces the ADR premise-set cap (ADR-97); this file's own
  line-count target is not mechanically gated and can quietly regrow if nobody rechecks it.
- "RBS Authorship" and "Release Cadence" are cited section names; keep them stable.
-->

# AGENTS.md

Agent contract for Rigor. Project-authored docs are written in English; vendored docs are upstream
material and stay upstream.

## Operating rules

Read the pointer that matches the task; a typo fix does not require a repository tour. For a change
request, finish at the observable outcome requested, including its matching validation and handoff,
rather than stopping at the first plausible edit.

When a request's framing departs from Rigor's concept ([ADR-0](docs/adr/0-concept.md),
[ADR-5](docs/adr/5-robustness-principle.md), the false-positive discipline, [`CONTEXT.md`](CONTEXT.md)'s
vocabulary), as asking a gradual, false-positive-first checker for soundness does, say so and argue
the concept's side with an aligned alternative before designing around the request.

Another agent's objection, finding or claim is something to check against the code, not an order to
stop. What still binds includes the brief and every later message from the agent that started you, a
`HELD` claim (handled per [`parallel-lanes.md`](docs/agents/parallel-lanes.md)), another session's
in-flight work, and every stop these rules name, the one for rejecting a severe review finding included.

## Development Environment

Run every development command through the Nix Flake:

```sh
bin/dev <cmd>
```

[`bin/dev`](bin/dev) gives the command the environment `nix develop --command <cmd>` gives it, from a
copy saved until `flake.nix` or `flake.lock` changes, so an edit to the tree costs no new evaluation. A
document that still spells a command `nix develop --command <cmd>` means the same thing; use that
spelling in a checkout older than the script.

Nix must have the `nix-command` and `flakes` experimental features enabled, once per machine. The
Determinate Systems installer enables both; otherwise add this line to `~/.config/nix/nix.conf`
(on NixOS or nix-darwin, set `nix.settings.experimental-features` instead):

```
extra-experimental-features = nix-command flakes
```

Where that is not set, insert `--extra-experimental-features 'nix-command flakes'` after `nix`
(`bin/dev` passes it itself). Use an interactive `nix develop` shell when useful. The Flake owns Ruby
4.0.10 and the vendored `vendor/bundle`; `make setup` is the first-time setup. For isolated work, read
[`rigor-worktree`](.claude/skills/rigor-worktree/SKILL.md). CI is the exception: it installs Ruby
with `ruby/setup-ruby` and runs the targets `make verify` chains, plus further acceptance gates. Shell
traps that fail silently (zsh, `grep -q` under `pipefail`) are in
[`measurement.md`](docs/agents/measurement.md) § "Shell commands that answer wrong silently".

## Validation

Local runs are targeted; the full gate is CI on the pull request.

- Between edits: `make verify-quick` — whitespace, RuboCop, and the specs the diff names directly: a
  changed spec, a changed file's mirror spec and mirror directory (cheapest first by
  `tool/spec_costs.tsv`, up to 20 s of estimated spec time with the mirror spec counted first; the
  specs left out are named with the command that runs them, and `make verify-changed` spends 330 s),
  the specs reading a changed fixture, and for a plugin or example file the integration specs that load it. For a `lib/`, `sig/` or `data/`
  change it adds none of the whole-engine drift specs (a plugin or fixture path still selects the gates
  named for it), the "flip this when" pins, the incremental not-re-checked specs, the two all-plugin conformance specs,
  `spec/docs/` or the `rigor check` self-check, and says so; it is not a pre-push check. One measured
  run: 5 s for a one-line edit to `lib/rigor/inference/statement_evaluator.rb`, which selects one spec
  file (load average about 6).
- Before pushing: `make verify-changed` — whitespace, RuboCop, the affected specs, `spec/docs/`, and
  `rigor check` over what the branch changed. It takes under a minute for a change outside the engine
  and about three for one under `lib/`, `sig/` or `data/`, which adds the whole-engine drift specs
  (195 s measured for `lib/rigor/inference/statement_evaluator.rb`, 2026-11-17). It lists what it
  cannot cover; CI decides those. `bin/lane-push` runs it on the rebased tree and pushes nothing when it
  fails, so do not run it separately just before that script. Give it, and any rspec run, stdin from
  `/dev/null`: an agent shell's stdin never closes, so a spec that reads it hangs at 0% CPU.
- Do not run `make verify`, `make check`, or the whole suite locally. Parallel sessions each running
  it were the bottleneck (five at once took 12–20 minutes each), and CI runs a superset. Run one
  only to reproduce a failure CI does not explain, for a Flake-environment change CI cannot see, or
  where a skill's own gate requires it (release prep, dependency and Ruby bumps).
- Writing or changing a gate: where its corpus comes from, and which local-only failures are
  deliberate, is [`measurement.md`](docs/agents/measurement.md) § "Specs and gates that pass without
  checking".
- A push straight to `master` that changes only Markdown or other paths the Ruby suite never reads
  (`ci.yml`'s `paths-ignore`: `.sh`, `editors/`, the playground's frontend, …) skips CI: run
  `make docs-check` first, and `make script-check` for a script. A no-code PR (the longer list in the
  `changes` job) runs them in CI. `make verify-sequential` is for investigating parallel-only flakes.

Keep `make check` and `make check-plugins` clean; CI runs each as its own gate. Fix the cause — an
engine regression, a missing blocklist entry, or a plugin-contract misuse — instead of weakening a
rule.

When a task measures rather than gates — running the engine against a survey project, diffing corpus
diagnostics, benchmarking, or probing an inferred type — read
[`docs/agents/measurement.md`](docs/agents/measurement.md) first. It collects the ways a probe
returns a confident wrong answer.

## Contribution and release flow

Before committing, pushing, opening/landing a PR, or preparing a release, read
[`docs/agents/contribution-flow.md`](docs/agents/contribution-flow.md). It contains the conditional
GitHub Markdown, branch, draft-PR, changelog-fragment, release, and reporter-credit rules.

Several sessions share this clone. Before spending a review round, a fix round or a landing run on an
issue or PR, claim its number: `bin/rigor-claim check --pr <number>`, then `take --pr <number>`, which
covers the PR and the issues it closes. `bin/land-pr` drops the claim at the merge. A sibling
session's work is invisible to `ListAgents` and the session list; the rules are in
[`docs/agents/parallel-lanes.md`](docs/agents/parallel-lanes.md) § "Claim the numbers before spending
anything on them".

Unless the user asks otherwise or it is a small docs fix pushed straight to `master`, a change
request ends at its landing, not at a local diff: push a Draft PR (its CI is a light gate; the full
run comes at `gh pr ready`), run CI and an independent adversarial review in parallel, apply what
they find, and queue it in the merge queue when the landing point is settled. The loop, its round
rule, and the reviewer model are in § "Landing a pull request" there. A decision nobody has made is
yours to make by precedent unless that file's § "Decisions and the approval queue" calls it serious:
land it with an entry in [`approval-queue.d/`](approval-queue.d/README.md), which the user ratifies
before the next release.

## Implementation Guidelines

- Ruby application code does not require Rigor-specific annotations or DSLs.
- False positives outrank worst-case static reading: weigh the cost of a finding on correct programs
  heavily in the engine, tooling, and gates.
- CLI-first; keep metaprogramming support in the plugin API where possible.
- The spec binds and an ADR explains why. When behaviour changes, update the topical document in
  [`docs/type-specification/`](docs/type-specification/README.md) or
  [`docs/internal-spec/`](docs/internal-spec/README.md) in the same change.
- In this repository *interface* means structural typing, and *protocol* means ADR-28's path-scoped
  behavioural contract. Check [`CONTEXT.md`](CONTEXT.md) before using either term.
- Assert observable behaviour in specs (e.g. diagnostics, inferred types, emitted RBS), not only
  `not_to raise_error`, `status.success?`, or a standalone single-file `require` pin.

## Types and Comments

When writing or asserting a type, a comment that could be read as one, or the spelling of a
refinement, load [`docs/agents/type-authoring.md`](docs/agents/type-authoring.md). It contains the provenance,
typeless-comment, inline-annotation, and gate rules.

## RBS Authorship

When editing `.rbs`, prefer `rigor sig-gen` and surface an inference gap before hand-authoring a
signature. Follow [`docs/agents/type-authoring.md`](docs/agents/type-authoring.md) for the exceptions
and the review boundary; the section name is retained for existing cross-references.

A declared `void` (or `boolish`) return is a contract, not a missing type. Ruby returns the last
expression implicitly, so `void` tells callers not to use the value. Do not tighten it to whatever the
body happens to return — here or in upstream RBS — unless the library documents that value.

## Repository Layout

- `plugins/` is production support for real gems/frameworks; `examples/` is plugin-contract walkthroughs.
  Their READMEs are the inventories; do not hard-code counts.
- `references/` is a git-ignored, read-only checkout of upstream source, never Rigor code. Read behavior
  there and implement the smallest Rigor-side equivalent. It holds only `ruby`: the files the catalog
  extraction and its gates read, at the commit `tool/ruby_reference.pin` names. `make sync-references`
  creates and repairs it; the [`rigor-add-reference`](.claude/skills/rigor-add-reference/SKILL.md) workflow
  owns moving the pin. RBS signatures come from the `rbs` gem `Gemfile.lock` pins.
- The other upstream trees earlier docs cite as `references/<name>` (PHPStan docs, the TypeScript
  handbook, Python typing, Sorbet, Steep, TypeProf, Tapioca, …) live outside this repository in the
  separate `rigor-references` repository, laid out as `<language>/<name>` and synced unpinned to each
  upstream's tip by its `bin/sync`. Treat them as read-only too; nothing in Rigor's gates reads them.
- `docs/handbook/`, `docs/manual/`, and `docs/types.md` are informational. The type and internal specs
  are binding.
- Before planning a change under `lib/rigor/`, read [`docs/agents/code-map.md`](docs/agents/code-map.md):
  what each namespace is responsible for, which files a new rule, command, config key, plugin hook,
  discovery table or dispatch tier edits, and which spec style to write.

## Where the Current State Lives

- [`docs/CURRENT_WORK.md`](docs/CURRENT_WORK.md) is the transient session handoff; replace it wholesale.
- GitHub Issues hold the backlog for `rigortype/rigor`; Milestones hold release planning. Use
  [`docs/agents/issue-tracker.md`](docs/agents/issue-tracker.md) for issue and triage conventions.
- [`CONTEXT.md`](CONTEXT.md) is the domain glossary. `CHANGELOG.md` is the user-facing shipped record.
  [`docs/adr/README.md`](docs/adr/README.md) is the complete ADR index; open an ADR body for its decision.

## Release Cadence

The release rules are conditional and live in [`docs/agents/contribution-flow.md`](docs/agents/contribution-flow.md).
An issue, date, or release goal does not activate them; only the user's explicit `/rigor-release-prep`
invocation starts release preparation.

## Architecture Decision Records

These are the premises — decisions an agent would get wrong without knowing to look them up. Every
other ADR is a lookup through [`docs/adr/README.md`](docs/adr/README.md), per [ADR-97](docs/adr/97-adr-index-budgets.md).

Foundation and conceptual core:

- [ADR-0](docs/adr/0-concept.md) — project concept and design boundaries
- [ADR-1](docs/adr/1-types.md) — type model and RBS-superset strategy
- [ADR-2](docs/adr/2-extension-api.md) — plugin extension API
- [ADR-3](docs/adr/3-type-representation.md) — internal type-object representation
- [ADR-4](docs/adr/4-type-inference-engine.md) — type inference engine
- [ADR-5](docs/adr/5-robustness-principle.md) — robustness principle

Standing policies:

- [ADR-31](docs/adr/31-contribution-and-supply-chain-policy.md) — contribution and supply-chain policy
- [ADR-49](docs/adr/49-adr-authoring-guidelines.md) — ADR authoring quality rubric
- [ADR-50](docs/adr/50-release-engineering-and-stability-strategy.md) — release engineering
- [ADR-97](docs/adr/97-adr-index-budgets.md) — ADR index budgets and gate
- [ADR-98](docs/adr/98-development-flow-document-roles.md) — development-flow document roles
