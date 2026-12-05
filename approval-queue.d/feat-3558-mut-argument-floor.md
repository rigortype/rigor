# The argument hand-off floor takes slice M1's borrow list, reads the frozen proof off the frame, and stays in `UnmodelledUse`

- **PR:** [#3660](https://github.com/rigortype/rigor/pull/3660)
- **Issue:** [#3558](https://github.com/rigortype/rigor/issues/3558)
- **Class:** open-choice
- **Precedent:** [#3653](https://github.com/rigortype/rigor/pull/3653)
- **Decided:** 2026-12-04

## Background

ADR-135 S3 floors a local handed to a call unless the hand-off is a proven borrow, and ADR-135 names the
borrows as rows of an object-effects table that slice S1 (#3559) has not landed. The receiver-call and
frame-access part shipped in #3653 as `Inference::UnmodelledUse`. This PR adds the argument hand-off there. The
lane had to decide what counts as a borrow before the table exists, how the frozen proof (WD11) is held, and how
far past the argument hand-off the PR reaches. #3558's body also asks for a `Source::ObjectUse` classifier and an
event-kinds table in the internal spec; the slice's brief asked for the argument hand-off only.

## Options and trade-offs

- **The borrow list.** Taken: the two borrows slice M1's prototype measured (PR #3644), so the gate's re-run
  measures the rule ADR-135 § Consequences describes. A hand-off the callee census owns (the call resolves to
  project definitions, or is a sink the census reads as writing every argument) is left to the census. An
  argument of a method Ruby's own signatures declare on a value class (Array, Hash, String, Set and the immutable
  scalars) that the project does not redefine and that does not keep its argument is a borrow. Everything else
  escapes, a method only a signature answers included (`puts a`, `JSON.generate(a)`, `String.new(s)`): #3653
  ruled that a signature states a return type and not an effect. The keepers are a hand list (`KEEPERS`,
  `OBJECT_KEEPERS`): M1's eleven, plus `Hash#default=`, `instance_variable_set`, `to_enum` and `enum_for`. The
  alternative, reading every core and stdlib signature as a borrow, keeps more precision and leaves `Array(d)`,
  which answers `d` itself, and every `Kernel` method a project hooks, stale. The cost of the list taken: one
  matrix row loses precision with nothing to gain (`rt-i3-string-new`: `String.new(s)` copies `s`, and `s` now
  reads `String`), and a core method that keeps its argument and is not on the hand list still keeps the fact,
  as on master.
- **The floor is gradual at the top (review round 1).** This PR first kept #3653's nominal floor: a literal
  String read `String`, a tuple `Array[Dynamic[E]]`. The review found that a nominal there is refuted by a
  declared literal or refined return on correct code (`d = "asc"; puts d; d` against `-> ("asc" | "desc")`,
  `xs = [1, 2]; log.debug(xs); xs` against `non-empty-array[Integer]`), which is what ADR-135 WD13 predicts.
  The coordinator ruled for WD13 as written: `mutable_value_floor` now answers `Dynamic[String]`,
  `Dynamic[Array[...]]` and so on for every carrier but a closed hash shape, which keeps its keys. The cost is
  precision in the pins #3653 avoided moving, and a `Dynamic` where a nominal stood in the coverage tiers.
- **A receiver in a closure (review round 1).** The statement pass reads a closure's body from the scope the
  statement left. A receiver that reads a local there proves no borrow, by the census or by its class: a block
  or lambda parameter may shadow the local, and a captured local may be rebound before the closure runs. The
  cost is a floor where an outer local is the receiver of a reader inside a block.
- **A store after the floor (review round 2).** The gradual floor is a `Dynamic[...]`, and the loop's content
  join read a `Dynamic` pre-state as shapeless: `row = [1]; o.keep(row); row << 2` in a loop body left the
  continuation binding, and its zero-iteration `nil`, where the nominal had been replaced. Taken: the content
  join (`join_content_for_param`) reads a gradual carrier as the carrier it wraps, and makes each carrier in its
  answer gradual again; a member the join keeps beside it (the `nil` a String's join keeps) stays outside the
  `Dynamic`, as on the nominal. Wrapped whole, `Dynamic[String?]` hid that `nil` from a method returning a String a
  loop may never have assigned. The review proposed the unwrap in `MutationWidening.widen_carrier`; tried, it did not
  reach the loop join, and it made the floor non-idempotent (the floor's own unknown store widened an already floored
  slot), so it is not taken. A straight-line store on the gradual carrier stays declined, which leaves it gradual.
  `it` is read as a local of its block where a closure's receiver is judged.
- **The same store in a block (review round 3).** The block and memo seams (`join_content_to_fixpoint`, which
  `join_memo_content` calls) read a gradual seed as no collection, so `row = nil; [1, 2].each { row = [1];
  o.keep(row); row << 2 }; row` kept the `nil` from before the block, where the store on the nominal drops it;
  through #3653's receiver floor, `row.frob!` in place of `o.keep(row)`, that reported on code master leaves
  silent. Taken: the seam reads each gradual seed as the carrier it wraps and re-wraps that name's answer, as the
  loop join does. A block that stores nothing still joins nothing and keeps its `nil`.
- **An undefined method on the carrier's own class (WD13).** The gradual top quiets `call.undefined-method` on
  the floored local: `s = +"a"; s.frob!; s.even?` and `a = [1]; o.keep(a); a.upcase` report on master and not
  here. A closed hash shape keeps its keys and still reports. Accepted under the WD13 ruling, with no code
  change; the PR body lists it as a known limit. The same gradual member gives `call.possible-nil-receiver` no
  nameable arm, so `t = h ? "J" : nil; list.include?(t); t.upcase` no longer reports either; the CI round found it
  in three specs, which now take a String nominal, and lists it with the limit.
- **A gradual receiver of a refined call (CI round).** `CallLadder::Refined` let any `Dynamic` receiver fall
  through, and the floor now leaves a literal String `Dynamic[String]`: a refined call floors its receiver
  (#3653), so the next refined call on it read the replaced core method (`to_s` typed `String` where the refine
  body answers a Symbol). Taken: the gradual Array, Hash or String the floor leaves is walked by its class, as the
  core signatures read it; any other `Dynamic` falls through as before. The first form walked every `Dynamic` by
  its facet, and `self.class` (`Dynamic[Class]`) then took a refinement of `Class` ahead of the class object's own
  method. `inference-engine.md` says so.
- **Probes.** `dump_type(a)` and `assert_type(t, a)` are no use of `a`, as in M1's prototype. Without it every
  probe in a spec floors what it probes.
- **The frozen proof.** ADR-135 WD5 holds *frozen* as a grant in the `Scope`. Taken: read it off the frame at the
  hand-off (`Inference::FrozenLocal`): a local is proven frozen when every write of its name in the frame is a
  plain assignment of a frozen value expression, and any other binder of the name declines. It is flow
  insensitive, so it proves less than the grant would (`s = "a"; use(s); s = +"b"` declines at the first use),
  and it costs nothing on the path that binds a local: stamping a construction fact at each String literal write
  rebuilds the scope once per write in every file under `# frozen_string_literal: true`. The proof is needed in
  this PR and not later: without it every literal String passed to anything floors to `String`, where M1's
  prototype, which had the proof, measured no added row. A frozen container keeps its arity and keys and takes
  the floor in each slot unless every element is itself proven (WD11's slot floor).
- **A splat.** `o.keep(*a)` and `o.keep(**h)` hand the callee a new Array or Hash of the elements, so a tuple
  keeps its arity and a hash shape its keys, and each slot that is itself a content carrier floors (the frozen
  container's floor). M1's prototype floored the whole local. A splatted String is handed on itself and floors
  whole.
- **A refinement the call establishes.** An assertion signature (`%a{rigor:v1:assert value is
  non-empty-string}`) narrows its argument when the call returns. The statement pass would floor that
  refinement at the call that made it. Taken: a refinement that was not on the local when the statement was
  entered is kept; it floors at the next hand-off. A literal is kept only where it was narrowed after the hand-off
  returned: it floors where the statement writes the local (`a = [o.keep(a).size, 2]`), where the hand-off is in
  a block, and where the statement reads the local before the hand-off returns other than as its own argument
  (`return unless x == "a" && [o.keep(x)]`). The CI round found the first form, which floored every literal,
  undoing the rigor-rspec plugin's `expect(x).to eq("a")` narrowing, since `expect(x)` hands `x` on; the review of
  that round found its first fix keeping a literal read ahead of a nested hand-off. The reviewer's cut (the
  statement a call, the hand-off in its receiver chain or arguments) floored `return unless [o.keep(x)] &&
  x == "a"` too, where `"a"` holds, so the cut is read by order instead. The cost: a modelled mutation and an
  unmodelled hand-off of one local in one statement that leave a refinement or a literal behind keep it.
- **Where the proof is read.** At the argument hand-off only. The receiver call, `yield`, frame access and the
  callee census floor a frozen local as before, so no floor a seam applies today is removed (WD11's condition).
- **Scope.** Taken: the bare local as a positional argument, a keyword value, a splat or a block-pass of a call,
  a `super` or a `yield`, wherever the call sits in the statement. Not taken, and left to ADR-135 S4a and S5: a
  local inside an argument expression (`o.keep([a])`), a stored or returned local, a resolved callee that keeps
  its argument without writing it, the *sole* grant, `Source::ObjectUse` and the event-kinds table.
- **Where the known limits point.** `control-flow-analysis.md` cited #3558 for limits this PR does not lift
  (a later operand of the same statement, a use in a loop body read on a later iteration, a `Binding` kept and
  used elsewhere). This PR closes #3558, so the later operand cites #3683, filed for it, and the others cite
  #601, ADR-135 WD15's home for a spelling that keeps a stale fact, and the core mutator no list names cites #3559, whose table answers it.
- **Sixteen matrix rows turn silent.** Fourteen are the argument rows of M1's twenty-one flips. Two more flip
  because the statement pass reads nested calls, which M1's prototype did not: `closed-2555-kept-by-constructor`
  (`Box.new(a).add`) and `rt-c1-kernel-array` (`Array(d) << "s"`). The registry drops the five issues no stale
  row cites any more (#2609, #2633, #2667, #2673, #3331).
- **Fixture pins.** Six precision snapshots record the floor: `escaping_content_capture` (`handed`, `routed`),
  `kernel_functions` (`h`, `scalar_h` after `p(h)`), `loop_store_site_binding` (`lit`, `pinned`, `row`, `rows`
  after `pinned << lit` and `rows << row`), `module_function_folding` and `shellwords_folding` (a `"a" | "b"`
  String in a file without the frozen-string comment, handed to a stdlib singleton method) and
  `set_constant_folding` (`Set.new(_arr)`). Three fixtures change so that their assertions still say what they
  said: `kernel_functions.rb` probes `pp` on a local of its own, since `p(h)` floors `h`;
  `assert_negation/demo.rb` gains `# frozen_string_literal: true`, under which its `"hi"` is proven frozen; and
  `loop_store_site_binding.rb` line 331 expects `Dynamic[Integer]` where it expected `1`, the one assertion
  whose expected type moves. The alternative that keeps all of them is an argument row for `Kernel#p`, `pp` and
  the core keepers' readers, which is ADR-135 S1's table.
- **One repinned example.** `spec/rigor/inference/statement_evaluator_spec.rb`, "leaves the local's type
  unchanged for an unrecognised matcher (`eq`)": `expect(x).to eq("str")` hands `x` to a call nothing answers,
  so the `"str"` member of `x` reads `String`. The example still holds that the matcher narrows nothing: both
  members stand.

- **Which seed set the 60% line reads.** ADR-135's gate asks that at least 60% of the seeded detections after
  a rowless hand-off are kept. On slice M1's own seeds this head keeps 236 of 372 (63.4%). Re-seeded from this
  PR's classifier, which also seeds the nested hand-offs M1's prototype never logged, it keeps 231 of 415
  (55.7%). Every typo'd-key detection is kept on both (222 of 222, 220 of 220); the shortfall is element-class
  detections at the new nested sites, the loss ADR-135 accepts. The maintainer ruled on 2026-12-04 that the line
  is judged on M1's seed set, so it passes; ADR-135 § "S3's gate" records the ruling.
- **Two issues stay pinned.** The registry first dropped seven issues no stale row cited. Checked against each
  issue's own programs, five are fixed (#2609, #2633, #2667, #2673, #3331) and two are not: #2401 keeps its
  `define_method` block shape and #2494 an instance-variable argument. Each gets a stale row for what it still
  holds (`open-2401-define-method-block`, `open-2494-ivar-argument`) and stays in the registry.

## Decision

The options marked taken. Measured on the PR's head against its merge base (figures in the PR body): no
diagnostic row added or removed on `lib`, Redmine and Mastodon; `shaped_share` moves by −0.0001 on `lib`, inside
the 0.0002 slack, and no ratchet pin moves; the `sig-gen --print` output over `lib` loses one proposal
(`ScopeIndexer#record_extend_targets`, which returns a local it has handed on); every typo'd-key detection after
a rowless hand-off is kept.

## To undo

The borrow list is `escaping_hand_off?` and `core_reader?` in
`lib/rigor/inference/unmodelled_use/argument_hand_off.rb`, with `VALUE_CLASSES`, `KEEPERS` and `OBJECT_KEEPERS`
beside them; ADR-135 S1's table replaces all three. The frozen proof is `Inference::FrozenLocal`, read in
`floor_handed_local`; a `Scope` grant would replace the module and keep its value-expression grades. The
argument hand-off as a whole is the two `argument_floor` calls in `lib/rigor/inference/unmodelled_use.rb`.
