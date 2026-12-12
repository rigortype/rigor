# frozen_string_literal: true

require "spec_helper"

# ADR-140 WD1 (#3790, slice S2) — the reader's own edges. What it answers, and that each edge re-checks a caller, is
# `spec/rigor/analysis/source_definers_incremental_spec.rb`'s.
RSpec.describe Rigor::Inference::SourceDefiners do
  def edges(name, member)
    accumulator = Rigor::Analysis::DependencyRecorder.record_for("a.rb") do
      expect(described_class.reader(Rigor::Scope.empty).call(name, member)).to be(false)
    end
    accumulator.missing.to_a
  end

  it "is absent without a scope, so nothing is proven from silence" do
    expect(described_class.reader(nil)).to be_nil
  end

  it "files an edge for each place the member may appear, though every answer was no" do
    expect(edges("String", :to_int)).to include("defines:to_int", "class:String", "mark:String", "subclass_of:String",
                                                "subclass_of:*")
  end

  it "asks a root for itself alone" do
    expect(edges("Kernel", :to_int)).to include("defines:to_int", "class:Kernel", "mark:Kernel")
    expect(edges("Kernel", :to_int).grep(/subclass_of/)).to be_empty
  end

  it "asks a module for itself alone, since no class is below one" do
    expect(edges("Comparable", :to_int)).to include("defines:to_int", "class:Comparable", "mark:Comparable")
    expect(edges("Comparable", :to_int).grep(/subclass_of/)).to be_empty
  end

  it "asks Object for a top-level include too" do
    expect(edges("Object", :to_int)).to include("class:#{Rigor::Inference::ObjectMixins::TOPLEVEL_INCLUDE_KEY}")
  end
end
