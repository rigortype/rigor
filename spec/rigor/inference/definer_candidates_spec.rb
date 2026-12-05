# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/definition_project"

# Issue #3567 (ADR-136 WD3, ADR-119 A3) — the object extensions the candidate set reads. A name the indexer marked
# object-extended that no module the project declares stands behind (a constant alias, a `dup`, an argument that names
# none) may be any module, so every name's set carries the `:object_extension` taint and none is closed.
RSpec.describe Rigor::Inference::DefinerCandidates do
  def definers(source, klass: "Item", name: :label)
    project = DefinitionProject.new(source)
    Rigor::Inference::DefNodeResolver.with_run do
      Rigor::Reflection.method_definers(klass, name, kind: :instance, scope: project.scope, sites: project.sites)
    end
  ensure
    project&.remove
  end

  let(:item) { "class Item\n  def label = 'item'\nend\nmodule Loud\n  def label = 'loud'\nend\n" }

  {
    "an object extended at the top level" => "i = Item.new\ni.extend(Loud)\n",
    "a constant alias extended" => "L = Loud\ni = Item.new\ni.extend(L)\n",
    "a constant alias a block parameter prepends" => "L = Loud\n[Item].each { |k| k.prepend(L) }\n",
    "a copy extended" => "Loud2 = Loud.dup\nItem.new.extend(Loud2)\n",
    "an alias extended in a method body" => "L = Loud\nclass Wrap\n  def wrap(o) = o.extend(L)\nend\n",
    "an argument that names no constant" => "def pick = Loud\nItem.new.extend(pick)\n"
  }.each do |shape, source|
    it "leaves the set of #{shape} unclosed, tainted by the object extension" do
      found = definers(item + source)

      expect([found.closed?, found.candidate_set.tainted]).to eq([false, [:object_extension]])
    end
  end

  it "reads a declared module's name the census binds to another value as any module" do
    found = definers("#{item}module Quiet; end\nQuiet = Loud\nItem.new.extend(Quiet)\n")

    expect([found.closed?, found.candidate_set.tainted]).to eq([false, [:object_extension]])
  end

  it "reads a namespace the census binds as any module's, for a path under it" do
    found = definers("#{item}module Quiet\n  module Inner; end\nend\nNS = Quiet\nItem.new.extend(NS::Inner)\n")

    expect([found.closed?, found.candidate_set.tainted]).to eq([false, [:object_extension]])
  end

  # The review's rd and rs: a library's constant path the project neither declares nor writes adds nothing it defines.
  {
    "extended in a method body (rd)" => "class Log\n  def setup(logger) = logger.extend(SomeGem::TaggedLogging)\nend\n",
    "included through a configuration object (rs)" =>
      "RSpec.configure { |config| config.include FactoryBot::Syntax::Methods }\n"
  }.each do |shape, source|
    it "leaves a set closed past a library constant path #{shape}" do
      expect(definers(item + source).closed?).to be(true)
    end
  end

  it "reads a module RBS knows as a library's, which leaves other names closed" do
    found = definers("#{item}class Box\n  def size = 1\nend\nItem.new.extend(Comparable)\n", klass: "Box", name: :size)

    expect(found.closed?).to be(true)
  end

  it "reads another spelling of a declared, marked module as that module, which leaves other names closed" do
    found = definers("#{item}module NS\n  def self.wrap(o) = o.extend(Loud)\nend\nclass Box\n  def size = 1\nend\n",
                     klass: "Box", name: :size)

    expect(found.closed?).to be(true)
  end
end
