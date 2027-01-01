# frozen_string_literal: true

require "spec_helper"
require "support/runner_helpers"

# Issue #4515 — `any?` on an Array literal folded to true whenever the literal had an element, so a condition on
# its result was reported although Ruby takes the other branch when every element is nil.
RSpec.describe "Array literal any? at check level (#4515)" do
  include RunnerHelpers

  def rules(source)
    analyze(source).diagnostics.reject { |d| d.rule.start_with?("rbs.coverage") }.map(&:rule)
  end

  it "reports nothing when every element may be nil" do
    source = <<~RUBY
      def pick(flag) = flag ? 1 : nil
      n = [pick(ARGV.size > 5)]
      some = n.any?
      puts "none a" unless some
      m = [pick(ARGV.size > 5), pick(ARGV.size > 6)]
      two = m.any?
      puts "none b" unless two
    RUBY

    expect(rules(source)).to eq([])
  end

  it "still reports a condition on a literal that holds a truthy element" do
    source = <<~RUBY
      n = [nil, 1]
      some = n.any?
      puts "none" unless some
    RUBY

    expect(rules(source)).to eq(["flow.always-truthy-condition"])
  end
end
