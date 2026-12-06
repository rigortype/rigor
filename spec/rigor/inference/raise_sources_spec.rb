# frozen_string_literal: true

require "spec_helper"
require "prism"

# ADR-139 slice E1 (#3789): the raise sources of a `begin` body — the scopes a rescue clause can be entered from —
# and the one reader that consumes them, the #2691 fact filter at a rescue clause's entry.
RSpec.describe "Rigor::Inference::RaiseSources" do
  let(:string_nominal) { Rigor::Type::Combinator.nominal_of("String") }

  # The scope the evaluator enters the last `probe = …` write with.
  def probe_scope(source)
    seen = nil
    on_enter = ->(node, s) { seen = s if node.is_a?(Prism::LocalVariableWriteNode) && node.name == :probe }
    Rigor::Inference::StatementEvaluator.new(scope: Rigor::Scope.empty, on_enter: on_enter, widen_clauses: true)
                                        .evaluate(Prism.parse(source).value)
    seen
  end

  # A method whose `o.r` holds an `is_a?(String)` chain fact at the `begin`, and whose rescue clause reads it.
  def local_rooted(body)
    probe_scope(<<~RUBY)
      def m(o, others, q)
        return unless o.r.is_a?(String)
        begin
      #{body.gsub(/^/, '    ')}
        rescue ArgumentError
          probe = o.r
        end
      end
    RUBY
  end

  # The same with the chain rooted at `@o`.
  def ivar_rooted(body)
    probe_scope(<<~RUBY)
      def m(q)
        return unless @o.r.is_a?(String)
        begin
      #{body.gsub(/^/, '    ')}
        rescue ArgumentError
          probe = @o.r
        end
      end
    RUBY
  end

  def local_fact(body) = local_rooted(body).method_chain_narrowing(:local, :o, :r)
  def ivar_fact(body) = ivar_rooted(body).method_chain_narrowing(:ivar, :@o, :r)

  # Characterisation: each row answers the same before and after E1. The FP rows are false-positive guards — the
  # fact must stay kept, since dropping it for a body that never touches the receiver is a possible report on a
  # correct program.
  describe "characterisation at a rescue clause's entry" do
    it "A: drops the fact a statement-level attribute write invalidated" do
      expect(local_fact("o.r = 2\nInteger('x')")).to be_nil
    end

    it "G1 (FP guard): keeps the fact past a block that does not touch the receiver" do
      expect(local_fact("[1].each { |i| Integer('x') }")).to eq(string_nominal)
    end

    it "G2 (FP guard): keeps the fact past an unknown receiver's block that does not touch it" do
      expect(local_fact("q.walk { |i| Integer('x') }")).to eq(string_nominal)
    end

    it "G3 (FP guard): keeps the fact when a block parameter shadows the receiver's name" do
      expect(local_fact("others.each { |o| o.r = 2; Integer('x') }")).to eq(string_nominal)
    end

    it "G4 (FP guard): keeps the fact when a block writes another object's attribute" do
      expect(local_fact("[Box.new(1)].each { |b| b.r = 2; Integer('x') }")).to eq(string_nominal)
    end

    it "G5 (FP guard): keeps the fact past a nested `def` that writes the attribute" do
      expect(local_fact("def inner(o) = o.r = 2\nInteger('x')")).to eq(string_nominal)
    end

    it "G6 (FP guard): keeps the fact past a `->` literal that writes the attribute" do
      expect(local_fact("f = -> { o.r = 2 }\nInteger('x')")).to eq(string_nominal)
    end

    it "G7 (FP guard): keeps the fact past a stored block that writes the attribute" do
      expect(local_fact("f = lambda { o.r = 2 }\nInteger('x')")).to eq(string_nominal)
      expect(local_fact("Thread.new { o.r = 2 }\nInteger('x')")).to eq(string_nominal)
    end

    it "G8 (FP guard): keeps an `@o` fact past a `Class.new` body, which runs on another `self`" do
      expect(ivar_fact("k = Class.new do\n  def go = @o = nil\nend\nInteger('x')")).to eq(string_nominal)
    end

    it "G9 (FP guard): keeps an `@o` fact past an `instance_eval` block" do
      expect(ivar_fact("q.instance_eval { Integer('x') }")).to eq(string_nominal)
    end

    it "G10 (FP guard): keeps the fact past a re-narrowing in a condition" do
      expect(local_fact("x = o.r.is_a?(String) && o.r.empty? ? 1 : 2\nInteger('x')")).to eq(string_nominal)
    end

    it "G11 (FP guard): keeps the fact past blocks that only read the attribute" do
      expect(local_fact("[1].each { |i| puts(o.r.size) }\n[1, 2].map { |i| o.r + i.to_s }")).to eq(string_nominal)
    end

    # Master's own precision loss: the `&&` right operand re-narrows the fact to a new object, so the identity test
    # fails. E1 changes it in neither direction.
    it "P1: drops the fact past a re-narrowing in a modifier `if`'s `&&` operand" do
      expect(local_fact("puts(1) if o.r && o.r.size > 3\nInteger('x')")).to be_nil
    end
  end
end
