# frozen_string_literal: true

require "fileutils"
require "tmpdir"

# Issue #4459 — `data/core_overlay/errno.rbs` declares that a class under `Errno` takes zero to two arguments,
# `(msg = nil, func = nil)`. rbs declares only `SystemCallError#initialize`, which takes one to three, so
# `Errno::ENOENT.new` reported `call.wrong-arity` on correct code.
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

  it "declares an optional String message and an optional function name" do
    loader = Rigor::Environment::RbsLoader.new(libraries: [])
    method = loader.instance_definition("Errno::ENOENT").methods[:initialize]

    expect(method.method_types.map(&:to_s)).to eq(["(?::string? msg, ?::_ToS func) -> void"])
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
      File.write(File.join(dir, "failure.rbs"), "class Failure < Errno::ENOENT\n  def initialize: () -> void\nend\n")
      loader = Rigor::Environment::RbsLoader.new(libraries: [], signature_paths: [dir])

      expect(loader.instance_definition("Failure").methods[:initialize].super_method.defined_in.to_s)
        .to eq("::SystemCallError")
    end
  end

  it "accepts every form on every class the signatures declare" do
    source = upstream.map do |name|
      %(#{name}.new\n#{name}.new("msg")\n#{name}.new("msg", "func")\n#{name}.new(nil)\n)
    end.join

    expect(arity_messages(source)).to eq([])
  end

  it "reports a third argument against 0..2" do
    expect(arity_messages(%(Errno::ENOENT.new("a", "b", "c")\n)))
      .to eq(["wrong number of arguments to `new' on Errno::ENOENT (given 3, expected 0..2)"])
  end

  it "leaves SystemCallError itself requiring an argument" do
    expect(arity_messages("SystemCallError.new\n"))
      .to eq(["wrong number of arguments to `new' on SystemCallError (given 0, expected 1..3)"])
  end

  it "gives a class below an Errno class the same arity" do
    source = <<~RUBY
      IO::EAGAINWaitReadable.new
      MissingThing.new
      MissingThing.new("a", "b", "c")
    RUBY

    expect(arity_messages(source, sig: { "missing.rbs" => "class MissingThing < Errno::ENOENT\nend\n" }))
      .to eq(["wrong number of arguments to `new' on MissingThing (given 3, expected 0..2)"])
  end

  # The module, not a direct `def`, is what lets another declaration of the method stand without a
  # `DuplicatedMethodDefinitionError` that would degrade the whole class.
  it "lets a project sig/ declare initialize on an Errno class" do
    sig = "module Errno\n  class ENOENT < SystemCallError\n    def initialize: (String path) -> void\n  end\nend\n"

    expect(arity_messages("Errno::ENOENT.new\n", sig: { "enoent.rbs" => sig }))
      .to eq(["wrong number of arguments to `new' on Errno::ENOENT (given 0, expected 1)"])
  end
end
