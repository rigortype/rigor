# frozen_string_literal: true

require "rigor"
require "rigor/rbs_extended"
require "tmpdir"

# Issue #3795 — a class name in a `rigor:v1:` payload resolves where the annotated member is declared, as RBS resolves
# the signature beside it (the file's `use` clauses, then the lexical nesting), against the classes RBS declares and,
# with a scope, the project's source classes. A name no class answers to makes the directive unresolved.
RSpec.describe Rigor::RbsExtended::PayloadNames do
  def with_environment(rbs)
    Dir.mktmpdir("rigor-payload-names-spec-") do |dir|
      File.write(File.join(dir, "fixture.rbs"), rbs)
      loader = Rigor::Environment::RbsLoader.new(signature_paths: [dir])
      reporter = Rigor::RbsExtended::Reporter.new
      yield Rigor::Environment.new(rbs_loader: loader, rbs_extended_reporter: reporter), loader, reporter
    end
  end

  # A scope stand-in carrying only the project's source-declared classes, which is all {PayloadNames} reads off one.
  def source_scope(*names)
    Struct.new(:names) { def declared_class?(name) = names.include?(name) }.new(names.freeze)
  end

  def return_override(rbs, class_name, method_name, singleton: false, scope: source_scope)
    with_environment(rbs) do |environment, loader, reporter|
      method_def = if singleton
                     loader.singleton_method(class_name: class_name, method_name: method_name)
                   else
                     loader.instance_method(class_name: class_name, method_name: method_name)
                   end
      type = Rigor::RbsExtended.read_return_type_override(method_def, environment: environment, scope: scope)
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

  it "reports a name neither RBS nor the project's source declares as unresolved instead of naming a class" do
    rbs = "class User\n  %a{rigor:v1:return: non-empty-array[Nope]}\n  def hand: () -> Array[untyped]\nend\n"

    expect(return_override(rbs, "User", :hand)).to eq([nil, ["rigor:v1:return: non-empty-array[Nope]"]])
  end

  it "keeps a name no signature declares as written when no scope is in reach, as before #3795" do
    rbs = "class User\n  %a{rigor:v1:return: non-empty-array[Nope]}\n  def hand: () -> Array[untyped]\nend\n"

    expect(return_override(rbs, "User", :hand, scope: nil)).to eq(["non-empty-array[Nope]", []])
  end

  it "resolves a class only the project's Ruby source declares, nearest first" do
    rbs = "module Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Widget]}\n    " \
          "def all: () -> Array[untyped]\n  end\nend\n"

    expect(return_override(rbs, "Outer::User", :all, scope: source_scope("Widget", "Outer::Widget")))
      .to eq(["non-empty-array[Outer::Widget]", []])
    expect(return_override(rbs, "Outer::User", :all, scope: source_scope("Widget")))
      .to eq(["non-empty-array[Widget]", []])
  end

  it "lets a nearer source class shadow a farther RBS-declared one" do
    rbs = "class Widget\nend\nmodule Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Widget]}\n    " \
          "def all: () -> Array[untyped]\n  end\nend\n"

    expect(return_override(rbs, "Outer::User", :all, scope: source_scope("Outer::Widget")))
      .to eq(["non-empty-array[Outer::Widget]", []])
  end

  it "resolves a qualified name's first segment lexically, then requires the rest under it, as Ruby does" do
    rbs = "#{shadowed}module Outer\n  module Lib\n  end\nend\nmodule Lib\n  class Item\n  end\nend\nmodule Outer\n  " \
          "class User\n    %a{rigor:v1:return: non-empty-array[Lib::Item]}\n    " \
          "def all: () -> Array[untyped]\n  end\nend\n"

    expect(return_override(rbs, "Outer::User", :all))
      .to eq([nil, ["rigor:v1:return: non-empty-array[Lib::Item]"]])
  end

  it "applies the declaration file's `use` clauses before the lexical lookup, as RBS does" do
    rbs = "use Lib::Item\nclass Item\nend\nmodule Lib\n  class Item\n  end\nend\nclass UseUser\n  " \
          "%a{rigor:v1:return: non-empty-array[Item]}\n  def items: () -> Array[Item]\nend\n"

    expect(return_override(rbs, "UseUser", :items)).to eq(["non-empty-array[Lib::Item]", []])
  end

  it "reads an annotation on an `alias` member in the alias's declaration" do
    rbs = "#{shadowed}module Outer\n  class Al\n    def list: () -> Array[Inner]\n    " \
          "%a{rigor:v1:return: non-empty-array[Inner]}\n    alias list3 list\n  end\nend\n"

    expect(return_override(rbs, "Outer::Al", :list3)).to eq(["non-empty-array[Outer::Inner]", []])
  end

  it "reads an annotation in the declaration of the member it is written on, beside an overloading reopening" do
    rbs = "#{shadowed}module Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Inner]}\n    " \
          "def hand: () -> Array[Inner]\n  end\nend\nclass Outer::User\n  " \
          "def hand: (Integer) -> Array[::Inner] | ...\nend\n"

    expect(return_override(rbs, "Outer::User", :hand)).to eq(["non-empty-array[Outer::Inner]", []])
  end

  it "reports a type parameter's name as unresolved, even when a class of that name exists" do
    rbs = "class T\nend\nclass Box[T]\n  %a{rigor:v1:return: non-empty-array[T]}\n  def all: () -> Array[T]\nend\n"

    expect(return_override(rbs, "Box", :all)).to eq([nil, ["rigor:v1:return: non-empty-array[T]"]])
  end

  it "reports a method type parameter's name as unresolved" do
    rbs = "class T\nend\nclass Box\n  %a{rigor:v1:return: non-empty-array[T]}\n  def all: [T] () -> Array[T]\nend\n"

    expect(return_override(rbs, "Box", :all)).to eq([nil, ["rigor:v1:return: non-empty-array[T]"]])
  end

  # No declaration Rigor finds holds the member (stubbed: with real RBS one always does): the owner's name stands
  # in, read both nested and compact, and a name the two readings disagree on is not taken.
  it "falls back to the owner's name, nested and compact, when no declaration holds the member" do
    rbs = "#{shadowed}class User\n  %a{rigor:v1:return: non-empty-array[Inner]}\n  " \
          "def hand: () -> Array[Inner]\nend\n" \
          "module Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Inner]}\n    " \
          "def hand: () -> Array[Inner]\n  end\nend\n"
    with_environment(rbs) do |environment, loader, _|
      allow(described_class).to receive(:contexts_and_declarations).and_return([])
      top = loader.instance_method(class_name: "User", method_name: :hand)
      nested = loader.instance_method(class_name: "Outer::User", method_name: :hand)

      expect(Rigor::RbsExtended.read_return_type_override(top, environment: environment, scope: source_scope)
        .describe).to eq("non-empty-array[Inner]")
      expect(Rigor::RbsExtended.read_return_type_override(nested, environment: environment, scope: source_scope))
        .to be_nil
    end
  end

  # A defensive guard: with real RBS a member belongs to one declaration, so its readings agree. Stubbed to pin that
  # two readings that differ take neither.
  it "reports a name two readings of the member's declaration read differently as unresolved" do
    rbs = "#{shadowed}module Outer\n  class User\n    %a{rigor:v1:return: non-empty-array[Inner]}\n    " \
          "def hand: () -> Array[Inner]\n  end\nend\n"
    with_environment(rbs) do |environment, loader, reporter|
      method_def = loader.instance_method(class_name: "Outer::User", method_name: :hand)
      (nesting, decl), = described_class.contexts_and_declarations(
        loader.payload_names_state[:env].class_decls[RBS::TypeName.parse("::Outer::User")]
      )
      allow(described_class).to receive(:contexts_and_declarations)
        .and_return([[nesting, decl], [nesting.first(1), decl]])

      expect(Rigor::RbsExtended.read_return_type_override(method_def, environment: environment,
                                                                      scope: source_scope)).to be_nil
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
