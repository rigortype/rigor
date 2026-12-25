# frozen_string_literal: true

require "spec_helper"
require "open3"
require "prism"
require "rbconfig"

# Issue #4231 — a passed `===`, `eql?` or `equal?` against a literal narrows a finite union of value literals, as a
# passed `==` does.
RSpec.describe "literal test narrowing", type: :runner do
  def union_of(values)
    Rigor::Type::Combinator.union(*values.map { |value| Rigor::Type::Combinator.constant_of(value) })
  end

  def edges(predicate, subject_type)
    scope = Rigor::Scope.empty.with_local(:x, subject_type).with_local(:y, union_of([:add]))
    node = Prism.parse(predicate, scopes: [%i[x y]]).value.statements.body.first
    Rigor::Inference::Narrowing.predicate_scopes(node, scope).map { |edge| edge.local(:x) }
  end

  # The values the test is true for, asked of Ruby itself.
  def true_in_ruby(form, literal, values)
    test = eval("->(x) { #{form.sub('L', literal.inspect)} }", binding, __FILE__, __LINE__) # rubocop:disable Security/Eval
    values.select { |value| test.call(value) }
  end

  def self.forms
    ["L === x", "x === L", "x.eql?(L)", "L.eql?(x)", "x.equal?(L)", "L.equal?(x)"]
  end

  forms.each do |form|
    [[%i[add sub], :add], [[1, 2], 1], [%w[add sub], "add"]].each do |values, literal|
      it "narrows #{values.inspect} under `#{form.sub('L', literal.inspect)}` and its negation" do
        predicate = form.sub("L", literal.inspect)
        # Two equal Strings need not be one object, so a failed `equal?` removes none of them.
        identity_on_strings = form.include?("equal?") && literal.is_a?(String)
        expect(true_in_ruby(form, literal, values)).to eq(identity_on_strings ? [] : [literal])
        truthy = union_of([literal])
        falsey = union_of(identity_on_strings ? values : values - [literal])

        expect(edges(predicate, union_of(values))).to eq([truthy, falsey])
        expect(edges("!(#{predicate})", union_of(values))).to eq([falsey, truthy])
      end
    end
  end

  describe "singleton literals" do
    [nil, true, false].each do |literal|
      it "narrows `nil | true | false` under every form against #{literal.inspect}" do
        values = [nil, true, false]
        ["L === x", "x === L", "x.eql?(L)", "L.eql?(x)", "x.equal?(L)", "L.equal?(x)"].each do |form|
          expect(edges(form.sub("L", literal.inspect), union_of(values)))
            .to eq([union_of([literal]), union_of(values - [literal])]), form
        end
      end
    end
  end

  describe "cross-class members and literals" do
    # `==` narrows nothing where a Float is involved, and these tests answer as it does.
    it "leaves a Float member or literal alone on both edges" do
      answers = %i[=== eql? equal?].map { |test| 1.public_send(test, 1.0) }
      expect(answers).to eq([true, false, false])
      mixed = union_of([1, 1.0, 2])
      ["1 === x", "x.eql?(1)", "x.equal?(1)", "x == 1"].each do |predicate|
        expect(edges(predicate, mixed)).to eq([mixed, mixed]), predicate
      end
      ["1.0 === x", "x === 1.0", "x.eql?(1.0)", "x.equal?(1.0)"].each do |predicate|
        expect(edges(predicate, union_of([1, 2]))).to eq([union_of([1, 2])] * 2), predicate
      end
    end

    it "drops the whole subject on the truthy edge for a literal of another class" do
      expect([:add.public_send(:===, "add"), "add".eql?(:add)]).to eq([false, false])
      type = union_of(%i[add sub])
      expect(edges("x.eql?(\"add\")", type)).to eq([Rigor::Type::Combinator.bot, type])
    end

    it "keeps a String member past a failed `equal?`, since equal Strings may be two objects" do
      expect("a".equal?("a".dup)).to be(false)
      expect(edges("x.equal?(\"add\")", union_of(["add", :sub, nil])).last).to eq(union_of(["add", :sub, nil]))
    end

    it "keeps a large Integer past a failed `equal?`" do
      big = 2**80
      expect(big.equal?(2**80)).to be(false)
      expect(edges("x.equal?(#{big})", union_of([big, 1])).last).to eq(union_of([big, 1]))
    end
  end

  describe "Complements.literal_test_edges" do
    it "answers nil for a literal that is no trusted value" do
      subject_type = union_of([1, 2])
      [union_of([1.0]), Rigor::Type::Combinator.nominal_of("String")].each do |literal|
        expect(Rigor::Inference::Narrowing::Complements.literal_test_edges(subject_type, literal, :===)).to be_nil
      end
    end
  end

  describe "what is left alone" do
    let(:symbol_nominal) { Rigor::Type::Combinator.nominal_of("Symbol") }

    def with_member(member)
      Rigor::Type::Combinator.union(Rigor::Type::Combinator.constant_of(:add), member)
    end

    {
      "a class member" => -> { Rigor::Type::Combinator.singleton_of("String") },
      "a Regexp member" => -> { Rigor::Type::Combinator.nominal_of("Regexp") },
      "a nominal member" => -> { Rigor::Type::Combinator.nominal_of("Symbol") },
      "an untyped member" => -> { Rigor::Type::Combinator.untyped }
    }.each do |label, member|
      it "does not narrow a union with #{label}" do
        type = with_member(instance_exec(&member))
        ["x === :add", "x.eql?(:add)", "x.equal?(:add)", ":add === x"].each do |predicate|
          expect(edges(predicate, type)).to eq([type, type]), predicate
        end
      end
    end

    it "does not narrow against an operand that is no literal" do
      type = union_of(%i[add sub])
      ["x === y", "x.eql?(y)", "y.equal?(x)", "x.eql?(:\"a\#{y}\")"].each do |predicate|
        expect(edges(predicate, type)).to eq([type, type]), predicate
      end
    end

    it "does not narrow a call of another shape" do
      type = union_of(%i[add sub])
      ["x.eql?(:add, :sub)", "x.eql?", "x.eql?(:add) { 1 }"].each do |predicate|
        expect(edges(predicate, type)).to eq([type, type]), predicate
      end
    end

    it "keeps `nil` past a failed safe-navigation test, which `nil` never runs" do
      type = union_of([:add, nil])
      expect(edges("x&.eql?(nil)", type).last).to eq(type)
    end
  end

  def dumps(source)
    analyze(source).diagnostics.filter_map do |d|
      d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type")
    end
  end

  it "narrows a local, a block parameter and an instance variable in every spelling" do
    body = lambda do |name|
      [":add === #{name}", "#{name} === :add", "#{name}.eql?(:add)", "#{name}.equal?(:add)"].map do |test|
        "if #{test} then dump_type(#{name}) else dump_type(#{name}) end"
      end.join("\n")
    end
    messages = dumps(<<~RUBY)
      require "rigor/testing"
      include Rigor::Testing
      o = ARGV.empty? ? :add : :sub
      #{body.call('o')}
      [o].each do |b|
        #{body.call('b')}
      end
      class Box
        def initialize = (@o = ARGV.empty? ? :add : :sub)
        def m
          #{body.call('@o')}
        end
      end
    RUBY
    expect(messages).to eq([":add", ":sub"] * 12)
  end

  it "leaves a global alone, as `==` does" do
    expect(dumps(<<~RUBY)).to eq([":add | :sub"])
      require "rigor/testing"
      include Rigor::Testing
      $o = ARGV.empty? ? :add : :sub
      dump_type($o) if $o.eql?(:add)
    RUBY
  end

  it "gives an instance variable its type back after a call that may rebind it" do
    expect(dumps(<<~RUBY)).to eq([":add", ":add | :sub"])
      require "rigor/testing"
      include Rigor::Testing
      class Box
        def initialize(callback)
          @o = ARGV.empty? ? :add : :sub
          @callback = callback
        end

        def m
          return unless @o.eql?(:add)

          dump_type(@o)
          @callback.call
          dump_type(@o)
        end
      end
    RUBY
  end

  it "narrows the falsey edge of `unless`" do
    expect(dumps(<<~RUBY)).to eq([":sub"])
      require "rigor/testing"
      include Rigor::Testing
      o = ARGV.empty? ? :add : :sub
      unless o.eql?(:add)
        dump_type(o)
      end
    RUBY
  end

  describe "the issue's program" do
    let(:source) do
      <<~RUBY
        class Ops
          ADD = { add: "plus" }.freeze
          def initialize = (@ops = ARGV.map { |s| s == "+" ? :add : :sub })
          def a = @ops.each { |o| if o == :add then l = ADD[o]; puts l.upcase end }
          def b = @ops.each { |o| if :add === o then l = ADD[o]; puts l.upcase end }
          def c = @ops.each { |o| if o.equal?(:add) then l = ADD[o]; puts l.upcase end }
          def d = @ops.each { |o| if o.eql?(:add) then l = ADD[o]; puts l.upcase end }
        end
        ops = Ops.new
        ops.a; ops.b; ops.c; ops.d
      RUBY
    end

    it "reports nothing" do
      result = analyze(source, config: { "parameter_inference" => true })
      expect(result.diagnostics.map(&:rule)).to eq([])
    end

    it "runs without raising" do
      out, err, status = Open3.capture3(RbConfig.ruby, "-e", source, "--", "+", "-")
      expect([out, err, status.success?]).to eq(["PLUS\n" * 4, "", true])
    end

    it "reports nothing on a local, with no option" do
      result = analyze(<<~RUBY)
        ADD = { add: "plus" }.freeze
        o = ARGV.empty? ? :add : :sub
        if :add === o then puts ADD[o].upcase end
        if o === :add then puts ADD[o].upcase end
        if o.equal?(:add) then puts ADD[o].upcase end
        if o.eql?(:add) then puts ADD[o].upcase end
      RUBY
      expect(result.diagnostics.map(&:rule)).to eq([])
    end
  end
end
