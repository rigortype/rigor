# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/inference/scope_indexer"

# Issue #3443 — `ScopeIndexer::PublishedConstantCvars` is the class-variable twin of the #667 ivar census. The
# examples hand `seed_published_constant_cvars` a parsed snippet and a scope whose discovery index already names the
# published constants and the class-cvar seeds, as it does when `ScopeIndexer.index` reaches this pass, and read the
# table off the scope it answers. `spec/rigor/analysis/cross_file_value_constant_spec.rb` pins what a run makes of it.
RSpec.describe Rigor::Inference::ScopeIndexer::PublishedConstantCvars do
  let(:combinator) { Rigor::Type::Combinator }
  let(:source) do
    "class A\n  def self.setup\n    @@mode = MODE\n    @@n = MODE\n    @@lit = :x\n  end\nend\n"
  end

  def scope_with(cvars, published: Set["MODE"])
    scope = Rigor::Scope.empty
    scope.with_discovery(scope.discovery.with(published_constant_names: published, class_cvars: cvars))
  end

  def table(source, cvars, **)
    described_class.seed_published_constant_cvars(scope_with(cvars, **), Prism.parse(source).value)
                   .discovery.published_constant_cvars
  end

  it "marks the cvars a write copies from a published constant, frozen" do
    seeds = { "A" => { :@@mode => combinator.constant_of(:production), :@@lit => combinator.constant_of(:x) } }
    answered = table(source, seeds)

    expect(answered).to eq("A" => Set[:@@mode])
    expect([answered, answered.fetch("A")]).to all(be_frozen)
  end

  it "leaves out a cvar the class-cvar census does not seed with a constant" do
    # `@@n`'s seed is not a `Type::Constant`, so no predicate on it folds and there is nothing to withhold.
    seeds = { "A" => { :@@mode => combinator.constant_of(:production), :@@n => combinator.untyped } }

    expect(table(source, seeds)).to eq("A" => Set[:@@mode])
  end

  # Issue #4211 — a name no Symbol holds names no cvar.
  it "marks the literal name of a class_variable_set beside one with invalid bytes" do
    source = "class A\n  class_variable_set(\"\\xff\", MODE)\n  class_variable_set(\"@@mode\", MODE)\nend\n"

    expect(table(source, { "A" => { :@@mode => combinator.constant_of(:production) } })).to eq("A" => Set[:@@mode])
  end

  # The two cost gates: either answer alone leaves the table empty, so each example also asks that the file is not
  # walked at all.
  it "walks nothing when the project published nothing" do
    allow(described_class::Collector).to receive(:new).and_call_original

    expect(table(source, { "A" => { :@@mode => combinator.constant_of(:production) } }, published: Set[])).to be_empty
    expect(described_class::Collector).not_to have_received(:new)
  end

  it "walks nothing when the file's class-cvar census seeds no constant" do
    allow(described_class::Collector).to receive(:new).and_call_original

    expect(table(source, { "A" => { :@@mode => combinator.untyped } })).to be_empty
    expect(described_class::Collector).not_to have_received(:new)
  end
end
