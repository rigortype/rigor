# frozen_string_literal: true

RSpec.describe Rigor::TypeOfMemo::SampleText do
  let(:scope) { Rigor::Scope.empty }

  # Every container whose own `inspect` would reach a scope's environment renders the scope by name.
  it "names a scope inside each container instead of inspecting it" do
    record = Data.define(:a)
    pair = Struct.new(:a)

    expect(described_class.call([scope, 1, 0])).to eq("[#<Rigor::Scope>, 1, 0]")
    expect(described_class.call(Set[scope])).to eq("Set[#<Rigor::Scope>]")
    expect(described_class.call({ scope => 1 })).to eq("{#<Rigor::Scope> => 1}")
    expect(described_class.call(record.new(scope))).to eq("#<#{record} a=#<Rigor::Scope>>")
    expect(described_class.call(pair.new(scope))).to eq("#<#{pair} a=#<Rigor::Scope>>")
  end

  it "marks a container it cut" do
    expect(described_class.call((1..5).to_a)).to eq("[1, 2, 3, 4, …]")
    expect(described_class.call({ a: 1, b: 2, c: 3, d: 4, e: 5 })).to eq("{:a => 1, :b => 2, :c => 3, :d => 4, …}")
  end

  it "cuts the text at the limit and reports a value it cannot render" do
    expect(described_class.call("x" * 500).size).to eq(described_class::LIMIT)
    expect(described_class.call(BasicObject.new)).to eq("<describe failed: NoMethodError>")
  end
end
