# frozen_string_literal: true

require "spec_helper"
require "json"
require_relative "../../../support/ruby_run"

# Issue #4239 — each program below is read twice. The engine's side is its diagnostics and the type of every
# `dump_type`. Ruby's side is the same file, run in four worlds (`flag` true in worlds 0 and 2; `Q`'s readers
# return a different class object in each): it says whether a call into `Q` was ever handed a class object its
# parameter refuses, and it checks that every class object a `dump_type` is handed is one the engine's type for
# that line still holds, reading `singleton(C)` as "C or below". So a guard that narrowed where Ruby does not
# agree fails on Ruby's answer, not on a pinned string.
module ClassObjectGuardPrograms
  HEADER = %(require "rigor/testing"\ninclude Rigor::Testing\n)
  CONFIG = { "bundler" => { "auto_detect" => false }, "rbs_collection" => { "auto_detect" => false } }.freeze
  SIG = { "q.rbs" => <<~RBS }.freeze
    class Q
      def one: (singleton(Integer)) -> void
      def two: (singleton(Integer) | singleton(Float)) -> void
      def q: (singleton(Integer)) -> void | (singleton(Float)) -> void
      def p: (singleton(P1)) -> void | (singleton(Random)) -> void
      def nk: () -> singleton(Numeric)
      def nks: () -> (singleton(Numeric) | singleton(Random::Base))
      def maybe: () -> singleton(Q)?
      def err: () -> singleton(Errno::EAGAIN)
      def rb: () -> (singleton(Random::Base) | singleton(String))
      def cmp: () -> singleton(Comparable)
      def rver: () -> (singleton(RVer) | singleton(String))
      def num: () -> Numeric
      def self.make: () -> Q
    end
    class P1
    end
    class RVer
      extend Comparable
    end
  RBS

  # A type the witness can hold a class object against: class objects, `nil` and `bot` only.
  CLASS_OBJECT_TYPE = /\A(?:singleton\([\w:]+\)\??|nil|bot)(?: \| (?:singleton\([\w:]+\)\??|nil|bot))*\z/

  # Loaded before the program under Ruby only. `Q` refuses a class object its declared parameter does not hold;
  # `dump_type` records what it is handed; the exit hook runs `run` once per world.
  WITNESS = <<~'RUBY'
    require "json"
    $LOADED_FEATURES << "rigor/testing.rb"
    DUMPS = []
    $world = 0
    module Rigor
      module Testing
        def dump_type(value)
          DUMPS << [caller_locations(1, 1).first.lineno, value]
          value
        end
      end
    end
    class Refused < StandardError; end
    class RVer
      extend Comparable
      def self.<=>(_other) = 0
    end
    class Q
      def self.make = new
      def world(*values) = values.fetch($world)
      def accept(value, *classes)
        raise Refused, value.inspect unless classes.any? { |c| value.is_a?(Module) && (value <= c) == true }
      end
      def one(value) = accept(value, Integer)
      def two(value) = accept(value, Integer, Float)
      def q(value) = accept(value, Integer, Float)
      def p(value) = accept(value, ::P1, Random)
      def project = defined?(::P1) ? ::P1 : Integer
      def nk = world(Integer, Numeric, Float, project)
      def nks = world(project, Random::Base, Random, Numeric)
      def maybe = world(Q, nil, nil, Q)
      def err = Errno::EAGAIN
      def rb = world(Random, Random::Base, String, Random)
      def cmp = world(Comparable, Integer, defined?(::Mixin) ? ::Mixin : String, Float)
      def rver = world(RVer, String, RVer, String)
      def num = world(1, 1.5, 2r, 3)
    end
    def admits?(type, value)
      type.split(" | ").any? do |member|
        next true if member.end_with?("?") && value.nil?

        case member.delete_suffix("?")
        when "nil" then value.nil?
        when "bot" then false
        when /\Asingleton\((.+)\)\z/ then value.is_a?(Module) && (value <= Object.const_get($1)) == true
        end
      end
    end
    at_exit do
      next if $!

      types = JSON.parse(WITNESS_TYPES)
      outcomes = Array.new(4) do |world|
        $world = world
        send(:run, world.even?)
        "ok"
      rescue Refused
        "refused"
      rescue StandardError => e
        e.class.name
      end
      unheld = DUMPS.select { |line, value| types.key?(line.to_s) && !admits?(types[line.to_s], value) }
      puts JSON.generate("outcomes" => outcomes, "reached" => DUMPS.map(&:first).uniq.sort,
                         "unheld" => unheld.map { |line, value| [line, value.inspect] })
    end
  RUBY

  Answer = Struct.new(:reports, :dumps, :outcomes, :reached, :unheld)
