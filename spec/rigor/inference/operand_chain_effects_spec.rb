# frozen_string_literal: true

require "spec_helper"

require "rigor/inference/operand_chain_effects"
require_relative "../../support/edge_matrix"

# Issue #3799 — a call that is another expression's operand drops the method-chain facts of its root as the statement
# form does. Every cell narrows the reader `o.r` with `is_a?`, runs one line that holds a call on `o` in operand
# position, reads the `%a{pure}` reader `o.q` (a proven read keeps a fact since #3807, so a missed write stays
# visible past it), and dumps `o.r`.
#
# All cells are one program, run once under CRuby (the witness: `dump_type` prints its line and the value it saw)
# and once under the engine. A cell pins the engine's answer, and that the answer admits the value Ruby saw
# (`EdgeMatrix.kind`, as the edge matrix judges a dump).
RSpec.describe Rigor::Inference::OperandChainEffects, type: :runner do
  declared = "Float | Integer | String | nil"

  # `{ cell => [the line between the guard and the read, the engine's answer for o.r after it] }`. A cell whose
  # line starts with `Integer:` narrows `o.r` to `Integer` from `4` instead of to `String` from `"a"`.
  cells = {
    # The setter runs as an argument, an element, a value, an interpolation or a receiver.
    "argument" => ["f(o.r = 2)", declared],
    "later_argument" => ["f(1, o.r = 2)", declared],
    "array" => ["[o.r = 2]", declared],
    "array_argument" => ["f([o.r = 2])", declared],
    "hash_value" => ["h = { k: (o.r = 2) }", declared],
    "keyword_argument" => ["f(k: (o.r = 2))", declared],
    "interpolation" => ['"#{o.r = 2}"', declared],
    "interpolation_value" => ['s = "#{o.r = 2}"', declared],
    "interpolation_argument" => ['f("#{o.r = 2}")', declared],
    "receiver" => ["(o.r = 2).to_s", declared],
    "block_pass" => ["f(&(o.r = nil))", declared],
    "safe_navigation" => ["f(o&.r = 2)", declared],
    # The setter runs on one branch: the join holds no fact.
    "and_right" => ["f(c && (o.r = 2))", declared],
    "ternary" => ["f(c ? (o.r = 2) : 0)", declared],
    "modifier_if" => ["f((o.r = 2 if c))", declared],
    "predicate" => ["f(1) if c && f(o.r = 2).nil?", declared],
    # A compound attribute write and an attribute target call the setter with no `CallNode`.
    "operator_write" => ["Integer: f(o.r /= 2.0)", declared],
    "or_write" => ["f(o.r ||= 2)", declared],
    "and_write" => ["f(o.r &&= 2)", declared],
    "attribute_targets" => ['f((o.r, o.s = 2, "b"))', declared],
    # Any other call on the root that is not a proven read.
    "send" => ["f(o.send(:r=, 2))", declared],
    "public_send" => ["f(o.public_send(:r=, 2))", declared],
    "mutator" => ["f(o.reset)", declared],
    "mutator_receiver" => ["f(o.reset.to_s)", declared],
    "mutator_interpolated" => ['s = "a#{o.reset}"', declared],
    "mutator_rescue_modifier" => ["x = (f(o.reset) rescue 0)", declared],
    # Guards: forms the statement evaluator already threaded, which must keep dropping.
    "statement" => ["o.r = 2", declared],
    "assigned" => ["x = (o.r = 2)", declared],
    "index_write" => ["f(o[1] = 2)", declared],
    "targets_with_local" => ["f((o.r, y = 2, 3))", declared],
    # A proven read in operand position, and a call on another root, drop nothing.
    "pure_read" => ["f(o.q, [o.q])", "String"],
    "other_root" => ["f(other.reset)", "String"]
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
      def and_edge: (Box o) -> void
      def or_edge: (Box o) -> void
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
      guard, start = line.start_with?("Integer: ") ? %w[Integer 4] : %w[String "a"]
      lines << "  def c_#{name}(o = Box.new(#{start}), c = true, other = Box.new(nil))"
      lines << "    return unless o.r.is_a?(#{guard})" << "    #{line.delete_prefix('Integer: ')}" << "    z = o.q"
      lines << "    dump_type(o.r)" << "  end" << ""
    end
    extras.each_line(chomp: true) { |line| lines << "  #{line}".rstrip }
    lines << "end" << "" << "cells = Cells.new"
    cells.each_key { |name| lines << "cells.c_#{name}" }
    lines << 'cells.value(Box.new("a"))' << 'cells.later(Box.new("a"))' << 'cells.nilable(Box.new("a"))'
    lines << "cells.nilable(nil)" << 'cells.and_edge(Box.new("a"))' << 'cells.or_edge(Box.new("a"))' << "puts #{EdgeMatrix::DONE.inspect}"
    # `{ method name without its c_ => the line of its dump_type }`.
    at = {}
    lines.each_with_index.reduce(nil) do |name, (line, index)|
      at[name] = index + 1 if line.include?("dump_type(")
      line[/\A  def (?:c_)?(\w+)/, 1] || name
    end
    { source: "#{lines.join("\n")}\n", at: at }
  end

  memo = {}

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

  describe "a call on a narrowed root in operand position" do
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

    it "types an operand after the write from the scope the write left" do
      expect(answers("later")).to eq([declared])
      expect(seen("later")).to eq(["2"])
    end

    it "holds no fact of a safe-navigation write's root on the path where the setter ran" do
      expect(answers("nilable")).to eq([declared])
      expect(seen("nilable")).to eq(%w[2 nil])
      expect(EdgeMatrix.kind(answers("nilable"), seen("nilable"))).to eq(:sound)
    end
  end

  describe "an attribute write in the right operand of `&&` / `||`" do
    it "holds no fact the left operand narrowed on the edge where the write ran" do
      expect(answers("and_edge")).to eq([declared])
      expect(seen("and_edge")).to eq(["2"])
      expect(answers("or_edge")).to eq([declared])
      expect(seen("or_edge")).to eq(["nil"])
    end
  end

  describe ".right_operand?" do
    def operand(source) = Prism.parse(source).value.statements.body.last

    it "is true for an attribute write on a stable root, and for an effect OperandEffects counts" do
      ["o = 0; (o.r = 2)", "o = 0; f(o.r += 1)", "o = 0; [o.r ||= 1]", "o = 0; o&.r = 1", "(@o.r, @o.s = 1, 2)",
       "f(x = 1)"].each { |source| expect(described_class.right_operand?(operand(source))).to be(true), source }
    end

    it "is false for a call that is not written as a write, and for a write on anything but a stable root" do
      ["o = 0; f(o.reset)", "o = 0; o.r.size > 1", "f.r = 2", "o = 0; f { o.r = 2 }"].each do |source|
        expect(described_class.right_operand?(operand(source))).to be(false), source
      end
    end
  end

  describe ".drops_chain_fact?" do
    def operand(source) = Prism.parse(source).value.statements.body.last

    let(:narrowed) do
      string = Rigor::Type::Combinator.nominal_of("String")
      Rigor::Scope.empty.with_local(:o, Rigor::Type::Combinator.untyped)
                  .with_local(:other, Rigor::Type::Combinator.untyped)
                  .with_method_chain_narrowing(:local, :o, :r, string)
    end

    it "is true for a call, a compound attribute write or an attribute target on a root that holds a fact" do
      ["o = 0; f(o.reset)", "o = 0; f(o.r += 1)", "o = 0; f(o.r ||= 1)", "o = 0; f(o.r &&= 1)",
       "o = 0; f((o.r, o.s = 1, 2))", "o = 0; f(c ? [o.reset] : 0)"].each do |source|
        expect(described_class.drops_chain_fact?(operand(source), narrowed)).to be(true), source
      end
    end

    it "is false for a call or a write on a root that holds no fact" do
      ["other = 0; f(other.reset)", "other = 0; f(other.r += 1)", "other = 0; f((other.r, other.s = 1, 2))",
       "o = 0; f(o, 1)"].each do |source|
        expect(described_class.drops_chain_fact?(operand(source), narrowed)).to be(false), source
      end
    end

    it "is false in a scope that holds no chain fact" do
      expect(described_class.drops_chain_fact?(operand("o = 0; f(o.reset)"), Rigor::Scope.empty)).to be(false)
    end

    it "does not look into a block, a lambda, a def or `defined?`" do
      ["o = 0; f([1].each { o.reset })", "o = 0; f(-> { o.reset })", "o = 0; f(defined?(o.reset))"].each do |source|
        expect(described_class.drops_chain_fact?(operand(source), narrowed)).to be(false), source
      end
    end

    it "answers for an effect OperandEffects counts whatever the scope holds" do
      expect(described_class.any?(operand("f(x = 1)"), Rigor::Scope.empty)).to be(true)
      expect(described_class.any?(operand("f(1)"), narrowed)).to be(false)
    end
  end
end
