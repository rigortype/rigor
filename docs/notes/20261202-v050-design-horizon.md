# The v1.0 engine horizon and the v0.5.0 roadmap — design programme synthesis

Status: design record. The decisions in § "Decisions ratified 2026-12-02" were ratified by the maintainer; everything
else is a research note with no design commitments. Written 2026-12-02 against `origin/master` `56b1b2e9f` (Rigor
v0.4.9); the T1 measurement ran at `f3caad620`.

Related notes (this is the hub of the v0.5.0 design programme):

- [Read ledger and incremental reuse (#3493, ADR-134, accepted 2026-12-02)](20261202-v050-design-incremental.md)
- [The mutable-value floor (proposed ADR-135)](20261202-v050-design-mut.md)
- [References and rename (#2730, ADR-136, accepted 2026-12-02; proposed in PR #3544)](20261202-v050-design-rename.md)
- [Go to definition (#143, ADR-119 amendment)](20261202-v050-design-definition.md)
- [RbsDispatch restructuring (#3487, ADR-116 WD14/WD15)](20261202-v050-design-rbs-dispatch.md)
- [Context-free return measurements (T1, X1, T2)](20261202-v050-design-callee-summary.md)
- Background: [ty 1.0 against Rigor](20261202-ty-1.0-design-comparison.md)

## How this was produced

Two independent horizon consults (Opus 5.5 at xhigh effort and Fable 5.2) each drew the v1.0 engine and a roadmap
from v0.5.0, then critiqued each other. Four measurements ran against their open questions: T1 (one context-free
return summary per def), X1 (how often a call's answer depends on its arguments), T2 (T1 plus a depth-1 upgrade) and
M-A (variants of a mutable-value floor). Five per-topic designs each went through two consults, cross-critique, a
Fable synthesis at xhigh effort, and either an adversarial red team with a v2 revision (incremental, rename,
RbsDispatch) or a revision folding in measurement (MUT, definition). A Fable 5.2 synthesis then read the two horizon
consults, their cross-critiques, the four measurement reports (T1, X1, T2, M-A) and the five per-topic syntheses and
red teams; this note condenses it. The programme changed nothing in the repository; it filed issues for the defects
and slices it found, and the plan issue #3547 maps each slice to its issue. The probe scripts and raw runs were scratch and are not preserved.

**Claim legend.** **[V]** verified by the synthesis (a `file:line` at `56b1b2e9f`, a `gh` read, or a re-run of a
measurement's recorded data). **[M]** a figure from one of the four measurement reports. **[S]** a per-topic design's
or red team's claim with its own evidence, not re-verified. **[I]** inferred.

**Slice names** carry their track as a prefix, since the per-topic designs reuse `F1`, `S1`, `S0` and `R0`: `134-`
(read ledger), `135-` (mutable-value floor), `3487-` (RbsDispatch), `143-` (definition), `2730-` (references and
rename), `132-` (the reflective-call seam of [ADR-132](../adr/132-reflective-call-view.md)), and `H-` for a slice
only the horizon asks for.

## 0. Findings

1. **The context-free returns question is closed for v1.0** (§ 1.2). The tier saves more than 4% of allocations
   only where it changes answers. Per-context evaluation stays the default; one summary per def stays as data.
2. **The exact tier is not a speed feature either** (§ 1.2). On X1's data the only trigger with full recall serves
   4.0% of the context-free sites without an upgrade. The Fable consult's v0.8 allocation exit is dropped.
3. **#409 is not held behind the mutator vocabulary** (§ 3.3). The Opus consult's premise is false at master. One
   small slice, 135-F1, must precede the flip, and one, 135-S7, must follow it.
4. **ADR-132 is a prerequisite of less than assumed** (§ 3.4). Every v0.5.0 commitment abstains from new
   recognisers; its seam gates only 2730-R5a and R5b. It had no tracking issue; #3549 was filed afterwards.
5. **Three horizon constraints have no owner** (§ 2.3): cause by construction, the event-kinds table, and the
   corpus convention. 135-S3, as the MUT design orders it, violates the first.
6. **Every design that was attacked broke, and two were never attacked** (§ 2.2). The red teams found five stale
   answers on master, a rename offered on 24 fixtures that changes what Ruby prints, and a "neutral" move that
   changes 49 answers unseen. All three are folded in a v2. The MUT and definition designs have had no red team,
   and their first slices are in v0.5.0.
7. **The language-server token that #2730 and #143 read is not defined by the slice they cite** (§ 2.2).
8. **v0.5.0 as the designs draw it is 39 slices and 5 decisions**, with three serial chains on hot files (§ 3.6).
   A cut order is given.
9. **Backlog exits are set only where a design exists.** Both consults promised counts for the NLC, DECL and MATCH
   clusters, and no per-topic design covers them (§ 4).

## 1. The v1.0 engine on one page

Rigor at v1.0 is today's engine with four convergences finished, not a rebuild: one immutable `Scope` threaded by one
evaluator, a whole-project declaration fold, returns inferred per call context, the plugin API and the disk cache all
stay. What changes is that the engine has one of each thing it now has many of.

### 1.1 The table

| # | Claim | Direction | Status | Evidence, or what would settle it |
| --- | --- | --- | --- | --- |
| **A1** | **Flow.** One `Scope`, one evaluator; value-position constructs delegate to the statement evaluator. No use-def maps, no lazily decided narrowing. | Continues [ADR-4](../adr/4-type-inference-engine.md); ADR-116 WD6 (#1198) finishes it. | Agreed, blind. | Plugin hooks take an eager `Scope`; rigor-rs ports a single environment. |
| **A2** | **Evidence is data.** What a unit's code does to a binding (calls, writes, copies, passes, captures, stores, definers) is recorded once as unclassified rows keyed by node; a consumer classifies a row where it uses it, with the flow type. | Changes ADR-56 and the census rule in `inference-engine.md`; reshapes ADR-116 WD8. | Agreed in principle, open in form. | The local half is not a pure function of the file: the existing proof reads the project (`construction_escape.rb:102-123`, `scope.rb:1481-1483` [V]). One record for every consumer is unmeasured (F-5). First producer: 135-S3's `Source::ObjectUse`. |
| **A3** | **`Scope` fields declare their polarity** (value, grant, withhold), join, rebuild and write-back in one table. | New; removes the PROV cluster. | Agreed after critique. | No measurement, no owner. v0.6. |
| **A4** | **The calling convention exists once**, below flow and dispatch: integer slot arithmetic held to CRuby. | ADR-116 amendment (WD15). | Settled by evidence. | A 20-line function agrees with CRuby 4.0.5 on 1,344 positional, 3,024 keyword and 1,188 single-Array shapes; engine sites disagree today (#3532, #3533, #1435) [S]. |
| **B1** | **Declarations come from the whole-project fold.** No demand-driven discovery. | Continues ADR-53, ADR-85, ADR-124. | Agreed. | Open classes make any file a possible definer. |
| **B2** | **Every typing-time read of a project fact files a row**, through a sealed view per table, or `Scope`'s readers if views cost too much. | Partially supersedes [ADR-46](../adr/46-incremental-dependency-graph.md). | Agreed on the rule, open on cost. | 134 O1: allocations within 1% with recording off. 134 O2: a cold `--incremental` run within ADR-120 G3's +10%; today +27% and +10% (`docs/adr/120-incremental-by-default.md:26-27` [V]). |
| **B3** | **A position is its own fact.** The def's start line leaves the declaration comparable. | Changes ADR-89 WD1. | Agreed, open on safety. | 134 O9. An anonymous class's name still embeds its position [S]. |
| **C1** | **Returns are typed per call context**, as today. | Continues [ADR-5](../adr/5-robustness-principle.md) and [ADR-84](../adr/84-cross-file-return-memo-scoping.md). | Settled by evidence. | § 1.2. |
| **C2** | **One summary per def exists as data**: the edge digest, the floor a budget cut reads, the editor's answer, the one reader for sig-gen, annotate and lens, the carrier of per-parameter effects. | Changes [ADR-89](../adr/89-semantic-propagation-gates.md) WD2; ADR-41, #158. | Agreed after critique, open on configuration. | F-6. #2710 found 154 of 2,814 Mastodon defs disagreeing with the main pass [S]. |
| **D1** | **One reuse rule.** A cached answer is fresh when the rows it read do not meet the rows a world diff moved. No consumer keeps a key list. | ADR-134; generalises ADR-84 WD2. | Agreed. | The file-keyed edge is behind #3181 and #1634 [S]. `generation` is not a key: a round noticing changed inputs does not bump it (`project_context.rb:208-209` [V]). |
| **D2** | **Reuse is sound by gate, not by construction.** | Corrects both consults. | Settled by evidence. | Five stale answers on master: three move an answer without moving a table entry (#3535, #3537, #3538); the cutoff's key is a display string two unequal types share (#3536; `analysis/runner.rb:881` [V]). Gates: 134's I3, I5b, the file-access spy, the edit battery. |
| **D3** | **The conversion goes family by family** behind gate G-A and a stop rule. | — | Open. | 134 O3, O4, O6, O12, O15. If the stop rule fires, ADR-46's edges stay and D1 holds for caches only. |
| **E1** | **A content fact about a mutable object needs positive proof**: the object is frozen, or every use since the fact was born is a borrow on a closed list. Anything else, including any unrecognised spelling, floors the binding. | Proposed ADR-135. Changes ADR-56, ADR-76, ADR-101, `control-flow-analysis.md`. A change of direction. | Agreed by four blind proposals; settled for locals at call positions. | M-A `unclassified_only`: 0 of 4,608 rows added or removed on `lib`, Redmine, Mastodon; allocations ±0.8% [M]. Shaped 22,283 → 22,166 (−117), against −835 when every literal floors [V]. |
| **E2** | **The floor has two targets.** Shape or size facts floor to the nominal; element or value facts floor to the class beside a gradual member with a `withheld` cause. | — | Settled except its cost. | A bare nominal leaves #601 and #2700 reporting on `Integer` [M]; flooring at construction adds 9 findings [M]. Open: the gradual member's Dynamic-share cost (F-1). |
| **E3** | **The retention test is a flow-ordered use classifier**, keyed by the binding's type. | — | Settled by evidence. | Today's `ConstructionEscape` grant keeps 1.3% of shapes [M]. An allocation-site table is refuted by five probes [S]. |
| **E4** | **The same rule covers non-local holders, declarations, non-local writes and the match frame.** | Would change ADR-58, ADR-119. | Open. | Non-local holders unmeasured. For declarations the cheap discharge is unsound on three fixtures [S]. No design for the other two. |
| **F1** | **Every `Dynamic` the typing code builds takes a cause**; `withheld` is a cause family. No `Todo` member. | Tightens ADR-75, ADR-82, ADR-83. | Agreed. | 16 call lines record an origin; 330 code lines in 82 files build a `Dynamic` [V]. Unattributed share unmeasured (F-3). |
| **G1** | **Architecture buys edit latency, not cold start.** No cold-run target. | — | Agreed after critique. | The Opus consult's 24 s and 21 s targets were withdrawn. T1 cut Mastodon allocations 3.9% with no wall-time separation [M]. |
| **G2** | **The editor answers from a per-request scope and a per-buffer index cache.** | ADR-124; ADR-134 WD7. | Settled for the scope, open for the cache. | #3530: hover on a 2,351-line file went from 2.49 s and 8,887 parses to 0.62 s and 42 [S]. |
| **G3** | **The editor re-types one def after an edit inside it.** | — | Open. | F-6. |

Two claims from the consults are **not** in the v1.0 engine: the Opus consult's layer L5 ("rules read the main pass's
typed nodes": the main pass records a node's entry scope, not its type, and
[ADR-129](../adr/129-type-of-result-memo.md) stage 4 stopped on what was left), and any rise in the precision pin.

### 1.2 The context-free returns question, decided

Per-context evaluation of a user method's body stays the default through v1.0. Neither T1 nor T2 becomes a default;
ADR-5's implementation note and ADR-84 stand. Measurements:
[the callee-summary note](20261202-v050-design-callee-summary.md).

| Measurement | Result | Reading |
| --- | --- | --- |
| **T1** [M] | Allocations −38.8% `lib`, −3.9% Mastodon, −8.4% Redmine. 5 false positives added, 2 true positives lost. `lib` precision −0.55 pt, Dynamic call share +1.29 pt. | Five and thirteen times the ratchet's slack. |
| **X1** [M, re-run V] | 93.0% of depth-0 sites answer the same under all-`Dynamic` arguments, but 64% are trivial. Of non-trivial sites 80.6% are equal (9,092 of 11,275; `lib` 77.3%, Mastodon 89.4%, Redmine 86.3%). | One call in five with an informative argument depends on it. |
| **X1, triggers** [V] | Recall / upgrade share of equal sites: symptom 83.4% / 72.6%; dependency 90.2% / 72.9%; symptom with nested `Dynamic` 96.7% / 76.7%; any parameter read 100% / 96.0%. | Every trigger short of "any read" answers some calls wrong. |
| **X1, the upgrade** [V] | Depth 1 still differs from per-context at 360 of 2,183 differing sites (16.5%); 355 in `lib`. | Lossy where wrappers pass a parameter through. |
| **T2** [M] | `lib` precision −0.215 pt, Dynamic share +0.336 pt (61% and 74% recovered). Allocations −21.8% `lib`, **+4.0% Mastodon**, −1.5% Redmine. 66.9% of `lib`'s calls upgrade; 11.9% of those change type. | Fails three of the four bars the Opus consult set. |

Readings: (1) the tier pays only where it is wrong — where diagnostics are identical the saving is small or negative
[I]; (2) the best trigger below full recall leaves 2,120 of 31,242 depth-0 sites (6.8%) unupgraded and answers 73
wrong [V]; (3) the exact tier proposed by the Fable consult (serve a summary only under proof the context cannot
matter) serves 366 of 9,092 equal sites, 1.2% of all depth-0 sites, so its sizing measurement M-B need not run [V].

**Withdrawn:** the Opus consult's v0.7 milestone (T1 and T2, a 30% callee-body share, a 24 s cold run), the Fable
consult's v0.8 allocation exit, and #2710 (its probe found 242 seedable computes worth 0.09 s on Mastodon [S]).
**Stays:** claim C2, output-identical by definition. **Open as research:** T2 with a cause-gated trigger, no upgrade
for defs that never gain, and an identity arm for pass-through parameters, against a registered bar of at most 20%
of calls upgraded, at least 70% of the precision loss recovered, no row added, both pins inside slack, no corpus
worse. A depth budget above 1 needs the remaining depth in the memo key [M].

## 2. The shape constraints, reconciled

### 2.1 One list

Merged from both consults' constraint lists and invariants. A note follows a row only where the reconciliation
changed something.

| # | Constraint |
| --- | --- |
| **X1** | A neutral slice changes no answer, and its gate can say no: empty diagnostic diff on `lib`, plugins, examples, Mastodon and Redmine; neutral allocation A/B; for dispatch an answer census with a positive control. *A diagnostic diff alone saw 4 of 11 selection mutants [S].* |
| **X2** | A behaviour slice lands directly when it only removes or re-words findings; it ships behind a `:behaviour` bleeding-edge feature only when its adjudicated corpus diff adds a row on correct code or loses more than a handful of true positives. *Narrows the Opus consult's "every behaviour change is gated": [ADR-50](../adr/50-release-engineering-and-stability-strategy.md) gates a new discipline, not the set of findings.* |
| **X3** | Every withholding and every new `Dynamic` records a cause; the cause slice lands before a flip that widens. |
| **X4** | A spelling is named once: no sender, mutator, reader, definer or protocol name outside ADR-132's seam, the object-effects table or `DeclarationWalk`. A source ratchet pins each count. *Target is "no selector literal outside the table"; the 17 lists are facets, not copies.* |
| **X5** | Evidence rows are unclassified, node-keyed data with kinds from one table. No new file under `inference/` runs its own AST recursion. |
| **X6** | A claim that a set is whole is a positive witness with enumerated refusal reasons, default refuse, and a runnable witness per reason. |
| **X7** | CRuby is the oracle. Each track's matrix rows are `sound`, `stale(#issue)` or `withheld(rule)`. *One convention, not one harness (§ 2.3).* |
| **X8** | A summary or budgeted answer is a function of its key; a budget counts only quantities the graph defines ([ADR-127](../adr/127-callee-floor-graph-budget.md)). |
| **D1** | (#3487) Slot arithmetic is a leaf outside `method_dispatcher/`, naming no `Scope`, `Environment`, RBS type or Prism node. A block-parameter source answers what the method yields. |
| **D2** | Every site that lands arguments on parameters asks the kernel, or is a row of a table naming an issue. Parameter-list readers are pinned. |
| **D3** | Lookup caches are declared `TypingState` memos with an audit label, under the closure spec. No resolver object. |
| **D4** | Receiver projection is one function with a row per carrier. |
| **D5** | Only the reach module names a selection entry; the first-arm policy is visible at the caller. *"One landing for selection and binding" is the end state, not v0.5.0.* |
| **D6** | Dispatch adds no path into a user method's body. |
| **D7** | #3487 delivers the yield side; the call side is its own design. *On evidence: a splat reaches the tier as `Dynamic[top]` and three sites disagree with CRuby [S].* |
| **R1** | (ADR-134) One row schema and one validity rule; the persisted record is the recorder's ledger. *Not the ADR-129 journal, which empties with its capture and keys on nodes.* |
| **R2** | A row names a fact by the table's own key objects, with no path, line or node identity; absence, whole-table reads and site reads are expressible. |
| **R3** | The schema admits `summary(owner, side, name)`. |
| **R4** | Recording off costs nothing measurable; on stays within ADR-120 G3. |
| **R5** | A plugin's reads go through recorded channels, or the plugin is opaque; the contract says so before the v1.0 freeze. |
| **R6** | The first consumer is #3493's cache: useful alone, entries per unit, and its validity exported as a value others read. |
| **R7** | No consumer assembles a key, and no position is persisted as one. |
| **R8** | ADR-116 WD2 (#1194) is not a prerequisite. *Reversed from both consults: #1194 has no accepted interface.* |
| **M1** | (proposed ADR-135) One object-effects table as hand-audited data under `data/effects/`, checked against CRuby, shared with `Effects`, never reading the builtin catalogue's facet ([ADR-103](../adr/103-effect-labels.md) WD3). |
| **M2** | The policy is stated once as positive proof; an unknown spelling floors; two floor targets by facet. |
| **M3** | The local proof needs one recorded read, the `defines:` name edge. The callee half reads a per-def summary and walks no callee body. *Corrects "the local half reads nothing cross-file".* |
| **M4** | The grant is one `Scope` field of grant polarity with one join rule. No allocation-site table. |
| **M5** | One switch runs the corpus under old and new readings until the old seams are deleted. |
| **M6** | The decision precedes ADR-116 WD8 (#3344) and the port's content-join slices. |
| **M7** | Effects default-on does not wait for the table (§ 3.3). |
| **L1** | (#143, #2730) Nothing under `language_server/` recognises a definer or reflective spelling. |
| **L2** | Every answer carries ADR-119's certainty. Definition lists on a not-closed set, only by a table its spec binds, never by taking the first candidate. Rename refuses unless the set is closed. *Splits the Opus consult's "definition refuses below `yes`".* |
| **L3** | Freshness comes from R6's exported value. |
| **L4** | Occurrences come from a byte-coverage scan sharing no code with the walk; typed verdicts are computed on demand under the token; rename stores none. *Replaces "references read the main pass's typed nodes", which exist only for files typed in-process ([ADR-102](../adr/102-unused-code-reachability-report.md) measured five kinds of loss) [S].* |
| **L5** | A site is `(path, digest, byte range)`, resolved on demand, stored nowhere. Symbol identity is ADR-46's spelling. |
| **L6** | #143, then references, then rename. Local rename is lexical and ships alone. |
| **L7** | Rename needs a complete record for every non-vendored text file that may spell the name, at one token. |

### 2.2 Each per-topic design against the list

Only rows that do not simply hold. A **violation** must change before the named slice lands; a **deviation** is
accepted, with any debt named.

**Read ledger ([note](20261202-v050-design-incremental.md)).**

- R6, L3 — **violation** [I]: 134-S1 defines a three-tier freshness *test* on an entry's receipt, but the rename and
  definition designs read "the one world token the #3493 slice exposes". No such value is defined. Action: 134-S1
  exports the tier-1 comparable (stat packs, identities, configuration content) as a value; otherwise 2730-R4
  assembles a fourth key.
- ADR-133 A2 — **violation**: the draft said WD5–WD8 "can be ratified now" and WD2–WD4 later, but master holds only
  decided ADRs ([ADR-133](../adr/133-adr-status-decision-and-pointers.md) A2 [V]). Action: land it `Accepted` with
  WD2–WD4 as decisions deferred behind G-A.
- Inlay default — **violation**: the draft sent it to the approval queue; a default users see is on the serious list
  ([`contribution-flow.md`](../agents/contribution-flow.md):352-353 [V]).
- Edge digests — deviation **not accepted**: 134-S5a moves to v0.5.x and 134-S5b to v0.6. G-A measurements stay.
- Debts: the def's start line stays in the comparable until 134-S7, so a line-shifting hub edit re-checks through
  v0.6 (R2, R7); O1 and O2 are unmeasured, so WD2 is not ratifiable before O1 (R4); the registry attaches to
  `MEMBER_CLASSES` until #1194 lands (R8).

**Mutable-value floor ([note](20261202-v050-design-mut.md)), as revised after M-A.**

- X3 — **violation**: 135-S3 floors through the existing uncaused gradual member; `withheld` arrives only at 135-S4a,
  so the flip's Dynamic-share move would land unattributed. Action: H-C4 (neutral, no dependency; #3553) gates 135-S4a,
  which the mut note's slice table lists it under as cause-taking `Dynamic` constructors; 135-S3 does not wait for it.
- X4 — debt: 135-S3 leaves argument rows in the new table and receiver rows in legacy constants until 135-S1. Action:
  the ratchet at today's count lands with 135-S3.
- X5 — accepted on a condition: `Source::ObjectUse`'s kinds are the first rows of the event-kinds table (H-EV), landed
  as internal-spec text in the same pull request.
- M3 — from 135-S3 a row is void by owner; reading mixins and refinements per core ancestor is a second recorded read
  that must file its own edge [S]. 135-S5 requires 134-S4; built first it repeats ADR-127's defect class.
- E4 — open: 135-S6 (non-local holders) rests on an unmeasured arm; its nine issues carry no exit.

**Definition ([note](20261202-v050-design-definition.md)).**

- X6 — **unverified**: the mark rules were prototyped on seven fixtures and never red-teamed. Action: red-team
  143-S0's `candidate_set` before 143-S3 advertises the capability for methods.
- L3 — debt: site reads take bundles from the fold view, not recorded readers; nothing is cached in v0.5.0, so the
  debt falls due at 134-S6.
- L1 — 143-S6's member-site collector is acceptable only as a `DeclarationWalk` collector under the parity gate.

**References and rename ([note](20261202-v050-design-rename.md)), v2.** v2 folds fixes F1–F9, a must-not-break
corpus seeded with the 24 fixtures, and a second red-team round as 2730-R6's entry criterion.

- X6 — **violation in v1, folded**: v1's default arm offered, on 24 fixtures, a rename that changes what Ruby prints
  [S], after two proposals, two critiques and a synthesis had passed them. Completeness is now an empirical property
  with gates; this is the main reason method rename is deferred.
- X6 cost — **open**: every fold adds refusals with no measured cost. Three could each refuse most methods: the
  generated protocol table, code-shaped comment segments, words in unclassified text files [S]. Availability
  figures are upper bounds.
- L3 — **violation**, unchanged from v1: see the token above.
- ADR number — **violation**: v2 still claimed 134 (resolved by ratified decision 5).
- L5 with #143 — `definer.unowned` refuses a `def` "with a nil owner", but 75 of Mastodon's 76 such rows are
  attributed by a handle. It should read "a `def` no handle attributes" in 2730-R5b.
- L2 with #143 — the definition design refutes the discharge that would have widened `closed`, so every class under a
  hook-bearing module refuses.
- X4 — the roles sit in ADR-132's table, which v2 asks for two new roles and removers; 132-S0 had no issue (filed afterwards as #3550).
- 2730-R5a generates the protocol table from `references/ruby`, and a closure spec reads `references/rbs`, both
  read-only; see [`measurement.md`](../agents/measurement.md) § "Specs and gates that pass without checking".
- 2730-R1 (local rename) was not attacked and needs a red-team pass in its own review.

**RbsDispatch ([note](20261202-v050-design-rbs-dispatch.md)), v2.** v2 answers all 32 red-team rows [S].

- X1 — **violation in v1, folded**: v1's only gate on the pure moves passed a slip that changes 49 dispatch answers on
  the fixtures and 1,143 census lines on `lib/rigor/inference` with byte-identical diagnostics; three
  `rescue StandardError` sites turn a `NameError` into a decline [S]. So **3487-G0 precedes 3487-M1**. Seven of eight
  slips are now seen; the eighth changes nothing measured. The `range` landing has no prototype.
- D6 — **unchecked**. Action: a layering-spec edge rule that nothing under `rbs_dispatch/` names the user-method rung.
- D5 — ruled: selection moves onto the kernel in v0.5.0 only if its allocation A/B is flat.
- D7 — ruled: the call side (#1813, #3161, #3221, #3233) stays out of v0.5.0. It has no owner, needs 3487-G1, and
  #1813 and #3233 need 135-S3's answer on when a local's `Tuple` is still its literal. v0.6 design work.
- M6 — 3487-Y1 waits for #3359, 3487-Y2 for #3344's amendment; both leave v0.5.0.
- 3487-S1 — not a measured need: the two paths reach different overloads at 8 of 3,813 paired block-call sites, all
  from #2823 and #3531 [S]. Fallback slice 3487-P1′.

### 2.3 Findings that cross the designs

1. **ADR numbers.** The incremental and rename designs both took 134. Master ends at ADR-133 and no open pull request
   adds a higher number [V]. Resolved by ratified decision 5.
2. **`ProjectContext` and the fold's bundles.** 143-S2's fold view and 134-S1's refreshed bundles are the same edit to
   `project_context.rb` and `protection/discovery_seed.rb`; `LocalBinding` is created by whichever of 143-S1 and
   2730-R1 lands first. Each pair is claimed and sequenced.
3. **Five oracle harnesses** (135-M0's soundness matrix, 3487's parity fixture and slot oracle, 2730's must-not-break
   corpus, 143's `source_location` witness, 134's edit battery) test different observables and stay separate. What is
   shared is X7's three row states, the rule that a `stale` row names an open issue, and one published count per
   release. That convention is **H-F0**, the "FP corpus" both consults asked for.
4. **Three horizon constraints with no owner:**
   - **H-C4**: cause-taking `Dynamic` constructors, the `withheld` family and attribution in `rigor coverage` (X3).
   - **H-EV**: the event-kinds table (X5). `Source::ObjectUse` and #2730's evidence kinds each claim to be "a subset
     of the record's kinds", and nobody owns the record.
   - **H-F0**: item 3's convention.

   The shaped-tier ratchet figure gained an owner: 135-G0 (§ 4.1).
5. **ADR-132's role table has three claimants and had no issue** (#3549 since): #2730 adds roles, #143 reads the seam for `send(:foo)`,
   ADR-135 later routes reflective spellings through it. Accepted 2026-11-12; nothing has landed and no
   `lib/rigor/source/reflective_call.rb` exists [V].
6. **One summary row, three writers.** 135-S5's parameter summary, ADR-89 WD2's return summary and claim C2 all write
   `summary(owner, side, name)`. ADR-134 owns its schema.

## 3. v0.5.0 scope

### 3.1 Landed in the week before

#3491 (editor settings, closes #2726), #3492 (`textDocument/inlayHint`, #2727), #3494 and #3495 (code actions, parts
of #2728), #3499 (UTF-16 positions, #2795), #3518 (`$/cancelRequest`, half of #3493), and #3530 (per-request run
scope; open when the synthesis was written, merged since; it is 134-S0).

### 3.2 What goes in, in dependency order

"Kind": N neutral, B behaviour, T tests or tools only.

**Decisions first**, as Draft pull requests or issue comments, in this order (all ratified; see § "Decisions ratified
2026-12-02"):

| Order | Decision | Blocks |
| --- | --- | --- |
| 1 | ADR-134, accepted 2026-12-02 (decision 6), restructured for ADR-133 A2 | 134-S3's contract sentence; 134-S5a onward |
| 2 | Proposed ADR-135 (Draft), which is 135-S0 | 135-S3 |
| 3 | #143's three calls; the ADR-119 amendment rides 143-S0 | — |
| 4 | The ADR-116 amendment for #3487, with the ruling on slice S1 | 3487-F1 onward |
| 5 | ADR-136 for #2730, which is 2730-R0; accepted 2026-12-02, proposed in PR #3544 | 2730-R3 |

**Wave 1: no dependency. Start together.**

| Slice | What | Kind | Closes |
| --- | --- | --- | --- |
| #3530 | Lands. | N | — |
| 134-F1 | The cutoff compares types by equality, not by `describe(:short)`. | B | #3536 |
| 134-F2 | The `pre_eval:` publication is stored in the snapshot and diffed. | B | #3535 |
| 134-F3 | The def fingerprint gains the file's parse context. | B | #3537 |
| 134-F4 | The fold publishes each file's header anchors; corrects a cold answer, so carries its own corpus diff. | B | #3538 |
| 134-S2 | The view class in logging mode as an audit barrier; the validator registry; footprint and purity harnesses. Answers 134 O3, O5. | N | — |
| 132-S0 | The reflective-call seam, `Spellings`, the matrix and the ratchet, no consumer. | N | — |
| 3487-R0 | The `selector` Hash moves below its early return: −0.51% allocations on `lib/rigor/inference` [S]. | N | — |
| 3487-G0 | Parity fixture in two configurations, answer census with a `NameError` count, nineteen pinned mutant signatures. | T | — |
| 3487-G1 | `Inference::SlotLanding`, `Inference::SlotDemand`, the two-layer CRuby oracle. | N | — |
| 135-G0 | The shaped-tier figure in `rigor coverage` and the ratchet (§ 4.1). | T | — |
| H-C4 | Cause-taking constructors, the `withheld` family, the unattributed share in `rigor coverage`. | N | — |
| H-F0 | The row-state convention and its published count, with 135-M0. | T | — |
| 135-M0 | The runtime soundness matrix pinned at today's answers. | T | re-probes #1285, #2425, #2672 |
| 135-F1 | `Set#compare_by_identity` and `Set#reset` as mutators; `mutators: set` in the effect catalogue; 18 more self-returning non-mutators. | B | #3539, #3540 |
| #3534 | The unique-borrow rule, its own pull request. | B | #3534 |
| 143-S0 | `candidate_set`, the `:site` question, `SymbolId`. | N | — |
| 143-S1 | `LocalBinding`; the provider for locals; the capability. | B | — |
| 2730-R1 | Local-variable and block-parameter rename. | B | — |

**Wave 2.**

| Slice | Depends on | Kind | Closes |
| --- | --- | --- | --- |
| 134-S1: position-index cache, tier 1 only, exporting its token | #3530 | N for answers | #3493 |
| 134-S3: IO-boundary rows in the ledger; the plugin contract sentence | ADR-134 for the sentence | B | #3200 |
| 3487-M1 → M2 → M3: lookup, type-variable binding, projection out as pure moves, one a day; dispatch fix lanes wait | 3487-R0, **3487-G0** | N | — |
| 3487-K1: block-parameter landing through the kernel | 3487-G1 | B | #3533 |
| 3487-B3: type-variable binding through the kernel | 3487-M2, 3487-G1 | B | #3532 |
| 135-S3: call positions of locals; the frozen proof; `Source::ObjectUse`; the table file; H-EV's text | ADR-135, 135-M0, 135-F1, 135-G0; F-1 first | B | 13 issues, #3457 [S] |
| 143-S2: the fold view; `DefinitionSites` | 143-S0; sequenced with 134-S1 | N | — |
| 2730-R2: `OccurrenceScan`, byte coverage over every text file of the checkout | 2730-R0's fixtures | N | — |
| 135-S1: the whole table, every legacy constant a projection; proceeds without ADR-135 (decision 7) | 135-F1 (DF) | N | — |

**Wave 3.**

| Slice | Depends on | Kind | Closes |
| --- | --- | --- | --- |
| 134-S4: the carrying cache; the return memo moves onto it | 134-S2, 134 O5 | B | #1654 |
| 143-S3: the syntactic lane | 143-S1, 143-S2; red team of 143-S0 | B | — |
| 143-S4: the typed lane | 143-S3; F-11 first | B | #143 |
| 2730-R3: the family, the typed verdict, `textDocument/references`, partial and labelled | 2730-R2, 143-S0, 143-S2, the token | B | — |
| 3487-F1 → S1 → P1, or F1 → P1′ if S1 is struck: one value per path, two reach functions, the file split | 3487-M3; the S1 ruling | N | #3487 |
| 3487-B1: the probe never answers the first overload on a call no overload takes | 3487-S1 or P1′ | B | #3531 |
| **#409: the flip**, with its migration note | 135-F1; the last engine landing | B, a default | #409 |

**Stretch, else v0.5.x:** 135-S2; 143-S5 and S6; the six G-A measurements for 134-S5a. 2730-R4 (the lens) is v0.6.
At release prep, withhold `definitionProvider` if 143-S3 has not landed, since 143-S1 alone advertises it for locals
only [S].

### 3.3 #409 against the mutator vocabulary

The Opus consult ordered the vocabulary before the flip ("two mutation models ship on by default"); the Fable
critique rejected the hold.

- **The premise is false at master** [V]. `Effects::MutationClassifier` builds its Hash set as a union of two
  inference tables and reads the Array and String sets by reference (`lib/rigor/effects/mutation_classifier.rb:42-44`,
  `:68-70`); its own literals are `[]=` (`:30`) and `rehash`. One model, cited twice.
- **The table's arrival is neutral.** 135-S1's gate is that each legacy constant equals its projection.
- **135-F1 must precede the flip.** The effect catalogue says `Set`'s mutators "are not in a shared set yet"
  (`data/effects/core.yml:263` [V]), and `SetMutation::MUTATORS` lacks `compare_by_identity` and `reset`
  (`lib/rigor/inference/set_mutation.rb:37-41` [V]). After the flip, adding them changes default-on snapshots.
- **135-S7 must follow it.** It replaces the effect system's local-ownership answer with the classifier's, depends on
  v0.6's 135-S4a, and can change a `%a{pure}` method's verdict in either direction [S].

The owner ruled the default on 2026-08-17 and the issue schedules it for v0.5.0 [V]. The migration note names 135-S7,
says the direction rows can move, and states #1288's answer (a mutation of an owned receiver is `mutate.local`, per
proposed ADR-135 WD1). Ratified as decision 4.

### 3.4 ADR-132 as a prerequisite: what it gates

Proposed ADR-135: no (`send` has no row and escapes until the view exists). #143: no (a cursor on `send(:foo)`'s symbol
answers "no target" until then). #2730 R0–R4: no (to references a symbol is a mention). **#2730 R5a and R5b: yes** —
the generated protocol table and the full predicate, so the census that decides whether method rename is built.
ADR-134 and #3487: no. 132-S0 still belongs in wave 1, because 2730-R5b is rename's decision gate, the role
table is cheaper to widen before consumers exist, and the ADR has had no issue for three weeks. The tracking issue
was filed afterwards as #3549, and 132-S0 as #3550.

### 3.5 What v0.5.0 must not start

| # | Do not start | Why |
| --- | --- | --- |
| 1 | A context-free default for returns, or T2 behind any flag that changes default output | § 1.2 |
| 2 | #2710 as memo seeding | Measured dead; close as not planned |
| 3 | ADR-129 stages 4 and 5 (the live `type_of` memo) | Its own triggers are not met |
| 4 | Any consumer-assembled key: `generation` or `(uri, version)`, ADR-127's deferred edges memo keyed by the project seed, a receiver-insensitive memo for #2711 | R7 |
| 5 | A persisted index keyed by position | R7 (#143's issue text asks for one) |
| 6 | The language server's world and key tiers (134-S9), the 134-S5b flip, edge digests, def-unit caches | Tier 2 would serve a stale entry on the magic-comment shape the server rebuilds today [S] |
| 7 | #1538 as a stand-alone rule | It is 134-S6a |
| 8 | New floor or census modules; new mutator, reader, sender or definer lists | X4, X5; a conservative fix inside an existing module (135-F1) stays allowed |
| 9 | Flooring carriers at construction; a nominal floor with no gradual element; today's `ConstructionEscape` grant as the retention test | +9 findings on correct code; #601 still reports; 1.3% of shapes kept [M] |
| 10 | An allocation-site table, or an alias model deeper than depth-0 groups | E3; proposed ADR-135 WD9 |
| 11 | More callee-body walking for the callee floor (#2521) | 135-S5 replaces the walk |
| 12 | ADR-116 WD8 (#3344) before ADR-135; 3487-Y2 before #3344's amendment; 3487-Y1 before #3359 | M6 |
| 13 | New per-channel `Scope` side tables; provenance marks moved into values | A3, at v0.6 |
| 14 | In RbsDispatch: a binder inside `method_dispatcher/`; a projection branch per receiver kind in a caller; a raised budget row; one driver with flags; "neutral" kernel adoption at a site that disagrees with CRuby; 3487-M1 before 3487-G0; a resolve step shared by the two paths | D1, D4, D5; eight differences between the paths [S] |
| 15 | Method rename (2730-R6 on), a confirm tier or config key for it, the references lens on by default | Ratified #2730 decisions |
| 16 | ADR-116 WD2 (#1194) as a prerequisite slice | R8 |
| 17 | Code for the call-side `ArgumentShape` | Needs 3487-G1 and 135-S3's answer |
| 18 | The #409 flip before 135-F1 | § 3.3 |
| 19 | Any cold-run target | G1 |

### 3.6 Size, and what to cut first

5 decisions, 19 slices in wave 1, 10 in wave 2 and 10 in wave 3, beside 25 open issues on the milestone [V], several
outside these designs (#3517, #3515, #3521, #3501, #2754, #2729, #2116, #1651, #460). Feasible only because the tracks
are mostly disjoint by file. Three chains are serial:

- `rbs_dispatch.rb`: 3487-R0, M1, M2, M3, F1, S1, P1, with dispatch fix lanes waiting until M3;
- `statement_evaluator.rb` and `expression_typer.rb`: 135-S3 and the open move #3359, with 3487-Y1 behind both;
- `language_server/project_context.rb`: 134-S1, 143-S2, 2730-R3.

**Cut order** if the release date binds, each cut leaving the rest sound:

1. 143-S5 and S6;
2. 135-S2;
3. 3487-S1 (fallback 3487-P1′);
4. 3487-F1 and P1 (after M3 the file is about 1,100 lines; #3531 then needs a point fix);
5. 2730-R3;
6. 135-S1.

Never cut 134-F1 to F4, 135-F1, 135-G0 or H-C4: each is a defect fix or what a later flip is measured against.
134-S5a (#3552), 3487-Y1 (#3485) and 3487-Y2 (#3259) leave v0.5.0 now.

## 4. Milestones from v0.5.x to v1.0

How many minors there are is the maintainer's call; the order is what the evidence constrains. [I] marks a target
with no measurement behind its number; each milestone resets the next one's targets from its measured exit.

### 4.1 The new ratchet figure

M-A turned 835 shaped types into nominals without moving either pinned figure, because `precise_ratio` counts both
tiers alike (`lib/rigor/inference/precision_scanner.rb:92` [V]). Slice 135-G0 adds the missing figure; its gate is
that it reproduces M-A's three deltas.

- **Definition.** `shaped_share` = `by_tier.shaped` / `summary.expressions_typed` in
  `rigor coverage --format json --config .rigor.gates.yml lib`. `by_tier` is already in the JSON;
  `tool/coverage_ratchet.rb` reads only `summary` today (`:26` [V]). The shaped tier is `Tuple`, `HashShape`, range
  carriers, `App`, struct and data instances and bound methods (`precision_scanner.rb:182-185` [V]); `Array[Integer]`
  is nominal, so the figure sees exactly a floor's loss.
- **First reading.** 22,283 of 414,605 = 0.0537 at `56b1b2e9f` [V].
- **Sensitivity.** Flooring where a local reaches unclassified code: −117 (−0.0003); flooring every literal: −835
  (−0.0020) [V].
- **Slack.** 0.0002 provisionally (83 expressions) [I]; calibrate over the next fifteen merged pull requests, as #3356's
  review did for the existing figures.
- **Approval.** Adding a figure needs no approval-queue entry (`contribution-flow.md:386-387` [V]); moving its pin
  down is serious, so proposed ADR-135 should state the predicted moves (ratified decision 10).

### 4.2 The milestones

Baselines: precision 0.5995, Dynamic call share 0.4956, slack 0.0010 (`tool/coverage_ratchet.yml` [V]). Mastodon on
CI: cold 25.9–27.6 s; `--incremental` leaf edit 2.1–2.6 s, hub edit 2.6–18.7 s
(`docs/adr/120-incremental-by-default.md:26-27` [V]); adding a method to `Account` re-analyses 311 files, about
16 s (#1538 [V]). Editor: 0.62 s per hover on a 2,351-line file after #3530 [S].

| Milestone | Theme | Ratchet | FP corpus (H-F0) | Cause attribution | Edit latency | Cold |
| --- | --- | --- | --- | --- | --- | --- |
| **v0.5.0** | Stale answers fixed; decisions made; one slot arithmetic; first cache; definition and references | Both pins hold; `shaped_share` pinned at first reading; a 135-S3 move past slack parks it behind a gate-row decision. | The count exists; every `stale` row names an open issue; ADR-134's five fixtures and 135-S3's cells are `sound`; #3487's five parity violations are drift rows on #2823 and #3531. | `rigor coverage` reports the unattributed share (F-3). | A repeated request on an unchanged buffer runs `ScopeIndexer.index` zero times; 150 ms p95 on the 2,351-line file and Mastodon's `status.rb` [I]. | `bench/baseline.json` in band. |
| **v0.5.x** | 134-S5a in shadow if G-A passes; 132-S1; 3487 behaviour slices and 3487-Y1 once #3359 moves; 135-S2; 143-S5, S6 | Pins hold. | No row added on the survey corpus by a neutral slice. | — | Unchanged. | Unchanged. |
| **v0.6.0** | Grants: 135-S4a, S4b, S5, S7; the `Scope` field table (A3); 134-S5b, S6a; 2730-R4, R5a, R5b and the rename decision gate; the call-side design | Precision pin holds; `shaped_share` moves by what ADR-135 stated, through one gate-row entry; Dynamic share moves only by the gradual members' part. | Zero `stale` local-binding cells; metamorphic gate on (an opaque use in place of a modelled mutation only shrinks findings); every row 135-S4a removes adjudicated. | `withheld` is its own figure; the engine-gap share does not rise. | An empty method added to `Account` re-analyses at most 10 files in at most 5 s [I, 134 O14]; void if the stop rule fires. | No regression. |
| **v0.7.0** | One reuse rule: 134-S6b–S6d, S7, S8, S9; ADR-120's gates and the incremental default; 135-S6, S8 | Pins hold. | `--verify-incremental` and the edit battery green; no stale-answer issue open. | — | A line-shifting body edit in `account.rb` re-checks only site-row readers, within 1.5× a leaf edit [I; F-9]; cold `--incremental` within +10%; a sibling's save keeps the editor's entry. | Within ADR-120 G3. |
| **v0.8.0** | The summary as data (C2); `budgets:` (#158); ADR-116 WD6 | Byte-identical diagnostics with the summary tier on and off. | sig-gen, lens and `check` agree on every def's return type in `lib` and the survey corpus. | `analyzer_budget_cutoff` share falls if a cut may read the summary's gradual form (F-12). | Hints refresh in 300 ms on files up to 2,500 lines after an edit inside a def [I], **only if** F-6 finds a def-unit independent. | **No allocation exit.** |
| **v0.9.0** | Freeze rehearsal: budget keys, cause names in JSON, the plugin contract sentence decided | Pins hold. | No survey row added for a second consecutive minor. | The allow-list of uncaused constructors is empty. | The v0.6–v0.8 figures hold on CI. | — |
| **v1.0.0** | The freeze | Precision and `shaped_share` at or above their v0.6 pins; no rise promised. | Zero `stale` rows at default severity; every `withheld` row names its rule. | Unattributed share 0; engine-gap share below v0.5.0's. | The same figures on CI for two minors. | At or below v0.5.0's; no gain promised. |

**Structural exits, countable from source.**

| Count | Today | Target |
| --- | --- | --- |
| Sender literals outside the seam | 146 in 40 files [V], about 116 when ADR-132 was written (2026-11-12) | Pinned at v0.5.0 by 132-S0's source ratchet; 0 at v0.6 (132-S1) |
| Selector literals outside the object-effects table | 30 lists in 15 files [S] | All projections at v0.5.0 (135-S1); 0 at v0.6 |
| `rbs_dispatch.rb` | 2,600 lines | About 1,100 at v0.5.0 (3487-M3); about 400, no budget row, at v0.5.x |
| Hand-placed recorder calls | 102 in 35 files [S] | 0 for def-slot and method families at v0.6; 0 at v0.7 |
| `inference/` files with their own AST recursion | 35 [S] | Not above 35 at v0.5.0; 29 or fewer at v0.6 [I] |
| `Dynamic` constructor lines with no cause | Up to 330 [V] | A shrinking allow-list from v0.5.0; empty at v0.9 |

**Backlog exits.** Only the MUT cluster has a design mapping its issues [S]: of 84 open, v0.5.0 closes 17 (24 with
135-S2), v0.6 a further 25, 15 close as accepted precision trades, and 20 remain open after v0.6 (27 without 135-S2),
each named with its mechanism. No exit is set for NLC, DECL or MATCH (claim E4 is open); the consults' "at most 50"
and "under 60" are withdrawn until a design exists.

## Decisions ratified 2026-12-02

The maintainer ratified the following in chat on 2026-12-02. Each is serious under
[`contribution-flow.md`](../agents/contribution-flow.md) § "Decisions and the approval queue" (a default, a new ADR
decision, a gate that checks less, or a `ready-for-human` issue), and each matches the synthesis's recommendation
(ADR-135's as revised after its red team).

### #143 definition (`ready-for-human`)

Detail: [the definition note](20261202-v050-design-definition.md).

1. Implement definition as a projection over the request's fold and def handles, not as the issue's standing symbol
   index.
2. Answer on a not-closed candidate set, as a list or single answer under the design's list rules. Do not answer only
   when the set is `closed`: closed-only would answer 79% of project-defined self calls on Mastodon and 26% on
   Redmine.
3. Do not cap namespace lists.

These fold into the internal-spec section and the [ADR-119](../adr/119-discovery-fact-certainty.md) amendment when
they land.

### #2730 references and rename (`ready-for-human`)

Detail: [the rename note](20261202-v050-design-rename.md).

1. Names or code the analysis cannot narrow (`send(x)`, `define_method(x)`, `eval(x)` on an untyped receiver) make
   the rename refuse. There is no confirm tier and no config key.
2. Method rename is deferred past v0.5.0. v0.5.0 ships 2730-R0 to R3: the ADR with its must-not-break corpus,
   local-variable rename, the occurrence scan, and references with unresolved reasons.
3. Method rename is built in v0.6 only if all three hold: the census shows at least 5% of `def`-defined families
   renamable on most targets; every corpus fixture is handled; and a second red-team round on the implemented
   predicate finds no High break. Otherwise the rename half of #2730 closes at "references plus a refusal report".
4. Split #2730 so that its v0.5.0 part (2730-R0 to R3) can close on its own. The lens and the refusal-spec criteria
   (2730-R4, R5b) move to a follow-up issue.

### The horizon's serious decisions

Numbered as in the synthesis's list of thirteen; its items 1, 2 and 8 are the #2730 and #143 groups above.

- **3. Context-free returns.** They stay out of the default through v1.0 (§ 1.2). ADR-5 and ADR-84 stand. Close
  #2710 as not planned. T2 stays research against the registered bar.
- **4. #409 (effects default-on).** Flip in v0.5.0, as the last change, gated only on 135-F1 (`mutators: set` before
  the flip). Answer #1288 in the same migration note. Accept one effects-snapshot diff in v0.6 from 135-S7 (§ 3.3).
- **5. ADR numbers.** 134 = read ledger, 135 = mutable-value floor, 136 = references and rename: proposed ADR-134,
  ADR-135 and ADR-136 (Draft), opened as Draft pull requests in that order. #143 is an ADR-119 amendment; #3487 is
  [ADR-116](../adr/116-hot-file-restructuring.md) WD14/WD15. A rejected number goes to "Withdrawn numbers", as
  ADR-118's did.
- **6. ADR-134.** Accept it with WD5–WD8 decided and WD2–WD4 as decisions deferred behind gate G-A. Do not
  hold it in Draft for six measurements. 134-F1 to F4, S1 and S4 proceed. As accepted: WD1 and WD5–WD8 are decided;
  WD2–WD4 and WD10 are deferred behind G-A, and WD9 behind O9 (see the [incremental note](20261202-v050-design-incremental.md)).
- **7. Proposed ADR-135** (revised after the red team). Keep it Draft. Accept when three things hold: 135-M0 is on
  master (closed-issue rows plus red-team fixtures), the F15 seeded-bug number is in its Consequences, and the
  red-team fixtures have run against a 135-S3 prototype. 135-M0, 135-G0, the defect fixes, 135-S1 and #3534 proceed
  without the ADR.
- **ADR-136** (references and rename, 2730-R0) was accepted by the maintainer on 2026-12-02; its file is proposed in
  PR #3544.
- **9. #3487.** Accept WD14 and WD15. The call side is a separate design. Close #1739 as a duplicate of #1813. Decide
  slice 3487-S1 at ratification; the fallback is 3487-P1′.
- **10. Ratchet.** Add `shaped_share` now via 135-G0 (first reading 0.0537). Whether ADR-135's acceptance authorises
  its predicted pin moves (−0.0003 for 135-S3 on M-A's proxy) is decided together with ADR-135.
- **11. Inlay hints default-on.** Wait for 134 O8 and `workspace/inlayHint/refresh`.
- **12. v0.5.0 size.** 39 slices in three waves, cut in the order of § 3.6. Move 134-S5a and 3487-Y1/Y2 out now.
- **13. Later.** The incremental default at v0.7 ([ADR-120](../adr/120-incremental-by-default.md)); `budgets:` keys
  at v0.8 (#158); #1194 stays off the critical path.

## 5. Cheapest early falsifiers still worth running

Already answered, not to run: M-B (by X1), the cutoff key's injectivity (#3536), T2, M-A, and how often #3487's two
paths diverge.

| # | It can falsify | Measurement | Cost | If it fails |
| --- | --- | --- | --- | --- |
| **F-1** | "135-S3 fits v0.5.0 without a pin move"; E2's cost | M-A's `unclassified_only` arm with the element floor replaced by `UnknownStoreWidening.callee_block_floor`, the floor moved from birth to the escaping statement, rowless receiver uses counted as escapes. `rigor check --no-cache --no-baseline --workers=0` on `lib`, Mastodon, Redmine, plus `rigor coverage` on `lib`. Report rows, precision, Dynamic share, shaped tier, and the #601 and #2700 repros. | A small patch, four runs | Past slack: 135-S3 leaves v0.5.0. A row added: the gradual member is wrong and E2 reopens. |
| **F-2** | "The world is enumerable by a validator registry" (D2) | 134 O6: on Mastodon with `pre_eval:` and `parameter_inference: true`, edit each input of each non-fold part, compare warm with `--no-cache`. | No production code | Each "nothing happened" is a stale answer to file; unregistered parts stop v0.5.0 at 134-S4. |
| **F-3** | Nothing; a baseline | `rigor coverage --protection --format json lib`; count holes outside `tractability_summary` by file. | One run | — |
| **F-4** | "One token serves hover, references and rename" (R6) | A language-server spec, no `didChangeWatchedFiles`: edit a sibling's body, add a sibling method, edit `sig/`, edit `db/schema.rb` under rigor-rails; the request must answer differently after each. | One spec file | A plugin-read input needs its own token row before 2730-R3. |
| **F-5** | "One event record replaces the scans" (A2, X5) | A throwaway walk over `lib`, Mastodon, Redmine computing each block's and def's write and mutation sets once, compared with `CapturedLocals.writes` and `ConstructionEscape.escaped?` at each call site. | One script, three runs | More than five consumer-specific categories: `Source::ObjectUse` stays ADR-135's own record and H-EV shrinks to a naming table. |
| **F-6** | "A def-unit is a real boundary" (C2, G3) | Extend `tool/work_census/seed_probe.rb` to evaluate each def from a fresh evaluator with its class context only; split the 154 (Mastodon) and 258 (`lib`) disagreements by cause. | A day | Any cause beyond configuration frames: no def-unit cache, v0.8's editor exit withdrawn. |
| **F-7** | "Method rename is worth building" | Read the remaining ~34 of #2730's 64 computed sinks; run each runnable suite under `TracePoint.new(:call)`, recording a sink reaching a renamable method. | Reading, three suite runs | One name built on an explicit untyped receiver: 2730-R6 leaves the roadmap. |
| **F-8** | "ADR-135's borrow list and #143's mark rules are right" | A red-team round on each design with runnable fixtures under CRuby and the engine or prototype. | One agent round each | A High row is folded before 135-S0 or 143-S0 is accepted. |
| **F-9** | Nothing; v0.7's baseline | An `engine-warm` CI journey inserting a blank line above the first def of `app/models/account.rb`. | One CI journey | If already small, 134-S7 is not worth its differential. |
| **F-10** | "Sealed views are affordable" (B2) | `tool/engine_alloc_ab.rb` with views over the def-slot family, `--no-cache --workers=0`, on `lib` and Mastodon. | One prototype branch | Above 1%: the gateway fallback; decide before WD2. |
| **F-11** | "The typed lane's single answers are right" | A Redmine test subset under `TracePoint.new(:call)` recording caller position and callee `source_location`; ask the provider at each explicit-receiver site. | One booted copy | Any wrong single answer: 143-S4 refuses more. |
| **F-12** | "A budget cut can read the summary's gradual form" | List the rules that fire on a union with a `Dynamic` member. | Static reading | v0.8's cause exit shrinks. |

## 6. Risks, and what would make this roadmap wrong

- **The returns verdict is driven by `lib`.** 355 of 360 lossy upgrades and 1,763 of 2,183 differing sites are in
  Rigor's own code. On Mastodon a dependency trigger has 95.1% recall at 42.7% cost and fails once in 204 [V]. T2
  still costs allocations there; a Rails-shaped corpus showing a saving would reopen the question.
- **The floor's real cost is unmeasured.** M-A measured a different floor from the one proposed ADR-135 specifies.
  F-1 is one small patch away, and everything in 135's v0.5.0 scope after 135-F1 depends on it.
- **Two designs have had no red team** (F-8). In the three that had one, a review or a gate saw only the shapes
  someone had written down.
- **The reuse conversion may stop.** If G-A fails, v0.6's and v0.7's edit exits are void, ADR-46's edges stay, and
  ADR-134 is four fixes and two caches — still worth v0.5.0.
- **The scope is large.** The plan is wrong if the three serial chains collide; apply the cut order early.
- **What the synthesis did not verify.** It re-ran X1's analysis and M-A's tier counts from recorded data and checked
  the [V] citations. It did not re-run any engine arm, red-team fixture, the #143 or #2730 probes, or the slot oracle.
- **The roadmap is wrong outright if** the maintainer holds that a precise carrier after a hand-off is worth some
  false positives. Then ADR-135 narrows to call positions and E1 is a policy for locals only. The other such
  question, whether rename should work most of the time, was answered on 2026-12-02: it refuses.
