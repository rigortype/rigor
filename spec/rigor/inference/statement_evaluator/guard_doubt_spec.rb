# frozen_string_literal: true

require "spec_helper"
require "prism"

# Issue #4291 — the engine types a `case/in` guard before the pattern binds and leaves what a guard may rebind at its
# earlier type, so it reported on correct programs. The types stay; the names are marked and the reports withheld. Each
# row's comment gives what Ruby 4.0 answers.
RSpec.describe Rigor::Inference::StatementEvaluator::GuardDoubt, type: :runner do
  def diagnostics(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
  end

  def dumps(source)
    diagnostics(source).filter_map { |d| d.message.delete_prefix("dump_type: ") if d.rule == "dump.type" }
  end

  # Errors and `flow.` warnings, as `[line, rule]`, with the line counted in `source`.
  def reports(source)
    diagnostics(source).select { |d| d.severity == :error || d.rule.start_with?("flow.") }
                       .map { |d| [d.line - 2, d.rule] }
  end

  describe "a name the pattern binds (#4291)" do
    it "reports nothing in the guard of an array, hash or find pattern, nor under `unless`" do
      # f([1]) => 1, u([1]) => 1, k({ k: 2, j: 1 }) => 1, s([3]) => 1
      expect(reports(<<~RUBY)).to eq([])
        def f(h)
          a = nil
          case h
          in [Integer => a, *] if a > 0 then 1
          else 0
          end
        end
        def u(h)
          a = nil
          case h
          in [Integer => a, *] unless a < 0 then 1
          else 0
          end
        end
      RUBY
    end

    it "reports nothing on two captures, nor in a find pattern" do
      expect(reports(<<~RUBY)).to eq([])
        def k(h)
          a = nil
          b = nil
          case h
          in { k: Integer => a, j: Integer => b } if a > b then 1
          else 0
          end
        end
        def s(h)
          a = nil
          case h
          in [*, Integer => a, *] if a > 0 then 1
          else 0
          end
        end
      RUBY
    end

    it "reports nothing on it in the body, in a later clause, in the `else` and after the `case`" do
      # f([1], true) => 2, f(["a"], true) => "A"
      expect(reports(<<~RUBY)).to eq([])
        def f(h, g)
          a = nil
          case h
          in [Integer => a, *] if g then a.succ
          in [String => a] then a.upcase
          else a.succ if h
          end
          a.succ if h
        end
      RUBY
    end

    it "keeps the type it had" do
      source = <<~RUBY
        def f(h, g)
          a = nil
          case h
          in [Integer => a, *] if g then 1
          else dump_type(a)
          end
        end
      RUBY
      expect(dumps(source)).to eq(["nil"])
    end

    it "still reports a guard's read of a name the pattern does not bind" do
      expect(reports(<<~RUBY)).to eq([[4, "call.undefined-method"]])
        def f(h)
          a = nil
          case h
          in [Integer => b, *] if a > 0 then b
          else 0
          end
        end
      RUBY
    end

    it "leaves a capture of a clause without a guard reported" do
      expect(reports(<<~RUBY)).to eq([[5, "call.undefined-method"]])
        def f(h)
          a = nil
          case h
          in [Integer => b] then b
          else a.succ
          end
        end
      RUBY
    end
  end

  describe "a name the guard may rebind or change" do
    it "reports nothing on a local the guard wrote" do
      # "S"
      expect(reports(<<~RUBY)).to eq([[4, "flow.always-truthy-condition"]])
        def f
          x = 1
          case 0
          in _ if (x = "s"; false) then 1
          in _ then x.upcase
          end
        end
      RUBY
    end

    it "keeps the mark past a write that only the guard makes" do
      # f(1) => 2, f("s") => 2
      expect(reports(<<~RUBY).map(&:last)).not_to include("call.undefined-method", "call.possible-nil-receiver")
        def f(v)
          a = nil
          case v
          in Integer unless a = 1 then 1
          else 2
          end
          a.succ if v.is_a?(Integer)
        end
      RUBY
    end

    it "keeps its reason beside a mark that has none, in a value and at a join" do
      guarded = Rigor::Scope.empty.with_report_doubt(%i[local a], :guard)
      plain = guarded.with_report_doubt(%i[local b])
      value = Prism.parse("a = 1; b = 1; [a, b]").value.statements.body.last

      expect(Rigor::Inference::ReportDoubt.reasons_of(value, plain)).to eq(Set[:guard])
      other = Rigor::Scope.empty.with_report_doubt(%i[local a])
      expect(other.join(guarded).report_doubts[%i[local a]]).to eq(Set[:guard])
      expect(guarded.join(other).report_doubts[%i[local a]]).to eq(Set[:guard])
    end

    it "reports nothing on a local the guard changed in place" do
      # f(1) => 2
      expect(reports(<<~RUBY)).to eq([])
        def f(v)
          a = []
          case v
          in Integer if (a << v; false) then 1
          else a.empty? ? 1 : 2
          end
        end
      RUBY
    end

    it "reports nothing on a global the guard wrote" do
      expect(reports(<<~RUBY)).to eq([[4, "flow.always-truthy-condition"]])
        def f
          $x = 1
          case 0
          in _ if ($x = "s"; false) then 1
          in _ then $x.upcase
          end
        end
      RUBY
    end

    it "drops the mark on a global at a write of its own" do
      expect(reports(<<~RUBY)).to eq([[7, "call.undefined-method"], [4, "flow.always-truthy-condition"]])
        def f
          $x = 1
          case 0
          in _ if ($x = "s"; false) then 1
          end
          $x = nil
          $x.upcase
        end
      RUBY
    end

    it "reports no argument mismatch on it" do
      # `a` is `2` where the guard ran, and the `else` runs only when `h` is an Integer or the pattern fails.
      expect(reports(<<~RUBY)).to eq([[4, "flow.always-truthy-condition"]])
        def f(h)
          a = nil
          case h
          in Integer if (a = 2; false) then 2
          else "abc".center(a)
          end
        end
      RUBY
    end

    it "reports no possible `nil` on it" do
      expect(reports(<<~RUBY)).to eq([[4, "flow.always-truthy-condition"]])
        def f(h)
          b = h.first ? "y" : nil
          case h
          in [Integer] if (b = "z"; true) then b.upcase
          in _ then b.upcase
          end
        end
      RUBY
    end

    it "calls no later clause unreachable because of it" do
      expect(reports(<<~RUBY)).to eq([])
        def f(h)
          y = :a
          case h
          in Integer => y if y > 0 then 1
          else
            case y
            when 1 then 5
            end
          end
        end
      RUBY
    end

    it "keeps the mark through a join and drops it at a write of its own" do
      # f(5, true) => nil is not reached: the last line raises when `c` is false
      expect(reports(<<~RUBY)).to eq([[10, "call.undefined-method"]])
        def f(h, c)
          a = nil
          if c
            case h
            in [Integer => a] if h then 1
            end
          end
          a.succ
          a = nil
          a.succ
        end
      RUBY
    end
  end

  describe "each way a guard can write, change or call" do
    { "a local" => "a", "an instance variable" => "@a", "a global" => "$a" }.each do |kind, name|
      {
        "=" => [":s", "#{name} = 't'", "bytes"],
        "||=" => ["nil", "#{name} ||= 't'", "bytes"],
        "&&=" => [":s", "#{name} &&= 't'", "bytes"],
        "+=" => ["1", "#{name} += 0.5", "nan?"],
        "a multiple assignment" => [":s", "#{name}, _b = 't', 1", "bytes"]
      }.each do |form, (before, write, call)|
        it "marks #{kind} written by #{form}" do
          rules = reports(<<~RUBY).map(&:last)
            def f
              #{name} = #{before}
              case 0
              in _ if (#{write}; false) then 1
              else #{name}.#{call}
              end
            end
          RUBY
          expect(rules).not_to include("call.undefined-method")
        end
      end
    end

    { "an instance variable" => "@a", "a global" => "$a" }.each do |kind, name|
      it "marks #{kind} changed in place" do
        expect(reports(<<~RUBY)).to eq([])
          def f
            #{name} = []
            case 0
            in _ if (#{name} << 1; false) then 1
            end
            1 if #{name}.empty?
          end
        RUBY
      end
    end

    ["helper", "yield", "super()", "super", "->(x) { helper } === 1"].each do |call|
      it "marks a narrowed global past `#{call}` in a guard" do
        rules = reports(<<~RUBY).map(&:last)
          class C
            def f
              raise unless $a.is_a?(Symbol)
              case 0
              in _ if (#{call}; false) then 1
              else $a.bytes
              end
            end
          end
        RUBY
        expect(rules).not_to include("call.undefined-method")
      end
    end

    it "marks an instance variable a call in a lambda of the guard may write" do
      rules = reports(<<~RUBY).map(&:last)
        class C
          def swap = (@a = "s")
          def f
            @a = :s
            case 0
            in _ if (->(x) { swap } === 1; false) then 1
            else @a.bytes
            end
          end
        end
      RUBY
      expect(rules).not_to include("call.undefined-method")
    end

    it "keeps reporting on a narrowed global past a guard that calls nothing" do
      rules = reports(<<~RUBY).map(&:last)
        def f(v)
          raise unless $a.is_a?(Symbol)
          case 0
          in _ if v then 1
          else $a.bytes
          end
        end
      RUBY
      expect(rules).to include("call.undefined-method")
    end

    it "keeps reporting on a narrowed instance variable past an operator in a guard" do
      rules = reports(<<~RUBY).map(&:last)
        class C
          def initialize(name) = (@name = name)

          def f(h)
            raise unless @name.is_a?(String)
            case h
            in Integer => n if n > 0 then @name.upcasee
            end
          end
        end
      RUBY
      expect(rules).to include("call.undefined-method")
    end
  end

  describe "a loop" do
    it "still reports a read above the clause, which the mark does not reach over the back edge" do
      # Flip this when #1501 is fixed: `x` is `2` from the second pass on, so `x.succ` raises nothing.
      rules = reports(<<~RUBY)
        def f(vs)
          x = nil
          i = 0
          while i < vs.size
            x.succ unless i.zero?
            case vs[i]
            in Integer => x if x > 100 then break
            else nil
            end
            i += 1
          end
        end
      RUBY
      expect(rules).to include([5, "call.undefined-method"])
    end
  end

  describe "a narrowing a call in the guard may undo (Refs #1501)" do
    it "reports nothing on an instance variable" do
      # `swap` returns `false`, so the condition report is right.
      expect(reports(<<~RUBY)).to eq([[8, "flow.always-truthy-condition"]])
        require "stringio"
        class W
          def swap = (@io = StringIO.new; false)
          def m
            @io = $stdout
            return unless @io.is_a?(IO)
            case 1
            in _ if swap then :i
            else @io.string
            end
          end
        end
      RUBY
    end

    it "reports nothing on an instance variable no guard had narrowed" do
      # W.new.go(1) => 1
      expect(reports(<<~RUBY).map(&:last)).not_to include("call.undefined-method")
        class W
          def set = (@s = "x"; false)
          def go(v)
            @s = nil
            case v
            in Integer if set then 1
            else @s.upcase
            end
          end
        end
      RUBY
    end

    it "reports nothing on a constant" do
      expect(reports(<<~RUBY).map(&:last)).not_to include("call.undefined-method")
        require "stringio"
        K = [$stdout, StringIO.new].sample
        def swap = (Object.send(:remove_const, :K); Object.const_set(:K, StringIO.new); false)
        def m
          return unless K.is_a?(IO)
          case 1
          in _ if swap then :i
          else K.string
          end
        end
      RUBY
    end

    it "reports nothing for the same calls in a `when` condition, which takes no mark" do
      expect(reports(<<~RUBY).map(&:last)).not_to include("call.undefined-method")
        require "stringio"
        class W
          def swap = (@io = StringIO.new; false)
          def m
            @io = $stdout
            return unless @io.is_a?(IO)
            case 1
            when swap then :i
            else @io.string
            end
          end
          def after
            @io = $stdout
            return unless @io.is_a?(IO)
            case 1
            when swap then :i
            end
            @io.string
          end
        end
      RUBY
    end

    it "reports nothing for a constant a `when` condition swaps" do
      expect(reports(<<~RUBY).map(&:last)).not_to include("call.undefined-method")
        require "stringio"
        K = [$stdout, StringIO.new].sample
        def swap_k = (Object.send(:remove_const, :K); Object.const_set(:K, StringIO.new); false)
        def k
          return unless K.is_a?(IO)
          case 1
          when swap_k then :i
          else K.string
          end
        end
      RUBY
    end
  end
end
