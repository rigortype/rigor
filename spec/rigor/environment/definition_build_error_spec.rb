# frozen_string_literal: true

require "rigor"
require "rigor/environment"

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
end
