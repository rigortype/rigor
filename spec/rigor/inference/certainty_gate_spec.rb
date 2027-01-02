# frozen_string_literal: true

require "spec_helper"
require "rigor/source/node_children"

# Issue #3773 S3 — the one certainty gate (docs/internal-spec/inference-engine.md § "One certainty gate"). What each
# reader concludes through it is pinned in spec/integration/optimistic_doubt_matrix_spec.rb.
RSpec.describe Rigor::Inference::CertaintyGate do
  origin = Rigor::Inference::OptimisticOrigin

  let(:type) { Rigor::Type::Combinator.nominal_of("String") }
  let(:node) { Prism.parse("v", scopes: [[:v]]).value.statements.body.first }
  let(:scope) { Rigor::Scope.empty.with_local(:v, type) }

  def marked(cause) = cause ? scope.with_optimistic_local(:v, cause, miss: nil) : scope

  {
    nil => %i[truthy truthy],
    origin::IMPLICITLY_RETURNS_NIL => [nil, nil],
    origin::PLUGIN_NIL_FREE => [nil, nil],
    origin::COPIED => [nil, nil],
    origin::DERIVED => [:truthy, nil]
  }.each do |cause, (carrier, any_doubt)|
    it "over #{cause.inspect} answers a typing reader #{carrier.inspect} and a reporting one #{any_doubt.inspect}" do
      expect(described_class.truthiness(node, type, marked(cause), declines_on: :carrier)).to eq(carrier)
      expect(described_class.truthiness(node, type, marked(cause), declines_on: :any_doubt)).to eq(any_doubt)
      expect(described_class.truthiness(node, type, marked(cause), declines_on: :report)).to eq(any_doubt)
      expect(described_class.doubtful?(node, marked(cause), declines_on: :carrier)).to be(carrier.nil?)
      expect(described_class.doubtful?(node, marked(cause), declines_on: :any_doubt)).to be(any_doubt.nil?)
    end
  end

  describe "a report-only mark (#4315)" do
    let(:causes) { Rigor::Inference::OptimisticOrigin }

    let(:marked_scope) { marked(causes::REPORT_ONLY) }

    def parse(source) = Prism.parse(source, scopes: [%i[v w]]).value.statements.body.first

    it "is not there for a typing reader, on a binding or on a node" do
      marked_scope.record_optimistic_origin(node, causes::REPORT_ONLY)
      %i[carrier any_doubt].each do |mode|
        expect(described_class.truthiness(node, type, marked_scope, declines_on: mode)).to eq(:truthy)
      end
      expect([marked_scope.optimistic_local(:v), marked_scope.optimistic_origin(node)]).to eq([nil, nil])
    end

    ["v", "w = v", "(v)", "v && true", "true || v", "v.nil?", "!v", "v == nil"].each do |source|
      it "reaches a reader that reports through #{source}" do
        expect(described_class.truthiness(parse(source), type, marked_scope, declines_on: :report)).to be_nil
      end
    end

    it "does not reach a call that asks no nil question, or a value the mark is not bound to" do
      ["v.succ", "w"].each do |source|
        expect(described_class.doubtful?(parse(source), marked_scope, declines_on: :report)).to be(false)
      end
    end

    it "leaves the other side of a join as it was" do
      lookup = marked(causes::IMPLICITLY_RETURNS_NIL)
      [marked_scope.join(lookup), lookup.join(marked_scope)].each do |joined|
        expect(joined.optimistic_local(:v)).to eq(causes::IMPLICITLY_RETURNS_NIL)
      end
      expect(marked_scope.join(scope).optimistic_local(:v, report: true)).to eq(causes::DERIVED)
    end

    it "leaves a reporting reader answering what :any_doubt answers, for every other cause" do
      derived = parse("[v]")
      expect(described_class.doubtful?(derived, marked(causes::DERIVED), declines_on: :report)).to be(true)

      [nil, causes::IMPLICITLY_RETURNS_NIL, causes::PLUGIN_NIL_FREE, causes::COPIED, causes::DERIVED].each do |cause|
        expect(described_class.doubtful?(node, marked(cause), declines_on: :report))
          .to be(described_class.doubtful?(node, marked(cause), declines_on: :any_doubt))
      end
    end
  end

  # Issue #4165 — a record on an `&&` node of the members its falsey edge alone put in its value, and no mark.
  describe "the falsey-edge record (#4165)" do
    let(:edge) { Rigor::Inference::FalseyEdge }
    let(:instance) { Rigor::Type::Combinator.data_instance_of(members: { v: type }, class_name: "K") }
    let(:truth) { Rigor::Type::Combinator.constant_of(true) }
    let(:conjunction) { Prism.parse("v && true", scopes: [[:v]]).value.statements.body.first }

    it "records the instance for that node and leaves every reader of the gate as it was" do
      edge.record(conjunction, instance, truth, scope)
      expect(scope.falsey_edge_members(conjunction)).to eq([instance])
      expect(scope.sequence_doubt?(conjunction)).to be(false)
      [conjunction, conjunction.left].each do |read|
        expect(described_class.doubtful?(read, scope, declines_on: :report)).to be(false)
      end
    end

    it "records no member where the right operand holds the instance, and nothing where the fragment has none" do
      edge.record(conjunction, type, instance, scope)
      expect(scope.falsey_edge_members(conjunction)).to be_nil
      edge.record(conjunction, instance, instance, scope)
      expect(scope.falsey_edge_members(conjunction)).to eq([])
    end

    it "takes a record back when the node is typed again without an instance" do
      edge.record(conjunction, instance, truth, scope)
      edge.record(conjunction, type, truth, scope)
      expect(scope.falsey_edge_members(conjunction)).to eq([])
    end

    it "records nothing for an `||`, which skips on an edge the instance does take" do
      disjunction = Prism.parse("v || true", scopes: [[:v]]).value.statements.body.first
      edge.record(disjunction, instance, type, scope)
      expect(scope.falsey_edge_members(disjunction)).to be_nil
    end
  end

  # The type stands for every reader that types the program, whatever the mark says (#4152).
  it "answers a reader that reports nothing over a type that may be stale, and any other what the type proves" do
    stale = scope.with_report_doubt(%i[local v])
    answers = %i[carrier any_doubt report].to_h do |doubt|
      [doubt, described_class.truthiness(node, type, stale, declines_on: doubt)]
    end
    expect(answers).to eq(carrier: :truthy, any_doubt: :truthy, report: nil)
  end

  it "answers what the type proves, and nil where it proves nothing" do
    combinator = Rigor::Type::Combinator
    { combinator.constant_of(nil) => :falsey, combinator.constant_of(1) => :truthy,
      combinator.union(combinator.constant_of(nil), type) => nil, combinator.bot => nil }.each do |read, expected|
      expect(described_class.truthiness(node, read, scope, declines_on: :carrier)).to eq(expected)
    end
  end

  it "takes the reader's doubt with no default, and no other value" do
    expect { described_class.doubtful?(node, scope) }.to raise_error(ArgumentError, /declines_on/)
    expect { described_class.doubtful?(node, scope, declines_on: :nothing) }.to raise_error(ArgumentError, /:nothing/)
  end

  describe ".old_value_proven?" do
    {
      "v ||= 1" => [true, false], "v &&= 1" => [true, false], "v ||= m" => [true, false], "v &&= m" => [false, false],
      "@v ||= 1" => [true, false], "@v &&= 1" => [true, false],
      "@@v ||= 1" => [false, false], "$v &&= 1" => [false, false], "V ||= 1" => [false, false]
    }.each do |source, (unmarked, marked)|
      it "answers #{unmarked} for #{source}, and #{marked} with the old binding marked" do
        write = Prism.parse(source, scopes: [%i[v m]]).value.statements.body.first
        miss = scope.with_local(:m, type).with_optimistic_local(:m, :implicitly_returns_nil, miss: nil)
        expect(described_class.old_value_proven?(write, miss)).to be(unmarked)
        both = miss.with_optimistic_local(:v, :derived).with_optimistic_ivar(:@v, :derived)
        expect(described_class.old_value_proven?(write, both)).to be(marked)
      end
    end
  end

  # The ratchet: a reader that asks the raw judgment, the resolver or a mark table itself can forget what the gate
  # checks. It reads spellings, so a `send`, a `method(…)` or an alias passes it, and so does a verdict that asks
  # nothing: `Narrowing.exhausted_when_case?` is the one known, for the reason its comment gives.
  describe "as the only reader of the raw judgment" do
    # Any call on the resolver, whatever its name, so a new method is held until it is listed below and a call of a
    # removed one shows; and the arm a miss takes. `join` combines a clause's certainties and reads no doubt.
    missed = Rigor::Inference::ExpressionTyper::MissedClause.singleton_methods(false) - %i[join]
    tables = %i[optimistic_origin optimistic_local optimistic_ivar optimistic_origins optimistic_locals
                optimistic_ivars optimistic_local_miss optimistic_ivar_miss report_doubts]

    # `Narrowing.predicate_certainty(type)`, also receiverless inside `Narrowing` (`InferredParamGuard` has a
    # two-argument method of that name); any call on `OptimisticOrigin`; a mark table read off a scope.
    raw = lambda do |call|
      case call.name
      when :predicate_certainty then call.arguments&.arguments&.size == 1
      when :typing_cause then true
      when *missed then call.receiver&.slice.to_s.end_with?("MissedClause")
      when *tables then !call.receiver.nil?
      else call.receiver&.slice.to_s.end_with?("OptimisticOrigin")
      end
    end

    define_method(:breaches) do |source|
      found = []
      walk = lambda do |node, owner|
        owner = node.name if node.is_a?(Prism::DefNode)
        found << [owner, node.name] if node.is_a?(Prism::CallNode) && raw.call(node)
        node.rigor_each_child { |child| walk.call(child, owner) }
      end
      walk.call(Prism.parse(source).value, nil)
      found.uniq
    end

    raise_readers = %i[same_raise_marks? join_raise_marks hiding_raise_marks]
                    .product(%i[optimistic_locals optimistic_ivars])

    sig_gen_readers = [%i[optimistic_value? optimistic_local], %i[optimistic_value? optimistic_ivar],
                       %i[optimistic_call? optimistic_origin], %i[optimistic_write? optimistic_local],
                       %i[optimistic_write? optimistic_ivar]]

    # Each caller outside the owners, by file and method, with why it is not a reader the gate must stand in for.
    define_method(:listed) do
      {
        "certainty_gate.rb" => [%i[truthiness predicate_certainty], %i[old_value_proven? optimistic_local],
                                %i[old_value_proven? optimistic_ivar], %i[doubtful? typing_cause],
                                %i[doubtful? resolve], %i[doubtful? report_doubt?]],
        # What a miss answers at each clause of a `case` the gate doubts, and the arm it takes, beside the hits.
        "expression_typer/missed_clause.rb" => [%i[arm miss_answer]],
        # Keeps the declared type of the read that carries the mark itself, and reads which boolean a miss adds.
        "expression_typer.rb" => [%i[type_of_case_clauses arm],
                                  %i[widen_optimistic_predicate_constant optimistic_origin],
                                  %i[widen_optimistic_predicate_constant miss_answer]],
        # The write sites and the loop rebind carry a mark on and judge nothing.
        "statement_evaluator.rb" => [%i[optimistic_rhs_origin report_mark], %i[optimistic_rhs_miss miss_answer],
                                     %i[optimistic_origin_for resolve], %i[eval_multi_write destructuring_marks],
                                     %i[eval_multi_write destructuring_slot_mark]],
        # Asks whether a call's method can answer `nil` at all, which no mark records (the `&&` / `||` rule's case iii).
        "statement_evaluator/operand_proof.rb" => [%i[proof_carrying_call? nil_answers?]],
        "multi_target_binder.rb" => [%i[apply_bindings slot_cause]],
        "captured_locals.rb" => [%i[bind carry_local_mark], %i[bind_ivar carry_ivar_mark],
                                 %i[optimistic_mark optimistic_ivar], %i[optimistic_mark optimistic_local]],
        # A raise source's marks are compared by identity, joined and hidden at a rescue entry; they are carried on, and
        # no verdict reads them there (ADR-139 R2).
        "lib/rigor/scope/raise_edge.rb" => [%i[same_raise_marks? report_doubts], *raise_readers],
        # Marks a binding the reset past an operand's self-call did not widen in full, keeping a mark it had (#4501).
        "operand_ivar_rewrites.rb" => [%i[mark optimistic_ivar], %i[mark optimistic_ivar_miss]],
        # Asks which names are marked already, and marks more.
        "loop_report_doubt.rb" => [%i[held_in report_doubts]],
        # Carries the match globals' marks from the first pass past a `for` loop, and judges nothing (#4492).
        "loop_head_doubt.rb" => [%i[with_match_globals_of report_doubts]],
        # Asks which slots are marked already, and marks more.
        "slot_narrowing_escape/doubt_trigger.rb" => [%i[after report_doubts], %i[mark_slots report_doubts]],
        # A narrowed edge rebinds a name and carries its mark on: the falsey edge of a truthiness test, and every edge
        # the binding's miss answer does not fail (#3773 slice S5).
        "narrowing.rb" => [%i[predicate_scopes keep_narrowed_marks], %i[case_when_scopes keep_narrowed_marks],
                           %i[local_truthiness_edges carry_local_mark], %i[analyse_ivar carry_ivar_mark]],
        # The falsey fragment of an intersection asks what its type alone proves; it reads no mark (#4165).
        "narrowing/complements.rb" => [%i[narrow_falsey_other always_truthy_type?]],
        # The edges of a literal pattern are narrowed edges too (#4255).
        "narrowing/in_patterns.rb" => [%i[clause_scopes keep_narrowed_marks]],
        # The dispatcher records the mark on the call whose overload omits `nil`.
        "method_dispatcher/rbs_dispatch/return_translation.rb" => [%i[record_optimistic_nil_free optimistic_overload?]],
        "method_dispatcher/rbs_dispatch/enumerable_sum.rb" => [%i[combining_overload? matching_type_def]],
        # A Tuple's `any?` asks what each element's type alone proves. It holds no element's node, so it can read no
        # mark; an element that is nil-free only by an optimistic read still counts as truthy (#3773, #4515).
        "method_dispatcher/shape_dispatch.rb" => [%i[provably_truthy_element? truthy_witness?]],
        # `rigor sig-gen` adds the `nil` a lookup's own mark stands for; no verdict rests on it.
        "def_return_typer.rb" => sig_gen_readers
      }
    end

    it "finds no other caller in lib" do
      owners = %w[lib/rigor/inference/optimistic_origin.rb lib/rigor/inference/report_doubt.rb lib/rigor/scope.rb]
      root = File.expand_path("../../..", __dir__)
      found = (Dir.glob("lib/**/*.rb", base: root) - owners).to_h do |path|
        [path.delete_prefix("lib/rigor/inference/"),
         breaches(File.read(File.join(root, path), encoding: Encoding::UTF_8))]
      end
      expect(found.reject { |_, calls| calls.empty? }).to eq(listed)
    end

    it "sees each spelling a reader could use" do
      source = <<~RUBY
        def a(type) = predicate_certainty(type)
        def b(type) = Inference::Narrowing.predicate_certainty(type)
        def c(node) = OptimisticOrigin.typing_cause(node, scope).nil?
        def d(node) = Inference::OptimisticOrigin.resolve(node, scope).nil?
        def e(node) = OptimisticOrigin.operand(node, scope).nil?
        def f(node) = OptimisticOrigin.resolve_node(node, scope).nil?
        def g(node) = scope.optimistic_origin(node).nil?
        def h(node) = scope.optimistic_local(node.name).nil?
        def i(node) = scope.optimistic_ivars.key?(node.name)
        def j(node) = predicate_certainty(node, scope)
        def k(node) = OptimisticOrigin.any_doubt?(node, scope)
        def l(node) = OptimisticOrigin.miss_answer(node, scope)
        def m(mark) = Inference::OptimisticOrigin.bound_miss(mark)
        def n(node) = ExpressionTyper::MissedClause.arm(node, scope)
        def o(name) = scope.optimistic_local_miss(name)
        def q(node) = Inference::OptimisticOrigin.removed_reader(node)
        def p(node) = resolve(node)
      RUBY
      expect(breaches(source).map(&:first)).to eq(%i[a b c d e f g h i k l m n o q])
    end
  end
end
