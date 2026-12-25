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

  it "reads an unknown subject as `Dynamic[top]` under a range, a lambda, a regexp or a number" do
    patterns = ["200..299", "(1..)", "(..9)", "->(x) { x.is_a?(Integer) }", "/a/", "1", "-1", "1.0", "1r"]
    expect(patterns.map { |pattern| unknown(pattern) }).to all(eq(["Dynamic[top]"]))
  end

  it "reads the matched value where the subject is known" do
    expect(known("250", "200..299")).to eq(["250"])
    expect(known("1.0", "1")).to eq(["1.0"])
    expect(known('"cat"', "/a/")).to eq(['"cat"'])
    expect(known("2", "->(x) { x.is_a?(Integer) }")).to eq(["2"])
  end

  it "reads `nil`, `true`, `false`, a Symbol and a String literal as the literal" do
    patterns = ["nil", "true", "false", ":a", '"x"']
    expect(patterns.map { |pattern| unknown(pattern) }).to eq([["nil"], ["true"], ["false"], [":a"], ['"x"']])
  end

  it "reads a class pattern and a constant that holds a Range as before" do
    expect(unknown("Integer")).to eq(["Integer"])
    expect(types(<<~RUBY)).to eq(["Dynamic[top]"])
      require "rigor/testing"
      LIMITS = (1..9)
      v = 2
      case v
      in LIMITS => n then dump_type(n)
      end
    RUBY
  end

  it "reads an alternation as the union of its sides" do
    expect(unknown("1 | 2")).to eq(["Dynamic[top]"])
    expect(unknown(":a | :b")).to eq([":a | :b"])
    expect(known("2", "1 | 2")).to eq(["2"])
  end

  it "reads the element at the capture's position in an array, hash, find and nested pattern" do
    expect(types(<<~RUBY)).to eq(%w[5 6 7 8 9])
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
      case 9
      in Integer => _i
        9 => 1.. => e
        dump_type(e)
      end
    RUBY
  end

  it "reads the matched value past `=>` and `in`" do
    expect(types(<<~RUBY)).to eq(["Dynamic[top]", "Dynamic[top]"])
      require "rigor/testing"
      def f(v)
        v => 1.. => n
        dump_type(n)
      end
      def g(v)
        dump_type(m) if v in 1.. => m
      end
    RUBY
  end

  it "reports nothing on the issue's five programs" do
    expect(reports(<<~RUBY)).to eq([])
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
end
