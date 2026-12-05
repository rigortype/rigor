# frozen_string_literal: true

require "rbs"
require "rigor/inference/method_dispatcher/class_keyed_block_params"

# Issue #3533 — the `required + optional` list of a block type that yields a varying number of values. It travels
# from the RBS probe to `BlockParameterBinder` as the list itself, so what a caller does to the list on the way
# must not lose the interval.
RSpec.describe Rigor::Inference::VaryingBlockSupply do
  let(:integer) { Rigor::Type::Combinator.nominal_of("Integer") }
  let(:string) { Rigor::Type::Combinator.nominal_of("String") }
  let(:supply) { described_class.new([integer, string], fewest: 1, most: nil) }

  it "is the list, with Array's own readers" do
    expect(supply).to eq([integer, string])
    expect([supply.size, supply.first]).to eq([2, integer])
    expect(described_class.new([2, 1], fewest: 5, most: 9).minmax).to eq([1, 2])
  end

  it "reads the interval off an RBS block type, and leaves a fixed list as it is" do
    interval = lambda do |source|
      function = RBS::Parser.parse_method_type("() { #{source} -> void } -> void").block.type
      answer = described_class.of(function,
                                  [integer] * (function.required_positionals + function.optional_positionals).size)
      answer.is_a?(described_class) ? [answer.fewest, answer.most] : :fixed
    end

    expect(interval.call("(Integer, String)")).to eq(:fixed)
    expect(interval.call("(Integer, ?String, ?Symbol)")).to eq([1, 3])
    expect(interval.call("(Integer, *String)")).to eq([1, nil])
    expect(interval.call("(Integer, *String, Symbol)")).to eq([2, nil])
    expect(interval.call("(Integer, ?String, Symbol)")).to eq([2, 3])
  end

  # Issue #3485 — a keyword lands as a Hash after the positionals, at any index from the fewest count on.
  it "reads whether the block type declares a keyword, and where its Hash may land" do
    of = lambda do |source|
      function = RBS::Parser.parse_method_type("() { #{source} -> void } -> void").block.type
      described_class.of(function, [integer] * (function.required_positionals + function.optional_positionals).size)
    end

    expect([of.call("(?Integer, k: String)").keywords, of.call("(?Integer, ?k: String)").keywords,
            of.call("(?Integer, **String)").keywords, of.call("(?Integer)").keywords]).to eq([true, true, true, false])
    lead = of.call("(Integer, ?Integer, k: String)")
    expect([lead.keyword_may_land?(0), lead.keyword_may_land?(1)]).to eq([false, true])
    expect(of.call("(?Integer)").keyword_may_land?(0)).to be(false)
    expect(described_class.agree?(of.call("(?Integer, k: String)"), of.call("(?Integer)"))).to be(false)
  end

  it "keeps its interval through a copy" do
    copy = supply.dup
    copy[0] = string

    expect([copy.class, copy.fewest, copy.most, copy]).to eq([described_class, 1, nil, [string, string]])
  end

  it "agrees only with a list of the same types over the same interval" do
    expect(described_class.agree?(supply, described_class.new([integer, string], fewest: 1, most: nil))).to be(true)
    expect(described_class.agree?(supply, [integer, string])).to be(false)
    expect(described_class.agree?([integer, string], supply)).to be(false)
    expect(described_class.agree?(supply, described_class.new([integer, string], fewest: 1, most: 2))).to be(false)
    expect(described_class.agree?([integer], [integer])).to be(true)
    expect(described_class.agree?([integer], [string])).to be(false)
  end

  it "survives the class-keyed rebind of its first entry" do
    definition = Struct.new(:defined_in).new("::Rigor::Plugin::Base")
    rebound = Rigor::Inference::MethodDispatcher::ClassKeyedBlockParams.rebind(
      definition, :node_rule, [Rigor::Type::Combinator.singleton_of("Prism::CallNode")], supply
    )

    expect(rebound).to eq([Rigor::Type::Combinator.nominal_of("Prism::CallNode"), string])
    expect([rebound.class, rebound.fewest, rebound.most]).to eq([described_class, 1, nil])
    expect(supply.first).to eq(integer)
  end
end
