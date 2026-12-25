# frozen_string_literal: true

require "spec_helper"

require "rigor/inference/match_predicate_edges"
require_relative "../../support/ruby_run"

# Issue #4164 — on the edge of a condition where `expr in pattern` did not match, a name the pattern binds reads what
# the pattern binds or what it read before (`nil` when it was unbound), as a gradual type, unless the subject's type
# proves the match succeeds.
#
# Each example is one program. `ruby:` is what it prints under CRuby, run here with a `dump_type` that prints its
# argument, and is the witness; `types:` is what the engine answers at each `dump_type`, in source order; `reports:`
# is every error or warning the engine raises on it.
RSpec.describe Rigor::Inference::MatchPredicateEdges, type: :runner do
  def expect_program(source, ruby:, types: [], reports: [])
    expect(RubyRun.stdout(source, prelude: "def dump_type(value) = (p value; value)\n").lines(chomp: true)).to eq(ruby)

    header = "require \"rigor/testing\"\ninclude Rigor::Testing\n"
    found = analyze(header + source).diagnostics.sort_by { |d| [d.line, d.column] }
    dumps, others = found.partition { |d| d.rule == "dump.type" }
    expect(dumps.map { |d| d.message.delete_prefix("dump_type: ") }).to eq(types)
    expect(others.reject { |d| d.severity == :info }.map(&:rule)).to eq(reports)
  end

  let(:shapes) do
    <<~RUBY
      def t1(v) = ((v in Integer => y) && y > 0 ? y + 1 : 0)
      def t2(v)
        if (v in Integer => y) && v.odd?
          y + 1
        end
      end
      def t3(v)
        return 0 unless v in Integer => y
        y + 1
      end
      def t4(v)
        return 0 if !(v in Integer => y)
        y + 1
      end
      def t5(v)
        (v in Integer => y) or return 0
        y + 1
      end
      def t6(v)
        ok = v in Integer => y
        ok ? y + 1 : 0
      end
      def t7(v)
        v in [Integer => a, Integer => b]
        a + b
      end
      def t8(v)
        while v in [Integer => h, *rest]
          v = rest
          h + 1
        end
        0
      end
      def t9(v)
        x = (v in {name: String => name}) ? name.upcase : "none"
        x
      end
      def t10(v)
        raise "no" unless v in {name: String => name}
        name.upcase
      end
      def t11(v)
        if v in y
          y
        else
          y
        end
      end
      p t1(3), t2(3), t3(3), t4(3), t5(3), t6(3), t7([1, 2]), t8([1, 2]), t9({name: "a"}), t10({name: "a"}), t11(1)
    RUBY
  end

  let(:unread) do
    <<~RUBY
      class Negator
        def !(value) = value
      end
      def t(c)
        v = c ? 1 : "s"
        unless [(v in Integer => y)].all?
          dump_type(y)
        end
      end
      def u(c)
        v = c ? 1 : "s"
        unless Negator.new.!((v in Integer => y))
          dump_type(y)
        end
      end
      def w(c)
        v = c ? 1 : "s"
        unless (ok = (v in Integer => y))
          dump_type(y)
        end
      end
      def x(c)
        v = c ? 1 : "s"
        unless (v in Integer => y; c)
          dump_type(y)
        end
      end
      t(false)
      u(false)
      w(false)
      x(false)
    RUBY
  end

  # What `shapes` prints under CRuby.
  let(:shapes_output) { %w[4 4 4 4 4 4 3 0].push('"A"', '"A"', "1") }

  describe "an edge the match did not certainly match" do
    let(:typed_uses_sig) do
      { "k.rbs" => "class K\n  @n: Integer\n  def ret: (untyped v) -> Integer\n  " \
                   "def early: (untyped v) -> Integer\n  def use: (untyped v) -> String\n  " \
                   "def takes: (Integer n) -> Integer\nend\n" }
    end
    let(:typed_uses) do
      <<~RUBY
        class K
          def initialize
            @n = 0
          end

          def ret(v)
            if v in Integer => y
            end
            y
          end

          def early(v)
            unless v in Integer => y
              return y
            end
            y
          end

          def use(v)
            if v in Integer => y
            end
            takes(y)
            @n = y
            "n=\#{y}"
          end

          def takes(n) = n

          def other(v)
            if v in [y]
            else
              y.succ
            end
          end

          def disj(v)
            (v in Integer => y) || takes(y)
          end
        end
        k = K.new
        p k.ret(1), k.early(1), k.use(1), k.other([1]), k.disj(1)
      RUBY
    end

    it "reads nil beside the binding after an `if` with no else" do
      expect_program(<<~RUBY, ruby: %w[nil], types: ["Dynamic[Integer?] | Integer"])
        def t(c)
          v = c ? 1 : "s"
          if v in Integer => y
          end
          dump_type(y)
        end
        t(false)
      RUBY
    end

    it "reads nil in the body of an `unless` and the binding alone in its else" do
      expect_program(<<~RUBY, ruby: %w[nil 1], types: ["Dynamic[Integer?]", "Integer"])
        def t(c)
          v = c ? 1 : "s"
          unless v in Integer => y
            dump_type(y)
          else
            dump_type(y)
          end
        end
        t(false)
        t(true)
      RUBY
    end

    it "reads nil in the else of an array pattern, and after the `if`" do
      expect_program(<<~RUBY, ruby: %w[nil nil 1 1], types: ["1", "Dynamic[1?]", "1 | Dynamic[1?]"])
        def t(c)
          v = c ? [1] : "s"
          if v in [y]
            dump_type(y)
          else
            dump_type(y)
          end
          dump_type(y)
        end
        t(false)
        t(true)
      RUBY
    end

    it "reads nil in the right operand of `||` and in a ternary" do
      expect_program(<<~RUBY, ruby: %w[nil nil], types: ["Dynamic[Integer?]", "Dynamic[Integer?]"])
        def t(c)
          v = c ? 1 : "s"
          (v in Integer => y) || dump_type(y)
        end
        def u(c)
          v = c ? 1 : "s"
          (v in Integer => y) ? y : dump_type(y)
        end
        t(false)
        u(false)
      RUBY
    end

    it "reads nil in the branches of a `case` with no subject" do
      expect_program(<<~RUBY, ruby: %w[1 nil], types: ["Integer", "Dynamic[Integer?]"])
        def t(c)
          v = c ? 1 : "s"
          case
          when (v in Integer => y) then dump_type(y)
          else dump_type(y)
          end
        end
        t(true)
        t(false)
      RUBY
    end

    it "keeps the earlier value where the outermost capture certainly failed" do
      expect_program(<<~RUBY, ruby: ['"old"'], types: ['"old"'])
        def t(c)
          v = c ? 1 : "s"
          y = "old"
          if v in Integer => y
          else
            dump_type(y)
          end
        end
        t(false)
      RUBY
    end

    it "keeps the earlier value beside the binding for a target CRuby may have assigned" do
      expect_program(<<~RUBY, ruby: %w[1], types: ['Dynamic["old" | 1]'])
        def t
          y = "old"
          if [1, "x"] in [y, Integer]
          else
            dump_type(y)
          end
        end
        t
      RUBY
    end

    it "joins the earlier value where the outermost capture may or may not have matched" do
      expect_program(<<~RUBY, ruby: ['"old"', '"old"'], types: ['Dynamic["old" | Integer]'])
        def t(c, d)
          v = c ? 1 : "s"
          y = "old"
          if (v in Integer => y) && d
          else
            dump_type(y)
          end
        end
        t(false, true)
        t(false, false)
      RUBY
    end

    it "keeps the binding of a bare name, which always matches" do
      expect_program(<<~RUBY, ruby: %w[], types: ["Dynamic[top]"])
        def t(v)
          if v in y
            y
          else
            dump_type(y)
          end
        end
        t(1)
      RUBY
    end

    it "reports nothing where the gradual `nil` is used" do
      expect_program(<<~RUBY, ruby: %w[])
        def t(c)
          v = c ? 1 : "s"
          if v in Integer => y
          end
          y + 1
        end
        t(true)
      RUBY
    end

    it "still reports the `nil` a plain branch leaves" do
      expect_program(<<~RUBY, ruby: %w[2], reports: ["call.possible-nil-receiver"])
        def t(c)
          if c
            y = 1
          end
          y + 1
        end
        p t(true)
      RUBY
    end

    it "decides no later condition on the gradual name" do
      expect_program(<<~RUBY, ruby: ['"nil"', '"no"'])
        def t(c)
          v = c ? 1 : "s"
          if v in Integer => y
          end
          p "nil" if y.nil?
          p "no" unless y
        end
        t(false)
      RUBY
    end

    it "reports nothing at a declared return, parameter, instance variable or interpolation" do
      expect(RubyRun.stdout(typed_uses)).to eq(%(1\n1\n"n=1"\nnil\ntrue\n))
      found = analyze(typed_uses, sig: typed_uses_sig).diagnostics
      expect(found.reject { |d| d.severity == :info }.map(&:rule)).to eq([])
    end
  end

  # A match the subject's type proves keeps the answer from before: the binding alone.
  describe "a match the subject's type proves" do
    let(:unproven_shapes) do
      <<~RUBY
        def t
          if [1] in [a, *]
          else
            dump_type(a)
          end
          dump_type(a)
          if [1] in String[b]
          else
            dump_type(b)
          end
          if { k: 1 } in { k: c }
          else
            dump_type(c)
          end
          if [1] in [d] => e
          else
            dump_type(d)
          end
          dump_type(d)
          if [[1]] in [[f]]
          else
            dump_type(f)
          end
          dump_type(f)
        end
        t
      RUBY
    end

    it "stays silent for a literal tuple, a union of tuples and a bare name" do
      expect_program(<<~RUBY, ruby: ["1", "2", "3", '"S"'])
        def a
          if [1, "a"] in [x, y]
          end
          x + 1
        end
        def b(flag)
          pair = flag ? [1, 2] : [3, 4]
          if pair in [first, second]
            puts first
          end
          first + second
        end
        def c
          v = "s"
          if v in name
          end
          name.upcase
        end
        p a, b(true), c
      RUBY
    end

    it "keeps the binding on the falsey edge only for those shapes" do
      expect_program(<<~RUBY, ruby: %w[], types: %w[1 1])
        def t
          if [1, 2] in [a, b]
          else
            dump_type(a)
          end
          if 1 in c
          else
            dump_type(c)
          end
        end
        t
      RUBY
    end

    it "proves no tuple of another length, and no union with one member that does not fit" do
      expect_program(<<~RUBY, ruby: %w[nil nil], types: ["Dynamic[1?]", "Dynamic[1?]"])
        def t
          if [1, 2] in [a]
          else
            dump_type(a)
          end
        end
        def u(c)
          v = c ? [1] : [1, 2]
          if v in [b]
          else
            dump_type(b)
          end
        end
        t
        u(false)
      RUBY
    end

    it "proves no splat, constant, hash, capture or nested pattern" do
      once = "Dynamic[1?]"
      after = "1 | Dynamic[1?]"
      types = [once, after, once, once, once, after, once, after]
      expect_program(unproven_shapes, ruby: %w[1 nil 1 1], types: types)
    end
  end

  describe "the value of each operator on the path to the match" do
    it "swaps the edges under `!` and `not`" do
      either = ["Dynamic[Integer?]", "Integer"]
      expect_program(<<~RUBY, ruby: %w[nil nil], types: either + either)
        def t(c)
          v = c ? 1 : "s"
          if !(v in Integer => y)
            dump_type(y)
          else
            dump_type(y)
          end
        end
        def u(c)
          v = c ? 1 : "s"
          if not(v in Integer => y)
            dump_type(y)
          else
            dump_type(y)
          end
        end
        t(false)
        u(false)
      RUBY
    end

    it "knows both operands matched on the truthy edge of `&&`, and nothing on the falsey one" do
      expect_program(<<~RUBY, ruby: %w[1 nil 2], types: ["Integer", "Dynamic[Integer?]"])
        def t(c)
          v = c ? 1 : "s"
          if (v in Integer => y) && v == 1
            dump_type(y)
          else
            dump_type(y)
          end
        end
        t(true)
        t(false)
        def u(v)
          if (v in Integer => z) && v.odd? then z end
          z
        end
        p u(2)
      RUBY
    end

    it "knows both operands failed on the falsey edge of `||`, and nothing on the truthy one" do
      expect_program(<<~RUBY, ruby: %w[nil nil], types: ["Dynamic[Integer?]", "Dynamic[Integer?]", "Dynamic[Integer?]"])
        def t(c)
          v = c ? 1 : "s"
          if (v in Integer => y) || v == "s"
            dump_type(y)
          else
            dump_type(y)
          end
        end
        t(false)
        def u(c)
          v = c ? 1 : nil
          if (v in Integer => y) || v
          else
            dump_type(y)
          end
        end
        u(false)
      RUBY
    end

    it "composes `!` with `&&` and `||`" do
      expect_program(<<~RUBY, ruby: %w[1 1], types: %w[Integer Integer])
        def t(c)
          v = c ? 1 : "s"
          unless !(v in Integer => y) || v.zero?
            dump_type(y)
          end
        end
        def u(c)
          v = c ? 1 : "s"
          if !(!(v in Integer => y) || false)
            dump_type(y)
          end
        end
        t(true)
        u(true)
      RUBY
    end
  end

  describe "an edge the match certainly matched" do
    it "stays silent on every shape Ruby runs" do
      expect_program(shapes, ruby: shapes_output)
    end

    it "leaves a match that is not a condition as it was" do
      expect_program(<<~RUBY, ruby: %w[nil], types: ["Integer"])
        def t(c)
          v = c ? 1 : "s"
          v in Integer => y
          dump_type(y)
        end
        t(false)
      RUBY
    end
  end

  # The walk ends at any node but a single-statement parenthesis, `!` and `&&` / `||`. What it leaves is the answer
  # from before this rule, which may be narrower than Ruby's.
  describe "a match the condition's value says nothing about" do
    it "is left alone inside a call argument, an array, a write and a two-statement parenthesis" do
      expect_program(unread, ruby: %w[nil nil nil nil], types: %w[Integer Integer Integer Integer],
                             reports: ["flow.dead-assignment"])
    end

    it "is left alone when the condition writes the name a second time" do
      expect_program(<<~RUBY, ruby: ['"s"', "2"], types: %w[Integer Integer])
        def t(c)
          v = c ? 1 : "s"
          y = "old"
          if (y = v) in Integer => y
          else
            dump_type(y)
          end
        end
        def u
          y = "old"
          if [1].sum { y = 2 }.to_s in Integer => y
          else
            dump_type(y)
          end
        end
        t(false)
        u
      RUBY
    end

    it "does not count a block's own local of that name as a second write" do
      expect_program(<<~RUBY, ruby: %w[nil], types: ["Dynamic[Integer?]"])
        def t(c)
          v = c ? 1 : "s"
          if [v].map { |x; y| y = x }.first in Integer => y
          else
            dump_type(y)
          end
        end
        t(false)
      RUBY
    end

    it "reads an earlier write of the name by another operand" do
      expect_program(<<~RUBY, ruby: %w[5], types: ["5 | String"])
        def t(c)
          v = c ? "s" : 1
          unless !((y = 5) && (v in String => y))
          else
            dump_type(y)
          end
        end
        t(false)
      RUBY
    end
  end

  # Each mark below withholds a finding on the value the name held before. A rebind that dropped it would report the
  # program on the edge where the match did not run its binding.
  describe "the marks of the value the name held before" do
    it "keeps a declaration-sourced nil withheld" do
      expect_program(<<~RUBY, ruby: ['"A"'])
        class Box
          def initialize = @name = nil
          def fill
            @name = "a"
          end

          def t(v)
            y = @name
            if v in String => y
            else
              y.upcase
            end
          end
        end
        box = Box.new
        box.fill
        p box.t(1)
      RUBY
    end

    it "keeps a popped element's nil withheld" do
      expect_program(<<~RUBY, ruby: ['"A"'])
        def t(v)
          a = ["a"]
          y = a.pop
          if v in String => y
          else
            y.upcase
          end
        end
        p t(1)
      RUBY
    end

    it "keeps an optimistic lookup from deciding a later condition" do
      source = <<~RUBY
        class Table
          def t(table, v)
            y = table[:missing]
            if v in Integer => y
            else
              p "none" unless y
            end
          end
        end
        Table.new.t({ a: "x" }, "s")
      RUBY
      sig = { "table.rbs" => "class Table\n  def t: (Hash[Symbol, \"x\"] table, untyped v) -> void\nend\n" }
      expect(RubyRun.stdout(source)).to eq("\"none\"\n")
      expect(analyze(source, sig: sig).diagnostics.reject { |d| d.severity == :info }.map(&:rule)).to eq([])
    end

    it "keeps a published constant's copy from deciding a later condition" do
      config = "module Config\n  MODE = :fast\nend\n"
      code = <<~RUBY
        def t(v)
          y = Config::MODE
          if v in Integer => y
          else
            puts "fast" if y == :fast
          end
        end
      RUBY
      expect(RubyRun.stdout("#{config}#{code}t(\"s\")\n")).to eq("fast\n")
      found = analyze(files: { "config.rb" => config, "code.rb" => code }).diagnostics
      expect(found.reject { |d| d.severity == :info }.map(&:rule)).to eq([])
    end

    it "keeps the nil a proven match binds" do
      expect_program(<<~RUBY, ruby: [], reports: ["call.possible-nil-receiver"])
        class Box
          def initialize = @name = nil
          def fill
            @name = "a"
          end

          def t(c)
            y = @name
            v = c ? "s" : nil
            if (v in y) || c
            else
              y.upcase
            end
          end
        end
        Box.new.t(true)
      RUBY
    end
  end
end
