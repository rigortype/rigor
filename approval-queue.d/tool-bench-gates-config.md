# The perf bench and the allocation and wall A/Bs run with parameter_inference off, and the bench's wall baseline is re-anchored on three runs

- **PR:** [#3497](https://github.com/rigortype/rigor/pull/3497)
- **Issue:** none
- **Class:** process
- **Precedent:** [#3353](https://github.com/rigortype/rigor/pull/3353)
- **Decided:** 2026-12-01

## Background

Corpus v0.4.9's `.rigor.dist.yml` sets `parameter_inference: true` (#3353). `tool/bench.rb` read
the corpus's own configuration, so the v0.4.9 calibration (release-gate run 46550967847) measured
207,817,899 allocations, 2.5x the v0.4.8 corpus, and about 205 s wall. `wall_s` stayed 56.472
(a 68 s ceiling) under the v0.4.6 ruling that wall is never re-anchored on one draw, so every gate
run was red. The maintainer ruled on 2026-12-01 (option c): run the bench with the key off, the way
`make coverage` reads `.rigor.gates.yml`, then recalibrate. This entry records how that ruling was
carried out.

## Options and trade-offs

- **Config selection.** Pass `--config .rigor.gates.yml` when the corpus tree ships that file, and
  keep cwd-based discovery otherwise. Older corpora have no gates file, so they behave as before;
  the v0.4.9 tag's file includes `.rigor.dist.yml` and only flips the key. The alternative, a
  bench-owned config, would drift from the corpus's own paths and settings.
- **The per-PR A/B.** Left on discovery, the "Engine allocations" job would measure the key-on
  configuration from the v0.4.9 merge bases on, about three times the cost of the bench's series
  and of the job's own history. On the coordinator's ruling it follows the bench's rule, with both
  engines on one configuration: the gates file only when every tree checked has one.
- **Wall re-anchor.** Keeping 56.472 leaves every run red (key-off runs measured 69 to 124 s).
  Taking one run's wall is what the v0.4.6 ruling forbids. The median across three independent
  dispatches of each run's lower-rep wall re-anchors on several draws.

## Decision

The bench passes `.rigor.gates.yml` when the corpus has it, prints the configuration and records
it as `"config"` in the suggested baseline. The per-PR A/B (`tool/engine_alloc_ab.rb`) applies the
same rule through `EngineAllocAB.gates_config`. Each caller passes it the one corpus tree its arms
share, so both arms share one choice; the A/B hands that choice to both engines and names it in
the job summary. The bench's `corpus_config` delegates to it. On a second coordinator ruling the
dispatched wall A/B (`tool/engine_wall_ab.rb`) does the same: one choice for its one corpus, passed
to every run of both arms and named in its summary, so all three measurement tools share one rule. The baseline was recalibrated from release-gate runs
46638395806, 46638423061 and 46639695255 (lower-rep walls 74.328, 68.975 and 123.797 s). The
committed targets are run 46638395806's artifact: allocations 83,997,828, peak_rss_kb 918,956,
diagnostics 1, and wall_s 74.328, the median, which moves the ceiling from 68 s to 89 s. The band
in `bench/thresholds.yml` is unchanged. Allocations are 3.2% above the v0.4.9 release candidate's
81,365,651 on corpus v0.4.8, in line with corpus growth.

## To undo

Drop `EngineAllocAB.gates_config` and its callers in `tool/bench.rb`,
`tool/engine_alloc_ab.rb` and `tool/engine_wall_ab.rb` (and the `config` arguments of `run_check`, `measure` and `run_child`) and restore `bench/baseline.json` to its v0.4.9 calibration
(207,817,899 allocations, wall_s 56.472). The next corpus advance calibrates with whatever this
decision leaves in place.
