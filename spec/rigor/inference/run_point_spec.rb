# frozen_string_literal: true

require "spec_helper"
require "prism"

# ADR-138 WD1 (#3779, slice R3) — the run-point predicate: whether running a node runs no method, only core or
# standard-library code, or code that may be the project's. R3 extracts it from GuardRebinding with no answer moved, so
# a node is `:foreign` exactly where `GuardRebinding.may_rebind?` counted foreign code.
RSpec.describe Rigor::Inference::RunPoint do
  let(:string_t) { Rigor::Type::Combinator.nominal_of("String") }
  let(:scope) do
    Rigor::Scope.empty(environment: Rigor::Environment.default)
                .with_local(:s, string_t).with_local(:list, Rigor::Type::Combinator.nominal_of("Array"))
                .with_local(:n, Rigor::Type::Combinator.nominal_of("Integer"))
  end

  def node(source) = Prism.parse(source, scopes: [%i[s list n]]).value.statements.body.last

  def level(source) = described_class.level(node(source), scope)

  describe ".level" do
    it "answers :none where no method runs" do
      ["1", "s", "x = 1", ":sym", "nil", "def m = helper", "-> { helper }", "[1, s]", "if s then 1 end"]
        .each { |source| expect(level(source)).to eq(:none), source }
    end

    it "answers :core where only core or standard-library methods run" do
      ["s.strip", "puts s", "File.read(s)", "list.each { puts 1 }", "n += 1", "x = s.length", "[s.strip]",
       "[s].each { |x| x.strip }"]
        .each { |source| expect(level(source)).to eq(:core), source }
    end

    it "answers :foreign where project, gem or unresolved code may run" do
      ["helper", "s.send(:strip)", "list.each(&blk)", "list.each { helper }", "yield", "super", "[helper]",
       "proc { }.call", "list.each { yield }", "x = helper",
       "puts(helper)"].each do |source|
        expect(level(source)).to eq(:foreign),
                                 source
      end
    end

    # A compound write's implicit call decides by the operand's type: `n += 1` calls `Integer#+`, `o += 1` an
    # unresolved `+`.
    it "reads an implicit call by its operand's type" do
      untyped = scope.with_local(:o, Rigor::Type::Combinator.untyped)
      compound = Prism.parse("o += 1", scopes: [%i[o]]).value.statements.body.last
      expect(described_class.level(compound, untyped)).to eq(:foreign)
    end

    it "answers :none for anything but a Prism node" do
      expect(described_class.level(nil, scope)).to eq(:none)
    end

    # Each node is visited once: a call's literal block is reached as one of its children, so a nested block chain
    # costs its size.
    it "visits each node of a nested block chain at most once" do
      depth = 12
      tree = node("#{'list.each { ' * depth}puts 1#{' }' * depth}")
      visited = []
      allow(described_class).to receive(:scan).and_wrap_original do |original, current, *rest|
        visited << current if current
        original.call(current, *rest)
      end

      expect(described_class.level(tree, scope)).to eq(:core)
      expect(visited.tally.values.uniq).to eq([1])
    end
  end

  # The walk stops at the first `:foreign`: a later sibling is not read.
  it "visits nothing after the first foreign node" do
    tree = node("[yield, s.strip, n.succ]")
    visited = []
    allow(described_class).to receive(:scan).and_wrap_original do |original, current, *rest|
      visited << current if current
      original.call(current, *rest)
    end

    expect(described_class.level(tree, scope)).to eq(:foreign)
    expect(visited.grep(Prism::CallNode)).to eq([])
  end

  # The subscriber seam GuardRebinding reads: a node the subscriber counts ends the scan as `:foreign` does.
  describe ".scan with a subscriber" do
    it "stops at a node the subscriber counts, and at nothing else" do
      subscriber = Module.new do
        def self.rebinds?(node, _scope) = node.is_a?(Prism::GlobalVariableWriteNode)
      end
      expect(described_class.scan(node("$g = 1"), scope, subscriber)).to eq(:foreign)
      expect(described_class.scan(node("$g = 1"), scope, nil)).to eq(:none)
      expect(described_class.scan(node("x = 1"), scope, subscriber)).to eq(:none)
    end
  end

  it "holds WD1's core value classes" do
    expect(described_class::CORE_VALUE_CLASSES).to eq(
      Set["Integer", "Float", "Rational", "Complex", "String", "Symbol", "Regexp", "NilClass", "TrueClass",
          "FalseClass", "Array", "Hash", "Set", "Range"]
    )
  end
end
