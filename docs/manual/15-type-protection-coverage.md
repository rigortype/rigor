# Type-protection coverage

Most quality metrics tell you how *much* of something you have (lines covered,
expressions typed), not **whether a bug would be caught**. Rigor's
type-protection coverage measures your **types and tests as one safety net**:
a call site is safe when *either* the type checker rejects a wrong call *or* a
test goes red, and unguarded only when **neither** would.

## Precision is not protection

`rigor coverage [paths]` reports **type precision** — the fraction of
expressions given a non-`Dynamic` type. Precision is not protection: a typed
expression never called wrongly buys nothing, while an untyped one hammered by
tests is safe. Add `--protection` to measure protection across three tiers,
cheapest first.

## Tier 1 — could a bug be caught here? (static, instant)

```sh
rigor coverage --protection [paths]
```

Tier 1 classifies every **dispatch site** (a method call with a receiver) by
whether the receiver has a concrete type — a fast, single-pass **sound upper
bound** (a concrete receiver is necessary for a diagnostic, not sufficient).

The report leads with the protected ratio and a ranked **"add a type here"**
list of methods most often called on `Dynamic` receivers. `--threshold=RATIO`
gates CI (exit `1` below the ratio) and `--format=json` emits structured
fields.

Sites typed only through call-site [parameter inference](03-configuration.md)
(`parameter_inference:`) are lower bounds that can only widen, so negative rules
do not fire against them ([ADR-67](../adr/67-parameter-type-inference.md) WD6b).
They are reported as `lower-bound-typed` (`lower_bound_typed` in JSON) as a
sub-count *within* `protected`, without affecting the protected ratio.

`--workers=N` fork-parallelizes both the parameter-inference pre-pass and the
per-file scan (byte-identical to sequential), resolving `--workers` ›
`RIGOR_RACTOR_WORKERS` › [`parallel.workers:`](03-configuration.md) › `0`.

## Tier 2 — would a bug *actually* be caught? (mutation)

```sh
rigor coverage --protection --mutation [paths]
```

Tier 2 introduces type-visible breakages at each site (dropping an argument to
`nil`, swapping its type, renaming a call to a missing method), re-analyses the
mutated code, and reports the **kill rate**. Surviving breakages surface real
"add a type here" sites without guesswork.

Because it runs many analyses, Tier 2 defaults to **git-changed** `.rb` files
(pass explicit paths to widen) and is an opt-in CI deep-dive. `--workers=N`
fork-maps the per-file measurement after a single pre-pass.

### Re-running it is cheap

Per-file measurements are cached while the file, its cross-file dependencies,
resolved config, `sig/`, gem set, engine version, `--limit`/`--seed`, and
bleeding-edge flags are unchanged. A stderr summary reports cache hits so
`--format=json` stdout stays clean:

```
coverage: mutation cache — re-measured 2 file(s), 350 served from cache.
```

The cache uses dependency edges recorded by `rigor check --incremental`:

```sh
rigor check --incremental                    # records the edges
rigor coverage --protection --mutation lib   # measures, then caches
```

Without that snapshot (or with `--no-cache` or `dependent-closure-kill-oracle`),
every file is re-measured.

### Which sites Tier 2 measures

