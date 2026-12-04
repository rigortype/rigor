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
    made = project("module Wrap\n  module Outer; end\n  class Outer::Leaf\n    def greet = 1\n  end\nend\n")
    leaf = made.sites.declared_name(made.path("a.rb"), *range_of(made, "class Outer::Leaf"))

    expect(leaf).to eq("Wrap::Outer::Leaf")
    expect(def_key(made, "def greet").fetch(:owner)).to eq(leaf)
    expect(made.sites.header_sites(leaf).status).to eq(:whole)
  end
end
