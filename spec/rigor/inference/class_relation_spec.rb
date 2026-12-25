# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #4239 — `ClassRelation.ordering` answers "apart" only by proof. Each `:unknown` below is a pair
# `Environment#class_ordering` calls `:disjoint`, which is why a reader that turns "apart" into a `bot` edge or a
# report asks here.
RSpec.describe Rigor::Inference::ClassRelation do
  def indexed_scope(source, rbs: nil)
    return index_with(source, Rigor::Environment.default) if rbs.nil?

    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "test.rbs"), rbs)
      index_with(source, Rigor::Environment.for_project(signature_paths: [dir]))
    end
  end

  def index_with(source, environment)
    base = Rigor::Scope.empty(environment: environment)
    Rigor::Inference::ScopeIndexer.index(Prism.parse(source).value, default_scope: base).values.first
  end

  def ordering(lhs, rhs, scope = Rigor::Scope.empty)
    described_class.ordering(lhs, rhs, scope: scope)
  end

  describe ".ordering" do
    it "answers :equal for one name, with or without the root marker" do
      expect(ordering("Integer", "::Integer")).to eq(:equal)
    end

    it "reads a positive edge from RBS in both directions" do
      expect(ordering("Integer", "Numeric")).to eq(:subclass)
      expect(ordering("Numeric", "Integer")).to eq(:superclass)
    end

    it "reads a module a class includes as above it" do
      # Ruby: `Integer <= Comparable` is true.
      expect(ordering("Integer", "Comparable")).to eq(:subclass)
      expect(ordering("Comparable", "Integer")).to eq(:superclass)
    end

    it "proves two core classes apart" do
      expect(ordering("Integer", "String")).to eq(:disjoint)
    end

    it "does not call a module apart from a class it has no edge with" do
      # Ruby: a class may include `Math`; `Environment#class_ordering` answers :disjoint.
      expect(ordering("Math", "Integer")).to eq(:unknown)
      expect(Rigor::Scope.empty.environment.class_ordering("Math", "Integer")).to eq(:disjoint)
    end

    it "does not call Random apart from Random::Base, whose superclass edge RBS omits" do
      # Ruby: `Random < Random::Base` is true.
      expect(ordering("Random", "Random::Base")).to eq(:unknown)
      expect(ordering("Random::Base", "Random")).to eq(:unknown)
      expect(Rigor::Scope.empty.environment.class_ordering("Random", "Random::Base")).to eq(:disjoint)
    end

    it "reads no edge past a class whose RBS ancestry Ruby contradicts" do
      # rbs: `Tempfile < File`. Ruby: `Tempfile <= File` is nil.
      scope = Rigor::Scope.empty(environment: Rigor::Environment.for_project(signature_paths: []))

      expect(scope.environment.class_ordering("Tempfile", "File")).to eq(:subclass)
      expect(ordering("Tempfile", "File", scope)).to eq(:unknown)
      expect(ordering("File", "Tempfile", scope)).to eq(:unknown)
      expect(ordering("Tempfile", "Integer", scope)).to eq(:unknown)
    end

    it "does not call two names of one object apart" do
      # Ruby: `Errno::EAGAIN.equal?(Errno::EWOULDBLOCK)` is true on Linux and macOS.
      expect(ordering("Errno::EAGAIN", "Errno::EWOULDBLOCK")).to eq(:unknown)
      expect(Rigor::Scope.empty.environment.class_ordering("Errno::EAGAIN", "Errno::EWOULDBLOCK")).to eq(:disjoint)
    end

    it "still proves an Errno class apart from a class outside Errno" do
      expect(ordering("Errno::EAGAIN", "Integer")).to eq(:disjoint)
    end

    context "with classes the project declares" do
      let(:scope) do
        indexed_scope(<<~RUBY)
          module Tag; end
          class Base < Numeric; include Tag; end
          class Leaf < Base; end
          class Other; end
        RUBY
      end

      it "reads the project's own superclass and mixin edges" do
        expect(ordering("Leaf", "Base", scope)).to eq(:subclass)
        expect(ordering("Base", "Leaf", scope)).to eq(:superclass)
        expect(ordering("Leaf", "Tag", scope)).to eq(:subclass)
      end

      it "joins the project's chain with the RBS chain of the ancestor it leaves the project through" do
        expect(ordering("Leaf", "Numeric", scope)).to eq(:subclass)
        expect(ordering("Leaf", "Comparable", scope)).to eq(:subclass)
        expect(ordering("Numeric", "Leaf", scope)).to eq(:superclass)
      end

      it "calls a project class apart from nothing" do
        expect(ordering("Other", "Leaf", scope)).to eq(:unknown)
        expect(ordering("Other", "String", scope)).to eq(:unknown)
        expect(ordering("Leaf", "String", scope)).to eq(:unknown)
      end
    end

    it "reads the superclass a project's source declares and its signature omits" do
      # Ruby: `P1 <= Numeric` is true. RBS alone (`class P1`) reads the two as unrelated.
      scope = indexed_scope("class P1 < Numeric; end", rbs: "class P1\nend\n")

      expect(ordering("Numeric", "P1", scope)).to eq(:superclass)
      expect(scope.environment.class_ordering("Numeric", "P1")).to eq(:disjoint)
    end

    it "reads neither edge when the source and the signature point opposite ways" do
      scope = indexed_scope("class Up < Down; end", rbs: "class Up\nend\nclass Down < Up\nend\n")

      expect(ordering("Up", "Down", scope)).to eq(:unknown)
      expect(ordering("Down", "Up", scope)).to eq(:unknown)
    end

    it "calls a class only a project signature declares apart from nothing" do
      scope = indexed_scope("", rbs: "class P1\nend\n")

      expect(ordering("P1", "Numeric", scope)).to eq(:unknown)
      expect(scope.environment.class_ordering("P1", "Numeric")).to eq(:disjoint)
    end

    it "answers :unknown without an RBS loader" do
      scope = Rigor::Scope.empty(environment: Rigor::Environment.new)

      expect(ordering("Integer", "String", scope)).to eq(:unknown)
    end
  end

  describe ".at_or_below?" do
    it "is true for the name itself and for a name below" do
      scope = Rigor::Scope.empty

      expect(described_class.at_or_below?("File", "File", scope: scope)).to be(true)
      expect(described_class.at_or_below?("File", "IO", scope: scope)).to be(true)
      expect(described_class.at_or_below?("IO", "File", scope: scope)).to be(false)
    end
  end

  # Every answer but `:unknown` is a claim about Ruby, so each is held to the host for a fixed list of core names.
  describe "against Ruby" do
    let(:names) do
      %w[BasicObject Object Numeric Integer Float Rational String Symbol Comparable Kernel Enumerable Math
         Module Class IO File Array Hash Range Exception StandardError ArgumentError IOError EOFError Random
         Random::Base Errno::EAGAIN Errno::EWOULDBLOCK Errno::ENOENT NilClass]
    end

    def host_agrees?(answer, lhs, rhs)
      left = Object.const_get(lhs)
      right = Object.const_get(rhs)
      case answer
      when :equal then lhs == rhs
      when :subclass then (left <= right) == true && !left.equal?(right)
      when :superclass then (right <= left) == true && !left.equal?(right)
      when :disjoint then left.is_a?(Class) && right.is_a?(Class) && (left <= right).nil? && (right <= left).nil?
      else true
      end
    end

    it "agrees with the host on every pair it answers" do
      scope = Rigor::Scope.empty
      answers = names.product(names).to_h { |lhs, rhs| [[lhs, rhs], described_class.ordering(lhs, rhs, scope: scope)] }

      expect(answers.reject { |(lhs, rhs), answer| host_agrees?(answer, lhs, rhs) }).to eq({})
      # Not vacuous: most pairs of core classes are answered.
      expect(answers.count { |_, answer| answer != :unknown }).to be > names.size * names.size / 2
    end
  end
end
