# frozen_string_literal: true

require "spec_helper"

# rbs 3.x has no `TypeParam#lower_bound_type` (it arrived in 4.0), and the gemspec admits 3.x. The probe's
# rescue would swallow a NoMethodError and drop the block parameters, so a missing reader must read as no bound.
RSpec.describe Rigor::Inference::MethodDispatcher::ParamOverlap::Bounds do
  let(:rbs3_param) { Struct.new(:name, :upper_bound) }

  it "reads a missing lower bound as none and an upper bound through upper_bound" do
    param = rbs3_param.new(:X, RBS::Parser.parse_type("Integer"))
    expect(described_class.lower(param)).to be_nil
    expect(described_class.upper(param).to_s).to eq("Integer")
  end

  it "decides an interface over a free variable of an rbs 3.x overload" do
    method_type = RBS::Parser.parse_method_type("[X] (_Each[X]) -> void")
    overload = Struct.new(:type_params, :type).new([rbs3_param.new(:X, nil)], method_type.type)
    args = method_type.type.required_positionals.first.type.args
    expect(Rigor::Inference::MethodDispatcher::ParamOverlap::FreeArguments.all?(args, overload)).to be(true)
  end
end
