# frozen_string_literal: true

# Issue #4510 — a gem's signature that declares a method the rbs gem's core or stdlib declares on the same class
# used to fail the whole class's definition build. A collapsed class reads `Dynamic[top]` and draws nothing, so the
# examples pin the declarations that must bind.
require "spec_helper"
require "tmpdir"
require "fileutils"
require "rigor/cache/store"

RSpec.describe Rigor::Environment::LibrarySignaturePlan do
  def write_sig(dir, rbs, name: "gem")
    sig = File.join(dir, name)
    FileUtils.mkdir_p(sig)
    File.write(File.join(sig, "gem.rbs"), rbs)
    sig
  end

  def loader_for(*gems, project: [], libraries: [], cache_store: nil)
    Rigor::Environment::RbsLoader.new(
      libraries: Rigor::Environment::DEFAULT_LIBRARIES + libraries, signature_paths: gems + project,
      library_signature_paths: gems, cache_store: cache_store
    )
  end

  def types(loader, name, kind: :instance, class_name: "Time")
    method = loader.public_send(:"#{kind}_method", class_name: class_name, method_name: name)
    method&.method_types&.map(&:to_s)
  end

  def with_gem(rbs, **)
    Dir.mktmpdir do |dir|
      loader = loader_for(write_sig(dir, rbs), **)
      yield loader
      expect(loader.definition_build_failures).to be_empty
    end
  end

  let(:any_call) { "(*untyped, **untyped) ?{ (*untyped) -> untyped } -> untyped" }

  it "puts a colliding def's overloads before rbs's and keeps the rest of the file" do
    with_gem(<<~RBS) do |loader|
      class Time
        def year: (Symbol era) -> String
        def gem_only: () -> Integer
      end
    RBS
      expect(types(loader, :year)).to eq(["(::Symbol era) -> ::String", "() -> ::Integer"])
      expect(types(loader, :gem_only)).to eq(["() -> ::Integer"])
      expect(types(loader, :month)).to eq(["() -> ::Integer"])
    end
  end

  it "plans a class nested in a module" do
    with_gem("module Process\n  class Status\n    def pid: () -> String\n  end\nend\n") do |loader|
      expect(types(loader, :pid, class_name: "Process::Status")).to eq(["() -> ::String", "() -> ::Integer"])
    end
  end

  # rbs declares `Kernel#sleep` on both sides and `Math.sqrt` on the singleton side alone.
  it "continues the sides of a def self? that rbs declares" do
    with_gem(<<~RBS) do |loader|
      module Kernel
        def self?.sleep: (Symbol) -> Symbol
      end
      module Math
        def self?.sqrt: (String) -> Float
      end
    RBS
      sleeps = %i[instance singleton].map { |kind| types(loader, :sleep, kind: kind, class_name: "Kernel") }
      sleep = loader.instance_method(class_name: "Kernel", method_name: :sleep)
      expect(sleep.accessibility).to eq(:private)
      expect(sleeps).to all(start_with("(::Symbol) -> ::Symbol").and(have_attributes(size: be > 1)))
      expect(types(loader, :sqrt, class_name: "Math")).to eq(["(::String) -> ::Float"])
      expect(types(loader, :sqrt, kind: :singleton, class_name: "Math").size).to eq(2)
    end
  end

  it "continues an attribute's reader and writer" do
    with_gem("class OptionParser\n  attr_accessor program_name: Symbol\nend\n") do |loader|
      reader = types(loader, :program_name, class_name: "OptionParser")
      writer = types(loader, :program_name=, class_name: "OptionParser")
      expect(reader).to eq(["() -> ::Symbol", "() -> ::String"])
      expect(writer.first).to eq("(::Symbol program_name) -> ::Symbol")
      expect(writer.drop(1)).to contain_exactly(a_string_including("::String"))
    end
  end

  it "continues an alias with its target's overloads" do
    with_gem(<<~RBS) do |loader|
      class Time
        def to_formatted_s: (?Symbol format) -> String
        alias to_s to_formatted_s
      end
    RBS
      expect(types(loader, :to_s)).to eq(["(?::Symbol format) -> ::String", "() -> ::String"])
    end
  end

  it "lets an alias of a target the declaration does not hold take any call" do
    with_gem(<<~RBS) do |loader|
      class Time
        alias to_s strftime
        def month: (Symbol) -> Integer
        alias year month
      end
    RBS
      expect(types(loader, :to_s)).to eq([any_call, "() -> ::String"])
      expect(types(loader, :year)).to eq(["(::Symbol) -> ::Integer", any_call, "() -> ::Integer"])
    end
  end

  it "builds Time and IPAddr beside the collection's activesupport declarations" do
    with_gem(<<~RBS) do |loader|
      class Time
        alias rfc3339 xmlschema
      end
      class IPAddr
        def as_json: (?untyped options) -> untyped
      end
    RBS
      expect(types(loader, :rfc3339).last).to eq(types(loader, :xmlschema).last)
      expect(types(loader, :as_json, class_name: "IPAddr").first).to eq("(?untyped options) -> untyped")
      expect(types(loader, :to_s, class_name: "IPAddr")).to eq(["() -> ::String"])
    end
  end

  it "leaves out an alias rbs spells the same" do
    with_gem("class Array[unchecked out Elem]\n  alias append push\nend\n") do |loader|
      expect(types(loader, :append, class_name: "Array")).to eq(types(loader, :push, class_name: "Array"))
    end
  end

  it "continues a method of Rigor's core overlay" do
    with_gem("class Numeric\n  def to_f: () -> Float\nend\n") do |loader|
      expect(types(loader, :to_f, class_name: "Numeric").size).to eq(2)
      expect(types(loader, :succ, class_name: "Integer")).to eq(["() -> ::Integer"])
    end
  end

  it "takes the place of a vendored gem signature's method" do
    token = Rigor::Environment::RequiredFeatures.token("prime")
    with_gem("class Integer\n  def prime?: () -> Symbol\nend\n", libraries: [token]) do |loader|
      expect(types(loader, :prime?, class_name: "Integer")).to eq(["() -> ::Symbol"])
    end
  end

  # RBS puts the last continuation first, and the directories sort on either side of the project's.
  %w[a_gem z_gem].each do |name|
    it "ranks the project's own overloads before those of a gem in #{name}/" do
      Dir.mktmpdir do |dir|
        gem = write_sig(dir, "class Time\n  def year: () -> Symbol\nend\n", name: name)
        project = write_sig(dir, "class Time\n  def year: () -> String\n          | ...\nend\n", name: "project")
        loader = loader_for(gem, project: [project])
        expect(types(loader, :year)).to eq(["() -> ::String", "() -> ::Symbol", "() -> ::Integer"])
      end
    end
  end

  it "answers the same on a cold and a warm cache" do
    Dir.mktmpdir do |dir|
      sig = write_sig(dir, "class Time\n  attr_reader year: String\nend\n")
      answers = Array.new(2) do
        types(loader_for(sig, cache_store: Rigor::Cache::Store.new(root: File.join(dir, "cache"))), :year)
      end
      expect(answers).to eq([["() -> ::String", "() -> ::Integer"]] * 2)
    end
  end

  it "still reports a duplicate the project's own sig/ makes" do
    Dir.mktmpdir do |dir|
      loader = loader_for(project: [write_sig(dir, "class Time\n  def year: () -> Integer\nend\n")])
      expect { types(loader, :year) }.to output(/Time/).to_stderr
      expect(loader.definition_build_failures).not_to be_empty
    end
  end
end
