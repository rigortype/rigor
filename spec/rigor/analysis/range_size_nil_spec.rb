# frozen_string_literal: true

require "spec_helper"
require "support/runner_helpers"

# Issue #4315 — `Range#size` is `nil` for a range that does not count, so where the element type is known to be no
# `Numeric` it reads `Dynamic[top]`. Every other element type, an unknown one included, keeps `non-negative-int`.
RSpec.describe "Range#size at check level (#4315)" do
  include RunnerHelpers

  def messages(source, sig)
    result = analyze(source, sig: { "probe.rbs" => sig })
    result.diagnostics.reject { |d| d.rule.start_with?("rbs.coverage") }.map { |d| "#{d.line}: #{d.rule}" }
  end

  let(:uncounted_source) do
    <<~RUBY
      require "date"
      class Probe
        def issue(from, to)
          known = !(from..to).size.nil? # false for two Dates
          known ? "sized" : "unsized"
        end

        def guard(from, to)
          n = (from..to).size # nil for two Dates
          known = n && true
          known ? "sized" : "unsized"
        end

        def strings(from, to)
          known = !(from..to).size.nil? # false for "a", "c"
          known ? "sized" : "unsized"
        end

        def symbols(from, to)
          known = !(from..to).size.nil? # false for :a, :c
          known ? "sized" : "unsized"
        end

        def control
          "x".no_such_method
        end
      end
    RUBY
  end

  let(:uncounted_sig) do
    <<~RBS
      class Probe
        def issue: (Date from, Date to) -> String
        def guard: (Date from, Date to) -> String
        def strings: (String from, String to) -> String
        def symbols: (Symbol from, Symbol to) -> String
        def control: () -> void
      end
    RBS
  end

  let(:project_source) do
    <<~RUBY
      require "rigor/testing"
      include Rigor::Testing

      class Version
        include Comparable
        attr_reader :n

        def initialize(n) = @n = n
        def <=>(other) = n <=> other.n
        def succ = Version.new(n + 1)
      end

      class Release < Version; end

      class Money < Numeric
        def <=>(other) = 0
      end

      # Neither superclass says what its class is, so both are unknown.
      class Computed < superclass_for(:computed); end
      class Vendored < SomeGem::Base; end

      class Probe
        def project
          known = !(Version.new(1)..Version.new(2)).size.nil? # false
          known ? "sized" : "unsized"
        end

        def classes
          assert_type("Dynamic[top]", (Version.new(1)..Version.new(2)).size)
          assert_type("Dynamic[top]", (Release.new(1)..Release.new(2)).size)
          assert_type("non-negative-int", (Money.new..Money.new).size)
          assert_type("non-negative-int", (Computed.new..Computed.new).size)
          assert_type("non-negative-int", (Vendored.new..Vendored.new).size)
        end
      end
    RUBY
  end

  let(:project_sig) do
    <<~RBS
      class Probe
        def project: () -> String
        def classes: () -> void
      end
    RBS
  end

  let(:unknown_source) do
    <<~RUBY
      class Probe
        def step(page, total)
          out = []
          0.step(total - 1, page.size) do |x|
            row = x + 1
            out << row if row.odd? # [1, 3] for (1..2), 4
          end
          out
        end

        def bar(page)
          first = ("-" * (page.size + 1))[0]
          first.upcase # "-"
        end
      end
    RUBY
  end

  let(:unknown_sig) do
    <<~RBS
      class Probe
        def step: (Range[untyped] page, Integer total) -> Array[Integer]
        def bar: (Range[untyped] page) -> String
      end
    RBS
  end

  let(:integer_source) do
    <<~RUBY
      require "rigor/testing"
      include Rigor::Testing

      class Probe
        def ints(n, range, raw)
          assert_type("3", (1..3).size) # 3
          assert_type("non-negative-int", (1..n).size)
          assert_type("non-negative-int", range.size)
          assert_type("non-negative-int", raw.size)
          assert_type("Infinity", (1..).size) # Infinity
          raw.size.no_such_method
        end
      end
    RUBY
  end

  let(:integer_sig) do
    <<~RBS
      class Probe
        def ints: (Integer n, Range[Integer] range, Range[untyped] raw) -> void
      end
    RBS
  end

  it "does not fold a nil test on the size of a range that does not count, and still reports a control" do
    expect(messages(uncounted_source, uncounted_sig)).to eq(["25: call.undefined-method"])
  end

  it "reads a project class that is no Numeric as one that does not count" do
    expect(messages(project_source, project_sig)).to eq([])
  end

  it "adds no report where the element type is unknown" do
    expect(messages(unknown_source, unknown_sig)).to eq([])
  end

  it "keeps a non-nil Integer for a range that may count and reports a wrong method on it" do
    expect(messages(integer_source, integer_sig)).to eq(["11: call.undefined-method"])
  end
end
