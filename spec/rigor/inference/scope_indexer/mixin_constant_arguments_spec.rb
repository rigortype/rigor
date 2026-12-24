# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/inference/scope_indexer"

# Issues #3582 and #3583 — `ScopeIndexer::MixinConstantArguments` reads a mixin argument that a constant of the same
# body binds to modules as those modules. The examples read the include table `MixinTables.mixin_tables` builds, which
# is where the rewrite lands, and the unpositioned table, which lists the unnamed marker wherever it declines.
RSpec.describe Rigor::Inference::ScopeIndexer::MixinConstantArguments do
  def tables(source) = Rigor::Inference::ScopeIndexer::MixinTables.mixin_tables(Prism.parse(source).value)

  def includes(source) = tables(source).fetch(:includes)

  def unnamed = { include: ["*", "?"] }

  describe "a constant bound to a module (#3583)" do
    it "records the module a bare constant aliases" do
      expect(includes("class C\n  H = Polite\n  include H\nend\n")).to eq("C" => ["Polite"])
    end

    it "records a qualified module as written" do
      expect(includes("class C\n  H = A::Polite\n  include H\nend\n")).to eq("C" => ["A::Polite"])
    end

    it "records a prepend the same way, in both tables" do
      answer = tables("class C\n  H = Polite\n  prepend H\nend\n")

      expect(answer.fetch(:includes)).to eq("C" => ["Polite"])
      expect(answer.fetch(:prepends)).to eq("C" => ["Polite"])
    end

    it "keeps an argument beside the alias in its place" do
      expect(includes("class C\n  H = Polite\n  include A, H, B\nend\n")).to eq("C" => %w[A Polite B])
    end

    it "keeps the name of a constant the body writes twice" do
      expect(includes("class C\n  H = Polite\n  H = Loud\n  include H\nend\n")).to eq("C" => ["H"])
    end

    it "keeps the name of a constant another body of the file writes too" do
      expect(includes("class C\n  H = Polite\n  include H\nend\nclass D\n  H = Loud\nend\n"))
        .to eq("C" => ["H"])
    end

    # Issue #4211 — a name with invalid bytes reads as a computed one, which may be any constant.
    it "keeps the name of a constant beside a const_set of a name with invalid bytes" do
      expect(includes("class C\n  H = Polite\n  const_set(\"\\xff\", 1)\n  include H\nend\n")).to eq("C" => ["H"])
      expect(includes("class C\n  H = Polite\n  const_set(\"Ok\", 1)\n  include H\nend\n")).to eq("C" => ["Polite"])
    end

    it "keeps the name of a constant written by `||=`" do
      expect(includes("class C\n  H ||= Polite\n  include H\nend\n")).to eq("C" => ["H"])
    end

    it "keeps the name of a constant written under a condition" do
      expect(includes("class C\n  if x\n    H = Polite\n  end\n  include H\nend\n")).to eq("C" => ["H"])
    end

    it "keeps the name of a constant a multiple assignment writes" do
      expect(includes("class C\n  H = Polite\n  H, y = 1, 2\n  include H\nend\n")).to eq("C" => ["H"])
    end

    it "keeps the name of a constant a path write writes too, and when a path write rebinds the reference" do
      expect(includes("class C\n  H = Polite\n  self::H = Loud\n  include H\nend\n")).to eq("C" => ["H"])
      expect(includes("class C\n  H = Polite\n  self::Polite = Loud\n  include H\nend\n")).to eq("C" => ["H"])
    end

    it "keeps the name of a constant the file passes to `remove_const`" do
      expect(includes("class C\n  H = Polite\n  include H\nend\nC.send(:remove_const, :H)\n")).to eq("C" => ["H"])
      expect(includes("class C\n  H = Polite\n  include H\n  remove_const :H\nend\n")).to eq("C" => ["H"])
    end

    it "keeps the name of a constant the file passes to `const_set`" do
      expect(includes("class C\n  H = Polite\n  include H\nend\nC.const_set(:H, Loud)\n")).to eq("C" => ["H"])
    end

    it "still rewrites beside a reflective call that names another method" do
      expect(includes("class C\n  H = Polite\n  include H\nend\nC.send(:puts, :H)\n")).to eq("C" => ["Polite"])
    end

    it "keeps every name when a `remove_const` names its constant by a value" do
      expect(includes("class C\n  H = Polite\n  include H\nend\nC.send(:remove_const, name)\n")).to eq("C" => ["H"])
    end

    it "keeps the name of a constant bound to anything but a constant reference" do
      expect(includes("class C\n  H = helper\n  include H\nend\n")).to eq("C" => ["H"])
      expect(includes("class C\n  H = [Polite].freeze\n  include H\nend\n")).to eq("C" => ["H"])
    end

    it "keeps the name when the body declares the reference's first segment between the write and the include" do
      expect(includes("class C\n  H = Polite\n  module Polite; end\n  include H\nend\n")).to eq("C" => ["H"])
      expect(includes("class C\n  H = Polite::X\n  Polite = Other\n  include H\nend\n")).to eq("C" => ["H"])
    end

    it "lists the first segment of each reference written on the owner's bound side" do
      expect(tables("class C\n  H = A::Polite\n  include H\nend\n").fetch(:unpositioned)).to eq("C" => { bound: ["A"] })
      expect(tables("class C\n  MODS = [A, B::X].freeze\n  include(*MODS)\nend\n").fetch(:unpositioned))
        .to eq("C" => { bound: %w[A B] })
    end

    it "keeps the name of a `::`-rooted reference, alone or in a frozen array (#3698's review)" do
      expect(includes("class C\n  H = ::Polite\n  include H\nend\n")).to eq("C" => ["H"])
      expect(tables("class C\n  MODS = [A, ::Polite].freeze\n  include(*MODS)\nend\n"))
        .to include(includes: {}, unpositioned: { "C" => unnamed })
    end

    it "keeps the name when an enclosing declaration declares the reference's first segment anywhere in its body" do
      expect(includes("class C\n  module Polite; end\n  H = Polite\n  include H\nend\n")).to eq("C" => ["H"])
      expect(includes("class C\n  H = Polite\n  include H\n  module Polite; end\nend\n")).to eq("C" => ["H"])
      expect(includes("module N\n  class C\n    H = Polite\n    include H\n  end\n  Polite = Other\nend\n"))
        .to eq("N::C" => ["H"])
    end

    it "keeps a top-level include's name when a statement between the write and the include declares the segment" do
      toplevel = Rigor::Inference::ObjectMixins::TOPLEVEL_INCLUDE_KEY
      expect(includes("H = Polite\nmodule Polite; end\ninclude H\n")).to eq(toplevel => ["H"])
      expect(includes("H = Polite\ninclude H\n")).to eq(toplevel => ["Polite"])
    end

    it "still rewrites when a declaration outside the enclosing ones declares the first segment" do
      expect(includes("class D\n  module Polite; end\nend\nclass C\n  H = Polite\n  include H\nend\n"))
        .to eq("C" => ["Polite"])
    end

    it "keeps a receiver-form argument, whose lexical scope is not its owner's" do
      expect(includes("class C\n  H = Polite\n  D.include(H)\nend\n")).to eq("D" => ["H"])
    end

    it "keeps a qualified argument whose last segment the body binds" do
      expect(includes("class C\n  H = Polite\n  include Other::H\nend\n")).to eq("C" => ["Other::H"])
    end

    it "keeps the name of a constant written in another body of the same class" do
      expect(includes("class C\n  H = Polite\nend\nclass C\n  include H\nend\n")).to eq("C" => ["H"])
    end

    it "keeps the name of an include that is not a direct statement" do
      expect(includes("class C\n  H = Polite\n  include H if x\nend\n")).to eq("C" => ["H"])
    end
  end

  describe "a splat of a frozen array of modules (#3582)" do
    it "records the modules in order, as `include A, B` would" do
      expect(includes("class C\n  MODS = [A, B].freeze\n  include(*MODS)\nend\n")).to eq("C" => %w[A B])
    end

    it "declines an array that is not frozen" do
      answer = tables("class C\n  MODS = [A]\n  include(*MODS)\nend\n")

      expect(answer.fetch(:includes)).to eq({})
      expect(answer.fetch(:unpositioned)).to eq("C" => unnamed)
    end

    it "declines an array holding anything but a constant reference, and an empty one" do
      expect(tables("class C\n  MODS = [A, b].freeze\n  include(*MODS)\nend\n"))
        .to include(includes: {}, unpositioned: { "C" => unnamed })
      expect(tables("class C\n  MODS = [].freeze\n  include(*MODS)\nend\n").fetch(:unpositioned))
        .to eq("C" => unnamed)
    end

    it "declines an array frozen by anything but `freeze`, and a frozen constant" do
      expect(tables("class C\n  MODS = [A].dup\n  include(*MODS)\nend\n").fetch(:unpositioned))
        .to eq("C" => unnamed)
      expect(tables("class C\n  MODS = OTHER.freeze\n  include(*MODS)\nend\n").fetch(:unpositioned))
        .to eq("C" => unnamed)
    end

    it "declines a splat of a qualified constant whose last segment the body binds" do
      expect(tables("class C\n  MODS = [A].freeze\n  include(*Other::MODS)\nend\n").fetch(:unpositioned))
        .to eq("C" => unnamed)
    end

    it "declines a frozen array the body writes twice" do
      expect(tables("class C\n  MODS = [A].freeze\n  MODS = [B].freeze\n  include(*MODS)\nend\n")
               .fetch(:unpositioned)).to eq("C" => unnamed)
    end

    it "declines a splat of a module constant and of a method call" do
      expect(tables("class C\n  MODS = A\n  include(*MODS)\nend\n").fetch(:unpositioned)).to eq("C" => unnamed)
      expect(tables("class C\n  include(*mods)\nend\n").fetch(:unpositioned)).to eq("C" => unnamed)
    end
  end

  describe ".guard, the project-wide decline of a bound edge (#3698's review)" do
    def guarded(unpositioned, declared)
      table = unpositioned.transform_values(&:dup)
      described_class.guard(table, -> { [declared.to_h { |name| [name, true] }] })
      table
    end

    it "marks the owner unnamed when the project declares the first segment under any namespace" do
      expect(guarded({ "E" => { bound: ["Polite"] } }, ["E::Polite", "Polite"]))
        .to eq("E" => { bound: ["Polite"], include: ["*", "?"] })
      expect(guarded({ "Sub" => { bound: ["Polite"] } }, %w[Polite Other Other::Polite]).dig("Sub", :include))
        .to eq(["*", "?"])
    end

    it "marks it for a dynamic-target constant write of the segment" do
      expect(guarded({ "E" => { bound: ["Polite"] } }, ["Polite", "*::Polite"]).dig("E", :include)).to eq(["*", "?"])
    end

    it "keeps the owner's own include list beside the marker" do
      expect(guarded({ "E" => { include: ["X"], bound: ["Polite"] } }, ["A::B::Polite"]).dig("E", :include))
        .to eq(["X", "*", "?"])
    end

    it "leaves an owner whose first segments the project declares only at the top level, or as a prefix" do
      table = { "E" => { bound: ["Polite"] }, "F" => { include: ["*"] } }
      expect(guarded(table, ["Polite", "Polite::Inner", "D::Politeness"])).to eq(table)
    end

    it "reads the declared names only when some owner lists a segment" do
      expect(described_class.guard({ "F" => { include: ["*"] } }, -> { raise "read" })).to be_a(Hash)
    end
  end
end
