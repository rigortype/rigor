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

    it "removes an Integer of 30 bits plus sign and keeps the next one past a failed `equal?`" do
      small = (2**30) - 1
      large = 2**30
      expect(edges("x.equal?(#{small})", union_of([small, 1])).last).to eq(union_of([1]))
      expect(edges("x.equal?(#{large})", union_of([large, 1])).last).to eq(union_of([large, 1]))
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
    locals = [":add", ":sub"] * 8
    instance_variable = [":add", ":add | :sub"] * 4
    expect(messages).to eq(locals + instance_variable)
  end

  it "swaps the edges of an instance variable under a negation" do
    expect(dumps(<<~RUBY)).to eq([":add | :sub", ":add", ":add | :sub", ":add", ":add | :sub", ":add"])
      require "rigor/testing"
      include Rigor::Testing
      class Box
        def initialize = (@k = ARGV.empty? ? :add : :sub)
        def m
          if !@k.equal?(:add) then dump_type(@k) else dump_type(@k) end
          if not @k.eql?(:add) then dump_type(@k) else dump_type(@k) end
          unless :add === @k then dump_type(@k) else dump_type(@k) end
        end
      end
    RUBY
  end

  it "narrows a written receiver, not a written argument" do
    expect(dumps(<<~RUBY)).to eq([":add", ":add | :sub"])
      require "rigor/testing"
      include Rigor::Testing
      o = ARGV.empty? ? :add : :sub
      if (z = o) === :add
        dump_type(z)
      end
      if :add === (w = o)
        dump_type(w)
      end
    RUBY
  end

  it "leaves a constant alone, as `==` does" do
    expect(dumps(<<~RUBY)).to eq([":add | :sub"])
      require "rigor/testing"
      include Rigor::Testing
      O = ARGV.empty? ? :add : :sub
      dump_type(O) if O.eql?(:add)
    RUBY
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
    expect(dumps(<<~RUBY)).to eq([":add | :sub"])
      require "rigor/testing"
      include Rigor::Testing
      class Box
        def initialize(callback)
          @o = ARGV.empty? ? :add : :sub
          @callback = callback
        end

        def m
          return unless @o.eql?(:add)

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

  # A failed test of an instance variable removes nothing: its type is its own class's writes, which a subclass or
  # `instance_variable_set` can extend.
  describe "an instance variable written outside its class" do
    # The rules reported for `source`, and what Ruby prints running it.
    def reported_and_printed(source)
      out, err, status = Open3.capture3(RbConfig.ruby, "-e", source)
      [analyze(source).diagnostics.map(&:rule), out, err, status.success?]
    end

    it "reports nothing after a failed `eql?` on a String" do
      program = <<~RUBY
        class Base
          def initialize
            @mode = ARGV[0] == "a" ? "fast" : "slow"
          end

          def label
            return "F" if @mode.eql?("fast")
            return "S" if @mode.eql?("slow")

            "other:\#{@mode}"
          end
        end

        class Turbo < Base
          def initialize
            super
            @mode = "turbo"
          end
        end
        puts Turbo.new.label
      RUBY
      expect(reported_and_printed(program)).to eq([[], "other:turbo\n", "", true])
    end

    it "reports nothing after a failed `equal?` on a Symbol" do
      program = <<~RUBY
        class Calc
          def initialize
            @k = ARGV[0] == "a" ? :add : :sub
          end

          def name
            return "add" if @k.equal?(:add)
            return "sub" if @k == :sub

            "other:\#{@k}"
          end
        end

        class Sci < Calc
          def initialize
            super
            @k = :pow
          end
        end
        puts Sci.new.name
      RUBY
      expect(reported_and_printed(program)).to eq([[], "other:pow\n", "", true])
    end

    it "reports nothing after a failed `===` on an Integer" do
      program = <<~RUBY
        class Job
          def initialize
            @state = ARGV[0] == "a" ? 1 : 2
          end

          def describe
            if 1 === @state
              "queued"
            elsif @state == 2
              "running"
            else
              "state \#{@state}"
            end
          end
        end
        job = Job.new
        job.instance_variable_set(:@state, 3)
        puts job.describe
      RUBY
      expect(reported_and_printed(program)).to eq([[], "state 3\n", "", true])
    end

    def turbo_reading(methods)
      <<~RUBY
        class Base
          def initialize
            @mode = ARGV[0] == "a" ? "fast" : "slow"
          end

          #{methods}
        end

        class Turbo < Base
          def initialize
            super
            @mode = "turbo"
          end
        end
        puts Turbo.new.label
      RUBY
    end

    {
      "an `elsif`" => 'def label = if @mode.eql?("fast") then "F" elsif @mode.eql?("slow") then "S" else "other" end',
      "a ternary" => 'def label = @mode.eql?("fast") ? "F" : (@mode.eql?("slow") ? "S" : "other")',
      "a `raise ... unless a || b`" => <<~GUARD
        def label
          raise "bad" unless @mode.eql?("fast") || @mode.eql?("turbo") || @mode.eql?("slow")

          "other"
        end
      GUARD
    }.each do |shape, method|
      it "reports nothing in #{shape}" do
        expect(reported_and_printed(turbo_reading(method))).to eq([[], "other\n", "", true])
      end
    end
  end

  # A subclass can write a literal the class never does, so the branch runs and `bot` would be wrong there; reading the
  # literal instead would survive the join. So the test says nothing about the variable.
  describe "a literal the class never writes, tested on an instance variable" do
    def reported_and_printed(source, sig: {})
      out, err, status = Open3.capture3(RbConfig.ruby, "-e", source)
      [analyze(source, sig: sig).diagnostics.map(&:rule), out, err, status.success?]
    end

    def greeter(body)
      <<~RUBY
        class Greeter
          def initialize
            @name = ARGV[0] == "a" ? "ann" : "bob"
          end

          def shout
            #{body}
          end
        end
        puts Greeter.new.shout
      RUBY
    end

    def boosted(body, writes: 'ARGV[0] == "a" ? :fast : :slow', turbo: ":turbo")
      <<~RUBY
        class Base
          def initialize
            @mode = #{writes}
          end

          def boost
            level = :none
            #{body}
            puts "no boost" if level == :none
            level
          end
        end

        class Turbo < Base
          def initialize
            super
            @mode = #{turbo}
          end
        end
        p Turbo.new.boost
      RUBY
    end

    {
      "`equal?`" => "level = @mode if @mode.equal?(:turbo)",
      "`===`" => "level = @mode if :turbo === @mode",
      "a ternary with `eql?`" => "level = @mode.eql?(:turbo) ? @mode : level",
      "`unless !`" => "level = @mode unless !@mode.equal?(:turbo)",
      "a `while` condition" => "while @mode.equal?(:turbo)\n      level = @mode\n      break\n    end",
      "a `case` with no subject" => "case\n    when @mode.eql?(:turbo) then level = @mode\n    end",
      "an `&&` of two tests" => "level = @mode if @mode.eql?(:turbo) && @mode.equal?(:turbo)"
    }.each do |shape, body|
      it "reports nothing on a value copied under #{shape}" do
        expect(reported_and_printed(boosted(body))).to eq([[], ":turbo\n", "", true])
      end
    end

    it "reports nothing on an Integer, `nil` or `true` the class never writes" do
      programs = [
        boosted("level = @mode if @mode.eql?(3)", writes: 'ARGV[0] == "a" ? 1 : 2', turbo: "3"),
        boosted("level = @mode if @mode.equal?(nil)", turbo: "nil"),
        boosted("level = @mode if @mode.equal?(true)", turbo: "true")
      ]
      expect(programs.map { |program| reported_and_printed(program) })
        .to eq(%W[3\n nil\n true\n].map { |printed| [[], printed, "", true] })
    end

    {
      "`equal?(nil)`" => "warn \"name unset\" if @name.equal?(nil)\n    name = @name\n    name.upcase",
      "`unless ... end`" => "unless @name.equal?(nil)\n      $stdout.flush\n    end\n    @name.upcase",
      "`a || b`" => "warn \"empty\" if @name.equal?(nil) || @name.empty?\n    @name.upcase"
    }.each do |shape, body|
      it "leaves the type after the join as it was, under #{shape}" do
        expect(reported_and_printed(greeter(body))).to eq([[], "BOB\n", "", true])
      end
    end

    # The constant folder reports the `eql?(nil)` test itself, as it did before issue #4231, and nothing follows from it.
    it "leaves the type after the join as it was, under `eql?(nil)`" do
      source = greeter("warn \"name unset\" if @name.eql?(nil)\n    name = @name\n    name.upcase")

      expect(reported_and_printed(source)).to eq([["flow.always-truthy-condition"], "BOB\n", "", true])
    end

    it "keeps a declared return type after the join" do
      sig = { "greeter.rbs" => <<~RBS }
        class Greeter
          def initialize: () -> void
          def shout: () -> String
        end
      RBS
      source = greeter("warn \"name unset\" if @name.equal?(nil)\n    @name")

      expect(reported_and_printed(source, sig: sig)).to eq([[], "bob\n", "", true])
    end

    it "keeps the entry type in the guard and after the join" do
      expect(dumps(<<~RUBY)).to eq([":fast | :slow"] * 2)
        require "rigor/testing"
        include Rigor::Testing
        class Box
          def initialize = (@mode = ARGV.empty? ? :fast : :slow)

          def m
            if @mode.eql?(:turbo)
              dump_type(@mode)
            end
            dump_type(@mode)
          end
        end
      RUBY
    end

    it "leaves a local `bot` there, since every write to it is in view" do
      expect(dumps(<<~RUBY)).to eq(["bot"])
        require "rigor/testing"
        include Rigor::Testing
        k = ARGV.empty? ? :fast : :slow
        if k.eql?(:turbo)
          dump_type(k)
        end
      RUBY
    end

    it "drops the optimistic mark where a member passes a test the miss fails, as `==` does for a local" do
      mark = Rigor::Inference::OptimisticOrigin::IMPLICITLY_RETURNS_NIL
      scope = Rigor::Scope.empty.with_ivar(:@o, union_of(%i[add sub])).with_optimistic_ivar(:@o, mark, miss: nil)
      marked = ["@o.eql?(:add)", "@o.equal?(:add)", "@o === :add", "@o.eql?(:other)"].map do |predicate|
        node = Prism.parse(predicate).value.statements.body.first
        !Rigor::Inference::Narrowing.predicate_scopes(node, scope).first.optimistic_ivar(:@o).nil?
      end
      expect(marked).to eq([false, false, false, true])
    end
  end

  # As `==` does, and each row is true of the value the local holds.
  it "reports a local's second test, as `==` does" do
    rules = ["==", "eql?"].map do |test|
      analyze(<<~RUBY).diagnostics.map(&:rule)
        def m(flag)
          k = flag ? "add" : "sub"
          return 1 if k.#{test}("add")

          puts "sub" if k.#{test}("sub")
        end
      RUBY
    end
    expect(rules).to eq([["flow.always-truthy-condition"]] * 2)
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
