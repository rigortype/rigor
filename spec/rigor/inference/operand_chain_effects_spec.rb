# frozen_string_literal: true

require "spec_helper"

require "rigor/inference/operand_chain_effects"
require_relative "../../support/edge_matrix"

# Issue #3799 — an attribute write that is another expression's operand ends the method-chain fact of the attribute
# it writes, and no other. Every cell narrows the reader `o.r` with `is_a?`, runs one line that holds a call on `o` in
# operand position, reads the `%a{pure}` reader `o.q` (a proven read keeps a fact since #3807, so a missed write stays
# visible past it), and dumps `o.r`.
#
# All cells are one program, run once under CRuby (the witness: `dump_type` prints its line and the value it saw)
# and once under the engine. A cell pins the engine's answer, and that the answer admits the value Ruby saw
# (`EdgeMatrix.kind`, as the edge matrix judges a dump).
RSpec.describe Rigor::Inference::OperandChainEffects, type: :runner do
  union = "Float | Integer | String | nil"

  # `{ cell => [the line between the guard and the read, the engine's answer for o.r after it] }`. A cell whose
  # line starts with `Integer:` narrows `o.r` to `Integer` from `4` instead of to `String` from `"a"`.
  cells = {
    # The setter runs as an argument, an element, a value, an interpolation or a receiver.
    "argument" => ["f(o.r = 2)", union],
    "later_argument" => ["f(1, o.r = 2)", union],
    "array" => ["[o.r = 2]", union],
    "array_argument" => ["f([o.r = 2])", union],
    "hash_value" => ["h = { k: (o.r = 2) }", union],
    "keyword_argument" => ["f(k: (o.r = 2))", union],
    "interpolation" => ["\"\#{o.r = 2}\"", union],
    "interpolation_value" => ["s = \"\#{o.r = 2}\"", union],
    "interpolation_argument" => ["f(\"\#{o.r = 2}\")", union],
    "receiver" => ["(o.r = 2).to_s", union],
    "block_pass" => ["f(&(o.r = nil))", union],
    "safe_navigation" => ["f(o&.r = 2)", union],
    # The setter runs on one branch: the join holds no fact.
    "and_right" => ["f(c && (o.r = 2))", union],
    "ternary" => ["f(c ? (o.r = 2) : 0)", union],
    "modifier_if" => ["f((o.r = 2 if c))", union],
    "predicate" => ["f(1) if c && f(o.r = 2).nil?", union],
    # A compound attribute write and an attribute target call the setter with no `CallNode`.
    "operator_write" => ["Integer: f(o.r /= 2.0)", union],
    # `||=` writes nothing on a fact that is never falsey: Ruby reads the value the guard established.
    "or_write" => ["f(o.r ||= 2)", "String"],
    "and_write" => ["f(o.r &&= 2)", union],
    "attribute_targets" => ['f((o.r, o.s = 2, "b"))', union],
    # A `send` of a literal writer name, and a write under a rescue modifier.
    "send" => ["f(o.send(:r=, 2))", union],
    "public_send" => ["f(o.public_send(:r=, 2))", union],
    "underscore_send" => ["f(o.__send__(:r=, 2))", union],
    "send_of_a_string" => ["f(o.send(\"r=\", 2))", union],
    "rescue_modifier" => ["x = (f(o.r = 2) rescue 0)", union],
    # Guards: forms the statement evaluator already threaded, which must keep dropping.
    "statement" => ["o.r = 2", union],
    "assigned" => ["x = (o.r = 2)", union],
    "index_write" => ["f(o[1] = 2)", union],
    # A write of a value the fact admits keeps the fact, not narrowed to the value: the answer before the write.
    "known_value" => ['f(o.r = "b")', "String"],
    "known_value_sent" => ['f(o.send(:r=, "b"))', "String"],
    "known_value_or_write" => ['f(o.r ||= "b")', "String"],
    "known_value_operator_write" => ['f(o.r += "b")', "String"],
    "targets_with_local" => ["f((o.r, y = 2, 3))", union],
    # Two writes of one attribute: the last one Ruby runs decides, unless it may not run.
    "two_writes" => ['f(o.r = 2, o.r = "b")', "String"],
    "two_writes_last_dropped" => ['f(o.r = "b", o.r = 2)', union],
    "two_writes_last_conditional" => ['f(o.r = 2, (o.r = "b" if c))', union],
    # A proven read in operand position, and a write through another root, drop nothing.
    "pure_read" => ["f(o.q, [o.q])", "String"],
    "other_root" => ["f(other.r = 2)", "String"],
    # A call that is not written as a write keeps the fact in operand position, proven or not: after a guard on one
    # reader, passing another reader of the same root and reading the guarded one again reports nothing.
    "unproven_read" => ["f(o.s, [o.s])", "String"],
    "send_of_a_reader" => ["f(o.send(:s))", "String"]
  }.freeze

  header = <<~RUBY
    require "rigor/testing"
    include Rigor::Testing

    class Box
      attr_accessor :r, :q, :s

      def initialize(r) = @r = r
      def reset = (@r = nil)

      def []=(_key, value)
        @r = value
      end
    end

    class Cells
      def f(*, **) = nil
  RUBY

  sig_text = <<~RBS
    class Box
      %a{pure} def r: () -> (String | Integer | Float | nil)
      def r=: (String | Integer | Float | nil) -> (String | Integer | Float | nil)
      %a{pure} def q: () -> String?
      attr_writer q: String?
      attr_accessor s: String?
      def initialize: (String | Integer | Float | nil) -> void
      def reset: () -> nil
      def []=: (Integer, Integer) -> Integer
    end
    class Cells
      def f: (*untyped, **untyped) ?{ (*untyped) -> untyped } -> nil
      def value: (Box o) -> void
      def later: (Box o) -> void
      def nilable: (Box? o) -> void
      def mutator: (Box o) -> void
      def and_edge: (Box o) -> void
      def or_edge: (Box o) -> void
      def send_edge: (Box o) -> void
      def block_edge: (Box o) -> void
      def other_edge: (Box o, Box other) -> void
      def earlier_edge: (Box o) -> void
      #{cells.keys.map { |name| "def c_#{name}: (Box o, ?boolish c, ?Box other) -> void" }.join("\n  ")}
    end
  RBS

  # The methods `value`, `later` and `nilable` dump twice or dump something other than `o.r`.
  extras = <<~RUBY
    def value(o)
      return unless o.r.is_a?(String)
      dump_type((o.r = 4))
    end

    def later(o)
      return unless o.r.is_a?(String)
      f(o.r = 2, dump_type(o.r))
    end

    def nilable(o)
      return unless o.nil? || o.r.is_a?(String)
      f(o&.r = 2)
      dump_type(o&.r)
    end

    def mutator(o)
      return unless o.r.is_a?(String)
      f(o.reset)
      dump_type(o.r)
    end

    def send_edge(o)
      return unless o.r.is_a?(String) && f(o.send(:r=, 2)).nil?
      dump_type(o.r)
    end

    def block_edge(o)
      return unless o.r.is_a?(String) && [1].each { o.r = 2 }
      dump_type(o.r)
    end

    def other_edge(o, other)
      return unless o.r.is_a?(String) && (other.r = 2)
      dump_type(o.r)
    end

    def earlier_edge(o)
      return unless (o.r = "b") && o.r.is_a?(String)
      dump_type(o.r)
    end

    def and_edge(o)
      return unless o.r.is_a?(String) && f(o.r = 2).nil?
      dump_type(o.r)
    end

    def or_edge(o)
      return if !o.r.is_a?(String) || (o.r &&= nil)
      dump_type(o.r)
    end
  RUBY

  program = begin
    lines = header.lines(chomp: true)
    cells.each do |name, (line, _)|
      guard, start = line.start_with?("Integer: ") ? %w[Integer 4] : ["String", '"a"']
      lines << "  def c_#{name}(o = Box.new(#{start}), c = true, other = Box.new(nil))"
      lines << "    return unless o.r.is_a?(#{guard})" << "    #{line.delete_prefix('Integer: ')}" << "    z = o.q"
      lines << "    dump_type(o.r)" << "  end" << ""
    end
    extras.each_line(chomp: true) { |line| lines << "  #{line}".rstrip }
    lines << "end" << "" << "cells = Cells.new"
    cells.each_key { |name| lines << "cells.c_#{name}" }
    lines << 'cells.value(Box.new("a"))' << 'cells.later(Box.new("a"))' << 'cells.nilable(Box.new("a"))'
    lines << "cells.nilable(nil)" << 'cells.mutator(Box.new("a"))' << 'cells.and_edge(Box.new("a"))'
    lines << 'cells.or_edge(Box.new("a"))' << 'cells.send_edge(Box.new("a"))' << 'cells.block_edge(Box.new("a"))'
    lines << 'cells.other_edge(Box.new("a"), Box.new(nil))' << 'cells.earlier_edge(Box.new("a"))' << "puts #{EdgeMatrix::DONE.inspect}"
    # `{ method name without its c_ => the line of its dump_type }`.
    at = {}
    lines.each_with_index.reduce(nil) do |name, (line, index)|
      at[name] = index + 1 if line.include?("dump_type(")
      line[/\A  def (?:c_)?(\w+)/, 1] || name
    end
    { source: "#{lines.join("\n")}\n", at: at }
  end

  # The shapes the attribute-only rule exists for: a guard on one reader, a line that passes or writes another
  # attribute of the same root, then the guarded reader again. `line` is that line.
  reuse = lambda do |line|
    <<~RUBY
      require "rigor/testing"
      include Rigor::Testing

      class Node; end

      class Sym < Node
        def name = "a"
      end

      class Pair
        attr_accessor :key, :value, :seen, :count, :memo

        def g(value) = value
      end

      class Reader
        def f(*) = nil

        def read(pair, other, xs)
          return unless other.key.is_a?(Sym)
          return unless pair.key.is_a?(Sym)

          #{line}
          dump_type(pair.key).name
        end
      end
    RUBY
  end

  reuse_sig = <<~RBS
    class Node
    end
    class Sym < Node
      def name: () -> String
    end
    class Pair
      attr_accessor key: Node
      attr_accessor value: Node
      attr_accessor seen: bool
      attr_accessor count: Integer
      attr_accessor memo: untyped
      def g: (untyped) -> untyped
    end
    class Reader
      def f: (*untyped) -> nil
      def read: (Pair pair, Pair other, Array[untyped] xs) -> String?
    end
  RBS

  memo = {}

  define_method(:reported) do |read|
    analyze(reuse.call(read), sig: { "reuse.rbs" => reuse_sig }).diagnostics.map(&:message)
  end

  define_method(:declared) { union }

  define_method(:engine) do
    memo[:engine] ||= EdgeMatrix.engine_answers(
      analyze(program[:source], sig: { "operand_chain_effects.rbs" => sig_text }).diagnostics
    )
  end

  define_method(:witness) do
    memo[:witness] ||= Dir.mktmpdir("rigor-operand-chain-") do |dir|
      File.write(File.join(dir, "fixture.rb"), program[:source])
      FileUtils.mkdir_p(File.join(dir, "stub", "rigor"))
      File.write(File.join(dir, "stub", "rigor", "testing.rb"), EdgeMatrix::WITNESS_TESTING)
      out, err, status = RubyRun.capture("-I", File.join(dir, "stub"), File.join(dir, "fixture.rb"))
      raise "the witness failed: #{err}" unless status.success? && out.lines.map(&:chomp).include?(EdgeMatrix::DONE)

      EdgeMatrix.seen_values(out)
    end
  end

  define_method(:answers) { |name| engine[program[:at].fetch(name)] }
  define_method(:seen) { |name| witness[program[:at].fetch(name)] }

  describe "a write through a narrowed root in operand position" do
    cells.each do |name, (line, answer)|
      it "answers #{answer} for o.r after `#{line}` (#{name}), which admits what Ruby read" do
        expect(answers(name)).to eq([answer])
        expect(seen(name)).not_to be_empty
        expect(EdgeMatrix.kind(answers(name), seen(name))).to eq(:sound)
      end
    end

    it "types the write itself as the value it assigns" do
      expect(answers("value")).to eq(["4"])
      expect(seen("value")).to eq(["4"])
    end

    # A known limit: the arguments are not threaded one by one, so an argument after the write is typed from the
    # scope the call started in.
    it "types a later argument of the same call from the scope before the write" do
      expect(answers("later")).to eq(["String"])
      expect(seen("later")).to eq(["2"])
    end

    it "keeps a guarded reader's fact, and reports nothing, past another reader passed as an argument" do
      expect(reported("f(pair.value)")).to eq(["dump_type: Sym"])
    end

    it "keeps a guarded reader's fact, and reports nothing, past a write of another attribute of the root" do
      ["f(pair.seen = true)", "xs << (pair.seen = true)", "(pair.memo ||= {})[:k] = 1", "\"\#{pair.count += 1}\"",
       "f(pair&.seen = true)", "f(pair.send(:seen=, true))", "f(pair.seen = true, pair.key.name)",
       "f((pair.seen, pair.count = true, 1))", "f(xs.empty? ? (pair.seen = true) : 0)",
       "return unless pair.key.is_a?(Sym) && (pair.seen = true)"].each do |line|
        expect(reported(line)).to eq(["dump_type: Sym"]), line
      end
    end

    # An untyped value (`xs[0]` of an `Array[untyped]`, as `params[:k]` is) is admitted as at any other boundary.
    it "keeps the fact of the attribute written, and reports nothing, where the fact admits the value" do
      ["f(pair.key = Sym.new)", "f(pair.send(:key=, Sym.new))", "f(pair.key ||= Sym.new)",
       "f(pair.key = xs[0])", "f(pair.send(:key=, xs[0]))", "f(pair.key ||= xs[0])"].each do |line|
        expect(reported(line)).to eq(["dump_type: Sym"]), line
      end
    end

    # `||=` writes only where the attribute is falsey, and a `Sym` fact never is, so Ruby reads the guarded value.
    it "keeps the fact past an `||=` on a fact that is never falsey, in each position, and reports nothing" do
      ["f(pair.key ||= Node.new)", "f(pair.key ||= nil)", "f(pair&.key ||= Node.new)", "[pair.key ||= Node.new]",
       "\"\#{pair.key ||= Node.new}\"", "(pair.key ||= Node.new) rescue nil",
       "return unless pair.key.is_a?(Sym) && (pair.key ||= Node.new)", "f(pair.key &&= Sym.new)"].each do |line|
        expect(reported(line)).to eq(["dump_type: Sym"]), line
      end
    end

    # Ruby runs the writes left to right; the last one decides when it always runs.
    it "weighs two writes of one attribute in the order Ruby runs them" do
      ["f(pair.key = Node.new, pair.key = Sym.new)", "f(pair.key = (pair.key = Node.new; Sym.new))",
       "f((pair.key, pair.seen = Node.new, true), pair.key = Sym.new)",
       "f(pair.key = Node.new, pair&.key = Sym.new)", "f((pair.key, pair.seen = (pair.key = Sym.new), true))",
       "f(pair.key = Node.new, ((pair.key = Sym.new) ? 1 : 2))",
       "f(pair.key = Node.new, (pair.key = Sym.new) && xs)",
       "f(pair.key = Node.new, (pair.key = Sym.new)&.name)"].each do |line|
        expect(reported(line)).to eq(["dump_type: Sym"]), line
      end
      ["f(pair.key = Sym.new, pair.key = Node.new)", "f(pair.key = Node.new, (pair.key = Sym.new if xs.empty?))",
       "f(pair.key = Node.new, pair.key ||= Sym.new)", "f(pair.key = Node.new, xs.empty? && (pair.key = Sym.new))",
       "f(pair.key = Node.new, ((pair.key = Sym.new) rescue nil))",
       "f(pair.key = Node.new, xs.first&.g(pair.key = Sym.new))",
       "f(pair.key = Node.new, pair.memo ||= (pair.key = Sym.new))",
       "f(pair.key = Node.new, (pair.key = Sym.new while xs.empty?))",
       "f(pair.key = Node.new, case xs.first when 1 then pair.key = Sym.new end)",
       "f(pair.key = Node.new, (for y in xs do pair.key = Sym.new end))",
       "f(pair.key = Node.new, begin; pair.key = Sym.new; rescue StandardError; end)"].each do |line|
        expect(reported(line)).to eq(["dump_type: Node"]), line
      end
    end

    # A multiple assignment's attribute targets store the slots of a literal list; a threaded call or literal (one
    # operand writes an index) weighs its operands together; a block that writes the attribute keeps the fact.
    it "keeps the fact past targets, threaded operands and blocks whose last write it admits" do
      ["f((pair.key, pair.value = Sym.new, Node.new))", "f((pair.key, = Sym.new))",
       "f((pair.key, pair.key = Node.new, Sym.new))", "f(pair.key = Node.new, xs[0] = 2, pair.key = Sym.new)",
       "[pair.key = Node.new, xs[0] = 2, pair.key = Sym.new]", "f(pair.key = Node.new, &(pair.key = Sym.new; nil))",
       "(pair.key = Node.new; pair).g(pair.key = Sym.new)", "f(pair.key = Node.new, xs.map { pair.key = Sym.new })",
       "f(pair.key = Node.new, xs[0] = 2, xs.map { pair.key = Sym.new })",
       "f(f(pair.key = Node.new, xs[0] = 2, pair.key = Sym.new))",
       "f(pair.key = (pair.key ||= Node.new))"].each do |line|
        expect(reported(line)).to eq(["dump_type: Sym"]), line
      end
      ["f((pair.key, pair.value = Node.new, Sym.new))", "f(pair.key = Sym.new, xs[0] = 2, pair.key = Node.new)",
       "[pair.key = Sym.new, xs[0] = 2, pair.key = Node.new]",
       "f(pair.key = Sym.new, &(pair.key = Node.new; nil))",
       "f(pair.key = (other.key; Node.new))"].each do |line|
        expect(reported(line)).to eq(["dump_type: Node"]), line
      end
    end

    it "drops the fact of the attribute written, in each of those positions" do
      ["f(pair.key = Node.new)", "xs << (pair.key = Node.new)", "\"\#{pair.key = Node.new}\"",
       "f(pair&.key = Node.new)", "f(pair.send(:key=, Node.new))", "f((pair.seen, pair.key = true, Node.new))",
       "return unless f(pair.key = Node.new).nil?"].each do |line|
        expect(reported(line)).to eq(["dump_type: Node"]), line
      end
    end

    it "keeps the facts of a root whose call takes a write through another root as its argument" do
      expect(reported("f(other.g(pair.seen = true))\ndump_type(other.key)")).to eq(["dump_type: Sym"] * 2)
    end

    # The known limit of counting only writes: Ruby reads nil here, and the statement form `o.reset` drops the fact.
    it "keeps the fact past a call that is not written as a write, mutator or not" do
      expect(answers("mutator")).to eq(["String"])
      expect(seen("mutator")).to eq(["nil"])
    end

    it "holds no fact of a safe-navigation write's root on the path where the setter ran" do
      expect(answers("nilable")).to eq([declared])
      expect(seen("nilable")).to eq(%w[2 nil])
      expect(EdgeMatrix.kind(answers("nilable"), seen("nilable"))).to eq(:sound)
    end
  end

  describe "an attribute write in the last operand of `&&` / `||`" do
    it "holds no fact the left operand narrowed on the edge where the write ran" do
      expect(answers("and_edge")).to eq([declared])
      expect(seen("and_edge")).to eq(["2"])
      expect(answers("or_edge")).to eq([declared])
      expect(seen("or_edge")).to eq(["nil"])
    end

    it "counts a send of a writer name" do
      expect(answers("send_edge")).to eq([declared])
      expect(seen("send_edge")).to eq(["2"])
    end

    it "keeps the fact past a write through another root, and past a guard that follows the write" do
      expect(answers("other_edge")).to eq(["String"])
      expect(seen("other_edge")).to eq(['"a"'])
      expect(answers("earlier_edge")).to eq(["String"])
      expect(seen("earlier_edge")).to eq(['"b"'])
    end

    # Stale as the statement form is (#2915): a block body is not looked into.
    it "does not look into a block" do
      expect(answers("block_edge")).to eq(["String"])
      expect(seen("block_edge")).to eq(["2"])
    end
  end

  describe ".after" do
    def operand(source) = Prism.parse(source).value.statements.body.last

    let(:string) { Rigor::Type::Combinator.nominal_of("String") }
    let(:integer) { Rigor::Type::Combinator.nominal_of("Integer") }
    let(:narrowed) do
      Rigor::Scope.empty.with_local(:o, Rigor::Type::Combinator.untyped)
                  .with_local(:other, Rigor::Type::Combinator.untyped)
                  .with_method_chain_narrowing(:local, :o, :r, string)
                  .with_method_chain_narrowing(:local, :o, :q, string)
    end

    def facts(scope) = scope.method_chain_narrowings.keys.map(&:method_name)

    it "drops the fact of the attribute written through the root, and keeps its sibling's" do
      ["o = 0; f(o.r = 1)", "o = 0; f(o&.r = 1)", "o = 0; f(o.r &&= 1)",
       "o = 0; f((o.r, o.s = 1, 2))", "o = 0; f(o.send(:r=, 1))", "o = 0; f(o.public_send('r=', 1))",
       "o = 0; f(o.__send__(:r=, 1))", "o = 0; f(c ? [o.r = 1] : 0)"].each do |source|
        expect(facts(described_class.after(operand(source), narrowed))).to eq([:q]), source
      end
    end

    it "returns the scope itself where nothing writes an attribute that holds a fact" do
      ["o = 0; f(o.reset)", "o = 0; f(o.r)", "o = 0; f(o.s = 1)", "o = 0; f(o[0] = 1)", "o = 0; f(o.send(:r))",
       "o = 0; f(o.send(:==, 1))", "o = 0; f(o.send(:[]=, 0, 1))", "o = 0; f(o.send(name, 1))", "o = 0; f(o.send)",
       "o = 0; f(o.send(\"r\#{x}=\", 1))", "o = 0; f(o.tap(:r=))", "other = 0; f(other.r = 1)", "f(g.r = 1)",
       "o = 0; f([1].each { o.r = 2 })", "o = 0; f(-> { o.r = 2 })", "o = 0; f(defined?(o.r = 2))"].each do |source|
        expect(described_class.after(operand(source), narrowed)).to equal(narrowed), source
      end
    end

    it "keeps the fact where it admits the value written, and drops it for any other value" do
      typed = ->(type) { narrowed.with_local(:v, type) }
      source = operand("o = 0; v = 0; f(o.r = v)")
      sent = operand("o = 0; v = 0; f(o.send(:r=, v))")
      [string, Rigor::Type::Combinator.constant_of("b")].each do |type|
        expect(facts(described_class.after(source, typed.call(type)))).to eq(%i[r q])
        expect(facts(described_class.after(sent, typed.call(type)))).to eq(%i[r q])
      end
      integer = Rigor::Type::Combinator.nominal_of("Integer")
      [integer, Rigor::Type::Combinator.union(string, integer)].each do |type|
        expect(facts(described_class.after(source, typed.call(type)))).to eq([:q]), type.describe
      end
    end

    it "keeps the fact where the value written is untyped, or has an untyped member" do
      untyped = Rigor::Type::Combinator.untyped
      [untyped, Rigor::Type::Combinator.union(Rigor::Type::Combinator.nominal_of("Integer"), untyped)].each do |type|
        scope = narrowed.with_local(:v, type)
        ["o = 0; v = 0; f(o.r = v)", "o = 0; v = 0; f(o.send(:r=, v))", "o = 0; v = 0; f(o.r ||= v)"].each do |source|
          expect(described_class.after(operand(source), scope)).to equal(scope), "#{source} #{type.describe}"
        end
      end
    end

    def kept_after(fact, source)
      string = Rigor::Type::Combinator.nominal_of("String")
      scope = Rigor::Scope.empty.with_local(:o, string).with_method_chain_narrowing(:local, :o, :r, fact)
      facts(described_class.after(operand(source), scope))
    end

    it "keeps the fact past `||=` where it is never falsey and `&&=` where it is never truthy, and weighs the rest" do
      nilable = Rigor::Type::Combinator.union(string, Rigor::Type::Combinator.constant_of(nil))
      none = Rigor::Type::Combinator.constant_of(nil)
      {
        [string, "o = 0; f(o.r ||= 1)"] => [:r], [nilable, "o = 0; f(o.r ||= 'b')"] => [:r],
        [nilable, "o = 0; f(o.r ||= 1)"] => [], [none, "o = 0; f(o.r &&= 1)"] => [:r],
        [nilable, "o = 0; f(o.r &&= 'b')"] => [:r], [nilable, "o = 0; f(o.r &&= 1)"] => [],
        # A partly falsey fact: the value an `||=` leaves is its truthy part or the value written, so after `o.r = 1`
        # the `nil` an `||=` writes is never stored, and the `1` that stays is not a `String?`.
        [nilable, "o = 0; f(o.r = 1, o.r ||= nil)"] => [], [nilable, "o = 0; f(o.r = 'a', o.r ||= 1)"] => [:r],
        [nilable, "o = 0; f(o.r = nil, o.r &&= 1)"] => [:r],
        # A value that reads the attribute is typed from the scope before the write: not weighed.
        [nilable, "o = 0; f(o.r &&= (o.r || 1))"] => [:r]
      }.each do |(fact, source), kept|
        expect(kept_after(fact, source)).to eq(kept), "#{source} #{fact.describe}"
      end
    end

    # Each write starts from the type the one before it left.
    it "weighs a write against the type the write before it left" do
      {
        "o = 0; f(o.r = 1, o.r ||= 'b')" => [], "o = 0; f(o.r = 1, o.r = 'b')" => [:r],
        "o = 0; f(o.r = 1, o.r += 'b')" => [], "o = 0; f(o.r = nil, o.r &&= 'b')" => [],
        "o = 0; f(o.r = nil, o.r ||= 'b')" => [:r], "o = 0; f(o.r = 'a', o.r &&= 1)" => [],
        "o = 0; f(o.r = 1, o.r = o.r.to_s)" => [:r], "o = 0; f(o.r = 1, o.r ||= nil)" => [],
        "o = 0; f((o.r, x = 1, 2), o.r ||= 'b')" => [], "o = 0; f((o.r, x = 1, 2), o.r += 'b')" => [],
        "o = 0; f((o.r, x = 1, 2), o.r &&= 'b')" => [:r], "o = 0; f((o.r, x = 1, 2), o.r = 'b')" => [:r],
        "o = 0; f((o.r, x = 1, 2), (o.r = 'b' if c))" => []
      }.each { |source, kept| expect(kept_after(string, source)).to eq(kept), source }
    end

    # A later write that may not run: in a loop, a `case` branch, an `unless`, or a `begin` with a `rescue`.
    it "joins a write that may not run with the type before it" do
      {
        "o = 0; f(o.r = 1, (o.r = 'b' while c))" => [], "o = 0; f(o.r = 1, (o.r = 'b' until c))" => [],
        "o = 0; f(o.r = 1, (for y in z do o.r = 'b' end))" => [],
        "o = 0; f(o.r = 1, case c when 1 then o.r = 'b' end)" => [],
        "o = 0; f(o.r = 1, case c\nin 1 then o.r = 'b'\nend)" => [],
        "o = 0; f(o.r = 1, (o.r = 'b' unless c))" => [],
        "o = 0; f(o.r = 1, begin; o.r = 'b'; rescue; end)" => [],
        "o = 0; f(o.r = 1, begin; o.r = 'b'; ensure; end)" => [:r],
        "o = 0; f(o.r = 1, (for y in (o.r = 'b'; z) do end))" => [:r]
      }.each { |source, kept| expect(kept_after(string, source)).to eq(kept), source }
    end

    it "joins a write in the value of every `||=` and `&&=` with the type before it" do
      ["h[0]", "x", "@x", "@@x", "$x", "X", "A::X", "o.s"].product(%w[||= &&=]).each do |target, operator|
        source = "o = 0; x = 0; f(o.r = 1, #{target} #{operator} (o.r = 'b'))"
        expect(kept_after(string, source)).to eq([]), source
      end
    end

    # A fixed slot of a literal list, or of one literal value Ruby wraps as a list, past the end of which Ruby stores
    # nil; a splat or nested target, or another right side, has no slot here and keeps the fact.
    it "types an attribute target's slot from a literal right side, and keeps the fact where it has none" do
      {
        "o = 0; f((o.r, o.s = 'b', 1))" => %i[r q], "o = 0; f((o.r, = 'b'))" => %i[r q],
        "o = 0; f((o.r, o.r = 1, 'b'))" => %i[r q], "o = 0; f((o.r, o.r = 'b', 1))" => [:q],
        "o = 0; f((o.r, o.s = 1, 'b'))" => [:q], "o = 0; f((o.s, o.r = 'b'))" => [:q], "o = 0; f((o.r, = 1))" => [:q],
        "o = 0; f((x, *y, o.r = 1, 'b'))" => %i[r q], "o = 0; f((x, *y, o.r = 1))" => [:q],
        "o = 0; f((x, *y, o.r = 1, 2, 'b'))" => %i[r q], "o = 0; v = 0; f((x, o.r = *v, 1))" => %i[r q],
        "o = 0; f((*o.r, x = 1, 2))" => %i[r q], "o = 0; v = 0; f((o.r, x = v))" => %i[r q],
        "o = 0; v = 0; f((o.r, x = *v, 1))" => %i[r q], "o = 0; f(((o.r, x), y = 1, 2))" => %i[r q],
        "o = 0; f((o.r, x = (o.r || 1), 2))" => %i[r q]
      }.each do |source, kept|
        expect(facts(described_class.after(operand(source), narrowed.with_local(:v, integer)))).to eq(kept), source
      end
    end

    # The engine kept the fact before; a value it cannot weigh exactly leaves it so.
    it "keeps the fact where the value written is not known, or reads the attribute itself" do
      ["o = 0; v = 0; f(o.send(:r=, v, v))", "o = 0; f(o.send(:r=))", "o = 0; f(o.r /= 1)",
       "o = 0; f(o.r = (o.r || 1))", "o = 0; f(o.r = 1, o.r = (o.r ||= 1))", "o = 0; f(o.r ||= o.r.size)",
       "o = 0; f(o.r = o.send(:r=, 1))"].each do |source|
        expect(facts(described_class.after(operand(source), narrowed.with_local(:v, integer)))).to eq(%i[r q]), source
      end
    end

    # A block, lambda or `def` body under the expression may run before it completes, and its writes are not weighed.
    it "keeps the fact where a body under the expression writes an attribute of the same name" do
      ["o = 0; f(o.r = 1, xs.map { o.r = 'b' })", "o = 0; f(o.r = 1, xs.map { other.r = 'b' })",
       "o = 0; f(o.r = 1, -> { o.send(:r=, 2) })", "o = 0; f(o.r = 1, xs.each { |x| x.r += 1 })"].each do |source|
        expect(facts(described_class.after(operand(source), narrowed))).to eq(%i[r q]), source
      end
      ["o = 0; f(o.r = 1, xs.map { o.s = 'b' })", "o = 0; f(o.r = 1, defined?(o.r = 'b'))"].each do |source|
        expect(facts(described_class.after(operand(source), narrowed))).to eq([:q]), source
      end
    end

    it "returns a scope that holds no chain fact as it is" do
      empty = Rigor::Scope.empty
      expect(described_class.after(operand("o = 0; f(o.r = 1)"), empty)).to equal(empty)
    end
  end

  describe ".edges" do
    def operand(source) = Prism.parse(source).value.statements.body.last

    let(:narrowed) do
      Rigor::Scope.empty.with_local(:o, Rigor::Type::Combinator.untyped)
                  .with_method_chain_narrowing(:local, :o, :r, Rigor::Type::Combinator.nominal_of("String"))
    end

    it "drops the fact from both edges for a write in the last operand of the chain" do
      ["o = 0; a && (o.r = 1)", "o = 0; a || f(o.r = 1)", "o = 0; a && (b || (o.r = 1))",
       "o = 0; a && (b; o.r = 1)"].each do |source|
        edges = described_class.edges(operand(source), [narrowed, narrowed])
        expect(edges.map { |scope| scope.method_chain_narrowings.size }).to eq([0, 0]), source
      end
    end

    it "returns the edges themselves for a write anywhere else, and for a condition that is not an `&&` / `||`" do
      scopes = [narrowed, narrowed]
      ["o = 0; (o.r = 1) && a", "o = 0; a && (o.r = 1) && b", "o = 0; a || (o.r = 1) && b",
       "o = 0; a && ((o.r = 1) && b)", "o = 0; (o.r = 1)", "o = 0; a && o.reset"].each do |source|
        expect(described_class.edges(operand(source), scopes)).to equal(scopes), source
      end
    end
  end
end
