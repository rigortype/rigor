# frozen_string_literal: true

require "spec_helper"
require "prism"

# ADR-116 WD14 I6 (#3487, slice M3): every `Rigor::Type` carrier is a `receiver_descriptor` arm or a
# `DECLINED_CARRIERS` row with a reason. The carriers are the classes the files `lib/rigor/type.rb` requires declare
# directly under `Rigor::Type`, read with Prism, less the ones that are not a type.
module ReceiverProjectionCarriers
  ROOT = File.expand_path("../../../../..", __dir__)
  PROJECTION = "lib/rigor/inference/method_dispatcher/rbs_dispatch/receiver_projection.rb"
  NOT_CARRIERS = { "AcceptsResult" => "the answer `Type#accepts` gives, not a type" }.freeze

  module_function

  def nodes(path, &)
    found = []
    walk = lambda do |node|
      found << node if yield(node)
      node.compact_child_nodes.each { |child| walk.call(child) }
    end
    walk.call(Prism.parse(File.read(File.join(ROOT, path))).value)
    found
  end

  def carriers
    required = nodes("lib/rigor/type.rb") { |n| n.is_a?(Prism::CallNode) && n.name == :require_relative }
    paths = required.map { |call| "lib/rigor/#{call.arguments.arguments.first.unescaped}.rb" }
    names = paths.flat_map do |path|
      nodes(path) { |n| n.is_a?(Prism::ClassNode) && n.constant_path.is_a?(Prism::ConstantReadNode) }
        .map { |klass| klass.constant_path.slice }
    end
    (names - NOT_CARRIERS.keys).sort
  end

  # The carrier classes `receiver_descriptor`'s `case` names in its `when` clauses.
  def arms
    descriptor = nodes(PROJECTION) { |n| n.is_a?(Prism::DefNode) && n.name == :receiver_descriptor }.first
    descriptor.body.body.first.conditions.flat_map(&:conditions).map { |c| c.slice.delete_prefix("Type::") }
  end
end

RSpec.describe Rigor::Inference::MethodDispatcher::RbsDispatch::ReceiverProjection do
  describe "DECLINED_CARRIERS" do
    let(:carriers) { ReceiverProjectionCarriers.carriers }
    let(:arms) { ReceiverProjectionCarriers.arms }

    it "reads the carriers and the arms it checks" do
      expect(carriers).to include("Nominal", "Top", "Maybe")
      expect(arms).to include("Constant", "Dynamic", "StructClass")
    end

    it "lists every carrier the descriptor has no arm for, and no other" do
      expect(described_class::DECLINED_CARRIERS.keys.sort).to eq(carriers - arms)
    end

    it "names no carrier both as an arm and as declined" do
      expect(described_class::DECLINED_CARRIERS.keys & arms).to be_empty
    end

    it "gives every row a reason" do
      expect(described_class::DECLINED_CARRIERS.values).to all(match(/\S{3}/))
    end
  end

  describe ".receiver_descriptor" do
    let(:combinator) { Rigor::Type::Combinator }

    it "answers nil for the declined carriers it can build here" do
      union = combinator.union(combinator.nominal_of("Integer"), combinator.constant_of(nil))
      declined = [combinator.top, combinator.bot, union, combinator.non_empty_lowercase_string]
      expect(declined.map { |type| described_class.receiver_descriptor(type) }).to eq([nil, nil, nil, nil])
    end

    it "projects a Tuple onto Array of its element union" do
      tuple = combinator.tuple_of(combinator.constant_of(1), combinator.constant_of("s"))
      expect(described_class.receiver_descriptor(tuple))
        .to eq(["Array", :instance, [combinator.union(combinator.constant_of(1), combinator.constant_of("s"))]])
    end
  end
end
