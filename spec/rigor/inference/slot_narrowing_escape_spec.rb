# frozen_string_literal: true

require "open3"
require "rbconfig"
require "rigor/testing"
require "spec_helper"
require "stringio"

# Issues #4152 and #4144 — code the call site does not spell on the receiver may write a narrowed slot (`h[:k]` after
# `h[:k] ||= 0`). The slot keeps its type and takes a mark, and no condition on it is reported as constant
# (`docs/type-specification/control-flow-analysis.md`, "Targeted invalidation").
#
# Most examples build one method a statement: the slot is narrowed, the statement runs, and a label is printed when the
# slot no longer reads the narrowed value. The program then runs twice: under this Ruby, for the labels it prints (the
# witness), and through Rigor, for the labels whose condition it reports as constant.
RSpec.describe Rigor::Inference::SlotNarrowingEscape, type: :runner do
  def prelude = %(require "rigor/testing"\ninclude Rigor::Testing\n)

  # What the programs call. `wr` writes the slot of what it is handed and `log` writes nothing. The programs hand it
  # `h.itself` or `h || c`, which the callee floor does not follow: `wr(h)` floors `h` and leaves no slot to mark.
  def helpers
    <<~RUBY
      def wr(x) = x[:k] = 1
      def log(*, **) = nil
      def more = (@passes = @passes.to_i + 1) % 3 != 0
      def bump_for(_x) = @o[:a][:k] += 1
      def bump_global = $slot_o[:a][:k] += 1
      def first_key(named) = named.keys.first[:k] = 1
      def append(x) = x << "z"
      def write_in(**named) = named[:a][:k] = 1
      def put(x, value) = x[:n] = value
      def wr_hash(x) = (x[:k] = 1 if x.is_a?(Hash))
      def append_all(*list, **named) = (list + named.values).flatten.each { |e| e << "z" if e.is_a?(String) }
      class Box
        def kept = @kept
        def [](_key) = @kept
        def kept=(x)
          x[:k] = 1
          @kept = x
        end
        def []=(_key, x)
          self.kept = x
        end
      end
    RUBY
  end

  # One method a statement, each called with a block that appends to a String it is yielded.
  def programs(statements, setup: "h = {}", slot: "h[:k] ||= 0", check: "if h[:k] == 1")
    methods = statements.each_with_index.map do |statement, index|
      label = "m#{index}"
      body = [setup, slot, statement, %(puts "#{label}" #{check})].join("\n  ")
      "def #{label}(c = true)\n  #{body}\nend\n#{label} { |s| s << \"b\" if s.is_a?(String) }\n"
    end
    helpers + methods.join
  end

  def labels(statements) = statements.each_index.map { |index| "m#{index}" }

  # The lines `source` prints under this Ruby. The program runs on an object of its own, so its `def`s are that
  # object's and its `puts` is collected instead of written, as is what a class it defines writes.
  def printed(source)
    lines = []
    host = Object.new
    host.define_singleton_method(:puts) { |*values| lines.concat(values.map(&:to_s)) && nil }
    host.define_singleton_method(:p) { |*values| values.first }
    host.define_singleton_method(:dump_type) { |value| value }
    stdout = $stdout
    $stdout = StringIO.new
    host.instance_eval(source, "witness.rb", 1)
    lines + $stdout.string.lines(chomp: true)
  ensure
    $stdout = stdout
  end

  def diagnostics(source, sig = {})
    analyze(prelude + source, sig: sig).diagnostics
  end

  # The labels of the conditions Rigor reports as always truthy or always falsey: the `"label"` on the reported line.
  def folded(source)
    lines = source.lines
    diagnostics(source).filter_map do |diagnostic|
      next unless diagnostic.rule.to_s == "flow.always-truthy-condition"

      lines.fetch(diagnostic.line - prelude.lines.size - 1)[/"(\w+)"/, 1]
    end
  end

  def dumped_types(source)
    diagnostics(source).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  # Ruby prints every label, so each statement changed the slot, and Rigor reports none of the conditions.
  def expect_withheld(statements, **)
    source = programs(statements, **)
    expect(printed(source) & labels(statements)).to eq(labels(statements))
    expect(folded(source)).to be_empty
  end

  # Ruby prints no label, so no statement changed the slot, and Rigor still reports every condition.
  def expect_reported(statements, **)
    source = programs(statements, **)
    expect(printed(source) & labels(statements)).to be_empty
    expect(folded(source)).to eq(labels(statements))
  end

  # Ruby prints no label and Rigor reports nothing: a true report the mark costs.
  def expect_lost(statements, **)
    source = programs(statements, **)
    expect(printed(source) & labels(statements)).to be_empty
    expect(folded(source)).to be_empty
  end

  describe "a hand-off or write that mentions the receiver (#4152)" do
    it "withholds past a hand-off of an expression that evaluates to the receiver" do
      expect_withheld(
        ["wr(c ? h : {})", "wr((h))", "wr(h || {})", "wr(h.to_h)", "wr(h.itself)", "wr(_g = h)", "wr([h].first)",
         "wr({ v: h }[:v])", "wr([1].map { h }.first)", "first_key(h.itself => 1)"]
      )
    end

    it "withholds past a write on a call that answers its receiver" do
      expect_withheld(
        ["h.each { }[:k] = 1", "h.each_pair { }[:k] = 1", "h.each_key { }[:k] = 1", "h.rehash[:k] = 1",
         "h.to_h[:k] = 1", "h.fetch(:zz, h)[:k] = 1", "h.to_h.instance_eval { self[:k] = 1 }",
         "[h].first.instance_exec(1) { |x| self[:k] = x }"]
      )
    end

    it "withholds past a write through a `case` or a `begin` that selects the receiver" do
      expect_withheld(["(case 1 when 1 then h else {} end)[:k] = 1", "begin; h; end[:k] = 1"])
    end

    it "withholds past a compound write that stores the receiver, or writes through what holds it" do
      expect_withheld(["Box.new.kept ||= h", "Box.new[:x] ||= h", "a = [h]; a[0][:k] += 1"])
    end

    it "withholds past a write through a local the receiver was bound to" do
      expect_withheld(["g = h.rehash; g[:k] = 1", "g = [1].map { h }; g[0][:k] = 1", "g = Hash(x: h); g[:x][:k] = 1",
                       "g = (while true do break h end); g[:k] = 1", "1.times { g = h; g[:k] = 1 }"])
    end

    # A bare `super` hands on what each parameter holds now.
    it "withholds past a bare `super`, whose parameters may hold the receiver" do
      { "h[:k] = 1" => "h = {}", "h.first[:k] = 1" => "h = [{}]; r = h.first" }.each do |write, setup|
        receiver = setup.include?("r = ") ? "r" : "h"
        source = <<~RUBY
          class Parent
            def m(h) = #{write}
          end
          class Child < Parent
            def m(h)
              #{setup}
              #{receiver}[:k] ||= 0
              super
              puts "changed" if #{receiver}[:k] == 1
            end
          end
          Child.new.m({})
        RUBY
        expect(printed(source)).to eq(["changed"])
        expect(folded(source)).to be_empty
        expect(folded(source.sub("super\n", "\n"))).to eq(["changed"])
      end
    end
  end

  describe "a container the receiver came out of (#4144)" do
    it "withholds past a write through the container" do
      expect_withheld(
        ["o[:a][:k] += 1", "o[:a].store(:k, 1)", "o.dig(:a)[:k] = 1", "o.each_value { |v| v[:k] = 1 }"],
        setup: "o = { a: {} }\n  h = o[:a]"
      )
      expect_withheld(["o[:a][:k] += 1"], setup: "o = { a: {} }\n  h = o.fetch(:a)")
      expect_withheld(["o[:a][:k] += 1"], setup: "o = {}\n  h = (o[:a] ||= {})")
      expect_withheld(["list.each { |x| x[:k] = 1 }", "list.each { it[:k] = 1 }", "list.each { _1[:k] = 1 }"],
                      setup: "list = [{}]\n  h = list.first")
    end

    it "withholds past a write through what the receiver was bound from in any other form" do
      forms = ["c ? o[:a] : {}", "case c; in true then o[:a] end", "(o.fetch(:z) rescue o[:a])", "o.values.first",
               "{ b: 1 }.fetch(:z) { o[:a] }"]
      forms.each { |form| expect_withheld(["o[:a][:k] = 1"], setup: "o = { a: {} }\n  h = (#{form})") }
      expect_withheld(["o[:a][:k] = 1"], setup: "o = { a: {} }\n  q = o.dup\n  h = q[:a]")
      expect_withheld(["o[:b][:k] = 1"], setup: "o = { a: {}, b: {} }\n  _a, h = o.values")
      expect_withheld(["o[:a][:k] = 1"], setup: "o = { a: {} }\n  o => { a: h }")
      expect_withheld(["o[:a][:k] = 1"], setup: "o = { a: {} }\n  case o\n  in { a: h } then nil\n  end")
      expect_withheld(["o[:a][:k] = 1"], setup: "o = {}\n  h = {}\n  o[:a] = h")
      expect_withheld(["o[0][:k] = 1"], setup: "o = []\n  h = {}\n  o << h")
    end

    # `i` went into the container and `g` came out of it. Neither is written to or read from by a line that names `h`.
    it "withholds past a write through another name the container was given or gave" do
      ["o = { a: 1 }.merge(a: i)\n  h = o[:a]", "o = {}\n  o[:a] ||= i\n  h = o[:a]",
       "o = { a: {} }\n  [1].each { o.store(:a, i) }\n  h = o[:a]",
       "o = { a: {} }\n  [1].each { o[:a] = i }\n  h = o[:a]",
       "o = []\n  [1].each { o << i }\n  h = o.first"].each do |setup|
        expect_withheld(["i[:k] = 1"], setup: "i = {}\n  #{setup}")
      end
      ["o.each { |x| g = x }", "o.each { g = it }", "o.each { g = _1 }", "for g in o do end"].each do |out|
        expect_withheld(["g[:k] = 1"], setup: "o = [{}]\n  g = {}\n  #{out}\n  h = o.first")
      end
    end

    # A call that names no holder reaches the object through the variable of the body it is tied to.
    it "withholds past a call that may run code of `self` once an instance variable or a global holds the object" do
      expect_withheld(["@o[:a][:k] += 1", "bump_for(c)"], setup: "@o = {}\n  h = (@o[:a] ||= {})")
      expect_withheld(["bump_for(c)"], setup: "@o = {}\n  g = (@o[:a] ||= {})\n  h = g")
      expect_withheld(["$slot_o[:a][:k] += 1", "bump_global"], setup: "$slot_o = {}\n  h = ($slot_o[:a] ||= {})")
    end

    it "withholds on an instance-variable receiver past a write through what it was bound from" do
      check = "if @h[:k] == 1"
      expect_withheld(["o[:a][:k] = 1"], setup: "o = {}\n  @h = (o[:a] ||= {})", slot: "@h[:k] ||= 0", check: check)
      expect_withheld(["@g[:k] = 1"], setup: "@h = {}\n  @g = @h", slot: "@h[:k] ||= 0", check: check)
    end
  end

  # The value after each is the plain one, and a true report on it stands.
  it "reports again once the variable is written a plain value, in a statement of its own and in an endless loop" do
    setup = "h = {}\n  h[:k] ||= 0\n  wr(c ? h : {})\n  v = h[:k]"
    expect_reported(["v = 0", "while true do v = 0; break end"], setup: setup, slot: "", check: "if v == 1")
    expect_withheld(["while true do break if c; v = 0 end", "v = 0 unless c"],
                    setup: setup, slot: "", check: "if v == 1")
  end

  it "withholds past a `break` whose arm left a stale value that a plain write after it replaces" do
    body = "do v = h[:k]; wr(h.itself); break unless more; v = 2 end"
    ["while true #{body}", "until false #{body}", "while c #{body}"].each do |loop_source|
      expect_withheld([loop_source], setup: "h = {}\n  v = 0", check: "if v == 1")
      expect_withheld([loop_source], check: "if v == 1")
      expect_withheld([loop_source.gsub("v = ", "@v = ")], setup: "h = {}\n  @v = 0", check: "if @v == 1")
    end
  end

  # The operands run in order, and one of them writes the slot a later one reads.
  it "withholds on a condition that writes the slot before it reads it, and reports one that reads it first" do
    ["if wr(h.itself) && h[:k] == 1", "if (x = wr(h.itself)) && h[:k] == x", "if (wr(h.itself); h[:k] == 1)",
     "if log((h), h.store(:z, 1), wr(h.itself)) || h[:k] == 1", "unless wr(h.itself) && h[:k] == 0",
     "if !(wr(h.itself) && h[:k] == 0)", "if (c ? (wr(h.itself); h[:k] == 1) : false)",
     "if wr(h.itself) && (v = h[:k]) && v == 1",
     "if (begin; wr(h.itself); h[:k] == 1; end)"].each { |check| expect_withheld([""], check: check) }
    expect_withheld([""], setup: "o = { a: {} }\n  h = o[:a]", check: "if (o[:a][:k] = 1) && h[:k] == 1")
    expect_withheld(["puts(wr(h.itself) && h[:k] == 1 ? 'm0' : 'no')"], check: "if false")
    expect_reported([""], check: "if h[:k] == 1 && wr(h.itself)")
    expect_reported([""], check: "if log(1) || h[:k] == 1")
  end

  # The body runs again from what the clause left, so a read at its top is one after the write below it.
  describe "a body that `retry` runs again" do
    # A program whose body reads before it writes and raises twice, with `raising` for the raise.
    def retried(read, write, clause = "nil", raising: "n += 1; raise 'x' if n < 4")
      helpers + <<~RUBY
        def again(c)
          h = {}
          h[:k] ||= 0
          n = v = w = 0
          begin
            puts "top" if #{read} == 1
            dump_type(h[:k])
            #{write}
            #{raising}
          rescue
            #{clause}
            retry
          end
          n
        end
        again(true)
      RUBY
    end

    it "withholds on the slot, and on a local bound from it in the body or in the clause" do
      [retried("h[:k]", "wr(h.itself)"), retried("h[:k]", "nil", "wr(h.itself)"),
       retried("h[:k]", "wr(h || c)", raising: "raise 'x' if more"),
       retried("v", "v = h[:k]; wr(h.itself)"), retried("v", "wr(h.itself)", "v = h[:k]"),
       retried("w", "w = v; v = h[:k]; wr(h.itself)"),
       retried("w", "w = v; v = h[:k]; wr(h || c)",
               raising: "raise 'x' if (@runs = @runs.to_i + 1) < 4")].each do |source|
        expect(printed(source)).to include("top")
        expect(folded(source)).to be_empty
        expect(dumped_types(source).uniq).to eq(["0"])
      end
    end

    it "still reports where nothing in it writes the slot" do
      source = retried("h[:k]", "log(1)")
      expect(printed(source)).to be_empty
      expect(folded(source)).to eq(["top"])
    end
  end

  it "withholds on a value of the slot changed in place" do
    expect_withheld(
      ["v = h[:k]; v.clear", "append(h[:k])", "append_all(*h)", "h.each { |_key, x| x << 'b' }", "h.dup[:k] << 'b'"],
      slot: 'h[:k] ||= +"a"', check: 'unless h[:k] == "a"'
    )
  end

  # A clause is entered from the code before the exception, and the code after it from either way.
  it "withholds in a `rescue` and an `ensure`, and past the `begin`" do
    source = helpers + <<~RUBY
      def rescued
        h = {}
        h[:k] ||= 0
        begin
          wr(h.itself)
          Integer("z")
        rescue ArgumentError
          puts "in_rescue" if h[:k] == 1
        ensure
          puts "in_ensure" if h[:k] == 1
        end
        puts "after" if h[:k] == 1
      end
      rescued
    RUBY
    expect(printed(source)).to eq(%w[in_rescue in_ensure after])
    expect(folded(source)).to be_empty
  end

  # A later pass reads what an earlier one wrote, so the mark is there before the body is read.
  describe "a loop or block body" do
    it "withholds on a local the body binds from the slot before it writes the slot" do
      bodies = ["2.times { y = h[:k]; wr(h.itself) }", "for _i in [1, 2] do y = h[:k]; wr(h.itself) end",
                "i = 0; while i < 2 do y = h[:k]; wr(h.itself); i += 1 end",
                "i = 0; until i > 1 do y = h[:k]; wr(h.itself); i += 1 end",
                "while more do y = h[:k]; wr(h.itself) end", "until !more do y = h[:k]; wr(h.itself) end",
                "2.times { [1].each { y = h[:k] }; wr(h.itself) }",
                "l = -> { y = h[:k]; wr(h.itself) }; l.call; l.call"]
      expect_withheld(bodies, setup: "h = {}\n  y = 0", check: "if y == 1")
    end

    it "still reports where the body writes nothing, before a write that follows it in one statement too" do
      source = helpers + <<~RUBY
        def before_the_body
          h = {}
          h[:k] ||= 0
          begin
            puts "before" if h[:k] == 1
            for x in [1] do log(x) end
            wr(h.itself)
          end
        end
        before_the_body
      RUBY
      expect(printed(source)).to be_empty
      expect(folded(source)).to eq(%w[before])
      expect_reported(["2.times { puts h[:k] }", "h.each { |key, x| p key, x }", "[1].each { |x| p x, h.size }"])
    end
  end

  # What the rule must not cost: nothing here mentions the object, or the call is proven to write nothing.
  it "still reports a constant condition past a reader, an output call and another object" do
    expect_reported(["", "h.size", "h.key?(:k)", "puts(h.size, h.keys.inspect)", "p h", "g = {}; log(g)",
                     "log(1)", "x = 5; wr({ v: x })", "o = { a: {} }; o[:a][:k] = 1"])
    expect_reported(["o.size", "puts o"], setup: "o = { a: {} }\n  h = o[:a]")
    expect_reported(["log(1)"], setup: "@name = 1\n  h = {}")
    expect_reported(["puts(x == h.size); log(x)"], setup: "h = {}\n  x = 1")
    expect_reported(["x = +'a'; x << 'b'"], setup: "@d = { a: 1 }\n  h = @d.dup")
    expect_reported(["if c then wr(h.itself); h = {}; h[:k] ||= 0 end"])
    expect_reported([""], slot: "h[:k] ||= [log({ v: h }), 0].last")
  end

  # The value of such a slot has no content to write, and neither a String built from the object nor a `**` copy is it.
  it "still reports past a hand-off of the slot's Integer, Symbol, `true`, `false` or `nil`, of a String or of `**h`" do
    { "0" => "if h[:k] == 1", ":a" => "if h[:k] == :b", "true" => "unless h[:k]",
      "(c ? 0 : 1)" => "if h[:k] == 2" }.each do |value, check|
      expect_reported(["log(h[:k])", "Integer(h[:k] ? 1 : 0)", "log(**h)", "[1].select { |r| r == h[:k] }"],
                      slot: "h[:k] ||= #{value}", check: check)
    end
    expect_reported(["log(h[:k])"], slot: "h[:k] ||= Time.now.to_s.size", check: "if h[:k] < 0")
    expect_reported(["log(\"n=\#{h[:k]}\")", "log(\"\#{h}\")", "s = \"\#{h}\"; s << 'x'"])
  end

  it "withholds where the slot, the copy or the String hands on more than that" do
    expect_withheld(["write_in(**o)"], setup: "o = { a: {} }\n  h = o[:a]")
    expect_withheld(["append_all(**h)", "append(h[:k])"], slot: 'h[:k] ||= +"a"', check: 'unless h[:k] == "a"')
    expect_withheld(["log(\"\#{wr(h.itself)}\")", "s = \"\#{g = h}\"; g[:k] = 1; log(s)"])
    # The slot read is itself one that holds the object by now, stored through another name.
    expect_withheld(["wr_hash(o[:n])"],
                    setup: "i = {}; o = {}; o.key?(i); o[:n] ||= 0; put((o), (i))\n  h = (c ? i : {})")
  end

  # The trigger is syntax. Each statement here is handed a copy, a count or a part, and the slot is not written.
  it "loses a true report where a copy or a part of the receiver is handed on" do
    expect_lost(["log(h.dup)", "log(h.keys)", "log(h.size)", "log({ v: h }.size)", "x = h[:k]; log(x)"])
    expect_lost(["log(o)"], setup: "o = { a: 1 }\n  h = o.dup")
    expect_lost(["log(1)"], setup: "@d = { a: 1 }\n  h = @d.dup")
  end

  # The mark reaches no reader that types the program, so it opens no arm the type closes. A floored slot opened both,
  # and each `y` here then read `Integer?`.
  it "changes no type, and adds no possible `nil`" do # rubocop:disable RSpec/ExampleLength
    source = helpers + <<~RUBY
      def bare(c)
        h = {}
        h[:k] ||= 0
        log(c ? h : {})
        y = nil
        y = 1 if h[:k]
        dump_type(h[:k])
        y.succ
      end
      def alternative(c)
        h = {}
        h[:k] ||= 0
        log(c ? h : {})
        v = h[:k]
        x = v || (c ? nil : 1)
        dump_type(x)
        x.succ
      end
      def folded_from
        o = { a: 1, b: 2 }
        h = o.inject({ a: 1 }) { |a, (_k, _v)| a }
        h[:k] ||= 0
        log(o)
        y = nil
        y = 1 if h[:k]
        y.succ
      end
      bare(true); alternative(true); folded_from
    RUBY
    expect(printed(source)).to be_empty
    expect(dumped_types(source)).to eq(%w[0 0])
    expect(diagnostics(source).reject { |diagnostic| diagnostic.message.start_with?("dump_type") }).to be_empty
  end

  # Known limits: the slot keeps the type it had, so a report other than a constant condition still reads the stale
  # one. Ruby runs each of these.
  describe "a report that follows from the stale type (known limit)" do
    def stale_methods(source)
      expect(printed(source)).to eq(["ran"])
      diagnostics(source).map { |diagnostic| [diagnostic.rule.to_s, diagnostic.message] }
    end

    it "stays for a method the stale class does not have" do
      expect(stale_methods(<<~RUBY)).to eq([["call.undefined-method", "undefined method `upcase' for 0"]])
        def str(x) = x[:k] = "s"
        def undefined(c)
          h = {}
          h[:k] ||= 0
          str(c ? h : {})
          h[:k].upcase
          puts "ran"
        end
        undefined(true)
      RUBY
    end

    it "stays where a test over the stale value typed the wrong arm" do
      expect(stale_methods(<<~RUBY)).to eq([["call.undefined-method", "undefined method `succ' for nil"]])
        def str(x) = x[:k] = "s"
        def wrong_arm(c)
          h = {}
          h[:k] ||= 0
          str(c ? h : {})
          y = nil
          y = 1 if h[:k] == "s"
          y.succ
          puts "ran"
        end
        wrong_arm(true)
      RUBY
    end

    # Not this rule's: a hand-off of the bare receiver floors the slot (#4094), which opens both arms.
    it "stays for the possible `nil` a floored slot opens" do
      expect(stale_methods(<<~RUBY).map(&:first)).to eq(["call.possible-nil-receiver"])
        def log(*) = nil
        def floored
          h = {}
          h[:k] ||= 0
          log(h)
          y = nil
          y = 1 if h[:k]
          y.succ
          puts "ran"
        end
        floored
      RUBY
    end
  end
end
