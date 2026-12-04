# frozen_string_literal: true

require "spec_helper"
require_relative "../../../support/definition_project"

# Issue #3563 (#143 S3) — `DefinitionSites`' reads for a position: what discovery filed the `def` or the declaration
# at a source range under.
RSpec.describe "Rigor::Reflection::DefinitionSites reads for a position" do
  let(:projects) { [] }

  after { projects.each(&:remove) }

  def project(files) = DefinitionProject.new(files).tap { |made| projects << made }

  # The byte range of the first node whose source starts with `head`.
  def range_of(project, head, name: "a.rb")
    found = nil
    Rigor::Source::NodeWalker.each(Prism.parse(File.read(project.path(name))).value) do |node|
      wrapper = node.is_a?(Prism::StatementsNode) || node.is_a?(Prism::ProgramNode)
      found ||= node if !wrapper && node.location.slice.start_with?(head)
    end
    [found.location.start_offset, found.location.end_offset]
  end

  def def_key(project, head) = project.sites.def_key(project.path("a.rb"), *range_of(project, head))&.to_h

  it "names the owner, the name and the side of a def of a class, of its class object and of a nested class" do
    made = project("module N\n  class C\n    def greet = 1\n    def self.build = 2\n    class << self\n      " \
                   "def make = 3\n    end\n  end\nend\n")

    expect(def_key(made, "def greet")).to eq(owner: "N::C", name: :greet, sides: [:instance])
    expect(def_key(made, "def self.build")).to eq(owner: "N::C", name: :build, sides: [:singleton])
    expect(def_key(made, "def make")).to eq(owner: "N::C", name: :make, sides: [:singleton])
  end

  it "names both sides for a def module_function covers, bare or by name" do
    made = project("module M\n  def plain = 0\n  def named = 1\n  module_function :named\n  module_function\n  " \
                   "def bare = 2\nend\n")

    expect(def_key(made, "def bare").fetch(:sides)).to eq(%i[instance singleton])
    expect(def_key(made, "def named").fetch(:sides)).to eq(%i[instance singleton])
    expect(def_key(made, "def plain").fetch(:sides)).to eq([:instance])
  end

  it "names the receiver of a class_eval block as the owner of a def written in it" do
    made = project("class C; end\nC.class_eval do\n  def greet = 1\nend\n")

    expect(def_key(made, "def greet")).to eq(owner: "C", name: :greet, sides: [:instance])
  end

  it "answers nil for a def discovery files under no owner or no side" do
    made = project("def top = 1\nclass C\n  [1].each { def blocked = 2 }\n  def outer\n    def inner = 3\n  end\n" \
                   "end\nx = Object.new\ndef x.single = 4\n")

    expect(["def top", "def blocked", "def inner", "def x.single"].map { |head| def_key(made, head) }).to all(be_nil)
    expect(def_key(made, "def outer")).not_to be_nil
  end

  it "answers nil for a range that is no def, and for a file whose bytes are not the ones the fold read" do
    made = project("class C\n  def greet = 1\nend\n")
    start, finish = range_of(made, "def greet")

    expect(made.sites.def_key(made.path("a.rb"), start + 1, finish)).to be_nil
    expect(made.sites.def_key(made.path("other.rb"), start, finish)).to be_nil
    File.write(made.path("a.rb"), "# moved\nclass C\n  def greet = 1\nend\n")
    expect(Rigor::Reflection::DefinitionSites.for_fold(made.fold).def_key(made.path("a.rb"), start, finish)).to be_nil
  end

  it "says whether the fold read a file as the source answers it" do
    made = project("class C; end\n")
    stale = Rigor::Reflection::DefinitionSites.for_fold(made.fold, source: ->(_path) { "class Other; end\n" })

    expect([made.sites.reads?(made.path("a.rb")), made.sites.reads?(made.path("none.rb"))]).to eq([true, false])
    expect(stale.reads?(made.path("a.rb"))).to be(false)
  end

  it "names the class a header or a class-creating constant write declares, under the fold's name" do
    made = project("module N\n  class C < Object\n  end\n  K = Class.new\n  LIMIT = 5\nend\n")
    name = ->(head) { made.sites.declared_name(made.path("a.rb"), *range_of(made, head)) }

    expect([name.call("class C"), name.call("module N"), name.call("K = ")]).to eq(["N::C", "N", "N::K"])
    expect([name.call("LIMIT = "), name.call("Object")]).to eq([nil, nil])
  end

  it "names a compact header the fold re-anchored by the name the fold keys it under" do
    made = project("class Outer; end\nmodule Wrap\n  class Outer::Leaf\n    def greet = 1\n  end\nend\n")
    leaf = made.sites.declared_name(made.path("a.rb"), *range_of(made, "class Outer::Leaf"))

    expect(made.fold.renames).to eq("Wrap::Outer::Leaf" => "Outer::Leaf")
    expect(leaf).to eq("Outer::Leaf")
    expect(def_key(made, "def greet").fetch(:owner)).to eq(leaf)
    expect(made.sites.header_sites(leaf).status).to eq(:whole)
  end

  describe "the lexical place of a position" do
    # The place of the first `X` of the source.
    def place(source, needle = "X")
      made = project(source)
      made.sites.lexical_place(made.path("a.rb"), source.index(needle))
    end

    it "holds one nesting entry per class or module keyword whose body holds the position" do
      expect(place("module A\n  class B::C\n    X\n  end\nend\n").to_h).to eq(nesting: ["A::B::C", "A"],
                                                                              side: :singleton)
    end

    it "reads a header's own path and superclass outside the body the header opens" do
      expect(place("module A\n  class B < X\n    def m = 1\n  end\nend\n").nesting).to eq(["A"])
    end

    it "keeps the enclosing entries under a rooted header, and pushes nothing for a block or a class <<" do
      expect(place("module A\n  class ::R\n    X\n  end\nend\n").nesting).to eq(%w[R A])
      expect(place("module A\n  class << self\n    [1].each { X }\n  end\nend\n").nesting).to eq(["A"])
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

      expect(sides.keys.to_h { |source| [source, place(source).side] }).to eq(sides)
    end

    it "answers the top level's place outside every class, and no place in a def on another object" do
      expect(place("X\n").to_h).to eq(nesting: [], side: :singleton)
      expect(place("def top = X\n").to_h).to eq(nesting: [], side: :instance)
      expect(place("class C\n  def obj.m = X\nend\n")).to be_nil
    end

    it "answers no place for a file the fold did not read" do
      made = project("class C; end\n")

      expect(made.sites.lexical_place(made.path("other.rb"), 0)).to be_nil
    end

    it "places a scope: the nesting recorded, and self as the innermost class" do
      placed = place("module A\n  class B\n    def m = X\n  end\nend\n").over(Rigor::Scope.empty)
      top = place("X\n").over(Rigor::Scope.empty)

      expect([placed.lexical_nesting, placed.self_type]).to eq([["A::B", "A"], Rigor::Type::Combinator.nominal_of("A::B")])
      expect([top.lexical_nesting, top.self_type]).to eq([[], nil])
    end
  end

  # The syntactic lane resolves a constant under the place read here, over the seeded scope, and never types the
  # file. The typer resolves the same read under the scope it built by typing the file. Over every constant read of
  # the integration fixtures the two name the same class, and where they differ the lane names none.
  describe "agreement with the typed constant ladder over the integration fixtures" do
    let(:class_kinds) { %i[class project_class] }
    let(:fixtures) { Dir[File.expand_path("../../../integration/fixtures/**/*.rb", __dir__)] }

    # `[node, name, the place's scope, the typed scope]` per constant read of one file, as a single-file project.
    def reads_of(path)
      parsed = Prism.parse(File.read(path), filepath: path)
      return [] unless parsed.errors.empty?

      bundles = Rigor::Protection::DiscoverySeed.bundles(paths: [path])
      fold = Rigor::Protection::DiscoverySeed.fold_for_buffer(paths: [path], bundles: bundles, buffer: nil)
      seeded = Rigor::Scope.empty.then { |base| base.with_discovery(base.discovery.with(**fold.tables)) }
      sites = Rigor::Reflection::DefinitionSites.for_fold(fold)
      index = Rigor::Inference::ScopeIndexer.index(parsed.value, default_scope: seeded)
      found = []
      Rigor::Source::NodeWalker.each(parsed.value) do |node|
        name = Rigor::Source::ConstantPath.qualified_name_or_nil(node)
        next if name.nil?

        location = node.is_a?(Prism::ConstantPathNode) ? node.name_loc : node.location
        place = sites.lexical_place(path, location.start_offset)
        found << [node, name, place.over(seeded), index[node]] if place
      end
      found
    end

    def class_binding(name, scope, node)
      binding = Rigor::Reflection.resolve_constant_binding(name, scope: scope,
                                                                 rooted: Rigor::Source::ConstantPath.rooted?(node))
      binding.name if binding && class_kinds.include?(binding.kind)
    end

    it "names the class the typed ladder names, or none" do
      agreed = 0
      disagreed = []
      lost = []
      fixtures.each do |path|
        reads_of(path).each do |node, name, placed, typed_scope|
          lane = class_binding(name, placed, node)
          typed = class_binding(name, typed_scope, node)
          next agreed += 1 if lane && lane == typed

          where = "#{File.basename(path)}:#{node.location.start_line} #{name}"
          disagreed << [where, lane, typed] if lane
          lost << where if lane.nil? && typed
        end
      end

      # Issue #1520 — below `class << self` the typer's scope pushes a header as `C::D`; Ruby's nesting there is
      # `[E, #<Class:C>::D, #<Class:C>, C]`, and the declaration walk's chain names the top-level `Bar` as Ruby does.
      expect(disagreed).to eq([["issue_1520.rb:20 Bar", "Bar", "C::D::Bar"]])
      # A namespace only a compact header names (`class P::Q::Qux`, with `P::Q` declared in another file): the
      # typed scope synthesises it, the single-file fold does not, and the lane names none.
      expect(lost).to eq(["relative_constant_reader.rb:8 P::Q", "relative_constant_reader.rb:13 Q"])
      expect(agreed).to be > 1500
    end
  end
end
