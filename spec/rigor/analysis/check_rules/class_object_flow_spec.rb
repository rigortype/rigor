# frozen_string_literal: true

require "spec_helper"

# Issue #4239 — `call.argument-type-mismatch` on an argument made only of class objects: reported wherever it is
# when no class a member can hold is one the parameter takes, and otherwise only on a direct flow.
#
# Each program under "the rule's output" is a whole Ruby program behind `prelude`, and its last line says what the
# Flake's Ruby (4.0.10) prints when it runs: `Q#one` prints the class it was given. A "silent" program never hands
# `one` a class other than `Integer`.
RSpec.describe Rigor::Analysis::CheckRules::ClassObjectFlow do
  describe "the rule's output", type: :runner do
    def sig
      <<~RBS
        class Q
          def one: (singleton(Integer)) -> void
          def two: (singleton(Integer)) -> void
                 | (singleton(Float)) -> void
          def opt: (singleton(Integer)?) -> void
          def err: (singleton(Errno::EAGAIN)) -> void
          def takes_int: (Integer) -> void
          def nk: () -> singleton(Numeric)
          def pair: () -> [singleton(Numeric), Integer]
          def en: () -> singleton(Errno::ENOENT)
        end
      RBS
    end

    def prelude
      <<~RUBY
        class Q
          def one(klass) = print(klass, " ")
          def two(klass) = print(klass, " ")
          def opt(klass) = print(klass, " ")
          def err(klass) = print(klass, " ")
          def takes_int(int) = print(int, " ")
          def nk = Integer
          def pair = [Integer, 1]
          def en = Errno::ENOENT
        end
      RUBY
    end

    # `[line, "got …"]` for each `call.argument-type-mismatch` of `program`, lines counted from the program's first.
    def reports(program)
      result = analyze(prelude + program, sig: { "q.rbs" => sig })
      rows = result.diagnostics.select { |diagnostic| diagnostic.rule == "call.argument-type-mismatch" }
      rows.map { |diagnostic| [diagnostic.line - prelude.count("\n"), diagnostic.message[/got .*\z/]] }
    end

    describe "a partial refusal on a value the flow has read is silent" do
      it "under a falsey `==` (the issue's `f5`)" do
        expect(reports(<<~RUBY)).to eq([])
          def f5(flag)
            c = flag ? Integer : String
            Q.new.one(c) unless c == String
          end
          f5(true); f5(false) # prints: Integer
        RUBY
      end

      it "under `!=`" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            c = flag ? Integer : String
            Q.new.one(c) if c != String
          end
          f(true); f(false) # prints: Integer
        RUBY
      end

      it "under a stored guard" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            c = flag ? Integer : String
            ok = c == Integer
            Q.new.one(c) if ok
          end
          f(true); f(false) # prints: Integer
        RUBY
      end

      it "under a membership test" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            c = flag ? Integer : String
            Q.new.one(c) if [Integer, Float].include?(c)
          end
          f(true); f(false) # prints: Integer
        RUBY
      end

      it "under a test of the class's name" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            c = flag ? Integer : String
            Q.new.one(c) if c.name == "Integer"
          end
          f(true); f(false) # prints: Integer
        RUBY
      end

      it "when another local holds the value too and is the one tested" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            d = c = flag ? Integer : String
            return unless d == Integer

            Q.new.one(c)
          end
          f(true); f(false) # prints: Integer
        RUBY
      end

      it "when the local is copied from another variable, which is the one tested" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            d = flag ? Integer : String
            c = d
            return unless d == Integer

            Q.new.one(c)
          end
          f(true); f(false) # prints: Integer
        RUBY
      end

      it "when the statement that writes the local is read as a value" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            d = begin
              c = flag ? Integer : String
            end
            return unless d == Integer

            Q.new.one(c)
          end
          f(true); f(false) # prints: Integer
        RUBY
      end

      it "after an operator write" do
        expect(reports(<<~RUBY)).to eq([])
          def f
            [Q.new.nk, nil].each do |c|
              c ||= Integer
              Q.new.one(c)
            end
          end
          f # prints: Integer Integer
        RUBY
      end

      it "for a multiple-assignment target" do
        expect(reports(<<~RUBY)).to eq([])
          def f
            c, _count = Q.new.pair
            Q.new.one(c)
          end
          f # prints: Integer
        RUBY
      end

      it "for a local written twice" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            c = Q.new.nk
            c = Integer if flag
            Q.new.one(c)
          end
          f(true); f(false) # prints: Integer Integer
        RUBY
      end

      it "for an instance variable" do
        expect(reports(<<~RUBY)).to eq([])
          class Holder
            def initialize(flag)
              @c = flag ? Integer : String
            end

            def run
              Q.new.one(@c) if @c == Integer
            end
          end
          Holder.new(true).run; Holder.new(false).run # prints: Integer
        RUBY
      end

      it "for a global variable" do
        expect(reports(<<~RUBY)).to eq([])
          $c = Q.new.nk
          Q.new.one($c) # prints: Integer
        RUBY
      end

      it "in a body that calls `binding`, `eval` or `instance_eval`" do
        program = <<~RUBY
          def f(source)
            c = Q.new.nk
            %s
            Q.new.one(c)
          end
          f("c = Integer") # prints: Integer
        RUBY
        opaque = ["binding.local_variable_set(:c, Integer)", "eval(source)", "instance_eval(source)"]

        expect(opaque.map { |call| reports(format(program, call)) }).to eq([[], [], []])
      end

      it "for two `Errno::` names, which can be one object" do
        expect(reports(<<~RUBY)).to eq([])
          def f
            e = Q.new.en
            Q.new.err(e) if e == Errno::EAGAIN
          end
          f # prints:
        RUBY
      end

      it "against an optional `singleton` parameter" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            c = flag ? Integer : String
            Q.new.opt(c) if c.name == "Integer"
          end
          f(true); f(false) # prints: Integer
        RUBY
      end

      it "on the multi-overload channel" do
        expect(reports(<<~RUBY)).to eq([])
          def f
            s = Q.new.nk
            Q.new.two(s) if s.name == "Integer"
          end
          f # prints: Integer
        RUBY
      end
    end

    describe "a partial refusal on a direct flow still reports" do
      it "for a local with one write and the argument as its only read" do
        expect(reports(<<~RUBY)).to eq([[3, "got singleton(Integer) | singleton(String)"]])
          def f(flag)
            c = flag ? Integer : String
            Q.new.one(c)
          end
          f(true); f(false) # prints: Integer String
        RUBY
      end

      it "for an argument that is not a variable read" do
        expected = [[2, "got singleton(Integer) | singleton(String)"], [3, "got singleton(Numeric)"]]

        expect(reports(<<~RUBY)).to eq(expected)
          def f(flag)
            Q.new.one(flag ? Integer : String)
            Q.new.one(Q.new.nk)
          end
          f(true); f(false) # prints: Integer Integer String Integer
        RUBY
      end

      it "on the multi-overload channel" do
        expect(reports(<<~RUBY)).to eq([[3, "got singleton(Numeric)"]])
          def f
            s = Q.new.nk
            Q.new.two(s)
          end
          f # prints: Integer
        RUBY
      end

      # Known limit: the condition is correlated with the value and reads no class object, as with instance unions.
      it "under a condition correlated with the value" do
        expect(reports(<<~RUBY)).to eq([[3, "got singleton(Integer) | singleton(String)"]])
          def f(flag)
            c = flag ? Integer : String
            Q.new.one(c) if flag
          end
          f(true); f(false) # prints: Integer
        RUBY
      end
    end

    describe "a total refusal reports whatever read the value" do
      it "for a class object the parameter's class is provably disjoint from" do
        expect(reports(<<~RUBY)).to eq([[2, "got singleton(String)"]])
          def f
            Q.new.one(String)
          end
          f # prints: String
        RUBY
      end

      it "for a union every member of which is provably disjoint" do
        expect(reports(<<~RUBY)).to eq([[4, "got singleton(String) | singleton(Symbol)"]])
          def f(flag)
            c = flag ? String : Symbol
            $stderr.puts c
            Q.new.one(c)
          end
          f(true); f(false) # prints: String Symbol
        RUBY
      end

      it "on the multi-overload channel" do
        expect(reports(<<~RUBY)).to eq([[4, "got singleton(String)"]])
          def f
            s = String
            $stderr.puts s
            Q.new.two(s)
          end
          f # prints: String
        RUBY
      end

      it "for a parameter that names no `singleton`" do
        expect(reports(<<~RUBY)).to eq([[4, "got singleton(Integer) | singleton(String)"]])
          def f(flag)
            c = flag ? Integer : String
            $stderr.puts c
            Q.new.takes_int(c)
          end
          f(true); f(false) # prints: Integer String
        RUBY
      end
    end

    describe "an argument that is not made of class objects reports as before" do
      it "for a literal, and for a union of instances under a stored guard" do
        expect(reports(<<~RUBY)).to eq([[2, 'got "s"'], [5, 'got "s" | 1']])
          def f(flag)
            Q.new.takes_int("s")
            x = flag ? 1 : "s"
            ok = x == 1
            Q.new.takes_int(x) if ok
          end
          f(true); f(false) # prints: s 1 s
        RUBY
      end

      it "for a union with a member that is not a class object, whatever read the value" do
        expect(reports(<<~RUBY)).to eq([[4, "got 1 | singleton(Numeric)"]])
          def f(flag)
            c = flag ? Q.new.nk : 1
            $stderr.puts c.inspect
            Q.new.one(c)
          end
          f(true); f(false) # prints: Integer 1
        RUBY
      end
    end
  end

  describe "#direct?" do
    # Whether the first argument of the program's first `one(...)` call is a direct flow.
    def direct?(source)
      program = Prism.parse(source).value
      described_class.new(program).direct?(first_one_call(program).arguments.arguments.first)
    end

    def first_one_call(node)
      return node if node.is_a?(Prism::CallNode) && node.name == :one

      node.compact_child_nodes.each do |child|
        found = first_one_call(child)
        return found if found
      end
      nil
    end

    it "takes an argument that is not a variable read" do
      expect(["one(K)", "one(a ? K : L)", "one(k.itself)", "one(c = K)", "one(self)"].map { |source| direct?(source) })
        .to all(be(true))
    end

    it "takes a local with one plain write and the argument as its only read" do
      sources = ["c = K\none(c)", "c = K\none((c))", "c = (K)\none(c)", "def m(c) = one(c)",
                 "[K].each { |c| one(c) }", "[K].each { one(it) }", "[K].each { one(_1) }"]

      expect(sources.map { |source| direct?(source) }).to all(be(true))
    end

    it "refuses a local with another read" do
      sources = ["c = K\np c\none(c)", "c = K\none(c)\none(c)", "c = K\none(c) if c", "c = K\n[1].each { c }\none(c)",
                 "c = K\n-> { c }\none(c)", "c = K\ndefined?(c)\none(c)", "c = K\ncase 1\nin ^c then 1\nend\none(c)",
                 "c = K\nf(c:)\none(c)", %(c = K\n"\#{c}"\none(c)), "[K].each { one(it) if it }",
                 "[K].each { |c| p c }\n[K].each { |c| one(c) }"]

      expect(sources.map { |source| direct?(source) }).to all(be(false))
    end

    it "refuses a local with a second write or a write that is not a plain statement" do
      sources = ["c = K\nc = L\none(c)", "c = K\nc ||= L\none(c)", "c ||= K\none(c)", "c &&= K\none(c)",
                 "c += K\none(c)", "c, d = K, L\none(c)", "for c in [K]\none(c)\nend", "k => c\none(c)",
                 "begin\nrescue => c\none(c)\nend", "d = c = K\none(c)", "f(c = K)\none(c)", "x = (c = K)\none(c)",
                 "x = begin\nc = K\nend\none(c)", "if (c = K)\none(c)\nend"]

      expect(sources.map { |source| direct?(source) }).to all(be(false))
    end

    it "refuses a write whose value is a variable read or another write" do
      sources = ["d = K\nc = d\none(c)", "d = K\nc = (d)\none(c)", "c = @k\none(c)", "c = @@k\none(c)",
                 "c = $k\none(c)",
                 "c = @k = K\none(c)", "c = D = K\none(c)", "c = k.x = K\none(c)", "c = h[1] = K\none(c)",
                 "c = @k ||= K\none(c)", "c = (d = K)\none(c)", "[K].each { c = it\none(c) }"]

      expect(sources.map { |source| direct?(source) }).to all(be(false))
    end

    it "refuses an instance, class or global variable" do
      expect(["@c = K\none(@c)", "@@c = K\none(@@c)", "$c = K\none($c)", "one((@c))"].map { |source| direct?(source) })
        .to all(be(false))
    end

    it "refuses a local of a body that calls `binding`, `eval` or `instance_eval`, in a block too" do
      sources = ["c = K\nbinding\none(c)", "c = K\neval(s)\none(c)", "c = K\no.instance_eval(s)\none(c)",
                 "c = K\nb.eval(s)\none(c)", "c = K\n[1].each { binding }\none(c)", "c = K\nprc.binding\none(c)"]

      expect(sources.map { |source| direct?(source) }).to all(be(false))
    end

    it "counts each `def`, `class`, `module` and `class << x` body on its own, and a block with its body" do
      sources = ["c = K\np c\ndef m\nc = K\none(c)\nend", "def m\nc = K\none(c)\nend\ndef n\nc = K\np c\nbinding\nend",
                 "c = K\np c\nclass A\nc = K\none(c)\nend", "c = K\np c\nmodule A\nc = K\none(c)\nend",
                 "c = K\np c\nclass << self\nc = K\none(c)\nend", "class A\nc = K\ndef m(c) = p(c)\none(c)\nend",
                 "c = K\nclass A < one(c)\nc = L\np c\nend", "c = K\ndef (one(c)).m\nc = L\np c\nend",
                 "c = K\nclass << one(c)\nc = L\np c\nend", "c = K\ndef m(a = (c = L)) = a\none(c)"]

      expect(sources.map { |source| direct?(source) }).to all(be(true))
    end

    it "answers for a file it was given none of" do
      program = Prism.parse("c = K\none(c)\none(K)").value
      calls = program.statements.body.grep(Prism::CallNode)

      expect(calls.map { |call| described_class.new(nil).direct?(call.arguments.arguments.first) }).to eq([false, true])
    end
  end

  describe ".partial_refusal?" do
    def partial?(members, parameter_classes, environment = Rigor::Environment.default)
      actual = Rigor::Type::Combinator.union(*members.map { |name| Rigor::Type::Combinator.singleton_of(name) })
      described_class.partial_refusal?(actual, parameter_classes, environment)
    end

    it "is true when some member is not provably disjoint from some class the parameter names" do
      expect([partial?(%w[Integer String], %w[Integer]), partial?(%w[Numeric], %w[Integer]),
              partial?(%w[Integer], %w[Numeric]), partial?(%w[String Symbol], %w[Float Symbol]),
              partial?(%w[String], %w[Integer Object])]).to all(be(true))
    end

    it "is false when every member is provably disjoint from every class, or the parameter names none" do
      expect([partial?(%w[String Symbol], %w[Integer]), partial?(%w[String], %w[Integer Float]),
              partial?(%w[Integer String], [])]).to all(be(false))
    end

    it "proves nothing of a module, a class outside core and the stdlib, or a class whose RBS chain is not Ruby's" do
      expect([partial?(%w[String], %w[Comparable]), partial?(%w[Kernel], %w[Integer]),
              partial?(%w[NoSuchClass], %w[Integer]), partial?(%w[String], %w[NoSuchClass]),
              partial?(%w[Random::Base], %w[Random]), partial?(%w[Tempfile], %w[Integer])]).to all(be(true))
    end

    it "proves nothing of two `Errno::` names, and proves an `Errno::` name disjoint from another class" do
      expect([partial?(%w[Errno::ENOENT], %w[Errno::EAGAIN]), partial?(%w[Errno::ENOENT], %w[Integer])])
        .to eq([true, false])
    end

    it "proves nothing without an environment" do
      expect(partial?(%w[String], %w[Integer], nil)).to be(true)
    end

    it "is false for an argument with a member that is not a class object" do
      combinator = Rigor::Type::Combinator
      mixed = [combinator.union(combinator.singleton_of("Integer"), combinator.constant_of(nil)),
               combinator.nominal_of("Integer"), combinator.untyped]

      expect(mixed.map { |actual| described_class.partial_refusal?(actual, %w[Integer], Rigor::Environment.default) })
        .to all(be(false))
    end
  end
end
