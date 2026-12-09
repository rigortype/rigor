# frozen_string_literal: true

require "tmpdir"
require "fileutils"

require "rigor/environment"

# Issue #3812 — a parameterless inline-RBS declaration of a class that a `sig/` file declares generically. RBS requires
# every declaration of a generic class to repeat its parameters, so the pair raised `GenericParameterMismatchError` at
# definition build and took the class, and every class naming `Foo[...]`, down. The inline declaration now adopts the
# generic declaration's parameters and the two merge.
#
# Every example asserts that a definition BUILDS and carries a member, never only that no failure was recorded: a
# class whose definition fails records nothing until it is asked for.
RSpec.describe Rigor::Environment::InlineGenericParams do
  let(:sig_dir) { Dir.mktmpdir("rigor-3812") }

  after { FileUtils.rm_rf(sig_dir) }

  def loader_with(sig, inline)
    File.write(File.join(sig_dir, "foo.rbs"), sig)
    loader = Rigor::Environment::RbsLoader.new(signature_paths: [sig_dir],
                                               virtual_rbs: [["virtual:rbs-inline:/app/lib/foo.rb", inline]])
    allow(loader).to receive(:warn)
    loader
  end

  it "merges a parameterless inline class into the generic sig/ declaration, keeping both sides' members" do
    loader = loader_with("class Foo[T]\n  def get: () -> T\nend\n",
                         "class Foo\n  def size: () -> Integer\nend\n")

    definition = loader.instance_definition("Foo")

    expect(definition).not_to be_nil
    expect(definition.type_params).to eq([:T])
    expect(definition.methods.keys).to include(:get, :size)
    expect(loader.definition_build_failures).to be_empty
  end

  it "keeps a class that names the generic one buildable" do
    loader = loader_with("class Foo[T]\n  def get: () -> T\nend\n",
                         "class Foo\nend\nclass User\n  def foo: () -> Foo[Integer]\nend\n")

    expect(loader.instance_definition("User")&.methods&.keys).to include(:foo)
  end

  it "merges a nested parameterless inline class into its generic declaration" do
    loader = loader_with("module M\n  class Box[E, F]\n  end\nend\n",
                         "module M\n  class Box\n    def x: () -> Integer\n  end\nend\n")

    definition = loader.instance_definition("M::Box")

    expect(definition&.type_params).to eq(%i[E F])
    expect(definition.methods.keys).to include(:x)
  end

  # A labelled guard: an inline declaration that spells parameters of its own is a genuine conflict and is not
  # rewritten; the definition-build diagnostic names it, as it did before #3812.
  it "leaves an inline declaration with conflicting parameters of its own to the definition-build diagnostic" do
    loader = loader_with("class Foo[T]\nend\n", "class Foo[A, B]\nend\n")

    expect(loader.instance_definition("Foo")).to be_nil
    expect(loader.definition_build_failures.map { |row| row[1] }).to include("RBS::GenericParameterMismatchError")
  end

  # The other kind is not adopted from: a module's parameters do not belong to a class of the same name, whose
  # collision the loader's duplicate-declaration quarantine handles instead.
  it "does not adopt the parameters of a module declared under the class's name" do
    env = RBS::Environment.new
    buffer = RBS::Buffer.new(name: "sig/m.rbs", content: "module Foo[T]\nend\n")
    Rigor::Environment::RbsLoader.add_parsed_decls(env, buffer, *RBS::Parser.parse_signature(buffer).drop(1))
    _buffer, _directives, decls = RBS::Parser.parse_signature("class Foo\nend\n")

    expect(described_class.adopt(env, decls).first.type_params).to be_empty
  end

  it "does not adopt when the other declarations already disagree on the parameter count" do
    env = RBS::Environment.new
    buffer = RBS::Buffer.new(name: "sig/f.rbs", content: "class Foo[T]\nend\nclass Foo[A, B]\nend\n")
    Rigor::Environment::RbsLoader.add_parsed_decls(env, buffer, *RBS::Parser.parse_signature(buffer).drop(1))
    _buffer, _directives, decls = RBS::Parser.parse_signature("class Foo\nend\n")

    expect(described_class.adopt(env, decls).first.type_params).to be_empty
  end
end
