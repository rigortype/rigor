# frozen_string_literal: true

require "spec_helper"
require "prism"

# ADR-116 WD14 (#3487, slice P1): each kind of answer `RbsDispatch::Reach` gives, read on the parity fixture's own
# declarations (`spec/integration/fixtures/dispatch_parity/sig/parity.rbs`, class `K`) with the fixture's call
# spellings.
# The fixture spec (`dispatch_parity_spec.rb`) reads what each path makes of these answers; this pins the answers.
RSpec.describe Rigor::Inference::MethodDispatcher::RbsDispatch::Reach do
  let(:comb) { Rigor::Type::Combinator }
  let(:dispatch) { Rigor::Inference::MethodDispatcher }
  let(:sig) { File.expand_path("../../../../integration/fixtures/dispatch_parity/sig", __dir__) }
  let(:environment) { Rigor::Environment.for_project(signature_paths: [sig]) }
  let(:receiver) { comb.nominal_of("K") }
  let(:int) { comb.nominal_of("Integer") }
  let(:str) { comb.nominal_of("String") }
  let(:block) { comb.constant_of(nil) }

  def call_node(source) = Prism.parse(source).value.statements.body.first

  def keywords(**pairs) = comb.hash_shape_of(pairs)

  def resolved(path, method_name, source, args, block_type: nil)
    context = dispatch::CallContext.build(receiver:, method_name:, args:, environment:, block_type:,
                                          call_node: call_node(source))
    definition = environment.rbs_loader.instance_definition("K").methods.fetch(method_name)
    builder = path == :return ? :for_return : :for_block
    extra = path == :return ? [nil] : []
    dispatch::RbsDispatch::Resolved.public_send(builder, definition, ["K", :instance, []], receiver, {}, context, args,
                                                *extra)
  end

  def return_reach(method_name, source, args, block_type: nil)
    described_class.return_reach(resolved(:return, method_name, source, args, block_type:), args, !block_type.nil?)
  end

  def block_reach(method_name, source, args)
    described_class.block_reach(resolved(:block, method_name, source, args, block_type: block), args)
  end

  def returns(reached) = reached.map { |method_type| method_type.type.return_type.to_s }

  describe ".return_reach" do
    it "answers the selected candidates as an Array (`pos(1) { }`)" do
      reached = return_reach(:pos, "pos(1) { }", [int], block_type: block)
      expect(reached).to be_an(Array)
      expect(returns(reached)).to eq([":r0"])
    end

    it "answers a keyword Distributed for a keyword hash's union value (`kw(k: u) { }`)" do
      args = [keywords(k: comb.union(int, str))]
      reached = return_reach(:kw, "kw(k: u) { }", args, block_type: block)
      expect(reached).to be_a(described_class::Distributed)
      expect(reached.keyword?).to be(true)
      expect(reached.lists.map { |_arg_types, matches| returns(matches) }).to eq([[":r0"], [":r1"]])
    end

    it "answers a positional Distributed for a union argument (`mk_unsealed(u)`)" do
      reached = return_reach(:mk_unsealed, "mk_unsealed(u)", [comb.union(int, str)])
      expect(reached).to be_a(described_class::Distributed)
      expect(reached.keyword?).to be(false)
      expect(reached.lists.map { |_arg_types, matches| returns(matches) }).to eq([["::Integer"], ["::String"]])
    end

    it "answers OVER_LIMIT for a distributed keyword list no overload takes (`kw(k: u) { }`, u : Integer | Symbol)" do
      args = [keywords(k: comb.union(int, comb.nominal_of("Symbol")))]
      expect(return_reach(:kw, "kw(k: u) { }", args, block_type: block)).to equal(described_class::OVER_LIMIT)
    end

    it "answers UNMATCHED for a block call no overload takes (`pos(:sym) { }`)" do
      reached = return_reach(:pos, "pos(:sym) { }", [comb.constant_of(:sym)], block_type: block)
      expect(reached).to equal(described_class::UNMATCHED)
    end
  end

  describe ".block_reach" do
    it "answers the one selected overload as a bare RBS::MethodType (`pos(1) { }`)" do
      reached = block_reach(:pos, "pos(1) { }", [int])
      expect(reached).to be_a(RBS::MethodType)
      expect(reached.type.return_type.to_s).to eq(":r0")
    end

    it "answers the genuine matches as an Array for a keyword hash (`kw(k: u) { }`)" do
      reached = block_reach(:kw, "kw(k: u) { }", [keywords(k: comb.union(int, str))])
      expect(returns(reached)).to eq([":r0", ":r1"])
    end

    it "answers OVER_LIMIT, as the return path does, for a keyword list no overload takes" do
      args = [keywords(k: comb.union(int, comb.nominal_of("Symbol")))]
      expect(block_reach(:kw, "kw(k: u) { }", args)).to equal(described_class::OVER_LIMIT)
    end

    it "keeps its OVER_LIMIT apart from ArgumentDistribution's" do
      expect(described_class::OVER_LIMIT).not_to equal(dispatch::ArgumentDistribution::OVER_LIMIT)
    end
  end
end
