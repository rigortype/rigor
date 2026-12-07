# frozen_string_literal: true

require "rigor"
require "rigor/rbs_extended"
require "tmpdir"

# Issue #3795 — a class name in a `rigor:v1:` payload resolves where the annotated member is declared, as RBS resolves
# the signature beside it, and a name that resolves to no class, or to two, makes the directive unresolved.
RSpec.describe Rigor::RbsExtended::PayloadNames do
  def with_environment(rbs)
    Dir.mktmpdir("rigor-payload-names-spec-") do |dir|
      File.write(File.join(dir, "fixture.rbs"), rbs)
      loader = Rigor::Environment::RbsLoader.new(signature_paths: [dir])
      reporter = Rigor::RbsExtended::Reporter.new
      yield Rigor::Environment.new(rbs_loader: loader, rbs_extended_reporter: reporter), loader, reporter
    end
  end

  def return_override(rbs, class_name, method_name, singleton: false)
    with_environment(rbs) do |environment, loader, reporter|
      method_def = if singleton
                     loader.singleton_method(class_name: class_name, method_name: method_name)
                   else
                     loader.instance_method(class_name: class_name, method_name: method_name)
                   end
      type = Rigor::RbsExtended.read_return_type_override(method_def, environment: environment)
      return [type&.describe, reporter.unresolved_payloads.map(&:payload)]
    end
  end

  let(:shadowed) do
    <<~RBS
      class Inner
      end
      module Outer
        class Inner
        end
      end
    RBS
  end

  it "resolves a relative name through the nesting of the declaration holding the member" do
    rbs = "#{shadowed}module Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Inner]}\n    " \
          "def hand: () -> Array[Inner]\n  end\nend\n"

    expect(return_override(rbs, "Outer::User", :hand)).to eq(["non-empty-array[Outer::Inner]", []])
  end

  it "resolves a compact `class Outer::User` as RBS does, without the enclosing `Outer`" do
    rbs = "#{shadowed}module Outer\nend\nclass Outer::User\n  %a{rigor:v1:return: non-empty-array[Inner]}\n  " \
          "def hand: () -> Array[Inner]\nend\n"

    expect(return_override(rbs, "Outer::User", :hand)).to eq(["non-empty-array[Inner]", []])
  end

  it "still resolves a name only the top level declares" do
    rbs = "class Solo\nend\nmodule Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Solo]}\n    " \
          "def hand: () -> Array[Solo]\n  end\nend\n"

    expect(return_override(rbs, "Outer::User", :hand)).to eq(["non-empty-array[Solo]", []])
  end

  it "reads a leading `::` as the top level" do
    rbs = "#{shadowed}module Outer\n  class User\n    %a{rigor:v1:return: App[json::value, ::Inner]}\n    " \
          "def hand: () -> untyped\n  end\nend\n"
    with_environment(rbs) do |environment, loader, _|
      method_def = loader.instance_method(class_name: "Outer::User", method_name: :hand)
      annotation = method_def.annotations.first

      expect(described_class.for(method_def, annotation, environment).resolve("::Inner")).to eq("Inner")
      expect(described_class.for(method_def, annotation, environment).resolve("Inner")).to eq("Outer::Inner")
    end
  end

  it "reads a singleton method's payload in its class's namespace" do
    rbs = "#{shadowed}module Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Inner]}\n    " \
          "def self.all: () -> Array[Inner]\n  end\nend\n"

    expect(return_override(rbs, "Outer::User", :all, singleton: true)).to eq(["non-empty-array[Outer::Inner]", []])
  end

  it "reads a member of a reopened class in the context of the declaration that holds it" do
    rbs = "#{shadowed}module Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Inner]}\n    " \
          "def nested: () -> Array[Inner]\n  end\nend\nclass Outer::User\n  " \
          "%a{rigor:v1:return: non-empty-array[Inner]}\n  def compact: () -> Array[Inner]\nend\n"

    expect(return_override(rbs, "Outer::User", :nested)).to eq(["non-empty-array[Outer::Inner]", []])
    expect(return_override(rbs, "Outer::User", :compact)).to eq(["non-empty-array[Inner]", []])
  end

  it "resolves a generic class head as well as its arguments" do
    rbs = "#{shadowed}module Outer\n  class Box[T]\n  end\n  class User\n    " \
          "%a{rigor:v1:return: non-empty-array[Box[Inner]]}\n    def boxes: () -> Array[Box[Inner]]\n  end\nend\n"

    expect(return_override(rbs, "Outer::User", :boxes)).to eq(["non-empty-array[Outer::Box[Outer::Inner]]", []])
  end

  it "reads a member an interface declares in the interface's namespace" do
    rbs = "#{shadowed}module Outer\n  interface _Handing\n    %a{rigor:v1:return: non-empty-array[Inner]}\n    " \
          "def hand: () -> Array[Inner]\n  end\nend\nclass User\n  include Outer::_Handing\nend\n"

    expect(return_override(rbs, "User", :hand)).to eq(["non-empty-array[Outer::Inner]", []])
  end

  it "reports a name nothing declares as unresolved instead of naming a class" do
    rbs = "class User\n  %a{rigor:v1:return: non-empty-array[Nope]}\n  def hand: () -> Array[untyped]\nend\n"

    expect(return_override(rbs, "User", :hand)).to eq([nil, ["rigor:v1:return: non-empty-array[Nope]"]])
  end

  it "reports a type parameter's name as unresolved, even when a class of that name exists" do
    rbs = "class T\nend\nclass Box[T]\n  %a{rigor:v1:return: non-empty-array[T]}\n  def all: () -> Array[T]\nend\n"

    expect(return_override(rbs, "Box", :all)).to eq([nil, ["rigor:v1:return: non-empty-array[T]"]])
  end

  it "reports a method type parameter's name as unresolved" do
    rbs = "class T\nend\nclass Box\n  %a{rigor:v1:return: non-empty-array[T]}\n  def all: [T] () -> Array[T]\nend\n"

    expect(return_override(rbs, "Box", :all)).to eq([nil, ["rigor:v1:return: non-empty-array[T]"]])
  end

  it "reports a name two declarations holding the member read differently as unresolved" do
    rbs = "#{shadowed}module Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Inner]}\n    " \
          "def hand: () -> Array[Inner]\n  end\nend\n"
    with_environment(rbs) do |environment, loader, reporter|
      method_def = loader.instance_method(class_name: "Outer::User", method_name: :hand)
      (context, decl), = described_class.contexts_and_declarations(
        loader.payload_names_state[:env].class_decls[RBS::TypeName.parse("::Outer::User")]
      )
      compact = [nil, context.last]
      allow(described_class).to receive(:contexts_and_declarations).and_return([[context, decl], [compact, decl]])

      expect(Rigor::RbsExtended.read_return_type_override(method_def, environment: environment)).to be_nil
      expect(reporter.unresolved_payloads.map(&:payload)).to eq(["rigor:v1:return: non-empty-array[Inner]"])
      expect(described_class.for(method_def, method_def.annotations.first, environment).resolve("Outer"))
        .to eq("Outer")
    end
  end

  it "resolves the class-name arm of a predicate and an assertion" do
    rbs = "#{shadowed}module Outer\n  class User\n    %a{rigor:v1:predicate-if-true x is Inner}\n    " \
          "%a{rigor:v1:assert y is Inner}\n    def check: (untyped x, untyped y) -> bool\n  end\nend\n"
    with_environment(rbs) do |environment, loader, _|
      method_def = loader.instance_method(class_name: "Outer::User", method_name: :check)

      expect(Rigor::RbsExtended.read_predicate_effects(method_def, environment: environment).map(&:class_name))
        .to eq(["Outer::Inner"])
      expect(Rigor::RbsExtended.read_assert_effects(method_def, environment: environment).map(&:class_name))
        .to eq(["Outer::Inner"])
    end
  end

  it "resolves a parameter override and an `App[…]` argument" do
    rbs = "#{shadowed}module Outer\n  class User\n    %a{rigor:v1:param: xs is non-empty-array[Inner]}\n    " \
          "def take: (Array[Inner] xs) -> void\n    %a{rigor:v1:return: App[json::value, Inner]}\n    " \
          "def app: () -> untyped\n  end\nend\n"
    with_environment(rbs) do |environment, loader, _|
      take = loader.instance_method(class_name: "Outer::User", method_name: :take)
      app = loader.instance_method(class_name: "Outer::User", method_name: :app)

      expect(Rigor::RbsExtended.param_type_override_map(take, environment: environment)[:xs].describe)
        .to eq("non-empty-array[Outer::Inner]")
      expect(Rigor::RbsExtended.parse_return_type_override(
        app.annotations.first.string,
        class_names: described_class.for(app, app.annotations.first, environment)
      ).args.map(&:class_name)).to eq(["Outer::Inner"])
    end
  end

  it "leaves a payload's class names as written without an RBS environment" do
    method_def = Struct.new(:annotations).new(
      [RBS::AST::Annotation.new(string: "rigor:v1:return: non-empty-array[Inner]", location: nil)]
    )

    expect(Rigor::RbsExtended.read_return_type_override(method_def, environment: nil).describe)
      .to eq("non-empty-array[Inner]")
  end
end
