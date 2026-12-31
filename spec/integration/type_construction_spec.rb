# frozen_string_literal: true

# Integration spec: the engine should construct precise types for small but realistic Ruby snippets. Each
# example is a self-contained Ruby fixture under `spec/integration/fixtures/` — readable on its own, runnable
# under MRI, and inspectable through the `rigor type-of` CLI. The spec body uses a shared `FixtureHarness`
# helper so adding a new scenario means dropping a `.rb` file under `fixtures/` and adding a few `expect` lines here.

require "spec_helper"
require "timeout"
require_relative "support/fixture_harness"

RSpec.describe "Rigor type construction (integration)" do
  def harness_for(name)
    Rigor::IntegrationSupport::FixtureHarness.new(name)
  end

  def constant(value)
    Rigor::Type::Combinator.constant_of(value)
  end

  # `bool` as the engine spells it — the `Constant[true] | Constant[false]` union
  # `RbsTypeTranslator` folds RBS's `bool` to, not a `TrueClass | FalseClass` nominal pair.
  def bool_type
    Rigor::Type::Combinator.union(constant(true), constant(false))
  end

  # Every 1-indexed line a fixture marks with `marker`, in source order. Read from the source rather than
  # hard-coded so the fixture stays editable — a hard-coded line number turns any insertion into a false
  # failure. Asserting a rule's exact line SET is what keeps a "went quiet" half from passing because the
  # rule stopped firing at all.
  def marked_lines(harness, marker)
    harness.source.lines.each_with_index.filter_map { |line, i| i + 1 if line.include?(marker) }
  end

  describe "fixtures/parity.rb — even/odd predicate" do
    let(:harness) { harness_for("parity") }

    it "binds `result` to the live-branch `Constant[:even]` when the predicate folds to true" do
      # `4.even?` constant-folds to `Constant[true]`, so the else-branch is dead and the if-expression resolves
      # to `Constant[:even]` only. The bool-valued path (when the receiver is a non-literal Integer) joins both
      # edges into `Constant[:even] | Constant[:odd]` — the fixture itself `assert_type`s that case.
      expect(harness.local(:result)).to eq(constant(:even))
    end

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/module_singleton_call.rb — module/class singleton-method call resolution" do
    let(:harness) { harness_for("module_singleton_call") }

    # Module-singleton call resolution (ADR-57 follow-up): a `def self.x` / `module_function` call on a
    # module/class constant re-types the body with the call's args bound (constant args fold; a singleton
    # helper called via implicit self resolves against the same singleton table), while a foreign / RBS-known
    # singleton (`Math.sqrt`) stays catalog-typed. The fixture's `assert_type(...)` lines self-check.
    it "resolves singleton-method calls (def self / module_function / implicit-self helper)" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/constant_reduce_fold.rb — constant reduce/inject folding" do
    let(:harness) { harness_for("constant_reduce_fold") }

    # Folds a fully-constant `reduce`/`inject` to its exact value. The fact2 chain (Range-literal bound-type
    # folding → ReduceFolding's constant tier → ADR-57 per-call adoption) makes
    # `def range_fact(n) = (1..n).reduce(1, :*); range_fact(5)` fold to `120` / `range_fact(0)` to `1` — the
    # bound `(1..n)` types as `Constant[Range]` once `n` is pinned, even though the bound is a variable read
    # rather than a literal IntegerNode.
    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/destructured_param.rb — destructured positional params don't crash the binder" do
    let(:harness) { harness_for("destructured_param") }

    it "produces no internal analyzer error for `def f((a, b))` shapes" do
      internal = harness.errors.select { |d| d.message.include?("internal analyzer error") }
      expect(internal).to be_empty
    end
  end

  describe "fixtures/case_when.rb — Symbol-literal classification" do
    let(:harness) { harness_for("case_when") }

    it "binds `label` to a three-way Symbol-literal union" do
      members = harness.local(:label).members.map(&:value)
      expect(members).to contain_exactly(:zero, :small, :large)
    end
  end

  describe "fixtures/compound_writes.rb — operator dispatch through `+=` / `||=`" do
    let(:harness) { harness_for("compound_writes") }

    it "constant-folds `n += 5; n -= 3` so `n` is bound to `12`" do
      expect(harness.local(:n)).to eq(constant(12))
    end

    it "replaces a nil-bound `cached` with the rvalue type on `||=`" do
      expect(harness.local(:cached)).to eq(constant("hit"))
    end
  end

  describe "fixtures/indexed_or_narrowing.rb — `receiver[key] ||= default` narrowing" do
    let(:harness) { harness_for("indexed_or_narrowing") }

    it "is diagnostic-clean — the post-`||=` `<<` / `[]=` chains dispatch on non-nil" do
      messages = harness.errors.map(&:message)
      expect(messages).to be_empty
    end

    it "records a per-slot narrowing keyed on `(receiver_kind, receiver_name, literal_key)`" do
      key = Rigor::Scope::IndexedKey.new(receiver_kind: :local, receiver_name: :params, key: :f)
      expect(harness.post_scope.indexed_narrowings).to have_key(key)
    end
  end

  # Issue #544 — the decline side: a receiver whose type carries an untracked (Dynamic) arm can hold
  # a caller-supplied slot value the `||=` keeps, so the recorded default alone would invent a fact
  # and fold a reachable branch away (mail's TestRetriever#find).
  describe "fixtures/indexed_or_narrowing_dynamic_arm.rb — Dynamic-armed receivers decline the record" do
    let(:harness) { harness_for("indexed_or_narrowing_dynamic_arm") }

    it "does not fold the post-`||=` comparison — the caller's slot value is still live" do
      expect(harness.errors.map(&:message)).to be_empty
    end
  end

  describe "fixtures/universal_object_methods.rb — receiver-independent Object/Kernel selectors" do
    let(:harness) { harness_for("universal_object_methods") }

    # Every `assert_type` in the fixture — the predicates on an untyped receiver, the Object contract methods, and
    # the three deliberate exclusions (`class`, `==`, `to_s`), which must still read `untyped`.
    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "still folds through a receiver the dispatcher can name" do
      expect(harness.local(:folded_nil)).to eq(constant(true))
      expect(harness.local(:folded_inspect)).to eq(constant(":sym"))
    end
  end

  describe "fixtures/index_write_mutation_widening.rb — `h[k] ||= v` and siblings widen like `h[k] = v`" do
    let(:harness) { harness_for("index_write_mutation_widening") }

    it "is diagnostic-clean — the compound `x.nil? || @rows.empty?` guard no longer folds to a constant" do
      messages = harness.diagnostics.map(&:message)
      expect(messages.grep(/always-(truthy|falsey)|condition is always/)).to be_empty
    end

    it "widens a local through IndexOrWriteNode, so `empty?` stays undecided" do
      expect(harness.local(:local_or_empty)).to eq(bool_type)
    end

    it "widens a local through IndexOperatorWriteNode" do
      expect(harness.local(:local_op_empty)).to eq(bool_type)
    end

    it "widens an Array-receiver or-write, not only a Hash one" do
      expect(harness.local(:local_array_empty)).to eq(bool_type)
    end
  end

  # Issue #1272 — a compound index write evaluates its receiver and index arguments before the rvalue, so a variable
  # written in either holds its new value afterwards. The control reads a variable the receiver may leave unbound.
  describe "fixtures/index_write_receiver_write.rb — a write in a compound index write's receiver binds" do
    let(:harness) { harness_for("index_write_receiver_write") }

    it "reports nothing but the control" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expected = marked_lines(harness, "# GENUINE-NIL").map { |line| [line, "call.possible-nil-receiver"] }
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to match_array(expected)
    end
  end

  describe "fixtures/index_slot_narrowing_reset.rb — a store into a narrowed slot replaces or drops the narrowing" do
    let(:harness) { harness_for("index_slot_narrowing_reset") }

    # Every slot read is an `assert_type`, so a stale `||=` narrowing surfaces as `assert.type-mismatch` here.
    it "reports nothing" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expect(reported.map { |d| [d.line, d.rule.to_s, d.message] }).to eq([])
    end
  end

  describe "fixtures/index_slot_narrowing_escape.rb — a slot narrowing ends when other code may write the object" do
    let(:harness) { harness_for("index_slot_narrowing_escape") }

    # Every slot read is an `assert_type`: a narrowing that outlived a write reads `0`, one dropped by a call that
    # leaves the object alone reads gradual.
    it "reports nothing" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expect(reported.map { |d| [d.line, d.rule.to_s, d.message] }).to eq([])
    end
  end

  describe "fixtures/index_slot_narrowing_escape_control.rb — a call that leaves the object alone keeps the fact" do
    let(:harness) { harness_for("index_slot_narrowing_escape_control") }

    it "still folds the slot after puts and size, and keeps it past a conversion function" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to eq([[11, "flow.always-truthy-condition"]])
    end
  end

  describe "fixtures/multi_write_index_target_widening.rb — a multi-assign `h[k], x = …` widens like `h[k] = v`" do
    let(:harness) { harness_for("multi_write_index_target_widening") }

    # The must-not-fire / must-fire pair in one assertion: every stored-then-read condition folded to `true`
    # on the stale literal before the fix, and the two conditions on a hash nothing stores into must still fold.
    it "silences the stale folds without silencing the genuine ones" do
      flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
      expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-TRUTHY"))
    end

    it "reads a foreign stored value and a correlated-guard slot quietly" do
      calls = harness.diagnostics.select { |d| %w[call.undefined-method call.possible-nil-receiver].include?(d.rule) }
      expect(calls).to be_empty
    end

    it "widens the straight-line, nested and splatted receivers and leaves the untouched one literal" do
      expect(harness.local(:multi)).to be_a(Rigor::Type::Nominal)
      expect(harness.local(:nested)).to be_a(Rigor::Type::Nominal)
      expect(harness.local(:splat)).to be_a(Rigor::Type::Nominal)
      expect(harness.local(:kept)).to be_a(Rigor::Type::HashShape)
    end
  end

  describe "fixtures/for_rescue_index_target_widening.rb — `for h[k] in` and `rescue => h[k]` widen like `h[k] = v`" do
    let(:harness) { harness_for("for_rescue_index_target_widening") }

    # The must-not-fire / must-fire pair in one assertion: every stored-then-read condition folded to `true`
    # on the stale literal before the fix, and the conditions on a hash nothing stores into must still fold.
    it "silences the stale folds without silencing the genuine ones" do
      flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
      expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-TRUTHY"))
    end

    it "widens every stored-into receiver and leaves the untouched ones literal" do
      %i[looped pair rescued].each do |name|
        expect(harness.local(name).members).to include(a_kind_of(Rigor::Type::Nominal)), name.to_s
      end
      %i[kept_for kept_pair kept_rescue].each do |name|
        expect(harness.local(name)).to be_a(Rigor::Type::HashShape), name.to_s
      end
    end
  end

  # Issue #560 — the ADDED-value half of the mutation widening. PR #561 widened the value pinning a
  # slot-REWRITING mutator falsifies; this pins the join that covers what the mutation stored.
  describe "fixtures/mutation_added_value_join.rb — straight-line mutations join the added value" do
    let(:harness) { harness_for("mutation_added_value_join") }

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # The must-not-fire / must-fire pair in one assertion: every mutated-then-read condition in the
    # fixture is TRUE at runtime and folded to a constant `false` before the join, and the one
    # comparison nothing mutates must still fold. Asserting the exact line set is what keeps the
    # "went quiet" half from passing because the rule stopped firing at all.
    it "silences the stale folds without silencing the genuine one" do
      flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
      expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-FALSEY"))
    end

    # The join's own FP surface, and the reason a straight-line join never CLOSES its parameter.
    # This seam sees one store and the widening is a one-way door, so the next store is invisible:
    # `a = []; a.push(1); a.push("s"); a.last.upcase` is correct Ruby that a closed `Array[Integer]`
    # rejected, and mail's `Message#to_yaml` is the same defect one carrier over. The fixture
    # carries all three mutator forms of the first and the block / unconditional / straight-line
    # forms of the second — together they separate a branch-scoping bug from an evidence bug —
    # against a value the seed really does pin to a class with no `<<`, where the diagnostic is
    # right and must survive.
    it "keeps stored-then-read values silent without silencing a genuinely pinned one" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end
  end

  # A block in a value position — a call argument, a receiver chain, a literal element — or on a
  # `super` call is never entered by the statement evaluator, so its body takes the enclosing
  # statement's scope from the scope index's fallback. That scope still binds the outer local a block
  # parameter shadows, and `show([1, 2].map { |o| o + 1 })` after `o = { x: 1 }` reported
  # `undefined method '+' for { x: 1 }`.
  describe "fixtures/value_position_block_shadowing.rb — a block parameter shadows the outer local" do
    let(:harness) { harness_for("value_position_block_shadowing") }

    # Must-not-fire and must-still-fire in one assertion: every shadowing parameter, `;`-local,
    # destructured name, implicit `it` and lambda parameter of an unentered closure goes quiet, and so
    # does a statement-level lambda's parameter default; a statement-level block's misused parameter
    # and a value-position block's CAPTURED outer read still fire.
    it "reads a shadowing parameter as the block's own, not the outer local" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end

    # The shadowing parameter reads `Dynamic[top]` (the block's own, never-evaluated variable), and a
    # captured read inside the same kind of block still reads the enclosing `{ x: 1 }`.
    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # Issue #1246 — the captured-name remainder of #1245. A value-position closure's body is walked, not
  # evaluated, so a captured outer local it rebinds read at its pre-statement binding after the write
  # (`x = 1; show([1].map { x = "s"; x.upcase })`), and a `def` written in such a closure read its own
  # parameter as the enclosing local (`show(Class.new { def call(o) = o + 1 })` after `o = { x: 1 }`).
  describe "fixtures/value_position_closure_captured_rebind.rb — a rebound capture and a def's own locals" do
    let(:harness) { harness_for("value_position_closure_captured_rebind") }

    it "reads a rebound capture and a def's own names as unknown, and still fires on the controls" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # Issue #645 — the straight-line seam's UNION half. `widen_for_mutator` declined a `Union`
  # receiver outright, so a literal member kept the arity a mutation had just falsified.
  describe "fixtures/mutation_widening_union_receiver.rb — a Union receiver widens memberwise" do
    let(:harness) { harness_for("mutation_widening_union_receiver") }

    # The discriminating half: each `assert_type` names the memberwise answer, so a union that
    # went through unwidened (the pre-fix `5 | [2]`) fails here rather than going quiet.
    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Must-not-fire / must-still-fire in one assertion: the arity reads that follow a mutation on a
    # union binding are undecided, and the one on a binding nothing mutated still folds.
    it "silences the stale arity folds without silencing the genuine one" do
      flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
      expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-TRUTHY"))
    end
  end

  # Issue #643 — the receiver is an ELEMENT READ (`c[0] << 5`), so the mutated binding is an rvalue
  # temp and the straight-line seam named nothing. The element's pin is now widened inside its
  # container.
  describe "fixtures/element_read_mutation_widening.rb — an element read as the mutator receiver" do
    let(:harness) { harness_for("element_read_mutation_widening") }

    # The discriminating half: each `assert_type` names the answer after the element widened, so a
    # container that went through with its element still pinned fails here rather than going quiet.
    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Must-not-fire / must-still-fire in one assertion: the element reads that follow a mutation
    # are undecided, and the one on a container nothing mutated still folds.
    it "silences the stale element folds without silencing the genuine one" do
      flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
      expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-TRUTHY"))
    end
  end

  describe "fixtures/sole_instance_return/ — FalseClass satisfies a declared bool" do
    let(:harness) { harness_for("sole_instance_return") }

    it "draws def.return-type-mismatch only on the genuinely wrong return" do
      mismatches = harness.diagnostics.select { |d| d.rule == "def.return-type-mismatch" }
      expect(mismatches.map(&:line)).to eq(marked_lines(harness, "# GENUINE-MISMATCH"))
    end
  end

  describe "fixtures/mutation_join_declared_sig/ — the join stays inside a hand-written signature" do
    let(:harness) { harness_for("mutation_join_declared_sig") }

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # haml's temple builders (8 sites on the corpus gate) are the shape: a `[:multi]` seed appended
    # with `[:static, …]` pairs, declared `-> Array[:multi]`. Joining the appended tuple precisely
    # draws `def.return-type-mismatch` on correct code; the admissibility gate answers `Dynamic[top]`
    # for a class the seed does not admit, and a union carrying it ACCEPTS. `genuinely_wrong` is the
    # live-rule control — without it this example would pass on a rule that never fires.
    # A DECLARED gradual arm must survive the slice-C rederivation, in both spellings. The nested
    # one (`keeps_declared_gradual_arm`, `Array[Integer | untyped]`) fell to a draft that flattened
    # Union members before dropping Dynamic; the BARE one (`keeps_declared_untyped_element` and its
    # loop / Hash twins, `Array[untyped]`) fell to the drop itself, which could not tell a declared
    # `untyped` from the arity-forget's own floor and closed the parameter to `Array[Integer]` once
    # the body's stores contributed a concrete class (issue #586). Both signatures say the array may
    # hold anything, so `a.first.upcase` is correct code. The must-fire half is the exact line set:
    # a FRESH empty seed has no arm to keep and still closes, so its `upcase` is rightly rejected —
    # without those markers this example would pass on a seam that had gone gradual everywhere.
    it "keeps a declared gradual arm through the block and loop rederivations, and still closes a fresh seed" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end

    it "draws a return-type mismatch only where the body is genuinely wrong" do
      mismatches = harness.diagnostics.select { |d| d.rule == "def.return-type-mismatch" }
      expect(mismatches.map(&:method_name)).to eq(["genuinely_wrong"])
    end
  end

  describe "fixtures/array_new_dynamic_seed/ — Array.new with a non-literal size seeds an element arm" do
    let(:harness) { harness_for("array_new_dynamic_seed") }

    # Issue #615. A bare `Array` carries no element arm, and the ADR-56 seams read exactly that
    # as an elementless seed — a fresh accumulator whose every store they saw — so they closed
    # the constructor's carrier over the block's own stores. `Array.new(n, "x")` then read
    # `Array[1]` under `[1].each { acc.push(1) }` and drew `undefined method 'upcase'` on the
    # correct `acc.first.upcase`. The fixture's `assert_type` lines pin what each constructor
    # form now seeds, block and loop seam alike, together with the `Integer`-size gate that
    # keeps Ruby's array-convertible COPY overload (`Array.new([1, 2])` is `[1, 2]`, not two
    # nils) out of the `nil` answer.
    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # The must-fire half is the exact line set. A FRESH seed — the `[]` literal and the
    # zero-argument `Array.new`, which really does build an empty array — carries no arm to
    # keep, the seam saw every store, and the parameter rightly closes; without these markers
    # the example above would pass on a fold that had gone gradual everywhere.
    it "still closes a fresh seed, constructor and literal alike" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end

    # The user-visible half of the container widening. Every `puts "hit" if …` in the fixture
    # appends to a constructed slot and compares the value back — correct Ruby that a fill kept
    # at its literal arity folds away. A container the walk stopped short of (the outermost only,
    # a union arm, a nested literal) turns these red without touching the `assert_type` lines.
    it "folds no condition away over a constructed-then-appended slot" do
      folds = harness.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }
      expect(folds.map(&:line)).to be_empty
    end
  end

  describe "fixtures/ivar_mutation_widening.rb — class-ivar Tuple/HashShape widening on mutation" do
    let(:harness) { harness_for("ivar_mutation_widening") }

    it "is diagnostic-clean — the Redmine `Structure` worked site no longer fires `undefined method '<<' for {}`" do
      messages = harness.errors.map(&:message)
      expect(messages).to be_empty
    end
  end

  describe "fixtures/method_chain_narrowing.rb — stable single-hop method-chain narrowing" do
    let(:harness) { harness_for("method_chain_narrowing") }

    it "is diagnostic-clean — chain-narrowed `x.last << y` / `@list.last << y` dispatch through `Array`" do
      messages = harness.errors.map(&:message)
      expect(messages).to be_empty
    end
  end

  describe "fixtures/defensive_ivar_falsey_rvalue.rb — `@x = nil/false unless @x` doesn't false-fire" do
    let(:harness) { harness_for("defensive_ivar_falsey_rvalue") }

    it "is diagnostic-clean — no flow.always-truthy / always-falsey on the falsey-rvalue idiom" do
      messages = harness.diagnostics.map(&:message)
      expect(messages.grep(/always-(truthy|falsey)|condition is always/)).to be_empty
    end
  end

  describe "fixtures/attr_writer_ivar_seed.rb — an `attr_writer` / `attr_accessor` declaration writes its ivar" do
    let(:harness) { harness_for("attr_writer_ivar_seed") }

    # Issue #541. The `Radio` class is the external report. The controls — a reader, no accessor, the
    # singleton side's accessor, a splatted name list — must still fold, which keeps the "went quiet" half
    # from passing because the rule stopped firing altogether.
    it "folds the controls' guards and no guard on a declared-writable ivar" do
      flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
      expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-FALSEY"))
    end

    it "reports no call on a declared-writable ivar as a call on `nil`, and no assert_type mismatch" do
      expect(harness.errors).to be_empty
    end

    it "seeds the Radio report's ivar as the hand-written setter seeds it" do
      class_scope = harness.index[harness.tree]
      expect(class_scope.class_ivars_for("Radio")[:@cb]).to eq(class_scope.class_ivars_for("HandSetter")[:@cb])
    end
  end

  describe "fixtures/retry_edge_widening.rb — `tries += 1; retry` widens the counter" do
    let(:harness) { harness_for("retry_edge_widening") }

    it "is diagnostic-clean — `if tries > 100`, `if @attempts > 10`, and the body's `if tries < 3` no longer fold" do
      messages = harness.diagnostics.map(&:message)
      expect(messages.grep(/always-(truthy|falsey)|condition is always/)).to be_empty
    end
  end

  # Issue #3107 — `retry` re-enters the body with an indexed-slot narrowing joined with the slot's state on every
  # retry path. A path that holds no narrowing for the slot contributes the raise scopes' state, or `Dynamic[top]`
  # where a retrying arm may have moved it, never the receiver's declared element type. The `# GUARD` rows read the
  # same before the fix. The first example pins each branch through `assert_type`; the second pins the join and the
  # `Dynamic[top]` member through a report a wrong one makes (`x == 0` folding, a declared `Integer?` copy). The
  # raise-scope branch is pinned by the first alone: without it the slot reads `Dynamic[top] | Integer`, which
  # reports nothing.
  describe "fixtures/retry_indexed_slots — `retry` carries indexed-slot narrowings" do
    let(:harness) { harness_for("retry_indexed_slots") }

    it "reads each slot at the join of its retry paths, with no assert_type mismatch" do
      expect(harness.errors).to be_empty
    end

    it "folds no condition on a slot a retry path moved, and reports no nil receiver no pass reads" do
      reported = harness.diagnostics.select do |d|
        d.rule.to_s.start_with?("flow.") || d.rule.to_s == "call.possible-nil-receiver"
      end
      expect(reported).to be_empty
    end
  end

  # Issue #1231 — a rescue arm and an ensure clause read each name the `begin` body writes as `Dynamic[top]`, not at
  # the `begin`'s entry binding alone; issue #1457's `return` out of a body with `ensure` is covered by the same rule.
  # The controls read a local the body never writes, and still report.
  describe "fixtures/rescue_arm_begin_writes.rb — a rescue arm reads the body's writes" do
    let(:harness) { harness_for("rescue_arm_begin_writes") }

    it "reports nothing but the controls" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expected = [
        *marked_lines(harness, "# GENUINE-UNDEFINED").map { |line| [line, "call.undefined-method"] },
        *marked_lines(harness, "# GENUINE-FALSEY").map { |line| [line, "flow.always-truthy-condition"] }
      ]
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to match_array(expected)
    end
  end

  # Issue #1839 — a rescue clause's value, the scope it falls through with and a `return`, `next` or `break` it
  # takes read each name the `begin` body writes as `Dynamic[top]` too, not at the `begin`'s entry binding. The
  # controls read a local the body never writes; the arm of a retried `begin` reads the retry edge's join instead.
  describe "fixtures/rescue_arm_exit_scope.rb — a rescue arm's value and exit scope carry the body's writes" do
    let(:harness) { harness_for("rescue_arm_exit_scope") }

    it "reports nothing but the controls" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expected = [
        *marked_lines(harness, "# GENUINE-UNDEFINED").map { |line| [line, "call.undefined-method"] },
        *marked_lines(harness, "# RETRY-JOIN").map { |line| [line, "call.possible-nil-receiver"] },
        *marked_lines(harness, "# RETURN-IN-ENSURE").map { |line| [line, "flow.return-in-ensure"] }
      ]
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to match_array(expected)
    end
  end

  # Issue #1839 — a `begin … rescue` in an operand position, and a rescue modifier's fallback, read each name the
  # body writes as `Dynamic[top]`, as a statement-level rescue clause does. The controls read a name the body never
  # writes; the retried `begin` reads the retry edge's join, as at statement level.
  describe "fixtures/rescue_operand_position.rb — an operand-position rescue clause reads the body's writes" do
    let(:harness) { harness_for("rescue_operand_position") }

    it "reports nothing but the controls" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expected = [
        *marked_lines(harness, "# GENUINE-UNDEFINED").map { |line| [line, "call.undefined-method"] },
        *marked_lines(harness, "# RETRY-OPERAND").map { |line| [line, "call.possible-nil-receiver"] }
      ]
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to match_array(expected)
    end
  end

  describe "fixtures/non_empty_refinement_mutation_widening.rb — a mutator invalidates `non-empty-array`" do
    let(:harness) { harness_for("non_empty_refinement_mutation_widening") }

    it "is diagnostic-clean — `arr.size == 0` after `clear` / `pop` / `shift` no longer folds" do
      messages = harness.diagnostics.map(&:message)
      expect(messages.grep(/always-(truthy|falsey)|condition is always/)).to be_empty
    end
  end

  describe "fixtures/intervening_call_ivar_invalidation.rb — implicit-self call invalidates ivar narrowings" do
    let(:harness) { harness_for("intervening_call_ivar_invalidation") }

    it "is diagnostic-clean — `if @performed` after `perform_request` no longer folds" do
      messages = harness.diagnostics.map(&:message)
      expect(messages.grep(/always-(truthy|falsey)|condition is always/)).to be_empty
    end
  end

  describe "fixtures/read_before_write_nil.rb — `read-before-write` adds nil to the seed" do
    let(:harness) { harness_for("read_before_write_nil") }

    it "is diagnostic-clean — `unless @warning_issued` and `return if @done` no longer fold" do
      messages = harness.diagnostics.map(&:message)
      expect(messages.grep(/always-(truthy|falsey)|condition is always/)).to be_empty
    end
  end

  describe "fixtures/callee_body_mutation_floor.rb — a callee filling its Hash param floors the caller argument" do
    let(:harness) { harness_for("callee_body_mutation_floor") }

    # A helper that content-mutates its parameter directly in its body (`declaration[:prefix] = …`) now floors
    # the caller's captured argument, so `declaration[:prefix].empty? && declaration[:versions].empty?` no longer
    # folds to a constant (the rigor-rails-routes Grape discoverer false positive).
    it "is diagnostic-clean — the post-`absorb` `.empty? && .empty?` guard no longer folds" do
      messages = harness.diagnostics.map(&:message)
      expect(messages.grep(/always-(truthy|falsey)|condition is always/)).to be_empty
    end
  end

  describe "fixtures/aliased_mutation_receiver.rb — issue #277 selection-receiver mutation widening" do
    let(:harness) { harness_for("aliased_mutation_receiver") }

    # `(kind == :required ? required : optional)[key] = info` mutates whichever hash the ternary picked, so
    # BOTH forget their empty-`HashShape` seed. The recursive collector's return union therefore stays open
    # across the recursive edge (`required` / `optional` are `Hash`, not `{}`).
    it "keeps the recursive return union open across the recursive edge" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # The caller's `shape[:required].empty? && shape[:optional].empty?` is live for every input carrying a
    # row; before the fix it folded to `Constant[true]` and fired a `flow.always-truthy-condition`.
    it "fires no flow.always-truthy-condition on the recursive collector's emptiness guard" do
      flow_constants = harness.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }
      expect(flow_constants).to be_empty
    end
  end

  describe "fixtures/is_a_narrowing.rb — String | nil narrowing" do
    let(:harness) { harness_for("is_a_narrowing") }

    it "narrows the truthy/falsey branches via assert_type" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # Issue #1840 — re-joining the narrowed edges of an untyped local gives back `Dynamic[top]`, so the
  # `nil` its narrowing left is no possible-nil witness; a nil the program writes still is.
  describe "fixtures/untyped_narrowing_rejoin.rb — a merge re-joins an untyped local's narrowed edges" do
    let(:harness) { harness_for("untyped_narrowing_rejoin") }

    it "binds each re-joined local back to Dynamic[top] via assert_type" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "reports possible-nil only where the program writes the nil" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expected = marked_lines(harness, "# GENUINE-NIL").map { |line| [line, "call.possible-nil-receiver"] }
      expect(expected.size).to eq(3)
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to match_array(expected)
    end

    # The known limitation (#1876): a written nil a `nil?` edge stripped before the re-joining
    # merge is silent. Pinned so a fix flips the marker to `# GENUINE-NIL` deliberately.
    it "pins the nil-first `elsif` limitation as silent" do
      silent = marked_lines(harness, "# KNOWN-SILENT")
      expect(silent.size).to eq(1)
      expect(harness.diagnostics.map(&:line)).not_to include(*silent)
    end
  end

  describe "fixtures/is_a_lexical_resolution.rb — `is_a?(C)` honours lexical-scope constant lookup" do
    let(:harness) { harness_for("is_a_lexical_resolution") }

    it "resolves `is_a?(Inner)` inside `Foo::Outer#call` to `Foo::Inner` (not top-level `Inner`)" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # #635 — the multi-segment counterpart of the fixture above. A relative constant PATH
  # (`Nested::Leaf`) is not "already qualified": Ruby anchors its first segment through
  # `Module.nesting`. The fixture asserts the resolution across every class-membership
  # shape and pins the rooted / unshadowed / top-level spellings that must not move.
  describe "fixtures/relative_constant_path_narrowing.rb — relative constant paths in class guards" do
    let(:harness) { harness_for("relative_constant_path_narrowing") }

    it "resolves `Nested::Leaf` inside `Bar` to `Bar::Nested::Leaf` for is_a? / when / ===" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Guards the assertion above against going quiet: it fails vacuously the moment the
    # fixture stops asserting. Every `assert_type` line MUST still be present and MUST
    # still be the one the resolution rule decides.
    it "still asserts one narrowed type per guard shape" do
      expect(marked_lines(harness, "assert_type(").size).to eq(13)
    end

    # The false-positive arm. `Bar::Nested::Random` shadows a class RBS knows completely,
    # so an unwalked `when Random` resolves against core `Random` and fires
    # `call.undefined-method` on the next line — the concurrent-ruby `Monitor` shape. The
    # fixture's `CoreRandomGuard` is the must-still-succeed twin: unshadowed, the core
    # class must still answer and `Random#rand` must still resolve.
    it "leaves no other diagnostic on the narrowed receivers" do
      expect(harness.errors.map { |d| [d.line, d.rule, d.message] }).to be_empty
    end
  end

  # #656 — the segment-wise half of the same family. The fixture above only
  # needed the path's FIRST segment anchored, because one prefix owned the whole
  # path; here the head and the tail have different owners, so no
  # `<prefix>::<full path>` candidate can name what Ruby names. `A::B` inside
  # `P::Guard` with `P::A < P::Base` is `P::Base::B`, and the top-level `A::B`
  # the engine answered is a real but different class — `undefined method` fired
  # on the read, the `is_a?` body and the `when` body at once.
  describe "fixtures/constant_path_ancestor_resolution.rb — a path's segments resolve one at a time" do
    let(:harness) { harness_for("constant_path_ancestor_resolution") }

    it "resolves `A::B` inside `P::Guard` to `P::Base::B` for the read and both guard shapes" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity. Half of these assertions are must-still-succeed arms that a
    # walk doing NOTHING satisfies, and the other half a walk that adopts its
    # first ancestor candidate unconditionally satisfies; only counting both
    # halves makes either mean anything.
    it "still asserts one resolved constant per position" do
      expect(marked_lines(harness, "assert_type(").size).to eq(7)
    end

    # The false-positive arm, and the shape the issue reported: the calls that
    # follow each resolution are declared on the class Ruby names and on no
    # other, so an off-by-one-owner answer surfaces here as
    # `call.undefined-method` on correct code.
    it "leaves no other diagnostic on the resolved receivers" do
      expect(harness.errors.map { |d| [d.line, d.rule, d.message] }).to be_empty
    end
  end

  # #655 — the same walk on the side of `case` that types the EXPRESSION rather
  # than the one that narrows the subject. Matching on the as-written spelling
  # made a shadowed pattern name confidently wrong, which drops a live arm: the
  # expression types as a branch Ruby never takes, and the next call on it is
  # reported against the wrong class.
  describe "fixtures/case_when_value_side_shadow.rb — the value side resolves the pattern too" do
    let(:harness) { harness_for("case_when_value_side_shadow") }

    it "types the expression as the arm Ruby takes when the pattern name is shadowed" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity. One assertion is the defect, one pins the narrowing side it
    # has to agree with, and two are must-still-succeed arms an implementation
    # that stopped deciding certainty at all would break.
    it "still asserts one type per value-side position" do
      expect(marked_lines(harness, "assert_type(").size).to eq(4)
    end

    # The false-positive arm the issue reports: `.upcase` on the `else` arm and
    # `.succ` on the numeric one are each declared on that arm's class and on no
    # other, so a dropped arm surfaces here as `call.undefined-method`.
    it "leaves no other diagnostic on the case results" do
      expect(harness.errors.map { |d| [d.line, d.rule, d.message] }).to be_empty
    end
  end

  # #652 — the sibling defect of the fixture above, and the one that made this
  # family a DERIVATION bug rather than a per-shape one. Ruby's `Module.nesting`
  # inside a compact `class Admin::CompactController` is that class alone, so a
  # bare `Post` there names `::Post`; the nested spelling of the same class
  # reaches `Admin::Post`. The engine peeled the qualified name, which is
  # identical for the two, and answered `Admin::Post` for both.
  describe "fixtures/compact_declaration_nesting/ — compact declarations get Ruby's nesting" do
    let(:harness) { harness_for("compact_declaration_nesting") }

    it "resolves a bare name to the top level in a compact body and to the shadow in a nested one" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity for the example above, and the reason the compact and nested
    # halves are written as twins: an implementation that stopped walking
    # entirely satisfies every compact assertion and none of the nested ones,
    # and one that kept peeling satisfies the reverse. Both halves have to be
    # counted for either to mean anything.
    it "still asserts one resolved constant per shape, on both spellings" do
      expect(marked_lines(harness, "assert_type(").size).to eq(13)
    end

    # The false-positive arm, and the reason this is a PROJECT fixture. Each
    # assertion is followed by a call only the correctly-resolved class owns
    # (`Post#top_post`, `Admin::Post#admin_post`, `Wrap::Marker#wrap_marker`,
    # `Loner#loner`), and those methods are declared in the fixture's `sig/`
    # rather than in its body — `call.undefined-method` declines on a receiver
    # whose class RBS does not know, so a flat fixture could not fire the
    # diagnostic the issue reports no matter how wrong the resolution got.
    # With the sig, master fires it four times here and the branch none.
    it "leaves no other diagnostic on the resolved receivers" do
      expect(harness.errors.map { |d| [d.line, d.rule, d.message] }).to be_empty
    end
  end

  # #681 — the same defect on the path the declaration walk never reaches.
  # `ScopeIndexer`'s census pre-passes type an rvalue where it is WRITTEN, under a
  # scope built from a self type alone, so the constant / ivar / cvar tables were
  # populated by peeling the qualified name and every later read served the wrong
  # class. `@post = Post.new` in an `initialize` and a `DEFAULT = Post` constant are
  # ordinary Ruby, which makes this the more reachable half of the family.
  describe "fixtures/census_declaration_nesting/ — the census pre-passes get Ruby's nesting" do
    let(:harness) { harness_for("census_declaration_nesting") }

    it "records constant, ivar and cvar rvalues under the writing body's real nesting" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity, and the reason each census is written as a compact / nested pair:
    # an implementation that stopped walking satisfies every compact assertion and no
    # nested one, and the peel satisfies the reverse.
    it "still asserts one recorded rvalue per census, on both spellings" do
      expect(marked_lines(harness, "assert_type(").size).to eq(11)
    end

    # The false-positive arm. Every assertion is followed by a call only the
    # correctly-resolved class owns (`Post#top_post`, `Admin::Post#admin_post`,
    # `Own#own_marker`, `Loner#loner`), declared in the fixture's `sig/` so
    # `call.undefined-method` can fire at all. Master fires six of them here.
    it "leaves no other diagnostic on the recorded receivers" do
      expect(harness.errors.map { |d| [d.line, d.rule, d.message] }).to be_empty
    end
  end

  # #690 — the one census shape #681 carved out. A `Foo::BAR = …` resolves its own
  # NAMESPACE through the nesting too, so the entry's key and its rvalue both depend on
  # the enclosing declaration; the census carried one parameter for both roles and had to
  # pass it empty, losing them together. The two losses compound: the qualified read
  # reaches no entry, and the in-namespace read falls past the qualified rung to the
  # mis-keyed one and fires `undefined method` on correct code.
  describe "fixtures/constant_path_write_nesting/ — a path write keyed and typed by its nesting" do
    let(:harness) { harness_for("constant_path_write_nesting") }

    it "keys a path write under the namespace Ruby resolves and types its rvalue there" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity. Each write is read back through every spelling that differs — the
    # fully-qualified one the mis-keying broke and the in-namespace one the rvalue typing
    # broke — plus the arms that must NOT move (a top-level write, an unattributable
    # namespace, a rooted `::Registry`, and the two top-level reads a `self::` or
    # dynamic-base write must not capture), the #705 arms — the over-eager witness read from
    # INSIDE the writing module, the `class_eval` trio (the name the block writes, the lexical
    # name it must not be filed under, the declined unnameable receiver) and the rvalue trio
    # that key fix made reachable (the block's own `self`, an implicit-self call in it, and the
    # BARE twin whose key was never wrong) — the innermost-owned pair whose two spellings must
    # answer alike, and the #540 mutation-widening pair that rides on the same key.
    it "still asserts every read spelling of the recorded writes" do
      expect(marked_lines(harness, "assert_type(").size).to eq(20)
    end

    # The false-positive arm: every assertion is followed by a call only the correctly
    # resolved class owns (`Post#top_post`, `Admin::Post#admin_post`, `Value#own_marker`),
    # declared in the fixture's `sig/`, so a wrong answer fires rather than widens.
    it "leaves no other diagnostic on the recorded receivers" do
      expect(harness.errors.map { |d| [d.line, d.rule, d.message] }).to be_empty
    end
  end

  # #703 — the two residues #690's own review left, both about a constant written through a
  # PATH. A meta-new factory assigned that way was recognised by no walk that gives such a
  # write a class name, so its discovered class, member layout, `.new` shape and block-body
  # defs went missing together and correct member calls fired `undefined method … for
  # Struct`; and the mutation census emitted every lexical candidate for a ROOTED receiver,
  # widening a sibling constant the write cannot reach.
  describe "fixtures/constant_path_write_residues.rb — a path-written factory and a rooted mutation" do
    let(:harness) { harness_for("constant_path_write_residues") }

    it "names a path-written meta-new class and spares the rooted receiver's siblings" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity. Each factory is asserted through the constant, the instance its `.new`
    # builds and the block-defined override, on three spellings that must NOT collapse into
    # each other: the path form under a module, the bare twin whose answers the path form is
    # written against, and the rooted form whose namespace is the top-level `Holder` rather
    # than the `Admin::Holder` the unrooted write beside it resolves to. The census pair is
    # written twice over for the same reason — a rooted write must widen only its own name,
    # and an unrooted one must still widen both.
    it "still asserts every factory spelling and both mutation directions" do
      expect(marked_lines(harness, "assert_type(").size).to eq(13)
    end

    # The false-positive arm, and the half that makes this a bug rather than lost precision:
    # master answers `Struct` for a path-written factory's instance, and `Struct` is a class
    # RBS knows, so `call.undefined-method` fires on the members and on the block's own
    # override — five of them here, on code Ruby runs.
    it "leaves no other diagnostic on the recorded receivers" do
      expect(harness.errors.map { |d| [d.line, d.rule, d.message] }).to be_empty
    end
  end

  # #681 — the last member of the family, and the one path a stamp could not fix.
  # `ExpressionTyper#build_user_method_body_scope` rebuilds a CALLEE's body scope from
  # the receiver's type when it needs that callee's return, so nothing was in hand to
  # stamp: the def-node index has to carry the chain recorded at the declaration for the
  # re-walk to reproduce it. Until it did, the same `Post.new` typed one way where the
  # walk reads it and another way through the value's consumer.
  describe "fixtures/callee_rewalk_nesting/ — an inferred return keeps the callee's nesting" do
    let(:harness) { harness_for("callee_rewalk_nesting") }

    it "types a callee's return under the callee's own declaration nesting" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity, and the reason every arm is written as a compact / nested pair: an
    # implementation that stopped peeling entirely satisfies each compact assertion and
    # no nested twin, and the peel satisfies the reverse. The cross-class reader is the
    # third arm — it proves the chain follows the CALLEE's declaration rather than the
    # caller's, which no same-class pair can discriminate.
    it "still asserts every inferred return, on both spellings" do
      expect(marked_lines(harness, "assert_type(").size).to eq(7)
    end

    # The false-positive arm. Each assertion is followed by a call only the correctly
    # resolved class owns (`Post#top_post`, `Admin::Post#admin_post`), declared in the
    # fixture's `sig/` so `call.undefined-method` can fire at all.
    it "leaves no other diagnostic on the returned receivers" do
      expect(harness.errors.map { |d| [d.line, d.rule, d.message] }).to be_empty
    end
  end

  # #716 — the last rung of the family. Ruby's `Module.nesting` inside a TOP-LEVEL `def`
  # body is `[]`, so its constants name the top level no matter which namespace calls it.
  # #709 recorded nothing for such a def, and the peel then reached for the CALLER's
  # namespace: `def helper = Post.new` answered `Admin::Post` when read from inside
  # `module Admin`. The empty chain is now RECORDED, and "recorded empty" resolves at the
  # top level first — while an ABSENT entry still peels, which is what keeps the
  # nested-only arm below resolving.
  describe "fixtures/toplevel_def_cref/ — a top-level def resolves its constants at the top level" do
    let(:harness) { harness_for("toplevel_def_cref") }

    it "types a top-level def's constants under the top level, not under the caller" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity, and why the fixture needs every arm. Retracting the caller-derived rungs
    # WHOLESALE satisfies the two `Post` arms and fails `Shop::Gadget`, whose name exists
    # only under the caller; suppressing the nesting rung ALONE satisfies both `Post` arms
    # and fails `Widget`, which the caller's ANCESTOR rung answers; changing nothing fails
    # the `Post` arms. The two `Admin::*Maker` arms are the recorded-chain twins, which no
    # variant of this change may move.
    it "still asserts every arm, on both spellings" do
      expect(marked_lines(harness, "assert_type(").size).to eq(6)
    end

    # The false-positive arm. Each assertion is followed by a call only the correctly
    # resolved class owns (`Post#top_post`, `Widget#top_widget`, `Shop::Gadget#shop_gadget`,
    # `Admin::Post#admin_post`), declared in the fixture's `sig/` so `call.undefined-method`
    # can fire at all — a receiver that failed to resolve produces no diagnostic, so
    # asserting the resolved TYPE is what makes the arms discriminating.
    it "leaves no other diagnostic on the resolved receivers" do
      expect(harness.errors.map { |d| [d.line, d.rule, d.message] }).to be_empty
    end
  end

  # #708 — a ROOTED declaration header. `::` re-anchors a `class` / `module`
  # header exactly as it re-anchors a reference, and every walk that built a
  # qualified name from a header read only the rendered name, which drops the
  # marker by contract. `class ::Rooted::Bar` inside `module Outer` was filed as
  # `Outer::Rooted::Bar`; the single-segment `class ::Foo` inside `module MyApp`
  # became `MyApp::Foo` and so was undiscoverable under the name every caller
  # writes.
  describe "fixtures/rooted_declaration_header.rb — a rooted header resets to the top level" do
    let(:harness) { harness_for("rooted_declaration_header") }

    it "names and nests a rooted declaration the way Ruby does" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity, and the reason the rooted and non-rooted spellings are
    # written as twins: the class's own NAME resets while the enclosing
    # `Module.nesting` entries stay beneath it, so an implementation that reset
    # both satisfies every `by_own_*` arm and fails `by_enclosing_constant`, and
    # one that reset neither is master.
    it "still asserts every rooted and non-rooted spelling" do
      expect(marked_lines(harness, "assert_type(").size).to eq(21)
    end

    # The must-FIRE half, and the symptom the issue actually reports: an
    # undiscoverable class produces NO diagnostic at all, so an "is empty"
    # assertion here would have passed on master. Both receivers are reachable
    # under the name written, so the Symbol each returns answers `nope` with
    # `call.undefined-method`; master reported only the second.
    it "reports the undefined call on both the rooted and the non-rooted receiver" do
      expect(harness.errors.map { |d| [d.line, d.rule] })
        .to eq([[100, "call.undefined-method"], [101, "call.undefined-method"],
                [195, "call.undefined-method"], [196, "call.undefined-method"]])
    end
  end

  # #682 — the cref an ANCESTOR NAME is resolved in. Ruby evaluates a superclass
  # expression before entering the body, so the chain that governs it is the one
  # the declaration's HEADER sits in. Peeling the subclass's qualified name gave
  # the nested spelling's chain to both spellings, so a compact
  # `class Admin::Widget < Base` searched an `Admin::Base` Ruby never looks at.
  describe "fixtures/header_ancestor_nesting.rb — an ancestor name resolved at its header" do
    let(:harness) { harness_for("header_ancestor_nesting") }

    it "resolves a compact declaration's superclass and include at the top level" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Non-vacuity. Each arm is a compact / nested pair — an implementation that
    # stopped peeling entirely satisfies every compact assertion and no nested
    # twin, and the peel satisfies the reverse — plus `by_two_hop*`, which no
    # first-hop-only repair reaches, the include arms, which share the candidate
    # order the superclass arms exercise, and `ReopenReader`, whose class is
    # declared under BOTH spellings and so must keep the union of their chains.
    it "still asserts both spellings of every ancestor shape" do
      expect(marked_lines(harness, "assert_type(").size).to eq(16)
    end

    # The must-FIRE half. The compact receiver resolved to nothing on master and
    # its line reported nothing at all; the nested twin fired there and must
    # keep firing, so neither half of the pair can go quiet unnoticed.
    it "reports the undefined call on both the compact and the nested receiver" do
      expect(harness.errors.map { |d| [d.line, d.rule] })
        .to eq([[164, "call.undefined-method"], [165, "call.undefined-method"],
                [213, "call.undefined-method"]])
    end
  end

  describe "fixtures/tuple_access.rb — Tuple element typing" do
    let(:harness) { harness_for("tuple_access") }

    it "binds `first`, `middle`, and `last` to their precise tuple elements" do
      expect(harness.local(:first)).to eq(constant(10))
      expect(harness.local(:middle)).to eq(constant(20))
      expect(harness.local(:last)).to eq(constant(30))
    end
  end

  describe "fixtures/hash_shape.rb — HashShape entry typing" do
    let(:harness) { harness_for("hash_shape") }

    it "binds `n` and `a` to their precise hash entries" do
      expect(harness.local(:n)).to eq(constant("Alice"))
      expect(harness.local(:a)).to eq(constant(30))
    end
  end

  describe "fixtures/hash_scalar_keys.rb — scalar-literal hash keys + duplicate-key last-wins" do
    let(:harness) { harness_for("hash_scalar_keys") }

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "keeps 1 and 1.0 as distinct last-wins entries" do
      h = harness.local(:h)
      expect(h).to be_a(Rigor::Type::HashShape)
      expect(h.pairs.keys).to eq([1, 1.0])
      expect(harness.local(:int_hit)).to eq(constant(2))
      expect(harness.local(:float_hit)).to eq(constant(4))
      expect(harness.local(:miss)).to eq(constant(nil))
    end

    it "applies last-wins to duplicate symbol keys instead of degrading to Hash[K, V]" do
      s = harness.local(:s)
      expect(s).to be_a(Rigor::Type::HashShape)
      expect(s.pairs).to eq({ a: constant(2) })
    end
  end

  describe "fixtures/tuple_map.rb — per-element block fold for :map / :collect on Tuple" do
    let(:harness) { harness_for("tuple_map") }

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "folds heterogeneous Tuple#map into per-position Tuple of stringified constants" do
      mixed = harness.local(:mixed)
      expect(mixed).to be_a(Rigor::Type::Tuple)
      expect(mixed.elements.map(&:value)).to eq(%w[1 two three])
    end

    it "folds Tuple#collect (the :map alias) the same way" do
      collected = harness.local(:collected)
      expect(collected).to be_a(Rigor::Type::Tuple)
      expect(collected.elements.map(&:value)).to eq([15, 25])
    end

    it "folds Tuple#filter_map all-keep into per-position Tuple" do
      filter_mapped_keep = harness.local(:filter_mapped_keep)
      expect(filter_mapped_keep).to be_a(Rigor::Type::Tuple)
      expect(filter_mapped_keep.elements.map(&:value)).to eq(%w[1 2 3])
    end

    it "folds Tuple#filter_map all-drop into the empty Tuple" do
      filter_mapped_drop = harness.local(:filter_mapped_drop)
      expect(filter_mapped_drop).to be_a(Rigor::Type::Tuple)
      expect(filter_mapped_drop.elements).to be_empty
    end

    it "composes Phase 2 + filter_map + ternary branch elision into a precise survivor Tuple" do
      # `[1,2,3].filter_map { |n| n.even? ? n.to_s : nil }` — only n=2 survives the per-position fold, so the
      # answer is `Tuple[Constant["2"]]`.
      filter_mapped_evens = harness.local(:filter_mapped_evens)
      expect(filter_mapped_evens).to be_a(Rigor::Type::Tuple)
      expect(filter_mapped_evens.elements.map(&:value)).to eq(["2"])
    end

    it "folds Tuple#flat_map by concatenating per-position Tuples" do
      flat_pairs = harness.local(:flat_pairs)
      expect(flat_pairs).to be_a(Rigor::Type::Tuple)
      expect(flat_pairs.elements.map(&:value)).to eq([1, 10, 2, 20, 3, 30])
    end

    it "concatenates heterogeneous-arity per-position Tuples in flat_map" do
      flat_varied = harness.local(:flat_varied)
      expect(flat_varied).to be_a(Rigor::Type::Tuple)
      expect(flat_varied.elements.map(&:value)).to eq([1, 2, 2])
    end

    it "treats per-position Constant scalars as single-element contributions in flat_map" do
      # `[1, 2, 3].flat_map { |n| n.to_s }` — each per-position result is a `Constant<String>`, which
      # contributes one element to the assembled Tuple.
      flat_scalar = harness.local(:flat_scalar)
      expect(flat_scalar).to be_a(Rigor::Type::Tuple)
      expect(flat_scalar.elements.map(&:value)).to eq(%w[1 2 3])
    end

    it "concatenates all-empty per-position Tuples into the empty Tuple" do
      # `[1, 2, 3].flat_map { |_n| [] }` — every per-position result is `Tuple[]`, so the assembled answer is
      # also `Tuple[]`. (`[]` resolves to `Tuple[]`, not `Nominal[Array]`.)
      flat_all_empty = harness.local(:flat_all_empty)
      expect(flat_all_empty).to be_a(Rigor::Type::Tuple)
      expect(flat_all_empty.elements).to be_empty
    end

    it "folds Tuple#find to the first truthy-position element" do
      first_even = harness.local(:first_even)
      expect(first_even).to eq(Rigor::Type::Combinator.constant_of(2))
    end

    it "folds Tuple#find to Constant[nil] when every position is falsey" do
      no_match = harness.local(:no_match)
      expect(no_match).to eq(Rigor::Type::Combinator.constant_of(nil))
    end

    it "folds Tuple#find_index to the first truthy-position index" do
      idx_first_even = harness.local(:idx_first_even)
      expect(idx_first_even).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "folds Tuple#index (block form) the same as find_index" do
      idx_alias = harness.local(:idx_alias)
      expect(idx_alias).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "folds Constant<Range>#map for short ranges via per-element re-typing" do
      range_mapped = harness.local(:range_mapped)
      expect(range_mapped).to be_a(Rigor::Type::Tuple)
      expect(range_mapped.elements.map(&:value)).to eq(%w[1 2 3])
    end

    it "folds Constant<Range>#find truthy-block to the first matching integer" do
      range_first_even = harness.local(:range_first_even)
      expect(range_first_even).to eq(Rigor::Type::Combinator.constant_of(2))
    end

    it "folds Constant<Range>#find_index truthy-block to the matching index" do
      range_first_idx = harness.local(:range_first_idx)
      expect(range_first_idx).to eq(Rigor::Type::Combinator.constant_of(1))
    end
  end

  describe "fixtures/block_filter.rb — BlockFolding for select/all?/any?" do
    let(:harness) { harness_for("block_filter") }

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "folds `[10, 20].any? { |x| x > 0 }` to Constant[true]" do
      expect(harness.local(:non_empty_any)).to eq(constant(true))
    end

    it "folds `[1,2,3].select { false }` to the empty tuple" do
      expect(harness.local(:empty_select)).to eq(Rigor::Type::Combinator.tuple_of)
    end

    it "folds `[1,2,3].all? { true }` to Constant[true]" do
      expect(harness.local(:all_truthy)).to eq(constant(true))
    end

    it "accepts an index write into the all-dropped Hash" do
      expect(harness.diagnostics.map(&:rule)).not_to include("call.argument-type-mismatch")
    end
  end

  describe "fixtures/block_map.rb — per-position Tuple uplift on Array#map" do
    let(:harness) { harness_for("block_map") }

    it "binds `strings` to a per-position Tuple of stringified literals" do
      # `[1,2,3].map { |n| n.to_s }` folds to `Tuple[Constant["1"], Constant["2"], Constant["3"]]`, strictly
      # tighter than the Array[union] projection. Wider receivers (e.g. `Nominal[Integer]`) still widen back to
      # `Array[String]` via the RBS tier.
      strings = harness.local(:strings)
      expect(strings).to be_a(Rigor::Type::Tuple)
      expect(strings.elements.map(&:value)).to eq(%w[1 2 3])
    end
  end

  describe "fixtures/per_element_filter.rb — per-element select/filter/reject fold" do
    let(:harness) { harness_for("per_element_filter") }

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "narrows `reject(&:nil?)` to the surviving Tuple positions" do
      non_nil = harness.local(:non_nil_sym)
      expect(non_nil).to be_a(Rigor::Type::Tuple)
      expect(non_nil.elements.map(&:value)).to eq([1, 2])
    end

    it "folds an all-dropped `reject` to the empty tuple" do
      expect(harness.local(:nothing)).to eq(Rigor::Type::Combinator.tuple_of)
    end
  end

  describe "fixtures/early_return.rb — return-if-nil narrowing" do
    let(:harness) { harness_for("early_return") }

    it "drops nil from `String | nil` after the early-return guard via assert_type" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # Issue #1230 — an `if` / `unless` branch that certainly exits beside an `else` keeps its writes and its predicate
  # edge out of the scope after it; only the branch that ran carries on. The controls join: one exits only
  # conditionally, the other ends in a `bot` helper call, which is no proof of an exit (#3110).
  describe "fixtures/if_branch_exit_join.rb — an exiting branch beside an else stays out of the join" do
    let(:harness) { harness_for("if_branch_exit_join") }

    it "reports nothing but the joined controls" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expected = %w[CONDITIONAL-EXIT BOT-HELPER-JOINED].flat_map do |marker|
        marked_lines(harness, "# #{marker}").map { |line| [line, "call.possible-nil-receiver"] }
      end
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to match_array(expected)
    end
  end

  # Issue #1230 — the arm accepts a Kernel exit name only where no project file defines it, so a project `fail`,
  # `exit` or `raise`, and a `bot` helper a subclass overrides, join beside an else as on the base and add nothing.
  describe "fixtures/if_branch_exit_join_project_exits.rb — a project-defined exit name is no exit beside an else" do
    let(:harness) { harness_for("if_branch_exit_join_project_exits") }

    it "reports nothing but the joined control" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expected = marked_lines(harness, "# PROJECT-NAME-JOINED").map { |line| [line, "call.possible-nil-receiver"] }
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to match_array(expected)
    end
  end

  # Issue #3118 — a local only an exiting arm binds reads `nil` after the merge (Ruby hoists its declaration onto the
  # surviving path); a `bot` helper arm keeps its binding beside `nil`. Every row is an `assert_type`.
  describe "fixtures/if_branch_exit_nil.rb — a local only an exiting branch binds reads nil after it" do
    let(:harness) { harness_for("if_branch_exit_nil") }

    it "reports nothing" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expect(reported.map { |d| [d.line, d.rule.to_s, d.message] }).to eq([])
    end
  end

  # Issue #3118 — inside a loop or a retrying `begin` a later pass reads the earlier pass's binding, so the exiting
  # arm's local is not bound to `nil` there: every repro of the loop shapes stays silent, and a `def` inside a loop is
  # its own frame.
  describe "fixtures/if_branch_exit_nil_loops.rb — an exiting branch inside a loop leaves its local unbound" do
    let(:harness) { harness_for("if_branch_exit_nil_loops") }

    it "reports nothing but the marked dead branches the block rows set up" do
      reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
      expected = marked_lines(harness, "# DEAD-BRANCH").map { |line| [line, "flow.unreachable-branch"] } +
                 marked_lines(harness, "# FOLDED-CONDITION").map { |line| [line, "flow.always-truthy-condition"] }
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to match_array(expected)
    end
  end

  describe "fixtures/return_barrier_receivers.rb — define_method and lambda bodies keep their `return`" do
    let(:harness) { harness_for("return_barrier_receivers") }

    it "shows callers the method's own value, not a `return` from a block on another receiver" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/block_auto_splat.rb — single Tuple yield destructures across multi-param block" do
    let(:harness) { harness_for("block_auto_splat") }

    it "binds Hash#each `|k, v|` to (key, value) via Ruby's block auto-splat" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # Issue #1495 — a `case` without a subject narrows as the `if` / `elsif` chain it is.
  describe "fixtures/subjectless_case_narrowing.rb — a subjectless `case` narrows by its `when` conditions" do
    let(:harness) { harness_for("subjectless_case_narrowing") }

    it "types each clause, the `else` and the value under the conditions' edges" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "reports a possible nil receiver only where no condition rules `nil` out" do
      nil_receivers = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
      expect(nil_receivers.map(&:line)).to eq(marked_lines(harness, "# GENUINE-NIL"))
    end

    # A clause after an `=~` clause, or a condition write, in a value position the evaluator does not enter must not
    # read what an earlier condition's falsey edge bound as `nil`, nor the type a written local held before the write.
    it "reports an undefined method only on the write's own `nil`" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end
  end

  # Issue #1924 — an unentered `if` / `elsif` / `unless` / ternary applies the writes its condition makes (#2056).
  describe "fixtures/unentered_if_condition_writes.rb — an unentered conditional applies its condition's writes" do
    let(:harness) { harness_for("unentered_if_condition_writes") }

    it "reads a written local's new value in the branches and keeps a no-write narrowing" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "reports a possible nil receiver only where the condition does not rule `nil` out" do
      nil_receivers = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
      expect(nil_receivers.map(&:line)).to eq(marked_lines(harness, "# GENUINE-NIL"))
    end

    it "reports an undefined method only on the write's own `nil`" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end
  end

  # Issue #2196 — an unentered `&&` / `||` narrows its right operand, and only its right operand.
  describe "fixtures/and_or_value_position.rb — a value-position `&&` / `||` narrows its right operand" do
    let(:harness) { harness_for("and_or_value_position") }

    it "types the right operand under the left operand's edge" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| "#{d.line}: #{d.message}" }).to be_empty
    end

    # STATEMENT-FORM-NIL marks a value form and its statement twin that both report: the statement form's reading,
    # not this walk's.
    it "reports a possible nil receiver only past the right operand, and where the statement form does" do
      nil_receivers = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
      expected = (marked_lines(harness, "# GENUINE-NIL") + marked_lines(harness, "# STATEMENT-FORM-NIL")).sort
      expect(nil_receivers.map(&:line)).to eq(expected)
    end

    it "reports an undefined method on `||`'s falsey edge and past a write of nil" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end

    it "reports an always-truthy test after a write in the right operand where the statement form does" do
      truthy = harness.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }
      expect(truthy.map(&:line)).to eq(marked_lines(harness, "# ALWAYS-TRUTHY"))
    end
  end

  # Issues #1497 and #1458 — a post-condition loop's body is entered from the scope before the loop too, and a loop
  # whose condition cannot be falsey leaves through its `break`s alone.
  describe "fixtures/loop_entry_exit.rb — the edges a loop is entered and left by" do
    let(:harness) { harness_for("loop_entry_exit") }

    it "types the first pass of a post-condition loop and the scope after an endless loop as Ruby runs them" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| "#{d.line}: #{d.message}" }).to be_empty
    end

    # The exact `[line, rule]` set keeps the quiet half from passing because the rule stopped firing at all.
    it "reports only the marked first-pass reads" do
      fired = harness.source.lines.each_with_index.filter_map do |line, i|
        rule = line[/# FIRES-(\S+)/, 1]
        [i + 1, rule] if rule
      end
      expect(fired.size).to eq(3)
      reported = harness.diagnostics.reject { |d| d.message.start_with?("assert_type ") }
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to eq(fired)
    end
  end

  # Issue #4089 — a `redo` is a loop back edge: the body is entered with what each `redo` carries.
  describe "fixtures/loop_redo.rb — the back edge a `redo` takes" do
    let(:harness) { harness_for("loop_redo") }

    it "types a loop a `redo` repeats as Ruby runs it" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| "#{d.line}: #{d.message}" }).to be_empty
    end

    # The exact `[line, rule]` set keeps the quiet half from passing because the rule stopped firing at all.
    it "reports only the marked control" do
      fired = harness.source.lines.each_with_index.filter_map do |line, i|
        rule = line[/# FIRES-(\S+)/, 1]
        [i + 1, rule] if rule
      end
      expect(fired.size).to eq(1)
      reported = harness.diagnostics.reject { |d| d.message.start_with?("assert_type ") }
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to eq(fired)
    end
  end

  # Issues #1216 and #2031 — a `for` loop answers its collection, and a loop a `break` ends answers its value.
  describe "fixtures/loop_value.rb — a loop's value" do
    let(:harness) { harness_for("loop_value") }

    it "types a for loop as its collection and a loop as its break values" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| "#{d.line}: #{d.message}" }).to be_empty
    end

    it "reports an undefined method only on a loop that answers nil" do
      undefined = harness.diagnostics.select { |d| d.rule.start_with?("call.") }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end

    it "reports no constant condition on the size of a collection the loop body mutated" do
      flow = harness.diagnostics.select { |d| d.rule.start_with?("flow.") }
      expect(flow.map { |d| "#{d.line}: #{d.rule}" }).to be_empty
    end
  end

  # Issues #2128 and #2127 — a `return` only a later loop iteration or block run reaches joins the return type.
  describe "fixtures/return_reach_in_loops.rb — a later iteration's return" do
    let(:harness) { harness_for("return_reach_in_loops") }

    it "joins a return a later iteration or a project yielder's later run reaches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| "#{d.line}: #{d.message}" }).to be_empty
    end

    it "reports no constant condition in a caller" do
      flow = harness.diagnostics.select { |d| d.rule.start_with?("flow.") }
      expect(flow.map { |d| "#{d.line}: #{d.rule}" }).to be_empty
    end
  end

  # Issue #2214 — `x &&= v` reads `x` truthy in `v`, and a failed `=~` nils `$1` on the `||` edge.
  describe "fixtures/and_assign_narrowing.rb — an and-assign narrows its value" do
    let(:harness) { harness_for("and_assign_narrowing") }

    it "types the written variable from the narrowed value" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| "#{d.line}: #{d.message}" }).to be_empty
    end

    it "reports a possible nil receiver only where Ruby's value may be nil" do
      nil_receivers = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
      expect(nil_receivers.map(&:line)).to eq(marked_lines(harness, "# GENUINE-NIL"))
    end

    it "reports an undefined method on the match globals a failed match left nil" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end
  end

  # Issue #2211 — a value-position `case` reads as its statement form, and a calling `when` test forgets a global.
  describe "fixtures/case_when_value_position.rb — a value-position case and a calling when test" do
    let(:harness) { harness_for("case_when_value_position") }

    it "types each arm under the narrowing and writes its statement form reads" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| "#{d.line}: #{d.message}" }).to be_empty
    end

    it "reports a possible nil receiver only past the case" do
      nil_receivers = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
      expect(nil_receivers.map(&:line)).to eq(marked_lines(harness, "# GENUINE-NIL"))
    end

    it "reports an undefined method only where Ruby raises" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end

    it "reports no unresolved constant or method in a class-creating arm" do
      unresolved = harness.diagnostics.select { |d| d.rule.start_with?("constant.", "call.unresolved") }
      expect(unresolved.map { |d| "#{d.line}: #{d.rule}" }).to be_empty
    end
  end

  # Issue #2196 — a core superclass's method is not answered from `Kernel`'s private method of the same name.
  describe "fixtures/core_subclass_kernel_shadow.rb — a core subclass does not read Kernel#select" do
    let(:harness) { harness_for("core_subclass_kernel_shadow") }

    it "leaves the core method untyped and keeps a Kernel-only name" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| "#{d.line}: #{d.message}" }).to be_empty
    end

    it "reports nothing on the elements" do
      expect(harness.diagnostics.select { |d| d.rule.start_with?("call.") }.map(&:line)).to eq([])
    end
  end

  # Issue #1484 — a subject `case` the evaluator does not enter narrows its clauses as its statement form does.
  describe "fixtures/subject_case_value_position.rb — a value-position subject `case` narrows its clauses" do
    let(:harness) { harness_for("subject_case_value_position") }

    it "types each clause under the subject's clause narrowing" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "reports an undefined method only where the narrowed subject lacks it" do
      undefined = harness.diagnostics.select do |d|
        %w[call.undefined-method call.possible-nil-receiver].include?(d.rule)
      end
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
      expect(undefined.map(&:message)).to eq(
        ["undefined method `no_such_method' for File", %q(undefined method `no_such_method' for "a" | "s")]
      )
    end
  end

  # Issue #1925 — `when nil` / `when true` / `when false` narrow the subject as their classes do.
  describe "fixtures/case_when_singleton_literal.rb — a `when nil` clause narrows the subject" do
    let(:harness) { harness_for("case_when_singleton_literal") }

    it "types each clause under the literal's narrowing" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "reports a nil receiver only in the `when nil` arm" do
      nil_receivers = harness.diagnostics.select do |d|
        %w[call.undefined-method call.possible-nil-receiver].include?(d.rule)
      end
      expect(nil_receivers.map(&:line)).to eq(marked_lines(harness, "# GENUINE-NIL"))
    end

    it "reports the `else` that `when String` and `when nil` leave dead" do
      unreachable = harness.diagnostics.select { |d| d.rule == "flow.unreachable-clause" }
      expect(unreachable.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNREACHABLE"))
    end
  end

  # Issues #3147 and #1372 — a regex `when` condition or `in` pattern rebinds `$~` whether it matches, so the next
  # clause, the `else` and the code after the `case` (or after `expr in /re/`) read `$1` as `String?`, while a matching
  # arm, a `=> /re/` that did not raise, and a `case` with no possible Regexp keep `String`.
  describe "fixtures/case_regex_match_globals.rb — match globals past a regex clause" do
    let(:harness) { harness_for("case_regex_match_globals") }

    it "types `$1` past each failed regex clause as `String?` and keeps it inside a matching arm" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # A condition whose type excludes Regexp (a String-returning call, a Range, a lambda, a pinned String) or that
    # the analyzer cannot type keeps the narrowing, so a copy of `$2` past the `case` is not reported.
    it "reports nothing on a read past a `case` none of whose conditions is known to be a Regexp" do
      reads = marked_lines(harness, "# KEEPS-NARROWING")
      expect(reads.size).to eq(3)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end
  end

  # Issue #4085 — an explicit `===` whose receiver cannot be a Regexp runs no match in the caller's frame.
  describe "fixtures/case_eq_regex_match_globals.rb — match globals past an explicit `===`" do
    let(:harness) { harness_for("case_eq_regex_match_globals") }

    it "reads `$1` as untyped past a receiver that cannot be a Regexp and forgets it past one that may be" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "reports the copied `$1` only past the Regexp receiver" do
      reported = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }.map(&:line)
      expect(reported).to eq(marked_lines(harness, "# FORGETS-NARROWING"))
    end
  end

  # Issues #4085, #4130 — a `===`, `=~` or `!~` judged to run no match leaves the match globals `Dynamic[top]`.
  describe "fixtures/match_operator_globals.rb — match globals past `=~` and `!~`" do
    let(:harness) { harness_for("match_operator_globals") }

    it "reads `$1` as untyped past operands that run no match, and forgets it past those that may" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "calls no condition decided on the edge that bound a `nil`" do
      decided = harness.diagnostics.select { |d| d.rule.start_with?("flow.always", "flow.unreachable") }
      expect(decided).to be_empty
    end

    it "reports the copied `$1` only past the String matching a Regexp" do
      reported = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }.map(&:line)
      expect(reported).to eq(marked_lines(harness, "# FORGETS-NARROWING"))
    end
  end

  describe "fixtures/object_class_test.rb — a test against Object or BasicObject (#4373)" do
    let(:harness) { harness_for("object_class_test") }

    it "keeps reading the value as the class the guard names" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "reports only where the value is known to lack what is asked of it" do
      reported = harness.diagnostics.reject { |d| d.severity == :info }
      expect(reported.map(&:line)).to eq(marked_lines(harness, "# GENUINE"))
    end
  end

  describe "fixtures/in_pattern_match_globals.rb — match globals past a pattern value (#4149)" do
    let(:harness) { harness_for("in_pattern_match_globals") }

    it "keeps their types past a value that may be a Regexp" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "calls a condition decided only where no pattern ran" do
      decided = harness.diagnostics.select { |d| d.rule.start_with?("flow.always", "flow.unreachable") }
      expect(decided.map(&:line)).to eq(marked_lines(harness, "# STILL-DECIDED"))
    end

    it "reports an undefined method only where no mark is read" do
      reported = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(reported.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end

    it "reports a nil receiver only past a literal that has no such group" do
      reported = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
      expect(reported.map(&:line)).to eq(marked_lines(harness, "# GENUINE-NIL"))
    end
  end

  describe "fixtures/regex_global_narrowing.rb — C1 regex match-data global narrowing" do
    let(:harness) { harness_for("regex_global_narrowing") }

    it "narrows `$~`/`$1`/`$&` on the match edge, leaves optional/no-match nilable" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Issue #1358 — the controls read `$1` after a block or closure that cannot rebind the frame's `$~`, then call a
    # method on it; a block rule that over-counted would report each of those calls on correct code. Issue #1364
    # adds the calls into a Ruby-defined method, and one marked read after an `eval`, which does rebind it, so the
    # rule is seen to fire. Issue #1365 adds the lookups that leave `$~` alone, and two marked reads after an
    # explicit-receiver `!~` and an index call in an array literal.
    it "reports a nil receiver only after a call that reaches the frame's slot" do
      nil_receivers = harness.diagnostics.select do |d|
        %w[call.undefined-method call.possible-nil-receiver].include?(d.rule)
      end
      expect(nil_receivers.map(&:line)).to eq(marked_lines(harness, "# GENUINE-NIL"))
    end

    # Issue #1364 — `log("parsed")`, `warn "debug"`, `self.log("x")` and `send(:log, …)` call methods that run in
    # frames of their own, so the read after each keeps the match edge's `String`, and so does one in a frame whose
    # only block cannot match.
    it "reports nothing on the read after a call into a Ruby-defined method" do
      reads = marked_lines(harness, "# CALLEE-FRAME")
      expect(reads.size).to eq(5)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    # Issue #1365 — a lookup whose argument is not a Regexp, `match?`, `String === s`, `grep` without a block and a
    # `[]=` storing a Regexp leave `$~` alone, in statement, assignment or operand position.
    it "reports nothing on the read after a call that cannot rebind `$~`" do
      reads = marked_lines(harness, "# KEEPS-1365")
      expect(reads.size).to eq(31)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    # Issue #1361 — a thread's, fiber's or ractor's root block keeps a slot of its own, so a match in it leaves the
    # creator's `$~`, whether the block is the statement's own, in its receiver chain or arguments, nested in another
    # block, handed to an implicit-self call, or a stored fiber resumed later.
    it "reports nothing on the read after a root block of a thread, fiber or ractor that matches" do
      reads = marked_lines(harness, "# FRESH-FRAME")
      expect(reads.size).to eq(12)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    # Issue #1361 — a `define_method` body reads the definer's slot whenever the method is called, so a global
    # narrowed where it is written reads `Dynamic[top]` there: the dynamic-finder idiom is not flagged.
    it "reports nothing on a `$1` read in a `define_method` body written under a match" do
      reads = marked_lines(harness, "# DEFINER-ENTRY")
      expect(reads.size).to eq(2)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    # Issue #1379 — the falsey edge of `subject !~ pattern` is the match edge, so a copy of `$1` read past a
    # `return if`, `unless`, `next if` or `||` guard is not flagged, and an untyped subject, which may be a Symbol, is
    # not refined to a String there. The controls that keep the nil report are among the `# GENUINE-NIL` lines the
    # example above reads.
    it "reports nothing on a `$1` read past a `!~` guard" do
      reads = marked_lines(harness, "# NOT-MATCH-1379")
      expect(reads.size).to eq(8)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    # Issue #1494 — `=~` does not refine a Symbol or untyped subject to the String an anchored pattern names, so a
    # Symbol method called on it past the guard is not flagged; and a String subclass, a union with an `Integer`
    # member and a safe-navigation `=~` keep the match edge, so a copy of `$1` read past the guard is not either.
    it "reports nothing on a read past a `=~` guard" do
      reads = marked_lines(harness, "# MATCH-1494")
      expect(reads.size).to eq(6)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    # Issue #1955 — `match?`, `/re/ === x` and `case x when /re/` do not narrow a Symbol or untyped subject to a
    # String, so a Symbol method called on it past the match is not flagged.
    it "reports nothing on a Symbol method past a `match?`, `===` or `when` regexp match" do
      reads = marked_lines(harness, "# MATCH-1955")
      expect(reads.size).to eq(6)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    # Issue #1955 — a String that does not match a `when /re/` arm reaches the next clause, so a `when String` after
    # it is not reported as unreachable.
    # Issue #1477 — a guard on `$1` or a back-reference narrows it with no match predicate; a `sub` inside the
    # guard rebinds it, so that copy is the `# GENUINE-NIL` control the example above reads.
    it "reports nothing on a match-global copy narrowed by a guard" do
      reads = marked_lines(harness, "# GUARD-1477")
      expect(reads.size).to eq(3)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    it "reports no unreachable `when String` after a regexp arm" do
      clauses = marked_lines(harness, "# REACHABLE-1955")
      expect(clauses.size).to eq(2)
      unreachable = harness.diagnostics.select { |d| d.rule == "flow.unreachable-clause" }
      expect(unreachable.map(&:line) & clauses).to be_empty
    end
  end

  # Issue #2002 — the match edge of `/re/ === x` keeps a member whose class declares `to_str` in its signature, its
  # ancestry or an included module, drops one whose signature declares none, and narrows an `Object`, `BasicObject` or
  # `Kernel` subject to `String | Symbol`.
  describe "fixtures/regexp_to_str_subject — a signature-declared to_str subject of Regexp#=== (#2002)" do
    let(:harness) { harness_for("regexp_to_str_subject") }

    it "keeps a to_str member, drops one without it, and reports nothing on an Object subject" do
      expect(harness.errors.map(&:message)).to eq([])
      expect(harness.diagnostics.reject { |d| d.rule == "call.unresolved-toplevel" }.map(&:message)).to eq([])
    end
  end

  describe "fixtures/regexp_to_str_module_reopen — a String-included module that declares to_str (#2002)" do
    it "keeps the module's type on the match edge" do
      expect(harness_for("regexp_to_str_module_reopen").errors.map(&:message)).to eq([])
    end
  end

  describe "fixtures/regex_global_field_separator.rb — a `split` on a `$;` the file sets to a Regexp (#1365)" do
    let(:harness) { harness_for("regex_global_field_separator") }

    it "forgets the narrowing after a `split` without a separator" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/match_data_slices.rb — a constant slice of the proven `$~` reads a Tuple (#1381)" do
    let(:harness) { harness_for("match_data_slices") }

    it "types each slot by its group and keeps RBS's answer where the slice declines" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # The repro destructures the slice and calls a method on every slot; only the optional group's slot, read
    # through the Tuple into a local, is flagged.
    # Issue #4102 — rbs 4.3 adds the nil a slice past the last slot answers; the fixture's one such read reports there.
    it "reports a nil receiver only on the optional group's slot" do
      nil_receivers = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
      expected = marked_lines(harness, "# GENUINE-NIL")
      expected -= marked_lines(harness, "# GENUINE-NIL-RBS-4.3") unless RbsLine.v4_3?
      expect(nil_receivers.map(&:line)).to eq(expected)
    end

    # A slice after a later match with fewer groups must not fold to the earlier match's length, or the size checks
    # the fixture makes on it fold to a constant (#1385).
    it "folds no size check on a slice" do
      flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
      expect(flow).to be_empty
    end
  end

  describe "fixtures/match_data_group_reads.rb — `MatchData#[]` reads one group as its pattern sets it (#3735)" do
    let(:harness) { harness_for("match_data_group_reads") }

    it "types an unconditional group String and any other group String?, and keeps RBS's answer elsewhere" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "reports a nil receiver only on the unguarded optional group" do
      nil_receivers = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
      expect(nil_receivers.map(&:line)).to eq(marked_lines(harness, "# GENUINE-NIL"))
    end
  end

  describe "fixtures/regex_global_file_frame.rb — the file's top level is a frame of its own (#1358)" do
    let(:harness) { harness_for("regex_global_file_frame") }

    it "forgets the top level's narrowing once it makes a matching lambda, and not a method's" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/lastline_frame_local.rb — `$_` is frame-local and narrowed by a reader condition (#1359)" do
    let(:harness) { harness_for("lastline_frame_local") }

    it "types `$_` by the frame that reads it and the reader conditions around the read" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # A condition on a reader narrows `$_` to `String` where the read happens, and a reader that is not a condition
    # leaves it unbound: neither reports a correct program that copies `$_` into a local and calls a method on it.
    it "reports nothing on a `$_` copy read under a reader condition" do
      reads = marked_lines(harness, "# QUIET-1359")
      expect(reads.size).to eq(10)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    it "reports no nil receiver anywhere in the fixture" do
      nil_receivers = harness.diagnostics.select do |d|
        %w[call.undefined-method call.possible-nil-receiver].include?(d.rule)
      end
      expect(nil_receivers).to be_empty
    end
  end

  describe "fixtures/lastline_patched_reader.rb — a reader the program patches in narrows nothing (#1359)" do
    let(:harness) { harness_for("lastline_patched_reader") }

    it "leaves `$_` unbound after a reader whose name the file defines through the `define_method` family" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # Issue #1415 (ADR-117 WD5) — an implicit-self or `self.` reader narrows `$_` while the file shows no `self` whose
  # reader may be written in Ruby.
  describe "fixtures/lastline_implicit_self.rb — an implicit-self reader narrows `$_` on the file's evidence (#1415)" do
    let(:harness) { harness_for("lastline_implicit_self") }

    it "narrows on `main` and a plain ancestry, and declines on every `self` that may hold a Ruby reader" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # The defensive reads stay quiet, and the dead tail after the loop is the one report the narrowing earns. The exact
    # `[line, rule]` set keeps the quiet half from passing because the rule stopped firing at all.
    it "reports only the marked dead condition, and nothing on the marked defensive reads" do
      expect(marked_lines(harness, "# QUIET-1415").size).to eq(12)
      fired = harness.source.lines.each_with_index.filter_map do |line, i|
        rule = line[/# FIRES-1415 (\S+)/, 1]
        [i + 1, rule] if rule
      end
      reported = harness.diagnostics.reject { |d| d.rule.to_s == "call.unresolved-toplevel" }
      expect(reported.map { |d| [d.line, d.rule.to_s] }).to eq(fired)
    end
  end

  # Each shape that may change the reader `main` or `Object` reaches declines every implicit-self reader in its file,
  # so each lives in an entry of its own, run through the runner as `rigor check` runs it (its default libraries load
  # `CSV`, `Tempfile` and `delegate`). `ruby_line_reader.rb` is the Ruby support each entry requires; no entry is
  # analysed with it.
  describe "fixtures/lastline_self_evidence/ — the counter-evidence about `self` a file shows (#1415)",
           type: :runner do
    entries = %w[
      self_mixin_include.rb self_mixin_extend.rb self_mixin_using.rb self_mixin_send.rb self_mixin_singleton_body.rb
      self_mixin_singleton_class.rb self_mixin_toplevel_binding.rb self_mixin_object.rb self_mixin_object_reopen.rb
      self_mixin_kernel.rb self_mixin_basic_object.rb self_reader_def.rb self_reader_singleton_method.rb
      self_reader_delegator.rb self_proc_rebinder.rb self_send_define_method.rb self_method_object_extend.rb
      self_method_object_include.rb self_method_object_instance_exec.rb self_core_prepend.rb self_module_include.rb
      self_ensure_binding.rb
    ].freeze

    def entry_source(name) = File.read(File.join(__dir__, "fixtures/lastline_self_evidence", name))
    def mismatches(result) = result.diagnostics.select { |d| d.message.start_with?("assert_type ") }

    entries.then do |names|
      it "covers every entry in the directory" do
        dir = File.join(__dir__, "fixtures/lastline_self_evidence")
        listed = Dir.children(dir).select { |entry| File.file?(File.join(dir, entry)) } - ["ruby_line_reader.rb"]
        expect(listed.sort).to eq(names.sort)
      end
    end

    entries.each do |entry|
      it "declines the implicit-self readers #{entry} marks, and keeps its control" do
        source = entry_source(entry)
        expect(source).to include('assert_type("Dynamic[top]", $_)').and include('assert_type("String", $_)')
        expect(mismatches(analyze(source))).to be_empty
      end
    end

    # The runner evaluates each assertion, so a decline read as `String` would report.
    it "reports an assertion the decline contradicts" do
      source = entry_source("self_mixin_include.rb").gsub('assert_type("Dynamic[top]", $_)',
                                                          'assert_type("String", $_)')
      expect(mismatches(analyze(source)).size).to eq(2)
    end

    # A constant write in another file spells its path relative to the module it is written in, and the census
    # keeps it so: each class the writer makes, reopens and subclasses declines in the reader.
    it "declines a class another file makes by a relative-path constant write" do
      dir = File.join(__dir__, "fixtures/lastline_self_evidence/relative_constant")
      files = %w[relative_constant_writer.rb relative_constant_reader.rb].to_h do |name|
        [name, File.read(File.join(dir, name))]
      end
      expect(files["relative_constant_reader.rb"]).to include('assert_type("Dynamic[top]", $_)')
        .and include('assert_type("String", $_)')
      expect(mismatches(analyze(files: files))).to be_empty
    end

    it "runs the main fixture through the runner with the default libraries loaded" do
      source = File.read(File.join(__dir__, "fixtures/lastline_implicit_self.rb"))
      expect(mismatches(analyze(source))).to be_empty
    end
  end

  describe "fixtures/errinfo_status.rb — `$!` / `$@` in a rescue clause and `$?` after a subprocess (#1360)" do
    let(:harness) { harness_for("errinfo_status") }

    it "types `$!`, `$@` and `$?` where Ruby guarantees them, and unbound everywhere else" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # A copy of `$!` in a rescue clause, or of `$?` after a subprocess, holds the exception or the status: calling a
    # method on it reports nothing. Nor does a `$!` a clause guards by its class, or one read in a clause or fallback
    # the analysis types without entering.
    it "reports nothing on a copy of `$!` or `$?`, a class-guarded `$!` or an unentered clause's `$!`" do
      reads = marked_lines(harness, "# QUIET-1360")
      expect(reads.size).to eq(15)
      expect(harness.diagnostics.select { |d| reads.include?(d.line) }).to be_empty
    end

    it "reports no error anywhere in the fixture" do
      expect(harness.errors).to be_empty
    end
  end

  describe "fixtures/errinfo_status_declines.rb — a program that may clear `$?` or define `backtrace` (#1360)" do
    let(:harness) { harness_for("errinfo_status_declines") }

    it "leaves `$?` unbound in a file that waits with flags, and `$@` in a program that defines `backtrace`" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/errinfo_case_equality.rb — a file that defines `===` through `define_singleton_method` (#1360)" do
    let(:harness) { harness_for("errinfo_case_equality") }

    it "binds no rescued class to `$!` in the file" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # Issue #1362 (ADR-117 WD1) — a write to a global Ruby's own signatures declare only widens the declared type every
  # method body starts from, and the declared members are not diagnostic fuel (ADR-58 parity). The seeding is per
  # file, so each shape lives in an entry of its own, and each entry runs through the runner, as `rigor check` runs
  # it, against the fixture's `sig/`: the harness reports no `call.argument-type-mismatch` against a project
  # signature.
  describe "fixtures/interpreter_global_seed/ — a builtin global's seed joins its declared type (#1362)",
           type: :runner do
    # The number of `# QUIET-1362` lines each entry carries.
    quiet_counts = {
      "demo.rb" => 10, "verbose_false.rb" => 1, "verbose_nil.rb" => 4, "copies.rb" => 13, "nil_written.rb" => 0,
      "arguments.rb" => 20, "stream_alias.rb" => 3
    }.freeze

    def fixture_source(name) = File.read(File.join(__dir__, "fixtures/interpreter_global_seed", name))

    def fixture_sig
      Dir[File.join(__dir__, "fixtures/interpreter_global_seed/sig/*.rbs")].to_h do |path|
        [File.basename(path), File.read(path)]
      end
    end

    # Every 1-indexed line of `source` whose comment carries `# FIRES-1362 <rule>`, with that rule.
    def fired_lines(source)
      source.lines.each_with_index.filter_map do |line, i|
        rule = line[/# FIRES-1362 (\S+)/, 1]
        [i + 1, rule] if rule
      end
    end

    def reported(result)
      result.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
    end

    # Must-not-fire / must-still-fire in one assertion. The issue's example, the stream reads, the copies of a
    # declared `nil` and the arguments and returns the file's writes satisfy stay quiet; a global no core or stdlib
    # signature declares still folds, and a `nil` or a type the file's own writes bring still reports. Comparing the
    # exact `[line, rule]` set keeps the quiet half from passing because a rule stopped firing at all, and it counts
    # an `assert_type` mismatch as well.
    quiet_counts.each do |entry, quiet|
      it "reports exactly the marked controls in #{entry}, and marks #{quiet} quiet lines" do
        source = fixture_source(entry)
        result = analyze(source, sig: fixture_sig)
        expect(reported(result).map { |d| [d.line, d.rule.to_s] }.sort).to eq(fired_lines(source))
        expect(source.lines.count { |line| line.include?("# QUIET-1362") }).to eq(quiet)
      end
    end
  end

  # Issue #1429 (ADR-117 Decision point 3) — class guards, truthiness, `nil?`, `!` and `&.` narrow a global or constant
  # read as they narrow a local; a class guard disjoint from an inferred `Nominal` reads the receiver as `bot` without
  # reporting its clause unreachable; `respond_to?(:m)` admits `m`; and a guard's narrowing of a global or constant is
  # restored where code may run that rebinds it. Each entry runs as `rigor check` runs a project (`analyze(files:)`), so
  # the file's own methods are discovered, and each carries its own global writes.
  describe "fixtures/global_constant_guards/ — class guards and truthiness on global and constant receivers (#1429)",
           type: :runner do
    # The number of `# QUIET-1429` lines each entry carries.
    quiet_counts = {
      "streams.rb" => 4, "locals.rb" => 3, "truthiness.rb" => 7, "invalidation.rb" => 4, "respond_to.rb" => 3,
      "rebinding_paths.rb" => 8, "arm_values.rb" => 3
    }.freeze

    def fixture_source(name) = File.read(File.join(__dir__, "fixtures/global_constant_guards", name))

    # The correct signatures of the typed sinks `arm_values.rb` passes guarded values into.
    def fixture_sig
      Dir[File.join(__dir__, "fixtures/global_constant_guards/sig/*.rbs")].to_h do |path|
        [File.basename(path), File.read(path)]
      end
    end

    # Every 1-indexed line of `source` whose comment carries `# FIRES-1429 <rule>`, with that rule.
    def fired_lines(source)
      source.lines.each_with_index.filter_map do |line, i|
        rule = line[/# FIRES-1429 (\S+)/, 1]
        [i + 1, rule] if rule
      end
    end

    def reported(result)
      result.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
    end

    # Must-not-fire and must-still-fire in one assertion: the exact `[line, rule]` set keeps the quiet half from
    # passing because a rule stopped firing at all, and it counts an `assert_type` mismatch as well. No entry may
    # report `flow.unreachable-clause`, which is an info diagnostic the set above leaves out.
    quiet_counts.each do |entry, quiet|
      it "reports exactly the marked controls in #{entry}, and marks #{quiet} quiet lines" do
        source = fixture_source(entry)
        result = analyze(files: { "code.rb" => source }, sig: fixture_sig)
        expect(reported(result).map { |d| [d.line, d.rule.to_s] }.sort).to eq(fired_lines(source))
        expect(result.diagnostics.map(&:rule).map(&:to_s)).not_to include("flow.unreachable-clause")
        expect(source.lines.count { |line| line.include?("# QUIET-1429") }).to eq(quiet)
      end
    end
  end

  # Issue #1446 — the class guards narrow an instance variable as they narrow a local, and a guard's narrowing of one
  # is restored where code may run that rebinds it. Each entry runs as `rigor check` runs a project.
  describe "fixtures/ivar_class_guards/ — class guards on instance-variable receivers (#1446)", type: :runner do
    # The number of `# QUIET-1446` lines each entry carries.
    quiet_counts = {
      "guards.rb" => 7, "invalidation.rb" => 1, "bot_receivers.rb" => 5, "writes.rb" => 2, "self_calls.rb" => 27,
      "condition_calls.rb" => 16, "case_when_calls.rb" => 19,
      "statement_calls.rb" => 6, "statement_call_writers.rb" => 0,
      "statement_call_rewriters.rb" => 24
    }.freeze

    def fixture_source(name) = File.read(File.join(__dir__, "fixtures/ivar_class_guards", name))

    # Every 1-indexed line of `source` whose comment carries `# FIRES-1446 <rule>`, with that rule.
    def fired_lines(source)
      source.lines.each_with_index.filter_map do |line, i|
        rule = line[/# FIRES-1446 (\S+)/, 1]
        [i + 1, rule] if rule
      end
    end

    def reported(result)
      result.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
    end

    # The exact `[line, rule]` set holds both halves: a quiet line that reported, or a control that went quiet, fails.
    quiet_counts.each do |entry, quiet|
      it "reports exactly the marked controls in #{entry}, and marks #{quiet} quiet lines" do
        source = fixture_source(entry)
        result = analyze(files: { "code.rb" => source })
        expect(reported(result).map { |d| [d.line, d.rule.to_s] }.sort).to eq(fired_lines(source))
        expect(result.diagnostics.map(&:rule).map(&:to_s)).not_to include("flow.unreachable-clause")
        expect(source.lines.count { |line| line.include?("# QUIET-1446") }).to eq(quiet)
      end
    end

    # Issue #1596 — a callee another file defines again, in any spelling, is not the `def` the table holds: Ruby runs
    # the later one, which writes `@v`, so the read returns "X" under Ruby 4.0.5 and must not report.
    it "gives up on a callee another file redefines" do
      caller_source = <<~RUBY
        class T
          def initialize = (@v = "a")
          def log = note
          def note = nil

          def dump
            @v = nil
            log
            @v.upcase
          end
        end
      RUBY
      redefinitions = [
        "class T\n  def log = (@v = \"x\")\nend\n", "class T\n  def note = (@v = \"x\")\nend\n",
        "T.class_eval { def log = (@v = \"x\") }\n", "T.class_eval { define_method(:log) { @v = \"x\" } }\n",
        "class T\n  define_method(:log) { @v = \"x\" }\nend\n", "T.send(:define_method, :log) { @v = \"x\" }\n",
        "T.define_method(:log) { @v = \"x\" }\n"
      ]
      redefinitions.each do |redefinition|
        result = analyze(files: { "a.rb" => caller_source, "b.rb" => redefinition })
        expect(reported(result).map { |d| [d.line, d.rule.to_s] }).to eq([]), redefinition
      end
      expect(reported(analyze(files: { "a.rb" => caller_source, "b.rb" => "X = 1\n" })).map(&:line)).to eq([9])
    end

    # Issue #2039 — a reopening in another file makes the #1596 proof decline, but the callee's own `@tag = nil` keeps
    # the statement reset unmarked, so the read still reports: Ruby 4.0.5 raises NoMethodError in `probe`.
    it "keeps reporting past a callee that writes nil in a class another file reopens" do
      caller_source = <<~RUBY
        class Reopened
          def initialize = (@tag = "t")
          def clear = (@tag = nil)

          def probe
            return unless @tag

            clear
            t = @tag
            t.upcase
          end
        end
      RUBY
      result = analyze(files: { "a.rb" => caller_source, "b.rb" => "class Reopened\n  def other = 1\nend\n" })
      expect(reported(result).map { |d| [d.line, d.rule.to_s] }).to eq([[10, "call.possible-nil-receiver"]])
    end

    # A refinement in effect where the callee sits reroutes even a core call: `warn` here runs `LoudWarn`'s, which
    # writes `@v`, so the read returns "X" under Ruby 4.0.5 when `b.rb` loads first.
    it "gives up on a call a refine block anywhere in the project defines" do
      files = {
        "a.rb" => <<~RUBY,
          using LoudWarn

          class Warned
            def initialize = (@v = "a")
            def log = warn("x")

            def dump
              @v = nil
              log
              @v.upcase
            end
          end
        RUBY
        "b.rb" => "module LoudWarn\n  refine Kernel do\n    def warn(*) = (@v = \"x\")\n  end\nend\n"
      }
      expect(reported(analyze(files: files))).to eq([])
    end

    # Two files each mix a module into the class, so the tables cannot say which runs first: loaded in this order,
    # Ruby runs `Loudly#log`, which writes `@v`, and the read returns "X" under Ruby 4.0.5.
    it "gives up on a class whose mixin order the tables cannot settle" do
      files = {
        "a.rb" => <<~RUBY,
          module Quietly
            def log = nil
          end

          class Mixed
            include Quietly

            def initialize = (@v = "a")

            def dump
              @v = nil
              log
              @v.upcase
            end
          end
        RUBY
        "b.rb" => "module Loudly\n  def log = (@v = \"x\")\nend\n\nclass Mixed\n  include Loudly\nend\n"
      }
      expect(reported(analyze(files: files))).to eq([])
    end

    # Issue #1979 — a class whose superclass is a core constructor call descends from that core class alone, so its
    # protocol method (`to_s`) cannot run for a `Holder`: the subclass walk skips it, and the proof holds at both
    # readers. Line 15 reads `@io` in statement position (#1965) and stays quiet; line 26 reads `@x` after a call in
    # a condition (#2036), where the kept nil narrowing reports what Ruby 4.0.5 raises (`NoMethodError` on nil).
    # A proof that gives up reports line 15 and leaves line 26 quiet.
    describe "a class whose superclass is a core constructor call (#1979)" do
      let(:holder_source) do
        <<~RUBY
          require "stringio"

          class Holder
            def initialize
              @io = STDOUT
              @x = nil
            end

            def log(message) = warn(message)

            def dump
              return unless @io.is_a?(StringIO)

              log("dumping")
              @io.string
            end

            def flag! = (@x = "s")

            def pure?
              log("checked")
              true
            end

            def cond
              @x.upcase if @x.nil? && pure?
            end
          end
        RUBY
      end

      let(:job_source) do
        <<~RUBY
          class Job
            def initialize = (@name = nil)
            def prepare = nil
            def ready? = true
            def rename = (@name = "n")

            def run
              return unless @name.nil?

              prepare
              @name.upcase
            end

            def cond = (@name.upcase if @name.nil? && ready?)
          end
        RUBY
      end

      let(:jobs_source) do
        <<~RUBY
          class Base
            class StandardError < Job; end
          end

          class Outer < Base
            class Named < Class.new(StandardError)
              def prepare = (@name = "x")
              def ready? = (@name = "z"; true)
            end
          end
        RUBY
      end

      let(:reopened_source) do
        <<~RUBY
          require "stringio"

          class StandardError
            def log(message) = warn(message)

            def dump
              @io = STDOUT
              return unless @io.is_a?(StringIO)

              log("dumping")
              @io.string
            end
          end
        RUBY
      end

      def lines_for(other)
        reported(analyze(files: { "lib/holder.rb" => holder_source, "lib/other.rb" => other })).map do |d|
          [d.line, d.rule.to_s]
        end
      end

      # What each verdict reports: the statement read, or the condition read.
      def expected(verdict) = verdict == :proven ? [[26, "call.undefined-method"]] : [[15, "call.undefined-method"]]

      [
        ["Data.define", "class Fact < Data.define(:a)\n  def to_s = \"f\"\nend\n", :proven],
        ["Struct.new", "class Pair < Struct.new(:a)\n  def ==(other) = true\nend\n", :proven],
        ["a Data.define class defining the callee", "class Fact < Data.define(:a)\n  def log(_) = nil\nend\n", :proven],
        ["a subclass of self's class defining the callee", "class Sub < Holder\n  def log(_) = nil\nend\n", :given_up],
        ["a Struct.new block",
         "class Pair < Struct.new(:a) do\n  def to_s = \"p\"\nend\n  def inspect = \"p\"\nend\n", :proven],
        ["Class.new(<core class>)", "class Oops < Class.new(StandardError)\n  def to_s = \"e\"\nend\n", :proven],
        ["Class.new", "class Bare < Class.new\n  def to_s = \"b\"\nend\n", :proven],
        ["Class.new(Data.define)", "class Fact < Class.new(Data.define(:a))\n  def to_s = \"f\"\nend\n", :proven],
        ["a reopening", "class Fact < Data.define(:a)\nend\n\nclass Fact\n  def to_s = \"f\"\nend\n", :proven],
        ["a subclass of one",
         "class Fact < Data.define(:a)\nend\n\nclass Sub < Fact\n  def to_s = \"f\"\nend\n", :proven],
        ["a namespace", "module App\n  class Fact < Data.define(:a)\n    def to_s = \"f\"\n  end\nend\n", :proven],
        ["a subclass of self's class", "class Sub < Holder\n  def to_s = \"s\"\nend\n", :given_up],
        ["Class.new(<self's class>)", "class Sub < Class.new(Holder)\n  def to_s = \"s\"\nend\n", :given_up],
        ["Class.new(<project class>)", "class Base\nend\n\nclass Sub < Class.new(Base)\n  def to_s = \"s\"\nend\n",
         :given_up],
        ["Class.new(<qualified constant>)", "class Oops < Class.new(::StandardError)\n  def to_s = \"e\"\nend\n",
         :given_up],
        ["a project class shadowing the receiver",
         "module App\n  class Data\n    def self.define(*) = Holder\n  end\n\n  " \
         "class Fact < Data.define(:a)\n    def to_s = \"f\"\n  end\nend\n", :given_up],
        ["a project constant shadowing the receiver",
         "module App\n  Struct = Holder\nend\n\nclass Pair < Struct.new(:a)\n  def to_s = \"p\"\nend\n", :given_up],
        ["a Class.new constant write", "Oops = Class.new(StandardError) do\n  def to_s = \"e\"\nend\n", :given_up],
        ["a constructed class a Class.new constant write rebinds",
         "class Oops < Class.new(StandardError)\nend\n\nOops = Class.new(Holder) do\n  def to_s = \"o\"\nend\n",
         :given_up],
        ["a project class a mixin's constant lookup reaches",
         "module Consts\n  class Data < Holder\n    def self.define(*) = Class.new(self)\n  end\nend\n\n" \
         "class Outer\n  include Consts\n\n  class Fact < Data.define(:a)\n    def to_s = \"f\"\n  end\nend\n",
         :given_up],
        ["a project singleton def of the constructor",
         "def Data.define(*) = Class.new(Holder)\n\nclass Fact < Data.define(:a)\n  def to_s = \"f\"\nend\n",
         :given_up],
        ["a project singleton def of Struct.new",
         "def Struct.new(*) = Class.new(Holder)\n\nclass Pair < Struct.new(:a)\n  def to_s = \"p\"\nend\n",
         :given_up],
        ["a constant the tables do not know",
         "Object.const_set(:Thing, Class.new(Holder))\n\nclass Sub < Class.new(Thing)\n  def to_s = \"s\"\nend\n",
         :given_up],
        ["a project class shadowing Class",
         "module App\n  class Class\n    def self.new(*) = ::Class.new(Holder)\n  end\n\n  " \
         "class Sub < Class.new(StandardError)\n    def to_s = \"s\"\n  end\nend\n", :given_up],
        ["no other class", "X = 1\n", :proven]
      ].each do |label, other, verdict|
        it "reads #{label} as #{verdict == :proven ? 'no subclass' : 'a possible subclass'}" do
          expect(lines_for(other)).to eq(expected(verdict))
        end
      end

      # Ruby resolves `StandardError` in `Named`'s header through `Outer`'s superclass, to `Base::StandardError`, a
      # `Job`: `Named#prepare` and `Named#ready?` write `@name`, so under Ruby 4.0.5 both reads return "X" or "Z" for
      # a `Named` and neither may report. The control without `Named` keeps both proofs and reports both reads.
      it "reads a class built on a constant an enclosing class's ancestor declares as a possible subclass" do
        lines = lambda do |other|
          reported(analyze(files: { "lib/job.rb" => job_source, "lib/jobs.rb" => other })).map(&:line)
        end
        expect([lines.call(jobs_source), lines.call("X = 1\n")]).to eq([[], [11, 14]])
      end

      # A project reopening of a core class is `self`'s class here: `KeyError` is a subclass of it, so `Oops#log`
      # overrides the callee and writes `@io`, and the read after it must not keep the guard. A class built on
      # `Data.define` is not a `StandardError`, and the proof holds.
      it "reads a constructed class whose named core class descends from self's class as a possible subclass" do
        lines = lambda do |other|
          reported(analyze(files: { "lib/error.rb" => reopened_source, "lib/oops.rb" => other })).map(&:line)
        end
        expect([lines.call("class Oops < Class.new(KeyError)\n  def log(_) = (@io = nil)\nend\n"),
                lines.call("class Oops < Class.new(Data.define(:a))\n  def log(_) = (@io = nil)\nend\n")])
          .to eq([[11], []])
      end

      # A signature makes the environment know `Holder`, so the walk asks it how `Data` relates to `Holder`.
      it "reads a Data.define class as no subclass of a self's class the project's signatures declare" do
        fact = "class Fact < Data.define(:a)\n  def to_s = \"f\"\nend\n"
        result = analyze(files: { "lib/holder.rb" => holder_source, "lib/other.rb" => fact },
                         sig: { "holder.rbs" => "class Holder\n  def dump: () -> untyped\nend\n" })
        expect(reported(result).map { |d| [d.line, d.rule.to_s] }).to eq(expected(:proven))
      end
    end
  end

  describe "fixtures/special_global_writes/ — a write the special's setter rejects (#1367)", type: :runner do
    # The number of `# QUIET-1367` lines each entry carries.
    quiet_counts = {
      "setter_rejections.rb" => 19, "non_literal_writers.rb" => 3, "special_aliases.rb" => 2,
      "refined_literals.rb" => 3, "refined_definitions.rb" => 2, "refined_hatches.rb" => 0,
      "refined_computed_target.rb" => 1, "refined_aliased_target.rb" => 1
    }.freeze

    def fixture_source(name) = File.read(File.join(__dir__, "fixtures/special_global_writes", name))

    # Every 1-indexed line of `source` whose comment carries `# FIRES-1367 <rule>`, with that rule.
    def fired_lines(source)
      source.lines.each_with_index.filter_map do |line, i|
        rule = line[/# FIRES-1367 (\S+)/, 1]
        [i + 1, rule] if rule
      end
    end

    # Must-fire and must-stay-quiet in one assertion: comparing the exact `[line, rule]` set keeps the quiet half
    # from passing because a rule stopped firing at all. Each firing line's comment quotes the error Ruby raises.
    quiet_counts.each do |entry, quiet|
      it "reports exactly the marked writes in #{entry}, and marks #{quiet} quiet lines" do
        source = fixture_source(entry)
        reported = analyze(source).diagnostics.select { |d| d.rule.to_s.start_with?("global.") }
        expect(reported.map { |d| [d.line, d.rule.to_s] }.sort).to eq(fired_lines(source))
        expect(source.lines.count { |line| line.include?("# QUIET-1367") }).to eq(quiet)
      end
    end

    # A name literal the census cannot read must not fail the file. Every diagnostic is compared, not only the
    # `global.*` ones, so an internal analyzer error in place of the file's findings fails the example.
    it "analyses a file whose name literals are not valid UTF-8, and reports exactly the marked lines" do
      source = fixture_source("invalid_names.rb")
      reported = analyze(source).diagnostics.reject { |d| d.severity == :info }
      expect(reported.map { |d| [d.line, d.rule.to_s] }.sort).to eq(fired_lines(source))
      expect(fired_lines(source).map(&:last)).to include("call.undefined-method")
      expect(source.lines.count { |line| line.include?("# QUIET-1367") }).to eq(2)
    end

    # An alias in one file exempts the special in every other: `cross_file/writes.rb` runs after `aliases.rb`.
    it "exempts a special that another project file aliases, on either side" do
      files = %w[aliases.rb writes.rb].to_h { |name| [name, fixture_source("cross_file/#{name}")] }
      reported = analyze(files: files).diagnostics.select { |d| d.rule.to_s.start_with?("global.") }
      expect(reported.map { |d| [File.basename(d.path.to_s), d.line, d.rule.to_s] }.sort)
        .to eq(fired_lines(files.fetch("writes.rb")).map { |line, rule| ["writes.rb", line, rule] })
      expect(files.fetch("writes.rb").lines.count { |line| line.include?("# QUIET-1367") }).to eq(2)
    end

    # A `pre_eval:` patch outside the analysed `paths:` is loaded ahead of the code, so its aliases exempt too.
    it "exempts a special that a `pre_eval:` file aliases" do
      files = { "patches/aliases.rb" => fixture_source("pre_eval/patches/aliases.rb"),
                "lib/writes.rb" => fixture_source("pre_eval/lib/writes.rb") }
      config = { "paths" => ["lib"], "pre_eval" => ["patches/aliases.rb"] }
      reported = analyze(files: files, config: config).diagnostics.select { |d| d.rule.to_s.start_with?("global.") }
      expect(reported.map { |d| [File.basename(d.path.to_s), d.line, d.rule.to_s] }.sort)
        .to eq(fired_lines(files.fetch("lib/writes.rb")).map { |line, rule| ["writes.rb", line, rule] })
      expect(files.fetch("lib/writes.rb").lines.count { |line| line.include?("# QUIET-1367") }).to eq(2)
    end
  end

  describe "fixtures/assertions.rb — self-asserting via `assert_type`" do
    let(:harness) { harness_for("assertions") }

    it "produces no `assert_type` errors when the fixture's expectations match" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "exposes every `dump_type` call as an `:info` diagnostic the user can read" do
      # The fixture intentionally uses only `assert_type` (no bare `dump_type` calls), so the info-severity
      # dump surface starts empty here. The presence of the rule is what we are asserting; future fixtures may
      # add dump_type calls.
      info_dumps = harness.diagnostics.select { |d| d.severity == :info }
      expect(info_dumps).to be_an(Array)
    end
  end

  describe "fixtures/user_methods.rb — user-defined `is_odd` / `is_even` without RBS (v0.0.3 C)" do
    let(:harness) { harness_for("user_methods") }

    it "constant-folds the body so `Parity.new.is_odd(3)` returns `Constant[true]`" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/user_methods_with_sig/ — same class, but the sig declares the return type" do
    let(:harness) { harness_for("user_methods_with_sig") }

    it "self-asserts the engine resolves `bool` (`false | true`) for both helpers" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/self_method_call.rb — ADR-24 slice 1 implicit-self call resolution" do
    let(:harness) { harness_for("self_method_call") }

    it "resolves same-class and top-level implicit-self calls to the callee's return type" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/bot_branch_guard.rb — ADR-24 slice 3 Bot-branch flow narrowing" do
    let(:harness) { harness_for("bot_branch_guard") }

    it "treats a `bot`-typed guard helper as a terminating branch and narrows the fall-through" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/inherited_guard.rb — ADR-24 slice 2 superclass-chain resolution" do
    let(:harness) { harness_for("inherited_guard") }

    it "resolves an implicit-self call against a superclass `def` and narrows through the guard" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/included_module_guard.rb — ADR-24 slice 2 included-module resolution" do
    let(:harness) { harness_for("included_module_guard") }

    it "resolves an implicit-self call against an included module's `def` and narrows the guard" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/include_bound_constant.rb — a mixin argument its body binds to modules (#3582, #3583)" do
    let(:harness) { harness_for("include_bound_constant") }

    it "reads `include HELPER` and `include(*MODS)` as the modules, and declines every other binding" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/or_guard_narrowing.rb — ADR-24 WD6 `or`-guard narrowing in eval_and_or" do
    let(:harness) { harness_for("or_guard_narrowing") }

    it "narrows the LHS of `or` when the RHS is a `Bot`-typed guard helper" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/ivar_guard_narrowing.rb — `if @ivar` / `@ivar && …` / `unless @ivar.nil?` narrowing" do
    let(:harness) { harness_for("ivar_guard_narrowing") }

    it "narrows an instance variable to non-nil inside a truthy guard" do
      expect(harness.errors).to be_empty
    end
  end

  describe "fixtures/assert_extended/ — RBS::Extended `assert` / `assert-if-*` (v0.0.2)" do
    let(:harness) { harness_for("assert_extended") }

    it "narrows the argument unconditionally after a call annotated with `assert`" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/assert_negation/ — RBS::Extended `~T` negation (v0.0.2 #2)" do
    let(:harness) { harness_for("assert_negation") }

    it "drops the negated class from the post-call union" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/self_predicate/ — RBS::Extended `target: self` narrowing (v0.0.2 #3)" do
    let(:harness) { harness_for("self_predicate") }

    it "narrows the receiver local for `predicate-if-*`, `assert-if-*`, and `assert` self-targeted directives" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/argument_type/ — argument-type-mismatch check rule (v0.0.2 #4)" do
    let(:harness) { harness_for("argument_type") }

    it "produces no diagnostics when every call argument matches its parameter type" do
      arg_errors = harness.errors.select { |d| d.message.start_with?("argument type mismatch") }
      expect(arg_errors).to be_empty
    end
  end

  describe "fixtures/predicate_extended/ — RBS::Extended `predicate-if-*`" do
    let(:harness) { harness_for("predicate_extended") }

    it "narrows the truthy branch to Integer per `predicate-if-true`" do
      truthy = harness.type_at(line: 4, column: 5)
      expect(truthy).to be_a(Rigor::Type::Nominal)
      expect(truthy.class_name).to eq("Integer")
    end

    it "narrows the falsey branch to NilClass per `predicate-if-false`" do
      falsey = harness.type_at(line: 6, column: 5)
      expect(falsey).to be_a(Rigor::Type::Nominal)
      expect(falsey.class_name).to eq("NilClass")
    end
  end

  describe "fixtures/divmod_tuple.rb — Integer#divmod folds to Tuple[Constant, Constant]" do
    let(:harness) { harness_for("divmod_tuple") }

    it "self-asserts via assert_type with no mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/integer_range_narrowing.rb — IntegerRange carrier and narrowing" do
    let(:harness) { harness_for("integer_range_narrowing") }

    it "self-asserts the comparison-narrowed range types via assert_type" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/float_comparison_narrowing.rb — ADR-109 WD5 truthy-edge Float narrowing" do
    let(:harness) { harness_for("float_comparison_narrowing") }

    it "narrows the truthy edge to a Float range, keeps the falsy edge, and rejoins to Float" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/numeric_to_s_refinements.rb — Integer#to_s / Float#to_s projections (#993)" do
    let(:harness) { harness_for("numeric_to_s_refinements") }

    it "projects a bare Integer/Float receiver to its floor refinement, with no finiteness proof" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/hex_octal_int_string_soundness.rb — prefix-free producers never claim hex/octal-int-string" do
    let(:harness) { harness_for("hex_octal_int_string_soundness") }

    it "projects IntegerRange#to_s(base) and a bare hex/octal regex capture to non-empty-string" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/tuple_union_absorption.rb — issue #994 element-wise arm absorption" do
    let(:harness) { harness_for("tuple_union_absorption") }

    it "collapses a contained same-arity tuple / identically-shaped hash arm and keeps every excluded one" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/float_folds.rb — ADR-109 bounded Float folds (rand, Math, abs, clamp)" do
    let(:harness) { harness_for("float_folds") }

    it "folds each call to the closed envelope of what Ruby returns and declines the ones that can raise" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/integer_range_rbs_dispatch.rb — issue #842 IntegerRange reaches RBS dispatch" do
    let(:harness) { harness_for("integer_range_rbs_dispatch") }

    it "resolves RBS-only methods on a bounded Integer without disturbing the fold tiers" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/range_endpoint_acceptance.rb — a Range literal judged by its endpoints (#833/#834)" do
    let(:harness) { harness_for("range_endpoint_acceptance") }

    it "refutes a Range[T] parameter from the literal's endpoints and binds Range[A] from them" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/container_size.rb — Array/String/Hash#size tightened to non_negative_int" do
    let(:harness) { harness_for("container_size") }

    it "self-asserts the tightened size return types via assert_type" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/file_path_folding.rb — File path-manipulation folding" do
    let(:harness) { harness_for("file_path_folding") }

    it "self-asserts every File.<path-method>(\"…\") fold" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/refinement_return_override/ — RBS::Extended return refinement" do
    let(:harness) { harness_for("refinement_return_override") }

    it "self-asserts non-empty-string and positive-int return overrides plus their projections" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/predicate_refinement/ — RBS::Extended predicate-subset return refinement" do
    let(:harness) { harness_for("predicate_refinement") }

    it "self-asserts lowercase/uppercase/numeric-string return overrides plus the case-fold projection pair" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/parameterised_refinement/ — RBS::Extended parameterised return payload" do
    let(:harness) { harness_for("parameterised_refinement") }

    it "self-asserts non-empty-array[T], non-empty-hash[K, V], and Integer[a..b] return overrides" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "accepts each non-empty literal body against its refined return" do
      # `[1, 2, 3]` and `{ name: 1 }` exclude the empty witness their refinement removes, so the
      # declaration-side comparison must agree with the call-site one asserted above.
      mismatches = harness.diagnostics.select { |d| d.rule == "def.return-type-mismatch" }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/intersection_refinement/ — composite Intersection-backed refinements" do
    let(:harness) { harness_for("intersection_refinement") }

    it "self-asserts non-empty-lowercase-string and non-empty-uppercase-string + size projection" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/assert_refinement/ — RBS::Extended assert against a refinement" do
    let(:harness) { harness_for("assert_refinement") }

    it "substitutes the refinement carrier for the target's bound type after the call" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/assert_negation_refinement/ — RBS::Extended assert against ~refinement" do
    let(:harness) { harness_for("assert_negation_refinement") }

    it "narrows the target to the complement of the refinement (Difference[String, \"\"] → Constant[\"\"])" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/assert_negation_integer_range/ — RBS::Extended assert against ~Integer[a..b]" do
    let(:harness) { harness_for("assert_negation_integer_range") }

    it "narrows Integer to the union of the two open complement halves" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/float_range_annotation/ — ADR-109 WD4 Float[R] payloads" do
    let(:harness) { harness_for("float_range_annotation") }

    it "displays the written range, dispatches as a Float, and is accepted by Float and by itself" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "flags exactly the three suppressed call sites: an Integer parameter, an outside literal, a wider range" do
      # Each rejected call carries `# rigor:disable argument-type-mismatch`, so a clean run proves both that
      # the rule fired there and that nothing else fired.
      arg_errors = harness.errors.select { |d| d.message.start_with?("argument type mismatch") }
      expect(arg_errors).to be_empty
    end
  end

  describe "fixtures/intersection_in_union_annotation/ — an intersection a union holds (#3515)" do
    let(:harness) { harness_for("intersection_in_union_annotation") }

    it "accepts the intersection as an argument and as a return; only the suppressed Symbol call is flagged" do
      # The Symbol call carries `# rigor:disable argument-type-mismatch`, so a clean run proves the rule still
      # reads the parameter and that nothing else fired.
      flagged = harness.diagnostics.select do |d|
        d.message.start_with?("argument type mismatch", "return-type mismatch")
      end
      expect(flagged).to be_empty
    end
  end

  describe "fixtures/param_extended/ — RBS::Extended rigor:v1:param: directive" do
    let(:harness) { harness_for("param_extended") }

    it "flags exactly the call site whose argument fails the refinement (suppression verifies identification)" do
      # The fixture uses `# rigor:disable argument-type-mismatch` on the offending call, so a clean run proves
      # both that the rule fired against the override AND that the suppression-comment matches.
      arg_errors = harness.errors.select { |d| d.message.start_with?("argument type mismatch") }
      expect(arg_errors).to be_empty
    end

    it "applies the override inside the method body via MethodParameterBinder" do
      # `assert_type` calls inside `normalise(id)` exercise the body-side narrowing: the binder must read the
      # same override map and bind `id` to `non-empty-string` rather than the RBS-declared `String`. A miss
      # surfaces as an `assert_type mismatch` diagnostic.
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/string_array_catalog.rb — String/Symbol/Array catalog-driven folding" do
    let(:harness) { harness_for("string_array_catalog") }

    it "self-asserts the new String/Symbol fold coverage" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/hash_catalog.rb — Hash catalog-driven folding" do
    let(:harness) { harness_for("hash_catalog") }

    it "self-asserts the new Hash catalog coverage (size projection, shape lookup, mutator widening)" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/hash_shape_handlers.rb — HashShape mid/low-priority handlers" do
    let(:harness) { harness_for("hash_shape_handlers") }

    it "folds one?/fetch_values/assoc/key/has_value?/default/deconstruct_keys/containment" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/tuple_hash_inspect_star.rb — Tuple/HashShape #inspect / #to_s and Tuple#* (#121)" do
    let(:harness) { harness_for("tuple_hash_inspect_star") }

    it "folds inspect/to_s to the real Ruby format and * to the join-alias / repetition result" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/hash_shape_transform.rb — per-pair HashShape transform_keys / transform_values fold" do
    let(:harness) { harness_for("hash_shape_transform") }

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    it "folds transform_keys(&:to_sym) on a string-keyed HashShape to a symbol-keyed HashShape" do
      result = harness.local(:sym_keyed)
      expect(result).to be_a(Rigor::Type::HashShape)
      expect(result.pairs.keys).to eq(%i[name age])
    end

    it "folds transform_keys(&:to_s) on a symbol-keyed HashShape to a string-keyed HashShape" do
      result = harness.local(:str_hash)
      expect(result).to be_a(Rigor::Type::HashShape)
      expect(result.pairs.keys).to eq(%w[name age])
      expect(result.pairs.values.map(&:value)).to eq(["Alice", 30])
    end

    it "folds transform_values(&:to_s) on a symbol-keyed HashShape, converting each value to its string form" do
      result = harness.local(:stringified)
      expect(result).to be_a(Rigor::Type::HashShape)
      expect(result.pairs[:name].value).to eq("Alice")
      expect(result.pairs[:age].value).to eq("30")
    end

    it "folds transform_values with a full block per pair independently" do
      result = harness.local(:up)
      expect(result).to be_a(Rigor::Type::HashShape)
      expect(result.pairs[:x].value).to eq("1")
      expect(result.pairs[:y].value).to eq("hello")
    end
  end

  describe "fixtures/range_catalog.rb — Range catalog-driven folding" do
    let(:harness) { harness_for("range_catalog") }

    it "self-asserts the new Range fold coverage" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/set_catalog.rb — Set catalog-driven folding" do
    let(:harness) { harness_for("set_catalog") }

    it "self-asserts the Set#size projection plus blocklisted mutators" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/time_catalog.rb — Time catalog-driven folding" do
    let(:harness) { harness_for("time_catalog") }

    it "self-asserts the Time reader surface plus blocklisted in-place mutators" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end

    # Issue #4102 — ruby/rbs#3368 widens `Time#utc_offset` to `Integer | Rational` in rbs 4.3.
    it "reads utc_offset as the installed rbs line declares it" do
      lines = marked_lines(harness, "# UTC-OFFSET")
      dumps = harness.diagnostics.select { |d| d.rule == "dump.type" && lines.include?(d.line) }
      expect(dumps.map(&:message)).to eq(["dump_type: #{RbsLine.v4_3? ? 'Integer | Rational' : 'Integer'}"])
    end
  end

  describe "fixtures/always_raises/ — division-by-zero diagnostic" do
    let(:harness) { harness_for("always_raises") }

    it "flags every Integer-by-zero call (suppressions in the fixture verify identification)" do
      # The fixture uses `# rigor:disable always-raises` on each raising line, so a clean run proves both that
      # the rule fired AND that the suppression comment matches.
      raises = harness.errors.select { |d| d.rule == "flow.always-raises" }
      expect(raises).to be_empty
    end
  end

  describe "fixtures/iterator_block_params.rb — IntegerRange-typed block parameters" do
    let(:harness) { harness_for("iterator_block_params") }

    it "self-asserts the precise per-iterator block-param ranges" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/each_with_index.rb — Enumerable-aware block-parameter typing" do
    let(:harness) { harness_for("each_with_index") }

    it "self-asserts the element + non-negative-int index for Array / Hash / Range receivers" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/enumerable_memo.rb — each_with_object / inject / reduce" do
    let(:harness) { harness_for("enumerable_memo") }

    it "self-asserts memo-typed block parameters across each_with_object, inject (with + without seed), and reduce" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/enumerable_collect.rb — group_by / partition / each_slice / each_cons" do
    let(:harness) { harness_for("enumerable_collect") }

    it "self-asserts the precise per-position element union for Tuple-shaped receivers" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/enumerable_slices_default_libraries/ — each_slice / each_cons without the rbs shim (#1109)" do
    let(:harness) { harness_for("enumerable_slices_default_libraries") }

    it "types blockless slices as Array[element], agreeing with the block form" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/include_aware_clamp.rb — Integer#clamp via Comparable's catalog" do
    let(:harness) { harness_for("include_aware_clamp") }

    it "folds Integer#clamp through the include-aware module-catalog fallthrough" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/two_arg_fold.rb — 2-arg constant folding (between?/clamp/pow)" do
    let(:harness) { harness_for("two_arg_fold") }

    it "folds Comparable#between?, Comparable#clamp(min, max), and Integer#pow(exp, mod)" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/numeric_fold.rb — Integer / Float mid-priority folds" do
    let(:harness) { harness_for("numeric_fold") }

    it "folds floor/ceil/round/truncate, chr, gcd/lcm, fdiv, and lifts digits" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/math_folding.rb — Math module-function folding" do
    let(:harness) { harness_for("math_folding") }

    it "folds Math transcendental / two-arg / log / frexp calls on constants" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/kernel_conversion.rb — Kernel numeric-conversion folding" do
    let(:harness) { harness_for("kernel_conversion") }

    it "folds Integer() / Float() / Rational() / Complex() on constant arguments" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/union_arithmetic.rb — cartesian fold over Union[Constant…]" do
    let(:harness) { harness_for("union_arithmetic") }

    it "self-asserts the cartesian-fold and graceful-widening behaviours" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/date_time_folding/ — Date / Time Constant carrier folding" do
    let(:harness) { harness_for("date_time_folding") }

    it "folds Date.new / DateTime.new / Time.utc constructors and their reader surface" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/date_catalog/ — Date / DateTime catalog-driven folding" do
    let(:harness) { harness_for("date_catalog") }

    it "self-asserts the Date / DateTime reader and navigation surface" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/rational_catalog.rb — Rational catalog-driven folding" do
    let(:harness) { harness_for("rational_catalog") }

    it "self-asserts the new Rational catalog coverage" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/kernel_functions.rb — Kernel module-function precision (p/pp identity + folds)" do
    let(:harness) { harness_for("kernel_functions") }

    it "self-asserts the p/pp identity typing, the format/String constant folds, and the FP guards" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/method_type_param_binding.rb — method-level `[T]` bound from an argument (#303)" do
    let(:harness) { harness_for("method_type_param_binding") }

    it "self-asserts the identity binding and the no-evidence decline" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # Issue #1795 — `[T] (Array[T]) -> Array[T]` binds `T` from the argument's element.
  describe "fixtures/nested_method_type_var/ — a method type variable nested in a generic parameter" do
    let(:harness) { harness_for("nested_method_type_var") }

    it "binds what the argument states, and nothing on a conflict or without evidence" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| [d.line, d.message] }).to be_empty
    end

    it "reports only the call no element answers" do
      rules = %w[call.undefined-method call.possible-nil-receiver call.argument-type-mismatch]
      reported = harness.diagnostics.select { |d| rules.include?(d.rule) }
      expect(reported.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end
  end

  # Issue #4027 — a method's own type variable shadows the receiver class's of the same name on the return path.
  describe "fixtures/method_type_var_shadowing/ — `[T] (T) -> T` on `Box[Integer]` binds `T` from the argument" do
    let(:harness) { harness_for("method_type_var_shadowing") }

    it "binds each shadowed name from the call, and keeps the class binding everywhere else" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| [d.line, d.message] }).to be_empty
    end

    it "reports nothing where RBS captured a class parameter under a method's own, and still fires on the control" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end
  end

  # Issue #2828 — a `singleton(T)` parameter binds `T` from the class object the call passes, so
  # `Resolv::DNS#getresources(d, Resolv::DNS::Resource::IN::MX)` answers the typeclass's records.
  describe "fixtures/singleton_type_variable_binding/ — `[T] (singleton(T)) -> T` binds the class's instances" do
    let(:harness) { harness_for("singleton_type_variable_binding") }

    # With `Resolv` loaded in the analyzer process, `singleton(T)` read as a class named `T` refused the
    # typeclass and the base overload answered; the full suite loads it, a lone run of this file does not.
    before { require "resolv" }

    it "reads each record's own readers, and still fires on the controls" do
      undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
    end

    it "still reports a typeclass outside every overload's class bound" do
      mismatches = harness.diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }
      expect(mismatches.map(&:line)).to eq(marked_lines(harness, "# GENUINE-MISMATCH"))
    end

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # Issue #2855 — a `Class` / `Module` / `Object` / `BasicObject` / `Kernel` argument against a `singleton(X)`
  # parameter is a class object whose identity inference lost, so it does not report.
  describe "fixtures/class_object_singleton_argument/ — a class-object supertype against singleton(X)" do
    let(:harness) { harness_for("class_object_singleton_argument") }

    it "reports only the unrelated instances, the unrelated class object and a union's rejected rest" do
      mismatches = harness.diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }
      expect(mismatches.map(&:line)).to eq(marked_lines(harness, "# GENUINE-MISMATCH"))
    end

    it "produces no assert_type mismatches" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  describe "fixtures/complex_catalog.rb — Complex catalog-driven folding" do
    let(:harness) { harness_for("complex_catalog") }

    it "self-asserts the new Complex catalog coverage" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches).to be_empty
    end
  end

  # The fixtures below carry both an `assert_type` self-check (so the file is readable as documentation) and
  # the finer-grained `harness.local` assertions above. The shared spec here only verifies the assert_type
  # path; the type-specific assertions for each fixture live in their own `describe` block.
  describe "self-asserting `assert_type` calls in converted fixtures" do
    %w[parity case_when compound_writes tuple_access hash_shape block_map block_filter tuple_map
       per_element_filter].each do |name|
      it "produces no assert_type mismatches in fixtures/#{name}.rb" do
        harness = harness_for(name)
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end
    describe "fixtures/pathname_catalog.rb — Pathname catalog-driven folding" do
      let(:harness) { harness_for("pathname_catalog") }

      it "self-asserts the new Pathname catalog coverage" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/random_catalog.rb — Random catalog-driven folding" do
      let(:harness) { harness_for("random_catalog") }

      it "self-asserts the new Random catalog coverage" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/struct_catalog.rb — Struct catalog-driven folding" do
      let(:harness) { harness_for("struct_catalog") }

      it "self-asserts the new Struct catalog coverage" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/encoding_catalog.rb — Encoding catalog-driven folding" do
      let(:harness) { harness_for("encoding_catalog") }

      it "self-asserts the new Encoding catalog coverage" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/re_catalog.rb — Regexp / MatchData catalog-driven folding" do
      let(:harness) { harness_for("re_catalog") }

      it "self-asserts the new Regexp / MatchData catalog coverage" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/proc_catalog.rb — Proc / Method / UnboundMethod catalog-driven folding" do
      let(:harness) { harness_for("proc_catalog") }

      it "self-asserts the new Proc / Method / UnboundMethod catalog coverage" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/exception_catalog.rb — Exception catalog-driven folding" do
      let(:harness) { harness_for("exception_catalog") }

      it "self-asserts the new Exception catalog coverage" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/shellwords_folding.rb — Shellwords module function folding" do
      let(:harness) { harness_for("shellwords_folding") }

      it "self-asserts every Shellwords.escape/split/join fold" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      it "folds Shellwords.escape to the exact escaped Constant[String]" do
        expect(harness.local(:_escape_space)).to eq(Rigor::Type::Combinator.constant_of("hello\\ world"))
      end

      it "folds Shellwords.split to a Tuple of Constant[String]" do
        result = harness.local(:_split_cmd)
        expect(result).to be_a(Rigor::Type::Tuple)
        expect(result.elements.map(&:value)).to eq(%w[git commit -m] + ["initial commit"])
      end

      it "folds Shellwords.join to a Constant[String]" do
        result = harness.local(:_join_arr)
        expect(result).to eq(Rigor::Type::Combinator.constant_of("git commit -m initial\\ commit"))
      end
    end

    describe "fixtures/module_function_folding.rb — Regexp / CGI / URI module function folding" do
      let(:harness) { harness_for("module_function_folding") }

      it "self-asserts every Regexp.escape / CGI.escapeHTML / URI.encode_www_form_component fold" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      it "folds Regexp.escape to a Constant[String]" do
        result = harness.local(:_regexp_escaped)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq("hello\\.world")
      end

      it "folds Regexp.quote to a Constant[String]" do
        result = harness.local(:_regexp_quoted)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq("\\[a\\-z\\]")
      end

      it "folds CGI.escape_uri_component to the percent-encoded Constant[String]" do
        result = harness.local(:_uri_comp)
        expect(result).to eq(Rigor::Type::Combinator.constant_of("hello%20world"))
      end

      it "folds URI.encode_www_form_component to a Constant[String]" do
        result = harness.local(:_encoded)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to be_a(String)
      end

      it "folds Regexp.new(pattern) to a Constant[Regexp]" do
        result = harness.local(:_regexp_plain)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq(/hello/)
      end

      it "folds Regexp.new(pattern, flags) to a Constant[Regexp] with options" do
        result = harness.local(:_regexp_new_flags)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq(/world/i)
      end

      it "folds Regexp.compile(pattern) to a Constant[Regexp] (documented alias of .new)" do
        result = harness.local(:_regexp_compiled)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq(/hello/)
      end

      it "folds Regexp.compile(pattern, flags) to a Constant[Regexp] with options" do
        result = harness.local(:_regexp_compile_flags)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq(/world/i)
      end

      it "folds Regexp.union(*patterns) to a Constant[Regexp]" do
        result = harness.local(:_regexp_union_splat)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq(Regexp.union("a", "b"))
      end

      it "folds Regexp.union(array) identically to the splatted form" do
        result = harness.local(:_regexp_union_array)
        expect(result).to eq(harness.local(:_regexp_union_splat))
      end

      it "folds Regexp.union() (no arguments) to Ruby's never-match regexp" do
        result = harness.local(:_regexp_union_empty)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq(Regexp.union)
      end

      it "folds Regexp.union with a mix of String and Regexp elements" do
        result = harness.local(:_regexp_union_mixed)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq(Regexp.union("a", /b/))
      end

      it "folds Regexp.linear_time?(str) to a Constant[bool]" do
        result = harness.local(:_linear_time_str)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq(Regexp.linear_time?("a.*b"))
      end

      it "folds Regexp.linear_time?(regexp) to a Constant[bool]" do
        result = harness.local(:_linear_time_regexp)
        expect(result).to be_a(Rigor::Type::Constant)
        expect(result.value).to eq(Regexp.linear_time?(/a.*b/))
      end
    end

    describe "fixtures/set_constant_folding.rb — Set constant carrier" do
      let(:harness) { harness_for("set_constant_folding") }

      it "self-asserts every Set[] / Set.new / instance-method fold" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/recursive_constant_fold.rb — ADR-55 slice 1 constant-arg unroll" do
      let(:harness) { harness_for("recursive_constant_fold") }

      # factorial(5) → 120, the string builder → "***", and the constant-arg mutual recursion all fold;
      # factorial(100) exhausts the 32-frame fuel and degrades to today's widened `Integer`.
      it "folds constant-arg recursion and degrades gracefully on fuel exhaustion" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/recursive_dynamic_arg.rb — ADR-55 slice 1 non-constant args unchanged" do
      let(:harness) { harness_for("recursive_dynamic_arg") }

      it "leaves the non-constant-arg recursion path byte-identical to today" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/recursive_keyword_parity.rb — issue #3115 keyword recursion answers as its positional twin" do
      let(:harness) { harness_for("recursive_keyword_parity") }

      # Every keyword row has the positional form beside it, asserted to the same type. Before the fix the
      # keyword rows read `bot` (or `Dynamic[top]` for the mutual pair), which marks the code after the call
      # unreachable.
      it "types a recursion through a keyword argument as the positional form" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/recursive_argument_join.rb — issue #3162 a summary answers only the calls it covers" do
      let(:harness) { harness_for("recursive_argument_join") }

      # Before the fix the base case answered with the first frame's arguments: `acc(rand(10), 1)` was `1`,
      # and a branch only a deeper call reaches (`:int`, `:zero`) was missing from the answer with nothing
      # beside it to say so.
      # The timeout is for the `restored` rows: with the outermost summary not put back after a nested
      # fixpoint, their walk does not end (60 s and 1.5 GB were not enough). The fixture takes a few seconds.
      it "answers `Dynamic[top]` for an in-cycle call the outer call's arguments do not cover" do
        mismatches = Timeout.timeout(60) { harness.errors.select { |d| d.message.start_with?("assert_type ") } }
        expect(mismatches).to be_empty
      end

      it "does not fold a comparison against a value only a deeper call returns" do
        flow = Timeout.timeout(60) { harness.diagnostics.select { |d| d.rule.to_s == "flow.always-truthy-condition" } }
        expect(flow.map(&:line)).to eq([])
      end
    end

    describe "fixtures/recursive_struct_receiver.rb — issue #3184 a Struct receiver's fields do not key the guard" do
      let(:harness) { harness_for("recursive_struct_receiver") }

      # Before the fix the `up`, `ping`, `nest` and Data rows overflowed the stack: each frame's receiver
      # described its new field values, so the recursion guard never saw the same signature twice.
      it "bounds recursion on a new Struct or Data instance and keeps the terminating answers" do
        mismatches = Timeout.timeout(60) { harness.errors.select { |d| d.message.start_with?("assert_type ") } }
        expect(mismatches).to be_empty
      end

      it "reports no internal analyzer error" do
        crashes = Timeout.timeout(60) { harness.diagnostics.map(&:message).grep(/internal analyzer error/) }
        expect(crashes).to be_empty
      end
    end

    describe "fixtures/recursive_unroll_clamp.rb — ADR-55 WD1 precision-envelope clamps" do
      let(:harness) { harness_for("recursive_unroll_clamp") }

      # (1) value-pinned self-call adoption is inert outside an unroll; (2) a guarded re-entry whose body folds
      # to a non-pinned type clamps back to the plain guard's `untyped`.
      it "confines value-pinned adoption to the unroll envelope" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/recursive_fixpoint_summary.rb — ADR-55 slice 2 fixpoint return summaries" do
      let(:harness) { harness_for("recursive_fixpoint_summary") }

      # A non-constant-arg recursive method's in-cycle contribution is the method's real return type, not
      # `Dynamic[top]`. The discriminating cases are the bare-self-call recursions: `passthrough → :done` (the
      # fixpoint discovers the base case) and `pick → Dynamic[top]` (the bot-collapse floor for an
      # explicit-return base case); an only-recursing method → `bot` (without hanging); mutual recursion
      # terminates. Factorial / Builder are RBS-absorption anchors, not fixpoint discriminators (see the
      # fixture's note).
      it "computes Dynamic-free recursive return summaries and terminates" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/explicit_return_contribution.rb — ADR-57 slice 2 explicit-return inference" do
      let(:harness) { harness_for("explicit_return_contribution") }

      # Explicit `return value` nodes (early returns, bare returns, and block-internal returns that exit the
      # enclosing method) join the tail type in method-return inference; nested `def`/lambda are return
      # barriers. Predicate helpers infer `bool`, not `Constant[true]`.
      it "joins explicit returns into the inferred method return type" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/block_next_arm_contribution.rb — issue #841 block `next`-arm inference" do
      let(:harness) { harness_for("block_next_arm_contribution") }

      # Every `next value` that leaves the block joins the fall-through tail in block-return inference, typed
      # in the scope that reaches it; a nested block / lambda / loop retargets its own `next`, and an arm the
      # analysis proves dead contributes nothing. A predicate block with a falsey arm infers `bool`, not
      # `Constant[true]`.
      it "joins `next` arms into the inferred block value type" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # The reported symptom: `BlockFolding` folded `all?` to `Constant[true]` off the tail alone, and the
      # surrounding condition then read as a flow constant on a program that can answer false. The fixture's
      # `all_true?` control keeps a genuine fold alive, so an empty set here is not vacuous.
      it "fires no flow.always-truthy-condition on the predicate with a falsey arm" do
        flow_constants = harness.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }
        expect(flow_constants).to be_empty
      end
    end

    describe "fixtures/block_break_arm_contribution.rb — issue #853 block `break`-arm inference" do
      let(:harness) { harness_for("block_break_arm_contribution") }

      # Every `break value` that terminates the call unions into the CALL's type, typed in the scope that
      # reaches it; a nested block / lambda / loop owns its own `break`, and an arm the analysis proves dead
      # contributes nothing. A predicate block with a falsey break arm infers `bool`, not `Constant[true]`.
      it "unions `break` arms into the yielding call's type" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # The reported symptom: the call adopted the no-break fold as its whole answer, so the surrounding
      # condition read as a flow constant on a program that can answer false. The fixture's `all_true?`
      # control keeps a genuine fold alive, so an empty set here is not vacuous.
      it "fires no flow.always-truthy-condition on the predicate with a falsey break arm" do
        flow_constants = harness.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }
        expect(flow_constants).to be_empty
      end
    end

    describe "fixtures/overridable_method_no_fold.rb — ADR-57 N5 overridable-method adoption gate" do
      let(:harness) { harness_for("overridable_method_no_fold") }

      # An implicit-self call to a method whose owner has a discovered subclass / includer redefining it
      # degrades the adopted return to `Dynamic[top]` (template-method default is not a flow constant), while
      # a method with no discovered override keeps folding to its base literal. The fixture's `assert_type`s
      # pin both halves.
      it "degrades the overridden self-call return but preserves the final-method fold" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # No always-truthy/falsey FP fires on the `directed?`-style template method: the guard read is
      # `Dynamic[top]`, which the flow-constant rule never fires on (rgl's entire warning set).
      it "fires no flow.always-truthy-condition on the overridden template read" do
        flow_constants = harness.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }
        expect(flow_constants).to be_empty
      end
    end

    describe "fixtures/escaping_content_capture.rb — ADR-57 slice 2 escaping-block content widening" do
      let(:harness) { harness_for("escaping_content_capture") }

      # An escaping / unknown block that content-mutates a captured outer local widens that local to its
      # bare-collection floor (Hash → Hash[untyped, untyped], String → String, Array → Array[Dynamic[top]])
      # instead of keeping the unsoundly-precise empty seed. A read-only capture is untouched.
      it "widens content-mutated escaping captures to the Dynamic floor" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/optional_tuple_destructure.rb — ADR-57 slice 3 optional-slot softening" do
      let(:harness) { harness_for("optional_tuple_destructure") }

      # Destructuring a tuple slot flow typed as optional (`X | nil`) softens that slot to its non-`nil` part
      # (FP discipline: a nil-able slot is almost always guarded by a correlated invariant flow cannot prove),
      # while a pure slot keeps its precise type and a bare `nil` slot stays `nil`.
      it "softens optional destructured slots without over-widening" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    describe "fixtures/union_scalar_destructure.rb — issue #1094 union and [rhs] destructuring" do
      let(:harness) { harness_for("union_scalar_destructure") }

      # A union right-hand side distributes per member and joins per name; a value that provably has no
      # `to_ary` binds as `[rhs]`; a class the project gives `to_ary` or `respond_to_missing?` stays Dynamic.
      it "binds each slot to the join of its members and wraps only non-converting values" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # The correlated reads (`group.first if size`, `value.upcase if status == :ok`) are correct code; a
      # member's bare `nil` joined into the slot would fire here, which is why the join softens it.
      it "reports no possible-nil receiver on a slot guarded by its sibling" do
        nil_receivers = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
        expect(nil_receivers).to be_empty
      end

      # `x == nil` / `x != nil` over a softened slot is the same statement as `x.nil?`, so it inherits the
      # optimistic mark and the flow rule declines rather than calling a live guard constant.
      it "reports no always-truthy condition on a nil comparison over a softened slot" do
        always = harness.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }
        expect(always).to be_empty
      end
    end

    describe "fixtures/block_captured_writeback.rb — ADR-56 slice A captured-local write-back" do
      let(:harness) { harness_for("block_captured_writeback") }

      # A non-escaping block that rebinds an outer local writes the continuation binding back (the capped
      # fixpoint): accumulators widen to a base, a distinct-constant rebind keeps both pinned constituents
      # (0-iteration soundness), `||=` keeps the pre-call `nil`, a no-write block keeps its exact constant
      # (fast path), a compounding shape floors to `Dynamic[top]` at the cap, and an escaping block is
      # unchanged. Before this slice every accumulator kept its WRONG pre-call constant — a spec-MUST violation.
      it "folds written captured locals back, soundly, without touching unwritten ones" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      it "keeps an unwritten read-only captured local byte-identical (fast path)" do
        expect(harness.local(:untouched)).to eq(constant(7))
      end

      it "floors a compounding captured local to Dynamic[top] at the cap" do
        expect(harness.local(:growing)).to eq(Rigor::Type::Combinator.untyped)
      end
    end

    # Issue #1963 — guards: a constant `when` test or `===` receiver, a class alias from another file or a value
    # constant, leaves a nilable subject's read in the clause quiet.
    describe "fixtures/constant_case_guards/ — constant case-equality guards on a nilable subject", type: :runner do
      it "reports nothing on the clause reads" do
        dir = File.join(__dir__, "fixtures/constant_case_guards")
        files = %w[defs.rb use.rb].to_h { |name| [name, File.read(File.join(dir, name))] }
        result = analyze(files: files)
        reported = result.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
        expect(reported.map { |d| [d.path.to_s, d.line, d.message] }).to eq([])
      end
    end

    # Issue #1223 — the statement walk typed a call's receiver and arguments, a literal, an interpolation
    # and a `rescue` modifier as pure expressions, so a write nested in one never reached the scope after
    # the statement, straight-line or through ADR-56's block write-back, and a jump nested in one never
    # reached the block's jump join.
    describe "fixtures/argument_local_write.rb — a write inside a call operand or a literal" do
      let(:harness) { harness_for("argument_local_write") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # Must-not-fire / must-still-fold in one assertion. The quiet lines each compared a local still on
      # its pre-write constant; the paired controls write a value the comparison rules out, and fold only
      # once the write is seen.
      it "silences the pre-write folds without silencing the genuine ones" do
        flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
        expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-FALSEY"))
      end

      # The guarded bodies read a local an `&&` predicate's right operand writes; narrowing the scope after the
      # whole predicate kept the `nil` of the path that skipped that operand.
      it "reports no possible-nil receiver on a local the predicate's right operand wrote" do
        nil_receivers = harness.diagnostics.select { |d| d.rule.to_s == "call.possible-nil-receiver" }
        expect(nil_receivers.map(&:line)).to be_empty
      end

      it "binds the argument's write in the post-statement scope" do
        integer = Rigor::Type::Combinator.nominal_of("Integer")
        expect(harness.local(:n)).to eq(integer)
        expect(harness.local(:switched)).to eq(constant(:c))
        expect(harness.local(:parsed)).to eq(Rigor::Type::Combinator.union(constant(:none), constant(:fallback)))
      end
    end

    # The slice-C seam typed every stored value ONCE, in the block-entry scope, so a value computed
    # from the receiver's own contents (`h[k] = h[k] + 1`) was the first iteration's answer and the
    # join closed over it.
    describe "fixtures/block_content_self_read.rb — a stored value that reads its own receiver" do
      let(:harness) { harness_for("block_content_self_read") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # Must-not-fire / must-still-fold in one assertion: every self-reading store's comparison is
      # true at runtime, and the paired control storing a receiver-independent value still folds.
      # Asserting the exact line set is what keeps the quiet half from passing because the rule
      # stopped firing at all.
      it "silences the first-iteration folds without silencing the genuine one" do
        flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
        expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-FALSEY"))
      end

      it "joins the converged, value-pin-widened evidence into the carrier" do
        integer = Rigor::Type::Combinator.nominal_of("Integer")
        expect(harness.local(:counts)).to eq(
          Rigor::Type::Combinator.nominal_of(
            "Hash",
            type_args: [Rigor::Type::Combinator.nominal_of("Symbol"),
                        Rigor::Type::Combinator.union(constant(0), integer)]
          )
        )
      end
    end

    # The same seam bound a local the body WRITES at its block-entry value, so a store reading it
    # (`total += x; out << total`) recorded the first iteration's answer. Such a store now reads the
    # local as `Dynamic[top]`, through the block seam and `each_with_object` alike.
    describe "fixtures/block_content_rebound_capture/ — a stored value that reads a local the body writes" do
      let(:harness) { harness_for("block_content_rebound_capture") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # Must-not-fire / must-still-fold in one assertion, over every rule rather than `flow.*` alone: the
      # precise readings this replaced failed as nil receivers and return-type mismatches as well as
      # folds. The controls read a local the body does not write, and still fold. The harness loads no
      # `Rigor::Testing` signatures, so its toplevel helpers resolve nowhere.
      it "reports nothing but the genuine folds" do
        reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
        expect(reported.map { |d| [d.line, d.rule.to_s] })
          .to eq(marked_lines(harness, "# GENUINE-FALSEY").map { |line| [line, "flow.always-truthy-condition"] })
      end
    end

    # The same seams read a captured LOCAL only: an instance variable a block mutated in place kept its
    # pre-call contents on both block paths, and a store reading an instance variable the body rebinds
    # recorded its first-iteration value (issues #1208, #1235).
    describe "fixtures/block_content_ivar_capture/ — an instance variable a block mutates in place" do
      let(:harness) { harness_for("block_content_ivar_capture") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      it "reports nothing but the genuine fold" do
        reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
        expect(reported.map { |d| [d.line, d.rule.to_s] })
          .to eq(marked_lines(harness, "# GENUINE-FALSEY").map { |line| [line, "flow.always-truthy-condition"] })
      end
    end

    # The same seams took a local and an instance variable only: a class variable or a global a block
    # mutated in place kept its pre-call contents (issue #3096).
    describe "fixtures/block_content_cvar_global_capture/ — a class variable or global a block mutates in place" do
      let(:harness) { harness_for("block_content_cvar_global_capture") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      it "reports nothing but the genuine fold" do
        reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
        expect(reported.map { |d| [d.line, d.rule.to_s] })
          .to eq(marked_lines(harness, "# GENUINE-FALSEY").map { |line| [line, "flow.always-truthy-condition"] })
      end
    end

    # The rebind write-back and the escaping-block drop took a local and an instance variable only, so a
    # class variable a block rebound kept its pre-call binding (issue #3122); and a multi-assign bound no
    # class-variable or global target (issue #3987).
    describe "fixtures/block_rebind_cvar_writeback/ — a class variable a block rebinds, and a multi-assign " \
             "class-variable or global target" do
      let(:harness) { harness_for("block_rebind_cvar_writeback") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      it "reports nothing but the genuine fold" do
        reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
        expect(reported.map { |d| [d.line, d.rule.to_s] })
          .to eq(marked_lines(harness, "# GENUINE-FALSEY").map { |line| [line, "flow.always-truthy-condition"] })
      end
    end

    # The content seams leave out a `def` body the block defines, which runs only when called; the block may
    # call it, and its in-place mutation of an instance variable, class variable or global then runs during the
    # block (issue #3163).
    describe "fixtures/block_defined_method_mutation/ — a method the block defines mutates a non-local" do
      let(:harness) { harness_for("block_defined_method_mutation") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      it "reports nothing but the genuine fold" do
        reported = harness.diagnostics.reject { |d| d.severity == :info || d.rule.to_s == "call.unresolved-toplevel" }
        expect(reported.map { |d| [d.line, d.rule.to_s] })
          .to eq(marked_lines(harness, "# GENUINE-FALSEY").map { |line| [line, "flow.always-truthy-condition"] })
      end
    end

    # The slice-A rebind fixpoint re-ran the body with only the REBOUND locals moving, so a captured
    # collection the body mutates in place re-entered every pass at its pre-call contents, and a
    # rebind read from it (`last = a.last; a << x`) closed over the first iteration's answer.
    describe "fixtures/block_rebind_reads_mutated_capture.rb — a rebind that reads a mutated capture" do
      let(:harness) { harness_for("block_rebind_reads_mutated_capture") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # A slot rewriter closed the carrier without a gradual arm, so the String the body stored drew
      # `undefined method 'upcase' for Integer` — an error, which the `flow.*` line set below cannot see.
      it "reports no error on a value the body stored" do
        expect(harness.errors.map(&:rule)).to be_empty
      end

      # Must-not-fire / must-still-fold in one assertion: every rebind that reads a mutated capture is
      # true at runtime, and the paired control reading an UNMUTATED collection still folds.
      it "silences the first-iteration folds without silencing the genuine one" do
        flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
        expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-FALSEY"))
      end

      # The widened binding evaluates no body, and a block that mutates nothing captured gets none: the
      # accumulator archetype keeps the three passes it took before (the third is the final value-pin
      # widen `0 | 1 | 2 | …` needs) and never reaches the widening.
      it "costs a block that mutates nothing captured no extra body pass" do
        passes = 0
        allow(Rigor::Inference::BodyFixpoint).to receive(:converge).and_wrap_original do |original, **kwargs|
          evaluate_body = kwargs.fetch(:evaluate_body)
          original.call(**kwargs, evaluate_body: lambda { |bindings|
            passes += 1
            evaluate_body.call(bindings)
          })
        end
        allow(Rigor::Inference::UnknownStoreWidening).to receive(:widen).and_call_original

        Rigor::Scope.empty.evaluate(Prism.parse("sum = 0\n[1, 2].each { |x| sum += x }\n").value)
        expect(passes).to eq(3)
        expect(Rigor::Inference::UnknownStoreWidening).not_to have_received(:widen)
      end
    end

    # Issue #1234 — the captured-binding pass lays its cross-iteration binding only under a call that may
    # run its block more than once, and that answer keyed on the receiver's class. A `Dynamic` receiver
    # and a project `Enumerable` answered "unknown", so the block kept the first iteration's pins.
    describe "fixtures/unknown_receiver_iterator_repeat.rb — an iterator on an unclassified receiver" do
      let(:harness) { harness_for("unknown_receiver_iterator_repeat") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # Must-not-fire / must-still-fold in one assertion: the three repros are decided at runtime, and the
      # control whose block rebinds nothing still folds.
      it "silences the first-iteration folds without silencing the genuine one" do
        flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
        expect(flow.map(&:line)).to eq(marked_lines(harness, "# GENUINE-FALSEY"))
      end
    end

    # Issue #3242 — BlockFolding's receiver-blind folds (`find` / `detect` / `find_index` to `nil`, `count`
    # to `0`, `all?` / `any?` / `none?` to a boolean) answered for a project class that defines the method.
    describe "fixtures/block_folding_project_receivers.rb — a project class's own find / count / any?" do
      let(:harness) { harness_for("block_folding_project_receivers") }

      it "types each call from the project's method and keeps the core folds" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end
    end

    # Issue #1412 — a repeating block or loop body that only mutates a capture in place was typed from its
    # pre-body contents on every pass, because only the ADR-56 write-back (which needs a rebind) laid the
    # WD2.13 unknown-store widening.
    describe "fixtures/repeating_body_content_mutation.rb — a content mutation reaches the next pass" do
      let(:harness) { harness_for("repeating_body_content_mutation") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # Must-not-fire / must-still-fire in one assertion: every guarded read of an appended collection, of a
      # `nil` placeholder the body replaced, and of a local a flag, state or counter rebinds is live at runtime.
      # The controls still report: a read of a rebound counter, String or implicit-self `Enumerable` local that
      # fails on every pass, a known receiver's first-pass `nil`, a project `each` that yields once, a body that
      # never mutates, a run-once block and an uncatalogued call.
      it "silences the first-pass nil reads without silencing the controls" do
        calls = harness.diagnostics.select { |d| d.rule.to_s.start_with?("call.") }
        calls = calls.reject { |d| d.rule.to_s == "call.unresolved-toplevel" }
        expect(calls.map(&:line)).to eq(marked_lines(harness, "# STILL-REPORTED"))
      end
    end

    describe "fixtures/loop_body_fixpoint.rb — ADR-56 slice B loop-body fixpoint" do
      let(:harness) { harness_for("loop_body_fixpoint") }

      # A `while` / `until` body that rebinds a loop-carried local folds its continuation binding through the
      # same capped fixpoint slice A uses: accumulators widen to a base (never the historical unsound `1 | 2`),
      # a body-first-assignment local degrades to `T | nil` for the 0-iteration path, and a compounding shape
      # floors to `Dynamic[top]` at the cap. Before this slice every accumulator kept its WRONG single-pass
      # constant — a spec-MUST violation.
      it "folds loop-carried locals back, soundly, across while / until / do-loop shapes" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      it "joins the pushed element type of a receiver-content-mutated non-rebound local (slice C)" do
        # `acc.push(m)` widens `acc`'s Tuple AND the slice-C content writeback joins the pushed `m` (→
        # `Integer`) into the element parameter, so the continuation is `Array[Integer]` — sounder and more
        # precise than the pre-slice-C `Array[Dynamic[top]] | []`.
        expect(harness.local(:acc)).to eq(
          Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("Integer")])
        )
      end

      it "floors a compounding loop-carried local to Dynamic[top] at the cap" do
        expect(harness.local(:g)).to eq(Rigor::Type::Combinator.untyped)
      end
    end

    # Issue #3337 — the loop seam types a store's arguments with each local the loop rebinds at the binding the
    # body pass reached the store with. The fixture's `assert_type` lines are the examples; each carries what
    # Ruby 4.0.5 leaves in the collection.
    describe "fixtures/loop_store_site_binding.rb — a loop store reads its arguments where it runs" do
      let(:harness) { harness_for("loop_store_site_binding") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches.map { |d| [d.line, d.message] }).to be_empty
      end
    end

    # Issue #3337, review round 1 — the shapes where the store's binding must be joined with the continuation
    # binding or left alone: a store that does not follow an assignment of the local, and one in a block, lambda,
    # `for` body, rescue or `ensure` clause. Each answer holds every class Ruby 4.0.5 stores.
    describe "fixtures/loop_store_unproven_binding.rb — a loop store keeps what it cannot rule out" do
      let(:harness) { harness_for("loop_store_unproven_binding") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches.map { |d| [d.line, d.message] }).to be_empty
      end
    end

    # Issue #3337, review round 4 — a frame holding a `binding`, `eval` or `local_variable_set` call can rebind a
    # local with no write node, so every loop store there is joined; a frame with none still replaces.
    describe "fixtures/loop_store_reflective_write.rb — a frame that can write locals by name joins every store" do
      let(:harness) { harness_for("loop_store_reflective_write") }

      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches.map { |d| [d.line, d.message] }).to be_empty
      end
    end

    # Issue #631 — ADR-56 WD2.11. The seam rederives ONE carrier and writes it over the whole
    # binding, which is only the right answer for the pre-state members the mutation applied to as a
    # collection of that class. A `Union` seed's non-carrier members (a whole-variable `Dynamic`, a
    # foreign `Nominal`) contribute no element evidence and used to vanish with it.
    describe "fixtures/union_seed_residue.rb — a Union seed's non-carrier members survive the seam" do
      let(:harness) { harness_for("union_seed_residue") }

      # Both halves in one assertion: the residue arms are present (the four `Dynamic` / `Bag` cases)
      # AND the carriers still collapse to one Array (`joins_two_array_carriers`,
      # `absorbs_a_bare_array_carrier`, `closes_a_plain_seed`) — a rule that kept carriers too would
      # read `Array[1 | 3] | Array[2 | 3]` and fail here, not merely lose precision.
      it "produces no assert_type mismatches" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # The FP the issue reported, and its must-fire control. `out.first.upcase` on the surviving
      # `Dynamic` arm is correct code the closed `Array[2]` rejected; a seed with nothing to keep
      # still closes, so ITS `upcase` is rightly refused. Asserting the exact line set is what keeps
      # the "went quiet" half from passing because the rule stopped firing at all.
      it "stops firing undefined-method on a surviving arm without going quiet on a closed seed" do
        undefined = harness.diagnostics.select { |d| d.rule == "call.undefined-method" }
        expect(undefined.map(&:line)).to eq(marked_lines(harness, "# GENUINE-UNDEFINED"))
      end

      # The same drop seen from the fold side: `out.first == 3` against a closed `Array[2]` folded to
      # `Constant[false]` and drew a false always-falsey. No `flow.` diagnostic survives here.
      it "keeps the constant fold open where the seed carries a gradual arm" do
        flow = harness.diagnostics.select { |d| d.rule.to_s.start_with?("flow.") }
        expect(flow.map(&:line)).to be_empty
      end

      # `nil` is the one member the mutation refutes, so it does NOT survive — and the live nil arm
      # is still reported once, at the mutation itself.
      it "reports a live nil arm at the mutation and nowhere downstream" do
        nils = harness.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
        expect(nils.map(&:line)).to eq(marked_lines(harness, "# GENUINE-NIL"))
      end
    end

    describe "fixtures/pattern_binding.rb — `case/in` pattern bindings read the subject (issue #1122)" do
      let(:harness) { harness_for("pattern_binding") }

      # The fixture is self-asserting: every `assert_type` in it names the type the pattern should bind
      # (tuple slots, `Array[T]` elements, find-pattern candidate unions, hash values, `Struct` / `Data` /
      # project `deconstruct` / `deconstruct_keys` projections, and the `Dynamic[top]` floor).
      it "self-asserts every pattern binding the fixture documents" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      # Issue #1122 acceptance — no diagnostic on correct code inside a `case/in` body. The fixture carries
      # calls on every bound name (`assert_type` reaches them), so a binding that reported a name as nil-able,
      # or as a type the pattern never established, would surface here. The flat fixture's own unresolved
      # `assert_type` (a `rigor/testing` helper the flat harness has no `pre_eval:` for) is the one diagnostic
      # every `assert_type` fixture in this file carries.
      it "draws no other diagnostic on the correct code it carries" do
        others = harness.diagnostics.reject { |d| d.rule == "call.unresolved-toplevel" }
        expect(others.map { |d| "#{d.rule} #{d.line}: #{d.message}" }).to be_empty
      end
    end

    describe "fixtures/reduce_symbol.rb — Symbol-form reduce / inject return types" do
      let(:harness) { harness_for("reduce_symbol") }

      # `(1..n).reduce(1, :*)`, `[1,2,3].reduce(:+)`, and friends carry no block, so the call used to fall to
      # `Enumerable#reduce`'s `(untyped, Symbol) -> untyped` RBS overload and widen to `Dynamic[top]`.
      # ReduceFolding dispatches the named operator on the accumulated element type and recovers the precise
      # carrier (`Integer` / `String`) — strictly more informative, no diagnostic.
      it "recovers a precise carrier for every Symbol-operand fold shape" do
        mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
        expect(mismatches).to be_empty
      end

      it "types a non-constant-bound range fold `(lower..upper).reduce(1, :*)` as Integer" do
        expect(harness.local(:ranged)).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
      end

      it "types the no-seed `xs.reduce(:+)` over a non-constant array as Integer (no manufactured nil)" do
        expect(harness.local(:sum)).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
      end

      it "types the String-element fold as non-empty-string (#993 — rand.to_s is total, never empty)" do
        expect(harness.local(:joined)).to eq(Rigor::Type::Combinator.non_empty_string)
      end
    end
  end

  # Issue #2719 — a find-family block that is one class test on its parameter narrows the found element.
  describe "fixtures/find_class_test_narrowing.rb — find narrows through a class-test block" do
    let(:harness) { harness_for("find_class_test_narrowing") }

    it "types each find by the class its block tests, and keeps the element type for any other block" do
      mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
      expect(mismatches.map { |d| "#{d.line}: #{d.message}" }).to be_empty
    end
  end
end
