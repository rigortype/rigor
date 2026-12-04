# frozen_string_literal: true

require "spec_helper"
require "rigor/language_server"
require "rigor/protection/discovery_seed"

# Issue #3563 (#143 S3) — what the cursor is on, read from the Prism tree alone, and the lexical place a constant
# is read in.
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

    it "reads no self call where a block, a lambda or a class body stands between the def and the call" do
      sources = ["def run = [1].each { greet }\n", "def run = -> { greet }\n", "def run = Class.new { greet }\n",
                 "class C\n  greet\nend\n", "greet\n", "def run\n  class << self\n    greet\n  end\nend\n"]

      expect(sources.map { |source| target(source, "greet") }).to all(be_nil)
    end

    it "reads no self call from a call with a receiver, a safe navigation or a symbol" do
      sources = ["def run = self.greet\n", "def run = other.greet\n", "def run = other&.greet\n",
                 "def run = method(:greet)\n", "def run = super\n"]

      expect(sources.map { |source| target(source, source.include?("super") ? "super" : "greet") }).to all(be_nil)
    end

    it "reads the name of a call that takes a block as a call outside the block" do
      expect(target("def run = each_item { 1 }\n", "each_item")).to be_a(described_class::SelfCall)
    end
  end

  describe "the lexical place of a constant" do
    def lexical(source, needle = "X", nth: 0) = target(source, needle, nth: nth).lexical

    it "pushes one nesting entry per class or module keyword whose body holds the read" do
      source = "module A\n  class B::C\n    X\n  end\nend\n"

      expect(lexical(source).to_h).to eq(nesting: ["A::B::C", "A"], side: :singleton)
    end

    it "reads a header's own path and superclass outside the body the header opens" do
      source = "module A\n  class B < X\n  end\nend\n"

      expect(lexical(source).nesting).to eq(["A"])
    end

    it "keeps the enclosing entries under a rooted header" do
      expect(lexical("module A\n  class ::R\n    X\n  end\nend\n").nesting).to eq(%w[R A])
    end

    it "reads self as an instance in a def, and as the class object in a class body, a def self and a class << self" do
      sides = {
        "class C\n  def m = X\nend\n" => :instance,
        "class C\n  X\nend\n" => :singleton,
        "class C\n  def self.m = X\nend\n" => :singleton,
        "class C\n  class << self\n    def m = X\n  end\nend\n" => :singleton,
        "class C\n  def self.m\n    def n = X\n  end\nend\n" => :instance,
        "class C\n  def m = [1].map { X }\nend\n" => :instance
      }

      expect(sides.keys.to_h { |source| [source, lexical(source).side] }).to eq(sides)
    end

    it "answers no place below the singleton class or the singleton def of another object" do
      expect(lexical("class << OTHER\n  X\nend\n")).to be_nil
      expect(lexical("def obj.m = X\n")).to be_nil
      expect(lexical("class << OTHER\n  X\nend\n", "OTHER")).not_to be_nil
    end

    it "places a scope: the nesting recorded, and self as the innermost class" do
      placed = lexical("module A\n  class B\n    def m = X\n  end\nend\n").over(Rigor::Scope.empty)

      expect([placed.lexical_nesting, placed.self_type]).to eq([["A::B", "A"], Rigor::Type::Combinator.nominal_of("A::B")])
      top = lexical("X\n").over(Rigor::Scope.empty)
      expect([top.lexical_nesting, top.self_type]).to eq([[], nil])
    end
  end

  # The lane resolves a constant under the lexical place read here, over the seeded scope, and never types the
  # file. The typer resolves the same read under the scope it built by typing the file. Over every constant read of
  # the integration fixtures the two name the same class, and where they differ the lane names none.
  describe "agreement with the typed constant ladder over the integration fixtures" do
    let(:class_kinds) { %i[class project_class] }
    let(:fixtures) { Dir[File.expand_path("../../../integration/fixtures/**/*.rb", __dir__)] }

    def reads_of(path)
      parsed = Prism.parse(File.read(path), filepath: path)
      return [] unless parsed.errors.empty?

      base = Rigor::Scope.empty
      seeded = base.with_discovery(base.discovery.with(**Rigor::Protection::DiscoverySeed.discovery_tables([path])))
      index = Rigor::Inference::ScopeIndexer.index(parsed.value, default_scope: seeded)
      found = []
      Rigor::Source::NodeWalker.each(parsed.value) do |node|
        name = Rigor::Source::ConstantPath.qualified_name_or_nil(node)
        next if name.nil?

        location = node.is_a?(Prism::ConstantPathNode) ? node.name_loc : node.location
        read = described_class.at(parsed.value, location.start_offset)
        found << [node, name, read, seeded, index[node]] if read.is_a?(described_class::Constant) && read.lexical
      end
      found
    end

    it "names the class the typed ladder names, or none" do
      agreed = 0
      disagreed = []
      lost = []
      fixtures.each do |path|
        reads_of(path).each do |node, name, read, seeded, typed_scope|
          rooted = Rigor::Source::ConstantPath.rooted?(node)
          bindings = [read.lexical.over(seeded), typed_scope].map do |scope|
            binding = Rigor::Reflection.resolve_constant_binding(name, scope: scope, rooted: rooted)
            binding.name if binding && class_kinds.include?(binding.kind)
          end
          lane, typed = bindings
          next agreed += 1 if lane && lane == typed

          where = "#{File.basename(path)}:#{node.location.start_line} #{name}"
          disagreed << [where, lane, typed] if lane
          lost << where if lane.nil? && typed
        end
      end

      expect(disagreed).to eq([])
      # A namespace only a compact header names (`class P::Q::Qux`, with `P::Q` declared in another file): the
      # typed scope synthesises it, the single-file fold does not, and the lane names none.
      expect(lost).to eq(["relative_constant_reader.rb:8 P::Q", "relative_constant_reader.rb:13 Q"])
      expect(agreed).to be > 1500
    end
  end
end
