# frozen_string_literal: true

require "spec_helper"

# ADR-139 gate EG2 (#3789): every Prism node class is straight-line, unevaluated, or names the edges it owns. A node
# class Prism adds fails here until it is classified.
RSpec.describe Rigor::Inference::ControlFlowEdges do
  let(:prism_nodes) do
    Prism.constants.select { |name| (klass = Prism.const_get(name)).is_a?(Class) && klass < Prism::Node }
  end
  let(:edged) { described_class::NODE_EDGES.keys }
  let(:straight) { described_class::STRAIGHT_NODES }
  let(:unevaluated) { described_class::UNEVALUATED_NODES }

  it "classifies every Prism node class" do
    expect(prism_nodes - edged - straight - unevaluated).to eq([])
  end

  it "classifies only Prism node classes, each once" do
    listed = edged + straight + unevaluated
    expect(listed - prism_nodes).to eq([])
    expect(listed.tally.select { |_, count| count > 1 }.keys).to eq([])
  end

  it "names only ADR-139's edge classes, and at least one per edged node" do
    described_class::NODE_EDGES.each do |name, kinds|
      expect(kinds).not_to be_empty, name.to_s
      expect(kinds - described_class::KINDS).to eq([]), name.to_s
    end
  end

  # The rows the edge slices route through, pinned by content: a reclassification amends ADR-139 too.
  it "gives the load-bearing node classes their edges" do
    expected = {
      RetryNode: %i[back], RedoNode: %i[back], WhileNode: %i[back exit], UntilNode: %i[back exit],
      ForNode: %i[back exit], BlockNode: %i[back exit deferred], RescueNode: %i[raise],
      RescueModifierNode: %i[raise join], EnsureNode: %i[raise], BreakNode: %i[jump], NextNode: %i[jump],
      ReturnNode: %i[jump], CallOrWriteNode: %i[join], CallAndWriteNode: %i[join], CallOperatorWriteNode: %i[join],
      IndexOrWriteNode: %i[join], IndexAndWriteNode: %i[join], OptionalParameterNode: %i[join],
      OptionalKeywordParameterNode: %i[join], CaseNode: %i[arm join], CaseMatchNode: %i[arm join]
    }
    expect(described_class::NODE_EDGES.slice(*expected.keys)).to eq(expected)
  end

  it "reads a yield as straight-line and defined? as unevaluated" do
    expect(straight).to include(:YieldNode)
    expect(unevaluated).to eq(%i[DefinedNode])
  end
end
