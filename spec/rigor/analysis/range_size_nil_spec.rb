# frozen_string_literal: true

require "spec_helper"
require "support/runner_helpers"

# Issue #4315 — `Range#size` is `nil` for a range that does not count. The size keeps the type `non-negative-int`, and
# unless the element type is a core number class the call takes a mark that only the two condition reports read.
RSpec.describe "Range#size at check level (#4315)" do
  include RunnerHelpers

  def messages(source, sig)
    result = analyze(source, sig: { "probe.rbs" => sig })
    result.diagnostics.reject { |d| d.rule.start_with?("rbs.coverage") }.map { |d| "#{d.line}: #{d.rule}" }
  end

  # A report on each line a source comments "folds" or "unreachable".
  def expected(source)
    rules = { "# folds" => "flow.always-truthy-condition", "# unreachable" => "flow.unreachable-clause" }
    source.lines.each_with_index.filter_map do |line, index|
      tag = rules.keys.find { |comment| line.include?(comment) }
      "#{index + 1}: #{rules[tag]}" if tag
    end
  end

  # Ruby answers `nil` for the size of each of these ranges but the Integer ones. `Cents` is a `Numeric` that Ruby
  # steps with `succ` and does not count.
  let(:condition_source) do
    <<~RUBY
      require "date"
      Base = Numeric
      class Cents < Base
        attr_reader :value

        def initialize(value) = (@value = value)
        def <=>(other) = value <=> other.value
        def succ = Cents.new(value + 1)
      end

      class Probe
        def cents(from, to)
          known = !(from..to).size.nil? # false
          known ? "sized" : "unsized"
        end

        def dates(from, to)
          known = !(from..to).size.nil? # false
          known ? "sized" : "unsized"
        end

        def local(from, to)
          n = (from..to).size
          known = n.nil?
          known ? "unsized" : "sized"
        end

        def copy(from, to)
          n = (from..to).size
          m = n
          known = !m.nil?
          known ? "sized" : "unsized"
        end

        def instance(from, to)
          @n = (from..to).size
          known = !@n.nil?
          known ? "sized" : "unsized"
        end

        def written(from, to)
          known = !(n = (from..to).size).nil?
          known ? n : 0
        end

        def written_instance(from, to)
          known = !(@w = (from..to).size).nil?
          known ? @w : 0
        end

        def parenthesised(from, to)
          n = (from..to).size
          known = !(n).nil?
          known ? "sized" : "unsized"
        end

        def joined(flag, from, to)
          n = flag ? nil : 0
          n = (from..to).size if flag
          known = !n.nil?
          known ? "sized" : "unsized"
        end

        def clauses(from, to)
          n = (from..to).size
          known = !n.nil?
          case known
          when true then "sized"
          else "unsized"
          end
        end

        def counted(from, to)
          n = (from..to).size
          known = !n.nil?
          known ? 1 : 2 # folds
        end

        def counted_clauses(from, to)
          n = (from..to).size
          known = !n.nil?
          case known
          when true then "sized"
          else "unsized" # unreachable
          end
        end

        def control
          known = !"x".size.nil?
          known ? 1 : 2 # folds
        end
      end
    RUBY
  end

  let(:condition_sig) do
    uncounted = %w[dates local copy instance written written_instance parenthesised clauses]
    <<~RBS
      class Probe
        def cents: (Cents from, Cents to) -> String
      #{uncounted.map { |name| "  def #{name}: (Date from, Date to) -> (String | Integer)" }.join("\n")}
        def joined: (bool flag, Date from, Date to) -> String
        def counted: (Integer from, Integer to) -> Integer
        def counted_clauses: (Integer from, Integer to) -> String
        def control: () -> Integer
      end
    RBS
  end

  # What an unmarked size types each of these as: no type and no live arm may move from that, so none reports.
  let(:typing_source) do
    <<~RUBY
      class Probe
        def arm(from, to)
          (from..to).size.nil? ? "a" : 5
        end

        def local_arm(from, to)
          n = (from..to).size
          n.nil? ? "a" : 5
        end

        def conjunction(from, to)
          (from..to).size.nil? && "x"
        end

        def local_conjunction(from, to)
          n = (from..to).size
          n.nil? && "x"
        end

        def instance_arm(from, to)
          @n = (from..to).size
          @n.nil? ? "a" : 5
        end

        def disjunction(from, to)
          n = (from..to).size
          !n.nil? || "x"
        end

        def clause(from, to)
          n = (from..to).size
          [case n.nil? when false then 5 else "a" end]
        end
      end
    RUBY
  end

  let(:typing_sig) do
    <<~RBS
      class Probe
        def arm: (String from, String to) -> Integer
        def local_arm: (String from, String to) -> Integer
        def conjunction: (String from, String to) -> bool
        def local_conjunction: (String from, String to) -> bool
        def instance_arm: (String from, String to) -> Integer
        def disjunction: (String from, String to) -> bool
        def clause: (String from, String to) -> Array[Integer]
      end
    RBS
  end

  # Each runs under Ruby with the range named: a range that counts beside one that does not, a `nil` size with a
  # fallback, and `length` on an Array.
  let(:calculation_source) do
    <<~RUBY
      class Probe
        def union(page, total)
          bar = "-" * (page.size + 1) # 1..3
          first = bar[0]
          first.upcase # "-"
          out = []
          0.step(total - 1, page.size) do |x|
            row = x + 1
            out << row if row.odd? # [1]
          end
          out
        end

        def fallbacks(from, to)
          a = "-" * (((from..to).size || 0) + 1) # "-" for "a", "c"
          b = "-" * ((from..to).size.to_i + 1) # "-"
          n = (from..to).size || (from..to).count # 3
          a[0].upcase + b[0].upcase + ("-" * n)[0].upcase # "---"
        end

        def early(from, to)
          n = (from..to).size
          return "" unless n # "" for "a", "c"

          ("-" * n)[0].upcase
        end

        def lengths(items)
          ("-" * (items.length + 1))[0].upcase # "-" for [1]
        end
      end
    RUBY
  end

  let(:calculation_sig) do
    <<~RBS
      class Probe
        def union: (Range[Integer | String] page, Integer total) -> Array[Integer]
        def fallbacks: (String from, String to) -> String
        def early: (String from, String to) -> String
        def lengths: (Range[String] | Array[Integer] items) -> String
      end
    RBS
  end

  it "reports no condition on the size of a range that may not count, and still reports one that counts" do
    expect(messages(condition_source, condition_sig)).to match_array(expected(condition_source))
  end

  it "moves no type and no live arm" do
    expect(messages(typing_source, typing_sig)).to eq([])
  end

  it "adds no report to a calculation with the size" do
    expect(messages(calculation_source, calculation_sig)).to eq([])
  end
end
