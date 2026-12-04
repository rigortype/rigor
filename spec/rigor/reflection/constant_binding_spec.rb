# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/definition_project"

# Issue #3563 (#143 S3) — `Reflection.resolve_constant_binding`: the name the constant ladder answered under,
# read from the same run of the ladder that answers the type.
RSpec.describe "Rigor::Reflection.resolve_constant_binding" do
  let(:projects) { [] }

  after { projects.each(&:remove) }

  def project(files, **) = DefinitionProject.new(files, **).tap { |made| projects << made }

  def binding(scope, name, rooted: false)
    Rigor::Reflection.resolve_constant_binding(name, scope: scope, rooted: rooted)&.to_h
  end

  it "names a class the project declares under the nesting entry that owns it, and a rooted one at the top level" do
    scope = project("class Foo; end\nmodule A\n  class Foo; end\nend\n").scope_in("A")

    expect(binding(scope, "Foo")).to eq(name: "A::Foo", kind: :project_class)
    expect(binding(scope, "Foo", rooted: true)).to eq(name: "Foo", kind: :project_class)
    expect(binding(scope, "A::Foo")).to eq(name: "A::Foo", kind: :project_class)
  end

  it "says which source answered: the registry, a project value, an RBS constant" do
    scope = project("LIMIT = 5\n").scope_in

    expect(binding(scope, "String")).to eq(name: "String", kind: :class)
    expect(binding(scope, "LIMIT")).to eq(name: "LIMIT", kind: :value)
    expect(binding(scope, "Math::PI")).to eq(name: "Math::PI", kind: :rbs_constant)
    expect(binding(scope, "Nope")).to be_nil
  end

  # Issue #1290's stop: the ladder answers `Dynamic[top]` there, which names no constant by itself.
  it "names the constant the project writes that no source types, whatever a lower rung holds" do
    files = { "a.rb" => "class Foo; end\n", "b.rb" => "module A\n  Foo = [1].map { _1 }\nend\n" }
    scope = project(files).scope_in("A")

    expect(binding(scope, "Foo")).to eq(name: "A::Foo", kind: :written)
    expect(Rigor::Reflection.resolve_constant_type("Foo", scope: scope)).to eq(Rigor::Type::Combinator.untyped)
  end

  it "names a class an ancestor owns, and a path's tail under the ancestor of its head that owns it" do
    files = "module P\n  class Base; class Leaf; end; end\n  class A < Base; end\n  class Guard < Base; end\nend\n"
    scope = project(files).scope_in("P::Guard", "P")

    expect(binding(scope, "Leaf")).to eq(name: "P::Base::Leaf", kind: :project_class)
    expect(binding(scope, "A::Leaf")).to eq(name: "P::Base::Leaf", kind: :project_class)
  end

  it "is undecided behind an RBS-only mixin whose own ancestry may own the name" do
    sig = "module Deep\n  LIMIT: Integer\nend\nmodule Shapes\n  include Deep\nend\n"
    made = project("class LIMIT; end\nclass Drawing\n  include Shapes\nend\n", sig: sig)
    scope = made.scope_in("Drawing", instance: true)

    expect(binding(scope, "LIMIT")).to eq(name: nil, kind: :undecided)
    expect(binding(scope, "LIMIT", rooted: true)).to eq(name: "LIMIT", kind: :project_class)
  end

  it "runs the ladder it reads: the type is the one resolve_constant_type answers, and no trace outlives the call" do
    scope = project("module A\n  class Foo; end\nend\n").scope_in("A")
    type = Rigor::Reflection.resolve_constant_type("Foo", scope: scope)

    expect(type).to eq(Rigor::Type::Combinator.singleton_of("A::Foo"))
    expect(binding(scope, "Foo")).to eq(name: "A::Foo", kind: :project_class)
    expect(Thread.current.keys.grep(/constant_binding/).map { |key| Thread.current[key] }).to all(be_nil)
    expect(Rigor::Reflection.resolve_constant_type("Foo", scope: scope)).to eq(type)
  end

  it "keeps an enclosing run's trace apart from a nested one" do
    scope = project("module A\n  class Foo; end\nend\nclass Bar; end\n").scope_in("A")
    inner = nil
    outer = []
    Rigor::Reflection.send(:tracing_bindings, outer) do
      inner = binding(scope, "Bar")
      Rigor::Reflection.resolve_constant_type("Foo", scope: scope)
    end

    expect(inner).to eq(name: "Bar", kind: :project_class)
    expect(outer.map { |candidate, kind, _type| [candidate, kind] }).to eq([["A::Foo", :project_class]])
  end
end
