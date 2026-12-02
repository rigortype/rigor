# RbsDispatch decomposition (#3487): the RBS tier's seam and one slot arithmetic

Status: design record. The decisions in § "Decisions ratified 2026-12-02" were ratified by the maintainer; everything
else is a research note with no design commitments. Engine read at `origin/master` `56b1b2e9f` (Rigor v0.4.9) on
2026-12-02. The consults' probes ran on `f3caad620`, which has the same `lib/rigor/inference`, `scope.rb`, `type/` and
`sig/rigor/inference.rbs`. `rbs_dispatch.rb` is `lib/rigor/inference/method_dispatcher/rbs_dispatch.rb`, and a bare
`:1498` is a line of it. The decision is an amendment to [ADR-116](../adr/116-hot-file-restructuring.md), WD14 and
WD15.

Related notes: [horizon and v0.5.0 roadmap](20261202-v050-design-horizon.md),
[incremental / read ledger](20261202-v050-design-incremental.md),
[mutable-value floor](20261202-v050-design-mut.md), [references and rename](20261202-v050-design-rename.md),
[definition](20261202-v050-design-definition.md),
[context-free return measurements](20261202-v050-design-callee-summary.md),
[ty 1.0 comparison](20261202-ty-1.0-design-comparison.md).

## How this was produced

Two independent consults, Opus 5.5 at xhigh effort and Fable 5.2, each proposed a decomposition blind and then
critiqued the other's (cross-critique). A Fable synthesis at xhigh effort reconciled them and re-ran the probes both
cited. An adversarial red team attacked the synthesis (32 findings; appendix). A v2 synthesis folded the red team in
and ran the new measurements reported here. The two v0.5.0 horizon consults supplied the constraints in § "Where the
horizons disagreed". The programme changed nothing in the repository, issues or pull requests, except that it filed
the three defects of § "Defects" as #3531, #3532 and #3533. The probe scripts, mutant engines and raw runs were scratch
and are not preserved.

Labels: **[V]** verified by the synthesis (read at the cited line, or run); **[P]** reported by a consult with its probe
and not re-run; **[R]** run by the red team; **[I]** inferred.

## Decisions ratified 2026-12-02

1. **Accept WD14 and WD15** as drafted below.
2. **The call side is a separate design** (§ "The call side"). #3487 delivers the yield side.
3. **Close #1739 as a duplicate of #1813.**
4. **Slice S1 is decided at the amendment's ratification; its fallback is P1′.** The two paths diverge at 6 real sites
   of 3,813, and P1′ costs nothing else in the chain.
5. **3487-Y1 and 3487-Y2 move out of v0.5.0.** Y1 waits for #3359's move, Y2 for #3344's amendment. The wave cut is in
   the [horizon note](20261202-v050-design-horizon.md).

## The amendment draft

> **WD14 — the RBS tier's two paths read one kind of value and reach side by side.** `RbsDispatch` is cut along its
> measured call graph. Method lookup, type-variable binding, receiver projection and array conversion leave as pure
> moves behind their entries. What is left becomes *resolve, reach, translate* on each path: a frozen `Resolved` value
> that each path builds for itself; two reach functions side by side in one module, the only code that asks a
> selector; and two consumers, the return translation and the block probe. `Reach::RULES` declares every difference
> between the two paths, as a design row with its reason or a drift row with its issue, and a parity fixture holds the
> code to the table.
>
> **WD15 — positional landing is one integer function held to CRuby.** `Inference::SlotLanding` answers where *n*
> values land in `(required, optional, rest, post)`, strictly or leniently. `Inference::SlotDemand` projects a
> parameter list onto those integers. An oracle spec asks CRuby about both, and a table lists every site that computes
> a landing, as a kernel consumer or a drift row naming an issue. `Inference::BlockSignature` is the one currency from
> every block-parameter source to every binder. #3487 delivers the yield side; the call side is filed outside.

An earlier draft said the tier "resolves once". It does not (the probe runs before the block is typed, the return path
after), and the phrase invites a shared resolve step that carries one path's declines into the other (red team A9).

## What both consults agreed on

1. **No resolver object for lookup.** The three memos are declared `TypingState` slots (`:86`, `:947`, `:1128` [V])
   keyed on discovery, environment and recording. An object would be an allocation per lookup or a second cache.
2. **Pure moves first, behind their entries, callers requalified, no delegators**: lookup, type-variable binding (with
   the `singleton(T)` twin at `:2427–2456` and `Enumerable#sum`), the receiver descriptor, array conversion. Both
   static censuses find zero calls back from lookup and binding [P].
3. **One frozen plain-class value per receiver member**, built after lookup succeeds, replacing 10–13 threaded
   parameters (17 `Metrics/ParameterLists` disables [V]) and the `call_site` Array (`:1347`, `:2423`).
4. **The recurring defect is two selection drivers that drift**, not the file's size. Pin it `CallLadder`-style: a table
   of differences whose drift rows their fixes delete.
5. **Selection and binding share data, not an object or one algorithm.** No per-overload `Match`.
6. **The census's "one binder" is half right.** The probe is selection projected onto the block clause and stays in
   dispatch. What is shared is the yield shape (`BlockSignature`) and the slot arithmetic, outside `RbsDispatch`. A
   plugin's block types (#3166) are one more source at `MethodDispatcher.expected_block_signature`.
