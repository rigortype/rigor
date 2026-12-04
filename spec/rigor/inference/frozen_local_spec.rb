# frozen_string_literal: true

require "spec_helper"

# ADR-135 WD11 (#3558) — the frozen proof read off a frame body. `proof` is asked through a scope whose frame is the
# parsed program, as the evaluator stamps it on a body's entry scope.
RSpec.describe Rigor::Inference::FrozenLocal do
  def proof(source, name = :x, parameters: nil)
    body = Prism.parse(source).value.statements
    scope = Rigor::Scope.empty.with_match_frame(body, parameters)
    described_class.proof(scope, name)
  end

  let(:magic) { "# frozen_string_literal: true\n" }

  it "proves a String literal under the magic comment, and not a chilled one" do
    expect(proof("#{magic}x = 'lit'")).to eq(:deep)
    expect(proof("x = 'lit'")).to be_nil
    expect(proof("# frozen_string_literal: false\nx = 'lit'")).to be_nil
  end

  it "proves .freeze on a literal, deep only when every element is" do
    expect(proof("x = 'lit'.freeze")).to eq(:deep)
    expect(proof(%(x = "a\#{1}".freeze))).to eq(:deep)
    expect(proof("x = [:a, 1, nil].freeze")).to eq(:deep)
    expect(proof("#{magic}x = { k: 'v' }.freeze")).to eq(:deep)
    expect(proof("x = [[1].freeze].freeze")).to eq(:deep)
    expect(proof("x = [[1]].freeze")).to eq(:shallow)
    expect(proof("x = { k: 'v' }.freeze")).to eq(:shallow)
    expect(proof("x = [*y].freeze")).to eq(:shallow)
    expect(proof("x = { **y }.freeze")).to eq(:shallow)
  end

  it "does not prove a value that is fresh and unfrozen" do
    ["x = +'lit'", "x = 'lit'.dup", "x = String.new('lit')", %(x = "a\#{1}"), "x = [1]", "x = y.freeze",
     "x = [1].freeze.dup", "x = 'a'.freeze(1)"].each do |source|
      expect(proof("#{magic}#{source}")).to be_nil, source
    end
  end

  it "reads a conditional, a short circuit and parentheses by every value they can answer" do
    expect(proof("#{magic}x = c ? 'a' : 'b'")).to eq(:deep)
    expect(proof("#{magic}x = if c then 'a' end")).to eq(:deep)
    expect(proof("#{magic}x = (c && 'a') || :b")).to eq(:deep)
    expect(proof("#{magic}x = c ? 'a' : [[1]].freeze")).to eq(:shallow)
    expect(proof("#{magic}x = c ? 'a' : +'b'")).to be_nil
    expect(proof("#{magic}x = y || 'a'")).to be_nil
    expect(proof("#{magic}x = y && 'a'")).to eq(:deep)
    expect(proof("#{magic}x = unless c then 'a' else y end")).to be_nil
  end

  it "takes the weakest grade over every write of the name, in a block too" do
    expect(proof("#{magic}x = 'a'\nx = 'b'")).to eq(:deep)
    expect(proof("#{magic}x = 'a'\n[1].each { x = [[1]].freeze }")).to eq(:shallow)
    expect(proof("#{magic}x = 'a'\n[1].each { x = +'b' }")).to be_nil
    expect(proof("#{magic}y = 'a'")).to be_nil
  end

  it "declines a name the frame binds any other way" do
    ["x = 'a'\nx += 'b'", "x = 'a'\nx ||= 'b'", "x = 'a'\nx, y = 'b', 1", "x = 'a'\nfor x in [1] do end",
     "x = 'a'\nbegin; rescue => x; end", "x = 'a'\ncase 1; in x then 1; end", "x = 'a'\n[1].each { |x| x }",
     "[1].each { x = 'a' }\nx = 'b'", "x = 'a'\n->(x) { x }"].each do |source|
      expect(proof("#{magic}#{source}")).to be_nil, source
    end
  end

  it "declines a parameter of the frame, and reads a nested def's same-named local as a write" do
    parameters = Prism.parse("def m(x, k: 1) = nil").value.statements.body.first.parameters
    expect(proof("#{magic}x = 'a'", parameters: parameters)).to be_nil
    expect(proof("#{magic}k = 'a'", :k, parameters: parameters)).to be_nil
    expect(proof("#{magic}y = 'a'", :y, parameters: parameters)).to eq(:deep)
    expect(proof("#{magic}x = 'a'\ndef m; x = 'b'; end")).to eq(:deep)
    expect(proof("#{magic}x = 'a'\ndef m; x = +'b'; end")).to be_nil
  end

  it "answers nil without a frame" do
    expect(described_class.proof(Rigor::Scope.empty, :x)).to be_nil
  end
end
