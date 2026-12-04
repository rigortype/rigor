# frozen_string_literal: true

require "spec_helper"
require_relative "../../../support/ruby_run"
require_relative "../../../support/definition_position_witness"

# Issue #3563 (#143 S3), review round 1 of #3662 — when a constant's binding stands. Each row is asked end to end,
# at the last `X` (or the named needle) of its source, and where the row has one, a child Ruby says which constant
# the read names.
RSpec.describe Rigor::Reflection::DefinitionAnswer::Constants do
  # A top-level `X`, and an `X` under a superclass and under a module, for an unknown ancestor to own.
  let(:rivals) { "class X; end\nclass Base\n  class X; end\nend\nmodule A\n  class X; end\nend\n" }

  def ask(files, needle = "X", **) = DefinitionPositionWitness.ask(files, needle, **)

  # The line of the constant Ruby reads through `expression`, which answers the class.
  def ruby_line(source, expression = "C.x")
    RubyRun.stdout("#{source}puts Object.const_source_location((#{expression}).name).last\n").to_i
  end

  describe "a top-level binding behind an ancestor no table names" do
    {
      "a superclass that is a constant the project binds" => ["S = Base\nclass C < S\n  def self.x = X\nend\n", 3],
      "a superclass written as Class.new" => ["class C < Class.new(Base)\n  def self.x = X\nend\n", 3],
      "a conditional superclass" => ["class C < (ENV['Q'] ? Object : Base)\n  def self.x = X\nend\n", 3],
      "a superclass a method answers" => ["def sup = Base\nclass C < sup\n  def self.x = X\nend\n", 3],
      "a superclass a constant write creates" => ["Base2 = Class.new(Base)\nclass C < Base2\n  def self.x = X\nend\n",
                                                  3],
      "a mixin that is a constant the project binds" => ["Mod = A\nclass C\n  include Mod\n  def self.x = X\nend\n", 6],
      "a splatted mixin" => ["MODS = [A]\nclass C\n  include(*MODS)\n  def self.x = X\nend\n", 6],
      "a mixin made in a method of the class" => [
        "class C\n  def self.setup = include(A)\n  setup\n  def self.x = X\nend\n", 6
      ],
      "a hook that mixes a module in" =>
        ["module H\n  def self.included(b) = b.include(A)\nend\nclass C\n  include H\n  def self.x = X\nend\n", 6]
    }.each do |shape, (source, line)|
      it "refuses under #{shape}, where Ruby reads another constant than the top-level one" do
        expect(ask(rivals + source)).to eq(:site_unrecoverable)
        expect(ruby_line(rivals + source)).to eq(line)
      end
    end

    # Review round 2 of #3662 — the mark of an `extended` hook, and of a class macro of an extended module, is
    # filed on the class object's chain.
    {
      "an extended hook that mixes a module in" =>
        "module H\n  def self.extended(b) = b.include(A)\nend\nclass C\n  extend H\n  def self.x = X\nend\n",
      "a class macro of an extended module that mixes one in" =>
        "module Macros\n  def acts_as_thing = include(A)\nend\nclass C\n  extend Macros\n  acts_as_thing\n  " \
        "def self.x = X\nend\n"
    }.each do |shape, source|
      it "refuses under #{shape}" do
        expect(ask(rivals + source)).to eq(:site_unrecoverable)
        expect(ruby_line(rivals + source)).to eq(6)
      end
    end

    it "refuses where the other constant of the name is a value the census records" do
      source = "class X; end\nmodule Helpers\n  X = 1\nend\n" \
               "module H\n  def self.included(b) = b.include(Helpers)\nend\n" \
               "class C\n  include H\n  def self.x = X\nend\n"

      expect(ask(source)).to eq(:site_unrecoverable)
      expect(RubyRun.stdout("#{source}puts C.x\n")).to eq("1\n")
    end

    it "refuses the constant a concern's hook mixes in ahead of the top-level one" do
      source = "class Config; end\nmodule Auditable\n  module Helpers\n    class Config; end\n  end\n  " \
               "def self.included(base) = base.include(Helpers)\nend\nclass Order\n  include Auditable\n  " \
               "def config = Config\nend\n"

      expect(ask(source, "Config")).to eq(:site_unrecoverable)
      expect(ruby_line(source, "Order.new.config")).to eq(4)
    end

    it "refuses a conditional mixin's constant too, where Ruby may read the top-level one" do
      source = "#{rivals}class C\n  include A if ENV['Q']\n  def self.x = X\nend\n"

      expect(ask(source)).to eq(:site_unrecoverable)
      expect(ruby_line(source)).to eq(1)
    end

    it "refuses a path whose first segment an unknown ancestor may own" do
      source = "module X; class Leaf; end; end\nmodule A\n  module X; class Leaf; end; end\nend\nMODS = [A]\n" \
               "class C\n  include(*MODS)\n  def self.x = X::Leaf\nend\n"

      expect(ask(source, "X::Leaf", offset: 3)).to eq(:site_unrecoverable)
      expect(ruby_line(source)).to eq(3)
    end
  end

  describe "a binding that stands" do
    it "answers the top-level constant where every ancestor is known" do
      expect(ask("#{rivals}class C\n  def self.x = X\nend\n")).to eq(["a.rb:1"])
      expect(ask("#{rivals}class C\n  extend A\n  def self.x = X\nend\n")).to eq(["a.rb:1"])
      expect(ask("#{rivals}class C < Gem::Unknown\n  def self.x = X\nend\n")).to eq(["a.rb:1"])
    end

    it "answers the constant a known ancestor owns" do
      expect(ask("#{rivals}class C < Base\n  def x = X\nend\n")).to eq(["a.rb:3"])
      expect(ask("#{rivals}class C\n  send(:include, A)\n  def self.x = X\nend\n")).to eq(["a.rb:6"])
    end

    it "answers behind an unknown ancestor where the project holds no other constant of the name" do
      source = "class X; end\nMODS = [Comparable].freeze\nclass C\n  include(*MODS)\n  def self.x = X\nend\n"

      expect(ask(source)).to eq(["a.rb:1"])
      expect(ruby_line(source)).to eq(1)
    end

    it "answers a conditional mixin's constant where the project holds no other constant of the name" do
      expect(ask("module A\n  class X; end\nend\nclass C\n  include A if ENV['Q']\n  def self.x = X\nend\n"))
        .to eq(["a.rb:2"])
    end

    it "answers a lexical binding whatever the ancestors are" do
      source = "#{rivals}MODS = [A]\nclass C\n  class X; end\n  include(*MODS)\n  def self.x = X\nend\n"

      expect(ask(source)).to eq(["a.rb:10"])
      expect(ruby_line(source)).to eq(10)
    end

    # An outer lexical scope is read before any ancestor of the innermost one.
    it "answers an outer scope's constant ahead of an ancestor's" do
      source = "class X; end\nmodule A; class X; end; end\nmodule Outer\n  class X; end\n  " \
               "class C\n    include A\n    def self.x = X\n  end\nend\n"

      expect(ask(source)).to eq(["a.rb:4"])
      expect(ruby_line(source, "Outer::C.x")).to eq(4)
    end

    it "answers a rooted reference at the top level" do
      expect(ask("#{rivals}MODS = [A]\nclass C\n  include(*MODS)\n  def self.x = ::X\nend\n")).to eq(["a.rb:1"])
    end
  end

  # Review round 2 of #3662 — an ancestor RBS knows owns the name. The lane reads no RBS site, so the answer is
  # `rbs_site_unavailable`, not the project's top-level class.
  describe "a constant an RBS ancestor declares" do
    let(:source) do
      "class Stat; end\nclass F < File\n  def x = Stat\n  Y = Stat\nend\n" \
        "class G\n  include Comparable\n  def x = Stat\nend\n"
    end

    it "refuses in a def and in the class body, where Ruby reads the ancestor's" do
      expect([ask(source, "Stat", nth: 1), ask(source, "Stat", nth: 2)]).to eq(%i[rbs_site_unavailable] * 2)
      expect(RubyRun.stdout("#{source}puts F.allocate.x, F::Y\n")).to eq("File::Stat\nFile::Stat\n")
    end

    # Review round 3 of #3662 — a project ancestor ahead of the RBS one owns the name first.
    it "answers a project ancestor's constant that stands ahead of the RBS ancestor" do
      text = "class F < File\n  class Stat; end\nend\nclass G < F\n  def x = Stat\nend\n"

      expect(ask(text, "Stat")).to eq(["a.rb:2"])
      expect(RubyRun.stdout("#{text}puts G.allocate.x\n")).to eq("F::Stat\n")
    end

    it "answers the top-level class behind an RBS ancestor that does not declare the name" do
      expect(ask(source, "Stat")).to eq(["a.rb:1"])
      expect(RubyRun.stdout("#{source}puts G.new.x\n")).to eq("Stat\n")
    end
  end

  # #3606 — an `include` on a block parameter leaves no mark on the chain, so nothing says the chain is open. A
  # known limit: the answer is the top-level class where Ruby reads the mixed-in one.
  it "still answers the top-level constant behind a mixin the walk does not record" do
    files = { "a.rb" => "class X; end\nclass C\n  def self.x = X\nend\n",
              "b.rb" => "module A\n  class X; end\nend\n[C].each { |k| k.include(A) }\n" }

    expect(ask(files)).to eq(["a.rb:1"])
  end

  describe "a class that does not reach Object" do
    it "answers no top-level constant for a BasicObject subclass, which Ruby raises on" do
      source = "class Y2; end\nclass B < BasicObject\n  def z = Y2\n  def w = ::Y2\nend\n"

      expect(ask(source, "Y2", nth: 1)).to eq(:no_definer)
      expect(ask(source, "Y2")).to eq(["a.rb:1"])
      expect(RubyRun.stdout("#{source}puts((B.new.z rescue $!.class), B.new.w)\n")).to eq("NameError\nY2\n")
    end

    it "answers a constant the class itself declares" do
      expect(ask("class B < BasicObject\n  class Y2; end\n  def z = Y2\nend\n", "Y2")).to eq(["a.rb:2"])
    end
  end

  describe "a constant a literal const_set or autoload gives a nearer scope" do
    it "refuses where a body of the namespace calls const_set, in this file or another" do
      here = "class X; end\nmodule Os\n  const_set(:X, Class.new)\n  def self.x = X\nend\n"
      there = { "a.rb" => "class X; end\nmodule Os\n  def self.x = X\nend\n",
                "b.rb" => "module Os\n  const_set(:X, Class.new)\nend\n" }

      expect([ask(here), ask(there)]).to eq(%i[site_unrecoverable site_unrecoverable])
      expect(ruby_line(here, "Os.x")).to eq(3)
    end

    it "refuses where the buffer calls const_set on the namespace from outside it" do
      source = "class X; end\nmodule Os\n  def self.x = X\nend\nOs.const_set(:X, Class.new)\n"

      expect(ask(source, "X", nth: 1)).to eq(:site_unrecoverable)
      expect(ruby_line(source, "Os.x")).to eq(5)
    end

    it "refuses where the namespace autoloads the name from a file that is not the project's" do
      expect(ask("module Os\n  autoload :X, 'somegem/x'\n  def self.x = X\nend\nclass X; end\n", "X", nth: 1))
        .to eq(:site_unrecoverable)
    end

    # Review round 3 of #3662 — a declaring file is parsed for the call only where its bytes spell one: the fold
    # parses each file once, and the reader parses `c.rb` a second time and `b.rb` never.
    it "parses no declaring file whose bytes spell neither call" do
      files = { "a.rb" => "class X; end\nmodule Os\n  def self.x = X\nend\n",
                "b.rb" => "module Os\n  def self.other = 1\nend\n",
                "c.rb" => "module Os\n  autoload :Y, 'somegem/y'\nend\n" }
      parsed = []
      allow(Prism).to receive(:parse).and_wrap_original do |original, source, **options|
        parsed << File.basename(options.fetch(:filepath, "?"))
        original.call(source, **options)
      end

      expect(ask(files)).to eq(["a.rb:1"])
      expect(parsed.tally.values_at("b.rb", "c.rb")).to eq([1, 2])
    end

    it "refuses where another file that declares the namespace autoloads the name" do
      files = { "a.rb" => "class X; end\nmodule Os\n  def self.x = X\nend\n",
                "b.rb" => "module Os\n  autoload :X, 'somegem/x'\nend\n" }

      expect(ask(files)).to eq(:site_unrecoverable)
    end

    it "answers the namespace's own class where the autoload names a project file" do
      reader = "module Os\n  autoload :X, File.join(__dir__, 'lib/x')\n  def self.x = X\nend\nclass X; end\n"
      files = { "a.rb" => reader,
                "lib/x.rb" => "module Os\n  class X; end\nend\n" }

      expect(ask(files, "X", nth: 1)).to eq(["lib/x.rb:2"])
    end

    it "answers a name no such call gives" do
      expect(ask("class X; end\nmodule Os\n  const_set(:Y, 1)\n  def self.x = X\nend\n")).to eq(["a.rb:1"])
    end
  end

  # #1305's singleton cref, for the one shape the tree shows: the constant is declared in the `class << self` body
  # the read sits in.
  describe "a constant a class << self body declares" do
    let(:source) do
      "class X; end\nclass C\n  class << self\n    class X; end\n    def x = X\n  end\n  def self.y = X\nend\n"
    end

    it "refuses a read inside that body, and answers one outside it" do
      expect(ask(source, "X", nth: 2)).to eq(:site_unrecoverable)
      expect(ask(source)).to eq(["a.rb:1"])
      expect(RubyRun.stdout("#{source}puts C.x.equal?(X), C.y.equal?(X)\n")).to eq("false\ntrue\n")
    end

    {
      "a conditional write" => "    X = 1 if true\n",
      "a multiple assignment" => "    X, Y = 1, 2\n",
      "a class nested in a class of the body" => "    class Inner\n      class X; end\n    end\n"
    }.each do |shape, declaration|
      it "refuses a read inside a body that declares the name by #{shape}" do
        text = "class X; end\nclass C\n  class << self\n#{declaration}    def x = X\n  end\nend\n"

        expect(ask(text)).to eq(:site_unrecoverable)
      end
    end

    it "refuses a read inside another class << self body than the one that declares the name" do
      text = "class X; end\nclass C\n  class << self\n    class X; end\n  end\nend\n" \
             "class C\n  class << self\n    def x = X\n  end\nend\n"

      expect(ask(text)).to eq(:site_unrecoverable)
      expect(RubyRun.stdout("#{text}puts C.x.equal?(X)\n")).to eq("false\n")
    end

    it "answers a read of another name inside the body" do
      expect(ask("class Y; end\n#{source.sub('def x = X', 'def x = Y')}", "Y")).to eq(["a.rb:1"])
    end
  end
end
