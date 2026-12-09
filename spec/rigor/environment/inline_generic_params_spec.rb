# frozen_string_literal: true

require "tmpdir"
require "fileutils"

require "rigor/environment"

# Issue #3812 — a parameterless inline-RBS declaration of a class that a `sig/` file declares generically. RBS requires
# every declaration of a generic class to repeat its parameters, so the pair raised `GenericParameterMismatchError` at
# definition build and took the class, and every class naming `Foo[...]`, down. The inline declaration now adopts the
# generic declaration's parameters and the two merge.
#
# Every adopting example asserts that a definition BUILDS and carries a member, never only that no failure was
# recorded: a class whose definition fails records nothing until it is asked for. Every declining example asserts the
# failure is recorded, so it fails if the class silently built.
RSpec.describe Rigor::Environment::InlineGenericParams do
  let(:sig_dir) { Dir.mktmpdir("rigor-3812") }

  after { FileUtils.rm_rf(sig_dir) }

  def loader_with(sig, *inline)
    File.write(File.join(sig_dir, "foo.rbs"), sig)
    virtual = inline.each_with_index.map { |text, index| ["virtual:rbs-inline:/app/lib/f#{index}.rb", text] }
    loader = Rigor::Environment::RbsLoader.new(signature_paths: [sig_dir], virtual_rbs: virtual)
    allow(loader).to receive(:warn)
    loader
  end

  # The declining examples need RBS 4: on RBS 3 a class whose declarations still disagree takes the whole environment
  # down before any definition is built (`RbsLoader.project_entry?` reads `ClassEntry#primary`, which validates the
  # parameters), and a sources-less environment cannot quarantine a file at resolution.
  def require_rbs4
    skip "requires the sources-based RBS::Environment (rbs 4.x)" unless RBS::Environment.new.respond_to?(:sources)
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

  it "merges a parameterless inline module into its generic declaration" do
    loader = loader_with("module Mod[T]\n  def get: () -> T\nend\n", "module Mod\n  def size: () -> Integer\nend\n")

    definition = loader.instance_definition("Mod")

    expect(definition&.type_params).to eq([:T])
    expect(definition.methods.keys).to include(:get, :size)
  end

  # The parameters are copied as resolved: the variance, the default, and a bound written relative to the generic
  # declaration's namespace, which the inline declaration (written at the top level) could not resolve on its own.
  it "carries the variance, the default and a namespace-relative bound over" do
    loader = loader_with("module M\n  class Num\n  end\n  class Box[out E < Num = Num]\n  end\nend\n",
                         "class M::Box\n  def x: () -> Integer\nend\n")

    definition = loader.instance_definition("M::Box")
    param = definition&.type_params_decl&.first

    expect(definition.methods.keys).to include(:x)
    expect([param.variance, param.upper_bound.to_s, param.default_type.to_s]).to eq([:covariant, "::M::Num", "::M::Num"])
  end

  # Review of #3857: a `sig/` file quarantined at resolution (here for an interface that collides with bundled RBS)
  # must not lend its parameters. Adopting from it left the inline declaration generic with no other declaration,
  # so `class Bar < Foo` failed with `InvalidTypeApplicationError`.
  it "does not adopt from a sig/ declaration whose file is quarantined" do
    require_rbs4
    loader = loader_with("class Foo[T]\n  def get: () -> T\nend\ninterface _Each[T]\nend\n",
                         "class Foo\n  def size: () -> Integer\nend\nclass Bar < Foo\n  def n: () -> Integer\nend\n")

    expect(loader.instance_definition("Bar")&.methods&.keys).to include(:n, :size)
    expect(loader.instance_definition("Foo")&.type_params).to eq([])
  end

  # The same for an earlier inline source dropped whole for a collision (`FOO` is also declared in `sig/`): the
  # loader removes its source, but its declarations stayed in the unresolved environment's class table.
  it "does not adopt from an inline source dropped for a collision" do
    require_rbs4
    loader = loader_with("FOO: Integer\n", "class Foo[T]\n  def get: () -> T\nend\nFOO: Integer\n",
                         "class Foo\n  def size: () -> Integer\nend\nclass Bar < Foo\nend\n")

    expect(loader.instance_definition("Bar")&.methods&.keys).to include(:size)
    expect(loader.instance_definition("Foo")&.type_params).to eq([])
  end

  # A member naming a bare `T` that nothing declares stays a missing type, reported by the definition build, rather
  # than being captured by the adopted parameter.
  it "does not adopt for a declaration whose member names a bare type spelled like the parameter" do
    require_rbs4
    loader = loader_with("class Foo[T]\nend\n", "class Foo\n  def get: () -> T\nend\n")

    expect(loader.instance_definition("Foo")).to be_nil
    expect(loader.definition_build_failures).not_to be_empty
  end

  # An inline declaration that spells its own parameters keeps them: RBS aligns `Foo[U]` with `Foo[T]` by position,
  # renaming the member's `U` to `T`; replacing the parameters would leave that `U` unbound.
  # A real class `T` is what a bare `T` resolves to, parameters or not, so the declaration adopts and the member keeps
  # naming `::T`.
  it "adopts when a member's bare type spelled like the parameter names a declared class" do
    loader = loader_with("class Foo[T]\nend\n", "class T\nend\n", "class Foo\n  def get: () -> T\nend\n")

    definition = loader.instance_definition("Foo")

    expect(definition&.type_params).to eq([:T])
    expect(definition.methods.fetch(:get).method_types.first.type.return_type.to_s).to eq("::T")
  end

  # A superclass argument is resolved outside the class's parameters, so adopting cannot capture a bare `T` there: the
  # declaration adopts, and the build fails on the missing type, naming it, rather than on the parameter mismatch.
  it "adopts past a superclass argument spelled like the parameter, which stays a missing type" do
    require_rbs4
    loader = loader_with("class Parent[A]\nend\nclass Box[T]\nend\n", "class Box < Parent[T]\nend\n")

    expect(loader.instance_definition("Box")).to be_nil
    expect(loader.definition_build_failures.map { |row| row[1..2] }).to include(["RBS::NoTypeFoundError", "T"])
  end

  # The lexical scope a bare name resolves through starts at the class itself (`Foo::T`)...
  it "resolves a bare name through the class's own namespace" do
    loader = loader_with("class Foo[T]\nend\nclass Foo::T\nend\n", "class Foo\n  def get: () -> T\nend\n")

    get = loader.instance_definition("Foo").methods.fetch(:get)

    expect(get.method_types.map(&:to_s)).to eq(["() -> ::Foo::T"])
  end

  # ...and continues through the modules that enclose it (`Outer::T`).
  it "resolves a bare name through the enclosing namespaces" do
    loader = loader_with("module Outer\n  class T\n  end\n  class Foo[T]\n  end\nend\n",
                         "module Outer\n  class Foo\n    def get: () -> T\n  end\nend\n")

    get = loader.instance_definition("Outer::Foo").methods.fetch(:get)

    expect(get.method_types.map(&:to_s)).to eq(["() -> ::Outer::T"])
  end

  # Review round 2 of #3857: the rebuild re-added the adopting source after every other one, which reordered the
  # declarations of `Baz` the same file reopens, and with them its mixins. `M2`, included by the later source, must
  # stay the nearer ancestor, as in Ruby.
  it "keeps every source at its position, so a later source's mixin stays the nearer ancestor" do
    loader = loader_with("class Foo[T]\n  def get: () -> T\nend\n",
                         "module M1\n  def x: () -> Integer\nend\nmodule M2\n  def x: () -> String\nend\n",
                         "class Foo\n  def size: () -> Integer\nend\nclass Baz\n  include M1\nend\n",
                         "class Baz\n  include M2\n  def y: () -> Integer\nend\n")

    expect(loader.instance_definition("Foo")&.type_params).to eq([:T])
    expect(loader.instance_definition("Baz").methods.fetch(:x).method_types.map(&:to_s)).to eq(["() -> ::String"])
  end

  # The same at `reconcile` itself, with a later source that is not inline (a plugin's or a synthesized file): the
  # rebuilt environment lists every source in its original order.
  it "rebuilds with every source, inline or not, in its original order" do
    env = RBS::Environment.new
    sources = [["sig/foo.rbs", "class Foo[T]\nend\n"], ["virtual:a", "class Foo\nend\nclass Baz\n  include M1\nend\n"],
               ["plugin/z.rbs", "module M1\nend\nclass Baz\nend\n"]]
    sources.each do |name, text|
      buffer = RBS::Buffer.new(name: name, content: text)
      Rigor::Environment::RbsLoader.add_parsed_decls(env, buffer, *RBS::Parser.parse_signature(buffer).drop(1))
    end

    rebuilt, resolved = described_class.reconcile(env, env.resolve_type_names, [sources[1]])

    expect(described_class.signatures(rebuilt).map { |buffer, _, _| buffer.name.to_s }).to eq(sources.map(&:first))
    expect(resolved.class_decls[RBS::TypeName.parse("::Foo")]).not_to be_nil
    expect(described_class.signatures(rebuilt)[1][2].first.type_params.map(&:name)).to eq([:T])
  end

  it "keeps an inline declaration's own parameters when they agree in number" do
    loader = loader_with("class Foo[T]\n  def get: () -> T\nend\n", "class Foo[U]\n  def put: (U) -> void\nend\n")

    put = loader.instance_definition("Foo").methods.fetch(:put)
    param = put.method_types.first.type.required_positionals.first.type

    expect(param.to_s).to eq("T")
  end

  # A labelled guard: an inline declaration that spells parameters of its own is a genuine conflict and is not
  # rewritten; the definition-build diagnostic names it, as it did before #3812.
  it "leaves an inline declaration with conflicting parameters of its own to the definition-build diagnostic" do
    require_rbs4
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
