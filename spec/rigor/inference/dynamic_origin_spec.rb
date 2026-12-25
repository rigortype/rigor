# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/dynamic_origin"

RSpec.describe Rigor::Inference::DynamicOrigin do
  it "exports the cause symbols" do
    expect(described_class::EXTERNAL_GEM_WITHOUT_RBS).to eq(:external_gem_without_rbs)
    expect(described_class::FRAMEWORK_DSL_BOUNDARY).to eq(:framework_dsl_boundary)
    expect(described_class::ANALYZER_BUDGET_CUTOFF).to eq(:analyzer_budget_cutoff)
    expect(described_class::EXPLICIT_UNTYPED).to eq(:explicit_untyped)
    expect(described_class::INFERRED_RETURN_UNTYPED).to eq(:inferred_return_untyped)
    expect(described_class::UNSUPPORTED_SYNTAX).to eq(:unsupported_syntax)
  end

  it "lists all causes in CAUSES" do
    expect(described_class::CAUSES).to contain_exactly(
      :external_gem_without_rbs,
      :framework_dsl_boundary,
      :analyzer_budget_cutoff,
      :explicit_untyped,
      :inferred_return_untyped,
      :unsupported_syntax,
      :withheld_mutation_floor,
      :untracked_loop_exit
    )
  end

  it "freezes the CAUSES array" do
    expect(described_class::CAUSES).to be_frozen
  end

  describe ".tractability (ADR-73 P6 / ADR-75 WD2)" do
    it "maps a missing-gem / authored-untyped cause to :add_rbs" do
      expect(described_class.tractability(:external_gem_without_rbs)).to eq(:add_rbs)
      expect(described_class.tractability(:explicit_untyped)).to eq(:add_rbs)
    end

    it "maps a DSL boundary to :enable_plugin" do
      expect(described_class.tractability(:framework_dsl_boundary)).to eq(:enable_plugin)
    end

    it "maps a budget cutoff / inferred-untyped / unsupported syntax / untracked loop exit to :engine_gap" do
      expect(described_class.tractability(:analyzer_budget_cutoff)).to eq(:engine_gap)
      expect(described_class.tractability(:inferred_return_untyped)).to eq(:engine_gap)
      expect(described_class.tractability(:unsupported_syntax)).to eq(:engine_gap)
      expect(described_class.tractability(:untracked_loop_exit)).to eq(:engine_gap)
    end

    it "maps a mutation floor to the :withheld family (issue #3553)" do
      expect(described_class.tractability(:withheld_mutation_floor)).to eq(:withheld)
    end

    it "classifies exactly the causes CAUSES lists, the set the constructors accept" do
      expect(described_class::TRACTABILITY.keys).to match_array(described_class::CAUSES)
    end

    it "classifies every cause" do
      described_class::CAUSES.each do |cause|
        expect(described_class.tractability(cause)).not_to be_nil, "no tractability for #{cause}"
      end
    end

    it "returns nil for an unknown / absent cause" do
      expect(described_class.tractability(nil)).to be_nil
      expect(described_class.tractability(:made_up)).to be_nil
    end
  end

  describe "cause-taking constructors (issue #3553)" do
    let(:scope) { Rigor::Scope.empty }
    let(:node) { Prism.parse("a.b").value.statements.body.first }

    it "answers the shared Dynamic[top] for .untyped, allocating no new value" do
      expect(described_class.untyped(:withheld_mutation_floor)).to equal(Rigor::Type::Combinator.untyped)
    end

    it "answers Combinator.dynamic's value for .dynamic" do
      facet = Rigor::Type::Combinator.nominal_of("Integer")
      expect(described_class.dynamic(facet, :withheld_mutation_floor))
        .to eq(Rigor::Type::Combinator.dynamic(facet))
    end

    it "gives every mutation floor the withheld_mutation_floor cause (each spells it as a literal)" do
      floors = [Rigor::Inference::ContentJoin, Rigor::Inference::MutationRejoin, Rigor::Inference::MutationWidening,
                Rigor::Inference::SetMutation, Rigor::Inference::UnknownStoreWidening]
      expect(floors.map { |floor| floor::FLOOR }.uniq).to eq([described_class::WITHHELD_MUTATION_FLOOR])
    end

    it "rejects a cause outside the vocabulary" do
      expect { described_class.untyped(:made_up) }.to raise_error(ArgumentError, /unknown Dynamic cause/)
      expect { described_class.dynamic(Rigor::Type::Combinator.top, nil) }.to raise_error(ArgumentError)
    end

    it "records the cause on the node through Scope#record_dynamic_origin when given a site" do
      described_class.untyped(:analyzer_budget_cutoff, scope: scope, node: node)
      expect(scope.dynamic_origin(node)).to eq(:analyzer_budget_cutoff)
    end

    it "records nothing without a site" do
      described_class.untyped(:withheld_mutation_floor, scope: scope)
      expect(scope.dynamic_origin(node)).to be_nil
    end
  end
end
