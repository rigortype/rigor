# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/language_server"
require "rigor/configuration"
require "rigor/protection/discovery_seed"
require_relative "../../../support/ruby_run"
require_relative "../../../support/definition_position_witness"

# Issue #3564 (#143 S4) — the typed lane of `textDocument/definition`: a call with a receiver, an implicit-self call
# in a block or outside a `def`, and a self call in a `def` discovery files under no owner, answered from the
# receiver's type or the typed `self`.
RSpec.describe Rigor::LanguageServer::DefinitionProvider::TypedLane, :neutral_cwd do
  def ask(...) = DefinitionPositionWitness.ask(...)

  describe "a call with a receiver" do
    it "answers the def of the class a local's type names, and of an exact Foo.new" do
      source = "class C\n  def greet = 1\nend\nclass R\n  def run\n    c = C.new\n    c.greet\n  end\n  " \
               "def chained = C.new.greet\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(["a.rb:2"])
      expect(ask(source, "greet", nth: 2)).to eq(["a.rb:2"])
    end

    it "answers a class object's method on a constant, and an instance's on an explicit self" do
      source = "class C\n  def self.build = 1\n  def greet = 1\n  def run = self.greet\nend\nC.build\n"

      expect(ask(source, "build")).to eq(["a.rb:2"])
      expect(ask(source, "greet")).to eq(["a.rb:3"])
    end

    it "answers every member of a union" do
      source = "class C\n  def greet = 1\nend\nclass D\n  def greet = 2\nend\n" \
               "class R\n  def run = (ENV['Q'] ? C.new : D.new).greet\nend\n"

      expect(ask(source, "greet")).to eq(["a.rb:2", "a.rb:5"])
    end

    # `ty` — Ruby calls a union member's `method_missing` where it has no definer of the name; fix round 1 of #3701:
    # the answer is no `method_missing`, and the union drops no member.
    it "refuses a union whose member has no definer of the name, whatever method_missing it defines" do
      source = "class C\n  def greet = 1\nend\nclass Ghost\n  def method_missing(name, *) = 2\n  " \
               "def respond_to_missing?(*) = true\nend\nclass R\n  " \
               "def run = (ENV['Q'] ? C.new : Ghost.new).greet\nend\n"

      expect(ask(source, "greet")).to eq(:no_definer)
      expect(RubyRun.stdout("#{source}p R.new.run\n")).to eq("2\n")
    end

    it "lists a subclass's override of a class the project declares with no body" do
      source = "module Kernel\n  def greet = 0\nend\nclass Base\nend\nclass Sub < Base\n  def greet = 1\nend\n" \
               "class R\n  def run = (b = Base.new; b.greet)\nend\n"

      expect(ask(source, "greet", nth: 2)).to eq(["a.rb:2", "a.rb:7"])
    end

    it "refuses an explicit receiver's call that a subclass's private method or a top-level def may hide" do
      overridden = "class C\n  def greet = 1\nend\nclass Sub < C\n  private def greet = 2\nend\nclass R\n  " \
                   "def run = (c = C.new; c.greet)\nend\n"
      top = "def helper = 1\nclass C\nend\nclass R\n  def run = C.new.helper\nend\n"

      expect(ask(overridden, "greet", nth: 2)).to eq(:no_definer)
      expect(ask(top, "helper", nth: 1)).to eq(:no_definer)
      expect(ask(top.sub("class C\nend", "class C\n  def helper = 2\nend"), "helper", nth: 2)).to eq(["a.rb:3"])
    end

    it "refuses an explicit receiver's call to a private or protected method, which reaches method_missing" do
      source = "class C\n  def method_missing(name, *) = 1\n  private def greet = 2\n  protected def hello = 3\n  " \
               "def run = [greet, self.greet]\nend\nclass R\n  def run = [C.new.greet, C.new.hello]\nend\n"

      expect([ask(source, "greet", nth: 3), ask(source, "hello", nth: 1)]).to all(eq(:no_definer))
      expect(ask(source, "greet", nth: 2)).to eq(["a.rb:3"])
      expect(RubyRun.stdout("#{source}p R.new.run\n")).to eq("[1, 1]\n")
    end

    it "leaves nil out of a safe navigation, where a project method on nil would otherwise join" do
      source = "class NilClass\n  def greet = 0\nend\nclass C\n  def greet = 1\nend\nclass R\n  def run\n    " \
               "c = C.new if ENV['Q']\n    [c&.greet, c.greet, nil&.greet]\n  end\nend\n"

      expect(ask(source, "greet", nth: 2)).to eq(["a.rb:5"])
      expect(ask(source, "greet", nth: 3)).to eq(["a.rb:2", "a.rb:5"])
      expect(ask(source, "greet", nth: 4)).to eq(:no_definer)
    end

    it "refuses for nil without safe navigation, as for any member with no definer" do
      source = "class C\n  def greet = 1\nend\nclass R\n  def run\n    c = C.new if ENV['Q']\n    " \
               "[c&.greet, c.greet]\n  end\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(["a.rb:2"])
      expect(ask(source, "greet", nth: 2)).to eq(:no_definer)
    end

    it "answers Foo.new with a project self.new, else initialize, else the class's own sites" do
      expect(ask("class C\n  def self.new = super\nend\nC.new\n", "new")).to eq(["a.rb:2"])
      expect(ask("class C\n  def initialize = nil\nend\nC.new\n", "new")).to eq(["a.rb:2"])
      expect(ask("class Base\n  def initialize = nil\nend\nclass C < Base; end\nC.new\n", "new")).to eq(["a.rb:2"])
      expect(ask("class C\nend\nclass C\nend\nC.new\n", "new")).to eq(["a.rb:1", "a.rb:3"])
    end

    # Fix round 1 of #3701 (a10, a10g, a10h): a project `new` may build another class's instance.
    it "reads Foo.new as an instance of exactly Foo only where no project definer of a singleton new stands" do
      classes = "class Other\n  def greet = 2\nend\n"
      own = "#{classes}class Foo\n  def self.new(*) = Other.allocate\n  def greet = 1\nend\nFoo.new.greet\n"
      inherited = "#{classes}class Base\n  def self.new(*) = Other.allocate\nend\nclass Foo < Base\n  " \
                  "def greet = 1\nend\nFoo.new.greet\n"
      extended = "#{classes}module Factory\n  def new(*) = Other.allocate\nend\nclass Foo\n  extend Factory\n  " \
                 "def greet = 1\nend\nFoo.new.greet\n"
      plain = "#{classes}class Foo\n  def greet = 1\nend\nclass Sub < Foo\n  def greet = 3\nend\nFoo.new.greet\n"

      expect([own, inherited, extended].map { |source| ask(source, "greet") }).to all(eq(:opaque_receiver))
      expect(ask(plain, "greet")).to eq(["a.rb:5"])
    end

    # F-11 on Redmine: `IssueQuery#build_from_params` over `Query#build_from_params` for a receiver typed `Query`.
    it "lists what a project subclass defines ahead of the receiver's class, where the receiver may be one" do
      source = "class Base\n  def greet = 1\n  def run = self.greet\n  def lone = self.only_sub\nend\n" \
               "class Sub < Base\n  def greet = 2\n  def only_sub = 3\nend\nclass R\n  " \
               "def run = (b = Base.new; [b.greet, Base.new.greet])\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(["a.rb:2", "a.rb:7"])
      # The static class has no definer: a subclass's does not answer for it.
      expect(ask(source, "only_sub", nth: 0)).to eq(:no_definer)
      expect(ask(source, "greet", nth: 3)).to eq(["a.rb:2", "a.rb:7"])
      expect(ask(source, "greet", nth: 4)).to eq(["a.rb:2"])
    end

    it "refuses where a subclass may define the name out of the tables' sight" do
      source = "class Base\n  def greet = 1\n  def run = self.greet\nend\nclass Sub < Base\n  include SomeGem\nend\n"
      macro = "class Base\n  def name = 1\n  def run = self.name\nend\nclass Group < Base\n  " \
              "delegate :name, to: :inner\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(:external_unknown)
      expect(ask(macro, "name", nth: 1)).to eq(:site_unrecoverable)
    end

    it "widens no receiver whose value is of exactly its class: a constant, a literal" do
      constant = "class Base\n  def self.build = 1\nend\nclass Sub < Base\n  def self.build = 2\nend\nBase.build\n"
      literal = "class String\n  def shout = 1\nend\nclass Loud < String\n  def shout = 2\nend\n'x'.shout\n"

      expect(ask(constant, "build")).to eq(["a.rb:2"])
      expect(ask(literal, "shout")).to eq(["a.rb:2"])
    end

    it "reads a class object's descendants on the singleton side only" do
      source = "module Mixin\n  def self.build = 1\n  def self.run = self.build\nend\nclass D\n  extend Mixin\n  " \
               "def self.build = 2\nend\n"

      expect(ask(source, "build", nth: 1)).to eq(["a.rb:2"])
    end

    # F-11 on Redmine: `alias_attribute :name, :lastname` in `Group` ahead of `Principal#name`.
    it "refuses where a class macro names the method ahead of the def that would answer" do
      source = "class Base\n  def name = 1\nend\nclass Group < Base\n  delegate :name, to: :inner\nend\n" \
               "class R\n  def run = Group.new.name\nend\n"

      expect(ask(source, "name", nth: 2)).to eq(:site_unrecoverable)
      expect(ask(source.sub("Group.new", "Base.new"), "name", nth: 2)).to eq(["a.rb:2"])
    end

    it "reads a core class's own methods from its signature" do
      expect(ask("class R\n  def run = [1].each { 2 }\nend\n", "each")).to eq(:rbs_site_unavailable)
      expect(ask("class C\n  def greet = 1\nend\nclass R\n  def run = (ENV['Q'] ? C.new : 'x').upcase\nend\n",
                 "upcase")).to eq(:rbs_site_unavailable)
    end
  end

  describe "a self call the typed lane reads self for" do
    it "answers an implicit-self call in a block proved to run under its caller's self" do
      source = "class C\n  def greet = 1\n  def run = [1].each { greet }\n  " \
               "def twice = 2.times { [3].map { greet } }\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(["a.rb:2"])
      expect(ask(source, "greet", nth: 2)).to eq(["a.rb:2"])
    end

    it "answers both sides in a block of a def module_function covers, and refuses in another module's" do
      source = "module U\n  module_function\n  def helper = 1\n  def run = [1].each { helper }\nend\n"

      included = "#{source.sub("module_function\n", '')}class C\n  include U\nend\n"

      expect(ask(source, "helper", nth: 1)).to eq(["a.rb:3"])
      expect(ask(included, "helper", nth: 1)).to eq(:unknown_self)
    end

    it "answers both sides for self in a module that extends itself, explicit or in a block" do
      source = "module ES\n  extend self\n  def helper = 1\n  def self.helper = 2\n  def run = self.helper\n  " \
               "def each_run = [1].each { helper }\nend\n"

      expect(ask(source, "helper", nth: 2)).to eq(["a.rb:3", "a.rb:4"])
      expect(ask(source, "helper", nth: 3)).to eq(["a.rb:3", "a.rb:4"])
    end

    # The two lanes read a `def` `module_function` names alike: its other side's copy is the member reader's.
    it "reads the sides of a def module_function names, as the syntactic lane does" do
      source = "module U\n  def helper = 1\n  def run = [1].each { helper }\n  def direct = helper\n  " \
               "module_function :helper, :run, :direct\nend\n"

      expect([ask(source, "helper", nth: 1), ask(source, "helper", nth: 2)]).to eq(%i[site_unrecoverable] * 2)
    end

    # The coordinator's ruling in fix round 1 of #3701: a module's instance side is open.
    it "refuses a self call in a block of a module's instance method, whichever classes include it" do
      source = "module Helper\n  def greet = 1\n  def run = [1].each { greet }\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(:unknown_self)
      expect(ask("#{source}class View\n  include Helper\nend\n", "greet", nth: 1)).to eq(:unknown_self)
    end

    # Fix round 1 of #3701 (a8, a8e): `self` there is the singleton class, and a `Module` method answers.
    it "refuses a call in a class << self body" do
      source = "class Module\n  def greet = 1\nend\nclass C\n  def self.greet = 2\n  class << self\n    greet\n    " \
               "self.greet\n    def run = greet\n  end\nend\n"

      expect([ask(source, "greet", nth: 2), ask(source, "greet", nth: 3)]).to all(eq(:unknown_self))
      expect(ask(source, "greet", nth: 4)).to eq(["a.rb:5"])
    end

    it "lists a subclass's override for a self call in a block and in a class body" do
      source = "class Base\n  def greet = 1\n  def run = [1].each { greet }\n  def self.macro = 1\n  macro\nend\n" \
               "class Sub < Base\n  def greet = 2\n  def self.macro = 2\nend\n"

      expect(ask(source, "greet", nth: 1)).to eq(["a.rb:2", "a.rb:8"])
      expect(ask(source, "macro", nth: 1)).to eq(["a.rb:4", "a.rb:9"])
    end

    it "answers a class macro called in a class body" do
      expect(ask("class Base\n  def self.macro = 1\nend\nclass C < Base\n  macro\nend\n", "macro", nth: 1))
        .to eq(["a.rb:2"])
    end
  end

  describe "a refusal" do
    it "logs opaque_receiver for a Dynamic receiver, and for a union holding one" do
      expect(ask("class C\n  def greet = 1\nend\nclass R\n  def run(x) = x.greet\nend\n", "greet", nth: 1))
        .to eq(:opaque_receiver)
      expect(ask("class C\n  def greet = 1\nend\nclass R\n  def run(x) = (ENV['Q'] ? C.new : x).greet\nend\n",
                 "greet", nth: 1)).to eq(:opaque_receiver)
    end

    # `ty2` — the typer does not widen a local's type for what its own scope does to the object.
    it "logs opaque_receiver for a local its scope extends, opens the singleton class of, or defines a method on" do
      widenings = ["x.extend(Loud)", "class << x\n      def greet = 3\n    end", "def x.greet = 3",
                   "x.define_singleton_method(:greet) { 3 }", "x.singleton_class.include(Loud)",
                   "x.instance_eval { 3 }", "x.instance_exec { 3 }"]
      sources = widenings.map do |widening|
        "module Loud\n  def greet = 2\nend\nclass C\n  def greet = 1\nend\nclass R\n  def run\n    x = C.new\n    " \
          "#{widening}\n    x.greet\n  end\nend\n"
      end

      expect(sources.map { |source| ask(source, "x.greet", offset: 2) }).to all(eq(:opaque_receiver))
      expect(ask(sources.fetch(0).sub("x.greet", "x.itself.greet"), "greet", nth: -1)).to eq(:opaque_receiver)
      expect(ask(sources.fetch(0).sub("x.extend(Loud)", "y = 1"), "x.greet", offset: 2)).to eq(["a.rb:5"])
      # Another local extended beside it: a mixin into an object no constant names may reach any object, so every
      # typed answer of the project refuses (fix round 2 of #3701).
      expect(ask(sources.fetch(0).sub("x.extend(Loud)", "y = C.new\n    y.extend(Loud)"), "x.greet", offset: 2))
        .to eq(:opaque_receiver)
    end

    # `f2` of #3697's review, and fix round 1 of #3701: the typer reads a call's value from the static class's
    # `def`, and an instance variable's from the writes it sees.
    it "logs opaque_receiver for a receiver whose value comes from a call, or from an ivar written from one" do
      classes = "class Item\n  def label = 1\nend\nclass Other\n  def label = 2\nend\n"
      call = "#{classes}class Factory\n  def make = Item.new\n  def show = make.label\n  " \
             "def local = (made = make; made.label)\nend\nclass SubFactory < Factory\n  def make = Other.new\nend\n"
      ivar = "#{classes}class Box\n  def initialize = @item = Item.new\n  def show = @item.label\nend\n"

      expect([ask(call, "label", nth: 2), ask(call, "label", nth: 3), ask(ivar, "label", nth: 2)])
        .to all(eq(:opaque_receiver))
      # No subclass overrides `make`, and still the value is a call's.
      expect(ask(call.sub("def make = Other.new", "def other = 3"), "label", nth: 2)).to eq(:opaque_receiver)
    end

    it "answers an ivar every project write of which is a literal, unless a project file widens it" do
      source = "class Integer\n  def double = self * 2\nend\nclass Box\n  def initialize = @n = 1\n  " \
               "def show = @n.double\nend\n"

      expect(ask(source, "double", nth: 1)).to eq(["a.rb:2"])
      expect(ask(source.sub("@n = 1", "@n = rand(2)"), "double", nth: 1)).to eq(:opaque_receiver)
      expect(ask("#{source}class Other\n  def initialize = @n = rand(2)\nend\n", "double", nth: 1))
        .to eq(:opaque_receiver)
      expect(ask(source.sub("def show", "def wire = @n.send(:extend, Comparable)\n  def show"), "double", nth: 1))
        .to eq(:opaque_receiver)
      expect(ask({ "a.rb" => source, "b.rb" => "class Box\n  def wire = Comparable.send(:extend_object, @n)\nend\n" },
                 "double", nth: 1)).to eq(:opaque_receiver)
    end

    it "refuses an ivar the census says may be written out of the typer's sight" do
      source = "class Integer\n  def double = self * 2\nend\nclass Box\n  def initialize = @n = 1\n  " \
               "def show = @n.double\nend\n"
      writers = ["class Box\n  class_eval 'def reset = @n = 2'\nend\n",
                 "class Tool\n  def poke(box) = box.instance_variable_set(:@n, 'x')\nend\n",
                 "class Box\n  def load(k, v) = instance_variable_set(\"@\#{k}\", v)\nend\n",
                 "class SubBox < Box\n  def initialize = @n = 'x'\nend\n"]

      expect(writers.map { |writer| ask("#{source}#{writer}", "double", nth: 1) }).to all(eq(:opaque_receiver))
      # A class-level instance variable (the census records no write in a `def self.`), and a module's.
      singleton = "class Integer\n  def double = self * 2\nend\nclass Box\n  def self.show\n    @n = 1\n    " \
                  "@n.double\n  end\nend\n"
      expect(ask(singleton, "double", nth: 1)).to eq(:opaque_receiver)
      expect(ask(singleton.sub("class Box", "module Box").sub("def self.show", "def show"), "double", nth: 1))
        .to eq(:opaque_receiver)
    end

    it "logs opaque_receiver for a global variable, a block parameter and a constant holding an instance" do
      source = "class C\n  def greet = 1\nend\nOBJ = C.new\n$c = C.new\nclass R\n  " \
               "def run = [$c.greet, [C.new].each { |c| c.greet }, OBJ.greet]\nend\n"

      expect((1..3).map { |nth| ask(source, "greet", nth: nth) }).to all(eq(:opaque_receiver))
    end

    it "reads through the syntax that passes a value on to an exact Foo.new" do
      source = "class C\n  def greet = 1\nend\nclass R\n  def run(q)\n    " \
               "x = (q ? C.new : C.new) || (C.new rescue C.new)\n    " \
               "y = begin\n      C.new\n    rescue StandardError\n      C.new\n    end\n    " \
               "a = C.new\n    b = a\n    a = b\n    [x.greet, y.greet, (C.new).greet, a.greet]\n  end\nend\n"

      expect((1..4).map { |nth| ask(source, "greet", nth: nth) }).to all(eq(["a.rb:2"]))
    end

    it "logs opaque_receiver where one of the values it reads through is a call's" do
      head = "class C\n  def greet = 1\nend\nclass R\n  def make = C.new\n  def run(name)\n    "
      bodies = ["x = begin\n      C.new\n    rescue StandardError\n      make\n    end",
                "x = begin\n      C.new\n    rescue StandardError\n      nil\n    else\n      make\n    end",
                "x = C.new\n    x ||= make", "x = C.new\n    binding.local_variable_set(:x, make)",
                "x = C.new\n    x.send(name, Comparable)", "x = unless name\n      make\n    end",
                "x = C.new || make", "x = (y = make)", "x, y = make, 1"]

      expect(bodies.map { |body| ask("#{head}#{body}\n    x.greet\n  end\nend\n", "x.greet", offset: 2) })
        .to all(eq(:opaque_receiver))
    end

    it "logs unknown_self where a file the fold does not read spells the name and a holder" do
      base = "class V\n  def +(other) = 1\n  def greet = 1\n  def greet=(value)\n    value\n  end\n  " \
             "def run = [self + 1, self.greet]\n  def set\n    self.greet = 2\n  end\nend\n"
      outside = lambda do |test, needle, nth, offset = 0|
        ask({ "lib/v.rb" => base, "test/v_test.rb" => test }, needle, nth: nth, offset: offset, paths: ["lib"])
      end

      expect(outside.call("class FakeV < V\n  def +(other) = 2\nend\n", " + ", 0, 1)).to eq(:unknown_self)
      expect(outside.call("class FakeV < V\n  def greet = 2\nend\n", "greet", 2)).to eq(:unknown_self)
      expect(outside.call("class FakeV < V\n  attr_writer :greet\nend\n", "greet = 2", 0)).to eq(:unknown_self)
      expect(outside.call("class Other\n  attr_writer :greet\nend\n", "greet = 2", 0)).to eq(["lib/v.rb:4"])
      expect(outside.call("class Other\n  def greet = 2\nend\n", "greet", 2)).to eq(["lib/v.rb:3"])
    end

    # Fix round 3 of #3701: a hook's mixin lands on the classes that include the hook's owner, and refuses the
    # answers there where the mixed-in module may define the name.
    it "refuses where a hook mixes in a module that may define the name, on the classes that include the owner" do
      hook = ->(mixin) { "module Hooked\n  def self.included(base) = base.prepend(#{mixin})\nend\n" }
      call = "class C\n  include Hooked\n  def between?(a, b) = 1\n  def greet = 1\n  " \
             "def run = [between?(1, 2), greet]\nend\n"
      modules = { "Comparable" => "", "Hm" => "module Hm\n  include SomeGem\nend\n",
                  "Dm" => "module Dm\n  %i[greet].each { |n| define_method(n) { 2 } }\nend\n",
                  "Om" => "module Om\n  delegate :greet, to: :x\nend\n", "Missing" => "", "pick(base)" => "" }
      own = "module Hooked\n  def self.included(base) = base.prepend(self)\n  def greet = 3\nend\n#{call}"

      expect(ask("#{hook['Comparable']}#{call}", "between?", nth: 1)).to eq(:unknown_self)
      expect(ask("#{hook['Comparable']}#{call}", "greet", nth: 1)).to eq(["a.rb:7"])
      expect(modules.drop(1).map { |mixin, source| ask("#{source}#{hook[mixin]}#{call}", "greet", nth: -1) })
        .to all(eq(:unknown_self))
      expect(ask(own, "greet", nth: -1)).to eq(:unknown_self)
      expect(ask(own.sub("  def greet = 3\n", ""), "greet", nth: -1)).to eq(["a.rb:7"])
    end

    it "reads a hook's module another file declares, and refuses only where it may define the name" do
      lib = "module Hooked\n  def self.included(base) = base.prepend(Support)\nend\nclass C\n  include Hooked\n  " \
            "def greet = 1\n  def run = greet\nend\n"
      support = ->(body) { { "lib/a.rb" => lib, "test/support.rb" => "module Support\n#{body}end\n" } }

      expect(ask(support.call("  def greet = 2\n"), "greet", nth: -1, paths: ["lib"])).to eq(:unknown_self)
      expect(ask(support.call("  def other = 2\n"), "greet", nth: -1, paths: ["lib"])).to eq(["lib/a.rb:6"])
    end

    it "reads a prepend of a plain project class's instance on an unnamed object as no mixin" do
      source = "class Item\nend\nclass Node\n  def put(x) = prepend(Item.new)\nend\nclass Tree\n  " \
               "def add(node) = node.prepend(Item.new)\nend\nclass C\n  def greet = 1\n  def run = greet\nend\n"

      expect(ask(source, "greet", nth: -1)).to eq(["a.rb:10"])
      expect(ask(source.sub("class Item\n", "class Item < GemBase\n"), "greet", nth: -1)).to eq(:unknown_self)
      expect(ask(source.sub("class Item\nend", "module Item\n  def self.new = Module.new\nend"), "greet", nth: -1))
        .to eq(:unknown_self)
    end

    it "logs unknown_self for self in a block the typer cannot prove runs under its caller's self" do
      source = "class C\n  def greet = 1\n  def run = foo { greet }\n  def run2 = foo { self.greet }\n  " \
               "def run3 = foo { @c.greet }\n  def run4 = foo { helper.greet }\n  " \
               "def run5 = foo { helper.name.greet }\nend\n"

      expect((1..5).map { |nth| ask(source, "greet", nth: nth) }).to all(eq(:unknown_self))
    end

    it "logs unknown_self for a def written in such a block, a top-level def and an object's singleton def" do
      concern = "module M\n  def self.included(base) = base.class_eval { 1 }\n  included do\n    " \
                "def from_block = greet\n  end\n  def greet = 1\nend\n"

      expect(ask(concern, "greet", nth: 0)).to eq(:unknown_self)
      expect(ask("def greet = 1\ndef script = greet\n", "greet", nth: 1)).to eq(:unknown_self)
      expect(ask("def greet = 1\nOBJ = Object.new\ndef OBJ.run = greet\n", "greet", nth: 1)).to eq(:unknown_self)
    end

    it "logs generated for a member a plugin supplies, and where the plugin test cannot answer" do
      allow(Rigor::Inference::MethodDispatcher).to receive(:plugin_member_answers?).and_return(true)
      source = "class C\n  def greet = 1\nend\nC.new.greet\n"

      expect(ask(source, "greet", nth: 1)).to eq(:generated)
      allow(Rigor::Inference::MethodDispatcher).to receive(:plugin_member_answers?).and_raise(ArgumentError)
      expect(ask(source, "greet", nth: 1)).to eq(:generated)
    end

    it "logs no_target outside the project" do
      log = []
      table = Rigor::LanguageServer::BufferTable.new
      outside = "file:///rigor-definition-typed/outside.rb"
      table.open(uri: outside, bytes: "class C\n  def greet = 1\nend\nC.new.greet\n", version: 1)
      context = Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.new("paths" => []))
      provider = Rigor::LanguageServer::DefinitionProvider.new(buffer_table: table, project_context: context,
                                                               log: ->(line) { log << line })

      expect(provider.provide(uri: outside, line: 3, character: 7)).to be_nil
      expect(log).to eq(["definition: null (no_target) for #{outside}"])
    end
  end

  # The typed lane reaches the typed buffer through one entry, the position-index cache's, and reads the fold its
  # scope was seeded from off the index: a request folds once to build the index, and not at all when the cache
  # serves it.
  describe "the typed index" do
    let(:dir) { File.realpath(Dir.mktmpdir("rigor-definition-typed-")) }
    let(:source) { "class C\n  def greet = 1\nend\nclass R\n  def run = C.new.greet\nend\n" }
    let(:context) do
      File.write(File.join(dir, "a.rb"), source)
      File.write(File.join(dir, ".rigor.yml"), "paths:\n  - .\n")
      Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.load(File.join(dir, ".rigor.yml")))
    end

    after { FileUtils.rm_rf(dir) }

    it "is reached by one with_scope_index call per request, inside the request scope, and folds only to build it" do
      scoped = []
      allow(context).to receive(:with_scope_index).and_wrap_original do |original, *args, &block|
        scoped << Rigor::Cache::FileDigest.run?
        original.call(*args, &block)
      end
      folds = 0
      allow(Rigor::Protection::DiscoverySeed).to receive(:fold_for_buffer).and_wrap_original do |original, **options|
        folds += 1
        original.call(**options)
      end
      table = Rigor::LanguageServer::BufferTable.new
      uri = "file://#{File.join(dir, 'a.rb')}"
      table.open(uri: uri, bytes: source, version: 1)
      provider = Rigor::LanguageServer::DefinitionProvider.new(buffer_table: table, project_context: context,
                                                               log: ->(_line) {})
      request = lambda do
        Rigor::LanguageServer::RequestScope.run(context.configuration) do
          provider.provide(uri: uri, line: 4, character: 20)
        end
      end

      expect(request.call).to eq([{ uri: uri,
                                    range: { start: { line: 1, character: 6 }, end: { line: 1, character: 11 } } }])
      expect([scoped, folds]).to eq([[true], 1])
      request.call
      expect([scoped, folds]).to eq([[true, true], 1])
    end
  end

  # The two lanes read one question two ways: the syntactic lane takes a self call's owner and sides from the rows
  # discovery filed its `def` under, the typed lane from the `self` the typer built at the call. Over every
  # implicit-self call in a `def` and outside every block of the integration fixtures, read as single-file
  # projects, they answer the same.
  describe "agreement with the syntactic lane over the integration fixtures" do
    let(:fixtures) { Dir[File.expand_path("../../../integration/fixtures/**/*.rb", __dir__)] }
    let(:dp) { Rigor::LanguageServer::DefinitionProvider }
    # A project whose root holds no other file: the single-file fold is the whole project.
    let(:empty) { File.realpath(Dir.mktmpdir("rigor-definition-agreement-")) }
    let(:context) do
      configuration = Rigor::Configuration.new("paths" => [], "test_paths" => []).with_exclude_base(empty)
      Struct.new(:configuration, :corpus_cache).new(configuration, Rigor::LanguageServer::CorpusCache.new)
    end

    after { FileUtils.rm_rf(empty) }

    def answers_of(path)
      bytes = File.read(path)
      parsed = Prism.parse(bytes, filepath: path)
      calls = parsed.errors.empty? ? self_calls(parsed.value) : []
      return [] if calls.empty?

      syntactic, typed, position = lanes(path, bytes, parsed)
      calls.filter_map do |target|
        lane = syntactic.answer(target)
        [target, lane, typed.answer_in(position, target.origin.fetch(0))] if lane
      end
    end

    # Both lanes over one single-file project, and the typed index the typed lane reads.
    def lanes(path, bytes, parsed)
      seed = Rigor::Protection::DiscoverySeed
      fold = seed.fold_for_buffer(paths: [path], bundles: seed.bundles(paths: [path]), buffer: nil)
      scope = seed.seeded_scope(environment: Rigor::Environment.default, seed: fold.tables)
      index = Rigor::Inference::ScopeIndexer.index(parsed.value, default_scope: scope)
      entry = Rigor::LanguageServer::BufferTable::Entry.new(uri: "file://#{path}", bytes: bytes, version: 1)
      files = dp::Files.new(path: path, entry: entry, buffer_table: Rigor::LanguageServer::BufferTable.new)
      view = Rigor::LanguageServer::ProjectContext::FoldView.new(scope: scope, fold: fold)
      [dp::SyntacticLane.new(path: path, entry: entry, root: parsed.value, files: files, project_context: context,
                             view: view),
       described_class.new(path: path, entry: entry, files: files, project_context: context),
       Rigor::LanguageServer::PositionIndex.new(parse_result: parsed, scope: scope, fold: fold, index: index)]
    end

    def self_calls(root)
      found = []
      Rigor::Source::NodeWalker.each(root) do |node|
        next unless node.is_a?(Prism::CallNode) && node.receiver.nil? && node.message_loc

        target = dp::Target.at(root, node.message_loc.start_offset)
        found << target if target.is_a?(dp::Target::SelfCall)
      end
      found
    end

    it "answers what the syntactic lane answers" do
      agreed = 0
      disagreed = []
      fixtures.each do |path|
        answers_of(path).each do |target, lane, typed|
          next agreed += 1 if [lane.sites, lane.reason] == [typed.sites, typed.reason]

          disagreed << "#{File.basename(path)}:#{target.node.location.start_line} #{target.node.name} " \
                       "#{lane.reason || lane.sites.size} != #{typed.reason || typed.sites.size}"
        end
      end

      expect(disagreed).to eq([])
      expect(agreed).to be > 500
    end
  end
end