7. **Most DISP and BIND issues are not this file's backlog** (Opus: 19 of 48; Fable: about 17 of 46). The
   `CallLadder::EXCEPTIONS` issues (#3257, #3358, #3368, #3369, #3370) and #3460 are outside.
8. **Size.** 2,600 lines, about 1,100 after the three moves, about 400 at the end. No new file needs a budget row.

## Evidence

| # | Question | Answer |
| --- | --- | --- |
| Ev1 | Is the −590K allocation estimate the value's? | No. The `selector` Hash at `:1498` is built before the early return at `:1501`, which does not read it. Moving it saves 267,310 objects (Fable) and 268,434 re-run: −0.51% on `lib/rigor/inference` under `.rigor.gates.yml`, digest identical [V]. |
| Ev2 | Positional or keyword construction? | Keyword. A plain class with twelve keyword parameters allocates 1.0 object per `new` on Ruby 4.0.5, as positional does; a five-field `Data.new` allocates 3.0 [V]. |
| Ev3 | Do `args` and `block_type` belong on the value? | No. A distributed call translates each list with its own arguments (`:1449–1456`, `:1513–1520`); `dispatch_interface` translates twice (`:524–525`) [V]. |
| Ev4 | Can a `Tuple` splat be expanded where the value is built? | No. A splat reaches the tier as `Dynamic[top]` (`expression_typer.rb:217`, `:601–603`), and a tier "must not type anything" (ADR-116 `:510`). The typer declines a local's `Tuple` on purpose, as possibly "a stale fold" (`:1655–1657`) [V]. #1813 is call-side work with a mutation-floor dependency. |
| Ev5 | Can the WD12/WD9 corpus certify a selection refactor? | No. With #2379's distribution disabled, `lib/rigor/inference` gives the same diagnostics and the same 1,339,295 answer lines. On the fixtures corpus the diagnostics see 4 of 11 selection mutants, the answer log 7 [V]. |
| Ev6 | Does a marker fixture catch what the corpus misses? | Yes: a 20-row fixture (overload *i* returns `:r<i>`, yields `P<i>`) fails all 11 mutants on the diagnostics JSON and is identical under the neutral reorder [V]. |
| Ev7 | One driver with flags, or two reach functions? | Two. Beyond Fable's four flags the trees differ in the keyword trigger (`:1348`/`:2394`), keyword fall-through (`:1351–1354`/`:2395`), facet and splat routing (`:2400–2403`/`overload_selector.rb:109–115`) and `block_required` (`:1362`/`:2414`): eight, above Fable's own threshold of six. Fable withdrew the single driver. |
| Ev8 | Is the union-argument probe defect a missing distribution or a fallback? | A fallback. The probe selects once with `block_fallback: false` (`:2406–2418`), and `no_match_fallback.rb:20` answers `overloads.first` when every overload requires a block. Both consults called it design; the code says drift [V]. |
| Ev9 | Is fixed-arity block landing right today? | No. `{ \|a, *r, z\| }` over `(Integer, String, Symbol)` binds `z : String`; `{ \|a, b = 9, c\| }` over `(Integer, String)` binds `b : String`, `c : Dynamic[top]`. CRuby lands `:t` and `[1, 9, "s"]`. Sites: `block_parameter_binder.rb:184–212`, `block_auto_splat.rb:147–153` [V]. |
| Ev10 | Is one kernel feasible? | Yes. A 20-line integer function agrees with CRuby 4.0.5 on 1,344 positional shapes; with rule K (a keyword Hash is one more positional value exactly when the callee declares no keyword) on 3,024 keyword shapes; with the existing auto-splat predicate (`block_auto_splat.rb:70–75`) on 1,188 single-Array shapes. 0 disagreements [V]. |
| Ev11 | Is `kw(u, k: 1)` new? | No, #1869 item 3; `keywords_last` skips distribution (`:1382`, `:1395`) [V]. |
| Ev12 | Does `opt_t(1)` share the splat fix? | Same family, different trigger: `[T] (?T, Integer) -> T?` with `opt_t(1)` answers `1?`. "Decline on a splat" fixes only `vt(1, *xs)`. `inference-engine.md:413` mandates the zip [V]. |
| Ev13 | Rewrite and move in one PR? | No: body identity would cover none of it. Rewrite in place, then move. |
| Ev14 | Does the call side belong to #3487? | No. The user-method rung never builds the RBS value; the call side has its own correspondence (`expression_typer.rb:1610–1625`) and two keyword pops (`:2990`, `:3812`) [V]. |
| Ev15 | Does gate N certify a pure move? | No. Three `rescue StandardError` sites (`:489`, `:1030`, `:2358`) turn a `NameError` into a decline, and thirteen constants live inside `class << self`, out of a nested module's lexical reach. With `mentions_class?` reading a missing constant, the diagnostics JSON is byte-identical on the fixtures corpus (49 census lines change, 45 `NameError`s [R]) and on `lib/rigor/inference` (1,143 of 1,390,881 lines, 83 `NameError`s [V]); body identity passes too. |
| Ev16 | How often do the paths reach different overloads? | A prepend recorded each path's block clauses at 3,813 paired block-call sites. The probe binds from disagreeing overloads at 7 and where the return declines at 1; two are the fixtures' `node_rule` rows (#2686). Six real sites: `String#scan` twice and `Array#product` in Rigor's `lib`, `IO#popen` in `mail`, `Open3#popen3` and `RequestPool#with` in Mastodon. The instrument flags exactly the fixture's five parity violations [V]. |
| Ev17 | Do new rows see the red team's eight slips? | Seven of eight on the extended fixture. The eighth (the probe's lookup given `call_node`) changes nothing anywhere measured (Q5) [V]. |
| Ev18 | Which sentinel breaks when copied? | `NOT_DISTRIBUTED` (`Object.new.freeze`, `:1422`, compared by `equal?` at four places). `EXTEND_OWNER_STOP` is a Symbol (`:1287`) [V]. |
| Ev19 | How many type-variable zips bind wrongly? | Two: `arg_type_var_bindings` (`:1987–1988`) and `singleton_bindings` (`:2446–2456`). `arguments_at_variable` declines on a splat or trailing positional (`:1881`, `:1884`) [V]. |
| Ev20 | Where are the oracle's blind spots? | In the projection from Prism to integers, the keyword kinds, and `range`; not the kernel's arithmetic. On 40 further shapes the base engine binds what CRuby binds or floors to `Dynamic[top]` [R]. |

Opus's history table overstates by one row (#2845 changed both paths), and Opus's call counts (1,230,416
`try_dispatch` calls and the rest) come from one run under the default configuration [P].

## Gates, before any code moves

### What the corpora see

Twelve engines, each the base with one edit to `rbs_dispatch.rb`. "Answers" logs every `try_dispatch`,
`block_param_types` and `block_signature` answer (64,775 lines on the fixtures corpus at base) [V].

| Engine | The edit | Parity rows | Fixtures: answers | Fixtures: JSON |
| --- | --- | ---: | --- | --- |
| Control | `selector` below its early return (R0) | 0 | same | same |
| A | `distributed_argument_return` never distributes (#2379) | 1 | **same** | **same** |
| B | Return path skips keyword distribution (`:1348`) | 1 | **same** | **same** |
| C | Probe skips its keyword branch (`:2394`) | 3 | differ | same |
| D | Probe skips its facet and splat branch (`:2400`) | 2 | **same** | **same** |
| E | Probe takes #2429's block fallback (`:2417`) | 3 | **same** | **same** |
| F | Probe ignores the `SelfSubstitute` verdict (`:2391`) | 1 | differ | same |
| G | Probe skips `singleton(T)` binding (`:2432`) | 1 | differ | differ |
| H | Return joins only the first candidate (`:1403`) | 6 | differ | differ |
| I | `splat_indices` answers nil (`:1563`) | 2 | differ | differ |
| J | Return selects with `block_required: false` (`:1362`) | 10 | differ | differ |
| K | Probe takes a union receiver's first member (`:2326`) | 1 | differ | same |

Survey copies at `--workers 0`; a cell counts base answer lines missing under the mutant, H as a control [V]:

| Target (answer lines) | A | B | D | E | H | JSON differs for |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| `kramdown` (28,852) | 0 | 0 | 0 | 0 | 105 | none |
| `ac-library-rb` (17,880) | 1 | 0 | 0 | 0 | 5,108 | H |
| `mail` (32,251) | 0 | 0 | 0 | 0 | 1,813 | none |
| `textbringer` (44,822) | 16 | 1 | 0 | 0 | 994 | H |
| `algorithms` (11,392) | 0 | 0 | 0 | 0 | 1,047 | none |
| `Ruby` (TheAlgorithms; 290,156) | 33 | 0 | 0 | 0 | 5,284 | none |
| `mastodon` (436,025) | 0 | 0 | 0 | 2 | not run | none |

A diagnostic diff is not a neutrality gate for this tier: even H leaves four of six targets' diagnostics identical.
The answer census is required but not sufficient (it never sees D). Only the parity fixture sees every rule, so the
fixture is the gate, the census the breadth check, and the mutation table records which an "identical" rests on.

The red team's eight slips (first fixture and fixtures corpus [R]; extended fixture [V]):

| Slip (slice) | First fixture | Fixtures: census lines, JSON | Extended fixture |
| --- | --- | --- | --- |
| M1: `mentions_class?` loses `RETURN_TYPE_UNWRAP_DEPTH`; rescue at `:1030` declines | identical | 49, **identical** | `SubE.new("x").message` changes; 1 `NameError` |
| M2: `mentions_variable?` loses it; rescue at `:489` | identical | 67, differs | `fold(0) { }` changes; 2 `NameError`s |
| F1: return path reads the probe's block-less verdict | identical | 0, **identical** | `merge!` with a block changes |
| F1: probe declines an `inferred-return` member | identical | 0, **identical** | `inf { }` changes |
| F1: probe declines on a return override | identical | 0, **identical** | `ovr { }` changes |
| F1: `selector_self` from the class | identical | 0, **identical** | `Box#same` changes |
| F1: probe's lookup given `call_node` | identical | 0, **identical** | identical (Q5) |
| S1: provenance recorded for one or two reached overloads | identical | 0, **identical** | two more writer rows; two false `static.value-use.void` under `bleeding_edge: true` |

A pure move needs the census and a `NameError` count, not the JSON and body identity alone; and a fixture sees a rule
only if a row names it.

### G-P: the parity fixture

- `spec/integration/fixtures/dispatch_parity/` with its own `.rigor.yml` (`paths: [lib]`, `signature_paths: [sig]`),
  a second configuration adding `bleeding_edge: true`, `sig/parity.rbs` and `lib/`, checked from inside the directory.
- *Marker rows.* Overload *i* returns `:r<i>` and yields `P<i>`, so the dumps name the overloads each path read. The
  twenty: precise argument (two), precise union, untyped (two), unsealed and sealed facet, supertype, keyword precise /
  union / untyped, positional union under a keyword, splat, an argument no overload takes, block-less against
  block-taking (two), `singleton(T)`, `-> self` on a generic and a plain receiver, union receiver.
- *Pinned rows*, for rules with no marker reading (base dumps [V]):

  | Row | Rule | Base |
  | --- | --- | --- |
  | `SubE.new("x").message` (`SubE < StandardError`) | Core and stdlib ancestor arm of lookup | `String` |
  | `vt(1, 2)`; `fold(0) { \|x\| x }` | Type-variable binding and its depth guard | `1 \| 2`; `Integer` |
  | `merge!({ b: 2 })` with and without a block on `Hash[Symbol, Integer]` | The verdict reads the block on the return path only | `Hash`; `Hash[Symbol, Integer]` |
  | `inf { \|v\| }` (inferred-return), `ovr { \|v\| }` (return override), `priv { \|v\| }` (private) | Member declines belong to the return path | `v : P0` in all three |
  | `same(Box[String])`, `same(Box[Integer])` on `Box[Integer]` over `(self) \| (untyped)` | `selector_self` is each path's own | `:r1`, `P1`; `:r0`, `P0` |
  | `vs(u)` over `(String) -> void \| (Integer) -> Integer`; `kvs(k: u)`; `vsb(u) { }` | Provenance only when one overload was reached | `top`; no `static.value-use.void` |
  | `for a, *r in Each3.new`; `for b in Each3.new` | The probe's `signature: true` branch | `Integer`, `Array[String \| Symbol]`; `Integer` |

- *Still to add in G0:* numbered parameters and `it`, a block pass, interface, singleton and sequence-element receivers,
  a non-`HashShape` keyword hash (Q4), an optional block, the `ClassKeyedBlockParams` row (`:2357`).
- *The spec* (`spec/rigor/inference/method_dispatcher/dispatch_parity_spec.rb`) holds each call, its two dumps per
  configuration, and its `RULES` key. A marker row's relation is computed: *parity* when the probe's set is inside the
  return's and is their agreement or nothing; otherwise *drift* with an open issue or *design* with a reason. A fix
  flips a row and fails until its `RULES` row is deleted in the same pull request.
- *On master* five of twenty marker rows violate parity: `pos(any)`, `gra(any)` (#2823); `pos(1 | "s")`,
  `sup(Numeric)`, `pos(:sym)` (#3531).

### G-C: the answer census with a pinned positive control

`tool/dispatch_answer_census.rb --base REV --head REV [--corpus-dir DIR]… [--self-test]`, after
`tool/typing_census.rb`:

- Archives each engine (`lib data plugins`) and runs `rigor check --no-cache --workers 0` with a prepend over
  `try_dispatch`, `block_param_types`, `block_signature`, `def_declaration`, `array_conversion_free?` and the two
  side-table writers (`Scope#record_void_origin`, `#record_optimistic_origin`). *Identical* covers answers and writer
  rows.
- Values go through one `census_dump` per carrier, never `inspect` (which prints class paths that M3 changes). Rows are
  keyed by path, line and column; a row with no call node (a `for` loop's `block_signature`) by path and ordinal.
- A `TracePoint(:raise)` counts every `NameError` under `method_dispatcher/` and the new `Inference::` files; 0 at base,
  and it must be 0 on the head. Both arms must analyse the same positive file count from their own archives.
- `--self-test` applies each mutant to the head. **Each mutant has a pinned signature**: the fixture rows it changes,
  recorded on base. A slice may edit anchor text, never a signature, so it cannot weaken its own control. The table
  starts at nineteen (the eleven above, seven red-team slips, one control) and gains one per `RULES` row and one
  planted `NameError` per moved module (Q16). Base signatures, as fixture line numbers: A 12; B 25; C 25, 26, 28;
  D 20, 30; E 12, 22, 32; F 39; G 37; H 14, 15, 20, 26, 30; I 30; J ten rows; K 43; plus pinned-row lines for A, E, F,
  J and the seven slips. The first eleven match the red team's independent computation.
- Survey targets: `textbringer`, `ac-library-rb`, `Ruby` (they see return-side rules), `mastodon` (sees the probe's
  fallback), `redmine` once Q13 qualifies it. A target counts only for rule families whose mutant changes it there; a
  slice report names rules resting on the fixture alone.

### Which gate a slice carries

| Gate | Content |
| --- | --- |
| N | WD12's and WD9's list: Prism body identity of moved units; byte-identical `rigor check --format json` at `--workers 0` and `2` on `lib/rigor/inference` and the fixtures corpus; identical `rigor sig-gen --format=json`; `tool/engine_alloc_ab.rb` three times; the ratchet; the gate files in the same PR (`typing_state_closure_spec.rb:164`, `admission_census.yml:294,345,371`, `producers.yml:249`, `lib_file_budgets.yml:21`, the code map, `inference-engine.md`); mirror specs with removal mutations; review; landing within the day. Added after the red team: `NameError` count at 0; no moved name still defined in `rbs_dispatch.rb`; a closure-spec row per new file; JSON runs repeated under `bleeding_edge: true`; a spec that the five load paths agree on `TypingState.slots`; stubbed or `send`-ed methods requalified through their `let` under `verify_partial_doubles`. |
| C | G-C identical on `lib`, the fixtures corpus, the fixture in both configurations and the qualified survey targets, writer rows included, `NameError`s at 0, every pinned signature reproduced. |
| P | Parity spec: no row changes, or exactly the named rows change and their `RULES` rows go. |
| O | Oracle spec: no row changes, or exactly the named drift rows go. |
| D | `tool/engine_diag_diff.rb` over `lib`, `plugins/*/lib`, `examples/*/lib`, the fixtures corpus and survey targets with adjudication, default and `bleeding_edge: true`; census pick-flips; allocation A/B. |

Every slice of the WD14 chain carries C, the three moves included (Ev15).

## WD14: the seam

### The module map

| Module (under `lib/rigor/inference/`) | Holds | Public list | Slice |
| --- | --- | --- | --- |
| `MethodDispatcher::RbsDispatch` (about 400 lines at the end) | Tier entry, union and per-member dispatch, interface dispatch, spaceship envelope, `method_private?`, `declared_singleton_return`, `block_param_types`, `block_signature` | Unchanged | — |
| `RbsDispatch::MethodLookup` (about 700) | `lookup_method` and arms, the three memos, extend bridge, `def_declaration` | `lookup_method`, `def_declaration`, `rbs_instance_ancestor_names` | M1 |
| `RbsDispatch::TypeVarBinding` (about 600) | Type-variable cluster, `singleton_bindings` | `compose_type_vars`, `compose_singleton_arg_type_vars`, `value_classes` | M2 |
| `RbsDispatch::EnumerableSum` (about 100) | The `sum` reading (`:1649–1735`) | `combining_overload?`, `class_level_sum` | M2 |
| `RbsDispatch::ReceiverProjection` (about 170) | `receiver_descriptor`, type-var builders, `interface_method`; new `DECLINED_CARRIERS` | `receiver_descriptor`, `build_type_vars`, `interface_type_vars`, `interface_method` | M3 |
| `Inference::ArrayConversion` (about 90) | `array_conversion_free?` | same | M3 |
| `Inference::BlockSignature` | The yield shape, from `:289` | The value | M3 |
| `RbsDispatch::Resolved` (about 60) | The per-member value | `for_return`, `for_block`, readers | F1 |
| `RbsDispatch::Reach` (about 350) | Two reach functions, `RULES` | `return_reach`, `block_reach`, `RULES` | S1, then P1 |
| `RbsDispatch::ReturnTranslation` (about 330) | `translate_return_type`, joins, `merged_return_type`, void and optimistic records | `translate_return_type` | P1 |
| `RbsDispatch::BlockProbe` (about 200) | `probe_block_param_types`, `block_self_type`, agreement | `probe_block_param_types` | P1 |

A nested module sees the tier's module-level constants (`:75–326`) but not the thirteen defined inside
`class << self` (`:566`, `:569`, `:947`, `:1052`, `:1128`, `:1287`, `:1324`, `:1422`, `:1670`, `:1674`, `:1678`,
`:2080`, `:2248`). Each move lists the constants its bodies read and where they live after. A value constant two
modules read is copied (`RETURN_TYPE_UNWRAP_DEPTH`); an identity sentinel has one owner, read by qualified name
(`NOT_DISTRIBUTED`). Names: `Resolved`, not `Site` (ADR-116 uses *site* for `CallContext`); `Reach` nested under
`RbsDispatch`, so the value is built only inside the tier. A caller outside the tier (E1, #1435) gets a new
`RbsDispatch` entry by amendment.

### `Resolved`

```ruby
Resolved.new(definition:, class_name:, kind:, method_name:, self_type:, instance_type:, type_vars:,
             environment:, scope:, call_node:, keywords_last:, splats:)
resolved.selector_self   # self_type's static facet when Dynamic (today :1360, :1439, :1498, :2393)
Resolved.for_return(…)   # self: the override, SelfSubstitute's widened answer, or the class (:485–486, :1343–1344)
Resolved.for_block(…)    # self: block_self_type, then SelfSubstitute's verdict without a block (:2379–2391)
```

Each path builds its own value; nothing is shared but the class.

- `for_return` is built after lookup, after the return-only member declines (`:469`, `:477`, `:478`) and after
  `merged_return_type`'s override exit (`:1335`), so a decline or override allocates nothing.
- `for_block` is built after the probe's own lookup (`:2338–2339`) on a path that asks none of those four (I3): a block
  still binds on an `inferred-return`, overridden or private member, as today.
- Each builder calls `SelfSubstitute.for` with its own block argument (the call's on the return path `:486`, `nil` in
  the probe `:2390`); the verdicts can differ through `COLLECTION_ADDERS` (`self_substitute.rb:86–88`). The value holds
  `self_type`, never a verdict.
- No `args`, `block_type` or `block_required` (Ev3): the reach hands each consumer the argument list that selected the
  overloads. `keywords_last` and `splats` are computed once (today five times).

### `Reach` and `RULES`

```ruby
Reach.return_reach(resolved, args, block_required)   # the return path's tree, :1345–1543, minus translation
Reach.block_reach(resolved, args)                    # the probe's tree, :2393–2419 and :2491–2563
#  -> the selector's candidate Array | the distributed lists with their overloads
#  -> Reach::OVER_LIMIT (answer Dynamic[top]) | Reach::UNMATCHED (decline)
```

Each answers the matching arms; the policy belongs to the caller. `ReturnTranslation` joins and records provenance only
when one overload was reached (`:1446–1448`, `:1510–1512`); `BlockProbe` takes what reached overloads agree on.

| Rule | Return path | Block probe | Row |
| --- | --- | --- | --- |
| Imprecise argument (#521) | Joins every gradual match | Positional: first gradual match; keyword: agreement | drift, #2823 |
| Precise union or supertype argument (#2379) | Distributes per value; not under a keyword hash (`:1382`, `:1395`) | Selects once | drift, #3531; keyword exception #1869 item 3 |
| No overload takes the call | #2429's block fallback, or decline | `overloads.first` when all require a block | drift, #3531 |
| Keyword distribution trigger | `HashShape` only (`:1348`) | Any keyword hash (`:2394`) | to classify, Q4 |
| Keyword fall-through | Selection as given on `NOT_DISTRIBUTED` | Terminal | design |
| Faceted argument (#1350, #1750, #1782) | Member-wise, `:joined` | Genuine matches, `:gradual` fallback | design |
| Splat (#1801) | `splats:` to the selector | `facet_matches` with `splats` | both ask |
| `block_required` | `!block_type.nil?` | `true` | design |
| `InterfaceShape.accepting` | `block:` from the call (`:515`) | `block: true` (`:2369`) | design |
| Method-level variable positions | Block return, bare, `Range[A]`, `singleton(T)` | `singleton(T)` only | design, #2845 |
| `self` substitution | Verdict with the call's block, plus widening | Verdict with no block | design, #1130 |
| Return override (`:1335`) | Answers it | Binds | design |
| `inferred-return` member (`:477`) | Declines | Binds | design (#823) |
| Private member under `public_only` (`:469`) | Declines | Binds | to classify, Q17 |
| Inherited identity `<=>` (`:478`) | Envelope | Not asked | design |
| Union receiver | Per member, joined | All equal, or nothing (`:2321–2329`) | design |
| Lookup's `call_node` | Passed (`:467`) | Not passed (`:2366`) | to classify, Q5 |
| `ClassKeyedBlockParams.rebind` | — | Applied (`:2357`) | drift, #2823 |

Eighteen rows, seven drift or unclassified: why one flagged driver is where the table ends, not where it starts. Once
B1, B2 and Q4 delete the drift rows, merging the functions is a further neutral slice outside #3487.

### The S1 rule and P1′

Whether S1 is attempted is decided at ratification; struck, the plan is P1′ and nothing else changes. Attempted once,
its PR merges when (1) gate C is identical with writer rows and `NameError`s at 0, (2) the parity spec passes in both
configurations unedited, and (3) every pinned signature reproduces and the mutation table's diff is anchor text only.
If any fails when the second review round closes, the PR is closed and **P1′** lands: `ReturnTranslation` and
`BlockProbe` leave as the two paths are, the existing match-only drivers (`keyword_distributions`, `keyword_matches`,
`facet_matches`, `distributed_keyword_matches`, `argument_distribution_matches`, `distributable_arguments?`,
`splat_indices`) leave as `Reach`, and `RULES` lands as data under I4's file-level checks, with the stop recorded in
`approval-queue.d/`.

S1's justification is an interface, not incidence (6 of 3,813 sites, all #2823 or #3531): B1 and B2 need the probe to
read what the return reached, B5 (#1369) the list that selected an overload, E1 (#1435) the reached overloads outside
the tier.

**Unchanged.** Selection stays in `OverloadSelector`, with `FacetDistribution` and `SplatArity` inside its loop. No
delegators. `method_private?` stays in the entry. No [ADR-46](../adr/46-incremental-dependency-graph.md) edge moves:
selection records none, and lookup precedes `Resolved`.

## WD15: one slot arithmetic

### `SlotLanding` and `SlotDemand`

`lib/rigor/inference/slot_landing.rb`: integers and symbols only, no type, Prism node, `Scope` or `require`.

```ruby
SlotLanding.fixed(count, required, optional, rest, post, strict:)
#  -> per slot the supply index or ABSENT; the rest's index range; nil on a strict arity error
SlotLanding.range(min, max_or_nil, required, optional, rest, post, strict:)
#  -> per slot the indices that may land and whether absent; spread_at_one for a lone Array at count 1
SlotLanding.auto_splat?(required, optional, rest, post)   # today ParameterShape#splats?, block_auto_splat.rb:70–75
SlotLanding.keyword_value_lands?(demand, supply)
#  demand :none | :declared | :forbidden (**nil); supply :present | :absent | :maybe -> true | false | :maybe | :error
```

`strict: true` is a method or a lambda called directly; `strict: false` is a proc, multiple assignment or `for` index
(missing values `ABSENT`, extras dropped). Leniency is positional only: required and unknown keywords raise in both
modes. A lambda passed as a block is out of scope, since its landing depends on how the yielder yields
(`[[1, "s"]].each(&->(a, b) {})` raises, `{ a: 1 }.map(&->(k, v) {})` does not [R]). `range` is not the union of
`fixed` over counts: at count one a spreading demand lands an Array's elements (Q18). Consumers keep every policy
(optimistic marks, `to_ary`, [ADR-57](../adr/57-self-call-return-adoption.md) and
[ADR-101](../adr/101-optimistic-carrier-branch-elision.md) softening, the `Dynamic[top]` floor) and ask only where
values land.

`lib/rigor/inference/slot_demand.rb` is the projection, where every red-team blind spot lies (Ev20):

```ruby
SlotDemand.of_block(parameters_node, strict:)   # a BlockParametersNode, or nil
SlotDemand.of_numbered(maximum)                 # the highest index used, not the count used
SlotDemand.of_it
SlotDemand.of_rbs(function)                     # an RBS::Types::Function
#  -> [required, optional, rest, post, keywords]
```

It replaces `BlockAutoSplat::ParameterShape.of` and `.of_arity` (`block_auto_splat.rb:52–61`), which read
`rest: !params_node.rest.nil?` in both modes. It may name Prism and RBS; `SlotLanding` may not.

### The oracle, in two layers

`spec/rigor/inference/slot_landing_oracle_spec.rb` builds callees with `eval`, passes sentinels, and compares landings.
The host interpreter is the semantics (gemspec `>= 4.0.0, < 4.1`, CI matrix `"4.0"`).

| Layer 1 dimension | Domain | Shapes | State |
| --- | --- | ---: | --- |
| Positional | `required ≤ 3, optional ≤ 2, rest, post ≤ 2, n ≤ 7`; lambda, proc, multiple assignment | 1,344 | 0 disagreements |
| Keyword supply | No keyword, `k:`, `**kw`; `n ≤ 6` | 3,024 | 0 with rule K |
| Single-Array supply | Proc; one Array of 0–5 sentinels | 1,188 | 0 |
| Keyword kinds | `**nil`, a required keyword; supply `**{}`, `**h` | G1 | `**nil` raises under a keyword supply in both modes; `proc { \|a, b\| }.call(1, **{})` is `[1, nil]` [R] |
| Varying supply (`range`) | `yield(*xs)`, 0–3 values, sentinels or sentinel Arrays | G1 (Q18) | `m([1, "s"]) { \|a, b\| }` lands `a = 1` [R] |
| Array ending in a Hash | Against keyword-declaring demands | G1 | `\|a, b, k: 0\|` lands `b` = the Hash [R] |

Layer 2 generates parameter lists as text, runs them in CRuby, and reads them through Prism, `SlotDemand` and
`SlotLanding`:

| Source | CRuby [R] | Projection |
| --- | --- | --- |
| `\|a,\|` | Proc lands `[1, "s"]` as `1`; lambda raises for two values | A rest when lenient, not when strict |
| `_1`, `_2` alone, `_3` alone, `it` | `proc { _2 }` has arity 2 and spreads; `_1` and `it` keep the Array | Highest index; `it` is one non-spreading slot |
| `\|a; b\|` | `b` is block-local | Not a parameter |
| `\|(a, b), c\|` | One slot, then nested assignment via `to_ary` | One slot per group; nested landing is a second lenient call |
| `\|a, &b\|`, `\|a, **nil\|`, `\|a, k:\|` | `&b` takes nothing; `**nil` raises on keywords; keywords raise in proc mode | Not positional; `:forbidden`; `:declared`, no leniency |

Out of scope: carriers, optimistic marks, `ruby2_keywords`, block pass, lambda in block position, brace against bare
hash (#3161).

### The sites table

A row per place that computes a landing: *kernel*, *agrees*, *drift* (open issue; deleted when fixed) or *outside*. A
site that disagrees without a drift row fails, as does a hand-fixed site whose drift row remains. Q7 confirms:

| Site | Expected |
| --- | --- |
| `BlockParameterBinder#bind_positionals` (`block_parameter_binder.rb:184–212`) | drift, #3533 |
| `BlockAutoSplat.tuple_table` (`block_auto_splat.rb:147–153`) | drift, #3533 |
| `BlockAutoSplat::ParameterShape` (`block_auto_splat.rb:52–75`) | agrees in proc mode [R]; no strict mode |
| `arg_type_var_bindings` (`:1987–1988`), `singleton_bindings` (`:2446–2456`) | drift, #3532 |
| `arguments_at_variable` (`:1880–1895`) | agrees on what it answers |
| `MultiTargetBinder.slot_offsets` (`multi_target_binder.rb:371–374`) | agrees |
| `ForYieldSlots.slots` (`for_yield_slots.rb:92–107`) | agrees; no optional demand |
| `OverloadSelector.positional_params_for`, `arity_compatible?` (`overload_selector.rb:435–474`) | agrees (strict) |
| `GuardRebinding.block_parameter_scope` (`guard_rebinding.rb:386–405`) | partial: required only |
| `Narrowing.lookup_positional_arg` (`narrowing.rb:2284–2296`), `lookup_post_return_arg` (`statement_evaluator/def_arguments_and_assertions.rb:337–351`) | drift, #1435 |
| `CheckRules::ArgumentType` (`argument_type.rb:302`, `:554`) | agrees on its eligible subset (`:755`) [V] |
| `ExpressionTyper#bind_params_from_call_types` (`expression_typer.rb:3807`), twin at `:2990` | outside: call side |

A pinned count of `.requireds` and `required_positionals` readers (51 `.requireds` reads in 23 files [V]) makes a new
site visible.

### `BlockSignature` as the one currency

`MethodDispatcher.expected_block_signature` becomes the ordered query: plugin source (#3166), `IteratorDispatch`,
`BlockProbe`. Each answers a signature or nil; `BlockParameterBinder` takes `signature:`. `expected_block_param_types`
(`method_dispatcher.rb:628–640`) and the flattening (`:2569–2577`) go in Y1, a behaviour slice because agreement over
signatures is stricter than over flat lists. `ClassKeyedBlockParams.rebind` runs only on the flat list today
(`:2355` precedes `:2357`), so Y1 ports it. Scope: block literals, numbered parameters and `it`, `for` indexes, the
guard-rebinding scan, and type-variable binding's strict mode.

## Invariants

| # | Invariant | Gate |
| --- | --- | --- |
| I1 | A declared module graph: `MethodLookup`, `TypeVarBinding`, `EnumerableSum`, `ReceiverProjection` name nothing of `RbsDispatch`; `Reach` names no consumer. | `rbs_dispatch_layering_spec.rb`: Prism constant references against a frozen edge table. |
| I2 | Public lists only shrink without an amendment. | A pin per mirror spec. |
| I3 | `Resolved` is frozen, built by its two builders only, with no `args`, `block_type`, `block_required` or verdict; `for_block`'s path names none of `method_private?`, `inferred_return?`, `inherited_identity_spaceship?`, `merged_return_type`; each builder calls `SelfSubstitute.for` itself. | Prism scan; reader list pinned; fixture rows. |
| I4 | (a) Only `reach.rb` names a selection entry (`OverloadSelector.select*`, `.contested_matches`, `KeywordArguments.distributions`, `ArgumentDistribution.lists`, `FacetDistribution.select`, `SplatArity.expansions`), plus `InterfaceShape.accepting` at its two pinned sites. (b) Each reach function names the entries its `RULES` column says. (c) Every `RULES` row names fixture rows that match its kind. | Prism pin after `call_ladder`'s; G-P. Q10 decides (b). |
| I5 | A neutral slice changes no answer or side-table write, and its gate can say no. | Gate C with `--self-test`. |
| I6 | Every `Rigor::Type` carrier is a `receiver_descriptor` arm or a `DECLINED_CARRIERS` row with a reason or issue. | Prism read against `lib/rigor/type.rb`. |
| I7 | Landing agrees with CRuby at kernel, projection and every site. | G-O and the sites table. |
| I8 | `SlotLanding` requires nothing; `SlotDemand` names Prism and RBS only; `block_probe.rb` names neither. | Hygiene spec after [ADR-132](../adr/132-reflective-call-view.md) WD2. |
| I9 | `TypingState.slots` has the same slot-name set under every load path, and per load path the same order between base and head. | Five-load-path spec in CI for the set; gate C `--load-paths` (WD12's guardrail) for the order, the only place a reorder is caught. Amended at #3590: the whole-engine paths order the same names differently on `master`, and nothing indexes a slot by position across processes. |
| I10 | `rbs_dispatch.rb`'s budget row drops each slice and goes under 1,000 lines; no new file passes 800. | `lib_file_budgets_spec.rb`. |
| I11 | Moved code raises no `NameError`, swallowed or not. | Gate C count; planted errors (Q16). |
| I12 | No moved name is still defined in `rbs_dispatch.rb` (not a rule across siblings, which share nineteen names today). | Prism, gate N. |
| I13 | An identity sentinel has one owner; only immediates are copied. | I1's edge table. |
| I14 | Code leaving a file the [ADR-129](../adr/129-type-of-result-memo.md) closure spec covers stays covered. | A row per new file. |

**Done when (#3487):** no budget row for `rbs_dispatch.rb`; no drift row without an open issue; nothing outside
`reach.rb` (under P1′, also `return_translation.rb` and `block_probe.rb`) names a selection entry beyond the two pinned
`InterfaceShape.accepting` sites; the code map and `inference-engine.md` name the modules; gate C identical across
M1–P1.

## Slices

Each slice is one claimed PR landed within the day. A slice editing `rbs_dispatch.rb` branches from the previous
slice's head. DISP fix lanes on the file wait for M3. A slice that moves a mutation anchor updates it in the same PR.

### WD14 chain

| Id | Slice | Depends on | Kind | Gate | Lines after |
| --- | --- | --- | --- | --- | --- |
| R0 | `selector` (`:1498–1500`) below `distributable_arguments?` (`:1501`, which reads only `method_definition`, `args`, `call_node`); alone, so F1's delta is visible | — | Neutral | N; −0.51% allocations expected | 2,600 |
| G0 | G-P and G-C: fixture, spec, census tool, mutation table and signatures, the load-path spec. No `lib/` change. | — | Neutral | Self-test reproduces nineteen signatures on base | 2,600 |
| G1 | G-O: `SlotLanding`, `SlotDemand`, both oracle layers, the sites table | — | Neutral | Layer 1 at 0 disagreements; Q7 and Q18 are its report | 2,600 |
| M1 | `MethodLookup`. Copies `RETURN_TYPE_UNWRAP_DEPTH` (`mentions_variable?` at `:1946` still reads the old one); memos move with readers; `recording_memo_parity_spec.rb` requalified via `let(:dispatch)` (`:13`; stubs at `:62`, `:76`, `:153`, `:165`, `send` at `:149`) and `resolution_chain_existence_spec.rb:99`; `admission_census.yml` re-keys | R0, G0 | Neutral (move) | N and C | about 1,900 |
| M2 | `TypeVarBinding` (own copy of the constant; the old one deleted) and `EnumerableSum` | M1 | Neutral (move) | N and C | about 1,250 |
| M3 | `ReceiverProjection` with `DECLINED_CARRIERS`, I1 and I6 specs; `ArrayConversion` (`multi_target_binder.rb:7` stops requiring the tier); `BlockSignature` | M2 | Neutral (move) | N and C | about 1,100 |
| F1 | `Resolved` in place; `ParameterLists` disables go; `block_aware_fallback_overload_spec.rb:217–218` changes if the `selector` argument does | M3 | Neutral (refactor) | N without body identity, C, P, I3; Q1, Q11 | about 1,050 |
| S1 | `return_reach`, `block_reach`, `RULES`, the I4 pin; decided at ratification | F1 | Neutral (refactor) | The S1 rule; two review rounds | about 1,050 |
| P1 | `Reach`, `ReturnTranslation`, `BlockProbe` leave the file; closes #3487 | S1 | Neutral (move) | N, C, P | about 400 |
| P1′ | Only if S1 is struck or stops (§ "The S1 rule"); closes #3487 | F1 | Neutral (move) | N, C, P | about 400 |

R0, G0 and G1 can start together; M1–M3 wait for G0 because they carry gate C.

### WD15, the yield side

Y1 and Y2 are out of v0.5.0 (ratified); they remain the design.

| Id | Slice | Depends on | Kind | Closes |
| --- | --- | --- | --- | --- |
| K1 | `BlockParameterBinder#bind_positionals` and `BlockAutoSplat` ask the kernel; `inference-engine.md:1121` (head-first fill) changes | G1 | Behaviour (O, D) | #3533 |
| K2 | `MultiTargetBinder.slot_offsets`, `ForYieldSlots.slots` ask the kernel; `positional_params_for` only if its allocation A/B is flat (no-copy fast path, `overload_selector.rb:464`, #775) | K1 | Neutral if Q7 confirms | — |
| Y1 | `BlockSignature` reaches the block literal; varying supply via `range` or per-count `fixed` (Q18); rebind ported; flat list deleted. Edits `expression_typer.rb` (`:4070–4078`, `:4194`, `:4240–4249`, `:5188`, `:5680–5684`), `statement_evaluator.rb` (`:4279–4296`, `:8826–8833`, `:8881–8893`), `guard_rebinding.rb:412`, `repeated_or_writes.rb:814` | K1; P1 or P1′; #3359 | Behaviour (O, D, Q8, Q9) | #3485 |
| Y2 | The `Enumerator` floor (`statement_evaluator.rb:4308`) joins the path | Y1; #3344's amendment | Behaviour; floor is the maintainer's call | #3259 |
| Y3 | A plugin `BlockSignature` source, with an [ADR-2](../adr/2-extension-api.md) amendment; never strict for a lambda passed as a block | Y1 | Feature | #3166 |

Y1 depends on #3359 because the typer methods it edits are in the cluster #3359 moves under body identity; its lane
claims both numbers. Y2 depends on #3344 (WD8, the statement-kind hook point), because the `Enumerator` floor is a flow
feature hand-wired at one statement kind.

### Behaviour slices on WD14's modules

Each carries gate D and deletes the row it fixes. "S1" reads "S1 or P1′".

| Id | Slice | Depends on | Closes |
| --- | --- | --- | --- |
| B1 | `block_reach` reads a no-match call per value like the return, never `overloads.first`; agreement-or-nothing kept | S1 | #3531 |
| B2 | Every gradual match, then agreement or union (Q3); `ClassKeyedBlockParams` goes; five real sites (Ev16) | B1 | #2823 |
| B3 | Type-variable zips land through `SlotLanding.fixed(strict: true)` and decline on a splat; `inference-engine.md:413` changes | M2, G1 | #3532 |
| B4 | Selector reads a method-level variable's upper bound via `TypeVarBinding` | M2 | #3033 |
| B5 | Binding reads the list that selected a facet member's overload | S1 | #1369 |
| B6 | Positional and keyword lists share one cap, after literal erasure | S1 | #1869 item 3, #2388 |
| B7 | Overloads with identical parameter lists join (union or `Dynamic` is the maintainer's call) | S1 | #1462 |
| B8a/b | Constant `Range` or `Set` carries its element type, probe then return | M3 | #3207, #1712 |
| E1 | Effect targets read reached overloads through a new entry | S1, B3 | #1435 |
| Later | #527, #1773, #2215 (`MethodLookup`); #1866; #1124; #1795 (with a variance design); #1356 after Q14 | M1–M3 | — |

### The call side

#1813, #3161, #3221 and #3233 move to a separate design, and #1739 closes as a duplicate of #1813 (`two(*[1, 2])` and
`two(*xs)` both answer `Dynamic[:one | :two]` [V]); both ratified. Its scope: one `ArgumentShape` computed where a
call's arguments are typed (trailing hash kind and emptiness, splat positions and `Tuple` expansion, forwarding), read
by `Resolved`'s builders, by the user-method binder (`bind_params_from_call_types` and its twin), and by the
[ADR-84](../adr/84-cross-file-return-memo-scoping.md) return-memo key, landed through `SlotLanding` in strict mode. It
needs G1, not WD14's chain, and lands before T2 and the summary tier's context key
([callee-summary note](20261202-v050-design-callee-summary.md)). #1813 and #3233 also need the
[mutable-value floor](20261202-v050-design-mut.md)'s answer on when a local's `Tuple` is still its literal. The horizon
places it in v0.6, without an owner yet.

## Where the horizons disagreed

- **Binder placement.** Opus D1 (outside `method_dispatcher/`, type-level input) and Fable rule 1 (no `Scope`,
  `Environment`, `RbsDispatch` or RBS type) are both met: `SlotLanding` takes integers, and `SlotDemand` alone names
  Prism and RBS.
- **What #3487 delivers.** Opus D1 (yield side only) over Fable's one `CallBinding` closing seven issues in v0.5.0, on
  Ev4 and Ev14; ratified.
- **Neutral adoption of the binder.** Neither horizon: three sites are wrong today (Ev9), and bug-compatible flags in a
  CRuby-held kernel are the drift-flag idea Ev7 rejected. Drift rows pin today's answers; each fix is a behaviour slice.
- **Selection and binding.** Opus D4 (an interface returning arms; policy at the caller) now; Fable's rule 3 (one slot
  assignment for both) as the end state. If rule 3 is required in v0.5.0, only K2's selector row changes.
- **A block module under `method_dispatcher/`.** `BlockProbe` exists but binds nothing; its one piece of slot logic,
  the flattening, goes in Y1 (I8).
- **Lookup** uses module functions and declared slots, no object. **Neutral** means both horizons' definitions plus the
  answer census with a positive control (Ev5).

## Defects

Filed by the programme; repros ran on the base engine, Ruby answers on CRuby 4.0.5.

**#3531: a block parameter is bound from the first overload when the call's arguments match no overload as given.**

```rbs
class K
  def blk: (Integer) { (Integer) -> void } -> Integer
         | (String) { (String) -> void } -> String
end
```

```ruby
def f(flag)
  u = flag ? 1 : "s"
  K.new.blk(u) { |v| Rigor.dump_type(v) if v.is_a?(String) }
end
# return: Integer | String.  v: `bot` inside the branch the runtime takes for "s".
```

A supertype argument and an argument no overload takes (`blk(:sym) { |v| }`) also bind `v` to the first overload.
Mechanism: Ev8; the comments at `rbs_dispatch.rb:2416` and `overload_selector.rb:99–100` state the opposite intent.
Not #2823 (an imprecise argument); linked. One real site, Mastodon's `RequestPool#with`. Fixed by B1.

**#3532: type-variable binding zips arguments against `required + optional`.**

```ruby
k.opt_t(1)          # [T] (?T, Integer) -> T?   Rigor: 1?            Ruby: 1 lands in the Integer; T unbound
k.vt(1, *["a"])     # [T] (T, T) -> T           Rigor: 1             Ruby: "a" is second; vt(1, "a") is "a" | 1
k.rest_t(1, "s")    # [T] (*Integer, T) -> T    Rigor: Dynamic[top]  Ruby: T is "s" (precision only)
```

Sites per Ev19; `inference-engine.md:413` mandates the zip. Fixed by B3.

**#3533: a block literal's positional parameters are filled by a head-first cursor.**

```ruby
k.three { |a, *r, z| }               # (Integer, String, Symbol)  Rigor z: String           Ruby: the Symbol
k.two { |a, b = 9, c| }              # (Integer, String)          Rigor b: String, c: top   Ruby: b = 9, c = the String
[[1, "s"]].each { |a, b = 9, *r, c| } #                           Rigor c: Dynamic[top]     Ruby: "s"
```

Sites per Ev9 (the binder's posts continue after the optionals and ignore a rest; the tuple table's comment at
`block_auto_splat.rb:144–146` holds only for long tuples). `inference-engine.md:1121` mandates the head-first fill.
Fixed by K1.

**Not new.** `kw(u, k: 1)` is #1869 item 3, to be split into its own issue for B6. #2823 has five real sites (Ev16), some
possibly #3531's union row. `pos(Dynamic[Integer | String])` is #1368. Opus's N3 (`receiver_descriptor` declining
`Intersection`, bare `Interface`, `App`, `Result`, `Maybe`) waits on Q6.

## Open questions

None blocks R0, G0, G1 or M1–M3.

| # | Question | Measurement | Decides |
| --- | --- | --- | --- |
| Q1 | Does `Resolved` cost allocations? | `engine_alloc_ab` from R0's merge to F1, three runs | Building the probe's value only past `:2335`, `:2339` |
| Q2 | How often do the paths diverge? | Measured: Ev16 | B1/B2 priority only |
| Q3 | B2's precision cost | `engine_diag_diff` on the survey; census transitions; bounded at five sites | Agreement, union, or `Dynamic[top]` |
| Q4 | Is the keyword trigger difference drift? | S1-head arm entering distribution for any keyword hash | Design or drift row |
| Q5 | Does the probe's lookup without `call_node` change an answer? | A candidate `extend` row under base and the mutant | Fixture row, or a "no observable difference" design row |
| Q6 | Which carriers decline at `receiver_descriptor`? | Prepend, count `nil` by carrier | `DECLINED_CARRIERS` reasons or issues |
| Q7 | Which sites disagree with CRuby? | G1's adapters | Drift rows; K2's neutrality |
| Q8 | Always a `BlockSignature`? | Two Y1 heads under `engine_alloc_ab` | Stands unless above +0.1% |
| Q9 | Y1's precision cost | Count varying-slot answers; scan core RBS blocks | Floor or union |
| Q10 | Does I4(b) earn its place? | Hand-add a rule three ways on S1's head | Keep or drop I4(b) |
| Q11 | Does `Resolved` move the ratchet? | `rigor coverage --config .rigor.gates.yml` | `sig/` rows from `sig-gen` |
| Q12 | Does the binding zip reach diagnostics? | ENV-gated count at `arg_type_var_bindings` | B3 priority |
| Q13 | Does any target see mutant D; what do `redmine` and `lib` see? | A, B, D, E on private copies | Gate C's survey list |
| Q14 | #1356 answers `Dynamic[top]`, not `Float \| Integer` | Log each exit of `distributed_argument_return` | Re-triage |
| Q15 | Which corpora see the eight slips? | Slips over `lib` and survey copies | Which corpora a slice may cite per rule |
| Q16 | Does a planted `NameError` per module show on a corpus? | Self-test mutants | A fixture row before the move |
| Q17 | Is the probe binding a private member's block design or drift? | Check the call's own report | The `public_only` row's kind |
| Q18 | Does `range` agree with CRuby? | G1's varying-supply dimension | `range` or per-count `fixed` |
| Q19 | Do M1–P1's specs pass under `verify_partial_doubles`? | Run them with it on | Scoped or suite-wide setting |

## Risks

- **The fixture sees only listed rules.** The red team's eight slips passed the first twenty rows. A `RULES` row without
  a fixture row and a mutant fails I4(c) and the self-test; Q15 maps rules to corpora.
- **A pure move is not safe by construction** (Ev15); the `NameError` count, gate C and planted errors answer it, and I12
  covers a stale copy that raises nothing.
- **F1 and S1 touch the hot path**; each slip their wording invites now has a row, a `RULES` line and an invariant.
- **S1 is a judgement.** If B1, B2, B5 and E1 prove simpler on P1′'s modules, striking S1 costs nothing else.
- **The oracle checks arithmetic and projection, not carriers**, so binders keep their specs; `range` is unbuilt.
- **Y1 trades precision for soundness** and has the most dependencies; Q9 and its corpus diff measure it.
- **Hot-file collisions**: `rbs_dispatch.rb` took about 0.6 first-parent merges a day [P]; slices land within the day.
- **Not re-verified**: the static censuses, Opus's call counts, the history table and file sizes are the consults'.

## Appendix: red team

The red team attacked the first synthesis with eight modelled slips on the base engine, a census with a `NameError`
`TracePoint`, the first fixture plus a 12-call rows project, the fixtures corpus (385 files, 68,201 census lines), 40
CRuby shapes beside the kernel, and an RSpec stub probe. It did not run `lib/rigor/inference` or the survey under the
slips; the synthesis later ran M1 on `lib/rigor/inference` (Ev15). It found the first fixture saw none of the slips,
gate N missed the M1 constant slip, and the three rescues make move errors quiet. What held: the admission-census
re-key and a copied `NOT_DISTRIBUTED` fail loudly, selection records no ADR-46 edge, and on 24 engine calls outside the
oracle's dimensions the engine binds what CRuby binds or floors.

High: a neutral slice changes an answer and every assigned gate passes. Medium: a gate gap needing a plausible slip.
Low: a rare shape or unsaid scope. Of 32 rows, 24 were folded, 2 narrowed, 1 partly rejected, 2 await a measurement,
3 needed nothing.

| Row | Attack | Sev. | Disposition |
| --- | --- | --- | --- |
| A1 | `RETURN_TYPE_UNWRAP_DEPTH` is read outside `MethodLookup`; moving without it passes gate N | High | Folded: copy in M1; gate C on moves; `NameError` count |
| A2 | Unresolved names in moved bodies become rescued declines | High | Folded: count, planted errors (Q16), constant lists per move |
| A3 | A moved `def` left behind as a private copy | Medium | Narrowed to I12 (siblings share names today) |
| A4 | The ADR-129 closure spec forces in only slot-declaring files | Medium | Folded: I14 |
| A5 | Stubs on removed methods pass without `verify_partial_doubles` | Medium | Folded: requalify via `let`; Q19 |
| A6 | Census via `inspect`; location-less `for` rows | Medium | Folded: `census_dump`; ordinal keys; `for` rows |
| A7 | Copied identity sentinels break `equal?` | Low | Folded (I13); rejected for the Symbol `EXTEND_OWNER_STOP` |
| A8 | A shared block-less `SelfSubstitute` verdict loses `merge!`'s block values | High | Folded: rows, `RULES` row, no verdict on the value |
| A9 | A shared resolve carries member declines into the probe | High | Folded: four `RULES` rows, fixture rows, I3; Q17 |
| A10 | The probe's lookup gains `call_node` | Medium | Measurement: Q5 |
| A11 | `selector_self` from the class | Medium | Folded: `Box#same` row |
| A12 | Unconditional provenance yields a false `static.value-use.void` | High | Folded: `void` rows; writer rows in "identical"; `bleeding_edge` runs |
| A13 | S1 rewrites its own positive control | High | Folded: pinned signatures |
| A14 | `InterfaceShape.accepting` is a third selection driver | Medium | Folded: I4(a) and a `RULES` row |
| A15 | A spec `send` scheduled in the wrong slice | Low | Folded |
| A16, A17 | Admission re-key; ADR-46 edge reorder | — | None needed |
| B1–B3 | `\|a,\|`, numbered parameters, block-locals and nested groups are projection questions | Med./Low | Folded: `SlotDemand` with source-level rows |
| B4, B5, B8 | `**nil`, empty `**{}`, required and unknown keywords in proc mode | Low/Med. | Folded: demand kinds, supply presence, positional-only leniency |
| B6 | `range` as a union of `fixed` misses count-one spreading | Medium | Folded as a dimension; Q18 |
| B7 | A tuple ending in a Hash | Low | Folded |
| B9, B10 | Lambda in block position; `ruby2_keywords` | Low | Out of scope, stated |
| C1, C2 | Y1 against #3359; Y2 against #3344 | Medium | Folded: explicit dependencies |
| C3 | Merged `TypingState.slots` order unchecked | Low | Narrowed: load paths compared, no literal list |
| C4 | Y1 drops `ClassKeyedBlockParams.rebind`; gate D omits `plugins/` | Medium | Folded: rebind ported; gate D reads plugins and examples |
| C5 | The S1 stop rule was ill-defined | Medium | Folded: one rule; Q2 measured on master |
