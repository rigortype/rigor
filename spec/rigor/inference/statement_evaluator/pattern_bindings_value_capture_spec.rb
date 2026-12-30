# frozen_string_literal: true

require "spec_helper"

# Issue #4344 — `===` does not make the captured value the pattern: `(1..) => n` binds what the range covers. The
# capture keeps the pattern's type and takes a mark that only withholds reports. Each row's comment gives what Ruby 4.0
# answers.
RSpec.describe Rigor::Inference::StatementEvaluator::PatternBindings, type: :runner do
  def diagnostics(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
  end

  def dumps(source)
    diagnostics(source).filter_map { |d| d.message.delete_prefix("dump_type: ") if d.rule == "dump.type" }
  end

  def rules(source)
    diagnostics(source).select { |d| d.severity == :error || d.rule.start_with?("flow.") }.map(&:rule)
  end

  def clause(pattern, body) = "def f(v)\n  case v\n  in #{pattern} then #{body}\n  else 0\n  end\nend\n"

  it "reports nothing on the programs of the issue" do
    # a({ s: 250 }) => 251, b(5) => 6, c(5) => 6, d => false
    expect(rules(<<~RUBY)).to eq([])
      def a(v) = case v; in { s: 200..299 => c } then c + 1; else 0; end
      def b(v) = case v; in (1..) => n then n + 1; else 0; end
      def c(v) = case v; in ->(x) { x.is_a?(Integer) } => n then n + 1; else 0; end
      def d
        v = 1.0
        case v
        in 1 => n then n.nan?
        else 0
        end
      end
      def e(v)
        v => 1.. => n
        n + 1
      end
    RUBY
  end

  [
    "1", "1.5", "2r", "1i", "1..", "..9", "1.0..2.0", '"a".."z"', "->(x) { x }", "404 | 500", "1.. | nil",
    "String | 1", "(1..)", "((1))", "(Integer | 1.0)", "[1..]", "{ k: 1.. }"
  ].each do |pattern|
    it "withholds a report on a capture over `#{pattern}`" do
      capture = pattern.start_with?("[") ? "[1.. => n]" : pattern
      capture = "{ k: 1.. => n }" if pattern.start_with?("{")
      capture += " => n" unless capture.include?("=> n")
      expect(rules(clause(capture, "n.frobnicate"))).to eq([])
    end
  end

  it "keeps the type the pattern gives" do
    source = <<~RUBY
      def f(v)
        v => 1.. => n
        dump_type(n)
        v => 1 => m
        dump_type(m)
      end
    RUBY
    expect(dumps(source)).to eq(["1..", "1"])
  end

  it "withholds it through `in` as a predicate, in a later statement and on a value bound from the capture" do
    expect(rules(<<~RUBY)).to eq([])
      def f(v)
        n.frobnicate if v in 1.. => n
        m = n
        m.frobnicate
      end
    RUBY
  end

  it "reports again once the name is written" do
    expect(rules(<<~RUBY)).to eq(["call.undefined-method"])
      def f(v)
        v => 1.. => n
        n = 1
        n.frobnicate
      end
    RUBY
  end

  it "withholds an argument mismatch and a possible `nil` receiver" do
    expect(rules(<<~RUBY)).to eq([])
      def f(v)
        case v
        in 1.. => n then "a" + n
        end
        case v
        in 1.. | nil => m then m.succ
        end
      end
    RUBY
  end

  it "reads no condition on the capture as settled" do
    expect(rules(<<~RUBY)).to eq([])
      def f(v)
        case v
        in 1.. => n then n.is_a?(Range) ? 1 : 2
        end
      end
    RUBY
  end

  it "calls no clause over the capture unreachable" do
    expect(rules(<<~RUBY)).to eq([])
      def f(v)
        case v
        in 1 => n
          case n
          when String then 1
          else 2
          end
        end
      end
    RUBY
  end

  # The flow rules decline too: the type is the pattern's, so what it settles Ruby may decide the other way. Each row
  # was reported falsely without the mark. `1 => c` also binds `1.0`, and `(1..) => c` binds `200`.
  {
    "200..299" => ["200 == c", "c === 200"],
    "1" => ["c.integer?", 'c.to_s == "1"'],
    "1.0" => ["c.eql?(1)", "c.integer?"],
    "(1..)" => ["200 == c", "1 == c"],
    '"a".."z"' => ["c.size == 1"],
    "/x/" => ['c == "x"']
  }.each do |pattern, conditions|
    conditions.each do |condition|
      it "reads `#{condition}` on a capture over `#{pattern}` as open" do
        expect(rules(clause("#{pattern} => c", "(#{condition} ? 1 : 2)"))).to eq([])
      end
    end
  end

  [
    ["200..299", "Integer"], ["200..299", "Range"], ["1", "Float"], ["(1..)", "Range"], ['"a".."z"', "String"],
    ["/x/", "String"], ["->(x) { x }", "Proc"]
  ].each do |pattern, class_name|
    it "calls no `when #{class_name}` or `else` unreachable over a capture of `#{pattern}`" do
      expect(rules(clause("#{pattern} => c", "case c when #{class_name} then 1 else 2 end"))).to eq([])
    end
  end

  it "still reports on a capture whose pattern's type is the value's" do
    expect(rules(clause("Integer => n", "n.frobnicate"))).to eq(["call.undefined-method"])
    expect(rules(clause('"a" => n', "n.frobnicate"))).to eq(["call.undefined-method"])
  end
end
