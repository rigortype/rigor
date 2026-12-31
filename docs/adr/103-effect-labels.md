# ADR-103 — Effect labels: an opt-in, snapshot-first effect system

Status: **Accepted, 2026-09-10.**

Tracked in: #376, #394.

Grounding: Steins' implemented model
([why-effects](https://github.com/rigortype/steins/blob/master/docs/why-effects.md),
[effects.md](https://github.com/rigortype/steins/blob/master/docs/type-specification/effects.md),
[phpdoc-effects-interop.md](https://github.com/rigortype/steins/blob/master/docs/type-specification/phpdoc-effects-interop.md)),
the PHPStan RFC draft
([20260812-issue-draft-effect-labels-spec.md](https://github.com/zonuexe/phpstan-notes/blob/master/generated-report/20260812-issue-draft-effect-labels-spec.md)),
and the repository facts gathered on 2026-08-16 (design note § 14) — chiefly that Rigor has no
method-level call graph, that `rigor:v1:pure` is spec'd but unimplemented, and that the
2026-07-15 PHPStan-rules re-survey rejected inferred-purity rules as high-FP
([`docs/notes/20260715-phpstan-rules-survey-rigor-reevaluation.md`](../notes/20260715-phpstan-rules-survey-rigor-reevaluation.md)).

## Summary

Records the decisions reached while designing the effect system in
[`docs/design/20260816-effect-labels.md`](../design/20260816-effect-labels.md) (the design note;
its § 13 lists the choices, this ADR fixes them as working decisions; WD13, coexistence with
`rigor check`, was added the same day; WD14, the pre-implementation decisions, and WD15, the
v0.4.0 default-on ruling and its preconditions, both on 2026-08-17; WD16, which resolves five of
those six preconditions, on 2026-08-22 — the sixth is the release-notes migration note, written at
the release, so nothing about the default changes before the flip; WD17, which rules that the declared
lane is never judged and names the snapshot gate as what enforces it, on 2026-08-24; WD18, which moves the
flip from v0.4.0 to v0.5.0, on 2026-10-26; WD19, which replaces WD13's cost bound with a documented cost and
turns the CI job into a regression band, on 2026-12-04; WD20, which lets every envelope tolerate a memoizing
write to the receiver's own state, on 2026-12-05; WD21, which spells every label as PHPStan 2.4 does, on
2026-12-10; WD22, which names global-state cells and gives Rails' request state PHP's labels, on
2026-12-10). Implementation is sliced as GitHub issues under the umbrella
[#376](https://github.com/rigortype/rigor/issues/376) (18 tracer-bullet slices, #377–#394; tracker
convention: [ADR-98](98-development-flow-document-roles.md)).

## Context

A type says what a method returns; it does not say whether the method reads a database,
consults the clock, sends an HTTP request or enqueues a job. Steins infers that second dimension
for PHP as hierarchical **effect labels** (`io.db`, `io.net.http`, `nondet.time`), propagated over
the call graph and checked against author-declared upper bounds ("effect envelopes"); the same
model is drafted as an opt-in parameter of PHPStan's `@phpstan-impure`. The rigortype organisation
runs both analyzers, so a shared vocabulary and shared diagnostic identifiers are a goal in
themselves.

Ruby adds two motivations. The engine already wants the information — `StatementEvaluator` resets
every narrowed ivar across a self-call because "we cannot prove purity without an effect system",
the purity policy of [control-flow-analysis.md](../type-specification/control-flow-analysis.md) is
impure-by-default with a `rigor:v1:pure` no code reads, and the constant-folding tier gates on a
hand-picked allow-list. And Ruby's culture puts effects in conventions Rigor cannot see —
`sort`/`sort!`, "presenters do not query", "no `Time.now` in a model" — enforced by eye.

The intent this ADR serves: **make the effect footprint of existing Ruby code observable and
reviewable, opt-in, without requiring anything to be written in application code, and without
spending any of the false-positive budget** ([ADR-5](5-robustness-principle.md), AGENTS.md
"false positives outrank worst-case static reading"). The corpus's earlier verdict — inferred
purity is unknowable in Ruby (memoising ivar writes, monkey-patching, C implementations) — is
the constraint every decision below answers rather than contradicts.

## Decision

Adopt Steins' model unchanged, and add three Ruby-specific commitments. The discriminating
criterion, stated once:

> **A verdict may read only what the analyzer proved; what it could not prove is recorded, never
> judged; and validation defaults to observing the record, not to declaring a bound.**

The first clause is Steins' proven-lane rule and the repository's "as strict as proven"
([robustness-principle.md](../type-specification/robustness-principle.md)). The second is why an
unresolved call taints exhaustiveness and produces no finding, and why the effect footprint is a
report ([ADR-102](102-unused-code-reachability-report.md)'s line: precision bounded by knowledge
the analyzer cannot have belongs in a report). The third is the Ruby-specific turn: the primary
validation is a committed **effect snapshot** whose diff is reviewed and whose drift CI gates —
`db/schema.rb` for effects — and envelopes are the optional second step.

### WD1 — The model transfers verbatim

Dot-path labels checked by segment-aware prefix subsumption; an envelope is a declared upper
bound checked structurally against the method's *code* (block literals included, dead code
included); a summary carries a *proven* lane, a *declared* (`≤`) lane and an exhaustiveness bit
tainted by any unresolved or dynamic call; diagnostics read the proven lane only; an unknown
label makes the whole tag ⊤ (fail-open) with a separate opt-in vocabulary diagnostic; class-level
envelopes distribute nearest-wins; discharge by policy (`tolerated:`) obeys Steins ADR-0084's four
invariants. Diagnostic identifiers are Steins' — `effect.envelope-exceeded`,
`effect.liskov-widened`, `effect.unknown-label`. (Design note § 4.)

### WD2 — Vocabulary: shared registry, Ruby leaves, three layers on top

The registry is Steins' v1 set of 25 labels verbatim, plus Ruby's `mutate.self` /
`mutate.arg` / `mutate.static`. `io.output.buffer` / `io.output.header` stay registered but
unproduced. On top: shared core leaves to raise with Steins (`io.db.read` / `io.db.write` /
`io.db.transaction`), a small shared application-meaning set (`telemetry`, `email.send`,
`job.enqueue`, `cache.read` / `cache.write`), and framework roots owned by the plugin that models
the framework (`rails.*` for rigor-rails; a third-party plugin opens a root equal to its plugin
id; a project's config may open any root). (§ 11.1.)

### WD3 — Origins are catalogue rows and a small set of constructs; the fold catalogue is not one

Effects originate in a hand-audited effect catalogue (`data/effects/core.yml`) and in the few
constructs Ruby has (backticks, `$gvar` reads/writes, `@@cvar`, `@ivar` writes, `alias`/`undef`,
`define_method` with a literal name). Uncatalogued methods follow a per-class default posture —
value classes ∅, world-facing classes `io` — so the exhaustive bit stays meaningful. The generated
`data/builtins/ruby_core/*.yml` `purity:` facet is **not** an effect source: it answers
fold-safety in the C-dispatch sense (`Random#rand` is `leaf`, `Array#push` is `leaf`); its
`c_effects: mutate` / `block` markers, the per-class `mutating_selectors:` blocklists,
`NON_REPRODUCIBLE_SELECTORS`, `MutationWidening`'s mutator sets and `ClosureEscapeAnalyzer`'s
tables are seeds and evidence for the new catalogue, cited, never read as labels. (§ 5.1.)

### WD4 — Ruby deltas: ownership, closed world, containment, code-not-clock

`mutate.local` names a mutating call on a receiver the frame **owns** (fresh, unescaped),
tolerated by every envelope; `mutate.self` / `mutate.arg` / `mutate.static` / bare `mutate` follow
the receiver's ownership; `@x ||= …` under `pure` is a finding. Self-calls resolve against the
project as a **closed world** — the summary joins every project-known override — and reopenings
union; `send` with a non-literal, `method_missing`, `Dynamic` receivers and duck typing taint.
Block literals **always** join the enclosing method's summary (containment), whether invoked now,
later or never; opaque callables taint; effect polymorphism therefore needs no effect variables.
Deferred execution follows the code, not the clock: builders are pure, the enqueue is the effect,
there is no edge into a deferred body, in-process deferral is containment, and a project-declared
queue adapter may narrow the enqueue's transport. Exceptions are not labels; class bodies are out
of scope in v1. (§ 5, § 11.2 "Deferred execution".)

### WD5 — Declaration surfaces: no new grammar

In order of preference: (1) nothing — inference is the default; (2) envelopes by **convention** in
`.rigor.yml` (`effects.envelopes`, path- or namespace-scoped, the [ADR-28](28-path-scoped-protocol-contracts.md)
shape); (3) `%a{pure}` — the ecosystem's existing purity annotation, read as the empty envelope
and written back by `sig-gen`; (4) `%a{rigor:v1:effect …}` / `%a{rigor:v1:pure}` on RBS method
and class declarations, carried to the engine by a new `effects` slot on `Rigor::FlowContribution`
(which finally gives the bundle's producer-less `mutations` slot a producer); (5) the same
annotations in `.rb` through rbs-inline's `# @rbs %a{…}` — permitted, amending the handbook
sentence that says otherwise; (6) plugin RBS annotations, plugin `effect_attributions:` and a
project `effects.attribution:` table for gems, plus `effects.labels:` for vocabulary. Not a
surface: a runtime DSL, a new `# rigor:` directive, a file pragma, Sorbet `sig`, the bang
convention. (§ 6.)

### WD6 — Trust: discharge follows the existing authority ladder

The catalogue and project bodies are proven. Project-authored envelopes are the checked stratum —
contract-checked, Liskov-checked, and discharging the taint of the call sites they bound. Accepted
signatures (gem RBS, Rigor's bundled overlays) and plugin `signature_paths:` RBS discharge, as
their types already are trusted; a first-party bundled plugin's framework-derived attributions
and edges discharge (gated by `make check-plugins`, derived from the app's own declarations);
third-party manifest and YAML attribution never discharge — "declared this, and possibly more".
The declared lane's carrier is nominal (a base method's envelope at the ADR-57 N5 gate) until a
structural-interface carrier exists. (§ 7.)

### WD7 — The effect snapshot is the primary validation

`rigor effects --update` writes `.rigor-effects.yml`; `--check` recomputes, prints an explained
diff and exits non-zero on drift; `--diff` prints without gating; `--explain` prints the shortest
edge path behind a reach change. The file holds `methods:` as **direct** summaries (so a diff is
attributable to the PR's own lines; exhaustive-∅ entries omitted) and `reach:` as the transitive
footprint at entry points; its header carries the Rigor and vocabulary versions and a digest of
the `effects:` config. The gate is symmetric by default (a removal is news too), with
`gate: additions` as the ratchet option; the record is undischarged and `tolerated:` applies at
judgment time. It emits no diagnostic and never enters `rigor check`'s stream. Stable observations
may be promoted into envelopes (`--promote`). It ships in the first slice, ahead of any envelope
syntax. (§ 9.4.)

**`--promote` declined for now, 2026-09-10
([#936](https://github.com/rigortype/rigor/issues/936)).** It is not a snapshot verb but a
config-writing one: it must decide which observations are stable enough to freeze, edit the user's
`effects.envelopes` stanza in place, and answer for what happens when a promoted envelope later
disagrees with observation. That is a design question with its own false-positive surface — a
wrongly-promoted envelope is a contract nothing re-derives — and it belongs in a slice with the
envelope syntax it writes, not in a residue batch.

### WD8 — Diagnostics: family shape first, opt-in, cache-aware

Reserve `effect.*` in the diagnostic-policy taxonomy before any id ships ([ADR-100](100-static-diagnostic-family-and-void-origins.md)
discipline), add `effect` to `RULE_FAMILIES`. `effect.envelope-exceeded` is FP-safe by two
accepted constructions at once — opt-in by author directive, and as-strict-as-proven — and needs
no bleeding-edge gate for the *new* spellings; the `%a{pure}` interop reading is the semantic
migration and is gated by the effects opt-in. `effect.discarded-pure-result` (the non-bang footgun,
gated additionally by the catalogue's `raises` facet) ships `:off` in every profile pending a
corpus gate. Summary collection is a side-table with the `dynamic_origins` properties; the
diagnostics are a post-pool aggregation; the `effects:` config joins the ADR-45 run-cache
identity; the typing consumers of WD9 land as cache-identity-aware features. (§ 9.)

### WD9 — Engine consumers, in this order, each behind its own gate

B2.2 ivar-reset skip across self-calls whose proven summary lacks `mutate.self`; the purity
policy's computed purity (nothing outside `{mutate.local}` → results may be remembered;
`global.read`-only until an intervening `global.write` / `mutate.static`; `nondet.*` never);
label-keyed invalidation buckets; the constant-folding gate as a computed property; `sig-gen`
emission of `%a{pure}` / envelopes from exhaustive, undischarged summaries only. (§ 8.)

### WD10 — Rails: framework labels where transport is adapter-dependent, edges from the plugin, builders pure

rigor-rails colours transports and `rails.*` meanings per the table in § 11.2; Relation
**builders** are ∅ and **materializers** `io.db.read`; `Rails.env` and friends are `global.read`
(tolerated by policy); the plugin contributes **edges** the syntax lacks (callbacks, validators,
`perform_now`, mailer bodies) and none it must not (`perform_later` → `perform`); ActiveSupport
core_ext receives `%a{pure}` en masse; summaries keep **per-origin label bundles** so tolerating a
semantic label discharges only the transport that came with it. A `views: lenient | strict`
preset and an illustrative layer-convention stanza ship as documentation, never enforced by
default.

### WD11 — Views are effect units

Templates compile to methods; Rigor analyses them as such: the [ADR-16](16-macro-expansion.md)
Tier-D seam (removed by [ADR-60](60-pre-freeze-plugin-contract-consolidation.md) WD1 as
demand-gated) returns with a source transform and a line map ahead of parsing; ERB compiles
through Erubi when it resolves and stdlib `ERB` otherwise, never bundled ([ADR-93](93-default-rbs-inline-ingestion.md)
posture); `self` is a per-controller view class, locals come from render sites and strict-locals
comments, ivar seeds from the rendering actions' definite assignments; `render` becomes a real
edge; every unit appears in the snapshot as `view:…`; the N+1 shape is a `query-in-loop` report
until a preloading facet makes it a diagnostic. Jbuilder, ViewComponent sidecars, Haml and Slim
ride the same seam. HTML / escaping / XSS are out of scope. (§ 11.3.)

### WD12 — Where it lives

Summaries and edges are collected during per-file typing and persisted beside
`return_summaries`; propagation is a graph-only worklist over a finite lattice in the post-pool
aggregation slot; envelope diagnostics are recomputed every run from cached summaries and never
stored per file. The label language is normative in a new
`docs/type-specification/effect-labels.md`; collection and propagation in an internal-spec
section; "effect label", "effect summary", "effect envelope" are registered as trapped compounds
in `CONTEXT.md`, and "flow effect" keeps naming the existing bundle. (§ 3, § 10.)

### WD13 — Coexistence with `rigor check`: off is free, on is observational, one cache

The switch is `effects:` in `.rigor.yml` (or running `rigor effects`); annotations alone never
turn collection on and instead earn a `:info` residual. When off, the collector costs one integer
read on the dispatch hot path — the `DependencyRecorder` activation-count shape — and the origin
scan rides `ScopeIndexer`'s existing `def` walk behind the same flag; the gate is byte-identical
`rigor check` and wall-clock within noise on the corpus. When on, collection **records what the
typer already decided and never asks it to decide more** (amended by
[WD23](#amendment-2026-12-31--wd23-the-operands-the-typer-skips-are-typed-for-collection-after-the-diagnostics); no on-demand walks, no extra resolution,
no `Scope` mutation); the closure is the post-pool fixpoint; working budget ≤ ~5 % wall / RSS on
mastodon and ≤ 1 s of fixpoint at gitlab scale, measured as the corpus perf notes measure. There
is one cache with two identities: the diagnostics identity is today's and is valid whichever way
effects are set, because collection is observational; the effects identity adds the vocabulary and
catalogue versions and the `effects:` digest, and its summaries are a sidecar slot beside
`return_summaries` and in the whole-run entry, written when on, ignored when off, a miss for
effects consumers only when absent. Typing consumers (WD9) fork the identity as
`BleedingEdge`-style features and never as a side effect of collection. The collector is
fail-soft: an exception drops that file's summary as non-exhaustive and never fails a check.
Editor mode does not run effects in v1. (§ 10.1.)

> **Amended 2026-12-04 by [WD19](#amendment-2026-12-04--wd19-a-documented-cost-replaces-wd13s-bound).** The working budget "≤ ~5 % wall / RSS on mastodon" is replaced
> by a documented cost, about +8 % wall and +9 % RSS on plugin-less Mastodon, with a 12 % regression band
> in CI. The ≤ 1 s gitlab fixpoint stays a target that is disclosed, not a gate (WD16).

### WD14 — Pre-implementation decisions (grilling session, 2026-08-17)

Settled before the first slice, because the first slices bake them in; each is a decision the
design note left to the owner and now closes.

- **Vocabulary.** The `mutate` leaves are Steins ADR-0055's: `mutate.self` (self's state),
  `mutate.instance` (a receiver that is neither self nor frame-owned — an argument, another
  object, a call result), `mutate.static`; `mutate.arg` is dropped; bare `mutate` only for an
  unclassifiable receiver. **Unknown ownership taints** (cause `unknown-ownership`) rather than
  producing a proven `mutate` — Ruby's ownership is a dataflow question, and a proven parent on a
  fresh-but-unproven receiver would put findings on correct code. Vocabulary version bumps only on
  rename / removal (with a retired-spelling table), never on leaf addition.
- **Purity spelling.** `%a{pure}` is the only purity annotation; `rigor:v1:pure` is not
  implemented and the purity-policy text is amended to name `%a{pure}`. It is checked whenever
  `effects.check` is on — the `effects:` block is the opt-in, so no separate interop gate.
- **Grammar.** `%a{rigor:v1:effect io.db, nondet.time}` — space-separated head (the
  `assert` / `conforms-to` family), comma-separated bare tokens, no parenthesised comment (RBS has
  real comments; the corpus rule is bare tokens). An empty list is malformed. A class-level
  annotation distributes to every method of the Ruby class discovery knows (reopenings, other
  files, synthesised `attr_*` / `define_method` included), never to subclasses; on a module, to the
  module's own methods only; per-method wins.
- **Identity.** Keys follow the existing symbol tables: `Class#m` / `Class.m`, top-level defs as
  `<toplevel>#m` (`ScopeIndexer::TOP_LEVEL_DEF_KEY`), reopenings union, `define_method(:lit)`
  under `Class#lit` (its block becomes the body — a discovery extension, since def-node tables skip
  it today), `attr_*` / `Struct` / `Data` accessors synthesised (reader ∅, writer `mutate.self`).
- **Origin** = `(callee-or-construct, colouring-source)`, line-free; sites are kept per run for the
  report only. Policy discharge is per origin: a bundle is discharged when **any** of its labels is
  tolerated (tolerating what the origin was *for* frees its transport). Taint causes are a closed
  enum in the type spec: `dynamic-receiver` (sub-caused by `DynamicOrigin` names), `dynamic-send`,
  `method-missing`, `unresolved-self-call`, `unevaluated-call` (#4441), `opaque-callable`, `unknown-ownership`,
  `plugin-attribution`, `template-not-analysed`, `collector-error`, `budget`.
- **Snapshot and CLI.** `.rigor-effects.yml`, YAML in a JSON-compatible subset; `methods:` shows
  the flat projected label list (origins are `explain`'s job); synthesised default summaries and
  exhaustive-∅ methods are omitted (`--full` lists all). Verbs, mirroring `rigor baseline`:
  `rigor effects [PATH]` (report), `rigor effects update` (always writes), `check` (text /
  `--format json`, `--baseline PATH`; exit `0` fresh, `1` drift, `64` usage — the documented
  convention), `diff`, `explain` (shortest edge path per reach change). `reach:` defaults to
  empty; presets are named by plugins (`effect_entry_points:`) and adopted by config; the
  `unused --entry-point` glob syntax is shared.
- **Config.** `effects:` present ⇒ collection on; `check: true` by default; `views: false`;
  keys `snapshot.{path,reach,gate}`, `labels`, `attribution`, `envelopes[]{match|namespace,
  effect}`, `tolerated`. Label *shape* is validated at load (tier 2); a label unknown to the
  registry after plugin load makes that envelope ⊤ and surfaces as `effect.unknown-label`
  positioned at `.rigor.yml` (the `rbs.coverage.quarantined-signature` precedent) — the config
  audit is not extended to nested values. `rigor effects` without an `effects:` block runs ad hoc
  under an implicit `effects: {}` and shares no cache with `rigor check`.
- **Diagnostics.** `effect.envelope-exceeded` is positioned at the Ruby `def` (where the fix goes
  and where `# rigor:disable` works — the `.rbs`-positioned `unsatisfied-conformance` precedent
  is deliberately not followed), naming the envelope's source in the message. Severities:
  `envelope-exceeded` / `liskov-widened` warning / warning / error across lenient / balanced /
  strict; `unknown-label` info / info / warning; `discarded-pure-result` off everywhere.
- **Ruby deltas.** `require` / `require_relative` / `load` / `autoload` = `io.fs.read` +
  `mutate.static`; `sleep`, `Queue#pop`, `ConditionVariable#wait` = `io`; `Thread.new`,
  `Fiber.new`, `Ractor.new`, `Mutex#synchronize` = ∅ + containment.
- **Spec status.** `docs/type-specification/effect-labels.md` is normative from #377 with
  per-section "as of this writing" markers naming the slice that implements each (ADR-92).

### WD15 — Default-on at v0.4.0 (owner ruling, 2026-08-17)

*The version in this section is moved to v0.5.0 by WD18; the text below stays as it was ruled.*

Collection and `effects.check` become **default-on at v0.4.0**: a `.rigor.yml` with no `effects:` key
behaves as `effects: {}`, and `effects: false` opts out. `effects-on-by-default` — a `:behaviour`
[bleeding-edge feature](50-release-engineering-and-stability-strategy.md) — is the preview: adopting it
today reaches the same default early. WD7's "graduates at a major" is read, for this feature and for the
0.x evaluation line specifically, as **"at v0.4.0"** rather than waiting for v1.0.0 — the same pre-1.0
rehearsal WD7 already describes for the general case (a `v0.2.x → v0.3.0` graduation), pinned to a
specific version by owner ruling rather than left to "whenever the next minor lands".

The flip is gated on clearing six preconditions first, none of which was closed when this ruling
was written; **WD16 resolves 1-4 and 6** (2026-08-22):

1. **Pooled backends carry the effect side-table.** Collecting runs are pinned to the fork pool today;
   without `fork` (Windows) a run degrades to sequential. The Ractor and thread backends must carry the
   effect side-table across the worker boundary before default-on, or Windows silently loses collection
   under default-on the day it flips.
2. **Vocabulary and `effect.*` diagnostic ids stabilise.** #378 (alignment with Steins' vocabulary) settles
   first — a default that ships and then renames its own ids is a worse migration than waiting.
3. **The WD13 cost budget is re-verified on the corpus at the release** — the ≤5% wall/RSS and ≤1s
   fixpoint figures were measured pre-default-on, when only opted-in projects paid the cost; universality
   changes the population the budget has to hold for.

   > **Amended 2026-12-04 by [WD19](#amendment-2026-12-04--wd19-a-documented-cost-replaces-wd13s-bound).** Re-verification against ≤5 % is replaced by WD19's
   > documented cost and its regression band.

4. **`effects.lsp` semantics are defined** for editor mode — WD13 deliberately left effects out of editor
   mode in v1, and a default-on flip should not silently leave that seat empty forever.
5. **A release-notes migration note** exists for a project already carrying `%a{pure}` or relying on
   `effect.annotations-unchecked` (WD14's interop gate) — both go from inert-by-default to load-bearing the
   moment collection turns on under them.
6. **The snapshot's taint-only rows are decided.** An open observation on redmine: 2,052 of 3,581
   `methods:` rows in the snapshot carry no proven label, only `unresolved:` — before `rigor init`
   recommends `effects update` to every project, whether that ratio is acceptable (and what, if anything,
   a project should be told about it) needs an answer.

### WD16 — The graduation preconditions, resolved (owner ruling, 2026-08-22)

WD15's list was written from the design, not from the code, and two of its premises do not hold.
This ruling records what replaces them. Preconditions 1-4 and 6 are resolved here; 5 is written at
the release itself.

**1 — Pooled backends: the sequential degrade IS the answer.** There is no thread backend and there
will not be one — `pool_backend` selects `:fork`, `:ractor` or `:sequential`, and a thread pool buys
no parallelism under the GVL while sharing RBS's C-extension state across workers. The Ractor
backend cannot analyse a single file under rbs 4.x: `RBS::Namespace.[]` interns every namespace
through a process-wide mutable flyweight held in module ivars, a non-main Ractor may not read one,
and pre-warming does not reach it because the trie is consulted while parsing the cached environment
back ([#414](https://github.com/rigortype/rigor/issues/414)). The precondition as written therefore
cannot be cleared by any work Rigor owns. It is replaced by the behaviour the code already has: with
no `fork`, a collecting run degrades to sequential **and says so** through the same
`pool_degraded_diagnostic` channel the fork path uses. That degrade is sound rather than merely safe
— the sequential path still collects, so the effect graph is complete either way, and Windows pays
wall-clock, never correctness. [#410](https://github.com/rigortype/rigor/issues/410) (carry the
side-table through the non-fork backends) closes with it: its stated premise, "the only new piece is
the message channel", is untrue while the backend it targets cannot analyse a file.

**2 — Vocabulary: vocabulary 1 ships as it stands.** Read against Steins on 2026-08-22, the three
items of [#378](https://github.com/rigortype/rigor/issues/378) resolve differently from how they were
filed. The `mutate.self` / `mutate.instance` / `mutate.static` spelling already agrees (WD14). The
`io.db.read` / `io.db.write` / `io.db.transaction` leaves are Rigor's alone — Steins' builtin set
stops at `io.db` — which the registry table already says, and a leaf addition can never change what a
recognised bound admits. The application-meaning roots are the real divergence, and it is
architectural rather than lexical: Steins holds that ecosystem labels (`io.redis`, `email.send`) are
**not builtin** and reach the registry through a plugin's own manifest, while Rigor ships
`telemetry`, `email.send`, `job.enqueue`, `cache.read` and `cache.write` as rows of the shared file.
Rigor keeps them: they are what `tolerated:` grips and what a policy actually names, and a project
should not need a plugin before it can write one. What changes is the claim — the spec's registry
table called that layer "shared" and its spelling agreement a MUST, which Steins does not today
support, so the row becomes Rigor-owned and proposed upstream. Alignment is therefore not a blocker
in either direction: a spelling Steins later insists on lands through `retired:` plus a vocabulary
bump, which is the mechanism that exists for exactly this, and #378 is the upstream conversation
rather than a gate.

**3 — The WD13 budget: the CI `effect-budget` job is the arbiter.** The 2026-08-19 local measurement
that reported the budget failing was retracted against a fuller, quieter measurement two days older;
what separated them was host contamination, not method. A go/no-go decided on a developer host will
keep reproducing that failure, so the advisory `effect-budget` job's band settles the mastodon half
and nothing else does. The gitlab half — `Propagator.propagate` at 1.34 s against a 1 s bound — is
unretracted and is the live figure, but it is a closure cost paid once per run at the largest scale
in the corpus, not a per-project tax: it becomes the optimisation target of
[#424](https://github.com/rigortype/rigor/issues/424) across the v0.3.5-v0.3.9 window and does **not**
gate the flip, provided the release notes disclose it.

> **Amended 2026-12-04 by [WD19](#amendment-2026-12-04--wd19-a-documented-cost-replaces-wd13s-bound).** The job no longer arbitrates WD13's bound. It gates a
> 12 % regression band around WD19's documented cost. The gitlab half and its disclosure condition are
> unchanged.

**4 — `effects.lsp`: editor mode stays effect-free, and the config says so.** WD13's "editor mode
does not run effects in v1" becomes the standing answer rather than a v1 caveat, spelled as a real
key defaulting to `false`. A key that exists and is off is what keeps the seat from being silently
empty after the flip; a hover that reports a method's labels is a v0.4.x slice with its own
consumer, not a precondition. Nothing in `lib/rigor/language_server/` reads effects today, so the
work is the key, its documentation, and the guard that keeps a default-on project from paying
collection cost per keystroke.

**6 — Taint-only rows** were decided by [#411](https://github.com/rigortype/rigor/issues/411) and
shipped in [#415](https://github.com/rigortype/rigor/pull/415): a row carrying only its taint is
omitted by default and `--full` keeps it.

### WD17 — The declared lane is never judged; the snapshot gate is what enforces it (owner ruling, 2026-08-24)

A first-adopter walk of the shipped feature across two Rails applications
([`20260823-effect-user-stories-corpus.md`](../notes/20260823-effect-user-stories-corpus.md)) asked ten
questions a team brings to an effect system and found the flagship one unanswerable: *"this layer must
not touch the database"* cannot be a diagnostic. Not by oversight — by the composition of two decisions
this ADR already made, each correct on its own.

`PluginFacts` routes every plugin row through the declared lane and `Attribution` does the same for the
project's own table, because **`proven` means "the analyzer read the code"** and neither of those is
read code (WD6). `EnvelopeCheck` reads the proven lane only, because a claim must never manufacture a
finding (the discriminating criterion). Composed: **no envelope, no `%a{pure}`, no
`effect.envelope-exceeded` can ever fire on a database access, a cache write, a mail send or a job
enqueue** — which on a Rails application is every label a policy would name.

The measurement, over 11,702 report rows on `rigor-survey/redmine` @ `a12198ea0` and
`rigor-survey/mastodon` @ `163f96cee`: `io.db.read` and `io.db.write` appear in the proven lane
**zero** times (declared: 709 / 644 and 1,975 / 1,283). An `effect: []` envelope over mastodon's
`app/serializers/**` lands 56 findings — 45 `mutate.self`, 7 `global.read`, 3 `nondet.time`, 1
`mutate.static`, and no `io.db.*` — while the message for
`REST::V1::InstanceSerializer#invites_enabled` prints a chain that walks *through* `UserRole.create!`
and reports the ivar assignment beyond it. The same stanza over redmine's `app/helpers/**` lands 343
findings with the same absence.

**The ruling: the binary stands, and the enforcement surface for a plugin-sourced label is
`rigor effects check`.** The snapshot records the declared lane and diffs it under its own marker —
adding `Journal.create!` to a redmine call path prints `IssuesController#index ≤+ io.db.write` — so
"this layer must not *start* writing to the database" is enforceable today, and only there. What was
wrong was never the model; it was [`19-effect-labels.md`](../manual/19-effect-labels.md), which
presents declared bounds as the surface that judges and the snapshot as the surface that observes.
That is the right way round for a bound about your own code and the wrong way round for the label a
Rails team cares most about.

Two alternatives were weighed and declined:

- **An opt-in `:info` `effect.declared-exceeded`.** A rule that is off by default and cannot fail a
  build is the same shape as the four defects of the 2026-08-22/23 batch — a declaration nobody reads.
  It would also spend the FP budget on plugin-row accuracy, and #456 has just shown that a row can
  fail to match through three independent mechanisms and over-match through none of them yet.
- **Promoting a first-party plugin's framework-derived row into the proven lane.** This is not an
  extension of `proven` but a redefinition of it, and it stakes `rigor check`'s red on the correctness
  of plugin authorship rather than on code Rigor read. Reconsider only if a plugin row ever becomes
  *verified* — derived from a signature or a source the analyzer actually read — which is a different
  contribution kind, not a trust flag on this one.

**What the ruling does not forbid.** Two adjacent narrowings landed beside it and are not exceptions:
a catalogue posture may answer for a receiver the **syntax** names as a constant
([#463](https://github.com/rigortype/rigor/issues/463) — the catalogue is read, audited knowledge and
the only question was who identified the receiver), and a bundled plugin may declare the ancestry its
own gem introduces ([#465](https://github.com/rigortype/rigor/issues/465) — an ancestry claim adds no
label, it only makes an existing row *reachable*, and the row's lane is unchanged).

**For WD15 precondition 5**, the release-notes migration note gains one sentence: default-on turns on
collection and the envelope check, the envelope check cannot fail on a plugin-sourced label, and
`rigor effects check` is where those are enforced. It still needs no lane caveat and no "clear your
cache first".

### WD18 — Default-on moves from v0.4.0 to v0.5.0 (owner ruling, 2026-10-26)

WD15 pinned the flip to **v0.4.0**. At the ruling the repository was at v0.4.6 and the flip has not happened. The owner
rules that it lands at **v0.5.0** instead, because the user experience of default-on is not settled yet.

What does not change: WD15's six preconditions and their WD16 resolutions, `effects: false` as the opt-out,
and `effects-on-by-default` as the early-adoption preview.

What is added: [#2339](https://github.com/rigortype/rigor/issues/2339) blocked the flip (fixed by [#2578](https://github.com/rigortype/rigor/pull/2578)). The preview is the
documented way to adopt the default early, and `Configuration#with_bleeding_edge` did not re-derive
`@effects`, so the `--bleeding-edge` CLI selector reported the feature active while collection stayed off.

Every "v0.4.0" that names this flip now reads "v0.5.0": the "before the flip" header of this ADR, `lib/rigor/bleeding_edge.rb`,
`docs/manual/02-cli-reference.md`, `docs/manual/03-configuration.md`, `docs/manual/19-effect-labels.md`, the four comments in
`docs/manual/ci-templates/`, and [#409](https://github.com/rigortype/rigor/issues/409)'s title. WD15's text
stays as ruled, with a pointer to this section. Dated notes and released changelog sections keep the version
they were written against.

## Amendment 2026-12-04 — WD19: a documented cost replaces WD13's bound

Owner ruling, 2026-12-04, recorded on [#409](https://github.com/rigortype/rigor/issues/409) and filed as
[#3664](https://github.com/rigortype/rigor/issues/3664). Grounding: the CI `effect-budget` job's weekly runs and
[`20260910-effect-collection-profile.md`](../notes/20260910-effect-collection-profile.md).

**Why.** WD13 set a working budget of ≤ ~5 % wall / RSS on mastodon, WD15 precondition 3 required it to hold at
the flip, and WD16 made the CI `effect-budget` job the arbiter. The job has never met the wall bound. Over its 15
weekly runs from 2026-08-24 to 2026-11-30 the wall delta ranged from +5.7 % to +11.7 %, and over the 10 runs from
2026-09-28 it ranged from +5.7 % to +10.2 %. The 2026-11-30 run read +7.5 % wall and +9.2 % RSS, with both pairs of
arms separated. RSS was over 5 % in the first three runs (2026-08-24 to 2026-09-07) and in every run from
2026-11-09. The 2026-09-10 profile found the bound out of
reach of any bounded change: even removing the second AST walk entirely leaves about +7 %. A budget nothing can
meet does not gate a release. It only holds the flip back without saying what the flip costs.

**History of the bound.** The 2026-08-19 verification note
([`20260819-wd13-effect-budget-verification.md`](../notes/20260819-wd13-effect-budget-verification.md)) said the
bound "is not being widened to fit a measurement". On 2026-09-26 the owner ruled the flip No-Go for v0.4.0 on that
bound, and said it would stand until a new WD of this ADR superseded it. This WD supersedes it, by the owner's
decision of 2026-12-04.

**The decision.**

1. **A documented cost replaces the bound.** Turning collection on costs about **+8 % wall and +9 % peak RSS**,
   and the project accepts that cost for default-on. The two figures are different statistics. +8 % wall is
   about the median of the 15 weekly runs (+7.8 %). +9 % RSS is the single 2026-11-30 reading (+9.2 %), which
   is also the series maximum: the 15-run RSS median is +4.5 %, and the median of the last four runs is
   +6.25 %. RSS is stated at its latest and highest reading because it rose from +6.6 % to +9.2 % between
   the 2026-11-23 and 2026-11-30 runs (`a972c668a` to `1bc79b0c6`), and that rise has not been explained
   ([#3669](https://github.com/rigortype/rigor/issues/3669)). The figure binds one configuration, which answers the
   question #424 left open: Mastodon at the tag in `data/oss-sweep/mastodon-sha.txt` (v4.5.10), analysed with
   `data/oss-sweep/mastodon-rigor.yml` (**no plugins**, `source_inference: false`), cold (`--no-cache`, cache
   directory removed), with YJIT left deferred (the default), on Ruby 4.0.9 (what `ruby-version: "4.0"` resolved
   to on 2026-11-30) on CI's `ubuntu-latest` runner, by `tool/effect_budget.rb` as the median of 5
   interleaved reps per arm. A plugin-less project is where the relative cost is largest: the 2026-08-17
   corpus note measured +3.4 % with the full Rails plugin list, because a larger base divides the same
   per-file cost down. So the plugin-less figure is the one to state for the population default-on newly
   charges.
2. **The CI job becomes a regression band of 12 %.** The `effect-budget` job in
   `.github/workflows/oss-sweep.yml` runs with `--gate --bound-pct 12.0`. It fails when either metric's median
   delta exceeds 12 % and the two arms' ranges are separated. Ranges that overlap cannot tell the arms apart,
   so they never fail it. 12 % sits above every reading the job has recorded (+11.7 % wall on 2026-08-31,
   +9.2 % RSS on 2026-11-30), and about 4 points above the accepted cost, which is roughly the spread of the
   10 runs from 2026-09-28. Passing the band means the cost has not grown. It does not mean the cost is right
   at every scale. The 2026-08-19 note's condition for `--gate` was "a few weekly runs establishing the CI
   band", and 15 runs now meet it. The release gate still calls the sweep as a check that is not required
   (ADR-50 WD6), so a red band is a signal, not a publish blocker.
3. **The gitlab-scale closure stays disclosed, not gated.** `Propagator.propagate` takes 1.34 s at gitlab scale
   against WD13's 1 s. That still does not meet WD13, and WD16's condition still holds: the release notes for
   the flip disclose it. It remains #424's optimisation target. No CI job measures it, because gitlab is not in
   the sweep.

**What does not change.** Collection off stays free: byte-identical `rigor check`, and wall clock within noise.
Collection on stays observational. WD15's other preconditions, their WD16 resolutions and WD18's version stand.

**Rejected.** *Keep the No-Go and move the flip to v0.6.* The profile shows no bounded change reaches 5 %, so
waiting buys nothing short of a redesign of collection, and no redesign is planned. *Widen the bound to 12 %
and keep calling it a budget.* That would make one number do two jobs: the cost the project accepts, and the
drift CI catches. A cost of +8 % with a band of 12 % keeps the two apart. *Bind the plugin-loaded
configuration.* Its smaller relative figure would understate what a plugin-less project pays.

## Amendment 2026-12-05 — WD20: a memoizing write is not a change of state an envelope bounds

Owner ruling, 2026-12-05, recorded on [#3690](https://github.com/rigortype/rigor/pull/3690) (the default-on flip,
[#409](https://github.com/rigortype/rigor/issues/409)).

**Why.** With collection on by default, every `%a{pure}` a project already carries is checked from the first run.
A memoizing reader is the most common shape among them, and it read as `mutate.self (ivar-write)`:
`def full_name; @full_name ||= "#{@first} #{@last}"; end` reported, and so did a `%a{pure}` method that only calls
one. On Steep, 9 of the 11 rows the flip added had this shape: six `Collection#*_type` methods reaching
`Factory#type_name_resolver` (`@type_name_resolver ||= …`), `ModuleContext#class_variables`, and two through
`Options#collection_lock`. An author who writes `%a{pure}` on a memoizing reader means "calling this changes
nothing a caller can observe", which a fill-once cache honours.

**The decision.**

1. A write to the receiver's own instance variable in the **memo shape** carries the label `mutate.self.memo`,
   not `mutate.self`. The memo shape is `@x ||= expr`, `@x = expr unless @x` (or `unless defined?(@x)`), and
   `return @x if @x` (or `if defined?(@x)`) followed by `@x = expr` in the same statement list. The write must be
   a statement or the method's return value (`def f = (@x ||= …)`, `return @x ||= …`), or the receiver of a call
   that only reads it (`(@x ||= …).freeze`). Any other use may mutate the memoized object and is not a memo write:
   `(@x ||= []) << item`, `(@x ||= {})[k] = v`, `list = (@x ||= [])`, an argument.
2. It is classified **only** when every write to that ivar in the method is such a guarded write. A second,
   unguarded write (`@x = nil` on a reset path, `@x += 1`, a multiple assignment, or
   `instance_variable_set(:@x, …)` with a literal name) keeps every write to that ivar `mutate.self`. A singleton
   method's ivar write stays `mutate.static`.
   A literal `true`, `false` or `nil` value is a one-shot flag (`def close!; @closed ||= true; end`), which is
   state, not a cache, and stays `mutate.self`; this exclusion is the #409 coordinator's decision by precedent
   (2026-12-05), recorded beside the owner's ruling.
3. Every envelope tolerates `mutate.self.memo`, as it tolerates `mutate.local`, directly and when the label
   reaches a caller along a call edge. The liskov check reads the same tolerance. The tolerance does **not** cross
   an edge into a method that mutates a receiver whose owner the scan cannot name (`unknown-ownership`): there the
   memo label arrives as `mutate.self`, because `listeners << l` beside a memoizing `listeners` changes the
   receiver's own state. This is the conservative form; tracing the mutated receiver back to the memoizing call
   was not taken (#409 review, round 3). The same method's own memo writes read `mutate.self` too, since a memo
   filled inside a value-producing `if`, `case`, `begin` or block can be the object it mutates (round 4).
4. Nothing else the memoizing method does is excused: the memoized expression is scanned as usual, so a memoized
   file read still carries `io.fs.read` and a mutated argument still carries `mutate.instance`.
5. `mutate.self.memo` is a **leaf under `mutate.self`**, so a bound written as `mutate.self` still admits it and
   no previously accepted program becomes rejected. Per the registry's evolution policy a leaf addition does not
   bump the vocabulary version. A committed snapshot does show the new spelling on its next `update`.

**What does not change.** The report and `rigor effects --pure` keep listing a memoizing method with its label:
`Summary#trivial?` still means "nothing beyond `mutate.local`", so `rigor sig-gen` does not start writing
`%a{pure}` on memoizing readers. Only the envelope's judgment tolerates the label.

**Where it lives.** `Effects::MemoShape` classifies (`MemoShape::Lazy`, asked by `Effects::UnitScan` on an ivar
write), and `Effects::Envelope::TOLERATED` is the tolerance every envelope and the liskov check read. The ownership
question this answers for one shape is the general one [ADR-135](135-mutable-value-floor.md) WD1 states, and
ADR-135 S7, which moves the effect system onto the mutation classifier in v0.6, may restate it.

**The object `Const.new` allocates (same PR).** A `Const.new` edge runs `Const#initialize` on an object the caller
just allocated and owns. Along that edge only, and only when every `mutate.self` the constructor's closure carries
is a plain ivar assignment (`@x = …`) made by its own body, an implicit-self helper or a `super`, the constructor
reaches the caller as `mutate.local` (`Effects::Propagator.localize`). Any receiver mutation (`@x << …`,
`@x[k] = …`, `@x.add(…)`), whatever the ivar holds, and any `mutate.self` that reached the constructor along a call
on another receiver (`parent.add(self)`) keep the whole constructor `mutate.self` for the caller; the propagator
tracks that as the `foreign_self` bit. So a composite constructor that mutates a part it just built
(`@parts = Parts.new; @parts.add(1)`) keeps reporting: the conservative answer, by the #409 coordinator's decision
(2026-12-05), which ADR-135 S7 owns. This lands, for constructors, the part of ADR-135 WD1 that says a fresh allocation is
the frame's own, ahead of ADR-135 S7, which will read it from the classifier for every receiver.

**Rejected.** *A sibling label `mutate.memo`.* A bound written as `mutate.self` would stop admitting the memo write
it admitted before, which is the breaking change a leaf avoids. *Tolerating every write to an ivar the method also
reads first.* That admits `@count = @count + 1`, which is the state change an envelope exists to catch.

## Amendment 2026-12-10 — WD21: labels are spelled as PHPStan 2.4 spells them

Owner ruling, 2026-12-10: Rigor 0.5.0's effect vocabulary follows PHPStan 2.4.x, as the survey of upstream's
side-effect model on that day recommends
([20261210-phpstan-2.4.x-side-effects-status.md](https://github.com/zonuexe/phpstan-notes/blob/master/generated-report/20261210-phpstan-2.4.x-side-effects-status.md)).
Steins ruled the same for itself the same day
([ADR-0107](https://github.com/rigortype/steins/blob/master/docs/adr/0107-effect-labels-are-spelled-as-phpstan-spells-them.md)),
so WD2's premise — one vocabulary across the two analyzers — holds; what moves is whose spelling it is.

**Why.** phpstan-src#7120 (merged 2026-11-25) fixed a named vocabulary for `PHPStan\Reflection\SideEffects` —
`writes-this`, `writes-args`, `writes-global`, `reads-global`, `nondeterministic.*`, `io.*`, `sleep`, `exit`,
`warns`, and named global-state parts under the two global roots. Two tools spelling one effect two ways is the
cost WD2 set out to avoid, and the flip to default-on in v0.5.0 (WD18) is the last point where a rename moves no
committed default-on snapshot.

**Decision.**

1. **Every label is upstream's name, a child of one, or a documented Rigor extension root.** The table is
   [`effect-labels.md`](../type-specification/effect-labels.md) § Vocabulary evolution; it is Steins ADR-0107
   § 3's, restricted to the spellings Rigor carried. Children finer than upstream (`io.files.read`,
   `io.network.http`, `io.process.signal`, `io.db.read`, `writes-this.memo`) stay under the upstream name. The
   extension roots are `ffi`, `failure` (WD16) and the application-meaning set (WD16).
2. **Writes are placed by target.** `mutate.self` → `writes-this`, `mutate.instance` (a parameter, WD14) →
   `writes-args`, `mutate.static` → `writes-global`. Bare `mutate` and `global` have no successor: no
   upstream name is a prefix of all three write roots, or of both global roots, and a Rigor root above
   upstream's would be the divergence this removes. A plugin row that wrote bare `mutate` says `writes-this`
   when the state hangs off the caller's `self` (rigor-actionpack's session, cookies, flash) and no write label
   when the row cannot place the target (rigor-activerecord's association writers, which keep `io.db.*`).
3. **`mutate.local` is removed, not renamed.** A write into an object the frame allocated and never let escape
   carries no label, as PHPStan lets pure code write its own locals (`ef77f80d10`). WD4's ownership rule is
   unchanged — the classifier still separates frame-owned (no label) from unknown (taint) — and every envelope
   tolerated the label already, so no verdict moves; the report, the snapshot and `--pure` lose a label that said
   nothing.
4. **`sleep` is a root.** `Kernel#sleep` moves from `io` (WD14) to upstream's `sleep`. A bound naming `io` no
   longer admits it. `Thread#join`, `Queue#pop` and `ConditionVariable#wait` stay `io`: they wait on the world's
   scheduling rather than pass time.
5. **The grammar admits a hyphen inside a segment** and no parameter list, Steins' interop grammar verbatim:
   `writes-args($a)` is not a label and the spelling stays reserved.
6. **Vocabulary 2, through the mechanism WD14 built for it.** Every moved spelling is a `retired:` row naming
   its replacement (`mutate.local` names none). A retired spelling reads as unknown: `effect.unknown-label`
   names the replacement and the bound degrades fail-open (WD1), which is where Rigor and Steins differ —
   Steins makes a retired label in a declaration fail closed and one in its configuration exit 2. Rigor keeps
   WD1's direction because a stale bound reading as unspecified can only drop findings. A retired spelling
   stays reserved: no plugin and no project may add a label at or under one.
7. **Not adopted:** `warns`, and the named parts (`stat-cache`, `mbstring`, `session`, `random`, `error.*`).
   Ruby has no catalogue row that would produce them yet; each is a leaf addition when one does.

**Consequences.** Every committed `.rigor-effects.yml` shows a `vocabulary: 1 → 2` regeneration once. A
`.rigor.yml` or RBS bound written with a vocabulary-1 spelling bounds nothing until rewritten, and says so. That
includes the envelopes `rigor sig-gen --effect-envelopes` wrote under 0.4.x, which `sig-gen` leaves as they are.
WD2's and WD14's vocabulary text above stays as written; this section supersedes its spellings.

## Amendment 2026-12-10 — WD22: named global-state cells, and Rails' request state as PHP's

Owner ruling, 2026-12-10, on the Ruby-specific placements WD21 left to the implementer and on the named parts it
did not adopt. It supersedes WD21 § 2's placement of rigor-actionpack's rows and § 7's exclusion of `session`.

**Why.** WD21 made one vocabulary of the spelling. Where Ruby has the same state PHP has, it should also carry the
same label, or a snapshot gate watching `writes-global` flags a session write in a PHP service and not in a
Rails app. PHP shares nothing between requests, so its request state is "global"; a Rails
controller is one instance per request, so its request state is no more the controller's own than `$_SESSION` is.

**Decision.**

1. **Request state is PHP's.** rigor-actionpack's response status and headers (`redirect_to`, `head`, and the
   status `render` sets) and its cookie writes are `writes-global.headers`, as `header()`, `setcookie()` and
   `http_response_code()` are. The session and the flash stored in it are `writes-global.session`, and a session
   read `reads-global.session`, as `$_SESSION` is. The response body (`render`, `send_data`, `send_file`) is
   buffered on the response before it is sent, as `echo` is under output buffering: `io.output.buffer`, its
   first producer. No row of these keeps `writes-this`.
2. **Named global-state cells.** `reads-global.X` / `writes-global.X` for `env` (`ENV`, and the process zone
   `ENV['TZ']` that `Time#localtime` and `Time.local` read), `timezone` (ActiveSupport's `Time.zone`), `encoding`
   (`Encoding.default_external` / `default_internal`), `locale` (`I18n.locale`), `session` (PHPStan's, from
   phpstan-src#7180) and `cwd` (Rigor's: `Dir.chdir`, `Dir.pwd`, and the calls that resolve a path against the
   CWD — `File.expand_path`, `File.absolute_path`, `realpath`, `realdirpath`). A row cannot see whether its
   argument is relative, so those four carry `cwd` for an absolute path too: an envelope that names only
   `io.files` now reports `File.realpath(p)`; argument narrowing is #3908. The first four are Steins' cells as spelled; `session` and `cwd` are proposed to Steins in
   [rigortype/steins#1281](https://github.com/rigortype/steins/issues/1281) and stay Rigor-registered children
   until it rules. A cell is a leaf: a bound naming the root admits every cell, a bound naming a cell admits that
   cell only, and a bare `writes-global` row (`require`, `define_method`, a class variable) names global state no
   cell covers, so a cell bound does not admit it. A relative-path file operation
   carries no `cwd` label, and an IO read no `encoding` label: either would colour nearly every filesystem call.
3. **The rest of WD21's choices stand as ruled:** a mutated parameter is `writes-args`, an association writer
   carries no write label, `mutate.local`
   is gone, a retired spelling fails open, and `sleep` is `Kernel#sleep` and now `Mutex#sleep` — `Thread#join`,
   `Queue#pop`, `ConditionVariable#wait` and `IO.select` stay `io`. `writes-global.random`, `warns` and a
   `.static` cell stay unadopted; `.static` waits for Steins' ADR-0055 E2 spelling.

**Consequences.** The actionpack rows are discharging plugin rows, so their labels land in the declared lane:
they change what `rigor effects` prints and what a committed snapshot diffs (`≤+`), and no envelope reads them,
since envelopes judge the proven lane. The core rows are proven, so an envelope bound to `reads-global.env` now
admits `ENV.fetch` and reports `Dir.pwd`, and one bound to `io.files` alone reports a `realpath`. The cells are
leaves under existing roots, so the vocabulary stays 2. No engine
reader narrows by cell yet: WD9's invalidation consumes no global label today, so the cells change what a report
shows and what a bound can name, not what a type reads.

## Amendment 2026-12-31 — WD23: the operands the typer skips are typed for collection, after the diagnostics

**Why.** WD13 has collection record what the typer already decided and never ask it to decide more. The typer
has no reason to type an operand whose value decides nothing: the value of a `return`, the arguments of a `yield` or
a `super`, an interpolation after the first dynamic one, a splat. Each of those runs, and a call there had no record,
so its effect was missing. [#4441](https://github.com/rigortype/rigor/issues/4441) made such a method say so with
`unevaluated-call`. On Mastodon 1,198 of 8,862 methods carried that cause, nearly all of them for live code.

**The decision.** Collection may type those operands, under five conditions
([#4448](https://github.com/rigortype/rigor/issues/4448)).

1. It types them after the file's diagnostics exist, with the run-wide reporters detached and without storing in the
   run's return memo. The gate of a byte-identical `rigor check` stands.
2. Only the file's main evaluation files a node, with the scope it met it in. A branch it folds away is therefore
   still not typed, and its calls keep the cause.
3. It types an operand only when a call in it has no record, and never replaces a record.
4. A body typed on behalf of one call files nothing, since its scope holds that caller's argument types.
5. A node met in several scopes is typed in each, and a call gets a record only when they all name the same receiver
   class, or all read it as `Dynamic`. One of them may be a scope the code never runs in, and a wrong class is a wrong
   label.

**Cost.** In one paired run per engine, CPU time was level on five projects (Mastodon with its own configuration
82.4 s and 82.8 s) and allocations rose by at most 0.39 %. WD19's figures and band stand. On Mastodon the methods with
the cause fell from 1,198 to 278, and 21 more read exhaustive. No diagnostic changed.

**Rejected.** *Type them in the main pass.* The types would be available to rules and to later narrowing, so a check
could change with a position that has nothing to do with it, and `effects: false` would pay as well. *Read the
scope from the per-node index after the pass.* The index gives a folded branch the scope around it, so its calls
would be typed without the narrowing that made it dead, and a wrong receiver class is a wrong label.

## Rejected and deferred alternatives

| Alternative | Why not |
| --- | --- |
| A runtime DSL (`Rigor.pure def …`) or a new `# rigor:effect` comment directive | [ADR-0](0-concept.md): application code MUST NOT require Rigor-specific annotations or DSLs; rbs-inline's `%a{}` already reaches the engine and is upstream grammar |
| Read effect labels off the generated `purity:` facet | It answers a different question (fold-safety); `Random#rand` and `Array#push` are `leaf` |
| Taint every self-call because nothing is `final` | The same closed-world posture Rigor takes for types is available and far more useful; unknown receivers still taint |
| Envelopes first, snapshot as a report (Steins' shape) | The owner's operating requirement is "nothing written in code"; a committed observation gives value on day one and needs only WD12's machinery |
| Transitive summaries for every method in the snapshot | A leaf change fans out into unattributable diffs; direct summaries stay attributable to the PR, and `reach:` shows blast radius where it matters |
| Additions-only gate by default | A removal is news (a job that stopped enqueueing); the ratchet remains an option |
| Steins-strict: no plugin ever discharges | Every Rails method is then non-exhaustive forever and the bit stops carrying information |
| Relation builders coloured `io.db.read` ("how developers think") | The catalogue never lies; the caller that materialises gets the read; value provenance is the eventual answer for "the query happens in the view" |
| `%a{pure}` interop checked on the quiet default surface | A pre-existing tag would start failing — the RFC's semantic-migration claim; gate it |
| Effect labels for exceptions, concurrency primitives, `nondet.time.system` | Out of scope (throws), no consumer yet, a lint RuboCop-Rails already owns |
| Structural-interface declared lane, `$stdout`-capture masking, complement bounds | Deferred until the carrier / a consumer exists |

## Open at Proposed

Items 1 and 2 of the original list (the `mutate` leaf names; `require` and the concurrency
primitives) were closed by WD14 on 2026-08-17. Two remain, both deferrable to the view slices:

1. Whether the view preset defaults to `lenient` or `strict`, and whether `nondet.time` in a
   template is tolerated by default (provisional: `lenient`, including `nondet.time` —
   `time_ago_in_words` is a view's daily vocabulary; `strict` excludes it).
2. Whether views enter `reach:` by default (provisional: `methods:` always, `reach:` opt-in).

## Consequences

Positive: the effect footprint of a Rails application becomes observable and reviewable with
zero annotations; envelopes are available where a team wants "never" rather than "as before"; the
engine gains a computed purity property it has been asking for; the vocabulary and diagnostic ids
read the same as Steins'.

Negative: in heavily untyped code the proven lane is small and most summaries are non-exhaustive
at first — the honest state, and the report says so; the snapshot churns on Rigor upgrades and
vocabulary changes (visible, header-dated); a new catalogue is a new hand-audited artefact to
maintain; views need a core seam (Tier D) that was removed once for lack of a consumer.

Carry-over: the `mutations` / `invalidations` slots of `FlowContribution` gain their first
producer; `ClosureEscapeAnalyzer`'s reserved "RBS-Extended call-timing effect" seat becomes
reachable; the survey corpus gains a longitudinal instrument (snapshots across Rigor versions).

## Re-evaluation triggers

- The corpus measurement of the first slice shows the proven lane too small to make `reach:`
  informative on mastodon / redmine / gitlab (working threshold: fewer than half of controller
  actions with any proven label) → revisit WD3's default posture and WD6's discharge policy.
- Snapshot churn on corpus PRs unrelated to effects exceeds what a reviewer skims → revisit WD7's
  layout (`methods:` direct vs transitive) before widening `reach:` presets.
- Steins retires or renames a shared label → the retired-spelling table and a vocabulary version
  bump; a divergence in the application-meaning roots → raise upstream before shipping ours.
- The structural-interface carrier lands → the declared lane through interfaces (WD6) is designed
  in its own slice.

## Relationship to other ADRs

[ADR-0](0-concept.md) / [ADR-5](5-robustness-principle.md) set the boundaries (no required
annotations; as strict as proven). [ADR-1](1-types.md) and
[control-flow-analysis.md](../type-specification/control-flow-analysis.md) own the purity policy
this implements. [ADR-2](2-extension-api.md) governs the `FlowContribution` slot addition.
[ADR-16](16-macro-expansion.md) / [ADR-60](60-pre-freeze-plugin-contract-consolidation.md) own the
Tier-D seam WD11 revives. [ADR-28](28-path-scoped-protocol-contracts.md) is the shape of
convention envelopes. [ADR-45](45-unchanged-project-fast-path.md) / [ADR-46](46-incremental-dependency-graph.md)
/ [ADR-84](84-cross-file-return-memo-scoping.md) carry the persisted summaries. [ADR-50](50-release-engineering-and-stability-strategy.md)
governs the opt-in posture, [ADR-93](93-default-rbs-inline-ingestion.md) the never-bundled
compiler posture, [ADR-100](100-static-diagnostic-family-and-void-origins.md) the family-shape
discipline, [ADR-102](102-unused-code-reachability-report.md) the report-versus-diagnostic line.
The design note remains the research; this ADR is the decision.
