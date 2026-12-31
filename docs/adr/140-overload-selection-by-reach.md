# ADR-140 — Overload selection by reach: one overlap oracle, one walk, and no position

Status: **Accepted, 2026-12-06.**

Tracked in: #3790, #1356, #1368, #1369, #1462, #1869, #2385, #2388, #2823, #2844, #2851, #3033, #3721, #3750, #3788.

Grounding:
- Two blind design consults on overload selection (Fable 5.2 high and Opus 5.5 xhigh, 2026-12-06, on `ed5af3224`),
  summarised with their measurements on #3790. They agree on the root cause, and the rule below is their
  intersection. The Fable consult's shadow prototype of the walk ran beside the unmodified engine over
  textbringer, mail and redmine (4,639 call sites on methods with two or more overloads).
- The maintainer ratified the recommended design on 2026-12-06, with the decisions WD5 records.
- `spec/integration/overload_reach_pins_spec.rb` pins today's answers on the consults' probes, each wrong one with
  its issue, and the core precision this rule must keep.
- ADR-49 archetype: deliberative. Stakes: high. Selection decides the return of every call to a method with more
  than one overload; a wrong arm is a finding on a correct program, and a `Dynamic` where today answers precisely
  costs hover, `sig-gen` and true positives.

## Context

RBS overloads describe one method body. For a runtime argument list, the arm that answers is the first, in declared
order, whose parameters take it. For a static argument type, which stands for a set of values, the question is
three-way for each arm: it takes every value, some or an unknown part of them, or none.

The selector never asks that question. It asks the subsumption oracle `Acceptance`, counts `maybe` as a match
(`overload_selector.rb`, `accepts_param?`), and decides by list position: each of its four passes takes the first
hit, and `no_match_fallback.rb` answers the first overload when no arm matches. `Acceptance` answers `maybe` for any
class the analyzer process has not loaded, and `yes` for any `Dynamic` argument and for any argument at an interface
parameter, which the translator turns into `Dynamic[top]`. So:

