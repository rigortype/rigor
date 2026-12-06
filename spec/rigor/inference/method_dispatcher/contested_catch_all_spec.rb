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

      class Src
        def num: () -> Numeric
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
end
