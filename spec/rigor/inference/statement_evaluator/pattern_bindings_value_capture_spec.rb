# frozen_string_literal: true

require "spec_helper"

# Issue #4344 — a capture over a value pattern (`200..299 => c`) binds what Ruby binds, the matched value, not the
# pattern it was compared with by `===`.
RSpec.describe Rigor::Inference::StatementEvaluator::PatternBindings, type: :runner do
  def reports(source) = analyze(source).diagnostics.map { |d| [d.rule, d.message] }

  def types(source)
    reports(source).filter_map { |rule, message| message.delete_prefix("dump_type: ") if rule == "dump.type" }
  end

  # The types `n` reads in `in <pattern> => n`, over a parameter nothing is known of.
  def unknown(pattern)
    types(<<~RUBY)
      require "rigor/testing"
      def f(v)
        case v
        in #{pattern} => n then dump_type(n)
        end
      end
    RUBY
  end

  # The types `n` reads in `in <pattern> => n`, over a subject known to be `subject`.
  def known(subject, pattern)
    types(<<~RUBY)
      require "rigor/testing"
      v = #{subject}
      case v
      in #{pattern} => n then dump_type(n)
      end
    RUBY
  end

  # The issue's five programs. Ruby runs each.
  def issue_programs
    <<~RUBY
      def status(v)
        case v
        in { s: 200..299 => c } then c + 1
        else 0
        end
      end
      def endless(v)
        case v
        in (1..) => n then n + 1
        else 0
        end
      end
      def lambda_pattern(v)
        case v
        in ->(x) { x.is_a?(Integer) } => n then n + 1
        else 0
        end
      end
      def number(v)
        case v
        in 1 => n then n.nan?
        else 0
        end
      end
      def required(v)
        v => 1.. => n
        n + 1
      end
    RUBY
  end

  def range_patterns
    ["200..299", "(1..)", "(..9)", "->(x) { x.is_a?(Integer) }", "/a/", "/a\#{1}/", "1", "-1", "1.0", "1r"]
  end

  it "reads a range, a lambda, a regexp or a number as `Dynamic[top]`" do
    expect(range_patterns.map { |pattern| unknown(pattern) }).to all(eq(["Dynamic[top]"]))
  end

  it "reads them as `Dynamic[top]` whatever the subject is known to be" do
    pairs = [["250", "200..299"], ["1.0", "1"], ['"cat"', "/a/"], ["2", "->(x) { x.is_a?(Integer) }"]]
    expect(pairs.map { |subject, pattern| known(subject, pattern) }).to all(eq(["Dynamic[top]"]))
  end

  it "reads `nil`, `true`, `false`, a Symbol and a String literal as the literal" do
    patterns = ["nil", "true", "false", ":a", '"x"']
    expect(patterns.map { |pattern| unknown(pattern) }).to eq([["nil"], ["true"], ["false"], [":a"], ['"x"']])
  end

  it "reads a class pattern as its instances" do
    expect(unknown("Integer")).to eq(["Integer"])
  end

  it "reads a constant that holds a Range as `Dynamic[top]`" do
    expect(types(<<~RUBY)).to eq(["Dynamic[top]"])
      require "rigor/testing"
      LIMITS = (1..9)
      v = 2
      case v
      in LIMITS => n then dump_type(n)
      end
    RUBY
  end

  it "reads a pinned expression as the subject" do
    expect(types(<<~RUBY)).to eq(["2"])
      require "rigor/testing"
      v = 2
      case v
      in ^v => n then dump_type(n)
      end
    RUBY
  end

  it "reads an alternation as the union of its sides, or as unknown when one side is" do
    expect(unknown("1 | 2")).to eq(["Dynamic[top]"])
    expect(unknown(":a | :b")).to eq([":a | :b"])
    expect(unknown("1.. | nil")).to eq(["Dynamic[top]"])
    expect(unknown("Integer | 1.0")).to eq(["Dynamic[top]"])
  end

  it "reports no possible `nil` on an alternation with a `nil` side" do
    expect(reports(<<~RUBY)).to eq([])
      v = 2
      case v
      in 1.. | nil => n then n.succ
      end
    RUBY
  end

  def other_literals
    <<~'RUBY'
      require "rigor/testing"
      class Sample
        def self.check(v)
          case v
          in self => a then dump_type(a)
          in __FILE__ => b then dump_type(b)
          in "x#{1}" => c then dump_type(c)
          in :"y#{1}" => d then dump_type(d)
          end
        end
      end
    RUBY
  end

  it "reads `self`, `__FILE__` and an interpolated String or Symbol as they evaluate" do
    expect(types(other_literals)).to eq(%w[Sample non-empty-string String Symbol])
  end

  def positions
    <<~RUBY
      require "rigor/testing"
      case [5]
      in [1.. => a] then dump_type(a)
      end
      case { k: 6 }
      in { k: 1.. => b } then dump_type(b)
      end
      case [7]
      in [*, 1.. => c, *] then dump_type(c)
      end
      case { a: [8] }
      in { a: [1.. => d] } then dump_type(d)
      end
      def f(v)
        v => 1.. => e
        dump_type(e)
      end
      def g(v)
        dump_type(m) if v in 1.. => m
      end
    RUBY
  end

  it "reads the same in an array, hash, find and nested pattern, and past `=>` and `in`" do
    expect(types(positions)).to eq(["Dynamic[top]"] * 6)
  end

  it "reports nothing on the issue's five programs" do
    expect(reports(issue_programs)).to eq([])
  end
end
