# frozen_string_literal: true

require "spec_helper"

# Issue #4161 — an argument whose class declares another number of type arguments than the parameter's class was
# refused on the count alone, so an `Enumerator` passed to an `Enumerable[...]` parameter was reported.
RSpec.describe "an argument with other type parameters than its ancestor (#4161)", type: :runner do
  let(:sig) do
    { "src.rbs" => <<~RBS }
      class StrMap[V] < Hash[String, V]
      end
      class Src
        def strs: () -> Array[String]
        def map: () -> StrMap[Integer]
        def any: (Enumerable[untyped]) -> Integer
        def ints: (Enumerable[Integer]) -> Integer
        def two: (Enumerable[Integer]) -> Integer | (Enumerable[Integer], Integer) -> String
        def gen: [T] (Enumerable[T]) -> T
        def hash_of: (Hash[String, Integer]) -> Integer
      end
    RBS
  end

  def rules(call)
    analyze("s = Src.new\n#{call}\n", sig: sig).diagnostics.reject { |d| d.severity == :info }.map(&:qualified_rule)
  end

  [
    "s.any(s.strs.each)", "s.any(s.strs.each_slice(2))", "s.any(s.strs.each_with_index)", "s.ints([1].each)",
    "s.ints(3.times)", "s.ints([3, 4].lazy)", "s.two([1].each)", "s.gen([1].each)", "s.hash_of(s.map)"
  ].each do |call|
    it "stays silent on #{call}" do
      expect(rules(call)).to eq([])
    end
  end

  ["s.ints(s.strs.each)", "s.ints(s.strs.lazy)", "s.two(s.strs.each)", "s.any(1)", "s.hash_of([1].each)"].each do |call|
    it "still reports #{call}" do
      expect(rules(call)).to eq(["call.argument-type-mismatch"])
    end
  end
end
