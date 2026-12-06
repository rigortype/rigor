# frozen_string_literal: true

require "spec_helper"

# ADR-139 gate EG2 (#3789): every Prism node class is straight-line or names the edges it owns. A node class Prism
# adds fails here until it is classified.
RSpec.describe Rigor::Inference::ControlFlowEdges do
  let(:prism_nodes) do
    Prism.constants.select { |name| (klass = Prism.const_get(name)).is_a?(Class) && klass < Prism::Node }
  end
  let(:edged) { described_class::NODE_EDGES.keys }
  let(:straight) { described_class::STRAIGHT_NODES }

  it "classifies every Prism node class" do
    expect(prism_nodes - edged - straight).to eq([])
  end

  it "classifies only Prism node classes, each once" do
    expect((edged + straight) - prism_nodes).to eq([])
    expect(edged & straight).to eq([])
    expect(straight.uniq.size).to eq(straight.size)
  end

  it "names only ADR-139's edge classes, and at least one per edged node" do
    described_class::NODE_EDGES.each do |name, kinds|
      expect(kinds).not_to be_empty, name.to_s
      expect(kinds - described_class::KINDS).to eq([]), name.to_s
    end
  end
end
