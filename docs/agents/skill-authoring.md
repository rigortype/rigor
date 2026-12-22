# Authoring a skill in this repo

Two trees, two audiences. Each `SKILL.md`'s `description:` is the routing surface; do not maintain a
second catalogue of triggers.

- [`.claude/skills/`](../../.claude/skills/) contains contributor workflows. They assume this repo's
  `Makefile` and layout and carry `metadata.internal: true`.
- [`skills/`](../../skills/) contains user-facing workflows. They use only the public `rigor` CLI; no
  `make` targets, repository paths, or Flake commands. The two trees may share a name while serving
  different readers.

Third-party plugin authors are routed out of the monorepo — see `rigor-plugin-author` Phase 0.5 and
[ADR-31](../adr/31-contribution-and-supply-chain-policy.md) WD2/WD4.

## Description

Keep the description short enough to route from metadata alone: state the action, the concrete event or
artifact that triggers it, and only the non-obvious boundary that routes elsewhere. Prefer one or two
sentences over a catalogue of examples, implementation details, or exact flags. A trigger should name
the task this skill owns, not every task in its neighborhood; an anti-trigger is useful when two skills
could plausibly match.

Treat the description as a pointer, not a mini-procedure. Put exact commands, version-coupled values,
long examples, and branch-specific steps in the body or a conditional `references/` file. The body should
be the stable workflow spine: goal, phases, decision points, and an observable completion criterion.
When a skill has multiple branches, route to the relevant reference instead of loading every branch.

## The `waza` review

A change to a skill ships only after a `waza` review, in addition to the adversarial review in
[`contribution-flow.md`](contribution-flow.md) § "Landing a pull request". The agent reviewer reads the
change against the repository; `waza` reads the skill as the routing and instruction surface an agent
follows. Any change to a skill therefore takes a PR; only a typo-class fix (spelling, a broken link
target) may go straight to `master`, after a local `waza check`. Deleting a skill needs no `waza` run.

Which commands run depends on what changed, in either skill tree:

| Changed | Run |
| --- | --- |
| `SKILL.md` | `waza check <skill-path>` and `waza quality <skill-path> --model <judge>` |
| only `references/`, `scripts/`, or `evals/` | `waza check <skill-path>`. `waza quality` reads only `SKILL.md`, so it would score text the PR did not touch; the adversarial review carries the content. |

A mechanical sweep across many skills runs `waza check` on each and `waza quality` on one
representative skill, named in the PR comment. A sweep is mechanical only when it changes no
`description:` and no instruction wording — paths, links, formatting. A sweep that rewrites
descriptions or instructions runs `waza quality` on every changed `SKILL.md`.

`waza quality` needs a GitHub Copilot login and the Flake's waza at 0.38.7 or later; waza 0.31.0
returns `parsing judge response: no JSON found` for every judge. Pick the strongest judge `waza models`
lists that answers. If a named judge fails on the Copilot side (`model.call_failure` under `--debug`),
fall back to `--model auto`; record which judge ran. The judge is non-deterministic and scores the same text
differently run to run, so read its feedback, not its number.

When the Flake's `waza` fails on the Copilot side for every judge tried, `auto` included, a fresh Claude
subagent on the current Opus or Fable stands in as the judge. The error text does not tell that apart
from a `waza` that is too old: `--debug` must show `model.call_failure`, and the newest log under
`~/.copilot/logs/` names the cause (`quota_exceeded`, for example). A failed login counts too. The
stand-in must not have written or reviewed the change, nor inherit the context of an agent that did. It
reads each `SKILL.md` that `waza quality` would have scored, as an agent would meet it, and scores the
same five dimensions from 1 to 5 with specific feedback: clarity, completeness, trigger precision,
scope coverage, and anti-patterns. The same judge may re-score after a fix round. The PR comment says
that it is a stand-in, names the model, and quotes the Copilot-side cause; its scores are not comparable
with `waza`'s. The stand-in never replaces `waza check`, which needs no Copilot.

Triage the output with the adversarial review's findings:

- Only two sections of `waza check` bind: "Spec Compliance" and "Links". A failure there is a
  defect; fix it. The ❌ lines under Compliance Score, Token Budget, Advisory Checks, and the overall
  verdict are publication-profile advisories and follow the next rule. A link check that fails for
  lack of network is "`waza` cannot run", not a defect. Neither is `link escapes skill directory` in
  `.claude/skills/`, where pointing into the repository is what these skills are for: nine of the
  fifteen do it. What `waza` reports under Links for such a link is only that it leaves the skill's
  directory — it stops there and never resolves the target, so a renamed ADR reads exactly like a
  healthy link. `spec/docs/link_integrity_spec.rb` resolves them instead — over `.claude/skills/`,
  `skills/`, and the three internal trees that carry the same exemption because they point into this
  repository for the same reason (`agents/pi-harness/`, `.pi/`, `.takt/`) — and `make docs-check`
  runs it. A link that stays inside the skill directory is `waza`'s to check, and
  a missing target there is a defect. In `skills/`, a `SKILL.md` or its `references/` may not link
  into the repository at all, for the reason at the top of this file, whether or not `waza` flags
  it.
- `waza quality` output, or its stand-in's, is advisory and never severe on its own. Adopt an item only when it identifies
  a real defect independent of the agentskills.io publication profile; Rigor's comprehensive workflows
  do not need to be reshaped for its token budget or labels, and a low completeness score for detail
  kept in `references/` is the progressive disclosure this guide asks for. The adversarial reviewer
  may promote an item to severe. See [ADR-81](../adr/81-skill-set-optimization.md) for the standing
  calibration.
- Re-running `waza` after a fix round is part of that round's delta review, not a separate round, and
  never opens one by itself.

Post the commit scored, the judge, the scores, and what you adopted or rejected, with reasons, as a
PR comment. If `waza check`
cannot run, `waza quality` fails for any other reason, or the stand-in cannot run, say so in the PR and
leave it Draft.
A session where they run clears it by running the review and posting the comment; the review is never
skipped silently.

Never run `waza dev --auto`: it injects boilerplate that is often false. The hand-written `name:` and
`description:` pair is the binding surface.

## Testing a description's routing without a nested login

`skill-creator`'s `run_eval` / `run_loop` and `waza dev --copilot` need a working nested `claude -p`
or Copilot login. Without one they fail in misleading ways: `run_loop` scored every query "not
triggered" and then crashed (September 2026, building `rigor-worktree`). The fallback that works is a
routing classification by independent subagents:

- give each of three subagents every skill's `name:` and `description:` and the query set, and ask
  which one skill, if any, each query would make an agent consult;
- count the fire rate per query (0 to 3; a majority counts as fired);
- keep the query set adversarial, with near-misses that belong to a sibling skill, since the judges
  know it is a routing test and score cleaner than production.

`run_loop` never writes `SKILL.md`: it prints the best description as JSON, which you apply by hand.
It also finds the project root from the current directory, not from `--skill-path`, so run it from the
repo root, and move the real skill aside for the run or `run_eval` reads a false negative;
[`rigor-worktree/evals/README.md`](../../.claude/skills/rigor-worktree/evals/README.md) shows the
invocation and why.
