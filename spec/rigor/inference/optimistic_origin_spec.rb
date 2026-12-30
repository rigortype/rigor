# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/inference/optimistic_origin"
require "delegate"
require "open3"
require "rbconfig"

# ADR-101. Every decline assertion here is paired with a case that MUST still elide: a decline is the
# easiest expectation in this repo to pass by accident, because any construction error also widens the
# type. The proof-side examples are the control, not decoration — if they stop eliding, the gate has
# become a blanket "never elide" and the declines below prove nothing.
RSpec.describe Rigor::Inference::OptimisticOrigin do
  let(:scope) { Rigor::Scope.empty }

  def evaluate(source)
    scope.evaluate(Prism.parse(source).value)
  end

  # Bind a carrier directly rather than reaching for a stdlib expression that happens to produce it. The
  # gemspec supports `rbs >= 3.0, < 5.0` and the two lines disagree on some core signatures (`ENV` among
  # them), so a fixture that infers its own carrier can fail for a reason that has nothing to do with the
  # behaviour under test. `Array` is used because `Array#first` carries the annotation on both lines.
  def evaluate_with(locals, source)
    base = locals.reduce(scope) { |acc, (name, type)| acc.with_local(name, type) }
    base.evaluate(Prism.parse(source, scopes: [locals.keys]).value)
  end

  def array_of_string
    Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("String")])
  end

  # `Hash[Symbol, V]`, whose computed-key `[]` is the read `RbsDispatch` types past the annotation. A literal
  # hash cannot stand in for it: its closed shape answers a computed key itself, with the nil arm the miss
  # produces, so a fixture built on one would pass these declines with no mark recorded at all.
  def hash_of(*values)
    value = Rigor::Type::Combinator.union(*values.map { |v| Rigor::Type::Combinator.constant_of(v) })
    Rigor::Type::Combinator.nominal_of("Hash", type_args: [Rigor::Type::Combinator.nominal_of("Symbol"), value])
  end

  def arms_of(type)
    return [type.value] if type.is_a?(Rigor::Type::Constant)

    type.members.map { |member| member.is_a?(Rigor::Type::Constant) ? member.value : member.describe }
  end

  describe "the cause it carries" do
    it "names the core-RBS annotation the dispatcher reads past" do
      expect(described_class::ANNOTATION).to eq("implicitly-returns-nil")
      expect(described_class::IMPLICITLY_RETURNS_NIL).to eq(:implicitly_returns_nil)
    end
  end

  describe ".always_truthy_type? on an integer range" do
    let(:combinator) { Rigor::Type::Combinator }
    let(:neg_infinity) { Rigor::Type::IntegerRange::NEG_INFINITY }
    let(:pos_infinity) { Rigor::Type::IntegerRange::POS_INFINITY }

    # Only `non-negative-int` is a size bound: `Range#size` answers nil for a range that does not count (#4315).
    # A range open below has a Symbol `min`, which must be read without an Integer method (#4257 crashed here).
    it "proves a range open below truthy, where `min` is a Symbol" do
      expect(described_class.always_truthy_type?(combinator.integer_range(neg_infinity, 0))).to be(true)
      expect(described_class.always_truthy_type?(combinator.integer_range(neg_infinity, pos_infinity))).to be(true)
    end

    it "does not prove a non-negative-int truthy, because it is the size bound" do
      expect(described_class.always_truthy_type?(combinator.non_negative_int)).to be(false)
    end

    it "proves an open-above range from 1 truthy" do
      expect(described_class.always_truthy_type?(combinator.positive_int)).to be(true)
    end

    it "proves a bounded range truthy" do
      expect(described_class.always_truthy_type?(combinator.integer_range(0, 5))).to be(true)
    end
  end

  describe "declines the elision when nil-freeness is a bet" do
    it "keeps both arms on a Union from a dynamic-key Hash read" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        if v then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "keeps both arms when the read yields a single Constant, which no carrier-shape gate can see" do
      # Every value of the hash shares one type, so `V` is a lone `Constant["x"]` — exactly as optimistic
      # as the union above, and indistinguishable from a genuine constant without provenance.
      type, = evaluate_with({ h: hash_of("x") }, <<~RUBY)
        v = h[key]
        if v then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "keeps both arms on a Nominal from `Array#first`" do
      type, = evaluate_with({ xs: array_of_string }, <<~RUBY)
        v = xs.first
        if v then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "keeps both arms on an `&&=` that stores through an optimistic read" do
      # `xs[i] &&= "y"` stores nothing when the slot is absent, so its value is `nil` there: the mark the
      # implicit `[]` read carries is the write's too.
      integer = Rigor::Type::Combinator.nominal_of("Integer")
      type, = evaluate_with({ xs: array_of_string, i: integer }, <<~RUBY)
        if (xs[i] &&= "y") then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines when the predicate is the read itself, with no intervening binding" do
      # A distinct path from the cases around it: the mark is read off the call node rather than off a
      # binding, so this pins the node-keyed side of the channel.
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        if h[key] then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "propagates the mark through an instance variable" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        @v = h[key]
        if @v then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "propagates the mark through a local-to-local copy" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        w = v
        if w then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines `unless` on the same carrier" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        unless v then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end
  end

  # Issue #2306. A miss reaches the join after a truthiness test through the falsey edge, the implicit `else`
  # of an `if` with none, so that edge keeps the mark and the join keeps the arm that holds it. The truthy edge
  # proves the value non-nil and drops it.
  describe "keeps the mark on the falsey edge of a truthiness test" do
    def mark_after(source)
      _, post = evaluate_with({ h: hash_of("x", "y"), c: Rigor::Type::Combinator.nominal_of("Integer") }, source)
      [post.optimistic_local(:v), post.optimistic_ivar(:@v)].compact.first
    end

    {
      "an `if` with no else" => "v = h[key]\nif v then c end",
      "a modifier `if` over `&&`" => "v = h[key]\nc if v && c",
      "an `unless` with no else" => "v = h[key]\nunless v then c end",
      "an `if` with an empty else" => "v = h[key]\nif v\nelse\nend",
      "an `if` whose arm raises" => "v = h[key]\nif v then raise \"x\" end",
      "a nested `if`" => "v = h[key]\nif v\n  if c then 1 end\nend",
      "an assignment in the condition" => "if (v = h[key]) then c end",
      "an instance variable" => "@v = h[key]\nif @v then c end"
    }.each do |label, source|
      it "after #{label}" do
        expect(mark_after(source)).to eq(described_class::IMPLICITLY_RETURNS_NIL)
      end
    end

    it "drops it on the truthy edge and keeps it on the falsey edge" do
      _, post = evaluate_with({ h: hash_of("x", "y") }, "v = h[key]")
      predicate = Prism.parse("v", scopes: [[:v]]).value.statements.body.first
      truthy, falsey = Rigor::Inference::Narrowing.predicate_scopes(predicate, post)

      expect(post.optimistic_local(:v)).to eq(described_class::IMPLICITLY_RETURNS_NIL)
      expect(truthy.optimistic_local(:v)).to be_nil
      expect(falsey.optimistic_local(:v)).to eq(described_class::IMPLICITLY_RETURNS_NIL)
    end

    it "is cleared by a rebinding in the arm a miss takes (a guard: the write drops it)" do
      expect(mark_after("v = h[key]\nv = \"d\" unless v")).to be_nil
    end
  end

  # Issue #3773 S5. A narrowing rebinds through `Scope#with_local`, which drops the mark as a write must, so the
  # edges take it back unless the binding's miss answer fails the narrowing. Each keep here is paired with the edge
  # of the same predicate that must drop it: a pass that kept every mark would make the binding doubtful for good.
  describe ".keep_narrowed_marks" do
    let(:lookup) { described_class::IMPLICITLY_RETURNS_NIL }
    let(:string) { Rigor::Type::Combinator.nominal_of("String") }
    let(:marked) { scope.with_local(:v, string).with_optimistic_local(:v, lookup, miss: nil) }

    def edges_of(source, entry)
      predicate = Prism.parse(source, scopes: [[:v]]).value.statements.body.first
      Rigor::Inference::Narrowing.predicate_scopes(predicate, entry)
    end

    def marks_of(source, entry, reader = :optimistic_local, name = :v)
      edges_of(source, entry).map { |edge| edge.public_send(reader, name) }
    end

    {
      "v.is_a?(String)" => [nil, :implicitly_returns_nil],
      "v.is_a?(Symbol)" => [nil, :implicitly_returns_nil],
      "v.kind_of?(String)" => [nil, :implicitly_returns_nil],
      "v.instance_of?(String)" => [nil, :implicitly_returns_nil],
      "String === v" => [nil, :implicitly_returns_nil],
      'v == "a"' => [nil, :implicitly_returns_nil],
      'v != "a"' => [:implicitly_returns_nil, nil],
      "v.nil?" => [:implicitly_returns_nil, nil],
      "!v" => [:implicitly_returns_nil, nil],
      "!v.is_a?(String)" => [:implicitly_returns_nil, nil],
      'v.is_a?(String) || v == "a"' => [nil, :implicitly_returns_nil],
      "v.is_a?(String) && v.empty?" => [nil, :implicitly_returns_nil],
      "v.nil? || v.empty?" => [:implicitly_returns_nil, nil]
    }.each do |source, expected|
      it "answers #{expected.inspect} on the edges of `#{source}` for a binding that misses to nil" do
        expect(marks_of(source, marked)).to eq(expected)
      end
    end

    it "keeps the cause and the miss answer the binding recorded" do
      derived = scope.with_local(:v, string).with_optimistic_local(:v, described_class::DERIVED, miss: nil)
      falsey = edges_of("v.is_a?(String)", derived).last

      expect(falsey.optimistic_local(:v)).to eq(described_class::DERIVED)
      expect(falsey.optimistic_local_miss(:v)).to be_nil
    end

    # A mark that recorded no answer cannot be probed, so it is left as the narrowing left it: dropped, but for the
    # falsey edge of a truthiness test, which carried it before this rule (#2306).
    it "leaves a mark that recorded no miss answer as the narrowing left it" do
      unknown = scope.with_local(:v, string).with_optimistic_local(:v, described_class::DERIVED)

      expect(marks_of("v", unknown)).to eq([nil, described_class::DERIVED])
      expect(marks_of("v.is_a?(String)", unknown)).to eq([nil, nil])
      expect(marks_of("v.nil?", unknown)).to eq([nil, nil])
    end

    it "tests the recorded answer, not nil: a binding that misses to true keeps its mark where true passes" do
      bool = Rigor::Type::Combinator.constant_of(false)
      missing_true = scope.with_local(:v, bool).with_optimistic_local(:v, lookup, miss: true)

      expect(marks_of("v.nil?", missing_true)).to eq([nil, lookup])
      expect(marks_of("v.is_a?(String)", missing_true)).to eq([nil, lookup])
      expect(marks_of("v == true", missing_true)).to eq([lookup, nil])
    end

    it "keeps an instance variable's mark the same way" do
      either = Rigor::Type::Combinator.union(string, Rigor::Type::Combinator.nominal_of("Integer"))
      entry = scope.with_ivar(:@v, either).with_optimistic_ivar(:@v, lookup, miss: nil)

      expect(marks_of("@v.is_a?(String)", entry, :optimistic_ivar, :@v)).to eq([nil, lookup])
      expect(marks_of("!@v", entry, :optimistic_ivar, :@v)).to eq([lookup, nil])
    end

    it "leaves the mark of a name the narrowing does not rebind, and of an unmarked one" do
      other = marked.with_local(:w, string).with_optimistic_local(:w, lookup, miss: nil)
      predicate = Prism.parse("v.is_a?(String)", scopes: [%i[v w]]).value.statements.body.first
      edges = Rigor::Inference::Narrowing.predicate_scopes(predicate, other)

      expect(edges.map { |edge| edge.optimistic_local(:w) }).to eq([lookup, lookup])
      expect(marks_of("v.is_a?(String)", scope.with_local(:v, string))).to eq([nil, nil])
    end

    it "keeps the mark on the edge a when's three-valued miss verdict admits, and drops it on an unknown condition" do
      subject_node = Prism.parse("v", scopes: [[:v]]).value.statements.body.first
      edges = lambda do |*conds|
        conditions = conds.map { |condition| Prism.parse(condition).value.statements.body.first }
        Rigor::Inference::Narrowing.case_when_scopes(subject_node, conditions, marked)
                                   .map { |edge| edge.optimistic_local(:v) }
      end

      expect(edges.call("String")).to eq([nil, lookup])
      expect(edges.call("NilClass")).to eq([lookup, nil])
      expect(edges.call("Object")).to eq([lookup, nil])
      expect(edges.call("nil", '""')).to eq([lookup, nil])
      expect(edges.call('"a"')).to eq([nil, lookup])
      expect(edges.call("(1)")).to eq([nil, lookup])
      expect(edges.call("0", "1")).to eq([nil, lookup])
      expect(edges.call("(1..3)")).to eq([nil, lookup])
      # Unknown conditions (`k`, `"a".freeze`, `*k`, lambdas, non-class constants) may admit `nil` at runtime, so
      # both edges drop the mark (matching pre-S5 behaviour).
      expect(edges.call("k")).to eq([nil, nil])
      expect(edges.call('"a".freeze')).to eq([nil, nil])
      expect(edges.call("*k")).to eq([nil, nil])
      expect(edges.call("->(x) { x.nil? }")).to eq([nil, nil])
      expect(edges.call("String", "k")).to eq([nil, nil])
    end

    describe "called with edges of its own" do
      let(:narrowed) { marked.with_local(:v, string) }

      it "answers nil for no edges, and the edges themselves when none lost a mark, without probing" do
        untouched = [marked, marked.with_self_type(string)]
        expect(described_class.keep_narrowed_marks(marked, nil) { raise "probed" }).to be_nil
        expect(described_class.keep_narrowed_marks(marked, untouched) { raise "probed" }).to equal(untouched)
      end

      it "probes over the miss answer on private side tables" do
        probes = []
        described_class.keep_narrowed_marks(marked, [narrowed, narrowed]) do |probe|
          probes << probe
          nil
        end

        expect(probes.map { |probe| probe.local(:v) }).to eq([Rigor::Type::Combinator.constant_of(nil)])
        expect(probes.first.optimistic_origins).not_to equal(marked.optimistic_origins)
        expect(probes.first.optimistic_local(:v)).to be_nil
      end

      it "keeps the mark on both edges when the narrowing says nothing about the probe" do
        kept = described_class.keep_narrowed_marks(marked, [narrowed, narrowed]) { nil }
        expect(kept.map { |edge| edge.optimistic_local(:v) }).to eq([lookup, lookup])
      end

      it "drops it on the edge the probe reads as bot only" do
        bot = Rigor::Type::Combinator.bot
        kept = described_class.keep_narrowed_marks(marked, [narrowed, narrowed]) do |probe|
          [probe.with_local(:v, bot), probe]
        end
        expect(kept.map { |edge| edge.optimistic_local(:v) }).to eq([nil, lookup])
      end

      it "does not probe a mark that recorded no answer, and leaves it dropped" do
        unknown = scope.with_local(:v, string).with_optimistic_local(:v, lookup)
        kept = described_class.keep_narrowed_marks(unknown, [narrowed, narrowed]) { raise "probed" }
        expect(kept.map { |edge| edge.optimistic_local(:v) }).to eq([nil, nil])
      end

      # Review round 2 of #4026: a probe a name, the others as the program binds them.
      it "probes each name that lost its mark alone, bound to its own miss answer" do
        both = marked.with_local(:w, string).with_optimistic_local(:w, lookup, miss: false)
        lost = [both.with_local(:v, string).with_local(:w, string)] * 2
        probes = []
        kept = described_class.keep_narrowed_marks(both, lost) do |probe|
          probes << [probe.local(:v).describe, probe.local(:w).describe]
          [probe.with_local(:v, Rigor::Type::Combinator.bot), probe.with_local(:w, Rigor::Type::Combinator.bot)]
        end

        expect(probes).to eq([%w[nil String], %w[String false]])
        expect(kept.map { |edge| [edge.optimistic_local(:v), edge.optimistic_local(:w)] })
          .to eq([[nil, lookup], [lookup, nil]])
      end

      # One narrowing can read another name's value: `v` misses past the guard when `w` hits.
      it "keeps a mark whose miss reaches the edge only while another name hits" do
        both = marked.with_local(:w, string).with_optimistic_local(:w, lookup, miss: nil)
        source = "v.is_a?(String) ? w.nil? : !w.nil?"
        predicate = Prism.parse(source, scopes: [%i[v w]]).value.statements.body.first
        truthy, = Rigor::Inference::Narrowing.predicate_scopes(predicate, both)

        expect([truthy.optimistic_local(:v), truthy.optimistic_local(:w)]).to eq([lookup, lookup])
      end

      it "keeps each name's mark by its own miss through a composed predicate" do
        both = marked.with_local(:w, string).with_optimistic_local(:w, lookup, miss: nil)
        marks = lambda do |source|
          predicate = Prism.parse(source, scopes: [%i[v w]]).value.statements.body.first
          Rigor::Inference::Narrowing.predicate_scopes(predicate, both)
                                     .map { |edge| [edge.optimistic_local(:v), edge.optimistic_local(:w)] }
        end

        expect(marks.call("v && w")).to eq([[nil, nil], [lookup, lookup]])
        expect(marks.call("v || w")).to eq([[lookup, lookup], [lookup, lookup]])
        expect(marks.call("v.nil? && w")).to eq([[lookup, nil], [lookup, lookup]])
        expect(marks.call("v.is_a?(String) || w.nil?")).to eq([[lookup, lookup], [lookup, nil]])
      end

      # The probe types the predicate a second time over a value the program may never hold.
      it "runs the probe outside `rigor trace` and the effect collection" do
        accumulator = Rigor::Effects::Collector.const_get(:ACCUMULATOR)
        seen = :unread
        edges = [narrowed, narrowed]
        events = Rigor::Inference::FlowTracer.record do
          Rigor::Effects::Collector.collect_for("probe.rb") do
            described_class.keep_narrowed_marks(marked, edges) do |probe|
              seen = Rigor::TypingState.current[accumulator]
              [probe.with_local(:traced, string), probe]
            end
          end
        end

        expect(seen).to be_nil
        expect(events).to eq([])
      end

      it "traces a guard over a marked binding as it traces the same guard over an unmarked one" do
        predicate = Prism.parse("v.is_a?(String)", scopes: [[:v]]).value.statements.body.first
        trace = lambda do |entry|
          Rigor::Inference::FlowTracer.record { Rigor::Inference::Narrowing.predicate_scopes(predicate, entry) }
                                      .map { |event| [event.kind, event.data] }
        end

        expect(trace.call(marked)).to eq(trace.call(scope.with_local(:v, string)))
        expect(trace.call(marked)).not_to be_empty
      end
    end
  end

  # Issue #313. The mark attaches to a value, but every consumer reads a predicate *expression*, and the
  # guard people actually write is `v.nil?` rather than the bare carrier. Each of these shapes folded to an
  # unmarked `Constant` before the derivation, so the elision deleted the branch the program takes on a miss.
  describe "derives the mark through the predicate fold" do
    it "declines through `.nil?`" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        if v.nil? then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines through a `||` composition of two `.nil?` guards" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        w = h[other]
        if v.nil? || w.nil? then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines through a `&&` composition of two negated `.nil?` guards" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        w = h[other]
        if !v.nil? && !w.nil? then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines when only one operand of the composition is optimistic" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        s = "abc".upcase
        if s.nil? || v.nil? then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines through a parenthesised guard" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        if (v.nil?) then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "carries the derived mark onto a local bound to the guard's result" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        missing = v.nil?
        if missing then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    # The control side of the derivation: the same syntax over proof-carrying carriers MUST still elide,
    # otherwise the four declines above are passing because `.nil?` stopped folding at all.
    it "still elides `.nil?` over a proof-carrying carrier" do
      type, = evaluate(<<~RUBY)
        v = "abc".upcase
        if v.nil? then "none" else 1 end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides a `||` composition over proof-carrying carriers" do
      type, = evaluate(<<~RUBY)
        v = "abc".upcase
        w = "def".upcase
        if v.nil? || w.nil? then "none" else 1 end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides a `&&` composition of negated guards over proof-carrying carriers" do
      type, = evaluate(<<~RUBY)
        v = "abc".upcase
        w = "def".upcase
        if !v.nil? && !w.nil? then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides `.nil?` over a static-key read, which cannot miss" do
      type, = evaluate(<<~RUBY)
        h = { a: "x", b: "y" }
        v = h[:a]
        if v.nil? then "none" else 1 end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    # Issue #1094 — `v == nil` is `v.nil?` spelled as a comparison, on either side and through every equality
    # operator. Paired with the proof-carrying control below and the non-nil comparison that must not derive.
    it "declines through a comparison with the nil literal, either side and every equality spelling" do
      ["v == nil", "nil == v", "v != nil", "nil != v", "v.eql?(nil)", "v.equal?(nil)", "nil === v"].each do |guard|
        type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
          v = h[key]
          if #{guard} then "none" else 1 end
        RUBY

        expect(arms_of(type)).to contain_exactly(1, "none"), "for #{guard}"
      end
    end

    it "still elides a comparison with the nil literal over a proof-carrying carrier" do
      type, = evaluate(<<~RUBY)
        v = "abc".upcase
        if v == nil then "none" else 1 end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "does not derive through a comparison with a non-nil value or with an argument list that is not one nil" do
      node = Prism.parse("v == 1").value.statements.body.first
      scope_with_mark = scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                             .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL)
      expect(described_class.resolve(node, scope_with_mark)).to be_nil
      both_nil = Prism.parse("nil == nil").value.statements.body.first
      expect(described_class.resolve(both_nil, scope_with_mark)).to be_nil
      guard = Prism.parse("v == nil", scopes: [[:v]]).value.statements.body.first
      expect(described_class.resolve(guard, scope_with_mark)).to eq(described_class::IMPLICITLY_RETURNS_NIL)
    end

    # Issue #4165 — an `||=` whose old value is always truthy never reaches its right-hand side, so that
    # side's mark is not the write's.
    def or_write_cause(old_type)
      node = Prism.parse("d ||= v", scopes: [%i[d v]]).value.statements.body.first
      marked = scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                    .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL)
      described_class.resolve(node, marked.with_local(:d, old_type))
    end

    it "keeps the right-hand side's mark off an `||=` over an always-truthy old value" do
      combinator = Rigor::Type::Combinator
      [
        combinator.integer_range(0, 5),
        combinator.float_range(1.0, 5.0),
        combinator.data_class_of(members: [:v]),
        combinator.struct_class_of(members: [:v]),
        combinator.non_empty_lowercase_string
      ].each { |type| expect(or_write_cause(type)).to be_nil, type.describe }
    end

    it "keeps the right-hand side's mark on an `||=` over an old value that may be falsey" do
      combinator = Rigor::Type::Combinator
      nilable = combinator.union(combinator.nominal_of("String"), combinator.constant_of(nil))
      [
        combinator.data_instance_of(members: {}, class_name: "D"),
        combinator.struct_instance_of(members: {}, class_name: "S"),
        combinator.bound_method_of(combinator.constant_of(1), :abs),
        combinator.intersection(combinator.nominal_of("Object"), nilable),
        combinator.intersection(combinator.untyped, combinator.nominal_of("String"))
      ].each do |type|
        expect(or_write_cause(type)).to eq(described_class::IMPLICITLY_RETURNS_NIL), type.describe
      end
    end

    it "does not derive through a value predicate, which is not a statement about nil-ness" do
      # `empty?` folds from the carrier's *value*, and the mark is about its nil-freeness only. Deriving
      # through it would widen this channel into a general taint and silence honest verdicts.
      expect(described_class::NIL_COLLAPSING_PREDICATES).to contain_exactly(:nil?, :!)
    end

    # Issue #3322 — ActiveSupport's `present?` / `blank?` are value predicates on a hit, but a miss answers a
    # fixed boolean (`nil.present?` is false, `nil.blank?` true), so a fold over a marked carrier is a bet.
    def nil_class_declaring(*names, accessibility: :public)
      methods = names.to_h { |name| [name, instance_double(RBS::Definition::Method, accessibility: accessibility)] }
      allow(Rigor::Reflection).to receive(:instance_definition).and_call_original
      allow(Rigor::Reflection).to receive(:instance_definition).with("NilClass", scope: anything)
                                                               .and_return(instance_double(RBS::Definition,
                                                                                           methods: methods))
    end

    it "derives through an argument-free, blockless present? or blank?, answering nil's value on a miss" do
      nil_class_declaring(:present?, :blank?)
      scope_with_mark = scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                             .with_optimistic_local(:v, described_class::PLUGIN_NIL_FREE, miss: nil)
      parse = ->(source) { Prism.parse(source, scopes: [[:v]]).value.statements.body.first }
      { "v.present?" => false, "v.blank?" => true, "!v.present?" => true }.each do |source, miss|
        expect(described_class.resolve(parse.call(source), scope_with_mark)).to eq(described_class::PLUGIN_NIL_FREE)
        expect(described_class.miss_answer(parse.call(source), scope_with_mark)).to be(miss), source
      end
      # #3773 S2 — with an argument or a block the call is no presence predicate, but `nil` still answers it, so
      # the default arm passes the doubt on; `nil` does not answer `empty?`, so row L1 drops it.
      %w[v.present?(1) v.blank?{}].each do |source|
        expect(described_class.resolve(parse.call(source), scope_with_mark)).to eq(described_class::DERIVED), source
      end
      expect(described_class.resolve(parse.call("v.empty?"), scope_with_mark)).to be_nil
    end

    # #3773 S2 — a private `NilClass` method (a `Kernel` function) raises on an explicit receiver: row L1 holds.
    it "drops the doubt through a call NilClass declares only as private" do
      nil_class_declaring(:select, accessibility: :private)
      scope_with_mark = scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                             .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL, miss: nil)
      node = Prism.parse("v.select { 1 }", scopes: [[:v]]).value.statements.body.first
      expect(described_class.resolve(node, scope_with_mark)).to be_nil
      nil_class_declaring(:select)
      expect(described_class.resolve(node, scope_with_mark)).to eq(described_class::DERIVED)
    end

    # Without ActiveSupport's `NilClass#present?` a miss raises instead of answering, so the fold stands.
    it "does not derive through present? or blank? when NilClass does not declare them" do
      nil_class_declaring
      scope_with_mark = scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                             .with_optimistic_local(:v, described_class::PLUGIN_NIL_FREE, miss: nil)
      %w[v.present? v.blank?].each do |source|
        node = Prism.parse(source, scopes: [[:v]]).value.statements.body.first
        expect(described_class.resolve(node, scope_with_mark)).to be_nil, source
      end
    end
  end

  # Issue #1172 — the derivation above lets the in-scope consumers decline, but it does not change the
  # predicate call's *type*: `v.nil?` still answered `Constant[false]`. A type is what a method's return
  # summary carries across the boundary, and the mark is not — so a helper ending in `!h[k].nil?`
  # published `Constant[true]`, and the caller's `if helper(...)` reported `flow.always-truthy-condition`
  # on a guard that is live at run time. The predicate's answer is `bool` when a mark derives, so nothing
  # proof-shaped crosses the boundary.
  describe "the predicate's own type answer does not fold on a marked carrier" do
    it "answers `bool`, not `false`, for `.nil?` on an optimistically nil-free carrier" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        v.nil?
      RUBY

      expect(type.describe).to eq("bool")
    end

    it "answers `bool`, not `true`, for `!` applied to a marked carrier's `.nil?`" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        !v.nil?
      RUBY

      expect(type.describe).to eq("bool")
    end

    it "does not let the fold reach a caller through a method's return summary", type: :runner do
      # `Scope#evaluate` alone does not run inter-procedural inference, so the boundary case needs the
      # Runner: the helper's `!h[k].nil?` published `Constant[true]` before the fix, and the caller's
      # `if duck?(...)` reported `flow.always-truthy-condition` on a guard a missing key makes live. The
      # table is declared rather than assigned a literal, whose shape would answer the read with its nil arm.
      diagnostics = analyze(<<~RUBY, sig: { "table.rbs" => "TABLE: Hash[Symbol, Integer]\n" }).diagnostics
        def duck?(k)
          !TABLE[k].nil?
        end
        if duck?(k)
          puts "yes"
        end
      RUBY

      expect(diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }).to be_empty
    end

    it "still folds `.nil?` on a proof-carrying carrier (the control)" do
      type, = evaluate(<<~RUBY)
        v = "abc".upcase
        v.nil?
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(false))
    end
  end

  # The `&&` / `||` value-position gate, the second of the three consumers the spec binds. Its failure mode
  # is not a diagnostic but a discarded operand: `MAP[key] || key` is written because the lookup can miss.
  describe "the `&&` / `||` value-polarity gate" do
    def type_of_last_write(source, locals = {})
      ast = Prism.parse(source, scopes: [locals.keys]).value
      base = locals.reduce(scope) { |acc, (name, type)| acc.with_local(name, type) }
      _type, after = base.evaluate(ast)
      target = nil
      collect = lambda do |node|
        return unless node.is_a?(Prism::Node)

        target = node.value if node.is_a?(Prism::LocalVariableWriteNode) && node.name == :probe
        node.compact_child_nodes.each { |child| collect.call(child) }
      end
      collect.call(ast)
      after.type_of(target)
    end

    it "keeps the author's fallback when the left operand is optimistically nil-free" do
      # A uniform-valued hash reads as a lone `Constant`, so the `Constant`-only gate cannot see the
      # difference — this is the `MAP[key] || key` counter-example the spec names.
      type = type_of_last_write(<<~RUBY, { h: hash_of(1) })
        probe = h[key] || 5
      RUBY

      expect(arms_of(type)).to contain_exactly(1, 5)
    end

    it "still short-circuits on a genuine constant left operand (the control)" do
      type = type_of_last_write("probe = 1 || 5")

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end
  end

  describe "still elides when nil-freeness is a property of the value (the control)" do
    it "elides on a Nominal whose class excludes nil — the same carrier class as the declining case" do
      # The pair that carries this ADR: `xs.first` above and `xs` here are the same carrier class, and only
      # provenance separates them. If this stops eliding, the gate has become a blanket "never elide".
      type, = evaluate_with({ xs: array_of_string }, <<~RUBY)
        if xs then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "elides on a genuine Constant" do
      type, = evaluate(<<~RUBY)
        v = "abc".upcase
        if v then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "elides on an `&&=` through a Tuple slot, whose element is known to be present" do
      type, = evaluate(<<~RUBY)
        t = ["a"]
        if (t[0] &&= "y") then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "elides on a literal predicate" do
      type, = evaluate('if true then 1 else "none" end')

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "elides on a static-key read, which `ShapeDispatch` resolves precisely rather than optimistically" do
      type, = evaluate(<<~RUBY)
        h = { a: "x" }
        v = h[:a]
        if v then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "elides on `Array#first` over a Tuple, where the receiver proves the read cannot miss" do
      type, = evaluate(<<~RUBY)
        v = ["a", "b"].first
        if v then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "rebinding a local to a proof-carrying value clears the mark" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]
        v = "abc".upcase
        if v then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end
  end

  describe "a carrier that is honestly optional still declines, for its own reason" do
    it "keeps both arms on an RBS-declared optional return" do
      type, = evaluate(<<~RUBY)
        v = "abc".match(/x/)
        if v then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end
  end

  # Issue #1093 — a short array pads a destructured slot with `nil`, so `a, b = xs` binds each fixed slot
  # to `T` under the same bet as `xs.first`, on the statement and the block surface alike.
  describe "destructuring an Array[T]" do
    def array_of_array_of_string
      Rigor::Type::Combinator.nominal_of("Array", type_args: [array_of_string])
    end

    it "declines on a statement-level fixed slot, matching `xs.first`" do
      type, = evaluate_with({ xs: array_of_string }, <<~RUBY)
        a, b = xs
        if b.nil? then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines on a trailing slot after a rest" do
      type, = evaluate_with({ xs: array_of_string }, <<~RUBY)
        *init, last = xs
        if last then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines on an auto-splatted block parameter" do
      type, = evaluate_with({ xs: array_of_array_of_string }, <<~RUBY)
        xs.map { |g, h| if h then 1 else "none" end }
      RUBY

      expect(type.describe).to eq(Rigor::Type::Combinator.nominal_of(
        "Array", type_args: [Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.constant_of(1), Rigor::Type::Combinator.constant_of("none")
        )]
      ).describe)
    end

    it "still elides on a Tuple slot, whose element is known to be present" do
      type, = evaluate(<<~RUBY)
        a, b = ["x", "y"]
        if b then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    # Issue #1094 — a union right-hand side marks a name when any member marked it, so the Array member's
    # short-array bet survives a join with a Tuple member whose slot is present.
    it "declines on a slot a union's Array[T] member marked, even joined with a present Tuple slot" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"),
                                               Rigor::Type::Combinator.nominal_of("String"))
      mixed = Rigor::Type::Combinator.union(tuple, array_of_string)
      type, = evaluate_with({ xs: mixed }, <<~RUBY)
        a, b = xs
        if b.nil? then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines on a slot softened from `Array[T] | nil`, whose nil member wraps to [nil]" do
      optional = Rigor::Type::Combinator.union(array_of_string, Rigor::Type::Combinator.constant_of(nil))
      type, = evaluate_with({ xs: optional }, <<~RUBY)
        a, b = xs
        if a then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines `== nil` / `!= nil` on a slot softened out of a union (the #1094 review repros)" do
      tuple = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.constant_of("x"),
                                               Rigor::Type::Combinator.constant_of("y"))
      found = Rigor::Type::Combinator.union(tuple, Rigor::Type::Combinator.constant_of(nil))
      { "if k == nil then \"none\" else 1 end" => [1, "none"],
        "if k != nil then 1 else \"none\" end" => [1, "none"] }.each do |guard, arms|
        type, = evaluate_with({ found: found }, "k, v = found\n#{guard}\n")
        expect(arms_of(type)).to match_array(arms), "for #{guard}"
      end
    end

    # Issue #1110 — an instance-variable target takes the same bet, recorded through `Scope#with_optimistic_ivar`.
    it "declines on an instance-variable fixed slot, matching `@x = xs.first`" do
      type, = evaluate_with({ xs: array_of_string }, <<~RUBY)
        @a, @b = xs
        if @b.nil? then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "still elides on an instance-variable Tuple slot" do
      type, = evaluate(<<~RUBY)
        @a, @b = ["x", "y"]
        if @b then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides on the nil slot of a wrapped scalar, which is exact rather than a bet" do
      type, = evaluate(<<~RUBY)
        a, b = 1
        if b then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of("none"))
    end

    it "still elides on a statement-level rest, which is an Array even when the source is short" do
      type, = evaluate_with({ xs: array_of_string }, <<~RUBY)
        a, *rest = xs
        if rest then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end
  end

  # A multiple assignment from an optimistically nil-free value binds `nil` to every fixed slot on a miss
  # (`k, v = nil`), so each slot's nil-freeness is the same bet; a literal right-hand side hands each slot its
  # own element's. A plain element read is the boundary: `pairs.first.last` raises on a miss rather than
  # producing a value, so it keeps eliding, while `pairs.first&.last` is `nil` exactly on the miss — and
  # `&.` skips only that one call, so `pairs.first&.last.abs` raises on the miss and keeps eliding too.
  describe "destructuring or safe-navigating an optimistically nil-free value" do
    def pairs
      pair = Rigor::Type::Combinator.tuple_of(Rigor::Type::Combinator.nominal_of("String"),
                                              Rigor::Type::Combinator.nominal_of("Integer"))
      Rigor::Type::Combinator.nominal_of("Array", type_args: [pair])
    end

    it "declines on every fixed slot of a destructured `Array#first`" do
      %w[k v].each do |slot|
        type, = evaluate_with({ pairs: pairs }, <<~RUBY)
          k, v = pairs.first
          if #{slot} then 1 else "none" end
        RUBY

        expect(arms_of(type)).to contain_exactly(1, "none"), "for #{slot}"
      end
    end

    it "declines when the destructured value was first bound to a local" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        pair = pairs.first
        k, _v = pair
        if k then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines through `.nil?` on a destructured slot" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        k, _v = pairs.first
        if k.nil? then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines on an instance-variable slot of a destructured `Array#first`" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        @k, _v = pairs.first
        if @k then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines on the slot a literal right-hand side fills from the marked element" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        x, _y = pairs.first, 1
        if x then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines on a nested target under the marked element of a literal right-hand side" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        (k, _v), _w = pairs.first, 1
        if k then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines on a trailing slot a literal right-hand side fills from the marked element after a rest" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        _a, *_mid, z = 1, 2, pairs.first
        if z then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines on a safe-navigation read of the carrier" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        if pairs.first&.last then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines through `.nil?` over a safe-navigation read" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        if pairs.first&.last.nil? then "none" else 1 end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "declines on a local bound to a safe-navigation read of a dynamic-key Hash read" do
      type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
        v = h[key]&.upcase
        if v then 1 else "none" end
      RUBY

      expect(arms_of(type)).to contain_exactly(1, "none")
    end

    it "still elides on a plain element read, which raises on a miss rather than producing nil" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        if pairs.first.last then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides on a plain call chained after the safe navigation, which Ruby sends to the nil and raises" do
      # `&.` skips only the one call: on a miss `pairs.first&.last.abs` is `nil.abs`, a NoMethodError.
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        if pairs.first&.last.abs then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides on a safe-navigation read of a proof-carrying receiver" do
      type, = evaluate_with({ s: Rigor::Type::Combinator.nominal_of("String") }, <<~RUBY)
        if s&.upcase then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides on the slot a literal right-hand side fills from an unmarked element" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        _x, y = pairs.first, 1
        if y then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides when a later unmarked slot rebinds the name a marked slot bound" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        a, a = pairs.first, 1
        if a then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides on a local bound to a whole literal element, which is an Array even on a miss" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        x, _y = [pairs.first], 1
        if x then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides on the unmarked sibling of a nested target under a marked element" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        (_k, _v), w = pairs.first, 1
        if w then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides on a slot past the destructured pair's end, which is nil on a hit too" do
      type, = evaluate_with({ pairs: pairs }, <<~RUBY)
        _k, _v, w = pairs.first
        if w then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of("none"))
    end

    it "keeps a safe-navigation predicate's own `true`, since the miss answers nil rather than false" do
      type, = evaluate_with({ pairs: pairs }, "pairs.first&.last&.integer?\n")

      expect(type).to eq(Rigor::Type::Combinator.constant_of(true))
    end

    it "keeps `!` over a safe-navigation predicate that a miss answers the same way" do
      # Hit: `!false`; miss: `!nil`. Both are `true`, so `bool` would invent a `false`.
      type, = evaluate_with({ pairs: pairs }, "!pairs.first&.empty?\n")

      expect(type).to eq(Rigor::Type::Combinator.constant_of(true))
    end

    it "still widens `!!` over a marked read, whose miss answers the other boolean" do
      type, = evaluate_with({ h: hash_of("x") }, "!!h[key]\n")

      expect(type.describe).to eq("bool")
    end

    it "still widens `.nil?` over a safe-navigation read, which a miss flips" do
      type, = evaluate_with({ pairs: pairs }, "pairs.first&.last.nil?\n")

      expect(type.describe).to eq("bool")
    end

    it "still elides on a destructured literal pair, whose slots are known to be present" do
      type, = evaluate(<<~RUBY)
        k, _v = ["x", 1]
        if k then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still elides on the rest of a destructured `Array#first`, which is an Array even on a miss" do
      type, scope_after = evaluate_with({ pairs: pairs }, <<~RUBY)
        _k, *rest = pairs.first
        if rest then 1 else "none" end
      RUBY

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
      # A miss makes the rest `[]`, so it is the arity-free `Array`, not the one-element Tuple of the pair.
      expect(scope_after.local(:rest).describe).to eq("Array[Integer]")
    end

    # Issue #1302 — the binding records what the bound value answers on a miss next to its mark, so a
    # predicate read through the local or ivar widens exactly as far as its inline form does. Every keep
    # below is paired with a binding whose miss answers the other boolean, or cannot be told, and still
    # widens.
    describe "a predicate read through the binding it was stored in" do
      it "keeps `!` over a local bound to a safe-navigation predicate, as the inline form does" do
        type, = evaluate_with({ pairs: pairs }, <<~RUBY)
          x = pairs.first&.empty?
          !x
        RUBY

        expect(type).to eq(Rigor::Type::Combinator.constant_of(true))
      end

      it "keeps `!` over an instance variable bound to a safe-navigation predicate" do
        type, = evaluate_with({ pairs: pairs }, <<~RUBY)
          @x = pairs.first&.empty?
          !@x
        RUBY

        expect(type).to eq(Rigor::Type::Combinator.constant_of(true))
      end

      it "keeps the answer through a copy of the binding" do
        type, = evaluate_with({ pairs: pairs }, <<~RUBY)
          x = pairs.first&.empty?
          y = x
          !y
        RUBY

        expect(type).to eq(Rigor::Type::Combinator.constant_of(true))
      end

      it "keeps the answer through a destructured slot, which a miss fills with nil" do
        type, = evaluate_with({ pairs: pairs }, <<~RUBY)
          a, _b = pairs.first&.empty?
          !a
        RUBY

        expect(type).to eq(Rigor::Type::Combinator.constant_of(true))
      end

      it "still widens `.nil?` and `!` over a local bound to a dynamic-key Hash read (the #1172 control)" do
        %w[v.nil? !v].each do |predicate|
          type, = evaluate_with({ h: hash_of("x", "y") }, <<~RUBY)
            v = h[key]
            #{predicate}
          RUBY

          expect(type.describe).to eq("bool"), "for #{predicate}"
        end
      end

      it "keeps `.nil?` over a binding whose miss answers `false`, and widens it over one whose miss is nil" do
        # `!!recv&.empty?` is `false` on a hit and on a miss; `recv&.empty?` is `nil` on a miss.
        kept, = evaluate_with({ pairs: pairs }, "x = !!pairs.first&.empty?\nx.nil?\n")
        widened, = evaluate_with({ pairs: pairs }, "x = pairs.first&.empty?\nx.nil?\n")

        expect(kept).to eq(Rigor::Type::Combinator.constant_of(false))
        expect(widened.describe).to eq("bool")
      end

      it "drops the recorded answer when the local is rebound, marked or not" do
        type, after = evaluate_with({ pairs: pairs }, <<~RUBY)
          x = !!pairs.first&.empty?
          x = pairs.first&.empty?
          x.nil?
        RUBY

        expect(type.describe).to eq("bool")
        expect(after.optimistic_local_miss(:x)).to be_nil
        _, unmarked = evaluate_with({ pairs: pairs }, "x = !!pairs.first&.empty?\nx = false\n")
        expect(unmarked.optimistic_local_miss(:x)).to be(described_class::UNKNOWN_MISS)
      end

      it "widens after a join whose branches record different answers" do
        type, = evaluate_with({ pairs: pairs }, <<~RUBY)
          if c
            x = !!pairs.first&.empty?
          else
            x = pairs.first&.empty?
          end
          x.nil?
        RUBY

        expect(type.describe).to eq("bool")
      end

      it "keeps the marked branch's answer after a join with an unmarked branch" do
        # The miss path runs only through the marked branch, and the unmarked `false` answers `true` too.
        type, = evaluate_with({ pairs: pairs }, <<~RUBY)
          if c
            x = pairs.first&.empty?
          else
            x = false
          end
          !x
        RUBY

        expect(type).to eq(Rigor::Type::Combinator.constant_of(true))
      end

      it "keeps the answer across a block that rebinds the local to an unmarked value" do
        type, = evaluate_with({ pairs: pairs }, <<~RUBY)
          x = pairs.first&.empty?
          pairs.each { x = false }
          !x
        RUBY

        expect(type).to eq(Rigor::Type::Combinator.constant_of(true))
      end

      it "widens across a block whose own rebind marks the local with another answer" do
        type, = evaluate_with({ pairs: pairs, h: hash_of("x") }, <<~RUBY)
          x = pairs.first&.empty?
          pairs.each { x = !h[key] }
          !x
        RUBY

        expect(type.describe).to eq("bool")
      end

      it "reports no return-type mismatch for the bound form under a declared `true`", type: :runner do
        sig = <<~RBS
          class Probe
            def pairs: () -> Array[[String, Integer]]
            def present?: () -> true
          end
        RBS
        diagnostics = analyze(<<~RUBY, sig: { "probe.rbs" => sig }).diagnostics
          class Probe
            def pairs = []

            def present?
              x = pairs.first&.empty?
              !x
            end
          end
        RUBY

        expect(diagnostics.map(&:rule)).not_to include("def.return-type-mismatch")
      end
    end
  end

  describe ".resolve through a safe-navigation call" do
    # `v` records a `nil` miss, as `v = h[k]` does.
    let(:marked) do
      scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
           .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL, miss: nil)
    end

    def expression(source)
      Prism.parse(source, scopes: [[:v]]).value.statements.body.first
    end

    it "resolves `v&.m`, `v&.m&.n` and `v&.m.nil?` to the receiver's mark" do
      %w[v&.upcase v&.upcase&.size v&.upcase(1) v&.upcase.nil?].each do |source|
        expect(described_class.resolve(expression(source), marked))
          .to eq(described_class::IMPLICITLY_RETURNS_NIL), "for #{source}"
      end
    end

    # Row L1: `nil` answers none of these, so a miss raises before the call answers.
    it "does not resolve a plain call on the carrier or a plain call chained after `&.`" do
      %w[v.upcase v&.upcase.size v&.upcase(1).size (v&.upcase).size].each do |source|
        expect(described_class.resolve(expression(source), marked)).to be_nil, "for #{source}"
      end
    end

    # #3773 S2 — an argument position passes the doubt on, whatever the callee (the default arm).
    it "derives an argument's safe navigation" do
      expect(described_class.resolve(expression("foo(v&.upcase)"), marked)).to eq(described_class::DERIVED)
    end

    # #3773 S2 (D10) — a mark that recorded no miss answer (a loop-carried mark, an arm-disagreeing join) cannot
    # prove the receiver `nil` on a miss, so row L1 does not drop it.
    it "derives a plain call on a carrier whose miss answer is unknown" do
      unknown = scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                     .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL)
      expect(described_class.resolve(expression("v.upcase"), unknown)).to eq(described_class::DERIVED)
    end
  end

  # Issue #2617 — a write in value position (`if (v = h[k])`) yields its right-hand side, so the write
  # resolves through it. The binding lookup alone could not see the mark from the scope a certainty
  # consumer reads: the `if`'s entry scope predates the predicate's evaluation, so `v` has no binding
  # there yet and `flow.always-truthy-condition` fired on the optimistic read.
  describe ".resolve through a write in value position" do
    def write_of(source)
      Prism.parse(source, scopes: [%i[v h k arr obj a b i j]]).value.statements.body.first
    end

    it "resolves a local and an ivar write to the right-hand side's recorded mark" do
      { "v = h[k]" => :optimistic_local, "@v = h[k]" => :optimistic_ivar }.each do |source, reader|
        write = write_of(source)
        call = write.value
        scope_with_mark = scope.record_optimistic_origin(call, described_class::IMPLICITLY_RETURNS_NIL)

        expect(described_class.resolve(write, scope_with_mark))
          .to eq(described_class::IMPLICITLY_RETURNS_NIL), "for #{source}"
        expect(scope_with_mark.public_send(reader, write.name))
          .to be_nil, "the binding itself is still unmarked under #{reader}"
      end
    end

    it "still resolves through the binding a post-write scope carries" do
      write = write_of("v = h[k]")
      bound = scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                   .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL)

      expect(described_class.resolve(write, bound)).to eq(described_class::IMPLICITLY_RETURNS_NIL)
    end

    it "does not resolve a write whose right-hand side carries no mark" do
      write = write_of("v = \"lit\"")

      expect(described_class.resolve(write, scope)).to be_nil
    end

    # Issue #3054 — every write form whose value is its right-hand side resolves the same way:
    # a global or class-variable write, a multiple assignment, and the `||=` / `&&=` pair.
    it "resolves a global or class-variable write, a multiple assignment, and an or/and write" do
      {
        "$g = h[k]" => Prism::GlobalVariableWriteNode,
        "@@cv = h[k]" => Prism::ClassVariableWriteNode,
        "a, b = h[k]" => Prism::MultiWriteNode,
        "v ||= h[k]" => Prism::LocalVariableOrWriteNode,
        "@v ||= h[k]" => Prism::InstanceVariableOrWriteNode,
        "$g ||= h[k]" => Prism::GlobalVariableOrWriteNode,
        "@@cv ||= h[k]" => Prism::ClassVariableOrWriteNode,
        "v &&= h[k]" => Prism::LocalVariableAndWriteNode,
        "@v &&= h[k]" => Prism::InstanceVariableAndWriteNode,
        "$g &&= h[k]" => Prism::GlobalVariableAndWriteNode,
        "@@cv &&= h[k]" => Prism::ClassVariableAndWriteNode
      }.each do |source, klass|
        write = write_of(source)
        expect(write).to be_a(klass), "for #{source}"
        scope_with_mark = scope.record_optimistic_origin(write.value, described_class::IMPLICITLY_RETURNS_NIL)

        expect(described_class.resolve(write, scope_with_mark))
          .to eq(described_class::IMPLICITLY_RETURNS_NIL), "for #{source}"
      end
    end

    it "resolves an attribute or index write to its last argument's mark" do
      ["self.x = h[k]", "obj.x = h[k]", "arr[0] = h[k]", "arr[i, j] = h[k]"].each do |source|
        write = write_of(source)
        expect(write).to be_a(Prism::CallNode), "for #{source}"
        expect(write.attribute_write?).to be(true), "for #{source}"
        scope_with_mark = scope.record_optimistic_origin(write.arguments.arguments.last,
                                                         described_class::IMPLICITLY_RETURNS_NIL)

        expect(described_class.resolve(write, scope_with_mark))
          .to eq(described_class::IMPLICITLY_RETURNS_NIL), "for #{source}"
      end
    end

    it "derives a write whose value is not the right-hand side" do
      # Operator writes yield `old + rhs`, and attribute / index `||=` / `&&=` yield the old slot on one edge —
      # none of them is the right-hand side's value, so no write rule names them, and the default arm passes the
      # right-hand side's doubt on under the derived cause (#3773 S2). A constant write likewise.
      ["v += h[k]", "self.x += h[k]", "self.x ||= h[k]", "self.x &&= h[k]",
       "arr[0] += h[k]", "arr[0] ||= h[k]", "arr[0] &&= h[k]", "C = h[k]"].each do |source|
        write = write_of(source)
        scope_with_mark = scope.record_optimistic_origin(
          write.respond_to?(:value) ? write.value : write.arguments&.arguments&.last,
          described_class::IMPLICITLY_RETURNS_NIL
        )

        expect(described_class.resolve(write, scope_with_mark)).to eq(described_class::DERIVED), "for #{source}"
      end
    end

    it "does not resolve `v ||= rhs` when the old binding is provably truthy" do
      # `v = "x"` makes `||=` short-circuit on every path, so the right-hand side's mark is never
      # the verdict's basis — resolving it would silence a correct always-truthy verdict.
      write = write_of("v ||= h[k]")
      call = write.value
      scope_with_mark = scope.record_optimistic_origin(call, described_class::IMPLICITLY_RETURNS_NIL)
      proven = scope_with_mark.with_local(:v, Rigor::Type::Combinator.constant_of("x"))

      expect(described_class.resolve(write, proven)).to be_nil
    end

    it "resolves `v ||= rhs` when the old binding can be falsey, is unbound, or is itself marked" do
      write = write_of("v ||= h[k]")
      call = write.value
      scope_with_mark = scope.record_optimistic_origin(call, described_class::IMPLICITLY_RETURNS_NIL)
      falsey = scope_with_mark.with_local(:v, Rigor::Type::Combinator.constant_of(nil))
      marked_old = scope_with_mark.with_local(:v, Rigor::Type::Combinator.constant_of("x"))
                                  .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL)

      [scope_with_mark, falsey, marked_old].each do |candidate|
        expect(described_class.resolve(write, candidate))
          .to eq(described_class::IMPLICITLY_RETURNS_NIL)
      end
    end

    it "resolves `v &&= rhs` through the old binding's mark when the rvalue carries none" do
      write = write_of("v &&= \"lit\"")
      bound = scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                   .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL)

      expect(described_class.resolve(write, bound)).to eq(described_class::IMPLICITLY_RETURNS_NIL)
    end
  end

  describe ".destructuring_marks" do
    let(:marked) do
      scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
           .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL)
    end

    def value_of(source)
      Prism.parse(source, scopes: [[:v]]).value.statements.body.first.value
    end

    it "answers true for a marked right-hand side, element marks for a literal one, and false otherwise" do
      expect(described_class.destructuring_marks(value_of("a, b = v"), marked)).to be(true)
      expect(described_class.destructuring_marks(value_of("a, b = 1, v"), marked)).to eq([false, true])
      expect(described_class.destructuring_marks(value_of("a, (b, c) = 1, [v, 2]"), marked))
        .to eq([false, [true, false]])
      expect(described_class.destructuring_marks(value_of("a, b = 1, 2"), marked)).to be(false)
      expect(described_class.destructuring_marks(value_of("a, b = *v, v"), marked)).to be(true)
    end
  end

  describe ".destructuring_miss" do
    # `v` records a `nil` miss, as `v = h[k]` does; `w` is marked with no recorded answer.
    let(:marked) do
      string = Rigor::Type::Combinator.nominal_of("String")
      scope.with_local(:v, string).with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL, miss: nil)
           .with_local(:w, string).with_optimistic_local(:w, described_class::IMPLICITLY_RETURNS_NIL)
    end

    def value_of(source)
      Prism.parse(source, scopes: [%i[v w]]).value.statements.body.first.value
    end

    it "answers nil when every marked part of the right-hand side is nil on a miss" do
      ["a, b = v", "a, b = 1, v", "a, (b, c) = 1, [v, 2]", "a, b = 1, 2"].each do |source|
        expect(described_class.destructuring_miss(value_of(source), marked)).to be_nil, "for #{source}"
      end
    end

    it "answers unknown when a marked part is a boolean on a miss, or its answer cannot be told" do
      ["a, b = !v", "a, b = 1, v.nil?", "a, b = w", "a, b = v, w"].each do |source|
        expect(described_class.destructuring_miss(value_of(source), marked))
          .to be(described_class::UNKNOWN_MISS), "for #{source}"
      end
    end
  end

  # Issue #3773 S2 — a lookup's cause outranks a plugin's, which outranks a derived one, whichever side holds it.
  describe ".stronger_cause" do
    it "keeps the higher-ranked cause of the pair, and the one present when the other is nil" do
      lookup = described_class::IMPLICITLY_RETURNS_NIL
      plugin = described_class::PLUGIN_NIL_FREE
      derived = described_class::DERIVED
      {
        [lookup, lookup] => lookup, [lookup, plugin] => lookup, [lookup, derived] => lookup,
        [plugin, lookup] => lookup, [plugin, plugin] => plugin, [plugin, derived] => plugin,
        [derived, lookup] => lookup, [derived, plugin] => plugin, [derived, derived] => derived,
        [nil, derived] => derived, [derived, nil] => derived, [nil, nil] => nil
      }.each do |(left, right), expected|
        expect(described_class.stronger_cause(left, right)).to eq(expected), "for #{[left, right]}"
      end
    end
  end

  describe ".destructuring_cause" do
    # `v` carries the lookup's cause, `d` a derived one.
    let(:marked) do
      string = Rigor::Type::Combinator.nominal_of("String")
      scope.with_local(:v, string).with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL)
           .with_local(:d, string).with_optimistic_local(:d, described_class::DERIVED)
    end

    def cause_of(source)
      write = Prism.parse(source, scopes: [%i[v d]]).value.statements.body.first
      described_class.destructuring_cause(write, write.value, marked)
    end

    it "answers a non-literal right-hand side's own cause for every slot" do
      expect(cause_of("a, b = d")).to eq(described_class::DERIVED)
      expect(cause_of("a, b = v")).to eq(described_class::IMPLICITLY_RETURNS_NIL)
    end

    # Review round 1 of #3817 (finding 2): one cause for every slot dropped the lookup's `nil` from `a`'s signature
    # in `a, b = h[k], h[k].to_s`.
    it "answers each marked slot of a literal its own element's cause" do
      lookup = described_class::IMPLICITLY_RETURNS_NIL
      derived = described_class::DERIVED
      { "a, b = v, d" => { a: lookup, b: derived }, "a, b = v, 1" => { a: lookup },
        "a, *r, b = v, 1, d" => { a: lookup, b: derived }, "a, b, *r, c = v, d" => { a: lookup, b: derived },
        "a, (b, c) = v, [1, d]" => { a: lookup, c: derived },
        "a, (b, c) = d, v" => { a: derived, b: lookup, c: lookup },
        "@a, b = v, d" => { :@a => lookup, b: derived }, "a, a = v, d" => { a: derived } }.each do |source, expected|
        expect(cause_of(source)).to eq(expected), "for #{source}"
      end
    end
  end

  # Issue #3773 S2 — the resolver is total: each arm of docs/internal-spec/inference-engine.md § "The launder table"
  # and the default arm. `v` is a marked binding that records a `nil` miss, as `v = h[k]` does; the scope predates
  # every write the expressions make, as the collectors' entry scope does.
  describe ".resolve over every form" do
    let(:marked) do
      scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
           .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL, miss: nil)
    end
    let(:derived) { described_class::DERIVED }
    let(:copied) { described_class::COPIED }

    def parse(source) = Prism.parse(source, scopes: [%i[v c w t h k]]).value.statements

    def expression(source) = parse(source).body.first

    def expect_answers(table, scope = marked)
      table.each do |source, expected|
        node = yield(source)
        expect(described_class.resolve(node, scope)).to eq(expected), "for #{source}"
      end
    end

    it "passes a call's argument, block and receiver doubt on (arm C), except where row L1 drops it" do
      table = { "foo(v)" => derived, "[1].map { v }" => derived, "v.then { 1 }" => derived, "v.itself" => derived,
                "foo(1)" => nil, "v.upcase" => nil, "v.upcase(1).size" => nil }
      expect_answers(table) { |source| expression(source) }
    end

    # A predicate that binds other than by a plain write, and holds a doubt, fails closed.
    it "drops a conditional's predicate doubt and keeps an arm's (row L2), following a predicate that binds" do
      table = { "c ? v : 1" => copied, "v ? 1 : 2" => nil, "if v then 1 end" => nil, "unless c then v end" => copied,
                "(w = v) ? 1 : 2" => nil,
                "if (w = v) then w.upcase else \"n\" end" => nil, "(t += v) ? 1 : 2" => derived }
      expect_answers(table) { |source| expression(source) }
    end

    # #3773 S3. A subject that may be the carrier is dropped only past an `else`: without one the `case` may have
    # dropped the `nil` of matching no clause. A computed subject is passed on.
    it "drops a case's subject doubt where the arm a miss takes is typed (row L2), and keeps a test's and an arm's" do
      table = { "case v when nil then 1 else 2 end" => nil, "case v when nil then 1 end" => derived,
                "case v.to_s when nil then 1 else 2 end" => derived, "case (c ? v : 1) when 1 then 1 else 2 end" => nil,
                "case c when v then 1 else 2 end" => derived, "case c when 1 then v else 2 end" => derived,
                "case c when 1 then 1 else v end" => derived, "case v when nil then 1 else v end" => derived,
                "case c when 1 then 2 end" => nil, "case when v then 1 else 2 end" => nil,
                "case when v then 1 end" => nil, "case when c then v end" => derived,
                "case (w = v) when nil then 1 else w end" => derived, "case (w = v) when nil then 1 else 2 end" => nil,
                "case (t += v) when nil then 1 else 2 end" => derived, "case when (w = v) then w end" => derived,
                "case when (w = v) then 1 when (w = 1) then 2 else w end" => nil,
                "case when [w = v] then w else 2 end" => derived,
                "case when (w = v) then 1 when (x = w) then x else 2 end" => derived,
                "case v; in nil then 1; else 2; end" => derived }
      expect_answers(table) { |source| expression(source) }
    end

    # Review round 2 of #3817: an arm is read under the edge it runs on, so a carrier its predicate proves non-nil
    # there is no copy, while the other edge, where a miss lands, keeps the carrier's doubt.
    it "reads each arm under the edge it runs on" do
      table = { "v ? v : 1" => nil, "v ? 1 : v" => copied, "!v ? 1 : v" => nil,
                "!v ? v : 1" => copied, "unless v then 1 else v end" => nil, "unless v then v end" => copied,
                "(v && c) ? v : 1" => nil, "(v || c) ? v : 1" => copied, "if c then 1 elsif v then v end" => nil,
                "if v then foo(v); v else 1 end" => nil }
      expect_answers(table) { |source| expression(source) }
      # The engine's scope after the predicate's write holds `w`'s type, which the truthy edge narrows; a scope that
      # predates the write (the collectors') has no type to narrow and keeps the copy, declining as before.
      bound = marked.with_local(:w, Rigor::Type::Combinator.nominal_of("String"))
      expect(described_class.resolve(expression("(w = v) ? w : 1"), bound)).to be_nil
      expect(described_class.resolve(expression("(w = v) ? w : 1"), marked)).to eq(copied)
    end

    it "drops an earlier statement's doubt and keeps the last one's (row L3), past the binder guard" do
      expect_answers({ "foo(v); 1" => nil, "1; v" => copied, "w = v; w" => copied, "w = v; w = \"x\"; w" => nil,
                       "w = v; w.upcase" => nil, "[1].each { t = v }; t" => derived,
                       "[1].each { |i| foo(v) }; 1" => nil, "[1].each { |i| t = 1 }; 1" => nil }) { parse(it) }
      expect(described_class.resolve(expression("(foo(v); 1)"), marked)).to be_nil
      expect(described_class.resolve(expression("(w = v; w)"), marked)).to eq(copied)
    end

    # Review round 1 of #3817 (finding 3): each term of the binder guard, pinned on its own.
    it "fails closed on a binding the guard does not follow, and only on one code after it can read" do
      expect_answers({ "w = (t = v).upcase; t" => derived, "[1].each { @a = v }; @a" => derived,
                       "@a = v; @a" => copied, "[1].each { |i| x = v; foo(x) }; 1" => nil,
                       "-> { x = v; foo(x) }; 1" => nil, "def m(v); t = v; end; 1" => nil,
                       "class Foo; t = v; end; 1" => nil, "(i += 1; 5)" => nil,
                       "(t += v; 5)" => derived }) { parse(it) }
    end

    # Finding 1 of the review of #3817: a typing reader declines on a precise or copied cause and keeps the type's
    # verdict on a derived one; a reporting reader (`.resolve`) declines on all three.
    it "answers a copy through control flow the copied cause, which a typing reader declines on" do
      table = { "c ? v : 1" => copied, "begin; v; end" => copied, "if c then 1 else v end" => copied,
                "1; v" => copied, "c ? v.to_s : 1" => derived, "begin; v; rescue; 1; end" => derived,
                "c ? v : v.to_s" => copied, "v.to_s" => derived }
      table.each do |source, expected|
        node = parse(source)
        node = node.body.first if node.body.size == 1
        expect(described_class.resolve(node, marked)).to eq(expected), "for #{source}"
        expect(described_class.typing_cause(node, marked)).to eq(expected == derived ? nil : expected), "for #{source}"
      end
    end

    # Parity with the base at a typing reader: an always-truthy old binding whose doubt is derived reaches the
    # right-hand side only on its unknown miss, so the write's doubt is derived, not the right-hand side's.
    it "derives an or-write's doubt from an always-truthy derived binding" do
      scope = marked.with_local(:w, Rigor::Type::Combinator.nominal_of("String"))
      node = expression("w ||= v")
      expect(described_class.resolve(node, scope)).to be_nil
      expect(described_class.resolve(node, scope.with_optimistic_local(:w, derived))).to eq(derived)
      expect(described_class.typing_cause(node, scope.with_optimistic_local(:w, derived))).to be_nil
      lookup = described_class::IMPLICITLY_RETURNS_NIL
      expect(described_class.resolve(node, scope.with_optimistic_local(:w, lookup))).to eq(lookup)
    end

    it "answers no doubt for a def or a lambda literal (row L4)" do
      expect_answers({ "-> { v }" => nil, "def m = v" => nil, "lambda { v }" => derived }) { expression(it) }
    end

    it "fails closed on a class body unless its value is proof by form (arm K)" do
      expect_answers({ "class Foo; v; end" => derived, "module Foo; 1; end" => derived,
                       "class Foo; def m; end; end" => nil, "class Foo; end" => nil,
                       "class << self; self; end" => nil }) { expression(it) }
    end

    it "derives every other form from its children (the default arm)" do
      table = { "[v, 1]" => derived, "{ k: v }" => derived, "(1..v)" => derived, "\"\#{v}\"" => derived,
                "while c; break v; end" => derived, "begin; v; end" => copied, "v rescue 1" => derived,
                "case c when 1 then v end" => derived, "[1, 2]" => nil, "{ k: 1 }" => nil }
      expect_answers(table) { |source| expression(source) }
    end

    # Rule O1: an index or attribute compound write records its implicit read's mark on itself, but a miss of that
    # read yields the right-hand side, so an arm reading the write as an input derives from its parts.
    it "reads a compound index write through its parts, unless nil answers its operator (rule O1)" do
      lookup = described_class::IMPLICITLY_RETURNS_NIL
      { "(h[k] ||= 1) == 2" => nil, "(h[k] += 1) == 2" => nil, "(h[k] |= 1) == 2" => derived,
        "(h[k] ||= v) == 2" => derived }.each do |source, expected|
        node = expression(source)
        write = node.receiver.body.body.first
        recorded = marked.record_optimistic_origin(write, lookup)
        expect(described_class.resolve(node, recorded)).to eq(expected), "for #{source}"
        expect(described_class.resolve(write, recorded)).to eq(lookup), "the write itself, for #{source}"
      end
    end

    # Row L1 drops the doubt only where `nil` is known not to answer the call. Each term that says it may answer is
    # pinned on its own (review round 1 of #3817, findings 3 and 4): `dlabel` is a method no signature gives `nil`.
    describe "row L1's question whether nil answers the call" do
      let(:call) { expression("v.dlabel") }
      # A `Scope` is frozen, so the examples stub the readers on a delegator to the marked one.
      let(:asked) { SimpleDelegator.new(marked) }

      it "drops the doubt when nothing gives nil the method (the control)" do
        expect(described_class.resolve(call, asked)).to be_nil
      end

      it "keeps it with no RBS environment to ask" do
        allow(Rigor::Reflection).to receive(:instance_definition).and_return(nil)
        expect(described_class.resolve(call, asked)).to eq(derived)
      end

      %w[NilClass Object Kernel BasicObject].each do |owner|
        it "keeps it for a method discovered on #{owner}" do
          allow(asked).to receive(:discovered_method_through_ancestors?).and_call_original
          allow(asked).to receive(:discovered_method_through_ancestors?).with(owner, :dlabel, :instance)
                                                                        .and_return(true)
          expect(described_class.resolve(call, asked)).to eq(derived)
        end

        it "keeps it for a source def on #{owner}" do
          allow(asked).to receive(:user_def_through_ancestors).and_call_original
          allow(asked).to receive(:user_def_through_ancestors).with(owner, :dlabel).and_return([call])
          expect(described_class.resolve(call, asked)).to eq(derived)
        end
      end

      it "keeps it for a method_missing nil reaches" do
        allow(asked).to receive(:discovered_method_through_ancestors?).and_call_original
        allow(asked).to receive(:discovered_method_through_ancestors?).with("NilClass", :method_missing, :instance)
                                                                      .and_return(true)
        expect(described_class.resolve(call, asked)).to eq(derived)
      end

      it "keeps it for a pre_eval patch" do
        allow(Rigor::Analysis::CheckRules::ReceiverPredicates).to receive(:project_patched_through_ancestors?)
          .and_return(false)
        allow(Rigor::Analysis::CheckRules::ReceiverPredicates).to receive(:project_patched_through_ancestors?)
          .with(asked, "NilClass", :dlabel, :instance).and_return(true)
        expect(described_class.resolve(call, asked)).to eq(derived)
      end

      # An opaque mixin is a module whose surface Rigor cannot read: it may define the method. A private or
      # `module_function` definition is skipped, since an explicit receiver does not reach it.
      { [:source, "M"] => true, [:opaque, "M"] => true, nil => false }.each do |answer, keeps|
        it "#{keeps ? 'keeps' : 'drops'} it for an Object mixin answering #{answer.inspect}" do
          allow(Rigor::Inference::ObjectMixins).to receive(:answer).and_call_original
          allow(Rigor::Inference::ObjectMixins).to receive(:answer)
            .with(asked, :dlabel, skip: %i[private_rbs singleton_function]).and_return(answer)
          expect(described_class.resolve(call, asked)).to eq(keeps ? derived : nil)
        end
      end

      { [Rigor::Inference::InEffectRefinements::UNKNOWN] => :derived, ["NilLbl"] => :derived, ["Other"] => nil,
        [] => nil }.each do |list, expected|
        it "answers #{expected.inspect} with #{list.inspect} in effect and NilLbl refining NilClass#dlabel" do
          allow(asked).to receive(:in_effect_refinements).and_return(list)
          allow(Rigor::Inference::InEffectRefinements).to receive_messages(opaque_in?: false,
                                                                           refining_modules: ["NilLbl"])
          expect(described_class.resolve(call, asked)).to eq(expected && derived)
        end
      end

      it "keeps it for a module in effect whose refinements Rigor cannot read" do
        allow(asked).to receive(:in_effect_refinements).and_return(["Gem::Refined"])
        allow(Rigor::Inference::InEffectRefinements).to receive(:opaque_in?).and_return(true)
        expect(described_class.resolve(call, asked)).to eq(derived)
      end
    end

    it "answers nil on a miss for `&.` only when its receiver's miss is nil" do
      unknown = scope.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                     .with_optimistic_local(:v, described_class::IMPLICITLY_RETURNS_NIL)
      expect(described_class.miss_answer(expression("v&.size"), marked)).to be_nil
      expect(described_class.miss_answer(expression("v&.size"), unknown)).to be(described_class::UNKNOWN_MISS)
    end

    it "records a nested literal element's own cause for its slot in a destructure" do
      cause_of = lambda do |source|
        described_class.destructuring_cause(expression(source), expression(source).value, marked)
      end
      lookup = described_class::IMPLICITLY_RETURNS_NIL
      expect(cause_of.call("a, (b, c) = v, [1, foo(v)]")).to eq({ a: lookup, c: derived })
      expect(cause_of.call("a, (b, c) = v, [1, v]")).to eq({ a: lookup, c: lookup })
    end
  end

  # `rigor sig-gen` loads `rigor/cli` and `rigor/sig_gen`, neither of which loads a check rule, so row L1 loads the
  # source-definer reader it shares with `call.undefined-method` on first use. A process of its own, since this one
  # loaded every rule already.
  it "loads the source-definer reader on first use where only the sig-gen path is loaded" do
    probe = <<~RUBY
      require "rigor/cli"
      require "rigor/sig_gen"
      before = defined?(Rigor::Analysis::CheckRules::ReceiverPredicates).inspect
      origin = Rigor::Inference::OptimisticOrigin
      scope = Rigor::Scope.empty.with_local(:v, Rigor::Type::Combinator.nominal_of("String"))
                          .with_optimistic_local(:v, origin::IMPLICITLY_RETURNS_NIL, miss: nil)
      answers = %w[v.upcase v.to_s].map do |source|
        origin.resolve(Prism.parse(source, scopes: [[:v]]).value.statements.body.first, scope).inspect
      end
      puts [before, *answers, defined?(Rigor::Analysis::CheckRules::ReceiverPredicates).inspect].join(" ")
    RUBY
    root = File.expand_path("../../..", __dir__)
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I", File.join(root, "lib"), "-e", probe,
                                            chdir: root, stdin_data: "")
    expect(status.success?).to be(true), "probe subprocess failed (#{status}):\n#{stderr.lines.first(5).join}"
    expect(stdout.lines.last&.chomp).to eq('nil nil :derived "constant"')
  end
end
