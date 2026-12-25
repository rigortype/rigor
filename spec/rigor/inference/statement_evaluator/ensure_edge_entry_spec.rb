# frozen_string_literal: true

require "spec_helper"

# ADR-139 slice E3 (#3106) — an `ensure` clause runs after the `begin` finished, after it raised, and after a `return`,
# `next` or `break` left it. What the clause is checked under, and what a jump in it leaves with, is the raise-edge
# entry (`Scope#at_raise_edge`) over the scopes the body, each rescue clause and the `else` moved through; the code
# after the `begin` still reads the scope a `begin` that finished leaves.
#
# Each example gives what Ruby 4.0 does with the program on the path the comment names.
RSpec.describe "the entry of an ensure clause", type: :runner do
  def signatures
    { "subject.rbs" => <<~RBS }
      class Box
        attr_accessor r: String?
        attr_accessor s: String
        def initialize: () -> void
        def clear!: () -> void
      end

      class Bag < Array[Integer]
        attr_accessor r: String?
      end

      class Subject
        @n: Hash[Symbol, Integer?]
        def m: (Hash[Symbol, String?] h, Hash[Symbol, Integer?] n, Box o, Bag b, untyped c) -> untyped
      end
    RBS
  end

  def diagnostics(source, sig: {})
    analyze(files: { "code.rb" => %(require "rigor/testing"\n#{source}) }, sig: sig).diagnostics
  end

  def dumps(source, sig: {})
    diagnostics(source, sig: sig).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.qualified_rule == "dump.type"
    end
  end

  # The rules reported, the probe's own `dump.type` rows left out.
  def reports(source, sig: {}) = diagnostics(source, sig: sig).map(&:qualified_rule) - ["dump.type"]

  # `body` as the method the signatures above declare.
  def declared(body)
    <<~RUBY
      class Box
        attr_accessor :r, :s

        def initialize = (@r = nil; @s = "s")
        def clear! = @r = nil
      end

      class Bag < Array
        attr_accessor :r
      end

      class Subject
        def initialize = @n = {}

        def m(h, n, o, b, c)
          #{body}
        end
      end
    RUBY
  end

  def under(keyword, before, body, clause) = declared("#{before}\nbegin\n#{body}\n#{keyword}\n#{clause}\nend")

  describe "a slot the body writes after a call that may raise" do
    # Ruby prints "zero" when `may` raises: the slot is still 0.
    it "folds no condition on it in the clause" do
      source = <<~RUBY
        def m1(c)
          h = {}
          h[:k] ||= 0
          begin
            c.call
            h[:k] += 1
          ensure
            Rigor.dump_type(h[:k])
            puts "zero" if h[:k] == 0
          end
        end
      RUBY
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end

    # Ruby prints "unset" when `c.call` raises: the slot was never written.
    it "folds no condition on a slot the body first writes" do
      expect(reports(<<~RUBY)).to eq([])
        def m2(c)
          h = {}
          begin
            c.call
            h[:k] ||= 0
          ensure
            puts "unset" unless h[:k] == 0
          end
        end
      RUBY
    end

    # Ruby returns 1 when `c.call` raises. The one report is the rule about the `return` itself.
    it "folds no condition a `return` in the clause hangs on" do
      expect(reports(<<~RUBY)).to eq(["flow.return-in-ensure"])
        def m9(c)
          h = {}
          h[:k] ||= 0
          begin
            c.call
            h[:k] += 1
          ensure
            return 1 if h[:k] == 0
          end
          2
        end
      RUBY
    end

    # Ruby prints "zero" when `c` is true: the `return` leaves through the clause before the write.
    it "folds no condition on it after a `return` out of the body" do
      expect(reports(<<~RUBY)).to eq([])
        def g09(c)
          h = {}
          h[:k] ||= 0
          begin
            return 1 if c
            h[:k] += 1
          ensure
            puts "zero" if h[:k] == 0
          end
        end
      RUBY
    end

    # Ruby holds 0 in the clause when `c.call` raises; the normal exit's `1 | 6` is not what it reads.
    it "does not read the normal exit's values after two writes" do
      expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
        def m4(c)
          h = {}
          h[:k] ||= 0
          begin
            c.call
            h[:k] ||= 5
            h[:k] += 1
          ensure
            Rigor.dump_type(h[:k])
          end
        end
      RUBY
    end
  end

  describe "a jump in the clause" do
    # Ruby prints "kept" when `c.call` raises: the `break` leaves with `:running`.
    it "leaves a loop with the body's write withheld" do
      source = <<~RUBY
        def g01(c, t)
          state = :init
          while t
            state = :running
            begin
              c.call
              state = :done
            ensure
              break
            end
          end
          Rigor.dump_type(state)
          puts "kept" if state == :running
        end
      RUBY
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq([":done | :init | Dynamic[top]"])
    end

    # Ruby prints "b" when `c.call` raises: the `next` leaves the block with "b".
    it "leaves a block with the body's write withheld" do
      source = <<~RUBY
        def g02(c)
          v = "a"
          [1].each do
            v = "b"
            begin
              c.call
              v = 1
            ensure
              next
            end
          end
          Rigor.dump_type(v)
          puts "b" if v == "b"
        end
      RUBY
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(['"a" | 1 | Dynamic[top]'])
    end
  end

  # The frame the sources are recorded from: a write the part resets before it ends binds the entry's object at the
  # `begin`'s exit, and only a scope inside that part shows the 1. Ruby prints "one" each time `c.call` raises.
  describe "a name a part of the begin writes and resets" do
    {
      "the body" => "x = 1\nc.call\nx = keep",
      "a rescue clause" => "c.call\nrescue RuntimeError\nx = 1\nc.call\nx = keep",
      "the else" => "keep.to_s\nrescue RuntimeError\nkeep.to_s\nelse\nx = 1\nc.call\nx = keep"
    }.each do |part, body|
      it "is withheld in the clause when #{part} does" do
        source = <<~RUBY
          def m(c)
            x = 0
            keep = x
            begin
              #{body}
            ensure
              Rigor.dump_type(x)
              puts "one" if x == 1
            end
          end
        RUBY
        expect(reports(source)).to eq([])
        expect(dumps(source)).to eq(["Dynamic[top]"])
      end
    end
  end

  # Issue #1257 — an operand call applies no effect to the scope, so every source binds the identical `[]`; the content
  # scan floors what the local can hold (`ClauseContentFloor`). Ruby prints "filled" when `c.call` raises.
  describe "a literal shape a call in an operand mutates" do
    it "reads its content floor in the clause" do
      source = <<~RUBY
        def fill!(xs) = xs << "x"

        def m(c)
          xs = []
          begin
            c.call(fill!(xs))
          ensure
            Rigor.dump_type(xs)
            puts "filled" unless xs.empty?
          end
        end
      RUBY
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(["Array[Dynamic[top]]"])
    end
  end

  describe "what the rule leaves alone" do
    # Ruby never prints: past a `begin` that finished the slot is 1.
    it "keeps the body's exit binding past the begin" do
      source = <<~RUBY
        def ctl_after(c)
          h = {}
          h[:k] ||= 0
          begin
            c.call
            h[:k] += 1
          ensure
            c.to_s
          end
          Rigor.dump_type(h[:k])
          puts "never" if h[:k] == 0
        end
      RUBY
      expect(reports(source)).to eq(["flow.always-truthy-condition"])
      expect(dumps(source)).to eq(["1"])
    end

    # Ruby runs `x.upcase` on "s".
    it "keeps a local the body writes past the begin" do
      source = <<~RUBY
        def t3(c)
          x = nil
          begin
            x = "s"
            c.call
          ensure
            c.to_s
          end
          Rigor.dump_type(x)
          x.upcase
        end
      RUBY
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(['"s"'])
    end

    # Ruby prints "one" on every path: nothing writes `n`.
    it "keeps a local the begin never writes in the clause" do
      source = <<~RUBY
        def t2(c)
          n = 1
          begin
            c.call
          ensure
            Rigor.dump_type(n)
            puts "one" if n == 1
          end
        end
      RUBY
      expect(reports(source)).to eq(["flow.always-truthy-condition"])
      expect(dumps(source)).to eq(["1"])
    end

    # Ruby prints "one" on every path: the clause's own statements are no source of its entry.
    it "keeps a local the clause itself writes" do
      source = <<~RUBY
        def own(c)
          begin
            c.call
          ensure
            n = 1
            Rigor.dump_type(n)
            puts "one" if n == 1
          end
        end
      RUBY
      expect(reports(source)).to eq(["flow.always-truthy-condition"])
      expect(dumps(source)).to eq(["1"])
    end

    # Ruby reads 0: the block parameter is another variable.
    it "keeps a local a block parameter shadows" do
      expect(dumps(<<~RUBY)).to eq(["0"])
        def t7(c)
          x = 0
          begin
            [1].each { |x| c.call(x) }
          ensure
            Rigor.dump_type(x)
          end
        end
      RUBY
    end

    # ADR-139's must-not-regress fixture: Ruby runs `1.succ` on the way out of the `return`.
    it "withholds a local a `return` out of the body carries" do
      source = <<~RUBY
        def t4
          x = nil
          begin
            x = 1
            return
          ensure
            Rigor.dump_type(x)
            x.succ
          end
        end
      RUBY
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end

    # Ruby runs `x.upcase` on "s" on every path: the retry widening's `Integer` is a value no raise carries here.
    it "gives a retried begin no exemption" do
      source = <<~RUBY
        def rt2(c)
          x = 0
          tries = 0
          begin
            x = "s"
            c.call
          rescue RuntimeError
            tries += 1
            retry if tries < 2
          ensure
            Rigor.dump_type(x)
            x.upcase
          end
        end
      RUBY
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end
  end

  # The sources are collected only for a clause that gets a second pass: one the check path records, or one holding a
  # jump while a sink is installed. A cost example: every other pass answers the same with or without them.
  describe "collecting the sources" do
    let(:scope) { Rigor::Scope.empty(environment: Rigor::Environment.default) }
    let(:plain) { "def m(c)\n  x = 0\n  begin\n    x = 1\n    c.call\n  ensure\n    x.to_s\n  end\nend\n" }

    def collections(&)
      count = 0
      trace = TracePoint.new(:c_call, :call) { |tp| count += 1 if tp.method_id == :ensure_collector }
      trace.enable(&)
      count
    end

    def index(source, widen_clauses:)
      program = Prism.parse(source).value
      collections { Rigor::Inference::ScopeIndexer.index(program, default_scope: scope, widen_clauses: widen_clauses) }
    end

    it "collects them on the check path" do
      expect(index(plain, widen_clauses: true)).to be_positive
    end

    it "collects none for a recorder that keeps the plain entry and a clause without a jump" do
      expect(index(plain, widen_clauses: false)).to eq(0)
    end

    it "collects none for a clause with no statement" do
      expect(index("def m(c)\n  begin\n    c.call\n  ensure\n  end\nend\n", widen_clauses: true)).to eq(0)
    end

    # The clause runs after a `begin` that finished too, so the scope it finished with is a source like any other:
    # here the only one that holds the write.
    it "takes the scope the begin finished with as a source" do
      node = Prism.parse("begin\n  x = 1\nensure\n  x\nend\n").value.statements.body.first
      entry = scope.with_local(:x, Rigor::Type::Combinator.constant_of(0))
      finished = entry.with_local(:x, Rigor::Type::Combinator.constant_of(1))
      sources = Rigor::Inference::RaiseSources.ensure_collector(node, entry)
      entered = Rigor::Inference::RaiseSources.ensure_entry(finished, sources)
      expect(entered&.local(:x)).to eq(Rigor::Type::Combinator.untyped)
    end

    it "collects them off the check path for a clause holding a jump under a sink" do
      body = Prism.parse(plain.sub("x.to_s", "return x")).value.statements.body.first.body
      count = collections do
        Rigor::Inference::StatementEvaluator.with_return_sink do
          Rigor::Inference::StatementEvaluator.new(scope: scope).evaluate(body)
        end
      end
      expect(count).to be_positive
    end
  end

  # A slot narrowing or a method-chain fact a raise edge cannot place reads `Dynamic[top]`. Removing it would hand
  # the read to the receiver's declared type, and a declared `V?` reports a `nil` no one stored. Ruby prints a value
  # in every example, whether or not `c.call` raises.
  describe "a fact on a declared receiver" do
    let(:read_slot) { "v = h[:k]\nRigor.dump_type(v)\nputs v.upcase" }

    slot = "v = h[:k]\nRigor.dump_type(v)\nputs v.upcase"
    count = "v = n[:k]\nRigor.dump_type(v)\nputs v.succ"
    chain = "v = o.r\nRigor.dump_type(v)\nputs v.upcase"
    rows = {
      "a slot set before the begin whose receiver the body writes at another key" =>
        ['h[:k] ||= "d"', "h[:j] = \"j\"\nc.call", slot],
      "a slot set before the begin that the body or-writes again" =>
        ['h[:k] ||= "d"', "c.call\nh[:k] ||= \"e\"", slot],
      "a slot set before the begin that the body adds to" =>
        ["n[:k] ||= 0", "c.call\nn[:k] += 1", count],
      "a chain the body tests again" =>
        ["return unless o.r.is_a?(String)", "c.call\nraise ArgumentError, \"gone\" unless o.r.is_a?(String)",
         chain],
      "a chain the body tests again after it mutates the receiver" =>
        ["return unless b.r.is_a?(String)", "c.call\nb.push(1)\nraise ArgumentError, \"gone\" unless b.r.is_a?(String)",
         "v = b.r\nRigor.dump_type(v)\nputs v.upcase"]
    }
    rows.each do |label, (before, body, clause)|
      it "is withheld in an ensure clause for #{label}" do
        source = under("ensure", before, body, clause)
        expect(reports(source, sig: signatures)).to eq([])
        expect(dumps(source, sig: signatures)).to eq(["Dynamic[top]"])
      end

      it "is withheld in a rescue clause for #{label}" do
        source = under("rescue RuntimeError", before, body, clause)
        expect(reports(source, sig: signatures)).to eq([])
        expect(dumps(source, sig: signatures)).to eq(["Dynamic[top]"])
      end
    end

    # The exit holds the narrowing and the entry does not, so it is the `ensure` edge's alone: a rescue clause starts
    # from the entry, which holds no fact to floor.
    it "is withheld in an ensure clause for a slot the body first or-writes" do
      source = under("ensure", "", "h[:k] ||= \"d\"\nc.call", read_slot)
      expect(reports(source, sig: signatures)).to eq([])
      expect(dumps(source, sig: signatures)).to eq(["Dynamic[top]"])
    end

    # The receiver is no local, so no content floor reaches it: the fold alone decides.
    it "is withheld in both clauses for a slot of an instance variable a block writes" do
      %w[ensure rescue].each do |keyword|
        source = under(keyword, "@n[:k] ||= 0", "[1].each { |y| @n[:k] = y; c.call(y) }",
                       "v = @n[:k]\nRigor.dump_type(v)\nputs v.succ")
        expect(reports(source, sig: signatures)).to eq([])
        expect(dumps(source, sig: signatures)).to eq(["Dynamic[top]"])
      end
    end

    # Every source holds the identical fact: nothing in the body touches the receiver.
    it "is kept where every source holds it" do
      slot = under("ensure", 'h[:k] ||= "d"', "c.call", "Rigor.dump_type(h[:k])")
      chain = under("ensure", "return unless o.r.is_a?(String)", "c.call", "Rigor.dump_type(o.r)")
      expect(dumps(slot, sig: signatures)).to eq(['"d" | String'])
      expect(dumps(chain, sig: signatures)).to eq(["String"])
    end

    # No scope at the edge holds a fact for the chain or the slot, so none is made and the declared type stands.
    it "is not created where the starting scope holds none" do
      chain = under("ensure", "", "o.clear!\nc.call", "Rigor.dump_type(o.s)")
      rescued = under("rescue RuntimeError", "", "o.clear!\nc.call", "Rigor.dump_type(o.s)")
      slot = under("ensure", "", "n[:j] = 1\nc.call", "Rigor.dump_type(n[:k])")
      expect(dumps(chain, sig: signatures)).to eq(["String"])
      expect(dumps(rescued, sig: signatures)).to eq(["String"])
      expect(dumps(slot, sig: signatures)).to eq(["Integer?"])
    end

    # Ruby raises NoMethodError in the clause: the body cleared the slot and the scope the clause starts from holds no
    # narrowing, so the declared `String?` is read and reported.
    it "still reports a slot the body cleared before the clause" do
      source = under("ensure", 'h[:k] ||= "d"', "h[:k] = nil\nc.call", read_slot)
      expect(reports(source, sig: signatures)).to eq(["call.possible-nil-receiver"])
    end
  end

  # A constant has no binding, so a guard's narrowing of it is a fact too. A call ends the narrowing and the body's
  # own test makes a new one, so the sources disagree. Ruby prints the value in the first two examples.
  describe "a guard's narrowing of a constant" do
    def guarded(keyword, before, body)
      <<~RUBY
        KC = ENV["HOME"]

        def m(c)
          #{before}
          begin
            #{body}
          #{keyword}
            v = KC
            Rigor.dump_type(v)
            puts v.upcase
          end
        end
      RUBY
    end

    it "is withheld in both clauses where the body tests the constant again" do
      ["ensure", "rescue RuntimeError"].each do |keyword|
        source = guarded(keyword, "return unless KC", "c.call\nraise ArgumentError, \"gone\" unless KC")
        expect(reports(source)).to eq([])
        expect(dumps(source)).to eq(["Dynamic[top]"])
      end
    end

    # A record left behind would hand the call below the constant's declared type back.
    it "stays withheld past a call in the clause" do
      source = guarded("ensure", "", "c.call\nreturn unless KC\nputs KC").sub("v = KC", "c.call\nv = KC")
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end

    it "is kept where every source holds it" do
      expect(dumps(guarded("ensure", "return unless KC", "x = c"))).to eq(["String"])
    end

    # The floor's cost: Ruby raises NoMethodError where the constant is nil, since the `return` leaves through the
    # clause, and nothing is reported.
    it "reports nothing on a constant only a guard in the body returns under" do
      source = guarded("ensure", "", "c.call\nreturn unless KC\nc.call")
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end
  end

  # A raise that ran a nested clause goes on to the enclosing one, so what the nested clause wrote on that path is a
  # source of the enclosing clause's entry. The arm is dead on the path that finishes, where `done` is true.
  describe "a write in a nested ensure clause" do
    def nested(keyword, before, arm, clause, raising: "c.call")
      <<~RUBY
        class Job
          def mark! = @failed = true

          def run(c)
            #{before}
            begin
              begin
                done = false
                #{raising}
                done = true
              ensure
                #{arm} unless done
              end
            #{keyword}
              #{clause}
            end
          end
        end
      RUBY
    end

    # Ruby prints "PARTIAL" and "failed" when `c.call` raises.
    ["ensure", "rescue RuntimeError"].each do |keyword|
      it "is withheld in the enclosing `#{keyword}` clause" do
        source = nested(keyword, "failed = nil", 'failed = "partial"',
                        "puts failed.upcase unless done\nputs \"failed\" if failed")
        expect(reports(source)).to eq([])
      end
    end

    # No scan of the body finds this write: only the nested clause's raise pass runs the call. Ruby prints "failed".
    ["ensure", "rescue ArgumentError"].each do |keyword|
      it "is withheld in the enclosing `#{keyword}` clause when a method it calls writes" do
        source = nested(keyword, "@failed = nil", "mark!", 'puts "failed" if @failed', raising: 'Integer("zz")')
        expect(reports(source)).to eq([])
      end
    end

    # Ruby prints 1, 1 and 1 for a `c` that raises on its second call: the `return` swallows the exception, so the
    # `retry` never carries the `nil` back. Only the rule about the `return` itself reports.
    it "carries nothing back into a body a `retry` re-enters" do
      expect(reports(<<~RUBY)).to eq(["flow.return-in-ensure"])
        def again(c)
          n = 0
          tries = 0
          begin
            puts n.succ
            begin
              done = false
              tries += 1
              c.call
              done = true
            ensure
              unless done
                n = nil
                return 7
              end
            end
            raise "again" if tries < 2
          rescue RuntimeError
            retry
          end
        end
      RUBY
    end

    # Ruby never prints: the clause writes the block's own `x`.
    it "writes no outer local a block parameter shadows" do
      expect(reports(<<~RUBY)).to eq(["flow.always-truthy-condition"])
        def shadowed(c)
          x = 0
          begin
            [1].each do |x|
              ok = false
              c.call
              ok = true
            ensure
              x = 5 unless ok
            end
          ensure
            puts "never" if x == 5
          end
        end
      RUBY
    end
  end

  # ADR-139 WD3's interim rule: the evaluator never enters these writes, so every source holds the entry's value. Ruby
  # prints "written" for each, on the path that raises and on the one that finishes. A slot of a local, and a global
  # past a lambda call, are guards: the content floor and the call had already taken what they held.
  describe "a write the evaluator does not enter" do
    storages = {
      "a local" => ["x = 0", "x = 1", "x == 1"],
      "an instance variable" => ["@x = 0", "@x = 1", "@x == 1"],
      "a class variable" => ["@@x = 0", "@@x = 1", "@@x == 1"],
      "a global" => ["$e3_x = 0", "$e3_x = 1", "$e3_x == 1"],
      "a slot of a local" => ["h = {}\nh[:k] ||= 0", "h[:k] = 1", "h[:k] == 1"],
      "a slot of an instance variable" => ["@h = {}\n@h[:k] ||= 0", "@h[:k] = 1", "@h[:k] == 1"],
      "the object a global holds" => ["$e3_l = []", "$e3_l << 1", "$e3_l.size == 1"]
    }
    # The `for` body is evaluated once, with `seen` false.
    spellings = {
      "in an arm a `for` body's first pass folds away" =>
        "seen = false\nfor i in [1, 2]\n  WRITE if seen\n  seen = true\nend",
      "in a lambda's parameter default" => "->(q = (WRITE)) { q }.call"
    }
    spellings.each do |where, spelling|
      storages.each do |storage, (init, write, test)|
        it "is withheld in both clauses for #{storage} #{where}" do
          ["ensure", "rescue ArgumentError"].each do |keyword|
            source = <<~RUBY
              class Loader
                def run
                  #{init}
                  begin
                    #{spelling.sub('WRITE', write)}
                    Integer("zz")
                  #{keyword}
                    puts "written" if #{test}
                  end
                end
              end
            RUBY
            expect(reports(source) - ["flow.dead-assignment"]).to eq([])
          end
        end
      end
    end

    storages.except("a class variable").each do |storage, (init, write, test)|
      it "is withheld in both clauses for #{storage} in the value of a constant's `||=`" do
        ["ensure", "rescue ArgumentError"].each do |keyword|
          source = "#{init}\nbegin\nE3_K ||= (#{write})\nInteger(\"zz\")\n#{keyword}\n" \
                   "puts \"written\" if #{test}\nend\n"
          expect(reports(source)).to eq([])
        end
      end
    end

    # The sources show `x = y`, and it stores the identical 0; the second pass over the `for` body, which the evaluator
    # does not make, stores 1. Ruby prints "one".
    it "is withheld for a write that stored the identical object on the one pass made" do
      ["ensure", "rescue RuntimeError"].each do |keyword|
        expect(reports(<<~RUBY)).to eq([])
          def copied(c)
            x = 0
            y = x
            begin
              for i in [1, 2]
                x = y
                y = 1
              end
              c.call
            #{keyword}
              puts "one" if x == 1
            end
          end
        RUBY
      end
    end

    def looped(write)
      "seen = false\nfor i in [1, 2]\n#{write} if seen\nseen = true\nend\nInteger(\"zz\")"
    end

    # Ruby prints "S" on both paths for each.
    ['o.r = "s"', '(o.r, _ = "s", 1)', 'o.r ||= "s"'].each do |write|
      it "is withheld for an attribute a guard narrowed (#{write})" do
        ["ensure", "rescue ArgumentError"].each do |keyword|
          source = under(keyword, "o.r = nil\nreturn if o.r.is_a?(String)", looped(write), "puts o.r.upcase")
          expect(reports(source, sig: signatures)).to eq([])
        end
      end
    end

    # Ruby prints "S" on both paths for each: the constant is never nil, though its declared type is `String?`.
    ['->(q = (E3_C = "s")) { q }.call', '->(q = (Object::E3_C = "s")) { q }.call',
     '->(q = ((E3_C, _ = "s", 1))) { q }.call', 'E3_D ||= (E3_C = "s")'].each do |write|
      it "is withheld for a constant a guard narrowed (#{write})" do
        source = "require \"rigor/testing\"\nE3_C = ENV[\"HOME\"]\nif E3_C\nbegin\n#{write}\nInteger(\"zz\")\n" \
                 "ensure\nRigor.dump_type(E3_C)\nputs E3_C.upcase\nend\nend\n"
        expect(reports(source)).to eq([])
        expect(dumps(source)).to eq(["Dynamic[top]"])
      end
    end

    # Ruby holds 2 on both paths for each.
    ["@n[:k] = 2", "@n[:k] += 1", "(@n[:k], _ = 2, 3)", "@n.store(:k, 2)",
     "key = :k\n@n[key] = 2"].each do |write|
      it "is withheld for a slot a `||=` narrowed (#{write.lines.last})" do
        source = under("ensure", "@n[:k] ||= 1", looped(write), "Rigor.dump_type(@n[:k])")
        expect(dumps(source, sig: signatures)).to eq(["Dynamic[top]"])
      end
    end

    # A `||=` cannot store over a value that is neither `nil` nor `false`, wherever it stands. Ruby holds "d".
    it "keeps a slot a `||=` in such an arm cannot change" do
      source = under("ensure", "@n[:k] ||= 1", "for i in [1, 2]\n@n[:k] ||= 2 if i == 3\nend\nInteger(\"zz\")",
                     "Rigor.dump_type(@n[:k])")
      expect(dumps(source, sig: signatures)).to eq(["1 | Integer"])
    end

    # Ruby holds 1 in the clause for the first program, and "d" for the second.
    it "reads a `||=` of a variable as a write only over `nil` or `false`" do
      entered = lambda do |init|
        dumps("def m\nx = #{init}\nbegin\n->(q = (x ||= \"d\")) { q }.call\nInteger(\"zz\")\nrescue ArgumentError\n" \
              "Rigor.dump_type(x)\nend\nend\n")
      end
      expect(entered.call("1")).to eq(["1"])
      expect(entered.call("nil")).to eq(["Dynamic[top]"])
    end

    # Ruby holds 0 at each point: the block's `h` is another variable.
    it "keeps a slot of a local a block parameter shadows" do
      source = "h = {}\nh[:k] ||= 0\nbegin\n[{}].each { |h| h[:k] = 1 }\nInteger(\"zz\")\nensure\n" \
               "Rigor.dump_type(h[:k])\nend\n"
      expect(dumps(source)).to eq(["0"])
    end

    # Ruby reads nil in the clause: the fact goes with the object that held it, though `o` itself is already unknown.
    it "is withheld for an attribute whose variable such a write replaces" do
      source = <<~RUBY
        require "rigor/testing"
        E3_R = Struct.new(:r)
        def m(o)
          return unless o.r.is_a?(String)
          begin
            ->(q = (o = E3_R.new(nil))) { q }.call
            Integer("zz")
          ensure
            Rigor.dump_type(o.r)
          end
        end
      RUBY
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end

    # Ruby holds `{ a: 1, b: 2 }`. The content floor has already loosened a local's shape, and no more is taken.
    it "keeps the shape of a local a lambda never called would delete from" do
      source = "h = { a: 1, b: 2 }\nbegin\nf = ->(q = h.delete(:a)) { q }\nInteger(\"zz\")\n" \
               "rescue ArgumentError\nRigor.dump_type(h)\nend\n"
      expect(dumps(source)).to eq(["{ ?a: 1, ?b: 2 }"])
    end

    # Ruby prints 1, then 2. The retry widening's answer for `tries` stands: a source shows the write.
    it "leaves a retried clause's variable a source shows written" do
      source = "tries = 0\nbegin\ntries += 1\nInteger(\"zz\")\nrescue ArgumentError\nRigor.dump_type(tries)\n" \
               "retry if tries < 2\nend\n"
      expect(dumps(source)).to eq(["Integer"])
    end

    # Ruby prints "two" from the third entry of the clause on: no source shows the lambda's parameter default.
    it "is withheld in a retried clause for a write no source shows" do
      source = "x = 1\ntries = 0\nbegin\ntries += 1\n->(q = (x = 2)) { q }.call if tries > 2\nInteger(\"zz\")\n" \
               "rescue ArgumentError\nputs \"two\" if x == 2\nretry if tries < 4\nend\n"
      expect(reports(source)).to eq([])
    end

    # Ruby holds 0 and 1 on every path: each write is to another variable, or to another slot.
    it "keeps what a write to another variable or slot names" do
      source = under("ensure", "x = 0\n@n[:k] ||= 1", "f = ->(x) { x = 5 }\n@n[:j] = 2\nInteger(\"zz\")",
                     "Rigor.dump_type(x)\nRigor.dump_type(@n[:k])")
      expect(dumps(source, sig: signatures)).to eq(["0", "1 | Integer"])
    end
  end

  # A mutation moves the binding too, and the answer the `begin` finished with already covers what each one left.
  describe "a variable the begin only mutates" do
    def mutated(init, body, clause, raising: "yield")
      "class List\ndef add\n#{init}\nbegin\n#{body}\n#{raising}\nensure\n#{clause}\nend\nend\nend\n"
    end

    collections = {
      "a local array" => ["xs = []", "xs << 1", "xs"],
      "a local hash" => ["xs = {}", "xs[:k] = 1", "xs"],
      "a local string" => ['xs = +"a"', 'xs << "b"', "xs"],
      "an instance variable's array" => ["@xs = []", "@xs << 1", "@xs"],
      "a class variable's array" => ["@@xs = []", "@@xs << 1", "@@xs"],
      "a global's array" => ["$e3_xs = []", "$e3_xs << 1", "$e3_xs"]
    }
    collections.each do |what, (init, write, name)|
      # Ruby raises NoMethodError on the first and prints 3 for the second.
      it "keeps #{what}, whose contents are widened" do
        typo = mutated(init, write, "puts #{name}.sise", raising: 'Integer("zz")')
        flag = mutated(init, write, "pad = nil\npad = 2 if #{name}\nputs pad + 1")
        expect(reports(typo)).to eq(["call.undefined-method"])
        expect(reports(flag)).to eq([])
      end
    end

    # Ruby prints "filled", "one" and "first": no claim on size or contents is kept.
    it "claims nothing about the size or the contents" do
      source = mutated("xs = []", "xs << 1",
                       'puts "filled" unless xs.empty?
                        puts "one" if xs.size == 1
                        puts "first" if xs.first == 1')
      expect(reports(source)).to eq([])
    end

    # Ruby raises NoMethodError in the clause: the block's `xs` is another variable, whatever it holds.
    it "keeps a local array a block parameter shadows" do
      source = mutated("xs = []", "xs << 1\n[\"a\"].each { |xs| Integer(xs) }", "puts xs.sise")
      expect(reports(source)).to eq(["call.undefined-method"])
    end

    # Ruby holds nil in the clause where `q` is true: a guard moved the binding, and one source holds the `nil` it took
    # away.
    it "withholds a local a guard narrowed" do
      expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
        require "rigor/testing"
        def guarded(q)
          xs = q ? nil : []
          begin
            return unless xs
            xs << 1
          ensure
            Rigor.dump_type(xs)
          end
        end
      RUBY
    end

    # Ruby prints "a" where `q` is true: a literal is a claim on the contents, though every source holds a String.
    it "withholds a local a guard narrowed to one of its literals" do
      expect(reports(<<~RUBY)).to eq([])
        def guarded(q)
          s = q ? "a" : "b"
          begin
            return if s == "a"
            q.call
          ensure
            puts "a" if s == "a"
          end
        end
      RUBY
    end

    # Ruby prints "gone": the shape the `begin` finished with is a claim on the keys.
    it "withholds a hash whose shape is kept" do
      source = mutated("@h = { a: 1, b: 2 }", "@h.delete(:a)",
                       'Rigor.dump_type(@h)
                        puts "gone" unless @h.key?(:a)', raising: 'Integer("zz")')
      expect(reports(source)).to eq([])
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end

    # Ruby holds [1, "a"]. A rescue clause starts from the entry, whose type does not cover what the body added.
    it "withholds in a rescue clause a local array the body adds another class to" do
      source = "xs = []\nxs << 1\nbegin\nxs << \"a\"\nInteger(\"zz\")\nrescue ArgumentError\nRigor.dump_type(xs)\nend\n"
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end

    # Ruby holds [1] in the clause when the block raises and [2] when it does not.
    it "withholds a local the begin also writes" do
      source = mutated("xs = []", "xs << 1\nyield\nxs = []\nxs << 2", "Rigor.dump_type(xs)")
      expect(dumps(source)).to eq(["Dynamic[top]"])
    end
  end

  # The floor's cost. Ruby raises NoMethodError in each clause, and nothing is reported.
  describe "what the floor withholds" do
    it "reports nothing on a global the body cleared" do
      expect(reports(<<~RUBY)).to eq([])
        def g7
          $e3_g = "a"
          begin
            $e3_g = nil
            Integer("x")
          ensure
            $e3_g.length
          end
        end
      RUBY
    end

    it "reports nothing in a rescue clause on a slot the body cleared" do
      source = under("rescue RuntimeError", 'h[:k] ||= "d"', "h[:k] = nil\nc.call", "v = h[:k]\nputs v.upcase")
      expect(reports(source, sig: signatures)).to eq([])
    end

    it "reports nothing in a rescue clause on a chain the body cleared" do
      source = under("rescue RuntimeError", "return unless o.r.is_a?(String)", "o.clear!\nc.call",
                     "v = o.r\nputs v.upcase")
      expect(reports(source, sig: signatures)).to eq([])
    end
  end
end
