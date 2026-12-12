# frozen_string_literal: true

require "spec_helper"
require "rigor/inference/method_dispatcher/overload_reach"
require_relative "../../../../support/overload_reach_walk"

# ADR-140 WD2 (#3790, slice S2): the walk held to Ruby values. For two arms and an argument type with sample values,
# the arm a sample takes is the first one, in declared order, whose parameter takes it (`ReachTruth.takes?`); the walk
# must reach it. Where a sample takes no arm, no arm may be proven `:all`; a union argument is left out of that half,
# since its `:all` speaks for one member's list.
module OverloadReachTruth
  PARAMS = (%w[untyped Integer Numeric String Object Comparable nil bool 1 int _ToStr Integer? ReachTruth::Animal
               ReachTruth::Dog ReachTruth::MyNum singleton(Integer)] + ['"a"']).freeze

  module_function

  # `[first, second, argument row, reached]` for every ordered pair of two different parameters and every argument.
  def walks
    PARAMS.permutation(2).flat_map do |first, second|
      definition = OverloadReachWalk.definition("(#{first}) -> :first | (#{second}) -> :second")
      ReachTruthMatrix.arguments.map do |row|
        [first, second, row, OverloadReachWalk.walk.reach(definition, [row[1]], OverloadReachWalk.call)]
      end
    end
  end

  # The arm Ruby's value takes, or nil.
  def taken(first, second, value, loader)
    return ":first" if ReachTruth.takes?(ReachTruth.param(first), value, loader)

    ":second" if ReachTruth.takes?(ReachTruth.param(second), value, loader)
  end
end

RSpec.describe "OverloadReach against Ruby values" do
  let(:loader) { ReachTruth.shared_loader }
  let(:walks) { OverloadReachTruth.walks }

  it "reaches the arm every sample value takes, and proves no arm for a value none takes" do
    expect(walks.size).to eq(17 * 16 * 28)
    wrong = walks.flat_map do |first, second, (label, _, samples, classes), reached|
      arms = OverloadReachWalk.arms(reached)
      samples.filter_map do |value|
        taken = OverloadReachTruth.taken(first, second, value, loader)
        unproven = classes.size > 1 || arms.none? { |_, verdict| verdict == :all }
        sound = taken ? arms.map(&:first).include?(taken) : unproven
        "(#{first}) | (#{second}) at #{label}: #{value.inspect} takes #{taken.inspect}, reached #{arms}" unless sound
      end
    end
    expect(wrong).to eq([])
  end
end
