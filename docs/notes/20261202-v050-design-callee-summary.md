# Context-free callee returns — what collapsing the callee key costs and buys (T1, X1, T2)

Status: design record. The conclusion in § "Decision ratified 2026-12-02" was ratified by the maintainer; the
measurements are a research note with no design commitments. Taken on 2026-12-02 against `origin/master`
`f3caad620` (T1) and `56b1b2e9f` (X1, T2), Rigor v0.4.9.

Related notes: [horizon and v0.5.0 roadmap](20261202-v050-design-horizon.md) ·
[incremental / read ledger](20261202-v050-design-incremental.md) · [mutable-value floor](20261202-v050-design-mut.md) ·
[references and rename](20261202-v050-design-rename.md) · [definition](20261202-v050-design-definition.md) ·
[RbsDispatch](20261202-v050-design-rbs-dispatch.md) · [ty 1.0 comparison](20261202-ty-1.0-design-comparison.md)

## How this was produced

The v0.5.0 design programme asked two independent horizon consults (Opus 5.5 at xhigh effort and Fable 5.2) where
the v1.0 engine should go; each critiqued the other, and a Fable synthesis at xhigh effort reconciled them. The two
consults disagreed on one question that a measurement could settle: should a user method's return be evaluated once,
context-free (as ty does by default, see the [ty comparison](20261202-ty-1.0-design-comparison.md)), instead of once
per receiver and argument-type key? Three measurements answered it: T1 (collapse the key), X1 (how many calls are
provably context-free), and T2 (a depth-1 context-sensitive upgrade on top of T1). Each was run in a throwaway
worktree behind an environment-variable gate; the probe scripts, patches and raw runs were scratch and are not
preserved. The [horizon synthesis](20261202-v050-design-horizon.md) § 1.2 drew the conclusion below from them.

Today the callee is evaluated per call context. The return memo key is built at
`ExpressionTyper#infer_user_method_return` / `#return_memo_key` (`lib/rigor/inference/expression_typer.rb`
~2621–2830) and covers the receiver, the argument types, the `:self` fold grant and the yield frame
([ADR-84](../adr/84-cross-file-return-memo-scoping.md)). That evaluation is 54% / 29% / 30% of CPU on Rigor `lib` /
Mastodon / Redmine ([work-multiplier census](20261104-work-multiplier-census.md)).

## T1: collapse the key to all-Dynamic

A 19-line patch behind `RIGOR_CALLEE_SUMMARY`, with two modes:

- `def`: `arg_types=[]` and `positionals_unknown=true`, giving one evaluation per (def, receiver, fold grant, yield
  frame).
- `arity`: keeps arity and keyword names; every value is Dynamic.

The [ADR-127](../adr/127-callee-floor-graph-budget.md) callee floor is untouched; it reads no argument types. Positive
control: `id(1).upcase` and `kw(a: 1).upcase` fire on base and are silent in both arms.

In-process `rigor check --no-cache --no-baseline --workers=0`; allocations are
`GC.stat(:total_allocated_objects)`; wall times are smoke readings from a loaded shared host.

| target | arm | diagnostics | allocations | Δ allocations | wall |
| --- | --- | ---: | ---: | ---: | ---: |
| lib (`.rigor.gates.yml`) | base | 1 | 85.28M | — | 74.8 s |
| lib | def | 5 | 52.17M | −38.8% | 53.7 s |
| lib | arity | 5 | 54.37M | −36.2% | 56.3 s |
| Mastodon | base | 2,752 | 88.48M | — | 50.8 s |
| Mastodon | def | 2,752 (identical) | 85.06M | −3.9% | 55.0 s |
| Mastodon | arity | 2,752 (identical) | 85.96M | −2.8% | 49.9 s |
| Redmine | base | 1,855 | 69.66M | — | 48.2 s |
| Redmine | def | 1,854 | 63.81M | −8.4% | 39.8 s |
| Redmine | arity | 1,854 | 64.65M | −7.2% | 39.5 s |

Seven diagnostic rows move; both arms move the same rows.

| target | change | verdict |
| --- | --- | --- |
| lib | +4 `call.possible-nil-receiver`, `declaration_artifacts.rb:177/181` | FP added |
| Redmine | +1 `call.argument-type-mismatch`, `admin_controller.rb:75` (`replace_invalid_utf8`) | FP added |
| Redmine | −2 `call.possible-nil-receiver`, `git_adapter.rb:153`, `bazaar_adapter.rb:175` (`scm_iconv`, which really can return nil) | TP lost |

The false positives appear because a defensive `return nil if param.nil?` / `return nil unless param.is_a?(...)` in
the callee becomes reachable once the parameter is Dynamic. The true positives are lost because `Dynamic | nil` stops
reporting where `String | nil` did.

Precision on `lib`, `def` arm (`rigor coverage --config .rigor.gates.yml`):

| figure | base | def | change |
| --- | ---: | ---: | ---: |
| precision | 59.90% | 59.35% | −0.55 pt (−2,286 expressions) |
| Dynamic call share | 49.64% | 50.93% | +1.29 pt (+1,357 sites) |
| scan allocations | 165.9M | 105.3M | −36.5% |