- an argument of exactly the second arm's class takes the first arm (`(Dog) | (Cat)` at a `Cat` answers `:dog`, #2844);
- a supertype argument takes the first arm (#2385), and identical parameters read the first arm (#1462);
- `[1, 2, 3] * 2.0` types as `String`, and `"a" <=> 1` as `-1 | 0 | 1` (Ruby: `nil`);
- `1 + my_num`, where `MyNum < Numeric` defines `coerce`, types as `Integer`, because no arm matches and position
  answers anyway;
- `ReceiverAffinity` moves an `(Object)` catch-all ahead of `(Base1)`, so a `Sub1` argument reads `:obj` and the
  next condition is reported "always falsey".

About ten earlier repairs each re-derive "position must not decide" for one argument shape: the #521 join, the
value-pinning exclusion, pass 0's proven overload, the strict-before-alias passes and their name table,
`ReceiverAffinity`, `FacetDistribution`'s sealed classes, `contested_matches` and PR #3783's `shadowed_matches`,
`first_read_match`. A shape on none of their lists still falls back to position. The return path and the block probe
compose these repairs through two drivers and four join policies, which is why `Reach::RULES` (ADR-116 WD14) records
a declared drift between them. One of those drifts is an error-level false positive today: `pk.blk(any) { |v|
v.upcase }` reports `undefined method 'upcase' for Integer` while the return reads `Dynamic[:r0 | :r1]` (#2823).

## Decision

**Position decides nothing. One overlap oracle answers, for each parameter and argument, whether the parameter takes
all, part, an unknown part or none of the argument's values; one walk in declared order reaches every arm that is
not `none` and stops after the first `all`; and every consumer reads that one reached set.**

The criterion, for any future selection rule: an arm may be dropped only by a proof (`none`, or an earlier `all`) or
by a named prior row; no rule may pick an arm because of where it stands in a list. A case the oracle cannot decide
answers `unknown`, which can widen an answer and never narrow it.

### WD1 — O1: one overlap oracle

The oracle answers `:all | :part | :unknown | :none` on the RBS parameter type, before translation, so aliases and
interfaces are still visible. It is computed from the parameter's own structure, and `:unknown` is the default of
every case.

- `:all` and `:none` are proofs. `:part` means the parameter and the argument are proven to overlap, with neither
  `:all` nor `:none` proven (`Numeric` at `(Integer)`). It may stand where every value is in fact taken, never where
  none is (amendment 2026-12-07).
- The class relation is the RBS hierarchy (`RbsLoader#class_ordering`), never the host process. An undeclared or
  stubbed name answers `:unknown`. A module is never `:none`, since a source-only `include` is invisible (#1351).
- A union argument is split per member up to the overload-candidate cap (8, ADR-1); past the cap the argument is
  read whole instead of answering `Dynamic[top]` (#2388). Read whole, its verdict combines its members' verdicts
  against the parameter: `:all` when every member is `:all`, `:none` when every member is `:none`, otherwise
  `:unknown` if any member is, otherwise `:part`.
- An interface parameter (`int`, `string`, `_ToInt`, …) is decided by method presence only when the argument's
  class is a core or stdlib class, in both directions: every member present in its RBS definition proves `:all`, a
  member missing proves `:none`. A project class against an interface parameter answers `:unknown`, since a
  project may define the method in source the RBS does not show.
- A totality table, below, holds a row for every `RBS::Types` node class and every carrier `lib/rigor/type.rb`
  requires. A spec fails CI on a class with no row, and an unlisted case answers `:unknown` at run time.

The parameter side, for an argument whose class is `A` (S1 implements exactly these rows; the table is their only
durable record):

| Parameter | `:all` when | `:none` when | Otherwise |
| --- | --- | --- | --- |
| `untyped`, `top`, `void`, `boolish` | always | never | |
| `bot` | never | always | |
| class `C` | `A` ≤ `C` in the RBS hierarchy | both core classes, proven apart (amendment 2026-12-31) | `C` < `A`: `:part`; an undeclared or stubbed name: `:unknown` |
| module `M` | `M` in `A`'s RBS ancestors | never (#1351) | `:unknown` |
| `C[args]` | the class row is `:all` and `Acceptance` answers `yes` | by the class row only; type arguments never exclude | `:unknown` |
| literal, `nil`, `bool` | an equal `Constant` | a different `Constant`; an unrelated class | same class: `:part` |
| alias | the expansion's verdict (`RbsLoader#expand_type_alias`) | the expansion's verdict | unresolved: `:unknown` |
| interface | `A` is core or stdlib and has every member, and the type arguments, if any, are the method's own free variables (amendment 2026-12-13) | the interface is declared in `core/`, `A` is a core class that lacks a member, and its signature is no skeleton (amendment 2026-12-31, #4310) | `:unknown` (a project class; a member missing outside `core/`; any other type arguments) |
| union, optional | some member `:all` | every member `:none` | `:unknown` if any member is, else `:part` |
| intersection | every member `:all` | some member `:none` | `:unknown` |
| method type variable | unbounded; or the bound's verdict | the bound's verdict (#3033) | |
| class type variable | after the receiver substitution, read as `C[args]` | by class | unbound: `:all` |
| `singleton(C)` | class objects, by the class row | by the class row (#2844) | |
| `self`, `instance` | after the receiver substitution, by the class row | the same | |
| tuple, record | `Acceptance` answers `yes` | `A` unrelated to `Array`/`Hash`; a closed tuple or record argument with an element proven `:none` against the parameter's element (#3750) | `:unknown` (#2428) |
| proc, function | | | `:unknown` |
| a `rigor:v1:param:` override | `Acceptance` answers `yes` | | `:unknown` |
| any node class not listed | | | `:unknown`, and the totality spec fails |

The argument side is read first: a union argument is split into lists (above); a `Constant` and the sealed core
classes are exact; `IntegerRange`, `FloatRange`, `Refined` and `Difference` read their base; a `Tuple` or
`HashShape` reads `Array` or `Hash` for the class rows; a `Dynamic[T]` with a union facet is split into its members
as lists, each read as `T`'s member is; a bare `Dynamic[top]` is `:unknown` against everything but the first row; a
`bot` argument is `:unknown` (P3 below).

### WD2 — O2: one walk

Ties are merged before the walk. Arms one declaration spells with identical parameters and the same block presence
become one arm; parameter names do not count toward "identical" (`(Integer a)` and `(Integer b)` tie). A merged arm
sits at its first member's position, so non-adjacent duplicates merge too: `(A) | (B) | (A)` walks as `(A)` then
`(B)`. The merged arm's return is the tie row's answer in WD3: a tie that differs only by `nil` reads the non-nil
return with an `OptimisticOrigin` mark, any other tie reads `Dynamic[join]`. The walk sees merged arms only, so the
tie rows and the other rows of WD3 cannot both apply to one call. Arms a second declaration contributes (`...`
overloading, a plugin's signature over a collection's) are not merged: there the order is the declared precedence.

The walk filters arms by call shape (arity, block engagement, keywords), then, in declared order, reaches every arm
whose verdict is not `:none` and stops after the first `:all`. An arm's verdict for an argument list is the weakest of
its pairs, in the order `:none` < `:unknown` < `:part` < `:all`: any `:none` gives `:none`, else any `:unknown` gives
`:unknown`, else any `:part` gives `:part`, else `:all`. An arm with no pairs whose arity admits the call (`()` called
with nothing) is `:all`. The result is one frozen `Reached` value, computed once per call before the return path's
`Resolved.for_return` and the probe's `for_block` diverge, and the two read the same value, so the parity relation of
ADR-116 WD14 becomes "equal" over selection:

- *Receiver substitution.* `Reached` is computed under the call's receiver substitution, the one the return path
  uses; the `self`, `instance` and class-type-variable rows of WD1 read their parameter after it. ADR-116's
  `self_substitution` row then concerns only how a selected arm's answer is projected, never which arms are reached.
- *Block engagement.* The walk's call-shape filter reads the call's actual block engagement. The block probe runs
  only when the call has a block, so both paths filter on the same engagement and reach the same arms.

### WD3 — O3: the answer policy

| Reached | Return | Block parameters |
| --- | --- | --- |
| one arm | that arm's return, plain | that arm's |
| several arms, every verdict `:all` or `:part` | plain union (today's #2379 answers) | what all reached arms agree on, else nothing |
| several arms, any `:unknown` | `Dynamic[join]` (today's #521 answer) | what all reached arms agree on, else nothing |
| a merged tie (WD2) differing only by `nil` | the non-nil return with an `OptimisticOrigin` mark | same |
| any other merged tie (WD2) | `Dynamic[join]` | the agreed part |
| no arm | decline to later tiers, then `Dynamic[top]`; never the first overload | nothing |

A method with one overload is not selected and keeps its declared return.

### WD4 — O4: named priors replace hidden ones

P1 and P2 may drop a reached arm; they never add or pick one. P3 is not a prior of that kind: it is a named temporary
exception that keeps today's receiver-affinity pick for a `bot` argument, and so contradicts "never picks" for that
one argument kind. Each row has its reason, its fixture (`spec/integration/overload_reach_pins_spec.rb`, the
`prior_*` rows) and its removal condition.

| Row | Prior | Replaces |
| --- | --- | --- |
| P1 | An argument with no evidence for a value or shape (bare `Dynamic[top]`, an `Array` of unknown arity, a `Hash` of unknown keys) does not reach a value- or shape-pinned arm while another arm is reached | `value_pinning?`, `first_read_match`, #3788 |
| P2 | A `Dynamic` facet's `nil` member makes no argument list | `FacetDistribution`'s nil rule |
| P3 | Temporary exception: a `bot` argument reads the receiver-affinity arm, as today. Removed when a `bot`-propagation experiment shows the walk's answer for a `bot` argument keeps the recursion pins (`fact`, `fib`, `pw` in the Fable consult's probes) and adds no diagnostic in `tool/engine_diag_diff.rb` | `ReceiverAffinity`, kept for this one argument kind |

### WD5 — ratified decisions

- **Ties (#1462).** A tie that differs only by `nil` reads the non-nil return with an `OptimisticOrigin` mark, the
  mechanism ADR-101 already gates, so no report rests on the omitted `nil` and no branch is elided on it. Every other
  tie reads `Dynamic[join]`. Most of textbringer's 346 tie sites are `() -> Buffer | () -> nil`; they stay typed.
- **No arm.** The call declines to later tiers and then answers `Dynamic[top]`, never the first overload. This
  affected 70 of 4,639 sites (1.5%) in the shadow run, mostly `metadata["name"]` on a JSON-shaped union receiver,
  where the `Array` and `Integer` members raise in Ruby.
- **#1352 is not a prerequisite.** `RbsLoader#class_ordering` already reads the RBS hierarchy, and no shadow site
  widened for an unknown class relation.
- **P1 and P3 are kept through cutover.** Removing P1 turns `re.match?(untyped)` from `bool` into `Dynamic[bool]` at
  about 20 sites per corpus; removing P3 needs its own `bot`-propagation experiment against the recursion pins.

## Gates

- **Oracle totality.** The table of WD1, checked against the loaded `RBS::Types` classes and `type.rb`'s carriers.
- **Proof-row mutants.** Each oracle row that answers `:all` or `:none` has a positive, a negative and an
  undeclared-name example and a mutant in `tool/dispatch_answer_census/mutants.rb`.
- **No position.** A permutation-invariance pin: permuting arms whose domains are pairwise disjoint changes no
  answer.
- **Parity.** `dispatch_parity_spec.rb`'s relation becomes "equal", and `RULES`' selection rows are deleted.
- **Hygiene.** A Prism scan fails if verdict code names a class in a string or symbol literal.
- **Answer census.** Each slice from S2 on runs `tool/dispatch_answer_census.rb --classify` (its definitions are in
  `tool/dispatch_answer_census/classify.rb`). A changed site is one whose set of answers differs, keyed by entry,
  location and method, and it is reported in the cell the base run logged it in, so an answer that turns gradual
  because its argument did is one LOSS. It is classed on the set difference: a precise answer replaced by an
  imprecise one is a LOSS, and so is a block entry one of whose positions (a parameter, a `BlockSignature` field)
  goes from precise to imprecise or missing; an imprecise answer replaced by a precise one, with no LOSS pair, is a
  GAIN; anything else is a SHIFT; an adjudication with verdict `fix` makes a FIX. A dispatch the engine makes with
  no call node (an operator write's operator, `map(&:sym)`'s call) is keyed at the node being typed, and a row with
  no site that resolves to a core multi-overload method fails the run. An answer is imprecise when it is `nil` (the tier
  declined), `[]` (no block parameter bound), or gradual at its top (`Dynamic[...]`, `untyped`), and a binding is
  imprecise when every parameter is; a `Dynamic` nested inside a type (`Array[Dynamic[top]]`) counts as precise,
  and `bot` is neither, so a pair involving it is a SHIFT.
  - *Cells.* A row's receiver is `core` when the method it resolves to has a definition in the `rbs` gem's `core/`
    or `stdlib/` (so `rand` on a project `self`, `MyList < Array`'s `[]` and a refined Integer receiver are
    `core`), `project` when every definition is elsewhere, `unresolved` when none is found; its arguments are
    `precise` unless a positional argument is gradual at its top; `multi` when that definition has two or more
    overloads. A union receiver is read member by member, and a site whose readings disagree counts in each cell.
  - *The rate.* Per receiver/argument cell: unadjudicated LOSS sites of `try_dispatch` with a `multi` cell, divided
    by the distinct `try_dispatch` sites of that cell with `multi` in the base run, as a percentage. Block-probe
    rows are counted per cell and are in no rate.
  - *Adjudications.* An entry names the corpus, the site, the cell and the expected head answers, with verdict
    `fix` or `accept`; it matches only while the head answers are those, so a drifted FIX is unadjudicated again,
    and an entry that matches nothing fails the run. The known losses (`rand(n)`, the wide-facet Integer
    arithmetic, `bot` arguments once P3 goes) are `accept` entries carrying their expected `Dynamic` head answer,
    and an accepted LOSS is not in the rate.
  - *Stops.* A slice stops on an unadjudicated SHIFT or GAIN in a `core` cell that review calls wrong, or on a rate
    above 0.2% in a `precise` cell, which fails the run.
- **Diagnostics.** `tool/engine_diag_diff.rb` per slice, over `lib`, plugins, fixtures and the survey targets in both
  configurations: an added diagnostic on a union receiver born of a join means the `Dynamic` wrapper leaked, and
  stops the slice. S4 adjudicates textbringer's diff row by row.
- **Allocations.** `tool/engine_alloc_ab.rb` per slice: a rise above 1% stops it.

## Slices

| Slice | Content |
| --- | --- |
| S0 | This ADR; today's answers pinned; `--classify` on the answer census |
| S1 | The oracle with no caller; the totality gate and a reach oracle checked against Ruby values |
| S2 | The block probe reads `Reached` first, the fail-closed direction (#2823) |
| S3 | The return path reads `Reached`, with temporary rows holding ties and no-arm at today's answers; the passes, `ReceiverAffinity` (except P3), `proven_overload.rb`, `alias_strict_nominals.rb` and `contested_overloads.rb` are deleted, and their specs become pins |
| S4 | Ties per WD5 (#1462); textbringer's diagnostic diff adjudicated row by row |
| S5 | No arm per WD5 |
| S6 | The argument rule reads the oracle (#2851) |
| S7 | Keywords and splats (#1869, #3721); the #3750 proof row of the totality table |
| S8 | The internal spec's overload section rewritten from this ADR; cleanup |

## Rejected alternatives

| Alternative | Why not |
| --- | --- |
| Cut at the first arm `Acceptance` answers `yes` | `int` is `Integer \| _ToInt`, and `_ToInt` translates to `Dynamic`, so a `Range` cuts at `(int)` and `a[1..2]` regresses. Identical parameters still cut at the first, so #1462 stays |
| `Dynamic` whenever any reached arm rests on `maybe` | Plain `1 - numeric` and `a[i_or_range]` become `Dynamic`; `:part` is a proof and keeps today's plain union |
| Fix #1352 first (`Acceptance` reads source ancestry) | The oracle reads the RBS hierarchy directly; nothing measured widened for want of source ancestry |
| Another detector for each new shape | That is the current design; every shape off the list still falls back to position |
| Ties read the first arm (today, and Steep) | It is narrower than the declaration and drives #1462's false branch elimination |
| Ties read the plain union | It makes most of textbringer's 346 tie call results nilable, so `nil` reports follow on correct code |
| No arm reads the first overload, or `Dynamic[join]` of the candidates | The first overload is position again; a join claims a facet the RBS does not describe (`1 + my_num` is a `MyNum`) |
| A runtime flag selecting old or new selection | Two engines to keep in parity for the length of the chain; the census classifies each slice's changes instead |

## Consequences

- One rule replaces the passes, the fallback and roughly 1,100 to 1,650 lines of repairs (S3), and the two
  drivers' drift rows go with them.
- Error-level false positives go: #2823, `[1, 2, 3] * 2.0`, `1 + my_num`, and the "always falsey" on the
  `(Base1) | (Object)` reorder.
- Known losses, each a precise but wrong or value-dependent answer turned into `Dynamic`: `rand(n)` reads
  `Dynamic[Float | Integer]` (today `Float | Integer`); a wide `Dynamic` facet loses the affinity order's `Integer`
  (`i * (2**n)`, which Ruby answers with a Rational for a negative `n`); `bot` arguments keep it only through P3.
  `Dynamic` withholds the negative rules' license, so these remove reports and add none, but they cost hover and
  `sig-gen` precision.
- In the shadow run, 87.5% of sites reach an identical set (94.5% outside textbringer's ties) and 145 get
  narrower. The keyword, splat and block-probe paths were designed, not measured; S7 and S2 measure them.

## Relationship to other ADRs

- [ADR-116](116-hot-file-restructuring.md) — this partially supersedes ADR-116 WD14, over selection only. The
  `Reach::RULES` rows about selection are deleted: `imprecise_argument`, `union_or_supertype_argument`,
  `no_overload_takes_call`, `keyword_trigger`, `keyword_fall_through`, `faceted_argument`, `splat`, and the drift
  half of `class_keyed_block_params` (its plugin rebinding stays). Every other row stands: `block_required`,
  `interface_accepting`, `method_level_variable_positions`, `self_substitution`, `return_override`,
  `inferred_return_member`, `private_member`, `identity_spaceship`, `union_receiver` and `lookup_call_node`. S2 and
  S3 compute one `Reached` per call before `Resolved.for_return` and `for_block` diverge, and the parity relation
  becomes "equal" over selection; the other rows keep the two paths' declared differences. Selection leaves
  `OverloadSelector`'s passes. WD14's gate C still binds a neutral slice; an ADR-140 slice runs it with
  `--classify`.
- [ADR-101](101-optimistic-carrier-branch-elision.md) — the `OptimisticOrigin` mark a nil-only tie carries.
- [ADR-1](1-types.md) — the overload-candidate cap the argument split reads.
- [ADR-5](5-robustness-principle.md) — `:unknown` widens and never narrows; a decline is not a finding.

## Amendment 2026-12-07 — S1's table deltas

S1 (#3790) implements WD1's table as `Inference::MethodDispatcher::ParamOverlap`
(`lib/rigor/inference/method_dispatcher/param_overlap.rb`). Read against Ruby values, and in the PR's first review
round (#3802), several rows as written proved what Ruby refutes or left a case without a row. Each change below
moves an answer toward `:unknown`, never away from it. This section is now part of the table's durable record.

| Row | Change | Why |
| --- | --- | --- |
| interface, `:none` | Also needs all of: the argument's class is no module, and is not `Class` or an ancestor of it (`Module`, `Object`, `BasicObject`); no class but the root of its RBS ancestry defines `method_missing` or `respond_to_missing?` (a module that defines them, such as `Kernel`, does not count); the source reader answers no for every RBS ancestor of the class, modules included; and the argument is a `Constant`, or a reader is present and the class has at most 16 declared descendants, none carrying the member. A private member counts as missing | As written, `Object` is `:none` at `_ToStr` (a `String` is an `Object`); `SimpleDelegator` at `_ToInt` although Ruby gives `[10, 20][SimpleDelegator.new(1)] == 20`. A class object answers its own singleton methods: `Class` at `_Exception` would be `:none`, yet `raise klass` takes it. `RbsLoader#descendants_within` reads the RBS alone. The source reader (`Context`'s documented contract) answers true when the source could make instances of the class, or of a class it declares below it, respond to the member by any means: a `def`, a mixin, `alias`, an `attr_*`, `define_method` or delegation |
| interface, `:all` | Not when a member's every overload returns `bot` | RBS spells a method Ruby undefines that way: `Complex#<` and `Complex#divmod`, so `Comparable::_CompareToZero` and `Time::_Timeout` are not proven at `Complex` |
| `C[args]`, tuple, record, `:all` | Also needs nothing unprovable anywhere inside the parameter: an interface, an intersection, a proc, `self`, `instance`, `class`, a bounded method type variable, or a class type variable that is unbound or substituted with anything gradual. The argument must hold no `Dynamic` (or `bot`) anywhere inside | `Acceptance` answers `yes` for any `Dynamic`. `int` translates to a gradual type, so `Array[int]` "accepts" `Array[String]`. `Array[self]` and `Array[Elem]` read a substitution that may be gradual |
| the argument side | Only a `Constant` is exact. "The sealed core classes" get no name list. A `Tuple` or `HashShape` argument at a strict subclass of `Array` or `Hash` answers `:unknown`, not `:part` | A list is a class-name spelling the oracle must not hold. The descendant guard gives `Integer`, `Range` and `Symbol` the same `:none` without one. A literal-shaped carrier is a plain `Array` or `Hash`, so `:part` would claim an overlap it lacks |
| literal, `nil`, `bool` | At a refinement argument (`IntegerRange`, `FloatRange`, `Refined`, `Difference`) whose class row is `:all`, the answer is `:unknown`, not `:part` | `0` at `IntegerRange[1..10]` takes nothing, and `:part` would keep a wrong arm reachable |
| `class` (`RBS::Types::Bases::Class`) | A declared `:unknown` row | Absent from the table. No measured site needs it |
| class object at an instance parameter | Read as an exact instance of `Class` only when the loader knows the name as a class (not a module, a stub or an undeclared name). Otherwise `:unknown` | A module is an instance of `Module`, not of `Class`, and a source-only module is invisible to the RBS |
| `singleton(C)` between class objects, and `self` substituted with a class object | When either name is a module or not a declared class, only equal names are decided (`:all`); otherwise `:unknown` | A singleton ancestry holds no included module: `Integer <= Comparable`, yet `Integer` is no `singleton(Comparable)` |
| `self`, `instance`, class type variable | A substitution with anything gradual inside (a `Dynamic`, or a union holding one) answers `:unknown`. The one exception is a class type variable bound to `untyped` itself, which is `:all`; `self` or `instance` substituted with `untyped` stays `:unknown`. An unbound class type variable answers `:unknown`, since its class-level bound is not in the context | A facet is no proof of the receiver's class, and an unread bound is no proof it is unbounded |
| a `rigor:v1:param:` override (`carrier_verdict`) | A parameter with anything gradual inside answers `:unknown` | `Acceptance` answers `yes` through a `Dynamic` parameter, so `Dynamic[Integer]` would prove `:all` for a `String` |

Method type variables: a variable with a lower bound answers `:unknown`. `singleton(T)` over a method type variable
reads its upper bound (#2828), and with no bound it takes every class object.

Precision costs this accepts, each `:part` where Ruby takes every value: a literal at its singleton class (`nil` at
`Nominal[NilClass]`, `true` at `Nominal[TrueClass]`), since only a `Constant` is exact.

## Amendment 2026-12-13 — S2's readings of the walk

S2 (#3790) implements WD2 to WD4 as `Inference::MethodDispatcher::OverloadReach`
(`lib/rigor/inference/method_dispatcher/overload_reach.rb`), and the block-parameter probe reads it, only to withhold,
where an argument is `untyped` (#2823, amendment 2026-12-31). The decision text left the cases below open. Each is read as stated
here. Four rows narrow a reach: the one-member facet, the interface over free variables, the tie's variable names, and
the block on a call where some overload declares one. The others keep or widen it.

| Case | Reading |
| --- | --- |
| A union argument with a member no arm takes, beside one some arm takes | The return is `Dynamic[join]`, even of one arm, and no block parameter binds. That `Dynamic` as the next argument is read by its one member (below), so `x + y` with `y` an `Integer \| MyNum` is `Dynamic[Integer]`, and an argument of that type reads as exactly `Integer`, though the value may be a `MyNum` |
| Several union arguments | The cap of 8 counts the combinations. The block parameters of one arm are joined as the row on a method type variable says, below. Past it every argument is read whole, as one list, and that reading never answers less than the lists it stands for: no reached arm is lost, no `Dynamic` turns plain and no further block parameter binds. So P1 and P3 drop nothing there. The row above holds unless every combination is proven to take an arm: the members of one argument each have an arm that takes them with every combination of the others. Each member being taken by some arm is no proof with two unions: `(Integer, Symbol)` and `(Symbol, Integer)` take no two Integers. |
| An interface whose type arguments are the method's own type variables (`[X] (_Each[X])`) | Read as the bare interface, as a bare `X` takes every value, when the variables are distinct and unbounded, each is mentioned by exactly one parameter, which is not a rest parameter, and none is mentioned by another variable's bound. `singleton(X)` and a nested mention count. So `Array#zip` ends at `[X] (_Each[X])` and its block keeps the element type. Any other type argument leaves `:unknown`: a concrete type, `untyped` among them, a class type variable, a bounded one, or a shared one, which a rest parameter's (`*_Coll[X]`) is. One binding need not suit two arguments: in `[X] (X, _Sink[X])` the sink may refuse the value beside it. The block is no parameter here, since it receives the binding |
| A block parameter that depends on the arguments, through a method type variable | The lists that reach one arm are joined argument by argument before its block parameters are read, and the arms are compared after. So `[T] (T) { (T) -> void }` at `Integer \| Symbol` has one answer, the one it has past the cap, where the argument is read whole |
| A `Dynamic` facet | One member is read as that member, as several are; a facet that is only `nil` is undecided as a bare `Dynamic` is, but P1 drops no arm for it. Past the cap the facet is read whole. A call with a facet read this way joins several arms as `Dynamic[join]`, and the caller binds type variables from the `Dynamic`, not from the member |
| Part of an argument at a parameter that takes it only by value (`rand(n)` at `?0`) | `:unknown`, not `:part`, so the join is the `Dynamic[Float \| Integer]` of § "Consequences" |
| A block on a call where no overload of fitting arity and keywords declares one | The block is ignored, as Ruby ignores it. Where one declares a block, the overloads without one are out, also when the block overload is refuted by type |
| An untyped `(?)` parameter list | `:unknown`, with or without arguments |
| Keywords and splats, until S7 | An overload is out only when its arity, a missing required key or an undeclared key refutes the call. Only a known shape refutes by key: an undeclared key it surely holds, or, when it is closed, a required key it lacks. A keyword hash that may be empty reads as no argument or one. What is left is `:unknown`, never `:all`. A keyword's value is not read |
| Ties | Method type variables compare by position and bounds, not by name. A `rigor:v1:param:` override stands in for the type it overrides. A required and an optional block are the same presence. Equal returns need no join, and `bot` beside `nil` is not a nil-only tie |
| A merged tie reached beside another arm | Its optimistic mark, or its `Dynamic`, carries into the join |
| A method with one overload | It keeps its declared return; its block parameters bind only where the walk reaches it |
| P3 | The affinity order picks among every arm the other arguments and P1 leave, with no stop at an `:all`. Past the cap it does not pick |

`Integer#-` with `bigdecimal` loaded reaches its `BigDecimal` arm for a `Numeric`, as a `:part` of a plain union. No
row above drops it. S3 decides it before it reads the walk, because the `integer_minus_numeric` pin holds an answer
without it.

## Amendment 2026-12-31 — two classes are apart only where both are core classes

A signature that lists no relation between two classes does not prove there is none: bundled and project signatures
leave superclasses out (`Random` below `Random::Base`, a `sig/` that writes `class Admin` for `class Admin < User`),
and two constants may name one class (`Errno::EWOULDBLOCK`). Nor does a standard library name fix a class: the
project may bind it before the library is loaded, or never load it (`class Logger < IO`, also written inside
`class Object`, assigned as `Object::Logger`, mixed in from a module, or in a file outside `paths:`), and no lookup of
names catches every spelling.

So the class row's `:none`, and every row read through it (`singleton(C)`, a literal's unrelated class, a tuple's
`Array`), MUST answer `:unknown` unless **both** classes exist before Ruby loads any file (the `rbs` `core/` tree's,
less RubyGems' `Gem::` classes, the `RBS::Unnamed` stand-ins and `Ractor::Selector`, which `ruby --disable-gems` does
not define) and the proof `call.argument-type-mismatch` reads (`ClassObjectFlow.provably_disjoint?` over
`Environment::MemberConsistency::RbsProof`, #4239) calls them apart. Ruby refuses to give such a class another
superclass. A standard library, gem or project class, a module and an unresolved name are undecided. `:unknown` is
undecided: the walk goes on, the parameter stays unbound where the overloads disagree, and no other overload is bound
in its place (#3994).

The interface row's `:none` rests on a member being absent, and the same holds of it. A library's or project's
signature may leave out a method the class has (`CSV#close`; a core extension's `String#blank?`, against an interface
the project declares). So it MUST also answer `:unknown` unless the interface is declared in `core/` **and** the
argument's class is one of the classes above. `:all` is read from presence and is unchanged.

A missing member is the one place left where the absence of something is taken as proof. It stays for a core interface
and a core class, so a gem that adds such a method to such a class (`Integer#to_str`) is read as not having it.

## Amendment 2026-12-31 — S2's walk only withholds a block parameter

S2 does not let the walk choose a block parameter. `BlockProbe` reads the selection the probe read before
(`Reach.block_reach`). Where an argument of the call is `untyped`, it MUST bind that answer only where the walk (WD3's
block column) answers the same, and otherwise binds nothing. "Untyped" is the predicate the selection itself reads
(`ImpreciseArgument`): `untyped`, or a union or `Dynamic` that holds it. An `untyped` type argument of a container or an
element of a tuple is not. `$stdout`, `$stdin` and `$PROGRAM_NAME` are `untyped` to the engine, so they count. A call with no such argument, with a keyword hash or with a splat binds the selection's
answer as before, and so does a call whose selection bound nothing.

So the walk never supplies a type. It can turn a parameter the selection bound into an untyped one, on a call with an
untyped argument. That is a change a report can depend on: the body of `x.show(untyped_value) { |v| kind = nil; kind =
"int" unless v.nil?; kind.upcase }` reads `v` as `untyped`, keeps both branches of the test and reports `possible nil
receiver`, where the selection's typed parameter did not.

The narrowing gives up the calls with no `untyped` argument where the selection's answer is wrong: an argument of a
project, standard library or literal type beside an overload written `(untyped)`, `(BasicObject)` or the like. Those
keep the earlier answer.

So S2 refs #2823 and does not close it. A `Dynamic` with a concrete facet (`x.two(x.mks(untyped_value))`, the #521 join
the issue names, where `mks` returns `Integer` or `String` by its argument) is not `untyped` by this predicate, and it
and the typed-argument cells above still bind the wrong overload.

The walk's own choice waits. Before the walk may bind on its own (S7, or a later slice), it MUST answer all of these
without a false report (review report 5 of #3994):

- A prior leaves one arm, and that arm is only undecided: `([Integer, Integer]) { (Integer) -> void } | (Point)
  { (String) -> void }` at an `Array[Integer]` (P1 drops the tuple arm).
- A class row refutes one arm, and the one left is only undecided: `(Integer) | (Query)` at a `String` the signature
  leaves out.
- The interface row refutes an arm the source satisfies on one object (`def x.to_int`).
- The first proven arm beats a later strict one: `(_ToS) | (Integer)` or `(untyped) | (Integer)` at an `Integer`.

S2 passes the walk no reader of source-defined members, so the interface row's `:none` holds for a literal argument
only, and the row's source-side reader has no production caller until S3; before the walk may choose, it needs one. S2 also reads the walk with the block probe's own `self`, not the
return path's (WD2). A narrower `self` proves fewer overloads `:all`, which can only withhold more.
