# frozen_string_literal: true

require "spec_helper"
require "rigor/language_server"

# Issue #3563 (#143 S3) — what the cursor is on, read from the Prism tree alone.
RSpec.describe Rigor::LanguageServer::DefinitionProvider::Target do
  def target(source, needle, nth: 0)
    offset = (0..nth).inject(-1) { |from, _| source.index(needle, from + 1) }
    described_class.at(Prism.parse(source).value, offset)
  end

  describe "the kind of target" do
    it "reads a constant reference with its name, its root marker and the range of the segment under the cursor" do
      source = "module A\n  X = B::C::D\n  Y = ::E\nend\n"

      expect(target(source, "C").to_h.slice(:name, :rooted,
                                            :origin)).to eq(name: "B::C", rooted: false, origin: [18, 19])
      expect(target(source, "D").to_h.slice(:name, :rooted)).to eq(name: "B::C::D", rooted: false)
      expect(target(source, "B").to_h.slice(:name, :rooted)).to eq(name: "B", rooted: false)
      expect(target(source, "E").to_h.slice(:name, :rooted)).to eq(name: "E", rooted: true)
    end

    it "counts a cursor right after a name as on it, and no cursor on `::`" do
      source = "x = Foo::Bar\n"

      expect(target(source, "::").name).to eq("Foo")
      expect(target(source, "Bar").name).to eq("Foo::Bar")
      expect(target("x = ::Foo\n", "::")).to be_nil
    end

    it "reads a header's last segment as the declaration, and its other segments and its superclass as references" do
      source = "class A::B < C\nend\nmodule M; end\n"

      expect(target(source, "B")).to eq(described_class::Declaration.new(range: [0, 18], header: true, origin: [9, 10]))
      expect(target(source, "M")).to be_a(described_class::Declaration)
      expect([target(source, "A"), target(source, "C")]).to all(be_a(described_class::Constant))
    end

    it "reads the name a constant write assigns as a declaration, in every write form" do
      forms = ["K = 1\n", "K ||= 1\n", "K &&= 1\n", "K += 1\n", "K, x = 1, 2\n", "A::K = 1\n", "A::K ||= 1\n",
               "A::K, x = 1, 2\n"]

      expect(forms.map { |source| target(source, "K") }).to all(have_attributes(header: false))
      expect(target("K = 1\n", "= 1")).to be_nil
      expect(target("A::K = 1\n", "A")).to be_a(described_class::Constant)
      expect(target("K = Other\n", "Other")).to be_a(described_class::Constant)
    end

    it "reads no constant from a path with a dynamic base" do
      expect(target("x = foo::Bar\n", "Bar")).to be_nil
    end

    it "reads a def's name, on a plain def, a singleton def and an operator" do
      source = "class C\n  def greet = 1\n  def self.build = 2\n  def ==(other) = true\nend\n"

      expect(target(source, "greet")).to eq(described_class::DefName.new(range: [10, 23], selection: [14, 19],
                                                                         origin: [14, 19]))
      expect([target(source, "build"), target(source, "==")]).to all(be_a(described_class::DefName))
      expect(target(source, "def")).to be_nil
    end

    it "reads an implicit-self call in a def, in its body, its parameter defaults and its argument lists" do
      source = "class C\n  def run(a = helper) = [greet, other(inner)]\nend\n"

      calls = %w[helper greet other inner].map { |name| target(source, name) }
      expect(calls).to all(be_a(described_class::SelfCall))
      expect(calls.map { |call| [call.node.name, call.def_range] }).to eq(
        %i[helper greet other inner].map { |name| [name, [10, 53]] }
      )
    end

    # #143 S4 — each is the typed lane's call.
    it "reads a call, no self call, where a block, a lambda or a class body stands between the def and the call" do
      sources = ["def run = [1].each { greet }\n", "def run = -> { greet }\n", "def run = Class.new { greet }\n",
                 "class C\n  greet\nend\n", "greet\n", "def run\n  class << self\n    greet\n  end\nend\n"]

      calls = sources.map { |source| target(source, "greet") }
      expect(calls).to all(be_a(described_class::Call))
      expect(calls.map { |call| call.node.name }).to all(eq(:greet))
    end

    it "reads a call with a receiver or a safe navigation as a call, and nothing from a symbol or super" do
      sources = ["def run = self.greet\n", "def run = other.greet\n", "def run = other&.greet\n"]

      expect(sources.map { |source| target(source, "greet") }).to all(be_a(described_class::Call))
      expect(target("def run = Foo.new\n", "new")).to be_a(described_class::Call).and have_attributes(origin: [14, 17])
      expect([target("def run = method(:greet)\n", "greet"), target("def run = super\n", "super")]).to all(be_nil)
    end

    it "reads the name of a call that takes a block as a call outside the block" do
      expect(target("def run = each_item { 1 }\n", "each_item")).to be_a(described_class::SelfCall)
    end
  end

  describe "a read whose self the tree does not name" do
    def foreign?(source, needle = "X") = target(source, needle).foreign_self

    it "marks a constant below the singleton class or the singleton def of another object" do
      expect(foreign?("class << OTHER\n  X\nend\n")).to be(true)
      expect(foreign?("def obj.m = X\n")).to be(true)
      expect(foreign?("class << OTHER\n  def m = [1].map { X }\nend\n")).to be(true)
    end

    it "marks no constant in a class << self, a def self, or the expression a class << or a def is opened on" do
      sources = ["class C\n  class << self\n    X\n  end\nend\n", "class C\n  def self.m = X\nend\n",
                 "class C\n  def m = X\nend\n", "class << X\nend\n", "def X.m = 1\n"]

      expect(sources.map { |source| foreign?(source) }).to all(be(false))
    end
  end
end
