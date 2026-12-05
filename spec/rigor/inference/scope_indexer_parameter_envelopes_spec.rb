# frozen_string_literal: true

require "spec_helper"
require "prism"
require "tmpdir"
require "rigor/inference/scope_indexer"

# Issue #992 — `Scope::DiscoveryIndex#discovered_parameter_envelopes`, as the declaration walk records it.
RSpec.describe "ScopeIndexer parameter envelopes (#992)" do
  let(:opaque) { Rigor::Source::ParameterEnvelope::OPAQUE }
  let(:module_mark) { Rigor::Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK }
  let(:dynamic_mark) { Rigor::Scope::DiscoveryIndex::ENVELOPE_DYNAMIC_MARK }

  def envelopes(source)
    Rigor::Inference::ScopeIndexer.build_methods_and_def_nodes(Prism.parse(source).value).fetch(2)
  end

  # Issue #3567 — a mixin call outside a method body on a receiver that is no constant and no lexical `self` mixes the
  # module into an object or a class no table names: the module takes the object-extended mark, and an argument
  # that names no constant marks `?`. A class's own mixins, and literals Ruby raises on, mark nothing.
  it "marks a module an object or an unnamed class mixes in outside a method body as object-extended" do
    mark = Rigor::Scope::DiscoveryIndex::ENVELOPE_OBJECT_EXTENDED_MARK
    table = envelopes(<<~RUBY)
      module Loud; end
      class Item; include Loud; end
      Item.prepend(Loud)
      item = Item.new
      item.extend(Loud)
      [Item].each { |k| k.prepend(Prepended) }
      item.singleton_class.include(Copy)
      item.extend(pick)
      list.include(:symbol)
      Item.singleton_class.include(Own)
    RUBY

    expect(table.select { |_owner, bucket| bucket.key?(mark) }.keys)
      .to contain_exactly("Loud", "Prepended", "Copy", "?")
    expect(envelopes("list.include(:symbol, 'string', 1)\n").select { |_owner, bucket| bucket.key?(mark) }).to be_empty
  end

  it "marks the enclosing module for self as the argument, and nothing for a constant receiver's mixin" do
    mark = Rigor::Scope::DiscoveryIndex::ENVELOPE_OBJECT_EXTENDED_MARK
    table = envelopes(<<~RUBY)
      class Item; end
      Item.prepend(Kept)
      module Mod
        [Item.new].each { |item| item.extend(self) }
      end
    RUBY

    expect(table.select { |_owner, bucket| bucket.key?(mark) }.keys).to eq(["Mod"])
  end

  it "records a def's envelope under [kind, name], on both sides of the class" do
    table = envelopes(<<~RUBY)
      class A
        def f(a, b = 1) = a
        def self.g(*r) = r
        class << self
          def h(x) = x
        end
      end
    RUBY
    expect(table.fetch("A")).to eq(
      %i[instance f] => [1, 2, false], %i[singleton g] => [0, nil, false], %i[singleton h] => [1, 1, false]
    )
  end

  it "records every other contribution the existence table sees as opaque, joined with the def" do
    table = envelopes(<<~RUBY)
      class A
        def f(a) = a
        attr_reader :f
        def g(a) = a
        alias h g
        define_method(:i) { |x| x }
        Point = Struct.new(:x)
      end
    RUBY
    expect(table.fetch("A")).to include(
      %i[instance f] => opaque, %i[instance g] => opaque, %i[singleton g] => opaque,
      %i[instance h] => opaque, %i[instance i] => opaque
    )
  end

  it "keeps a reopening with the same shape and makes a different one opaque" do
    expect(envelopes("class A\n  def f(a) = a\nend\nclass A\n  def f(b) = b\nend\n").fetch("A"))
      .to eq(%i[instance f] => [1, 1, false])
    expect(envelopes("class A\n  def f(a) = a\nend\nclass A\n  def f(a, b) = b\nend\n").fetch("A"))
      .to eq(%i[instance f] => opaque)
  end

  # Issue #1691 — Ruby 4.1's `autoload_relative`, like `autoload`, names a constant rather than a method.
  it "leaves the envelope table alone for an autoload or autoload_relative call" do
    table = envelopes(<<~RUBY)
      class A
        def f(a) = a
        autoload :Lazy, "lazy"
        autoload_relative :Later, "later"
      end
    RUBY
    expect(table.fetch("A")).to eq(%i[instance f] => [1, 1, false])
  end

  it "marks modules, and classes whose method table is rewritten beyond what a literal names" do
    table = envelopes(<<~RUBY)
      module M
      end
      N = Module.new do
        def x = 1
      end
      class A
        class_eval "def f = 1"
      end
      class B
        include Module.new
      end
      C.class_eval { def f = 1 }
    RUBY
    expect(table.fetch("M")).to eq(module_mark => opaque)
    expect(table.fetch("N")).to include(module_mark => opaque)
    expect(table.fetch("A")).to include(dynamic_mark => opaque)
    expect(table.fetch("B")).to include(dynamic_mark => opaque)
    # A constant-receiver eval block's defs attribute to the receiver, so `C#f` is a
    # literal def — no dynamic mark. The STRING eval form stays opaque (`A` above).
    expect(table.fetch("C")).to eq(%i[instance f] => [0, 0, false])
  end

  # Issue #2995 — a `send` of `include` / `prepend` / `extend` with constant (or `self`) arguments is the mixin call
  # the mixin walk records, so it marks nothing, as the bare call does; any other `send` still marks the class.
  it "marks a class's send of a mixin only where the bare mixin call would be marked" do
    table = envelopes(<<~RUBY)
      class A
        send(:include, M)
        self.public_send(:prepend, M)
        __send__(:extend, M, self)
      end
      class B
        send(:include, helper)
      end
      class C
        send(:define_method, :x) { 1 }
      end
      class D
        send(name, M)
      end
    RUBY
    expect(table.fetch("A", {})).not_to include(dynamic_mark)
    expect(table.fetch("B")).to include(dynamic_mark => opaque)
    expect(table.fetch("C")).to include(dynamic_mark => opaque)
    expect(table.fetch("D")).to include(dynamic_mark => opaque)
  end

  # Issue #1749 — a `refine X do … end` in a module's singleton method refines X for the module, so X is marked refined
  # (every name its spelling can denote) as one in the module's body marks it; a computed target and an instance method
  # name no class, and a plain class's method has no `refine` (#1689).
  it "marks the class a refine in a module's singleton method refines, as one in the module body does" do
    refined = Rigor::Scope::DiscoveryIndex::ENVELOPE_REFINED_MARK
    from_body = envelopes("module M\n  refine(String) { def a = 1 }\nend\n")
    from_def = envelopes("module M\n  def self.setup = refine(String) { def a = 1 }\nend\n")
    from_singleton = envelopes("module M\n  class << self\n    def setup = refine(String) { def a = 1 }\n  end\nend\n")

    marks = from_body.slice("M::String", "String")

    expect(marks).to eq("M::String" => { refined => opaque }, "String" => { refined => opaque })
    expect(from_def.slice("M::String", "String")).to eq(marks)
    expect(from_singleton.slice("M::String", "String")).to eq(marks)
    [
      "module M; def self.setup(k) = refine(k) { def a = 1 }; end",
      "module M; def setup = refine(String) { def a = 1 }; end",
      "class C; def self.setup = refine(String) { def a = 1 }; end"
    ].each do |source|
      expect(envelopes(source).keys).not_to include("String"), source
    end
  end

  it "adds the project-wide key only on a whole-project pass" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "a.rb")
      File.write(path, "class A\n  def f(a) = a\nend\n")
      index = Rigor::Inference::ScopeIndexer.discovered_project_index_for_paths([path]).fetch(:def_index)
      expect(index.fetch(:parameter_envelopes)).to include(Rigor::Scope::DiscoveryIndex::ENVELOPE_PROJECT_WIDE => {})
    end
    expect(envelopes("class A\n  def f(a) = a\nend\n")).not_to have_key(Rigor::Scope::DiscoveryIndex::ENVELOPE_PROJECT_WIDE)
  end
end
