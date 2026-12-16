# frozen_string_literal: true

require "spec_helper"

# ADR-139 R2 (#3789, slice E2) — a rescue clause and a rescue modifier's fallback are entered with what every raise
# source of the body agrees on (`Scope#at_raise_edge`): a name the body moved reads `Dynamic[top]` however it was
# written, and one it did not keeps its type.
RSpec.describe "the entry of a clause reached by raising", type: :runner do
  def diagnostics(source)
    analyze(files: { "code.rb" => %(require "rigor/testing"\n#{source}) }).diagnostics
  end

  def dumps(source)
    diagnostics(source).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.qualified_rule == "dump.type"
    end
  end

  # What `read` dumps when every name in it is withheld.
  def withheld(read) = read.start_with?("[") ? "[Dynamic[top], Dynamic[top]]" : "Dynamic[top]"

  def rules(source) = diagnostics(source).map(&:qualified_rule)

  # The type of the last read of a `node_class`, as `type-of` answers it.
  def type_of_last_read(source, node_class)
    program = Prism.parse(source).value
    index = Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty(
      environment: Rigor::Environment.default
    ))
    read = nil
    Rigor::Source::NodeWalker.each(program) { |node| read = node if node.is_a?(node_class) }
    index[read].type_of(read).describe
  end

  # `write` between an initialising `init` and a raise, `read` dumped in the clause.
  def in_clause(init, write, read)
    dumps(<<~RUBY)
      class Subject
        def m(s, o, h)
          #{init}
          begin
            #{write}
            Integer(s)
          rescue ArgumentError
            Rigor.dump_type(#{read})
          end
        end
      end
    RUBY
  end

  def in_fallback(init, write, read)
    dumps(<<~RUBY)
      class Subject
        def m(s, o, h)
          #{init}
          (#{write}; Integer(s)) rescue Rigor.dump_type(#{read})
        end
      end
    RUBY
  end

  # `work("z")` raises before any reset, so each read in and past the `begin` finds the String. The local row is a
  # guard: master withheld it too.
  describe "a name set before the raise" do
    {
      "local" => ["x", 'x = "s"', ""],
      "ivar" => ["@x", 'instance_variable_set(:@x, "s")', "instance_variable_set(:@x, nil)"],
      "class variable" => ["@@x", '@@x = "s"', "@@x = nil"],
      "global" => ["$e2_x", '$e2_x = "s"', "$e2_x = nil"]
    }.each do |label, (name, set, reset)|
      it "reports nothing in the clause or past the begin for a #{label}" do
        expect(rules(<<~RUBY)).to eq([])
          class Subject
            def work(s) = Integer(s)

            def m(s)
              #{name} = nil
              begin
                #{set}
                work(s)
                #{reset}
              rescue ArgumentError
                #{name}.upcase
              end
              #{name}.upcase
            end
          end
        RUBY
      end
    end

    # A control: the rule changes neither report.
    it "reports the read of one the body leaves nil" do
      expect(diagnostics(<<~RUBY).map(&:line)).to eq([10, 12])
        class Subject
          def work(s) = Integer(s)

          def m(s)
            $e2_x = nil
            begin
              work(s)
            rescue ArgumentError
              $e2_x.upcase
            end
            $e2_x.upcase
          end
        end
      RUBY
    end
  end

  # The class variable, global and `instance_variable_set` rows read the value before the body until #3789. The other
  # rows guard the replacement: the name scan it removed withheld them too. "a name the body first binds" fails under
  # no single-line mutation, since an unbound local reads `Dynamic[top]` as well.
  describe "a moved binding" do
    moved = {
      "a plain local write" => ["x = nil", 'x = "s"', "x"],
      "a local `||=`" => ["x = nil", 'x ||= "s"', "x"],
      "an ivar `||=`" => ["@x = nil", '@x ||= "s"', "@x"],
      "a class variable write" => ["@@x = nil", '@@x = "s"', "@@x"],
      "a class variable `||=`" => ["@@x = nil", '@@x ||= "s"', "@@x"],
      "a global write" => ["$e2_g = nil", '$e2_g = "s"', "$e2_g"],
      "a global `||=`" => ["$e2_g = nil", '$e2_g ||= "s"', "$e2_g"],
      "an `instance_variable_set`" => ["@x = nil", 'instance_variable_set(:@x, "s")', "@x"],
      "a multi-assignment" => ["x = nil\n@x = nil", 'x, @x = "s", "s"', "[x, @x]"],
      "a write and its reset in one statement" => ["x = nil", 'p(x = "s", Integer(s), x = nil)', "x"],
      "a write in the raising call's operands" => ["x = nil", 'p(x = "s", Integer(s))', "x"],
      "a write in a block" => ["x = nil", "[1].each { x = 1; Integer(s); x = nil }", "x"],
      "a write in a `yield` operand" => ["x = nil", 'yield(x = "s", Integer(s))', "x"],
      "a write in a nested begin" => ["x = nil", 'begin; x = "s"; Integer(s); ensure; x = nil; end', "x"],
      "a write in an attribute write's value" => ["x = nil", 'o.a += (x = "s"; Integer(s)); x = nil', "x"],
      "a write in a pattern guard" =>
        ["x = nil", 'case 1; in Integer if (x = "s"; Integer(s)); 1; end; x = nil', "x"],
      "a name the body first binds" => ["", "x = 1", "x"]
    }
    moved.each do |label, (init, write, read)|
      it "is withheld from a clause after #{label}" do
        expect(in_clause(init, write, read)).to eq([withheld(read)])
      end
    end

    # The fallback enters by the same fold, so it repeats the rows that were wrong and one local, a guard.
    repeated = moved.select { |label, _| label.match?(/class variable|global|instance_variable_set|plain local/) }
    repeated.each do |label, (init, write, read)|
      it "is withheld from a modifier's fallback after #{label}" do
        expect(in_fallback(init, write, read)).to eq([withheld(read)])
      end
    end
  end

  # The sources hold `"a"` where `puts 1` can raise and `"a"?` elsewhere, so they differ by type and not only by object.
  describe "a local the body only tests" do
    it "is withheld where a source reads it narrowed" do
      expect(in_clause('v = h ? "a" : nil', "puts 1 if v", "v")).to eq(["Dynamic[top]"])
    end

    # A control, as above.
    it "keeps its type under a test of another value" do
      expect(in_clause('v = h ? "a" : nil', "puts 1 if o", "v")).to eq(['"a"?'])
    end
  end

  describe "a constant a guard narrowed before the begin" do
    let(:environment) { Rigor::Environment.default }
    let(:string) { Rigor::Type::Combinator.nominal_of("String") }
    let(:before_guard) { Rigor::Type::Combinator.union(string, Rigor::Type::Combinator.constant_of(nil)) }
    let(:entry) do
      Rigor::Scope.empty(environment: environment).with_constant_narrowing("LIMIT", string, before_guard)
    end

    # The narrowing the clause reads when the body raises from the entry and from `source`.
    def at_clause(source)
      sources = Rigor::Inference::RaiseSources.collector(Prism.parse("1").value.statements, entry)
      sources.push(source)
      entry.at_raise_edge(sources).constant_narrowing("LIMIT")
    end

    # A guard: the two below hold the rule.
    it "stays narrowed past another test of it in the body" do
      expect(dumps(<<~RUBY)).to eq(["String"])
        LIMIT = ENV["LIMIT"]

        def m(s)
          return unless LIMIT
          begin
            puts 1 if LIMIT.is_a?(String)
            Integer(s)
          rescue ArgumentError
            Rigor.dump_type(LIMIT)
          end
        end
      RUBY
    end

    it "stays narrowed where a source narrowed it further under the same guard record" do
      narrower = Rigor::Type::Combinator.constant_of("a")
      expect(at_clause(entry.with_constant_narrowing("LIMIT", narrower, before_guard))).to equal(string)
    end

    it "is dropped where a source holds it under another guard's record" do
      rebound = entry.without_constant_narrowing("LIMIT")
      other = Rigor::Type::Combinator.constant_of("a")
      expect(at_clause(rebound.with_constant_narrowing("LIMIT", other, other))).to be_nil
      expect(at_clause(rebound)).to be_nil
    end
  end

  # Guards, except the shadowing block, which `Collector#silent?` decides: no rule under test changes these answers on
  # its own. "a name the body first binds", above, is one more.
  describe "a binding the body leaves alone" do
    it "keeps its type in the clause, the fallback and past them" do
      expect(in_clause('x = "k"', "y = 1", "x")).to eq(['"k"'])
      expect(in_fallback('x = "k"', "y = 1", "x")).to eq(['"k"'])
    end

    it "keeps its type where a block's own local of the name is written" do
      expect(in_clause("x = nil", "[1].each { |x| x = 2 }", "x")).to eq(["nil"])
    end

    it "keeps its type under an empty body" do
      expect(dumps(<<~RUBY)).to eq(['"k"'])
        x = "k"
        begin
        rescue ArgumentError
        end
        Rigor.dump_type(x)
      RUBY
    end
  end

  # Issue #1257 — an operand call applies no effect to the scope, so the local keeps its literal shape at every raise
  # source and only the content scan (`ClauseContentFloor`) sees the mutation. Ruby reads the filled object each time.
  describe "a literal shape a call in an operand mutates" do
    let(:helpers) do
      "def work(*args) = Integer(args.last)\ndef fill!(xs) = xs << 'x'\ndef note!(buf) = buf << 'zz'\n" \
        "def peek(xs) = xs.size\n"
    end

    {
      "a callee's argument" => ["work(fill!(xs), s)", "Array[Dynamic[top]]"],
      "a keyword argument" => ["work(s, k: fill!(xs))", "Array[Dynamic[top]]"],
      "a splat" => ["work(*fill!(xs), s)", "Array[Dynamic[top]]"],
      "an array literal" => ["[fill!(xs)]", "Array[Dynamic[top]]"],
      "a hash literal" => ["{ k: fill!(xs) }", "Array[Dynamic[top]]"],
      "an interpolation" => ['"#{fill!(xs)}"', "Array[Dynamic[top]]"], # rubocop:disable Lint/InterpolationCheck
      "a `yield`" => ["yield(fill!(xs))", "Array[Dynamic[top]]"],
      "a `raise`" => ["raise ArgumentError, fill!(xs).to_s", "Array[Dynamic[top]]"],
      "a multi-assignment" => ["a, b = fill!(xs), 1", "Array[Dynamic[top]]"],
      "an `instance_eval`" => ['work(xs.instance_eval { push("x") }, s)', "Array[Dynamic[top]]"],
      "a literal `send`" => ['work(xs.send(:push, "x"), s)', "Array[Dynamic[top]]"],
      "a Method object" => ['work(xs.method(:push).call("x"), s)', "Array[Dynamic[top]]"]
    }.each do |label, (call, floor)|
      it "reads its content floor in the clause and the fallback past #{label}" do
        expect(dumps(<<~RUBY)).to eq([floor, floor])
          #{helpers}
          def clause(s)
            xs = []
            begin
              #{call}
              Integer(s)
            rescue ArgumentError
              Rigor.dump_type(xs)
            end
          end

          def fallback(s)
            xs = []
            (#{call}; Integer(s)) rescue Rigor.dump_type(xs)
          end
        RUBY
      end
    end

    it "reads its content floor in a fallback past a symbol block and a `yield` of the local" do
      expect(dumps(<<~RUBY)).to eq(["Array[Dynamic[Integer]]", "Array[Dynamic[top]]"])
        #{helpers}
        def symbol_block(s)
          xs = [1]
          work([xs].each(&:clear), s) rescue Rigor.dump_type(xs)
        end

        def yielded(s)
          xs = []
          work((yield xs), s) rescue Rigor.dump_type(xs)
        end
      RUBY
    end

    # A guard: the scan looks into no nested `def`, whose `xs` is its own.
    it "keeps its shape past a method definition that mutates a parameter of the same name" do
      expect(in_clause("xs = []", "def helper(xs) = xs.send(:push, 1)", "xs")).to eq(["[]"])
    end

    it "reads its content floor in a begin that is an operand itself" do
      expect(dumps(<<~RUBY)).to eq(["Array[Dynamic[top]]"])
        #{helpers}
        def m(s)
          xs = []
          [begin; work(fill!(xs), s); rescue ArgumentError; Rigor.dump_type(xs); end]
        end
      RUBY
    end

    it "folds no comparison on the size of a String a callee grew" do
      expect(rules(<<~RUBY)).to eq([])
        #{helpers}
        def grown(s)
          buf = +"abc"
          work(note!(buf), s) rescue (return :grown if buf.size > 3)
        end
      RUBY
    end

    # The last method is the control: its `xs` is empty, since nothing in its body stores.
    it "reports only where the body leaves the object alone" do
      expect(diagnostics(<<~RUBY).map { |d| [d.line, d.qualified_rule] }).to eq([[26, "call.undefined-method"]])
        #{helpers}
        def filled(s)
          xs = []
          begin
            work(fill!(xs), s)
          rescue ArgumentError
            xs.first.upcase
          end
        end

        def modifier(s)
          xs = []
          work(fill!(xs), s) rescue xs.first.upcase
        end

        def control(s)
          xs = []
          begin
            work(peek(xs), s)
          rescue ArgumentError
            xs.first.upcase
          end
        end
      RUBY
    end

    # A guard: master's scan gave this reader the same answer.
    it "reads its content floor off the check path too" do
      source = "#{helpers}def m(s)\n  xs = []\n  begin\n    work(fill!(xs), s)\n  rescue ArgumentError\n    " \
               "p(xs)\n  end\nend\n"
      expect(type_of_last_read(source, Prism::LocalVariableReadNode)).to eq("Array[Dynamic[top]]")
    end
  end

  # `s =~ /(b)/` set them for the entry; the body's own match, or a block's, replaces them before the raise.
  it "withholds the match variables where the body matches again, or may" do
    expect(dumps(<<~RUBY)).to eq(["Dynamic[top]", "Dynamic[top]"])
      def rematched(s, t)
        return unless s =~ /(b)/
        begin
          t =~ /z/
          Integer(s)
        rescue ArgumentError
          Rigor.dump_type($~)
        end
      end
      def forgotten(s)
        return unless s =~ /(b)/
        begin
          s.gsub!(/a/) { 1 }
          Integer(s)
        rescue ArgumentError
          Rigor.dump_type($1)
        end
      end
    RUBY
  end

  # A control for the example above.
  it "keeps the match variables where the body matches nothing" do
    expect(dumps(<<~RUBY)).to eq(["MatchData"])
      def m(s)
        return unless s =~ /(b)/
        begin
          Integer(s)
        rescue ArgumentError
          Rigor.dump_type($~)
        end
      end
    RUBY
  end

  describe "`$!` and the reference of a clause in an operand position" do
    it "read the exception the clause rescued, as at statement level" do
      expect(dumps(<<~RUBY)).to eq(["ArgumentError"] * 3)
        def m(s)
          begin; Integer(s); rescue ArgumentError; Rigor.dump_type($!); end
          [begin; Integer(s); rescue ArgumentError; Rigor.dump_type($!); end]
          [begin; Integer(s); rescue ArgumentError => e; Rigor.dump_type(e); end]
        end
      RUBY
    end

    it "read the inner exception in a nested clause, and the outer one past it" do
      expect(dumps(<<~RUBY)).to eq(%w[ArgumentError KeyError])
        def m(s)
          raise KeyError
        rescue KeyError
          [begin; Integer(s); rescue ArgumentError; Rigor.dump_type($!); end]
          Rigor.dump_type($!)
        end
      RUBY
    end
  end

  # An operand's value is typed again by what holds it, and a conditional's branch from a narrowed scope built anew each
  # time. Without the record of the evaluation that threaded it (`LoopValueRecord`), `depth` nested clauses cost
  # `2**(depth + 1) - 2` evaluations.
  describe "the evaluations of clauses nested in operands" do
    def evaluations(form, evaluation, depth: 6)
      nested = Array.new(depth).reduce("s") { |inner, _| format(form, inner) }
      source = "class C\ndef reset(a) = (@y = nil; Integer(a))\ndef m(s)\nxs = 1\nv = #{nested}\nv\nend\nend\n"
      program = Prism.parse(source).value
      count = 0
      trace = TracePoint.new(:call) { |call| count += 1 if call.method_id == evaluation }
      scope = Rigor::Scope.empty(environment: Rigor::Environment.default)
      trace.enable { Rigor::Inference::ScopeIndexer.index(program, default_scope: scope, widen_clauses: true) }
      count
    end

    { "begin" => ["[begin; work(%s); rescue ArgumentError; 1; end]", :eval_begin],
      "rescue modifier" => ["[(work(%s) rescue xs)]", :thread_rescue_modifier] }.each do |label, (form, evaluation)|
      it "are one for each #{label}" do
        expect(evaluations(form, evaluation)).to eq(6)
      end
    end

    # Guards for the cost before ADR-139 R2, which is one evaluation for each pair of levels: the indexer's walk of each
    # branch evaluates it again.
    { "an `if`" => "(if s then begin; work(%s); rescue ArgumentError; 1; end else 0 end)",
      "a ternary" => "(s ? begin; work(%s); rescue ArgumentError; 1; end : 0)",
      "an `&&`" => "(s && begin; work(%s); rescue ArgumentError; 1; end)",
      "an `||`" => "(begin; work(%s); rescue ArgumentError; nil; end || 0)",
      "an `&&=`" => "(xs &&= begin; work(%s); rescue ArgumentError; 1; end)",
      "a `case`" => "(case s when 1 then begin; work(%s); rescue ArgumentError; 1; end else 0 end)",
      "a `case` without a subject" => "(case when s then begin; work(%s); rescue ArgumentError; 1; end else 0 end)" }
      .each do |label, form|
      it "are no more than the pairs of levels where each is the value of #{label}" do
        expect(evaluations(form, :eval_begin)).to be <= 6 * 7 / 2
      end
    end

    # The call resets the narrowed `@y` only in the typer's own evaluation, so the threaded value does not stand for it.
    it "stay below the exponential where the threaded value is not the one the typer reads" do
      form = "((@y = s) && @y && begin; reset(%s); @y; rescue ArgumentError; 1; end)"
      expect(evaluations(form, :eval_begin)).to be < (2**6)
    end
  end

  # Which evaluations leave a record that answers any scope of the same state. No answer tells the gates apart (a
  # record made elsewhere holds the value the typer would compute), so each is pinned on the records themselves.
  describe "the portable records of conditionals" do
    let(:clause) { "begin; Integer(s); rescue ArgumentError; 0; end" }

    # The node classes of the conditionals' portable records the walk (and, with `read`, typing every node) leaves. A
    # clause's own record (`BeginNode`) is left out.
    def portable_records(body, read: false)
      program = Prism.parse("def m(s, t)\n#{body}\nend\n").value
      records = []
      allow(Rigor::Inference::LoopValueRecord).to receive(:conditional).and_wrap_original do |original, *args, **opts|
        records << args.first.class.name.split("::").last if opts[:portable] && !args.first.is_a?(Prism::BeginNode)
        original.call(*args, **opts)
      end
      scope = Rigor::Scope.empty(environment: Rigor::Environment.default)
      index = Rigor::Inference::ScopeIndexer.index(program, default_scope: scope, widen_clauses: true)
      Rigor::Source::NodeWalker.each(program) { |node| index[node].type_of(node) } if read
      records
    end

    it "come from an operand that threads its clause" do
      expect(portable_records("v = [(t ? #{clause} : 0)]\nv")).to include("IfNode")
    end

    it "do not come from a statement-level conditional" do
      expect(portable_records("if t then #{clause} else 0 end\nnil")).to be_empty
    end

    it "do not come from an operand that threads nothing, evaluated or typed" do
      expect(portable_records("v = [(t ? 1 : 0), (t && 1), (case when t then 1 end)]\nv", read: true)).to be_empty
    end

    it "do not come from a conditional that threads nothing inside a threaded clause" do
      expect(portable_records("v = [begin; (t ? 1 : 0); Integer(s); rescue ArgumentError; 0; end]\nv")).to be_empty
    end

    it "do not come from a `case` with a subject" do
      expect(portable_records("v = [(case t when 1 then #{clause} else 0 end)]\nv")).to be_empty
    end
  end

  # An operand evaluation leaves out what a statement's call resets, so its value does not stand for the typer's own
  # where a reset would have applied. Each call below may leave nil in what the value reads last. Guards: master typed
  # the value on its own.
  describe "the value of a construct that holds a clause, in an operand position" do
    let(:clause) { "begin; Integer(s); rescue ArgumentError; 0; end" }

    # Review report 3's five loop shapes. Ruby answers "unset", "unset", "cleared", "unset" and "unset".
    let(:loop_holders) do
      <<~RUBY
        class Cache
          def initialize = @x = "i"
          def clear(_a) = @x = nil
          def and_for(_n)
            return unless @x
            name = "n"
            x = [(name && (clear(1); (for i in [1] do i end); @x))][0]
            x ? "set" : "unset"
          end
          def or_while(n)
            return unless @x
            off = nil
            x = [off || (clear(1); (while n > 0; n -= 1; end); @x)].first
            x ? "set" : "unset"
          end
          def and_eq(n)
            return unless @x
            name = "n"
            x = [(name && (clear(1); (until n.zero?; n -= 1; end); @x))][0]
            x == "i" ? "kept" : "cleared"
          end
          def if_break_begin(n)
            return unless @x
            x = [(n ? (clear(1); (while n > 0; break; end); begin; Integer(n); rescue ArgumentError; 0; end; @x) : "i")][0]
            x ? "set" : "unset"
          end
          def if_while(n)
            return unless @x
            x = [(n ? (clear(1); (while n > 0; n -= 1; end); @x) : "i")][0]
            x ? "set" : "unset"
          end
        end
      RUBY
    end

    {
      "an instance variable a method resets" =>
        ["(t ? (clear(1); CLAUSE; @x) : 0)", '["i" | 0 | nil]'],
      "a match variable another match sets" =>
        ["(t ? (s =~ /(a)/; CLAUSE; $1) : 0)", "[0 | String | nil]"],
      "an instance variable a block may reset" =>
        ["(t ? (yield; CLAUSE; @x) : 0)", '["i" | 0 | nil]'],
      "a match variable an argument sets" =>
        ["(t ? ($stdout.puts(s.sub(/(a)/, '')); CLAUSE; $1) : 0)", "[0 | String | nil]"],
      "a match variable an array element sets" =>
        ["(t ? ([s.sub(/(a)/, '')]; CLAUSE; $1) : 0)", "[0 | String | nil]"]
    }.each do |label, (value, type)|
      it "keeps the reset of #{label}" do
        expect(dumps(<<~RUBY)).to eq([type])
          class Subject
            def initialize = @x = "i"
            def clear(_a) = @x = nil

            def m(s, t)
              return unless @x && s =~ /(z)/
              v = [#{value.sub('CLAUSE', clause)}]
              Rigor.dump_type(v)
            end
          end
        RUBY
      end
    end

    # Review report 3, S-A and S-B: the holder's value was recorded although the reset was withheld, as a loop ran.
    {
      "`&&` holding a `for`" => ["(t && (clear(1); (for i in [1] do i end); @x))", '["i" | Dynamic[top] | nil]'],
      "`||` holding a `while`" => ["(u || (clear(1); (while n > 0; n -= 1; end); @x))", '["i"?]'],
      "`&&` holding an `until`" =>
        ["(t && (clear(1); (until n.zero?; n -= 1; end); @x))", '["i" | Dynamic[top] | nil]'],
      "an `if` holding a `break` and a clause" =>
        ["(t ? (clear(1); (while n > 0; break; end); CLAUSE; @x) : 0)", '["i" | 0 | nil]'],
      "a ternary holding a `while`" => ["(t ? (clear(1); (while n > 0; n -= 1; end); @x) : 0)", '["i" | 0 | nil]'],
      "a `case` without a subject holding a `while`" =>
        ["(case; when t then (clear(1); (while n > 0; n -= 1; end); @x); else 0; end)", '["i" | 0 | nil]']
    }.each do |label, (value, type)|
      it "keeps the reset of an instance variable before a loop, in #{label}" do
        expect(dumps(<<~RUBY)).to eq([type])
          class Subject
            def initialize = @x = "i"
            def clear(_a) = @x = nil

            def m(s, t, n)
              return unless @x
              u = nil
              v = [#{value.sub('CLAUSE', clause)}]
              Rigor.dump_type(v)
            end
          end
        RUBY
      end
    end

    # The loop's second pass enters with `@x` moved, so a record that ignored instance variables answers the first's.
    it "reads an instance variable a block's later pass writes" do
      expect(dumps(<<~RUBY)).to eq(['["a" | 0 | 1 | nil]'])
        class Subject
          def work(s) = s

          def m(s)
            @x = nil
            3.times do
              v = [(s ? begin; work(s); @x; rescue ArgumentError; 1; end : 0)]
              Rigor.dump_type(v)
              @x = "a"
            end
          end
        end
      RUBY
    end

    it "reports no condition on the value a loop's holder reads after a reset, on the check path" do
      expect(rules(loop_holders)).to eq([])
    end

    it "keeps the narrowing a called method's signature asserts" do
      source = <<~RUBY
        require "rigor/testing"
        class Subject
          def check!(value) = value.nil? ? raise(ArgumentError) : nil

          def m(s, t)
            x = t ? "a" : nil
            v = [(t ? (check!(x); #{clause}; x) : 0)]
            Rigor.dump_type(v)
          end
        end
      RUBY
      sig = "class Subject\n  %a{rigor:v1:assert value is String}\n  def check!: (String? value) -> void\nend\n"
      result = analyze(files: { "code.rb" => source }, sig: { "subject.rbs" => sig })
      expect(result.diagnostics.map(&:message)).to eq(['dump_type: ["a" | 0]'])
    end
  end

  # `x = "s"` ran before the raise, so the clause's `x` is the String wherever the `begin` stands.
  it "answers the same for the clause as a statement, an operand, a return value and a method-level rescue" do
    clause = "begin; x = \"s\"; Integer(s); rescue ArgumentError; Rigor.dump_type(x); end"
    expect(dumps(<<~RUBY).uniq).to eq(["Dynamic[top]"])
      def statement(s)
        x = nil
        #{clause}
      end

      def operand(s)
        x = nil
        p([#{clause}])
      end

      def returned(s)
        x = nil
        return #{clause}
      end

      def method_level(s)
        x = nil
        x = "s"
        Integer(s)
      rescue ArgumentError
        Rigor.dump_type(x)
      end
    RUBY
  end

  it "types a rescue modifier in an operand position from its withheld entry" do
    expect(dumps(<<~RUBY)).to eq(["[Dynamic[Integer?] | Dynamic[top]]"])
      def m(s)
        x = nil
        y = [((x = "s"; Integer(s)) rescue x)]
        Rigor.dump_type(y)
      end
    RUBY
  end

  # A guard: master answered the same, from the clause typed on its own.
  it "types a begin in an operand position from its clause's withheld entry" do
    expect(dumps(<<~RUBY)).to eq(["[Dynamic[Integer?] | Dynamic[top]]"])
      def m(s)
        x = nil
        y = [begin; x = "s"; Integer(s); rescue ArgumentError; x; end]
        Rigor.dump_type(y)
      end
    RUBY
  end

  # `o.r` holds the Integer when either clause runs; only an attribute write in the operand moves it.
  it "drops a narrowed attribute the body writes, in an operand position" do
    expect(dumps(<<~RUBY)).to eq(["Dynamic[top]", "Dynamic[top]"])
      class Holder
        attr_accessor :r

        def initialize(r) = @r = r
      end

      def clause(s, t)
        o = Holder.new(t ? "a" : nil)
        return unless o.r.is_a?(String)

        puts(begin; o.r = 2; Integer(s); rescue ArgumentError; Rigor.dump_type(o.r); end)
      end

      def fallback(s, t)
        o = Holder.new(t ? "a" : nil)
        return unless o.r.is_a?(String)

        puts(((o.r = 2; Integer(s)) rescue Rigor.dump_type(o.r)))
      end
    RUBY
  end

  # A guard: master entered each clause the same way.
  it "enters each clause of a chain from the body's sources, not from an earlier clause" do
    expect(dumps(<<~RUBY)).to eq(["Dynamic[top]", '"k"', "Dynamic[top]", '"k"'])
      def m(s)
        x = nil
        k = "k"
        begin
          x = "s"
          Integer(s)
        rescue ArgumentError
          Rigor.dump_type(x)
          Rigor.dump_type(k)
          k = 1
        rescue TypeError
          Rigor.dump_type(x)
          Rigor.dump_type(k)
        end
      end
    RUBY
  end

  # Issue #2691's chain facts: Ruby reads nil in the clause. Both are guards: master dropped the `is_a?`
  # narrowing too, and a bare truthiness test narrows no attribute read today.
  { "a truthiness" => "o.r", "an `is_a?`" => "o.r.is_a?(String)" }.each do |label, guard|
    it "drops #{label} chain fact the body writes" do
      source = <<~RUBY
        require "rigor/testing"
        class Holder
          attr_accessor :r
        end

        def m(s)
          o = Holder.new
          o.r = "a"
          return unless #{guard}
          begin
            o.r = nil
            Integer(s)
          rescue ArgumentError
            Rigor.dump_type(o.r)
          end
        end
      RUBY
      result = analyze(files: { "code.rb" => source },
                       sig: { "holder.rbs" => "class Holder\n  attr_accessor r: String?\nend\n" })
      expect(result.diagnostics.map(&:message)).to eq(["dump_type: String?"])
    end
  end

  # A reader of the index off the check path (`type-of`, the language server, parameter inference, sig-gen, the
  # scanners) keeps the clause's own bindings, because a withheld argument in an arm would reach a callee's inferred
  # parameter (#1837).
  describe "the entry a reader off the check path takes" do
    # flip this when #3989 is fixed: Ruby reads "s", and `check` answers `Dynamic[top]`.
    it "reads a global the modifier's expression writes at its earlier value" do
      source = "def work(s) = Integer(s)\ndef m(s)\n  $g = nil\n  ($g = \"s\"; work(s)) rescue p($g)\nend\n"
      expect(type_of_last_read(source, Prism::GlobalVariableReadNode)).to eq("nil")
    end

    # flip this when #3989 is fixed: Ruby reads "s", and `check` answers `Dynamic[top]`.
    it "reads a local a returned begin writes at its earlier value" do
      source = <<~RUBY
        def work(s) = Integer(s)
        def m(s)
          x = nil
          return begin; x = "s"; work(s); rescue ArgumentError; p(x); end
        end
      RUBY
      expect(type_of_last_read(source, Prism::LocalVariableReadNode)).to eq("nil")
    end

    # Guards: master's scan gave each of these answers. They go away with this entry (#3989).
    {
      "that only removes from it" => ["h = { a: 1 }", "h.delete(:a)", "h", "{ ?a: 1 }"],
      "that removes by a block" =>
        ["h = { a: 1 }", "h.reject! { |_k, v| v }", "h", "Hash[Dynamic[top] | Symbol, 1 | Dynamic[top]]"],
      "that removes and stores" =>
        ["h = { a: 1 }", "h.delete(:a)\nh[:b] = 2", "h", "Hash[Dynamic[top] | Symbol, Dynamic[top] | Integer]"],
      "that removes and binds it again" =>
        ["h = { a: 1 }", "h.delete(:a)\nh ||= {}", "h", "Hash[Dynamic[top] | Symbol, 1 | Dynamic[top]]"],
      "that removes through an alias it hands on" =>
        ["h = { a: 1 }", "g = h\ng.delete(:a)\no.take(g)", "h", "Hash[Dynamic[top] | Symbol, 1 | Dynamic[top]]"],
      "that removes from a literal union's collection" =>
        ["h = %w[a b].select { |e| e == s }", "h.pop", "h", 'Array["a" | "b" | Dynamic[top]]']
    }.each do |label, (init, body, read, type)|
      it "reads the contents past a body #{label}" do
        source = "def m(s, o)\n#{init}\nbegin\n#{body}\nInteger(s)\nrescue ArgumentError\np(#{read})\nend\nend\n"
        expect(type_of_last_read(source, Prism::LocalVariableReadNode)).to eq(type)
      end
    end

    # A guard, as above.
    it "drops an attribute's narrowing the body writes" do
      source = <<~RUBY
        class Box
          attr_accessor :r
          def initialize(r) = @r = r
        end
        def m(s)
          box = Box.new(s)
          return unless box.r.is_a?(String)
          begin
            box.r = 2
            Integer(s)
          rescue ArgumentError
            box.r
          end
        end
      RUBY
      expect(type_of_last_read(source, Prism::CallNode)).to eq("Dynamic[top]")
    end

    # A guard, as above.
    it "reports nothing on a callee that tests the parameter an arm passes a written local" do
      source = <<~RUBY
        class Subject
          def m(s)
            conn = 1
            begin
              conn = 2
              Integer(s)
            rescue ArgumentError
              use(conn)
            end
          end

          def use(v)
            w = v.nil? ? v : 3
            w.succ
          end
        end
      RUBY
      result = analyze(files: { "code.rb" => source }, config: { "parameter_inference" => true })
      expect(result.diagnostics.map(&:qualified_rule)).to eq([])
    end
  end

  # A guard for parameter inference: `ClauseContentFloor` is all that widens `xs` there.
  it "hands parameter inference no literal shape the body has mutated" do
    source = <<~RUBY
      class Subject
        def first_of(xs)
          Rigor.dump_type(xs.first)
          xs.first.upcase
        end

        def m(s)
          xs = [1]
          begin
            xs.clear
            xs << "x"
            Integer(s)
          rescue ArgumentError
            first_of(xs)
          end
        end
      end
    RUBY
    result = analyze(files: { "code.rb" => %(require "rigor/testing"\n#{source}) },
                     config: { "parameter_inference" => true })
    expect(result.diagnostics.map(&:message)).to eq(["dump_type: 1 | Dynamic[top]"])
  end

  # No handler evaluates these headers' writes, so each is recorded as a raise source of its own. The block parameter's
  # default is a guard: master withheld it too.
  {
    "a singleton class body's expression" => "class << (x = s); self; end",
    "a singleton class body's bare write" => "class << x = s; self; end",
    "a singleton definition's receiver" => "def (x = s).foo = 1",
    "an immediate block's parameter default" => "[].each { |v = (x = s)| v }"
  }.each do |title, write|
    it "withholds a name written in #{title}" do
      expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
        def m(s)
          x = nil
          begin
            #{write}
            Integer(s)
          rescue ArgumentError
            Rigor.dump_type(x)
          end
        end
      RUBY
    end
  end
end
