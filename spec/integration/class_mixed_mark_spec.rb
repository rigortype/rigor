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

  # A mixin on `x.singleton_class` reaches what `x` holds. Ruby 4.0.5 prints `fold` for the first (`Page.cm` is
  # `Loud#cm`) and the third (`x.greet` is `Loud#greet`), and nothing for the second: an `Object.new` local reaches
  # one `Object`, never a `Page` (#1740's arity fixture).
  it "reads the class side as open when a local's `singleton_class` takes the prepend" do
    source = "class Page\n  def self.cm = :page\nend\nmodule Loud\n  def cm = :loud\nend\n" \
             "k = Page\nk.singleton_class.prepend(Loud)\nputs 'fold' if Page.cm == :loud\n"

    expect(check(source)).to be_empty
  end

  it "keeps an instance read's fold when an object's `singleton_class` takes the prepend" do
    expect(check("x = Object.new\nx.singleton_class.prepend(Loud)\nputs 'fold' if Page.new.run == :loud\n"))
      .to eq([13])
  end

  it "reads the name as open on the class a local's `singleton_class` holds an object of" do
    expect(check("x = Page.new\nx.singleton_class.prepend(Loud)\nputs 'fold' if x.greet == :loud\n")).to be_empty
  end

  # #3732 delta check 2 — an object built through a constant a write may bind to another class: its spelling names no
  # chain, so the module is listed on every chain. Ruby 4.0.5 prints `fold` for each.
  {
    "a constant alias (s04)" => "K = Page\nx = K.new\n",
    "a namespaced constant alias (s23)" => "module App\n  Model = ::Page\nend\nx = App::Model.new\n"
  }.each do |shape, build|
    it "reads the name as open on an object built through #{shape} whose `singleton_class` takes the prepend" do
      expect(check("#{build}x.singleton_class.prepend(Loud)\nputs 'fold' if x.greet == :loud\n")).to be_empty
    end
  end

  # #3732 delta check 2 — a constant-receiver mixin of an RBS module into an unrelated class does not make the RBS
  # module a project module that defines nothing. Ruby 4.0.5 prints `1` for each.
  {
    "`Comparable#clamp` (v01c)" =>
      "class Base\n  def clamp(x) = x\nend\nclass Page < Base\n  include Comparable\n  attr_reader :v\n  " \
      "def initialize(v) = @v = v\n  def <=>(other) = v <=> other.v\nend\nclass Other; end\n" \
      "Other.include(Comparable)\np Page.new(1).clamp(Page.new(0), Page.new(2)).v\n",
    "`Enumerable#min` (v02)" =>
      "class Base\n  def min(x) = x\nend\nclass Coll < Base\n  include Enumerable\n  " \
      "def each = [3, 1, 2].each { |e| yield e }\nend\nclass Other; end\nOther.include(Enumerable)\np Coll.new.min\n"
  }.each do |shape, source|
    it "keeps reading #{shape} through RBS after an unrelated class includes the module" do
      write("lib/a.rb", source)
      diagnostics = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
                    .diagnostics
      expect(diagnostics.map(&:qualified_rule)).not_to include("call.wrong-arity")
    end
  end

  # #3895 — in an `extend ActiveSupport::Concern` module, its own `class_methods` / `included` / `prepended`
  # statements put no instance name on the includer by themselves (ActiveSupport files the first on `ClassMethods`
  # and keeps the others' blocks), and neither does an inert call: a callback or validation macro by name, or
  # `raise`, while the project defines no method of that name. Every other call may define or override any name.
  # Each folding row's program prints `fold` (with ActiveSupport loaded and an `after` / `validates` on the class);
  # each declining row's prints nothing, so the warning would be wrong.
  def concern_rows(included, prelude: "", body: "", mix: "k = Page\nk.include(Conc)\n", read: "run2 == :page")
    source = "#{prelude}module Conc\n  extend ActiveSupport::Concern\n#{body}  included do\n    #{included}\n  end\n" \
             "end\n#{mix}puts 'fold' if Page.new.#{read}\n"
    [check(source), page.lines.size + source.lines.size]
  end

  it "keeps an unrelated name's fold when a concern mixed in through a local has only a `class_methods` block" do
    source = "module Conc\n  extend ActiveSupport::Concern\n  class_methods do\n    def cm = 1\n  end\nend\n" \
             "k = Page\nk.include(Conc)\nputs 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to eq([19])
  end

  ["after :store, :zzz", "validates :x, presence: true", "raise 'no'"].each do |call|
    it "keeps a name's fold when a concern mixed in through a local calls `#{call}` in `included`" do
      rows, line = concern_rows(call)

      expect(rows).to eq([line])
    end
  end

  ["attr :other", "attr_reader :other", "undef_method :other", "define_method(:other) { :x }", "class_eval(SRC)",
   "has_many :others", "delegate :other, to: :x"].each do |call|
    it "declines a name when a concern mixed in through a local calls `#{call}` in `included`" do
      expect(concern_rows(call).first).to be_empty
    end
  end

  it "declines a name when the concern's `included` block calls a project macro of the includer" do
    prelude = "class Page\n  def self.mk(n) = define_method(n) { :mk }\nend\n"

    expect(concern_rows("mk :other", prelude: prelude).first).to be_empty
  end

  it "declines a name when a project macro matching the callback pattern is called in `included`" do
    prelude = "class Page\n  def self.after_save(n) = define_method(n) { :x }\nend\n"

    expect(concern_rows("after_save :other", prelude: prelude).first).to be_empty
  end

  it "declines a name when a project module's macro matching the callback pattern is called in `included`" do
    prelude = "module Hooks\n  def after_commit(n) = define_method(n) { :x }\nend\nPage.extend(Hooks)\n"

    expect(concern_rows("after_commit :other", prelude: prelude).first).to be_empty
  end

  it "declines a name when a dynamically extended module's macro matching the callback pattern is called" do
    prelude = "module Hooks\n  def after_x(n) = define_method(n) { :x }\nend\nx = Page\nx.extend(Hooks)\n"

    expect(concern_rows("after_x :other", prelude: prelude).first).to be_empty
  end

  it "declines a name when a class's singleton `method_missing` may answer the callback-named macro" do
    prelude = "class Page\n  def self.method_missing(n, *a) = a.each { |x| define_method(x) { :x } }\n  " \
              "def self.respond_to_missing?(*) = true\nend\n"

    expect(concern_rows("after_x :other", prelude: prelude).first).to be_empty
  end

  it "keeps the fold when only a module's own singleton `method_missing` is defined" do
    rows, line = concern_rows("after :store, :zzz", prelude: "module Settings\n  def self.method_missing(*) = 1\nend\n")

    expect(rows).to eq([line])
  end

  it "keeps the fold when only an unrelated class's instance method has the callback's name" do
    rows, line = concern_rows("after :store, :zzz", prelude: "class Finder\n  def after = 1\nend\n")

    expect(rows).to eq([line])
  end

  it "declines a name the concern's body macro defines though `included` calls the same macro" do
    prelude = "module Mac\n  def mac(n) = define_method(n) { :mac }\nend\n"
    mix = "Page.extend(Mac)\nk = Page\nk.prepend(Conc)\n"

    expect(concern_rows("mac :zzz", prelude: prelude, body: "  extend Mac\n  mac :other\n", mix: mix).first).to be_empty
  end

  context "when the project patches ActiveSupport::Concern" do
    def patch(class_methods_line)
      "module Patch\n  def class_methods\n    super\n    #{class_methods_line}\n  end\n\n  " \
        "def prepend_features(base)\n    Module.instance_method(:prepend_features).bind_call(self, base)\n    " \
        "base.class_eval(&@_prepended_block)\n    true\n  end\nend\n" \
        "module ActiveSupport\n  module Concern\n    prepend Patch\n  end\nend\n"
    end

    it "keeps the fold when the patch keeps the DSL's own work" do
      rows, line = concern_rows("after :store, :zzz", prelude: patch("extend const_get(:ClassMethods, false)"))

      expect(rows).to eq([line])
    end

    {
      "a method object of a definer" => "method(:attr_accessor).call(:other)",
      "a bound definer" => "Module.instance_method(:define_method).bind_call(self, :other) { :x }",
      "a `class_exec` of a block value" => "class_exec(&BLK)"
    }.each do |label, line|
      it "declines when the patch's `class_methods` runs #{label}" do
        rows, = concern_rows("after :store, :zzz", prelude: "BLK = proc { attr :other }\n#{patch(line)}")

        expect(rows).to be_empty
      end
    end

    it "declines when the patch's `class_methods` calls a definer" do
      rows, = concern_rows("after :store, :zzz", prelude: patch("define_method(:other) { :x }"))

      expect(rows).to be_empty
    end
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
    "a `method_missing` (h02)" =>
      "module Tpl\n  def method_missing(name, *) = :mm\n  def respond_to_missing?(*) = true\nend\n",
    "no method, only a constant (i01)" => "module Tpl\n  X = 1\nend\n",
    "no method, only a nested class (i03)" => "module Tpl\n  class Inner; end\nend\n"
  }.each do |shape, mod|
    it "keeps an unrelated name's fold when the module mixed in through a local has #{shape}" do
      source = "#{mod}k = Page\nk.include(Tpl)\nputs 'fold' if Page.new.run == :loud\n"

      expect(check(source)).to eq([11 + mod.count("\n") + 2])
    end
  end

  # #3732 review cut — Ruby prints `fold` for each, as `other` is Page's own, but the module may put names on the class
  # it is mixed into beyond its own methods (a mixin hook, a computed definer) or has an ancestor RBS does not know,
  # so the read declines every name: a precision loss the cut accepts, not a finding.
  {
    "a mixin hook (h01)" => "module Tpl\n  def self.included(base) = nil\n  def tpl = 1\nend\n",
    "a computed `define_method` (h03)" => "module Tpl\n  %i[a b].each { |n| define_method(n) { n } }\nend\n",
    # Ruby needs a gem to declare `GemThing` (here, with no `greet`); RBS does not know it.
    "an ancestor RBS does not know (h04)" => "module Tpl\n  include GemThing\nend\n"
  }.each do |shape, mod|
    it "declines an unrelated name when the module mixed in through a local has #{shape} (review cut)" do
      expect(check("#{mod}k = Page\nk.include(Tpl)\nputs 'fold' if Page.new.run2 == :page\n")).to be_empty
    end
  end

  # #3732 fix round 2 — a listed module whose closure puts a `greet` on a class it is mixed into. Ruby prints `fold`
  # for each hook shape, which defines `greet` on the class itself. b01 and the pycall shape define `greet` on the
  # module, so under `include` Page's own `greet` wins and Ruby prints nothing: they witness that the read declines
  # a name a listed module defines, as it must for a class with no `greet` of its own or one that prepends it.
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
    it "declines a name #{shape} does not put on the class (review cut)" do
      expect(check("#{mod}k = Page\nk.include(Tpl)\nputs 'fold' if Page.new.run2 == :loud\n")).to be_empty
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

  it "declines a name a hook's `class_eval` block does not put on the class (review cut)" do
    expect(check(<<~RUBY)).to be_empty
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

  it "declines a name a module a hook's `class_eval` block includes does not put on the class (review cut)" do
    expect(check(<<~RUBY)).to be_empty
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

  # A string not valid in its encoding, or whose parts share no encoding, is read as bytes, not raised on.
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

  it "declines a name an interpolated-heredoc `class_eval` does not spell (review cut)" do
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
      puts "fold" if Page.new.run2 == :loud
    RUBY
  end

  # #3732 fix round 3: the walk is an allowlist, so each spot below that it does not read completely files every
  # name for its module beside an entry it did read. Each program prints `fold` on Ruby 4.0.5.
  it "declines the name through a module macro's computed `define_method` (m01)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.make(n) = define_method(n) { :loud }
        make :greet
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a string `class_eval` that is a `define_method`, not a `def` (m02)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        class_eval "define_method(:greet) { :loud }"
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a string `class_eval` with a statement the walk does not read (m02)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        class_eval "def zzz2 = 1; puts(1); define_method(:greet) { :loud }"
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `alias` in a string `class_eval` (n07)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def impl = :loud
        class_eval "alias greet impl"
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `alias_method` in a string `class_eval` (n08)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def impl = :loud
        class_eval "alias_method :greet, :impl"
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a hook that assigns its parameter to a local (n01)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.included(base)
          target = base
          target.define_method(:greet) { :loud }
          base.define_method(:zzz) { :z }
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a hook that puts its parameter in an array (n02)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.included(base)
          [base].each { |b| b.define_method(:greet) { :loud } }
          base.define_method(:zzz) { :z }
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a hook that passes its parameter to a helper (n06)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.install(b) = b.define_method(:greet) { :loud }
        def self.included(base)
          install(base)
          base.define_method(:zzz) { :z }
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a hook's unknown call on its parameter (n22)" do
    expect(check(<<~RUBY)).to be_empty
      class Page
        def self.make(n) = define_method(n) { :loud }
      end
      module Tpl
        def self.included(base) = base.make(:greet)
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `append_features` hook (n27b)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        %i[zzz].each { |n| define_method(n) { :z } }
        def self.append_features(base)
          super
          base.define_method(:greet) { :loud }
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a `prepend_features` hook (n29b)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        %i[zzz].each { |n| define_method(n) { :z } }
        def self.prepend_features(base)
          super
          base.define_method(:greet) { :loud }
        end
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `included` hook with a rest parameter" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        %i[zzz].each { |n| define_method(n) { :z } }
        def self.included(*args) = args.first.define_method(:greet) { :loud }
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `included` hook redefined through `define_singleton_method` (n34)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.included(base) = base.define_method(:zzz) { :z }
      end
      Tpl.define_singleton_method(:included) { |base| base.define_method(:greet) { :loud } }
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `included` hook redefined as `def Tpl.included` (n35)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.included(base) = base.define_method(:zzz) { :z }
      end
      def Tpl.included(base) = base.define_method(:greet) { :loud }
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an interpolated `def` name with a `?` after the hole (r01)" do
    expect(check(<<~'RUBY')).to be_empty
      class Page
        def greet? = :page
        def run_q = greet?
      end
      module Tpl
        [:greet].each { |n| class_eval("def #{n}? = :loud") }
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run_q == :loud
    RUBY
  end

  it "declines the name through an interpolated `def` name with text after the hole (m09)" do
    expect(check(<<~'RUBY')).to be_empty
      module Tpl
        [:gr].each { |s| class_eval("def #{s}eet = :loud") }
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an interpolated `def` name with `_x` after the hole (n09)" do
    expect(check(<<~'RUBY')).to be_empty
      class Page
        def greet_x = :page
        def run_x = greet_x
      end
      module Tpl
        [:greet].each { |n| class_eval("def #{n}_x = :loud") }
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run_x == :loud
    RUBY
  end

  it "declines the name through an interpolated `def` name with text before the hole (m08)" do
    expect(check(<<~'RUBY')).to be_empty
      module Tpl
        [:reet].each { |s| class_eval("def g#{s} = :loud") }
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an iterated `attr_writer` (r06)" do
    expect(check(<<~RUBY)).to be_empty
      class Page
        def greet=(_v)
          :page
        end

        def run_w = public_send(:greet=, 1)
      end
      module Tpl
        [:greet].each { |n| attr_writer n }
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run_w == 1
    RUBY
  end

  it "declines the name through an iterator block that reassigns its parameter (n13)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        %i[zzz2].each { |n| n = :greet; define_method(n) { :loud } }
        def self.prepended(base) = base.define_method(:zzz) { :z }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `extend` of a module whose instance method is `included` (m05)" do
    expect(check(<<~RUBY)).to be_empty
      module Installer
        def included(base) = base.define_method(:greet) { :loud }
      end
      module Tpl
        extend Installer
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `alias` in a hook's `class_eval` block (n04)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.included(base)
          base.class_eval do
            def impl = :loud
            alias greet impl
          end
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a hook's `module_eval` of a string beside a literal install (p01)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        EXPR = "def greet = :loud"
        def self.included(base)
          base.define_method(:zzz) { :z }
          base.module_eval(EXPR)
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a hook's prepend of a `Module.new` beside a literal install (p02)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.included(base)
          base.define_method(:zzz) { :z }
          base.prepend(Module.new { def greet = :loud })
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a hook that defines a computed name on another listed module" do
    expect(check(<<~RUBY)).to be_empty
      NAME = :greet
      module Other
        %i[zzz].each { |n| define_method(n) { :z } }
      end
      module Tpl
        def self.included(base) = Other.define_method(NAME) { :loud }
      end
      class Host
        include Tpl
      end
      k = Page
      k.prepend(Other)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a hook's `class_eval` block that passes `self` on" do
    expect(check(<<~RUBY)).to be_empty
      module Reg
        def self.install(c) = c.define_method(:greet) { :loud }
      end
      module Tpl
        def self.included(base)
          base.class_eval do
            define_method(:zzz) { :z }
            Reg.install(self)
          end
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a hook's `class <<` on its parameter" do
    expect(check(<<~RUBY)).to be_empty
      class Page
        def self.cm = :page
      end
      module Tpl
        def self.included(base)
          base.define_method(:zzz) { :z }
          class << base
            def cm = :loud
          end
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.cm == :loud
    RUBY
  end

  it "declines the name through a hook that defines on the module's own `self`" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.prepended(base)
          base.define_method(:zzz) { :z }
          define_method(:greet) { :loud }
        end
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a string `class_eval` with a hole that is not the iterated parameter" do
    expect(check(<<~'RUBY')).to be_empty
      module Tpl
        suffix = "eet"
        [:gr].each { |s| class_eval("def #{s}#{suffix} = :loud") }
        %i[zzz].each { |n| define_method(n) { :z } }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a module macro that includes a `Module.new` with a computed `define_method`" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.make(n) = include(Module.new { define_method(n) { :loud } })
        make :greet
        %i[zzz].each { |n| define_method(n) { :z } }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `included` hook redefined in a `singleton_class.class_eval` block" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.included(base) = base.define_method(:zzz) { :z }
      end
      Tpl.singleton_class.class_eval do
        def included(base) = base.define_method(:greet) { :loud }
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `included` hook defined through `define_singleton_method`" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        define_singleton_method(:included) { |base| base.define_method(:greet) { :loud } }
        %i[zzz].each { |n| define_method(n) { :z } }
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `extend` of a module whose instance method is `included`, beside a read entry" do
    expect(check(<<~RUBY)).to be_empty
      module Installer
        def included(base) = base.define_method(:greet) { :loud }
      end
      module Tpl
        extend Installer
        %i[zzz].each { |n| define_method(n) { :z } }
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through a `define_singleton_method(:included)` hook with an unknown call on its parameter" do
    expect(check(<<~RUBY)).to be_empty
      class Page
        def self.make(n) = define_method(n) { :loud }
      end
      module Tpl
        define_singleton_method(:included) { |base| base.make(:greet) }
        %i[zzz].each { |n| define_method(n) { :z } }
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `included` hook a definer on `singleton_class` names" do
    expect(check(<<~RUBY)).to be_empty
      class Page
        def self.make(n) = define_method(n) { :loud }
      end
      module Tpl
        %i[zzz].each { |n| define_method(n) { :z } }
      end
      Tpl.singleton_class.send(:define_method, :included) { |base| base.make(:greet) }
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines the name through an `extend` of a module whose `included` makes an unknown call on its parameter" do
    expect(check(<<~RUBY)).to be_empty
      class Page
        def self.make(n) = define_method(n) { :loud }
      end
      module Installer
        def included(base) = base.make(:greet)
      end
      module Tpl
        extend Installer
        %i[zzz].each { |n| define_method(n) { :z } }
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines a name a string `class_eval` spells with text after the hole (review cut)" do
    expect(check(<<~'RUBY')).to be_empty
      module Tpl
        [:greet].each { |n| class_eval("def #{n}? = :loud") }
      end
      k = Page
      k.prepend(Tpl)
      puts "fold" if Page.new.run == :loud
    RUBY
  end

  it "declines a name a hook that only queries its parameter does not put on the class (review cut)" do
    expect(check(<<~RUBY)).to be_empty
      module Tpl
        def self.included(base)
          return unless base.respond_to?(:new)

          base.define_method(:zzz) { :loud }
        end
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run2 == :loud
    RUBY
  end

  it "reads a module a hook extends its parameter with as answering on the class side" do
    source = "class Page\n  def self.cm = :page\nend\nmodule CM\n  def cm = :loud\nend\n" \
             "module Tpl\n  def self.included(base) = base.extend(CM)\nend\nclass Sub < Page\nend\n" \
             "k = Sub\nk.include(Tpl)\nputs 'fold' if Sub.cm == :loud\n"

    expect(check(source)).to be_empty
  end

  it "declines an instance read for a concern whose methods are all class methods (the FromUnion shape, review cut)" do
    source = "module ActiveSupport\n  module Concern\n    def class_methods(&) = nil\n  end\nend\n" \
             "module FromUnion\n  extend ActiveSupport::Concern\n  class_methods do\n    " \
             "def from_union(*) = :union\n  end\nend\n" \
             "k = Page\nk.include(FromUnion)\nputs 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to be_empty
  end

  # #3732 review — a definer or string eval naming a numbered or `it` parameter crashed the round-3 walk, in a project
  # with no mixin at all too. Each runs on Ruby 4.0.5; with no class mixin the fold base reports stays.
  {
    "a `define_method(_1)` (x01)" => "class Gen\n  %i[a b].each { define_method(_1) { 1 } }\nend\n",
    "a `define_method(it)` (z01)" => "class Gen\n  %i[a b].each { define_method(it) { 1 } }\nend\n"
  }.each do |shape, gen|
    it "keeps the fold in a project with no class mixin beside #{shape}" do
      expect(check("#{gen}puts 'fold' if Page.new.run == :page\n")).to eq([10 + gen.count("\n") + 1])
    end
  end

  it "declines the name through a string `class_eval` whose hole is a numbered parameter, without crashing (z03b)" do
    expect(check(<<~'RUBY')).to be_empty
      module Tpl
        %i[a].each { class_eval("def #{_1} = 1") }
      end
      k = Page
      k.include(Tpl)
      puts "fold" if Page.new.run2 == :page
    RUBY
  end

  # #3732 delta check — a hook defined on the module's singleton from outside its body, with no `def self.included`
  # beside it (which made the n35-style rows vacuous). Ruby prints `fold` for each: the hook defines `greet` on Page.
  {
    "`def Tpl.included`" => ["def Tpl.included(base) = base.define_method(:greet) { :loud }\n", "include"],
    "`def Tpl.prepended`" => ["def Tpl.prepended(base) = base.define_method(:greet) { :loud }\n", "prepend"],
    "a `def included` in `Tpl.singleton_class.class_eval`" =>
      ["Tpl.singleton_class.class_eval do\n  def included(base) = base.define_method(:greet) { :loud }\nend\n",
       "include"],
    "`Tpl.singleton_class.define_method(:included)`" =>
      ["Tpl.singleton_class.define_method(:included) { |base| base.define_method(:greet) { :loud } }\n", "include"]
  }.each do |shape, (hook, kind)|
    it "declines the name through a hook defined outside the module body as #{shape} (delta check)" do
      source = "module Tpl\n  def zzz = :z\nend\n#{hook}" \
               "k = Page\nk.#{kind}(Tpl)\nputs 'fold' if Page.new.run == :loud\n"

      expect(check(source)).to be_empty
    end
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

    it "re-checks the readers of both classes when the object whose singleton class takes the prepend changes class" do
      write("lib/page.rb", page)
      write("lib/other.rb", "class Other\n  def greet = :other\n  def run = greet\nend\n")
      write("lib/use.rb", "puts 'fold' if Other.new.run == :loud\nputs 'fold' if Page.new.run == :loud\n")
      write("lib/wire.rb", "x = Page.new\nx.singleton_class.prepend(Loud)\n")
      paths = %w[lib/other.rb lib/page.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/wire.rb", "x = Other.new\nx.singleton_class.prepend(Loud)\n")
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 2]], true])
      expect(cold_rows).to eq([["lib/use.rb", 2]])
    end

    it "re-checks a reader when another file adds a hook as def Tpl.included (delta check 0)" do
      write("lib/page.rb", page)
      write("lib/tpl.rb", "module Tpl\n  def zzz = :z\nend\nk = Page\nk.include(Tpl)\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/hook.rb", "x = 1\n")
      paths = %w[lib/hook.rb lib/page.rb lib/tpl.rb lib/use.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/hook.rb", "def Tpl.included(base) = base.define_method(:greet) { :loud }\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when another file adds a hook as singleton_class.class_eval (delta check 1)" do
      write("lib/page.rb", page)
      write("lib/tpl.rb", "module Tpl\n  def zzz = :z\nend\nk = Page\nk.include(Tpl)\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/hook.rb", "x = 1\n")
      paths = %w[lib/hook.rb lib/page.rb lib/tpl.rb lib/use.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/hook.rb",
            "Tpl.singleton_class.class_eval do\n  def included(base) = base.define_method(:greet) { :loud }\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when another file adds a hook as singleton_class.define_method (delta check 2)" do
      write("lib/page.rb", page)
      write("lib/tpl.rb", "module Tpl\n  def zzz = :z\nend\nk = Page\nk.include(Tpl)\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/hook.rb", "x = 1\n")
      paths = %w[lib/hook.rb lib/page.rb lib/tpl.rb lib/use.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/hook.rb",
            "Tpl.singleton_class.define_method(:included) { |base| base.define_method(:greet) { :loud } }\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when another file redefines a listed module's read hook" do
      write("lib/page.rb", page)
      write("lib/tpl.rb", "module Tpl\n  def zzz = :z\nend\n" \
                          "k = Page\nk.include(Tpl)\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/hook.rb", "x = 1\n")
      paths = %w[lib/hook.rb lib/page.rb lib/tpl.rb lib/use.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/hook.rb", "Tpl.define_singleton_method(:included) { |base| base.define_method(:greet) { :loud } }\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when a listed module's own file gains a hook (review cut)" do
      write("lib/page.rb", page)
      write("lib/tpl.rb", "module Tpl\n  def zzz = :z\nend\n")
      write("lib/wire.rb", "k = Page\nk.include(Tpl)\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      paths = %w[lib/page.rb lib/tpl.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/tpl.rb", "module Tpl\n  def zzz = :z\n  def self.included(base) = nil\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when a listed module's file gains a string class_eval (review cut)" do
      write("lib/page.rb", page)
      write("lib/tpl.rb", "module Tpl\n  def zzz = :z\nend\n")
      write("lib/wire.rb", "k = Page\nk.include(Tpl)\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      paths = %w[lib/page.rb lib/tpl.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/tpl.rb", "module Tpl\n  def zzz = :z\n  [:a].each { |n| class_eval(\"def \#{n} = 1\") }\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when a listed module's own file gains a body call (review cut 3)" do
      write("lib/page.rb", page)
      write("lib/tpl.rb", "module Tpl\n  def self.noop(*) = nil\n  def zzz = :z\nend\n")
      write("lib/wire.rb", "k = Page\nk.include(Tpl)\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      paths = %w[lib/page.rb lib/tpl.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/tpl.rb", "module Tpl\n  def self.noop(*) = nil\n  def zzz = :z\n  noop :x\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when another file reopens a listed module with a body call (review cut 3)" do
      write("lib/page.rb", page)
      write("lib/tpl.rb", "module Tpl\n  def self.noop(*) = nil\n  def zzz = :z\nend\nk = Page\nk.include(Tpl)\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/more.rb", "x = 1\n")
      paths = %w[lib/more.rb lib/page.rb lib/tpl.rb lib/use.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/more.rb", "module Tpl\n  noop :x\nend\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end

    it "re-checks a reader when a module a listed module extends gains an instance `included`" do
      write("lib/page.rb", page)
      write("lib/installer.rb", "module Installer\nend\n")
      write("lib/tpl.rb", "module Tpl\n  extend Installer\nend\nk = Page\nk.include(Tpl)\n")
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      paths = %w[lib/installer.rb lib/page.rb lib/tpl.rb lib/use.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/installer.rb", "module Installer\n  def included(base) = base.define_method(:greet) { :loud }\nend\n")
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
