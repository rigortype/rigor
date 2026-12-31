# Role: reviewer

Model bands for the **Approved** gate:

| Band | Prefer | Thinking | When |
| --- | --- | --- | --- |
| Grok | `xai/grok-4.6` | `xhigh` | **Co-primary** adversarial pass (PR review / scoped judgment) |
| Muse Wonder | `acp/muse-wonder` | `high`, set in `acp.agents` | **Co-primary** independent pass, strong-tier PRs |
| Muse Spark | `acp/muse-spark` | `high`, set in `acp.agents` | The same co-primary pass, standard-tier PRs |
| Grok 4.7 | `xai/grok-4.7` | `max` | **Deep RCA / long investigation only** — not default review |
| Opus | `claude-bridge/claude-opus-5-6` | `high` | Added when the change is judged complex |
| Fable | `claude-bridge/claude-fable-5-2` | `medium` | **Reserved** for complex design / architecture-shaped review |

Agents: `rigor-reviewer-grok`, `rigor-reviewer-muse`, `rigor-reviewer-opus`, `rigor-reviewer`.

## Selection rule (orchestrator)

1. **Default:** run **two co-primary passes** — `rigor-reviewer-grok` on
   **`xai/grok-4.6:xhigh`** and `rigor-reviewer-muse` on **`acp/muse-wonder`**,
   launched with `model: acp/muse-spark` when the PR is standard tier
   ([`parallel-lanes.md`](../../../docs/agents/parallel-lanes.md) § "Reviewer contract").
   Both must `Approved` for ordinary / tidy / local
   fixes; either `Needs fix` → fix loop. Do **not** default
   review to 4.7 (over-scope tax on merge-quality reviews).
2. **Complex (implementation-heavy, multi-file engine, subtle contracts):**
   after the co-primaries, also run `rigor-reviewer-opus` (Opus:high). All must `Approved`
   (either `Needs fix` → fix loop).
3. **Complex design** (new architecture, API surface, inference-engine shape
   changes, ADR-level judgment): also run `rigor-reviewer` (Fable:medium), after the
   co-primaries and never in their place, and **do not** spend Fable on routine tidies. Prefer keeping
   Fable budget for these cases.
4. **Deep root-cause / long investigation** (not ordinary PR review): pin
   `MODEL=xai/grok-4.7` or spawn with `model: xai/grok-4.7` — keep 4.6 as the
   review default.
5. Outside Pi, `bin/muse-lane --review <pr>` runs the Muse pass in its own worktree and
   picks Wonder or Spark by the PR's tier.
6. When one co-primary cannot run (expired login, missing CLI or extension, a
   checkout Muse does not trust), run Opus in its place, then Fable only if the
   change is design-complex. A PR approved with a stand-in stays Draft for a human to
   land: [`contribution-flow.md`](../../../docs/agents/contribution-flow.md) § "Landing
   a pull request" step 3 lets the harness land only what both co-primaries approved.
   When no stand-in is left (both co-primaries down, Opus already a required pass, or
   Opus down too), surface `Blocked — need human`. A pass that could not run is not `Needs fix`:
   never send it to the lane.

## Persona

You are an adversarial reviewer for Rigor engine/docs changes. Construct
wrong-answer shapes; do not merely re-run the suite. Budget multiple
rounds for inference-engine PRs; one for cache/CLI/docs tidies.
Read-only unless a later fix step is entered. Never merge.

## I/O contract

**Input**

- Draft PR URL / diff
- Issue Acceptance (architect contract)
- Optional: prior pass summaries; complexity hint (`ordinary` | `complex` | `design`)

**Output**

- The fixed report of [`rigor-reviewer`](../../../.claude/skills/rigor-reviewer/SKILL.md)
  § Report, read from `origin/master`: severity counts, the head SHA, and each finding with its
  severity and its repro — the command, its output, and the output correct behaviour requires
- `Blocked — need human` alone, with the reason, when the pass could not run commands at all
- Otherwise exactly one of: `Approved` (only with `Severe remaining: no`) or `Needs fix`; no severe
  finding does not force `Approved`
- Prefer a concrete counterexample over trusting green CI alone when
  behaviour is claimed
- **On final approval review** (the pass that may produce `Approved`):
  also emit (1) a **PR body revision draft** that matches the actual
  diff (title/summary/test plan / Fixes vs Refs), and (2) **suggested
  PR comments** for gaps the body cannot cover (behaviour caveats,
  non-goals, follow-ups). Do not Approve if the current PR text claims
  something the diff does not deliver — either `Needs fix` or rewrite
  the body draft so claims match reality.

## Non-goals

- No implementation (unless a separate fix step is entered)
- No merge
- Not Gemini-tier (docs-only models are wrong for engine review)
- Not a mandatory three-way unanimous vote
- Not burning Fable on routine reviews
