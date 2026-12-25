# frozen_string_literal: true

# Issues #1691 and #1718 — Ruby 4.1's new core methods resolve through `data/core_overlay/`.
#
# No rbs release through 4.2 declares them, so correct 4.1 code reported `call.undefined-method`. The fixture calls
# every one, and its `assert_type` lines pin a representative subset of the declared returns. The controls below keep
# the silence honest: a misspelt name and a wrong arity on the same receivers still report, so the fixture is not
# quiet because a class degraded to `Dynamic[top]`.

require "spec_helper"
require_relative "support/fixture_harness"

RSpec.describe "Ruby 4.1 core methods (#1691, #1718)" do
  let(:harness) { Rigor::IntegrationSupport::FixtureHarness.new("ruby41_core_methods") }

  # The harness has no `pre_eval:`, so the toplevel `assert_type` helper itself reads as unresolved; that row is the
  # harness's, not the fixture's. A toplevel `autoload_relative` that failed to resolve would report under the same
  # rule, which is why the filter names the helper rather than the rule.
  # rbs 4.4.0 declares `Range#clamp` with generic arms alone, whose element Rigor reads as `Dynamic[top] | Integer` for
  # a `Range[Integer]`. `data/core_overlay/range_clamp.rbs` (rbs < 4.4) keeps `Range[Integer]` for two bounds of that
  # type and answers `Range[Dynamic[top]]` for the range form (#4199). So on 4.4 the fixture's three assertions on the
  # method are the only rows.
  let(:clamp_losses) do
    next [] if Gem::Version.new(RBS::VERSION) < Gem::Version.new("4.4")

    %w[Range[Integer] Range[Integer] Range[Dynamic[top]]].map do |expected|
      "assert.type-mismatch: assert_type mismatch: expected \"#{expected}\", got \"Range[Dynamic[top] | Integer]\""
    end
  end

  it "reports nothing but rbs 4.4's clamp precision loss on a fixture that calls every new method" do
    reported = harness.diagnostics.reject do |d|
      d.qualified_rule == "call.unresolved-toplevel" && d.message.include?("`assert_type`")
    end
    expect(reported.map { |d| "#{d.qualified_rule}: #{d.message}" }).to eq(clamp_losses)
  end

  # Issue #4199 — CRuby 4.1 puts the argument's bounds into the result, so the range form cannot answer the
  # receiver's element type. The suite's interpreter (4.0) has no `Range#clamp`, so these are not run under Ruby.
  describe "Range#clamp with a range argument (#4199)", type: :runner do
    let(:range_form) do
      Gem::Version.new(RBS::VERSION) < Gem::Version.new("4.4") ? "Range[Dynamic[top]]" : "Range[Dynamic[top] | Integer]"
    end

    # The overlay keeps an argument of unknown type `Dynamic`; rbs 4.4.0 has one one-argument arm.
    let(:untyped_form) do
      upstream = Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4")
      upstream ? "Range[Dynamic[top] | Integer]" : "Dynamic[Dynamic[top] | Range[Dynamic[top]]]"
    end

    def probe(body, members: "")
      signature = <<~RBS
        class A
          def m: (Range[Integer] r, Range[untyped] ru, untyped u, Float? f, Range[Float] rf, Integer? lo, Integer? hi,
                  Range[Integer]? rnil, _Bounds duck, Object obj,
                  Enumerable[Integer] en) -> void
          def ret3: (Range[Integer?] r, untyped u) -> Range[Integer]
          def low: (Range[Integer] ri, untyped u) -> Integer
        end

        module Sink
          def self.take_int: (Integer i) -> void
        end

        interface _Bounds
          def begin: () -> Integer
          def end: () -> Integer
          def exclude_end?: () -> bool
        end
      RBS
      analyze(<<~RUBY, sig: { "a.rbs" => signature })
        require "rigor/testing"
        include Rigor::Testing

        class A
          def m(r, ru, u, f, rf, lo, hi, rnil, duck, obj, en)
        #{body.gsub(/^/, '    ')}
          end
        #{members}
        end
      RUBY
    end

    def dumps(result)
      result.diagnostics.filter_map { |d| d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type") }
    end

    # Every severity: a `def.return-type-mismatch` is a warning.
    def reports(result)
      result.diagnostics.map { |d| "#{d.qualified_rule}: #{d.message}" }
    end

    def errors(result)
      result.diagnostics.select(&:error?).map { |d| "#{d.qualified_rule}: #{d.message}" }
    end

    it "does not answer the receiver's element type for any range argument, typed or not" do
      result = probe(<<~RUBY)
        dump_type(r.clamp(ru))
        dump_type(r.clamp(u..5))
        dump_type(r.clamp(2..5))
        dump_type(r.clamp(1.0..2.0))
        dump_type(r.clamp(u))
        r.clamp(ru).begin.nan?
        r.clamp(u..5).begin.nan?
      RUBY
      expect(dumps(result)).to eq([*Array.new(4, range_form), untyped_form])
      expect(errors(result)).to be_empty
    end

    # The overlay's own answers. rbs 4.4.0's `Range[E | T]` declaration reports the nilable receiver (#4299).
    describe "on rbs < 4.4", unless: Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4") do
      it "brings no nil from a nilable receiver into a one-argument result" do
        result = probe(<<~RUBY, members: "  def ret3(r, u) = r.clamp(u)")
          (1..hi).clamp(u).each { |v| v + 1 }
          (1..hi).clamp(1.0..2.0).each { |v| v + 1 }
          (lo..hi).clamp(u).to_a.map { |v| v.succ }
        RUBY
        expect(reports(result)).to be_empty
      end

      it "does not answer the receiver's element type for untyped two-argument bounds" do
        result = probe(<<~RUBY)
          r.clamp(u, u).begin.nan?
          r.clamp(u, 5).begin.nan?
        RUBY
        expect(errors(result)).to be_empty
      end

      it "keeps the result Dynamic for an argument of unknown type" do
        result = probe(<<~RUBY, members: "  def low(ri, u) = ri.clamp(u).min")
          Sink.take_int(r.clamp(u).min)
          r.clamp(u).find { |v| v > 1 }.succ
          r.clamp(u).minmax.first.succ
          rnil&.clamp(u).each { |v| v + 1 }
          Sink.take_int(r.clamp(duck).min)
          Sink.take_int(r.clamp(en).min)
          r.clamp(u).no_such_method
        RUBY
        expect(reports(result)).to be_empty
      end

      # An `Object` argument matches the range arm only in part, so the arms' order decides what it reads: with the
      # `(untyped)` arm first, the `Range` part is lost.
      it "keeps both one-argument answers for an argument that may or may not be a Range" do
        expect(dumps(probe("dump_type(r.clamp(obj))"))).to eq(["Dynamic[top] | Range[Dynamic[top]]"])
      end

      # The two range-argument lines are guards. The two-argument lines fail if either two-argument arm is made generic.
      it "brings no nil element from a nil end of the range or a nil bound" do
        result = probe(<<~RUBY)
          r.clamp(f..f).each { |v| v + 1 }
          r.clamp(nil..5).each { |v| v + 1 }
          r.clamp(f, f).each { |v| v + 1 }
          r.clamp(nil, 5).each { |v| v + 1 }
          rf.clamp(nil, 5).each { |v| v + 1 }
        RUBY
        expect(errors(result)).to be_empty
      end
    end

    it "still reports a method Range does not have" do
      expect(errors(probe("r.clamp(2..5).no_such_method"))).to eq(
        ["call.undefined-method: undefined method `no_such_method' for #{range_form}"]
      )
    end
  end

  # The argument check over rbs 4.4's two `bit_count` arms admits any argument where the wider arm spells a
  # parameter `Integer?` (#4189).
  it "still reports a wrong argument to IO::Buffer#bit_count", type: :runner do
    result = analyze(%(IO::Buffer.new(8).bit_count("x")\nIO::Buffer.new(8).bit_count(0, 1.5)\n))
    expect(result.diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule] }).to eq(
      [[1, "call.argument-type-mismatch"], [2, "call.argument-type-mismatch"]]
    )
  end

  # The bit operations rewrite the receiver in place, so a String literal must not outlive them: `s == "\xAA"` after
  # `s.bit_set(0)` would otherwise fold always-truthy on correct code. Each mutator is paired with a non-mutating call
  # in the same position that keeps the literal, so a seam that stopped folding altogether cannot pass. The calls are
  # not run under Ruby here: the suite's interpreter (4.0) does not define them.
  describe "the in-place bit operations", type: :runner do
    def dumped_types(source)
      analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics.filter_map do |d|
        d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type")
      end
    end

    {
      "bit_set(0)" => "bit_get(0)",
      "bit_clear(0, 4)" => "bit_set?(0)",
      "bit_flip(0..3)" => "bit_count",
      "bit_put(0, 1)" => "bit_index(1)",
      "bitwise_not!" => "bitwise_not",
      'bitwise_and!("\\x0F")' => 'bitwise_and("\\x0F")',
      'bitwise_or!("\\x0F")' => 'bitwise_or("\\x0F")',
      'bitwise_xor!("\\x0F")' => 'bitwise_xor("\\x0F")'
    }.each do |mutator, sibling|
      it "widens a literal under `#{mutator}`, and keeps it under `#{sibling}`" do
        expect(dumped_types(<<~RUBY)).to eq(["String", '"ab"'])
          s = +"ab"
          s.#{mutator}
          dump_type(s)
          t = +"ab"
          t.#{sibling}
          dump_type(t)
        RUBY
      end
    end
  end

  describe "controls", type: :runner do
    def error_rules(source)
      analyze(source).diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule] }
    end

    it "still reports a misspelt or mis-called method on the same receivers" do
      expect(error_rules(<<~RUBY)).to eq(
        5.bit_counts
        "x".bitwise_and
        (1..2).clampp(1, 2)
        Comparable.descendantz
        ENV.fetch_valuez("A")
        IO::Buffer.new(8).bit_countz
        IO::Buffer.new(8).bit_count(0, 4, 1)
        GC.start(1)
        ObjectSpace.garbage_collect(1)
      RUBY
        [[1, "call.undefined-method"], [2, "call.wrong-arity"], [3, "call.undefined-method"],
         [4, "call.undefined-method"], [5, "call.undefined-method"], [6, "call.undefined-method"],
         [7, "call.wrong-arity"], [8, "call.wrong-arity"], [9, "call.wrong-arity"]]
      )
    end
  end
end
