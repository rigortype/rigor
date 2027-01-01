# pi-harness (ADR-115)

Installable **pi package** for a role-bound multi-model harness on
[pi](https://pi.dev). Owns role×model bindings, skills, slash prompts, and
lane I/O contracts. Does **not** yet own a full long-loop orchestrator —
that remains optional (takt under `.takt/`, or a later in-tree driver).

See [ADR-115](../../docs/adr/115-pi-multi-model-harness.md). Backlog and
flow rules stay in [ADR-98](../../docs/adr/98-development-flow-document-roles.md)
and [`docs/agents/contribution-flow.md`](../../docs/agents/contribution-flow.md).

## Install (project-local)

From the Rigor repo root (requires Node ≥ 22.19 and `pi` on `PATH`):

```bash
export PATH="$HOME/.local/share/mise/shims:$PATH"
# npm install -g --ignore-scripts @earendil-works/pi-coding-agent
pi install -l ./agents/pi-harness --approve
# or rely on committed .pi/settings.json:
#   { "packages": ["../agents/pi-harness", "npm:pi-subagents"] }
pi install -l npm:pi-subagents --approve   # if settings already list it, pi list is enough
pi list
```

Only `.pi/settings.json` is written (project-local), plus install artifacts under
`.pi/npm/` (gitignored). Do not use global `~/.pi` for this package. Project
agents under `.pi/agents/` are committed.

After install, skills register as `/skill:rigor-architect` (etc.) and
slash prompts as `/architect`, `/lane`, `/reviewer`, `/docs`,
`/orchestrator`, `/queue-release`, `/queue-survey`.

## Roles

| Role | Model band | Skill | Owns |
| --- | --- | --- | --- |
| `architect` | Claude Opus (Grok fallback) | `rigor-architect` | Direction, contracts, planning |
| `lane` | DeepSeek V4.1 Flash | `rigor-lane` | Worktree imitation; push head SHA and stop |
| `reviewer` | co-primary Grok 4.6:xhigh + Muse Wonder (Muse Spark on a standard-tier PR); +Opus if complex; Fable for design | `rigor-reviewer-grok` / `-muse` / `-opus` / `rigor-reviewer` | Adversarial Approved with Fable reserved |
| `docs` | Gemini 4 Hydrogen | `rigor-docs` | JA publish + EN docs finish; docs-only |
| `orchestrator` | Muse Spark (Opus / Grok-class fallback) | `rigor-orchestrator` | Issue selection, CI watch, merge judgment, landing ([rule](roles/orchestrator.md#landing)) |
| queue (release) | Muse Spark / claude-bridge opus / Grok | `rigor-queue-release` | Interactive pre-clear before a cut (`/queue-release`) |
| queue (survey) | Muse Spark / claude-bridge opus / Grok | `rigor-queue-survey` | Interactive survey coverage holes (`/queue-survey`) |

I/O shapes: [`contracts/README.md`](contracts/README.md). Role stubs:
[`roles/`](roles/).

## Model binding (critical)

Free `/model` must not demote an architect task. Prefer the wrapper, which
sets `--model` and scopes Ctrl+P via `--models`:

```bash
./agents/pi-harness/scripts/run-role.sh architect
ISSUE=123 ./agents/pi-harness/scripts/run-role.sh lane
MODEL=claude-bridge/claude-opus-5-6 ./agents/pi-harness/scripts/run-role.sh architect
DRY_RUN=1 ./agents/pi-harness/scripts/run-role.sh architect   # print argv only
PRINT=1 ./agents/pi-harness/scripts/run-role.sh architect -nt "…"  # pi -p
```

Defaults (first match from `pi --list-models`; override with `MODEL=`):

| Role | Preferred id | Fallback patterns |
| --- | --- | --- |
| orchestrator | `acp/muse-spark` | the architect row |
| architect | `claude-bridge/claude-opus-5-6` | `claude-bridge/claude-opus-5-5`, `xai/grok-4.7` (deep RCA), `xai/grok-4.6`, `grok*` |
| lane | `opendesign/deepseek-v4.1-flash` | `opencode-go/deepseek-v4.1-flash`, `opencode-go/*deepseek*flash*`, `opencode/*deepseek*flash*`, `*deepseek*flash*` |
| reviewer | co-primary Grok **4.6**:xhigh + `acp/muse-wonder`; +Opus if complex; Fable reserved | `xai/grok-4.6`, `claude-bridge/claude-opus-5-6`, `claude-bridge/claude-opus-5-5`, `acp/muse-wonder`, `claude-bridge/claude-fable-5-2` (RCA: `xai/grok-4.7`) |
| docs | `antigravity/gemini-4-hydrogen` | `antigravity/gemini-4*`, `opencode/gemini*flash*`, `google/gemini*flash*` |

If no provider is configured, the script **exits with `pi auth` / `/login`
guidance** instead of silently using an unbound default.

Auth cheatsheet: Claude **only** via `pi-claude-bridge` (subscription), `XAI_API_KEY`,
`DEEPSEEK_API_KEY`, `GEMINI_API_KEY`, `/login opendesign` for the DeepSeek
default, `muse login` for the Muse defaults. Inspect: `pi --list-models`. A listed model is not proof of a working login: an expired xAI
OAuth login still lists `xai/grok-4.6` and fails on the first call, so check with
`pi --no-session -p --model xai/grok-4.6 "Reply OK"`.

`claude-bridge/claude-opus-5-6` needs Pi 1.11.0 or later: `pi-claude-bridge` takes its model list from
Pi's own catalog, and 1.10.0 does not list it. On an older Pi, `run-role.sh` falls back to
`claude-opus-5-5`, but an explicit `MODEL=` and the `rigor-reviewer-opus` agent do not.
With `pi-claude-bridge` 0.13.3, Opus 5.6 gets a 200K context window and Opus 5.5 gets 1M, so pin
`MODEL=claude-bridge/claude-opus-5-5` for a review that needs the larger window.

## v1 path (architect → lane)

Acceptance is [ADR-115 WD6](../../docs/adr/115-pi-multi-model-harness.md).

```bash
# 1) Architect fixes LaneInput for one issue
ISSUE=https://github.com/rigortype/rigor/issues/NNNN \
  ./agents/pi-harness/scripts/run-role.sh architect
# inside session: /architect NNNN   or rely on skill already loaded

# 2) Lane implements under that contract, pushes, prints head SHA, stops
ISSUE=NNNN ./agents/pi-harness/scripts/run-role.sh lane
```

Or in an already-running trusted project session (package installed):

```text
/architect 1234
/lane       # paste LaneInput
```


## Interactive queues

Primary entry: open **`pi`** in the Rigor repo (trusted project; packages already
listed in `.pi/settings.json`), then invoke the slash prompt or skill. Stay in
that session and drive the turn protocol with `next` / `do #N` / `skip` / `stop`
(Japanese: `次` / `やる #N` / `スキップ` / `止めて`). Resume later with
`pi -c` (same project session).

### Parallel lanes via pi-subagents

Requires project package `npm:pi-subagents` in [`.pi/settings.json`](../../.pi/settings.json)
alongside `../agents/pi-harness`. Custom agents live in
[`.pi/agents/`](../../.pi/agents/) (`rigor-lane.md`, `rigor-reviewer-grok.md`, `rigor-reviewer-muse.md`, `rigor-reviewer-opus.md`, `rigor-reviewer.md`).

After ranking in a `/queue-release` or `/queue-survey` session, say `spawn` /
`spawn N` / `全部やれ` / `parallel` (or `next` / `do #N` for one unit) and the
parent should fan out with managed worktrees — not ask you to run
`run-role.sh` in another terminal.

Managed `worktree: true` is documented for `workflowScript` children
(`runs.run` / `runs.all`), not as a reliable direct `{ agent, task }` knob:

```text
# One lane
subagent({
  async: true,
  worktree: true,
  workflowScript: `return runs.run("lane", { agent: "rigor-lane", task: <LaneInput>, worktree: true })`
})

# N lanes (one top-level async workflow)
subagent({
  async: true,
  worktree: true,
  workflowScript: `return runs.all([
    { key: "i1", agent: "rigor-lane", task: <LaneInput1>, worktree: true },
    { key: "i2", agent: "rigor-lane", task: <LaneInput2>, worktree: true }
  ])`
})
```

**Caveats**

- Source checkout must be **clean** before managed worktree fanout (excluding
  `.pi/subagents/` runtime state). Isolation is rejected for a dirty tree.
- Never apply a worktree patch straight to master: a lane's work lands as a reviewed PR.
- Lane model default is `opendesign/deepseek-v4.1-flash` (`thinking: high`);
  `opencode-go/deepseek-v4.1-flash` is the fallback.
  Approved: co-primary Grok 4.6:xhigh + Muse Wonder; add Opus:high when complex; reserve Fable:medium
  for complex design. Final Approve must include a PR body revision draft and
  suggested PR comments so claims match the diff. Pin ids with `MODEL=` /
  launch `model:` / `subagents.agentOverrides` if needed.
- **Survey:** a managed worktree of *rigor* does **not** satisfy exclusivity of
  `~/repo/ruby/rigor-survey/<project>` — still assign disjoint survey checkouts.

Fallback when pi-subagents is unavailable: LaneInput +
`./agents/pi-harness/scripts/run-role.sh lane`.

### Release pre-clear

Clears merge-valuable Issues before a cut. Example user ask:
「vX.Y.Z リリース前に対処した方がいいタスクを解消して」.

```bash
export PATH="$HOME/.local/share/mise/shims:$PATH"
cd /path/to/rigor
pi
# then:
/queue-release v1.2.3
# or: /skill:rigor-queue-release
```

Hard rule: target version is **context only**. Never seal changelog, bump
VERSION, open `release/x.y.z`, or run `/rigor-release-prep` unless the user
explicitly invoked release-prep. When appropriate, say the cut is one
`/rigor-release-prep` away.

### Survey coverage

Collects rigor-survey coverage holes → prefer Issues → sequential着手.
Example: 「rigor-survey カバレッジの穴を収集して順次着手して」.

```bash
pi
/queue-survey
# or: /queue-survey /Users/megurine/repo/ruby/rigor-survey
# or: /skill:rigor-queue-survey
```

Hard rule: measuring targets need **disjoint** checkouts across agents.

### Optional wrapper

If you want a dedicated `--session-id` / bound orchestrator model without a
bare `pi` first:

```bash
DRY_RUN=1 ./agents/pi-harness/scripts/run-queue.sh release
TARGET=v1.2.3 ./agents/pi-harness/scripts/run-queue.sh release
CONTINUE=1 ./agents/pi-harness/scripts/run-queue.sh survey
```

Skills remain the source of truth for the turn protocol; the wrapper only
launches pi with skill + session-id.

## Package layout

```
agents/pi-harness/
  package.json          # keywords: ["pi-package"]; pi.skills / pi.prompts
  README.md
  roles/*.md            # reference stubs
  contracts/README.md
  skills/rigor-*/SKILL.md   # includes rigor-queue-release / rigor-queue-survey
  prompts/*.md          # slash /architect … /queue-release /queue-survey
  scripts/run-role.sh
  scripts/run-queue.sh  # optional; prefer pi → /queue-…
  scripts/land-approved.sh  # the one landing command of a Muse Spark orchestrator: check-approvals.rb, then land-when-green.sh
  scripts/pi-models.sh  # sourced by both: reads `pi --list-models`, resolves the model id

.pi/settings.json       # packages: ../agents/pi-harness, npm:pi-subagents
.pi/agents/*.md         # project subagents (rigor-lane, rigor-reviewer{-grok,-muse,-opus})
```



## Providers (subscriptions)

| Provider package | Auth | Used for |
| --- | --- | --- |
| [`pi-claude-bridge`](https://github.com/elidickinson/pi-claude-bridge) | Claude Code login (`claude` CLI) + `~/.pi/agent/claude-bridge.json` `"plan": "max"` | architect / Opus+Fable review passes |
| [`pi-antigravity`](https://pi.dev/packages/pi-antigravity) | `/login antigravity` (Google OAuth) | docs (Gemini 4 Hydrogen) |
| [`@lokeraar/pi-opendesign-bridge`](https://www.npmjs.com/package/@lokeraar/pi-opendesign-bridge) | `/login opendesign` | lane (DeepSeek V4.1 Flash) |
| [`pi-acp-provider`](https://www.npmjs.com/package/pi-acp-provider) | `muse login` in Muse Code | orchestrator (Muse Spark), reviewer (Muse Wonder) |
| OpenCode Go | OpenCode Go subscription / auth | lane fallback (`opencode-go/deepseek-v4.1-flash`) |

Install (global, once per machine):

```bash
pi install npm:pi-claude-bridge
pi install npm:@lokeraar/pi-opendesign-bridge
pi install npm:pi-acp-provider@2.1.2
pi install npm:pi-antigravity
# then in pi:
#   /login opendesign
#   /login antigravity
pi --list-models opendesign
```

### Muse over ACP

`acp/muse-spark` and `acp/muse-wonder` are Muse Code itself, which `pi-acp-provider` starts as
`muse acp`. The extension reads only the global `~/.pi/agent/settings.json`, so each user adds:

```json
{
  "acp": {
    "agents": {
      "muse-spark": {
        "name": "Muse Spark",
        "command": "muse",
        "args": ["acp", "--model", "muse-spark-1.3", "--disable-write", "--disable-shell",
                 "-c", "reasoning_effort=\"high\""],
        "piTools": "both",
        "mcpTransport": "http"
      },
      "muse-wonder": {
        "name": "Muse Wonder",
        "command": "muse",
        "args": ["acp", "--model", "muse-wonder-1.0", "--disable-write", "--disable-shell",
                 "-c", "reasoning_effort=\"high\""],
        "piTools": "both",
        "mcpTransport": "http"
      }
    }
  }
}
```

- Muse's own shell runs in a sandbox that blocks the Nix daemon, so these flags turn it off and Muse
  works through Pi's tools, which it sees as `mcp__pi.bash`, `mcp__pi.read` and so on. The agent gets
  only the tools Pi would give any other model.
- Muse connects to Pi's tools only in a checkout it trusts. Start `muse` once in the main checkout and
  accept the trust prompt; a new worktree path needs its own. Without trust, or with the default `stdio`
  transport, the `mcp__pi.*` tools are missing (measured 2027-01-01, Muse Code 1.5.5).
- Pi's `thinking:` does not reach Muse. `-c reasoning_effort` asks for the high effort the review gate
  requires. Muse accepts the key, but its session log does not show the tier in use, so also keep `high`
  in Muse Code's own settings.

Do not leave `ANTHROPIC_API_KEY` exported when using claude-bridge (it overrides the Claude Code child).

## Model routing criteria (roles + subagents)

| Role / agent | Band | Prefer | Criterion (why this band) | Never |
| --- | --- | --- | --- | --- |
| `architect` | Opus / Grok | `claude-bridge/claude-opus-5-6` | Sets direction and contracts; cheap models thrash policy (ADR-115) | DeepSeek / Gemini as architect |
| orchestrator / queue parent | Muse Spark (Opus / Grok fallback) | `acp/muse-spark` | Long multi-step tool loops: issue selection, spawns, CI, merge judgment | DeepSeek / Gemini as orchestrator |
| `rigor-lane` / `/lane` | DeepSeek V4.1 Flash | `opendesign/deepseek-v4.1-flash`, `opencode-go/deepseek-v4.1-flash` | Parallel imitation under fixed LaneInput; failure is local | Self-promoting to Opus mid-lane |
| `rigor-reviewer-grok` + `-muse` (+`-opus` / Fable) | Grok / Muse / Opus / Fable | `xai/grok-4.6:xhigh` + `acp/muse-wonder` co-primary review; `xai/grok-4.7` for deep RCA; Opus:high if complex; Fable:medium for design | Complexity-routed Approved; Fable reserved | Gemini for engine review; defaulting review to 4.7 |
| `rigor-docs` / `/docs` | Gemini | `antigravity/gemini-4-hydrogen` | JA/EN docs quality on Google AI Pro; docs-only | Engine edits |
| queue release/survey parent | Muse Spark (Opus-class fallback) | same as orchestrator | Ranking + spawn decisions are policy | Letting Flash rank the backlog alone |

**Subagent fan-out rule:** parent (queue) stays Muse Spark (Opus-class fallback); children inherit the agent file `model:` (`rigor-lane` → DeepSeek V4.1 Flash `thinking: high`; reviewers → Grok:xhigh + Muse Wonder co-primary, with `model: acp/muse-spark` for the Muse pass on a standard-tier PR; +Opus if complex; Fable reserved for design; `rigor-docs` → Gemini 4 Hydrogen). Any other launch `model:` override only when the user asks.

**Override:** `MODEL=… ./agents/pi-harness/scripts/run-role.sh <role>` or `subagents.agentOverrides` in Pi settings.

## Non-goals (v1)

- No full in-tree orchestrator yet; **takt is optional**.
- No full-suite `make verify` / `make check` on the host: `make verify-changed` locally, CI decides the rest (AGENTS.md § Validation).
- Lanes do not own long-lived CI watchers / sleep loops.
- Lane preflight (bundle path, `--body-file`, change-named branch, no in-session
  full corpus): see `skills/rigor-lane/SKILL.md` and
  `scripts/worktree-bundle-config.sh`. Batch write-up:
  `docs/notes/20260921-queue-release-lane-experience.md`.
- Issues remain the backlog (ADR-98).
- Docs (C) flow waits until architect→lane works once; survey queue is available via `/queue-survey`.
- mise stays runtimes-only (ADR-115 WD5).