Tier 2 only mutates sites with a *concrete* receiver (a `Dynamic` receiver
survives by construction). By default it decides this from the file alone,
leaving sibling-file project classes (`Post.where`, `Account.find`) out of the
denominator. Adopting
[`discovery-seeded-mutation-sites`](02-cli-reference.md#rigor-show-bleedingedge)
gives Tier 2 the same cross-file view as Tier 1:

```yaml
# .rigor.yml
bleeding_edge:
  - discovery-seeded-mutation-sites
```

It is opt-in because newly admitted sites are often unguarded, lowering the
reported ratio on unchanged code (re-baseline any pinned `--threshold=RATIO`).

### Where a catch is allowed to land

By default Tier 2 checks only the mutated file's diagnostics, so a return-type
breakage caught in a **caller** scores as a miss. Adopting
[`dependent-closure-kill-oracle`](02-cli-reference.md#rigor-show-bleedingedge)
re-analyses dependent files too and counts a kill if any new diagnostic appears
across them:

```yaml
# .rigor.yml
bleeding_edge:
  - dependent-closure-kill-oracle
```

It can only add kills, at ~30% extra wall time for the dependency graph and
dependent re-analyses. Note that on Rigor's own `lib` and redmine's
`app/models`, it added **no** extra kills — surviving breakages were missed
everywhere, pointing directly to test gaps.

## The fused view — types **and** tests (`--with-tests`)

```sh
rigor coverage --protection --mutation --with-tests \
  --test-command "bundle exec rspec" [paths]
```

For every breakage the type checker does **not** catch, Rigor runs your test
suite and places each dispatch site in one of three buckets:

| Classification | Meaning |
| --- | --- |
| **type-protected** | the type checker would reject the bug |
| **test-protected** | the types miss it, but a test goes red |
| **unprotected** | neither — a real, unguarded dispatch site |

Breakages caught by the type checker short-circuit and never run the test
suite, keeping cost proportional to the static gap. The report names the
**cheaper missing axis** at every gap (*add a type* vs *add a test*).
`--format=json` carries `mode` (`protection-fused`), `type_killed`,
`test_killed`, `unprotected`, `protected_ratio`, per-file rows, and
`add_protection_here`; `--threshold` gates on the fused ratio.

### The test-command hook

`--test-command=CMD` (default `bundle exec rake`) runs your suite:

- **The suite must pass on clean code first** (otherwise the run aborts). Avoid
  coverage floors that fail single-file runs.
- **Runs without a shell** (split into argv directly, with Rigor's own Bundler
  environment stripped). Shell syntax like `BUNDLE_GEMFILE=…` is not
  interpreted; use `bundle config set --local gemfile PATH` or wrap in
  `bash -c '…'`.

## `--include-dynamic` — covering your untyped code

By default the fused view only mutates sites Rigor can type-check. On dynamic
Ruby most receivers are `Dynamic`, where tests are the only protection. Pass
`--include-dynamic` to mutate those sites too:

```sh
rigor coverage --protection --mutation --with-tests --include-dynamic \
  --test-command "bundle exec rspec" --limit 40 [paths]
```

Because every `Dynamic` site runs the test suite, this is opt-in. `--limit=N`
(with `--seed=N`) samples `N` mutations per file; per-file ratios become
estimates (noted on stderr).

## Reading the report — the "add a type **or** a test here" list

Unprotected sites typically fall into three patterns:

- **Untested method body** — *add a test* or widen `--test-command`.
- **Unreached branch** (`rescue`, version dispatch) — *add a test* if it matters.
- **`Dynamic`-receiver collaborator** (external gem, framework facade, duck-typed
  parameter) — *add a type*, often via [`rigor sig-gen`](02-cli-reference.md#rigor-sig-gen).

When `--test-command` is scoped to a subset of tests, `unprotected` is
over-reported; run all relevant tests for an accurate map.

### Why a hole is untyped — provenance and tractability

For `Dynamic`-receiver holes, `rigor coverage --protection` records *why* the
receiver is untyped (`dynamic_origin`) and *whether a type can close it*
(`tractability`) in `add_a_type_here`:

- **`dynamic_origin`**: `external_gem_without_rbs`, `framework_dsl_boundary`,
  `analyzer_budget_cutoff`, `explicit_untyped`, `inferred_return_untyped`,
  `unsupported_syntax`, `untracked_loop_exit` (experimental), or
  `withheld_mutation_floor` (experimental).
- **`tractability`**:
  - **`add_rbs`** — closable with a type (`rbs collection install`,
    `dependencies.source_inference:`, or tightening `untyped`).
  - **`enable_plugin`** — framework/DSL boundary; use a plugin or
    [`pre_eval:`](03-configuration.md).
  - **`engine_gap`** — budget cutoff, inference gap, or unmodelled syntax;
    report it.
  - **`withheld`** (experimental) — Rigor declined a precise answer by rule
    (e.g., `withheld_mutation_floor`); not yet propagated to callers, so currently
    counted as unattributed.

Text output prints `by tractability:` (JSON: `tractability_summary`), and
experimental `unattributed holes` counts (`unattributed`, `unattributed_share`
in JSON). Start with `add_rbs` holes.

> **`external_gem_without_rbs` needs your gems on disk.** Rigor checks gem
> ownership by reading gem entry files in your Bundler install tree
> (`vendor/bundle` or `bundler.bundle_path:` in [Configuration](03-configuration.md)).
> Gems in a default `rbenv`/`mise` gem home are invisible until
> `bundler.bundle_path:` is set ([ADR-27](../adr/27-tool-distribution-model.md)),
> falling back to `engine_gap`. Projects without a `Gemfile.lock` fall back to
> installed gems they can read.

Provenance is precision-additive only: it never changes types, diagnostics,
severities, or the protection ratio.

## Cost and scope

- **Scope tight** — rely on the git-changed default or pass targeted paths.
- **Keep the suite fast** — cost is `(breakages measured) × (suite runtime)`.
- **Cap with `--limit`** on `--include-dynamic` or large files.
- **Spread with `--workers=N`** on `--mutation` and Tier 1 (`--with-tests` runs
  sequentially so suite hooks do not race).

## In CI

Tier 1 (`--protection`) can gate every PR; mutation and fused tiers suit
scheduled or label-triggered jobs. All tiers honour `--threshold` and
`--format=json`. See [Running Rigor in CI](11-ci.md).

## See also

- [CLI command reference](02-cli-reference.md#rigor-coverage)
- [Inspecting inferred types](05-inspecting-types.md)
- [Provided skills](08-skills.md)
