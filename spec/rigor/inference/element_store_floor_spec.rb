# frozen_string_literal: true

require "spec_helper"

# Issue #2426 — the shapes spec/rigor/inference/scope_indexer/class_ivar_index_spec.rb cannot seed an ivar with.
RSpec.describe Rigor::Inference::ElementStoreFloor do
  let(:comb) { Rigor::Type::Combinator }
  let(:string) { comb.nominal_of("String") }
  let(:strings) { comb.nominal_of("Array", type_args: [string]) }
  let(:modes) { comb.nominal_of("Array", type_args: [comb.union(comb.constant_of(:on), comb.constant_of(:off))]) }

  # The type `seed` widens to after each of `calls`, written on a receiver `@a`.
  def widen(seed, *calls)
    observed = described_class::Observed.new
    calls.each do |source|
      node = Prism.parse("@a#{source}").value.statements.body.first
      observed.record(node.is_a?(Prism::CallNode) ? node.name : :[]=, node)
    end
    described_class.widen(seed, observed).describe(:short)
  end

  it "floors on a value the element does not admit, wherever the call puts it" do
    [" << 1", ".push('a', 1)", ".insert(0, 1)", ".fill(1)", "[0] = 1", "[0] ||= 1", "[0] &&= 1", ".concat(['a', 1])",
     ".replace([1])", " << nil", ".unshift(:a)"].each do |call|
      expect(widen(strings, call)).to eq("Array[Dynamic[top]]"), call
    end
  end

  it "keeps the element where every stored value is one it admits" do
    [" << 'b'", ".push('a', \"\#{x}\")", ".insert(1, 'b')", ".fill('b')", "[0] = 'b'", "[0] ||= 'b'", ".concat(['b'])",
     ".concat", ".sort!"].each do |call|
      expect(widen(strings, call)).to eq("Array[String]"), call
    end
  end

  it "floors a single element type on an unknown value" do
    [" << x", ".push('a', *x)", ".fill { 1 }", "[x] = 'b'", "[0, 1] = 'b'", "[0] += 'b'", ".concat(x)", ".map!(&:size)",
     ".push(a: 1)"].each do |call|
      expect(widen(strings, call)).to eq("Array[Dynamic[top]]"), call
    end
  end

  # Clauses are written to exhaust a union, and none exhausts `Dynamic[top]`.
  it "floors a union element on a value it does not admit alone" do
    expect(widen(modes, " << x", " << :on", ".map!(&:itself)")).to eq("Array[:off | :on]")
    expect(widen(modes, " << x", " << :auto")).to eq("Array[Dynamic[top]]")
  end

  it "keeps a non-empty witness only when no call can empty the array" do
    seed = comb.non_empty_array(string)
    expect(widen(seed, " << 1")).to eq("non-empty-array[Dynamic[top]]")
    expect(widen(seed, " << 1", ".merge(1)")).to eq("non-empty-array[Dynamic[top]]")
    expect(widen(seed, " << 1", ".pop")).to eq("Array[Dynamic[top]]")
    expect(widen(seed, ".sort!")).to eq("non-empty-array[String]")
  end

  it "leaves an Array without type arguments and a class of another name alone" do
    expect(widen(comb.nominal_of("Array"), " << 1")).to eq("Array")
    expect(widen(comb.nominal_of("Box", type_args: [string]), " << 1")).to eq("Box[String]")
  end
end
