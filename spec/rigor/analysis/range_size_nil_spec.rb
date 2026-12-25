# frozen_string_literal: true

require "spec_helper"
require "support/runner_helpers"

# Issue #4315 — `Range#size` is `nil` for a range that does not count in Integers, so only a range of Integers may
# read a non-nil Integer. Every other range reads `Dynamic[top]`, which reports nothing either way.
RSpec.describe "Range#size at check level (#4315)" do
  include RunnerHelpers

  def messages(source, sig)
    result = analyze(source, sig: { "probe.rbs" => sig })
    result.diagnostics.reject { |d| d.rule.start_with?("rbs.coverage") }.map { |d| "#{d.line}: #{d.rule}" }
  end

  let(:nil_test_source) do
    <<~RUBY
      require "date"
      class Probe
        def issue(from, to)
          puts "sized" unless (from..to).size.nil? # prints nothing for two Dates
        end

        def known(from, to)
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
  end

  let(:nil_test_sig) do
    <<~RBS
      class Probe
        def issue: (Date from, Date to) -> void
        def known: (Date from, Date to) -> String
        def strings: (Range[String] range) -> String
        def control: () -> void
      end
    RBS
  end

  let(:unvouched_source) do
    <<~RUBY
      class Probe
        def fallback(from, to)
          n = (from..to).size
          n ||= (from..to).to_a.size # 3 for ("a", "c")
          n
        end

        def local(a, b)
          n = (a..b).size
          n + 1 # 4 for (1, 3)
        end

        def block(a, b)
          n = (a..b).size
          [1].map { n + 1 } # [4] for (1, 3)
        end

        def argument(a, b)
          n = (a..b).size
          takes(n) # 3 for (1, 3)
        end

        def takes(number) = number

        def optional_end(a, b)
          n = (a..b).size
          n + 1 # 4 for (1, 3)
        end
      end
    RUBY
  end

  let(:unvouched_sig) do
    <<~RBS
      class Probe
        def fallback: (String from, String to) -> Integer
        def local: (untyped a, untyped b) -> Integer
        def block: (untyped a, untyped b) -> Array[Integer]
        def argument: (untyped a, untyped b) -> Integer
        def takes: (Integer number) -> Integer
        def optional_end: (Integer? a, Integer b) -> Integer
      end
    RBS
  end

  let(:integer_source) do
    <<~RUBY
      require "rigor/testing"
      include Rigor::Testing

      class Probe
        def ints(n, range)
          assert_type("3", (1..3).size) # 3
          assert_type("non-negative-int", (1..n).size)
          assert_type("non-negative-int", (1...n).size)
          assert_type("non-negative-int", range.size)
          assert_type("Infinity", (1..).size) # Infinity
          (1..n).size.no_such_method
        end

        def others(range)
          assert_type("Dynamic[top]", range.size)
        end
      end
    RUBY
  end

  let(:integer_sig) do
    <<~RBS
      class Probe
        def ints: (Integer n, Range[Integer] range) -> void
        def others: (Range[String] range) -> void
      end
    RBS
  end

  it "does not fold a nil test on the size of a non-numeric range, and still reports a control" do
    expect(messages(nil_test_source, nil_test_sig)).to eq(["19: call.undefined-method"])
  end

  it "reports no nil and no Float on a size its range does not vouch for" do
    expect(messages(unvouched_source, unvouched_sig)).to eq([])
  end

  it "reads the size of an Integer range as a non-nil Integer and reports a wrong method on it" do
    expect(messages(integer_source, integer_sig)).to eq(["11: call.undefined-method"])
  end
end
