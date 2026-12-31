# frozen_string_literal: true

require "spec_helper"
require "prism"

# Issue #4145 — `(c = 5; c)` written as an operand is worth its last statement, which reads what the earlier ones
# left. `ExpressionTyper` types that statement alone, from the scope the expression was entered from, so with `c` on
# `nil` the sum `(c = 5; c) + 1` reported `undefined method '+' for nil`. No type changes: where the stale type can be
# `nil` or is `false`, the reports that rest on it are withheld, as over any `ReportDoubt` mark.
RSpec.describe Rigor::Inference::SequenceDoubt, type: :runner do
  def diagnostics(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics
  end

  # The `call.` and `flow.always` rows each program draws, by program. Each is a method body of its own in a class with
  # some helpers. A `¶` in a program is a line break.
  def rows_by_program(programs, prefix: /\Acall\.(?!self-undefined)|\Aflow\.always/)
    source = "#{PRELUDE}class K\n#{HELPERS}"
    first_lines = programs.each_with_index.map do |program, index|
      source << "  def m#{index}\n"
      line = source.count("\n") + 1
      source << program.gsub("¶", "\n") << "\n  end\n"
      line
    end
    rows = diagnostics("#{source}end\n").select { |row| row.rule.to_s.match?(prefix) }
    rows.group_by { |row| programs[first_lines.rindex { |line| line + 2 <= row.line }] }
        .transform_values { |found| found.map(&:message) }
  end

  before do
    stub_const("PRELUDE", <<~RUBY)
      class O
        def fill = $g = 1
        def self.setc(k) = k.class_variable_set(:@@c, 1)
        def wipe(k) = k.a = nil
        def store(l) = l[0] = 1
        def puth(h) = h[:a] = 1
        def fillx(s) = s.x = 1
        def app(s) = s << "a"
        def run = yield
        def keep(f) = f
      end
      S = Struct.new(:x)
    RUBY
    stub_const("HELPERS", <<~RUBY)
      attr_accessor :a
      def fill = @a = 1
      def fillg = $g = 1
      def setc = @@c = 1
      def id(*x) = x.last
      def push(l) = l << 1
      def callit = @f.call
      def name = @a
      def ok = true
      LIM = nil
      def one = 1
      def lim = self.class.instance_exec { remove_const(:LIM); const_set(:LIM, 1) }
      def wipe = @a = nil
      def readc = @@c
      def readg = $g
    RUBY
  end

  # The lists of which a call that neither `nil` nor `false` answers is reported, with every variable holding `entry`.
  def reported(lists, entry: "nil", call: "zork")
    program = ->(list) { "a = b = c = d = @a = @@c = $g = #{entry}; #{list}.#{call}" }
    rows = rows_by_program(lists.map(&program))
    lists.select { |list| rows[program[list]]&.any? { |message| message.include?("`#{call}'") } }
  end

  # The first node of `source` and a scope that binds `locals`.
  def list_and_scope(source, **locals)
    node = Prism.parse(source, scopes: [locals.keys]).value.statements.body.first
    scope = Rigor::Scope.empty(environment: Rigor::Environment.default).with_source_path("t.rb")
    [node, locals.reduce(scope) { |acc, (name, type)| acc.with_local(name, type) }]
  end

  def doubted(lists, entry)
    lists.select do |list|
      node, scope = list_and_scope(list, b: entry, c: entry)
      scope.type_of(node)
      scope.sequence_doubt?(node)
    end
  end

  let(:nothing) { Rigor::Type::Combinator.constant_of(nil) }

  describe "a list whose last statement reads what an earlier one may have written" do
    it "is in doubt for a local, by any form of write at any depth" do
      lists = [
        "(c = 5; c)", "(c += 1; c)", "(c ||= 1; c)", "(c &&= 1; c)", "(c, b = 1, 2; c)", "(for c in [1] do end; c)",
        "(begin; foo; rescue => c; end; c)", "([1] => [c]; c)", "(/(?<c>a)/ =~ 'a'; c)", "([1].each { c = 1 }; c)",
        "(c = 1 if foo; c)", "(c = 5; (b = 1; c))", "(b = 1; c = 5; 6; c)"
      ]
      expect(reported(lists)).to eq([])
      expect(rows_by_program(["[{}].each { (it[:k] = 1; it[:k]) + 1 }"])).to eq({})
    end

    it "is in doubt where the last statement is a compound write" do
      expect(reported(["(c = 5; c ||= nil)", "(c = 5; c &&= 1)", "(foo; @a ||= nil)", "(foo; @a &&= 1)"])).to eq([])
    end

    it "is in doubt for a local an earlier statement writes through" do
      lists = [
        "(c[:k] = 1; c)", "(c[:k] ||= 1; c)", "(c[:k] &&= 1; c)", "(c[:k] += 1; c)", "(c[:k], b = 1, 2; c)",
        "(c.x = 1; c)", "(c.x ||= 1; c)", "(c.x &&= 1; c)", "(c.x += 1; c)", "(c.x, b = 1, 2; c)", "(c << 1; c)",
        "(c.first.push(1); c)", "((c) << 1; c)"
      ]
      expect(reported(lists)).to eq([])
    end

    it "is in doubt for another variable or a match reference, after a write of it or any call" do
      writes = %w[@a @@c $g].map { |name| "(#{name} = 1; #{name})" }
      calls = ["foo", "yield", "super()", "super", "b.x ||= 1", "b.x &&= 1", "b.x += 1", "b[0] ||= 1", "b[0] &&= 1",
               "b[0] += 1", "b.x, d = 1, 2", "b[0], d = 1, 2"].map { |call| "(#{call}; @a)" }
      expect(reported(writes + calls + ["(foo; @@c)", "(foo; $g)"])).to eq([])
      # A match reference has the type `nil` where a match has failed.
      matches = ["($~ = nil; $1)", "($~ = nil; $&)", "(foo; $1)", "(foo; $&)"]
      expect(reported(matches, entry: "nil; return if 'x' =~ /(y)/")).to eq([])
    end

    # A method body cannot assign a constant.
    it "is in doubt for a constant" do
      forms = ["A = nil; A", "A ||= 'x'; A", "A &&= 'x'; A", "A += 'x'; A", "A, b = 1, 2; A", "O::A = nil; O::A",
               "O::A ||= 1; O::A", "O::A &&= 1; O::A", "O::A += 1; O::A", "O::A, b = 1, 2; O::A", "A = nil; A ||= nil",
               "A = nil; A &&= nil", "A = nil; A &= true"]
      kept = (forms + ["b = nil; A"]).select do |form|
        source = "module O; A = nil; end\nA = nil\n(#{form}).zork\n"
        diagnostics(source).any? { |row| row.line == 5 && row.message.include?("zork") }
      end
      expect(kept).to eq(["b = nil; A"])
    end

    it "is in doubt as a `begin`, one list with its `else`" do
      lists = ["begin; c = 5; c; end", "begin; c = 5; rescue; 'z'; else; c; end",
               "begin; rescue; 'z'; else; c = 5; c; end", "begin; c = 5; ensure; 1; end"]
      other = ["begin; c = 5; c; rescue; 'z'; else; end", "begin; b = 5; rescue; 'z'; else; c; end",
               "begin; b; rescue; c = 5; c; end", "begin; b; ensure; c = 5; c; end", "begin; end"]
      expect(doubted(lists + other, nothing)).to eq(lists.first(3))
    end

    it "is in doubt where its type is `false` or may be `nil`, and nowhere else" do
      expect(reported(["(c = 5; c)", "(foo; @a)"], entry: "false")).to eq([])
      expect(reported(["(c = 5; c.nil?)", "(c = 5; c > 9)"], entry: "7")).to eq([])
      string = Rigor::Type::Combinator.nominal_of("String")
      nullable = Rigor::Type::Combinator.union(string, nothing)
      expect(doubted(["(c = 'a'; c)", "(b = 'a'; c)"], nullable)).to eq(["(c = 'a'; c)"])
      expect(doubted(["(c = 'a'; c)"], string)).to eq([])
      expect(doubted(["(c = 'a'; c)"], Rigor::Type::Combinator.nominal_of("NilClass"))).to eq(["(c = 'a'; c)"])
      other = ["(c = 5; c)", "(foo; @a)", "(c = 5; c > 3)", "(c = 'a'; [c])"]
      expect(reported(other, entry: "7")).to eq(other)
    end
  end

  it "leaves every other list alone" do
    lists = [
      "(b = 5; c)", "(b = 5; c ||= nil)", "(b << 1; c)", "(b = 5; @a)", "(foo; c)", "(c)", "(c; nil)", "(c = 5; nil)",
      "(c += 1; b)",
      # Known limits: a local handed to a call, or written by an `eval`.
      "(foo(c); c)", "(eval('c = 1'); c)"
    ]
    expect(reported(lists)).to eq(lists)
  end

  it "is no doubt where the type is unknown, or a part does not decide the value" do
    raising = [
      "x = nil; x ||= begin; y = [1]; y << 2; y; end; x.zork",
      "x = [1, 2].map do |i| begin; y = i.to_s; y; rescue StandardError; 'a'; end end; x.zork",
      "x = [1, 2].each_with_object([]) { |i, acc| begin; acc << i; acc; end }; x.zork",
      "x = if ARGV.empty? then begin; y = 's'; y.upcase; end else 't' end; x.zork",
      "id(fill, ((c = nil; c) ? 1 : 2)).zork", "c = nil; d = begin; 'a'; ensure; [(c = 5; c)].last; end; d.zork",
      "c = nil; d = -> { (c = 5; c) }; d.zork", "c = nil; [defined?((c = 5; c))].zork",
      "c = nil; [(b = 1; 2), -> { (c = 5; c) }].zork", "c = 5; d = [-> { [(c = nil; c)].last.to_s }]; d.zork"
    ]
    expect(rows_by_program(raising).keys).to match_array(raising)
  end

  it "does not take a nested `def`'s own local for a marked one of the same name" do
    node, scope = list_and_scope("[(b = 1; 2), def zz(c) = c]", b: nothing, c: nothing)
    marked = scope.with_report_doubt(%i[local c], :redo)
    expect(Rigor::Inference::ReportDoubt.doubtful?(node, marked)).to be(false)
  end

  it "changes no type" do
    types = {
      "(c = 5; c)" => "nil", "(foo; @a)" => "nil", "(c = 5; c.nil?)" => "true", "[(c = 5; c)].last" => "nil",
      "begin; c = 5; rescue; 'z'; else; c; end" => '"z"?'
    }
    program = ->(list) { "c = @a = nil; dump_type(#{list})" }
    rows = rows_by_program(types.keys.map(&program), prefix: /\Adump/)
    expect(types.keys.to_h { |list| [list, rows[program[list]].first.delete_prefix("dump_type: ")] }).to eq(types)
  end

  describe "what carries the doubt" do
    it "is any value built from the list, for each of the call rules" do
      silent = [
        "c = nil; [(c = 5; c)].last + 1", "c = nil; { a: [(c = 5; c)] }[:a].first + 1", "c = nil; 1 + (c = 5; c)",
        "c = nil; [1].fetch([(c = 0; c)].last)", "c = nil; id((c = 5; c)) + 1",
        "@a = (ARGV.join if ARGV.size > 1); d = [(fill; @a)].last; d.upcase"
      ]
      expect(rows_by_program(silent)).to eq({})
      plain = silent.map { |program| program.gsub(/\(c = \S+; c\)/, "(b = 1; c)").sub("(fill; @a)", "(b = 1; @a)") }
      expect(rows_by_program(plain).keys).to match_array(plain)
    end

    it "is a variable written from it, until the next write" do
      silent = [
        "c = nil; d = [(c = 5; c)].last; d + 1", "c = nil; d, e = (c = 5; c), 1; d + 1",
        "c = nil; d = nil; d ||= (c = 5; c); d + 1", "c = nil; @d = [(c = 5; c)].last; @d + 1",
        "c = nil; [(c = 5; c)] => [d]; d + 1",
        "c = nil; d = [(c = 5; c)].last; [d].last + 1", "c = nil; d = [(c = 5; c)].last; puts(1) if d.nil?",
        "c = nil; d = begin; [(c = 5; c)].last; end; d + 1", "c = nil; d = (e = 1; [(c = 5; c)].last); d + 1"
      ]
      expect(rows_by_program(silent)).to eq({})
      rewritten = "c = nil; d = [(c = 5; c)].last; d = nil; d + 1"
      expect(rows_by_program([rewritten]).keys).to eq([rewritten])
    end

    it "is a slot written from it" do
      slot = "c = nil; h = {}; h[:a] ||= [(c = 5; c)].last; h[:a] + 1"
      expect(rows_by_program([slot])).to eq({})
    end

    # The evaluator types the value of a plain write past the list's own writes.
    it "is not a variable a plain write gives the list itself" do
      written = ["d = (c = 5; c); d.zork", "d = (b = 1; (c = 5; c)); d.zork", "d = begin; c = 5; c; end; d.zork"]
      expect(rows_by_program(written.map { |program| "c = nil; #{program}" }).size).to eq(3)
    end
  end

  describe "the mark on a list" do
    let(:call_rule) { "call.undefined-method" }

    def declines?(node, scope) = Rigor::Inference::ReportDoubt.declines?(node, scope, call_rule)

    it "is set where the typer types the list, and the question only reads it" do
      unknown = Rigor::Type::Combinator.untyped
      node, scope = list_and_scope("(u.bar; c = 5; [(c = 6; c)].last; c)", u: unknown, c: nothing)
      tables = [scope.dynamic_origins, scope.optimistic_origins, scope.void_origins, scope.plugin_typed_calls]
      events = Rigor::Inference::FlowTracer.record { expect(declines?(node, scope)).to be(false) }
      expect([events, *tables, scope.sequence_doubts]).to all(be_empty)
      scope.type_of(node)
      expect(scope.sequence_doubts.keys).to eq([node])
      expect(declines?(node, scope)).to be(true)
    end

    it "stands once one typing gave `nil`, whatever another gives" do
      node, scope = list_and_scope("(c = 5; c)", c: nothing)
      scope.with_local(:c, Rigor::Type::Combinator.constant_of(5)).type_of(node)
      expect(declines?(node, scope)).to be(false)
      scope.type_of(node)
      scope.with_local(:c, Rigor::Type::Combinator.constant_of(5)).type_of(node)
      expect(declines?(node, scope)).to be(true)
    end

    # The evaluator types this operand past its writes, so the rule's own typing is the one that gives `nil`.
    it "is read by a rule that has typed the value it reports on" do
      source = "class A\n  def m\n    c = nil\n    (c = 5; c) + 1\n  end\nend\n"
      expect(analyze(source).diagnostics.map(&:rule)).to eq([])
    end

    it "goes to private tables with the other records" do
      node, scope = list_and_scope("(c = 5; c)", c: nothing)
      isolated = scope.with_isolated_side_tables
      isolated.type_of(node)
      expect([isolated.sequence_doubt?(node), scope.sequence_doubt?(node)]).to eq([true, false])
    end

    # Code the engine types nowhere: a dead arm, and the operand of `defined?`.
    def untyped_code(list)
      <<~RUBY
        require "rigor/testing"
        include Rigor::Testing
        LEGACY = false
        class Page
          def dead
            mode = nil
            out = LEGACY ? #{list} : "new"
            out.upcase
            7
          end
          def asked
            mode = nil
            ok = defined?(#{list})
            ok ? 1 : 2
            7
          end
        end
        dump_type(Page.new.dead)
        dump_type(Page.new.asked)
      RUBY
    end

    it "types nothing the engine does not, so it leaves no self-call miss" do
      source = untyped_code('(mode = "old"; render_old(mode))')
      config = { "severity_overrides" => { "call.self-undefined-method" => "error" } }
      expect(analyze(source, config: config).diagnostics.map(&:rule)).not_to include("call.self-undefined-method")
      typed = source.sub("LEGACY = false", "LEGACY = [true, false].sample")
      expect(analyze(typed, config: config).diagnostics.map(&:rule)).to include("call.self-undefined-method")
    end

    it "leaves no value of a jump in it" do
      source = untyped_code("(mode = 5; [1].map { return mode }.first || mode)")
      types = diagnostics(source).map(&:message).grep(/\Adump_type/)
      expect(types).to eq(["dump_type: 7", "dump_type: 7"])
    end

    it "leaves no state of a method's recursion" do
      source = <<~RUBY
        LEGACY = false
        class Page
          def a(n) = b(n)
          def b(n) = c(n)
          def c(n)
            t = nil
            r = LEGACY ? (t = n; a(t)) : "x"
            r
          end
          def run
            y = a(1)
            y.nil? ? y.foo : 1
          end
        end
      RUBY
      expect(diagnostics(source).map(&:rule).grep(/\Acall\./)).to eq([])
    end
  end

  describe "against Ruby" do
    # Each program and what Ruby 4.0 answers. The first four are the issue's. The others are of the kinds an
    # evaluated list would report: its literal outlives a later change, or it folds a defensive predicate.
    let(:answers) do
      {
        "c = nil; (c = 5; c) + 1" => 6,
        "m = 0; v = 2; (m = v * 2; m > 3) ? 1 : 2" => 1,
        "h = {}; (h[:k] = 1; h[:k]) + 1" => 2,
        "a = []; (a << 1; a.first) + 1" => 2,
        "(x = [nil]; [x, x << 1]).first.last + 1" => 2,
        "(x = [nil]; x).tap { |v| v[0] = 1 }.first + 1" => 2,
        "(x = [nil]; x).push(1).last + 1" => 2,
        "(x = [nil]; x).unshift(1).first + 1" => 2,
        "(x = [nil]; x).insert(0, 1).first + 1" => 2,
        "(x = [nil]; x).concat([1]).last + 1" => 2,
        "(x = [nil]; x).fill(1).first + 1" => 2,
        "(x = [nil]; x).map! { 1 }.first + 1" => 2,
        "(x = [nil]; x).replace([1]).first + 1" => 2,
        "(x = [nil]; [x, x.push(1)]).first.last + 1" => 2,
        "(x = [nil]; [x, x.clear, x << 1]).first.first + 1" => 2,
        "(x = [nil]; [x, x[0] = 1]).first.first + 1" => 2,
        "(x = []; [x, x << 1]).first.first + 1" => 2,
        "(x = []; x).tap { |v| v << 1 }.first + 1" => 2,
        "(x = []; x).tap { |v| push(v) }.first + 1" => 2,
        "(x = {}; [x, x[:k] = 1]).first[:k] + 1" => 2,
        "(x = {}; x).tap { |v| v[:k] = 1 }[:k] + 1" => 2,
        "(x = { k: nil }; x).merge!(k: 1)[:k] + 1" => 2,
        "(x = { k: nil }; x).update(k: 1)[:k] + 1" => 2,
        "(x = { k: nil }; [x, x.store(:k, 1)]).first[:k] + 1" => 2,
        "(x = { k: nil }; x).each { |k, _| x[k] = 1 }[:k] + 1" => 2,
        "y = (x = [nil]; x); y[0] = 1; y.first + 1" => 2,
        "y = (x = [nil]; x); push(y); y.last + 1" => 2,
        "y = (x = { k: nil }; x); y[:k] = 1; y[:k] + 1" => 2,
        "y = (x = []; x); y << 1; y.first + 1" => 2,
        "(x = S.new(nil); x).tap { |v| v.x = 1 }.x + 1" => 2,
        "(x = S.new(nil); [x, x.x = 1]).first.x + 1" => 2,
        "return 0 if (n = one.to_s; n.nil?)" => nil,
        'return 0 if (n = "a"; n.nil?)' => nil,
        "puts(1) if (n = one.to_s; n.nil?)" => nil,
        "puts(1) unless (n = one.to_s; n)" => nil,
        "puts(1) unless (n = one.to_s; !n.nil?)" => nil,
        "puts(1) if (n = one.to_s; !n)" => nil,
        "puts(1) if (n = one.to_s; n.empty?)" => nil,
        "puts(1) if (n = 1; n.zero?)" => nil,
        "puts(1) if (n = 1; n.is_a?(String))" => nil,
        "(n = one.to_s; n.nil?) ? 1 : 2" => 2,
        "(n = 1; n.nil?) && puts(1)" => false,
        "(n = 1; !n.nil?) || puts(1)" => true,
        "puts(1) if !(n = one.to_s; n.nil?)" => nil,
        "puts(1) if (begin; n = one.to_s; n.nil?; end)" => nil,
        "puts(1) while (n = one.to_s; n.nil?)" => nil,
        "puts(1) until (n = one.to_s; !n.nil?)" => nil,
        "puts(1) if (n = one; n == 2)" => nil,
        "case when (n = one.to_s; n.nil?) then puts(1) end" => nil
      }
    end

    # Each runs in Ruby without an error, called with a block that writes `@a`.
    let(:running) { <<~'PROGRAMS'.lines(chomp: true) }
      c = nil; (begin; c = 5; c; end) + 1
      c = nil; (c = 5 if true; c) + 1
      c = nil; (c = "a"; c).upcase
      @a = nil; (@a = 5; @a) + 1
      @a = nil; (self.a = 5; @a) + 1
      $g = nil; ($g = 5; $g) + 1
      h = { k: nil }; (h[:k] = 1; h[:k]) + 1
      c = nil; puts(1) if (c = 5; c)
      c = nil; [(c = 5; c)].last + 1
      c = nil; id(1, (c = 5; c)) + 1
      c = nil; 1 + (c = 5; c)
      c = nil; "#{c = 5; c}".to_i + 1
      u = nil; (u = 1; u += 1; u) + 1
      u = 0; (u += 1; u) + 1
      c = nil; (begin; c = 5; rescue; 1; else; c; end) + 1
      c = nil; (begin; c = 5; c; rescue; 1; ensure; 3; end) + 1
      c = nil; (c = 5 if true; c = 6; c) + 1
      a = nil; h = [1]; (case h; in [Integer => a, *] then b = a; b; end) + 1
      a = nil; h = [1]; x = [case h; in [Integer => a, *] then b = a; b; end].first; x + 1
      a = nil; h = [1]; [case h; in [Integer => a] then (b = a; b); end].first + 1
      a = nil; h = [1]; [case h; in [Integer => a] then [1].map { (b = a; b) }.first; end].first + 1
      e = nil; puts(1) if (begin; Integer("a"); nil; rescue ArgumentError => e; w = e; w; end)
      n = 0; (begin; Integer("a"); nil; rescue; n += 1; retry if n < 3; n; end) + 1
      x = nil; puts(1) if (case x = [1].size when 0 then nil else y = x; y end)
      k = nil; (case 5 when (k = 5) then j = k; j else 0 end) + 1
      q = nil; [(q = 1), (r = q; r)].last + 1
      q = nil; { a: (q = 1), b: (r = q; r) }[:b] + 1
      q = nil; puts(1) if ((q = 1; raise "x") rescue (r = q; r))
      q = nil; [(q = 1), 5].map { |_| (r = q; r) }.first + 1
      q = nil; [(q = 1), begin; r = q; r; end].last + 1
      q = nil; ((q = 1) + (r = q; r)) + 1
      q = nil; id((q = 1), (r = q; r)) + 1
      @a = nil; [fill, (r = @a; r)].last + 1
      @a = nil; [self.fill, (r = @a; r)].last + 1
      @a = nil; [(self.a ||= 1), (r = @a; r)].last + 1
      @a = nil; [yield, (r = @a; r)].last + 1
      @a = nil; [yield, begin; r = @a; r; end].last + 1
      @a = nil; id(yield, (r = @a; r) + 1)
      @a = nil; [yield, 0].last + (r = @a; r)
      @a = nil; id(yield, [1].map { (r = @a; r) + 1 })
      @a = nil; yield && (r = @a; r) + 1
      @a = nil; yield; (r = @a; r) + 1
      @a = nil; yield; [(r = @a; r)].last + 1
      @a = nil; id(yield, ((r = @a; r) ? 1 : 2))
      @a = nil; "#{yield}#{(r = @a; r) + 1}"
      h = { a: nil }; g = h; [(g[:a] = 1), (r = h[:a]; r)].last + 1
      h = { a: nil }; g = h; g[:a] = 1; (r = h[:a]; r) + 1
      l = []; [push(l), (r = l.first; r)].last + 1
      l = []; push(l); (r = l.first; r) + 1
      l = []; [[l].each { |m| m << 1 }, (r = l.first; r)].last + 1
      $g = nil; [O.new.fill, (r = $g; r)].last + 1
      $g = nil; O.new.fill; (r = $g; r) + 1
      $g = nil; [fillg, (r = $g; r)].last + 1
      q = nil; [eval("q = 1"), (r = q; r)].last + 1
      q = nil; eval("q = 1"); (r = q; r) + 1
      q = nil; [binding.local_variable_set(:q, 1), (r = q; r)].last + 1
      q = nil; binding.local_variable_set(:q, 1); (r = q; r) + 1
      q = nil; [-> { q = 1 }.call, (r = q; r)].last + 1
      q = nil; f = -> { q = 1 }; f.call; (r = q; r) + 1
      q = nil; [<<~A, (r = q; r)].last + 1¶#{q = 1}¶A
      @a = nil; [defined?(fill.succ), (r = @a; r)].last + 1
      @a = nil; w = defined?(fill.succ); (r = @a; r) + 1
      $g = nil; [Lazy, (r = $g; r)].last + 1
      $g = nil; Lazy; (r = $g; r) + 1
      @@c = nil; setc; (r = @@c; r) + 1
      @@c = nil; O.setc(self.class); (r = @@c; r) + 1
      @a = nil; me = self; me.a = 1; (r = @a; r) + 1
      @a = nil; me = self; [(me.a = 1), (r = @a; r)].last + 1
      @a = nil; case 1; in ^(fill) then (r = @a; r) + 1; end
      a = nil; case 1; in Integer => a if (r = a; r) + 1 then 2; end
      @a = nil; (fill; @a) + 1
      @a = nil; puts(1) if (fill; @a)
      q = 0; f = -> { (r = q; r) + 1 }; q = 1; f.call
      q = nil; f = -> { (r = q; r) + 1 }; q = 1; f.call
      q = nil; f = proc { (r = q; r) + 1 }; q = 1; f.call
      c = 1; (c = nil; eval("c = 1"); c) + 1
      (c = nil; eval("c = 1"); c) + 1
      (c = nil; binding.local_variable_set(:c, 1); c) + 1
      (c = nil; f = -> { c = 1 }; f.call; c) + 1
      (c = nil; [1].each { c = 1 }; c) + 1
      (c = nil; [1].each { |x| c = 1 }; c) + 1
      (c = nil; 1.then { c = 1 }; c) + 1
      (l = []; push(l); l.first) + 1
      (l = []; id(l) << 1; l.first) + 1
      (l = []; m = l; m << 1; l.first) + 1
      (l = []; [l].each { l.push(1) }; l.first) + 1
      (l = [nil]; O.new.store(l); l.first) + 1
      (l = [nil]; O.new.store(l); l[0]) + 1
      (h = { a: nil }; g = h; g[:a] = 1; h[:a]) + 1
      (h = { a: nil }; h[:a] = 1; h[:a]) + 1
      (h = {}; O.new.puth(h); h[:a]) + 1
      (h = { a: nil }; O.new.puth(h); h[:a]) + 1
      (s = S.new(nil); s.x = 1; s.x) + 1
      (s = S.new(nil); t = s; t.x = 1; s.x) + 1
      (s = S.new(nil); O.new.fillx(s); s.x) + 1
      (s = +""; O.new.app(s); s.empty? ? nil : 1) + 1
      puts(1) if (s = +""; O.new.app(s); s == "a")
      puts(1) unless (l = []; push(l); l.empty?)
      puts(1) unless (l = []; m = l; m << 1; l.empty?)
      puts(1) if (c = false; [1].each { c = true }; c)
      puts(1) if (c = false; O.new.run { c = true }; c)
      puts(1) if (c = false; eval("c = true"); c)
      c = 5; @f = -> { c = 1 }; (c = nil; callit; c) + 1
      c = nil; @f = -> { c = 1 }; (c = nil; callit; c) + 1
      c = 5; f = -> { c = 1 }; @f = f; [(c = nil; callit; c)].last + 1
      @a = nil; yield; (x = name; x) + 1
      @a = nil; yield; (x = self.name; x) + 1
      @a = nil; yield; (x = a; x) + 1
      @a = nil; yield; (x = self.a; x) + 1
      @a = nil; [yield, (x = a; x)].last + 1
      @a = nil; [fill, (x = a; x)].last + 1
      @a = nil; [yield, (x = name; x)].last + 1
      @a = nil; [fill, (x = send(:a); x)].last + 1
      @a = nil; [yield, (x = [1].map { a }.first; x)].last + 1
      @a = nil; [yield, (x = a.nil?; x ? nil : 1)].last + 1
      @a = nil; yield; (x = instance_variable_get(:@a); x) + 1
      return 1 if a; yield; (x = a; x) + 1
      return 1 unless a.nil?; [yield, (x = a; x)].last + 1
      return 1 if a; [yield, (x = a; x)].last + 1
      return 1 if self.a; [yield, (x = self.a; x)].last + 1
      "x" =~ /(y)?/; ["ay" =~ /(y)/, (r = $1; r)].last + "a"
      "x" =~ /(y)?/; "ay" =~ /(y)/; (r = $1; r) + "a"
      (x = 1; x = nil if false; x) + 1
      (x = nil; x ||= 1; x) + 1
      (x = nil; while x.nil? do x = 1 end; x) + 1
      (x = nil; begin; x = 1; raise "a"; rescue; end; x) + 1
      (x = nil; begin; x = Integer("1"); rescue; x = nil; end; x) + 1
      (x = 0; x += 1; y = x; y) + 1
      (x = nil; (x = 1; 2); x) + 1
      (x, y = 1, 2; y) + 1
      (x = y = 1; x) + 1
      (i = nil; [3].each_with_index { |v, i| v }; i.nil? ? 1 : 2) + 1
      (x = nil; loop { x = 1; break }; x) + 1
      (x = nil; catch(:t) { x = 1; throw :t }; x) + 1
      (x = nil; tap { x = 1 }; x) + 1
      (x = nil; x = yield; x) + 1
      (x = nil; ObjectSpace.each_object(Class).first(1).each { x = 1 }; x) + 1
      (x = nil; f = proc { x = 1 }; [1].each(&f); x) + 1
      (x = nil; f = proc { x = 1 }; O.new.run(&f); x) + 1
      (x = nil; f = proc { x = 1 }; O.new.keep(f).call; x) + 1
      (x = nil; define_singleton_method(:zz) { x = 1 }; zz; x) + 1
      (x = nil; b = binding; b.local_variable_set(:x, 1); x) + 1
      (x = nil; b = binding; b.eval("x = 1"); x) + 1
      (x = nil; "a".gsub("a") { x = 1; "b" }; x) + 1
      (x = [nil]; x.map! { 1 }; x.first) + 1
      (x = [nil]; x.fill(1); x.first) + 1
      (x = [nil]; y = x; y.map! { 1 }; x.first) + 1
      (x = [nil]; [x].first.fill(1); x.first) + 1
      (x = [[]]; x.first << 1; x.first.first) + 1
      (x = [[]]; x.each { |z| z << 1 }; x.first.first) + 1
      (x = { a: [] }; x[:a] << 1; x[:a].first) + 1
      @m2 = nil; (@m2 ||= (u = 5; u)) + 1
      self.a = 1; return unless a; O.new.wipe(self); puts(1) unless (x = a; x)
      self.a = 1; return unless self.a; O.new.wipe(self); puts(1) unless (x = self.a; x)
      self.a = 1; return unless a; O.new.wipe(self); puts(1) if (x = a; x.nil?)
      self.a = 1; return unless a; wipe; puts(1) unless (x = a; x)
      return if a; yield; puts(1) if (x = a; x)
      return if self.a; yield; puts(1) if (x = self.a; x)
      return if a; yield; puts(1) if (x = a; x == 1)
      @a = nil; yield; puts(1) if (x = a; x)
      @a = nil; yield; puts(1) if (x = self.a; x)
      @a = nil; yield; puts(1) if (x = name; x)
      return if a; [yield, (x = a; x)].last + 1
      return if name; yield; (x = name; x) + 1
      @a = nil; me = self; me.a = 1; puts(1) if (x = a; x)
      return if a; me = self; me.a = 1; (x = a; x) + 1
      case a when nil then yield; (x = a; x) + 1 end
      if a.is_a?(NilClass) then yield; (x = a; x) + 1 end
      return unless a.nil?; yield; (x = a; x) + 1
      @@c = nil; setc; (x = readc; x) + 1
      $g = nil; O.new.fill; (x = readg; x) + 1
      (l = [[]]; l.first.push(1); l.first.first) + 1
      (o = S.new(nil); [o].each { |z| z.x = 1 }; o.x) + 1
      (l = []; k = [l]; k[0] << 1; l.first) + 1
      (l = []; k = l; k.push(1) ; k = nil; l.first) + 1
      (c = nil; "#{c = 1}"; c) + 1
      (c = nil; [c = 1]; c) + 1
      (c = nil; true && (c = 1); c) + 1
      (c = nil; false || (c = 1); c) + 1
      (c = nil; case 1 when 1 then c = 1 end; c) + 1
      (c = nil; 1 => c; c) + 1
      (c = nil; (c = 1 while c.nil?); c) + 1
      (c = nil; (c = 1 until c); c) + 1
      (c = nil; for c in [1] do end; c) + 1
      (c = nil; "a" =~ /(?<z>a)/; c = 1; c) + 1
      (z = nil; /(?<z>a)/ =~ "a"; z) + "a"
      (c = nil; (c = 1; c); c) + 1
      (c = nil; def zz2 = nil; c = 1; c) + 1
      (c = nil; -> { c }; c = 1; c) + 1
      c = nil; (begin; c = 5; ensure; c; end) + 1
      lim; (x = LIM; x) + 1
      if LIM.nil? then lim; (x = LIM; x) + 1 end
      return unless "ay" =~ /(y)?/; "b" =~ /(z)?/ ; puts(1) unless (x = Regexp.last_match(1); x)
      return unless "ay" =~ /(y)/; "ab" =~ /(z)?/; puts(1) unless (x = $~[1]; x)
      c = nil; (begin; c = nil; c = 5; rescue; c; else; c; ensure; c = nil; end) + 1
      a = [nil]; (a.first; a[0] = 1; a.first) + 1
      o = S.new(nil); (o.x = 5; o.x) + 1
      o = S.new(nil); (o.x ||= 5; o.x) + 1
      h = {}; (h[:k] ||= 1; h[:k]) + 1
      h = { a: [] }; (h[:a] << 1; h[:a].first) + 1
      b = nil; (a, b = 1, 2; b) + 1
      b = nil; (for b in [1] do end; b) + 1
      b = nil; (begin; raise "a"; rescue => b; end; b).message
      b = nil; ([1] => [b]; b) + 1
      b = nil; (/(?<b>a)/ =~ "a"; b) + "a"
      b = nil; ([1].each { |z| b = z }; b) + 1
      (s = "ab"; s =~ /(b)/; $1) + "a"
      $~ = nil; ("ab" =~ /(b)/; $1) + "a"
      "x" =~ /(y)?/; ("ab" =~ /(b)/; $~[1]) + "a"
      c = nil; (check = 1; c = 2; [c].first) + 1
      c = nil; ((c = 1); c) + 1
      c = nil; (c = 1; (d = 2; c)) + 1
      c = nil; (c = 1; c ||= nil; c) + 1
      x = [1].first || (m = "boom"; raise m); x + 1
      x = one || (m = "boom"; raise m); x + 1
      x = nil; x = 1 if (t = one; t); y = x || (m = "no"; return m); y + 1
      c = nil; r = [(c = 5; c), 1].compact.first; r + 1
      v = begin; Marshal.dump(1); true; rescue TypeError; false; end; puts(1) if v
      c = nil; ((c = [1, 2]; c).first || 0) + 1
      c = nil; case (c = 5; c) when Integer then 1 else 2 end
      c = nil; d = (c = 5; c); puts(1) if d.nil?
      c = nil; d = (c = 5; c); d + 1
      c = nil; d = { k: (c = 5; c) }; d[:k] + 1
      a = nil; h = [1]; [case h; in [Integer => a] then (h ? [(b = a; b)].first : 1); end].first + 1
      [{}].map { (it[:k] = 1; it[:k]) }.first + 1
      c = nil; d, e = (c = 5; [c, 1]); d + 1
      c = nil; d = nil; [1].each { d = [(c = 5; c)].last }; d.nil? ? d.foo : 1
    PROGRAMS

    # Each runs, and is reported with or without this doubt: for a condition that is constant, or for a write of an
    # array's element through another array.
    let(:running_and_reported) { <<~PROGRAMS.lines(chomp: true) }
      a = []; ([a, 1].first << 1; a.first) + 1
      c = nil; puts(1) if (c = 5; c) && c
      @a = nil; case 1; in Integer if fill then (r = @a; r) + 1; end
      (x = nil; x = 1 if ok; x) + 1
      (c = nil; (c = 1) if ok; c) + 1
      (c = nil; c = 1 unless c; c) + 1
      x = (one > 0 ? 1 : (m = "boom"; raise m)); x + 1
      x = begin; m = one; m.positive? ? 1 : raise(m.to_s); end; x + 1
    PROGRAMS

    # Each raises a NoMethodError or a TypeError in Ruby, and was reported from the entry's binding. The list
    # holds the `nil` itself, before its writes or after them; some typing of it gave that.
    let(:raising_and_withheld) { <<~'PROGRAMS'.lines(chomp: true) }
      q = nil; [(q = 1), (q = nil; q)].last.nope8
      c = nil; [fill, (c = nil; c)].last.nope8
      c = nil; [1].each { (c = nil; c).nope8 }
      c = nil; r = c; [(q = 1), (r = c; r)].last.nope8
      c = nil; r = c; id(fill, (r = c; r).nope8)
      c = nil; [fill, (c = nil; c)].last.nope
      c = 5; (c = nil; c).nope8
      c = 5; d = [(d = 1), (c = nil; c)].last; d.nope8
      c = 5; [(c = nil; c)].last.nope8
      c = 5; [1, (c = nil; c)].last.nope8
      c = 5; id((c = nil; c).nope8)
      c = 5; id(1, (c = nil; c).nope8)
      c = 5; "#{(c = nil; c).nope8}"
      c = 5; begin; c = nil; c; end.nope8
      c = 5; { a: (c = nil; c) }[:a].nope8
      c = 5; fill; (c = nil; c).nope8
      c = 5; [fill, (c = nil; c)].last.nope8
      c = 5; id(fill, (c = nil; c).nope8)
      c = 5; fill && (c = nil; c).nope8
      @o = 5; [fill, (@o = nil; @o)].last.nope8
      c = 5; [[fill], (d = nil; c = d; c)].last.nope8
      c = 5; (d = fill; c = nil; c).nope8
      c = 5; case fill when 1 then (c = nil; c).nope8 end
      c = 5; if yield then (c = nil; c).nope8 end
    PROGRAMS

    # Each raises, and no list in it is typed as `nil` or `false` where it may be stale.
    let(:raising_and_reported) { <<~PROGRAMS.lines(chomp: true) }
      [(b = 1; 2), (def zz(y) = (y = 5; y))].first.nope8
      c = nil; [(d = 1), (e = 2; c)].last.nope8
    PROGRAMS

    # Known limits, on programs that run: a stale type of another class, and a write through a name the list does not
    # show; and a list in a lambda.
    let(:known_limits) do
      {
        "c = 1; (c = 'a'; c).upcase" => "undefined method `upcase' for 1",
        "l = []; (push(l); l.first) + 1" => "undefined method `+' for nil",
        "c = nil; x = -> { (c = 5; c) }.(); x.nil? ? x.foo : 1" => "undefined method `foo' for nil"
      }
    end

    # An unknown in place of the type would report each of these.
    let(:guarded) { <<~PROGRAMS.lines(chomp: true) }
      c = ARGV.join; x = id((c = c.strip; c)); k = 1 if x; k + 1
      @a = 1; x = id((fill; @a)); x.nil? ? x.foo : 1
      { a: 5 }.fetch(:a) { (m = "boom"; raise m) } + 1
      @q = (ARGV.join if ARGV.size > 1); x = [(fill; @q)].first; x.is_a?(Integer) ? x.foo : 1
      @q = (ARGV.join if ARGV.size > 1); x = [(fill; @q)].first; case x when Symbol then x.foo else 1 end
      @q = (ARGV.join if ARGV.size > 1); x = id((fill; @q)); x.is_a?(Integer) ? x.foo : 1
      @q = (ARGV.join if ARGV.size > 1); x = id((fill; @q)); case x when Symbol then x.foo else 1 end
    PROGRAMS

    it "answers each program as recorded" do
      actual = answers.keys.to_h do |program|
        source = "#{HELPERS}S = Struct.new(:x)\ndef puts(*) = nil\ndef run\n#{program}\nend"
        [program, Class.new { class_eval(source) }.new.run]
      end
      expect(actual).to eq(answers)
    end

    it "reports nothing under a guard the kept type decides" do
      expect(rows_by_program(guarded)).to eq({})
    end

    it "reports what the known limits say" do
      expect(rows_by_program(known_limits.keys)).to eq(known_limits.transform_values { |message| [message] })
    end

    it "reports nothing on the program of the issue" do
      source = <<~'RUBY'
        def pick(s)
          s = "#{s}"
          v = nil
          if s =~ /(\d+)/
            1
          elsif (v = /(\w)/; v) =~ s
            puts "entered"
          end
        end
        pick("ab")
      RUBY
      expect(diagnostics(source).map(&:message)).to eq([])
    end

    it "reports nothing on a program that runs" do
      expect(rows_by_program(answers.keys + running)).to eq({})
    end

    it "keeps the reports on a type it does not doubt" do
      expect(rows_by_program(running_and_reported).keys).to match_array(running_and_reported)
      expect(rows_by_program(raising_and_reported).keys).to match_array(raising_and_reported)
    end

    it "gives up the reports on a list that was typed as `nil`" do
      expect(rows_by_program(raising_and_withheld)).to eq({})
    end
  end
end
