# ADR-102 — The unused-code reachability report is a report, not a diagnostic

Status: **Accepted, 2026-09-10.**

Tracked in: #344.

Grounding: [`docs/notes/20260813-unused-constant-fp-baseline.md`](../notes/20260813-unused-constant-fp-baseline.md)
(three-project corpus measurement, redmine adjudicated in full) and
[ADR-21](21-rubydex-evaluation.md), which already settled what Rigor consumes from
Shopify's rubydex rather than becomes.

## Summary

Fixes the decisions the
`rigor unused` slices build against ([#344](https://github.com/rigortype/rigor/issues/344)
umbrella; [#347](https://github.com/rigortype/rigor/issues/347) tracer bullet). All eight
working decisions are settled — WD5 and WD8 were carried open for one revision and closed
on 2026-08-15.

## Context

"Which code here is dead?" is a question every large Ruby codebase asks, and one Rigor
is unusually well placed to answer: it already resolves constants through Ruby's nesting
rules rather than by name matching, which is the capability that separates a real answer
from `grep`. The prompt was a 2026 report of using rubydex to find unused Rails
controllers, whose candidate list decayed `631 → 9 → 3 → 2` across three corrections and
whose author concluded the tool narrows candidates rather than producing answers.

We measured the same funnel ourselves rather than inheriting that conclusion. On redmine,
after four stages of increasingly expensive root knowledge, **57 candidates survived and
4 were genuine — 7.0 % precision**, with all 57 hand-adjudicated. Mastodon and
conference-app produced 113 and 14 survivors on the same funnel.

The intent this ADR serves: turn "which code is dead?" from an unanswerable question
into a **review queue a human can work through**, without spending any of the
false-positive budget that makes `rigor check` worth running. Those two goals are in
direct tension, and every decision below is a consequence of resolving it in the same
direction.

## Decision

The discriminating criterion, stated once because every working decision follows from it:

> **A signal whose precision is bounded by knowledge the analyzer cannot have — rather
> than by how well it analyzes — belongs in a report, not in the diagnostic stream.**

Reachability is bounded that way. Its accuracy is a function of the *root set*: routes,
DI wiring, reflection, framework naming conventions, callers outside the analysis root.
Better inference does not move it. Contrast `call.undefined-method`, whose precision *is*
a function of analysis quality — improve the dispatcher and it improves. That is the line,
and it is reusable: it decides future signals (a "probably unreachable branch" report, a
"likely unused config key") without re-litigating this one.

### WD1 — Report, never a diagnostic, at any severity

`rigor unused` is its own subcommand in the `rigor triage` / `rigor coverage` family. It
MUST NOT emit into the `check` diagnostic stream, including as `:info`. At 7.0 % precision
a diagnostic teaches people to route around the tool, which costs more than the feature
returns (AGENTS.md § Implementation Guidelines; [ADR-5](5-robustness-principle.md)).

### WD2 — Reachability from roots, not reference counting

The model is mark-and-sweep from an explicit root set. Two measured facts force this:

- **Root knowledge is the entire lever.** Subtracting route-derived roots removed 40 % /
  62 % / 67 % of the class tier across the three targets — more than every other stage
  combined — and that was with a regex extractor.
- **Widening the analysed root is not a lever.** Declarations and references are gated on
  the same analysed-file predicate, so they widen together and cancel: +1 / −3 / +2
  candidates. Rigor MUST NOT ship advice that says "add `config/` and the report improves".

An edge leaves the declaration whose code holds the reference, or the file level for code
outside every declaration. A declaration's own header belongs to that declaration: the
superclass of `class Sub < Base`, and the arguments and block of `Sub = Class.new(Base) { … }`,
put the edge to `Base` on `Sub`, while the name still resolves in the outer scope
([#1720](https://github.com/rigortype/rigor/issues/1720)). Crediting the enclosing scope
instead made a base nested in a namespace module unreachable, since the module itself is
never referenced, and rooted a top-level base even when every subclass was dead. A
superclass that is an expression rather than a constant — `DelegateClass(Foo)`,
`Struct.new(:a, Foo::X)`, `ActiveRecord::Migration[7.1]`, or a constant path on such a base
(`Migration[2.2]::MigrationRecord`) — is walked like a meta-new rvalue, so every constant in
it is part of the header
([#1733](https://github.com/rigortype/rigor/issues/1733)); reading only a constant superclass
left those unrecorded, each one a false candidate. A class
that is not an owned node, either declared outside `paths:` (`config/application.rb`'s
`Application`, an initializer, a spec helper) or a reopened gem class (WD6), is no node an
edge can leave. The references in its header and body count as file-level code of their file
instead, in that file's role
([#1732](https://github.com/rigortype/rigor/issues/1732)): `config.middleware.use MyMw` in
`Application` roots `MyMw` the way a top-level line of `config/application.rb` would, and a
spec's `module Outer; class Fake < OBase` keeps `OBase` test-reachable. Crediting the
enclosing scope instead lost that evidence whenever the scope was a module nothing reaches.
A header and a class body's own statements run when the file loads, so they root what they
name as top-level code does; a method body is rooted the same way because whether it runs
cannot be decided, and the other reading would report live code as dead. A name written in
such a file resolves to a class that file itself declares before an owned one, as Ruby's
lookup does: in a migration, `LegacyThing` under a local `class LegacyThing <
ActiveRecord::Base` stub names the stub, not the app's model, so the edge is dropped. Only
the referring file's own declarations shadow — a spec support file is never loaded with
production code, so its stub cannot hide another file's reference. A superclass never resolves to the subclass it declares: `module Api; class User < User; end;
end` names `::User`.

Whatever an undecidable declaration (WD4) reaches is undecidable too, with a reason naming
it. Otherwise the base of a subclass reached only through `"Sub#{x}".constantize` would be a
definite candidate, and deleting it would break a subclass that may be live. The spread
passes through a declaration hidden as namespace-only without listing it, so a service whose
class a spec names only as `Svc::Error` still carries the evidence to what it calls.

### WD3 — Roots are plugin-supplied

The core defines the root *protocol*; framework knowledge stays in plugins, carried by the
existing `produces:` / `fact_store` mechanism ([ADR-9](9-cross-plugin-api.md),
[ADR-2](2-extension-api.md)). `rigor-rails-routes` already interprets `config/routes.rb`
via Prism with no Rails runtime, which beats the source article's approach on two axes: no
boot, and both branches of a `get "..." if <cond>` route are visible — the step that
article had to perform by hand.

Two convention rules retire 66 % of redmine's remaining artifacts (the helper-module
pairing, and "a class whose body calls a registration DSL is a root"). Both are
plugin-shaped, which is the point.

### WD4 — `cannot-decide` is part of the output contract

A constant Rigor cannot *prove* unreferenced MUST be reported as undecidable, never folded
into "unused". Dynamic construction (`constantize`, `const_get`, interpolated names), class
names as data in YAML / locales, and ERB templates all demote. Stratify with
[ADR-65](65-diagnostic-evidence-tier-and-doc-url.md)'s evidence tier so a reader sorts by
confidence instead of reading a flat list.

An interpolated name is bounded by where its lookup starts and by its literal head. A
`const_get` starts at its receiver — the enclosing declaration when the receiver is implicit
— and, unless it passes `inherit = false`, also at the receiver's superclass chain and mixins
and at the top level; a head that does not end in `::` is the start of a name, so
`const_get("V#{version}")` inside `Migration` demotes every `Migration::V*`. A name built in
a local variable first is read through its assignments. Reading every interpolated head as a
top-level namespace demoted nothing on GitLab's `Migration[2.2]`, and its whole version
family was a false candidate ([#1734](https://github.com/rigortype/rigor/issues/1734)).
A `const_get` name with no literal head at all is bounded by the receiver alone: it demotes
everything beneath the receiver and, unless it passes `false`, beneath its superclass chain
and mixins; a `self` in a method also reaches beneath each subclass, includer, extender and
prepender the walk can name the method running on
([#4067](https://github.com/rigortype/rigor/issues/4067)). A module that a receiver the walk
cannot name includes, extends or prepends (`[Host].each { |c| c.include(Finder) }`) taints
nothing beyond those: an unbounded taint would empty the report. On `Object`, or in a
`constantize`, it bounds nothing, and any receiver's fall-through to the top level (a
module's through `Object`, a class's through `Object` among its ancestors) is not followed:
demoting every top-level constant would empty the report.

A literal `const_get` is a reference looked up in the same order. When the receiver declares
the name, that is the answer: resolving it at the top level alone left the receiver's own
constant a false candidate and kept a dead same-named top-level one alive. Past the receiver
the reading is approximate — it resolves an ancestor as written and counts `extend` — so a
name found only through an ancestor keeps every scope an ancestor could be and the top level.
Where the walk cannot name `self` — inside any block, a `def Other.x`, a `class << Other` — the
literal is read both at the enclosing declaration and at the top level; a constant receiver
that resolves only in part keeps the top-level reading
([#1761](https://github.com/rigortype/rigor/issues/1761)).

### WD5 — Whole-project only; `--incremental` is refused, not absorbed

A reachability answer is sound only over a full run, which collides with
[ADR-45](45-unchanged-project-fast-path.md)'s run-result cache and
[ADR-46](46-incremental-dependency-graph.md)'s per-file incremental path.

`rigor unused` MUST refuse `--incremental` with an explanatory message and a non-zero
exit, rather than silently forcing a full pass. The rejected option hides a real cost —
a user who asked for the fast path gets the slow one with no signal — and it makes the
soundness boundary invisible at exactly the place someone would later try to optimise it
away. A refusal is self-documenting. The behaviour MUST be pinned by a spec: the failure
mode of getting this wrong is a confidently-wrong candidate list, not an error.

### WD6 — Class and module constants only at launch

The value-constant tier stays out. `Scope#in_source_constants` is per-file by design and
is not carried in the cross-file project seed, so a value constant read from another file
never resolves and its candidacy is spurious by construction — 38 / 89 / 0 candidates
across the corpus with no way to be right. Reopening that is [#352](https://github.com/rigortype/rigor/issues/352),
with its own false-positive surface.

Ownership means **declared first here**, not declared here: reopening a gem or stdlib class
currently registers it as a project declaration, which produced three of redmine's
artifacts from a single initializer.

### WD7 — The reference corpus is wider than the analysis corpus

`PathExpansion::RUBY_GLOB` is `**/*.rb`, so `.rake` files sit inside `paths:` and are never
read — pure artifacts on two of three targets. Reading a file to harvest references is far
cheaper than type-checking it, and the report MUST take the wider corpus.

The wider corpus, the template scan, the file roles and `--entry-point` matching all read one
project root, realpath'd: the loaded config file's directory, or the working directory when
there is none or the config sits below it (`ci/rigor.yml`). The root never rises above either,
so the role rules keep reading the project; the working directory's files are read for
references too, so the corpus is never narrower than the working directory alone. A file is
parsed once however it is spelled, but each spelling keeps its references under its own role,
and its declarations are taken once, from the analysed spelling the report prints; the scan
cache keys on the root and the working directory
([#1760](https://github.com/rigortype/rigor/issues/1760)).

### WD8 — A reference carries its referrer's role

A class referenced only from its own spec is dead production code with a live test.
Counting test references as reachability hides that finding; ignoring them manufactures
noise. Neither is right, because the two are different answers rather than a stricter and
a looser one.

So an edge in the reference graph MUST carry the **role of the file it came from**
(production / test / task / config), and `used only by its own test` MUST be a reported
category rather than a bucket boundary. This is a data-model decision, not a filter: the
role has to be recorded when the edge is, so it cannot be retrofitted after #349.

Test role is decided from the path relative to the project root of WD7, and a file is test code
when any spelling of it as written below the root or the working directory reads as test code; its
realpath is read only when no written spelling lies below either, so a symlink whose target runs
through `test/` does not make production code test code (a directory above either never counts): `spec/` and `test/`
anywhere below it, `*_spec.rb` / `*_test.rb`, and the conventional end-to-end trees `qa/`, `e2e/` and
`features/` at that root (#1751; root-only because
`app/models/features/` is an ordinary namespace). Tooling trees — `rubocop/`, `keeps/`, `tooling/`,
`scripts/`, `metrics_server/` — are deliberately `production`: a class they use cannot be deleted without
breaking the tooling, so rooting it is right. A separate tooling role, reported apart, is not decided here.

A namespace is excused from the report only by a member that production reaches. One a
test names directly (`Ns::CONST`) while production reaches a declaration under it is
therefore not in this category, and one whose members only tests reach is: it is dead
production code together with them, and listing only the members would let it vanish from
every bucket. A namespace that cannot be decided (WD4) stays in that tier on the same
terms.

### Re-evaluation triggers

WD1 reopens if adjudicated precision on a corpus target clears ~80 % — high enough that a
diagnostic would stop being noise — and not before; a lower bar re-opens the argument
without changing the arithmetic. WD3 reopens if a root class turns out to be genuinely
framework-independent (project-wide config conventions), which would belong in the core
rather than in a plugin. WD6 reopens the moment #352 lands. WD7 reopens if the wider
reference corpus measurably slows a run, which the note's cost argument predicts it will
not. WD2, WD4 and WD5 are structural and have no trigger short of a redesign.

## Rejected and deferred alternatives

| Alternative | Why not |
| --- | --- |
| Ship as an `:info` diagnostic | Still trains readers to ignore output, and `:info` is the severity people filter first. The criterion does not admit a severity escape hatch. |
| Reference counting ("zero references ⇒ unused") | The naive form measured 99.7 % FP on Rigor's own `lib`; every correction in the source article was a missing root, not a missing reference. |
| Widen `paths:` as the mitigation | Measured: +1 / −3 / +2. Declarations widen with references. |
| Hardcode Rails knowledge in the core | Contradicts ADR-2's plugin boundary; the two highest-yield rules are framework conventions, which is exactly what plugins are for. |
| Consume rubydex's cross-reference index | ADR-21 Track 3 already conditions this on the LSP roadmap; the declaration substrate Rigor needs is already present — which **partially supersedes ADR-21 Track 3**'s premise that Rigor lacks a cross-file declaration index. |
| Value constants at launch | Spurious by construction until #352 lands. |
| Unused *methods* | Deferred to [#351](https://github.com/rigortype/rigor/issues/351). Rigor can reach it where a type-free indexer cannot, but the tier inherits this one's problems at ten times the volume and needs an API-boundary definition first. |

## Consequences

**Positive.** The question gets a defensible answer without touching the diagnostic
stream's trustworthiness. The root protocol is reusable by any future reachability
question. Static route parsing removes the manual step the source article could not
automate.

**Negative.** A 7 % precision report is a review queue, and the documentation must say so
plainly rather than implying a defect count — an over-sold report is the failure mode that
makes users stop opening it. Root supply also carries an asymmetry: a root source that
*over*-supplies silently hides real dead code, which is worse than one that under-supplies,
so each plugin's contribution needs its own corpus check.

**Carry-over.** The #345 probe instrumentation lives in four engine
files until #349's re-measurement is done, then comes out (tracked on #344).

## Relationship to other ADRs

[ADR-21](21-rubydex-evaluation.md) settled the rubydex question in three tracks; this is
the independent fourth question of what Rigor builds natively, and does not reopen it.
[ADR-45](45-unchanged-project-fast-path.md) / [ADR-46](46-incremental-dependency-graph.md)
own the caching boundary WD5 must resolve against.
[ADR-9](9-cross-plugin-api.md) and [ADR-2](2-extension-api.md) supply the root-contribution
mechanism. [ADR-65](65-diagnostic-evidence-tier-and-doc-url.md) supplies the tier vocabulary.
[ADR-5](5-robustness-principle.md) is the discipline WD1 enforces.
