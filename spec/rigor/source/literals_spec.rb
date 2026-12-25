# frozen_string_literal: true

require "spec_helper"
require "rigor/source/literals"

RSpec.describe Rigor::Source::Literals do
  def call(source)
    Prism.parse(source).value.statements.body.first
  end

  describe ".symbol_or_string" do
    it "returns the Symbol named by a literal SymbolNode" do
      node = call("foo(:bar)").arguments.arguments.first
      expect(described_class.symbol_or_string(node)).to eq(:bar)
    end

    it "returns the Symbol named by a literal StringNode" do
      node = call('foo("bar")').arguments.arguments.first
      expect(described_class.symbol_or_string(node)).to eq(:bar)
    end

    it "returns nil for a non-literal node" do
      node = call("foo(bar)").arguments.arguments.first
      expect(described_class.symbol_or_string(node)).to be_nil
    end

    it "returns nil for nil" do
      expect(described_class.symbol_or_string(nil)).to be_nil
    end
  end

  describe ".symbol_or_string_name" do
    it "returns the String named by a literal SymbolNode" do
      node = call("foo(:bar)").arguments.arguments.first
      expect(described_class.symbol_or_string_name(node)).to eq("bar")
    end

    it "returns the String named by a literal StringNode" do
      node = call('foo("bar")').arguments.arguments.first
      expect(described_class.symbol_or_string_name(node)).to eq("bar")
    end

    it "returns nil for a non-literal node" do
      node = call("foo(bar)").arguments.arguments.first
      expect(described_class.symbol_or_string_name(node)).to be_nil
    end

    it "returns nil for nil" do
      expect(described_class.symbol_or_string_name(nil)).to be_nil
    end
  end

  describe ".symbol" do
    it "returns the Symbol named by a literal SymbolNode" do
      node = call("foo(:bar)").arguments.arguments.first
      expect(described_class.symbol(node)).to eq(:bar)
    end

    it "returns nil for a literal StringNode (SymbolNode only)" do
      node = call('foo("bar")').arguments.arguments.first
      expect(described_class.symbol(node)).to be_nil
    end

    it "returns nil for a non-literal node" do
      node = call("foo(bar)").arguments.arguments.first
      expect(described_class.symbol(node)).to be_nil
    end

    it "returns nil for nil" do
      expect(described_class.symbol(nil)).to be_nil
    end
  end

  describe ".symbol_name" do
    it "returns the String named by a literal SymbolNode" do
      node = call("foo(:bar)").arguments.arguments.first
      expect(described_class.symbol_name(node)).to eq("bar")
    end

    it "returns nil for a literal StringNode (SymbolNode only)" do
      node = call('foo("bar")').arguments.arguments.first
      expect(described_class.symbol_name(node)).to be_nil
    end

    it "returns nil for a non-literal node" do
      node = call("foo(bar)").arguments.arguments.first
      expect(described_class.symbol_name(node)).to be_nil
    end

    it "returns nil for nil" do
      expect(described_class.symbol_name(nil)).to be_nil
    end
  end

  describe ".symbol_named?" do
    it "returns true when a SymbolNode matches the given name" do
      node = call("foo(:bar)").arguments.arguments.first
      expect(described_class.symbol_named?(node, "bar")).to be true
    end

    it "returns false when a SymbolNode does not match" do
      node = call("foo(:bar)").arguments.arguments.first
      expect(described_class.symbol_named?(node, "baz")).to be false
    end

    it "returns false for a StringNode even if the value matches" do
      node = call('foo("bar")').arguments.arguments.first
      expect(described_class.symbol_named?(node, "bar")).to be false
    end

    it "returns false for a non-literal node" do
      node = call("foo(bar)").arguments.arguments.first
      expect(described_class.symbol_named?(node, "bar")).to be false
    end

    it "returns false for nil" do
      expect(described_class.symbol_named?(nil, "bar")).to be false
    end
  end

  describe ".symbol_arguments" do
    it "collects every literal Symbol/String argument in order" do
      node = call('foo(:a, "b", bar, :c)')
      expect(described_class.symbol_arguments(node)).to eq(%i[a b c])
    end

    it "returns [] when the call has no arguments" do
      expect(described_class.symbol_arguments(call("foo"))).to eq([])
    end

    it "returns [] for nil" do
      expect(described_class.symbol_arguments(nil)).to eq([])
    end
  end

  describe ".symbol_arg" do
    it "returns the literal at the given positional index" do
      node = call("foo(:a, :b)")
      expect(described_class.symbol_arg(node, 1)).to eq(:b)
    end

    it "returns nil when the index is out of range" do
      expect(described_class.symbol_arg(call("foo(:a)"), 5)).to be_nil
    end

    it "returns nil when the argument at the index is not a literal" do
      expect(described_class.symbol_arg(call("foo(bar)"), 0)).to be_nil
    end

    it "returns nil when the call has no arguments" do
      expect(described_class.symbol_arg(call("foo"), 0)).to be_nil
    end

    it "returns nil for nil" do
      expect(described_class.symbol_arg(nil, 0)).to be_nil
    end
  end

  describe "a name that is not UTF-8 text" do
    it "keeps the encoding of the file, as the call that spells the name does" do
      node = Prism.parse("# coding: iso-8859-1\ncaf\xE9(:caf\xE9)\n".b).value.statements.body.first

      expect(described_class.symbol_name(node.arguments.arguments.first)).to eq(node.name.to_s)
      expect(described_class.symbol_or_string_name(node.arguments.arguments.first)).to eq(node.name.to_s)
    end

    # Issue #4254 — Ruby makes a literal with a `\\u` escape UTF-8, whatever the file is.
    it "is UTF-8 when a `\\u` escape makes it so" do
      source = "# coding: iso-8859-1\nfoo(:\"pr\\u00E9nom\", \"pr\\u00E9nom\")\n".b
      call = Prism.parse(source).value.statements.body.first
      args = call.arguments.arguments

      expect(described_class.symbol_arguments(call)).to eq(%i[prénom prénom])
      expect(args.map { |arg| described_class.symbol_or_string_name(arg) }).to eq(%w[prénom prénom])
      expect(described_class.symbol_named?(args.first, "prénom")).to be(true)
      expect(Rigor::Source::SymbolName.of_literal(args.first)).to eq(:prénom)
    end

    it "reads as nil when its bytes are invalid" do
      call = Prism.parse("# coding: us-ascii\nfoo(:\"a\\xB1\", \"a\\xB1\")\n").value.statements.body.first
      args = call.arguments.arguments

      expect(args.map { |arg| described_class.symbol_or_string_name(arg) }).to eq([nil, nil])
      expect(described_class.symbol_name(args.first)).to be_nil
    end
  end
end