281 files get worse and 26 better; the largest losses are in `statement_evaluator.rb`, `scope_indexer.rb` and
`expression_typer.rb`. This would fail the coverage ratchet (slack 0.001) by about 5× on precision and 13× on Dynamic
call share.

Reading: nearly neutral on diagnostics, a large cost win on `lib` and a small one on Rails apps, and not neutral on
precision. Limits: cold runs only, two survey projects, the yield frame and `:self` grant still context-sensitive,
the persistence gain not measured.

## X1: how many calls are provably context-free

A shadow on the arity-collapse key compares each depth-0 call's return under its real arguments with the same call
under all-Dynamic arguments (structural `==`). The base answer is always the one returned, and with the shadow off the
diagnostics are identical. A *trivial* site already has the all-Dynamic key (no arguments, or every argument already
Dynamic); 64% of sites are trivial.

| target | equal, all sites | equal, non-trivial sites |
| --- | --- | --- |
| lib | 90.6% | 77.3% |
| Mastodon | 97.5% | 89.4% |
| Redmine | 94.9% | 86.3% |
| total | 93.0% | 80.6% (2,183 unequal) |

Kinds of difference at unequal non-trivial sites:

| kind | share |
| --- | --- |
| top-level Dynamic gained | 49.7% |
| nested Dynamic gained | 14.6% |
| base already had a Dynamic arm and its other arms differ | 29.3% |
| nil gained | 2.5% |
| nominal or literal widening | 1.8% |

Candidate upgrade triggers. Recall is the share of unequal sites the trigger catches; cost is the share of equal
sites it upgrades for nothing.

| trigger | recall | cost |
| --- | --- | --- |
| symptom: Dynamic or nil arm | 83.4% | 72.6% |
| symptom, including nested Dynamic | 96.7% | 76.7% |
| dependency: parameter in a guard, branch or receiver | 90.2% | 72.9% |
| dependency, plus parameter passed as an argument | 97.0% | 92.4% |
| dependency: any parameter read | 100% | 96.0% |

The only trigger with full recall serves 4.0% of the context-free sites without an upgrade. A depth-1 upgrade still
differs from base at 16.5% of unequal sites (360 sites, 355 of them in `lib`). Two witnesses: a nil guard behind a
depth-1 wrapper, frequent in Rigor's own code; and a parameter-dependent branch with no nil arm, reproduced on
Mastodon at `cli/email_domain_blocks.rb:95` and `ip_blocks.rb:97`.

Reading: T1 plus a depth-1 upgrade cannot be the default. Each trigger misses 10–17% of the differing sites or, made
sound, upgrades nearly every call; and the upgrade itself is lossy.

## T2: a depth-1 upgrade on top of T1

T1 (`def` mode) plus `RIGOR_CALLEE_SUMMARY=t2`. Only calls made directly from analysed code upgrade; nested calls get
T1. Triggers: T1 has a Dynamic arm; T1 has nil while some argument has none; or a parameter is the receiver of
`nil?`, `is_a?`, `kind_of?`, `instance_of?` or `respond_to?`, or a `case` subject.

| target | arm | diagnostics | allocations Δ vs base |
| --- | --- | --- | --- |
| lib | def | +4 FP | −38.7% |
| lib | t2 | +4 FP (still there) | −21.8% |
| Mastodon | def | identical | −3.9% |
| Mastodon | t2 | identical | +4.0% |
| Redmine | def | +1 FP, −2 TP | −8.4% |
| Redmine | t2 | identical to base | −1.5% |

- `lib` coverage: precision −0.554 pt (def) and −0.215 pt (t2); Dynamic share +1.294 pt (def) and +0.336 pt (t2). T2
  recovers 61% of the precision loss and 74% of the Dynamic loss.
- Upgrade rate: on `lib` 66.9% of calls from analysed code upgrade, but only 11.9% of those change the type; on
  Mastodon 46.1% upgrade and 2.7% change the type.
- The `lib` FPs survive because they need depth 2: a wrapper passes its parameter straight through
  (`unwrap_freeze_tail`). A depth budget above 1 needs the remaining budget in the memo key, or results become
  order-dependent.

Against the bar the Opus horizon consult set in advance: precision fails (−0.215 pt against a 0.15 pt allowance),
allocations pass barely, upgrade share fails (67% against ≤ 60%), and recovery fails (61% against ≥ 70%). A further
refinement would gate the trigger on its cause, stop upgrading defs that never gain, and add an identity-parametric
arm for passthrough parameters, targeting ≤ 20% of calls upgraded and ≥ 70% of the loss recovered. It stays research.

## Conclusion

The context-free tier saves more than 4% of allocations only where it changes answers, so it is not a speed feature
for Rails apps and it costs precision and true positives where it does save. Per-context evaluation stays the default.
One context-free summary per def (T1) stays useful as data: an edge digest for incremental work, an editor answer, and
the floor when a budget cuts evaluation off.

## Decision ratified 2026-12-02

Ratified by the maintainer in chat (horizon synthesis § 5 item 3; see the
[horizon note](20261202-v050-design-horizon.md)):

- Context-free returns stay out of the default through v1.0.
  [ADR-5](../adr/5-robustness-principle.md) and [ADR-84](../adr/84-cross-file-return-memo-scoping.md) stand.
- #2710 closes as not planned.
- T2 stays research, held to the bar above.
