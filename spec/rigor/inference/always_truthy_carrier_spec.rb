# frozen_string_literal: true

require "spec_helper"
require "prism"

# Issue #4165 — `a && b` is `a` only when `a` is falsey, so a left value that is always truthy is never the
# result. Witness: `Data.define(:v).new(nil) && :x`, `Struct.new(:v).new(nil) && :x`, `rand(1..5) && :x`,
# `rand(1.0..5.0) && :x`, `1.method(:abs) && :x`, `Data.define && :x` and `Struct.new(:v) && :x` answer `:x`.
RSpec.describe "always-truthy carriers on a falsey edge" do
  def type_of_last(source)
    environment = Rigor::Environment.default
    program = Prism.parse(source).value
    program.statements.body.reduce([nil, Rigor::Scope.empty(environment: environment)]) do |(_, scope), statement|
      scope.evaluate(statement)
    end.first.describe(:short)
  end

  {
    "Data instance" => "Data.define(:v).new(1)",
    "Struct instance" => "Struct.new(:v).new(1)",
    "Integer range" => "rand(1..5)",
    "Float range" => "rand(1.0..5.0)",
    "Method object" => "1.method(:abs)",
    "Data class object" => "Data.define(:v)",
    "Struct class object" => "Struct.new(:v)"
  }.each do |carrier, value|
    it "drops a #{carrier} from the value of `&&`" do
      expect(type_of_last("h = (#{value} if rand < 0.5)\nh && :x\n")).to eq(":x?")
    end
  end

  it "drops a Data instance from the falsey arm of a conditional" do
    expect(type_of_last("h = (Data.define(:v).new(1) if rand < 0.5)\nh ? 1 : h\n")).to eq("1?")
  end

  it "reads only nil after a `return x if x` guard over a Data instance or nil" do
    source = <<~RUBY
      x = (Data.define(:v).new(1) if rand < 0.5)
      return x if x
      x
    RUBY

    expect(type_of_last(source)).to eq("nil")
  end
end
