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

Only `.rigor.dist.yml` gets `effects: false`; `.rigor.gates.yml` inherits it. That covers every gate that
analyses Rigor's own code at the branch's own tree. It does **not** cover the release-gate bench
(`tool/bench.rb`) or the per-PR allocation and wall A/Bs (`tool/engine_alloc_ab.rb`, `tool/engine_wall_ab.rb`):
they run over a frozen corpus, today the v0.4.9 tag, whose `.rigor.dist.yml` writes no `effects:` key, so a v0.5.0
engine would collect over it while the base engine does not. All three now go through
`EngineAllocAB.measured_config`, which, when the corpus's configuration chain writes no `effects:` key, generates
`.rigor.effects-off.yml` in the corpus (`includes:` the chosen file, `effects: false`) and runs both arms with it.
A corpus that writes its own `effects:` runs as written. The bench's recorded `"config"` label becomes
`.rigor.effects-off.yml` from the next calibration on.

A second self-check configuration, `.rigor.effects.yml` (`includes: [.rigor.dist.yml]`, `effects: {}`), is what
CI's "Self-check (bleeding-edge)" job reads, so one per-PR job still runs collection and the envelope check over
Rigor's own code with `--fail-on=warning`. Before this PR that job collected through `--bleeding-edge` adopting
`effects-on-by-default`, so it costs nothing new (one local run: clean, 310 s wall on a loaded host).

Left on the default: `apps/rigor-playground/.rigor.yml` and its wasm VFS copy (they show users the default
experience), the plugin and example `demo/` configs, the spec fixtures, `data/oss-sweep/mastodon-rigor.yml` (it
models a user project, and the sweep should see what users get) and the packaged-binary smoke test's generated
config in `ci.yml`. `tool/effect_budget.rb` is a measurement, not a config: its off arm now writes
`effects: false`, since a base config with no key would otherwise collect in both arms and measure nothing.

## To undo

Add `effects: false` to any of the configs left on the default, or remove it from `.rigor.dist.yml`; the gates'
wall time moves with that line. Dropping `measured_config`'s pin would make the bench and the A/Bs compare a
collecting head engine against a non-collecting base until the corpus advances past v0.5.0.
