# frozen_string_literal: true

require "spec_helper"

# Issue #3106 — an `ensure` clause also runs after its `begin` raised or jumped, so what the `begin` may have moved is
# marked (`Rigor::Inference::ReportDoubt`) in the scope the clause is checked under and in what a jump in it leaves
# with. The type stays, so a mark takes `flow.always-truthy-condition` away and changes nothing else.
#
# `c` raises when it is called, unless a comment says otherwise, and each comment gives what Ruby 4.0 does then. "Is
# silent" examples report without the mark; "still reports" ones pin a true report the mark must not take.
RSpec.describe Rigor::Inference::EnsureEntryDoubt, type: :runner do
  let(:condition) { "flow.always-truthy-condition" }

  def signatures
    { "subject.rbs" => <<~RBS }
      class Box
        attr_accessor r: 1 | nil
        def initialize: () -> void
      end
    RBS
  end

  def diagnostics(source, sig: {})
    analyze(files: { "code.rb" => %(require "rigor/testing"\n#{source}) }, sig: sig).diagnostics
  end

  def reports(source, sig: {}) = diagnostics(source, sig: sig).map(&:qualified_rule) - ["dump.type"]

  def dumps(source)
    diagnostics(source).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.qualified_rule == "dump.type"
    end
  end

  # `body` as a method of a class whose other methods are `others`.
  def method_body(body, others: "")
    "class Subject\n#{others}\ndef m(c, t, o)\n#{body}\nend\nend\n"
  end

  describe "the programs of the issue" do
    # Ruby prints "zero": the slot is still 0.
    it "is silent on a slot the body writes after a call, and keeps its type" do
      source = method_body(<<~RUBY)
        h = {}
        h[:k] ||= 0
        begin
          c.call
          h[:k] += 1
        ensure
          Rigor.dump_type(h[:k])
          puts "zero" if h[:k] == 0
        end
      RUBY
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(["1"])
    end

    # Ruby prints "unset": the slot was never written.
    it "is silent on a slot the body first writes" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        h = {}
        begin
          c.call
          h[:k] ||= 0
        ensure
          puts "unset" unless h[:k] == 0
        end
      RUBY
    end

    # Ruby returns 1. The one report is the rule about the `return` itself.
    it "is silent on the condition of a `return` in the clause" do
      expect(reports(method_body(<<~RUBY))).to eq(["flow.return-in-ensure"])
        h = {}
        h[:k] ||= 0
        begin
          c.call
          h[:k] += 1
        ensure
          return 1 if h[:k] == 0
        end
      RUBY
    end

    # Ruby prints "zero" when `t` is true: the `return` leaves through the clause before the write.
    it "is silent on a slot a `return` out of the body leaves unwritten" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        h = {}
        h[:k] ||= 0
        begin
          return 1 if t
          h[:k] += 1
        ensure
          puts "zero" if h[:k] == 0
        end
      RUBY
    end

    # Ruby prints "kept": the `break` drops the exception and leaves with `:running`.
    it "is silent on what a `break` in the clause carries out of a loop or a block" do
      { "while t" => "end", "[1].each do" => "end" }.each do |opening, closing|
        expect(reports(method_body(<<~RUBY))).to eq([])
          state = :init
          #{opening}
            state = :running
            begin
              c.call
              state = :done
            ensure
              break
            end
          #{closing}
          puts "kept" if state == :running
        RUBY
      end
    end

    # Ruby prints "b".
    it "is silent on what a `next` in the clause carries out of a block" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        v = 1
        [1].each do
          v = "b"
          begin
            c.call
            v = "a"
          ensure
            next
          end
        end
        puts "b" if v == "b"
      RUBY
    end
  end

  describe "the controls of the issue" do
    # The code past the `begin` runs only when nothing raised, so the slot is 1 there.
    it "still reports past the `begin`" do
      expect(reports(method_body(<<~RUBY))).to eq([condition])
        h = {}
        h[:k] ||= 0
        begin
          c.call
          h[:k] += 1
        ensure
          c.to_s
        end
        puts "never" if h[:k] == 0
      RUBY
    end

    # Ruby prints "one" on every path.
    it "still reports on a local the body never writes" do
      expect(reports(method_body(<<~RUBY))).to eq([condition])
        n = 1
        begin
          c.call
        ensure
          puts "one" if n == 1
        end
      RUBY
    end

    # Ruby prints the class on every path, and the exit scope's type stays past the `begin`.
    it "reads what the body left past the `begin`" do
      expect(dumps(method_body(<<~RUBY))).to eq(['"s"'])
        x = nil
        begin
          x = "s"
          c.call
        ensure
          c.to_s
        end
        Rigor.dump_type(x)
      RUBY
    end
  end

  # Both programs run; a clause entry that gives `Dynamic[top]` to what may have moved opens the other arm of the test
  # and reports a possible `nil` on each.
  describe "a test on what may have moved" do
    # Ruby prints "STATE PAYING", then raises `NoMethodError` where the typo is reached.
    it "adds no possible `nil`, and keeps the reports the type gives" do
      program = lambda do |use|
        <<~RUBY
          class Order
            def initialize = @state = "new"
            def cancel = @state = "cancelled"

            def pay(gateway)
              @state = "paying"
              begin
                gateway.call
              ensure
                note = "state \#{@state}" if @state
                #{use}
              end
            end
          end
        RUBY
      end
      expect(reports(program.call("puts note.upcase"))).to eq([])
      expect(reports(program.call("puts note.upcase\n@state.upcas"))).to eq(["call.undefined-method"])
    end

    # Ruby prints "FAILED JOB-1". The typo is behind a condition this path does not take.
    it "leaves a `rescue` clause as it is" do
      expect(reports(method_body(<<~RUBY))).to eq(["call.undefined-method"])
        label = "job-\#{t}"
        begin
          label = "job" if label.nil?
          c.call
        rescue RuntimeError
          msg = nil
          msg = "failed \#{label}" if label
          puts msg.upcase
          label.upcas if c.nil?
        end
      RUBY
    end

    # Ruby prints 3.
    it "adds no possible `nil` for a variable or slot the body writes" do
      { "$n = 1" => ["$n", "$n = 2"], "@@n = 1" => ["@@n", "@@n = 2"],
        "h = {}\nh[:k] ||= 1" => ["h[:k]", "h[:k] += 1"] }.each do |init, (name, write)|
        expect(reports(method_body(<<~RUBY))).to eq([]), name
          #{init}
          begin
            c.call
            #{write}
          ensure
            pad = nil
            pad = 2 if #{name}
            puts pad.succ
          end
        RUBY
      end
    end
  end

  describe "each kind of binding" do
    # Ruby prints "old" in each: the write was not reached.
    { "a class variable" => ["@@v", "@@v = 1", "@@v += 1", "@@v &&= 1", "@@v, _b = 1, 2", "_b, (@@v, _d) = 0, [1, 2]"],
      "a global" => ["$v", "$v = 1", "$v, _b = 1, 2", "_b, ($v, _d) = 0, [1, 2]"] }.each do |kind, (name, *writes)|
      it "is silent on #{kind} the body writes, in every form" do
        writes.each do |write|
          expect(reports(method_body(<<~RUBY))).to eq([]), write
            #{name} = 0
            begin
              c.call
              #{write}
            ensure
              puts "old" if #{name} == 0
            end
          RUBY
        end
      end
    end

    # Ruby prints the class of the value from before the `begin`.
    it "leaves a local the clause mentions at `Dynamic[top]`" do
      expect(dumps(method_body(<<~RUBY))).to eq(["Dynamic[top]"])
        x = 1
        begin
          c.call
          x = "s"
        ensure
          Rigor.dump_type(x)
        end
      RUBY
    end

    # The clause reads a local or an instance variable the body writes as `Dynamic[top]` (`ClauseWidening`), so the mark
    # shows where the jump carries it out. Ruby prints "kept".
    { "a local" => "v", "an instance variable" => "@v", "a class variable" => "@@v", "a global" => "$v" }
      .each do |kind, name|
      it "carries #{kind} out with the jump" do
        expect(reports(method_body(<<~RUBY))).to eq([])
          #{name} = :init
          while t
            #{name} = :running
            begin
              c.call
              #{name} = :done
            ensure
              break
            end
          end
          puts "kept" if #{name} == :running
        RUBY
      end
    end

    # Ruby prints "zero" in each.
    it "is silent on a slot, at each form of a compound write" do
      ["h[:k] += 1", "h[:k] &&= 1"].each do |write|
        expect(reports(method_body(<<~RUBY))).to eq([]), write
          h = {}
          h[:k] ||= 0
          begin
            c.call
            #{write}
          ensure
            puts "zero" if h[:k] == 0
          end
        RUBY
      end
    end

    # Ruby prints "old" in each. The evaluator does not follow the writes under the lambda's default.
    it "is silent on the contents of what the body writes into" do
      [["v = { k: 1 }", "v.delete(:k)", "v[:k] == 1"],
       ["@@v = []", "->(q = (@@v << 1)) { q }.call", "@@v.size == 0"]].each do |init, write, test|
        expect(reports(method_body(<<~RUBY))).to eq([]), write
          #{init}
          begin
            c.call
            #{write}
          ensure
            puts "old" if #{test}
          end
        RUBY
      end
    end
  end

  # What the body writes nowhere, but holds as another object where it finishes. With `t` true (or the constant or the
  # attribute set), the `return` leaves through the clause and Ruby prints "set".
  describe "a narrowing of the body" do
    it "is silent on a local" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        x = t ? 1 : nil
        begin
          return if x
          c.call
        ensure
          puts "set" if x
        end
      RUBY
    end

    it "is silent on a reader called on a local or an instance variable" do
      %w[box @box].each do |name|
        expect(reports(method_body(<<~RUBY), sig: signatures)).to eq([]), name
          #{name} = Box.new
          begin
            return if #{name}.r.is_a?(Integer)
            c.call
          ensure
            puts "set" if #{name}.r
          end
        RUBY
      end
    end

    # The body writes the attribute where the evaluator does not follow it. Ruby prints "set".
    it "is silent on a reader narrowed before the `begin`, whose attribute the body writes" do
      expect(reports(method_body(<<~RUBY), sig: signatures)).to eq([])
        box = Box.new
        return if box.r.is_a?(Integer)
        begin
          ->(q = (box.r = 1)) { q }.call
          c.call
        ensure
          puts "set" if box.r
        end
      RUBY
    end

    it "is silent on a constant" do
      %w[LIMIT Subject::LIMIT].each do |name|
        expect(reports(method_body(<<~RUBY, others: "LIMIT = [nil, true].sample"))).to eq([]), name
          begin
            return if #{name}
          ensure
            puts "set" if #{name}
          end
        RUBY
      end
    end

    # Ruby prints "unset" on every path: the guard ran before the `begin`.
    it "still reports on one the `begin` was entered with" do
      { "x = t ? 1 : nil\nreturn if x" => "x", "return if LIMIT" => "LIMIT",
        "box = Box.new\nreturn if box.r.is_a?(Integer)" => "box.r" }.each do |guard, name|
        source = method_body(<<~RUBY, others: "LIMIT = [nil, true].sample")
          #{guard}
          begin
            c
          ensure
            puts "unset" unless #{name}
          end
        RUBY
        expect(reports(source, sig: signatures)).to eq([condition]), name
      end
    end
  end

  describe "a call that may rebind the name" do
    # `switch!` runs in an arm the evaluator folds away, so no scope shows its write. Ruby prints "off".
    it "is silent where the program gives the name another value" do
      %w[@on @@on $on].each do |name|
        expect(reports(method_body(<<~RUBY, others: "def switch! = #{name} = 2"))).to eq([]), name
          #{name} = 1
          begin
            begin
              done = false
              Integer("zz")
              done = true
            ensure
              switch! unless done
            end
          ensure
            puts "off" if #{name} == 2
          end
        RUBY
      end
    end

    # Ruby prints "on" on every path.
    it "still reports where the program gives it none" do
      expect(reports(method_body(<<~RUBY))).to eq([condition])
        @on = 1
        begin
          c.call
        ensure
          puts "on" if @on == 1
        end
      RUBY
    end

    it "still reports where the body calls nothing" do
      expect(reports(method_body(<<~RUBY, others: "def switch! = @on = 2"))).to eq([condition])
        @on = 1
        begin
          t
        ensure
          puts "on" if @on == 1
        end
      RUBY
    end
  end

  describe "the parts of the `begin`" do
    # Ruby prints "zero".
    it "is silent on a write of an inner `ensure` clause, and of the body around one" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        $v = 0
        begin
          begin
            c.call
          ensure
            c.to_s
            c.call
            $v = 1
          end
        ensure
          puts "zero" if $v == 0
        end
      RUBY
    end

    # Ruby prints "two" in each.
    it "is silent on a write of a rescue clause, also where the clause writes the old value back" do
      ["raise", "c.call\n@@v = 1"].each do |ending|
        expect(reports(method_body(<<~RUBY))).to eq([]), ending
          @@v = 1
          begin
            c.call
          rescue RuntimeError
            @@v = 2
            #{ending}
          ensure
            puts "two" if @@v == 2
          end
        RUBY
      end
    end

    # Ruby prints "one".
    it "is silent on a write of the `else`" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        $v = 0
        begin
          c.to_s
        rescue ArgumentError
          return
        else
          $v = 1
          c.call
          $v = 0
        ensure
          puts "one" if $v == 1
        end
      RUBY
    end

    # Ruby prints "one" on every path: the method the body defines does not run.
    it "still reports on what only a nested `def` writes" do
      expect(reports(method_body(<<~RUBY))).to eq([condition])
        v = 1
        begin
          def later = v = 1
          c.call
        ensure
          puts "one" if v == 1
        end
      RUBY
    end

    # Ruby prints "zero": the header of `class <<` runs in the method's frame.
    it "is silent on a write in the header of a singleton class" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        $v = 1
        begin
          class << (c.call; $v = 0; o); end
        ensure
          puts "one" if $v == 1
        end
      RUBY
    end
  end

  # A clause in an operand position in which no name floors is typed from the scope around the `begin` (#4037), so a
  # mark there must not bring in the scope the `begin` leaves.
  describe "a `begin` in an operand position" do
    # Ruby prints "JOB-1": the raise comes before the write.
    { "a global" => "$job", "a class variable" => "@@job" }.each do |kind, name|
      it "reads #{kind} as before the `begin`, and adds no report" do
        [["o.report(", ")"], ["return ", ""], ["[", "]"]].each do |opening, closing|
          source = method_body(<<~RUBY)
            #{name} = "job-1"
            #{opening}begin
              c.call
              #{name} = nil
              :done
            ensure
              Rigor.dump_type(#{name})
              puts #{name}.upcase if $!
            end#{closing}
          RUBY
          expect(reports(source)).to eq([]), opening
          expect(dumps(source)).to eq(['"job-1"']), opening
        end
      end
    end

    # Ruby prints "one": a known limit, and the report is the one there was. #4037 is to enter the clause from its raise
    # sources.
    it "still reports a condition the body may have changed" do
      expect(reports(method_body(<<~RUBY))).to eq([condition])
        $v = 0
        o.report(begin
          $v = 1
          c.call
        ensure
          puts "one" if $v == 1
        end)
      RUBY
    end

    # The local the clause mentions floors, as at statement level.
    it "keeps the floor of a local the body writes" do
      expect(dumps(method_body(<<~RUBY))).to eq(["Dynamic[top]"])
        job = "job-1"
        o.report(begin
          c.call
          job = nil
        ensure
          Rigor.dump_type(job)
        end)
      RUBY
    end
  end

  describe "a mark in the clause" do
    # Ruby prints "zero" for each use.
    it "follows the value into what is computed from it" do
      ["was = $v\nputs 'zero' if was == 0", "$v += 0\nputs 'zero' if $v == 0"].each do |use|
        expect(reports(method_body(<<~RUBY))).to eq([]), use
          $v = 0
          begin
            c.call
            $v = 1
          ensure
            #{use}
          end
        RUBY
      end
    end

    # Ruby prints "count" when `t` is true: the `return` leaves through the clause.
    it "withholds `flow.unreachable-clause` too" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        x = t ? 1 : "s"
        begin
          return if x.is_a?(Integer)
          c.call
        ensure
          case x
          when Integer then puts "count"
          when String then puts "name"
          end
        end
      RUBY
    end

    # Ruby prints "five" on every path.
    it "ends at a write of a plain value" do
      [["$v", "$v = 5"], ["$v", "$v, _b = 5, 6"], ["@@v", "@@v = 5"],
       ["@@v", "@@v, _b = 5, 6"]].each do |name, write|
        expect(reports(method_body(<<~RUBY))).to eq([condition]), write
          #{name} = 0
          begin
            c.call
            #{name} = 1
          ensure
            #{write}
            puts "five" if #{name} == 5
          end
        RUBY
      end
    end
  end

  describe "what a jump in the clause carries" do
    # Ruby prints "again": the second pass reads what the first one's jump left.
    it "reaches the next pass of the loop or block" do
      [["v", "[1, 2].each do", "next"], ["$v", "[1, 2].each do", "next"], ["$v", "for _x in [1, 2]", "next"],
       ["$v", "[1].each do", "redo if t"]].each do |name, opening, jump|
        expect(reports(method_body(<<~RUBY))).to eq([]), "#{opening} #{jump}"
          again = false
          #{name} = 1
          #{opening}
            again ||= (#{name} == "b")
            #{name} = "b"
            begin
              c.call
              #{name} = "a"
            ensure
              #{jump}
            end
          end
          puts "again" if again
        RUBY
      end
    end

    # Ruby prints "seen" in each.
    it "is what a rescue clause or the `else` wrote, too" do
      { "c.call\nrescue RuntimeError\nv = 3\nraise" => 3,
        "c.to_s\nrescue ArgumentError\nreturn\nelse\nc.call\nv = 3" => 2 }.each do |parts, value|
        expect(reports(method_body(<<~RUBY))).to eq([]), parts
          v = 1
          [1].each do
            v = 2
            begin
              #{parts}
            ensure
              break
            end
          end
          puts "seen" if v == #{value}
        RUBY
      end
    end

    # Ruby prints "b" when `t` is true.
    it "is read in the branch the loop or block is in" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        if t
          $v = 1
          [1].each do
            $v = "b"
            begin
              c.call
              $v = "a"
            ensure
              next
            end
          end
          puts "b" if $v == "b"
        end
      RUBY
    end

    # Ruby prints "kept" in each.
    it "is a variable the loop or block is the first to bind" do
      [["for _x in [1]", "v"], ["[1].each do", "@v"]].each do |opening, name|
        expect(reports(method_body(<<~RUBY))).to eq([]), name
          #{opening}
            #{name} = :running
            begin
              c.call
              #{name} = :done
            ensure
              break
            end
          end
          puts "kept" if #{name} == :running
        RUBY
      end
    end

    # Ruby prints "kept".
    it "leaves every loop and block around it" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        $s = :init
        [1].each do
          $s = :running
          [1].each do
            begin
              c.call
              $s = :done
            ensure
              break
            end
          end
        end
        puts "kept" if $s == :running
      RUBY
    end

    # Ruby prints "b" in each.
    it "is read under a condition, in a `for` or `until` loop, and from an inner `begin`" do
      [["for _x in [1]", "break if c", "end"], ["[1].each do", "begin; c.to_s; ensure; next; end", "end"],
       ["until t", "redo if c.nil?; break", "end"]].each do |opening, jump, closing|
        expect(reports(method_body(<<~RUBY))).to eq([]), opening
          $v = 1
          #{opening}
            $v = "b"
            begin
              c.call
              $v = "a"
            ensure
              #{jump}
            end
          #{closing}
          puts "b" if $v == "b"
        RUBY
      end
    end

    # The `begin` writes the value the local already has. Ruby prints "one" on every path.
    it "still reports where the clause holds no jump, or only one out of a block or method in it" do
      ["c.to_s", "[1].each { next }", "def later = [1].each { next }"].each do |clause|
        expect(reports(method_body(<<~RUBY))).to eq([condition]), clause
          x = 1
          [1].each do
            begin
              c.call
              x = 1
            ensure
              #{clause}
            end
          end
          puts "one" if x == 1
        RUBY
      end
    end

    # The same writes with a jump, so that the control above is not silent for another reason.
    it "withholds that report where the clause jumps" do
      expect(reports(method_body(<<~RUBY))).to eq([])
        x = 1
        [1].each do
          begin
            c.call
            x = 1
          ensure
            next
          end
        end
        puts "one" if x == 1
      RUBY
    end
  end

  describe ".mark" do
    it "gives no reason of its own, and keeps those a mark has (#4139)" do
      node = Prism.parse("begin\n  x = 1\nensure\n  x\nend").value.statements.body.first
      entry = Rigor::Scope.empty.with_local(:x, Rigor::Type::Combinator.constant_of(0))
      left = entry.with_local(:x, Rigor::Type::Combinator.constant_of(1))
      expect(described_class.mark(node, left, entry, left).report_doubts[%i[local x]].to_a).to eq([])
      redone = left.with_report_doubt(%i[local x], :redo)
      expect(described_class.mark(node, redone, entry, redone).report_doubts[%i[local x]]).to contain_exactly(:redo)
    end
  end

  describe ".exports" do
    # Every statement list of `source`, once its tree is primed.
    def statement_lists(source)
      root = Prism.parse(source).value
      described_class.prime(root)
      lists = []
      visit = lambda do |node|
        lists << node if node.is_a?(Prism::StatementsNode)
        node.compact_child_nodes.each(&visit)
      end
      visit.call(root)
      lists
    end

    before { Rigor::RunScopedSlots.release }

    let(:jumping) do
      <<~RUBY
        outer = 1
        def m
          kept = 1
          [1].each do
            before = 1
            begin
              v = 1
            ensure
              next
            end
          end
        end
      RUBY
    end

    it "holds the statements around the loop, and none inside it or outside the method" do
      lists = statement_lists(jumping)
      held = lists.flat_map(&:body).select do |statement|
        described_class.exports(lists.first).key?(described_class.offset_key(statement))
      end
      expect(held.map { |statement| statement.slice.lines.first.chomp }).to eq(["[1].each do"])
      expect(described_class.exports(lists.first).values).to eq([Set[%i[local v]]])
    end

    it "walks a file once, and gives every statement list the one table" do
      allow(described_class).to receive(:visit).and_call_original
      root = Prism.parse(jumping).value
      2.times { described_class.prime(root) }
      expect(described_class.exports(root.statements)).to equal(described_class.exports(root.statements.body.last.body))
      expect(described_class).to have_received(:visit).with(an_instance_of(Prism::ProgramNode), any_args).once
    end

    it "reads a file whose bytes are not valid in its encoding" do
      expect(described_class.exports(statement_lists("# \xFF\n#{jumping}").first).size).to eq(1)
    end

    it "does not walk a file with no `ensure`, or with one and no jump" do
      allow(described_class).to receive(:visit)
      ["[1].each { next }", "begin\n  1\nensure\n  2\nend"].each do |source|
        expect(described_class.exports(statement_lists(source).first)).to be_empty
      end
      expect(described_class).not_to have_received(:visit)
    end

    it "answers nothing for a tree no index holds, and takes no sub-tree for a file" do
      root = Prism.parse(jumping).value
      described_class.prime(root.statements)
      expect(described_class.exports(root.statements)).to be_empty
    end
  end
end
