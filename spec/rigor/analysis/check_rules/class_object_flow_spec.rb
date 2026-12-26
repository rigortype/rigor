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
          def pair2: (singleton(Integer), Integer) -> void
          def pairm: (singleton(Integer), Integer) -> void
                   | (singleton(Float), Integer) -> void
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
          def pair2(klass, int) = print(klass, " ", int, " ")
          def pairm(klass, int) = print(klass, " ", int, " ")
          def pair = [Integer, 1]
          def en = Errno::ENOENT
        end
      RUBY
    end

    # `[line, "got …"]` for each `call.argument-type-mismatch` of `program`, lines counted from the program's first.
    def reports(program, config: {})
      result = analyze(prelude + program, sig: { "q.rbs" => sig }, config: config)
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

      it "in a body that calls `binding` or one of the `eval` methods" do
        program = <<~RUBY
          def f(source)
            c = Q.new.nk
            %s
            Q.new.one(c)
          end
          f("c = Integer") # prints: Integer
        RUBY
        opaque = ["binding.local_variable_set(:c, Integer)", "eval(source)", "instance_eval(source)",
                  "String.class_eval(source)", "Kernel.module_eval(source)"]

        expect(opaque.map { |call| reports(format(program, call)) }).to eq([[]] * 5)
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

      it "in a body a bare `super` hands its locals on from" do
        expect(reports(<<~RUBY)).to eq([])
          class Base
            def run(c) = c == Integer || raise("bad")
          end
          class Sub < Base
            def run(c)
              c = Q.new.nk
              super
              Q.new.one(c)
            end
          end
          Sub.new.run(nil) # prints: Integer
        RUBY
      end

      it "for a choice that can be the tested variable itself" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            c = flag ? Integer : String
            Q.new.one(c == String ? Integer : c)
          end
          f(true); f(false) # prints: Integer Integer
        RUBY
      end

      it "for a local written from a `||` with the tested variable on one side" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            d = flag ? Integer : String
            return if d == String

            c = d || Float
            Q.new.one(c)
          end
          f(true); f(false) # prints: Integer
        RUBY
      end

      it "for a union of class objects and a `Dynamic` value" do
        expect(reports(<<~RUBY)).to eq([])
          def f(opts)
            c = opts[:k] || String
            Q.new.one(c) unless c == String
          end
          f({ k: Integer }); f({}) # prints: Integer
        RUBY
      end
    end

    # Judging the argument after a withheld one would report on values the same condition makes safe.
    describe "a withheld argument drops the whole call" do
      it "where the later value is correlated with the class object" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            c = flag ? Integer : String
            v = flag ? 1 : "s"
            Q.new.pair2(c, v) if c == Integer
            Q.new.pairm(c, v) if c == Integer
          end
          f(true); f(false) # prints: Integer 1 Integer 1
        RUBY
      end

      it "where the later value is `nil` only when the call is skipped" do
        expect(reports(<<~RUBY)).to eq([])
          def f(flag)
            c = flag ? Integer : String
            size = flag ? 4 : nil
            Q.new.pair2(c, size) if c == Integer
          end
          f(true); f(false) # prints: Integer 4
        RUBY
      end

      # Known limit: the `"x"` is wrong on every run that reaches the call, and goes unreported.
      it "also where the later value is wrong whatever the class object is (a known limit)" do
        expect(reports(<<~RUBY)).to eq([])
          def f
            c = Q.new.nk
            $stderr.puts c
            Q.new.pair2(c, "x")
          end
          f # prints: Integer x
        RUBY
      end

      it "reports the later value when the class object is accepted" do
        expect(reports(<<~RUBY)).to eq([[2, 'got "x"']])
          def f
            Q.new.pair2(Integer, "x")
          end
          f # prints: Integer x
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

      it "for an explicit `super`, which reads only what it names" do
        expect(reports(<<~RUBY)).to eq([[9, "got singleton(Numeric)"]])
          class Base
            def run(c) = c
          end
          class Sub < Base
            def run(c)
              c = Q.new.nk
              super(nil)
              super()
              Q.new.one(c)
            end
          end
          begin; Sub.new.run(nil); rescue ArgumentError; print "raised"; end # prints: raised
        RUBY
      end

      it "for a choice whose every result is written at the call" do
        expect(reports(<<~RUBY)).to eq([[2, "got singleton(Integer) | singleton(String)"]])
          def f(flag)
            Q.new.one(case flag when true then Integer else String end)
          end
          f(true); f(false) # prints: Integer String
        RUBY
      end

      it "for a local written from a choice between constants, whatever the condition reads" do
        expect(reports(<<~RUBY)).to eq([[3, "got singleton(Integer) | singleton(String)"]])
          def f(flag)
            c = if flag then Integer else String end
            Q.new.one(c)
          end
          f(true); f(false) # prints: Integer String
        RUBY
      end

      it "for a union with a `Dynamic` value on a direct flow" do
        expect(reports(<<~RUBY)).to eq([[3, "got Dynamic[top] | singleton(String)"]])
          def f(opts)
            c = opts[:k] || String
            Q.new.one(c)
          end
          f({ k: Integer }); f({}) # prints: Integer String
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

    describe "two names of one class are never a total refusal" do
      def sig
        <<~RBS
          class Q
            def rd: (singleton(Errno::EWOULDBLOCK)) -> void
            def js: (singleton(JSON::Ext::Generator::State)) -> void
            def pk: (singleton(OpenSSL::PKey::RSAError)) -> void
            def mx: (singleton(Thread::Mutex)) -> void
            def al: (singleton(Mutex)) -> void
            def waits: () -> singleton(IO::EAGAINWaitReadable)
            def state: () -> singleton(JSON::State)
            def dh: () -> singleton(OpenSSL::PKey::DHError)
            def lock: () -> singleton(Mutex)
            def thread_lock: () -> singleton(Thread::Mutex)
          end
        RBS
      end

      def libraries = { "libraries" => %w[openssl json] }

      def prelude
        <<~RUBY
          require "json"
          require "openssl"
          class Q
            def rd(klass) = print(klass, " ")
            def js(klass) = print(klass, " ")
            def pk(klass) = print(klass, " ")
            def mx(klass) = print(klass, " ")
            def al(klass) = print(klass, " ")
            def waits = IO::EAGAINWaitReadable
            def state = JSON::State
            def dh = OpenSSL::PKey::DHError
            def lock = Mutex
            def thread_lock = Thread::Mutex
          end
        RUBY
      end

      it "stays silent on the class itself under its other name, and below it" do
        expect(reports(<<~RUBY, config: libraries)).to eq([])
          def f
            a = Q.new.waits
            b = Q.new.state
            c = Q.new.dh
            d = Q.new.lock
            e = Q.new.thread_lock
            $stderr.puts a, b, c, d, e
            print((a <= Errno::EWOULDBLOCK), " ")
            Q.new.rd(a)
            Q.new.js(b)
            Q.new.pk(c)
            Q.new.mx(d)
            Q.new.al(e)
          end
          f # prints: true IO::EAGAINWaitReadable JSON::Ext::Generator::State OpenSSL::PKey::PKeyError Thread::Mutex Thread::Mutex
        RUBY
      end

      it "still reports a class that is really apart from a name of the listed ones" do
        program = <<~RUBY
          def f
            a = String
            $stderr.puts a
            Q.new.rd(a)
            Q.new.mx(a)
            Q.new.al(a)
            Q.new.js(a)
            Q.new.pk(a)
          end
          f # prints: String String String String String
        RUBY

        expect(reports(program, config: libraries).map(&:first)).to eq([4, 5, 6, 7, 8])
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
      result = Prism.parse(source)
      raise ArgumentError, "does not parse: #{source}" unless result.success?

      program = result.value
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

    it "takes a choice with no variable read in its result position, whatever its condition reads" do
      sources = ["one(x ? K : L)", "one(if x then K else L end)", "one(unless x then K end)",
                 "one(case x when y then K else L end)", "one(case x\nin Integer then K end)", "one(a.b || K)",
                 "one((x; K))", "one(begin; x; K; ensure; y; end)", "one(begin; K; rescue; L; end)",
                 "one((foo rescue K))", "one(/(?<a>x)/ =~ y)",
                 "one(f(x))", "one(c = K)", "one(h[:k] ||= K)", "one(x.k &&= K)", "one((c; K))",
                 "c = K\np c\none((c; K))"]
      sources = sources.map { |source| "x = y = 1\n#{source}" }

      expect(sources.reject { |source| direct?(source) }).to eq([])
    end

    it "refuses a choice with a variable read in its result position" do
      choices = ["x ? K : c", "x ? c : K", "if x then c end", "if x then K elsif y then c end", "unless x then c end",
                 "unless x then K else c end", "case x when 1 then c end", "case x when 1 then K else c end",
                 "case x\nin 1 then c end", "case x\nin 1 then K else c end", "c && K", "K && c", "c || K", "K || c",
                 "begin; c; end", "begin; K; rescue; c; end", "begin; K; rescue A; L; rescue B; c; end",
                 "begin; K; rescue; L; else; c; end", "(c rescue K)", "(K rescue c)", "(x; c)", "d = c", "h[:k] ||= c",
                 "c ||= K", "c &&= K", "c += 1", "@c ||= K", "@c &&= K", "@c += 1", "@@c ||= K", "@@c &&= K",
                 "@@c += 1", "$c ||= K", "$c &&= K", "$c += 1", "x ? K : (y ? L : @c)"]
      sources = choices.map { |choice| "c = x = y = K\none(#{choice})" }

      expect(sources.select { |source| direct?(source) }).to eq([])
    end

    it "refuses a written value with a variable read or a write in its result position" do
      values = ["d || L", "L || d", "x ? d : L", "case x when 1 then d end", "begin; d; end", "(x; d)",
                "x ? (e = K) : L", "x ? (h[1] = K) : L", "x ? (k.y = K) : L", "@k ||= K"]
      sources = values.map { |value| "d = x = K\nc = #{value}\none(c)\nnil" }

      expect(sources.select { |source| direct?(source) }).to eq([])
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

    it "refuses a local of a body that calls `binding` or an `eval` method, or holds a bare `super`" do
      sources = ["c = K\nbinding\none(c)", "c = K\neval(s)\none(c)", "c = K\no.instance_eval(s)\none(c)",
                 "c = K\nb.eval(s)\none(c)", "c = K\n[1].each { binding }\none(c)", "c = K\nprc.binding\none(c)",
                 "c = K\no.class_eval(s)\none(c)", "c = K\no.module_eval(s)\none(c)",
                 "def m\nc = K\nsuper\none(c)\nend", "def m\nc = K\nsuper { 1 }\none(c)\nend"]

      expect(sources.map { |source| direct?(source) }).to all(be(false))
    end

    it "counts each `def`, `class`, `module` and `class << x` body on its own, and a block with its body" do
      sources = ["c = K\np c\ndef m\nc = K\none(c)\nend", "def m\nc = K\none(c)\nend\ndef n\nc = K\np c\nbinding\nend",
                 "c = K\np c\nclass A\nc = K\none(c)\nend", "c = K\np c\nmodule A\nc = K\none(c)\nend",
                 "c = K\np c\nclass << self\nc = K\none(c)\nend", "class A\nc = K\ndef m(c) = p(c)\none(c)\nend",
                 "c = K\nclass A < one(c)\nc = L\np c\nend", "c = K\ndef (one(c)).m\nc = L\np c\nend",
                 "c = K\nclass << one(c)\nc = L\np c\nend", "c = K\ndef m(a = (c = L)) = a\none(c)",
                 "def m\nc = K\none(c)\nend\nbinding", "binding\ndef m\nc = K\none(c)\nend",
                 "def m\nc = K\nsuper(c = 1)\nend\ndef n\nc = K\none(c)\nend",
                 "[K].each { one(it) }\n[K].each { p _1 }"]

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

    it "counts a `Dynamic` member as one the parameter may take, beside a class object" do
      combinator = Rigor::Type::Combinator
      actual = combinator.union(combinator.untyped, combinator.singleton_of("String"))
      answers = [%w[Integer], []].map do |parameter_classes|
        described_class.partial_refusal?(actual, parameter_classes, Rigor::Environment.default)
      end

      expect(answers).to eq([true, false])
    end

    # A signature's own class names arrive rooted (`::Numeric`) on the multi-overload channel. A guard: the loader
    # strips the `::` wherever the proof asks it.
    it "reads a rooted class name as the class" do
      expect([partial?(%w[Integer], %w[::Numeric]), partial?(%w[String], %w[::Integer])]).to eq([true, false])
    end

    # An environment whose RBS declares the OpenSSL, JSON and `net/http` names, so that each can be proven apart.
    def with_libraries = Rigor::Environment.for_project(libraries: %w[openssl json net-http])

    it "proves nothing of two names Ruby binds to one class" do
      environment = with_libraries
      expect([partial?(%w[OpenSSL::PKey::DHError], %w[OpenSSL::PKey::RSAError], environment),
              partial?(%w[OpenSSL::PKey::ECError], %w[OpenSSL::PKey::DSAError], environment),
              partial?(%w[JSON::State], %w[JSON::Ext::Generator::State], environment)]).to all(be(true))
    end

    # rbs declares one of the two `Net` names as a class, so no proof reaches them today; the list names the pair.
    it "lists the two names of the HTTP client exception as one object" do
      expect(described_class.one_object?("Net::HTTPServerException", "Net::HTTPClientException")).to be(true)
    end

    it "proves nothing when an ancestor of one side may be one object with an ancestor of the other" do
      expect([partial?(%w[IO::EAGAINWaitReadable], %w[Errno::EWOULDBLOCK]),
              partial?(%w[Errno::EWOULDBLOCK], %w[IO::EAGAINWaitReadable])]).to all(be(true))
    end

    it "proves classes apart that share an ancestor, a listed one or an `Errno::` one" do
      expect([partial?(%w[IO::EAGAINWaitReadable], %w[IO::EAGAINWaitWritable]),
              partial?(%w[JSON::State], %w[OpenSSL::PKey::DHError], with_libraries)]).to all(be(false))
    end

    it "reads an RBS class alias as its target on both sides" do
      expect([partial?(%w[Mutex], %w[Thread::Mutex]), partial?(%w[Thread::Mutex], %w[Mutex])]).to all(be(true))
      expect([partial?(%w[Mutex], %w[String]), partial?(%w[String], %w[Mutex])]).to all(be(false))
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
