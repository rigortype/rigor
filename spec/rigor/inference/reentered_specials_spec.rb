# frozen_string_literal: true

require "spec_helper"
require "prism"

# Issue #1375, #1439 — a loop's predicate and body run again after they ran, so the head of the loop reads a match
# global the scope before it narrowed, or a bound `$?`, only when one pass over the loop returns to the head with that
# binding unchanged. Otherwise each bound match global reads `Dynamic[top]` there and `$?` is unbound.
#
# Every program below was run under the Flake's Ruby; the comment on it gives what it printed.
RSpec.describe Rigor::Inference::ReenteredSpecials do
  let(:combinator) { Rigor::Type::Combinator }
  let(:scope) { Rigor::Scope.empty(environment: Rigor::Environment.default) }
  let(:string_t) { combinator.nominal_of("String") }
  let(:status_t) { combinator.nominal_of("Process::Status") }
  let(:floor_t) { combinator.untyped }

  def statements(source) = Prism.parse(source).value.statements
  def first_statement(source) = statements(source).body.first

  describe ".settle" do
    let(:head) { scope.with_global(:$1, string_t).with_global(:$?, status_t) }

    it "keeps the head when every scope that returns to it binds the same match globals and `$?`" do
      rebuilt = scope.with_global(:$1, combinator.nominal_of("String")).with_global(:$?, status_t)

      expect(described_class.settle(head) { [head, rebuilt] }).to equal(head)
    end

    it "reads every bound match global as `Dynamic[top]` when one returning scope binds one otherwise" do
      narrowed = head.with_global(:$~, combinator.nominal_of("MatchData"))
      settled = described_class.settle(narrowed) { [narrowed, narrowed.with_global(:$1, combinator.constant_of(nil))] }

      expect(settled.global(:$1)).to eq(floor_t)
      expect(settled.global(:$~)).to eq(floor_t)
      expect(settled.global(:$?)).to eq(status_t)
    end

    it "reads them as `Dynamic[top]` when a returning scope no longer binds one" do
      settled = described_class.settle(head) { [head.forget_match_globals] }

      expect(settled.global(:$1)).to eq(floor_t)
      expect(settled.global(:$?)).to eq(status_t)
    end

    it "keeps them when a returning scope binds one more than the head does" do
      expect(described_class.settle(head) { [head.with_global(:$2, string_t)] }).to equal(head)
    end

    it "leaves `$?` unbound when a returning scope does not bind it, and the match globals as they were" do
      settled = described_class.settle(head) { [head, head.forget_last_status] }

      expect(settled.global(:$?)).to be_nil
      expect(settled.global(:$1)).to eq(string_t)
    end

    # The gate is a cost bound: the pass a region is asked for is an evaluation of its body.
    it "asks for no pass when the head binds no `$?` and no match global but to `Dynamic[top]`" do
      plain = scope.with_global(:$stdout, string_t).with_global(:$1, floor_t)

      expect { |pass| described_class.settle(plain, &pass) }.not_to yield_control
      expect { |pass| described_class.settle(scope, &pass) }.not_to yield_control
    end

    it "asks for one when only `$?` is bound, or only a narrowed match global" do
      status_only = scope.with_global(:$?, status_t)
      match_only = scope.with_global(:$1, floor_t).with_global(:$2, string_t)

      expect(described_class.settle(status_only) { [scope] }.global(:$?)).to be_nil
      expect(described_class.settle(match_only) { [scope] }.global(:$2)).to eq(floor_t)
    end
  end

  describe ".widened" do
    # The scope the last statement of `source`, a loop, is evaluated from, with specials bound, and the loop.
    def loop_entry(source)
      tree = Prism.parse(source).value
      node = tree.statements.body.last
      entry = Rigor::Inference::ScopeIndexer.index(tree, default_scope: scope)[node]
      [entry.with_cvar(:@@n, combinator.constant_of(2)).with_global(:$1, string_t)
            .with_global(:$~, combinator.constant_of(nil)).with_global(:$?, status_t).with_global(:$_, string_t), node]
    end

    let(:source) do
      <<~RUBY
        i = 0
        kept = 1
        buf = [1]
        @on = false
        $sep = ','
        while (kept += 0) < 3
          i += 1
          buf << i
          fresh = 1
        end
      RUBY
    end

    it "reads every bound instance variable, class variable and global, and each written or mutated local, untyped" do
      entry, node = loop_entry(source)
      widened = described_class.widened(entry, node.statements)

      expect([entry.local(:i), entry.local(:buf), entry.ivar(:@on), entry.global(:$sep)].map { |t| t.describe(:short) })
        .to eq(["0", "[1]", "false", '","'])
      expect([widened.local(:i), widened.local(:buf), widened.ivar(:@on), widened.cvar(:@@n), widened.global(:$sep)])
        .to all(eq(floor_t))
      expect(widened.local(:kept)).to eq(combinator.constant_of(1))
      expect(widened.local(:fresh)).to be_nil
    end

    it "leaves the match globals, `$_` and `$?` as the entry binds them" do
      entry, node = loop_entry(source)
      widened = described_class.widened(entry, node.statements)

      expect(%i[$1 $~ $? $_].map { |name| widened.global(name) })
        .to eq([string_t, combinator.constant_of(nil), status_t, string_t])
    end

    it "reads the locals of every region it is given, and skips a region that is absent" do
      entry, node = loop_entry(source)
      widened = described_class.widened(entry, nil, node.predicate)

      expect(widened.local(:kept)).to eq(floor_t)
      expect(widened.local(:i)).to eq(combinator.constant_of(0))
    end
  end

  describe ".redo_bound" do
    it "widens as `.widened` does and forgets `$~`, `$_` and `$?`" do
      entry = scope.with_local(:i, combinator.constant_of(0)).with_ivar(:@on, combinator.constant_of(false))
                   .with_global(:$1, string_t).with_global(:$?, status_t).with_global(:$_, string_t)
      bound = described_class.redo_bound(statements("i += 1"), entry)

      expect([bound.local(:i), bound.ivar(:@on)]).to all(eq(floor_t))
      expect(%i[$1 $? $_].map { |name| bound.global(name) }).to all(be_nil)
    end
  end

  # The pass handed in answers the scope it was given, so the scope that returns to the head is the predicate's
  # continue edge, and each example reads which edge that was.
  describe ".loop_head and .for_head" do
    # `[match edge, no-match edge]` of the predicate every loop here tests. `Regexp#=~` sets `$~` on both outcomes.
    def edges
      Rigor::Inference::Narrowing.predicate_scopes(first_statement("/(\\d+)/ =~ s"), scope.with_local(:s, string_t))
    end

    let(:calls) { [] }
    let(:pass) do
      lambda do |part, from, body|
        calls << [part.class, body]
        from
      end
    end

    it "returns a `while` on the predicate's truthy edge and an `until` on its falsey edge" do
      matched, failed = edges

      expect(described_class.loop_head(matched, first_statement("while /(\\d+)/ =~ s; end"), pass)).to equal(matched)
      expect(described_class.loop_head(failed, first_statement("until /(\\d+)/ =~ s; end"), pass)).to equal(failed)
      expect(described_class.loop_head(matched, first_statement("until /(\\d+)/ =~ s; end"), pass).global(:$1))
        .to eq(floor_t)
      expect(described_class.loop_head(failed, first_statement("while /(\\d+)/ =~ s; end"), pass).global(:$1))
        .to eq(floor_t)
    end

    it "runs a `while` body after the predicate, and a `begin … end while` body before it" do
      matched = edges.first
      described_class.loop_head(matched, first_statement("while /(\\d+)/ =~ s; s; end"), pass)
      pre = calls.dup
      calls.clear
      described_class.loop_head(matched, first_statement("begin; s; end while /(\\d+)/ =~ s"), pass)

      expect(pre).to eq([[Prism::CallNode, false], [Prism::StatementsNode, true]])
      expect(calls).to eq([[Prism::StatementsNode, true], [Prism::CallNode, false]])
    end

    # A body that drops the binding and a predicate that binds it again: the `begin … end while` returns to its head
    # with it, the `while` does not.
    it "compares the head with the scope past whichever part runs last" do
      matched = edges.first
      dropping = ->(_part, from, body) { body ? from.forget_match_globals : from }

      post = described_class.loop_head(matched, first_statement("begin; s; end while /(\\d+)/ =~ s"), dropping)
      pre = described_class.loop_head(matched, first_statement("while /(\\d+)/ =~ s; s; end"), dropping)

      expect(post).to equal(matched)
      expect(pre.global(:$1)).to eq(floor_t)
    end

    it "settles a `for` body over one pass of its statements, and a body with none as it is" do
      head = scope.with_global(:$1, string_t)
      dropping = ->(_part, from, _body) { from.forget_match_globals }

      expect(described_class.for_head(head, first_statement("for x in xs; x; end"),
                                      dropping).global(:$1)).to eq(floor_t)
      expect(described_class.for_head(head, first_statement("for x in xs; x; end"), pass)).to equal(head)
      expect(described_class.for_head(head, first_statement("for x in xs; end"), dropping)).to equal(head)
      expect(calls).to eq([[Prism::StatementsNode, true]])
    end
  end

  describe "a loop read through the analyzer", type: :runner do
    def analyzed(source)
      analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}))
    end

    def dumped_types(result)
      result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end
    end

    # The rule of every diagnostic a stale or forgotten binding draws.
    def reports(result)
      result.diagnostics.filter_map do |diagnostic|
        rule = diagnostic.rule.to_s
        rule if %w[call.undefined-method call.possible-nil-receiver].include?(rule) || rule.start_with?("flow.always")
      end
    end

    def rebinding_loops = <<~'RUBY'
      def over_until(s, items) # Ruby: over_until("ab", %w[z z z]) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        i = 0
        out = []
        until i >= items.size
          dump_type($1)
          out << $1.upcase if i > 0
          case items[i]
          when /(z)/ then 1
          end
          i += 1
        end
        out
      end

      def over_for(s, items) # Ruby: over_for("ab", %w[z z z]) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        out = []
        for it in items
          dump_type($1)
          v = $1
          out << v.upcase if v
          it =~ /(z)/
        end
        out
      end

      def post_condition(s, items) # Ruby: post_condition("ab", %w[z z z]) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        i = 0
        out = []
        begin
          dump_type($1)
          out << $1.upcase if i > 0
          items[i] =~ /(z)/
          i += 1
        end while i < items.size
        out
      end

      def in_predicate(s, items) # Ruby: in_predicate("ab", %w[z z z]) => ["Z", "Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        i = 0
        out = []
        while (dump_type($1); out << $1.upcase if i > 0; i < items.size)
          items[i] =~ /(z)/
          i += 1
        end
        out
      end

      def inner_loop(s, items) # Ruby: inner_loop("ab", %w[z z z]) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        out = []
        i = 0
        while i < items.size
          j = 0
          while j < 1
            dump_type($1)
            out << $1.upcase if i > 0
            j += 1
          end
          items[i] =~ /(z)/
          i += 1
        end
        out
      end

      def block_in_body(s, items) # Ruby: block_in_body("ab", %w[z z]) => ["Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        i = 0
        out = []
        while i < items.size
          dump_type($1)
          out << $1.upcase if i > 0
          [items[i]].each { |x| x =~ /(z)/ }
          i += 1
        end
        out
      end

      def modifier(s, items) # Ruby: modifier("ab", %w[z z]) => ["-", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        i = 0
        out = []
        (out << ($1 ? $1.upcase : "-"); dump_type($1); items[i] =~ /(z)/; i += 1) while i < items.size
        out
      end
    RUBY

    # Each method returns on a successful match, so `$1` is `nil` where the loop starts, and a later pass reads the
    # match an earlier one ran. Before the fix every head read `nil` and all but `over_for`, `block_in_body` and
    # `modifier` reported `undefined method 'upcase' for nil`.
    it "reads a match global the body rebinds as `Dynamic[top]` at the head, in every loop form" do
      result = analyzed(rebinding_loops)

      expect(dumped_types(result)).to eq(["Dynamic[top]"] * 7)
      expect(reports(result)).to be_empty
    end

    # The issue's program: the head read `String` on every pass.
    it "reads the match edge's global as `Dynamic[top]` too" do
      result = analyzed(<<~'RUBY')
        def match_edge(s, items) # Ruby: match_edge("a1", %w[q q]) => ["1", nil]
          out = []
          if s =~ /(\d+)/
            i = 0
            while i < items.size
              out << $1
              dump_type($1)
              items[i] =~ /(z)/
              i += 1
            end
          end
          out
        end
      RUBY

      expect(dumped_types(result)).to eq(["Dynamic[top]"])
    end

    def keeping_loops = <<~'RUBY'
      def helper(x) = x =~ /(q)/

      def no_matcher(s, items) # Ruby: no_matcher("a1", %w[q q]) => ["1", "1"]
        return [] unless s =~ /(\d+)/
        i = 0
        out = []
        while i < items.size
          dump_type($1)
          out << $1.upcase
          i += 1
        end
        out
      end

      def callee_matches(s, items) # Ruby: callee_matches("a1", %w[q q]) => ["1", "1"]
        return [] unless s =~ /(\d+)/
        i = 0
        out = []
        while i < items.size
          dump_type($1)
          out << $1.upcase
          helper(i.to_s)
          i += 1
        end
        out
      end

      def nested(s, items) # Ruby: nested("a1", %w[q q]) => ["1", "1", "1", "1"]
        return [] unless s =~ /(\d+)/
        out = []
        for a in items
          for b in items
            dump_type($1)
            out << $1.upcase
          end
        end
        out
      end

      def rematched(s, items) # Ruby: rematched("a1", %w[b2 c3 x d4]) => ["1", "2", "3"]
        return [] unless s =~ /(\d+)/
        i = 0
        out = []
        while i < items.size
          dump_type($1)
          out << $1.upcase
          break unless items[i] =~ /(\d+)/
          i += 1
        end
        out
      end

      def leaves_on_match(s, items) # Ruby: leaves_on_match("a1", %w[a q b]) => ["1", "1"]
        return [] unless s =~ /(\d+)/
        i = 0
        out = []
        while i < items.size
          dump_type($1)
          out << $1.upcase
          if items[i] == "q"
            "z" =~ /(z)/
            break
          end
          i += 1
        end
        out
      end

      def predicate_rebinds(s, items) # Ruby: predicate_rebinds("a1", %w[b2 c3 x]) => ["1", "2", "3"]
        return [] unless s =~ /(\d+)/
        i = 0
        out = []
        begin
          dump_type($1)
          out << $1.upcase
          items[i] =~ /(x)?/
          i += 1
        end while items[i - 1] =~ /(\d+)/
        out
      end
    RUBY

    # `String?` at these heads would report each `upcase` as a possible nil receiver, on programs Ruby runs.
    it "keeps the narrowing where no pass returns to the head without it" do
      result = analyzed(keeping_loops)

      expect(dumped_types(result)).to eq(["String"] * 6)
      expect(reports(result)).to be_empty
    end

    it "reads the predicate's own match in the body, whatever the head read" do
      result = analyzed(<<~'RUBY')
        def predicate_match(s, items) # Ruby: predicate_match("ab", %w[z z]) => ["Z", "Z"]
          s = "#{s}"
          return if s =~ /(\d+)/
          i = 0
          out = []
          while items[i] =~ /(z)/
            dump_type($1)
            out << $1.upcase
            i += 1
          end
          out
        end
      RUBY

      expect(dumped_types(result)).to eq(["String"])
      expect(reports(result)).to be_empty
    end

    def evaluated_loops = <<~'RUBY'
      def by_lookup(s, items, pat) # Ruby: by_lookup("ab", %w[z z z], /(z)/) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        i = 0
        out = []
        while i < items.size
          dump_type($1)
          out << $1.upcase if i > 0
          x = items[i][pat]
          i += 1
        end
        out
      end

      def behind_flag(s, items) # Ruby: behind_flag("ab", %w[z z z z]) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        first = true
        i = 0
        out = []
        while i < items.size
          dump_type($1)
          out << $1.upcase if i > 1
          items[i] =~ /(z)/ unless first
          first = false
          i += 1
        end
        out
      end

      def for_behind_flag(s, items) # Ruby: for_behind_flag("ab", %w[z z z z]) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        first = true
        seen = 0
        out = []
        for item in items
          dump_type($1)
          out << $1.upcase if seen > 1
          item =~ /(z)/ unless first
          first = false
          seen += 1
        end
        out
      end

      def behind_predicate_write(s, items) # Ruby: behind_predicate_write("ab", %w[z z z z]) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        i = 0
        n = 0
        out = []
        while (n += 1) <= items.size
          dump_type($1)
          out << $1.upcase if n > 2
          items[i] =~ /(z)/ if n > 1
          i += 1
        end
        out
      end

      class Flip
        def initialize = (@on = false)
        def on! = (@on = true)

        def run(s, items) # Ruby: Flip.new.run("ab", %w[z z z z]) => ["Z", "Z"]
          s = "#{s}"
          return if s =~ /(\d+)/
          @on = false
          i = 0
          out = []
          while i < items.size
            dump_type($1)
            out << $1.upcase if i > 1
            items[i] =~ /(z)/ if @on
            on!
            i += 1
          end
          out
        end
      end

      def on_next_path(s, items) # Ruby: on_next_path("ab", %w[a b c]) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        i = 0
        out = []
        while i < items.size
          dump_type($1)
          out << $1.upcase if i > 0
          i += 1
          if i.odd?
            "z" =~ /(z)/
            next
          end
        end
        out
      end

      def no_body(s, items) # Ruby: no_body("ab", %w[z z q]) => ["Z", "Z"]
        s = "#{s}"
        return if s =~ /(\d+)/
        i = -1
        out = []
        while (dump_type($1); out << $1.upcase if i >= 0; items[i += 1] =~ /(z)/); end
        out
      end

      def carried(s, rest) # Ruby: carried("a1", %w[b2 c3 x]) => ["1", "2", "3"]
        return [] unless s =~ /(\d+)/
        ok = true
        out = []
        while ok
          dump_type($1)
          out << $1.upcase
          ok = rest.shift =~ /(\d+)/
        end
        out
      end
    RUBY

    # What a second scan of the body for matchers would miss, each reported before the fix.
    it "finds the rebinding by evaluating the pass, from bindings no first pass holds" do
      result = analyzed(evaluated_loops)

      expect(dumped_types(result)).to eq(["Dynamic[top]"] * 8)
      expect(reports(result)).to be_empty
    end

    # The pass reaches no jump sink and records nothing: the `return` it walks, from a widened `i`, joins no return
    # type, and the body's one `dump_type` is reported once.
    it "leaves the method's inferred return type and the body's diagnostics as they were" do
      result = analyzed(<<~'RUBY')
        def found(s, items) # Ruby: found("a1", %w[q z]) => "z"
          return :none unless s =~ /(\d+)/
          i = 0
          while i < items.size
            dump_type($1)
            return items[i] if items[i] =~ /(z)/
            i += 1
          end
          :done
        end
        dump_type(found("a1", %w[q z]))
      RUBY

      expect(dumped_types(result)).to contain_exactly("Dynamic[top]", %("q" | "z" | :done | :none))
      expect(result.diagnostics.size).to eq(2)
    end

    it "still reports a read no loop stands before, and reads `String?` past a loop that matched" do
      result = analyzed(<<~'RUBY')
        def no_loop(s) # Ruby: no_loop("ab") raises NoMethodError
          s = "#{s}"
          return if s =~ /(\d+)/
          $1.upcase
        end

        def past_the_loop(s, items) # Ruby: past_the_loop("ab", %w[z q]) => nil
          s = "#{s}"
          return if s =~ /(\d+)/
          i = 0
          while i < items.size
            items[i] =~ /(z)/
            i += 1
          end
          dump_type($1)
          $1
        end
      RUBY

      expect(reports(result)).to eq(["call.undefined-method"])
      expect(dumped_types(result)).to eq(["String?"])
    end

    # The cost of the floor: Ruby raises `NoMethodError` on the first pass here, and before the fix this was reported.
    it "gives up the report on a head read that only the first pass makes wrong" do
      result = analyzed(<<~'RUBY')
        def first_pass_nil(s, items) # Ruby: first_pass_nil("ab", %w[z]) raises NoMethodError
          s = "#{s}"
          return if s =~ /(\d+)/
          i = 0
          while i < items.size
            $1.upcase
            items[i] =~ /(z)/
            i += 1
          end
        end
      RUBY

      expect(reports(result)).to be_empty
    end

    def status_loops = <<~RUBY
      def rescued_while(n)
        system("true")
        while n > 0
          dump_type($?)
          begin
            system("true")
          rescue Interrupt
          end
          n -= 1
        end
      end

      def rescued_for(xs)
        system("true")
        for x in xs
          dump_type($?)
          (system("true") rescue nil)
        end
      end

      def rescued_predicate(n)
        system("true")
        while (dump_type($?); n > 0)
          begin
            system("true")
          rescue Interrupt
          end
          n -= 1
        end
      end

      def plain_while(n) # Ruby: plain_while(2) => [true, true]
        system("true")
        out = []
        while n > 0
          dump_type($?)
          out << $?.success?
          system("true")
          n -= 1
        end
        out
      end
    RUBY

    # Issue #1439. Ruby: pass 2 of `rescued_while` reads `$?` as nil when the `system` of pass 1 was interrupted
    # (`Timeout.timeout(0.2) { system("sleep 2") }` under `rescue Timeout::Error` printed `[Process::Status,
    # NilClass]` for `$?.class` on the two passes).
    it "reads `$?` unbound at the head of a loop whose pass may leave a rescue, and bound at any other" do
      result = analyzed(status_loops)

      expect(dumped_types(result)).to eq(["Dynamic[top]", "Dynamic[top]", "Dynamic[top]", "Process::Status"])
    end

    def mixed_loops = <<~'RUBY'
      def status_only(s, items) # Ruby: status_only("a1", %w[a b]) => ["1", "1"]
        return [] unless s =~ /(\d+)/
        system("true")
        out = []
        for it in items
          dump_type($1)
          dump_type($?)
          out << $1.upcase
          (system("true") rescue nil)
        end
        out
      end

      def match_only(s, items) # Ruby: match_only("ab", %w[a b]) => [true, true]
        s = "#{s}"
        return if s =~ /(\d+)/
        system("true")
        out = []
        for it in items
          dump_type($1)
          dump_type($?)
          out << $?.success?
          it =~ /(z)/
        end
        out
      end
    RUBY

    it "settles the match globals and `$?` apart" do
      result = analyzed(mixed_loops)

      expect(dumped_types(result)).to eq(["String", "Dynamic[top]", "Dynamic[top]", "Process::Status"])
      expect(reports(result)).to be_empty
    end

    # A `begin … end while` asks for its head on every pass ({StatementEvaluator#post_condition_entry}); the settled
    # head is kept, so the loop is asked for it as often as a `while` over the same body is.
    it "settles the head of a `begin … end while` once, however many passes ask for it" do
      requests = lambda do |source|
        count = 0
        allow(described_class).to receive(:loop_head).and_wrap_original do |original, *args|
          count += 1
          original.call(*args)
        end
        analyzed(source)
        count
      end

      pre = requests.call("i = 0\nwhile i < 3; i += 1; end")
      post = requests.call("i = 0\nbegin; i += 1; end while i < 3")

      expect(pre).to be_positive
      expect(post).to eq(pre)
    end
  end
end
