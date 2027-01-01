# frozen_string_literal: true

require "spec_helper"

# Issue #4161 — `Enumerator[E, R]` has two type arguments and `Enumerable[E]` one, and the argument was refused on
# the count alone.
RSpec.describe "an Enumerator argument to an Enumerable parameter (#4161)", type: :runner do
  let(:sig) do
    { "src.rbs" => <<~RBS }
      class Box[T]
      end
      class Pair[A, B]
      end
      class Src
        def strs: () -> Array[String]
        def lazy: () -> Enumerator::Lazy[Integer, Array[Integer]]
        def chain: () -> Enumerator::Chain[Integer]
        def pair: () -> Pair[Integer, String]
        def any: (Enumerable[untyped]) -> Integer
        def ints: (Enumerable[Integer]) -> Integer
        def two: (Enumerable[Integer]) -> Integer | (Enumerable[Integer], Integer) -> String
        def gen: [T] (Enumerable[T]) -> T
        def enum: (Enumerator[Integer, untyped]) -> Integer
        def strs_or_ints: (Enumerable[String]) -> Integer | (Enumerable[Integer]) -> String
        def enum_or_ints: (Enumerator[String, untyped]) -> Integer | (Enumerable[Integer]) -> String
        def box_or_pair: (Box[Integer]) -> Integer | (Pair[Integer, String]) -> String
      end
    RBS
  end

  def rules(call)
    analyze("s = Src.new\n#{call}\n", sig: sig).diagnostics.reject { |d| d.severity == :info }.map(&:qualified_rule)
  end

  [
    "s.any(s.strs.each)", "s.any(s.strs.each_slice(2))", "s.any(s.strs.each_with_index)", "s.ints([1].each)",
    "s.ints(3.times)", "s.ints(s.lazy)", "s.two([1].each)", "s.gen([1].each)", "s.enum(s.chain)"
  ].each do |call|
    it "stays silent on #{call}" do
      expect(rules(call)).to eq([])
    end
  end

  ["s.ints(s.strs.each)", "s.gen(1)", "s.two(s.strs.each)", "s.any(1)", "s.enum(s.strs.each)"].each do |call|
    it "still reports #{call}" do
      expect(rules(call)).to eq(["call.argument-type-mismatch"])
    end
  end

  # The argument's element picks the overload, and a class unrelated to the parameter's never fits it.
  ["s.strs_or_ints([1].each)", "s.enum_or_ints(s.chain)", "s.box_or_pair(s.pair)"].each do |call|
    it "selects the second overload for #{call}" do
      source = %(require "rigor/testing"\ninclude Rigor::Testing\ns = Src.new\ndump_type(#{call})\n)
      expect(analyze(source, sig: sig).diagnostics.map(&:message)).to eq(["dump_type: String"])
    end
  end
end
