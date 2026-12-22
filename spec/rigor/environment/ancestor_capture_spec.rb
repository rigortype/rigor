# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #4081 — a method's own type variable that an ancestor's substitution put the class's name under is renamed
# apart, or read as `untyped` where it cannot be. The end-to-end rows are in
# `spec/integration/fixtures/method_type_var_shadowing/`.
RSpec.describe Rigor::Environment::AncestorCapture do
  let(:dir) { Dir.mktmpdir }
  let(:loader) do
    File.write(File.join(dir, "capture.rbs"), rbs)
    Rigor::Environment::RbsLoader.new(signature_paths: [dir])
  end
  let(:rbs) do
    <<~RBS
      module CapturePick[A]
        def pick: [U] (A) -> [A, U]
        def high: [U, V < Array[A]] (U) -> V
        def bounded: [U, V < Numeric] (U, V) -> [A, U, V]
        def taken: [U, U_own] (A, U_own) -> [A, U, U_own]
      end

      class CaptureHost[U]
        include CapturePick[U]
        attr_reader reader: U
      end

      class CapturePlain[Q]
        include CapturePick[Q]
      end

      # The module's parameter is spelled differently in the reopening that declares the member.
      module CaptureReopened[A]
      end

      module CaptureReopened[B]
        def reopened: [U] (B) -> [B, U]
      end

      class CaptureReopenedHost[U]
        include CaptureReopened[U]
      end

      interface _CapturePick[A]
        def pick: [U] (A) -> [A, U]
      end

      interface _CaptureSubPick[U]
        include _CapturePick[U]
      end

      module CaptureViaInterface[A]
        include _CapturePick[A]
      end

      class CaptureInterfaceHost[U]
        include CaptureViaInterface[U]
      end

      class CaptureBase[X]
        include CapturePick[Integer]
      end

      # `CapturePick` is an ancestor twice, with two argument lists.
      class CaptureTwice[U] < CaptureBase[U]
        include CapturePick[U]
      end

      class CaptureCtor[T]
        def initialize: (T) -> void
        alias self.build self.new
      end

      # An overload added on top of an accessor, which has no overloads of its own.
      class CaptureAccessor[U]
        attr_reader reader: U
        def reader: [W] (W) -> W
                  | ...
      end

      class CaptureAliased[U]
        include CapturePick[U]
        alias picked pick
        alias again picked
        attr_reader reader: U
      end

      class CaptureAliasedSub[U] < CaptureAliased[U]
      end

      module CaptureSelfTyped[U] : CapturePick[U]
        alias picked pick
      end

      # A `...` overload over an alias: written above the class that aliases it again, and in the class itself.
      module CaptureTag[X]
        def tag: [W] (W) -> [X, W]
      end

      class CaptureTagBase[A]
        include CaptureTag[Symbol]
        alias other tag
      end

      class CaptureTagMid[W] < CaptureTagBase[W]
        def other: [K] (K, K) -> [W, K]
                 | ...
      end

      class CaptureTagLeaf[K] < CaptureTagMid[K]
        alias mark other
      end

      class CaptureSame[W]
        include CapturePick[W]
        alias sel pick
        def sel: [U] (W, U) -> [W, U]
               | ...
      end

      class CaptureSameLeaf[U] < CaptureSame[U]
      end

      class CaptureItem[A]
        attr_reader item: A
      end

      class CaptureItemMore[W] < CaptureItem[W]
        def item: [U] (U) -> [W, U]
                | ...
      end

      class CaptureItemLeaf[U] < CaptureItemMore[U]
        alias thing item
      end

      # The reopening spells the parameter differently from the declaration that the alias's members are read with.
      class CaptureReAliased[U]
        include CapturePick[U]
      end

      class CaptureReAliased[V]
        alias picked pick
      end

      # The self types reach `_CapturePick` twice, once through the other self type.
      # RBS 3.x leaves these modules' parameters unsubstituted, so they are spelled as the method's variable: the
      # repair then has a capture to undo on either line.
      module CaptureStore[U]
        include _CapturePick[Array[U]]
      end

      module CaptureNarrow[U] : _CapturePick[U], CaptureStore[U]
        alias picked pick
      end

      # A module parameter spelled as the first fresh name would be.
      module CaptureNamed[U_own]
        def named: [U] (U) -> [U_own, U]
      end

      class CaptureNamedHost[U]
        include CaptureNamed[U]
      end

      # Two classes that share `marked`'s method object, one of which reaches `_CaptureTag` a second time.
      interface _CaptureTag[A]
        def itag: [U] (U) -> [A, U]
      end

      module CaptureUses[U]
        include _CaptureTag[Array[U]]
        alias marked itag
      end

      class CaptureOne[U]
        include CaptureUses[U]
      end

      class CaptureBoth[U]
        include CaptureUses[U]
        include _CaptureTag[U]
      end

      # A class that writes what its module's self type asks for, and one that includes a narrower one.
      module CaptureChooser[U] : _CapturePick[U | nil]
        alias chosen pick
      end

      class CaptureGood[U]
        include CaptureChooser[U]
        def pick: [W] (W) -> [U | nil, W]
      end

      class CaptureSure[U]
        include CaptureChooser[U]
        include _CapturePick[U]
      end

      # A self type of a self type.
      module CaptureInner[U] : _CapturePick[Array[U]]
        alias got pick
      end

      module CaptureOuter[U] : CaptureInner[U], _CapturePick[U]
      end

      # A direct include beside a self type that carries the same module's method with other arguments.
      module CaptureCarried[A]
        def carried: [U] (U) -> [A, U]
      end

      class CaptureCarrier[U]
        include CaptureCarried[Array[U]]
        alias q carried
      end

      module CaptureDirect[U] : CaptureCarrier[U]
        include CaptureCarried[U]
      end

      # A cycle of self types.
      module CaptureRingA[U] : CaptureRingB[U]
      end

      module CaptureRingB[U] : CaptureRingA[U]
      end

      class CaptureRingHost[U]
        include CapturePick[U]
        include CaptureRingA[U]
      end

      module CaptureTwo[A, B]
        def two: [U] (U) -> [A, B, U]
        def half: [U, W] (A, U, W) -> W
      end

      class CaptureCrowded[U, U_own]
        include CaptureTwo[U, U_own]
      end

      class CaptureSecond[U, W]
        include CaptureTwo[U, W]
      end

      module CaptureMore[A]
        def more: [U] (U, A) -> U
                | ...
      end

      class CaptureDoubledRoot
        def more: () -> void
      end

      class CaptureDoubledBase[U] < CaptureDoubledRoot
        include CaptureMore[U]
      end

      class CaptureDoubled[U] < CaptureDoubledBase[U]
        include CaptureMore[U]
      end
    RBS
  end

  after { FileUtils.remove_entry(dir) }

  def types(definition_method) = definition_method.method_types.map(&:to_s)

  def instance(class_name, name) = types(loader.instance_method(class_name: class_name, method_name: name))

  it "renames the method's variable and keeps the class's argument" do
    expect(instance("CaptureHost", :pick)).to eq(["[U_own] (U) -> [ U, U_own ]"])
  end

  it "keeps a bound on a variable beside the renamed one" do
    expect(instance("CaptureHost", :bounded))
      .to eq(["[U_own, V < ::Numeric] (U_own, V) -> [ U, U_own, V ]"])
  end

  it "picks a fresh name the declaration does not already use" do
    expect(instance("CaptureHost", :taken)).to eq(["[U_own_, U_own] (U, U_own) -> [ U, U_own_, U_own ]"])
  end

  it "answers the built method itself when nothing was captured" do
    built = loader.instance_definition("CapturePlain").methods[:pick]

    expect(loader.instance_method(class_name: "CapturePlain", method_name: :pick)).to equal(built)
  end

  it "substitutes the parameters a reopening declaration spells" do
    expect(instance("CaptureReopenedHost", :reopened)).to eq(["[U_own] (U) -> [ U, U_own ]"])
  end

  it "reads an interface mixin's arguments through the module that includes it" do
    expect(instance("CaptureInterfaceHost", :pick)).to eq(["[U_own] (U) -> [ U, U_own ]"])
  end

  it "reads the parameter as untyped where the module is an ancestor with two argument lists" do
    expect(instance("CaptureTwice", :pick)).to eq(["[U_own] (untyped) -> [ untyped, U_own ]"])
  end

  it "reads the parameter as untyped on an interface's member" do
    expect(types(loader.interface_method("_CaptureSubPick", :pick))).to eq(["[U_own] (untyped) -> [ untyped, U_own ]"])
  end

  it "leaves a singleton method as built, an alias of `.new` included" do
    built = loader.singleton_definition("CaptureCtor").methods[:build]

    expect(loader.singleton_method(class_name: "CaptureCtor", method_name: :build)).to equal(built)
  end

  it "reads a member without type parameters of its own as built" do
    built = loader.instance_definition("CaptureHost").methods[:reader]

    expect(loader.instance_method(class_name: "CaptureHost", method_name: :reader)).to equal(built)
  end

  it "reads an accessor beside a generic overload of it" do
    expect(instance("CaptureAccessor", :reader)).to eq(["[W] (W) -> W", "() -> U"])
  end

  it "rebuilds an alias with the parameters of the module the original is written in" do
    expect(instance("CaptureAliased", :picked)).to eq(["[U_own] (U) -> [ U, U_own ]"])
    expect(instance("CaptureAliased", :again)).to eq(["[U_own] (U) -> [ U, U_own ]"])
    expect(instance("CaptureAliasedSub", :again)).to eq(["[U_own] (U) -> [ U, U_own ]"])
  end

  it "reads a module's self type, an alias of its method included" do
    expect(instance("CaptureSelfTyped", :picked)).to eq(["[U_own] (U) -> [ U, U_own ]"])
  end

  it "takes the deepest method of an alias chain that holds the overload" do
    expect(instance("CaptureTagLeaf", :mark))
      .to eq(["[K_own] (K_own, K_own) -> [ K, K_own ]", "[W] (W) -> [ ::Symbol, W ]"])
    expect(instance("CaptureSameLeaf", :sel))
      .to eq(["[U_own] (U, U_own) -> [ U, U_own ]", "[U_own] (U) -> [ U, U_own ]"])
    expect(instance("CaptureItemLeaf", :thing)).to eq(["[U_own] (U_own) -> [ U, U_own ]", "() -> U"])
  end

  it "rebuilds an alias written in a reopening" do
    expect(instance("CaptureReAliased", :picked)).to eq(["[U_own] (U) -> [ U, U_own ]"])
  end

  it "reads the parameter as untyped where two self types reach the interface with two argument lists" do
    expect(instance("CaptureNarrow", :picked)).to eq(["[U_own] (untyped) -> [ untyped, U_own ]"])
  end

  it "answers each class that shares a method object from its own ancestors, in either order" do
    other = Rigor::Environment::RbsLoader.new(signature_paths: [dir])
    {
      marked: { "CaptureOne" => "::Array[U]", "CaptureBoth" => "untyped" },
      chosen: { "CaptureGood" => "U | nil", "CaptureSure" => "untyped" }
    }.each do |method_name, hosts|
      # Only the lazy builder line shares one object between the two, which is what the memo key has to survive.
      if Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.3")
        shared = hosts.keys.map { |n| loader.instance_definition(n).methods[method_name] }
        expect(shared.uniq(&:object_id).size).to eq(1)
      end
      asked = hosts.keys.to_h { |n| [n, instance(n, method_name).first[/-> \[ (.+), U_own \]/, 1]] }
      reversed = hosts.keys.reverse.to_h do |n|
        [n, types(other.instance_method(class_name: n, method_name: method_name)).first[/-> \[ (.+), U_own \]/, 1]]
      end

      expect([asked, reversed]).to eq([hosts, hosts])
    end
  end

  it "declines where an included interface and a module's self type give two argument lists" do
    expect(instance("CaptureGood", :chosen)).to eq(["[U_own] (U | nil) -> [ U | nil, U_own ]"])
    expect(instance("CaptureSure", :chosen)).to eq(["[U_own] (untyped) -> [ untyped, U_own ]"])
  end

  it "follows a self type of a self type" do
    expect(instance("CaptureOuter", :got)).to eq(["[U_own] (untyped) -> [ untyped, U_own ]"])
  end

  it "does not let a direct include answer over a self type that gives other arguments" do
    expect(instance("CaptureDirect", :q)).to eq(["[U_own] (U_own) -> [ untyped, U_own ]"])
  end

  it "never walks a cycle of self types, which RBS refuses for the class that includes it" do
    expect(loader.instance_method(class_name: "CaptureRingHost", method_name: :pick)).to be_nil
  end

  # The loader cannot yet load a signature set that declares one, so the walk is asked directly.
  it "skips a singleton self type, which passes no arguments" do
    skip "requires rbs 4.3+" unless RBS::AST::Declarations::Module.const_defined?(:SingletonSelf)

    env = RBS::Environment.new
    buffer, directives, decls = RBS::Parser.parse_signature(RBS::Buffer.new(name: "s.rbs", content: <<~RBS))
      class Object < BasicObject
      end
      class BasicObject
      end
      class Held
      end
      module OverSingleton : singleton(Held)
      end
    RBS
    env.add_source(RBS::Source::RBS.new(buffer, directives, decls))
    env = env.resolve_type_names
    capture = described_class.new(nil, env, RBS::DefinitionBuilder::AncestorBuilder.new(env: env))
    name = RBS::TypeName.parse("::OverSingleton")
    ancestor = RBS::Definition::Ancestor::Instance.new(name: name, args: [], source: nil)

    expect(capture.send(:indirect_ancestors, ancestor, Set.new)).to eq([])
  end

  it "counts a capture that only an upper bound holds" do
    expect(instance("CaptureHost", :high)).to eq(["[U_own, V < ::Array[U]] (U_own) -> V"])
  end

  it "counts a capture that only a lower bound holds" do
    skip "requires rbs 4.x, which parses a lower bound" unless RBS::AST::TypeParam.method_defined?(:lower_bound_type)

    File.write(File.join(dir, "lower.rbs"), <<~RBS)
      module CaptureLow[A]
        def low: [U, V > Array[A]] (U) -> V
      end

      class CaptureLowHost[U]
        include CaptureLow[U]
      end
    RBS

    expect(instance("CaptureLowHost", :low)).to eq(["[U_own, V > ::Array[U]] (U_own) -> V"])
  end

  it "picks a fresh name the class's arguments do not use, so the substitution cannot capture it" do
    expect(instance("CaptureCrowded", :two)).to eq(["[U_own_] (U_own_) -> [ U, U_own, U_own_ ]"])
  end

  it "picks a fresh name the module's parameters do not use" do
    expect(instance("CaptureNamedHost", :named)).to eq(["[U_own_] (U_own_) -> [ U, U_own_ ]"])
  end

  it "renames a method variable the class's arguments mention beside a captured one" do
    expect(instance("CaptureSecond", :half)).to eq(["[U_own, W_own] (U, U_own, W_own) -> W_own"])
  end

  it "reads each run of a `...` member mixed in twice from its own declared arm" do
    expect(instance("CaptureDoubled", :more))
      .to eq(["[U_own] (U_own, U) -> U_own", "[U_own] (U_own, U) -> U_own", "() -> void"])
  end

  it "answers nil for a method the class does not declare" do
    expect(loader.instance_method(class_name: "CaptureHost", method_name: :nothing_here)).to be_nil
  end

  # The loader's answer for a method type must be the one RBS builds when the method's variables are spelled like
  # nothing else, which no substitution can capture. Each shape is written twice from one template, `%<x>s` and
  # `%<y>s` standing for the method's variables, and the two answers must agree up to the variables' names.
  describe "against hand-renamed declarations" do
    let(:names) { %w[A B U] }
    let(:pairs) { names.permutation(2).to_a }

    # Every parameter spelling of a two-level hierarchy, against every spelling of the method's two variables.
    let(:shapes) do
      pairs.product(pairs, pairs).each_with_index.map do |((p, q), (r, s), (x, y)), i|
        { x: x, y: y, source: <<~RBS, methods: methods_of(i) }
          module Many#{i}[K, V]
            def many: [%<x>s, %<y>s < Array[K]] (%<x>s, %<y>s, V) -> [K, V, %<x>s, %<y>s]
          end
          class Mid#{i}[#{p}, #{q}]
            include Many#{i}[#{p}, #{q}]
            alias other many
          end
          class Leaf#{i}[#{r}, #{s}] < Mid#{i}[#{r}, #{s}]
          end
          class Swap#{i}[#{r}, #{s}] < Mid#{i}[#{s}, Array[#{r}]]
          end
          class Over#{i}[K, V] < Mid#{i}[K, V]
            def other: [%<x>s, %<y>s] (%<x>s, %<y>s) -> [K, V, %<x>s, %<y>s]
                     | ...
          end
          class Far#{i}[#{r}, #{s}] < Over#{i}[#{r}, #{s}]
            alias mark other
          end
          interface _Put#{i}[K, V]
            def put: [%<x>s, %<y>s] (%<x>s, %<y>s, V) -> [K, V, %<x>s, %<y>s]
          end
          module Through#{i}[#{p}, #{q}] : _Put#{i}[#{p}, #{q}]
            alias through put
          end
        RBS
      end
    end

    def methods_of(index)
      inherited = %w[Mid Leaf Swap Over].to_h { |name| ["#{name}#{index}", %i[many other]] }
      inherited.merge("Far#{index}" => %i[many other mark], "Through#{index}" => %i[through])
    end

    def loader_for(name, sources)
      path = File.join(dir, name)
      Dir.mkdir(path)
      File.write(File.join(path, "shapes.rbs"), sources.join)
      Rigor::Environment::RbsLoader.new(signature_paths: [path])
    end

    # The method's variables renamed by their place, so only which slot holds which is compared.
    def canonical(method_type)
      fresh = method_type.type_params.each_index.map { |index| :"Canon#{index}" }
      renames = RBS::Substitution.build(method_type.type_param_names, RBS::Types::Variable.build(fresh))
      params = RBS::AST::TypeParam.rename(method_type.type_params, new_names: fresh)
      block = method_type.block&.sub(renames)
      RBS::MethodType.new(type_params: params, type: method_type.type.sub(renames), block: block, location: nil).to_s
    end

    def answers(loader, shape)
      shape[:methods].flat_map do |class_name, method_names|
        method_names.map do |method_name|
          loader.instance_method(class_name: class_name, method_name: method_name).method_types.map { |t| canonical(t) }
        end
      end
    end

    it "answers each shape as the hand-renamed declaration does" do
      written = loader_for("written", shapes.map { |shape| format(shape[:source], x: shape[:x], y: shape[:y]) })
      renamed = loader_for("renamed", shapes.map { |shape| format(shape[:source], x: "Own0", y: "Own1") })
      differing = shapes.reject { |shape| answers(written, shape) == answers(renamed, shape) }

      expect(differing.first(3).map { |shape| [shape[:x], shape[:y], answers(written, shape)] }).to be_empty
    end
  end
end
