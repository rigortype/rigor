# frozen_string_literal: true

require "spec_helper"

# ADR-139 R2 (#3789, slice E2) — a rescue clause and a rescue modifier's fallback are entered with what every raise
# source of the body agrees on (`Scope#at_raise_edge`): a name the body moved reads `Dynamic[top]` however it was
# written, and one it did not keeps its type.
RSpec.describe "the entry of a clause reached by raising", type: :runner do
  def diagnostics(source)
    analyze(files: { "code.rb" => %(require "rigor/testing"\n#{source}) }).diagnostics
  end

  def dumps(source)
    diagnostics(source).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.qualified_rule == "dump.type"
    end
  end

  # What `read` dumps when every name in it is withheld.
  def withheld(read) = read.start_with?("[") ? "[Dynamic[top], Dynamic[top]]" : "Dynamic[top]"

  def rules(source) = diagnostics(source).map(&:qualified_rule)

  # `write` between an initialising `init` and a raise, `read` dumped in the clause.
  def in_clause(init, write, read)
    dumps(<<~RUBY)
      class Subject
        def m(s, o, h)
          #{init}
          begin
            #{write}
            Integer(s)
          rescue ArgumentError
            Rigor.dump_type(#{read})
          end
        end
      end
    RUBY
  end

  def in_fallback(init, write, read)
    dumps(<<~RUBY)
      class Subject
        def m(s, o, h)
          #{init}
          (#{write}; Integer(s)) rescue Rigor.dump_type(#{read})
        end
      end
    RUBY
  end

  describe "a name written once and never mentioned in the clause" do
    # `work("z")` raises after the write, so each read past the `begin` finds the String.
    { "local" => "x", "ivar" => "@x", "class variable" => "@@x", "global" => "$e2_x" }.each do |label, name|
      it "reports nothing past the begin for a #{label}" do
        expect(rules(<<~RUBY)).to eq([])
          class Subject
            def work(s) = Integer(s)

            def m(s)
              #{name} = nil
              begin
                #{name} = "s"
                work(s)
              rescue ArgumentError
              end
              #{name}.upcase
            end
          end
        RUBY
      end
    end
  end

  describe "a moved binding" do
    moved = {
      "a plain local write" => ["x = nil", 'x = "s"', "x"],
      "a local `||=`" => ["x = nil", 'x ||= "s"', "x"],
      "an ivar `||=`" => ["@x = nil", '@x ||= "s"', "@x"],
      "a class variable write" => ["@@x = nil", '@@x = "s"', "@@x"],
      "a class variable `||=`" => ["@@x = nil", '@@x ||= "s"', "@@x"],
      "a global write" => ["$e2_g = nil", '$e2_g = "s"', "$e2_g"],
      "a global `||=`" => ["$e2_g = nil", '$e2_g ||= "s"', "$e2_g"],
      "an `instance_variable_set`" => ["@x = nil", 'instance_variable_set(:@x, "s")', "@x"],
      "a multi-assignment" => ["x = nil\n@x = nil", 'x, @x = "s", "s"', "[x, @x]"],
      "a write and its reset in one statement" => ["x = nil", 'p(x = "s", Integer(s), x = nil)', "x"],
      "a write in the raising call's operands" => ["x = nil", 'p(x = "s", Integer(s))', "x"],
      "a write in a block" => ["x = nil", "[1].each { x = 1; Integer(s); x = nil }", "x"],
      "a write in a `yield` operand" => ["x = nil", 'yield(x = "s", Integer(s))', "x"],
      "a write in a nested begin" => ["x = nil", 'begin; x = "s"; Integer(s); ensure; x = nil; end', "x"],
      "a write in an attribute write's value" => ["x = nil", 'o.a += (x = "s"; Integer(s)); x = nil', "x"],
      "a write in a pattern guard" =>
        ["x = nil", 'case 1; in Integer if (x = "s"; Integer(s)); 1; end; x = nil', "x"],
      "a name the body first binds" => ["", "x = 1", "x"]
    }
    moved.each do |label, (init, write, read)|
      it "is withheld from a clause after #{label}" do
        expect(in_clause(init, write, read)).to eq([withheld(read)])
      end
    end

    moved.except("a write in a pattern guard").each do |label, (init, write, read)|
      it "is withheld from a modifier's fallback after #{label}" do
        expect(in_fallback(init, write, read)).to eq([withheld(read)])
      end
    end
  end

  # The sources hold `"a"` where `puts 1` can raise and `"a"?` elsewhere, so they differ by type and not only by object.
  describe "a local the body only tests" do
    it "is withheld where a source reads it narrowed" do
      expect(in_clause('v = h ? "a" : nil', "puts 1 if v", "v")).to eq(["Dynamic[top]"])
    end

    it "keeps its type under a test of another value" do
      expect(in_clause('v = h ? "a" : nil', "puts 1 if o", "v")).to eq(['"a"?'])
    end
  end

  describe "a constant a guard narrowed before the begin" do
    let(:environment) { Rigor::Environment.default }
    let(:string) { Rigor::Type::Combinator.nominal_of("String") }
    let(:before_guard) { Rigor::Type::Combinator.union(string, Rigor::Type::Combinator.constant_of(nil)) }
    let(:entry) do
      Rigor::Scope.empty(environment: environment).with_constant_narrowing("LIMIT", string, before_guard)
    end

    # The narrowing the clause reads when the body raises from the entry and from `source`.
    def at_clause(source)
      sources = Rigor::Inference::RaiseSources.collector(Prism.parse("1").value.statements, entry)
      sources.push(source)
      entry.at_raise_edge(sources).constant_narrowing("LIMIT")
    end

    # A guard: the two below hold the rule.
    it "stays narrowed past another test of it in the body" do
      expect(dumps(<<~RUBY)).to eq(["String"])
        LIMIT = ENV["LIMIT"]

        def m(s)
          return unless LIMIT
          begin
            puts 1 if LIMIT.is_a?(String)
            Integer(s)
          rescue ArgumentError
            Rigor.dump_type(LIMIT)
          end
        end
      RUBY
    end

    it "stays narrowed where a source narrowed it further under the same guard record" do
      narrower = Rigor::Type::Combinator.constant_of("a")
      expect(at_clause(entry.with_constant_narrowing("LIMIT", narrower, before_guard))).to equal(string)
    end

    it "is dropped where a source holds it under another guard's record" do
      rebound = entry.without_constant_narrowing("LIMIT")
      other = Rigor::Type::Combinator.constant_of("a")
      expect(at_clause(rebound.with_constant_narrowing("LIMIT", other, other))).to be_nil
      expect(at_clause(rebound)).to be_nil
    end
  end

  # Guards, except the shadowing block, which `Collector#silent?` decides: no rule under test changes these answers on
  # its own. "a name the body first binds" and "keeps its type under a test of another value", above, are two more.
  describe "a binding the body leaves alone" do
    it "keeps its type in the clause, the fallback and past them" do
      expect(in_clause('x = "k"', "y = 1", "x")).to eq(['"k"'])
      expect(in_fallback('x = "k"', "y = 1", "x")).to eq(['"k"'])
    end

    it "keeps its type where a block's own local of the name is written" do
      expect(in_clause("x = nil", "[1].each { |x| x = 2 }", "x")).to eq(["nil"])
    end

    it "keeps its type under an empty body" do
      expect(dumps(<<~RUBY)).to eq(['"k"'])
        x = "k"
        begin
        rescue ArgumentError
        end
        Rigor.dump_type(x)
      RUBY
    end
  end

  # `x = "s"` ran before the raise, so the clause's `x` is the String wherever the `begin` stands.
  it "answers the same for the clause as a statement, an operand, a return value and a method-level rescue" do
    clause = "begin; x = \"s\"; Integer(s); rescue ArgumentError; Rigor.dump_type(x); end"
    expect(dumps(<<~RUBY).uniq).to eq(["Dynamic[top]"])
      def statement(s)
        x = nil
        #{clause}
      end

      def operand(s)
        x = nil
        p([#{clause}])
      end

      def returned(s)
        x = nil
        return #{clause}
      end

      def method_level(s)
        x = nil
        x = "s"
        Integer(s)
      rescue ArgumentError
        Rigor.dump_type(x)
      end
    RUBY
  end

  it "types a rescue modifier in an operand position from its withheld entry" do
    expect(dumps(<<~RUBY)).to eq(["[Dynamic[Integer?] | Dynamic[top]]"])
      def m(s)
        x = nil
        y = [((x = "s"; Integer(s)) rescue x)]
        Rigor.dump_type(y)
      end
    RUBY
  end

  it "types a begin in an operand position from its clause's withheld entry" do
    expect(dumps(<<~RUBY)).to eq(["[Dynamic[Integer?] | Dynamic[top]]"])
      def m(s)
        x = nil
        y = [begin; x = "s"; Integer(s); rescue ArgumentError; x; end]
        Rigor.dump_type(y)
      end
    RUBY
  end

  # `o.r` holds the Integer when either clause runs; only an attribute write in the operand moves it.
  it "drops a narrowed attribute the body writes, in an operand position" do
    expect(dumps(<<~RUBY)).to eq(["Dynamic[top]", "Dynamic[top]"])
      class Holder
        attr_accessor :r

        def initialize(r) = @r = r
      end

      def clause(s, t)
        o = Holder.new(t ? "a" : nil)
        return unless o.r.is_a?(String)

        puts(begin; o.r = 2; Integer(s); rescue ArgumentError; Rigor.dump_type(o.r); end)
      end

      def fallback(s, t)
        o = Holder.new(t ? "a" : nil)
        return unless o.r.is_a?(String)

        puts(((o.r = 2; Integer(s)) rescue Rigor.dump_type(o.r)))
      end
    RUBY
  end

  it "enters each clause of a chain from the body's sources, not from an earlier clause" do
    expect(dumps(<<~RUBY)).to eq(["Dynamic[top]", '"k"', "Dynamic[top]", '"k"'])
      def m(s)
        x = nil
        k = "k"
        begin
          x = "s"
          Integer(s)
        rescue ArgumentError
          Rigor.dump_type(x)
          Rigor.dump_type(k)
          k = 1
        rescue TypeError
          Rigor.dump_type(x)
          Rigor.dump_type(k)
        end
      end
    RUBY
  end

  # Issue #2691's chain facts: Ruby reads nil in the clause. The truthiness one is a guard: a bare truthiness test
  # narrows no attribute read today.
  { "a truthiness" => "o.r", "an `is_a?`" => "o.r.is_a?(String)" }.each do |label, guard|
    it "drops #{label} chain fact the body writes" do
      source = <<~RUBY
        require "rigor/testing"
        class Holder
          attr_accessor :r
        end

        def m(s)
          o = Holder.new
          o.r = "a"
          return unless #{guard}
          begin
            o.r = nil
            Integer(s)
          rescue ArgumentError
            Rigor.dump_type(o.r)
          end
        end
      RUBY
      result = analyze(files: { "code.rb" => source },
                       sig: { "holder.rbs" => "class Holder\n  attr_accessor r: String?\nend\n" })
      expect(result.diagnostics.map(&:message)).to eq(["dump_type: String?"])
    end
  end

  # A reader of the index off the check path (`type-of`, the language server, parameter inference, sig-gen, the
  # scanners) keeps the clause's own bindings, because a withheld argument in an arm would reach a callee's inferred
  # parameter (#1837).
  describe "the entry a reader off the check path takes" do
    # The type of the last read of `name`, as `type-of` answers it.
    def type_of_last_read(source, node_class)
      program = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty(
        environment: Rigor::Environment.default
      ))
      read = nil
      Rigor::Source::NodeWalker.each(program) { |node| read = node if node.is_a?(node_class) }
      index[read].type_of(read).describe
    end

    # flip this when #3989 is fixed: Ruby reads "s", and `check` answers `Dynamic[top]`.
    it "reads a global the modifier's expression writes at its earlier value" do
      source = "def work(s) = Integer(s)\ndef m(s)\n  $g = nil\n  ($g = \"s\"; work(s)) rescue p($g)\nend\n"
      expect(type_of_last_read(source, Prism::GlobalVariableReadNode)).to eq("nil")
    end

    # flip this when #3989 is fixed: Ruby reads "s", and `check` answers `Dynamic[top]`.
    it "reads a local a returned begin writes at its earlier value" do
      source = <<~RUBY
        def work(s) = Integer(s)
        def m(s)
          x = nil
          return begin; x = "s"; work(s); rescue ArgumentError; p(x); end
        end
      RUBY
      expect(type_of_last_read(source, Prism::LocalVariableReadNode)).to eq("nil")
    end

    it "reports nothing on a callee that tests the parameter an arm passes a written local" do
      source = <<~RUBY
        class Subject
          def m(s)
            conn = 1
            begin
              conn = 2
              Integer(s)
            rescue ArgumentError
              use(conn)
            end
          end

          def use(v)
            w = v.nil? ? v : 3
            w.succ
          end
        end
      RUBY
      result = analyze(files: { "code.rb" => source }, config: { "parameter_inference" => true })
      expect(result.diagnostics.map(&:qualified_rule)).to eq([])
    end
  end

  it "hands parameter inference no literal shape the body has mutated" do
    source = <<~RUBY
      class Subject
        def first_of(xs)
          Rigor.dump_type(xs.first)
          xs.first.upcase
        end

        def m(s)
          xs = [1]
          begin
            xs.clear
            xs << "x"
            Integer(s)
          rescue ArgumentError
            first_of(xs)
          end
        end
      end
    RUBY
    result = analyze(files: { "code.rb" => %(require "rigor/testing"\n#{source}) },
                     config: { "parameter_inference" => true })
    expect(result.diagnostics.map(&:message)).to eq(["dump_type: Dynamic[Integer]"])
  end

  # No handler evaluates these headers' writes, so each is recorded as a raise source of its own.
  {
    "a singleton class body's expression" => "class << (x = s); self; end",
    "a singleton class body's bare write" => "class << x = s; self; end",
    "a singleton definition's receiver" => "def (x = s).foo = 1",
    "an immediate block's parameter default" => "[].each { |v = (x = s)| v }"
  }.each do |title, write|
    it "withholds a name written in #{title}" do
      expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
        def m(s)
          x = nil
          begin
            #{write}
            Integer(s)
          rescue ArgumentError
            Rigor.dump_type(x)
          end
        end
      RUBY
    end
  end
end
