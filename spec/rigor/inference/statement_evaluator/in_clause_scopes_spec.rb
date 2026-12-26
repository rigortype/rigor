# frozen_string_literal: true

require "spec_helper"
require "prism"

# Issues #1501 and #4291 — a guarded `in` clause (`in pat if g` / `in pat unless g`) applied no pattern bindings and
# never evaluated its guard. Ruby runs the pattern, then the guard, then the body. Each row's comment gives what Ruby
# 4.0.10 answers.
RSpec.describe Rigor::Inference::StatementEvaluator::InClauseScopes do
  describe ".split_guard" do
    def node(source) = Prism.parse(source).value.statements.body.last

    def split(source) = described_class.split_guard(node(source))

    it "reads a one-statement `if` or `unless` without another arm as a guarded pattern" do
      pattern, guard, negated = split("b if a")
      expect([pattern.slice, guard.slice, negated]).to eq(["b", "a", false])

      pattern, guard, negated = split("b unless a")
      expect([pattern.slice, guard.slice, negated]).to eq(["b", "a", true])
    end

    it "reads any other node as a pattern with no guard" do
      ["b", "if a then b else c end", "unless a then b else c end", "if a then b; c end", "if a then end",
       "if a then b elsif c then d end"].each do |source|
        expect(split(source)[1]).to be_nil, source
      end
    end
  end

  describe "a guarded clause", type: :runner do
    def diagnostics(source)
      analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
    end

    def dumps(source)
      diagnostics(source).filter_map { |d| d.message.delete_prefix("dump_type: ") if d.rule == "dump.type" }
    end

    # Errors and `flow.` warnings, as `[rule, message]`.
    def reports(source)
      diagnostics(source).select { |d| d.severity == :error || d.rule.start_with?("flow.") }
                         .map { |d| [d.rule, d.message] }
    end

    def errors(source) = diagnostics(source).select { |d| d.severity == :error }.map(&:message)

    describe "types the guard and the body with the pattern's bindings" do
      it "types the guard after the captures (#4291)" do
        # f([1]) => 1
        expect(errors(<<~RUBY)).to eq([])
          def f(h)
            a = nil
            case h
            in [Integer => a, *] if a > 0 then 1
            else 0
            end
          end
        RUBY
      end

      it "types the guard of an `unless`, a hash, a find pattern and two captures" do
        # u([1]) => 1, k({ k: 2, j: 1 }) => 1, s([3]) => 1
        expect(errors(<<~RUBY)).to eq([])
          def u(h)
            a = nil
            case h
            in [Integer => a, *] unless a < 0 then 1
            else 0
            end
          end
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

      it "types the body with the captures" do
        # f([1], true) => 2
        source = <<~RUBY
          def f(h, g)
            a = nil
            case h
            in [Integer => a, *] if g then dump_type(a); a + 1
            else 0
            end
          end
        RUBY
        expect(dumps(source)).to eq(["Dynamic[top]"])
        expect(errors(source)).to eq([])
      end

      it "reads the guard's write in the body and in a later clause" do
        # "S"
        expect(errors(<<~RUBY)).to eq([])
          def f
            x = 1
            case 0
            in _ if (x = "s"; false) then 1
            in _ then x.upcase
            end
          end
        RUBY
      end

      it "narrows the body on the guard's passing edge" do
        # f(1, "a") => "A"
        expect(dumps(<<~RUBY)).to eq(["String"])
          def f(v, w)
            case v
            in Integer if w.is_a?(String) then dump_type(w); w.upcase
            else 0
            end
          end
        RUBY
      end

      it "takes the falsey edge as the passing one for `unless`" do
        # f(1, "a") => "A"
        expect(dumps(<<~RUBY)).to eq(["String"])
          def f(v, w)
            case v
            in Integer unless !w.is_a?(String) then dump_type(w); w.upcase
            else 0
            end
          end
        RUBY
      end

      it "keys the guard's nodes with the bound scope and the clause's pattern with the entry scope" do
        source = <<~RUBY
          y = nil
          case 1
          in Integer => y if y then 2
          end
        RUBY
        root = Prism.parse(source).value
        index = Rigor::Inference::ScopeIndexer.index(root, default_scope: Rigor::Scope.empty)
        wrapper = root.statements.body.last.conditions.first.pattern

        expect(index[wrapper].local(:y).describe).to eq("nil")
        expect(index[wrapper.predicate].local(:y)).to be_nil
      end
    end

    describe "applies the guard's effects on the next clause and the `else`" do
      let(:swap) do
        <<~RUBY
          require "stringio"
          def swap = (@io = StringIO.new; false)
        RUBY
      end

      def io_method(clauses)
        <<~RUBY
          def m(io)
            @io = io
            return unless @io.is_a?(IO)
            case 1
            #{clauses}
            end
          end
        RUBY
      end

      it "restores an instance variable's guard narrowing before the `else`" do
        # m($stdout) => a StringIO
        source = swap + io_method("in Integer if swap then :i\nelse dump_type(@io)")
        expect(dumps(source)).to eq(["Dynamic[top] | IO"])
      end

      it "restores it before the next arm" do
        # m($stdout) => a StringIO
        source = swap + io_method("in Integer if swap then :i\nin Integer then dump_type(@io)")
        expect(dumps(source)).to eq(["Dynamic[top] | IO"])
      end

      it "restores it for an `unless` guard" do
        # m($stdout) => a StringIO
        source = swap + io_method("in Integer unless !swap then :i\nelse dump_type(@io)")
        expect(dumps(source)).to eq(["Dynamic[top] | IO"])
      end

      it "restores a global's guard narrowing" do
        # f(1) => 1. The path where the pattern did not match keeps the narrowed `","`.
        expect(dumps(<<~RUBY)).to eq(['"," | Dynamic[top]'])
          def gswap = ($sep = 1; false)
          def f(x)
            $sep = ","
            return unless $sep.is_a?(String)
            case x
            in Integer if gswap then :i
            else dump_type($sep)
            end
          end
        RUBY
      end

      it "reads a local the guard wrote as untyped in the `else`" do
        # 2
        expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
          x = 1
          case 0
          in _ if (x = 2; false) then 1
          else dump_type(x)
          end
        RUBY
      end

      it "drops a chain narrowing a call in the guard may undo" do
        # f(o) => the value `reset!` leaves
        expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
          def f(o)
            return unless o.name.is_a?(String)
            case 1
            in Integer if o.reset! then 1
            else dump_type(o.name)
            end
          end
        RUBY
      end

      it "resets an instance variable a call nested in the guard's operands may write" do
        # A.new.d raises NoMethodError: `clear` leaves `@x` `nil` before the body reads it.
        expect(dumps(<<~RUBY)).to eq(["Dynamic[top]?"])
          class A
            def initialize(x = "s") = @x = x
            def clear = (@x = nil; true)
            def d
              return unless @x
              case 1
              in Integer if [clear].any? then dump_type(@x)
              end
            end
          end
        RUBY
      end

      it "forgets a global a guard's call rewrites (#4140)" do
        # f => false. The one report is the guard's own line (`bump` returns `false`), none on `$g == 0`.
        source = <<~RUBY
          def bump = ($g = 1; false)
          def f
            $g = 0
            if !$g
            end
            case 1
            in Integer if bump then 1
            else ($g == 0)
            end
          end
        RUBY
        # `diagnostics` puts two lines before the source.
        expect(diagnostics(source).select { |d| d.rule.start_with?("flow.") }.map(&:line)).to eq([9])
      end

      it "reads a local the pattern bound as untyped in the `else`, whatever it held before" do
        # f(2) => 2
        expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
          def f(v)
            y = nil
            case v
            in Integer => y if y > 3 then :big
            else dump_type(y)
            end
          end
        RUBY
      end

      it "keeps the entry type of a local the guard only narrows" do
        # f(1) => 2 or raises NoMethodError, when `y` is `nil` and the pattern did not match
        source = <<~RUBY
          def f(v)
            y = [nil, 1].sample
            case v
            in Integer if y.nil? then 1
            else dump_type(y); y.succ
            end
          end
        RUBY
        expect(dumps(source)).to eq(["1?"])
        expect(errors(source)).to eq(["possible nil receiver: `succ' is undefined on NilClass"])
      end

      it "does not carry the guard's narrowing into the path where the pattern did not match" do
        # both => 2 for ("a", "bb")
        expect(errors(<<~RUBY)).to eq([])
          def t1(v, w)
            case v
            in Integer unless w.nil? then 1
            else w.size
            end
          end
          def t2(v, w)
            case v
            in Integer if w.nil? then 1
            else w.size
            end
          end
        RUBY
      end
    end

    describe "adds no `nil` for a name only the pattern or the guard binds" do
      it "reads a capture of an always-matching pattern after the `case`" do
        # post(false) => 2
        source = <<~RUBY
          def post(v)
            case 1
            in x if v then 1
            else 2
            end
            dump_type(x)
            x.succ
          end
        RUBY
        expect(errors(source)).to eq([])
        expect(dumps(source)).to eq(["Dynamic[top]"])
      end

      it "reads a guard's write after the `case`" do
        # post(false) => "A"
        source = <<~RUBY
          def post(v)
            case 1
            in _ if (z = "a") && v then 1
            else 2
            end
            dump_type(z)
            z.upcase
          end
        RUBY
        expect(errors(source)).to eq([])
        expect(dumps(source)).to eq(["Dynamic[top]"])
      end

      it "reads a capture of a literal subject after the `case`" do
        # post(false) => 2
        source = <<~RUBY
          def post(v)
            case [1]
            in [Integer => a] if v then 1
            else 2
            end
            dump_type(a)
            a.succ
          end
        RUBY
        expect(errors(source)).to eq([])
        expect(dumps(source)).to eq(["Dynamic[top]"])
      end

      it "reads it where a later clause binds the same name" do
        # post(false) => 2; reported before this fix
        expect(errors(<<~RUBY)).to eq([])
          def post(v)
            case 1
            in x if v then 1
            in x then 2
            end
            x.succ
          end
        RUBY
      end

      it "reads it in a later arm that binds it, when the guard failed" do
        # f(2) => 3
        source = <<~RUBY
          def f(v)
            case v
            in Integer => y if y > 3 then :big
            in Integer then y + 1
            else 0
            end
          end
        RUBY
        expect(errors(source)).to eq([])
      end

      it "reads a guard's write in the `else` as an unbound name" do
        # f(1) => nil
        expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
          def f(v)
            case v
            in Integer if (z = v + 1) > 3 then z
            else dump_type(z)
            end
          end
        RUBY
      end
    end

    describe "leaves the unknown names out of the scope, so no guard narrows them" do
      # s1("a") => 0. The base left `code`, `e`, `n` and `m` unbound.
      def narrowing_guards
        <<~RUBY
          def s1(v)
            case v
            in { s: code } if (200..299) === code then code.succ
            in e if e.is_a?(StandardError) && e.message == "x" then e.key
            in n if n.is_a?(Object) && n.respond_to?(:foo) then n.foo
            in m if Numeric === m then case m when 200..299 then m.succ end
            else 0
            end
          end
        RUBY
      end

      # f(2) => 8, and `n` is bound before the `case`.
      def bound_before
        <<~RUBY
          def f(v)
            n = 7
            case v
            in Integer => n if (1..3) === n then n.succ
            in String if n.is_a?(String) then n.upcase
            else n.succ
            end
            n.succ
          end
        RUBY
      end

      def loop_exits
        <<~RUBY
          require "rigor/testing"
          def f(v)
            n = 7
            loop do
              case v
              in Integer => n if v then break
              else break
              end
            end
            dump_type(n)
            n + 1
          end
          def g(v)
            n = 7
            [1].each do |e|
              case e
              in Integer => n if v then n.succ
              else 1
              end
            end
            dump_type(n)
            n + 1
          end
        RUBY
      end

      it "narrows nothing through a guard on a captured name" do
        expect(errors(narrowing_guards)).to eq([])
      end

      it "narrows nothing through a guard on a captured name bound before the `case`" do
        expect(reports(bound_before)).to eq([])
      end

      it "adds no `nil` past a `break` or a block that holds the clause" do
        expect(errors(loop_exits)).to eq([])
        expect(dumps(loop_exits)).to eq(["Dynamic[top]", "7 | Dynamic[top]"])
      end

      it "keeps what a branch writes to a captured name" do
        # f(5, true) => 3, f(5, false) => 4
        expect(dumps(<<~RUBY)).to eq(["3 | 4"])
          def f(v, x)
            case v
            in Integer => y if x then y = 3
            else y = 4
            end
            dump_type(y)
          end
        RUBY
      end

      it "leaves out a local that only the scope after the guard holds" do
        # `w` is written on neither every passing nor every failing path: f(1, false) => nil
        expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
          def f(v, x)
            case v
            in Integer if x && (w = "s") then dump_type(w)
            end
          end
        RUBY
      end

      it "leaves a local the guard writes out of the body" do
        expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
          def f(v)
            case v
            in Integer if (z = v + 1) > 3 then dump_type(z)
            end
          end
        RUBY
      end
    end

    describe "reads the names a guarded clause binds as `Dynamic[top]`" do
      # s1a(...) => 250, s1b(...) => 31, s1c(2) => 2, s1d(3) => 4, s1e(1.0) => 1, s1f(2.0) => 2
      def captures_of_narrow_patterns
        <<~RUBY
          def s1a(h)
            case h
            in { s: 200..299 => c } if c > 200 then c
            else 0
            end
          end
          def s1b(h)
            case h
            in { age: 18.. => age } if age > 20 then age.succ
            else 0
            end
          end
          def s1c(x)
            case x
            in (1..) => n if n.even? then n
            else 0
            end
          end
          def s1d(x)
            case x
            in ->(v) { v > 1 } => n if n > 2 then n.succ
            else 0
            end
          end
          def s1e(x)
            case x
            in 1 => n if n.is_a?(Float) then n.floor
            else 0
            end
          end
          def s1f(x)
            case x
            in 1 | 2 => n if n.is_a?(Float) then n.floor
            else 0
            end
          end
        RUBY
      end

      # s2a("x") => "", s2b("x") => "D", s2c("z") => "M", s2d("z") => "M", s2e(9) => "BIG"
      def guard_written_nils
        <<~RUBY
          def check(v) = v > 5 ? "big" : nil
          def s2a(v)
            err = ""
            case v
            in Integer if (err = check(v)) then err
            in String then err.upcase
            else 0
            end
          end
          def s2b(v)
            y = "d"
            case v
            in { name: String | nil => y } if y && y.size > 1 then y
            in String then y.upcase
            else 0
            end
          end
          def s2c(v)
            msg = "m"
            case v
            in Integer if (msg = check(v)) then msg
            else msg.upcase
            end
          end
          def s2d(v)
            msg = "m"
            case v
            in Integer if (msg = check(v)) then msg
            else 0
            end
            msg.upcase
          end
          def s2e(v)
            w = "x"
            case v
            in Integer if (w = check(v)) && v < 0 then w
            in Integer then w.upcase
            end
          end
        RUBY
      end

      # s3([2, 3]) => 5
      def loop_fed_capture
        <<~RUBY
          def s3(a)
            x = nil
            a.each do |v|
              case v
              in Integer => n if x.nil? then x = n
              in Integer => n if x > 1 then x += n
              end
            end
            x
          end
        RUBY
      end

      # s4("a") => "A"
      def respond_to_guard
        <<~RUBY
          def s4(o)
            case o
            in Object => n if n.respond_to?(:upcase) then n.upcase
            else 0
            end
          end
        RUBY
      end

      # s5 => 2
      def guard_only_narrowing
        <<~RUBY
          def s5
            x = 1.0
            case x
            in Float if x.is_a?(Integer) then 1
            else 2
            end
          end
        RUBY
      end

      # s6a("abcd") => 1, s6b(5) => 5, s6c(3) => 2
      def guard_past_bindings
        <<~RUBY
          def s6a(v)
            y = ""
            case v
            in String => y if y.size > 3 then 1
            else 2
            end
          end
          def s6b(v)
            n = 0
            case v
            in Integer => n if n > 0 && n < 10 then n
            else 0
            end
          end
          def s6c(v)
            y = nil
            case v
            in Integer => y if !y then 1
            else 2
            end
          end
        RUBY
      end

      # pin_nil => 1, pin_five => 1. `!x` and `y > 3` are truthy for these literal subjects; the capture reads
      # `Dynamic[top]`, as it did when the clause bound nothing.
      def guards_that_would_fold
        <<~RUBY
          def pin_nil
            case nil
            in x if !x then 1
            else 0
            end
          end
          def pin_five
            case 5
            in Integer => y if y > 3 then 1
            else 0
            end
          end
        RUBY
      end

      # lost_nil(1) raises NoMethodError: the guard writes `nil` and the later arm reads it. Before this change
      # the unevaluated guard left `w` as `nil`, which was reported.
      def lost_nil_write
        <<~RUBY
          def check(v) = v > 5 ? "big" : nil
          def lost_nil(v)
            w = nil
            case v
            in Integer if (w = check(v)) then w
            in Integer then w.upcase
            end
          end
        RUBY
      end

      # Each program answers as its comment says under Ruby and is reported nowhere.
      def expect_silent(source)
        expect(reports(source)).to eq([])
      end

      it "does not report a call on a capture of a range, a lambda or a literal pattern" do
        expect_silent(captures_of_narrow_patterns)
      end

      it "does not report a `nil` a failing guard wrote, in a later arm, the `else` or after the `case`" do
        expect_silent(guard_written_nils)
      end

      it "stays silent where a loop feeds a capture back into the guard" do
        expect_silent(loop_fed_capture)
      end

      it "does not report a call the guard asked `respond_to?` about" do
        expect_silent(respond_to_guard)
      end

      it "does not call a clause unreachable that the guard alone narrows to nothing" do
        expect_silent(guard_only_narrowing)
      end

      it "reads the guard's condition past the pattern's bindings" do
        expect_silent(guard_past_bindings)
      end

      it "does not fold a guard on a captured name, though the fold would be true" do
        expect_silent(guards_that_would_fold)
      end

      it "gives up the report for a `nil` a failing guard wrote" do
        expect_silent(lost_nil_write)
      end

      it "still reports on a name the pattern does not bind and the guard does not write" do
        # f(1) raises NoMethodError
        expect(errors(<<~RUBY)).to eq(["undefined method `upcase' for nil"])
          def f(v)
            a = nil
            case v
            in Integer => y if y > 0 then a.upcase
            else 0
            end
          end
        RUBY
      end
    end

    describe "leaves other verdicts as they were" do
      it "reports a guard reading a name the pattern does not bind (#4291 control)" do
        # f([1]) raises NoMethodError
        expect(errors(<<~RUBY)).to eq(["undefined method `>' for nil"])
          def f(h)
            a = nil
            case h
            in [Integer => b, *] if a > 0 then 1
            else 0
            end
          end
        RUBY
      end

      it "leaves an unguarded arm's nil-injection" do
        # f([1]) => 2; f(1) raises NoMethodError
        expect(errors(<<~RUBY)).to eq(["possible nil receiver: `succ' is undefined on NilClass"])
          def f(h)
            case h
            in [Integer => a] then 1
            else 2
            end
            a.succ
          end
        RUBY
      end

      it "reports a guarded clause an earlier one already covered" do
        expect(reports(<<~RUBY).map(&:first)).to include("flow.unreachable-clause")
          def f(g)
            x = 1
            case x
            in Integer then 1
            in String if g then 2
            end
          end
        RUBY
      end
    end
  end
end
