# ADR-135 — Positive proof for content facts: the mutable-value floor

Status: **Accepted, 2026-12-04.**

Tracked in: #3555, #3556, #3557, #3558, #3559, #3578, #3553, #601, #3331, #3351, #3534, #3539, #3540, #3541, #3517, #2494, #2700, #3124, #1288, #409, #3646.

Grounding: `docs/notes/20261202-v050-design-mut.md`, the design record of the v0.5.0 programme for this
topic: two independent proposals, their cross-critiques, a synthesis, a red-team pass of 37 correct programs
against it, and the revised synthesis this ADR is written from. It holds the evidence (rows E1–E18 and R1–R7),
the open measurements (O1–O14), the 84-issue map and the red-team dispositions. Programme context:
`docs/notes/20261202-v050-design-horizon.md`. The maintainer ratified decisions #4, #7 and #10 of the programme
on 2026-12-02. The detection figures are slice M1's report on #3557 (instruments: #3644) and the two consult
reports of 2026-12-04 that re-ran it under other floors. `docs/notes/20261204-adr135-mut-floor-consult.md` holds
both reports, their commands, the measured floor variant and the review's later-use scan.

Archetype: deliberative.

Stakes: high. It changes inferred types engine-wide, deletes several analysis seams, and amends binding text
in the type specification.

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

The maintainer ruled on 2026-11-18 that #3328 lands with one such route as a known limitation (#3331): a hash
shape handed to a call on an untyped receiver keeps its shape, so `o.foo(h); puts 1 if h[:a]` reports an
always-truthy condition although `o.foo` may have written `h[:a]`. Its "Revisit when" weighs the floor against the
detections a floor gives up. This ADR revisits that ruling (WD1, WD6, WD14). The ruling of 2026-11-19 on #3351 is
a different one: a guard fact, accepted to remove a false `call.possible-nil-receiver`, which belongs to WD12 and
slice S8.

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
- **What an unproven use withdraws is certainty about values and element classes, and about every size but the
  one a kept key set implies. It does not withdraw a closed hash shape's key set.** No false positive the floor
  removes reads a key outside the shape, and every typo'd-key detection needs only that the key is outside it
  (§ Consequences). So a closed hash shape floors to its own keys with every value gradual (WD6).
- **The kept key set is this ADR's one stated exception to the invariant** (#3646). It is a content fact with no
  proof behind it. Every universal sentence below (the criterion, I5, I8, WD7, WD10, WD12) reads with that
  exception, and WD6 lists what it contradicts.
