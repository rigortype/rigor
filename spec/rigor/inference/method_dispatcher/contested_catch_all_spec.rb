# frozen_string_literal: true

require "spec_helper"

# Issue #3749 — a supertype argument that an earlier overload partly takes reached a later catch-all overload alone.
# `(Integer) | (Float) | (Object)` at a `Numeric` bound the block to `(Object)`'s `Symbol` and reported
# `undefined method 'even?' for Symbol` at error level, though an `Integer` value takes `(Integer)`. The catch-all is
# contested when an overload declared before it overlaps the argument; the reached overloads join.
RSpec.describe "A catch-all overload a supertype argument shares with earlier ones (#3749)", type: :runner do
  let(:sig) do
    { "arm.rbs" => <<~RBS }
      class NumArm
        def m: (Integer) { (Integer) -> void } -> :r0
             | (Float) { (Float) -> void } -> :r1
             | (Object) { (Symbol) -> void } -> :r2
      end

      class UArm
        def m: (Integer) { (Integer) -> void } -> :r0
             | (untyped) { (String) -> void } -> :r2
      end

      class LateArm
        def m: (Object) -> :obj
             | (Integer) -> :int
      end

      class LateArm2
        def m: (Integer) -> :int
             | (Object) -> :obj
             | (Float) -> :flt
      end

      class LateUntyped
        def m: (Integer) -> :int
             | (untyped) -> :any
             | (Float) -> :flt
      end

      class LateBlock
        def b: (Integer) { (Integer) -> void } -> void
             | (Object) { (Integer) -> void } -> void
             | (Float) { (String) -> void } -> void
      end

      class TakesAll
        def m: (Numeric) -> :n
             | (Object) -> :o
      end

      class LooseEarly
        def m: (Integer, untyped) -> :a
             | (Object, Object) -> :b
      end

      class BlockEarly
        def m: (Integer) { (Integer) -> void } -> :a
             | (Object) -> :b
      end

      class ShapeEarly
        def t: ([Integer, Integer]) -> :pair
             | (Object) -> :obj
        def r: ({ a: Integer }) -> :rec
             | (Object) -> :obj
      end

      class UnionShapeEarly
        def t: ([Integer, Integer] | [Integer]) -> :pair
             | (untyped) -> :any
        def r: ({ a: Integer } | { b: Integer }) -> :rec
             | (untyped) -> :any
        def bt: ([Integer, Integer] | [Integer]) { (Symbol) -> void } -> :pair
              | (untyped) { (String) -> void } -> :any
        def br: ({ a: Integer } | { b: Integer }) { (Symbol) -> void } -> :rec
              | (untyped) { (String) -> void } -> :any
        def n: (([Integer] | [Integer, Integer]) | [Integer, Integer, Integer]) -> :nest
             | (untyped) -> :any
        def x: ([Integer] | { a: Integer }) -> :both
             | (untyped) -> :any
        def mix: ([Integer] | Integer) -> :mix
               | (untyped) -> :any
      end

      class Src
        def obj: () -> Object
        def num: () -> Numeric
        def int: () -> Integer
        def ints: () -> Array[Integer]
        def counts: () -> Hash[Symbol, Integer]
      end
    RBS
  end

  let(:source) do
    <<~RUBY
      require "rigor/testing"
      include Rigor::Testing

      def calls
        numeric = Src.new.num
        dump_type(NumArm.new.m(numeric) { |v| v.even? })
        dump_type(UArm.new.m(numeric) { |v| v.even? })
        NumArm.new.m(numeric) { |v| dump_type(v) }
        UArm.new.m(numeric) { |v| dump_type(v) }
        dump_type(NumArm.new.m(1) { |v| v.even? })
        dump_type(LateArm.new.m(numeric))
        dump_type(LateArm2.new.m(numeric))
        dump_type(LateUntyped.new.m(numeric))
        LateBlock.new.b(numeric) { |v| dump_type(v) }
        dump_type(TakesAll.new.m(Src.new.int))
        dump_type(LooseEarly.new.m(numeric, Src.new.int))
        dump_type(BlockEarly.new.m(numeric))
        dump_type(ShapeEarly.new.t(Src.new.ints))
        dump_type(ShapeEarly.new.r(Src.new.counts))
      end

      def union_shapes
        u = UnionShapeEarly.new
        src = Src.new
        dump_type(u.t(src.ints))
        dump_type(u.r(src.counts))
        dump_type(u.bt(src.ints) { |v| dump_type(v) })
        dump_type(u.br(src.counts) { |v| dump_type(v) })
        dump_type(u.n(src.ints))
        dump_type(u.x(src.obj))
        dump_type(u.mix(src.obj))
        dump_type(u.mix(src.num))
        dump_type(u.mix(src.int))
        dump_type(u.t([1, 2]))
      end
    RUBY
  end

  let(:result) { analyze(source, sig: sig) }

  def dumped(line)
    result.diagnostics.find { |d| d.line == line && d.message.start_with?("dump_type") }&.message
  end

  it "joins the earlier overloads with a typed catch-all" do
    expect(dumped(6)).to eq("dump_type: :r0 | :r1 | :r2")
  end

  it "joins the earlier overload with an untyped catch-all" do
    expect(dumped(7)).to eq("dump_type: :r0 | :r2")
  end

  it "does not bind the block to the catch-all's parameter alone" do
    expect(dumped(8)).not_to eq("dump_type: Symbol")
    expect(dumped(9)).not_to eq("dump_type: String")
    expect(result.diagnostics.map(&:rule)).not_to include("call.undefined-method")
  end

  # Guards: answers the change must not move.
  it "keeps a precise argument on its own overload" do
    expect(dumped(10)).to eq("dump_type: :r0")
  end

  # An overload declared after the catch-all never shares its values: the catch-all shadows it.
  it "does not contest a catch-all with an overload declared after it" do
    expect(dumped(11)).to eq("dump_type: :obj")
  end

  # The trigger is an earlier overload; the join stops at the catch-all too. `(Float)` after `(Object)` or `(untyped)`
  # is never reached, so neither its return nor its block parameter joins.
  it "leaves an overload declared after the catch-all out of the join" do
    expect(dumped(12)).to eq("dump_type: :int | :obj")
    expect(dumped(13)).to eq("dump_type: :any | :int")
    expect(dumped(14)).to eq("dump_type: Integer")
  end

  # An earlier overload that takes the whole argument does not contest: only a narrower parameter the argument
  # overlaps does. Flip this when #1869: receiver affinity moves `(Object)` ahead of `(Numeric)`, so the call selects
  # `(Object)` at all; once it selects `(Numeric)`, the answer is `:n`.
  it "does not contest with an earlier overload that is not narrower than the argument" do
    expect(dumped(15)).to eq("dump_type: :o")
  end

  # Only an earlier overload the contest may read joins: one that is strictly typed (#2379's filter; an `untyped`
  # parameter overlaps anything) and one the call's block shape engages (a block-requiring overload is not reached by
  # a call without a block).
  it "does not contest with an earlier overload that is not strictly typed" do
    expect(dumped(16)).to eq("dump_type: :b")
  end

  it "does not contest with an earlier overload the call's block shape does not engage" do
    expect(dumped(17)).to eq("dump_type: :b")
  end

  # #2428: an `Array` or `Hash` argument only `maybe` fits a tuple or record parameter, its arity or keys unknown. That
  # is no evidence the call reaches the shape overload, so the shape does not contest the catch-all.
  it "does not contest with an earlier tuple or record overload" do
    expect(dumped(18)).to eq("dump_type: :obj")
    expect(dumped(19)).to eq("dump_type: :obj")
  end

  # #3788: a union of only tuples or records is the same evidence as a bare one.
  it "does not contest with an earlier union of tuple or record parameters" do
    expect(dumped(25)).to eq("dump_type: :any")
    expect(dumped(26)).to eq("dump_type: :any")
    expect(dumped(29)).to eq("dump_type: :any")
    expect(dumped(30)).to eq("dump_type: :any")
  end

  it "binds the catch-all's block parameter past a union of tuple or record parameters" do
    [27, 28].each do |line|
      messages = result.diagnostics.select { |d| d.line == line }.map(&:message)
      expect(messages).to contain_exactly("dump_type: String", "dump_type: :any")
    end
  end

  # A union with a class member is not skipped: an `Object` argument takes `Integer`, and so contests through it.
  it "contests with an earlier union of a tuple and a class the argument is wider than" do
    expect(dumped(31)).to eq("dump_type: :any | :mix")
  end

  # Guards: an `Integer` or a tuple literal the earlier overload takes selects it. The `Numeric` line is a
  # current-answer pin, not a guard.
  it "pins a mixed union's current answer and keeps a fitting argument on its overload" do
    # flip this when #3790 is fixed: the union parameter is read whole today, and the correct answer is `:any | :mix`.
    expect(dumped(32)).to eq("dump_type: :any")
    expect(dumped(33)).to eq("dump_type: :mix")
    expect(dumped(34)).to eq("dump_type: :pair")
  end
end
