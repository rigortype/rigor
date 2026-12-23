# frozen_string_literal: true

require "spec_helper"

# Issue #2426 — the shapes spec/rigor/inference/scope_indexer/class_ivar_index_spec.rb cannot seed an ivar with.
RSpec.describe Rigor::Inference::ElementStoreFloor do
  let(:comb) { Rigor::Type::Combinator }
  let(:strings) { comb.nominal_of("Array", type_args: [comb.nominal_of("String")]) }

  def widen(type, *names) = described_class.widen(type, names).describe(:short)

  it "keeps a non-empty witness only when no call can empty the array" do
    seed = comb.non_empty_array(comb.nominal_of("String"))
    expect(widen(seed, :<<)).to eq("non-empty-array[Dynamic[top]]")
    expect(widen(seed, :<<, :merge)).to eq("non-empty-array[Dynamic[top]]")
    expect(widen(seed, :<<, :pop)).to eq("Array[Dynamic[top]]")
    expect(widen(seed, :sort!)).to eq("non-empty-array[String]")
  end

  it "answers the same type when asked twice" do
    once = described_class.widen(strings, [:<<])
    expect(described_class.widen(once, [:<<])).to eq(once)
  end

  it "leaves an Array without type arguments and a class of another name alone" do
    box = comb.nominal_of("Box", type_args: [comb.nominal_of("String")])
    expect(widen(comb.nominal_of("Array"), :<<)).to eq("Array")
    expect(widen(box, :<<)).to eq("Box[String]")
  end
end
