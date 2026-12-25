# frozen_string_literal: true

require "rigor"
require "rigor/environment"
require "rigor/analysis/runner"

# Issue #4147 — the text quoted from RBS must read the same on a cold and a warm run.
RSpec.describe Rigor::Environment::DefinitionBuildError do
  def message_of(text)
    described_class.stable_message(RBS::DefinitionError.new(text))
  end

  it "drops the leading position, whatever it holds" do
    expect(message_of("/tmp/a b/a.rbs:1:0...3:3: Could not find mixin: _Nope")).to eq("Could not find mixin: _Nope")
    expect(message_of("*:*:*...*:*: Could not find mixin: _Nope")).to eq("Could not find mixin: _Nope")
  end

  it "keeps the first line only" do
    expect(message_of("a.rbs:1:0...1:1: first\nsecond")).to eq("first")
  end

  [
    "clash with sig/b.rbs:3:2...3:21",
    "declared in /home/someone/project/sig/b.rbs",
    "declared in `C:\\\\project\\\\sig\\\\b.rbs`",
    "unexpected #<RBS::Types::ClassInstance>",
    ""
  ].each do |tail|
    it "declines a message that keeps #{tail.inspect}" do
      expect(message_of("a.rbs:1:0...1:1: #{tail}")).to be_nil
    end
  end

  # A `.rbs` among the sources keeps the pointer, and so does a failure that names no source.
  it "drops the `rbs validate` pointer only when every source is inline" do
    inline = "virtual:rbs-inline:lib/a.rb"

    expect(described_class.validate_pointer([inline])).to eq("")
    expect([[inline, "sig/a.rbs"], ["sig/a.rbs"], []].map { |sources| described_class.validate_pointer(sources) })
      .to all(include("rbs validate"))
  end

  it "names no `rbs validate` in the fallback for an inline-only failure" do
    text = described_class.advice("RBS::BrandNewError", nil, ["virtual:rbs-inline:lib/a.rb"])

    expect(text).to include("RBS::BrandNewError", "inline `# @rbs` annotations")
    expect(text).not_to include("rbs validate")
  end

  # Two sides of one class can differ in the message alone; the pick must not follow arrival order.
  it "orders failure tuples by the quoted message too" do
    one, two = %w[first second].map { |text| ["A", "RBS::RecursiveAncestorError", nil, [], nil, nil, text] }
    merge = ->(left, right) { Rigor::Analysis::Runner::RunLevelFacts::Merge.union_by_class([left], [right]) }

    expect(merge.call(one, two)).to eq(merge.call(two, one))
  end
end
