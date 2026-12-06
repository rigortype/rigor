# frozen_string_literal: true

require "spec_helper"

# ADR-140 WD1 (#3790, slice S1) — the declared descendants `ParamOverlap`'s interface row reads before it proves a
# member missing.
RSpec.describe Rigor::Environment::RbsDescendants do
  describe ".within" do
    let(:children) { { "A" => %w[B C], "B" => %w[D], "D" => %w[B] } }

    it "walks the subclasses transitively and survives a cycle" do
      expect(described_class.within(children, "A", 16)).to eq(%w[B C D])
    end

    it "answers nil as soon as more than the limit are found" do
      expect(described_class.within(children, "A", 2)).to be_nil
      expect(described_class.within(children, "A", 3)).to eq(%w[B C D])
    end

    it "answers no descendants for a leaf or an undeclared name" do
      expect(described_class.within(children, "C", 16)).to eq([])
      expect(described_class.within(children, "Nowhere", 16)).to eq([])
    end
  end

  describe "RbsLoader#descendants_within" do
    let(:loader) do
      Rigor::Environment::RbsLoader.new(
        libraries: [],
        virtual_rbs: [["descendants.rbs", "module ReachTruth\n  class MyNum < Numeric\n  end\nend\n"]]
      )
    end

    it "answers no descendants for a sealed core class" do
      expect(loader.descendants_within("Integer", 16)).to eq([])
      expect(loader.descendants_within("::Symbol", 16)).to eq([])
    end

    it "reads a virtual-RBS subclass under its parent" do
      expect(loader.descendants_within("Numeric", 16))
        .to contain_exactly("Complex", "Float", "Integer", "Rational", "ReachTruth::MyNum")
    end

    it "files a class whose declarations name no superclass under Object" do
      below_object = loader.descendants_within("Object", 100_000)
      expect(below_object).to include("String", "Array")
      expect(below_object).not_to include("BasicObject")
    end

    it "declines the roots and the wide hierarchies" do
      %w[Object BasicObject Exception].each do |name|
        expect(loader.descendants_within(name, 16)).to be_nil, name
      end
    end
  end
end
