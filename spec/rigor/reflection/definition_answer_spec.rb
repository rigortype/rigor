# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/definition_project"

# Issue #3563 (#143 S3) — the answer table of `textDocument/definition` for a method and for a constant: every
# site of every candidate, or one refusal reason. The provider's end-to-end behaviour is
# `spec/rigor/language_server/definition_provider/syntactic_lane_spec.rb` and the position-level witness.
RSpec.describe Rigor::Reflection::DefinitionAnswer do
  let(:projects) { [] }

  after { projects.each(&:remove) }

  def project(files, **) = DefinitionProject.new(files, **).tap { |made| projects << made }

  def method_lines(made, owner, name, sides = [:instance], **)
    made.lines(described_class.for_method(owner, name, sides, scope: made.scope, sites: made.sites, **))
  end

  describe ".for_method" do
    it "answers the union of the sides, and nothing for a side with no definer" do
      made = project("module M\n  extend self\n  def helper = 1\n  def self.helper = 2\n  def lone = 3\nend\n" \
                     "class C\n  def only = 4\nend\n")

      expect(method_lines(made, "M", :helper, %i[instance singleton])).to eq(["a.rb:3", "a.rb:4"])
      expect(method_lines(made, "C", :only, %i[instance singleton])).to eq(["a.rb:8"])
      expect(method_lines(made, "C", :nope, %i[instance singleton])).to eq(:no_definer)
    end

    it "reads the singleton key of a module that extends itself from the instance key's def" do
      made = project("module M\n  extend self\n  def lone = 3\nend\n")

      expect(method_lines(made, "M", :lone, [:singleton])).to eq(["a.rb:3"])
    end

    it "refuses the union where one side refuses for a reason other than no definer" do
      made = project("class C\n  def name = 1\nend\n")

      expect(method_lines(made, "C", :name, [:instance])).to eq(["a.rb:2"])
      expect(method_lines(made, "C", :name, %i[instance singleton])).to eq(:rbs_site_unavailable)
    end

    it "refuses a chain that ends in a superclass no table names" do
      made = project("class K < Struct.new(:a)\n  def run = 1\nend\n")

      expect(method_lines(made, "K", :nope)).to eq(:external_unknown)
      expect(method_lines(made, "K", :run)).to eq(["a.rb:2"])
    end

    it "answers past a module the project declares only where its bodies are concern-shaped" do
      shaped = "module Handling\n  extend ActiveSupport::Concern\n  included do\n  end\nend\n"
      other = "module Handling\n  delegate :greet, to: :inner\nend\n"
      classes = "class Base\n  def greet = 1\nend\nclass C < Base\n  include Handling\nend\n"

      expect(method_lines(project({ "a.rb" => classes, "b.rb" => shaped }), "C", :greet)).to eq(["a.rb:2"])
      expect(method_lines(project({ "a.rb" => classes, "b.rb" => other }), "C", :greet)).to eq(:external_unknown)
    end

    it "asks the refinement test for every entry of the chain and for the implicit tail, on each entry's side" do
      made = project("module M; end\nmodule E; end\nclass Base; end\nclass C < Base\n  include M\n  extend E\n  " \
                     "def greet = 1\n  def self.build = 2\nend\n")
      asked = []
      refined = lambda do |name, side|
        asked << [name, side]
        false
      end
      described_class.for_method("C", :greet, [:instance], scope: made.scope, sites: made.sites, refined: refined)
      instance = asked.dup
      asked.clear
      described_class.for_method("C", :build, [:singleton], scope: made.scope, sites: made.sites, refined: refined)

      expect(instance).to eq([["C", :instance], ["M", :instance], ["Base", :instance], ["Object", :instance],
                              ["Kernel", :instance], ["BasicObject", :instance]])
      expect(asked).to include(["C", :singleton], ["E", :instance], ["Base", :singleton])
    end

    it "refuses as refined where the test answers for any one of them" do
      made = project("module M; end\nclass C\n  include M\n  def greet = 1\nend\n")

      expect(method_lines(made, "C", :greet, refined: ->(name, _side) { name == "M" })).to eq(:refined)
      expect(method_lines(made, "C", :greet, refined: ->(name, _side) { name == "Kernel" })).to eq(:refined)
      expect(method_lines(made, "C", :greet, refined: ->(_name, _side) { false })).to eq(["a.rb:4"])
    end

    # The maintainer's ruling of 2026-12-04 on #3662: a tainted set is answered as every plausible candidate, never
    # as its first hit alone.
    it "lists every chain entry and every off-chain module that records the name where the set is tainted" do
      classes = "class Base\n  def greet = 1\nend\nmodule Loud\n  def greet = 2\nend\n" \
                "class Other\n  def greet = 3\nend\n"
      tainted = project("#{classes}class C < Base\n  def greet = 4\nend\n" \
                        "class Base\n  class_eval 'def other = 1'\nend\n")
      plain = project("#{classes}class C < Base\n  def greet = 4\nend\n")
      set = ->(made) { Rigor::Reflection.method_definers("C", :greet, kind: :instance, scope: made.scope).candidate_set }

      expect([set.call(tainted).tainted, set.call(plain).tainted]).to eq([[:dynamic_surface], []])
      expect(method_lines(tainted, "C", :greet)).to eq(["a.rb:2", "a.rb:5", "a.rb:11"])
      expect(method_lines(plain, "C", :greet)).to eq(["a.rb:11"])
    end

    # #143 S4 fix round 1: the code that carries the dynamic mark may define the name after the `def` the tables hold,
    # at a site no table holds, so a list of what the tables record may miss what Ruby runs.
    it "refuses where an entry up to the first hit carries the dynamic mark, and answers one behind it" do
      ahead = project("class Base\n  def greet = 1\nend\nclass C < Base\n  " \
                      "%i[greet].each { |n| define_method(n) { 2 } }\nend\n")
      at_the_hit = project("class C\n  def greet = 1\n  %i[greet].each { |n| define_method(n) { 2 } }\nend\n")
      behind = project("class Base\n  %i[greet].each { |n| define_method(n) { 2 } }\nend\nclass C < Base\n  " \
                       "def greet = 1\nend\n")

      expect(method_lines(ahead, "C", :greet)).to eq(:site_unrecoverable)
      expect(method_lines(at_the_hit, "C", :greet)).to eq(:site_unrecoverable)
      expect(method_lines(behind, "C", :greet)).to eq(["a.rb:5"])
    end

    it "reports the taints and whether every set it read is closed, for a census" do
      made = project("class Base\n  def greet = 1\nend\nclass C < Base\n  def greet = 2\n  remove_method :greet\n" \
                     "end\nclass D\n  def greet = 3\nend\n")
      removed = described_class.for_method("C", :greet, [:instance], scope: made.scope, sites: made.sites)
      plain = described_class.for_method("D", :greet, [:instance], scope: made.scope, sites: made.sites)

      expect([made.lines(removed), removed.tainted, removed.closed]).to eq([["a.rb:2", "a.rb:5"], [:removal], false])
      expect([made.lines(plain), plain.tainted, plain.closed]).to eq([["a.rb:9"], [], true])
    end
  end

  # #143 S4 (issue #3564) — a name with no definer, and the union of a receiver's classes.
  describe "a name with no definer" do
    # Fix round 1 of #3701: Ruby calls a `method_missing` there, but a subclass's, an includer's or a gem's may stand
    # ahead of the class's own, so the answer is no `method_missing`.
    it "refuses as no_definer whatever method_missing the class defines" do
      made = project("class Ghost\n  def method_missing(name, *) = 1\nend\nclass Plain\nend\n")

      expect(method_lines(made, "Ghost", :greet)).to eq(:no_definer)
      expect(method_lines(made, "Plain", :greet)).to eq(:no_definer)
    end

    it "reads a class RBS knows from its signature, and refuses one neither RBS nor the project knows" do
      made = project("class String\n  def shout = upcase\nend\n")

      expect(method_lines(made, "String", :upcase)).to eq(:rbs_site_unavailable)
      expect(method_lines(made, "String", :shout)).to eq(["a.rb:2"])
      expect(method_lines(made, "NoSuchGemClass", :greet)).to eq(:external_unknown)
    end

    it "refuses as unsettled_no_definer where a mark says the set of mixins is unknown" do
      made = project("module Loud\nend\nMODS = [Loud].freeze\nclass C\n  include(*MODS)\nend\n")

      expect(method_lines(made, "C", :greet)).to eq(:unsettled_no_definer)
    end
  end

  describe "the definers ahead of a set's own" do
    it "refuses where a class macro names the method on an entry ahead of the first hit" do
      made = project("class Base\n  def name = 1\nend\nclass Group < Base\n  alias_attribute :name, :lastname\nend\n" \
                     "class Plain < Base\nend\n")

      expect(method_lines(made, "Group", :name)).to eq(:site_unrecoverable)
      expect(method_lines(made, "Plain", :name)).to eq(["a.rb:2"])
    end

    it "widens an answer with what a subclass or an includer puts ahead of the class, on the side asked" do
      made = project("module M\n  def greet = 1\nend\nclass Base\n  include M\n  def self.make = 2\nend\n" \
                     "class Sub < Base\n  def greet = 3\n  def self.make = 4\nend\nclass Other\n  def greet = 5\nend\n")
      widened = lambda do |owner, name, side|
        own = described_class.for_method(owner, name, [side], scope: made.scope, sites: made.sites)
        made.lines(described_class.with_descendants(own, owner, name, [side], scope: made.scope, sites: made.sites,
                                                                              open: :unknown_self))
      end

      expect(widened.call("Base", :greet, :instance)).to eq(["a.rb:2", "a.rb:9"])
      expect(widened.call("Base", :make, :singleton)).to eq(["a.rb:6", "a.rb:10"])
      expect(widened.call("Sub", :greet, :instance)).to eq(["a.rb:9"])
      # The coordinator's ruling in fix round 1 of #3701: a module's instance side is open.
      expect(widened.call("M", :greet, :instance)).to eq(:unknown_self)
    end

    it "widens a module's instance side only where the module is its own extender" do
      made = project("module M\n  extend self\n  def greet = 1\nend\nclass C\n  include M\n  def greet = 2\nend\n" \
                     "module F\n  module_function\n  def greet = 3\nend\n" \
                     "class Model\n  extend F\n  def self.greet = 4\nend\n")
      widened = lambda do |owner|
        own = described_class.for_method(owner, :greet, [:instance], scope: made.scope, sites: made.sites)
        made.lines(described_class.with_descendants(own, owner, :greet, [:instance],
                                                    scope: made.scope, sites: made.sites, open: :unknown_self))
      end

      expect(widened.call("M")).to eq(["a.rb:3", "a.rb:7"])
      # An extender's class object runs the module's instance side too.
      expect(widened.call("F")).to eq(["a.rb:11", "a.rb:15"])
    end

    it "refuses where a holder ahead of the class carries the dynamic mark" do
      made = project("class Base\n  def greet = 1\nend\nclass Sub < Base\n  " \
                     "%i[other].each { |n| define_method(n) { 2 } }\nend\nclass Plain\n  def greet = 3\nend\n")
      widened = lambda do |owner|
        own = described_class.for_method(owner, :greet, [:instance], scope: made.scope, sites: made.sites)
        described_class.with_descendants(own, owner, :greet, [:instance], scope: made.scope, sites: made.sites,
                                                                          open: :unknown_self)
      end

      expect(widened.call("Base").reason).to eq(:site_unrecoverable)
      expect(made.lines(widened.call("Plain"))).to eq(["a.rb:8"])
    end

    it "names the class and every project class or module whose chain holds it" do
      made = project("module M\nend\nclass Base\n  include M\nend\nclass Sub < Base\nend\n" \
                     "class Model\n  extend M\nend\n")

      expect(described_class.holder_names("Base", [:instance], scope: made.scope)).to eq(%w[Base Sub])
      expect(described_class.holder_names("M", [:instance], scope: made.scope).sort).to eq(%w[Base M Model Sub])
    end

    it "keeps a refusal, the class's own no_definer included: a subclass's definer does not answer for it" do
      made = project("class Base\nend\nclass Sub < Base\n  def greet = 1\nend\n")
      bare = described_class.for_method("Base", :greet, [:instance], scope: made.scope, sites: made.sites)

      expect(described_class.with_descendants(bare, "Base", :greet, [:instance], scope: made.scope, sites: made.sites,
                                                                                 open: :unknown_self).reason)
        .to eq(:no_definer)
    end

    it "refuses where a holder ahead of the class has an external entry that may define the name" do
      made = project("class Base\n  def greet = 0\nend\nclass Gem < Base\n  include SomeGem\nend\n")
      own = described_class.for_method("Base", :greet, [:instance], scope: made.scope, sites: made.sites)

      expect(described_class.with_descendants(own, "Base", :greet, [:instance], scope: made.scope, sites: made.sites,
                                                                                open: :unknown_self).reason)
        .to eq(:external_unknown)
    end
  end

  describe ".union" do
    def answer(made, owner, name)
      described_class.for_method(owner, name, [:instance], scope: made.scope, sites: made.sites)
    end

    it "answers every member's sites" do
      made = project("class C\n  def greet = 1\nend\nclass D\n  def greet = 2\nend\n")

      expect(made.lines(described_class.union([answer(made, "C", :greet), answer(made, "D", :greet)])))
        .to eq(["a.rb:2", "a.rb:5"])
    end

    it "refuses where a member refuses, a no_definer included" do
      made = project("class C\n  def greet = 1\nend\nclass E\nend\n")

      expect(described_class.union([answer(made, "C", :greet), answer(made, "E", :greet)]).reason).to eq(:no_definer)
      expect(described_class.union([answer(made, "E", :greet)]).reason).to eq(:no_definer)
      expect(described_class.union([answer(made, "C", :greet), answer(made, "C", :to_s)]).reason)
        .to eq(:rbs_site_unavailable)
    end
  end

  describe ".self_sides" do
    it "adds the singleton side to an instance def of a module that extends itself, a bare module_function included" do
      made = project("module ES\n  extend self\nend\nmodule MF\n  module_function\nend\nmodule Plain; end\n")
      sides = ->(owner, filed) { described_class.self_sides(owner, filed, scope: made.scope) }

      expect([sides.call("ES", [:instance]), sides.call("MF", [:instance])]).to all(eq(%i[instance singleton]))
      expect([sides.call("Plain", [:instance]), sides.call("ES", [:singleton])]).to eq([[:instance], [:singleton]])
    end
  end

  describe ".for_constant" do
    def constant_lines(made, name, *nesting, **)
      made.lines(described_class.for_constant(name, scope: made.scope_in(*nesting, instance: true),
                                                    sites: made.sites, **))
    end

    it "answers every header of the class, the one with a superclass clause first" do
      made = project({ "a.rb" => "class Foo\nend\nclass Base; end\n", "b.rb" => "class Foo < Base\nend\n" })

      expect(constant_lines(made, "Foo")).to eq(["b.rb:1", "a.rb:1"])
    end

    it "answers a class an ancestor owns where the enclosing class's chain is a fact" do
      made = project("class Base\n  class Config; end\nend\nclass C < Base\nend\n")

      expect(constant_lines(made, "Config", "C")).to eq(["a.rb:2"])
    end

    # Ruby reads `B::X` without `Q` and `A::X` with it; the ladder answers one of them.
    it "refuses a class an ancestor owns where a mark stands on the chain" do
      made = project("module A; class X; end; end\nmodule B; class X; end; end\nclass C\n  include B\n  " \
                     "include A if ENV['Q']\nend\n")

      expect(constant_lines(made, "X", "C")).to eq(:site_unrecoverable)
      expect(constant_lines(made, "A::X", "C")).to eq(["a.rb:1"])
    end

    it "refuses a binding no one name stands behind" do
      sig = "module Deep\n  LIMIT: Integer\nend\nmodule Shapes\n  include Deep\nend\n"
      made = project("class LIMIT; end\nclass Drawing\n  include Shapes\nend\n", sig: sig)

      expect(constant_lines(made, "LIMIT", "Drawing")).to eq(:site_unrecoverable)
      expect(constant_lines(made, "LIMIT", "Drawing", rooted: true)).to eq(["a.rb:1"])
    end

    it "refuses a path whose tail an ancestor of its head owns" do
      made = project("module P\n  class Base; class Leaf; end; end\n  class A < Base; end\nend\n")

      expect(constant_lines(made, "A::Leaf", "P")).to eq(:site_unrecoverable)
      expect(constant_lines(made, "Base::Leaf", "P")).to eq(["a.rb:2"])
    end

    it "names why a constant that is no project class has no site" do
      made = project("LIMIT = 5\n")

      expect(%w[String Math::PI LIMIT Nope].map { |name| constant_lines(made, name) })
        .to eq(%i[rbs_site_unavailable rbs_site_unavailable site_unrecoverable no_definer])
    end
  end

  describe ".for_declaration and .for_key" do
    it "refuses a declaration whose file moved, and a name no bundle declares" do
      made = project({ "a.rb" => "class Foo; end\n", "b.rb" => "class Foo; end\n" })
      read = made.lines(described_class.for_declaration("Foo", sites: made.sites))
      File.write(made.path("b.rb"), "# moved\nclass Foo; end\n")
      moved = Rigor::Reflection::DefinitionSites.for_fold(made.fold)

      expect(read).to eq(["a.rb:1", "b.rb:1"])
      expect(described_class.for_declaration("Foo", sites: moved).reason).to eq(:target_moved)
      expect(described_class.for_declaration("Nope", sites: made.sites).reason).to eq(:site_unrecoverable)
    end

    it "answers the defs of a key on each of its sides, or the reason one side's set is not whole" do
      made = project("module M\n  module_function\n  def helper = 1\nend\nclass C\n  attr_reader :name\n  " \
                     "def name = 2\nend\n")
      key = Rigor::Reflection::DefinitionSites::DefKey
      both = described_class.for_key(key.new(owner: "M", name: :helper, sides: %i[instance singleton]),
                                     scope: made.scope, sites: made.sites)
      attr = described_class.for_key(key.new(owner: "C", name: :name, sides: [:instance]),
                                     scope: made.scope, sites: made.sites)

      expect([made.lines(both), made.lines(attr)]).to eq([["a.rb:3"], :site_unrecoverable])
    end
  end
end
