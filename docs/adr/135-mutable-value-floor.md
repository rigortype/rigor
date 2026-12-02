# ADR-135 — Positive proof for content facts: the mutable-value floor

Status: **Proposed, 2026-12-02.**

Tracked in: #3555, #3556, #3557, #3558, #3559, #3578, #3553, #601, #3331, #3351, #3534, #3539, #3540, #3541, #3517, #2494, #2700, #3124, #1288, #409.

Grounding: `docs/notes/20261202-v050-design-mut.md`, the design record of the v0.5.0 programme for this
topic: two independent proposals, their cross-critiques, a synthesis, a red-team pass of 37 correct programs
against it, and the revised synthesis this ADR is written from. It holds the evidence (rows E1–E18 and R1–R7),
the open measurements (O1–O14), the 84-issue map and the red-team dispositions. Programme context:
`docs/notes/20261202-v050-design-horizon.md`. The maintainer ratified decisions #4, #7 and #10 of the programme
on 2026-12-02.

Archetype: deliberative.

Stakes: high. It changes inferred types engine-wide, deletes several analysis seams, and amends binding text
in the type specification.

## Acceptance criteria

The maintainer ratified this ADR as a draft (decision #7). It is accepted when all three of these hold:

1. **M0 is on master**: the runtime soundness matrix (I4), pinned at today's answers, with the rows of the closed
   issues whose seams a slice deletes and the red team's fixtures.
2. **The F15 seeded-bug number is in § Consequences**: the detections slice M1 (I12) counts, base against a
   prototype of S3's rule, split by whether the hand-off has a row.
3. **The red-team fixtures have run against an S3 prototype**, so that S3's population is measured, not read
   off prose.

Until then every design outcome below is a reading of the text. The first draft's reading was wrong for 23 of
the red team's 37 programs. Under ADR-133 A2 a `Proposed` ADR does not land on master, so this ADR and its spec
amendment (WD14) stay in a Draft PR until acceptance. M0, G0, DF, S1 and the unique-borrow fix (#3534) need no
ADR and proceed without it.

## Context

The engine keeps a value-precise answer about a mutable object (a tuple's slots, a hash shape's keys, a String
literal's value, an emptiness witness) until a syntactic scan recognises the mutation or escape that makes it
stale. Ruby's ways to mutate or reach an object are open, so each scan's list of misses is open, and each miss
is a precise answer that is wrong on a correct program. Eighty-four open issues share this one mechanism; #601
was opened as their umbrella and the corners were filed separately anyway.

Both stances exist in the tree. *Refutation*: the alias floor, opaque mutation, deferred mutation, the callee
write census (which answers "no callee" for a hand-off it cannot resolve) and the heap-slot census. *Proof*: the
construction-escape test, the remover holder scan and the effect system's local ownership. The proofs are
flow-insensitive and test a definer by name, so no precise carrier is gated on them.

The refutation scans also hold knowledge that closed issues paid for: reflective and self-yielding calls, frame
access, zero-argument `super`, and the rule that a closure which may run later is a standing way to mutate
(#3340). A redesign that deletes a scan without moving that knowledge reopens a closed issue.

The type specification states both stances as binding text. `control-flow-analysis.md` § "Fact stability and
mutation" says facts MUST be invalidated when the target can be mutated or escape, and § "Purity policy" says
methods are impure by default. § "Empty seeds of heap slots" says "A local keeps its flow precision", and
§ "Mutations a call site does not spell" lists the routes through which a fact may stay stale as "Not covered".
The code follows the second stance: a call no table lists leaves the receiver's content fact in place (#3541).

The maintainer ruled on 2026-11-19 that #3339 lands with a stale non-empty fact as a known limitation (#3351),
weighing lost detections against false positives. This ADR reverses that ruling as policy (WD1, WD14).

## Decision

### WD1 — The invariant, and the criterion

**A type may carry a content fact about a mutable object only where the engine holds positive proof that code
it did not model cannot have changed the object. The proof is one of two: the object is frozen, which proves
its own shape only (WD11); or the binding holds a grant of sole possession and every use since the grant is a
borrow on a closed list (WD2, WD5). Any other use floors the binding at that point (WD6). That includes every
spelling the engine does not recognise and every access that names no variable.**

- A *content fact* is a tuple's arity and slots, a hash shape's keys, a String or Set literal's value, an
  emptiness witness, a slot or key narrowing, a refinement over content, a remover-narrowed or value-pinned
  element, and the inferred type arguments of an allocation the engine saw made.
- A class-level fact (`x.is_a?(Array)`) is a binding fact and is untouched. A declared type is a contract
  (ADR-131) and is untouched, literal or not.
- The criterion this gives every later case: **a miss in the borrow list costs precision, never a false
  positive.** A wrong *entry* in the borrow list still can, which is why every entry is a row an oracle can
  refute (WD4).

### WD2 — One use classifier

`Source::ObjectUse` answers, for every read of a local, instance, class or global variable in a body, where the
value goes: receiver, argument (with its slot), block-pass, stored, container element, alias write, yielded,
returned, `break` or `next` value, condition, discarded, interpolated, pattern subject, singleton-class or
singleton-`def` target. It is syntax only, rides the shared node walker, records the closures a read sits in and
whether the construct repeats, and is memoised per body. A parent shape it does not name answers `other`.

The verdict (borrow, update by a row, or escape) is one function of the use, the binding's type and the `Scope`.
Its last arm is escape, and that arm is the only place "unknown" is decided. Reflective sends come through
ADR-132's view; until that view exists `send` has no row and escapes. This ADR adds no sender-name list.

**Uses that name no variable** are a closed set of frame events the classifier emits itself:

- *frame access*: `binding`, a string `eval`, `local_variable_get`/`local_variable_set` on any receiver,
  `Proc#binding` or `TOPLEVEL_BINDING` escapes every local of the frame and withdraws every grant from that
  statement on;
- *forwarding*: zero-argument `super`, `...`, and an anonymous `*`, `**` or `&` are an argument use of every
  parameter they forward;
- *a rebound `self`*: in a block whose row says `self` is the receiver (`instance_eval`, `instance_exec`,
  `class_exec`), every implicit-`self` call is a call on the receiver.

**The borrows** are the whole closed list:

1. a condition, a discarded statement or an interpolation; and, for a local in a method body only, a `return` or
   the body's last expression. In a block or lambda body the last expression and a `next` value take the row's
   block-value facet; a `break` value is the call's result. Under a rowless call, in a lambda or proc, and for a
   slot, each of these is an escape;
2. the receiver of a call whose row (WD3) applies and says it reads, and whose result neither is nor holds the
   receiver or a mutable part of it; or whose row is a mutator a seam has a transfer function for, in which case
   the fact is updated, strongly under sole possession;
3. an argument whose row says it is neither kept nor written, or an argument of a call that resolves with
   certainty to project definitions whose parameter summary (WD8) says borrowed, subject to WD7;
4. the receiver of an iterator whose block runs before the call returns. A block parameter the row says is the
   receiver, an argument or the memo joins that binding's alias group (WD9).

**Captures.** A read inside a closure not proven to run before its call returns (a lambda or proc literal, a
block of a rowless or deferred call, `define_method`) is a capture. A capture whose inner use is a read-only
borrow keeps the fact. Any other inner use, a modelled mutation included, escapes the outer binding where the
closure is made and withdraws its grant.

A call no method answers is not a borrow.

### WD3 — One object-effects table

The table is data in `data/effects/object_effects.yml`, hand-audited and oracle-checked, beside the effect
catalogue. It never reads or is generated from the builtin catalogue's fold-safety facet (ADR-103 WD3 stands).
An engine-free reader loads it once, so the effect catalogue cites its projections by reference and opens no
second file.

One row per (class, selector); a row's answer is the join over every form of the selector (with and without a
block, every arity).

| Facet | Values |
|---|---|
| receiver | reads, adds, removes (with what), reorders, rewrites, replaces, reconfigures; whether the call runs element code (`==`, `eql?`, `hash`, `<=>`, `to_s`, `coerce`, …) |
| result identity, a may-set | value; fresh; fresh holding parts; self; a part; argument *i*; the block's value; *holds self* (an Enumerator, a lazy enumerator, a `Method`, a singleton class) |
| arguments, per slot | borrowed, kept, parts kept, filled |
| block | timing (immediate or deferred); what it yields (parts, self, argument *i*, memo *i*); whether it rebinds `self`; what the callee does with the block's value |

- A selector with no row is not catalogued, and its caller escapes.
- Every existing mutator, reader, self-returner, element-reader, non-escaping-block and opaque-sink list becomes
  a projection of the table.
- A generated method has a rule, not an empty body: an attribute or member reader returns a part of its slot, a
  writer keeps its argument, a delegator takes its target's row or none.
- Plugins contribute rows through the flow contribution's `mutations` slot; `%a{pure}` gives a reads, borrowed row.
- Scope: the instance side of Array, Hash, String and Set, what they reach from Enumerable, Comparable, Kernel,
  Object and BasicObject, Struct and Data member readers as parts, and argument rows for a short list of Kernel
  and stdlib calls.

### WD4 — How rows are checked and voided

**Checked.** Oracle specs run every public method the four classes answer, inherited ones included, against the
interpreter, with and without a block, over samples that include an empty receiver, a missing key and an
identity block. **An oracle refutes a row; none proves one.**

| Oracle | Refutes |
|---|---|
| Frozen receiver | "reads", when the call raised on a frozen receiver. No refusal proves nothing: a blockless `map!` returns an Enumerator from a frozen receiver. |
| Result identity | a row that omits an identity some sample returned (receiver, element, argument, block value). |
| Reachability | a row without "holds self", when the receiver was reachable from the result. |
| Retention | "borrowed", when a sentinel argument or block value was reachable afterwards. |
| Block | "immediate", when the block had not run at return; a row silent on a block whose `self` was the receiver. |

"Reads", "fresh", "borrowed" and "immediate" are therefore hand rows, each with its reason and the samples that
failed to refute it. A public method with no row is printed by the spec, so a new Ruby's additions surface.

**Voided by owner.** A row applies only when the receiver's class is exactly the core class and its method is the
core definition. It is void, and the use escapes, when the project defines the selector on the receiver's
ancestry: a reopen, a module prepended or included into a core ancestor, a refinement, or a signature in the
project's `sig/`. A definer the discovery facts hold with certainty `maybe`, and a computed `define_method` aimed
at a core class, void every row of that class (ADR-119's certainty). The check files the dependency a later
definition needs to re-analyse the reader. A per-object definition (`singleton_class`, `extend`,
`define_singleton_method`, `class << x`, `def x.m`) is an escape of `x`. A test by name alone is rejected: it
voids a reader in every project that defines the name anywhere, and measured as today's grant it keeps almost no
carrier.

**Axioms.** Three reaches are outside the model and are stated, not checked: `ObjectSpace`; a core method
redefined by code outside the analysed paths and signatures; a file outside the analysed paths that names a
project constant or global.

### WD5 — The trigger is the binding's type; the grant is explicit

A binding is subject to the floor when its type holds a content carrier, whatever wrote it: a literal, a call
result, a fold, a multiple assignment, `||=`, a parameter typed from a call site. There is no table of
allocation sites; master's own floors are already keyed by type, and an allocation table would reopen the
enumeration on the birth side.

The type is not its own grant, because a guard can put a content fact back on a binding that has escaped. The
`Scope` keeps the grant as a fact of grant polarity in the per-local construction facts, intersected at a merge,
kept by an in-place update, dropped by a rebind:

- *sole* is stamped where the bound value is fresh (a literal, a result the table says is fresh, a parameter
  bound from a precise argument under WD7), and withdrawn at the first non-borrow use, a capture or frame access,
  until the binding is rebound to a fresh value;
- *engine-built* says the type arguments are this engine's inference, so they may be re-grown precisely;
- *frozen* is WD11; the *alias group* is WD9.

### WD6 — One floor, applied through the `Scope`

The floor is one total function: member-wise on a union, the identity on anything without a content fact,
idempotent, and wider than its input. It is today's `UnknownStoreWidening.callee_block_floor`.

- A shape or size fact floors to the nominal.
- An element or value fact floors to its class beside a gradual member with a `withheld` cause (from S4a).
- An emptiness witness drops.
- A frozen container keeps its arity and keys and floors each slot whose type is itself a content carrier.
- A proven remover-only route may keep a hash shape with every key optional.

After a statement that holds an escaping use, and on entry to a loop, block or lambda body that holds one, the
binding is rebound to its floor. Joins, fixpoints, `rescue` entry and `retry` carry it as any binding. There is no
second control-flow model and no site-ordered key.

### WD7 — Holder reads, and the unique-borrow rule

A read that hands the value to a holder is typed at its binding's floor, so the holder never records the precise
type. Two positions are exempt, because the object is still solely held when the call begins:

- a receiver is dispatched and checked on the precise type;
- an argument of a call that resolves to project definitions keeps the caller's type **only when no other slot of
  the call can reach the object**: the receiver, another argument, a splat, a block-pass, or a literal block whose
  body uses the local other than as a borrow (#3534).

"Can reach" is by alias group, a local bound to a view of the object, or a closure that captured it; before alias
groups exist, by every local copied to or from the argument in the frame. Otherwise the callee is typed with the
floor. Either way the caller's binding floors afterwards unless the use was a borrow.

### WD8 — The callee side is the same classifier

A definition's parameter summary is the classifier run over the parameter in its body: borrowed, mutated (by
kind), kept, returned, or unknown. ADR-127's criterion stands: the answer is a function of its key, the budget
counts graph quantities, and a cut, unresolved or uncertain callee answers unknown, which is escape. A caller
reads a summary as a recorded read (ADR-134). A summary is never "borrowed" for want of a read: forwarding is an
argument use, a body with frame access or not in view summarises unknown, and a generated method takes its rule.

### WD9 — Alias groups

A group's members are bindings that hold the same object: a copy between locals of one frame; a local bound to a
result the table says is the receiver, an argument or the block's value; a block parameter the table says is the
receiver, an argument or the memo. A modelled mutation through any member applies to every member; a non-borrow
use of any member floors every member. A result that only *holds* the receiver (a view) is not a member: it
escapes the receiver unless it is discarded. Nothing deeper is modelled.

### WD10 — Non-local holders

A slot (an instance, class or global variable, a constant, a Struct or Data member, an index slot) is under the
same invariant, with two possible proofs: frozen (WD11), or an unexposed slot with a complete record in which
every use is a borrow. Generated readers, a method whose result may be the slot, and `instance_variable_get`
expose a slot; an instance variable's record is complete only when every method of the class, its reopenings and
its project subclasses is read with certainty; a constant or global is nameable from any file and has no complete
record. Every other slot is floored at the store. Until S6, a slot keeps today's reading and each stale matrix
cell names its issue. Whether the second proof is offered at all is deferred (D-a).

### WD11 — The frozen proof

Frozen is a property of a value expression: `.freeze` on a fresh literal, or a String literal the parser marks
frozen (per literal, `%w` elements included, under the file's magic comment). `dup`, `String.new` and an
interpolated string are fresh and unfrozen; `+x` is `x` itself unless `x` is frozen; a chilled literal is not
frozen. Frozen proves the container's own shape only. A slot or member whose type is a content carrier floors at
any escape of the container, and a Data or Struct instance proves nothing about its members' content. The
exemption and that slot floor ship in one slice, so no slice removes a floor today's seams apply.

### WD12 — Guard facts on a binding without the grant

A guard can establish a content fact on a binding with no *sole* grant (a parameter, an escaped or captured
local, a local bound from a slot). Such a fact is certain only until the next statement that can run unmodelled
code: a rowless or unresolved call, a call on a callable, a `yield`, or a row that runs element code. Then it
splits:

- its *size half* drops: `size`, `length`, `empty?`, `any?` and `count` answer as the nominal does, so no derived
  value carries the fact;
- its *element half* stays only as nil-suppression: an element read (`first`, `last`, `pop`, `shift`, a guarded
  key) answers its non-nil type with ADR-101's optimistic mark, and no certainty judgment (the always-truthy rule,
  branch and `case` elision, the `==`/`zero?`/`positive?` folds) may rest on it.

This amends ADR-101: its exclusion of shape-tier reads is lifted for answers that rest on a witness. Until S8
the fact keeps today's lifetime and the deferred-closure scan stays.

### WD13 — The String floor stays gradual where unproven

An unproven floor of a String is the gradual String; a floor after a seen mutator is the nominal. A nominal floor
can put a finding on correct code against a literal-typed declaration; a gradual one can only lose one. WD11
removes most of the population. A nominal floor is deferred (D-c).

### WD14 — Spec amendments, effective on acceptance

`control-flow-analysis.md` contradicts itself: § "Empty seeds of heap slots" (the idiom paragraph and its "A
local keeps its flow precision") and § "Mutations a call site does not spell" (its MUST list read as the whole
rule, and its "Not covered" list read as accepted scope) contradict § "Fact stability and mutation"'s MUST and
§ "Purity policy"'s impure default. This ADR keeps the latter two and amends the rest. The amendment is drafted
in the same PR and takes effect on acceptance:

| Passage | Change |
|---|---|
| § Fact stability and mutation, opening | Stays, and states WD1 with "content fact" defined. |
| § Targeted invalidation, the two MAY clauses | For content facts: MUST floor unless the use is a borrow. "MUST NOT invalidate every local binding fact" stays. |
| § Empty seeds of heap slots, idiom paragraph | "A local keeps its flow precision" is replaced by a pointer to WD1; the untracked slot mutation becomes a known deviation (WD10, S6). |
| § Mutations a call site does not spell | The MUST list becomes examples of the rule. "Not covered" becomes a list of known deviations, each a stale matrix cell, deleted when its cell turns sound. The frozen-`yield` bullet is a precision limit, so it moves out of the list; WD11 removes it. |
| § Proof obligations for stronger fact retention | The two proofs of WD1, normative. |
| § Purity policy | Stays; the receiver drift (#3541) is a known deviation until S3. |
| `inference-engine.md`, the `empty?` narrowing bullet | The stale `pop` answer of #3351 is a known deviation until S8, not an accepted trade. |

**This reverses the 2026-11-19 ruling on #3351** that a stale non-empty fact is an accepted known limitation.
The ruling's reason, that a floor gives up detections, is answered by I12 and acceptance criterion 2: the
detections given up are counted before the ADR is accepted and before any behaviour slice lands.

### WD15 — How it ships, and the process rule

A slice that only removes or re-words findings lands directly: the set of diagnostics that fire is not contract
and a floor imposes no discipline (ADR-50). A slice whose adjudicated corpus diff adds a row on correct code, or
loses more than a handful of true positives, ships as a `:behaviour` feature of the bleeding-edge overlay with its
id in the cache identity. A measurement switch selects the old and new reading for one run, per seam, until the
old seams are deleted.

The precision cost of a slice is stated as shaped types kept and lost. The precise-expression ratio counts a shape
and its nominal alike, so it cannot carry that number. The coverage ratchet gains `shaped_share` through slice G0
(decision #10; first reading 0.0537). Whether acceptance of this ADR authorises the pin moves the slices predict is
decided together with the acceptance. The detection cost of a slice is stated from seeded bugs (I12), because a
corpus of correct programs holds none to lose.

A spelling that keeps a stale fact is a row of the soundness matrix on #601, not a new issue. A spelling that
floors is filed only with a corpus row. The reviewer and lane skills say so.

### Deferred decisions

| | Decision | Trigger |
|---|---|---|
| D-a | The census proof for unexposed instance variables, instead of "frozen or floored" for every slot | The two-arm slot measurement on Mastodon, Redmine and `lib` (note O2) |
| D-b | Reading a `maybe` definer more narrowly than "void every row of the class" | The per-target collision count, and ADR-134's views for the methods family (O6) |
| D-c | A nominal floor for an unproven String | The two-arm measurement with the frozen proof on (O3) |
| D-d | "A copy is an escape" instead of alias groups | The inline-fixture run shows only the four pinned rows, and the maintainer accepts re-pinning them (O1) |
| D-e | Loop-carried value pins at an unproven back edge | Its own measurement |

## Invariants and gates

| | Invariant | Gate |
|---|---|---|
| I1 | Unknown is escape; a use that names no variable is a use. | One last arm. A spec per parser node class asserts every non-borrow position escapes; a second feeds a rowless selector to every position; a third feeds each frame event. |
| I2 | A row survives CRuby. | WD4's five oracles over every public method of the four classes under the Flake's Ruby; hand rows name their samples; uncatalogued methods are printed. |
| I3 | No mutator, reader or self-returner name is spelled outside the table. | A source ratchet in ADR-132 WD5's form over `lib/`, exact counts, down to zero. |
| I4 | No inferred type rejects the value Ruby computes. | The runtime soundness matrix (M0): construction × route × observation, run under CRuby and the type probe; each cell `sound` or `stale(#issue)`; a `precise` column for borrow rows; non-vacuity asserted. Rows: open issues, closed issues whose seams a slice deletes, the defects, the red team's fixtures. |
| I5 | Withholding is monotone. | Metamorphic: replacing a modelled mutation with an opaque use may only shrink the diagnostic set. |
| I6 | One floor, total. | A property spec: idempotent, accepts its input, member-wise, identity on non-carriers; the other floor functions reach zero callers. |
| I7 | A row is void under a project definer. | One matrix row per route: reopen, prepend, include, refine, `method_missing`, a signature-only method, a computed definer, each per-object route. |
| I8 | A guard fact without the grant certifies nothing, directly or through a derived value. | ADR-101's paired specs, each decline beside an owned control that still elides, a row per derivation. |
| I9 | A summary is a function of its key, read as a recorded read, never vacuous. | ADR-127's permutation spec; warm equals cold on callee rows; each forwarding form, frame access and generated method expects anything but "borrowed". |
| I10 | A move changes nothing; a behaviour slice changes only what it names. | `tool/engine_diag_diff.rb` over the survey corpus and `lib`, every row adjudicated; allocation A/B neutral for moves; a behaviour slice states its shaped-tier delta. |
| I11 | The effect catalogue opens only its own file. | ADR-103 WD3's spec, plus a line pinning that the table loads first. |
| I12 | The detection a slice gives up is known before it lands. | A seeded-bug run: a typo'd key and a wrong element method injected after each hand-off of a literal-carrying local, base against head, split by whether the hand-off has a row. The number goes into § Consequences. |
| I13 | A seam is deleted only after its knowledge has moved. | With that seam alone switched off, every matrix row is unchanged; the deletion is its own neutral PR. |

## Slices

One pull request per slice. "Neutral" means an empty diagnostic diff on the survey corpus and `lib` and a
neutral allocation A/B. The issue map per slice is in the note's § "The 84-issue map".

| Slice | What lands | Depends on | Kind | Tracked in |
|---|---|---|---|---|
| S0 | This ADR as a Draft PR, with WD14's spec text and the reviewer and lane skill wording. | — | Docs | this PR |
| M0 | The runtime soundness matrix (I4, I5, I7) at today's answers, with the closed-issue rows (#3340; #2608's rounds; #2555 L3; the opaque-mutation shapes) and the red team's fixtures. | — | Neutral, tests | #3555 |
| G0 | `shaped_share` in `rigor coverage` and the ratchet (decision #10). | — | Neutral, tooling | #3556 |
| DF | The Set mutators and the self- and argument-returning results on today's seams, from oracles over inherited methods; `mutators: set` in the effect catalogue. Called 135-F1 in the v0.5.0 plan. | — | Behaviour: false positives removed | #3539, #3540 |
| M1 | The seeded-bug run (I12) and the red team's fixtures against a prototype of S3's rule. | M0 | Measurement | #3557 |
| S1 | The whole table; every legacy constant a projection; the oracles; the generated-method rules; I3 at today's count. | DF | Neutral | #3559 |
| S2 | Floor and table corrections: the single member-wise floor; kinds (a grower keeps the non-empty witness, a remover keeps the element type); deferred enumerators; acceptance-based tuple stores. | S1 | Behaviour, small | #3517 |
| S3 | Call positions of locals: a non-borrow receiver or argument use floors, rowless and unresolved included; frame access as an event; voiding by owner and per object; the frozen proof with its slot floor; unique-borrow over copies. Deletes no seam. | Acceptance, M0, DF, G0, M1 | Behaviour | #3558; #3331, #3541, #2494, #2700; D4 (`eval` and ERB `binding`): #3578. The unique-borrow part may land first as #3534. |
| S4a | Remaining positions, the part rule, holder reads at the floor, the block and slot reading of a last expression, captures and the *sole* grant, `withheld` causes, the measurement switch. | S3, S2, G0, H-C4 (#3553) | Behaviour | #601 |
| S4b | Alias groups (WD9); then one neutral PR per seam under I13. Deferred mutation is not deleted here. | S4a | Neutral against S4a | issue to be filed |
| S5 | Parameter summaries replace the callee write census's walk (WD8). | S4a, ADR-134 S4 | Behaviour | issue to be filed |
| S6 | Non-local holders (WD10). | S4a, O2, ADR-134 S6c | Behaviour | #3124 |
| S7 | The effect system reads the classifier; local ownership goes. | S1, S4a, after #409 | Behaviour, `rigor effects` only | #1288 |
| S8 | Guard facts without the grant (WD12) and the ADR-101 amendment; then the local half of deferred mutation goes under I13. | S4a, O5 | Behaviour, then neutral | #3351 |

**Order relative to #409.** Effects default-on flips last in v0.5.0, gated only on DF's `mutators: set`
(decision #4): after the flip, that change would move committed effect snapshots. S1 is neutral and neither waits
for the flip nor holds it. S7 lands after the flip and is named in its migration note; it answers #1288 (sole
possession is `mutate.local`) and accounts for the one effects-snapshot diff accepted for v0.6.

**In v0.5.0.** M0, G0, DF, M1, S1, and S2 if S1 leaves room. S3 only if the acceptance criteria hold before the
freeze; otherwise it is the first slice of v0.6.

## Alternatives rejected

| Alternative | Why not |
|---|---|
| Alias tracking as the policy | It enumerates ways to create a holder, a list as open as the mutator list, and its misses are stale facts. It was built, and left twelve known limits and a super-linear cost. |
| Carriers off at construction | It adds findings on correct code against literal-typed signatures (nine rows on Redmine and Mastodon) and loses rows the escape floor keeps (note E1). |
| An optimistic mark on shapes and values | A stale type flows through derivations no list of consumers can gate. Kept only for nil-suppression at one element read (WD12). |
| A table keyed by allocation site | It reopens the enumeration on the birth side; master's floors are already type-keyed (E2). |
| Today's construction-escape grant as the proof | Flow-insensitive and by name; measured, it keeps 1.3% of `lib`'s shaped types and adds carriers-off's findings (E17). |
| The type as its own grant | A guard re-establishes a content fact on an escaped binding (R4). |
| A view of the receiver as a member of its alias group | A mutation through a view would need a transfer function per view; escape costs only precision. |
| Unify the vocabulary and keep the polarity | Needed, not sufficient: it cannot reach an unknown receiver, an unresolved callee, a holder or a closure. |
| Invalidate every fact at every call | It floors what no call can reach, and for unowned objects it adds findings. |
| Effect summaries as the callee proof | They are method-level and consume engine types; the dependency runs the other way. |
| The table under the builtin catalogue, or read from its fold-safety facet | ADR-103 WD3. |

## Consequences

- A literal handed to code the engine cannot read loses its shape for later reads. The call itself is still
  checked, and a resolved callee is still typed with the shape (WD7).
- **After such a hand-off, a typo'd literal key and an undefined method on an element are no longer reported
  for that binding.** Two seeded bugs show it, and the exposure scan counts 42 sites across `lib`, GitLab and
  Rails as an upper bound. The F15 seeded-bug number (I12, slice M1) goes here; it is acceptance criterion 2.
- A local passed to a signature-only method is typed at the floor for that call's result.
- A slot reachable through a reader, and every unfrozen constant collection, is floored at the store (S6).
- The seams that hunt for invisible mutation are deleted one at a time, each after its knowledge has moved; the
  seams that model a visible mutation stay and read the table.
- The effect system's ownership answer becomes the classifier's, and Set gains its mutator set.
- The coverage ratchet gains a shaped-tier figure; no pin moves on the precise-expression ratio for this work.
- **What would make this wrong:** the seeded-bug run shows the floor hiding a large share of real key and element
  bugs (then S3 lands with those argument rows first, or not at all); a second adversarial pass finds the borrow
  clauses wrong at the first pass's rate (then the ADR binds only WD1, the oracles and the matrix, and every borrow
  is a table row); or S4a's corpus diff loses many true positives (then the decision narrows to call positions).

## Relationship to other ADRs

- [ADR-5](5-robustness-principle.md): clause 1's call-site shapes are kept, since arguments are typed before
  the floor; "as strict as proven" is WD1.
- [ADR-56](56-block-captured-local-mutation.md) and [ADR-57](57-self-call-return-adoption.md): their content
  joins stay as transfer functions; their escape floors are subsumed.
- [ADR-101](101-optimistic-carrier-branch-elision.md): amended by WD12, its shape-tier exclusion included.
- [ADR-103](103-effect-labels.md): WD3 unchanged; the catalogue gains `mutators: set`; local ownership is
  replaced by the classifier (S7).
- [ADR-119](119-discovery-fact-certainty.md): certainty decides voiding.
  [ADR-127](127-callee-floor-graph-budget.md): unchanged criterion, new meaning of an edge.
- [ADR-131](131-declarations-are-contracts.md): a declaration is a contract and is not floored.
  [ADR-132](132-reflective-call-view.md): its view supplies reflective sends.
- [ADR-133](133-adr-status-decision-and-pointers.md): A2 keeps this ADR in its Draft PR until acceptance.
- ADR-134 (the read ledger): parameter summaries and the slot record are recorded reads (S5, S6).
