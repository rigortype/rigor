# frozen_string_literal: true

require "spec_helper"
require "prism"

# Issue #4145 — `(c = 5; c)` written as an operand is worth its last statement, which reads what the earlier ones
# left. `ExpressionTyper` types that statement alone, from the scope the expression was entered from, so with `c` on
# `nil` the sum `(c = 5; c) + 1` reported `undefined method '+' for nil`. `ExpressionTyper::Sequences` withholds the
# value when that statement reads what an earlier one may have written, and evaluates no list.
RSpec.describe "the value of a statement list written as an expression", type: :runner do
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

  # The type of each list, by list, with `a` to `d` and `@a` holding 7 before it.
  def types_of(lists)
    rows = rows_by_program(lists.map { |list| "a = b = c = d = @a = 7; dump_type(#{list})" }, prefix: /\Adump/)
    lists.to_h do |list|
      [list, rows.fetch("a = b = c = d = @a = 7; dump_type(#{list})").first.delete_prefix("dump_type: ")]
    end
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

  # The lists whose value is not withheld.
  def given_away(lists) = types_of(lists).reject { |_, type| type == "Dynamic[top]" }

  describe "a last statement that reads what an earlier statement may have written" do
    it "is withheld for a local, by any form of write at any depth" do
      lists = [
        "(c = 5; c)", "(c += 1; c)", "(c ||= 1; c)", "(c &&= 1; c)", "(c, b = 1, 2; c)", "(for c in [1] do end; c)",
        "(begin; foo; rescue => c; end; c)", "([1] => [c]; c)", "(/(?<c>a)/ =~ 'a'; c)", "([1].each { c = 1 }; c)",
        "(c = 1 if foo; c)", "(c = 5; c > 3)", "(c = 5; foo { c })", "(c = 5; (b = 1; c))", "(b = 1; c = 5; 6; c)",
        "[1].map { (it << 1; it) }.first"
      ]
      expect(given_away(lists)).to eq({})
    end

    it "is withheld for a compound write of the local" do
      expect(given_away(["(c = 5; c += 1)", "(c = 5; c ||= 1)", "(c = 5; c &&= 1)"])).to eq({})
    end

    it "is withheld for a local an earlier statement writes through" do
      lists = [
        "(c[:k] = 1; c)", "(c[:k] ||= 1; c)", "(c[:k] &&= 1; c)", "(c[:k] += 1; c)", "(c[:k], b = 1, 2; c)",
        "(c.x = 1; c)", "(c.x ||= 1; c)", "(c.x &&= 1; c)", "(c.x += 1; c)", "(c.x, b = 1, 2; c)", "(c << 1; c)",
        "(c.first.push(1); c)", "((c) << 1; c)"
      ]
      expect(given_away(lists)).to eq({})
    end

    it "is withheld for another variable or a match reference, after a write of it or any call" do
      writes = { "@a" => "@a", "@@c" => "@@c", "$g" => "$g", "$~" => "$1", "$~ " => "$&" }.flat_map do |name, read|
        ["(#{name} = nil; #{read})"]
      end
      calls = ["foo", "yield", "super()", "super", "b.x ||= 1", "b.x &&= 1", "b.x += 1", "b[0] ||= 1", "b[0] &&= 1",
               "b[0] += 1", "b.x, d = 1, 2", "b[0], d = 1, 2"].map { |call| "(#{call}; @a)" }
      reads = ["@@c", "$g", "$1", "$&", "@a += 1", "@a ||= 1", "@a &&= 1"].map { |read| "(foo; #{read})" }
      expect(given_away(writes + calls + reads)).to eq({})
    end

    # A method body cannot assign a constant.
    it "is withheld for a constant" do
      forms = ["A = 'x'; A", "A ||= 'x'; A", "A &&= 'x'; A", "A += 'x'; A", "A, b = 1, 2; A", "O::A = 1; O::A",
               "O::A ||= 1; O::A", "O::A &&= 1; O::A", "O::A += 1; O::A", "O::A, b = 1, 2; O::A", "A = 'x'; A ||= 1",
               "A = 'x'; A &&= 1", "A = 'x'; A += 'y'"]
      messages = forms.map { |form| "module O; A = 7; end\nA = 7\ndump_type((#{form}))\n" }.flat_map do |source|
        diagnostics(source).map(&:message).grep(/\Adump_type/)
      end
      expect(messages).to eq(["dump_type: Dynamic[top]"] * forms.size)
    end

    it "is withheld in a `begin`, one list with its `else`, and in an interpolation" do
      types = {
        "begin; c = 5; c; end" => "Dynamic[top]",
        "begin; c = 5; rescue; 'z'; else; c; end" => '"z" | Dynamic[top]',
        "begin; rescue; 'z'; else; c = 5; c; end" => '"z" | Dynamic[top]',
        "begin; c = 5; c; rescue; 'z'; else; end" => '"z"?'
      }
      expect(types_of(types.keys)).to eq(types)
      interpolation = "s = 'x'\ndump_type(\"\#{s = ARGV.first; s}\")\n"
      expect(diagnostics(interpolation).map(&:message)).to include("dump_type: String")
    end
  end

  describe "any other last statement" do
    it "is typed alone, from the entry" do
      types = {
        "(b = 5; c)" => "7",
        "(c = 5; 6)" => "6",
        "(c = 5; b = 6)" => "6",
        "(c)" => "7",
        "(c = 5; defined?(c))" => "String?",
        "(foo; c)" => "7",
        "(b = 5; @a)" => "7",
        "(b = 5; c += 1)" => "8",
        "(b << 1; c)" => "7",
        "begin; Marshal.dump(c); true; rescue TypeError; false; end" => "bool",
        "\"\#{foo; 'x'}\"" => "literal-string",
        # Known limits: a local handed to a call, or written by a closure or an `eval`.
        "(foo(c); c)" => "7",
        "(eval('c = 1'); c)" => "7"
      }
      expect(types_of(types.keys)).to eq(types)
    end

    it "is an arm's answer whatever the arm wrote" do
      types = {
        "[case foo when 1 then c = 5; c else 2 end]" => "[2 | 7]",
        "[case foo; in 1 then c = 5; c else 2 end]" => "[2 | 7]",
        "[case foo when 1 then 2 else c = 5; c end]" => "[2 | 7]",
        "[begin; 1; rescue; c = 5; c; end]" => "[1 | 7]"
      }
      expect(types_of(types.keys)).to eq(types)
    end
  end

  # At depth 12 an evaluated list cost 4,096 evaluations.
  it "costs no more to type a nested list than the lists it is made of" do
    nested = ->(depth) { depth.zero? ? "1" : "(a = 1; b = [#{nested[depth - 1]}]; c)" }
    allocations = [4, 12].map do |depth|
      node = Prism.parse("[#{nested[depth]}]").value.statements.body.first
      scope = Rigor::Scope.empty
      scope.type_of(node)
      before = GC.stat(:total_allocated_objects)
      scope.type_of(node)
      GC.stat(:total_allocated_objects) - before
    end
    expect(allocations.last).to be <= 4 * allocations.first
  end

  describe "against Ruby" do
    # Each program and what Ruby 4.0 answers. The first four are the issue's. An evaluated list
    # reported 19 of the others: its literal outlived a later change, or it folded a defensive predicate.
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
      a = nil; h = [1]; [case h; in [Integer => a] then (h ? [(b = a; b)].first : 1); end].first + 1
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
      c = nil; d, e = (c = 5; [c, 1]); d + 1
    PROGRAMS

    # Each runs, and is reported with or without this module: for a constant condition, or for a write of an array's
    # element through another array.
    let(:running_and_reported) { <<~PROGRAMS.lines(chomp: true) }
      a = []; ([a, 1].first << 1; a.first) + 1
      @a = nil; case 1; in Integer if fill then (r = @a; r) + 1; end
      (x = nil; x = 1 if ok; x) + 1
      (c = nil; (c = 1) if ok; c) + 1
      (c = nil; c = 1 unless c; c) + 1
      x = (one > 0 ? 1 : (m = "boom"; raise m)); x + 1
      x = begin; m = one; m.positive? ? 1 : raise(m.to_s); end; x + 1
      c = nil; puts(1) if (c = 5; c) && c
    PROGRAMS

    # Each raises a NoMethodError or a TypeError in Ruby, and was reported from the entry's binding.
    let(:raising_and_withheld) { <<~'PROGRAMS'.lines(chomp: true) }
      c = 5; (c = nil; c).nope8
      c = 5; [(c = nil; c)].last.nope8
      c = 5; [1, (c = nil; c)].last.nope8
      c = 5; id((c = nil; c).nope8)
      c = 5; id(1, (c = nil; c).nope8)
      c = 5; "#{(c = nil; c).nope8}"
      c = 5; begin; c = nil; c; end.nope8
      c = 5; { a: (c = nil; c) }[:a].nope8
      c = 5; fill; (c = nil; c).nope8
      c = 5; d = [(d = 1), (c = nil; c)].last; d.nope8
      q = nil; [(q = 1), (q = nil; q)].last.nope8
      c = 5; [fill, (c = nil; c)].last.nope8
      c = nil; [fill, (c = nil; c)].last.nope8
      c = 5; id(fill, (c = nil; c).nope8)
      c = nil; [1].each { (c = nil; c).nope8 }
      c = 5; fill && (c = nil; c).nope8
      @o = 5; [fill, (@o = nil; @o)].last.nope8
      c = 5; [[fill], (d = nil; c = d; c)].last.nope8
      c = 5; (d = fill; c = nil; c).nope8
      c = nil; r = c; [(q = 1), (r = c; r)].last.nope8
      c = nil; r = c; id(fill, (r = c; r).nope8)
      c = 5; case fill when 1 then (c = nil; c).nope8 end
      c = nil; [fill, (c = nil; c)].last.nope
    PROGRAMS

    # Each raises. The last statement of the first reads nothing the list wrote; the others report another value.
    let(:raising_and_reported) { <<~PROGRAMS.lines(chomp: true) }
      c = nil; [(d = 1), (e = 2; c)].last.nope8
      id(fill, ((c = nil; c) ? 1 : 2)).nope
      c = 5; if fill then (c = nil; c).nope8 end
    PROGRAMS

    it "answers each program as recorded" do
      actual = answers.keys.to_h do |program|
        source = "#{HELPERS}S = Struct.new(:x)\ndef puts(*) = nil\ndef run\n#{program}\nend"
        [program, Class.new { class_eval(source) }.new.run]
      end
      expect(actual).to eq(answers)
    end

    it "reports nothing on a program that runs" do
      expect(rows_by_program(answers.keys + running)).to eq({})
    end

    it "keeps the reports that are not about the list" do
      expect(rows_by_program(running_and_reported).keys).to match_array(running_and_reported)
      expect(rows_by_program(raising_and_reported).keys).to match_array(raising_and_reported)
    end

    it "gives up the reports on a list that wrote what it reads" do
      expect(rows_by_program(raising_and_withheld)).to eq({})
    end
  end
end
