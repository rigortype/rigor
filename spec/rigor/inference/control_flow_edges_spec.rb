# frozen_string_literal: true

require "spec_helper"

# ADR-139 gate EG2 (#3789): every Prism node class is straight-line, unevaluated, or names the edges it owns. A node
# class Prism adds fails here until it is classified. ADR-138 gate G1 (#3779, slice R3): the same classes, one
# enumeration, each have one run-point kind.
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

  describe "the run-point column (ADR-138 G1)" do
    let(:run_points) { described_class::RUN_POINTS }
    let(:kinded) { run_points.values.flatten }

    it "names ADR-138's run-point kinds, in order" do
      expect(run_points.keys).to eq(described_class::RUN_POINT_KINDS)
      expect(described_class::RUN_POINT_KINDS).to eq(%i[inert composite call implicit_call definition foreign])
    end

    it "gives every node class of the edge tables one kind, and names no other class" do
      expect(kinded.tally.select { |_, count| count > 1 }.keys).to eq([])
      expect(kinded.sort).to eq((edged + straight + unevaluated).sort)
      expect(prism_nodes - kinded).to eq([])
    end

    # The `inert` kind is read without visiting children, so a class there must have none.
    it "lists as inert only classes with no child node" do
      child_fields = [Prism::Reflection::NodeField, Prism::Reflection::OptionalNodeField,
                      Prism::Reflection::NodeListField]
      with_children = run_points.fetch(:inert).select do |name|
        Prism::Reflection.fields_for(Prism.const_get(name)).any? { |field| child_fields.include?(field.class) }
      end
      expect(with_children).to eq([])
    end

    # The kinds the predicate reads by name, pinned by content: a reclassification amends ADR-138 too.
    it "gives the load-bearing node classes the kinds GuardRebinding read before R3" do
      expect(run_points.fetch(:call)).to eq(%i[CallNode])
      expect(run_points.fetch(:definition)).to eq(%i[DefNode LambdaNode])
      expect(run_points.fetch(:foreign)).to eq(%i[ForwardingSuperNode SuperNode YieldNode])
      expect(run_points.fetch(:implicit_call)).to eq(
        %i[CallAndWriteNode CallOperatorWriteNode CallOrWriteNode ClassVariableOperatorWriteNode ForNode
           IndexAndWriteNode IndexOperatorWriteNode IndexOrWriteNode InstanceVariableOperatorWriteNode
           LocalVariableOperatorWriteNode]
      )
    end

    it "answers :foreign at run time for a class it does not hold" do
      expect(Rigor::Inference::RunPoint.kind(Class.new(Prism::Node))).to eq(:foreign)
      expect(Rigor::Inference::RunPoint.kind(Prism::IntegerNode)).to eq(:inert)
    end
  end
end
