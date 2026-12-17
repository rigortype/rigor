# frozen_string_literal: true

require "spec_helper"
require "prism"
require_relative "../../../../support/type_carriers"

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

    it "projects a Constant<Range> onto Range of its endpoints' class and any other Constant onto no arguments" do
      expect(described_class.receiver_descriptor(combinator.constant_of(1..10)))
        .to eq(["Range", :instance, [combinator.nominal_of("Integer")]])
      expect(described_class.receiver_descriptor(combinator.constant_of(nil..nil))).to eq(["Range", :instance, []])
      expect(described_class.receiver_descriptor(combinator.constant_of(3))).to eq(["Integer", :instance, []])
    end
  end
end
