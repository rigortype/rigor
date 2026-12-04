# Opt only the self-check config out of default-on effects, and fix the budget tool's off arm

- **PR:** [#3690](https://github.com/rigortype/rigor/pull/3690)
- **Issue:** [#409](https://github.com/rigortype/rigor/issues/409)
- **Class:** scope
- **Precedent:** none — sets one
- **Decided:** 2026-12-04

## Background

The owner's 2026-12-04 instruction on #409 is the authority for `effects: false` on Rigor's own configs; only its reach was open.


The owner ruled that Rigor's own configs and the self-check configs the gates run write `effects: false`.
The repository carries about fifty `.rigor.yml` / `.rigor.dist.yml` files, and which of them count as
"Rigor's own" was left to the lane.

## Options and trade-offs

- **Every tracked config.** Plugin and example demos, spec fixtures and the playground would then show
  users a configuration that is not the default, and the specs that read them would stop exercising it.
- **Only the self-check.** `.rigor.dist.yml` is what `make check`, `make check-plugins` and the CI
  self-check jobs read, and `.rigor.gates.yml` includes it, so one line covers every gate that analyses
  Rigor's own code, the bench (`tool/bench.rb`) and the allocation and wall A/Bs.

## Decision

Only `.rigor.dist.yml` gets `effects: false`; `.rigor.gates.yml` inherits it. Left on the default:
`apps/rigor-playground/.rigor.yml` and its wasm VFS copy (they show users the default experience),
the plugin and example `demo/` configs, the spec fixtures, `data/oss-sweep/mastodon-rigor.yml` (it
models a user project, and the sweep should see what users get) and the packaged-binary smoke test's
generated config in `ci.yml`. `tool/effect_budget.rb` is a measurement, not a config: its off arm now
writes `effects: false`, since a base config with no key would otherwise collect in both arms and
measure nothing.

## To undo

Add `effects: false` to any of the configs above, or remove it from `.rigor.dist.yml`; the bench
series and the self-check's wall time move with that line.
