# TAKT workflows (Rigor)

Project workflows for evaluating ADR-115 long quality-stable loops.

## `rigor-ready-for-agent`

Flow: **plan → develop → ship (Draft PR)**. The lane ends at the Draft PR. Waiting for CI, the
independent adversarial review and the landing belong to the coordinator
([`parallel-lanes.md`](../docs/agents/parallel-lanes.md) steps 6 to 8): a model-run CI watch aborted
lanes whose CI was only still running, and the in-lane review did not replace the independent one.

```bash
agents/pi-harness/scripts/takt-enqueue.sh 2576 2742   # one task per issue, issue text embedded
takt run                                               # needs TAKT_ANTHROPIC_API_KEY
agents/pi-harness/scripts/takt-status.sh -l            # live table
agents/pi-harness/scripts/takt-ledger.sh               # per-task outcome and failed step
```

After the review of a lane's PR:

```bash
agents/pi-harness/scripts/takt-lane-push.sh <worktree>         # push a fix-up commit from the lane's worktree
agents/pi-harness/scripts/land-when-green.sh <pr> <full-sha>   # gh pr ready, wait for the full CI, then bin/land-pr; run in the background
```

`land-when-green.sh` lands only through a clean full run. When that run's "Engine allocations
(advisory)", "Mastodon diagnostics (advisory)" or type_of shadow warns, or one has no verdict, it stops with exit 6 and the run's link: read the job summary,
and land by hand with `bin/land-pr` if the warning is answered or accepted. After exit 4, 5 or 6 the
PR stays ready, so each fix push costs a full run.

CI runners, not lanes or reviews, bound the throughput (about one full CI run flows at a time), so
the intake is pull-based:

- `takt-enqueue.sh` refuses while open `takt/` PRs plus unfinished tasks plus the new ones exceed
  `TAKT_MAX_UNLANDED` (default 5). It also refuses an issue another lane already holds — an open PR
  closes it, an open `takt/<issue>/` branch is named for it, or a task in `tasks.yaml` has not
  finished — and one listed twice in the same call. `takt run` stays at two lanes.
- Review each lane when its Draft PR appears, not in batches. Put every fix-up in one push, and mark
  the PR ready only after that push; do not push after ready unless CI or the queue failed it.
- Keep at most three takt PR runs in flight. A run superseded by a newer push can stay queued and
  hold its concurrency group: cancel it with `gh run cancel`.

Commit and push an edit under `.takt/` before `takt run`: takt copies the root's `.takt/` into each
worktree, and an edit that is not on `origin/master` would differ from the lane's base.

Validate:

```bash
takt workflow doctor rigor-ready-for-agent
```

Provider and model per persona are bound in `.takt/runtime.yaml`: Opus plans, DeepSeek V4.1 Flash
implements and ships. Two profiles carry DeepSeek:

- `lane-cheap` (the default) runs the OpenCode CLI on the `nexus-fireworks` provider, so your
  `~/.config/opencode/opencode.json` must declare it. Check with `opencode models nexus-fireworks`.
- `lane-opendesign` runs takt's embedded Pi on OpenDesign. It needs `/login opendesign` in `pi` once.
  Without the `extensions` option in the profile, takt fails with `Pi model "opendesign/…" was not found`.

`claude-opus-5-6` is newer than some Claude Agent SDK releases takt installs: 0.3.300 does not name
it, 0.3.355 does. On an older one, update takt, then run `takt install claude-sdk`. The model also
requires 30-day data retention, so it is refused for an organization under zero data retention.

### Muse Code reviewer (personal runtime file, takt fork only)

The `muse` provider exists only in the takt fork (`zonuexe/takt`, branch `tadsan`). Upstream takt
rejects a whole runtime file that names it, so no profile for it belongs in `.takt/runtime.yaml`. With
the fork, keep a complete file of your own, for example `~/.takt/rigor-muse.yaml`:

```yaml
version: 1
provider:
  profiles:
    opus-api: { provider: claude-sdk, model: claude-opus-5-6 }
    lane-cheap: { provider: opencode, model: nexus-fireworks/accounts/fireworks/models/deepseek-v4p1-flash-1214 }
    muse-reviewer: { provider: muse, model: muse-wonder-1.0, permission_mode: readonly }
  defaults: { profile: lane-cheap }
  targets:
    personas:
      architect: { profile: opus-api }
      adversary: { profile: muse-reviewer }
```

`takt run --runtime-file ~/.takt/rigor-muse.yaml` uses it in place of the project's
`.takt/runtime.yaml`. Before you do:

- Muse Code signs in with `META_API_KEY` from the takt process environment, or else with the saved
  `muse login`. Never store a key in a runtime file.
- The provider disables writes and the shell (`--disable-write --disable-shell`) only for a step whose
  permission mode resolves to `readonly`; `edit: false` alone resolves to `edit`. `permission_mode`
  above covers the reviewer. In an `edit` step Muse writes files and runs commands without asking,
  inside its own sandbox (#3922).
- The default profile takes `develop` and `ship`, so keep it off Muse. Under Muse Code's default
  sandbox a shell cannot reach the Nix daemon socket or the network
  ([`parallel-lanes.md`](../docs/agents/parallel-lanes.md), measured in the TUI, not through
  `muse acp`), and the sandbox keeps `.git` read-only (#3922), so neither step is expected to finish
  there. No workflow has been run to the end.
- The `adversary` mapping acts only in a workflow that runs that persona; `rigor-ready-for-agent`
  does not.
