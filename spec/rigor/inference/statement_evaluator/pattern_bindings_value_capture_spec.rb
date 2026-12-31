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
    "1", "1.5", "1..", "..9", "1.0..2.0", '"a".."z"', "->(x) { x }", "/x\#{v}/", "404 | 500", "String | 1", "(1..)",
    "((1))", "[1..]", "{ k: 1.. }"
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

  it "withholds an argument mismatch" do
    expect(rules(clause("->(x) { x } => n", "[3, 4][n]"))).to eq([])
  end

  # One program per side of an alternation: `nil` is not a value pattern, so only the other side marks the name.
  ["1 | nil", "nil | 1"].each do |pattern|
    it "withholds a possible `nil` receiver on a capture over `#{pattern}`" do
      expect(rules(clause("#{pattern} => m", "m.succ"))).to eq([])
    end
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
    ["/x/", "String"], ["->(x) { x }", "Proc"], ["2r", "String"], ["1i", "String"]
  ].each do |pattern, class_name|
    it "calls no `when #{class_name}` or `else` unreachable over a capture of `#{pattern}`" do
      expect(rules(clause("#{pattern} => c", "case c when #{class_name} then 1 else 2 end"))).to eq([])
    end
  end

  # A pattern on the right side of a multiple assignment marks what it captures, evaluated as a statement or not, an
  # outer local a block there writes included.
  [
    "x, y = (v in 1.. => n), 2",
    "x, y = *[(v in 1.. => n)]",
    "x, y = { k: (v in 1.. => n) }, 2",
    "x, y = (case v; in 1.. => n then n end), 2",
    "n = nil\n  x, y = [1].map { v => 1.. => n }, 2"
  ].each do |assignment|
    it "keeps the mark of a capture in `#{assignment}`" do
      expect(rules("def f(v, o)\n  #{assignment}\n  n.frobnicate\n end\n")).to eq([])
    end
  end

  it "marks an outer local a lambda inside a pattern writes" do
    source = "def f(v)\n  n = nil\n  v => ->(w) { w in 1.. => n } => m\n  n.frobnicate\nend\n"
    expect(rules(source)).to eq([])
  end

  # Ruby has written the name, or never bound it, where it is read, so each report is true.
  {
    "a block's own local" => "n = 5\n  x, y = foo { |w; n| w => 1.. => n }, 2",
    "a lambda's parameter" => "n = 5\n  x, y = ->(n) { v => 1.. => n }, 2",
    "a target the assignment writes" => "x, n = (v in 1.. => n), 5",
    "a nested target it writes" => "(x, n), y = [1, (v in 1.. => n)], 2",
    "a splat target it writes" => "x, *n = (v in 1.. => n), 5",
    "a target after a splat that it writes" => "*x, n = (v in 1.. => n), 5",
    "a lambda inside a pattern" => "n = 5\n  v => ->(w; n) { w in 1.. => n } => m",
    "a block inside a pattern" => "n = 5\n  v => ^(foo { |w; n| w => 1.. => n }) => m",
    "a method inside a pattern" => "n = 5\n  v => ^(def g = (1 in 1.. => n)) => m"
  }.each do |name, body|
    it "leaves no mark on #{name}" do
      source = "def foo(*) = yield(5)\ndef f(v)\n  #{body}\n  n.frobnicate\nend\n"
      expect(rules(source)).to eq(["call.undefined-method"])
    end
  end

  it "still reports on a capture whose pattern's type is the value's" do
    expect(rules(clause("Integer => n", "n.frobnicate"))).to eq(["call.undefined-method"])
    expect(rules(clause('"a" => n', "n.frobnicate"))).to eq(["call.undefined-method"])
  end
end
