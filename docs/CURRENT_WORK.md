<!--
The session handoff (ADR-98). It answers ONE question: what should the next session do?

- REPLACE this file's content when you take work across the finish line; never append under it.
  Anything that would outlive two sessions does not belong here: backlog → a GitHub issue
  (docs/agents/issue-tracker.md), operational pitfalls → the workflow's skill, decisions → an ADR,
  measurements → docs/notes/, shipped → CHANGELOG.md.
- Hard cap: 120 lines, enforced by spec/docs/agent_index_spec.rb. Compress, do not append.
- Verify a claim before carrying it forward, by the thing that decides rather than a proxy —
  including claims in THIS file. Three sessions running, its own pointers have been wrong.
-->

# Current Work — Session Handoff

Transient; replaced wholesale. Backlog lives in GitHub Issues, release planning in Milestones.
If this file disagrees with an ADR, the CHANGELOG, or an issue, this file is the one that is wrong.

## State at 2027-01-02: preparing v0.5.2

`v0.5.1` shipped on 2026-12-22. Since `v0.5.1`, Ruby 4.1 host support, `prism` 2.3 and `rbs` 4.4.1
support, agent navigation commands (`rigor definition`, `rigor references`, `rigor symbols` + MCP
tools), `call.block-not-accepted`, `call.deprecated-string-crypt`, and control-flow / inference /
effects / RBS fixes have landed on `master`.

- `approval-queue.d/` holds only `README.md` (no pending unratified entries).
- `changelog.d/` holds the `v0.5.2` fragments waiting to be consolidated (`added/`, `changed/`, `fixed/`).

## Next

1. Land the `v0.5.1..HEAD` docs sync on `master` (keep exact version pins at `0.5.1` until release prep bumps them).
2. Run `/rigor-release-prep` in a fresh `bin/rigor-worktree release/0.5.2 origin/master` worktree to consolidate `changelog.d/` into `CHANGELOG.md`, bump `Rigor::VERSION` and pins, run the release gate, and cut `v0.5.2`.
