# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/definition_project"

# Issue #3563 (#143 S3) — `Reflection::ConstantBinding.resolve`: the name the constant ladder answered under, held
# to the type the ladder answers.
RSpec.describe Rigor::Reflection::ConstantBinding do
  let(:projects) { [] }

  after { projects.each(&:remove) }

  def project(files, **) = DefinitionProject.new(files, **).tap { |made| projects << made }

  def binding(scope, name, rooted: false)
    described_class.resolve(name, scope: scope, rooted: rooted)&.to_h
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

  it "names a class an ancestor owns, and is undecided for a path's tail under an ancestor of its head" do
    files = "module P\n  class Base; class Leaf; end; end\n  class A < Base; end\n  class Guard < Base; end\nend\n"
    scope = project(files).scope_in("P::Guard", "P")

    expect(binding(scope, "Leaf")).to eq(name: "P::Base::Leaf", kind: :project_class)
    expect(binding(scope, "A::Leaf")).to eq(name: nil, kind: :undecided)
  end

  it "is undecided behind an RBS-only mixin whose own ancestry may own the name" do
    sig = "module Deep\n  LIMIT: Integer\nend\nmodule Shapes\n  include Deep\nend\n"
    made = project("class LIMIT; end\nclass Drawing\n  include Shapes\nend\n", sig: sig)
    scope = made.scope_in("Drawing", instance: true)

    expect(binding(scope, "LIMIT")).to eq(name: nil, kind: :undecided)
    expect(binding(scope, "LIMIT", rooted: true)).to eq(name: "LIMIT", kind: :project_class)
  end

  it "answers the name only where the ladder, asked for it alone, gives the type it gave for the reference" do
    scope = project("module A\n  class Foo; end\nend\n").scope_in("A")
    type = Rigor::Reflection.resolve_constant_type("Foo", scope: scope)

    expect(type).to eq(Rigor::Type::Combinator.singleton_of("A::Foo"))
    expect(binding(scope, "Foo")).to eq(name: "A::Foo", kind: :project_class)
    allow(Rigor::Reflection).to receive(:resolve_constant_type).and_call_original
    allow(Rigor::Reflection).to receive(:resolve_constant_type).with("Foo", scope: scope, rooted: false)
                                                               .and_return(Rigor::Type::Combinator.singleton_of("Other"))
    expect(binding(scope, "Foo")).to eq(name: nil, kind: :undecided)
  end

  it "keeps no state on the thread" do
    scope = project("class Foo; end\n").scope_in
    before = Thread.current.keys
    binding(scope, "Foo")

    expect(Thread.current.keys - before).to eq([])
  end
end
