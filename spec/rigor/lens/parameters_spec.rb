# frozen_string_literal: true

require "prism"

require "spec_helper"
require "rigor/lens"

RSpec.describe Rigor::Lens::Parameters do
  def read(source, version: "4.0")
    def_node = Prism.parse(source, version: version).value.statements.body.first
    described_class.read(def_node.parameters, yields: described_class.yields?(def_node.body))
  end

  it "gives a def that declares `&blk` or `&`, or yields, a block, and one with neither none" do
    expect(read("def m(a, &blk) = 1")[1]).to include("required" => false)
    expect(read("def m(a, &) = 1")[1]).to include("required" => false)
    expect(read("def m(a) = yield")[1]).to include("required" => false)
    expect(read("def m(a) = 1")[1]).to be_nil
  end

  # Ruby 4.1's `&nil` declares that the method takes no block. Only Prism 2.x parses it.
  it "gives a def with `&nil` no block" do
    skip "prism 1.x does not parse `&nil`" unless Prism.const_defined?(:NoBlockParameterNode, false)

    params, block, head = read("def m(a, &nil) = 1", version: "4.1")
    expect(block).to be_nil
    expect(params.map { |param| param["name"] }).to eq(["a"])
    expect(head).to eq("(untyped a)")
  end
end
