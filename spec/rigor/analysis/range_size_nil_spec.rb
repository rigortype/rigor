# frozen_string_literal: true

require "spec_helper"
require "support/runner_helpers"

# Issue #4315 — `Range#size` is `nil` for a range that does not count. The size keeps the type `non-negative-int` and
# takes an optimistic mark unless the element type is known to be a `Numeric`, so a nil test on it is not reported.
RSpec.describe "Range#size at check level (#4315)" do
  include RunnerHelpers

  def messages(source, sig)
    result = analyze(source, sig: { "probe.rbs" => sig })
    result.diagnostics.reject { |d| d.rule.start_with?("rbs.coverage") }.map { |d| "#{d.line}: #{d.rule}" }
  end

  # A return mismatch on each line a source comments "mismatch", a condition report on each it comments "folds".
  def expected(source)
    rules = { "# mismatch" => "def.return-type-mismatch", "# folds" => "flow.always-truthy-condition" }
    source.lines.each_with_index.filter_map do |line, index|
      tag = rules.keys.find { |comment| line.include?(comment) }
      "#{index + 1}: #{rules[tag]}" if tag
    end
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

  # Every method is declared `-> Integer`, so the mark its size takes shows in two places. The lookup's keeps the
  # `"a"` arm (a return mismatch, true under Ruby) and reports no condition; no mark drops the arm and reports
  # `known`; a derived one drops the arm and reports nothing. `Meters`, `Marker` and `Stubbed` are named in the
  # signature and declared in no RBS.
  let(:kinds_source) do
    deep = (1..105).map { |i| "class Deep#{i} < Deep#{i - 1}; end" }.join("\n")
    <<~RUBY
      class Version
        include Comparable
        def <=>(other) = 0
        def succ = Version.new
      end
      class Release < Version; end
      class Plain < Object; end
      class Meters < Numeric; end
      class Money < Numeric; end
      module Marker; end
      class Computed < Kernel.const_get(:Object); end
      class Vendored < SomeGem::Base; end
      class Stubbed < SomeGem::Base; end
      class Deep0; end
      #{deep}

      class Probe
        def version # mismatch
          n = (Version.new..Version.new).size
          known = !n.nil?
          known ? 1 : 2
          n.nil? ? "a" : 3
        end

        def release # mismatch
          n = (Release.new..Release.new).size
          known = !n.nil?
          known ? 1 : 2
          n.nil? ? "a" : 3
        end

        def plain # mismatch
          n = (Plain.new..Plain.new).size
          known = !n.nil?
          known ? 1 : 2
          n.nil? ? "a" : 3
        end

        def meters(r)
          n = r.size
          known = !n.nil?
          known ? 1 : 2 # folds
          n.nil? ? "a" : 3
        end

        def money
          n = (Money.new..Money.new).size
          known = !n.nil?
          known ? 1 : 2 # folds
          n.nil? ? "a" : 3
        end

        def marker(r)
          n = r.size
          known = !n.nil?
          known ? 1 : 2
          n.nil? ? "a" : 3
        end

        def computed
          n = (Computed.new..Computed.new).size
          known = !n.nil?
          known ? 1 : 2
          n.nil? ? "a" : 3
        end

        def vendored
          n = (Vendored.new..Vendored.new).size
          known = !n.nil?
          known ? 1 : 2
          n.nil? ? "a" : 3
        end

        def stubbed(r)
          n = r.size
          known = !n.nil?
          known ? 1 : 2
          n.nil? ? "a" : 3
        end

        def deep
          n = (Deep105.new..Deep105.new).size
          known = !n.nil?
          known ? 1 : 2
          n.nil? ? "a" : 3
        end
      end
    RUBY
  end

  let(:kinds_sig) do
    <<~RBS
      class Probe
        def version: () -> Integer
        def release: () -> Integer
        def plain: () -> Integer
        def meters: (Range[Meters] r) -> Integer
        def money: () -> Integer
        def marker: (Range[Marker] r) -> Integer
        def computed: () -> Integer
        def vendored: () -> Integer
        def stubbed: (Range[Stubbed] r) -> Integer
        def deep: () -> Integer
      end
    RBS
  end

  # Ruby answers an Integer or `nil` for each of these by what it is called with.
  let(:open_source) do
    <<~RUBY
      class Probe
        def raw(r)
          n = r.size
          n.nil? ? "a" : 3
        end

        def untyped_ends(r)
          known = !r.size.nil?
          known ? 1 : 2
        end

        def some(r)
          n = r.size
          n.nil? ? "a" : 3
        end

        def literal(from, to)
          known = !(from.to_s..to.to_s).size.nil? # false for two Strings
          known ? 1 : 2
        end

        def local(from, to)
          r = from.to_s..to.to_s
          known = !r.size.nil?
          known ? 1 : 2
        end

        def guarded(r)
          n = r.size
          y = (1 unless n.nil?)
          y.succ # 2
        end
      end
    RUBY
  end

  let(:open_sig) do
    <<~RBS
      class Probe
        def raw: (Range r) -> Integer
        def untyped_ends: (Range[untyped] r) -> Integer
        def some: (Range[Integer | String] r) -> Integer
        def literal: (untyped from, untyped to) -> Integer
        def local: (untyped from, untyped to) -> Integer
        def guarded: (Range[untyped] r) -> Integer
      end
    RBS
  end

  it "does not fold a nil test on the size of a range that does not count, and still reports a control" do
    expect(messages(uncounted_source, uncounted_sig)).to eq(["25: call.undefined-method"])
  end

  it "adds no report to a calculation with the size" do
    expect(messages(calculation_source, calculation_sig)).to eq([])
  end

  it "keeps the nil arm for a project class that is no Numeric, folds for a Numeric, and doubts the rest" do
    expect(messages(kinds_source, kinds_sig)).to match_array(expected(kinds_source))
  end

  it "keeps the nil arm dead and reports no condition where the element type does not settle it" do
    expect(messages(open_source, open_sig)).to eq([])
  end
end
