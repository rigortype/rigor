# frozen_string_literal: true

require "fileutils"
require "tmpdir"

# Issue #4459 — `data/core_overlay/errno.rbs` declares that a class under `Errno` takes zero to two arguments,
# `(msg = nil, func = nil)`. rbs declares only `SystemCallError#initialize`, which requires at least one argument, so
# `Errno::ENOENT.new` reported `call.wrong-arity` on correct code. The overlay sets no upper bound either, because it
# hides what a project declares on `SystemCallError`.
#
# The overlay lists every class, so the first examples compare its list with the running rbs's `core/errno.rbs`.
# This file lives under `spec/rigor/environment` because that is what CI's "RBS compatibility" jobs run.
require "spec_helper"

RSpec.describe "Errno::*#initialize (core overlay, #4459)", type: :runner do
  # Each `Errno::*` class name in the built environment, with the files that declare it.
  let(:declarations) do
    env = Rigor::Environment::RbsLoader.build_env_for(libraries: [], signature_paths: [])
    env.class_decls.filter_map do |name, entry|
      next unless name.to_s.start_with?("::Errno::")

      files = Rigor::Environment::RbsLoader.entry_declarations(entry).map { |decl| decl.location.buffer.name.to_s }
      [name.to_s.delete_prefix("::"), files]
    end.to_h
  end
  let(:upstream) { declared_in("/core/errno.rbs") }
  let(:overlaid) { declared_in("/core_overlay/errno.rbs") }

  def declared_in(suffix)
    declarations.select { |_, files| files.any? { |file| file.end_with?(suffix) } }.keys
  end

  def arity_messages(source, **)
    analyze(source, **).diagnostics.select { |d| d.rule == "call.wrong-arity" }.map(&:message)
  end

  it "lists every class the rbs gem's Errno module declares, and no other" do
    expect(upstream).not_to be_empty
    expect(upstream - overlaid).to be_empty, "add to data/core_overlay/errno.rbs: #{upstream - overlaid}"
    expect(overlaid - upstream).to be_empty, "remove from data/core_overlay/errno.rbs: #{overlaid - upstream}"
  end

  it "declares an optional String message, an optional function name and no upper bound" do
    loader = Rigor::Environment::RbsLoader.new(libraries: [])
    method = loader.instance_definition("Errno::ENOENT").methods[:initialize]

    expect(method.method_types.map(&:to_s)).to eq(["(?::string? msg, ?::_ToS func, *untyped) -> void"])
  end

  it "reads its owner as SystemCallError, the class Ruby defines it on" do
    loader = Rigor::Environment::RbsLoader.new(libraries: [])
    methods = [loader.instance_definition("Errno::ENOENT").methods[:initialize],
               loader.singleton_definition("IO::EAGAINWaitReadable").methods[:new]]

    expect(methods.flat_map { |method| [method.defined_in.to_s, method.implemented_in.to_s] }.uniq)
      .to eq(["::SystemCallError"])
  end

  it "reads the owner of an overridden initialize as SystemCallError too" do
    Dir.mktmpdir("rigor-errno-owner-") do |dir|
      File.write(File.join(dir, "enoent.rbs"), "class Errno::ENOENT\n  def initialize: () -> void\nend\n")
      loader = Rigor::Environment::RbsLoader.new(libraries: [], signature_paths: [dir])

      expect(loader.instance_definition("Errno::ENOENT").methods[:initialize].super_method.defined_in.to_s)
        .to eq("::SystemCallError")
    end
  end

  it "accepts every form on every class the signatures declare" do
    source = upstream.map do |name|
      %(#{name}.new\n#{name}.new("msg")\n#{name}.new("msg", "func")\n#{name}.new(nil)\n)
    end.join

    expect(arity_messages(source)).to eq([])
  end

  # A `sig/` on `SystemCallError` cannot reach past the overlay, so the overlay must not bound what it takes.
  it "sets no upper bound, whatever a project declares on SystemCallError" do
    sig = "class SystemCallError\n  def initialize: (*untyped) -> void | ...\nend\n"
    source = %(Errno::EPIPE.new("a", 2, "f")\nErrno::EPIPE.new("a", 2, "f", 4)\n)

    expect(arity_messages(source)).to eq([])
    expect(arity_messages(source, sig: { "sce.rbs" => sig })).to eq([])
  end

  it "leaves SystemCallError itself requiring an argument" do
    # The expected range is the running rbs's: releases before 4.3 declare two required arguments.
    expect(arity_messages("SystemCallError.new\n"))
      .to contain_exactly(start_with("wrong number of arguments to `new' on SystemCallError (given 0,"))
  end

  it "gives a class below an Errno class the same arity" do
    source = <<~RUBY
      IO::EAGAINWaitReadable.new
      MissingThing.new
      MissingThing.new("a", "b", "c")
    RUBY

    expect(arity_messages(source, sig: { "missing.rbs" => "class MissingThing < Errno::ENOENT\nend\n" })).to eq([])
  end

  # A `sig/` that adds an overload leaves definitions with two owners; the overlay's one must still be rewritten.
  it "rewrites the overlay's owner beside a project overload" do
    sig = "class Errno::ENOENT\n  def initialize: (Integer, Integer, Integer) -> void\n                | ...\nend\n"

    Dir.mktmpdir("rigor-errno-overload-") do |dir|
      File.write(File.join(dir, "enoent.rbs"), sig)
      method = Rigor::Environment::RbsLoader.new(libraries: [], signature_paths: [dir])
                                            .instance_definition("Errno::ENOENT").methods[:initialize]

      expect(method.defs.map { |type_def| type_def.defined_in.to_s }).to eq(["::Errno::ENOENT", "::SystemCallError"])
    end
  end

  # A `singleton(T)` self type anywhere in the signatures sends every build through the loop guard's branch.
  it "rewrites the owner where a module's self type is a singleton" do
    skip "rbs 3.x cannot parse a singleton self type" unless defined?(RBS::AST::Declarations::Module::SingletonSelf)

    sig = "class Host\n  extend Looper\nend\nmodule Looper : singleton(Host)\nend\n"

    Dir.mktmpdir("rigor-errno-loop-") do |dir|
      File.write(File.join(dir, "loop.rbs"), sig)
      loader = Rigor::Environment::RbsLoader.new(libraries: [], signature_paths: [dir])

      expect(loader.instance_definition("Errno::ENOENT").methods[:initialize].defined_in.to_s)
        .to eq("::SystemCallError")
    end
  end

  # The module, not a direct `def`, is what lets another declaration of the method stand without a
  # `DuplicatedMethodDefinitionError` that would degrade the whole class.
  it "lets a project sig/ declare initialize on an Errno class" do
    sig = "module Errno\n  class ENOENT < SystemCallError\n    def initialize: (String path) -> void\n  end\nend\n"

    expect(arity_messages("Errno::ENOENT.new\n", sig: { "enoent.rbs" => sig }))
      .to eq(["wrong number of arguments to `new' on Errno::ENOENT (given 0, expected 1)"])
  end
end
