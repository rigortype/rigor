# frozen_string_literal: true

require "spec_helper"

# Issue #2284 — a project singleton definer of a name `Module` / `Class` also declares (`def self.name`) answers a
# call on the class object, not the `Singleton[Object]` fallback's `Module#name -> String`: Ruby's singleton
# ancestry puts every project entry ahead of `Class`. Each example's comment is Ruby 4.0.5's value of the call.
RSpec.describe "a project singleton override of a Module method wins on the class object (#2284)", type: :runner do
  def dumps(source = nil, files: {})
    result = files.empty? ? analyze(source) : analyze(files: files)
    dumped = result.diagnostics.select { |d| d.qualified_rule == "dump.type" }
    dumped.map { |d| d.message.delete_prefix("dump_type: ") }
  end

  def undefined_methods(source)
    analyze(source).diagnostics.select { |d| d.qualified_rule == "call.undefined-method" }.map(&:message)
  end

  it "types the call from the class's own def self.name and reports nothing on the result" do
    expect(dumps(<<~RUBY)).to eq(%w[42 42 42])
      class Base2; def self.name = 42; end
      Rigor.dump_type(Base2.name) # 42
      Rigor.dump_type(Base2.new.class.name) # 42
      class Sub < Base2; end
      Rigor.dump_type(Sub.name) # 42, inherited
    RUBY
    expect(undefined_methods(<<~RUBY)).to eq([])
      class Base2; def self.name = 42; end
      Base2.name.even?
    RUBY
  end

  it "types the call from a class << self body, a module's def self.name and an extended module" do
    expect(dumps(<<~RUBY)).to eq(%w[43 44 45])
      class Cs; class << self; def name = 43; end; end
      module M1; def self.name = 44; end
      module N; def name = 45; end
      class Ce; extend N; end
      Rigor.dump_type(Cs.name) # 43
      Rigor.dump_type(M1.name) # 44
      Rigor.dump_type(Ce.name) # 45
    RUBY
  end

  it "keeps String where only the instance side defines the name, and where nothing does (controls)" do
    expect(dumps(<<~RUBY)).to eq(%w[String String])
      class Foo; def name = 1; end
      class Bar; end
      Rigor.dump_type(Foo.name) # "Foo"
      Rigor.dump_type(Bar.name.upcase) # "BAR"
    RUBY
  end

  # The instance side reaches `Kernel#inspect` / `#to_s`, never the class's singleton `def`.
  it "keeps String for an instance receiver of a class with singleton inspect / to_s defs" do
    expect(dumps(<<~RUBY)).to eq(%w[String String])
      class Gi; def self.inspect = 1; def self.to_s = 2; end
      Rigor.dump_type(Gi.new.inspect) # "#<Gi>"
      Rigor.dump_type(Gi.new.to_s) # "#<Gi>"
    RUBY
  end

  # A nearer class defining the name without a `def` is the method Ruby calls, so the farther `def` must not answer.
  it "types the call Dynamic when a nearer class defines the name without a def" do
    expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"] * 6)
      class B1; def self.name = nil; def self.to_s = nil; def self.foo = nil; end
      class S1 < B1; define_singleton_method(:name) { "s" }; end
      class S2 < B1; singleton_class.define_method(:name) { "s" }; end
      class S3 < B1; singleton_class.attr_reader :name; end
      class S4 < B1; define_singleton_method(:to_s) { "s" }; end
      class S5 < B1; define_singleton_method(:foo) { "s" }; end
      class S6 < B1; NAMES = %i[name].freeze; NAMES.each { |n| define_singleton_method(n) { "s" } }; end
      Rigor.dump_type(S1.name) # "s"
      Rigor.dump_type(S2.name) # "s"
      Rigor.dump_type(S3.name) # nil
      Rigor.dump_type(S4.to_s) # "s"
      Rigor.dump_type(S5.foo) # "s"
      Rigor.dump_type(S6.name) # "s", computed name
    RUBY
    expect(undefined_methods(<<~RUBY)).to eq([])
      class B1; def self.name = nil; end
      class S1 < B1; define_singleton_method(:name) { "s" }; end
      S1.name.upcase
    RUBY
  end

  # An `extend`ed module's `attr_*` or `define_method`, or its `extended` hook, defines the name Ruby calls ahead of
  # the superclass's `def`.
  it "types the call Dynamic when a nearer extended module defines the name without a def" do
    expect(dumps(<<~RUBY)).to eq((["Dynamic[top]"] * 4) + ["nil"])
      class Bo; def self.name = nil; end
      module Em; attr_reader :name; end
      class E1 < Bo; extend Em; @name = "x"; end
      module Ea; attr_accessor :name; end
      class E2 < Bo; extend Ea; self.name = "x"; end
      module Fw; def self.extended(b) = b.define_singleton_method(:name) { "x" }; end
      class E3 < Bo; extend Fw; end
      module Dm; define_method(:name) { "d" }; end
      class E4 < Bo; extend Dm; end
      module Plain; def other = 1; end
      class E5 < Bo; extend Plain; end
      Rigor.dump_type(E1.name) # "x"
      Rigor.dump_type(E2.name) # "x"
      Rigor.dump_type(E3.name) # "x"
      Rigor.dump_type(E4.name) # "d"
      Rigor.dump_type(E5.name) # nil
    RUBY
    expect(undefined_methods(<<~RUBY)).to eq([])
      class Bo; def self.name = nil; end
      module Em; attr_reader :name; end
      class E1 < Bo; extend Em; @name = "x"; end
      E1.name.upcase
    RUBY
  end

  # A module's `included` hook runs when the class includes it and may define the name on the class, ahead of the
  # superclass's `def` (#3373).
  it "types the call Dynamic when a nearer included module's hook may define the name" do
    expect(dumps(<<~RUBY)).to eq(["Dynamic[top]", "\"s\"", "Dynamic[top]", "Dynamic[top]"])
      class Dd; def self.dyn = "s"; end
      module Hk; def self.included(base) = base.define_singleton_method(:dyn) { 1 }; end
      class Ee < Dd; include Hk; end
      module Pl; def other = 1; end
      class Ff < Dd; include Pl; end
      class Gg < Dd; include Hk; prepend Hk; end
      class Hh < Dd; prepend Hk; end
      Rigor.dump_type(Ee.dyn) # 1
      Rigor.dump_type(Ff.dyn) # "s"
      Rigor.dump_type(Gg.dyn) # 1: `include Hk` runs `included` whatever a later `prepend` does
      Rigor.dump_type(Hh.dyn) # "s" in Ruby, but the mixin table cannot tell it from Gg's include + prepend
    RUBY
    expect(undefined_methods(<<~RUBY)).to eq([])
      class Dd; def self.dyn = "s"; end
      module Hk; def self.included(base) = base.define_singleton_method(:dyn) { 1 }; end
      class Ee < Dd; include Hk; end
      Ee.dyn.fdiv(2)
    RUBY
  end

  # #3373 — an `included` hook that only extends the includer defines no singleton method itself: the inherited
  # `def` and the hook-extended module keep typing their calls. The read stops at the `def`'s owner, so a hooked
  # module included at or above the owner does not withhold it.
  it "keeps the inherited def under an included hook that only extends, and at or above the owner" do
    expect(dumps(<<~RUBY)).to eq(["\"s\"", "\"b\"", "\"s\"", "\"s\"", "Dynamic[top]", "Dynamic[top]"])
      module Classic
        def self.included(base) = base.extend(ClassMethods)
        module ClassMethods; def build = "b"; end
      end
      class Dd; def self.dyn = "s"; end
      class Ee < Dd; include Classic; end
      module Hk; def self.included(base) = base.define_singleton_method(:dyn) { 1 }; end
      class Up; include Hk; end
      class Ow < Up; def self.dyn = "s"; end
      class Leaf < Ow; end
      module Dl; def self.included(base) = Registry.register(base); end
      class Ff < Dd; include Dl; end
      module Sp; def self.included(base) = super; end
      class Gg < Dd; include Sp; end
      Rigor.dump_type(Ee.dyn)
      Rigor.dump_type(Ee.build)
      Rigor.dump_type(Ow.dyn)
      Rigor.dump_type(Leaf.dyn)
      Rigor.dump_type(Ff.dyn) # the includer handed to another call may be defined on out of sight
      Rigor.dump_type(Gg.dyn) # `super` reaches a hook this file does not show
    RUBY
  end

  # #3373 — only a hook whose every statement mixes constants into its one required parameter is read as defining
  # nothing. A DSL call on the includer, an alias of it, a block-taking mixin call, or a hook whose includer is not
  # a sole required parameter may define the name.
  it "withholds the inherited def for every other included hook shape" do
    expect(dumps(<<~RUBY)).to eq(["\"s\"", *Array.new(6, "Dynamic[top]")])
      class Dd; def self.dyn = "s"; end
      module Cattr; def cattr(n) = define_singleton_method(n) { 1 }; end
      module Plain; def build = 1; end; module Two; def self.included(base); base.extend(Plain); base.extend(Enumerable); end; end
      class A0 < Dd; include Two; end
      module Dsl; def self.included(base); base.extend(Cattr); base.cattr(:dyn); end; end
      class A1 < Dd; include Dsl; end
      module Al; def self.included(base); b = base; b.define_singleton_method(:dyn) { 1 }; end; end
      class A2 < Dd; include Al; end
      module Sp; def self.included(*args) = args.first.define_singleton_method(:dyn) { 1 }; end
      class A3 < Dd; include Sp; end
      module Ev; def self.included(base) = eval("def base.dyn = 1"); end
      class A4 < Dd; include Ev; end
      module Bl; def self.included(base) = base.extend(Cattr) { 1 }; end
      class A5 < Dd; include Bl; end
      module Rv; def self.included(base) = base.extend(Module.new); end
      class A6 < Dd; include Rv; end
      Rigor.dump_type(A0.dyn) # only constants mixed into the includer
      Rigor.dump_type(A1.dyn)
      Rigor.dump_type(A2.dyn)
      Rigor.dump_type(A3.dyn)
      Rigor.dump_type(A4.dyn)
      Rigor.dump_type(A5.dyn)
      Rigor.dump_type(A6.dyn) # a module that is not a constant
    RUBY
  end

  # #3373 — a parameter default runs code on the includer before the body, so a hook with any parameter besides its
  # sole required one withholds even when its body only extends.
  it "withholds the inherited def when a hook's parameter default may define the name" do
    expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
      class Dd; def self.dyn = "s"; end
      module Cm; def made = 1; end
      module H2; def self.included(base, m = base.define_singleton_method(:dyn) { 1 }) = base.extend(Cm); end
      class E2 < Dd; include H2; end
      Rigor.dump_type(E2.dyn)
    RUBY
  end

  # #3373 — the includer reached through a keyword default, the rest parameter, a receiver `def`, or forwarded
  # arguments withholds as well.
  it "withholds the inherited def for the includer reached through other parameter and definition shapes" do
    expect(dumps(<<~RUBY)).to eq(Array.new(4, "Dynamic[top]"))
      class Dd; def self.dyn = "s"; end
      module Cm; def made = 1; end
      module Helper; def self.go(k) = k.define_singleton_method(:dyn) { 1 }; end
      module Kw; def self.included(base, k: base.define_singleton_method(:dyn) { 1 }) = base.extend(Cm); end
      class B1 < Dd; include Kw; end
      module Rs; def self.included(*a) = Helper.go(*a); end
      class B2 < Dd; include Rs; end
      module Rd; def self.included(base); def base.dyn = 1; end; end
      class B3 < Dd; include Rd; end
      module Fw; def self.included(...) = Helper.go(...); end
      class B4 < Dd; include Fw; end
      Rigor.dump_type(B1.dyn)
      Rigor.dump_type(B2.dyn)
      Rigor.dump_type(B3.dyn)
      Rigor.dump_type(B4.dyn)
    RUBY
  end

  # An `inherited` hook on an ancestor runs when the subclass is created and may define the name on it.
  it "reports nothing on a subclass whose ancestor's inherited hook may redefine the name" do
    expect(undefined_methods(<<~RUBY)).to eq([])
      class Top1; def self.name = nil; def self.inherited(s) = s.define_singleton_method(:name) { "x" }; end
      class Sh1 < Top1; end
      class Top2; def self.name = nil; def self.inherited(s) = (s.singleton_class.attr_accessor :name; s.name = "y"); end
      class Sh2 < Top2; end
      class Top3; def self.name = nil; def self.inherited(s); super; s.class_eval { def self.name = "z" }; end; end
      class Sh3 < Top3; end
      module Hk; def inherited(s) = s.define_singleton_method(:name) { "m" }; end
      class Top4; extend Hk; def self.name = nil; end
      class Sh4 < Top4; end
      module Hd; define_method(:inherited) { |s| s.define_singleton_method(:name) { "d" } }; end
      class Top5; extend Hd; def self.name = nil; end
      class Sh5 < Top5; end
      Sh1.name.upcase # "X"
      Sh2.name.upcase # "Y"
      Sh3.name.upcase # "Z"
      Sh4.name.upcase # "M"
      Sh5.name.upcase # "D"
    RUBY
  end

  it "keeps the def's type where no ancestor's inherited hook reaches the receiver (controls)" do
    expect(dumps(<<~RUBY)).to eq(%w[7 nil 7 8])
      class Top5; def self.name = 7; end
      class Sh5 < Top5; end
      class Top6; def self.name = nil; def self.inherited(s) = s.define_singleton_method(:name) { "x" }; end
      class Sh7 < Top5; def self.inherited(s) = super; end
      class TopO; def self.inherited(s) = s.define_singleton_method(:name) { "x" }; end
      class Own < TopO; def self.name = 8; end
      Rigor.dump_type(Sh5.name) # 7
      Rigor.dump_type(Top6.name) # nil, the hook's own class is not created by it
      Rigor.dump_type(Sh7.name) # 7, its own hook runs for its subclasses only
      Rigor.dump_type(Own.name) # 8, its own def replaces what the hook defined
    RUBY
  end

  # A contest farther than the `def`'s owner does not reach the call: the nearer `def` runs.
  it "keeps a nearer def's type when a farther class defines the name without a def" do
    expect(dumps(<<~RUBY)).to eq(["5"])
      class Top; end
      class Far < Top; define_singleton_method(:name) { "f" }; end
      class NearDef < Far; def self.name = 5; end
      Rigor.dump_type(NearDef.name) # 5
    RUBY
  end

  # The def may not run, so neither its type nor String alone is the answer.
  it "does not answer String alone for a def behind a condition" do
    expect(dumps(<<~RUBY)).to eq(["Dynamic[top]"])
      class Cond; def self.name = 46 if ENV["Q"]; end
      Rigor.dump_type(Cond.name) # "Cond" (Q unset)
    RUBY
  end

  it "resolves an override written in another file, and keeps a sibling's same-named override to its class" do
    expect(dumps(files: {
                   "base.rb" => "class Base3; def self.name = 42; end\n",
                   "other.rb" => "class Other3; def self.name = :other; end\n",
                   "sub.rb" => "class Sub3 < Base3; end\n",
                   "dyn.rb" => "class Dyn3 < Base3; define_singleton_method(:name) { \"d\" }; end\n",
                   "use.rb" => <<~RUBY
                     class Plain3; end
                     Rigor.dump_type(Base3.name) # 42
                     Rigor.dump_type(Sub3.name) # 42
                     Rigor.dump_type(Plain3.name) # "Plain3"
                     Rigor.dump_type(Dyn3.name) # "d"
                   RUBY
                 })).to eq(["42", "42", "String", "Dynamic[top]"])
  end
end
