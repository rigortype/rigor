# frozen_string_literal: true

# Issue #3581 — an `include` or `prepend` outside a hook whose receiver is no constant and no lexical `self` mixes its
# module into a class the tables cannot name, so every chain carries the `:class_mixed` mark and a read of a name the
# module may answer declines. Each quiet row's Ruby behaviour was witnessed on Ruby 4.0.5: the program prints `fold`,
# so the condition Rigor used to call always falsey is true. Each reporting row's program prints nothing, so the
# warning is right: the module was not mixed into the class, or the name read is one the module does not define.
require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/analysis/incremental_session"
require "rigor/cache/store"
require "rigor/cache/incremental_snapshot"
require "rigor/configuration"

RSpec.describe "an include or prepend on a receiver no table names (#3581)", type: :runner do
  around do |example|
    Dir.mktmpdir("rigor-class-mixed-") { |dir| Dir.chdir(dir) { example.run } }
  end

  let(:page) do
    <<~RUBY
      module Loud
        def greet = :loud
      end

      class Page
        def greet = :page
        def other = :page
        def run = greet
        def run2 = other
      end
    RUBY
  end

  def write(relative, contents)
    FileUtils.mkdir_p(File.dirname(relative))
    File.write(relative, contents)
  end

  def configuration
    Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0))
  end

  def rows(diagnostics)
    diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }.map { |d| [d.path, d.line] }.sort
  end

  def cold_rows
    rows(guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib]).diagnostics)
  end

  def check(source)
    write("lib/a.rb", page + source)
    cold_rows.map(&:last)
  end

  {
    "a local prepends" => "k = Page\nk.prepend(Loud)\nputs 'fold' if Page.new.run == :loud\n",
    "a block parameter prepends" => "[Page].each { |k| k.prepend(Loud) }\nputs 'fold' if Page.new.run == :loud\n",
    "a top-level method's parameter prepends" =>
      "def wire(k) = k.prepend(Loud)\nwire(Page)\nputs 'fold' if Page.new.run == :loud\n",
    "a class's method parameter prepends" =>
      "class Wirer\n  def wire(k) = k.prepend(Loud)\nend\nWirer.new.wire(Page)\nputs 'fold' if Page.new.run == :loud\n",
    "a local prepends through `send`" => "k = Page\nk.send(:prepend, Loud)\nputs 'fold' if Page.new.run == :loud\n"
  }.each do |shape, source|
    it "reads the module's name as open when #{shape}" do
      expect(check(source)).to be_empty
    end
  end

  it "reads the enclosing module as open when its own method prepends `self` to a parameter" do
    source = "module Loud\n  def self.wire(k) = k.prepend(self)\nend\nLoud.wire(Page)\n" \
             "puts 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to be_empty
  end

  it "reads an included module's name as open where it shadows the superclass's" do
    source = "class Base\n  def greet = :base\nend\nclass Sub < Base\n  def run = greet\nend\n" \
             "k = Sub\nk.include(Loud)\nputs 'fold' if Sub.new.run == :loud\n"

    expect(check(source)).to be_empty
  end

  it "reads the class side as open when a local prepends to a class's singleton class" do
    source = "class Page\n  def self.cm = :page\nend\nmodule Loud\n  def cm = :loud\nend\n" \
             "k = Page.singleton_class\nk.prepend(Loud)\nputs 'fold' if Page.cm == :loud\n"

    expect(check(source)).to be_empty
  end

  it "keeps folding a name the mixed-in module does not define" do
    expect(check("k = Page\nk.prepend(Loud)\nputs 'fold' if Page.new.run2 == :loud\n")).to eq([13])
  end

  it "reads no mixin from a local String's `prepend` of a string" do
    source = "s = +'abc'\nt = 'x'\ns.prepend(t)\ns.prepend('y')\nputs 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to eq([15])
  end

  it "reads no mixin from an Array's `prepend` of a class" do
    expect(check("items = []\nitems.prepend(Page)\nputs 'fold' if Page.new.run == :loud\n")).to eq([13])
  end

  it "reads no class mixin from an `extend` of a local object" do
    expect(check("o = Page.new\no.extend(Loud)\nputs 'fold' if Page.new.run == :loud\n")).to eq([13])
  end

  it "leaves a mixin hook's call on its own parameter to the hook reading" do
    source = "module Hooked\n  def self.included(base) = base.prepend(Loud)\nend\n" \
             "puts 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to eq([14])
  end

  it "reads a hook's call on a receiver that is no bare parameter as a mixin it cannot place" do
    source = "module Hooked\n  def self.included(base) = (base).prepend(Loud)\nend\n" \
             "puts 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to be_empty
  end

  it "reads a constant alias's prepend as a mixin into a class no table names (g09)" do
    expect(check("K = Page\nK.prepend(Loud)\nputs 'fold' if Page.new.run == :loud\n")).to be_empty
  end

  it "reads a constant bound by `const_get` as an alias" do
    expect(check("K = Object.const_get(:Page)\nK.prepend(Loud)\nputs 'fold' if Page.new.run == :loud\n")).to be_empty
  end

  it "reads a constant a constructor binds as the class it names, which no alias reaches" do
    expect(check("Point = Data.define(:x)\nPoint.include(Loud)\nputs 'fold' if Page.new.run == :loud\n")).to eq([13])
  end

  it "reads an instance method named `included` as no hook (g05)" do
    source = "class Wirer\n  def included(base) = base.prepend(Loud)\nend\nWirer.new.included(Page)\n" \
             "puts 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to be_empty
  end

  it "reads an RBS module mixed in through a local as answering the names RBS declares on it (f08)" do
    source = "class Base\n  def first = :base\nend\n" \
             "class Sub < Base\n  def each = yield(:e)\n  def run = first\nend\n" \
             "k = Sub\nk.include(Enumerable)\nputs 'fold' if Sub.new.run == :e\n"

    expect(check(source)).to be_empty
  end

  it "reads an RBS module a listed project module includes as answering the names RBS declares on it" do
    source = "module Tpl\n  include Enumerable\nend\nclass Base\n  def first = :base\nend\n" \
             "class Sub < Base\n  def each = yield(:e)\n  def run = first\nend\n" \
             "k = Sub\nk.include(Tpl)\nputs 'fold' if Sub.new.run == :e\n"

    expect(check(source)).to be_empty
  end

  it "reads a concern's `ClassMethods` as answering the class side of a class it is included into through a local" do
    source = "module ActiveSupport\n  module Concern\n    " \
             "def class_methods(&) = const_set(:ClassMethods, Module.new(&))\n    " \
             "def append_features(base) = (super; base.extend(const_get(:ClassMethods)))\n  end\nend\n" \
             "module Conc\n  extend ActiveSupport::Concern\n  class_methods do\n    def cm = :loud\n  end\nend\n" \
             "class Base\n  def self.cm = :base\nend\nclass Sub < Base\nend\n" \
             "k = Sub\nk.include(Conc)\nputs 'fold' if Sub.cm == :loud\n"

    expect(check(source)).to be_empty
  end

  it "keeps folding a name the RBS module does not declare (f08's control)" do
    source = "class Base\n  def other2 = :base\nend\nclass Sub < Base\n  def run = other2\nend\n" \
             "k = Sub\nk.include(Enumerable)\nputs 'fold' if Sub.new.run == :e\n"

    expect(check(source)).to eq([19])
  end

  # Ruby prints nothing for each: the mixed-in module defines no `greet`, so `Page#greet` answers. The module's
  # closure holds what the old reading took to open every name; it opens none it does not define.
  {
    "a mixin hook (h01)" => "module Tpl\n  def self.included(base) = nil\n  def tpl = 1\nend\n",
    "a `method_missing` (h02)" =>
      "module Tpl\n  def method_missing(name, *) = :mm\n  def respond_to_missing?(*) = true\nend\n",
    "a computed `define_method` (h03)" => "module Tpl\n  %i[a b].each { |n| define_method(n) { n } }\nend\n",
    # Ruby needs a gem to declare `GemThing` (here, with no `greet`); RBS does not know it.
    "an ancestor RBS does not know (h04)" => "module Tpl\n  include GemThing\nend\n",
    "no method, only a constant (i01)" => "module Tpl\n  X = 1\nend\n",
    "no method, only a nested class (i03)" => "module Tpl\n  class Inner; end\nend\n"
  }.each do |shape, mod|
    it "keeps an unrelated name's fold when the module mixed in through a local has #{shape}" do
      source = "#{mod}k = Page\nk.include(Tpl)\nputs 'fold' if Page.new.run == :loud\n"

      expect(check(source)).to eq([11 + mod.count("\n") + 2])
    end
  end

  # #3732 fix round 2 — a listed module that defines no `greet` of its own but puts one on the class it is mixed into.
  # Ruby prints `fold` for each.
  {
    "a literal array iterator's `define_method` in its body (b01)" =>
      "module Tpl\n  %i[greet].each { |n| define_method(n) { :loud } }\nend\n",
    "a hook's `define_method` on its parameter (b06)" =>
      "module Tpl\n  def self.included(base) = base.define_method(:greet) { :loud }\nend\n",
    "a `def` in a hook's `class_eval` block on its parameter (b07)" =>
      "module Tpl\n  def self.included(base)\n    base.class_eval do\n      def greet = :loud\n    end\n  end\nend\n",
    "a hook that prepends another module to its parameter (b08)" =>
      "module Other\n  def greet = :loud\nend\nmodule Tpl\n  def self.included(base) = base.prepend(Other)\nend\n",
    "a hook's `send(:define_method, …)` on its parameter (b12)" =>
      "module Tpl\n  def self.included(base) = base.send(:define_method, :greet) { :loud }\nend\n",
    "a hook that defines names it computes (b13)" =>
      "NAMES = %i[greet].freeze\nmodule Tpl\n  " \
      "def self.included(base) = NAMES.each { |n| base.define_method(n) { :loud } }\nend\n",
    "a string `class_eval` over a literal array (the pycall shape)" =>
      "module Tpl\n  [:greet].each { |op| class_eval(\"def \#{op} = :loud\") }\nend\n"
  }.each do |shape, mod|
    it "reads the name as open when the module mixed in through a local has #{shape}" do
      expect(check("#{mod}k = Page\nk.include(Tpl)\nputs 'fold' if Page.new.run == :loud\n")).to be_empty
    end
  end

  {
    "a hook's `define_method`" => "module Tpl\n  def self.included(base) = base.define_method(:greet) { :loud }\nend\n",
    "a string `class_eval` over a literal array" =>
      "module Tpl\n  [:greet].each { |op| class_eval(\"def \#{op} = :loud\") }\nend\n"
  }.each do |shape, mod|
    it "keeps folding a name #{shape} does not put on the class" do
      source = "#{mod}k = Page\nk.include(Tpl)\nputs 'fold' if Page.new.run2 == :loud\n"

      expect(check(source)).to eq([10 + mod.count("\n") + 3])
    end
  end

  it "reads the name as open when the module mixed in through a local has a hook's `def param.x` (a class method)" do
    expect(check(<<~RUBY)).to be_empty
      class Page
        def self.cm = :page
      end
      module Tpl
        def self.included(base)
          def base.cm = :loud
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.cm == :loud
    RUBY
  end

  it "opens every name of a module whose hook `send`s a name a constant holds" do
    expect(check(<<~RUBY)).to be_empty
      NAME = :define_method
      module Tpl
        def self.included(base) = base.send(NAME, :greet) { :loud }
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "opens a hook's computed names beside a literal one it defines" do
    expect(check(<<~RUBY)).to be_empty
      NAMES = %i[greet].freeze
      module Tpl
        def self.included(base)
          base.define_method(:other2) { :x }
          NAMES.each { |n| base.define_method(n) { :loud } }
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "opens every name of a module whose body mixes in a module no constant names" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        include Object.const_get(:Loud)
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "keeps folding a name a hook's `class_eval` block does not put on the class" do
    expect(check(<<~RUBY)).to eq([20])
      module Tpl
        def self.included(base)
          base.class_eval do
            def greet = :loud
          end
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run2 == :loud
    RUBY
  end

  it "keeps folding a name a module a hook's `class_eval` block includes does not put on the class" do
    expect(check(<<~RUBY)).to eq([23])
      module Other
        def greet = :loud
      end
      module Tpl
        def self.included(base)
          base.class_eval do
            include Other
          end
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run2 == :loud
    RUBY
  end

  # pycall's `PyObjectWrapper`: a heredoc interpolated into the evaluated string carries the `def`.
  it "reads the names a string `class_eval` over a literal array spells through an interpolated heredoc" do
    expect(check(<<~'RUBY')).to be_empty
      module Tpl
        [:greet].each do |op|
          class_eval("#{<<-"begin;"}\n#{<<-"end;"}", __FILE__, __LINE__+1)
          begin;
            def #{op} = :loud
          end;
        end
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "opens every name of a string `class_eval` that interpolates a `def` name it cannot read" do
    expect(check(<<~'RUBY')).to be_empty
      NAMES = %i[greet].freeze
      module Tpl
        NAMES.each { |op| class_eval("def other2 = 1; def #{op} = :loud") }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  # A string whose bytes are not valid in its encoding, or whose parts join no encoding, is read as bytes, not raised on.
  it "reads a string `class_eval`'s def name beside bytes not valid in its encoding" do
    expect(check(<<~'RUBY')).to be_empty
      module Tpl
        class_eval("def greet = :loud # \xff\n")
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "reads an interpolated `class_eval`'s def name beside parts in two encodings" do
    expect(check(<<~'RUBY')).to be_empty
      module Tpl
        [:greet].each { |n| class_eval("def #{n} = :loud # #{"é"}#{"\xff"}\n") }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "keeps folding a name an interpolated-heredoc `class_eval` does not spell" do
    expect(check(<<~'RUBY')).to eq([21])
      module Tpl
        [:greet].each do |op|
          class_eval("#{<<-"begin;"}\n#{<<-"end;"}", __FILE__, __LINE__+1)
          begin;
            def #{op} = :loud
          end;
        end
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run2 == :loud
    RUBY
  end

  it "reads a module a hook extends its parameter with as answering on the class side" do
    source = "class Page\n  def self.cm = :page\nend\nmodule CM\n  def cm = :loud\nend\n" \
             "module Tpl\n  def self.included(base) = base.extend(CM)\nend\nclass Sub < Page\nend\n" \
             "k = Sub\nk.include(Tpl)\nputs 'fold' if Sub.cm == :loud\n"

    expect(check(source)).to be_empty
  end

  it "keeps an instance read's fold for a concern whose methods are all class methods (the FromUnion shape)" do
    source = "module ActiveSupport\n  module Concern\n    def class_methods(&) = nil\n  end\nend\n" \
             "module FromUnion\n  extend ActiveSupport::Concern\n  class_methods do\n    " \
             "def from_union(*) = :union\n  end\nend\n" \
             "k = Page\nk.include(FromUnion)\nputs 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to eq([24])
  end

  {
    "a local built by `const_set(name, Module.new)` (the yard shape)" =>
      "class Registry\n  def self.make(name)\n    mod = const_set(name, Module.new)\n    " \
      "mod.send(:include, Loud)\n    mod\n  end\nend\nRegistry.make(:Made)\n",
    "a local bound to an array literal" => "chain = []\nchain.prepend(Loud)\n",
    "a local bound to `Class.new`" => "klass = Class.new\nklass.include(Loud)\n"
  }.each do |shape, source|
    it "reads no class mixin from #{shape}" do
      expect(check("#{source}puts 'fold' if Page.new.run == :loud\n")).to eq([11 + source.count("\n")])
    end
  end

  it "reads a local with any other write as possibly holding a class" do
    expect(check("k = []\nk = Page\nk.prepend(Loud)\nputs 'fold' if Page.new.run == :loud\n")).to be_empty
  end

  context "with --incremental" do
    def incremental_rows(paths)
      root = File.join(Dir.pwd, ".rigor", "cache")
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: root)
      fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: configuration, roots: paths)
      session = Rigor::Analysis::IncrementalSession.new(configuration: configuration, paths: paths,
                                                        cache_store: Rigor::Cache::Store.new(root: root))
      diagnostics, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint)
      [rows(diagnostics), warm]
    end

    it "re-checks a reader in another file when the prepended name becomes a module" do
      write("lib/page.rb", page.sub("module Loud\n  def greet = :loud\nend\n", ""))
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/wire.rb", "k = Page\nk.prepend(Loud)\n")
      write("lib/loud.rb", "x = 1\n")
      paths = %w[lib/loud.rb lib/page.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/loud.rb", "module Loud\n  def greet = :loud\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    # In a method body the prepend leaves the class-mixed mark alone (no object-extended mark moves with it).
    it "re-checks a class-side reader in another file when a file gains the prepend in a method body" do
      write("lib/page.rb", "#{page}class Page\n  def self.cm = :page\nend\nmodule Loud\n  def cm = :loud\nend\n")
      write("lib/use.rb", "puts 'fold' if Page.cm == :loud\n")
      write("lib/wire.rb", "x = 1\n")
      paths = %w[lib/page.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/wire.rb", "def wire(k) = k.prepend(Loud)\nwire(Page.singleton_class)\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when a listed module that defined nothing gains the method" do
      write("lib/loud.rb", "module Loud\nend\n")
      write("lib/page.rb", page.sub("module Loud\n  def greet = :loud\nend\n", ""))
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/wire.rb", "k = Page\nk.prepend(Loud)\n")
      paths = %w[lib/loud.rb lib/page.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/loud.rb", "module Loud\n  def greet = :loud\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    # The listed module defines nothing and includes a module that defines nothing; the included module then gains
    # the method (#2930's mechanism, through a listed module).
    it "re-checks a reader when a module a listed method-less module includes gains the method" do
      write("lib/inner.rb", "module Inner\nend\n")
      write("lib/loud.rb", "module Loud\n  include Inner\nend\n")
      write("lib/page.rb", page.sub("module Loud\n  def greet = :loud\nend\n", ""))
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/wire.rb", "k = Page\nk.prepend(Loud)\n")
      paths = %w[lib/inner.rb lib/loud.rb lib/page.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/inner.rb", "module Inner\n  def greet = :loud\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when a module already mixed in through a constant gains an alias receiver" do
      write("lib/page.rb", "#{page}class Other\nend\nOther.include(Loud)\nK = Page\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/wire.rb", "x = 1\n")
      paths = %w[lib/page.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/wire.rb", "K.prepend(Loud)\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when a constant receiver becomes an alias" do
      write("lib/page.rb", page)
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/wire.rb", "K.prepend(Loud)\n")
      write("lib/k.rb", "x = 1\n")
      paths = %w[lib/k.rb lib/page.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/k.rb", "K = Page\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader in another file when a file gains the prepend" do
      write("lib/page.rb", page)
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/wire.rb", "x = 1\n")
      paths = %w[lib/page.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/wire.rb", "k = Page\nk.prepend(Loud)\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end
  end

  describe "the chain's mark" do
    def scope_for(source)
      root = Prism.parse(source).value
      Rigor::Inference::ScopeIndexer.index(root, default_scope: Rigor::Scope.empty)[root]
    end

    it "is no order mark, so a reader that does not decline keeps the chain's order" do
      chain = Rigor::Scope::ResolutionChain.for(scope_for("#{page}k = Page\nk.prepend(Loud)\n"), "Page", :instance,
                                                :methods)

      expect([chain.class_mixed_mark&.listed, chain.unsettled?]).to eq([["Loud"], false])
    end
  end
end
