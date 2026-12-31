# frozen_string_literal: true

require "spec_helper"

# Issue #4097 — a slot write inside an operand the evaluator types rather than evaluates is not applied to the scope, so
# a later test on the slot was reported on correct programs. The types stay; the slot is marked and no report made.
RSpec.describe Rigor::Inference::TypedOperandDoubt, type: :runner do
  let(:attribute) { "class C\n  attr_accessor :n\n  def initialize = @n = 0\nend\n" }

  def diagnostics(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
  end

  def dumps(source)
    diagnostics(source).filter_map { |d| d.message.delete_prefix("dump_type: ") if d.rule == "dump.type" }
  end

  # Errors and the condition rules, as rules.
  def reports(source)
    diagnostics(source).select { |d| d.severity == :error || d.rule.start_with?("flow.always", "flow.unreach") }
                       .map(&:rule)
  end

  # `statement` after `h[:k] ||= 0`, then a test on the slot and a call only a String answers. Where the statement
  # stores "s" both reports are false; otherwise the call raises.
  def method_with(statement, slot: "h[:k]")
    <<~RUBY
      def m(flaky, key)
        c = C.new
        #{slot[/\A@?h/]} = {}
        #{slot} ||= 0
        #{statement}
        puts "x" if #{slot} == 0
        #{slot}.upcase
      end
    RUBY
  end

  # One example a position the evaluator types.
  {
    "a regexp interpolation" => "/\#{h[:k] = 's'}/",
    "the value of an attribute operator write" => "c.n += (h[:k] = 's'; 1)",
    "the value of an attribute `||=`" => "c.n = nil; c.n ||= (h[:k] = 's')",
    "the value of an attribute `&&=`" => "c.n &&= (h[:k] = 's')",
    "the object of a `class <<`" => "class << (h[:k] = 's'; c); end",
    "an attribute operator write in a `yield` argument" => "yield(c.n += (h[:k] = 's'; 1))",
    "a regexp interpolation in a call's receiver" => "/\#{h[:k] = 's'}/.match?('5')"
  }.each do |position, statement|
    it "reports nothing after a slot write in #{position}" do
      expect(reports(attribute + method_with(statement))).to eq([])
    end
  end

  # Those writes hold in the scope after the call: the evaluator threads the arguments (#4470).
  it "leaves a slot written in a `yield` or `super` argument to the evaluator" do
    ["yield(h[:k] = 5)", "super(h[:k] = 5)", "super(h[:k] = 5) { 1 }"].each do |call|
      root = Prism.parse("h = {}\nh[:k] ||= 0\n#{call}").value
      scope = Rigor::Scope.empty(environment: Rigor::Environment.default)
      marks = Rigor::Inference::StatementEvaluator.new(scope: scope).evaluate(root).last.report_doubts
      expect(marks.values.reduce(Set[], :|)).not_to include(:typed)
    end
  end

  # One example a form of write.
  {
    "an `&&=` of the slot" => "h[:k] &&= 's'",
    "an index target" => "(h[:k], b = 's', 6)",
    "a store under a key that is not a literal" => "h[key] = 's'",
    "a mutator" => "h.store(:k, 's')",
    "a write in a block" => "[1].map { h[:k] = 's' }"
  }.each do |form, write|
    it "marks the slot at #{form}" do
      expect(reports(attribute + method_with("c.n ||= (#{write})"))).to eq([])
    end
  end

  it "marks a slot of an instance variable" do
    expect(reports(attribute + method_with("c.n ||= (@h[:k] = 's')", slot: "@h[:k]"))).to eq([])
  end

  # Each of these leaves "s" in the slot 1 of `[nil, nil, nil]`.
  {
    "a negative index" => "a[-2] = 's'",
    "a start and a length" => "a[0, 2] = [1, 's']",
    "a mutator whose first argument is an Integer" => "a.unshift(5, 's')"
  }.each do |form, write|
    it "marks every slot of an Array at #{form}" do
      expect(reports(<<~RUBY)).to eq([])
        def m
          a = Array.new(3)
          a[1] ||= 0
          /\#{#{write}}/
          a[1].upcase
        end
      RUBY
    end
  end

  it "withholds a call report on the slot and on a local bound from it" do
    expect(reports(<<~'RUBY')).to eq([])
      def m
        h = {}
        h[:k] ||= 0
        /#{h[:k] = "s"}/
        v = h[:k]
        v.upcase
        "a" + h[:k]
        h[:k].upcase
      end
    RUBY
  end

  it "reports nothing in the operand after the write" do
    expect(reports(<<~'RUBY')).to eq([])
      def m
        h = {}
        h[:k] ||= 0
        /#{h[:k] = 5}#{h[:k] == 0 ? 1 : 2}/
      end
    RUBY
  end

  it "reports nothing in a body a `retry` runs again after a write in a `return` value" do
    expect(reports(<<~RUBY)).to eq([])
      def m
        h = {}
        h[:k] ||= 0
        n = 0
        begin
          puts "x" if h[:k] == 0
          n += 1
          return (h[:k] = :bad; n < 3 ? raise("x") : 1)
        rescue
          retry
        end
      end
    RUBY
  end

  it "keeps the slot's type" do
    expect(dumps(<<~'RUBY')).to eq(%w[0 0])
      def m
        h = {}
        h[:k] ||= 0
        dump_type(h[:k])
        /#{h[:k] = 5}/
        dump_type(h[:k])
      end
    RUBY
  end

  # The call raises in each, and is still reported.
  {
    "an operand that writes nothing" => "c.n += 1",
    "an operand that reads the slot" => "c.n += h[:k]",
    "a store under another literal key" => "c.n ||= (h[:z] = 's')",
    "a store into another receiver" => "g = {}\n  c.n ||= (g[:k] = 's')",
    "a store into a block parameter of the same name" => "c.n ||= [{}].map { |h| h[:k] = 's' }",
    "a write `defined?` never runs" => "defined?(h[:k] = 's')",
    "a method definition that stores into its own parameter" => "c.n ||= (def o(h) = h.store(:k, 's'))",
    "a write the evaluator runs" => "h[:k] += 1",
    "a slot stored afresh after the write" => "c.n ||= (h[:k] = 's')\n  h = {}\n  h[:k] ||= 0"
  }.each do |form, statement|
    it "still reports the call after #{form}" do
      expect(reports(attribute + method_with(statement))).to include("call.undefined-method")
    end
  end

  {
    "a write in a call's argument" => "Integer(h[:k] += 1)",
    "a store into a block parameter of the same name in a regexp there" => "[{}].each { |h| /\#{h[:k] = 5}/ }",
    "a method definition in an argument, with a regexp storing into its own parameter," =>
      "private(def other(h) = /\#{h[:k] = 5}/)"
  }.each do |form, statement|
    it "still reports the call where #{form} follows the store" do
      expect(reports(method_with(statement))).to include("call.undefined-method")
    end
  end

  it "reports nothing where one branch hands the receiver on and the other stores into the slot" do
    expect(reports(<<~'RUBY')).to be_empty
      def wr(hash) = hash[:k] = "s"

      def m(n)
        h = {}
        h[:k] ||= 0
        if n
          wr((h))
        else
          /#{h[:k] = "s"}/
        end
        h[:k].upcase
      end
    RUBY
  end

  it "still reports a call in the statement before the one that holds the operand, in the same branch" do
    expect(reports(<<~'RUBY')).to eq(["call.undefined-method"])
      def m(n)
        h = {}
        h[:k] ||= 0
        if n
          h[:k].upcase
          /#{h[:k] = "s"}/
        end
      end
    RUBY
  end

  it "still reports a call in an `in` clause after a write the evaluator runs there" do
    expect(reports(<<~RUBY)).to eq(["call.undefined-method"])
      def m(value)
        h = {}
        h[:k] ||= 0
        case value
        in Integer
          h[:k] += 1
          h[:k].upcase
        end
      end
    RUBY
  end

  # The proof that a left operand decides `&&` / `||` types the receiver of the call it ends in, and there is none here.
  {
    "a core method on the left of `||`" => 'format("%s", key) || "n"',
    "a core method on the left of `&&`" => 'sprintf("%s", key) && key',
    "`raise` on the left of `||`" => 'raise("x") || key',
    "a project method on the left of `&&`" => "names(key) && key"
  }.each do |form, operation|
    ["h = {}\n  h[:k] ||= 0", "return unless s =~ /(a)/"].each do |before|
      it "analyses the file past #{form}, after `#{before.lines.last.strip}`" do
        found = diagnostics(<<~RUBY)
          def names(x) = [x]

          def m(s, key)
            #{before}
            y = #{operation}
            puts y
          end

          def later = 1.upcase
        RUBY
        expect(found.select { |d| d.severity == :error }.map(&:message)).to eq(["undefined method `upcase' for 1"])
      end
    end
  end

  {
    "a receiver the write does not name" => "g = {}\ng[key] = 5",
    "a lambda parameter of the same name" => "h = {}\n->(h) { h[:k] = 5 }"
  }.each do |form, source|
    it "marks no slot for #{form}" do
      scope = Rigor::Scope.empty.with_indexed_narrowing(:local, :h, :k, Rigor::Type::Combinator.constant_of(0))
      write = Prism.parse(source).value.statements.body.last
      expect(described_class.mark(write, scope).report_doubts).to be_empty
    end
  end

  it "leaves the scope as it is where a caller has no node to evaluate" do
    scope = Rigor::Scope.empty.with_indexed_narrowing(:local, :h, :k, Rigor::Type::Combinator.constant_of(0))
    expect(Rigor::Inference::StatementEvaluator.new(scope: scope).evaluate(nil).last).to equal(scope)
  end

  # An operand is typed apart from the ones before it when they left another scope object, so a mark that made or saved
  # one would change these types. Each is the type the operand has without the mark.
  describe "the type of a later operand" do
    # The types of the last operand `text` spells, in the scope the index holds for it.
    def type_of_operand(source, text)
      root = Prism.parse(source).value
      base = Rigor::Scope.empty(environment: Rigor::Environment.default)
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: base)
      node = Rigor::Source::NodeWalker.each(root).select { |found| found.slice == text }.last
      index[node].type_of(node).describe(:short)
    end

    it "is kept in a body a `retry` runs again" do
      source = <<~'RUBY'
        def m(n)
          h = {}
          h[:k] ||= 0
          begin
            f([1].map { /#{h.merge!({ k: 5 })}/ }, h[:k])
          rescue
            retry
          end
        end
      RUBY
      expect(type_of_operand(source, "h[:k]")).to eq("0")
    end

    it "is kept after an operand that holds the write" do
      source = <<~'RUBY'
        def m(n)
          x = [nil, 1, "a"].sample
          h = {}
          h[:k] ||= nil
          begin
            f(/#{h[:k] = 5}/, (x ||= 3))
            x = g
          rescue
            retry if n == 3
          end
        end
      RUBY
      expect(type_of_operand(source, "x ||= 3")).to eq(%("a" | 1 | 3 | Dynamic[String]))
    end
  end

  describe "the marks a scope leaves with" do
    def left(source, scope: Rigor::Scope.empty(environment: Rigor::Environment.default), **)
      root = Prism.parse(source).value
      Rigor::Inference::StatementEvaluator.new(scope: scope, **).evaluate(root).last.report_doubts
    end

    marks = {
      "a hand-off of the receiver adds `:plain`" =>
        ["/\#{h[:k] = 5}/\nwr((h))", { %i[local h k] => Set[:typed, :plain] }],
      "a join of a `:typed` mark and a bare one adds `:plain`" =>
        ["if n\n/\#{h[:k] = 5}/\nelse\nwr((h))\nend", { %i[local h k] => Set[:typed, :plain] }],
      "a variable bound from a `:typed` slot takes its reason" =>
        ["/\#{h[:k] = 5}/\nv = h[:k]", { %i[local h k] => Set[:typed], %i[local v] => Set[:typed] }],
      "a variable bound from both kinds takes both" =>
        ["/\#{h[:k] = 5}/\nwr((g))\nv = [h[:k], g[:k]]",
         { %i[local h k] => Set[:typed], %i[local g k] => Set[], %i[local v] => Set[:typed, :plain] }],
      "a write in a lambda hands on no `:typed`" =>
        ["v = 1\n/\#{h[:k] = 5}/\nwr((g))\n-> { v = [h[:k], g[:k]] }",
         { %i[local h k] => Set[:typed], %i[local g k] => Set[], %i[local v] => Set[:plain] }],
      "a destructuring in a lambda hands on no `:typed`" =>
        ["v = 1\n/\#{h[:k] = 5}/\nwr((g))\n-> { v, _ = [h[:k], g[:k]] }",
         { %i[local h k] => Set[:typed], %i[local g k] => Set[], %i[local v] => Set[:plain],
           %i[local _] => Set[:plain] }],
      "a capture in a lambda of a `:typed` slot takes no mark" =>
        ["v = 1\n/\#{h[:k] = 5}/\n-> { h[:k] => 0 => v }", { %i[local h k] => Set[:typed] }]
    }
    marks.each do |title, (source, expected)|
      it title do
        expect(left("h = {}\nh[:k] ||= 0\ng = {}\ng[:k] ||= 0\n#{source}")).to eq(expected)
      end
    end

    it "adds nothing to a `:typed` one where a call is handed the slot's number" do
      source = "h = {}\nh[:k] ||= 0\n/\#{h[:k] = 5}/\nlog(h[:k])"
      expect(left(source)).to eq(%i[local h k] => Set[:typed])
    end

    it "are none in an operand pass" do
      scope = Rigor::Scope.empty(environment: Rigor::Environment.default)
                          .with_indexed_narrowing(:ivar, :@h, :k, Rigor::Type::Combinator.constant_of(0))
      expect(left("/\#{@h[:k] = 5}/", scope: scope)).to eq(%i[ivar @h k] => Set[:typed])
      expect(left("/\#{@h[:k] = 5}/", scope: scope, in_operand: true)).to be_empty
    end
  end

  describe "a `:typed` reason beside others" do
    let(:typed) { Set[:typed] }

    it "is not handed on by a write that is only spelled" do
      expect(described_class.passed_on(typed, true)).to eq(typed)
      expect(described_class.passed_on(typed, false)).to be_nil
      expect(described_class.passed_on(Set[:typed, :guard], false)).to eq(Set[:guard])
      expect(described_class.passed_on(Set[], false)).to eq(Set[])
    end

    it "keeps a mark without a reason apart as `:plain`" do
      expect(described_class.unite(typed, Set[])).to eq(Set[:typed, :plain])
      expect(described_class.unite(Set[], typed)).to eq(Set[:typed, :plain])
      expect(described_class.unite(typed, typed)).to eq(typed)
      expect(described_class.added(typed, Set[])).to eq(Set[:typed, :plain])
    end

    it "stops no call rule where it is `:plain`" do
      scope = Rigor::Scope.empty(environment: Rigor::Environment.default)
                          .with_local(:v, Rigor::Type::Combinator.constant_of(0)).with_report_doubt(%i[local v], :plain)
      read = Prism.parse("v = 0\nv").value.statements.body.last
      expect(Rigor::Inference::ReportDoubt.declines?(read, scope, "call.undefined-method")).to be(false)
    end

    it "adds nothing to a mark that another rule's mark would add nothing to" do
      [[typed, typed], [Set[:guard], Set[]], [Set[:guard], Set[:plain]],
       [Set[:typed, :plain], Set[]]].each do |mark, more|
        expect(described_class.added(mark, more)).to equal(mark)
      end
    end
  end
end