- The criterion this gives every later case: **a miss in the borrow list costs precision, never a false
  positive.** A wrong *entry* in the borrow list still can, which is why every entry is a row an oracle can
  refute (WD4). So can a finding that rests on a kept key set (#3646).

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

> **Partially superseded by [ADR-138](138-run-points-and-deferred-entry.md) (WD3).** This rule decides the outer
> binding's grant, and stands. What the closure's body may read at entry is ADR-138's deferred-body entry rule: a
> content fact on a captured local enters the body at the floor unless frozen, a read-only capture included.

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
idempotent, and wider than its input. It is today's `UnknownStoreWidening.callee_block_floor` for every carrier
but a closed hash shape, for which S3 extends it.

- A closed hash shape with at least one key floors to the same keys, still closed, with every value gradual.
  **Each key keeps its presence**: a required key stays required and an optional key stays optional.
  `{ name: "x", age: 3 }` keeps the keys `name` and `age` and nothing about their values. The rule is keyed by
  type (WD5): any such shape, whatever wrote it, a literal or a signature's return.
- An empty closed shape is an emptiness witness, and floors to the nominal as an open shape does.
- A tuple's shape, and any size fact but the one a kept key set implies, floors to the nominal. A String floors
  by WD13.
- An element or value fact floors to the gradual member alone, a literal member included, with a `withheld` cause
  (from S4a). It does not keep the class as a `Dynamic` facet (amendment of 2026-12-17, #4016).
- An emptiness witness drops.
- A frozen container keeps its arity and keys and floors each slot whose type is itself a content carrier.
- A proven remover-only route may keep a hash shape with every key optional. That is a transfer function on a
  proven route, not part of the floor.

**Why the floor never changes a key's presence.** Making kept keys optional reads as the more careful floor,
since unread code may have deleted one. Measured, it puts a finding on correct code: Redmine's
`lib/redmine/wiki_formatting.rb:33` gains a `def.return-type-mismatch`, because a method whose result is the
floored hash no longer fits the record its inferred signature pins. Making them required is wrong the other way:
a `{ name: String, ?age: Integer }` from a signature, floored with `age` required, draws always-truthy findings
on `h.key?(:age)` and `h.size == 2` that today's engine does not. The required-key variant added no row on
Redmine or Mastodon; gate item 2 measures the presence-keeping floor, which stays wider than its input.

**What the kept key set contradicts** (#3646, a known deviation). The key set is kept because the measurement
favours it, not because anything proves it:

- *WD1's criterion.* A rowless callee that adds or removes a key, sets `default=` or `default_proc=`, or calls
  `compare_by_identity` is a miss that costs a finding on correct code, not precision.
- *Sizes.* A closed shape whose keys are all required is a size fact. After the hand-off `h.length` still reads
  `2` and `h.keys` is still a 2-tuple.
- *Derived values.* `ks = h.keys` is a fresh value, so it takes the *sole* grant (WD5) and carries the unproven
  key set under a proof of its own. This is the flow § Alternatives rejected holds against an optimistic mark on
  shapes. It is accepted here for this one fact; D-g is what would remove it.
- *WD12 and I8.* A guarded binding without the grant loses its size half at the next unmodelled call. A floored
  shape, with no guard at all, goes on certifying its size and key presence. The floored binding therefore
  certifies more than the guarded one.
- *WD7 and WD10.* A holder read at the floor records the closed key set, and so does a slot floored at the store.
- *I5.* Replacing a modelled `h[:added] = "y"` with an opaque `o.add(h)` adds a finding on `h[:added].upcase`,
  which reads `nil`. I5's gate exempts findings that rest on a kept key set; each is a `stale(#3646)` matrix row.

After a statement that holds an escaping use, and on entry to a loop, block or lambda body that holds one, the
binding is rebound to its floor. Joins, fixpoints, `rescue` entry and `retry` carry it as any binding. There is no
second control-flow model and no site-ordered key.

### WD7 — Holder reads, and the unique-borrow rule

A read that hands the value to a holder is typed at its binding's floor, so the holder never records the precise
type. (It does record a kept key set: WD6, #3646.) Two positions are exempt, because the object is still solely held when the call begins:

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
record. Every other slot is floored at the store, by WD6's floor, a kept key set included. Until S6, a slot keeps today's reading and each stale matrix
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

A key set WD6 keeps is outside this split until D-g is decided (WD6, "What the kept key set contradicts").

This amends ADR-101: its exclusion of shape-tier reads is lifted for answers that rest on a witness. Until S8
the fact keeps today's lifetime and the deferred-closure scan stays.

> **Partially superseded by [ADR-138](138-run-points-and-deferred-entry.md) (WD1, WD2, WD4).** The trigger list
> above is extended, not replaced: every trigger it names stands, and ADR-138's run point at level `:foreign`
> adds implicit conversions and the code an operand runs. The split stands. "Until S8" is overtaken for a local:
> ADR-138's slices R6 and R9 do S8's work on a local behind an interim sole proof, without waiting for S4a.

### WD13 — The String floor stays gradual where unproven

An unproven floor of a String is the gradual String; a floor after a seen mutator is the nominal. A nominal floor
can put a finding on correct code against a literal-typed declaration; a gradual one can only lose one. WD11
removes most of the population. A nominal floor is deferred (D-c).

### WD14 — Spec amendments, effective on acceptance

`control-flow-analysis.md` contradicts itself: § "Empty seeds of heap slots" (the idiom paragraph and its "A
local keeps its flow precision") and § "Mutations a call site does not spell" (its MUST list read as the whole
rule, and its "Not covered" list read as accepted scope) contradict § "Fact stability and mutation"'s MUST and
§ "Purity policy"'s impure default. This ADR keeps the latter two and amends the rest. The amendment lands
in the same PR as this ADR:

| Passage | Change |
|---|---|
| § Fact stability and mutation, opening | Stays, and states WD1 with "content fact" defined. |
| § Targeted invalidation, the two MAY clauses | For content facts: MUST floor unless the use is a borrow. "MUST NOT invalidate every local binding fact" stays. |
| § Empty seeds of heap slots, idiom paragraph | "A local keeps its flow precision" is replaced by a pointer to WD1; the untracked slot mutation becomes a known deviation (WD10, S6). |
| § Mutations a call site does not spell | The MUST list becomes examples of the rule. "Not covered" becomes a list of known deviations, each a stale matrix cell, deleted when its cell turns sound. The frozen-`yield` bullet is a precision limit, so it moves out of the list; WD11 removes it. |
| § Proof obligations for stronger fact retention | The two proofs of WD1, normative. |
| § Purity policy | Stays; the receiver drift (#3541) is a known deviation until S3. |
| `inference-engine.md`, the `empty?` narrowing bullet | The stale `pop` answer of #3351 is a known deviation until S8, not an accepted trade. |

**This revisits the 2026-11-18 ruling on #3331**, that a shape handed to a call on an untyped receiver stays
precise as a known limitation. That ruling weighed a floor's lost detections against the false positive. I12
counted them before any behaviour slice lands, and WD6's floor is the one that keeps the detections no false
positive depends on (§ Consequences). The 2026-11-19 ruling on #3351 is not the one S3 revisits: its last table
row above re-words it as a deviation, and its own trade is measured with S8 (WD12, note O5).

### WD15 — How it ships, and the process rule

A slice that only removes or re-words findings lands directly: the set of diagnostics that fire is not contract
and a floor imposes no discipline (ADR-50). A slice whose adjudicated corpus diff adds a row on correct code, or
loses more than a handful of true positives, ships as a `:behaviour` feature of the bleeding-edge overlay with its
id in the cache identity. A measurement switch selects the old and new reading for one run, per seam, until the
old seams are deleted.

The precision cost of a slice is stated as shaped types kept and lost. The precise-expression ratio counts a shape
and its nominal alike, so it cannot carry that number. The coverage ratchet gains `shaped_share` through slice G0
(decision #10; first reading 0.0537). The acceptance of 2026-12-04 authorised no pin move. S3's measured delta is
inside the slack (§ Consequences), but it is a lower bound, and the slack is one budget that every v0.5.0 slice
moving the figure draws on together. A slice that needs a pin to move asks for it in its own PR. The detection
cost of a slice is stated from seeded bugs (I12), because a
corpus of correct programs holds none to lose.

A spelling that keeps a stale fact is a row of the soundness matrix on #601, not a new issue. A spelling that
floors is filed only with a corpus row. `docs/agents/measurement.md` § "CRuby-oracle row states" (a content-fact
row with no issue of its own cites #601) and `docs/agents/parallel-lanes.md` step 9 (a missed spelling is one
more row of the existing issue) carry the rule. #3646 is not such a spelling: it is the deviation WD6 decides,
with its own trigger and gate rows, so its rows cite it.

### Deferred decisions

| | Decision | Trigger |
|---|---|---|
| D-a | The census proof for unexposed instance variables, instead of "frozen or floored" for every slot | The two-arm slot measurement on Mastodon, Redmine and `lib` (note O2) |
| D-b | Reading a `maybe` definer more narrowly than "void every row of the class" | The per-target collision count, and ADR-134's views for the methods family (O6) |
| D-c | A nominal floor for an unproven String | The two-arm measurement with the frozen proof on (O3) |
| D-d | "A copy is an escape" instead of alias groups | The inline-fixture run shows only the four pinned rows, and the maintainer accepts re-pinning them (O1) |
| D-e | Loop-carried value pins at an unproven back edge | Its own measurement |
| D-f | An assumption-tier finding for the element detections WD6 gives up: the type from before the floor is kept in a per-local slot that only a separate, `strict`-only `call.undefined-method` rule reads, naming the call it assumes did nothing. No certainty judgment, elision, return type or callee typing reads the slot. | v0.6: a prototype on M1's seeded corpus, counting the 150 element detections it restores and the element-method false positives it brings back under `strict` (10 of the 21 flips read an element's class) |
| D-g | The key set as a per-local fact beside the type (ADR-101 WD1's shape) instead of in the floored type, so that a key read outside it answers `nil` under the optimistic mark while `size`, `key?`, conditions and derived values certify nothing. It depends on WD12 and S8 lifting ADR-101's exclusion of shape-tier reads, and unlike D-f it reports at the default tier. A lane addition of 2026-12-04 from the consult's option 3, not part of the ruling: it awaits the maintainer's ratification with this ADR's PR. | The trigger in § Consequences, "What would make this wrong" |

## Invariants and gates

| | Invariant | Gate |
|---|---|---|
| I1 | Unknown is escape; a use that names no variable is a use. | One last arm. A spec per parser node class asserts every non-borrow position escapes; a second feeds a rowless selector to every position; a third feeds each frame event. |
| I2 | A row survives CRuby. | WD4's five oracles over every public method of the four classes under the Flake's Ruby; hand rows name their samples; uncatalogued methods are printed. |
| I3 | No mutator, reader or self-returner name is spelled outside the table. | A source ratchet in ADR-132 WD5's form over `lib/`, exact counts, down to zero. |
| I4 | No inferred type rejects the value Ruby computes. | The runtime soundness matrix (M0): construction × route × observation, run under CRuby and the type probe; each cell `sound` or `stale(#issue)`; a `precise` column for borrow rows; non-vacuity asserted. Rows: open issues, closed issues whose seams a slice deletes, the defects, the red team's fixtures. |
| I5 | Withholding is monotone, except for a finding that rests on a kept key set (WD6). | Metamorphic: replacing a modelled mutation with an opaque use may only shrink the diagnostic set. The exempt findings are the `stale(#3646)` rows. |
| I6 | One floor, total. | A property spec: idempotent, accepts its input, member-wise, identity on non-carriers, each kept key's presence unchanged; the other floor functions reach zero callers. |
| I7 | A row is void under a project definer. | One matrix row per route: reopen, prepend, include, refine, `method_missing`, a signature-only method, a computed definer, each per-object route. |
| I8 | A guard fact without the grant certifies nothing, directly or through a derived value. A key set WD6 keeps is not a guard fact and is outside I8 (#3646). | ADR-101's paired specs, each decline beside an owned control that still elides, a row per derivation. |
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
| S0 | This ADR, with WD14's spec text. | — | Docs | #3545 |
| M0 | The runtime soundness matrix (I4, I5, I7) at today's answers, with the closed-issue rows (#3340; #2608's rounds; #2555 L3; the opaque-mutation shapes) and the red team's fixtures. | — | Neutral, tests | #3555 |
| G0 | `shaped_share` in `rigor coverage` and the ratchet (decision #10). | — | Neutral, tooling | #3556 |
| DF | The Set mutators and the self- and argument-returning results on today's seams, from oracles over inherited methods; `mutators: set` in the effect catalogue. Called 135-F1 in the v0.5.0 plan. | — | Behaviour: false positives removed | #3539, #3540 |
| M1 | The seeded-bug run (I12) and the red team's fixtures against a prototype of S3's rule. | M0 | Measurement | #3557 |
| S1 | The whole table; every legacy constant a projection; the oracles; the generated-method rules; I3 at today's count. | DF | Neutral | #3559 |
| S2 | Floor and table corrections: the single member-wise floor; kinds (a grower keeps the non-empty witness, a remover keeps the element type); deferred enumerators; acceptance-based tuple stores. | S1 | Behaviour, small | #3517 |
| S3 | Call positions of locals: a non-borrow receiver or argument use floors by WD6, rowless and unresolved included; frame access as an event; voiding by owner and per object; the frozen proof with its slot floor; unique-borrow over copies. Deletes no seam. | M0, DF, G0, M1, and the gate below | Behaviour | #3558; #3331, #3541, #2494, #2700; D4 (`eval` and ERB `binding`): #3578. The unique-borrow part may land first as #3534. |
| S4a | Remaining positions, the part rule, holder reads at the floor, the block and slot reading of a last expression, captures and the *sole* grant, `withheld` causes, the measurement switch. | S3, S2, G0, H-C4 (#3553) | Behaviour | #601 |
| S4b | Alias groups (WD9); then one neutral PR per seam under I13. Deferred mutation is not deleted here. | S4a | Neutral against S4a | — |
| S5 | Parameter summaries replace the callee write census's walk (WD8). | S4a, ADR-134 S4 | Behaviour | — |
| S6 | Non-local holders (WD10). | S4a, O2, ADR-134 S6c | Behaviour | #3124 |
| S7 | The effect system reads the classifier; local ownership goes. | S1, S4a, after #409 | Behaviour, `rigor effects` only | #1288 |
| S8 | Guard facts without the grant (WD12) and the ADR-101 amendment; then the local half of deferred mutation goes under I13. | S4a, O5 | Behaviour, then neutral | #3351 |

> **Partially superseded by [ADR-138](138-run-points-and-deferred-entry.md) (§ Slices).** S8's local half, and the
> deletion of the local half of deferred mutation, are ADR-138's R6 and R9. They depend on ADR-138's R4 and its
> interim sole proof (WD4), not on S4a; S4a's grant replaces that proof when it exists.

**Order relative to #409.** Effects default-on flips last in v0.5.0, gated only on DF's `mutators: set`
(decision #4): after the flip, that change would move committed effect snapshots. S1 is neutral and neither waits
for the flip nor holds it. S7 lands after the flip and is named in its migration note; it answers #1288 (sole
possession is `mutate.local`) and accounts for the one effects-snapshot diff accepted for v0.6.

**S3's gate.** Binding on #3558, beside the gates of I4, I10 and I12. Each item has a pass line.

1. **The residue rows land first, before item 2's re-run.** Each row is a rowless hand-off of a closed hash
   shape followed by an observation. Nine callee and observation pairs are those where CRuby and the type probe
   disagree, and each is pinned `stale(#3646)`:
   - a callee that adds a key, with each of `size`, `key?`, a read of a key outside the shape, and a derived
     `keys`;
   - a callee that removes a key, with `size`, `key?` and `keys`;
   - a callee that sets `default=` or `default_proc=`, with a read of a key outside the shape;
   - a callee that calls `compare_by_identity`, with `key?`. This row needs a String key in a file without
     `# frozen_string_literal: true`.

   One more row is expected `sound`, for an optional key: a signature's `{ name: String, ?age: Integer }`, a
   rowless hand-off, then `key?(:age)` and `size == 2`. It covers presence-keeping, which the re-run's corpus
   does not. *Pass:* the ten rows are on master in those states, on today's engine and on WD6's floor. Without
   them the matrix cannot tell WD6's floor from the drafted one.
2. **M1 is re-run on WD6's floor before S3 lands.** The prototype's nested hand-off gap is fixed first (it reads
   the statement's own call and not a call nested in a receiver chain or an argument), and the floor keeps each
   key's presence. Then I12's seeded run and the F-1 run are repeated. *Pass, all of:*
   - 0 rows added on `lib`, Redmine and Mastodon;
   - `shaped_share` within 0.0002 of base;
   - the `sig-gen --print` diff empty, or each changed line explained in S3's PR;
   - the 21 flips kept and none lost;
   - every typo'd-key detection base reports after a rowless hand-off kept (222 of 222 today), and at least 60%
     of all rowless detections kept (225 of 375 today);
   - the exposure of § "What would make this wrong", measured by its definition, under each of its thresholds.

   The 60% line binds on M1's own seed set (the maintainer's ruling of 2026-12-04, #3660): a re-seeding from the
   shipped classifier adds nested sites, which hold tuples more often than hash shapes and so move the mix.
3. **The receiver-call and frame-access part ships either way.** A receiver call the core class does not answer
   or the project redefines (#3541) and frame access (#3578) floor whatever items 1 and 2 show. *Pass:* the four
   #3541 rows (`d3-project-def-on-core`, `d3-reopen-reader`, `d3-method-missing`, `i7-include`) and the three
   #3578 rows (`d4-string-eval`, `d4-local-variable-set-computed`, `d4-instance-eval-string`) turn `sound`, and
   no diagnostic row is added on `lib`, Redmine or Mastodon. If item 2 fails, the argument hand-off part alone
   waits behind a gate-row decision.

**In v0.5.0.** M0, G0, DF, M1, S1, and S2 if S1 leaves room. S3's receiver-call and frame-access part. S3's
argument hand-off part only if its gate holds before the freeze; otherwise it is the first slice of v0.6.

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
| A hash shape floored to the nominal, as first drafted | It erases the key set, which none of the 21 false positives reads, and with it all 222 typo'd-key detections (§ Consequences). |
| Every kept key made required | It turns a signature's optional key required and adds always-truthy findings on correct code (WD6). |
| The kept keys made optional | A finding on correct code at Redmine's `wiki_formatting.rb:33` (WD6). |
| Argument rows for stdlib callees before S3 | Rows for the 45 callees the run names win back 17 of the 370 detections the drafted floor loses. The losses sit at untyped receivers, implicit-self calls and constructors, which no hand-audited row reaches. |
| S3 at receiver calls and frame access only | It keeps 7 of the 21 flips and leaves #3331, #2494, #601 and #2700 as known limitations. It is the fallback of S3's gate, not the decision. |
| A floor only where the program shows code the engine failed to read (a definer the census cannot read on the receiver's ancestry), with untyped receivers kept as today | Unmeasured, and it needs ADR-119 definer facts per (class, selector): by name alone, 267 of 331 losses have a definer of that name somewhere in the paths. At untyped receivers it returns to the refutation stance, so the six untyped-receiver rows stay `stale`. |

## Consequences

- A literal handed to code the engine cannot read loses its values and element classes for later reads, and a
  tuple its size; a closed hash shape keeps its keys, and with them its size. The call itself is still checked, and a resolved callee is still typed with the
  shape (WD7).
- A local passed to a signature-only method is typed at the floor for that call's result.
- A slot reachable through a reader, and every unfrozen constant collection, is floored at the store (S6).
- The seams that hunt for invisible mutation are deleted one at a time, each after its knowledge has moved; the
  seams that model a visible mutation stay and read the table.
- The effect system's ownership answer becomes the classifier's, and Set gains its mutator set.
- The coverage ratchet gains a shaped-tier figure; no pin moves on the precise-expression ratio for this work.

### What the floor gives up, measured (I12, slice M1)

M1 seeded a typo'd key (`h[KEY_zz_typo].to_str`) and an element method no class answers (`a.first.zz_mut_seed`)
after each statement that hands a local holding one tuple or one hash shape to a call: 633 sites and 983 seeds
over `lib`, GitLab, Rails, Redmine, Mastodon and 20 further survey targets. Today's engine reports 675 of them,
375 after a hand-off nothing in the project answers (*rowless*). "Draft" is the floor as first drafted, a hash
shape to the nominal; "WD6" is the floor this ADR decides, run by the consult over M1's seeds and outputs.

| | Draft | WD6 |
|---|---|---|
| Matrix rows turned from `stale` to `sound` (false positives removed) | 21 | 21 |
| Matrix rows turned to `stale` | 0 | 0 |
| Rowless detections kept, of 375 | 5 | 225 |
| ...typo'd key, of 222 | 2 | 222 |
| ...element method, of 153 | 3 | 3 |
| ...at sites where the frame reads the local again, of 73 | 0 | 40 |
| Detections kept after a resolved or core-reader hand-off, of 300 | 295 | 299 |
| Rows added / removed, Redmine (1,855 rows) and Mastodon (2,752) | 0 / 0 | 0 / 0 |
| `lib` shaped expressions, a lower bound (`shaped_share` slack 0.0002, about 85) | −53 | −49 |

By the kind of hand-off, with the 21 false positives the floor removes beside the detections it costs:

| Hand-off | Flips | Today reports | Draft keeps | WD6 keeps |
|---|---|---|---|---|
| Argument, untyped receiver | 6 | 163 | 3 | 102 |
| Argument, `X.new` | 1 | 69 | 0 | 40 |
| Argument, implicit-self call nothing answers | 1 | 58 | 2 | 33 |
| Argument, typed receiver, call not followed | 4 | 32 | 0 | 24 |
| Argument, signature only | 2 | 30 | 0 | 15 |
| Argument a core container keeps (`out << a`) | 0 | 22 | 0 | 11 |
| Receiver call the class does not answer, or the project redefines | 4 | 1 | 0 | 0 |
| Frame access | 3 | no seed | | |
| All | 21 | 375 | 5 | 225 |

The table is a partition: each seed has one escaping kind. M1's own report counts a seed once per escaping
callee, so its per-kind figures differ (171 at untyped receivers, 68 at implicit-self calls).

- **The receiver-call and frame-access part is nearly free**: 7 flips for one seeded detection. The trade sits at
  argument hand-offs.
- **WD6 keeps every false-positive fix and every typo'd-key detection.** Of the 21 flips, 11 quiet an
  always-truthy finding that read a value at a key the literal has, a String's value or a size, and 10 quiet an
  undefined-method finding that read an Array element's class. None reads a key the literal lacks.
- **The 150 element-class detections stay lost.** After a rowless hand-off, an undefined method on an element of
  the handed-off literal is not reported. Nothing in v0.5.0 wins them back. Argument rows for the 45 stdlib
  callees the run names reach 9 of them; the other 8 detections those rows restore are typo'd-key ones WD6 keeps
  anyway. The route is callee summaries (S5), starting with `X.new` and its `initialize`; D-f is the named
  alternative.

**The figures are biased, and the instrument is thin where the floors differ:**

- 297 of the 370 detections the drafted floor loses sit on dead locals: the frame never reads the local after the
  hand-off. The exposure where it does is 73 detections.
- GitLab supplies 403 of the 586 rowless seeds and 250 of the 375 rowless detections today's engine reports. It
  was analysed without Rails signatures, so
  `content_tag`, `link_to` and `perform_async` count as calls nothing answers.
- The seeds are synthetic. A key far from every real key and a method no class answers are not typos, and a seed
  after every hand-off says nothing about how often real code has a bug there. Neither side of the trade is a
  rate: the 21 flips are repros, and no row moved on Redmine or Mastodon under either floor, or on `lib` under
  the drafted one.
- The prototype missed nested hand-offs. Its hook (`MutFloorPrototype.after_call`, `statement_evaluator.rb:5354`
  on M1's branch) reads the statement's own call, so `o.record(c).done`, `puts(o.record(d))` and `[o.record(f)]`
  floor nothing. About a quarter of the calls that pass a literal-bound local are nested (297 of 1,262,
  syntactic). It also reads a kept argument of a resolved project callee as a borrow, where WD2 and WD8 make it an
  escape. So the hand-off counts, "0 rows added" and the shaped deltas are lower bounds.
- The matrix cannot price the floors apart. It holds no row for a callee that adds or removes a key, so the
  drafted floor, WD6 and the optional-key variant give identical cells on all 185 rows.
- The measured variant made every kept key required. No seeded site holds an optional key, so the figures do
  not see the difference from WD6, which keeps each presence.
- `lib`'s own check and the `sig-gen --print` diff were not run on WD6's floor.

S3's gate closes the last four before S3 lands.

### What would make this wrong

- **The kept key set is stale where it matters** (#3646). After a rowless hand-off, WD6's floor still folds what
  rests on the key set: `h.size == 2`, `h.key?(:name)`, a derived `h.keys`, and `if h[:added]` on a key outside
  the shape. A callee that adds or removes a key makes each of those a finding on correct code. Today's engine
  folds the same expressions at the same sites, so the residue is not new.

  *Exposure* is the share of rowless hash sites where, after the hand-off, the frame (a) calls a size, emptiness
  or key-presence method, `keys` or `values` on the hash; (b) reads a key outside the shape that the frame did
  not write; or (c) passes it as `**h`. (a) and (b) bear a fold. Measured by the review's scan over 236 such
  sites: 7 sites (3.0%), which are 1 of (a), a `keys` call, none of (b), and 6 of (c). The fold-bearing exposure
  is 1 site (0.4%). The consult's earlier "8 of 213" counted 7 sites that read a key inside the literal, which
  rests on nothing the floor keeps, and 1 size or presence call. Not counted by either scan: what happens
  downstream of the 32 sites that pass the hash on as an argument, of the 6 `**h`, and of derived values. 48 of
  the 236 sites read the local again at all.

  **It reopens** (D-g, or the drafted floor for hashes) when a re-run measures an exposure of 7.5% or more of
  sites, a fold-bearing exposure of 2.8% or more, or a single case of (b); at the first adjudicated corpus row or
  user report that is a key-set fold on correct code after such a hand-off; or if the gate's re-run adds a row on
  `lib`, Redmine or Mastodon.
- A second adversarial pass finds the borrow clauses wrong at the first pass's rate. Then the ADR binds only WD1,
  the oracles and the matrix, and every borrow is a table row.
- S4a's corpus diff loses many true positives. Then the decision narrows to call positions.

## Relationship to other ADRs

- [ADR-5](5-robustness-principle.md): clause 1's call-site shapes are kept, since arguments are typed before
  the floor; "as strict as proven" is WD1.
- [ADR-56](56-block-captured-local-mutation.md) and [ADR-57](57-self-call-return-adoption.md): their content
  joins stay as transfer functions; their escape floors are subsumed.
- [ADR-101](101-optimistic-carrier-branch-elision.md): amended by WD12, its shape-tier exclusion included. The
  amendment takes effect with S8, whose PR adds the in-place mark to ADR-101; until then ADR-101 reads as written.
- [ADR-103](103-effect-labels.md): WD3 unchanged; the catalogue gains `mutators: set`; local ownership is
  replaced by the classifier (S7).
- [ADR-119](119-discovery-fact-certainty.md): certainty decides voiding.
  [ADR-127](127-callee-floor-graph-budget.md): unchanged criterion, new meaning of an edge.
- [ADR-131](131-declarations-are-contracts.md): a declaration is a contract and is not floored.
  [ADR-132](132-reflective-call-view.md): its view supplies reflective sends.
- [ADR-133](133-adr-status-decision-and-pointers.md): under A2 this ADR reached master only once decided.
- ADR-134 (the read ledger): parameter summaries and the slot record are recorded reads (S5, S6).

## Amendment 2026-12-04 — accepted, with the floor keeping a closed hash shape's keys

The maintainer ratified this ADR as a draft on 2026-12-02 (decision #7 of the programme), to be decided once
three things held: the soundness matrix on master (M0), the seeded-bug number in § Consequences, and the red
team's fixtures run against a prototype of S3's rule. M0 and M1 supplied them. M1's own recommendation was not to
accept on the criteria alone: the drafted floor kept 5 of 375 rowless detections, and the remedy the draft named,
stdlib argument rows first, won back 17.

**The dual consult.** Two consultants (Fable 5.2 and Opus) read M1 blind to each other on 2026-12-04, each
re-running its instruments.

- Both: do not accept as drafted; strike "then S3 lands with those argument rows first"; rewrite § Consequences
  with per-kind figures; the receiver-call and frame-access part ships under any option; the trade sits at
  argument hand-offs to an untyped receiver, `X.new` and implicit self; M1's figures are biased or lower bounds.
- Fable: accept with WD1 and WD6 amended so that the floor keeps a hash shape's keys, closed and required, with
  gradual values (its option 1b), measured end to end. It found the prototype's nested hand-off gap and that the
  ruling revisited is #3331's, not #3351's as the draft said.
- Opus: keep the ADR a draft and floor only where the program shows unread code (the evidence-keyed row of
  § Alternatives rejected); decide untyped receivers later, triggered by a prototype of its option B, a
  `strict`-only assumption-tier finding. It judged a key-keeping floor riskier because a callee that adds a key
  gives a false positive that no matrix row covers. That is WD6's residue. Today's engine has it at the same
  sites, its measured exposure is 8 of 213, required keys added no row, and S3's gate pins it before S3 lands.

**The ruling.** The maintainer accepted the ADR on 2026-12-04, amended to option 1b. What changed against the
draft:

- WD1 and WD6: an unproven use withdraws certainty about values and element classes, not a closed hash shape's
  key set. Tuples and Strings floor as drafted.
- § Consequences states M1's figures for both floors, the 150 element detections that stay lost, and the
  measurement's biases. "What would make this wrong" names WD6's residue and its trigger. The clause "then S3
  lands with those argument rows first, or not at all" is struck.
- S3 gains a three-part gate, binding on #3558.
- Opus's option B is recorded as D-f, deferred to v0.6, as the named alternative for the 150 element detections.
  D-g records the side-fact carrier that would close WD6's residue.
- The ruling this ADR revisits is #3331's (2026-11-18), corrected in § Context and WD14.

**The review of the amended text**, the same day, kept the floor and corrected how the ADR states it:

- Each kept key keeps its presence. The amendment had said "each one required", which turns a signature's
  optional key required and reports on correct code. Never making a literal's key optional, the reason for 1b
  over 1a, still holds.
- The kept key set is named as a known deviation (#3646) wherever a universal sentence would otherwise deny it:
  WD1, WD6's list, WD7, WD10, WD12, I5, I6 and I8, and the type specification.
- S3's gate has pass lines, four callees for its residue rows, and the rows land before the re-run.
- § Consequences corrects three figures: rows reach 9 of the 150 element detections, not 17; GitLab's share is
  stated against both denominators; and the exposure is restated as a rate under one definition, with the
  thresholds that reopen the decision.
- The consult's reports and the measured variant are kept in `docs/notes/20261204-adr135-mut-floor-consult.md`.

## Amendment 2026-12-17 — the element floor keeps no class (#4016)

WD6 floored an element to "its class beside a gradual member": `[1, 2]` read `Dynamic[Array[Dynamic[Integer]]]`
after a rowless hand-off. A direct read was silent, as the 150 lost detections in § Consequences say, but
`Dynamic[T]`'s facet is a class the analysis proves (`docs/type-specification/special-types.md`). Dispatch and
overload selection read it: `ReceiverProjection.receiver_descriptor` projects a `Dynamic` receiver to its facet, and
`FacetDistribution.facet_members` reads a sealed facet member as the argument. So everything derived from the
element certified the withdrawn class again at the default tier. That covered `a.first.succ.upcase`, `1 + a.first`,
`map`, `each`, `then` and `tap` block parameters, `dup`, `max`, `sort` and a method returning a derived read. Two
more forms leaked the same way: a literal member kept outside the gradual wrapper (`[nil, 2]` handed to a
`compact!` callee, then `1.fdiv(a.first)`), and a nested tuple's value facts inside the outer element. Each is a
finding on correct code, and each broke I5 outside the #3646 exemption, since the modelled twin (`a.map!(&:to_s)`,
`a.compact!`) is silent. The matrix rows `floor-4016-*` pin them.

**The ruling.** The maintainer ruled on 2026-12-17 that a measured but unproven element-class fact never certifies
at the default tier. Bolz, Diekmann and Tratt's storage-strategy rates (#4010) may calibrate D-f under `strict`,
never a default-tier exemption. The hover regression that follows (`Array[untyped]` where `Array[Dynamic[Integer]]`
showed) is accepted. A non-certifying "withheld facet" carrier that would keep hover is not pursued now.

**What changed.**

- WD6's element bullet: an element that holds the gradual member floors to it alone, its class members and, under
  the mutable-value floor, its literal members with it (`UnknownStoreWidening.dynamic_element`). The #2296 and
  ADR-57 store-only channel, which shares the step, drops the class too and keeps the literal members it kept
  before. That is no proof: its census also counts overwriting mutators (`replace`, `fill`), a gap that predates
  the floor and is tracked apart. The opaque floor reaches the same step.
- `control-flow-analysis.md` § "Fact stability and mutation" and `special-types.md` § "Dynamic[T]" say so.
- A self-returning call on the floored carrier (`dup`, `itself`, `tap`, `freeze`) keeps the gradual top:
  `MethodDispatcher::SelfSubstitute` answered nil for a receiver whose arguments are all untyped, and dispatch then
  fell back to the raw `Array`, which a declared `non-empty-array[Integer]` refuted on correct code (WD13). A
  `Dynamic` receiver now answers `Dynamic[Array]` there. Before this amendment only a floored `[]` reached it.
- No other dispatch rule changes. A `Dynamic` with a proven facet (a top-level `Dynamic[Array[…]]`, whose class is a
  binding fact) reads as before, so `a.size` after the floor is still `Integer`.

**Rejected in the design consult** (Fable 5.2 high and Opus 5.5 xhigh, blind):

- A second field on `Type::Dynamic` holding the withheld class: unions stay two arms (`Dynamic[top] | W[Integer]`),
  the divergence ADR-130 removed.
- "Withheld absorbs proven" joins: they contradict `value-lattice.md` (`T | Dynamic[U]` keeps `T`) and hide true
  positives through the proven arm.
- Dispatching through the withheld class and re-wrapping the answer: `receiver_descriptor` has six callers, the
  block probe among them.
- Rule-side suppression: I8 forbids certifying through a derived value.

**Not reached by this amendment.** Engine-built nominals (`Array.new(n) { … }`, `Dir.children`, `Hash.new(0)`) are
not floored at all until S4a. A `Data` member (#2498) and an instance-variable slot (#2494) are non-local holders
(S6). Each of these has a `stale` matrix row. A singleton-opened value's facet certifies the same way, and is #4017's.

**Measured before landing** (I12; base e4825fac0, head 1071b17a3, `tool/engine_diag_diff.rb`):

- No row was added or removed on `lib` (1 row), Redmine (1,852) or Mastodon (2,753). The tool reported 3 and 4
  pairs on the two Rails targets. Each pair is the same `rbs.coverage.plugin-signature-stood-down` notice, whose
  message carries the engine's temporary archive path. The change reaches no rule on these corpora, so it gives up
  no detection there and removes no finding there.
- `sig-gen --print lib`: 17,388 lines in both arms, and the same 5,128 methods skipped. The only changed lines are
  the two helper signatures the commit itself changes (`needs_dynamic?` and `needs_dynamic_element?` gain a
  parameter). No constant widened to `Hash[untyped, untyped]` (#2295).
- Coverage on `lib`: precision 0.60264 → 0.60263, dynamic call share 0.48970 → 0.48972, shaped share 0.05400 in
  both arms. Each is inside its ratchet slack, so no pin moves. Seven expressions moved from a specific `Dynamic`
  to `Dynamic[top]`.
- Not measured: seeded derived detections on M1's corpus (`a.first.to_s.zz_seed`). M1's instrument is on #3644's
  branch, not on master. The corpus figures above are the real-code side of the trade. The derived-detection count
  stays an open input to D-f, beside #4010.
