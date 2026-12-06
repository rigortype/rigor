# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/method_dispatcher/param_overlap"
require_relative "../../../../support/type_carriers"

# ADR-140 WD1 (#3790, slice S1): the oracle's two totality tables. Every `RBS::Types` node class has a parameter row
# or a reason it is never a parameter's type, and every `Rigor::Type` carrier has an argument row; an rbs upgrade that
# adds a node class, or a new carrier, fails here until it gets one.
RSpec.describe "ParamOverlap totality" do
  let(:oracle) { Rigor::Inference::MethodDispatcher::ParamOverlap }
  let(:context) { oracle::Context.new(ReachTruth.shared_loader, nil, nil, nil, nil) }
  let(:integer) { Rigor::Type::Combinator.nominal_of("Integer") }

  # The class constants under `RBS::Types` and `RBS::Types::Bases`, named as the tables name them.
  let(:node_classes) do
    [[RBS::Types, ""], [RBS::Types::Bases, "Bases::"]].flat_map do |namespace, prefix|
      namespace.constants.select { |name| namespace.const_get(name).is_a?(Class) }.map { |name| "#{prefix}#{name}" }
    end
  end

  # A node of each `unknown:` row, to check the row answers `:unknown`.
  let(:unknown_row_samples) { { "Proc" => "^(Integer) -> void", "Bases::Class" => "class" } }

  it "reads the node classes it checks" do
    expect(node_classes).to include("ClassInstance", "Bases::Any", "Function")
  end

  it "gives every RBS::Types node class exactly one row" do
    parameter = oracle::PARAMETER_ROWS.keys
    other = oracle::NOT_PARAMETER_NODES.keys
    expect((parameter + other).sort).to eq(node_classes.sort)
    expect(parameter & other).to be_empty
  end

  it "gives every Rigor::Type carrier an argument row" do
    expect(oracle::ARGUMENT_ROWS.keys.sort).to eq(ReceiverProjectionCarriers.carriers)
  end

  it "reads a carrier through its class exactly when receiver_descriptor has an arm for it, Dynamic aside" do
    by_class = oracle::ARGUMENT_ROWS.select { |_, (kind, _)| kind == :class }.keys
    expect(by_class.sort).to eq((ReceiverProjectionCarriers.arms - ["Dynamic"]).sort)
    kinds = oracle::ARGUMENT_ROWS.values.map(&:first).uniq
    expect(kinds).to contain_exactly(:split, :class, :no_evidence)
  end

  it "gives every row a reason" do
    reasons = oracle::PARAMETER_ROWS.values + oracle::NOT_PARAMETER_NODES.values +
              oracle::ARGUMENT_ROWS.values.map(&:last)
    expect(reasons).to all(match(/\S{3}/))
  end

  it "answers :unknown for a node class with no row" do
    stray = Class.new(RBS::Types::Bases::Base).new(location: nil)
    expect(oracle.verdict(stray, integer, context)).to eq(:unknown)
  end

  it "answers :unknown at each declared unknown row" do
    unknown_rows = oracle::PARAMETER_ROWS.select { |_, label| label.start_with?("unknown:") }.keys
    expect(unknown_rows.sort).to eq(unknown_row_samples.keys.sort)
    unknown_row_samples.each_value do |source|
      expect(oracle.verdict(RBS::Parser.parse_type(source), integer, context)).to eq(:unknown), source
    end
  end
end
