# frozen_string_literal: true

require "spec_helper"
require "support/runner_helpers"

# Issue #4315 — `Range#size` is `nil` for a range that does not count in Integers, so only a range of Integers may
# read a non-nil Integer.
RSpec.describe "Range#size at check level (#4315)" do
  include RunnerHelpers

  def messages(source, sig)
    result = analyze(source, sig: { "probe.rbs" => sig })
    result.diagnostics.reject { |d| d.rule.start_with?("rbs.coverage") }.map { |d| "#{d.line}: #{d.rule}" }
  end

  it "does not fold a nil test on the size of a non-numeric range, and still reports a control" do
    source = <<~RUBY
      require "date"
      class Probe
        def dates(from, to)
          known = !(from..to).size.nil? # false for two Dates
          known ? "sized" : "unsized"
        end

        def strings(range)
          n = range.size # nil for ("a".."c")
          known = n && true
          known ? "sized" : "unsized"
        end

        def control
          "x".no_such_method
        end
      end
    RUBY
    sig = <<~RBS
      class Probe
        def dates: (Date from, Date to) -> void
        def strings: (Range[String] range) -> String
        def control: () -> void
      end
    RBS
    expect(messages(source, sig)).to eq(["15: call.undefined-method"])
  end

  it "reads the size of an Integer range as a non-nil Integer" do
    source = <<~RUBY
      require "rigor/testing"
      include Rigor::Testing

      class Probe
        def ints(n, range)
          assert_type("3", (1..3).size) # 3
          assert_type("non-negative-int", (1..n).size)
          assert_type("non-negative-int", (1...n).size)
          assert_type("non-negative-int", range.size)
          assert_type("Infinity", (1..).size) # Infinity
        end

        def strings(range)
          assert_type("Float | Integer | nil", range.size)
          assert_type("Float | Integer | nil", (1.0..2.0).size) # raises TypeError
        end
      end
    RUBY
    sig = <<~RBS
      class Probe
        def ints: (Integer n, Range[Integer] range) -> void
        def strings: (Range[String] range) -> void
      end
    RBS
    expect(messages(source, sig)).to eq([])
  end
end
