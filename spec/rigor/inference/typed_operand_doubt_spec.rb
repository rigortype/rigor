# frozen_string_literal: true

require "spec_helper"

# Issues #4097 and #4303 — a write of a slot or variable inside an operand the evaluator types rather than evaluates is
# not applied to the scope, so a later use was reported on correct programs. The types stay; the slot or variable is
# marked and no report made.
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

  # Issue #4303 — the same for a variable the operand rebinds.
  describe "a variable written in such an operand" do
    # `statement` after `name` is 0, then a call only a String answers.
    def rebinding(statement, name: "x", before: "0")
      <<~RUBY
        def m(c, list)
          y = 0
          #{name} = #{before}
          #{statement}
          #{name}.upcase
        end
      RUBY
    end

    {
      "the value of an attribute operator write" => "c.n += (x = 's'; 1)",
      "a regexp interpolation" => "/\#{x = 's'}/",
      "a block in the operand" => "c.n ||= list.each { x = 's' }",
      "a multiple assignment there" => "c.n ||= (x, y = 's', 1)",
      "a `for` index there" => "c.n ||= (for x in ['s'] do end)",
      "a `rescue` reference there" => "c.n ||= (begin; raise 's'; rescue => x; 1; end)",
      "a pattern there" => "c.n ||= (case 's'; in x then 1; end)",
      "a pattern test there" => "c.n ||= ('s' in x)",
      "a pattern match there" => "c.n ||= ('s' => x; 1)",
      "a named capture there" => "c.n ||= (/(?<x>s)/ =~ 's')",
      "an attribute target's receiver" => "(x = 's'; c).n, y = 1, 2",
      "a splat test of a `when`" => "case c when *(x = 's'; [c]) then x.upcase end",
      "a splat test of a `when`, after another test, for the later clauses" =>
        "case c when 5, *(x = 's'; [1]) then 1 when 6 then x.upcase else x.upcase end",
      "a splat test of a `when`, in a call the splat makes" => "case c when *list.push(x = 's') then x.upcase end",
      "a splat test of a `when`, of a `case` without a subject" =>
        "case when *list.push(x = 's') then x.upcase when c then x.upcase end",
      "a splat test of a `when`, after a test that writes it" => "case c when (x = 0), *(x = 's'; [1]) then 1 end",
      "a splat test of a `when`, in a `case` that is an operand" =>
        "c.n += (case c when *(x = 's'; [1]) then 1 else 2 end)",
      "a splat test of a `when`, in a block" => "list.each { case c when *(x = 's'; [1]) then x.upcase end }",
      "a splat test of a `when`, in a loop that reads it first" =>
        "while c.more?\n  x.upcase\n  case c when *(x = 's'; [1]) then 1 end\nend"
    }.each do |form, statement|
      it "is not reported on after a write in #{form}" do
        expect(reports(rebinding(statement))).to eq([])
      end
    end

    {
      "an instance variable" => "@q", "a class variable" => "@@q", "a global" => "$q"
    }.each do |kind, name|
      it "is not reported on where it is #{kind}" do
        source = "class K\n#{rebinding("c.n += (#{name} = 's'; 1)", name: name)}end\n"
        expect(reports(source)).to eq([])
        expect(reports(source.sub("(#{name} = 's'; 1)", "1"))).to eq(["call.undefined-method"])
      end
    end

    it "is not reported on where a literal `instance_variable_set` writes it" do
      expect(reports(rebinding("c.n += (instance_variable_set(:@q, 's'); 1)", name: "@q"))).to eq([])
    end

    it "is not reported on as an operand the rules about values read" do
      expect(reports(<<~RUBY)).to eq([])
        def m(c)
          x = 0
          c.n += (x = 5)
          puts "x" if x == 0
          10 / x
          x = 0
          c.n += (x = "s"; 1)
          raise x if c.odd?
          x = "s"
          c.n += (x = ->(a) { a }; 1)
          x.length(1)
        end
      RUBY
    end

    it "is not reported on as a `nil` a method returns" do
      sig = { "k.rbs" => "class K\n  def m: (untyped) -> String\nend\n" }
      rules = ["(x = 's'; 1)", "1"].map do |value|
        source = "class K\n  def m(c)\n    x = nil\n    c.n += #{value}\n    x\n  end\nend\n"
        analyze(source, sig: sig).diagnostics.map(&:rule)
      end
      expect(rules.map { |found| found.include?("def.return-type-mismatch") }).to eq([false, true])
    end

    # As the mark of a variable a loop rebinds, it says nothing of the class the value has.
    it "is reported on as a returned value refused for more than a `nil`, and a slot is" do
      sig = { "k.rbs" => "class K\n  def m: (untyped) -> String\nend\n" }
      found = { "x" => %w[nil 0], "h[:k]" => %w[nil 0] }.to_h do |name, values|
        rules = values.map do |value|
          body = "h = {}\n    #{name} #{name == 'x' ? '=' : '||='} #{value}\n    c.n += (#{name} = 's'; 1)\n    #{name}"
          analyze("class K\n  def m(c)\n    #{body}\n  end\nend\n", sig: sig).diagnostics.map(&:rule)
        end
        [name, rules.map { |list| list.include?("def.return-type-mismatch") }]
      end
      expect(found).to eq("x" => [false, true], "h[:k]" => [false, true])
    end

    it "is not reported on where only one branch binds it by a write the evaluator runs" do
      expect(reports(<<~RUBY)).to eq([])
        def m(c)
          if c
            c.n += (x = 1)
          else
            x = nil
            return if c.nil?
          end
          x + 1
        end
      RUBY
    end

    it "is not reported on at the head of a loop whose body holds the operand" do
      expect(reports(<<~RUBY)).to eq([])
        def m(c, list)
          x = y = z = nil
          while c.more?
            x + 1 if c.odd?
            c.n += (x = 7)
          end
          until c.more?
            y + 1 if c.odd?
            c.n += (y = 7)
          end
          for item in list do
            z + 1 if item
            c.n += (z = 7)
          end
        end
      RUBY
    end

    it "is not reported on in the body of a `for` whose index holds the operand" do
      %w[x @x @@x $x].each do |name|
        expect(reports(<<~RUBY)).to eq([])
          class K
            def m(list)
              #{name} = nil
              for list[(#{name} = "s"; 0)] in [1, 2]
                #{name}.upcase
              end
            end
          end
        RUBY
      end
    end

    it "is not reported on after a write in the header of a `class <<` in the operand" do
      expect(reports(rebinding("c.n += (class << (x = 's'; c); 1; end)"))).to eq([])
    end

    it "takes no slot's mark away where the slot's receiver has the name of another variable" do
      ["c.n += (class << c; h = {}; h[:k] = 5; 1; end)", "list.each { |h, z = (h[:k] = 5)| z }"].each do |write|
        expect(reports("def m(c, list)\n  h = {}\n  h[:k] ||= 0\n  #{write}\n  h[:k].upcase\nend\n")).to eq([])
      end
    end

    it "is not reported on where it is a global the body of a `class <<` in the operand writes" do
      expect(reports(rebinding("c.n += (class << c; $q = 's'; 1; end)", name: "$q"))).to eq([])
    end

    # Ruby looks a class variable up past a `class <<`, and a subclass writes its parent's.
    it "is not reported on where it is a class variable the body of a `class <<` or subclass writes" do
      expect(reports(<<~RUBY)).to eq([])
        class K
          @@q = nil
          def m(c)
            @@q = nil
            c.n += (class << c; @@q = 5; end)
            @@q + 1
          end
        end
      RUBY
      expect(reports(<<~RUBY)).to eq([])
        class K
          @@q = nil
          c = Struct.new(:n).new(1)
          c.n += (class Sub < K; @@q = 5; end)
          @@q + 1
        end
      RUBY
    end

    it "is not reported on after a write in the path of a `module` in the operand" do
      source = "x = nil\nc = Struct.new(:n).new(1)\nc.n += (module (x = Object)::Foo; 1; end)\nx.name\n"
      expect(reports(source)).to eq([])
    end

    it "is not reported on after a write in the value of a constant" do
      ["Y ||= (x = 1)", "Object::Y ||= (x = 1)", "Y = (x = 1)", "Object::Y = (x = 1)"].each do |write|
        expect(reports("x = nil\n#{write}\nx + 1\n")).to eq([])
      end
    end

    it "keeps its type" do
      expect(dumps("def m(c)\n  x = nil\n  c.n += (x = 1)\n  dump_type(x)\nend\n")).to eq(["nil"])
    end

    # The call raises in each, and is still reported.
    {
      "an operand that writes another" => "c.n += (y = 's'; 1)",
      "an operand that reads it" => "c.n += x",
      "a block parameter of the same name" => "c.n ||= list.map { |x| x = 's' }",
      "a default that writes a block's own parameter" => "list.each { |x, z = (x = 's')| z }",
      "a class body's own local" => "c.n += (class << c; x = 's'; 1; end)",
      "an operand in a class body" => "y = class << c; c.n += (x = 's'; 1); end",
      "an exception list in a class body" => "y = class << c; begin; 1; rescue (x = 's'; KeyError); 2; end; end",
      "a rescue reference in a class body" => "y = class << c; begin; 1; rescue => list[x = 's']; 2; end; end",
      "a splat test of a `when` in a class body" => "y = class << c; case 1 when *(x = 's'; [1]) then 1 end; end",
      "a write `defined?` never runs" => "c.n += (defined?(x = 's') ? 1 : 2)",
      "a regexp in `defined?`" => "defined?(/\#{x = 's'}/)",
      "a method definition's own local" => "c.n ||= (def o = (x = 's'))",
      "a sure write past the operand" => "c.n += (x = 's'; 1)\n  x = 0",
      "a multiple assignment past the operand" => "c.n += (x = 's'; 1)\n  x, y = 0, 1",
      "a write the evaluator runs" => "y = (x = 1)",
      "a multiple assignment that reads it" => "x, y = x, 1",
      "a pattern that reads and binds it" => "x => Integer => x"
    }.each do |form, statement|
      it "is still reported on after #{form}" do
        expect(reports(rebinding(statement))).to include("call.undefined-method")
      end
    end

    it "is still reported on after a nested multiple assignment that reads and binds it" do
      expect(reports(rebinding("(@q, z), y = [@q, 1], 1", name: "@q"))).to eq(["call.undefined-method"])
    end

    it "is still reported on before a test of a `when` that the evaluator runs writes it" do
      source = rebinding("y = (x.upcase; case c when (x = 's') then 1 end)\n  x = 's'")
      expect(reports(source)).to eq(["call.undefined-method"])
    end

    it "is still reported on after a write of the same name in the body of a `class` or `module`" do
      %w[class module].each do |keyword|
        source = "x = nil\nc = Struct.new(:n).new(1)\nc.n += (#{keyword} Foo; x = 5; end)\nx + 1\n"
        expect(reports(source)).to include("call.undefined-method")
      end
    end

    it "is still reported on after a write of the instance variable of another `self`" do
      expect(reports(rebinding("c.n += (class << c; @q = 's'; 1; end)", name: "@q"))).to eq(["call.undefined-method"])
      expect(reports(rebinding("y = class << c; c.n += (@q = 's'; 1); end", name: "@q")))
        .to eq(["call.undefined-method"])
    end

    it "marks no instance variable the scope does not bind" do
      scope = Rigor::Scope.empty(environment: Rigor::Environment.default)
      write = Prism.parse("@q = 1").value.statements.body.last
      expect(described_class.mark(write, scope).report_doubts).to be_empty
    end
  end

  describe "a `rescue` exception list that writes" do
    it "marks the variable and the slot in its clause" do
      expect(reports(<<~RUBY)).to eq([])
        def m
          x = nil
          h = {}
          h[:k] ||= 0
          begin
            work
          rescue (x = h[:k] = "s"; ArgumentError)
            x.upcase
            h[:k].upcase
          end
        end
      RUBY
    end

    it "marks the variable in a later clause and past the `begin`" do
      expect(reports(<<~RUBY)).to eq([])
        def m
          x = 0
          begin
            work
          rescue TypeError, (x = "s"; ArgumentError)
            1
          rescue KeyError
            x.upcase
          end
          x.upcase
        end
      RUBY
    end

    # A body that writes has its clauses entered from two scopes ({StatementEvaluator#raised_entries}).
    it "marks the variable in the rest of the list, whether or not the body writes" do
      ["work", "y = work"].each do |body|
        expect(reports(<<~RUBY)).to eq([])
          def m
            x = 0
            begin
              #{body}
            rescue (x = "s"; ArgumentError), (x.upcase; KeyError)
              y
            end
          end
        RUBY
      end
    end

    it "marks the variable where the `begin` is an operand" do
      expect(reports(<<~RUBY)).to eq([])
        def m
          x = 0
          puts(begin; work; rescue (x = "s"; ArgumentError); x.upcase; end)
        end
      RUBY
    end

    it "marks the variable written in an operand of the clause's reference" do
      expect(reports(<<~RUBY)).to eq([])
        def m(h)
          x = nil
          begin
            work
          rescue => h[x = 1]
            x + 1
          end
        end
      RUBY
    end

    it "leaves the body and the clauses before it alone" do
      expect(reports(<<~RUBY)).to eq(%w[call.undefined-method call.undefined-method])
        def m
          x = 0
          begin
            x.upcase
          rescue KeyError
            x.upcase
            raise
          rescue (x = "s"; ArgumentError)
            x.upcase
          end
        end
      RUBY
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
      clause = "begin\nwork\nrescue (@h[:k] = 5; ArgumentError)\n1\nend"
      expect(left(clause, scope: scope)[%i[ivar @h k]]).to include(:typed)
      expect(left(clause, scope: scope, in_operand: true)[%i[ivar @h k]].to_a).not_to include(:typed)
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