end

RSpec.describe Rigor::Inference::Narrowing::ClassObjectGuardSite, type: :runner do
  # The engine's reports and `dump_type` types for `program`, with Ruby's four runs of the same file.
  def answer(program)
    source = "#{ClassObjectGuardPrograms::HEADER}#{program}"
    diagnostics = analyze(source, sig: ClassObjectGuardPrograms::SIG, config: ClassObjectGuardPrograms::CONFIG)
                  .diagnostics
    dumps, reports = diagnostics.partition { |diagnostic| diagnostic.qualified_rule == "dump.type" }
    dumps = dumps.sort_by(&:line).to_h { |dump| [dump.line, dump.message.delete_prefix("dump_type: ")] }
    ruby = witness(source, dumps.select { |_, type| type.match?(ClassObjectGuardPrograms::CLASS_OBJECT_TYPE) })
    ClassObjectGuardPrograms::Answer.new(
      reports.map { |diagnostic| "#{diagnostic.qualified_rule}: #{diagnostic.message}" }, dumps.values,
      ruby.fetch("outcomes"), ruby.fetch("reached").size, ruby.fetch("unheld")
    )
  end

  def witness(source, types)
    prelude = "WITNESS_TYPES = #{JSON.generate(types).inspect}\n#{ClassObjectGuardPrograms::WITNESS}"
    JSON.parse(RubyRun.stdout(source, prelude: prelude).lines.last)
  end

  def edges_of(guard, setup: "c = flag ? Integer : String", name: "c")
    answer(<<~RUBY)
      def run(flag)
        #{setup}
        if #{guard}
          dump_type(#{name})
        else
          dump_type(#{name})
        end
      end
    RUBY
  end

  def mismatch(got)
    "call.argument-type-mismatch: argument type mismatch at `one' on Q: expected singleton(Integer), got #{got}"
  end

  def unchanged = ["singleton(Integer) | singleton(String)", "singleton(Integer) | singleton(String)"]

  def guarded_call(statement, setup: "c = flag ? Integer : String")
    answer(<<~RUBY)
      def run(flag)
        q = Q.new
        #{setup}
        #{statement}
      end
    RUBY
  end

  describe "a guard that makes the call safe" do
    # Ruby: each of these runs clean in all four worlds.
    {
      "the issue's f1, an early return on `==`" => "return unless c == Integer\n  q.one(c)",
      "the issue's f2, `equal?`" => "q.one(c) if c.equal?(Integer)",
      "the issue's f3, `<=`" => "q.one(c) if c <= Integer",
      "the constant on the left of `==`" => "q.one(c) if Integer == c",
      "`eql?`" => "q.one(c) if c.eql?(Integer)",
      "the constant on the left of `>=`" => "q.one(c) if Integer >= c",
      "`!=` under `unless`" => "q.one(c) unless c != Integer",
      "a negated `!=`" => "q.one(c) if !(c != Integer)",
      "a ternary" => "c == Integer ? q.one(c) : nil",
      "a subject-less case" => "case\n  when c == Integer then q.one(c)\n  end"
    }.each do |label, statement|
      it "reports nothing for #{label}" do
        result = guarded_call(statement)

        expect(result.reports).to eq([])
        expect(result.outcomes).to eq(%w[ok ok ok ok])
      end
    end

    it "joins the edges of `c.equal?(Integer) || c.equal?(Float)` into a two-class parameter" do
      result = guarded_call("q.two(c) if c.equal?(Integer) || c.equal?(Float)",
                            setup: "c = flag ? Integer : (q.maybe ? Float : String)")

      expect(result.reports).to eq([])
      expect(result.outcomes).to eq(%w[ok ok ok ok])
    end

    it "narrows one upper bound to the class below it that `<=` names" do
      result = guarded_call("q.one(s) if s <= Integer", setup: "s = q.nk")

      expect(result.reports).to eq([])
      expect(result.outcomes).to eq(%w[ok ok ok ok])
    end

    it "reads a guard no member can pass as a branch that does not run" do
      result = guarded_call("q.one(c) if c == Integer", setup: "c = flag ? String : Symbol")

      # Ruby: the call never runs. Nothing is reported, the call and the branch included.
      expect(result.reports).to eq([])
      expect(result.outcomes).to eq(%w[ok ok ok ok])
    end

    it "takes nil off a nilable class object on the truthy edge of `==`" do
      result = answer(<<~RUBY)
        def run(flag)
          k = Q.new.maybe
          k.make if k == Q
        end
      RUBY

      # Ruby: `nil == Q` is false, so `make` is never sent to nil.
      expect(result.reports).to eq([])
      expect(result.outcomes).to eq(%w[ok ok ok ok])
    end
  end

  describe "a guard that does not make the call safe" do
    it "still reports the unguarded call" do
      result = guarded_call("q.one(c)")

      # Ruby: refused in the worlds where `flag` is false.
      expect(result.reports).to eq([mismatch("singleton(Integer) | singleton(String)")])
      expect(result.outcomes).to eq(%w[ok refused ok refused])
    end

    it "reports the one class the guard leaves when it is the wrong one" do
      result = guarded_call("q.one(c) if c == String")

      expect(result.reports).to eq([mismatch("singleton(String)")])
      expect(result.outcomes).to eq(%w[ok refused ok refused])
    end

    it "reports what the falsey edge of `<=` leaves" do
      result = guarded_call("q.one(c) unless c <= Numeric")

      expect(result.reports).to eq([mismatch("singleton(String)")])
      expect(result.outcomes).to eq(%w[ok refused ok refused])
    end

    it "reports an upper bound that `>=` does not lower" do
      result = guarded_call("q.one(s) if s >= Integer", setup: "s = q.nk")

      # Ruby: refused in world 1, where `nk` answers Numeric.
      expect(result.reports).to eq([mismatch("singleton(Numeric)")])
      expect(result.outcomes).to eq(%w[ok refused ok ok])
    end
  end

  describe "the two edges" do
    {
      "c == Integer" => ["singleton(Integer)", "singleton(Integer) | singleton(String)"],
      "c != Integer" => ["singleton(Integer) | singleton(String)", "singleton(Integer)"],
      "c <= Numeric" => ["singleton(Integer)", "singleton(String)"],
      "c < Integer" => ["singleton(Integer)", "singleton(Integer) | singleton(String)"],
      "Numeric > c" => ["singleton(Integer)", "singleton(String)"],
      "c >= Integer" => ["singleton(Integer)", "singleton(Integer) | singleton(String)"],
      "c > Integer" => ["bot", "singleton(Integer) | singleton(String)"],
      "Integer < c" => ["bot", "singleton(Integer) | singleton(String)"],
      "c <= Comparable" => ["singleton(Integer) | singleton(String)", "bot"],
      "c == Comparable" => ["bot", "singleton(Integer) | singleton(String)"]
    }.each do |guard, types|
      it "reads `#{guard}` on a union of two class objects" do
        result = edges_of(guard)

        expect(result.dumps).to eq(types)
        expect(result.unheld).to eq([])
        expect(result.reports).to eq([])
      end
    end

    {
      "s <= Integer" => ["singleton(Integer)", "singleton(Numeric)"],
      "s == Integer" => ["singleton(Integer)", "singleton(Numeric)"],
      "s == Numeric" => ["singleton(Numeric)", "singleton(Numeric)"],
      "s >= Integer" => ["singleton(Numeric)", "singleton(Numeric)"],
      "s == String" => ["bot", "singleton(Numeric)"]
    }.each do |guard, types|
      it "reads `#{guard}` on one upper bound" do
        result = edges_of(guard, setup: "s = Q.new.nk", name: "s")

        expect(result.dumps).to eq(types)
        expect(result.unheld).to eq([])
        # Ruby reaches both edges across the four worlds, apart from the edge no class object can take.
        expect(result.reached).to eq(types.include?("bot") ? 1 : 2)
      end
    end

    it "keeps the member that is the constant on the falsey edge of `==`" do
      result = edges_of("k == Numeric", setup: "k = Q.new.num.class", name: "k")

      # Ruby: `1.class == Numeric` is false, and every world takes the else arm with Integer, Float or Rational.
      expect(result.dumps).to eq(["singleton(Numeric)", "singleton(Numeric)"])
      expect(result.unheld).to eq([])
      expect(result.reached).to eq(1)
    end

    it "does not read an `if` / `elsif` chain of `==` tests as exhaustive" do
      result = answer(<<~RUBY)
        def run(flag)
          k = Q.new.num.class
          label = if k == Numeric then "n" elsif k == Integer then "i" end
          dump_type(label)
          label.nil? ? "other" : label
        end
      RUBY

      # Ruby: `label` is nil for 1.5 and 2r, so the nil test is live.
      expect(result.dumps).to eq(['"i" | "n" | nil'])
      expect(result.reports).to eq([])
    end

    it "drops nil on the truthy edge of the identity guards and keeps it on the falsey edge" do
      %w[k==Q Q==k k.equal?(Q) k.eql?(Q)].each do |guard|
        result = edges_of(guard, setup: "k = Q.new.maybe", name: "k")

        expect(result.dumps).to eq(["singleton(Q)", "singleton(Q)?"])
        expect(result.unheld).to eq([])
      end
    end
  end

  describe "a comparison that is left alone" do
    it "leaves a class with its own singleton `==` alone when it is the receiver" do
      result = answer(<<~RUBY)
        class Own
          def self.==(other) = true
        end

        def run(flag)
          c = flag ? Own : String
          if c == Integer
            dump_type(c)
          else
            dump_type(c)
          end
        end
      RUBY

      # Ruby: `Own == Integer` is true, so the then arm holds Own.
      expect(result.dumps).to eq(["singleton(Own) | singleton(String)", "singleton(Own) | singleton(String)"])
      expect(result.unheld).to eq([])
    end

    it "leaves `!=` alone on a class with its own singleton `==`, and still reads `<=`" do
      result = answer(<<~RUBY)
        class Own
          def self.==(other) = true
        end

        def run(flag)
          c = flag ? Own : String
          if c != Integer
            dump_type(c)
          else
            dump_type(c)
          end
          if c <= Integer
            dump_type(c)
          end
        end
      RUBY

      # Ruby: `Own != Integer` is false, as `!=` answers through `Own.==`; `Own <= Integer` is nil.
      expect(result.dumps).to eq(["singleton(Own) | singleton(String)", "singleton(Own) | singleton(String)",
                                  "singleton(Own)"])
      expect(result.unheld).to eq([])
    end

    it "leaves a class that extends Comparable alone under `==` and `<`, and narrows it under `equal?`" do
      result = answer(<<~RUBY)
        class Ver
          extend Comparable
          def self.<=>(other) = 0
        end

        def run(flag)
          c = flag ? Ver : String
          if c == Integer
            dump_type(c)
          end
          if c < Integer
            dump_type(c)
          end
          if c.equal?(Integer)
            dump_type(c)
          end
        end
      RUBY

      # Ruby: `Ver == Integer` is true and `Ver < Integer` is false, both answered by Comparable through `<=>`;
      # `Ver.equal?(Integer)` is false.
      expect(result.dumps).to eq(["singleton(String) | singleton(Ver)", "singleton(String) | singleton(Ver)",
                                  "singleton(Integer)"])
      expect(result.unheld).to eq([])
    end

    it "leaves a class whose signature alone extends Comparable alone" do
      result = edges_of("r == Integer", setup: "r = Q.new.rver", name: "r")

      # Ruby: `RVer == Integer` is true.
      expect(result.dumps).to eq(["singleton(RVer) | singleton(String)", "singleton(RVer) | singleton(String)"])
      expect(result.unheld).to eq([])
    end

    it "asks the receiver's side only: a class with its own `==` as the argument still narrows" do
      result = answer(<<~RUBY)
        class Own
          def self.==(other) = true
        end

        def run(flag)
          c = flag ? Integer : String
          if Own == c
            dump_type(c)
          end
          if c == Own
            dump_type(c)
          end
        end
      RUBY

      # Ruby: `Own == Integer` is true, so the first arm holds Integer or String; `Integer == Own` is false.
      expect(result.dumps).to eq(["singleton(Integer) | singleton(String)", "singleton(Own)"])
      expect(result.unheld).to eq([])
    end

    it "leaves a constant that aliases a class alone" do
      result = answer(<<~RUBY)
        IntAlias = Integer

        def run(flag)
          c = flag ? Integer : String
          if c == IntAlias
            dump_type(c)
          else
            dump_type(c)
          end
        end
      RUBY

      expect(result.dumps).to eq(unchanged)
    end

    it "leaves a constant that holds a computed class object alone" do
      result = answer(<<~RUBY)
        NUM = Q.new.nk

        def run(flag)
          c = Integer
          if c == NUM
            dump_type(c)
            Q.new.one(c)
          end
        end
      RUBY

      # Ruby: `NUM` is Integer in world 0, so the then arm runs with Integer; `singleton(Numeric)` is its type.
      expect(result.dumps).to eq(["singleton(Integer)"])
      expect(result.unheld).to eq([])
      expect(result.reports).to eq([])
      expect(result.outcomes).to eq(%w[ok ok ok ok])
    end

    it "leaves a value constant alone" do
      result = answer(<<~RUBY)
        LIMIT = 3

        def run(flag)
          c = flag ? Integer : String
          if c == LIMIT
            dump_type(c)
          else
            dump_type(c)
          end
        end
      RUBY

      expect(result.dumps).to eq(unchanged)
    end

    it "does not call two Errno names apart" do
      result = edges_of("e == Errno::EWOULDBLOCK", setup: "e = Q.new.err", name: "e")

      # Ruby: `Errno::EAGAIN == Errno::EWOULDBLOCK` is true on Linux and macOS, so the then arm runs.
      expect(result.dumps).to eq(["singleton(Errno::EWOULDBLOCK)", "singleton(Errno::EAGAIN)"])
      expect(result.unheld).to eq([])
      expect(result.reached).to eq(Errno::EAGAIN.equal?(Errno::EWOULDBLOCK) ? 1 : 2)
    end

    it "does not empty a branch on two Errno names" do
      result = guarded_call("e == Errno::EWOULDBLOCK ? e.name.size : nil", setup: "e = q.err")

      expect(result.reports).to eq([])
    end

    it "does not call Random::Base apart from Random" do
      result = edges_of("m <= Random", setup: "m = Q.new.rb", name: "m")

      # Ruby: `Random <= Random` is true in worlds 0 and 3, and the value is typed `singleton(Random::Base)`.
      expect(result.dumps).to eq(["singleton(Random::Base) | singleton(String)",
                                  "singleton(Random::Base) | singleton(String)"])
      expect(result.unheld).to eq([])
      expect(result.reached).to eq(2)
    end

    it "reads `== Random` as the class it names" do
      result = edges_of("m == Random", setup: "m = Q.new.rb", name: "m")

      expect(result.dumps).to eq(["singleton(Random)", "singleton(Random::Base) | singleton(String)"])
      expect(result.unheld).to eq([])
    end

    it "reads the superclass a class's source declares and its signature omits" do
      result = answer(<<~RUBY)
        class P1 < Numeric
        end

        def run(flag)
          s = Q.new.nk
          if s <= P1
            dump_type(s)
          else
            dump_type(s)
          end
        end
      RUBY

      # Ruby: `nk` answers P1 in world 3, and `P1 <= P1` is true. RBS alone reads P1 and Numeric as unrelated.
      expect(result.dumps).to eq(["singleton(P1)", "singleton(Numeric)"])
      expect(result.unheld).to eq([])
      expect(result.reached).to eq(2)
    end

    it "keeps a multi-overload call quiet where one source reads the classes as unrelated" do
      result = answer(<<~RUBY)
        class P1 < Numeric
        end

        def run(flag)
          q = Q.new
          q.p(q.nks) if flag
          m = q.nks
          if m <= P1
            dump_type(m)
            q.p(m)
          end
        end
      RUBY

      # Ruby: `nks` answers P1 in world 0 and Random in world 2, the two where `flag` is true, and `q.p` takes
      # both; `m <= P1` is true in world 0 only.
      expect(result.dumps).to eq(["singleton(P1) | singleton(Random::Base)"])
      expect(result.unheld).to eq([])
      expect(result.reports).to eq([])
      expect(result.outcomes).to eq(%w[ok ok ok ok])
    end

    it "reads only `is it` and `below it` against a module" do
      result = answer(<<~RUBY)
        module Mixin
          include Comparable
        end

        class Mixed
          include Mixin
        end

        def run(flag)
          t = flag ? Mixed : String
          if t <= Mixin
            dump_type(t)
          else
            dump_type(t)
          end
          c = Q.new.cmp
          if c <= Mixin
            dump_type(c)
          end
        end
      RUBY

      # Ruby: `Mixed <= Mixin` is true and `String <= Mixin` is nil; `cmp` answers Mixin in world 2. A class
      # below the module leaves the falsey edge; the member above it (`Comparable`) is not lowered to the module.
      expect(result.dumps).to eq(["singleton(Mixed) | singleton(String)", "singleton(String)",
                                  "singleton(Comparable)"])
      expect(result.unheld).to eq([])
    end

    it "leaves safe navigation alone" do
      expect(edges_of("c&.==(Integer)").dumps).to eq(unchanged)
    end

    it "leaves an instance variable alone" do
      result = edges_of("@c == Integer", setup: "@c = flag ? Integer : String", name: "@c")

      expect(result.dumps).to eq(unchanged)
    end

    it "leaves a value with a member that is not a class object alone" do
      result = edges_of("c == Integer", setup: "c = flag ? Integer : 1")

      expect(result.dumps).to eq(["1 | singleton(Integer)", "1 | singleton(Integer)"])
    end

    it "leaves an ordering guard over a nilable class object alone" do
      result = edges_of("k <= Q", setup: "k = Q.new.maybe", name: "k")

      expect(result.dumps).to eq(["singleton(Q)?", "singleton(Q)?"])
      expect(result.reports).to eq(["call.possible-nil-receiver: possible nil receiver: `<=' is undefined on NilClass"])
    end

    # A guard, not an example of the fix: the multi-overload channel defers a union argument today, and this
    # change must not start reporting it. Ruby: the call runs with Integer only.
    it "keeps a union argument to a multi-overload parameter quiet under a correlated condition" do
      result = guarded_call("q.q(c) if flag")

      expect(result.reports).to eq([])
      expect(result.outcomes).to eq(%w[ok ok ok ok])
    end
  end

  describe ".edges" do
    let(:scope) do
      type = Rigor::Type::Combinator.union(Rigor::Type::Combinator.singleton_of("Integer"),
                                           Rigor::Type::Combinator.singleton_of("String"))
      Rigor::Scope.empty.with_local(:c, type)
    end

    # `c` and `d` parse as local variable reads; the scope binds `c` only.
    def call(source) = Prism.parse(source, scopes: [%i[c d]]).value.statements.body.first

    it "answers the local and its two edges, the receiver being either operand" do
      integer = Rigor::Type::Combinator.singleton_of("Integer")

      expect(described_class.edges(call("c == Integer"), scope)).to eq([:c, [integer, scope.local(:c)]])
      expect(described_class.edges(call("Integer == c"), scope)).to eq([:c, [integer, scope.local(:c)]])
    end

    it "swaps the edges of `!=`" do
      integer = Rigor::Type::Combinator.singleton_of("Integer")

      expect(described_class.edges(call("c != Integer"), scope)).to eq([:c, [scope.local(:c), integer]])
    end

    {
      "a call with a block" => "c.==(Integer) { 1 }",
      "a call with two arguments" => "c.equal?(Integer, 1)",
      "a call with no argument" => "c.eql?",
      "a selector outside the eight" => "c === Integer",
      "two constants" => "String == Integer",
      "two locals" => "c == c",
      "a local the scope does not bind" => "d == Integer",
      "a constant no class is named by" => "c == NoSuchConstant"
    }.each do |label, source|
      it "answers nil for #{label}" do
        expect(described_class.edges(call(source), scope)).to be_nil
      end
    end
  end

  describe "the bot edge" do
    it "is recorded as a class or module object for the readers of a guard that left its receiver bot" do
      type = Rigor::Type::Combinator.union(Rigor::Type::Combinator.singleton_of("String"),
                                           Rigor::Type::Combinator.singleton_of("Symbol"))
      scope = Rigor::Scope.empty.with_local(:c, type)
      node = Prism.parse("c == Integer", scopes: [[:c]]).value.statements.body.first

      truthy, falsey = Rigor::Inference::Narrowing.predicate_scopes(node, scope)

      expect(truthy.local(:c)).to eq(Rigor::Type::Combinator.bot)
      expect(truthy.bot_guard_classes_for(:local, :c)).to eq(["Module"])
      expect(falsey.bot_guard_classes_for(:local, :c)).to be_nil
    end
  end
end
